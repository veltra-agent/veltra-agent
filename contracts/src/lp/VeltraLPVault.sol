// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Local anvil, public testnets, or Robinhood Chain as the unaudited beta with the beta cap set by   #
// #  the factory. Do not use more than you can lose. Wider use needs an independent security audit.                 #
// ###################################################################################################################
//
// Veltra per-owner concentrated-liquidity vault: one wallet, one pinned Uniswap V3 pool, one position. The code is
// Veltra's own; no GPL code is used (tick math is TickPrice, liquidity math is VeltraClMath; see NOTICE.md).
// Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

import {IERC20Minimal} from "../IERC20Minimal.sol";
import {IWrappedNative} from "../IWrappedNative.sol";
import {ReentrancyGuard} from "../ReentrancyGuard.sol";
import {SafeTokenLib} from "../SafeTokenLib.sol";
import {TickPrice} from "../TickPrice.sol";
import {VeltraClMath} from "./VeltraClMath.sol";
import {IClPool, ClPoolLib, IClMintCallback, IClSwapCallback} from "./IClPool.sol";

/// @notice What the LP vault reads from the factory that created it.
interface ILPVaultFactory {
    /// @notice The most the vault may be worth, in the stable token's raw units, after a deposit or a rebalance.
    function betaCapStable() external view returns (uint256);
}

