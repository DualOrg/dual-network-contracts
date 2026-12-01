// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {BatchRegistry} from "../src/BatchRegistry.sol";

contract UpgradeBatchRegistry is Script {
    function run() external {
        address deployer = vm.envOr("DEPLOYER_ADDRESS", msg.sender);
        address proxy = vm.envAddress("BATCH_REGISTRY_PROXY_ADDRESS");
        bytes32[] memory pending = vm.envOr("PENDING_BATCH_HASHES", ",", new bytes32[](0));
        uint256 minChallengeBond = vm.envUint("MIN_CHALLENGE_BOND");
        uint256 maxCheckpointBatches = vm.envUint("MAX_CHECKPOINT_BATCHES");

        BatchRegistry registry = BatchRegistry(payable(proxy));
        require(registry.owner() == deployer, "UpgradeBatchRegistry: deployer is not proxy owner");

        console2.log("=== BatchRegistry Upgrade (finalizing checkpoints) ===");
        console2.log("WARNING: run only after the V4 cutover setCheckpointState;");
        console2.log("         the start event is final and reinitializer(2) cannot run again.");
        console2.log("Proxy                       :", proxy);
        console2.log("Owner                       :", deployer);
        console2.log("batchCount                  :", registry.batchCount());
        console2.log("highestFinalizedBatchNumber :", registry.highestFinalizedBatchNumber());
        console2.log("lastCheckpointBatchNumber   :", registry.lastCheckpointBatchNumber());
        console2.log("lastCheckpointBatchHash     :");
        console2.logBytes32(registry.lastCheckpointBatchHash());
        console2.log("challengeBond               :", registry.challengeBond());
        console2.log("batch hashes to backfill    :", pending.length);
        console2.log("minChallengeBond            :", minChallengeBond);
        console2.log("maxCheckpointBatches        :", maxCheckpointBatches);

        bytes memory initData =
            abi.encodeCall(BatchRegistry.reinitializeCheckpoints, (pending, minChallengeBond, maxCheckpointBatches));

        vm.startBroadcast(deployer);
        BatchRegistry newImpl = new BatchRegistry();
        registry.upgradeToAndCall(address(newImpl), initData);
        vm.stopBroadcast();

        console2.log("New implementation          :", address(newImpl));
        console2.log("upgradeToAndCall data argument (reinitializeCheckpoints call):");
        console2.logBytes(initData);
        console2.log("=== Simulated upgrade complete ===");
    }
}
