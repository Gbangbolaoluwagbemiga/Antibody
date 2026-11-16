// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IPoolManager, SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";

import {AntibodyHook} from "./AntibodyHook.sol";
import {AntibodyBenchmark} from "./AntibodyBenchmark.sol";
import {CuratorRegistry} from "./CuratorRegistry.sol";
import {PositionValue} from "./libraries/PositionValue.sol";

/// @title AntibodyVault
/// @author cripticdev — UHI11, project HK-UHI11-1158
/// @notice An ERC-4626 vault whose curator spreads LP capital across Antibody pools on one pair.
///
/// @dev ── Where the money is ───────────────────────────────────────────────────────────────────
///
///      Positions are held by the vault directly in the PoolManager, not through PositionManager
///      NFTs, so every move is the vault's own `unlock`. Capital not in a position is held as
///      ERC-6909 claims inside the PoolManager. Between operations the vault holds no ERC-20 at all
///      unless someone donated it.
///
///      ── What the curator can do ──────────────────────────────────────────────────────────────
///
///      One thing: `rebalance`, a list of remove / add / swap actions executed in a single unlock,
///      over pools fixed when the vault was created. The PoolManager nets every action's deltas and
///      the vault settles only what is left, from or into its claims. Moving liquidity from one pool
///      to another therefore moves no tokens across the vault's boundary and leaves nothing exposed
///      between transactions. A rebalance may not lose more than `MAX_REBALANCE_LOSS_BPS` of the
///      vault's value, measured at the price record — so a curator cannot feed the vault into a
///      sandwich of their own, however they arrange the actions.
///
///      ── What a share is worth ────────────────────────────────────────────────────────────────
///
///      Everything is valued at the Antibody hook's truncated time-weighted price, never at spot,
///      and deposits, exits and rebalances refuse to run while any pool's spot sits more than
///      `MAX_TWAP_DEVIATION` ticks from it. Pushing the price inside a block moves neither the share
///      price nor the terms anyone trades at.
///
///      ── Who pays for an exit ─────────────────────────────────────────────────────────────────
///
///      The person leaving. `redeem` withdraws their exact pro-rata slice of every position and of
///      idle capital, swaps the slice into the asset, and pays what that actually realises. The
///      holders who stay are left with exactly their slices, untouched. `redeemInKind` skips the
///      swap and pays both tokens, for exits too large to swap cheaply.
///
///      ── What the curator is paid for ────────────────────────────────────────────────────────
///
///      Beating doing nothing. Each fee period opens by freezing a copy of the vault's positions in
///      `AntibodyBenchmark`; the copy earns fees in the same pools but never moves. A deposit adds
///      the same asset to the copy and an exit slices it exactly as it slices the vault, so money
///      moving in or out is never mistaken for skill. At the period's end `crystallize` compares the
///      two at the price record and pays the curator `performanceFeeBps` of the outperformance per
///      share — only above its high-water mark, so a curator is never paid twice for recovering
///      what they lost. The fee is minted as shares, so no token moves.
///
///      ── No admin ─────────────────────────────────────────────────────────────────────────────
///
///      There is no owner, no admin withdrawal, no pause, and no proxy. The curator, the pool
///      universe, the price window, the fee rate and the fee period are fixed at construction.
contract AntibodyVault is ERC4626, ReentrancyGuard, IUnlockCallback {
    using SafeERC20 for IERC20;
    using StateLibrary for IPoolManager;
    using TransientStateLibrary for IPoolManager;
    using CurrencySettler for Currency;

    // ─────────────────────────────────────────────────────────────────────────────
    // Types
    // ─────────────────────────────────────────────────────────────────────────────

    enum Op {
        Remove,
        Add,
        Swap
    }

    /// @notice One step of a rebalance. `pool` indexes the vault's universe. Ticks and liquidity
    ///         apply to Remove and Add; `zeroForOne` and `amountIn` (exact input) to Swap.
    struct Action {
        Op op;
        uint8 pool;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        bool zeroForOne;
        uint128 amountIn;
    }

    /// @notice A position the vault has held. Liquidity is read from the PoolManager, which is the
    ///         only record of it that cannot drift.
    struct Range {
        uint8 pool;
        int24 tickLower;
        int24 tickUpper;
    }

    /// @notice Everything fixed at construction, bar the pools and the share token's name.
    struct Config {
        IPoolManager poolManager;
        AntibodyHook hook;
        AntibodyBenchmark benchmark;
        CuratorRegistry registry; // zero for a vault outside any registry: no capacity limit, no record
        bool assetIsToken0;
        address curator;
        uint32 twapWindow;
        uint16 performanceFeeBps;
        uint32 epochLength;
    }

    enum Callback {
        Deposit,
        Rebalance,
        Exit,
        PayIdle
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Errors
    // ─────────────────────────────────────────────────────────────────────────────

    error NotCurator();
    error NotPoolManager();
    error UnknownPool();
    error BadUniverse();
    error WindowOutOfBounds();
    error TooManyRanges();
    error PriceDeviation();
    error RebalanceLossTooLarge();
    error InsufficientProceeds();
    error SwapLimitReached();
    error FeeTooHigh();
    error EpochOutOfBounds();
    error EpochNotOver();

    // ─────────────────────────────────────────────────────────────────────────────
    // Constants
    // ─────────────────────────────────────────────────────────────────────────────

    uint256 public constant MAX_POOLS = 4;
    uint256 public constant MAX_RANGES = 8;

    /// @notice How far any pool's spot may sit from the price record before the vault refuses to
    ///         trade, value or admit anyone: 100 ticks, about 1%.
    int24 public constant MAX_TWAP_DEVIATION = 100;

    /// @notice How far a single swap the vault makes may push the price from the record: 2%.
    int24 public constant MAX_SWAP_DRIFT = 200;
    /// @dev The hook's fee ceiling (`AntibodyHook.MAX_TOTAL_FEE`), the most an exit's swap can pay.
    uint256 private constant MAX_EXIT_FEE = 50_000;

    /// @notice The most value one rebalance may cost the vault, measured at the price record: 0.5%.
    uint256 public constant MAX_REBALANCE_LOSS_BPS = 50;

    uint32 public constant MIN_WINDOW = 60;
    uint32 public constant MAX_WINDOW = 3_600;

    /// @notice The highest performance fee any vault may charge: 30% of outperformance.
    uint16 public constant MAX_PERFORMANCE_FEE_BPS = 3_000;

    uint32 public constant MIN_EPOCH = 1 hours;
    uint32 public constant MAX_EPOCH = 90 days;

    uint256 private constant Q96 = 0x1000000000000000000000000;

    /// @dev Outperformance per share is kept at this scale so it survives division by a large supply.
    int256 private constant PER_SHARE = 1e36;

    // ─────────────────────────────────────────────────────────────────────────────
    // Configuration — fixed at construction
    // ─────────────────────────────────────────────────────────────────────────────

    IPoolManager public immutable poolManager;
    AntibodyHook public immutable hook;
    AntibodyBenchmark public immutable benchmark;
    CuratorRegistry public immutable registry;
    address public immutable curator;
    uint16 public immutable performanceFeeBps;
    uint32 public immutable epochLength;
    uint32 public immutable twapWindow;
    bool public immutable assetIsToken0;
    Currency public immutable currency0;
    Currency public immutable currency1;

    PoolKey[] private _pools;
    Range[] private _ranges;

    // ── The benchmark: the vault as it would be had the curator done nothing this period ──

    AntibodyBenchmark.Holding[] private _book;
    uint256 public bookIdle0;
    uint256 public bookIdle1;
    uint64 public epochStart;

    /// @notice Outperformance per share, summed over every period so far, scaled by 1e36. Falls when
    ///         the curator underperforms.
    int256 public cumulativeExcessPerShare;

    /// @notice The highest `cumulativeExcessPerShare` a fee has been charged up to.
    int256 public highWaterMark;

    event Rebalanced(address indexed curator, uint256 navBefore, uint256 navAfter, uint256 actions);
    event Crystallized(
        uint64 indexed epochStart, uint256 nav, uint256 benchmarkNav, int256 excess, uint256 feeAssets, uint256 feeShares
    );
    event RedeemedInKind(address indexed owner, address indexed receiver, uint256 shares, uint256 amount0, uint256 amount1);

    // ─────────────────────────────────────────────────────────────────────────────

    constructor(Config memory c, PoolKey[] memory pools, string memory name_, string memory symbol_)
        ERC20(name_, symbol_)
        ERC4626(IERC20(Currency.unwrap(c.assetIsToken0 ? pools[0].currency0 : pools[0].currency1)))
    {
        if (pools.length == 0 || pools.length > MAX_POOLS) revert BadUniverse();
        if (c.twapWindow < MIN_WINDOW || c.twapWindow > MAX_WINDOW) revert WindowOutOfBounds();
        if (c.performanceFeeBps > MAX_PERFORMANCE_FEE_BPS) revert FeeTooHigh();
        if (c.epochLength < MIN_EPOCH || c.epochLength > MAX_EPOCH) revert EpochOutOfBounds();

        // One pair, one hook. The price record that values everything comes from the first pool,
        // and it is only meaningful for the others if they trade the same two tokens.
        for (uint256 i = 0; i < pools.length; i++) {
            if (
                Currency.unwrap(pools[i].currency0) != Currency.unwrap(pools[0].currency0)
                    || Currency.unwrap(pools[i].currency1) != Currency.unwrap(pools[0].currency1)
                    || address(pools[i].hooks) != address(c.hook)
            ) revert BadUniverse();
            _pools.push(pools[i]);
        }

        poolManager = c.poolManager;
        hook = c.hook;
        benchmark = c.benchmark;
        registry = c.registry;
        curator = c.curator;
        twapWindow = c.twapWindow;
        performanceFeeBps = c.performanceFeeBps;
        epochLength = c.epochLength;
        assetIsToken0 = c.assetIsToken0;
        currency0 = pools[0].currency0;
        currency1 = pools[0].currency1;
        epochStart = uint64(block.timestamp);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Valuation
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice Everything the vault holds, in the asset, at the price record.
    function totalAssets() public view override returns (uint256) {
        uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(priceRecordTick());
        (uint256 a0, uint256 a1) = _holdings(sqrtPrice);
        return _inAsset(a0, a1, sqrtPrice);
    }

    /// @notice What a new depositor buys into: the vault valued at the price record or at the price
    ///         source's spot, whichever is higher.
    /// @dev Deposits used to be priced at the record alone, while an exit sells its slice at spot. With
    ///      spot above the record (inside the 1% guard) a deposit-then-redeem took the difference from
    ///      the holders already here: 0.30% of the round trip at the guard's edge, found by the ERC-4626
    ///      property suite. Minting against the higher of the two leaves a round trip nothing to take,
    ///      and costs nobody else anything. `depositInKind` already valued what arrives at the lower.
    function _mintingAssets() private view returns (uint256) {
        (AntibodyBenchmark.Holding[] memory book, uint256 u0, uint256 u1) =
            benchmark.capture(address(this), _rangesAsHoldings());
        (uint256 i0, uint256 i1) = _idle();
        uint160 sqrtRecord = TickMath.getSqrtPriceAtTick(priceRecordTick());
        (uint160 sqrtSpot,,,) = poolManager.getSlot0(_pools[0].toId());
        (uint256 r0, uint256 r1) = benchmark.amounts(book, sqrtRecord);
        (uint256 s0, uint256 s1) = benchmark.amounts(book, sqrtSpot);
        uint256 atRecord = _inAsset(r0 + i0 + u0, r1 + i1 + u1, sqrtRecord);
        uint256 atSpot = _inAsset(s0 + i0 + u0, s1 + i1 + u1, sqrtSpot);
        return atRecord > atSpot ? atRecord : atSpot;
    }

    /// @notice Token amounts the vault owns at `sqrtPriceX96`: idle claims and balances, every
    ///         position's principal, and every position's uncollected fees.
    /// @dev Valued through `AntibodyBenchmark`, the same code that values the benchmark — so the
    ///      vault and the thing it is measured against can never be priced differently.
    function _holdings(uint160 sqrtPriceX96) private view returns (uint256 amount0, uint256 amount1) {
        (AntibodyBenchmark.Holding[] memory book, uint256 u0, uint256 u1) =
            benchmark.capture(address(this), _rangesAsHoldings());
        (amount0, amount1) = benchmark.amounts(book, sqrtPriceX96);
        (uint256 i0, uint256 i1) = _idle();
        amount0 += i0 + u0;
        amount1 += i1 + u1;
    }

    /// @notice What the vault would hold now, in the asset at the price record, had the curator
    ///         done nothing since this period began — with every deposit and exit applied to it.
    function benchmarkAssets() public view returns (uint256) {
        uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(priceRecordTick());
        (uint256 a0, uint256 a1) = benchmark.amounts(_book, sqrtPrice);
        return _inAsset(a0 + bookIdle0, a1 + bookIdle1, sqrtPrice);
    }

    function bookLength() external view returns (uint256) {
        return _book.length;
    }

    /// @notice The time-weighted mean of the first pool's truncated price record over `twapWindow`.
    function priceRecordTick() public view returns (int24 tick) {
        uint32[] memory ago = new uint32[](2);
        ago[0] = twapWindow;
        (, int56[] memory truncated) = hook.observe(ago, _pools[0].toId());

        int56 delta = truncated[1] - truncated[0];
        int56 window = int56(uint56(twapWindow));
        tick = int24(delta / window);
        // Round toward negative infinity, as Uniswap's oracle library does.
        if (delta < 0 && delta % window != 0) tick--;
    }

    function rangeCount() external view returns (uint256) {
        return _ranges.length;
    }

    function rangeAt(uint256 i) external view returns (Range memory) {
        return _ranges[i];
    }

    function poolAt(uint256 i) external view returns (PoolKey memory) {
        return _pools[i];
    }

    function poolCount() external view returns (uint256) {
        return _pools.length;
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Deposits
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice How much more the vault will accept: its registry capacity, earned by its track
    ///         record, less what it already holds.
    function maxDeposit(address) public view override returns (uint256) {
        if (address(registry) == address(0)) return type(uint256).max;
        uint256 cap = registry.capacityOf(address(this));
        uint256 held = totalAssets();
        return held >= cap ? 0 : cap - held;
    }

    function maxMint(address receiver) public view override returns (uint256) {
        uint256 assets = maxDeposit(receiver);
        return assets == type(uint256).max ? type(uint256).max : convertToShares(assets);
    }

    /// @dev Shares for a deposit, priced against `_mintingAssets` (rounded down, in the vault's favour).
    function previewDeposit(uint256 assets) public view override returns (uint256) {
        return FullMath.mulDiv(assets, totalSupply() + 10 ** _decimalsOffset(), _mintingAssets() + 1);
    }

    /// @dev Assets for a mint, priced against `_mintingAssets` (rounded up, in the vault's favour).
    function previewMint(uint256 shares) public view override returns (uint256) {
        return FullMath.mulDivRoundingUp(shares, _mintingAssets() + 1, totalSupply() + 10 ** _decimalsOffset());
    }

    function deposit(uint256 assets, address receiver) public override nonReentrant returns (uint256) {
        return super.deposit(assets, receiver);
    }

    function mint(uint256 shares, address receiver) public override nonReentrant returns (uint256) {
        return super.mint(shares, receiver);
    }

    /// @dev Shares are priced before this runs. Refusing here, after pricing, still refuses the
    ///      whole deposit — and pricing against a manipulated spot is exactly what is refused.
    function _deposit(address caller, address receiver, uint256 assets, uint256 shares) internal override {
        _requireCalmPrice();
        super._deposit(caller, receiver, assets, shares);
        // Straight into the PoolManager as a claim, where the curator's rebalances can use it
        // without a token transfer.
        poolManager.unlock(abi.encode(Callback.Deposit, abi.encode(assets)));

        // Had the curator done nothing, this deposit would be sitting idle in the benchmark too.
        if (assetIsToken0) bookIdle0 += assets;
        else bookIdle1 += assets;
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Rebalancing
    // ─────────────────────────────────────────────────────────────────────────────

    function rebalance(Action[] calldata actions) external nonReentrant {
        if (msg.sender != curator) revert NotCurator();
        _requireCalmPrice();

        uint256 navBefore = totalAssets();
        poolManager.unlock(abi.encode(Callback.Rebalance, abi.encode(actions)));
        uint256 navAfter = totalAssets();

        if (navAfter * 10_000 < navBefore * (10_000 - MAX_REBALANCE_LOSS_BPS)) revert RebalanceLossTooLarge();
        emit Rebalanced(msg.sender, navBefore, navAfter, actions.length);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Performance
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice Close the fee period: compare the vault with its benchmark, pay the curator their
    ///         share of any outperformance above the high-water mark, and open the next period from
    ///         where the vault now stands. Anyone may call it once the period is over.
    function crystallize() external nonReentrant returns (uint256 feeShares) {
        if (block.timestamp < uint256(epochStart) + epochLength) revert EpochNotOver();
        _requireCalmPrice();

        uint256 supply = totalSupply();
        if (supply > 0) {
            uint256 nav = totalAssets();
            uint256 benchmarkNav = benchmarkAssets();
            int256 excess = int256(nav) - int256(benchmarkNav);
            cumulativeExcessPerShare += (excess * PER_SHARE) / int256(supply);

            uint256 feeAssets;
            if (cumulativeExcessPerShare > highWaterMark) {
                uint256 aboveMark = (uint256(cumulativeExcessPerShare - highWaterMark) * supply) / uint256(PER_SHARE);
                feeAssets = (aboveMark * performanceFeeBps) / 10_000;
                highWaterMark = cumulativeExcessPerShare;
                // Shares worth exactly `feeAssets` once minted: the holders give up the fee and no more.
                if (feeAssets > 0 && feeAssets < nav) {
                    feeShares = FullMath.mulDiv(feeAssets, supply, nav - feeAssets);
                    _mint(curator, feeShares);
                }
            }
            emit Crystallized(epochStart, nav, benchmarkNav, excess, feeAssets, feeShares);

            // The track record, written by the vault from its own measurement, never by the curator.
            if (address(registry) != address(0) && benchmarkNav > 0) {
                registry.report((excess * 10_000) / int256(benchmarkNav));
            }
        }
        _startEpoch();
    }

    /// @dev How much of a removal actually leaves. A range the benchmark still holds keeps one unit
    ///      of liquidity until the period ends: if the vault emptied it, v4 could clear its ticks,
    ///      and a re-initialised tick restarts its fee counter — so the benchmark's fees for that
    ///      range would jump by an arbitrary amount. Replaying a day of mainnet flow through a
    ///      curator that re-centres produced exactly that: a benchmark of 3.8e56. One unit of
    ///      liquidity is worth nothing and keeps the counter continuous; `_startEpoch` sweeps it.
    function _removable(PoolKey memory key, Action memory a) private view returns (uint256) {
        (uint128 held,,) = poolManager.getPositionInfo(key.toId(), address(this), a.tickLower, a.tickUpper, bytes32(0));
        if (a.liquidity < held) return a.liquidity;
        PoolId id = key.toId();
        for (uint256 i = 0; i < _book.length; i++) {
            AntibodyBenchmark.Holding memory h = _book[i];
            if (PoolId.unwrap(h.poolId) == PoolId.unwrap(id) && h.tickLower == a.tickLower && h.tickUpper == a.tickUpper) {
                return held - 1;
            }
        }
        return a.liquidity;
    }

    /// @dev Release the single units `_removable` kept, once the benchmark that needed them is gone.
    function _sweepDust() private {
        Action[] memory dust = new Action[](_ranges.length);
        uint256 n;
        for (uint256 i = 0; i < _ranges.length; i++) {
            Range memory r = _ranges[i];
            (uint128 held,,) =
                poolManager.getPositionInfo(_pools[r.pool].toId(), address(this), r.tickLower, r.tickUpper, bytes32(0));
            if (held == 1) dust[n++] = Action(Op.Remove, r.pool, r.tickLower, r.tickUpper, 1, false, 0);
        }
        if (n == 0) return;
        assembly ("memory-safe") {
            mstore(dust, n)
        }
        poolManager.unlock(abi.encode(Callback.Rebalance, abi.encode(dust)));
    }

    /// @dev Freeze the vault as it stands. The book holds the same liquidity in the same ranges and
    ///      starts earning from now; whatever the real positions earned and have not collected is
    ///      carried as idle, so the book opens worth exactly what the vault is.
    function _startEpoch() private {
        delete _book;
        _sweepDust();
        (AntibodyBenchmark.Holding[] memory book, uint256 u0, uint256 u1) =
            benchmark.capture(address(this), _rangesAsHoldings());
        for (uint256 i = 0; i < book.length; i++) {
            if (book[i].liquidity > 0) _book.push(book[i]);
        }
        (uint256 i0, uint256 i1) = _idle();
        bookIdle0 = i0 + u0;
        bookIdle1 = i1 + u1;
        epochStart = uint64(block.timestamp);
    }

    /// @dev Scale the benchmark by `num / den`, as an exit scales the vault.
    function _scaleBook(uint256 num, uint256 den) private {
        for (uint256 i = 0; i < _book.length; i++) {
            _book[i].liquidity = uint128(FullMath.mulDiv(_book[i].liquidity, num, den));
        }
        bookIdle0 = FullMath.mulDiv(bookIdle0, num, den);
        bookIdle1 = FullMath.mulDiv(bookIdle1, num, den);
    }

    function _rangesAsHoldings() private view returns (AntibodyBenchmark.Holding[] memory list) {
        list = new AntibodyBenchmark.Holding[](_ranges.length);
        for (uint256 i = 0; i < _ranges.length; i++) {
            Range memory r = _ranges[i];
            list[i].poolId = _pools[r.pool].toId();
            list[i].tickLower = r.tickLower;
            list[i].tickUpper = r.tickUpper;
        }
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Exits
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice Redeem `shares` for the asset, paying what the exit actually realises.
    function redeem(uint256 shares, address receiver, address owner) public override returns (uint256) {
        return redeem(shares, receiver, owner, 0);
    }

    /// @notice As `redeem`, reverting if the exit would realise less than `minAssets`.
    function redeem(uint256 shares, address receiver, address owner, uint256 minAssets)
        public
        nonReentrant
        returns (uint256 paid)
    {
        uint256 supply = _burnFor(shares, owner);
        paid = abi.decode(
            poolManager.unlock(abi.encode(Callback.Exit, abi.encode(ExitOrder(shares, supply, receiver, 0, minAssets, true, false)))),
            (uint256)
        );
        emit Withdraw(_msgSender(), receiver, owner, paid, shares);
    }

    /// @notice Withdraw exactly `assets` from the vault's idle asset — no positions unwound, no swap.
    /// @dev An exact-amount exit that had to unwind positions and swap would realise a little less
    ///      than the price record values it at, and so would revert almost every time. So `withdraw`
    ///      draws only on idle capital, and `maxWithdraw` reports exactly that much — which is what
    ///      ERC-4626 requires of it. Shares are burned at the price record, rounded in the vault's
    ///      favour, so the holders who stay are not diluted. `redeem` is the exit for everything else.
    function withdraw(uint256 assets, address receiver, address owner)
        public
        override
        nonReentrant
        returns (uint256 shares)
    {
        uint256 max = maxWithdraw(owner);
        if (assets > max) revert ERC4626ExceededMaxWithdraw(owner, assets, max);
        shares = previewWithdraw(assets);
        _burnFor(shares, owner);
        poolManager.unlock(abi.encode(Callback.PayIdle, abi.encode(receiver, assets)));
        emit Withdraw(_msgSender(), receiver, owner, assets, shares);
    }

    /// @notice The most `owner` can `withdraw` right now: their shares' worth, up to the idle asset.
    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 owned = super.maxWithdraw(owner);
        uint256 idle = idleAsset();
        return owned < idle ? owned : idle;
    }

    /// @notice The asset the vault holds outside any position.
    function idleAsset() public view returns (uint256) {
        (uint256 idle0, uint256 idle1) = _idle();
        return assetIsToken0 ? idle0 : idle1;
    }

    /// @notice A floor on what `redeem` pays, as ERC-4626 requires of a preview: the leaver's slice at
    ///         current amounts, with the part the exit must sell valued at the worst fill its swap may
    ///         accept (the record ± `MAX_SWAP_DRIFT`) less the hook's 5% ceiling. It under-promises
    ///         by design; the app shows exact numbers by simulating the call.
    function previewRedeem(uint256 shares) public view override returns (uint256) {
        (uint160 sqrtSpot,,,) = poolManager.getSlot0(_pools[0].toId());
        (uint256 a0, uint256 a1) = _holdings(sqrtSpot);
        int24 t = priceRecordTick();
        uint160 worst = TickMath.getSqrtPriceAtTick(assetIsToken0 ? t + MAX_SWAP_DRIFT : t - MAX_SWAP_DRIFT);
        uint256 sold = assetIsToken0 ? _inAsset(0, a1, worst) : _inAsset(a0, 0, worst);
        uint256 value = (assetIsToken0 ? a0 : a1) + FullMath.mulDiv(sold, 1e6 - MAX_EXIT_FEE, 1e6);
        // The exit rounds each position's slice and the idle slice down separately: a wei per step,
        // at most MAX_RANGES + 2 of them.
        uint256 out = FullMath.mulDiv(value, shares, totalSupply() + 10 ** _decimalsOffset());
        return out > MAX_RANGES + 2 ? out - (MAX_RANGES + 2) : 0;
    }

    /// @notice Leave with an exact slice of both tokens and no swap at all.
    function redeemInKind(uint256 shares, address receiver, address owner)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        return _redeemInKind(shares, receiver, owner, false);
    }

    /// @notice As `redeemInKind`, paid as ERC-6909 claims that stay inside the PoolManager — the
    ///         first half of moving to another vault without a token transfer.
    function redeemInKindAsClaims(uint256 shares, address receiver, address owner)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        return _redeemInKind(shares, receiver, owner, true);
    }

    function _redeemInKind(uint256 shares, address receiver, address owner, bool asClaims)
        private
        returns (uint256 amount0, uint256 amount1)
    {
        uint256 supply = _burnFor(shares, owner);
        (amount0, amount1) = abi.decode(
            poolManager.unlock(abi.encode(Callback.Exit, abi.encode(ExitOrder(shares, supply, receiver, 0, 0, false, asClaims)))),
            (uint256, uint256)
        );
        emit RedeemedInKind(owner, receiver, shares, amount0, amount1);
    }

    /// @notice Join with both tokens, as ERC-6909 claims the caller holds in the PoolManager — the
    ///         second half of moving between vaults.
    /// @dev Valued at the lower of spot and the price record, so an arrival can never be credited
    ///      more than the vault itself would value what it brought: the holders already here cannot
    ///      be diluted by whatever gap there is between the two. Priced before the claims arrive.
    function depositInKind(uint256 amount0, uint256 amount1, address receiver)
        external
        nonReentrant
        returns (uint256 shares)
    {
        _requireCalmPrice();
        uint256 value = _conservativeValue(amount0, amount1);
        uint256 max = maxDeposit(receiver);
        if (value > max) revert ERC4626ExceededMaxDeposit(receiver, value, max);
        shares = previewDeposit(value);

        poolManager.transferFrom(msg.sender, address(this), currency0.toId(), amount0);
        poolManager.transferFrom(msg.sender, address(this), currency1.toId(), amount1);
        _mint(receiver, shares);

        // Had the curator done nothing, these would be sitting idle in the benchmark too.
        bookIdle0 += amount0;
        bookIdle1 += amount1;
        emit Deposit(msg.sender, receiver, value, shares);
    }

    function _conservativeValue(uint256 amount0, uint256 amount1) private view returns (uint256) {
        uint160 sqrtRecord = TickMath.getSqrtPriceAtTick(priceRecordTick());
        (uint160 sqrtSpot,,,) = poolManager.getSlot0(_pools[0].toId());
        uint256 atRecord = _inAsset(amount0, amount1, sqrtRecord);
        uint256 atSpot = _inAsset(amount0, amount1, sqrtSpot);
        return atRecord < atSpot ? atRecord : atSpot;
    }

    /// @dev Checks, allowance, and the burn — before any external interaction.
    function _burnFor(uint256 shares, address owner) private returns (uint256 supply) {
        if (shares == 0 || shares > balanceOf(owner)) revert ERC4626ExceededMaxRedeem(owner, shares, balanceOf(owner));
        _requireCalmPrice();
        if (_msgSender() != owner) _spendAllowance(owner, _msgSender(), shares);
        // Slices are measured against the virtual shares too, exactly as every conversion is, so they
        // keep their sliver and an exit cannot capture a donation or undo the inflation defence. The
        // last holder out takes everything: nothing is left behind once everyone has gone.
        supply = totalSupply();
        if (shares < supply) supply += 10 ** _decimalsOffset();
        // The benchmark loses exactly the slice the vault is about to lose.
        _scaleBook(supply - shares, supply);
        _burn(owner, shares);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Unlock
    // ─────────────────────────────────────────────────────────────────────────────

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (Callback kind, bytes memory payload) = abi.decode(data, (Callback, bytes));

        if (kind == Callback.Deposit) {
            Currency a = _assetCurrency();
            a.settle(poolManager, address(this), abi.decode(payload, (uint256)), false);
            _keepTheRest();
            return "";
        }
        if (kind == Callback.PayIdle) {
            (address receiver, uint256 amount) = abi.decode(payload, (address, uint256));
            _sweepDonations();
            _pay(_assetCurrency(), receiver, amount, false);
            _keepTheRest();
            return "";
        }
        if (kind == Callback.Rebalance) {
            _runActions(abi.decode(payload, (Action[])));
            _keepTheRest();
            return "";
        }
        return _exit(payload);
    }

    function _runActions(Action[] memory actions) private {
        int24 recordTick = priceRecordTick();
        for (uint256 i = 0; i < actions.length; i++) {
            Action memory a = actions[i];
            if (a.pool >= _pools.length) revert UnknownPool();
            PoolKey memory key = _pools[a.pool];

            if (a.op == Op.Swap) {
                _swapExactIn(key, a.zeroForOne, a.amountIn, recordTick);
            } else {
                int256 delta = a.op == Op.Add ? int256(uint256(a.liquidity)) : -int256(_removable(key, a));
                poolManager.modifyLiquidity(key, ModifyLiquidityParams(a.tickLower, a.tickUpper, delta, bytes32(0)), "");
                if (a.op == Op.Add) _track(a.pool, a.tickLower, a.tickUpper);
                else _untrackIfEmpty(key, a.pool, a.tickLower, a.tickUpper);
            }
        }
    }

    /// @notice What an exit is asked to do, carried through `unlock`.
    struct ExitOrder {
        uint256 shares;
        uint256 supply;
        address receiver;
        uint256 exact; // pay exactly this much of the asset, keeping any surplus; 0 pays everything
        uint256 minAssets;
        bool swapToAsset; // false pays both tokens, untouched
        bool asClaims; // pay as ERC-6909 claims inside the PoolManager rather than as ERC-20
    }

    function _exit(bytes memory payload) private returns (bytes memory) {
        ExitOrder memory o = abi.decode(payload, (ExitOrder));
        (uint256 out0, uint256 out1) = _slice(o.shares, o.supply);

        if (!o.swapToAsset) {
            _pay(currency0, o.receiver, out0, o.asClaims);
            _pay(currency1, o.receiver, out1, o.asClaims);
            _keepTheRest();
            return abi.encode(out0, out1);
        }

        int24 recordTick = priceRecordTick();
        uint256 paid = assetIsToken0
            ? out0 + _swapExactIn(_pools[0], false, out1, recordTick)
            : out1 + _swapExactIn(_pools[0], true, out0, recordTick);

        if (paid < o.minAssets) revert InsufficientProceeds();
        _pay(_assetCurrency(), o.receiver, o.exact == 0 ? paid : o.exact, false);
        _keepTheRest();
        return abi.encode(paid);
    }

    /// @dev An exact pro-rata slice of everything: `shares / supply` of idle capital, of every
    ///      position's liquidity, and of its uncollected fees. Every amount lands as an open credit
    ///      in the PoolManager, from where the caller pays it.
    function _slice(uint256 shares, uint256 supply) private returns (uint256 out0, uint256 out1) {
        // The leaver's slice of idle capital, measured before anything below changes it.
        (uint256 idle0, uint256 idle1) = _idle();
        out0 = FullMath.mulDiv(idle0, shares, supply);
        out1 = FullMath.mulDiv(idle1, shares, supply);
        _sweepDonations();

        for (uint256 i = 0; i < _ranges.length; i++) {
            (uint256 r0, uint256 r1) = _sliceRange(_ranges[i], shares, supply);
            out0 += r0;
            out1 += r1;
        }
    }

    /// @dev Withdraw `shares / supply` of one position. Touching a position collects every fee it
    ///      has earned, so the leaver takes the principal of their slice plus their slice of those
    ///      fees, and the rest of the fees stay behind for the holders who remain.
    function _sliceRange(Range memory r, uint256 shares, uint256 supply) private returns (uint256 out0, uint256 out1) {
        PoolKey memory key = _pools[r.pool];
        (uint128 liquidity,,) =
            poolManager.getPositionInfo(key.toId(), address(this), r.tickLower, r.tickUpper, bytes32(0));
        uint256 slice = FullMath.mulDiv(liquidity, shares, supply);
        if (slice == 0) return (0, 0);

        (BalanceDelta callerDelta, BalanceDelta fees) = poolManager.modifyLiquidity(
            key, ModifyLiquidityParams(r.tickLower, r.tickUpper, -int256(slice), bytes32(0)), ""
        );
        out0 = uint256(int256(callerDelta.amount0() - fees.amount0()))
            + FullMath.mulDiv(uint256(int256(fees.amount0())), shares, supply);
        out1 = uint256(int256(callerDelta.amount1() - fees.amount1()))
            + FullMath.mulDiv(uint256(int256(fees.amount1())), shares, supply);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Settlement
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev Pay out of the PoolManager directly to `to`, from the vault's open deltas — as ERC-20,
    ///      or as ERC-6909 claims that never leave the PoolManager.
    function _pay(Currency c, address to, uint256 amount, bool asClaims) private {
        c.take(poolManager, to, amount, asClaims);
    }

    /// @dev Close every open delta against the vault's claims: debts are paid by burning claims
    ///      (and only then from any ERC-20 balance), credits are kept as claims. This is the only
    ///      place money crosses between the vault and the PoolManager during a rebalance, and it
    ///      settles the net of everything that happened.
    function _keepTheRest() private {
        _settle(currency0);
        _settle(currency1);
    }

    function _settle(Currency c) private {
        int256 delta = poolManager.currencyDelta(address(this), c);
        if (delta > 0) {
            c.take(poolManager, address(this), uint256(delta), true);
        } else if (delta < 0) {
            uint256 owed = uint256(-delta);
            uint256 claims = poolManager.balanceOf(address(this), c.toId());
            uint256 fromClaims = owed < claims ? owed : claims;
            c.settle(poolManager, address(this), fromClaims, true);
            c.settle(poolManager, address(this), owed - fromClaims, false);
        }
    }

    /// @dev Move any ERC-20 sitting in the vault (a donation) into the PoolManager as credit, so an
    ///      exit's slice of it can be paid like everything else.
    function _sweepDonations() private {
        uint256 b0 = IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        uint256 b1 = IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
        currency0.settle(poolManager, address(this), b0, false);
        currency1.settle(poolManager, address(this), b1, false);
    }

    function _swapExactIn(PoolKey memory key, bool zeroForOne, uint256 amountIn, int24 recordTick)
        private
        returns (uint256 amountOut)
    {
        if (amountIn == 0) return 0;

        // The swap may move the price at most MAX_SWAP_DRIFT from the record. If it cannot fill
        // within that, it does not run at a worse price — it reverts.
        int24 limitTick = zeroForOne ? recordTick - MAX_SWAP_DRIFT : recordTick + MAX_SWAP_DRIFT;
        if (limitTick <= TickMath.MIN_TICK) limitTick = TickMath.MIN_TICK + 1;
        if (limitTick >= TickMath.MAX_TICK) limitTick = TickMath.MAX_TICK - 1;

        BalanceDelta d = poolManager.swap(
            key, SwapParams(zeroForOne, -int256(amountIn), TickMath.getSqrtPriceAtTick(limitTick)), ""
        );
        int128 spent = zeroForOne ? d.amount0() : d.amount1();
        if (uint256(uint128(-spent)) != amountIn) revert SwapLimitReached();
        amountOut = uint256(uint128(zeroForOne ? d.amount1() : d.amount0()));
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Internals
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev Refuse to price or trade while any pool's spot has been pushed away from the record.
    function _requireCalmPrice() private view {
        int24 recordTick = priceRecordTick();
        for (uint256 i = 0; i < _pools.length; i++) {
            (, int24 spot,,) = poolManager.getSlot0(_pools[i].toId());
            int24 gap = spot > recordTick ? spot - recordTick : recordTick - spot;
            if (gap > MAX_TWAP_DEVIATION) revert PriceDeviation();
        }
    }

    function _idle() private view returns (uint256 amount0, uint256 amount1) {
        amount0 = poolManager.balanceOf(address(this), currency0.toId())
            + IERC20(Currency.unwrap(currency0)).balanceOf(address(this));
        amount1 = poolManager.balanceOf(address(this), currency1.toId())
            + IERC20(Currency.unwrap(currency1)).balanceOf(address(this));
    }

    function _track(uint8 pool, int24 tickLower, int24 tickUpper) private {
        for (uint256 i = 0; i < _ranges.length; i++) {
            Range memory r = _ranges[i];
            if (r.pool == pool && r.tickLower == tickLower && r.tickUpper == tickUpper) return;
        }
        if (_ranges.length == MAX_RANGES) revert TooManyRanges();
        _ranges.push(Range(pool, tickLower, tickUpper));
    }

    /// @dev A range withdrawn to zero is forgotten. Removing liquidity in v4 collects every fee the
    ///      position earned, so an empty range holds nothing at all — and keeping it would let an
    ///      active curator's eighth re-centre fail with `TooManyRanges`. Found by replaying a day of
    ///      mainnet flow through a curator that re-centres as the price moves.
    function _untrackIfEmpty(PoolKey memory key, uint8 pool, int24 tickLower, int24 tickUpper) private {
        (uint128 left,,) = poolManager.getPositionInfo(key.toId(), address(this), tickLower, tickUpper, bytes32(0));
        if (left != 0) return;
        for (uint256 i = 0; i < _ranges.length; i++) {
            Range memory r = _ranges[i];
            if (r.pool == pool && r.tickLower == tickLower && r.tickUpper == tickUpper) {
                _ranges[i] = _ranges[_ranges.length - 1];
                _ranges.pop();
                return;
            }
        }
    }

    function _assetCurrency() private view returns (Currency) {
        return assetIsToken0 ? currency0 : currency1;
    }

    function _inAsset(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96) private view returns (uint256) {
        uint256 inToken1 = PositionValue.inToken1(amount0, amount1, sqrtPriceX96);
        if (!assetIsToken0) return inToken1;
        return FullMath.mulDiv(FullMath.mulDiv(inToken1, Q96, sqrtPriceX96), Q96, sqrtPriceX96);
    }

    /// @dev Virtual shares: OpenZeppelin's defence against the first-depositor inflation attack.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 6;
    }
}
