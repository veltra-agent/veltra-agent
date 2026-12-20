// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Unaudited beta on Robinhood Chain with the ETH cap its factory sets. Slither and a fork test come #
// #  before the owner's deploy; wider use needs an independent audit. Do not put in more than you can lose.         #
// ###################################################################################################################
//
// Veltra per-owner memecoin ("trench") vault. The roles, the operator and owner calls and the event names follow
// Norce's NorceTrenchVault, so the Veltra keeper has functional parity with it. The code is Veltra's own and fixes
// the points listed in contracts/README.md ("Memecoin vault").
// Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

import {ReentrancyGuard} from "../ReentrancyGuard.sol";
import {SafeTokenLib} from "../SafeTokenLib.sol";
import {IWETH} from "./IUniswapMinimal.sol";
import {PoolRoutes} from "./PoolRoutes.sol";

/// @dev Limits shared with VeltraTrenchFactory (file-level so the factory can import them).
uint16 constant TRENCH_MAX_SELL_SLIPPAGE_BPS = 3000;
/// @dev 1e9 ETH. Keeps every bucket total far below `type(uint128).max`.
uint256 constant TRENCH_MAX_NATIVE_LIMIT = 1e27;

/// @notice What a vault reads from the factory that created it.
interface ITrenchBetaCapSource {
    /// @notice The most ETH (wei) a vault may hold at cost; 0 means no cap (only allowed off Robinhood Chain).
    function betaCapNative() external view returns (uint256);
}

/// @notice Whether a set of vault limits is allowed. Used by the vault and the factory.
function trenchLimitsValid(uint256 maxTradeNative, uint256 maxDailyNative, uint16 maxSellSlippageBps)
    pure
    returns (bool)
{
    return maxTradeNative <= TRENCH_MAX_NATIVE_LIMIT && maxDailyNative <= TRENCH_MAX_NATIVE_LIMIT
        && maxSellSlippageBps > 0 && maxSellSlippageBps <= TRENCH_MAX_SELL_SLIPPAGE_BPS;
}

