// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20Minimal} from "./IERC20Minimal.sol";

/// @title SafeTokenLib
/// @notice SafeERC20-style helpers written for Veltra. They accept tokens that:
///         - return `true` (standard ERC-20);
///         - return nothing (for example USDT on Ethereum);
///         - return `false` instead of reverting (treated as a failure).
///         `forceApprove` also handles tokens that refuse to change a non-zero allowance to another non-zero value.
library SafeTokenLib {
    /// @notice The token call reverted, returned `false`, or the token has no code.
    error TokenCallFailed(address token);

    function safeTransfer(address token, address to, uint256 amount) internal {
        if (!_tryCall(token, abi.encodeCall(IERC20Minimal.transfer, (to, amount)))) revert TokenCallFailed(token);
    }

    /// @notice Pulls `amount` from `from` to `to`; `msg.sender` must hold the allowance.
    function safeTransferFrom(address token, address from, address to, uint256 amount) internal {
        if (!_tryCall(token, abi.encodeCall(IERC20Minimal.transferFrom, (from, to, amount)))) {
            revert TokenCallFailed(token);
        }
    }

    /// @notice Sets the allowance to `amount`. If the token rejects a direct change, it sets 0 first and retries.
    function forceApprove(address token, address spender, uint256 amount) internal {
        bytes memory approveCall = abi.encodeCall(IERC20Minimal.approve, (spender, amount));
        if (_tryCall(token, approveCall)) return;
        if (!_tryCall(token, abi.encodeCall(IERC20Minimal.approve, (spender, 0)))) revert TokenCallFailed(token);
        if (!_tryCall(token, approveCall)) revert TokenCallFailed(token);
    }

    /// @dev Success means: the call did not revert, and it either returned nothing from a contract with code, or
    ///      returned a word equal to 1 (`true`).
    function _tryCall(address token, bytes memory data) private returns (bool) {
        (bool ok, bytes memory ret) = token.call(data);
        if (!ok) return false;
        if (ret.length == 0) return token.code.length > 0;
        return ret.length >= 32 && abi.decode(ret, (uint256)) == 1;
    }
}
