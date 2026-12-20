// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {DeployLP} from "../../script/DeployLP.s.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {VeltraLPVaultFactory} from "../../src/lp/VeltraLPVaultFactory.sol";

/// @notice The LP deploy script without a fork. The chain's contracts are mocked calls here; `test/fork/LPVaultFork.t.sol`
///         runs the same `deploy()` against the real ones. Nothing is broadcast.
contract DeployLPTest is Test {
    DeployLP internal script;

    function setUp() public {
        script = new DeployLP();
        vm.chainId(RobinhoodChain.ID);
    }

    function test_RevertWhen_NotRobinhoodChain() public {
        uint256[4] memory others = [uint256(1), 4664, 31_337, 99_901];
        for (uint256 i; i < others.length; ++i) {
            vm.chainId(others[i]);
            vm.expectRevert(bytes("DeployLP: Robinhood Chain (chain id 4663) only"));
            script.run();
        }
    }

    function test_DeploysTheMainPool() public {
        _mockTheChain();
        address operator = makeAddr("operator");
        VeltraLPVaultFactory factory = script.deploy(operator, 1000e6, 1800);
        assertEq(address(factory.pool()), RobinhoodChain.MAIN_POOL);
        assertEq(factory.wrappedNative(), RobinhoodChain.WETH);
        assertEq(factory.stable(), RobinhoodChain.USDG);
        assertEq(factory.defaultOperator(), operator);
        assertEq(factory.betaCapStable(), 1000e6);
        assertEq(factory.twapWindow(), 1800);
        assertEq(factory.admin(), address(script)); // the deployer
    }

    /// @dev `run()` with only LP_OPERATOR set deploys with the default cap and window (forge simulates the broadcast;
    ///      nothing is sent). Then, from final review M5 (T8 minor 3): it refuses an `LP_TWAP_WINDOW` above uint32 instead
    ///      of wrapping it (2^32 + 300 would otherwise deploy with a 300 s window). One test, because `vm.setEnv` changes
    ///      the whole process and cannot be undone, and tests run in parallel.
    function test_RunUsesTheDefaultsAndRefusesAWindowAboveUint32() public {
        _mockTheChain();
        address operator = makeAddr("operator");
        vm.setEnv("LP_OPERATOR", vm.toString(operator));
        vm.recordLogs();
        script.run();
        VeltraLPVaultFactory factory = VeltraLPVaultFactory(vm.getRecordedLogs()[0].emitter);
        assertEq(factory.pool(), RobinhoodChain.MAIN_POOL);
        assertEq(factory.defaultOperator(), operator);
        assertEq(factory.betaCapStable(), 1000e6);
        assertEq(factory.twapWindow(), 1800);

        vm.setEnv("LP_TWAP_WINDOW", vm.toString(uint256(type(uint32).max) + 301));
        vm.expectRevert(bytes("LP_TWAP_WINDOW too large"));
        script.run();
    }

    function test_RevertWhen_CapAboveTheBetaCap() public {
        _mockTheChain();
        address operator = makeAddr("operator");
        vm.expectPartialRevert(VeltraLPVaultFactory.CapAboveBeta.selector);
        script.deploy(operator, 1000e6 + 1, 1800);
    }

    function _mockTheChain() private {
        address pool = RobinhoodChain.MAIN_POOL;
        vm.mockCall(pool, abi.encodeWithSignature("token0()"), abi.encode(RobinhoodChain.WETH));
        vm.mockCall(pool, abi.encodeWithSignature("token1()"), abi.encode(RobinhoodChain.USDG));
        vm.mockCall(pool, abi.encodeWithSignature("tickSpacing()"), abi.encode(int24(1)));
        vm.mockCall(pool, abi.encodeWithSignature("observe(uint32[])"), abi.encode(new int56[](2), new uint160[](2)));
        vm.etch(RobinhoodChain.WETH, hex"00");
        vm.etch(RobinhoodChain.USDG, hex"00");
    }
}
