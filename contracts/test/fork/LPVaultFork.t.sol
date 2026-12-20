// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ForkBase} from "./ForkBase.sol";
import {DeployLP} from "../../script/DeployLP.s.sol";
import {IClPool, ClPoolLib, IClSwapCallback} from "../../src/lp/IClPool.sol";
import {IERC20Minimal} from "../../src/IERC20Minimal.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {VeltraLPVault} from "../../src/lp/VeltraLPVault.sol";
import {VeltraLPVaultFactory} from "../../src/lp/VeltraLPVaultFactory.sol";

/// @notice Pays the real pool's swap callback from its own balance (given by `deal`, on the fork only).
contract ForkTrader is IClSwapCallback {
    IClPool internal immutable _pool;

    constructor(IClPool pool_) {
        _pool = pool_;
    }

    function swap(bool zeroForOne, uint256 amountIn, uint160 limit) external {
        ClPoolLib.swap(_pool, address(this), zeroForOne, amountIn, limit, "");
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        require(msg.sender == address(_pool), "ForkTrader: pool only");
        address token = amount0Delta > 0 ? _pool.token0() : _pool.token1();
        // Safe: the branch picks the positive delta.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 owed = uint256(amount0Delta > 0 ? amount0Delta : amount1Delta);
        require(IERC20Minimal(token).transfer(msg.sender, owed), "ForkTrader: transfer");
    }
}

/// @notice The whole LP vault life against the real main pool: `DeployLP.deploy()`, opening with a swap from USDG alone
///         and from native ETH alone, a trade that moves the price, an operator rebalance, exit and withdraw.
contract LPVaultForkTest is ForkBase, DeployLP {
    /// @dev Half the band's width, in ticks.
    int24 internal constant HALF = 500;

    VeltraLPVault internal vault;

    function _afterFork() internal override {
        VeltraLPVaultFactory factory = deploy(operator, 1000e6, 1800);
        VeltraLPVault.Params memory p = VeltraLPVault.Params({
            minWidth: 100, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: 150, maxDailyLossBps: 200
        });
        vm.startPrank(owner);
        vault = VeltraLPVault(payable(factory.createVault(p)));
        IERC20Minimal(USDG).approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    function testFork_OpenFromUsdgRebalanceAndExit() public {
        assertEq(vault.operator(), operator);
        assertFalse(vault.stableIsToken0(), "USDG is token1 in the main pool");

        // the owner brings USDG only; half of it buys WETH in the pool
        deal(USDG, owner, 400e6);
        int24 tick = _tick();
        uint256 minOut = _wethFor(200e6) * 99 / 100;
        vm.prank(owner);
        vault.depositAndRebalance(0, 400e6, false, 200e6, minOut, tick - HALF, tick + HALF);
        _assertOpen(tick, 400e6);

        // a trade moves the price up by 5 ticks
        vm.warp(block.timestamp + 3601);
        ForkTrader trader = new ForkTrader(IClPool(POOL));
        deal(USDG, address(trader), 1_000_000e6);
        trader.swap(false, 1_000_000e6, TickPrice.sqrtPriceX96AtTick(tick + 5));
        assertEq(_tick(), tick + 5, "the trade did not move the price");

        // the operator re-centres, selling a little USDG on the way
        uint256 valueBefore = vault.valueInStable();
        vm.prank(operator);
        vault.rebalance(tick + 5 - HALF, tick + 5 + HALF, false, 1e6, 0, keccak256("fork-test"));
        _assertOpen(tick + 5, valueBefore);
        assertEq(vault.lastRebalanceAt(), block.timestamp);
        emit log_named_decimal_uint("value before the rebalance (USDG)", valueBefore, 6);
        emit log_named_decimal_uint("value after it (USDG)", vault.valueInStable(), 6);

        (uint256 f0, uint256 f1) = vault.feesEarned();
        emit log_named_decimal_uint("fees booked (WETH)", f0, 18);
        emit log_named_decimal_uint("fees booked (USDG)", f1, 6);
        assertGt(f1, 0, "the trade paid USDG fees to the position");
        _exitAndWithdraw();
    }

    function testFork_OpenFromNativeEthAlone() public {
        vm.deal(owner, 0.1 ether);
        int24 tick = _tick();
        uint256 minOut = _usdgFor(0.05e18) * 99 / 100;
        vm.prank(owner);
        vault.depositAndRebalance{value: 0.1 ether}(0, 0, true, 0.05e18, minOut, tick - HALF, tick + HALF);
        _assertOpen(tick, _usdgFor(0.1e18));

        vm.startPrank(owner);
        vault.exit();
        (uint256 i0,) = vault.idle();
        vault.withdrawNative(i0, owner);
        vm.stopPrank();
        assertEq(owner.balance, i0, "native ETH back");
        assertApproxEqRel(i0, 0.05 ether, 0.02e18, "about half is still ETH");
    }

    function _assertOpen(int24 tick, uint256 value) internal view {
        (int24 lower, int24 upper, uint128 liquidity) = vault.position();
        assertEq(lower, tick - HALF);
        assertEq(upper, tick + HALF);
        assertGt(liquidity, 0);
        assertApproxEqRel(vault.valueInStable(), value, 0.01e18, "value");
        (, uint256 i1) = vault.idle();
        assertLt(i1, value / 20, "more than 5% of the value left idle in USDG");
    }

    function _exitAndWithdraw() internal {
        vm.startPrank(owner);
        vault.exit();
        (,, uint128 left) = vault.position();
        assertEq(left, 0, "position still open");
        (uint256 i0, uint256 i1) = vault.idle();
        assertGt(i0, 0);
        assertGt(i1, 0);
        uint256 usdgBefore = _bal(USDG, owner);
        vault.withdraw(WETH, i0, owner);
        vault.withdraw(USDG, i1, owner);
        vm.stopPrank();
        assertEq(_bal(WETH, owner), i0, "owner WETH");
        assertEq(_bal(USDG, owner) - usdgBefore, i1, "owner USDG");
        assertEq(_bal(WETH, address(vault)) + _bal(USDG, address(vault)), 0, "the vault still holds tokens");
    }

    function _tick() internal view returns (int24 tick) {
        (, tick) = ClPoolLib.slot0Tick(IClPool(POOL));
    }

    /// @dev Amounts at the pool's spot price, from its sqrt price.
    function _usdgFor(uint256 wethAmount) internal view returns (uint256) {
        (uint160 p,) = ClPoolLib.slot0Tick(IClPool(POOL));
        return (wethAmount * p >> 96) * p >> 96;
    }

    function _wethFor(uint256 usdgAmount) internal view returns (uint256) {
        (uint160 p,) = ClPoolLib.slot0Tick(IClPool(POOL));
        return (usdgAmount << 96) / p * (1 << 96) / p;
    }
}
