// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// ###################################################################################################################
// #  NOT AUDITED. Used by VeltraProbe (never deployed, eth_call only) and VeltraTrenchVault (unaudited beta on      #
// #  Robinhood Chain, with the beta cap set by its factory). Wider use needs an independent security audit.         #
// ###################################################################################################################
//
// ETH <-> token swaps made directly in the pool, with no router, on Uniswap V3 or v4 (Robinhood Chain), and one-sided
// ETH liquidity on V3. Which parts were adapted, and from where, is listed in NOTICE.md.
// Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

import {IERC20Minimal} from "../IERC20Minimal.sol";
import {RobinhoodChain} from "../RobinhoodChain.sol";
import {SafeTokenLib} from "../SafeTokenLib.sol";
import {
    BalanceDeltaLib,
    IPoolManager,
    IUniV3Factory,
    IUniV3PoolLiquidity,
    IUnlockCallback,
    IV3Pool,
    IWETH,
    PoolIdLib,
    PoolKey,
    SwapParams
} from "./IUniswapMinimal.sol";

/// @title PoolRoutes
/// @notice Exact-input swaps between WETH held by this contract and one token, and one-sided ETH liquidity.
///         - A V3 pool is only ever the one the official factory returns, and only that pool may call back during
///           the swap or mint. A caller cannot route through a pool it deployed.
///         - A v4 pool always lives in the official PoolManager; its hook must pass `_hookAllowed`.
///         - The ETH side is always held as WETH. A v4 pool priced in native ETH is paid by unwrapping, and native
///           ETH received is wrapped again.
///         - What a swap spends and returns is measured from this contract's balances, never taken from the pool's
///           word.
///         - Liquidity is for V3 pools only (a v4 route reverts with `BadRoute`), and adding it may only spend ETH:
///           the token balance must not decrease (`NotOneSided`).
abstract contract PoolRoutes is IUnlockCallback {
    using SafeTokenLib for address;

    // Official deployments on Robinhood Chain.
    address internal constant WETH = RobinhoodChain.WETH;
    IPoolManager internal constant POOL_MANAGER = IPoolManager(RobinhoodChain.V4_POOL_MANAGER);
    address internal constant UNI_V3_FACTORY = RobinhoodChain.V3_FACTORY;

    /// @dev Price limits one step inside the protocol's bounds, i.e. "no limit" for an exact-input swap.
    uint160 internal constant MIN_SQRT_PRICE_LIMIT = 4_295_128_739 + 1;
    uint160 internal constant MAX_SQRT_PRICE_LIMIT =
        1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342 - 1;

    /// @dev The only `unlockCallback` action.
    uint8 internal constant ACTION_SWAP = 0;

    /// @dev v4 StateLibrary layout: the PoolManager's `pools` mapping is at slot 6; a pool's slot0 is its first word.
    uint256 internal constant V4_POOLS_SLOT = 6;

    /// @dev The API and stored routes use these numbers: UniV3 is 0, UniV4 is 1.
    enum Venue {
        UniV3,
        UniV4
    }

    /// @notice An ETH / token pool.
    /// @param fee Uniswap fee tier.
    /// @param tickSpacing v4 only: part of the pool's key. Unused for V3.
    /// @param hooks v4 only: the pool's hook contract (address(0) for none).
    /// @param native v4 only: the pool holds native ETH rather than WETH.
    struct Route {
        Venue venue;
        address token;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
        bool native;
    }

    error BadRoute();
    error BadAmount();
    error HookNotAllowed(address hooks);
    error NotPool();
    error NotPoolManager();
    error UnknownAction(uint8 action);
    error InsufficientOutput(uint256 got, uint256 minOut);
    error BadRange();
    error BadPoolState();
    error NotOneSided(uint256 tokenBefore, uint256 tokenAfter);
    error BalanceDecreased(address token);

    /// @dev The only address allowed to call `uniswapV3SwapCallback`, set for the length of one V3 swap.
    address private _expectedPool;

    /// @notice Whether a v4 pool with this hook may be used.
    function _hookAllowed(address hooks) internal view virtual returns (bool);

    // ------------------------------------------------------------------------------------------------ pools

    function _sorted(address a, address b) internal pure returns (address, address) {
        return a < b ? (a, b) : (b, a);
    }

    /// @dev This contract's balance of `token`.
    function _balance(address token) internal view returns (uint256) {
        return IERC20Minimal(token).balanceOf(address(this));
    }

    /// @notice The V3 pool for a route, as the official factory reports it. Reverts if there is none.
    function _v3Pool(Route memory r) internal view returns (address pool) {
        if (r.venue != Venue.UniV3 || r.token == address(0) || r.token == WETH) revert BadRoute();
        (address a, address b) = _sorted(r.token, WETH);
        pool = IUniV3Factory(UNI_V3_FACTORY).getPool(a, b, r.fee);
        if (pool == address(0)) revert BadRoute();
    }

    /// @notice The v4 pool key for a route. The ETH side is native ETH (address 0) or WETH.
    function _v4Key(Route memory r) internal view returns (PoolKey memory key) {
        if (r.venue != Venue.UniV4 || r.token == address(0) || r.token == WETH) revert BadRoute();
        if (!_hookAllowed(r.hooks)) revert HookNotAllowed(r.hooks);
        (address c0, address c1) = _sorted(r.native ? address(0) : WETH, r.token);
        key = PoolKey({currency0: c0, currency1: c1, fee: r.fee, tickSpacing: r.tickSpacing, hooks: r.hooks});
    }

    /// @notice The PoolManager storage slot of a v4 route's slot0 (`keccak256(abi.encode(poolId, 6))`).
    function _v4StateSlot(Route memory r) internal view returns (bytes32) {
        return keccak256(abi.encode(PoolIdLib.toId(_v4Key(r)), V4_POOLS_SLOT));
    }

    /// @notice The pool's current sqrt price (Q64.96, token1 per token0) and tick, read now.
    /// @dev V3: only the first two words of `slot0()` are decoded. v4: read with `extsload`; slot0 packs sqrtPriceX96 in
    ///      the low 160 bits and the tick in the next 24. An uninitialised v4 pool reads as zero.
    function _slot0(Route memory r) internal view returns (uint160 sqrtPriceX96, int24 tick) {
        if (r.venue == Venue.UniV4) {
            uint256 word = uint256(POOL_MANAGER.extsload(_v4StateSlot(r)));
            // Truncation is the point: these casts cut the packed slot0 word into its fields.
            // forge-lint: disable-next-line(unsafe-typecast)
            sqrtPriceX96 = uint160(word);
            // forge-lint: disable-next-line(unsafe-typecast)
            tick = int24(uint24(word >> 160));
        } else {
            (bool ok, bytes memory ret) = _v3Pool(r).staticcall(abi.encodeWithSignature("slot0()"));
            if (!ok || ret.length < 64) revert BadPoolState();
            (sqrtPriceX96, tick) = abi.decode(ret, (uint160, int24));
        }
    }

    // ------------------------------------------------------------------------------------------------ swaps

    /// @notice Swaps up to `amountIn` of WETH for the token (`buy`) or of the token for WETH. A pool that runs out
    ///         of liquidity takes only part of it. Returns what this contract's balance of the input lost (`spent`)
    ///         and its balance of the output gained (`got`), and reverts if `got` is below `minOut`.
    function _swap(Route memory r, bool buy, uint256 amountIn, uint256 minOut)
        internal
        returns (uint256 spent, uint256 got)
    {
        if (r.token == address(0) || r.token == WETH) revert BadRoute();
        // v4 deltas are int128.
        if (amountIn == 0 || amountIn > uint256(uint128(type(int128).max))) revert BadAmount();
        (address tokenIn, address tokenOut) = buy ? (WETH, r.token) : (r.token, WETH);
        uint256 inBefore = _balance(tokenIn);
        uint256 outBefore = _balance(tokenOut);
        if (r.venue == Venue.UniV4) {
            POOL_MANAGER.unlock(abi.encode(ACTION_SWAP, abi.encode(r, buy, amountIn)));
        } else {
            address pool = _v3Pool(r);
            bool zeroForOne = tokenIn < tokenOut;
            _expectedPool = pool;
            IV3Pool(pool)
                .swap(
                    address(this),
                    zeroForOne,
                    // casting to 'int256' is safe because amountIn <= type(int128).max (checked above)
                    // forge-lint: disable-next-line(unsafe-typecast)
                    int256(amountIn),
                    zeroForOne ? MIN_SQRT_PRICE_LIMIT : MAX_SQRT_PRICE_LIMIT,
                    ""
                );
            _expectedPool = address(0);
        }
        got = _balance(tokenOut) - outBefore;
        if (got < minOut) revert InsufficientOutput(got, minOut);
        uint256 inAfter = _balance(tokenIn);
        spent = inAfter < inBefore ? inBefore - inAfter : 0;
    }

    /// @notice V3 swap callback: pays the pool what it is owed. Only the pool of the swap in progress may call it.
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata) external {
        address pool = msg.sender;
        if (pool == address(0) || pool != _expectedPool) revert NotPool();
        // casting to 'uint256' is safe because each delta is checked to be positive first
        // forge-lint: disable-next-line(unsafe-typecast)
        if (amount0Delta > 0) IV3Pool(pool).token0().safeTransfer(pool, uint256(amount0Delta));
        // forge-lint: disable-next-line(unsafe-typecast)
        if (amount1Delta > 0) IV3Pool(pool).token1().safeTransfer(pool, uint256(amount1Delta));
    }

    // ------------------------------------------------------------------------------------------------ liquidity

    /// @notice Adds `liquidity` to this contract's position in [lower, upper) of the route's V3 pool, paying only ETH.
    ///         Returns the ETH spent, measured from the balance. Reverts with `NotOneSided` if the token balance went
    ///         down, i.e. the range needed any token.
    /// @dev Positions are keyed by range alone, so a caller must not open the same range twice if it wants to track
    ///      them apart.
    function _addLiquidity(Route memory r, int24 lower, int24 upper, uint128 liquidity)
        internal
        returns (uint256 nativeUsed)
    {
        if (lower >= upper) revert BadRange();
        // The pools take at most int128-sized liquidity, and revert above it without a reason.
        if (liquidity == 0 || liquidity > uint128(type(int128).max)) revert BadAmount();
        uint256 tokenBefore = _balance(r.token);
        uint256 nativeBefore = _balance(WETH);
        address pool = _v3Pool(r);
        _expectedPool = pool;
        IUniV3PoolLiquidity(pool).mint(address(this), lower, upper, liquidity, "");
        _expectedPool = address(0);
        uint256 tokenAfter = _balance(r.token);
        if (tokenAfter < tokenBefore) revert NotOneSided(tokenBefore, tokenAfter);
        uint256 nativeAfter = _balance(WETH);
        nativeUsed = nativeAfter < nativeBefore ? nativeBefore - nativeAfter : 0;
    }

    /// @notice Removes `liquidity` from this contract's position in [lower, upper) and collects what it is owed
    ///         (principal and fees). `liquidity == 0` collects the fees only. Returns what the ETH (WETH) and token
    ///         balances gained; reverts with `BalanceDecreased` if either went down.
    /// @param nativeOnly Collect the ETH side without any call into the token, for a token that blocks transfers, which
    ///        would otherwise lock the ETH in the position too. The token side stays owed in the pool.
    function _removeLiquidity(Route memory r, int24 lower, int24 upper, uint128 liquidity, bool nativeOnly)
        internal
        returns (uint256 nativeOut, uint256 tokenOut)
    {
        if (lower >= upper) revert BadRange();
        uint256 tokenBefore = nativeOnly ? 0 : _balance(r.token);
        uint256 nativeBefore = _balance(WETH);
        address pool = _v3Pool(r);
        uint128 req0 = type(uint128).max;
        uint128 req1 = req0;
        if (nativeOnly) {
            if (r.token < WETH) req0 = 0;
            else req1 = 0;
        }
        IUniV3PoolLiquidity(pool).burn(lower, upper, liquidity);
        IUniV3PoolLiquidity(pool).collect(address(this), lower, upper, req0, req1);
        uint256 nativeAfter = _balance(WETH);
        if (nativeAfter < nativeBefore) revert BalanceDecreased(WETH);
        nativeOut = nativeAfter - nativeBefore;
        if (!nativeOnly) {
            uint256 tokenAfter = _balance(r.token);
            if (tokenAfter < tokenBefore) revert BalanceDecreased(r.token);
            tokenOut = tokenAfter - tokenBefore;
        }
    }

    /// @notice V3 mint callback: pays the pool what the mint costs. Only the pool of the mint in progress may call it.
    ///         Paying a token is allowed here; `_addLiquidity` then reverts the whole add.
    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata) external {
        address pool = msg.sender;
        if (pool == address(0) || pool != _expectedPool) revert NotPool();
        if (amount0Owed > 0) IV3Pool(pool).token0().safeTransfer(pool, amount0Owed);
        if (amount1Owed > 0) IV3Pool(pool).token1().safeTransfer(pool, amount1Owed);
    }

    // ------------------------------------------------------------------------------------------------ v4

    /// @notice Runs inside `POOL_MANAGER.unlock`, for a swap (action 0).
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(POOL_MANAGER)) revert NotPoolManager();
        (uint8 action, bytes memory inner) = abi.decode(data, (uint8, bytes));
        if (action == ACTION_SWAP) _v4Swap(inner);
        else revert UnknownAction(action);
        return "";
    }

    function _v4Swap(bytes memory inner) private {
        (Route memory r, bool buy, uint256 amountIn) = abi.decode(inner, (Route, bool, uint256));
        PoolKey memory key = _v4Key(r);
        address currencyIn = buy ? (r.native ? address(0) : WETH) : r.token;
        bool zeroForOne = currencyIn == key.currency0;
        int256 delta = POOL_MANAGER.swap(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                // casting to 'int256' is safe because _swap checked amountIn <= type(int128).max
                // forge-lint: disable-next-line(unsafe-typecast)
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? MIN_SQRT_PRICE_LIMIT : MAX_SQRT_PRICE_LIMIT
            }),
            ""
        );
        _settleDelta(key, delta);
    }

    function _settleDelta(PoolKey memory key, int256 delta) private {
        (int128 amount0, int128 amount1) = BalanceDeltaLib.unpack(delta);
        _settleOrTake(key.currency0, amount0);
        _settleOrTake(key.currency1, amount1);
    }

    /// @dev Pays what this contract owes the PoolManager (`amount < 0`) or takes what it is owed (`amount > 0`).
    ///      Native ETH is paid by unwrapping WETH, and native ETH taken is wrapped, so only WETH is ever held.
    function _settleOrTake(address currency, int128 amount) private {
        if (amount < 0) {
            // casting to 'uint128' is safe because -amount is positive (and -type(int128).min reverts)
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 owed = uint256(uint128(-amount));
            if (currency == address(0)) {
                IWETH(WETH).withdraw(owed);
                // Anyone can leave another currency synced earlier in the transaction; `settle` then refuses native ETH.
                POOL_MANAGER.sync(address(0));
                POOL_MANAGER.settle{value: owed}();
            } else {
                POOL_MANAGER.sync(currency);
                currency.safeTransfer(address(POOL_MANAGER), owed);
                POOL_MANAGER.settle();
            }
        } else if (amount > 0) {
            // casting to 'uint128' is safe because amount is positive
            // forge-lint: disable-next-line(unsafe-typecast)
            uint256 due = uint256(uint128(amount));
            POOL_MANAGER.take(currency, address(this), due);
            if (currency == address(0)) IWETH(WETH).deposit{value: due}();
        }
    }
}
