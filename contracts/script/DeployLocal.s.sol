// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// LOCAL ANVIL ONLY. Deploys mock tokens, a mock feed, a mock adapter, a factory and one vault, then runs one demo swap.
// It contains no private key and no live address. It reverts on any chain other than 31337.
//
// Run it (from contracts/):
//   anvil
//   forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
//     --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
// The --sender address is anvil's public test account #0, which anvil unlocks, so no key is needed.
// Never write a key into this file or any other file.

import {Script, console2} from "forge-std/Script.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";
import {MockERC20} from "../test/mocks/MockERC20.sol";
import {MockPriceFeed} from "../test/mocks/MockPriceFeed.sol";
import {MockSwapAdapter} from "../test/mocks/MockSwapAdapter.sol";

contract DeployLocal is Script {
    /// @dev Long on purpose so a local session does not need a feed refresh every hour. Use about 3600 with real
    ///      feeds on a testnet. Refresh the mock with `MockPriceFeed.setPrice` (then wait one block before swapping).
    uint32 internal constant LOCAL_STALENESS = 1 days;

    function run() external {
        require(block.chainid == 31_337, "DeployLocal: anvil (chain id 31337) only");

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();

        MockERC20 usd = new MockERC20("Veltra Mock USD", "vmUSD", 6);
        MockERC20 eth = new MockERC20("Veltra Mock ETH", "vmETH", 18);
        MockPriceFeed ethFeed = new MockPriceFeed(8, 3000e8);
        // One second in the past: the vault does not trust a price stamped in the current block.
        ethFeed.setRoundData(3000e8, block.timestamp - 1);

        MockSwapAdapter adapter = new MockSwapAdapter();
        adapter.setRate(address(usd), address(eth), 1e12, 3000);
        adapter.setRate(address(eth), address(usd), 3000, 1e12);

        VeltraVaultFactory.Config memory cfg;
        cfg.stable = VeltraVaultFactory.TokenInit(address(usd), address(0), 0, 1e18); // fixed at $1
        cfg.tokens = new VeltraVaultFactory.TokenInit[](1);
        cfg.tokens[0] = VeltraVaultFactory.TokenInit(address(eth), address(ethFeed), LOCAL_STALENESS, 0);
        cfg.adapters = new address[](1);
        cfg.adapters[0] = address(adapter);
        cfg.defaultOperator = deployer; // demo only: the deployer is owner and operator
        cfg.defaultSlippageBps = 100;
        cfg.defaultDailyLimitUsd = 1000e18;
        cfg.betaCapUsd = 10_000e18;
        VeltraVaultFactory factory = new VeltraVaultFactory(cfg, new uint256[](0)); // 31337 only

        VeltraVault vault = VeltraVault(factory.createVault());
        usd.mint(address(vault), 1000e6);
        uint256 out = vault.swap(
            address(adapter), address(usd), address(eth), 100e6, 0, keccak256("veltra-local-demo: first swap")
        );

        vm.stopBroadcast();

        console2.log("deployer (owner + operator):", deployer);
        console2.log("vmUSD:", address(usd));
        console2.log("vmETH:", address(eth));
        console2.log("vmETH feed:", address(ethFeed));
        console2.log("adapter:", address(adapter));
        console2.log("factory:", address(factory));
        console2.log("vault:", address(vault));
        console2.log("demo swap out (vmETH wei):", out);
        console2.log("remaining daily USD (1e18):", vault.remainingDailyUsd());
    }
}
