# armature

Programmable OU protocol on the Sui blockchain. Provides on-chain organizational primitives — governance, treasury, capability vaults, charters, and proposals — for decentralized communities to coordinate without admin keys or backdoors.

Built for the EVE Frontier ecosystem, but general-purpose by design. Organizations use Armature to represent tribes, alliances, and syndicates on-chain with code-backed guarantees.

## Architecture

```
Move contracts (Sui)  →  armature-indexer (separate repo)  →  PostgreSQL  →  UI (separate repo)
```

This repo contains only the on-chain Move smart contracts. Indexing lives in `armature-indexer`; the dashboard UI lives in `ui`.

## Move Packages

| Package | Purpose |
|---------|---------|
| `armature_framework` | Core OU primitive: lifecycle, governance, treasury vault, capability vault, charter, emergency freeze, board voting, proposal execution engine, plus the framework payload types under `sources/types/` and their handlers under `sources/handlers/` (admin, board, member, lifecycle, freeze). Holds every type that changes who may do what; see `docs/package-boundaries.md` |
| `armature_proposals` | First-party extension: asset-operation payload types and handlers for treasury, currency (incl. the `MintAllowance` bypass allowlist), sub-OU control and upgrades, plus `tribe_setup` (tribe constructors with the controller types enabled). Mechanically a third-party package; no special treatment from the framework |
| `armature_world_bridge` | EVE Frontier world bridge: tribe-allowlisted AutojoinOU self-join via the bypass path (3 modules) |
| `armature_staking` | Stakes, delegates and per-scope stake totals for staked governance. Depends on nothing in Armature; the framework depends on it. Made immutable after audit, so it has no version gate. See `docs/staked-governance.md` |
| `armature_token` | The Armature Network Token (ARMNT), the network's governance token (staked in a `governance::init_staked<ARMNT>` OU), 9 decimals, registered in Sui's coin registry. Open supply: `init` gives the publisher the TreasuryCap (mint and burn) and the MetadataCap; 100,000 ARMNT minted to the publisher at publish; unregulated, no dependencies. Make immutable after publish, then call `coin_registry::finalize_registration`. See `docs/armature-token.md` |

The tiered vault and agreements packages moved here from armature-vault (cycle-8 branch); their git history stays in that repo. Their sources and `Move.toml` pins (armature_framework by git rev, world, multicoin, warehouse_receipts) are unchanged, and `.github/workflows/vault-move-test.yml` builds and tests them. Tier rules: `docs/armature-vault.md`.

| Package | Purpose |
|---------|---------|
| `primitives/roles` | The shared `Principal` (player, machine key or OU board member) for role-gated packages |
| `primitives/agreements` | What every agreement type shares: requests and requirements, `Spec`, `payout` |
| `composites/armature_vault` | OU-gated vault for warehouse receipts (`OuReceiptVault`) and OU keyspaces, with an anchor OU on each |
| `composites/hauling_agreements` | Collateralized hauling agreements with optional accept rules and observers |
| `extensions/agreement_roles` | Claim gate that limits an agreement action to a list of principals |
| `integration/hauling_claim_tests` | Unpublished end-to-end tests of the claim gate on hauling agreements |

### Key Modules

