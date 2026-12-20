// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title MockTrenchToken (TEST ONLY)
/// @notice A plain token for the probe tests. ANYONE CAN MINT. `balanceOf` is storage slot 0, so a test can set a
///         balance with `vm.store` the way the API sets one with an `eth_call` state override.
contract MockTrenchToken {
    mapping(address account => uint256) public balanceOf; // slot 0
    uint256 public totalSupply; // slot 1

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal virtual {
        require(balanceOf[from] >= amount, "MockTrenchToken: balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

/// @title MockHoneypotToken (TEST ONLY)
/// @notice Can be bought but never sold: a transfer into `pool` reverts unless the pool itself sends it.
contract MockHoneypotToken is MockTrenchToken {
    address public pool;

    function setPool(address pool_) external {
        pool = pool_;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        require(to != pool || msg.sender == pool, "MockHoneypotToken: sells blocked");
        super._transfer(from, to, amount);
    }
}

/// @title MockTaxToken (TEST ONLY)
/// @notice Burns 10% of every transfer: the recipient gets 90% of `amount`.
contract MockTaxToken is MockTrenchToken {
    function _transfer(address from, address to, uint256 amount) internal override {
        uint256 tax = amount / 10;
        super._transfer(from, to, amount);
        balanceOf[to] -= tax;
        totalSupply -= tax;
    }
}

/// @title MockFreezableToken (TEST ONLY)
/// @notice While `frozen`, every transfer reverts (a paused or blacklisting token).
contract MockFreezableToken is MockTrenchToken {
    bool public frozen;

    function setFrozen(bool frozen_) external {
        frozen = frozen_;
    }

    function _transfer(address from, address to, uint256 amount) internal override {
        require(!frozen, "MockFreezableToken: frozen");
        super._transfer(from, to, amount);
    }
}
