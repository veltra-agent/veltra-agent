// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Test.sol";
import {IERC20Minimal} from "../../src/IERC20Minimal.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {BalanceDeltaLib} from "../../src/trench/IUniswapMinimal.sol";
import {PoolRoutes} from "../../src/trench/PoolRoutes.sol";
import {VeltraTrenchFactory} from "../../src/trench/VeltraTrenchFactory.sol";
import {VeltraTrenchVault} from "../../src/trench/VeltraTrenchVault.sol";
import {MockFreezableToken} from "../mocks/trench/MockTrenchTokens.sol";
import {TrenchFork} from "./TrenchFork.sol";

interface IForkPoolManager {
    struct Key {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct LiquidityParams {
        int24 tickLower;
        int24 tickUpper;
        int256 liquidityDelta;
        bytes32 salt;
    }

    error SafeCastOverflow();

    function initialize(Key memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function modifyLiquidity(Key memory key, LiquidityParams memory params, bytes calldata hookData)
        external
        returns (int256 callerDelta, int256 feesAccrued);
    function donate(Key memory key, uint256 amount0, uint256 amount1, bytes calldata hookData)
        external
        returns (int256 delta);
    function settle() external payable returns (uint256 paid);
    function sync(address currency) external;
    function take(address currency, address to, uint256 amount) external;
}

interface IForkV3Factory {
    function createPool(address a, address b, uint24 fee) external returns (address pool);
}

interface IForkV3Pool {
    function token0() external view returns (address);
    function initialize(uint160 sqrtPriceX96) external;
    function flash(address recipient, uint256 amount0, uint256 amount1, bytes calldata data) external;
}

IForkPoolManager constant V4 = IForkPoolManager(RobinhoodChain.V4_POOL_MANAGER);

/// @notice A liquidity provider in the real v4 PoolManager, since the vault refuses to be one: one position, plus
///         `donate`. It pays from what it holds and keeps what it is paid.
contract V4Lp {
    IForkPoolManager.Key private _key;
    int24 private immutable _lower;
    int24 private immutable _upper;

    constructor(IForkPoolManager.Key memory key, int24 lower, int24 upper) {
        _key = key;
        (_lower, _upper) = (lower, upper);
    }

    receive() external payable {}

    function modify(int256 liquidityDelta) external {
        V4.unlock(abi.encode(false, liquidityDelta, uint256(0)));
    }

    /// @notice Gives the pool's liquidity these amounts as fees. Anyone can do this in v4.
    function donate(uint256 amount0, uint256 amount1) external {
        V4.unlock(abi.encode(true, int256(amount0), amount1));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(V4));
        (bool donation, int256 a, uint256 b) = abi.decode(data, (bool, int256, uint256));
        int256 delta;
        // casting is safe: a donation's amount0 is encoded from a uint256 below 2^127
        // forge-lint: disable-next-line(unsafe-typecast)
        if (donation) {
            delta = V4.donate(_key, uint256(a), b, "");
        } else {
            (delta,) = V4.modifyLiquidity(_key, IForkPoolManager.LiquidityParams(_lower, _upper, a, 0), "");
        }
        (int128 amount0, int128 amount1) = BalanceDeltaLib.unpack(delta);
        _settle(_key.currency0, amount0);
        _settle(_key.currency1, amount1);
        return "";
    }

