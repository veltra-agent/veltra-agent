// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title MockUniV3Factory (TEST ONLY)
/// @notice Pool registry keyed by fee tier, like the Uniswap V3 factory. Tests put its code at the official factory
///         address with `vm.etch` and register pools with `setPool`.
contract MockUniV3Factory {
    mapping(address tokenA => mapping(address tokenB => mapping(uint24 fee => address))) public getPool;

    function setPool(address a, address b, uint24 fee, address pool) external {
        getPool[a][b][fee] = pool;
        getPool[b][a][fee] = pool;
    }
}
