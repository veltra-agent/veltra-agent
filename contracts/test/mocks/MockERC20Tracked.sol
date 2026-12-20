// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title MockERC20Tracked (TEST ONLY)
/// @notice A plain ERC-20 that records every recipient of a transfer out of one watched address (the LP vault), in
///         order, with the amount. ANYONE CAN MINT, WATCH AND RESET. Never deploy it to a public network.
/// @dev Both `transfer` and `transferFrom` are recorded when the tokens leave the watched address, whoever moves them.
contract MockERC20Tracked {
    string public name;
    string public symbol;
    uint8 public immutable decimals;
    uint256 public totalSupply;

    mapping(address account => uint256) public balanceOf;
    mapping(address owner => mapping(address spender => uint256)) public allowance;

    /// @notice The address whose outgoing transfers are recorded.
    address public watched;
    address[] internal _recipients;
    uint256[] internal _amounts;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    constructor(string memory name_, string memory symbol_, uint8 decimals_) {
        name = name_;
        symbol = symbol_;
        decimals = decimals_;
    }

    // ------------------------------------------------------------------------------------------------ tracking

    function watch(address who) external {
        watched = who;
        delete _recipients;
        delete _amounts;
    }

    function outCount() external view returns (uint256) {
        return _recipients.length;
    }

    function outAt(uint256 i) external view returns (address to, uint256 amount) {
        return (_recipients[i], _amounts[i]);
    }

    // ------------------------------------------------------------------------------------------------- ERC-20

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            require(allowed >= amount, "MockERC20Tracked: allowance");
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(balanceOf[from] >= amount, "MockERC20Tracked: balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        if (from == watched && from != address(0)) {
            _recipients.push(to);
            _amounts.push(amount);
        }
        emit Transfer(from, to, amount);
    }
}
