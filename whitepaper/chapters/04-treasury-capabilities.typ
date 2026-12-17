= Vaults and Resource Sovereignty

#import "../lib/template.typ": defbox, aside

An organization's power comes from what it controls. Armature separates organizational resources into two categories: fungible assets and capabilities. Each has its own vault, its own access patterns, and its own role in the system. Together they form the organization's resource sovereignty layer --- everything it owns, holds, and can act with.

Both vaults share one principle: getting value in is easy; getting it out requires authority that governance has granted.

== TreasuryVault

The TreasuryVault represents the organization's economic capacity. It holds fungible assets --- coins, tokens, any on-chain currency --- under collective custody.

Anyone can deposit into an organization's treasury. Members, outside parties, revenue-producing contracts. No vote is needed. Coins sent directly to the vault's address, as a contract that has never heard of Armature would send them, are not lost: anyone can sweep them into the vault, and they can land nowhere else. This makes the treasury a natural accumulation point: dues flow in, revenue flows in, grants flow in.

Withdrawals are a different matter. The treasury is not a wallet that members can draw from. A withdrawal can be made only by a proposal type that the organization has explicitly granted the right to withdraw, and any type holding that right must carry at least an 80% approval bar. Every spend is a decision.

The built-in library offers three ways to spend:

- *Pay an address* --- any amount the treasury holds, to any recipient.
- *Fund another organization* --- straight into its treasury.
- *Small payments under a budget* --- a rate-limited type that can spend at most 1% of a coin's balance in each 24-hour window, measured when the window opens. An organization can give this type a lighter approval process and use it for recurring costs without convening a full vote each time; the limit, not the vote, bounds the damage.

This asymmetry is deliberate. It maximizes the organization's ability to accumulate resources while maintaining strict control over their disposition. A treasury that is easy to fill and hard to drain is a treasury that survives.

== CapabilityVault

The CapabilityVault represents the organization's operational authority. It holds capabilities --- gate controllers, upgrade caps, treasury caps, admin tokens --- any on-chain object that grants the power to act.

Where the treasury answers "what resources does the organization have?", the capability vault answers "what can the organization do?" An organization that holds a gate controller cap can operate a gate network. One that holds an upgrade cap can upgrade a smart contract. One that holds a coin's treasury cap can mint that coin.

A capability enters the vault by vote: the proposal says what is being taken into custody, and whoever owns it hands it over when the proposal executes. Once inside, it can be used in four ways, from least to most permissive:

- *Inspect* --- read a capability's state without changing it.
- *Modify* --- use or update a capability in place.
- *Loan* --- take a capability out for the length of one transaction. The framework enforces the return: a loan that is not repaid cannot be committed.
- *Extract* --- permanently remove a capability from the vault, to hand it to another organization or back to a person.

Inspecting, modifying and loaning are _borrowing_; extracting is not. The distinction matters because the two are granted separately, and because a borrow can be confined to particular kinds of capability, or to particular objects, while the capability stays in the vault. A proposal type that mints the organization's coin is allowed to borrow that coin's treasury cap and nothing else. It cannot reach the upgrade cap sitting beside it, whatever its code does. The permissions chapter describes these grants in full.

== What Organizations Do With Capabilities

Three uses are built in.

*Running a currency.* An organization adopts a coin's treasury cap, and from then on mints and burns by vote. It can also name specific addresses that may mint up to a set amount per call without a fresh vote --- a payroll or rewards bot --- with a kill switch a vote can flip. For regulated coins, it can hold the deny-list cap and block addresses or pause the coin.

*Owning code.* An organization adopts a package's upgrade cap, and upgrades then require a proposal that names the exact package and code digest. The cap is loaned for the upgrade and returned in the same transaction. The member who executes the proposal never holds it, so they cannot substitute other code or change the upgrade policy. Armature's own packages are upgraded this way.

*Controlling teams.* The token that gives a parent control of a SubOU is itself a capability in the parent's vault. Managing a team is borrowing that token.

== Assets Beyond Coins

EVE Frontier's economy is mostly items, not coins. Two companion packages extend an organization's custody to them.

The *receipt vault* holds tokenized warehouse receipts --- in-game items made transferable on-chain --- under an access list written in organizational terms: this team's board may deposit, that team's board may withdraw, the officers administer the list.

The *trading* package lets an organization place and cancel orders on the Trinary Exchange order book, moving coins from its treasury and items from its receipt vault to a trading account it controls, and sweeping proceeds back. Each of those movements is a proposal type the organization enables and configures like any other.

== What Vaults Enable

The two vaults together give an organization full resource sovereignty. The treasury funds operations; capabilities authorize them. A team with a budget but no gate controller cap cannot operate gates. A team with the cap but no budget cannot pay for fuel. Both must be provisioned for the organization to act.

This separation creates natural delegation patterns. A parent can fund a team's treasury generously while keeping sensitive capabilities in its own vault. Or it can hand a capability down while keeping the budget tight, and take the capability back later. The two dimensions of resource control are independent.

== Asset Flow Between Organizations

Open deposits and governed withdrawals create natural patterns for moving resources.

- *Downward funding:* A parent withdraws from its treasury and deposits into a team's treasury. The parent's governance approves the spend; the team's treasury accepts it without a vote.

- *Upward revenue:* A team withdraws from its treasury and sends to the parent. Revenue from departments flows back up naturally.

- *Lateral transfer:* Any organization can fund any other organization's treasury directly. This covers donations, grants, contract payments, and alliance dues.

- *Capabilities:* A parent can push a capability into a team's vault and reclaim it. Between unrelated organizations, a capability moves only when both sides have voted: one to release it, one to accept it.

These flows work naturally with the organizational hierarchy. The protocol provides the pipes; governance provides the policy.
