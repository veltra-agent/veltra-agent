// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Unaudited beta on Robinhood Chain with a $1,000 cap enforced by the factory; every other          #
// #  mainnet is refused. Do not use more than you can lose. Wider use needs an independent security audit.          #
// ###################################################################################################################
//
// Veltra per-owner trading vault. The roles, the swap checks and the event and error names follow NorceVault, so the
// Veltra keeper has functional parity with it. The code is Veltra's own and fixes three NorceVault findings
// (README.md, "Fixes").
// Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

import {IERC20Minimal} from "./IERC20Minimal.sol";
import {IPriceFeed} from "./IPriceFeed.sol";
import {ISwapAdapter} from "./ISwapAdapter.sol";
import {ReentrancyGuard} from "./ReentrancyGuard.sol";
import {SafeTokenLib} from "./SafeTokenLib.sol";

/// @dev Limits shared with VeltraVaultFactory (file-level so the factory can import them).
uint16 constant VELTRA_MAX_SLIPPAGE_BPS = 500;
uint256 constant VELTRA_MAX_TOKENS = 20;
uint256 constant VELTRA_MAX_DAILY_LIMIT_USD = 1e30;

/// @notice What the vault reads from the factory that created it.
interface IBetaCapSource {
    function betaCapUsd() external view returns (uint256);
}

