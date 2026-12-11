# armature_mvr: MVR Package Info for Vaulted Packages

`armature_mvr` holds one proposal type, `CreatePackageInfo`. It lets an OU create the Move Registry (MVR) `PackageInfo` for a package whose `UpgradeCap` sits in the OU's capability vault.

An MVR name points at a `PackageInfo`, and MVR's `package_info::new` needs `&mut UpgradeCap`. Once the release team has adopted a package's cap, nothing else can create one without taking the cap out of the vault. ARMNT is the first case: its cap was adopted before it had a `PackageInfo` (ARMATURE-56).

The package lives outside the framework because the framework is at Sui's package size limit, and outside `armature_proposals` so that only this package depends on MVR.

## The Proposal

`CreatePackageInfo { cap_id, package_id, recipient }` names the cap, the package it upgrades, and the address that receives the new `PackageInfo`. `package_info_ops::execute_create_package_info` loans the cap from the vault, checks that it upgrades `package_id`, creates the `PackageInfo`, sends it to `recipient`, and returns the cap in the same transaction. It aborts with `EPackageMismatch` if the cap is for another package. The cap never leaves the vault, and the event `PackageInfoCreated` records the new object's ID.

Enable it with `package_info_ops::permissions()` (`VAULT_BORROW`) and `package_info_ops::borrow_scope()` (`UpgradeCap` only). `VAULT_BORROW` is an 80% bit, so the config needs an approval threshold of at least 8000. Without the borrow scope the loan aborts with `proposal::EBorrowScopeDenied`.

## What the Recipient Can Do

Whoever holds the `PackageInfo` can set its git versioning and metadata, and can transfer it. It can't repoint an MVR name, because the AppCap does that, and it can't touch the package. Testnet's MVR metadata package (v1, `0xb96f44d0…b9f4`) has no `receive`, so the `PackageInfo` has to sit at an address, not inside an object. For now that is signer-api's MVR writer address, a different key from its board seat.

Each run creates a new `PackageInfo`. A second one for the same package is harmless, but no name points at it until the AppCap holder repoints one.

## Building

The package targets the `ptu` environment, where the release team runs. MVR's `package_info` is an older-style package whose `Move.lock` records its address under `testnet`, so the manifest replaces it for `ptu` with `use-environment = "testnet"`. Its own dependency `Codec` then resolves to its testnet address too.

Build with `sui move build --path packages/armature_mvr --build-env ptu`. If the build reports `Codec` as unpublished, delete `packages/armature_mvr/Move.lock` and build again. A lockfile written by an earlier resolution can pin `Codec` to the wrong environment, and lockfiles aren't committed in this repository.
