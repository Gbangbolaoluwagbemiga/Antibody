// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

import {AntibodyHook} from "./AntibodyHook.sol";
import {AntibodyVault} from "./AntibodyVault.sol";
import {AntibodyBenchmark} from "./AntibodyBenchmark.sol";
import {CuratorRegistry} from "./CuratorRegistry.sol";

/// @title AntibodyVaultFactory
/// @author cripticdev — UHI11, project HK-UHI11-1158
/// @notice Anyone can open a curated vault. Only vaults opened here carry a track record.
///
/// @dev A factory that wrote `new AntibodyVault(...)` would embed the vault's ~26 KB creation code
///      in its own runtime and exceed the 24,576-byte contract limit. Minimal-proxy clones would
///      dodge that at the cost of a proxy, which this project refuses. So the factory is deployed
///      knowing the hash of the genuine vault creation code, the caller supplies the code itself as
///      calldata, and the factory deploys it only if the hash matches — filling in every constructor
///      argument that matters itself. The caller is always the curator; the hook, benchmark and
///      registry are always these ones.
contract AntibodyVaultFactory {
    error WrongVaultCode();
    error VaultRejectedItsConfig();

    IPoolManager public immutable poolManager;
    AntibodyHook public immutable hook;
    AntibodyBenchmark public immutable benchmark;
    CuratorRegistry public immutable registry;
    bytes32 public immutable vaultCodeHash;

    event VaultCreated(address indexed vault, address indexed curator, uint256 baseCapacity);

    constructor(IPoolManager poolManager_, AntibodyHook hook_, bytes32 vaultCodeHash_) {
        poolManager = poolManager_;
        hook = hook_;
        vaultCodeHash = vaultCodeHash_;
        benchmark = new AntibodyBenchmark(poolManager_);
        registry = new CuratorRegistry();
    }

    /// @notice What a curator chooses about their vault. Everything else is fixed by the factory.
    /// @param pools The vault's universe: pools on one pair, all on this factory's hook.
    /// @param baseCapacity What the vault may hold before it has a record, in its asset.
    struct VaultParams {
        PoolKey[] pools;
        bool assetIsToken0;
        uint32 twapWindow;
        uint16 performanceFeeBps;
        uint32 epochLength;
        uint128 baseCapacity;
        string name;
        string symbol;
    }

    /// @param vaultCode `type(AntibodyVault).creationCode`, checked against `vaultCodeHash`.
    function createVault(bytes calldata vaultCode, VaultParams calldata p) external returns (address vault) {
        if (keccak256(vaultCode) != vaultCodeHash) revert WrongVaultCode();
        vault = _deploy(vaultCode, p);
        registry.enroll(vault, msg.sender, p.baseCapacity);
        emit VaultCreated(vault, msg.sender, p.baseCapacity);
    }

    function _deploy(bytes calldata vaultCode, VaultParams calldata p) private returns (address vault) {
        AntibodyVault.Config memory config = AntibodyVault.Config({
            poolManager: poolManager,
            hook: hook,
            benchmark: benchmark,
            registry: registry,
            assetIsToken0: p.assetIsToken0,
            curator: msg.sender,
            twapWindow: p.twapWindow,
            performanceFeeBps: p.performanceFeeBps,
            epochLength: p.epochLength
        });

        bytes memory init = abi.encodePacked(vaultCode, abi.encode(config, p.pools, p.name, p.symbol));
        assembly ("memory-safe") {
            vault := create(0, add(init, 0x20), mload(init))
        }
        // A constructor that reverted (a bad universe, an out-of-bounds fee) surfaces here.
        if (vault == address(0)) revert VaultRejectedItsConfig();
    }
}