/// @title VeltraLPVault
/// @notice One owner's liquidity position in one pool. The owner deposits, exits (burns the whole position back into
///         the vault, with no price checks) and withdraws any token at any time, also while paused and whatever the
///         pool's oracle does. The operator (the Veltra keeper) may only re-centre the band with `rebalance`, inside
///         `params` and the on-chain guards; its tokens go only to the pool and come back only to the vault. The owner
///         can pause or replace the operator, and can rebalance itself (without the interval).
/// @dev Token amounts are raw units. Values "in stable" are raw units of the stable token, priced at the pool's
///      TWAP over `twapWindow`, never at spot. The token order comes from the pool.
contract VeltraLPVault is ReentrancyGuard, IClMintCallback, IClSwapCallback {
    using SafeTokenLib for address;

    // ------------------------------------------------------------------------------------------------------- types

    /// @notice The bounds the operator's rebalances must respect. Widths are in ticks (upper - lower).
    ///         `maxDailyLossBps` is the operator's loss budget per 24 h window (see `rebalance`).
    struct Params {
        uint24 minWidth;
        uint24 maxWidth;
        uint32 minInterval;
        uint24 maxDeviationTicks;
        uint16 maxDailyLossBps;
    }

    // --------------------------------------------------------------------------------------------------- constants

    /// @notice The shortest `minInterval` the owner can set.
    uint32 public constant MIN_INTERVAL_FLOOR = 15 minutes;
    /// @notice The largest `maxDeviationTicks` (spot vs. TWAP) the owner can set, about 10%.
    uint24 public constant MAX_DEVIATION_CAP = 1000;
    /// @notice The widest band the tick range allows: MAX_TICK - MIN_TICK.
    uint24 public constant MAX_WIDTH = 1_774_544;

    /// @notice The share of the funded liquidity a rebalance mints, in basis points: 1 bps is kept back so a
    ///         rounding difference with the pool never asks for more than the vault holds.
    uint256 public constant MINT_BPS = 9999;
    /// @notice The most a rebalance may lose, in basis points of the vault's value at the TWAP (the keeper's
    ///         `LP_REBALANCE_SLIPPAGE_BPS`). Swap price, fee and minting at an off-average spot all count; fees collected
    ///         on the way count for the vault.
    uint256 public constant LP_REBALANCE_SLIPPAGE_BPS = 100;
    /// @notice The suggested `maxDailyLossBps` (2% a day) and the bounds the owner may set it within.
    uint16 public constant DEFAULT_MAX_DAILY_LOSS_BPS = 200;
    uint16 public constant MIN_DAILY_LOSS_BPS = 50;
    uint16 public constant MAX_DAILY_LOSS_BPS = 500;
    /// @notice The length of the operator's loss-budget window.
    uint256 public constant LOSS_WINDOW = 1 days;
    /// @notice The reason recorded for the owner's `depositAndRebalance`.
    bytes32 public constant OWNER_REASON = keccak256("owner");

    uint8 private constant _CB_NONE = 0;
    uint8 private constant _CB_MINT = 1;
    uint8 private constant _CB_SWAP = 2;

    /// @dev A rebalance's inputs, and the readings taken before the exit, kept together to stay clear of
    ///      stack-too-deep. `budgeted` is true for the operator's calls (the daily loss budget applies). `twap` and
    ///      `valueBefore` are filled in by `_rebalance`.
    struct RebalanceArgs {
        int24 lower;
        int24 upper;
        bool zeroForOne;
        uint256 amountIn;
        uint256 minOut;
        bytes32 reasonHash;
        bool budgeted;
        int24 twap;
        uint256 valueBefore;
    }

    // ------------------------------------------------------------------------------------------------------- state

    address public immutable owner;
    /// @notice The factory that created this vault. It supplies the beta cap.
    address public immutable factory;
    IClPool public immutable pool;
    address public immutable token0;
    address public immutable token1;
    int24 public immutable tickSpacing;
    bool public immutable stableIsToken0;
    /// @notice The wrapped gas token. `msg.value` on deposit is wrapped only when it is one of the pool's tokens.
    address public immutable wrappedNative;
    /// @notice Seconds of the pool's TWAP used for valuation (and, in rebalances, for the deviation guard).
    uint32 public immutable twapWindow;

    address public operator;
    bool public paused;
    Params public params;
    int24 public tickLower;
    int24 public tickUpper;
    uint128 public liquidity;
    uint256 public lastRebalanceAt;
    /// @notice Fees collected from the pool so far: everything collected minus the principal burned with it.
    uint256 public feesEarned0;
    uint256 public feesEarned1;
    /// @notice The operator's loss budget window: when it started (0 = none yet), the vault's value at TWAP before
    ///         its first operator rebalance, and the value lost at TWAP by operator rebalances in it so far (stable
    ///         raw units).
    uint256 public lossWindowStart;
    uint256 public lossWindowValue;
    uint256 public lossInWindow;

    /// @dev Which pool callback the vault expects right now. Set only around the vault's own mint and swap calls.
    uint8 private _callback;
    /// @dev The swap in progress: its direction and the most input the pool may ask for.
    bool private _swapZeroForOne;
    uint256 private _swapMaxIn;
    /// @dev The mint in progress: the most of each token the pool may ask for.
    uint256 private _mintMax0;
    uint256 private _mintMax1;

    // ------------------------------------------------------------------------------------------------------ events

    event Deposited(uint256 amount0, uint256 amount1);
    /// @notice `token` is `address(0)` for the native token (`withdrawNative`).
    event Withdrawn(address indexed token, address indexed to, uint256 amount);
    /// @notice The whole position was burned and collected into the vault. Amounts include the fees.
    event Exited(uint256 amount0, uint256 amount1, uint256 fees0, uint256 fees1);
    event OperatorChanged(address indexed operator);
    event PausedChanged(bool paused);
    event ParamsChanged(Params params);
    /// @notice The old range (0, 0 if none) was exited and `liquidity` minted in the new one, using the amounts given.
    event Rebalanced(
        int24 oldLower,
        int24 oldUpper,
        int24 lower,
        int24 upper,
        uint128 liquidity,
        uint256 amount0Used,
        uint256 amount1Used,
        bytes32 reasonHash
    );

    // ------------------------------------------------------------------------------------------------------ errors

    error NotOwner();
    error NotOperator();
    error IsPaused();
    error ZeroAmount();
    error ZeroAddress();
    error BadParams();
    error AboveBetaCap();
    error BadCallback();
    /// @notice Native token sent where it cannot be used: a deposit to a pool without the wrapped native token, or a
    ///         plain transfer from anyone but the wrapped native contract.
    error NativeNotAccepted();
    error NativeSendFailed();
    /// @notice A range must have `lower < upper`, both on the pool's spacing grid and inside the tick bounds.
    error BadTicks();
    /// @notice A different range is still open: the vault holds one position at a time, so exit it first.
    error PositionOpen();
    /// @notice A rebalance needs a non-zero reason hash (the keeper's record of why).
    error MissingReason();
    /// @notice The operator's rebalance came before `lastRebalanceAt + minInterval`.
    error TooSoon();
    /// @notice `upper - lower` is outside `[minWidth, maxWidth]`.
    error BadWidth();
    /// @notice The pool's price is more than `maxDeviationTicks` from its TWAP (before or after the swap).
    error PriceOffAverage();
    /// @notice The rebalance swap returned less than `minSwapOut`.
    error InsufficientOutput();
    /// @notice After the swap the pool's price is not in `[lower, upper)`.
    error OutOfRange();
    /// @notice The vault's value at the TWAP fell by more than `LP_REBALANCE_SLIPPAGE_BPS` over the rebalance.
    error RebalanceLoss(uint256 valueBefore, uint256 valueAfter);
    /// @notice An operator rebalance would take the loss in the current 24 h window (`lossInWindow`, including this
    ///         rebalance) over `budget`.
    error RebalanceBudget(uint256 lossInWindow, uint256 budget);

    // --------------------------------------------------------------------------------------------------- modifiers

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ------------------------------------------------------------------------------------------------- constructor

    /// @dev Called by the LP vault factory, which checks the chain, the pool's oracle and the TWAP window first. The
    ///      checks here are structural. The token order and the tick spacing are read from the pool.
    constructor(
        address owner_,
        address operator_,
        IClPool pool_,
        address wrappedNative_,
        address stable_,
        uint32 twapWindow_,
        Params memory p
    ) {
        if (owner_ == address(0) || address(pool_) == address(0) || wrappedNative_ == address(0)) {
            revert ZeroAddress();
        }
        address t0 = pool_.token0();
        address t1 = pool_.token1();
        int24 spacing = pool_.tickSpacing();
        if (stable_ != t0 && stable_ != t1) revert BadParams();
        if (t0 == t1 || spacing <= 0 || twapWindow_ == 0) revert BadParams();

        owner = owner_;
        factory = msg.sender;
        pool = pool_;
        token0 = t0;
        token1 = t1;
        tickSpacing = spacing;
        stableIsToken0 = stable_ == t0;
        wrappedNative = wrappedNative_;
        twapWindow = twapWindow_;

        operator = operator_;
        emit OperatorChanged(operator_);
        _setParams(p);
    }

    /// @notice Accepts native tokens only from the wrapped native contract (unwrapping in `withdrawNative`).
    receive() external payable {
        if (msg.sender != wrappedNative) revert NativeNotAccepted();
    }

    // ------------------------------------------------------------------------------------------------------- owner

    /// @notice Moves `a0` of token0 and `a1` of token1 from the owner into the vault (it needs the allowances), and
    ///         wraps `msg.value` when the wrapped native token is one of the pool's tokens. The tokens stay idle until
    ///         a rebalance places them. Reverts `AboveBetaCap` if the vault is then worth more than the factory's cap.
    function deposit(uint256 a0, uint256 a1) external payable nonReentrant onlyOwner {
        _pullDeposit(a0, a1);
        _checkBetaCap();
    }

    /// @notice A deposit (as `deposit`) and then a rebalance into [lower, upper] (as `rebalance` from its tick checks
    ///         on, with the reason `OWNER_REASON`), in one transaction. The loss guard measures from the value after
    ///         the deposit, and the beta cap is checked once, at the end.
    function depositAndRebalance(
        uint256 a0,
        uint256 a1,
        bool swapZeroForOne,
        uint256 swapAmountIn,
        uint256 minSwapOut,
        int24 lower,
        int24 upper
    ) external payable nonReentrant onlyOwner {
        _pullDeposit(a0, a1);
        _rebalance(RebalanceArgs(lower, upper, swapZeroForOne, swapAmountIn, minSwapOut, OWNER_REASON, false, 0, 0));
    }

    /// @notice Burns the whole position and collects it, with its fees, into the vault. No price, oracle, cap or
    ///         pause check: it works whatever the pool's price or the operator's state. With no position it does
    ///         nothing (and emits zeros).
    function exit() external nonReentrant onlyOwner {
        (uint256 amount0, uint256 amount1, uint256 fees0, uint256 fees1) = _exitPosition();
        emit Exited(amount0, amount1, fees0, fees1);
    }

    /// @notice Sends any ERC-20 the vault holds to `to`. Works at any time, also while paused, and needs no price.
    function withdraw(address token, uint256 amount, address to) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        token.safeTransfer(to, amount);
        emit Withdrawn(token, to, amount);
    }

    /// @notice Sends `amount` of native token to `to`, unwrapping the wrapped native token for whatever the vault does
    ///         not already hold as native (native can only arrive by force, e.g. `selfdestruct`; this recovers it).
    function withdrawNative(uint256 amount, address to) external nonReentrant onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        uint256 held = address(this).balance;
        if (held < amount) IWrappedNative(wrappedNative).withdraw(amount - held);
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert NativeSendFailed();
        emit Withdrawn(address(0), to, amount);
    }

    /// @notice Sets the keeper. `address(0)` leaves the vault without an operator.
    function setOperator(address operator_) external nonReentrant onlyOwner {
        operator = operator_;
        emit OperatorChanged(operator_);
    }

    /// @notice Pauses or resumes the operator. Owner functions are never paused.
    function setPaused(bool paused_) external nonReentrant onlyOwner {
        paused = paused_;
        emit PausedChanged(paused_);
    }

    /// @notice Sets the operator's bounds. See `_setParams` for what is valid.
    function setParams(Params calldata p) external nonReentrant onlyOwner {
        _setParams(p);
    }

    // --------------------------------------------------------------------------------------------------- rebalance

    /// @notice Exits the position and re-opens it in [lower, upper] with everything the vault holds, after an optional
    ///         swap in the pool. Callers: the operator (not while paused, at most once per `minInterval`) and the
    ///         owner (any time). Checks, in order: a reason (`MissingReason`), the interval for the operator
    ///         (`TooSoon`), the ticks (`BadTicks`), the width (`BadWidth`), spot within `maxDeviationTicks` of the TWAP
    ///         (`PriceOffAverage`); then exit, swap (`InsufficientOutput`), the deviation again and spot in the new
    ///         range (`PriceOffAverage`, `OutOfRange`), mint, at most `LP_REBALANCE_SLIPPAGE_BPS` of value lost at the
    ///         TWAP (`RebalanceLoss`), for the operator the daily loss budget (`RebalanceBudget`), and the beta cap
    ///         (`AboveBetaCap`).
    ///         The daily budget: operator rebalances share one window of `LOSS_WINDOW` (24 h) that starts at the first
    ///         operator rebalance after the previous window ended. Each adds its loss at the TWAP (value before the
    ///         exit, uncollected fees included, minus value after the mint, never negative). The total may not exceed
    ///         `maxDailyLossBps` of the smaller of the value before the window's first rebalance and the value before
    ///         this one, so a withdrawal shrinks the budget and a deposit does not grow it. The owner's rebalances
    ///         skip the budget (they still face the 1% per-call guard) and do not count toward it.
    ///         The window is fixed, not sliding: around a window boundary the operator can lose one budget at the end
    ///         of one window and another at the start of the next, 2 x `maxDailyLossBps` in a short span (4% at the
    ///         default 200, 10% at the 500 maximum: about 2.5 h of 1% calls at a 900 s interval). Over time it is at
    ///         most one budget per 24 h.
    ///         The budget fails closed. After a large withdrawal mid-window the losses already booked can exceed the
    ///         smaller base, and every operator rebalance, even a lossless one, reverts `RebalanceBudget` until the
    ///         window ends; after a large deposit into a window that opened on a small vault, an honest rebalance's
    ///         swap fee can exceed the small budget. The owner can still rebalance.
    /// @param swapZeroForOne Sell token0 for token1 (true) or token1 for token0 (false).
    /// @param swapAmountIn The most to sell; 0 for no swap. The swap stops at the TWAP -/+ `maxDeviationTicks`.
    /// @param minSwapOut The least the swap must return, measured as the vault's balance increase.
    /// @param reasonHash The keeper's (or owner's) record of why; must not be zero.
    function rebalance(
        int24 lower,
        int24 upper,
        bool swapZeroForOne,
        uint256 swapAmountIn,
        uint256 minSwapOut,
        bytes32 reasonHash
    ) external nonReentrant {
        bool byOwner = msg.sender == owner;
        if (!byOwner) {
            if (msg.sender != operator) revert NotOperator();
            if (paused) revert IsPaused();
        }
        if (reasonHash == bytes32(0)) revert MissingReason();
        // The interval is a rate limit of at least 15 minutes; seconds of validator drift do not matter.
        // forge-lint: disable-next-line(block-timestamp)
        if (!byOwner && block.timestamp < lastRebalanceAt + params.minInterval) revert TooSoon();
        _rebalance(RebalanceArgs(lower, upper, swapZeroForOne, swapAmountIn, minSwapOut, reasonHash, !byOwner, 0, 0));
    }

    // ------------------------------------------------------------------------------------------------- callbacks

    /// @notice Pays the pool for the vault's own mint. Only the pool, only during that mint, and at most the ceilings
    ///         the mint set.
    /// @dev Not `nonReentrant`: it runs inside the vault's own guarded call. The one-shot flag is the guard.
    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata) external override {
        if (msg.sender != address(pool) || _callback != _CB_MINT) revert BadCallback();
        _callback = _CB_NONE;
        if (amount0Owed > _mintMax0 || amount1Owed > _mintMax1) revert BadCallback();
        if (amount0Owed > 0) token0.safeTransfer(msg.sender, amount0Owed);
        if (amount1Owed > 0) token1.safeTransfer(msg.sender, amount1Owed);
    }

    /// @notice Pays the pool for the vault's own exact-input swap. Only the pool, only during that swap, only in the
    ///         input token, and at most the input the vault offered.
    /// @dev Not `nonReentrant`: it runs inside the vault's own guarded call. The one-shot flag is the guard.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external override {
        if (msg.sender != address(pool) || _callback != _CB_SWAP) revert BadCallback();
        _callback = _CB_NONE;
        bool zeroForOne = _swapZeroForOne;
        (int256 deltaIn, int256 deltaOut) = zeroForOne ? (amount0Delta, amount1Delta) : (amount1Delta, amount0Delta);
        // Safe: deltaIn >= 0 is checked before the cast.
        // forge-lint: disable-next-line(unsafe-typecast)
        if (deltaIn < 0 || deltaOut > 0 || uint256(deltaIn) > _swapMaxIn) revert BadCallback();
        // forge-lint: disable-next-line(unsafe-typecast)
        if (deltaIn > 0) (zeroForOne ? token0 : token1).safeTransfer(msg.sender, uint256(deltaIn));
    }

    // ------------------------------------------------------------------------------------------------------- views

    function ticks() external view returns (int24 lower, int24 upper) {
        return (tickLower, tickUpper);
    }

    function position() external view returns (int24 lower, int24 upper, uint128 liquidity_) {
        return (tickLower, tickUpper, liquidity);
    }

    /// @notice What burning the position would return now, at the pool's spot price (fees not included).
    function positionAmounts() public view returns (uint256 amount0, uint256 amount1) {
        if (liquidity == 0) return (0, 0);
        (uint160 sqrtP,) = ClPoolLib.slot0Tick(pool);
        return _amountsAt(sqrtP);
    }

    /// @notice The vault's own token balances (not in the position).
    function idle() public view returns (uint256 amount0, uint256 amount1) {
        return (IERC20Minimal(token0).balanceOf(address(this)), IERC20Minimal(token1).balanceOf(address(this)));
    }

    function currentTick() external view returns (int24 tick) {
        (, tick) = ClPoolLib.slot0Tick(pool);
    }

    /// @notice The pool's mean tick over `twapWindow`. Reverts if the pool cannot answer for that window.
    function twapTick() public view returns (int24) {
        return ClPoolLib.twapTick(pool, twapWindow);
    }

    /// @notice The position plus the idle balances, in the stable token's raw units, at the TWAP price (rounded down).
    ///         Uncollected fees are not counted.
    function valueInStable() public view returns (uint256 value) {
        (value,) = _valueAtTwap(false);
    }

    function feesEarned() external view returns (uint256 fees0, uint256 fees1) {
        return (feesEarned0, feesEarned1);
    }

    // ---------------------------------------------------------------------------------------------------- internal

    /// @dev Pulls the owner's tokens (and wraps `msg.value`) and emits `Deposited`. No cap check: the caller does it.
    function _pullDeposit(uint256 a0, uint256 a1) internal {
        if (a0 == 0 && a1 == 0 && msg.value == 0) revert ZeroAmount();
        if (a0 > 0) token0.safeTransferFrom(msg.sender, address(this), a0);
        if (a1 > 0) token1.safeTransferFrom(msg.sender, address(this), a1);
        if (msg.value > 0) {
            if (wrappedNative == token0) a0 += msg.value;
            else if (wrappedNative == token1) a1 += msg.value;
            else revert NativeNotAccepted();
            IWrappedNative(wrappedNative).deposit{value: msg.value}();
        }
        emit Deposited(a0, a1);
    }

    /// @dev Rebalance steps 3-11 (the caller has checked the role, the reason and the interval). The TWAP is read once,
    ///      before the exit: the swap limit, both deviation checks and the loss guard all use that reading.
    function _rebalance(RebalanceArgs memory a) internal {
        Params memory p = params;
        // 3. ticks: on the grid, lower < upper, inside the tick bounds
        if (
            a.lower >= a.upper || a.lower < TickPrice.MIN_TICK || a.upper > TickPrice.MAX_TICK
                || a.lower % tickSpacing != 0 || a.upper % tickSpacing != 0
        ) revert BadTicks();
        // 4. width
        int256 width = int256(a.upper) - int256(a.lower);
        if (width < int256(uint256(p.minWidth)) || width > int256(uint256(p.maxWidth))) revert BadWidth();
        // 5. spot against the TWAP
        a.twap = twapTick();
        (uint160 sqrtP,) = ClPoolLib.slot0Tick(pool);
        _checkDeviation(sqrtP, a.twap, p.maxDeviationTicks);

        // 6. exit the old range (fees booked), measuring the value before it, fees included
        int24 oldLower = tickLower;
        int24 oldUpper = tickUpper;
        _exitMeasuringValue(a);

        // 7. swap, never past TWAP -/+ maxDeviationTicks
        if (a.amountIn > 0) _guardedSwap(a.zeroForOne, a.amountIn, a.minOut, a.twap, p.maxDeviationTicks);

        // 8. the price after the swap, compared as a sqrt price (see `_checkDeviation`)
        (sqrtP,) = ClPoolLib.slot0Tick(pool);
        _checkDeviation(sqrtP, a.twap, p.maxDeviationTicks);
        if (sqrtP < TickPrice.sqrtPriceX96AtTick(a.lower) || sqrtP >= TickPrice.sqrtPriceX96AtTick(a.upper)) {
            revert OutOfRange();
        }

        _mintAndRecord(a, sqrtP, oldLower, oldUpper);
    }

    /// @dev Exits the position and sets `a.valueBefore`: the holdings before the exit (idle plus the position split
    ///      at the cached TWAP) plus the fees the exit collected (owed and accrued, measured by `_exitPosition`),
    ///      all valued at the cached TWAP, rounded down once. Counting the fees here, as `valueAfter` does once they
    ///      are idle, keeps an operator from spending the vault's uncollected fee income on top of the 1% guard and
    ///      the daily budget. The fees come from the exit itself, so no `burn(0)` poke and `positions()` read is needed.
    function _exitMeasuringValue(RebalanceArgs memory a) internal {
        uint160 sqrtTwap = TickPrice.sqrtPriceX96AtTick(a.twap);
        (uint256 h0, uint256 h1) = _holdingsAt(sqrtTwap);
        (,, uint256 fees0, uint256 fees1) = _exitPosition();
        a.valueBefore = VeltraClMath.stableValue(sqrtTwap, h0 + fees0, h1 + fees1, stableIsToken0);
    }

    /// @dev Rebalance steps 9-11: mint what the balances fund at `sqrtP`, less 1 bps (the balances are the pool's
    ///      ceilings), check the loss against the value before the exit (same TWAP, both rounded down), check the beta
    ///      cap on the conservative (rounded-up) value, record and emit.
    function _mintAndRecord(RebalanceArgs memory a, uint160 sqrtP, int24 oldLower, int24 oldUpper) internal {
        uint128 liq;
        uint256 used0;
        uint256 used1;
        {
            (uint256 b0, uint256 b1) = idle();
            uint256 funded = VeltraClMath.liquidityForAmounts(
                sqrtP, TickPrice.sqrtPriceX96AtTick(a.lower), TickPrice.sqrtPriceX96AtTick(a.upper), b0, b1
            );
            // Safe: at most the uint128 that liquidityForAmounts returned.
            // forge-lint: disable-next-line(unsafe-typecast)
            liq = uint128(funded * MINT_BPS / 10_000);
            (used0, used1) = _mintPosition(a.lower, a.upper, liq, b0, b1);
        }
        (uint256 valueAfter,) = _valueAt(TickPrice.sqrtPriceX96AtTick(a.twap), false);
        if (valueAfter < a.valueBefore * (10_000 - LP_REBALANCE_SLIPPAGE_BPS) / 10_000) {
            revert RebalanceLoss(a.valueBefore, valueAfter);
        }
        if (a.budgeted) _chargeLossBudget(a.valueBefore, valueAfter);
        _checkBetaCap();
        lastRebalanceAt = block.timestamp;
        emit Rebalanced(oldLower, oldUpper, a.lower, a.upper, liq, used0, used1, a.reasonHash);
    }

    /// @dev Adds an operator rebalance's loss to the 24 h window (opening a new window first if the last one ended)
    ///      and reverts `RebalanceBudget` if the window's total passes the budget. See `rebalance`.
    function _chargeLossBudget(uint256 valueBefore, uint256 valueAfter) internal {
        uint256 start = lossWindowStart;
        uint256 lost = lossInWindow;
        uint256 base = lossWindowValue;
        // forge-lint: disable-next-line(block-timestamp)
        if (start == 0 || block.timestamp >= start + LOSS_WINDOW) {
            start = block.timestamp;
            lost = 0;
            base = valueBefore;
            lossWindowStart = start;
            lossWindowValue = base;
        }
        if (valueAfter < valueBefore) lost += valueBefore - valueAfter;
        uint256 budget = (valueBefore < base ? valueBefore : base) * params.maxDailyLossBps / 10_000;
        if (lost > budget) revert RebalanceBudget(lost, budget);
        lossInWindow = lost;
    }

    /// @dev Reverts `PriceOffAverage` unless `sqrtAt(twap - maxDev) <= sqrtP < sqrtAt(twap + maxDev + 1)`, which is
    ///      `|tick - twap| <= maxDev` for `tick = floor(tick of sqrtP)`. Read from the price, not from `slot0.tick`: a
    ///      V3 swap that ends exactly on an initialized tick going down reports `tick - 1`, which would fail by one at
    ///      random although the price is exactly at the limit.
    function _checkDeviation(uint160 sqrtP, int24 twap, uint24 maxDev) internal pure {
        int256 lo = int256(twap) - int256(uint256(maxDev));
        int256 hi = int256(twap) + int256(uint256(maxDev)) + 1;
        // Safe: each cast is inside the tick bounds by its guard.
        // forge-lint: disable-start(unsafe-typecast)
        if (lo > TickPrice.MIN_TICK && sqrtP < TickPrice.sqrtPriceX96AtTick(int24(lo))) revert PriceOffAverage();
        if (hi <= TickPrice.MAX_TICK && sqrtP >= TickPrice.sqrtPriceX96AtTick(int24(hi))) revert PriceOffAverage();
        // forge-lint: disable-end(unsafe-typecast)
    }

    /// @dev Exact-input swap of up to `amountIn` with the price limit at `twap - maxDev` (selling token0) or
    ///      `twap + maxDev` (selling token1), kept inside the pool's valid range. If spot is already at or past the
    ///      limit nothing is traded. Reverts `InsufficientOutput` if the vault's balance of the output token grew by
    ///      less than `minOut`.
    function _guardedSwap(bool zeroForOne, uint256 amountIn, uint256 minOut, int24 twap, uint24 maxDev) internal {
        int256 limitTick = zeroForOne ? int256(twap) - int256(uint256(maxDev)) : int256(twap) + int256(uint256(maxDev));
        if (limitTick <= TickPrice.MIN_TICK) limitTick = TickPrice.MIN_TICK + 1;
        if (limitTick >= TickPrice.MAX_TICK) limitTick = TickPrice.MAX_TICK - 1;
        // Safe: clamped into (MIN_TICK, MAX_TICK) on the lines above.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint160 limit = TickPrice.sqrtPriceX96AtTick(int24(limitTick));
        (uint160 sqrtP,) = ClPoolLib.slot0Tick(pool);
        address tokenOut = zeroForOne ? token1 : token0;
        uint256 before = IERC20Minimal(tokenOut).balanceOf(address(this));
        if (zeroForOne ? sqrtP > limit : sqrtP < limit) _swapExactIn(zeroForOne, amountIn, limit);
        uint256 got = IERC20Minimal(tokenOut).balanceOf(address(this)) - before;
        if (got < minOut) revert InsufficientOutput();
    }

    /// @dev Valid: `2 * tickSpacing <= minWidth <= maxWidth <= MAX_WIDTH`, both widths multiples of the spacing,
    ///      `minInterval >= MIN_INTERVAL_FLOOR`, `1 <= maxDeviationTicks <= MAX_DEVIATION_CAP` and
    ///      `MIN_DAILY_LOSS_BPS <= maxDailyLossBps <= MAX_DAILY_LOSS_BPS`.
    function _setParams(Params memory p) internal {
        // Safe: tickSpacing > 0 (checked in the constructor).
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 s = uint256(int256(tickSpacing));
        if (
            p.minWidth < 2 * s || p.maxWidth < p.minWidth || p.maxWidth > MAX_WIDTH || p.minWidth % s != 0
                || p.maxWidth % s != 0 || p.minInterval < MIN_INTERVAL_FLOOR || p.maxDeviationTicks == 0
                || p.maxDeviationTicks > MAX_DEVIATION_CAP || p.maxDailyLossBps < MIN_DAILY_LOSS_BPS
                || p.maxDailyLossBps > MAX_DAILY_LOSS_BPS
        ) revert BadParams();
        params = p;
        emit ParamsChanged(p);
    }

    /// @dev Reverts `AboveBetaCap` if an upper bound of the vault's value is above the factory's cap, so a vault can
    ///      never pass while really worth more than the cap. The bound rounds every floor up: the average
    ///      tick (see `_valueAtTwap`), each position amount + 1 raw unit (the split floors each side), and the result + 1
    ///      when any non-stable amount was converted (the conversion floors). Idle stable-only balances are exact.
    function _checkBetaCap() internal view {
        (uint256 value, bool rounded) = _valueAtTwap(true);
        if (rounded) value += 1;
        if (value > ILPVaultFactory(factory).betaCapStable()) revert AboveBetaCap();
    }

    /// @dev The value at the TWAP price, and whether any non-stable amount was converted (so rounded down). See
    ///      `_valueAt`. `twapTick` rounds the average down. With the stable as token0 a lower tick values the other token
    ///      higher, so that is already an upper bound; with the stable as token1 it values it lower, so the upper bound
    ///      uses the next tick.
    function _valueAtTwap(bool upperBound) internal view returns (uint256 value, bool rounded) {
        int24 tick = twapTick();
        if (upperBound && !stableIsToken0 && tick < TickPrice.MAX_TICK) ++tick;
        return _valueAt(TickPrice.sqrtPriceX96AtTick(tick), upperBound);
    }

    /// @dev Idle balances plus the position, valued at `sqrtP`. The position is also split into amounts at `sqrtP`, so
    ///      the spot price changes nothing. With `upperBound`, each position amount is rounded up by one raw unit.
    function _valueAt(uint160 sqrtP, bool upperBound) internal view returns (uint256 value, bool rounded) {
        (uint256 a0, uint256 a1) = _holdingsAt(sqrtP);
        if (upperBound && liquidity > 0) {
            a0 += 1;
            a1 += 1;
        }
        value = VeltraClMath.stableValue(sqrtP, a0, a1, stableIsToken0);
        rounded = stableIsToken0 ? a1 > 0 : a0 > 0;
    }

    /// @dev Idle balances plus the position's amounts at `sqrtP` (rounded down). Uncollected fees are not included.
    function _holdingsAt(uint160 sqrtP) internal view returns (uint256 a0, uint256 a1) {
        (a0, a1) = idle();
        if (liquidity > 0) {
            (uint256 p0, uint256 p1) = _amountsAt(sqrtP);
            a0 += p0;
            a1 += p1;
        }
    }

    /// @dev The position's token amounts at `sqrtP`, rounded down.
    function _amountsAt(uint160 sqrtP) internal view returns (uint256, uint256) {
        return VeltraClMath.amountsForLiquidity(
            sqrtP, TickPrice.sqrtPriceX96AtTick(tickLower), TickPrice.sqrtPriceX96AtTick(tickUpper), liquidity
        );
    }

    /// @dev Burns all liquidity, collects everything owed into the vault, books the fees and clears the position.
    ///      The collected amounts are the vault's measured balance increases (not the pool's reported numbers); fees
    ///      are collected minus the principal `burn` reports, per token (never negative). No price is read.
    function _exitPosition() internal returns (uint256 amount0, uint256 amount1, uint256 fees0, uint256 fees1) {
        int24 lower = tickLower;
        int24 upper = tickUpper;
        uint128 liq = liquidity;
        if (lower == upper) return (0, 0, 0, 0); // no position recorded (_mintPosition enforces lower < upper)
        tickLower = 0;
        tickUpper = 0;
        liquidity = 0;

        uint256 principal0;
        uint256 principal1;
        if (liq > 0) (principal0, principal1) = ClPoolLib.burn(pool, lower, upper, liq);
        (uint256 before0, uint256 before1) = idle();
        ClPoolLib.collect(pool, address(this), lower, upper, type(uint128).max, type(uint128).max);
        (uint256 after0, uint256 after1) = idle();
        // saturating, so an odd token can never make exit revert here
        amount0 = after0 > before0 ? after0 - before0 : 0;
        amount1 = after1 > before1 ? after1 - before1 : 0;
        fees0 = amount0 > principal0 ? amount0 - principal0 : 0;
        fees1 = amount1 > principal1 ? amount1 - principal1 : 0;
        feesEarned0 += fees0;
        feesEarned1 += fees1;
    }

    /// @dev Adds `liquidity_` in [lower, upper] from the vault's idle balances and records the range. The pool may
    ///      ask for at most `max0` / `max1` (else the callback reverts `BadCallback`). Reverts `BadTicks` for a range
    ///      that is empty, off the spacing grid or outside the tick bounds, and `PositionOpen` while a different range
    ///      is recorded (exit it first). Width and price checks are the caller's.
    function _mintPosition(int24 lower, int24 upper, uint128 liquidity_, uint256 max0, uint256 max1)
        internal
        returns (uint256 amount0, uint256 amount1)
    {
        if (
            lower >= upper || lower < TickPrice.MIN_TICK || upper > TickPrice.MAX_TICK || lower % tickSpacing != 0
                || upper % tickSpacing != 0
        ) revert BadTicks();
        if (liquidity_ == 0) revert ZeroAmount();
        // One position at a time: `exit` burns `liquidity` on the recorded range, so liquidity on any other range
        // would be stranded. Adding to the same range is fine.
        if (tickLower != tickUpper && (lower != tickLower || upper != tickUpper)) revert PositionOpen();
        tickLower = lower;
        tickUpper = upper;
        liquidity += liquidity_;
        _callback = _CB_MINT;
        _mintMax0 = max0;
        _mintMax1 = max1;
        (amount0, amount1) = ClPoolLib.mint(pool, address(this), lower, upper, liquidity_, "");
        _callback = _CB_NONE;
        _mintMax0 = 0;
        _mintMax1 = 0;
    }

    /// @dev Exact-input swap of up to `amountIn` in the pool, stopping at `sqrtPriceLimitX96`, with the vault as
    ///      recipient. Returns the input actually paid and the output received (from the pool's balance deltas).
    function _swapExactIn(bool zeroForOne, uint256 amountIn, uint160 sqrtPriceLimitX96)
        internal
        returns (uint256 spent, uint256 received)
    {
        _callback = _CB_SWAP;
        _swapZeroForOne = zeroForOne;
        _swapMaxIn = amountIn;
        (int256 d0, int256 d1) = ClPoolLib.swap(pool, address(this), zeroForOne, amountIn, sqrtPriceLimitX96, "");
        _callback = _CB_NONE;
        _swapZeroForOne = false;
        _swapMaxIn = 0;
        (int256 dIn, int256 dOut) = zeroForOne ? (d0, d1) : (d1, d0);
        // Safe: each cast is guarded by its sign test. The vault paid only what the callback allowed (0..amountIn).
        // These are the pool's reported deltas; the rebalance's `minSwapOut` check measures the balance instead.
        // forge-lint: disable-start(unsafe-typecast)
        spent = dIn > 0 ? uint256(dIn) : 0;
        received = dOut < 0 ? uint256(-dOut) : 0;
        // forge-lint: disable-end(unsafe-typecast)
    }
}
