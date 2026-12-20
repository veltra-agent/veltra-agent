// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IMockV3SwapCallback {
    function uniswapV3SwapCallback(int256 amount0Delta, int256 amount1Delta, bytes calldata data) external;
}

interface IMockV3MintCallback {
    function uniswapV3MintCallback(uint256 amount0Owed, uint256 amount1Owed, bytes calldata data) external;
}

interface IMockToken {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

// Test mock: the int/uint casts move amounts between signed deltas and unsigned balances, all in range.
// forge-lint: disable-start(unsafe-typecast)
/// @title MockV3Pool (TEST ONLY)
/// @notice A constant-product pool behind the V3 swap interface: exact input only, fee in millionths, reserves are the
///         pool's token balances. It asks for payment through `uniswapV3SwapCallback`, then pays out.
/// @dev Unlike a real V3 pool it prices the input it actually received, so a fee-on-transfer token can still be sold
///      (losing the tax). A real V3 pool would revert instead, which the probe reports as "cannot be sold" too.
///      Liquidity (for the trench vault tests): positions are keyed by (owner, lower, upper). One unit of liquidity
///      costs one raw unit of each token the range needs at the current tick: token0 only below the range, token1 only
///      at or above it, both inside it. Fees are added by tests.
///      `setMaxFill` makes the pool run out of liquidity after that input, so a larger swap fills in part.
///      `setOvercharge` makes it bill more input than the swap asked for, which no real pool does.
contract MockV3Pool {
    address public immutable token0;
    address public immutable token1;
    uint24 public immutable fee;
    int24 public immutable tickSpacing;
    address public immutable factory;

    uint128 public liquidity;
    uint160 private _sqrtPriceX96;
    int24 private _tick;

    uint256 public maxFill;
    uint256 public overcharge;
    mapping(bytes32 positionKey => uint128) public positionLiquidity;
    mapping(bytes32 positionKey => uint256[2]) private _owed;

    constructor(address tokenA, address tokenB, uint24 fee_, int24 tickSpacing_, address factory_) {
        (token0, token1) = tokenA < tokenB ? (tokenA, tokenB) : (tokenB, tokenA);
        fee = fee_;
        tickSpacing = tickSpacing_;
        factory = factory_;
    }

    function setSlot0(uint160 sqrtPriceX96, int24 tick) external {
        _sqrtPriceX96 = sqrtPriceX96;
        _tick = tick;
    }

    function setLiquidity(uint128 liquidity_) external {
        liquidity = liquidity_;
    }

    /// @notice The most input a swap consumes (a partial fill above it). 0 means no limit.
    function setMaxFill(uint256 maxIn) external {
        maxFill = maxIn;
    }

    /// @notice What every swap takes on top of the input asked for.
    function setOvercharge(uint256 extraIn) external {
        overcharge = extraIn;
    }

    /// @notice Sets the slot0 price to the constant-product spot price of the current balances (tick unchanged).
    function syncPrice() external {
        uint256 b0 = IMockToken(token0).balanceOf(address(this));
        uint256 b1 = IMockToken(token1).balanceOf(address(this));
        _sqrtPriceX96 = uint160(_sqrt(b1 * 2 ** 96 / b0) * 2 ** 48);
    }

    function positionKey(address owner, int24 lower, int24 upper) public pure returns (bytes32) {
        return keccak256(abi.encode(owner, lower, upper));
    }

    /// @notice Test helper: credits fees to a position. The pool must hold the tokens.
    function addFees(address owner, int24 lower, int24 upper, uint256 fee0, uint256 fee1) external {
        bytes32 key = positionKey(owner, lower, upper);
        _owed[key][0] += fee0;
        _owed[key][1] += fee1;
    }

    function mint(address recipient, int24 lower, int24 upper, uint128 amount, bytes calldata data)
        external
        returns (uint256 a0, uint256 a1)
    {
        require(lower < upper && amount > 0, "MockV3Pool: bad mint");
        require(lower % tickSpacing == 0 && upper % tickSpacing == 0, "MockV3Pool: tick spacing");
        (a0, a1) = amountsFor(lower, upper, amount);
        uint256 b0 = IMockToken(token0).balanceOf(address(this));
        uint256 b1 = IMockToken(token1).balanceOf(address(this));
        IMockV3MintCallback(msg.sender).uniswapV3MintCallback(a0, a1, data);
        require(IMockToken(token0).balanceOf(address(this)) >= b0 + a0, "MockV3Pool: M0");
        require(IMockToken(token1).balanceOf(address(this)) >= b1 + a1, "MockV3Pool: M1");
        positionLiquidity[positionKey(recipient, lower, upper)] += amount;
    }

    function burn(int24 lower, int24 upper, uint128 amount) external returns (uint256 a0, uint256 a1) {
        bytes32 key = positionKey(msg.sender, lower, upper);
        require(positionLiquidity[key] > 0, "MockV3Pool: NP");
        positionLiquidity[key] -= amount;
        (a0, a1) = amountsFor(lower, upper, amount);
        _owed[key][0] += a0;
        _owed[key][1] += a1;
    }

    function collect(address recipient, int24 lower, int24 upper, uint128 req0, uint128 req1)
        external
        returns (uint128 c0, uint128 c1)
    {
        uint256[2] storage owed = _owed[positionKey(msg.sender, lower, upper)];
        c0 = uint128(owed[0] < req0 ? owed[0] : req0);
        c1 = uint128(owed[1] < req1 ? owed[1] : req1);
        owed[0] -= c0;
        owed[1] -= c1;
        if (c0 > 0) require(IMockToken(token0).transfer(recipient, c0), "MockV3Pool: collect0");
        if (c1 > 0) require(IMockToken(token1).transfer(recipient, c1), "MockV3Pool: collect1");
    }

    function amountsFor(int24 lower, int24 upper, uint128 amount) public view returns (uint256 a0, uint256 a1) {
        if (_tick < lower) return (amount, 0);
        if (_tick >= upper) return (0, amount);
        return (amount, amount);
    }

    function _sqrt(uint256 x) private pure returns (uint256 y) {
        if (x == 0) return 0;
        y = x;
        uint256 z = (x + 1) / 2;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }

    function slot0() external view returns (uint160, int24, uint16, uint16, uint16, uint8, bool) {
        return (_sqrtPriceX96, _tick, 1, 1, 1, 0, true);
    }

    function amountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) public view returns (uint256) {
        uint256 inAfterFee = amountIn * (1e6 - fee) / 1e6;
        return reserveOut * inAfterFee / (reserveIn + inAfterFee);
    }

