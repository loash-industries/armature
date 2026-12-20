= Current Status and Roadmap

#import "../lib/template.typ": aside, principle

This chapter is a snapshot. It records what is published, where, and what is not yet built, as of 17 December 2026. Everything in it will date; the chapters before it describe the design the snapshot is measured against.

== In One Paragraph

Armature is live for EVE Frontier's cycle 8. The kernel, Board and Staked governance, the permission model, the proposal library, the governance token, the receipt vault and order-book trading are published on the network the game runs on, which is Sui testnet. Players create and run organizations through the web application at `armature.network`. Upgrades to the core packages are approved through an Armature organization. Armature is not yet on Sui mainnet, the staking package has not yet been frozen as immutable, and federation, the ticker registry and charter invariants are designs.

== What Is Published

Armature is published to three environments, all on Sui testnet. Each follows a different EVE Frontier world.

#table(
  columns: (auto, 1fr),
  table.header([Environment], [What it is]),
  [`live`], [The cycle 8 game world that players are in. Published 15 December 2026.],
  [`ptu`], [The cycle 8 test world. Releases are exercised here first; the framework and the proposal library are on their third version.],
  [`testnet_stillness`], [The cycle 7 world. Holds the packages that have not yet been republished for cycle 8.],
)

#table(
  columns: (1fr, auto, 1.6fr),
  table.header([Package], [Live \ (cycle 8)], [Notes]),
  [`armature_staking`], [Yes], [Upgrade key held by the release team. To be made immutable after audit.],
  [`armature_framework`], [Yes], [Upgrade key held by the release team.],
  [`armature_proposals`], [Yes], [Upgrade key held by the release team.],
  [`armature_token` (ARMNT)], [Yes], [Registered as `@armature/token`. Upgrade key held by the release team.],
  [`armature_mvr`], [Yes], [Released by hand for now.],
  [`roles`], [Yes], [Registered in the Move Registry. Released by hand for now.],
  [`armature_vault`], [Yes], [Registered in the Move Registry. Released by hand for now.],
  [`armature_trading`], [Yes], [Registered in the Move Registry. Trades against the live Trinary Exchange order book.],
  [`armature_world_bridge`], [No], [Published for cycle 7. Self-join awaits republication against the cycle 8 world.],
  [`agreements` \ `hauling_agreements` \ `agreement_roles`], [No], [Published for cycle 7.],
)

Package addresses, versions, source commits and upgrade custody for every environment are recorded in the repository's deployment records, which the release process itself maintains.

== The Application

The web application is in production at `armature.network` against the live environment, with a second instance for the test world. It was started in late November 2026. As described in its own chapter, it covers founding an organization, the public profile and directory, treasury and capability custody, proposals with security reviews, teams, token staking, the audit log, the security assessment, and release sign-offs. Notifications and forms for a handful of less common actions are not built.

Supporting it are an indexer that follows the framework's events and a data service that answers the application's questions about lists, search and history. Neither is trusted by the contracts.

== How Armature Is Released

Armature is the first organization to depend on Armature.

The upgrade keys of the staking, framework, proposal and token packages are held in the capability vault of a release team: a Board OU with two seats, one held by a person and one by an automated signing service. A release proceeds as follows.

+ A change is merged. Continuous integration checks that the package's source differs from what is on-chain and that everything it depends on is already released, then builds it.
+ After a human reviewer approves, the signing service rebuilds the same commit independently and proposes an upgrade naming its own digest. It votes yes.
+ The human board member reviews the proposal on the application's release page and casts the deciding vote.
+ The upgrade executes with exactly the code that was proposed. The upgrade key is loaned from the vault for the length of the transaction and returned.
+ The deployment record is updated automatically from the executed upgrade.

Each package is released on its own. Releasing the framework forces nothing on the packages that depend on it; they keep calling the version they were linked against until they are released themselves.

The release team's own rules need both seats to change, so neither the service nor the person can alter them alone.

== Assurance

- *Mechanical checks.* Continuous integration fails if any public function in the framework accepts an authorization without checking its permissions, or changes a versioned object without checking the version floor.
- *Denial tests.* Every guarded function has a test that it refuses a request holding every permission except the right one, and every version-gated function has a test that it refuses retired code.
- *Rehearsal.* A script runs a routine upgrade and a security upgrade end to end on a throwaway network.
- *Review.* The September permission work and the December staking work each went through internal security review, and their findings are recorded in the framework's own documentation alongside the fixes.

There is no formal verification of the contracts. The properties stated in this paper are enforced by the type system, checked by tests and tooling, and reviewed, not proved.

== What Changed Since the Previous Revision

