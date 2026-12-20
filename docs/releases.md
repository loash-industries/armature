# Releasing a Package

Packages whose UpgradeCap sits in the release team's vault are upgraded through `.github/workflows/release.yml`. The workflow never signs anything. It checks the package, builds it, and asks signer-api to propose, and later execute, a `ProposeUpgrade` on the release team. signer-api rebuilds the commit itself and proposes its own digest, so CI's digest is only a cross-check. A human board member votes in between. Every package is released on its own ([ADR 0002](adr/0002-independent-releases.md)), and bringing a new package into custody is in [release-onboarding.md](release-onboarding.md).

## How a Release Happens

A person merges a change to main, and a person votes. The rest runs on its own.

When a merge changes a recorded package's `sources/` or `Move.toml`, `release-on-merge.yml` lists, in its run summary, the packages it would propose, then waits for approval: its `propose` job runs in the `release-approval` environment, which requires a reviewer (triex-root-infra `github_environments.tf`). Once approved it dispatches `release.yml` with action `propose` for that package in every env whose `deployments/<env>.json` records it. Rejecting the run proposes nothing; a package can still be proposed later by dispatching `release.yml` by hand. The run gates and builds the package, and signer-api submits the proposal and votes yes. A record with `"autoPropose": false` opts a package out, which `armature_mvr` does until signer-api lists it as a release target.

The board member votes on the armature-app-api releases page within seven days. That vote passes the proposal, and the releases page dispatches `release.yml` with action `execute` and the proposal ID. A vote cast anywhere else, or on a release team no releases page lists (live's, today), is caught by `release-execute-passed.yml`: every 15 minutes it dispatches execute for each proposal that has passed, that signer-api submitted and whose expiry hasn't passed, unless a release run already names it. It dispatches a proposal once, so a failed execute is left for a person. signer-api executes the upgrade with the bytes it built at proposal time. An execute run reads the package from the proposal, so its dispatch carries only the env and the proposal ID, and it skips the gate, tests, and build, which would judge current main rather than the commit that was voted.

The execute run's `records` job then opens a records PR, built on the latest `main` rather than the run's commit, which touches only `deployments/<env>.json` and the package's `Published.toml`, waits for `pr.yml` to pass on it, and merges it with the release GitHub App. If the merge fails, the run fails and the PR stays open for a person to approve and merge.

propose and execute take a minute or more inside signer-api, longer than the proxy in front of it waits (60 s). The workflow asks signer-api to answer `202` while it's still working (`Prefer: respond-async`) and sends the same request again until it has the result; signer-api runs each call as a job keyed by what it releases, so a repeat joins it instead of making a second proposal or upgrade.

## Dispatching by Hand

Every step can still be dispatched from the Actions tab with an env, a package, and an action. `dry-run` runs the gate, builds the package, and asks signer-api to rebuild the same commit and compare digests, without touching the chain. `propose` and `execute` do what the automatic triggers do. `release-execute-passed.yml` dispatches execute for a passed proposal nobody picked up, so executing by hand is for a failed execute run, or a proposal past its expiry that should still be released.

`allow_unchanged` releases a package whose source hasn't changed since its last release. That's how a dependent is relinked against a newer dependency, which is never done automatically. Relink when the dependent needs something the new dependency added, or straight after a release that raises `MIN_SUPPORTED`.

## Packages That Depend on Each Other

Releasing a package changes nothing for the packages that depend on it. They keep calling the version they linked until they're released themselves, so a routine framework release needs no proposals release, and no vote on one.

The one ordering rule is that a package can't be released while a local dependency, direct or transitive, has unreleased changes. A local dependency compiles from the source in the commit but links the version its `Published.toml` names, and those only agree when the source equals the last release. If a merge changes the framework and proposals together, the framework is proposed and proposals waits. When the framework's records PR merges, `release-on-merge.yml` sees that proposals' dependency was released and dispatches proposals, since it still has changes of its own.

## The Gate

`scripts/release_gate.py check` refuses a release when a local dependency has source that differs from its last release in that env, and when the package itself hasn't changed since its last release, unless `allow_unchanged` is set. `release_gate.py changed` decides what a push proposes.

A package may sit in a subdirectory of `packages/`, as `composites/armature_vault` and `primitives/roles` do. Records still key it by its directory name, so no two packages may share one, and a record's optional `path` must name the package's real directory. signer-api applies the same rules when it walks a build's local dependencies.

The comparison uses a source hash over the git tree of the package's `sources/` and the blob of its `Move.toml` with the `[environments]` table left out, recorded as `sourceHash` in `deployments/<env>.json`. `Published.toml`, `Move.lock`, `tests/` and `[environments]` don't count: adding a build env (such as `live`) changes no env's bytecode, so it doesn't make any recorded release look stale. The table runs from its header to the next table header, and signer-api strips it the same way (`release-train.ts`), so both compute the same hash. A manifest without `[environments]` hashes exactly as its blob. `release_gate.py record` writes the new version, digest, commit, hash, and the dependency versions the new version links (`linked`, kept for reference) after an execution, and moves the previous entry into `history`. `scripts/test_release_gate.py` runs these scenarios in a throwaway clone, and runs in `pr.yml`.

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

- A GitHub Environment `release-<env>`, limited to the main branch, with the variable `SIGNER_API_URL` and optionally `ARMATURE_RELEASES_URL` for the vote link. Environments are declared in triex-root-infra `github_environments.tf`; `release-testnet_stillness`, `release-ptu` and `release-live` exist.
- The release GitHub App `armature-release` (ID 6161861), installed on this repository only with contents and pull-requests write. Its ID is in each environment's variable `RELEASE_APP_ID` and its key in the environment secret `RELEASE_APP_PRIVATE_KEY`. Terraform creates the environment but the secret is set by hand, so set it when the environment is created: propose and execute now fail before touching the chain without it, since the records job couldn't record the release. It is a bypass actor on armature's main for pull requests only, so it can merge records PRs (triex-root-infra `github_rulesets.tf`).
- signer-api configured to accept that environment name, with the package and its cap in its allowlist ([release-onboarding.md](release-onboarding.md), Step 4).
- armature-app-api able to dispatch `release.yml` (Actions write on this repository only), for execute on the deciding vote.

## Not Done Yet

CODEOWNERS on `packages/**`, `.github/workflows/**`, and `.sui-version` still needs owners chosen. Depending on Armature packages through pinned MVR names instead of local paths would remove the dependency check above, but needs each package's MVR name registered first.
