= Permissions

#import "../lib/template.typ": aside, principle, defbox

Who is allowed to do what is the question every organization exists to answer. In Armature the answer is not a role table that an administrator edits. It is a stack of independent checks, each owned by a different part of the framework, and an action happens only if every one of them says yes.

This chapter describes the whole stack: who may act, through which path, what the resulting authority may touch, which capabilities it may reach, when it may run, and who can change any of that.

#principle[The Permission Principle][
  People hold a voice --- a seat on a board or weight behind a delegate. Powers belong to _proposal types_, and exist only for the length of the transaction that carries out a decision. Where one person can act alone, it is because the organization configured exactly that, and it can be listed. By default, compromising one member's key yields one vote, not the treasury.
]

== The Model at a Glance

#table(
  columns: (auto, 1fr, 1fr),
  table.header([Layer], [The question it answers], [Who can change the answer]),
  [1. Voice], [Is this address entitled to propose, vote or execute in this OU?], [Roster proposals on a Board OU; staking and delegation on a Staked OU],
  [2. Vocabulary], [Is this kind of action enabled here, and what bars must a vote clear?], [Enabling and reconfiguring: the rulebook types, at 80% of the whole board. Disabling: the disable type's own bar],
  [3. Permission bits], [Which parts of the organization may this type of action change?], [The rulebook types only, in a standalone vote],
  [4. Borrow scope], [Which kinds of capability, and which exact objects, may it borrow from the vault?], [The rulebook types only, in a standalone vote],
  [5. Handler], [Which code may spend the authority, and with whose arguments?], [Nobody: fixed by the Move type system],
  [6. Standing conditions], [May it run now: delay elapsed, cooldown clear, not frozen, not paused, organization active, code version still trusted?], [Type configuration; the freeze admin; a controlling parent; package upgrades],
)

Layers 1 and 2 decide whether a decision can be _made_. Layers 3 to 5 decide what a made decision can _do_. Layer 6 decides _when_. The rest of the chapter takes them in turn.

== Voice: Who May Act

Seven kinds of actor can cause something to happen in an OU. Only the first three have a voice in its decisions.

