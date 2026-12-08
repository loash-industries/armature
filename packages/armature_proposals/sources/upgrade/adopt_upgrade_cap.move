module armature_proposals::adopt_upgrade_cap;

use std::internal::{Self, Permit};

/// Take custody of a package's `UpgradeCap`, so the OU governs that package's
/// upgrades through `ProposeUpgrade`.
///
/// The executor passes the cap by value in the execution PTB, so whoever runs
/// it must own the cap. The payload names the cap and its package, so voters
/// approve one specific package; the handler aborts if the cap passed in is
/// any other. The adopted cap's ID is what a later `ProposeUpgrade` names.
///
/// Vote-only, like `AdoptCurrency`. An OU can list it as a bypass type, but
/// `external_execution::ticket_from_cap` needs `Permit<AdoptUpgradeCap>`, which
/// is package-only here, and nothing in this package mints a bypass ticket
/// for it.
public struct AdoptUpgradeCap has drop, store {
    cap_id: ID,
    package_id: ID,
}

// === Constructor ===

public fun new(cap_id: ID, package_id: ID): AdoptUpgradeCap {
    AdoptUpgradeCap { cap_id, package_id }
}

// === Accessors ===

public fun cap_id(self: &AdoptUpgradeCap): ID { self.cap_id }

/// The package's current ID (`package::upgrade_package`): the latest version
/// when the cap is adopted.
public fun package_id(self: &AdoptUpgradeCap): ID { self.package_id }

// === Handler authority ===

/// `Permit<AdoptUpgradeCap>` for this package's handler: the only way to spend or close
/// an `ExecutionTicket<AdoptUpgradeCap>` (see `proposal::ticket_request`).
public(package) fun permit(): Permit<AdoptUpgradeCap> { internal::permit() }
