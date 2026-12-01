// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {BatchRegistry} from "../src/BatchRegistry.sol";
import {TransferBatchRegistryToTimelock} from "../script/TransferBatchRegistryToTimelock.s.sol";

contract TimelockTestVerifier {
    function verifyProof(bytes32, bytes calldata, bytes calldata) external pure {}
}

/// @dev Stands in for the Safe: any contract code at the address.
contract SafeStub {}

/// @dev The owner model: the registry owner is a TimelockController whose only proposer and
///      executor is the Safe; pause and unpause also wait for the delay.
contract BatchRegistryTimelockTest is Test {
    BatchRegistry internal reg;
    TimelockController internal timelock;
    address internal owner = makeAddr("owner");
    address internal safe;
    uint256 internal constant DELAY = 2 days;

    function setUp() public {
        vm.warp(1_000_000);
        safe = address(new SafeStub());
        reg = BatchRegistry(
            payable(address(
                    new ERC1967Proxy(
                        address(new BatchRegistry()),
                        abi.encodeCall(
                            BatchRegistry.initialize,
                            (
                                owner,
                                makeAddr("sequencer"),
                                address(new TimelockTestVerifier()),
                                bytes32("f"),
                                bytes32("c"),
                                1 hours,
                                1 ether
                            )
                        )
                    )
                ))
        );

        // run() reads these from the environment; the test passes them directly.
        timelock = new TransferBatchRegistryToTimelock().transfer(reg, safe, DELAY, owner);
    }

    function _schedule(bytes memory data, bytes32 salt) internal {
        vm.prank(safe);
        timelock.schedule(address(reg), 0, data, bytes32(0), salt, DELAY);
    }

    function _execute(bytes memory data, bytes32 salt) internal {
        vm.prank(safe);
        timelock.execute(address(reg), 0, data, bytes32(0), salt);
    }

    function _acceptOwnership() internal {
        bytes memory data = abi.encodeCall(reg.acceptOwnership, ());
        _schedule(data, "accept");
        skip(DELAY);
        _execute(data, "accept");
    }

    function test_Script_DeploysTimelockAndStartsTransfer() public {
        assertEq(new TransferBatchRegistryToTimelock().DEFAULT_DELAY(), 48 hours);
        assertEq(timelock.getMinDelay(), DELAY);
        assertTrue(timelock.hasRole(timelock.PROPOSER_ROLE(), safe));
        assertTrue(timelock.hasRole(timelock.CANCELLER_ROLE(), safe));
        assertTrue(timelock.hasRole(timelock.EXECUTOR_ROLE(), safe));
        assertFalse(timelock.hasRole(timelock.PROPOSER_ROLE(), owner));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), owner));
        assertFalse(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0))); // no open executor
        assertEq(reg.owner(), owner);
        assertEq(reg.pendingOwner(), address(timelock));
    }

    function test_AcceptOwnership_OnlyAfterDelay() public {
        bytes memory data = abi.encodeCall(reg.acceptOwnership, ());
        _schedule(data, "accept");
        skip(DELAY - 1);
        vm.prank(safe);
        vm.expectRevert();
        timelock.execute(address(reg), 0, data, bytes32(0), "accept");
        skip(1);
        _execute(data, "accept");
        assertEq(reg.owner(), address(timelock));
    }

    function test_OwnerCall_WorksOnlyThroughTheTimelockAfterTheDelay() public {
        _acceptOwnership();

        // Neither the old owner nor the Safe calls the registry directly.
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, owner));
        reg.setChallengeConfig(2 hours, 1 ether);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, safe));
        reg.setChallengeConfig(2 hours, 1 ether);

        // Only the Safe proposes, with at least the minimum delay.
        bytes memory data = abi.encodeCall(BatchRegistry.setChallengeConfig, (2 hours, 1 ether));
        bytes32 proposer = timelock.PROPOSER_ROLE();
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, owner, proposer)
        );
        timelock.schedule(address(reg), 0, data, bytes32(0), "cfg", DELAY);
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockInsufficientDelay.selector, 1, DELAY));
        timelock.schedule(address(reg), 0, data, bytes32(0), "cfg", 1);

        _schedule(data, "cfg");
        skip(DELAY - 1);
        vm.prank(safe);
        vm.expectRevert();
        timelock.execute(address(reg), 0, data, bytes32(0), "cfg");
        assertEq(reg.challengeWindow(), 1 hours);

        skip(1);
        _execute(data, "cfg");
        assertEq(reg.challengeWindow(), 2 hours);
    }

    function test_Safe_CancelsAScheduledCall() public {
        _acceptOwnership();
        bytes memory data = abi.encodeCall(BatchRegistry.setHaltOnFraud, (false));
        _schedule(data, "halt");
        bytes32 id = timelock.hashOperation(address(reg), 0, data, bytes32(0), "halt");
        vm.prank(safe);
        timelock.cancel(id);
        skip(DELAY);
        vm.prank(safe);
        vm.expectRevert();
        timelock.execute(address(reg), 0, data, bytes32(0), "halt");
        assertTrue(reg.haltOnFraud());
    }

    function test_PauseAndUnpause_GoThroughTheTimelock() public {
        _acceptOwnership();
        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, safe));
        reg.pause();

        bytes memory data = abi.encodeCall(BatchRegistry.pause, ());
        _schedule(data, "pause");
        skip(DELAY - 1);
        vm.prank(safe);
        vm.expectRevert();
        timelock.execute(address(reg), 0, data, bytes32(0), "pause");
        skip(1);
        _execute(data, "pause");
        assertTrue(reg.paused());

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, safe));
        reg.unpause();

        data = abi.encodeCall(BatchRegistry.unpause, ());
        _schedule(data, "unpause");
        skip(DELAY);
        _execute(data, "unpause");
        assertFalse(reg.paused());
    }
}
