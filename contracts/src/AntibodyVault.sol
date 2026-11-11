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
///      ── No admin ─────────────────────────────────────────────────────────────────────────────
///
///      There is no owner, no admin withdrawal, no pause, and no proxy. The curator, the pool
///      universe and the price window are fixed at construction.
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

    /// @notice The most value one rebalance may cost the vault, measured at the price record: 0.5%.
    uint256 public constant MAX_REBALANCE_LOSS_BPS = 50;

    uint32 public constant MIN_WINDOW = 60;
    uint32 public constant MAX_WINDOW = 3_600;

    uint256 private constant Q96 = 0x1000000000000000000000000;

    // ─────────────────────────────────────────────────────────────────────────────
    // Configuration — fixed at construction
    // ─────────────────────────────────────────────────────────────────────────────

    IPoolManager public immutable poolManager;
    AntibodyHook public immutable hook;
    address public immutable curator;
    uint32 public immutable twapWindow;
    bool public immutable assetIsToken0;
    Currency public immutable currency0;
    Currency public immutable currency1;

    PoolKey[] private _pools;
    Range[] private _ranges;

    event Rebalanced(address indexed curator, uint256 navBefore, uint256 navAfter, uint256 actions);
    event RedeemedInKind(address indexed owner, address indexed receiver, uint256 shares, uint256 amount0, uint256 amount1);

    // ─────────────────────────────────────────────────────────────────────────────

    constructor(
        IPoolManager poolManager_,
        AntibodyHook hook_,
        PoolKey[] memory pools,
        bool assetIsToken0_,
        address curator_,
        uint32 twapWindow_,
        string memory name_,
        string memory symbol_
    )
        ERC20(name_, symbol_)
        ERC4626(IERC20(Currency.unwrap(assetIsToken0_ ? pools[0].currency0 : pools[0].currency1)))
    {
        if (pools.length == 0 || pools.length > MAX_POOLS) revert BadUniverse();
        if (twapWindow_ < MIN_WINDOW || twapWindow_ > MAX_WINDOW) revert WindowOutOfBounds();

        // One pair, one hook. The price record that values everything comes from the first pool,
        // and it is only meaningful for the others if they trade the same two tokens.
        for (uint256 i = 0; i < pools.length; i++) {
            if (
                Currency.unwrap(pools[i].currency0) != Currency.unwrap(pools[0].currency0)
                    || Currency.unwrap(pools[i].currency1) != Currency.unwrap(pools[0].currency1)
                    || address(pools[i].hooks) != address(hook_)
            ) revert BadUniverse();
            _pools.push(pools[i]);
        }

        poolManager = poolManager_;
        hook = hook_;
        curator = curator_;
        twapWindow = twapWindow_;
        assetIsToken0 = assetIsToken0_;
        currency0 = pools[0].currency0;
        currency1 = pools[0].currency1;
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Valuation
    // ─────────────────────────────────────────────────────────────────────────────

    /// @notice Everything the vault holds, in the asset, at the price record.
    function totalAssets() public view override returns (uint256) {
        uint160 sqrtPrice = TickMath.getSqrtPriceAtTick(priceRecordTick());
        (uint256 a0, uint256 a1) = holdings(sqrtPrice);
        return _inAsset(a0, a1, sqrtPrice);
    }

    /// @notice Token amounts the vault owns at `sqrtPriceX96`: idle claims and balances, every
    ///         position's principal, and every position's uncollected fees.
    function holdings(uint160 sqrtPriceX96) public view returns (uint256 amount0, uint256 amount1) {
        (amount0, amount1) = _idle();
        for (uint256 i = 0; i < _ranges.length; i++) {
            Range memory r = _ranges[i];
            PoolId id = _pools[r.pool].toId();
            (uint128 liquidity, uint256 g0, uint256 g1) =
                poolManager.getPositionInfo(id, address(this), r.tickLower, r.tickUpper, bytes32(0));
            if (liquidity == 0) continue;
            (uint256 p0, uint256 p1) = PositionValue.principal(sqrtPriceX96, r.tickLower, r.tickUpper, liquidity);
            (uint256 f0, uint256 f1) =
                PositionValue.feesEarned(poolManager, id, r.tickLower, r.tickUpper, liquidity, g0, g1);
            amount0 += p0 + f0;
            amount1 += p1 + f1;
        }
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
            poolManager.unlock(abi.encode(Callback.Exit, abi.encode(ExitOrder(shares, supply, receiver, 0, minAssets, true)))),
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

    /// @notice Leave with an exact slice of both tokens and no swap at all.
    function redeemInKind(uint256 shares, address receiver, address owner)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        uint256 supply = _burnFor(shares, owner);
        (amount0, amount1) = abi.decode(
            poolManager.unlock(abi.encode(Callback.Exit, abi.encode(ExitOrder(shares, supply, receiver, 0, 0, false)))),
            (uint256, uint256)
        );
        emit RedeemedInKind(owner, receiver, shares, amount0, amount1);
    }

    /// @dev Checks, allowance, and the burn — before any external interaction.
    function _burnFor(uint256 shares, address owner) private returns (uint256 supply) {
        if (shares == 0 || shares > balanceOf(owner)) revert ERC4626ExceededMaxRedeem(owner, shares, balanceOf(owner));
        _requireCalmPrice();
        if (_msgSender() != owner) _spendAllowance(owner, _msgSender(), shares);
        supply = totalSupply();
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
            _pay(_assetCurrency(), receiver, amount);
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
                int256 delta = a.op == Op.Add ? int256(uint256(a.liquidity)) : -int256(uint256(a.liquidity));
                poolManager.modifyLiquidity(key, ModifyLiquidityParams(a.tickLower, a.tickUpper, delta, bytes32(0)), "");
                if (a.op == Op.Add) _track(a.pool, a.tickLower, a.tickUpper);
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
    }

    function _exit(bytes memory payload) private returns (bytes memory) {
        ExitOrder memory o = abi.decode(payload, (ExitOrder));
        (uint256 out0, uint256 out1) = _slice(o.shares, o.supply);

        if (!o.swapToAsset) {
            _pay(currency0, o.receiver, out0);
            _pay(currency1, o.receiver, out1);
            _keepTheRest();
            return abi.encode(out0, out1);
        }

        int24 recordTick = priceRecordTick();
        uint256 paid = assetIsToken0
            ? out0 + _swapExactIn(_pools[0], false, out1, recordTick)
            : out1 + _swapExactIn(_pools[0], true, out0, recordTick);

        if (paid < o.minAssets) revert InsufficientProceeds();
        _pay(_assetCurrency(), o.receiver, o.exact == 0 ? paid : o.exact);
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

    /// @dev Pay out of the PoolManager directly to `to`, from the vault's open deltas.
    function _pay(Currency c, address to, uint256 amount) private {
        c.take(poolManager, to, amount, false);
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
