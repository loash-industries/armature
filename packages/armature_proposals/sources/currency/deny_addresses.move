module armature_proposals::deny_addresses;

use std::internal::{Self, Permit};

// === Errors ===

/// The payload lists no address.
const ENoAddresses: u64 = 0;
/// The payload lists more than MAX_ADDRESSES addresses.
const ETooManyAddresses: u64 = 1;

// === Constants ===

/// Most addresses one proposal may add or remove.
const MAX_ADDRESSES: u64 = 100;

/// Add `addresses` to coin `T`'s deny list with the `DenyCapV2<T>` the OU
/// holds (adopted with `AdoptCap`). A denied address cannot use `Coin<T>` as a
/// transaction input from then on, and cannot receive it from the next epoch
/// (`coin::deny_list_v2_add`). Adding an address already denied changes
/// nothing.
public struct DenyAddresses<phantom T> has drop, store {
    deny_cap_id: ID,
    addresses: vector<address>,
}

/// Remove `addresses` from coin `T`'s deny list. Inputs work again at once;
/// receiving resumes at the next epoch (`coin::deny_list_v2_remove`).
/// Removing an address not denied changes nothing.
public struct UndenyAddresses<phantom T> has drop, store {
    deny_cap_id: ID,
    addresses: vector<address>,
}

// === Constructors ===

/// Aborts with `ENoAddresses` for an empty list and `ETooManyAddresses` for
/// more than MAX_ADDRESSES.
public fun new_deny<T>(deny_cap_id: ID, addresses: vector<address>): DenyAddresses<T> {
    assert_addresses(&addresses);
    DenyAddresses { deny_cap_id, addresses }
}

/// Aborts with `ENoAddresses` for an empty list and `ETooManyAddresses` for
/// more than MAX_ADDRESSES.
public fun new_undeny<T>(deny_cap_id: ID, addresses: vector<address>): UndenyAddresses<T> {
    assert_addresses(&addresses);
    UndenyAddresses { deny_cap_id, addresses }
}

// === Accessors ===

public fun deny_cap_id<T>(self: &DenyAddresses<T>): ID { self.deny_cap_id }

public fun addresses<T>(self: &DenyAddresses<T>): &vector<address> { &self.addresses }

public fun undeny_cap_id<T>(self: &UndenyAddresses<T>): ID { self.deny_cap_id }

public fun undeny_addresses<T>(self: &UndenyAddresses<T>): &vector<address> {
    &self.addresses
}

public fun max_addresses(): u64 { MAX_ADDRESSES }

// === Handler authority ===

/// `Permit<DenyAddresses<T>>` for this package's handler: the only way to
/// spend or close an `ExecutionTicket<DenyAddresses<T>>` (see `proposal::ticket_request`).
public(package) fun deny_permit<T>(): Permit<DenyAddresses<T>> { internal::permit() }

/// `Permit<UndenyAddresses<T>>` for this package's handler.
public(package) fun undeny_permit<T>(): Permit<UndenyAddresses<T>> { internal::permit() }

// === Private Functions ===

fun assert_addresses(addresses: &vector<address>) {
    assert!(!addresses.is_empty(), ENoAddresses);
    assert!(addresses.length() <= MAX_ADDRESSES, ETooManyAddresses);
}
