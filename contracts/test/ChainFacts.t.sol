// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {RobinhoodChain} from "../src/RobinhoodChain.sol";

/// @notice `RobinhoodChain` is the contracts' compile-time copy of `deployments/robinhood.json`. These tests compare the two
///         value by value, and count the entries of each group, so neither side can change or grow alone.
contract ChainFactsTest is Test {
    string internal json;

    function setUp() public {
        json = vm.readFile(string.concat(vm.projectRoot(), "/../deployments/robinhood.json"));
    }

    function test_chain_id() public view {
        assertEq(RobinhoodChain.ID, vm.parseJsonUint(json, ".id"));
        assertEq(RobinhoodChain.ID, 4663);
    }

    function test_tokens() public view {
        _assertEntries(".tokens", 2);
        _assertAddress(RobinhoodChain.WETH, ".tokens.WETH.address");
        _assertAddress(RobinhoodChain.USDG, ".tokens.USDG.address");
    }

    function test_uniswap() public view {
        _assertEntries(".uniswap", 5);
        _assertAddress(RobinhoodChain.V3_FACTORY, ".uniswap.v3_factory");
        _assertAddress(RobinhoodChain.V3_SWAP_ROUTER_02, ".uniswap.v3_swap_router_02");
        _assertAddress(RobinhoodChain.V3_POSITION_MANAGER, ".uniswap.v3_position_manager");
        _assertAddress(RobinhoodChain.V4_POOL_MANAGER, ".uniswap.v4_pool_manager");
        _assertAddress(RobinhoodChain.V4_POSITION_MANAGER, ".uniswap.v4_position_manager");
    }

    /// @dev Uniswap orders a pool's tokens by address, so the token order in the file is checked against the addresses.
    function test_main_pool() public view {
        _assertAddress(RobinhoodChain.MAIN_POOL, ".main_pool.address");
        assertEq(RobinhoodChain.MAIN_POOL_FEE, vm.parseJsonUint(json, ".main_pool.fee"));
        assertEq(RobinhoodChain.MAIN_POOL_TICK_SPACING, vm.parseJsonInt(json, ".main_pool.tick_spacing"));
        assertEq(vm.parseJsonString(json, ".main_pool.token0"), "WETH");
        assertEq(vm.parseJsonString(json, ".main_pool.token1"), "USDG");
        assertLt(uint160(RobinhoodChain.WETH), uint160(RobinhoodChain.USDG));
    }

    function test_chainlink_feeds() public view {
        _assertEntries(".chainlink", 2);
        _assertAddress(RobinhoodChain.CHAINLINK_ETH_USD, ".chainlink.ETH_USD.address");
        _assertAddress(RobinhoodChain.CHAINLINK_USDG_USD, ".chainlink.USDG_USD.address");
        assertEq(RobinhoodChain.CHAINLINK_MAX_AGE, vm.parseJsonUint(json, ".chainlink.ETH_USD.max_age_seconds"));
        assertEq(RobinhoodChain.CHAINLINK_MAX_AGE, vm.parseJsonUint(json, ".chainlink.USDG_USD.max_age_seconds"));
    }

    function test_relay() public view {
        _assertEntries(".relay", 3);
        _assertAddress(RobinhoodChain.RELAY_DEPOSITORY, ".relay.depository");
        // No contract uses the solver, so `RobinhoodChain` has no constant for it: the address is written here and the file must agree.
        _assertAddress(0xf70da97812CB96acDF810712Aa562db8dfA3dbEF, ".relay.solver");
        assertGt(bytes(vm.parseJsonString(json, ".relay.solver_evidence")).length, 0, "the solver needs its evidence");
    }

    function test_liquidity_lockers() public view {
        assertFalse(vm.keyExistsJson(json, ".liquidity_lockers[1]"), "a locker is missing from RobinhoodChain");
        assertEq(vm.parseJsonString(json, ".liquidity_lockers[0].name"), "Pons v3");
        _assertAddress(RobinhoodChain.PONS_V3_LOCKER, ".liquidity_lockers[0].locker");
        _assertAddress(RobinhoodChain.PONS_V3_HOOK, ".liquidity_lockers[0].hook");
    }

    function _assertAddress(address actual, string memory key) internal view {
        assertEq(actual, vm.parseJsonAddress(json, key), key);
    }

    function _assertEntries(string memory key, uint256 expected) internal view {
        assertEq(vm.parseJsonKeys(json, key).length, expected, string.concat("entries in ", key));
    }
}
