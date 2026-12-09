/// Public constructors for an organisation: one top-level OU, optionally with
/// an Officers SubOU and a Members SubOU wired under it, and `OrgBuilder`, which
/// builds any tree of SubOUs under a top OU in one transaction.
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
use armature::lifecycle_ops;
use armature::ou::{Self, OU, ProposalTypeInit};
use armature::version;
use std::string::String;

// === Errors ===

/// No OU with this ID is in the builder.
const EUnknownOU: u64 = 0;
/// `pin_to_subous` named an OU that is not a direct SubOU of the OU being pinned.
const ENotDirectSubOU: u64 = 1;
/// `pin_to_subous` with no SubOUs.
const ENoSubOUs: u64 = 2;

// === Structs ===

/// An organisation under construction: a top OU and any tree of Board SubOUs
/// under it, none of them shared yet. A PTB makes one with `begin`, adds
/// SubOUs with `add_subou` (under the top OU or under any SubOU already
/// added, so peers and nesting to any depth are both possible), adjusts type
/// slots with `disable_type` and `pin_to_subous`, and shares everything with
/// `finish`. It has no abilities, so a transaction that does not finish it
/// aborts, and nothing is ever left half-built.
public struct OrgBuilder {
    /// The top OU is `nodes[0]`; every other node's parent comes before it.
    nodes: vector<Node>,
}

/// One OU in an `OrgBuilder`, with its CapabilityVault, both unshared.
public struct Node {
    ou: OU,
    vault: capability_vault::CapabilityVault,
    /// Index of the parent node in `nodes`; none for the top OU.
    parent: Option<u64>,
    /// The ID of this OU's SubOUControl, held in its parent's vault; none for
    /// the top OU.
    control_id: Option<ID>,
}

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

// === Builder ===

/// Start an organisation: create its top OU, governed by `gov` (Board or
/// Staked), with `overrides` applied over the default type slots under the
/// same checks a vote would face. The top OU's FreezeAdminCap goes to
/// `freeze_admin`. Returns the builder and the top OU's ID; a staked top OU
/// takes that ID as its staking scope (call `staking::init_scope` for it in
/// the same PTB).
public fun begin(
    gov: &GovernanceTypeInit,
    name: String,
    metadata_uri: String,
    overrides: vector<ProposalTypeInit>,
    freeze_admin: address,
    ctx: &mut TxContext,
): (OrgBuilder, ID) {
    let (top, freeze_cap, vault) = ou::create_unshared(
        gov,
        name,
        metadata_uri,
        false,
        overrides,
        version::min_supported(),
        ctx,
    );
    let top_id = object::id(&top);
    emergency::transfer_admin_cap(freeze_cap, freeze_admin);
    let node = Node { ou: top, vault, parent: option::none(), control_id: option::none() };
    (OrgBuilder { nodes: vector[node] }, top_id)
}

/// Add a Board SubOU under `parent_id`, which is the top OU or any SubOU
/// already in the builder. The SubOU gets `board` as its members and
/// `overrides` over the SubOU default slots, under the SubOU construction
/// checks (EBlockedProposalType, the config floors), and inherits its
/// parent's version floor. Its SubOUControl goes into the parent's vault, so
/// the parent controls it exactly as a CreateConfiguredSubOU proposal would
/// have made it, and it emits the same SubOUCreated and SubOUConfigured
/// events. Its FreezeAdminCap goes to the `freeze_admin` address, or, when
/// that is none, into the parent's vault, as a vote would store it. Only a
/// SubOU whose cap is in its parent's vault can later be spun out
/// (SpinOutSubOU takes the cap from there). Returns the SubOU's ID. Aborts
/// with EUnknownOU if `parent_id` is not in the builder.
public fun add_subou(
    builder: &mut OrgBuilder,
    parent_id: ID,
    board: vector<address>,
    name: String,
    metadata_uri: String,
    overrides: vector<ProposalTypeInit>,
    freeze_admin: Option<address>,
    ctx: &mut TxContext,
): ID {
    let parent = index_of(builder, parent_id);
    let floor = builder.nodes[parent].vault.min_version();
    let (subou, freeze_cap, vault) = ou::create_unshared(
        &governance::init_board(board),
        name,
        metadata_uri,
        true,
        overrides,
        floor,
        ctx,
    );
    let subou_id = object::id(&subou);

    let ctrl = capability_vault::new_subou_control(subou_id, ctx);
    let control_id = object::id(&ctrl);
    capability_vault::store_cap_init(&mut builder.nodes[parent].vault, ctrl);
    if (freeze_admin.is_some()) {
        emergency::transfer_admin_cap(freeze_cap, freeze_admin.destroy_some());
    } else {
        capability_vault::store_cap_init(&mut builder.nodes[parent].vault, freeze_cap);
    };
    lifecycle_ops::emit_configured_subou_events(parent_id, subou_id, control_id, &overrides);

    builder
        .nodes
        .push_back(Node {
            ou: subou,
            vault,
            parent: option::some(parent),
            control_id: option::some(control_id),
        });
    subou_id
}

