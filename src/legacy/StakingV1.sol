// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {
    ERC20VotesUpgradeable
} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC20VotesUpgradeable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

contract StakingV1 is
    Initializable,
    ERC20Upgradeable,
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

    uint256 public totalFeesDispatched;

    uint256 public totalRewardsClaimed;

    address public feeDispatcher;

    uint256 public rewardRate;

    uint256 public lastUpdateTime;

    uint256 public periodFinish;

    uint256 public rewardsDuration;

    uint256 public pendingRewards;

    event Staked(address indexed user, uint256 dualAmount, uint256 xDualMinted);
    event Unstaked(address indexed user, uint256 dualAmount, uint256 xDualBurned);
    event FeesReceived(address indexed from, uint256 amount);
    event RewardsNotified(uint256 amount, uint256 rewardRate, uint256 periodFinish);
    event RewardsParked(uint256 amount, uint256 totalPending);
    event RewardsClaimed(address indexed user, uint256 amount);
    event BonusAdded(address indexed from, uint256 amount);
    event EmergencyWithdraw(address indexed to, uint256 amount);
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
    error ExceedsWithdrawableSurplus();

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
        __ERC20Votes_init();
        __Ownable_init(_owner);
        __Ownable2Step_init();
        __Pausable_init();
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        feeDispatcher = _feeDispatcher;
        rewardsDuration = _rewardsDuration;

        if (_feeDispatcher != address(0)) {
            emit FeeDispatcherUpdated(address(0), _feeDispatcher);
        }
        emit RewardsDurationUpdated(0, _rewardsDuration);
    }

    function stake() external payable nonReentrant whenNotPaused {
        if (msg.value == 0) revert ZeroAmount();

        _updateReward(msg.sender);

        uint256 rewardsToNotify = pendingRewards;

        totalStaked += msg.value;
        _mint(msg.sender, msg.value);

        if (delegates(msg.sender) == address(0)) {
            _delegate(msg.sender, msg.sender);
        }

        if (rewardsToNotify > 0) {
            pendingRewards = 0;
            _notifyReward(rewardsToNotify);
        }

        emit Staked(msg.sender, msg.value, msg.value);
    }

    function unstake(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        if (balanceOf(msg.sender) < amount) revert InsufficientBalance();

        _updateReward(msg.sender);

        totalStaked -= amount;
        _burn(msg.sender, amount);
        _parkRemainingRewardsIfEmpty();

        (bool success,) = payable(msg.sender).call{value: amount}("");
        if (!success) revert TransferFailed();

        emit Unstaked(msg.sender, amount, amount);
    }

    function claimRewards() external nonReentrant returns (uint256 amount) {
        _updateReward(msg.sender);

        amount = userAccruedRewards[msg.sender];
        if (amount == 0) revert NothingToClaim();

        userAccruedRewards[msg.sender] = 0;
        totalRewardsClaimed += amount;

        (bool success,) = payable(msg.sender).call{value: amount}("");
        if (!success) revert TransferFailed();

        emit RewardsClaimed(msg.sender, amount);
    }

    function exit() external nonReentrant returns (uint256 staked, uint256 rewards) {
        _updateReward(msg.sender);

        staked = balanceOf(msg.sender);
        rewards = userAccruedRewards[msg.sender];

        if (staked == 0 && rewards == 0) revert NothingToClaim();

        if (staked > 0) {
            totalStaked -= staked;
            _burn(msg.sender, staked);
            _parkRemainingRewardsIfEmpty();
            emit Unstaked(msg.sender, staked, staked);
        }

        if (rewards > 0) {
            userAccruedRewards[msg.sender] = 0;
            totalRewardsClaimed += rewards;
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

    function withdrawableSurplus() public view returns (uint256) {
        uint256 reserved = totalStaked + (totalFeesDispatched - totalRewardsClaimed) + pendingRewards;
        uint256 balance = address(this).balance;
        if (balance <= reserved) return 0;
        return balance - reserved;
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
    }

    function emergencyWithdraw(address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert InvalidAddress();
        if (amount == 0) revert ZeroAmount();
        if (amount > withdrawableSurplus()) revert ExceedsWithdrawableSurplus();

        (bool success,) = payable(to).call{value: amount}("");
        if (!success) revert TransferFailed();

        emit EmergencyWithdraw(to, amount);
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

    function _notifyReward(uint256 amount) internal {
        _updateReward(address(0));

        uint256 leftover;
        if (block.timestamp < periodFinish) {
            leftover = (periodFinish - block.timestamp) * rewardRate;
        }

        uint256 totalToSchedule = amount + leftover;
        uint256 newRate = totalToSchedule / rewardsDuration;
        uint256 scheduled = newRate * rewardsDuration;
        uint256 dust = totalToSchedule - scheduled;

        if (dust > 0) {
            pendingRewards += dust;
            emit RewardsParked(dust, pendingRewards);
        }

        if (scheduled > _availableForRewards() + leftover) {
            revert RewardRateTooHigh();
        }

        if (scheduled >= leftover) {
            totalFeesDispatched += scheduled - leftover;
        } else {
            totalFeesDispatched -= leftover - scheduled;
        }

        if (scheduled == 0) {
            rewardRate = 0;
            lastUpdateTime = block.timestamp;
            periodFinish = block.timestamp;
            return;
        }

        rewardRate = newRate;
        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp + rewardsDuration;

        emit RewardsNotified(amount, newRate, periodFinish);
    }

    function _parkRemainingRewardsIfEmpty() internal {
        if (totalSupply() != 0 || block.timestamp >= periodFinish) return;

        uint256 leftover = (periodFinish - block.timestamp) * rewardRate;
        if (leftover > 0) {
            totalFeesDispatched -= leftover;
            pendingRewards += leftover;
            emit RewardsParked(leftover, pendingRewards);
        }

        rewardRate = 0;
        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp;
    }

    function _availableForRewards() internal view returns (uint256) {
        uint256 balance = address(this).balance;
        uint256 promised = totalStaked + (totalFeesDispatched - totalRewardsClaimed);
        if (balance <= promised) return 0;
        return balance - promised;
    }

    function _update(address from, address to, uint256 value)
        internal
        override(ERC20Upgradeable, ERC20VotesUpgradeable)
    {
        if (from != address(0)) _updateReward(from);
        if (to != address(0) && to != from) _updateReward(to);

        super._update(from, to, value);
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

    receive() external payable {
        if (msg.sender != feeDispatcher) revert Unauthorized();
        if (msg.value == 0) return;

        emit FeesReceived(msg.sender, msg.value);
        _ingestRewards(msg.value);
    }

    function _ingestRewards(uint256 amount) internal {
        if (totalSupply() == 0) {
            pendingRewards += amount;
            emit RewardsParked(amount, pendingRewards);
            return;
        }

        uint256 toNotify = amount + pendingRewards;
        pendingRewards = 0;
        _notifyReward(toNotify);
    }

    uint256[43] private __gap;
}

