// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title IERC20Minimal
/// @notice The ERC-20 functions Veltra calls. Non-standard tokens (no return value, or `false` instead of a revert)
///         are handled by SafeTokenLib, which uses low-level calls rather than this interface's return types.
interface IERC20Minimal {
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function decimals() external view returns (uint8);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function approve(address spender, uint256 amount) external returns (bool);
}
