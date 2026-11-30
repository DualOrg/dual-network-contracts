# Deployment Guide

## Network Variables

The Makefile does not contain a network or explorer URL.

| Variable | Used for |
| --- | --- |
| `RPC_URL` | Every dry-run, broadcast, verification, and read-only utility. |
| `PRIVATE_KEY` | Broadcast and verification targets. |
| `CHAIN_ID` | Optional explicit chain ID passed to Forge. |
| `VERIFIER` | Forge verifier name; defaults to `blockscout`. |
| `VERIFIER_URL` | Verification endpoint; required by `make verify-*`. |
| `ETHERSCAN_API_KEY` | Optional verifier API key. |
| `FORGE_SCRIPT_FLAGS` | Optional extra Forge script flags, such as `--legacy`. |
| `BROADCAST_FLAGS` | Broadcast flags; defaults to `--broadcast`. |

Copy `.env.example` to `.env`, uncomment the variables you need, and set their values.

## Script Matrix

| Script key / command | Required contract variables | Optional contract variables |
| --- | --- | --- |
| `all` | `ZK_VERIFIER_ADDRESS`, `FRAUD_PROOF_VKEY`, `CHECKPOINT_VKEY`, `STAKING_BPS`, `TREASURY_BPS`, `NFT_BASE_URI` | Shared identities, challenge config, rewards duration, treasury. |
| `core` | `STAKING_BPS`, `TREASURY_BPS` | Shared identities, rewards duration, treasury. |
| `vault` | None | `DEPLOYER_ADDRESS`, `OWNER_ADDRESS`. |
| `fee-dispatcher` | None | `OWNER_ADDRESS`, `VAULT_ADDRESS`, `BATCH_REGISTRY_ADDRESS`, `LEDGER_ADDRESS`. |
| `staking` | `FEE_DISPATCHER_ADDRESS` | `OWNER_ADDRESS`, `REWARDS_DURATION`. |
| `ledger` | `LEDGER_SENDER_ADDRESS`, `TREASURY_ADDRESS` | `OWNER_ADDRESS`, `FEE_DISPATCHER_ADDRESS`. |
| `batch-registry` | `ZK_VERIFIER_ADDRESS`, `FRAUD_PROOF_VKEY`, `CHECKPOINT_VKEY` | `OWNER_ADDRESS`, `SEQUENCER_ADDRESS`, challenge config. |
| `bridged-nfts` | `NFT_BASE_URI` | `OWNER_ADDRESS`, `SEQUENCER_NFT_ADDRESS`. |
| `ledger-impl` | None | `LEDGER_PROXY_ADDRESS` for pre-upgrade state logging. |

Shared identity defaults use `DEPLOYER_ADDRESS`, which itself defaults to the Forge sender.

`DeployAll` and `DeployCore` wire contracts through `onlyOwner` calls, so their `OWNER_ADDRESS` must equal `DEPLOYER_ADDRESS`. `STAKING_BPS` must be non-zero, and the staking plus treasury shares cannot exceed 10,000.

Single-contract scripts that automatically wire an existing contract also enforce ownership:

- `DeployFeeDispatcher` requires the deployer to own `VAULT_ADDRESS` when provided.
- `DeployLedger` requires the deployer to own `FEE_DISPATCHER_ADDRESS` when provided.

## Make Targets

For each deployment key in `make help`:

```shell
make dry-run-<key>
make deploy-<key>
make verify-<key>
```

Examples:

```shell
make dry-run-all
make deploy-vault
make verify-bridged-nfts
make deploy-ledger-impl
```

Verification targets broadcast and verify in one command. Set `VERIFIER_URL`; add `ETHERSCAN_API_KEY` only when the verifier requires it.

## Upgrades

| Target name | Required proxy variable |
| --- | --- |
| `upgrade-batch-registry` | `BATCH_REGISTRY_PROXY_ADDRESS` |
| `upgrade-fee-dispatcher` | `FEE_DISPATCHER_PROXY_ADDRESS` |
| `upgrade-bridged-nfts` | `BRIDGED_NFTS_PROXY_ADDRESS` |

