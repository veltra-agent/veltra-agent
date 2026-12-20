// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

// NOT AUDITED. Written for Veltra from the published formula; no GPL code (see NOTICE.md).

/// @title VeltraClMath
/// @notice Concentrated-liquidity amounts math on top of `TickPrice` (sqrt prices are Q64.96): full-precision mulDiv,
///         liquidity for token amounts, token amounts for liquidity, and a position's value in the stable token.
/// @dev Veltra's server does the same math with the same integer results. The pool price is token1 per token0 in raw
///      units, P = sqrtP^2 / 2^192. For a range [a, b] (sqrt prices, either order) and the current sqrt price p:
///        - p <= a: only token0, L = x0 * a * b / ((b - a) * 2^96)
///        - p >= b: only token1, L = x1 * 2^96 / (b - a)
///        - else:   L = min(x0 * p * b / ((b - p) * 2^96), x1 * 2^96 / (p - a))
///        - amounts held by L, with p clamped to [a, b]: x0 = L * 2^96 * (b - p) / (b * p), x1 = L * (p - a) / 2^96
///      Every division rounds down, so the liquidity is never more than the amounts fund (the amounts a pool mint of
///      it needs, rounded up, fit in the inputs) and the amounts a burn returns are never overstated.
library VeltraClMath {
    uint256 internal constant Q96 = 1 << 96;

    error MulDivByZero();
    error MulDivOverflow();
    error LiquidityOverflow();

    /// @notice floor(a * b / d) with a 512-bit intermediate product.
    /// @dev Reverts `MulDivByZero` if d == 0 and `MulDivOverflow` if the result does not fit in 256 bits.
    function mulDiv(uint256 a, uint256 b, uint256 d) internal pure returns (uint256) {
        if (d == 0) revert MulDivByZero();
        (bool ok, uint256 q) = _tryMulDiv(a, b, d);
        if (!ok) revert MulDivOverflow();
        return q;
    }

    /// @notice The largest liquidity that `amount0` and `amount1` can fund in [sqrtA, sqrtB] at `sqrtP` (rounded down).
    /// @dev The bounds may come in either order; an empty range gives 0. Reverts `LiquidityOverflow` if the result does
    ///      not fit in uint128. A side that would overflow on its own is still capped by the other side when in range.
    function liquidityForAmounts(uint160 sqrtP, uint160 sqrtA, uint160 sqrtB, uint256 amount0, uint256 amount1)
        internal
        pure
        returns (uint128)
    {
        if (sqrtA > sqrtB) (sqrtA, sqrtB) = (sqrtB, sqrtA);
        if (sqrtA == sqrtB) return 0;
        uint256 liquidity;
        if (sqrtP <= sqrtA) {
            liquidity = _liquidity0(sqrtA, sqrtB, amount0);
        } else if (sqrtP >= sqrtB) {
            liquidity = _liquidity1(sqrtA, sqrtB, amount1);
        } else {
            uint256 l0 = _liquidity0(sqrtP, sqrtB, amount0);
            uint256 l1 = _liquidity1(sqrtA, sqrtP, amount1);
            liquidity = l0 < l1 ? l0 : l1;
        }
        if (liquidity > type(uint128).max) revert LiquidityOverflow();
        // Safe: checked against type(uint128).max on the line above.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint128(liquidity);
    }

    /// @notice Token amounts that `liquidity` holds in [sqrtA, sqrtB] at `sqrtP` (each rounded down).
    /// @dev The bounds may come in either order. A sqrt price of 0 is not a pool price; with p == 0 below a non-empty
    ///      range the division by p reverts (lp.py raises there too).
    function amountsForLiquidity(uint160 sqrtP, uint160 sqrtA, uint160 sqrtB, uint128 liquidity)
        internal
        pure
        returns (uint256 amount0, uint256 amount1)
    {
        if (sqrtA > sqrtB) (sqrtA, sqrtB) = (sqrtB, sqrtA);
        uint256 p = sqrtP < sqrtA ? sqrtA : (sqrtP > sqrtB ? sqrtB : sqrtP);
        // floor(floor(N / b) / p) == floor(N / (b * p)); L * 2^96 < 2^224 and the first quotient is below it
        if (p < sqrtB) amount0 = mulDiv(uint256(liquidity) << 96, sqrtB - p, sqrtB) / p;
        if (p > sqrtA) amount1 = mulDiv(liquidity, p - sqrtA, Q96);
    }

    /// @notice amount0 and amount1 valued in the stable token's raw units at the price sqrtP^2 / 2^192, rounded down.
    /// @dev With the stable as token0: amount0 + floor(amount1 * 2^192 / sqrtP^2). With the stable as token1:
    ///      amount1 + floor(amount0 * sqrtP^2 / 2^192). Exact over the whole uint160 range; reverts `MulDivOverflow`
    ///      (or panics on the final addition) only if the value does not fit in 256 bits, and `MulDivByZero` for a
    ///      zero price with the stable as token0.
    function stableValue(uint160 sqrtP, uint256 amount0, uint256 amount1, bool stableIsToken0)
        internal
        pure
        returns (uint256)
    {
        if (stableIsToken0) return amount0 + _mulSqDiv(amount1, Q96, sqrtP);
        return amount1 + _mulSqDiv(amount0, sqrtP, Q96);
    }

    // ------------------------------------------------------------------------------------------------ private

    /// @dev floor(x * m^2 / d^2) for m, d < 2^161, without a 2^320 intermediate.
    ///      Write x * m = q * d + r (0 <= r < d) and r * m = u * d + f (0 <= f < d). Then
    ///      x * m^2 / d^2 = (q * m + u + f / d) / d, and since q * m + u is an integer, its floor is
    ///      floor((q * m + u) / d). If q itself overflows, then m > d and the result is at least q * m / d >= 2^256.
    function _mulSqDiv(uint256 x, uint256 m, uint256 d) private pure returns (uint256) {
        uint256 q = mulDiv(x, m, d);
        uint256 u = mulDiv(mulmod(x, m, d), m, d); // r < d, so u < m < 2^161
        (bool ok, uint256 v) = _tryMulAddDiv(q, m, u, d);
        if (!ok) revert MulDivOverflow();
        return v;
    }

    /// @dev Token0 side: floor(x0 * lo * b / ((b - lo) * 2^96)), or type(uint256).max if that exceeds 256 bits.
    ///      With c = b - lo: x0 * lo = q * c + r, r * b = u * c + f, and the result is floor((q * b + u) / 2^96) (the
    ///      same argument as `_mulSqDiv`). q overflowing means the result is at least 2^256 * b / 2^96 >= 2^256.
    function _liquidity0(uint256 lo, uint256 b, uint256 x0) private pure returns (uint256) {
        uint256 c = b - lo; // > 0: callers pass lo < b
        (bool ok, uint256 q) = _tryMulDiv(x0, lo, c);
        if (!ok) return type(uint256).max;
        uint256 u = mulDiv(mulmod(x0, lo, c), b, c); // < b
        (ok, q) = _tryMulAddDiv(q, b, u, Q96);
        return ok ? q : type(uint256).max;
    }

    /// @dev Token1 side: floor(x1 * 2^96 / (hi - a)), or type(uint256).max if that exceeds 256 bits.
    function _liquidity1(uint256 a, uint256 hi, uint256 x1) private pure returns (uint256) {
        (bool ok, uint256 l) = _tryMulDiv(x1, Q96, hi - a); // hi > a
        return ok ? l : type(uint256).max;
    }

    /// @dev floor((a * b + c) / d), d != 0, c < 2^255: a * b = q * d + r gives q + floor((r + c) / d).
    function _tryMulAddDiv(uint256 a, uint256 b, uint256 c, uint256 d) private pure returns (bool, uint256) {
        (bool ok, uint256 q) = _tryMulDiv(a, b, d);
        if (!ok) return (false, 0);
        uint256 extra = (mulmod(a, b, d) + c) / d; // r < d and c are both small next to 2^256 in every caller
        unchecked {
            uint256 sum = q + extra;
            if (sum < q) return (false, 0);
            return (true, sum);
        }
    }

    /// @dev floor(a * b / d) for d != 0; (false, 0) if the quotient needs more than 256 bits.
    ///      The 512-bit product is rebuilt from its residues mod 2^256 and mod 2^256 - 1 (Chinese remainder theorem).
    ///      The division is then exact after subtracting a * b mod d, so it is a multiplication by the inverse of d:
    ///      the power-of-two factor of d is shifted out, and the odd part is inverted mod 2^256 with Newton's
    ///      iteration y <- y * (2 - d * y), which doubles the number of correct low bits each step.
    function _tryMulDiv(uint256 a, uint256 b, uint256 d) private pure returns (bool, uint256) {
        uint256 lo; // a * b mod 2^256
        uint256 hi; // a * b div 2^256
        assembly ("memory-safe") {
            let mm := mulmod(a, b, not(0))
            lo := mul(a, b)
            hi := sub(sub(mm, lo), lt(mm, lo))
        }
        if (hi == 0) return (true, lo / d);
        if (hi >= d) return (false, 0);
        unchecked {
            // 1. Make the product a multiple of d.
            uint256 rem = mulmod(a, b, d);
            if (rem > lo) hi -= 1;
            lo -= rem;
            // 2. Divide out the largest power of two in d. `span` is 2^256 / twos (it wraps to 0 for twos == 1, where
            //    hi's bits fall above bit 255 and do not matter mod 2^256).
            uint256 twos = d & (0 - d);
            d /= twos;
            lo /= twos;
            uint256 span = (0 - twos) / twos + 1;
            lo |= hi * span;
            // 3. The exact quotient is below 2^256, so it equals lo * d^-1 mod 2^256. An odd d is its own inverse
            //    mod 2^3; seven Newton steps take that to 3 * 2^7 = 384 >= 256 bits.
            uint256 inv = d;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            inv *= 2 - d * inv;
            return (true, lo * inv);
        }
    }
}