- **`ou`** — OU lifecycle, root object, and the proposal-type registry (one dynamic-field slot per enabled type, keyed by the payload's `TypeName`; the root never grows with enabled types)
- **`proposal`** — Hot-potato proposal execution engine
- **`governance`** — `GovernanceConfig` enum, fixed at creation. `Board`: a `Table` of members with join/leave tenures and a `roster_version` that advances on every membership change. `Staked`: coin type, scope (the OU's ID, or a same-coin SpawnOU predecessor's), `min_quorum`, `min_vote_power`, `min_propose_bps` and up to 16 designated executors
- **`staked_voting`** — Submission, voting, finalization and execution for staked governance; the only framework module that reads `armature_staking` weights
- **`treasury_vault`** — Coin storage and release (coins only; multicoin assets are held in armature-vault's `DaoReceiptVault`)
- **`capability_vault`** — Delegated capability management
- **`charter`** — Governance constitution document
- **`board_voting`** — Proposal submission, voting (`board_voting::vote`) and execution for board governance
- **`controller`** — Privileged execution path (bypasses voting)
- **`permissions`** — Permission bits a proposal type holds in `ProposalConfig.permissions`. Each `ExecutionRequest` carries its type's bits from mint time, and every framework mutator checks them (`proposal::assert_permitted`); controller requests are privileged and pass
- **`emergency`** — Protocol freeze and recovery; frozen and exempt types are keyed by the payload's `TypeName`, like the registry slots

## Notable Design Patterns

- **Per-type execution permissions** — a ticket authorizes only the mutations its proposal type was granted (`ProposalConfig.permissions`, see `internal_workings.md` §9), and may borrow only the capability types in its `borrow_scope`. Framework types hold fixed bits and scope; configs holding high-impact bits need 80% approval; only the 80% type-admin meta-types can grant bits or scope, and never inside a composite. A bypass-enabled type may not hold TYPE_ADMIN, MIGRATE, VAULT_EXTRACT or FREEZE
- **Whole-board vote for type admin** — `EnableBypassType`, `EnableProposalType` and `UpdateProposalConfig` configs must satisfy `quorum × approval_threshold ≥ 80%`, so a passing vote has YES from 80% of the board, not just 80% of votes cast. Default quorum 80%, threshold 100% (a single NO blocks)
- **Hot-potato pattern** for proposal execution — proposals must be consumed in a single PTB, preventing partial execution
- **Forward-only status transitions** — a live proposal moves `Active → Passed` only. Execution deletes it (`ProposalExecuted`), and anyone can delete it with `delete_expired_proposal` once voting expires (Active) or its execution window closes (Passed), emitting `ProposalExpired`
- **`controller::privileged_submit`** — proposals bypass voting and go directly to `executed`; no `ProposalPassed` event emitted
- **Event-only audit for single-PTB executions** — `submit_vote_execute`, `ticket_from_cap` and `privileged_submit` create no `Proposal` object; the proposal ID is minted like an object ID and the lifecycle events are the audit record. Only two-PTB `submit_proposal` shares a `Proposal<P>`
- **Read-only execution for cooldown-free types** — `submit_vote_execute_readonly` / `ticket_from_vote_readonly` / `ticket_from_cap_readonly` take `&OU` and skip the last-executed write, so single-vote trades leave the OU unmodified and do not serialise on it; `&mut OU` variants remain for types with a cooldown
- **Snapshot by roster version** — a proposal records the roster version at creation instead of copying the board; its voters are the members at that version, so the Proposal object's size does not depend on board size. `SetBoard` is an add/remove diff because the roster table cannot be enumerated
- **Staked governance** — delegates vote with stake locked in `armature_staking`, read as the weight at the end of the epoch before the proposal's snapshot epoch; quorum counts the OU's own stake total. Outcomes are decided at the deadline (`finalize`) unless a type opts in to early pass. Type-admin types and SpawnOU need 40% turnout, 80% YES, a 2-day delay and no early pass; Board-only entry points abort on staked OUs
- **Type-keyed registry** — `submit_proposal<P>` / `submit_vote_execute<P>` / `ticket_from_cap<P>` select the config by `P`'s slot; there is no caller-supplied type key to spoof. Display keys are human labels only, unique per OU, and resolvable back to the type for admin operations

## Org & Tribe Construction

`armature::org` exposes public constructors: `org::create_configured` builds a single-OU org (Board or Staked) with construction-time overrides, and `org::create_org_configured` builds a top OU governed by any `GovernanceTypeInit` with Board Officers and Members SubOUs wired as a tribe. `OrgBuilder` (`org::begin`, `add_subou`, `disable_type<T>`, `pin_to_subous<T>`, `finish`) builds any other shape in one PTB: a top OU (Board or Staked) with Board SubOUs as peers or nested to any depth, each with its own board, overrides, disabled default types, SubOU pins and freeze admin (an address, or the parent's vault as a vote would store it, which SpinOutSubOU needs), so a staked org gets its SubOUs without a post-creation vote. Every SubOU, built or voted, emits `SubOUCreated` and, when configured, `SubOUConfigured` (see `docs/org-builder.md`). `tribe::create_tribe` / `create_tribe_configured` are unchanged-behaviour wrappers over `org` with a Board top OU.

## Proposal Setup

`armature_proposals::tribe_setup` provides `create_org` / `create_org_configured` and `staked_controller_type_inits` (10% turnout, 50% for unpause and cap moves, 80% approval, 1-day delay) for staked top OUs; tribe variants wrap them.

## Borrow scoping

Borrow permissions combine a type-based scope with an optional per-capability ID restriction. `ProposalConfig.borrow_ids` (empty = no ID restriction; non-empty = the capability's object ID must also be listed) is copied onto `ExecutionRequest` at mint on every execution path; controller requests carry none and stay privileged. `proposal::assert_may_borrow` checks scope first (`EBorrowScopeDenied`) then IDs (`EBorrowIdDenied`, code 30); IDs can only narrow, never widen, the type-based scope. Any ID change — including narrowing or clearing — is a grant under the VAULT_BORROW permission rules (meta-types or privileged only; composite typed steps refuse it via `EGrantInComposite`). `UpdateProposalConfig` accepts an optional trailing `borrow_ids` field, applied in `admin_ops` and preserved by `apply_type_overrides`.

## Framework Proposal Types

The framework supports OU-lifecycle proposal types executed by handlers in `lifecycle_ops`. Alongside `CreateSubOU`, the `CreateConfiguredSubOU` type (payload in `ou`) lets a parent OU vote a SubOU into existence with its proposal types pre-enabled and configured via `ProposalTypeInit` overrides. It is a framework type with fixed `VAULT_STORE|VAULT_EXTRACT` bits (80% floor), is blocked inside SubOUs, is not default-enabled or re-enabled by SpinOutSubOU, and is refused as a composite step (`EGrantInComposite`) because its overrides are grants.

## Proposal Types

`armature_proposals` implements vote-gated proposal types executed by OU boards. `adopt_upgrade_cap` (executor `upgrade_ops::execute_adopt_upgrade_cap`) places a package's UpgradeCap into an OU's CapabilityVault (`VAULT_STORE`); the executor passes the cap by value and execution aborts with `ECapIdMismatch`/`EPackageMismatch` unless it is exactly the voted cap of the voted package, emitting `UpgradeCapAdopted`. This is the only production path for storing an UpgradeCap and makes `ProposeUpgrade` (whose executor also aborts with `EPackageMismatch` if the loaned cap does not upgrade `payload.package_id`) usable outside tests. Intended flow: a release sub-OU holds packages' UpgradeCaps with signer-api's address on its board; CI proposes, humans approve.

`armature_proposals` also has a `vault/` module set with the AdoptCap proposal type: a vote takes custody of any key+store object held at an address (payload names the object ID and type; `execute_adopt_cap<T>` aborts on cap-ID or type mismatch). `TreasuryCap<T>` and `UpgradeCap` are refused at construction, keeping AdoptCurrency/AdoptUpgradeCap; `SubOUControl` requires `execute_adopt_subou_control`, which validates the control against the named SubOU and rejects self-control. Emits `CapAdopted` and `SubOUControlAdopted` events; `type_permissions::adopt_cap()` grants `VAULT_STORE`. Opt-in type, not a default slot. ReleaseCap is its inverse: a vote sends one vault cap (payload names ID, type and recipient) to an address through `execute_release_cap<T>`, emitting `CapReleased`; `TreasuryCap<T>` (use ReturnCurrencyCap), `SubOUControl` and `ExternalExecutionCap<P>` are refused at construction.

## Recent Changes

- **2026-12-05 — staked governance**: new immutable `armature_staking` package and `armature::staked_voting`; `GovernanceConfig` and the proposal snapshot become enums; `SetStakedParams`; staked floors. Fresh framework publish required. See `changelog.md` and `docs/staked-governance.md`.
- **2026-09-29 — multicoin dependency removed**: `TreasuryVault` holds only coins; the batch multicoin send types are gone. Fresh deploy required. See `changelog.md`.
- **2026-09-29 — tribe setup and whole-board type admin**: `armature_proposals::tribe_setup` builds a tribe whose parents can use their `SubOUControl`s from creation; enabling a type or changing a type's config now needs YES from 80% of the whole board. See `changelog.md`.
- **2026-09-26 — package boundaries, borrow scope, bypass-safe bits, authenticated MintAllowance bypass (ROAD-39, ARMATURE-31)**: freeze-governance types move into the framework; `ProposalConfig.borrow_scope` limits `VAULT_BORROW` to named cap types; bypass types may not hold authority-graph bits; `MintAllowance<T>` is minted only through an allowlisted bypass entry. Placement rule in `docs/package-boundaries.md`. See `changelog.md`.
- **2026-09-26 — framework mutators gated by permission bits (ARMATURE-25 – 29, ROAD-39)**: requests carry their type's bits; board, type-registry, lifecycle, charter, freeze, treasury and vault mutators check them; framework types have fixed bits; EnableProposalType's floor is now 80%. See `changelog.md`.
- **2026-09-26 — per-type permission bits (ARMATURE-22, ARMATURE-23, ROAD-39)**: `ProposalConfig.permissions` (deny-by-default), `ExecutionRequest.privileged` (controller only) and `ou::assert_permitted<P>`; mutators are gated in follow-ups. See `changelog.md`.
- **2026-09-26 — emergency freeze keyed by Move type (ARMATURE-15)**: `freeze_type<P>` / `assert_not_frozen<P>` replace string keys on every execution path; mandatory exemptions are matched by type; freeze events carry `type_name`. See `changelog.md`.
- **2026-09-26 — table-backed board roster and snapshot-by-version voting (ARMATURE-13, ARMATURE-14)**: the roster moves out of the OU root into a versioned `Table`; proposals store `snapshot_version` instead of a roster copy; voting moves to `board_voting::vote(proposal, &OU, …)`; `SetBoard` becomes `{ to_add, to_remove }`. See `changelog.md`.
- **2026-09-25 — executed proposals are deleted, expired ones can be deleted by anyone (ARMATURE-12)**: `ticket_from_vote` consumes and deletes the `Proposal`; `delete_expired_proposal` replaces `try_expire` and also covers passed proposals whose execution window has closed. See `changelog.md`.
- **2026-09-24 — event-only audit for single-PTB executions (ARMATURE-11)**: atomic, bypass and controller executions emit events instead of creating a shared `Proposal<P>`; `ProposalCreated` gains `metadata_ipfs`. See `changelog.md`.
- **2026-09-24 — read-only OU on the atomic and bypass paths (ARMATURE-10)**: `&OU` variants of `submit_vote_execute`, `ticket_from_vote` and `ticket_from_cap` for types with cooldown 0; no OU write or write lock on the trading path. See `changelog.md`.
- **2026-09-24 — type-keyed proposal registry (ARMATURE-9)**: replaced the string-keyed proposal-type maps on `ou::OU` with one dynamic-field slot per enabled type, keyed by the payload's canonical `TypeName`. Removes the per-transaction rewrite of a root that grew with every enabled type, and removes the caller-supplied `type_key` from submission and execution calls. See `changelog.md`.

## Release Process

Packages whose UpgradeCap the release team holds are released through `.github/workflows/release.yml` (dry-run, propose, execute), which calls signer-api `/v1/armature/releases/*` with per-call GitHub OIDC tokens in GitHub Environment `release-<env>`. Every package is released on its own (ADR 0002): `release-on-merge.yml` dispatches `propose` for each recorded package a merge to main changed (`release_gate.py changed`), armature-app-api's releases page dispatches `execute` when the deciding vote lands, and the execute run's records PR is merged by the release GitHub App once `pr.yml` passes. `scripts/release_gate.py check` refuses a build while a local dependency has unreleased changes (against `sourceHash` in `deployments/<env>.json`) and a package unchanged since its last release unless `allow_unchanged`. See `docs/releases.md` and `docs/adr/0002-independent-releases.md`.

## armature_mvr

`armature_mvr` creates MVR `PackageInfo` objects for packages whose `UpgradeCap` an OU's vault holds: `package_info_ops::execute_create_package_info` takes a `CreatePackageInfo { cap_id, package_id, recipient }`, loans the cap (VAULT_BORROW, scope UpgradeCap), checks the package, mints the `PackageInfo` through MVR `package_info::new`, sends it to the recipient, and returns the cap in the same transaction, emitting `PackageInfoCreated`. Targets the ptu env. See `docs/armature-mvr.md`.
