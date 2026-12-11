# Releasing a Package

Packages whose UpgradeCap sits in the release team's vault are upgraded through `.github/workflows/release.yml`. The workflow never signs anything. It checks the package, builds it, and asks signer-api to propose, and later execute, a `ProposeUpgrade` on the release team. signer-api rebuilds the commit itself and proposes its own digest, so CI's digest is only a cross-check. A human board member votes in between. The ordering rules for packages that depend on each other are in [ADR 0001](adr/0001-release-trains.md), and bringing a new package into custody is in [release-onboarding.md](release-onboarding.md).

## Running a Release

Dispatch the Release workflow on main with an env, a package, and an action.

Start with `dry-run`. It runs the gate, builds the package, and asks signer-api to rebuild the same commit and compare digests. Nothing goes on chain.

Then run `propose`. signer-api submits the proposal and votes yes, and the run summary shows the proposal ID and where to vote. The human member votes on the armature-app-api releases page. The proposal expires after seven days.

Once it has passed, dispatch again with `execute` and the proposal ID. signer-api executes the upgrade with the bytes it built at proposal time. The `records` job then opens a records PR, which touches only `deployments/<env>.json` and the package's `Published.toml`. It needs one approval, like any PR to main, and then a merge (auto-merge stays off because triex-root-infra manages the repo settings). Merge it before releasing anything that depends on this package.

## Trains

A package with dependents, or with unreleased dependencies, is released as a train ([ADR 0001](adr/0001-release-trains.md)). Dispatch `propose` with `include_dependents` to release the package and then relink every recorded package that depends on it, or with `include_deps` to release unreleased dependencies first. The `plan` job lists the train's steps in dependency order and works on the first one that isn't released.

The records are the train's state, so nothing else is stored. After a step executes and its records PR merges, dispatch `propose` again with the same inputs and the train moves to the next step. If a proposal expires, the same dispatch proposes that step again. When every step is released, the run says the train is complete and does nothing.

A package counts as released in an env when its source hash matches its record and every dependency's recorded version equals the version it links, which the record keeps in `linked`. That second condition is what makes a dependent with unchanged source a step in the train: once the framework is recorded at v3, proposals linking v2 is pending until it's relinked. `execute` always works on the named package and ignores the train inputs.

## The Gate

`scripts/release_gate.py check` refuses a release when a local dependency, direct or transitive, has source that differs from its last release in that env, and prints the order to release them in. It also refuses a package that hasn't changed since its last release and already links its dependencies' recorded versions, unless `allow_unchanged` is set. Dependents that will lag behind are listed, not released.

The comparison uses a source hash over the git tree of the package's `sources/` and the blob of its `Move.toml`, recorded as `sourceHash` in `deployments/<env>.json`. `Published.toml`, `Move.lock`, and `tests/` don't count. `release_gate.py record` writes the new version, digest, commit, hash, and linked dependency versions after an execution, and moves the previous entry into `history`. `scripts/test_release_gate.py` walks a framework then proposals train through these records in a throwaway clone, and runs in `pr.yml`.

The backfilled records were checked two ways. `armature_framework` and `armature_proposals` on `ptu` were built from main with sui 1.86.0 and are byte-identical to their on-chain modules, once the zero self-address is replaced with the original package ID (`sourceVerified: bytecode`). Their `linked` maps come from each package's on-chain linkage table. `armature_staking` on `ptu` and `armature_token` on `testnet_stillness` were published with sui 1.81, so they were matched by git history instead (`sourceVerified: git`). The stillness framework and proposals are cycle-7 code, not main, so they have no record, and the gate refuses anything that depends on them.

The workflow also runs the version-gate scripts, prettier-move, and the package's tests with the release toolchain.

## Release Team Governance

The release team has two members, a person and signer-api's seat, and its own governance types need both votes. Enabling a proposal type needs every member, and adding or removing a member needs 80% turnout. So that the team can still change itself, signer-api proposes and executes a short list of governance changes. It builds each payload from its own configuration, and the dispatch only names which change.

Dispatch with action `governance-propose` and input `governance` set to the change. signer-api submits the proposal and votes yes, and the run summary shows the payload it proposed. After the person votes, dispatch `governance-execute` with the proposal ID. signer-api executes it only if the payload on chain is still exactly the one it would build.

The changes it knows are `enable-create-package-info`, which enables armature_mvr's `CreatePackageInfo` on the team with a fixed config (80/80, only `VAULT_BORROW`, only the release UpgradeCaps), and `create-package-info`, which creates the MVR `PackageInfo` for the package named in `package` and sends it to signer-api's MVR writer address. Execute reports the new `PackageInfo`, and signer-api's release targets then need its ID so that later releases record their commit on it.

The third is `adopt-upgrade-cap`, which proposes `AdoptUpgradeCap` for the cap of the package named in `package`, so the cap can move into the vault while its publisher still holds it. signer-api proposes and votes on it but doesn't execute it: `upgrade_ops::execute_adopt_upgrade_cap` takes the cap by value, so a release team member who owns the cap executes it (the publisher hands the cap to the human member first), and the handler refuses any cap or package other than the voted ones.

Versions released before a package had a `PackageInfo` have no git versioning. Dispatching with action `git-versioning-backfill` and the package fixes that: signer-api reads `deployments/<env>.json` on main, checks that its `upgradeCap` is the package's release cap, and records each listed version's `sourceCommit` on the `PackageInfo`. A version already recorded is reported as `exists`, so dispatching it again is harmless.

## Toolchain

`.sui-version` pins the release toolchain (`testnet-v1.86.0`). It has to match the version signer-api rebuilds with, or the digests won't agree. `pr.yml` still tests with 1.73.1, so the tested build isn't yet the proposed build.

## Setup Each Environment Needs

- A GitHub Environment `release-<env>`, limited to the main branch, with the variable `SIGNER_API_URL` and optionally `ARMATURE_RELEASES_URL` for the vote link. Environments are declared in triex-root-infra `github_environments.tf`; `release-testnet_stillness` and `release-ptu` exist.
- The release GitHub App `armature-release` (ID 6161861), installed on this repository only with contents and pull-requests write. Its ID is in each environment's variable `RELEASE_APP_ID` and its key in the environment secret `RELEASE_APP_PRIVATE_KEY`. The App is not a bypass actor, so a person approves each records PR.
- signer-api configured to accept that environment name, with the package and its cap in its allowlist ([release-onboarding.md](release-onboarding.md), Step 4).

## Not Done Yet

signer-api refuses packages with local dependencies until its own copy of the train check exists, so for now only `armature_token` can be released end to end. CODEOWNERS on `packages/**`, `.github/workflows/**`, and `.sui-version` still needs owners chosen.
