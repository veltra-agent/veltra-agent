// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {VeltraFixture} from "./VeltraFixture.sol";
import {VeltraVault} from "../src/VeltraVault.sol";

/// @notice Rolling 24 h limit in hourly buckets (fix a). T0 is the start of hour H0.
///         A spend made in hour h counts until hour h + 25 begins.
contract VeltraVaultDailyLimitTest is VeltraFixture {
    uint256 internal constant H = 1 hours;

    function test_RevertWhen_DailyLimitExceeded() public {
        _buyWeth(600e6);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 500e18, 400e18));
        _buyWeth(500e6);
        _buyWeth(400e6); // exactly the remainder is allowed
        assertEq(vault.remainingDailyUsd(), 0);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 1e18, 0));
        _buyWeth(1e6);
    }

    function test_SellsDoNotCountAgainstDailyLimit() public {
        // Selling WETH consumes none of the rolling daily buy limit.
        _swap(address(weth), address(usdg), 0.3e18); // $900
        assertEq(vault.spentInWindowUsd(), 0);
        assertEq(vault.remainingDailyUsd(), DAILY_LIMIT);

        // The full $1,000 daily buy limit is still available.
        _buyWeth(1000e6);
        assertEq(vault.remainingDailyUsd(), 0);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 1e18, 0));
        _buyWeth(1e6);

        // With $0 remaining for buys, selling still works, while keeping operator, adapter, floor and pause checks.
        vm.prank(stranger);
        vm.expectRevert(_err(VeltraVault.NotOperator.selector));
        vault.swap(address(adapter), address(weth), address(usdg), 0.1e18, 0, REASON);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AdapterNotAllowed.selector, stranger));
        vault.swap(stranger, address(weth), address(usdg), 0.1e18, 0, REASON);

        adapter.setRate(address(weth), address(usdg), 2969, 1e12); // >1% below $3,000 oracle floor
        vm.expectRevert(bytes("MockSwapAdapter: slippage"));
        _swap(address(weth), address(usdg), 0.1e18);
        _setOracleRates(adapter);

        vm.prank(owner);
        vault.setPaused(true);
        vm.expectRevert(_err(VeltraVault.IsPaused.selector));
        _swap(address(weth), address(usdg), 0.1e18);
        vm.prank(owner);
        vault.setPaused(false);

        uint256 out = _swap(address(weth), address(usdg), 0.3e18);
        assertEq(out, 900e6);
        assertEq(vault.spentInWindowUsd(), 1000e18);
    }

    function test_StopLossSameDayAfterPriceDrop() public {
        uint256 got = _buyWeth(900e6);
        assertEq(vault.remainingDailyUsd(), 100e18);
        wethFeed.setRoundData(2700e8, block.timestamp - 1);
        adapter.setRate(address(weth), address(usdg), 2700, 1e12);
        uint256 out = _swap(address(weth), address(usdg), got);
        assertEq(out, 810e6);
        assertEq(vault.remainingDailyUsd(), 100e18);
    }

    function test_PositionAboveDailyLimitSoldInOnePiece() public {
        weth.mint(address(vault), 1e18); // 2 WETH at $3000 = $6000; sell 0.34 WETH = $1,020 > $1,000 limit
        _warpTo(T0 + 7 days);
        uint256 out = _swap(address(weth), address(usdg), 0.34e18);
        assertEq(out, 1020e6);
        assertEq(vault.spentInWindowUsd(), 0);
    }

    function test_SpendCountsForAFull24Hours() public {
        _warpTo(T0 + 30 minutes);
        _buyWeth(1000e6);

        // NorceVault's tumbling window could reset inside this period. Here every attempt in the next 24 h fails.
        uint256[4] memory later = [uint256(1 hours), 12 hours, 23 hours + 59 minutes, 24 hours];
        for (uint256 i; i < later.length; ++i) {
            _warpTo(T0 + 30 minutes + later[i]);
            assertEq(vault.remainingDailyUsd(), 0);
            vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 1e18, 0));
            _buyWeth(1e6);
        }
    }

    function test_WindowRollOver_SpendExpiresWhenItsHourLeavesTheWindow() public {
        _warpTo(T0 + 30 minutes); // hour H0
        _buyWeth(1000e6);

        _warpTo(T0 + 25 * H - 1); // last second of hour H0 + 24: still counted
        assertEq(vault.spentInWindowUsd(), 1000e18);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 1e18, 0));
        _buyWeth(1e6);

        _warpTo(T0 + 25 * H); // hour H0 + 25 begins: expired
        assertEq(vault.spentInWindowUsd(), 0);
        assertEq(vault.remainingDailyUsd(), DAILY_LIMIT);
        _buyWeth(1000e6); // reuses the ring slot of hour H0
        assertEq(vault.spentInWindowUsd(), 1000e18);
    }

    function test_WindowRollOver_Partial() public {
        _warpTo(T0 + 10 minutes);
        _buyWeth(300e6); // hour H0
        _warpTo(T0 + 10 * H + 5 minutes);
        _buyWeth(500e6); // hour H0 + 10
        assertEq(vault.remainingDailyUsd(), 200e18);

        _warpTo(T0 + 25 * H); // the first spend expired, the second has not
        assertEq(vault.spentInWindowUsd(), 500e18);
        assertEq(vault.remainingDailyUsd(), 500e18);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 501e18, 500e18));
        _buyWeth(501e6);
        _buyWeth(500e6);

        _warpTo(T0 + 35 * H); // both expired; the H0 + 25 spend is still in
        assertEq(vault.spentInWindowUsd(), 500e18);
    }

    function test_ManySmallSpendsAcrossTheWindow() public {
        // 25 spends of $40, one per hour: all 25 sit in the window together.
        for (uint256 i; i < 25; ++i) {
            _warpTo(T0 + i * H + 1);
            _buyWeth(40e6);
        }
        assertEq(vault.spentInWindowUsd(), 1000e18);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 1e18, 0));
        _buyWeth(1e6);

        _warpTo(T0 + 25 * H + 1); // the first hour drops out
        assertEq(vault.spentInWindowUsd(), 960e18);
        _buyWeth(40e6);
    }

    function test_LoweringTheLimitBelowSpentBlocksSwaps() public {
        _buyWeth(600e6);
        vm.prank(owner);
        vault.setLimits(SLIPPAGE_BPS, 500e18);
        assertEq(vault.remainingDailyUsd(), 0);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 1e18, 0));
        _buyWeth(1e6);
    }

    function test_ZeroLimitBlocksBuysOnly() public {
        vm.prank(owner);
        vault.setLimits(SLIPPAGE_BPS, 0);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.DailyLimitExceeded.selector, 1e18, 0));
        _buyWeth(1e6);
        uint256 out = _swap(address(weth), address(usdg), 0.1e18);
        assertEq(out, 300e6);
    }

    function test_RevertedSwapDoesNotConsumeLimit() public {
        vm.prank(owner);
        vault.setPaused(true);
        vm.expectRevert(VeltraVault.IsPaused.selector);
        _buyWeth(100e6);
        assertEq(vault.spentInWindowUsd(), 0);
    }
}
