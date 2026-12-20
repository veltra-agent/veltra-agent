// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IClPool} from "../../src/lp/IClPool.sol";
import {VeltraClMath} from "../../src/lp/VeltraClMath.sol";
import {VeltraLPVault} from "../../src/lp/VeltraLPVault.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {MockClPool} from "../mocks/MockClPool.sol";
import {LPFixture, LPMaker} from "./LPFixture.sol";

/// @notice The vault on a pool with the main pool's shape: WETH is token0, USDG is token1, tick spacing 1, fee 100. A
///         higher ETH price is a higher tick here, the other way round from `LPFixture`. The price is a test input.
contract VeltraLPVaultMainPoolTest is LPFixture {
    /// @dev Test price: about 2,000 USDG per ETH.
    int24 internal constant T = -200_311;
    /// @dev Odd on purpose: every tick is valid at spacing 1.
    int24 internal constant LO = T - 333;
    int24 internal constant HI = T + 334;
    bytes32 internal constant REASON = keccak256("out_of_range");
    /// @dev Deep enough that a few hundred dollars move the price by less than a tick.
    uint128 internal constant DEEP = 1e18;
    /// @dev Shallow: about 0.017 ETH (or 33 USDG) moves the price by 150 ticks.
    uint128 internal constant SHALLOW = 1e14;

    LPMaker internal maker;

    function setUp() public override {
        super.setUp();
        pool = new MockClPool(
            address(weth), address(usdg), RobinhoodChain.MAIN_POOL_TICK_SPACING, RobinhoodChain.MAIN_POOL_FEE
        );
        pool.setPrice(T);
        vault = factory.deploy(
            owner, operator, IClPool(address(pool)), address(weth), address(usdg), TWAP_WINDOW, _mainParams(150)
        );
        maker = new LPMaker(IClPool(address(pool)));
        _fund(owner, vault, 10_000e6, 10e18);
        vm.deal(owner, 10 ether);
        vm.deal(address(weth), 1000 ether); // minted mock WETH has no ETH behind it
    }

    function _mainParams(uint24 maxDeviation) internal pure returns (VeltraLPVault.Params memory) {
        return VeltraLPVault.Params({
            minWidth: 2, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: maxDeviation, maxDailyLossBps: 200
        });
    }

    function _provide(uint128 liquidity) internal {
        maker.provide(T - 20_000, T + 20_000, liquidity);
    }

    /// @dev $400: 0.1 ETH and 200 USDG.
    function _deposit() internal {
        vm.prank(owner);
        vault.deposit(0.1e18, 200e6);
    }

    function _rb(address who, bool sellEth, uint256 amountIn, uint256 minOut) internal {
        vm.prank(who);
        vault.rebalance(LO, HI, sellEth, amountIn, minOut, REASON);
    }

    function test_ReadsTheOrderAndValuesInUsdg() public {
        assertEq(vault.token0(), address(weth));
        assertEq(vault.token1(), address(usdg));
        assertFalse(vault.stableIsToken0());
        assertEq(vault.tickSpacing(), 1);
        _deposit();
        assertApproxEqRel(vault.valueInStable(), 400e6, 0.001e18);
        // ETH up is a higher tick: 953 ticks is +10%, on the ETH half only
        pool.setPrice(T + 953);
        assertApproxEqRel(vault.valueInStable(), 420e6, 0.001e18);
    }

    function test_OpensFromNativeEthAlone() public {
        _provide(DEEP);
        uint256 nativeBefore = owner.balance;
        vm.expectEmit(address(vault));
        emit VeltraLPVault.Deposited(0.2e18, 0); // native ETH counts as WETH, the pool's token0
        vm.prank(owner);
        vault.depositAndRebalance{value: 0.2 ether}(0, 0, true, 0.1e18, 197e6, LO, HI);
        assertEq(nativeBefore - owner.balance, 0.2 ether);
        assertEq(address(vault).balance, 0);

        (int24 lower, int24 upper, uint128 liquidity) = vault.position();
        assertEq(lower, LO);
        assertEq(upper, HI);
        assertGt(liquidity, 0);
        (uint256 p0, uint256 p1) = vault.positionAmounts();
        assertApproxEqRel(p0, 0.1e18, 0.02e18);
        assertApproxEqRel(p1, 200e6, 0.02e18);
        assertApproxEqRel(vault.valueInStable(), 400e6, 0.005e18);
    }

    function test_SellingEthStopsAtTheAverageMinusTheDeviation() public {
        _provide(SHALLOW);
        _deposit();
        _rb(operator, true, 0.1e18, 0);
        assertEq(pool.sqrtPriceX96(), TickPrice.sqrtPriceX96AtTick(T - 150));
    }

    function test_SellingUsdgStopsAtTheAveragePlusTheDeviation() public {
        _provide(SHALLOW);
        _deposit();
        _rb(operator, false, 200e6, 0);
        assertEq(pool.sqrtPriceX96(), TickPrice.sqrtPriceX96AtTick(T + 150));
    }

    function test_RevertWhen_PriceOffAverageEitherWay() public {
        _provide(DEEP);
        _deposit();
        pool.setTwapTick(T + 151);
        vm.expectRevert(VeltraLPVault.PriceOffAverage.selector);
        _rb(operator, false, 0, 0);
        pool.setTwapTick(T - 151);
        vm.expectRevert(VeltraLPVault.PriceOffAverage.selector);
        _rb(operator, false, 0, 0);
        pool.setTwapTick(T - 150);
        _rb(operator, false, 0, 0);
    }

    function test_RevertWhen_SwapOutputBelowMin() public {
        _provide(DEEP);
        _deposit();
        vm.expectRevert(VeltraLPVault.InsufficientOutput.selector);
        _rb(operator, true, 0.05e18, 101e6); // worth about 100 USDG
        vm.expectRevert(VeltraLPVault.InsufficientOutput.selector);
        _rb(operator, false, 100e6, 0.051e18); // worth about 0.05 ETH
        _rb(operator, true, 0.05e18, 99e6);
    }

    function test_RevertWhen_DepositAboveBetaCap() public {
        vm.startPrank(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        vault.deposit(0.4e18, 300e6); // about $1,100
        vault.deposit(0.4e18, 190e6); // about $990
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        vault.deposit{value: 0.01 ether}(0, 0); // about $20 more
        vm.stopPrank();
    }

    /// @dev The average tick is rounded down, which undervalues ETH when WETH is token0. The cap must count ETH at the
    ///      upper edge, so a vault really worth more than the cap never passes.
    function test_CapCountsEthAtTheUpperEdgeOfTheAverageTick() public {
        _provide(DEEP);
        pool.setTickCumulatives(0, int56(T) * 1800 + 1799); // a mean of T + 0.9994
        assertEq(vault.twapTick(), T);
        uint256 rounded = VeltraClMath.stableValue(TickPrice.sqrtPriceX96AtTick(T), 0.4e18, 0, false);
        uint256 edge = VeltraClMath.stableValue(TickPrice.sqrtPriceX96AtTick(T + 1), 0.4e18, 0, false);
        assertGt(edge, rounded + 0.07e6); // one tick of about $800

        factory.setBetaCap(edge); // above the rounded value, but not above the rounded-up bound
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        vault.deposit(0.4e18, 0);
        factory.setBetaCap(edge + 1);
        vm.prank(owner);
        vault.deposit(0.4e18, 0);
        assertEq(vault.valueInStable(), rounded); // the view still rounds down

        // a rebalance uses the same bound (this one sells half, so count half the tick)
        factory.setBetaCap(rounded);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        _rb(operator, true, 0.2e18, 0);
        factory.setBetaCap(edge + 1);
        _rb(operator, true, 0.2e18, 0);
    }

    function test_AboveTheCapOnlyTheOwnerMovesFundsOut() public {
        _provide(DEEP);
        vm.prank(owner);
        vault.deposit(0.3e18, 390e6); // about $990
        _rb(operator, false, 0, 0);
        maker.swapToTick(false, 1e40, T + 300); // ETH up 3%, still in the band
        vm.warp(block.timestamp + 3600);
        assertGt(vault.valueInStable(), BETA_CAP);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        _rb(operator, false, 0, 0);

        vm.startPrank(owner);
        vault.exit();
        (uint256 i0, uint256 i1) = vault.idle();
        vault.withdraw(address(weth), i0, owner);
        vault.withdraw(address(usdg), i1, owner);
        vm.stopPrank();
        assertEq(vault.valueInStable(), 0);
    }

    function test_RevertWhen_RebalanceLosesOverOnePercent() public {
        _provide(DEEP);
        _deposit();
        pool.setTwapTick(T);
        pool.setSwapRate(9700); // 3% lost on a swap of about half the value
        vm.expectPartialRevert(VeltraLPVault.RebalanceLoss.selector);
        _rb(operator, true, 0.09e18, 0);
        vm.expectPartialRevert(VeltraLPVault.RebalanceLoss.selector);
        _rb(operator, false, 180e6, 0);
        vm.expectPartialRevert(VeltraLPVault.RebalanceLoss.selector);
        _rb(owner, true, 0.09e18, 0);
    }

    function test_RevertWhen_DailyLossBudgetSpent() public {
        _provide(DEEP);
        _deposit();
        pool.setTwapTick(T);
        pool.setSwapRate(9800); // each swap below loses about 0.9% of the value
        uint256 value0 = vault.valueInStable();
        _rb(operator, true, 0.09e18, 0);
        assertEq(vault.lossWindowValue(), value0);
        assertApproxEqRel(vault.lossInWindow(), value0 * 90 / 10_000, 0.02e18);
        vm.warp(block.timestamp + 3600);
        _rb(operator, false, 180e6, 0);
        vm.warp(block.timestamp + 3600);
        vm.expectPartialRevert(VeltraLPVault.RebalanceBudget.selector);
        _rb(operator, true, 0.09e18, 0);
    }

    function test_FeesAreBookedPerTokenAndExitReturnsEverything() public {
        _deposit();
        _rb(operator, false, 0, 0); // the only liquidity, so all fees are the vault's
        pool.accrueFees(0.001e18, 3e6);
        vm.startPrank(owner);
        vault.exit();
        (uint256 f0, uint256 f1) = vault.feesEarned();
        assertApproxEqAbs(f0, 0.001e18, 2); // WETH
        assertApproxEqAbs(f1, 3e6, 2); // USDG
        (uint256 i0, uint256 i1) = vault.idle();
        assertApproxEqAbs(i0, 0.101e18, 5);
        assertApproxEqAbs(i1, 203e6, 5);

        uint256 nativeBefore = owner.balance;
        vault.withdrawNative(i0, owner);
        vault.withdraw(address(usdg), i1, owner);
        vm.stopPrank();
        assertEq(owner.balance - nativeBefore, i0);
        (i0, i1) = vault.idle();
        assertEq(i0 + i1, 0);
    }

    function test_TheNarrowestBandIsTwoTicks() public {
        _provide(DEEP);
        _deposit();
        vm.startPrank(owner);
        vm.expectRevert(VeltraLPVault.BadWidth.selector);
        vault.rebalance(T, T + 1, false, 0, 0, REASON);
        vault.rebalance(T - 1, T + 1, false, 0, 0, REASON);
        vm.stopPrank();
        (int24 lower, int24 upper,) = vault.position();
        assertEq(lower, T - 1);
        assertEq(upper, T + 1);
    }
}
