// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

contract StakingNotifySymbolicTest is Test {
    function reconcile(uint256 amount, uint256 leftover, uint256 rewardsDuration, uint256 committed, uint256 pending)
        internal
        pure
        returns (uint256 newCommitted, uint256 newPending, uint256 newRate)
    {
        uint256 totalToSchedule = amount + leftover;
        newRate = totalToSchedule / rewardsDuration;
        uint256 scheduled = newRate * rewardsDuration;
        uint256 dust = totalToSchedule - scheduled;

        newPending = pending;
        if (dust > 0) {
            newPending += dust;
        }

        if (scheduled >= leftover) {
            committed += scheduled - leftover;
        } else {
            committed -= leftover - scheduled;
        }

        if (scheduled == 0) {
            newRate = 0;
        }
        newCommitted = committed;
    }

    function _assume(uint256 amount, uint256 leftover, uint256 rewardsDuration, uint256 committed) internal pure {
        vm.assume(rewardsDuration >= 1 hours && rewardsDuration <= 30 days);
        vm.assume(committed >= leftover);
        vm.assume(amount <= type(uint256).max - leftover);
    }

    function check_conservation(
        uint256 amount,
        uint256 leftover,
        uint256 rewardsDuration,
        uint256 committed,
        uint256 pending
    ) public pure {
        _assume(amount, leftover, rewardsDuration, committed);
        vm.assume(committed <= type(uint256).max - pending);

        uint256 reservedBefore = committed + pending;
        (uint256 newCommitted, uint256 newPending,) = reconcile(amount, leftover, rewardsDuration, committed, pending);
        uint256 reservedAfter = newCommitted + newPending;

        assert(reservedAfter - reservedBefore == amount);
    }

    function check_noUnderflow(
        uint256 amount,
        uint256 leftover,
        uint256 rewardsDuration,
        uint256 committed,
        uint256 pending
    ) public pure {
        _assume(amount, leftover, rewardsDuration, committed);
        vm.assume(committed <= type(uint256).max - pending);

        (uint256 newCommitted,,) = reconcile(amount, leftover, rewardsDuration, committed, pending);
        assert(newCommitted <= committed + amount);
    }

    function testFuzz_DustBounded(uint256 amount, uint256 leftover, uint256 committed, uint256 pending, uint8 pick)
        public
        pure
    {
        uint256 rewardsDuration = pick % 3 == 0 ? 1 hours : (pick % 3 == 1 ? 7 days : 30 days);
        amount = bound(amount, 0, type(uint128).max);
        leftover = bound(leftover, 0, type(uint128).max);
        pending = bound(pending, 0, type(uint128).max);
        committed = bound(committed, leftover, type(uint128).max);

        (, uint256 newPending,) = reconcile(amount, leftover, rewardsDuration, committed, pending);
        uint256 parked = newPending - pending;
        assert(newPending >= pending);
        assert(parked < rewardsDuration);
    }

    function check_rateNeverExceedsFunds(
        uint256 amount,
        uint256 leftover,
        uint256 rewardsDuration,
        uint256 committed,
        uint256 pending
    ) public pure {
        _assume(amount, leftover, rewardsDuration, committed);
        vm.assume(amount < 2 ** 128 && leftover < 2 ** 128);

        (,, uint256 newRate) = reconcile(amount, leftover, rewardsDuration, committed, pending);
        assert(newRate * rewardsDuration <= amount + leftover);
    }
}
