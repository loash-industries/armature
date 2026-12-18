module armature_proposals::release_cap;

use armature::capability_vault::SubOUControl;
use armature::proposal::ExternalExecutionCap;
use armature_staking::staking::{HeldDelegateCap, HeldStake};
use std::internal::{Self, Permit};
use std::type_name::{Self, TypeName};
use sui::coin::TreasuryCap;

// === Errors ===

/// `TreasuryCap<T>` has its own type, `ReturnCurrencyCap<T>`, whose event
/// indexers read.
const EHasOwnReleaseType: u64 = 0;
/// A `SubOUControl` makes its holder the SubOU's controller, so it never goes
/// to an address.
const EReleasesControl: u64 = 1;
/// An `ExternalExecutionCap<P>` lets its holder run type `P` without a vote,
/// so it never goes to an address. `DisableBypassType` destroys it.
const EReleasesBypassCap: u64 = 2;
/// A `HeldStake<T>` holds treasury coins that its holder can unstake, so it
/// never goes to an address: `UnstakeToTreasury<T>` returns them to the
/// treasury.
const EReleasesHeldStake: u64 = 3;
/// A `HeldDelegateCap` is the OU's vote in another OU's staked governance,
/// so it never goes to an address. Moving it between OUs goes through
/// `TransferCapToSubOU` and `ReclaimCapFromSubOU`.
const EReleasesHeldDelegateCap: u64 = 4;

/// Send one cap from the OU's capability vault to an address: the inverse of
/// `AdoptCap`. Covers any `key + store` object the vault holds, such as
/// another package's admin cap, a `Publisher`, a coin's `MetadataCap` or
/// `DenyCapV2`, an `UpgradeCap`, or a SubOU's `FreezeAdminCap`.
///
/// The payload names the cap, its type, and the recipient, so voters approve
/// one specific transfer; the handler aborts if the vault does not hold that
/// cap under that type.
///
/// Refused at construction: `TreasuryCap<_>` (use `ReturnCurrencyCap<T>`),
/// `SubOUControl` (an address would become the SubOU's controller),
/// `ExternalExecutionCap<_>` (an address could run a bypass type without a
/// vote), `HeldStake<_>` (an address could unstake the treasury's coins; use
/// `UnstakeToTreasury<T>`) and `HeldDelegateCap` (an address would hold the
/// OU's vote in another OU).
///
/// Releasing a SubOU's `FreezeAdminCap` stops the OU from spinning that SubOU
/// out, since `SpinOutSubOU` extracts the cap from the vault, until the cap
/// is adopted back with `AdoptCap`.
///
/// Vote-only, like `AdoptCap`. An OU can list it as a bypass type, but
/// `external_execution::ticket_from_cap` needs `Permit<ReleaseCap>`, which is
/// package-only here, and nothing in this package mints a bypass ticket for
/// it.
public struct ReleaseCap has drop, store {
    cap_id: ID,
    cap_type: TypeName,
    recipient: address,
}

// === Constructor ===

/// Release the vault's cap `cap_id`, of type `T`, to `recipient`. Aborts with
/// `EHasOwnReleaseType` for `TreasuryCap<_>`, `EReleasesControl` for
/// `SubOUControl`, `EReleasesBypassCap` for `ExternalExecutionCap<_>`,
/// `EReleasesHeldStake` for `HeldStake<_>` and `EReleasesHeldDelegateCap` for
/// `HeldDelegateCap`.
public fun new<T: key + store>(cap_id: ID, recipient: address): ReleaseCap {
    let cap_type = type_name::with_defining_ids<T>();
    assert!(
        !same_generic(&cap_type, &type_name::with_defining_ids<TreasuryCap<ReleaseCap>>()),
        EHasOwnReleaseType,
    );
    assert!(cap_type != type_name::with_defining_ids<SubOUControl>(), EReleasesControl);
    assert!(
        !same_generic(&cap_type, &type_name::with_defining_ids<ExternalExecutionCap<ReleaseCap>>()),
        EReleasesBypassCap,
    );
    assert!(
        !same_generic(&cap_type, &type_name::with_defining_ids<HeldStake<ReleaseCap>>()),
        EReleasesHeldStake,
    );
    assert!(cap_type != type_name::with_defining_ids<HeldDelegateCap>(), EReleasesHeldDelegateCap);
    ReleaseCap { cap_id, cap_type, recipient }
}

// === Accessors ===

public fun cap_id(self: &ReleaseCap): ID { self.cap_id }

/// The cap's type, with defining IDs (`type_name::with_defining_ids`), as
/// on-chain object types show it.
public fun cap_type(self: &ReleaseCap): TypeName { self.cap_type }

public fun recipient(self: &ReleaseCap): address { self.recipient }

// === Handler authority ===

/// `Permit<ReleaseCap>` for this package's handler: the only way to spend or
/// close an `ExecutionTicket<ReleaseCap>` (see `proposal::ticket_request`).
public(package) fun permit(): Permit<ReleaseCap> { internal::permit() }

// === Internal ===

/// Whether `t` is `generic`'s type with any type argument.
fun same_generic(t: &TypeName, generic: &TypeName): bool {
    t.address_string() == generic.address_string()
        && t.module_string() == generic.module_string()
        && t.datatype_string() == generic.datatype_string()
}
