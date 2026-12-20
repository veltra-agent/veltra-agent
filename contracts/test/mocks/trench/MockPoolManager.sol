// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

interface IMockUnlockCallback {
    function unlockCallback(bytes calldata data) external returns (bytes memory);
}

interface IMockERC20 {
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
}

// Test mock: the int/uint casts move amounts between signed deltas and unsigned balances, all in range.
// forge-lint: disable-start(unsafe-typecast)
/// @title MockPoolManager (TEST ONLY)
/// @notice Just enough of a Uniswap v4 PoolManager to test the probe's v4 path, written from the public interface:
///         `unlock` with a callback, exact-input `swap` on constant-product reserves, `sync` / `settle` / `take`
///         accounting (a caller's delta must be back to zero when `unlock` returns), and `extsload`.
/// @dev Currency `address(0)` is native ETH. The structs mirror v4's ABI. Pool state for `extsload` is written by
///      `setPoolState` at the v4 slots: keccak256(abi.encode(poolId, 6)) for slot0, that slot + 3 for liquidity.
///      `setMaxFill` makes a pool run out of liquidity after that input. Liquidity changes are left out: neither the
///      vault nor the probe makes any in v4.
contract MockPoolManager {
    struct Key {
        address currency0;
        address currency1;
        uint24 fee;
        int24 tickSpacing;
        address hooks;
    }

    struct Params {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    uint256 private constant POOLS_SLOT = 6;
    uint256 private constant LIQUIDITY_OFFSET = 3;

    mapping(bytes32 poolId => uint256[2]) public reserves;
    mapping(address currency => int256) public delta;
    address[] private _touched;
    address private _synced;
    uint256 private _syncedBalance;
    bool private _unlocked;
    mapping(bytes32 poolId => uint256) public maxFill;

    function poolId(Key memory key) public pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }

    /// @notice Records reserves for a pool. The test must also send this contract the tokens and native ETH.
    function seed(Key memory key, uint256 reserve0, uint256 reserve1) external {
        reserves[poolId(key)] = [reserve0, reserve1];
    }

    /// @notice The most input a swap in this pool consumes (a partial fill above it). 0 means no limit.
    function setMaxFill(bytes32 id, uint256 maxIn) external {
        maxFill[id] = maxIn;
    }

    /// @notice Writes slot0 (sqrtPrice, tick, and a non-zero lpFee in the upper bits) and liquidity at v4's slots.
    function setPoolState(bytes32 id, uint160 sqrtPriceX96, int24 tick, uint128 liquidity) external {
        bytes32 slot = keccak256(abi.encode(id, POOLS_SLOT));
        uint256 word = uint256(sqrtPriceX96) | (uint256(uint24(tick)) << 160) | (uint256(3000) << 208);
        bytes32 liquiditySlot = bytes32(uint256(slot) + LIQUIDITY_OFFSET);
        assembly {
            sstore(slot, word)
            sstore(liquiditySlot, liquidity)
        }
    }

    function extsload(bytes32 slot) external view returns (bytes32 value) {
        assembly {
            value := sload(slot)
        }
    }

    function unlock(bytes calldata data) external returns (bytes memory result) {
        require(!_unlocked, "MockPoolManager: already unlocked");
        _unlocked = true;
        result = IMockUnlockCallback(msg.sender).unlockCallback(data);
        for (uint256 i = 0; i < _touched.length; i++) {
            require(delta[_touched[i]] == 0, "MockPoolManager: currency not settled");
        }
        delete _touched;
        _unlocked = false;
    }

    function swap(Key memory key, Params memory params, bytes calldata) external returns (int256) {
        require(_unlocked, "MockPoolManager: locked");
        require(params.amountSpecified < 0, "MockPoolManager: exact input only");
        uint256[2] storage r = reserves[poolId(key)];
        require(r[0] > 0 && r[1] > 0, "MockPoolManager: no pool");

        uint256 amountIn = uint256(-params.amountSpecified);
        uint256 cap = maxFill[poolId(key)];
        if (cap != 0 && amountIn > cap) amountIn = cap;
        (uint256 reserveIn, uint256 reserveOut) = params.zeroForOne ? (r[0], r[1]) : (r[1], r[0]);
        uint256 inAfterFee = amountIn * (1e6 - key.fee) / 1e6;
        uint256 out = reserveOut * inAfterFee / (reserveIn + inAfterFee);

        int128 amount0;
        int128 amount1;
        if (params.zeroForOne) {
            (r[0], r[1]) = (r[0] + amountIn, r[1] - out);
            (amount0, amount1) = (-int128(int256(amountIn)), int128(int256(out)));
        } else {
            (r[0], r[1]) = (r[0] - out, r[1] + amountIn);
            (amount0, amount1) = (int128(int256(out)), -int128(int256(amountIn)));
        }
        _account(key.currency0, amount0);
        _account(key.currency1, amount1);
        return (int256(amount0) << 128) | int256(uint256(uint128(amount1)));
    }

    function sync(address currency) external {
        _synced = currency;
        _syncedBalance = currency == address(0) ? 0 : IMockERC20(currency).balanceOf(address(this));
    }

    function settle() external payable returns (uint256 paid) {
        require(_unlocked, "MockPoolManager: locked");
        address currency = _synced;
        if (currency == address(0)) {
            paid = msg.value;
        } else {
            require(msg.value == 0, "MockPoolManager: value with token");
            paid = IMockERC20(currency).balanceOf(address(this)) - _syncedBalance;
            _synced = address(0);
        }
        _account(currency, int256(paid));
    }

    function take(address currency, address to, uint256 amount) external {
        require(_unlocked, "MockPoolManager: locked");
        _account(currency, -int256(amount));
        if (currency == address(0)) {
            (bool ok,) = to.call{value: amount}("");
            require(ok, "MockPoolManager: native send");
        } else {
            require(IMockERC20(currency).transfer(to, amount), "MockPoolManager: token send");
        }
    }

    function _account(address currency, int256 change) private {
        if (change == 0) return;
        if (delta[currency] == 0) _touched.push(currency);
        delta[currency] += change;
    }
}
// forge-lint: disable-end(unsafe-typecast)
