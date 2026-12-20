// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title IPriceFeed
/// @notice USD price feed read by VeltraVault. It is the read-only subset of Chainlink's AggregatorV3Interface, so a
///         real Chainlink feed on a testnet can be listed as is.
/// @dev Rules for anything listed as a feed (see README.md, "Fix (b)"):
///      - `answer` is the USD price of one whole token, scaled by `decimals()`.
///      - `updatedAt` must be the real time of the last price observation. A synthetic feed (TWAP, fixed price) must
///        NOT stamp `block.timestamp`: the vault rejects `updatedAt >= block.timestamp`.
///      - Fixed-price tokens (for example a test stablecoin at $1) are not listed with a feed at all. They carry a
///        constant `fixedPriceUsd` in their token config instead.
interface IPriceFeed {
    /// @return Number of decimals in `answer`.
    function decimals() external view returns (uint8);

    /// @return roundId Feed round id (not used by the vault).
    /// @return answer USD price with `decimals()` decimals. Must be > 0.
    /// @return startedAt Round start time (not used by the vault).
    /// @return updatedAt Time of the observation that produced `answer`.
    /// @return answeredInRound Deprecated by Chainlink (not used by the vault).
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}
