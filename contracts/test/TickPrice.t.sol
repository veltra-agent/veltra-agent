// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {TickPrice} from "../src/TickPrice.sol";

/// @dev External wrapper, so reverts of the internal library functions can be caught with expectRevert.
contract TickPriceHarness {
    function ratioX128(int24 tick) external pure returns (uint256) {
        return TickPrice.ratioX128(tick);
    }

    function sqrtPriceX96AtTick(int24 tick) external pure returns (uint160) {
        return TickPrice.sqrtPriceX96AtTick(tick);
    }
}

/// @notice TickPrice against the vectors of `script/gen_tick_constants.py` (test/fixtures/tick_vectors.json).
contract TickPriceTest is Test {
    TickPriceHarness internal h;
    string internal vectors;

    function setUp() public {
        h = new TickPriceHarness();
        vectors = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/tick_vectors.json"));
    }

    /// @dev Number of entries in the JSON array at `path`.
    function _count(string memory path) internal view returns (uint256 n) {
        while (vm.keyExistsJson(vectors, string.concat(path, "[", vm.toString(n), "]"))) {
            ++n;
        }
    }

    // ------------------------------------------------------------------------------------------------ ratioX128

    function test_RatioMatchesReferenceVectors() public view {
        uint256 n = _count(".ratio");
        assertEq(n, 40, "ratio vector count");
        for (uint256 i; i < n; ++i) {
            string memory key = string.concat(".ratio[", vm.toString(i), "]");
            int24 tick = int24(vm.parseJsonInt(vectors, string.concat(key, ".tick")));
            uint256 want = vm.parseJsonUint(vectors, string.concat(key, ".ratioX128"));
            uint256 got = h.ratioX128(tick);
            uint256 diff = got > want ? got - want : want - got;
            // relative 1e-12
            assertLe(diff * 1e12, want, string.concat("ratio vector ", vm.toString(i)));
        }
    }

    function test_RatioZeroIsOne() public view {
        assertEq(h.ratioX128(0), 1 << 128);
    }

    function test_RatioBounds() public view {
        // 1.0001^(+-443636) is about 2^(+-64): the Q128 result stays well inside uint256 at both ends.
        assertGt(h.ratioX128(-TickPrice.MAX_ABS_TICK), 1 << 63);
        assertLt(h.ratioX128(TickPrice.MAX_ABS_TICK), 1 << 193);
    }

    function test_RevertWhen_TickOutOfRange() public {
        vm.expectRevert(abi.encodeWithSelector(TickPrice.TickOutOfRange.selector, int24(443_637)));
        h.ratioX128(443_637);
        vm.expectRevert(abi.encodeWithSelector(TickPrice.TickOutOfRange.selector, int24(-443_637)));
        h.ratioX128(-443_637);
        vm.expectRevert(abi.encodeWithSelector(TickPrice.TickOutOfRange.selector, type(int24).min));
        h.ratioX128(type(int24).min);
    }

    function testFuzz_RatioMonotonic(int24 a, int24 b) public view {
        a = int24(bound(a, -TickPrice.MAX_ABS_TICK, TickPrice.MAX_ABS_TICK));
        b = int24(bound(b, -TickPrice.MAX_ABS_TICK, TickPrice.MAX_ABS_TICK));
        if (a == b) {
            assertEq(h.ratioX128(a), h.ratioX128(b));
        } else if (a < b) {
            assertLt(h.ratioX128(a), h.ratioX128(b));
        } else {
            assertGt(h.ratioX128(a), h.ratioX128(b));
        }
    }

    // ------------------------------------------------------------------------------------------ sqrtPriceX96AtTick

    function test_SqrtKnownValues() public view {
        assertEq(h.sqrtPriceX96AtTick(0), 79_228_162_514_264_337_593_543_950_336, "tick 0");
        assertEq(h.sqrtPriceX96AtTick(TickPrice.MIN_TICK), 4_295_128_739, "MIN_TICK");
        assertEq(
            h.sqrtPriceX96AtTick(TickPrice.MAX_TICK),
            1_461_446_703_485_210_103_287_273_052_203_988_822_378_723_970_342,
            "MAX_TICK"
        );
    }

    function test_SqrtSharedVectorsExact() public view {
        uint256 n = _count(".sqrt");
        assertEq(n, 53, "sqrt vector count");
        for (uint256 i; i < n; ++i) {
            string memory key = string.concat(".sqrt[", vm.toString(i), "]");
            int24 tick = int24(vm.parseJsonInt(vectors, string.concat(key, ".tick")));
            uint256 got = h.sqrtPriceX96AtTick(tick);
            // Exactly the generator's simulation of the bit method.
            assertEq(got, vm.parseJsonUint(vectors, string.concat(key, ".sqrtPriceX96")), vm.toString(tick));
            // And close to floor(sqrt(1.0001^tick) * 2^96): within 1 without inversion, 1 + 2^-63 relative with it.
            uint256 floorValue = vm.parseJsonUint(vectors, string.concat(key, ".floorSqrtPriceX96"));
            uint256 tolerance = tick <= 0 ? 1 : 1 + (floorValue >> 63);
            assertApproxEqAbs(got, floorValue, tolerance, vm.toString(tick));
        }
    }

    function testFuzz_SqrtMonotonic(int24 a, int24 b) public view {
        a = int24(bound(a, TickPrice.MIN_TICK, TickPrice.MAX_TICK));
        b = int24(bound(b, TickPrice.MIN_TICK, TickPrice.MAX_TICK));
        if (a == b) {
            assertEq(h.sqrtPriceX96AtTick(a), h.sqrtPriceX96AtTick(b));
        } else if (a < b) {
            assertLt(h.sqrtPriceX96AtTick(a), h.sqrtPriceX96AtTick(b));
        } else {
            assertGt(h.sqrtPriceX96AtTick(a), h.sqrtPriceX96AtTick(b));
        }
    }

    function test_RevertWhen_SqrtTickOutOfRange() public {
        vm.expectRevert(abi.encodeWithSelector(TickPrice.TickOutOfRange.selector, int24(887_273)));
        h.sqrtPriceX96AtTick(887_273);
        vm.expectRevert(abi.encodeWithSelector(TickPrice.TickOutOfRange.selector, int24(-887_273)));
        h.sqrtPriceX96AtTick(-887_273);
        vm.expectRevert(abi.encodeWithSelector(TickPrice.TickOutOfRange.selector, type(int24).max));
        h.sqrtPriceX96AtTick(type(int24).max);
    }
}
