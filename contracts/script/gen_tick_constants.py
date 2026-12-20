# NOT AUDITED. Written for Veltra from scratch; no GPL code (see NOTICE.md).
"""Generate TickPrice's Q128 constants and the shared tick-math test vectors.

Stdlib only (`decimal`, `json`, `random`); Run from the repo root:

    python contracts/script/gen_tick_constants.py            # print the Solidity lines, write the vectors
    python contracts/script/gen_tick_constants.py --check    # also fail if src/TickPrice.sol differs

Outputs:
- stdout: the unrolled multiply lines of `TickPrice.ratioX128` and `TickPrice.sqrtPriceX96AtTick`. Each constant is
  1.0001^(-2^i) (ratio) or 1.0001^(-2^i / 2) (sqrt) times 2^128, rounded to the nearest integer, computed with
  `decimal` at 80 (ratio) or 100 (sqrt) significant digits.
- `contracts/test/fixtures/tick_vectors.json`, the one shared vector file (the LP vault reuses it):
  - `ratio`: 40 ticks within +-443,636 with the reference price 1.0001^tick (40 significant digits) and
    `ratioX128` = floor(1.0001^tick * 2^128) at 80 digits. The bit method must agree within a relative 1e-15 here
    (the Solidity test allows 1e-12).
  - `sqrt`: ticks 0, +-1, +-50, +-1000, +-10000, +-100000, +-887272 and 40 seeded random ticks, with
    `floorSqrtPriceX96` = floor(sqrt(1.0001^tick) * 2^96) at 100 digits (re-checked at 120 digits) and
    `sqrtPriceX96`, the exact output of the bit method (what Solidity must return). The script fails if the two
    differ by more than 1 for ticks <= 0, or by more than 1 + floor / 2^63 for ticks > 0 (see `sqrt_tolerance`).
Integers above 2^53 are written as decimal strings so that no JSON reader rounds them.
"""

from __future__ import annotations

import json
import random
import sys
from decimal import ROUND_FLOOR, ROUND_HALF_EVEN, Decimal, localcontext
from pathlib import Path

CONTRACTS = Path(__file__).resolve().parent.parent
VECTORS = CONTRACTS / "test" / "fixtures" / "tick_vectors.json"
TICK_PRICE_SOL = CONTRACTS / "src" / "TickPrice.sol"

Q128 = 1 << 128
MAX_UINT256 = (1 << 256) - 1
MAX_ABS_TICK = 443_636  # ratioX128 bound: 19 bits
MAX_TICK = 887_272  # sqrtPriceX96AtTick bound: 20 bits
RATIO_BITS = MAX_ABS_TICK.bit_length()  # 19
SQRT_BITS = MAX_TICK.bit_length()  # 20
SEED = 20_261_204
BASE = Decimal("1.0001")

# Known values that Uniswap-style sqrt price math must reproduce (public, widely published numbers).
KNOWN_SQRT = {
    0: 79228162514264337593543950336,
    -MAX_TICK: 4295128739,
    MAX_TICK: 1461446703485210103287273052203988822378723970342,
}


def _nearest(d: Decimal) -> int:
    return int(d.to_integral_value(rounding=ROUND_HALF_EVEN))


def _floor(d: Decimal) -> int:
    return int(d.to_integral_value(rounding=ROUND_FLOOR))


def ratio_constants() -> list[int]:
    """round(1.0001^(-2^i) * 2^128) for i in 0..18, at 80 digits."""
    with localcontext() as ctx:
        ctx.prec = 80
        return [_nearest(BASE ** (-(1 << i)) * Q128) for i in range(RATIO_BITS)]


def sqrt_constants() -> list[int]:
    """round(1.0001^(-2^i / 2) * 2^128) for i in 0..19, at 100 digits."""
    with localcontext() as ctx:
        ctx.prec = 100
        root = BASE.sqrt()
        return [_nearest(root ** (-(1 << i)) * Q128) for i in range(SQRT_BITS)]


def bit_product(abs_tick: int, constants: list[int]) -> int:
    """The Solidity loop: start at 1.0 in Q128, multiply in the constant of each set bit, truncating."""
    r = Q128
    for i, c in enumerate(constants):
        if abs_tick >> i & 1:
            r = (r * c) >> 128
    return r


def ratio_bit_method(tick: int, constants: list[int]) -> int:
    assert abs(tick) <= MAX_ABS_TICK
    r = bit_product(abs(tick), constants)
    return MAX_UINT256 // r if tick > 0 else r


def sqrt_bit_method(tick: int, constants: list[int]) -> int:
    assert abs(tick) <= MAX_TICK
    r = bit_product(abs(tick), constants)
    if tick > 0:
        r = MAX_UINT256 // r
    return (r >> 32) + (1 if r & 0xFFFFFFFF else 0)


