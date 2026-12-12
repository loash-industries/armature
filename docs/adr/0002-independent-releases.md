# ADR 0002: Every Package Is Released on Its Own

Status: Accepted, 2026-12-11. Supersedes the train mechanics of [ADR 0001](0001-release-trains.md); its sections on raising the floor, the release team upgrading itself, break-glass, and staking stay in force.

ADR 0001 let one dispatch release a package together with its dependencies or its dependents, as a train of single-package proposals driven by the records. In practice a routine release never needs that. A dependent keeps calling the dependency version it linked, so releasing the framework forces nothing on proposals, and relinking proposals is only worth a vote when proposals wants something the new framework added. The train inputs, the planner, and the `linked`-based notion of a dependent being "pending" added work and vote requests without making anything safer. This ADR removes them and automates the loop around a single package instead.

## Decision

### One Package, One Release

A release names one package in one env and does nothing to any other package. A package needs a release when its source hash differs from its record in `deployments/<env>.json`. Whether a dependency has a newer recorded version than the one a package links no longer counts. A package with no changes of its own is released only by hand, with `allow_unchanged`, which is how a dependent is relinked when it needs to be.

The one rule that stays is the dependency check. A local dependency compiles from the source in the commit but links the version its `Published.toml` names, and those agree only while the dependency's source equals its last release. So a build is still refused while any local dependency, direct or transitive, has unreleased changes. signer-api applies the same check on its own. When Armature's packages depend on each other through MVR names pinned to released versions instead of local paths, the build compiles against the released source by construction, and this check can go.

### The Loop Runs Itself Between the Human Steps

A person merges the code, a person approves the proposals that merge would make, and a person votes. Everything in between is automatic, and none of it polls.

- A merge to main that changes a recorded package's `sources/` or `Move.toml` runs `release-on-merge.yml`, which lists what it would propose and, once a reviewer approves the run (the `release-approval` environment), dispatches `propose` for that package in every env that records it. A package whose dependency changed in the same merge waits. The dependency's records merge dispatches it, since it still has changes of its own.
- The board member votes on armature-app-api's releases page. signer-api votes yes when it proposes, so the human vote is always the one that passes the proposal. The releases page reads that vote's transaction, and when its effects carry `ProposalPassed` for a release proposal, armature-app-api dispatches `execute`.
- The execute run opens the records PR and merges it with the release GitHub App once `pr.yml` passes. The App may bypass the review rule on armature's main for this.

Each automatic step dispatches `release.yml` rather than calling it, because signer-api pins its OIDC tokens to a `workflow_dispatch` run of that file. That pin, the main-only `release-<env>` environments, and signer-api's own rebuild and digest checks are unchanged.

### What the Automation Is Allowed to Do

Proposing is harmless without a vote, and executing does nothing unless the vote passed, so dispatching either needs no more trust than the Actions write permission it uses. The records PR is the one place where automation lands a commit on main. Its content comes only from the executed upgrade, the job refuses to touch any file but `deployments/<env>.json` and the package's `Published.toml`, and it merges with `--match-head-commit`, so anything pushed to the branch after the job stops the merge.

## Consequences

A routine release costs one vote and no clicks. A framework change does not ask anyone to vote on proposals, and the board stops seeing relink proposals that change no behaviour.

Two open proposals for the same package can exist when a second change merges before the first is voted. Each builds its own commit. The newer one is the one to pass, and an older one that executes first only means the newer one lands as the next version.

A security upgrade that raises `MIN_SUPPORTED` still needs its dependents relinked straight after it. Under this ADR that is a sequence of single releases dispatched by hand with `allow_unchanged`, following [version-gating.md](../version-gating.md) and ADR 0001's rules for the release team's caps.

The execute trigger lives in armature-app-api, so a vote cast anywhere else doesn't dispatch it. Dispatching `execute` by hand covers that case.
