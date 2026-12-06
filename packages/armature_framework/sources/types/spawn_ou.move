module armature::spawn_ou;

use armature::governance::GovernanceTypeInit;
use std::internal::{Self, Permit};
use std::string::String;

/// Create a successor OU and transition this OU to Migrating status.
/// `freeze_admin` receives the successor's FreezeAdminCap. It is part of the
/// voted payload, not the executor: on a staked OU almost anyone may execute.
public struct SpawnOU has drop, store {
    governance_init: GovernanceTypeInit,
    name: String,
    metadata_uri: String,
    freeze_admin: address,
}

// === Constructor ===

public fun new(
    governance_init: GovernanceTypeInit,
    name: String,
    metadata_uri: String,
    freeze_admin: address,
): SpawnOU {
    SpawnOU { governance_init, name, metadata_uri, freeze_admin }
}

// === Accessors ===

public fun governance_init(self: &SpawnOU): &GovernanceTypeInit { &self.governance_init }

public fun name(self: &SpawnOU): &String { &self.name }

public fun metadata_uri(self: &SpawnOU): &String { &self.metadata_uri }

public fun freeze_admin(self: &SpawnOU): address { self.freeze_admin }

// === Handler authority ===

/// `Permit<SpawnOU>` for this package's handler: the only way to spend or close
/// an `ExecutionTicket<SpawnOU>` (see `proposal::ticket_request`).
public(package) fun permit(): Permit<SpawnOU> { internal::permit() }