def sqrt_tolerance(tick: int, floor_value: int) -> int:
    """How far the bit method may be from floor(sqrt(1.0001^tick) * 2^96).

    Ticks <= 0 take no inversion: at most 1. Positive ticks invert a Q128 value that is as small as ~2^64 at
    MAX_TICK, so only ~64 bits of it are significant: 1 plus a relative 2^-63. The known MAX_TICK value is itself
    ~4.3e28 (relative 2.9e-20) above the floor, so "at most 1" cannot hold there.
    """
    return 1 if tick <= 0 else 1 + (floor_value >> 63)


def reference_ratio(tick: int) -> tuple[str, int]:
    with localcontext() as ctx:
        ctx.prec = 80
        price = BASE**tick
        x128 = _floor(price * Q128)
    with localcontext() as ctx:
        ctx.prec = 40
        price_text = str(+price)
    return price_text, x128


def reference_sqrt(tick: int) -> int:
    values = []
    for prec in (100, 120):
        with localcontext() as ctx:
            ctx.prec = prec
            values.append(_floor((BASE**tick).sqrt() * (1 << 96)))
    if values[0] != values[1]:
        sys.exit(f"sqrt reference for tick {tick} is not stable at 100 digits: {values}")
    return values[0]


def ratio_ticks(rng: random.Random) -> list[int]:
    fixed = [0, 1, -1, 50, -50, 1000, -1000, 10_000, -10_000, 100_000, -100_000, 196_257, -196_257,
             262_144, -262_144, MAX_ABS_TICK, -MAX_ABS_TICK, MAX_ABS_TICK - 1, -(MAX_ABS_TICK - 1)]
    ticks = list(fixed)
    while len(ticks) < 40:
        t = rng.randint(-MAX_ABS_TICK, MAX_ABS_TICK)
        if t not in ticks:
            ticks.append(t)
    return ticks


def sqrt_ticks(rng: random.Random) -> list[int]:
    fixed = [0, 1, -1, 50, -50, 1000, -1000, 10_000, -10_000, 100_000, -100_000, MAX_TICK, -MAX_TICK]
    ticks = list(fixed)
    while len(ticks) < len(fixed) + 40:
        t = rng.randint(-MAX_TICK, MAX_TICK)
        if t not in ticks:
            ticks.append(t)
    return ticks


def solidity_lines(constants: list[int]) -> list[str]:
    return [f"if (absTick & {hex(1 << i)} != 0) r = (r * {hex(c)}) >> 128;" for i, c in enumerate(constants)]


def build() -> tuple[list[str], list[str], dict]:
    rc = ratio_constants()
    sc = sqrt_constants()
    rng = random.Random(SEED)

    ratio = []
    for tick in ratio_ticks(rng):
        price_text, x128 = reference_ratio(tick)
        got = ratio_bit_method(tick, rc)
        if abs(got - x128) * 10**15 > x128:
            sys.exit(f"ratio bit method off by more than 1e-15 at tick {tick}: {got} vs {x128}")
        ratio.append({"tick": tick, "price": price_text, "ratioX128": str(x128)})

    sqrt = []
    for tick in sqrt_ticks(rng):
        floor_value = reference_sqrt(tick)
        got = sqrt_bit_method(tick, sc)
        if abs(got - floor_value) > sqrt_tolerance(tick, floor_value):
            sys.exit(f"sqrt bit method differs from the floor beyond tolerance at tick {tick}: {got} vs {floor_value}")
        if tick in KNOWN_SQRT and got != KNOWN_SQRT[tick]:
            sys.exit(f"sqrt bit method misses the known value at tick {tick}: {got}")
        sqrt.append({"tick": tick, "floorSqrtPriceX96": str(floor_value), "sqrtPriceX96": str(got)})

    vectors = {
        "generator": "contracts/script/gen_tick_constants.py",
        "seed": SEED,
        "ratio": ratio,
        "sqrt": sqrt,
    }
    return solidity_lines(rc), solidity_lines(sc), vectors


def main() -> None:
    ratio_lines, sqrt_lines, vectors = build()

    print("// ratioX128: 1.0001^(-2^i) in Q128, rounded to nearest (80 digits)")
    for line in ratio_lines:
        print(line)
    print("// sqrtPriceX96AtTick: 1.0001^(-2^i / 2) in Q128, rounded to nearest (100 digits)")
    for line in sqrt_lines:
        print(line)

    VECTORS.parent.mkdir(parents=True, exist_ok=True)
    VECTORS.write_text(json.dumps(vectors, indent=2) + "\n", encoding="utf-8", newline="\n")
    print(f"// wrote {VECTORS.relative_to(CONTRACTS.parent).as_posix()}: "
          f"{len(vectors['ratio'])} ratio and {len(vectors['sqrt'])} sqrt vectors", file=sys.stderr)

    if "--check" in sys.argv[1:]:
        source = " ".join(TICK_PRICE_SOL.read_text(encoding="utf-8").split())
        missing = [line for line in ratio_lines + sqrt_lines if line not in source]
        if missing:
            sys.exit("src/TickPrice.sol is missing generated lines:\n" + "\n".join(missing))
        print("// src/TickPrice.sol matches the generated constants", file=sys.stderr)


if __name__ == "__main__":
    main()
