// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Test.sol";
import {VeltraProbe} from "../../src/trench/VeltraProbe.sol";
import {PoolRoutes} from "../../src/trench/PoolRoutes.sol";
import {TrenchFork} from "./TrenchFork.sol";

/// @notice VeltraProbe on a LOCAL fork of Robinhood Chain (see TrenchFork). Every test is skipped unless
///         `CHAIN_FORK_RPC` is set, so the normal `forge test` run never reaches a network.
///
///   CHAIN_FORK_RPC=<rpc url> forge test --match-path test/trench/VeltraProbeFork.t.sol -vv
contract VeltraProbeForkTest is TrenchFork {
    uint256 internal constant SPEND = 0.01 ether;
    /// @dev v4 `Swap(PoolId indexed id, address indexed sender, int128 amount0, int128 amount1,
    ///      uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)`.
    bytes32 internal constant V4_SWAP_TOPIC =
        keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    function _probe() internal returns (VeltraProbe probe) {
        probe = new VeltraProbe();
        vm.deal(address(probe), 10 ether);
    }

    function testFork_v3_main_pool_roundTrip() public {
        if (!_fork()) return;
        VeltraProbe.Result memory res = _probe().roundTrip(_mainV3Route(), SPEND);
        assertGt(res.tokensOut, 0);
        assertTrue(res.sellOk);
        assertGe(res.nativeBack, SPEND * 98 / 100, "round-trip loss under 2%");
        assertLe(res.nativeBack, SPEND);
    }

    function testFork_v4_roundTrip_with_and_without_the_pons_hook() public {
        if (!_fork()) return;
        PoolRoutes.Route[] memory routes = _v4Routes();
        for (uint256 i; i < routes.length; ++i) {
            VeltraProbe.Result memory res = _probe().roundTrip(routes[i], SPEND);
            emit log_named_decimal_uint("ETH back for 0.01", res.nativeBack, 18);
            assertGt(res.tokensOut, 0);
            assertTrue(res.sellOk);
            assertLe(res.nativeBack, SPEND);
            // The hook's fee and the creator's tax come out of both trades.
            assertGe(res.nativeBack, SPEND * (i == 0 ? 98 : 85) / 100, vm.toString(i));
        }
    }

    /// @dev Nothing blocks the sell in these pools: their fee takes nearly everything. An emptied one gives no tokens.
    function testFork_a_pool_with_a_fee_above_55_percent_shows_its_loss() public {
        if (!_fork()) return;
        PoolRoutes.Route[2] memory pools = [
            _nativeV4Route(HIGH_FEE_TOKEN_79, 790_000, 60, address(0)),
            _nativeV4Route(HIGH_FEE_TOKEN_99, 990_000, 9900, address(0))
        ];
        uint256 live;
        for (uint256 i; i < pools.length; ++i) {
            VeltraProbe.Result memory res = _probe().roundTrip(pools[i], SPEND);
            emit log_named_decimal_uint("ETH back for 0.01", res.nativeBack, 18);
            assertLt(res.nativeBack, SPEND * 45 / 100, "a loss of 55% or more");
            if (res.tokensOut == 0) assertFalse(res.sellOk);
            else ++live;
        }
        assertGt(live, 0, "both high-fee pools are empty: pick others");
    }

    function testFork_v4_state_matches_swap_event() public {
        if (!_fork()) return;
        PoolRoutes.Route[] memory routes = _v4Routes();
        for (uint256 i; i < routes.length; ++i) {
            _buyAndCompareState(routes[i]);
        }
    }

    function _buyAndCompareState(PoolRoutes.Route memory r) internal {
        VeltraProbe probe = _probe();
        address native = r.native ? address(0) : WETH;
        (address c0, address c1) = native < r.token ? (native, r.token) : (r.token, native);
        bytes32 poolId = keccak256(abi.encode(c0, c1, r.fee, r.tickSpacing, r.hooks));

        vm.recordLogs();
        probe.quoteBuy(r, SPEND);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bool found;
        for (uint256 i = 0; i < logs.length; i++) {
            Vm.Log memory log = logs[i];
            if (log.emitter != POOL_MANAGER || log.topics[0] != V4_SWAP_TOPIC || log.topics[1] != poolId) continue;
            _assertStateMatches(probe, r, log.data);
            found = true;
        }
        assertTrue(found, "no Swap event for the route's pool id");
    }

    /// @dev The probe's `state` after the swap equals the price, tick and liquidity the Swap event reported.
    function _assertStateMatches(VeltraProbe probe, PoolRoutes.Route memory r, bytes memory data) internal view {
        (,, uint160 sqrtPriceX96, uint128 liquidity, int24 tick,) =
            abi.decode(data, (int128, int128, uint160, uint128, int24, uint24));
        (uint160 s, int24 t, uint128 l) = probe.state(r);
        assertEq(s, sqrtPriceX96, "sqrtPriceX96");
        assertEq(t, tick, "tick");
        assertEq(l, liquidity, "liquidity");
    }
}
