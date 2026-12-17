= The Application

#import "../lib/template.typ": aside, principle

A protocol that only its authors can operate organizes nobody. The test of Armature is whether a tribe leader who has never read a line of Move can found an organization, see what it owns, and understand what they are approving before they approve it.

The web application at `armature.network` is where that happens. This chapter describes what it does today.

== Design Principles

#principle[Rules, Not Trust --- in Plain Words][
  The interface never says "OU" and never says "DAO". A player runs an _organization_; under it are _teams_; each has a _board_, a _treasury_ and a list of _proposal types_. On a board, members _approve_ and _reject_. Only token-governed organizations _vote_. The vocabulary of the contracts stays in the contracts.
]

Four further principles shape every screen.

*Actions live where the thing is.* There is no "new proposal" form with a dropdown of forty types. A member who wants to pay someone presses _Withdraw / send_ on the treasury. A member who wants a new officer presses _Add_ on the board. The application works out which proposal type that is, whether it is enabled, and what will happen next.

*The button tells the truth about what happens next.* Before a member signs, the application evaluates the organization's rules for that member. If their approval alone passes the action and nothing delays or blocks it, the action executes in one transaction and the caption says so: _your approval alone passes this, so it executes in one transaction_. Otherwise the button reads _Propose_, with the reason. If the type is not enabled at all, the form says that, and where to enable it.

*Consequences come before signatures.* Every open proposal carries a plain-language review of what it would change, graded _Routine_, _Review carefully_ or _High risk_. Changes to an organization's public profile are shown as a field-by-field comparison with a preview of the result. A high-risk proposal cannot be approved until the member confirms they have read the review.

*Reading needs nothing.* Every organization is public. Its treasury, vault, board, rules, proposals and history can be read without a wallet. A wallet is needed only to act.

== Wallets, Sign-in and Gas

Members connect a Sui wallet --- EVE Vault, the wallet EVE Frontier players already use, or any other. The application never holds keys and never asks for a recovery phrase. Every change to an organization is a transaction the member reviews and signs in their own wallet, and pays the gas for.

Signing in is separate from acting, free, and moves nothing: the wallet signs a short message, which lets the application show a member the organizations they belong to and the proposals waiting for them.

== What a Visitor Sees

A visitor with no wallet finds three things.

- *Guides.* A _Learn_ section in five parts: getting started, how it works, task guides, safety, and help. It begins with "What Is Armature?" and includes guides to setting up a tribe, approving a proposal, paying from the treasury, adding a team, funding a treasury from a contract, and what to do about a stolen wallet.
- *A directory of organizations.* Public tribes and organizations, searchable and filterable by how they are governed, by play style, and by whether they are recruiting. Each card shows members, delegates, treasuries, teams and open proposals.
- *Organization pages.* Each top-level organization has a public address built from its name, and an _About_ page it writes itself.

== Founding an Organization

Creation is a four-step form that ends in a single transaction.

+ *The organization.* A starting template --- _Basic Player Organization_, the default tribe shape, or _Custom_ --- then a name, icon, description, tagline and up to three organization types. An optional section collects the rest of the public profile: banner, website, social links, recruiting status and how to join, languages, a contact for diplomacy, a link to the charter text, and landing-page text. The founder chooses who decides: _a board_, or _token holders_. For a token-governed organization the form asks for the coin, the minimum turnout, the minimum stake to vote, the share of stake needed to propose, and the executors. Finally the founder names the emergency-freeze admin; the form recommends a multisig and defaults to the founder.
+ *Teams.* A tree of teams under the organization, each started from a template: Officers, Line Members, Treasury council, Currency issuer, Package upgrade approvers, Solo operator, or blank.
+ *Starting proposal types.* For each unit, the actions it starts with and their thresholds, editable before anything exists.
+ *Review and create.* The whole structure is summarized as one transaction with a stated number of steps. Signing it creates every unit, vault, charter and control relationship at once.

== The Organization Page

An organization's page opens with its name, a line of status badges --- token-governed, execution paused, paused by parent, how many types are frozen, whether the viewer is on the board --- and, for a member, a banner counting the proposals that need their approval. Below are its sections.

