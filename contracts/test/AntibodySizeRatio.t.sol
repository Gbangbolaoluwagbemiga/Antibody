// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";
import {IAntibodySignal} from "../src/interfaces/IAntibodySignal.sol";

/// @notice Regression suite for the defect a UHI10 judge named in `sizeRatio`.
///
/// @dev Every other suite in this repository runs on two 18-decimal tokens priced at parity, and
///      that is exactly why none of them caught this. With equal units and a price of one, "amount
///      divided by liquidity" reads the same whichever token the amount is in, so the bug has no
///      way to show itself.
///
///      This pool is shaped like the real thing instead: an 18-decimal asset against a 6-decimal
///      one, at roughly 3,000 to 1. One WETH is 1e18 raw units; the 3,000 USDC it is worth is 3e9.
///      The same trade, nine orders of magnitude apart, depending only on which side it was
///      quoted from. Folded into one average, the mean lands between two populations that never
///      overlap and the detector goes blind in both directions.
///
///      Each test below states a property of the *trade*, never of the token it happened to be
///      denominated in.
contract AntibodySizeRatioTest is BaseTest {
    using EasyPosm for *;
    using StateLibrary for IPoolManager;

    AntibodyHook internal hook;
    PoolKey internal key;
    PoolId internal poolId;

    MockERC20 internal weth;
    MockERC20 internal usdc;
    /// @dev Token order is decided by address, so the suite must hold in either order.
    bool internal wethIsToken0;

    address internal owner = makeAddr("owner");
    address internal honest = makeAddr("honest");
    address internal other = makeAddr("other");
    address internal whale = makeAddr("whale");

    uint256 internal constant ONE_WETH = 1e18;
    /// @dev What one WETH is worth at the pool's opening price, to well under one percent.
    uint256 internal constant ONE_WETH_IN_USDC = 3_000e6;

    /// @dev sqrt(1,000 WETH x 3,000,000 USDC) in raw units. Reserves of 1,000 WETH and 3m USDC.
    uint128 internal constant LIQUIDITY = 5.477e16;

    function setUp() public {
        deployArtifactsAndLabel();

        weth = _deployToken("Wrapped Ether", "WETH", 18);
        usdc = _deployToken("USD Coin", "USDC", 6);
        wethIsToken0 = address(weth) < address(usdc);

        (Currency currency0, Currency currency1) = wethIsToken0
            ? (Currency.wrap(address(weth)), Currency.wrap(address(usdc)))
            : (Currency.wrap(address(usdc)), Currency.wrap(address(weth)));

        uint160 flags = AntibodyFlags.FLAGS;
        address hookAddress = address(flags ^ (0x4444 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(poolManager, owner), hookAddress);
        hook = AntibodyHook(hookAddress);

        key = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(hookAddress)
        });
        poolId = key.toId();

        // 1.0001^-196260 is 3.0e-9 raw USDC-per-raw-WETH, which is 3,000 USDC per WETH. The sign
        // flips with the token order.
        int24 openingTick = wethIsToken0 ? int24(-196_260) : int24(196_260);
        poolManager.initialize(key, TickMath.getSqrtPriceAtTick(openingTick));

        positionManager.mint(
            key,
            TickMath.minUsableTick(key.tickSpacing),
            TickMath.maxUsableTick(key.tickSpacing),
            LIQUIDITY,
            type(uint128).max,
            type(uint128).max,
            address(this),
            vm.getBlockTimestamp(),
            ""
        );

        _fund(honest);
        _fund(other);
        _fund(whale);

        vm.roll(1_000);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // The measure itself
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The defect, stated as directly as it can be. One WETH and the USDC it is worth are the
    ///      same trade. They must score the same.
    function test_equalValue_scoresEqually_whicheverTokenItIsQuotedIn() public view {
        (,, uint256 scoreInWeth,) = hook.quote(poolId, honest, wethIsToken0, ONE_WETH);
        (,, uint256 scoreInUsdc,) = hook.quote(poolId, honest, !wethIsToken0, ONE_WETH_IN_USDC);

        assertApproxEqRel(scoreInWeth, scoreInUsdc, 0.01e18, "one trade, two units, two scores");
    }

    /// @dev The score is a pure number: the fraction of the pool's reserves the trade represents.
    ///      One WETH against 1,000 in reserve is a thousandth, and it should say so.
    function test_score_isTheFractionOfReserves() public view {
        (,, uint256 score,) = hook.quote(poolId, honest, wethIsToken0, ONE_WETH);

        assertApproxEqRel(score, 1e15, 0.02e18, "1 WETH of 1,000 in reserve is 0.1%");
    }

    /// @dev Exact-output swaps name the token being *bought*, so the amount sits in the opposite
    ///      currency from the equivalent exact-input swap. Paying USDC for exactly one WETH and
    ///      selling the USDC that buys about one WETH are the same trade.
    function test_exactOutput_scoresTheSameAsTheEquivalentExactInput() public {
        _sellUsdc(honest, ONE_WETH_IN_USDC);

        vm.roll(vm.getBlockNumber() + 1);
        _buyExactWeth(other, ONE_WETH);

        (,, uint64 exactInScore) = hook.traderRecords(poolId, honest);
        (,, uint64 exactOutScore) = hook.traderRecords(poolId, other);

        assertApproxEqRel(uint256(exactOutScore), uint256(exactInScore), 0.02e18, "same trade, scored twice");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // What the measure is for
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev After balanced two-way flow the mean must describe the typical trade. Under the old
    ///      measure it sat between two unit systems and described nothing that ever happened.
    function test_baseline_describesTheTypicalTrade() public {
        _calibrate();

        (uint64 mean,,,,) = hook.baselines(poolId);

        // Calibration trades run from 0.5 to 2 WETH against 1,000 in reserve.
        assertGt(mean, 0.4e15, "mean below every trade the pool has seen");
        assertLt(mean, 2.1e15, "mean above every trade the pool has seen");
    }

    /// @dev The property the judge said was lost: an outsized trade must be an anomaly from
    ///      either side of the book. Charged to a trader who is back in the pool within the decay
    ///      window — size alone is not toxicity (see the backtest), a burst of it is.
    function test_sizeAnomaly_firesOnAWhale_inEitherToken() public {
        _calibrate();
        _sellWeth(whale, ONE_WETH / 10); // the whale has just traded here
        vm.roll(vm.getBlockNumber() + 1);

        (IAntibodySignal.Signal sellingWeth,,,) = hook.quote(poolId, whale, wethIsToken0, 20 * ONE_WETH);
        (IAntibodySignal.Signal sellingUsdc,,,) = hook.quote(poolId, whale, !wethIsToken0, 20 * ONE_WETH_IN_USDC);

        assertEq(uint8(sellingWeth), uint8(IAntibodySignal.Signal.SizeAnomaly), "20x trade in WETH went unseen");
        assertEq(uint8(sellingUsdc), uint8(IAntibodySignal.Signal.SizeAnomaly), "20x trade in USDC went unseen");
    }

    /// @dev The same whale, arriving alone, pays the base fee. Replaying a day of mainnet flow showed
    ///      the ungated rule charging the trades that carried 47% of all volume — mostly aggregator
    ///      flow, which would leave rather than pay. A single large trade is ordinary; a burst is not.
    function test_loneWhale_paysTheBaseFee_inEitherToken() public {
        _calibrate();
        vm.roll(vm.getBlockNumber() + hook.DECAY_WINDOW() + 1);
        _assertBaseFeeOnly(wethIsToken0, 20 * ONE_WETH, "a lone WETH whale is not charged for size");
        _assertBaseFeeOnly(!wethIsToken0, 20 * ONE_WETH_IN_USDC, "nor a lone USDC whale");
    }

    function _assertBaseFeeOnly(bool zeroForOne, uint256 amount, string memory why) internal view {
        (IAntibodySignal.Signal signal, uint24 fee,,) = hook.quote(poolId, whale, zeroForOne, amount);
        assertEq(uint8(signal), uint8(IAntibodySignal.Signal.None), why);
        assertEq(fee, hook.baseFeeOf(poolId), why);
    }

    /// @dev And the converse, so the fix cannot be satisfied by firing on everything.
    function test_ordinaryTrade_isNotFlagged_inEitherToken() public {
        _calibrate();
        vm.roll(vm.getBlockNumber() + 1);

        (IAntibodySignal.Signal sellingWeth,,,) = hook.quote(poolId, whale, wethIsToken0, ONE_WETH);
        (IAntibodySignal.Signal sellingUsdc,,,) = hook.quote(poolId, whale, !wethIsToken0, ONE_WETH_IN_USDC);

        assertEq(uint8(sellingWeth), uint8(IAntibodySignal.Signal.None), "ordinary WETH trade flagged");
        assertEq(uint8(sellingUsdc), uint8(IAntibodySignal.Signal.None), "ordinary USDC trade flagged");
    }

    /// @dev The whale, executed rather than quoted, paying USDC for an exact amount of WETH. This
    ///      is the path where the old measure was wrong twice over.
    function test_sizeAnomaly_firesOnAnExecutedExactOutputWhale() public {
        _calibrate();
        _sellWeth(whale, ONE_WETH / 10); // back within the window
        vm.roll(vm.getBlockNumber() + 1);

        vm.expectEmit(true, true, false, false, address(hook));
        emit IAntibodySignal.ToxicFlowDetected(poolId, whale, IAntibodySignal.Signal.SizeAnomaly, 0, 0, 0);
        _buyExactWeth(whale, 20 * ONE_WETH);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────────────────────────────────────

    function _deployToken(string memory name, string memory symbol, uint8 decimals)
        internal
        returns (MockERC20 token)
    {
        token = new MockERC20(name, symbol, decimals);
        token.mint(address(this), 1e30);

        token.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token), address(positionManager), type(uint160).max, type(uint48).max);
        permit2.approve(address(token), address(poolManager), type(uint160).max, type(uint48).max);
    }

    function _fund(address who) internal {
        weth.mint(who, 10_000e18);
        usdc.mint(who, 30_000_000e6);

        vm.startPrank(who);
        weth.approve(address(swapRouter), type(uint256).max);
        usdc.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _sellWeth(address who, uint256 amountIn) internal {
        vm.prank(who, who);
        swapRouter.swapExactTokensForTokens(amountIn, 0, wethIsToken0, key, "", who, vm.getBlockTimestamp() + 1);
    }

    function _sellUsdc(address who, uint256 amountIn) internal {
        vm.prank(who, who);
        swapRouter.swapExactTokensForTokens(amountIn, 0, !wethIsToken0, key, "", who, vm.getBlockTimestamp() + 1);
    }

    function _buyExactWeth(address who, uint256 amountOut) internal {
        vm.prank(who, who);
        swapRouter.swapTokensForExactTokens(
            amountOut, type(uint128).max, !wethIsToken0, key, "", who, vm.getBlockTimestamp() + 1
        );
    }

    /// @dev Balanced two-way flow in mixed sizes, half quoted in each token, so the baseline has a
    ///      real spread and neither direction dominates it.
    function _calibrate() internal {
        uint256 swaps = uint256(hook.minSamples()) + 12;
        for (uint256 i = 0; i < swaps; i++) {
            vm.roll(vm.getBlockNumber() + 1);
            uint256 halves = (i % 4) + 1; // 0.5, 1, 1.5, 2 WETH-equivalents
            if (i % 2 == 0) {
                _sellWeth(honest, (ONE_WETH * halves) / 2);
            } else {
                _sellUsdc(honest, (ONE_WETH_IN_USDC * halves) / 2);
            }
        }
    }
}
