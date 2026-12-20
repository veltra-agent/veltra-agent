// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ForkBase} from "./ForkBase.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {IClPool, ClPoolLib} from "../../src/lp/IClPool.sol";
import {ISwapRouter02, IUniswapV3Factory, IUniswapV3PoolKey} from "../../src/UniswapV3Adapter.sol";

interface IProbeFeed {
    function decimals() external view returns (uint8);
    function description() external view returns (string memory);
    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80);
}

/// @notice What the contracts rely on, read from the real chain: the pool, its factory, the router, the tokens and the
///         two Chainlink feeds.
contract ChainProbeForkTest is ForkBase {
    uint32 internal constant TWAP_WINDOW = 1800;

    function testFork_PoolTokensFeeAndSpacing() public view {
        assertEq(IClPool(POOL).token0(), WETH, "token0");
        assertEq(IClPool(POOL).token1(), USDG, "token1");
        assertEq(IUniswapV3PoolKey(POOL).fee(), RobinhoodChain.MAIN_POOL_FEE, "fee");
        assertEq(IClPool(POOL).tickSpacing(), RobinhoodChain.MAIN_POOL_TICK_SPACING, "tick spacing");
        assertEq(_decimals(WETH), 18, "WETH decimals");
        assertEq(_decimals(USDG), 6, "USDG decimals");
    }

    function testFork_FactoryAndRouterPinThePool() public view {
        IUniswapV3Factory factory = IUniswapV3Factory(RobinhoodChain.V3_FACTORY);
        assertEq(factory.getPool(WETH, USDG, RobinhoodChain.MAIN_POOL_FEE), POOL, "getPool(WETH, USDG, 100)");
        assertEq(factory.getPool(USDG, WETH, RobinhoodChain.MAIN_POOL_FEE), POOL, "getPool(USDG, WETH, 100)");
        assertEq(ISwapRouter02(ROUTER).factory(), RobinhoodChain.V3_FACTORY, "router.factory");
    }

    function testFork_BytecodeHasTheSelectorsWeCall() public view {
        bytes memory pool = POOL.code;
        assertTrue(_has(pool, IClPool.mint.selector), "mint");
        assertTrue(_has(pool, IClPool.burn.selector), "burn");
        assertTrue(_has(pool, IClPool.collect.selector), "collect");
        assertTrue(_has(pool, IClPool.swap.selector), "swap");
        assertTrue(_has(pool, IClPool.observe.selector), "observe");
        assertTrue(_has(pool, bytes4(0xd3487997)), "uniswapV3MintCallback");
        assertTrue(_has(pool, bytes4(0xfa461e33)), "uniswapV3SwapCallback");
        bytes memory router = ROUTER.code;
        assertTrue(_has(router, ISwapRouter02.exactInputSingle.selector), "exactInputSingle without a deadline");
        assertFalse(_has(router, bytes4(0x414bf389)), "the older router's exactInputSingle with a deadline");
    }

    function testFork_ThirtyMinuteAverage() public {
        (uint160 sqrtP, int24 spot) = ClPoolLib.slot0Tick(IClPool(POOL));
        assertGt(sqrtP, 0);
        int24 average = ClPoolLib.twapTick(IClPool(POOL), TWAP_WINDOW);
        emit log_named_int("spot tick", spot);
        emit log_named_int("30-minute average tick", average);
        // sanity only: the average is within about 22% of spot (2000 ticks)
        assertApproxEqAbs(int256(average), int256(spot), 2000, "average far from spot");
    }

    function testFork_ChainlinkFeedsAnswer() public {
        _checkFeed(RobinhoodChain.CHAINLINK_ETH_USD, "ETH / USD");
        _checkFeed(RobinhoodChain.CHAINLINK_USDG_USD, "USDG / USD");
        (, int256 usdg,,,) = IProbeFeed(RobinhoodChain.CHAINLINK_USDG_USD).latestRoundData();
        assertApproxEqRel(usdg, 1e8, 0.05e18, "USDG is not near $1"); // sanity only
    }

    function _checkFeed(address feed, string memory description) private {
        assertEq(IProbeFeed(feed).decimals(), 8, "feed decimals");
        assertEq(IProbeFeed(feed).description(), description, "feed description");
        (, int256 answer,, uint256 updatedAt,) = IProbeFeed(feed).latestRoundData();
        emit log_named_int(string.concat(description, " (8 decimals)"), answer);
        emit log_named_uint("  age in seconds", block.timestamp - updatedAt);
        assertGt(answer, 0, "feed answer");
        assertLe(block.timestamp - updatedAt, RobinhoodChain.CHAINLINK_MAX_AGE, "feed older than the maximum age");
    }

    function _decimals(address token) private view returns (uint8) {
        return IProbeFeed(token).decimals();
    }

    function _has(bytes memory code, bytes4 sel) private pure returns (bool) {
        for (uint256 i; i + 4 <= code.length; ++i) {
            if (code[i] == sel[0] && code[i + 1] == sel[1] && code[i + 2] == sel[2] && code[i + 3] == sel[3]) {
                return true;
            }
        }
        return false;
    }
}
