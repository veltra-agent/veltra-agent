// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {DeployTrench} from "../../script/DeployTrench.s.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {VeltraTrenchFactory} from "../../src/trench/VeltraTrenchFactory.sol";
import {VeltraTrenchVault} from "../../src/trench/VeltraTrenchVault.sol";
import {MockPriceFeed} from "../mocks/MockPriceFeed.sol";
import {TrenchVaultBase} from "./VeltraTrenchVault.t.sol";

/// @notice The deploy script against mocks at the official addresses. Nothing is sent: the same script runs on a fork of
///         the real chain in VeltraTrenchVaultFork.t.sol.
contract DeployTrenchTest is TrenchVaultBase {
    DeployTrench internal script;

    function setUp() public override {
        super.setUp();
        vm.warp(1_800_000_000);
        deployCodeTo(
            "MockPriceFeed.sol:MockPriceFeed", abi.encode(uint8(8), int256(2000e8)), RobinhoodChain.CHAINLINK_ETH_USD
        );
        vm.chainId(RobinhoodChain.ID);
        script = new DeployTrench();
    }

    function test_new_vaults_start_with_the_small_limits() public {
        VeltraTrenchFactory f = script.deploy(0.5 ether);
        assertEq(f.admin(), address(script), "the caller of the constructor");
        assertEq(f.betaCapNative(), 0.5 ether);
        assertEq(f.defaultOperator(), address(0));
        vm.prank(stranger);
        VeltraTrenchVault v = VeltraTrenchVault(payable(f.createVaultWithOperator(operator)));
        assertEq(v.maxTradeNative(), 0.05 ether);
        assertEq(v.maxDailyNative(), 0.2 ether);
        assertEq(v.maxSellSlippageBps(), 1000);
    }

    function test_the_factory_checks_the_cap() public {
        vm.expectRevert(abi.encodeWithSelector(VeltraTrenchFactory.CapAboveBeta.selector, 1002e18));
        script.deploy(0.501 ether);
        vm.expectRevert(VeltraTrenchFactory.CapRequired.selector);
        script.deploy(0);
    }

    function test_run_refuses_every_other_chain() public {
        uint256[3] memory others = [uint256(31_337), 99_901, 1];
        for (uint256 i; i < others.length; ++i) {
            vm.chainId(others[i]);
            vm.expectRevert(bytes("DeployTrench: Robinhood Chain (chain id 4663) only"));
            script.run();
        }
    }

    /// @dev The only test that reads the variable: forge runs tests side by side, and they share the environment.
    function test_run_takes_the_cap_from_the_environment() public {
        vm.setEnv("TRENCH_BETA_CAP_NATIVE", "400000000000000000"); // 0.4 ETH in wei
        assertEq(script.run().betaCapNative(), 0.4 ether);
        vm.setEnv("TRENCH_BETA_CAP_NATIVE", "0.5ether");
        assertEq(script.run().betaCapNative(), 0.5 ether);
    }
}
