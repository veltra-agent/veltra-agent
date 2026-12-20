// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TickPrice} from "../../src/TickPrice.sol";
import {VeltraClMath} from "../../src/lp/VeltraClMath.sol";

/// @dev External wrapper, so reverts of the internal library functions can be caught.
contract VeltraClMathHarness {
    function mulDiv(uint256 a, uint256 b, uint256 d) external pure returns (uint256) {
        return VeltraClMath.mulDiv(a, b, d);
    }

    function liquidityForAmounts(uint160 sqrtP, uint160 sqrtA, uint160 sqrtB, uint256 amount0, uint256 amount1)
        external
        pure
        returns (uint128)
    {
        return VeltraClMath.liquidityForAmounts(sqrtP, sqrtA, sqrtB, amount0, amount1);
    }

    function amountsForLiquidity(uint160 sqrtP, uint160 sqrtA, uint160 sqrtB, uint128 liquidity)
        external
        pure
        returns (uint256, uint256)
    {
        return VeltraClMath.amountsForLiquidity(sqrtP, sqrtA, sqrtB, liquidity);
    }

    function stableValue(uint160 sqrtP, uint256 amount0, uint256 amount1, bool stableIsToken0)
        external
        pure
        returns (uint256)
    {
        return VeltraClMath.stableValue(sqrtP, amount0, amount1, stableIsToken0);
    }
}

