// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {BatchRegistry} from "../src/BatchRegistry.sol";
import {BatchRegistryV1} from "./legacy/BatchRegistryV1.sol";
import {CheckpointFixture} from "./BatchRegistryCheckpoint.t.sol";
import {Commitments} from "./helpers/Commitments.sol";

contract BatchRegistryHardeningTest is CheckpointFixture {
    event BatchRejected(uint256 indexed batchNumber, bytes32 indexed batchHash);
    event ChallengeExpired(uint256 indexed batchNumber, address indexed challenger, uint256 bondAmount);

    function _info(bytes32 h) internal view returns (BatchRegistry.BatchInfo memory) {
        return reg.getBatchInfo(h);
    }

    function _challenge(bytes32 h) internal {
        vm.deal(challenger, BOND);
        vm.prank(challenger);
        reg.challengeBatch{value: BOND}(h);
    }

    function _batchPv(uint256 n) internal view returns (bytes memory) {
        bytes memory p = Commitments.preimage(uint64(n), hashes[n - 1], _root(n - 1), _root(n));
        return Commitments.publicValues(reg, p);
    }

    function _fraudPv(uint256 n) internal view returns (bytes memory) {
        bytes memory p = Commitments.preimage(uint64(n), hashes[n - 1], _root(n - 1), _root(n));
        return abi.encode(hashes[n - 1], Commitments.commitment(p), _root(n - 1), bytes32(uint256(0xdead)), domain);
    }

    function test_CommitWithProof_RefusesBatchFromAnotherRoot() public {
        _commit(address(reg), 1);
        skip(WINDOW);
        reg.finalizeBatch(hashes[1]);

        bytes memory p = Commitments.preimage(2, hashes[1], bytes32(0), keccak256("r"));
        bytes memory pv = Commitments.publicValues(reg, p);
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.ChainBroken.selector);
        reg.commitBatchWithProof(p, "p", pv, "u", 0);
    }

    function test_CommitWithProof_RefusesPublicValuesOfAnotherPrevRoot() public {
        bytes memory p = Commitments.next(reg, _root(1));
        bytes memory pv = abi.encode(bytes32(0), Commitments.commitment(p), keccak256("other"), _root(1), domain);
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.InvalidProof.selector);
        reg.commitBatchWithProof(p, "p", pv, "u", 0);
        pv = abi.encode(bytes32(0), Commitments.commitment(p), bytes32(0), _root(1));
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.InvalidProof.selector);
        reg.commitBatchWithProof(p, "p", pv, "u", 0);
    }

    function test_CommitBatch_RefusesWrongPrevRoot() public {
        _commit(address(reg), 1);
        bytes memory p = Commitments.preimage(2, hashes[1], keccak256("old"), _root(2));
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.ChainBroken.selector);
        reg.commitBatch(p, "u", 0);
    }

    function test_CommitBatch_RefusesWrongVersionOrLength() public {
        bytes memory p = Commitments.next(reg, _root(1));
        bytes memory v3 = bytes.concat(p);
        v3[0] = 0x01;
        vm.startPrank(sequencer);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.commitBatch(v3, "u", 0);
        bytes memory big = bytes.concat(p);
        big[3] = 0x01;
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.commitBatch(big, "u", 0);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.commitBatch(bytes.concat(p, hex"00"), "u", 0);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.commitBatch(new bytes(163), "u", 0);
        vm.stopPrank();
    }

    function test_CommitBatch_PinnedPreimages() public {
        bytes memory p1 =
            hex"040000000102030405060708090a0b0c0100000000000000030000002f8ecb6127ef8fe9c17a8c42ce058670cdf06d3fcbd178353197ff9e37a8b94900000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000d0b6b951d313294318002dfa2c33f529a0d58113d36dc35e0a83bb1e0f8638ec00b9556900000000";
        bytes memory p2 =
            hex"040000000d0e0f101112131415161718020000000000000001000000e031ac76151d51670c0eaa9ec8d3209b71f9611e86f487ce0d81ff548ea770800e07e678864b727a473182558fc2084dd8b5ffd34d0dcf7e4d5dbe37ebae8330d0b6b951d313294318002dfa2c33f529a0d58113d36dc35e0a83bb1e0f8638eca7bc10190b9ab97f8c503398e5cd38c4870a5ba0e222951a0c7a107cd34a0c2b3cb9556900000000";
        bytes32 r1 = 0xd0b6b951d313294318002dfa2c33f529a0d58113d36dc35e0a83bb1e0f8638ec;
        bytes32 r2 = 0xa7bc10190b9ab97f8c503398e5cd38c4870a5ba0e222951a0c7a107cd34a0c2b;
        bytes32 h1 = 0x0e07e678864b727a473182558fc2084dd8b5ffd34d0dcf7e4d5dbe37ebae8330;
        bytes32 h2 = 0x62be46b86831cff01d5bcfe2b13cf858db1eb3d531faa137a24cbb38b3b4ab53;
        bytes32 digest = 0xf0ad72e23c5ec410b060185eda8936da1c5d379739286f23fe3c6c363b578c7e;

        vm.startPrank(sequencer);
        reg.commitBatch(p1, "u", FEE);
        reg.commitBatch(p2, "u", FEE);
        vm.stopPrank();
        assertEq(reg.batchHashByNumber(1), h1);
        assertEq(reg.batchHashByNumber(2), h2);
        assertEq(_info(h1).integrityRoot, r1);
        assertEq(_info(h2).integrityRoot, r2);
        assertEq(_info(h2).prevBatchHash, h1);
        assertEq(reg.lastIntegrityRoot(), r2);

        reg.finalizeCheckpoint("p", abi.encode(bytes32(0), bytes32(0), h2, digest, domain), "u");
        assertTrue(reg.isBatchFinalized(h2));
    }

    function test_Resolve_ProofFromAnotherPrevRootIsFraud() public {
        _commit(address(reg), 2);
        _challenge(hashes[2]);
        bytes memory p = Commitments.preimage(2, hashes[1], _root(1), _root(2));
        bytes memory pv = abi.encode(hashes[1], Commitments.commitment(p), keccak256("other"), _root(2), domain);
        reg.resolveChallenge(hashes[2], "p", pv);
        assertTrue(_info(hashes[2]).isRejected);
        assertEq(reg.pendingWithdrawals(challenger), BOND);
    }

    function test_CommitWithProof_AfterRejectedBatchNeverFinalizes() public {
        _commit(address(reg), 2);
        skip(WINDOW);
        reg.finalizeBatch(hashes[1]);
        rewind(10);
        _challenge(hashes[2]);
        reg.resolveChallenge(hashes[2], "p", _fraudPv(2));
        vm.prank(owner);
        reg.unpause();

        bytes memory p = Commitments.next(reg, _root(3));
        bytes memory pv = Commitments.publicValues(reg, p);
        vm.prank(sequencer);
        reg.commitBatchWithProof(p, "p", pv, "u", 0);
        bytes32 h3 = Commitments.batchHash(p);
        assertFalse(reg.isBatchFinalized(h3));

        skip(WINDOW);
        vm.expectRevert(BatchRegistry.ChainBroken.selector);
        reg.finalizeBatch(h3);
    }

    function test_Resolve_SelfChallengeDoesNotSkipWindow() public {
        _commit(address(reg), 1);
        vm.deal(sequencer, BOND);
        vm.prank(sequencer);
        reg.challengeBatch{value: BOND}(hashes[1]);
        reg.resolveChallenge(hashes[1], "p", _batchPv(1));

        assertFalse(reg.isBatchFinalized(hashes[1]));
        vm.expectRevert(BatchRegistry.ChallengePeriodActive.selector);
        reg.finalizeBatch(hashes[1]);
        skip(WINDOW);
        reg.finalizeBatch(hashes[1]);
        assertTrue(reg.isBatchFinalized(hashes[1]));
    }

    function test_Resolve_RevertsWhilePaused() public {
        _commit(address(reg), 1);
        _challenge(hashes[1]);
        vm.prank(owner);
        reg.pause();
        bytes memory pv = _batchPv(1);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        reg.resolveChallenge(hashes[1], "p", pv);
        assertTrue(_info(hashes[1]).isChallenged);
    }

    function test_Resolve_WorksBeforePredecessorFinal() public {
        _commit(address(reg), 2);
        _challenge(hashes[2]);
        reg.resolveChallenge(hashes[2], "p", _batchPv(2));
        assertFalse(_info(hashes[2]).isChallenged);
        assertEq(reg.pendingWithdrawals(sequencer), BOND);

        skip(WINDOW);
        reg.finalizeBatch(hashes[1]);
        reg.finalizeBatch(hashes[2]);
        assertEq(reg.highestFinalizedBatchNumber(), 2);
    }

    function test_FraudBatchNeverFinalizes() public {
        _commit(address(reg), 3);
        skip(WINDOW);
        reg.finalizeBatch(hashes[1]);
        rewind(10);
        _challenge(hashes[2]);
        skip(100);
        vm.expectEmit(true, true, false, false, address(reg));
        emit BatchRejected(2, hashes[2]);
        reg.resolveChallenge(hashes[2], "p", _fraudPv(2));
        assertTrue(reg.paused());
        vm.prank(owner);
        reg.unpause();
        skip(WINDOW);

        vm.expectRevert(BatchRegistry.BatchIsRejected.selector);
        reg.finalizeBatch(hashes[2]);
        vm.expectRevert(BatchRegistry.ChainBroken.selector);
        reg.finalizeBatch(hashes[3]);
        {
            bytes memory pv = _pv(0, 3);
            vm.expectRevert(BatchRegistry.BatchIsRejected.selector);
            reg.finalizeCheckpoint("p", pv, "u");
        }
        vm.deal(challenger, BOND);
        vm.prank(challenger);
        vm.expectRevert(BatchRegistry.BatchIsRejected.selector);
        reg.challengeBatch{value: BOND}(hashes[2]);
        assertEq(reg.highestFinalizedBatchNumber(), 1);
    }

    function test_FraudBatchNeverFinalizesWithoutHalt() public {
        vm.prank(owner);
        reg.setHaltOnFraud(false);
        _commit(address(reg), 1);
        _challenge(hashes[1]);
        skip(WINDOW);
        reg.resolveChallenge(hashes[1], "p", _fraudPv(1));
        assertFalse(reg.paused());
        vm.expectRevert(BatchRegistry.BatchIsRejected.selector);
        reg.finalizeBatch(hashes[1]);
    }

    function test_ExpireChallenge_RejectsPaysChallengerAndPauses() public {
        _commit(address(reg), 3);
        _challenge(hashes[1]);
        uint256 deadline = block.timestamp + reg.MIN_CHALLENGE_RESOLUTION_WINDOW();
        assertEq(_info(hashes[1]).challengeDeadline, deadline);

        vm.warp(deadline - 1);
        vm.expectRevert(BatchRegistry.ChallengeNotExpired.selector);
        reg.expireChallenge(hashes[1]);

        vm.warp(deadline);
        vm.expectEmit(true, true, false, true, address(reg));
        emit ChallengeExpired(1, challenger, BOND);
        vm.expectEmit(true, true, false, false, address(reg));
        emit BatchRejected(1, hashes[1]);
        vm.prank(makeAddr("anyone"));
        reg.expireChallenge(hashes[1]);

        BatchRegistry.BatchInfo memory b = _info(hashes[1]);
        assertTrue(b.isRejected);
        assertFalse(b.isChallenged);
        assertEq(b.challengeBondAmount, 0);
        assertEq(reg.totalActiveBonds(), 0);
        assertEq(reg.pendingWithdrawals(challenger), BOND);
        assertTrue(reg.paused());

        vm.startPrank(owner);
        reg.setBatchState(hashes[3], _root(3), 1);
        reg.unpause();
        vm.stopPrank();
        skip(WINDOW);
        vm.expectRevert(BatchRegistry.BatchIsRejected.selector);
        reg.finalizeBatch(hashes[1]);
        vm.expectRevert(BatchRegistry.ChainBroken.selector);
        reg.finalizeBatch(hashes[2]);

        vm.prank(challenger);
        reg.claimWithdrawal();
        assertEq(challenger.balance, BOND);
    }

    function test_ExpireChallenge_Guards() public {
        _commit(address(reg), 1);
        vm.expectRevert(BatchRegistry.BatchNotChallenged.selector);
        reg.expireChallenge(hashes[1]);

        _challenge(hashes[1]);
        skip(reg.MIN_CHALLENGE_RESOLUTION_WINDOW());
        vm.prank(owner);
        reg.pause();
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        reg.expireChallenge(hashes[1]);
        vm.prank(owner);
        reg.unpause();

        reg.resolveChallenge(hashes[1], "p", _batchPv(1));
        vm.expectRevert(BatchRegistry.BatchNotChallenged.selector);
        reg.expireChallenge(hashes[1]);
    }

    function test_SetChallengeResolutionWindow() public {
        uint256 floor = reg.MIN_CHALLENGE_RESOLUTION_WINDOW();
        vm.prank(owner);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.setChallengeResolutionWindow(floor - 1);
        vm.prank(challenger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, challenger));
        reg.setChallengeResolutionWindow(floor);

        vm.prank(owner);
        reg.setChallengeResolutionWindow(3 days);
        assertEq(reg.challengeResolutionWindow(), 3 days);
        _commit(address(reg), 1);
        _challenge(hashes[1]);
        assertEq(_info(hashes[1]).challengeDeadline, block.timestamp + 3 days);
    }

    function test_Recovery_OwnerRewindsPastRejectedBatch() public {
        _commit(address(reg), 3);
        skip(WINDOW);
        reg.finalizeBatch(hashes[1]);
        rewind(10);
        _challenge(hashes[2]);
        reg.resolveChallenge(hashes[2], "p", _fraudPv(2));

        vm.startPrank(owner);
        reg.setBatchState(hashes[1], _root(1), reg.batchCount());
        reg.unpause();
        vm.stopPrank();

        bytes memory again = Commitments.preimage(2, hashes[1], _root(1), _root(2));
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.BatchExists.selector);
        reg.commitBatch(again, "u", 0);

        bytes memory fork = Commitments.next(reg, keccak256("fork"));
        vm.prank(sequencer);
        reg.commitBatch(fork, "u", 0);
        bytes32 h = Commitments.batchHash(fork);
        assertEq(_info(h).batchNumber, 4);
        skip(WINDOW);
        reg.finalizeBatch(h);
        assertTrue(reg.isBatchFinalized(h));
        vm.expectRevert(BatchRegistry.BatchIsRejected.selector);
        reg.finalizeBatch(hashes[2]);
    }

    function test_Commit_RefusesExistingBatchHash() public {
        _commit(address(reg), 1);
        reg.finalizeCheckpoint("p", _pv(0, 1), "u");
        _commit(address(reg), 1);
        _challenge(hashes[2]);

        vm.startPrank(owner);
        reg.setSequencer(owner);
        reg.pause();
        reg.setBatchState(bytes32(0), bytes32(0), 0);
        reg.unpause();
        bytes memory p1 = Commitments.preimage(1, bytes32(0), bytes32(0), _root(1));
        vm.expectRevert(BatchRegistry.BatchExists.selector);
        reg.commitBatch(p1, "u", 0);
        reg.pause();
        reg.setBatchState(hashes[1], _root(1), 1);
        reg.unpause();
        bytes memory p2 = Commitments.preimage(2, hashes[1], _root(1), _root(2));
        vm.expectRevert(BatchRegistry.BatchExists.selector);
        reg.commitBatch(p2, "u", 0);
        vm.stopPrank();

        assertTrue(reg.isBatchFinalized(hashes[1]));
        assertEq(_info(hashes[1]).integrityRoot, _root(1));
        assertTrue(_info(hashes[2]).isChallenged);
        assertEq(_info(hashes[2]).challengeBondAmount, BOND);
    }

    function test_WindowChangeIsNotRetroactive() public {
        _commit(address(reg), 2);
        vm.prank(owner);
        reg.setChallengeConfig(1, BOND);
        assertEq(_info(hashes[1]).window, WINDOW);
        skip(1);
        vm.expectRevert(BatchRegistry.ChallengePeriodActive.selector);
        reg.finalizeBatch(hashes[1]);
        _challenge(hashes[2]);

        _commit(address(reg), 1);
        assertEq(_info(hashes[3]).window, 1);
        skip(WINDOW);
        reg.finalizeBatch(hashes[1]);
        assertEq(reg.highestFinalizedBatchNumber(), 1);
    }

    function test_Expire_PausedTimeDoesNotCostTheSequencerItsAnswer() public {
        _commit(address(reg), 2);
        _challenge(hashes[1]);
        _challenge(hashes[2]);
        vm.prank(owner);
        reg.pause();
        skip(3 days);
        vm.prank(owner);
        reg.unpause();
        uint256 unpausedAt = block.timestamp;
        uint256 floor = reg.MIN_CHALLENGE_RESOLUTION_WINDOW();

        vm.expectRevert(BatchRegistry.ChallengeNotExpired.selector);
        reg.expireChallenge(hashes[1]);
        vm.warp(unpausedAt + floor - 1);
        vm.expectRevert(BatchRegistry.ChallengeNotExpired.selector);
        reg.expireChallenge(hashes[2]);
        reg.resolveChallenge(hashes[1], "p", _batchPv(1));
        assertFalse(_info(hashes[1]).isRejected);
        assertEq(reg.pendingWithdrawals(sequencer), BOND);

        vm.warp(unpausedAt + floor);
        reg.expireChallenge(hashes[2]);
        assertTrue(_info(hashes[2]).isRejected);
    }

    function test_Window_PausedTimeDoesNotCostChallengersTheirWindow() public {
        _commit(address(reg), 3);
        vm.prank(owner);
        reg.pause();
        skip(2 days);
        vm.prank(owner);
        reg.unpause();
        uint256 unpausedAt = block.timestamp;

        vm.expectRevert(BatchRegistry.ChallengePeriodActive.selector);
        reg.finalizeBatch(hashes[1]);
        vm.warp(unpausedAt + WINDOW - 1);
        vm.expectRevert(BatchRegistry.ChallengePeriodActive.selector);
        reg.finalizeBatch(hashes[1]);
        _challenge(hashes[2]);

        vm.warp(unpausedAt + WINDOW);
        vm.deal(challenger, BOND);
        vm.prank(challenger);
        vm.expectRevert(BatchRegistry.ChallengePeriodActive.selector);
        reg.challengeBatch{value: BOND}(hashes[3]);
        reg.finalizeBatch(hashes[1]);
        assertTrue(reg.isBatchFinalized(hashes[1]));
    }

    event GenesisRootSet(bytes32 root);

    bytes32 internal constant G = keccak256("genesis root");

    function _upgraded() internal returns (BatchRegistry r) {
        hashes = [bytes32(0)];
        BatchRegistryV1 v1 = _v1Proxy();
        _upgrade(v1, _pending(3, 4));
        r = BatchRegistry(payable(address(v1)));
    }

    function _commitGenesis(BatchRegistry r) internal returns (bytes32 h) {
        bytes memory p = Commitments.preimage(5, hashes[4], G, G);
        vm.prank(sequencer);
        r.commitBatch(p, "uri", FEE);
        h = Commitments.batchHash(p);
        hashes.push(h);
    }

    function test_GenesisRoot_FirstCommitAfterUpgradeStartsFromIt() public {
        BatchRegistry r = _upgraded();
        bytes memory fromV3 = Commitments.preimage(5, hashes[4], _root(4), G);
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.GenesisRootNotSet.selector);
        r.commitBatch(fromV3, "uri", FEE);

        vm.prank(challenger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, challenger));
        r.setGenesisRoot(G);
        vm.startPrank(owner);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        r.setGenesisRoot(bytes32(0));
        vm.expectEmit(false, false, false, true, address(r));
        emit GenesisRootSet(G);
        r.setGenesisRoot(G);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        r.setGenesisRoot(keccak256("another"));
        vm.stopPrank();
        assertEq(r.genesisRoot(), G);

        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.ChainBroken.selector);
        r.commitBatch(fromV3, "uri", FEE);
        _commitGenesis(r);
        assertEq(r.lastIntegrityRoot(), G);
        _commit(address(r), 1);
        assertEq(r.batchCount(), 6);
    }

    function test_GenesisRoot_OnlyWhileTheTipIsLegacy() public {
        vm.startPrank(owner);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.setGenesisRoot(G);
        vm.stopPrank();
        _commit(address(reg), 1);
        vm.prank(owner);
        vm.expectRevert(BatchRegistry.InvalidInput.selector);
        reg.setGenesisRoot(G);
    }

    function test_GenesisRoot_ResolveComparesIt() public {
        BatchRegistry r = _upgraded();
        vm.prank(owner);
        r.setGenesisRoot(G);
        bytes32 n = _commitGenesis(r);
        bytes memory p = Commitments.preimage(5, hashes[4], G, G);

        vm.deal(challenger, BOND);
        vm.prank(challenger);
        r.challengeBatch{value: BOND}(n);
        r.resolveChallenge(n, "p", abi.encode(hashes[4], Commitments.commitment(p), G, G, domain));
        assertFalse(r.getBatchInfo(n).isRejected);
        assertEq(r.pendingWithdrawals(sequencer), BOND);

        BatchRegistry r2 = _upgraded();
        vm.prank(owner);
        r2.setGenesisRoot(G);
        n = _commitGenesis(r2);
        vm.deal(challenger, BOND);
        vm.prank(challenger);
        r2.challengeBatch{value: BOND}(n);
        r2.resolveChallenge(n, "p", abi.encode(hashes[4], Commitments.commitment(p), _root(4), G, domain));
        assertTrue(r2.getBatchInfo(n).isRejected);
        assertEq(r2.pendingWithdrawals(challenger), BOND);
    }

    function test_Challenge_ResolvedCorrectBatchCannotBeChallengedAgain() public {
        _commit(address(reg), 1);
        _challenge(hashes[1]);
        reg.resolveChallenge(hashes[1], "p", _batchPv(1));

        vm.deal(challenger, BOND);
        vm.prank(challenger);
        vm.expectRevert(BatchRegistry.AlreadyChallenged.selector);
        reg.challengeBatch{value: BOND}(hashes[1]);
        skip(WINDOW);
        reg.finalizeBatch(hashes[1]);
        assertTrue(reg.isBatchFinalized(hashes[1]));
    }

    function _registry() internal returns (BatchRegistry r) {
        r = BatchRegistry(payable(address(new ERC1967Proxy(address(new BatchRegistry()), _initData()))));
        vm.prank(owner);
        r.reinitializeCheckpoints(new bytes32[](0), MIN_BOND, MAX_BATCHES);
    }

    function _eip712(address registry) internal pure returns (bytes32) {
        return keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("DUAL Network"),
                keccak256("1"),
                uint256(6300),
                registry
            )
        );
    }

    function test_DomainSeparator_MatchesOffChainEip712() public view {
        assertEq(address(reg), 0x5991A2dF15A8F6A256D3Ec51E99254Cd3fb576A9);
        assertEq(reg.domainSeparator(), 0x21bd20253e97937df2006de714dd8203c3652dff53930cd2cfc95550052f497b);
        assertEq(reg.domainSeparator(), _eip712(address(reg)));
        assertEq(reg.DOMAIN_CHAIN_ID(), 6300);
    }

    function test_DomainSeparator_OtherProxyIsAnotherDomain() public {
        BatchRegistry other = _registry();
        assertEq(other.domainSeparator(), _eip712(address(other)));
        assertTrue(other.domainSeparator() != reg.domainSeparator());
    }

    function test_ProofOfAnotherRegistryIsRefused() public {
        bytes32 foreign = _registry().domainSeparator();

        bytes memory p = Commitments.next(reg, _root(1));
        bytes memory pv = abi.encode(bytes32(0), Commitments.commitment(p), bytes32(0), _root(1), foreign);
        vm.prank(sequencer);
        vm.expectRevert(BatchRegistry.InvalidProof.selector);
        reg.commitBatchWithProof(p, "p", pv, "u", 0);

        _commit(address(reg), 1);
        _challenge(hashes[1]);
        vm.expectRevert(BatchRegistry.InvalidProof.selector);
        reg.resolveChallenge(hashes[1], "p", pv);
        assertTrue(_info(hashes[1]).isChallenged);
        assertFalse(_info(hashes[1]).isRejected);

        _commit(address(reg), 1);
        pv = abi.encode(bytes32(0), bytes32(0), hashes[2], _digest(0, 2), foreign);
        vm.expectRevert(BatchRegistry.InvalidProof.selector);
        reg.finalizeCheckpoint("p", pv, "u");
        reg.finalizeCheckpoint("p", _pv(0, 2), "u");
        assertTrue(reg.isBatchFinalized(hashes[2]));
    }

    function test_Upgrade_LegacyBatchesStillFinalize() public {
        hashes = [bytes32(0)];
        BatchRegistryV1 v1 = _v1Proxy();
        _upgrade(v1, _pending(3, 4));
        BatchRegistry r = BatchRegistry(payable(address(v1)));

        bytes32 c3 = keccak256(abi.encode("c", uint256(3)));
        r.resolveChallenge(hashes[3], "p", abi.encode(hashes[2], c3, _root(2), _root(3), domain));
        assertEq(r.pendingWithdrawals(sequencer), BOND);

        skip(WINDOW);
        r.finalizeBatch(hashes[3]);
        r.finalizeBatch(hashes[4]);
        assertEq(r.highestFinalizedBatchNumber(), 4);

        vm.prank(owner);
        r.setGenesisRoot(_root(4));
        _commit(address(r), 1);
        assertEq(r.getBatchInfo(hashes[5]).prevBatchHash, hashes[4]);
        skip(WINDOW);
        r.finalizeBatch(hashes[5]);
        assertEq(r.highestFinalizedBatchNumber(), 5);
    }

    function test_Upgrade_LegacyChallengeExpires() public {
        hashes = [bytes32(0)];
        BatchRegistryV1 v1 = _v1Proxy();
        uint256 t3 = v1.getBatchInfo(hashes[3]).timestamp;
        _upgrade(v1, _pending(3, 4));
        BatchRegistry r = BatchRegistry(payable(address(v1)));

        uint256 deadline = t3 + WINDOW + r.MIN_CHALLENGE_RESOLUTION_WINDOW();
        vm.warp(deadline - 1);
        vm.expectRevert(BatchRegistry.ChallengeNotExpired.selector);
        r.expireChallenge(hashes[3]);
        vm.warp(deadline);
        r.expireChallenge(hashes[3]);
        assertTrue(r.getBatchInfo(hashes[3]).isRejected);
        assertEq(r.pendingWithdrawals(challenger), BOND);
    }
}
