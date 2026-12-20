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
| `staking::HeldStake<T>` | `key + store`, normally in an OU's capability vault | stake position held by an object | the same as `Stake<T>` |
| `staking::Binding` | dynamic field on a bound `Delegate<T>` | delegate registered for an object | issuer witness type, principal ID, current voter ID |
| `GovernanceConfig::Staked` | field of the OU | OU | coin, scope, `min_quorum`, `min_vote_power`, `min_propose_bps`, executors (at most 16) |
| `VoteReceipt` | dynamic field on a staked `Proposal` | delegate per proposal | choice and weight (stops double voting) |

**Scope.** Every delegate and total belongs to a scope, an `ID` the staking package treats as an opaque key. A staked OU's scope is its own ID. A SpawnOU successor that is staked with the same coin inherits its predecessor's scope (`lifecycle_ops::execute_spawn_ou`), so stakes carry over with no restake. `InitStaked` has no scope field: no other path can give an OU an existing scope. Tokens count in one OU; a holder splits them to have weight in two.

## Creating a staked OU or org

| Constructor | Package | Creates |
|---|---|---|
| `org::create_configured(gov, name, uri, overrides)` | `armature_framework` | One OU, Board or Staked, with construction-time overrides. The only public way to give a staked OU non-default configs (for example `early_pass` or a 0 delay on an ordinary type) without a type-admin vote. |
| `org::create_org_configured(top_gov, officers, members, …, overrides ×3)` | `armature_framework` | A top OU governed by `top_gov` (Board or Staked) with a Board Officers SubOU and a Board Members SubOU, wired as a tribe: the top vault controls the Officers, the Officers' vault controls the Members. |
| `org::begin` … `add_subou` … `finish` (`OrgBuilder`) | `armature_framework` | A top OU governed by `gov` (Board or Staked) and any tree of Board SubOUs under it, each with its own board, overrides, disabled types and freeze admin, in one PTB. The way a staked top OU gets any set of SubOUs without a vote. See [org-builder.md](org-builder.md). |
| `tribe_setup::create_org` / `create_org_configured` | `armature_proposals` | The same, with the controller types enabled on the top OU and the Officers. A staked top OU gets `staked_controller_type_inits` (10% turnout, 50% for unpause and cap moves, 80% approval, 1-day delay); the Officers keep the Board single-vote policy. |

`tribe::create_tribe*` and `tribe_setup::create_tribe*` are unchanged wrappers over these with a Board top OU. Overrides go through the same checks a vote would face, so the staked floors and expiry cap hold. A staked top OU takes its own ID as its scope; call `staking::init_scope` for it in the same PTB.

## Weights

A proposal created in epoch `E` counts each delegate's weight as it stood at the end of epoch `E-1` (`staking::power_at`), and the OU's total the same way (`staking::total_at`). `MIN_STAKE_EPOCHS = 1`, `MAX_VOTING_EPOCHS = 14`; the latter assumes ~1-day epochs (accepted by design). A past snapshot stops flash loans and stops one stake voting through two delegates. It is one epoch, not more, because a longer window is still read only at epoch ends: tokens held across each epoch change for minutes would count in full, so a longer window adds latency without adding holding cost. Rented votes are answered by turnout, the execution delay and the freeze, not by stake age. Stake added, moved or removed in `E` or later never affects that proposal; unstaking is instant. `total_snapshot_weight` is the OU's total stake at the snapshot, including delegates below `min_vote_power`.

## Flow

1. `staking::init_scope<T>(registry, ou_id)` once per OU (normally in the creation PTB).
2. Delegates call `staking::register_delegate<T>(registry, ou_id)`; holders `stake`, `add_stake`, `redelegate`, `unstake`.
3. `staked_voting::submit_proposal<P, T>` (or `submit_composite<T>`, or `admin_ops::propose_update_proposal_config_staked<T>`). The proposer's weight must reach the type's `propose_threshold`, `min_vote_power` and `min_propose_bps` of the total. For a composite, `propose_threshold` is the highest of the Composite slot's and every step type's, so wrapping a type in a composite never lowers it.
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

