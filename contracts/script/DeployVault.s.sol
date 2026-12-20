// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Deploys Veltra's unaudited Robinhood Chain beta: the Uniswap V3 adapter and the vault factory,    #
// #  with the $1,000 cap the factory enforces on Robinhood Chain. Do not use more than you can lose.                #
// ###################################################################################################################
//
// ROBINHOOD CHAIN (chain id 4663) ONLY. run() reverts on any other chain. This file contains no private key.
//
// The OWNER deploys, from their own wallet (from contracts/). Export the URL on its own line first:
//   export CHAIN_RPC_URL=<your Robinhood Chain RPC URL>
//   forge script script/DeployVault.s.sol --rpc-url "$CHAIN_RPC_URL" --broadcast --ledger
// or with --browser in place of --ledger, which signs in a wallet app in the browser. Never type or paste a key, and
// never write one into a file. Save the two printed addresses and check them on the explorer; they become
// VAULT_ADAPTER_ADDRESS and VAULT_FACTORY_ADDRESS.
//
// Dry run on a local fork (nothing is sent):
//   export CHAIN_FORK_RPC=<your Robinhood Chain RPC URL>
//   forge script script/DeployVault.s.sol --fork-url "$CHAIN_FORK_RPC"
//
// test/fork/VaultFork.t.sol reuses deploy() on a fork.

import {Script, console2} from "forge-std/Script.sol";
import {RobinhoodChain} from "../src/RobinhoodChain.sol";
import {UniswapV3Adapter} from "../src/UniswapV3Adapter.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";

contract DeployVault is Script {
    // Beta parameters (Norce parity).
    uint16 internal constant SLIPPAGE_BPS = 100;
    uint256 internal constant DAILY_LIMIT_USD = 1000e18;
    uint256 internal constant BETA_CAP_USD = 1000e18;

    function run() external {
        require(block.chainid == RobinhoodChain.ID, "DeployVault: Robinhood Chain (chain id 4663) only");

        vm.startBroadcast();
        (UniswapV3Adapter adapter, VeltraVaultFactory factory) = deploy();
        vm.stopBroadcast();

        console2.log("VAULT_ADAPTER_ADDRESS (Uniswap V3 adapter):", address(adapter));
        console2.log("VAULT_FACTORY_ADDRESS (vault factory):", address(factory));
        console2.log("factory admin:", factory.admin());
    }

    /// @notice Deploys the adapter and the factory. The caller becomes the factory admin.
    /// @dev Both tokens are priced by their Chainlink feed. If either feed is older than `CHAINLINK_MAX_AGE`, the
    ///      operator of a vault that holds that token is stopped (fail closed); the owner can still withdraw.
    function deploy() public returns (UniswapV3Adapter adapter, VeltraVaultFactory factory) {
        adapter = new UniswapV3Adapter(
            RobinhoodChain.V3_SWAP_ROUTER_02,
            RobinhoodChain.V3_FACTORY,
            RobinhoodChain.MAIN_POOL,
            RobinhoodChain.MAIN_POOL_FEE
        );

        VeltraVaultFactory.Config memory cfg;
        cfg.stable = VeltraVaultFactory.TokenInit(
            RobinhoodChain.USDG, RobinhoodChain.CHAINLINK_USDG_USD, RobinhoodChain.CHAINLINK_MAX_AGE, 0
        );
        cfg.tokens = new VeltraVaultFactory.TokenInit[](1);
        cfg.tokens[0] = VeltraVaultFactory.TokenInit(
            RobinhoodChain.WETH, RobinhoodChain.CHAINLINK_ETH_USD, RobinhoodChain.CHAINLINK_MAX_AGE, 0
        );
        cfg.adapters = new address[](1);
        cfg.adapters[0] = address(adapter);
        cfg.defaultOperator = address(0); // each vault names its own operator (createVaultWithOperator)
        cfg.defaultSlippageBps = SLIPPAGE_BPS;
        cfg.defaultDailyLimitUsd = DAILY_LIMIT_USD;
        cfg.betaCapUsd = BETA_CAP_USD;
        factory = new VeltraVaultFactory(cfg, new uint256[](0)); // 4663 needs no extra testnet id
    }
}
