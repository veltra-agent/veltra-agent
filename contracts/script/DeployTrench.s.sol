// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Deploys Veltra's unaudited memecoin vault factory on Robinhood Chain. The factory itself refuses  #
// #  a cap worth more than $1,000 of ETH at the Chainlink price. Do not use more than you can lose.                 #
// ###################################################################################################################
//
// ROBINHOOD CHAIN (chain id 4663) ONLY. run() reverts on any other chain. This file contains no private key.
//
// The OWNER deploys, from their own wallet (from contracts/). Export the URL and the cap on their own lines first:
//   export CHAIN_RPC_URL=<your Robinhood Chain RPC URL>
//   export TRENCH_BETA_CAP_NATIVE=0.5ether
//   forge script script/DeployTrench.s.sol --rpc-url "$CHAIN_RPC_URL" --broadcast --ledger
// or with --browser in place of --ledger, which signs in a wallet app in the browser. Never type or paste a key, and
// never write one into a file. Save the printed address and check it on the explorer; it becomes
// TRENCH_FACTORY_ADDRESS and NEXT_PUBLIC_TRENCH_FACTORY_ADDRESS.
//
// TRENCH_BETA_CAP_NATIVE is the most ETH one vault may take in: an amount with its unit ("0.5ether"), or a plain number
// of wei. It must be worth at most $1,000 at the Chainlink price in the block of the deploy, so leave some room: if ETH
// rises before the transaction lands, the deploy reverts with CapAboveBeta. After the deploy the cap stays the same
// amount of ETH: lower it with setBetaCap if ETH rises.
//
// Dry run on a local fork (nothing is sent):
//   export CHAIN_FORK_RPC=<your Robinhood Chain RPC URL>
//   forge script script/DeployTrench.s.sol --fork-url "$CHAIN_FORK_RPC"
//
// test/trench/VeltraTrenchVaultFork.t.sol reuses deploy() on a fork.

import {Script, console2} from "forge-std/Script.sol";
import {RobinhoodChain} from "../src/RobinhoodChain.sol";
import {VeltraTrenchFactory} from "../src/trench/VeltraTrenchFactory.sol";

contract DeployTrench is Script {
    // Limits that new vaults start with. Each owner can change their own vault's.
    uint256 internal constant MAX_TRADE_NATIVE = 0.05 ether;
    uint256 internal constant MAX_DAILY_NATIVE = 0.2 ether;
    uint16 internal constant SELL_SLIPPAGE_BPS = 1000;

    function run() external returns (VeltraTrenchFactory factory) {
        require(block.chainid == RobinhoodChain.ID, "DeployTrench: Robinhood Chain (chain id 4663) only");
        uint256 betaCapNative = vm.envUint("TRENCH_BETA_CAP_NATIVE");

        vm.startBroadcast();
        factory = deploy(betaCapNative);
        vm.stopBroadcast();

        console2.log("TRENCH_FACTORY_ADDRESS (memecoin vault factory):", address(factory));
        console2.log("factory admin:", factory.admin());
        console2.log("beta cap, ETH wei:", factory.betaCapNative());
        console2.log("beta cap, USD cents now:", factory.capUsd(betaCapNative) / 1e16);
    }

    /// @notice Deploys the factory. The caller becomes its admin.
    function deploy(uint256 betaCapNative) public returns (VeltraTrenchFactory) {
        return new VeltraTrenchFactory(
            VeltraTrenchFactory.Config({
                defaultOperator: address(0), // each vault names its own operator (createVaultWithOperator)
                maxTradeNative: MAX_TRADE_NATIVE,
                maxDailyNative: MAX_DAILY_NATIVE,
                sellSlippageBps: SELL_SLIPPAGE_BPS,
                betaCapNative: betaCapNative
            }),
            new uint256[](0) // 4663 needs no extra testnet id
        );
    }
}
