// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title ISwapAdapter
/// @notice The only way a VeltraVault trades. An adapter wraps one DEX route. It must be allow-listed in the factory
///         when the factory is deployed, and the vault owner can disable it later (one-way).
/// @dev The vault does not trust the adapter. It approves exactly `amountIn`, resets the approval to 0 after the call,
///      and checks its own balances: `tokenIn` must fall by exactly `amountIn`, and `tokenOut` must rise by at least
///      `minAmountOut`. The return value is informational only.
interface ISwapAdapter {
    /// @notice Pull exactly `amountIn` of `tokenIn` from `msg.sender`, swap it, and send at least `minAmountOut` of
    ///         `tokenOut` to `recipient`. Must revert if it cannot.
    /// @return amountOut The amount of `tokenOut` the adapter says it sent.
    function swapExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut, address recipient)
        external
        returns (uint256 amountOut);
}
