// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

/// @title AntibodyFlags
/// @notice The permission bits AntibodyHook's address must carry.
/// @dev A v4 hook's permissions live in the low bits of its address, so every place that mines or
///      etches a hook address has to agree with `getHookPermissions()`. Ten places used to spell
///      these bits out by hand. Adding a callback meant editing all ten and hoping none was missed;
///      now there is one, and `AntibodyFlags.t.sol` fails if it drifts from the contract.
library AntibodyFlags {
    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.AFTER_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
    );
}
