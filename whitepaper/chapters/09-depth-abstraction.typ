= Organizational Depth and Abstraction

#import "../lib/template.typ": aside, principle

The OU is a lens. Look downward and you see hierarchy --- departments, task forces, working groups, each with their own budgets and charters. Look upward and you see federation --- alliances, coalitions, trade networks, where organizations are the members rather than players.

Both directions use the same primitive. A SubOU is a full OU. A federation is governed by OUs. The building block does not change; only the scale and the relationships do.

== Depth

Growth creates internal structure. A tribe that starts as a single OU eventually needs teams. Officers, engineering, logistics, diplomacy --- each with their own governance, their own vaults, their own charter.

A SubOU is not a permission scope or a lightweight proxy. It is a complete organization in its own right, operating with genuine autonomy within the boundaries set by its parent. It has its own board, treasury, capability vault, charter and emergency freeze. It governs itself, manages its own resources, and amends its own charter. A SubOU is always governed by a board, whatever governs the top of its tree.

The parent retains oversight. It can add or remove the team's board members, pause its operations, hand it capabilities and reclaim them, or grant it full independence. These controls exist for the same reason a board of directors can override a department head --- accountability flows upward even when authority flows down. The permissions chapter describes exactly what the control relationship allows, and what it does not.

=== Building a Tree

A hierarchy can be assembled in two ways.

*At creation.* A founder can create an entire organization --- a top-level OU and any tree of teams beneath it, to any depth --- in a single transaction. Each unit gets its own name, board, rulebook and freeze admin, and nothing exists on-chain until all of it does. Roughly sixty units fit in one transaction; larger organizations are created in one step and extended by vote. Every rule a founder sets this way passes the same floors a later vote would.

*By vote.* An existing organization creates a team with a proposal. The proposal can carry the team's starting rulebook, so a parent can vote a "package upgrade approvers" team into existence with exactly the upgrade type enabled and configured, rather than creating an empty team and configuring it over several more votes.

=== Common Shapes

Certain shapes recur. The web application offers the first five as starting templates.

- *The tribe.* A leadership OU, an Officers team beneath it, and a Members team beneath the Officers. The leadership sets direction and holds the assets; officers run day-to-day operations and manage the roster; members are the body of the organization. This is the default starting point.
- *Treasury council.* A team that spends from the treasury: large payments by vote, small ones by any one member within the on-chain daily limit.
- *Currency issuer.* A team that takes custody of a coin's treasury cap and mints and burns with its board's approval.
- *Package upgrade approvers.* A team whose vault holds upgrade caps. An automated build service sits on its board and proposes each release; the human members approve it.
- *Solo operator.* A one-member board where every action executes immediately. It exists so that "one trusted person may do this alone" is an explicit, narrow team rather than a loosened rule on a larger board.
- *Security team.* A small board placed between a slow-moving, token-governed top and its operational teams, able to pause a team at once.

Because a role is a team, an organization's structure is also its access-control policy. "Who can pay suppliers?" is answered by reading the board of the treasury council.

=== Independence

A team that outgrows its parent can be spun out into a sovereign organization. The control relationship is destroyed permanently and the hierarchy-altering powers that were blocked while it was controlled become available to it. The former team is now a peer, free to form its own relationships. The protocol does not mandate this path --- it provides the mechanism.

== Abstraction (Planned)

Organizations should also compose upward. The federation layer described here is planned, not yet implemented: the downward, parent-child direction is built today, but symmetric peer association is future work.

In the planned design, peer organizations may voluntarily form federations --- associations that pool resources and coordinate policy without surrendering sovereignty. Unlike the parent-child relationship, federation membership is symmetric. No member controls another. Any member can exit through its own governance.

Federations would maintain collective treasuries, conduct multi-layer voting, and coordinate policy across member organizations. A team must be spun out to independence before it can join a federation --- federation is a right of sovereign entities. Some of the pieces this depends on already exist: any organization can fund another's treasury directly today, which is the primitive a shared federation treasury builds on, and the principal model used by shared vaults already lets one resource name the boards of several unrelated organizations.

== The Civilization Mesh

A single OU can simultaneously be a team within a tribe, a member of a cross-tribe alliance, and the controller of its own teams. These relationships compose without interference. The result is not a tree but a mesh --- a web of organizational relationships at every scale.

#principle[The Mesh][
  Downward is control. Upward is membership. Sideways is alliance. The OU sits at the intersection of all three, and the mesh emerges from organizations exercising these relationships independently. The downward axis is built today; the upward and sideways axes arrive with the planned federation layer.
]

Within this mesh, a _tempo gradient_ emerges naturally.

At the edges --- small teams, operational units --- decisions are frequent and fast. A frontier outpost decides daily on resource allocation. Its governance parameters reflect this: low quorum, short voting windows, no delay, many actions open to a single officer.

Higher up --- tribes, alliances --- decisions are slower and more consequential. A tribal charter amendment takes weeks. A token-governed organization cannot execute anything in under eight days by default. The governance parameters reflect the weight of the decision.

Revenue cycles follow the same gradient. Resources flow upward from operational units that generate value daily, through teams that allocate weekly, to parent organizations that budget across seasons. The tempo of money matches the tempo of decisions.

This gradient is not designed. It is not configured centrally. It emerges from each OU setting its own governance parameters to match its role, its size, and its rhythm. The protocol provides the primitives --- OUs, vaults, proposals, charters. The civilization mesh, with all its texture and tempo, comes to be from these few simple building blocks and the guarantees they carry.

== Infrastructure as Commons

Organizations can hold infrastructure capabilities in their vaults --- gate controllers, mining rigs, storage networks. This transforms individually owned assets into collectively governed infrastructure.

A gate network becomes a public utility operated by an organization. A mining fleet becomes a cooperative's shared resource. A warehouse becomes a shared store whose access list names teams rather than friends. The organization does not replace the infrastructure. It provides the governance layer that makes collective ownership viable and ensures that infrastructure serves the organization rather than any individual.
