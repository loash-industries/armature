/// Handlers for the framework's OU-lifecycle types: CreateSubOU,
/// CreateConfiguredSubOU, SpawnOU, SpinOutSubOU and TransferAssets. They live in the framework
/// because only
/// this package can mint the `Permit` for these types (see
/// `proposal::ticket_request`).
module armature::lifecycle_ops;

use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::controller;
use armature::create_subou::{Self, CreateSubOU};
use armature::emergency;
use armature::governance;
use armature::ou::{Self, CreateConfiguredSubOU, OU, ProposalTypeInit};
use armature::proposal::{ExecutionRequest, ExecutionTicket};
use armature::spawn_ou::{Self, SpawnOU};
use armature::spin_out_subou::{Self, SpinOutSubOU};
use armature::transfer_assets::{Self, TransferAssets};
use armature::treasury_vault::TreasuryVault;
use std::string::String;
use std::type_name::{Self, TypeName};
use sui::event;

// === Errors ===

const EVaultOUMismatch: u64 = 0;
const ESubOUVaultMismatch: u64 = 1;
const EOUMismatch: u64 = 2;
const EAssetLimitExceeded: u64 = 4;
const ETargetTreasuryMismatch: u64 = 5;
const ETargetVaultMismatch: u64 = 6;
const ETargetOUMismatch: u64 = 7;
/// The source treasury or vault is not the one the transfer was begun with.
const ESourceMismatch: u64 = 8;
/// The coin type or cap ID is not in the TransferAssets payload, or has
/// already been moved.
const EAssetNotListed: u64 = 9;
/// finish_transfer_assets called before every listed asset was moved.
const EAssetsRemaining: u64 = 10;
/// SpinOutSubOU: the SubOU passed is not the payload's `subou_id`.
const ESubOUMismatch: u64 = 11;
/// SpinOutSubOU: the payload's `freeze_admin_cap_id` is not the spun-out
/// SubOU's FreezeAdminCap.
const EFreezeCapMismatch: u64 = 12;

// === Constants ===

const MAX_TRANSFER_ASSETS: u64 = 50;

// === Structs ===

/// Hot potato for a TransferAssets execution. Holds the ticket, so the
/// request never leaves this module: each listed asset is moved by
/// `transfer_coin` / `transfer_cap` straight into the payload's target
/// treasury or vault, and `finish_transfer_assets` aborts until every listed
/// asset has moved.
public struct AssetTransfer {
    ticket: ExecutionTicket<TransferAssets>,
    source_treasury_id: ID,
    source_vault_id: ID,
    coins_left: vector<TypeName>,
    caps_left: vector<ID>,
}

// === Events ===

public struct SubOUCreated has copy, drop {
    controller_ou_id: ID,
    subou_id: ID,
    control_cap_id: ID,
}

/// Emitted with SubOUCreated by CreateConfiguredSubOU: the types its
/// overrides enabled or reconfigured on the new SubOU (each also has its own
/// TypeSlotAdded / TypeSlotConfigUpdated event).
public struct SubOUConfigured has copy, drop {
    controller_ou_id: ID,
    subou_id: ID,
    type_names: vector<std::ascii::String>,
}

public struct SuccessorOUSpawned has copy, drop {
    origin_ou_id: ID,
    successor_ou_id: ID,
}

public struct SubOUSpunOut has copy, drop {
    controller_ou_id: ID,
    subou_id: ID,
}

public struct AssetsTransferInitiated has copy, drop {
    ou_id: ID,
    target_ou_id: ID,
    coin_count: u64,
    cap_count: u64,
}

// === Handlers ===

/// Execute a CreateSubOU proposal.
public fun execute_create_subou(
    vault: &mut CapabilityVault,
    ticket: ExecutionTicket<CreateSubOU>,
    ctx: &mut TxContext,
) {
    vault.check_version_mut();
    ticket.check_ticket_version();
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOUMismatch);

    let payload = ticket.ticket_payload();
    let (board, name, metadata_uri) = (
        *payload.initial_board(),
        *payload.name(),
        *payload.metadata_uri(),
    );
    let ticket_floor = ticket.ticket_min_version();
    let req = ticket.ticket_request(create_subou::permit());
    create_controlled_subou(vault, board, name, metadata_uri, vector[], ticket_floor, req, ctx);

    ticket.discharge(create_subou::permit());
}

