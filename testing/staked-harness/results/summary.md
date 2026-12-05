# Staked governance localnet harness: results

Fast run, 2026-12-05T15:19:49.813Z → 2026-12-05T15:22:54.631Z: **3.1 min end to end** (localnet start and publish included). 15 delegates, 800 stakers, concurrency 100, burst 200, 10 s epochs. **24/24 checks passed.** 1739 successful transactions.

Packages: armature_staking `0x684670ecfa1f2f782de9e5d087949fcdc9c795b22cb38da3d6768bf9728b7500`, armature_framework `0xbeee50ed469c2dbf24883072fc462f516b6bbc0f18e23b511907ac2fa3512f6a` (from `feat/staked-governance`), gov_coin `0xa68899e8bf6650c04fffdc0a210fa67dbe031fd0291dfef8e309eae7722ec247`. Staked OU `0xc3e0464819fd59bf5ed9aba5cc58a445e5efc5c9a5c8ac4f5382f886aad8139b`: min_quorum 100,000 GOV, min_vote_power 1,000 GOV, min_propose_bps 200 (2%), one designated executor; CharterUpdate overridden to early pass, no delay, 1-hour expiry; UpdateFreezeConfig to no early pass, no delay, 1-hour expiry. Second staked OU on the same coin `0x61954cc872b72afc36c668c0658df721024fa94b7ed1abdfb8c3241e9e29ae72`.

## Phases

| Phase | Wall time |
| --- | --- |
| publish | 5 s |
| create OUs | 7 s |
| fund | 22 s |
| mint | 26 s |
| register delegates | 4 s |
| stake | 18 s |
| mixed operations | 9 s |
| age | 25 s |
| invariants | 0 s |
| proposals | 39 s |
| teardown | 23 s |

## Checks

| Check | Result | Detail |
| --- | --- | --- |
| org: top OU is staked with its own ID as scope | pass | 0x3f843189f8cdc140264aebb590673d3b762d8d79b9028cf17840410e66e48c0a |
| org: Officers and Members SubOUs are Board and controlled | pass | 2 Board, 2 controlled |
| org: one capability vault each for top, officers and members | pass | 3 vaults |
| every Stake object matches the harness record | pass | 770 stakes, 0 mismatched |
| each Delegate.power equals the sum of stakes pointing at it | pass | 15 delegates, 0 off |
| TotalStake.power equals the sum of all stakes in the scope | pass | 5874526000000 vs 5874526000000 |
| OU 2's TotalStake holds only OU 2's stake | pass | 5000000000 |
| delegate histories stay within 19 checkpoints | pass | max 4 |
| power_at / total_at follow the snapshot rule (lowest of the 3 prior epoch ends) | pass | 208 reads, snapshots 0..12, stake changes in epochs 6..9 |
| total_at >= sum of power_at at every snapshot | pass |  |
| proposal records the total stake at its snapshot | pass | 5874526000000 vs 5874526000000 at epoch 12 |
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
| stake: spread over delegates 0-14 | 600 | 100 | 15.6 s | 38.5 | 2332 ms | 3216 ms | 3245 ms | 0 | 0 |
| stake: burst at delegate 0 | 200 | 200 | 2.7 s | 75.4 | 2427 ms | 2573 ms | 2599 ms | 0 | 0 |
| add_stake | 40 | 100 | 2.2 s | 18 | 2187 ms | 2215 ms | 2217 ms | 0 | 0 |
| redelegate | 40 | 100 | 2.2 s | 17.9 | 2194 ms | 2221 ms | 2221 ms | 0 | 0 |
| unstake (mid-run) | 30 | 100 | 2.9 s | 10.4 | 2859 ms | 2873 ms | 2874 ms | 0 | 0 |
| vote burst on one proposal | 13 | 13 | 3.4 s | 3.8 | 3375 ms | 3379 ms | 3379 ms | 0 | 0 |
| unstake (everyone) | 770 | 100 | 20.5 s | 37.7 | 2324 ms | 3536 ms | 3600 ms | 0 | 0 |

## Gas per operation

From `effects.gasUsed`, in SUI at localnet's reference gas price. **Net** = computation + storage − rebate: what the sender is out after the transaction. **Non-refundable** is `nonRefundableStorageFee`: the part of the storage rebate the network keeps when objects are rewritten or deleted (about 1% of their storage cost); nobody ever gets it back. A negative net means the transaction freed more storage than it used.

