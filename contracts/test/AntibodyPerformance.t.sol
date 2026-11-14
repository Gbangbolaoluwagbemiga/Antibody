// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {VaultHarness} from "./utils/VaultHarness.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {PositionValue} from "../src/libraries/PositionValue.sol";

/// @notice The submission's core claim, end to end: a curator is paid for beating doing nothing,
///         and for nothing else.
///
/// @dev Two pools on one pair. Trading flow is steered into one of them so that *where* the capital
///      sits decides what it earns — which is precisely the decision a curator is paid to make.
///      Each test states one sentence the README will make and stages it with real trading.
contract AntibodyPerformanceTest is VaultHarness {
    using StateLibrary for IPoolManager;

    // ─────────────────────────────────────────────────────────────────────────────
    // The benchmark starts where the vault stands
    // ─────────────────────────────────────────────────────────────────────────────

    function test_benchmark_equalsTheVault_whenAPeriodOpens() public {
        _openFirstPeriodIn(0);
        assertApproxEqAbs(vault.benchmarkAssets(), vault.totalAssets(), 2, "the book opens worth exactly the vault");
        assertEq(vault.bookLength(), 1, "one frozen position");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Nothing is paid for doing nothing — or for money moving in and out
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The benchmark *is* doing nothing. A curator who does nothing matches it to the wei,
    ///      however much the pools trade, and is paid nothing.
    function test_curatorWhoDoesNothing_isPaidNothing() public {
        _openFirstPeriodIn(0);
        _flow(fine, 30, 600e18);
        _flow(standard, 30, 600e18);
        _endPeriod();

        assertApproxEqAbs(vault.totalAssets(), vault.benchmarkAssets(), 4, "matched to the wei");
        assertEq(vault.crystallize(), 0, "no fee for doing nothing");
    }

    /// @dev Deposits and exits are not skill. The benchmark takes every deposit and loses every exit
    ///      exactly as the vault does, so the gap between them does not move.
    function test_entriesAndExits_areNotCountedAsPerformance() public {
        _openFirstPeriodIn(0);
        _deposit(bob, 5_000e18);
        _flow(fine, 15, 600e18);

        uint256 aliceShares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem((aliceShares * 3) / 10, alice, alice);
        _flow(standard, 15, 600e18);
        _endPeriod();

        uint256 nav = vault.totalAssets();
        uint256 bench = vault.benchmarkAssets();
        uint256 gap = nav > bench ? nav - bench : bench - nav;
        assertLe(gap, nav / 1e12 + 10, "entries and exits moved the gap by no more than rounding");
        assertEq(vault.crystallize(), 0, "and earned the curator nothing");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Real outperformance is paid, at the agreed rate, once
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The curator moves the capital to where the flow is. The benchmark stays where it was.
    ///      The vault out-earns its benchmark, and the curator receives shares worth exactly 20% of
    ///      the outperformance per share above the high-water mark.
    function test_outperformance_isPaidAtTheAgreedRate() public {
        _openFirstPeriodIn(0);
        _move(0, 1);
        _flow(standard, 40, 800e18);
        _endPeriod();

        uint256 supply = vault.totalSupply();
        uint256 nav = vault.totalAssets();
        int256 excess = int256(nav) - int256(vault.benchmarkAssets());
        assertGt(excess, 0, "moving to the flow beat staying put");

        int256 cumulative = vault.cumulativeExcessPerShare() + (excess * 1e36) / int256(supply);
        uint256 expectedFee = (uint256(cumulative - vault.highWaterMark()) * supply / 1e36) * FEE_BPS / 10_000;

        // The curator may already hold shares from the first period, where deploying idle capital
        // into an earning pool beat a benchmark that was all idle cash — so measure the change.
        uint256 heldBefore = vault.balanceOf(curator);
        uint256 feeShares = vault.crystallize();
        assertGt(feeShares, 0);
        assertEq(vault.balanceOf(curator) - heldBefore, feeShares, "paid in shares, to the curator");
        assertApproxEqRel(vault.convertToAssets(feeShares), expectedFee, 1e9, "worth exactly the fee");
        assertApproxEqRel(expectedFee, (uint256(excess) * FEE_BPS) / 10_000, 0.01e18, "which is 20% of the outperformance");
    }

    /// @dev A curator who loses to doing nothing is paid nothing, and must earn the loss back before
    ///      the next fee: recovering half the deficit pays nothing either.
    function test_underperformance_paysNothing_andMustBeEarnedBack() public {
        _openFirstPeriodIn(1); // the book starts where the flow will be

        // Period: move away from the flow. Lose.
        _move(1, 0);
        _flow(standard, 40, 800e18);
        _endPeriod();
        assertEq(vault.crystallize(), 0, "no fee for underperforming");
        assertLt(vault.cumulativeExcessPerShare(), vault.highWaterMark(), "the deficit is remembered");

        // Period: move back to the flow and win back about half of it.
        _move(0, 1);
        _flow(standard, 20, 800e18);
        _endPeriod();
        assertEq(vault.crystallize(), 0, "recovering part of a loss is not outperformance");
        assertLt(vault.cumulativeExcessPerShare(), vault.highWaterMark(), "still under water");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Wash trading cannot buy a fee
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev A curator who wash-trades a pool the benchmark also sits in creates no outperformance at
    ///      all: the benchmark earns the same fees per unit of liquidity.
    function test_washTrading_whereTheBenchmarkAlsoIs_createsNoFee() public {
        _openFirstPeriodIn(1);
        _wash(standard, 30, 3_000e18);
        _endPeriod();
        assertApproxEqAbs(vault.totalAssets(), vault.benchmarkAssets(), 4, "both earned the same wash fees");
        assertEq(vault.crystallize(), 0);
    }

    /// @dev The other way round: move the vault into a pool the benchmark is not in, then wash-trade
    ///      it. The vault does out-earn its benchmark — and the curator pays every wash fee while
    ///      receiving 20% of the vault's slice of them back. It must cost more than it pays.
    function test_washTrading_intoAPoolOfYourOwn_costsMoreThanItPays() public {
        _openFirstPeriodIn(0);
        _move(0, 1);

        uint160 sqrtRecord = TickMath.getSqrtPriceAtTick(vault.priceRecordTick());
        uint256 walletBefore =
            PositionValue.inToken1(token0.balanceOf(curator), token1.balanceOf(curator), sqrtRecord);
        _wash(standard, 30, 3_000e18);
        _endPeriod();
        sqrtRecord = TickMath.getSqrtPriceAtTick(vault.priceRecordTick());
        uint256 walletAfter = PositionValue.inToken1(token0.balanceOf(curator), token1.balanceOf(curator), sqrtRecord);

        uint256 feeShares = vault.crystallize();
        uint256 earned = vault.convertToAssets(feeShares);
        uint256 spent = walletBefore - walletAfter;

        assertGt(earned, 0, "the wash did produce outperformance");
        assertGt(spent, earned * 3, "and cost the curator several times what it paid them");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Mechanics
    // ─────────────────────────────────────────────────────────────────────────────

    function test_crystallize_waitsForThePeriodToEnd() public {
        _deposit(alice, 1_000e18);
        vm.expectRevert(AntibodyVault.EpochNotOver.selector);
        vault.crystallize();
    }

    function test_crystallize_isOpenToAnyone() public {
        _openFirstPeriodIn(0);
        _endPeriod();
        vm.prank(makeAddr("anyone"));
        vault.crystallize();
        assertEq(vault.epochStart(), vm.getBlockTimestamp(), "a new period opened");
    }

    /// @dev Found by replaying a day of mainnet flow (AntibodyBacktest). The benchmark earns fees
    ///      through the pool's fee-growth counters for the ranges it froze. If the curator empties
    ///      one of those ranges and nobody else has liquidity on its ticks, v4 clears the ticks; when
    ///      they are initialised again, their counters restart by convention and the benchmark's
    ///      fees for that range jump by an arbitrary amount. The replay produced a benchmark of
    ///      3.8e56. So a range the benchmark holds keeps one unit of liquidity until the period ends.
    function test_benchmark_staysHonest_whenTheCuratorLeavesAndReturnsToItsRange() public {
        _openFirstPeriodIn(0); // the book now holds the 0.05% range [LOWER, UPPER]
        _move(0, 1); // leave it entirely...
        assertEq(_liquidityOf(fine), 1, "one unit stays behind, keeping the ticks alive");
        assertEq(vault.rangeCount(), 2, "so the range is still listed");

        _flow(fine, 20, 600e18); // ...while the price trades through it...
        _move(1, 0); // ...and come back, initialising nothing anew.
        _flow(fine, 20, 600e18);
        _endPeriod();

        uint256 nav = vault.totalAssets();
        uint256 bench = vault.benchmarkAssets();
        // Same range at both ends of the period; the vault only missed what the 0.05% range earned
        // while it sat in the 0.30% pool. Nowhere near an arbitrary jump.
        assertApproxEqRel(bench, nav, 0.02e18, "the benchmark is a sane number");

        vault.crystallize(); // the next book holds the 0.05% range again

        _move(0, 1);
        assertEq(_liquidityOf(fine), 1, "left again, one unit kept for the new book");
        _endPeriod();
        vault.crystallize();
        assertEq(_liquidityOf(fine), 0, "once no benchmark needs it, the unit is swept");
        assertEq(vault.rangeCount(), 1, "and the range forgotten");
    }

    function _liquidityOf(PoolKey memory key) internal view returns (uint128 l) {
        (l,,) = poolManager.getPositionInfo(key.toId(), address(vault), LOWER, UPPER, bytes32(0));
    }

    function test_feeRate_andPeriod_areBounded() public {
        vm.expectRevert(AntibodyVault.FeeTooHigh.selector);
        _newVault(3_001, 1 days);
        vm.expectRevert(AntibodyVault.EpochOutOfBounds.selector);
        _newVault(FEE_BPS, 59 minutes);
        vm.expectRevert(AntibodyVault.EpochOutOfBounds.selector);
        _newVault(FEE_BPS, 91 days);
    }

}
