// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {console} from "forge-std/console.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {VaultHandler} from "./handlers/VaultHandler.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyBenchmark} from "../src/AntibodyBenchmark.sol";
import {CuratorRegistry} from "../src/CuratorRegistry.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";

/// @notice The vault's promises, asserted across histories the fuzzer invents.
///
/// @dev Each invariant is a sentence the README will make. Every one of them was tested by example
///      in AntibodyVault.t.sol; here they must survive thousands of random orderings of entries,
///      exits, rebalances, outside trading, arbitrage and time.
contract AntibodyVaultInvariantsTest is BaseTest {
    using EasyPosm for *;
    using StateLibrary for IPoolManager;

    AntibodyHook internal hook;
    AntibodyVault internal vault;
    VaultHandler internal handler;

    PoolKey internal fine;
    PoolKey internal standard;
    MockERC20 internal token0;
    MockERC20 internal token1;

    address internal curator = makeAddr("curator");
    address internal trader = makeAddr("trader");

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    function setUp() public {
        deployArtifactsAndLabel();
        (Currency c0, Currency c1) = deployCurrencyPair();
        token0 = MockERC20(Currency.unwrap(c0));
        token1 = MockERC20(Currency.unwrap(c1));

        address hookAddress = address(AntibodyFlags.FLAGS ^ (0x1111 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(poolManager, address(this)), hookAddress);
        hook = AntibodyHook(hookAddress);

        vm.warp(1_000_000);
        vm.roll(1_000);

        fine = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(hookAddress));
        standard = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hookAddress));
        _openPool(fine);
        _openPool(standard);
        hook.increaseObservationCardinalityNext(256, fine.toId());

        PoolKey[] memory universe = new PoolKey[](2);
        universe[0] = fine;
        universe[1] = standard;
        vault = new AntibodyVault(
            AntibodyVault.Config({
                poolManager: poolManager,
                hook: hook,
                benchmark: new AntibodyBenchmark(poolManager),
                registry: CuratorRegistry(address(0)),
                assetIsToken0: false,
                curator: curator,
                twapWindow: 600,
                performanceFeeBps: 2_000,
                epochLength: 1 days
            }),
            universe,
            "Antibody Vault",
            "abVAULT"
        );

        address[] memory depositors = new address[](3);
        depositors[0] = makeAddr("depositor-a");
        depositors[1] = makeAddr("depositor-b");
        depositors[2] = makeAddr("depositor-c");
        _fund(trader, address(swapRouter));
        for (uint256 i = 0; i < 3; i++) {
            _fund(depositors[i], address(swapRouter));
            vm.prank(depositors[i]);
            token1.approve(address(vault), type(uint256).max);
        }

        handler = new VaultHandler(
            vault, poolManager, swapRouter, fine, standard, token0, token1, curator, trader, depositors
        );

        // Age the price record once so the very first call has something to value against.
        handler.passTime(12);

        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = VaultHandler.deposit.selector;
        selectors[1] = VaultHandler.redeem.selector;
        selectors[2] = VaultHandler.redeemInKind.selector;
        selectors[3] = VaultHandler.withdraw.selector;
        selectors[4] = VaultHandler.rebalance.selector;
        selectors[5] = VaultHandler.trade.selector;
        selectors[6] = VaultHandler.passTime.selector;
        selectors[7] = VaultHandler.deposit.selector; // entries twice as likely: a vault needs holders
        selectors[8] = VaultHandler.crystallize.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @dev The fairness claim: whoever enters or leaves pays their own way. No entry or exit ever
    ///      lowered what a share is worth to the holders who stayed.
    function invariant_nobodyIsDilutedByAnothersEntryOrExit() public view {
        if (handler.dilutions() > 0) {
            console.log("worst loss to the stayers, in wei of the asset:", handler.worstDilutionWei());
            console.log("a share's value now, wei per 1e24 shares:", vault.convertToAssets(1e24));
        }
        assertEq(handler.dilutions(), 0, "an entry or exit diluted the holders who stayed");
    }

    /// @dev The curator is paid only for rising above the high-water mark, and never more than the
    ///      agreed share of what the period actually beat its benchmark by.
    function invariant_feesAreEarned_andNeverOvercharged() public view {
        assertEq(handler.unearnedFees(), 0, "a fee was charged without a new high-water mark");
        assertEq(handler.overcharges(), 0, "a fee exceeded the agreed share of the outperformance");
    }

    /// @dev Between operations the vault holds its idle capital as ERC-6909 claims in the
    ///      PoolManager, never as loose tokens.
    function invariant_vaultHoldsNoLooseTokens() public view {
        assertEq(token0.balanceOf(address(vault)), 0, "loose token0");
        assertEq(token1.balanceOf(address(vault)), 0, "loose token1");
    }

    /// @dev Every share outstanding is backed: the shares' claim never exceeds what the vault holds.
    function invariant_sharesAreBacked() public view {
        if (vault.totalSupply() == 0) return;
        assertLe(vault.convertToAssets(vault.totalSupply()), vault.totalAssets(), "shares claim more than exists");
    }

    function invariant_rangeListIsBounded() public view {
        assertLe(vault.rangeCount(), vault.MAX_RANGES());
    }

    /// @dev Liveness, checked once at the end of every run: after the world settles, every holder can
    ///      leave in kind, and the vault ends with no shares and no liquidity — nothing is stuck.
    ///      Also refuses a vacuous pass: a run that never entered or left proved nothing.
    function afterInvariant() public {
        assertGt(handler.deposits(), 0, "the campaign never deposited");
        console.log("succeeded: deposits %s, redeems %s, in-kind %s", handler.deposits(), handler.redeems(), handler.inKind());
        console.log("succeeded: withdraws %s, rebalances %s, trades %s", handler.withdraws(), handler.rebalances(), handler.trades());
        console.log("crystallized %s periods, %s with a fee", handler.crystallizations(), handler.feesPaid());
        for (uint256 i = 0; i < handler.refusalKindCount(); i++) {
            bytes4 kind = handler.refusalKinds(i);
            console.log("refused:", vm.toString(abi.encodePacked(kind)), handler.refusals(kind));
        }

        handler.passTime(12);
        // Every holder — the curator included, who holds whatever fees they have been paid.
        for (uint256 i = 0; i <= handler.depositorCount(); i++) {
            address holder = i < handler.depositorCount() ? handler.depositorAt(i) : curator;
            uint256 shares = vault.balanceOf(holder);
            if (shares == 0) continue;
            vm.prank(holder);
            vault.redeemInKind(shares, holder, holder);
        }

        assertEq(vault.totalSupply(), 0, "every holder must be able to leave");
        for (uint256 i = 0; i < vault.rangeCount(); i++) {
            AntibodyVault.Range memory r = vault.rangeAt(i);
            (uint128 liquidity,,) = poolManager.getPositionInfo(
                vault.poolAt(r.pool).toId(), address(vault), r.tickLower, r.tickUpper, bytes32(0)
            );
            assertEq(liquidity, 0, "no liquidity may be left behind once everyone has gone");
        }
    }

    /// @dev The first dilution the campaign found, replayed step by step.
    function test_replay_firstDilutionFound() public {
        _step("deposit");   handler.deposit(18503, 80358091675427673187083357230177010386961491556375583632903754806402182283265);
        _step("deposit");   handler.deposit(79228162514264337593543950336, 16);
        _step("rebalance"); handler.rebalance(9761749201474473);
        _step("rebalance"); handler.rebalance(276519748548971427388484830782475427074);
        _step("passTime");  handler.passTime(15300);
        _step("withdraw");  handler.withdraw(710041292254898821708851166018786899795581770715, 1e20);
        _step("passTime");  handler.passTime(63452702068050601747467544300092709027533875563150366187350);
        _step("redeem");    handler.redeem(79228162514264337593543950336, 1e26);
        _step("inKind");    handler.redeemInKind(3549833, 2722847701960575927926902037776009895785975516581731325279186960441380);
        _step("end");
        assertEq(handler.dilutions(), 0);
    }

    function _step(string memory label) internal view {
        console.log(label);
        console.log("   supply %s  nav %s  perShare %s", vault.totalSupply(), vault.totalAssets(),
            vault.totalSupply() == 0 ? 0 : vault.convertToAssets(1e24));
        console.log("   idleAsset %s  ranges %s  rebalances %s", vault.idleAsset(), vault.rangeCount(), handler.rebalances());
    }

    // ─────────────────────────────────────────────────────────────────────────────

    function _openPool(PoolKey memory key) internal {
        poolManager.initialize(key, SQRT_PRICE_1_1);
        positionManager.mint(
            key,
            TickMath.minUsableTick(key.tickSpacing),
            TickMath.maxUsableTick(key.tickSpacing),
            200_000e18,
            type(uint128).max,
            type(uint128).max,
            makeAddr("background"),
            vm.getBlockTimestamp(),
            ""
        );
    }

    function _fund(address who, address router) internal {
        token0.mint(who, 100_000_000e18);
        token1.mint(who, 100_000_000e18);
        vm.startPrank(who);
        token0.approve(router, type(uint256).max);
        token1.approve(router, type(uint256).max);
        vm.stopPrank();
    }
}
