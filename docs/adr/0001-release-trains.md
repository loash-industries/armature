# ADR 0001: Release Trains for Packages That Depend on Each Other

Status: Accepted, 2026-12-10. Tracked as ARMATURE-60 under ROAD-84. Superseded in part by [ADR 0002](0002-independent-releases.md) on 2026-12-11: trains, the `include_deps` and `include_dependents` inputs, and treating a dependent as pending because a dependency moved are gone, and every package is released on its own. The sections on raising the floor, the release team upgrading itself, break-glass, and staking still apply.

Armature's packages link each other. `armature_framework` depends on `armature_staking`, and `armature_proposals`, `armature_world_bridge`, and the trading and vault packages depend on the framework. ROAD-84 moves every package's UpgradeCap into the release team's vault, where an upgrade happens only when CI asks signer-api to propose it and the board votes it through. This ADR decides how upgrades are ordered when one package's release affects another, and which rules keep the release team able to upgrade itself. It has to be settled before staking, framework, or proposals go into custody (ARMATURE-62).

## Context

Four facts about Sui upgrades shape everything below.

An upgrade digest covers the module bytes and the IDs of the exact dependency versions they link. A dependent's digest can't be known until its dependency's new version exists, and a package ID exists only after the upgrade transaction runs. So a package and its dependent can't be upgraded in one transaction or one proposal. Each package gets its own proposal and its own vote, in dependency order.

Upgrading a dependency changes nothing for its dependents. `armature_proposals` keeps calling the framework version it linked until proposals itself is upgraded and relinked. Linkage can only move forward, and it must be consistent across the graph: if framework v3 links staking v2, then a proposals release that links framework v3 must also link staking v2 or later.

Types are identified by their original package ID, or by the defining version for types added later. Existing objects, enabled proposal slots, and open proposals survive every upgrade. A type added in version N carries version N as its defining ID, and the indexer and apps have to learn it (ARMATURE-63).

Every published version stays callable forever. The framework's version gate is the only thing that switches older code off, and it works object by object. A release that raises `MIN_SUPPORTED` lets anyone call `enforce_version` on any object, after which code linked below the new floor aborts on that object (see [version-gating.md](../version-gating.md)).

The dependency graph today is short. `armature_token` and `armature_world_bridge` have no Armature dependents. `armature_staking` sits under the framework. `armature_proposals` and `armature_world_bridge` sit on top of it, and so will `armature_trading` and `armature_vault` once they land in this repository. Each environment (`ptu`, `testnet_stillness`) is a separate deployment with its own caps and its own `Published.toml` entry, so a train always runs within one environment.

## Decision

### One Proposal per Package, in Dependency Order

A train is a sequence of single-package releases. Consider a framework change that proposals needs. The train releases the framework, waits for the vote and execution, merges the framework's records PR so that `Published.toml` names the new version, and only then builds and proposes proposals from the new main commit. Proposals' digest now names the framework version that actually exists on chain.

Records PRs touch only `Published.toml` and `deployments/<env>.json`, so they can be merged automatically. That's what lets a train run unattended between votes. signer-api executes the upgrade, not `sui client upgrade`, so the workflow writes the new `published-at` and `version` into `Published.toml` itself from the execution's effects. The `upgrade-capability` line doesn't change.

### Source Equals Chain

Local dependencies are path dependencies. When CI builds proposals, it compiles against the framework source at main while linking the address in the framework's `Published.toml`. If those two differ, the build either fails or produces bytes whose calls into the framework were type-checked against code the chain doesn't have.

The rule is that on main, every package's source equals the source of its latest on-chain version in that environment, except for packages being released. The release gate refuses a package when any local dependency, direct or transitive, has unreleased changes, and names the order in which to release them.

The comparison uses each package's `sources/` tree and its `Move.toml`, hashed with `git rev-parse <commit>:packages/<pkg>/sources` and the blob hash of `Move.toml`. `Published.toml`, `Move.lock`, and `tests/` are left out, because a records PR changes the first two and tests don't reach the bytecode. The hash recorded with each release in `deployments/<env>.json` is what later builds compare against. signer-api's rebuild (ARMATURE-53) applies the same check on its own, so a compromised runner can't skip it.

### Routine Upgrades Don't Force a Train

