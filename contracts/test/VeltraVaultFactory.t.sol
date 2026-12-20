// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {VeltraFixture} from "./VeltraFixture.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceFeed} from "./mocks/MockPriceFeed.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";

contract VeltraVaultFactoryTest is VeltraFixture {
    event VaultCreated(address indexed owner, address indexed vault);
    event BetaCapSet(uint256 capUsd);
    event DefaultOperatorSet(address indexed operator);
    event AdminTransferStarted(address indexed from, address indexed to);
    event AdminTransferred(address indexed from, address indexed to);
    event TokenListed(address indexed token, address feed, uint32 maxStaleness, uint256 fixedPriceUsd);
    event AdapterListed(address indexed adapter);

    uint256 internal constant SEPOLIA = 11_155_111;
    uint256 internal constant ROBINHOOD_CHAIN = 4663;
    /// @dev The chain Veltra used before Robinhood Chain.
    uint256 internal constant ELYSIUM = 99_901;

    // ------------------------------------------------------------------------------------------------- deployment

    function test_Deploy_StoresConfigAndEmits() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        vm.expectEmit();
        emit TokenListed(address(usdg), address(0), 0, 1e18);
        vm.expectEmit();
        emit TokenListed(address(weth), address(wethFeed), STALENESS, 0);
        vm.expectEmit();
        emit TokenListed(address(wbtc), address(wbtcFeed), STALENESS, 0);
        vm.expectEmit();
        emit AdapterListed(address(adapter));
        vm.expectEmit();
        emit AdminTransferred(address(0), admin);
        vm.expectEmit();
        emit BetaCapSet(BETA_CAP);
        vm.expectEmit();
        emit DefaultOperatorSet(operator);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));

        assertEq(f.admin(), admin);
        assertEq(f.betaCapUsd(), BETA_CAP);
        assertEq(f.defaultOperator(), operator);
        assertEq(f.defaultSlippageBps(), SLIPPAGE_BPS);
        assertEq(f.defaultDailyLimitUsd(), DAILY_LIMIT);
        assertEq(f.tokens().length, 3);
        assertEq(f.tokens()[0], address(usdg));
        assertEq(f.adapters()[0], address(adapter));
        assertTrue(f.isListedToken(address(wbtc)));
        assertTrue(f.isListedAdapter(address(adapter)));
        VeltraVault.TokenConfig[] memory configs = f.tokenConfigs();
        assertEq(configs[0].tokenDecimals, 6);
        assertEq(configs[0].fixedPriceUsd, 1e18);
        assertEq(configs[2].tokenDecimals, 8);
        assertEq(configs[2].feedDecimals, 8);
        assertTrue(f.MAINNET_BETA_ONLY());
    }

    // ------------------------------------------------------------------------------------------------ createVault

    function test_CreateVaultWithOperator_Selector() public pure {
        assertEq(VeltraVaultFactory.createVaultWithOperator.selector, bytes4(0x2404e6ad));
    }

    function test_CreateVaultWithOperator() public {
        address custom = makeAddr("custom-operator");
        address caller = makeAddr("caller");
        vm.prank(caller);
        vm.expectEmit(true, false, false, false);
        emit VaultCreated(caller, address(0));
        address v = factory.createVaultWithOperator(custom);
        assertEq(factory.vaultOf(caller), v);
        assertEq(factory.allVaults(factory.vaultCount() - 1), v);
        assertEq(VeltraVault(v).owner(), caller);
        assertEq(VeltraVault(v).operator(), custom);
        assertEq(factory.defaultOperator(), operator); // the default is untouched
    }

    function test_RevertWhen_SecondVaultWithOperator() public {
        // `owner` already has a vault from setUp.
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.AlreadyHasVault.selector, address(vault)));
        factory.createVaultWithOperator(makeAddr("other"));

        address caller = makeAddr("caller");
        vm.startPrank(caller);
        address v = factory.createVaultWithOperator(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.AlreadyHasVault.selector, v));
        factory.createVaultWithOperator(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.AlreadyHasVault.selector, v));
        factory.createVault();
        vm.stopPrank();
    }

    function test_CreateVault_OncePerOwner() public {
        assertEq(factory.vaultOf(owner), address(vault));
        assertEq(factory.vaultCount(), 1);
        assertEq(factory.allVaults(0), address(vault));

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.AlreadyHasVault.selector, address(vault)));
        factory.createVault();
    }

    function test_CreateVault_EmitsAndIsOwnedByCaller() public {
        address expected = vm.computeCreateAddress(address(factory), vm.getNonce(address(factory)));
        vm.expectEmit(address(factory));
        emit VaultCreated(stranger, expected);
        vm.prank(stranger);
        VeltraVault v = VeltraVault(factory.createVault());

        assertEq(address(v), expected);
        assertEq(v.owner(), stranger);
        assertEq(v.factory(), address(factory));
        assertTrue(address(v) != address(vault));
        assertEq(factory.vaultCount(), 2);
    }

    function test_SetDefaultOperator_AffectsNewVaultsOnly() public {
        address next = makeAddr("nextOperator");
        vm.expectEmit(address(factory));
        emit DefaultOperatorSet(next);
        vm.prank(admin);
        factory.setDefaultOperator(next);

        vm.prank(stranger);
        VeltraVault v = VeltraVault(factory.createVault());
        assertEq(v.operator(), next);
        assertEq(vault.operator(), operator);
    }

    // ------------------------------------------------------------------------------------------------------ admin

    function test_RevertWhen_AdminFunctionsCalledByOthers() public {
        vm.startPrank(stranger);
        vm.expectRevert(VeltraVaultFactory.NotAdmin.selector);
        factory.setBetaCap(1);
        vm.expectRevert(VeltraVaultFactory.NotAdmin.selector);
        factory.setDefaultOperator(stranger);
        vm.expectRevert(VeltraVaultFactory.NotAdmin.selector);
        factory.transferAdmin(stranger);
        vm.stopPrank();
    }

    function test_SetBetaCap() public {
        vm.expectEmit(address(factory));
        emit BetaCapSet(123e18);
        vm.prank(admin);
        factory.setBetaCap(123e18);
        assertEq(factory.betaCapUsd(), 123e18);
    }

    function test_TwoStepAdminTransfer() public {
        address next = makeAddr("nextAdmin");
        vm.expectEmit(address(factory));
        emit AdminTransferStarted(admin, next);
        vm.prank(admin);
        factory.transferAdmin(next);
        assertEq(factory.admin(), admin); // nothing changes until accepted
        assertEq(factory.pendingAdmin(), next);

        vm.prank(stranger);
        vm.expectRevert(VeltraVaultFactory.NotPendingAdmin.selector);
        factory.acceptAdmin();

        vm.expectEmit(address(factory));
        emit AdminTransferred(admin, next);
        vm.prank(next);
        factory.acceptAdmin();
        assertEq(factory.admin(), next);
        assertEq(factory.pendingAdmin(), address(0));

        vm.prank(admin);
        vm.expectRevert(VeltraVaultFactory.NotAdmin.selector);
        factory.setBetaCap(1);
    }

    function test_TransferAdminToZeroCancels() public {
        vm.startPrank(admin);
        factory.transferAdmin(stranger);
        factory.transferAdmin(address(0));
        vm.stopPrank();
        vm.prank(stranger);
        vm.expectRevert(VeltraVaultFactory.NotPendingAdmin.selector);
        factory.acceptAdmin();
    }

    // ------------------------------------------------------------------- chain guard (MAINNET_BETA_ONLY)

    function test_ChainGuard_AllowsAnvil() public {
        assertEq(block.chainid, 31_337);
        _deployFactory(_defaultConfig(), new uint256[](0));
    }

    function test_RevertWhen_DeployedOnEthereumMainnet() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.MainnetDisabled.selector, 1));
        _deployFactory(cfg, new uint256[](0));
    }

    function test_RevertWhen_DeployedOnUnlistedChain() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        vm.chainId(SEPOLIA);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.MainnetDisabled.selector, SEPOLIA));
        _deployFactory(cfg, new uint256[](0));
    }

    function test_ChainGuard_AllowsListedTestnet() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        vm.chainId(SEPOLIA);
        _deployFactory(cfg, _ids(SEPOLIA));
    }

    function test_RevertWhen_MainnetIdPassedAsTestnet() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        // Listing a mainnet id is rejected even when deploying on anvil...
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.MainnetDisabled.selector, 1));
        _deployFactory(cfg, _ids(1));

        // ...and on that mainnet itself (HyperEVM).
        vm.chainId(999);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.MainnetDisabled.selector, 999));
        _deployFactory(cfg, _ids(999));
    }

    function test_RevertWhen_OtherMainnet() public {
        uint256[4] memory ids = [uint256(1), 999, 8453, ELYSIUM];
        for (uint256 i; i < ids.length; ++i) {
            VeltraVaultFactory.Config memory cfg = _defaultConfig();
            cfg.betaCapUsd = 1000e18;
            vm.chainId(ids[i]);
            vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.MainnetDisabled.selector, ids[i]));
            _deployFactory(cfg, new uint256[](0));
            vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.MainnetDisabled.selector, ids[i]));
            _deployFactory(cfg, _ids(ids[i]));
        }
    }

    function test_DeploysOnRobinhoodChainWithBetaCap() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.betaCapUsd = 1000e18;
        vm.chainId(ROBINHOOD_CHAIN);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        assertEq(f.betaCapUsd(), 1000e18);
        assertEq(f.CHAIN_ID(), ROBINHOOD_CHAIN);
        assertEq(f.BETA_MAX_CAP_USD(), 1000e18);
        // Passing the id as an extra testnet changes nothing.
        _deployFactory(cfg, _ids(ROBINHOOD_CHAIN));
        // A smaller cap, and zero, are fine.
        cfg.betaCapUsd = 0;
        _deployFactory(cfg, new uint256[](0));
    }

    function test_RevertWhen_CapAboveBetaOnRobinhoodChain() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.betaCapUsd = 1000e18 + 1;
        vm.chainId(ROBINHOOD_CHAIN);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.CapAboveBeta.selector, 1000e18 + 1));
        _deployFactory(cfg, new uint256[](0));
        // BETA_CAP (10,000e18) from the fixture is also refused.
        cfg.betaCapUsd = BETA_CAP;
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.CapAboveBeta.selector, BETA_CAP));
        _deployFactory(cfg, new uint256[](0));
    }

    /// @dev Listing Robinhood Chain as a "testnet" must not lift its cap, at deploy or in the setter.
    function test_RobinhoodChainListedAsTestnetKeepsTheCap() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.betaCapUsd = 1000e18 + 1;
        vm.chainId(ROBINHOOD_CHAIN);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.CapAboveBeta.selector, 1000e18 + 1));
        _deployFactory(cfg, _ids(ROBINHOOD_CHAIN));

        cfg.betaCapUsd = 1000e18;
        VeltraVaultFactory f = _deployFactory(cfg, _ids(ROBINHOOD_CHAIN));
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.CapAboveBeta.selector, 1000e18 + 1));
        f.setBetaCap(1000e18 + 1);
    }

    function test_RevertWhen_SetBetaCapAboveBetaOnRobinhoodChain() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.betaCapUsd = 1000e18;
        vm.chainId(ROBINHOOD_CHAIN);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(admin);
        f.setBetaCap(1000e18);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.CapAboveBeta.selector, 1000e18 + 1));
        f.setBetaCap(1000e18 + 1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.CapAboveBeta.selector, type(uint256).max));
        f.setBetaCap(type(uint256).max);
        assertEq(f.betaCapUsd(), 1000e18);
    }

    function test_SetBetaCapAnyValueOnAnvil() public {
        vm.prank(admin);
        factory.setBetaCap(type(uint256).max);
        assertEq(factory.betaCapUsd(), type(uint256).max);
    }

    function test_IsKnownMainnet() public view {
        uint256[6] memory mainnets = [uint256(1), 10, 8453, 42_161, 999, ELYSIUM];
        for (uint256 i; i < mainnets.length; ++i) {
            assertTrue(factory.isKnownMainnet(mainnets[i]));
        }
        assertFalse(factory.isKnownMainnet(ROBINHOOD_CHAIN));
        assertFalse(factory.isKnownMainnet(31_337));
        assertFalse(factory.isKnownMainnet(SEPOLIA));
    }

    // ---------------------------------------------------------------------------------------- config validation

    function test_RevertWhen_TooManyTokens() public {
        VeltraVaultFactory.Config memory cfg = _configWithTokens(20); // 20 + stable = 21
        vm.expectRevert(VeltraVault.TooManyTokens.selector);
        _deployFactory(cfg, new uint256[](0));

        cfg = _configWithTokens(19); // 19 + stable = 20, the limit
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(owner);
        f.createVault();
    }

    function test_RevertWhen_BadDefaultLimits() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.defaultSlippageBps = 0;
        vm.expectRevert(VeltraVault.BadLimits.selector);
        _deployFactory(cfg, new uint256[](0));

        cfg.defaultSlippageBps = 501;
        vm.expectRevert(VeltraVault.BadLimits.selector);
        _deployFactory(cfg, new uint256[](0));

        cfg.defaultSlippageBps = 100;
        cfg.defaultDailyLimitUsd = 1e30 + 1;
        vm.expectRevert(VeltraVault.BadLimits.selector);
        _deployFactory(cfg, new uint256[](0));
    }

    function test_RevertWhen_BadTokenConfig() public {
        MockERC20 bigDecimals = new MockERC20("Big", "BIG", 37);
        MockPriceFeed bigFeed = new MockPriceFeed(37, 1);
        VeltraVaultFactory.TokenInit[11] memory bad = [
            VeltraVaultFactory.TokenInit(address(0), address(wethFeed), STALENESS, 0), // zero token
            VeltraVaultFactory.TokenInit(stranger, address(wethFeed), STALENESS, 0), // token without code
            VeltraVaultFactory.TokenInit(address(usdg), address(wethFeed), STALENESS, 0), // duplicate of the stable
            VeltraVaultFactory.TokenInit(address(weth), address(0), 0, 0), // no price source
            VeltraVaultFactory.TokenInit(address(weth), address(0), STALENESS, 1e18), // fixed price with staleness
            VeltraVaultFactory.TokenInit(address(weth), address(wethFeed), 0, 0), // feed without staleness
            VeltraVaultFactory.TokenInit(address(weth), address(wethFeed), 2 days + 1, 0), // staleness too long
            VeltraVaultFactory.TokenInit(address(weth), address(wethFeed), STALENESS, 1e18), // feed and fixed price
            VeltraVaultFactory.TokenInit(address(weth), stranger, STALENESS, 0), // feed without code
            VeltraVaultFactory.TokenInit(address(bigDecimals), address(wethFeed), STALENESS, 0), // token decimals > 36
            VeltraVaultFactory.TokenInit(address(weth), address(bigFeed), STALENESS, 0) // feed decimals > 36
        ];
        for (uint256 i; i < bad.length; ++i) {
            VeltraVaultFactory.Config memory cfg = _defaultConfig();
            cfg.tokens[0] = bad[i];
            vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.BadTokenConfig.selector, bad[i].token));
            _deployFactory(cfg, new uint256[](0));
        }
    }

    function test_RevertWhen_BadAdapters() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.adapters = new address[](0);
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.BadAdapter.selector, address(0)));
        _deployFactory(cfg, new uint256[](0));

        cfg.adapters = new address[](1); // zero address
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.BadAdapter.selector, address(0)));
        _deployFactory(cfg, new uint256[](0));

        cfg.adapters[0] = stranger; // no code
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.BadAdapter.selector, stranger));
        _deployFactory(cfg, new uint256[](0));

        cfg.adapters = new address[](2);
        cfg.adapters[0] = address(adapter);
        cfg.adapters[1] = address(adapter); // duplicate
        vm.expectRevert(abi.encodeWithSelector(VeltraVaultFactory.BadAdapter.selector, address(adapter)));
        _deployFactory(cfg, new uint256[](0));
    }

    function test_MultipleAdaptersAreCopiedToVaults() public {
        MockSwapAdapter second = new MockSwapAdapter();
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.adapters = new address[](2);
        cfg.adapters[0] = address(adapter);
        cfg.adapters[1] = address(second);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(owner);
        VeltraVault v = VeltraVault(f.createVault());
        assertTrue(v.adapterAllowed(address(second)));
        assertEq(v.adapters().length, 2);
    }

    // ---------------------------------------------------------------------------------------------------- helpers

    function _ids(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    function _configWithTokens(uint256 n) internal returns (VeltraVaultFactory.Config memory cfg) {
        cfg = _defaultConfig();
        cfg.tokens = new VeltraVaultFactory.TokenInit[](n);
        for (uint256 i; i < n; ++i) {
            cfg.tokens[i] =
                VeltraVaultFactory.TokenInit(address(new MockERC20("T", "T", 18)), address(wethFeed), STALENESS, 0);
        }
    }
}
