= Security and Emergency Short Circuits

#import "../lib/template.typ": aside, principle

Armature's security is defense-in-depth. Eight independent layers, each addressing distinct threats. No single layer is sufficient alone. Their composition provides the guarantees.

== Type System as Foundation

The authorization produced when a decision is executed cannot be forged, stored, copied, or discarded. The type system enforces this at compile time --- not by convention, but by construction. A malicious contract cannot fabricate authorization because the language itself makes it impossible.

The same mechanism binds each authorization to the code that defines its proposal type. Nobody else can open it or close it, so the only way out of the transaction is through that type's handler. The built-in handlers act on what the voters approved and check anything the executor supplies against it, so the person who executes a decision cannot redirect it.

== Scoped Authority

An authorization carries only what its proposal type was granted: a set of permission bits and a list of capabilities it may borrow. Every function that changes an organization's state checks the organization, then the bit. The model is deny-by-default, and grants can be changed only by the strictest votes the framework has.

This is the layer that contains mistakes. A low-stakes action approved by a slim majority cannot be turned into a high-stakes one, a bundle of steps does not pool its powers, and a bug in one extension reaches only what that extension's types were granted.

The enforcement is itself checked mechanically: continuous integration fails if any public function in the framework accepts an authorization without checking it, and each guarded function has a test that it refuses a request holding every permission except the one it needs.

== Governance Thresholds

Every action carries an approval threshold, a quorum requirement, and timing constraints. Critical actions carry bars that governance cannot lower. Writing the rulebook --- enabling a type, reconfiguring one, enabling a bypass --- requires 80% of the whole board, or on a token-governed organization at least 40% turnout with 80% approval and a two-day delay. Any type that can move treasury funds, use or remove capabilities, rewrite the registry or migrate the organization requires 80% approval.

These floors are framework-enforced constants, applied wherever a configuration is written, including at creation. The rulebook cannot be rewritten, and a powerful action cannot be approved, by a slim majority of whoever turned up.

The floors do not extend to the roster. The bars for adding and removing board members are each organization's to set and default to a simple majority with no delay. An organization that leaves them there has entrusted every other guarantee to that majority.

== Timing Controls

Three timing mechanisms prevent velocity-based attacks.

- *Execution delay* --- a mandatory waiting period after passage. Even if an attacker controls the vote, the delay gives the minority time to observe and invoke emergency measures.
- *Cooldown* --- a minimum interval between executions of the same type. Prevents rapid-fire vault drains or governance reconfiguration.
- *Expiry* --- proposals that do not pass within their voting window, or pass and are not executed within their execution window, lapse. Stale proposals cannot be resurrected.

On token-governed organizations a fourth applies: voting weight is read from the end of the previous epoch, so tokens acquired for a vote already in progress, or borrowed for a single transaction, count for nothing.

== Emergency Circuit Breaker

Individual proposal types can be frozen while all other operations continue unaffected. The freeze is targeted, not total: freezing payments in one coin leaves payments in every other coin running.

Freezing is deliberately asymmetric. A freeze is triggered fast, by the holder of the organization's freeze capability, so a trusted responder can halt a suspect type without waiting for a vote. Undoing a freeze against the responder's wishes is slower and always collective. Freezes expire after a configurable duration (7 days by default), and the proposal type that lifts a freeze can be neither frozen nor disabled, so the emergency system can never lock governance out of its own rules.

The freeze is honored on every path that begins inside the organization --- ordinary votes, single-approval actions, steps of a composite, bypasses --- and is checked against the organization's own freeze object, so it cannot be sidestepped by presenting another organization's. A parent's override of a team it controls is, by design, not stopped by the team's own freeze.

== Hierarchy Controls

The organizational hierarchy provides isolation between parent and child.

A parent can pause a controlled team's execution, add or remove its board members, and reclaim delegated capabilities. Each is a governance action on the parent side. Controlled SubOUs cannot create their own SubOUs by vote, spawn successors, declare independence, or opt into no-vote execution: those types are framework-blocked for a controlled OU and unlock only when the parent releases it.

Delegation does not mean loss of control.

== Blast Radius Isolation

Each OU holds its own vaults as independent objects. There is no shared state between organizations at the framework level.

A compromised organization cannot access another's resources: every guarded function verifies that the authorization it was handed belongs to the organization whose object it is about to change. A capability moves between unrelated organizations only when both have voted. A vulnerability in one organization cannot propagate to others.

== Code Custody and Version Floors

Contracts that can be upgraded are only as trustworthy as whoever can upgrade them. The upgrade capabilities of Armature's core packages are held in the vault of an Armature organization and exercised only through proposals that name the exact code. The staking package, which guards token holders' ability to exit, is designed to be made immutable.

Every framework object also records the oldest code version allowed to act on it. When a vulnerability is fixed, raising that floor retires the vulnerable version for that object permanently, and authorizations issued by retired code are refused. A rehearsal script runs the whole procedure, routine upgrade and security upgrade alike, on a throwaway local network.

== Protocol Guarantees

These layers compose into the following invariants.

+ *No keys to the assets.* No address can move an organization's coins or capabilities, change its rules, or alter its membership except through that organization's governance. The one standing key, the freeze capability, can only halt, and governance can always lift the halt.
+ *No backdoors.* All authority is rooted in governance. The paths that execute without a vote in the organization being changed --- a parent's control of a SubOU, and an opt-in bypass --- are not escape hatches: the first exists only for an OU the parent already governs, and the second must be switched on by 80% of the whole board, can never hold the powers that redraw authority, and can be frozen or disabled the same way.
+ *Least authority.* An approved action can do what its type was granted and nothing else.
+ *Atomic execution.* Every decision executes as a single transaction. If any step fails, everything reverts.
+ *Blast radius isolation.* A vulnerability in one organization cannot reach another.
+ *On-chain auditability.* Every vote, every execution, every change of rules, and every movement in or out of a vault is recorded permanently as an event.

#aside[
  *What these guarantees do not cover.* They are properties of the framework. An organization that enables a third-party proposal type trusts that package's code, and whoever can upgrade it, with exactly the grant it gave. An organization that configures a powerful action for single approval has chosen to trust each board member with it. The permissions chapter lists the model's limits, and the application's Security page shows each organization where it stands.
]