    function _settle(address currency, int128 amount) private {
        // casting is safe: each branch makes the amount positive first
        // forge-lint: disable-start(unsafe-typecast)
        if (amount > 0) {
            V4.take(currency, address(this), uint128(amount));
        } else if (amount < 0 && currency == address(0)) {
            V4.settle{value: uint128(-amount)}();
        } else if (amount < 0) {
            V4.sync(currency);
            IERC20Minimal(currency).transfer(address(V4), uint128(-amount));
            V4.settle();
        }
        // forge-lint: disable-end(unsafe-typecast)
    }
}

/// @notice A token's author who mints any amount into a V3 pool as flash-loan fees.
contract V3Flooder {
    address private _token;
    uint256 private _amount;

    function flood(address pool, address token, uint256 amount) external {
        (_token, _amount) = (token, amount);
        IForkV3Pool(pool).flash(address(this), 0, 0, "");
    }

    function uniswapV3FlashCallback(uint256, uint256, bytes calldata) external {
        MockFreezableToken(_token).mint(msg.sender, _amount);
    }
}

/// @notice The trench vault against Robinhood Chain's real v4 PoolManager and Uniswap V3 factory, on a LOCAL fork (see
///         TrenchFork): why it refuses v4 liquidity, the ETH-only close on V3 (also when the token's author floods the
///         pool with fees), and partial fills. The pools of a test token are made on the fork. Skipped unless
///         CHAIN_FORK_RPC is set. Amounts are small, so that the vault fits under the $1,000 cap.
///
///   CHAIN_FORK_RPC=<rpc url> forge test --match-path test/trench/VeltraTrenchVaultExitFork.t.sol -vv
contract VeltraTrenchVaultExitForkTest is TrenchFork {
    IForkV3Factory internal constant UNI_V3_FACTORY = IForkV3Factory(RobinhoodChain.V3_FACTORY);
    /// @dev Where the test token's code goes. LOW is below WETH, so WETH is the pool's second token, and an ETH-only
    ///      range lies below the price. HIGH is above it, like nearly every token on this chain, and the range lies
    ///      above the price, as it always does in a native v4 pool.
    address internal constant LOW = 0x07E5700000000000000000000000000000001234;
    address internal constant HIGH = 0x7E57000000000000000000000000000000001234;
    uint24 internal constant FEE = 10_000;
    int24 internal constant SPACING = 200;
    uint160 internal constant PRICE_ONE = 2 ** 96;
    uint128 internal constant LIQUIDITY = 0.05 ether;
    uint256 internal constant DEPOSIT = 0.03 ether;
    uint256 internal constant MAX_TRADE = 0.01 ether;
    uint256 internal constant SMALL_SELL = 0.001 ether;
    bytes32 internal constant REASON = keccak256("exit fork test");

    // Not plain names: someone may have put code at the address of a well-known test key.
    address internal owner = makeAddr("veltra trench fork: owner");
    address internal operator = makeAddr("veltra trench fork: operator");
    VeltraTrenchVault internal vault;

    function setUp() public {
        if (!_fork()) return;
        VeltraTrenchFactory factory = new VeltraTrenchFactory(
            VeltraTrenchFactory.Config({
                defaultOperator: address(0),
                maxTradeNative: MAX_TRADE,
                maxDailyNative: 5 * MAX_TRADE,
                sellSlippageBps: 1000,
                betaCapNative: 0.1 ether
            }),
            new uint256[](0)
        );
        vm.prank(owner);
        vault = VeltraTrenchVault(payable(factory.createVaultWithOperator(operator)));
        vm.deal(owner, DEPOSIT);
        vm.prank(owner);
        (bool ok,) = address(vault).call{value: DEPOSIT}("");
        assertTrue(ok, "deposit");
    }

    // ------------------------------------------------------------------------------------------------ helpers

    /// @dev A new pool of the test token at 1 ETH = 1 token, from the real V3 factory.
    function _newV3Pool(address token) internal returns (PoolRoutes.Route memory r, address pool) {
        vm.etch(token, address(new MockFreezableToken()).code);
        r = PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV3,
            token: token,
            fee: FEE,
            tickSpacing: SPACING,
            hooks: address(0),
            native: false
        });
        pool = UNI_V3_FACTORY.createPool(token, WETH, FEE);
        IForkV3Pool(pool).initialize(PRICE_ONE);
    }

    /// @dev The same in the real v4 PoolManager, with `lp` holding its only liquidity. The token is LOW.
    function _newV4Pool(bool native) internal returns (PoolRoutes.Route memory r, V4Lp lp) {
        vm.etch(LOW, address(new MockFreezableToken()).code);
        r = PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV4, token: LOW, fee: FEE, tickSpacing: SPACING, hooks: address(0), native: native
        });
        V4.initialize(_v4Key(native), PRICE_ONE);
        (int24 lower, int24 upper) = _nextToThePrice(r);
        lp = new V4Lp(_v4Key(native), lower, upper);
        _giveNative(address(lp), 0.01 ether);
        lp.modify(int256(uint256(LIQUIDITY)));
    }

    function _v4Key(bool native) internal pure returns (IForkPoolManager.Key memory) {
        (address c0, address c1) = native ? (address(0), LOW) : (LOW, WETH);
        return IForkPoolManager.Key(c0, c1, FEE, SPACING, address(0));
    }

    /// @dev Native ETH and WETH, `amount` of each.
    function _giveNative(address to, uint256 amount) internal {
        vm.deal(to, 2 * amount);
        vm.prank(to);
        (bool ok,) = WETH.call{value: amount}("");
        assertTrue(ok, "wrap");
    }

    function _nativeOf(address who) internal view returns (uint256) {
        return who.balance + IERC20Minimal(WETH).balanceOf(who);
    }

    /// @dev The ten spacings next to the price, ETH only.
    function _nextToThePrice(PoolRoutes.Route memory r) internal pure returns (int24 lower, int24 upper) {
        return r.native || WETH < r.token ? (SPACING, SPACING * 11) : (-SPACING * 11, -SPACING);
    }

    /// @dev The only liquidity of a new V3 pool: about 0.0047 ETH of the vault's.
    function _openNextToThePrice(PoolRoutes.Route memory r) internal returns (uint256 id) {
        (int24 lower, int24 upper) = _nextToThePrice(r);
        vm.prank(operator);
        id = vault.openLp(r, lower, upper, LIQUIDITY, MAX_TRADE, REASON);
    }

    /// @dev Gives the vault tokens that the operator did not buy, and has the owner sell them into the pool.
    function _ownerSells(PoolRoutes.Route memory r, uint256 amount) internal {
        MockFreezableToken(r.token).mint(address(vault), amount);
        vm.prank(owner);
        vault.ownerSell(r, amount, 0);
    }

    /// @dev What a normal close by the owner would return now. Changes nothing.
    function _normalClose(uint256 id) internal returns (uint256 nativeOut, uint256 tokensOut) {
        uint256 snapshot = vm.snapshotState();
        vm.prank(owner);
        (nativeOut, tokensOut) = vault.ownerCloseLp(id);
        vm.revertToState(snapshot);
    }

    // ----------------------------------------------------------------------------------------- v4 liquidity

    function testFork_a_tokens_author_can_lock_native_v4_liquidity_so_the_vault_opens_none() public {
        _lockV4Liquidity(true);
    }

    function testFork_a_tokens_author_can_lock_weth_v4_liquidity_so_the_vault_opens_none() public {
        _lockV4Liquidity(false);
    }

    /// @dev Review N1. Two donations of 2^127 - 1 raw units of the token, which its author mints for free, push the
    ///      position's unpaid fees over the int128 that `modifyLiquidity` casts them to. From then on its liquidity
    ///      cannot be taken out, in full or in part, nor its fees collected: the ETH in it is lost. There is no hook
    ///      in this pool. Swaps in it go on as before, so the vault still trades there.
    function _lockV4Liquidity(bool native) internal {
        (PoolRoutes.Route memory r, V4Lp lp) = _newV4Pool(native);
        _ownerSells(r, SMALL_SELL); // the price is now inside the position's range
        int256 all = int256(uint256(LIQUIDITY));

        uint256 snapshot = vm.snapshotState();
        uint256 held = _nativeOf(address(lp));
        lp.modify(-all);
        assertGt(_nativeOf(address(lp)) - held, 0.003 ether, "before: the position closes");
        vm.revertToState(snapshot);

        V4Lp author = new V4Lp(_v4Key(native), 0, 0);
        uint256 most = uint256(uint128(type(int128).max));
        MockFreezableToken(LOW).mint(address(author), 2 * most);
        for (uint256 i; i < 2; ++i) {
            author.donate(native ? 0 : most, native ? most : 0);
        }
        int256[3] memory changes = [-all, int256(-1), int256(0)];
        for (uint256 i; i < 3; ++i) {
            vm.expectRevert(IForkPoolManager.SafeCastOverflow.selector);
            lp.modify(changes[i]);
        }
        _openLpIsRefusedButTradesWork(r);
    }

    function _openLpIsRefusedButTradesWork(PoolRoutes.Route memory r) internal {
        (int24 lower, int24 upper) = _nextToThePrice(r);
        vm.startPrank(operator);
        vm.expectRevert(VeltraTrenchVault.LpNotOnV4.selector);
        vault.openLp(r, lower, upper, LIQUIDITY, MAX_TRADE, REASON);
        uint256 tokens = vault.buy(r, 0.0001 ether, 1, REASON);
        assertGt(vault.sell(r, tokens, vault.sellFloor(r, tokens), REASON), 0);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------------------------------------ ETH-only close

    function testFork_native_only_close_with_weth_as_token0() public {
        _nativeOnlyClose(HIGH);
    }

    function testFork_native_only_close_with_weth_as_token1() public {
        _nativeOnlyClose(LOW);
    }

    function testFork_huge_token_fees_do_not_lock_v3_with_weth_as_token0() public {
        _flood(HIGH);
    }

    function testFork_huge_token_fees_do_not_lock_v3_with_weth_as_token1() public {
        _flood(LOW);
    }

    function _nativeOnlyClose(address token) internal {
        (PoolRoutes.Route memory r, address pool) = _newV3Pool(token);
        assertEq(IForkV3Pool(pool).token0() == WETH, token == HIGH, "token order");
        uint256 id = _openNextToThePrice(r);
        _ownerSells(r, SMALL_SELL);
        _closeWithoutTheToken(r, id);
    }

    /// @dev What locks a v4 position does not lock these: the same author pays over 2^183 raw units of token fees at
    ///      a time (the pool's own fee math overflows a little above that), three times, and both closes still return
    ///      all of the ETH.
    function _flood(address token) internal {
        (PoolRoutes.Route memory r, address pool) = _newV3Pool(token);
        uint256 id = _openNextToThePrice(r);
        _ownerSells(r, SMALL_SELL);
        (uint256 native, uint256 tokens) = _normalClose(id);
        uint256[4] memory sizes = [uint256(2 ** 127 - 1), 2 ** 127, 2 ** 128 - 1e9, 2 ** 183 + 1 ether];
        V3Flooder author = new V3Flooder();
        for (uint256 i; i < sizes.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            for (uint256 j; j < 3; ++j) {
                author.flood(pool, token, sizes[i]);
            }
            (, uint256 flooded) = _normalClose(id);
            assertNotEq(flooded, tokens, "the fees reached the position"); // more or less: they wrap at 2^128
            assertEq(_closeWithoutTheToken(r, id), native, vm.toString(i));
            vm.revertToState(snapshot);
        }
    }

    /// @dev Position `id` holds ETH and some of the token. With every call into the token reverting, the ETH-only
    ///      close returns the same ETH as a normal close would, and frees the slot and the cost.
    function _closeWithoutTheToken(PoolRoutes.Route memory r, uint256 id) internal returns (uint256 nativeOut) {
        (uint256 nativeNormal, uint256 tokensNormal) = _normalClose(id);
        assertGt(nativeNormal, 0, "the position holds ETH");
        assertGt(tokensNormal, 0, "the position holds the token");

        vm.etch(r.token, hex"fe");
        uint256 snapshot = vm.snapshotState();
        vm.prank(owner);
        vm.expectRevert();
        vault.ownerCloseLp{gas: 5_000_000}(id);
        vm.revertToState(snapshot);

        uint256 nativeBefore = vault.nativeBalance();
        vm.prank(owner);
        nativeOut = vault.ownerCloseLpNativeOnly(id);
        assertEq(nativeOut, nativeNormal, "all of the ETH side");
        assertEq(vault.nativeBalance(), nativeBefore + nativeOut);
        assertEq(vault.nativeAtCost(), vault.nativeBalance(), "no cost left behind");
        assertEq(vault.openPositionIds().length, 0);
        assertEq(address(vault).balance, 0, "held as WETH");
    }

    // ------------------------------------------------------------------------------------------------ swaps

    function testFork_partial_fills_v4() public {
        (PoolRoutes.Route memory r,) = _newV4Pool(true);
        _partialFills(r);
    }

    function testFork_partial_fills_uniswap_v3() public {
        (PoolRoutes.Route memory r,) = _newV3Pool(HIGH);
        _openNextToThePrice(r);
        _partialFills(r);
    }

    /// @dev A real pool with about 0.0047 ETH in it takes only part of a 0.05-token sell, then (now holding tokens
    ///      only) only part of a 0.01 ETH buy. The events, `operatorTokens` and the daily limit count what moved.
    function _partialFills(PoolRoutes.Route memory r) internal {
        uint256 native = vault.nativeBalance();
        MockFreezableToken(r.token).mint(address(vault), 0.05 ether);
        vm.recordLogs();
        vm.prank(owner);
        uint256 nativeOut = vault.ownerSell(r, 0.05 ether, 0);
        uint256 sold = 0.05 ether - IERC20Minimal(r.token).balanceOf(address(vault));
        assertGt(sold, 0);
        assertLt(sold, 0.01 ether, "the pool took only part of it");
        assertEq(vault.nativeBalance(), native + nativeOut);
        _assertTradeEvent(VeltraTrenchVault.Sold.selector, sold, nativeOut);

        native = vault.nativeBalance();
        uint256 left = vault.dailyLeft();
        vm.recordLogs();
        vm.prank(operator);
        uint256 tokensOut = vault.buy(r, MAX_TRADE, 1, REASON);
        uint256 spent = native - vault.nativeBalance();
        assertGt(spent, 0);
        assertLt(spent, MAX_TRADE, "the pool took only part of it");
        assertEq(left - vault.dailyLeft(), spent);
        assertEq(vault.operatorTokens(r.token), tokensOut);
        assertEq(address(vault).balance, 0);
        _assertTradeEvent(VeltraTrenchVault.Bought.selector, spent, tokensOut);
    }

    /// @dev The vault's one event with `topic` since `vm.recordLogs` carries these two amounts.
    function _assertTradeEvent(bytes32 topic, uint256 amountIn, uint256 amountOut) internal view {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vault) || logs[i].topics[0] != topic) continue;
            assertEq(logs[i].data, abi.encode(amountIn, amountOut));
            ++found;
        }
        assertEq(found, 1);
    }
}
