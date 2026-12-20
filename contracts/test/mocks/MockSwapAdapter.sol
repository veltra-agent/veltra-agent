// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ISwapAdapter} from "../../src/ISwapAdapter.sol";

interface IMockMintable {
    function mint(address to, uint256 amount) external;
}

/// @title MockSwapAdapter (TEST ONLY)
/// @notice Fake DEX adapter. It pulls `tokenIn` and MINTS `tokenOut` (which must be a mock token) at a rate anyone can
///         set. It has switchable misbehaviour for security tests. Never list it on a public network.
contract MockSwapAdapter is ISwapAdapter {
    enum Mode {
        Honest, // pulls amountIn, sends rate output, reverts if below minAmountOut
        Shortchange, // ignores minAmountOut, sends rate output, but returns as if it met the minimum
        SkipPull, // sends output without pulling tokenIn
        PartialPull, // pulls only half of amountIn
        StealOutput, // pulls amountIn, sends output to `thief` instead of the recipient
        RefundInput, // pulls amountIn, then mints more than amountIn of tokenIn back to the caller
        Reenter // calls `reenterTarget` with `reenterData` before doing anything else
    }

    struct Rate {
        uint256 num;
        uint256 den;
    }

    Mode public mode;
    address public thief;
    address public reenterTarget;
    bytes public reenterData;
    mapping(address tokenIn => mapping(address tokenOut => Rate)) public rates;

    /// @notice Output in raw units is `amountIn * num / den`. Include the decimals difference in the rate.
    function setRate(address tokenIn, address tokenOut, uint256 num, uint256 den) external {
        rates[tokenIn][tokenOut] = Rate(num, den);
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function setThief(address thief_) external {
        thief = thief_;
    }

    function setReenter(address target, bytes calldata data) external {
        reenterTarget = target;
        reenterData = data;
    }

    function quote(address tokenIn, address tokenOut, uint256 amountIn) public view returns (uint256) {
        Rate memory r = rates[tokenIn][tokenOut];
        require(r.den != 0, "MockSwapAdapter: no rate");
        return amountIn * r.num / r.den;
    }

    function swapExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut, address recipient)
        external
        returns (uint256 amountOut)
    {
        Mode m = mode;
        if (m == Mode.Reenter) {
            (bool ok, bytes memory ret) = reenterTarget.call(reenterData);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }

        uint256 pull = m == Mode.SkipPull ? 0 : m == Mode.PartialPull ? amountIn / 2 : amountIn;
        if (pull > 0) _pull(tokenIn, msg.sender, pull);

        amountOut = quote(tokenIn, tokenOut, amountIn);
        if (m == Mode.Honest) require(amountOut >= minAmountOut, "MockSwapAdapter: slippage");

        IMockMintable(tokenOut).mint(m == Mode.StealOutput ? thief : recipient, amountOut);
        if (m == Mode.RefundInput) IMockMintable(tokenIn).mint(msg.sender, amountIn + 1);
        if (m == Mode.Shortchange && amountOut < minAmountOut) return minAmountOut; // lies about the output
    }

    /// @dev Works with tokens that return `true`, `false` or nothing.
    function _pull(address token, address from, uint256 amount) internal {
        (bool ok, bytes memory ret) =
            token.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", from, address(this), amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "MockSwapAdapter: pull failed");
    }
}