/// Execute a CreateConfiguredSubOU proposal: CreateSubOU with the payload's
/// `overrides` applied to the new SubOU's proposal-type slots. Same checks,
/// version floors and custody: the SubOUControl and the SubOU's
/// FreezeAdminCap go into this OU's vault. The overrides pass the SubOU
/// construction checks (`EBlockedProposalType`, the config floors).
public fun execute_create_configured_subou(
    vault: &mut CapabilityVault,
    ticket: ExecutionTicket<CreateConfiguredSubOU>,
    ctx: &mut TxContext,
) {
    vault.check_version_mut();
    ticket.check_ticket_version();
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOUMismatch);

    let payload = ticket.ticket_payload();
    let (board, name, metadata_uri, overrides) = (
        *payload.ccs_initial_board(),
        *payload.ccs_name(),
        *payload.ccs_metadata_uri(),
        *payload.ccs_overrides(),
    );
    let type_names = overrides.map_ref!(|o| o.init_type_name().into_string());
    let ticket_floor = ticket.ticket_min_version();
    let req = ticket.ticket_request(ou::create_configured_subou_permit());
    let subou_id = create_controlled_subou(
        vault,
        board,
        name,
        metadata_uri,
        overrides,
        ticket_floor,
        req,
        ctx,
    );

    event::emit(SubOUConfigured { controller_ou_id: vault.ou_id(), subou_id, type_names });

    ticket.discharge(ou::create_configured_subou_permit());
}

/// Execute a SpawnOU proposal.
public fun execute_spawn_ou(ou: &mut OU, ticket: ExecutionTicket<SpawnOU>, ctx: &mut TxContext) {
    ou.check_version_mut();
    ticket.check_ticket_version();
    assert!(ou.id() == ticket.ticket_ou_id(), EOUMismatch);

    let payload = ticket.ticket_payload();

    // The successor inherits the higher of its predecessor's and the ticket's
    // version floor.
    let ticket_floor = ticket.ticket_min_version();
    let successor_floor = if (ou.min_version() > ticket_floor) ou.min_version() else ticket_floor;
    // A staked successor with the same coin keeps its predecessor's scope, so
    // stakes and delegations carry over with no restake and no new stake-age
    // wait. This is the only path that can give an OU an existing scope.
    let init = payload.governance_init();
    let gov = ou.governance();
    let inherited_scope = if (
        gov.is_staked() && init.init_is_staked() && init.init_coin() == gov.staked_coin()
    ) {
        option::some(gov.staked_scope())
    } else {
        option::none()
    };
    let successor_id = ou::create_with_floor_scoped(
        init,
        *payload.name(),
        *payload.metadata_uri(),
        successor_floor,
        inherited_scope,
        payload.freeze_admin(),
        ctx,
    );

    ou.set_migrating(successor_id, ticket.ticket_request(spawn_ou::permit()));

    event::emit(SuccessorOUSpawned {
        origin_ou_id: ou.id(),
        successor_ou_id: successor_id,
    });

    ticket.discharge(spawn_ou::permit());
}

/// Execute a SpinOutSubOU proposal.
///
/// Everything the handler touches belongs to one SubOU, the payload's
/// `subou_id`: the `subou` object (ESubOUMismatch), its vault
/// (ESubOUVaultMismatch), the loaned control (`controller::privileged_submit`
/// checks it is `subou`'s registered control) and the FreezeAdminCap
/// (EFreezeCapMismatch). The FreezeAdminCap is extracted with VAULT_EXTRACT,
/// which no borrow scope or borrow IDs limit, so without that last check a
/// SpinOutSubOU pinned to one SubOUControl could hand another SubOU's
/// FreezeAdminCap to the one it spins out.
public fun execute_spin_out_subou(
    vault: &mut CapabilityVault,
    subou_vault: &mut CapabilityVault,
    subou: &mut OU,
    ticket: ExecutionTicket<SpinOutSubOU>,
    ctx: &mut TxContext,
) {
    vault.check_version_mut();
    subou_vault.check_version_mut();
    subou.check_version_mut();
    ticket.check_ticket_version();
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOUMismatch);

    let payload = ticket.ticket_payload();
    assert!(subou.id() == payload.subou_id(), ESubOUMismatch);
    assert!(subou_vault.ou_id() == payload.subou_id(), ESubOUVaultMismatch);

    let req = ticket.ticket_request(spin_out_subou::permit());

    let (control, loan) = vault.loan_cap<SubOUControl, SpinOutSubOU>(
        payload.control_cap_id(),
        req,
    );

    let subou_req = controller::privileged_submit(
        &control,
        subou,
        b"SpinOutSubOU".to_ascii_string(),
        option::some(std::string::utf8(b"Controller-initiated spin-out")),
        spin_out_subou::new(
            payload.subou_id(),
            payload.control_cap_id(),
            payload.freeze_admin_cap_id(),
            *payload.spawn_ou_config(),
            *payload.spin_out_subou_config(),
            *payload.create_subou_config(),
        ),
        ctx,
    );

    subou.clear_controller(&subou_req);
    subou.enable_proposal_type<SpawnOU, SpinOutSubOU>(
        b"SpawnOU".to_ascii_string(),
        *payload.spawn_ou_config(),
        &subou_req,
    );
    subou.enable_proposal_type<SpinOutSubOU, SpinOutSubOU>(
        b"SpinOutSubOU".to_ascii_string(),
        *payload.spin_out_subou_config(),
        &subou_req,
    );
    subou.enable_proposal_type<CreateSubOU, SpinOutSubOU>(
        b"CreateSubOU".to_ascii_string(),
        *payload.create_subou_config(),
        &subou_req,
    );

    controller::privileged_consume(subou_req, &control);
    vault.return_cap(control, loan);

    let freeze_cap = vault.extract_cap<emergency::FreezeAdminCap, SpinOutSubOU>(
        payload.freeze_admin_cap_id(),
        req,
    );
    assert!(freeze_cap.admin_cap_ou_id() == payload.subou_id(), EFreezeCapMismatch);
    subou_vault.receive_cap(freeze_cap, req);

    vault.destroy_subou_control(payload.control_cap_id(), req);

    event::emit(SubOUSpunOut {
        controller_ou_id: vault.ou_id(),
        subou_id: payload.subou_id(),
    });

    ticket.discharge(spin_out_subou::permit());
}

