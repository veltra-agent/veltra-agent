// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Unaudited beta on Robinhood Chain with an ETH cap enforced here; every other mainnet is refused.  #
// #  The constructor reverts unless block.chainid is 31337 (anvil), 4663 (Robinhood Chain, only with a cap worth at #
// #  most $1,000 at the Chainlink price) or a testnet id passed at deploy, and it always reverts on other           #
// #  well-known mainnet ids. This guard is a safety net, not a security boundary. Slither and a mainnet-fork test   #
// #  are required before any deploy. Wider use needs an independent audit.                                          #
// ###################################################################################################################
//
// Deploys one VeltraTrenchVault per owner. The admin model follows Norce's NorceTrenchFactory (two-step admin
// transfer), with the admin always the deployer.
// Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

import {IPriceFeed} from "../IPriceFeed.sol";
import {RobinhoodChain} from "../RobinhoodChain.sol";
import {VeltraTrenchVault, trenchLimitsValid} from "./VeltraTrenchVault.sol";

/// @title VeltraTrenchVaultDeployer
/// @notice Holds the vault's creation code so the factory stays far below the 24,576-byte contract limit (the vault's
///         creation code alone is most of that). Created by the factory in its constructor; only that factory can
///         use it, and every vault it creates names that factory as its `factory`.
contract VeltraTrenchVaultDeployer {
    address public immutable factory;

    error NotFactory();

    constructor() {
        factory = msg.sender;
    }

    function deploy(address owner_, address operator_, uint256 maxTradeNative_, uint256 maxDailyNative_, uint16 bps_)
        external
        returns (address)
    {
        if (msg.sender != factory) revert NotFactory();
        return address(new VeltraTrenchVault(factory, owner_, operator_, maxTradeNative_, maxDailyNative_, bps_));
    }
}

