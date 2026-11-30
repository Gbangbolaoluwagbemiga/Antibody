// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/console.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {Actions} from "@uniswap/v4-periphery/src/libraries/Actions.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {CurationBase} from "./curation/CurationBase.sol";
import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {AntibodyVaultFactory} from "../src/AntibodyVaultFactory.sol";
import {StrategyMigrator} from "../src/StrategyMigrator.sol";
import {AntibodyFlowLens} from "../src/AntibodyFlowLens.sol";
import {AntibodyFlags} from "../src/libraries/AntibodyFlags.sol";

/// @notice Stand up the whole curation layer on a live chain, in one broadcast:
///
///           - two demo tokens shaped like the real pair (18-decimal tWETH, 6-decimal tUSDC);
///           - the Antibody hook, at an address mined for its permission bits;
///           - three pools on that pair, one per fee tier, all served by the hook, opened at
///             1 tWETH = ~3,017 tUSDC with full-range background liquidity owned by the deployer;
///           - a price record on the 0.05% pool deep enough for a 10-minute average;
///           - the vault factory (with its benchmark and curator registry) and the migrator.
///
///         Vaults are opened by `11_OpenDemoVaults`, which must wait until the price record
///         reaches back a whole averaging window.
///
/// @dev    forge script script/10_DeployCuration.s.sol --rpc-url $UNICHAIN_SEPOLIA_RPC_URL \
///             --account <keystore> --broadcast
contract DeployCurationScript is CurationBase {
    /// 1.0001^-196200 ≈ 3.017e-9 = 3,017e6 / 1e18. A multiple of 600, so it sits on every tier's
    /// tick grid (10, 60 and 200). Mirrored when tUSDC sorts first.
    int24 internal constant START_TICK = -196_200;

    uint256 internal constant WETH_PER_POOL = 1_000e18;
    uint256 internal constant USDC_PER_POOL = 3_017_000e6;

    /// One observation per swapping second: 720 slots covers the 10-minute window with room for a
    /// quiet spell, and on Unichain's one-second blocks the keeper never comes close to wrapping.
    uint16 internal constant RECORD_SLOTS = 720;

    function run() external {
        _uniswap();
        address deployer = msg.sender;

        vm.startBroadcast();

        MockERC20 weth = new MockERC20("Antibody Demo Wrapped Ether", "tWETH", 18);
        MockERC20 usdc = new MockERC20("Antibody Demo USD", "tUSDC", 6);
        weth.mint(deployer, 100_000e18);
        usdc.mint(deployer, 300_000_000e6);

        AntibodyHook hook = _deployHook(deployer);

        (address t0, address t1) =
            address(weth) < address(usdc) ? (address(weth), address(usdc)) : (address(usdc), address(weth));
        bool wethIsToken0 = t0 == address(weth);
        uint160 startPrice = TickMath.getSqrtPriceAtTick(wethIsToken0 ? START_TICK : -START_TICK);

        _approvePositionManager(t0);
        _approvePositionManager(t1);
        for (uint256 i = 0; i < 3; i++) {
            PoolKey memory key = PoolKey(
                Currency.wrap(t0), Currency.wrap(t1), LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACINGS[i], IHooks(address(hook))
            );
            poolManager.initialize(key, startPrice);
            _mintFullRange(key, startPrice, wethIsToken0, deployer);
        }
        _growRecord(hook, _keyOf(t0, t1, hook, 0).toId());
        (AntibodyVaultFactory factory, StrategyMigrator migrator) = _deployFactory(hook);
        AntibodyFlowLens lens = new AntibodyFlowLens(poolManager, hook);

        vm.stopBroadcast();

        _record(t0, t1, address(weth), address(usdc), hook, factory, migrator, lens, deployer, block.timestamp);

        console.log("Curation layer deployed; recorded in", _deploymentPath());
        console.log("  hook     ", address(hook));
        console.log("  factory  ", address(factory));
        console.log("  migrator ", address(migrator));
        console.log("  tWETH    ", address(weth));
        console.log("  tUSDC    ", address(usdc));
        console.log("Open vaults no earlier than 10 minutes from now (11_OpenDemoVaults).");
    }

    /// @notice Complete a deployment that stopped after the pools were opened — the tokens, hook and
    ///         pools are read back from the deployment record and left as they are.
    function finish() external {
        _uniswap();
        address t0 = _read("token0");
        address t1 = _read("token1");
        AntibodyHook hook = AntibodyHook(_read("hook"));
        uint256 openedAt = vm.parseJsonUint(vm.readFile(_deploymentPath()), ".openedAt");

        vm.startBroadcast();
        _growRecord(hook, _keyOf(t0, t1, hook, 0).toId());
        (AntibodyVaultFactory factory, StrategyMigrator migrator) = _deployFactory(hook);
        AntibodyFlowLens lens = new AntibodyFlowLens(poolManager, hook);
        vm.stopBroadcast();

        _record(t0, t1, _read("weth"), _read("usdc"), hook, factory, migrator, lens, _read("deployer"), openedAt);
        console.log("Finished; factory", address(factory), "migrator", address(migrator));
    }

    /// @notice A new hook on the same demo tokens: the hook, its three pools, the factory, migrator
    ///         and flow lens. Everyone's token balances, the keeper's included, carry over.
    function rehook() external {
        _uniswap();
        address deployer = msg.sender;
        address t0 = _read("token0");
        address t1 = _read("token1");
        address weth = _read("weth");
        address usdc = _read("usdc");
        bool wethIsToken0 = t0 == weth;
        uint160 startPrice = TickMath.getSqrtPriceAtTick(wethIsToken0 ? START_TICK : -START_TICK);

        vm.startBroadcast();
        MockERC20(weth).mint(deployer, 3 * WETH_PER_POOL + 1e18);
        MockERC20(usdc).mint(deployer, 3 * USDC_PER_POOL + 1e6);
        AntibodyHook hook = _deployHook(deployer);
        _approvePositionManager(t0);
        _approvePositionManager(t1);
        for (uint256 i = 0; i < 3; i++) {
            PoolKey memory key = _keyOf(t0, t1, hook, i);
            poolManager.initialize(key, startPrice);
            _mintFullRange(key, startPrice, wethIsToken0, deployer);
        }
        _growRecord(hook, _keyOf(t0, t1, hook, 0).toId());
        (AntibodyVaultFactory factory, StrategyMigrator migrator) = _deployFactory(hook);
        AntibodyFlowLens lens = new AntibodyFlowLens(poolManager, hook);
        vm.stopBroadcast();

        _record(t0, t1, weth, usdc, hook, factory, migrator, lens, deployer, block.timestamp);
        console.log("Re-hooked; recorded in", _deploymentPath());
        console.log("  hook     ", address(hook));
        console.log("  factory  ", address(factory));
        console.log("  lens     ", address(lens));
        console.log("Open vaults no earlier than 10 minutes from now (11_OpenDemoVaults).");
    }

    /// @dev Each new slot costs a cold SSTORE, ~32k gas. Unichain caps a transaction near 16.7M gas,
    ///      so 720 slots in one call (23.4M) is refused; 240 per call stays well under the cap.
    function _growRecord(AntibodyHook hook, PoolId id) private {
        (,, uint16 next) = hook.stateById(id);
        while (next < RECORD_SLOTS) {
            next = next + 240 > RECORD_SLOTS ? RECORD_SLOTS : next + 240;
            hook.increaseObservationCardinalityNext(next, id);
        }
    }

    function _deployFactory(AntibodyHook hook) private returns (AntibodyVaultFactory factory, StrategyMigrator migrator) {
        factory = new AntibodyVaultFactory(poolManager, hook, keccak256(type(AntibodyVault).creationCode));
        migrator = new StrategyMigrator(poolManager, factory.registry());
    }

    function _record(
        address t0,
        address t1,
        address weth,
        address usdc,
        AntibodyHook hook,
        AntibodyVaultFactory factory,
        StrategyMigrator migrator,
        AntibodyFlowLens lens,
        address deployer,
        uint256 openedAt
    ) private {
        string memory j = "curation";
        vm.serializeAddress(j, "token0", t0);
        vm.serializeAddress(j, "token1", t1);
        vm.serializeAddress(j, "weth", weth);
        vm.serializeAddress(j, "usdc", usdc);
        vm.serializeAddress(j, "hook", address(hook));
        vm.serializeAddress(j, "factory", address(factory));
        vm.serializeAddress(j, "registry", address(factory.registry()));
        vm.serializeAddress(j, "benchmark", address(factory.benchmark()));
        vm.serializeAddress(j, "migrator", address(migrator));
        vm.serializeAddress(j, "lens", address(lens));
        vm.serializeAddress(j, "deployer", deployer);
        vm.serializeUint(j, "chainId", block.chainid);
        vm.writeJson(vm.serializeUint(j, "openedAt", openedAt), _deploymentPath());
    }

    function _deployHook(address owner) private returns (AntibodyHook hook) {
        bytes memory args = abi.encode(poolManager, owner);
        (address expected, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, AntibodyFlags.FLAGS, type(AntibodyHook).creationCode, args);
        hook = new AntibodyHook{salt: salt}(poolManager, owner);
        require(address(hook) == expected, "hook address mismatch");
    }

    function _keyOf(address t0, address t1, AntibodyHook hook, uint256 i) private view returns (PoolKey memory) {
        return PoolKey(Currency.wrap(t0), Currency.wrap(t1), LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACINGS[i], IHooks(address(hook)));
    }

    function _approvePositionManager(address token) private {
        MockERC20(token).approve(address(permit2), type(uint256).max);
        permit2.approve(token, address(positionManager), type(uint160).max, type(uint48).max);
    }

    function _mintFullRange(PoolKey memory key, uint160 price, bool wethIsToken0, address owner) private {
        int24 lower = TickMath.minUsableTick(key.tickSpacing);
        int24 upper = TickMath.maxUsableTick(key.tickSpacing);
        (uint256 a0, uint256 a1) = wethIsToken0 ? (WETH_PER_POOL, USDC_PER_POOL) : (USDC_PER_POOL, WETH_PER_POOL);
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            price, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), a0, a1
        );

        bytes memory actions = abi.encodePacked(uint8(Actions.MINT_POSITION), uint8(Actions.SETTLE_PAIR));
        bytes[] memory params = new bytes[](2);
        params[0] = abi.encode(key, lower, upper, liquidity, a0 + 1, a1 + 1, owner, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1);
        positionManager.modifyLiquidities(abi.encode(actions, params), block.timestamp + 600);
    }
}
