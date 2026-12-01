// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {BatchRegistry} from "../src/BatchRegistry.sol";

contract TransferBatchRegistryToTimelock is Script {
    uint256 public constant DEFAULT_DELAY = 48 hours;

    function run() external returns (TimelockController) {
        return transfer(
            BatchRegistry(payable(vm.envAddress("BATCH_REGISTRY_PROXY_ADDRESS"))),
            vm.envAddress("SAFE_ADDRESS"),
            vm.envOr("TIMELOCK_DELAY", DEFAULT_DELAY),
            vm.envOr("DEPLOYER_ADDRESS", msg.sender)
        );
    }

    function transfer(BatchRegistry registry, address safe, uint256 delay, address deployer)
        public
        returns (TimelockController timelock)
    {
        require(safe.code.length > 0, "TransferBatchRegistryToTimelock: SAFE_ADDRESS has no code");
        require(registry.owner() == deployer, "TransferBatchRegistryToTimelock: deployer is not the owner");

        address[] memory safeOnly = new address[](1);
        safeOnly[0] = safe;

        vm.startBroadcast(deployer);
        timelock = new TimelockController(delay, safeOnly, safeOnly, address(0));
        registry.transferOwnership(address(timelock));
        vm.stopBroadcast();

        console2.log("=== BatchRegistry owner to timelock ===");
        console2.log("Registry                    :", address(registry));
        console2.log("TimelockController          :", address(timelock));
        console2.log("Delay (s)                   :", delay);
        console2.log("Safe (proposer, executor)   :", safe);
        console2.log("Pending owner               :", registry.pendingOwner());
        console2.log("The Safe schedules and, after the delay, executes on the timelock:");
        console2.log("  target :", address(registry));
        console2.log("  value  : 0");
        console2.log("  data   :");
        console2.logBytes(abi.encodeCall(registry.acceptOwnership, ()));
    }
}