The previous revision of this paper, in August 2026, described a board-only framework in which any approved action could in principle reach any part of an organization. Most of what is new in this revision answers that.

#table(
  columns: (auto, 1fr),
  table.header([When], [What]),
  [September 2026], [*The permission model.* Twelve permission bits, deny-by-default grants, fixed grants for framework types, floors enforced by the kernel, authorizations bound to the code that defines their type, and borrow scopes on the capability vault. The floor for enabling a type rose from 66% to 80% of the whole board.],
  [September 2026], [*Built for cost.* The type registry moved out of the root object, proposals are deleted on execution, single-transaction actions leave only events, and the roster became a versioned table. Emergency freezes became exact to the type.],
  [September 2026], [*Naming.* The primitive is an organizational unit (OU); the Direct and Weighted governance variants were removed.],
  [June to October 2026], [*Receipt vault and agreements:* organization-gated item storage, principals, and collateralized hauling agreements, published for cycle 7.],
  [December 2026], [*Version floors.* Every object can retire old code after a security fix.],
  [December 2026], [*Staked governance* and the staking package: holders, delegates, epoch snapshots, designated executors, unconditional exit.],
  [December 2026], [*Finer grants and bigger births.* Borrow IDs; any tree of teams in one transaction; teams voted into existence with their rulebook; generic adoption and release of capabilities; deny-list control for regulated coins.],
  [December 2026], [*Self-governed releases.* The ARMNT token, Move Registry support, the release team and its pipeline.],
  [December 2026], [*Cycle 8.* Fresh publication to the live world, with the vault and trading packages; version 2 of the organization profile; the web application.],
)

== Implemented, In Progress, Planned

#table(
  columns: (auto, 1fr),
  table.header([State], [Items]),
  [Implemented and live], [The five-object OU. Board governance. Staked governance. Permission bits, borrow scope and borrow IDs. Per-type parameters and floors. Single-approval execution. Composite proposals. SubOUs, controller types and spin-out. Whole-organization creation in one transaction. Bypass execution. Migration and succession. Emergency freeze. Version floors. Encrypted notes for boards. Treasury, currency, deny-list, capability-custody and upgrade types. ARMNT. The receipt vault and principals. Order-book trading. The web application.],
  [Implemented, awaiting cycle 8], [Self-join by in-game tribe. Hauling agreements and their claim gates.],
  [In progress], [Moving the package-upgrade handler into the kernel, so that upgrade keys held in a vault remain usable across a security upgrade. Letting a parent switch on a bypass for a team it controls, which self-join on a tribe's Members team requires. End-to-end testing of the version 2 profile. Tightening which packages may write to the type registry.],
  [Planned], [Sui mainnet. Making the staking package immutable. Federation between sovereign organizations. The ticker registry and recursive addressing. Charter integrity hash, versioning and enforced invariants. Notifications and intent-driven flows in the application. An extension guide and scaffold for third-party proposal types. Governance of in-game infrastructure such as gates and storage.],
)

== Known Gaps

Some things that members of an organization might reasonably expect do not exist, and are listed here so that nobody discovers them at a bad moment.

- A proposal cannot be cancelled, vetoed or withdrawn. It executes, or it lapses.
- Votes are yes or no and final. There is no abstention and no changing a vote.
- A stake cannot be partly withdrawn. A holder withdraws all of it and stakes the remainder again, which counts from the next epoch.
- A SubOU cannot be token-governed.
- A token-governed OU cannot act in a single transaction, cannot hold encrypted notes, and cannot be named as the member list of a shared vault.
- An organization's name cannot be changed.
- An organization cannot hold its own emergency brake: the freeze capability is used by an address, and a vote cannot take it from a holder who will not hand it over.
- Small payments have a fixed budget of 1% of a balance per 24-hour window; delegated minting has a per-call cap but no periodic budget.
- The framework's floors do not cover the roster. Member changes default to a simple majority with no delay, and each organization must raise those bars itself.
- Several housekeeping actions --- settling staked votes, executing passed proposals on a token-governed organization, deleting lapsed proposals, raising version floors after a security fix --- are open to anyone and therefore need someone, in practice an automated keeper, to do them.

== Direction

The order of work ahead follows from what organizations in the game need next, not from the order of the chapters in this paper.

First, finish cycle 8: bring self-join and agreements across, so a tribe can open its doors and contract with others on the live world. Second, make Armature's own governance as strong as the governance it offers: move the upgrade path into the kernel, freeze what should be frozen, and hand the network to its token holders. Third, make the interface disappear: notifications where players already are, flows that begin from what a member wants rather than from a proposal type, and only the decisions that concern them. Then the upward half of the mesh --- federation, tickers, and a charter the system can read.
