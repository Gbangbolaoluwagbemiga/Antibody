// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {AntibodyHook} from "./AntibodyHook.sol";

/// @title AntibodyFlowLens
/// @author cripticdev — UHI11, project HK-UHI11-1158
/// @notice Ranks pools by the quality of the flow they are actually seeing, for anyone deciding where
///         liquidity should sit: a curator, a bot, an app.
///
/// @dev Curators usually rank pools by fee APR. APR counts every fee alike, including fees paid by
///      the flow LPs lose to: sandwiches, and arbitrage that only arrives once the pool is stale. The
///      Antibody hook sees every swap in its pools as it executes and records which share of recent
///      volume it flagged (`AntibodyHook.flowQuality`). This lens turns that into one number per pool:
///      the base-fee income its *unflagged* recent volume paid, per unit of active liquidity.
///
///      Everything read here is as of the end of the last block that traded, so no trade can move a
///      pool's score within the block someone reads it. Volume can still be manufactured with wash
///      trades, at a price: every unit pays the pool's fee, and a trader who repeats outsized swaps in
///      a burst is flagged and counts against the pool instead. `test/AntibodyFlowQuality.t.sol`
///      measures that cost.
///
///      A view contract with no state and no owner. Not used by any vault to move funds: a signal for
///      curators, whose results the vault then measures.
contract AntibodyFlowLens {
    using StateLibrary for IPoolManager;

    struct PoolFlow {
        PoolId id;
        uint24 baseFee; // pips
        uint128 liquidity; // active liquidity now
        uint256 recentVolume; // token1, decayed to now
        uint256 toxicShareBps; // share of recent volume the hook flagged
        uint256 cleanFeeRate; // unflagged base-fee income per unit of liquidity, ×1e18
    }

    IPoolManager public immutable poolManager;
    AntibodyHook public immutable hook;

    constructor(IPoolManager poolManager_, AntibodyHook hook_) {
        poolManager = poolManager_;
        hook = hook_;
    }

    /// @notice One pool's flow, as the hook has recorded it.
    function read(PoolKey calldata key) public view returns (PoolFlow memory f) {
        f.id = key.toId();
        f.baseFee = hook.baseFeeOf(f.id);
        f.liquidity = poolManager.getLiquidity(f.id);
        (f.toxicShareBps, f.recentVolume,) = hook.flowQuality(f.id);
        if (f.liquidity == 0) return f;
        uint256 clean = (f.recentVolume * (10_000 - f.toxicShareBps)) / 10_000;
        f.cleanFeeRate = (clean * f.baseFee * 1e12) / f.liquidity; // ×1e18 / 1e6 pips
    }

    /// @notice Several pools, and the index of the one with the best clean fee rate.
    /// @dev Only meaningful across pools of one pair, where volume is in the same token.
    function rank(PoolKey[] calldata keys) external view returns (PoolFlow[] memory flows, uint256 best) {
        flows = new PoolFlow[](keys.length);
        for (uint256 i = 0; i < keys.length; i++) {
            flows[i] = read(keys[i]);
            if (flows[i].cleanFeeRate > flows[best].cleanFeeRate) best = i;
        }
    }
}
