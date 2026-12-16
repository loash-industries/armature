# 05 — Charter

## Overview

Every OU has a Charter: its name and a pointer to a human-readable document that defines the organization's purpose, operating agreements and rules. Part A describes what is implemented: an on-chain `Charter` object holding the name and a metadata URI (an IPFS CID), changed by the `UpdateMetadata` proposal type. Part B describes the planned Walrus-backed charter with versioned, hash-verified amendments, which is **not implemented**.

---

# Part A — Implemented

## 1. Core Object: `Charter`

A separate shared object, following the same concurrent-access pattern as `TreasuryVault` and `CapabilityVault`. The `OU` stores only a `charter_id: ID` reference to it.

```rust
struct Charter has key, store {
    id:           UID,
    ou_id:       ID,       // back-reference to the owning OU
    name:         String,   // the OU's name, set at creation
    metadata_uri: String,   // IPFS CID / URI of the OU's metadata document
}
```

Accessors: `charter::ou_id`, `name`, `metadata_uri`.

### Design Decisions

- **Separate shared object.** The `Charter` is independently shared so that reads (anyone can read it) don't contend with writes or with other OU operations.
- **Pointer, not content.** The chain stores only a URI. The document it points to (description, logo, charter text) lives off-chain; an IPFS CID is content-addressed, so the URI itself pins the content.
- **Name is fixed.** No mutator changes `name`.

## 2. Charter Creation

A `Charter` is created alongside the OU by every OU constructor, from the `name` and `metadata_uri` arguments (`ou::create`, the SubOU constructors, `tribe::create_tribe(_configured)`, `tribe::create_wired_subou`). An empty name aborts with `ou::EInvalidName`. A `CreateSubOU` payload carries the new SubOU's `name` and `metadata_uri`; a `SpawnOU` payload carries the successor's.

## 3. Updating Metadata: `UpdateMetadata`

```rust
struct UpdateMetadata has copy, drop, store {
    new_ipfs_cid: String,
}
```

- Framework type, seeded on every OU with the display key **`CharterUpdate`**; its fixed permission bit is `METADATA`.
- Handler: `admin_ops::execute_update_metadata(charter, ticket)`. It checks the charter belongs to the ticket's OU (`admin_ops::ECharterOuMismatch`) and calls `charter::update_metadata<P>(charter, new_metadata_uri, &ExecutionRequest<P>)`, which checks the OU again (`charter::EOuMismatch`) and requires `METADATA` (`proposal::EPermissionDenied`).
- Emits `admin_ops::MetadataUpdated { ou_id, new_ipfs_cid }`.
- Composable by default, so it can be a composite step.

Recommended governance parameters depend on how much the OU's metadata matters to it. An OU that treats the metadata document as its constitution should raise `UpdateMetadata`'s threshold, delay and cooldown with `UpdateProposalConfig`.

## 4. Reading the Charter

Anyone can read the `Charter` object (standard Sui RPC) and fetch the document at `metadata_uri`. No authorization is needed. Indexers can follow changes through `MetadataUpdated` events.

## 5. Metadata Document Format

The framework stores the URI and never parses the document. Everything in it is self-reported display data that the OU's governance approved through `UpdateMetadata`; nothing in it is enforced. Anything that has to be trusted (membership, governance, treasury) is read from chain, never from this document.

The document is a JSON object served over https (or IPFS). Writers publish it as a new file per change, so a proposal that never executes leaves the live document untouched. The machine-readable schema for version 2 is [`schemas/charter-metadata-v2.schema.json`](schemas/charter-metadata-v2.schema.json).

### 5.1 Version 1

Version 1 is what Armature and TriEx's organization creators have written since launch:

```json
{ "name": "Frontier Haulers", "description": "…", "image_url": "https://…", "version": 1 }
```

`image_url` may be empty. Older documents may use `image` or `icon` instead of `image_url`, and some omit `version`; readers treat a missing `version` as 1.

### 5.2 Version 2

Version 2 keeps every version 1 field and adds an organization profile. Every new field is optional.

```json
{
  "version": 2,
  "name": "Frontier Haulers",
  "description": "Short blurb for cards and lists.",
  "image_url": "https://…/icon.png",
  "tagline": "Hauling anything, anywhere, on time.",
  "landing": { "format": "markdown", "body": "## Who We Are\n…" },
  "org_types": ["logistics", "trading_house"],
  "socials": [
    { "kind": "discord", "url": "https://discord.gg/abc123" },
    { "kind": "x", "url": "https://x.com/haulers" }
  ],
  "website_url": "https://haulers.example",
  "banner_url": "https://…/banner.png",
  "recruiting": {
    "status": "open",
    "how_to_join": "Apply in our Discord.",
    "join_url": "https://discord.gg/abc123"
  },
  "languages": ["en", "de"],
  "contact": { "character_name": "Ada Lux", "address": "0x…" },
  "charter_url": "https://haulers.example/charter"
}
```

