// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {VaultHarness} from "./utils/VaultHarness.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {IAntibodySignal} from "../src/interfaces/IAntibodySignal.sol";

/// @notice A vault exit is a swap, and a swap can be sandwiched. Here is what that attack meets.
///
/// @dev `redeem` sells the leaver's slice of the non-asset token in the price-source pool. That swap
///      is public, sized and predictable — exactly what a sandwicher looks for. Three things stand
///      between the attacker and a profit, and each is tested here on its own:
///
///        1. The front-run is capped. The vault refuses to run an exit while spot sits more than
///           `MAX_TWAP_DEVIATION` ticks from the price record, so the attacker can only worsen the
///           leaver's price by about 1% before the exit simply reverts instead of filling.
///        2. The leaver can name a floor. `minAssets` turns whatever is left of that 1% into a
///           revert, not a loss.
///        3. The back-run is priced. Antibody sees the attacker reverse direction in the same block
///           with a different address — the vault's exit — in between, the same way, and charges
///           the closing leg the hook's ceiling. That fee is paid to the pool's LPs, the vault
///           among them.
contract AntibodyExitSandwichTest is VaultHarness {
    using StateLibrary for IPoolManager;

    address internal attacker = makeAddr("attacker");

    function setUp() public override {
        super.setUp();
        token0.mint(attacker, 100_000_000e18);
        token1.mint(attacker, 100_000_000e18);
        vm.startPrank(attacker);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();

        // Alice and Bob both hold the vault, which is deployed into the 0.05% pool — the same pool
        // its exits sell into, so it also earns a share of whatever the attacker is charged there.
        _deposit(alice, 4_000e18);
        _deposit(bob, 4_000e18);
        _deployInto(0);
        _arbitrage();
        _age();
        _nextBlock(12);
    }

    /// @dev The full attack, in one block: front-run inside the calm band, the exit, the back-run.
    function test_exitSandwich_backRunIsChargedTheCeiling_andTheAttackLoses() public {
        uint256 shares = vault.balanceOf(alice) / 4;
        uint256 attacker0Before = token0.balanceOf(attacker);
        uint256 attacker1Before = token1.balanceOf(attacker);

        // What the exit would realise with nobody in front of it.
        uint256 snap = vm.snapshotState();
        uint256 honest = _redeemAsAlice(shares, 0);
        vm.revertToState(snap);

        // 1. Front-run: sell token0 ahead of the vault's own token0 sale.
        uint256 frontSize = _largestFrontRunInsideTheBand();
        BalanceDelta front = _swap(attacker, true, frontSize);
        uint256 frontOut = uint256(int256(front.amount1()));

        // 2. The victim: the exit sells into the worsened price.
        uint256 attacked = _redeemAsAlice(shares, 0);

        // 3. Back-run: Antibody already knows what this is before it runs.
        (IAntibodySignal.Signal signal, uint24 fee,,) = hook.quote(fine.toId(), attacker, false, frontOut);
        assertEq(uint8(signal), uint8(IAntibodySignal.Signal.SandwichExit), "the closing leg is recognised");
        assertEq(fee, hook.MAX_TOTAL_FEE(), "and priced at the ceiling");
        _swap(attacker, false, frontOut);

        // The attacker sold token0 and bought back with every token1 it got: token1 is back where it
        // started, so its whole result is in token0.
        assertEq(token1.balanceOf(attacker), attacker1Before, "token1 round-tripped exactly");
        uint256 attacker0After = token0.balanceOf(attacker);
        assertLt(attacker0After, attacker0Before, "the sandwich lost money");

        uint256 attackerLoss = attacker0Before - attacker0After;
        uint256 victimLoss = honest > attacked ? honest - attacked : 0;
        console2.log("front-run size (token0)       ", frontSize);
        console2.log("exit, unattacked (token1)     ", honest);
        console2.log("exit, attacked (token1)       ", attacked);
        console2.log("leaver's cost of the attack   ", victimLoss);
        console2.log("attacker's loss (token0)      ", attackerLoss);

        // The leaver's cost is bounded by the band: the front-run can move the price at most
        // MAX_TWAP_DEVIATION ticks (about 1%), so the leaver gives up at most about 1% of the swap.
        assertLe(victimLoss * 100, honest, "the leaver lost at most about 1%");
        // And the attacker paid more than the leaver lost: the attack destroys value for the one
        // running it.
        assertGt(attackerLoss, victimLoss, "the attacker paid more than it took");
    }

    /// @dev Push past the band and the exit does not fill at the worse price — it refuses to run.
    ///      The attacker is left holding a position nobody traded into.
    function test_exitSandwich_frontRunPastTheBand_makesTheExitRevertInsteadOfFill() public {
        _swap(attacker, true, _largestFrontRunInsideTheBand() * 3);
        uint256 held = vault.balanceOf(alice);
        vm.prank(alice, alice);
        vm.expectRevert(AntibodyVault.PriceDeviation.selector);
        vault.redeem(held / 4, alice, alice);
        assertEq(vault.balanceOf(alice), held, "alice keeps her shares");
    }

    /// @dev Inside the band, the leaver's own floor still decides. A floor set at what the exit
    ///      realises unattacked turns any front-run at all into a revert rather than a loss.
    function test_exitSandwich_leaversFloorTurnsTheFrontRunIntoARevert() public {
        uint256 shares = vault.balanceOf(alice) / 4;
        uint256 snap = vm.snapshotState();
        uint256 honest = _redeemAsAlice(shares, 0);
        vm.revertToState(snap);

        _swap(attacker, true, _largestFrontRunInsideTheBand());
        vm.prank(alice, alice);
        vm.expectRevert(AntibodyVault.InsufficientProceeds.selector);
        vault.redeem(shares, alice, alice, honest);
    }

    /// @dev The exit that skips the swap entirely. `redeemInKind` trades nothing, so there is
    ///      nothing to sandwich: the attacker's front-run changes only the mix of tokens the leaver
    ///      takes, not their value at the price record, and the back-run is still charged.
    function test_exitSandwich_inKindExitGivesTheAttackerNothingToTradeAgainst() public {
        uint256 shares = vault.balanceOf(alice) / 4;
        uint256 frontSize = _largestFrontRunInsideTheBand();
        BalanceDelta front = _swap(attacker, true, frontSize);

        vm.prank(alice, alice);
        vault.redeemInKind(shares, alice, alice);

        // No swap ran between the legs, so there is no victim in the pool's run — but the attacker
        // still has to unwind, and pays the pool's fee both ways to end where it began.
        uint256 before0 = token0.balanceOf(attacker) + frontSize;
        _swap(attacker, false, uint256(int256(front.amount1())));
        assertLt(token0.balanceOf(attacker), before0, "with no victim the round trip is pure cost");
    }

    // ─────────────────────────────────────────────────────────────────────────────

    function _redeemAsAlice(uint256 shares, uint256 minAssets) internal returns (uint256) {
        vm.prank(alice, alice); // tx.origin is how Antibody tells traders apart
        return vault.redeem(shares, alice, alice, minAssets);
    }

    function _swap(address who, bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        vm.prank(who, who);
        return swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, fine, "", who, vm.getBlockTimestamp() + 1);
    }

    /// @dev The biggest token0 sale that leaves spot just inside the vault's calm band, found by
    ///      halving search against a snapshot. The attacker would compute exactly this off-chain.
    function _largestFrontRunInsideTheBand() internal returns (uint256 best) {
        int24 record = vault.priceRecordTick();
        int24 band = vault.MAX_TWAP_DEVIATION();
        uint256 lo = 0;
        uint256 hi = 50_000e18;
        for (uint256 i = 0; i < 40; i++) {
            uint256 mid = (lo + hi) / 2;
            uint256 snap = vm.snapshotState();
            _swap(attacker, true, mid);
            (, int24 spot,,) = poolManager.getSlot0(fine.toId());
            vm.revertToState(snap);
            // Leave room for the exit's own sale, which must also fit under the drift limit.
            if (record - spot <= band - 10) lo = mid;
            else hi = mid;
        }
        best = lo;
    }
}
