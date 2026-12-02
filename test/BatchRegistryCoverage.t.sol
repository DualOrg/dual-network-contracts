// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {BatchRegistry} from "../src/BatchRegistry.sol";
import {ISP1Verifier} from "@sp1-contracts/ISP1Verifier.sol";
import {IFeeDispatcher} from "../src/interfaces/IFeeDispatcher.sol";
import {Commitments} from "./helpers/Commitments.sol";

contract CovVerifier is ISP1Verifier {
    bool public shouldRevert;

    function setRevert(bool v) external {
        shouldRevert = v;
    }

    function verifyProof(bytes32, bytes calldata, bytes calldata) external view override {
        if (shouldRevert) revert("bad proof");
    }
}

contract CovReject {
    receive() external payable {
        revert("no");
    }
}

contract CovDispatcher is IFeeDispatcher {
    uint8 public mode;

    function setMode(uint8 m) external {
        mode = m;
    }

    function dispatchFee(bytes32, uint256) external view override returns (bool) {
        if (mode == 2) revert("revert");
        return mode == 0;
    }

    function dispatchLedgerFee(bytes32, uint256) external payable override returns (bool) {
        return true;
    }
}

contract CovRejectingChallenger {
    BatchRegistry public reg;

    function setReg(BatchRegistry _r) external {
        reg = _r;
    }

    function challenge(bytes32 bh, uint256 bond) external {
        reg.challengeBatch{value: bond}(bh);
    }

    function claim() external {
        reg.claimWithdrawal();
    }

    receive() external payable {
        revert("reject");
    }
}

