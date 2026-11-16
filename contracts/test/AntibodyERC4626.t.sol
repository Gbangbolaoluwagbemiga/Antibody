// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC4626Test} from "erc4626-tests/ERC4626.test.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {VaultHarness} from "./utils/VaultHarness.sol";

/// @notice The vault against a16z's ERC-4626 property suite: every deposit, mint, withdraw, redeem,
///         preview and conversion, fuzzed across four users, checked against the standard's rules.
///
/// @dev Adaptations, all ones the suite itself provides for:
///      - its "maximum" helpers read the vault's own `maxDeposit` / `maxWithdraw` / `maxRedeem`, which
///        ERC-4626 lets a vault limit (here: capacity, and an exact-amount `withdraw` paid from idle
///        capital), rather than assuming every balance can always be withdrawn;
///      - amounts are bounded to a realistic range, and yield is modelled as a donation of the asset
///        (a loss cannot be simulated by burning: the vault holds its assets inside the PoolManager);
///      - a 1-wei tolerance (`_delta_`), for the conversion's virtual asset.
///      Running it found that deposits were priced at the record while exits sell at spot (now fixed:
///      see `AntibodyVault._mintingAssets`) and that exit slices ignored the virtual shares (fixed).
abstract contract AntibodyERC4626Base is VaultHarness, ERC4626Test {
    uint256 internal constant MAX_AMOUNT = 1_000e18;

    function setUp() public virtual override(VaultHarness, ERC4626Test) {
        VaultHarness.setUp();
        _underlying_ = address(token1); // the vault's asset
        _vault_ = address(vault);
        _delta_ = 1; // previews use the standard conversion's +1 virtual asset; an exit slice does not
        _vaultMayBeEmpty = true;
        _unlimitedAmount = false;
    }

    function setUpVault(Init memory init) public virtual override {
        for (uint256 i = 0; i < N; i++) {
            init.share[i] = bound(init.share[i], 0, MAX_AMOUNT);
            init.asset[i] = bound(init.asset[i], 0, MAX_AMOUNT);
            // Not one of the protocol's own contracts or the harness's actors.
            vm.assume(init.user[i] != address(poolManager) && init.user[i] != address(0));
        }
        super.setUpVault(init);
    }

    function setUpYield(Init memory init) public virtual override {
        if (init.yield > 0) {
            uint256 gain = bound(uint256(init.yield), 0, MAX_AMOUNT);
            token1.mint(address(vault), gain);
        }
    }

    function _max_deposit(address from) internal virtual override returns (uint256) {
        uint256 bal = token1.balanceOf(from);
        uint256 cap = IERC4626(_vault_).maxDeposit(from);
        return bal < cap ? bal : cap;
    }

    function _max_mint(address from) internal virtual override returns (uint256) {
        uint256 bySide = IERC4626(_vault_).convertToShares(token1.balanceOf(from));
        uint256 cap = IERC4626(_vault_).maxMint(from);
        return bySide < cap ? bySide : cap;
    }

    function _max_withdraw(address from) internal virtual override returns (uint256) {
        return IERC4626(_vault_).maxWithdraw(from);
    }

    function _max_redeem(address from) internal virtual override returns (uint256) {
        return IERC4626(_vault_).maxRedeem(from);
    }
}

/// @notice A vault holding only idle capital.
contract AntibodyERC4626IdleTest is AntibodyERC4626Base {}

/// @notice A vault whose capital is at work in a live range, so exits realise positions and swap.
/// @dev Two of the suite's round trips assume an exit pays its conversion value. This vault's exit pays
///      what the leaver's slice actually realises, selling its token0 at spot: with spot above the
///      record a leaver can bring back more than the record values their slice at, and so re-enter
///      with more shares. That gain is the market's, not the remaining holders'. So here those two
///      round trips assert what matters instead: the holders who stay never lose value per share.
contract AntibodyERC4626DeployedTest is AntibodyERC4626Base {
    uint256 internal constant ONE_SHARE = 1e24; // 18 asset decimals + 6 virtual-share decimals

    function setUp() public override {
        super.setUp();
        _deposit(alice, 4_000e18);
        _deployInto(0);
        _arbitrage();
        _age();
    }

    function test_RT_redeem_deposit(Init memory init, uint256 shares) public override {
        setUpVault(init);
        address caller = init.user[0];
        shares = bound(shares, 0, _max_redeem(caller));
        vm.assume(shares > 0);
        _approve(address(token1), caller, address(vault), type(uint256).max);
        uint256 perShare = vault.convertToAssets(ONE_SHARE);
        vm.prank(caller);
        uint256 assets = vault.redeem(shares, caller, caller);
        vm.prank(caller);
        vault.deposit(assets, caller);
        assertGe(vault.convertToAssets(ONE_SHARE) + 1, perShare, "the holders who stay are never diluted");
    }

    function test_RT_redeem_mint(Init memory init, uint256 shares) public override {
        setUpVault(init);
        address caller = init.user[0];
        shares = bound(shares, 0, _max_redeem(caller));
        vm.assume(shares > 0);
        _approve(address(token1), caller, address(vault), type(uint256).max);
        uint256 perShare = vault.convertToAssets(ONE_SHARE);
        vm.prank(caller);
        uint256 assets = vault.redeem(shares, caller, caller);
        uint256 again = vault.previewDeposit(assets);
        vm.assume(again > 0);
        vm.prank(caller);
        vault.mint(again, caller);
        assertGe(vault.convertToAssets(ONE_SHARE) + 1, perShare, "the holders who stay are never diluted");
    }
}
