// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {ForkBase} from "./ForkBase.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {IClPool, ClPoolLib} from "../../src/lp/IClPool.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {VeltraClMath} from "../../src/lp/VeltraClMath.sol";
import {VeltraLPVault} from "../../src/lp/VeltraLPVault.sol";
import {LPFactoryStub, VeltraLPVaultHarness} from "../lp/LPFixture.sol";

/// @notice The LP vault's mint, swap, burn and collect against the real main pool: the Uniswap V3 ABI, the callbacks, and
///         that `exit` splits principal from fees the way the vault books them.
contract LPVaultExitForkTest is ForkBase {
    VeltraLPVaultHarness internal vault;
    int24 internal lower;
    int24 internal upper;
    uint128 internal liq;

    function _afterFork() internal override {
        LPFactoryStub factory = new LPFactoryStub(1000e6);
        VeltraLPVault.Params memory p = VeltraLPVault.Params({
            minWidth: 100, maxWidth: 20_000, minInterval: 3600, maxDeviationTicks: 150, maxDailyLossBps: 200
        });
        vault = factory.deploy(owner, address(0), IClPool(POOL), WETH, USDG, 1800, p);

        deal(WETH, address(vault), 1e18);
        deal(USDG, address(vault), 2000e6);

        (uint160 sqrtP, int24 tick) = ClPoolLib.slot0Tick(IClPool(POOL));
        lower = tick - 500;
        upper = tick + 500;
        liq = VeltraClMath.liquidityForAmounts(
            sqrtP, TickPrice.sqrtPriceX96AtTick(lower), TickPrice.sqrtPriceX96AtTick(upper), 0.25e18, 500e6
        );
        assertGt(liq, 0);
    }

    function testFork_ExitReturnsWhatWasMinted() public {
        (uint256 start0, uint256 start1) = vault.idle();
        (uint256 minted0, uint256 minted1) = vault.harnessMint(lower, upper, liq);
        assertGt(minted0, 0);
        assertGt(minted1, 0);

        vm.recordLogs();
        vm.prank(owner);
        vault.exit();
        (uint256 amount0, uint256 amount1, uint256 fees0, uint256 fees1) = _exited();

        // no trade happened, so no fees, and the round trip loses at most the pool's rounding
        assertEq(fees0, 0, "fees0");
        assertEq(fees1, 0, "fees1");
        assertLe(minted0 - amount0, 1, "principal0");
        assertLe(minted1 - amount1, 1, "principal1");
        (uint256 end0, uint256 end1) = vault.idle();
        assertEq(end0, start0 - minted0 + amount0);
        assertEq(end1, start1 - minted1 + amount1);
        (int24 l, int24 u, uint128 left) = vault.position();
        assertEq(l, 0);
        assertEq(u, 0);
        assertEq(left, 0);
    }

    function testFork_ExitBooksSwapFeesApart() public {
        vault.harnessMint(lower, upper, liq);
        // the vault trades through the pool (its own range included), so its position earns a share of the fee
        uint256 amountIn = 200e6;
        (uint256 spent, uint256 received) = vault.harnessSwap(false, amountIn, TickPrice.sqrtPriceX96AtTick(upper));
        assertEq(spent, amountIn, "spent");
        assertGt(received, 0, "received");

        uint256 before1 = _bal(USDG, address(vault));
        vm.recordLogs();
        vm.prank(owner);
        vault.exit();
        (, uint256 amount1, uint256 fees0, uint256 fees1) = _exited();

        assertGt(fees1, 0, "the position earned no USDG fee");
        assertLe(fees1, amountIn * RobinhoodChain.MAIN_POOL_FEE / 1e6, "more than the whole pool fee");
        assertEq(fees0, 0, "no WETH was swapped in");
        (uint256 booked0, uint256 booked1) = vault.feesEarned();
        assertEq(booked0, 0);
        assertEq(booked1, fees1);
        assertEq(_bal(USDG, address(vault)) - before1, amount1, "measured = reported");
    }

    function _exited() private returns (uint256 a0, uint256 a1, uint256 f0, uint256 f1) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(vault) && logs[i].topics.length > 0
                    && logs[i].topics[0] == VeltraLPVault.Exited.selector
            ) return abi.decode(logs[i].data, (uint256, uint256, uint256, uint256));
        }
        revert("no Exited event");
    }
}