| Operation | n | Computation p50 | Storage p50 | Rebate p50 | Non-refundable p50 | Net p50 | Net p95 | Net total | Non-refundable total |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| fund (100 recipients/PTB) | 9 | 0.0010 | 0.0998 | 0.0010 | 0.0000 | 0.0998 | 0.0998 | 0.8153 | 0.0001 |
| mint (100 recipients/PTB) | 9 | 0.0151 | 0.1334 | 0.0026 | 0.0000 | 0.1458 | 0.1458 | 1.2251 | 0.0002 |
| create_ou + init_scope | 2 | 0.0020 | 0.0910 | 0.0023 | 0.0000 | 0.0907 | 0.0907 | 0.1749 | 0.0000 |
| register_delegate | 16 | 0.0010 | 0.0086 | 0.0023 | 0.0000 | 0.0073 | 0.0073 | 0.1163 | 0.0004 |
| stake | 801 | 0.0010 | 0.0075 | 0.0068 | 0.0001 | 0.0017 | 0.0018 | 1.3433 | 0.0558 |
| add_stake | 41 | 0.0010 | 0.0078 | 0.0090 | 0.0001 | -0.0002 | -0.0002 | -0.0086 | 0.0037 |
| redelegate | 40 | 0.0010 | 0.0080 | 0.0079 | 0.0001 | 0.0011 | 0.0011 | 0.0432 | 0.0032 |
| unstake | 801 | 0.0010 | 0.0078 | 0.0083 | 0.0001 | 0.0005 | 0.0005 | 0.3930 | 0.0677 |
| submit_proposal | 2 | 0.0015 | 0.0060 | 0.0025 | 0.0000 | 0.0050 | 0.0050 | 0.0099 | 0.0001 |
| vote | 16 | 0.0015 | 0.0085 | 0.0060 | 0.0001 | 0.0041 | 0.0041 | 0.0650 | 0.0010 |
| early pass: vote + ticket_from_vote + execute (one PTB) | 1 | 0.0015 | 0.0069 | 0.0077 | 0.0001 | 0.0008 | 0.0008 | 0.0008 | 0.0001 |
| create_org (staked top + 2 Board SubOUs) + init_scope | 1 | 0.0179 | 0.2797 | 0.0023 | 0.0000 | 0.2953 | 0.2953 | 0.2953 | 0.0000 |
| publish armature_staking | 1 | 0.0010 | 0.0420 | 0.0010 | 0.0000 | 0.0420 | 0.0420 | 0.0420 | 0.0000 |
| publish armature_framework | 1 | 0.0072 | 0.7332 | 0.0010 | 0.0000 | 0.7394 | 0.7394 | 0.7394 | 0.0000 |
| publish gov_coin | 1 | 0.0010 | 0.0126 | 0.0010 | 0.0000 | 0.0126 | 0.0126 | 0.0126 | 0.0000 |

Failed (negative-check) transactions pay computation only: 7 of them, 0.0102 SUI in total.

## Per-staker lifetime cost (stake through unstake)

Each staker's own transactions summed: stake, any add_stake or redelegate, and unstake. 800 stakers completed the full cycle. The `Stake` object's storage is refunded on unstake (less the non-refundable fee), so **net** is what holding a stake cost them for good. It does not include their share of the gas-funding transfer (0.0010 SUI per address, paid by the deployer).

| Staker path | Stakers | Computation p50 | Storage p50 | Rebate p50 | Non-refundable p50 | Net p50 | Net p95 | Net max |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| stake → unstake | 719 | 0.0020 | 0.0155 | 0.0154 | 0.0002 | 0.0022 | 0.0023 | 0.0025 |
| stake → add_stake → unstake | 41 | 0.0030 | 0.0228 | 0.0239 | 0.0002 | 0.0019 | 0.0021 | 0.0022 |
| stake → redelegate → unstake | 40 | 0.0030 | 0.0233 | 0.0229 | 0.0002 | 0.0032 | 0.0034 | 0.0035 |
| **all stakers** | 800 | 0.0020 | 0.0155 | 0.0154 | 0.0002 | 0.0022 | 0.0032 | 0.0035 |

Raw per-transaction rows (op, staker index, digest, epoch, latency, retries, all four gas fields and net) are in `.work/txlog.jsonl`, which is not committed.
