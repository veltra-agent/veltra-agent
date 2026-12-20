// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {MockERC20} from "./MockERC20.sol";

/// @title MockERC20Permit (TEST ONLY)
/// @notice A 6-decimal "USDG" with EIP-2612 `permit`, for the credits tests and the local anvil smoke test.
///         ANYONE CAN MINT AND BURN (inherited from MockERC20). Never
///         deploy it to a public network or treat it as a real token.
/// @dev The EIP-712 domain is name "USDG", version "1", the current chain id and this contract's address. The real USDG
///      is named "Global Dollar" (the API's default), so the smoke test sets CREDITS_PERMIT_NAME=USDG. Signatures with
///      a high `s` or a `v` other than 27/28 are refused, like OpenZeppelin's ECDSA.
contract MockERC20Permit is MockERC20 {
    bytes32 public constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("USDG");
    bytes32 private constant VERSION_HASH = keccak256("1");
    uint256 private constant HALF_N = 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0;

    mapping(address owner => uint256) public nonces;

    constructor() MockERC20("USDG", "USDG", 6) {}

    /// @notice Computed on every call, so it follows the chain id.
    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external
    {
        require(block.timestamp <= deadline, "MockERC20Permit: expired");
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner, spender, value, nonces[owner], deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR(), structHash));
        address signer = (uint256(s) <= HALF_N && (v == 27 || v == 28)) ? ecrecover(digest, v, r, s) : address(0);
        require(signer != address(0) && signer == owner, "MockERC20Permit: invalid signature");
        nonces[owner] += 1;
        allowance[owner][spender] = value;
        emit Approval(owner, spender, value);
    }
}
