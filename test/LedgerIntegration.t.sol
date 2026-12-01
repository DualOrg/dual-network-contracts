// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Ledger} from "../src/Ledger.sol";
import {FeeDispatcher} from "../src/FeeDispatcher.sol";
import {Vault} from "../src/Vault.sol";
import {ILedger} from "../src/interfaces/ILedger.sol";

contract Sink {
    receive() external payable {}
}

contract RejectingRecipient {
    receive() external payable {
        revert("reject");
    }
}

contract ReentrantSender {
    Ledger public ledger;
    bool public attempted;
    bool public reentryBlocked;

    function setLedger(Ledger _l) external {
        ledger = _l;
    }

    function fire(bytes32 refId, uint256 fee) external {
        ledger.processSingleFee(
            ILedger.SingleFeeParams({refId: refId, tokenId: 1, fee: fee, timestamp: block.timestamp})
        );
    }

    receive() external payable {
        if (!attempted && address(ledger) != address(0)) {
            attempted = true;
            try ledger.processSingleFee(
                ILedger.SingleFeeParams({refId: keccak256("reenter"), tokenId: 2, fee: 1, timestamp: block.timestamp})
            ) {
                reentryBlocked = false;
            } catch {
                reentryBlocked = true;
            }
        }
    }
}

contract LedgerIntegrationTest is Test {
    Ledger internal ledger;
    FeeDispatcher internal dispatcher;
    Vault internal vault;

    address internal owner = makeAddr("owner");
    address internal admin = makeAddr("admin");
    address internal sender = makeAddr("sender");

    function setUp() public {
        vm.warp(1_000_000);

        Vault vimpl = new Vault();
        vault = Vault(payable(address(new ERC1967Proxy(address(vimpl), abi.encodeCall(Vault.initialize, (owner))))));

        FeeDispatcher fimpl = new FeeDispatcher();
        dispatcher = FeeDispatcher(
            payable(address(
                    new ERC1967Proxy(
                        address(fimpl),
                        abi.encodeCall(FeeDispatcher.initialize, (owner, address(vault), makeAddr("batch"), owner))
                    )
                ))
        );

        Sink treasury = new Sink();
        Ledger limpl = new Ledger();
        ledger = Ledger(
            payable(address(
                    new ERC1967Proxy(
                        address(limpl),
                        abi.encodeCall(Ledger.initialize, (admin, address(dispatcher), sender, address(treasury)))
                    )
                ))
        );

        vm.prank(owner);
        dispatcher.setLedger(address(ledger));
    }

    function _deposit(uint256 amount) internal {
        vm.deal(admin, amount);
        vm.prank(admin);
        ledger.deposit{value: amount}();
    }

    function _single(bytes32 refId, uint256 fee) internal view returns (ILedger.SingleFeeParams memory) {
        return ILedger.SingleFeeParams({refId: refId, tokenId: 1, fee: fee, timestamp: block.timestamp});
    }

    function test_Integration_LedgerFeeFlowsThroughDispatcher() public {
        Sink recipient = new Sink();
        vm.prank(owner);
        dispatcher.addRecipient(payable(address(recipient)), 10_000);

        _deposit(10 ether);

        address treasury = ledger.treasury();
        uint256 treasuryBefore = treasury.balance;

        vm.prank(sender);
        ledger.processSingleFee(_single(keccak256("r1"), 4 ether));

        assertEq(address(recipient).balance, 2 ether);
        assertEq(treasury.balance - treasuryBefore, 2 ether);
        assertEq(ledger.dispatchedFees(), 2 ether);
        assertEq(ledger.treasuryFees(), 2 ether);
        assertEq(address(ledger).balance, 6 ether);
    }

    function test_Integration_BadRecipientDoesNotBlockLedger() public {
        RejectingRecipient bad = new RejectingRecipient();
        vm.prank(owner);
        dispatcher.addRecipient(payable(address(bad)), 10_000);

        _deposit(10 ether);

        vm.prank(sender);
        ledger.processSingleFee(_single(keccak256("r2"), 4 ether));

        assertEq(ledger.dispatchedFees(), 2 ether);
        assertEq(ledger.treasuryFees(), 2 ether);
        assertEq(address(dispatcher).balance, 2 ether);
    }

    function test_Adversarial_ReentrantTreasuryIsBlocked() public {
        ReentrantSender attacker = new ReentrantSender();
        attacker.setLedger(ledger);

        vm.startPrank(admin);
        ledger.setTreasury(address(attacker));
        ledger.grantSenderRole(address(attacker));
        vm.stopPrank();

        _deposit(10 ether);

        attacker.fire(keccak256("r3"), 4 ether);

        assertTrue(attacker.attempted(), "reentry path not exercised");
        assertTrue(attacker.reentryBlocked(), "reentrancy was NOT blocked");
        assertEq(ledger.totalRecords(), 1);
        assertEq(ledger.totalFees(), 4 ether);
        assertEq(address(ledger).balance, 6 ether);
    }
}
