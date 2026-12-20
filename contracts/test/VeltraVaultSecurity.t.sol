// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {VeltraFixture} from "./VeltraFixture.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {VeltraVaultFactory} from "../src/VeltraVaultFactory.sol";
import {ReentrancyGuard} from "../src/ReentrancyGuard.sol";
import {SafeTokenLib} from "../src/SafeTokenLib.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";
import {MockNoReturnERC20} from "./mocks/MockNoReturnERC20.sol";

/// @dev Exposes SafeTokenLib.forceApprove for a direct test.
contract ForceApproveHarness {
    function forceApprove(address token, address spender, uint256 amount) external {
        SafeTokenLib.forceApprove(token, spender, amount);
    }
}

/// @notice Malicious adapters, reentrancy, and non-standard tokens.
contract VeltraVaultSecurityTest is VeltraFixture {
    uint256 internal constant ORACLE_OUT = uint256(100e6) * 1e12 / 3000;
    uint256 internal constant MIN_OUT = ORACLE_OUT * 9900 / 10_000;

    function setUp() public override {
        super.setUp();
        adapter.setThief(stranger);
    }

    // ------------------------------------------------------------------------------------------ malicious adapter

    function test_RevertWhen_AdapterDeliversLessThanItClaims() public {
        adapter.setMode(MockSwapAdapter.Mode.Shortchange);
        adapter.setRate(address(usdg), address(weth), 1e12 * 98, 3000 * 100); // 2% short, slippage limit is 1%
        uint256 delivered = uint256(100e6) * (1e12 * 98) / (3000 * 100);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.InsufficientOutput.selector, delivered, MIN_OUT));
        _buyWeth(100e6);
    }

    function test_AdapterWithinSlippageIsAccepted() public {
        adapter.setMode(MockSwapAdapter.Mode.Shortchange);
        adapter.setRate(address(usdg), address(weth), 1e12 * 995, 3000 * 1000); // 0.5% short
        uint256 out = _buyWeth(100e6);
        assertEq(out, uint256(100e6) * (1e12 * 995) / (3000 * 1000));
    }

    function test_RevertWhen_AdapterStealsOutput() public {
        adapter.setMode(MockSwapAdapter.Mode.StealOutput);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.InsufficientOutput.selector, 0, MIN_OUT));
        _buyWeth(100e6);
    }

    function test_RevertWhen_AdapterDoesNotPullInput() public {
        adapter.setMode(MockSwapAdapter.Mode.SkipPull);
        vm.expectRevert(VeltraVault.BadBalanceChange.selector);
        _buyWeth(100e6);
    }

    function test_RevertWhen_AdapterPullsPartially() public {
        adapter.setMode(MockSwapAdapter.Mode.PartialPull);
        vm.expectRevert(VeltraVault.BadBalanceChange.selector);
        _buyWeth(100e6);
    }

    function test_RevertWhen_AdapterSendsInputBack() public {
        // tokenIn balance ends higher than it started; the check must not underflow.
        adapter.setMode(MockSwapAdapter.Mode.RefundInput);
        vm.expectRevert(VeltraVault.BadBalanceChange.selector);
        _buyWeth(100e6);
    }

    function test_FailedSwapLeavesNoTrace() public {
        adapter.setMode(MockSwapAdapter.Mode.StealOutput);
        vm.expectRevert(abi.encodeWithSelector(VeltraVault.InsufficientOutput.selector, 0, MIN_OUT));
        _buyWeth(100e6);
        assertEq(vault.spentInWindowUsd(), 0);
        assertEq(usdg.balanceOf(address(vault)), 5000e6);
        assertEq(usdg.allowance(address(vault), address(adapter)), 0);
    }

    // ------------------------------------------------------------------------------------------------- reentrancy

    function test_RevertWhen_AdapterReentersSwap() public {
        adapter.setMode(MockSwapAdapter.Mode.Reenter);
        adapter.setReenter(
            address(vault),
            abi.encodeCall(VeltraVault.swap, (address(adapter), address(usdg), address(weth), 1e6, 0, REASON))
        );
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        _buyWeth(100e6);
    }

    function test_RevertWhen_AdapterIsOperatorAndReentersSwap() public {
        // Even with the operator role, a nested swap is blocked.
        vm.prank(owner);
        vault.setOperator(address(adapter));
        adapter.setMode(MockSwapAdapter.Mode.Reenter);
        adapter.setReenter(
            address(vault),
            abi.encodeCall(VeltraVault.swap, (address(adapter), address(usdg), address(weth), 1e6, 0, REASON))
        );
        vm.prank(address(adapter));
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        vault.swap(address(adapter), address(usdg), address(weth), 100e6, 0, REASON);
    }

    function test_RevertWhen_AdapterReentersWithdraw() public {
        adapter.setMode(MockSwapAdapter.Mode.Reenter);
        adapter.setReenter(address(vault), abi.encodeCall(VeltraVault.withdraw, (address(usdg), 1e6, stranger)));
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        _buyWeth(100e6);
    }

    function test_RevertWhen_AdapterReentersOwnerSetter() public {
        adapter.setMode(MockSwapAdapter.Mode.Reenter);
        adapter.setReenter(address(vault), abi.encodeCall(VeltraVault.setLimits, (500, 1e30)));
        vm.expectRevert(ReentrancyGuard.Reentrancy.selector);
        _buyWeth(100e6);
    }

    // ------------------------------------------------------------------------------------------ non-standard tokens

    function test_NoReturnValueTokenAsStable() public {
        MockNoReturnERC20 usdt = new MockNoReturnERC20("Mock USDT", "mUSDT", 6);
        VeltraVaultFactory.Config memory cfg = _defaultConfig();
        cfg.stable.token = address(usdt);
        VeltraVaultFactory f = _deployFactory(cfg, new uint256[](0));
        vm.prank(owner);
        VeltraVault v = VeltraVault(f.createVault());
        adapter.setRate(address(usdt), address(weth), 1e12, 3000);
        usdt.mint(address(v), 1000e6);

        vm.prank(operator);
        uint256 out = v.swap(address(adapter), address(usdt), address(weth), 100e6, 0, REASON);
        assertEq(out, ORACLE_OUT);
        assertEq(usdt.allowance(address(v), address(adapter)), 0);

        vm.prank(owner);
        v.withdraw(address(usdt), 900e6, owner);
        assertEq(usdt.balanceOf(owner), 900e6);
    }

    function test_ForceApproveHandlesNonZeroToNonZero() public {
        MockNoReturnERC20 usdt = new MockNoReturnERC20("Mock USDT", "mUSDT", 6);
        ForceApproveHarness h = new ForceApproveHarness();
        h.forceApprove(address(usdt), stranger, 5);
        h.forceApprove(address(usdt), stranger, 7); // a plain approve would revert here
        assertEq(usdt.allowance(address(h), stranger), 7);
    }

    function test_RevertWhen_TokenReturnsFalse() public {
        usdg.setReturnFalse(true);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SafeTokenLib.TokenCallFailed.selector, address(usdg)));
        vault.withdraw(address(usdg), 1e6, owner);

        // The swap's approve fails the same way.
        vm.expectRevert(abi.encodeWithSelector(SafeTokenLib.TokenCallFailed.selector, address(usdg)));
        _buyWeth(100e6);
    }

    function test_RevertWhen_WithdrawFromAddressWithoutCode() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(SafeTokenLib.TokenCallFailed.selector, stranger));
        vault.withdraw(stranger, 1, owner);
    }
}
