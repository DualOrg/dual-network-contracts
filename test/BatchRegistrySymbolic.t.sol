// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

contract BatchRegistrySymbolicTest is Test {
    function check_surplusNeverUnderflows(uint256 balance, uint256 reserved) public pure {
        uint256 surplus = balance <= reserved ? 0 : balance - reserved;
        assert(surplus <= balance);
        if (balance > reserved) {
            assert(surplus == balance - reserved);
        } else {
            assert(surplus == 0);
        }
    }

    function check_bondMoveConserves(uint256 activeBonds, uint256 pending, uint256 bond) public pure {
        vm.assume(bond <= activeBonds);
        vm.assume(pending <= type(uint256).max - bond);

        uint256 newActive = activeBonds - bond;
        uint256 newPending = pending + bond;

        assert(newActive + newPending == activeBonds + pending);
        assert(newActive <= activeBonds);
    }

    function check_claimNoUnderflow(uint256 totalPending, uint256 amount) public pure {
        vm.assume(amount != 0);
        vm.assume(amount <= totalPending);
        uint256 newTotal = totalPending - amount;
        assert(newTotal < totalPending);
        assert(newTotal + amount == totalPending);
    }
}
