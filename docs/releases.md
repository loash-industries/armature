# Releasing a Package

Packages whose UpgradeCap sits in the release team's vault are upgraded through `.github/workflows/release.yml`. The workflow never signs anything. It checks the package, builds it, and asks signer-api to propose, and later execute, a `ProposeUpgrade` on the release team. signer-api rebuilds the commit itself and proposes its own digest, so CI's digest is only a cross-check. A human board member votes in between. The ordering rules for packages that depend on each other are in [ADR 0001](adr/0001-release-trains.md).

## Running a Release

Dispatch the Release workflow on main with an env, a package, and an action.

Start with `dry-run`. It runs the gate, builds the package, and asks signer-api to rebuild the same commit and compare digests. Nothing goes on chain.

Then run `propose`. signer-api submits the proposal and votes yes, and the run summary shows the proposal ID and where to vote. The human member votes on the armature-app-api releases page. The proposal expires after seven days.

Once it has passed, dispatch again with `execute` and the proposal ID. signer-api executes the upgrade with the bytes it built at proposal time. The `records` job then opens a records PR, which touches only `deployments/<env>.json` and the package's `Published.toml`, and sets it to auto-merge. Merge it before releasing anything that depends on this package.

## The Gate

`scripts/release_gate.py check` refuses a release when a local dependency, direct or transitive, has source that differs from its last release in that env, and prints the order to release them in. It also refuses a package that hasn't changed since its last release, unless `allow_unchanged` is set. Dependents that will lag behind are listed, not released.

The comparison uses a source hash over the git tree of the package's `sources/` and the blob of its `Move.toml`, recorded as `sourceHash` in `deployments/<env>.json`. `Published.toml`, `Move.lock`, and `tests/` don't count. `release_gate.py record` writes the new version, digest, commit, and hash after an execution, and moves the previous entry into `history`.

The backfilled records were checked two ways. `armature_framework` and `armature_proposals` on `ptu` were built from main with sui 1.86.0 and are byte-identical to their on-chain modules, once the zero self-address is replaced with the original package ID (`sourceVerified: bytecode`). `armature_staking` on `ptu` and `armature_token` on `testnet_stillness` were published with sui 1.81, so they were matched by git history instead (`sourceVerified: git`). The stillness framework and proposals are cycle-7 code, not main, so they have no record, and the gate refuses anything that depends on them.

The workflow also runs the version-gate scripts, prettier-move, and the package's tests with the release toolchain.

## Toolchain

`.sui-version` pins the release toolchain (`testnet-v1.86.0`). It has to match the version signer-api rebuilds with, or the digests won't agree. `pr.yml` still tests with 1.73.1, so the tested build isn't yet the proposed build.

## Setup Each Environment Needs

- A GitHub Environment `release-<env>`, limited to the main branch, with the variable `SIGNER_API_URL` and optionally `ARMATURE_RELEASES_URL` for the vote link.
- The release GitHub App, installed on this repository with contents and pull-requests write. Its ID goes in the variable `RELEASE_APP_ID` and its key in the secret `RELEASE_APP_PRIVATE_KEY`. Auto-merge must be allowed, and branch rules must let the app's records PRs merge.
- signer-api configured to accept that environment name, with the package and its cap in its allowlist.

## Not Done Yet

The workflow doesn't write MVR git versioning yet, because signer-api has no route for it (ARMATURE-56). It doesn't run trains (ARMATURE-61), so each package is dispatched separately in the order the gate prints. CODEOWNERS on `packages/**`, `.github/workflows/**`, and `.sui-version` still needs owners chosen.
