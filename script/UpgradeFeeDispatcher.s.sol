// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {FeeDispatcher} from "../src/FeeDispatcher.sol";

contract UpgradeFeeDispatcher is Script {
    function run() external {
        address deployer = vm.envOr("DEPLOYER_ADDRESS", msg.sender);
        address proxy = vm.envAddress("FEE_DISPATCHER_PROXY_ADDRESS");

        console2.log("=== FeeDispatcher Upgrade ===");
        console2.log("Deployer      :", deployer);
        console2.log("Proxy         :", proxy);

        FeeDispatcher dispatcher = FeeDispatcher(payable(proxy));
        address currentOwner = dispatcher.owner();
        console2.log("Current owner from proxy:", currentOwner);
        require(currentOwner == deployer, "UpgradeFeeDispatcher: deployer is not proxy owner");

        console2.log("vault                 :", dispatcher.vault());
        console2.log("batchRegistry         :", dispatcher.batchRegistry());
        console2.log("ledger                :", dispatcher.ledger());
        console2.log("totalFeesDispatched   :", dispatcher.totalFeesDispatched());
        console2.log("totalFeesDistributed  :", dispatcher.totalFeesDistributed());
        console2.log("totalFeesRetained     :", dispatcher.totalFeesRetained());
        console2.log("recipientCount        :", dispatcher.getRecipientCount());
        console2.log("paused                :", dispatcher.paused());

        vm.startBroadcast(deployer);

        FeeDispatcher newImpl = new FeeDispatcher();
        console2.log("New implementation    :", address(newImpl));

        dispatcher.upgradeToAndCall(address(newImpl), "");

        vm.stopBroadcast();

        console2.log("=== Upgrade complete ===");
    }
}
