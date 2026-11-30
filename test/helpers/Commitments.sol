// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BatchRegistry} from "../../src/BatchRegistry.sol";

/// @dev Builds V4 batch commitment preimages, `borsh(BatchCommitment)` (protocol V4 spec 9.1), and
///      the values the registry derives from them. Fields the registry does not read (id,
///      action_count, actions_root, when_created) are zero; `sequence` keeps preimages distinct.
library Commitments {
    function preimage(uint64 sequence, bytes32 prevHash, bytes32 prevRoot, bytes32 newRoot)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(
            bytes4(0x04000000), // version 4, u32 little-endian
            bytes12(0), // id
            _le64(sequence),
            bytes4(0), // action_count
            bytes32(0), // actions_root
            prevHash,
            prevRoot,
            newRoot,
            bytes8(0) // when_created
        );
    }

    /// @dev The next preimage on `r`: continues its last batch hash and root.
    function next(BatchRegistry r, bytes32 newRoot) internal view returns (bytes memory) {
        return preimage(uint64(r.batchCount() + 1), r.lastBatchHash(), r.lastIntegrityRoot(), newRoot);
    }

    function prevHash(bytes memory p) internal pure returns (bytes32) {
        return _word(p, 60);
    }

    function prevRoot(bytes memory p) internal pure returns (bytes32) {
        return _word(p, 92);
    }

    function newRoot(bytes memory p) internal pure returns (bytes32) {
        return _word(p, 124);
    }

    function commitment(bytes memory p) internal pure returns (bytes32) {
        return sha256(p);
    }

    /// @dev `sha256(prev_hash || commitment)` (spec 9.2).
    function batchHash(bytes memory p) internal pure returns (bytes32) {
        return sha256(abi.encodePacked(prevHash(p), sha256(p)));
    }

    /// @dev The batch program's public values for `p` on `r` (its domain separator).
    function publicValues(BatchRegistry r, bytes memory p) internal view returns (bytes memory) {
        return abi.encode(prevHash(p), sha256(p), prevRoot(p), newRoot(p), r.domainSeparator());
    }

    function _word(bytes memory p, uint256 offset) private pure returns (bytes32 w) {
        assembly {
            w := mload(add(add(p, 32), offset))
        }
    }

    function _le64(uint64 v) private pure returns (bytes8 r) {
        for (uint256 i = 0; i < 8; i++) {
            r |= bytes8(uint64(uint8(v >> (8 * i))) << (8 * (7 - i)));
        }
    }
}
