module armature_proposals::adopt_cap;

use armature::capability_vault::SubOUControl;
use std::internal::{Self, Permit};
use std::type_name::{Self, TypeName};
use sui::coin::{DenyCapV2, TreasuryCap};
use sui::package::UpgradeCap;

// === Errors ===

/// `TreasuryCap<T>`, `DenyCapV2<T>` and `UpgradeCap` have their own types,
/// `AdoptCurrency<T>`, `AdoptDenyCap<T>` and `AdoptUpgradeCap`, whose events
/// indexers read.
const EHasOwnAdoptType: u64 = 0;

/// Take custody of any `key + store` object held at an address, such as
/// another package's admin cap, a `Publisher`, a coin's `MetadataCap`, or a
/// SubOU's `FreezeAdminCap`.
///
/// The executor passes the cap by value in the execution PTB, so whoever runs
/// it must own the cap. The payload names the cap and its type, so voters
/// approve one specific object; the handler aborts if the cap passed in is
/// any other.
///
/// A `SubOUControl` goes through `vault_ops::execute_adopt_subou_control`,
/// which checks it is the SubOU's registered control and refuses an OU's own
/// control. Every other type goes through `vault_ops::execute_adopt_cap`.
///
/// Vote-gated, so no one can push objects into a vault unasked: the vault
/// lists every cap ID in its own object, which a flood could fill. Vote-only,
/// like `AdoptUpgradeCap`. An OU can list it as a bypass type, but
/// `external_execution::ticket_from_cap` needs `Permit<AdoptCap>`, which is
/// package-only here, and nothing in this package mints a bypass ticket for
/// it.
public struct AdoptCap has drop, store {
    cap_id: ID,
    cap_type: TypeName,
}

// === Constructor ===

/// Adopt the object `cap_id`, of type `T`. Aborts with `EHasOwnAdoptType`
/// for `TreasuryCap<_>`, `DenyCapV2<_>` and `UpgradeCap`.
public fun new<T: key + store>(cap_id: ID): AdoptCap {
    let cap_type = type_name::with_defining_ids<T>();
    assert!(!has_own_adopt_type(&cap_type), EHasOwnAdoptType);
    AdoptCap { cap_id, cap_type }
}

// === Accessors ===

public fun cap_id(self: &AdoptCap): ID { self.cap_id }

/// The cap's type, with defining IDs (`type_name::with_defining_ids`), as
/// on-chain object types show it.
public fun cap_type(self: &AdoptCap): TypeName { self.cap_type }

/// Whether the payload adopts a `SubOUControl`.
public fun is_subou_control(self: &AdoptCap): bool {
    self.cap_type == type_name::with_defining_ids<SubOUControl>()
}

// === Handler authority ===

/// `Permit<AdoptCap>` for this package's handlers: the only way to spend or close
/// an `ExecutionTicket<AdoptCap>` (see `proposal::ticket_request`).
public(package) fun permit(): Permit<AdoptCap> { internal::permit() }

// === Internal ===

/// `UpgradeCap`, or `TreasuryCap<_>` or `DenyCapV2<_>` for any coin.
fun has_own_adopt_type(t: &TypeName): bool {
    if (t == &type_name::with_defining_ids<UpgradeCap>()) return true;
    is_coin_cap(t, &type_name::with_defining_ids<TreasuryCap<AdoptCap>>())
        || is_coin_cap(t, &type_name::with_defining_ids<DenyCapV2<AdoptCap>>())
}

/// Whether `t` is `generic` with any type argument.
fun is_coin_cap(t: &TypeName, generic: &TypeName): bool {
    t.address_string() == generic.address_string()
        && t.module_string() == generic.module_string()
        && t.datatype_string() == generic.datatype_string()
}
