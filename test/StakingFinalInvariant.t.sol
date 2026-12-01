// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {StakingV1} from "../src/legacy/StakingV1.sol";
import {Staking} from "../src/StakingFinal.sol";

contract StakingFinalHandler is Test {
    Staking public immutable staking;

    uint256 public constant ACTOR_COUNT = 4;
    address[] public actors;

    uint256 public ghost_principalIn;
    uint256 public ghost_principalOut;
    uint256 public ghost_rewardsIn;
    uint256 public ghost_rewardsOut;

    address internal currentActor;

    modifier useActor(uint256 seed) {
        currentActor = actors[bound(seed, 0, ACTOR_COUNT - 1)];
        vm.startPrank(currentActor);
        _;
        vm.stopPrank();
    }

    constructor(Staking _staking) {
        staking = _staking;
        for (uint256 i; i < ACTOR_COUNT; i++) {
            actors.push(makeAddr(string(abi.encodePacked("uactor", vm.toString(i)))));
        }
    }

    receive() external payable {}

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    function stake(uint256 actorSeed, uint256 amount) public useActor(actorSeed) {
        amount = bound(amount, 1, 100 ether);
        vm.deal(currentActor, currentActor.balance + amount);
        try staking.stake{value: amount}() {
            ghost_principalIn += amount;
        } catch {}
    }

    function unstake(uint256 actorSeed, uint256 amount) public useActor(actorSeed) {
        uint256 bal = staking.balanceOf(currentActor);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        try staking.unstake(amount) {
            ghost_principalOut += amount;
        } catch {}
    }

    function claim(uint256 actorSeed) public useActor(actorSeed) {
        try staking.claimRewards() returns (uint256 amount) {
            ghost_rewardsOut += amount;
        } catch {}
    }

    function exit(uint256 actorSeed) public useActor(actorSeed) {
        try staking.exit() returns (uint256 staked, uint256 rewards) {
            ghost_principalOut += staked;
            ghost_rewardsOut += rewards;
        } catch {}
    }

    function transfer(uint256 fromSeed, uint256 toSeed, uint256 amount) public useActor(fromSeed) {
        address to = actors[bound(toSeed, 0, ACTOR_COUNT - 1)];
        uint256 bal = staking.balanceOf(currentActor);
        if (bal == 0) return;
        amount = bound(amount, 1, bal);
        try staking.transfer(to, amount) {} catch {}
    }

    function delegateTo(uint256 fromSeed, uint256 toSeed) public useActor(fromSeed) {
        address to = actors[bound(toSeed, 0, ACTOR_COUNT - 1)];
        try staking.delegate(to) {} catch {}
    }

    function sendFees(uint256 amount) public {
        amount = bound(amount, 0, 100 ether);
        vm.deal(address(this), address(this).balance + amount);
        (bool ok,) = address(staking).call{value: amount}("");
        if (ok) ghost_rewardsIn += amount;
    }

    function sendTinyFees(uint256 amount) public {
        amount = bound(amount, 0, 5 * staking.rewardsDuration());
        vm.deal(address(this), address(this).balance + amount);
        (bool ok,) = address(staking).call{value: amount}("");
        if (ok) ghost_rewardsIn += amount;
    }

    function addBonus(uint256 amount) public {
        amount = bound(amount, 1, 50 ether);
        vm.deal(address(this), address(this).balance + amount);
        try staking.addBonus{value: amount}() {
            ghost_rewardsIn += amount;
        } catch {}
    }

    function pauseToggle() public {
        if (staking.paused()) {
            staking.unpause();
        } else {
            staking.pause();
        }
    }

    function setRewardsDuration(uint256 dur) public {
        dur = bound(dur, 1 hours, 30 days);
        try staking.setRewardsDuration(dur) {} catch {}
    }

    function warp(uint256 secs) public {
        secs = bound(secs, 1, 10 days);
        vm.warp(block.timestamp + secs);
    }
}

