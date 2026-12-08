module armature_proposals::propose_upgrade;

use std::internal::{Self, Permit};

/// Authorize a package upgrade using a stored UpgradeCap.
public struct ProposeUpgrade has drop, store {
    cap_id: ID,
    package_id: ID,
    digest: vector<u8>,
    policy: u8,
}

// === Constructor ===

public fun new(cap_id: ID, package_id: ID, digest: vector<u8>, policy: u8): ProposeUpgrade {
    ProposeUpgrade { cap_id, package_id, digest, policy }
}

// === Accessors ===

public fun cap_id(self: &ProposeUpgrade): ID { self.cap_id }

/// The package's current ID (`package::upgrade_package`), the version being
/// upgraded. `execute_propose_upgrade` aborts unless the cap matches it.
public fun package_id(self: &ProposeUpgrade): ID { self.package_id }

public fun digest(self: &ProposeUpgrade): &vector<u8> { &self.digest }

public fun policy(self: &ProposeUpgrade): u8 { self.policy }

// === Handler authority ===

/// `Permit<ProposeUpgrade>` for this package's handler: the only way to spend or close
/// an `ExecutionTicket<ProposeUpgrade>` (see `proposal::ticket_request`).
public(package) fun permit(): Permit<ProposeUpgrade> { internal::permit() }
