# Contract Architecture

## Topology

```text
Vault --batch DUAL--> FeeDispatcher --configured shares--> Staking / treasury / other recipients
Ledger --ledger DUAL-> FeeDispatcher --configured shares--> Staking / treasury / other recipients
Ledger ----------------direct remainder------------------> Ledger treasury
BatchRegistry --------dispatch request-------------------> FeeDispatcher
```

`BridgedNFTs` is independent of the fee flow.

All contracts are initialized behind UUPS proxies. The implementation constructors disable initializers, and `_authorizeUpgrade` is restricted to the owner.

## Initializers

| Contract | Initializer inputs | Required constraints |
| --- | --- | --- |
| `BatchRegistry` | owner, sequencer, SP1 verifier, fraud/checkpoint vkeys, challenge window, challenge bond; then `reinitializeCheckpoints` (pending batch hashes, bond floor, `maxCheckpointBatches`, EIP-712 domain name) | Non-zero owner/sequencer/verifier, non-zero window. `reinitializeCheckpoints` is owner-only, runs once, and needs the bond at or above the floor, a non-zero floor and `maxCheckpointBatches`, and the hash of every batch after the last checkpoint. |
| `FeeDispatcher` | owner, vault, batch registry, ledger | Owner is required; topology addresses may be zero and configured later. |
| `Ledger` | owner/admin, fee dispatcher, sender, treasury | Owner/admin, sender, and treasury are required; dispatcher may be zero. |
| `Staking` | owner, fee dispatcher, rewards duration | Owner and dispatcher are required; duration must be between one hour and 30 days. |
| `Vault` | owner | Owner is required and receives `DEFAULT_ADMIN_ROLE`. |
| `BridgedNFTs` | name, symbol, sequencer, owner, base URI | Sequencer and owner are required. Public `name()` and `symbol()` are always `Dual Network NFT` and `DNFT`. |

## Permissions

