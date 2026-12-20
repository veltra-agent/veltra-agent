// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {VeltraProbe} from "../../src/trench/VeltraProbe.sol";
import {PoolRoutes} from "../../src/trench/PoolRoutes.sol";
import {BalanceDeltaLib} from "../../src/trench/IUniswapMinimal.sol";
import {SafeTokenLib} from "../../src/SafeTokenLib.sol";
import {MockWETH} from "../mocks/trench/MockWETH.sol";
import {MockUniV3Factory} from "../mocks/trench/MockV3Factory.sol";
import {MockV3Pool} from "../mocks/trench/MockV3Pool.sol";
import {MockPoolManager} from "../mocks/trench/MockPoolManager.sol";
import {MockTrenchToken, MockHoneypotToken, MockTaxToken} from "../mocks/trench/MockTrenchTokens.sol";

/// @notice VeltraProbe against local mocks put at the official Robinhood Chain addresses. Nothing here reaches a
///         network.
contract VeltraProbeTest is Test {
    address internal constant WETH = RobinhoodChain.WETH;
    address internal constant POOL_MANAGER = RobinhoodChain.V4_POOL_MANAGER;
    address internal constant UNI_V3_FACTORY = RobinhoodChain.V3_FACTORY;

    uint24 internal constant FEE = 3000; // 0.3%
    int24 internal constant SPACING = 60;
    uint256 internal constant POOL_NATIVE = 1000 ether;
    uint256 internal constant POOL_TOKENS = 1_000_000 ether;
    uint256 internal constant PROBE_NATIVE = 100 ether;

    VeltraProbe internal probe;

    function setUp() public {
        vm.etch(WETH, address(new MockWETH()).code);
        vm.etch(UNI_V3_FACTORY, address(new MockUniV3Factory()).code);
        vm.etch(POOL_MANAGER, address(new MockPoolManager()).code);
        probe = new VeltraProbe();
        vm.deal(address(probe), PROBE_NATIVE);
    }

    // ------------------------------------------------------------------------------------------------ helpers

    function _weth() internal pure returns (MockWETH) {
        return MockWETH(payable(WETH));
    }

    function _seedWeth(address to, uint256 amount) internal {
        vm.deal(address(this), amount);
        _weth().deposit{value: amount}();
        _weth().transfer(to, amount);
    }

    /// @dev A seeded pool, registered with the official V3 factory.
    function _v3Pool(MockTrenchToken token) internal returns (MockV3Pool pool) {
        pool = new MockV3Pool(address(token), WETH, FEE, SPACING, UNI_V3_FACTORY);
        _seedWeth(address(pool), POOL_NATIVE);
        token.mint(address(pool), POOL_TOKENS);
        MockUniV3Factory(UNI_V3_FACTORY).setPool(address(token), WETH, FEE, address(pool));
    }

    function _route(PoolRoutes.Venue venue, address token, bool native)
        internal
        pure
        returns (PoolRoutes.Route memory)
    {
        return PoolRoutes.Route({
            venue: venue, token: token, fee: FEE, tickSpacing: SPACING, hooks: address(0), native: native
        });
    }

    function _v4Key(address token, bool native) internal pure returns (MockPoolManager.Key memory key) {
        address nativeSide = native ? address(0) : WETH;
        (address c0, address c1) = nativeSide < token ? (nativeSide, token) : (token, nativeSide);
        key = MockPoolManager.Key({currency0: c0, currency1: c1, fee: FEE, tickSpacing: SPACING, hooks: address(0)});
    }

    /// @dev A seeded v4 pool in the mock PoolManager.
    function _v4Pool(MockTrenchToken token, bool native) internal returns (MockPoolManager.Key memory key) {
        key = _v4Key(address(token), native);
        if (native) vm.deal(POOL_MANAGER, POOL_NATIVE);
        else _seedWeth(POOL_MANAGER, POOL_NATIVE);
        token.mint(POOL_MANAGER, POOL_TOKENS);
        (uint256 r0, uint256 r1) =
            key.currency0 == address(token) ? (POOL_TOKENS, POOL_NATIVE) : (POOL_NATIVE, POOL_TOKENS);
        MockPoolManager(POOL_MANAGER).seed(key, r0, r1);
    }

    /// @dev The mocks' constant-product output, fee in millionths.
    function _out(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) internal pure returns (uint256) {
        uint256 inAfterFee = amountIn * (1e6 - FEE) / 1e6;
        return reserveOut * inAfterFee / (reserveIn + inAfterFee);
    }

    // ------------------------------------------------------------------------------------------------ round trips (V3)

    function test_roundTrip_plain_token_sellOk() public {
        MockTrenchToken token = new MockTrenchToken();
        _v3Pool(token);
        uint256 bought = _out(1 ether, POOL_NATIVE, POOL_TOKENS);

        VeltraProbe.Result memory res = probe.roundTrip(_route(PoolRoutes.Venue.UniV3, address(token), false), 1 ether);

        assertEq(res.tokensOut, bought);
        assertTrue(res.sellOk);
        assertEq(res.sellError.length, 0);
        assertEq(res.nativeBack, _out(bought, POOL_TOKENS - bought, POOL_NATIVE + 1 ether));
        assertGt(res.nativeBack, 0.99 ether); // two 0.3% fees
        assertLt(res.nativeBack, 1 ether);
        assertEq(token.balanceOf(address(probe)), 0, "everything bought was sold");
        assertEq(_weth().balanceOf(address(probe)), res.nativeBack, "ETH back is held as WETH");
        assertEq(address(probe).balance, PROBE_NATIVE - 1 ether, "nativeIn was wrapped");
    }

    function test_roundTrip_honeypot_sellOk_false_with_error() public {
        MockHoneypotToken token = new MockHoneypotToken();
        MockV3Pool pool = _v3Pool(token);
        token.setPool(address(pool));

        VeltraProbe.Result memory res = probe.roundTrip(_route(PoolRoutes.Venue.UniV3, address(token), false), 1 ether);

        assertEq(res.tokensOut, _out(1 ether, POOL_NATIVE, POOL_TOKENS), "the buy works");
        assertFalse(res.sellOk);
        assertEq(res.nativeBack, 0);
        assertEq(res.sellError, abi.encodeWithSelector(SafeTokenLib.TokenCallFailed.selector, address(token)));
        assertEq(token.balanceOf(address(probe)), res.tokensOut, "the failed sell was rolled back");
    }

    function test_roundTrip_tax_token_nativeBack_below_81pct() public {
        MockTaxToken token = new MockTaxToken();
        _v3Pool(token);
        uint256 poolOut = _out(1 ether, POOL_NATIVE, POOL_TOKENS);
        uint256 received = poolOut - poolOut / 10;
        uint256 poolGot = received - received / 10;

        VeltraProbe.Result memory res = probe.roundTrip(_route(PoolRoutes.Venue.UniV3, address(token), false), 1 ether);

        assertEq(res.tokensOut, received, "tokensOut is measured from the balance, after the tax");
        assertTrue(res.sellOk);
        assertEq(res.nativeBack, _out(poolGot, POOL_TOKENS - poolOut, POOL_NATIVE + 1 ether));
        assertLt(res.nativeBack, 0.81 ether);
    }

    // ------------------------------------------------------------------------------------------------ route checks

    function test_route_to_unofficial_pool_reverts_BadRoute() public {
        MockTrenchToken token = new MockTrenchToken();
        // A funded pool that the official factory does not know.
        MockV3Pool rogue = new MockV3Pool(address(token), WETH, FEE, SPACING, address(0xBEEF));
        _seedWeth(address(rogue), POOL_NATIVE);
        token.mint(address(rogue), POOL_TOKENS);

        vm.expectRevert(PoolRoutes.BadRoute.selector);
        probe.roundTrip(_route(PoolRoutes.Venue.UniV3, address(token), false), 1 ether);

        // Registered with Uniswap V3 only, and at one fee tier: no other tier and no v4 pool is reached.
        _v3Pool(token);
        PoolRoutes.Route memory otherTier = _route(PoolRoutes.Venue.UniV3, address(token), false);
        otherTier.fee = 500;
        vm.expectRevert(PoolRoutes.BadRoute.selector);
        probe.roundTrip(otherTier, 1 ether);
        vm.expectRevert(bytes("MockPoolManager: no pool"));
        probe.roundTrip(_route(PoolRoutes.Venue.UniV4, address(token), false), 1 ether);

        // ETH itself and address(0) are not tokens to route to.
        vm.expectRevert(PoolRoutes.BadRoute.selector);
        probe.quoteBuy(_route(PoolRoutes.Venue.UniV3, WETH, false), 1 ether);
        vm.expectRevert(PoolRoutes.BadRoute.selector);
        probe.quoteBuy(_route(PoolRoutes.Venue.UniV4, address(0), true), 1 ether);
    }

    /// @dev The API encodes the venue as a number: 0 is Uniswap V3, 1 is Uniswap v4. Number 1 was Ramses on the old
    ///      chain and 2 was v4, so a route still encoded with 2 must fail, not trade.
    function test_venue_numbers_0_is_v3_and_1_is_v4_and_2_is_refused() public {
        MockTrenchToken token = new MockTrenchToken();
        _v4Pool(token, true);
        uint256 expected = _out(1 ether, POOL_NATIVE, POOL_TOKENS);
        (bool ok, bytes memory ret) = _rawQuoteBuy(0, address(token));
        assertFalse(ok, "0 is V3, and there is no V3 pool");
        assertEq(ret, abi.encodeWithSelector(PoolRoutes.BadRoute.selector));
        (ok, ret) = _rawQuoteBuy(1, address(token));
        assertTrue(ok, "1 is v4");
        assertEq(abi.decode(ret, (uint256)), expected);

        _v3Pool(token);
        for (uint256 venue = 2; venue < 5; ++venue) {
            (ok,) = _rawQuoteBuy(venue, address(token));
            assertFalse(ok, "no such venue");
        }
        (ok, ret) = _rawQuoteBuy(0, address(token));
        assertTrue(ok, "0 is V3");
        assertEq(abi.decode(ret, (uint256)), expected);
    }

    function _rawQuoteBuy(uint256 venue, address token) internal returns (bool ok, bytes memory ret) {
        return address(probe)
            .call(
                abi.encodeWithSelector(
                    VeltraProbe.quoteBuy.selector, venue, token, FEE, SPACING, address(0), true, uint256(1 ether)
                )
            );
    }

    function test_v3_callback_from_unexpected_caller_reverts_NotPool() public {
        vm.expectRevert(PoolRoutes.NotPool.selector);
        probe.uniswapV3SwapCallback(1 ether, 0, "");
    }

    function test_unlockCallback_from_non_pool_manager_reverts() public {
        vm.expectRevert(PoolRoutes.NotPoolManager.selector);
        probe.unlockCallback(abi.encode(uint8(0), bytes("")));
    }

    function test_sellAll_only_from_the_probe_itself() public {
        vm.expectRevert(VeltraProbe.OnlySelf.selector);
        probe.sellAll(_route(PoolRoutes.Venue.UniV3, address(1), false), 1);
    }

    function test_zero_amount_reverts_BadAmount() public {
        MockTrenchToken token = new MockTrenchToken();
        _v3Pool(token);
        vm.expectRevert(PoolRoutes.BadAmount.selector);
        probe.quoteBuy(_route(PoolRoutes.Venue.UniV3, address(token), false), 0);
    }

    // ------------------------------------------------------------------------------------------------ quotes

    function test_quoteBuy_returns_tokens_received() public {
        MockTrenchToken token = new MockTrenchToken();
        _v3Pool(token);
        uint256 got = probe.quoteBuy(_route(PoolRoutes.Venue.UniV3, address(token), false), 2 ether);
        assertEq(got, _out(2 ether, POOL_NATIVE, POOL_TOKENS));
        assertEq(token.balanceOf(address(probe)), got);
    }

    function test_quoteSell_sells_stored_balance() public {
        MockTrenchToken token = new MockTrenchToken();
        _v3Pool(token);
        uint256 amount = 5000 ether;
        // What the API does with a state override: the probe "holds" tokens it never bought.
        vm.store(address(token), keccak256(abi.encode(address(probe), uint256(0))), bytes32(amount));
        assertEq(token.balanceOf(address(probe)), amount);

        uint256 nativeOut = probe.quoteSell(_route(PoolRoutes.Venue.UniV3, address(token), false), amount);

        assertEq(nativeOut, _out(amount, POOL_TOKENS, POOL_NATIVE));
        assertEq(token.balanceOf(address(probe)), 0);
        assertEq(_weth().balanceOf(address(probe)), nativeOut);
    }

    // ------------------------------------------------------------------------------------------------ state

    function test_state_reads_v3_slot0_and_liquidity() public {
        MockTrenchToken token = new MockTrenchToken();
        MockV3Pool pool = _v3Pool(token);
        pool.setSlot0(uint160(3 << 96), -12_345);
        pool.setLiquidity(777e18);

        (uint160 sqrtPriceX96, int24 tick, uint128 liquidity) =
            probe.state(_route(PoolRoutes.Venue.UniV3, address(token), false));
        assertEq(sqrtPriceX96, uint160(3 << 96));
        assertEq(tick, -12_345);
        assertEq(liquidity, 777e18);

        MockTrenchToken other = new MockTrenchToken();
        MockV3Pool second = _v3Pool(other);
        second.setSlot0(uint160(1 << 90), 887_000);
        second.setLiquidity(5);
        (sqrtPriceX96, tick, liquidity) = probe.state(_route(PoolRoutes.Venue.UniV3, address(other), false));
        assertEq(sqrtPriceX96, uint160(1 << 90));
        assertEq(tick, 887_000);
        assertEq(liquidity, 5);
    }

    function test_state_reads_v4_slot0_and_liquidity() public {
        MockTrenchToken token = new MockTrenchToken();
        MockPoolManager.Key memory key = _v4Key(address(token), true);
        MockPoolManager pm = MockPoolManager(POOL_MANAGER);
        pm.setPoolState(pm.poolId(key), uint160(5 << 95), -200_000, 12_345);

        (uint160 sqrtPriceX96, int24 tick, uint128 liquidity) =
            probe.state(_route(PoolRoutes.Venue.UniV4, address(token), true));
        assertEq(sqrtPriceX96, uint160(5 << 95));
        assertEq(tick, -200_000);
        assertEq(liquidity, 12_345);
    }

    // ------------------------------------------------------------------------------------------------ v4

    function test_roundTrip_v4_native_pool_sellOk() public {
        MockTrenchToken token = new MockTrenchToken();
        _v4Pool(token, true);
        uint256 bought = _out(1 ether, POOL_NATIVE, POOL_TOKENS);

        VeltraProbe.Result memory res = probe.roundTrip(_route(PoolRoutes.Venue.UniV4, address(token), true), 1 ether);

        assertEq(res.tokensOut, bought);
        assertTrue(res.sellOk);
        assertEq(res.nativeBack, _out(bought, POOL_TOKENS - bought, POOL_NATIVE + 1 ether));
        assertEq(_weth().balanceOf(address(probe)), res.nativeBack, "native ETH taken is wrapped");
        assertEq(address(probe).balance, PROBE_NATIVE - 1 ether);
        assertEq(POOL_MANAGER.balance, POOL_NATIVE + 1 ether - res.nativeBack);
    }

    function test_roundTrip_v4_weth_pool_sellOk() public {
        MockTrenchToken token = new MockTrenchToken();
        _v4Pool(token, false);
        uint256 bought = _out(1 ether, POOL_NATIVE, POOL_TOKENS);

        VeltraProbe.Result memory res = probe.roundTrip(_route(PoolRoutes.Venue.UniV4, address(token), false), 1 ether);

        assertEq(res.tokensOut, bought);
        assertTrue(res.sellOk);
        assertEq(res.nativeBack, _out(bought, POOL_TOKENS - bought, POOL_NATIVE + 1 ether));
        assertEq(_weth().balanceOf(POOL_MANAGER), POOL_NATIVE + 1 ether - res.nativeBack);
    }

    function test_roundTrip_v4_honeypot_sellOk_false() public {
        MockHoneypotToken token = new MockHoneypotToken();
        _v4Pool(token, true);
        token.setPool(POOL_MANAGER);

        VeltraProbe.Result memory res = probe.roundTrip(_route(PoolRoutes.Venue.UniV4, address(token), true), 1 ether);

        assertGt(res.tokensOut, 0);
        assertFalse(res.sellOk);
        assertEq(res.sellError, abi.encodeWithSelector(SafeTokenLib.TokenCallFailed.selector, address(token)));
    }

    /// @dev A trap that blocks nothing: a v4 pool whose fee is most of the trade. The sell works, and the loss shows it.
    function test_roundTrip_shows_the_loss_of_a_pool_with_a_huge_fee() public {
        MockTrenchToken token = new MockTrenchToken();
        uint24[3] memory fees = [uint24(550_000), 883_690, 999_900];
        for (uint256 i; i < fees.length; ++i) {
            PoolRoutes.Route memory r = _route(PoolRoutes.Venue.UniV4, address(token), true);
            r.fee = fees[i];
            MockPoolManager.Key memory key = _v4Key(address(token), true);
            key.fee = fees[i];
            vm.deal(POOL_MANAGER, POOL_NATIVE);
            token.mint(POOL_MANAGER, POOL_TOKENS);
            MockPoolManager(POOL_MANAGER).seed(key, POOL_NATIVE, POOL_TOKENS);

            VeltraProbe.Result memory res = probe.roundTrip(r, 1 ether);

            assertTrue(res.sellOk);
            uint256 kept = 1e6 - fees[i];
            assertApproxEqRel(res.nativeBack, 1 ether * kept * kept / 1e12, 0.01e18);
            assertLt(res.nativeBack, 0.21 ether, "at least 79% lost");
        }
    }

    function test_balanceDelta_unpacks_signed_halves() public pure {
        int128 a0 = -1234 ether;
        int128 a1 = 98_765;
        // Packs the way v4 does: amount0 in the upper 128 bits, amount1's two's-complement bits in the lower 128.
        // forge-lint: disable-next-line(unsafe-typecast)
        int256 packed = (int256(a0) << 128) | int256(uint256(uint128(a1)));
        (int128 u0, int128 u1) = BalanceDeltaLib.unpack(packed);
        assertEq(u0, a0);
        assertEq(u1, a1);

        // forge-lint: disable-next-line(unsafe-typecast)
        packed = (int256(a1) << 128) | int256(uint256(uint128(a0)));
        (u0, u1) = BalanceDeltaLib.unpack(packed);
        assertEq(u0, a1);
        assertEq(u1, a0);
    }
}