contract StakingFinalInvariantTest is Test {
    Staking internal staking;
    StakingFinalHandler internal handler;

    function setUp() public {
        vm.warp(1_000_000);

        StakingV1 v1Impl = new StakingV1();
        handler = StakingFinalHandler(payable(computeCreateAddress(address(this), vm.getNonce(address(this)) + 1)));
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(v1Impl), abi.encodeCall(StakingV1.initialize, (address(handler), address(handler), 1 hours))
        );
        StakingFinalHandler deployed = new StakingFinalHandler(Staking(payable(address(proxy))));
        require(address(deployed) == address(handler), "handler addr mismatch");
        staking = Staking(payable(address(proxy)));

        handler.stake(0, 10 ether);
        handler.stake(1, 7 ether);
        handler.sendFees(5 ether);
        handler.warp(600);
        handler.claim(0);
        require(StakingV1(payable(address(proxy))).totalFeesDispatched() > 0, "seed: no dispatched");
        require(StakingV1(payable(address(proxy))).totalRewardsClaimed() > 0, "seed: no claimed");

        Staking newImpl = new Staking();
        vm.prank(address(handler));
        staking.upgradeToAndCall(address(newImpl), abi.encodeCall(Staking.reinitializePermit, ()));

        assertEq(
            staking.lifetimeRewardsReceived() - staking.lifetimeRewardsClaimed(),
            staking.committedRewards() + staking.pendingRewards(),
            "migrated reward inflow not conserved"
        );
        assertGe(
            address(staking).balance,
            staking.totalSupply() + staking.committedRewards() + staking.pendingRewards(),
            "migrated state insolvent"
        );

        targetContract(address(handler));
    }

    function invariant_solvent() public view {
        uint256 reserved = staking.totalSupply() + staking.committedRewards() + staking.pendingRewards();
        assertGe(address(staking).balance, reserved, "insolvent: balance < reserved");
    }

    function invariant_principalBacked() public view {
        assertGe(address(staking).balance, staking.totalSupply(), "principal not backed");
    }

    function invariant_accruedCovered() public view {
        uint256 sumAccrued;
        for (uint256 i; i < handler.ACTOR_COUNT(); i++) {
            sumAccrued += staking.userAccruedRewards(handler.actorAt(i));
        }
        assertLe(sumAccrued, staking.committedRewards(), "accrued exceeds committed pool");
    }

    function invariant_claimsBounded() public view {
        assertLe(staking.lifetimeRewardsClaimed(), staking.lifetimeRewardsReceived(), "claimed > received");
    }

    function invariant_rewardInflowConserved() public view {
        assertEq(
            staking.lifetimeRewardsReceived() - staking.lifetimeRewardsClaimed(),
            staking.committedRewards() + staking.pendingRewards(),
            "reward inflow not conserved (received - claimed != committed + parked)"
        );
    }

    function invariant_conservation() public view {
        uint256 totalIn = handler.ghost_principalIn() + handler.ghost_rewardsIn();
        uint256 totalOut = handler.ghost_principalOut() + handler.ghost_rewardsOut();
        assertEq(address(staking).balance, totalIn - totalOut, "native not conserved");
    }

    function invariant_totalStakedMirrorsSupply() public view {
        assertEq(staking.totalStaked(), staking.totalSupply(), "totalStaked != totalSupply");
    }

    function invariant_permitDomainInitialised() public view {
        assertTrue(staking.DOMAIN_SEPARATOR() != bytes32(0), "permit domain blank");
    }

    function invariant_supplyEqualsPrincipal() public view {
        uint256 principalOutstanding = handler.ghost_principalIn() - handler.ghost_principalOut();
        assertEq(staking.totalSupply(), principalOutstanding, "supply != outstanding principal");
    }

    function invariant_votesEqualSupply() public view {
        uint256 sumVotes;
        for (uint256 i; i < handler.ACTOR_COUNT(); i++) {
            sumVotes += staking.getVotes(handler.actorAt(i));
        }
        assertEq(sumVotes, staking.totalSupply(), "votes != supply");
    }

    function invariant_holdersCanExit() public {
        for (uint256 i; i < handler.ACTOR_COUNT(); i++) {
            address a = handler.actorAt(i);
            bool hasStake = staking.balanceOf(a) > 0;
            bool hasReward = staking.previewRewards(a) > 0 || staking.userAccruedRewards(a) > 0;
            if (!hasStake && !hasReward) continue;

            uint256 snap = vm.snapshotState();
            vm.prank(a);
            staking.exit();
            vm.revertToState(snap);
        }
    }
}
