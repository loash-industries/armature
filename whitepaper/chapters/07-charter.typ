= Charter and Evolving Constitution

#import "../lib/template.typ": aside, principle

The Charter is the organization's constitution. It declares the organization's identity, vision and long-term intent, and it is the anchor for the invariants --- the rules by which the organization mutates --- that the charter is designed to carry.

Every organization operates under assumptions its members care about preserving. A treasury spending cap. A minimum quorum for existential decisions. A requirement that certain capabilities never leave the vault. These are not preferences --- they are the organizational physics a constitution exists to encode. Today Armature enforces the universal ones through the framework's floors and each organization's own ones through the permission grants it chooses; the charter's role in encoding _per-organization_ invariants directly is the planned evolution described below.

#principle[The Charter Principle][
  The Charter is the organization's highest authority. It defines what the organization _should_ do. The proposal system defines what the organization _can_ do. The tension between these two --- between aspiration and mechanism --- is productive. It ensures that governance operates within a framework of meaning, not merely of code.
]

== Two Faces of the Charter

The Charter is designed to have two aspects, each serving a different audience. One is implemented today; the other is planned.

=== The Document

The first aspect is a human-readable document. It expresses who the organization is, its mission and values, the social contract between members, and the intent behind its rules. This is what a recruit reads before joining, what members reference during disputes, and what they amend when the organization's direction changes.

On-chain, the Charter object is deliberately minimal: it holds the organization's name and a metadata URI --- a link to the current document. The name is fixed at creation; no proposal changes it. The URI is a free-form string and the document itself lives off-chain.

The document has a published format, now in its second version. Beyond a name, description and icon, it carries an organization _profile_:

- a tagline and a long-form landing text;
- up to three organization types, drawn from a shared catalogue of play styles such as logistics or trading house;
- recruiting status --- open, by application, invite only, or closed --- with how to join;
- social links, a website, a banner image, and the languages the organization plays in;
- a contact for diplomacy;
- a link to the full charter text: the rules the organization adopts as its constitution.

Every field is optional, and every field is self-reported. Nothing in the document is enforced, and nothing that must be trusted --- who the members are, how decisions are made, what the treasury holds --- is ever read from it. Those are read from the chain. Applications treat the document as untrusted input: they drop anything malformed, accept only secure links, check that a link labelled as a given social network actually leads there, and render text without executable content.

Amending the charter is a governance action. Each amendment publishes a new document and proposes moving the pointer to it, so a proposal that fails leaves the live document untouched. The web application shows voters a field-by-field comparison of the current and proposed documents, with full link targets, and a preview of the page as it would be published: members approve exactly what will appear. The on-chain log records every amendment --- which proposal changed the pointer, when, and to what --- and anyone can reconstruct the constitutional history of the organization from it.

#aside[
  _Planned._ Future versions of the Charter object will hold a content hash for on-chain integrity verification and an explicit version number, so the object itself --- not just the surrounding event log --- attests to what the charter said at any point in time.
]

A charter might state that "the treasury shall not be used for personal expenses." No smart contract can fully enforce that, but the community can hold its governance accountable to it. The document is the voice of organizational intent.

=== The Invariants (Planned)

The second aspect, not yet implemented, is a set of on-chain invariants defined directly on the Charter object: structured, machine-readable parameters that proposals read and enforce.

Where the document expresses _what the organization believes_, the invariants would encode _what the organization protects_ --- what members care about maintaining throughout the current lifecycle of the organization.

A charter invariant might set a maximum single treasury withdrawal. A proposal that attempts to exceed it would fail --- not because a voter caught it, but because the framework reads the invariant and enforces it. Another invariant might set a floor on the quorum for charter amendments, ensuring that constitutional changes always require broad participation regardless of how governance parameters evolve.

Invariants would parametrize proposals: the bridge between the charter's intent and the proposal system's execution. Until they land, two mechanisms provide the non-negotiable guarantees. The framework's fixed floors apply to every organization. And each organization's permission grants --- which types may withdraw, which may borrow which capability, under what bars --- are its own enforceable rules, changeable only by the supermajority the rulebook floor demands.

== How the Two Aspects Will Compose

The document and the invariants are not meant to be separate systems. They are two expressions of the same constitution.

The document says: "We believe in conservative treasury management." The invariant encodes: maximum single withdrawal of 500 EVE. The document provides the reasoning; the invariant provides the enforcement. Members would amend both through the same governance process, and the amendment log records the changes together.

This duality is what will make the charter a living constitution rather than a static declaration. The human-readable layer evolves through debate and consensus. The machine-readable layer evolves alongside it, translating intent into constraints that the system respects.

== Amending the Charter

How heavily an amendment should weigh depends on what the organization keeps in its charter. By default the charter-update type needs a simple majority, which suits an organization whose document is a profile: a new banner should not take a constitutional convention.

An organization that treats the document as its constitution should raise the bar on that type:

- A high approval threshold --- reflecting constitutional significance.
- A multi-day execution delay --- ensuring the full membership has time to review and respond.
- A cooldown period --- preventing rapid-fire amendments that could destabilize the organization.
- An extended voting window --- allowing sufficient time for deliberation.

Once on-chain invariants land, changing an invariant will be a constitutional act in the same sense --- it changes the physics of the organization, and it should carry the same weight as rewriting the charter's text.

== Organizational DNA

The Charter is the source of truth from which the organization's stated mission derives, and the anchor around which its governance record accumulates.

That record is permanent. Because every amendment flows through a proposal, the on-chain log preserves how the rules changed, which proposals drove those changes, and --- through the documents it references --- what the organization declared at each step. Future members can trace the whole arc.

In a game world where civilizations rise and fall, this permanence matters. The charter is the organization's contribution to the historical record of Frontier. Organizational archaeology --- the study of how groups evolved, through their on-chain constitutional history --- becomes possible.
