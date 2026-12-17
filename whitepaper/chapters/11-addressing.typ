= Addressing Scheme (Planned)

#import "../lib/template.typ": aside, principle

#aside[
  *Status: planned.* The addressing scheme described in this chapter is a design, not a shipped feature. None of it --- the ticker registry, recursive paths, or the ticker capability --- exists in the current framework. Read everything after the first section as a description of intended design.
]

Organizations need names. On-chain object IDs are precise but meaningless to humans. An organization that wants to be found, recognized, and trusted needs an identity that is stable, scarce, and legible.

== What Exists Today

An OU is identified by its object ID, and that is the only identifier the contracts recognize.

Each OU also has a name, held in its charter and fixed at creation. Names are labels: they are not unique, and nothing prevents two organizations from choosing the same one. The web application gives every public organization a readable address made of its name followed by its object ID, so a link looks like a name and still resolves to exactly one organization. A public directory lets players find organizations by name, play style and recruiting status, and each organization's self-published profile carries its icon, links and contact. Trust still attaches to the ID, and to what the chain shows about the organization behind it.

Armature's own _packages_ are being given registered names. The token, the receipt vault, the roles package and the trading package are listed in the Move Registry under the `@armature` namespace, so developers can depend on them by name rather than by address, and the rest follow as they are brought into the release process. That is naming for code, not for organizations, and it does not substitute for the design below.

== The Ticker Registry

Armature will provide a protocol-level Ticker Registry. A ticker is a short identifier --- five characters maximum --- that maps to an OU's object ID. Think of it as a domain name for organizations.

`TRIB` maps to an organization. `FORGE` maps to another. The registry is the canonical lookup: given a ticker, anyone can resolve the organization behind it.

Tickers are scarce by design. Five characters means a finite namespace. This scarcity gives tickers value --- and legitimacy. An organization that holds `TRIB` is the one and only `TRIB`. There is no impersonation, no spoofing, no confusion. The ticker is a verified identity.

Registration is optional. Not every OU needs a public name. Small working groups, temporary task forces, internal departments --- these can operate without a ticker. But for organizations that want to be addressable, discoverable, and recognized, the ticker is the entry point.

#principle[Protocol Revenue][
  Ticker registration is one of the ways the protocol generates revenue. Scarce names in a shared namespace are a natural economic primitive --- valuable to the organizations that hold them, and a sustainable funding mechanism for the protocol that maintains them.
]

== Recursive Addressing

The ticker system scales with organizational depth. SubOUs are addressed relative to their parent, using path syntax:

`TRIB/ENG` --- the Engineering department of TRIB.\
`TRIB/ENG/UI` --- the UI team within Engineering.\
`TRIB/LOG/EAST` --- the Eastern regional office of the Logistics department.

Each segment is a ticker within its parent's namespace. The top-level ticker comes from the protocol registry. Sub-tickers are managed by the parent --- creating a sub-ticker is a governance action, just like any other organizational decision.

This gives the addressing scheme the same recursive structure as the organizational hierarchy itself. Depth is reflected in the path. A glance at the address tells you where an organization sits in the hierarchy.

== Upward Addressing

Federations draw their tickers from the same top-level registry. A federation of tribes might register as `AXIS`. Its members --- `TRIB`, `FORGE`, `NOMAD` --- retain their own tickers. The federation's identity is independent of its members, just as its governance is.

There is no special syntax for upward composition. Federations are top-level entities with top-level tickers. The relationship between a federation and its members is expressed through governance, not through the address.

== Identity Across Time

Organizations change. They migrate to new governance models, spawn successors, merge with peers. Object IDs change with each migration. But the ticker persists.

Access to the ticker is handled through a capability stored in the organization's vault. When an OU migrates --- creating a successor and transferring all vault contents --- the ticker capability moves with everything else. The new OU resolves to the same ticker. The address is stable even as the underlying identity shifts.

This means external systems, other organizations, and players can reference `TRIB` and know that the reference will resolve correctly regardless of how many times the organization has migrated, restructured, or evolved. The ticker is the stable handle in a world of mutable state.

== The Address as Meaning

The full addressing scheme --- `TRIB/ENG/UI` --- is more than a lookup mechanism. It is a legible representation of organizational structure.

It tells you that UI is a team within Engineering, which is a department of TRIB. It tells you the depth. It tells you the chain of accountability. And because each segment is a ticker governed by the segment above it, it tells you that the structure was deliberate --- each level was named by its parent through governance.

The design still has open questions to settle before implementation: the exact ticker syntax (allowed characters, case sensitivity, reserved names); how competing claims are resolved (first-come-first-served, auction, or governance vote); whether tickers can move between unrelated organizations or only through migration; and how the registry reclaims expired or abandoned tickers.
