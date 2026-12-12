module armature_mvr::create_package_info;

use std::internal::Permit;

/// Create an MVR `PackageInfo` for a package whose `UpgradeCap` the OU holds,
/// and send it to `recipient`.
///
/// MVR's `package_info::new` needs `&mut UpgradeCap`, so a package whose cap is
/// already in a vault can't get a `PackageInfo` any other way short of taking
/// the cap out. The handler loans the cap for the one call and returns it in
/// the same transaction, so the cap never leaves the vault.
///
/// The payload names the cap and its package, like `AdoptUpgradeCap` and
/// `ProposeUpgrade`, so voters approve one specific package. The recipient
/// holds the `PackageInfo` and can write its git versioning and metadata, or
/// transfer it. It can't repoint an MVR name (the AppCap does that) or touch
/// the package.
///
/// Each run creates a new `PackageInfo`. MVR names point at one by ID, so a
/// second one for the same package is harmless but unused until a name is
/// pointed at it.
public struct CreatePackageInfo has drop, store {
    cap_id: ID,
    package_id: ID,
    recipient: address,
}

// === Constructor ===

public fun new(cap_id: ID, package_id: ID, recipient: address): CreatePackageInfo {
    CreatePackageInfo { cap_id, package_id, recipient }
}

// === Accessors ===

public fun cap_id(self: &CreatePackageInfo): ID { self.cap_id }

/// The package's current ID (`package::upgrade_package`). The handler aborts
/// unless the loaned cap matches it.
public fun package_id(self: &CreatePackageInfo): ID { self.package_id }

public fun recipient(self: &CreatePackageInfo): address { self.recipient }

// === Handler authority ===

/// `Permit<CreatePackageInfo>` for this package's handler: the only way to
/// spend or close an `ExecutionTicket<CreatePackageInfo>`.
public(package) fun permit(): Permit<CreatePackageInfo> { internal::permit() }
