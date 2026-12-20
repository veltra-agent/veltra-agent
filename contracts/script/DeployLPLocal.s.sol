// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// LOCAL ANVIL ONLY. Deploys a mock USDG, a mock wrapped native token, a mock CL pool, the LP vault factory and one demo
// vault, and logs every address. It contains no private key and no live address. It reverts on any chain other than 31337.
//
// Run it (from contracts/):
//   anvil
//   forge script script/DeployLPLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
//     --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
// The --sender address is anvil's public test account #0, which anvil unlocks, so no key is needed.
// Never write a key into this file or any other file.

import {Script, console2} from "forge-std/Script.sol";
import {RobinhoodChain} from "../src/RobinhoodChain.sol";
import {VeltraLPVault} from "../src/lp/VeltraLPVault.sol";
import {VeltraLPVaultFactory} from "../src/lp/VeltraLPVaultFactory.sol";
import {MockERC20} from "../test/mocks/MockERC20.sol";
import {MockClPool} from "../test/mocks/MockClPool.sol";
import {MockWrappedNative} from "../test/mocks/MockWrappedNative.sol";

contract DeployLPLocal is Script {
    /// @dev The mock pool has the main pool's shape (wrapped native token0, USDG token1, spacing 1, fee 100). Its
    ///      starting price, about 2,000 USDG per native token, is a test input, not market data.
    int24 internal constant START_TICK = -200_311;

    function run() external {
        require(block.chainid == 31_337, "DeployLPLocal: anvil (chain id 31337) only");

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();

        MockERC20 usd = new MockERC20("Veltra Mock USD", "vmUSD", 6);
        MockWrappedNative wnative = new MockWrappedNative();
        MockClPool pool = new MockClPool(
            address(wnative), address(usd), RobinhoodChain.MAIN_POOL_TICK_SPACING, RobinhoodChain.MAIN_POOL_FEE
        );
        pool.setPrice(START_TICK);

        VeltraLPVaultFactory.Config memory cfg = VeltraLPVaultFactory.Config({
            pool: address(pool),
            wrappedNative: address(wnative),
            stable: address(usd),
            defaultOperator: deployer, // demo only: the deployer is owner and operator
            betaCapStable: 10_000e6,
            twapWindow: 1800,
            extraTestnetChainIds: new uint256[](0) // 31337 only
        });
        VeltraLPVaultFactory factory = new VeltraLPVaultFactory(cfg);

        VeltraLPVault.Params memory p = VeltraLPVault.Params({
            minWidth: 100, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: 150, maxDailyLossBps: 200
        });
        VeltraLPVault vault = VeltraLPVault(payable(factory.createVault(p)));

        vm.stopBroadcast();

        console2.log("deployer (owner + operator + factory admin):", deployer);
        console2.log("mock wrapped native (token0):", address(wnative));
        console2.log("vmUSD (stable, token1):", address(usd));
        console2.log("mock pool:", address(pool));
        console2.log("factory:", address(factory));
        console2.log("demo vault:", address(vault));
    }
}
