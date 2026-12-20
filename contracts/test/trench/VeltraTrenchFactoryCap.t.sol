// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {stdError} from "forge-std/Test.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {VeltraTrenchFactory} from "../../src/trench/VeltraTrenchFactory.sol";
import {MockPriceFeed} from "../mocks/MockPriceFeed.sol";
import {TrenchVaultBase} from "./VeltraTrenchVault.t.sol";

/// @notice The $1,000 cap of VeltraTrenchFactory on Robinhood Chain (chain 4663): an amount of ETH, converted with the
///         Chainlink ETH/USD feed at deploy and at every change. The feed here is a mock at the real feed's address,
///         with made-up prices. Nothing here reaches a network.
contract VeltraTrenchFactoryCapTest is TrenchVaultBase {
    MockPriceFeed internal constant FEED = MockPriceFeed(RobinhoodChain.CHAINLINK_ETH_USD);
    int256 internal constant PRICE = 2000e8; // $2,000.00
    uint256 internal constant CAP_1000_USD = 0.5 ether;
    uint256 internal constant CAP_1000_01_USD = 0.500_005 ether; // $1,000.01
    uint256 internal constant NOW = 1_800_000_000;

    uint256[] internal none;
    VeltraTrenchFactory internal live;

    function setUp() public override {
        super.setUp();
        vm.warp(NOW);
        deployCodeTo("MockPriceFeed.sol:MockPriceFeed", abi.encode(uint8(8), PRICE), address(FEED));
        vm.chainId(RobinhoodChain.ID);
        live = _deploy(CAP_1000_USD);
    }

    function _deploy(uint256 capNative) internal returns (VeltraTrenchFactory) {
        return new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, capNative), none);
    }

    /// @dev `capNative` is refused with `err` at deploy and at a change, and the change leaves the old cap in force.
    function _assertRefused(uint256 capNative, bytes memory err) internal {
        uint256 before = live.betaCapNative();
        vm.expectRevert(err);
        _deploy(capNative);
        vm.expectRevert(err);
        live.setBetaCap(capNative);
        assertEq(live.betaCapNative(), before);
    }

    function _assertAccepted(uint256 capNative) internal {
        assertEq(_deploy(capNative).betaCapNative(), capNative);
        _assertSet(capNative);
    }

    /// @dev With no usable price nothing can be deployed, and the cap can only go down.
    function _assertBadFeed() internal {
        bytes memory err = abi.encodeWithSelector(VeltraTrenchFactory.BadFeed.selector);
        vm.expectRevert(err);
        _deploy(1); // a cap that could never be too high
        vm.expectRevert(err);
        live.capUsd(1 ether);

        uint256 current = live.betaCapNative();
        _assertRefused(0, abi.encodeWithSelector(VeltraTrenchFactory.CapRequired.selector));
        _assertRefused(current, err);
        _assertRefused(current + 1, err);
        _assertRefused(type(uint256).max, err);
        _assertSet(current - 1);
    }

    function _assertSet(uint256 capNative) internal {
        vm.expectEmit(address(live));
        emit VeltraTrenchFactory.BetaCapSet(capNative);
        live.setBetaCap(capNative);
        assertEq(live.betaCapNative(), capNative);
    }

    // ------------------------------------------------------------------------------------------------ the cap

    function test_no_cap_is_refused() public {
        _assertRefused(0, abi.encodeWithSelector(VeltraTrenchFactory.CapRequired.selector));
    }

    function test_the_cap_is_at_most_1000_dollars() public {
        _assertAccepted(CAP_1000_USD);
        _assertRefused(CAP_1000_01_USD, abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, 1000.01e18));
        _assertRefused(
            CAP_1000_USD + 1, abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, 1000e18 + 2000)
        );
        _assertAccepted(1);
    }

    /// @dev The same amount of ETH stops being allowed when ETH rises. The cap in force stays what it was.
    function test_the_price_is_read_again_at_every_change() public {
        FEED.setPrice(2000.02e8);
        _assertRefused(CAP_1000_USD, abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, 1000.01e18));
        assertEq(live.betaCapNative(), CAP_1000_USD);
        FEED.setPrice(1000e8);
        _assertAccepted(1 ether);
    }

    /// @dev Below $1 an ETH wei is worth less than one unit of the 18-decimal dollar amount, so rounding decides.
    function test_the_dollar_value_is_rounded_up() public {
        FEED.setPrice(0.3e8);
        assertEq(live.capUsd(10), 3);
        assertEq(live.capUsd(1), 1);
        assertEq(live.capUsd(0), 0);
        uint256 most = uint256(1000e18) * 10 / 3; // worth 999.99...9 dollars
        _assertAccepted(most);
        // Worth $1,000 and two tenths of a unit: rounded down this would pass.
        _assertRefused(most + 1, abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, 1000e18 + 1));
    }

    function test_capUsd_has_18_decimals() public {
        assertEq(live.capUsd(1 ether), 2000e18);
        FEED.setPrice(1384.29e8);
        assertEq(live.capUsd(0.7 ether), 969.003e18);
    }

    /// @dev Whatever passes is worth at most $1,000 at the feed's price.
    function testFuzz_an_accepted_cap_is_worth_at_most_1000_dollars(uint256 capNative, uint256 price) public {
        capNative = bound(capNative, 1, 1e24);
        price = bound(price, 1, 1e14); // up to $1,000,000
        // casting to 'int256' is safe because price is at most 1e14
        // forge-lint: disable-next-line(unsafe-typecast)
        FEED.setPrice(int256(price));
        bool fits = capNative * price <= 1000e18 * 1e8;
        if (!fits) vm.expectPartialRevert(VeltraTrenchFactory.CapAboveBeta.selector);
        live.setBetaCap(capNative);
        assertEq(live.betaCapNative(), fits ? capNative : CAP_1000_USD);
    }

    function test_an_absurd_cap_is_refused() public {
        _assertRefused(type(uint256).max, stdError.arithmeticError);
    }

    function test_only_the_admin_sets_the_cap() public {
        vm.prank(stranger);
        vm.expectRevert(VeltraTrenchFactory.NotAdmin.selector);
        live.setBetaCap(0.1 ether);
    }

    // ------------------------------------------------------------------------------------------------ the feed

    function test_a_zero_or_negative_price_is_refused() public {
        FEED.setPrice(0);
        _assertBadFeed();
        FEED.setPrice(-1);
        _assertBadFeed();
        FEED.setPrice(type(int256).min);
        _assertBadFeed();
    }

    function test_a_price_older_than_90000_seconds_is_refused() public {
        FEED.setRoundData(PRICE, NOW - 90_001);
        _assertBadFeed();
        FEED.setRoundData(PRICE, NOW - 90_000);
        _assertAccepted(CAP_1000_USD);
    }

    function test_a_price_without_a_time_or_from_the_future_is_refused() public {
        FEED.setRoundData(PRICE, 0);
        _assertBadFeed();
        FEED.setRoundData(PRICE, NOW + 1);
        _assertBadFeed();
        FEED.setRoundData(PRICE, type(uint256).max);
        _assertBadFeed();
        FEED.setRoundData(PRICE, NOW); // the same second is a real update
        _assertAccepted(CAP_1000_USD);
    }

    /// @dev At a low block time a zero timestamp is not old, and is still refused.
    function test_a_zero_time_is_refused_at_any_block_time() public {
        vm.warp(1000);
        FEED.setRoundData(PRICE, 0);
        _assertBadFeed();
    }

    function test_a_missing_or_broken_feed_is_refused() public {
        FEED.setReverts(true);
        _assertBadFeed();
        FEED.setReverts(false);
        _assertAccepted(CAP_1000_USD);

        vm.mockCall(address(FEED), abi.encodeCall(FEED.latestRoundData, ()), abi.encode(uint256(1), PRICE)); // too short
        _assertBadFeed();
        vm.clearMockedCalls();

        vm.etch(address(FEED), "");
        _assertBadFeed();
    }

    /// @dev The math assumes 8 decimals. A feed that changed to 18 would make every cap look huge, to 6 tiny.
    function test_a_feed_with_other_decimals_is_refused() public {
        for (uint8 d = 6; d < 19; d += 12) {
            deployCodeTo("MockPriceFeed.sol:MockPriceFeed", abi.encode(d, PRICE), address(FEED));
            _assertBadFeed();
        }
    }

    /// @dev If the feed never comes back, the admin can still lower the cap, down to 1 wei, and never raise it again.
    function test_with_the_feed_gone_the_cap_only_goes_down() public {
        vm.etch(address(FEED), "");
        _assertSet(0.1 ether);
        _assertRefused(CAP_1000_USD, abi.encodeWithSelector(VeltraTrenchFactory.BadFeed.selector));
        _assertSet(1);
        _assertRefused(2, abi.encodeWithSelector(VeltraTrenchFactory.BadFeed.selector));
        vm.prank(stranger);
        vm.expectRevert(VeltraTrenchFactory.NotAdmin.selector);
        live.setBetaCap(1);
    }

    /// @dev ETH rose, so the cap in force is worth $2,500. A usable price is always checked, for a lower cap too. With
    ///      no price that lower cap passes: it still lets in less than the one in force.
    function test_a_lower_cap_is_checked_when_there_is_a_price() public {
        FEED.setPrice(5000e8);
        _assertRefused(0.3 ether, abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, 1500e18));
        FEED.setReverts(true);
        _assertSet(0.3 ether);
        FEED.setReverts(false);
        _assertRefused(0.25 ether, abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, 1250e18));
        _assertAccepted(0.2 ether);
    }

    /// @dev A feed call that uses up its gas, as it would when the caller sends too little, counts as no price. That
    ///      raises nothing.
    function test_a_feed_call_without_enough_gas_only_lets_the_cap_go_down() public {
        vm.etch(address(FEED), hex"fe"); // INVALID: takes all the gas it gets
        vm.expectRevert(VeltraTrenchFactory.BadFeed.selector);
        live.setBetaCap{gas: 2_000_000}(CAP_1000_USD);
        vm.expectRevert(VeltraTrenchFactory.BadFeed.selector);
        live.setBetaCap{gas: 2_000_000}(CAP_1000_USD + 1);
        live.setBetaCap{gas: 2_000_000}(CAP_1000_USD - 1);
        assertEq(live.betaCapNative(), CAP_1000_USD - 1);
    }

    // ------------------------------------------------------------------------------------------------ chain guard

    /// @dev 4663 listed as a testnet does not lift the cap there.
    function test_4663_as_an_extra_testnet_id_keeps_the_cap() public {
        uint256[] memory extra = new uint256[](1);
        extra[0] = RobinhoodChain.ID;
        vm.expectRevert(VeltraTrenchFactory.CapRequired.selector);
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), extra);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, 1000.01e18));
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, CAP_1000_01_USD), extra);
        VeltraTrenchFactory f = new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, CAP_1000_USD), extra);
        vm.expectRevert(VeltraTrenchFactory.CapRequired.selector);
        f.setBetaCap(0);
    }

    /// @dev Off Robinhood Chain (anvil, testnets) there is no feed: any cap is allowed and 0 means none, as before.
    function test_other_allowed_chains_need_no_feed() public {
        vm.etch(address(FEED), "");
        vm.chainId(31_337);
        VeltraTrenchFactory local = _deploy(0);
        local.setBetaCap(1_000_000 ether);
        local.setBetaCap(0);
        assertEq(local.betaCapNative(), 0);
    }
}
