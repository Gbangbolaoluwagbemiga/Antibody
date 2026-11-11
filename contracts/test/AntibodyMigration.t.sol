// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {VaultHarness} from "./utils/VaultHarness.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyVaultFactory} from "../src/AntibodyVaultFactory.sol";
import {StrategyMigrator} from "../src/StrategyMigrator.sol";
import {PositionValue} from "../src/libraries/PositionValue.sol";
import {ClaimsWrapper} from "./utils/ClaimsWrapper.sol";

/// @notice Moving from one curator's strategy to another's, in one transaction, without a swap.
///
/// @dev Vault A pays the holder's exact slice as ERC-6909 claims inside the PoolManager; vault B
///      accepts those claims as an in-kind deposit. No ERC-20 crosses any boundary, no price moves,
///      and nothing is left exposed between transactions for anyone to trade against.
contract AntibodyMigrationTest is VaultHarness {
    using StateLibrary for IPoolManager;

    AntibodyVaultFactory internal factory;
    StrategyMigrator internal migrator;
    ClaimsWrapper internal wrapper;
    AntibodyVault internal vaultA;
    AntibodyVault internal vaultB;
    address internal curatorB = makeAddr("curatorB");
    AntibodyVault internal outsider; // built directly by the harness, never enrolled

    function setUp() public override {
        super.setUp();
        factory = new AntibodyVaultFactory(poolManager, hook, keccak256(type(AntibodyVault).creationCode));
        migrator = new StrategyMigrator(poolManager, factory.registry());
        wrapper = new ClaimsWrapper(poolManager);

        vm.prank(curator);
        vaultA = AntibodyVault(factory.createVault(type(AntibodyVault).creationCode, _params()));
        vm.prank(curatorB);
        vaultB = AntibodyVault(factory.createVault(type(AntibodyVault).creationCode, _params()));
        _approve(vaultA);
        _approve(vaultB);

        outsider = vault;

        // A sits in the 0.05% pool, B in the 0.30% pool, each with its own depositors.
        vault = vaultA;
        _deposit(alice, 3_000e18);
        _deployInto(0);
        vault = vaultB;
        _deposit(bob, 3_000e18);
        _deployIntoAs(curatorB, 1);
        _arbitrage();
        _age();
    }

    function test_migration_movesAHolderBetweenStrategies_withNoTokensAndNoSwap() public {
        uint256 shares = vaultA.balanceOf(alice);
        uint256 worthInA = vaultA.convertToAssets(shares);
        uint256 bPerShareBefore = vaultB.convertToAssets(1e24);
        uint256[6] memory erc20Before = _erc20Snapshot();
        (uint160 fineSpot,,,) = poolManager.getSlot0(fine.toId());
        (uint160 standardSpot,,,) = poolManager.getSlot0(standard.toId());

        vm.startPrank(alice);
        vaultA.approve(address(migrator), shares);
        uint256 got = migrator.migrate(vaultA, vaultB, shares, 0);
        vm.stopPrank();

        assertEq(vaultA.balanceOf(alice), 0, "alice has left A");
        assertEq(vaultB.balanceOf(alice), got, "and holds B");
        assertApproxEqRel(vaultB.convertToAssets(got), worthInA, 0.01e18, "carrying her value with her");
        assertGe(vaultB.convertToAssets(1e24) + 1, bPerShareBefore, "B's holders are not diluted by her arrival");

        uint256[6] memory erc20After = _erc20Snapshot();
        for (uint256 i = 0; i < 6; i++) assertEq(erc20After[i], erc20Before[i], "no ERC-20 moved anywhere");
        (uint160 fineAfter,,,) = poolManager.getSlot0(fine.toId());
        (uint160 standardAfter,,,) = poolManager.getSlot0(standard.toId());
        assertEq(fineAfter, fineSpot, "no swap ran in the 0.05% pool");
        assertEq(standardAfter, standardSpot, "nor in the 0.30% pool");
    }

    function test_migration_respectsTheCallersFloor() public {
        uint256 shares = vaultA.balanceOf(alice);
        vm.startPrank(alice);
        vaultA.approve(address(migrator), shares);
        vm.expectRevert(StrategyMigrator.TooFewShares.selector);
        migrator.migrate(vaultA, vaultB, shares, type(uint256).max);
        vm.stopPrank();
    }

    function test_migration_needsTheHoldersPermission() public {
        uint256 shares = vaultA.balanceOf(alice);
        vm.prank(bob);
        vm.expectRevert();
        migrator.migrate(vaultA, vaultB, shares, 0);
    }

    /// @dev A vault built outside the factory has no record and may not take part: the migrator only
    ///      grants allowances to vaults it can see were created from the genuine code.
    function test_migration_refusesAVaultTheRegistryNeverSawCreated() public {
        uint256 shares = vaultA.balanceOf(alice);
        vm.startPrank(alice);
        vaultA.approve(address(migrator), shares);
        vm.expectRevert(StrategyMigrator.NotACuratedVault.selector);
        migrator.migrate(vaultA, outsider, shares, 0);
        vm.stopPrank();
    }

    /// @dev In-kind arrivals are valued at the lower of spot and the price record, so whatever the
    ///      gap between them, the arrival is credited at most what the vault itself values it at.
    function test_depositInKind_isValuedConservatively() public {
        // Push the 0.05% pool's spot a little away from the record, within the calm band.
        _swapAs(trader, fine, true, 300e18);

        uint256 amount0 = 100e18;
        uint256 amount1 = 100e18;
        _giveClaims(bob, amount0, amount1);

        uint160 sqrtRecord = TickMath.getSqrtPriceAtTick(vaultB.priceRecordTick());
        uint256 atRecord = PositionValue.inToken1(amount0, amount1, sqrtRecord);
        uint256 perShareBefore = vaultB.convertToAssets(1e24);

        vm.startPrank(bob);
        poolManager.setOperator(address(vaultB), true);
        uint256 shares = vaultB.depositInKind(amount0, amount1, bob);
        vm.stopPrank();

        assertLe(vaultB.convertToAssets(shares), atRecord, "credited no more than the record values it at");
        assertGe(vaultB.convertToAssets(1e24) + 1, perShareBefore, "the holders already there are not diluted");
    }

    function test_depositInKind_respectsCapacity() public {
        _giveClaims(bob, 100_000e18, 100_000e18);
        vm.startPrank(bob);
        poolManager.setOperator(address(vaultB), true);
        vm.expectRevert();
        vaultB.depositInKind(100_000e18, 100_000e18, bob);
        vm.stopPrank();
    }

    // ─────────────────────────────────────────────────────────────────────────────

    function _params() internal view returns (AntibodyVaultFactory.VaultParams memory p) {
        PoolKey[] memory universe = new PoolKey[](2);
        universe[0] = fine;
        universe[1] = standard;
        p = AntibodyVaultFactory.VaultParams(universe, false, WINDOW, 2_000, 1 days, 50_000e18, "Antibody Vault", "abVAULT");
    }

    /// @dev `_deployInto` acts as `curator`; vault B belongs to someone else.
    function _deployIntoAs(address who, uint8 pool) internal {
        address saved = curator;
        curator = who;
        _deployInto(pool);
        curator = saved;
    }

    /// @dev Turn some of `who`'s tokens into PoolManager claims, the way the migrator holds them.
    function _giveClaims(address who, uint256 amount0, uint256 amount1) internal {
        vm.startPrank(who);
        token0.approve(address(wrapper), amount0);
        token1.approve(address(wrapper), amount1);
        vm.stopPrank();
        wrapper.wrap(fine.currency0, fine.currency1, amount0, amount1, who, who);
    }

    function _erc20Snapshot() internal view returns (uint256[6] memory s) {
        s[0] = token0.balanceOf(alice);
        s[1] = token1.balanceOf(alice);
        s[2] = token0.balanceOf(address(vaultA)) + token0.balanceOf(address(vaultB));
        s[3] = token1.balanceOf(address(vaultA)) + token1.balanceOf(address(vaultB));
        s[4] = token0.balanceOf(address(poolManager));
        s[5] = token1.balanceOf(address(poolManager));
    }
}
