// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {Staking} from "../src/StakingFinal.sol";

interface IStakingV1Readout {
    function owner() external view returns (address);
    function feeDispatcher() external view returns (address);
    function rewardsDuration() external view returns (uint256);
    function pendingRewards() external view returns (uint256);
    function totalStaked() external view returns (uint256);
    function totalFeesDispatched() external view returns (uint256);
    function totalRewardsClaimed() external view returns (uint256);
    function totalSupply() external view returns (uint256);
}

contract UpgradeStaking is Script {
    function run() external {
        address deployer = vm.envOr("DEPLOYER_ADDRESS", msg.sender);
        address proxy = vm.envAddress("STAKING_PROXY_ADDRESS");

        IStakingV1Readout v1 = IStakingV1Readout(proxy);
        address currentOwner = v1.owner();

        console2.log("=== Staking Upgrade (v1 -> Staking) ===");
        console2.log("Deployer            :", deployer);
        console2.log("Proxy               :", proxy);
        console2.log("Current owner       :", currentOwner);
        require(currentOwner == deployer, "UpgradeStaking: deployer is not proxy owner");

        uint256 dispatched = v1.totalFeesDispatched();
        uint256 claimed = v1.totalRewardsClaimed();
        console2.log("feeDispatcher       :", v1.feeDispatcher());
        console2.log("rewardsDuration     :", v1.rewardsDuration());
        console2.log("pendingRewards      :", v1.pendingRewards());
        console2.log("totalStaked         :", v1.totalStaked());
        console2.log("totalSupply         :", v1.totalSupply());
        console2.log("totalFeesDispatched :", dispatched);
        console2.log("totalRewardsClaimed :", claimed);
        console2.log("=> committedRewards seed (dispatched - claimed):", dispatched - claimed);

        vm.startBroadcast(deployer);

        Staking newImpl = new Staking();
        console2.log("New implementation  :", address(newImpl));

        Staking(payable(proxy)).upgradeToAndCall(address(newImpl), abi.encodeCall(Staking.reinitializePermit, ()));

        vm.stopBroadcast();

        Staking s = Staking(payable(proxy));
        console2.log("--- post-upgrade ---");
        console2.log("committedRewards         :", s.committedRewards());
        console2.log("lifetimeRewardsReceived :", s.lifetimeRewardsReceived());
        console2.log("lifetimeRewardsClaimed   :", s.lifetimeRewardsClaimed());
        console2.log("pendingRewards           :", s.pendingRewards());
        console2.log("DOMAIN_SEPARATOR set     :", s.DOMAIN_SEPARATOR() != bytes32(0));
        require(s.committedRewards() == dispatched - claimed, "UpgradeStaking: committedRewards seed mismatch");
        require(s.DOMAIN_SEPARATOR() != bytes32(0), "UpgradeStaking: permit domain not initialised");

        console2.log("=== Upgrade complete ===");
    }
}
