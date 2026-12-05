# Staked governance localnet harness: results

Fast run, 2026-12-05T14:21:52.000Z → 2026-12-05T14:24:51.225Z: **3.0 min end to end** (localnet start and publish included). 15 delegates, 800 stakers, concurrency 100, burst 200, 10 s epochs. **21/21 checks passed.** 1738 successful transactions.

Packages: armature_staking `0x3b0e43c5f5d52cd3a1dfcb7f941b1ef0770a88bce7c4aea8f8542ccaf6baba45`, armature_framework `0x8719eae875d6a901d10e31b9e0e1bc0b6c3c78ffd68d3d2c53612cb5229a7c0c` (the harness branch, which adds `ou::create_configured`), gov_coin `0x8038da422a73e7b7e7a9565d10e9b9e94b2cc1c6407f6d80cf6dc992690f02f2`. Staked OU `0xa1342e0db2cacbdf061157482eba9442f2b57ae77905b2250f09c5fcedab268f`: min_quorum 100,000 GOV, min_vote_power 1,000 GOV, min_propose_bps 200 (2%), one designated executor; CharterUpdate overridden to early pass, no delay, 1-hour expiry; UpdateFreezeConfig to no early pass, no delay, 1-hour expiry. Second staked OU on the same coin `0x7b8b9b5fc154da440bebf94297263a0ccab3992bf43135a8239413103f7eeb81`.

## Phases

| Phase | Wall time |
| --- | --- |
| publish | 5 s |
| create OUs | 5 s |
| fund | 22 s |
| mint | 24 s |
| register delegates | 6 s |
| stake | 18 s |
| mixed operations | 10 s |
| age | 20 s |
| invariants | 0 s |
| proposals | 40 s |
| teardown | 24 s |

## Checks

| Check | Result | Detail |
| --- | --- | --- |
| every Stake object matches the harness record | pass | 770 stakes, 0 mismatched |
| each Delegate.power equals the sum of stakes pointing at it | pass | 15 delegates, 0 off |
| TotalStake.power equals the sum of all stakes in the scope | pass | 5874526000000 vs 5874526000000 |
| OU 2's TotalStake holds only OU 2's stake | pass | 5000000000 |
| delegate histories stay within 19 checkpoints | pass | max 3 |
| power_at / total_at follow the snapshot rule (lowest of the 3 prior epoch ends) | pass | 192 reads, snapshots 0..11, stake changes in epochs 6..8 |
| total_at >= sum of power_at at every snapshot | pass |  |
| proposal records the total stake at its snapshot | pass | 5874526000000 vs 5874526000000 at epoch 11 |
| stake added after the snapshot does not change the vote weight | pass | vote weight 40896000000, snapshot weight 40896000000, live power 90896000000 |
| vote burst: tally equals the sum of snapshot weights | pass | yes 5825171000000/5825171000000, no 48855000000/48855000000 |
| a type without early pass stays Active past quorum and threshold | pass | Active |
| early pass: the deciding vote passes and executes in one PTB | pass | 3 votes, YES 3579247 of 5924526 GOV (60.41%) |
| every staker got back exactly what they staked | pass | 800 stakers, 0 wrong |
| all delegate powers and both totals return to zero | pass | 0 nonzero delegates, totals 0 / 0 |

## Negative checks

| Attempt | Expected | Aborted with | Result |
| --- | --- | --- | --- |
| double vote | EAlreadyVoted | proposal::EAlreadyVoted (5) | pass |
| delegate below min_vote_power votes | EBelowMinVotePower | proposal::EBelowMinVotePower (25) | pass |
| delegate from OU 2's scope votes on OU 1 | EWrongScope | staked_voting::EWrongScope (8) | pass |
| stake with a scope-2 delegate and the scope-1 total | EScopeMismatch | staking::EScopeMismatch (1) | pass |
| submit below min_propose_bps | EBelowMinProposeShare | staked_voting::EBelowMinProposeShare (11) | pass |
| finalize before the deadline | EVotingNotEnded | proposal::EVotingNotEnded (26) | pass |
| delete a winning proposal before its deadline | ENotExpired | proposal::ENotExpired (10) | pass |

