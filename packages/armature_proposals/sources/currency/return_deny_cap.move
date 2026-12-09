module armature_proposals::return_deny_cap;

use std::internal::{Self, Permit};

/// Send coin `T`'s `DenyCapV2<T>` out of the OU's vault to `recipient`,
/// ending the OU's control of the coin's deny list and global pause.
public struct ReturnDenyCap<phantom T> has drop, store {
    deny_cap_id: ID,
    recipient: address,
}

// === Constructor ===

public fun new<T>(deny_cap_id: ID, recipient: address): ReturnDenyCap<T> {
    ReturnDenyCap { deny_cap_id, recipient }
}

// === Accessors ===

public fun deny_cap_id<T>(self: &ReturnDenyCap<T>): ID { self.deny_cap_id }

public fun recipient<T>(self: &ReturnDenyCap<T>): address { self.recipient }

// === Handler authority ===

/// `Permit<ReturnDenyCap<T>>` for this package's handler: the only way to
/// spend or close an `ExecutionTicket<ReturnDenyCap<T>>` (see `proposal::ticket_request`).
public(package) fun permit<T>(): Permit<ReturnDenyCap<T>> { internal::permit() }
