// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IPriceFeed} from "../../src/IPriceFeed.sol";

/// @title MockPriceFeed (TEST ONLY)
/// @notice Chainlink-shaped feed whose price and timestamp ANYONE CAN SET. Never list it on a public network.
/// @dev Switches for failure tests:
///      - `setReverts(true)`: latestRoundData reverts;
///      - `setSyntheticNow(true)`: reports `updatedAt = block.timestamp`, like NorceVault's PoolTwapFeed and
///        FixedUsdFeed. VeltraVault must reject this.
contract MockPriceFeed is IPriceFeed {
    uint8 public immutable decimals;
    int256 public answer;
    uint256 public updatedAt;
    uint80 public roundId;
    bool public reverts;
    bool public syntheticNow;

    constructor(uint8 decimals_, int256 answer_) {
        decimals = decimals_;
        _set(answer_, block.timestamp);
    }

    /// @notice Push a new price observed now, like a real push oracle.
    function setPrice(int256 answer_) external {
        _set(answer_, block.timestamp);
    }

    function setRoundData(int256 answer_, uint256 updatedAt_) external {
        _set(answer_, updatedAt_);
    }

    function setUpdatedAt(uint256 updatedAt_) external {
        _set(answer, updatedAt_);
    }

    function setReverts(bool value) external {
        reverts = value;
    }

    function setSyntheticNow(bool value) external {
        syntheticNow = value;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        require(!reverts, "MockPriceFeed: reverts");
        uint256 t = syntheticNow ? block.timestamp : updatedAt;
        return (roundId, answer, t, t, roundId);
    }

    function _set(int256 answer_, uint256 updatedAt_) internal {
        answer = answer_;
        updatedAt = updatedAt_;
        roundId += 1;
    }
}
