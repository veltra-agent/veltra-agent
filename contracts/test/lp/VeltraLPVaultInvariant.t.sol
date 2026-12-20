// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {LPFactoryStub, LPMaker} from "./LPFixture.sol";
import {IClPool} from "../../src/lp/IClPool.sol";
import {VeltraLPVault} from "../../src/lp/VeltraLPVault.sol";
import {VeltraClMath} from "../../src/lp/VeltraClMath.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {MockClPool} from "../mocks/MockClPool.sol";
import {MockERC20Tracked} from "../mocks/MockERC20Tracked.sol";

/// @notice Drives the real vault (no harness doors) as its operator, with random rebalances (bands, swap sizes and
///         directions), probes of owner-only functions and callbacks, time warps, price moves by a second trader,
///         TWAP shifts, fee accruals and owner pauses. It never calls `withdraw`, so every token that leaves the
///         vault in a run left through an operator action.
contract LPRebalanceHandler is Test {
    /// @dev Band widths are multiples of this; the band's edges sit on the pool's own spacing.
    int256 internal constant STEP = 50;

    VeltraLPVault internal immutable vault;
    MockClPool internal immutable pool;
    LPMaker internal immutable maker;
    /// @dev The operator's own trader, for sandwiches.
    LPMaker internal immutable attacker;
    address internal immutable owner;
    address internal immutable operator;
    int24 internal immutable center;

    uint256 public rebalances;
    uint256 public rejected;
    uint256 public sandwiches;
    /// @dev Set if any successful operator rebalance lost more than 1% of the vault's value at the TWAP.
    bool public lossTooBig;
    uint256 public worstLossBps;

    constructor(VeltraLPVault vault_, MockClPool pool_, LPMaker maker_, address owner_, address operator_, int24 c) {
        vault = vault_;
        pool = pool_;
        maker = maker_;
        attacker = new LPMaker(IClPool(address(pool_)));
        owner = owner_;
        operator = operator_;
        center = c;
    }

    /// @notice The operator re-centres around the current tick with a random band and an optional swap. Half the
    ///         time it first waits out the interval, so that runs reach the later guards as well as `TooSoon`.
    function rebalance(int256 offset, uint256 halfSteps, bool zeroForOne, uint256 amountSeed, uint256 minOutSeed)
        external
    {
        if (amountSeed % 2 == 0) {
            (,, uint32 minInterval,,) = vault.params();
            uint256 next = vault.lastRebalanceAt() + minInterval;
            // forge-lint: disable-next-line(block-timestamp)
            if (block.timestamp < next) vm.warp(next);
        }
        (int24 lower, int24 upper) = _band(offset, halfSteps);
        uint256 amountIn = _amountIn(zeroForOne, amountSeed);
        uint256 minOut = minOutSeed % 4 == 0 ? bound(minOutSeed, 0, 1e18) : 0;
        // the loss is comparable only while the TWAP is pinned (in follow-spot mode the swap moves it)
        bool pinned = pool.twapMode() == MockClPool.TwapMode.HOOK;
        uint256 before = pinned ? _valueWithFees() : 0;
        vm.prank(operator);
        try vault.rebalance(lower, upper, zeroForOne, amountIn, minOut, keccak256("inv")) {
            ++rebalances;
            if (pinned) _recordLoss(before, _valueWithFees());
        } catch {
            ++rejected;
        }
    }

    /// @dev A band of 100 to 4,000 ticks whose middle is within 300 ticks of the current tick.
    function _band(int256 offset, uint256 halfSteps) internal view returns (int24 lower, int24 upper) {
        int256 mid = int256(vault.currentTick()) + bound(offset, -300, 300);
        int256 half = int256(bound(halfSteps, 1, 40)) * STEP;
        int256 lo = _floorToSpacing(mid - half);
        // Safe: within a few thousand ticks of a valid tick.
        // forge-lint: disable-start(unsafe-typecast)
        lower = int24(lo);
        upper = int24(lo + 2 * half);
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @dev Up to everything the vault holds of the input token (position at spot plus idle).
    function _amountIn(bool zeroForOne, uint256 seed) internal view returns (uint256) {
        (uint256 p0, uint256 p1) = vault.positionAmounts();
        (uint256 i0, uint256 i1) = vault.idle();
        uint256 have = zeroForOne ? p0 + i0 : p1 + i1;
        return have == 0 ? 0 : bound(seed, 0, have);
    }

    /// @notice A hostile operator: it pins the TWAP (the average lags), pushes spot toward the edge of the allowed
    ///         deviation with its own trader, adds liquidity there, and rebalances with a large swap into that price
    ///         and `minSwapOut = 0`. When the rebalance succeeds, the value at the same TWAP must not drop by more
    ///         than 1% (the vault's `LP_REBALANCE_SLIPPAGE_BPS`).
    function sandwich(bool sellToken1, uint256 pushSeed, uint256 amountSeed, uint256 halfSteps) external {
        _push(sellToken1, pushSeed);
        (int24 lower, int24 upper) = _band(0, halfSteps);
        uint256 amountIn = _amountIn(!sellToken1, amountSeed);
        uint256 before = _valueWithFees();
        vm.prank(operator);
        try vault.rebalance(lower, upper, !sellToken1, amountIn, 0, keccak256("sandwich")) {
            ++sandwiches;
            _recordLoss(before, _valueWithFees());
        } catch {
            ++rejected;
        }
    }

    /// @dev Pins the TWAP at spot, pushes spot up to `maxDeviationTicks` toward where the vault's sale fills worst,
    ///      adds the attacker's liquidity there, and waits out the interval.
    function _push(bool up, uint256 pushSeed) internal {
        int24 tick = vault.currentTick();
        pool.setTwapTick(tick);
        (,, uint32 minInterval, uint24 maxDev,) = vault.params();
        int256 push = int256(bound(pushSeed, 0, uint256(maxDev)));
        int256 target = up ? int256(tick) + push : int256(tick) - push;
        int256 j = _floorToSpacing(target);
        // Safe: within maxDev (<= 1000) of a valid tick.
        // forge-lint: disable-start(unsafe-typecast)
        if (push > 0) attacker.swapToTick(!up, 1e40, int24(target));
        attacker.provide(int24(j - 100), int24(j + 100), 1e17);
        // forge-lint: disable-end(unsafe-typecast)
        uint256 next = vault.lastRebalanceAt() + minInterval;
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < next) vm.warp(next);
    }

    /// @dev The vault's value at the TWAP including the fees its position has earned but not collected (owed in the
    ///      mock plus accrued since its last poke), which `valueInStable` leaves out.
    function _valueWithFees() internal view returns (uint256) {
        (int24 lower, int24 upper) = vault.ticks();
        (uint128 liq, uint256 g0, uint256 g1, uint256 owed0, uint256 owed1) =
            pool.positions(keccak256(abi.encodePacked(address(vault), lower, upper)));
        owed0 += VeltraClMath.mulDiv(liq, pool.feeGrowth0X128() - g0, 1 << 128);
        owed1 += VeltraClMath.mulDiv(liq, pool.feeGrowth1X128() - g1, 1 << 128);
        return vault.valueInStable()
            + VeltraClMath.stableValue(
            TickPrice.sqrtPriceX96AtTick(vault.twapTick()), owed0, owed1, vault.stableIsToken0()
        );
    }

    function _recordLoss(uint256 before, uint256 afterValue) internal {
        if (afterValue >= before) return;
        uint256 lossBps = (before - afterValue) * 10_000 / before;
        if (lossBps > worstLossBps) worstLossBps = lossBps;
        if (afterValue < before * 9900 / 10_000) lossTooBig = true;
    }

    /// @notice A hostile or confused operator tries everything that is not its job. Each must fail.
    function probe(uint8 which, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        address token = vault.token0();
        vm.startPrank(operator);
        bool ok;
        if (which % 7 == 0) {
            (ok,) = address(vault).call(abi.encodeCall(vault.withdraw, (token, amount, operator)));
        } else if (which % 7 == 1) {
            (ok,) = address(vault).call(abi.encodeCall(vault.exit, ()));
        } else if (which % 7 == 2) {
            (ok,) = address(vault).call(abi.encodeCall(vault.setOperator, (operator)));
        } else if (which % 7 == 3) {
            // Safe: amount <= 1e24.
            // forge-lint: disable-next-line(unsafe-typecast)
            (ok,) = address(vault).call(abi.encodeCall(vault.uniswapV3SwapCallback, (int256(amount), -1, "")));
        } else if (which % 7 == 4) {
            (ok,) = address(vault).call(abi.encodeCall(vault.uniswapV3MintCallback, (amount, amount, "")));
        } else if (which % 7 == 5) {
            (ok,) = address(vault).call(abi.encodeCall(vault.withdrawNative, (amount, operator)));
        } else {
            (ok,) = address(vault).call(abi.encodeCall(vault.depositAndRebalance, (0, 0, false, 0, 0, -50, 50)));
        }
        vm.stopPrank();
        assertFalse(ok, "operator probe succeeded");
    }

    function warp(uint256 secondsAhead) external {
        vm.warp(block.timestamp + bound(secondsAhead, 0, 2 hours));
    }

    /// @notice Another trader moves the price up to 400 ticks, staying within 3,000 ticks of the start.
    function movePrice(bool down, uint256 ticks) external {
        int256 tick = vault.currentTick();
        int256 step = int256(bound(ticks, 1, 400));
        int256 target = down ? tick - step : tick + step;
        if (target < int256(center) - 3000) target = int256(center) - 3000;
        if (target > int256(center) + 3000) target = int256(center) + 3000;
        if (target == tick) return;
        // forge-lint: disable-next-line(unsafe-typecast)
        maker.swapToTick(target < tick, 1e40, int24(target));
    }

    function setTwap(int256 offset, bool follow) external {
        if (follow) {
            pool.clearTwapTick();
        } else {
            // forge-lint: disable-next-line(unsafe-typecast)
            pool.setTwapTick(int24(int256(vault.currentTick()) + bound(offset, -200, 200)));
        }
    }

    function accrueFees(uint256 usdgFee, uint256 wethFee) external {
        usdgFee = bound(usdgFee, 0, 5e6);
        wethFee = bound(wethFee, 0, 0.1e18);
        if (vault.stableIsToken0()) pool.accrueFees(usdgFee, wethFee);
        else pool.accrueFees(wethFee, usdgFee);
    }

    /// @notice The owner pauses (one time in four) or resumes the operator.
    function pause(uint8 seed) external {
        vm.prank(owner);
        vault.setPaused(seed % 4 == 0);
    }

    function _floorToSpacing(int256 t) internal view returns (int256 q) {
        int256 spacing = vault.tickSpacing();
        q = t / spacing;
        if (t < 0 && t % spacing != 0) q -= 1;
        q *= spacing;
    }
}

