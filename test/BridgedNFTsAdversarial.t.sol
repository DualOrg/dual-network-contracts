// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {BridgedNFTs} from "../src/BridgedNFTs.sol";

contract BridgedNFTsAdversarialTest is Test {
    BridgedNFTs internal nft;
    address internal owner = makeAddr("owner");
    address internal sequencer = makeAddr("sequencer");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");

    uint256 internal constant TOKEN = 1;

    function setUp() public {
        vm.warp(1_000_000);
        BridgedNFTs impl = new BridgedNFTs();
        nft = BridgedNFTs(
            address(
                new ERC1967Proxy(
                    address(impl),
                    abi.encodeCall(BridgedNFTs.initialize, ("Dual Network NFT", "DNFT", sequencer, owner, "ipfs://"))
                )
            )
        );
        vm.prank(sequencer);
        nft.sequencerMint(alice, TOKEN);
    }

    function test_Adversarial_UserCannotTransferCustodialToken() public {
        vm.prank(alice);
        vm.expectRevert(BridgedNFTs.TransferRestricted.selector);
        nft.transferFrom(alice, bob, TOKEN);
    }

    function test_Adversarial_SequencerCannotMoveSovereignToken() public {
        vm.prank(sequencer);
        nft.sequencerReleaseSovereignty(TOKEN);

        vm.prank(sequencer);
        vm.expectRevert(BridgedNFTs.TransferRestricted.selector);
        nft.sequencerTransfer(alice, bob, TOKEN);

        vm.prank(sequencer);
        vm.expectRevert(BridgedNFTs.TransferRestricted.selector);
        nft.sequencerBurn(TOKEN);
    }

    function test_Adversarial_PendingRequestBlocksSequencerTransfer() public {
        vm.prank(alice);
        nft.requestForceSovereignty(TOKEN);

        vm.prank(sequencer);
        vm.expectRevert(BridgedNFTs.TransferRestricted.selector);
        nft.sequencerTransfer(alice, bob, TOKEN);
    }

    function test_ForceExit_LifecycleGrantsSelfCustody() public {
        vm.prank(alice);
        nft.requestForceSovereignty(TOKEN);

        vm.prank(alice);
        vm.expectRevert(BridgedNFTs.TooEarly.selector);
        nft.executeForceSovereignty(TOKEN);

        vm.warp(block.timestamp + nft.FORCE_EXIT_DELAY() + 1);

        vm.prank(alice);
        nft.executeForceSovereignty(TOKEN);
        assertTrue(nft.isUserSovereign(TOKEN));

        vm.prank(alice);
        nft.transferFrom(alice, bob, TOKEN);
        assertEq(nft.ownerOf(TOKEN), bob);
    }

    function test_ForceExit_WorksWhilePaused() public {
        vm.prank(alice);
        nft.requestForceSovereignty(TOKEN);
        vm.warp(block.timestamp + nft.FORCE_EXIT_DELAY() + 1);

        vm.prank(owner);
        nft.pause();

        vm.prank(alice);
        nft.executeForceSovereignty(TOKEN);
        assertTrue(nft.isUserSovereign(TOKEN));
    }

    function test_Adversarial_OnlyRequesterCanExecuteOrCancel() public {
        vm.prank(alice);
        nft.requestForceSovereignty(TOKEN);
        vm.warp(block.timestamp + nft.FORCE_EXIT_DELAY() + 1);

        vm.prank(bob);
        vm.expectRevert(BridgedNFTs.NotOwner.selector);
        nft.executeForceSovereignty(TOKEN);

        vm.prank(bob);
        vm.expectRevert(BridgedNFTs.NotOwner.selector);
        nft.cancelForceSovereignty(TOKEN);
    }

    function test_Adversarial_ReleaseClearsPendingRequest() public {
        vm.prank(alice);
        nft.requestForceSovereignty(TOKEN);
        assertGt(nft.forceSovereigntyRequestTime(TOKEN), 0);

        vm.prank(sequencer);
        nft.sequencerReleaseSovereignty(TOKEN);
        assertTrue(nft.isUserSovereign(TOKEN));
        assertEq(nft.forceSovereigntyRequestTime(TOKEN), 0);
        assertEq(nft.forceSovereigntyRequester(TOKEN), address(0));
    }

    function test_Release_RevertsOnMissingToken() public {
        vm.prank(sequencer);
        vm.expectRevert(BridgedNFTs.TokenNotFound.selector);
        nft.sequencerReleaseSovereignty(999);
    }

    function test_Renounce_RevertsForNonOwner() public {
        vm.prank(sequencer);
        nft.sequencerReleaseSovereignty(TOKEN);

        vm.prank(bob);
        vm.expectRevert(BridgedNFTs.NotOwner.selector);
        nft.userRenounceSovereignty(TOKEN);
    }

    function test_Renounce_ReturnsTokenToCustody() public {
        vm.prank(sequencer);
        nft.sequencerReleaseSovereignty(TOKEN);
        vm.prank(alice);
        nft.userRenounceSovereignty(TOKEN);
        assertFalse(nft.isUserSovereign(TOKEN));
    }

    function test_Views_TokenUriAndInterface() public {
        assertEq(nft.tokenURI(TOKEN), "ipfs://1");
        assertTrue(nft.supportsInterface(0x80ac58cd));
        assertTrue(nft.supportsInterface(0x780e9d63));
        uint256[] memory ids = new uint256[](1);
        ids[0] = TOKEN;
        bool[] memory res = nft.isUserSovereignBatch(ids);
        assertFalse(res[0]);
    }
}
