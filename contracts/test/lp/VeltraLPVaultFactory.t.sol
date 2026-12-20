// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IClPool} from "../../src/lp/IClPool.sol";
import {VeltraLPVault} from "../../src/lp/VeltraLPVault.sol";
import {VeltraLPVaultFactory} from "../../src/lp/VeltraLPVaultFactory.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockClPool} from "../mocks/MockClPool.sol";
import {MockWrappedNative} from "../mocks/MockWrappedNative.sol";

contract VeltraLPVaultFactoryTest is Test {
    event VaultCreated(address indexed owner, address indexed vault, VeltraLPVault.Params params);
    event BetaCapSet(uint256 capStable);
    event DefaultOperatorSet(address indexed operator);
    event AdminTransferStarted(address indexed from, address indexed to);
    event AdminTransferred(address indexed from, address indexed to);

    uint256 internal constant T0 = 1_750_000_000;
    uint256 internal constant BETA_CAP = 1000e6;
    uint256 internal constant SEPOLIA = 11_155_111;
    uint256 internal constant ROBINHOOD_CHAIN = 4663;
    /// @dev The chain Veltra used before Robinhood Chain.
    uint256 internal constant ELYSIUM = 99_901;

    address internal admin = makeAddr("admin");
    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal stranger = makeAddr("stranger");

    MockERC20 internal usdg;
    MockWrappedNative internal weth;
    MockClPool internal pool;
    VeltraLPVaultFactory internal factory;

    function setUp() public {
        vm.warp(T0);
        usdg = new MockERC20("Mock USDG", "mUSDG", 6);
        weth = new MockWrappedNative();
        pool = new MockClPool(address(usdg), address(weth), 50, 400);
        pool.setPrice(239_400);
        factory = _deploy(_config());
    }

    function _config() internal view returns (VeltraLPVaultFactory.Config memory cfg) {
        cfg = VeltraLPVaultFactory.Config({
            pool: address(pool),
            wrappedNative: address(weth),
            stable: address(usdg),
            defaultOperator: operator,
            betaCapStable: BETA_CAP,
            twapWindow: 1800,
            extraTestnetChainIds: new uint256[](0)
        });
    }

    function _deploy(VeltraLPVaultFactory.Config memory cfg) internal returns (VeltraLPVaultFactory) {
        vm.prank(admin);
        return new VeltraLPVaultFactory(cfg);
    }

    function _params() internal pure returns (VeltraLPVault.Params memory) {
        return VeltraLPVault.Params({
            minWidth: 100, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: 150, maxDailyLossBps: 200
        });
    }

    function _ids(uint256 a) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = a;
    }

    // ------------------------------------------------------------------------------------------------- deployment

    function test_Deploy_StoresConfig() public view {
        assertEq(factory.admin(), admin);
        assertEq(factory.pool(), address(pool));
        assertEq(factory.wrappedNative(), address(weth));
        assertEq(factory.stable(), address(usdg));
        assertEq(factory.defaultOperator(), operator);
        assertEq(factory.betaCapStable(), BETA_CAP);
        assertEq(factory.twapWindow(), 1800);
        assertEq(factory.vaultCount(), 0);
        assertTrue(factory.MAINNET_BETA_ONLY());
    }

    function test_Deploy_EmitsAdminCapOperator() public {
        VeltraLPVaultFactory.Config memory cfg = _config();
        vm.expectEmit();
        emit AdminTransferred(address(0), admin);
        vm.expectEmit();
        emit BetaCapSet(BETA_CAP);
        vm.expectEmit();
        emit DefaultOperatorSet(operator);
        _deploy(cfg);
    }

    function test_RevertWhen_StableNotInPool() public {
        VeltraLPVaultFactory.Config memory cfg = _config();
        address other = address(new MockERC20("Other", "OTH", 6));
        cfg.stable = other;
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.StableNotInPool.selector, other));
        _deploy(cfg);
    }

    function test_StableMayBeToken1() public {
        MockClPool flipped = new MockClPool(address(weth), address(usdg), 50, 400);
        flipped.setPrice(-239_400);
        VeltraLPVaultFactory.Config memory cfg = _config();
        cfg.pool = address(flipped);
        VeltraLPVaultFactory f = _deploy(cfg);
        vm.prank(owner);
        VeltraLPVault v = VeltraLPVault(payable(f.createVault(_params())));
        assertFalse(v.stableIsToken0());
    }

    function test_RevertWhen_BadConfig() public {
        VeltraLPVaultFactory.Config memory cfg = _config();
        cfg.twapWindow = 299;
        vm.expectRevert(VeltraLPVaultFactory.BadConfig.selector);
        _deploy(cfg);

        cfg = _config();
        cfg.pool = makeAddr("not-a-contract");
        vm.expectRevert(VeltraLPVaultFactory.BadConfig.selector);
        _deploy(cfg);

        cfg = _config();
        cfg.wrappedNative = address(0);
        vm.expectRevert(VeltraLPVaultFactory.BadConfig.selector);
        _deploy(cfg);

        cfg = _config();
        cfg.wrappedNative = makeAddr("not-a-contract");
        vm.expectRevert(VeltraLPVaultFactory.BadConfig.selector);
        _deploy(cfg);

        // a pool that names a token without code
        address empty = makeAddr("empty token");
        MockClPool odd = new MockClPool(empty, address(weth), 50, 400);
        cfg = _config();
        cfg.pool = address(odd);
        cfg.stable = empty;
        vm.expectRevert(VeltraLPVaultFactory.BadConfig.selector);
        _deploy(cfg);

        cfg = _config();
        cfg.twapWindow = 300; // the floor itself is fine
        _deploy(cfg);
    }

    function test_RevertWhen_PoolHasNoOracle() public {
        pool.setObserveReverts(true);
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.OracleUnavailable.selector, address(pool)));
        _deploy(_config());
    }

    function test_RevertWhen_PoolHistoryTooShort() public {
        // an observation older than the window does not exist yet
        pool.setHistoryStart(block.timestamp);
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.OracleUnavailable.selector, address(pool)));
        _deploy(_config());
    }

    // ------------------------------------------------------------------------------------------------ chain guard

    function test_RevertWhen_OtherMainnet() public {
        uint256[4] memory ids = [uint256(1), 999, 8453, ELYSIUM];
        for (uint256 i; i < ids.length; ++i) {
            VeltraLPVaultFactory.Config memory cfg = _config();
            vm.chainId(ids[i]);
            vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.MainnetDisabled.selector, ids[i]));
            _deploy(cfg);
            cfg.extraTestnetChainIds = _ids(ids[i]);
            vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.MainnetDisabled.selector, ids[i]));
            _deploy(cfg);
        }
    }

    function test_RevertWhen_UnlistedChain() public {
        vm.chainId(SEPOLIA);
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.MainnetDisabled.selector, SEPOLIA));
        _deploy(_config());
    }

    function test_ListedTestnetDeploys() public {
        VeltraLPVaultFactory.Config memory cfg = _config();
        cfg.extraTestnetChainIds = _ids(SEPOLIA);
        vm.chainId(SEPOLIA);
        assertEq(_deploy(cfg).admin(), admin);
    }

    function test_DeploysOnRobinhoodChainWithBetaCap() public {
        vm.chainId(ROBINHOOD_CHAIN);
        VeltraLPVaultFactory f = _deploy(_config());
        assertEq(f.betaCapStable(), 1000e6);
        assertEq(f.BETA_MAX_CAP_STABLE(), 1000e6);
        assertEq(f.CHAIN_ID(), ROBINHOOD_CHAIN);
        assertFalse(f.isKnownMainnet(ROBINHOOD_CHAIN));
        assertTrue(f.isKnownMainnet(ELYSIUM));
    }

    /// @dev Listing Robinhood Chain as a "testnet" must not lift its cap, at deploy or in the setter.
    function test_RobinhoodChainListedAsTestnetKeepsTheCap() public {
        VeltraLPVaultFactory.Config memory cfg = _config();
        cfg.extraTestnetChainIds = _ids(ROBINHOOD_CHAIN);
        cfg.betaCapStable = 1000e6 + 1;
        vm.chainId(ROBINHOOD_CHAIN);
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.CapAboveBeta.selector, 1000e6 + 1));
        _deploy(cfg);

        cfg.betaCapStable = 1000e6;
        VeltraLPVaultFactory f = _deploy(cfg);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.CapAboveBeta.selector, 1000e6 + 1));
        f.setBetaCap(1000e6 + 1);
    }

    function test_RevertWhen_CapAboveBetaOnRobinhoodChain() public {
        VeltraLPVaultFactory.Config memory cfg = _config();
        cfg.betaCapStable = 1000e6 + 1;
        vm.chainId(ROBINHOOD_CHAIN);
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.CapAboveBeta.selector, 1000e6 + 1));
        _deploy(cfg);
        // the same cap is fine on anvil
        vm.chainId(31_337);
        assertEq(_deploy(cfg).betaCapStable(), 1000e6 + 1);
    }

    function test_RevertWhen_SetBetaCapAboveBetaOnRobinhoodChain() public {
        vm.chainId(ROBINHOOD_CHAIN);
        VeltraLPVaultFactory f = _deploy(_config());
        vm.prank(admin);
        f.setBetaCap(1);
        vm.prank(admin);
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.CapAboveBeta.selector, 1000e6 + 1));
        f.setBetaCap(1000e6 + 1);
    }

    // ------------------------------------------------------------------------------------------------ createVault

    function test_CreateOnePerOwner() public {
        vm.prank(owner);
        vm.expectEmit(true, false, false, false);
        emit VaultCreated(owner, address(0), _params());
        address v = factory.createVault(_params());

        assertEq(factory.vaultOf(owner), v);
        assertEq(factory.vaultCount(), 1);
        VeltraLPVault vault = VeltraLPVault(payable(v));
        assertEq(vault.owner(), owner);
        assertEq(vault.operator(), operator);
        assertEq(vault.factory(), address(factory));
        assertEq(address(vault.pool()), address(pool));
        assertEq(vault.wrappedNative(), address(weth));
        assertEq(vault.twapWindow(), 1800);
        assertTrue(vault.stableIsToken0());
        (uint24 minW, uint24 maxW, uint32 minI, uint24 maxDev, uint16 maxLoss) = vault.params();
        assertEq(minW, 100);
        assertEq(maxW, 20_000);
        assertEq(minI, 3600);
        assertEq(maxDev, 150);
        assertEq(maxLoss, 200);

        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(VeltraLPVaultFactory.AlreadyHasVault.selector, v));
        factory.createVault(_params());

        vm.prank(stranger);
        address v2 = factory.createVault(_params());
        assertTrue(v2 != v);
        assertEq(VeltraLPVault(payable(v2)).owner(), stranger);
    }

    /// T8 minor 5: the factory embeds the vault's creation code, so a growing vault can make the factory
    ///      undeployable (EIP-170: at most 24,576 bytes of runtime code). Fail here, not at the owner's deploy.
    function test_FactoryAndVaultFitTheCodeSizeLimit() public {
        vm.prank(owner);
        address v = factory.createVault(_params());
        assertLe(address(factory).code.length, 24_576, "factory runtime code is over the EIP-170 limit");
        assertLe(v.code.length, 24_576, "vault runtime code is over the EIP-170 limit");
    }

    function test_CreateVault_Selector() public pure {
        // the API encodes createVault((uint24,uint24,uint32,uint24,uint16))
        assertEq(
            VeltraLPVaultFactory.createVault.selector,
            bytes4(keccak256("createVault((uint24,uint24,uint32,uint24,uint16))"))
        );
    }

    function test_RevertWhen_BadParams() public {
        VeltraLPVault.Params memory p = _params();
        p.maxDailyLossBps = 0;
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.BadParams.selector);
        factory.createVault(p);

        p = _params();
        p.minWidth = 75; // off the 50-tick grid
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.BadParams.selector);
        factory.createVault(p);

        p = _params();
        p.minInterval = 60; // below the 15 minute floor
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.BadParams.selector);
        factory.createVault(p);

        // a failed create leaves no vault behind
        assertEq(factory.vaultOf(owner), address(0));
        assertEq(factory.vaultCount(), 0);
    }

    // ------------------------------------------------------------------------------------------------------ admin

    function test_TwoStepAdmin() public {
        address next = makeAddr("next-admin");
        vm.prank(stranger);
        vm.expectRevert(VeltraLPVaultFactory.NotAdmin.selector);
        factory.transferAdmin(next);

        vm.prank(admin);
        vm.expectEmit();
        emit AdminTransferStarted(admin, next);
        factory.transferAdmin(next);
        assertEq(factory.admin(), admin); // not yet
        assertEq(factory.pendingAdmin(), next);

        vm.prank(stranger);
        vm.expectRevert(VeltraLPVaultFactory.NotPendingAdmin.selector);
        factory.acceptAdmin();

        vm.prank(next);
        vm.expectEmit();
        emit AdminTransferred(admin, next);
        factory.acceptAdmin();
        assertEq(factory.admin(), next);
        assertEq(factory.pendingAdmin(), address(0));

        vm.prank(admin);
        vm.expectRevert(VeltraLPVaultFactory.NotAdmin.selector);
        factory.setBetaCap(1);
        vm.prank(next);
        factory.setBetaCap(1);

        // a pending transfer can be cancelled
        vm.prank(next);
        factory.transferAdmin(stranger);
        vm.prank(next);
        factory.transferAdmin(address(0));
        vm.prank(stranger);
        vm.expectRevert(VeltraLPVaultFactory.NotPendingAdmin.selector);
        factory.acceptAdmin();
    }

    function test_OnlyAdminSetsCapAndOperator() public {
        vm.startPrank(stranger);
        vm.expectRevert(VeltraLPVaultFactory.NotAdmin.selector);
        factory.setBetaCap(5);
        vm.expectRevert(VeltraLPVaultFactory.NotAdmin.selector);
        factory.setDefaultOperator(stranger);
        vm.stopPrank();
    }

    function test_DefaultOperatorAffectsNewVaultsOnly() public {
        vm.prank(owner);
        VeltraLPVault first = VeltraLPVault(payable(factory.createVault(_params())));
        address next = makeAddr("next-operator");
        vm.prank(admin);
        vm.expectEmit();
        emit DefaultOperatorSet(next);
        factory.setDefaultOperator(next);
        vm.prank(stranger);
        VeltraLPVault second = VeltraLPVault(payable(factory.createVault(_params())));
        assertEq(first.operator(), operator);
        assertEq(second.operator(), next);
    }

    function test_VaultsPaging() public {
        address[] memory made = new address[](5);
        for (uint256 i; i < 5; ++i) {
            vm.prank(makeAddr(string.concat("owner", vm.toString(i))));
            made[i] = factory.createVault(_params());
        }
        assertEq(factory.vaultCount(), 5);

        address[] memory page = factory.vaults(0, 2);
        assertEq(page.length, 2);
        assertEq(page[0], made[0]);
        assertEq(page[1], made[1]);

        page = factory.vaults(3, 10); // clamped at the end
        assertEq(page.length, 2);
        assertEq(page[0], made[3]);
        assertEq(page[1], made[4]);

        assertEq(factory.vaults(5, 1).length, 0);
        assertEq(factory.vaults(99, 1).length, 0);
        assertEq(factory.vaults(0, 0).length, 0);
        assertEq(factory.vaults(0, type(uint256).max).length, 5); // no overflow on a huge count
    }

    function test_BetaCapReadLiveByVaults() public {
        vm.prank(owner);
        VeltraLPVault vault = VeltraLPVault(payable(factory.createVault(_params())));
        usdg.mint(owner, 500e6);
        vm.startPrank(owner);
        usdg.approve(address(vault), type(uint256).max);
        vault.deposit(500e6, 0);
        vm.stopPrank();
        assertEq(usdg.balanceOf(address(vault)), 500e6);

        // the admin lowers the cap: the next deposit that leaves the vault above it reverts
        vm.prank(admin);
        factory.setBetaCap(600e6);
        usdg.mint(owner, 200e6);
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        vault.deposit(200e6, 0);

        // raising it lets the same deposit through
        vm.prank(admin);
        factory.setBetaCap(800e6);
        vm.prank(owner);
        vault.deposit(200e6, 0);
        assertEq(usdg.balanceOf(address(vault)), 700e6);

        // the owner can always take everything out, whatever the cap
        vm.prank(admin);
        factory.setBetaCap(0);
        vm.prank(owner);
        vault.withdraw(address(usdg), 700e6, owner);
        assertEq(usdg.balanceOf(owner), 700e6);
    }
}
