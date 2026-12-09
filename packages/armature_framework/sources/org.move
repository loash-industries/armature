/// Public constructors for an organisation: one top-level OU, optionally with
/// an Officers SubOU and a Members SubOU wired under it, or with any number of
/// SubOUs it controls directly.
///
/// The top OU's governance is whatever `GovernanceTypeInit` the caller passes:
/// Board (`governance::init_board`) or Staked (`governance::init_staked<T>`).
/// SubOUs are always Board. A staked top OU takes its own ID as its staking
/// scope; only a SpawnOU successor can inherit an existing scope.
///
/// Construction-time overrides go through the same checks a vote would face:
/// the type must fit the governance model and meet its floors, including the
/// staked type-admin rule and the staked expiry cap.
///
/// `tribe::create_tribe` and `tribe::create_tribe_configured` are wrappers
/// over `create_org_configured` with a Board top OU.
module armature::org;

use armature::capability_vault;
use armature::emergency;
use armature::governance::{Self, GovernanceTypeInit};
use armature::ou::{Self, CreateConfiguredSubOU, ProposalTypeInit};
use armature::version;
use std::string::String;

// === Public Functions ===

/// Create a single OU with `overrides` applied over its default proposal-type
/// slots, and share it with all its companion objects. The FreezeAdminCap goes
/// to the transaction sender. Returns the OU's ID.
public fun create_configured(
    gov: &GovernanceTypeInit,
    name: String,
    metadata_uri: String,
    overrides: vector<ProposalTypeInit>,
    ctx: &mut TxContext,
): ID {
    let (ou_id, vault) = ou::create_returning_vault_configured(
        gov,
        name,
        metadata_uri,
        overrides,
        version::min_supported(),
        ctx,
    );
    capability_vault::share(vault);
    ou_id
}

/// Create a top OU governed by `gov` and, for each entry of `subous`, a Board
/// SubOU the top OU controls directly, and share everything.
///
/// Each SubOU is the one a passed CreateConfiguredSubOU proposal with that
/// payload would make: its board, name, metadata and overrides come from the
/// payload, its overrides pass the SubOU construction checks
/// (`EBlockedProposalType`, the config floors), and its SubOUControl goes into
/// the top OU's vault. Here no proposal is needed, so this is how a staked top
/// OU gets SubOUs without a vote, and how a Board top OU gets them in the same
/// transaction that creates it.
///
/// The top OU's FreezeAdminCap goes to the transaction sender (as in
/// `create_configured`); every SubOU's FreezeAdminCap goes to
/// `subou_freeze_admin`. A CreateConfiguredSubOU proposal instead keeps the
/// SubOU's cap in the parent's vault; here an address holds it, so an
/// emergency freeze on a SubOU does not wait for the top OU's vote.
///
/// Returns the top OU's ID and the SubOUs' IDs, in `subous` order.
public fun create_configured_with_subous(
    gov: &GovernanceTypeInit,
    name: String,
    metadata_uri: String,
    overrides: vector<ProposalTypeInit>,
    subous: vector<CreateConfiguredSubOU>,
    subou_freeze_admin: address,
    ctx: &mut TxContext,
): (ID, vector<ID>) {
    // Create the top OU; vault returned un-shared so we can wire the controls.
    let (top_ou_id, mut top_vault) = ou::create_returning_vault_configured(
        gov,
        name,
        metadata_uri,
        overrides,
        version::min_supported(),
        ctx,
    );

    let mut subou_ids = vector[];
    subous.do!(|spec| {
        let (subou, freeze_cap) = ou::create_subou_configured(
            &governance::init_board(*spec.ccs_initial_board()),
            *spec.ccs_name(),
            *spec.ccs_metadata_uri(),
            *spec.ccs_overrides(),
            ctx,
        );
        let subou_id = object::id(&subou);

        // Top OU controls the SubOU.
        let ctrl = capability_vault::new_subou_control(subou_id, ctx);
        let ctrl_id = object::id(&ctrl);
        capability_vault::store_cap_init(&mut top_vault, ctrl);
        ou::share_subou(subou, ctrl_id);

        emergency::transfer_admin_cap(freeze_cap, subou_freeze_admin);
        subou_ids.push_back(subou_id);
    });

    capability_vault::share(top_vault);
    (top_ou_id, subou_ids)
}

/// Create a top OU governed by `top_gov` with a Board Officers SubOU and a
/// Board Members SubOU, and share everything.
///
/// Control hierarchy:
/// Top OU CapabilityVault         → SubOUControl for Officers SubOU
/// Officers SubOU CapabilityVault → SubOUControl for Members SubOU
///
/// The top OU's FreezeAdminCap goes to the transaction sender; the SubOUs'
/// caps go to `officer_freeze_admin` and `member_freeze_admin`.
///
/// Returns (top_ou_id, officer_ou_id, member_ou_id).
public fun create_org_configured(
    top_gov: &GovernanceTypeInit,
    officers: vector<address>,
    members: vector<address>,
    top_name: String,
    officer_name: String,
    member_name: String,
    top_metadata_uri: String,
    officer_metadata_uri: String,
    member_metadata_uri: String,
    officer_freeze_admin: address,
    member_freeze_admin: address,
    top_overrides: vector<ProposalTypeInit>,
    officer_overrides: vector<ProposalTypeInit>,
    member_overrides: vector<ProposalTypeInit>,
    ctx: &mut TxContext,
): (ID, ID, ID) {
    let officer_gov = governance::init_board(officers);
    let member_gov = governance::init_board(members);

    // Create the top OU; vault returned un-shared so we can wire the officer control.
    let (top_ou_id, mut top_vault) = ou::create_returning_vault_configured(
        top_gov,
        top_name,
        top_metadata_uri,
        top_overrides,
        version::min_supported(),
        ctx,
    );

    // Create Officers SubOU; vault also returned un-shared so we can wire the member control.
    let (
        officer_ou,
        officer_freeze_cap,
        mut officer_vault,
    ) = ou::create_subou_returning_vault_configured(
        &officer_gov,
        officer_name,
        officer_metadata_uri,
        officer_overrides,
        version::min_supported(),
        ctx,
    );
    let officer_ou_id = object::id(&officer_ou);

    // Create Members SubOU (vault shared internally; no further wiring needed).
    let (member_ou, member_freeze_cap) = ou::create_subou_configured(
        &member_gov,
        member_name,
        member_metadata_uri,
        member_overrides,
        ctx,
    );
    let member_ou_id = object::id(&member_ou);

    // Top OU controls Officers SubOU.
    let officer_ctrl = capability_vault::new_subou_control(officer_ou_id, ctx);
    let officer_ctrl_id = object::id(&officer_ctrl);
    capability_vault::store_cap_init(&mut top_vault, officer_ctrl);

    // Officers SubOU controls Members SubOU.
    let member_ctrl = capability_vault::new_subou_control(member_ou_id, ctx);
    let member_ctrl_id = object::id(&member_ctrl);
    capability_vault::store_cap_init(&mut officer_vault, member_ctrl);

    // Share vaults (now populated), then share the SubOUs.
    capability_vault::share(top_vault);
    capability_vault::share(officer_vault);
    ou::share_subou(officer_ou, officer_ctrl_id);
    ou::share_subou(member_ou, member_ctrl_id);

    // Transfer SubOU freeze caps to their respective admins.
    emergency::transfer_admin_cap(officer_freeze_cap, officer_freeze_admin);
    emergency::transfer_admin_cap(member_freeze_cap, member_freeze_admin);

    (top_ou_id, officer_ou_id, member_ou_id)
}
