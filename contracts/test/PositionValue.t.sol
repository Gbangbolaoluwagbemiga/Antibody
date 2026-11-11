// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

import {BaseTest} from "./utils/BaseTest.sol";
import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";
import {PositionValue} from "../src/libraries/PositionValue.sol";

/// @notice What a position is worth — proven against what closing it actually pays.
///
/// @dev Everything downstream stands on this library: the vault's share price, the passive
///      benchmark a curator is measured against, and the performance fee. If it is off by a little,
///      a curator is paid for an error. So these tests do not compare it with a second formula;
///      they open real positions through the real PositionManager, trade against them, close them,
///      and require the library to have predicted every token received — exactly, to the wei.
///
///      The library uses the same rounding the pool uses when liquidity leaves (amounts rounded
///      down) and the same fee formula v4's `Position.update` applies, which is why exact equality is
///      the right bar rather than a tolerance.
contract PositionValueTest is BaseTest {
    using EasyPosm for *;
    using StateLibrary for IPoolManager;

    PoolKey internal key;
    PoolId internal poolId;
    address internal trader = makeAddr("trader");

    uint160 internal constant SQRT_PRICE_1_1 = 79228162514264337593543950336;
    int24 internal constant SPACING = 60;

    function setUp() public {
        deployArtifactsAndLabel();
        (Currency c0, Currency c1) = deployCurrencyPair();

        address hookAddress = address(AntibodyFlags.FLAGS ^ (0x3333 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(poolManager, address(this)), hookAddress);

        key = PoolKey(c0, c1, LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, IHooks(hookAddress));
        poolId = key.toId();
        poolManager.initialize(key, SQRT_PRICE_1_1);

        // Background depth, owned by someone else, so trades have somewhere to go.
        positionManager.mint(
            key, TickMath.minUsableTick(SPACING), TickMath.maxUsableTick(SPACING), 100_000e18,
            type(uint128).max, type(uint128).max, makeAddr("background"), vm.getBlockTimestamp(), ""
        );

        MockERC20(Currency.unwrap(c0)).mint(trader, 10_000_000e18);
        MockERC20(Currency.unwrap(c1)).mint(trader, 10_000_000e18);
        vm.startPrank(trader);
        MockERC20(Currency.unwrap(c0)).approve(address(swapRouter), type(uint256).max);
        MockERC20(Currency.unwrap(c1)).approve(address(swapRouter), type(uint256).max);
        vm.stopPrank();

        vm.roll(1_000);
        vm.warp(1_000_000);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Principal: the tokens the liquidity itself is made of
    // ─────────────────────────────────────────────────────────────────────────────

    function test_principal_matchesClosingAFullRangePosition() public {
        _assertCloseMatchesPrincipal(TickMath.minUsableTick(SPACING), TickMath.maxUsableTick(SPACING), 1_000e18);
    }

    function test_principal_matchesClosingAConcentratedPositionInRange() public {
        _assertCloseMatchesPrincipal(-600, 600, 1_000e18);
    }

    /// @dev Price below the range: the position is entirely token0.
    function test_principal_belowRange_isAllToken0() public {
        (uint256 a0, uint256 a1) = _assertCloseMatchesPrincipal(600, 1_200, 1_000e18);
        assertGt(a0, 0);
        assertEq(a1, 0, "below its range a position holds no token1");
    }

    /// @dev Price above the range: the position is entirely token1.
    function test_principal_aboveRange_isAllToken1() public {
        (uint256 a0, uint256 a1) = _assertCloseMatchesPrincipal(-1_200, -600, 1_000e18);
        assertEq(a0, 0, "above its range a position holds no token0");
        assertGt(a1, 0);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Fees: what the position earned while it sat there
    // ─────────────────────────────────────────────────────────────────────────────

    /// @dev Snapshot fee growth at open — the vault will do exactly this — trade, then collect.
    function test_fees_matchWhatCollectingPays() public {
        (uint256 tokenId, uint256 fg0, uint256 fg1) = _open(-1_200, 1_200, 5_000e18);
        _tradeBothWays(6, 300e18);

        (uint256 f0, uint256 f1) =
            PositionValue.feesEarned(poolManager, poolId, -1_200, 1_200, 5_000e18, fg0, fg1);
        assertGt(f0 + f1, 0, "the trades must have earned something for this to test anything");

        BalanceDelta paid = positionManager.collect(tokenId, 0, 0, address(this), vm.getBlockTimestamp(), "");
        assertEq(uint256(int256(paid.amount0())), f0, "token0 fees, to the wei");
        assertEq(uint256(int256(paid.amount1())), f1, "token1 fees, to the wei");
    }

    /// @dev The whole valuation at once: principal at the current price plus fees earned equals what
    ///      closing the position pays out, after real trading has moved both.
    function test_wholeValue_matchesClosingAfterTrading() public {
        (uint256 tokenId, uint256 fg0, uint256 fg1) = _open(-1_800, 600, 5_000e18);
        _tradeBothWays(9, 400e18);

        (uint256 v0, uint256 v1) = _predict(-1_800, 600, 5_000e18, fg0, fg1);
        BalanceDelta paid = positionManager.decreaseLiquidity(tokenId, 5_000e18, 0, 0, address(this), vm.getBlockTimestamp(), "");

        assertEq(uint256(int256(paid.amount0())), v0, "token0, to the wei");
        assertEq(uint256(int256(paid.amount1())), v1, "token1, to the wei");
    }

    /// @dev The same claim under random trading. A valuation that is right for the sequences I chose
    ///      and wrong for one I did not is exactly the failure this repository has met before.
    function testFuzz_wholeValue_matchesClosing(uint256 seed, uint8 trades) public {
        int24 lower = -60 * int24(int256(bound(seed, 1, 40)));
        int24 upper = 60 * int24(int256(bound(seed >> 8, 1, 40)));
        (uint256 tokenId, uint256 fg0, uint256 fg1) = _open(lower, upper, 2_000e18);

        uint256 n = bound(trades, 1, 12);
        for (uint256 i = 0; i < n; i++) {
            _nextBlock();
            uint256 size = bound(uint256(keccak256(abi.encode(seed, i))), 1e15, 2_000e18);
            _swap(uint256(keccak256(abi.encode(i, seed))) % 2 == 0, size);
        }

        (uint256 v0, uint256 v1) = _predict(lower, upper, 2_000e18, fg0, fg1);
        BalanceDelta paid = positionManager.decreaseLiquidity(tokenId, 2_000e18, 0, 0, address(this), vm.getBlockTimestamp(), "");

        assertEq(uint256(int256(paid.amount0())), v0, "token0, to the wei");
        assertEq(uint256(int256(paid.amount1())), v1, "token1, to the wei");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // One number: value in token1
    // ─────────────────────────────────────────────────────────────────────────────

    function test_inToken1_atParity_isTheSum() public pure {
        assertEq(PositionValue.inToken1(3e18, 5e18, SQRT_PRICE_1_1), 8e18);
    }

    /// @dev At a price of 4 (√P = 2), one token0 is worth four token1.
    function test_inToken1_appliesThePrice() public pure {
        assertEq(PositionValue.inToken1(1e18, 0, uint160(2 << 96)), 4e18);
    }

    function testFuzz_principal_neverReverts(uint160 sqrtPrice, uint128 liquidity, uint256 seed) public pure {
        sqrtPrice = uint160(bound(sqrtPrice, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE - 1));
        int24 lower = int24(int256(bound(seed, 0, 1_000))) * 60 - 30_000;
        int24 upper = lower + int24(int256(bound(seed >> 16, 1, 1_000))) * 60;
        PositionValue.principal(sqrtPrice, lower, upper, liquidity);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────────────────────────────────────

    function _assertCloseMatchesPrincipal(int24 lower, int24 upper, uint128 liquidity)
        internal
        returns (uint256 a0, uint256 a1)
    {
        (uint256 tokenId,,) = _open(lower, upper, liquidity);
        (uint160 sqrtPrice,,,) = poolManager.getSlot0(poolId);
        (a0, a1) = PositionValue.principal(sqrtPrice, lower, upper, liquidity);

        BalanceDelta paid = positionManager.decreaseLiquidity(tokenId, liquidity, 0, 0, address(this), vm.getBlockTimestamp(), "");
        assertEq(uint256(int256(paid.amount0())), a0, "token0, to the wei");
        assertEq(uint256(int256(paid.amount1())), a1, "token1, to the wei");
    }

    function _open(int24 lower, int24 upper, uint128 liquidity)
        internal
        returns (uint256 tokenId, uint256 fg0, uint256 fg1)
    {
        (tokenId,) = positionManager.mint(
            key, lower, upper, liquidity, type(uint128).max, type(uint128).max, address(this), vm.getBlockTimestamp(), ""
        );
        (fg0, fg1) = poolManager.getFeeGrowthInside(poolId, lower, upper);
    }

    function _predict(int24 lower, int24 upper, uint128 liquidity, uint256 fg0, uint256 fg1)
        internal
        view
        returns (uint256 v0, uint256 v1)
    {
        (uint160 sqrtPrice,,,) = poolManager.getSlot0(poolId);
        (uint256 p0, uint256 p1) = PositionValue.principal(sqrtPrice, lower, upper, liquidity);
        (uint256 f0, uint256 f1) = PositionValue.feesEarned(poolManager, poolId, lower, upper, liquidity, fg0, fg1);
        (v0, v1) = (p0 + f0, p1 + f1);
    }

    function _tradeBothWays(uint256 rounds, uint256 size) internal {
        for (uint256 i = 0; i < rounds; i++) {
            _nextBlock();
            _swap(i % 2 == 0, size);
        }
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        vm.prank(trader, trader);
        swapRouter.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", trader, vm.getBlockTimestamp() + 1);
    }

    function _nextBlock() internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + 2);
    }
}
