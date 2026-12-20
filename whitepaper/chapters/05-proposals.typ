= Proposal System and Extensibility

#import "../lib/template.typ": aside, principle

== What Is a Proposal

A proposal is a statement of intent backed by a decision. It is the primary mechanism through which an organization's state changes, and all authority is rooted in governance: there are no owner keys and no administrator who can act on an organization's assets from outside it.

Every action an organization takes --- spending from its treasury, delegating a capability, amending its charter, creating a team, changing its own rules --- is expressed as a proposal of a specific _type_. Members issue proposals; members vote on them; the system executes the result.

Proposal types are the vocabulary of the organization. Each type is a word in that vocabulary --- a specific kind of action the organization knows how to perform. The set of enabled types defines the full range of what the organization can do.

An organization that has not enabled treasury payments cannot pay anyone. One that has not enabled team creation cannot create teams. Enabling a type is the first and coarsest layer of permission; what each enabled type is then allowed to touch is the second, and is the subject of the next chapter.

== How Proposals Work

A proposal moves through a strict, forward-only sequence: it is created, voted on, and either passes or expires. If it passes, it is executed. No transition is reversible, and there is no cancel. The governance record is an append-only log of organizational decisions.

=== Creation and Voting

A proposal is created by a member entitled to propose. At creation the framework fixes the electorate: the roster as it stands, for a Board OU, or the stake as it stood at the end of the previous epoch, for a Staked OU. Later changes to either do not alter who may vote on this proposal or with what weight.

Each voter casts one vote, yes or no. Votes are final. A proposal passes when two conditions hold together: _quorum_ --- enough of the electorate's weight has voted at all --- and the _approval threshold_ --- enough of the weight that did vote is in favor. On a Board OU it passes the instant both hold. On a Staked OU the outcome is settled at the deadline, unless the type allows early passage.

=== Execution

Execution is separate from passage. A passed proposal may still be subject to an execution delay, a cooldown since the last action of the same type, a freeze, or a pause. When the window opens, someone entitled to execute does so: a current board member, or on a Staked OU a delegate with enough weight or a designated executor. The window is finite: a passed proposal that nobody executes eventually lapses.

On execution, the framework produces a one-time authorization --- a _hot potato_. It must be consumed in the same atomic transaction in which it was created. It cannot be stored, copied, or discarded. If anything fails, the entire transaction reverts and nothing changes.

Two properties of this authorization carry most of the system's security.

It is *bound to its handler*. Only the code that defines a proposal type can spend an authorization of that type. The built-in handlers take what matters from the proposal the voters saw --- the recipient, the amount, the object --- and check anything the executor must hand in against it. The member who presses "execute" cannot redirect a payment or substitute a different capability. A third-party type gives the same assurance only if its code does the same, which is part of what an organization judges when it enables one.

It is *bound to its grant*. The authorization carries exactly the permissions the organization gave that proposal type, and every function that changes organizational state checks them. An approved charter edit cannot be spent on a withdrawal.

There is no general-purpose capability to steal and no role to impersonate. Authority exists only for the length of one transaction, for one purpose.

=== Once It Is Over

An executed proposal is deleted; the events it emitted are its record. A proposal that expires unpassed, or passes and is never executed, can be deleted by anyone, who collects the storage refund for doing so.

== Five Ways to Reach Execution

Every change to an organization passes through the same authorization and the same permission checks. What differs is how the authorization comes to exist.

#table(
  columns: (auto, 1fr, 1fr),
  table.header([Path], [What authorizes it], [Typical use]),
  [Vote, then execute], [A proposal that passed its quorum and approval threshold], [Any decision that needs deliberation or a delay],
  [Single approval], [One member's vote, where the type's own configuration lets one vote pass and sets no delay. Submit, vote and execute happen in one transaction. Board OUs only], [Routine actions an organization has chosen to delegate to any one member],
  [Composite], [One passed proposal that bundles several steps; each step is authorized separately as it runs], [Multi-step decisions that must happen together or not at all],
  [Controller override], [A parent OU's own decision, exercised through the control token it holds for a SubOU], [Managing a team: adding members, pausing it, reclaiming a capability],
  [Bypass], [An outside condition that an extension package checks, for a type the organization has explicitly opted in], [Self-join by in-game tribe; delegated minting],
)

The last two execute without a vote _in the organization being changed_. Neither is an escape hatch: the first exists only for an OU that a parent already governs, and the second must be switched on by the organization itself under the strictest approval bar the framework has. Both are treated in the permissions chapter.

== Per-Type Governance Parameters

Different actions deserve different levels of scrutiny. Governance parameters in Armature are configured _per proposal type_:

