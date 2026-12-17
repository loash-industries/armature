= Members and Governance

#import "../lib/template.typ": aside, principle

== What Is a Member

A member is a recognized participant of an organization. Membership is the boundary between those who have a voice and those who do not.

Having a voice means three things: the right to issue proposals, the right to vote on them, and the right to execute the ones that pass. Everything an organization does --- spending resources, amending its charter, creating teams, delegating authority --- flows from members exercising these rights.

Membership is not a passive status. It is an active relationship between a player and an organization.

== Governance Style

An OU's governance style defines how members participate --- who can propose, how votes are weighted, and what constitutes approval. The style is chosen at creation and is immutable.

#principle[Governance Immutability][
  An OU's governance type is locked at creation. A Board OU does not drift into a Staked OU through incremental parameter changes. This constraint is deliberate: a change of governance model is an existential transformation that requires explicit migration to a successor OU, preserving a full record of the transition.
]

Armature ships two governance styles. Both are implemented and published.

- *Board* --- a defined roster of members, each holding one equal vote. The natural fit for crews, tribes and their teams, and the only style a SubOU can have.
- *Staked* --- voting power follows tokens. Holders lock the organization's coin behind delegates, and delegates propose and vote with the weight staked to them. The fit for large, open organizations where no roster could name everyone with a stake in the outcome.

Earlier drafts of this paper reserved two further styles, Direct (stake-weighted) and Weighted (delegated). Staked governance covers both in one model: weight is stake, and it is always exercised through a delegate, who may simply be the holder.

Everything after the vote is the same for the two styles. Apart from the types that manage a roster or staking parameters, the same proposal types, permission checks, timing rules and emergency controls apply whether a decision was reached by five officers or by five million tokens.

== Board Governance

A Board OU has a roster. Every address on it holds exactly one vote.

*Joining and leaving.* The roster changes only through proposals: `AddMember`, `RemoveMember`, batch variants that handle up to 100 addresses at once, and `SetBoard`, which applies additions and removals together. Which of these an organization enables, and the thresholds on each, are its onboarding policy. A tight crew might require most of the board to admit anyone. An open collective might let a single officer admit recruits. A parent OU can also add and remove members of a team it controls, which is how a tribe's officers manage its rank and file.

Whoever controls the roster controls every vote, so the bars on the roster types deserve as much care as the bars on the treasury. By default they are a simple majority of half the board, with no delay.

The EVE Frontier bridge adds one more path. An OU can opt into self-join: a player whose in-game tribe is on the OU's allowlist joins in one transaction, with no vote, and can add nobody but themselves. Today only a top-level OU can opt in; letting a parent switch it on for a team beneath it, which is what a tribe's Members team needs, is in review.

*Voting.* When a proposal is created, the framework records the roster version at that moment. That roster is the electorate for the proposal: members added later cannot vote on it, and members removed later still can. Each member votes yes or no, once, and the vote is final.

A proposal passes the moment two conditions hold together. _Quorum_: enough of the electorate has voted. _Approval_: enough of the votes cast are yes. Both are set per proposal type. Meeting the approval bar on a handful of votes is not enough if quorum is unmet, and a well-attended vote that falls short of approval does not pass either.

*Acting alone, when the rules allow it.* If a type's configuration is such that one member's yes satisfies both bars, and the type carries no execution delay, that member can submit, vote and execute in a single transaction. This is not a way around governance. It is governance configured for speed, for the routine actions an organization has decided do not need a meeting: an officer admitting a recruit, a treasurer paying a small bill.

== Staked Governance

A Staked OU names one coin. Three roles replace the roster.

- A *holder* locks the coin in a stake position they own and points it at a delegate. A stake cannot be transferred or traded. The holder can add to it, move it to another delegate, or withdraw all of it at any moment.
- A *delegate* is any address that registers as one. Delegates propose and vote with the total staked to them. A holder who wants to vote their own tokens registers as a delegate and stakes to themselves.
- A *designated executor* is one of up to sixteen addresses the organization names to carry out proposals that have passed. Executors never vote or propose. They exist so that a bot or a multisig can do the mechanical work.

*Weight is read from the past.* A proposal opened in epoch $E$ counts each delegate's stake as it stood at the end of epoch $E - 1$. Tokens borrowed for a single transaction carry no weight, and a stake moved between delegates cannot vote twice. Stake added, moved or withdrawn after a proposal opens never changes that proposal.

*Proposing* requires weight: a delegate must meet the proposal type's own threshold, the organization's minimum voting power, and a minimum share of all stake.

*Passing* is decided at the deadline. Votes cast must reach the type's quorum as a share of all stake and the organization's absolute minimum turnout, and yes must reach the approval bar among votes cast. Anyone may then finalize the result. A type can opt into early passage, which closes the vote as soon as turnout is met and yes alone reaches the approval bar measured against _all_ stake.

*Exit is unconditional.* Withdrawing a stake returns the tokens at once, with no cooldown, and does not depend on the framework at all. The staking package is designed to be frozen as immutable code for exactly this reason: no later upgrade, emergency measure or bug elsewhere can stand between a holder and their tokens.

=== Slow by Design

A Staked OU decides; it does not react. With default settings nothing executes sooner than eight days after it is proposed: a seven-day vote and a one-day delay. Changes to the organization's own rules are held to a stricter bar that no vote can lower: at least 40% turnout, 80% approval, a two-day delay, and no early passage.

Fast action therefore belongs elsewhere in the organization. A Staked OU may sit at the top of a tree of Board teams, and those teams act at Board speed within the authority the token holders gave them. The recommended pattern for emergencies is a small Board security team placed between the Staked OU and its operational teams: it can pause a team in one transaction, while the token holders keep the last word at their own pace.

One consequence deserves stating plainly. A Staked OU has no members. Anyone can acquire weight and anyone can leave, so stake does not stand in for a seat on a board. Systems that grant access "to the members of this OU" --- a shared item vault, a reserved contract --- admit nobody when pointed at a Staked OU. Such access is granted to the Board teams beneath it instead.

== Choosing a Shape

The framework does not tell organizations how to govern themselves. It gives them a toolkit: a roster or a token, bars for every kind of decision, teams with their own rules, and a spectrum from one founder acting alone to an electorate of thousands.

A five-player crew is a single Board OU. A tribe is a leadership board with an Officers team and a Members team beneath it. A trade federation with a public token is a Staked OU whose treasury council, upgrade approvers and security team are Board teams. The right governance model is the one that fits the organization's purpose, culture and stage of life --- and when that changes, the organization migrates to a successor with a different style and takes its assets with it.
