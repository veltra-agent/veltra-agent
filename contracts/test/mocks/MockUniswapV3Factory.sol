// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title MockUniswapV3Factory (TEST ONLY)
/// @notice `getPool(tokenA, tokenB, fee)` with the Uniswap V3 shape (uint24 fee). ANYONE CAN SET POOLS.
contract MockUniswapV3Factory {
    mapping(address tokenA => mapping(address tokenB => mapping(uint24 fee => address))) private _pools;

    function setPool(address tokenA, address tokenB, uint24 fee, address pool) external {
        _pools[tokenA][tokenB][fee] = pool;
        _pools[tokenB][tokenA][fee] = pool;
    }

    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address) {
        return _pools[tokenA][tokenB][fee];
    }
}
