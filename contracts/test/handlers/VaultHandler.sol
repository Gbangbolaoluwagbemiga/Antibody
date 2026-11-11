// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";

import {AntibodyVault} from "../../src/AntibodyVault.sol";

/// @notice Drives the vault through histories nobody designed: entries, all three exits, curator
///         rebalances, outside trading, arbitrage and time, in any order.
/// @dev Every entry and exit is bracketed by a measurement of what one share is worth to the holders
///      who are *not* moving. If it ever falls, `dilutions` counts it — that is the vault's central
///      fairness claim, that whoever enters or leaves pays their own way. Calls that the vault
///      legitimately refuses (a price that has drifted, an exit larger than the pool can fill) are
///      caught and skipped rather than counted as failures.
contract VaultHandler is Test {
    using StateLibrary for IPoolManager;

    AntibodyVault public immutable vault;
    IPoolManager public immutable poolManager;
    IUniswapV4Router04 public immutable router;
    MockERC20 public immutable token0;
    MockERC20 public immutable token1;
    address public immutable curator;
    address public immutable trader;

    PoolKey internal fine;
    PoolKey internal standard;
    address[] internal depositors;

    uint256 public deposits;
    uint256 public redeems;
    uint256 public inKind;
    uint256 public withdraws;
    uint256 public rebalances;
    uint256 public trades;

    /// @dev Why the vault said no, by error selector — so a campaign that passes because every
    ///      interesting call was refused is visible rather than mistaken for coverage.
    mapping(bytes4 => uint256) public refusals;
    bytes4[] public refusalKinds;

    uint256 public crystallizations;
    uint256 public feesPaid;
    uint256 public unearnedFees; // a fee charged without rising above the high-water mark
    uint256 public overcharges; // a fee larger than the agreed share of this period's outperformance

    uint256 public dilutions;
    uint256 public worstDilutionWei;

    int24 internal constant LOWER = -600;
    int24 internal constant UPPER = 600;

    constructor(
        AntibodyVault vault_,
        IPoolManager poolManager_,
        IUniswapV4Router04 router_,
        PoolKey memory fine_,
        PoolKey memory standard_,
        MockERC20 token0_,
        MockERC20 token1_,
        address curator_,
        address trader_,
        address[] memory depositors_
    ) {
        vault = vault_;
        poolManager = poolManager_;
        router = router_;
        fine = fine_;
        standard = standard_;
        token0 = token0_;
        token1 = token1_;
        curator = curator_;
        trader = trader_;
        depositors = depositors_;
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Entries and exits — each one measured for dilution
    // ─────────────────────────────────────────────────────────────────────────────

    function deposit(uint256 who, uint256 amount) external {
        address actor = _depositor(who);
        amount = bound(amount, 1e18, 5_000e18);
        uint256 before = _perShare();
        uint256 stayers = vault.totalSupply();
        vm.prank(actor);
        try vault.deposit(amount, actor) {
            deposits++;
            _checkDilution(before, stayers);
        } catch (bytes memory reason) {
            _refused(reason);
        }
    }

    function redeem(uint256 who, uint256 fraction) external {
        address actor = _depositor(who);
        uint256 shares = _slice(actor, fraction);
        if (shares == 0) return;
        uint256 before = _perShare();
        vm.prank(actor);
        try vault.redeem(shares, actor, actor) {
            redeems++;
            _checkDilution(before, vault.totalSupply());
        } catch {}
    }

    function redeemInKind(uint256 who, uint256 fraction) external {
        address actor = _depositor(who);
        uint256 shares = _slice(actor, fraction);
        if (shares == 0) return;
        uint256 before = _perShare();
        vm.prank(actor);
        try vault.redeemInKind(shares, actor, actor) {
            inKind++;
            _checkDilution(before, vault.totalSupply());
        } catch {}
    }

    function withdraw(uint256 who, uint256 fraction) external {
        address actor = _depositor(who);
        uint256 amount = (vault.maxWithdraw(actor) * bound(fraction, 1, 100)) / 100;
        if (amount == 0) return;
        uint256 before = _perShare();
        vm.prank(actor);
        try vault.withdraw(amount, actor, actor) {
            withdraws++;
            _checkDilution(before, vault.totalSupply());
        } catch {}
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // The curator
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev One of three moves a real curator makes: buy some token0 with idle asset, put idle
    ///      capital to work in a pool, or move liquidity from one pool to the other.
    function rebalance(uint256 seed) external {
        AntibodyVault.Action[] memory a;
        uint256 kind = seed % 3;
        uint8 pool = uint8((seed >> 8) % 2);

        if (kind == 0) {
            uint256 idle1 = poolManager.balanceOf(address(vault), standard.currency1.toId());
            uint256 amount = (idle1 * bound(seed >> 16, 1, 10)) / 100;
            if (amount < 1e15) return;
            a = new AntibodyVault.Action[](1);
            // token1 (the asset) -> token0: zeroForOne is false.
            a[0] = AntibodyVault.Action(AntibodyVault.Op.Swap, 0, 0, 0, 0, false, uint128(amount));
        } else if (kind == 1) {
            uint128 liquidity = _affordableLiquidity(pool == 0 ? fine : standard);
            if (liquidity == 0) return;
            a = new AntibodyVault.Action[](1);
            a[0] = AntibodyVault.Action(AntibodyVault.Op.Add, pool, LOWER, UPPER, liquidity, false, 0);
        } else {
            (uint128 held,,) = poolManager.getPositionInfo(
                (pool == 0 ? fine : standard).toId(), address(vault), LOWER, UPPER, bytes32(0)
            );
            uint128 moving = uint128((uint256(held) * bound(seed >> 16, 1, 100)) / 100);
            if (moving == 0) return;
            a = new AntibodyVault.Action[](2);
            a[0] = AntibodyVault.Action(AntibodyVault.Op.Remove, pool, LOWER, UPPER, moving, false, 0);
            a[1] = AntibodyVault.Action(AntibodyVault.Op.Add, 1 - pool, LOWER, UPPER, moving, false, 0);
        }

        vm.prank(curator);
        try vault.rebalance(a) {
            rebalances++;
        } catch (bytes memory reason) {
            _refused(reason);
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // The world outside the vault
    // ─────────────────────────────────────────────────────────────────────────────

    function trade(uint256 seed) external {
        _nextBlock(bound(seed >> 32, 2, 30));
        PoolKey memory key = seed % 2 == 0 ? fine : standard;
        _swap(key, (seed >> 1) % 2 == 0, bound(seed >> 8, 10e18, 800e18));
        trades++;
    }

    /// @dev Time passes with ordinary two-way flow, and arbitrage keeps the pools together — what
    ///      the real world does for free between the moments anyone looks at the vault.
    function passTime(uint256 seed) external {
        _passTime(seed);
    }

    /// @dev Jump to the end of the fee period, let the world settle, and close it — checking the fee
    ///      against the contract's own numbers.
    function crystallize(uint256 seed) external {
        uint256 end = uint256(vault.epochStart()) + vault.epochLength();
        if (vm.getBlockTimestamp() < end) {
            vm.warp(end);
            vm.roll(vm.getBlockNumber() + 1);
        }
        _passTime(seed);

        int256 markBefore = vault.highWaterMark();
        uint256 supply = vault.totalSupply();
        uint256 nav = supply == 0 ? 0 : vault.totalAssets();
        uint256 bench = supply == 0 ? 0 : vault.benchmarkAssets();

        try vault.crystallize() returns (uint256 feeShares) {
            crystallizations++;
            if (feeShares == 0) return;
            feesPaid++;
            if (vault.cumulativeExcessPerShare() <= markBefore) unearnedFees++;
            uint256 feeValue = vault.convertToAssets(feeShares);
            uint256 allowed = nav > bench ? ((nav - bench) * vault.performanceFeeBps()) / 10_000 : 0;
            if (feeValue > allowed + 2) overcharges++;
        } catch (bytes memory reason) {
            _refused(reason);
        }
    }

    function _passTime(uint256 seed) internal {
        uint256 steps = bound(seed, 2, 12);
        for (uint256 i = 0; i < steps; i++) {
            _nextBlock(60);
            _swap(fine, i % 2 == 0, 100e18);
        }
        arbitrage();
    }

    function arbitrage() public {
        for (uint256 k = 0; k < 4; k++) {
            _nextBlock(12);
            (uint160 target,,,) = poolManager.getSlot0(fine.toId());
            (uint160 current,,,) = poolManager.getSlot0(standard.toId());
            uint128 liquidity = poolManager.getLiquidity(standard.toId());
            if (current < target) {
                uint256 amount = SqrtPriceMath.getAmount1Delta(current, target, liquidity, true);
                if (amount < 1e12) return;
                _swap(standard, false, amount);
            } else if (current > target) {
                uint256 amount = SqrtPriceMath.getAmount0Delta(target, current, liquidity, true);
                if (amount < 1e12) return;
                _swap(standard, true, amount);
            } else {
                return;
            }
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────

    function _refused(bytes memory reason) internal {
        bytes4 sel = reason.length >= 4 ? bytes4(reason) : bytes4(0);
        if (refusals[sel] == 0) refusalKinds.push(sel);
        refusals[sel]++;
    }

    function refusalKindCount() external view returns (uint256) {
        return refusalKinds.length;
    }

    function depositorCount() external view returns (uint256) {
        return depositors.length;
    }

    function depositorAt(uint256 i) external view returns (address) {
        return depositors[i];
    }

    /// @dev What one share is worth to everyone else. Only meaningful while someone holds shares.
    function _perShare() internal view returns (uint256) {
        if (vault.totalSupply() == 0) return 0;
        return vault.convertToAssets(1e24);
    }

    /// @param before What 1e24 shares were worth before the entry or exit.
    /// @param stayers The shares held by everyone *not* entering or leaving.
    /// @dev What counts is money, not a ratio: the per-share drop times the shares the stayers still
    ///      hold, in wei of the asset. A ratio alone misleads at dust scale — the first campaign to
    ///      run this found a vault left holding 4 wei against 482,007 share-units after a full exit,
    ///      where one more slice swung the per-share ratio by a fifth while moving a fraction of a
    ///      wei. Allowed: one wei, plus one part in 10^15 of what the stayers hold — rounding, which
    ///      two integer divisions and OpenZeppelin's virtual shares make unavoidable.
    function _checkDilution(uint256 before, uint256 stayers) internal {
        if (before == 0 || stayers == 0 || vault.totalSupply() == 0) return;
        uint256 afterwards = vault.convertToAssets(1e24);
        if (afterwards >= before) return;

        uint256 lostWei = ((before - afterwards) * stayers) / 1e24;
        uint256 heldWei = (before * stayers) / 1e24;
        if (lostWei > 1 + heldWei / 1e15) {
            dilutions++;
            if (lostWei > worstDilutionWei) worstDilutionWei = lostWei;
        }
    }

    function _slice(address actor, uint256 fraction) internal view returns (uint256) {
        return (vault.balanceOf(actor) * bound(fraction, 1, 100)) / 100;
    }

    function _affordableLiquidity(PoolKey memory key) internal view returns (uint128) {
        uint256 idle0 = poolManager.balanceOf(address(vault), key.currency0.toId());
        uint256 idle1 = poolManager.balanceOf(address(vault), key.currency1.toId());
        (uint160 spot,,,) = poolManager.getSlot0(key.toId());
        return LiquidityAmounts.getLiquidityForAmounts(
            spot,
            TickMath.getSqrtPriceAtTick(LOWER),
            TickMath.getSqrtPriceAtTick(UPPER),
            (idle0 * 9) / 10,
            (idle1 * 9) / 10
        );
    }

    function _depositor(uint256 who) internal view returns (address) {
        return depositors[who % depositors.length];
    }

    function _swap(PoolKey memory key, bool zeroForOne, uint256 amountIn) internal {
        vm.prank(trader, trader);
        router.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", trader, vm.getBlockTimestamp() + 1);
    }

    function _nextBlock(uint256 secondsLater) internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + secondsLater);
    }
}
