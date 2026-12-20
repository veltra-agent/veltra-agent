// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceFeed} from "./mocks/MockPriceFeed.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";

/// @notice Acts as the vault's operator. Random buys, sells and waits. After every successful buy it re-adds, from
///         its own log, everything bought in the closed 24 h period ending now, and flags a violation if that ever
///         exceeds the daily limit. Sales do not consume the daily limit. The USD values are computed here,
///         independently of the vault.
contract DailyLimitHandler is Test {
    VeltraVault internal immutable vault;
    MockERC20 internal immutable usdg;
    MockERC20 internal immutable weth;
    MockPriceFeed internal immutable feed;
    address internal immutable adapter;
    uint256 internal immutable limit;

    uint256[] internal _times;
    uint256[] internal _values;
    bool public violated;
    uint256 public maxWindowSeen;
    uint256 public swaps;
    uint256 public rejected;

    constructor(VeltraVault vault_, MockERC20 usdg_, MockERC20 weth_, MockPriceFeed feed_, address adapter_) {
        vault = vault_;
        usdg = usdg_;
        weth = weth_;
        feed = feed_;
        adapter = adapter_;
        limit = vault_.dailyLimitUsd();
    }

    function buy(uint256 amount) external {
        amount = bound(amount, 1e6, 600e6);
        try vault.swap(adapter, address(usdg), address(weth), amount, 0, keccak256("inv")) {
            _record(amount * 1e12); // $1 per mUSDG
        } catch {
            ++rejected;
        }
    }

    function sell(uint256 amount) external {
        amount = bound(amount, 1e15, 0.2e18);
        uint256 beforeSpent = vault.spentInWindowUsd();
        // Sales do not consume the daily limit (may still revert only if the vault runs out of WETH).
        try vault.swap(adapter, address(weth), address(usdg), amount, 0, keccak256("inv")) {
            ++swaps;
            assertEq(vault.spentInWindowUsd(), beforeSpent, "sale must leave spentInWindowUsd unchanged");
        } catch {
            ++rejected;
        }
    }

    function wait(uint256 secondsAhead) external {
        secondsAhead = bound(secondsAhead, 1, 30 hours);
        vm.warp(block.timestamp + secondsAhead);
        feed.setRoundData(3000e8, block.timestamp - 1);
    }

    function _record(uint256 valueUsd) internal {
        ++swaps;
        _times.push(block.timestamp);
        _values.push(valueUsd);
        uint256 sum;
        for (uint256 i = _times.length; i > 0; --i) {
            // forge-lint: disable-next-line(block-timestamp)
            if (_times[i - 1] + 24 hours < block.timestamp) break;
            sum += _values[i - 1];
        }
        if (sum > maxWindowSeen) maxWindowSeen = sum;
        if (sum > limit) violated = true;
    }
}

/// @notice Invariant: no closed 24 h period ever sees more than `dailyLimitUsd` of buys (fix a).
contract VeltraVaultInvariantTest is Test {
    DailyLimitHandler internal handler;
    VeltraVault internal vault;

    function setUp() public {
        vm.warp(1_749_999_600);
        MockERC20 usdg = new MockERC20("Mock USDG", "mUSDG", 6);
        MockERC20 weth = new MockERC20("Mock WETH", "mWETH", 18);
        MockPriceFeed feed = new MockPriceFeed(8, 3000e8);
        feed.setUpdatedAt(block.timestamp - 1);
        MockSwapAdapter adapter = new MockSwapAdapter();
        adapter.setRate(address(usdg), address(weth), 1e12, 3000);
        adapter.setRate(address(weth), address(usdg), 3000, 1e12);

        VeltraVaultFactory.Config memory cfg;
        cfg.stable = VeltraVaultFactory.TokenInit(address(usdg), address(0), 0, 1e18);
        cfg.tokens = new VeltraVaultFactory.TokenInit[](1);
        cfg.tokens[0] = VeltraVaultFactory.TokenInit(address(weth), address(feed), 3600, 0);
        cfg.adapters = new address[](1);
        cfg.adapters[0] = address(adapter);
        cfg.defaultSlippageBps = 100;
        cfg.defaultDailyLimitUsd = 1000e18;
        cfg.betaCapUsd = type(uint256).max;
        VeltraVaultFactory factory = new VeltraVaultFactory(cfg, new uint256[](0));
        vault = VeltraVault(factory.createVault()); // this test contract is the owner

        handler = new DailyLimitHandler(vault, usdg, weth, feed, address(adapter));
        vault.setOperator(address(handler));
        usdg.mint(address(vault), 1_000_000e6);
        weth.mint(address(vault), 100e18);

        bytes4[] memory selectors = new bytes4[](3);
        selectors[0] = DailyLimitHandler.buy.selector;
        selectors[1] = DailyLimitHandler.sell.selector;
        selectors[2] = DailyLimitHandler.wait.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function invariant_NoTwentyFourHourPeriodExceedsLimit() public view {
        assertFalse(handler.violated());
        assertLe(handler.maxWindowSeen(), vault.dailyLimitUsd());
    }

    function invariant_WindowAccountingIsConsistent() public view {
        uint256 spent = vault.spentInWindowUsd();
        assertLe(spent, vault.dailyLimitUsd());
        assertEq(vault.remainingDailyUsd() + spent, vault.dailyLimitUsd());
    }
}
