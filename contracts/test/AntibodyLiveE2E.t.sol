// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {console2} from "forge-std/console2.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";
import {AddressConstants} from "hookmate/constants/AddressConstants.sol";

import {AntibodyHook} from "../src/AntibodyHook.sol";
import {AntibodyVault} from "../src/AntibodyVault.sol";
import {CuratorRegistry} from "../src/CuratorRegistry.sol";
import {StrategyMigrator} from "../src/StrategyMigrator.sol";
import {IAntibodySignal} from "../src/interfaces/IAntibodySignal.sol";
import {AntibodyFlowLens} from "../src/AntibodyFlowLens.sol";

/// @notice End to end, against the contracts actually deployed on Unichain Sepolia.
///
/// @dev Every other suite deploys fresh contracts into a local world. This one forks the live chain
///      and drives the deployed bytecode — the hook, the factory's vaults, the registry and the
///      migrator at the addresses in `deployments/curation-1301.json` — through every path a
///      depositor, a curator, an attacker and a passer-by can take. If the deployment and the repo
///      ever disagree, this is where it shows.
///
///      Opt-in, so the default suite stays hermetic: it needs the network and a live deployment.
///        LIVE_E2E=1 forge test --match-contract AntibodyLiveE2E -vv
///      (reads UNICHAIN_SEPOLIA_RPC_URL, defaulting to the public endpoint)
contract AntibodyLiveE2ETest is Test {
    using StateLibrary for IPoolManager;

    IPoolManager internal poolManager;
    IUniswapV4Router04 internal router;
    AntibodyHook internal hook;
    CuratorRegistry internal registry;
    StrategyMigrator internal migrator;
    AntibodyVault internal tight;
    AntibodyVault internal wide;
    MockERC20 internal usdc;
    MockERC20 internal weth;
    PoolKey[3] internal pools;
    AntibodyFlowLens internal lens;

    address internal user = makeAddr("e2e-user");
    address internal market = makeAddr("e2e-market");
    address internal attacker = makeAddr("e2e-attacker");

    function setUp() public {
        string memory path = string.concat(vm.projectRoot(), "/deployments/curation-1301.json");
        if (!vm.envOr("LIVE_E2E", false) || !vm.exists(path)) vm.skip(true);
        vm.createSelectFork(vm.envOr("UNICHAIN_SEPOLIA_RPC_URL", string("https://sepolia.unichain.org")));

        string memory d = vm.readFile(path);
        poolManager = IPoolManager(AddressConstants.getPoolManagerAddress(block.chainid));
        router = IUniswapV4Router04(payable(AddressConstants.getV4SwapRouterAddress(block.chainid)));
        hook = AntibodyHook(vm.parseJsonAddress(d, ".hook"));
        registry = CuratorRegistry(vm.parseJsonAddress(d, ".registry"));
        migrator = StrategyMigrator(vm.parseJsonAddress(d, ".migrator"));
        usdc = MockERC20(vm.parseJsonAddress(d, ".usdc"));
        weth = MockERC20(vm.parseJsonAddress(d, ".weth"));
        if (vm.keyExistsJson(d, ".lens")) lens = AntibodyFlowLens(vm.parseJsonAddress(d, ".lens"));
        require(registry.vaultCount() >= 2, "run 11_OpenDemoVault for both strategies first");
        tight = AntibodyVault(registry.vaultAt(0));
        wide = AntibodyVault(registry.vaultAt(1));

        address t0 = vm.parseJsonAddress(d, ".token0");
        address t1 = vm.parseJsonAddress(d, ".token1");
        int24[3] memory spacings = [int24(10), 60, 200];
        for (uint256 i = 0; i < 3; i++) {
            pools[i] = PoolKey(Currency.wrap(t0), Currency.wrap(t1), LPFeeLibrary.DYNAMIC_FEE_FLAG, spacings[i], IHooks(address(hook)));
        }

        address[3] memory actors = [user, market, attacker];
        for (uint256 i = 0; i < 3; i++) {
            usdc.mint(actors[i], 10_000_000e6);
            weth.mint(actors[i], 10_000e18);
            vm.startPrank(actors[i]);
            usdc.approve(address(router), type(uint256).max);
            weth.approve(address(router), type(uint256).max);
            usdc.approve(address(tight), type(uint256).max);
            usdc.approve(address(wide), type(uint256).max);
            vm.stopPrank();
        }

        // Whatever the live keepers left behind, start each test from a settled market: the pools in
        // line with each other and the price record caught up with spot.
        _settle();
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // What the deployment is
    // ─────────────────────────────────────────────────────────────────────────────

    function test_live_deploymentIsWiredTogether() public view {
        assertEq(address(tight.hook()), address(hook), "vault reads the deployed hook");
        assertEq(address(tight.registry()), address(registry), "and reports to the deployed registry");
        assertEq(address(migrator.registry()), address(registry), "the migrator trusts the same registry");
        assertEq(tight.asset(), address(usdc), "denominated in tUSDC");
        assertEq(hook.baseFeeOf(pools[0].toId()), 500, "0.05% tier");
        assertEq(hook.baseFeeOf(pools[1].toId()), 3_000, "0.30% tier");
        assertEq(hook.baseFeeOf(pools[2].toId()), 10_000, "1.00% tier");
        (,, bool[2] memory enrolled) = _enrolled();
        assertTrue(enrolled[0] && enrolled[1], "both vaults enrolled by the factory");
        assertTrue(tight.curator() != wide.curator(), "two different curators");
    }

    /// @notice The deployed lens reads the deployed hook's flow records for the three pools, and a
    ///         sandwich on the fork shows up in the 0.30% pool's flagged share from the next block.
    function test_live_flowLens_ranksThePools_andSeesASandwich() public {
        vm.skip(address(lens) == address(0));
        assertEq(address(lens.hook()), address(hook), "the lens reads this deployment's hook");
        PoolKey[] memory keys = new PoolKey[](3);
        for (uint256 i = 0; i < 3; i++) keys[i] = pools[i];
        (AntibodyFlowLens.PoolFlow[] memory before, uint256 best) = lens.rank(keys);
        assertLt(best, 3);
        uint256 traded;
        for (uint256 i = 0; i < 3; i++) {
            assertLe(before[i].toxicShareBps, 10_000);
            traded += before[i].recentVolume;
        }
        assertGt(traded, 0, "the keeper's flow has been recorded");

        // A sandwich in the 0.30% pool, then any swap in a later block to publish it.
        _nextBlock(2);
        bool sellWeth = Currency.unwrap(pools[1].currency0) == address(weth);
        uint256 got = _swapFor(attacker, 1, sellWeth, 5e18); // front-run: sell tWETH
        _swapFor(user, 1, sellWeth, 1e18); // the victim sells after it, at a worse price
        _swapFor(attacker, 1, !sellWeth, got); // back-run: buy it back
        _nextBlock(2);
        _swapFor(market, 1, sellWeth, 1e16); // any swap in a later block publishes the record
        (AntibodyFlowLens.PoolFlow[] memory afterward,) = lens.rank(keys);
        assertGt(afterward[1].toxicShareBps, before[1].toxicShareBps, "the sandwich raised the 0.30% pool's flagged share");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // A depositor's whole life
    // ─────────────────────────────────────────────────────────────────────────────

    function test_live_depositThenExit_returnsTheDepositLessTradingCosts() public {
        uint256 perShareBefore = tight.convertToAssets(1e12);
        uint256 shares = _deposit(tight, 10_000e6);
        assertEq(shares, tight.balanceOf(user), "shares minted");
        // A deposit is priced at the higher of the record and spot valuations, so an arrival can only
        // raise the price for the holders already here, never dilute them, and only by a small margin.
        uint256 perShareAfter = tight.convertToAssets(1e12);
        assertGe(perShareAfter + 1, perShareBefore, "arriving never dilutes the holders already here");
        assertApproxEqRel(perShareAfter, perShareBefore, 0.01e18, "and moves the share price by under 1%");

        uint256 before = usdc.balanceOf(user);
        vm.prank(user, user);
        uint256 paid = tight.redeem(shares, user, user, 0);
        assertEq(usdc.balanceOf(user) - before, paid, "paid what it reported");
        assertGe(paid, 9_950e6, "the round trip cost under 0.5%: one swap of the vault's non-asset slice");
        assertLe(paid, 10_000e6 + 1, "and never pays out more than came in");
        assertGe(tight.convertToAssets(1e12) + 1, perShareBefore, "the holders who stayed were not charged for the exit");
        console2.log("deposit 10,000 tUSDC -> exit paid", paid);
    }

    function test_live_exitInKind_paysBothTokensAndSwapsNothing() public {
        uint256 shares = _deposit(tight, 10_000e6);
        (uint160 spotBefore,,,) = poolManager.getSlot0(pools[0].toId());
        uint256 w0 = weth.balanceOf(user);
        uint256 u0 = usdc.balanceOf(user);

        vm.prank(user, user);
        tight.redeemInKind(shares, user, user);

        (uint160 spotAfter,,,) = poolManager.getSlot0(pools[0].toId());
        assertEq(spotAfter, spotBefore, "no swap ran");
        assertGt(usdc.balanceOf(user) - u0, 0, "tUSDC paid");
        if (tight.rangeCount() > 0) assertGt(weth.balanceOf(user) - w0, 0, "and tWETH, the slice of the positions");
    }

    function test_live_migration_movesBetweenCuratorsWithoutAToken() public {
        uint256 shares = _deposit(tight, 10_000e6);
        uint256 worth = tight.convertToAssets(shares);
        uint256 wideBefore = wide.convertToAssets(1e12);
        uint256 usdcBefore = usdc.balanceOf(user);
        uint256 wethBefore = weth.balanceOf(user);

        vm.startPrank(user, user);
        tight.approve(address(migrator), shares);
        uint256 got = migrator.migrate(tight, wide, shares, 0);
        vm.stopPrank();

        assertEq(tight.balanceOf(user), 0, "left Tight");
        assertEq(wide.balanceOf(user), got, "joined Wide");
        assertApproxEqRel(wide.convertToAssets(got), worth, 0.01e18, "carrying the value across");
        assertGe(wide.convertToAssets(1e12) + 1, wideBefore, "Wide's holders not diluted");
        assertEq(usdc.balanceOf(user), usdcBefore, "no tUSDC moved");
        assertEq(weth.balanceOf(user), wethBefore, "no tWETH moved");
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Adversaries
    // ─────────────────────────────────────────────────────────────────────────────

    function test_live_exitSandwich_isChargedTheCeiling_andLoses() public {
        uint256 shares = _deposit(tight, 50_000e6);
        _putToWork(tight, 0, 600); // the exit only swaps if the vault holds tWETH
        _nextBlock(2);
        bool assetIsToken0 = tight.assetIsToken0();
        // The exit sells tWETH for tUSDC; the front-run sells tWETH first.
        bool sellWeth = !assetIsToken0; // zeroForOne when tWETH is token0
        uint256 wethBefore = weth.balanceOf(attacker);
        uint256 usdcBefore = usdc.balanceOf(attacker);

        vm.prank(attacker, attacker);
        BalanceDelta front = router.swapExactTokensForTokens(3e18, 0, sellWeth, pools[0], "", attacker, vm.getBlockTimestamp() + 1);
        uint256 frontOut = uint256(int256(sellWeth ? front.amount1() : front.amount0()));

        vm.prank(user, user);
        tight.redeem(shares, user, user, 0);

        (IAntibodySignal.Signal signal, uint24 fee,,) = hook.quote(pools[0].toId(), attacker, !sellWeth, frontOut);
        assertEq(uint8(signal), uint8(IAntibodySignal.Signal.SandwichExit), "the live hook recognises the back-run");
        assertEq(fee, hook.MAX_TOTAL_FEE(), "and prices it at the ceiling");

        vm.prank(attacker, attacker);
        router.swapExactTokensForTokens(frontOut, 0, !sellWeth, pools[0], "", attacker, vm.getBlockTimestamp() + 1);
        assertEq(usdc.balanceOf(attacker), usdcBefore, "tUSDC round-tripped");
        assertLt(weth.balanceOf(attacker), wethBefore, "the attacker ended with less tWETH than it started");
    }

    function test_live_curatorCannotDumpTheVault() public {
        _deposit(tight, 50_000e6);
        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](1);
        a[0] = AntibodyVault.Action(AntibodyVault.Op.Swap, 0, 0, 0, 0, tight.assetIsToken0(), uint128(tight.idleAsset()));
        vm.prank(tight.curator());
        vm.expectRevert(); // SwapLimitReached or RebalanceLossTooLarge, whichever bites first
        tight.rebalance(a);
    }

    function test_live_strangerCannotRebalance() public {
        AntibodyVault.Action[] memory a = new AntibodyVault.Action[](0);
        vm.prank(attacker);
        vm.expectRevert(AntibodyVault.NotCurator.selector);
        tight.rebalance(a);
    }

    function test_live_pushedPricePausesTheVault() public {
        bool sellUsdc = tight.assetIsToken0(); // read before the prank, or the prank lands on this call
        vm.prank(attacker, attacker);
        router.swapExactTokensForTokens(200_000e6, 0, sellUsdc, pools[0], "", attacker, vm.getBlockTimestamp() + 1);
        vm.prank(user, user);
        vm.expectRevert(AntibodyVault.PriceDeviation.selector);
        tight.deposit(1_000e6, user);
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // A period closing, end to end
    // ─────────────────────────────────────────────────────────────────────────────

    function test_live_periodCloses_andTheRegistryRecordsBothCurators() public {
        _deposit(tight, 20_000e6);
        _deposit(wide, 20_000e6);
        _putToWork(tight, 0, 600);
        _putToWork(wide, 1, 3_000);

        // A day of two-way trading, so positions earn fees; then let the record settle.
        for (uint256 i = 0; i < 48; i++) {
            _nextBlock(1_800);
            _trade(i % 3, i % 2 == 0, 2e18);
        }
        _settle();

        (uint32[2] memory periodsBefore,,) = _enrolled();
        for (uint256 i = 0; i < 2; i++) {
            AntibodyVault v = i == 0 ? tight : wide;
            uint256 nav = v.totalAssets();
            uint256 bench = v.benchmarkAssets();
            uint256 curatorShares = v.balanceOf(v.curator());
            v.crystallize(); // anyone may settle a closed period
            uint256 minted = v.balanceOf(v.curator()) - curatorShares;
            if (nav <= bench) assertEq(minted, 0, "no fee for trailing the benchmark");
            assertEq(v.epochStart(), uint64(vm.getBlockTimestamp()), "the next period opens now");
            console2.log(v.name());
            console2.log("  nav, benchmark, fee shares:", nav, bench, minted);
            console2.log("  score after:", uint256(registry.scoreOf(address(v)) < 0 ? -registry.scoreOf(address(v)) : registry.scoreOf(address(v))));
        }
        (uint32[2] memory periodsAfter,,) = _enrolled();
        assertEq(periodsAfter[0], periodsBefore[0] + 1, "Tight's period recorded");
        assertEq(periodsAfter[1], periodsBefore[1] + 1, "Wide's period recorded");
        assertEq(
            registry.capacityOf(address(tight)),
            uint256(_base(address(tight))) * registry.multiplierBps(address(tight)) / 10_000,
            "capacity follows the record"
        );
    }

    // ─────────────────────────────────────────────────────────────────────────────
    // Helpers
    // ─────────────────────────────────────────────────────────────────────────────

    function _deposit(AntibodyVault v, uint256 assets) internal returns (uint256) {
        vm.prank(user, user);
        return v.deposit(assets, user);
    }

    /// @dev What the live curator keeper does: swap idle tUSDC into tWETH in 5,000 pieces until
    ///      half the vault is tWETH, letting the record catch up between pieces, then put what the
    ///      vault can afford into a range centred on spot.
    function _putToWork(AntibodyVault v, uint8 pool, int24 halfWidth) internal {
        for (uint256 i = 0; i < 12 && v.idleAsset() > v.totalAssets() / 2 + 500e6; i++) {
            uint256 piece = v.idleAsset() - v.totalAssets() / 2;
            piece = _ordinaryPiece(v.curator(), v.assetIsToken0(), piece > 5_000e6 ? 5_000e6 : piece);
            AntibodyVault.Action[] memory swap = new AntibodyVault.Action[](1);
            swap[0] = AntibodyVault.Action(AntibodyVault.Op.Swap, 0, 0, 0, 0, v.assetIsToken0(), uint128(piece));
            vm.prank(v.curator());
            v.rebalance(swap);
            _settle();
        }
        PoolKey memory key = pools[pool];
        (uint160 spot, int24 tick,,) = poolManager.getSlot0(key.toId());
        int24 centre = (tick / key.tickSpacing) * key.tickSpacing;
        uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
            spot,
            TickMath.getSqrtPriceAtTick(centre - halfWidth),
            TickMath.getSqrtPriceAtTick(centre + halfWidth),
            poolManager.balanceOf(address(v), key.currency0.toId()) * 95 / 100,
            poolManager.balanceOf(address(v), key.currency1.toId()) * 95 / 100
        );
        AntibodyVault.Action[] memory add = new AntibodyVault.Action[](1);
        add[0] = AntibodyVault.Action(AntibodyVault.Op.Add, pool, centre - halfWidth, centre + halfWidth, liquidity, false, 0);
        vm.prank(v.curator());
        v.rebalance(add);
        assertGt(v.rangeCount(), 0, "the vault holds a position");
    }

    /// @dev The largest swap up to `cap` the hook would charge only its base fee — as the keeper does.
    function _ordinaryPiece(address who, bool zeroForOne, uint256 cap) internal view returns (uint256 lo) {
        uint24 base = hook.baseFeeOf(pools[0].toId());
        uint256 hi = cap;
        (, uint24 fee,,) = hook.quote(pools[0].toId(), who, zeroForOne, cap);
        if (fee <= base) return cap;
        for (uint256 i = 0; i < 24; i++) {
            uint256 mid = (lo + hi) / 2;
            (, fee,,) = hook.quote(pools[0].toId(), who, zeroForOne, mid);
            if (fee <= base) lo = mid;
            else hi = mid;
        }
    }

    function _trade(uint256 pool, bool zeroForOne, uint256 wethSize) internal {
        bool wethIsToken0 = Currency.unwrap(pools[pool].currency0) == address(weth);
        // Selling tWETH when zeroForOne matches its position; otherwise buy ~the same value.
        uint256 amountIn = zeroForOne == wethIsToken0 ? wethSize : wethSize * 3_000 / 1e12;
        vm.prank(market, market);
        router.swapExactTokensForTokens(amountIn, 0, zeroForOne, pools[pool], "", market, vm.getBlockTimestamp() + 1);
    }

    /// @dev Align the 0.30% and 1% pools with the 0.05% price source, then let a window of quiet
    ///      dust trades bring the record level with spot.
    function _settle() internal {
        for (uint256 i = 1; i < 3; i++) {
            for (uint256 pass = 0; pass < 4; pass++) {
                _nextBlock(2);
                (uint160 target,,,) = poolManager.getSlot0(pools[0].toId());
                (uint160 current,,,) = poolManager.getSlot0(pools[i].toId());
                uint128 liquidity = poolManager.getLiquidity(pools[i].toId());
                uint256 amount;
                bool zeroForOne;
                if (current < target) amount = SqrtPriceMath.getAmount1Delta(current, target, liquidity, true);
                else { amount = SqrtPriceMath.getAmount0Delta(target, current, liquidity, true); zeroForOne = true; }
                if (amount < 1e6) break;
                vm.prank(market, market);
                router.swapExactTokensForTokens(amount, 0, zeroForOne, pools[i], "", market, vm.getBlockTimestamp() + 1);
            }
        }
        // Matched pairs of ordinary-sized trades, a minute apart: the record catches up with spot and
        // the hook's picture of normal flow is not dragged toward dust.
        for (uint256 i = 0; i < 12; i++) {
            _nextBlock(60);
            _trade(0, i % 2 == 0, 5e17);
        }
    }

    /// @dev Swap an exact input as `who` (who is also tx.origin, the identity the hook keys on).
    function _swapFor(address who, uint256 pool, bool zeroForOne, uint256 amountIn) internal returns (uint256 out) {
        vm.prank(who, who);
        BalanceDelta d = router.swapExactTokensForTokens(amountIn, 0, zeroForOne, pools[pool], "", who, vm.getBlockTimestamp() + 1);
        int128 o = zeroForOne ? d.amount1() : d.amount0();
        out = uint256(uint128(o > 0 ? o : -o));
    }

    function _nextBlock(uint256 secondsLater) internal {
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + secondsLater);
    }

    function _enrolled() internal view returns (uint32[2] memory periods, int128[2] memory scores, bool[2] memory enrolled) {
        for (uint256 i = 0; i < 2; i++) {
            (,, int128 score,, uint32 p, bool e) = registry.records(address(i == 0 ? tight : wide));
            periods[i] = p;
            scores[i] = score;
            enrolled[i] = e;
        }
    }

    function _base(address v) internal view returns (uint128 base) {
        (, base,,,,) = registry.records(v);
    }
}
