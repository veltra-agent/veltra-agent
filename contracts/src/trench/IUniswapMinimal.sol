// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// Minimal interfaces to the Uniswap pools on Robinhood Chain, written for Veltra from the public ABIs (function
// signatures only). No code from Uniswap v4-core or any GPL source is included or imported. Uniswap v4's `Currency`,
// `IHooks`, `PoolId` and `BalanceDelta` types are plain `address`, `bytes32` and `int256` here; the ABI is the same.

/// @notice A Uniswap V3 pool, without its position functions (see IUniV3PoolLiquidity).
interface IV3Pool {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
    function tickSpacing() external view returns (int24);
    function factory() external view returns (address);
    function liquidity() external view returns (uint128);
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external returns (int256 amount0, int256 amount1);
}

/// @notice The position functions of a Uniswap V3 pool.
interface IUniV3PoolLiquidity {
    function mint(address recipient, int24 tickLower, int24 tickUpper, uint128 amount, bytes calldata data)
        external
        returns (uint256 amount0, uint256 amount1);
    function burn(int24 tickLower, int24 tickUpper, uint128 amount) external returns (uint256 amount0, uint256 amount1);
    function collect(
        address recipient,
        int24 tickLower,
        int24 tickUpper,
        uint128 amount0Requested,
        uint128 amount1Requested
    ) external returns (uint128 amount0, uint128 amount1);
}

/// @notice Uniswap V3 factory: pools are keyed by fee tier.
interface IUniV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address pool);
}

/// @notice A Uniswap v4 pool key. `currency0 < currency1`; `address(0)` is the native coin (ETH).
struct PoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

/// @notice Uniswap v4 swap parameters. A negative `amountSpecified` is an exact input.
struct SwapParams {
    bool zeroForOne;
    int256 amountSpecified;
    uint160 sqrtPriceLimitX96;
}

/// @notice The Uniswap v4 PoolManager functions Veltra calls: what a swap needs, and nothing for liquidity. `swap`
///         returns a packed BalanceDelta (see BalanceDeltaLib) from the caller's side: negative = the caller owes the
///         PoolManager.
interface IPoolManager {
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(PoolKey memory key, SwapParams memory params, bytes calldata hookData) external returns (int256);
    function settle() external payable returns (uint256 paid);
    function sync(address currency) external;
    function take(address currency, address to, uint256 amount) external;
    function extsload(bytes32 slot) external view returns (bytes32 value);
}

/// @notice What the PoolManager calls back inside `unlock`.
interface IUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

/// @notice Wrapped ETH.
interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @notice Splits a packed v4 BalanceDelta: amount0 is the upper 128 bits, amount1 the lower 128, both signed.
library BalanceDeltaLib {
    function unpack(int256 delta) internal pure returns (int128 amount0, int128 amount1) {
        // Truncation is the point: each half is one signed 128-bit amount (`>>` on int256 keeps the sign).
        // forge-lint: disable-next-line(unsafe-typecast)
        amount0 = int128(delta >> 128);
        // forge-lint: disable-next-line(unsafe-typecast)
        amount1 = int128(delta);
    }
}

/// @notice A v4 pool id: keccak256 of the ABI-encoded pool key (five static words).
library PoolIdLib {
    function toId(PoolKey memory key) internal pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }
}
