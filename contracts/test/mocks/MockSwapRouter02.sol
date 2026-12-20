// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ISwapRouter02} from "../../src/UniswapV3Adapter.sol";

interface IRouterMockMintable {
    function mint(address to, uint256 amount) external;
}

/// @title MockSwapRouter02 (TEST ONLY)
/// @notice Fake Uniswap SwapRouter02. It pulls `tokenIn` with the allowance it was given and MINTS `tokenOut` (a mock
///         token) at a rate anyone can set. It records the last params, so tests can check what the adapter sent.
///         Like the real router, it pays a wrapped native input from its own ETH when it holds enough (and then does
///         not pull the caller's tokens), and `refundETH` sends all its ETH to whoever calls.
contract MockSwapRouter02 {
    struct Rate {
        uint256 num;
        uint256 den;
    }

    address public immutable factory;
    mapping(address tokenIn => mapping(address tokenOut => Rate)) public rates;
    /// @notice Share of `amountIn` actually used, in bps. 10_000 = all; less leaves the rest with the caller.
    uint256 public usedBps = 10_000;
    ISwapRouter02.ExactInputSingleParams public lastParams;
    address public wrappedNative;

    constructor(address factory_) {
        factory = factory_;
    }

    function setRate(address tokenIn, address tokenOut, uint256 num, uint256 den) external {
        rates[tokenIn][tokenOut] = Rate(num, den);
    }

    function setWrappedNative(address token) external {
        wrappedNative = token;
    }

    function refundETH() external payable {
        if (address(this).balance == 0) return;
        (bool ok,) = msg.sender.call{value: address(this).balance}("");
        require(ok, "STE");
    }

    function setUsedBps(uint256 bps) external {
        usedBps = bps;
    }

    function exactInputSingle(ISwapRouter02.ExactInputSingleParams calldata p)
        external
        payable
        returns (uint256 amountOut)
    {
        lastParams = p;
        uint256 used = p.amountIn * usedBps / 10_000;
        if (p.tokenIn == wrappedNative && address(this).balance >= used) {
            (bool paid,) = address(0xdEaD).call{value: used}("");
            require(paid, "MockSwapRouter02: pay failed");
        } else {
            (bool ok, bytes memory ret) = p.tokenIn
                .call(abi.encodeWithSignature("transferFrom(address,address,uint256)", msg.sender, address(this), used));
            require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "MockSwapRouter02: pull failed");
        }

        Rate memory r = rates[p.tokenIn][p.tokenOut];
        require(r.den != 0, "MockSwapRouter02: no rate");
        amountOut = used * r.num / r.den;
        require(amountOut >= p.amountOutMinimum, "Too little received");
        IRouterMockMintable(p.tokenOut).mint(p.recipient, amountOut);
    }
}
