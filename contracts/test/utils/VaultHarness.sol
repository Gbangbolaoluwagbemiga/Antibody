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
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {BaseTest} from "./BaseTest.sol";
import {EasyPosm} from "./libraries/EasyPosm.sol";

import {AntibodyHook} from "../../src/AntibodyHook.sol";
import {AntibodyVault} from "../../src/AntibodyVault.sol";
import {AntibodyBenchmark} from "../../src/AntibodyBenchmark.sol";
import {CuratorRegistry} from "../../src/CuratorRegistry.sol";
import {AntibodyFlags} from "../../src/libraries/AntibodyFlags.sol";
import {PositionValue} from "../../src/libraries/PositionValue.sol";

/// @notice The world every vault test runs in: an Antibody hook, two pools on one pair (the 0.05%
///         tier, which is also the price source, and the 0.30% tier), funded traders, and the moves
///         a curator, the market and arbitrageurs make on it.
/// @dev Shared so that the performance and curation suites are measured against an identical world.
///      Helpers act on `vault`, which a suite may replace — the curation suite swaps in a vault
///      opened through the factory.
abstract contract VaultHarness is BaseTest {
    using EasyPosm for *;
    using StateLibrary for IPoolManager;

    AntibodyHook internal hook;
    AntibodyVault internal vault;
    address[4] internal everyone;
    AntibodyBenchmark internal benchmark;

    PoolKey internal fine; // 0.05%, spacing 10 — price source
    PoolKey internal standard; // 0.30%, spacing 60
    MockERC20 internal token0;
    MockERC20 internal token1;

    address internal curator = makeAddr("curator");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal trader = makeAddr("trader");

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    uint32 internal constant WINDOW = 600;
    uint16 internal constant FEE_BPS = 2_000;
    int24 internal constant LOWER = -600;
    int24 internal constant UPPER = 600;

    function setUp() public virtual {
        deployArtifactsAndLabel();
        (Currency c0, Currency c1) = deployCurrencyPair();
        token0 = MockERC20(Currency.unwrap(c0));
        token1 = MockERC20(Currency.unwrap(c1));

        address hookAddress = address(AntibodyFlags.FLAGS ^ (0x4321 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(poolManager, address(this)), hookAddress);
        hook = AntibodyHook(hookAddress);

        vm.warp(1_000_000);
        vm.roll(1_000);

        fine = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(hookAddress));
        standard = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hookAddress));
        _openPool(fine);
        _openPool(standard);
        hook.increaseObservationCardinalityNext(64, fine.toId());

        benchmark = new AntibodyBenchmark(poolManager);
        vault = _newVault(FEE_BPS, 1 days);

        everyone = [alice, bob, trader, curator];
        for (uint256 i = 0; i < everyone.length; i++) {
            token0.mint(everyone[i], 100_000_000e18);
            token1.mint(everyone[i], 100_000_000e18);
            vm.startPrank(everyone[i]);
            token0.approve(address(swapRouter), type(uint256).max);
            token1.approve(address(swapRouter), type(uint256).max);
            vm.stopPrank();
        }
        _approve(vault);
        _age();
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev Alice deposits, the curator deploys into `pool`, and the first period is closed so the
    ///      next one opens with the book frozen there. The first period's deploy cost is the only
    ///      performance it records.
    function _openFirstPeriodIn(uint8 pool) internal {
        _deposit(alice, 4_000e18);
        _deployInto(pool);
        _arbitrage();
        _endPeriod();
        vault.crystallize();
    }

    /// @dev The way a real curator has to do it: the vault caps any one swap at 2% of price drift,
    ///      so half the capital is swapped in 500-token pieces with the price record catching up in
    ///      between, and only then put to work.
    function _deployInto(uint8 pool) internal {
        uint256 toSwap = vault.idleAsset() / 2;
        while (toSwap > 0) {
            uint256 piece = toSwap < 500e18 ? toSwap : 500e18;
            AntibodyVault.Action[] memory swap = new AntibodyVault.Action[](1);
            swap[0] = AntibodyVault.Action(AntibodyVault.Op.Swap, 0, 0, 0, 0, false, uint128(piece));
            vm.prank(curator);
            vault.rebalance(swap);
            toSwap -= piece;
            _arbitrage();
            _age();
        }

        AntibodyVault.Action[] memory add = new AntibodyVault.Action[](1);
        add[0] = AntibodyVault.Action(AntibodyVault.Op.Add, pool, LOWER, UPPER, _affordable(pool == 0 ? fine : standard), false, 0);
        vm.prank(curator);
        vault.rebalance(add);
    }

    /// @dev Move every unit of liquidity from one pool's range to the other's, in one unlock.
    function _move(uint8 from, uint8 to) internal {
        _arbitrage();
        _age();
        (uint128 held,,) =
            poolManager.getPositionInfo((from == 0 ? fine : standard).toId(), address(vault), LOWER, UPPER, bytes32(0));
        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](2);
        a[0] = AntibodyVault.Action(AntibodyVault.Op.Remove, from, LOWER, UPPER, held, false, 0);
        a[1] = AntibodyVault.Action(AntibodyVault.Op.Add, to, LOWER, UPPER, held, false, 0);
        vm.prank(curator);
        vault.rebalance(a);
    }

    function _affordable(PoolKey memory key) internal view returns (uint128) {
        (uint160 spot,,,) = poolManager.getSlot0(key.toId());
        return LiquidityAmounts.getLiquidityForAmounts(
            spot,
            TickMath.getSqrtPriceAtTick(LOWER),
            TickMath.getSqrtPriceAtTick(UPPER),
            (poolManager.balanceOf(address(vault), key.currency0.toId()) * 95) / 100,
            (poolManager.balanceOf(address(vault), key.currency1.toId()) * 95) / 100
        );
    }

    /// @dev Two-way trading in one pool, then arbitrage back into line.
    function _flow(PoolKey memory key, uint256 rounds, uint256 size) internal {
        for (uint256 i = 0; i < rounds; i++) {
            _nextBlock(20);
            _swapAs(trader, key, i % 2 == 0, size);
        }
        _arbitrage();
    }

    /// @dev The curator's own wallet trading back and forth, as fast as it can.
    function _wash(PoolKey memory key, uint256 rounds, uint256 size) internal {
        for (uint256 i = 0; i < rounds; i++) {
            _nextBlock(20);
            _swapAs(curator, key, true, size);
            _nextBlock(20);
            _swapAs(curator, key, false, size);
        }
        _arbitrage();
    }

    function _endPeriod() internal {
        uint256 end = uint256(vault.epochStart()) + vault.epochLength();
        if (vm.getBlockTimestamp() + 720 < end) {
            vm.warp(end - 720);
            vm.roll(vm.getBlockNumber() + 1);
        }
        _age();
    }

    function _arbitrage() internal {
        for (uint256 k = 0; k < 4; k++) {
            _nextBlock(12);
            (uint160 target,,,) = poolManager.getSlot0(fine.toId());
            (uint160 current,,,) = poolManager.getSlot0(standard.toId());
            uint128 liquidity = poolManager.getLiquidity(standard.toId());
            if (current < target) {
                uint256 amount = SqrtPriceMath.getAmount1Delta(current, target, liquidity, true);
                if (amount < 1e12) return;
                _swapAs(trader, standard, false, amount);
            } else if (current > target) {
                uint256 amount = SqrtPriceMath.getAmount0Delta(target, current, liquidity, true);
                if (amount < 1e12) return;
                _swapAs(trader, standard, true, amount);
            } else {
                return;
            }
        }
    }

    /// @dev A window's worth of ordinary flow in the price-source pool, so the record is fresh.
    ///      Sizes vary — 100, 400 and 700 tokens, each in a matched up/down pair so the price does not
    ///      drift — because real flow does. Uniform flow teaches Antibody that every trade is one
    ///      size, and it then prices any larger swap, the vault's own included, as an anomaly.
    function _age() internal {
        uint256[3] memory sizes = [uint256(100e18), 400e18, 700e18];
        for (uint256 i = 0; i < 12; i++) {
            _nextBlock(WINDOW / 10);
            _swapAs(trader, fine, i % 2 == 0, sizes[(i / 2) % 3]);
        }
    }

    function _approve(AntibodyVault v) internal {
        for (uint256 i = 0; i < everyone.length; i++) {
            vm.prank(everyone[i]);
            token1.approve(address(v), type(uint256).max);
        }
    }

    function _deposit(address who, uint256 assets) internal returns (uint256) {
        vm.prank(who);
        return vault.deposit(assets, who);
    }

    function _newVault(uint16 feeBps, uint32 epoch) internal returns (AntibodyVault) {
        PoolKey[] memory universe = new PoolKey[](2);
        universe[0] = fine;
        universe[1] = standard;
        return new AntibodyVault(
            AntibodyVault.Config({
                poolManager: poolManager,
                hook: hook,
                benchmark: benchmark,
                registry: CuratorRegistry(address(0)),
                assetIsToken0: false,
                curator: curator,
                twapWindow: WINDOW,
                performanceFeeBps: feeBps,
                epochLength: epoch
            }),
            universe,
            "Antibody Vault",
            "abVAULT"
        );
    }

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

    function _swapAs(address who, PoolKey memory key, bool zeroForOne, uint256 amountIn) internal {
        vm.prank(who, who);
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", who, vm.getBlockTimestamp() + 1);
    }

    function _nextBlock(uint256 secondsLater) internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + secondsLater);
    }
}
