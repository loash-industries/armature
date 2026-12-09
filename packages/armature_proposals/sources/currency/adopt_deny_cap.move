module armature_proposals::adopt_deny_cap;

use std::internal::{Self, Permit};

/// Take custody of a regulated coin's `DenyCapV2<T>`, so the OU manages that
/// coin's deny list (`DenyAddresses`, `UndenyAddresses`) and global pause
/// (`PauseCoin`, `UnpauseCoin`) from then on.
///
/// The executor passes the cap by value in the execution PTB, so whoever runs
/// it must own the cap. Like `AdoptCurrency`, the payload names only the coin:
/// a coin has one `DenyCapV2`, made with its currency.
///
/// Vote-only, like `AdoptCurrency`. An OU can list it as a bypass type, but
/// `external_execution::ticket_from_cap` needs `Permit<AdoptDenyCap<T>>`,
/// which is package-only here, and nothing in this package mints a bypass
/// ticket for it.
public struct AdoptDenyCap<phantom T> has drop, store {}

// === Constructor ===

public fun new<T>(): AdoptDenyCap<T> {
    AdoptDenyCap {}
}

// === Handler authority ===

/// `Permit<AdoptDenyCap<T>>` for this package's handler: the only way to spend
/// or close an `ExecutionTicket<AdoptDenyCap<T>>` (see `proposal::ticket_request`).
public(package) fun permit<T>(): Permit<AdoptDenyCap<T>> { internal::permit() }
