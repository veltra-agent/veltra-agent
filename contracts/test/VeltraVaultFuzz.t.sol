// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {VeltraFixture} from "./VeltraFixture.sol";
import {VeltraVault} from "../src/VeltraVault.sol";
import {MockSwapAdapter} from "./mocks/MockSwapAdapter.sol";

/// @notice Fuzz tests for the oracle slippage bound.
contract VeltraVaultFuzzTest is VeltraFixture {
    function setUp() public override {
        super.setUp();
        vm.prank(admin);
        factory.setBetaCap(type(uint256).max); // keep the cap out of the way; prices vary widely here
        adapter.setMode(MockSwapAdapter.Mode.Shortchange); // the adapter ignores minOut: only the vault protects
    }

    /// @notice Buying mWETH with mUSDG: for any price, slippage setting and adapter shortfall, the vault accepts the
    ///         swap only if the USD value received (at the oracle price) is at least the value paid minus
    ///         `maxSlippageBps`, up to 2 wei of rounding. A clearly worse fill always reverts.
    function testFuzz_BuySlippageBound(uint256 amountIn, uint256 price, uint16 bps, uint16 shortfallBps) public {
        amountIn = bound(amountIn, 1e6, 900e6); // $1 to $900 (under the $1,000 daily limit)
        price = bound(price, 1e8, 1e13); // $1 to $100,000 per mWETH (8-decimal feed)
        bps = uint16(bound(bps, 1, 500));
        shortfallBps = uint16(bound(shortfallBps, 0, 1000));

        vm.prank(owner);
        vault.setLimits(bps, DAILY_LIMIT);
        // forge-lint: disable-next-line(unsafe-typecast)
        wethFeed.setRoundData(int256(price), block.timestamp - 1); // price <= 1e13 after bound()
        // Adapter output = amountIn * 1e20 * (10000 - shortfall) / (price * 10000), i.e. fair value minus shortfall.
        adapter.setRate(address(usdg), address(weth), 1e20 * (10_000 - uint256(shortfallBps)), price * 10_000);

        // Independent maths: fair output is A / price with A = amountIn * 1e20 (6 -> 18 decimals, 8-decimal price).
        uint256 a = amountIn * 1e20;
        uint256 keep = 10_000 - uint256(bps);
        uint256 out = amountIn * (1e20 * (10_000 - uint256(shortfallBps))) / (price * 10_000);
        bool meetsExactFloor = out * price * 10_000 >= a * keep;
        bool clearlyBelowFloor = (out + 2) * price * 10_000 < a * keep;

        if (clearlyBelowFloor) {
            vm.expectPartialRevert(VeltraVault.InsufficientOutput.selector);
            _buyWeth(amountIn);
            return;
        }
        if (meetsExactFloor) {
            uint256 received = _buyWeth(amountIn);
            assertEq(received, out);
            assertGe((received + 2) * price * 10_000, a * keep);
            return;
        }
        // Inside the 2-wei rounding band either outcome is acceptable, but a success must still respect the bound.
        try this.buyAsOperator(amountIn) returns (uint256 received) {
            assertGe((received + 2) * price * 10_000, a * keep);
        } catch {}
    }

    /// @notice Selling mWETH for mUSDG: same bound in the other direction.
    function testFuzz_SellSlippageBound(uint256 amountIn, uint256 price, uint16 shortfallBps) public {
        price = bound(price, 1e8, 1e13);
        // Keep the swap value between $1 and $900: amountIn * price / 1e8 (in 1e18 units of USD).
        uint256 minIn = (1e26 + price - 1) / price;
        uint256 maxIn = 900e26 / price;
        amountIn = bound(amountIn, minIn, maxIn);
        shortfallBps = uint16(bound(shortfallBps, 0, 1000));
        weth.mint(address(vault), amountIn);

        // forge-lint: disable-next-line(unsafe-typecast)
        wethFeed.setRoundData(int256(price), block.timestamp - 1); // price <= 1e13 after bound()
        // Adapter output in mUSDG = amountIn * price / 1e20 * (10000 - shortfall) / 10000.
        adapter.setRate(address(weth), address(usdg), price * (10_000 - uint256(shortfallBps)), 1e20 * 10_000);

        uint256 a = amountIn * price; // fair output = a / 1e20
        uint256 keep = 10_000 - SLIPPAGE_BPS;
        uint256 out = amountIn * (price * (10_000 - uint256(shortfallBps))) / (1e20 * 10_000);
        bool meetsExactFloor = out * 1e20 * 10_000 >= a * keep;
        bool clearlyBelowFloor = (out + 2) * 1e20 * 10_000 < a * keep;

        if (clearlyBelowFloor) {
            vm.expectPartialRevert(VeltraVault.InsufficientOutput.selector);
            _swap(address(weth), address(usdg), amountIn);
        } else if (meetsExactFloor) {
            uint256 received = _swap(address(weth), address(usdg), amountIn);
            assertEq(received, out);
            assertGe((received + 2) * 1e20 * 10_000, a * keep);
        }
    }

    /// @dev External so the rounding-band case can use try/catch.
    function buyAsOperator(uint256 amountIn) external returns (uint256) {
        return _buyWeth(amountIn);
    }
}
