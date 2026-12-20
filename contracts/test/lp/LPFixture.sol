// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {IClPool, ClPoolLib, IClMintCallback, IClSwapCallback} from "../../src/lp/IClPool.sol";
import {VeltraLPVault} from "../../src/lp/VeltraLPVault.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {MockERC20} from "../mocks/MockERC20.sol";
import {MockClPool} from "../mocks/MockClPool.sol";
import {MockWrappedNative} from "../mocks/MockWrappedNative.sol";

/// @title VeltraLPVaultHarness (TEST ONLY)
/// @notice The real vault plus open doors to its internal pool helpers, so tests can open a position and swap
///         before `rebalance` exists. ANYONE CAN CALL THE HARNESS FUNCTIONS. Never deploy it to a public network.
contract VeltraLPVaultHarness is VeltraLPVault {
    constructor(
        address owner_,
        address operator_,
        IClPool pool_,
        address wrappedNative_,
        address stable_,
        uint32 twapWindow_,
        Params memory p
    ) VeltraLPVault(owner_, operator_, pool_, wrappedNative_, stable_, twapWindow_, p) {}

    /// @dev Ceilings = the vault's idle balances (all it could pay anyway).
    function harnessMint(int24 lower, int24 upper, uint128 liquidity_)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        (uint256 max0, uint256 max1) = idle();
        return _mintPosition(lower, upper, liquidity_, max0, max1);
    }

    function harnessMintCapped(int24 lower, int24 upper, uint128 liquidity_, uint256 max0, uint256 max1)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        return _mintPosition(lower, upper, liquidity_, max0, max1);
    }

    function harnessSwap(bool zeroForOne, uint256 amountIn, uint160 sqrtPriceLimitX96)
        external
        nonReentrant
        returns (uint256 spent, uint256 received)
    {
        return _swapExactIn(zeroForOne, amountIn, sqrtPriceLimitX96);
    }
}

/// @notice A token the tests can mint (MockERC20, MockWrappedNative and MockERC20Tracked all have this).
interface ILPTestToken {
    function mint(address to, uint256 amount) external;
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @title LPMaker (TEST ONLY)
/// @notice Another liquidity provider and trader on the mock pool: it gives the pool depth that is not the vault's, and
///         moves the price by trading through it. It pays the pool's callbacks from its own (minted) balance.
contract LPMaker is IClMintCallback, IClSwapCallback {
    IClPool public immutable pool;
    address internal immutable _token0;
    address internal immutable _token1;

    constructor(IClPool pool_) {
        pool = pool_;
        _token0 = pool_.token0();
        _token1 = pool_.token1();
        ILPTestToken(_token0).mint(address(this), 1e40);
        ILPTestToken(_token1).mint(address(this), 1e40);
    }

    function provide(int24 lower, int24 upper, uint128 liquidity) external {
        ClPoolLib.mint(pool, address(this), lower, upper, liquidity, "");
    }

    /// @notice Exact-input swap toward `limitTick`, as far as `amountIn` or the limit allows.
    function swapToTick(bool zeroForOne, uint256 amountIn, int24 limitTick) external returns (int256, int256) {
        return ClPoolLib.swap(pool, address(this), zeroForOne, amountIn, TickPrice.sqrtPriceX96AtTick(limitTick), "");
    }

    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata) external override {
        require(msg.sender == address(pool), "LPMaker: pool only");
        if (amount0Owed > 0) require(ILPTestToken(_token0).transfer(msg.sender, amount0Owed), "LPMaker: transfer");
        if (amount1Owed > 0) require(ILPTestToken(_token1).transfer(msg.sender, amount1Owed), "LPMaker: transfer");
    }

    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        require(msg.sender == address(pool), "LPMaker: pool only");
        // Safe: guarded by the sign checks.
        // forge-lint: disable-start(unsafe-typecast)
        if (amount0Delta > 0) {
            require(ILPTestToken(_token0).transfer(msg.sender, uint256(amount0Delta)), "LPMaker: transfer");
        }
        if (amount1Delta > 0) {
            require(ILPTestToken(_token1).transfer(msg.sender, uint256(amount1Delta)), "LPMaker: transfer");
        }
        // forge-lint: disable-end(unsafe-typecast)
    }
}

