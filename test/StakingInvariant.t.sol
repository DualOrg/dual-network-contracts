// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Staking} from "../src/StakingFinal.sol";

contract StakingHandler is Test {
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
            actors.push(makeAddr(string(abi.encodePacked("actor", vm.toString(i)))));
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

contract StakingInvariantTest is Test {
    Staking internal staking;
    StakingHandler internal handler;

    function setUp() public {
        vm.warp(1_000_000);

        Staking impl = new Staking();
        handler = StakingHandler(payable(computeCreateAddress(address(this), vm.getNonce(address(this)) + 1)));
        ERC1967Proxy proxy = new ERC1967Proxy(
            address(impl), abi.encodeCall(Staking.initialize, (address(handler), address(handler), 1 hours))
        );
        staking = Staking(payable(address(proxy)));

        StakingHandler deployed = new StakingHandler(staking);
        require(address(deployed) == address(handler), "handler addr mismatch");

        targetContract(address(handler));
    }

    function invariant_solvent() public view {
        uint256 reserved = staking.totalSupply() + staking.committedRewards() + staking.pendingRewards();
        assertGe(address(staking).balance, reserved, "insolvent: balance < reserved");
    }

    function invariant_principalBacked() public view {
        assertGe(address(staking).balance, staking.totalSupply(), "principal not backed");
    }

    function invariant_conservation() public view {
        uint256 totalIn = handler.ghost_principalIn() + handler.ghost_rewardsIn();
        uint256 totalOut = handler.ghost_principalOut() + handler.ghost_rewardsOut();
        assertEq(address(staking).balance, totalIn - totalOut, "native not conserved");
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

    function invariant_accruedCovered() public view {
        uint256 sumAccrued;
        for (uint256 i; i < handler.ACTOR_COUNT(); i++) {
            sumAccrued += staking.userAccruedRewards(handler.actorAt(i));
        }
        assertLe(sumAccrued, staking.committedRewards(), "accrued exceeds committed pool");
    }

    function invariant_supplyEqualsPrincipal() public view {
        uint256 principalOutstanding = handler.ghost_principalIn() - handler.ghost_principalOut();
        assertEq(staking.totalSupply(), principalOutstanding, "supply != outstanding principal");
    }

    function invariant_balancesSumToSupply() public view {
        uint256 sumBal;
        for (uint256 i; i < handler.ACTOR_COUNT(); i++) {
            sumBal += staking.balanceOf(handler.actorAt(i));
        }
        assertEq(sumBal, staking.totalSupply(), "balances != supply");
    }

    function invariant_votesEqualSupply() public view {
        uint256 sumVotes;
        for (uint256 i; i < handler.ACTOR_COUNT(); i++) {
            sumVotes += staking.getVotes(handler.actorAt(i));
        }
        assertEq(sumVotes, staking.totalSupply(), "votes != supply");
    }

    function invariant_holdersHaveDelegate() public view {
        for (uint256 i; i < handler.ACTOR_COUNT(); i++) {
            address a = handler.actorAt(i);
            if (staking.balanceOf(a) > 0) {
                assertTrue(staking.delegates(a) != address(0), "holder without delegate");
            }
        }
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
