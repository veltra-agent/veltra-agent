// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// NOT AUDITED. Written for Veltra from scratch; no GPL code (see NOTICE.md).

/// @title TickPrice
/// @notice Concentrated-liquidity tick math: 1.0001^tick in Q128, and sqrt(1.0001^tick) in Q96.
/// @dev Both functions use the bit method: for each set bit i of |tick|, multiply a Q128 accumulator by the constant
///      1.0001^(-2^i) (or its square root) and truncate (`(r * c) >> 128`); the result is 1.0001^-|tick|, inverted for
///      positive ticks. Every constant comes from `script/gen_tick_constants.py`, which computes it with Python's
///      `decimal` (round to nearest) and writes the shared vectors in `test/fixtures/tick_vectors.json`.
///      `--check` confirms that the lines below are the generated ones. No constant was taken from another codebase.
library TickPrice {
    /// @notice |tick| bound of `ratioX128`: 1.0001^443636 is about 2^64, so the Q128 result stays below 2^193.
    int24 internal constant MAX_ABS_TICK = 443_636;
    /// @notice Tick bounds of `sqrtPriceX96AtTick` (the Uniswap V3 range).
    int24 internal constant MIN_TICK = -887_272;
    int24 internal constant MAX_TICK = 887_272;

    error TickOutOfRange(int24 tick);

    /// @notice 1.0001^tick as a Q128 fixed-point number. Accurate to a relative ~1e-19.
    /// @dev Reverts `TickOutOfRange(tick)` if |tick| > MAX_ABS_TICK.
    function ratioX128(int24 tick) internal pure returns (uint256 r) {
        if (tick > MAX_ABS_TICK || tick < -MAX_ABS_TICK) revert TickOutOfRange(tick);
        // Safe: |tick| <= 443636 after the check.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));

        r = 1 << 128;
        // generated: 1.0001^(-2^i) in Q128, i = 0..18
        if (absTick & 0x1 != 0) r = (r * 0xfff97272373d413259a46990580e213a) >> 128;
        if (absTick & 0x2 != 0) r = (r * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
        if (absTick & 0x4 != 0) r = (r * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
        if (absTick & 0x8 != 0) r = (r * 0xffcb9843d60f6159c9db58835c926644) >> 128;
        if (absTick & 0x10 != 0) r = (r * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
        if (absTick & 0x20 != 0) r = (r * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
        if (absTick & 0x40 != 0) r = (r * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
        if (absTick & 0x80 != 0) r = (r * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
        if (absTick & 0x100 != 0) r = (r * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
        if (absTick & 0x200 != 0) r = (r * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
        if (absTick & 0x400 != 0) r = (r * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
        if (absTick & 0x800 != 0) r = (r * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
        if (absTick & 0x1000 != 0) r = (r * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
        if (absTick & 0x2000 != 0) r = (r * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
        if (absTick & 0x4000 != 0) r = (r * 0x31be135f97d08fd981231505542fcfa6) >> 128;
        if (absTick & 0x8000 != 0) r = (r * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
        if (absTick & 0x10000 != 0) r = (r * 0x5d6af8dedb81196699c329225ee604) >> 128;
        if (absTick & 0x20000 != 0) r = (r * 0x2216e584f5fa1ea926041bedfe98) >> 128;
        if (absTick & 0x40000 != 0) r = (r * 0x48a170391f7dc42444e8fa2) >> 128;

        // r = 1.0001^-|tick| in Q128, at least ~2^64. Its inverse in Q128 is 2^256 / r.
        if (tick > 0) r = type(uint256).max / r;
    }

    /// @notice sqrt(1.0001^tick) as a Q64.96 number, rounded up from the Q128 value.
    /// @dev Reverts `TickOutOfRange(tick)` outside [MIN_TICK, MAX_TICK]. Gives 2^96 at tick 0, 4295128739 at
    ///      MIN_TICK and 1461446703485210103287273052203988822378723970342 at MAX_TICK.
    function sqrtPriceX96AtTick(int24 tick) internal pure returns (uint160) {
        if (tick > MAX_TICK || tick < MIN_TICK) revert TickOutOfRange(tick);
        // Safe: |tick| <= 887272 after the check.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 absTick = tick < 0 ? uint256(-int256(tick)) : uint256(int256(tick));

        uint256 r = 1 << 128;
        // generated: 1.0001^(-2^i / 2) in Q128, i = 0..19
        if (absTick & 0x1 != 0) r = (r * 0xfffcb933bd6fad37aa2d162d1a594001) >> 128;
        if (absTick & 0x2 != 0) r = (r * 0xfff97272373d413259a46990580e213a) >> 128;
        if (absTick & 0x4 != 0) r = (r * 0xfff2e50f5f656932ef12357cf3c7fdcc) >> 128;
        if (absTick & 0x8 != 0) r = (r * 0xffe5caca7e10e4e61c3624eaa0941cd0) >> 128;
        if (absTick & 0x10 != 0) r = (r * 0xffcb9843d60f6159c9db58835c926644) >> 128;
        if (absTick & 0x20 != 0) r = (r * 0xff973b41fa98c081472e6896dfb254c0) >> 128;
        if (absTick & 0x40 != 0) r = (r * 0xff2ea16466c96a3843ec78b326b52861) >> 128;
        if (absTick & 0x80 != 0) r = (r * 0xfe5dee046a99a2a811c461f1969c3053) >> 128;
        if (absTick & 0x100 != 0) r = (r * 0xfcbe86c7900a88aedcffc83b479aa3a4) >> 128;
        if (absTick & 0x200 != 0) r = (r * 0xf987a7253ac413176f2b074cf7815e54) >> 128;
        if (absTick & 0x400 != 0) r = (r * 0xf3392b0822b70005940c7a398e4b70f3) >> 128;
        if (absTick & 0x800 != 0) r = (r * 0xe7159475a2c29b7443b29c7fa6e889d9) >> 128;
        if (absTick & 0x1000 != 0) r = (r * 0xd097f3bdfd2022b8845ad8f792aa5825) >> 128;
        if (absTick & 0x2000 != 0) r = (r * 0xa9f746462d870fdf8a65dc1f90e061e5) >> 128;
        if (absTick & 0x4000 != 0) r = (r * 0x70d869a156d2a1b890bb3df62baf32f7) >> 128;
        if (absTick & 0x8000 != 0) r = (r * 0x31be135f97d08fd981231505542fcfa6) >> 128;
        if (absTick & 0x10000 != 0) r = (r * 0x9aa508b5b7a84e1c677de54f3e99bc9) >> 128;
        if (absTick & 0x20000 != 0) r = (r * 0x5d6af8dedb81196699c329225ee604) >> 128;
        if (absTick & 0x40000 != 0) r = (r * 0x2216e584f5fa1ea926041bedfe98) >> 128;
        if (absTick & 0x80000 != 0) r = (r * 0x48a170391f7dc42444e8fa2) >> 128;

        if (tick > 0) r = type(uint256).max / r;
        // Q128 -> Q96, rounded up. Safe: r < 2^192 here, so the result fits in uint160.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint160((r + type(uint32).max) >> 32);
    }
}