/// Disable proposal type `T` on the builder's OU `ou_id`, as a
/// DisableProposalType vote would straight after creation: use it to start an
/// OU without a default type it should not have. The core undisableable
/// types cannot be disabled (`ou::EUndisableableType`), and `T` must be
/// enabled (`ou::ETypeNotEnabled`). EnableProposalType can turn it back on
/// later.
public fun disable_type<T>(builder: &mut OrgBuilder, ou_id: ID) {
    let i = index_of(builder, ou_id);
    builder.nodes[i].ou.disable_type_at_construction(ou::type_name_of<T>());
}

/// Pin proposal type `T` on the builder's OU `ou_id` to the SubOUs
/// `subou_ids`: set its `borrow_ids` to their SubOUControls, so a request of
/// `T` from that OU may borrow or loan only those controls, not the controls
/// of its other SubOUs. Each SubOU must be a direct SubOU of `ou_id`
/// (ENotDirectSubOU) and the list must not be empty (ENoSubOUs). `T` must be
/// enabled on the OU with SubOUControl in its borrow scope
/// (`ou::ENoSubOUControlScope`). Replaces any borrow IDs `T` had.
///
/// The pin limits borrowing and loans only. `extract_cap` ignores borrow IDs,
/// so a `T` that also holds VAULT_EXTRACT can still take any control out of
/// the vault. Borrow IDs apply to every cap type in `T`'s scope, so a `T`
/// whose scope also holds other caps can no longer borrow them.
public fun pin_to_subous<T>(builder: &mut OrgBuilder, ou_id: ID, subou_ids: vector<ID>) {
    assert!(!subou_ids.is_empty(), ENoSubOUs);
    let i = index_of(builder, ou_id);
    let control_ids = subou_ids.map!(|subou_id| {
        let node = &builder.nodes[index_of(builder, subou_id)];
        assert!(node.parent == option::some(i), ENotDirectSubOU);
        *node.control_id.borrow()
    });
    builder.nodes[i].ou.pin_subou_controls_at_construction(ou::type_name_of<T>(), control_ids);
}

/// The top OU's ID.
public fun top_id(builder: &OrgBuilder): ID { object::id(&builder.nodes[0].ou) }

/// Share every OU and CapabilityVault in the builder: the top OU as a root
/// OU, each SubOU bound to its SubOUControl in its parent's vault. Returns
/// the top OU's ID.
public fun finish(builder: OrgBuilder): ID {
    let top_id = builder.top_id();
    let OrgBuilder { mut nodes } = builder;
    while (!nodes.is_empty()) {
        let Node { ou, vault, parent: _, control_id } = nodes.pop_back();
        capability_vault::share(vault);
        if (control_id.is_some()) ou::share_subou(ou, control_id.destroy_some())
        else ou::share_root(ou);
    };
    nodes.destroy_empty();
    top_id
}

fun index_of(builder: &OrgBuilder, ou_id: ID): u64 {
    let mut i = 0;
    while (i < builder.nodes.length()) {
        if (object::id(&builder.nodes[i].ou) == ou_id) return i;
        i = i + 1;
    };
    abort EUnknownOU
}

// === Fixed Shapes ===

/// Create a top OU governed by `top_gov` with a Board Officers SubOU and a
/// Board Members SubOU, and share everything.
///
/// Control hierarchy:
/// Top OU CapabilityVault         → SubOUControl for Officers SubOU
/// Officers SubOU CapabilityVault → SubOUControl for Members SubOU
///
/// The top OU's FreezeAdminCap goes to the transaction sender; the SubOUs'
/// caps go to `officer_freeze_admin` and `member_freeze_admin`. Each SubOU
/// emits SubOUCreated and SubOUConfigured, as a CreateConfiguredSubOU vote
/// would.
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

    lifecycle_ops::emit_configured_subou_events(
        top_ou_id,
        officer_ou_id,
        officer_ctrl_id,
        &officer_overrides,
    );
    lifecycle_ops::emit_configured_subou_events(
        officer_ou_id,
        member_ou_id,
        member_ctrl_id,
        &member_overrides,
    );

    (top_ou_id, officer_ou_id, member_ou_id)
}
