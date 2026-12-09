/// Handlers for a regulated coin's `DenyCapV2<T>` held in an OU's vault: the
/// deny list (`DenyAddresses`, `UndenyAddresses`) and the global pause
/// (`PauseCoin`, `UnpauseCoin`). The cap enters the vault through the generic
/// `AdoptCap` and leaves it through a type holding `VAULT_EXTRACT`.
///
/// The deny list itself is Sui's shared `DenyList` (`0x403`); every handler
/// that changes it takes it by `&mut` and borrows the cap from the vault for
/// the one `coin::deny_list_v2_*` call.
module armature_proposals::deny_list_ops;

use armature::capability_vault::CapabilityVault;
use armature::proposal::{ExecutionRequest, ExecutionTicket};
use armature_proposals::coin_pause::{Self, PauseCoin, UnpauseCoin};
use armature_proposals::deny_addresses::{Self, DenyAddresses, UndenyAddresses};
use std::ascii::String;
use std::type_name;
use sui::coin::{Self, DenyCapV2};
use sui::deny_list::DenyList;
use sui::event;

// === Errors ===

const EVaultOUMismatch: u64 = 0;
/// The payload's `deny_cap_id` is not in the vault.
const ECapNotInVault: u64 = 1;
/// The payload's `deny_cap_id` is in the vault but is not a `DenyCapV2<T>`.
const ECapTypeMismatch: u64 = 2;

// === Events ===

public struct AddressesDenied has copy, drop {
    ou_id: ID,
    coin_type: String,
    addresses: vector<address>,
}

public struct AddressesUndenied has copy, drop {
    ou_id: ID,
    coin_type: String,
    addresses: vector<address>,
}

public struct CoinPaused has copy, drop {
    ou_id: ID,
    coin_type: String,
}

public struct CoinUnpaused has copy, drop {
    ou_id: ID,
    coin_type: String,
}

// === Handlers ===

/// Execute a DenyAddresses proposal: add each address to coin `T`'s deny list.
public fun execute_deny_addresses<T>(
    vault: &mut CapabilityVault,
    deny_list: &mut DenyList,
    ticket: ExecutionTicket<DenyAddresses<T>>,
    ctx: &mut TxContext,
) {
    let payload = ticket.ticket_payload();
    let addresses = *payload.addresses();
    let cap = borrow_deny_cap<T, DenyAddresses<T>>(
        vault,
        payload.deny_cap_id(),
        ticket.ticket_request(deny_addresses::deny_permit<T>()),
    );
    addresses.do_ref!(|addr| coin::deny_list_v2_add(deny_list, cap, *addr, ctx));

    event::emit(AddressesDenied { ou_id: vault.ou_id(), coin_type: coin_type<T>(), addresses });

    ticket.discharge(deny_addresses::deny_permit<T>());
}

/// Execute an UndenyAddresses proposal: remove each address from coin `T`'s
/// deny list.
public fun execute_undeny_addresses<T>(
    vault: &mut CapabilityVault,
    deny_list: &mut DenyList,
    ticket: ExecutionTicket<UndenyAddresses<T>>,
    ctx: &mut TxContext,
) {
    let payload = ticket.ticket_payload();
    let addresses = *payload.undeny_addresses();
    let cap = borrow_deny_cap<T, UndenyAddresses<T>>(
        vault,
        payload.undeny_cap_id(),
        ticket.ticket_request(deny_addresses::undeny_permit<T>()),
    );
    addresses.do_ref!(|addr| coin::deny_list_v2_remove(deny_list, cap, *addr, ctx));

    event::emit(AddressesUndenied { ou_id: vault.ou_id(), coin_type: coin_type<T>(), addresses });

    ticket.discharge(deny_addresses::undeny_permit<T>());
}

/// Execute a PauseCoin proposal: turn on coin `T`'s global pause. Aborts
/// (`coin::EGlobalPauseNotAllowed`) if the cap was made without it.
public fun execute_pause_coin<T>(
    vault: &mut CapabilityVault,
    deny_list: &mut DenyList,
    ticket: ExecutionTicket<PauseCoin<T>>,
    ctx: &mut TxContext,
) {
    let cap = borrow_deny_cap<T, PauseCoin<T>>(
        vault,
        ticket.ticket_payload().pause_cap_id(),
        ticket.ticket_request(coin_pause::pause_permit<T>()),
    );
    coin::deny_list_v2_enable_global_pause(deny_list, cap, ctx);

    event::emit(CoinPaused { ou_id: vault.ou_id(), coin_type: coin_type<T>() });

    ticket.discharge(coin_pause::pause_permit<T>());
}

/// Execute an UnpauseCoin proposal: turn coin `T`'s global pause off.
public fun execute_unpause_coin<T>(
    vault: &mut CapabilityVault,
    deny_list: &mut DenyList,
    ticket: ExecutionTicket<UnpauseCoin<T>>,
    ctx: &mut TxContext,
) {
    let cap = borrow_deny_cap<T, UnpauseCoin<T>>(
        vault,
        ticket.ticket_payload().unpause_cap_id(),
        ticket.ticket_request(coin_pause::unpause_permit<T>()),
    );
    coin::deny_list_v2_disable_global_pause(deny_list, cap, ctx);

    event::emit(CoinUnpaused { ou_id: vault.ou_id(), coin_type: coin_type<T>() });

    ticket.discharge(coin_pause::unpause_permit<T>());
}

// === Private Functions ===

/// Borrow the vault's `DenyCapV2<T>` named `cap_id` for `request`, after
/// checking the vault is the request's OU's and the ID names that cap type.
fun borrow_deny_cap<T, P>(
    vault: &mut CapabilityVault,
    cap_id: ID,
    request: &ExecutionRequest<P>,
): &mut DenyCapV2<T> {
    assert!(vault.ou_id() == request.req_ou_id(), EVaultOUMismatch);
    assert_cap_in_vault<T>(vault, cap_id);
    vault.borrow_cap_mut(cap_id, request)
}

/// Assert `cap_id` names a `DenyCapV2<T>` currently held in `vault`: present
/// (`ECapNotInVault`) and registered under that type (`ECapTypeMismatch`), so
/// a payload for coin `T` cannot be steered at another coin's cap.
fun assert_cap_in_vault<T>(vault: &CapabilityVault, cap_id: ID) {
    assert!(vault.contains(cap_id), ECapNotInVault);
    assert!(vault.ids_for_type<DenyCapV2<T>>().contains(&cap_id), ECapTypeMismatch);
}

fun coin_type<T>(): String {
    type_name::with_original_ids<T>().into_string()
}