- *Quorum* and *approval threshold* --- the two bars a vote must clear.
- *Proposer threshold* --- the weight needed to open a proposal of this type.
- *Voting period* --- how long the proposal stays open.
- *Execution delay* --- a waiting period between passing and executing.
- *Cooldown* --- a minimum interval between executions of this type.
- *Composability* --- whether the type may appear as a step in a composite.
- *Early passage* --- on Staked OUs, whether an overwhelming yes can close the vote before the deadline.
- *The grant* --- the permission bits the type holds and the capabilities it may borrow.

A routine profile update might need a simple majority with no delay. A treasury withdrawal might add a 24-hour delay so the organization can react if a proposal passed too quickly. A constitutional change might require 80% approval, a 48-hour review window, and a 7-day cooldown.

The governance configuration itself encodes the organization's risk model. High-stakes actions get higher bars.

== Safety Rails

Governance must not be able to weaken itself by accident or by capture. Four rails are constants of the framework. No configuration, founder or vote can lower them.

*The rulebook floor.* Three proposal types write the rulebook: the one that enables a new type, the one that reconfigures an existing type, and the one that enables a bypass. On a Board OU each must be approved by at least 80% of the _whole board_ --- not 80% of whoever happened to vote. By default they require 80% of the board to vote and every vote to be yes. On a Staked OU, where idle tokens make whole-electorate bars unreachable, the equivalent is at least 40% turnout, 80% approval, a two-day execution delay and no early passage.

*The power floor.* Any proposal type that is allowed to withdraw from the treasury, borrow or extract capabilities, rewrite the type registry, or migrate the organization must carry at least an 80% approval threshold, however it came to be enabled.

*The founder gets no discount.* Rules chosen at creation pass through the same checks a later vote would face. A founder cannot seed a weaker rule than the organization could vote for itself.

*Governance cannot be switched off.* Six types can never be disabled: the two that enable and disable types, the two that enable and disable bypasses, and the two freeze-recovery types. An organization can always extend its rules and can always lift a freeze.

One thing sits outside the rails, and it matters. The types that add and remove board members hold no high-impact power and so carry no floor; by default they pass on a simple majority of half the board, with no delay. Since whoever controls the board controls every vote, the rails are only as strong as the bars an organization sets on its own roster.

#aside[
  Earlier revisions of this paper described a 66% floor for enabling a new proposal type. Since the permission model shipped, enabling a type is also the act that grants it its powers, and the floor rose to 80% of the whole board.
]

== Extending the Vocabulary

The proposal system is open by design. Armature ships a built-in set of types covering the rulebook, membership, charter amendment, emergency controls, team creation and control, migration, treasury spending, currency issuance, capability custody, package upgrades, and order-book trading. But this set is not closed.

Any developer can define new proposal types. A bounty payment, a token distribution, a custom access-control action --- each can be implemented as a type in the developer's own package and adopted by any organization that chooses to enable it. The framework handles voting, thresholds, timing, and authorization for all types equally.

The developer's package declares which permissions its type needs. The organization's enabling vote grants them, or does not. Enabling a type is therefore the trust decision: it is a vote on that package's code, bounded by exactly the grant the vote names.

This turns the organization from a closed product into an open protocol. The governance engine is a platform. Proposal types are its applications.

== Proposal Composition

Many governance operations are naturally multi-step. Seating two new officers, removing the one they replace, and publishing the amended charter is a single logical decision expressed as several separate votes under a simple proposal model. This fragmentation creates coordination risk: what if the removal passes and the appointments fail?

Proposal composition solves this. Taking inspiration from Sui's Programmable Transaction Blocks, composite proposals bundle a sequence of steps into a single governance decision. Members vote once on a coherent plan.

"Add two officers, remove one, and publish the new charter text" becomes one proposal, one vote, one atomic execution. At execution the steps run in order through a hot-potato pipeline that must be completed in the same transaction; if any step fails, everything reverts.

The composition rules are framework-enforced.

- A composite bundles up to sixteen steps, and composites cannot nest.
- Only types an organization has marked composable may appear as steps, and a type with a cooldown can never be composable: a bundle must not be a way around a rate limit.
- The bundle's governance configuration is the component-wise _maximum_ of its steps' configurations: the strictest quorum, the highest approval threshold, the longest delay, the highest proposer threshold. Composition can only tighten the bar.
- Steps do not pool their powers. Each step runs with its own type's grant and nothing else.
- Each step is re-checked when it runs: the type must still be enabled, not frozen, and the organization not paused.
- A composite can never grant permissions. Changing what a type is allowed to do always takes its own standalone vote.
- Steps are fixed when the proposal is written. A later step cannot refer to an object that an earlier step creates, so creating a team and then funding it remain two decisions.

This shifts governance from approving individual operations to approving organizational intent. The proposal becomes a document that describes what the organization wants to achieve, and the system executes it as a whole.
