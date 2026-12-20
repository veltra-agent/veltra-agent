// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {IClPool, ClPoolLib, IClMintCallback, IClSwapCallback} from "../../src/lp/IClPool.sol";
import {IWrappedNative} from "../../src/IWrappedNative.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockClPool} from "../mocks/MockClPool.sol";
import {MockWrappedNative} from "../mocks/MockWrappedNative.sol";

/// @dev Stands in for the vault: pays the pool's callbacks from its own balance. `shortBy` makes it underpay.
contract ClPoolPayer is IClMintCallback, IClSwapCallback {
    MockERC20 internal immutable TOKEN0;
    MockERC20 internal immutable TOKEN1;
    uint256 public shortBy;

    constructor(MockERC20 token0_, MockERC20 token1_) {
        TOKEN0 = token0_;
        TOKEN1 = token1_;
    }

    function setShortBy(uint256 value) external {
        shortBy = value;
    }

    function mint(IClPool pool, int24 lower, int24 upper, uint128 liquidity)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        return ClPoolLib.mint(pool, address(this), lower, upper, liquidity, "");
    }

    function burn(IClPool pool, int24 lower, int24 upper, uint128 liquidity)
        external
        returns (uint256 amount0, uint256 amount1)
    {
        return ClPoolLib.burn(pool, lower, upper, liquidity);
    }

    function collect(IClPool pool, int24 lower, int24 upper) external returns (uint128 amount0, uint128 amount1) {
        return ClPoolLib.collect(pool, address(this), lower, upper, type(uint128).max, type(uint128).max);
    }

    function swap(IClPool pool, bool zeroForOne, uint256 amountIn, uint160 limit)
        external
        returns (int256 amount0, int256 amount1)
    {
        return ClPoolLib.swap(pool, address(this), zeroForOne, amountIn, limit, "");
    }

    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata) external override {
        if (amount0Owed > 0) TOKEN0.transfer(msg.sender, amount0Owed - _short(amount0Owed));
        if (amount1Owed > 0) TOKEN1.transfer(msg.sender, amount1Owed - _short(amount1Owed));
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        // Safe: guarded by the sign checks.
        // forge-lint: disable-start(unsafe-typecast)
        if (amount0Delta > 0) TOKEN0.transfer(msg.sender, uint256(amount0Delta) - _short(uint256(amount0Delta)));
        if (amount1Delta > 0) TOKEN1.transfer(msg.sender, uint256(amount1Delta) - _short(uint256(amount1Delta)));
        // forge-lint: disable-end(unsafe-typecast)
    }

    function _short(uint256 amount) private view returns (uint256) {
        return shortBy > amount ? amount : shortBy;
    }
}