    function swap(address recipient, bool zeroForOne, int256 amountSpecified, uint160, bytes calldata data)
        external
        returns (int256 amount0, int256 amount1)
    {
        require(amountSpecified > 0, "MockV3Pool: exact input only");
        if (maxFill != 0 && uint256(amountSpecified) > maxFill) amountSpecified = int256(maxFill);
        amountSpecified += int256(overcharge);
        (address tokenIn, address tokenOut) = zeroForOne ? (token0, token1) : (token1, token0);
        uint256 reserveIn = IMockToken(tokenIn).balanceOf(address(this));
        uint256 reserveOut = IMockToken(tokenOut).balanceOf(address(this));

        uint256 quoted = amountOut(uint256(amountSpecified), reserveIn, reserveOut);
        (amount0, amount1) = zeroForOne ? (amountSpecified, -int256(quoted)) : (-int256(quoted), amountSpecified);
        IMockV3SwapCallback(msg.sender).uniswapV3SwapCallback(amount0, amount1, data);

        (uint256 received, uint256 out) = _payOut(recipient, tokenIn, tokenOut, reserveIn, reserveOut);
        (amount0, amount1) = zeroForOne ? (int256(received), -int256(out)) : (-int256(out), int256(received));
    }

    function _payOut(address recipient, address tokenIn, address tokenOut, uint256 reserveIn, uint256 reserveOut)
        private
        returns (uint256 received, uint256 out)
    {
        received = IMockToken(tokenIn).balanceOf(address(this)) - reserveIn;
        require(received > 0, "MockV3Pool: nothing paid");
        out = amountOut(received, reserveIn, reserveOut);
        require(IMockToken(tokenOut).transfer(recipient, out), "MockV3Pool: pay out");
    }
}
// forge-lint: disable-end(unsafe-typecast)
