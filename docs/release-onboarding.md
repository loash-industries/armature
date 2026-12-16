# Bringing a Package Under Release Team Custody

This is the runbook for moving one more package into the release team's vault, so that it is upgraded only through `.github/workflows/release.yml` ([releases.md](releases.md)). It is written from the ARMNT pilot (`armature_token` on `testnet_stillness`, ARMATURE-58 and ARMATURE-56), which went through every step below. The order matters: some steps are cheap while the publisher still holds the UpgradeCap and need a vote, or a config change, once the cap is in the vault.

## Before You Start

Check three things first.

The package's local dependencies have to be in the records. signer-api builds a package with local dependencies only when they are released ([ADR 0002](adr/0002-independent-releases.md)): it recomputes each dependency's `sourceHash` from the commit and refuses the build unless it matches the dependency's record in `deployments/<env>.json`. So every dependency needs a complete record (Step 4) before a dependent can be released.

The env has to have a release team and a GitHub Environment. For `testnet_stillness`, `ptu` and `live` the environments `release-testnet_stillness`, `release-ptu` and `release-live` exist (triex-root-infra `github_environments.tf`), and signer-api accepts all three (`RELEASE_OIDC_ENVIRONMENTS` in signer-api-workload's prd values). The release team for `testnet_stillness` and `ptu` is OU `0x3858…2f36`, with vault `0x2d02…f529`. `live` has its own release team on the live framework, OU `0xf8e7…64fc` with vault `0x5e74…1f28`, which holds the caps of armature_staking, armature_framework, armature_proposals and armature_token.

The package needs an MVR name. Pick it with the cortex-config skill `platform/mvr-package-naming`. A package meant to persist unchanged into mainnet takes the unqualified mainnet form even on testnet (ARMNT is `@armature/token-v0`); everything else takes `@armature/<pkg>-c<cycle>-<env>-v<N>`.

## Step 1: Create the PackageInfo While the Publisher Holds the Cap

`package_info::new` needs `&mut UpgradeCap`. While the publisher still owns the cap this is one ordinary transaction. Once the cap is in the vault it needs a `CreatePackageInfo` proposal, and the release team's `CreatePackageInfo` config pins `borrow_ids` to the caps it was enabled for (only ARMNT's today), so a new cap would first need an `UpdateProposalConfig` that signer-api doesn't propose. Create it now.

The publisher, on the package's network (testnet MVR metadata is `0xb96f…b9f4`), creates the PackageInfo and sends it to signer-api's MVR writer address, `0x182aeaf3b32ffb36a28c83aa401f809bb7e3a5397f00aa442ea804d822429eb6`:

```
sui client ptb \
  --move-call 0xb96f44d08ae214887cae08d8ae061bbf6f0908b1bfccb710eea277f45150b9f4::package_info::new @<upgrade_cap> --assign pi \
  --move-call 0xb96f44d08ae214887cae08d8ae061bbf6f0908b1bfccb710eea277f45150b9f4::package_info::transfer pi @0x182aeaf3b32ffb36a28c83aa401f809bb7e3a5397f00aa442ea804d822429eb6
```

Testnet's MVR metadata package (v1) has no `receive`, so the PackageInfo has to sit at an address, which is why it goes to the writer and not to the OU. The writer can write git versioning and metadata on it, or send it away. It cannot repoint the name or touch the package, and it is deliberately not the release team seat key.

Leave git versioning empty. signer-api fills it in at Step 5 from the records, so there is no hand-typed commit to get wrong.

## Step 2: Register the MVR Name

The SuiNS names and every AppCap live in the mainnet wallet `0xed5e…5c33`, so this is a mainnet transaction that wallet signs. One PTB registers the label under the namespace NFT, points the testnet entry at the PackageInfo, the package's current address, and its cap, and sends the AppCap back to `0xed5e`. The IDs are MVR core `0xbb97…ee54`, registry `0x0e5d…7727`, testnet chain ID `4c78adac`, and for `@armature` the `armature.sui` NFT `0x67f7…0f0d`.

Build the unsigned transaction with the TypeScript SDK, not `sui client ptb --serialize-unsigned-transaction`. Sui 1.86's CLI gives transactions a `Validity` expiration that older CLIs can't decode (`invalid value: integer 3, expected variant index 0 <= i < 3`) and that lapses after one epoch. Set `tx.setExpiration({ None: true })` and simulate before handing it over. For ARMNT the transaction is `3UXPENYjURaGKkDxhY3FTFHyXt5Puhqid4GhTsAKDrXR`.

