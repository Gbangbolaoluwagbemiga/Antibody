// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Vm} from "forge-std/Vm.sol";
import {console} from "forge-std/console.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {VaultHarness} from "./utils/VaultHarness.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyVaultFactory} from "../src/AntibodyVaultFactory.sol";
import {StrategyMigrator} from "../src/StrategyMigrator.sol";
import {IAntibodySignal} from "../src/interfaces/IAntibodySignal.sol";

/// @notice What Antibody costs, in gas, for every operation a trader, depositor or curator performs.
///
/// @dev Run with `--isolate`, so that each measured call is its own transaction with cold storage, as
///      it would be on chain:
///
///          GAS_REPORT=1 forge test --match-contract AntibodyGas --isolate -vv
///
///      Without `--isolate` the whole test is one transaction, storage stays warm after first touch,
///      and every number comes out low, so the test is skipped unless GAS_REPORT is set. It writes
///      deployments/gas-report.json.
///
///      The hook's overhead is measured against a pool with no hook, the same liquidity and the same
///      swap, through the same router.
contract AntibodyGasTest is VaultHarness {
    using StateLibrary for IPoolManager;

    AntibodyVaultFactory internal factory;
    StrategyMigrator internal migrator;
    AntibodyVault internal vaultA;
    AntibodyVault internal vaultB;
    address internal curatorB = makeAddr("curatorB");
    PoolKey internal plain; // the same pair at 0.05% with no hook: the baseline

    string internal constant REPORT = "gas";
    string internal json;

    function setUp() public override {
        super.setUp();
        factory = new AntibodyVaultFactory(poolManager, hook, keccak256(type(AntibodyVault).creationCode));
        migrator = new StrategyMigrator(poolManager, factory.registry());

        vm.prank(curator);
        vaultA = AntibodyVault(factory.createVault(type(AntibodyVault).creationCode, _params()));
        vm.prank(curatorB);
        vaultB = AntibodyVault(factory.createVault(type(AntibodyVault).creationCode, _params()));
        _approve(vaultA);
        _approve(vaultB);

        vault = vaultA;
        _deposit(alice, 3_000e18);
        _deployInto(0);
        vault = vaultB;
        _deposit(bob, 3_000e18);
        address saved = curator;
        curator = curatorB;
        _deployInto(1);
        curator = saved;
        vault = vaultA;

        plain = PoolKey(fine.currency0, fine.currency1, 500, 10, IHooks(address(0)));
        _openPool(plain);

        _arbitrage();
        _age();
    }

    function test_gas_everyOperation() public {
        // Opt-in, like the backtest: the numbers only mean something under --isolate, and an ordinary
        // `forge test` (one warm transaction) would make every figure low and the comparisons wrong.
        vm.skip(!vm.envOr("GAS_REPORT", false));
        // ── swaps ──
        // Alice and Bob each trade once well beforehand, so both measured swaps update an existing
        // trader record, and neither is inside the 8-block burst window.
        _nextBlock(12);
        _swapAs(alice, fine, true, 100e18);
        _nextBlock(12);
        _swapAs(bob, fine, false, 100e18);
        for (uint256 i = 0; i < 10; i++) _nextBlock(12);

        uint256 plainSwap = _swapGas(trader, plain, true, 100e18);

        _nextBlock(12);
        uint256 firstInBlock = _swapGas(alice, fine, true, 100e18);
        uint256 laterInBlock = _swapGas(bob, fine, true, 100e18);

        // A trader the hook has never seen: the first swap writes a new trader record.
        address carol = makeAddr("carol");
        token0.mint(carol, 1_000e18);
        vm.prank(carol);
        token0.approve(address(swapRouter), type(uint256).max);
        _nextBlock(12);
        uint256 newTrader = _swapGas(carol, fine, true, 100e18);

        // A repeat trader's outsized swap: the burst-gated size anomaly fires and the fee rises.
        _nextBlock(12);
        _swapAs(trader, fine, false, 100e18);
        _nextBlock(12);
        (IAntibodySignal.Signal signal,,,) = hook.quote(fine.toId(), trader, false, 40_000e18);
        assertEq(uint8(signal), uint8(IAntibodySignal.Signal.SizeAnomaly), "the measured swap is a flagged one");
        // Measured and then undone: a swap this size moves the pool far from the price record, and
        // the vault (correctly) refuses deposits until the record catches up.
        uint256 snap = vm.snapshotState();
        uint256 flagged = _swapGas(trader, fine, false, 40_000e18);
        vm.revertToStateAndDelete(snap);
        _arbitrage();
        _age();

        // ── a depositor ──
        vm.prank(alice);
        vaultA.deposit(1_000e18, alice);
        uint256 deposit = _last();

        uint256 quarter = vaultA.balanceOf(alice) / 4;
        vm.prank(alice);
        vaultA.redeem(quarter, alice, alice, 0);
        uint256 redeemToAsset = _last();

        vm.prank(alice);
        vaultA.redeemInKind(quarter, alice, alice);
        uint256 redeemInKind = _last();

        // ── a curator, while the vault holds idle capital ──
        _arbitrage();
        _age();
        AntibodyVault.Action[] memory swap = new AntibodyVault.Action[](1);
        swap[0] = AntibodyVault.Action(AntibodyVault.Op.Swap, 0, 0, 0, 0, false, uint128(100e18)); // sell the asset, as a curator putting idle capital to work does
        vm.prank(curator);
        vaultA.rebalance(swap);
        uint256 rebalanceSwap = _last();

        _arbitrage();
        _age();
        (uint128 held,,) = poolManager.getPositionInfo(fine.toId(), address(vaultA), LOWER, UPPER, bytes32(0));
        AntibodyVault.Action[] memory move = new AntibodyVault.Action[](2);
        move[0] = AntibodyVault.Action(AntibodyVault.Op.Remove, 0, LOWER, UPPER, held, false, 0);
        move[1] = AntibodyVault.Action(AntibodyVault.Op.Add, 1, LOWER, UPPER, held, false, 0);
        vm.prank(curator);
        vaultA.rebalance(move);
        uint256 rebalanceMove = _last();

        // Half of what Alice still holds moves to the other curator; the vault keeps capital to settle.
        _arbitrage();
        _age();
        uint256 half = vaultA.balanceOf(alice) / 2;
        vm.prank(alice);
        vaultA.approve(address(migrator), half);
        vm.prank(alice);
        migrator.migrate(vaultA, vaultB, half, 0);
        uint256 migrate = _last();

        // ── anyone, at the end of a period ──
        _endPeriod();
        vaultA.crystallize();
        uint256 crystallize = _last();

        // ── the hook's cost, against the same swap with no hook ──
        assertGt(firstInBlock, plainSwap, "the hook costs something");

        console.log("== Antibody gas, each call its own transaction ==");
        _row("swap, no hook (baseline)", plainSwap);
        _row("swap, Antibody, first in its block", firstInBlock);
        _row("swap, Antibody, later in the same block", laterInBlock);
        _row("swap, Antibody, a trader's first ever swap", newTrader);
        _row("swap, Antibody, flagged (size anomaly)", flagged);
        _delta("  hook overhead, first in block", firstInBlock, plainSwap);
        _delta("  hook overhead, later in block", laterInBlock, plainSwap);
        _row("vault deposit", deposit);
        _row("vault exit to the asset (25%)", redeemToAsset);
        _row("vault exit in kind (25%)", redeemInKind);
        _row("move to another curator (migrator)", migrate);
        _row("curator rebalance: one swap", rebalanceSwap);
        _row("curator rebalance: move a range between pools", rebalanceMove);
        _row("settle a period (crystallize + registry)", crystallize);

        if (vm.envOr("GAS_REPORT", false)) {
            vm.serializeUint(REPORT, "swapPlain", plainSwap);
            vm.serializeUint(REPORT, "swapFirstInBlock", firstInBlock);
            vm.serializeUint(REPORT, "swapLaterInBlock", laterInBlock);
            vm.serializeUint(REPORT, "swapNewTrader", newTrader);
            vm.serializeUint(REPORT, "swapFlagged", flagged);
            vm.serializeUint(REPORT, "deposit", deposit);
            vm.serializeUint(REPORT, "redeemToAsset", redeemToAsset);
            vm.serializeUint(REPORT, "redeemInKind", redeemInKind);
            vm.serializeUint(REPORT, "migrate", migrate);
            vm.serializeUint(REPORT, "rebalanceSwap", rebalanceSwap);
            vm.serializeUint(REPORT, "rebalanceMove", rebalanceMove);
            json = vm.serializeUint(REPORT, "crystallize", crystallize);
            vm.writeJson(json, "deployments/gas-report.json");
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────

    function _swapGas(address who, PoolKey memory key, bool zeroForOne, uint256 amountIn) internal returns (uint256) {
        vm.prank(who, who);
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", who, vm.getBlockTimestamp() + 1);
        return _last();
    }

    function _last() internal view returns (uint256) {
        Vm.Gas memory g = vm.lastCallGas();
        return g.gasTotalUsed;
    }

    function _row(string memory what, uint256 gas) internal pure {
        console.log(string.concat("  ", what, ": ", vm.toString(gas)));
    }

    function _delta(string memory what, uint256 a, uint256 b) internal pure {
        console.log(string.concat("  ", what, ": ", a >= b ? "+" : "-", vm.toString(a >= b ? a - b : b - a)));
    }

    function _params() internal view returns (AntibodyVaultFactory.VaultParams memory p) {
        PoolKey[] memory universe = new PoolKey[](2);
        universe[0] = fine;
        universe[1] = standard;
        p = AntibodyVaultFactory.VaultParams(universe, false, WINDOW, 2_000, 1 days, 50_000e18, "Antibody Vault", "abVAULT");
    }
}