/// @title VeltraTrenchVault
/// @notice One vault per owner, holding ETH (as WETH) and memecoins on Robinhood Chain. The owner can always withdraw
///         any token or native ETH, also while paused. The operator (the agent keeper) can only trade ETH <-> token in
///         official pools (see PoolRoutes), and never send anything anywhere else:
///         - `buy`: at most `maxTradeNative` per trade;
///         - buys plus LP opens: at most `maxDailyNative` in any 24 h period (rolling, hourly buckets);
///         - one route per token: its first `buy` or `openLp` pins the route (`routeOf`), and any other route for
///           that token reverts until the owner's `resetPin(token)`. Pins outlive an operator change: after a
///           compromised operator, first `setPaused(true)` or `setOperator`, then `resetPin`;
///         - `sell`: through the pinned route only, at most `operatorTokens` (what its own buys and LP moves brought
///           in), `minOut` at least the pool's spot value of the tokens, read in the same call, minus
///           `maxSellSlippageBps` (`sellFloor`), and at most `maxSellsPerDay` sells in any 24 h period;
///         - `openLp`: one-sided ETH ranges only, in Uniswap V3 pools only (`LpNotOnV4` otherwise), at most
///           `maxTradeNative` each and `MAX_POSITIONS` open;
///         - trades in a v4 pool with a hook only if the owner allowed that hook.
///         Every operator call names the decision that explains it (`reason`, the decision-log hash).
///         Beta cap: a native ETH deposit is refused if it would lift `nativeAtCost()` (ETH held plus open LP
///         positions at cost) above the factory's `betaCapNative`, read live. The cap is in ETH: the factory checks
///         that it is worth at most $1,000 when it is set (without a usable price it can only be lowered), and after
///         that its USD worth drifts. It never blocks a withdraw, a trade or an LP move.
/// @dev The bound on operator sells: an operator can only sell through the pool it bought in, at most
///      `maxSellSlippageBps` below that pool's spot in the same call; same-block manipulation of that pool is still
///      possible. The floor is WEAKER THAN AN ORACLE: whoever moves the pinned pool's price in the same block (a
///      sandwich, or a compromised keeper trading in it first) moves the floor with it.
contract VeltraTrenchVault is PoolRoutes, ReentrancyGuard {
    using SafeTokenLib for address;

    // ------------------------------------------------------------------------------------------------------- types

    /// @notice ETH spent and sells made in one clock hour. `hour` is `block.timestamp / BUCKET_SECONDS`.
    struct Bucket {
        uint64 hour;
        uint128 native;
        uint32 sells;
    }

    /// @notice One LP position. `pool` is the Uniswap V3 pool.
    struct LpPosition {
        Route route;
        address pool;
        int24 lower;
        int24 upper;
        uint128 liquidity;
        uint256 nativeIn;
        bool open;
    }

    // --------------------------------------------------------------------------------------------------- constants

    uint256 public constant MAX_POSITIONS = 20;
    uint16 public constant MAX_SELL_SLIPPAGE_BPS = TRENCH_MAX_SELL_SLIPPAGE_BPS;
    uint256 public constant MAX_NATIVE_LIMIT = TRENCH_MAX_NATIVE_LIMIT;
    uint16 public constant DEFAULT_MAX_SELLS_PER_DAY = 50;
    uint16 public constant MAX_SELLS_PER_DAY = 1000;
    uint256 public constant BUCKET_SECONDS = 1 hours;
    /// @notice The current hour plus the 24 before it: 25 slots, one more than the 24 hours of the window. A spend
    ///         counts for at least 24 h and at most 25 h, so no 24 h period can ever see more than the daily limit
    ///         (see `spentInWindow`). With 24 slots, a spend at hh:59 would expire 23 h 01 min later, and the limit
    ///         could be spent twice within one 24 h period, which is Norce's flaw.
    uint256 public constant WINDOW_BUCKETS = 25;
    uint256 private constant _BPS = 10_000;
    uint256 private constant _Q96 = 2 ** 96;

    // ------------------------------------------------------------------------------------------------------- state

    address public immutable owner;
    /// @notice The factory that created this vault (through its deployer). It supplies the beta cap.
    address public immutable factory;

    address public operator;
    bool public paused;
    uint16 public maxSellSlippageBps;
    uint16 public maxSellsPerDay;
    uint256 public maxTradeNative;
    uint256 public maxDailyNative;

    mapping(address hooks => bool) public hookAllowed;

    Bucket[WINDOW_BUCKETS] internal _buckets;
    mapping(uint256 id => LpPosition) internal _positions;
    uint256[] internal _openIds;
    /// @notice The id of the last position opened. Ids start at 1.
    uint256 public lastPositionId;
    /// @dev The route each token is pinned to (see `routeOf`).
    mapping(address token => Route) internal _pinned;
    /// @notice How much of each token the operator may still sell: what its buys and LP moves brought in, minus its
    ///         sells and minus the owner's sells and withdrawals of that token. Tokens that reached the vault any
    ///         other way (sent in, airdropped) can only be sold or withdrawn by the owner.
    mapping(address token => uint256) public operatorTokens;

    // ------------------------------------------------------------------------------------------------------ events

    /// @dev On every trade event, `reason` is the operator's decision hash, or zero for the owner's own call.
    event Bought(address indexed token, uint256 nativeIn, uint256 tokensOut, bytes32 indexed reason);
    event Sold(address indexed token, uint256 tokensIn, uint256 nativeOut, bytes32 indexed reason);
    event LpOpened(
        uint256 indexed id,
        address indexed token,
        int24 lower,
        int24 upper,
        uint128 liquidity,
        uint256 nativeIn,
        bytes32 indexed reason
    );
    event LpClosed(
        uint256 indexed id, address indexed token, uint256 nativeOut, uint256 tokensOut, bytes32 indexed reason
    );
    event LpClaimed(uint256 indexed id, address indexed token, uint256 nativeOut, uint256 tokensOut);
    event Deposited(address indexed from, uint256 amount);
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    event LimitsChanged(
        uint256 maxTradeNative, uint256 maxDailyNative, uint16 maxSellSlippageBps, uint16 maxSellsPerDay
    );
    event OperatorChanged(address indexed operator);
    event PausedChanged(bool paused);
    event HookAllowed(address indexed hooks, bool allowed);
    event PinReset(address indexed token);

    // ------------------------------------------------------------------------------------------------------ errors

    error NotOwner();
    error NotOperator();
    error IsPaused();
    error MissingReason();
    error ZeroAmount();
    error ZeroAddress();
    error BadLimits();
    error TradeTooLarge(uint256 native, uint256 maxTradeNative);
    error DailyLimitExceeded(uint256 native, uint256 left);
    error SellLimitReached(uint256 maxSellsPerDay);
    error BelowSellFloor(uint256 minOut, uint256 floor);
    error LpCostAboveMax(uint256 nativeUsed, uint256 maxNative);
    error TooManyPositions();
    error DuplicateRange();
    error NotOpen(uint256 id);
    error LpNotOnV4();
    error NativeSendFailed();
    error MathOverflow();
    error AboveBetaCap(uint256 nativeAtCost, uint256 capNative);
    error RouteMismatch(address token);
    error RouteNotPinned(address token);
    error AboveOperatorTokens(uint256 tokensIn, uint256 operatorTokens);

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

    /// @dev Deploy only through VeltraTrenchFactory (its VeltraTrenchVaultDeployer). `receive` reads the beta cap
    ///      from `factory_` on every deposit, so a vault whose `factory_` is not a VeltraTrenchFactory (an EOA, say)
    ///      cannot take native deposits at all.
    /// @param factory_ The factory whose `betaCapNative` limits deposits.
    /// @param operator_ The agent keeper; `address(0)` for none.
    /// @param maxTradeNative_ Most ETH (wei) one buy or LP open may spend.
    /// @param maxDailyNative_ Most ETH (wei) buys and LP opens may spend in any 24 h period.
    /// @param maxSellSlippageBps_ How far below the pool's spot value an operator sell may fill: 1 to 3,000.
    constructor(
        address factory_,
        address owner_,
        address operator_,
        uint256 maxTradeNative_,
        uint256 maxDailyNative_,
        uint16 maxSellSlippageBps_
    ) {
        if (owner_ == address(0) || factory_ == address(0)) revert ZeroAddress();
        owner = owner_;
        factory = factory_;
        operator = operator_;
        _setLimits(maxTradeNative_, maxDailyNative_, maxSellSlippageBps_, DEFAULT_MAX_SELLS_PER_DAY);
        emit OperatorChanged(operator_);
    }

    /// @notice Native ETH sent here is wrapped and counted as a deposit, and refused (`AboveBetaCap`) if it would
    ///         lift `nativeAtCost()` above the factory's beta cap. ETH coming back from WETH or the v4 PoolManager
    ///         during a trade or a withdrawal is part of that call and is neither.
    /// @dev WETH transferred in as a token does not pass here, so the cap cannot refuse it.
    receive() external payable {
        if (msg.sender == WETH || msg.sender == address(POOL_MANAGER)) return;
        IWETH(WETH).deposit{value: msg.value}();
        uint256 cap = ITrenchBetaCapSource(factory).betaCapNative();
        if (cap != 0) {
            uint256 atCost = nativeAtCost();
            if (atCost > cap) revert AboveBetaCap(atCost, cap);
        }
        emit Deposited(msg.sender, msg.value);
    }

    // ---------------------------------------------------------------------------------------------------- operator

    /// @notice Spends up to `nativeIn` of the vault's ETH on `r.token`: all of it, unless the pool runs out of
    ///         liquidity. The daily limit and `Bought` count what was really spent, and a pool that takes more than
    ///         `nativeIn` reverts the buy (`TradeTooLarge`).
    /// @param minOut The least the vault must receive (measured from its balance), from the keeper's fresh quote.
    /// @param reason keccak256 of the decision-log entry behind this trade. Must not be zero.
    function buy(Route calldata r, uint256 nativeIn, uint256 minOut, bytes32 reason)
        external
        nonReentrant
        onlyOperator
        returns (uint256 tokensOut)
    {
        _requireReason(reason);
        if (nativeIn == 0) revert ZeroAmount();
        if (nativeIn > maxTradeNative) revert TradeTooLarge(nativeIn, maxTradeNative);
        _pin(r);
        uint256 spent;
        (spent, tokensOut) = _swap(r, true, nativeIn, minOut);
        if (spent > nativeIn) revert TradeTooLarge(spent, nativeIn);
        _consumeNative(spent);
        operatorTokens[r.token] += tokensOut;
        emit Bought(r.token, spent, tokensOut, reason);
    }

    /// @notice Sells up to `tokensIn` of `r.token` for ETH (all of it, unless the pool runs out of liquidity),
    ///         through the token's pinned route only (`RouteNotPinned` otherwise) and at most
    ///         `operatorTokens(r.token)`. `operatorTokens` and `Sold` count what was really sold.
    /// @param minOut Must be at least `sellFloor(r, tokensIn)`, and the sell reverts if it returns less.
    function sell(Route calldata r, uint256 tokensIn, uint256 minOut, bytes32 reason)
        external
        nonReentrant
        onlyOperator
        returns (uint256 nativeOut)
    {
        _requireReason(reason);
        if (tokensIn == 0) revert ZeroAmount();
        if (!_isPinned(r)) revert RouteNotPinned(r.token);
        uint256 own = operatorTokens[r.token];
        if (tokensIn > own) revert AboveOperatorTokens(tokensIn, own);
        _consumeSell();
        uint256 floor = sellFloor(r, tokensIn);
        if (minOut < floor) revert BelowSellFloor(minOut, floor);
        nativeOut = _sell(r, tokensIn, minOut, reason);
    }

    /// @notice Opens a one-sided ETH range in the route's pool. Reverts if the range needs any of the token. Pins
    ///         the route like a buy does. Refuses v4 pools: there a token's author could lock the position and its
    ///         ETH for good, with no hook. The PoolManager adds up a position's unpaid fees in every liquidity
    ///         change and reverts above 2^127 - 1 raw units, and anyone can `donate` that many of their own token.
    /// @param maxNative The most this open may spend; the ETH actually spent counts against both limits.
    /// @return id The new position's id.
    function openLp(Route calldata r, int24 lower, int24 upper, uint128 liquidity, uint256 maxNative, bytes32 reason)
        external
        nonReentrant
        onlyOperator
        returns (uint256 id)
    {
        _requireReason(reason);
        if (r.venue == Venue.UniV4) revert LpNotOnV4();
        if (_openIds.length >= MAX_POSITIONS) revert TooManyPositions();
        _pin(r);
        // Positions are keyed by (vault, range) in the pool, so two in one range could not be told apart.
        address pool = _v3Pool(r);
        _requireNewRange(pool, lower, upper);
        id = ++lastPositionId;

        uint256 nativeUsed = _addLiquidity(r, lower, upper, liquidity);
        if (nativeUsed > maxNative) revert LpCostAboveMax(nativeUsed, maxNative);
        if (nativeUsed > maxTradeNative) revert TradeTooLarge(nativeUsed, maxTradeNative);
        _consumeNative(nativeUsed);

        _positions[id] = LpPosition({
            route: r, pool: pool, lower: lower, upper: upper, liquidity: liquidity, nativeIn: nativeUsed, open: true
        });
        _openIds.push(id);
        emit LpOpened(id, r.token, lower, upper, liquidity, nativeUsed, reason);
    }

    /// @notice Closes a position: all its liquidity and fees come back to the vault (ETH and possibly the token).
    function closeLp(uint256 id, bytes32 reason)
        external
        nonReentrant
        onlyOperator
        returns (uint256 nativeOut, uint256 tokensOut)
    {
        _requireReason(reason);
        return _closeLp(id, reason, false);
    }

    /// @notice Collects a position's fees into the vault and keeps the position open.
    function claimLp(uint256 id) external nonReentrant onlyOperator returns (uint256 nativeOut, uint256 tokensOut) {
        LpPosition storage p = _openPosition(id);
        (nativeOut, tokensOut) = _removeLiquidity(p.route, p.lower, p.upper, 0, false);
        operatorTokens[p.route.token] += tokensOut;
        emit LpClaimed(id, p.route.token, nativeOut, tokensOut);
    }

    // ------------------------------------------------------------------------------------------------------- owner

    /// @notice Sends `amount` of `token` to `to`. `token == address(0)` sends native ETH, unwrapping WETH as
    ///         needed. Works at any time, also while paused.
    function withdraw(address token, uint256 amount, address to) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        if (token == address(0)) {
            uint256 native = address(this).balance;
            if (native < amount) IWETH(WETH).withdraw(amount - native);
            (bool ok,) = to.call{value: amount}("");
            if (!ok) revert NativeSendFailed();
        } else {
            _useOperatorTokens(token, amount);
            token.safeTransfer(to, amount);
        }
        emit Withdrawn(token, to, amount);
    }

    /// @notice The owner's own sell: any route, no floor, no count, also while paused. `Sold` carries a zero reason.
    function ownerSell(Route calldata r, uint256 tokensIn, uint256 minOut)
        external
        nonReentrant
        onlyOwner
        returns (uint256 nativeOut)
    {
        if (tokensIn == 0) revert ZeroAmount();
        nativeOut = _sell(r, tokensIn, minOut, bytes32(0));
    }

    /// @notice The owner's own close, also while paused. `LpClosed` carries a zero reason.
    function ownerCloseLp(uint256 id) external nonReentrant onlyOwner returns (uint256 nativeOut, uint256 tokensOut) {
        return _closeLp(id, bytes32(0), false);
    }

    /// @notice The owner's way out of a position whose token blocks transfers (a honeypot, or a frozen or
    ///         blacklisting token), which would make `ownerCloseLp` revert and lock the ETH too: closes the position
    ///         and collects only its ETH side, with no call into the token. The token side stays owed to the vault
    ///         in the pool.
    function ownerCloseLpNativeOnly(uint256 id) external nonReentrant onlyOwner returns (uint256 nativeOut) {
        (nativeOut,) = _closeLp(id, bytes32(0), true);
    }

    /// @param maxSellsPerDay_ Operator sells allowed in any 24 h period, 0 to 1,000 (0 stops operator sells).
    function setLimits(
        uint256 maxTradeNative_,
        uint256 maxDailyNative_,
        uint16 maxSellSlippageBps_,
        uint16 maxSellsPerDay_
    ) external nonReentrant onlyOwner {
        _setLimits(maxTradeNative_, maxDailyNative_, maxSellSlippageBps_, maxSellsPerDay_);
    }

    /// @notice Forgets `token`'s pinned route and zeroes what the operator may sell of it. Moves no funds. Pins
    ///         outlive an operator change, so after replacing a compromised operator, reset its tokens' pins (or sell
    ///         or withdraw them). The next operator buy or LP open of the token pins a route again. Tokens an
    ///         already-open position returns later count for the operator again.
    function resetPin(address token) external nonReentrant onlyOwner {
        delete _pinned[token];
        operatorTokens[token] = 0;
        emit PinReset(token);
    }

    /// @notice Sets the agent keeper. `address(0)` removes it.
    function setOperator(address operator_) external nonReentrant onlyOwner {
        operator = operator_;
        emit OperatorChanged(operator_);
    }

    /// @notice Pauses or resumes the operator. The owner's calls are never paused.
    function setPaused(bool paused_) external nonReentrant onlyOwner {
        paused = paused_;
        emit PausedChanged(paused_);
    }

    /// @notice Allows or disallows trades in v4 pools with this hook (a pool without a hook is always allowed).
    ///         Disallowing a hook also blocks selling in its pools, for the owner too, until it is allowed again.
    function setHookAllowed(address hooks, bool allowed) external nonReentrant onlyOwner {
        if (hooks == address(0)) revert ZeroAddress();
        hookAllowed[hooks] = allowed;
        emit HookAllowed(hooks, allowed);
    }

    // ------------------------------------------------------------------------------------------------------- views

    /// @notice ETH held: WETH plus any native ETH.
    function nativeBalance() public view returns (uint256) {
        return _balance(WETH) + address(this).balance;
    }

    /// @notice What the beta cap measures: ETH held plus the ETH put into open LP positions. Tokens held are not
    ///         counted (the vault has no price for them).
    function nativeAtCost() public view returns (uint256 total) {
        total = nativeBalance();
        uint256 n = _openIds.length;
        for (uint256 i; i < n; ++i) {
            total += _positions[_openIds[i]].nativeIn;
        }
    }

    /// @notice ETH spent and operator sells made in the current clock hour and the 24 hours before it.
    /// @dev Rolling window with hourly buckets. A spend made in hour `h` counts until hour `h + 25` begins: at least
    ///      24 h and at most 25 h after it happened. So for ANY 24 h period, the total is at most the limit. Norce's
    ///      tumbling window allowed up to twice the limit around a reset.
    function spentInWindow() public view returns (uint256 native, uint256 sells) {
        uint256 current = block.timestamp / BUCKET_SECONDS;
        for (uint256 i; i < WINDOW_BUCKETS; ++i) {
            Bucket memory b = _buckets[i];
            if (uint256(b.hour) + WINDOW_BUCKETS > current) {
                native += b.native;
                sells += b.sells;
            }
        }
    }

    /// @notice ETH that buys and LP opens can still spend right now.
    function dailyLeft() public view returns (uint256) {
        (uint256 native,) = spentInWindow();
        return maxDailyNative > native ? maxDailyNative - native : 0;
    }

    /// @notice Operator sells still allowed right now.
    function sellsLeft() public view returns (uint256) {
        (, uint256 sells) = spentInWindow();
        return maxSellsPerDay > sells ? maxSellsPerDay - sells : 0;
    }

    /// @notice The least `minOut` an operator sell of `tokensIn` may use: the spot value of `tokensIn` at the pool's
    ///         current price, minus `maxSellSlippageBps`. Pool fee, price impact and any token transfer tax must fit
    ///         inside that slippage. Weaker than an oracle against same-block price moves (see the contract notes).
    function sellFloor(Route calldata r, uint256 tokensIn) public view returns (uint256) {
        (uint160 sqrtPriceX96,) = _slot0(r);
        if (sqrtPriceX96 == 0) revert BadPoolState();
        address nativeSide = r.venue == Venue.UniV4 && r.native ? address(0) : WETH;
        uint256 spot;
        if (r.token < nativeSide) {
            // The token is currency0: price = (sqrtP / 2^96)^2 ETH per token.
            spot = _mulDiv(_mulDiv(tokensIn, sqrtPriceX96, _Q96), sqrtPriceX96, _Q96);
        } else {
            // The token is currency1: price = (2^96 / sqrtP)^2 ETH per token.
            spot = _mulDiv(_mulDiv(tokensIn, _Q96, sqrtPriceX96), _Q96, sqrtPriceX96);
        }
        return spot * (_BPS - maxSellSlippageBps) / _BPS;
    }

    function positionOf(uint256 id) external view returns (LpPosition memory) {
        return _positions[id];
    }

    /// @notice The route the operator must use for `token`: the one its first buy or LP open of the token went
    ///         through. All zero (`token == address(0)`) while the token is not pinned; then only the owner can sell it.
    function routeOf(address token) external view returns (Route memory) {
        return _pinned[token];
    }

    /// @notice Ids of the open positions, in no particular order.
    function openPositionIds() external view returns (uint256[] memory) {
        return _openIds;
    }

    // ---------------------------------------------------------------------------------------------------- internal

    /// @dev A zero hook is always allowed; any other must be allowed by the owner.
    function _hookAllowed(address hooks) internal view override returns (bool) {
        return hooks == address(0) || hookAllowed[hooks];
    }

    function _requireReason(bytes32 reason) private pure {
        if (reason == bytes32(0)) revert MissingReason();
    }

    function _setLimits(uint256 maxTradeNative_, uint256 maxDailyNative_, uint16 maxSellSlippageBps_, uint16 maxSells_)
        private
    {
        if (!trenchLimitsValid(maxTradeNative_, maxDailyNative_, maxSellSlippageBps_) || maxSells_ > MAX_SELLS_PER_DAY)
        {
            revert BadLimits();
        }
        maxTradeNative = maxTradeNative_;
        maxDailyNative = maxDailyNative_;
        maxSellSlippageBps = maxSellSlippageBps_;
        maxSellsPerDay = maxSells_;
        emit LimitsChanged(maxTradeNative_, maxDailyNative_, maxSellSlippageBps_, maxSells_);
    }

    /// @dev The bucket for the current hour, reset if it still holds an hour that has left the window.
    function _currentBucket() private returns (Bucket storage b) {
        uint256 current = block.timestamp / BUCKET_SECONDS;
        b = _buckets[current % WINDOW_BUCKETS];
        if (b.hour != current) {
            // An hour number fits in uint64 for the next 2e15 years.
            // forge-lint: disable-next-line(unsafe-typecast)
            b.hour = uint64(current);
            b.native = 0;
            b.sells = 0;
        }
    }

    function _consumeNative(uint256 native) private {
        uint256 left = dailyLeft();
        if (native > left) revert DailyLimitExceeded(native, left);
        // Safe: the window total never exceeds maxDailyNative <= 1e27, far below type(uint128).max.
        // forge-lint: disable-next-line(unsafe-typecast)
        _currentBucket().native += uint128(native);
    }

    function _consumeSell() private {
        if (sellsLeft() == 0) revert SellLimitReached(maxSellsPerDay);
        // Cannot overflow: the window total never exceeds MAX_SELLS_PER_DAY.
        _currentBucket().sells += 1;
    }

    /// @dev Pins `r` for its token on the operator's first buy or LP open of it; after that only `r` itself passes.
    ///      The pin stays until the owner's `resetPin`, so the operator can never move a token to a pool it set up
    ///      after the fact.
    function _pin(Route calldata r) private {
        if (_pinned[r.token].token == address(0)) _pinned[r.token] = r;
        else if (!_isPinned(r)) revert RouteMismatch(r.token);
    }

    function _isPinned(Route calldata r) private view returns (bool) {
        return keccak256(abi.encode(_pinned[r.token])) == keccak256(abi.encode(r));
    }

    /// @dev Sells up to `tokensIn` and counts what was really sold, for the operator and the owner alike.
    function _sell(Route calldata r, uint256 tokensIn, uint256 minOut, bytes32 reason)
        private
        returns (uint256 nativeOut)
    {
        uint256 sold;
        (sold, nativeOut) = _swap(r, false, tokensIn, minOut);
        _useOperatorTokens(r.token, sold);
        emit Sold(r.token, sold, nativeOut, reason);
    }

    /// @dev The owner's sells and withdrawals of a token use up what the operator may sell first.
    function _useOperatorTokens(address token, uint256 amount) private {
        uint256 own = operatorTokens[token];
        if (own != 0) operatorTokens[token] = own > amount ? own - amount : 0;
    }

    function _requireNewRange(address pool, int24 lower, int24 upper) private view {
        uint256 n = _openIds.length;
        for (uint256 i; i < n; ++i) {
            LpPosition storage p = _positions[_openIds[i]];
            if (p.pool == pool && p.lower == lower && p.upper == upper) revert DuplicateRange();
        }
    }

    function _openPosition(uint256 id) private view returns (LpPosition storage p) {
        p = _positions[id];
        if (!p.open) revert NotOpen(id);
    }

    function _closeLp(uint256 id, bytes32 reason, bool nativeOnly)
        private
        returns (uint256 nativeOut, uint256 tokensOut)
    {
        LpPosition storage p = _openPosition(id);
        p.open = false;
        uint256 n = _openIds.length;
        for (uint256 i; i < n; ++i) {
            if (_openIds[i] == id) {
                _openIds[i] = _openIds[n - 1];
                _openIds.pop();
                break;
            }
        }
        (nativeOut, tokensOut) = _removeLiquidity(p.route, p.lower, p.upper, p.liquidity, nativeOnly);
        operatorTokens[p.route.token] += tokensOut;
        emit LpClosed(id, p.route.token, nativeOut, tokensOut, reason);
    }

    /// @dev floor(a * b / d) with a 512-bit intermediate product. Reverts if d == 0 or the result does not fit.
    ///      Written for Veltra from the published full-precision mulDiv method (Remco Bloemen, MIT).
    function _mulDiv(uint256 a, uint256 b, uint256 d) private pure returns (uint256 result) {
        if (d == 0) revert MathOverflow();
        uint256 prod0;
        uint256 prod1;
        assembly {
            let mm := mulmod(a, b, not(0))
            prod0 := mul(a, b)
            prod1 := sub(sub(mm, prod0), lt(mm, prod0))
        }
        if (prod1 == 0) return prod0 / d;
        if (d <= prod1) revert MathOverflow();
        unchecked {
            uint256 remainder;
            assembly {
                remainder := mulmod(a, b, d)
                prod1 := sub(prod1, gt(remainder, prod0))
                prod0 := sub(prod0, remainder)
            }
            // The largest power of two dividing d.
            uint256 twos = d & (~d + 1);
            assembly {
                d := div(d, twos)
                prod0 := div(prod0, twos)
                twos := add(div(sub(0, twos), twos), 1)
            }
            prod0 |= prod1 * twos;
            // Inverse of d mod 2^256 by Newton-Raphson, from a seed correct to 4 bits.
            uint256 inv = (3 * d) ^ 2;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            result = prod0 * inv;
        }
    }
}
