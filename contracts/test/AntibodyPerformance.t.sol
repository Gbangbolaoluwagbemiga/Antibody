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

import {BaseTest} from "./utils/BaseTest.sol";
import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyBenchmark} from "../src/AntibodyBenchmark.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";
import {PositionValue} from "../src/libraries/PositionValue.sol";

/// @notice The submission's core claim, end to end: a curator is paid for beating doing nothing,
///         and for nothing else.
///
/// @dev Two pools on one pair. Trading flow is steered into one of them so that *where* the capital
///      sits decides what it earns — which is precisely the decision a curator is paid to make.
///      Each test states one sentence the README will make and stages it with real trading.
contract AntibodyPerformanceTest is BaseTest {
    using EasyPosm for *;
    using StateLibrary for IPoolManager;

    AntibodyHook internal hook;
    AntibodyVault internal vault;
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

    function setUp() public {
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

        address[4] memory everyone = [alice, bob, trader, curator];
        for (uint256 i = 0; i < everyone.length; i++) {
            token0.mint(everyone[i], 100_000_000e18);
            token1.mint(everyone[i], 100_000_000e18);
            vm.startPrank(everyone[i]);
            token0.approve(address(swapRouter), type(uint256).max);
            token1.approve(address(swapRouter), type(uint256).max);
            token1.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }
        _age();
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // The benchmark starts where the vault stands
    // ─────────────────────────────────────────────────────────────────────────────

    function test_benchmark_equalsTheVault_whenAPeriodOpens() public {
        _openFirstPeriodIn(0);
        assertApproxEqAbs(vault.benchmarkAssets(), vault.totalAssets(), 2, "the book opens worth exactly the vault");
        assertEq(vault.bookLength(), 1, "one frozen position");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Nothing is paid for doing nothing — or for money moving in and out
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The benchmark *is* doing nothing. A curator who does nothing matches it to the wei,
    ///      however much the pools trade, and is paid nothing.
    function test_curatorWhoDoesNothing_isPaidNothing() public {
        _openFirstPeriodIn(0);
        _flow(fine, 30, 600e18);
        _flow(standard, 30, 600e18);
        _endPeriod();

        assertApproxEqAbs(vault.totalAssets(), vault.benchmarkAssets(), 4, "matched to the wei");
        assertEq(vault.crystallize(), 0, "no fee for doing nothing");
    }

    /// @dev Deposits and exits are not skill. The benchmark takes every deposit and loses every exit
    ///      exactly as the vault does, so the gap between them does not move.
    function test_entriesAndExits_areNotCountedAsPerformance() public {
        _openFirstPeriodIn(0);
        _deposit(bob, 5_000e18);
        _flow(fine, 15, 600e18);

        uint256 aliceShares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.redeem((aliceShares * 3) / 10, alice, alice);
        _flow(standard, 15, 600e18);
        _endPeriod();

        uint256 nav = vault.totalAssets();
        uint256 bench = vault.benchmarkAssets();
        uint256 gap = nav > bench ? nav - bench : bench - nav;
        assertLe(gap, nav / 1e12 + 10, "entries and exits moved the gap by no more than rounding");
        assertEq(vault.crystallize(), 0, "and earned the curator nothing");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Real outperformance is paid, at the agreed rate, once
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The curator moves the capital to where the flow is. The benchmark stays where it was.
    ///      The vault out-earns its benchmark, and the curator receives shares worth exactly 20% of
    ///      the outperformance per share above the high-water mark.
    function test_outperformance_isPaidAtTheAgreedRate() public {
        _openFirstPeriodIn(0);
        _move(0, 1);
        _flow(standard, 40, 800e18);
        _endPeriod();

        uint256 supply = vault.totalSupply();
        uint256 nav = vault.totalAssets();
        int256 excess = int256(nav) - int256(vault.benchmarkAssets());
        assertGt(excess, 0, "moving to the flow beat staying put");

        int256 cumulative = vault.cumulativeExcessPerShare() + (excess * 1e36) / int256(supply);
        uint256 expectedFee = (uint256(cumulative - vault.highWaterMark()) * supply / 1e36) * FEE_BPS / 10_000;

        // The curator may already hold shares from the first period, where deploying idle capital
        // into an earning pool beat a benchmark that was all idle cash — so measure the change.
        uint256 heldBefore = vault.balanceOf(curator);
        uint256 feeShares = vault.crystallize();
        assertGt(feeShares, 0);
        assertEq(vault.balanceOf(curator) - heldBefore, feeShares, "paid in shares, to the curator");
        assertApproxEqRel(vault.convertToAssets(feeShares), expectedFee, 1e9, "worth exactly the fee");
        assertApproxEqRel(expectedFee, (uint256(excess) * FEE_BPS) / 10_000, 0.01e18, "which is 20% of the outperformance");
    }

    /// @dev A curator who loses to doing nothing is paid nothing, and must earn the loss back before
    ///      the next fee: recovering half the deficit pays nothing either.
    function test_underperformance_paysNothing_andMustBeEarnedBack() public {
        _openFirstPeriodIn(1); // the book starts where the flow will be

        // Period: move away from the flow. Lose.
        _move(1, 0);
        _flow(standard, 40, 800e18);
        _endPeriod();
        assertEq(vault.crystallize(), 0, "no fee for underperforming");
        assertLt(vault.cumulativeExcessPerShare(), vault.highWaterMark(), "the deficit is remembered");

        // Period: move back to the flow and win back about half of it.
        _move(0, 1);
        _flow(standard, 20, 800e18);
        _endPeriod();
        assertEq(vault.crystallize(), 0, "recovering part of a loss is not outperformance");
        assertLt(vault.cumulativeExcessPerShare(), vault.highWaterMark(), "still under water");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Wash trading cannot buy a fee
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev A curator who wash-trades a pool the benchmark also sits in creates no outperformance at
    ///      all: the benchmark earns the same fees per unit of liquidity.
    function test_washTrading_whereTheBenchmarkAlsoIs_createsNoFee() public {
        _openFirstPeriodIn(1);
        _wash(standard, 30, 3_000e18);
        _endPeriod();
        assertApproxEqAbs(vault.totalAssets(), vault.benchmarkAssets(), 4, "both earned the same wash fees");
        assertEq(vault.crystallize(), 0);
    }

    /// @dev The other way round: move the vault into a pool the benchmark is not in, then wash-trade
    ///      it. The vault does out-earn its benchmark — and the curator pays every wash fee while
    ///      receiving 20% of the vault's slice of them back. It must cost more than it pays.
    function test_washTrading_intoAPoolOfYourOwn_costsMoreThanItPays() public {
        _openFirstPeriodIn(0);
        _move(0, 1);

        uint160 sqrtRecord = TickMath.getSqrtPriceAtTick(vault.priceRecordTick());
        uint256 walletBefore =
            PositionValue.inToken1(token0.balanceOf(curator), token1.balanceOf(curator), sqrtRecord);
        _wash(standard, 30, 3_000e18);
        _endPeriod();
        sqrtRecord = TickMath.getSqrtPriceAtTick(vault.priceRecordTick());
        uint256 walletAfter = PositionValue.inToken1(token0.balanceOf(curator), token1.balanceOf(curator), sqrtRecord);

        uint256 feeShares = vault.crystallize();
        uint256 earned = vault.convertToAssets(feeShares);
        uint256 spent = walletBefore - walletAfter;

        assertGt(earned, 0, "the wash did produce outperformance");
        assertGt(spent, earned * 3, "and cost the curator several times what it paid them");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Mechanics
    // ─────────────────────────────────────────────────────────────────────────────

    function test_crystallize_waitsForThePeriodToEnd() public {
        _deposit(alice, 1_000e18);
        vm.expectRevert(AntibodyVault.EpochNotOver.selector);
        vault.crystallize();
    }

    function test_crystallize_isOpenToAnyone() public {
        _openFirstPeriodIn(0);
        _endPeriod();
        vm.prank(makeAddr("anyone"));
        vault.crystallize();
        assertEq(vault.epochStart(), block.timestamp, "a new period opened");
    }

    function test_feeRate_andPeriod_areBounded() public {
        vm.expectRevert(AntibodyVault.FeeTooHigh.selector);
        _newVault(3_001, 1 days);
        vm.expectRevert(AntibodyVault.EpochOutOfBounds.selector);
        _newVault(FEE_BPS, 59 minutes);
        vm.expectRevert(AntibodyVault.EpochOutOfBounds.selector);
        _newVault(FEE_BPS, 91 days);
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
        if (block.timestamp + 720 < end) {
            vm.warp(end - 720);
            vm.roll(block.number + 1);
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
            block.timestamp,
            ""
        );
    }

    function _swapAs(address who, PoolKey memory key, bool zeroForOne, uint256 amountIn) internal {
        vm.prank(who, who);
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", who, block.timestamp + 1);
    }

    function _nextBlock(uint256 secondsLater) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + secondsLater);
    }
}
