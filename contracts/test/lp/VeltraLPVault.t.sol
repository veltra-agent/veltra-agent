// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {LPFixture, VeltraLPVaultHarness} from "./LPFixture.sol";
import {IClPool} from "../../src/lp/IClPool.sol";
import {VeltraLPVault} from "../../src/lp/VeltraLPVault.sol";
import {VeltraClMath} from "../../src/lp/VeltraClMath.sol";
import {ReentrancyGuard} from "../../src/ReentrancyGuard.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockClPool} from "../mocks/MockClPool.sol";

/// @dev A token whose `transfer` tries to re-enter the vault and records the revert selector it got back.
contract ReenteringToken {
    mapping(address account => uint256) public balanceOf;
    VeltraLPVault internal _target;
    bytes4 public lastRevert;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function setTarget(VeltraLPVault target) external {
        _target = target;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        if (address(_target) != address(0)) {
            try _target.exit() {
                lastRevert = bytes4(0);
            } catch (bytes memory reason) {
                // Safe: the first four bytes are the error selector, which is what the test compares.
                // forge-lint: disable-next-line(unsafe-typecast)
                lastRevert = bytes4(reason);
            }
        }
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

/// @dev A WETH9-style wrapped native token that unwraps with `transfer`, i.e. a 2300-gas stipend to the receiver.
contract StipendWrappedNative is MockERC20 {
    constructor() MockERC20("Wrapped Native (stipend)", "WNS", 18) {}

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
        totalSupply += msg.value;
    }

    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        payable(msg.sender).transfer(amount);
    }
}

