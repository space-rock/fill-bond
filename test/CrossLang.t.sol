// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";

/// @notice Pins the fillKey formula to fixed constants that bench/selftest.ts checks too, so the Solidity and
/// TypeScript implementations cannot silently drift apart. The last vector is a fillKey Base emitted for a live release.
contract CrossLangTest is Test {
    function _key(bytes32 orderId, uint256 seq) internal pure returns (bytes32) {
        return keccak256(abi.encode(orderId, seq));
    }

    function test_fillKey_vectors_match_the_typescript_implementation() public pure {
        bytes32 o1 = bytes32(uint256(1));
        bytes32 oa = bytes32(hex"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa");
        assertEq(_key(o1, 1), 0xcc69885fda6bcc1a4ace058b4a62bf5e179ea78fd58a1ccd71c22cc9b688792f);
        assertEq(_key(oa, 7), 0xa6b3c71c0edd5020cc35de6b2ab84650e2c6341a6be7d0aea128b79dc7aa9710);
        assertEq(_key(oa, 2 ** 64), 0x757490bc0044576b426ebb36a8aa5c2f717e529e8aae5233112ec3892f31a204);
        // emitted by the deployed OriginSettler for fill #1 of the live scenario order
        assertEq(
            _key(0x6889844675d347ceecb2b4783b5f8b9b3e192d9c69403954e585f1d7efb90a8f, 1),
            0x805d877012cac000058dd856df81c3af10e838ebe021bfdc01f34a24d2b25dc6
        );
    }
}
