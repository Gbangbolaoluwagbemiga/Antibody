// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {AntibodyVault} from "./AntibodyVault.sol";
import {CuratorRegistry} from "./CuratorRegistry.sol";

/// @title StrategyMigrator
/// @author cripticdev — UHI11, project HK-UHI11-1158
/// @notice Move from one curator's vault to another's in a single transaction, without a swap.
///
/// @dev Vault `from` pays the holder's exact slice of everything it holds as ERC-6909 claims inside
///      the PoolManager; vault `to` accepts those claims as an in-kind deposit and mints shares. No
///      ERC-20 crosses any boundary, no swap runs, no price moves, and nothing waits between
///      transactions for anyone to trade against. The holder pays no swap fee and no slippage to
///      change strategy — only the conservative valuation `to` applies to any in-kind arrival.
///
///      Both vaults must be enrolled in the registry: a migration only ever runs between vaults the
///      factory created from the genuine code. `to` is granted an allowance for exactly the claims
///      in flight and nothing more, so the migrator never holds standing permissions for anyone.
contract StrategyMigrator {
    error NotACuratedVault();
    error PairMismatch();
    error TooFewShares();

    IPoolManager public immutable poolManager;
    CuratorRegistry public immutable registry;

    event Migrated(address indexed holder, address indexed from, address indexed to, uint256 sharesIn, uint256 sharesOut);

    constructor(IPoolManager poolManager_, CuratorRegistry registry_) {
        poolManager = poolManager_;
        registry = registry_;
    }

    /// @notice Move `shares` of `from` into `to`, reverting unless at least `minShares` arrive.
    /// @dev The caller must have approved this contract for `shares` of `from`.
    function migrate(AntibodyVault from, AntibodyVault to, uint256 shares, uint256 minShares)
        external
        returns (uint256 received)
    {
        if (!_enrolled(address(from)) || !_enrolled(address(to))) revert NotACuratedVault();
        if (
            Currency.unwrap(from.currency0()) != Currency.unwrap(to.currency0())
                || Currency.unwrap(from.currency1()) != Currency.unwrap(to.currency1())
                || from.asset() != to.asset()
        ) revert PairMismatch();

        (uint256 amount0, uint256 amount1) = from.redeemInKindAsClaims(shares, address(this), msg.sender);

        poolManager.approve(address(to), from.currency0().toId(), amount0);
        poolManager.approve(address(to), from.currency1().toId(), amount1);
        received = to.depositInKind(amount0, amount1, msg.sender);
        if (received < minShares) revert TooFewShares();

        emit Migrated(msg.sender, address(from), address(to), shares, received);
    }

    function _enrolled(address vault) private view returns (bool enrolled) {
        (,,,,, enrolled) = registry.records(vault);
    }
}