/// @title LPFactoryStub (TEST ONLY)
/// @notice The two things a vault needs from its factory: to be deployed by it (`factory = msg.sender`) and to read
///         `betaCapStable` from it. Anyone can change the cap.
contract LPFactoryStub {
    uint256 public betaCapStable;

    constructor(uint256 cap) {
        betaCapStable = cap;
    }

    function setBetaCap(uint256 cap) external {
        betaCapStable = cap;
    }

    function deploy(
        address owner,
        address operator,
        IClPool pool,
        address wrappedNative,
        address stable,
        uint32 twapWindow,
        VeltraLPVault.Params memory p
    ) external returns (VeltraLPVaultHarness) {
        return new VeltraLPVaultHarness(owner, operator, pool, wrappedNative, stable, twapWindow, p);
    }

    /// @dev The real vault, without the harness doors (for the invariant run).
    function deployVault(
        address owner,
        address operator,
        IClPool pool,
        address wrappedNative,
        address stable,
        uint32 twapWindow,
        VeltraLPVault.Params memory p
    ) external returns (VeltraLPVault) {
        return new VeltraLPVault(owner, operator, pool, wrappedNative, stable, twapWindow, p);
    }
}

/// @notice Shared LP vault setup. The pool has USDG (6 decimals) as token0 and the wrapped native token (18 decimals) as
///         token1, tick spacing 50, fee 400, so it checks the other token order and a wider grid than the main
///         ETH/USDG pool's (that shape is in `VeltraLPVaultMainPool.t.sol`). The price is tick 239,400 (about 40 USDG
///         per ETH; a higher ETH price is a lower tick). The prices are test inputs, not market data.
abstract contract LPFixture is Test {
    uint256 internal constant T0 = 1_750_000_000;
    uint32 internal constant TWAP_WINDOW = 1800;
    int24 internal constant SPACING = 50;
    uint24 internal constant FEE = 400;
    /// @dev Test price with USDG as token0. With the order swapped the same price is the negated tick.
    int24 internal constant TICK0 = 239_400;
    uint256 internal constant BETA_CAP = 1000e6;

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");
    address internal stranger = makeAddr("stranger");

    MockERC20 internal usdg;
    MockWrappedNative internal weth;
    MockClPool internal pool;
    LPFactoryStub internal factory;
    VeltraLPVaultHarness internal vault;

    function setUp() public virtual {
        vm.warp(T0);
        usdg = new MockERC20("Mock USDG", "mUSDG", 6);
        weth = new MockWrappedNative();
        factory = new LPFactoryStub(BETA_CAP);
        (pool, vault) = _deploy(true);
    }

    /// @dev Default params: the narrowest width (two spacings), bands up to 20,000 ticks, one hour, 150 ticks.
    function _params() internal pure returns (VeltraLPVault.Params memory p) {
        p = VeltraLPVault.Params({
            minWidth: 100, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: 150, maxDailyLossBps: 200
        });
    }

    /// @dev A fresh pool (priced before any mint, as the mock requires) and a vault on it, in either token order.
    function _deploy(bool stableIsToken0) internal returns (MockClPool p, VeltraLPVaultHarness v) {
        if (stableIsToken0) {
            p = new MockClPool(address(usdg), address(weth), SPACING, FEE);
            p.setPrice(TICK0);
        } else {
            p = new MockClPool(address(weth), address(usdg), SPACING, FEE);
            p.setPrice(-TICK0);
        }
        v = factory.deploy(owner, operator, IClPool(address(p)), address(weth), address(usdg), TWAP_WINDOW, _params());
    }

    /// @dev Gives `who` the tokens and approves the vault for them.
    function _fund(address who, VeltraLPVaultHarness v, uint256 usdgAmount, uint256 wethAmount) internal {
        usdg.mint(who, usdgAmount);
        weth.mint(who, wethAmount);
        vm.startPrank(who);
        usdg.approve(address(v), type(uint256).max);
        weth.approve(address(v), type(uint256).max);
        vm.stopPrank();
    }
}