## Throughput and contention

Every stake, top-up and unstake writes the OU's `TotalStake`; the burst also writes one `Delegate`; the vote burst writes one `Proposal`. Latency is submit to effects per transaction, retries included.

| Batch | Txs | Concurrency | Wall | Tx/s | p50 | p95 | Max | Retries | Failures |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| stake: spread over delegates 0-14 | 600 | 100 | 15.1 s | 39.6 | 2326 ms | 3472 ms | 3547 ms | 0 | 0 |
| stake: burst at delegate 0 | 200 | 200 | 2.8 s | 70.7 | 2674 ms | 2799 ms | 2811 ms | 0 | 0 |
| add_stake | 40 | 100 | 2.2 s | 17.9 | 2206 ms | 2228 ms | 2229 ms | 0 | 0 |
| redelegate | 40 | 100 | 2.2 s | 17.9 | 2192 ms | 2222 ms | 2223 ms | 0 | 0 |
| unstake (mid-run) | 30 | 100 | 2.2 s | 13.5 | 2186 ms | 2208 ms | 2208 ms | 0 | 0 |
| vote burst on one proposal | 13 | 13 | 2.3 s | 5.7 | 2257 ms | 2270 ms | 2270 ms | 0 | 0 |
| unstake (everyone) | 770 | 100 | 22.2 s | 34.7 | 2327 ms | 5126 ms | 5279 ms | 41 | 0 |

## Gas per operation

From `effects.gasUsed`, in SUI at localnet's reference gas price. **Net** = computation + storage − rebate: what the sender is out after the transaction. **Non-refundable** is `nonRefundableStorageFee`: the part of the storage rebate the network keeps when objects are rewritten or deleted (about 1% of their storage cost); nobody ever gets it back. A negative net means the transaction freed more storage than it used.

| Operation | n | Computation p50 | Storage p50 | Rebate p50 | Non-refundable p50 | Net p50 | Net p95 | Net total | Non-refundable total |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| fund (100 recipients/PTB) | 9 | 0.0010 | 0.0998 | 0.0010 | 0.0000 | 0.0998 | 0.0998 | 0.8153 | 0.0001 |
| mint (100 recipients/PTB) | 9 | 0.0151 | 0.1334 | 0.0026 | 0.0000 | 0.1458 | 0.1458 | 1.2251 | 0.0002 |
| create_ou + init_scope | 2 | 0.0020 | 0.0910 | 0.0023 | 0.0000 | 0.0907 | 0.0907 | 0.1749 | 0.0000 |
| register_delegate | 16 | 0.0010 | 0.0086 | 0.0023 | 0.0000 | 0.0073 | 0.0073 | 0.1163 | 0.0004 |
| stake | 801 | 0.0010 | 0.0075 | 0.0068 | 0.0001 | 0.0017 | 0.0017 | 1.3414 | 0.0553 |
| add_stake | 41 | 0.0010 | 0.0078 | 0.0090 | 0.0001 | -0.0002 | -0.0001 | -0.0073 | 0.0037 |
| redelegate | 40 | 0.0010 | 0.0080 | 0.0079 | 0.0001 | 0.0011 | 0.0011 | 0.0433 | 0.0032 |
| unstake | 801 | 0.0010 | 0.0078 | 0.0083 | 0.0001 | 0.0005 | 0.0006 | 0.3920 | 0.0663 |
| submit_proposal | 2 | 0.0015 | 0.0060 | 0.0025 | 0.0000 | 0.0050 | 0.0050 | 0.0099 | 0.0001 |
| vote | 16 | 0.0015 | 0.0085 | 0.0060 | 0.0001 | 0.0041 | 0.0041 | 0.0648 | 0.0010 |
| early pass: vote + ticket_from_vote + execute (one PTB) | 1 | 0.0015 | 0.0069 | 0.0077 | 0.0001 | 0.0008 | 0.0008 | 0.0008 | 0.0001 |
| publish armature_staking | 1 | 0.0010 | 0.0420 | 0.0010 | 0.0000 | 0.0420 | 0.0420 | 0.0420 | 0.0000 |
| publish armature_framework | 1 | 0.0072 | 0.7297 | 0.0010 | 0.0000 | 0.7359 | 0.7359 | 0.7359 | 0.0000 |
| publish gov_coin | 1 | 0.0010 | 0.0126 | 0.0010 | 0.0000 | 0.0126 | 0.0126 | 0.0126 | 0.0000 |

