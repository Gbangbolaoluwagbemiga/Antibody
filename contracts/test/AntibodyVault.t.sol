// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyBenchmark} from "../src/AntibodyBenchmark.sol";
import {CuratorRegistry} from "../src/CuratorRegistry.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";
import {PositionValue} from "../src/libraries/PositionValue.sol";

/// @notice The vault, end to end, against a real PoolManager, real Antibody pools and real trading.
///
/// @dev Two pools on one pair — the 0.05% tier and the 0.30% tier — form the vault's universe. Each
///      test drives the vault the way it will be driven on Unichain Sepolia: deposits, a curator's
///      rebalance, third-party trading that earns and moves price, and exits. Every number that
///      matters is checked against something independent: the PositionManager-verified
///      `PositionValue`, token balances, or the PoolManager's own records.
contract AntibodyVaultTest is BaseTest {
    using EasyPosm for *;
    using StateLibrary for IPoolManager;

    AntibodyHook internal hook;
    AntibodyVault internal vault;

    PoolKey internal fine; // 0.05%, spacing 10 — also the vault's price source
    PoolKey internal standard; // 0.30%, spacing 60

    MockERC20 internal token0;
    MockERC20 internal token1; // the vault's asset

    address internal curator = makeAddr("curator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal trader = makeAddr("trader");
    address internal attacker = makeAddr("attacker");

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint32 internal constant WINDOW = 600;

    function setUp() public {
        deployArtifactsAndLabel();
        (Currency c0, Currency c1) = deployCurrencyPair();
        token0 = MockERC20(Currency.unwrap(c0));
        token1 = MockERC20(Currency.unwrap(c1));

        address hookAddress = address(AntibodyFlags.FLAGS ^ (0x2222 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(poolManager, address(this)), hookAddress);
        hook = AntibodyHook(hookAddress);

        vm.warp(1_000_000);
        vm.roll(1_000);

        fine = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(hookAddress));
        standard = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hookAddress));
        _openPool(fine);
        _openPool(standard);

        // The price record needs to reach back at least one window before the vault can value
        // anything. Growing it is open to anyone; the vault's deployer pays for it here.
        hook.increaseObservationCardinalityNext(64, fine.toId());

        PoolKey[] memory universe = new PoolKey[](2);
        universe[0] = fine;
        universe[1] = standard;
        vault = new AntibodyVault(
            AntibodyVault.Config({
                poolManager: poolManager,
                hook: hook,
                benchmark: new AntibodyBenchmark(poolManager),
                registry: CuratorRegistry(address(0)),
                assetIsToken0: false,
                curator: curator,
                twapWindow: WINDOW,
                performanceFeeBps: 2_000,
                epochLength: 1 days
            }),
            universe,
            "Antibody Vault",
            "abVAULT"
        );

        for (uint256 i = 0; i < 4; i++) {
            address who = [alice, bob, trader, attacker][i];
            token0.mint(who, 10_000_000e18);
            token1.mint(who, 10_000_000e18);
            vm.startPrank(who);
            token0.approve(address(swapRouter), type(uint256).max);
            token1.approve(address(swapRouter), type(uint256).max);
            token1.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }

        _ageThePriceRecord();
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Deposits
    // ─────────────────────────────────────────────────────────────────────────────

    function test_deposit_mintsSharesAtNav_andHoldsTheAssetIdle() public {
        uint256 shares = _deposit(alice, 1_000e18);

        assertEq(vault.balanceOf(alice), shares);
        assertEq(vault.totalAssets(), 1_000e18, "an undeployed deposit is worth exactly what was paid in");
        assertApproxEqAbs(vault.convertToAssets(shares), 1_000e18, 1, "and redeemable for it");
    }

    /// @dev A newcomer buys at the higher of the vault's value at the record and at spot, so when the
    ///      two differ they pay a small premium that accrues to the holders already here, never the
    ///      reverse. The guard keeps spot within 1% of the record, which bounds that premium.
    function test_deposit_neverDilutesTheHoldersAlreadyHere() public {
        _deposit(alice, 1_000e18);
        _deployHalfIntoBothPools();
        _trade(8, 500e18);

        uint256 priceBefore = vault.convertToAssets(1e18 * 10 ** 6);
        _deposit(bob, 500e18);
        uint256 priceAfter = vault.convertToAssets(1e18 * 10 ** 6);

        assertGe(priceAfter, priceBefore, "a new deposit never lowers the share price");
        assertApproxEqRel(priceAfter, priceBefore, 0.01e18, "and moves it by less than the guard allows");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Rebalancing — the curator's only power
    // ─────────────────────────────────────────────────────────────────────────────

    function test_rebalance_deploysIdleCapitalAcrossBothPools() public {
        _deposit(alice, 1_000e18);
        uint256 navBefore = vault.totalAssets();

        _deployHalfIntoBothPools();

        assertEq(vault.rangeCount(), 2, "one range per pool");
        assertGt(_liquidityOf(fine, -600, 600), 0, "capital is now working in the 0.05% pool");
        assertGt(_liquidityOf(standard, -600, 600), 0, "and in the 0.30% pool");
        assertApproxEqRel(vault.totalAssets(), navBefore, 0.005e18, "deploying capital costs at most the swap fee");
    }

    /// @dev The flash-accounting claim, measured. Moving every unit of liquidity from one pool to the
    ///      other happens inside one unlock: the removal credits tokens, the addition debits them, and
    ///      the PoolManager settles only the net. Not one ERC-20 moves between the vault and the pool.
    function test_rebalance_movesLiquidityBetweenPools_withoutMovingTokens() public {
        _deposit(alice, 1_000e18);
        _deployHalfIntoBothPools();

        uint256 erc0 = token0.balanceOf(address(vault));
        uint256 erc1 = token1.balanceOf(address(vault));
        uint128 inFine = _liquidityOf(fine, -600, 600);

        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](2);
        a[0] = _remove(0, -600, 600, inFine);
        a[1] = _add(1, -600, 600, inFine);
        vm.prank(curator);
        vault.rebalance(a);

        assertEq(_liquidityOf(fine, -600, 600), 0, "the 0.05% position is gone");
        assertGt(_liquidityOf(standard, -600, 600), inFine, "and its liquidity now sits in the 0.30% pool");
        assertEq(token0.balanceOf(address(vault)), erc0, "no token0 crossed the vault boundary");
        assertEq(token1.balanceOf(address(vault)), erc1, "no token1 crossed the vault boundary");
    }

    function test_rebalance_isTheCuratorsAlone() public {
        _deposit(alice, 1_000e18);
        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](1);
        a[0] = _swap(true, 1e18);

        vm.prank(attacker);
        vm.expectRevert(AntibodyVault.NotCurator.selector);
        vault.rebalance(a);
    }

    function test_rebalance_cannotLeaveTheUniverse() public {
        _deposit(alice, 1_000e18);
        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](1);
        a[0] = _add(2, -600, 600, 1e18); // there is no pool 2

        vm.prank(curator);
        vm.expectRevert(AntibodyVault.UnknownPool.selector);
        vault.rebalance(a);
    }

    /// @dev A curator who swaps the vault's capital into a terrible price — whether by mistake or to
    ///      feed a sandwich of their own — is stopped by the vault, not by trust. Sized so the swap's
    ///      own price impact (~1.5% of the pool) breaks the 0.5% bound while staying inside the 2%
    ///      drift a single vault swap is allowed, so this isolates the loss bound and nothing else.
    function test_rebalance_cannotLoseMoreThanTheBound() public {
        _deposit(alice, 2_000e18);
        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](1);
        a[0] = _swap(false, 1_500e18);

        vm.prank(curator);
        vm.expectRevert(AntibodyVault.RebalanceLossTooLarge.selector);
        vault.rebalance(a);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Valuation cannot be moved inside a block
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The attacker's push genuinely pays the vault fees while it crosses the vault's ranges —
    ///      that is income, not manipulation, so the honest claim is not "NAV does not move". It is:
    ///      the vault's valuation moves by a small fraction of what a spot-priced valuation would, and
    ///      only upward (fees), never downward with the price.
    function test_totalAssets_doesNotFollowAnInBlockPriceMove() public {
        _deposit(alice, 1_000e18);
        _deployHalfIntoBothPools();
        _ageThePriceRecord();

        uint256 fair = vault.totalAssets();
        uint256 spotFair = _valueAtSpot();
        _swapAs(attacker, fine, true, 50_000e18); // spot moves a long way, inside this block
        uint256 nav = vault.totalAssets();
        uint256 spotNav = _valueAtSpot();

        uint256 spotMove = spotNav > spotFair ? spotNav - spotFair : spotFair - spotNav;
        assertGt(spotMove, fair / 20, "the push really did move a spot valuation by over 5%");
        assertGe(nav, fair, "the vault's valuation never falls with a pushed price");
        assertLt((nav - fair) * 10, spotMove, "and moves by under a tenth of what spot would");
    }

    function test_deposit_refusesToPriceAgainstAManipulatedSpot() public {
        _deposit(alice, 1_000e18);
        _deployHalfIntoBothPools();
        _ageThePriceRecord();

        _swapAs(attacker, fine, true, 50_000e18);

        vm.prank(bob);
        vm.expectRevert(AntibodyVault.PriceDeviation.selector);
        vault.deposit(100e18, bob);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Exits
    // ─────────────────────────────────────────────────────────────────────────────

    function test_redeem_fromIdle_paysExactly() public {
        uint256 shares = _deposit(alice, 1_000e18);
        uint256 before = token1.balanceOf(alice);

        vm.prank(alice);
        uint256 paid = vault.redeem(shares, alice, alice);

        assertEq(token1.balanceOf(alice) - before, paid);
        assertApproxEqAbs(paid, 1_000e18, 1, "an undeployed deposit comes back whole");
    }

    /// @dev The fairness rule for exits: whoever leaves pays the cost of their own exit. The holder
    ///      who stays must not be worse off per share because someone else left.
    function test_redeem_fromDeployedCapital_leavesTheStayerWhole() public {
        uint256 aliceShares = _deposit(alice, 1_000e18);
        _deposit(bob, 1_000e18);
        _deployHalfIntoBothPools();
        _trade(6, 300e18);
        _ageThePriceRecord();

        uint256 bobPerShareBefore = vault.convertToAssets(1e24);
        vm.prank(alice);
        uint256 paid = vault.redeem(aliceShares, alice, alice);

        assertGt(paid, 990e18, "alice gets her share back, less a fee-sized exit cost");
        assertGe(vault.convertToAssets(1e24), bobPerShareBefore, "bob's shares must not lose value");
    }

    /// @dev In kind: an exact slice of both tokens, no swap, and therefore no swap fee, no price
    ///      impact and no Antibody size premium. The route for an exit too large to swap cheaply.
    function test_redeemInKind_paysAnExactSliceOfBothTokens_withoutSwapping() public {
        uint256 aliceShares = _deposit(alice, 1_000e18);
        _deposit(bob, 1_000e18);
        _deployHalfIntoBothPools();
        _ageThePriceRecord();

        uint256 navBefore = vault.totalAssets();
        uint128 fineBefore = _liquidityOf(fine, -600, 600);
        uint128 standardBefore = _liquidityOf(standard, -600, 600);
        (uint160 spotBefore,,,) = poolManager.getSlot0(fine.toId());

        uint256 b0 = token0.balanceOf(alice);
        uint256 b1 = token1.balanceOf(alice);
        vm.prank(alice);
        (uint256 got0, uint256 got1) = vault.redeemInKind(aliceShares, alice, alice);

        assertEq(token0.balanceOf(alice) - b0, got0);
        assertEq(token1.balanceOf(alice) - b1, got1);
        assertGt(got0, 0, "a deployed vault pays out token0 too");

        // The exactness claim: every position keeps precisely the holders' remaining slice. A slice is
        // measured against the virtual shares too, as every conversion is, so they keep their sliver.
        uint256 supply = 2 * aliceShares + 10 ** 6;
        assertEq(_liquidityOf(fine, -600, 600), fineBefore - uint256(fineBefore) * aliceShares / supply, "exact slice of the 0.05% position");
        assertEq(_liquidityOf(standard, -600, 600), standardBefore - uint256(standardBefore) * aliceShares / supply, "exact slice of the 0.30% position");

        // And it is worth half the vault. Token *composition* inside a range is very sensitive to
        // price and the two pools sit a few ticks apart here; *value* is not, so value is compared.
        uint160 sqrtRecord = TickMath.getSqrtPriceAtTick(vault.priceRecordTick());
        assertApproxEqRel(PositionValue.inToken1(got0, got1, sqrtRecord), navBefore / 2, 0.005e18, "worth half the vault");

        (uint160 spotAfter,,,) = poolManager.getSlot0(fine.toId());
        assertEq(spotAfter, spotBefore, "no swap, so no price moved");
    }

    /// @dev `withdraw` is the exact-amount exit, drawn from idle capital only.
    function test_withdraw_paysExactlyTheAssetsAsked_fromIdle() public {
        _deposit(alice, 1_000e18);
        _deployHalfIntoBothPools();
        _ageThePriceRecord();

        uint256 amount = vault.maxWithdraw(alice) / 2;
        assertGt(amount, 0, "the deployment leaves some asset idle");
        uint256 expectedShares = vault.previewWithdraw(amount);
        uint256 sharesBefore = vault.balanceOf(alice);
        uint256 before = token1.balanceOf(alice);

        vm.prank(alice);
        uint256 burned = vault.withdraw(amount, alice, alice);

        assertEq(token1.balanceOf(alice) - before, amount, "exactly what was asked");
        assertEq(burned, expectedShares, "and exactly the previewed shares");
        assertEq(sharesBefore - vault.balanceOf(alice), burned);
    }

    /// @dev Past the idle buffer, `withdraw` refuses rather than unwinding at a loss; `redeem` is
    ///      the exit for that.
    function test_withdraw_beyondIdle_refuses() public {
        _deposit(alice, 1_000e18);
        _deployHalfIntoBothPools();
        _ageThePriceRecord();

        uint256 max = vault.maxWithdraw(alice);
        vm.prank(alice);
        vm.expectRevert();
        vault.withdraw(max + 1, alice, alice);
    }

    function test_redeem_respectsTheCallersFloor() public {
        uint256 shares = _deposit(alice, 1_000e18);
        _deployHalfIntoBothPools();

        vm.prank(alice);
        vm.expectRevert(AntibodyVault.InsufficientProceeds.selector);
        vault.redeem(shares, alice, alice, 1_000e18 + 1);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // The classic ERC-4626 attack
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev First depositor mints one wei of shares and donates a fortune, hoping the next deposit
    ///      rounds down to nothing. OpenZeppelin's virtual shares make this cost the attacker far more
    ///      than it takes from the victim.
    function test_inflationAttack_doesNotPay() public {
        vm.prank(attacker);
        vault.deposit(1, attacker);
        vm.prank(attacker);
        token1.transfer(address(vault), 10_000e18);

        uint256 victimShares = _deposit(alice, 1_000e18);
        vm.prank(alice);
        uint256 back = vault.redeem(victimShares, alice, alice);

        assertGt(back, 999e18, "the victim keeps at least 99.9% of their deposit");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // End to end
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The whole life of a vault: two depositors, a curator deploying across both tiers, real
    ///      third-party trading earning fees, a move between pools, and everyone leaving. What comes
    ///      out must account for what went in plus what the pools earned.
    function test_endToEnd_depositDeployEarnMoveAndLeave() public {
        uint256 aliceShares = _deposit(alice, 2_000e18);
        uint256 bobShares = _deposit(bob, 1_000e18);
        _deployHalfIntoBothPools();
        _arbitrage();

        _trade(20, 400e18);
        _arbitrage();
        _ageThePriceRecord();

        // Move the 0.05% position into the 0.30% pool.
        uint128 inFine = _liquidityOf(fine, -600, 600);
        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](2);
        a[0] = _remove(0, -600, 600, inFine);
        a[1] = _add(1, -600, 600, inFine);
        vm.prank(curator);
        vault.rebalance(a);

        _trade(20, 400e18);
        _arbitrage();
        _ageThePriceRecord();

        uint256 a0 = token1.balanceOf(alice);
        uint256 b0 = token1.balanceOf(bob);
        vm.prank(alice);
        vault.redeem(aliceShares, alice, alice);
        vm.prank(bob);
        vault.redeem(bobShares, bob, bob);

        uint256 alicePaid = token1.balanceOf(alice) - a0;
        uint256 bobPaid = token1.balanceOf(bob) - b0;

        assertApproxEqRel(alicePaid, 2 * bobPaid, 0.01e18, "two-to-one in, two-to-one out");
        assertEq(vault.totalSupply(), 0, "everyone has left");
        // The 0.05% range was emptied by the move and the benchmark never held it (it opened empty),
        // so the vault forgot it; the 0.30% range was emptied by exits and stays listed.
        assertEq(vault.rangeCount(), 1, "an emptied range is forgotten");
        assertEq(_liquidityOf(standard, -600, 600) + _liquidityOf(fine, -600, 600), 0, "and are empty");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev Swap half the idle asset into token0, then put both into a ±600-tick range in each pool.
    function _deployHalfIntoBothPools() internal {
        uint256 idle = vault.totalAssets();
        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](3);
        a[0] = _swap(false, idle / 2); // token1 -> token0, in the price-source pool
        a[1] = _add(0, -600, 600, uint128(idle) * 7);
        a[2] = _add(1, -600, 600, uint128(idle) * 7);
        vm.prank(curator);
        vault.rebalance(a);
    }

    /// @dev The vault's holdings valued at spot instead of the price record — what a naive vault
    ///      would report. Built from the independently verified `PositionValue`.
    function _valueAtSpot() internal view returns (uint256) {
        (uint160 sqrtSpot,,,) = poolManager.getSlot0(fine.toId());
        uint256 a0 = poolManager.balanceOf(address(vault), fine.currency0.toId()) + token0.balanceOf(address(vault));
        uint256 a1 = poolManager.balanceOf(address(vault), fine.currency1.toId()) + token1.balanceOf(address(vault));
        PoolKey[2] memory pools = [fine, standard];
        for (uint256 i = 0; i < 2; i++) {
            (uint128 l, uint256 g0, uint256 g1) =
                poolManager.getPositionInfo(pools[i].toId(), address(vault), -600, 600, bytes32(0));
            (uint256 p0, uint256 p1) = PositionValue.principal(sqrtSpot, -600, 600, l);
            (uint256 f0, uint256 f1) = PositionValue.feesEarned(poolManager, pools[i].toId(), -600, 600, l, g0, g1);
            a0 += p0 + f0;
            a1 += p1 + f1;
        }
        return PositionValue.inToken1(a0, a1, sqrtSpot);
    }

    function _deposit(address who, uint256 assets) internal returns (uint256 shares) {
        vm.prank(who);
        shares = vault.deposit(assets, who);
    }

    function _liquidityOf(PoolKey memory key, int24 lower, int24 upper) internal view returns (uint128 liquidity) {
        (liquidity,,) = poolManager.getPositionInfo(key.toId(), address(vault), lower, upper, bytes32(0));
    }

    function _remove(uint8 pool, int24 lower, int24 upper, uint128 liquidity)
        internal
        pure
        returns (AntibodyVault.Action memory)
    {
        return AntibodyVault.Action(AntibodyVault.Op.Remove, pool, lower, upper, liquidity, false, 0);
    }

    function _add(uint8 pool, int24 lower, int24 upper, uint128 liquidity)
        internal
        pure
        returns (AntibodyVault.Action memory)
    {
        return AntibodyVault.Action(AntibodyVault.Op.Add, pool, lower, upper, liquidity, false, 0);
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal pure returns (AntibodyVault.Action memory) {
        return AntibodyVault.Action(AntibodyVault.Op.Swap, 0, 0, 0, 0, zeroForOne, uint128(amountIn));
    }

    function _openPool(PoolKey memory key) internal {
        poolManager.initialize(key, SQRT_PRICE_1_1);
        positionManager.mint(
            key,
            TickMath.minUsableTick(key.tickSpacing),
            TickMath.maxUsableTick(key.tickSpacing),
            200_000e18,
            type(uint128).max,
            type(uint128).max,
            makeAddr("background"),
            vm.getBlockTimestamp(),
            ""
        );
    }

    /// @dev What mainnet arbitrageurs do for free: trade the 0.30% pool back to the 0.05% pool's
    ///      price. Without it the two pools drift apart under one-sided flow, and the vault — correctly —
    ///      refuses to operate while its pools disagree by more than 1%. The Sepolia demo needs a bot
    ///      doing exactly this, for exactly that reason.
    function _arbitrage() internal {
        for (uint256 k = 0; k < 4; k++) {
            _nextBlock(12);
            (uint160 target,,,) = poolManager.getSlot0(fine.toId());
            (uint160 current,,,) = poolManager.getSlot0(standard.toId());
            uint128 liquidity = poolManager.getLiquidity(standard.toId());
            if (current < target) {
                uint256 amount = SqrtPriceMath.getAmount1Delta(current, target, liquidity, true);
                if (amount < 1e12) return;
                _swapAs(trader, standard, false, amount);
            } else if (current > target) {
                uint256 amount = SqrtPriceMath.getAmount0Delta(target, current, liquidity, true);
                if (amount < 1e12) return;
                _swapAs(trader, standard, true, amount);
            } else {
                return;
            }
        }
    }

    /// @dev Calm two-way trading across both pools, spread over blocks.
    function _trade(uint256 rounds, uint256 size) internal {
        for (uint256 i = 0; i < rounds; i++) {
            _nextBlock(12);
            _swapAs(trader, i % 4 < 2 ? fine : standard, i % 2 == 0, size);
        }
    }

    /// @dev Advance a full window with an ordinary-sized swap per block so the price record reaches
    ///      back far enough to be read and reflects where the price now sits. Ordinary-sized on
    ///      purpose: dust swaps would drag Antibody's size baseline toward zero, and the vault's own
    ///      exits would then be priced as anomalies.
    function _ageThePriceRecord() internal {
        for (uint256 i = 0; i < 12; i++) {
            _nextBlock(WINDOW / 10);
            _swapAs(trader, fine, i % 2 == 0, 100e18);
        }
    }

    function _swapAs(address who, PoolKey memory key, bool zeroForOne, uint256 amountIn) internal {
        vm.prank(who, who);
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", who, vm.getBlockTimestamp() + 1);
    }

    function _nextBlock(uint256 secondsLater) internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + secondsLater);
    }
}
