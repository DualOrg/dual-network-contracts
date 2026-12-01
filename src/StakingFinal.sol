// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {
    ERC20PermitUpgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20PermitUpgradeable.sol";
import {
    ERC20VotesUpgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20VotesUpgradeable.sol";
import {NoncesUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/NoncesUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

contract Staking is
    Initializable,
    ERC20Upgradeable,
    ERC20PermitUpgradeable,
    ERC20VotesUpgradeable,
    Ownable2StepUpgradeable,
    PausableUpgradeable,
    ReentrancyGuardUpgradeable,
    UUPSUpgradeable
{
    uint256 private constant PRECISION = 1e18;

    uint256 private constant MIN_REWARDS_DURATION = 1 hours;
    uint256 private constant MAX_REWARDS_DURATION = 30 days;

    uint256 public rewardPerTokenStored;

    mapping(address => uint256) public userRewardPerTokenPaid;

    mapping(address => uint256) public userAccruedRewards;

    uint256 public totalStaked;

    uint256 public lifetimeRewardsReceived;

    uint256 public lifetimeRewardsClaimed;

    address public feeDispatcher;

    uint256 public rewardRate;

    uint256 public lastUpdateTime;

    uint256 public periodFinish;

    uint256 public rewardsDuration;

    uint256 public pendingRewards;

    uint256 public committedRewards;

    event Staked(address indexed user, uint256 dualAmount, uint256 xDualMinted);
    event Unstaked(address indexed user, uint256 dualAmount, uint256 xDualBurned);
    event FeesReceived(address indexed from, uint256 amount);
    event RewardsNotified(uint256 amount, uint256 rewardRate, uint256 periodFinish);
    event RewardsParked(uint256 amount, uint256 totalPending);
    event RewardsClaimed(address indexed user, uint256 amount);
    event BonusAdded(address indexed from, uint256 amount);
    event FeeDispatcherUpdated(address indexed oldDispatcher, address indexed newDispatcher);
    event RewardsDurationUpdated(uint256 oldDuration, uint256 newDuration);

    error Unauthorized();
    error ZeroAmount();
    error InsufficientBalance();
    error TransferFailed();
    error NothingToClaim();
    error InvalidAddress();
    error InvalidDuration();
    error UnchangedValue();
    error RewardRateTooHigh();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(address _owner, address _feeDispatcher, uint256 _rewardsDuration) public initializer {
        if (_owner == address(0)) revert InvalidAddress();
        if (_rewardsDuration < MIN_REWARDS_DURATION || _rewardsDuration > MAX_REWARDS_DURATION) {
            revert InvalidDuration();
        }
        if (_feeDispatcher == address(0)) revert InvalidAddress();

        __ERC20_init("Staked DUAL", "xDUAL");
        __ERC20Permit_init("Staked DUAL");
        __ERC20Votes_init();
        __Ownable_init(_owner);
        __Ownable2Step_init();
        __Pausable_init();
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        feeDispatcher = _feeDispatcher;
        rewardsDuration = _rewardsDuration;

        emit FeeDispatcherUpdated(address(0), _feeDispatcher);
        emit RewardsDurationUpdated(0, _rewardsDuration);
    }

    function reinitializePermit() external onlyOwner reinitializer(2) {
        __ERC20Permit_init("Staked DUAL");

        committedRewards = lifetimeRewardsReceived - lifetimeRewardsClaimed;
        lifetimeRewardsReceived += pendingRewards;
    }

    function stake() external payable nonReentrant whenNotPaused {
        if (msg.value == 0) revert ZeroAmount();

        totalStaked += msg.value;
        _mint(msg.sender, msg.value);

        if (pendingRewards > 0 && block.timestamp >= periodFinish) {
            uint256 rewardsToNotify = pendingRewards;
            pendingRewards = 0;
            _notifyReward(rewardsToNotify);
        }

        emit Staked(msg.sender, msg.value, msg.value);
    }

    function unstake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (balanceOf(msg.sender) < amount) revert InsufficientBalance();

        _unstakePrincipal(msg.sender, amount);

        (bool success,) = payable(msg.sender).call{value: amount}("");
        if (!success) revert TransferFailed();

        emit Unstaked(msg.sender, amount, amount);
    }

    function claimRewards() external nonReentrant returns (uint256 amount) {
        _updateReward(msg.sender);

        amount = _claimAccrued(msg.sender);
        if (amount == 0) revert NothingToClaim();

        (bool success,) = payable(msg.sender).call{value: amount}("");
        if (!success) revert TransferFailed();

        emit RewardsClaimed(msg.sender, amount);
    }

    function exit() external nonReentrant returns (uint256 staked, uint256 rewards) {
        staked = balanceOf(msg.sender);

        if (staked > 0) {
            _unstakePrincipal(msg.sender, staked);
            emit Unstaked(msg.sender, staked, staked);
        } else {
            _updateReward(msg.sender);
        }

        rewards = _claimAccrued(msg.sender);

        if (staked == 0 && rewards == 0) revert NothingToClaim();

        if (rewards > 0) {
            emit RewardsClaimed(msg.sender, rewards);
        }

        uint256 total = staked + rewards;
        (bool success,) = payable(msg.sender).call{value: total}("");
        if (!success) revert TransferFailed();
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        uint256 supply = totalSupply();
        if (supply == 0) return rewardPerTokenStored;
        uint256 elapsed = lastTimeRewardApplicable() - lastUpdateTime;
        return rewardPerTokenStored + (elapsed * rewardRate * PRECISION) / supply;
    }

    function previewRewards(address user) external view returns (uint256) {
        uint256 shares = balanceOf(user);
        uint256 rpt = rewardPerToken();
        uint256 paid = userRewardPerTokenPaid[user];
        uint256 fresh = paid >= rpt ? 0 : (shares * (rpt - paid)) / PRECISION;
        return userAccruedRewards[user] + fresh;
    }

    function setFeeDispatcher(address _feeDispatcher) external onlyOwner {
        if (_feeDispatcher == address(0)) revert InvalidAddress();
        address oldDispatcher = feeDispatcher;
        if (_feeDispatcher == oldDispatcher) revert UnchangedValue();
        feeDispatcher = _feeDispatcher;
        emit FeeDispatcherUpdated(oldDispatcher, _feeDispatcher);
    }

    function setRewardsDuration(uint256 _rewardsDuration) external onlyOwner {
        if (block.timestamp < periodFinish) revert InvalidDuration();
        if (_rewardsDuration < MIN_REWARDS_DURATION || _rewardsDuration > MAX_REWARDS_DURATION) {
            revert InvalidDuration();
        }
        if (_rewardsDuration == rewardsDuration) revert UnchangedValue();
        emit RewardsDurationUpdated(rewardsDuration, _rewardsDuration);
        rewardsDuration = _rewardsDuration;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();

        if (totalSupply() > 0 && pendingRewards > 0) {
            uint256 toNotify = pendingRewards;
            pendingRewards = 0;
            _notifyReward(toNotify);
        }
    }

    function _updateReward(address account) internal {
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();
        if (account != address(0)) {
            uint256 shares = balanceOf(account);
            if (shares > 0) {
                uint256 paid = userRewardPerTokenPaid[account];
                if (rewardPerTokenStored > paid) {
                    userAccruedRewards[account] += (shares * (rewardPerTokenStored - paid)) / PRECISION;
                }
            }
            userRewardPerTokenPaid[account] = rewardPerTokenStored;
        }
    }

    function _unstakePrincipal(address user, uint256 amount) internal {
        totalStaked -= amount;
        _burn(user, amount);
        _parkRemainingRewardsIfEmpty();
    }

    function _claimAccrued(address user) internal returns (uint256 amount) {
        amount = userAccruedRewards[user];
        if (amount == 0) return 0;

        userAccruedRewards[user] = 0;
        committedRewards -= amount;
        lifetimeRewardsClaimed += amount;
    }

    function _notifyReward(uint256 amount) internal {
        _updateReward(address(0));

        uint256 leftover = _leftoverRewards();

        uint256 totalToSchedule = amount + leftover;
        (uint256 newRate, uint256 scheduled, uint256 dust) = _rewardSchedule(totalToSchedule);

        _parkRewards(dust);
        if (scheduled > _availableForRewards() + leftover) {
            revert RewardRateTooHigh();
        }

        _replaceLeftoverRewards(leftover, scheduled);

        if (scheduled == 0) {
            _closeRewardPeriod();
            return;
        }

        _startRewardPeriod(newRate);

        emit RewardsNotified(amount, newRate, periodFinish);
    }

    function _parkRemainingRewardsIfEmpty() internal {
        if (totalSupply() != 0 || block.timestamp >= periodFinish) return;

        uint256 leftover = _leftoverRewards();
        committedRewards -= leftover;
        _parkRewards(leftover);

        _closeRewardPeriod();
    }

    function _availableForRewards() internal view returns (uint256) {
        uint256 balance = address(this).balance;
        uint256 promised = totalSupply() + committedRewards;
        if (balance <= promised) return 0;
        return balance - promised;
    }

    function _leftoverRewards() internal view returns (uint256) {
        if (block.timestamp >= periodFinish) return 0;
        return (periodFinish - block.timestamp) * rewardRate;
    }

    function _rewardSchedule(uint256 totalToSchedule)
        internal
        view
        returns (uint256 newRate, uint256 scheduled, uint256 dust)
    {
        newRate = totalToSchedule / rewardsDuration;
        scheduled = newRate * rewardsDuration;
        dust = totalToSchedule - scheduled;
    }

    function _replaceLeftoverRewards(uint256 leftover, uint256 scheduled) internal {
        if (scheduled >= leftover) {
            committedRewards += scheduled - leftover;
        } else {
            committedRewards -= leftover - scheduled;
        }
    }

    function _parkRewards(uint256 amount) internal {
        if (amount == 0) return;
        pendingRewards += amount;
        emit RewardsParked(amount, pendingRewards);
    }

    function _closeRewardPeriod() internal {
        rewardRate = 0;
        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp;
    }

    function _startRewardPeriod(uint256 newRate) internal {
        rewardRate = newRate;
        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp + rewardsDuration;
    }

    function _update(address from, address to, uint256 value)
        internal
        override(ERC20Upgradeable, ERC20VotesUpgradeable)
    {
        if (from != address(0)) _updateReward(from);
        if (to != address(0) && to != from) _updateReward(to);

        if (to != address(0) && delegates(to) == address(0)) {
            _delegate(to, to);
        }

        super._update(from, to, value);
    }

    function nonces(address owner) public view override(ERC20PermitUpgradeable, NoncesUpgradeable) returns (uint256) {
        return super.nonces(owner);
    }

    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    function clock() public view override returns (uint48) {
        return uint48(block.timestamp);
    }

    // solhint-disable-next-line func-name-mixedcase
    function CLOCK_MODE() public pure override returns (string memory) {
        return "mode=timestamp";
    }

    function addBonus() external payable onlyOwner nonReentrant {
        if (msg.value == 0) revert ZeroAmount();

        emit BonusAdded(msg.sender, msg.value);
        _ingestRewards(msg.value);
    }

    receive() external payable nonReentrant {
        if (msg.sender != feeDispatcher) revert Unauthorized();
        if (msg.value == 0) return;

        emit FeesReceived(msg.sender, msg.value);
        _ingestRewards(msg.value);
    }

    function _ingestRewards(uint256 amount) internal {
        lifetimeRewardsReceived += amount;

        if (totalSupply() == 0 || paused()) {
            _parkRewards(amount);
            return;
        }

        uint256 toNotify = amount + pendingRewards;
        pendingRewards = 0;
        _notifyReward(toNotify);
    }

    uint256[42] private __gap;
}
