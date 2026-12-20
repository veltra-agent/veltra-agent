// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {VeltraFixture} from "./VeltraFixture.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";
import {UniswapV3Adapter, ISwapRouter02} from "../src/UniswapV3Adapter.sol";
import {SafeTokenLib} from "../src/SafeTokenLib.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {MockNoReturnERC20} from "./mocks/MockNoReturnERC20.sol";
import {MockClPool} from "./mocks/MockClPool.sol";
import {MockSwapRouter02} from "./mocks/MockSwapRouter02.sol";
import {MockUniswapV3Factory} from "./mocks/MockUniswapV3Factory.sol";

/// @notice The pool has the main pool's shape (`chain/robinhood.json`): WETH is token0 and the fee is 100 (0.01%).
contract UniswapV3AdapterTest is VeltraFixture {
    uint24 internal constant FEE = 100;
    int24 internal constant SPACING = 1;

    MockSwapRouter02 internal router;
    MockUniswapV3Factory internal uniFactory;
    MockClPool internal pool;
    UniswapV3Adapter internal uni;
    address internal caller = makeAddr("caller");

    function setUp() public override {
        super.setUp();
        uniFactory = new MockUniswapV3Factory();
        router = new MockSwapRouter02(address(uniFactory));
        // Router rates equal the oracle rates used by the vault fixture.
        router.setRate(address(usdg), address(weth), 1e12, 3000);
        router.setRate(address(weth), address(usdg), 3000, 1e12);
        pool = new MockClPool(address(weth), address(usdg), SPACING, FEE);
        uniFactory.setPool(address(weth), address(usdg), FEE, address(pool));
        uni = new UniswapV3Adapter(address(router), address(uniFactory), address(pool), FEE);

        usdg.mint(caller, 1000e6);
        weth.mint(caller, 1e18);
        vm.startPrank(caller);
        usdg.approve(address(uni), type(uint256).max);
        weth.approve(address(uni), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------------------------------------ constructor

    function test_ConstructorPinsPool() public view {
        assertEq(uni.router(), address(router));
        assertEq(uni.pool(), address(pool));
        assertEq(uni.token0(), address(weth));
        assertEq(uni.token1(), address(usdg));
        assertEq(uni.fee(), FEE);
    }

    /// @dev SwapRouter02's struct has no deadline field; the older SwapRouter's selector is 0x414bf389.
    function test_RouterSelectorIsSwapRouter02s() public pure {
        assertEq(ISwapRouter02.exactInputSingle.selector, bytes4(0x04e45aaf));
        assertEq(
            ISwapRouter02.exactInputSingle.selector,
            bytes4(keccak256("exactInputSingle((address,address,uint24,address,uint256,uint256,uint160))"))
        );
    }

    function test_RevertWhen_FactoryPoolDiffers() public {
        MockUniswapV3Factory f = new MockUniswapV3Factory();
        MockSwapRouter02 r = new MockSwapRouter02(address(f));
        vm.expectRevert(UniswapV3Adapter.PoolMismatch.selector); // factory knows no pool
        new UniswapV3Adapter(address(r), address(f), address(pool), FEE);

        f.setPool(address(weth), address(usdg), FEE, makeAddr("otherPool"));
        vm.expectRevert(UniswapV3Adapter.PoolMismatch.selector); // factory lists a different pool
        new UniswapV3Adapter(address(r), address(f), address(pool), FEE);

        f.setPool(address(weth), address(usdg), FEE, address(pool));
        new UniswapV3Adapter(address(r), address(f), address(pool), FEE);
    }

    function test_RevertWhen_PoolFeeDiffers() public {
        MockClPool p = new MockClPool(address(weth), address(usdg), SPACING, 500);
        uniFactory.setPool(address(weth), address(usdg), FEE, address(p)); // factory agrees, pool says 500
        vm.expectRevert(UniswapV3Adapter.PoolMismatch.selector);
        new UniswapV3Adapter(address(router), address(uniFactory), address(p), FEE);
    }

    /// @dev The router finds its pool through its own factory, so a router of another factory trades another pool.
    function test_RevertWhen_RouterUsesAnotherFactory() public {
        MockSwapRouter02 foreign = new MockSwapRouter02(address(new MockUniswapV3Factory()));
        vm.expectRevert(UniswapV3Adapter.PoolMismatch.selector);
        new UniswapV3Adapter(address(foreign), address(uniFactory), address(pool), FEE);
    }

    function test_RevertWhen_AnAddressHasNoCode() public {
        address empty = makeAddr("empty");
        vm.expectRevert();
        new UniswapV3Adapter(empty, address(uniFactory), address(pool), FEE);
        vm.expectRevert();
        new UniswapV3Adapter(address(router), empty, address(pool), FEE);
        vm.expectRevert();
        new UniswapV3Adapter(address(router), address(uniFactory), empty, FEE);
    }

    // ------------------------------------------------------------------------------------------------------ swaps

    function test_SwapsThroughPinnedPoolBothDirections() public {
        address to = makeAddr("to");
        vm.prank(caller);
        uint256 out = uni.swapExactIn(address(usdg), address(weth), 300e6, 7, to);
        assertEq(out, 300e6 * 1e12 / 3000);
        assertEq(weth.balanceOf(to), out);
        assertEq(usdg.balanceOf(caller), 700e6);
        _assertLastParams(address(usdg), address(weth), to, 300e6, 7);

        vm.prank(caller);
        uint256 back = uni.swapExactIn(address(weth), address(usdg), 0.1e18, 1, to);
        assertEq(back, 300e6);
        assertEq(usdg.balanceOf(to), 300e6);
        assertEq(weth.balanceOf(caller), 0.9e18);
        _assertLastParams(address(weth), address(usdg), to, 0.1e18, 1);
    }

    function _assertLastParams(
        address tokenIn,
        address tokenOut,
        address recipient,
        uint256 amountIn,
        uint256 minAmountOut
    ) internal view {
        (address tIn, address tOut, uint24 fee, address rcpt, uint256 amt, uint256 min, uint160 lim) =
            router.lastParams();
        assertEq(tIn, tokenIn);
        assertEq(tOut, tokenOut);
        assertEq(fee, FEE);
        assertEq(rcpt, recipient);
        assertEq(amt, amountIn);
        assertEq(min, minAmountOut);
        assertEq(lim, 0);
    }

    function test_RevertWhen_PairNotPoolTokens() public {
        address other = address(new MockERC20("Other", "OTH", 18));
        vm.startPrank(caller);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.PairNotAllowed.selector, address(usdg), other));
        uni.swapExactIn(address(usdg), other, 1e6, 0, caller);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.PairNotAllowed.selector, other, address(weth)));
        uni.swapExactIn(other, address(weth), 1e6, 0, caller);
        vm.expectRevert(abi.encodeWithSelector(UniswapV3Adapter.PairNotAllowed.selector, address(usdg), address(usdg)));
        uni.swapExactIn(address(usdg), address(usdg), 1e6, 0, caller);
        vm.stopPrank();
    }

    function test_ApprovalResetToZero() public {
        router.setUsedBps(4000); // the router leaves part of the approval unused
        vm.prank(caller);
        uni.swapExactIn(address(usdg), address(weth), 100e6, 0, caller);
        assertEq(usdg.allowance(address(uni), address(router)), 0);
    }

    function test_LeftoverReturnedToCaller() public {
        router.setUsedBps(4000);
        vm.prank(caller);
        uni.swapExactIn(address(usdg), address(weth), 100e6, 0, caller);
        assertEq(usdg.balanceOf(caller), 1000e6 - 40e6); // 60 USDG came back
        assertEq(usdg.balanceOf(address(uni)), 0);
        assertEq(weth.balanceOf(address(uni)), 0);
    }

    function test_DonatedBalanceIsNotHandedToCaller() public {
        usdg.mint(address(uni), 5e6); // dust sent in beforehand stays out of the caller's accounting
        vm.prank(caller);
        uni.swapExactIn(address(usdg), address(weth), 100e6, 0, caller);
        assertEq(usdg.balanceOf(caller), 900e6);
        assertEq(usdg.balanceOf(address(uni)), 5e6);
    }

    function test_RevertWhen_RouterGivesLessThanMin() public {
        uint256 out = uint256(100e6) * 1e12 / 3000;
        vm.prank(caller);
        vm.expectRevert("Too little received");
        uni.swapExactIn(address(usdg), address(weth), 100e6, out + 1, caller);
        assertEq(usdg.balanceOf(caller), 1000e6);
        vm.prank(caller);
        assertEq(uni.swapExactIn(address(usdg), address(weth), 100e6, out, caller), out); // exactly the minimum is fine
    }

    function test_RevertWhen_CallerHasNotApproved() public {
        vm.prank(stranger);
        vm.expectRevert();
        uni.swapExactIn(address(usdg), address(weth), 1e6, 0, stranger);
    }

    function test_NoReturnValueToken() public {
        MockNoReturnERC20 usdt = new MockNoReturnERC20("Mock USDT", "mUSDT", 6);
        MockClPool p = new MockClPool(address(weth), address(usdt), SPACING, FEE);
        uniFactory.setPool(address(weth), address(usdt), FEE, address(p));
        UniswapV3Adapter a = new UniswapV3Adapter(address(router), address(uniFactory), address(p), FEE);
        router.setRate(address(usdt), address(weth), 1e12, 3000);
        router.setUsedBps(5000);

        usdt.mint(caller, 100e6);
        vm.startPrank(caller);
        usdt.approve(address(a), 100e6);
        a.swapExactIn(address(usdt), address(weth), 100e6, 0, caller);
        vm.stopPrank();
        assertEq(usdt.balanceOf(caller), 50e6); // half used, half returned
        assertEq(usdt.allowance(address(a), address(router)), 0);
    }

    function test_RevertWhen_TokenPullReturnsFalse() public {
        usdg.setReturnFalse(true);
        vm.prank(caller);
        vm.expectRevert(abi.encodeWithSelector(SafeTokenLib.TokenCallFailed.selector, address(usdg)));
        uni.swapExactIn(address(usdg), address(weth), 1e6, 0, caller);
    }

    function test_VaultSwapThroughAdapter() public {
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.adapters[0] = address(uni);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(owner);
        VeltraVault v = VeltraVault(f.createVault());
        usdg.mint(address(v), 5000e6);

        uint256 expected = 600e6 * 1e12 / 3000;
        vm.prank(operator);
        uint256 out = v.swap(address(uni), address(usdg), address(weth), 600e6, expected * 99 / 100, REASON);
        assertEq(out, expected);
        assertEq(weth.balanceOf(address(v)), expected);
        assertEq(usdg.balanceOf(address(v)), 4400e6);
        assertEq(usdg.allowance(address(v), address(uni)), 0);
        assertEq(usdg.allowance(address(uni), address(router)), 0);

        vm.prank(operator);
        v.swap(address(uni), address(weth), address(usdg), expected / 2, 0, REASON);
        assertEq(weth.balanceOf(address(v)), expected - expected / 2);
    }

    /// @dev Anyone can leave ETH in SwapRouter02, which then pays a WETH input from it and does not pull the caller's
    ///      WETH. The vault would see its WETH come back and refuse the swap, so the adapter takes the ETH out first.
    function test_VaultSellsWethWhileTheRouterHoldsEth() public {
        router.setWrappedNative(address(weth));
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.adapters[0] = address(uni);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(owner);
        VeltraVault v = VeltraVault(f.createVault());
        weth.mint(address(v), 0.1e18);

        vm.deal(address(router), 1 ether);
        vm.prank(operator);
        uint256 out = v.swap(address(uni), address(weth), address(usdg), 0.1e18, 0, REASON);
        assertEq(out, 300e6);
        assertEq(weth.balanceOf(address(v)), 0);
        assertEq(weth.balanceOf(address(uni)), 0);
        assertEq(address(router).balance, 0);
    }

    function test_RevertWhen_EthSentByAnyoneButTheRouter() public {
        vm.deal(caller, 1 ether);
        vm.prank(caller);
        (bool ok,) = address(uni).call{value: 1 ether}("");
        assertFalse(ok);
    }
}
