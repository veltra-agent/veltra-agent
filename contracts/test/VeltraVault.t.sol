// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {VeltraFixture} from "./VeltraFixture.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {SafeTokenLib} from "../src/SafeTokenLib.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";

/// @notice Roles, owner controls, swap happy paths and swap input checks.
contract VeltraVaultTest is VeltraFixture {
    event OperatorSet(address indexed operator);
    event PausedSet(bool paused);
    event LimitsSet(uint16 maxSlippageBps, uint256 dailyLimitUsd);
    event TokenDisabled(address indexed token);
    event AdapterDisabled(address indexed adapter);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event Swapped(
        address indexed tokenIn,
        address indexed tokenOut,
        address adapter,
        uint256 amountIn,
        uint256 amountOut,
        uint256 valueUsd,
        bytes32 indexed reasonHash
    );

    // ------------------------------------------------------------------------------------------------ initial state

    function test_InitialState() public view {
        assertEq(vault.owner(), owner);
        assertEq(vault.factory(), address(factory));
        assertEq(vault.stable(), address(usdg));
        assertEq(vault.operator(), operator);
        assertFalse(vault.paused());
        assertEq(vault.maxSlippageBps(), SLIPPAGE_BPS);
        assertEq(vault.dailyLimitUsd(), DAILY_LIMIT);

        address[] memory list = vault.tokens();
        assertEq(list.length, 3);
        assertEq(list[0], address(usdg));
        assertEq(list[1], address(weth));
        assertEq(list[2], address(wbtc));
        assertEq(vault.adapters().length, 1);
        assertTrue(vault.adapterAllowed(address(adapter)));

        VeltraVault.TokenConfig memory c = vault.tokenConfig(address(wbtc));
        assertEq(c.feed, address(wbtcFeed));
        assertEq(c.tokenDecimals, 8);
        assertEq(c.feedDecimals, 8);
        assertEq(c.maxStaleness, STALENESS);
        assertTrue(c.allowed);
        assertEq(vault.tokenConfig(address(usdg)).fixedPriceUsd, 1e18);
        assertEq(vault.remainingDailyUsd(), DAILY_LIMIT);
    }

    // ------------------------------------------------------------------------------------------- swap happy paths

    function test_Swap_BuyUpdatesDailyCounterAndEmitsSwapped() public {
        uint256 expectedOut = uint256(100e6) * 1e12 / 3000; // 0.0333.. mWETH
        vm.expectEmit(address(vault));
        emit Swapped(address(usdg), address(weth), address(adapter), 100e6, expectedOut, 100e18, REASON);
        uint256 out = _buyWeth(100e6);

        assertEq(out, expectedOut);
        assertEq(usdg.balanceOf(address(vault)), 4900e6);
        assertEq(weth.balanceOf(address(vault)), 1e18 + expectedOut);
        assertEq(vault.spentInWindowUsd(), 100e18);
        assertEq(vault.remainingDailyUsd(), 900e18);
    }

    function test_Swap_SellToStable() public {
        uint256 out = _swap(address(weth), address(usdg), 0.1e18);
        assertEq(out, 300e6);
        assertEq(vault.spentInWindowUsd(), 0);
    }

    function test_Swap_EightDecimalToken() public {
        uint256 out = _swap(address(usdg), address(wbtc), 600e6); // $600 -> 0.01 mWBTC
        assertEq(out, 1e6);
        assertEq(vault.spentInWindowUsd(), 600e18);
    }

    function test_Swap_ResetsApprovalToZero() public {
        _buyWeth(100e6);
        assertEq(usdg.allowance(address(vault), address(adapter)), 0);
    }

    function test_Swap_OperatorFloorIsPassedToAdapter() public {
        uint256 oracleOut = uint256(100e6) * 1e12 / 3000;
        // An honest adapter enforces the floor it is given, so a floor above the market output makes it revert.
        vm.prank(operator);
        vm.expectRevert(bytes("MockSwapAdapter: slippage"));
        vault.swap(address(adapter), address(usdg), address(weth), 100e6, oracleOut + 1, REASON);
    }

    function test_Swap_OperatorCanOnlyRaiseTheFloor() public {
        // A lying adapter delivers the oracle amount; the operator's higher floor still binds.
        adapter.setMode(MockSwapAdapter.Mode.Shortchange);
        uint256 oracleOut = uint256(100e6) * 1e12 / 3000;
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.InsufficientOutput.selector, oracleOut, oracleOut + 1));
        vault.swap(address(adapter), address(usdg), address(weth), 100e6, oracleOut + 1, REASON);

        // A floor below the oracle floor is ignored: the swap passes at the oracle amount.
        vm.prank(operator);
        uint256 out = vault.swap(address(adapter), address(usdg), address(weth), 100e6, 1, REASON);
        assertEq(out, oracleOut);
    }

    // ----------------------------------------------------------------------------------------- swap access checks

    function test_RevertWhen_SwapNotOperator() public {
        vm.prank(stranger);
        vm.expectRevert(_err(VeltraVault.NotOperator.selector));
        vault.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);

        vm.prank(owner); // the owner is not the operator either
        vm.expectRevert(_err(VeltraVault.NotOperator.selector));
        vault.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);
    }

    function test_RevertWhen_SwapByReplacedOperator() public {
        address next = makeAddr("nextOperator");
        vm.expectEmit(address(vault));
        emit OperatorSet(next);
        vm.prank(owner);
        vault.setOperator(next);

        vm.expectRevert(_err(VeltraVault.NotOperator.selector));
        _buyWeth(100e6);

        vm.prank(next);
        vault.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);
    }

    function test_RevertWhen_SwapOperatorRemoved() public {
        vm.prank(owner);
        vault.setOperator(address(0));
        vm.expectRevert(_err(VeltraVault.NotOperator.selector));
        _buyWeth(100e6);
    }

    function test_RevertWhen_SwapPaused() public {
        vm.expectEmit(address(vault));
        emit PausedSet(true);
        vm.prank(owner);
        vault.setPaused(true);

        vm.expectRevert(_err(VeltraVault.IsPaused.selector));
        _buyWeth(100e6);

        vm.prank(owner);
        vault.setPaused(false);
        _buyWeth(100e6);
    }

    // ------------------------------------------------------------------------------------------ swap input checks

    function test_RevertWhen_SwapReasonMissing() public {
        vm.prank(operator);
        vm.expectRevert(_err(VeltraVault.MissingReason.selector));
        vault.swap(address(adapter), address(usdg), address(weth), 100e6, 0, bytes32(0));
    }

    function test_RevertWhen_SwapZeroAmount() public {
        vm.expectRevert(_err(VeltraVault.ZeroAmount.selector));
        _buyWeth(0);
    }

    function test_RevertWhen_SwapValueRoundsToZero() public {
        wethFeed.setRoundData(1, block.timestamp - 1); // $0.00000001 per mWETH
        vm.expectRevert(_err(VeltraVault.ZeroAmount.selector));
        _swap(address(weth), address(usdg), 1);
    }

    function test_RevertWhen_SwapAdapterNotListed() public {
        MockSwapAdapter other = new MockSwapAdapter();
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AdapterNotAllowed.selector, address(other)));
        vault.swap(address(other), address(usdg), address(weth), 100e6, 0, REASON);
    }

    function test_RevertWhen_SwapAdapterDisabled() public {
        vm.expectEmit(address(vault));
        emit AdapterDisabled(address(adapter));
        vm.prank(owner);
        vault.disableAdapter(address(adapter));

        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AdapterNotAllowed.selector, address(adapter)));
        _buyWeth(100e6);
    }

    function test_RevertWhen_SwapPairHasNoStable() public {
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.PairNotAllowed.selector, address(weth), address(wbtc)));
        _swap(address(weth), address(wbtc), 0.1e18);
    }

    function test_RevertWhen_SwapStableToStable() public {
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.PairNotAllowed.selector, address(usdg), address(usdg)));
        _swap(address(usdg), address(usdg), 100e6);
    }

    function test_RevertWhen_SwapSameToken() public {
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.PairNotAllowed.selector, address(weth), address(weth)));
        _swap(address(weth), address(weth), 0.1e18);
    }

    function test_RevertWhen_SwapTokenNotListed() public {
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.TokenNotAllowed.selector, address(other)));
        _swap(address(usdg), address(other), 100e6);

        vm.expectRevert(abi.encodeWithSelector(VeltraVault.TokenNotAllowed.selector, address(other)));
        _swap(address(other), address(usdg), 100e6);
    }

    function test_RevertWhen_SwapTokenDisabled() public {
        vm.expectEmit(address(vault));
        emit TokenDisabled(address(weth));
        vm.prank(owner);
        vault.disableToken(address(weth));

        vm.expectRevert(abi.encodeWithSelector(VeltraVault.TokenNotAllowed.selector, address(weth)));
        _buyWeth(100e6);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.TokenNotAllowed.selector, address(weth)));
        _swap(address(weth), address(usdg), 0.1e18);

        // Other tokens still trade.
        _swap(address(usdg), address(wbtc), 100e6);
    }

    function test_RevertWhen_SwapAboveBetaCap() public {
        vm.prank(admin);
        factory.setBetaCap(7000e18); // vault holds $8,000
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AboveBetaCap.selector, 8000e18, 7000e18));
        _buyWeth(100e6);

        vm.prank(admin);
        factory.setBetaCap(8000e18); // equal to the value is allowed
        _buyWeth(100e6);
    }

    /// @dev The cap stops new exposure, never an exit: a sale into the stable token passes above the cap.
    function test_AboveTheCapOnlyBuysAreRefused() public {
        vm.prank(admin);
        factory.setBetaCap(7000e18); // vault holds $8,000
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AboveBetaCap.selector, 8000e18, 7000e18));
        _buyWeth(100e6);
        assertEq(_swap(address(weth), address(usdg), 0.1e18), 300e6);
    }

    function test_AfterTheCapIsSetToZeroOnlySalesWork() public {
        vm.prank(admin);
        factory.setBetaCap(0);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AboveBetaCap.selector, 8000e18, 0));
        _buyWeth(100e6);
        assertEq(_swap(address(weth), address(usdg), 0.1e18), 300e6);
    }

    function test_AGiftAboveTheCapDoesNotBlockTheSale() public {
        vm.prank(admin);
        factory.setBetaCap(1000e18);
        vm.startPrank(owner);
        vault.withdraw(address(usdg), 5000e6, owner);
        vault.withdraw(address(weth), 0.67e18, owner);
        vm.stopPrank();
        assertEq(vault.totalValueUsd(), 990e18); // 0.33 mWETH

        usdg.mint(stranger, 11e6);
        vm.prank(stranger);
        assertTrue(usdg.transfer(address(vault), 11e6));
        assertEq(_swap(address(weth), address(usdg), 0.33e18), 990e6);

        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AboveBetaCap.selector, 1001e18, 1000e18));
        _buyWeth(100e6);
    }

    /// @dev Above the cap a sale still faces every other check.
    function test_ASaleAboveTheCapKeepsTheOtherChecks() public {
        vm.prank(admin);
        factory.setBetaCap(0);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AdapterNotAllowed.selector, stranger));
        vault.swap(stranger, address(weth), address(usdg), 0.1e18, 0, REASON);

        vm.expectRevert(abi.encodeWithSelector(VeltraVault.PairNotAllowed.selector, address(weth), address(wbtc)));
        _swap(address(weth), address(wbtc), 0.1e18);

        adapter.setRate(address(weth), address(usdg), 2969, 1e12); // more than 1% under the oracle's 3,000
        vm.expectRevert(bytes("MockSwapAdapter: slippage"));
        _swap(address(weth), address(usdg), 0.1e18);
        _setOracleRates(adapter);

        // A sale larger than the daily limit succeeds without consuming it.
        assertEq(_swap(address(weth), address(usdg), 0.4e18), 1200e6);
        assertEq(vault.spentInWindowUsd(), 0);

        vm.prank(owner);
        vault.setPaused(true);
        vm.expectRevert(_err(VeltraVault.IsPaused.selector));
        _swap(address(weth), address(usdg), 0.1e18);
    }

    // ---------------------------------------------------------------------------------------------- owner checks

    function test_RevertWhen_OwnerFunctionsCalledByOthers() public {
        address[2] memory callers = [stranger, operator];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(_err(VeltraVault.NotOwner.selector));
            vault.setOperator(callers[i]);
            vm.expectRevert(_err(VeltraVault.NotOwner.selector));
            vault.setPaused(true);
            vm.expectRevert(_err(VeltraVault.NotOwner.selector));
            vault.setLimits(500, 1e30);
            vm.expectRevert(_err(VeltraVault.NotOwner.selector));
            vault.disableToken(address(weth));
            vm.expectRevert(_err(VeltraVault.NotOwner.selector));
            vault.disableAdapter(address(adapter));
            vm.expectRevert(_err(VeltraVault.NotOwner.selector));
            vault.withdraw(address(usdg), 1e6, callers[i]);
            vm.stopPrank();
        }
    }

    function test_SetLimits() public {
        vm.expectEmit(address(vault));
        emit LimitsSet(250, 5000e18);
        vm.prank(owner);
        vault.setLimits(250, 5000e18);
        assertEq(vault.maxSlippageBps(), 250);
        assertEq(vault.dailyLimitUsd(), 5000e18);
    }

    function test_RevertWhen_SetLimitsBad() public {
        vm.startPrank(owner);
        vm.expectRevert(_err(VeltraVault.BadLimits.selector));
        vault.setLimits(0, 1000e18);
        vm.expectRevert(_err(VeltraVault.BadLimits.selector));
        vault.setLimits(501, 1000e18);
        uint256 maxLimit = vault.MAX_DAILY_LIMIT_USD();
        vm.expectRevert(_err(VeltraVault.BadLimits.selector));
        vault.setLimits(100, maxLimit + 1);
        vault.setLimits(500, maxLimit); // both bounds are inclusive
        vm.stopPrank();
    }

    function test_RevertWhen_DisableTokenTwiceOrStableOrUnknown() public {
        vm.startPrank(owner);
        vault.disableToken(address(weth));
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.TokenNotAllowed.selector, address(weth)));
        vault.disableToken(address(weth)); // one-way: no re-enable, no double disable
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.TokenNotAllowed.selector, address(usdg)));
        vault.disableToken(address(usdg)); // the stable token cannot be disabled
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.TokenNotAllowed.selector, stranger));
        vault.disableToken(stranger);
        vm.stopPrank();
        assertFalse(vault.tokenConfig(address(weth)).allowed);
    }

    function test_RevertWhen_DisableAdapterTwice() public {
        vm.startPrank(owner);
        vault.disableAdapter(address(adapter));
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AdapterNotAllowed.selector, address(adapter)));
        vault.disableAdapter(address(adapter));
        vm.stopPrank();
    }

    // -------------------------------------------------------------------------------------------------- withdraw

    function test_Withdraw_WorksWhilePaused() public {
        vm.startPrank(owner);
        vault.setPaused(true);
        vm.expectEmit(address(vault));
        emit Withdrawn(address(usdg), owner, 5000e6);
        vault.withdraw(address(usdg), 5000e6, owner);
        vault.withdraw(address(weth), 1e18, owner);
        vm.stopPrank();
        assertEq(usdg.balanceOf(owner), 5000e6);
        assertEq(weth.balanceOf(owner), 1e18);
        assertEq(usdg.balanceOf(address(vault)), 0);
    }

    function test_Withdraw_WorksWithBrokenFeedAndDisabledToken() public {
        wethFeed.setReverts(true);
        vm.startPrank(owner);
        vault.disableToken(address(weth));
        vault.withdraw(address(weth), 1e18, owner);
        vm.stopPrank();
        assertEq(weth.balanceOf(owner), 1e18);
    }

    function test_Withdraw_UnlistedTokenSentByMistake() public {
        MockERC20 stray = new MockERC20("Stray", "STR", 18);
        stray.mint(address(vault), 7e18);
        vm.prank(owner);
        vault.withdraw(address(stray), 7e18, stranger);
        assertEq(stray.balanceOf(stranger), 7e18);
    }

    function test_RevertWhen_WithdrawZeroAddressOrAmount() public {
        vm.startPrank(owner);
        vm.expectRevert(_err(VeltraVault.ZeroAddress.selector));
        vault.withdraw(address(usdg), 1e6, address(0));
        vm.expectRevert(_err(VeltraVault.ZeroAmount.selector));
        vault.withdraw(address(usdg), 0, owner);
        vm.stopPrank();
    }

    function test_RevertWhen_WithdrawMoreThanBalance() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SafeTokenLib.TokenCallFailed.selector, address(usdg)));
        vault.withdraw(address(usdg), 5000e6 + 1, owner);
    }

    // --------------------------------------------------------------------------------------- direct construction

    function test_RevertWhen_ConstructedWithZeroOwner() public {
        VeltraVault.Init memory init = _init(3, 1);
        init.owner = address(0);
        vm.expectRevert(_err(VeltraVault.ZeroAddress.selector));
        new VeltraVault(init);
    }

    function test_RevertWhen_ConstructedWithTooManyTokens() public {
        VeltraVault.Init memory tooMany = _init(21, 1);
        VeltraVault.Init memory atLimit = _init(20, 1);
        vm.expectRevert(_err(VeltraVault.TooManyTokens.selector));
        new VeltraVault(tooMany);
        new VeltraVault(atLimit); // the limit itself is fine
    }

    function test_RevertWhen_ConstructedWithBadStructure() public {
        VeltraVault.Init memory init = _init(0, 1);
        vm.expectRevert(_err(VeltraVault.BadConfig.selector));
        new VeltraVault(init); // no tokens

        init = _init(3, 0);
        vm.expectRevert(_err(VeltraVault.BadConfig.selector));
        new VeltraVault(init); // no adapters

        init = _init(3, 1);
        init.tokens[2] = init.tokens[1];
        vm.expectRevert(_err(VeltraVault.BadConfig.selector));
        new VeltraVault(init); // duplicate token

        init = _init(3, 2);
        init.adapters[1] = init.adapters[0];
        vm.expectRevert(_err(VeltraVault.BadConfig.selector));
        new VeltraVault(init); // duplicate adapter

        init = _init(3, 1);
        init.configs[1].fixedPriceUsd = 1e18; // both a feed and a fixed price
        vm.expectRevert(_err(VeltraVault.BadConfig.selector));
        new VeltraVault(init);

        init = _init(3, 1);
        init.configs[1].feed = address(0); // no price source at all
        vm.expectRevert(_err(VeltraVault.BadConfig.selector));
        new VeltraVault(init);

        init = _init(3, 1);
        init.maxSlippageBps = 0;
        vm.expectRevert(_err(VeltraVault.BadLimits.selector));
        new VeltraVault(init);
    }

    /// @dev Structural init with `n` tokens (index 0 fixed-price, the rest with a dummy feed) and `a` adapters.
    function _init(uint256 n, uint256 a) internal returns (VeltraVault.Init memory init) {
        init.owner = owner;
        init.operator = operator;
        init.tokens = new address[](n);
        init.configs = new VeltraVault.TokenConfig[](n);
        for (uint256 i; i < n; ++i) {
            init.tokens[i] = address(new MockERC20("T", "T", 18));
            init.configs[i].tokenDecimals = 18;
            if (i == 0) {
                init.configs[i].fixedPriceUsd = 1e18;
            } else {
                init.configs[i].feed = address(wethFeed);
                init.configs[i].feedDecimals = 8;
                init.configs[i].maxStaleness = STALENESS;
            }
        }
        init.adapters = new address[](a);
        for (uint256 i; i < a; ++i) {
            init.adapters[i] = address(new MockSwapAdapter());
        }
        init.maxSlippageBps = SLIPPAGE_BPS;
        init.dailyLimitUsd = DAILY_LIMIT;
    }
}
