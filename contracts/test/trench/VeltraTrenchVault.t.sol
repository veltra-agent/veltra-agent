// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {VeltraTrenchVault} from "../../src/trench/VeltraTrenchVault.sol";
import {VeltraTrenchFactory, VeltraTrenchVaultDeployer} from "../../src/trench/VeltraTrenchFactory.sol";
import {PoolRoutes} from "../../src/trench/PoolRoutes.sol";
import {ReentrancyGuard} from "../../src/ReentrancyGuard.sol";
import {MockWETH} from "../mocks/trench/MockWETH.sol";
import {MockUniV3Factory} from "../mocks/trench/MockV3Factory.sol";
import {MockV3Pool} from "../mocks/trench/MockV3Pool.sol";
import {MockPoolManager} from "../mocks/trench/MockPoolManager.sol";
import {MockTrenchToken, MockFreezableToken} from "../mocks/trench/MockTrenchTokens.sol";

/// @notice A vault owner that makes one more call to the vault while it is being paid native ETH.
contract ReenteringOwner {
    bytes private _next;
    /// @notice What that call returned. Empty if it went through and returned nothing, or was never made.
    bytes public result;

    function withdrawThen(VeltraTrenchVault vault, bytes calldata next) external {
        _next = next;
        result = "";
        vault.withdraw(address(0), 1, address(this));
    }

    receive() external payable {
        if (_next.length == 0) return;
        bytes memory next = _next;
        delete _next;
        (, result) = msg.sender.call(next);
    }
}

/// @notice Shared setup: mocks at the official Robinhood Chain addresses (vm.etch), a factory, and one funded vault.
///         Nothing here reaches a network.
abstract contract TrenchVaultBase is Test {
    address internal constant WETH = RobinhoodChain.WETH;
    address internal constant POOL_MANAGER = RobinhoodChain.V4_POOL_MANAGER;
    address internal constant UNI_V3_FACTORY = RobinhoodChain.V3_FACTORY;
    /// @dev Token addresses below and above WETH, so both pool orientations are tested. WETH's address starts with
    ///      0x0B on this chain, so for almost every real token WETH is token0.
    address internal constant LOW_TOKEN = 0x0100000000000000000000000000000000000001;
    address internal constant HIGH_TOKEN = 0xF000000000000000000000000000000000000001;

    uint24 internal constant FEE = 3000; // 0.3%
    int24 internal constant SPACING = 60;
    uint256 internal constant POOL_NATIVE = 1000 ether;
    uint256 internal constant POOL_TOKENS = 1_000_000 ether; // 1 ETH = 1,000 tokens
    uint256 internal constant VAULT_NATIVE = 100 ether;
    uint256 internal constant MAX_TRADE = 10 ether;
    uint256 internal constant MAX_DAILY = 30 ether;
    uint16 internal constant SLIPPAGE_BPS = 1000;
    bytes32 internal constant REASON = keccak256("decision-1");

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal stranger = makeAddr("stranger");
    address internal recipient = makeAddr("recipient");

    VeltraTrenchFactory internal factory;
    VeltraTrenchVault internal vault;
    MockTrenchToken internal token;
    MockV3Pool internal pool;

    function setUp() public virtual {
        vm.etch(WETH, address(new MockWETH()).code);
        vm.etch(UNI_V3_FACTORY, address(new MockUniV3Factory()).code);
        vm.etch(POOL_MANAGER, address(new MockPoolManager()).code);

        factory = new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), new uint256[](0));
        vm.prank(owner);
        vault = VeltraTrenchVault(payable(factory.createVaultWithOperator(operator)));

        token = _tokenAt(_tokenAddress());
        pool = _v3Pool(token);

        vm.deal(owner, VAULT_NATIVE);
        vm.prank(owner);
        (bool ok,) = address(vault).call{value: VAULT_NATIVE}("");
        assertTrue(ok);
    }

    // ------------------------------------------------------------------------------------------------ helpers

    /// @dev Where the shared token lives, and so which side of the pool WETH is on.
    function _tokenAddress() internal pure virtual returns (address) {
        return LOW_TOKEN;
    }

    function _cfg(uint16 slippageBps, uint256 capNative) internal pure returns (VeltraTrenchFactory.Config memory) {
        return VeltraTrenchFactory.Config({
            defaultOperator: address(0),
            maxTradeNative: MAX_TRADE,
            maxDailyNative: MAX_DAILY,
            sellSlippageBps: slippageBps,
            betaCapNative: capNative
        });
    }

    /// @dev Sends native ETH to the vault from `from`; returns the call's success and revert data.
    function _deposit(address from, uint256 amount) internal returns (bool ok, bytes memory ret) {
        vm.deal(from, from.balance + amount);
        vm.prank(from);
        (ok, ret) = address(vault).call{value: amount}("");
    }

    function _weth() internal pure returns (MockWETH) {
        return MockWETH(payable(WETH));
    }

    function _pm() internal pure returns (MockPoolManager) {
        return MockPoolManager(POOL_MANAGER);
    }

    function _tokenAt(address at) internal returns (MockTrenchToken) {
        vm.etch(at, address(new MockTrenchToken()).code);
        return MockTrenchToken(at);
    }

    function _seedWeth(address to, uint256 amount) internal {
        vm.deal(address(this), amount);
        _weth().deposit{value: amount}();
        _weth().transfer(to, amount);
    }

    /// @dev A seeded pool registered with the official V3 factory, its slot0 price set from its reserves and its tick
    ///      at 0.
    function _v3Pool(MockTrenchToken t) internal returns (MockV3Pool p) {
        p = new MockV3Pool(address(t), WETH, FEE, SPACING, UNI_V3_FACTORY);
        _seedWeth(address(p), POOL_NATIVE);
        t.mint(address(p), POOL_TOKENS);
        MockUniV3Factory(UNI_V3_FACTORY).setPool(address(t), WETH, FEE, address(p));
        p.syncPrice();
    }

    function _v3Route(MockTrenchToken t) internal pure returns (PoolRoutes.Route memory r) {
        r = PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV3,
            token: address(t),
            fee: FEE,
            tickSpacing: SPACING,
            hooks: address(0),
            native: false
        });
    }

    function _uni() internal view returns (PoolRoutes.Route memory) {
        return _v3Route(token);
    }

    function _buy(uint256 nativeIn) internal returns (uint256 tokensOut) {
        vm.prank(operator);
        tokensOut = vault.buy(_uni(), nativeIn, 0, REASON);
        pool.syncPrice();
    }

    /// @dev A range of `width` spacings that needs only ETH at the pool's tick 0: above the price when WETH is
    ///      token0, below it when WETH is token1.
    function _nativeRange(address t) internal pure returns (int24 lower, int24 upper) {
        if (WETH < t) return (SPACING, SPACING * 11);
        return (-SPACING * 11, -SPACING);
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        y = x;
        uint256 z = (x + 1) / 2;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }

    function _vaultTokens() internal view returns (uint256) {
        return token.balanceOf(address(vault));
    }

    function _vaultWeth() internal view returns (uint256) {
        return _weth().balanceOf(address(vault));
    }
}