Check the result on `https://testnet.mvr.mystenlabs.com/v1/names/<name>`. It should show the PackageInfo, the current version, and `git_info: null` for now.

## Step 3: Adopt the Cap into the Vault

Add the package to signer-api's release targets first (Step 4, item 1), then dispatch the Release workflow with action `governance-propose`, input `governance` set to `adopt-upgrade-cap`, and the package. signer-api proposes `AdoptUpgradeCap` with the cap and the package it currently upgrades, and votes yes. The type is 80/80, so the human member votes too.

Whoever executes it must both own the cap and be a current member of the release team, because `board_voting::ticket_from_vote` aborts with `ENotEligible` (7) for any other sender. The publisher is usually not a member, so it first transfers the cap to the human member, who then executes in one transaction: `board_voting::ticket_from_vote<AdoptUpgradeCap>(ou, proposal, freeze, clock)`, then `upgrade_ops::execute_adopt_upgrade_cap(vault, cap, ticket)`, passing the cap by value. Several packages can be adopted in the same transaction, one ticket and one call each. The handler aborts if the cap or its package isn't the one the voters approved, and emits `UpgradeCapAdopted`. The armature app's release page offers the same execution to a member who holds the cap.

From here on the cap only moves through votes. Check the vault holds it before going on.

## Step 4: Tell signer-api and the Records About It

Four places name a releasable package, and all four have to agree.

1. signer-api's release targets (`src/armature-release/release-targets.ts`, or the `RELEASE_TARGETS` override): add the package under the env with its `capId` and `packageInfoId`.
2. signer-api's build allowlist, `RELEASE_PACKAGES`: the default is `ARMATURE_PACKAGES` in `src/release-sources/release-sources.ts` (armature_token, armature_staking, armature_framework, armature_proposals and armature_trading), and prd doesn't override it. Add the package to the default, or set the variable in signer-api-workload.
3. `release.yml`'s `package` choice list: add the directory name.
4. `deployments/<env>.json` and the package's `Published.toml`: add a record with `originalId`, `publishedAt`, `upgradeCap`, `version`, `toolchain`, `sourceCommit`, `sourceHash` (`scripts/release_gate.py source-hash <pkg> --rev <commit>`), `sourceVerified`, `custody` (the OU and vault), and `linked`, plus a `history` entry per earlier version with its own `sourceCommit`. For a package published with a different toolchain than `.sui-version`, `sourceVerified` is `git`, matched by history instead of bytes. Check the record with `release_gate.py check --env <env> --package <pkg> --allow-unchanged`.

Deploy signer-api after merging, and wait until the new pods actually serve before dispatching. The first dispatch after a deploy can still reach an old pod for a few minutes. Don't approve an older Deploy run that is still waiting after a newer one has gone out, because it would roll prd back.

## Step 5: Backfill Git Versioning

Dispatch the Release workflow with action `git-versioning-backfill`, the env, and the package. signer-api reads `deployments/<env>.json` on main, checks the record's `upgradeCap` is the target's cap, and records each version's `sourceCommit` on the PackageInfo. The run fails if any version was skipped or failed, and a version already recorded comes back as `exists`, so a second dispatch is harmless. MVR then shows `git_info` for the name and for each `<name>/<N>`.

## Step 6: Prove It With a Small Release

Before any real change, release something small and additive, such as a `version()` function, the way the ARMNT pilot did: `dry-run`, then `propose`, a human vote, `execute`, and the records PR. The execute response's `gitVersioning` should say `set`, and MVR should show the new version with its commit. `sui client verify-source` against the recorded commit should pass, and nothing the package holds, such as balances or metadata, should change.

Also run the refusals once per env: a dispatch from a branch, a tampered CI digest, and signer-api alone trying to pass the proposal all have to fail.

## Lessons From the Pilot

Secrets that signer-api reads through External Secrets must be a JSON object with the expected key, and nothing after it. Write the value to a file, check it with `jq` (exact keys, expected format), and only then call `put-secret-value`. An invalid value fails the ExternalSecret quietly, and because signer-api's secret env vars are optional, the pod starts with the feature off. The startup log says which features are on.

An optional `secretKeyRef` is read only when a pod starts. After writing or fixing a secret, wait for the ExternalSecret to refresh (10 minutes) and restart the pods, either from ArgoCD or by bumping the `triex.io/restarted-at` pod annotation in signer-api-workload's prd values.

The release team has two members, so every governance change to the team itself needs both votes. signer-api only proposes the fixed changes it knows (Release Team Governance in [releases.md](releases.md)). Anything else, such as widening `CreatePackageInfo`'s `borrow_ids`, is a code change in signer-api first.
