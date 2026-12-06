# Staked governance

Staked is the second governance type for Armature OUs, alongside Board. An OU created with `governance::init_staked<T>` names one Sui coin type `T`. Holders lock `T` for that OU in a `Stake` they own and point it at one of the OU's delegates. Delegates propose and vote with the weight staked to them, fixed per proposal by an epoch snapshot. Everything after the vote (tickets, permission bits, borrow scope, handlers, cooldowns, the emergency freeze) is unchanged.

The design, its risks and the decisions behind it are in the [design doc](https://claude.ai/artifact/8DGHcbopXUkLSfAvpQbsqn). This page is the map of the code.

## Packages

| Package | Module | Role |
|---|---|---|
| `armature_staking` | `staking` | Stakes, delegates and per-scope totals. Knows nothing about OUs. Published first, audited, then made immutable (`sui::package::make_immutable`), so no upgrade key can touch the exit path. No version gate. |
| `armature_framework` | `staked_voting` | Submit, vote, finalize, execute and reclaim on a staked OU. The only framework module that reads from `armature_staking`. Version-gated like `board_voting`. |
| `armature_framework` | `governance`, `proposal`, `ou`, `composite`, `admin_ops`, `lifecycle_ops`, `external_execution` | `GovernanceConfig` is an enum (`Board` / `Staked`); `Proposal` carries a `Snapshot` (`Roster` / `Epoch`); staked defaults and floors; `SetStakedParams`; scope inheritance on SpawnOU; the 32% bypass floor. |

## Objects

| Object | Kind | One per | Holds |
|---|---|---|---|
| `staking::Stake<T>` | owned, `key` only | stake position | the locked tokens and its delegate's ID |
| `staking::Delegate<T>` | shared, derived from the registry by `DelegateKey<T> { scope, owner }` | address per coin per scope | scope, owner, live power, bounded per-epoch history |
| `staking::DelegateCap` | owned, `key` only (cannot be transferred) | delegate | the right to vote with one delegate's weight |
| `staking::TotalStake<T>` | shared, derived by `TotalStakeKey<T> { scope }` | coin per scope | live total, bounded per-epoch history |
| `staking::StakingRegistry` | shared, created once in `init` | package | the parent every total and delegate derives from |
| `GovernanceConfig::Staked` | field of the OU | OU | coin, scope, `min_quorum`, `min_vote_power`, `min_propose_bps`, executors (at most 16) |
| `VoteReceipt` | dynamic field on a staked `Proposal` | delegate per proposal | choice and weight (stops double voting) |

**Scope.** Every delegate and total belongs to a scope, an `ID` the staking package treats as an opaque key. A staked OU's scope is its own ID. A SpawnOU successor that is staked with the same coin inherits its predecessor's scope (`lifecycle_ops::execute_spawn_ou`), so stakes carry over with no restake. `InitStaked` has no scope field: no other path can give an OU an existing scope. Tokens count in one OU; a holder splits them to have weight in two.

## Creating a staked OU or org

| Constructor | Package | Creates |
|---|---|---|
| `org::create_configured(gov, name, uri, overrides)` | `armature_framework` | One OU, Board or Staked, with construction-time overrides. The only public way to give a staked OU non-default configs (for example `early_pass` or a 0 delay on an ordinary type) without a type-admin vote. |
| `org::create_org_configured(top_gov, officers, members, …, overrides ×3)` | `armature_framework` | A top OU governed by `top_gov` (Board or Staked) with a Board Officers SubOU and a Board Members SubOU, wired as a tribe: the top vault controls the Officers, the Officers' vault controls the Members. |
| `tribe_setup::create_org` / `create_org_configured` | `armature_proposals` | The same, with the controller types enabled on the top OU and the Officers. A staked top OU gets `staked_controller_type_inits` (10% turnout, 50% for unpause and cap moves, 80% approval, 1-day delay); the Officers keep the Board single-vote policy. |

`tribe::create_tribe*` and `tribe_setup::create_tribe*` are unchanged wrappers over these with a Board top OU. Overrides go through the same checks a vote would face, so the staked floors and expiry cap hold. A staked top OU takes its own ID as its scope; call `staking::init_scope` for it in the same PTB.

## Weights

A proposal created in epoch `E` counts each delegate's weight as it stood at the end of epoch `E-1` (`staking::power_at`), and the OU's total the same way (`staking::total_at`). `MIN_STAKE_EPOCHS = 1`, `MAX_VOTING_EPOCHS = 14`; the latter assumes ~1-day epochs (accepted by design). A past snapshot stops flash loans and stops one stake voting through two delegates. It is one epoch, not more, because a longer window is still read only at epoch ends: tokens held across each epoch change for minutes would count in full, so a longer window adds latency without adding holding cost. Rented votes are answered by turnout, the execution delay and the freeze, not by stake age. Stake added, moved or removed in `E` or later never affects that proposal; unstaking is instant. `total_snapshot_weight` is the OU's total stake at the snapshot, including delegates below `min_vote_power`.

## Flow

1. `staking::init_scope<T>(registry, ou_id)` once per OU (normally in the creation PTB).
2. Delegates call `staking::register_delegate<T>(registry, ou_id)`; holders `stake`, `add_stake`, `redelegate`, `unstake`.
3. `staked_voting::submit_proposal<P, T>` (or `submit_composite<T>`, or `admin_ops::propose_update_proposal_config_staked<T>`). The proposer's weight must reach the type's `propose_threshold`, `min_vote_power` and `min_propose_bps` of the total.
4. `staked_voting::vote<P, T>`. Final; no abstain.
5. Outcome at the deadline: `staked_voting::finalize` (anyone) marks a passing tally Passed with `passed_at_ms` = the deadline. Types with `early_pass` pass as soon as YES reaches `approval_threshold` of the whole total (and both quorums are met), and can execute in the same PTB.
6. `staked_voting::ticket_from_vote<P, T>` (a delegate at or above `propose_threshold` and `min_vote_power` for the current epoch) or `ticket_from_vote_by_executor<P>` (a listed executor). `_readonly` variants for types with no cooldown.
7. Optional: `staked_voting::reclaim_receipt` after the deadline returns a receipt's storage deposit.

## Rules on a staked OU

- Passing: votes cast ≥ `quorum` of the total and ≥ `min_quorum`, YES ≥ `approval_threshold` of votes cast.
- Type-admin types (`EnableProposalType`, `EnableBypassType`, `UpdateProposalConfig`, `SetStakedParams`) and `SpawnOU`: quorum ≥ 40% (`ou::staked_admin_turnout_bps`), threshold ≥ 80%, execution delay ≥ 2 days, no early pass. `EnableBypassType` re-checks 32% of total stake at execution.
- Every config's `expiry_ms` ≤ 13 days.
- Roster types (`SetBoard`, `AddMember`, `RemoveMember`, `BatchAddMembers`, `BatchRemoveMembers`) cannot be enabled; `SetStakedParams` cannot be enabled on a Board OU.
- Board entry points (`board_voting`, `composite::submit_composite`, `admin_ops::propose_update_proposal_config`, `encrypted_entry`, the roster mutators) abort with `governance::ENotBoardGovernance`.
- Staked SubOUs are refused (`ou::EStakedSubOU`).
- Defaults: the Board defaults without the roster types, plus `SetStakedParams`; `SpawnOU` and `TransferAssets` are not seeded. Type-admin types at the rule above; all other types quorum 10%, threshold 50% (80% for a high-impact bit), 7-day voting, 1-day delay, early pass off.

## Not in this version

Atomic `submit_vote_execute`, staked SubOUs (a staked top OU controls Board SubOUs), encrypted entries, abstain or changed votes, delegate buckets and tally shards, a procedure for moving holders to a fixed staking package.