| Contract | Privileged actors |
| --- | --- |
| `BatchRegistry` | Owner (a `TimelockController` behind the Safe, see [DEPLOYMENT.md](DEPLOYMENT.md#batchregistry-owner-timelock-and-safe)) configures/upgrades/unpauses; owner or pauser (the Safe) pauses at once; sequencer commits batches; anyone finalizes, answers a challenge with a proof, or expires an unanswered challenge. |
| `FeeDispatcher` | Owner configures/upgrades/pauses; only configured BatchRegistry or Ledger can dispatch. |
| `Ledger` | Owner funds/configures/upgrades/pauses; `SENDER_ROLE` processes fee records. |
| `Staking` | Owner configures/upgrades/pauses/adds bonuses; only FeeDispatcher may send fee rewards through `receive()`. |
| `Vault` | Owner configures/upgrades/pauses/withdraws; `FLOAT_DEPOSITOR_ROLE` deposits float; only FeeDispatcher pulls fees. |
| `BridgedNFTs` | Owner configures/upgrades/pauses; sequencer manages non-sovereign NFTs; holders manage sovereignty requests. |

## Important Behaviors

- `BatchRegistry` parks failed fee dispatches for permissionless retry and reserves active challenge bonds and pending withdrawals.
- `BatchRegistry` challenge bonds: the owner sets a floor (`setMinChallengeBond`); `setChallengeConfig` refuses a bond below it.
- `BatchRegistry` batch rules (commit, finality, challenges): see [BatchRegistry Batches and Challenges](#batchregistry-batches-and-challenges).
- `BatchRegistry.finalizeCheckpoint` (permissionless, proof-gated) finalizes batches with a validity checkpoint; see below. `recordCheckpoint` reverts with `UseFinalizeCheckpoint`.

## BatchRegistry Batches and Challenges

**Commit.** `commitBatch(preimage, dataUri, fee)` and `commitBatchWithProof(preimage, proofBytes, publicValues, dataUri, fee)` take the 164-byte Borsh batch commitment preimage (protocol V4 spec 9.1). The registry requires `version == 4` (bytes 0-3, `u32` little-endian) and length 164 (else `InvalidInput`), reads `prev_hash` (offset 60), `prev_root` (92) and `new_root` (124), computes `commitment = sha256(preimage)` and `batchHash = sha256(prev_hash || commitment)`, and requires:

- `prev_hash == lastBatchHash` and `prev_root == lastIntegrityRoot` (else `ChainBroken`). When `lastBatchHash` is a batch committed before the hardening upgrade (it stores no window), `prev_root` must instead equal `genesisRoot` (else `ChainBroken`; `GenesisRootNotSet` while it is zero): the V4 genesis batch follows the last V3 batch with `prev_root = G`, which is not the V3 root (spec 12.2). The owner pins `G` once with `setGenesisRoot(G)` (`GenesisRootSet`), only while the tip is such a batch; anyone recomputes `G` from the published genesis file (spec 12.4);
- `new_root` non-zero (else `InvalidInput`); it becomes the batch's `integrityRoot`;
- a batch hash not committed before (else `BatchExists`): no commit overwrites a batch, finalized or challenged.

Each batch stores its predecessor (`prevBatchHash`) and the challenge window at its commit (`window`); a later `setChallengeConfig` changes only the batches committed after it. A batch committed before the upgrade (`window == 0`) uses the current `challengeWindow`.

`commitBatchWithProof` also requires `publicValues == abi.encode(prev_hash, commitment, prev_root, new_root, domainSeparator)` of the preimage (160 bytes, else `InvalidProof`) and a valid proof against `fraudProofVKey`. The batch finalizes at once only when it is next in order (below); otherwise it stays pending and finalizes through `finalizeBatch` or a checkpoint.

**Finality in order.** A batch finalizes (`finalizeBatch` after its window, `finalizeCheckpoint`, or `commitBatchWithProof`) only when it is not rejected (else `BatchIsRejected`), its number is `highestFinalizedBatchNumber + 1`, and, for a batch committed after the upgrade, its predecessor is final or is the zero hash (else `ChainBroken`). A rejected batch therefore never finalizes, and neither does any batch after it, whatever the owner sets as `highestFinalizedBatchNumber`.

**Challenges.** `challengeBatch` (inside the batch's window, bond at least `challengeBond`) records `challengeDeadline = now + challengeResolutionWindow`. The owner sets `challengeResolutionWindow` at or above `MIN_CHALLENGE_RESOLUTION_WINDOW` (1 day), which is also its value while unset. A batch is challenged at most once (else `AlreadyChallenged`): a batch resolved as correct keeps its `challenger` and cannot be challenged again. A rejected batch cannot be challenged.

**Paused time does not count.** `unpause` records `lastUnpausedAt`. A batch's window ends at `max(timestamp, lastUnpausedAt) + window`: `challengeBatch` is open and `finalizeBatch` blocked until then, so every batch pending at an unpause gets its full window again. `expireChallenge` needs both the deadline and `lastUnpausedAt + MIN_CHALLENGE_RESOLUTION_WINDOW` passed, so the sequencer has at least one day after an unpause to answer.

- `resolveChallenge(batchHash, proofBytes, publicValues)` (anyone, blocked while paused) verifies the batch proof, `publicValues = abi.encode(prevBatchHash, commitment, prevRoot, newRoot, domainSeparator)`, with the registry's `domainSeparator` and `sha256(prevBatchHash || commitment) == batchHash` (else `InvalidProof`, the challenge stays open). The sequencer was correct when `newRoot` is the batch's stored root and `prevRoot` the root the batch was committed from (the stored root of `prevBatchHash`, or `genesisRoot` for the first batch after the upgrade): the bond goes to the sequencer. Otherwise the batch is rejected (`BatchRejected`, `FraudDetected`), the bond goes to the challenger and, with `haltOnFraud`, the registry pauses. Either way the challenge is cleared and nothing finalizes: the batch finalizes later through `finalizeBatch` or a checkpoint.
- `expireChallenge(batchHash)` (anyone, blocked while paused), at or after the deadline (and one `MIN_CHALLENGE_RESOLUTION_WINDOW` after the last unpause) without a resolution: the batch is rejected (`ChallengeExpired`, `BatchRejected`), the bond goes to the challenger and the registry pauses. A challenge opened before the upgrade has no stored deadline; it expires at the batch's `timestamp + window + MIN_CHALLENGE_RESOLUTION_WINDOW`. `resolveChallenge` still answers a challenge after its deadline until someone expires it.

**Recovery from a rejected batch** is an owner action through the timelock, not a contract function: `pause()`, `setBatchState(hash of the last good batch, its root, batchCount())`, `unpause()`; the sequencer then anchors a new batch on the last good one. The rejected batch and the batches anchored after it stay on record and never finalize; their numbers keep their `batchHashByNumber` entries, so a checkpoint range that spans them reverts, and the owner also rewrites the checkpoint start (`setCheckpointState`) past them. Every such step waits for the timelock delay.

## BatchRegistry Domain Separator

The protocol's EIP-712 domain (protocol V4 spec, section 5) names this registry proxy as `verifyingContract`, and the batch and checkpoint programs commit its separator as the last public value:

```text
domainSeparator = keccak256(abi.encode(
    keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
    keccak256(bytes(name)),   // "SmartToken Network" (production) or "SmartToken Sandbox"
    keccak256("1"),
    6300,                     // DOMAIN_CHAIN_ID: the Dual Network chain of the accounts, not block.chainid
    address(proxy)))
```

`reinitializeCheckpoints` stores it once, from its `domainName` argument (one of the two names, else `InvalidInput`) and the proxy's own address; there is no setter. `commitBatchWithProof`, `resolveChallenge` and `finalizeCheckpoint` refuse a proof whose separator differs (`InvalidProof`), so a proof made for another registry (sandbox, a test deployment) does not count here. Until `reinitializeCheckpoints` runs the separator is zero and every proof path refuses.

## BatchRegistry Checkpoints

`finalizeCheckpoint(proofBytes, publicValues, dataUri)` verifies an SP1 proof against `checkpointVKey` over the batch range (start, end]: the start batch is the last one already covered, the end batch the last one proved. `publicValues` is `abi.encode(bytes32 startHash, bytes32 startIntegrityRoot, bytes32 endHash, bytes32 rootsDigest, bytes32 domainSeparator)`:

- `domainSeparator` must equal the registry's (else `InvalidProof`);
- `startHash` is the `prev_hash` of the first proved batch and must equal `lastCheckpointBatchHash`;
- `startIntegrityRoot` is the `prev_root` of the first proved batch, the stored root of the start batch;
- `endHash` is the hash of the last proved batch;
- `rootsDigest` is `sha256(integrityRoot_{start+1} || ... || integrityRoot_end)`, the stored roots of every batch in the range, 32 bytes each, in batch number order (SHA-256 precompile). It binds every stored root of the range, the end root included.

It requires:

- `startHash == lastCheckpointBatchHash` and the start batch at or below `highestFinalizedBatchNumber` (else `ChainBroken`);
- `endHash` a committed batch with a higher batch number than the start (else `InvalidInput`);
- end number minus start number at most `maxCheckpointBatches` (else `CheckpointRangeTooLong`);
- `startIntegrityRoot` equal to the stored start root and `rootsDigest` equal to the digest of the stored roots (else `InvalidProof`);
- a `batchHashByNumber` entry for every batch in the range, and no already finalized batch above `highestFinalizedBatchNumber` (else `ChainBroken`).

It then finalizes every batch from `highestFinalizedBatchNumber + 1` to the end batch, in order, through the same path as `finalizeBatch` (fee dispatch included). Batches already finalized are skipped. A challenged batch in the range has its challenge cleared and its bond credited to the sequencer (`ChallengeResolved(n, true, bond)`), as `resolveChallenge` does when the sequencer was correct; a batch whose stored root is not the proved root makes the digest differ, so the checkpoint reverts and `resolveChallenge` decides. A rejected batch in the range makes the checkpoint revert (`BatchIsRejected`). It is blocked while paused. The loop walks `batchHashByNumber`, which `commitBatch` writes and the upgrade backfills for the batches after the last phase A checkpoint.

Events a verifier reads for the checkpoint chain (protocol V4 spec 11.2, continuity check):

| Event | When | Meaning |
| --- | --- | --- |
| `CheckpointStateRewritten` | owner `setCheckpointState` | The checkpoint chain was rewritten; the verifier accepts exactly one, the V4 cutover. `reinitializeCheckpoints` never emits it. |
| `CheckpointRecorded(start, end, ...)` | phase A `recordCheckpoint`, before the upgrade | A phase A checkpoint link. No longer emitted. |
| `FinalizingCheckpointsStarted(start, number)` | once, in `reinitializeCheckpoints` | The phase C start: `start` is `lastCheckpointBatchHash`, the end of the last phase A checkpoint (or the cutover batch). |
| `CheckpointFinalized(start, end, number, proofHash, dataUri)` | every `finalizeCheckpoint` | A finalizing checkpoint link from `start` to `end`. |

Gas (Foundry, `--isolate`, real FeeDispatcher, Vault and Staking, mock verifier): about 108,500 gas per batch in the range, plus about 356,000 fixed; the real SP1 Groth16 verifier adds its own cost. Keep `maxCheckpointBatches` so a full range fits well below the chain's block gas limit.
- `FeeDispatcher` retains undistributed shares and failed recipient transfers instead of reverting the entire distribution.
- `Ledger` pushes the dispatcher share and sends the remainder directly to treasury. Fee records are keyed by unique `refId`.
- `Staking` keeps principal, scheduled rewards, and parked rewards reserved. It exposes no owner withdrawal path. New stakes are blocked while paused, but exits remain available.
- `Vault` accepts public org deposits, but native float deposits require `FLOAT_DEPOSITOR_ROLE`.
- `BridgedNFTs` blocks holder transfers until sovereignty is granted or force-claimed. A pending force request also blocks sequencer transfer/burn.

## Upgrade Operations

Direct upgrade scripts currently exist for `BatchRegistry`, `FeeDispatcher`, and `BridgedNFTs`. `DeployLedgerImpl` deploys a Ledger implementation for an out-of-band multisig upgrade.

Every direct upgrade script requires `DEPLOYER_ADDRESS` to be the current proxy owner. Always review storage-layout compatibility before upgrading to a changed implementation.

The BatchRegistry checkpoint upgrade (`reinitializeCheckpoints`) only simulates through Make; see [DEPLOYMENT.md](DEPLOYMENT.md#batchregistry-checkpoint-upgrade). `test/legacy/BatchRegistryV1.sol` is the implementation before it, used by the upgrade tests.