| Field | Type and limit | Meaning |
|---|---|---|
| `version` | `2` | Document version. |
| `name` | string, ≤ 256 | Copy of the on-chain name. The chain's `Charter.name` wins when they differ. |
| `description` | string, ≤ 600 | Short blurb for cards and lists. |
| `image_url` | URL, ≤ 2,048, may be empty | Icon. |
| `tagline` | string, ≤ 120 | One line, shown under the name. |
| `landing` | `{ format: "markdown", body: string ≤ 8,000 }` | Long-form landing page text. Separate from `description`. |
| `org_types` | 0 to 3 ids | Play style, from the org type catalogue in the dynamic config registry. The first is the primary type. Ids match `^[a-z][a-z0-9_]{1,39}$`. |
| `socials` | 0 to 12 `{ kind, url }` | Social links. See 5.4. |
| `website_url` | URL, ≤ 2,048 | The organization's own site. |
| `banner_url` | URL, ≤ 2,048 | Cover image for the landing page. |
| `recruiting` | object | `status` (`open`, `application`, `invite_only` or `closed`), `how_to_join` (string, ≤ 600), `join_url` (URL). |
| `languages` | 0 to 10 BCP 47 tags | Languages the organization plays in, for example `en`, `pt-BR`. |
| `contact` | object | `character_name` (string, ≤ 64) and/or `address` (Sui address, `0x` + 64 hex): who to talk to for diplomacy. |
| `charter_url` | URL, ≤ 2,048 | The organization's rules or constitution (see 5.5). Separate from `landing`, which is a pitch. |

Every URL is `https://`. `image_url` and `banner_url` may also be `ipfs://<cid>[/path]`, which readers fetch through a gateway; writers may store the gateway URL instead.

`org_types` and `landing` describe a whole organization and are shown only for a root OU's charter. A SubOU's charter may carry the other fields; readers fall back to the root's socials and icon when a SubOU has none.

### 5.3 Rules for Readers

Every field comes from whoever controls the OU's governance, so readers treat the document as untrusted input.

- Accept versions 1 and 2. A document with a higher `version` is read as version 2, ignoring what is not understood.
- Ignore unknown keys. Drop, field by field, any value that is the wrong type; one bad field never rejects the document.
- Trim text and cut it to its limit. Drop a URL over 2,048 characters. In a list, drop the bad entries, remove duplicates, then keep the first entries up to the limit.
- Drop `recruiting` when its `status` is missing or unknown (its other fields are dropped one by one), and `contact` when neither a name nor a valid address remains. A `landing` with no `format` is markdown; any other `format` drops it.
- Drop any URL that is not `https://` (or `ipfs://` where allowed).
- Drop a social link whose `kind` is unknown or whose host is not on its kind's list in 5.4.
- Drop `org_types` entries that are not well-formed ids; show a well-formed id missing from the catalogue as unknown rather than hiding it.
- Render `landing.body` as CommonMark without raw HTML. Links and images must be `https://`. No scripts, iframes or embeds.
- Open every outbound link with `rel="noopener noreferrer nofollow ugc"` and show its real host.
- Cap the bytes read: a document over 64 KiB is rejected.

### 5.4 Social Link Kinds

A social link's URL must be served from one of its kind's hosts, or a subdomain of one. This list is a security check (a link labelled Discord must lead to Discord), so it lives in reader and writer code, not in configuration.

| `kind` | Hosts |
|---|---|
| `x` | `x.com`, `twitter.com` |
| `discord` | `discord.gg`, `discord.com` |
| `bluesky` | `bsky.app` |
| `facebook` | `facebook.com`, `fb.com` |
| `youtube` | `youtube.com`, `youtu.be` |
| `twitch` | `twitch.tv` |
| `reddit` | `reddit.com` |
| `github` | `github.com` |
| `telegram` | `t.me`, `telegram.me` |
| `instagram` | `instagram.com` |

Adding a kind is a change to this table and to every reader; until a reader knows it, it drops those links.

### 5.5 Rules for Writers

- Write `"version": 2` and only the fields in 5.2. Apply the reader rules before publishing, so nothing a reader would drop gets published.
- Edits merge: read the current document, change only the edited fields, keep every other field (including keys the writer does not know), and publish the result as a new file. If the current document cannot be read, refuse the edit rather than publish a partial document.
- The charter text an OU adopts as its constitution belongs at `charter_url`. Recommended structure, as structured markdown:

```markdown
# [OU Name] Charter
Version: [N]
Ratified: [date]

## 1. Purpose
[Why this organization exists. Its mission and scope.]

## 2. Membership
[Who can be a member. How members join and leave.
 For SubOUs: relationship to controller.]

## 3. Governance
[Governance model (Board).
 Decision-making procedures. Quorum and threshold philosophy.
 Which proposal types are enabled and why.]

## 4. Treasury
[How funds are received and spent.
 Budget allocation philosophy. Revenue distribution rules.]

## 5. Organizational Structure
[SubOU relationships.
 Delegation of authority. Reporting lines.]

## 6. Amendment Procedure
[How this charter can be changed.
 Required thresholds, delays, and review periods.
 What cannot be amended (if anything).]

## 7. Dissolution
[Conditions under which the organization dissolves.
 Asset distribution upon dissolution.
 Successor designation.]
```

