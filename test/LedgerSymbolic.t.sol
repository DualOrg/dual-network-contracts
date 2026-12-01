// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";

contract LedgerSymbolicTest is Test {
    uint256 internal constant BPS_DENOMINATOR = 10_000;

    function split(uint256 fee, uint256 bps) internal pure returns (uint256 toDispatcher, uint256 toTreasury) {
        toDispatcher = (fee * bps) / BPS_DENOMINATOR;
        toTreasury = fee - toDispatcher;
    }

    function _assume(uint256 fee, uint256 bps) internal pure {
        vm.assume(bps <= BPS_DENOMINATOR);
        vm.assume(fee < 2 ** 240);
    }

    function check_splitLossless(uint256 fee, uint256 bps) public pure {
        _assume(fee, bps);
        (uint256 d, uint256 t) = split(fee, bps);
        assert(d + t == fee);
    }

    function check_shareBounds(uint256 fee, uint256 bps) public pure {
        _assume(fee, bps);
        (uint256 d, uint256 t) = split(fee, bps);
        assert(d <= fee);
        assert(t <= fee);
    }

    function testFuzz_DispatcherShareWithinBps(uint256 fee, uint256 bps) public pure {
        fee = bound(fee, 0, type(uint240).max);
        bps = bound(bps, 0, BPS_DENOMINATOR);
        (uint256 d,) = split(fee, bps);
        assert(d * BPS_DENOMINATOR <= fee * bps);
    }

    function testFuzz_BoundaryShares(uint256 fee) public pure {
        fee = bound(fee, 0, type(uint240).max);
        (uint256 dFull, uint256 tFull) = split(fee, BPS_DENOMINATOR);
        assert(dFull == fee && tFull == 0);
        (uint256 dZero, uint256 tZero) = split(fee, 0);
        assert(dZero == 0 && tZero == fee);
    }
}
