// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Unaudited beta on Robinhood Chain with a 1,000 stable-unit cap enforced here; every other mainnet #
// #  is refused. The constructor reverts unless block.chainid is 31337 (anvil), 4663 (Robinhood Chain, cap at most  #
// #  1,000e6 raw stable units) or a testnet id passed at deploy, and it always reverts on other well-known mainnet  #
// #  ids. This guard is a safety net, not a security boundary: anyone can delete it from the source. Wider mainnet  #
// #  use needs an independent security audit first.                                                                 #
// ###################################################################################################################
//
// Deploys one VeltraLPVault per owner on one pinned pool, and holds the beta cap the vaults read. The admin model
// follows VeltraVaultFactory (two-step admin), which follows NorceVaultFactory.
// Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

import {RobinhoodChain} from "../RobinhoodChain.sol";
import {IClPool} from "./IClPool.sol";
import {VeltraLPVault} from "./VeltraLPVault.sol";

/// @title VeltraLPVaultFactory
/// @notice Creates one VeltraLPVault per owner, all on the same pool. The pool, the tokens and the TWAP window are
///         fixed for the factory's lifetime; deploy a new factory to change them. The admin can only:
///         1. set `betaCapStable`, the value above which a deposit or any rebalance reverts (the vaults read
///            it live; it can only restrict);
///         2. set the operator that *new* vaults start with;
///         3. hand the admin role over in two steps.
///         The admin can never move funds, change an existing vault's params or operator, or block an exit or a
///         withdraw.
contract VeltraLPVaultFactory {
    /// @param pool The one pool every vault trades in (token order and tick spacing are read from it by the vault).
    /// @param wrappedNative The pool's wrapped gas token (WETH); deposits wrap `msg.value` when it is a pool token.
    /// @param stable The valuation token: must be the pool's token0 or token1.
    /// @param defaultOperator The keeper that new vaults start with (may be zero).
    /// @param betaCapStable The most a vault may be worth, in raw units of `stable`.
    /// @param twapWindow Seconds of TWAP the vaults value with, at least `MIN_TWAP_WINDOW`.
    /// @param extraTestnetChainIds Testnet chain ids this deployment may run on, besides 31337 and Robinhood Chain
    ///        (4663). Known mainnet ids are rejected even when listed here, and listing 4663 does not lift its cap.
    struct Config {
        address pool;
        address wrappedNative;
        address stable;
        address defaultOperator;
        uint256 betaCapStable;
        uint32 twapWindow;
        uint256[] extraTestnetChainIds;
    }

    /// @notice Marker for tools and reviewers: the only mainnet this code deploys on is Robinhood Chain, as a capped
    ///         beta.
    bool public constant MAINNET_BETA_ONLY = true;
    uint256 public constant ANVIL_CHAIN_ID = 31_337;
    uint256 public constant CHAIN_ID = RobinhoodChain.ID;
    /// @notice On Robinhood Chain the beta cap may never exceed this, in raw stable units (1,000 USDG: 6 decimals).
    uint256 public constant BETA_MAX_CAP_STABLE = 1000e6;
    /// @notice The shortest TWAP window a factory accepts (a shorter one is too easy to move).
    uint32 public constant MIN_TWAP_WINDOW = 300;

    address public admin;
    address public pendingAdmin;
    /// @notice Operator for vaults created from now on. Existing vaults keep theirs.
    address public defaultOperator;
    /// @notice The vaults' value cap in raw stable units, read live by every vault. 0 blocks every non-empty vault.
    uint256 public betaCapStable;

    address public immutable pool;
    address public immutable wrappedNative;
    address public immutable stable;
    uint32 public immutable twapWindow;

    mapping(address owner => address vault) public vaultOf;
    address[] internal _vaults;

    event VaultCreated(address indexed owner, address indexed vault, VeltraLPVault.Params params);
    event BetaCapSet(uint256 capStable);
    event DefaultOperatorSet(address indexed operator);
    event AdminTransferStarted(address indexed from, address indexed to);
    event AdminTransferred(address indexed from, address indexed to);

    error MainnetDisabled(uint256 chainId);
    error CapAboveBeta(uint256 capStable);
    error NotAdmin();
    error NotPendingAdmin();
    error AlreadyHasVault(address vault);
    error BadConfig();
    error StableNotInPool(address stable);
    error OracleUnavailable(address pool);

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    constructor(Config memory cfg) {
        _requireAllowedChain(cfg.extraTestnetChainIds);
        _requireCapAllowed(cfg.betaCapStable);

        if (
            cfg.pool.code.length == 0 || cfg.wrappedNative.code.length == 0 || cfg.stable.code.length == 0
                || cfg.twapWindow < MIN_TWAP_WINDOW
        ) revert BadConfig();
        IClPool p = IClPool(cfg.pool);
        if (cfg.stable != p.token0() && cfg.stable != p.token1()) revert StableNotInPool(cfg.stable);
        // The pool must keep an observation old enough for the window, or every vault valuation would revert.
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = cfg.twapWindow;
        try p.observe(secondsAgos) returns (int56[] memory cumulatives, uint160[] memory) {
            if (cumulatives.length != 2) revert OracleUnavailable(cfg.pool);
        } catch {
            revert OracleUnavailable(cfg.pool);
        }

        admin = msg.sender;
        defaultOperator = cfg.defaultOperator;
        betaCapStable = cfg.betaCapStable;
        pool = cfg.pool;
        wrappedNative = cfg.wrappedNative;
        stable = cfg.stable;
        twapWindow = cfg.twapWindow;

        emit AdminTransferred(address(0), msg.sender);
        emit BetaCapSet(cfg.betaCapStable);
        emit DefaultOperatorSet(cfg.defaultOperator);
    }

    // ------------------------------------------------------------------------------------------------------- users

    /// @notice Creates the caller's vault, owned by the caller, with the factory's default operator. One vault per
    ///         address. `p` is checked by the vault (`BadParams`).
    function createVault(VeltraLPVault.Params calldata p) external returns (address vault) {
        address existing = vaultOf[msg.sender];
        if (existing != address(0)) revert AlreadyHasVault(existing);
        vault = address(
            new VeltraLPVault(msg.sender, defaultOperator, IClPool(pool), wrappedNative, stable, twapWindow, p)
        );
        vaultOf[msg.sender] = vault;
        _vaults.push(vault);
        emit VaultCreated(msg.sender, vault, p);
    }

    // ------------------------------------------------------------------------------------------------------- admin

    function setBetaCap(uint256 capStable) external onlyAdmin {
        _requireCapAllowed(capStable);
        betaCapStable = capStable;
        emit BetaCapSet(capStable);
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

    function vaultCount() external view returns (uint256) {
        return _vaults.length;
    }

    /// @notice Up to `count` vaults from index `start`, in creation order (fewer at the end; none past it).
    function vaults(uint256 start, uint256 count) external view returns (address[] memory page) {
        uint256 total = _vaults.length;
        if (start >= total) return new address[](0);
        uint256 end = total - start < count ? total : start + count;
        page = new address[](end - start);
        for (uint256 i; i < page.length; ++i) {
            page[i] = _vaults[start + i];
        }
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

    /// @dev On Robinhood Chain the beta cap is hard-limited to BETA_MAX_CAP_STABLE, at deploy and in `setBetaCap`.
    function _requireCapAllowed(uint256 capStable) internal view {
        if (block.chainid == CHAIN_ID && capStable > BETA_MAX_CAP_STABLE) {
            revert CapAboveBeta(capStable);
        }
    }
}
