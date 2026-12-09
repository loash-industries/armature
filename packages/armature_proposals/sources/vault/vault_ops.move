module armature_proposals::vault_ops;

use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::ou::OU;
use armature::proposal::ExecutionTicket;
use armature_proposals::adopt_cap::{Self, AdoptCap};
use armature_proposals::release_cap::{Self, ReleaseCap};
use std::ascii::String;
use std::type_name;
use sui::event;

// === Errors ===

const EVaultOuMismatch: u64 = 0;
/// The cap passed in is not the payload's `cap_id`.
const ECapIdMismatch: u64 = 1;
/// The cap passed in is not of the payload's `cap_type`.
const ETypeMismatch: u64 = 2;
/// A `SubOUControl` goes through `execute_adopt_subou_control`.
const EUseAdoptSubOUControl: u64 = 3;
/// The control is not for the SubOU passed in.
const EControlMismatch: u64 = 4;
/// The control is not the SubOU's registered control.
const ENotRegisteredControl: u64 = 5;
/// An OU cannot hold its own control: it could pause itself, and only its
/// controller (itself, paused) could unpause it.
const ESelfControl: u64 = 6;
/// The vault does not hold the payload's `cap_id` under the handler's type.
const ECapNotHeld: u64 = 7;

// === Events ===

/// A cap entered the vault through an `AdoptCap` vote. `cap_type` uses
/// defining IDs.
public struct CapAdopted has copy, drop {
    ou_id: ID,
    cap_id: ID,
    cap_type: String,
}

/// `ou_id` now holds `subou_id`'s control, so it is the SubOU's controller.
/// Emitted with `CapAdopted`. The OU that held the control before released
/// it to an address earlier, with no event of its own.
public struct SubOUControlAdopted has copy, drop {
    ou_id: ID,
    subou_id: ID,
    control_cap_id: ID,
}

/// A cap left the vault for `recipient` through a `ReleaseCap` vote.
/// `cap_type` uses defining IDs.
public struct CapReleased has copy, drop {
    ou_id: ID,
    cap_id: ID,
    cap_type: String,
    recipient: address,
}

// === Handlers ===

/// Execute an AdoptCap proposal: store `cap` in the capability vault. The
/// executor passes the cap by value, so they must own it. Aborts unless `cap`
/// is the voted cap (`ECapIdMismatch`) of the voted type (`ETypeMismatch`).
/// A `SubOUControl` aborts with `EUseAdoptSubOUControl`.
public fun execute_adopt_cap<T: key + store>(
    vault: &mut CapabilityVault,
    cap: T,
    ticket: ExecutionTicket<AdoptCap>,
) {
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOuMismatch);

    let payload = ticket.ticket_payload();
    assert!(!payload.is_subou_control(), EUseAdoptSubOUControl);
    let cap_id = object::id(&cap);
    assert!(cap_id == payload.cap_id(), ECapIdMismatch);
    let cap_type = type_name::with_defining_ids<T>();
    assert!(cap_type == payload.cap_type(), ETypeMismatch);

    vault.store_cap(cap, ticket.ticket_request(adopt_cap::permit()));

    event::emit(CapAdopted { ou_id: vault.ou_id(), cap_id, cap_type: cap_type.into_string() });

    ticket.discharge(adopt_cap::permit());
}

/// Execute an AdoptCap proposal for a `SubOUControl`: store `control` in the
/// capability vault, which makes this OU `subou`'s controller. Aborts unless
/// `control` is the voted cap (`ECapIdMismatch`) and the payload names
/// `SubOUControl` (`ETypeMismatch`), `control` is for `subou`
/// (`EControlMismatch`) and is its registered control
/// (`ENotRegisteredControl`), and `subou` is not this OU (`ESelfControl`).
///
/// This OU taking the control of one of its own ancestors is not detected: a
/// SubOU records its control's ID, not its controller, so the chain cannot be
/// walked on-chain.
public fun execute_adopt_subou_control(
    vault: &mut CapabilityVault,
    control: SubOUControl,
    subou: &OU,
    ticket: ExecutionTicket<AdoptCap>,
) {
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOuMismatch);

    let payload = ticket.ticket_payload();
    let control_cap_id = object::id(&control);
    assert!(control_cap_id == payload.cap_id(), ECapIdMismatch);
    assert!(payload.is_subou_control(), ETypeMismatch);
    let subou_id = subou.id();
    assert!(control.subou_id() == subou_id, EControlMismatch);
    assert!(subou.controller_cap_id() == &option::some(control_cap_id), ENotRegisteredControl);
    assert!(subou_id != vault.ou_id(), ESelfControl);

    vault.store_cap(control, ticket.ticket_request(adopt_cap::permit()));

    let ou_id = vault.ou_id();
    event::emit(CapAdopted {
        ou_id,
        cap_id: control_cap_id,
        cap_type: type_name::with_defining_ids<SubOUControl>().into_string(),
    });
    event::emit(SubOUControlAdopted { ou_id, subou_id, control_cap_id });

    ticket.discharge(adopt_cap::permit());
}

/// Execute a ReleaseCap proposal: extract the voted cap from the capability
/// vault and send it to the voted recipient. Aborts unless `T` is the voted
/// type (`ETypeMismatch`) and the vault holds the voted cap under it
/// (`ECapNotHeld`). A cap on loan is not in the vault, so it cannot be
/// released until it is returned.
public fun execute_release_cap<T: key + store>(
    vault: &mut CapabilityVault,
    ticket: ExecutionTicket<ReleaseCap>,
) {
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOuMismatch);

    let payload = ticket.ticket_payload();
    let cap_id = payload.cap_id();
    let recipient = payload.recipient();
    let cap_type = type_name::with_defining_ids<T>();
    assert!(cap_type == payload.cap_type(), ETypeMismatch);
    assert!(vault.ids_for_type<T>().contains(&cap_id), ECapNotHeld);

    let cap: T = vault.extract_cap(cap_id, ticket.ticket_request(release_cap::permit()));

    event::emit(CapReleased {
        ou_id: vault.ou_id(),
        cap_id,
        cap_type: cap_type.into_string(),
        recipient,
    });

    transfer::public_transfer(cap, recipient);

    ticket.discharge(release_cap::permit());
}
