// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// LOCAL ANVIL ONLY. Puts mock WETH, a mock Uniswap V3 factory and a mock v4 PoolManager at the official Robinhood Chain
// addresses of the local anvil node (anvil_setCode), deploys a mock memecoin and pool, the trench factory and one
// vault, then runs one demo buy and one demo sell. It contains no private key and no live address besides the protocol
// constants the vault is compiled with. It reverts on any chain other than 31337, and anvil_setCode exists only on a
// dev node.
//
// Run it (from contracts/), against a node you started yourself:
//   anvil
//   forge script script/DeployTrenchLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
//     --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
// The --sender address is anvil's public test account #0, which anvil unlocks, so no key is needed.
// --rpc-url is required: the script writes the mock code into that node with `vm.rpc`.
// Optional: TRENCH_BETA_CAP_NATIVE=<ETH wei> sets the factory's deposit cap (default 0 = no cap, which only anvil and
// testnets allow). The real deploy is script/DeployTrench.s.sol.
// Never point it at a public network, and never write a key into this file or any other file.

import {Script, console2} from "forge-std/Script.sol";
import {RobinhoodChain} from "../src/RobinhoodChain.sol";
import {PoolRoutes} from "../src/trench/PoolRoutes.sol";
import {VeltraTrenchFactory} from "../src/trench/VeltraTrenchFactory.sol";
import {VeltraTrenchVault} from "../src/trench/VeltraTrenchVault.sol";
import {MockWETH} from "../test/mocks/trench/MockWETH.sol";
import {MockUniV3Factory} from "../test/mocks/trench/MockV3Factory.sol";
import {MockPoolManager} from "../test/mocks/trench/MockPoolManager.sol";
import {MockV3Pool} from "../test/mocks/trench/MockV3Pool.sol";
import {MockTrenchToken} from "../test/mocks/trench/MockTrenchTokens.sol";

contract DeployTrenchLocal is Script {
    /// @dev The official Robinhood Chain addresses PoolRoutes is compiled with. On anvil they hold the mocks.
    address internal constant WETH = RobinhoodChain.WETH;
    address internal constant UNI_V3_FACTORY = RobinhoodChain.V3_FACTORY;

    uint24 internal constant FEE = 3000;
    int24 internal constant SPACING = 60;
    /// @dev Local demo limits only; DeployTrench.s.sol holds the ones for a real deployment.
    uint256 internal constant MAX_TRADE_NATIVE = 1 ether;
    uint256 internal constant MAX_DAILY_NATIVE = 5 ether;
    uint16 internal constant SELL_SLIPPAGE_BPS = 1000;

    function run() external {
        require(block.chainid == 31_337, "DeployTrenchLocal: anvil (chain id 31337) only");
        // ETH wei. 0 (the default) means no cap, which only anvil and testnets allow.
        uint256 betaCapNative = vm.envOr("TRENCH_BETA_CAP_NATIVE", uint256(0));
        _setCode(WETH, type(MockWETH).runtimeCode);
        _setCode(UNI_V3_FACTORY, type(MockUniV3Factory).runtimeCode);
        // The demo trades on V3 only, but the factory refuses to deploy without a PoolManager.
        _setCode(RobinhoodChain.V4_POOL_MANAGER, type(MockPoolManager).runtimeCode);

        vm.startBroadcast();
        (, address deployer,) = vm.readCallers();

        MockTrenchToken token = new MockTrenchToken();
        MockV3Pool pool = new MockV3Pool(address(token), WETH, FEE, SPACING, UNI_V3_FACTORY);
        MockUniV3Factory(UNI_V3_FACTORY).setPool(address(token), WETH, FEE, address(pool));
        MockWETH(payable(WETH)).deposit{value: 100 ether}();
        require(MockWETH(payable(WETH)).transfer(address(pool), 100 ether), "DeployTrenchLocal: seed failed");
        token.mint(address(pool), 100_000 ether);
        pool.syncPrice();

        VeltraTrenchFactory factory = new VeltraTrenchFactory(
            VeltraTrenchFactory.Config({
                defaultOperator: address(0),
                maxTradeNative: MAX_TRADE_NATIVE,
                maxDailyNative: MAX_DAILY_NATIVE,
                sellSlippageBps: SELL_SLIPPAGE_BPS,
                betaCapNative: betaCapNative
            }),
            new uint256[](0)
        );
        // The deployer is owner and operator here, for the demo only. A real vault uses a separate operator key.
        VeltraTrenchVault vault = VeltraTrenchVault(payable(factory.createVaultWithOperator(deployer)));
        (bool ok,) = address(vault).call{value: 10 ether}("");
        require(ok, "DeployTrenchLocal: deposit failed");

        PoolRoutes.Route memory r = PoolRoutes.Route({
            venue: PoolRoutes.Venue.UniV3,
            token: address(token),
            fee: FEE,
            tickSpacing: SPACING,
            hooks: address(0),
            native: false
        });
        uint256 tokens = vault.buy(r, 1 ether, 1, keccak256("local demo buy"));
        pool.syncPrice();
        uint256 floor = vault.sellFloor(r, tokens / 2);
        uint256 nativeBack = vault.sell(r, tokens / 2, floor, keccak256("local demo sell"));
        vm.stopBroadcast();

        console2.log("mock WETH        ", WETH);
        console2.log("mock V3 factory   ", UNI_V3_FACTORY);
        console2.log("mock token        ", address(token));
        console2.log("mock pool         ", address(pool));
        console2.log("trench factory    ", address(factory));
        console2.log("trench vault      ", address(vault));
        console2.log("demo buy, tokens  ", tokens);
        console2.log("demo sell, ETH   ", nativeBack);
    }

    /// @dev Writes `code` at `at` on the anvil node (anvil_setCode) and in this script's own simulation (vm.etch).
    function _setCode(address at, bytes memory code) internal {
        vm.etch(at, code);
        vm.rpc("anvil_setCode", string.concat("[\"", vm.toString(at), "\",\"", vm.toString(code), "\"]"));
    }
}
