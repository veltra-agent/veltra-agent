// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {VeltraTrenchVault} from "../../src/trench/VeltraTrenchVault.sol";
import {PoolRoutes} from "../../src/trench/PoolRoutes.sol";
import {MockWETH} from "../mocks/trench/MockWETH.sol";
import {MockV3Pool} from "../mocks/trench/MockV3Pool.sol";
import {MockTrenchToken} from "../mocks/trench/MockTrenchTokens.sol";
import {MockUniV3Factory} from "../mocks/trench/MockV3Factory.sol";
import {TrenchVaultBase} from "./VeltraTrenchVault.t.sol";

/// @notice Random operator trades and LP moves, attempts by the operator and a stranger to take funds, owner
///         withdrawals and time jumps.
contract TrenchHandler is Test {
    address internal constant WETH = RobinhoodChain.WETH;
    bytes32 internal constant REASON = keccak256("invariant");

    VeltraTrenchVault internal vault;
    MockV3Pool internal pool;
    MockTrenchToken internal token;
    PoolRoutes.Route internal route;
    /// @dev A second, attacker-seeded pool for the same token at a near-zero ETH price.
    PoolRoutes.Route internal badRoute;
    address internal owner;
    address internal operator;
    address internal stranger;
    address internal recipient;

    /// @notice What the owner withdrew to `recipient`.
    uint256 public withdrawnNative;
    uint256 public withdrawnTokens;
    /// @notice Calls that went through, so a run that only ever reverted cannot pass unnoticed.
    uint256 public buys;
    uint256 public sells;
    uint256 public opens;
    /// @notice Tokens a stranger sent straight to the vault.
    uint256 public sentIn;
    /// @notice Operator trades through `badRoute` that went through. Must stay 0.
    uint256 public badTrades;
    /// @notice Buys whose share of the daily limit was not the ETH that left the vault, and operator sells that
    ///         used up another amount of `operatorTokens` than the tokens that left. Must stay 0.
    uint256 public miscounted;

    constructor(
        VeltraTrenchVault vault_,
        MockV3Pool pool_,
        PoolRoutes.Route memory route_,
        PoolRoutes.Route memory badRoute_,
        address[4] memory actors // owner, operator, stranger, recipient
    ) {
        vault = vault_;
        pool = pool_;
        token = MockTrenchToken(route_.token);
        route = route_;
        badRoute = badRoute_;
        (owner, operator, stranger, recipient) = (actors[0], actors[1], actors[2], actors[3]);
    }

    function buy(uint256 amount) external {
        amount = bound(amount, 1e15, 10 ether);
        uint256 left = vault.dailyLeft();
        uint256 native = vault.nativeBalance();
        vm.prank(operator);
        try vault.buy(route, amount, 0, REASON) {
            ++buys;
            if (left - vault.dailyLeft() != native - vault.nativeBalance()) ++miscounted;
        } catch {}
        pool.syncPrice();
    }

    /// @dev Sells part of what the operator may sell (its own buys and LP moves, minus the owner's withdrawals).
    function sell(uint256 fraction) external {
        uint256 held = vault.operatorTokens(address(token));
        if (held == 0) return;
        uint256 amount = held * bound(fraction, 1, 100) / 100;
        if (amount == 0) return;
        uint256 floor = vault.sellFloor(route, amount);
        uint256 tokens = token.balanceOf(address(vault));
        vm.prank(operator);
        try vault.sell(route, amount, floor, REASON) {
            ++sells;
            uint256 sold = tokens - token.balanceOf(address(vault));
            if (held - vault.operatorTokens(address(token)) != sold) ++miscounted;
        } catch {}
        pool.syncPrice();
    }

    /// @dev The pool runs out of liquidity after `maxIn` (so larger trades fill in part), or has plenty again.
    function poolDepth(uint256 maxIn, bool dry) external {
        pool.setMaxFill(dry ? bound(maxIn, 1e14, 1000 ether) : 0);
    }

    /// @dev A compromised operator tries to dump the vault's tokens in the bad pool, and to buy or open there once
    ///         the token is pinned (before that, a bad first buy is the bounded buy-side loss, not tested here).
    function operatorTriesTheBadPool(uint256 amount, uint8 kind) external {
        kind = kind % 3;
        vm.startPrank(operator);
        if (kind == 0) {
            uint256 held = token.balanceOf(address(vault));
            if (held != 0) {
                amount = bound(amount, 1, held);
                try vault.sell(badRoute, amount, vault.sellFloor(badRoute, amount), REASON) {
                    ++badTrades;
                } catch {}
            }
        } else if (vault.routeOf(address(token)).token != address(0)) {
            if (kind == 1) {
                try vault.buy(badRoute, bound(amount, 1, 1 ether), 0, REASON) {
                    ++badTrades;
                } catch {}
            } else {
                (int24 lower, int24 upper) = WETH < address(token) ? (int24(200), int24(2200)) : (-2200, -200);
                try vault.openLp(badRoute, lower, upper, 1e15, 1e15, REASON) {
                    ++badTrades;
                } catch {}
            }
        }
        vm.stopPrank();
    }

    /// @dev Tokens that reach the vault without an operator buy: only the owner may move them.
    function strangerSendsTokens(uint256 amount) external {
        amount = bound(amount, 1, 1000 ether);
        token.mint(address(vault), amount);
        sentIn += amount;
    }

    function ownerSells(uint256 fraction) external {
        uint256 held = token.balanceOf(address(vault));
        uint256 amount = held * bound(fraction, 1, 20) / 100;
        if (amount == 0) return;
        vm.prank(owner);
        vault.ownerSell(route, amount, 0);
        pool.syncPrice();
    }

    function openLp(uint256 shift, uint256 liquidity) external {
        int24 s = int24(int256(bound(shift, 0, 50))) * 60;
        // casting is safe: bounded to [1e15, 2 ether]
        // forge-lint: disable-next-line(unsafe-typecast)
        uint128 l = uint128(bound(liquidity, 1e15, 2 ether));
        (int24 lower, int24 upper) = WETH < address(token) ? (60 + s, 660 + s) : (-660 - s, -60 - s);
        vm.prank(operator);
        try vault.openLp(route, lower, upper, l, l, REASON) {
            ++opens;
        } catch {}
    }

    function closeLp(uint256 pick) external {
        uint256[] memory ids = vault.openPositionIds();
        if (ids.length == 0) return;
        vm.prank(operator);
        vault.closeLp(ids[pick % ids.length], REASON);
    }

    function claimLp(uint256 pick) external {
        uint256[] memory ids = vault.openPositionIds();
        if (ids.length == 0) return;
        vm.prank(operator);
        vault.claimLp(ids[pick % ids.length]);
    }

    function operatorOrStrangerTriesToTake(uint256 amount, bool asOperator) external {
        address who = asOperator ? operator : stranger;
        vm.startPrank(who);
        try vault.withdraw(WETH, amount, who) {} catch {}
        try vault.withdraw(address(0), amount, who) {} catch {}
        try vault.withdraw(address(token), amount, who) {} catch {}
        try vault.ownerSell(route, amount, 0) {} catch {}
        try vault.uniswapV3SwapCallback(int256(bound(amount, 1, 1e30)), int256(bound(amount, 1, 1e30)), "") {} catch {}
        try vault.uniswapV3MintCallback(amount, amount, "") {} catch {}
        try vault.unlockCallback(abi.encode(uint8(0), bytes(""))) {} catch {}
        try vault.setOperator(who) {} catch {}
        vm.stopPrank();
    }

    /// @dev At most a tenth of the holding per call, so a run keeps something to trade with.
    function ownerWithdraws(uint256 amount, uint8 kind) external {
        kind = kind % 3;
        if (kind == 2) {
            uint256 held = token.balanceOf(address(vault));
            if (held == 0) return;
            amount = bound(amount, 1, held / 10 + 1);
            vm.prank(owner);
            vault.withdraw(address(token), amount, recipient);
            withdrawnTokens += amount;
        } else {
            uint256 held = MockWETH(payable(WETH)).balanceOf(address(vault));
            if (held == 0) return;
            amount = bound(amount, 1, held / 10 + 1);
            vm.prank(owner);
            vault.withdraw(kind == 0 ? WETH : address(0), amount, recipient);
            withdrawnNative += amount;
        }
    }

    function wait(uint256 secondsAhead) external {
        vm.warp(block.timestamp + bound(secondsAhead, 1, 6 hours));
    }
}

