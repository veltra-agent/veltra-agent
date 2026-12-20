// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// NOT AUDITED. Written for Veltra from scratch; no GPL code (see NOTICE.md).

import {ISwapAdapter} from "./ISwapAdapter.sol";
import {IERC20Minimal} from "./IERC20Minimal.sol";
import {SafeTokenLib} from "./SafeTokenLib.sol";

/// @dev The parts of Uniswap's SwapRouter02 the adapter uses. Its params struct has no `deadline` field, unlike the
///      older SwapRouter's, so the selector is 0x04e45aaf.
interface ISwapRouter02 {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);

    /// @notice Sends all the ETH the router holds to the caller.
    function refundETH() external payable;

    /// @notice The V3 factory whose pools the router trades in.
    function factory() external view returns (address);
}

interface IUniswapV3Factory {
    function getPool(address tokenA, address tokenB, uint24 fee) external view returns (address);
}

/// @dev What identifies a Uniswap V3 pool.
interface IUniswapV3PoolKey {
    function token0() external view returns (address);
    function token1() external view returns (address);
    function fee() external view returns (uint24);
}

/// @title UniswapV3Adapter
/// @notice A VeltraVault swap adapter for exactly one Uniswap V3 pool, through SwapRouter02. The pool and the router are
///         checked against the factory once, in the constructor; afterwards only the pool's two tokens can be swapped,
///         at its one fee.
/// @dev Holds none of the vault's funds between calls, has no owner, no storage writes and no events. The vault approves
///      exactly `amountIn`; this adapter pulls it, approves the router for it, and resets that approval to 0 afterwards.
///      There is no deadline: the vault's operator signs for one transaction, and the vault's price floor is computed
///      in that same transaction. The router reads `amountIn` 0 as "my whole balance"; VeltraVault never sends 0.
contract UniswapV3Adapter is ISwapAdapter {
    using SafeTokenLib for address;

    error PoolMismatch();
    error PairNotAllowed(address tokenIn, address tokenOut);

    address public immutable router;
    address public immutable pool;
    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;

    /// @dev Every address is called here, so one without code reverts.
    constructor(address router_, address factory_, address pool_, uint24 fee_) {
        IUniswapV3PoolKey p = IUniswapV3PoolKey(pool_);
        address t0 = p.token0();
        address t1 = p.token1();
        if (
            p.fee() != fee_ || IUniswapV3Factory(factory_).getPool(t0, t1, fee_) != pool_
                || ISwapRouter02(router_).factory() != factory_
        ) revert PoolMismatch();
        router = router_;
        pool = pool_;
        token0 = t0;
        token1 = t1;
        fee = fee_;
    }

    /// @dev Only for `refundETH` in `swapExactIn`.
    receive() external payable {
        if (msg.sender != router) revert();
    }

    /// @inheritdoc ISwapAdapter
    function swapExactIn(address tokenIn, address tokenOut, uint256 amountIn, uint256 minAmountOut, address recipient)
        external
        returns (uint256 amountOut)
    {
        bool forward = tokenIn == token0 && tokenOut == token1;
        if (!forward && !(tokenIn == token1 && tokenOut == token0)) revert PairNotAllowed(tokenIn, tokenOut);

        // Measured before the pull, so tokens someone sent here beforehand are never handed to the caller.
        uint256 balanceBefore = IERC20Minimal(tokenIn).balanceOf(address(this));
        tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);

        // SwapRouter02 pays a WETH input from its own ETH when it holds enough, and anyone can leave ETH there. The vault's
        // WETH would then come back unspent and the vault would refuse the swap (`BadBalanceChange`), so anyone could
        // block its sales. Taking that ETH out first prevents it. It stays in this contract: it is not the vault's, and
        // nobody can withdraw it.
        if (router.balance > 0) ISwapRouter02(router).refundETH();

        tokenIn.forceApprove(router, amountIn);
        amountOut = ISwapRouter02(router)
            .exactInputSingle(
                ISwapRouter02.ExactInputSingleParams({
                    tokenIn: tokenIn,
                    tokenOut: tokenOut,
                    fee: fee,
                    recipient: recipient,
                    amountIn: amountIn,
                    amountOutMinimum: minAmountOut,
                    sqrtPriceLimitX96: 0
                })
            );
        tokenIn.forceApprove(router, 0);

        uint256 balanceAfter = IERC20Minimal(tokenIn).balanceOf(address(this));
        if (balanceAfter > balanceBefore) tokenIn.safeTransfer(msg.sender, balanceAfter - balanceBefore);
    }
}
