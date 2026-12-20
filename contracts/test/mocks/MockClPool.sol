// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {TickPrice} from "../../src/TickPrice.sol";
import {VeltraClMath} from "../../src/lp/VeltraClMath.sol";
import {IClMintCallback, IClSwapCallback} from "../../src/lp/IClPool.sol";
import {IERC20Minimal} from "../../src/IERC20Minimal.sol";

interface MockClPoolMintable {
    function mint(address to, uint256 amount) external;
}

/// @title MockClPool (TEST ONLY)
/// @notice A Uniswap V3 pool for LP vault tests: the same `mint`, `burn`, `collect`, `swap`, `slot0` and `observe` ABI
///         as the live pool, its callbacks, and real amounts from `VeltraClMath` and `TickPrice`.
///         ANYONE CAN SET ITS STATE. Never deploy it to a public network.
/// @dev Simplifications, all on purpose:
///      - Swaps are exact input only, with the pool's active liquidity held constant and no pool fee. Liquidity is constant
///        inside each range: a swap goes range by range (adjacent ranges are crossed), never trades past a funded range's edge, so
///        the pool never pays out more than its positions hold. With no active liquidity a swap moves the price, with
///        no trade, to the nearest funded range ahead and trades on; only with no funded range ahead does it move
///        freely to the limit, trading nothing (a test needs a separate deep-liquidity maker once the vault's range
///        is burned);
///        `setSwapRate` scales the output to model fee and slippage.
///      - Mint takes the rounded-down amounts plus one wei on each side the range holds (the real pool rounds up);
///        burn and collect give rounded-down amounts, so a round trip loses at most one wei per token.
///      - `accrueFees` mints the fee tokens to the pool, so both tokens must be `MockERC20`s. Fees are shared by all
///        positions pro rata to liquidity, in range or not.
///      - Its price moves only through `setPrice` and `swap`. `observe` answers the current tick unless
///        `setTwapTick` or `setTickCumulatives` says otherwise; `clearTwapTick` goes back to following spot. The hook
///        TWAP is the same for every window; use `setTickCumulatives` for window-dependent tests. To test a manipulated
///        spot against a steady TWAP, call `setTwapTick` first and then `setPrice` or `swap`. Mint and burn/collect on
///        unknown positions do not revert as the real pool might; `accrueFees` ignores range.
contract MockClPool {
    struct Position {
        uint128 liquidity;
        uint256 feeGrowth0Last;
        uint256 feeGrowth1Last;
        uint256 owed0;
        uint256 owed1;
    }

    enum TwapMode {
        CURRENT_TICK,
        HOOK,
        RAW_CUMULATIVES
    }

    uint256 internal constant Q128 = 1 << 128;
    uint256 internal constant RATE_DENOMINATOR = 10_000;

    /// @notice The feeProtocol value read from the main pool on Robinhood Chain (2026-12-16).
    uint8 public constant FEE_PROTOCOL = 68;

    address public immutable token0;
    address public immutable token1;
    int24 public immutable tickSpacing;
    uint24 public immutable fee;

    int56 public tickCumulativeThen;
    int56 public tickCumulativeNow;
    /// @notice Oldest time `observe` can answer for. 0 = unlimited history.
    uint256 public historyStart;
    bool public observeReverts;

    uint160 public sqrtPriceX96;
    int24 public tick;
    /// @notice Share of the curve's output the pool delivers on a swap, in basis points (10000 = all of it).
    uint256 public swapRateBps = RATE_DENOMINATOR;
    TwapMode public twapMode;
    int24 public twapTickHook;
    /// @notice Models V3's tick rule at an initialized tick: a down swap that ends exactly on a tick's sqrt price
    ///         reports `tick - 1`. Off by default (the mock reports the floor tick of the price).
    bool public downSwapEndsBelowBoundary;

    uint256 public feeGrowth0X128;
    uint256 public feeGrowth1X128;

    struct Range {
        int24 lower;
        int24 upper;
        bytes32 key;
    }

    Range[] private _ranges;
    mapping(bytes32 key => Position) public positions;
    bool private _locked;

    constructor(address token0_, address token1_, int24 tickSpacing_, uint24 fee_) {
        token0 = token0_;
        token1 = token1_;
        tickSpacing = tickSpacing_;
        fee = fee_;
        _setPrice(0);
    }

    // ----------------------------------------------------------------------------------------------- test hooks

    /// @notice Puts the pool at the exact price of `tick_`.
    function setPrice(int24 tick_) external {
        _setPrice(tick_);
    }

    /// @notice `observe` will average to `tick_` over any window.
    function setTwapTick(int24 tick_) external {
        twapTickHook = tick_;
        twapMode = TwapMode.HOOK;
    }

    /// @notice Back to the default: `observe` follows the current tick again.
    function clearTwapTick() external {
        twapMode = TwapMode.CURRENT_TICK;
    }

    /// @notice `observe` answers `now_` for zero seconds ago and `then_` for any other point.
    function setTickCumulatives(int56 then_, int56 now_) external {
        tickCumulativeThen = then_;
        tickCumulativeNow = now_;
        twapMode = TwapMode.RAW_CUMULATIVES;
    }

    function setHistoryStart(uint256 t) external {
        historyStart = t;
    }

    function setObserveReverts(bool value) external {
        observeReverts = value;
    }

    /// @notice Adds `f0` and `f1` of fees for the positions to collect. Mints the tokens to the pool (they must be
    ///         MockERC20s) and spreads them over all positions by liquidity. Reverts "L0" with no liquidity.
    function accrueFees(uint256 f0, uint256 f1) external {
        uint256 total = totalLiquidity();
        require(total > 0, "L0");
        if (f0 > 0) {
            MockClPoolMintable(token0).mint(address(this), f0);
            feeGrowth0X128 += VeltraClMath.mulDiv(f0, Q128, total);
        }
        if (f1 > 0) {
            MockClPoolMintable(token1).mint(address(this), f1);
            feeGrowth1X128 += VeltraClMath.mulDiv(f1, Q128, total);
        }
    }

    function setDownSwapEndsBelowBoundary(bool value) external {
        downSwapEndsBelowBoundary = value;
    }

    /// @notice Sets the share of the curve output delivered on swaps, in basis points (1..10000).
    function setSwapRate(uint256 bps) external {
        require(bps > 0 && bps <= RATE_DENOMINATOR, "RATE");
        swapRateBps = bps;
    }

    // ------------------------------------------------------------------------------------------------- reads

    /// @notice Liquidity of the positions whose range holds the current tick.
    function liquidity() public view returns (uint128 active) {
        for (uint256 i; i < _ranges.length; ++i) {
            Range storage r = _ranges[i];
            if (tick >= r.lower && tick < r.upper) active += positions[r.key].liquidity;
        }
    }

    /// @notice Liquidity of all positions, in range or not.
    function totalLiquidity() public view returns (uint256 total) {
        for (uint256 i; i < _ranges.length; ++i) {
            total += positions[_ranges[i].key].liquidity;
        }
    }

    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96_,
            int24 tick_,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint8 feeProtocol,
            bool unlocked
        )
    {
        return (sqrtPriceX96, tick, 7, 64, 64, FEE_PROTOCOL, !_locked);
    }

    function observe(uint32[] calldata secondsAgos)
        external
        view
        returns (int56[] memory tickCumulatives, uint160[] memory secondsPerLiquidityCumulativeX128s)
    {
        require(!observeReverts, "MockClPool: observe reverts");
        int256 avg = twapMode == TwapMode.HOOK ? int256(twapTickHook) : int256(tick);
        tickCumulatives = new int56[](secondsAgos.length);
        secondsPerLiquidityCumulativeX128s = new uint160[](secondsAgos.length);
        for (uint256 i; i < secondsAgos.length; ++i) {
            // "OLD" is Uniswap V3's message for a time before the oldest observation.
            // forge-lint: disable-next-line(block-timestamp)
            require(block.timestamp >= secondsAgos[i] && block.timestamp - secondsAgos[i] >= historyStart, "OLD");
            if (twapMode == TwapMode.RAW_CUMULATIVES) {
                tickCumulatives[i] = secondsAgos[i] == 0 ? tickCumulativeNow : tickCumulativeThen;
            } else {
                // Safe: |avg| <= 887272 and secondsAgos fits uint32, so the product fits int56.
                // forge-lint: disable-next-line(unsafe-typecast)
                tickCumulatives[i] = int56(-avg * int256(uint256(secondsAgos[i])));
            }
        }
    }

    // ------------------------------------------------------------------------------------------- pool actions

    /// @notice Same ABI as the live pool. Pulls the tokens through `uniswapV3MintCallback` on `msg.sender`; reverts
    ///         "IIA" if less arrives.
    function mint(address recipient, int24 tickLower, int24 tickUpper, uint128 amount, bytes calldata data)
        external
        lock
        returns (uint256 amount0, uint256 amount1)
    {
        require(amount > 0, "AMT");
        _checkTicks(tickLower, tickUpper);
        bytes32 key = _key(recipient, tickLower, tickUpper);
        Position storage pos = positions[key];
        if (pos.liquidity == 0 && pos.owed0 == 0 && pos.owed1 == 0 && !_known(key)) {
            _ranges.push(Range(tickLower, tickUpper, key));
        }
        _poke(pos);
        (amount0, amount1) = VeltraClMath.amountsForLiquidity(
            sqrtPriceX96, TickPrice.sqrtPriceX96AtTick(tickLower), TickPrice.sqrtPriceX96AtTick(tickUpper), amount
        );
        // the live pool rounds up: one extra wei on each side the range holds
        if (tick < tickUpper) amount0 += 1;
        if (tick >= tickLower) amount1 += 1;
        uint256 before0 = IERC20Minimal(token0).balanceOf(address(this));
        uint256 before1 = IERC20Minimal(token1).balanceOf(address(this));
        IClMintCallback(msg.sender).uniswapV3MintCallback(amount0, amount1, data);
        require(IERC20Minimal(token0).balanceOf(address(this)) >= before0 + amount0, "IIA");
        require(IERC20Minimal(token1).balanceOf(address(this)) >= before1 + amount1, "IIA");
        pos.liquidity += amount;
    }

    /// @notice Removes liquidity from the sender's range into owed tokens (collect pays them). 0 only refreshes fees.
    function burn(int24 tickLower, int24 tickUpper, uint128 amount)
        external
        lock
        returns (uint256 amount0, uint256 amount1)
    {
        Position storage pos = positions[_key(msg.sender, tickLower, tickUpper)];
        require(pos.liquidity >= amount, "LS");
        _poke(pos);
        if (amount > 0) {
            (amount0, amount1) = VeltraClMath.amountsForLiquidity(
                sqrtPriceX96, TickPrice.sqrtPriceX96AtTick(tickLower), TickPrice.sqrtPriceX96AtTick(tickUpper), amount
            );
            pos.liquidity -= amount;
            pos.owed0 += amount0;
            pos.owed1 += amount1;
        }
    }

    /// @notice Pays the sender's owed tokens to `recipient`, up to the requested amounts.
    function collect(
        address recipient,
        int24 tickLower,
        int24 tickUpper,
        uint128 amount0Requested,
        uint128 amount1Requested
    ) external lock returns (uint128 amount0, uint128 amount1) {
        Position storage pos = positions[_key(msg.sender, tickLower, tickUpper)];
        _poke(pos);
        // Safe: each value is capped by a uint128 request.
        // forge-lint: disable-start(unsafe-typecast)
        amount0 = uint128(pos.owed0 < amount0Requested ? pos.owed0 : amount0Requested);
        amount1 = uint128(pos.owed1 < amount1Requested ? pos.owed1 : amount1Requested);
        // forge-lint: disable-end(unsafe-typecast)
        pos.owed0 -= amount0;
        pos.owed1 -= amount1;
        if (amount0 > 0) require(IERC20Minimal(token0).transfer(recipient, amount0), "T0");
        if (amount1 > 0) require(IERC20Minimal(token1).transfer(recipient, amount1), "T1");
    }

    /// @notice Exact-input swap at the active liquidity (see the contract notes). Honours `sqrtPriceLimitX96`: the price
    ///         stops there and only the input needed to reach it is taken. The input is collected through
    ///         `uniswapV3SwapCallback` on `msg.sender`; reverts "IIA" if less arrives.
    function swap(
        address recipient,
        bool zeroForOne,
        int256 amountSpecified,
        uint160 sqrtPriceLimitX96,
        bytes calldata data
    ) external lock returns (int256 amount0, int256 amount1) {
        require(amountSpecified > 0, "AS");
        uint160 p = sqrtPriceX96;
        require(
            zeroForOne
                ? sqrtPriceLimitX96 < p && sqrtPriceLimitX96 > TickPrice.sqrtPriceX96AtTick(TickPrice.MIN_TICK)
                : sqrtPriceLimitX96 > p && sqrtPriceLimitX96 < TickPrice.sqrtPriceX96AtTick(TickPrice.MAX_TICK),
            "SPL"
        );
        // Safe: checked positive above.
        // forge-lint: disable-next-line(unsafe-typecast)
        (uint256 amountIn, uint256 amountOut) = _run(zeroForOne, uint256(amountSpecified), sqrtPriceLimitX96);
        amountOut = amountOut * swapRateBps / RATE_DENOMINATOR;

        return _settleSwap(recipient, zeroForOne, amountIn, amountOut, data);
    }

    /// @dev Pays the output, collects the input through the callback and checks it arrived.
    function _settleSwap(address recipient, bool zeroForOne, uint256 amountIn, uint256 amountOut, bytes calldata data)
        private
        returns (int256 amount0, int256 amount1)
    {
        // Safe: both amounts are far below 2^255 (they come from uint160 prices and uint128 liquidity).
        // forge-lint: disable-start(unsafe-typecast)
        (address tokenIn, address tokenOut) = zeroForOne ? (token0, token1) : (token1, token0);
        (amount0, amount1) =
            zeroForOne ? (int256(amountIn), -int256(amountOut)) : (-int256(amountOut), int256(amountIn));
        // forge-lint: disable-end(unsafe-typecast)
        uint256 before = IERC20Minimal(tokenIn).balanceOf(address(this));
        if (amountOut > 0) require(IERC20Minimal(tokenOut).transfer(recipient, amountOut), "TO");
        IClSwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);
        require(IERC20Minimal(tokenIn).balanceOf(address(this)) >= before + amountIn, "IIA");
    }

    // ------------------------------------------------------------------------------------------------ internal

    modifier lock() {
        require(!_locked, "LOK");
        _locked = true;
        _;
        _locked = false;
    }

    function _setPrice(int24 tick_) internal {
        sqrtPriceX96 = TickPrice.sqrtPriceX96AtTick(tick_);
        tick = tick_;
    }

    function _key(address owner, int24 tickLower, int24 tickUpper) private pure returns (bytes32) {
        return keccak256(abi.encodePacked(owner, tickLower, tickUpper));
    }

    function _known(bytes32 key) private view returns (bool) {
        for (uint256 i; i < _ranges.length; ++i) {
            if (_ranges[i].key == key) return true;
        }
        return false;
    }

    function _checkTicks(int24 lower, int24 upper) private view {
        require(lower < upper, "TLU");
        require(lower >= TickPrice.MIN_TICK && upper <= TickPrice.MAX_TICK, "TLM");
        require(lower % tickSpacing == 0 && upper % tickSpacing == 0, "TS");
    }

    /// @dev Moves the position's fees from the global accumulators into `owed`.
    function _poke(Position storage pos) private {
        if (pos.liquidity > 0) {
            pos.owed0 += VeltraClMath.mulDiv(pos.liquidity, feeGrowth0X128 - pos.feeGrowth0Last, Q128);
            pos.owed1 += VeltraClMath.mulDiv(pos.liquidity, feeGrowth1X128 - pos.feeGrowth1Last, Q128);
        }
        pos.feeGrowth0Last = feeGrowth0X128;
        pos.feeGrowth1Last = feeGrowth1X128;
    }

    /// @dev One constant-liquidity swap step toward `limit`. Returns the new price and the amounts in and out.
    function _step(uint160 p, uint160 limit, uint256 amountIn, bool zeroForOne, uint256 liq)
        private
        pure
        returns (uint160 newP, uint256 used, uint256 out)
    {
        if (zeroForOne ? limit >= p : limit <= p) return (p, 0, 0); // already at the edge of the active ranges
        uint256 num = liq << 96;
        if (zeroForOne) {
            // price falls: newP = L * 2^96 * p / (L * 2^96 + x * p), rounded up
            uint256 target = _ceilDiv(num, num / p + amountIn);
            if (target <= limit) {
                newP = limit;
                used = _ceilDiv(VeltraClMath.mulDiv(num, p - newP, p), newP);
                if (used > amountIn) used = amountIn;
            } else {
                // Safe: target > limit and target <= p (it only falls from p).
                // forge-lint: disable-next-line(unsafe-typecast)
                newP = uint160(target > p ? p : target);
                used = amountIn;
            }
            out = VeltraClMath.mulDiv(liq, p - newP, VeltraClMath.Q96);
        } else {
            // price rises: newP = p + y * 2^96 / L, rounded down
            uint256 target = uint256(p) + VeltraClMath.mulDiv(amountIn, VeltraClMath.Q96, liq);
            if (target >= limit) {
                newP = limit;
                used = VeltraClMath.mulDiv(liq, newP - p, VeltraClMath.Q96) + 1;
                if (used > amountIn) used = amountIn;
            } else {
                // Safe: target < limit < 2^160.
                // forge-lint: disable-next-line(unsafe-typecast)
                newP = uint160(target);
                used = amountIn;
            }
            out = VeltraClMath.mulDiv(num, newP - p, newP) / p;
        }
    }

    /// @dev Trades up to `amountIn` toward `limit`, range by range. Inside a funded range it trades at that range's
    ///      (constant) liquidity up to its edge, then goes on. Where no range is active it moves the price, without
    ///      trading, to the nearest funded range ahead (so the price never lands inside a funded range without
    ///      trading through it). Only when no funded range lies ahead at all does it move freely to `limit`.
    ///      Adjacent ranges are crossed; a range is never traded past its edge, so the pool pays out only what its
    ///      positions hold.
    function _run(bool zeroForOne, uint256 amountIn, uint160 limit) private returns (uint256 used, uint256 out) {
        uint256 remaining = amountIn;
        uint160 p = sqrtPriceX96;
        for (uint256 guard; guard < 2 * _ranges.length + 2 && remaining > 0 && p != limit; ++guard) {
            uint256 u;
            uint256 o;
            (p, u, o) = _advance(zeroForOne, p, remaining, limit);
            remaining -= u;
            used += u;
            out += o;
        }
        bool moved = p != sqrtPriceX96;
        sqrtPriceX96 = p;
        tick = _tickAtSqrtPrice(p);
        if (zeroForOne && moved && downSwapEndsBelowBoundary && TickPrice.sqrtPriceX96AtTick(tick) == p) tick -= 1;
    }

    /// @dev One leg of `_run`: a trade through the active liquidity to its edge or the limit, or a no-trade move to the
    ///      next funded range, or a free move to the limit when nothing is funded ahead.
    function _advance(bool zeroForOne, uint160 p, uint256 remaining, uint160 limit)
        private
        view
        returns (uint160 newP, uint256 used, uint256 out)
    {
        (uint256 liq, uint160 edge, bool found) = _ahead(zeroForOne, p);
        if (!found) return (limit, 0, 0);
        uint160 lim = zeroForOne ? (edge > limit ? edge : limit) : (edge < limit ? edge : limit);
        if (liq == 0) return (lim, 0, 0);
        return _step(p, lim, remaining, zeroForOne, liq);
    }

    /// @dev For a swap in a direction from sqrt price `p`: the liquidity active there and the nearest edge of the active
    ///      ranges ahead (down: the highest lower; up: the lowest upper). With none active, (0, entry of the nearest
    ///      funded range ahead, true), or (0, 0, false) if nothing is funded ahead. A range counts as active going down
    ///      for lower < p <= upper and going up for lower <= p < upper, so a price sitting on an edge trades into the
    ///      range on its far side.
    function _ahead(bool zeroForOne, uint160 p) private view returns (uint256 liq, uint160 edge, bool found) {
        uint160 next;
        for (uint256 i; i < _ranges.length; ++i) {
            Range storage r = _ranges[i];
            uint128 l = positions[r.key].liquidity;
            if (l == 0) continue;
            uint160 sLo = TickPrice.sqrtPriceX96AtTick(r.lower);
            uint160 sUp = TickPrice.sqrtPriceX96AtTick(r.upper);
            if (zeroForOne ? (sLo < p && p <= sUp) : (sLo <= p && p < sUp)) {
                liq += l;
                uint160 e = zeroForOne ? sLo : sUp;
                if (!found || (zeroForOne ? e > edge : e < edge)) edge = e;
                found = true;
            } else if (zeroForOne ? sUp < p : sLo > p) {
                uint160 e = zeroForOne ? sUp : sLo;
                if (next == 0 || (zeroForOne ? e > next : e < next)) next = e;
            }
        }
        if (!found && next != 0) return (0, next, true);
    }

    function _ceilDiv(uint256 a, uint256 b) private pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }

    /// @dev The largest tick whose sqrt price is at most `sqrtP` (binary search over `TickPrice`).
    function _tickAtSqrtPrice(uint160 sqrtP) private pure returns (int24) {
        int256 lo = TickPrice.MIN_TICK;
        int256 hi = TickPrice.MAX_TICK;
        while (lo < hi) {
            int256 mid = lo + (hi - lo + 1) / 2;
            // Safe: mid is within [MIN_TICK, MAX_TICK].
            // forge-lint: disable-next-line(unsafe-typecast)
            if (TickPrice.sqrtPriceX96AtTick(int24(mid)) <= sqrtP) lo = mid;
            else hi = mid - 1;
        }
        // Safe: lo is within [MIN_TICK, MAX_TICK].
        // forge-lint: disable-next-line(unsafe-typecast)
        return int24(lo);
    }
}
