module armature::tribe;

use armature::capability_vault;
use armature::emergency;
use armature::governance;
use armature::lifecycle_ops;
use armature::org;
use armature::ou::{Self, ProposalTypeInit};
use armature::permissions;
use armature::proposal::ExecutionRequest;
use std::string::String;

// === Public Functions ===

/// Create a SubOU with the given board, wire its SubOUControl into `parent_vault`,
/// share all companion objects, and transfer the FreezeAdminCap to `freeze_admin`.
///
/// `config_overrides` is applied after the default SubOU proposal-type slots are seeded:
/// existing types have their config replaced; non-blocked types not yet enabled are
/// inserted and enabled. Build entries with `ou::new_type_init<T>(display_key, config)`.
/// Passing an empty vector produces the standard SubOU defaults.
///
/// Requires an `ExecutionRequest` from the parent OU's governance carrying
/// VAULT_STORE and VAULT_EXTRACT, the bits CreateSubOU and CreateConfiguredSubOU
/// hold: it mints a SubOUControl into `parent_vault`. Use `proposal::ticket_request` to obtain
/// the request from a `board_voting::submit_vote_execute` or standard two-PTB
/// execution ticket.
///
/// Emits SubOUCreated and SubOUConfigured, as a CreateConfiguredSubOU vote
/// would. Returns the new SubOU's ID.
public fun create_wired_subou<P>(
    board: vector<address>,
    name: String,
    metadata_uri: String,
    freeze_admin: address,
    parent_vault: &mut capability_vault::CapabilityVault,
    req: &ExecutionRequest<P>,
    config_overrides: vector<ProposalTypeInit>,
    ctx: &mut TxContext,
): ID {
    parent_vault.check_version_mut();
    req.check_request_version();
    req.assert_permitted(permissions::vault_store() | permissions::vault_extract());
    let gov = governance::init_board(board);
    // The SubOU inherits its parent's version floor.
    let vault_floor = parent_vault.min_version();
    let req_floor = req.req_min_version();
    let parent_floor = if (vault_floor > req_floor) vault_floor else req_floor;
    let (subou, freeze_cap) = ou::create_subou_configured_with_floor(
        &gov,
        name,
        metadata_uri,
        config_overrides,
        parent_floor,
        ctx,
    );
    let subou_id = object::id(&subou);

    let ctrl = capability_vault::new_subou_control(subou_id, ctx);
    let ctrl_id = object::id(&ctrl);
    capability_vault::store_cap(parent_vault, ctrl, req);

    ou::share_subou(subou, ctrl_id);
    emergency::transfer_admin_cap(freeze_cap, freeze_admin);
    lifecycle_ops::emit_configured_subou_events(
        parent_vault.ou_id(),
        subou_id,
        ctrl_id,
        &config_overrides,
    );

    subou_id
}

/// Create a parent Tribe OU with an Officers SubOU and a Members SubOU.
/// All three OUs use Board governance seeded from the provided address arrays.
/// All companion objects are created and shared internally.
/// The tribe's FreezeAdminCap is transferred to the transaction sender.
/// Officer and member FreezeAdminCaps are transferred to the provided addresses.
///
/// Control hierarchy:
/// Tribe OU CapabilityVault       → SubOUControl for Officers SubOU
/// Officers SubOU CapabilityVault → SubOUControl for Members SubOU
///
/// A wrapper over `org::create_org_configured` with a Board top OU and no
/// overrides. Use `org` directly for a staked top OU.
///
/// Returns (tribe_ou_id, officer_ou_id, member_ou_id).
public fun create_tribe(
    tribe_board: vector<address>,
    officers: vector<address>,
    members: vector<address>,
    tribe_name: String,
    officer_name: String,
    member_name: String,
    tribe_metadata_uri: String,
    officer_metadata_uri: String,
    member_metadata_uri: String,
    officer_freeze_admin: address,
    member_freeze_admin: address,
    ctx: &mut TxContext,
): (ID, ID, ID) {
    create_tribe_configured(
        tribe_board,
        officers,
        members,
        tribe_name,
        officer_name,
        member_name,
        tribe_metadata_uri,
        officer_metadata_uri,
        member_metadata_uri,
        officer_freeze_admin,
        member_freeze_admin,
        vector[],
        vector[],
        vector[],
        ctx,
    )
}

/// Like `create_tribe` but accepts per-OU proposal-type overrides applied at
/// construction time, before any OU is shared. Each override is a `ProposalTypeInit`
/// built with `ou::new_type_init<T>(display_key, config)`. For each entry:
/// - If the type is already enabled by default, its config is replaced. The
/// override's display key must match the default key (EDisplayKeyMismatch).
/// - If the type is not yet enabled, it is inserted and enabled.
/// - If the type is blocked (hierarchy-altering or bypass-meta), the call aborts.
///
/// A wrapper over `org::create_org_configured` with a Board top OU.
///
/// Returns (tribe_ou_id, officer_ou_id, member_ou_id).
public fun create_tribe_configured(
    tribe_board: vector<address>,
    officers: vector<address>,
    members: vector<address>,
    tribe_name: String,
    officer_name: String,
    member_name: String,
    tribe_metadata_uri: String,
    officer_metadata_uri: String,
    member_metadata_uri: String,
    officer_freeze_admin: address,
    member_freeze_admin: address,
    tribe_config_overrides: vector<ProposalTypeInit>,
    officer_config_overrides: vector<ProposalTypeInit>,
    member_config_overrides: vector<ProposalTypeInit>,
    ctx: &mut TxContext,
): (ID, ID, ID) {
    org::create_org_configured(
        &governance::init_board(tribe_board),
        officers,
        members,
        tribe_name,
        officer_name,
        member_name,
        tribe_metadata_uri,
        officer_metadata_uri,
        member_metadata_uri,
        officer_freeze_admin,
        member_freeze_admin,
        tribe_config_overrides,
        officer_config_overrides,
        member_config_overrides,
        ctx,
    )
}
