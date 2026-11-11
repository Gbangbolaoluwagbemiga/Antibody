// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";

import {PositionValue} from "./libraries/PositionValue.sol";

/// @title AntibodyBenchmark
/// @author cripticdev — UHI11, project HK-UHI11-1158
/// @notice What a set of Uniswap v4 positions is worth, and what it would have earned had nobody
///         touched it.
///
/// @dev A curated LP vault charges its curator a performance fee. On what? Total return pays the
///      curator for whatever the market did. The honest answer is the return *above* what the same
///      capital would have made sitting still — and in Uniswap v4 that counterfactual is computable
///      exactly, on chain, from the pools' own fee accounting. No oracle, no keeper, no off-chain
///      report.
///
///      A *book* is a frozen copy of some positions: which pool, which range, how much liquidity,
///      and each pool's fee growth inside that range at the moment of freezing. Valuing it later
///      gives the principal that liquidity would now be worth plus every fee it would have earned
///      since — because fees accrue to liquidity at a rate the pool records globally, a frozen
///      position earns exactly what a real one in the same place would have.
///
///      This contract holds no state and no funds. Any vault can freeze its own positions with
///      `capture`, store the book, and value it with `amounts` at whatever price it trusts. The
///      AntibodyVault values everything — its real holdings and its benchmark — at the Antibody
///      hook's time-weighted price, and charges fees only on the difference.
contract AntibodyBenchmark {
    using StateLibrary for IPoolManager;

    /// @notice One position, frozen. `liquidity` is how much the book holds; the fee growth fields
    ///         are the pool's fee growth inside the range when it was frozen.
    struct Holding {
        PoolId poolId;
        int24 tickLower;
        int24 tickUpper;
        uint128 liquidity;
        uint256 feeGrowthInside0X128;
        uint256 feeGrowthInside1X128;
    }

    uint256 private constant Q128 = 0x100000000000000000000000000000000;

    IPoolManager public immutable poolManager;

    constructor(IPoolManager poolManager_) {
        poolManager = poolManager_;
    }

    /// @notice Freeze what `owner` holds in each of `ranges` right now.
    /// @dev Liquidity is read from the PoolManager, and fee growth is stamped as of now, so the
    ///      returned book has earned nothing yet. Whatever `owner`'s real positions had earned and not
    ///      collected is returned separately: a book must carry it as idle tokens to be worth exactly
    ///      what `owner` holds at the moment of freezing.
    /// @param ranges Only `poolId`, `tickLower` and `tickUpper` are read; positions are salt 0.
    function capture(address owner, Holding[] calldata ranges)
        external
        view
        returns (Holding[] memory book, uint256 uncollected0, uint256 uncollected1)
    {
        book = new Holding[](ranges.length);
        for (uint256 i = 0; i < ranges.length; i++) {
            Holding calldata r = ranges[i];
            (uint128 liquidity, uint256 last0, uint256 last1) =
                poolManager.getPositionInfo(r.poolId, owner, r.tickLower, r.tickUpper, bytes32(0));
            (uint256 now0, uint256 now1) = poolManager.getFeeGrowthInside(r.poolId, r.tickLower, r.tickUpper);
            unchecked {
                uncollected0 += FullMath.mulDiv(now0 - last0, liquidity, Q128);
                uncollected1 += FullMath.mulDiv(now1 - last1, liquidity, Q128);
            }
            book[i] = Holding(r.poolId, r.tickLower, r.tickUpper, liquidity, now0, now1);
        }
    }

    /// @notice The tokens a book is worth at `sqrtPriceX96`: each holding's principal at that price,
    ///         plus every fee it would have earned since it was frozen.
    function amounts(Holding[] calldata book, uint160 sqrtPriceX96)
        external
        view
        returns (uint256 amount0, uint256 amount1)
    {
        for (uint256 i = 0; i < book.length; i++) {
            Holding calldata h = book[i];
            if (h.liquidity == 0) continue;
            (uint256 p0, uint256 p1) = PositionValue.principal(sqrtPriceX96, h.tickLower, h.tickUpper, h.liquidity);
            (uint256 f0, uint256 f1) = PositionValue.feesEarned(
                poolManager, h.poolId, h.tickLower, h.tickUpper, h.liquidity, h.feeGrowthInside0X128, h.feeGrowthInside1X128
            );
            amount0 += p0 + f0;
            amount1 += p1 + f1;
        }
    }
}
