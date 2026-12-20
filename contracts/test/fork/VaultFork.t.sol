// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Test.sol";
import {ForkBase} from "./ForkBase.sol";
import {DeployVault} from "../../script/DeployVault.s.sol";
import {IPriceFeed} from "../../src/IPriceFeed.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {UniswapV3Adapter} from "../../src/UniswapV3Adapter.sol";
import {VeltraVault} from "../../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../../src/VeltraVaultFactory.sol";
import {IClPool, ClPoolLib} from "../../src/lp/IClPool.sol";

/// @notice `DeployVault.deploy()` on a fork of Robinhood Chain, then small swaps through the real main pool and the real
///         Chainlink feeds, by the owner's vault.
contract VaultForkTest is ForkBase, DeployVault {
    uint256 internal constant FUNDING = 20e6;
    uint256 internal constant SWAP = 5e6;
    uint256 internal constant BPS = 10_000;
    /// @dev SwapRouter02's revert when the output is below `amountOutMinimum`.
    string internal constant ROUTER_TOO_LITTLE_RECEIVED = "Too little received";

    UniswapV3Adapter internal adapter;
    VeltraVaultFactory internal factory;
    VeltraVault internal vault;

    function _afterFork() internal override {
        vm.startPrank(owner);
        (adapter, factory) = deploy();
        vault = VeltraVault(factory.createVaultWithOperator(operator));
        // the owner deposits USDG the way the app does: a plain transfer
        deal(USDG, owner, FUNDING);
        (bool ok,) = USDG.call(abi.encodeWithSignature("transfer(address,uint256)", address(vault), FUNDING));
        vm.stopPrank();
        assertTrue(ok, "USDG transfer");
        // the vault refuses a price stamped with the current block
        if (_updatedAt(RobinhoodChain.CHAINLINK_ETH_USD) == block.timestamp) vm.warp(block.timestamp + 1);
        if (_updatedAt(RobinhoodChain.CHAINLINK_USDG_USD) == block.timestamp) vm.warp(block.timestamp + 1);
    }

    function testFork_DeployedAsConfigured() public {
        assertEq(factory.admin(), owner, "admin");
        assertEq(factory.betaCapUsd(), 1000e18, "beta cap");
        assertEq(vault.owner(), owner, "vault owner");
        assertEq(vault.operator(), operator, "vault operator");
        assertEq(vault.maxSlippageBps(), 100, "slippage");
        assertEq(vault.dailyLimitUsd(), 1000e18, "daily limit");
        assertEq(vault.stable(), USDG, "stable");
        assertEq(vault.tokenConfig(USDG).feed, RobinhoodChain.CHAINLINK_USDG_USD, "USDG feed");
        assertEq(vault.tokenConfig(WETH).feed, RobinhoodChain.CHAINLINK_ETH_USD, "WETH feed");
        assertTrue(vault.adapterAllowed(address(adapter)), "adapter listed");
        assertEq(_bal(USDG, address(vault)), FUNDING, "USDG deposited");
        assertEq(vault.totalValueUsd(), FUNDING * vault.priceUsd(USDG) / 1e6, "value at the feed price");
        emit log_named_decimal_uint("vault value (USD)", vault.totalValueUsd(), 18);
    }

    function testFork_SwapEachWayWithinTheChainlinkFloor() public {
        // Buy: 5 USDG -> WETH.
        uint256 buyValue = SWAP * vault.priceUsd(USDG) / 1e6;
        uint256 buyFloor = _floor(buyValue, WETH, 18);
        vm.recordLogs();
        uint256 wethOut = _swap(USDG, WETH, SWAP, "fork: buy");
        _assertSwappedLogged(USDG, WETH, SWAP, wethOut, buyValue, "fork: buy");
        emit log_named_decimal_uint("bought WETH for 5 USDG", wethOut, 18);
        emit log_named_decimal_uint("  the vault's floor", buyFloor, 18);
        assertGe(wethOut, buyFloor, "buy below the vault's floor");
        assertEq(_bal(WETH, address(vault)), wethOut, "vault WETH");
        assertEq(_bal(USDG, address(vault)), FUNDING - SWAP, "vault USDG after the buy");

        // Sell: all the WETH back -> USDG.
        uint256 sellValue = wethOut * vault.priceUsd(WETH) / 1e18;
        uint256 sellFloor = _floor(sellValue, USDG, 6);
        vm.recordLogs();
        uint256 usdgOut = _swap(WETH, USDG, wethOut, "fork: sell");
        _assertSwappedLogged(WETH, USDG, wethOut, usdgOut, sellValue, "fork: sell");
        emit log_named_decimal_uint("sold that WETH for USDG", usdgOut, 6);
        emit log_named_decimal_uint("  the vault's floor", sellFloor, 6);
        assertGe(usdgOut, sellFloor, "sell below the vault's floor");
        assertEq(_bal(WETH, address(vault)), 0, "all WETH sold");
        assertEq(_bal(WETH, address(adapter)) + _bal(USDG, address(adapter)), 0, "the adapter kept something");

        _withdrawAll(USDG);
        assertEq(_bal(USDG, owner), FUNDING - SWAP + usdgOut, "owner USDG");
        assertEq(vault.totalValueUsd(), 0, "vault empty");
    }

    /// @dev Chainlink answers 2% away from its real price (a mocked answer), so the pool is 2% off the oracle and pays
    ///      less than the floor. The operator asks for no minimum: the only one in play is the vault's, which the adapter
    ///      hands to the router. The real router refuses first, so the vault's own `InsufficientOutput` stays the second
    ///      line of defence against an adapter that ignores the minimum.
    function testFork_RevertWhen_ThePoolPaysLessThanTheFloor() public {
        uint256 wethOut = _swap(USDG, WETH, SWAP, "fork: buy");
        uint256 snap = vm.snapshotState();

        _shiftEthFeed(9800); // ETH 2% cheaper at the oracle: the pool charges too much for a buy
        vm.expectRevert(bytes(ROUTER_TOO_LITTLE_RECEIVED));
        _swap(USDG, WETH, SWAP, "fork: buy off the oracle");
        vm.revertToState(snap);

        _shiftEthFeed(10_200); // ETH 2% dearer at the oracle: the pool pays too little for a sale
        vm.expectRevert(bytes(ROUTER_TOO_LITTLE_RECEIVED));
        _swap(WETH, USDG, wethOut, "fork: sell off the oracle");
    }

    function testFork_RevertWhen_TheEthFeedIsStale() public {
        uint256 updatedAt = _updatedAt(RobinhoodChain.CHAINLINK_ETH_USD);
        vm.warp(updatedAt + RobinhoodChain.CHAINLINK_MAX_AGE + 1);
        // Keep the USDG feed fresh, so the revert names WETH.
        (, int256 usdg,,,) = IPriceFeed(RobinhoodChain.CHAINLINK_USDG_USD).latestRoundData();
        _mockFeed(RobinhoodChain.CHAINLINK_USDG_USD, usdg, block.timestamp - 1);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.StaleOraclePrice.selector, WETH, updatedAt));
        _swap(USDG, WETH, SWAP, "fork: stale");
    }

    function testFork_AboveAThousandDollarsOnlyTheSaleWorks() public {
        uint256 wethOut = _swap(USDG, WETH, SWAP, "fork: buy");
        deal(USDG, address(vault), 1500e6);
        uint256 value = vault.totalValueUsd();
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AboveBetaCap.selector, value, 1000e18));
        _swap(USDG, WETH, SWAP, "fork: buy above the cap");
        assertGt(_swap(WETH, USDG, wethOut, "fork: sell above the cap"), 0);
        assertEq(_bal(WETH, address(vault)), 0, "all WETH sold");
    }

    function testFork_OwnerWithdrawsWhilePaused() public {
        uint256 wethOut = _swap(USDG, WETH, SWAP, "fork: buy");
        vm.prank(owner);
        vault.setPaused(true);
        vm.expectRevert(VeltraVault.IsPaused.selector);
        _swap(WETH, USDG, wethOut, "fork: paused");

        _withdrawAll(USDG);
        _withdrawAll(WETH);
        assertEq(_bal(USDG, owner), FUNDING - SWAP, "owner USDG");
        assertEq(_bal(WETH, owner), wethOut, "owner WETH");
        assertEq(_bal(USDG, address(vault)) + _bal(WETH, address(vault)), 0, "vault empty");
    }

    /// @dev SwapRouter02 pays a WETH input from its own ETH when it holds enough, and anyone can leave ETH there. The
    ///      adapter takes that ETH out first; without that the vault's sale reverts `BadBalanceChange`.
    function testFork_SellWhileTheRouterHoldsStrayEth() public {
        uint256 wethOut = _swap(USDG, WETH, SWAP, "fork: buy");
        vm.deal(ROUTER, 1 ether);
        uint256 usdgOut = _swap(WETH, USDG, wethOut, "fork: sell with stray ETH");
        assertGt(usdgOut, 0);
        assertEq(_bal(WETH, address(vault)), 0, "all WETH sold");
    }

    /// @dev Sanity bound only: the pool's price is within 5% of Chainlink's.
    function testFork_PoolPriceIsNearChainlink() public {
        (uint160 sqrtP,) = ClPoolLib.slot0Tick(IClPool(POOL));
        // USDG raw units per WETH raw unit is (sqrtP / 2^96)^2; times 1e18 / 1e6 for whole tokens, in 18 decimals
        uint256 root = uint256(sqrtP) * 1e15 >> 96; // sqrt(USDG raw per WETH raw) with 15 decimals
        uint256 pool = root * root; // 1e30 scale = whole USDG per whole WETH with 18 decimals
        uint256 chainlink = vault.priceUsd(WETH) * 1e18 / vault.priceUsd(USDG);
        emit log_named_decimal_uint("pool price (USDG per ETH)", pool, 18);
        emit log_named_decimal_uint("Chainlink price (USDG per ETH)", chainlink, 18);
        assertApproxEqRel(pool, chainlink, 0.05e18, "the pool is more than 5% from Chainlink");
    }

    // -------------------------------------------------------------------------------------------------- helpers

    function _swap(address tokenIn, address tokenOut, uint256 amountIn, string memory reason)
        internal
        returns (uint256)
    {
        vm.prank(operator);
        return vault.swap(address(adapter), tokenIn, tokenOut, amountIn, 0, keccak256(bytes(reason)));
    }

    /// @dev The vault's floor for a swap worth `valueUsd` (18 decimals) into `tokenOut`, as VeltraVault computes it.
    function _floor(uint256 valueUsd, address tokenOut, uint8 decimals) internal view returns (uint256) {
        return valueUsd * 10 ** decimals / vault.priceUsd(tokenOut) * (BPS - vault.maxSlippageBps()) / BPS;
    }

    function _updatedAt(address feed) internal view returns (uint256 updatedAt) {
        (,,, updatedAt,) = IPriceFeed(feed).latestRoundData();
    }

    /// @dev The feed's real answer times `bps` / 10,000.
    function _shiftEthFeed(int256 bps) internal {
        vm.clearMockedCalls();
        (, int256 answer,, uint256 updatedAt,) = IPriceFeed(RobinhoodChain.CHAINLINK_ETH_USD).latestRoundData();
        _mockFeed(RobinhoodChain.CHAINLINK_ETH_USD, answer * bps / 10_000, updatedAt);
    }

    function _mockFeed(address feed, int256 answer, uint256 updatedAt) internal {
        vm.mockCall(
            feed,
            abi.encodeCall(IPriceFeed.latestRoundData, ()),
            abi.encode(uint80(1), answer, updatedAt, updatedAt, uint80(1))
        );
    }

    function _withdrawAll(address token) internal {
        uint256 amount = _bal(token, address(vault));
        vm.prank(owner);
        vault.withdraw(token, amount, owner);
    }

    function _assertSwappedLogged(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        uint256 valueUsd,
        string memory reason
    ) internal view {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vault) || logs[i].topics[0] != VeltraVault.Swapped.selector) continue;
            ++found;
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(tokenIn))), "Swapped tokenIn");
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(tokenOut))), "Swapped tokenOut");
            assertEq(logs[i].topics[3], keccak256(bytes(reason)), "Swapped reasonHash");
            assertEq(logs[i].data, abi.encode(address(adapter), amountIn, amountOut, valueUsd), "Swapped data");
        }
        assertEq(found, 1, "one Swapped event");
    }
}
