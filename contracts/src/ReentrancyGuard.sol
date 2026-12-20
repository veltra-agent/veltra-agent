// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title ReentrancyGuard
/// @notice Minimal reentrancy lock written for Veltra. A function marked `nonReentrant` cannot be entered again,
///         directly or through another `nonReentrant` function, until the first call returns.
/// @dev Uses a plain storage slot (1 = free, 2 = entered) so it works the same on every EVM version. Put
///      `nonReentrant` before any other modifier so a re-entry always fails with `Reentrancy()`, whoever the caller is.
abstract contract ReentrancyGuard {
    uint256 private constant _FREE = 1;
    uint256 private constant _ENTERED = 2;

    uint256 private _lock = _FREE;

    /// @notice A guarded function was called while another guarded call was still running.
    error Reentrancy();

    modifier nonReentrant() {
        if (_lock == _ENTERED) revert Reentrancy();
        _lock = _ENTERED;
        _;
        _lock = _FREE;
    }
}
