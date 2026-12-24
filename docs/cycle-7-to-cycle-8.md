# Armature: Cycle 7 to Cycle 8

In cycle 7, Armature was a board-governed framework: three Move packages in one repository, published by hand, with no player-facing app. In cycle 8 it has token-staked governance, a governance token of its own, a production web app at [armature.network](https://armature.network), and a release pipeline in which an Armature organization approves upgrades to Armature itself. This page summarises what changed, as of December 2026.

| | Cycle 7 (to November 2026) | Cycle 8 (December 2026) |
|---|---|---|
| Who decides | A board: one member, one vote | A board **or** token holders staked behind delegates |
| Governance token | None | ARMNT, the Armature Network Token |
| Who upgrades Armature | The publisher's wallet | An Armature organization (the release team) votes on every upgrade |
| Where players use it | Nowhere: no app (the old `ui/` demo was removed in May) | [armature.network](https://armature.network) |
| Repositories | `armature`, plus `armature-vault` and `armature-trading` in Algorithmic-Warfare | One repository, [loash-industries/armature](https://github.com/loash-industries/armature) |
| Package names | Raw package IDs | Move Registry (MVR) names under `@armature/` |
| CI | Formatting and tests on pull requests | Plus a gated release pipeline that proposes, votes on, executes and records each upgrade |
| Discussion | Off-chain | An end-to-end encrypted forum for each organization and team, built on Voidwire Msg |
| Packages in this repo | 4 | 12 |

## 1. Staked, Token-Based Governance

Cycle 7 OUs could only be governed by a board. Cycle 8 adds a second kind, **Staked** (`governance::init_staked<T>`). The OU names a coin type `T`; holders lock `T` in a `Stake` they own and point it at a delegate; delegates propose and vote with the weight staked to them. Everything after the vote works as before: tickets, permission bits, borrow scope, handlers, cooldowns and the emergency freeze.

- **A new package, `armature_staking`**, holds stakes, delegates and per-OU totals. It knows nothing about OUs, sits below the framework, has no version gate, and is to be made immutable after audit, so that no upgrade key can ever touch the exit path. Unstaking is instant and unconditional.
- **Epoch snapshots.** A proposal counts each delegate's weight as it stood at the end of the previous epoch, so flash loans don't work and one stake can't vote through two delegates.
- **Stricter floors.** Changing the rulebook on a staked OU needs at least 40% turnout, 80% approval and a 2-day delay. Other types default to a 7-day vote and a 1-day delay. No proposal can stay open longer than 13 days.
- **Designated executors** can execute passed proposals, and `finalize` can be called by anyone, so a keeper can do the housekeeping.
- **Organizations can stake into other organizations.** An OU can stake coins from its treasury behind a delegate in another OU's staked governance, vote there through its own governance, and unstake back to its treasury (`JoinAsDelegate`, `StakeToDelegate`, `RedelegateStake`, `UnstakeToTreasury`, `CastDelegateVote`).
- **Founding.** `OrgBuilder` creates a top OU (board or staked) and any tree of board-governed teams under it in one transaction.

Limits: a team (SubOU) can't be staked, and a staked OU has no members, so features that check membership (encrypted notes, single-transaction execution, vault roles) don't apply to it. See [staked-governance.md](staked-governance.md).

## 2. Armature Governs Itself

**Armature is the first organization to depend on Armature.** The upgrade keys for `armature_staking`, `armature_framework`, `armature_proposals` and `armature_token` on the live cycle 8 world are held in the capability vault of an Armature organization, the release team. No wallet can upgrade them alone. An upgrade is a `ProposeUpgrade` proposal that must pass that organization's vote, and the key is lent from the vault only for the length of the upgrade transaction.

Today the release team is a board with two seats: one person and one automated signing service. Its own rules need both votes to change, so neither seat can change them alone.

**ARMNT**, the Armature Network Token (`armature_token`, MVR `@armature/token`), is the governance token designed for this. It has 9 decimals and an initial supply of 100,000, and its mint authority can be taken over by an OU like any other coin's. The design is that an OU governed by ARMNT stakes runs the network: delegates vote with staked ARMNT on package upgrades, spending from the network treasury, and how much ARMNT is minted or burned. The token is published and its upgrade key is in custody. Handing governance from the release team to ARMNT holders is the next step on the roadmap ("hand the network to its token holders"). See [armature-token.md](armature-token.md).

## 3. armature.network: Armature Has Its Own App

Cycle 7 had no player-facing interface. Armature's features have grown to the point where they need their own application. [armature.network](https://armature.network) went into production in December 2026 against the live world, with [dev.armature.network](https://dev.armature.network) as the test instance. In it a player can:

- found an organization from a template, or build a custom tree of teams;
- browse the public directory and organization profiles (charter metadata v2);
- manage the treasury and capability vault, and read a full audit log of coins and capabilities moved;
- create and vote on proposals, with a security review shown before approval, and execute in one transaction where a single vote is enough;
- create and run teams;
- stake tokens and act as a delegate;
- see a security assessment of the organization's configuration;
- discuss in the organization's forum (section 5);
- review and sign off package releases (`/releases`), which is how the release team votes.

Behind it are an indexer that follows the framework's events, and a data service for lists, search and history. The contracts trust neither of them.

## 4. One Repository, MVR Names, and Signed-Off Releases

**Consolidation.** Every Armature Move package is now in this repository:

| Package | Came from |
|---|---|
| `armature_framework`, `armature_proposals`, `armature_world_bridge` | Here already |
| `armature_staking`, `armature_token`, `armature_mvr` | New in cycle 8 |
| `armature_trading` (OU trading on the Trinary Exchange order book) | `Algorithmic-Warfare/armature-trading` |
| `armature_vault`, `roles`, `agreements`, `hauling_agreements`, `agreement_roles` | `Algorithmic-Warfare/armature-vault` |

**MVR.** Published packages have Move Registry names: `@armature/token`, `@armature/vault-c8-live-v0`, `@armature/roles-c8-live-v0`, `@armature/trading-c8-live-v0`, and on the test world `@armature/ptu-v0`. `armature_mvr` adds a proposal type, `CreatePackageInfo`, that creates a package's MVR record while its upgrade key stays in an organization's vault.

**Release pipeline.** Packages whose upgrade key the release team holds are released through CI, and the Armature organization signs off on every release:

1. A change merges to `main`. `release-on-merge.yml` lists the packages it would release and waits for a reviewer to approve the run.
2. `release.yml` checks that the source differs from what's on chain and that every dependency is already released, then runs the version-gate checks, formatting and tests.
3. The automated signing service rebuilds the same commit itself, proposes an upgrade with its own digest, and votes yes.
4. A human board member reviews the proposal on armature.network's releases page and casts the deciding vote.
5. The upgrade executes with exactly the bytes that were voted on, and a records PR updates `deployments/<env>.json` automatically.

Each package is released on its own ([ADR 0002](adr/0002-independent-releases.md)). The toolchain is pinned in `.sui-version`. The full process is in [releases.md](releases.md), and bringing a new package into custody is in [release-onboarding.md](release-onboarding.md).

## 5. The Forum

Every organization and team on armature.network has a **Forum** tab: a private discussion board with posts, threaded comments and attachments (images, PDFs, Markdown). Only the organization can read it. For a board-governed OU that means its current board. For a staked OU it means delegates whose weight this epoch reaches the OU's minimum to vote.

The forum is built on **[Voidwire Msg](https://github.com/loash-industries/voidwire-msg)**, an end-to-end encrypted messaging gateway for Sui apps. Each forum is a Voidwire Msg thread tied to the OU on chain. Messages are signed and encrypted in the browser, and decryption keys come from Seal and are granted only to whoever is on the board (or holds enough stake) right now. New members can read the history, and people who leave lose access when the key rotates on the next post. The gateway serves live and recent messages, then seals batches into Walrus quilts and announces them on Sui, so the record is not held only by the app. The app needs no indexer to find a forum: it derives the thread's ID from the OU.

## 6. Other Changes to the Framework

- **Version floors.** Every shared object carries a minimum supported version. After a security fix, a release can retire old package versions so the vulnerable copy can no longer be called ([version-gating.md](version-gating.md)).
- **Finer grants.** Borrow IDs confine a proposal type's vault loans to specific objects, not only to capability types. A bypass type can never borrow an `UpgradeCap` or `SubOUControl`.
- **Bigger births.** `OrgBuilder` builds a whole organization in one transaction ([org-builder.md](org-builder.md)). `CreateConfiguredSubOU` votes a team into existence with its rulebook.
- **Capability custody.** `AdoptCap` and `ReleaseCap` move any capability into and out of a vault. `AdoptUpgradeCap` brings a package's upgrade key into a vault by vote.
- **Regulated coins.** Four deny-list proposal types (deny or allow addresses, pause or unpause) for coins with a `DenyCapV2`.
- **Treasury sweeps.** Coins sent directly to a treasury's address can be claimed into it by anyone.
- **Security fixes** from the internal review of the cycle 8 work, including making `ou::share_subou` framework-only.

## Where Things Are Published

| Environment | World | Contents |
|---|---|---|
| `live` | The cycle 8 game world, published 15 December 2026 | staking, framework, proposals, token, mvr, roles, vault, trading |
| `ptu` | The cycle 8 test world | Releases are exercised here first |
| `testnet_stillness` | The cycle 7 world | Packages not yet republished for cycle 8 |

All three are on Sui testnet. Armature is not on mainnet yet.

**Not yet carried over to cycle 8:** `armature_world_bridge` (self-join by in-game tribe) and the agreements packages (`agreements`, `hauling_agreements`, `agreement_roles`). They are still published for cycle 7.

The whitepaper was revised to [v0.3.0](../whitepaper/releases/v0.3.0.md) to match. It adds chapters on permissions, the application, and current status.