// === TransferAssets ===
//
// PTB flow:
//   1. ticket_from_vote(...) → ExecutionTicket<TransferAssets>
//   2. begin_transfer_assets(...) → AssetTransfer
//   3. transfer_coin<T>(...) once per payload coin type (moves the full balance)
//   4. transfer_cap<T>(...) once per payload cap ID
//   5. finish_transfer_assets(transfer)

/// Validate a TransferAssets ticket against the source vaults and start the
/// transfer. Emits AssetsTransferInitiated.
public fun begin_transfer_assets(
    source_treasury: &TreasuryVault,
    source_cap_vault: &CapabilityVault,
    ticket: ExecutionTicket<TransferAssets>,
): AssetTransfer {
    source_treasury.check_version();
    source_cap_vault.check_version();
    ticket.check_ticket_version();
    let ou_id = ticket.ticket_ou_id();
    let payload = ticket.ticket_payload();

    assert!(source_treasury.ou_id() == ou_id, EVaultOUMismatch);
    assert!(source_cap_vault.ou_id() == ou_id, EVaultOUMismatch);
    assert!(
        payload.coin_types().length() + payload.cap_ids().length() <= MAX_TRANSFER_ASSETS,
        EAssetLimitExceeded,
    );

    event::emit(AssetsTransferInitiated {
        ou_id,
        target_ou_id: payload.target_ou_id(),
        coin_count: payload.coin_types().length(),
        cap_count: payload.cap_ids().length(),
    });

    let coins_left = *payload.coin_types();
    let caps_left = *payload.cap_ids();
    AssetTransfer {
        ticket,
        source_treasury_id: object::id(source_treasury),
        source_vault_id: object::id(source_cap_vault),
        coins_left,
        caps_left,
    }
}

/// Move the full balance of coin type `T` from the source treasury to the
/// payload's target treasury. `T` must be listed in the payload and not yet moved.
public fun transfer_coin<T>(
    self: &mut AssetTransfer,
    source: &mut TreasuryVault,
    target: &mut TreasuryVault,
    ctx: &mut TxContext,
) {
    self.ticket.check_ticket_version();
    source.check_version_mut();
    target.check_version_mut();
    assert!(object::id(source) == self.source_treasury_id, ESourceMismatch);
    let payload = self.ticket.ticket_payload();
    assert!(object::id(target) == payload.target_treasury_id(), ETargetTreasuryMismatch);
    assert!(target.ou_id() == payload.target_ou_id(), ETargetOUMismatch);

    let (found, i) = self.coins_left.index_of(&type_name::with_original_ids<T>());
    assert!(found, EAssetNotListed);
    self.coins_left.swap_remove(i);

    let amount = source.balance<T>();
    if (amount > 0) {
        let req = self.ticket.ticket_request(transfer_assets::permit());
        let coin = source.withdraw<T, TransferAssets>(amount, req, ctx);
        target.deposit(coin, ctx);
    };
}

/// Move capability `cap_id` from the source vault to the payload's target
/// vault. `cap_id` must be listed in the payload and not yet moved.
public fun transfer_cap<T: key + store>(
    self: &mut AssetTransfer,
    source: &mut CapabilityVault,
    target: &mut CapabilityVault,
    cap_id: ID,
) {
    self.ticket.check_ticket_version();
    source.check_version_mut();
    target.check_version_mut();
    assert!(object::id(source) == self.source_vault_id, ESourceMismatch);
    let payload = self.ticket.ticket_payload();
    assert!(object::id(target) == payload.target_vault_id(), ETargetVaultMismatch);
    assert!(target.ou_id() == payload.target_ou_id(), ETargetOUMismatch);

    let (found, i) = self.caps_left.index_of(&cap_id);
    assert!(found, EAssetNotListed);
    self.caps_left.swap_remove(i);

    let req = self.ticket.ticket_request(transfer_assets::permit());
    let cap: T = source.extract_cap(cap_id, req);
    target.receive_cap(cap, req);
}