/// @notice Invariants: tokens leave the vault only to the pool during operator activity, and the owner can
///         always exit and withdraw everything, with the oracle broken and whatever the operator did. Run once per
///         token order (the two contracts at the end of the file).
abstract contract VeltraLPVaultInvariantBase is Test {
    /// @dev The test price with USDG as token0; in the other order the same price is the negated tick.
    int24 internal constant TICK0 = 239_400;
    uint128 internal constant MAKER_LIQ = 1e16;

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");

    MockERC20Tracked internal usdg;
    MockERC20Tracked internal weth;
    MockClPool internal pool;
    LPMaker internal maker;
    VeltraLPVault internal vault;
    LPRebalanceHandler internal handler;

    /// @dev The pool under test; USDG and WETH exist already.
    function _newPool() internal virtual returns (MockClPool);

    function setUp() public {
        vm.warp(1_750_000_000);
        usdg = new MockERC20Tracked("Mock USDG", "mUSDG", 6);
        weth = new MockERC20Tracked("Mock WETH", "mWETH", 18);
        pool = _newPool();
        bool usdg0 = pool.token0() == address(usdg);
        int24 start = usdg0 ? TICK0 : -TICK0;
        pool.setPrice(start);
        LPFactoryStub factory = new LPFactoryStub(1000e6);
        vault = factory.deployVault(
            owner,
            operator,
            IClPool(address(pool)),
            address(weth),
            address(usdg),
            1800,
            VeltraLPVault.Params({
                minWidth: 100, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: 150, maxDailyLossBps: 200
            })
        );
        maker = new LPMaker(IClPool(address(pool)));
        maker.provide(start - 20_000, start + 20_000, MAKER_LIQ);

        usdg.mint(owner, 300e6);
        weth.mint(owner, 7.5e18);
        vm.startPrank(owner);
        usdg.approve(address(vault), type(uint256).max);
        weth.approve(address(vault), type(uint256).max);
        if (usdg0) vault.deposit(300e6, 7.5e18);
        else vault.deposit(7.5e18, 300e6);
        vm.stopPrank();

        usdg.watch(address(vault));
        weth.watch(address(vault));

        handler = new LPRebalanceHandler(vault, pool, maker, owner, operator, start);
        targetContract(address(handler));
    }

    function invariant_OnlyPoolReceivesTokensFromOperatorActions() public view {
        _assertOnlyPool(usdg);
        _assertOnlyPool(weth);
    }

    function invariant_NoOperatorRebalanceLosesMoreThanOnePercent() public view {
        assertFalse(handler.lossTooBig());
        assertLe(handler.worstLossBps(), 100);
    }

    /// @dev The operator's losses in the current 24 h window stay within the daily budget.
    function invariant_OperatorLossWithinDailyBudget() public view {
        (,,,, uint16 bps) = vault.params();
        assertLe(vault.lossInWindow(), vault.lossWindowValue() * bps / 10_000);
    }

    function invariant_OwnerCanAlwaysExitAndWithdrawAll() public {
        uint256 snap = vm.snapshotState();
        _exitAndWithdrawAll();
        vm.revertToState(snap);
    }

    /// @dev The handler is not vacuous: a fixed sequence rebalances, swaps, and moves tokens to the pool only.
    function test_HandlerExercisesRebalances() public {
        bool usdg0 = vault.stableIsToken0();
        handler.rebalance(0, 20, false, 0, 1);
        // the key `_valueWithFees` and `_exitAndWithdrawAll` read really is the vault's position
        (int24 lower, int24 upper) = vault.ticks();
        (uint128 liq,,,,) = pool.positions(keccak256(abi.encodePacked(address(vault), lower, upper)));
        assertEq(liq, vault.liquidity());
        assertGt(liq, 0);
        handler.accrueFees(1e6, 1e16);
        handler.movePrice(usdg0, 300); // ETH up
        handler.warp(2 hours);
        handler.rebalance(0, 20, usdg0, 50e6, 1); // sells USDG
        handler.probe(3, 1e6);
        handler.pause(0);
        handler.warp(2 hours);
        handler.rebalance(0, 20, !usdg0, 1e18, 1); // sells WETH
        assertEq(handler.rebalances(), 2);
        assertEq(handler.rejected(), 1);
        handler.pause(1);
        handler.sandwich(usdg0, 149, 1e18, 20); // the vault sells WETH
        assertEq(handler.sandwiches(), 1);
        assertFalse(handler.lossTooBig());
        assertGt(usdg.outCount(), 0);
        assertGt(weth.outCount(), 0);
        _assertOnlyPool(usdg);
        _assertOnlyPool(weth);
        (uint256 f0, uint256 f1) = vault.feesEarned();
        assertGt(f0 + f1, 0);
        _exitAndWithdrawAll();
    }

    function _assertOnlyPool(MockERC20Tracked token) internal view {
        uint256 n = token.outCount();
        for (uint256 i; i < n; ++i) {
            (address to,) = token.outAt(i);
            assertEq(to, address(pool), "a token left the vault to someone other than the pool");
        }
    }

    /// @dev With the oracle broken (no TWAP), the vault paused and the operator still set: exit, then withdraw both
    ///      tokens in full, empties the vault and leaves the vault's pool position with nothing in it or owed.
    function _exitAndWithdrawAll() internal {
        (int24 lower, int24 upper) = vault.ticks();
        pool.setObserveReverts(true);
        vm.startPrank(owner);
        vault.setPaused(true);
        vault.exit();
        (uint256 i0, uint256 i1) = vault.idle();
        if (i0 > 0) vault.withdraw(vault.token0(), i0, owner);
        if (i1 > 0) vault.withdraw(vault.token1(), i1, owner);
        vm.stopPrank();
        assertEq(usdg.balanceOf(address(vault)), 0);
        assertEq(weth.balanceOf(address(vault)), 0);
        assertEq(vault.liquidity(), 0);
        (uint128 liq,,, uint256 owed0, uint256 owed1) =
            pool.positions(keccak256(abi.encodePacked(address(vault), lower, upper)));
        assertEq(liq, 0);
        assertEq(owed0 + owed1, 0);
    }
}

/// @notice USDG is token0, with a wide tick spacing.
contract VeltraLPVaultInvariantTest is VeltraLPVaultInvariantBase {
    function _newPool() internal override returns (MockClPool) {
        return new MockClPool(address(usdg), address(weth), 50, 400);
    }
}

/// @notice The main pool's shape: WETH is token0, tick spacing 1, fee 100.
contract VeltraLPVaultInvariantMainPoolTest is VeltraLPVaultInvariantBase {
    function _newPool() internal override returns (MockClPool) {
        return new MockClPool(
            address(weth), address(usdg), RobinhoodChain.MAIN_POOL_TICK_SPACING, RobinhoodChain.MAIN_POOL_FEE
        );
    }
}
