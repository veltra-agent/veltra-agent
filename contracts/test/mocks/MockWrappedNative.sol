// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MockERC20} from "./MockERC20.sol";

/// @title MockWrappedNative (TEST ONLY)
/// @notice A WETH9-style wrapped gas token for local tests: `deposit` wraps `msg.value`, `withdraw` unwraps. It is a
///         MockERC20, so anyone can also `mint` and `burn` it. Never deploy it to a public network.
contract MockWrappedNative is MockERC20 {
    error NativeSendFailed();

    constructor() MockERC20("Wrapped Native", "WNATIVE", 18) {}

    receive() external payable {
        _deposit();
    }

    function deposit() external payable {
        _deposit();
    }

    function withdraw(uint256 amount) external {
        require(balanceOf[msg.sender] >= amount, "MockWrappedNative: balance");
        balanceOf[msg.sender] -= amount;
        totalSupply -= amount;
        emit Transfer(msg.sender, address(0), amount);
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert NativeSendFailed();
    }

    function _deposit() private {
        balanceOf[msg.sender] += msg.value;
        totalSupply += msg.value;
        emit Transfer(address(0), msg.sender, msg.value);
    }
}