contract MockClPoolTest is Test {
    int24 internal constant SPACING = 50;
    uint24 internal constant FEE = 400;
    int24 internal constant LOWER = -1000;
    int24 internal constant UPPER = 1000;
    uint128 internal constant LIQ = 1e18;

    MockERC20 internal token0;
    MockERC20 internal token1;
    MockClPool internal pool;
    IClPool internal ipool;
    ClPoolPayer internal lp;

    function setUp() public {
        vm.warp(1_700_000_000); // the mock observe subtracts the window from the timestamp
        token0 = new MockERC20("Token0", "T0", 6);
        token1 = new MockERC20("Token1", "T1", 18);
        pool = new MockClPool(address(token0), address(token1), SPACING, FEE);
        ipool = IClPool(address(pool));
        lp = new ClPoolPayer(token0, token1);
        token0.mint(address(lp), 1e30);
        token1.mint(address(lp), 1e30);
        pool.setPrice(0);
    }

    // ------------------------------------------------------------------------------------------------- the ABI

    /// @dev Uniswap V3's selectors. test/fork/ChainProbe.t.sol finds the same ones in the live pool's bytecode.
    function test_SelectorsMatchUniswapV3() public pure {
        assertEq(IClPool.mint.selector, bytes4(0x3c8a7d8d), "mint(address,int24,int24,uint128,bytes)");
        assertEq(IClPool.burn.selector, bytes4(0xa34123a7), "burn(int24,int24,uint128)");
        assertEq(IClPool.collect.selector, bytes4(0x4f1eb3d8), "collect(address,int24,int24,uint128,uint128)");
        assertEq(IClPool.swap.selector, bytes4(0x128acb08), "swap(address,bool,int256,uint160,bytes)");
        assertEq(IClMintCallback.uniswapV3MintCallback.selector, bytes4(0xd3487997), "mint callback");
        assertEq(IClSwapCallback.uniswapV3SwapCallback.selector, bytes4(0xfa461e33), "swap callback");
    }

    function test_PoolFacts() public view {
        assertEq(pool.token0(), address(token0));
        assertEq(pool.token1(), address(token1));
        assertEq(pool.tickSpacing(), SPACING);
        assertEq(pool.fee(), FEE);
    }

    // ------------------------------------------------------------------------------------------ price reads

    function test_Slot0TickReadsThePriceThroughTheRawDecode() public {
        pool.setPrice(-12_345);
        (uint160 sqrtP, int24 tick) = ClPoolLib.slot0Tick(ipool);
        assertEq(tick, -12_345);
        assertEq(sqrtP, TickPrice.sqrtPriceX96AtTick(-12_345));
    }

    function test_TwapTickReturnsTheHookValue() public {
        pool.setPrice(500);
        assertEq(ClPoolLib.twapTick(ipool, 1800), 500, "defaults to the current tick");
        pool.setTwapTick(-77);
        assertEq(ClPoolLib.twapTick(ipool, 1800), -77);
        assertEq(ClPoolLib.twapTick(ipool, 60), -77);
    }

    function test_TwapTickRoundsTowardNegativeInfinity() public {
        // average = -10 / 3 = -3.33 -> -4 (toward -inf); +10 / 3 = 3.33 -> 3
        pool.setTickCumulatives(0, -10);
        assertEq(ClPoolLib.twapTick(ipool, 3), -4);
        pool.setTickCumulatives(0, 10);
        assertEq(ClPoolLib.twapTick(ipool, 3), 3);
        // an exact negative average is not rounded down further
        pool.setTickCumulatives(0, -9);
        assertEq(ClPoolLib.twapTick(ipool, 3), -3);
    }

    function test_TwapTickRejectsAZeroWindow() public {
        vm.expectRevert(ClPoolLib.ZeroWindow.selector);
        this.twapExternal(0);
    }

    function twapExternal(uint32 window) external view returns (int24) {
        return ClPoolLib.twapTick(ipool, window);
    }

    // ----------------------------------------------------------------------------------------- mint and burn

    function test_MintThenBurnReturnsThePrincipal() public {
        uint256 b0 = token0.balanceOf(address(lp));
        uint256 b1 = token1.balanceOf(address(lp));
        (uint256 paid0, uint256 paid1) = lp.mint(ipool, LOWER, UPPER, LIQ);
        assertGt(paid0, 0);
        assertGt(paid1, 0);
        assertEq(b0 - token0.balanceOf(address(lp)), paid0, "token0 settled through the callback");
        assertEq(b1 - token1.balanceOf(address(lp)), paid1, "token1 settled through the callback");
        assertEq(pool.liquidity(), LIQ, "in range, so active");

        (uint256 got0, uint256 got1) = lp.burn(ipool, LOWER, UPPER, LIQ);
        // the pool rounds what it takes up and what it gives down: at most one wei apart per token
        assertApproxEqAbs(got0, paid0, 1);
        assertApproxEqAbs(got1, paid1, 1);
        assertLe(got0, paid0);
        assertLe(got1, paid1);
        assertEq(pool.liquidity(), 0);

        (uint128 c0, uint128 c1) = lp.collect(ipool, LOWER, UPPER);
        assertEq(c0, got0);
        assertEq(c1, got1);
        assertEq(token0.balanceOf(address(lp)), b0 - (paid0 - got0));
        assertEq(token1.balanceOf(address(lp)), b1 - (paid1 - got1));
    }

    function test_OutOfRangeMintTakesOneToken() public {
        pool.setPrice(2000); // above the range: only token1
        (uint256 paid0, uint256 paid1) = lp.mint(ipool, LOWER, UPPER, LIQ);
        assertEq(paid0, 0);
        assertGt(paid1, 0);
        assertEq(pool.liquidity(), 0, "not active");
        pool.setPrice(-2000); // below the range: only token0
        (uint256 got0, uint256 got1) = lp.burn(ipool, LOWER, UPPER, LIQ);
        assertGt(got0, 0);
        assertEq(got1, 0);
    }

    function test_MintRevertsWhenTheCallbackUnderpays() public {
        lp.setShortBy(1);
        vm.expectRevert(bytes("IIA"));
        lp.mint(ipool, LOWER, UPPER, LIQ);
    }

    function test_MintRejectsBadTicks() public {
        vm.expectRevert(bytes("TLU"));
        lp.mint(ipool, UPPER, LOWER, LIQ);
        vm.expectRevert(bytes("TS"));
        lp.mint(ipool, -1001, UPPER, LIQ);
    }

    function test_BurnMoreThanOwnedReverts() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        vm.expectRevert(bytes("LS"));
        lp.burn(ipool, LOWER, UPPER, LIQ + 1);
    }

    // ---------------------------------------------------------------------------------------------------- fees

    function test_AccruedFeesShowUpInCollect() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        pool.accrueFees(5e6, 7e17);
        // nothing is burned: the fees alone are collectable after a zero burn refreshes the position
        lp.burn(ipool, LOWER, UPPER, 0);
        uint256 b0 = token0.balanceOf(address(lp));
        uint256 b1 = token1.balanceOf(address(lp));
        (uint128 c0, uint128 c1) = lp.collect(ipool, LOWER, UPPER);
        assertApproxEqAbs(c0, 5e6, 1);
        assertApproxEqAbs(c1, 7e17, 1e3);
        assertEq(token0.balanceOf(address(lp)) - b0, c0);
        assertEq(token1.balanceOf(address(lp)) - b1, c1);
        assertEq(pool.liquidity(), LIQ, "the liquidity stays in");
    }

    function test_FeesAreSharedByLiquidity() public {
        ClPoolPayer other = new ClPoolPayer(token0, token1);
        token0.mint(address(other), 1e30);
        token1.mint(address(other), 1e30);
        lp.mint(ipool, LOWER, UPPER, LIQ);
        other.mint(ipool, LOWER, UPPER, LIQ * 3);
        pool.accrueFees(4e6, 0);
        lp.burn(ipool, LOWER, UPPER, 0);
        other.burn(ipool, LOWER, UPPER, 0);
        (uint128 a0,) = lp.collect(ipool, LOWER, UPPER);
        (uint128 b0,) = other.collect(ipool, LOWER, UPPER);
        assertApproxEqAbs(a0, 1e6, 1);
        assertApproxEqAbs(b0, 3e6, 1);
    }

    function test_AccrueFeesNeedsLiquidity() public {
        vm.expectRevert(bytes("L0"));
        pool.accrueFees(1, 1);
    }

    function test_CollectCapsAtTheRequestedAmount() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        pool.accrueFees(1000, 0);
        lp.burn(ipool, LOWER, UPPER, 0);
        vm.prank(address(lp));
        (uint128 c0,) = pool.collect(address(lp), LOWER, UPPER, 400, 0);
        assertEq(c0, 400);
    }

    // ---------------------------------------------------------------------------------------------------- swap

    function test_SwapStopsAtThePriceLimit() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        uint160 limit = TickPrice.sqrtPriceX96AtTick(-10);
        uint256 want = 1e18; // far more than the range can absorb before -10
        uint256 b0 = token0.balanceOf(address(lp));
        uint256 b1 = token1.balanceOf(address(lp));
        (int256 a0, int256 a1) = lp.swap(ipool, true, want, limit);
        assertGt(a0, 0);
        assertLt(uint256(a0), want, "stopped early");
        assertLt(a1, 0, "the pool pays token1 out");
        (uint160 sqrtP, int24 tick) = ClPoolLib.slot0Tick(ipool);
        assertEq(sqrtP, limit, "price is the limit");
        assertEq(tick, -10);
        assertEq(b0 - token0.balanceOf(address(lp)), uint256(a0));
        assertEq(token1.balanceOf(address(lp)) - b1, uint256(-a1));
    }

    function test_SwapBelowTheLimitConsumesTheWholeInput() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        uint160 limit = TickPrice.sqrtPriceX96AtTick(-900);
        (int256 a0, int256 a1) = lp.swap(ipool, true, 1e12, limit);
        assertEq(a0, 1e12);
        assertLt(a1, 0);
        (uint160 sqrtP,) = ClPoolLib.slot0Tick(ipool);
        assertLt(sqrtP, TickPrice.sqrtPriceX96AtTick(0));
        assertGt(sqrtP, limit);
    }

    function test_SwapUpPaysToken0Out() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        uint160 limit = TickPrice.sqrtPriceX96AtTick(10);
        (int256 a0, int256 a1) = lp.swap(ipool, false, 1e18, limit);
        assertGt(a1, 0);
        assertLt(a0, 0);
        (uint160 sqrtP, int24 tick) = ClPoolLib.slot0Tick(ipool);
        assertEq(sqrtP, limit);
        assertEq(tick, 10);
    }

    function test_SwapRateScalesTheOutput() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        uint160 limit = TickPrice.sqrtPriceX96AtTick(-900);
        uint256 snap = vm.snapshotState();
        (, int256 full) = lp.swap(ipool, true, 1e12, limit);
        vm.revertToState(snap);
        pool.setSwapRate(5000);
        (, int256 half) = lp.swap(ipool, true, 1e12, limit);
        assertApproxEqAbs(uint256(-half), uint256(-full) / 2, 1);
    }

    function test_SwapRevertsWhenTheCallbackUnderpays() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        lp.setShortBy(1);
        vm.expectRevert(bytes("IIA"));
        lp.swap(ipool, true, 1e12, TickPrice.sqrtPriceX96AtTick(-900));
    }

    function test_SwapRejectsALimitOnTheWrongSide() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        vm.expectRevert(bytes("SPL"));
        lp.swap(ipool, true, 1e12, TickPrice.sqrtPriceX96AtTick(10)); // down-swap with a limit above the price
        vm.expectRevert(bytes("SPL"));
        lp.swap(ipool, false, 1e12, TickPrice.sqrtPriceX96AtTick(-10));
    }

    function test_HugeSwapsOnlyTradeTheRangeDepthAndThePoolStaysSolvent() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        uint160 floorLimit = TickPrice.sqrtPriceX96AtTick(-800_000);
        (int256 a0, int256 a1) = lp.swap(ipool, true, 1e29, floorLimit);
        assertEq(pool.tick(), -800_000, "past the range the price moves freely to the limit");
        assertGt(a0, 0);
        assertLt(uint256(a0), 1e29, "partial fill: only the range's own depth traded");
        assertLt(a1, 0);
        // the other way: through the range again, then free to the limit
        (a0, a1) = lp.swap(ipool, false, 1e29, TickPrice.sqrtPriceX96AtTick(800_000));
        assertEq(pool.tick(), 800_000);
        assertGt(a1, 0);
        assertLt(a0, 0);
        // and the position can still be exited in full
        (uint256 got0, uint256 got1) = lp.burn(ipool, LOWER, UPPER, LIQ);
        (uint128 c0, uint128 c1) = lp.collect(ipool, LOWER, UPPER);
        assertEq(c0, got0);
        assertEq(c1, got1);
        assertLe(token0.balanceOf(address(pool)), 2, "dust only left in the pool");
        assertLe(token1.balanceOf(address(pool)), 2);
    }

    function test_SwapWithNoPositionsMovesFreelyAndTradesNothing() public {
        (int256 a0, int256 a1) = lp.swap(ipool, true, 1e12, TickPrice.sqrtPriceX96AtTick(-100));
        assertEq(a0, 0);
        assertEq(a1, 0);
        assertEq(pool.tick(), -100, "no funded range anywhere: the price moves to the limit");
    }

    function test_SwapFromAnEmptyGapTradesThroughTheNextFundedRange() public {
        pool.setPrice(3000); // far above the range: the mint below holds token1 only
        lp.mint(ipool, LOWER, UPPER, LIQ);
        uint160 limit = TickPrice.sqrtPriceX96AtTick(-500);
        (int256 a0, int256 a1) = lp.swap(ipool, true, 1e12, limit);
        // the price did not teleport to -500: it entered the range at UPPER and traded down through it
        assertGt(a0, 0, "traded");
        assertLt(a1, 0);
        assertGt(pool.tick(), -500);
        assertLt(pool.tick(), UPPER);
        lp.burn(ipool, LOWER, UPPER, LIQ);
        lp.collect(ipool, LOWER, UPPER);
    }

    /// @dev Regression: up to exactly UPPER (the range is then all token1), then down, then exit.
    function test_UpToTheUpperEdgeThenDownThenExit() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        lp.swap(ipool, false, 1e29, TickPrice.sqrtPriceX96AtTick(UPPER));
        assertEq(pool.tick(), UPPER);
        (int256 a0, int256 a1) = lp.swap(ipool, true, 1e14, TickPrice.sqrtPriceX96AtTick(-500));
        assertGt(a0, 0, "trades into the range from its upper edge");
        assertLt(a1, 0);
        assertLt(pool.tick(), UPPER);
        (uint256 got0, uint256 got1) = lp.burn(ipool, LOWER, UPPER, LIQ);
        (uint128 c0, uint128 c1) = lp.collect(ipool, LOWER, UPPER);
        assertEq(c0, got0);
        assertEq(c1, got1);
    }

    function test_AdjacentRangesAreCrossed() public {
        pool.setPrice(500); // inside A, above B
        lp.mint(ipool, 0, UPPER, LIQ); // range A, holds the price
        lp.mint(ipool, LOWER, 0, LIQ); // range B, directly below
        (int256 a0,) = lp.swap(ipool, true, 1e29, TickPrice.sqrtPriceX96AtTick(-800_000));
        assertGt(a0, 0);
        assertEq(pool.tick(), -800_000, "through A and B, then free to the limit: nothing funded is left below");
        lp.burn(ipool, 0, UPPER, LIQ);
        lp.burn(ipool, LOWER, 0, LIQ);
        lp.collect(ipool, 0, UPPER);
        lp.collect(ipool, LOWER, 0);
    }

    function test_OwnerAndRangeSeparatePositions() public {
        lp.mint(ipool, LOWER, UPPER, LIQ);
        vm.expectRevert(bytes("LS"));
        pool.burn(LOWER, UPPER, LIQ); // this test contract holds nothing in the range
        vm.prank(address(lp));
        vm.expectRevert(bytes("LS"));
        pool.burn(LOWER, UPPER + SPACING, LIQ); // nor does the payer in another range
    }

    // ------------------------------------------------------------------------------------------- twap modes

    function test_SpotMovesWhileTheHookTwapStaysPut() public {
        pool.setPrice(100);
        lp.mint(ipool, LOWER, UPPER, LIQ);
        pool.setTwapTick(100);
        pool.setPrice(900); // manipulated spot
        (, int24 spot) = ClPoolLib.slot0Tick(ipool);
        assertEq(spot, 900);
        assertEq(ClPoolLib.twapTick(ipool, 1800), 100, "twap did not follow");
        // a real trade (the price is inside the funded range) moves spot too, and the twap still stays
        (int256 a0,) = lp.swap(ipool, true, 1e14, TickPrice.sqrtPriceX96AtTick(-50));
        assertGt(a0, 0, "a real trade");
        (, spot) = ClPoolLib.slot0Tick(ipool);
        assertLt(spot, 900);
        assertEq(ClPoolLib.twapTick(ipool, 1800), 100);
    }

    function test_ClearTwapTickFollowsSpotAgain() public {
        pool.setTwapTick(-5);
        assertEq(ClPoolLib.twapTick(ipool, 1800), -5);
        pool.clearTwapTick();
        pool.setPrice(321);
        assertEq(ClPoolLib.twapTick(ipool, 1800), 321);
        pool.setTickCumulatives(0, -10);
        pool.clearTwapTick();
        assertEq(ClPoolLib.twapTick(ipool, 1800), 321, "raw mode is cleared too");
    }

    function test_ObserveWithoutWarpRevertsOldInsteadOfPanicking() public {
        vm.warp(100);
        vm.expectRevert(bytes("OLD"));
        this.twapExternal(1800);
        pool.setTickCumulatives(0, 5);
        vm.expectRevert(bytes("OLD"));
        this.twapExternal(1800);
    }

    // ---------------------------------------------------------------------------------------- wrapped native

    function test_WrappedNativeDepositAndWithdraw() public {
        MockWrappedNative w = new MockWrappedNative();
        address user = makeAddr("user");
        vm.deal(user, 3 ether);
        vm.startPrank(user);
        IWrappedNative(address(w)).deposit{value: 2 ether}();
        assertEq(w.balanceOf(user), 2 ether);
        assertEq(address(w).balance, 2 ether);
        IWrappedNative(address(w)).withdraw(0.5 ether);
        vm.stopPrank();
        assertEq(w.balanceOf(user), 1.5 ether);
        assertEq(user.balance, 1.5 ether);
        assertEq(w.totalSupply(), 1.5 ether);
    }

    function test_WrappedNativeWithdrawMoreThanOwnedReverts() public {
        MockWrappedNative w = new MockWrappedNative();
        vm.expectRevert();
        w.withdraw(1);
    }
}
