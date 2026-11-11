// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {BaseTest} from "./utils/BaseTest.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";
import {IAntibodySignal} from "../src/interfaces/IAntibodySignal.sol";

/// @notice Fee tiers: what makes several Antibody pools on one pair different places to put capital.
///
/// @dev Until now one owner-set `baseFee` applied to every pool, so every Antibody pool on a pair
///      charged the same fee and a vault had nothing to choose between. A pool's tier now follows
///      its tick spacing, using the pairing Uniswap v3 fixed: 10 → 0.05%, 60 → 0.30%, 200 → 1.00%.
///
///      Chosen over a registration call because pool creation is permissionless and a registration
///      can be front-run with a bad tier, and over a per-pool owner setting because Antibody does not
///      give an owner power over what a pool charges. Spacing is fixed at creation, cannot be raced,
///      needs no new function, and is a convention every LP already reads. Any other spacing keeps
///      the hook-wide default.
contract AntibodyFeeTiersTest is BaseTest {
    using EasyPosm for *;

    AntibodyHook internal hook;
    Currency internal currency0;
    Currency internal currency1;

    address internal owner = makeAddr("owner");
    address internal trader = makeAddr("trader");

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    function setUp() public {
        deployArtifactsAndLabel();
        (currency0, currency1) = deployCurrencyPair();

        address hookAddress = address(AntibodyFlags.FLAGS ^ (0x6666 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(poolManager, owner), hookAddress);
        hook = AntibodyHook(hookAddress);
    }

    function test_tier_followsUniswapsSpacingConvention() public {
        assertEq(_baseQuote(_pool(10)), 500, "spacing 10 is the 0.05% tier");
        assertEq(_baseQuote(_pool(60)), 3_000, "spacing 60 is the 0.30% tier");
        assertEq(_baseQuote(_pool(200)), 10_000, "spacing 200 is the 1.00% tier");
    }

    function test_baseFeeOf_reportsWhatAPoolCharges() public {
        PoolId fine = _pool(10);
        assertEq(hook.baseFeeOf(fine), 500);
        assertEq(hook.baseFeeOf(fine), _baseQuote(fine), "the view and the charge must agree");
    }

    /// @dev The owner can tune the default. They cannot reach into a pool whose tier was fixed when
    ///      it was created — the same rule as the fee ceiling: no key changes what a pool charges.
    function test_owner_cannotChangeAFixedTier() public {
        PoolId fine = _pool(10);

        vm.prank(owner);
        hook.setParameters(3, 20, 7_000);

        assertEq(_baseQuote(fine), 500, "a fixed tier must survive the owner changing the default");
    }

    function test_unconventionalSpacing_usesTheDefault_andFollowsIt() public {
        PoolId odd = _pool(30);
        assertEq(_baseQuote(odd), hook.baseFee(), "an unlisted spacing has no tier of its own");

        vm.prank(owner);
        hook.setParameters(3, 20, 7_000);
        assertEq(_baseQuote(odd), 7_000, "and therefore follows the default");
    }

    /// @dev The ceiling binds in every tier. A sandwich's closing leg is priced at the maximum, and
    ///      the maximum is `MAX_TOTAL_FEE` in total — so the 1% tier has 4% of penalty headroom, not 5%.
    ///      Staged for real in each tier: entry, a victim pushing the same way, then the exit quoted.
    function test_ceiling_holdsInEveryTier_onASandwichExit() public {
        int24[3] memory spacings = [int24(10), int24(60), int24(200)];
        address attacker = makeAddr("attacker");
        address victim = makeAddr("victim");
        _fund(attacker);
        _fund(victim);

        for (uint256 i = 0; i < 3; i++) {
            PoolKey memory key = _liquidPool(spacings[i]);
            vm.roll(vm.getBlockNumber() + 1);

            _swap(key, attacker, true, 1e18);
            _swap(key, victim, true, 1e18);

            (IAntibodySignal.Signal signal, uint24 total,,) = hook.quote(key.toId(), attacker, false, 1e18);
            assertEq(uint8(signal), uint8(IAntibodySignal.Signal.SandwichExit), "the exit must be recognised");
            assertEq(total, hook.MAX_TOTAL_FEE(), "the exit pays the ceiling, in every tier, and no more");
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────

    function _pool(int24 spacing) internal returns (PoolId) {
        PoolKey memory key = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, spacing, IHooks(address(hook)));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        return key.toId();
    }

    function _liquidPool(int24 spacing) internal returns (PoolKey memory key) {
        key = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, spacing, IHooks(address(hook)));
        poolManager.initialize(key, SQRT_PRICE_1_1);
        positionManager.mint(
            key,
            TickMath.minUsableTick(spacing),
            TickMath.maxUsableTick(spacing),
            100_000e18,
            type(uint128).max,
            type(uint128).max,
            address(this),
            vm.getBlockTimestamp(),
            ""
        );
    }

    function _fund(address who) internal {
        MockERC20(Currency.unwrap(currency0)).mint(who, 1_000_000e18);
        MockERC20(Currency.unwrap(currency1)).mint(who, 1_000_000e18);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();
    }

    function _swap(PoolKey memory key, address who, bool zeroForOne, uint256 amountIn) internal {
        vm.prank(who, who);
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", who, vm.getBlockTimestamp() + 1);
    }

    /// @dev What an unremarkable trader pays on an unremarkable trade in a fresh pool: the base fee.
    function _baseQuote(PoolId id) internal view returns (uint24 total) {
        IAntibodySignal.Signal signal;
        (signal, total,,) = hook.quote(id, trader, true, 1e18);
        assertEq(uint8(signal), uint8(IAntibodySignal.Signal.None), "the probe trade must be unremarkable");
    }
}
