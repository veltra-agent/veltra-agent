// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {DeployVault} from "../script/DeployVault.s.sol";
import {RobinhoodChain} from "../src/RobinhoodChain.sol";
import {UniswapV3Adapter} from "../src/UniswapV3Adapter.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";

/// @notice The vault deploy script without a fork: the chain it accepts, and the configuration it deploys. The chain's
///         contracts are mocked calls here; `test/fork/VaultFork.t.sol` runs the same `deploy()` against the real ones.
contract DeployVaultTest is Test {
    function test_RevertWhen_NotRobinhoodChain() public {
        DeployVault script = new DeployVault();
        uint256[4] memory others = [uint256(1), 4664, 31_337, 99_901];
        for (uint256 i; i < others.length; ++i) {
            vm.chainId(others[i]);
            vm.expectRevert(bytes("DeployVault: Robinhood Chain (chain id 4663) only"));
            script.run();
        }
    }

    function test_DeploysTheBetaConfiguration() public {
        _mockTheChain();
        vm.chainId(RobinhoodChain.ID);
        DeployVault script = new DeployVault();
        (UniswapV3Adapter adapter, VeltraVaultFactory factory) = script.deploy();

        assertEq(adapter.router(), RobinhoodChain.V3_SWAP_ROUTER_02);
        assertEq(adapter.pool(), RobinhoodChain.MAIN_POOL);
        assertEq(adapter.fee(), 100);
        assertEq(factory.admin(), address(script)); // the deployer
        assertEq(factory.betaCapUsd(), 1000e18);
        assertEq(factory.defaultOperator(), address(0)); // each owner names the operator
        assertEq(factory.defaultSlippageBps(), 100);
        assertEq(factory.defaultDailyLimitUsd(), 1000e18);

        VeltraVault vault = VeltraVault(factory.createVaultWithOperator(makeAddr("operator")));
        assertEq(vault.stable(), RobinhoodChain.USDG);
        address[] memory tokens = vault.tokens();
        assertEq(tokens.length, 2);
        assertEq(tokens[1], RobinhoodChain.WETH);
        assertEq(vault.adapters().length, 1);
        assertTrue(vault.adapterAllowed(address(adapter)));
        _assertFeed(vault.tokenConfig(RobinhoodChain.USDG), RobinhoodChain.CHAINLINK_USDG_USD);
        _assertFeed(vault.tokenConfig(RobinhoodChain.WETH), RobinhoodChain.CHAINLINK_ETH_USD);
    }

    function _assertFeed(VeltraVault.TokenConfig memory c, address feed) private pure {
        assertEq(c.feed, feed);
        assertEq(c.maxStaleness, 90_000);
        assertEq(c.fixedPriceUsd, 0);
        assertTrue(c.allowed);
    }

    function _mockTheChain() private {
        address pool = RobinhoodChain.MAIN_POOL;
        vm.mockCall(pool, abi.encodeWithSignature("token0()"), abi.encode(RobinhoodChain.WETH));
        vm.mockCall(pool, abi.encodeWithSignature("token1()"), abi.encode(RobinhoodChain.USDG));
        vm.mockCall(pool, abi.encodeWithSignature("fee()"), abi.encode(uint24(100)));
        vm.mockCall(
            RobinhoodChain.V3_FACTORY,
            abi.encodeWithSignature(
                "getPool(address,address,uint24)", RobinhoodChain.WETH, RobinhoodChain.USDG, uint24(100)
            ),
            abi.encode(pool)
        );
        vm.mockCall(
            RobinhoodChain.V3_SWAP_ROUTER_02,
            abi.encodeWithSignature("factory()"),
            abi.encode(RobinhoodChain.V3_FACTORY)
        );
        _mockDecimals(RobinhoodChain.WETH, 18);
        _mockDecimals(RobinhoodChain.USDG, 6);
        _mockDecimals(RobinhoodChain.CHAINLINK_ETH_USD, 8);
        _mockDecimals(RobinhoodChain.CHAINLINK_USDG_USD, 8);
    }

    function _mockDecimals(address target, uint8 decimals) private {
        vm.mockCall(target, abi.encodeWithSignature("decimals()"), abi.encode(decimals));
    }
}
