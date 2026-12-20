// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {PoolRoutes} from "../../src/trench/PoolRoutes.sol";

/// @notice Shared by the trench fork tests: a LOCAL, in-memory fork of Robinhood Chain (chain 4663) and the real pools
///         the tests trade in. Nothing is broadcast and no key is used; balances come from `vm.deal` (test data, not
///         market data). Never add --broadcast.
/// @dev The pools were found in the chain's own logs on 2026-12-16. Only the two ETH/USDG pools and the Pons pool are
///      expected to keep their liquidity: nobody can take it out of a Pons launch. A high-fee pool's creator can empty it
///      at any time, so there are two.
abstract contract TrenchFork is Test {
    address internal constant WETH = RobinhoodChain.WETH;
    address internal constant USDG = RobinhoodChain.USDG;
    address internal constant POOL_MANAGER = RobinhoodChain.V4_POOL_MANAGER;

    /// @dev KEEPR, launched by Pons v3.
    address internal constant PONS_TOKEN = 0x31Fb8315459fE1bC91179668b83C658FaEB37796;
    /// @dev Tokens with a v4 pool that has no hook and an LP fee of 79% and 99%.
    address internal constant HIGH_FEE_TOKEN_79 = 0xbCeFDAB9Ea24a16ca6F993A36f74Da17c63B8C3A;
    address internal constant HIGH_FEE_TOKEN_99 = 0x2833F5d57E196ac777097766fAfa474240b92836;

    /// @dev Without CHAIN_FORK_BLOCK the tests fork at the last multiple of this many blocks, at most about 18 minutes
    ///      old. All tests of a run then read the same block, and forge's cache spares the node. The node must serve
    ///      state that old: https://robinhood.rpc.pinax.network does, https://robinhood-rpc.publicnode.com does not.
    uint256 private constant FORK_STEP = 10_000;

    /// @dev Forks Robinhood Chain when CHAIN_FORK_RPC is set; returns false, with the test skipped, otherwise.
    function _fork() internal returns (bool) {
        string memory url = vm.envOr("CHAIN_FORK_RPC", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return false;
        }
        uint256 number = vm.envOr("CHAIN_FORK_BLOCK", uint256(0));
        if (number == 0) {
            bytes memory head = vm.rpc(url, "eth_blockNumber", "[]");
            for (uint256 i; i < head.length; ++i) {
                number = number << 8 | uint8(head[i]);
            }
            number -= number % FORK_STEP;
        }
        vm.createSelectFork(url, number);
        assertEq(block.chainid, RobinhoodChain.ID, "the fork is not Robinhood Chain");
        return true;
    }

    /// @dev WETH/USDG 0.01%, WETH is token0.
    function _mainV3Route() internal pure returns (PoolRoutes.Route memory) {
        return PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV3,
            token: USDG,
            fee: RobinhoodChain.MAIN_POOL_FEE,
            tickSpacing: RobinhoodChain.MAIN_POOL_TICK_SPACING,
            hooks: address(0),
            native: false
        });
    }

    function _nativeV4Route(address token, uint24 fee, int24 tickSpacing, address hooks)
        internal
        pure
        returns (PoolRoutes.Route memory)
    {
        return PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV4, token: token, fee: fee, tickSpacing: tickSpacing, hooks: hooks, native: true
        });
    }

    /// @dev ETH/USDG 0.01%, no hook.
    function _hooklessV4Route() internal pure returns (PoolRoutes.Route memory) {
        return _nativeV4Route(USDG, 100, 1, address(0));
    }

    /// @dev Pons pools have no LP fee: the hook takes its own.
    function _ponsV4Route() internal pure returns (PoolRoutes.Route memory) {
        return _nativeV4Route(PONS_TOKEN, 0, 200, RobinhoodChain.PONS_V3_HOOK);
    }

    /// @dev The v4 pools with and without the Pons hook, and the one in CHAIN_FORK_V4_ROUTE when it is set:
    ///      '{"token":"0x…","fee":10000,"tickSpacing":200,"hooks":"0x…","native":true}'.
    function _v4Routes() internal view returns (PoolRoutes.Route[] memory routes) {
        string memory json = vm.envOr("CHAIN_FORK_V4_ROUTE", string(""));
        bool extra = bytes(json).length != 0;
        routes = new PoolRoutes.Route[](extra ? 3 : 2);
        routes[0] = _hooklessV4Route();
        routes[1] = _ponsV4Route();
        if (extra) {
            routes[2] = PoolRoutes.Route({
                venue: PoolRoutes.Venue.UniV4,
                token: vm.parseJsonAddress(json, ".token"),
                fee: uint24(vm.parseJsonUint(json, ".fee")),
                tickSpacing: int24(vm.parseJsonInt(json, ".tickSpacing")),
                hooks: vm.parseJsonAddress(json, ".hooks"),
                native: vm.parseJsonBool(json, ".native")
            });
        }
    }
}
