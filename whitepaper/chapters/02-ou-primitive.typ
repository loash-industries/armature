= The Organizational Unit

#import "../lib/template.typ": defbox, aside, principle

An organizational unit --- an OU --- is a composable, self-governing primitive on the Sui blockchain. It is what the wider ecosystem would call a DAO, built so that one OU can run a five-player crew and a tree of them can run an alliance.

#aside[
  *A note on status.* This paper describes what Armature does today and where it is going. Features that are implemented are described in the present tense; features that are designed but not built are marked _planned_. The core primitive, Board and Staked governance, the permission model, composite proposals, the SubOU hierarchy, migration, and the web application are implemented and published. Federation, the ticker registry and charter invariants are planned. The final chapter gives the status of every package and environment as of December 2026.
]

#aside[
  *A note on words.* Earlier drafts of this paper called the primitive a DAO and its children Sub-DAOs. The contracts name them `OU` and `SubOU`, and this revision follows the contracts. An _organization_ is what players run: one top-level OU and the SubOUs under it. The web application goes one step further and never shows the word OU at all: the top-level OU is the _organization_ and each SubOU is a _team_.
]

Traditional governance frameworks treat the organization as a single contract. Armature does the opposite: it breaks the organization into independent shared objects that can be accessed at the same time and combined in any configuration.

== Architecture Overview

Every OU is made of five shared objects. Each one exists independently on-chain.

#defbox[OU][The governance root. It holds the governance configuration --- a board roster or a set of staking parameters --- the lifecycle status, the pause flags, and references to its four companions. It is the identity of the organization. The registry of enabled proposal types hangs off it as one dynamic field per type, so the root stays a few hundred bytes however many types are enabled.]

#defbox[TreasuryVault][Multi-coin asset storage under governance control. Anyone can deposit any coin type, and anyone can sweep coins that were sent straight to the vault's address into the vault. Every withdrawal requires authority that governance has granted to a specific proposal type.]

#defbox[CapabilityVault][Storage for any Sui object with `key + store` abilities --- gate controller caps, upgrade caps, treasury caps, admin tokens. It supports immutable borrow, mutable borrow, temporary loan with guaranteed return, and permanent extraction. Its inventory is public. Putting a capability in is itself a governed action, so nobody can fill an organization's vault with objects it did not choose to hold.]

#defbox[Charter][The organization's constitution. Today the Charter is a lightweight on-chain object holding the OU's name, fixed at creation, and a metadata URI: a link to a document that describes the organization. Amendments update this pointer through a proposal, and the on-chain log records every change. _Planned:_ an integrity hash, explicit versioning, and codified rules that parametrize proposals directly, so the constitution is one the system reads and enforces, not just one humans interpret.]

#defbox[EmergencyFreeze][The circuit breaker. It allows selective, time-bounded freezing of individual proposal types. Freezing is triggered by whoever holds the OU's `FreezeAdminCap`, an owned object sent to an address chosen at creation. Lifting a freeze against the holder's wishes, and changing the freeze configuration, require proposals. Freezes expire after a configurable maximum duration (7 days by default), and the proposal type that lifts a freeze can never itself be frozen, so the emergency system cannot lock out governance.]

Why five separate objects?

This is a direct consequence of Sui's object model. Each object can appear in a different transaction at the same time. A treasury deposit does not block a proposal vote. A charter amendment does not wait for a capability loan to finish. Votes take the OU read-only, so members voting on different proposals never queue behind each other.

This parallelism matters for organizations with active operations.

== Built for the Cost of Running

On Sui, every write pays for the whole object written. An organization that votes daily cannot afford a root object that grows with its history. Three decisions keep the cost of an action flat as an organization ages.

- *The type registry is out of the root.* Each enabled proposal type is its own dynamic field, so submitting or executing a proposal touches the small root and one slot.
- *Proposals do not accumulate.* Executing a proposal deletes it. A proposal that expires can be deleted by anyone, and the storage rebate goes to whoever does the cleanup. Events, not objects, are the permanent record.
- *Fast paths leave nothing behind.* An action that one approval can pass, a controller override, and a bypass execution each run in a single transaction and create no proposal object at all. Their audit trail is the events they emit.

The board roster is a table rather than a list inside the root, for the same reason: a board of five and a membership of five thousand cost the same to vote in.

== Package Architecture

Armature is a family of Move packages, layered so that the part every organization depends on changes least.

#table(
  columns: (1fr, 2.1fr),
  table.header([Package], [Role]),
  [`armature_staking`], [Stakes, delegates and per-organization totals for Staked governance. It knows nothing about OUs, sits below the framework, and is designed to be made immutable after audit, so no upgrade can ever touch a holder's exit.],
  [`armature_framework`], [The kernel: the five objects, Board and Staked voting, the proposal engine, permission bits, composites, the SubOU hierarchy, bypass execution, migration, encrypted member notes, and the proposal types that change who may do what.],
  [`armature_proposals`], [The first-party library of everyday actions: treasury spending, currency issuance, deny-list control for regulated coins, capability custody, SubOU control, package upgrades, and one-call setup of a tribe.],
  [`armature_world_bridge`], [EVE Frontier integration: self-join for players whose in-game tribe is on an organization's allowlist.],
  [`armature_token`], [The Armature Network Token (ARMNT). A coin and nothing else.],
  [`armature_mvr`], [One proposal type that registers a package in the Move Registry while its upgrade cap stays in an OU's vault.],
  [`roles` \ `armature_vault`], [A shared notion of _who is asking_ (a player, a machine key, or the board of an OU) and a vault for in-game item receipts whose access list is written in those terms.],
  [`agreements` \ `hauling_agreements` \ `agreement_roles`], [Collateralized agreements between players and organizations, with claim gates that limit who may take one.],
  [`armature_trading`], [Proposal types that let an OU trade on the Trinary Exchange order book from its own treasury and receipt vault.],
)

#principle[The Package Boundary Is the Trust Boundary][
  The framework gives no package special treatment. The first-party proposal library is, mechanically, a third-party package that the Armature team happens to write: it receives exactly the authority each organization grants its types, and nothing more. A game studio or a player-run guild can publish its own action types on the same terms, and an organization opts in with one vote.
]

New proposal types can be added and existing handlers improved without touching the kernel. What the kernel does guarantee --- that an approved action can do only what its type was granted --- is the subject of the permissions chapter.
