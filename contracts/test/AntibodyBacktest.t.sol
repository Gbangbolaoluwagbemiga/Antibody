// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {ClaimsWrapper} from "./utils/ClaimsWrapper.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyBenchmark} from "../src/AntibodyBenchmark.sol";
import {CuratorRegistry} from "../src/CuratorRegistry.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";
import {IAntibodySignal} from "../src/interfaces/IAntibodySignal.sol";
import {AntibodyFlowLens} from "../src/AntibodyFlowLens.sol";

/// @notice A day of real Ethereum mainnet USDC/WETH flow, replayed through Antibody and four
///         curated vaults, reported in dollars.
///
/// @dev The fixture (`research/backtest/fetch_flow.py`) holds every swap the Uniswap v3 USDC/WETH
///      0.05% and 0.30% pools saw over 7,200 blocks: the price each swap left the pool at, its block,
///      and its transaction's true sender. The tokens here have the real decimals and the real
///      ordering, so mainnet's sqrtPriceX96 is used as-is.
///
///      Each swap is replayed by driving the local pool to exactly the price the mainnet swap left
///      behind, as that swap's sender, in that swap's block. The amount needed is found by probing
///      against a snapshot, so the hook is shown a real swap of the real relative size. An LP's
///      income and loss depend only on the price path and its own liquidity, so per-dollar results
///      follow mainnet exactly; and Antibody sees the same senders, in the same order, moving the
///      price by the same amounts.
///
///      What this cannot know: whether flow that Antibody prices higher would still have traded.
///      Every swap is charged what Antibody would have charged, and the premium is reported, not
///      assumed away or assumed earned.
///
///      Six vaults hold $1M each, half in each token:
///        Passive 0.05%  ±10%  never rebalanced
///        Active  0.05%  ±2%   re-centred whenever spot leaves the middle half of its range
///        Passive 0.30%  ±10%  never rebalanced
///        Active  0.30%  ±2%   re-centred likewise
///        APR-chasing    ±10%  each period, moves to the pool that paid the most fees per unit of
///                             liquidity last period: what curators do today
///        Flow quality   ±10%  each period, moves to the pool `AntibodyFlowLens` ranks first: the most
///                             base-fee income from flow the hook did not flag
///      The last two start in the 0.05% pool and differ only in how they choose.
///      Periods are four hours; each is settled, and the protocol's own numbers — value against the
///      passive benchmark of the vault's frozen positions — are what is reported.
///
///      Heavy (eight thousand swaps); opt-in:  BACKTEST=1 forge test --match-contract AntibodyBacktest -vv
contract AntibodyBacktestTest is BaseTest {
    using EasyPosm for *;
    using StateLibrary for IPoolManager;
    using stdJson for string;

    struct Flow {
        uint256[] blockOffset;
        uint256[] origin;
        uint256[] sqrtPrice;
        uint256 start;
        uint256 cursor;
    }

    struct Strategy {
        AntibodyVault vault;
        uint8 pool;
        int24 halfWidth;
        bool active;
        uint256 start0;
        uint256 start1;
        uint256 startValue;
        int256 edge; // sum of (nav - benchmark) at each settlement, in USDC units
        uint256 feeShares;
        uint256 rebalances;
        uint256 refused; // wanted to re-centre, but the price guard said no
        uint8 allocator; // 0: stays in its pool; 1: APR-chasing; 2: flow quality
        uint256 periodsIn0; // periods spent in each pool, for the allocators
        uint256 periodsIn1;
    }

    MockERC20 internal usdc;
    MockERC20 internal weth;
    AntibodyHook internal hook;
    AntibodyBenchmark internal benchmark;
    PoolSwapTest internal swapper;
    ClaimsWrapper internal wrapper;
    PoolKey[2] internal pools;
    Flow[2] internal flows;
    Strategy[6] internal strategies;
    AntibodyFlowLens internal lens;
    uint256[2] internal periodFees; // fees each pool paid since the allocators last chose, USD
    uint256 internal constant N = 6;

    address internal curator = makeAddr("curator");
    address internal depositor = makeAddr("depositor");

    uint256 internal constant T0 = 1_800_000_000;
    uint256 internal constant B0 = 20_000_000;
    uint32 internal constant EPOCH = 4 hours;

    // Per pool: swaps replayed, volume in USDC, base-fee revenue and Antibody's premium on top.
    uint256[2] internal swaps;
    uint256[2] internal volume;
    uint256[2] internal baseFees;
    uint256[2] internal premium;
    uint256[5] internal signals;
    uint256[5] internal premiumBySignal; // USD
    uint256[5] internal volumeBySignal; // USD
    // Per strategy: fee income in USD, and the part of it that was Antibody's premium.
    uint256[6] internal earnedUsd;
    uint256[6] internal premiumEarnedUsd;

    function setUp() public {
        if (!vm.envOr("BACKTEST", false)) vm.skip(true);
        deployArtifactsAndLabel();

        // Real decimals and real ordering: USDC sorts before WETH on mainnet, and must here too, so
        // the fixture's prices need no translation.
        deployCodeTo("MockERC20.sol:MockERC20", abi.encode("USD Coin", "USDC", uint8(6)), address(0x1000));
        deployCodeTo("MockERC20.sol:MockERC20", abi.encode("Wrapped Ether", "WETH", uint8(18)), address(0x2000));
        usdc = MockERC20(address(0x1000));
        weth = MockERC20(address(0x2000));

        address hookAddress = address(AntibodyFlags.FLAGS ^ (0x7777 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(poolManager, address(this)), hookAddress);
        hook = AntibodyHook(hookAddress);
        benchmark = new AntibodyBenchmark(poolManager);
        swapper = new PoolSwapTest(poolManager);
        lens = new AntibodyFlowLens(poolManager, hook);
        wrapper = new ClaimsWrapper(poolManager);

        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/backtest_flow.json"));
        _load(json, ".fine", 0);
        _load(json, ".standard", 1);

        vm.warp(T0 - 700);
        vm.roll(B0 - 1);
        pools[0] = PoolKey(Currency.wrap(address(usdc)), Currency.wrap(address(weth)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 10, IHooks(hookAddress));
        pools[1] = PoolKey(Currency.wrap(address(usdc)), Currency.wrap(address(weth)), LPFeeLibrary.DYNAMIC_FEE_FLAG, 60, IHooks(hookAddress));
        for (uint256 i = 0; i < 2; i++) {
            poolManager.initialize(pools[i], uint160(flows[i].start));
            _background(pools[i]);
        }
        hook.increaseObservationCardinalityNext(400, pools[0].toId());
        // Sensitivity: BACKTEST_K widens the statistical band (default 3, owner-settable 2..10).
        uint8 k = uint8(vm.envOr("BACKTEST_K", uint256(3)));
        if (k != hook.k()) hook.setParameters(k, hook.minSamples(), hook.baseFee());

        usdc.mint(address(this), 1e30);
        weth.mint(address(this), 1e40);
        usdc.approve(address(swapper), type(uint256).max);
        weth.approve(address(swapper), type(uint256).max);

        vm.warp(T0);
        vm.roll(B0);
        strategies[0] = _open("Passive 0.05%", 0, 1_000, false);
        strategies[1] = _open("Active 0.05%", 0, 200, true);
        strategies[2] = _open("Passive 0.30%", 1, 1_020, false);
        strategies[3] = _open("Active 0.30%", 1, 180, true);
        strategies[4] = _open("APR-chasing", 0, 1_000, false);
        strategies[4].allocator = 1;
        strategies[5] = _open("Flow quality", 0, 1_000, false);
        strategies[5].allocator = 2;
    }

    function test_backtest_aDayOfMainnetFlow() public {
        uint256 last = flows[0].blockOffset[flows[0].blockOffset.length - 1];
        // BACKTEST_BLOCKS replays only the first N blocks — for a quick look, not for the report.
        last = vm.envOr("BACKTEST_BLOCKS", last);
        uint256 nextSettle = T0 + EPOCH;
        for (uint256 b = 0; b <= last; b++) {
            bool any = _replayBlock(0, b);
            any = _replayBlock(1, b) || any;
            if (!any) continue;
            if (b % 25 == 0) _curate();
            if (vm.getBlockTimestamp() >= nextSettle) {
                _settleAll();
                _allocate();
                nextSettle += EPOCH;
            }
        }
        _settleAll();
        _report();
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Replay
    // ─────────────────────────────────────────────────────────────────────────────

    function _replayBlock(uint256 p, uint256 b) internal returns (bool any) {
        Flow storage f = flows[p];
        while (f.cursor < f.blockOffset.length && f.blockOffset[f.cursor] == b) {
            if (!any) {
                vm.roll(B0 + 1 + b);
                vm.warp(T0 + 12 * (b + 1));
                any = true;
            }
            // An external call per swap, so its memory is released afterwards: one function frame
            // holding eight thousand swaps' worth of scratch arrays pays quadratic memory gas.
            this.replaySwap(p, uint160(f.sqrtPrice[f.cursor]), address(uint160(0x100000 + f.origin[f.cursor])));
            f.cursor++;
        }
    }

    /// @dev Move pool `p` to `target` as `origin`, paying whatever Antibody charges that swap.
    function replaySwap(uint256 p, uint160 target, address origin) external {
        require(msg.sender == address(this));
        PoolKey memory key = pools[p];
        (uint160 current,,,) = poolManager.getSlot0(key.toId());
        if (current == target) return;
        bool zeroForOne = target < current;

        // How much it takes to get there, at the fee that amount would be charged: probe twice
        // against a snapshot, the second time at the size the first one found.
        uint256 amount = _probe(key, zeroForOne, 1e36, target, origin);
        amount = _probe(key, zeroForOne, amount, target, origin);
        if (amount == 0) return;

        (IAntibodySignal.Signal signal, uint24 fee,,) = hook.quote(key.toId(), origin, zeroForOne, amount);
        (uint256[8][6] memory gBefore, uint128[8][6] memory lBefore) = _growth(p, zeroForOne);
        vm.prank(address(this), origin);
        BalanceDelta d = swapper.swap(key, SwapParams(zeroForOne, -int256(amount), target), PoolSwapTest.TestSettings(false, false), "");
        (uint256[8][6] memory gAfter,) = _growth(p, zeroForOne);
        uint256[6] memory earnedNow = _earned(gBefore, gAfter, lBefore);
        for (uint256 i = 0; i < N; i++) {
            if (strategies[i].pool != p) continue;
            uint256 earned = earnedNow[i];
            uint256 earnedInUsdc = zeroForOne ? earned : _wethInUsdc(earned, target);
            earnedUsd[i] += earnedInUsdc;
            premiumEarnedUsd[i] += earnedInUsdc * (fee - hook.baseFeeOf(key.toId())) / fee;
        }

        uint256 paid = uint256(int256(-(zeroForOne ? d.amount0() : d.amount1())));
        uint256 inUsdc = zeroForOne ? paid : _wethInUsdc(paid, target);
        uint24 base = hook.baseFeeOf(key.toId());
        swaps[p]++;
        volume[p] += inUsdc;
        baseFees[p] += inUsdc * base / 1e6;
        premium[p] += inUsdc * (fee - base) / 1e6;
        periodFees[p] += inUsdc * fee / 1e6;
        signals[uint8(signal)]++;
        premiumBySignal[uint8(signal)] += inUsdc * (fee - base) / 1e6;
        volumeBySignal[uint8(signal)] += inUsdc;
    }

    /// @dev Fee growth inside each of a strategy's ranges in pool `p`, and the liquidity there.
    ///      Fee growth wraps by design, so callers difference two readings before multiplying.
    function _growth(uint256 p, bool zeroForOne) internal view returns (uint256[8][6] memory g, uint128[8][6] memory l) {
        PoolId id = pools[p].toId();
        for (uint256 i = 0; i < N; i++) {
            Strategy storage s = strategies[i];
            if (s.pool != p) continue;
            uint256 n = s.vault.rangeCount();
            for (uint256 r = 0; r < n && r < 8; r++) {
                AntibodyVault.Range memory range = s.vault.rangeAt(r);
                (l[i][r],,) = poolManager.getPositionInfo(id, address(s.vault), range.tickLower, range.tickUpper, bytes32(0));
                (uint256 g0, uint256 g1) = poolManager.getFeeGrowthInside(id, range.tickLower, range.tickUpper);
                g[i][r] = zeroForOne ? g0 : g1;
            }
        }
    }

    /// @dev What each strategy's positions earned between two readings, in the input token — the
    ///      same formula v4 pays out with. Ranges are not added or removed during a swap.
    function _earned(uint256[8][6] memory g0, uint256[8][6] memory g1, uint128[8][6] memory l)
        internal
        pure
        returns (uint256[6] memory e)
    {
        for (uint256 i = 0; i < N; i++) {
            for (uint256 r = 0; r < 8; r++) {
                if (l[i][r] == 0) continue;
                uint256 delta;
                unchecked {
                    delta = g1[i][r] - g0[i][r];
                }
                e[i] += FullMath.mulDiv(delta, l[i][r], 1 << 128);
            }
        }
    }

    function _probe(PoolKey memory key, bool zeroForOne, uint256 amount, uint160 target, address origin)
        internal
        returns (uint256 used)
    {
        uint256 snap = vm.snapshotState();
        vm.prank(address(this), origin);
        try swapper.swap(key, SwapParams(zeroForOne, -int256(amount), target), PoolSwapTest.TestSettings(false, false), "")
        returns (BalanceDelta d) {
            used = uint256(int256(-(zeroForOne ? d.amount0() : d.amount1())));
        } catch {}
        vm.revertToStateAndDelete(snap);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Curation
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev Active strategies re-centre when spot leaves the middle half of their range. Liquidity
    ///      is moved without a swap: what the new range cannot use stays idle, as claims.
    function _curate() internal {
        for (uint256 i = 0; i < N; i++) {
            Strategy storage s = strategies[i];
            if (!s.active) continue;
            if (s.vault.rangeCount() == 0) continue;
            AntibodyVault.Range memory r = s.vault.rangeAt(0);
            (, int24 tick,,) = poolManager.getSlot0(pools[s.pool].toId());
            int24 quarter = (r.tickUpper - r.tickLower) / 4;
            if (tick > r.tickLower + quarter && tick < r.tickUpper - quarter) continue;
            if (!_calm(s.vault)) {
                s.refused++;
                continue;
            }
            (uint128 held,,) = poolManager.getPositionInfo(pools[s.pool].toId(), address(s.vault), r.tickLower, r.tickUpper, bytes32(0));
            AntibodyVault.Action[] memory out = new AntibodyVault.Action[](1);
            out[0] = AntibodyVault.Action(AntibodyVault.Op.Remove, s.pool, r.tickLower, r.tickUpper, held, false, 0);
            vm.prank(curator);
            s.vault.rebalance(out);
            _add(s, tick);
            s.rebalances++;
        }
    }

    function _add(Strategy storage s, int24 tick) internal {
        int24 spacing = pools[s.pool].tickSpacing;
        int24 centre = (tick / spacing) * spacing;
        int24 lower = centre - s.halfWidth;
        int24 upper = centre + s.halfWidth;
        (uint160 spot,,,) = poolManager.getSlot0(pools[s.pool].toId());
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            spot, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper),
            poolManager.balanceOf(address(s.vault), pools[0].currency0.toId()) * 999 / 1000,
            poolManager.balanceOf(address(s.vault), pools[0].currency1.toId()) * 999 / 1000
        );
        if (liquidity == 0) return;
        AntibodyVault.Action[] memory add = new AntibodyVault.Action[](1);
        add[0] = AntibodyVault.Action(AntibodyVault.Op.Add, s.pool, lower, upper, liquidity, false, 0);
        vm.prank(curator);
        s.vault.rebalance(add);
    }

    function _settleAll() internal {
        for (uint256 i = 0; i < N; i++) {
            Strategy storage s = strategies[i];
            if (vm.getBlockTimestamp() < uint256(s.vault.epochStart()) + EPOCH || !_calm(s.vault)) continue;
            int256 gap = int256(s.vault.totalAssets()) - int256(s.vault.benchmarkAssets());
            if (vm.envOr("BACKTEST_DEBUG", false)) {
                console2.log("DEBUG settle", s.vault.symbol(), vm.getBlockTimestamp());
                console2.log("   nav, bench", s.vault.totalAssets(), s.vault.benchmarkAssets());
                console2.log("   book idle", s.vault.bookIdle0(), s.vault.bookIdle1());
                console2.logInt(int256(s.vault.priceRecordTick()));
            }
            uint256 before = s.vault.balanceOf(curator);
            try s.vault.crystallize() {} catch {
                console2.log("DEBUG crystallize failed", s.vault.name(), vm.getBlockTimestamp());
                console2.log("  nav", s.vault.totalAssets());
                console2.log("  bench", s.vault.benchmarkAssets());
                console2.log("  supply", s.vault.totalSupply());
                console2.logInt(s.vault.cumulativeExcessPerShare());
                console2.logInt(s.vault.highWaterMark());
                console2.log("  ranges / book", s.vault.rangeCount(), s.vault.bookLength());
                revert("crystallize failed");
            }
            s.edge += gap;
            s.feeShares += s.vault.balanceOf(curator) - before;
        }
    }

    /// @dev The allocators choose once a period, just after it settles: the benchmark has just been
    ///      frozen where the vault stands, so the protocol's own edge measures whether moving beat
    ///      staying. APR-chasing goes where fees per unit of liquidity were highest last period; flow
    ///      quality goes where the lens ranks highest. A move removes the whole range and adds one
    ///      centred on spot in the chosen pool, with no swap.
    function _allocate() internal {
        uint256[2] memory aprRate;
        for (uint256 p = 0; p < 2; p++) {
            uint128 l = poolManager.getLiquidity(pools[p].toId());
            if (l > 0) aprRate[p] = periodFees[p] * 1e30 / l;
        }
        PoolKey[] memory keys = new PoolKey[](2);
        keys[0] = pools[0];
        keys[1] = pools[1];
        (, uint256 cleanest) = lens.rank(keys);

        for (uint256 i = 0; i < N; i++) {
            Strategy storage s = strategies[i];
            if (s.allocator == 0) continue;
            uint8 want = s.allocator == 1 ? (aprRate[1] > aprRate[0] ? 1 : 0) : uint8(cleanest);
            if (want != s.pool) {
                if (!_calm(s.vault)) {
                    s.refused++;
                } else {
                    (int24 lo, int24 hi, uint128 held) = _liveRange(s);
                    if (held > 0) {
                        AntibodyVault.Action[] memory out = new AntibodyVault.Action[](1);
                        out[0] = AntibodyVault.Action(AntibodyVault.Op.Remove, s.pool, lo, hi, held, false, 0);
                        vm.prank(curator);
                        s.vault.rebalance(out);
                    }
                    s.pool = want;
                    s.halfWidth = want == 0 ? int24(1_000) : int24(1_020);
                    (, int24 tick,,) = poolManager.getSlot0(pools[want].toId());
                    _add(s, tick);
                    s.rebalances++;
                }
            }
            if (s.pool == 0) s.periodsIn0++;
            else s.periodsIn1++;
        }
        periodFees[0] = 0;
        periodFees[1] = 0;
    }

    /// @dev The strategy's working range: the one in its pool holding the most liquidity (a range the
    ///      benchmark held keeps one unit after it is emptied, until the period ends).
    function _liveRange(Strategy storage s) internal view returns (int24 lo, int24 hi, uint128 held) {
        PoolId id = pools[s.pool].toId();
        for (uint256 r = 0; r < s.vault.rangeCount(); r++) {
            AntibodyVault.Range memory range = s.vault.rangeAt(r);
            if (range.pool != s.pool) continue;
            (uint128 l,,) = poolManager.getPositionInfo(id, address(s.vault), range.tickLower, range.tickUpper, bytes32(0));
            if (l > held) (lo, hi, held) = (range.tickLower, range.tickUpper, l);
        }
    }

    function _calm(AntibodyVault v) internal view returns (bool) {
        int24 record = v.priceRecordTick();
        for (uint256 i = 0; i < 2; i++) {
            (, int24 spot,,) = poolManager.getSlot0(pools[i].toId());
            int24 gap = spot > record ? spot - record : record - spot;
            if (gap > v.MAX_TWAP_DEVIATION()) return false;
        }
        return true;
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Report
    // ─────────────────────────────────────────────────────────────────────────────

    function _report() internal {
        (uint160 endPrice,,,) = poolManager.getSlot0(pools[0].toId());
        (uint160 startPrice) = uint160(flows[0].start);
        console2.log("=== A day of mainnet USDC/WETH, replayed through Antibody ===");
        console2.log("ETH price, start -> end (USD):", _wethInUsdc(1e18, startPrice) / 1e6, _wethInUsdc(1e18, endPrice) / 1e6);
        string[2] memory names = ["0.05%", "0.30%"];
        for (uint256 p = 0; p < 2; p++) {
            console2.log(string.concat("-- pool ", names[p]));
            console2.log("   swaps replayed          ", swaps[p]);
            console2.log("   volume (USD)            ", volume[p] / 1e6);
            console2.log("   base-fee revenue (USD)  ", baseFees[p] / 1e6);
            console2.log("   Antibody premium (USD)  ", premium[p] / 1e6);
        }
        console2.log("-- by signal: swaps / volume USD / premium USD");
        string[5] memory sig = ["   none          ", "   sandwichExit  ", "   blockReversal ", "   sizeAnomaly   ", "   crossPool     "];
        for (uint256 i = 0; i < 5; i++) {
            console2.log(sig[i], signals[i], volumeBySignal[i] / 1e6, premiumBySignal[i] / 1e6);
        }

        string memory out = "backtest";
        for (uint256 i = 0; i < N; i++) {
            Strategy storage s = strategies[i];
            uint256 nav = s.vault.totalAssets();
            uint256 hodl = s.start0 + _wethInUsdc(s.start1, endPrice);
            uint256 depositorValue = s.vault.convertToAssets(s.vault.balanceOf(depositor));
            console2.log(string.concat("-- ", s.vault.name()));
            console2.log("   value start / end (USD)       ", s.startValue / 1e6, nav / 1e6);
            console2.log("   held, not provided (USD)      ", hodl / 1e6);
            console2.log("   depositor's slice (USD)       ", depositorValue / 1e6);
            _logSigned("   LP result vs holding (USD)    ", int256(nav) - int256(hodl));
            _logSigned("   ... of which Antibody premium ", int256(premiumEarnedUsd[i]));
            _logSigned("   LP vs holding, base fee only  ", int256(nav) - int256(hodl) - int256(premiumEarnedUsd[i]));
            console2.log("   fee income, all (USD)         ", earnedUsd[i] / 1e6);
            _logSigned("   edge over benchmark (USD)     ", s.edge);
            console2.log("   curator fee (USD)             ", s.vault.convertToAssets(s.vault.balanceOf(curator)) / 1e6);
            console2.log("   re-centres / refused by guard ", s.rebalances, s.refused);
            if (s.allocator != 0) console2.log("   periods in 0.05% / in 0.30%   ", s.periodsIn0, s.periodsIn1);

            string memory k = string.concat("v", vm.toString(i));
            vm.serializeString(k, "name", s.vault.name());
            vm.serializeUint(k, "startValueUsd6", s.startValue);
            vm.serializeUint(k, "endValueUsd6", nav);
            vm.serializeUint(k, "holdValueUsd6", hodl);
            vm.serializeUint(k, "depositorValueUsd6", depositorValue);
            vm.serializeInt(k, "edgeOverBenchmarkUsd6", s.edge);
            vm.serializeUint(k, "feeIncomeUsd6", earnedUsd[i]);
            vm.serializeUint(k, "antibodyPremiumEarnedUsd6", premiumEarnedUsd[i]);
            vm.serializeUint(k, "rebalances", s.rebalances);
            vm.serializeUint(k, "periodsIn005", s.periodsIn0);
            vm.serializeUint(k, "periodsIn030", s.periodsIn1);
            string memory row = vm.serializeUint(k, "refusedByGuard", s.refused);
            vm.serializeString(out, s.vault.symbol(), row);
        }
        vm.serializeUint(out, "swaps", swaps[0] + swaps[1]);
        vm.serializeUint(out, "volumeUsd6", volume[0] + volume[1]);
        vm.serializeUint(out, "baseFeesUsd6", baseFees[0] + baseFees[1]);
        vm.serializeUint(out, "antibodyPremiumUsd6", premium[0] + premium[1]);
        vm.serializeUint(out, "ethStartUsd6", _wethInUsdc(1e18, startPrice));
        vm.serializeUint(out, "k", hook.k());
        vm.serializeUint(out, "sizeAnomalySwaps", signals[3]);
        vm.serializeUint(out, "sizeAnomalyPremiumUsd6", premiumBySignal[3]);
        vm.serializeUint(out, "blockReversalSwaps", signals[2]);
        vm.serializeUint(out, "blockReversalPremiumUsd6", premiumBySignal[2]);
        vm.serializeUint(out, "sandwichExitSwaps", signals[1]);
        string memory all = vm.serializeUint(out, "ethEndUsd6", _wethInUsdc(1e18, endPrice));
        vm.writeJson(all, string.concat(vm.projectRoot(), "/deployments/backtest-results-k", vm.toString(hook.k()), ".json"));
    }

    function _logSigned(string memory label, int256 v) internal pure {
        console2.log(label, v < 0 ? "-" : "+", uint256(v < 0 ? -v : v) / 1e6);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Setup helpers
    // ─────────────────────────────────────────────────────────────────────────────

    function _load(string memory json, string memory key, uint256 p) internal {
        flows[p].blockOffset = json.readUintArray(string.concat(key, ".block"));
        flows[p].origin = json.readUintArray(string.concat(key, ".origin"));
        string[] memory prices = json.readStringArray(string.concat(key, ".sqrtPriceX96"));
        flows[p].sqrtPrice = new uint256[](prices.length);
        for (uint256 i = 0; i < prices.length; i++) flows[p].sqrtPrice[i] = vm.parseUint(prices[i]);
        flows[p].start = vm.parseUint(json.readString(string.concat(key, ".startSqrtPriceX96")));
    }

    /// @dev Depth owned by someone else, full range, about $20M a side.
    function _background(PoolKey memory key) internal {
        (uint160 price,,,) = poolManager.getSlot0(key.toId());
        uint256 usdcSide = 20_000_000e6;
        uint256 wethSide = FullMath.mulDiv(FullMath.mulDiv(usdcSide, price, 1 << 96), price, 1 << 96);
        int24 lo = TickMath.minUsableTick(key.tickSpacing);
        int24 hi = TickMath.maxUsableTick(key.tickSpacing);
        uint128 l = LiquidityAmounts.getLiquidityForAmounts(price, TickMath.getSqrtPriceAtTick(lo), TickMath.getSqrtPriceAtTick(hi), usdcSide, wethSide);
        usdc.mint(address(this), usdcSide * 2);
        weth.mint(address(this), wethSide * 2);
        usdc.approve(address(permit2), type(uint256).max);
        weth.approve(address(permit2), type(uint256).max);
        permit2.approve(address(usdc), address(positionManager), type(uint160).max, type(uint48).max);
        permit2.approve(address(weth), address(positionManager), type(uint160).max, type(uint48).max);
        positionManager.mint(key, lo, hi, l, type(uint128).max, type(uint128).max, makeAddr("background"), T0, "");
    }

    /// @dev A $1M vault, half in each token, deposited in kind and put to work in one range.
    function _open(string memory name, uint8 pool, int24 halfWidth, bool active) internal returns (Strategy memory s) {
        PoolKey[] memory universe = new PoolKey[](2);
        universe[0] = pools[0];
        universe[1] = pools[1];
        s.vault = new AntibodyVault(
            AntibodyVault.Config(poolManager, hook, benchmark, CuratorRegistry(address(0)), true, curator, 600, 2_000, EPOCH),
            universe, name, _symbol(name, pool, active)
        );
        (uint160 price,,,) = poolManager.getSlot0(pools[0].toId());
        s.start0 = 500_000e6;
        s.start1 = FullMath.mulDiv(FullMath.mulDiv(s.start0, price, 1 << 96), price, 1 << 96); // WETH = USDC × price
        s.startValue = s.start0 + _wethInUsdc(s.start1, price);

        usdc.mint(depositor, s.start0);
        weth.mint(depositor, s.start1);
        vm.startPrank(depositor);
        usdc.approve(address(wrapper), s.start0);
        weth.approve(address(wrapper), s.start1);
        vm.stopPrank();
        wrapper.wrap(pools[0].currency0, pools[0].currency1, s.start0, s.start1, depositor, depositor);
        vm.startPrank(depositor);
        poolManager.setOperator(address(s.vault), true);
        s.vault.depositInKind(s.start0, s.start1, depositor);
        vm.stopPrank();

        s.pool = pool;
        s.halfWidth = halfWidth;
        s.active = active;
        (, int24 tick,,) = poolManager.getSlot0(pools[pool].toId());
        _addFor(s, tick);
    }

    function _addFor(Strategy memory s, int24 tick) internal {
        int24 spacing = pools[s.pool].tickSpacing;
        int24 centre = (tick / spacing) * spacing;
        (uint160 spot,,,) = poolManager.getSlot0(pools[s.pool].toId());
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            spot, TickMath.getSqrtPriceAtTick(centre - s.halfWidth), TickMath.getSqrtPriceAtTick(centre + s.halfWidth),
            poolManager.balanceOf(address(s.vault), pools[0].currency0.toId()) * 999 / 1000,
            poolManager.balanceOf(address(s.vault), pools[0].currency1.toId()) * 999 / 1000
        );
        AntibodyVault.Action[] memory add = new AntibodyVault.Action[](1);
        add[0] = AntibodyVault.Action(AntibodyVault.Op.Add, s.pool, centre - s.halfWidth, centre + s.halfWidth, liquidity, false, 0);
        vm.prank(curator);
        s.vault.rebalance(add);
    }

    function _symbol(string memory name, uint8 pool, bool active) internal pure returns (string memory) {
        bytes32 h = keccak256(bytes(name));
        if (h == keccak256("APR-chasing")) return "APR";
        if (h == keccak256("Flow quality")) return "FLOW";
        return active ? (pool == 0 ? "A05" : "A30") : (pool == 0 ? "P05" : "P30");
    }

    function _wethInUsdc(uint256 wethAmount, uint160 sqrtPriceX96) internal pure returns (uint256) {
        // price = token1 per token0 = WETH per USDC, so USDC = WETH / price.
        return FullMath.mulDiv(FullMath.mulDiv(wethAmount, 1 << 96, sqrtPriceX96), 1 << 96, sqrtPriceX96);
    }
}