contract VeltraLPVaultTest is LPFixture {
    int24 internal constant LOWER = TICK0 - 500;
    int24 internal constant UPPER = TICK0 + 500;
    /// @dev A power of two, so the mock's fee growth (f * 2^128 / L, then L * growth / 2^128) is exact.
    uint128 internal constant LIQ = 1 << 50;

    // ------------------------------------------------------------------------------------------------- roles

    function test_OnlyOwnerFunctions() public {
        address[2] memory callers = [operator, stranger];
        for (uint256 i; i < callers.length; ++i) {
            vm.startPrank(callers[i]);
            vm.expectRevert(VeltraLPVault.NotOwner.selector);
            vault.deposit(1, 1);
            vm.expectRevert(VeltraLPVault.NotOwner.selector);
            vault.exit();
            vm.expectRevert(VeltraLPVault.NotOwner.selector);
            vault.withdraw(address(usdg), 1, callers[i]);
            vm.expectRevert(VeltraLPVault.NotOwner.selector);
            vault.withdrawNative(1, callers[i]);
            vm.expectRevert(VeltraLPVault.NotOwner.selector);
            vault.setOperator(callers[i]);
            vm.expectRevert(VeltraLPVault.NotOwner.selector);
            vault.setPaused(true);
            vm.expectRevert(VeltraLPVault.NotOwner.selector);
            vault.setParams(_params());
            vm.stopPrank();
        }
    }

    function test_SetOperatorAndPaused() public {
        vm.startPrank(owner);
        vm.expectEmit(address(vault));
        emit VeltraLPVault.OperatorChanged(stranger);
        vault.setOperator(stranger);
        assertEq(vault.operator(), stranger);

        vm.expectEmit(address(vault));
        emit VeltraLPVault.OperatorChanged(address(0));
        vault.setOperator(address(0)); // no operator is allowed
        assertEq(vault.operator(), address(0));

        vm.expectEmit(address(vault));
        emit VeltraLPVault.PausedChanged(true);
        vault.setPaused(true);
        assertTrue(vault.paused());
        vault.setPaused(false);
        assertFalse(vault.paused());
        vm.stopPrank();
    }

    function test_NonReentrantComesFirst() public {
        ReenteringToken bad = new ReenteringToken();
        bad.mint(address(vault), 10);
        bad.setTarget(vault);
        vm.prank(owner);
        vault.withdraw(address(bad), 10, owner);
        // the re-entry came from the token (not the owner) and still failed on the lock, not on the role
        assertEq(bad.lastRevert(), ReentrancyGuard.Reentrancy.selector);
        assertEq(bad.balanceOf(owner), 10);
    }

    // ------------------------------------------------------------------------------------------- construction

    function test_TokenOrderReadFromPool() public {
        assertEq(vault.token0(), address(usdg));
        assertEq(vault.token1(), address(weth));
        assertTrue(vault.stableIsToken0());
        assertEq(vault.tickSpacing(), SPACING);
        assertEq(vault.factory(), address(factory));
        assertEq(vault.owner(), owner);
        assertEq(vault.operator(), operator);
        assertEq(address(vault.pool()), address(pool));
        assertEq(vault.wrappedNative(), address(weth));
        assertEq(vault.twapWindow(), TWAP_WINDOW);
        (uint24 minWidth, uint24 maxWidth, uint32 minInterval, uint24 maxDev, uint16 lossBps) = vault.params();
        assertEq(lossBps, 200);
        assertEq(minWidth, 100);
        assertEq(maxWidth, 20_000);
        assertEq(minInterval, 3600);
        assertEq(maxDev, 150);

        (, VeltraLPVaultHarness flipped) = _deploy(false);
        assertEq(flipped.token0(), address(weth));
        assertEq(flipped.token1(), address(usdg));
        assertFalse(flipped.stableIsToken0());
    }

    function test_RevertWhen_ConstructorInputsBad() public {
        IClPool p = IClPool(address(pool));
        VeltraLPVault.Params memory ok = _params();

        vm.expectRevert(VeltraLPVault.ZeroAddress.selector);
        factory.deploy(address(0), operator, p, address(weth), address(usdg), TWAP_WINDOW, ok);
        vm.expectRevert(VeltraLPVault.ZeroAddress.selector);
        factory.deploy(owner, operator, IClPool(address(0)), address(weth), address(usdg), TWAP_WINDOW, ok);
        vm.expectRevert(VeltraLPVault.ZeroAddress.selector);
        factory.deploy(owner, operator, p, address(0), address(usdg), TWAP_WINDOW, ok);

        // the stable token must be one of the pool's two tokens
        MockERC20 other = new MockERC20("Other", "OTH", 6);
        vm.expectRevert(VeltraLPVault.BadParams.selector);
        factory.deploy(owner, operator, p, address(weth), address(other), TWAP_WINDOW, ok);

        vm.expectRevert(VeltraLPVault.BadParams.selector);
        factory.deploy(owner, operator, p, address(weth), address(usdg), 0, ok);

        VeltraLPVault.Params memory bad = _params();
        bad.minInterval = 899;
        vm.expectRevert(VeltraLPVault.BadParams.selector);
        factory.deploy(owner, operator, p, address(weth), address(usdg), TWAP_WINDOW, bad);

        // operator zero is allowed
        VeltraLPVaultHarness v = factory.deploy(owner, address(0), p, address(weth), address(usdg), TWAP_WINDOW, ok);
        assertEq(v.operator(), address(0));
    }

    // ----------------------------------------------------------------------------------------------- deposits

    function test_DepositWrapsNative() public {
        _fund(owner, vault, 100e6, 1e18);
        vm.deal(owner, 2 ether);

        vm.expectEmit(address(vault));
        emit VeltraLPVault.Deposited(100e6, 3e18);
        vm.prank(owner);
        vault.deposit{value: 2 ether}(100e6, 1e18);

        (uint256 idle0, uint256 idle1) = vault.idle();
        assertEq(idle0, 100e6);
        assertEq(idle1, 3e18);
        assertEq(owner.balance, 0);
        assertEq(address(vault).balance, 0);
        assertEq(address(weth).balance, 2 ether);

        // the other token order: the native side is token0
        (, VeltraLPVaultHarness flipped) = _deploy(false);
        _fund(owner, flipped, 50e6, 0);
        vm.deal(owner, 1 ether);
        vm.expectEmit(address(flipped));
        emit VeltraLPVault.Deposited(1e18, 50e6);
        vm.prank(owner);
        flipped.deposit{value: 1 ether}(0, 50e6);
        (idle0, idle1) = flipped.idle();
        assertEq(idle0, 1e18);
        assertEq(idle1, 50e6);
    }

    function test_RevertWhen_DepositZero() public {
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.ZeroAmount.selector);
        vault.deposit(0, 0);
    }

    function test_RevertWhen_NativeNotAPoolToken() public {
        MockERC20 other = new MockERC20("Other", "OTH", 18);
        MockClPool p = new MockClPool(address(usdg), address(other), SPACING, FEE);
        p.setPrice(TICK0);
        VeltraLPVaultHarness v =
            factory.deploy(owner, operator, IClPool(address(p)), address(weth), address(usdg), TWAP_WINDOW, _params());
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.NativeNotAccepted.selector);
        v.deposit{value: 1 ether}(0, 0);
    }

    function test_RevertWhen_DepositAboveBetaCap() public {
        // stable only: the value is exact, so exactly the cap passes and one raw unit more does not
        _fund(owner, vault, 1000e6 + 1, 0);
        vm.prank(owner);
        vault.deposit(1000e6, 0);
        assertEq(vault.valueInStable(), BETA_CAP);
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        vault.deposit(1, 0);

        // with the volatile token the value is rounded down, so it must stay strictly below the cap
        (, VeltraLPVaultHarness v) = _deploy(true);
        uint256 x = 12_345_678_901_234_567_891; // 12.3... WETH
        uint256 value = VeltraClMath.stableValue(TickPrice.sqrtPriceX96AtTick(TICK0), 0, x, true);
        _fund(owner, v, 0, x);
        factory.setBetaCap(value);
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        v.deposit(0, x);
        factory.setBetaCap(value + 1);
        vm.prank(owner);
        v.deposit(0, x);
        assertEq(v.valueInStable(), value);

        // a later deposit counts what is already there
        factory.setBetaCap(BETA_CAP);
        _fund(owner, v, BETA_CAP - value, 0);
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        v.deposit(BETA_CAP - value, 0);
    }

    function test_DepositCapCountsPositionAtTwap() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        vault.harnessMint(LOWER, UPPER, LIQ);
        (uint256 idle0, uint256 idle1) = vault.idle();
        uint160 sp = TickPrice.sqrtPriceX96AtTick(TICK0);
        (uint256 pos0, uint256 pos1) = VeltraClMath.amountsForLiquidity(
            sp, TickPrice.sqrtPriceX96AtTick(LOWER), TickPrice.sqrtPriceX96AtTick(UPPER), LIQ
        );
        uint256 expected = VeltraClMath.stableValue(sp, idle0 + pos0, idle1 + pos1, true);
        assertEq(vault.valueInStable(), expected);
        assertGt(expected, BETA_CAP); // 1000 USDG idle plus the position

        _fund(owner, vault, 1, 0);
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        vault.deposit(1, 0);
    }

    function test_ValueUsesTwapNotSpot() public {
        _fund(owner, vault, 0, 10e18);
        vm.prank(owner);
        vault.deposit(0, 10e18);
        pool.setTwapTick(TICK0);
        pool.setPrice(TICK0 - 2000); // spot moved (a higher ETH price); the average did not
        assertEq(vault.currentTick(), TICK0 - 2000);
        assertEq(vault.twapTick(), TICK0);
        assertEq(vault.valueInStable(), VeltraClMath.stableValue(TickPrice.sqrtPriceX96AtTick(TICK0), 0, 10e18, true));
    }

    function test_RevertWhen_DepositWithBrokenTwap() public {
        _fund(owner, vault, 10e6, 0);
        pool.setObserveReverts(true);
        vm.prank(owner);
        vm.expectRevert(bytes("MockClPool: observe reverts"));
        vault.deposit(10e6, 0);
    }

    // ----------------------------------------------------------------------------------------------------- exit

    function test_ExitReturnsPrincipalPlusFees() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        (uint256 minted0, uint256 minted1) = vault.harnessMint(LOWER, UPPER, LIQ);
        (int24 l, int24 u, uint128 liq) = vault.position();
        assertEq(l, LOWER);
        assertEq(u, UPPER);
        assertEq(liq, LIQ);

        pool.accrueFees(5e6, 1e17);
        (uint256 principal0, uint256 principal1) = vault.positionAmounts();
        assertLe(minted0 - principal0, 1); // a mint/burn round trip loses at most one wei per token
        assertLe(minted1 - principal1, 1);
        uint256 before0 = usdg.balanceOf(address(vault));
        uint256 before1 = weth.balanceOf(address(vault));

        vm.expectEmit(address(vault));
        emit VeltraLPVault.Exited(principal0 + 5e6, principal1 + 1e17, 5e6, 1e17);
        vm.prank(owner);
        vault.exit();

        (uint256 fees0, uint256 fees1) = vault.feesEarned();
        assertEq(fees0, 5e6);
        assertEq(fees1, 1e17);
        assertEq(usdg.balanceOf(address(vault)), before0 + principal0 + 5e6);
        assertEq(weth.balanceOf(address(vault)), before1 + principal1 + 1e17);
        (l, u, liq) = vault.position();
        assertEq(l, 0);
        assertEq(u, 0);
        assertEq(liq, 0);
        (l, u) = vault.ticks();
        assertEq(l, 0);
        assertEq(u, 0);
        assertEq(pool.totalLiquidity(), 0);
        (uint256 p0, uint256 p1) = vault.positionAmounts();
        assertEq(p0 + p1, 0);

        // a second exit with no position does nothing and keeps the fee record
        vm.expectEmit(address(vault));
        emit VeltraLPVault.Exited(0, 0, 0, 0);
        vm.prank(owner);
        vault.exit();
        (fees0, fees1) = vault.feesEarned();
        assertEq(fees0, 5e6);
        assertEq(fees1, 1e17);
    }

    function test_FeesAddUpOverTwoPositions() public {
        usdg.mint(address(vault), 2000e6);
        weth.mint(address(vault), 200e18);
        vault.harnessMint(LOWER, UPPER, LIQ);
        pool.accrueFees(3e6, 0);
        vm.prank(owner);
        vault.exit();
        vault.harnessMint(LOWER - 1000, UPPER + 1000, LIQ);
        pool.accrueFees(4e6, 2e16);
        vm.prank(owner);
        vault.exit();
        (uint256 fees0, uint256 fees1) = vault.feesEarned();
        assertEq(fees0, 7e6);
        assertEq(fees1, 2e16);
    }

    // ------------------------------------------------------------------------------------------------- withdraw

    function test_WithdrawWhilePausedAndWithBrokenPool() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        vault.harnessMint(LOWER, UPPER, LIQ);
        MockERC20 stray = new MockERC20("Stray", "STR", 18);
        stray.mint(address(vault), 7e18);

        // the operator is gone, the vault is paused, the cap is exceeded and the pool's oracle is broken
        vm.startPrank(owner);
        vault.setOperator(address(0));
        vault.setPaused(true);
        vm.stopPrank();
        factory.setBetaCap(0);
        pool.setObserveReverts(true);
        vm.expectRevert(bytes("MockClPool: observe reverts"));
        vault.twapTick();

        vm.startPrank(owner);
        vault.exit();
        (uint256 idle0, uint256 idle1) = vault.idle();
        vm.expectEmit(address(vault));
        emit VeltraLPVault.Withdrawn(address(usdg), owner, idle0);
        vault.withdraw(address(usdg), idle0, owner);
        vault.withdraw(address(weth), idle1, owner);
        vault.withdraw(address(stray), 7e18, owner); // any token
        vault.setPaused(false); // the owner can still unpause
        vm.stopPrank();

        assertEq(usdg.balanceOf(address(vault)), 0);
        assertEq(weth.balanceOf(address(vault)), 0);
        assertEq(stray.balanceOf(address(vault)), 0);
        assertEq(usdg.balanceOf(owner), idle0);
        assertEq(weth.balanceOf(owner), idle1);
        assertEq(stray.balanceOf(owner), 7e18);
        assertGt(idle0 + idle1, 0);
    }

    function test_RevertWhen_WithdrawBadInputs() public {
        usdg.mint(address(vault), 10);
        vm.startPrank(owner);
        vm.expectRevert(VeltraLPVault.ZeroAddress.selector);
        vault.withdraw(address(usdg), 1, address(0));
        vm.expectRevert(VeltraLPVault.ZeroAmount.selector);
        vault.withdraw(address(usdg), 0, owner);
        vm.expectRevert(VeltraLPVault.ZeroAddress.selector);
        vault.withdrawNative(1, address(0));
        vm.expectRevert(VeltraLPVault.ZeroAmount.selector);
        vault.withdrawNative(0, owner);
        vm.stopPrank();
    }

    function test_WithdrawNative() public {
        vm.deal(owner, 3 ether);
        vm.prank(owner);
        vault.deposit{value: 3 ether}(0, 0);
        address payable to = payable(makeAddr("recipient"));

        vm.startPrank(owner);
        vault.setPaused(true); // also while paused
        vm.expectEmit(address(vault));
        emit VeltraLPVault.Withdrawn(address(0), to, 1 ether);
        vault.withdrawNative(1 ether, to);
        vm.stopPrank();

        assertEq(to.balance, 1 ether);
        assertEq(weth.balanceOf(address(vault)), 2e18);
        assertEq(address(vault).balance, 0);

        // a recipient that refuses native tokens makes the call revert as a whole
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.NativeSendFailed.selector);
        vault.withdrawNative(1 ether, address(usdg));
        assertEq(weth.balanceOf(address(vault)), 2e18);
    }

    function test_RevertWhen_NativeSentByStranger() public {
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (bool ok, bytes memory ret) = address(vault).call{value: 1 ether}("");
        assertFalse(ok);
        // forge-lint: disable-next-line(unsafe-typecast)
        assertEq(bytes4(ret), VeltraLPVault.NativeNotAccepted.selector);
    }

    // ------------------------------------------------------------------------------------------------ callbacks

    function test_RevertWhen_CallbackFromStranger() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        vm.startPrank(stranger);
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3MintCallback(1e6, 1e18, "");
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3SwapCallback(1e6, -1, "");
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3SwapCallback(-1, 1e18, "");
        vm.stopPrank();
        assertEq(usdg.balanceOf(stranger), 0);
        assertEq(weth.balanceOf(stranger), 0);
    }

    function test_RevertWhen_CallbackOutsideOwnMint() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);

        // the pool itself, but no mint or swap of the vault's is running
        vm.startPrank(address(pool));
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3MintCallback(1e6, 1e18, "");
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3SwapCallback(1e6, -1, "");
        vm.stopPrank();

        // the vault's own mint pays exactly what the pool asks
        uint256 pool0 = usdg.balanceOf(address(pool));
        uint256 pool1 = weth.balanceOf(address(pool));
        (uint256 a0, uint256 a1) = vault.harnessMint(LOWER, UPPER, LIQ);
        assertGt(a0, 0);
        assertGt(a1, 0);
        assertEq(usdg.balanceOf(address(pool)) - pool0, a0);
        assertEq(weth.balanceOf(address(pool)) - pool1, a1);

        // and the flag is off again afterwards
        vm.prank(address(pool));
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3MintCallback(1, 1, "");
    }

    function test_OwnSwapPaysExactlyTheInput() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        vault.harnessMint(LOWER, UPPER, LIQ);
        uint256 pool0 = usdg.balanceOf(address(pool));
        uint256 vault1 = weth.balanceOf(address(vault));

        (uint256 spent, uint256 received) = vault.harnessSwap(true, 10e6, TickPrice.sqrtPriceX96AtTick(LOWER));
        assertEq(spent, 10e6);
        assertGt(received, 0);
        assertEq(usdg.balanceOf(address(pool)) - pool0, spent);
        assertEq(weth.balanceOf(address(vault)) - vault1, received);
        assertLt(vault.currentTick(), TICK0);

        vm.prank(address(pool));
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.uniswapV3SwapCallback(1, -1, "");
    }

    // ---------------------------------------------------------------------------------------- one position only

    function test_RevertWhen_MintSecondRange() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        (uint256 start0, uint256 start1) = vault.idle();
        vault.harnessMint(LOWER, UPPER, LIQ);

        vm.expectRevert(VeltraLPVault.PositionOpen.selector);
        vault.harnessMint(LOWER - 1000, UPPER + 1000, LIQ);
        vm.expectRevert(VeltraLPVault.PositionOpen.selector);
        vault.harnessMint(LOWER, UPPER + 50, LIQ);
        vm.expectRevert(VeltraLPVault.PositionOpen.selector);
        vault.harnessMint(LOWER - 50, UPPER, LIQ);
        (int24 l, int24 u, uint128 liq) = vault.position();
        assertEq(l, LOWER);
        assertEq(u, UPPER);
        assertEq(liq, LIQ);

        // exit still returns everything (less the pool's round-up of at most one wei per token)
        vm.prank(owner);
        vault.exit();
        (uint256 end0, uint256 end1) = vault.idle();
        assertLe(start0 - end0, 1);
        assertLe(start1 - end1, 1);
        assertEq(pool.totalLiquidity(), 0);

        // after the exit a new range is fine
        vault.harnessMint(LOWER - 1000, UPPER + 1000, LIQ);
        (l, u,) = vault.position();
        assertEq(l, LOWER - 1000);
        assertEq(u, UPPER + 1000);
    }

    function test_MintSameRangeAddsLiquidity() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        (uint256 start0, uint256 start1) = vault.idle();
        vault.harnessMint(LOWER, UPPER, LIQ);
        vault.harnessMint(LOWER, UPPER, LIQ);
        (,, uint128 liq) = vault.position();
        assertEq(liq, 2 * LIQ);
        vm.prank(owner);
        vault.exit();
        (uint256 end0, uint256 end1) = vault.idle();
        assertLe(start0 - end0, 2);
        assertLe(start1 - end1, 2);
        assertEq(pool.totalLiquidity(), 0);
    }

    function test_RevertWhen_MintBadTicks() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        vm.expectRevert(VeltraLPVault.BadTicks.selector);
        vault.harnessMint(LOWER, LOWER, LIQ); // empty: also the "no position" sentinel
        vm.expectRevert(VeltraLPVault.BadTicks.selector);
        vault.harnessMint(UPPER, LOWER, LIQ);
        vm.expectRevert(VeltraLPVault.BadTicks.selector);
        vault.harnessMint(LOWER + 1, UPPER, LIQ);
        vm.expectRevert(VeltraLPVault.BadTicks.selector);
        vault.harnessMint(LOWER, UPPER - 1, LIQ);
        vm.expectRevert(VeltraLPVault.BadTicks.selector);
        vault.harnessMint(-887_300, UPPER, LIQ); // on the grid, below MIN_TICK
        vm.expectRevert(VeltraLPVault.BadTicks.selector);
        vault.harnessMint(LOWER, 887_300, LIQ); // on the grid, above MAX_TICK
        vm.expectRevert(VeltraLPVault.ZeroAmount.selector);
        vault.harnessMint(LOWER, UPPER, 0);
        (int24 l, int24 u, uint128 liq) = vault.position();
        assertEq(l, 0);
        assertEq(u, 0);
        assertEq(liq, 0);
        // the widest grid range is accepted
        vault.harnessMint(-887_250, 887_250, 1e6);
    }

    function test_RevertWhen_MintAsksAboveCeiling() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        (uint256 e0, uint256 e1) = VeltraClMath.amountsForLiquidity(
            TickPrice.sqrtPriceX96AtTick(TICK0),
            TickPrice.sqrtPriceX96AtTick(LOWER),
            TickPrice.sqrtPriceX96AtTick(UPPER),
            LIQ
        );
        // the mock asks the rounded-down amounts plus one wei per side
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.harnessMintCapped(LOWER, UPPER, LIQ, e0, e1 + 1);
        vm.expectRevert(VeltraLPVault.BadCallback.selector);
        vault.harnessMintCapped(LOWER, UPPER, LIQ, e0 + 1, e1);
        (,, uint128 liq) = vault.position();
        assertEq(liq, 0);

        (uint256 a0, uint256 a1) = vault.harnessMintCapped(LOWER, UPPER, LIQ, e0 + 1, e1 + 1);
        assertEq(a0, e0 + 1);
        assertEq(a1, e1 + 1);
    }

    function test_DepositCapRoundsThePositionUp() public {
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        vault.harnessMint(LOWER, UPPER, LIQ);
        uint256 v = vault.valueInStable(); // rounded down
        _fund(owner, vault, 1, 0);
        // after a 1-unit deposit the floor is v + 1; the bound adds 1 for the position's stable side and 1 for the
        // conversion, so v + 2 is still refused and v + 3 is the first cap that passes
        factory.setBetaCap(v + 2);
        vm.prank(owner);
        vm.expectRevert(VeltraLPVault.AboveBetaCap.selector);
        vault.deposit(1, 0);
        factory.setBetaCap(v + 3);
        vm.prank(owner);
        vault.deposit(1, 0);
    }

    // ------------------------------------------------------------------------------------------- native extras

    function test_WithdrawNativeUsesHeldNativeFirst() public {
        vm.deal(address(vault), 1 ether); // forced in (as by selfdestruct); no wrapped balance at all
        address to = makeAddr("recipient");
        vm.prank(owner);
        vault.withdrawNative(1 ether, to);
        assertEq(to.balance, 1 ether);
        assertEq(address(vault).balance, 0);
    }

    function test_WithdrawNativeWithStipendUnwrap() public {
        StipendWrappedNative wn = new StipendWrappedNative();
        MockClPool p = new MockClPool(address(usdg), address(wn), SPACING, FEE);
        p.setPrice(TICK0);
        VeltraLPVaultHarness v =
            factory.deploy(owner, operator, IClPool(address(p)), address(wn), address(usdg), TWAP_WINDOW, _params());
        vm.deal(owner, 2 ether);
        vm.startPrank(owner);
        v.deposit{value: 2 ether}(0, 0);
        v.withdrawNative(2 ether, owner); // the 2300-gas `transfer` into `receive` must succeed
        vm.stopPrank();
        assertEq(owner.balance, 2 ether);
        assertEq(wn.balanceOf(address(v)), 0);
    }

    // --------------------------------------------------------------------------------------------------- params

    function test_SetParamsBounds() public {
        vm.startPrank(owner);
        // minWidth: two spacings passes, one spacing (and zero) reverts
        _setOk(vault, 100, 20_000, 3600, 150);
        _setBad(vault, 50, 20_000, 3600, 150);
        _setBad(vault, 0, 20_000, 3600, 150);
        // both widths are multiples of the spacing
        _setBad(vault, 101, 20_000, 3600, 150);
        _setBad(vault, 100, 20_001, 3600, 150);
        // maxWidth >= minWidth
        _setOk(vault, 1000, 1000, 3600, 150);
        _setBad(vault, 1000, 950, 3600, 150);
        // maxWidth <= 1,774,544: with spacing 50 the last multiple is 1,774,500
        _setOk(vault, 100, 1_774_500, 3600, 150);
        _setBad(vault, 100, 1_774_550, 3600, 150);
        // minInterval >= 900
        _setOk(vault, 100, 20_000, 900, 150);
        _setBad(vault, 100, 20_000, 899, 150);
        // 1 <= maxDeviationTicks <= 1000
        _setOk(vault, 100, 20_000, 3600, 1);
        _setBad(vault, 100, 20_000, 3600, 0);
        _setOk(vault, 100, 20_000, 3600, 1000);
        _setBad(vault, 100, 20_000, 3600, 1001);
        vm.stopPrank();

        // spacing 1 reaches the absolute width bound and the two-spacing floor exactly
        MockClPool fine = new MockClPool(address(usdg), address(weth), 1, FEE);
        fine.setPrice(TICK0);
        VeltraLPVaultHarness v = factory.deploy(
            owner, operator, IClPool(address(fine)), address(weth), address(usdg), TWAP_WINDOW, _params()
        );
        vm.startPrank(owner);
        _setOk(v, 2, 1_774_544, 3600, 150);
        _setBad(v, 2, 1_774_545, 3600, 150);
        _setBad(v, 1, 1_774_544, 3600, 150);
        vm.stopPrank();
    }

    function test_Constants() public view {
        assertEq(vault.MIN_INTERVAL_FLOOR(), 15 minutes);
        assertEq(vault.MAX_DEVIATION_CAP(), 1000);
        assertEq(vault.MAX_WIDTH(), 1_774_544);
    }

    // ---------------------------------------------------------------------------------------------------- views

    function test_Views() public {
        assertEq(vault.currentTick(), TICK0);
        assertEq(vault.twapTick(), TICK0);
        pool.setTwapTick(TICK0 + 77);
        assertEq(vault.twapTick(), TICK0 + 77);

        (uint256 a0, uint256 a1) = vault.positionAmounts();
        assertEq(a0 + a1, 0);
        usdg.mint(address(vault), 1000e6);
        weth.mint(address(vault), 100e18);
        vault.harnessMint(LOWER, UPPER, LIQ);
        (a0, a1) = vault.positionAmounts();
        (uint256 e0, uint256 e1) = VeltraClMath.amountsForLiquidity(
            TickPrice.sqrtPriceX96AtTick(TICK0),
            TickPrice.sqrtPriceX96AtTick(LOWER),
            TickPrice.sqrtPriceX96AtTick(UPPER),
            LIQ
        );
        assertEq(a0, e0);
        assertEq(a1, e1);
        assertEq(vault.lastRebalanceAt(), 0);
    }

    // ------------------------------------------------------------------------------------------------- helpers

    function _p(uint24 minW, uint24 maxW, uint32 interval, uint24 dev)
        internal
        pure
        returns (VeltraLPVault.Params memory)
    {
        return VeltraLPVault.Params({
            minWidth: minW, maxWidth: maxW, minInterval: interval, maxDeviationTicks: dev, maxDailyLossBps: 200
        });
    }

    function _setOk(VeltraLPVaultHarness v, uint24 minW, uint24 maxW, uint32 interval, uint24 dev) internal {
        vm.expectEmit(address(v));
        emit VeltraLPVault.ParamsChanged(_p(minW, maxW, interval, dev));
        v.setParams(_p(minW, maxW, interval, dev));
        (uint24 a, uint24 b, uint32 c, uint24 d,) = v.params();
        assertEq(a, minW);
        assertEq(b, maxW);
        assertEq(c, interval);
        assertEq(d, dev);
    }

    function _setBad(VeltraLPVaultHarness v, uint24 minW, uint24 maxW, uint32 interval, uint24 dev) internal {
        vm.expectRevert(VeltraLPVault.BadParams.selector);
        v.setParams(_p(minW, maxW, interval, dev));
    }
}