contract VeltraTrenchVaultTest is TrenchVaultBase {
    // -------------------------------------------------------------------------------------------- construction

    function test_vault_is_set_up_by_the_factory() public view {
        assertEq(vault.owner(), owner);
        assertEq(vault.factory(), address(factory));
        assertEq(factory.deployer().factory(), address(factory));
        assertEq(vault.operator(), operator);
        assertEq(vault.maxTradeNative(), MAX_TRADE);
        assertEq(vault.maxDailyNative(), MAX_DAILY);
        assertEq(vault.maxSellSlippageBps(), SLIPPAGE_BPS);
        assertEq(vault.maxSellsPerDay(), 50);
        assertEq(vault.MAX_POSITIONS(), 20);
        assertEq(vault.MAX_SELL_SLIPPAGE_BPS(), 3000);
        assertFalse(vault.paused());
        // The deposit was wrapped.
        assertEq(_vaultWeth(), VAULT_NATIVE);
        assertEq(address(vault).balance, 0);
        assertEq(vault.nativeBalance(), VAULT_NATIVE);
        assertEq(vault.dailyLeft(), MAX_DAILY);
    }

    function test_only_the_factory_can_use_its_deployer() public {
        VeltraTrenchVaultDeployer d = factory.deployer();
        vm.prank(stranger);
        vm.expectRevert(VeltraTrenchVaultDeployer.NotFactory.selector);
        d.deploy(stranger, stranger, MAX_TRADE, MAX_DAILY, SLIPPAGE_BPS);
    }

    /// @dev M2: a vault created outside the factory, naming a factory that has no beta cap, takes no deposits.
    function test_a_vault_outside_the_factory_takes_no_deposits() public {
        VeltraTrenchVault loose = new VeltraTrenchVault(stranger, owner, operator, MAX_TRADE, MAX_DAILY, SLIPPAGE_BPS);
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        (bool ok,) = address(loose).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function test_constructor_rejects_zero_owner_and_bad_limits() public {
        vm.expectRevert(VeltraTrenchVault.ZeroAddress.selector);
        new VeltraTrenchVault(address(0), owner, operator, MAX_TRADE, MAX_DAILY, SLIPPAGE_BPS);
        vm.expectRevert(VeltraTrenchVault.ZeroAddress.selector);
        new VeltraTrenchVault(address(factory), address(0), operator, MAX_TRADE, MAX_DAILY, SLIPPAGE_BPS);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        new VeltraTrenchVault(address(factory), owner, operator, MAX_TRADE, MAX_DAILY, 0);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        new VeltraTrenchVault(address(factory), owner, operator, MAX_TRADE, MAX_DAILY, 3001);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        new VeltraTrenchVault(address(factory), owner, operator, 1e27 + 1, MAX_DAILY, SLIPPAGE_BPS);
    }

    function test_deposit_wraps_and_emits_Deposited() public {
        vm.deal(stranger, 1 ether);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.Deposited(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok,) = address(vault).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(_vaultWeth(), VAULT_NATIVE + 1 ether);
    }

    // ------------------------------------------------------------------------------------------------- roles

    function test_operator_cannot_withdraw() public {
        vm.startPrank(operator);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.withdraw(WETH, 1 ether, operator);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.withdraw(address(0), 1 ether, operator);
        vm.stopPrank();
        assertEq(_weth().balanceOf(operator), 0);
        assertEq(operator.balance, 0);
    }

    function test_operator_cannot_call_owner_functions() public {
        _buy(1 ether);
        vm.startPrank(operator);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.ownerSell(_uni(), 1, 0);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.ownerCloseLp(1);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.setLimits(1e27, 1e27, 3000, 1000);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.setOperator(stranger);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.setPaused(false);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.setHookAllowed(address(0xBEEF), true);
        vm.stopPrank();
    }

    function test_operator_cannot_transfer_through_the_callbacks() public {
        _buy(1 ether);
        vm.startPrank(operator);
        vm.expectRevert(PoolRoutes.NotPool.selector);
        vault.uniswapV3SwapCallback(1 ether, 1 ether, "");
        vm.expectRevert(PoolRoutes.NotPool.selector);
        vault.uniswapV3MintCallback(1 ether, 1 ether, "");
        vm.expectRevert(PoolRoutes.NotPoolManager.selector);
        vault.unlockCallback(abi.encode(uint8(0), bytes("")));
        vm.stopPrank();
        assertEq(_weth().balanceOf(operator), 0);
        assertEq(token.balanceOf(operator), 0);
    }

    function test_trades_land_in_the_vault_not_with_the_operator() public {
        uint256 out = _buy(1 ether);
        assertEq(_vaultTokens(), out);
        assertEq(token.balanceOf(operator), 0);
        uint256 floor = vault.sellFloor(_uni(), out);
        vm.prank(operator);
        uint256 back = vault.sell(_uni(), out, floor, REASON);
        assertEq(_vaultWeth(), VAULT_NATIVE - 1 ether + back);
        assertEq(_weth().balanceOf(operator), 0);
    }

    function test_stranger_cannot_trade() public {
        vm.startPrank(stranger);
        vm.expectRevert(VeltraTrenchVault.NotOperator.selector);
        vault.buy(_uni(), 1 ether, 0, REASON);
        vm.expectRevert(VeltraTrenchVault.NotOperator.selector);
        vault.sell(_uni(), 1, 0, REASON);
        vm.expectRevert(VeltraTrenchVault.NotOperator.selector);
        vault.openLp(_uni(), -600, -60, 1 ether, 1 ether, REASON);
        vm.expectRevert(VeltraTrenchVault.NotOperator.selector);
        vault.closeLp(1, REASON);
        vm.expectRevert(VeltraTrenchVault.NotOperator.selector);
        vault.claimLp(1);
        vm.stopPrank();
    }

    function test_owner_replaces_and_removes_the_operator() public {
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.OperatorChanged(stranger);
        vm.prank(owner);
        vault.setOperator(stranger);
        vm.prank(operator);
        vm.expectRevert(VeltraTrenchVault.NotOperator.selector);
        vault.buy(_uni(), 1 ether, 0, REASON);
        vm.prank(stranger);
        vault.buy(_uni(), 1 ether, 0, REASON);

        vm.prank(owner);
        vault.setOperator(address(0));
        vm.prank(stranger);
        vm.expectRevert(VeltraTrenchVault.NotOperator.selector);
        vault.buy(_uni(), 1 ether, 0, REASON);
    }

    // --------------------------------------------------------------------------------------------------- buy

    function test_buy_emits_Bought_with_the_reason() public {
        uint256 expected = pool.amountOut(1 ether, POOL_NATIVE, POOL_TOKENS);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.Bought(address(token), 1 ether, expected, REASON);
        vm.prank(operator);
        uint256 out = vault.buy(_uni(), 1 ether, expected, REASON);
        assertEq(out, expected);
        assertEq(_vaultWeth(), VAULT_NATIVE - 1 ether);
        assertEq(vault.dailyLeft(), MAX_DAILY - 1 ether);
    }

    function test_buy_checks() public {
        vm.startPrank(operator);
        vm.expectRevert(VeltraTrenchVault.MissingReason.selector);
        vault.buy(_uni(), 1 ether, 0, bytes32(0));
        vm.expectRevert(VeltraTrenchVault.ZeroAmount.selector);
        vault.buy(_uni(), 0, 0, REASON);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.TradeTooLarge.selector, MAX_TRADE + 1, MAX_TRADE));
        vault.buy(_uni(), MAX_TRADE + 1, 0, REASON);
        uint256 expected = pool.amountOut(1 ether, POOL_NATIVE, POOL_TOKENS);
        vm.expectRevert(abi.encodeWithSelector(PoolRoutes.InsufficientOutput.selector, expected, expected + 1));
        vault.buy(_uni(), 1 ether, expected + 1, REASON);
        vm.stopPrank();
    }

    function test_buy_through_a_pool_not_from_the_factory_reverts() public {
        PoolRoutes.Route memory r = _uni();
        r.fee = 500; // no pool registered at this fee tier
        vm.prank(operator);
        vm.expectRevert(PoolRoutes.BadRoute.selector);
        vault.buy(r, 1 ether, 0, REASON);
    }

    /// @dev The usual order on this chain: WETH is token0.
    function test_buy_and_sell_at_the_floor_with_WETH_as_token0() public {
        MockTrenchToken high = _tokenAt(HIGH_TOKEN);
        assertLt(uint160(WETH), uint160(address(high)));
        MockV3Pool p = _v3Pool(high);
        PoolRoutes.Route memory r = _v3Route(high);
        vm.prank(operator);
        uint256 tokens = vault.buy(r, 1 ether, 1, REASON);
        assertEq(tokens, p.amountOut(1 ether, POOL_NATIVE, POOL_TOKENS));
        assertEq(_vaultWeth(), VAULT_NATIVE - 1 ether);
        p.syncPrice();
        uint256 floor = vault.sellFloor(r, tokens);
        vm.prank(operator);
        uint256 back = vault.sell(r, tokens, floor, REASON);
        assertGe(back, floor);
        assertEq(_vaultWeth(), VAULT_NATIVE - 1 ether + back);
        assertEq(high.balanceOf(address(vault)), 0);
    }

    /// @dev Venue 2 was v4 on the old chain. No call takes a route with it, also not the owner's.
    function test_a_route_with_an_unknown_venue_number_is_refused() public {
        _seedV4(_v4Route(address(0), false), 1000);
        bytes memory route = abi.encode(uint256(2), address(token), FEE, SPACING, address(0), false);
        bytes[4] memory operatorCalls = [
            bytes.concat(vault.buy.selector, route, abi.encode(1 ether, 0, REASON)),
            bytes.concat(vault.sell.selector, route, abi.encode(1 ether, 0, REASON)),
            bytes.concat(
                vault.openLp.selector, route, abi.encode(-SPACING * 11, -SPACING, uint128(1 ether), 1 ether, REASON)
            ),
            bytes.concat(vault.sellFloor.selector, route, abi.encode(1 ether))
        ];
        for (uint256 i; i < operatorCalls.length; ++i) {
            vm.prank(operator);
            (bool ok,) = address(vault).call(operatorCalls[i]);
            assertFalse(ok, vm.toString(i));
            // The same call with venue 0 gets past the decoding (the sell then fails: nothing was bought yet).
            operatorCalls[i][4 + 31] = 0;
            vm.prank(operator);
            (ok,) = address(vault).call(operatorCalls[i]);
            assertEq(ok, i != 1, vm.toString(i));
        }
        vm.prank(owner);
        (bool sold,) = address(vault).call(bytes.concat(vault.ownerSell.selector, route, abi.encode(1 ether, 0)));
        assertFalse(sold);
    }

    // ------------------------------------------------------------------------------------ rolling daily limit

    function test_daily_limit_covers_buys() public {
        _buy(10 ether);
        _buy(10 ether);
        _buy(10 ether);
        assertEq(vault.dailyLeft(), 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.DailyLimitExceeded.selector, 1, 0));
        vault.buy(_uni(), 1, 0, REASON);
    }

    /// @dev Norce's tumbling window allowed ~2x the limit around its reset. Here a spend at the very end of an hour
    ///      still counts 24 h later, so no 24 h period ever sees more than the limit.
    function test_daily_limit_is_rolling_with_no_double_spend_around_a_reset() public {
        uint256 t0 = 100 hours - 1; // the last second of an hour
        vm.warp(t0);
        _buy(10 ether);
        _buy(10 ether);
        _buy(10 ether);

        // One second later a new hour (and, for a tumbling window, possibly a new day) starts: still nothing left.
        vm.warp(t0 + 1);
        assertEq(vault.dailyLeft(), 0);
        // Up to the end of the 24 h after the spend, nothing can be spent.
        vm.warp(t0 + 24 hours);
        assertEq(vault.dailyLeft(), 0);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.DailyLimitExceeded.selector, 1 ether, 0));
        vault.buy(_uni(), 1 ether, 0, REASON);

        // At most 25 h after it, the spend has left the window.
        vm.warp(t0 + 25 hours);
        assertEq(vault.dailyLeft(), MAX_DAILY);
        _buy(10 ether);
    }

    function testFuzz_no_24h_period_exceeds_the_limit(uint32 start, uint32 gap) public {
        vm.warp(uint256(start) + 1);
        _buy(10 ether);
        _buy(10 ether);
        _buy(10 ether);
        vm.warp(block.timestamp + bound(gap, 0, 24 hours - 1));
        assertEq(vault.dailyLeft(), 0);
    }

    function test_spends_in_different_hours_expire_separately() public {
        vm.warp(10 hours);
        _buy(10 ether);
        vm.warp(20 hours);
        _buy(10 ether);
        assertEq(vault.dailyLeft(), 10 ether);
        vm.warp(10 hours + 25 hours);
        assertEq(vault.dailyLeft(), 20 ether);
        vm.warp(20 hours + 25 hours);
        assertEq(vault.dailyLeft(), MAX_DAILY);
    }

    // ------------------------------------------------------------------------------------------- sell floor

    function test_sellFloor_is_spot_value_minus_slippage_token0() public view {
        // LOW_TOKEN < WETH: the token is token0, price = WETH per token = 1/1000.
        uint256 floor = vault.sellFloor(_uni(), 1000 ether);
        assertApproxEqRel(floor, 0.9 ether, 1e12);
    }

    function test_sellFloor_is_spot_value_minus_slippage_token1() public {
        MockTrenchToken high = _tokenAt(HIGH_TOKEN);
        _v3Pool(high);
        uint256 floor = vault.sellFloor(_v3Route(high), 1000 ether);
        assertApproxEqRel(floor, 0.9 ether, 1e12);
    }

    function test_sell_below_the_floor_reverts() public {
        uint256 tokens = _buy(1 ether);
        uint256 floor = vault.sellFloor(_uni(), tokens);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.BelowSellFloor.selector, floor - 1, floor));
        vault.sell(_uni(), tokens, floor - 1, REASON);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.BelowSellFloor.selector, 0, floor));
        vault.sell(_uni(), tokens, 0, REASON);
    }

    function test_sell_at_the_floor_succeeds_and_emits_Sold() public {
        uint256 tokens = _buy(1 ether);
        uint256 floor = vault.sellFloor(_uni(), tokens);
        uint256 nativeBefore = _vaultWeth();
        vm.expectEmit(true, true, false, false, address(vault));
        emit VeltraTrenchVault.Sold(address(token), tokens, 0, REASON);
        vm.prank(operator);
        uint256 back = vault.sell(_uni(), tokens, floor, REASON);
        assertGe(back, floor);
        assertEq(_vaultWeth(), nativeBefore + back);
        assertEq(_vaultTokens(), 0);
    }

    /// @dev If the pool cannot pay the floor (here: the reserves were drained while slot0 still shows the old
    ///      price), the sell reverts instead of filling below it.
    function test_sell_filling_below_the_floor_reverts() public {
        uint256 tokens = _buy(1 ether);
        // Drain most of the pool's ETH without moving slot0.
        vm.prank(address(pool));
        _weth().transfer(stranger, 900 ether);
        uint256 floor = vault.sellFloor(_uni(), tokens);
        // What the pool would pay, from the same sell without a floor (then undone).
        uint256 snap = vm.snapshotState();
        vm.prank(owner);
        uint256 got = vault.ownerSell(_uni(), tokens, 0);
        vm.revertToState(snap);
        assertLt(got, floor);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(PoolRoutes.InsufficientOutput.selector, got, floor));
        vault.sell(_uni(), tokens, floor, REASON);
        assertEq(_vaultTokens(), tokens);
    }

    function test_sell_floor_uses_the_owner_slippage_setting() public {
        vm.prank(owner);
        vault.setLimits(MAX_TRADE, MAX_DAILY, 3000, 50);
        assertApproxEqRel(vault.sellFloor(_uni(), 1000 ether), 0.7 ether, 1e12);
    }

    function test_sell_floor_on_a_native_v4_pool() public {
        // ETH (address 0) is currency0; price = tokens per ETH = 1000.
        PoolRoutes.Route memory r = _v4Route(address(0), true);
        _seedV4(r, 1000);
        assertApproxEqRel(vault.sellFloor(r, 1000 ether), 0.9 ether, 1e12);
    }

    function test_sell_floor_rejects_an_unpriced_pool() public {
        PoolRoutes.Route memory r = _v4Route(address(0), true);
        vm.expectRevert(PoolRoutes.BadPoolState.selector);
        vault.sellFloor(r, 1000 ether);
    }

    function test_sell_checks() public {
        uint256 tokens = _buy(1 ether);
        vm.startPrank(operator);
        vm.expectRevert(VeltraTrenchVault.MissingReason.selector);
        vault.sell(_uni(), tokens, 1 ether, bytes32(0));
        vm.expectRevert(VeltraTrenchVault.ZeroAmount.selector);
        vault.sell(_uni(), 0, 1 ether, REASON);
        vm.stopPrank();
    }

    function test_sells_per_day_are_limited_on_a_rolling_window() public {
        vm.warp(50 hours);
        vm.prank(owner);
        vault.setLimits(MAX_TRADE, MAX_DAILY, SLIPPAGE_BPS, 2);
        uint256 tokens = _buy(1 ether);
        uint256 part = tokens / 4;
        _sellPart(part);
        _sellPart(part);
        assertEq(vault.sellsLeft(), 0);
        uint256 floor = vault.sellFloor(_uni(), part);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.SellLimitReached.selector, 2));
        vault.sell(_uni(), part, floor, REASON);

        // The owner can still sell.
        vm.prank(owner);
        vault.ownerSell(_uni(), part, 0);

        vm.warp(50 hours + 24 hours);
        assertEq(vault.sellsLeft(), 0);
        vm.warp(50 hours + 25 hours);
        assertEq(vault.sellsLeft(), 2);
        _sellPart(part);
    }

    function test_default_sell_count_is_50() public view {
        assertEq(vault.sellsLeft(), 50);
    }

    function _sellPart(uint256 part) internal {
        uint256 floor = vault.sellFloor(_uni(), part);
        vm.prank(operator);
        vault.sell(_uni(), part, floor, REASON);
        pool.syncPrice();
    }

    // ------------------------------------------------------------------------------------------------- pause

    function test_pause_blocks_the_operator_but_not_the_owner() public {
        uint256 tokens = _buy(1 ether);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.PausedChanged(true);
        vm.prank(owner);
        vault.setPaused(true);

        vm.startPrank(operator);
        vm.expectRevert(VeltraTrenchVault.IsPaused.selector);
        vault.buy(_uni(), 1 ether, 0, REASON);
        vm.expectRevert(VeltraTrenchVault.IsPaused.selector);
        vault.sell(_uni(), tokens, 1, REASON);
        vm.expectRevert(VeltraTrenchVault.IsPaused.selector);
        vault.openLp(_uni(), -600, -60, 1 ether, 1 ether, REASON);
        vm.expectRevert(VeltraTrenchVault.IsPaused.selector);
        vault.closeLp(1, REASON);
        vm.expectRevert(VeltraTrenchVault.IsPaused.selector);
        vault.claimLp(1);
        vm.stopPrank();

        vm.startPrank(owner);
        vault.ownerSell(_uni(), tokens / 2, 0);
        vault.withdraw(address(token), tokens / 4, recipient);
        vault.withdraw(WETH, 1 ether, recipient);
        vault.withdraw(address(0), 2 ether, recipient);
        vm.stopPrank();
        assertEq(token.balanceOf(recipient), tokens / 4);
        assertEq(_weth().balanceOf(recipient), 1 ether);
        assertEq(recipient.balance, 2 ether);
    }

    // ---------------------------------------------------------------------------------------------- withdraw

    function test_withdraw_native_unwraps_and_emits() public {
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.Withdrawn(address(0), recipient, 5 ether);
        vm.prank(owner);
        vault.withdraw(address(0), 5 ether, recipient);
        assertEq(recipient.balance, 5 ether);
        assertEq(_vaultWeth(), VAULT_NATIVE - 5 ether);
    }

    function test_withdraw_checks() public {
        vm.startPrank(owner);
        vm.expectRevert(VeltraTrenchVault.ZeroAddress.selector);
        vault.withdraw(WETH, 1, address(0));
        vm.expectRevert(VeltraTrenchVault.ZeroAmount.selector);
        vault.withdraw(WETH, 0, recipient);
        vm.expectRevert();
        vault.withdraw(address(0), VAULT_NATIVE + 1, recipient);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------------------------------------ limits

    function test_setLimits_bounds_and_event() public {
        vm.startPrank(owner);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        vault.setLimits(MAX_TRADE, MAX_DAILY, 0, 50);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        vault.setLimits(MAX_TRADE, MAX_DAILY, 3001, 50);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        vault.setLimits(MAX_TRADE, 1e27 + 1, 1000, 50);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        vault.setLimits(MAX_TRADE, MAX_DAILY, 1000, 1001);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.LimitsChanged(1 ether, 2 ether, 500, 7);
        vault.setLimits(1 ether, 2 ether, 500, 7);
        vm.stopPrank();
        assertEq(vault.maxTradeNative(), 1 ether);
        assertEq(vault.maxDailyNative(), 2 ether);
        assertEq(vault.maxSellSlippageBps(), 500);
        assertEq(vault.maxSellsPerDay(), 7);
    }

    function test_lowering_the_daily_limit_below_spent_leaves_nothing() public {
        _buy(10 ether);
        vm.prank(owner);
        vault.setLimits(MAX_TRADE, 5 ether, SLIPPAGE_BPS, 50);
        assertEq(vault.dailyLeft(), 0);
    }

    // ------------------------------------------------------------------------------------------------- hooks

    function _v4Route(address hooks, bool native) internal view returns (PoolRoutes.Route memory r) {
        r = PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV4,
            token: address(token),
            fee: FEE,
            tickSpacing: SPACING,
            hooks: hooks,
            native: native
        });
    }

    function _v4Key(PoolRoutes.Route memory r) internal pure returns (MockPoolManager.Key memory key) {
        address nativeSide = r.native ? address(0) : WETH;
        (address c0, address c1) = nativeSide < r.token ? (nativeSide, r.token) : (r.token, nativeSide);
        key =
            MockPoolManager.Key({currency0: c0, currency1: c1, fee: r.fee, tickSpacing: r.tickSpacing, hooks: r.hooks});
    }

    /// @dev Seeds a v4 pool with reserves at `tokensPerNative`, and writes a matching slot0 at tick 0.
    function _seedV4(PoolRoutes.Route memory r, uint256 tokensPerNative)
        internal
        returns (MockPoolManager.Key memory k)
    {
        k = _v4Key(r);
        uint256 native = POOL_NATIVE;
        uint256 tokens = POOL_NATIVE * tokensPerNative;
        token.mint(POOL_MANAGER, tokens);
        if (r.native) vm.deal(POOL_MANAGER, POOL_MANAGER.balance + native);
        else _seedWeth(POOL_MANAGER, native);
        bool nativeIs0 = k.currency0 != r.token;
        (uint256 r0, uint256 r1) = nativeIs0 ? (native, tokens) : (tokens, native);
        _pm().seed(k, r0, r1);
        uint256 sqrtP = _sqrt(r1 * 2 ** 96 / r0) * 2 ** 48;
        // casting to 'uint160' is safe: sqrt(1000 * 2^192) is about 2^101
        // forge-lint: disable-next-line(unsafe-typecast)
        _pm().setPoolState(_pm().poolId(k), uint160(sqrtP), 0, 1);
    }

    function test_a_hooked_pool_needs_the_hook_allowed() public {
        address hook = address(0xBEEF);
        PoolRoutes.Route memory r = _v4Route(hook, true);
        _seedV4(r, 1000);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(PoolRoutes.HookNotAllowed.selector, hook));
        vault.buy(r, 1 ether, 0, REASON);

        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.HookAllowed(hook, true);
        vm.prank(owner);
        vault.setHookAllowed(hook, true);
        assertTrue(vault.hookAllowed(hook));
        vm.prank(operator);
        uint256 out = vault.buy(r, 1 ether, 1, REASON);
        assertGt(out, 0);

        vm.prank(owner);
        vault.setHookAllowed(hook, false);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(PoolRoutes.HookNotAllowed.selector, hook));
        vault.buy(r, 1 ether, 0, REASON);
    }

    function test_a_pool_without_a_hook_is_always_allowed() public {
        PoolRoutes.Route memory r = _v4Route(address(0), false);
        _seedV4(r, 1000);
        vm.prank(operator);
        uint256 out = vault.buy(r, 1 ether, 1, REASON);
        assertEq(_vaultTokens(), out);
        uint256 floor = vault.sellFloor(r, out);
        vm.prank(operator);
        vault.sell(r, out, floor, REASON);
    }

    function test_setHookAllowed_rejects_zero() public {
        vm.prank(owner);
        vm.expectRevert(VeltraTrenchVault.ZeroAddress.selector);
        vault.setHookAllowed(address(0), false);
    }

    // ---------------------------------------------------------------------------------------------------- LP

    function _openLp(PoolRoutes.Route memory r, int24 lower, int24 upper, uint128 liquidity)
        internal
        returns (uint256 id)
    {
        vm.prank(operator);
        id = vault.openLp(r, lower, upper, liquidity, liquidity, REASON);
    }

    function test_openLp_is_one_sided_native() public {
        _buy(1 ether); // the vault holds tokens, which a two-sided add would take
        uint256 tokensBefore = _vaultTokens();
        uint256 nativeBefore = _vaultWeth();
        (int24 lower, int24 upper) = _nativeRange(address(token));

        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.LpOpened(1, address(token), lower, upper, 2 ether, 2 ether, REASON);
        uint256 id = _openLp(_uni(), lower, upper, 2 ether);

        assertEq(id, 1);
        assertEq(_vaultTokens(), tokensBefore);
        assertEq(_vaultWeth(), nativeBefore - 2 ether);
        VeltraTrenchVault.LpPosition memory p = vault.positionOf(id);
        assertTrue(p.open);
        assertEq(p.liquidity, 2 ether);
        assertEq(p.nativeIn, 2 ether);
        assertEq(p.pool, address(pool));
        assertEq(p.route.token, address(token));
        assertEq(vault.openPositionIds().length, 1);
    }

    function test_openLp_needing_the_token_reverts() public {
        uint256 tokens = _buy(1 ether);
        // A range around the current tick needs both sides.
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(PoolRoutes.NotOneSided.selector, tokens, tokens - 1 ether));
        vault.openLp(_uni(), -600, 600, 1 ether, 1 ether, REASON);
        // A range on the token side needs only the token.
        (int24 lower, int24 upper) = _nativeRange(address(token));
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(PoolRoutes.NotOneSided.selector, tokens, tokens - 1 ether));
        vault.openLp(_uni(), -upper, -lower, 1 ether, 1 ether, REASON);
    }

    function test_openLp_checks() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        vm.startPrank(operator);
        vm.expectRevert(VeltraTrenchVault.MissingReason.selector);
        vault.openLp(_uni(), lower, upper, 1 ether, 1 ether, bytes32(0));
        vm.expectRevert(PoolRoutes.BadRange.selector);
        vault.openLp(_uni(), upper, lower, 1 ether, 1 ether, REASON);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.LpCostAboveMax.selector, 2 ether, 1 ether));
        vault.openLp(_uni(), lower, upper, 2 ether, 1 ether, REASON);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.TradeTooLarge.selector, 11 ether, MAX_TRADE));
        vault.openLp(_uni(), lower, upper, 11 ether, 11 ether, REASON);
        vm.stopPrank();
    }

    function test_openLp_counts_against_the_daily_limit() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        _buy(10 ether);
        _buy(10 ether);
        _openLp(_uni(), lower, upper, 6 ether);
        assertEq(vault.dailyLeft(), 4 ether);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.DailyLimitExceeded.selector, 5 ether, 4 ether));
        vault.openLp(_uni(), lower - SPACING, upper, 5 ether, 5 ether, REASON);
    }

    function test_closeLp_returns_principal_and_fees_to_the_vault() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        uint256 id = _openLp(_uni(), lower, upper, 2 ether);
        pool.addFees(address(vault), lower, upper, 3 ether, 3 ether);
        uint256 nativeBefore = _vaultWeth();
        uint256 tokensBefore = _vaultTokens();

        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.LpClosed(id, address(token), 5 ether, 3 ether, REASON);
        vm.prank(operator);
        (uint256 nativeOut, uint256 tokensOut) = vault.closeLp(id, REASON);
        assertEq(nativeOut, 5 ether);
        assertEq(tokensOut, 3 ether);
        assertEq(_vaultWeth(), nativeBefore + 5 ether);
        assertEq(_vaultTokens(), tokensBefore + 3 ether);
        assertFalse(vault.positionOf(id).open);
        assertEq(vault.openPositionIds().length, 0);

        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.NotOpen.selector, id));
        vault.closeLp(id, REASON);
    }

    function test_claimLp_collects_fees_and_keeps_the_position() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        uint256 id = _openLp(_uni(), lower, upper, 2 ether);
        pool.addFees(address(vault), lower, upper, 1 ether, 2 ether);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.LpClaimed(
            id, address(token), WETH < address(token) ? 1 ether : 2 ether, WETH < address(token) ? 2 ether : 1 ether
        );
        vm.prank(operator);
        vault.claimLp(id);
        assertTrue(vault.positionOf(id).open);
        assertEq(vault.positionOf(id).liquidity, 2 ether);
    }

    function test_owner_closes_lp_even_while_paused() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        uint256 id = _openLp(_uni(), lower, upper, 2 ether);
        vm.startPrank(owner);
        vault.setPaused(true);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.LpClosed(id, address(token), 2 ether, 0, bytes32(0));
        vault.ownerCloseLp(id);
        vm.stopPrank();
        assertEq(_vaultWeth(), VAULT_NATIVE);
    }

    function test_at_most_20_open_positions() public {
        vm.prank(owner);
        vault.setLimits(MAX_TRADE, 1000 ether, SLIPPAGE_BPS, 50);
        (int24 lower, int24 upper) = _nativeRange(address(token));
        int24 step = WETH < address(token) ? SPACING : -SPACING;
        for (uint256 i; i < 20; ++i) {
            // casting is safe: i < 20
            // forge-lint: disable-next-line(unsafe-typecast)
            int24 shift = step * int24(int256(i));
            _openLp(_uni(), lower + shift, upper + shift, 1 ether);
        }
        vm.prank(operator);
        vm.expectRevert(VeltraTrenchVault.TooManyPositions.selector);
        vault.openLp(_uni(), lower + step * 20, upper + step * 20, 1 ether, 1 ether, REASON);

        vm.prank(operator);
        vault.closeLp(5, REASON);
        _openLp(_uni(), lower + step * 20, upper + step * 20, 1 ether);
        assertEq(vault.openPositionIds().length, 20);
    }

    function test_the_same_v3_range_cannot_be_opened_twice() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        _openLp(_uni(), lower, upper, 1 ether);
        vm.prank(operator);
        vm.expectRevert(VeltraTrenchVault.DuplicateRange.selector);
        vault.openLp(_uni(), lower, upper, 1 ether, 1 ether, REASON);
    }

    /// @dev The usual order on this chain: WETH is token0, and an ETH-only range lies above the price.
    function test_lp_round_trip_with_WETH_as_token0() public {
        MockTrenchToken t = _tokenAt(HIGH_TOKEN);
        MockV3Pool p = _v3Pool(t);
        PoolRoutes.Route memory r = _v3Route(t);
        (int24 lower, int24 upper) = _nativeRange(address(t));
        assertGt(lower, 0);
        uint256 id = _openLp(r, lower, upper, 1 ether);
        assertEq(p.positionLiquidity(p.positionKey(address(vault), lower, upper)), 1 ether);
        p.addFees(address(vault), lower, upper, 3 ether, 5 ether); // 3 WETH and 5 tokens
        vm.prank(operator);
        (uint256 nativeOut, uint256 tokensOut) = vault.closeLp(id, REASON);
        assertEq(nativeOut, 4 ether);
        assertEq(tokensOut, 5 ether);
        assertEq(p.positionLiquidity(p.positionKey(address(vault), lower, upper)), 0);
    }

    /// @dev Review N1: a token's author can make every later change to a v4 position revert (proved on the fork in
    ///      VeltraTrenchVaultExitFork), so the vault opens none. Trades in the same pools are not affected.
    function test_openLp_refuses_v4_but_v4_trades_still_work() public {
        address hook = address(0xBEEF);
        vm.prank(owner);
        vault.setHookAllowed(hook, true);
        PoolRoutes.Route[3] memory routes =
            [_v4Route(address(0), true), _v4Route(address(0), false), _v4Route(hook, true)];
        for (uint256 i; i < 3; ++i) {
            PoolRoutes.Route memory r = routes[i];
            _seedV4(r, 1000);
            uint256 left = vault.dailyLeft();
            uint256 native = _vaultWeth();
            // An ETH-only range: above the tick if ETH is currency0, below it otherwise.
            (int24 lower, int24 upper) = r.native ? (SPACING, SPACING * 11) : (-SPACING * 11, -SPACING);
            vm.prank(operator);
            vm.expectRevert(VeltraTrenchVault.LpNotOnV4.selector);
            vault.openLp(r, lower, upper, 1 ether, 1 ether, REASON);
            assertEq(vault.lastPositionId(), 0);
            assertEq(vault.routeOf(address(token)).token, address(0), "a refused open pins nothing");
            assertEq(vault.dailyLeft(), left);
            assertEq(_vaultWeth(), native);

            vm.startPrank(operator);
            uint256 tokens = vault.buy(r, 1 ether, 1, REASON);
            vault.sell(r, tokens / 2, vault.sellFloor(r, tokens / 2), REASON);
            vm.expectRevert(VeltraTrenchVault.LpNotOnV4.selector); // pinned by the buy, and still refused
            vault.openLp(r, lower, upper, 1 ether, 1 ether, REASON);
            vm.stopPrank();
            vm.startPrank(owner);
            vault.ownerSell(r, tokens - tokens / 2, 0);
            vault.resetPin(address(token));
            vm.stopPrank();
            assertEq(_vaultTokens(), 0);
        }
    }

    // ------------------------------------------------------------------------------------------ route pinning

    /// @dev A second Uniswap V3 pool for the vault's token (fee tier 1%), registered with the official factory,
    ///      that an attacker seeded at a near-zero ETH price.
    function _mispricedPool() internal returns (PoolRoutes.Route memory r, MockV3Pool p) {
        p = new MockV3Pool(address(token), WETH, 10_000, 200, UNI_V3_FACTORY);
        _seedWeth(address(p), 1e9);
        token.mint(address(p), POOL_TOKENS);
        MockUniV3Factory(UNI_V3_FACTORY).setPool(address(token), WETH, 10_000, address(p));
        p.syncPrice();
        r = PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV3,
            token: address(token),
            fee: 10_000,
            tickSpacing: 200,
            hooks: address(0),
            native: false
        });
    }

    function test_the_first_buy_pins_the_route() public {
        assertEq(vault.routeOf(address(token)).token, address(0));
        uint256 tokens = _buy(1 ether);
        PoolRoutes.Route memory r = vault.routeOf(address(token));
        assertEq(keccak256(abi.encode(r)), keccak256(abi.encode(_uni())));
        assertEq(vault.operatorTokens(address(token)), tokens);
        // Buying again through the same route is fine.
        uint256 more = _buy(1 ether);
        assertEq(vault.operatorTokens(address(token)), tokens + more);
    }

    function test_operator_cannot_sell_through_a_fresh_mispriced_pool() public {
        uint256 tokens = _buy(1 ether);
        (PoolRoutes.Route memory bad,) = _mispricedPool();
        // The floor in that pool is almost nothing, so without the pin the whole holding could be dumped there.
        uint256 floor = vault.sellFloor(bad, tokens);
        assertLt(floor, vault.sellFloor(_uni(), tokens) / 1e6);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.RouteNotPinned.selector, address(token)));
        vault.sell(bad, tokens, floor, REASON);
        assertEq(_vaultTokens(), tokens);
    }

    function test_operator_sells_through_the_pinned_route() public {
        uint256 tokens = _buy(1 ether);
        uint256 floor = vault.sellFloor(_uni(), tokens);
        vm.prank(operator);
        uint256 back = vault.sell(_uni(), tokens, floor, REASON);
        assertGe(back, floor);
        assertEq(vault.operatorTokens(address(token)), 0);
    }

    function test_a_second_route_for_a_pinned_token_reverts() public {
        _buy(1 ether);
        (PoolRoutes.Route memory other,) = _mispricedPool();
        vm.startPrank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.RouteMismatch.selector, address(token)));
        vault.buy(other, 1 ether, 0, REASON);
        (int24 lower, int24 upper) = _nativeRange(address(token));
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.RouteMismatch.selector, address(token)));
        vault.openLp(other, lower, upper, 1 ether, 1 ether, REASON);
        vm.stopPrank();
    }

    function test_an_unpinned_token_is_owner_only() public {
        token.mint(address(vault), 1000 ether); // sent in, never bought by the operator
        uint256 floor = vault.sellFloor(_uni(), 1000 ether);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.RouteNotPinned.selector, address(token)));
        vault.sell(_uni(), 1000 ether, floor, REASON);

        vm.prank(owner);
        uint256 back = vault.ownerSell(_uni(), 1000 ether, 0);
        assertGt(back, 0);
        assertEq(_vaultTokens(), 0);
    }

    function test_tokens_sent_in_after_the_pin_stay_owner_only() public {
        uint256 tokens = _buy(1 ether);
        token.mint(address(vault), 1000 ether);
        uint256 all = tokens + 1000 ether;
        uint256 floor = vault.sellFloor(_uni(), all);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.AboveOperatorTokens.selector, all, tokens));
        vault.sell(_uni(), all, floor, REASON);
        _sellPart(tokens);
        assertEq(_vaultTokens(), 1000 ether);
        assertEq(vault.operatorTokens(address(token)), 0);
    }

    function test_the_owners_sells_and_withdrawals_use_up_operator_tokens_first() public {
        uint256 tokens = _buy(1 ether);
        token.mint(address(vault), 1000 ether);
        vm.startPrank(owner);
        vault.withdraw(address(token), tokens / 4, recipient);
        assertEq(vault.operatorTokens(address(token)), tokens - tokens / 4);
        vault.ownerSell(_uni(), tokens, 0);
        vm.stopPrank();
        assertEq(vault.operatorTokens(address(token)), 0);
    }

    function test_lp_moves_pin_the_route_and_count_as_operator_tokens() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        uint256 id = _openLp(_uni(), lower, upper, 2 ether);
        assertEq(keccak256(abi.encode(vault.routeOf(address(token)))), keccak256(abi.encode(_uni())));
        pool.addFees(address(vault), lower, upper, 1 ether, 1 ether);
        vm.prank(operator);
        vault.claimLp(id);
        assertEq(vault.operatorTokens(address(token)), 1 ether);
        pool.addFees(address(vault), lower, upper, 2 ether, 2 ether);
        vm.prank(operator);
        vault.closeLp(id, REASON);
        assertEq(vault.operatorTokens(address(token)), 3 ether);
        _sellPart(3 ether);
        assertEq(vault.operatorTokens(address(token)), 0);
    }

    // ------------------------------------------------------------------------------------------- pin reset

    function test_only_the_owner_resets_a_pin() public {
        _buy(1 ether);
        vm.prank(operator);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.resetPin(address(token));
        vm.prank(stranger);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.resetPin(address(token));
    }

    function test_after_a_reset_the_operator_cannot_sell_until_it_buys_again() public {
        uint256 tokens = _buy(1 ether);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.PinReset(address(token));
        vm.prank(owner);
        vault.resetPin(address(token));
        assertEq(vault.routeOf(address(token)).token, address(0));
        assertEq(vault.operatorTokens(address(token)), 0);
        assertEq(_vaultTokens(), tokens); // no funds moved

        uint256 floor = vault.sellFloor(_uni(), tokens);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.RouteNotPinned.selector, address(token)));
        vault.sell(_uni(), tokens, floor, REASON);

        uint256 more = _buy(1 ether);
        assertEq(vault.operatorTokens(address(token)), more);
        _sellPart(more);
        assertEq(_vaultTokens(), tokens); // the tokens from before the reset stay the owner's
    }

    function test_a_buy_after_a_reset_pins_a_new_route() public {
        _buy(1 ether);
        (PoolRoutes.Route memory other,) = _mispricedPool();
        vm.prank(owner);
        vault.resetPin(address(token));
        vm.prank(operator);
        uint256 got = vault.buy(other, 1, 0, REASON);
        assertEq(keccak256(abi.encode(vault.routeOf(address(token)))), keccak256(abi.encode(other)));
        assertEq(vault.operatorTokens(address(token)), got);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.RouteMismatch.selector, address(token)));
        vault.buy(_uni(), 1 ether, 0, REASON);
    }

    function test_the_owner_still_sells_and_withdraws_after_a_reset() public {
        uint256 tokens = _buy(1 ether);
        vm.startPrank(owner);
        vault.resetPin(address(token));
        vault.withdraw(address(token), tokens / 2, recipient);
        uint256 back = vault.ownerSell(_uni(), tokens - tokens / 2, 0);
        vm.stopPrank();
        assertGt(back, 0);
        assertEq(token.balanceOf(recipient), tokens / 2);
        assertEq(_vaultTokens(), 0);
    }

    /// @dev Positions opened before a reset keep their stored route: they close through their own pool, and what
    ///      they return counts for the operator under the new pin. (`token` is token0 of `pool`, so fee0 is the
    ///      token side.)
    function _resetAndRepinToTheMispricedPool() internal returns (uint256 got) {
        (PoolRoutes.Route memory other,) = _mispricedPool();
        vm.prank(owner);
        vault.resetPin(address(token));
        vm.prank(operator);
        got = vault.buy(other, 1, 0, REASON);
        assertEq(keccak256(abi.encode(vault.routeOf(address(token)))), keccak256(abi.encode(other)));
    }

    function test_positions_opened_before_a_reset_close_through_their_own_pool() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        uint256 id1 = _openLp(_uni(), lower, upper, 1 ether);
        uint256 id2 = _openLp(_uni(), lower - SPACING, upper - SPACING, 1 ether);
        pool.addFees(address(vault), lower, upper, 2 ether, 0);
        pool.addFees(address(vault), lower - SPACING, upper - SPACING, 3 ether, 0);

        uint256 got = _resetAndRepinToTheMispricedPool();
        uint256 tokensBefore = _vaultTokens();
        vm.prank(operator);
        (, uint256 out) = vault.closeLp(id1, REASON);
        assertEq(out, 2 ether);
        vm.prank(owner);
        (, out) = vault.ownerCloseLp(id2);
        assertEq(out, 3 ether);
        assertEq(_vaultTokens(), tokensBefore + 5 ether);

        // Both closed in their original pool, not in the newly pinned one.
        assertEq(pool.positionLiquidity(pool.positionKey(address(vault), lower, upper)), 0);
        assertEq(pool.positionLiquidity(pool.positionKey(address(vault), lower - SPACING, upper - SPACING)), 0);
        assertFalse(vault.positionOf(id1).open);
        assertFalse(vault.positionOf(id2).open);
        // What they returned counts for the operator, under the new pin.
        assertEq(vault.operatorTokens(address(token)), got + 5 ether);
    }

    // ------------------------------------------------------------------------------ blocked token, ETH out

    function test_owner_gets_the_native_out_of_a_position_whose_token_blocks_transfers() public {
        vm.etch(HIGH_TOKEN, address(new MockFreezableToken()).code);
        MockFreezableToken t = MockFreezableToken(HIGH_TOKEN);
        MockV3Pool p = _v3Pool(MockTrenchToken(HIGH_TOKEN));
        PoolRoutes.Route memory r = _v3Route(MockTrenchToken(HIGH_TOKEN));
        (int24 lower, int24 upper) = _nativeRange(HIGH_TOKEN);
        uint256 id = _openLp(r, lower, upper, 2 ether);
        p.addFees(address(vault), lower, upper, 1 ether, 1 ether); // 1 ETH and 1 token of fees
        t.setFrozen(true);

        vm.prank(owner);
        vm.expectRevert(bytes("MockFreezableToken: frozen"));
        vault.ownerCloseLp(id);

        vm.prank(operator);
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.ownerCloseLpNativeOnly(id);

        uint256 nativeBefore = _vaultWeth();
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.LpClosed(id, HIGH_TOKEN, 3 ether, 0, bytes32(0));
        vm.prank(owner);
        uint256 nativeOut = vault.ownerCloseLpNativeOnly(id);
        assertEq(nativeOut, 3 ether);
        assertEq(_vaultWeth(), nativeBefore + 3 ether);
        assertFalse(vault.positionOf(id).open);
        assertEq(t.balanceOf(address(vault)), 0);
    }

    /// @dev With every call into the token reverting, `balanceOf` too. In both token orders.
    function test_native_only_close_never_calls_the_token() public {
        for (uint256 i; i < 2; ++i) {
            address at = i == 0 ? HIGH_TOKEN : LOW_TOKEN;
            MockTrenchToken t = _tokenAt(at);
            MockV3Pool p = _v3Pool(t);
            (int24 lower, int24 upper) = _nativeRange(at);
            uint256 id = _openLp(_v3Route(t), lower, upper, 2 ether);
            p.addFees(address(vault), lower, upper, 1 ether, 1 ether);
            vm.etch(at, hex"fe");
            vm.prank(owner);
            assertEq(vault.ownerCloseLpNativeOnly(id), 3 ether);
        }
    }

    // ---------------------------------------------------------------------------------------- partial fills

    /// @dev M2: a pool that runs out of liquidity takes less than the trade asked for. What was really spent is what
    ///      the events say and what the limits count.
    function test_a_partly_filled_buy_counts_the_native_it_spent() public {
        pool.setMaxFill(0.6 ether);
        uint256 out = pool.amountOut(0.6 ether, POOL_NATIVE, POOL_TOKENS);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.Bought(address(token), 0.6 ether, out, REASON);
        assertEq(_buy(1 ether), out);
        assertEq(_vaultWeth(), VAULT_NATIVE - 0.6 ether);
        assertEq(vault.dailyLeft(), MAX_DAILY - 0.6 ether);
        assertEq(vault.operatorTokens(address(token)), out);
    }

    /// @dev Review N4: no known pool can do this, but a buy never costs more than the operator asked to spend.
    function test_a_buy_that_takes_more_than_it_asked_for_reverts() public {
        pool.setOvercharge(1);
        vm.prank(operator);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchVault.TradeTooLarge.selector, 1 ether + 1, 1 ether));
        vault.buy(_uni(), 1 ether, 0, REASON);
        assertEq(_vaultWeth(), VAULT_NATIVE);
        assertEq(vault.routeOf(address(token)).token, address(0));
    }

    function test_a_partly_filled_sell_counts_the_tokens_it_sold() public {
        uint256 tokens = _buy(1 ether);
        uint256 filled = tokens * 95 / 100; // within the 10% the floor allows
        pool.setMaxFill(filled);
        uint256 out = pool.amountOut(filled, token.balanceOf(address(pool)), _weth().balanceOf(address(pool)));
        uint256 floor = vault.sellFloor(_uni(), tokens);
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.Sold(address(token), filled, out, REASON);
        vm.prank(operator);
        assertEq(vault.sell(_uni(), tokens, floor, REASON), out);

        // The unsold rest is still the operator's to sell.
        assertEq(_vaultTokens(), tokens - filled);
        assertEq(vault.operatorTokens(address(token)), tokens - filled);
        pool.syncPrice();
        floor = vault.sellFloor(_uni(), tokens - filled);
        vm.prank(operator);
        vault.sell(_uni(), tokens - filled, floor, REASON);
        assertEq(vault.operatorTokens(address(token)), 0);
        assertEq(_vaultTokens(), 0);
    }

    function test_a_partly_filled_owner_sell_counts_the_tokens_it_sold() public {
        uint256 tokens = _buy(1 ether);
        uint256 filled = tokens / 4;
        pool.setMaxFill(filled);
        uint256 out = pool.amountOut(filled, token.balanceOf(address(pool)), _weth().balanceOf(address(pool)));
        vm.expectEmit(address(vault));
        emit VeltraTrenchVault.Sold(address(token), filled, out, bytes32(0));
        vm.prank(owner);
        vault.ownerSell(_uni(), tokens, 0);
        assertEq(_vaultTokens(), tokens - filled);
        assertEq(vault.operatorTokens(address(token)), tokens - filled);
    }

    function test_partly_filled_v4_trades_count_what_moved() public {
        for (uint256 i; i < 2; ++i) {
            PoolRoutes.Route memory r = _v4Route(address(0), i == 0); // native ETH, then WETH
            bytes32 id = _pm().poolId(_seedV4(r, 1000));
            uint256 left = vault.dailyLeft();
            uint256 native = _vaultWeth();
            _pm().setMaxFill(id, 0.6 ether);
            vm.prank(operator);
            uint256 tokens = vault.buy(r, 1 ether, 0, REASON);
            assertEq(_vaultWeth(), native - 0.6 ether);
            assertEq(vault.dailyLeft(), left - 0.6 ether);
            assertEq(address(vault).balance, 0);

            _pm().setMaxFill(id, tokens / 4);
            vm.prank(owner);
            vault.ownerSell(r, tokens, 0);
            assertEq(_vaultTokens(), tokens - tokens / 4);
            assertEq(vault.operatorTokens(address(token)), tokens - tokens / 4);

            vm.startPrank(owner);
            vault.withdraw(address(token), _vaultTokens(), recipient);
            vault.resetPin(address(token));
            vm.stopPrank();
        }
    }

    // ------------------------------------------------------------------------------------- what strangers leave

    /// @dev Anyone may call the PoolManager's `sync`, and a native payment is refused while a token is synced. The real
    ///      one forgets it at the end of the transaction, the mock does not, so here a separate call is enough.
    function test_a_left_over_sync_does_not_block_v4_trades() public {
        address[2] memory synced = [address(token), WETH];
        for (uint256 i; i < 4; ++i) {
            PoolRoutes.Route memory r = _v4Route(address(0), i < 2); // native ETH twice, then WETH twice
            _seedV4(r, 1000);
            vm.prank(stranger);
            _pm().sync(synced[i % 2]);
            vm.prank(operator);
            uint256 tokens = vault.buy(r, 1 ether, 1, REASON);

            vm.prank(stranger);
            _pm().sync(synced[i % 2]);
            vm.prank(owner);
            assertGt(vault.ownerSell(r, tokens, 1), 0);
            assertEq(_vaultTokens(), 0);
            vm.prank(owner);
            vault.resetPin(address(token));
        }
    }

    /// @dev ETH, WETH and tokens left in the pool, the PoolManager or the vault itself change no amount the vault
    ///      counts, and block neither a trade nor an exit.
    function test_stray_funds_do_not_block_or_change_trades_and_exits() public {
        PoolRoutes.Route[3] memory routes = [_uni(), _v4Route(address(0), true), _v4Route(address(0), false)];
        _seedV4(routes[1], 1000);
        _seedV4(routes[2], 1000);
        address[3] memory places = [address(pool), POOL_MANAGER, address(vault)];
        for (uint256 i; i < places.length; ++i) {
            vm.deal(places[i], places[i].balance + 3 ether); // forced in: no `receive` runs
            _seedWeth(places[i], 2 ether);
            token.mint(places[i], 5 ether);
        }

        for (uint256 i; i < routes.length; ++i) {
            uint256 held = _vaultWeth();
            vm.prank(operator);
            uint256 tokens = vault.buy(routes[i], 1 ether, 1, REASON);
            assertEq(_vaultWeth(), held - 1 ether);
            assertEq(_vaultTokens(), 5 ether + tokens);
            assertEq(vault.operatorTokens(address(token)), tokens, "the stray tokens are not the operator's");
            uint256 floor = vault.sellFloor(routes[i], tokens);
            vm.prank(operator);
            uint256 back = vault.sell(routes[i], tokens, floor, REASON);
            assertEq(_vaultWeth(), held - 1 ether + back);
            assertEq(_vaultTokens(), 5 ether);
            assertEq(address(vault).balance, 3 ether, "stray ETH is not spent by a trade");
            vm.prank(owner);
            vault.resetPin(address(token));
        }

        (int24 lower, int24 upper) = _nativeRange(address(token));
        uint256 id = _openLp(routes[0], lower, upper, 2 ether);
        vm.prank(owner);
        vault.ownerCloseLp(id);

        uint256 all = vault.nativeBalance();
        vm.startPrank(owner);
        vault.ownerSell(routes[0], 5 ether, 1);
        vault.withdraw(address(0), all, recipient);
        vault.withdraw(address(0), vault.nativeBalance(), recipient);
        vm.stopPrank();
        assertEq(vault.nativeBalance(), 0);
        assertEq(_vaultTokens(), 0);
    }

    // --------------------------------------------------------------------------------------------- re-entrancy

    /// @dev Review N3: an owner contract gets control while the vault pays it native ETH. It can reach no other
    ///      owner call from there, the ETH-only close included.
    function test_no_owner_call_can_be_re_entered() public {
        ReenteringOwner reentrant = new ReenteringOwner();
        vm.prank(address(reentrant));
        vault = VeltraTrenchVault(payable(factory.createVaultWithOperator(operator)));
        _seedWeth(address(vault), 10 ether);
        (int24 lower, int24 upper) = _nativeRange(address(token));
        uint256 id = _openLp(_uni(), lower, upper, 2 ether);
        _buy(1 ether);

        bytes[10] memory calls = [
            abi.encodeCall(vault.ownerCloseLpNativeOnly, (id)),
            abi.encodeCall(vault.ownerCloseLp, (id)),
            abi.encodeCall(vault.ownerSell, (_uni(), 1 ether, 0)),
            abi.encodeCall(vault.withdraw, (address(0), 1 ether, address(reentrant))),
            abi.encodeCall(vault.withdraw, (address(token), 1 ether, address(reentrant))),
            abi.encodeCall(vault.resetPin, (address(token))),
            abi.encodeCall(vault.setLimits, (1, 1, 1, 1)),
            abi.encodeCall(vault.setOperator, (stranger)),
            abi.encodeCall(vault.setPaused, (true)),
            abi.encodeCall(vault.setHookAllowed, (address(0xBEEF), true))
        ];
        for (uint256 i; i < calls.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            reentrant.withdrawThen(vault, calls[i]);
            assertEq(reentrant.result(), abi.encodeWithSelector(ReentrancyGuard.Reentrancy.selector), vm.toString(i));
            assertTrue(vault.positionOf(id).open);
            vm.revertToState(snapshot);
            // On its own the same call works, so it was the guard that stopped it.
            vm.prank(address(reentrant));
            (bool ok,) = address(vault).call(calls[i]);
            assertTrue(ok, vm.toString(i));
            vm.revertToState(snapshot);
        }
    }

    // ------------------------------------------------------------------------------- disallowed hook, all calls

    function test_a_disallowed_hook_blocks_every_trade() public {
        address hook = address(0xBEEF);
        PoolRoutes.Route memory r = _v4Route(hook, true);
        _seedV4(r, 1000);
        vm.prank(owner);
        vault.setHookAllowed(hook, true);
        vm.prank(operator);
        uint256 tokens = vault.buy(r, 1 ether, 1, REASON);
        vm.prank(owner);
        vault.setHookAllowed(hook, false);

        bytes memory blocked = abi.encodeWithSelector(PoolRoutes.HookNotAllowed.selector, hook);
        vm.expectRevert(blocked);
        vault.sellFloor(r, tokens);
        vm.startPrank(operator);
        vm.expectRevert(blocked);
        vault.buy(r, 1 ether, 1, REASON);
        vm.expectRevert(blocked);
        vault.sell(r, tokens, 1, REASON);
        vm.stopPrank();
        vm.startPrank(owner);
        vm.expectRevert(blocked);
        vault.ownerSell(r, tokens, 0);
        vault.withdraw(address(token), tokens, recipient); // the tokens themselves are never stuck
        vm.stopPrank();
        assertEq(token.balanceOf(recipient), tokens);
    }
}