## Emergency controls

A staked proposal is decided at its deadline. With the seeded configs nothing executes sooner than 8 days after submission (7-day vote, 1-day delay), or 9 days for the type-admin types. Early pass shortens that only when YES reaches `approval_threshold` of all stake, which is 80% for a type holding `TREASURY_WITHDRAW`, `VAULT_BORROW` or `VAULT_EXTRACT`. A staked OU decides; it does not react. Fast controls belong to a Board OU or an address the staked OU trusts with them.

- **Pause.** Only the OU whose vault holds a SubOU's registered `SubOUControl` can pause it. `PauseSubOUExecution` on a staked OU takes the full 8 days, so it is not an emergency brake. For a fast pause, make a Board security OU the SubOU's controller (staked OU → security OU → SubOU) and enable `PauseSubOUExecution` on it under the single-vote policy (`tribe_setup::controller_type_inits`). The control cannot be split: an OU that holds it can enable the other controller types on itself with 80% of its own board, so the security OU is trusted with the SubOU, not only with the pause. The staked OU keeps the last word through its own control of the security OU, at its own pace.
- **Freeze.** The `FreezeAdminCap` is the brake on the staked OU's own proposals. It is an owned object and only the address holding it can use it; no proposal type lets an OU freeze with a cap in its vault. Hold it at a multisig. A freeze lasts up to 7 days and can be renewed. `UnfreezeProposalType` is itself a staked proposal and takes 8 days, which is longer than a freeze and longer than a passed proposal's 7-day execution window. On a staked OU the freeze admin's veto therefore cannot be overridden in time, and a cap held by an address cannot be taken back by vote (`TransferFreezeAdmin` needs the holder to pass the cap in).

## Dependent packages

A staked OU has no members. `ou::is_governance_member` is false for every address on it: reaching `min_vote_power` is open to anyone and exit is instant, so stake cannot stand in for a seat on a board. Code that authorizes by membership admits nobody on a staked OU. In `armature_vault` that means:

- a staked OU cannot register a vault or a keyspace (`initialize_ou_vault`, `update_registry_key`, `create_keyspace_for_ou`);
- an `Ou` principal that names a staked OU authorizes nobody, on any role;
- a vault whose anchor is rotated to a staked successor (`rotate_anchor_to_successor`, which anyone can call once the anchor OU is Migrating) has no way to use Edit once the old OU is destroyed, unless Edit also lists a `Player` or another Board OU;
- `armature_trading`'s vault-to-book handlers work for a staked OU only if the executor's own address is listed on the vault role.

Until the vault accepts a passed proposal's `ExecutionRequest` as proof of an `Ou` principal, name Board SubOUs as vault principals, registrants and anchors, never the staked OU. A vault's anchor can move only to its OU's migration successor, so before a Board OU that anchors a vault migrates to Staked, list another Board OU on Edit. Grants and revokes then keep working. Re-keying and freeing that vault, which only the anchor can do, stop working.

## OUs as stakers and delegates

An OU, Board or Staked, can stake its own treasury coins in another staked OU and vote with them. An OU never signs a transaction, so it cannot own a `Stake` or a `DelegateCap` (both `key` only, sent to the sender). `armature_staking` therefore has a held stake, which a capability vault can keep, and bound delegates, whose vote is not an object at all:

