// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {VaultHarness} from "./utils/VaultHarness.sol";

/// @notice A deposit-then-redeem can never take anything from the holders already in the vault, at
///         any gap between spot and the price record that the guard allows.
/// @dev Regression for a finding of the ERC-4626 property suite: deposits were priced at the record
///      while an exit sells at spot, so with spot above the record a round trip gained up to 0.30%,
///      paid by everyone else. Deposits now mint against the higher of the two valuations.
contract AntibodyRoundTripTest is VaultHarness {
    using StateLibrary for IPoolManager;

    function setUp() public override {
        super.setUp();
        _deposit(alice, 4_000e18);
        _deployInto(0);
        _arbitrage();
        _age();
    }

    /// @dev Pushes spot `steps` × 50 tokens of token1→token0 (raising token0's price, which the exit
    ///      sells), stopping while the guard still allows deposits, then measures bob's round trip.
    function test_roundTrip_neverGains_insideTheGuard() public {
        int24 recordTick = vault.priceRecordTick();
        uint256 snap;
        int256 bestBps = type(int256).min;
        int24 bestGap;
        for (uint256 push = 0; push <= 4_000e18; push += 100e18) {
            snap = vm.snapshotState();
            if (push > 0) _swapAs(trader, fine, false, push);
            (, int24 spot,,) = poolManager.getSlot0(fine.toId());
            int24 gap = spot - recordTick;
            if (gap > 100 || gap < -100) { vm.revertToStateAndDelete(snap); break; }
            uint256 assets = 1_000e18;
            vm.prank(bob);
            uint256 shares = vault.deposit(assets, bob);
            vm.prank(bob);
            uint256 back = vault.redeem(shares, bob, bob);
            int256 bps = (int256(back) - int256(assets)) * 10_000 / int256(assets);
            assertLe(back, assets, "a round trip may not take anything from the other holders");
            if (bps > bestBps) { bestBps = bps; bestGap = gap; }
            console.log("push", push / 1e18, "gap ticks", vm.toString(gap));
            console.log("   round trip, bps of 1,000 deposited:", vm.toString(bps));
            vm.revertToStateAndDelete(snap);
        }
        console.log("best round trip (bps):", vm.toString(bestBps), "at gap", vm.toString(bestGap));
    }
}
