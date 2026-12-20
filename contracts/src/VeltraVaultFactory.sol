// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Unaudited beta on Robinhood Chain with a $1,000 cap enforced here; every other mainnet is         #
// #  refused. The constructor reverts unless block.chainid is 31337 (anvil), 4663 (Robinhood Chain, cap at most     #
// #  $1,000) or a testnet id passed at deploy, and it always reverts on other well-known mainnet ids. This guard is #
// #  a safety net, not a security boundary: anyone can delete it from the source. Wider mainnet use needs an        #
// #  independent security audit first.                                                                              #
// ###################################################################################################################
//
// Deploys one VeltraVault per owner, and holds the beta cap and the token and adapter allow-lists.
// The admin model follows NorceVaultFactory, with a two-step admin transfer added.
// Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

import {IERC20Minimal} from "./IERC20Minimal.sol";
import {RobinhoodChain} from "./RobinhoodChain.sol";
import {VeltraVault, VELTRA_MAX_DAILY_LIMIT_USD, VELTRA_MAX_SLIPPAGE_BPS, VELTRA_MAX_TOKENS} from "./VeltraVault.sol";

/// @title VeltraVaultFactory
/// @notice Creates one VeltraVault per owner. Every vault copies the factory's token and adapter lists when it is
///         created. The lists are fixed for the factory's lifetime; deploy a new factory to change them.
///         The admin can only:
///         1. set `betaCapUsd`, the vault value above which operators stop buying; selling into the stable token
///            always works (it can only restrict operators);
///         2. set the operator that *new* vaults start with;
///         3. hand the admin role over in two steps.
///         The admin can never move funds, change an existing vault's lists, operator or limits, or block a withdraw.
contract VeltraVaultFactory {
    /// @notice One listed token. Exactly one price source:
    ///         - market feed: `feed` set, `maxStaleness` in (0, MAX_STALENESS], `fixedPriceUsd == 0`;
    ///         - fixed price: `feed == 0`, `maxStaleness == 0`, `fixedPriceUsd > 0` (18 decimals, e.g. 1e18 = $1).
    struct TokenInit {
        address token;
        address feed;
        uint32 maxStaleness;
        uint256 fixedPriceUsd;
    }

    struct Config {
        TokenInit stable;
        TokenInit[] tokens;
        address[] adapters;
        address defaultOperator;
        uint16 defaultSlippageBps;
        uint256 defaultDailyLimitUsd;
        uint256 betaCapUsd;
    }

    /// @notice Marker for tools and reviewers: the only mainnet this code deploys on is Robinhood Chain, as a capped
    ///         beta.
    bool public constant MAINNET_BETA_ONLY = true;
    uint256 public constant ANVIL_CHAIN_ID = 31_337;
    uint256 public constant CHAIN_ID = RobinhoodChain.ID;
    /// @notice On Robinhood Chain the beta cap may never exceed this (USD, 18 decimals).
    uint256 public constant BETA_MAX_CAP_USD = 1000e18;
    uint32 public constant MAX_STALENESS = 2 days;
    uint8 public constant MAX_DECIMALS = 36;

    address public admin;
    address public pendingAdmin;
    /// @notice Operator for vaults created from now on. Existing vaults keep theirs.
    address public defaultOperator;
    /// @notice USD value (18 decimals) above which a vault's operator cannot buy. 0 blocks every buy. Sales into the
    ///         stable token are never blocked.
    uint256 public betaCapUsd;

    uint16 public immutable defaultSlippageBps;
    uint256 public immutable defaultDailyLimitUsd;

    address[] internal _tokens; // stable first
    VeltraVault.TokenConfig[] internal _configs;
    address[] internal _adapters;
    mapping(address token => bool) public isListedToken;
    mapping(address adapter => bool) public isListedAdapter;

    mapping(address owner => address vault) public vaultOf;
    address[] public allVaults;

    event VaultCreated(address indexed owner, address indexed vault);
    event BetaCapSet(uint256 capUsd);
    event DefaultOperatorSet(address indexed operator);
    event AdminTransferStarted(address indexed from, address indexed to);
    event AdminTransferred(address indexed from, address indexed to);
    event TokenListed(address indexed token, address feed, uint32 maxStaleness, uint256 fixedPriceUsd);
    event AdapterListed(address indexed adapter);

    error MainnetDisabled(uint256 chainId);
    error CapAboveBeta(uint256 capUsd);
    error NotAdmin();
    error NotPendingAdmin();
    error AlreadyHasVault(address vault);
    error BadTokenConfig(address token);
    error BadAdapter(address adapter);

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    /// @param cfg Token list, adapters and defaults. The stable token is listed first.
    /// @param extraTestnetChainIds Testnet chain ids this deployment may run on, besides 31337 and Robinhood Chain
    ///        (4663). Known mainnet ids are rejected even when listed here, and listing 4663 does not lift its cap.
    constructor(Config memory cfg, uint256[] memory extraTestnetChainIds) {
        _requireAllowedChain(extraTestnetChainIds);
        _requireCapAllowed(cfg.betaCapUsd);

        if (cfg.tokens.length + 1 > VELTRA_MAX_TOKENS) revert VeltraVault.TooManyTokens();
        if (
            cfg.defaultSlippageBps == 0 || cfg.defaultSlippageBps > VELTRA_MAX_SLIPPAGE_BPS
                || cfg.defaultDailyLimitUsd > VELTRA_MAX_DAILY_LIMIT_USD
        ) revert VeltraVault.BadLimits();
        if (cfg.adapters.length == 0) revert BadAdapter(address(0));

        admin = msg.sender;
        defaultOperator = cfg.defaultOperator;
        betaCapUsd = cfg.betaCapUsd;
        defaultSlippageBps = cfg.defaultSlippageBps;
        defaultDailyLimitUsd = cfg.defaultDailyLimitUsd;

        _listToken(cfg.stable);
        for (uint256 i; i < cfg.tokens.length; ++i) {
            _listToken(cfg.tokens[i]);
        }
        for (uint256 i; i < cfg.adapters.length; ++i) {
            _listAdapter(cfg.adapters[i]);
        }

        emit AdminTransferred(address(0), msg.sender);
        emit BetaCapSet(cfg.betaCapUsd);
        emit DefaultOperatorSet(cfg.defaultOperator);
    }

    // ------------------------------------------------------------------------------------------------------- users

    /// @notice Creates the caller's vault, owned by the caller. One vault per address.
    function createVault() external returns (address vault) {
        return _create(defaultOperator);
    }

    /// @notice Creates the caller's vault with `operator_` as its operator, in one transaction. One vault per address.
    function createVaultWithOperator(address operator_) external returns (address vault) {
        return _create(operator_);
    }

    function _create(address operator_) private returns (address vault) {
        address existing = vaultOf[msg.sender];
        if (existing != address(0)) revert AlreadyHasVault(existing);
        vault = address(
            new VeltraVault(
                VeltraVault.Init({
                    owner: msg.sender,
                    operator: operator_,
                    tokens: _tokens,
                    configs: _configs,
                    adapters: _adapters,
                    maxSlippageBps: defaultSlippageBps,
                    dailyLimitUsd: defaultDailyLimitUsd
                })
            )
        );
        vaultOf[msg.sender] = vault;
        allVaults.push(vault);
        emit VaultCreated(msg.sender, vault);
    }

    // ------------------------------------------------------------------------------------------------------- admin

    function setBetaCap(uint256 capUsd) external onlyAdmin {
        _requireCapAllowed(capUsd);
        betaCapUsd = capUsd;
        emit BetaCapSet(capUsd);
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

    function tokens() external view returns (address[] memory) {
        return _tokens;
    }

    function tokenConfigs() external view returns (VeltraVault.TokenConfig[] memory) {
        return _configs;
    }

    function adapters() external view returns (address[] memory) {
        return _adapters;
    }

    function vaultCount() external view returns (uint256) {
        return allVaults.length;
    }

    /// @notice Well-known mainnet chain ids. Deployment always reverts on these. Robinhood Chain (4663) is not listed: it
    ///         is allowed separately, as a capped beta.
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

    /// @dev On Robinhood Chain the beta cap is hard-limited to BETA_MAX_CAP_USD, at deploy and in `setBetaCap`.
    function _requireCapAllowed(uint256 capUsd) internal view {
        if (block.chainid == CHAIN_ID && capUsd > BETA_MAX_CAP_USD) revert CapAboveBeta(capUsd);
    }

    function _listToken(TokenInit memory t) internal {
        if (t.token == address(0) || t.token.code.length == 0 || isListedToken[t.token]) {
            revert BadTokenConfig(t.token);
        }
        uint8 tokenDecimals = _readDecimals(t.token, t.token);
        uint8 feedDecimals;
        if (t.feed == address(0)) {
            if (t.fixedPriceUsd == 0 || t.maxStaleness != 0) revert BadTokenConfig(t.token);
        } else {
            if (t.fixedPriceUsd != 0 || t.maxStaleness == 0 || t.maxStaleness > MAX_STALENESS) {
                revert BadTokenConfig(t.token);
            }
            feedDecimals = _readDecimals(t.feed, t.token);
        }

        isListedToken[t.token] = true;
        _tokens.push(t.token);
        _configs.push(
            VeltraVault.TokenConfig({
                feed: t.feed,
                maxStaleness: t.maxStaleness,
                tokenDecimals: tokenDecimals,
                feedDecimals: feedDecimals,
                allowed: true,
                fixedPriceUsd: t.fixedPriceUsd
            })
        );
        emit TokenListed(t.token, t.feed, t.maxStaleness, t.fixedPriceUsd);
    }

    function _listAdapter(address adapter) internal {
        if (adapter == address(0) || adapter.code.length == 0 || isListedAdapter[adapter]) revert BadAdapter(adapter);
        isListedAdapter[adapter] = true;
        _adapters.push(adapter);
        emit AdapterListed(adapter);
    }

    /// @dev Reads `decimals()` from a token or a feed. Reverts with BadTokenConfig(token) if it fails or is too large.
    function _readDecimals(address target, address token) internal view returns (uint8 d) {
        if (target.code.length == 0) revert BadTokenConfig(token);
        try IERC20Minimal(target).decimals() returns (uint8 value) {
            d = value;
        } catch {
            revert BadTokenConfig(token);
        }
        if (d > MAX_DECIMALS) revert BadTokenConfig(token);
    }
}