- `HeldStake<T>` (`key + store`): `stake_held`, `add_stake_held`, `redelegate_held`, `unstake_held`. Each takes the issuer's witness `W` and a principal ID, and the stake records both: only that module acting for that principal can top it up, move it or unstake it (`EWrongIssuer`, `ENotPrincipal`). See "Who can use a held stake" below. Same accounting as `Stake<T>` through the same `increase` / `decrease`, so `power_at` and `total_at` cannot tell them apart. `unstake_held` has the same checks and saturation as `unstake`. Holding one gives no vote: its weight goes to its delegate.
- Bound delegates: `register_bound_delegate<T, W>` and `register_bound_delegate_with_stake<T, W>` (one call, since a delegate shared in a transaction cannot be used again in it) take a witness `W` and a principal ID. The delegate records a `Binding` of `W`'s type name (the issuer), the principal, and a voter that starts as the principal. Its owner, its derivation key, is `bound_owner<W>(principal)`, a blake2b hash under a domain tag that no account address can equal, so an issuer has at most one delegate per principal per scope, and `delegate_address` finds it.
- `lend_delegate_cap<T, W>(witness, delegate, voter)` / `return_delegate_cap`: a `DelegateCap` for a bound delegate, for one transaction, only for its issuer (`EWrongIssuer`) acting for its current voter (`ENotVoter`). It has `key` only and the `DelegateCapLoan` has no abilities, so neither can be kept, transferred or dropped, and `return_delegate_cap` destroys only the cap its loan lent (`ELoanMismatch`). The framework's staked entry points take it unchanged, so the framework needed no change.
- `set_bound_voter<T, W>(witness, delegate, total, principal, voter)`: only the issuer acting for the principal (`ENotPrincipal`) changes the voter. A voter cannot pass the vote on or keep it.

### What the scope's `TotalStake` records

A scope's `TotalStake` history has an entry for every epoch in which a delegate of the scope may have changed weight or voter. A reader that grants something by `power_at`, such as a message thread open to an OU's voters, reads that one object to learn whether anyone may have dropped out since an epoch (`total_changed_in`, or the `history` field off chain).

| Call | Entry for the current epoch |
|---|---|
| `stake`, `add_stake`, `unstake`, and their `_held` forms | Yes, with the new total |
| `redelegate_held` | Yes, at an unchanged total |
| `set_bound_voter` | Yes, at an unchanged total |
| `redelegate` (account stakes) | **No** |

`redelegate` was published without the `TotalStake` argument, and a compatible upgrade can't add one. The old function also stays callable at the package's original ID, since the package has no version gate, so a new function beside it would not close the gap. The next fresh publish of `armature_staking`, such as its first mainnet publish, has to give `redelegate` the argument, and it has to happen before the package is made immutable. Until then, a reader that needs to see every move bounds how long it trusts what it read.

An entry at an unchanged total moves no weight: `total_at` and `power_at` read the same values with or without it. The history keeps one entry per epoch and is pruned as before.

There is no cap for a bound delegate, so its vote cannot be transferred, sold, released or extracted from a vault. `armature_proposals::delegation_ops` binds an OU's delegate to its private witness `DelegationAuth` and the OU's ID, and acts only for the ticket's OU, so the vote moves only by that OU's own governance. Anyone can register a bound delegate under a witness of their own; a staker who wants an OU's delegate checks that `bound_issuer` is exactly `delegation_ops::DelegationAuth` (a type such as `Option<DelegationAuth>` is a different issuer).