## 6. Integration with OU Lifecycle

| Lifecycle Event | Charter Impact |
|---|---|
| OU creation (any constructor) | `Charter` created with the given `name` and `metadata_uri` |
| `CreateSubOU` / tribe constructors | `Charter` created for each SubOU from the payload or arguments |
| `UpdateMetadata` | `metadata_uri` replaced; `MetadataUpdated` emitted |
| `ou::destroy` | `Charter` destroyed alongside the other companion objects |

---

# Part B — Planned: Walrus-Backed Charter with Amendments (not implemented)

> **Status:** design only. None of the objects, types or events below exist. The whitepaper (v0.2) describes the implemented charter as "a name + IPFS metadata-URI pointer".

The goal is to make the charter a first-class governance artifact with a high-threshold amendment process and a verifiable on-chain history. The content would be stored on **Walrus** and referenced by blob ID and content hash.

## 7. Planned State

```rust
// Planned. Charter's struct layout is fixed by the published framework, so this state
// would live in dynamic fields on the Charter's UID or ship with a fresh framework publish.
current_blob_id:   String,                   // Walrus blob ID for current charter content
content_hash:      vector<u8>,               // SHA-256 hash of the charter content
version:           u64,                      // monotonically increasing version number
amendment_history: vector<AmendmentRecord>,  // chronological history of amendments

struct AmendmentRecord has copy, drop, store {
    version:          u64,          // version number after this amendment
    previous_blob_id: String,
    new_blob_id:      String,
    content_hash:     vector<u8>,   // hash of the new content
    proposal_id:      ID,           // the proposal (or single-PTB execution) that authorized it
    amended_at_ms:    u64,
}
```

- **Content hash for integrity.** Anyone can fetch the Walrus blob and verify `SHA-256(blob_content) == content_hash`.
- **Amendment history on-chain.** Anyone can reconstruct the charter's evolution without trusting an indexer.
- **Version monotonicity.** `version` starts at 1, increments by one per amendment, and never decreases or resets.

## 8. Planned Types

The charter's fields are private to the framework, so every planned write needs a new gated mutator in `armature::charter`. It would check the charter's OU and a permission bit, as `update_metadata` checks `METADATA`. Under the placement rule in [`docs/package-boundaries.md`](../docs/package-boundaries.md), a type the framework seeds as a default slot must itself be a framework type.

### 8.1 `AmendCharter`

```rust
struct AmendCharter has drop, store {
    new_blob_id:  String,       // Walrus blob ID of the new charter content
    content_hash: vector<u8>,   // SHA-256 hash of the new charter content
    summary:      String,       // human-readable summary of what changed
}
```

On execution the handler would record an `AmendmentRecord` (`previous_blob_id = current_blob_id`, `proposal_id = ticket_proposal_id`, `version + 1`), update `current_blob_id`, `content_hash` and `version`, and emit a `CharterAmended` event.

Recommended parameters (configuration, not framework floors):

| Parameter | Recommended Value | Rationale |
|---|---|---|
| `approval_threshold` | `8000` (80%) | Constitutional changes should require near-unanimity |
| `execution_delay_ms` | `172_800_000` (48 hours) | Cooling-off period for review; also keeps it off the single-vote atomic path |
| `cooldown_ms` | `604_800_000` (7 days) | Prevent rapid-fire charter changes |
| `expiry_ms` | `1_209_600_000` (14 days) | Long voting window for major decisions |

Workflow: draft off-chain → upload to Walrus → compute `SHA-256` → propose `{ new_blob_id, content_hash, summary }` → voters fetch and verify the blob → vote → execute after the delay → anyone verifies `current_blob_id` against `content_hash`.

### 8.2 `RenewCharterStorage`

Walrus blobs have a finite storage duration. Renewal is off-chain; if a blob expires, anyone holding the content can re-upload it, and the unchanged `content_hash` verifies it.

```rust
struct RenewCharterStorage has drop, store {
    new_blob_id: String,   // new Walrus blob ID for the same content
}
```

The handler would update `current_blob_id` without changing `content_hash` or `version` and without adding an `AmendmentRecord`. The hash check is off-chain; the handler trusts governance approval. It could have lower thresholds than `AmendCharter`, since it does not change content. Historical blob IDs in `amendment_history` may point to expired blobs, so off-chain archival is recommended for long-lived OUs.

## 9. Planned Lifecycle Impact

| Lifecycle Event | Charter Impact (planned) |
|---|---|
| OU creation | Initial charter at `version = 1`, empty history |
| `CreateSubOU` | Controller provides the SubOU's initial charter content |
| `AmendCharter` | Charter updated, `version` incremented, `AmendmentRecord` added |
| `RenewCharterStorage` | `current_blob_id` updated, content unchanged |
