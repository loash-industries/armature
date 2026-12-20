# Proposal Types

All governance actions in Armature are encoded as typed proposal payloads. Each type must be enabled on the OU before it can be submitted, and is subject to the `ProposalConfig` (approval threshold, cooldown, quorum, permission bits) for that type.

An OU is governed by a Board or by stake ([staked governance](staked-governance.md)). Staked OUs cannot enable the Board types below, hold the staked type-admin rule (quorum ≥ 40%, threshold ≥ 80%, execution delay ≥ 2 days, no early pass) on `EnableProposalType`, `EnableBypassType`, `UpdateProposalConfig`, `SetStakedParams` and `SpawnOU`, and cap every config's `expiry_ms` at 13 days.

Each entry lists the **permission bits** the type needs (see [Permissions](#permissions) below) and its **floor**, the minimum `approval_threshold` any config for the type must meet. Framework types hold **fixed** bits (`ou::framework_permissions`) that no config can change. `armature_proposals` types must be enabled with the bits named by `armature_proposals::type_permissions`, or their handler aborts with `proposal::EPermissionDenied`.

---

## Admin

### `UpdateMetadata`
Update the OU's metadata IPFS CID. Used to reflect off-chain changes to the OU's name, description, or logo.

**Bits:** `METADATA` (fixed). **Floor:** none.

### `UpdateProposalConfig`
Update one or more `ProposalConfig` fields (approval threshold, cooldown, quorum, composability, and permission bits via `with_permissions(bits)`) for a given proposal type. Every config it stores must meet the target type's floors. Bit changes are standalone-only: a composite step that changes bits aborts (`EGrantInComposite`). No config may be both composable and have a cooldown (`EComposableCooldownConflict`). The rule is checked wherever a config is written: the constructors, `ou::enable_proposal_type` and `ou::update_proposal_config` (`ou::EComposableCooldownConflict`, 35), so it also holds for SpinOutSubOU's configs and third-party `TYPE_ADMIN` types.

**Bits:** `TYPE_ADMIN` (fixed). **Floor:** 80%.

### `EnableProposalType`
Add a new proposal type to the OU's enabled set and bind the canonical Move type to the type key, preventing future substitution. The payload's config sets the new type's bits. Enforces an 80% approval floor (on its own config, and at submission). Cannot be disabled. Composites must use `add_enable_proposal_type_step`, which refuses a config with bits, a borrow scope or borrow IDs, and refuses to enable a framework type that holds fixed bits (enabling one grants those bits whatever the config says). Both abort `EGrantInComposite`.

**Bits:** `TYPE_ADMIN` (fixed). **Floor:** 80%.

### `DisableProposalType`
Remove a proposal type from the OU's enabled set. The handler rejects attempts to disable undisableable types (`EnableProposalType`, `DisableProposalType`, `EnableBypassType`, `DisableBypassType`, `TransferFreezeAdmin`, `UnfreezeProposalType`).

**Bits:** `TYPE_ADMIN` (fixed). **Floor:** 80%.

### `EnableBypassType` / `DisableBypassType`
Enable a type and mint its `ExternalExecutionCap` into the vault (so it executes without a vote via `ticket_from_cap`), or extract and destroy the cap and disable the type. `EnableBypassType` sets the new type's bits from its payload config and checks 80% on the actual vote weights. Not available on SubOUs.

**Bits:** `TYPE_ADMIN` + `VAULT_STORE` / `TYPE_ADMIN` + `VAULT_EXTRACT` (fixed). **Floor:** 80%. On a staked OU the execution-time check is 32% of total stake (80% YES at 40% turnout).

### `SetStakedParams`
Staked OUs only. Replace the OU's `min_quorum`, `min_vote_power`, `min_propose_bps` and designated executors (at most 16). Zero minimums are refused. Open proposals keep the minimums they were created with. Seeded by default on staked OUs; cannot be enabled on a Board OU.

**Bits:** `TYPE_ADMIN` (fixed). **Floor:** 80%, plus the staked type-admin rule.

---

## Board

Board OUs only: a staked OU cannot enable these types, and the roster mutators abort on it (`governance::ENotBoardGovernance`).

### `AddMember`
Add a single address to the OU's board. Lighter-weight alternative to `SetBoard` when only one address needs to be added.

**Bits:** `BOARD_ADD` (fixed). **Floor:** none.

### `RemoveMember`
Remove a single address from the OU's board. Lighter-weight alternative to `SetBoard` when only one address needs to be removed.

**Bits:** `BOARD_REMOVE` (fixed). **Floor:** none.

### `BatchAddMembers`
Add multiple addresses to the board in a single proposal. Silently skips addresses already on the board (both `added` and `skipped` are reported in the `MembersBatchAdded` event). Aborts on duplicates within the batch, an empty batch, or a batch exceeding the per-proposal cap (100 addresses).

**Bits:** `BOARD_ADD` (fixed). **Floor:** none.

### `BatchRemoveMembers`
Remove multiple addresses from the board in a single proposal. Aborts atomically if any address is not on the board, the batch contains duplicates, or removal would leave the board empty.

**Bits:** `BOARD_REMOVE` (fixed). **Floor:** none.

### `SetBoard`
Apply an add/remove diff to the board in one operation. Used when restructuring the board or bootstrapping initial membership.

**Bits:** `BOARD_SET` (fixed). **Floor:** none.

---

## Currency

### `AdoptCurrency<T>`
Take custody of a `TreasuryCap<T>`, granting the OU mint/burn authority over `Coin<T>`. The cap is passed by value in the execution PTB, not named in the payload. Vote-gated to prevent anyone from pushing an arbitrary cap into the vault.

**Bits:** `type_permissions::adopt_currency()` = `VAULT_STORE`. **Floor:** none.

### `MintCoin<T>`
Mint `amount` of `Coin<T>` using the OU's custodied `TreasuryCap<T>`. With `recipient = none`, coins are routed into the OU's `TreasuryVault`; with `recipient = some(addr)`, they are issued directly to an address.

**Bits:** `type_permissions::mint()` = `VAULT_BORROW`, scoped to `TreasuryCap<T>` (`type_permissions::currency_scope<T>()`). **Floor:** 80%.

### `MintAllowance<T>`
Operationally identical to `MintCoin<T>`, but kept as a distinct type so an OU can `EnableBypassType` on it — allowing delegated minting without a fresh vote each time, while `MintCoin` remains fully vote-gated. The bypass entry is `currency_ops::mint_allowance_bypass<T>`: it checks the sender against the OU's `ConfigureMintAllowance<T>` allowlist and per-call cap before minting the ticket, and the ticket never leaves that function. Nobody else can mint a bypass ticket for this type, because `ticket_from_cap` takes `Permit<MintAllowance<T>>` (ARMATURE-31). Throttled by the per-call cap and `cooldown_ms`.

**Bits:** `type_permissions::mint()` = `VAULT_BORROW`, scoped to `TreasuryCap<T>` (`type_permissions::currency_scope<T>()`). **Floor:** 80%.

### `ConfigureMintAllowance<T>`
Board-voted allowlist for `MintAllowance<T>` bypass minting: add or remove minter addresses, set the per-call cap, and flip a kill-switch. Stored as OU type-state keyed by this type; the state starts disabled and empty. An OU enables the bypass in two votes: `EnableBypassType` for `MintAllowance<T>` and a `ConfigureMintAllowance<T>` naming the minters.

**Bits:** none (`type_permissions::configure_mint_allowance()` = 0; writes only its own type-state). **Floor:** none.

### `BurnCoin<T>`
Burn `amount` of `Coin<T>` using the OU's custodied `TreasuryCap<T>`. Coins are withdrawn from the `TreasuryVault` before burning, keeping supply contraction on the same accountable path as spend proposals.

**Bits:** `type_permissions::burn_coin()` = `TREASURY_WITHDRAW` + `VAULT_BORROW`, scoped to `TreasuryCap<T>`. **Floor:** 80%.

### `ReturnCurrencyCap<T>`
Extract the `TreasuryCap<T>` from the OU's `CapabilityVault` and transfer it to a recipient, relinquishing the OU's mint/burn authority. The escape hatch for migrations and sub-OU spin-outs. Vote-gated and symmetric to `AdoptCurrency`.

**Bits:** `type_permissions::return_currency_cap()` = `VAULT_EXTRACT`. **Floor:** 80%.

### `DenyAddresses<T>` / `UndenyAddresses<T>`
A regulated coin's `DenyCapV2<T>` enters the vault through the generic `AdoptCap`, which names the cap's ID so voters approve one specific cap, and leaves through any type holding `VAULT_EXTRACT`. These four types only borrow it.

Add addresses to, or remove them from, `Coin<T>`'s deny list (`coin::deny_list_v2_add` / `deny_list_v2_remove` on the shared `DenyList` at `0x403`). A denied address cannot use `Coin<T>` as a transaction input at once, and cannot receive it from the next epoch; removal reverses both on the same schedule. The payload names the vault's `deny_cap_id` and 1 to 100 addresses (`deny_addresses::ENoAddresses`, `ETooManyAddresses` at construction). Repeating an address, or removing one never denied, changes nothing. Two types, so blocking and unblocking can have different approval rules. The handler aborts unless the ID names a `DenyCapV2<T>` in this OU's vault (`deny_list_ops::ECapNotInVault`, `ECapTypeMismatch`, `EVaultOUMismatch`). Emits `AddressesDenied` / `AddressesUndenied`.

**Bits:** `type_permissions::deny_list()` = `VAULT_BORROW`, scoped to `DenyCapV2<T>` (`type_permissions::deny_cap_scope<T>()`). **Floor:** 80%.

### `PauseCoin<T>` / `UnpauseCoin<T>`
Turn `Coin<T>`'s global pause on or off (`coin::deny_list_v2_enable_global_pause` / `disable_global_pause`): while on, no address can use the coin as an input, and from the next epoch none can receive it. Aborts with `coin::EGlobalPauseNotAllowed` if the coin's `DenyCapV2` was made without `allow_global_pause`. Two types, like `PauseSubOUExecution`, so a pause can be fast and an unpause slower. Emits `CoinPaused` / `CoinUnpaused`.

**Bits:** `type_permissions::deny_list()` = `VAULT_BORROW`, scoped to `DenyCapV2<T>`. **Floor:** 80%.

---

## Security

All four freeze-governance types are framework types handled by `armature::freeze_ops`. The emergency freeze is the framework's last line of defence, so the types that reconfigure it are not left to an extension package.

### `UpdateFreezeConfig`
Update the `max_freeze_duration_ms` on the `EmergencyFreeze` object, controlling how long an admin-initiated freeze can last.

**Bits:** `FREEZE` (fixed). **Floor:** none.

### `UpdateFreezeExemptTypes`
Add or remove proposal types from the freeze-exempt set on `EmergencyFreeze`. Exempt types continue to be executable even when the OU is frozen.

**Bits:** `FREEZE` (fixed). **Floor:** none.

### `TransferFreezeAdmin`
Transfer the `FreezeAdminCap` to a new address. Unfreezes all currently frozen types as a side effect. Cannot itself be frozen.

**Bits:** `FREEZE` (fixed). **Floor:** none.

### `UnfreezeProposalType`
Governance-initiated unfreeze of a specific proposal type. Overrides an admin freeze without requiring the `FreezeAdminCap`. Cannot itself be frozen.

**Bits:** `FREEZE` (fixed). **Floor:** none.

---

## SubOU

### `CreateSubOU`
Create a new board-governance SubOU controlled by this OU. The new OU is born with a `SubOUControl` relationship making this OU its controller.

**Bits:** `VAULT_STORE` + `VAULT_EXTRACT` (fixed). **Floor:** 80%.

### `CreateConfiguredSubOU`
`CreateSubOU` with `overrides: vector<ProposalTypeInit>` applied over the new SubOU's default slots, so a parent can vote a SubOU into existence with its proposal types already enabled and configured (for example a "package upgrade approvers" SubOU with `ProposeUpgrade`). Built with `ou::new_create_configured_subou(name, initial_board, metadata_uri, overrides)` and executed by `lifecycle_ops::execute_create_configured_subou`. Same checks, version floors and custody as `CreateSubOU`: the `SubOUControl` and the SubOU's `FreezeAdminCap` go into this OU's vault. The overrides pass the SubOU construction checks: a SubOU-blocked type aborts (`ou::EBlockedProposalType`) and a config under its floor aborts (`ou::EThresholdBelowMinimum`). Emits `SubOUCreated` and `SubOUConfigured` (the overridden type names). The payload lives in `ou`, not `sources/types/`, because it holds `ProposalTypeInit` and `ou` must name it (a separate module would be a dependency cycle).

Refused as a composite step (`composite::EGrantInComposite`): its overrides grant permission bits, and grants are standalone-only. Not default-enabled, SubOU-blocked, and not re-enabled by `SpinOutSubOU` (a spun-out OU enables it by vote).

**Bits:** `VAULT_STORE` + `VAULT_EXTRACT` (fixed). **Floor:** 80%.

### `SpawnOU`
Create a successor OU and transition this OU to `Migrating` status. Used for protocol migrations where continuity of identity matters.

**Bits:** `MIGRATE` (fixed). **Floor:** 80%.

The OU must be Active (`ou::EOUNotActive`, 33) and have `TransferAssets` enabled (`ou::EMigrationNeedsTransferAssets`, 34) when the handler runs. `TransferAssets` is the only type a Migrating OU accepts, and Migrating is irreversible, so without it the OU's assets could never leave. Enable `TransferAssets` before SpawnOU executes. Neither Board nor staked OUs enable it by default. Once the OU is Migrating, `TransferAssets` can't be disabled or reconfigured (`ou::EMigrationTypeLocked`, 36). That includes a DisableProposalType or UpdateProposalConfig ticket minted while the OU was Active and run after SpawnOU in the same PTB, and a later step of the composite that ran SpawnOU.

### `SpinOutSubOU`
Destroy the `SubOUControl` relationship and grant a SubOU full independence. Irreversible — the controller OU loses all privileged access to the spun-out OU.

**Bits:** `VAULT_BORROW` + `VAULT_EXTRACT` (fixed), scoped to `SubOUControl` (fixed). **Floor:** 80%.

The handler ties everything to the payload's `subou_id`: the SubOU object (`lifecycle_ops::ESubOUMismatch`, 11), its vault (`ESubOUVaultMismatch`, 1), the loaned `SubOUControl` (must be that SubOU's registered control) and the extracted `FreezeAdminCap` (`EFreezeCapMismatch`, 12). The cap is extracted with `VAULT_EXTRACT`, which the borrow scope does not limit, so the handler checks whose cap it is. Pinning the type's borrow IDs to one `SubOUControl` therefore confines it to that SubOU.

### `TransferCapToSubOU`
Transfer a capability from this OU's `CapabilityVault` to a SubOU's vault. Used to delegate specific authorities (e.g. a `TreasuryCap`) to a subordinate OU. The target must be a SubOU whose registered `SubOUControl` sits in this OU's vault (`controller::receive_cap_from_controller`).

**Bits:** `type_permissions::transfer_cap_to_subou()` = `VAULT_EXTRACT`. **Floor:** 80%.

### `ReclaimCapFromSubOU`
Reclaim a capability from a SubOU's vault using `SubOUControl` authority. Proposed on the controller OU, not the SubOU.

**Bits:** `type_permissions::reclaim_cap_from_subou()` = `VAULT_BORROW` + `VAULT_STORE`, scoped to `SubOUControl` (`type_permissions::subou_control_scope()`). **Floor:** 80%.

### `ControllerBatchAddMembers`
Add multiple members to a managed SubOU's board via `SubOUControl` authority. Proposed on the controller OU; executes atomically on the target SubOU using the `privileged_submit` pattern.

**Bits:** `type_permissions::subou_control()` = `VAULT_BORROW`, scoped to `SubOUControl` (on the controller; the SubOU side runs on a privileged request). **Floor:** 80%.

### `ControllerBatchRemoveMembers`
Remove multiple members from a managed SubOU's board via `SubOUControl` authority. Proposed on the controller OU; executes atomically on the target SubOU.

**Bits:** `type_permissions::subou_control()` = `VAULT_BORROW`, scoped to `SubOUControl`. **Floor:** 80%.

### `PauseSubOUExecution`
Pause all proposal execution on a SubOU. Requires `privileged_submit` (controller only).

**Bits:** `type_permissions::subou_control()` = `VAULT_BORROW`, scoped to `SubOUControl`. **Floor:** 80%.

### `UnpauseSubOUExecution`
Resume proposal execution on a paused SubOU. Requires `privileged_submit` (controller only).

**Bits:** `type_permissions::subou_control()` = `VAULT_BORROW`, scoped to `SubOUControl`. **Floor:** 80%.

### `TransferAssets`
Move treasury coin balances and capability vault contents to a target OU. Subject to a per-call combined asset limit of 50.

**Bits:** `TREASURY_WITHDRAW` + `VAULT_EXTRACT` (fixed). **Floor:** 80%.

---

## Treasury

All treasury types need `type_permissions::treasury_spend()` = `TREASURY_WITHDRAW`, so every config for them needs an **80%** approval threshold.

### `SendCoin<T>`
Transfer `amount` of `Coin<T>` from the OU's `TreasuryVault` to an address.

### `SendCoinToOU<T>`
Transfer `amount` of `Coin<T>` from the OU's `TreasuryVault` directly into another OU's `TreasuryVault`.

### `SendSmallPayment<T>`
Rate-limited withdrawal from the treasury. Uses `SmallPaymentState` (a dynamic field on the OU, keyed per coin type) to enforce a cumulative spend cap within rolling time epochs. Designed for recurring operational expenses without a fresh vote per payment.

---

## Vault

### `AdoptCap`
Take custody of any `key + store` object held at an address, such as another package's admin cap, a `Publisher`, a coin's `MetadataCap`, or a SubOU's `FreezeAdminCap`. The payload names the object and its type (`adopt_cap::new<T>(cap_id)`, defining IDs), so voters approve one specific object. The executor passes the cap by value in the execution PTB, so they must own it; `vault_ops::execute_adopt_cap<T>` aborts unless it is the voted cap (`vault_ops::ECapIdMismatch`) of the voted type (`vault_ops::ETypeMismatch`). `TreasuryCap<T>` and `UpgradeCap` are refused at construction (`adopt_cap::EHasOwnAdoptType`): they go through `AdoptCurrency<T>` and `AdoptUpgradeCap`, whose events indexers read. A regulated coin's `DenyCapV2<T>` is adopted here, for the deny-list types. Emits `CapAdopted`.

A `SubOUControl` goes through `vault_ops::execute_adopt_subou_control` instead (`execute_adopt_cap` aborts `EUseAdoptSubOUControl`). Holding a SubOU's control makes the OU its controller, so the handler also takes the SubOU and checks that the control is for it (`EControlMismatch`) and is its registered control (`ENotRegisteredControl`). It refuses an OU's own control (`ESelfControl`): an OU controlling itself could pause itself, and only its controller, itself and paused, could unpause it. It emits `SubOUControlAdopted` as well as `CapAdopted`. No built-in type releases a control to an address; a third-party type holding `VAULT_EXTRACT` can. An OU taking the control of one of its own ancestors is not detected, since a SubOU records its control's ID and not its controller, so the chain cannot be walked on-chain.

Vote-gated, like `AdoptCurrency`: the vault lists every cap ID in its own object, so letting anyone deposit could fill it. Once adopted, a cap can be borrowed by any of the OU's types whose borrow scope covers its type, and moved by any type holding `VAULT_EXTRACT`. `ReleaseCap` sends it back to an address.

**Bits:** `type_permissions::adopt_cap()` = `VAULT_STORE`. **Floor:** none.

### `ReleaseCap`
Send one cap from the OU's `CapabilityVault` to an address: the inverse of `AdoptCap`. Covers any `key + store` object the vault holds, such as another package's admin cap, a `Publisher`, a coin's `MetadataCap` or `DenyCapV2`, an `UpgradeCap`, or a SubOU's `FreezeAdminCap`. The payload names the cap, its type and the recipient (`release_cap::new<T>(cap_id, recipient)`, defining IDs), so voters approve one specific transfer. `vault_ops::execute_release_cap<T>` aborts unless `T` is the voted type (`vault_ops::ETypeMismatch`) and the vault holds the voted cap under it (`vault_ops::ECapNotHeld`); a cap on loan is not in the vault, so it cannot be released until it is returned. Emits `CapReleased`.

Refused at construction: `TreasuryCap<T>` (`release_cap::EHasOwnReleaseType`), which goes through `ReturnCurrencyCap<T>` and its event; `SubOUControl` (`EReleasesControl`), since the holder of a control is the SubOU's controller; `ExternalExecutionCap<P>` (`EReleasesBypassCap`), since its holder could run `P` without a vote (`DisableBypassType` destroys it instead); and `HeldStake<T>` (`EReleasesHeldStake`): `UnstakeToTreasury<T>` returns its coins to the treasury instead. These refusals are in the payload's constructor, so an older version of this package, which stays callable, can still build a payload this version refuses. A `HeldStake` released that way gives its holder nothing: only the OU that staked it can unstake it (see [staked-governance.md](staked-governance.md#who-can-use-a-held-stake)). An OU's vote in another OU is not an object (see [Delegation](#delegation)), so there is nothing to release. Releasing a SubOU's `FreezeAdminCap` stops the OU spinning that SubOU out until the cap is adopted back, and gives the recipient the power to freeze the SubOU's types for up to its maximum freeze duration. Releasing an `UpgradeCap` hands the package's upgrades to the recipient; it is how an OU moves a cap out of its vault before a security upgrade (see `docs/version-gating.md`).

Vote-only, like `AdoptCap`: `Permit<ReleaseCap>` is package-only and nothing mints a bypass ticket for it.

**Bits:** `type_permissions::release_cap()` = `VAULT_EXTRACT`. **Floor:** 80%.

---

## Upgrade

### `AdoptUpgradeCap`
Take custody of a package's `UpgradeCap`, so the OU governs that package's upgrades through `ProposeUpgrade`. The payload names `cap_id` and `package_id` (the package's current ID, `package::upgrade_package`), so voters approve one specific package. The executor passes the cap by value in the execution PTB, so they must own it; the handler aborts unless it is the voted cap (`upgrade_ops::ECapIdMismatch`) of the voted package (`upgrade_ops::EPackageMismatch`). Vote-gated, like `AdoptCurrency`. Emits `UpgradeCapAdopted`.

**Bits:** `type_permissions::adopt_upgrade_cap()` = `VAULT_STORE`. **Floor:** none.

### `ProposeUpgrade`
Authorize a package upgrade using a stored `UpgradeCap`. Step 1 of a two-step PTB flow: loans the `UpgradeCap` from the vault, calls `package::authorize_upgrade`, and returns the `UpgradeTicket` plus a `PendingUpgrade` hot potato holding the cap. The caller must follow with `commit_upgrade(vault, pending, receipt)` in the same PTB after the `Upgrade` command. The cap never reaches the caller. `package_id` must be the package's current ID: the handler aborts with `upgrade_ops::EPackageMismatch` unless the loaned cap upgrades it, so the package voters saw is the one upgraded. Each upgrade moves the cap to the new ID, so the next proposal names that.

**Bits:** `type_permissions::propose_upgrade()` = `VAULT_BORROW`, scoped to `UpgradeCap` (`type_permissions::propose_upgrade_scope()`). **Floor:** 80%.

---

## Delegation

An OU, Board or Staked, stakes its own treasury coins in another staked OU's scope, delegates them, and votes with them. Each stake is a `HeldStake<T>` (`key + store`) kept in the OU's capability vault. The OU's own delegate is a bound delegate (`staking::register_bound_delegate*`) for `delegation_ops`'s private witness `DelegationAuth` and the OU's ID: there is no cap object, so the vote cannot be transferred, released or extracted, and every handler acts only for the ticket's OU. No handler here sends a coin or stake to an address, and unstaking deposits every token back into the OU's own treasury. Each stake is bound in `armature_staking` to the OU that made it, so a stake that another proposal type moves elsewhere can't be unstaked there. Every handler except `UnstakeToTreasury` aborts `delegation_ops::EOwnScope` for the OU's own staking scope, and `CastDelegateVote` aborts `EOwnOU` for the OU itself, so a treasury never votes on its own OU's proposals. `UnstakeToTreasury` has no such check: it is the way out, and must work for any stake this OU or a predecessor of it made. `delegation_setup` has the default configs (see [staked-governance.md](staked-governance.md#ous-as-stakers-and-delegates)).

### `JoinAsDelegate<T>`
Withdraw `amount` of `T` and make the OU a bound delegate in `scope` with that amount staked to itself (`staking::register_bound_delegate_with_stake`). The held stake goes into the vault. An OU has one delegate per scope: a second join aborts `staking::EDelegateExists`, so add to it with `StakeToDelegate`. Emits `JoinedAsDelegate` with the stake's and the delegate's IDs.

**Bits:** `type_permissions::stake_from_treasury()` = `TREASURY_WITHDRAW | VAULT_STORE`. **Floor:** 80%.

### `StakeToDelegate<T>`
Withdraw `amount` of `T` and stake it to an existing delegate in another OU's scope (`staking::stake_held`). The held stake goes into the vault. Emits `StakedToDelegate`.

**Bits:** `type_permissions::stake_from_treasury()`. **Floor:** 80%.

### `RedelegateStake<T>`
Point a held stake at another delegate in the same scope (`staking::redelegate_held`). The handler takes the scope's `TotalStake`, which records that weight moved in this epoch. Emits `StakeRedelegated`.

**Bits:** `type_permissions::redelegate_stake()` = `VAULT_BORROW`, scoped to `HeldStake<T>` (`type_permissions::held_stake_scope<T>()`). **Floor:** 80%.

### `UnstakeToTreasury<T>`
Take a held stake out of the vault, unstake it (`staking::unstake_held`, instant, like `unstake`) and deposit every token into the OU's treasury. The stake must be one this OU made, or one a predecessor made whose successor is on record (`delegation_ops::record_successor`); any other aborts `staking::ENotPrincipal`. Emits `StakeReturnedToTreasury`.

**Bits:** `type_permissions::unstake_to_treasury()` = `VAULT_EXTRACT`. **Floor:** 80%.

### `CastDelegateVote`
Vote YES or NO on another staked OU's proposal with the weight of a bound delegate whose voter is this OU: its own, or one another OU assigned to it. The handler lends a `DelegateCap` for the transaction (`staking::lend_delegate_cap` with `DelegationAuth` and the ticket's OU, so `staking::ENotVoter` for any other delegate and `staking::ENotBound` for an account's), calls `staked_voting::vote` and returns the cap, so the target OU sees an ordinary delegate's vote and runs every check `vote` runs. The payload names the delegate, the target OU and the proposal. Emits `DelegateVoteCast`.

**Bits:** `type_permissions::cast_delegate_vote()` = `VAULT_BORROW`, asserted by the handler: nothing is borrowed, but the type acts with the vault's stake and keeps its 80% floor. **Floor:** 80%.

### `AssignDelegateVoter`
Let another OU vote with this OU's bound delegate, or take the vote back by naming this OU (`staking::set_bound_voter`). Only the OU the delegate was registered for can do it (`staking::ENotPrincipal`), so an OU that was handed the vote cannot pass it on or keep it, and while it holds the vote this OU cannot vote directly. The stake stays in this OU's vault. Aborts `delegation_ops::EOwnScope` for a voter that owns the delegate's scope. This is how a staked OU gives a Board SubOU committee its vote. The handler takes the delegate's scope's `TotalStake`, which records that a voter changed in this epoch. Emits `DelegateVoterAssigned`.

`delegation_ops::is_ou_delegate<T>(delegate)` says whether a delegate is an OU's: bound, with `DelegationAuth` as its issuer.

**Bits:** `type_permissions::assign_delegate_voter()` = `VAULT_EXTRACT`, asserted by the handler, like `TransferCapToSubOU`. **Floor:** 80%.

---

## Permissions

A type's `ProposalConfig.permissions` is a bitmask from `armature::permissions` naming the OU-wide mutations its requests may perform. It is deny-by-default: a type holds no bits unless given them. Every framework mutator checks its bit (`proposal::EPermissionDenied`, 21, if missing). The full per-function table is in `packages/armature_framework/internal_workings.md` §2 and §9.

| Bit | Floor | Guards |
|---|---|---|
| `BOARD_ADD` / `BOARD_REMOVE` / `BOARD_SET` | — | add members / remove members / apply a SetBoard diff |
| `TYPE_ADMIN` | 80% | enable, disable, reconfigure types |
| `PAUSE` | — | `set_execution_paused` |
| `MIGRATE` | 80% | `set_migrating` |
| `METADATA` | — | `charter::update_metadata` |
| `TREASURY_WITHDRAW` | 80% | `treasury_vault::withdraw` |
| `VAULT_STORE` | — | `store_cap`; receiving side of `receive_cap_authorized` |
| `VAULT_BORROW` | 80% | `borrow_cap`, `borrow_cap_mut`, `loan_cap`, further limited to the cap types in the config's `borrow_scope` |
| `VAULT_EXTRACT` | 80% | `extract_cap`, `destroy_subou_control`; sending side of `receive_cap_authorized` and `controller::receive_cap_from_controller`; package-only `create_subou_control` and `receive_cap` |
| `FREEZE` (`permissions::emergency_freeze()`) | — | governance changes to the `EmergencyFreeze` |

A config holding any 80% bit must have `approval_threshold >= 8000` (`ou::permission_floor`); `ou` checks this on every config it stores (`EThresholdBelowMinimum`).

### Borrow scope

`VAULT_BORROW` says a type may borrow from the vault; `ProposalConfig.borrow_scope` says which capability types. It is a list of `std::type_name::with_defining_ids` names, set with `with_borrow_scope(scope)`, and deny-by-default: an empty scope borrows nothing. The vault checks it on `borrow_cap`, `borrow_cap_mut` and `loan_cap` after the bit (`proposal::EBorrowScopeDenied`, 22). It rides on the request exactly like the bits, and changing it follows the same grant rules: only the three type-admin meta-types or a privileged request may set or change a scope, never inside a composite, and framework types hold a fixed scope (`ou::framework_borrow_scope`; only `SpinOutSubOU` borrows, and only `SubOUControl`). A scope names cap types per instantiation, so `MintCoin<T>` scoped to `TreasuryCap<T>` cannot borrow another coin's cap, the `UpgradeCap` or a `SubOUControl` in the same vault, whatever its handler does. `armature_proposals::type_permissions` publishes each built-in type's scope beside its bits.

`ProposalConfig.borrow_ids` narrows the scope to specific capability instances, for when a vault holds several caps of one type (one `SubOUControl` per SubOU, several `UpgradeCap`s). Empty (the default) means no ID restriction. Non-empty means the cap's object ID must also be in the list (`proposal::EBorrowIdDenied`, 30); IDs never reach a cap whose type is outside the scope. Set them with `with_borrow_ids(ids)` on a config or on an `UpdateProposalConfig` payload (`Some(vector[])` clears them). The list is a set of at most 32 IDs with no duplicates; listing the same IDs in another order is no change. Changing the set follows the scope's grant rules, even when the change only narrows. A framework type's scope is fixed, but its IDs may be set. A `ProposalTypeInit` override at OU creation sets the IDs only for a type it adds: for a type the constructor has already enabled, the override replaces the config but keeps that slot's bits, scope and IDs, and ignores any in the override. `SpinOutSubOU` is not enabled by default, so a constructor override can pin it. The IDs are per proposal type, so every proposal of that type sees the same list and the same threshold.

Borrow IDs, like the scope, limit only `borrow_cap`, `borrow_cap_mut` and `loan_cap`. They do not limit `VAULT_EXTRACT` (`extract_cap`, `destroy_subou_control`) or `borrow_external_cap`, which takes no request. A pin keeps a type to one instance only if its handler reaches every other instance-specific cap through a borrow, or ties it to the pinned one itself. `SpinOutSubOU` does the latter: it checks that the SubOU object, its vault and the extracted `FreezeAdminCap` all belong to the SubOU the payload names, and the loaned control must be that SubOU's.

### Bypass-safe bits

A bypass-enabled type may never hold `TYPE_ADMIN`, `MIGRATE`, `VAULT_EXTRACT` or `FREEZE` (`external_execution::bypass_forbidden_bits`, `EBypassForbiddenBits`, 15). Each changes who may do what, and a path that executes without a vote must not change that. `EnableBypassType` refuses such a config, and `ticket_from_cap` refuses to mint for a slot that holds one, so a later `UpdateProposalConfig` grant cannot open it either.

Likewise, a bypass-enabled type's borrow scope may never hold `UpgradeCap` or `SubOUControl` (`external_execution::bypass_forbidden_scope`, `EBypassForbiddenScope`, 16). The vault checks the scope on every borrow and loan, so no bypass ticket can upgrade a package or drive a SubOU, whichever module mints it.

The list is deliberately short. It holds only caps that rewrite the framework's rules (`UpgradeCap`) or escape them (`SubOUControl` yields privileged requests in the SubOU). Other vault-held caps, such as `FreezeAdminCap`, `TreasuryCap<T>` or world `OwnerCap`s, act within the rules, so each OU decides by an 80% vote whether a bypass type may borrow them (optionally pinned with `borrow_ids`). A bypass with one in scope is only as safe as the extension's rule for producing `Permit<P>`, which the OU's config does not control.

### For integrators (third-party types)

- **Request bits, and a borrow scope, in the enabling config.** Set them with `proposal::new_config(...).with_permissions(bits).with_borrow_scope(caps)` in the `EnableProposalType` / `EnableBypassType` payload, or in a `ProposalTypeInit` override at OU creation. Ask for exactly what your handler's mutators need, list exactly the cap types it borrows, and set `approval_threshold` to at least `ou::permission_floor(bits)`. Publish functions returning your bits and scope, as `type_permissions` and `autojoin_ops::autojoin_permissions()` (= `BOARD_ADD`) do.
- **Who can grant.** Only `EnableProposalType`, `EnableBypassType` and `UpdateProposalConfig` may set or change a type's bits (`EPermissionChangeNotAllowed` otherwise), plus a controller's privileged request. All three sit at 80% of the **whole board**: their configs must satisfy `quorum × approval_threshold ≥ 80%` (`EBypassQuorumTooLow`, `EEnableQuorumTooLow`, `EUpdateConfigQuorumTooLow`), and default to quorum 80%, threshold 100% (80% of the board voting, all YES; a single NO means the proposal can never pass). So no minority of the board, and on a board of two or more no single member, can grant a bit. A third-party type holding `TYPE_ADMIN` can enable or reconfigure types but cannot change anyone's bits, and its configs are held to the same floors and composability rule. Grants are standalone-only: `composite::add_step` refuses `EnableProposalType` / `UpdateProposalConfig` (`EUseTypedStep`), and the typed `add_enable_proposal_type_step` / `add_update_proposal_config_step` refuse bit changes (`EGrantInComposite`). Framework types' bits are fixed (`EFixedPermissions`).
- **Bits are read at mint time.** A request carries the bits its type's slot held when it was minted (at execution, on every path). A grant or revocation applies from the next execution; a proposal already passed executes with whatever bits the slot holds when it runs.
- **Handlers must live beside the payload type.** `ticket_request`, `discharge` and `discharge_returning_payload` take `std::internal::Permit<P>`, which only the module defining `P` can mint. Put the handler in that module, or expose `public(package) fun permit(): Permit<P> { internal::permit() }` from it and call that from a handler module in the same package. Anyone else holding the ticket can read its payload but cannot spend or close it, so the only way out of the PTB is through your handler, with the arguments your handler reads from the payload.
- **Bypass tickets are minted by your module.** `ticket_from_cap` / `ticket_from_cap_readonly` also take `Permit<P>`. `borrow_external_cap` is public, so your module is the only authorization point: run your external check (character ownership, token balance, ...) before minting. Returning the ticket to the caller is safe, since they can do nothing with it except pass it to your handler; `autojoin_ops::autojoin` mints, spends and discharges in one call.
- **Bits bound your own handler.** A bit covers the whole resource: `TREASURY_WITHDRAW` reaches every coin, any amount, and `VAULT_BORROW` every cap type in the scope. The permit keeps outsiders from using your request, but a bug in your handler can use every bit and every scoped cap your type holds. Grant only the bits the handler needs, scope borrows to the cap types it uses, and check every object argument the caller passes (target treasury, vault, OU) against the payload or the request's OU.
- **Bypass types authenticate in their mint entry.** The `ExternalExecutionCap` in the vault is the OU's opt-in, not a bearer credential: `borrow_external_cap` is public. Your mint entry is the only place that can call `ticket_from_cap<P>`, so run your check there (`ctx.sender()` against an allowlist in your own type-state, character ownership, a token balance) before minting, and keep the ticket inside the function. `currency_ops::mint_allowance_bypass` and `autojoin_ops::autojoin` are the templates. See `docs/package-boundaries.md`.
- **Never pass a request to a mutator your type was not granted.** It aborts with `EPermissionDenied`, reverting the whole PTB. Composite steps do not pool bits: each step's request carries only its own type's bits.
