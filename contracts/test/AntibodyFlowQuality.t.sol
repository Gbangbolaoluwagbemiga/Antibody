// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {VaultHarness} from "./utils/VaultHarness.sol";
import {AntibodyFlowLens} from "../src/AntibodyFlowLens.sol";

/// @notice A pool's flow-quality record: the share of its recent volume the hook flagged, published a
///         block late, decaying with a one-hour half-life, and ranked by `AntibodyFlowLens`.
contract AntibodyFlowQualityTest is VaultHarness {
    using StateLibrary for IPoolManager;

    AntibodyFlowLens internal lens;
    address internal attacker = makeAddr("attacker");
    address internal victim = makeAddr("victim");
    address internal washer = makeAddr("washer");

    function setUp() public override {
        super.setUp();
        lens = new AntibodyFlowLens(poolManager, hook);
        address[3] memory more = [attacker, victim, washer];
        for (uint256 i = 0; i < more.length; i++) {
            token0.mint(more[i], 100_000_000e18);
            token1.mint(more[i], 100_000_000e18);
            vm.startPrank(more[i]);
            token0.approve(address(swapRouter), type(uint256).max);
            token1.approve(address(swapRouter), type(uint256).max);
            vm.stopPrank();
        }
    }

    function test_flow_ordinaryVolumeIsRecorded_andCountsAsClean() public {
        PoolId id = standard.toId();
        // Distinct traders, a block apart, ordinary sizes: nothing for a detector to see.
        address[4] memory who = [alice, bob, trader, victim];
        for (uint256 i = 0; i < 8; i++) {
            _nextBlock(30);
            _swapAs(who[i % 4], standard, i % 2 == 0, 50e18);
        }
        _nextBlock(30);
        _swapAs(alice, standard, true, 1e18); // publishes the record as the previous block left it

        (uint256 toxic, uint256 volume,) = hook.flowQuality(id);
        assertEq(toxic, 0, "no detector fired, so none of it is toxic");
        assertGt(volume, 350e18, "eight swaps of about 50 token1 each were recorded");
    }

    function test_flow_sandwichVolumeCountsAsToxic() public {
        PoolId id = standard.toId();
        for (uint256 i = 0; i < 6; i++) {
            _nextBlock(30);
            _swapAs(i % 2 == 0 ? alice : bob, standard, i % 2 == 0, 50e18);
        }

        // One block: buy ahead of the victim, the victim buys, sell back.
        _nextBlock(12);
        _swapAs(attacker, standard, true, 400e18);
        _swapAs(victim, standard, true, 50e18);
        uint256 before1 = token1.balanceOf(attacker);
        _swapAs(attacker, standard, false, token1.balanceOf(attacker) > 0 ? 400e18 : 0);
        uint256 exitVolume = before1 - token1.balanceOf(attacker); // token1 the exit paid in

        _nextBlock(12);
        _swapAs(alice, standard, true, 1e18); // publish

        (uint256 toxicBps, uint256 volume,) = hook.flowQuality(id);
        assertGt(toxicBps, 0, "the sandwich's exit was flagged and counted");
        // At least the exit leg (the strongest signal) is in the toxic share.
        assertGe(toxicBps * volume / 10_000 + 1e15, exitVolume * 99 / 100, "the exit's volume is all toxic");
        console.log("toxic share after one sandwich among ordinary flow (bps):", toxicBps);
    }

    function test_flow_aTradeCannotChangeTheScoreReadInItsOwnBlock() public {
        PoolId id = standard.toId();
        _nextBlock(30);
        _swapAs(alice, standard, true, 50e18);
        _nextBlock(30);
        _swapAs(bob, standard, false, 50e18);

        (uint256 s0, uint256 v0, uint256 b0) = hook.flowQuality(id);
        // A large trade now, and a sandwich, all inside this block.
        _swapAs(attacker, standard, true, 2_000e18);
        _swapAs(victim, standard, true, 50e18);
        _swapAs(attacker, standard, false, 2_000e18);
        (uint256 s1, uint256 v1, uint256 b1) = hook.flowQuality(id);
        assertEq(s1, s0, "toxic share read in this block is unchanged");
        assertEq(v1, v0, "volume read in this block is unchanged");
        assertEq(b1, b0, "the record still describes the previous block");

        _nextBlock(1);
        _swapAs(alice, standard, true, 1e18);
        (uint256 s2,, uint256 b2) = hook.flowQuality(id);
        assertGt(s2, s0, "from the next block on, it counts");
        assertGt(b2, b0);
    }

    function test_flow_decaysWithAnHourHalfLife_andTheShareHolds() public {
        PoolId id = standard.toId();
        _nextBlock(12);
        _swapAs(attacker, standard, true, 400e18);
        _swapAs(victim, standard, true, 50e18);
        _swapAs(attacker, standard, false, 400e18);
        _nextBlock(12);
        _swapAs(alice, standard, true, 1e18);

        (uint256 share, uint256 volume,) = hook.flowQuality(id);
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        (uint256 shareLater, uint256 volumeLater,) = hook.flowQuality(id);
        assertEq(shareLater, share, "decay scales both totals alike");
        assertApproxEqRel(volumeLater, volume / 2, 0.001e18, "an hour later it counts half");

        vm.warp(vm.getBlockTimestamp() + 30 minutes); // 1.5 half-lives: 2^-1.5 = 0.354, linear gives 0.375
        (, uint256 volume90,) = hook.flowQuality(id);
        assertApproxEqRel(volume90, volume * 375 / 1000, 0.001e18, "between half-lives, interpolated");
    }

    function test_lens_cleanFeeRate_isUnflaggedBaseFeeIncomePerLiquidity() public {
        _nextBlock(12);
        _swapAs(attacker, standard, true, 400e18);
        _swapAs(victim, standard, true, 50e18);
        _swapAs(attacker, standard, false, 400e18);
        _nextBlock(12);
        _swapAs(alice, standard, true, 1e18);

        AntibodyFlowLens.PoolFlow memory f = lens.read(standard);
        uint256 expected = (f.recentVolume * (10_000 - f.toxicShareBps) / 10_000) * f.baseFee * 1e12 / f.liquidity;
        assertEq(f.cleanFeeRate, expected);
        assertGt(f.toxicShareBps, 0);
        assertEq(f.baseFee, hook.baseFeeOf(standard.toId()));
    }

    /// @notice Where APR and the lens disagree: a pool whose fees come mostly from flow LPs lose to.
    ///         The 0.30% pool pays six times the fee and sees more volume, almost all of it
    ///         sandwiches; the 0.05% pool sees ordinary trades from distinct traders. Ranked by fee income, as APR-chasing does, it wins. Ranked by what its
    ///         unflagged flow paid, the quiet 0.05% pool wins.
    function test_lens_avoidsAPoolWhoseFeesComeFromToxicFlow() public {
        address[4] memory who = [alice, bob, trader, victim];
        for (uint256 r = 0; r < 8; r++) {
            _nextBlock(12);
            address o = address(uint160(0xB000 + r));
            _fund(o);
            _swapAs(o, fine, r % 2 == 0, 3_000e18); // ordinary flow, the cheap pool, fresh traders
            if (r % 4 == 0) _swapAs(who[(r + 1) % 4], standard, r % 8 == 0, 20e18); // a little in the dear one
            _nextBlock(12);
            _swapAs(attacker, standard, true, 3_000e18); // and sandwiches
            _swapAs(victim, standard, true, 100e18);
            _swapAs(attacker, standard, false, 3_000e18);
        }
        _nextBlock(12);
        _swapAs(alice, fine, true, 1e18);
        _swapAs(alice, standard, true, 1e18);

        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = fine;
        keys[1] = standard;
        (AntibodyFlowLens.PoolFlow[] memory flows, uint256 best) = lens.rank(keys);
        uint256 aprFine = flows[0].recentVolume * flows[0].baseFee * 1e12 / flows[0].liquidity;
        uint256 aprStandard = flows[1].recentVolume * flows[1].baseFee * 1e12 / flows[1].liquidity;
        console.log("0.05% pool: toxic bps, fee rate, clean fee rate", flows[0].toxicShareBps, aprFine, flows[0].cleanFeeRate);
        console.log("0.30% pool: toxic bps, fee rate, clean fee rate", flows[1].toxicShareBps, aprStandard, flows[1].cleanFeeRate);
        assertGt(aprStandard, aprFine, "by fee income per liquidity (APR), the 0.30% pool wins");
        assertGt(flows[1].toxicShareBps, 9_000, "but over 90% of its volume was flagged");
        assertEq(best, 0, "and the lens ranks the clean 0.05% pool first");
    }

    /// @notice What it costs to make a dirty pool look clean. Every unit of wash volume pays the
    ///         pool's fee; halving a toxic share takes as much clean volume as the pool's whole
    ///         recent volume. And a single trader repeating outsized swaps in a burst is itself
    ///         flagged, so the cheap way to wash pushes the share the wrong way.
    function test_flow_washingAPoolCleanIsPaidFor() public {
        PoolId id = standard.toId();
        // A record to wash: ordinary flow, then sandwiches.
        address[4] memory who = [alice, bob, trader, victim];
        for (uint256 r = 0; r < 4; r++) {
            _nextBlock(12);
            _swapAs(who[r % 4], standard, r % 2 == 0, 100e18);
            _nextBlock(12);
            _swapAs(attacker, standard, true, 1_000e18);
            _swapAs(victim, standard, true, 100e18);
            _swapAs(attacker, standard, false, 1_000e18);
        }
        _nextBlock(12);
        _swapAs(alice, standard, true, 1e18);
        (uint256 dirty, uint256 volume,) = hook.flowQuality(id);

        // Wash with fresh addresses, one ordinary-sized swap each, a block apart, in matched pairs.
        uint256 spent = _value(washer);
        uint256 washed;
        uint256 piece = 100e18;
        while (washed < volume) {
            _nextBlock(12);
            address a = address(uint160(0xA000 + washed / piece));
            _fund(a);
            _swapAs(a, standard, (washed / piece) % 2 == 0, piece);
            washed += piece;
        }
        _nextBlock(12);
        _swapAs(alice, standard, true, 1e18);
        (uint256 cleaner,,) = hook.flowQuality(id);
        uint256 fees = washed * hook.baseFeeOf(id) / 1e6;
        console.log("toxic share before / after washing (bps):", dirty, cleaner);
        console.log("recent volume / wash volume (token1, whole):", volume / 1e18, washed / 1e18);
        console.log("fees paid to wash it (token1, whole, at the base fee):", fees / 1e18);
        assertLe(cleaner, dirty * 55 / 100, "matching the pool's recent volume roughly halves the share");
        assertGe(cleaner, dirty * 40 / 100, "and no more: washing scales linearly with volume");
        spent; // fees are what washing costs; price impact nets out over matched pairs

        // The cheap way, one address repeating outsized swaps: flagged, and counted against the pool.
        (uint256 beforeBurst,,) = hook.flowQuality(id);
        for (uint256 i = 0; i < 6; i++) {
            _nextBlock(1);
            _swapAs(washer, standard, i % 2 == 0, 3_000e18);
        }
        _nextBlock(1);
        _swapAs(alice, standard, true, 1e18);
        (uint256 afterBurst,,) = hook.flowQuality(id);
        console.log("toxic share after one address washes in a burst (bps):", afterBurst);
        assertGt(afterBurst, beforeBurst, "a bursting washer is flagged, and makes the pool look worse");
    }

    function _fund(address a) internal {
        token0.mint(a, 10_000e18);
        token1.mint(a, 10_000e18);
        vm.startPrank(a);
        token0.approve(address(swapRouter), type(uint256).max);
        token1.approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _value(address a) internal view returns (uint256) {
        return token0.balanceOf(a) + token1.balanceOf(a);
    }
}
