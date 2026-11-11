// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {VaultHarness} from "./utils/VaultHarness.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyVaultFactory} from "../src/AntibodyVaultFactory.sol";
import {CuratorRegistry} from "../src/CuratorRegistry.sol";

/// @notice Curation: anyone can open a vault, and a vault's record decides how much it may manage.
///
/// @dev The record is written by the vault from its own measurement against its benchmark — never by
///      the curator — and only vaults the factory created from the genuine vault code may write one.
contract AntibodyCurationTest is VaultHarness {
    AntibodyVaultFactory internal factory;
    CuratorRegistry internal registry;

    uint128 internal constant BASE_CAPACITY = 5_000e18;

    function setUp() public override {
        super.setUp();
        factory = new AntibodyVaultFactory(poolManager, hook, keccak256(type(AntibodyVault).creationCode));
        registry = factory.registry();
        vault = _open(curator, BASE_CAPACITY, 2_000);
        _approve(vault);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Opening a vault
    // ─────────────────────────────────────────────────────────────────────────────

    function test_anyoneCanOpenAVault_andIsItsCurator() public {
        address stranger = makeAddr("stranger");
        AntibodyVault theirs = _open(stranger, 1_000e18, 1_000);

        assertEq(theirs.curator(), stranger, "whoever opens it curates it");
        assertEq(address(theirs.registry()), address(registry));
        assertEq(address(theirs.benchmark()), address(factory.benchmark()), "every vault is measured by the same benchmark");
        assertEq(registry.vaultCount(), 2);
        assertEq(registry.vaultAt(1), address(theirs));
    }

    function test_factory_refusesCodeThatIsNotTheVault() public {
        vm.expectRevert(AntibodyVaultFactory.WrongVaultCode.selector);
        factory.createVault(hex"6080", _params(1_000e18, 2_000));
    }

    function test_factory_surfacesAConfigTheVaultRejects() public {
        vm.expectRevert(AntibodyVaultFactory.VaultRejectedItsConfig.selector);
        factory.createVault(type(AntibodyVault).creationCode, _params(1_000e18, 3_001)); // fee above 30%
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Capacity
    // ─────────────────────────────────────────────────────────────────────────────

    function test_newVault_acceptsUpToItsBaseCapacity_andNoMore() public {
        assertEq(vault.maxDeposit(alice), BASE_CAPACITY, "a vault with no record gets its base capacity");

        _deposit(alice, 4_000e18);
        assertApproxEqAbs(vault.maxDeposit(alice), 1_000e18, 1, "what is left of it");

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxDeposit.selector, bob, 2_000e18, vault.maxDeposit(bob)));
        vault.deposit(2_000e18, bob);
    }

    /// @dev Moving to where the flow is beats the benchmark; the vault reports it; capacity grows.
    function test_outperformance_raisesCapacity() public {
        _openFirstPeriodIn(0);
        int256 scoreBefore = registry.scoreOf(address(vault));

        _move(0, 1);
        _flow(standard, 40, 800e18);
        _endPeriod();
        vault.crystallize();

        assertGt(registry.scoreOf(address(vault)), scoreBefore, "the record improved");
        assertGt(registry.capacityOf(address(vault)), BASE_CAPACITY, "and so did what the vault may manage");
        (,,,, uint32 periods,) = registry.records(address(vault));
        assertEq(periods, 2, "two periods reported, both by the vault itself");
    }

    /// @dev The reverse: sitting away from the flow trails the benchmark and capacity shrinks.
    function test_underperformance_lowersCapacity() public {
        _openFirstPeriodIn(1);
        _move(1, 0);
        _flow(standard, 40, 800e18);
        _endPeriod();
        vault.crystallize();

        assertLt(registry.scoreOf(address(vault)), 0, "the record fell");
        assertLt(registry.capacityOf(address(vault)), BASE_CAPACITY, "and with it the capacity");
        assertGe(registry.capacityOf(address(vault)), BASE_CAPACITY / 4, "never below a quarter of base");
    }

    /// @dev A record fades: a result one decay-scale old counts for half.
    function test_record_fadesWithTime() public {
        _openFirstPeriodIn(0);
        _move(0, 1);
        _flow(standard, 40, 800e18);
        _endPeriod();
        vault.crystallize();

        int256 fresh = registry.scoreOf(address(vault));
        vm.warp(vm.getBlockTimestamp() + registry.DECAY_SCALE());
        assertApproxEqAbs(registry.scoreOf(address(vault)), fresh / 2, 1, "half as much a month later");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Who may write a record
    // ─────────────────────────────────────────────────────────────────────────────

    function test_onlyEnrolledVaults_canReport() public {
        vm.prank(curator);
        vm.expectRevert(CuratorRegistry.NotEnrolled.selector);
        registry.report(2_000);
    }

    function test_onlyTheFactory_canEnroll() public {
        vm.expectRevert(CuratorRegistry.OnlyFactory.selector);
        registry.enroll(makeAddr("fake vault"), curator, type(uint128).max);
    }

    /// @dev One report is clamped, so a single freak period cannot carry a vault to a bound alone.
    function test_aSingleReport_isClamped() public {
        vm.prank(address(vault));
        registry.report(1_000_000);
        assertEq(registry.scoreOf(address(vault)), registry.MAX_REPORT_BPS());
    }

    function test_capacity_isBounded_atTenTimesBase() public {
        for (uint256 i = 0; i < 20; i++) {
            vm.prank(address(vault));
            registry.report(2_000);
        }
        assertEq(registry.capacityOf(address(vault)), uint256(BASE_CAPACITY) * 10);
    }

    // ─────────────────────────────────────────────────────────────────────────────

    function _open(address who, uint128 base, uint16 feeBps) internal returns (AntibodyVault) {
        vm.prank(who);
        return AntibodyVault(factory.createVault(type(AntibodyVault).creationCode, _params(base, feeBps)));
    }

    function _params(uint128 base, uint16 feeBps) internal view returns (AntibodyVaultFactory.VaultParams memory p) {
        PoolKey[] memory universe = new PoolKey[](2);
        universe[0] = fine;
        universe[1] = standard;
        p = AntibodyVaultFactory.VaultParams({
            pools: universe,
            assetIsToken0: false,
            twapWindow: WINDOW,
            performanceFeeBps: feeBps,
            epochLength: 1 days,
            baseCapacity: base,
            name: "Antibody Vault",
            symbol: "abVAULT"
        });
    }
}
