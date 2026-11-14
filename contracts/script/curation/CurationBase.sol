// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";
import {IPermit2} from "permit2/src/interfaces/IPermit2.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";
import {AddressConstants} from "hookmate/constants/AddressConstants.sol";

/// @notice What every curation script shares: where Uniswap lives on this chain, where our
///         deployment was recorded, and the three pools it consists of.
/// @dev The deployment is written to `deployments/curation-<chainId>.json` by `10_DeployCuration`
///      and read back by everything after it — the vault scripts, the keeper bots and the frontend.
///      Nothing is copied by hand between steps, so no step can target the wrong address.
///
///      Live chains only (Unichain Sepolia, or an anvil fork of it). The local-anvil path in the
///      test `Deployers` creates Uniswap from inside the simulation, which a broadcast never sees.
abstract contract CurationBase is Script {
    using StateLibrary for IPoolManager;

    /// The three fee tiers Antibody knows by tick spacing: 0.05%, 0.30%, 1.00%. The first is the
    /// price source every vault values itself against.
    int24[3] internal SPACINGS = [int24(10), 60, 200];

    IPoolManager internal poolManager;
    IPositionManager internal positionManager;
    IPermit2 internal permit2;
    IUniswapV4Router04 internal router;

    function _uniswap() internal {
        require(block.chainid != 31337, "CurationBase: run against Unichain Sepolia or an anvil fork of it");
        poolManager = IPoolManager(AddressConstants.getPoolManagerAddress(block.chainid));
        positionManager = IPositionManager(AddressConstants.getPositionManagerAddress(block.chainid));
        permit2 = IPermit2(AddressConstants.getPermit2Address());
        router = IUniswapV4Router04(payable(AddressConstants.getV4SwapRouterAddress(block.chainid)));
    }

    function _deploymentPath() internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/deployments/curation-", vm.toString(block.chainid), ".json");
    }

    function _read(string memory key) internal view returns (address) {
        return vm.parseJsonAddress(vm.readFile(_deploymentPath()), string.concat(".", key));
    }

    function _key(uint256 i) internal view returns (PoolKey memory) {
        return PoolKey(
            Currency.wrap(_read("token0")),
            Currency.wrap(_read("token1")),
            LPFeeLibrary.DYNAMIC_FEE_FLAG,
            SPACINGS[i],
            IHooks(_read("hook"))
        );
    }

    function _tick(PoolKey memory key) internal view returns (int24 t) {
        (, t,,) = poolManager.getSlot0(key.toId());
    }

    function _sqrtPrice(PoolKey memory key) internal view returns (uint160 p) {
        (p,,,) = poolManager.getSlot0(key.toId());
    }

    /// @dev Value of `amount0` of token0 in token1 at `sqrtPriceX96`.
    function _token0InToken1(uint256 amount0, uint160 sqrtPriceX96) internal pure returns (uint256) {
        return FullMath.mulDiv(FullMath.mulDiv(amount0, sqrtPriceX96, 1 << 96), sqrtPriceX96, 1 << 96);
    }

    /// @dev Top up `who`'s balance of a demo token. The demo tokens mint to anyone, by design: they
    ///      exist only so the testnet has something to trade.
    function _topUp(address token, address who, uint256 floor) internal {
        if (MockERC20(token).balanceOf(who) < floor) MockERC20(token).mint(who, floor * 10);
    }

    function _approveRouter(address token, address who) internal {
        if (MockERC20(token).allowance(who, address(router)) < type(uint128).max) {
            MockERC20(token).approve(address(router), type(uint256).max);
        }
    }

    function _swap(PoolKey memory key, bool zeroForOne, uint256 amountIn, address who) internal {
        router.swapExactTokensForTokens(amountIn, 0, zeroForOne, key, "", who, block.timestamp + 600);
    }
}
