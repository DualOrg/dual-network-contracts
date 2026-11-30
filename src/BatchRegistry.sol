// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ReentrancyGuardUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/ReentrancyGuardUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {ISP1Verifier} from "@sp1-contracts/ISP1Verifier.sol";
import {EfficientHashLib} from "@solady/utils/EfficientHashLib.sol";
import {IFeeDispatcher} from "./interfaces/IFeeDispatcher.sol";

contract BatchRegistry is
    Initializable,
    Ownable2StepUpgradeable,
    PausableUpgradeable,
    ReentrancyGuardUpgradeable,
    UUPSUpgradeable
{
    struct BatchInfo {
        bytes32 integrityRoot;
        uint256 batchNumber;
        uint256 timestamp;
        address challenger;
        uint256 challengeBondAmount;
        uint256 fee;
        bool isFinalized;
        bool isChallenged;
        bool feeDispatched;
        // Added by the hardening upgrade; zero on a batch committed before it.
        bool isRejected;
        bytes32 prevBatchHash;
        uint256 window;
        uint256 challengeDeadline;
    }

    /// @notice The `version` of a batch commitment (spec 9.1): u32 4, little-endian.
    bytes4 public constant COMMITMENT_VERSION = 0x04000000;
    /// @notice Length of the Borsh batch commitment preimage (spec 9.1).
    uint256 public constant COMMITMENT_LENGTH = 164;
    /// @notice Floor of `challengeResolutionWindow`, and its value while unset.
    uint256 public constant MIN_CHALLENGE_RESOLUTION_WINDOW = 1 days;
    /// @notice Chain id of the protocol's EIP-712 domain: the Dual Network chain of the accounts,
    ///         not `block.chainid`.
    uint256 public constant DOMAIN_CHAIN_ID = 6300;
    bytes32 internal constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    uint256 public challengeWindow;
    uint256 public challengeBond;
    bool public haltOnFraud;

    address public sequencer;
    ISP1Verifier public zkVerifier;
    bytes32 public fraudProofVKey;
    bytes32 public checkpointVKey;

    uint256 public batchCount;
    bytes32 public lastBatchHash;
    bytes32 public lastIntegrityRoot;
    uint256 public highestFinalizedBatchNumber;

    bytes32 public lastCheckpointBatchHash;
    uint256 public lastCheckpointBatchNumber;

    mapping(bytes32 => BatchInfo) public batches;

    IFeeDispatcher public feeDispatcher;

    uint256 public totalActiveBonds;
    mapping(address => uint256) public pendingWithdrawals;
    uint256 public totalPendingWithdrawals;
    mapping(bytes32 => uint256) public pendingFeeDispatch;

    /// @notice Batch hash per batch number. Written at commit; the upgrade backfills the batches
    ///         after the last phase A checkpoint. Earlier batches have no entry.
    mapping(uint256 => bytes32) public batchHashByNumber;
    /// @notice Owner-set floor for `challengeBond`.
    uint256 public minChallengeBond;
    /// @notice Longest range (end batch number minus start batch number) one checkpoint may cover.
    uint256 public maxCheckpointBatches;
    /// @notice Time a challenged batch has for `resolveChallenge` before anyone may call
    ///         `expireChallenge`. Zero (unset) means `MIN_CHALLENGE_RESOLUTION_WINDOW`.
    uint256 public challengeResolutionWindow;
    /// @notice May call `pause` (not `unpause`), besides the owner.
    address public pauser;
    /// @notice The protocol's EIP-712 domain separator, with this proxy as `verifyingContract`.
    ///         Every batch and checkpoint proof commits it. Set once by `reinitializeCheckpoints`.
    bytes32 public domainSeparator;
    /// @notice Time of the last `unpause`. Paused time does not count against a challenge window
    ///         or a challenge deadline: both run again from here.
    uint256 public lastUnpausedAt;
    /// @notice The `prev_root` of the first batch after the hardening upgrade: the V4 genesis root
    ///         `G` (spec 12.4). Set once by the owner, before that batch is anchored.
    bytes32 public genesisRoot;

    event BatchAnchored(
        uint256 indexed batchNumber,
        bytes32 indexed batchHash,
        bytes32 indexed integrityRoot,
        bytes32 prevBatchHash,
        bytes32 prevIntegrityRoot,
        bytes32 proofHash,
        string dataUri,
        uint256 fee,
        bool isVerified
    );

    event BatchChallenged(uint256 indexed batchNumber, address indexed challenger, uint256 bondAmount);

    event ChallengeResolved(uint256 indexed batchNumber, bool indexed sequencerWasCorrect, uint256 bondAmount);

    event FraudDetected(uint256 indexed batchNumber, address indexed challenger);
    event BatchFinalized(uint256 indexed batchNumber, bytes32 indexed batchHash);
    /// @notice The batch can never finalize, nor can any batch after it: proven fraud or an
    ///         expired challenge.
    event BatchRejected(uint256 indexed batchNumber, bytes32 indexed batchHash);
    event ChallengeExpired(uint256 indexed batchNumber, address indexed challenger, uint256 bondAmount);
    event ChallengeResolutionWindowUpdated(uint256 oldWindow, uint256 newWindow);
    event PauserUpdated(address indexed oldPauser, address indexed newPauser);
    event GenesisRootSet(bytes32 root);

    /// @notice Phase A checkpoint, emitted by `recordCheckpoint` before the checkpoint upgrade.
    ///         No longer emitted; kept so the ABI decodes the phase A logs.
    event CheckpointRecorded(
        bytes32 indexed startBatchHash,
        bytes32 indexed endBatchHash,
        uint256 batchNumber,
        bytes32 proofHash,
        string dataUri
    );

    /// @notice A validity checkpoint proved the range from `startBatchHash` to `endBatchHash`
    ///         and finalized every batch of it that was not finalized yet.
    event CheckpointFinalized(
        bytes32 indexed startBatchHash,
        bytes32 indexed endBatchHash,
        uint256 batchNumber,
        bytes32 proofHash,
        string dataUri
    );

    /// @notice Emitted once by `reinitializeCheckpoints`: the first finalizing checkpoint starts at
    ///         `startBatchHash` (`lastCheckpointBatchHash`), the end of the last phase A checkpoint.
    event FinalizingCheckpointsStarted(bytes32 indexed startBatchHash, uint256 startBatchNumber);

    event MinChallengeBondUpdated(uint256 oldMinimum, uint256 newMinimum);
    event MaxCheckpointBatchesUpdated(uint256 oldMaximum, uint256 newMaximum);

    event ChallengeConfigUpdated(uint256 oldWindow, uint256 newWindow, uint256 oldBond, uint256 newBond);
    event VKeysUpdated(bytes32 oldFraudKey, bytes32 newFraudKey, bytes32 oldCheckpointKey, bytes32 newCheckpointKey);
    event SequencerUpdated(address indexed oldSequencer, address indexed newSequencer);
    event FeeDispatcherUpdated(address indexed oldDispatcher, address indexed newDispatcher);
    event HaltOnFraudUpdated(bool oldValue, bool newValue);

    event EmergencyWithdrawal(address indexed recipient, uint256 amount);
    event WithdrawalClaimed(address indexed recipient, uint256 amount);

    event FeeDispatchSucceeded(bytes32 indexed batchHash, uint256 fee);
    event FeeDispatchFailed(bytes32 indexed batchHash, uint256 fee);
    event FeeDispatchRetried(bytes32 indexed batchHash, uint256 fee);

    event BatchStateRewritten(
        bytes32 oldLastBatchHash,
        bytes32 newLastBatchHash,
        bytes32 oldLastIntegrityRoot,
        bytes32 newLastIntegrityRoot,
        uint256 oldHighestFinalizedBatchNumber,
        uint256 newHighestFinalizedBatchNumber
    );

    event CheckpointStateRewritten(
        bytes32 oldLastCheckpointBatchHash,
        bytes32 newLastCheckpointBatchHash,
        uint256 oldLastCheckpointBatchNumber,
        uint256 newLastCheckpointBatchNumber
    );

    error InvalidInput();
    error Unauthorized();
    error ChallengePeriodActive();
    error BatchNotChallenged();
    error AlreadyChallenged();
    error AlreadyFinalized();
    error CheckpointRangeTooLong();
    error UseFinalizeCheckpoint();
    error BondTooLow();
    error BondBelowMinimum();
    error ChainBroken();
    error EmptyDataURI();
    error TransferFailed();
    error InvalidProof();
    error UnchangedValue();
    error MustBePaused();
    error NoPendingDispatch();
    error NothingToClaim();
    error NoSurplus();
    error AmountExceedsSurplus();
    error BatchExists();
    error BatchIsRejected();
    error ChallengeNotExpired();
    error GenesisRootNotSet();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    modifier onlySequencer() {
        if (msg.sender != sequencer) revert Unauthorized();
        _;
    }

    function initialize(
        address _owner,
        address _sequencer,
        address _zkVerifier,
        bytes32 _fraudProofVKey,
        bytes32 _checkpointVKey,
        uint256 _challengeWindow,
        uint256 _challengeBond
    ) public initializer {
        if (_owner == address(0)) revert InvalidInput();
        if (_sequencer == address(0)) revert InvalidInput();
        if (_zkVerifier == address(0)) revert InvalidInput();
        if (_challengeWindow == 0) revert InvalidInput();

        __Ownable_init(_owner);
        __Ownable2Step_init();
        __Pausable_init();
        __ReentrancyGuard_init();
        __UUPSUpgradeable_init();

        sequencer = _sequencer;
        zkVerifier = ISP1Verifier(_zkVerifier);
        fraudProofVKey = _fraudProofVKey;
        checkpointVKey = _checkpointVKey;
        challengeWindow = _challengeWindow;
        challengeBond = _challengeBond;
        haltOnFraud = true;
    }

    /// @notice Upgrade step to finalizing checkpoints. Run atomically through `upgradeToAndCall`
    ///         (or once after `initialize` on a fresh deployment, with an empty list).
    /// @dev    The first finalizing checkpoint starts at `lastCheckpointBatchHash`, the end of the last
    ///         phase A checkpoint. Never calls `setCheckpointState`.
    /// @param  batchHashes The hashes of every batch after the last checkpoint, in batch number
    ///         order (`lastCheckpointBatchNumber + 1` to `batchCount`).
    /// @param  _minChallengeBond The challenge bond floor; `challengeBond` must not be below it.
    /// @param  _maxCheckpointBatches The longest range one checkpoint may cover.
    /// @param  domainName The EIP-712 domain name: "SmartToken Network" (production) or
    ///         "SmartToken Sandbox". It fixes `domainSeparator`; there is no setter.
    function reinitializeCheckpoints(
        bytes32[] calldata batchHashes,
        uint256 _minChallengeBond,
        uint256 _maxCheckpointBatches,
        string calldata domainName
    ) external onlyOwner reinitializer(2) {
        bytes32 nameHash = keccak256(bytes(domainName));
        if (nameHash != keccak256("SmartToken Network") && nameHash != keccak256("SmartToken Sandbox")) {
            revert InvalidInput();
        }
        domainSeparator =
            keccak256(abi.encode(EIP712_DOMAIN_TYPEHASH, nameHash, keccak256("1"), DOMAIN_CHAIN_ID, address(this)));

        uint256 start = lastCheckpointBatchNumber;
        if (batchHashes.length != batchCount - start) revert InvalidInput();
        for (uint256 i = 0; i < batchHashes.length; i++) {
            bytes32 batchHash = batchHashes[i];
            if (batches[batchHash].batchNumber != start + 1 + i) revert InvalidInput();
            batchHashByNumber[start + 1 + i] = batchHash;
        }

        setMinChallengeBond(_minChallengeBond);
        setMaxCheckpointBatches(_maxCheckpointBatches);

        emit FinalizingCheckpointsStarted(lastCheckpointBatchHash, start);
    }

    function _authorizeUpgrade(address) internal override onlyOwner {}

    /// @notice Anchors a batch optimistically from its 164-byte Borsh commitment preimage (spec 9.1).
    ///         The commitment must be version 4, continue the chain (`prev_hash == lastBatchHash`)
    ///         and the root (`prev_root == lastIntegrityRoot`, or `genesisRoot` after a batch committed
    ///         before the hardening upgrade); `new_root` becomes the batch's root.
    function commitBatch(bytes calldata preimage, string calldata dataUri, uint256 fee)
        external
        onlySequencer
        whenNotPaused
    {
        (bytes32 prevBatchHash, bytes32 commitment, bytes32 prevRoot, bytes32 newRoot) = _readCommitment(preimage);
        _processBatchCommit(prevBatchHash, commitment, prevRoot, newRoot, dataUri, fee, false, bytes32(0));
    }

    /// @notice `commitBatch` with a batch proof. `publicValues` must be
    ///         `abi.encode(prev_hash, commitment, prev_root, new_root, domainSeparator)` of the preimage. The batch
    ///         finalizes at once only when it is next in order after a final predecessor; else it
    ///         stays pending and finalizes through `finalizeBatch` or a checkpoint.
    function commitBatchWithProof(
        bytes calldata preimage,
        bytes calldata proofBytes,
        bytes calldata publicValues,
        string calldata dataUri,
        uint256 fee
    ) external onlySequencer whenNotPaused {
        (bytes32 prevBatchHash, bytes32 commitment, bytes32 prevRoot, bytes32 newRoot) = _readCommitment(preimage);
        if (
            keccak256(publicValues)
                != keccak256(abi.encode(prevBatchHash, commitment, prevRoot, newRoot, domainSeparator))
        ) {
            revert InvalidProof();
        }

        zkVerifier.verifyProof(fraudProofVKey, publicValues, proofBytes);

        _processBatchCommit(
            prevBatchHash, commitment, prevRoot, newRoot, dataUri, fee, true, EfficientHashLib.hash(proofBytes)
        );
    }

    /// @dev Reads the spec 9.1 fields the registry checks: `prev_hash` at 60, `prev_root` at 92,
    ///      `new_root` at 124; `commitment = sha256(preimage)`.
    function _readCommitment(bytes calldata preimage)
        internal
        view
        returns (bytes32 prevBatchHash, bytes32 commitment, bytes32 prevRoot, bytes32 newRoot)
    {
        if (preimage.length != COMMITMENT_LENGTH || bytes4(preimage[0:4]) != COMMITMENT_VERSION) {
            revert InvalidInput();
        }
        prevBatchHash = bytes32(preimage[60:92]);
        prevRoot = bytes32(preimage[92:124]);
        newRoot = bytes32(preimage[124:156]);
        if (newRoot == bytes32(0)) revert InvalidInput();
        commitment = EfficientHashLib.sha2Calldata(preimage);
    }

    function _processBatchCommit(
        bytes32 prevBatchHash,
        bytes32 commitment,
        bytes32 prevRoot,
        bytes32 integrityRoot,
        string calldata dataUri,
        uint256 fee,
        bool isVerified,
        bytes32 proofHash
    ) internal {
        if (bytes(dataUri).length == 0) revert EmptyDataURI();
        if (prevBatchHash != lastBatchHash) revert ChainBroken();
        bytes32 prevIntegrityRoot = lastIntegrityRoot;
        bytes32 expectedPrevRoot = prevIntegrityRoot;
        if (_isLegacy(prevBatchHash)) {
            expectedPrevRoot = genesisRoot;
            if (expectedPrevRoot == bytes32(0)) revert GenesisRootNotSet();
        }
        if (prevRoot != expectedPrevRoot) revert ChainBroken();

        bytes32 batchHash = EfficientHashLib.sha2(abi.encodePacked(prevBatchHash, commitment));
        if (batches[batchHash].timestamp != 0) revert BatchExists();

        uint256 batchNumber = batchCount + 1;
        batches[batchHash] = BatchInfo({
            integrityRoot: integrityRoot,
            batchNumber: batchNumber,
            timestamp: block.timestamp,
            challenger: address(0),
            challengeBondAmount: 0,
            fee: fee,
            isFinalized: false,
            isChallenged: false,
            feeDispatched: false,
            isRejected: false,
            prevBatchHash: prevBatchHash,
            window: challengeWindow,
            challengeDeadline: 0
        });

        batchCount = batchNumber;
        batchHashByNumber[batchNumber] = batchHash;
        lastBatchHash = batchHash;
        lastIntegrityRoot = integrityRoot;

        emit BatchAnchored(
            batchNumber, batchHash, integrityRoot, prevBatchHash, prevIntegrityRoot, proofHash, dataUri, fee, isVerified
        );

        if (isVerified && _inOrder(batches[batchHash])) {
            _finalize(batchHash, batchNumber, fee);
        }
    }

    /// @dev A batch committed before the hardening upgrade: it stores no window. The batch after it
    ///      (the V4 genesis batch follows the last V3 batch, spec 12.2) starts from `genesisRoot`.
    function _isLegacy(bytes32 batchHash) internal view returns (bool) {
        return batchHash != bytes32(0) && batches[batchHash].window == 0;
    }

    /// @dev The challenge window of the batch, fixed at its commit; the current one for a legacy batch.
    function _window(BatchInfo storage batch) internal view returns (uint256) {
        uint256 window = batch.window;
        return window == 0 ? challengeWindow : window;
    }

    /// @dev End of the batch's challenge window. Paused time does not count: after an unpause the
    ///      window of a pending batch runs again in full.
    function _windowEnd(BatchInfo storage batch) internal view returns (uint256) {
        uint256 start = batch.timestamp > lastUnpausedAt ? batch.timestamp : lastUnpausedAt;
        return start + _window(batch);
    }

    /// @dev Next after the finalized tip and, for a batch committed after the hardening upgrade,
    ///      its predecessor final: a batch after a rejected one never finalizes.
    function _inOrder(BatchInfo storage batch) internal view returns (bool) {
        if (batch.batchNumber != highestFinalizedBatchNumber + 1) return false;
        bytes32 prev = batch.prevBatchHash;
        return batch.window == 0 || prev == bytes32(0) || batches[prev].isFinalized;
    }

    function challengeBatch(bytes32 batchHash) external payable nonReentrant whenNotPaused {
        BatchInfo storage batch = batches[batchHash];

        if (batch.timestamp == 0) revert InvalidInput();
        if (batch.isFinalized) revert AlreadyFinalized();
        if (batch.isRejected) revert BatchIsRejected();
        // One challenge per batch: a resolved challenge keeps its challenger.
        if (batch.challenger != address(0)) revert AlreadyChallenged();
        if (msg.value < challengeBond) revert BondTooLow();

        if (block.timestamp >= _windowEnd(batch)) {
            revert ChallengePeriodActive(); // (window closed; finalize instead)
        }

        uint256 resolution = challengeResolutionWindow;
        if (resolution == 0) resolution = MIN_CHALLENGE_RESOLUTION_WINDOW;

        batch.isChallenged = true;
        batch.challenger = msg.sender;
        batch.challengeBondAmount = msg.value;
        batch.challengeDeadline = block.timestamp + resolution;
        totalActiveBonds += msg.value;

        emit BatchChallenged(batch.batchNumber, msg.sender, msg.value);
    }

    /// @notice Answers a challenge with a batch proof. `publicValues` is
    ///         `abi.encode(prevBatchHash, commitment, prevRoot, newRoot, domainSeparator)`; a proof of
    ///         another domain is refused (`InvalidProof`). The sequencer was correct
    ///         when `newRoot` is the batch's stored root and `prevRoot` the root it was committed
    ///         from (its predecessor's stored root, or `genesisRoot` for the first batch after the
    ///         upgrade): the bond goes to the sequencer and the batch finalizes later through
    ///         `finalizeBatch` or a checkpoint. Otherwise the batch is rejected and the bond goes to
    ///         the challenger.
    function resolveChallenge(bytes32 batchHash, bytes calldata proofBytes, bytes calldata publicValues)
        external
        nonReentrant
        whenNotPaused
    {
        BatchInfo storage batch = batches[batchHash];
        if (batch.timestamp == 0) revert InvalidInput();
        if (!batch.isChallenged) revert BatchNotChallenged();

        zkVerifier.verifyProof(fraudProofVKey, publicValues, proofBytes);

        (
            bytes32 provedPrevHash,
            bytes32 provedCommitment,
            bytes32 provedPrevRoot,
            bytes32 provedNewRoot,
            bytes32 provedDomain
        ) = abi.decode(publicValues, (bytes32, bytes32, bytes32, bytes32, bytes32));
        if (provedDomain != domainSeparator) revert InvalidProof();

        bytes32 provedBatchHash = EfficientHashLib.sha2(abi.encodePacked(provedPrevHash, provedCommitment));
        if (provedBatchHash != batchHash) revert InvalidProof();

        // The batch hash binds provedPrevHash as the predecessor. A batch committed after the
        // upgrade on a legacy predecessor was committed from genesisRoot.
        bytes32 committedFrom =
            batch.window != 0 && _isLegacy(provedPrevHash) ? genesisRoot : batches[provedPrevHash].integrityRoot;
        bool sequencerWasCorrect = provedNewRoot == batch.integrityRoot && provedPrevRoot == committedFrom;

        uint256 bondAmount = batch.challengeBondAmount;
        uint256 batchNumber = batch.batchNumber;
        address challenger = batch.challenger;

        batch.isChallenged = false;
        batch.challengeBondAmount = 0;
        totalActiveBonds -= bondAmount;

        if (sequencerWasCorrect) {
            pendingWithdrawals[sequencer] += bondAmount;
            totalPendingWithdrawals += bondAmount;
        } else {
            pendingWithdrawals[challenger] += bondAmount;
            totalPendingWithdrawals += bondAmount;
            batch.isRejected = true;
            emit BatchRejected(batchNumber, batchHash);
            if (haltOnFraud) _pause();
            emit FraudDetected(batchNumber, challenger);
        }

        emit ChallengeResolved(batchNumber, sequencerWasCorrect, bondAmount);
    }

    /// @notice After the challenge's deadline without a resolution, rejects the batch, credits the
    ///         bond to the challenger and pauses the registry. Anyone may call it. After an unpause
    ///         the sequencer has at least `MIN_CHALLENGE_RESOLUTION_WINDOW` to answer.
    function expireChallenge(bytes32 batchHash) external nonReentrant whenNotPaused {
        BatchInfo storage batch = batches[batchHash];
        if (!batch.isChallenged) revert BatchNotChallenged();
        uint256 deadline = batch.challengeDeadline;
        // A challenge opened before the hardening upgrade has no deadline: count from its window.
        if (deadline == 0) deadline = batch.timestamp + _window(batch) + MIN_CHALLENGE_RESOLUTION_WINDOW;
        if (block.timestamp < deadline || block.timestamp < lastUnpausedAt + MIN_CHALLENGE_RESOLUTION_WINDOW) {
            revert ChallengeNotExpired();
        }

        uint256 bondAmount = batch.challengeBondAmount;
        address challenger = batch.challenger;
        uint256 batchNumber = batch.batchNumber;

        batch.isChallenged = false;
        batch.challengeBondAmount = 0;
        batch.isRejected = true;
        totalActiveBonds -= bondAmount;
        pendingWithdrawals[challenger] += bondAmount;
        totalPendingWithdrawals += bondAmount;

        emit ChallengeExpired(batchNumber, challenger, bondAmount);
        emit BatchRejected(batchNumber, batchHash);
        _pause();
    }

    function finalizeBatch(bytes32 batchHash) external whenNotPaused {
        BatchInfo storage batch = batches[batchHash];

        if (batch.timestamp == 0) revert InvalidInput();
        if (batch.isFinalized) revert AlreadyFinalized();
        if (batch.isChallenged) revert AlreadyChallenged();

        // M-2 fix: aligned with challengeBatch boundary.
        if (block.timestamp < _windowEnd(batch)) {
            revert ChallengePeriodActive();
        }

        _finalize(batchHash, batch.batchNumber, batch.fee);
    }

    function _finalize(bytes32 batchHash, uint256 batchNumber, uint256 fee) internal {
        BatchInfo storage batch = batches[batchHash];
        if (batch.isRejected) revert BatchIsRejected();
        if (!_inOrder(batch)) revert ChainBroken();

        batch.isFinalized = true;

        highestFinalizedBatchNumber = batchNumber;

        emit BatchFinalized(batchNumber, batchHash);

        if (fee == 0) {
            batch.feeDispatched = true;
        } else if (address(feeDispatcher) == address(0)) {
            pendingFeeDispatch[batchHash] = fee;
            emit FeeDispatchFailed(batchHash, fee);
        } else {
            try feeDispatcher.dispatchFee(batchHash, fee) returns (bool dispatched) {
                if (!dispatched) {
                    pendingFeeDispatch[batchHash] = fee;
                    emit FeeDispatchFailed(batchHash, fee);
                    return;
                }
                batch.feeDispatched = true;
                emit FeeDispatchSucceeded(batchHash, fee);
            } catch {
                pendingFeeDispatch[batchHash] = fee;
                emit FeeDispatchFailed(batchHash, fee);
            }
        }
    }

    function retryDispatchFee(bytes32 batchHash) external nonReentrant {
        uint256 fee = pendingFeeDispatch[batchHash];
        if (fee == 0) revert NoPendingDispatch();
        if (address(feeDispatcher) == address(0)) revert NoPendingDispatch();

        delete pendingFeeDispatch[batchHash];

        try feeDispatcher.dispatchFee(batchHash, fee) returns (bool dispatched) {
            if (!dispatched) {
                pendingFeeDispatch[batchHash] = fee;
                emit FeeDispatchFailed(batchHash, fee);
                return;
            }
            batches[batchHash].feeDispatched = true;
            emit FeeDispatchRetried(batchHash, fee);
            emit FeeDispatchSucceeded(batchHash, fee);
        } catch {
            pendingFeeDispatch[batchHash] = fee;
            emit FeeDispatchFailed(batchHash, fee);
        }
    }

    function claimWithdrawal() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToClaim();

        pendingWithdrawals[msg.sender] = 0;
        totalPendingWithdrawals -= amount;

        (bool ok,) = payable(msg.sender).call{value: amount}("");
        if (!ok) {
            pendingWithdrawals[msg.sender] = amount;
            totalPendingWithdrawals += amount;
            revert TransferFailed();
        }

        emit WithdrawalClaimed(msg.sender, amount);
    }

    /// @notice Removed by the checkpoint upgrade; use `finalizeCheckpoint`.
    function recordCheckpoint(bytes calldata, bytes calldata, string calldata) external pure {
        revert UseFinalizeCheckpoint();
    }

    /// @notice Verifies a validity checkpoint proof over the batch range (start, end] and finalizes
    ///         every batch of it that is not finalized yet, in order, with fee dispatch. A challenge
    ///         on a batch in the range is cleared and its bond credited to the sequencer, as
    ///         `resolveChallenge` does when the sequencer was correct.
    /// @param  publicValues `abi.encode(startHash, startIntegrityRoot, endHash, rootsDigest, domainSeparator)`;
    ///         a proof of another domain is refused (`InvalidProof`).
    ///         `startHash` is the `prev_hash` of the first proved batch and must be
    ///         `lastCheckpointBatchHash`; `startIntegrityRoot` is that batch's `prev_root`, the stored
    ///         root of the start batch. `endHash` is the last proved batch. `rootsDigest` is
    ///         `sha256(integrityRoot_{start+1} || ... || integrityRoot_end)`, 32 bytes per batch in
    ///         batch number order; it binds every stored root of the range.
    function finalizeCheckpoint(bytes calldata proofBytes, bytes calldata publicValues, string calldata dataUri)
        external
        nonReentrant
        whenNotPaused
    {
        zkVerifier.verifyProof(checkpointVKey, publicValues, proofBytes);

        (bytes32 startHash, bytes32 startIntegrityRoot, bytes32 endHash, bytes32 rootsDigest, bytes32 domain) =
            abi.decode(publicValues, (bytes32, bytes32, bytes32, bytes32, bytes32));
        if (domain != domainSeparator) revert InvalidProof();

        if (startHash != lastCheckpointBatchHash) revert ChainBroken();
        uint256 startNumber = lastCheckpointBatchNumber;
        uint256 finalized = highestFinalizedBatchNumber;
        // Every batch the loop finalizes must lie inside the proved range.
        if (startNumber > finalized) revert ChainBroken();

        BatchInfo storage endBatch = batches[endHash];
        uint256 endNumber = endBatch.batchNumber;
        if (endBatch.timestamp == 0 || endNumber <= startNumber) revert InvalidInput();
        if (endNumber - startNumber > maxCheckpointBatches) revert CheckpointRangeTooLong();
        if (batches[startHash].integrityRoot != startIntegrityRoot) revert InvalidProof();

        bytes32[] memory roots = new bytes32[](endNumber - startNumber);
        for (uint256 n = startNumber + 1; n <= endNumber; n++) {
            bytes32 batchHash = batchHashByNumber[n];
            if (batchHash == bytes32(0)) revert ChainBroken();
            roots[n - startNumber - 1] = batches[batchHash].integrityRoot;
        }
        if (EfficientHashLib.sha2(abi.encodePacked(roots)) != rootsDigest) revert InvalidProof();

        lastCheckpointBatchHash = endHash;
        lastCheckpointBatchNumber = endNumber;

        for (uint256 n = finalized + 1; n <= endNumber; n++) {
            bytes32 batchHash = batchHashByNumber[n];
            BatchInfo storage batch = batches[batchHash];
            if (batch.isFinalized) revert ChainBroken();
            if (batch.isChallenged) {
                uint256 bondAmount = batch.challengeBondAmount;
                batch.isChallenged = false;
                batch.challengeBondAmount = 0;
                totalActiveBonds -= bondAmount;
                pendingWithdrawals[sequencer] += bondAmount;
                totalPendingWithdrawals += bondAmount;
                emit ChallengeResolved(n, true, bondAmount);
            }
            _finalize(batchHash, n, batch.fee);
        }

        emit CheckpointFinalized(startHash, endHash, endNumber, EfficientHashLib.hash(proofBytes), dataUri);
    }

    function setVKeys(bytes32 _fraudKey, bytes32 _checkpointKey) external onlyOwner {
        emit VKeysUpdated(fraudProofVKey, _fraudKey, checkpointVKey, _checkpointKey);
        fraudProofVKey = _fraudKey;
        checkpointVKey = _checkpointKey;
    }

    function setSequencer(address _sequencer) external onlyOwner {
        if (_sequencer == address(0)) revert InvalidInput();
        if (_sequencer == sequencer) revert UnchangedValue();
        emit SequencerUpdated(sequencer, _sequencer);
        sequencer = _sequencer;
    }

    function setFeeDispatcher(address _dispatcher) external onlyOwner {
        if (_dispatcher == address(feeDispatcher)) revert UnchangedValue();
        emit FeeDispatcherUpdated(address(feeDispatcher), _dispatcher);
        feeDispatcher = IFeeDispatcher(_dispatcher);
    }

    function setChallengeConfig(uint256 _window, uint256 _bond) external onlyOwner {
        if (_window == 0) revert InvalidInput();
        if (_bond < minChallengeBond) revert BondBelowMinimum();
        emit ChallengeConfigUpdated(challengeWindow, _window, challengeBond, _bond);
        challengeWindow = _window;
        challengeBond = _bond;
    }

    /// @notice Sets the time a challenged batch has for `resolveChallenge`, at least
    ///         `MIN_CHALLENGE_RESOLUTION_WINDOW`. Applies to challenges opened after the call.
    function setChallengeResolutionWindow(uint256 _window) external onlyOwner {
        if (_window < MIN_CHALLENGE_RESOLUTION_WINDOW) revert InvalidInput();
        emit ChallengeResolutionWindowUpdated(challengeResolutionWindow, _window);
        challengeResolutionWindow = _window;
    }

    /// @notice Sets the challenge bond floor. The current `challengeBond` must not be below it.
    function setMinChallengeBond(uint256 _minimum) public onlyOwner {
        if (_minimum == 0) revert InvalidInput();
        if (challengeBond < _minimum) revert BondBelowMinimum();
        emit MinChallengeBondUpdated(minChallengeBond, _minimum);
        minChallengeBond = _minimum;
    }

    /// @notice Sets the longest range one checkpoint may cover, the gas bound of `finalizeCheckpoint`.
    function setMaxCheckpointBatches(uint256 _maximum) public onlyOwner {
        if (_maximum == 0) revert InvalidInput();
        emit MaxCheckpointBatchesUpdated(maxCheckpointBatches, _maximum);
        maxCheckpointBatches = _maximum;
    }

    function setHaltOnFraud(bool _halt) external onlyOwner {
        if (_halt == haltOnFraud) revert UnchangedValue();
        emit HaltOnFraudUpdated(haltOnFraud, _halt);
        haltOnFraud = _halt;
    }

    function setBatchState(bytes32 _lastBatchHash, bytes32 _lastIntegrityRoot, uint256 _highestFinalizedBatchNumber)
        external
        onlyOwner
        whenPaused
    {
        if (_lastBatchHash != bytes32(0)) {
            BatchInfo storage b = batches[_lastBatchHash];
            if (b.timestamp == 0) revert InvalidInput();
            if (b.integrityRoot != _lastIntegrityRoot) revert InvalidInput();
        }

        emit BatchStateRewritten(
            lastBatchHash,
            _lastBatchHash,
            lastIntegrityRoot,
            _lastIntegrityRoot,
            highestFinalizedBatchNumber,
            _highestFinalizedBatchNumber
        );

        lastBatchHash = _lastBatchHash;
        lastIntegrityRoot = _lastIntegrityRoot;
        highestFinalizedBatchNumber = _highestFinalizedBatchNumber;
    }

    function setCheckpointState(bytes32 _lastCheckpointBatchHash, uint256 _lastCheckpointBatchNumber)
        external
        onlyOwner
        whenPaused
    {
        if (_lastCheckpointBatchHash != bytes32(0)) {
            BatchInfo storage b = batches[_lastCheckpointBatchHash];
            if (b.timestamp == 0) revert InvalidInput();
            if (b.batchNumber != _lastCheckpointBatchNumber) {
                revert InvalidInput();
            }
        }

        emit CheckpointStateRewritten(
            lastCheckpointBatchHash, _lastCheckpointBatchHash, lastCheckpointBatchNumber, _lastCheckpointBatchNumber
        );

        lastCheckpointBatchHash = _lastCheckpointBatchHash;
        lastCheckpointBatchNumber = _lastCheckpointBatchNumber;
    }

    /// @notice The owner or the pauser. Pausing stays instant when the owner is a timelock.
    function pause() external {
        if (msg.sender != owner() && msg.sender != pauser) revert Unauthorized();
        _pause();
    }

    /// @notice Sets the address that may pause (not unpause); `address(0)` removes it.
    function setPauser(address _pauser) external onlyOwner {
        if (_pauser == pauser) revert UnchangedValue();
        emit PauserUpdated(pauser, _pauser);
        pauser = _pauser;
    }

    function unpause() external onlyOwner {
        lastUnpausedAt = block.timestamp;
        _unpause();
    }

    /// @notice Pins `genesisRoot`, the `prev_root` of the first batch after the hardening upgrade
    ///         (the V4 genesis root `G`, spec 12.4). Once, non-zero, and only while the tip is a
    ///         batch committed before the upgrade.
    function setGenesisRoot(bytes32 root) external onlyOwner {
        if (root == bytes32(0) || genesisRoot != bytes32(0) || !_isLegacy(lastBatchHash)) revert InvalidInput();
        genesisRoot = root;
        emit GenesisRootSet(root);
    }

    function emergencyWithdraw(address payable recipient, uint256 amount) external onlyOwner nonReentrant {
        if (recipient == address(0)) revert InvalidInput();
        if (amount == 0) revert InvalidInput();

        uint256 surplus = withdrawableSurplus();
        if (surplus == 0) revert NoSurplus();
        if (amount > surplus) revert AmountExceedsSurplus();

        (bool ok,) = recipient.call{value: amount}("");
        if (!ok) revert TransferFailed();

        emit EmergencyWithdrawal(recipient, amount);
    }

    function getBatchInfo(bytes32 batchHash) external view returns (BatchInfo memory) {
        return batches[batchHash];
    }

    function isBatchFinalized(bytes32 batchHash) external view returns (bool) {
        if (batches[batchHash].timestamp == 0) return false;
        return batches[batchHash].isFinalized;
    }

    function getLastCheckpoint() external view returns (bytes32 batchHash, uint256 batchNumber) {
        return (lastCheckpointBatchHash, lastCheckpointBatchNumber);
    }

    function withdrawableSurplus() public view returns (uint256) {
        uint256 reserved = totalActiveBonds + totalPendingWithdrawals;
        uint256 balance = address(this).balance;
        if (balance <= reserved) return 0;
        return balance - reserved;
    }

    receive() external payable {}

    uint256[25] private __gap;
}