contract VeltraTrenchFactoryTest is TrenchVaultBase {
    address internal newAdmin = makeAddr("newAdmin");

    function test_admin_is_the_deployer_and_transfer_takes_two_steps() public {
        assertEq(factory.admin(), address(this));

        vm.prank(stranger);
        vm.expectRevert(VeltraTrenchFactory.NotAdmin.selector);
        factory.transferAdmin(stranger);

        vm.expectEmit(address(factory));
        emit VeltraTrenchFactory.AdminTransferStarted(address(this), newAdmin);
        factory.transferAdmin(newAdmin);
        assertEq(factory.admin(), address(this));
        assertEq(factory.pendingAdmin(), newAdmin);

        vm.prank(stranger);
        vm.expectRevert(VeltraTrenchFactory.NotPendingAdmin.selector);
        factory.acceptAdmin();

        vm.expectEmit(address(factory));
        emit VeltraTrenchFactory.AdminTransferred(address(this), newAdmin);
        vm.prank(newAdmin);
        factory.acceptAdmin();
        assertEq(factory.admin(), newAdmin);
        assertEq(factory.pendingAdmin(), address(0));

        vm.expectRevert(VeltraTrenchFactory.NotAdmin.selector);
        factory.setDefaultOperator(stranger);
        vm.prank(newAdmin);
        factory.setDefaultOperator(stranger);
        assertEq(factory.defaultOperator(), stranger);
    }

    function test_a_pending_transfer_can_be_cancelled() public {
        factory.transferAdmin(newAdmin);
        factory.transferAdmin(address(0));
        vm.prank(newAdmin);
        vm.expectRevert(VeltraTrenchFactory.NotPendingAdmin.selector);
        factory.acceptAdmin();
    }

    function test_one_vault_per_owner_with_the_default_limits() public {
        assertEq(factory.vaultOf(owner), address(vault));
        assertEq(factory.vaultCount(), 1);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.AlreadyHasVault.selector, address(vault)));
        factory.createVault();

        factory.setDefaultOperator(operator);
        vm.prank(stranger);
        VeltraTrenchVault v = VeltraTrenchVault(payable(factory.createVault()));
        assertEq(v.owner(), stranger);
        assertEq(v.operator(), operator);
        assertEq(v.maxTradeNative(), MAX_TRADE);
        assertEq(v.maxDailyNative(), MAX_DAILY);
        assertEq(v.maxSellSlippageBps(), SLIPPAGE_BPS);
        assertEq(factory.allVaults(1), address(v));
    }

    function test_the_admin_has_no_power_over_a_vault() public {
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.withdraw(WETH, 1, address(this));
        vm.expectRevert(VeltraTrenchVault.NotOwner.selector);
        vault.setOperator(address(this));
    }

    function test_bad_defaults_revert() public {
        uint256[] memory none = new uint256[](0);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        new VeltraTrenchFactory(_cfg(0, 0), none);
        vm.expectRevert(VeltraTrenchVault.BadLimits.selector);
        new VeltraTrenchFactory(_cfg(3001, 0), none);
    }

    function test_chain_guard() public {
        uint256[] memory none = new uint256[](0);
        vm.chainId(1);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.MainnetDisabled.selector, 1));
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), none);

        vm.chainId(999);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.MainnetDisabled.selector, 999));
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), none);

        // A listed testnet id is allowed; a listed mainnet id is refused even then.
        uint256[] memory sepolia = new uint256[](1);
        sepolia[0] = 11_155_111;
        vm.chainId(11_155_111);
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), sepolia);
        uint256[] memory base = new uint256[](1);
        base[0] = 8453;
        vm.chainId(8453);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.MainnetDisabled.selector, 8453));
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), base);

        // The chain the contracts were first written for is a mainnet like any other now.
        uint256[] memory old = new uint256[](1);
        old[0] = 99_901;
        vm.chainId(99_901);
        assertTrue(factory.isKnownMainnet(99_901));
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.MainnetDisabled.selector, 99_901));
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 1), none);
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.MainnetDisabled.selector, 99_901));
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 1), old);

        vm.chainId(31_337);
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), none);
    }

    /// @dev The vaults are compiled with these addresses, so a factory without them could only make broken vaults.
    function test_a_missing_protocol_contract_is_refused() public {
        address[3] memory needed = [WETH, UNI_V3_FACTORY, POOL_MANAGER];
        for (uint256 i; i < needed.length; ++i) {
            bytes memory code = needed[i].code;
            vm.etch(needed[i], "");
            vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.NoCode.selector, needed[i]));
            new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), new uint256[](0));
            vm.etch(needed[i], code);
        }
        new VeltraTrenchFactory(_cfg(SLIPPAGE_BPS, 0), new uint256[](0));
    }

    // ---------------------------------------------------------------------------------------------- beta cap

    function test_a_zero_cap_off_vault_means_no_cap() public {
        assertEq(factory.betaCapNative(), 0);
        (bool ok,) = _deposit(stranger, 10_000 ether);
        assertTrue(ok);
        assertEq(vault.nativeBalance(), VAULT_NATIVE + 10_000 ether);
    }

    function test_a_deposit_over_the_cap_reverts() public {
        factory.setBetaCap(VAULT_NATIVE + 1 ether);
        (bool ok,) = _deposit(owner, 1 ether);
        assertTrue(ok, "up to the cap is fine");
        bytes memory ret;
        (ok, ret) = _deposit(owner, 1);
        assertFalse(ok);
        assertEq(
            ret,
            abi.encodeWithSelector(
                VeltraTrenchVault.AboveBetaCap.selector, VAULT_NATIVE + 1 ether + 1, VAULT_NATIVE + 1 ether
            )
        );
        assertEq(vault.nativeBalance(), VAULT_NATIVE + 1 ether);
    }

    function test_open_positions_count_at_cost() public {
        (int24 lower, int24 upper) = _nativeRange(address(token));
        vm.prank(operator);
        vault.openLp(_uni(), lower, upper, 2 ether, 2 ether, REASON);
        assertEq(vault.nativeBalance(), VAULT_NATIVE - 2 ether);
        assertEq(vault.nativeAtCost(), VAULT_NATIVE);
        factory.setBetaCap(VAULT_NATIVE);
        (bool ok,) = _deposit(owner, 1);
        assertFalse(ok);
    }

    function test_lowering_the_cap_blocks_deposits_but_never_the_owners_withdraw() public {
        factory.setBetaCap(50 ether); // below what the vault already holds
        (bool ok,) = _deposit(owner, 1);
        assertFalse(ok);

        vm.startPrank(owner);
        vault.withdraw(address(0), 10 ether, recipient); // unwraps: WETH sends native back through receive
        vault.withdraw(WETH, 10 ether, recipient);
        vm.stopPrank();
        assertEq(recipient.balance, 10 ether);
        assertEq(_weth().balanceOf(recipient), 10 ether);

        // Trades are not deposits: a buy and a sell still work above the cap.
        uint256 tokens = _buy(1 ether);
        uint256 floor = vault.sellFloor(_uni(), tokens);
        vm.prank(operator);
        vault.sell(_uni(), tokens, floor, REASON);
    }
}