Failed (negative-check) transactions pay computation only: 7 of them, 0.0102 SUI in total.

## Per-staker lifetime cost (stake through unstake)

Each staker's own transactions summed: stake, any add_stake or redelegate, and unstake. 800 stakers completed the full cycle. The `Stake` object's storage is refunded on unstake (less the non-refundable fee), so **net** is what holding a stake cost them for good. It does not include their share of the gas-funding transfer (0.0010 SUI per address, paid by the deployer).

| Staker path | Stakers | Computation p50 | Storage p50 | Rebate p50 | Non-refundable p50 | Net p50 | Net p95 | Net max |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| stake → unstake | 719 | 0.0020 | 0.0153 | 0.0151 | 0.0002 | 0.0022 | 0.0023 | 0.0026 |
| stake → add_stake → unstake | 41 | 0.0030 | 0.0226 | 0.0236 | 0.0002 | 0.0019 | 0.0022 | 0.0023 |
| stake → redelegate → unstake | 40 | 0.0030 | 0.0230 | 0.0228 | 0.0002 | 0.0032 | 0.0034 | 0.0034 |
| **all stakers** | 800 | 0.0020 | 0.0153 | 0.0151 | 0.0002 | 0.0022 | 0.0032 | 0.0034 |

Raw per-transaction rows (op, staker index, digest, epoch, latency, retries, all four gas fields and net) are in `.work/txlog.jsonl`, which is not committed.
## Restart test

A second fresh run was killed with SIGKILL six seconds into the stake phase: 101 of 800 stakes had been saved to `.work/state.json`. The rerun, without `--reset`, reconciled 199 further stakes that had landed on chain but were not saved (from the stakers' owned `Stake` objects and the epoch of the transaction that created each one), staked only the rest, and passed all 21 checks, including the snapshot rule over the reconciled history. It finished in 110 s after the restart.

## Earlier slow run: what went wrong, and what it was not

The first version of this harness ran the 1-hour deadline path by default on a localnet with 5-minute epochs. On that run:

- **The machine slept on battery.** Log timestamps jump 06:18 → 07:49 → 10:36 between iterations of a 60 s wait, and `pmset -g log` shows repeated sleep/wake. The localnet clock (advanced by consensus commits) stalled with it, then caught up in a burst after waking. The harness now runs under `caffeinate`, and the deadline phase refuses to go on if the clock has jumped past most of the execution window.
- **The `proposal::reclaim_receipt` abort 29 (`ENoReceipt`) at ~10:36 was a harness bug, not a contract bug.** The retry wrapper re-sent a reclaim whose first attempt had landed while the RPC call threw. 10 reclaims are on chain but only 9 were recorded, and the re-send found no receipt. The executor now computes the transaction digest before submitting, and after an error it looks that digest up before re-sending anything.
- **"delete a winning proposal before its execution window closes: no abort" at 13:31:58 was the clock, not the framework.** The replacement proposal had been stamped 10:40 on the lagging chain clock. The delete landed at 13:31 chain time, past the window's close at 12:40 (deadline 11:40 + 1 h), so `delete_expired_proposal` was right to delete it. Reproduced deterministically in Move with the same config (1-hour expiry, no delay, YES 600 / NO 100): refused 1 ms after the deadline and 1 ms before the window closes, deleted at the window's close and at the observed 171.9 min (`harness_winning_*` tests in `staked_voting_tests.move`). The fast run also checks the refusal on chain before the deadline. No framework change needed.
