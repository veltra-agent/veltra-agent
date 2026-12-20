// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NEVER DEPLOYED. The Veltra API runs this code inside eth_call, with the code and an ETH balance placed at a    #
// #  scratch address by a state override. Nothing is signed or sent, and no state outlives the call.               #
// ###################################################################################################################
//
// A honeypot and tax screen for memecoins: buy with ETH, then sell everything straight back, through the same
// factory-checked swap path a vault would use. Which parts were adapted, and from where, is listed in NOTICE.md.
// Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

import {IERC20Minimal} from "../IERC20Minimal.sol";
import {IV3Pool, IWETH} from "./IUniswapMinimal.sol";
import {PoolRoutes} from "./PoolRoutes.sol";

/// @title VeltraProbe
/// @notice Read-only quotes and a buy-then-sell test for one ETH / token route. Every function is meant to be called
///         with eth_call; the API treats a revert, or anything it cannot decode, as a failed test.
contract VeltraProbe is PoolRoutes {
    /// @notice Outcome of `roundTrip`. ETH amounts are WETH wei; token amounts are raw token units.
    /// @param tokensOut Tokens the buy actually delivered (after any transfer tax).
    /// @param sellOk Whether selling all of them back succeeded.
    /// @param nativeBack ETH the sell returned (0 when `sellOk` is false).
    /// @param sellError The sell's revert data when `sellOk` is false.
    struct Result {
        uint256 tokensOut;
        bool sellOk;
        uint256 nativeBack;
        bytes sellError;
    }

    /// @dev v4 StateLibrary layout: a pool's liquidity is 3 slots after its slot0 (see `_v4StateSlot`).
    uint256 internal constant V4_LIQUIDITY_OFFSET = 3;

    error OnlySelf();

    /// @dev Receives native ETH from WETH.withdraw and from the v4 PoolManager.
    receive() external payable {}

    /// @dev Any hook is allowed: the probe exists to see what a pool, hook included, does to a buy and a sell.
    function _hookAllowed(address) internal pure override returns (bool) {
        return true;
    }

    /// @notice Wraps `nativeIn` of this contract's native ETH, buys the token, then tries to sell everything it got.
    ///         A failing sell does not revert: it is reported in `sellOk` and `sellError`.
    function roundTrip(Route calldata r, uint256 nativeIn) external returns (Result memory res) {
        IWETH(WETH).deposit{value: nativeIn}();
        (, res.tokensOut) = _swap(r, true, nativeIn, 0);
        try this.sellAll(r, res.tokensOut) returns (uint256 back) {
            res.sellOk = true;
            res.nativeBack = back;
        } catch (bytes memory err) {
            res.sellError = err;
        }
    }

    /// @notice Tokens received for `nativeIn` of this contract's native ETH.
    function quoteBuy(Route calldata r, uint256 nativeIn) external returns (uint256 tokensOut) {
        IWETH(WETH).deposit{value: nativeIn}();
        (, tokensOut) = _swap(r, true, nativeIn, 0);
    }

    /// @notice ETH received for selling `amount` tokens from this contract's own balance. The caller puts that
    ///         balance there with a state override. Reverts if the balance is short.
    function quoteSell(Route calldata r, uint256 amount) external returns (uint256 nativeOut) {
        (, nativeOut) = _swap(r, false, amount, 0);
    }

    /// @notice Sells `amount` of the token, or the whole balance if that is smaller. Only `roundTrip` may call it,
    ///         through an external self-call, so that a failing sell can be caught.
    function sellAll(Route calldata r, uint256 amount) external returns (uint256 nativeOut) {
        if (msg.sender != address(this)) revert OnlySelf();
        uint256 held = IERC20Minimal(r.token).balanceOf(address(this));
        (, nativeOut) = _swap(r, false, amount < held ? amount : held, 0);
    }

    /// @notice The pool's current price, tick and in-range liquidity.
    /// @dev Price and tick come from `_slot0`. Liquidity: `liquidity()` on a V3 pool; on v4, the word 3 slots after the
    ///      pool's slot0 in the PoolManager, read with `extsload`.
    function state(Route calldata r) external view returns (uint160 sqrtPriceX96, int24 tick, uint128 liquidity) {
        (sqrtPriceX96, tick) = _slot0(r);
        if (r.venue == Venue.UniV4) {
            bytes32 liquiditySlot = bytes32(uint256(_v4StateSlot(r)) + V4_LIQUIDITY_OFFSET);
            // Truncation is the point: liquidity is the low 128 bits of its word.
            // forge-lint: disable-next-line(unsafe-typecast)
            liquidity = uint128(uint256(POOL_MANAGER.extsload(liquiditySlot)));
        } else {
            liquidity = IV3Pool(_v3Pool(r)).liquidity();
        }
    }
}
