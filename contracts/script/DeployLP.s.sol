// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Deploys Veltra's unaudited LP vault factory on the main ETH/USDG pool, with the cap of at most    #
// #  1,000 USDG per vault that the factory enforces on Robinhood Chain. Do not use more than you can lose.          #
// ###################################################################################################################
//
// ROBINHOOD CHAIN (chain id 4663) ONLY. run() reverts on any other chain. This file contains no private key.
//
// The OWNER runs this from their own wallet (from contracts/). The pool and its tokens are the ones in
// src/RobinhoodChain.sol. Export each variable on its own line first:
//   LP_OPERATOR        the operator every new vault starts with. Use the zero address: each user has their own
//                      operator key, so one address would be a stranger's for everyone else (owners: setOperator)
//   LP_BETA_CAP        optional, the value cap in raw USDG units (6 decimals), default and most 1000e6 = 1000000000
//   LP_TWAP_WINDOW     optional, seconds, default 1800 (at least 300)
//
//   forge script script/DeployLP.s.sol --rpc-url "$CHAIN_RPC_URL" --broadcast --ledger
// or with --browser in place of --ledger, which signs in a wallet app in the browser. Never type or paste a key, and
// never write one into a file.
// Dry run first (nothing is sent: omit --broadcast).

import {Script, console2} from "forge-std/Script.sol";
import {RobinhoodChain} from "../src/RobinhoodChain.sol";
import {VeltraLPVaultFactory} from "../src/lp/VeltraLPVaultFactory.sol";

contract DeployLP is Script {
    uint32 internal constant DEFAULT_TWAP_WINDOW = 1800;
    uint256 internal constant DEFAULT_BETA_CAP = 1000e6;

    function run() external {
        require(block.chainid == RobinhoodChain.ID, "DeployLP: Robinhood Chain (chain id 4663) only");
        uint256 window = vm.envOr("LP_TWAP_WINDOW", uint256(DEFAULT_TWAP_WINDOW));
        // A cast would wrap a value above uint32 (2^32 + 300 would deploy with 300): refuse it instead.
        require(window <= type(uint32).max, "LP_TWAP_WINDOW too large");
        address operator = vm.envAddress("LP_OPERATOR");
        uint256 betaCap = vm.envOr("LP_BETA_CAP", DEFAULT_BETA_CAP);

        vm.startBroadcast();
        // Safe: checked against type(uint32).max above; the factory rejects anything below 300.
        // forge-lint: disable-next-line(unsafe-typecast)
        VeltraLPVaultFactory factory = deploy(operator, betaCap, uint32(window));
        vm.stopBroadcast();

        console2.log("LP vault factory:", address(factory));
        console2.log("factory admin:", factory.admin());
        console2.log("pool:", factory.pool());
        console2.log("stable (USDG):", factory.stable());
        console2.log("default operator:", factory.defaultOperator());
        console2.log("beta cap (raw USDG units):", factory.betaCapStable());
    }

    /// @notice Deploys the factory on the main pool. The caller becomes the factory admin.
    function deploy(address operator, uint256 betaCapStable, uint32 twapWindow)
        public
        returns (VeltraLPVaultFactory factory)
    {
        factory = new VeltraLPVaultFactory(
            VeltraLPVaultFactory.Config({
                pool: RobinhoodChain.MAIN_POOL,
                wrappedNative: RobinhoodChain.WETH,
                stable: RobinhoodChain.USDG,
                defaultOperator: operator,
                betaCapStable: betaCapStable,
                twapWindow: twapWindow,
                extraTestnetChainIds: new uint256[](0) // 4663 needs no extra testnet id
            })
        );
    }
}
