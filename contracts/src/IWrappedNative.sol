// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// NOT AUDITED. Written for Veltra from the public WETH9-style interface; no GPL code (see NOTICE.md).

/// @title IWrappedNative
/// @notice The wrapped gas token (WETH on Robinhood Chain) as the LP vault uses it: wrap with `deposit`, unwrap with
///         `withdraw`. The token's ERC-20 side is `IERC20Minimal`.
interface IWrappedNative {
    /// @notice Mints `msg.value` wrapped tokens to the sender.
    function deposit() external payable;

    /// @notice Burns `amount` of the sender's wrapped tokens and sends the same amount of native token to the sender.
    function withdraw(uint256 amount) external;
}
