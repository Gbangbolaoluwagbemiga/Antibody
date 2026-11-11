// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

/// @title PositionValue
/// @notice What a Uniswap v4 liquidity position is worth: the tokens its liquidity is made of at a
///         given price, plus the fees it has earned since a snapshot.
/// @dev The vault prices shares with this, the passive benchmark is valued with this, and curators
///      are paid on the difference. So it reproduces the pool's own arithmetic rather than
///      approximating it:
///
///        - principal uses `SqrtPriceMath` rounded down, which is what the pool pays when liquidity
///          leaves;
///        - fees use `mulDiv(feeGrowthInside - last, liquidity, 2^128)`, which is what v4's
///          `Position.update` credits.
///
///      `PositionValue.t.sol` holds both to exact equality against a real PositionManager closing
///      real positions after real trading.
///
///      The price passed in is the caller's choice. Valuing at spot reproduces what closing would
///      pay right now; valuing at the hook's time-weighted price is what makes the number safe to
///      charge fees on.
library PositionValue {
    using StateLibrary for IPoolManager;

    uint256 private constant Q96 = 0x1000000000000000000000000;
    uint256 private constant Q128 = 0x100000000000000000000000000000000;

    /// @notice The tokens `liquidity` between two ticks is made of, at `sqrtPriceX96`.
    function principal(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(tickLower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(tickUpper);

        if (sqrtPriceX96 <= sqrtLower) {
            // Below the range: the price would have to rise through it, so it is all token0.
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtLower, sqrtUpper, liquidity, false);
        } else if (sqrtPriceX96 < sqrtUpper) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtUpper, liquidity, false);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtPriceX96, liquidity, false);
        } else {
            // Above the range: all token1.
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtUpper, liquidity, false);
        }
    }

    /// @notice Fees `liquidity` between two ticks has earned since fee growth inside was
    ///         `feeGrowthInside{0,1}LastX128`.
    /// @dev Unchecked subtraction is deliberate and matches the pool: fee growth is a modular
    ///      accumulator, and only the difference between two readings means anything.
    function feesEarned(
        IPoolManager manager,
        PoolId poolId,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        uint256 feeGrowthInside0LastX128,
        uint256 feeGrowthInside1LastX128
    ) internal view returns (uint256 fees0, uint256 fees1) {
        (uint256 now0, uint256 now1) = manager.getFeeGrowthInside(poolId, tickLower, tickUpper);
        unchecked {
            fees0 = FullMath.mulDiv(now0 - feeGrowthInside0LastX128, liquidity, Q128);
            fees1 = FullMath.mulDiv(now1 - feeGrowthInside1LastX128, liquidity, Q128);
        }
    }

    /// @notice Two token amounts as one number, in token1, at `sqrtPriceX96`.
    function inToken1(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96) internal pure returns (uint256) {
        return amount1 + FullMath.mulDiv(FullMath.mulDiv(amount0, sqrtPriceX96, Q96), sqrtPriceX96, Q96);
    }
}
