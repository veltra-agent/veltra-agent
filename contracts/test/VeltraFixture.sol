// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceFeed} from "./mocks/MockPriceFeed.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";

/// @notice Shared setup: a factory on anvil's chain id with a fixed-price stable (mUSDG, 6 decimals, $1) and two
///         market-feed tokens (mWETH 18 decimals at $3,000; mWBTC 8 decimals at $60,000), one honest mock adapter
///         at oracle rates, and one vault holding 5,000 mUSDG and 1 mWETH ($8,000).
abstract contract VeltraFixture is Test {
    /// @dev Hour-aligned start time (486111 * 3600), so bucket maths in the tests is easy to read.
    uint256 internal constant T0 = 1_749_999_600;
    uint32 internal constant STALENESS = 3600;
    uint16 internal constant SLIPPAGE_BPS = 100;
    uint256 internal constant DAILY_LIMIT = 1000e18;
    uint256 internal constant BETA_CAP = 10_000e18;
    bytes32 internal constant REASON = keccak256("decision-log#1");

    address internal admin = makeAddr("admin");
    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal stranger = makeAddr("stranger");

    MockERC20 internal usdg;
    MockERC20 internal weth;
    MockERC20 internal wbtc;
    MockPriceFeed internal wethFeed;
    MockPriceFeed internal wbtcFeed;
    MockSwapAdapter internal adapter;
    VeltraVaultFactory internal factory;
    VeltraVault internal vault;

    function setUp() public virtual {
        vm.warp(T0);
        usdg = new MockERC20("Mock USDG", "mUSDG", 6);
        weth = new MockERC20("Mock WETH", "mWETH", 18);
        wbtc = new MockERC20("Mock WBTC", "mWBTC", 8);
        wethFeed = new MockPriceFeed(8, 3000e8);
        wbtcFeed = new MockPriceFeed(8, 60_000e8);
        _refreshFeeds();

        adapter = new MockSwapAdapter();
        _setOracleRates(adapter);

        factory = _deployFactory(_defaultConfig(), new uint256[](0));
        vm.prank(owner);
        vault = VeltraVault(factory.createVault());

        usdg.mint(address(vault), 5000e6);
        weth.mint(address(vault), 1e18);
    }

    // ------------------------------------------------------------------------------------------------------ config

    function _defaultConfig() internal view returns (VeltraVaultFactory.Config memory cfg) {
        cfg.stable = VeltraVaultFactory.TokenInit(address(usdg), address(0), 0, 1e18);
        cfg.tokens = new VeltraVaultFactory.TokenInit[](2);
        cfg.tokens[0] = VeltraVaultFactory.TokenInit(address(weth), address(wethFeed), STALENESS, 0);
        cfg.tokens[1] = VeltraVaultFactory.TokenInit(address(wbtc), address(wbtcFeed), STALENESS, 0);
        cfg.adapters = new address[](1);
        cfg.adapters[0] = address(adapter);
        cfg.defaultOperator = operator;
        cfg.defaultSlippageBps = SLIPPAGE_BPS;
        cfg.defaultDailyLimitUsd = DAILY_LIMIT;
        cfg.betaCapUsd = BETA_CAP;
    }

    function _deployFactory(VeltraVaultFactory.Config memory cfg, uint256[] memory extraChainIds)
        internal
        returns (VeltraVaultFactory)
    {
        vm.prank(admin);
        return new VeltraVaultFactory(cfg, extraChainIds);
    }

    /// @dev Adapter rates equal to the oracle prices, in raw units (decimals included).
    function _setOracleRates(MockSwapAdapter a) internal {
        a.setRate(address(usdg), address(weth), 1e12, 3000); // 1e6 mUSDG -> 1e18 / 3000 mWETH
        a.setRate(address(weth), address(usdg), 3000, 1e12);
        a.setRate(address(usdg), address(wbtc), 100, 60_000); // 1e6 mUSDG -> 1e8 / 60000 mWBTC
        a.setRate(address(wbtc), address(usdg), 60_000, 100);
    }

    // ----------------------------------------------------------------------------------------------------- helpers

    function _swap(address tokenIn, address tokenOut, uint256 amountIn) internal returns (uint256) {
        vm.prank(operator);
        return vault.swap(address(adapter), tokenIn, tokenOut, amountIn, 0, REASON);
    }

    function _buyWeth(uint256 usdgAmount) internal returns (uint256) {
        return _swap(address(usdg), address(weth), usdgAmount);
    }

    /// @dev Moves time to `t` and re-stamps both feeds one second earlier (a fresh, trusted observation).
    function _warpTo(uint256 t) internal {
        vm.warp(t);
        _refreshFeeds();
    }

    function _refreshFeeds() internal {
        wethFeed.setRoundData(wethFeed.answer(), block.timestamp - 1);
        wbtcFeed.setRoundData(wbtcFeed.answer(), block.timestamp - 1);
    }

    function _err(bytes4 selector) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(selector);
    }
}
