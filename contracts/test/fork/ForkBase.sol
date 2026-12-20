// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {RobinhoodChain} from "../../src/RobinhoodChain.sol";
import {IERC20Minimal} from "../../src/IERC20Minimal.sol";

/// @notice Shared setup of the fork tests: a local fork of Robinhood Chain (4663), read from CHAIN_FORK_RPC. Without
///         that variable every test in this folder is skipped, so the normal suite reaches no network.
///
///           export CHAIN_FORK_RPC=<your Robinhood Chain RPC URL>
///           export CHAIN_FORK_BLOCK=<a recent block>   (optional: every test reads the same block, cached by forge)
///           forge test --match-path "test/fork/*" -j 1 -vv
///
///         No endpoint is stored in this repo. Everything happens on the local fork: `deal`, pranks and swaps are
///         simulated, no transaction is sent and no key is used. Balances come from `deal`; they are test data.
///         The tests assert relations (output against the vault's own floor, spot against the average), never market
///         values, because the fork block moves.
abstract contract ForkBase is Test {
    address internal constant POOL = RobinhoodChain.MAIN_POOL;
    address internal constant WETH = RobinhoodChain.WETH;
    address internal constant USDG = RobinhoodChain.USDG;
    address internal constant ROUTER = RobinhoodChain.V3_SWAP_ROUTER_02;

    address internal owner = makeAddr("owner");
    address internal operator = makeAddr("operator");

    /// @dev The `return` after `vm.skip` matters: the rest of `setUp` must not run without a fork.
    function setUp() public {
        string memory url = vm.envOr("CHAIN_FORK_RPC", string(""));
        if (bytes(url).length == 0) {
            vm.skip(true);
            return;
        }
        uint256 blockNumber = vm.envOr("CHAIN_FORK_BLOCK", uint256(0));
        if (blockNumber == 0) vm.createSelectFork(url);
        else vm.createSelectFork(url, blockNumber);
        assertEq(block.chainid, RobinhoodChain.ID, "the fork is not Robinhood Chain");
        _afterFork();
    }

    function _afterFork() internal virtual {}

    function _bal(address token, address who) internal view returns (uint256) {
        return IERC20Minimal(token).balanceOf(who);
    }
}