A routine framework upgrade bumps `VERSION` and leaves `MIN_SUPPORTED` alone. Every dependent keeps working on its old linkage, so nothing has to follow. A dependent is released afterwards only when it wants something the new framework added, and the dispatch lists it as lagging so that nobody forgets. Most trains are therefore one or two packages long.

### Raising the Floor Is Its Own Step

Floors can't be held back. Once a framework version with a higher `MIN_SUPPORTED` exists, anyone may raise the floor of any object, and ordinary traffic through that version raises floors as it goes. "Raise the release team's floor last" isn't a step anyone controls. The only control point is when such a version gets published.

So a train never publishes a floor-raising framework version in the middle. Routine trains keep `MIN_SUPPORTED` unchanged throughout. A security upgrade, the only reason to raise it, follows the security sequence in [version-gating.md](../version-gating.md) as a train of its own, with the relinked dependents built and proposed straight after the framework.

### The Release Team Must Be Able to Upgrade Itself

The release team is an OU, so it runs on the framework and on whichever package holds the ProposeUpgrade handler. Today that handler is in `armature_proposals`, linked to one framework version. That leaves one way to brick the release team. A security upgrade of the framework is executed through the proposals handler. Someone sweeps the release team's OU or vault, which anyone may do. From then on the old-linked handler aborts in `ticket_request` and `loan_cap`, and the vote to relink proposals can't execute, because the only handler it could run through is the one that now aborts.

Until ARMATURE-48 moves ProposeUpgrade and its handler into the framework, the rule is that no UpgradeCap needed after a security upgrade may sit in the release team's vault when that upgrade is published. Before a floor-raising release, the board releases those caps to a board member (ReleaseCap, armature#200) and adopts them back afterwards with AdoptUpgradeCap. Routine releases need none of this.

After ARMATURE-48, the newest framework version always carries a working handler, so a security upgrade runs as vK's handler executing the upgrade to vK+1, a sweep, and then each dependent relinked through vK+1's handler in any order. The caps can stay in the vault.

Either way, every floor-raising release is rehearsed first with `scripts/rehearse_version_gating.sh`, with the real fix in place and the caps in an OU vault the way the release team holds them.

### Break-Glass

A routine release can always be recovered. If framework vK+1 has a bug, dependents and the release team keep calling vK, and the board proposes vK+2 through the same handler it used before. The case that can't be recovered by vote alone is a floor-raising release that breaks the handler path.

The break-glass path is ReleaseCap, enabled on the release team at a 100% approval threshold, so the board can take a cap out of the vault and publish a fix from a wallet. It doesn't help if the bug is in ReleaseCap's own package, which is one more reason floor-raising releases are rare, rehearsed, and published only once the release team's dependent caps are out of the vault (before ARMATURE-48) or on a framework that carries its own handler (after it).

A second release OU pinned to an older proposals version was considered and rejected. Its handler would be retired by the same sweep, so it doesn't add an independent path.

### Staking Leaves the Train

`armature_staking` is meant to be made immutable after audit ([staked-governance.md](../staked-governance.md)), so no release of it can ever be retired and exit never depends on an upgrade key. On PTU it is still at version 1 with its UpgradeCap held by the publisher. Onboarding it (ARMATURE-62) means making it immutable once the audit is done, not adopting its cap. Until then it's treated like any other dependency, and a staking change starts a train that runs staking, then the framework, then the framework's dependents.

## Dispatch Behaviour

A release is dispatched per environment and package, as decided for release.yml (ARMATURE-55). The workflow computes the package's local dependency closure from each `Move.toml`.

If a dependency has unreleased changes, the run fails and names the release order. With the `include_deps` input set, it runs those dependencies first as a train instead.

Dependents are listed as lagging and left alone, unless `include_dependents` is set, in which case they're released after the package in topological order.

A run keeps its state (ARMATURE-61), so a train can resume after a slow vote or an expired proposal without proposing finished steps again. A proposal expires after seven days. A train whose step expired picks up from that step, rebuilt from the current main commit.

## Consequences

Every package in a train costs one vote. A three-package train needs three rounds of human approval, spaced by records PR merges.

Main can't hold unreleased changes in a lower package while a higher one is released. A change that touches the framework and proposals together has to ship as a train, or not at all.

The indexer and apps learn each new version through ARMATURE-63, one package at a time, which matches how the chain sees it anyway.

Until ARMATURE-48 lands, a security upgrade of the framework needs the extra step of taking the dependent caps out of the vault, and ReleaseCap has to be enabled on the release team before the first such upgrade.