#table(
  columns: (auto, 1fr),
  table.header([Section], [What it shows and allows]),
  [About], [The organization's published profile: banner, tagline, description, landing text, types, recruiting, links, languages, contact. Anyone who governs the organization can edit it; the edit is a proposal.],
  [Overview], [Governance style, whether execution is running, how many types are enabled, open proposals. The treasury with _Deposit_, _Withdraw / send_ and _Claim into the treasury_. The capability vault, described by what it allows. The board, with _Add_, or the delegates on a token-governed organization. The list of teams.],
  [Hierarchy], [The whole tree of the organization, with each unit's treasury and capabilities and a total across all treasuries.],
  [Proposal types], [Every enabled type with its thresholds, timing, permissions and what it may borrow. Enable a type, disable one, or edit many configurations at once.],
  [Proposals], [Open proposals with their reviews and voting controls, and the history of past ones.],
  [Currency management], [Shown when the vault holds a coin's treasury cap: mint, burn, or give up minting rights.],
  [Audit log], [Every movement of coins and capabilities in and out of the treasury and vault, filterable by direction, kind and coin.],
  [Security], [An overall assessment, what is at stake, findings, the fewest keys that could move each asset, emergency controls, and the full permission map.],
  [Settings], [Status, parent control, the longest possible freeze, what is frozen now, freeze-exempt types, and the on-chain addresses of the organization's objects.],
  [New team], [Create a team from a template, by proposal.],
)

A team's page is the same page, opening on its overview and without the sections that apply only to a whole organization.

== Deciding

A proposal appears as a card: what it would do, its review, who has responded, and how long remains. The controls offered depend on who is looking and what the rules allow.

- A board member sees _Approve_ and _Reject_. If their approval is the one that passes the proposal and no delay applies, the button is _Approve and execute_.
- A delegate in a token-governed organization sees _Vote yes_ and _Vote no_. After the deadline, anyone sees _Finalize_, since settling a result is open to all.
- Once a proposal has passed and its delay has elapsed, anyone entitled to execute sees _Execute_.

Routine actions feel like using an ordinary application: a treasurer on a council that allows small payments by one member presses send, signs once, and the payment is made. Significant actions feel like what they are: a proposal, a review, a wait for colleagues.

== Money and Custody

Depositing is open to anyone with a wallet. Sending takes a recipient chosen by searching for a player or an organization by name, or by pasting an address; choosing an organization pays into its treasury. If the coin cannot be paid out yet, the form offers to propose enabling it.

The capability vault is presented as abilities, not objects --- _can upgrade four packages_ --- and a member can propose depositing a capability they hold. The audit log makes every past movement accountable to a transaction.

== Teams and Emergencies

A team is created from its parent's page and managed from its own. Members can be added by the team's own board or, where the organization is set up for it, by the parent in one step. A parent can propose pausing a team, with a plain warning that everything in the team stops, and resuming it.

Emergency controls sit on the Security page. The holder of the freeze capability can freeze every non-exempt type in a unit at once, with no approval, for the longest period the organization allows. The page states who can freeze, and that lifting a freeze takes either the same holder or the board.

== Token-Governed Organizations

On a token-governed organization the board card is replaced by delegates. A holder can stake behind a delegate, register as a delegate, move their stake, or withdraw it. The interface is explicit about timing: new stake counts for votes from the next epoch.

== Release Sign-offs

One page serves a specific kind of team: the approvers of package upgrades. Each pending upgrade, proposed by the automated build, appears with the package and the exact code it would install, and the human approver votes there. When that vote passes the proposal, the application triggers the execution. Armature's own releases go through this page.

== How It Is Built

The application is server-rendered, so organization pages and guides are readable by search engines and assistants without running any code. Current state --- balances, boards, rules, open proposals --- is read directly from the chain. Lists, search and history come from an indexing service that follows the framework's events. Profile documents and banner images are stored off-chain and referenced from the charter. Nothing in the application is trusted by the contracts: every rule it displays is enforced on-chain whether or not the application is used.

== Not There Yet

The application covers the everyday life of a board-run organization and the core of a token-governed one. Several things are absent.

- *Notifications.* Proposals that need a member are shown when they visit; nothing reaches them elsewhere.
- *Some actions have no form.* Removing a board member and replacing a board wholesale are supported by the contracts but must be proposed by other means. Enabling bypasses, delegated minting, trading types and changes to staking parameters are not offered from the interface.
- *Cleanup.* Lapsed proposals are listed as deletable by anyone, but the interface offers no button for it.
- *Sponsored transactions.* Members pay their own gas.
- *Cancelling a proposal.* The contracts have no cancel, so neither does the interface.

The long-term direction is the one the project's roadmap calls the disappearing interface: members describe what they want, see only the decisions that concern them, and act where they already are.
