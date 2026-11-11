// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";

/// @notice Test utility: turn a payer's ERC-20 into PoolManager ERC-6909 claims held by `to`.
/// @dev Lets a test hand someone claims directly, the way a vault's in-kind exit would, without
///      putting a test-only path into any production contract.
contract ClaimsWrapper is IUnlockCallback {
    using CurrencySettler for Currency;

    IPoolManager public immutable poolManager;

    constructor(IPoolManager poolManager_) {
        poolManager = poolManager_;
    }

    /// @dev `payer` must have approved this contract for both amounts.
    function wrap(Currency c0, Currency c1, uint256 amount0, uint256 amount1, address payer, address to) external {
        poolManager.unlock(abi.encode(c0, c1, amount0, amount1, payer, to));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager));
        (Currency c0, Currency c1, uint256 a0, uint256 a1, address payer, address to) =
            abi.decode(data, (Currency, Currency, uint256, uint256, address, address));
        c0.settle(poolManager, payer, a0, false);
        c0.take(poolManager, to, a0, true);
        c1.settle(poolManager, payer, a1, false);
        c1.take(poolManager, to, a1, true);
        return "";
    }
}
