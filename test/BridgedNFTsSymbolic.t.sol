// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

contract BridgedNFTsSymbolicTest is Test {
    uint256 internal constant FORCE_EXIT_DELAY = 7 days;

    function _tooEarly(uint256 requestedAt, uint256 nowTs) internal pure returns (bool) {
        return nowTs <= requestedAt + FORCE_EXIT_DELAY;
    }

    function check_deadlineNoOverflow(uint256 requestedAt) public pure {
        vm.assume(requestedAt < 2 ** 250);
        uint256 deadline = requestedAt + FORCE_EXIT_DELAY;
        assert(deadline > requestedAt);
    }

    function check_boundaryExact(uint256 requestedAt, uint256 nowTs) public pure {
        vm.assume(requestedAt < 2 ** 250);
        uint256 deadline = requestedAt + FORCE_EXIT_DELAY;

        if (nowTs <= deadline) {
            assert(_tooEarly(requestedAt, nowTs));
        } else {
            assert(!_tooEarly(requestedAt, nowTs));
        }
        assert(_tooEarly(requestedAt, deadline));
    }
}