#table(
  columns: (auto, 1fr, 1fr),
  table.header([Actor], [How one becomes it], [What it may do]),
  [Board member], [Named at creation, or added by a roster proposal, by the controlling parent, or by self-join where enabled], [Propose any enabled type. Vote on proposals opened while they were on the roster. Execute passed proposals. Read and write the board's encrypted notes.],
  [Delegate \ (Staked OU)], [Registers as a delegate; receives weight when holders stake behind them], [Propose, if their weight meets the proposing thresholds. Vote with their weight as of the previous epoch. Execute passed proposals, if their current weight still qualifies.],
  [Token holder \ (Staked OU)], [Stakes the organization's coin], [Choose, change and abandon a delegate. Withdraw at any time. No direct vote.],
  [Designated executor \ (Staked OU)], [Listed by the organization, up to sixteen addresses], [Execute proposals that have already passed. Nothing else.],
  [Freeze admin], [Holds the OU's freeze capability], [Halt any non-exempt proposal type for a bounded period, and lift that halt. Cannot propose, vote, execute, spend or change any rule.],
  [Controlling parent], [An OU whose vault holds this SubOU's control token], [Through the parent's own decisions: change the SubOU's board, pause and resume it, move capabilities in and out of its vault, release it.],
  [Anyone], [---], [Read everything. Deposit into the treasury. Sweep stray coins into the treasury. Settle a staked vote after its deadline. Delete expired proposals. Call an enabled bypass, if they satisfy its condition.],
)

Three details matter in practice.

*Voting rights are fixed when a proposal opens.* A member removed from the board can still vote on proposals that were open when they left; a member added afterwards cannot vote on them. A removed member loses the ability to _execute_ immediately, since execution checks the current roster.

*A founder has no residual power.* Creating an OU confers nothing that lasts. The founder is a board member if they put themselves on the board, and the freeze admin if they kept that capability, and is otherwise an outsider to the organization they created.

*Within one board, every seat is equal.* There are no per-member roles inside an OU. An organization that wants treasurers, recruiters and upgrade approvers to hold different powers gives each group its own team, with its own board and its own enabled types. A role is a team.

== Vocabulary: What Can Be Decided

An OU can decide only the kinds of thing it has enabled. Each enabled type has a slot in the OU's registry holding its governance parameters and its grant.

A new Board OU starts with a small default vocabulary: the roster types, charter update, the types that enable, disable and reconfigure types and bypasses, the two freeze-recovery types, and composites. A SubOU starts without the bypass types. A new Staked OU starts with the same set minus the roster types, plus a type for changing its staking parameters. Everything else --- spending, minting, upgrading, creating teams --- must be enabled, either by the founder at creation or by vote later, and in both cases under the same floors.

Types are identified by their Move type, not by a name. The slot for a treasury payment in one coin is distinct from the slot for the same payment in another coin, and a package cannot publish a look-alike type and have it treated as the original. Display names are labels; they carry no authority.

== From a Decision to an Authority

When a decision is executed, the framework mints an _execution request_: the hot potato introduced in the previous chapter. Every permission check in the system is a check on this object, so it is worth knowing what it carries.

#table(
  columns: (auto, 1fr),
  table.header([Field], [Meaning]),
  [Organization], [The OU the decision was made in. Every function that changes state first verifies that the object it is changing belongs to this OU. A request from one organization is useless against another.],
  [Proposal type], [Part of the request's Move type. Only the module that defines the type can open the request or close it.],
  [Permission bits], [The bits the type's slot held _at the moment of execution_.],
  [Borrow scope and IDs], [The capability types, and optionally the exact objects, the type may borrow. Copied from the slot at the same moment.],
  [Privileged flag], [Set only on a controlling parent's override. A privileged request passes every bit and scope check on the SubOU it was minted for.],
  [Version stamp], [The oldest code version trusted by the objects that produced it. Requests minted by retired code are refused.],
)

Because the grant is read at execution, not at submission, a revocation takes effect at once: a proposal that passed yesterday executes tomorrow with whatever its type is allowed to do tomorrow. Revoking a power disarms every pending decision that relied on it.

== Permission Bits

There are twelve permission bits. Each guards one family of state-changing functions in the framework. A proposal type holds no bits unless they were given to it: the model is deny-by-default.

#table(
  columns: (auto, 1fr, auto),
  table.header([Bit], [What a request holding it may do], [Floor]),
  [`BOARD_ADD`], [Add members to the board], [---],
  [`BOARD_REMOVE`], [Remove members from the board], [---],
  [`BOARD_SET`], [Apply additions and removals to the board in one change], [---],
  [`TYPE_ADMIN`], [Enable, disable and reconfigure proposal types], [80%],
  [`PAUSE`], [Pause or resume all execution in the OU], [---],
  [`MIGRATE`], [Move the OU into its terminal, migrating state], [80%],
  [`METADATA`], [Update the charter's metadata pointer], [---],
  [`TREASURY_WITHDRAW`], [Withdraw coins from the treasury], [80%],
  [`VAULT_STORE`], [Put a capability into the vault], [---],
  [`VAULT_BORROW`], [Borrow or loan a capability, within the borrow scope], [80%],
  [`VAULT_EXTRACT`], [Permanently remove a capability from the vault; create or destroy a SubOU's control token], [80%],
  [`FREEZE`], [Governance changes to the emergency freeze: lift a freeze, set its maximum length, edit the exempt list], [---],
)

The *floor* is a minimum approval threshold that follows the bit wherever it goes. Any type holding a bit marked 80% must be configured with an approval threshold of at least 80%, whether the type came from the framework, the built-in library or a third party, and whether its configuration was written by a founder or a vote. The five high-impact bits are the ones that move assets or redraw the lines of authority.

Two things need no bit at all. A proposal type may always read and write its own private state on the OU --- a spending counter, an allowlist --- because that state is keyed by the type itself and no other type can reach it. And the permissionless operations listed above take no request.

#aside[
  *Bits are coarse on purpose.* `TREASURY_WITHDRAW` covers every coin in the treasury at any amount; the bit says _whether_ a type may withdraw, not how much. Finer limits live in the type's own logic: the small-payment type keeps its own budget of 1% of a balance per 24-hour window, and the framework offers a rolling spend window that extension types can build on. When an organization grants a bit, it is trusting that type's code with the whole of the resource the bit guards.

  *`PAUSE` is sharp.* No built-in type holds it; it exists for extensions. A paused OU can execute nothing, including a proposal to resume, so a pause set this way can be lifted only by a controlling parent. A top-level OU has no built-in pause and should not grant one.
]

== Borrow Scope and Borrow IDs

A capability vault typically holds very different things side by side: a coin's treasury cap, the upgrade cap of a contract, the control tokens of three teams. `VAULT_BORROW` alone would let a type reach all of them. Two further limits narrow it.

The *borrow scope* is the list of capability types a proposal type may borrow. It is deny-by-default: a type with `VAULT_BORROW` and an empty scope can borrow nothing. The scope is exact down to the type parameter, so a type scoped to the treasury cap of one coin cannot touch the treasury cap of another.

*Borrow IDs* narrow the scope further, to specific objects. A parent with three teams holds three control tokens of the same type; pinning its "pause a team" type to one token's ID confines that type to that team. An empty ID list means no restriction beyond the scope. At most 32 IDs can be listed, and an ID never widens the scope: listing an object whose type is out of scope grants nothing.

Both limits apply to borrowing and loaning only. Extraction is governed by `VAULT_EXTRACT` alone and is not narrowed by scope or IDs, so a type that holds the extract bit is trusted with every capability in the vault. The built-in types that hold it take what they extract from the proposal the voters approved, and where a type both borrows and extracts, its code verifies that the two belong together.

== What the Built-in Types Hold

The types defined by the framework itself hold *fixed* grants. No configuration can add to them or take from them, which means the meaning of "add a member" or "enable a type" is the same in every organization.

#table(
  columns: (1fr, 1fr),
  table.header([Framework types], [Fixed grant]),
  [Add member; batch add members], [`BOARD_ADD`],
  [Remove member; batch remove members], [`BOARD_REMOVE`],
  [Set board], [`BOARD_SET`],
  [Update charter metadata], [`METADATA`],
  [Enable proposal type; disable proposal type; update proposal configuration; set staking parameters], [`TYPE_ADMIN`],
  [Enable bypass type], [`TYPE_ADMIN`, `VAULT_STORE`],
  [Disable bypass type], [`TYPE_ADMIN`, `VAULT_EXTRACT`],
  [Unfreeze a type; transfer the freeze admin; update freeze duration; update freeze-exempt types], [`FREEZE`],
  [Create a SubOU; create a configured SubOU], [`VAULT_STORE`, `VAULT_EXTRACT`],
  [Spin out a SubOU], [`VAULT_BORROW` scoped to the control token, `VAULT_EXTRACT`],
  [Spawn a successor OU], [`MIGRATE`],
  [Transfer assets out during migration], [`TREASURY_WITHDRAW`, `VAULT_EXTRACT`],
  [Composite], [none: each step carries its own],
)

Types from the built-in library, and from any other package, hold whatever the enabling vote gave them. Each package publishes the grant its types need, and a type enabled with less simply fails when it runs.

#table(
  columns: (1fr, 1fr),
  table.header([Library types], [Grant they need]),
  [Pay an address; fund another OU; small payment], [`TREASURY_WITHDRAW`],
  [Adopt a currency; adopt an upgrade cap; adopt any capability], [`VAULT_STORE`],
  [Mint; delegated mint], [`VAULT_BORROW`, scoped to that coin's treasury cap],
  [Burn], [`TREASURY_WITHDRAW`, `VAULT_BORROW` scoped to that coin's treasury cap],
  [Deny or allow addresses; pause or resume a regulated coin], [`VAULT_BORROW`, scoped to that coin's deny cap],
  [Return a currency's cap; release a capability to an address; hand a capability to a team], [`VAULT_EXTRACT`],
  [Upgrade a package; register a package in the Move Registry], [`VAULT_BORROW`, scoped to upgrade caps],
  [Add or remove a team's members; pause or resume a team], [`VAULT_BORROW`, scoped to control tokens],
  [Reclaim a capability from a team], [`VAULT_BORROW` scoped to control tokens, `VAULT_STORE`],
  [Configure delegated minting; configure self-join], [none: writes only its own state],
  [Self-join (world bridge)], [`BOARD_ADD`],
  [Deposit treasury coins to the order book; create a trading pool], [`TREASURY_WITHDRAW`],
  [Place and cancel orders; sweep proceeds back], [none],
)

Reading the second table against the floors gives a useful rule of thumb: every library type that takes coins out of the treasury or uses a capability in the vault sits behind an 80% approval threshold. Organizations that want some of those actions to be quick do not lower the threshold, which they cannot; they lower the _quorum_ for that one type, or hand the action to a small team. Types that hold no bits, such as placing an order from a trading account that was funded by an earlier decision, carry no floor, and their bars are the organization's to set.

== Granting and Revoking

A grant is a type's bits, its borrow scope and its borrow IDs. Changing any of the three, even to narrow it, follows one set of rules.

+ *Only the rulebook can grant.* A grant can be set or changed only by the three rulebook types --- enable a type, enable a bypass type, update a type's configuration --- or by a controlling parent's override. A third-party type that holds `TYPE_ADMIN` can enable and reconfigure types, but it cannot change anyone's grant.
+ *Granting takes most of the organization.* On a Board OU the rulebook types need yes from at least 80% of the whole board. On a Staked OU they need at least 40% turnout, 80% approval and a two-day delay. On a board of two or more, no single vote can grant a power.
+ *Grants stand alone.* A grant cannot be a step in a composite proposal, where it might ride along with something popular. It is always its own vote.
+ *Framework grants are fixed.* The rulebook can reconfigure a framework type's thresholds, within the floors, but not its bits. Its borrow IDs may be set, since they can only narrow.
+ *Changes apply from the next execution.* A grant takes effect the next time a request of that type is minted. So does a revocation.
+ *Taking power away is cheaper than giving it.* Disabling a type deletes its slot and with it the grant, and needs only the disable type's own bar: 80% of the votes cast, not of the whole board. The type's private state stays on the OU. A bypass should be withdrawn with the disable-bypass type, which also destroys its marker in the vault. Six types --- enable and disable a type, enable and disable a bypass, unfreeze a type, and transfer the freeze admin --- can never be disabled.

#aside[
  *The roster is the root.* These rules bind the vote that grants a power. They are only as strong as the board that casts it. The roster types hold no high-impact bit, so no floor applies to them, and they default to a simple majority of half the board with no delay. On a two-member board with default settings, one member can remove the other and then pass any grant alone. An organization that relies on the 80% rule should raise the bars on its roster types to match and give them a delay. The application's Security page reports any board where one member could take over.
]

== What Governance Cannot Lower

The following are constants of the framework. They hold for every OU, against every founder and every vote.

#table(
  columns: (1fr, 1fr),
  table.header([Rule], [Why]),
  [The three rulebook types require at least 80% approval, measured against the whole board], [Enabling a type or changing its configuration is a grant of power as real as handing over a key],
  [Any type holding a high-impact bit requires at least 80% approval], [A power is never cheaper to use than it was to grant],
  [On a Staked OU, the rulebook types and succession require at least 40% turnout, 80% approval, a two-day delay and no early passage], [Whole-electorate bars are unreachable when tokens sit idle; turnout plus delay is the substitute],
  [No voting period shorter than one hour; none longer than thirteen days on a Staked OU], [A vote must be observable, and a staked vote must fit inside the window for which past stake is recorded],
  [A type with a cooldown cannot be used in a composite], [A bundle would run it repeatedly with no cooldown between runs],
  [A controlled SubOU cannot create SubOUs by vote, release the ones it has, spawn a successor, or enable bypasses], [Creating, releasing and succeeding OUs belongs to the top of a tree, and a path that needs no vote must not be opened from inside a team],
  [A bypass type can never hold `TYPE_ADMIN`, `MIGRATE`, `VAULT_EXTRACT` or `FREEZE`, nor borrow an upgrade cap or a control token], [A path that runs without a vote must not be able to change who may do what],
  [The unfreeze and transfer-freeze-admin types can never be frozen or disabled], [The emergency brake must not be able to lock the steering],
)

== Acting Without a Fresh Vote

Three mechanisms let something happen without the full membership deliberating. They differ in kind, and are easy to confuse.

=== Single Approval

If a type's quorum is low enough that one yes passes it, and it has no execution delay, any board member can decide and act in one transaction. This is still a vote: the type's approval threshold, grant, cooldown and freeze status all apply. Whether a type is single-approval depends on its quorum and on the size of the board: on a two-member board the default quorum of half is already met by one vote. Lowering a type's quorum is a rulebook change and takes 80% of the whole board.

Single approval is the main operational lever in a hierarchy, and the main thing to audit. The web application lists every action in an organization that one member can take alone.

=== Controller Override

When a parent creates a SubOU, a _control token_ for that SubOU is placed in the parent's vault. Holding it makes the parent the SubOU's controller.

The parent exercises control through its own proposals. A controller type on the parent borrows the control token --- which requires `VAULT_BORROW` scoped to control tokens, and therefore an 80% approval threshold _on the parent_ --- and uses it to mint a privileged request on the SubOU. That request passes every permission check in the SubOU. No vote is taken there, and the SubOU's own freezes, pauses and cooldowns do not stop it: that is what makes it an override.

#table(
  columns: (1fr, 1fr),
  table.header([What a controller can do], [What bounds it]),
  [Add and remove the SubOU's board members], [The parent must have enabled the corresponding controller type and passed a decision under it],
  [Pause and resume everything the SubOU executes], [Only the controller can lift a pause it imposed],
  [Push a capability into the SubOU's vault, or reclaim one from it], [The capability moved is the one the parent's proposal named],
  [Release the SubOU into independence], [Irreversible: the control token is destroyed],
)

Two properties are worth stating without softening.

*Control cannot be split.* A privileged request is all-powerful on its SubOU, and an OU that holds a control token can enable any controller type on itself with 80% of its own board. Giving an OU the control token of a team is trusting it with that team entirely, not only with the one action intended. Borrow IDs let a parent with several teams confine a given controller type to some of them; they do not narrow what that type may do to the teams it can reach.

*Control flows one way.* A SubOU cannot act on its parent and cannot leave on its own: only its controller can release it, and the types that create, release and succeed OUs are blocked for it. In the standard tribe shape, the leadership controls the Officers and the Officers control the Members; nothing flows back up.

*A controlled team is not a locked box.* A SubOU still governs its own assets. If its board enables the asset-transfer type, it can move its coins and capabilities --- including a control token it holds for a team of its own --- to another OU by its own vote. The parent's answer is the remedies it always has: pause the team, change its board, reclaim what it handed down.

=== Bypass

Some actions should be authorized by a fact about the world rather than by a vote: _this wallet owns a character in our tribe_; _this address is on the payroll list_. A bypass lets an extension package check such a fact and, if it holds, execute one specific proposal type immediately.

An organization opts in per type, with the enable-bypass proposal: 80% of the whole board, or on a Staked OU at least 32% of all stake voting yes. Opting in places a marker for that type in the organization's vault. The marker is not a key. Anyone can see it, and holding a reference to it confers nothing, because only the package that defines the type can mint a request for it. That package's check _is_ the authorization. A vote to enable a bypass is a vote on that package's code.

The framework therefore limits what any bypass can ever do, independent of the package's quality:

- It can never hold the bits that change the authority graph, nor borrow an upgrade cap or a control token.
- It is subject to every standing condition: freeze, pause, cooldown.
- It is available to top-level OUs only.
- It is checked again on every use, so a later configuration change cannot quietly widen it.

The two first-party bypasses show the intended shape. Self-join holds `BOARD_ADD`, verifies that the caller's wallet owns an in-game character whose tribe is on the organization's allowlist, and adds exactly the caller. Delegated minting holds `VAULT_BORROW` for one coin's treasury cap, verifies the caller against an allowlist the organization maintains by vote, enforces a per-call cap, and can be shut off by a kill switch or a freeze.

== Standing Conditions: When an Action May Run

Even a properly authorized action runs only if the moment allows it.

- *Execution delay.* The type's waiting period since the proposal passed must have elapsed.
- *Cooldown.* The type's minimum interval since its last execution must have elapsed.
- *Freeze.* The type must not be frozen. A freeze applies to one exact type --- payments in one coin, not all payments --- and is checked on every path that begins inside the OU: ordinary votes, single approval, composite steps and bypasses.
- *Pause.* The OU must not be paused.
- *Lifecycle.* The OU must be active. An OU that has begun migrating to a successor accepts only the asset-transfer type.
- *Version.* The code attempting the action must be at or above the version floor of every object involved.

A controller's override is the one exception to the first four. A parent acts on a team regardless of the team's own delays, cooldowns, freezes and pauses, and regardless of which types the team has enabled. The parent's controller type is, of course, subject to the parent's own conditions.

== Emergency Authority

The freeze admin is the one actor with a unilateral power, and the power is strictly negative. Holding the OU's freeze capability allows freezing any proposal type that is not exempt, for up to the organization's maximum freeze duration --- seven days by default --- renewable for as long as the admin chooses. The admin can also lift their own freezes.

No freeze is beyond the organization's reach. The proposal type that lifts a freeze is exempt by construction: it cannot be frozen and cannot be disabled, so the board can always vote a frozen type back into operation. The asymmetry is the design: stopping is fast and needs one trusted responder; resuming against that responder's wishes is collective.

Three practical points follow.

- *Hold the capability at a multisig.* It is an ordinary owned object, and its holder can pass it on. The board cannot take it back by vote: the governed handover, which also lifts every freeze, needs the current holder to surrender the capability. A holder who will not cooperate can re-freeze what the board unfreezes, so an organization should choose its freeze admin as carefully as it chooses its board.
- *A team's freeze capability can sit with the parent.* When a team is created by vote, its freeze capability is placed in the parent's vault. While it stays there nobody can freeze the team's types directly --- the parent's pause is the brake --- and the parent can release the capability to a responder by vote. The parent needs it in the vault to release the team into independence later.
- *On a Staked OU the freeze admin is stronger than it looks.* With default settings, lifting a freeze by vote takes eight days there, while a freeze lasts seven and can be renewed. Unless the organization shortens the vote on its unfreeze type, the admin's halt cannot be overridden in time, and the freeze admin holds a real veto.

Pausing is the other brake. A controller can pause a SubOU outright, stopping every execution in it, and only the controller can resume it. In the standard tribe configuration one officer can impose a pause alone, while lifting it takes half the board: stopping is cheap, and on a board of three or more one compromised key cannot undo an emergency stop.

== Permissions Across a Hierarchy

A single OU has one board and one rulebook. Differentiated authority --- the thing most organizations mean by "roles" --- comes from arranging OUs.

The standard tribe is three OUs created in one transaction: a leadership OU, an Officers team it controls, and a Members team the Officers control. The setup that ships with the library enables the controller types on the two parents with a deliberate split:

#table(
  columns: (1fr, 1fr),
  table.header([Action on the team below], [Default policy]),
  [Add members; remove members; pause the team], [One member of the parent can do it alone, in one transaction],
  [Resume the team; reclaim a capability from it; hand a capability to it], [Half of the parent's board must vote],
  [Enable any new type of action on the parent itself], [80% of the parent's whole board],
)

The effect is a recognizable chain of command. Any officer can admit a recruit or stop a team that is misbehaving. On a board of three or more, no single officer can restart it, move its capabilities, or give the Officers new powers.

Larger organizations use the same pieces. A treasury council is a team whose board is the treasurers and whose vocabulary is the payment types. A package's upgrade approvers are a team whose vault holds the upgrade cap. A security team sits between a token-governed top and the operational teams, holding their control tokens. A tree of up to about sixty units can be created in a single transaction, each with its own board, rulebook and freeze admin.

== Beyond the OU: Roles on Shared Resources

Not everything an organization touches lives inside an OU. A shared warehouse, or a contract open only to certain parties, needs to ask a simpler question: _is this caller one of the people we mean?_ The companion `roles` package answers it with a small vocabulary of _principals_.

- A *player* principal is satisfied by one wallet address.
- A *machine* principal is the same check, for a service or bot key that is not a player.
- An *OU* principal is satisfied by any current board member of the named OU.

A resource maps each of its roles to a list of principals, and a caller holds a role if they satisfy any one of them. The receipt vault uses three roles: deposit, withdraw, and edit, where edit is the right to change the lists. A shared store between two tribes reads as policy rather than code: the members of both tribes may deposit and withdraw, a named trading partner may too, and one tribe's officers administer the list. If the partner goes rogue, any officer removes them.

Each vault has an _anchor_ OU that is always an editor and cannot be removed, so the board can always undo what one member granted. When the anchor OU migrates, the anchor can be moved to the successor it voted for, and to nowhere else.

Agreements use the same principals as a claim gate: a hauling contract can be reserved for one player, for a set of machine keys, or for the board of an OU.

Because an OU principal means "a board member", it admits nobody when it names a Staked OU. Token-governed organizations grant such access to their Board teams.

== Authority Over the Code Itself

Every permission above is enforced by code, so the last question is who may change the code.

Each package has an upgrade capability. Whoever controls it can publish a new version of that package, and a new version of a package can change how the proposal types _it defines_ spend the authority organizations have granted them. The blast radius of an upgrade key is therefore every grant held by that package's types, in every organization. The framework cannot remove this risk for other packages, and an organization cannot pin a package to a version. Three measures contain it.

*The kernel constrains the library, not the reverse.* The permission checks live in the framework. No upgrade of the proposal library, or of any third-party package, can give its types a bit they were not granted or a capability outside their scope.

*Upgrade keys are held by organizations.* The upgrade capabilities of the framework, the proposal library, staking and the token sit in the vault of an Armature OU --- the release team. An upgrade is a proposal that names the exact package and code digest. Continuous integration builds the change and proposes it; a signing service rebuilds it independently and proposes only its own digest; a human board member casts the deciding vote. The release team's own rulebook can change only with every member's agreement. One procedure still takes the keys out of the vault: the upgrade handler lives in the proposal library, which is linked to one framework version, so before a security upgrade that retires that version the board releases the upgrade capabilities to a board member by vote and adopts them back afterwards. Moving the handler into the kernel, which removes that step, is in progress.

*What must never change is designed to become immutable.* The staking package, which guards holders' exit, is built to be made immutable after audit. The token package contains nothing but the coin's definition and read-only views.

Old code is the other half of the problem: on Sui, every published version of a package stays callable forever. Each framework object therefore carries a _version floor_, and every state-changing function refuses to run from a version below it. After a security fix, raising the floors --- which anyone can do, object by object --- switches the vulnerable version off for good. Authorizations minted by a retired version are refused by current code, and decisions reached under retired code must be proposed again.

== How the Application Shows It

A permission model that only auditors can read protects nobody. The web application translates every layer into plain language at the point of decision.

- Each enabled type shows its bits as sentences --- "Withdraw from the treasury", "Remove capabilities" --- and its scope as "May borrow".
- Each type is badged when it is instant for the viewer, when it runs without approval, when it is frozen, and when it is freeze-exempt.
- Each open proposal carries a security review graded _Routine_, _Review carefully_ or _High risk_. A high-risk proposal cannot be approved until the voter confirms they have read the review.
- A Security page gives a verdict for the whole organization: what is at stake, the fewest keys that could move each asset, findings such as one key running everything or one member being able to take over, and the full permission map.
- The capability vault is described by what it allows --- "can upgrade four packages" --- rather than by object IDs.

== Three Walk-throughs

*Paying a supplier.* The organization has enabled the pay-an-address type for its coin, by a vote of 80% of the whole board that granted `TREASURY_WITHDRAW`. A member proposes a payment naming the supplier and the amount. It passes when the type's quorum is met and at least 80% of votes are yes. Any current member executes it. The handler withdraws the named amount to the named address. The executing member could not have changed either, and the same authorization could not have touched the board, the charter or the vault.

*An officer admits a recruit.* The Officers team holds the control token of the Members team, and its add-members controller type is configured for single approval. An officer submits, approves and executes in one transaction. On the Officers side, the request borrows the control token, which the type's scope permits. On the Members side, a privileged request adds the recruit. No vote is held in the Members team. The officer could not have used the same action to move a coin: on the Officers side the type holds no treasury bit, and on the Members side the request can be spent only by that type's own handler, which does nothing but add the addresses the proposal named.

*A key is stolen.* An attacker gains one board member's wallet. They can propose, cast one vote on each open proposal, and execute proposals that have legitimately passed, with the arguments those proposals already fixed. They can take any single-approval action the organization has configured, which is exactly the list the Security page shows. They cannot grant themselves anything, because grants need 80% of the board --- provided the organization has not left its roster open to a single approval, which the Security page would have flagged. The board removes the compromised seat with a roster proposal, and the freeze admin can halt the exposed types in one transaction while it does.

== Limits of the Model

The model is deliberately simple, and some things it does not do.

- *Bits are per resource, not per amount.* Spending limits, per-coin limits and per-recipient limits are the business of a type's own logic, and are only as trustworthy as that type's package.
- *Extraction is not scoped.* A type with `VAULT_EXTRACT` is trusted with the whole vault.
- *Control is indivisible.* A parent cannot hold "pause only" over a team.
- *The freeze admin is an address, not an organization.* No built-in type lets an OU freeze using a capability in its own vault, and a vote cannot remove a freeze admin who will not hand the capability over.
- *There is no veto or cancel.* A passed proposal can be stopped only by freezing its type, by a controlling parent pausing the OU, by revoking the type's grant, or by letting its window lapse.
- *The roster is outside the floors.* The bars on adding and removing board members are each organization's to set, and the defaults are low.
- *An override ignores the team's own brakes.* A team's freeze does not stop its parent.
- *A Staked OU cannot react.* Every emergency power on one belongs to a freeze admin or a Board team.
- *Circular control is not detected.* A SubOU records its control token, not its controller, so the framework cannot walk the chain to stop an OU from adopting the control of its own ancestor.
- *Package trust is real.* Enabling a third-party type extends trust to whoever can upgrade that package, within the grant given.
