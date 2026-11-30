// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {CurationBase} from "./curation/CurationBase.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyFlowLens} from "../src/AntibodyFlowLens.sol";

/// @notice The market a curated vault needs in order to be worth demonstrating. Three roles, each
///         run from its own account by `script/demo/keeper.sh`:
///
///         flow(seed)       — an ordinary trader: one swap of varied size in one of the three pools.
///                            Mean-reverting around the opening price, so the market moves and
///                            comes back rather than wandering off.
///         arbitrage()      — keeps the 0.30% and 1% pools priced in line with the 0.05% pool. The
///                            vault refuses to operate while any of its pools sits more than 1% from
///                            the price record, so without this a quiet testnet freezes every vault.
///         settle(vault)    — anyone: closes a finished period so the registry records it.
///         curate(vault)    — the vault's curator, putting idle capital to work in steps its guards
///                            allow: a swap small enough to stay under the drift limit, then
///                            liquidity in the vault's range. Tight also re-centres its range when
///                            the price reaches its outer quarter, so it is actively managed and its
///                            record can differ from the passive control's.
contract KeeperScript is CurationBase {
    using StateLibrary for IPoolManager;

    int24 internal constant WANDER = 400; // past this many ticks from the opening price, flow leans back
    int24 internal constant CALM = 90; // the vault's own limit is 100; leave a margin
    uint256 internal constant CHUNK = 5_000e6; // tUSDC per curator swap: ~30 ticks of impact

    // ─────────────────────────────────────────────────────────────────────────────
    // Flow
    // ─────────────────────────────────────────────────────────────────────────────

    function flow(uint256 seed) external {
        _uniswap();
        address weth = _read("weth");
        address usdc = _read("usdc");

        uint256 r = uint256(keccak256(abi.encode(seed, block.timestamp)));
        uint256 roll = r % 10;
        PoolKey memory key = _key(roll < 5 ? 0 : roll < 8 ? 1 : 2);

        // Sizes from 0.05 to ~1.65 tWETH, skewed small, as real flow is. Kept well under the ~1% a
        // 1,000-tWETH pool moves on a 5-tWETH trade, so ordinary flow alone never trips a vault's
        // calm-price guard; a real price move still can, and should.
        uint256 wethSize = (5e16 << ((r >> 8) % 6)) + ((r >> 16) % 5e16);
        bool wethIsToken0 = Currency.unwrap(key.currency0) == weth;
        int24 drift = _tick(key) - _anchor(wethIsToken0);
        bool sellWeth = (r >> 32) % 2 == 0;
        // Selling WETH lowers its price: tick falls when WETH is token0, rises when it is token1.
        int24 wethPriceDrift = wethIsToken0 ? drift : -drift;
        if (wethPriceDrift > WANDER) sellWeth = true;
        if (wethPriceDrift < -WANDER) sellWeth = false;

        uint160 p = _sqrtPrice(key);
        uint256 amountIn = sellWeth ? wethSize : (wethIsToken0 ? _token0InToken1(wethSize, p) : _token1InToken0(wethSize, p));
        bool zeroForOne = sellWeth == wethIsToken0;

        vm.startBroadcast();
        _topUp(weth, msg.sender, 100e18);
        _topUp(usdc, msg.sender, 300_000e6);
        _approveRouter(weth, msg.sender);
        _approveRouter(usdc, msg.sender);
        _swap(key, zeroForOne, amountIn, msg.sender);
        vm.stopBroadcast();

        console.log("flow: pool spacing", uint256(int256(key.tickSpacing)));
        console.log(sellWeth ? "  sold tWETH" : "  bought tWETH", wethSize);
    }

    /// @notice An aggressive trader, so the flow record has something to see: one address, three
    ///         outsized swaps back to back in one pool, rotating pools by `seed`. A repeat trader with
    ///         outsized trades inside eight blocks is what the hook's size detector charges, so this
    ///         volume is flagged, and the pool's flagged share rises. Disclosed as staged in the docs.
    /// @dev Run without --slow so the three land within a few blocks of each other.
    function toxic(uint256 seed) external {
        _uniswap();
        address weth = _read("weth");
        address usdc = _read("usdc");
        PoolKey memory key = _key(seed % 3);
        bool wethIsToken0 = Currency.unwrap(key.currency0) == weth;
        uint256 size = 8e18;
        uint160 p = _sqrtPrice(key);
        uint256 usdcSize = wethIsToken0 ? _token0InToken1(size, p) : _token1InToken0(size, p);

        vm.startBroadcast();
        _topUp(weth, msg.sender, 100e18);
        _topUp(usdc, msg.sender, 300_000e6);
        _approveRouter(weth, msg.sender);
        _approveRouter(usdc, msg.sender);
        for (uint256 i = 0; i < 3; i++) {
            bool sellWeth = i % 2 == 0;
            _swap(key, sellWeth == wethIsToken0, sellWeth ? size : usdcSize, msg.sender);
        }
        vm.stopBroadcast();
        console.log("toxic: burst in pool spacing", uint256(int256(key.tickSpacing)));
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Arbitrage
    // ─────────────────────────────────────────────────────────────────────────────

    function arbitrage() external {
        _uniswap();
        PoolKey memory source = _key(0);

        vm.startBroadcast();
        _topUp(_read("weth"), msg.sender, 1_000e18);
        _topUp(_read("usdc"), msg.sender, 3_000_000e6);
        _approveRouter(_read("weth"), msg.sender);
        _approveRouter(_read("usdc"), msg.sender);

        for (uint256 i = 1; i < 3; i++) {
            PoolKey memory key = _key(i);
            // Liquidity changes as the price crosses ranges, so close the gap in a few passes.
            for (uint256 pass = 0; pass < 3; pass++) {
                uint160 target = _sqrtPrice(source);
                uint160 current = _sqrtPrice(key);
                uint128 liquidity = poolManager.getLiquidity(key.toId());
                int24 gap = _tick(key) - _tick(source);
                if (gap < 3 && gap > -3) break;
                if (current < target) {
                    _swap(key, false, SqrtPriceMath.getAmount1Delta(current, target, liquidity, true), msg.sender);
                } else {
                    _swap(key, true, SqrtPriceMath.getAmount0Delta(target, current, liquidity, true), msg.sender);
                }
            }
            console.log("arbitrage: spacing", uint256(int256(key.tickSpacing)));
            console.logInt(int256(_tick(key) - _tick(source)));
        }
        vm.stopBroadcast();
    }

    /// @notice Move the 0.05% pool's price to `target`: a genuine market move, for rehearsing on a
    ///         fork what a curator does when the price runs. Run `arbitrage()` after it.
    function moveTo(int24 target) external {
        _uniswap();
        PoolKey memory key = _key(0);
        vm.startBroadcast();
        _topUp(_read("weth"), msg.sender, 5_000e18);
        _topUp(_read("usdc"), msg.sender, 15_000_000e6);
        _approveRouter(_read("weth"), msg.sender);
        _approveRouter(_read("usdc"), msg.sender);
        for (uint256 pass = 0; pass < 4; pass++) {
            uint160 want = TickMath.getSqrtPriceAtTick(target);
            uint160 current = _sqrtPrice(key);
            uint128 liquidity = poolManager.getLiquidity(key.toId());
            int24 gap = _tick(key) - target;
            if (gap < 3 && gap > -3) break;
            if (current < want) _swap(key, false, SqrtPriceMath.getAmount1Delta(current, want, liquidity, true), msg.sender);
            else _swap(key, true, SqrtPriceMath.getAmount0Delta(want, current, liquidity, true), msg.sender);
        }
        vm.stopBroadcast();
        console.log("moveTo: tick now");
        console.logInt(int256(_tick(key)));
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Curation
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice Close the vault's period once it is over: the fee is computed, the registry records
    ///         the result, and the next period starts. Anyone may call `crystallize`; the keeper does,
    ///         so a vault's record keeps accruing whether or not a depositor happens to settle it.
    function settle(AntibodyVault vault) external {
        _uniswap();
        uint256 ends = uint256(vault.epochStart()) + vault.epochLength();
        if (block.timestamp < ends) {
            console.log("settle: period still running, seconds left", ends - block.timestamp);
            return;
        }
        if (!_calm(vault)) {
            console.log("settle: a pool is away from the price record; the vault would refuse. Waiting.");
            return;
        }
        int256 before = vault.registry().scoreOf(address(vault));
        vm.startBroadcast();
        vault.crystallize();
        vm.stopBroadcast();
        console.log("settle: period closed. Score before / after:");
        console.logInt(before);
        console.logInt(vault.registry().scoreOf(address(vault)));
    }

    function curate(AntibodyVault vault) external {
        _uniswap();
        if (!_calm(vault)) {
            console.log("curate: a pool is away from the price record; the vault would refuse. Waiting.");
            return;
        }

        bytes32 sym = keccak256(bytes(vault.symbol()));
        bool tight = sym == keccak256("abTIGHT");
        bool passive = sym == keccak256("abPASSIVE");
        bool flow = sym == keccak256("abFLOW");
        // Tight: ±600 ticks in the 0.05% pool. Wide: ±3,000 in the 0.30%. Passive: ±3,000 in the 0.05%,
        // placed once (its key is never given to the keeper, so nobody touches it afterwards).
        uint8 pool = tight || passive ? 0 : 1;
        int24 halfWidth = tight ? int24(600) : int24(3_000);
        PoolKey memory key = _key(pool);

        vm.startBroadcast();

        // 0. Tight follows the price. Flow follows the flow lens: it sits in the pool the lens
        //    ranks first, and moves when another pool's clean fee rate is half again better. Wide and
        //    Passive never move a range.
        if (tight) _recentre(vault, key, pool, halfWidth);
        if (flow) {
            pool = _follow(vault);
            key = _key(pool);
        }

        // 1. Swap a chunk of idle tUSDC into tWETH while more than half the vault sits idle.
        uint256 nav = vault.totalAssets();
        uint256 idle = vault.idleAsset();
        if (idle > nav / 2 + CHUNK / 10) {
            uint256 want = idle - nav / 2;
            uint256 piece = _ordinaryPiece(_key(0), vault.assetIsToken0(), want < CHUNK ? want : CHUNK);
            if (piece > 0) {
                AntibodyVault.Action[] memory swap = new AntibodyVault.Action[](1);
                // Swaps always run in pool 0, the deepest and the price source.
                swap[0] = AntibodyVault.Action(AntibodyVault.Op.Swap, 0, 0, 0, 0, vault.assetIsToken0(), uint128(piece));
                vault.rebalance(swap);
                console.log("curate: swapped tUSDC", piece);
            }
        }

        // 2. Put what the vault can afford into its range.
        (int24 lower, int24 upper) = _range(vault, key, pool, halfWidth);
        uint128 liquidity = _affordable(vault, key, lower, upper);
        (uint128 held,,) = poolManager.getPositionInfo(key.toId(), address(vault), lower, upper, bytes32(0));
        // Leftover dust is not worth a transaction: add only what grows the position by 1% or more.
        if (liquidity > 0 && liquidity >= held / 100) {
            AntibodyVault.Action[] memory add = new AntibodyVault.Action[](1);
            add[0] = AntibodyVault.Action(AntibodyVault.Op.Add, pool, lower, upper, liquidity, false, 0);
            vault.rebalance(add);
            console.log("curate: added liquidity", uint256(liquidity));
        }
        vm.stopBroadcast();

        console.log("  NAV      ", vault.totalAssets());
        console.log("  benchmark", vault.benchmarkAssets());
    }

    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev The largest swap, up to `cap`, that Antibody would charge only the pool's base fee.
    ///      A vault's swap passes through the same hook as everyone's, and a piece far larger than the
    ///      pool's ordinary flow is priced as an anomaly — enough to trip the vault's own 0.5% loss
    ///      bound. So the curator asks the hook first and trades like an ordinary participant.
    function _ordinaryPiece(PoolKey memory key, bool zeroForOne, uint256 cap) private view returns (uint256 lo) {
        AntibodyHook hook = AntibodyHook(_read("hook"));
        uint24 base = hook.baseFeeOf(key.toId());
        uint256 hi = cap;
        (, uint24 fee,,) = hook.quote(key.toId(), msg.sender, zeroForOne, cap);
        if (fee <= base) return cap;
        for (uint256 i = 0; i < 24; i++) {
            uint256 mid = (lo + hi) / 2;
            (, fee,,) = hook.quote(key.toId(), msg.sender, zeroForOne, mid);
            if (fee <= base) lo = mid;
            else hi = mid;
        }
    }

    function _anchor(bool wethIsToken0) private pure returns (int24) {
        return wethIsToken0 ? int24(-196_200) : int24(196_200);
    }

    /// @dev Value of `amount1` of token1 in token0 at `sqrtPriceX96`.
    function _token1InToken0(uint256 amount1, uint160 p) private pure returns (uint256) {
        return (amount1 << 96) / p * (1 << 96) / p;
    }

    function _calm(AntibodyVault vault) private view returns (bool) {
        int24 record = vault.priceRecordTick();
        for (uint256 i = 0; i < vault.poolCount(); i++) {
            int24 gap = _tick(vault.poolAt(i)) - record;
            if (gap > CALM || gap < -CALM) return false;
        }
        return true;
    }

    /// @dev The range the vault already holds in `pool`, or a fresh one centred on spot.
    function _range(AntibodyVault vault, PoolKey memory key, uint8 pool, int24 halfWidth)
        private
        view
        returns (int24 lower, int24 upper)
    {
        uint128 held;
        (lower, upper, held) = _live(vault, key, pool);
        if (held > 1) return (lower, upper);
        int24 s = key.tickSpacing;
        int24 centre = (_tick(key) / s) * s;
        return (centre - halfWidth, centre + halfWidth);
    }

    /// @dev The vault's working range in `pool`: the one holding the most liquidity. A range the
    ///      benchmark still holds keeps a single unit after it is emptied, until the period ends, so
    ///      "the first range listed" can be one the curator has already left.
    function _live(AntibodyVault vault, PoolKey memory key, uint8 pool)
        private
        view
        returns (int24 lower, int24 upper, uint128 held)
    {
        for (uint256 i = 0; i < vault.rangeCount(); i++) {
            AntibodyVault.Range memory r = vault.rangeAt(i);
            if (r.pool != pool) continue;
            (uint128 l,,) = poolManager.getPositionInfo(key.toId(), address(vault), r.tickLower, r.tickUpper, bytes32(0));
            if (l > held) (lower, upper, held) = (r.tickLower, r.tickUpper, l);
        }
    }

    /// @dev Flow's choice of pool, acted on: where its liquidity is now, or the pool the lens ranks
    ///      first if that pays half again as much from unflagged flow. Moving removes the range; the
    ///      usual top-up then adds one centred on spot in the new pool. No swap.
    function _follow(AntibodyVault vault) private returns (uint8) {
        AntibodyFlowLens lens = AntibodyFlowLens(_read("lens"));
        PoolKey[] memory keys = new PoolKey[](vault.poolCount());
        for (uint256 i = 0; i < keys.length; i++) keys[i] = vault.poolAt(i);
        (AntibodyFlowLens.PoolFlow[] memory flows, uint256 best) = lens.rank(keys);

        (uint8 at, int24 lower, int24 upper, uint128 held) = (0, 0, 0, 0);
        for (uint256 i = 0; i < vault.rangeCount(); i++) {
            AntibodyVault.Range memory r = vault.rangeAt(i);
            (uint128 l,,) = poolManager.getPositionInfo(keys[r.pool].toId(), address(vault), r.tickLower, r.tickUpper, bytes32(0));
            if (l > held) (at, lower, upper, held) = (r.pool, r.tickLower, r.tickUpper, l);
        }
        if (held <= 1) return uint8(best); // nothing placed yet: start in the pool the lens ranks first
        if (best == at || flows[best].cleanFeeRate * 2 <= flows[at].cleanFeeRate * 3) return at;

        AntibodyVault.Action[] memory out = new AntibodyVault.Action[](1);
        out[0] = AntibodyVault.Action(AntibodyVault.Op.Remove, at, lower, upper, held, false, 0);
        vault.rebalance(out);
        console.log("curate: moved to the cleaner pool, toxic bps from / to");
        console.log(flows[at].toxicShareBps, flows[best].toxicShareBps);
        return uint8(best);
    }

    /// @dev Move the working range to one centred on spot once the price reaches its outer quarter
    ///      (or leaves it), in one rebalance: remove it all, add what that and the idle claims fund.
    ///      No swap, so the vault's 0.5% loss bound is never at stake.
    function _recentre(AntibodyVault vault, PoolKey memory key, uint8 pool, int24 halfWidth) private {
        (int24 lower, int24 upper, uint128 held) = _live(vault, key, pool);
        if (held <= 1) return;
        int24 tick = _tick(key);
        int24 margin = (upper - lower) / 4;
        if (tick > lower + margin && tick < upper - margin) return;

        int24 s = key.tickSpacing;
        int24 centre = (tick / s) * s;
        (int24 newLower, int24 newUpper) = (centre - halfWidth, centre + halfWidth);
        if (newLower == lower) return;

        uint160 p = _sqrtPrice(key);
        (uint160 a, uint160 b) = (TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper));
        uint256 out0;
        uint256 out1;
        if (p <= a) {
            out0 = SqrtPriceMath.getAmount0Delta(a, b, held, false);
        } else if (p >= b) {
            out1 = SqrtPriceMath.getAmount1Delta(a, b, held, false);
        } else {
            out0 = SqrtPriceMath.getAmount0Delta(p, b, held, false);
            out1 = SqrtPriceMath.getAmount1Delta(a, p, held, false);
        }
        uint256 c0 = poolManager.balanceOf(address(vault), key.currency0.toId()) + out0;
        uint256 c1 = poolManager.balanceOf(address(vault), key.currency1.toId()) + out1;
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            p, TickMath.getSqrtPriceAtTick(newLower), TickMath.getSqrtPriceAtTick(newUpper), c0 * 95 / 100, c1 * 95 / 100
        );

        AntibodyVault.Action[] memory moves = new AntibodyVault.Action[](liquidity > 0 ? 2 : 1);
        moves[0] = AntibodyVault.Action(AntibodyVault.Op.Remove, pool, lower, upper, held, false, 0);
        if (liquidity > 0) moves[1] = AntibodyVault.Action(AntibodyVault.Op.Add, pool, newLower, newUpper, liquidity, false, 0);
        vault.rebalance(moves);
        console.log("curate: re-centred on tick");
        console.logInt(int256(centre));
    }

    /// @dev 95% of what the vault's idle claims can fund in [lower, upper] at spot.
    function _affordable(AntibodyVault vault, PoolKey memory key, int24 lower, int24 upper)
        private
        view
        returns (uint128)
    {
        uint256 c0 = poolManager.balanceOf(address(vault), key.currency0.toId());
        uint256 c1 = poolManager.balanceOf(address(vault), key.currency1.toId());
        return LiquidityAmounts.getLiquidityForAmounts(
            _sqrtPrice(key), TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), c0 * 95 / 100, c1 * 95 / 100
        );
    }
}