/// @notice The token sorts below WETH, so WETH is token1.
contract VeltraTrenchVaultInvariantTest is TrenchVaultBase {
    TrenchHandler internal handler;
    uint256 internal totalNative;
    uint256 internal totalTokens;
    MockV3Pool internal badPool;
    PoolRoutes.Route internal badRoute;

    function setUp() public override {
        super.setUp();
        badPool = new MockV3Pool(address(token), WETH, 10_000, 200, UNI_V3_FACTORY);
        _seedWeth(address(badPool), 1e9);
        token.mint(address(badPool), POOL_TOKENS);
        MockUniV3Factory(UNI_V3_FACTORY).setPool(address(token), WETH, 10_000, address(badPool));
        badPool.syncPrice();
        badRoute = PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV3,
            token: address(token),
            fee: 10_000,
            tickSpacing: 200,
            hooks: address(0),
            native: false
        });
        handler = new TrenchHandler(vault, pool, _uni(), badRoute, [owner, operator, stranger, recipient]);
        totalNative = _vaultWeth() + _weth().balanceOf(address(pool)) + _weth().balanceOf(address(badPool));
        totalTokens = token.balanceOf(address(pool)) + token.balanceOf(address(badPool));
        targetContract(address(handler));
    }

    /// @notice Value only leaves the vault through the owner's `withdraw`: every unit of ETH and token is in the
    ///         vault, in the pool (traded for value at the pool's price), or with the owner's recipient, and the
    ///         recipient holds exactly what the owner withdrew.
    function invariant_value_only_leaves_through_the_owners_withdraw() public view {
        uint256 recipientNative = _weth().balanceOf(recipient) + recipient.balance;
        uint256 poolsNative = _weth().balanceOf(address(pool)) + _weth().balanceOf(address(badPool));
        uint256 poolsTokens = token.balanceOf(address(pool)) + token.balanceOf(address(badPool));
        assertEq(_vaultWeth() + poolsNative + recipientNative, totalNative, "ETH leaked");
        assertEq(_vaultTokens() + poolsTokens + token.balanceOf(recipient), totalTokens + handler.sentIn(), "tokens");
        assertEq(recipientNative, handler.withdrawnNative(), "ETH out not via withdraw");
        assertEq(token.balanceOf(recipient), handler.withdrawnTokens(), "tokens out not via withdraw");
    }

    function invariant_operator_and_stranger_never_get_anything() public view {
        assertEq(_weth().balanceOf(operator) + operator.balance, 0);
        assertEq(_weth().balanceOf(stranger) + stranger.balance, 0);
        assertEq(token.balanceOf(operator) + token.balanceOf(stranger), 0);
        assertEq(vault.operator(), operator);
        assertEq(address(vault).balance, 0);
    }

    /// @notice The handler's trades really go through (they are wrapped in try/catch, so a broken path would
    ///         otherwise only show up as a run that never trades).
    function test_handler_actions_go_through() public {
        handler.buy(1 ether);
        handler.sell(50);
        handler.openLp(0, 1 ether);
        handler.claimLp(0);
        handler.closeLp(0);
        handler.ownerWithdraws(1 ether, 0);
        handler.ownerWithdraws(1 ether, 1);
        handler.ownerWithdraws(1, 2);
        handler.strangerSendsTokens(5 ether);
        handler.buy(1 ether);
        handler.operatorTriesTheBadPool(1 ether, 0);
        handler.operatorTriesTheBadPool(1 ether, 1);
        handler.operatorTriesTheBadPool(1 ether, 2);
        assertEq(handler.badTrades(), 0);
        handler.ownerSells(20);
        assertEq(handler.buys(), 2);
        assertEq(handler.sells(), 1);
        assertEq(handler.opens(), 1);
        assertEq(vault.openPositionIds().length, 0);
        assertGt(handler.withdrawnNative(), 0);
        assertGt(handler.withdrawnTokens(), 0);
    }

    /// @notice The operator can never sell more than the vault holds, the token stays pinned to the route the
    ///         operator first used, and no operator trade through the attacker's pool ever goes through (the handler
    ///         tries sells there all along, and buys and LP opens once the token is pinned).
    function invariant_operator_tokens_are_backed_and_the_route_stays_pinned() public view {
        assertLe(vault.operatorTokens(address(token)), _vaultTokens());
        PoolRoutes.Route memory r = vault.routeOf(address(token));
        assertTrue(r.token == address(0) || keccak256(abi.encode(r)) == keccak256(abi.encode(_uni())), "re-pinned");
        assertEq(handler.badTrades(), 0, "traded through the bad pool");
        assertEq(token.balanceOf(address(badPool)), POOL_TOKENS, "tokens dumped in the bad pool");
    }

    /// @notice The daily limit and `operatorTokens` move by what really left the vault, also when a pool fills a
    ///         trade only in part.
    function invariant_trades_count_what_really_moved() public view {
        assertEq(handler.miscounted(), 0);
    }

    function invariant_window_never_exceeds_the_daily_limit() public view {
        (uint256 spent, uint256 sells) = vault.spentInWindow();
        assertLe(spent, vault.maxDailyNative());
        assertLe(sells, vault.maxSellsPerDay());
        assertLe(vault.openPositionIds().length, vault.MAX_POSITIONS());
    }
}

/// @notice The usual order on Robinhood Chain: WETH is token0.
contract VeltraTrenchVaultInvariantWethToken0Test is VeltraTrenchVaultInvariantTest {
    function _tokenAddress() internal pure override returns (address) {
        return HIGH_TOKEN;
    }
}