/// @title VeltraTrenchFactory
/// @notice Creates one VeltraTrenchVault per owner, with this factory's default limits. The vault's owner can change
///         its limits, operator and hooks afterwards; the factory cannot. The admin can only:
///         1. set `betaCapNative`, the most ETH (at cost) a vault may take in by deposit. On Robinhood Chain it can
///            never be set to zero (no cap), nor raised to more than $1,000 worth; it can only restrict deposits;
///         2. set the operator that *new* vaults start with (`createVault`);
///         3. hand the admin role over in two steps.
///         The admin can never move funds, change an existing vault's limits or operator, or block a withdraw.
///         Owners should create their vault with `createVaultWithOperator`, naming their own operator: the admin can
///         change `defaultOperator` at any time, also just before a `createVault` lands (front-running it).
/// @dev The beta cap is an amount of ETH. On Robinhood Chain the factory converts it with the Chainlink ETH/USD feed at
///      deploy and in `setBetaCap`, and refuses one worth more than $1,000. Between those moments its USD worth drifts
///      with ETH: the admin lowers it if ETH rises. While the feed gives no usable price, nothing can be deployed and
///      the cap can only be lowered; deposits, trades and withdrawals do not read the feed.
contract VeltraTrenchFactory {
    /// @notice Constructor input.
    /// @param defaultOperator Operator for `createVault`; may be zero (owners then name theirs with
    ///        `createVaultWithOperator`).
    /// @param maxTradeNative New vaults' per-trade ETH limit (wei).
    /// @param maxDailyNative New vaults' rolling 24 h ETH limit for buys plus LP opens (wei).
    /// @param sellSlippageBps New vaults' sell floor slippage, 1 to 3,000 bps.
    /// @param betaCapNative The deposit cap in ETH wei (see `betaCapNative`). On Robinhood Chain above 0 and worth at
    ///        most $1,000; elsewhere 0 means no cap.
    struct Config {
        address defaultOperator;
        uint256 maxTradeNative;
        uint256 maxDailyNative;
        uint16 sellSlippageBps;
        uint256 betaCapNative;
    }

    uint256 public constant ANVIL_CHAIN_ID = 31_337;
    uint256 public constant CHAIN_ID = RobinhoodChain.ID;
    /// @notice On Robinhood Chain the beta cap may never be raised to more than this, in 18-decimal USD. While the feed
    ///         has no usable price, the cap can only be lowered, and its worth is not checked.
    uint256 public constant BETA_MAX_CAP_USD = 1000e18;
    /// @dev Decimals of the Chainlink feed's answer. A feed that reports another number is refused.
    uint256 private constant _FEED_DECIMALS = 8;

    address public admin;
    address public pendingAdmin;
    /// @notice Operator for vaults created with `createVault` from now on. Existing vaults keep theirs.
    address public defaultOperator;
    /// @notice The most ETH (wei, at cost: held plus open LP positions) a vault may reach by deposit. Every vault
    ///         reads it live. 0 means no cap, which is refused on Robinhood Chain (see `capUsd` for its USD worth).
    uint256 public betaCapNative;

    /// @notice The contract that creates the vaults for this factory.
    VeltraTrenchVaultDeployer public immutable deployer;
    uint256 public immutable defaultMaxTradeNative;
    uint256 public immutable defaultMaxDailyNative;
    uint16 public immutable defaultSellSlippageBps;

    mapping(address owner => address vault) public vaultOf;
    address[] public allVaults;

    event VaultCreated(address indexed owner, address indexed vault, address operator);
    event DefaultOperatorSet(address indexed operator);
    event BetaCapSet(uint256 capNative);
    event AdminTransferStarted(address indexed from, address indexed to);
    event AdminTransferred(address indexed from, address indexed to);

    error MainnetDisabled(uint256 chainId);
    error CapRequired();
    /// @notice The cap is worth `capUsd` (18 decimals) at the feed's price, above `BETA_MAX_CAP_USD`.
    error CapAboveBeta(uint256 capUsd);
    /// @notice The Chainlink ETH/USD feed is missing, or its answer is not a recent, positive price.
    error BadFeed();
    /// @notice A contract the vaults are compiled to use does not exist on this chain.
    error NoCode(address target);
    error NotAdmin();
    error NotPendingAdmin();
    error AlreadyHasVault(address vault);

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    /// @param cfg Default limits, default operator and beta cap (see `Config`).
    /// @param extraTestnetChainIds Testnet chain ids this deployment may run on, besides 31337 and 4663. Known mainnet
    ///        ids are rejected even when listed here, and listing 4663 changes nothing: the cap applies there.
    constructor(Config memory cfg, uint256[] memory extraTestnetChainIds) {
        _requireAllowedChain(extraTestnetChainIds);
        _requireCode(RobinhoodChain.WETH);
        _requireCode(RobinhoodChain.V3_FACTORY);
        _requireCode(RobinhoodChain.V4_POOL_MANAGER);
        _requireCapAllowed(cfg.betaCapNative, 0); // no cap in force yet, so this always needs a usable price
        if (!trenchLimitsValid(cfg.maxTradeNative, cfg.maxDailyNative, cfg.sellSlippageBps)) {
            revert VeltraTrenchVault.BadLimits();
        }

        admin = msg.sender;
        deployer = new VeltraTrenchVaultDeployer();
        defaultOperator = cfg.defaultOperator;
        betaCapNative = cfg.betaCapNative;
        defaultMaxTradeNative = cfg.maxTradeNative;
        defaultMaxDailyNative = cfg.maxDailyNative;
        defaultSellSlippageBps = cfg.sellSlippageBps;

        emit AdminTransferred(address(0), msg.sender);
        emit DefaultOperatorSet(cfg.defaultOperator);
        emit BetaCapSet(cfg.betaCapNative);
    }

    // ------------------------------------------------------------------------------------------------------- users

    /// @notice Creates the caller's vault, owned by the caller, with `defaultOperator`. One vault per address.
    ///         Prefer `createVaultWithOperator`: the admin can change `defaultOperator` right before this call lands.
    function createVault() external returns (address vault) {
        return _create(defaultOperator);
    }

    /// @notice Creates the caller's vault with `operator_` as its operator. One vault per address.
    function createVaultWithOperator(address operator_) external returns (address vault) {
        return _create(operator_);
    }

    function _create(address operator_) private returns (address vault) {
        address existing = vaultOf[msg.sender];
        if (existing != address(0)) revert AlreadyHasVault(existing);
        vault = deployer.deploy(
            msg.sender, operator_, defaultMaxTradeNative, defaultMaxDailyNative, defaultSellSlippageBps
        );
        vaultOf[msg.sender] = vault;
        allVaults.push(vault);
        emit VaultCreated(msg.sender, vault, operator_);
    }

    // ------------------------------------------------------------------------------------------------------- admin

    /// @notice Sets the deposit cap for every vault, live. On Robinhood Chain it must stay above zero and be worth at
    ///         most $1,000 at the feed's price now. While the feed has no usable price, only a cap below the one in
    ///         force is accepted, so the admin can always slow deposits down. Lowering it only refuses new deposits; it
    ///         never touches funds or blocks a withdraw.
    /// @dev An admin could make a good feed look unusable, by sending so little gas that the feed call fails. That is
    ///      harmless: the cap can then only go down, and a lower cap never lets in more than the one in force did.
    function setBetaCap(uint256 capNative) external onlyAdmin {
        _requireCapAllowed(capNative, betaCapNative);
        betaCapNative = capNative;
        emit BetaCapSet(capNative);
    }

    function setDefaultOperator(address operator) external onlyAdmin {
        defaultOperator = operator;
        emit DefaultOperatorSet(operator);
    }

    /// @notice Step 1 of 2. `address(0)` cancels a pending transfer.
    function transferAdmin(address to) external onlyAdmin {
        pendingAdmin = to;
        emit AdminTransferStarted(admin, to);
    }

    /// @notice Step 2 of 2, called by the new admin.
    function acceptAdmin() external {
        if (msg.sender != pendingAdmin) revert NotPendingAdmin();
        emit AdminTransferred(admin, msg.sender);
        admin = msg.sender;
        pendingAdmin = address(0);
    }

    // ------------------------------------------------------------------------------------------------------- views

    /// @notice What `capNative` wei of ETH is worth at the Chainlink ETH/USD price now: USD with 18 decimals, rounded
    ///         up. Reverts with `BadFeed` when the feed has no usable price, as on every chain but Robinhood Chain.
    function capUsd(uint256 capNative) external view returns (uint256) {
        uint256 price = _ethUsd();
        if (price == 0) revert BadFeed();
        return _toUsd(capNative, price);
    }

    function vaultCount() external view returns (uint256) {
        return allVaults.length;
    }

    /// @notice Well-known mainnet chain ids. Deployment always reverts on these. Robinhood Chain (4663) is not listed:
    ///         it is allowed separately, with the cap, because the official pools the vault trades in are there. Same
    ///         list as VeltraVaultFactory.
    /// @dev Not exhaustive. The primary guard is the allow-list (31337, 4663 plus ids passed at deploy).
    function isKnownMainnet(uint256 chainId) public pure returns (bool) {
        return chainId == 1 // Ethereum
            || chainId == 10 // OP Mainnet
            || chainId == 25 // Cronos
            || chainId == 56 // BNB Smart Chain
            || chainId == 100 // Gnosis
            || chainId == 130 // Unichain
            || chainId == 137 // Polygon PoS
            || chainId == 146 // Sonic
            || chainId == 250 // Fantom
            || chainId == 324 // zkSync Era
            || chainId == 480 // World Chain
            || chainId == 999 // HyperEVM
            || chainId == 1088 // Metis
            || chainId == 1101 // Polygon zkEVM
            || chainId == 1284 // Moonbeam
            || chainId == 5000 // Mantle
            || chainId == 8453 // Base
            || chainId == 34_443 // Mode
            || chainId == 42_161 // Arbitrum One
            || chainId == 42_170 // Arbitrum Nova
            || chainId == 42_220 // Celo
            || chainId == 43_114 // Avalanche C-Chain
            || chainId == 59_144 // Linea
            || chainId == 80_094 // Berachain
            || chainId == 81_457 // Blast
            || chainId == 99_901 // Elysium
            || chainId == 534_352 // Scroll
            || chainId == 7_777_777; // Zora
    }

    // ---------------------------------------------------------------------------------------------------- internal

    /// @dev Chain guard. Allowed: 31337, Robinhood Chain (4663), or an id in `extraTestnetChainIds`. Never another
    ///      mainnet.
    function _requireAllowedChain(uint256[] memory extraTestnetChainIds) internal view {
        for (uint256 i; i < extraTestnetChainIds.length; ++i) {
            if (isKnownMainnet(extraTestnetChainIds[i])) revert MainnetDisabled(extraTestnetChainIds[i]);
        }
        uint256 id = block.chainid;
        if (id == ANVIL_CHAIN_ID || id == CHAIN_ID) return;
        for (uint256 i; i < extraTestnetChainIds.length; ++i) {
            if (extraTestnetChainIds[i] == id) return;
        }
        revert MainnetDisabled(id);
    }

    function _requireCode(address target) private view {
        if (target.code.length == 0) revert NoCode(target);
    }

    /// @dev On Robinhood Chain the beta cap is required (> 0) and worth at most `BETA_MAX_CAP_USD`, at deploy and in
    ///      `setBetaCap`. Without a usable price it must be below `current`, the cap in force (0 at deploy, so nothing
    ///      is). Elsewhere any cap is allowed, and 0 means no cap.
    function _requireCapAllowed(uint256 capNative, uint256 current) internal view {
        if (block.chainid != CHAIN_ID) return;
        if (capNative == 0) revert CapRequired();
        uint256 price = _ethUsd();
        if (price == 0) {
            if (capNative < current) return;
            revert BadFeed();
        }
        uint256 usd = _toUsd(capNative, price);
        if (usd > BETA_MAX_CAP_USD) revert CapAboveBeta(usd);
    }

    /// @dev 18-decimal USD, rounded up, for a price from `_ethUsd`.
    function _toUsd(uint256 capNative, uint256 price) private pure returns (uint256) {
        uint256 scale = 10 ** _FEED_DECIMALS;
        return (capNative * price + scale - 1) / scale;
    }

    /// @dev USD per ETH with `_FEED_DECIMALS` decimals, or 0 when the feed has no usable price. Low-level calls, so that
    ///      a feed that is missing, reverts or returns something else gives 0 too. An answer from the current second is
    ///      fine: unlike a pool price, nobody can move Chainlink's in the same transaction.
    function _ethUsd() private view returns (uint256) {
        address feed = RobinhoodChain.CHAINLINK_ETH_USD;
        (bool ok, bytes memory ret) = feed.staticcall(abi.encodeCall(IPriceFeed.decimals, ()));
        if (!ok || ret.length < 32 || abi.decode(ret, (uint256)) != _FEED_DECIMALS) return 0;
        (ok, ret) = feed.staticcall(abi.encodeCall(IPriceFeed.latestRoundData, ()));
        if (!ok || ret.length < 160) return 0;
        (, int256 answer,, uint256 updatedAt,) = abi.decode(ret, (uint256, int256, uint256, uint256, uint256));
        if (answer <= 0 || updatedAt == 0 || updatedAt > block.timestamp) return 0;
        if (block.timestamp - updatedAt > RobinhoodChain.CHAINLINK_MAX_AGE) return 0;
        // casting to 'uint256' is safe because answer is positive
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(answer);
    }
}