Each has `dry-run-` and `verify-` variants. The broadcasting deployer must be the proxy owner. `upgrade-batch-registry` and `verify-upgrade-batch-registry` refuse to run: the BatchRegistry checkpoint upgrade only simulates (below).

A fresh BatchRegistry from the standalone `DeployBatchRegistry` script must get one owner call after deployment: `reinitializeCheckpoints([], minChallengeBond, maxCheckpointBatches, domainName)`. Until then `minChallengeBond` and `maxCheckpointBatches` are `0` and `domainSeparator` is zero: `setChallengeConfig` accepts any bond, every `finalizeCheckpoint` reverts, and every proof is refused. `DeployAll` makes the call itself, with `MIN_CHALLENGE_BOND` (default: the challenge bond), `MAX_CHECKPOINT_BATCHES` (default `100`) and `DOMAIN_NAME` (required: `SmartToken Network` or `SmartToken Sandbox`).

### BatchRegistry checkpoint upgrade

The upgrade replaces the constant `MIN_CHALLENGE_BOND` with an owner-set floor, adds `finalizeCheckpoint` and makes `recordCheckpoint` revert. `reinitializeCheckpoints` (`reinitializer(2)`) sets the floor, the checkpoint bound and the EIP-712 domain separator ([CONTRACTS.md](CONTRACTS.md#batchregistry-domain-separator)), backfills `batchHashByNumber` for every batch after the last checkpoint, and emits `FinalizingCheckpointsStarted(lastCheckpointBatchHash, lastCheckpointBatchNumber)`. The verifier reads the registry log from the cutover block and accepts the one `CheckpointStateRewritten` only before that start event; `reinitializer(2)` cannot run again.

Before either path, check that the proxy's `_initialized` version (the low 8 bytes of the OpenZeppelin `Initializable` slot) is below 2, read-only:

```shell
cast storage "$BATCH_REGISTRY_PROXY_ADDRESS" 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00 --rpc-url "$RPC_URL" | cast to-dec   # 1
```

#### The cutover path: split

The protocol V4 cutover (smarttoken `services/proofs/docs/operations.md`, "Cutover to protocol V4", steps 5 and 9; protocol V4 spec 12.1) upgrades in two parts. The V4 sequencer does not start, and so does not anchor the genesis batch `N`, while `maxCheckpointBatches()` is below its `checkpoints.max_batches`; `setCheckpointState(hash(N), batchNumber(N))` needs `N` anchored; and `reinitializeCheckpoints` must follow it.

1. Cutover step 5, after the V3 drain (`highestFinalizedBatchNumber() == batchCount()`), owner: deploy the implementation (`src/BatchRegistry.sol:BatchRegistry`), compare its storage layout with `forge inspect BatchRegistry storageLayout`, then `upgradeToAndCall(implementation, "")` with no init data (no initializer runs), `setMaxCheckpointBatches(m)`, `setChallengeConfig(window, bond)`, `setChallengeResolutionWindow(w)`, `setVKeys(fraudKey, checkpointKey)` and `setGenesisRoot(G)`. From here `commitBatch` takes only a version 4 commitment preimage, so no V3 batch can be anchored: the drain must be complete. The genesis batch `N` is the first commit after the upgrade; its predecessor is a pre-upgrade batch, so its `prev_root` must equal `genesisRoot`, not the V3 root ([CONTRACTS.md](CONTRACTS.md#batchregistry-batches-and-challenges)). `setGenesisRoot(G)` must run before the sequencer anchors `N` (until then the commit reverts `GenesisRootNotSet`). The cutover sends these calls before the owner moves behind the timelock (below), so they take effect at once and no Safe can cancel a wrong `G`: publish the genesis file and recompute `G` from it with `genesis-check` (protocol V4 spec 12.4) before the call. It is callable once, so a wrong `G` needs an upgrade.
2. Cutover step 9, once `N` is anchored, owner, in one pause window: `pause()`, `setCheckpointState(hash(N), batchNumber(N))`, `reinitializeCheckpoints(batchHashes, minChallengeBond, m, domainName)`, `unpause()`. `batchHashes` holds the batches anchored after `N`, normally none (`[]`); `minChallengeBond` must not be above `bond`; `domainName` is `SmartToken Network` (production) or `SmartToken Sandbox`.

Between the two parts the registry is safe: `commitBatch` writes `batchHashByNumber` for every new batch, the drain left no batch to finalize before `N`, `recordCheckpoint` reverts, and every proof path refuses (`InvalidProof`: `domainSeparator` is zero until part 2; and a `finalizeCheckpoint` from the phase A start would also revert with `ChainBroken`, the batches anchored before the upgrade have no `batchHashByNumber` entry). A challenge of `N` opened before part 2 cannot be answered until part 2 runs, so part 2 must follow within `challengeResolutionWindow`. `minChallengeBond` is `0` until part 2, so `setChallengeConfig` checks no floor there. `test_SplitUpgrade_CutoverOrder` (`test/BatchRegistryCheckpoint.t.sol`) runs this path.

#### The atomic path

`script/UpgradeBatchRegistry.s.sol` runs `reinitializeCheckpoints` atomically in `upgradeToAndCall` and needs the hash of every batch after the last checkpoint. It is not the cutover path. Run it only on a registry whose `setCheckpointState(hash(N), batchNumber(N))` (protocol V4 spec 12.1 step 6) already ran. The first finalizing checkpoint starts at `lastCheckpointBatchHash()`, so it also proves the batches that the window finalized since the last phase A checkpoint.

1. `pause()` the registry (owner). This stops commits, challenges and window finalization while the state is read.
2. Optional, when `batchCount() - lastCheckpointBatchNumber()` is above about 1,000: first record one phase A checkpoint with the old checkpoint program (`recordCheckpoint`, not blocked by the pause) from `lastCheckpointBatchHash()` to the hash of batch `highestFinalizedBatchNumber()`. Prove it on the phase A/B prover image, before the smarttoken phase C release: the phase C prover no longer has that program. It is the checkpoint ELF with SHA-256 `23f77e6d81b5fcb1d78e0088e1cd7a6534769e159100be5b62c871da8295c381` and verifying key `0x00e165bcb2001a8c756bc866a11ba4eefed05c7e27b740446e109dd09a93c306`, which must still be the registry's `checkpointVKey()` at this step. The upgrade transaction writes one backfill entry (about 25,000 gas) per batch after the last checkpoint, so about 1,000 entries fit under a 32M block gas limit (the Nitro default, not checked on chain 6300).
3. Collect the batch hashes read-only. With `L = lastCheckpointBatchNumber()`, `C = batchCount()` and `FROM_BLOCK` at or before the anchoring of batch `L + 1`:

   ```shell
   SIG='BatchAnchored(uint256 indexed,bytes32 indexed,bytes32 indexed,bytes32,bytes32,bytes32,string,uint256,bool)'
   for n in $(seq $((L + 1)) "$C"); do
     cast logs --rpc-url "$RPC_URL" --address "$BATCH_REGISTRY_PROXY_ADDRESS" --from-block "$FROM_BLOCK" \
       --json "$SIG" "$(cast to-uint256 "$n")" | jq -r '.[0].topics[2]'
   done | paste -sd, -
   ```

   The result is `PENDING_BATCH_HASHES` (empty when `L == C`). `getBatchInfo(hash).batchNumber` must equal `n` for each one; the initializer refuses the list otherwise.
4. Simulate:

   ```shell
   BATCH_REGISTRY_PROXY_ADDRESS=0x... DEPLOYER_ADDRESS=<owner> PENDING_BATCH_HASHES=0x...,0x... \
   MIN_CHALLENGE_BOND=<wei> MAX_CHECKPOINT_BATCHES=100 DOMAIN_NAME="SmartToken Network" make dry-run-upgrade-batch-registry
   ```

   The script logs the `data` argument of `upgradeToAndCall`. Read the simulated gas of `upgradeToAndCall` before sending; it must stay well below the block gas limit.
5. Deploy the implementation (`src/BatchRegistry.sol:BatchRegistry`), compare its storage layout with `forge inspect BatchRegistry storageLayout`, and send `upgradeToAndCall(implementation, data)` from the owner.
6. Check `minChallengeBond()`, `maxCheckpointBatches()`, `batchHashByNumber(n)` for each pending batch, and the `FinalizingCheckpointsStarted` event: its start hash equals `lastCheckpointBatchHash()`.
7. Lower the bond to its new value with `setChallengeConfig(window, bond)` (bond at or above the floor). Register the finalizing checkpoint program key with `setVKeys` before the first `finalizeCheckpoint`.
8. `unpause()`.

### BatchRegistry owner: timelock and Safe

The production owner of the BatchRegistry is an OpenZeppelin `TimelockController` with a minimum delay of 48 hours. The Safe multisig is its only proposer, canceller and executor; it has no admin, so its roles change only through its own delayed operations. Every owner call (upgrade, `setBatchState`, `setCheckpointState`, `setVKeys`, `setSequencer`, `setChallengeConfig`, `setChallengeResolutionWindow`, `setGenesisRoot`, `unpause`, `emergencyWithdraw`, ...) is scheduled by the Safe and executed after the delay, so anyone can see it coming. Pausing stays instant: the Safe is the registry's `pauser`, which may call `pause()` and nothing else. `unpause()` goes through the timelock. Paused time does not cost anyone: after `unpause` every pending batch's window runs again in full and an open challenge cannot expire for one `MIN_CHALLENGE_RESOLUTION_WINDOW`.

`script/TransferBatchRegistryToTimelock.s.sol` (simulate only; the owner sends the transactions) deploys the timelock (`TIMELOCK_DELAY`, default 48 hours; `SAFE_ADDRESS`), sets the Safe as pauser and starts the `Ownable2Step` transfer to the timelock:

```shell
BATCH_REGISTRY_PROXY_ADDRESS=0x... SAFE_ADDRESS=0x... DEPLOYER_ADDRESS=<owner> \
  forge script script/TransferBatchRegistryToTimelock.s.sol --rpc-url "$RPC_URL"
```

The transfer completes when the Safe schedules `acceptOwnership()` on the registry through the timelock (`schedule(registry, 0, 0x79ba5097, 0, salt, delay)`) and executes it after the delay. Until then the old owner stays the owner. Run the cutover upgrade steps before the transfer, or plan each of them 48 hours ahead; the protocol V4 cutover makes the transfer after its window (protocol V4 spec 12.1 step 8), so its owner calls do not wait. Recovery from a rejected batch ([CONTRACTS.md](CONTRACTS.md#batchregistry-batches-and-challenges)) is such an owner action. `test/BatchRegistryTimelock.t.sol` runs the script and checks that an owner call works only through the timelock and only after the delay.

For a multisig-controlled Ledger, deploy a new implementation with `make deploy-ledger-impl`, review its address and bytecode, then execute `upgradeToAndCall(newImplementation, "")` from the multisig.

## Operational Utilities

Grant Ledger sender access:

```shell
LEDGER_ADDRESS=0x... GRANTEE_ADDRESS=0x... make dry-run-grant-sender-role
LEDGER_ADDRESS=0x... GRANTEE_ADDRESS=0x... make grant-sender-role
```

The deployer must own the Ledger. The script calls the contract's `grantSenderRole` owner wrapper.

Read Staking state:

```shell
STAKING_ADDRESS=0x... make staking-info
```

## Post-Deployment Checks

For a complete deployment, verify:

1. Every proxy owner is the intended operational owner.
2. `Vault.feeDispatcher()` equals the FeeDispatcher proxy.
3. `FeeDispatcher.vault()`, `batchRegistry()`, and `ledger()` point to the expected proxies.
4. `BatchRegistry.feeDispatcher()` equals the FeeDispatcher proxy.
5. `Staking.feeDispatcher()` equals the FeeDispatcher proxy.
6. FeeDispatcher recipients and total basis points match the approved allocation.
7. Ledger treasury, dispatcher split, and `SENDER_ROLE` assignments are correct.
8. BatchRegistry verifier, vkeys, sequencer, challenge window, challenge bond, `minChallengeBond`, `maxCheckpointBatches`, `challengeResolutionWindow`, `pauser`, `domainSeparator` (the EIP-712 value for the network name and the proxy address) and `genesisRoot` (equal to `G` recomputed from the genesis file) are correct, and its owner is the timelock (`owner()`, the timelock's `getMinDelay()` and the Safe's proposer and executor roles).
9. BridgedNFTs sequencer and base URI are correct.
