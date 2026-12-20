// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {DeployTrench} from "../../script/DeployTrench.s.sol";
import {IERC20Minimal} from "../../src/IERC20Minimal.sol";
import {IPriceFeed} from "../../src/IPriceFeed.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {IPoolManager} from "../../src/trench/IUniswapMinimal.sol";
import {PoolRoutes} from "../../src/trench/PoolRoutes.sol";
import {VeltraTrenchFactory} from "../../src/trench/VeltraTrenchFactory.sol";
import {VeltraTrenchVault} from "../../src/trench/VeltraTrenchVault.sol";
import {TrenchFork} from "./TrenchFork.sol";

/// @notice An operator whose transaction first does what a stranger's call in the same transaction could do.
contract SyncThenBuy {
    function run(VeltraTrenchVault vault, PoolRoutes.Route calldata r, uint256 nativeIn, bytes32 reason)
        external
        returns (uint256)
    {
        IPoolManager(RobinhoodChain.V4_POOL_MANAGER).sync(r.token);
        return vault.buy(r, nativeIn, 1, reason);
    }
}

/// @notice The trench factory and vault, deployed the way DeployTrench does, against real Robinhood Chain pools on a
///         LOCAL fork (see TrenchFork): the cap at the real Chainlink price; deposit, buy, sell at the floor and
///         withdraw in the main V3 pool and in v4 pools with and without the Pons hook; a one-sided LP round trip on
///         V3. Skipped unless CHAIN_FORK_RPC is set.
///
///   CHAIN_FORK_RPC=<rpc url> forge test --match-path test/trench/VeltraTrenchVaultFork.t.sol -vv
contract VeltraTrenchVaultForkTest is TrenchFork {
    uint256 internal constant DEPOSIT = 0.1 ether;
    uint256 internal constant SPEND = 0.01 ether;
    bytes32 internal constant REASON = keccak256("fork test");

    // Not plain names: someone may have put code at the address of a well-known test key.
    address internal owner = makeAddr("veltra trench fork: owner");
    address internal operator = makeAddr("veltra trench fork: operator");
    DeployTrench internal script;
    VeltraTrenchFactory internal factory;
    VeltraTrenchVault internal vault;
    /// @dev The most ETH that is worth at most $1,000 at the real feed's price.
    uint256 internal cap;

    function setUp() public {
        if (!_fork()) return;
        (, int256 answer,,,) = IPriceFeed(RobinhoodChain.CHAINLINK_ETH_USD).latestRoundData();
        // casting to 'uint256' is safe because a negative price would make the deploy below revert
        // forge-lint: disable-next-line(unsafe-typecast)
        cap = 1000e18 * 1e8 / uint256(answer);
        script = new DeployTrench();
        factory = script.deploy(cap);
        vm.prank(owner);
        vault = VeltraTrenchVault(payable(factory.createVaultWithOperator(operator)));
        assertEq(_deposit(DEPOSIT), true, "deposit");
    }

    function _deposit(uint256 amount) internal returns (bool ok) {
        vm.deal(owner, amount);
        vm.prank(owner);
        (ok,) = address(vault).call{value: amount}("");
    }

    // ------------------------------------------------------------------------------------------------ the cap

    function testFork_the_cap_is_checked_against_the_real_feed() public {
        emit log_named_decimal_uint("ETH worth $1,000", cap, 18);
        assertEq(factory.betaCapNative(), cap);
        assertLe(factory.capUsd(cap), 1000e18);
        assertGt(factory.capUsd(cap), 999.99e18);
        uint256 above = cap * 100_001 / 100_000; // one cent more
        bytes memory err = abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, factory.capUsd(above));
        vm.expectRevert(err);
        script.deploy(above);
        vm.startPrank(factory.admin());
        vm.expectRevert(err);
        factory.setBetaCap(above);
        vm.expectRevert(VeltraTrenchFactory.CapRequired.selector);
        factory.setBetaCap(0);
        factory.setBetaCap(cap / 2);
        // 25 hours without an update: the real feed's last answer is too old, and the cap can only go down.
        vm.warp(block.timestamp + RobinhoodChain.CHAINLINK_MAX_AGE + 1);
        vm.expectRevert(VeltraTrenchFactory.BadFeed.selector);
        factory.setBetaCap(cap / 2);
        factory.setBetaCap(cap / 4);
        assertEq(factory.betaCapNative(), cap / 4);
        vm.stopPrank();
        vm.expectRevert(VeltraTrenchFactory.BadFeed.selector);
        script.deploy(cap / 2);
    }

    function testFork_the_beta_cap_refuses_a_large_deposit() public {
        assertFalse(_deposit(cap), "deposit above the cap");
        assertEq(vault.nativeBalance(), DEPOSIT);
    }

    // ------------------------------------------------------------------------------------------------ trades

    function testFork_v3_buy_sell_withdraw_leaves_the_vault_empty() public {
        _tradeAndLeave(_mainV3Route(), 1);
    }

    function testFork_v4_buy_sell_withdraw_with_and_without_the_pons_hook() public {
        PoolRoutes.Route[] memory routes = _v4Routes();
        for (uint256 i; i < routes.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            if (routes[i].hooks != address(0)) {
                vm.prank(operator);
                vm.expectRevert(abi.encodeWithSelector(PoolRoutes.HookNotAllowed.selector, routes[i].hooks));
                vault.buy(routes[i], SPEND, 1, REASON);
                vm.prank(owner);
                vault.setHookAllowed(routes[i].hooks, true);
            }
            _tradeAndLeave(routes[i], i == 0 ? 1 : 10);
            vm.revertToState(snapshot);
        }
    }

    /// @dev The real PoolManager refuses native ETH while another currency is synced, and anyone can sync one earlier
    ///      in the same transaction. The operator here is a contract, so that both calls are in one.
    function testFork_a_left_over_sync_does_not_block_a_native_v4_buy() public {
        SyncThenBuy batch = new SyncThenBuy();
        vm.prank(owner);
        vault.setOperator(address(batch));
        uint256 tokens = batch.run(vault, _hooklessV4Route(), SPEND, REASON);
        assertGt(tokens, 0);
        assertEq(vault.nativeBalance(), DEPOSIT - SPEND);
    }

    /// @dev Buys, sells everything at the floor, and withdraws all ETH. `maxLossPct` is for the two trades together.
    function _tradeAndLeave(PoolRoutes.Route memory r, uint256 maxLossPct) internal {
        vm.prank(operator);
        uint256 tokens = vault.buy(r, SPEND, 1, REASON);
        assertEq(IERC20Minimal(r.token).balanceOf(address(vault)), tokens);
        assertEq(vault.nativeBalance(), DEPOSIT - SPEND);
        assertEq(vault.dailyLeft(), 0.2 ether - SPEND);

        uint256 floor = vault.sellFloor(r, tokens);
        assertGt(floor, SPEND * 80 / 100, "the floor is near the spot value");
        vm.prank(operator);
        uint256 back = vault.sell(r, tokens, floor, REASON);
        emit log_named_decimal_uint("ETH back for 0.01", back, 18);
        assertGe(back, floor);
        assertGe(back, SPEND * (100 - maxLossPct) / 100);
        assertEq(IERC20Minimal(r.token).balanceOf(address(vault)), 0);

        uint256 held = vault.nativeBalance();
        assertEq(held, DEPOSIT - SPEND + back);
        vm.prank(owner);
        vault.withdraw(address(0), held, owner);
        assertEq(owner.balance, held, "the owner received everything");
        assertEq(vault.nativeBalance(), 0);
        assertEq(IERC20Minimal(WETH).balanceOf(address(vault)), 0);
        assertEq(address(vault).balance, 0);
    }

    // ------------------------------------------------------------------------------------------------ liquidity

    function testFork_one_sided_lp_round_trip_on_v3() public {
        PoolRoutes.Route memory r = _mainV3Route();
        // WETH is token0, so an ETH-only range lies above the current tick.
        int24 lower = _tick() + 1000;
        int24 upper = lower + 1000;

        vm.prank(operator);
        uint256 id = vault.openLp(r, lower, upper, 1e13, 0.05 ether, REASON);
        uint256 nativeIn = vault.positionOf(id).nativeIn;
        assertGt(nativeIn, 0.001 ether);
        assertEq(vault.nativeBalance(), DEPOSIT - nativeIn);
        assertEq(IERC20Minimal(USDG).balanceOf(address(vault)), 0, "one-sided: no USDG used");
        assertEq(vault.nativeAtCost(), DEPOSIT);

        vm.prank(operator);
        vault.claimLp(id);
        vm.prank(operator);
        (uint256 nativeOut, uint256 usdgOut) = vault.closeLp(id, REASON);
        assertApproxEqAbs(nativeOut, nativeIn, 2, "principal back, less pool rounding");
        assertEq(usdgOut, 0);

        uint256 held = vault.nativeBalance();
        vm.prank(owner);
        vault.withdraw(address(0), held, owner);
        assertEq(vault.nativeBalance(), 0);
        assertEq(owner.balance, held);
    }

    function _tick() internal view returns (int24) {
        (bool ok, bytes memory ret) = RobinhoodChain.MAIN_POOL.staticcall(abi.encodeWithSignature("slot0()"));
        assertTrue(ok && ret.length >= 64, "slot0");
        (, int256 tick) = abi.decode(ret, (uint256, int256));
        // casting is safe: a pool tick fits int24
        // forge-lint: disable-next-line(unsafe-typecast)
        return int24(tick);
    }
}