contract BatchRegistryCoverageTest is Test {
    BatchRegistry internal reg;
    CovVerifier internal verifier;

    address internal owner = makeAddr("owner");
    address internal sequencer = makeAddr("sequencer");
    address internal challenger = makeAddr("challenger");

    uint256 internal constant WINDOW = 1 hours;
    uint256 internal constant BOND = 100_000 ether;
    bytes32 internal constant FRAUD = keccak256("fraud");
    bytes32 internal constant CKPT = keccak256("ckpt");

    function setUp() public {
        vm.warp(1_000_000);
        verifier = new CovVerifier();
        BatchRegistry impl = new BatchRegistry();
        reg = BatchRegistry(
            payable(address(
                    new ERC1967Proxy(
                        address(impl),
                        abi.encodeCall(
                            BatchRegistry.initialize, (owner, sequencer, address(verifier), FRAUD, CKPT, WINDOW, BOND)
                        )
                    )
                ))
        );
    }

    function _commit(uint256 fee) internal returns (bytes32) {
        bytes memory p = Commitments.next(reg, keccak256("root"));
        vm.prank(sequencer);
        reg.commitBatch(p, "uri", fee);
        return Commitments.batchHash(p);
    }

    function test_Init_Reverts() public {
        BatchRegistry impl = new BatchRegistry();
        bytes memory base =
            abi.encodeCall(BatchRegistry.initialize, (owner, sequencer, address(verifier), FRAUD, CKPT, WINDOW, BOND));
        base;
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        new ERC1967Proxy(
            address(impl),
            abi.encodeCall(
                BatchRegistry.initialize, (address(0), sequencer, address(verifier), FRAUD, CKPT, WINDOW, BOND)
            )
        );
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        new ERC1967Proxy(
            address(impl),
            abi.encodeCall(BatchRegistry.initialize, (owner, address(0), address(verifier), FRAUD, CKPT, WINDOW, BOND))
        );
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        new ERC1967Proxy(
            address(impl),
            abi.encodeCall(BatchRegistry.initialize, (owner, sequencer, address(0), FRAUD, CKPT, WINDOW, BOND))
        );
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        new ERC1967Proxy(
            address(impl),
            abi.encodeCall(BatchRegistry.initialize, (owner, sequencer, address(verifier), FRAUD, CKPT, 0, BOND))
        );
    }

    function test_Commit_RevertsForNonSequencer() public {
        bytes memory p = Commitments.next(reg, keccak256("r"));
        vm.expectRevert(BatchRegistry.Unauthorized.selector);
        reg.commitBatch(p, "uri", 0);
    }

    function test_CommitWithProof_Guards() public {
        bytes memory p = Commitments.next(reg, keccak256("r"));
        bytes memory pv = Commitments.publicValues(reg, p);
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.commitBatchWithProof(bytes.concat(p, hex"00"), "p", pv, "uri", 0);
        bytes memory v3 = bytes.concat(p);
        v3[0] = 0x01;
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.commitBatchWithProof(v3, "p", pv, "uri", 0);
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.EmptyDataURI.selector);
        reg.commitBatchWithProof(p, "p", pv, "", 0);
        bytes memory off = Commitments.preimage(1, keccak256("x"), bytes32(0), keccak256("r"));
        bytes memory offPv = Commitments.publicValues(reg, off);
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.ChainBroken.selector);
        reg.commitBatchWithProof(off, "p", offPv, "uri", 0);
        bytes memory badPv = abi.encode(bytes32(0), keccak256("other"), bytes32(0), keccak256("r"), bytes32(0));
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.InvalidProof.selector);
        reg.commitBatchWithProof(p, "p", badPv, "uri", 0);
    }

    function test_CommitWithProof_FinalizesAndDispatchesNoFee() public {
        bytes memory p = Commitments.next(reg, keccak256("r"));
        bytes memory pv = Commitments.publicValues(reg, p);
        vm.prank(sequencer);
        reg.commitBatchWithProof(p, "p", pv, "uri", 0);
        bytes32 bh = Commitments.batchHash(p);
        assertTrue(reg.getBatchInfo(bh).isFinalized);
        assertTrue(reg.getBatchInfo(bh).feeDispatched);
    }

    function test_Finalize_NoDispatcherParksFee() public {
        bytes32 bh = _commit(5 ether);
        vm.warp(block.timestamp + WINDOW + 1);
        reg.finalizeBatch(bh);
        assertEq(reg.pendingFeeDispatch(bh), 5 ether);
    }

    function test_Challenge_Guards() public {
        bytes32 bh = _commit(0);
        vm.deal(challenger, BOND);
        vm.prank(challenger);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.challengeBatch{value: BOND}(keccak256("nope"));
        vm.deal(challenger, BOND);
        vm.prank(challenger);
        vm.expectRevert(BatchRegistry.BondTooLow.selector);
        reg.challengeBatch{value: BOND - 1}(bh);
        vm.warp(block.timestamp + WINDOW + 1);
        vm.deal(challenger, BOND);
        vm.prank(challenger);
        vm.expectRevert(BatchRegistry.ChallengePeriodActive.selector);
        reg.challengeBatch{value: BOND}(bh);
    }

    function test_Resolve_RevertsWhenNotChallenged() public {
        bytes32 bh = _commit(0);
        bytes memory pv = abi.encode(bytes32(0), keccak256("c"), bytes32(0), keccak256("root"), bytes32(0));
        vm.expectRevert(BatchRegistry.BatchNotChallenged.selector);
        reg.resolveChallenge(bh, "p", pv);
    }

    function test_Finalize_Guards() public {
        bytes32 bh = _commit(0);
        vm.expectRevert(BatchRegistry.ChallengePeriodActive.selector);
        reg.finalizeBatch(bh);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.finalizeBatch(keccak256("nope"));
        vm.warp(block.timestamp + WINDOW + 1);
        reg.finalizeBatch(bh);
        vm.expectRevert(BatchRegistry.AlreadyFinalized.selector);
        reg.finalizeBatch(bh);
    }

    function test_RetryDispatch_RevertsWhenNoPending() public {
        vm.expectRevert(BatchRegistry.NoPendingDispatch.selector);
        reg.retryDispatchFee(keccak256("x"));
    }

    function test_Claim_RevertsWhenNothing() public {
        vm.expectRevert(BatchRegistry.NothingToClaim.selector);
        reg.claimWithdrawal();
    }

    function test_RecordCheckpoint_Reverts() public {
        bytes32 bh = _commit(0);
        skip(WINDOW + 1);
        reg.finalizeBatch(bh);

        vm.expectRevert(BatchRegistry.UseFinalizeCheckpoint.selector);
        reg.recordCheckpoint("p", abi.encode(bytes32(0), bh), "uri");
    }

    function test_Admin_Guards() public {
        vm.startPrank(owner);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.setSequencer(address(0));
        vm.expectRevert(BatchRegistry.UnchangedValue.selector);
        reg.setSequencer(sequencer);

        vm.expectRevert(BatchRegistry.UnchangedValue.selector);
        reg.setFeeDispatcher(address(0));

        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.setChallengeConfig(0, BOND);
        reg.setMinChallengeBond(2 ether);
        vm.expectRevert(BatchRegistry.BondBelowMinimum.selector);
        reg.setChallengeConfig(WINDOW, 1 ether);

        vm.expectRevert(BatchRegistry.UnchangedValue.selector);
        reg.setHaltOnFraud(true);
        vm.stopPrank();
    }

    function test_EmergencyWithdraw_Guards() public {
        vm.startPrank(owner);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.emergencyWithdraw(payable(address(0)), 1);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.emergencyWithdraw(payable(owner), 0);
        vm.expectRevert(BatchRegistry.NoSurplus.selector);
        reg.emergencyWithdraw(payable(owner), 1 ether);
        vm.stopPrank();

        vm.deal(address(reg), 3 ether);
        vm.startPrank(owner);
        vm.expectRevert(BatchRegistry.AmountExceedsSurplus.selector);
        reg.emergencyWithdraw(payable(owner), 4 ether);
        CovReject bad = new CovReject();
        vm.expectRevert(BatchRegistry.TransferFailed.selector);
        reg.emergencyWithdraw(payable(address(bad)), 1 ether);
        reg.emergencyWithdraw(payable(owner), 1 ether);
        vm.stopPrank();
        assertEq(owner.balance, 1 ether);
    }

    function test_RetryDispatch_AllPaths() public {
        CovDispatcher disp = new CovDispatcher();
        bytes32 bh = _commit(5 ether);
        vm.warp(block.timestamp + WINDOW + 1);
        reg.finalizeBatch(bh);
        assertEq(reg.pendingFeeDispatch(bh), 5 ether);

        vm.prank(owner);
        reg.setFeeDispatcher(address(disp));

        disp.setMode(1);
        reg.retryDispatchFee(bh);
        assertEq(reg.pendingFeeDispatch(bh), 5 ether);

        disp.setMode(2);
        reg.retryDispatchFee(bh);
        assertEq(reg.pendingFeeDispatch(bh), 5 ether);

        disp.setMode(0);
        reg.retryDispatchFee(bh);
        assertEq(reg.pendingFeeDispatch(bh), 0);
        assertTrue(reg.getBatchInfo(bh).feeDispatched);
    }

    function test_Resolve_InvalidInputAndProof() public {
        bytes memory pv = abi.encode(bytes32(0), keccak256("c"), bytes32(0), keccak256("root"), bytes32(0));
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.resolveChallenge(keccak256("nope"), "p", pv);

        bytes32 bh = _commit(0);
        vm.deal(challenger, BOND);
        vm.prank(challenger);
        reg.challengeBatch{value: BOND}(bh);

        bytes memory badPv = abi.encode(keccak256("x"), keccak256("y"), bytes32(0), keccak256("root"), bytes32(0));
        vm.expectRevert(BatchRegistry.InvalidProof.selector);
        reg.resolveChallenge(bh, "p", badPv);
    }

    function test_Claim_RestoresOnFailedSend() public {
        CovRejectingChallenger atk = new CovRejectingChallenger();
        atk.setReg(reg);

        bytes memory p = Commitments.next(reg, keccak256("root"));
        vm.prank(sequencer);
        reg.commitBatch(p, "uri", 0);
        bytes32 bh = Commitments.batchHash(p);
        vm.deal(address(atk), BOND);
        atk.challenge(bh, BOND);

        bytes memory pv = abi.encode(bytes32(0), Commitments.commitment(p), bytes32(0), keccak256("fraud"), bytes32(0));
        reg.resolveChallenge(bh, "p", pv);
        assertEq(reg.pendingWithdrawals(address(atk)), BOND);

        vm.expectRevert(BatchRegistry.TransferFailed.selector);
        atk.claim();
        assertEq(reg.pendingWithdrawals(address(atk)), BOND);
        assertEq(reg.totalPendingWithdrawals(), BOND);
    }

    function test_IsBatchFinalized_UnknownReturnsFalse() public view {
        assertFalse(reg.isBatchFinalized(keccak256("nope")));
    }

    function test_SetBatchState_And_CheckpointState() public {
        bytes32 bh = _commit(0);
        vm.startPrank(owner);
        reg.pause();
        reg.setBatchState(bh, keccak256("root"), 1);
        assertEq(reg.lastBatchHash(), bh);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.setBatchState(bh, keccak256("wrong"), 1);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.setCheckpointState(bh, 999);
        vm.stopPrank();
    }
}
