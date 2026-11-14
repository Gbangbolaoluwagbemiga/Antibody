// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {CurationBase} from "./curation/CurationBase.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyVaultFactory} from "../src/AntibodyVaultFactory.sol";

/// @notice Open one curated vault through the factory and seed it with a deposit. The broadcaster
///         becomes its curator — run it once per curator, from a different account each time, so the
///         registry has more than one record to rank.
///
///         strategy 0 — "Tight": concentrated around spot in the 0.05% pool.
///         strategy 1 — "Wide":  a broad range in the 0.30% pool.
///
///         The vault starts with all of its capital idle. `12_Keeper.curate` puts it to work in
///         steps the vault's own guards allow: a swap that moves the price at most a little, then
///         liquidity, then a pause while the price record catches up.
///
/// @dev    forge script script/11_OpenDemoVault.s.sol --sig "run(uint8)" 0 \
///             --rpc-url $UNICHAIN_SEPOLIA_RPC_URL --account <curator> --broadcast
contract OpenDemoVaultScript is CurationBase {
    uint256 internal constant SEED = 20_000e6; // tUSDC
    uint128 internal constant BASE_CAPACITY = 1_000_000e6;

    function run(uint8 strategy) external {
        require(strategy < 2, "strategy is 0 (tight) or 1 (wide)");
        _uniswap();
        address usdc = _read("usdc");
        AntibodyVaultFactory factory = AntibodyVaultFactory(_read("factory"));

        PoolKey[] memory universe = new PoolKey[](3);
        for (uint256 i = 0; i < 3; i++) universe[i] = _key(i);

        AntibodyVaultFactory.VaultParams memory p = AntibodyVaultFactory.VaultParams({
            pools: universe,
            assetIsToken0: Currency.unwrap(universe[0].currency0) == usdc,
            twapWindow: 600,
            performanceFeeBps: 2_000,
            epochLength: 1 days,
            baseCapacity: BASE_CAPACITY,
            name: strategy == 0 ? "Antibody Tight tUSDC" : "Antibody Wide tUSDC",
            symbol: strategy == 0 ? "abTIGHT" : "abWIDE"
        });

        vm.startBroadcast();
        AntibodyVault vault = AntibodyVault(factory.createVault(type(AntibodyVault).creationCode, p));
        _topUp(usdc, msg.sender, SEED);
        MockERC20(usdc).approve(address(vault), type(uint256).max);
        vault.deposit(SEED, msg.sender);
        vm.stopBroadcast();

        console.log(strategy == 0 ? "Tight vault opened:" : "Wide vault opened:", address(vault));
        console.log("  curator", msg.sender);
        console.log("  shares ", vault.balanceOf(msg.sender));
        console.log("  NAV    ", vault.totalAssets());
    }
}