/// Close the transfer. Aborts with EAssetsRemaining unless every listed coin
/// type and cap has been moved.
public fun finish_transfer_assets(self: AssetTransfer) {
    self.ticket.check_ticket_version();
    let AssetTransfer { ticket, source_treasury_id: _, source_vault_id: _, coins_left, caps_left } =
        self;
    assert!(coins_left.is_empty() && caps_left.is_empty(), EAssetsRemaining);
    ticket.discharge(transfer_assets::permit());
}

// === Package Functions ===

/// Emit the events a CreateConfiguredSubOU vote emits for a new SubOU
/// (SubOUCreated, then SubOUConfigured naming the types `overrides` set),
/// for the constructors that make a controlled SubOU without a vote: `org`'s
/// builder and fixed shapes, and `tribe::create_wired_subou`. Indexers then
/// see every SubOU's link to its controller the same way, however it was made.
public(package) fun emit_configured_subou_events(
    controller_ou_id: ID,
    subou_id: ID,
    control_cap_id: ID,
    overrides: &vector<ProposalTypeInit>,
) {
    event::emit(SubOUCreated { controller_ou_id, subou_id, control_cap_id });
    let type_names = overrides.map_ref!(|o| o.init_type_name().into_string());
    event::emit(SubOUConfigured { controller_ou_id, subou_id, type_names });
}

// === Internal ===

/// Body shared by CreateSubOU and CreateConfiguredSubOU: create the Board
/// SubOU (inheriting the higher of the vault's and the ticket's version
/// floor), mint its SubOUControl into `vault`, store its FreezeAdminCap there
/// and share it. `req` carries VAULT_STORE + VAULT_EXTRACT (the fixed bits of
/// both types). Returns the SubOU's ID.
fun create_controlled_subou<P>(
    vault: &mut CapabilityVault,
    board: vector<address>,
    name: String,
    metadata_uri: String,
    overrides: vector<ProposalTypeInit>,
    ticket_floor: u64,
    req: &ExecutionRequest<P>,
    ctx: &mut TxContext,
): ID {
    let gov_init = governance::init_board(board);

    // The SubOU inherits its parent's version floor.
    let vault_floor = vault.min_version();
    let parent_floor = if (vault_floor > ticket_floor) vault_floor else ticket_floor;
    let (subou, freeze_admin_cap) = ou::create_subou_configured_with_floor(
        &gov_init,
        name,
        metadata_uri,
        overrides,
        parent_floor,
        ctx,
    );

    let subou_id = object::id(&subou);
    let control_cap_id = vault.create_subou_control(subou_id, req, ctx);
    vault.store_cap(freeze_admin_cap, req);
    ou::share_subou(subou, control_cap_id);

    event::emit(SubOUCreated {
        controller_ou_id: vault.ou_id(),
        subou_id,
        control_cap_id,
    });

    subou_id
}

// === Test Helpers ===

#[test_only]
public fun new_subou_created_for_testing(
    controller_ou_id: ID,
    subou_id: ID,
    control_cap_id: ID,
): SubOUCreated {
    SubOUCreated { controller_ou_id, subou_id, control_cap_id }
}

#[test_only]
public fun new_subou_configured_for_testing(
    controller_ou_id: ID,
    subou_id: ID,
    type_names: vector<std::ascii::String>,
): SubOUConfigured {
    SubOUConfigured { controller_ou_id, subou_id, type_names }
}

#[test_only]
/// The new SubOU's ID, from the SubOUCreated event of the current transaction.
public fun last_created_subou_id_for_testing(): ID {
    let events = sui::event::events_by_type<SubOUCreated>();
    events[events.length() - 1].subou_id
}

#[test_only]
/// Return `self` with its ticket's request stamped with `min_version`, e.g.
/// `version::retired_floor_for_testing()`.
public fun asset_transfer_with_min_version_for_testing(
    self: AssetTransfer,
    min_version: u64,
): AssetTransfer {
    let AssetTransfer { ticket, source_treasury_id, source_vault_id, coins_left, caps_left } = self;
    AssetTransfer {
        ticket: ticket.ticket_with_min_version_for_testing(min_version),
        source_treasury_id,
        source_vault_id,
        coins_left,
        caps_left,
    }
}
