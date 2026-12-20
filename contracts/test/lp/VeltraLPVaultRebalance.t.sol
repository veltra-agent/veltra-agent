// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {LPFixture, LPMaker, VeltraLPVaultHarness} from "./LPFixture.sol";
import {IClPool} from "../../src/lp/IClPool.sol";
import {VeltraLPVault} from "../../src/lp/VeltraLPVault.sol";
import {VeltraClMath} from "../../src/lp/VeltraClMath.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {MockClPool} from "../mocks/MockClPool.sol";

/// @notice `rebalance` and `depositAndRebalance`, each guard at its exact boundary, the TWAP-anchored swap
///         limit, the re-centre from a one-sided position with the server's plan, the cap, and fee accounting. The pool
///         prices are test inputs, not market data.
contract VeltraLPVaultRebalanceTest is LPFixture {
    int24 internal constant BAND_LO = TICK0 - 1000;
    int24 internal constant BAND_HI = TICK0 + 1000;
    bytes32 internal constant REASON = keccak256("out_of_range");
    /// @dev The operator's rebalance swap slippage (`LP_REBALANCE_SLIPPAGE_BPS`).
    uint256 internal constant SLIPPAGE_BPS = 100;
    /// @dev Deep enough that a few hundred dollars move the price by far less than a tick.
    uint128 internal constant DEEP = 1e18;
    /// @dev Shallow: about 1.2 ETH (or 47 USDG) moves the price by 150 ticks.
    uint128 internal constant SHALLOW = 1e15;

    function setUp() public override {
        super.setUp();
        _fund(owner, vault, 10_000e6, 1000e18);
        vm.prank(owner);
        vault.deposit(300e6, 7.5e18); // $600 at the test price
    }

    // ---------------------------------------------------------------------------------------------- helpers

    function _rb(address who, int24 lower, int24 upper) internal {
        vm.prank(who);
        vault.rebalance(lower, upper, false, 0, 0, REASON);
    }

    function _expectRb(address who, int24 lower, int24 upper, bytes4 err) internal {
        vm.prank(who);
        vm.expectRevert(err);
        vault.rebalance(lower, upper, false, 0, 0, REASON);
    }

    function _swapRb(address who, int24 lower, int24 upper, bool zeroForOne, uint256 amountIn, uint256 minOut)
        internal
    {
        vm.prank(who);
        vault.rebalance(lower, upper, zeroForOne, amountIn, minOut, REASON);
    }

    /// @dev A second liquidity provider over 20,000 ticks either side of `center`.
    function _addMaker(MockClPool p, int24 center, uint128 liq) internal returns (LPMaker m) {
        m = new LPMaker(IClPool(address(p)));
        m.provide(center - 20_000, center + 20_000, liq);
    }

    function _floorToSpacing(int256 t) internal pure returns (int24) {
        int256 s = SPACING;
        int256 q = t / s;
        if (t < 0 && t % s != 0) q -= 1;
        // forge-lint: disable-next-line(unsafe-typecast)
        return int24(q * s);
    }

    /// @dev The vault's holdings (position at spot plus idle).
    function _holdings(VeltraLPVault v) internal view returns (uint256 a0, uint256 a1) {
        (uint256 p0, uint256 p1) = v.positionAmounts();
        (uint256 i0, uint256 i1) = v.idle();
        return (p0 + i0, p1 + i1);
    }

    /// @dev Solidity port of the server's `plan_swap`: the direction, the input that brings
    ///      the holdings to the band's ratio at `p` (ignoring pool fee and impact), and `min_out = quote * (1 - bps)`.
    ///      An input below 0.1% of the value is no swap. Rounding may differ from the exact-fraction Python by 1 wei
    ///      (see `test_PlanSwapPortMatchesTask1`).
    function _planSwap(uint160 p, int24 lower, int24 upper, uint256 a0, uint256 a1, uint256 bps)
        internal
        pure
        returns (bool zeroForOne, uint256 amountIn, uint256 minOut)
    {
        {
            (uint256 n, uint256 d) = _share0(p, lower, upper);
            uint256 target0 = _mulDivUp(VeltraClMath.stableValue(p, a0, a1, true), n, d);
            if (a0 > target0) {
                zeroForOne = true;
                amountIn = a0 - target0;
            } else {
                uint256 target1 = _mulDivUp(VeltraClMath.stableValue(p, a0, a1, false), d - n, d);
                amountIn = a1 > target1 ? a1 - target1 : 0;
            }
        }
        minOut = _minOut(p, zeroForOne, amountIn, VeltraClMath.stableValue(p, a0, a1, false), bps);
        if (minOut == 0) return (false, 0, 0);
    }

    /// @dev `quote * (1 - bps)`, or 0 for no swap (no input, or an input worth less than 0.1% of `value1`).
    function _minOut(uint160 p, bool zeroForOne, uint256 amountIn, uint256 value1, uint256 bps)
        internal
        pure
        returns (uint256)
    {
        if (amountIn == 0) return 0;
        // amountIn * price, or amountIn / price
        uint256 quote = VeltraClMath.stableValue(p, zeroForOne ? amountIn : 0, zeroForOne ? 0 : amountIn, !zeroForOne);
        uint256 inValue1 = zeroForOne ? quote : amountIn;
        if (inValue1 * 1000 < value1) return 0;
        return quote * (10_000 - bps) / 10_000;
    }

    /// @dev ceil(a * b / d). The targets round up so the input rounds down, as Python's `int()` of the difference does.
    function _mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256 q) {
        q = VeltraClMath.mulDiv(a, b, d);
        if (mulmod(a, b, d) != 0) ++q;
    }

    /// @dev The share of a position's value the band [lower, upper] holds in token0 at sqrt price `p`, as n / d.
    function _share0(uint160 p, int24 lower, int24 upper) internal pure returns (uint256 n, uint256 d) {
        uint256 sa = TickPrice.sqrtPriceX96AtTick(lower);
        uint256 sb = TickPrice.sqrtPriceX96AtTick(upper);
        if (p <= sa) return (1, 1);
        if (p >= sb) return (0, 1);
        n = (sb - p) * p;
        d = n + (p - sa) * sb;
    }

    // ------------------------------------------------------------------------------------------- the guards

    function test_RevertWhen_TooSoon_OperatorOnly() public {
        _rb(operator, BAND_LO, BAND_HI); // the first rebalance (lastRebalanceAt == 0)
        uint256 t1 = block.timestamp;
        assertEq(vault.lastRebalanceAt(), t1);

        vm.warp(t1 + 3599);
        _expectRb(operator, BAND_LO, BAND_HI, VeltraLPVault.TooSoon.selector);
        // the owner is exempt, and its rebalance restarts the clock
        _rb(owner, BAND_LO, BAND_HI);
        assertEq(vault.lastRebalanceAt(), t1 + 3599);

        vm.warp(t1 + 3599 + 3599);
        _expectRb(operator, BAND_LO, BAND_HI, VeltraLPVault.TooSoon.selector);
        vm.warp(t1 + 3599 + 3600); // exactly lastRebalanceAt + minInterval
        _rb(operator, BAND_LO, BAND_HI);
        assertEq(vault.lastRebalanceAt(), t1 + 7199);
    }

    function test_RevertWhen_Unaligned() public {
        _expectRb(operator, BAND_LO + 1, BAND_HI, VeltraLPVault.BadTicks.selector);
        _expectRb(operator, BAND_LO, BAND_HI - 1, VeltraLPVault.BadTicks.selector);
        _expectRb(operator, BAND_LO + 25, BAND_HI + 25, VeltraLPVault.BadTicks.selector);
        _expectRb(operator, BAND_HI, BAND_LO, VeltraLPVault.BadTicks.selector);
        _expectRb(operator, BAND_LO, BAND_LO, VeltraLPVault.BadTicks.selector);
        // on the grid but outside the tick bounds
        _expectRb(owner, -887_300, BAND_HI, VeltraLPVault.BadTicks.selector);
        _expectRb(owner, BAND_LO, 887_300, VeltraLPVault.BadTicks.selector);
        // the tick check comes before the width and price checks
        pool.setTwapTick(TICK0 + 5000);
        _expectRb(owner, BAND_LO + 1, BAND_LO + 51, VeltraLPVault.BadTicks.selector);
        pool.clearTwapTick();
        // nothing moved
        (int24 l, int24 u, uint128 liq) = vault.position();
        assertEq(l, 0);
        assertEq(u, 0);
        assertEq(liq, 0);
        assertEq(vault.lastRebalanceAt(), 0);
        // aligned is fine
        _rb(operator, BAND_LO, BAND_HI);
        (l, u, liq) = vault.position();
        assertEq(l, BAND_LO);
        assertEq(u, BAND_HI);
        assertGt(liq, 0);
    }

    function test_RevertWhen_WidthOutsideBounds() public {
        // params: minWidth 100, maxWidth 20,000
        _expectRb(owner, TICK0 - 50, TICK0, VeltraLPVault.BadWidth.selector); // 50
        _rb(owner, TICK0 - 50, TICK0 + 50); // 100
        _rb(owner, TICK0 - 10_000, TICK0 + 10_000); // 20,000
        _expectRb(owner, TICK0 - 10_050, TICK0 + 10_000, VeltraLPVault.BadWidth.selector); // 20,050
        // the width check comes before the price check
        pool.setTwapTick(TICK0 + 5000);
        _expectRb(owner, TICK0 - 10_050, TICK0 + 10_000, VeltraLPVault.BadWidth.selector);
        _expectRb(owner, TICK0 - 10_000, TICK0 + 10_000, VeltraLPVault.PriceOffAverage.selector);
    }

    function test_RevertWhen_PriceOffAverage() public {
        _addMaker(pool, TICK0, DEEP); // keeps the pool solvent when the test teleports the price
        pool.setTwapTick(TICK0);

        pool.setPrice(TICK0 + 151);
        _expectRb(operator, BAND_LO, BAND_HI, VeltraLPVault.PriceOffAverage.selector);
        pool.setPrice(TICK0 + 150);
        _rb(operator, BAND_LO, BAND_HI);

        vm.warp(block.timestamp + 3600);
        pool.setPrice(TICK0 - 151);
        _expectRb(operator, BAND_LO, BAND_HI, VeltraLPVault.PriceOffAverage.selector);
        pool.setPrice(TICK0 - 150);
        _rb(operator, BAND_LO, BAND_HI);

        // the owner is held to the same guard
        pool.setPrice(TICK0 - 151);
        _expectRb(owner, BAND_LO, BAND_HI, VeltraLPVault.PriceOffAverage.selector);

        // a pool that cannot answer for the window fails closed
        pool.setPrice(TICK0);
        pool.setObserveReverts(true);
        vm.prank(owner);
        vm.expectRevert(bytes("MockClPool: observe reverts"));
        vault.rebalance(BAND_LO, BAND_HI, false, 0, 0, REASON);
    }

    function test_RevertWhen_OutOfRangeAfterSwap() public {
        _addMaker(pool, TICK0, SHALLOW);
        // up: the swap stops at TWAP + 150, which is the band's (exclusive) upper edge
        vm.prank(operator);
        vm.expectRevert(VeltraLPVault.OutOfRange.selector);
        vault.rebalance(TICK0 - 1000, TICK0 + 150, false, 7e18, 0, REASON);
        _swapRb(operator, TICK0 - 1000, TICK0 + 200, false, 7e18, 0);
        assertEq(vault.currentTick(), TICK0 + 150);

        // down from there (the TWAP follows spot here): stops at TICK0, below a lower edge of TICK0 + 50
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        vm.expectRevert(VeltraLPVault.OutOfRange.selector);
        vault.rebalance(TICK0 + 50, TICK0 + 1000, true, 250e6, 0, REASON);
        // the lower edge itself is in range
        _swapRb(operator, TICK0, TICK0 + 1000, true, 250e6, 0);
        assertEq(vault.currentTick(), TICK0);
    }

    function test_RevertWhen_SwapOutputBelowMin() public {
        _addMaker(pool, TICK0, SHALLOW);
        _rb(owner, BAND_LO, BAND_HI);

        // what the same swap returns from the same state (exit first, as rebalance does)
        uint256 snap = vm.snapshotState();
        vm.prank(owner);
        vault.exit();
        (, uint256 received) = vault.harnessSwap(false, 1e18, TickPrice.sqrtPriceX96AtTick(TICK0 + 150));
        vm.revertToState(snap);
        assertGt(received, 0);

        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        vm.expectRevert(VeltraLPVault.InsufficientOutput.selector);
        vault.rebalance(BAND_LO, BAND_HI, false, 1e18, received + 1, REASON);
        _swapRb(operator, BAND_LO, BAND_HI, false, 1e18, received);
    }

    function test_RevertWhen_SwapCannotMoveAndOutputIsRequired() public {
        // spot sits at TWAP + 150 already: an upward swap has no room left, so nothing is traded
        _addMaker(pool, TICK0, DEEP);
        pool.setTwapTick(TICK0);
        pool.setPrice(TICK0 + 150);
        vm.prank(operator);
        vm.expectRevert(VeltraLPVault.InsufficientOutput.selector);
        vault.rebalance(BAND_LO, BAND_HI, false, 1e18, 1, REASON);
        // with no output required it re-centres without trading
        (, uint256 before1) = vault.idle();
        _swapRb(operator, BAND_LO, BAND_HI, false, 1e18, 0);
        (uint256 p0, uint256 p1) = vault.positionAmounts();
        (, uint256 i1) = vault.idle();
        assertGt(p0, 0);
        assertApproxEqAbs(p1 + i1, before1, 1);
    }

    function test_RevertWhen_MissingReason() public {
        vm.prank(operator);
        vm.expectRevert(VeltraLPVault.MissingReason.selector);
        vault.rebalance(BAND_LO, BAND_HI, false, 0, 0, bytes32(0));
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.MissingReason.selector);
        vault.rebalance(BAND_LO, BAND_HI, false, 0, 0, bytes32(0));
        // it is the first check: it comes before the interval
        _rb(operator, BAND_LO, BAND_HI);
        vm.prank(operator);
        vm.expectRevert(VeltraLPVault.MissingReason.selector);
        vault.rebalance(BAND_LO + 1, BAND_HI, false, 0, 0, bytes32(0));
    }

    function test_RevertWhen_OperatorWhilePaused() public {
        vm.prank(owner);
        vault.setPaused(true);
        _expectRb(operator, BAND_LO, BAND_HI, VeltraLPVault.IsPaused.selector);
        // the owner is never paused
        _rb(owner, BAND_LO, BAND_HI);
        vm.prank(owner);
        vault.setPaused(false);
        vm.warp(block.timestamp + 3600);
        _rb(operator, BAND_LO, BAND_HI);
    }

    function test_RevertWhen_NotOperator() public {
        _expectRb(stranger, BAND_LO, BAND_HI, VeltraLPVault.NotOperator.selector);
        // a replaced operator loses the role at once, and no operator means nobody but the owner
        vm.prank(owner);
        vault.setOperator(stranger);
        _expectRb(operator, BAND_LO, BAND_HI, VeltraLPVault.NotOperator.selector);
        _rb(stranger, BAND_LO, BAND_HI);
        vm.prank(owner);
        vault.setOperator(address(0));
        vm.warp(block.timestamp + 3600);
        _expectRb(stranger, BAND_LO, BAND_HI, VeltraLPVault.NotOperator.selector);
        _rb(owner, BAND_LO, BAND_HI);
    }

    // ---------------------------------------------------------------------------------------------- the swap

    function test_SwapStopsAtTwapDeviationLimit() public {
        _addMaker(pool, TICK0, SHALLOW);
        uint160 limitDown = TickPrice.sqrtPriceX96AtTick(TICK0 - 150);

        // the pool would go much further for 200 USDG
        uint256 snap = vm.snapshotState();
        vault.harnessSwap(true, 200e6, TickPrice.sqrtPriceX96AtTick(TICK0 - 5000));
        assertLt(vault.currentTick(), TICK0 - 300);
        vm.revertToState(snap);

        // and stopping at TWAP - 150 takes only part of the input
        snap = vm.snapshotState();
        (uint256 spent,) = vault.harnessSwap(true, 200e6, limitDown);
        vm.revertToState(snap);
        assertLt(spent, 200e6);
        assertGt(spent, 0);

        (uint256 before0,) = vault.idle();
        _swapRb(operator, BAND_LO, BAND_HI, true, 200e6, 0);
        assertEq(pool.sqrtPriceX96(), limitDown);
        // the mock reports the floor tick of the price; a real V3 pool may report TICK0 - 151 when the limit is an
        // initialized tick (see test_SwapEndingOnABoundaryTickPasses). Fork tests should assert the price.
        assertEq(vault.currentTick(), TICK0 - 150);
        (uint256 a0,) = _holdings(vault);
        assertApproxEqAbs(before0 - a0, spent, 2); // the partial fill, plus at most a wei of mint round-up

        // the limit is anchored to the TWAP, not to spot: TWAP at TICK0 - 50 lets the price rise to TICK0 + 100
        pool.setTwapTick(TICK0 - 50);
        _swapRb(owner, BAND_LO, BAND_HI, false, 5e18, 0);
        assertEq(pool.sqrtPriceX96(), TickPrice.sqrtPriceX96AtTick(TICK0 + 100));
        assertEq(vault.currentTick(), TICK0 + 100);
    }

    function test_SwapEndingOnABoundaryTickPasses() public {
        _addMaker(pool, TICK0, SHALLOW);
        pool.setDownSwapEndsBelowBoundary(true);
        // the swap ends exactly at TWAP - 150, the band's lower edge, and the pool reports the tick below it: a
        // tick-based check would see a deviation of 151 and a tick under the band, and revert at random
        _swapRb(operator, TICK0 - 150, TICK0 + 1000, true, 200e6, 0);
        assertEq(pool.sqrtPriceX96(), TickPrice.sqrtPriceX96AtTick(TICK0 - 150));
        assertEq(vault.currentTick(), TICK0 - 151);
        assertGt(vault.liquidity(), 0);
    }

    function test_OwnSwapCallbackRejectsAnythingButItsOwnSwap() public {
        _rb(owner, BAND_LO, BAND_HI);
        vm.prank(address(pool));
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3SwapCallback(0, 1, "");
        vm.prank(address(pool));
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3MintCallback(1, 1, "");
    }

    // ----------------------------------------------------------------------------------- re-centre and state

    function test_RebalanceEmitsAndRecords() public {
        _rb(operator, BAND_LO, BAND_HI);
        (,, uint128 liq1) = vault.position();
        vm.warp(block.timestamp + 3600);
        (uint256 i0, uint256 i1) = _holdings(vault);

        vm.recordLogs();
        _rb(operator, BAND_LO - 500, BAND_HI + 500);
        RbLog memory e = _rebalancedLog(vm.getRecordedLogs());
        assertEq(e.oldLower, BAND_LO);
        assertEq(e.oldUpper, BAND_HI);
        assertEq(e.lower, BAND_LO - 500);
        assertEq(e.upper, BAND_HI + 500);
        (,, uint128 liq2) = vault.position();
        assertEq(e.liquidity, liq2);
        assertTrue(liq2 != liq1);
        (uint256 idle0, uint256 idle1) = vault.idle();
        assertApproxEqAbs(e.used0 + idle0, i0, 1);
        assertApproxEqAbs(e.used1 + idle1, i1, 1);
        assertEq(e.reasonHash, REASON);
        assertEq(vault.lastRebalanceAt(), block.timestamp);
    }

    struct RbLog {
        int24 oldLower;
        int24 oldUpper;
        int24 lower;
        int24 upper;
        uint128 liquidity;
        uint256 used0;
        uint256 used1;
        bytes32 reasonHash;
    }

    /// @dev The one `Rebalanced` event the vault emitted in `logs` (fails if there is none or more than one).
    function _rebalancedLog(Vm.Log[] memory logs) internal view returns (RbLog memory e) {
        bytes32 sig = keccak256("Rebalanced(int24,int24,int24,int24,uint128,uint256,uint256,bytes32)");
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vault) || logs[i].topics[0] != sig) continue;
            e = abi.decode(logs[i].data, (RbLog));
            ++seen;
        }
        assertEq(seen, 1, "one Rebalanced event");
    }

    function test_MintKeepsOneBasisPointBack() public {
        (uint256 a0, uint256 a1) = vault.idle();
        uint128 full = VeltraClMath.liquidityForAmounts(
            pool.sqrtPriceX96(), TickPrice.sqrtPriceX96AtTick(BAND_LO), TickPrice.sqrtPriceX96AtTick(BAND_HI), a0, a1
        );
        _rb(owner, BAND_LO, BAND_HI);
        // the vault minted what its balances fund, less 1 bps
        (,, uint128 liq) = vault.position();
        assertEq(liq, uint256(full) * 9999 / 10_000);
        assertEq(vault.MINT_BPS(), 9999);
    }

    function test_rebalance_from_one_sided_position() public {
        _oneSided(true, true);
    }

    function test_rebalance_from_one_sided_position_nativeDown() public {
        _oneSided(true, false);
    }

    function test_rebalance_from_one_sided_position_flippedOrder() public {
        _oneSided(false, true);
        _oneSided(false, false);
    }

    /// @dev Opens a +/-1000-tick band, moves the price 1500 ticks out of it by trading through the pool (ETH up or
    ///      down), then re-centres with the swap the server's plan gives, and checks that at least 99% of the value
    ///      ends up in the new position.
    function _oneSided(bool stableIsToken0, bool nativeUp) internal {
        (MockClPool p, VeltraLPVaultHarness v, int24 target) = _openAndMoveOut(stableIsToken0, nativeUp);
        // one-sided: ETH up means the band sold all its ETH for USDG
        bool all0 = nativeUp == stableIsToken0;
        (uint256 pos0, uint256 pos1) = v.positionAmounts();
        assertEq(all0 ? pos1 : pos0, 0);
        assertGt(all0 ? pos0 : pos1, 0);

        int24 lower = _floorToSpacing(int256(target) - 1000);
        int24 upper = lower + 2000;
        (bool zeroForOne, uint256 amountIn, uint256 minOut) = _planFor(p, v, lower, upper);
        assertGt(amountIn, 0);
        assertEq(zeroForOne, all0); // sell the side the vault is all in

        vm.prank(operator);
        v.rebalance(lower, upper, zeroForOne, amountIn, minOut, REASON);
        _assertMostlyInPosition(v, stableIsToken0);
        assertGe(v.currentTick(), lower);
        assertLt(v.currentTick(), upper);
    }

    /// @dev A fresh pool and vault in the given order with a deep maker, a +/-1000-tick band from $600, then the price
    ///      traded 1500 ticks out of the band and left there for an hour.
    function _openAndMoveOut(bool stableIsToken0, bool nativeUp)
        internal
        returns (MockClPool p, VeltraLPVaultHarness v, int24 target)
    {
        (p, v) = _deploy(stableIsToken0);
        int24 t = stableIsToken0 ? TICK0 : -TICK0;
        LPMaker maker = _addMaker(p, t, DEEP);
        _fund(owner, v, 300e6, 7.5e18);
        vm.prank(owner);
        if (stableIsToken0) v.deposit(300e6, 7.5e18);
        else v.deposit(7.5e18, 300e6);
        vm.prank(operator);
        v.rebalance(t - 1000, t + 1000, false, 0, 0, REASON);

        // ETH up is a lower tick when USDG is token0, a higher tick when it is token1
        bool tickDown = nativeUp == stableIsToken0;
        target = tickDown ? t - 1500 : t + 1500;
        maker.swapToTick(tickDown, 1e40, target);
        assertEq(v.currentTick(), target);
        vm.warp(block.timestamp + 3600); // the TWAP follows spot in this mock mode
    }

    /// @dev The server's plan for the vault's holdings at the pool's price.
    function _planFor(MockClPool p, VeltraLPVault v, int24 lower, int24 upper)
        internal
        view
        returns (bool, uint256, uint256)
    {
        (uint256 a0, uint256 a1) = _holdings(v);
        return _planSwap(p.sqrtPriceX96(), lower, upper, a0, a1, SLIPPAGE_BPS);
    }

    /// @dev At least 99% of the vault's value (at the TWAP) is in the position.
    function _assertMostlyInPosition(VeltraLPVault v, bool stableIsToken0) internal view {
        uint160 sqrtP = TickPrice.sqrtPriceX96AtTick(v.twapTick());
        (uint256 q0, uint256 q1) = v.positionAmounts();
        (uint256 i0, uint256 i1) = v.idle();
        uint256 inPosition = VeltraClMath.stableValue(sqrtP, q0, q1, stableIsToken0);
        uint256 total = VeltraClMath.stableValue(sqrtP, q0 + i0, q1 + i1, stableIsToken0);
        assertGe(inPosition * 100, total * 99, "at least 99% of the value is in the position");
    }

    /// @dev The port against the server's Python `plan_swap` (exact fractions), run for these inputs on 2026-12-04.
    function test_PlanSwapPortMatchesTask1() public pure {
        _checkPlan(TICK0 + 1500, TICK0 + 500, TICK0 + 2500, 600e6, 0, true, 299_999_999, 8_597_802_091_456_314_218);
        _checkPlan(TICK0 - 1500, TICK0 - 2500, TICK0 - 500, 0, 15e18, false, 7_499_999_999_999_999_999, 346_216_125);
        _checkPlan(TICK0, TICK0 - 1000, TICK0 + 1000, 300e6, 7.5e18, false, 0, 0);
        _checkPlan(-TICK0 + 1500, -TICK0 + 500, -TICK0 + 2500, 15e18, 0, true, 7.5e18, 346_216_125);
        _checkPlan(-TICK0 - 1500, -TICK0 - 2500, -TICK0 - 500, 0, 600e6, false, 299_999_999, 8_597_802_091_456_314_218);
    }

    function _checkPlan(
        int24 tick,
        int24 lower,
        int24 upper,
        uint256 a0,
        uint256 a1,
        bool wantZeroForOne,
        uint256 wantIn,
        uint256 wantMinOut
    ) internal pure {
        (bool zf, uint256 amountIn, uint256 minOut) =
            _planSwap(TickPrice.sqrtPriceX96AtTick(tick), lower, upper, a0, a1, SLIPPAGE_BPS);
        assertEq(zf, wantZeroForOne);
        assertApproxEqAbs(amountIn, wantIn, 1);
        // the value side carries a floor more (stableValue) than the exact fractions: allow a part in 10^9
        assertApproxEqRel(minOut, wantMinOut, 1e9);
    }

    // ---------------------------------------------------------------------------------------- the loss guard

    /// @dev The operator's own trader pushes spot to TWAP + 490 (with `maxDeviationTicks` 500, a value the owner may
    ///      set) and adds deep liquidity just inside the limit, so the vault's sale of ETH fills about 5% under the
    ///      average. With `minSwapOut = 0` only the loss guard stops it.
    function _sandwich(LPMaker attacker, bool up) internal {
        int24 spot = up ? TICK0 + 490 : TICK0 - 490;
        attacker.swapToTick(!up, 1e40, spot);
        attacker.provide(up ? TICK0 + 450 : TICK0 - 550, up ? TICK0 + 550 : TICK0 - 450, DEEP);
    }

    function _setMaxDeviation(uint24 dev) internal {
        vm.prank(owner);
        vault.setParams(
            VeltraLPVault.Params({
                minWidth: 100, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: dev, maxDailyLossBps: 200
            })
        );
    }

    /// @dev The two values a `RebalanceLoss` revert carries.
    function _lossArgs(bytes memory ret) internal pure returns (uint256 before_, uint256 after_) {
        assertEq(ret.length, 68);
        // Safe: the first four bytes are the error selector, which is what is compared.
        // forge-lint: disable-next-line(unsafe-typecast)
        assertEq(bytes4(ret), VeltraLPVault.RebalanceLoss.selector);
        assembly ("memory-safe") {
            before_ := mload(add(ret, 36))
            after_ := mload(add(ret, 68))
        }
    }

    function test_RevertWhen_OperatorSandwichLosesValue() public {
        _setMaxDeviation(500);
        _addMaker(pool, TICK0, SHALLOW);
        LPMaker attacker = new LPMaker(IClPool(address(pool)));
        pool.setTwapTick(TICK0); // the 30-minute average has not followed the push
        _sandwich(attacker, true);
        uint256 value0 = vault.valueInStable();

        vm.prank(operator);
        (bool ok, bytes memory ret) =
            address(vault).call(abi.encodeCall(vault.rebalance, (BAND_LO, BAND_HI, false, 6e18, 0, REASON)));
        assertFalse(ok);
        (uint256 before_, uint256 after_) = _lossArgs(ret);
        assertEq(before_, value0);
        assertLt(after_ * 10_000, before_ * 9900, "the attack would have taken more than 1%");
        // nothing moved
        assertEq(vault.valueInStable(), value0);
        assertEq(vault.lastRebalanceAt(), 0);
    }

    function test_RepeatedSandwichesEachRevert() public {
        _setMaxDeviation(500);
        _addMaker(pool, TICK0, SHALLOW);
        LPMaker attacker = new LPMaker(IClPool(address(pool)));
        pool.setTwapTick(TICK0);
        (uint256 idle0, uint256 idle1) = vault.idle();
        uint256 value0 = vault.valueInStable();
        for (uint256 i; i < 4; ++i) {
            vm.warp(block.timestamp + 3600);
            bool up = i % 2 == 0;
            _sandwich(attacker, up);
            // up: the vault sells ETH high in tick (cheap); down: it sells USDG low in tick
            vm.prank(operator);
            vm.expectPartialRevert(VeltraLPVault.RebalanceLoss.selector);
            vault.rebalance(BAND_LO, BAND_HI, !up, up ? 6e18 : 250e6, 0, REASON);
        }
        (uint256 end0, uint256 end1) = vault.idle();
        assertEq(end0, idle0);
        assertEq(end1, idle1);
        assertEq(vault.valueInStable(), value0);
    }

    function test_HonestRebalanceWithPoolFeePasses() public {
        (MockClPool p, VeltraLPVaultHarness v, int24 target) = _openAndMoveOut(true, true);
        p.setTwapTick(target); // hold the average still so the values before and after compare at one price
        p.setSwapRate(9960); // a 0.4% fee, ten times the pool's
        int24 lower = _floorToSpacing(int256(target) - 1000);
        (bool zf, uint256 amountIn, uint256 minOut) = _planFor(p, v, lower, lower + 2000);
        uint256 before_ = v.valueInStable();
        vm.prank(operator);
        v.rebalance(lower, lower + 2000, zf, amountIn, minOut, REASON);
        uint256 after_ = v.valueInStable();
        assertLt(after_, before_); // the fee was paid
        assertGe(after_ * 10_000, before_ * 9900);
        _assertMostlyInPosition(v, true);
    }

    /// @dev The vault earns fees worth about 0.6% of its value, then a rebalance swaps 270 USDG at a 3% fee (about
    ///      1.35% of the value). Counted without the uncollected fees the loss would look like about 0.75% and pass;
    ///      counted with them it is over 1% and reverts.
    function test_RevertWhen_LossOverOnePercentOnlyWithFeesCounted() public {
        _addMaker(pool, TICK0, DEEP);
        pool.setTwapTick(TICK0);
        _rb(operator, BAND_LO, BAND_HI);
        uint256 value0 = vault.valueInStable();

        // fees are shared by all liquidity: scale so the vault's share is 3.6 USDG
        uint256 fee = 3.6e6 * pool.totalLiquidity() / vault.liquidity();
        pool.accrueFees(fee, 0);
        assertEq(vault.valueInStable(), value0); // the view leaves uncollected fees out

        pool.setSwapRate(9700);
        vm.warp(block.timestamp + 3600);
        vm.prank(operator);
        (bool ok, bytes memory ret) =
            address(vault).call(abi.encodeCall(vault.rebalance, (BAND_LO, BAND_HI, true, 270e6, 0, REASON)));
        assertFalse(ok);
        (uint256 before_, uint256 after_) = _lossArgs(ret);
        assertApproxEqAbs(before_, value0 + 3.6e6, 2, "the fees count in the value before");
        assertLt(after_ * 10_000, before_ * 9900);
        assertGe(after_ * 10_000, value0 * 9900, "without the fees it would have passed");

        // the same swap at a 2% fee (about 0.9% with the fees counted) passes, and books the fees
        pool.setSwapRate(9800);
        vm.prank(operator);
        vault.rebalance(BAND_LO, BAND_HI, true, 270e6, 0, REASON);
        (uint256 f0,) = vault.feesEarned();
        assertApproxEqAbs(f0, 3.6e6, 2);
        uint256 lost = vault.lossInWindow();
        assertGt(lost * 10_000, (value0 + 3.6e6) * 80); // the budget counts against the fee-inclusive value
    }

    function test_DepositAndRebalanceHasTheSameLossGuard() public {
        _setMaxDeviation(500);
        _addMaker(pool, TICK0, SHALLOW);
        LPMaker attacker = new LPMaker(IClPool(address(pool)));
        pool.setTwapTick(TICK0);
        _sandwich(attacker, true);
        vm.prank(owner);
        vm.expectPartialRevert(VeltraLPVault.RebalanceLoss.selector);
        vault.depositAndRebalance(0, 1e18, false, 7e18, 0, BAND_LO, BAND_HI);
        assertEq(vault.LP_REBALANCE_SLIPPAGE_BPS(), 100);
    }

    // -------------------------------------------------------------------------------------- the daily budget

    /// @dev A pool that charges 2% on swaps (deep, so the price barely moves) and a TWAP held at TICK0: each
    ///      rebalance below loses about 0.9% of the vault's value, under the 1% per-call guard.
    function _lossyPool() internal {
        _addMaker(pool, TICK0, DEEP);
        pool.setTwapTick(TICK0);
        pool.setSwapRate(9800);
    }

    /// @dev Sells 270 USDG (round 0, 2, ...) or 6.6 ETH (round 1, 3, ...), each worth about $265-270 at TICK0.
    function _lossyArgs(uint256 round) internal pure returns (bool zeroForOne, uint256 amountIn) {
        zeroForOne = round % 2 == 0;
        amountIn = zeroForOne ? 270e6 : 6.6e18;
    }

    function _lossyRb(address who, uint256 round) internal {
        (bool zf, uint256 amountIn) = _lossyArgs(round);
        vm.prank(who);
        vault.rebalance(BAND_LO, BAND_HI, zf, amountIn, 0, REASON);
    }

    function test_RevertWhen_DailyLossBudgetSpent() public {
        _lossyPool();
        uint256 value0 = vault.valueInStable();
        _lossyRb(operator, 0);
        uint256 t1 = block.timestamp;
        uint256 lost1 = vault.lossInWindow();
        assertGt(lost1 * 10_000, value0 * 80); // about 0.9%
        assertLt(lost1 * 10_000, value0 * 100);
        assertEq(vault.lossWindowStart(), t1);
        assertEq(vault.lossWindowValue(), value0);

        vm.warp(block.timestamp + 3600);
        _lossyRb(operator, 1);
        uint256 lost2 = vault.lossInWindow();
        assertGt(lost2 * 10_000, value0 * 160); // about 1.8%, under the 2% budget
        assertLe(lost2 * 10_000, value0 * 200);

        // a third 0.9% would take the day past 2% of the window's starting value
        vm.warp(block.timestamp + 3600);
        (bool zf, uint256 amountIn) = _lossyArgs(2);
        vm.prank(operator);
        vm.expectPartialRevert(VeltraLPVault.RebalanceBudget.selector);
        vault.rebalance(BAND_LO, BAND_HI, zf, amountIn, 0, REASON);
        assertEq(vault.lossInWindow(), lost2);
        // a rebalance that loses (almost) nothing still fits
        vm.prank(operator);
        vault.rebalance(BAND_LO, BAND_HI, false, 0, 0, REASON);
        assertLe(vault.lossInWindow() * 10_000, value0 * 200);
        assertEq(vault.lossWindowStart(), t1);
    }

    function test_LossWindowResetsAfter24h() public {
        _lossyPool();
        _lossyRb(operator, 0);
        uint256 t1 = block.timestamp;
        vm.warp(t1 + 3600);
        _lossyRb(operator, 1);
        uint256 lost2 = vault.lossInWindow();

        // one second before the window ends the budget is still spent
        vm.warp(t1 + 1 days - 1);
        (bool zf, uint256 amountIn) = _lossyArgs(2);
        vm.prank(operator);
        vm.expectPartialRevert(VeltraLPVault.RebalanceBudget.selector);
        vault.rebalance(BAND_LO, BAND_HI, zf, amountIn, 0, REASON);

        // at the end of the window a new one opens with this rebalance's loss only
        vm.warp(t1 + 1 days);
        uint256 value = vault.valueInStable();
        _lossyRb(operator, 2);
        assertEq(vault.lossWindowStart(), t1 + 1 days);
        assertEq(vault.lossWindowValue(), value);
        assertLt(vault.lossInWindow(), lost2);
        assertGt(vault.lossInWindow(), 0);
    }

    function test_OwnerRebalanceSkipsTheBudget() public {
        _lossyPool();
        _lossyRb(operator, 0);
        vm.warp(block.timestamp + 3600);
        _lossyRb(operator, 1);
        uint256 lost2 = vault.lossInWindow();
        uint256 start = vault.lossWindowStart();
        vm.warp(block.timestamp + 3600);
        (bool zf, uint256 amountIn) = _lossyArgs(2);
        vm.prank(operator);
        vm.expectPartialRevert(VeltraLPVault.RebalanceBudget.selector);
        vault.rebalance(BAND_LO, BAND_HI, zf, amountIn, 0, REASON);

        // the owner signs the same rebalance, and then a deposit-and-rebalance: neither is budgeted nor counted
        _lossyRb(owner, 2);
        (zf, amountIn) = _lossyArgs(3);
        vm.prank(owner);
        vault.depositAndRebalance(1e6, 0, zf, amountIn, 0, BAND_LO, BAND_HI);
        assertEq(vault.lossInWindow(), lost2);
        assertEq(vault.lossWindowStart(), start);

        // and the owner still faces the 1% per-call guard: 90% of its larger side at a 4% fee is well over 1%
        pool.setSwapRate(9600);
        (uint256 h0, uint256 h1) = _holdings(vault);
        bool sell0 = vault.valueInStable() < 2 * h0; // USDG is more than half the value
        vm.prank(owner);
        vm.expectPartialRevert(VeltraLPVault.RebalanceLoss.selector);
        vault.rebalance(BAND_LO, BAND_HI, sell0, (sell0 ? h0 : h1) * 9 / 10, 0, REASON);
    }

    function test_SetParamsLossBudgetBounds() public {
        VeltraLPVault.Params memory p = VeltraLPVault.Params({
            minWidth: 100, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: 150, maxDailyLossBps: 50
        });
        vm.startPrank(owner);
        vault.setParams(p);
        p.maxDailyLossBps = 500;
        vault.setParams(p);
        (,,,, uint16 bps) = vault.params();
        assertEq(bps, 500);
        uint16[3] memory bad = [uint16(49), uint16(501), uint16(0)];
        for (uint256 i; i < bad.length; ++i) {
            p.maxDailyLossBps = bad[i];
            vm.expectRevert(VeltraLPVault.BadParams.selector);
            vault.setParams(p);
        }
        vm.stopPrank();
        // the operator cannot change it
        p.maxDailyLossBps = 500;
        vm.prank(operator);
        vm.expectRevert(VeltraLPVault.NotOwner.selector);
        vault.setParams(p);
        assertEq(vault.DEFAULT_MAX_DAILY_LOSS_BPS(), 200);
        assertEq(vault.MIN_DAILY_LOSS_BPS(), 50);
        assertEq(vault.MAX_DAILY_LOSS_BPS(), 500);
        assertEq(vault.LOSS_WINDOW(), 1 days);
    }

    // ------------------------------------------------------------------------------------------------ the cap

    function test_rebalance_above_cap_reverts_exit_still_works() public {
        LPMaker maker = _addMaker(pool, TICK0, DEEP);
        // $980 at the test price, mostly ETH
        vm.startPrank(owner);
        vault.withdraw(address(usdg), 200e6, owner);
        vault.deposit(0, 14.5e18);
        vm.stopPrank();
        _rb(operator, BAND_LO, BAND_HI);
        assertLe(vault.valueInStable(), BETA_CAP);

        // ETH rallies about 8% (a lower tick with USDG as token0) and stays there
        maker.swapToTick(true, 1e40, TICK0 - 800);
        vm.warp(block.timestamp + 3600);
        assertGt(vault.valueInStable(), BETA_CAP);

        int24 lower = TICK0 - 1800;
        int24 upper = TICK0 + 200;
        (,, uint128 liqBefore) = vault.position();
        _expectRb(operator, lower, upper, VeltraLPVault.AboveBetaCap.selector);
        _expectRb(owner, lower, upper, VeltraLPVault.AboveBetaCap.selector);
        (int24 l, int24 u, uint128 liq) = vault.position();
        assertEq(l, BAND_LO);
        assertEq(u, BAND_HI);
        assertEq(liq, liqBefore);

        // exit and withdraw need no cap check
        vm.startPrank(owner);
        vault.exit();
        (uint256 i0, uint256 i1) = vault.idle();
        assertEq(vault.liquidity(), 0);
        assertGt(i0, 0);
        vault.withdraw(address(weth), 3e18, owner);
        vm.stopPrank();

        // with some withdrawn the operator can re-centre again
        assertLe(vault.valueInStable(), BETA_CAP);
        _rb(operator, lower, upper);
        assertGt(vault.liquidity(), 0);

        // and the owner can always take everything back
        vm.startPrank(owner);
        vault.exit();
        (i0, i1) = vault.idle();
        vault.withdraw(address(usdg), i0, owner);
        vault.withdraw(address(weth), i1, owner);
        vm.stopPrank();
        (i0, i1) = vault.idle();
        assertEq(i0 + i1, 0);
    }

    function test_RebalanceCapCountsThePositionUp() public {
        // the rebalance uses the deposit's conservative bound: a cap one unit above the rounded-down value fails
        _rb(owner, BAND_LO, BAND_HI);
        uint256 value = vault.valueInStable();
        factory.setBetaCap(value);
        _expectRb(owner, BAND_LO, BAND_HI, VeltraLPVault.AboveBetaCap.selector);
        factory.setBetaCap(value + 3);
        _rb(owner, BAND_LO, BAND_HI);
    }

    // ----------------------------------------------------------------------------------------------- the fees

    function test_FeesAccountedAcrossRebalances() public {
        (uint256 start0, uint256 start1) = vault.idle();
        _rb(operator, BAND_LO, BAND_HI);
        pool.accrueFees(3e6, 5e16);

        vm.warp(block.timestamp + 3600);
        _rb(operator, BAND_LO - 500, BAND_HI + 500);
        (uint256 f0, uint256 f1) = vault.feesEarned();
        assertApproxEqAbs(f0, 3e6, 1);
        assertApproxEqAbs(f1, 5e16, 1);
        assertLe(f0, 3e6);
        assertLe(f1, 5e16);

        pool.accrueFees(2e6, 0);
        _rb(owner, BAND_LO, BAND_HI);
        (f0, f1) = vault.feesEarned();
        assertApproxEqAbs(f0, 5e6, 2);
        assertApproxEqAbs(f1, 5e16, 1);

        // a rebalance with no new fees books nothing
        (uint256 g0, uint256 g1) = (f0, f1);
        _rb(owner, BAND_LO - 1000, BAND_HI + 1000);
        (f0, f1) = vault.feesEarned();
        assertEq(f0, g0);
        assertEq(f1, g1);

        // the fees are in the vault, re-deployed with the principal: holdings = start + fees, less mint round-ups
        vm.prank(owner);
        vault.exit();
        (uint256 end0, uint256 end1) = vault.idle();
        assertLe(end0, start0 + f0);
        assertLe(end1, start1 + f1);
        assertGe(end0 + 8, start0 + f0);
        assertGe(end1 + 8, start1 + f1);
        (f0, f1) = vault.feesEarned();
        assertEq(f0, g0);
        assertEq(f1, g1);
    }

    // ------------------------------------------------------------------------------------- depositAndRebalance

    function test_DepositAndRebalance() public {
        vm.prank(operator);
        vm.expectRevert(VeltraLPVault.NotOwner.selector);
        vault.depositAndRebalance(1e6, 0, false, 0, 0, BAND_LO, BAND_HI);

        vm.prank(owner);
        vault.setPaused(true); // pause stops the operator only

        uint256 owner0 = usdg.balanceOf(owner);
        vm.deal(owner, 1e18);
        vm.recordLogs();
        vm.prank(owner);
        vault.depositAndRebalance{value: 1e18}(50e6, 1e18, false, 0, 0, BAND_LO, BAND_HI);
        assertEq(usdg.balanceOf(owner), owner0 - 50e6);
        assertEq(address(vault).balance, 0);
        (uint256 a0, uint256 a1) = _holdings(vault);
        assertApproxEqAbs(a0, 350e6, 1);
        assertApproxEqAbs(a1, 9.5e18, 1);
        assertGt(vault.liquidity(), 0);
        assertEq(vault.lastRebalanceAt(), block.timestamp);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_rebalancedLog(logs).reasonHash, keccak256("owner"));
        bytes32 dep = keccak256("Deposited(uint256,uint256)");
        bool seenDep;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == dep) {
                (uint256 d0, uint256 d1) = abi.decode(logs[i].data, (uint256, uint256));
                assertEq(d0, 50e6);
                assertEq(d1, 2e18);
                seenDep = true;
            }
        }
        assertTrue(seenDep);

        // no interval for the owner, and the same guards as a rebalance
        vm.startPrank(owner);
        vault.depositAndRebalance(1e6, 0, false, 0, 0, BAND_LO - 500, BAND_HI + 500);
        vm.expectRevert(VeltraLPVault.BadWidth.selector);
        vault.depositAndRebalance(1e6, 0, false, 0, 0, TICK0 - 50, TICK0);
        vm.expectRevert(VeltraLPVault.BadTicks.selector);
        vault.depositAndRebalance(1e6, 0, false, 0, 0, BAND_LO + 1, BAND_HI);
        vm.expectRevert(VeltraLPVault.ZeroAmount.selector);
        vault.depositAndRebalance(0, 0, false, 0, 0, BAND_LO, BAND_HI);
        // over the cap: the whole call reverts and the tokens stay with the owner
        uint256 before0 = usdg.balanceOf(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        vault.depositAndRebalance(1000e6, 0, false, 0, 0, BAND_LO, BAND_HI);
        assertEq(usdg.balanceOf(owner), before0);
        vm.stopPrank();
    }

    function test_DepositAndRebalanceWithSwap() public {
        _addMaker(pool, TICK0, DEEP);
        // all-USDG deposit on top: the plan sells USDG for the band's ratio
        vm.prank(owner);
        vault.withdraw(address(weth), 7.5e18, owner);
        (uint256 a0, uint256 a1) = vault.idle();
        (bool zf, uint256 amountIn, uint256 minOut) =
            _planSwap(pool.sqrtPriceX96(), BAND_LO, BAND_HI, a0 + 200e6, a1, SLIPPAGE_BPS);
        assertTrue(zf);
        vm.prank(owner);
        vault.depositAndRebalance(200e6, 0, zf, amountIn, minOut, BAND_LO, BAND_HI);
        _assertMostlyInPosition(vault, true);
    }
}