The proposal types are in `armature_proposals` (`JoinAsDelegate<T>`, `StakeToDelegate<T>`, `RedelegateStake<T>`, `UnstakeToTreasury<T>`, `CastDelegateVote`, `AssignDelegateVoter`; see [proposal-types.md](proposal-types.md#delegation)). Staked coins come back only through the staking OU's own `UnstakeToTreasury`, into its own treasury. An OU cannot stake, delegate or vote in its own scope (`EOwnScope`, `EOwnOU`). Loops through other OUs (A stakes in B while B controls A) are not detected.

The added functions and types change no existing function, struct or check, and calls to the original package ID keep running the original code. A held stake moves with the OU's other caps on migration (`TransferAssets`), and the successor takes it over once its predecessor's successor is on record (below).

### Who can use a held stake

A `HeldStake` is an object with `store`, so proposal types that know nothing about stakes can move it: `TransferCapToSubOU`, `ReclaimCapFromSubOU`, `AdoptCap`, a migration's `TransferAssets`, and `ReleaseCap`. `ReleaseCap` refuses a `HeldStake` when the payload is built, but only in the package version that added the refusal. An older version of `armature_proposals` stays callable and can still build that payload (see [version-gating.md](version-gating.md)).

So the rule that protects the coins is in `armature_staking`, where there is no older version of it to call:

- A `HeldStake` records its issuer (the witness type of the module that made it) and its principal (the ID it was made for). `delegation_ops` makes every stake with `DelegationAuth` and the staking OU's ID.
- `add_stake_held`, `redelegate_held` and `unstake_held` need the issuer's witness and the principal. No account can make a `DelegationAuth`, and `delegation_ops` passes only the ticket's OU.
- A stake in any other vault, or at an address, does nothing. Its weight still counts for its delegate. Its coins come back when it is in the staking OU's vault again (`AdoptCap`) and that OU unstakes it.

A localnet run against the upgraded packages confirms it: an old-version `ReleaseCap` still sends the stake to an address, and the address's `unstake_held` aborts with `EWrongIssuer`, with every token still in the stake.

**Migration.** A migrating OU names its successor on chain (`OUStatus::Migrating`), and that never changes. `delegation_ops::record_successor(predecessor, registry)` copies it into the staking registry (`staking::set_successor`), once. Anyone can call it. After that, `RedelegateStake` and `UnstakeToTreasury` on the successor take over a stake its predecessor made (`staking::follow_successor`), through up to 8 migrations in one call.

Call `record_successor` before the predecessor is destroyed. `ou::destroy` needs an empty vault, so the stakes have moved to the successor by then, and without the record they stay locked: the successor is just another OU, and the predecessor is gone. The transaction that executes `SpawnOU` is the place to call it.

The OU's bound delegate does not follow a migration. The successor registers its own with `JoinAsDelegate` and moves each stake to it with `RedelegateStake`.

### Timing

A vote counts only if it lands before the target proposal's deadline. With the staked defaults that is 7 days, so the acting OU's vote type has to decide well inside that: its voting window, plus its execution delay, plus time to execute.

| Acting OU | Mode | `CastDelegateVote` default | Time to cast |
|---|---|---|---|
| Board | direct | quorum > 50% of the board, 80%, 2-day window, no delay | as soon as a majority signs |
| Staked | direct | 10% turnout, 80%, 3-day window, no delay, early pass | 3 days, or sooner on early pass |
| Staked | committee | the vote handed to a Board SubOU (`AssignDelegateVoter`), which votes with the Board default | as soon as the committee's majority signs |
| Any | external delegate | `StakeToDelegate` to a delegate it trusts; no votes of its own | the delegate's |

A staked OU in direct mode must submit by day 3 of a 7-day target vote, and cannot keep up with a target window under 4 days or a target that passes early. A committee keeps the stake, and with it the funds, in the parent's vault; only the voting right moves, and the parent takes it back with another `AssignDelegateVoter` naming itself. The committee holds no object, so it cannot pass the vote on, hand it to an account, or keep it from the parent, and while it holds the vote the parent cannot vote directly. `ReleaseCap` refuses `HeldStake<T>`, so the stake only ever unstakes into a treasury. Stake counts from the epoch after it is staked, so an OU joins at least a day before it needs to vote.

The types that move stake keep each governance type's usual pace: a Board majority at 80%, or 10% turnout, 80% and a 1-day delay on a staked OU. On a Board, the quorum is more than half the board so that no single member of a larger board can cast the OU's whole weight through `submit_vote_execute`.

`scripts/e2e_ou_delegation.sh` runs the whole cycle for a Board OU and a staked OU on a localnet, after upgrading staking and proposals from `origin/main`.

## Not in this version

Atomic `submit_vote_execute`, staked SubOUs (a staked top OU controls Board SubOUs), encrypted entries, a staked OU as a vault or keyspace principal (see "Dependent packages"), world-bridge autojoin (it adds board members), an OU holding a `FreezeAdminCap` in its vault, abstain or changed votes, delegate buckets and tally shards, a procedure for moving holders to a fixed staking package.
