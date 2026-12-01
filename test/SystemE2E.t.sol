// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Vault} from "../src/Vault.sol";
import {FeeDispatcher} from "../src/FeeDispatcher.sol";
import {BatchRegistry} from "../src/BatchRegistry.sol";
import {Ledger} from "../src/Ledger.sol";
import {Staking} from "../src/StakingFinal.sol";
import {BridgedNFTs} from "../src/BridgedNFTs.sol";
import {ILedger} from "../src/interfaces/ILedger.sol";
import {ISP1Verifier} from "@sp1-contracts/ISP1Verifier.sol";
import {Commitments} from "./helpers/Commitments.sol";

contract E2EVerifier is ISP1Verifier {
    function verifyProof(bytes32, bytes calldata, bytes calldata) external pure override {}
}

contract Treasury {
    receive() external payable {}
}

contract SystemE2ETest is Test {
    Vault internal vault;
    FeeDispatcher internal dispatcher;
    BatchRegistry internal registry;
    Ledger internal ledger;
    Staking internal staking;
    BridgedNFTs internal nft;
    Treasury internal fdTreasury;
    Treasury internal ledgerTreasury;

    address internal owner = makeAddr("owner");
    address internal sequencer = makeAddr("sequencer");
    address internal partner = makeAddr("partner");
    address internal staker = makeAddr("staker");
    address internal staker2 = makeAddr("staker2");
    address internal nftUser = makeAddr("nftUser");

    uint256 internal constant REWARDS_DURATION = 7 days;
    uint256 internal constant CHALLENGE_WINDOW = 1 hours;
    uint256 internal constant CHALLENGE_BOND = 100_000 ether;

    uint256 internal injected;

    function setUp() public {
        vm.warp(1_000_000);
        fdTreasury = new Treasury();
        ledgerTreasury = new Treasury();

        vault = Vault(payable(_proxy(address(new Vault()), abi.encodeCall(Vault.initialize, (owner)))));

        dispatcher = FeeDispatcher(
            payable(_proxy(
                    address(new FeeDispatcher()),
                    abi.encodeCall(
                        FeeDispatcher.initialize, (owner, address(vault), makeAddr("phBatch"), makeAddr("phLedger"))
                    )
                ))
        );

        staking = Staking(
            payable(_proxy(
                    address(new Staking()),
                    abi.encodeCall(Staking.initialize, (owner, address(dispatcher), REWARDS_DURATION))
                ))
        );

        registry = BatchRegistry(
            payable(_proxy(
                    address(new BatchRegistry()),
                    abi.encodeCall(
                        BatchRegistry.initialize,
                        (
                            owner,
                            sequencer,
                            address(new E2EVerifier()),
                            keccak256("f"),
                            keccak256("c"),
                            CHALLENGE_WINDOW,
                            CHALLENGE_BOND
                        )
                    )
                ))
        );

        ledger = Ledger(
            payable(_proxy(
                    address(new Ledger()),
                    abi.encodeCall(Ledger.initialize, (owner, address(dispatcher), sequencer, address(ledgerTreasury)))
                ))
        );

        nft = BridgedNFTs(
            _proxy(
                address(new BridgedNFTs()),
                abi.encodeCall(BridgedNFTs.initialize, ("Dual Network NFT", "DNFT", sequencer, owner, "ipfs://"))
            )
        );

        vm.startPrank(owner);
        vault.setFeeDispatcher(address(dispatcher));
        dispatcher.setBatchRegistry(address(registry));
        dispatcher.setLedger(address(ledger));
        dispatcher.addRecipient(payable(address(staking)), 5000);
        dispatcher.addRecipient(payable(address(fdTreasury)), 3000);
        registry.setFeeDispatcher(address(dispatcher));
        registry.reinitializeCheckpoints(new bytes32[](0), 1 ether, 500);
        vm.stopPrank();
    }

    function _proxy(address impl, bytes memory data) internal returns (address) {
        return address(new ERC1967Proxy(impl, data));
    }

    function _stake(address who, uint256 amount) internal {
        vm.deal(who, amount);
        injected += amount;
        vm.prank(who);
        staking.stake{value: amount}();
    }

    function _vaultDeposit(uint256 amount) internal {
        vm.deal(partner, amount);
        injected += amount;
        vm.prank(partner);
        vault.depositDual{value: amount}(keccak256("org"));
    }

    function _commitBatchWithFee(bytes32 root, uint256 fee) internal returns (bytes32) {
        bytes memory p = Commitments.next(registry, root);
        bytes memory pv = Commitments.publicValues(registry, p);
        vm.prank(sequencer);
        registry.commitBatchWithProof(p, "proof", pv, "uri", fee);
        return Commitments.batchHash(p);
    }

    function _commitOptimistic(uint256 k, uint256 fee) internal returns (bytes32 prev) {
        for (uint256 i = 1; i <= k; i++) {
            bytes memory p = Commitments.next(registry, keccak256(abi.encode("root", i)));
            vm.prank(sequencer);
            registry.commitBatch(p, "uri", fee);
            prev = Commitments.batchHash(p);
        }
    }

    function _checkpointGas(uint256 k) internal returns (uint256) {
        _stake(staker, 10 ether);
        _vaultDeposit(k * 1 ether);
        bytes32 end = _commitOptimistic(k, 1 ether);
        bytes memory roots;
        for (uint256 i = 1; i <= k; i++) {
            roots = bytes.concat(roots, keccak256(abi.encode("root", i)));
        }
        bytes memory pv = abi.encode(bytes32(0), bytes32(0), end, sha256(roots), registry.domainSeparator());
        registry.finalizeCheckpoint(new bytes(260), pv, "ipfs://checkpoint");
        uint256 gasUsed = vm.lastCallGas().gasTotalUsed;
        assertEq(registry.highestFinalizedBatchNumber(), k);
        assertEq(address(vault).balance, 0);
        _assertConserved();
        return gasUsed;
    }

    function _systemNative() internal view returns (uint256) {
        return address(vault).balance + address(dispatcher).balance + address(registry).balance
            + address(ledger).balance + address(staking).balance + address(fdTreasury).balance
            + address(ledgerTreasury).balance + staker.balance + staker2.balance;
    }

    function _assertConserved() internal view {
        assertEq(_systemNative(), injected, "system native not conserved");
    }

    function test_E2E_BatchFeePathToStakerClaim() public {
        _stake(staker, 10 ether);
        _vaultDeposit(100 ether);

        _commitBatchWithFee(keccak256("b1"), 10 ether);

        assertEq(address(fdTreasury).balance, 3 ether);
        assertEq(address(dispatcher).balance, 2 ether);
        assertEq(address(vault).balance, 90 ether);
        assertGt(staking.rewardRate(), 0);

        skip(REWARDS_DURATION + 1);
        uint256 preview = staking.previewRewards(staker);
        assertApproxEqAbs(preview, 5 ether, 1e7);

        vm.prank(staker);
        uint256 claimed = staking.claimRewards();
        assertApproxEqAbs(claimed, 5 ether, 1e7);
        assertEq(staker.balance, claimed);

        _assertConserved();
    }

    function test_E2E_CheckpointFinalizesRangeAndDispatchesFees() public {
        _checkpointGas(3);
        assertEq(address(fdTreasury).balance, 0.9 ether);
        assertEq(address(dispatcher).balance, 0.6 ether);
        assertEq(address(staking).balance, 10 ether + 1.5 ether);
    }

    function test_Gas_FinalizeCheckpoint_1() public {
        emit log_named_uint("finalizeCheckpoint gas, 1 batch", _checkpointGas(1));
    }

    function test_Gas_FinalizeCheckpoint_10() public {
        emit log_named_uint("finalizeCheckpoint gas, 10 batches", _checkpointGas(10));
    }

    function test_Gas_FinalizeCheckpoint_100() public {
        emit log_named_uint("finalizeCheckpoint gas, 100 batches", _checkpointGas(100));
    }

    function test_E2E_LedgerFeePathToStakerClaim() public {
        _stake(staker, 10 ether);

        vm.deal(owner, 20 ether);
        injected += 20 ether;
        vm.prank(owner);
        ledger.deposit{value: 20 ether}();

        vm.prank(sequencer);
        ledger.processSingleFee(
            ILedger.SingleFeeParams({refId: keccak256("ref1"), tokenId: 1, fee: 8 ether, timestamp: block.timestamp})
        );

        assertEq(address(ledgerTreasury).balance, 4 ether);
        assertEq(address(fdTreasury).balance, 1.2 ether);
        assertEq(address(dispatcher).balance, 0.8 ether);
        assertGt(staking.rewardRate(), 0);

        skip(REWARDS_DURATION + 1);
        vm.prank(staker);
        uint256 claimed = staking.claimRewards();
        assertApproxEqAbs(claimed, 2 ether, 1e7);

        _assertConserved();
    }

    function test_E2E_MixedFlowsConserveSystemNative() public {
        _stake(staker, 6 ether);
        _stake(staker2, 4 ether);

        _vaultDeposit(50 ether);

        _commitBatchWithFee(keccak256("bb1"), 10 ether);

        vm.deal(owner, 10 ether);
        injected += 10 ether;
        vm.prank(owner);
        ledger.deposit{value: 10 ether}();
        vm.prank(sequencer);
        ledger.processSingleFee(
            ILedger.SingleFeeParams({refId: keccak256("r2"), tokenId: 9, fee: 4 ether, timestamp: block.timestamp})
        );

        vm.prank(sequencer);
        nft.sequencerMint(nftUser, 1);
        vm.prank(nftUser);
        nft.requestForceSovereignty(1);
        skip(nft.FORCE_EXIT_DELAY() + 1);
        vm.prank(nftUser);
        nft.executeForceSovereignty(1);
        assertTrue(nft.isUserSovereign(1));

        skip(REWARDS_DURATION + 1);
        vm.prank(staker);
        staking.exit();
        vm.prank(staker2);
        staking.exit();

        uint256 r1 = staker.balance - 6 ether;
        uint256 r2 = staker2.balance - 4 ether;
        assertApproxEqRel(r1 * 4, r2 * 6, 0.001e18);

        _assertConserved();
    }
}
