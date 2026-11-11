// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";

/// @notice The hook's price memory: the number the vault values everything at.
///
/// @dev Uniswap v4 ships no price oracle. A vault that values its shares at the pool's spot price
///      can be robbed by anyone who moves that price for one transaction: deposit cheap, withdraw
///      dear, or inflate the performance fee a curator is paid. So the hook records the price once
///      per block, before any swap in that block runs, and caps how far a single observation may
///      move. Two consequences, each tested here:
///
///        - a price pushed and pulled back inside one block never reaches the record at all;
///        - a price pushed and *held* reaches it at a bounded rate, so faking an average costs time
///          as well as capital.
///
///      The write path is OpenZeppelin's packaging of Panoptic's truncated oracle, used as-is.
contract AntibodyOracleTest is BaseTest {
    using EasyPosm for *;
    using StateLibrary for IPoolManager;

    AntibodyHook internal hook;
    PoolKey internal key;
    PoolId internal poolId;

    address internal trader = makeAddr("trader");
    address internal attacker = makeAddr("attacker");

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    function setUp() public {
        deployArtifactsAndLabel();
        (Currency currency0, Currency currency1) = deployCurrencyPair();

        address hookAddress = address(AntibodyFlags.FLAGS ^ (0x5555 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(poolManager, address(this)), hookAddress);
        hook = AntibodyHook(hookAddress);

        key = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hookAddress));
        poolId = key.toId();

        vm.warp(1_000_000);
        vm.roll(1_000);
        poolManager.initialize(key, SQRT_PRICE_1_1);

        positionManager.mint(
            key,
            TickMath.minUsableTick(60),
            TickMath.maxUsableTick(60),
            100_000e18,
            type(uint128).max,
            type(uint128).max,
            address(this),
            vm.getBlockTimestamp(),
            ""
        );

        _fund(trader, currency0, currency1);
        _fund(attacker, currency0, currency1);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Recording
    // ─────────────────────────────────────────────────────────────────────────────

    function test_initialize_seedsTheFirstObservation() public view {
        (uint16 index, uint16 cardinality, uint16 cardinalityNext) = hook.stateById(poolId);
        assertEq(index, 0);
        assertEq(cardinality, 1);
        assertEq(cardinalityNext, 1);

        (uint32 blockTimestamp,,,, bool initialized) = hook.observationsById(poolId, 0);
        assertTrue(initialized, "a pool must open with a price on record");
        assertEq(blockTimestamp, uint32(vm.getBlockTimestamp()));
    }

    /// @dev One record per block, however busy the block. A second write in the same block would
    ///      let whoever trades last in it choose what the record says.
    function test_record_isWrittenAtMostOncePerBlock() public {
        hook.increaseObservationCardinalityNext(8, poolId);
        _nextBlock(12);

        _swap(trader, true, 1e18);
        (uint16 afterFirst,,) = hook.stateById(poolId);
        _swap(trader, false, 1e18);
        _swap(trader, true, 1e18);
        (uint16 afterThird,,) = hook.stateById(poolId);

        assertEq(afterFirst, 1, "first swap of a block records");
        assertEq(afterThird, afterFirst, "later swaps in the same block must not");
    }

    function test_cardinality_cannotBeRaisedForAPoolThatDoesNotExist() public {
        PoolKey memory ghost = key;
        ghost.tickSpacing = 10;
        vm.expectRevert(AntibodyHook.PoolNotInitialized.selector);
        hook.increaseObservationCardinalityNext(8, ghost.toId());
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // What the record is worth
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The baseline: a price that sits still averages to itself.
    function test_average_ofAHeldPrice_isThatPrice() public {
        hook.increaseObservationCardinalityNext(16, poolId);
        _nextBlock(12);
        _swap(trader, true, 500e18); // move off parity so the answer is not trivially zero
        int24 held = _tick();

        _nextBlock(600);
        _swap(trader, true, 1); // a dust swap, only to make the hook write

        assertEq(_meanTruncatedTick(600), held, "a held price must average to itself");
    }

    /// @dev The central property. An attacker who pushes the price and pulls it back inside one
    ///      block has moved spot, and spot is all a naive vault reads. The record never saw it.
    function test_average_ignoresAPushAndPullInsideOneBlock() public {
        hook.increaseObservationCardinalityNext(16, poolId);
        _nextBlock(600);
        _swap(trader, true, 1);
        int24 calm = _tick();

        _nextBlock(12);
        _swap(trader, true, 1); // the block's record is written here, at the calm price
        BalanceDelta push = _swap(attacker, true, 20_000e18);
        assertLt(_tick(), calm - 1_000, "the attack really did move spot");
        // Unwind with exactly what the push paid out. Selling back the original 20,000 instead would
        // overshoot past where the price started and *hold* it there — a real price, which the record
        // should and does report. That is the next test, not this one.
        int24 pushed = _tick();
        _swap(attacker, false, uint256(int256(push.amount1())));
        // The round trip paid fees — Antibody's penalties included — and those stay in the pool, so
        // spot settles a few ticks short of where it started. That settled price is real and held.
        int24 settled = _tick();
        assertApproxEqAbs(int256(settled), int256(calm), 50, "the unwind returned spot near where it started");

        _nextBlock(600);
        _swap(trader, true, 1);

        // So the honest claim: the average lies between the calm and settled prices — both genuinely
        // held — and nowhere near the thousands-of-ticks extreme that spot visited inside the block.
        int24 mean = _meanTruncatedTick(1_200);
        int24 lo = calm < settled ? calm : settled;
        int24 hi = calm < settled ? settled : calm;
        assertGe(mean, lo, "average below anything genuinely held");
        assertLe(mean, hi, "average above anything genuinely held");
        assertGt(int256(mean) - int256(pushed), 1_000, "the in-block extreme must not reach the average");
    }

    /// @dev A push that is *held* into the next block is a real price, and it does get recorded. The
    ///      truncated record moves toward it no faster than `MAX_ABS_TICK_DELTA` per observation, so
    ///      a fake average costs the attacker the price impact for as many blocks as it takes.
    function test_truncatedRecord_followsAHeldPushAtABoundedRate() public {
        hook.increaseObservationCardinalityNext(16, poolId);
        _nextBlock(12);
        _swap(trader, true, 1); // writes observation 1
        (, int24 lastRecorded,,,) = hook.observationsById(poolId, 1);

        _swap(attacker, true, 20_000e18);
        int24 pushed = _tick();
        int24 cap = hook.MAX_ABS_TICK_DELTA();
        assertGt(int256(lastRecorded) - int256(pushed), int256(cap), "the push must exceed one step to test anything");

        _nextBlock(1);
        _swap(trader, true, 1); // writes observation 2, at the pushed price

        // The cap is measured from the last *recorded* (truncated) tick, not from spot. Comparing
        // against spot was the first draft of this test, and it was off by one for that reason.
        (, int24 recorded,,,) = hook.observationsById(poolId, 2);
        assertEq(recorded, lastRecorded - cap, "one observation moves the truncated record by exactly the cap");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // It must never cost a trader a swap
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The benign-failure rule from UHI10 extends to the oracle: recording the price may not make
    ///      a swap revert, including when the ring buffer wraps and overwrites its oldest slot.
    function test_swaps_neverRevert_whenTheRingWraps() public {
        hook.increaseObservationCardinalityNext(3, poolId);
        for (uint256 i = 0; i < 12; i++) {
            _nextBlock(7);
            _swap(trader, i % 2 == 0, 10e18);
        }
        (uint16 index, uint16 cardinality,) = hook.stateById(poolId);
        assertEq(cardinality, 3);
        assertLt(index, 3, "index wraps inside the ring");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────────────────────────────────────

    function _meanTruncatedTick(uint32 window) internal view returns (int24) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = window;
        ago[1] = 0;
        (, int56[] memory truncated) = hook.observe(ago, poolId);
        return int24((truncated[1] - truncated[0]) / int56(uint56(window)));
    }

    function _tick() internal view returns (int24 t) {
        (, t,,) = poolManager.getSlot0(poolId);
    }

    function _nextBlock(uint256 secondsLater) internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + secondsLater);
    }

    function _fund(address who, Currency c0, Currency c1) internal {
        MockERC20(Currency.unwrap(c0)).mint(who, 1_000_000e18);
        MockERC20(Currency.unwrap(c1)).mint(who, 1_000_000e18);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(c0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(c1)).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swap(address who, bool zeroForOne, uint256 amountIn) internal returns (BalanceDelta) {
        vm.prank(who, who);
        return swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", who, vm.getBlockTimestamp() + 1);
    }
}
