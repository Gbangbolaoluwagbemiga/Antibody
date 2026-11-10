// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";

/// @notice The shared flag constant must say exactly what the contract declares.
/// @dev If they drift, every test deploys a hook at an address whose bits disagree with its
///      permissions. The constructor would catch that, but as a confusing revert in ten unrelated
///      setUps. This names the actual problem.
contract AntibodyFlagsTest is Test {
    function test_flagsConstant_matchesDeclaredPermissions() public {
        address at = address(AntibodyFlags.FLAGS ^ (0x7777 << 144));
        deployCodeTo("AntibodyHook.sol:AntibodyHook", abi.encode(IPoolManager(address(0xBEEF)), address(this)), at);

        assertEq(_bits(AntibodyHook(at).getHookPermissions()), AntibodyFlags.FLAGS, "AntibodyFlags.FLAGS has drifted");
    }

    function _bits(Hooks.Permissions memory p) internal pure returns (uint160 b) {
        if (p.beforeInitialize) b |= Hooks.BEFORE_INITIALIZE_FLAG;
        if (p.afterInitialize) b |= Hooks.AFTER_INITIALIZE_FLAG;
        if (p.beforeAddLiquidity) b |= Hooks.BEFORE_ADD_LIQUIDITY_FLAG;
        if (p.afterAddLiquidity) b |= Hooks.AFTER_ADD_LIQUIDITY_FLAG;
        if (p.beforeRemoveLiquidity) b |= Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG;
        if (p.afterRemoveLiquidity) b |= Hooks.AFTER_REMOVE_LIQUIDITY_FLAG;
        if (p.beforeSwap) b |= Hooks.BEFORE_SWAP_FLAG;
        if (p.afterSwap) b |= Hooks.AFTER_SWAP_FLAG;
        if (p.beforeDonate) b |= Hooks.BEFORE_DONATE_FLAG;
        if (p.afterDonate) b |= Hooks.AFTER_DONATE_FLAG;
        if (p.beforeSwapReturnDelta) b |= Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG;
        if (p.afterSwapReturnDelta) b |= Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
        if (p.afterAddLiquidityReturnDelta) b |= Hooks.AFTER_ADD_LIQUIDITY_RETURNS_DELTA_FLAG;
        if (p.afterRemoveLiquidityReturnDelta) b |= Hooks.AFTER_REMOVE_LIQUIDITY_RETURNS_DELTA_FLAG;
    }
}
