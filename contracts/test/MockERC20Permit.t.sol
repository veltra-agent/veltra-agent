// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {MockERC20Permit} from "./mocks/MockERC20Permit.sol";

/// @notice The TEST ONLY EIP-2612 token used by the credits anvil smoke test. It must accept exactly the permit
///         the API builds (`services/credits/usdg.py`): domain name "USDG", version "1", the chain id and the token
///         address; and refuse a wrong signer, an expired deadline and a reused nonce.
contract MockERC20PermitTest is Test {
    event Approval(address indexed owner, address indexed spender, uint256 value);

    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    MockERC20Permit internal token;
    uint256 internal ownerKey = 0xA11CE;
    uint256 internal otherKey = 0xB0B;
    address internal owner;
    address internal spender = address(0x5EED);
    address internal treasury = address(0x7EA5);

    function setUp() public {
        token = new MockERC20Permit();
        owner = vm.addr(ownerKey);
        token.mint(owner, 100e6);
        vm.warp(1_800_000_000);
    }

    function _sign(uint256 key, address owner_, uint256 value, uint256 nonce, uint256 deadline)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 structHash = keccak256(abi.encode(PERMIT_TYPEHASH, owner_, spender, value, nonce, deadline));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", token.DOMAIN_SEPARATOR(), structHash));
        (v, r, s) = vm.sign(key, digest);
    }

    function test_Metadata() public view {
        assertEq(token.name(), "USDG");
        assertEq(token.symbol(), "USDG");
        assertEq(token.decimals(), 6);
    }

    function test_DomainSeparator_IsUsdgVersion1OnThisChain() public view {
        bytes32 expected =
            keccak256(abi.encode(DOMAIN_TYPEHASH, keccak256("USDG"), keccak256("1"), block.chainid, address(token)));
        assertEq(token.DOMAIN_SEPARATOR(), expected);
    }

    function test_DomainSeparator_FollowsTheChainId() public {
        bytes32 before = token.DOMAIN_SEPARATOR();
        vm.chainId(31_337 + 1);
        assertTrue(token.DOMAIN_SEPARATOR() != before);
    }

    function test_Permit_SetsTheAllowanceAndBumpsTheNonce() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _sign(ownerKey, owner, 5e6, 0, deadline);
        vm.expectEmit(true, true, false, true, address(token));
        emit Approval(owner, spender, 5e6);
        vm.prank(spender); // anyone may submit a permit; the spender does in Veltra
        token.permit(owner, spender, 5e6, deadline, v, r, s);
        assertEq(token.allowance(owner, spender), 5e6);
        assertEq(token.nonces(owner), 1);
    }

    function test_Permit_ThenTransferFromToTheTreasury() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _sign(ownerKey, owner, 5e6, 0, deadline);
        token.permit(owner, spender, 5e6, deadline, v, r, s);
        vm.prank(spender);
        assertTrue(token.transferFrom(owner, treasury, 150_000));
        assertEq(token.balanceOf(treasury), 150_000);
        assertEq(token.allowance(owner, spender), 5e6 - 150_000);
    }

    function test_Permit_ToZeroRevokes() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _sign(ownerKey, owner, 5e6, 0, deadline);
        token.permit(owner, spender, 5e6, deadline, v, r, s);
        (v, r, s) = _sign(ownerKey, owner, 0, 1, deadline);
        token.permit(owner, spender, 0, deadline, v, r, s);
        assertEq(token.allowance(owner, spender), 0);
        assertEq(token.nonces(owner), 2);
    }

    function test_RevertWhen_WrongSigner() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _sign(otherKey, owner, 5e6, 0, deadline);
        vm.expectRevert(bytes("MockERC20Permit: invalid signature"));
        token.permit(owner, spender, 5e6, deadline, v, r, s);
        assertEq(token.allowance(owner, spender), 0);
        assertEq(token.nonces(owner), 0);
    }

    function test_RevertWhen_ValueDiffersFromTheSignedOne() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _sign(ownerKey, owner, 5e6, 0, deadline);
        vm.expectRevert(bytes("MockERC20Permit: invalid signature"));
        token.permit(owner, spender, 50e6, deadline, v, r, s);
    }

    function test_RevertWhen_Expired() public {
        uint256 deadline = block.timestamp - 1;
        (uint8 v, bytes32 r, bytes32 s) = _sign(ownerKey, owner, 5e6, 0, deadline);
        vm.expectRevert(bytes("MockERC20Permit: expired"));
        token.permit(owner, spender, 5e6, deadline, v, r, s);
    }

    function test_Permit_AtTheDeadlineSecondIsAccepted() public {
        uint256 deadline = block.timestamp;
        (uint8 v, bytes32 r, bytes32 s) = _sign(ownerKey, owner, 5e6, 0, deadline);
        token.permit(owner, spender, 5e6, deadline, v, r, s);
        assertEq(token.allowance(owner, spender), 5e6);
    }

    function test_RevertWhen_NonceReused() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _sign(ownerKey, owner, 5e6, 0, deadline);
        token.permit(owner, spender, 5e6, deadline, v, r, s);
        vm.prank(spender);
        token.transferFrom(owner, treasury, 1e6);
        vm.expectRevert(bytes("MockERC20Permit: invalid signature"));
        token.permit(owner, spender, 5e6, deadline, v, r, s); // a replay must not restore the allowance
        assertEq(token.allowance(owner, spender), 4e6);
        assertEq(token.nonces(owner), 1);
    }

    function test_RevertWhen_HighS() public {
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) = _sign(ownerKey, owner, 5e6, 0, deadline);
        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes32 highS = bytes32(n - uint256(s));
        uint8 flippedV = v == 27 ? 28 : 27;
        vm.expectRevert(bytes("MockERC20Permit: invalid signature"));
        token.permit(owner, spender, 5e6, deadline, flippedV, r, highS);
    }
}
