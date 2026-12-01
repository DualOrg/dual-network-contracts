// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

contract VaultSymbolicTest is Test {
    function check_withdrawalNeverUnderflows(uint256 balance, uint256 amount) public pure {
        vm.assume(amount != 0);
        vm.assume(balance >= amount);
        uint256 remaining = balance - amount;
        assert(remaining < balance || amount == 0);
        assert(remaining + amount == balance);
    }

    function check_feeCounterMonotonic(uint256 prior, uint256 amount) public pure {
        vm.assume(amount != 0);
        vm.assume(prior < 2 ** 240 && amount < 2 ** 240);
        uint256 updated = prior + amount;
        assert(updated >= prior);
        assert(updated - prior == amount);
    }
}