/// @title VeltraVault
/// @notice One vault per owner. The owner can always withdraw any token, even while paused. The operator (the agent
///         keeper) can only `swap` between the stable token and one listed token, through a listed adapter, inside
///         these limits:
///         - the output must be at least the oracle fair value minus `maxSlippageBps` (the operator can only raise
///           this floor);
///         - the USD value bought (stable token in) in any 24 h period is at most `dailyLimitUsd` (hourly buckets, see
///           below). A sale into the stable token does not count toward it, so an exit is never blocked;
///         - before a buy (stable token in), the vault must be worth no more than the factory's `betaCapUsd`. A sale
///           into the stable token has no cap check: it lowers the exposure, so an exit works above the cap too.
///         The owner can pause the operator, replace it, change the limits, and disable tokens and adapters (one-way).
///         The owner can never add a token or an adapter.
/// @dev USD amounts and prices use 18 decimals throughout.
contract VeltraVault is ReentrancyGuard {
    using SafeTokenLib for address;

    // ------------------------------------------------------------------------------------------------------- types

    /// @notice How the vault prices and trades one token. Copied from the factory when the vault is created.
    /// @dev Exactly one price source is set:
    ///      - market feed: `feed != 0`, `maxStaleness > 0`, `fixedPriceUsd == 0`;
    ///      - fixed price: `feed == 0`, `fixedPriceUsd > 0`. No feed is ever read for it.
    struct TokenConfig {
        address feed;
        uint32 maxStaleness;
        uint8 tokenDecimals;
        uint8 feedDecimals;
        bool allowed;
        uint256 fixedPriceUsd;
    }

    /// @notice Constructor input. `tokens[0]` is the stable token; `configs[i]` belongs to `tokens[i]`.
    struct Init {
        address owner;
        address operator;
        address[] tokens;
        TokenConfig[] configs;
        address[] adapters;
        uint16 maxSlippageBps;
        uint256 dailyLimitUsd;
    }

    /// @notice USD bought in one clock hour. `index` is `block.timestamp / BUCKET_SECONDS`.
    struct SpendBucket {
        uint64 index;
        uint192 usd;
    }

    // --------------------------------------------------------------------------------------------------- constants

    uint16 public constant MAX_SLIPPAGE_BPS = VELTRA_MAX_SLIPPAGE_BPS;
    /// @notice Includes the stable token. Bounds the loop in `totalValueUsd`.
    uint256 public constant MAX_TOKENS = VELTRA_MAX_TOKENS;
    /// @notice $1 trillion. Keeps every bucket total far below `type(uint192).max`.
    uint256 public constant MAX_DAILY_LIMIT_USD = VELTRA_MAX_DAILY_LIMIT_USD;
    uint256 public constant BUCKET_SECONDS = 1 hours;
    /// @notice The current hour plus the 24 before it. A spend counts against the limit for at least 24 h and at
    ///         most 25 h, so no 24 h period can ever see more than `dailyLimitUsd` (see `spentInWindowUsd`).
    uint256 public constant WINDOW_BUCKETS = 25;
    uint256 private constant _BPS = 10_000;

    // ------------------------------------------------------------------------------------------------------- state

    address public immutable owner;
    /// @notice The factory that created this vault. It supplies the beta cap.
    address public immutable factory;
    /// @notice Every swap has the stable token on exactly one side.
    address public immutable stable;

    address public operator;
    bool public paused;
    uint16 public maxSlippageBps;
    uint256 public dailyLimitUsd;

    SpendBucket[WINDOW_BUCKETS] internal _buckets;
    mapping(address token => TokenConfig) internal _config;
    address[] internal _tokens;
    mapping(address adapter => bool) public adapterAllowed;
    address[] internal _adapters;

    // ------------------------------------------------------------------------------------------------------ events

    event OperatorSet(address indexed operator);
    event PausedSet(bool paused);
    event LimitsSet(uint16 maxSlippageBps, uint256 dailyLimitUsd);
    event TokenDisabled(address indexed token);
    event AdapterDisabled(address indexed adapter);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event Swapped(
        address indexed tokenIn,
        address indexed tokenOut,
        address adapter,
        uint256 amountIn,
        uint256 amountOut,
        uint256 valueUsd,
        bytes32 indexed reasonHash
    );

    // ------------------------------------------------------------------------------------------------------ errors

    error NotOwner();
    error NotOperator();
    error IsPaused();
    error TokenNotAllowed(address token);
    error AdapterNotAllowed(address adapter);
    error PairNotAllowed(address tokenIn, address tokenOut);
    error ZeroAmount();
    error ZeroAddress();
    error MissingReason();
    error BadLimits();
    error BadConfig();
    error TooManyTokens();
    error BadOraclePrice(address token);
    error UntrustedOracleTimestamp(address token, uint256 updatedAt);
    error StaleOraclePrice(address token, uint256 updatedAt);
    error DailyLimitExceeded(uint256 requestedUsd, uint256 remainingUsd);
    error AboveBetaCap(uint256 valueUsd, uint256 capUsd);
    error InsufficientOutput(uint256 received, uint256 minimum);
    error BadBalanceChange();

    // --------------------------------------------------------------------------------------------------- modifiers

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        if (paused) revert IsPaused();
        _;
    }

    // ------------------------------------------------------------------------------------------------- constructor

    /// @dev Normally called by VeltraVaultFactory, which validates prices, decimals and the chain id first. The checks
    ///      here are structural only.
    constructor(Init memory init) {
        if (init.owner == address(0)) revert ZeroAddress();
        uint256 n = init.tokens.length;
        if (n > MAX_TOKENS) revert TooManyTokens();
        if (n == 0 || n != init.configs.length || init.adapters.length == 0) revert BadConfig();

        owner = init.owner;
        factory = msg.sender;
        stable = init.tokens[0];

        for (uint256 i; i < n; ++i) {
            address token = init.tokens[i];
            TokenConfig memory c = init.configs[i];
            if (token == address(0) || _config[token].allowed) revert BadConfig();
            // Exactly one price source: a market feed or a fixed price.
            if ((c.feed == address(0)) == (c.fixedPriceUsd == 0)) revert BadConfig();
            c.allowed = true;
            _config[token] = c;
            _tokens.push(token);
        }
        for (uint256 i; i < init.adapters.length; ++i) {
            address adapter = init.adapters[i];
            if (adapter == address(0) || adapterAllowed[adapter]) revert BadConfig();
            adapterAllowed[adapter] = true;
            _adapters.push(adapter);
        }

        operator = init.operator;
        _setLimits(init.maxSlippageBps, init.dailyLimitUsd);
        emit OperatorSet(init.operator);
    }

    // ------------------------------------------------------------------------------------------------------- owner

    /// @notice Sets the agent keeper. `address(0)` removes it.
    function setOperator(address operator_) external nonReentrant onlyOwner {
        operator = operator_;
        emit OperatorSet(operator_);
    }

    /// @notice Pauses or resumes the operator. Withdrawals are never paused.
    function setPaused(bool paused_) external nonReentrant onlyOwner {
        paused = paused_;
        emit PausedSet(paused_);
    }

    /// @param maxSlippageBps_ 1 to 500.
    /// @param dailyLimitUsd_ 18 decimals, at most `MAX_DAILY_LIMIT_USD`. 0 stops buys, not sales.
    function setLimits(uint16 maxSlippageBps_, uint256 dailyLimitUsd_) external nonReentrant onlyOwner {
        _setLimits(maxSlippageBps_, dailyLimitUsd_);
    }

    /// @notice Stops the operator from trading `token`. One-way. The stable token cannot be disabled; pause instead.
    function disableToken(address token) external nonReentrant onlyOwner {
        if (token == stable || !_config[token].allowed) revert TokenNotAllowed(token);
        _config[token].allowed = false;
        emit TokenDisabled(token);
    }

    /// @notice Stops the operator from using `adapter`. One-way.
    function disableAdapter(address adapter) external nonReentrant onlyOwner {
        if (!adapterAllowed[adapter]) revert AdapterNotAllowed(adapter);
        adapterAllowed[adapter] = false;
        emit AdapterDisabled(adapter);
    }

    /// @notice Sends any ERC-20 held by the vault to `to`. Works at any time, also while paused, and needs no price.
    function withdraw(address token, uint256 amount, address to) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        token.safeTransfer(to, amount);
        emit Withdrawn(token, to, amount);
    }

    // ---------------------------------------------------------------------------------------------------- operator

    /// @notice Swaps `amountIn` of `tokenIn` for `tokenOut` through `adapter`. Exactly one side must be `stable`.
    ///         Reverts `AboveBetaCap` and `DailyLimitExceeded` only on a buy (`tokenIn == stable`); every other check
    ///         applies to sales too.
    /// @param minOutFromOperator The operator's own floor, from a fresh quote. The vault uses the higher of this and
    ///        its oracle floor, so the operator can only make the swap stricter.
    /// @param reasonHash keccak256 of the decision-log entry that explains this trade. Must not be zero.
    /// @return amountOut The amount of `tokenOut` the vault actually received, measured from its balance.
    function swap(
        address adapter,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minOutFromOperator,
        bytes32 reasonHash
    ) external nonReentrant onlyOperator returns (uint256 amountOut) {
        if (reasonHash == bytes32(0)) revert MissingReason();
        if (amountIn == 0) revert ZeroAmount();
        if (!adapterAllowed[adapter]) revert AdapterNotAllowed(adapter);
        // Exactly one side is the stable token (this also rejects tokenIn == tokenOut).
        if ((tokenIn == stable) == (tokenOut == stable)) revert PairNotAllowed(tokenIn, tokenOut);
        TokenConfig memory cIn = _config[tokenIn];
        TokenConfig memory cOut = _config[tokenOut];
        if (!cIn.allowed) revert TokenNotAllowed(tokenIn);
        if (!cOut.allowed) revert TokenNotAllowed(tokenOut);

        // A sale lowers the exposure. With the cap or daily limit on it, a small gift, a rising price, or an earlier
        // buy would block an exit.
        bool buying = tokenIn == stable;
        if (buying) _checkBetaCap();

        uint256 valueUsd = _usdValue(amountIn, _price(tokenIn, cIn), cIn.tokenDecimals);
        if (valueUsd == 0) revert ZeroAmount();
        if (buying) _consumeDaily(valueUsd);

        uint256 minOut = _oracleMinOut(valueUsd, _price(tokenOut, cOut), cOut.tokenDecimals);
        if (minOutFromOperator > minOut) minOut = minOutFromOperator;

        amountOut = _executeSwap(adapter, tokenIn, tokenOut, amountIn, minOut);
        emit Swapped(tokenIn, tokenOut, adapter, amountIn, amountOut, valueUsd, reasonHash);
    }

    // ------------------------------------------------------------------------------------------------------- views

    /// @notice Listed tokens, stable first. Disabled tokens stay in the list.
    function tokens() external view returns (address[] memory) {
        return _tokens;
    }

    /// @notice Listed adapters. Disabled adapters stay in the list; see `adapterAllowed`.
    function adapters() external view returns (address[] memory) {
        return _adapters;
    }

    function tokenConfig(address token) external view returns (TokenConfig memory) {
        return _config[token];
    }

    /// @notice USD price (18 decimals) of one whole `token`, with every oracle check applied.
    function priceUsd(address token) external view returns (uint256) {
        TokenConfig memory c = _config[token];
        if (c.feed == address(0) && c.fixedPriceUsd == 0) revert TokenNotAllowed(token);
        return _price(token, c);
    }

    /// @notice USD value of all listed tokens the vault holds, disabled ones included.
    /// @dev Fails closed (fix c): if any listed token with a non-zero balance cannot be priced, this reverts with that
    ///      token's oracle error instead of skipping it. Every buy calls it for the beta-cap check, so one broken feed
    ///      on a held token stops the operator's buys until the feed recovers or the owner withdraws that token. A sale
    ///      does not call it; it needs only the prices of its own two tokens.
    ///      Unlisted tokens sent to the vault are not counted: the operator cannot trade them.
    function totalValueUsd() public view returns (uint256 total) {
        uint256 n = _tokens.length;
        for (uint256 i; i < n; ++i) {
            address token = _tokens[i];
            uint256 balance = _balanceOf(token);
            if (balance == 0) continue;
            TokenConfig memory c = _config[token];
            total += _usdValue(balance, _price(token, c), c.tokenDecimals);
        }
    }

    /// @notice USD bought in the current clock hour and the 24 hours before it.
    /// @dev Rolling window with hourly buckets (fix a). A spend made in hour `h` counts until hour `h + 25` begins:
    ///      at least 24 h and at most 25 h after it happened. So for ANY 24 h period, the total bought is at most
    ///      `dailyLimitUsd`. NorceVault's tumbling window allowed up to twice the limit around a reset.
    function spentInWindowUsd() public view returns (uint256 spent) {
        uint256 current = block.timestamp / BUCKET_SECONDS;
        for (uint256 i; i < WINDOW_BUCKETS; ++i) {
            SpendBucket memory b = _buckets[i];
            if (uint256(b.index) + WINDOW_BUCKETS > current) spent += b.usd;
        }
    }

    /// @notice USD the operator can still buy right now.
    function remainingDailyUsd() public view returns (uint256) {
        uint256 spent = spentInWindowUsd();
        return dailyLimitUsd > spent ? dailyLimitUsd - spent : 0;
    }

    // ---------------------------------------------------------------------------------------------------- internal

    function _setLimits(uint16 maxSlippageBps_, uint256 dailyLimitUsd_) internal {
        if (maxSlippageBps_ == 0 || maxSlippageBps_ > MAX_SLIPPAGE_BPS || dailyLimitUsd_ > MAX_DAILY_LIMIT_USD) {
            revert BadLimits();
        }
        maxSlippageBps = maxSlippageBps_;
        dailyLimitUsd = dailyLimitUsd_;
        emit LimitsSet(maxSlippageBps_, dailyLimitUsd_);
    }

    function _checkBetaCap() internal view {
        uint256 cap = IBetaCapSource(factory).betaCapUsd();
        uint256 value = totalValueUsd();
        if (value > cap) revert AboveBetaCap(value, cap);
    }

    function _consumeDaily(uint256 valueUsd) internal {
        uint256 remaining = remainingDailyUsd();
        if (valueUsd > remaining) revert DailyLimitExceeded(valueUsd, remaining);
        uint256 current = block.timestamp / BUCKET_SECONDS;
        SpendBucket storage b = _buckets[current % WINDOW_BUCKETS];
        // The casts are safe: a bucket only holds spends inside the window, and their sum never exceeds
        // dailyLimitUsd <= MAX_DAILY_LIMIT_USD (1e30), far below type(uint192).max. An hour number fits in uint64
        // for the next 2e15 years.
        if (b.index == current) {
            // forge-lint: disable-next-line(unsafe-typecast)
            b.usd += uint192(valueUsd);
        } else {
            // forge-lint: disable-next-line(unsafe-typecast)
            b.index = uint64(current);
            // forge-lint: disable-next-line(unsafe-typecast)
            b.usd = uint192(valueUsd);
        }
    }

    /// @dev Approves exactly `amountIn`, calls the adapter, resets the approval, then trusts only balance changes.
    function _executeSwap(address adapter, address tokenIn, address tokenOut, uint256 amountIn, uint256 minOut)
        internal
        returns (uint256 amountOut)
    {
        uint256 inBefore = _balanceOf(tokenIn);
        uint256 outBefore = _balanceOf(tokenOut);

        tokenIn.forceApprove(adapter, amountIn);
        ISwapAdapter(adapter).swapExactIn(tokenIn, tokenOut, amountIn, minOut, address(this));
        tokenIn.forceApprove(adapter, 0);

        uint256 inAfter = _balanceOf(tokenIn);
        uint256 outAfter = _balanceOf(tokenOut);
        if (inAfter > inBefore || inBefore - inAfter != amountIn || outAfter < outBefore) revert BadBalanceChange();
        amountOut = outAfter - outBefore;
        if (amountOut < minOut) revert InsufficientOutput(amountOut, minOut);
    }

    /// @dev Fix (b). Fixed-price tokens return their constant and never touch a feed. Market feeds must:
    ///      - answer without reverting, with a price > 0;
    ///      - report `0 < updatedAt < block.timestamp`. A feed that stamps the current block (as NorceVault's
    ///        PoolTwapFeed and FixedUsdFeed do) can never be stale, so it is not trusted. A real feed only hits this in
    ///        the second of its own update (several blocks can share one timestamp); the keeper retries in the next
    ///        second;
    ///      - be no older than the token's `maxStaleness`.
    function _price(address token, TokenConfig memory c) internal view returns (uint256 price) {
        if (c.feed == address(0)) return c.fixedPriceUsd;

        int256 answer;
        uint256 updatedAt;
        try IPriceFeed(c.feed).latestRoundData() returns (uint80, int256 a, uint256, uint256 u, uint80) {
            (answer, updatedAt) = (a, u);
        } catch {
            revert BadOraclePrice(token);
        }
        if (answer <= 0) revert BadOraclePrice(token);
        // Staleness is a time comparison by design; a few seconds of validator drift does not matter here.
        // forge-lint: disable-next-line(block-timestamp)
        if (updatedAt == 0 || updatedAt >= block.timestamp) revert UntrustedOracleTimestamp(token, updatedAt);
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp - updatedAt > c.maxStaleness) revert StaleOraclePrice(token, updatedAt);

        // Safe: answer > 0 was checked above.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 raw = uint256(answer);
        uint8 d = c.feedDecimals;
        price = d <= 18 ? raw * 10 ** (18 - d) : raw / 10 ** (d - 18);
        if (price == 0) revert BadOraclePrice(token);
    }

    /// @dev USD value (18 decimals) of `amount` raw token units. Rounds down. Overflow reverts (fails closed).
    function _usdValue(uint256 amount, uint256 price, uint8 tokenDecimals) internal pure returns (uint256) {
        return amount * price / 10 ** tokenDecimals;
    }

    /// @dev Oracle fair output for `valueUsd`, minus `maxSlippageBps`. Rounds down (by at most 2 raw units).
    function _oracleMinOut(uint256 valueUsd, uint256 priceOut, uint8 decimalsOut) internal view returns (uint256) {
        uint256 fair = valueUsd * 10 ** decimalsOut / priceOut;
        return fair * (_BPS - maxSlippageBps) / _BPS;
    }

    function _balanceOf(address token) internal view returns (uint256) {
        return IERC20Minimal(token).balanceOf(address(this));
    }
}
