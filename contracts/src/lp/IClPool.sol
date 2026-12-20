// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TickPrice} from "../TickPrice.sol";

// NOT AUDITED. Own declarations, written by hand from Uniswap V3's public function signatures. No Uniswap source was
// copied (see NOTICE.md).

/// @title IClPool
/// @notice The Uniswap V3 pool functions the LP vault uses.
/// @dev `test/fork/ChainProbe.t.sol` finds these selectors in the main pool's bytecode on Robinhood Chain. Call the
///      position and swap functions only through `ClPoolLib`. `slot0()` is not declared here: read it with
///      `ClPoolLib.slot0Tick`, which checks the ranges.
interface IClPool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function tickSpacing() external view returns (int24);

    /// @notice Cumulative values `secondsAgos[i]` seconds ago. Reverts if a point is older than the pool's history.
    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s);

    /// @notice Adds `amount` liquidity to the position (recipient, tickLower, tickUpper). The pool calls
    ///         `uniswapV3MintCallback` on `msg.sender` to collect the tokens.
    function mint(address recipient, int24 tickLower, int24 tickUpper, uint128 amount, bytes calldata data)
        external
        returns (uint256 amount0, uint256 amount1);

    /// @notice Removes `amount` liquidity from the sender's position. The tokens are credited as owed; `collect` pays
    ///         them out. `amount == 0` only refreshes the fees owed.
    function burn(int24 tickLower, int24 tickUpper, uint128 amount) external returns (uint256 amount0, uint256 amount1);

    /// @notice Pays the sender's owed tokens (burned principal and fees) to `recipient`, up to the requested amounts.
    function collect(
        address recipient,
        int24 tickLower,
        int24 tickUpper,
        uint128 amount0Requested,
        uint128 amount1Requested
    ) external returns (uint128 amount0, uint128 amount1);

    /// @notice Swaps. `amountSpecified > 0` is an exact input. Returns the pool's balance changes (positive: the pool
    ///         receives, via `uniswapV3SwapCallback`; negative: the pool pays `recipient`).
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @notice The callback a pool calls on `msg.sender` of `mint`.
interface IClMintCallback {
    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata data) external;
}

/// @notice The callback a pool calls on `msg.sender` of `swap`.
interface IClSwapCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

/// @title ClPoolLib
/// @notice How the LP vault talks to the pool: a range-checked `slot0` read, a TWAP tick, and thin wrappers for the
///         position and swap calls.
library ClPoolLib {
    /// @dev slot0() returns 7 static words; the first two are sqrtPriceX96 and tick.
    uint256 private constant SLOT0_BYTES = 7 * 32;

    error Slot0ReadFailed(address pool);
    error Slot0Invalid(address pool);
    error ZeroWindow();
    error BadObservation();
    error AmountTooLarge();
    error TickOutOfBounds(int256 tick);

    /// @notice The pool's sqrt price and tick, from a raw `slot0()` call.
    /// @dev Only words 0 and 1 are decoded, each range-checked; the words after them are not used.
    function slot0Tick(IClPool pool) internal view returns (uint160 sqrtP, int24 tick) {
        (bool ok, bytes memory ret) = address(pool).staticcall(abi.encodeWithSignature("slot0()"));
        if (!ok || ret.length < SLOT0_BYTES) revert Slot0ReadFailed(address(pool));
        (uint256 p, int256 t) = abi.decode(ret, (uint256, int256));
        if (p == 0 || p > type(uint160).max || t < TickPrice.MIN_TICK || t > TickPrice.MAX_TICK) {
            revert Slot0Invalid(address(pool));
        }
        // Safe: p <= uint160 max and t within [MIN_TICK, MAX_TICK] (int24) by the check above.
        // forge-lint: disable-start(unsafe-typecast)
        return (uint160(p), int24(t));
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @notice The arithmetic-mean tick over the last `window` seconds, rounded toward negative infinity.
    /// @dev Reverts if the pool has no observation old enough (the pool's own revert bubbles up), or `ZeroWindow`.
    function twapTick(IClPool pool, uint32 window) internal view returns (int24) {
        if (window == 0) revert ZeroWindow();
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;
        (int56[] memory cumulatives,) = pool.observe(secondsAgos);
        if (cumulatives.length != 2) revert BadObservation();
        int256 delta = int256(cumulatives[1]) - int256(cumulatives[0]);
        int256 w = int256(uint256(window));
        int256 avg = delta / w;
        if (delta < 0 && delta % w != 0) avg -= 1;
        if (avg < TickPrice.MIN_TICK || avg > TickPrice.MAX_TICK) revert TickOutOfBounds(avg);
        // Safe: range-checked on the line above.
        // forge-lint: disable-next-line(unsafe-typecast)
        return int24(avg);
    }

    /// @notice Adds `liquidity` to the range. The caller must implement `IClMintCallback`.
    function mint(
        IClPool pool,
        address recipient,
        int24 tickLower,
        int24 tickUpper,
        uint128 liquidity,
        bytes memory data
    ) internal returns (uint256 amount0, uint256 amount1) {
        return pool.mint(recipient, tickLower, tickUpper, liquidity, data);
    }

    /// @notice Removes `liquidity` from the caller's range; the tokens become owed until `collect`.
    function burn(IClPool pool, int24 tickLower, int24 tickUpper, uint128 liquidity)
        internal
        returns (uint256 amount0, uint256 amount1)
    {
        return pool.burn(tickLower, tickUpper, liquidity);
    }

    /// @notice Pays the caller's owed tokens to `recipient`, up to the requested amounts.
    function collect(
        IClPool pool,
        address recipient,
        int24 tickLower,
        int24 tickUpper,
        uint128 amount0Requested,
        uint128 amount1Requested
    ) internal returns (uint128 amount0, uint128 amount1) {
        return pool.collect(recipient, tickLower, tickUpper, amount0Requested, amount1Requested);
    }

    /// @notice Exact-input swap of `amountIn`, stopping at `sqrtPriceLimitX96`. The caller must implement
    ///         `IClSwapCallback`. Returns the pool's signed balance changes.
    function swap(
        IClPool pool,
        address recipient,
        bool zeroForOne,
        uint256 amountIn,
        uint160 sqrtPriceLimitX96,
        bytes memory data
    ) internal returns (int256 amount0, int256 amount1) {
        if (amountIn > uint256(type(int256).max)) revert AmountTooLarge();
        // Safe: bounded by int256 max on the line above.
        // forge-lint: disable-next-line(unsafe-typecast)
        return pool.swap(recipient, zeroForOne, int256(amountIn), sqrtPriceLimitX96, data);
    }
}
