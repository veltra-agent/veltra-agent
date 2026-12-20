// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title RobinhoodChain
/// @notice Compile-time facts about Robinhood Chain: the chain id, and every address the contracts, deploy scripts and
///         fork tests use.
/// @dev A copy of `chain/robinhood.json`, which is the source. `test/ChainFacts.t.sol` compares the two, so change the
///      JSON file first. Never type an address anywhere else in `contracts/`.
library RobinhoodChain {
    uint256 internal constant ID = 4663;

    // Tokens. Look-alike tokens exist on this chain: match by address, never by symbol.
    address internal constant WETH = 0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73; // 18 decimals
    address internal constant USDG = 0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168; // 6 decimals

    // Uniswap
    address internal constant V3_FACTORY = 0x1f7d7550B1b028f7571E69A784071F0205FD2EfA;
    address internal constant V3_SWAP_ROUTER_02 = 0xCaf681a66D020601342297493863E78C959E5cb2;
    address internal constant V3_POSITION_MANAGER = 0x73991a25C818Bf1f1128dEAaB1492D45638DE0D3;
    address internal constant V4_POOL_MANAGER = 0x8366a39CC670B4001A1121B8F6A443A643e40951;
    address internal constant V4_POSITION_MANAGER = 0x58daec3116aae6D93017bAAea7749052E8a04fA7;

    // Main pool: Uniswap V3 WETH/USDG. WETH is token0.
    address internal constant MAIN_POOL = 0x52e65B17fB6E5BA00Ed806f37Afcd2DaA50271Ca;
    uint24 internal constant MAIN_POOL_FEE = 100; // 0.01%
    int24 internal constant MAIN_POOL_TICK_SPACING = 1;

    // Chainlink feeds. Both update at a 0.5% move or every 24 hours, hence the 25 hour limit.
    address internal constant CHAINLINK_ETH_USD = 0x78F3556b67E17Df817D51Ef5a990cDaF09E8d3A9;
    address internal constant CHAINLINK_USDG_USD = 0x61B7e5650328764B076A108EFF5fa7282a1B9aD2;
    uint32 internal constant CHAINLINK_MAX_AGE = 90_000;

    // Relay
    address internal constant RELAY_DEPOSITORY = 0x4cD00E387622C35bDDB9b4c962C136462338BC31;

    // Known liquidity lockers
    address internal constant PONS_V3_LOCKER = 0xa147624fD91Da5586ED01506ddF598888e7a4631;
    address internal constant PONS_V3_HOOK = 0xB496109611aAFb4F4B3792fff19F7bc80e5D65Cc;
}
