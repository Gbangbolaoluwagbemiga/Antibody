// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {VaultHarness} from "./utils/VaultHarness.sol";

/// @notice What it costs to drag the price record a vault is valued at.
///
/// @dev The record is written in `beforeSwap`, before a block's first swap moves anything, so a price
///      pushed and pulled back inside one block is never recorded at all. To move the record an
///      attacker must leave the price pushed at the end of a block, every block, while arbitrageurs
///      trade it back at the start of the next. Each block costs the attacker that round trip.
///
///      The attack measured here: push the price-source pool 2% (200 ticks, the most one observation
///      may move the truncated record) at the end of each block; an arbitrageur restores it at the
///      start of the next; repeat until the record sits within the vault's 1% guard of the pushed
///      price, which is the first moment the vault would act at that price. The cost is everything
///      the attacker gave up, valued at the true price.
///
///      Even then the attacker has bought little: new shares are priced at the higher of the record
///      and spot valuations, and exits pay what they realise at spot.
contract AntibodyRecordManipulationTest is VaultHarness {
    using StateLibrary for IPoolManager;

    address internal attacker = makeAddr("attacker");
    address internal arb = makeAddr("arb");

    int24 internal constant PUSH = 200;

    function setUp() public override {
        super.setUp();
        // As deployed (script/10_DeployCuration.s.sol): enough slots for one observation a second
        // across the vault's 600-second window.
        hook.increaseObservationCardinalityNext(720, fine.toId());
        address[2] memory who = [attacker, arb];
        for (uint256 i = 0; i < 2; i++) {
            token0.mint(who[i], 100_000_000e18);
            token1.mint(who[i], 100_000_000e18);
            vm.startPrank(who[i]);
            token0.approve(address(swapRouter), type(uint256).max);
            token1.approve(address(swapRouter), type(uint256).max);
            vm.stopPrank();
        }
    }

    function test_draggingTheRecord_atTwelveSecondBlocks() public {
        _report("12s blocks (Ethereum)", 12);
    }

    function test_draggingTheRecord_atOneSecondBlocks() public {
        _report("1s blocks (Unichain)", 1);
    }

    function _report(string memory label, uint256 blockSeconds) internal {
        (uint256 blocks, uint256 cost, uint256 seconds_) = _attack(blockSeconds);
        uint256 depth = _depthInToken1();
        console.log(string.concat("== dragging the record 1%, ", label));
        console.log("   blocks held / seconds          ", blocks, seconds_);
        console.log("   attacker's cost (token1, whole) ", cost / 1e18);
        console.log("   pool depth, both sides (token1) ", depth / 1e18);
        console.log("   cost as bps of pool depth       ", cost * 10_000 / depth);
        assertGt(blocks, 1, "one block is never enough: a push inside a block is never recorded");
        assertGt(cost, 0, "and every block held costs the attacker a round trip");
    }

    /// @return blocks Blocks the push had to be held. @return cost Attacker's loss in token1 at the true price.
    function _attack(uint256 blockSeconds) internal returns (uint256 blocks, uint256 cost, uint256 elapsed) {
        (uint160 trueSqrt, int24 trueTick,,) = poolManager.getSlot0(fine.toId());
        uint160 pushedSqrt = TickMath.getSqrtPriceAtTick(trueTick + PUSH);
        uint256 before = _valueAt(attacker, trueSqrt);
        uint256 t0 = vm.getBlockTimestamp();

        for (blocks = 1; blocks <= 5_000; blocks++) {
            _nextBlock(blockSeconds);
            // An arbitrageur restores the true price first; the hook records the pushed one first.
            (uint160 now_,,,) = poolManager.getSlot0(fine.toId());
            if (now_ > trueSqrt) {
                uint256 back = SqrtPriceMath.getAmount0Delta(trueSqrt, now_, poolManager.getLiquidity(fine.toId()), true);
                vm.prank(arb, arb);
                swapRouter.swapExactTokensForTokens(back, 0, true, fine, "", arb, vm.getBlockTimestamp() + 1);
            }
            // The attacker pushes again and leaves it there for the next block's first swap to record.
            (now_,,,) = poolManager.getSlot0(fine.toId());
            uint256 push = SqrtPriceMath.getAmount1Delta(now_, pushedSqrt, poolManager.getLiquidity(fine.toId()), true);
            vm.prank(attacker, attacker);
            swapRouter.swapExactTokensForTokens(push, 0, false, fine, "", attacker, vm.getBlockTimestamp() + 1);

            if (trueTick + PUSH - vault.priceRecordTick() <= vault.MAX_TWAP_DEVIATION()) break;
        }
        elapsed = vm.getBlockTimestamp() - t0;
        // The attacker is left holding token0 bought above the true price; value it at the true price.
        uint256 afterValue = _valueAt(attacker, trueSqrt);
        cost = before > afterValue ? before - afterValue : 0;
    }

    function _valueAt(address who, uint160 sqrtPriceX96) internal view returns (uint256) {
        uint256 inToken1 = FullMath.mulDiv(FullMath.mulDiv(token0.balanceOf(who), sqrtPriceX96, 1 << 96), sqrtPriceX96, 1 << 96);
        return inToken1 + token1.balanceOf(who);
    }

    /// @dev The full-range background position's value, both sides, in token1.
    function _depthInToken1() internal view returns (uint256) {
        (uint160 p,,,) = poolManager.getSlot0(fine.toId());
        uint128 l = poolManager.getLiquidity(fine.toId());
        uint256 amount1 = FullMath.mulDiv(l, p, 1 << 96);
        uint256 amount0InToken1 = FullMath.mulDiv(l, 1 << 96, p) * p / (1 << 96) * p / (1 << 96);
        return amount1 + amount0InToken1;
    }
}
