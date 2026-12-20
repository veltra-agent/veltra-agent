// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {VeltraFixture} from "./VeltraFixture.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockPriceFeed} from "./mocks/MockPriceFeed.sol";

/// @notice Oracle checks (fix b) and fail-closed valuation (fix c).
contract VeltraVaultOracleTest is VeltraFixture {
    // ------------------------------------------------------------------------------------------------ price reads

    function test_PriceUsd_FixedAndMarket() public view {
        assertEq(vault.priceUsd(address(usdg)), 1e18);
        assertEq(vault.priceUsd(address(weth)), 3000e18);
        assertEq(vault.priceUsd(address(wbtc)), 60_000e18);
    }

    function test_RevertWhen_PriceUsdUnlistedToken() public {
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.TokenNotAllowed.selector, stranger));
        vault.priceUsd(stranger);
    }

    function test_FixedPriceTokenNeverReadsAFeed() public {
        // Ten days later both market feeds are stale, but the fixed-price stable is still priced.
        uint256 updatedAt = block.timestamp - 1;
        vm.warp(block.timestamp + 10 days);
        assertEq(vault.priceUsd(address(usdg)), 1e18);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.StaleOraclePrice.selector, address(weth), updatedAt));
        vault.priceUsd(address(weth));
    }

    function test_FeedWithMoreThan18Decimals() public {
        MockPriceFeed feed20 = new MockPriceFeed(20, 3000e20);
        feed20.setUpdatedAt(block.timestamp - 1);
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.tokens[0].feed = address(feed20);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(owner);
        VeltraVault v = VeltraVault(f.createVault());
        assertEq(v.priceUsd(address(weth)), 3000e18);
    }

    // ------------------------------------------------------------------------------ a stable token with a feed

    /// @dev The Robinhood Chain setup: USDG is priced by its own Chainlink feed, not fixed at $1. The vault holds
    ///      1,000 mUSDG.
    function _vaultWithStableFeed(int256 answer) internal returns (VeltraVault v, MockPriceFeed usdgFeed) {
        usdgFeed = new MockPriceFeed(8, answer);
        usdgFeed.setUpdatedAt(block.timestamp - 1);
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.stable = VeltraVaultFactory.TokenInit(address(usdg), address(usdgFeed), 2 * STALENESS, 0);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(owner);
        v = VeltraVault(f.createVault());
        usdg.mint(address(v), 1000e6);
    }

    function test_StableFeedPriceCountsInEveryCheck() public {
        (VeltraVault v,) = _vaultWithStableFeed(0.98e8);
        assertEq(v.priceUsd(address(usdg)), 0.98e18);
        assertEq(v.totalValueUsd(), 980e18);

        // 100 mUSDG at $0.98 is $98 of mWETH at $3,000, less 1% slippage: an adapter that pays less is refused
        uint256 fair = uint256(98e18) / 3000;
        adapter.setRate(address(usdg), address(weth), fair * 9899 / 10_000, 100e6);
        vm.prank(operator);
        vm.expectRevert(bytes("MockSwapAdapter: slippage"));
        v.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);

        adapter.setRate(address(usdg), address(weth), fair * 9901 / 10_000, 100e6);
        vm.prank(operator);
        v.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);
        assertEq(v.spentInWindowUsd(), 98e18); // the daily limit counts dollars, not mUSDG
    }

    function test_RevertWhen_StableFeedStale_OwnerStillWithdraws() public {
        (VeltraVault v, MockPriceFeed usdgFeed) = _vaultWithStableFeed(1e8);
        uint256 updatedAt = usdgFeed.updatedAt();
        _warpTo(updatedAt + 2 * STALENESS + 1); // the two market feeds are fresh again, the stable's is not
        bytes memory stale = abi.encodeWithSelector(VeltraVault.StaleOraclePrice.selector, address(usdg), updatedAt);
        vm.prank(operator);
        vm.expectRevert(stale);
        v.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);

        // selling into the stable needs its price too
        weth.mint(address(v), 1e18);
        vm.prank(operator);
        vm.expectRevert(stale);
        v.swap(address(adapter), address(weth), address(usdg), 0.1e18, 0, REASON);

        vm.prank(owner);
        v.withdraw(address(usdg), 1000e6, owner);
        assertEq(usdg.balanceOf(owner), 1000e6);
    }

    function test_StableFeedAboveOneDollarCountsAgainstTheCap() public {
        (VeltraVault v,) = _vaultWithStableFeed(1.0001e8);
        usdg.mint(address(v), 9000e6); // 10,000 mUSDG at $1.0001 is $10,001, over the $10,000 cap
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AboveBetaCap.selector, 10_001e18, BETA_CAP));
        v.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);
    }

    /// @dev The USDG price read from the chain on 2026-12-16. 1,000 mUSDG is then worth more than the $1,000 cap.
    function test_AThousandStableAboveADollarCannotBuyButCanBeWithdrawn() public {
        (VeltraVault v,) = _vaultWithStableFeed(1.0001123e8);
        VeltraVaultFactory f = VeltraVaultFactory(v.factory());
        vm.prank(admin);
        f.setBetaCap(1000e18);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.AboveBetaCap.selector, 1000.1123e18, 1000e18));
        v.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);

        vm.prank(owner);
        v.withdraw(address(usdg), 1000e6, owner);
        assertEq(usdg.balanceOf(owner), 1000e6);
    }

    // ----------------------------------------------------------------------------------------------- bad answers

    function test_RevertWhen_OraclePriceZero() public {
        wethFeed.setRoundData(0, block.timestamp - 1);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.BadOraclePrice.selector, address(weth)));
        _buyWeth(100e6);
    }

    function test_RevertWhen_OraclePriceNegative() public {
        wethFeed.setRoundData(-1, block.timestamp - 1);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.BadOraclePrice.selector, address(weth)));
        _buyWeth(100e6);
    }

    function test_RevertWhen_OracleReverts() public {
        wbtcFeed.setReverts(true);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.BadOraclePrice.selector, address(wbtc)));
        _swap(address(usdg), address(wbtc), 100e6);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.BadOraclePrice.selector, address(wbtc)));
        vault.priceUsd(address(wbtc));
    }

    function test_RevertWhen_PriceScalesToZero() public {
        MockPriceFeed feed30 = new MockPriceFeed(30, 1); // 1e-30 USD: below 18-decimal precision
        feed30.setUpdatedAt(block.timestamp - 1);
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.tokens[0].feed = address(feed30);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(owner);
        VeltraVault v = VeltraVault(f.createVault());
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.BadOraclePrice.selector, address(weth)));
        v.priceUsd(address(weth));
    }

    // ------------------------------------------------------------------------------------------------- staleness

    function test_RevertWhen_PriceStale() public {
        uint256 updatedAt = block.timestamp - 1;
        vm.warp(updatedAt + STALENESS + 1);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.StaleOraclePrice.selector, address(weth), updatedAt));
        _buyWeth(100e6);
    }

    function test_StalenessBoundaryIsInclusive() public {
        vm.warp(block.timestamp - 1 + STALENESS); // exactly maxStaleness old
        wbtcFeed.setUpdatedAt(block.timestamp - 1);
        _buyWeth(100e6);
    }

    function test_RevertWhen_FeedStampsCurrentBlock() public {
        // Models NorceVault's PoolTwapFeed / FixedUsdFeed: updatedAt is always block.timestamp, so it never looks
        // stale. Veltra does not trust it, however old the real data is.
        wethFeed.setSyntheticNow(true);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(
            abi.encodeWithSelector(VeltraVault.UntrustedOracleTimestamp.selector, address(weth), block.timestamp)
        );
        vault.priceUsd(address(weth));
    }

    function test_RealFeedUpdateInSameBlock_RetryNextBlock() public {
        wethFeed.setPrice(3100e8); // a real push oracle updated in this very block
        vm.expectRevert(
            abi.encodeWithSelector(VeltraVault.UntrustedOracleTimestamp.selector, address(weth), block.timestamp)
        );
        _buyWeth(100e6);

        vm.warp(block.timestamp + 1); // next second
        adapter.setRate(address(usdg), address(weth), 1e12, 3100);
        _buyWeth(100e6);
    }

    function test_RevertWhen_UpdatedAtInFuture() public {
        wethFeed.setUpdatedAt(block.timestamp + 1);
        vm.expectRevert(
            abi.encodeWithSelector(VeltraVault.UntrustedOracleTimestamp.selector, address(weth), block.timestamp + 1)
        );
        vault.priceUsd(address(weth));
    }

    function test_RevertWhen_UpdatedAtZero() public {
        wethFeed.setUpdatedAt(0);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.UntrustedOracleTimestamp.selector, address(weth), 0));
        vault.priceUsd(address(weth));
    }

    // ------------------------------------------------------------------------------ fail-closed valuation (fix c)

    function test_TotalValueUsd_SumsHeldTokens() public {
        assertEq(vault.totalValueUsd(), 8000e18);
        wbtc.mint(address(vault), 0.5e8);
        assertEq(vault.totalValueUsd(), 38_000e18);
    }

    function test_TotalValueUsd_SkipsOnlyZeroBalances() public {
        // A broken feed on a token the vault does not hold does not matter: its value is exactly zero.
        wbtcFeed.setReverts(true);
        assertEq(vault.totalValueUsd(), 8000e18);
    }

    function test_RevertWhen_TotalValueUsdHasUnpricedBalance() public {
        wbtc.mint(address(vault), 1);
        wbtcFeed.setReverts(true);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.BadOraclePrice.selector, address(wbtc)));
        vault.totalValueUsd();
    }

    function test_RevertWhen_TotalValueUsdHasStaleBalance() public {
        uint256 updatedAt = block.timestamp - 1;
        vm.warp(updatedAt + STALENESS + 1);
        wbtcFeed.setUpdatedAt(block.timestamp - 1); // wbtc fresh, weth (held) stale
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.StaleOraclePrice.selector, address(weth), updatedAt));
        vault.totalValueUsd();
    }

    function test_UnpricedBalanceBlocksBuysUntilOwnerActs() public {
        wbtc.mint(address(vault), 0.01e8);
        wbtcFeed.setReverts(true);

        // A mUSDG -> mWETH swap does not touch mWBTC, but the beta-cap valuation cannot price it: fail closed.
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.BadOraclePrice.selector, address(wbtc)));
        _buyWeth(100e6);

        // A sale needs no valuation of the whole vault, only its own two prices.
        assertEq(_swap(address(weth), address(usdg), 0.1e18), 300e6);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.BadOraclePrice.selector, address(wbtc)));
        _swap(address(wbtc), address(usdg), 0.001e8);

        // The owner can still withdraw the unpriced token, which unblocks the operator's buys.
        vm.prank(owner);
        vault.withdraw(address(wbtc), 0.01e8, owner);
        _buyWeth(100e6);
    }

    function test_TotalValueUsd_CountsDisabledTokens() public {
        vm.prank(owner);
        vault.disableToken(address(weth));
        assertEq(vault.totalValueUsd(), 8000e18);
    }

    function test_TotalValueUsd_IgnoresUnlistedTokens() public {
        MockERC20 stray = new MockERC20("Stray", "STR", 18);
        stray.mint(address(vault), 1e30);
        assertEq(vault.totalValueUsd(), 8000e18);
    }
}