/// @notice VeltraClMath: full-precision mulDiv, liquidity <-> amounts and stable valuation. The vectors in
///         `test_MatchesPythonReference` and `test_StableValueBothOrders` were computed with Veltra's Python reference
///         (exact `fractions.Fraction` floors) and must agree exactly.
contract VeltraClMathTest is Test {
    uint256 internal constant Q96 = 1 << 96;
    VeltraClMathHarness internal h;

    function setUp() public {
        h = new VeltraClMathHarness();
    }

    // ------------------------------------------------------------------------------------------------ helpers

    /// @dev 256 x 256 -> 512-bit product by 128-bit schoolbook limbs: an independent reference for mulDiv.
    function _mulWide(uint256 a, uint256 b) internal pure returns (uint256 hi, uint256 lo) {
        uint256 aLo = a & type(uint128).max;
        uint256 aHi = a >> 128;
        uint256 bLo = b & type(uint128).max;
        uint256 bHi = b >> 128;
        uint256 ll = aLo * bLo;
        uint256 lh = aLo * bHi;
        uint256 hl = aHi * bLo;
        uint256 hh = aHi * bHi;
        // middle = lh + hl + (ll >> 128), split into its low 128 bits and a carry
        uint256 mid = (ll >> 128) + (lh & type(uint128).max) + (hl & type(uint128).max);
        lo = (mid << 128) | (ll & type(uint128).max);
        hi = hh + (lh >> 128) + (hl >> 128) + (mid >> 128);
    }

    /// @dev (hi1, lo1) <= (hi2, lo2)
    function _le(uint256 hi1, uint256 lo1, uint256 hi2, uint256 lo2) internal pure returns (bool) {
        return hi1 < hi2 || (hi1 == hi2 && lo1 <= lo2);
    }

    function _divUp(uint256 a, uint256 d) internal pure returns (uint256) {
        return a / d + (a % d == 0 ? 0 : 1);
    }

    function _mulDivUp(uint256 a, uint256 b, uint256 d) internal pure returns (uint256) {
        return VeltraClMath.mulDiv(a, b, d) + (mulmod(a, b, d) == 0 ? 0 : 1);
    }

    /// @dev Amounts a pool mint of `liquidity` needs (both rounded up), for the safety property on the mint side.
    function _amountsUp(uint160 sqrtP, uint160 sqrtA, uint160 sqrtB, uint128 liquidity)
        internal
        pure
        returns (uint256 a0, uint256 a1)
    {
        if (sqrtA > sqrtB) (sqrtA, sqrtB) = (sqrtB, sqrtA);
        uint256 p = sqrtP < sqrtA ? sqrtA : (sqrtP > sqrtB ? sqrtB : sqrtP);
        if (p < sqrtB) a0 = _divUp(_mulDivUp(uint256(liquidity) << 96, sqrtB - p, sqrtB), p);
        if (p > sqrtA) a1 = _mulDivUp(liquidity, p - sqrtA, Q96);
    }

    function _sqrt(int256 tick) internal pure returns (uint160) {
        // Safe: callers pass ticks already bounded to [MIN_TICK, MAX_TICK].
        // forge-lint: disable-next-line(unsafe-typecast)
        return TickPrice.sqrtPriceX96AtTick(int24(tick));
    }

    /// @dev Three sqrt prices from fuzzed ticks: a < b (distinct ticks) and p anywhere in the tick range.
    function _prices(int24 ta, int24 tb, int24 tp) internal pure returns (uint160 sp, uint160 sa, uint160 sb) {
        int256 a = bound(ta, TickPrice.MIN_TICK, TickPrice.MAX_TICK - 1);
        int256 b = bound(tb, a + 1, TickPrice.MAX_TICK);
        int256 p = bound(tp, TickPrice.MIN_TICK, TickPrice.MAX_TICK);
        return (_sqrt(p), _sqrt(a), _sqrt(b));
    }

    /// @dev liquidityForAmounts, or (false, 0) when it reverts with LiquidityOverflow (any other revert fails).
    function _tryLiquidity(uint160 sp, uint160 sa, uint160 sb, uint256 x0, uint256 x1)
        internal
        view
        returns (bool ok, uint128 liq)
    {
        try h.liquidityForAmounts(sp, sa, sb, x0, x1) returns (uint128 l) {
            return (true, l);
        } catch (bytes memory err) {
            // Truncation is the point: the first 4 bytes of the revert data are the error selector.
            // forge-lint: disable-next-line(unsafe-typecast)
            assertEq(bytes4(err), VeltraClMath.LiquidityOverflow.selector, "only LiquidityOverflow may revert");
            return (false, 0);
        }
    }

    // ------------------------------------------------------------------------------------------------ mulDiv

    function testFuzz_MulDivMatchesNaive(uint256 a, uint256 b, uint256 d) public view {
        d = bound(d, 1, type(uint256).max);
        if (b != 0) a = bound(a, 0, type(uint256).max / b);
        assertEq(h.mulDiv(a, b, d), a * b / d);
    }

    function test_MulDivFullPrecision() public view {
        uint256 max = type(uint256).max;
        assertEq(h.mulDiv(max, max, max), max);
        assertEq(h.mulDiv(max, max - 1, max), max - 1);
        assertEq(h.mulDiv(1 << 200, 1 << 200, 1 << 150), 1 << 250);
        assertEq(h.mulDiv(1 << 255, 6, 3 << 2), 1 << 254);
        // (2^256 - 6)(2^256 - 8) / (2^256 - 3), from Python integers
        assertEq(
            h.mulDiv(max - 5, max - 7, max - 2),
            115_792_089_237_316_195_423_570_985_008_687_907_853_269_984_665_640_564_039_457_584_007_913_129_639_925
        );
        // odd divisor (modular-inverse path) with a 512-bit product: (3^160 mod 2^256) * 7^80 / (11^70 + 2)
        assertEq(
            h.mulDiv(
                21_847_450_052_839_212_624_230_656_502_990_235_142_567_050_104_912_751_880_812_823_948_662_932_355_201,
                40_536_215_597_144_386_832_065_866_109_016_673_800_875_222_251_012_083_746_192_454_448_001,
                7_897_469_567_994_392_174_328_988_784_504_809_847_540_729_881_935_024_059_662_581_894_710_332_203
            ),
            112_138_823_450_337_188_306_117_259_694_363_662_182_630_624_817_152_065_273_620_294_690_352_877
        );
    }

    function test_RevertWhen_MulDivByZero() public {
        vm.expectRevert(VeltraClMath.MulDivByZero.selector);
        h.mulDiv(1, 1, 0);
        vm.expectRevert(VeltraClMath.MulDivByZero.selector);
        h.mulDiv(0, 0, 0);
    }

    function test_RevertWhen_MulDivOverflows() public {
        uint256 max = type(uint256).max;
        vm.expectRevert(VeltraClMath.MulDivOverflow.selector);
        h.mulDiv(max, max, max - 1);
        vm.expectRevert(VeltraClMath.MulDivOverflow.selector);
        h.mulDiv(1 << 128, 1 << 128, 1);
    }

    /// @dev q = mulDiv(a, b, d) is the floor: q*d <= a*b < (q+1)*d, checked with the limb reference.
    function testFuzz_MulDivFullWidthIsTheFloor(uint256 a, uint256 b, uint256 d) public {
        d = bound(d, 1, type(uint256).max);
        (uint256 hi, uint256 lo) = _mulWide(a, b);
        if (hi >= d) {
            vm.expectRevert(VeltraClMath.MulDivOverflow.selector);
            h.mulDiv(a, b, d);
            return;
        }
        uint256 q = h.mulDiv(a, b, d);
        (uint256 qh, uint256 ql) = _mulWide(q, d);
        assertTrue(_le(qh, ql, hi, lo), "q*d <= a*b");
        // (q+1)*d = q*d + d > a*b
        uint256 nl;
        unchecked {
            nl = ql + d; // may wrap: the carry goes to the high word
        }
        uint256 nh = qh + (nl < ql ? 1 : 0);
        assertFalse(_le(nh, nl, hi, lo), "(q+1)*d > a*b");
    }

    // ------------------------------------------------------------------------------------------------ liquidity

    /// @dev Burning the computed liquidity never returns more than was put in, and minting it never needs more.
    function testFuzz_AmountsNeverExceedInputs(int24 ta, int24 tb, int24 tp, uint256 x0, uint256 x1) public view {
        (uint160 sp, uint160 sa, uint160 sb) = _prices(ta, tb, tp);
        x0 = bound(x0, 0, type(uint128).max);
        x1 = bound(x1, 0, type(uint128).max);
        (bool ok, uint128 liq) = _tryLiquidity(sp, sa, sb, x0, x1);
        if (!ok) return;
        (uint256 r0, uint256 r1) = h.amountsForLiquidity(sp, sa, sb, liq);
        assertLe(r0, x0, "burn amount0");
        assertLe(r1, x1, "burn amount1");
        (uint256 m0, uint256 m1) = _amountsUp(sp, sa, sb, liq);
        assertLe(m0, x0, "mint amount0");
        assertLe(m1, x1, "mint amount1");
        // and it is the largest such liquidity: one more unit needs more than the inputs on some side
        if (liq < type(uint128).max) {
            (uint256 n0, uint256 n1) = _amountsUp(sp, sa, sb, liq + 1);
            assertTrue(n0 > x0 || n1 > x1, "liquidity is maximal");
        }
    }

    /// @dev Exact agreement with lp.py's formula for amounts small enough for a direct full-precision reference.
    function testFuzz_LiquidityMatchesReference(int24 ta, int24 tb, int24 tp, uint256 x0, uint256 x1) public view {
        (uint160 sp, uint160 sa, uint160 sb) = _prices(ta, tb, tp);
        x0 = bound(x0, 0, Q96);
        x1 = bound(x1, 0, Q96);
        // lp.py: l0(lo) = x0*lo*sb // ((sb-lo)*Q96), l1(hi) = x1*Q96 // (hi-sa)
        uint256 want;
        if (sp <= sa) {
            want = VeltraClMath.mulDiv(x0 * sa, sb, (uint256(sb) - sa) * Q96);
        } else if (sp >= sb) {
            want = VeltraClMath.mulDiv(x1, Q96, uint256(sb) - sa);
        } else {
            uint256 l0 = VeltraClMath.mulDiv(x0 * sp, sb, (uint256(sb) - sp) * Q96);
            uint256 l1 = VeltraClMath.mulDiv(x1, Q96, uint256(sp) - sa);
            want = l0 < l1 ? l0 : l1;
        }
        (bool ok, uint128 liq) = _tryLiquidity(sp, sa, sb, x0, x1);
        if (want > type(uint128).max) {
            assertFalse(ok, "overflow must revert");
        } else {
            assertTrue(ok, "no overflow");
            assertEq(liq, want);
        }
    }

    function testFuzz_BoundsInEitherOrder(int24 ta, int24 tb, int24 tp, uint128 x0, uint128 x1, uint128 liq)
        public
        view
    {
        (uint160 sp, uint160 sa, uint160 sb) = _prices(ta, tb, tp);
        (bool ok1, uint128 l1) = _tryLiquidity(sp, sa, sb, x0, x1);
        (bool ok2, uint128 l2) = _tryLiquidity(sp, sb, sa, x0, x1);
        assertEq(ok1, ok2);
        assertEq(l1, l2);
        _assertSameAmounts(sp, sa, sb, liq);
    }

    function _assertSameAmounts(uint160 sp, uint160 sa, uint160 sb, uint128 liq) internal view {
        (uint256 a0, uint256 a1) = h.amountsForLiquidity(sp, sa, sb, liq);
        (uint256 b0, uint256 b1) = h.amountsForLiquidity(sp, sb, sa, liq);
        assertEq(a0, b0);
        assertEq(a1, b1);
    }

    function test_EmptyRangeIsZero() public view {
        uint160 s = _sqrt(1000);
        assertEq(h.liquidityForAmounts(s, s, s, 1e18, 1e18), 0);
        (uint256 a0, uint256 a1) = h.amountsForLiquidity(s, s, s, 1e18);
        assertEq(a0, 0);
        assertEq(a1, 0);
    }

    function test_OneSidedOutsideTheRange() public view {
        uint160 sa = _sqrt(-100);
        uint160 sb = _sqrt(100);
        // below the range only token0 counts, above it only token1
        assertEq(
            h.liquidityForAmounts(_sqrt(-200), sa, sb, 1e18, 0), h.liquidityForAmounts(_sqrt(-200), sa, sb, 1e18, 5)
        );
        assertEq(h.liquidityForAmounts(_sqrt(200), sa, sb, 0, 1e18), h.liquidityForAmounts(_sqrt(200), sa, sb, 5, 1e18));
        (uint256 a0, uint256 a1) = h.amountsForLiquidity(_sqrt(-200), sa, sb, 1e20);
        assertGt(a0, 0);
        assertEq(a1, 0);
        (a0, a1) = h.amountsForLiquidity(_sqrt(200), sa, sb, 1e20);
        assertEq(a0, 0);
        assertGt(a1, 0);
    }

    function test_RevertWhen_LiquidityOverflows() public {
        uint160 sa = _sqrt(0);
        uint160 sb = _sqrt(1);
        vm.expectRevert(VeltraClMath.LiquidityOverflow.selector);
        h.liquidityForAmounts(_sqrt(2), sa, sb, 0, type(uint256).max);
        vm.expectRevert(VeltraClMath.LiquidityOverflow.selector);
        h.liquidityForAmounts(_sqrt(-1), sa, sb, type(uint256).max, 0);
    }

    function _v(uint160 sp, uint160 sa, uint160 sb, uint256 x0, uint256 x1, uint128 liq, uint256 r0, uint256 r1)
        internal
        view
    {
        assertEq(h.liquidityForAmounts(sp, sa, sb, x0, x1), liq, "liquidity");
        (uint256 g0, uint256 g1) = h.amountsForLiquidity(sp, sa, sb, liq);
        assertEq(g0, r0, "amount0");
        assertEq(g1, r1, "amount1");
    }

    /// @dev From lp.py (see the contract comment). Ticks: ETH at $40 with USDG (6 dp) as token0 is tick 239433, its
    ///      +-10% band on spacing 50 is [238450, 240500]; with WETH (18 dp) as token0 it is -239434 in [-240500, -238450].
    function test_MatchesPythonReference() public view {
        // USDG token0: in range, below, above, at the lower and the upper bound, bounds swapped
        _v(
            12_526_829_727_805_673_828_529_683_968_346_974,
            11_926_051_150_592_676_106_134_196_101_370_569,
            13_213_249_220_664_399_289_302_767_454_029_872,
            500_000_000,
            12_500_000_000_000_000_000,
            1_521_779_093_159_467,
            499_999_999,
            11_539_486_079_286_861_841
        );
        _v(
            11_807_390_862_228_758_565_457_830_197_250_119,
            11_926_051_150_592_676_106_134_196_101_370_569,
            13_213_249_220_664_399_289_302_767_454_029_872,
            500_000_000,
            12_000_000_000_000_000_000,
            772_594_006_674_437,
            499_999_999,
            0
        );
        _v(
            13_346_037_910_481_041_168_634_861_892_342_221,
            11_926_051_150_592_676_106_134_196_101_370_569,
            13_213_249_220_664_399_289_302_767_454_029_872,
            500_000_000,
            12_000_000_000_000_000_000,
            738_610_453_415_453,
            0,
            11_999_999_999_999_993_076
        );
        _v(
            11_926_051_150_592_676_106_134_196_101_370_569,
            11_926_051_150_592_676_106_134_196_101_370_569,
            13_213_249_220_664_399_289_302_767_454_029_872,
            500_000_000,
            12_000_000_000_000_000_000,
            772_594_006_674_437,
            499_999_999,
            0
        );
        _v(
            13_213_249_220_664_399_289_302_767_454_029_872,
            11_926_051_150_592_676_106_134_196_101_370_569,
            13_213_249_220_664_399_289_302_767_454_029_872,
            500_000_000,
            12_000_000_000_000_000_000,
            738_610_453_415_453,
            0,
            11_999_999_999_999_993_076
        );
        _v(
            12_526_829_727_805_673_828_529_683_968_346_974,
            13_213_249_220_664_399_289_302_767_454_029_872,
            11_926_051_150_592_676_106_134_196_101_370_569,
            500_000_000,
            12_500_000_000_000_000_000,
            1_521_779_093_159_467,
            499_999_999,
            11_539_486_079_286_861_841
        );
        // WETH token0, in range
        _v(
            501_067_551_824_749_449_793_392,
            475_061_177_652_641_781_854_474,
            526_335_302_115_045_381_677_512,
            12_500_000_000_000_000_000,
            500_000_000,
            1_523_245_070_418_890,
            11_562_644_201_409_891_523,
            499_999_999
        );
        // near MAX_TICK with large amounts, near MIN_TICK with a 2^200 amount0
        _v(
            1_448_932_774_539_288_529_081_579_456_328_344_892_474_222_954_692,
            1_441_706_552_580_435_738_372_324_372_445_843_561_633_831_752_204,
            1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342,
            1_125_899_906_842_624,
            1_532_495_540_865_888_858_358_347_027_150_309_183_618_739_122_183_602_176,
            2_404_682_445_021_642_008_824_135_493_101_460_063,
            1_125_899_906_842_623,
            219_325_660_684_793_400_961_034_406_223_108_351_299_305_688_173_913_958
        );
        _v(
            4_332_224_273,
            4_295_128_739,
            4_353_938_549,
            1_606_938_044_258_990_275_541_962_092_341_162_602_522_202_993_782_792_835_301_376,
            1_048_576,
            2_239_535_080_868_690_070_790_945_920,
            204_262_941_011_605_231_470_967_946_344_868_615_306_472_356,
            1_048_575
        );
        // price one unit below the upper bound: the token0 side alone would exceed 2^128 (and then 2^256)
        _v(
            83_290_069_058_676_223_003_182_343_269,
            75_364_347_830_767_020_784_054_125_655,
            83_290_069_058_676_223_003_182_343_270,
            1_000_000_000_000_000_000,
            1_000_000,
            9_996_334,
            0,
            999_999
        );
        _v(
            83_290_069_058_676_223_003_182_343_269,
            75_364_347_830_767_020_784_054_125_655,
            83_290_069_058_676_223_003_182_343_270,
            57_896_044_618_658_097_711_785_492_504_343_953_926_634_992_332_820_282_019_728_792_003_956_564_819_968,
            1_000_000,
            9_996_334,
            0,
            999_999
        );
        // tick 0, band [-500, 500]
        _v(
            79_228_162_514_264_337_593_543_950_336,
            77_272_108_795_590_369_356_373_805_297,
            81_233_731_461_783_161_732_293_370_115,
            7_000_000_007,
            3_000_000_003,
            121_512_249_643,
            3_000_000_002,
            3_000_000_002
        );
    }

    // ------------------------------------------------------------------------------------------------ stableValue

    function _sv(uint160 sp, uint256 a0, uint256 a1, bool stableIsToken0, uint256 want) internal view {
        assertEq(h.stableValue(sp, a0, a1, stableIsToken0), want);
    }

    function test_StableValueBothOrders() public view {
        // ETH at $40: 500 USDG + 1 ETH is ~$540, whichever token is token0 (each rounded down at its tick)
        _sv(12_526_829_727_805_673_828_529_683_968_346_974, 500_000_000, 1_000_000_000_000_000_000, true, 540_001_549);
        _sv(501_067_551_824_749_449_793_392, 1_000_000_000_000_000_000, 500_000_000, false, 539_997_550);
        // tick 0: price 1
        // Safe: 2^96 fits in uint160.
        // forge-lint: disable-next-line(unsafe-typecast)
        _sv(uint160(Q96), 123, 456, true, 579);
        // forge-lint: disable-next-line(unsafe-typecast)
        _sv(uint160(Q96), 123, 456, false, 579);
        // sqrt price above 2^128 (tick 800000) and below (tick -800000), both orders
        _sv(
            18_611_883_644_907_511_909_590_774_894_315_720_731_532_604_461,
            1_000_000,
            1_606_938_044_258_990_275_541_962_092_341_162_602_522_202_993_782_792_835_301_376,
            true,
            29_119_079_535_914_304_213_661_919
        );
        _sv(
            18_611_883_644_907_511_909_590_774_894_315_720_731_532_604_461,
            1_000_000_000_000_000_000_000_000_000_000,
            7,
            false,
            55_185_056_322_850_362_586_847_294_248_925_188_506_721_010_953_092_219_942_824_297_912
        );
        _sv(337_263_108_622, 5, 1_000_000, true, 55_185_056_322_748_615_151_384_903_542_545_054_991_043);
        _sv(
            337_263_108_622,
            1_606_938_044_258_990_275_541_962_092_341_162_602_522_202_993_782_792_835_301_376,
            9,
            false,
            29_119_079_535_967_992_509_154_313
        );
    }

    /// @dev Against nested floors (floor(floor(x/a)/b) = floor(x/(ab))), on bounded amounts where those fit.
    function testFuzz_StableValueMatchesNestedFloor(int24 tp, uint256 a, uint256 other) public view {
        uint160 sp = _sqrt(bound(tp, TickPrice.MIN_TICK, TickPrice.MAX_TICK));
        other = bound(other, 0, type(uint128).max);
        // stable token0: other + floor(a * 2^192 / sp^2); a*2^192/sp fits for a <= 2^64 (sp >= 2^32)
        uint256 a0 = bound(a, 0, 1 << 64);
        assertEq(h.stableValue(sp, other, a0, true), other + VeltraClMath.mulDiv(a0, 1 << 192, sp) / sp);
        // stable token1: other + floor(a * sp^2 / 2^192); a*sp fits for a <= 2^96
        uint256 a1 = bound(a, 0, Q96);
        assertEq(h.stableValue(sp, a1, other, false), other + VeltraClMath.mulDiv(a1 * sp, sp, 1 << 192));
    }

    function test_RevertWhen_StableValueOverflows() public {
        vm.expectRevert();
        h.stableValue(_sqrt(TickPrice.MAX_TICK), type(uint256).max >> 32, 0, false);
        vm.expectRevert();
        h.stableValue(_sqrt(TickPrice.MIN_TICK), 0, type(uint256).max >> 32, true);
    }
}
