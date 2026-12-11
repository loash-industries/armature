/// `lifecycle_ops::execute_spin_out_subou` ties everything it touches to the
/// payload's `subou_id`: the SubOU object, its vault, the loaned control and
/// the extracted FreezeAdminCap. The fixture is a parent OU with two SubOUs, so
/// a payload can mix one SubOU's IDs with the other's.
#[test_only]
module armature::spin_out_binding_tests;

use armature::board_voting;
use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::create_subou;
use armature::emergency::{EmergencyFreeze, FreezeAdminCap};
use armature::governance;
use armature::lifecycle_ops;
use armature::ou::{Self, OU};
use armature::proposal::{Self, ProposalConfig};
use armature::spin_out_subou::{Self, SpinOutSubOU};
use std::string;
use std::type_name;
use sui::clock;
use sui::test_scenario::{Self as ts, Scenario};

const CREATOR: address = @0xA;

public struct Probe has drop, store {}

/// One SubOU of the parent: its ID, its SubOUControl (in the parent's vault)
/// and its FreezeAdminCap (also in the parent's vault).
public struct Child has copy, drop {
    subou_id: ID,
    control: ID,
    freeze_cap: ID,
}

/// SpawnOU, SpinOutSubOU and CreateSubOU hold high-impact bits: 80% floor.
fun config(): ProposalConfig { proposal::new_config(5_000, 8_000, 0, 604_800_000, 0, 0) }

/// The ID in `after` that is not in `before`.
fun new_id(after: &vector<ID>, before: &vector<ID>): ID {
    let mut i = 0;
    while (i < after.length()) {
        if (!before.contains(&after[i])) return after[i];
        i = i + 1;
    };
    abort 0
}

/// The SubOU that `control_id` (in `vault`) controls.
fun subou_of(vault: &mut CapabilityVault, control_id: ID): ID {
    let req = proposal::new_execution_request_for_testing<Probe>(
        vault.ou_id(),
        object::id_from_address(@0xBEEF),
    ).with_borrow_scope_for_testing(vector[type_name::with_defining_ids<SubOUControl>()]);
    let (ctrl, loan) = vault.loan_cap<SubOUControl, Probe>(control_id, &req);
    let subou = ctrl.subou_id();
    vault.return_cap(ctrl, loan);
    proposal::consume(req);
    subou
}

/// Create a SubOU under `parent_id` through the CreateSubOU handler.
fun add_child(sc: &mut Scenario, parent_id: ID): Child {
    sc.next_tx(CREATOR);
    let parent = sc.take_shared_by_id<OU>(parent_id);
    let mut vault = sc.take_shared_by_id<CapabilityVault>(parent.capability_vault_id());
    let controls_before = vault.ids_for_type<SubOUControl>();
    let caps_before = vault.ids_for_type<FreezeAdminCap>();
    let ticket = proposal::new_standalone_ticket_for_testing(
        parent_id,
        object::id_from_address(@0x1),
        create_subou::new(string::utf8(b"Child"), vector[CREATOR], string::utf8(b"")),
        0,
        0,
    );
    lifecycle_ops::execute_create_subou(&mut vault, ticket, sc.ctx());
    let control = new_id(&vault.ids_for_type<SubOUControl>(), &controls_before);
    let freeze_cap = new_id(&vault.ids_for_type<FreezeAdminCap>(), &caps_before);
    let subou_id = subou_of(&mut vault, control);
    ts::return_shared(vault);
    ts::return_shared(parent);
    Child { subou_id, control, freeze_cap }
}

/// A parent OU (board [CREATOR], SpinOutSubOU enabled) with two SubOUs.
fun setup(sc: &mut Scenario): (ID, Child, Child) {
    sc.next_tx(CREATOR);
    let parent_id = ou::create(
        &governance::init_board(vector[CREATOR]),
        string::utf8(b"Parent"),
        string::utf8(b""),
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    {
        let mut parent = sc.take_shared_by_id<OU>(parent_id);
        parent.test_enable_type<SpinOutSubOU>(b"SpinOutSubOU".to_ascii_string(), config());
        ts::return_shared(parent);
    };
    let first = add_child(sc, parent_id);
    let second = add_child(sc, parent_id);
    (parent_id, first, second)
}

/// Pass SpinOutSubOU `payload` on the parent in one PTB and execute it on the
/// SubOU object `subou_obj`, with the vault of the payload's `subou_id`.
/// Returns whether the payload's FreezeAdminCap ended up in that vault.
fun spin_out(sc: &mut Scenario, parent_id: ID, payload: Child, subou_obj: ID): bool {
    spin_out_with(sc, parent_id, payload, subou_obj, config())
}

/// `spin_out` with `type_config` as the SpawnOU, SpinOutSubOU and CreateSubOU
/// configs the payload hands the spun-out SubOU.
fun spin_out_with(
    sc: &mut Scenario,
    parent_id: ID,
    payload: Child,
    subou_obj: ID,
    type_config: ProposalConfig,
): bool {
    sc.next_tx(CREATOR);
    let clock = clock::create_for_testing(sc.ctx());
    let mut parent = sc.take_shared_by_id<OU>(parent_id);
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(parent.emergency_freeze_id());
    let mut vault = sc.take_shared_by_id<CapabilityVault>(parent.capability_vault_id());
    let mut subou = sc.take_shared_by_id<OU>(subou_obj);
    // The vault of the SubOU the payload names (a shared object can be taken
    // only once per transaction, so read it off `subou` when they match).
    let named_vault_id = if (payload.subou_id == subou_obj) subou.capability_vault_id()
    else {
        let named = sc.take_shared_by_id<OU>(payload.subou_id);
        let id = named.capability_vault_id();
        ts::return_shared(named);
        id
    };
    let mut subou_vault = sc.take_shared_by_id<CapabilityVault>(named_vault_id);

    let ticket = board_voting::submit_vote_execute<SpinOutSubOU>(
        &mut parent,
        option::none(),
        spin_out_subou::new(
            payload.subou_id,
            payload.control,
            payload.freeze_cap,
            type_config,
            type_config,
            type_config,
        ),
        &freeze,
        &clock,
        sc.ctx(),
    );
    lifecycle_ops::execute_spin_out_subou(
        &mut vault,
        &mut subou_vault,
        &mut subou,
        ticket,
        sc.ctx(),
    );
    assert!(subou.controller_cap_id().is_none());
    let landed = subou_vault.contains(payload.freeze_cap) && !vault.contains(payload.freeze_cap);

    ts::return_shared(subou);
    ts::return_shared(subou_vault);
    ts::return_shared(vault);
    ts::return_shared(freeze);
    ts::return_shared(parent);
    clock.destroy_for_testing();
    landed
}

#[test]
fun spin_out_moves_the_subou_own_freeze_cap() {
    let mut sc = ts::begin(CREATOR);
    let (parent_id, first, _second) = setup(&mut sc);
    assert!(spin_out(&mut sc, parent_id, first, first.subou_id));
    sc.end();
}

#[test, expected_failure(abort_code = lifecycle_ops::EFreezeCapMismatch)]
/// A payload naming the first SubOU and its control cannot move the second
/// SubOU's FreezeAdminCap into the first. That would let the now-independent
/// first SubOU freeze the second one's proposal types.
fun spin_out_cannot_take_another_subou_freeze_cap() {
    let mut sc = ts::begin(CREATOR);
    let (parent_id, first, second) = setup(&mut sc);
    let crafted = Child {
        subou_id: first.subou_id,
        control: first.control,
        freeze_cap: second.freeze_cap,
    };
    spin_out(&mut sc, parent_id, crafted, first.subou_id);
    abort 0
}

#[test, expected_failure(abort_code = ou::EComposableCooldownConflict)]
/// The handler writes the payload's three configs onto the spun-out SubOU
/// through `ou::enable_proposal_type`, which holds the composability rule like
/// every other writer: a composable config with a cooldown is refused.
fun spin_out_refuses_a_composable_config_with_cooldown() {
    let mut sc = ts::begin(CREATOR);
    let (parent_id, first, _second) = setup(&mut sc);
    let type_config = proposal::new_config(
        5_000,
        8_000,
        0,
        604_800_000,
        0,
        86_400_000,
    ).with_composable_allowed(true);
    spin_out_with(&mut sc, parent_id, first, first.subou_id, type_config);
    abort 0
}

#[test, expected_failure(abort_code = lifecycle_ops::ESubOUMismatch)]
/// The SubOU object must be the payload's `subou_id`. Otherwise the first
/// SubOU's control spins out the first SubOU while the payload, vault and
/// FreezeAdminCap name the second, which receives its own FreezeAdminCap
/// while still a SubOU.
fun spin_out_subou_object_must_match_payload() {
    let mut sc = ts::begin(CREATOR);
    let (parent_id, first, second) = setup(&mut sc);
    let crafted = Child {
        subou_id: second.subou_id,
        control: first.control,
        freeze_cap: second.freeze_cap,
    };
    spin_out(&mut sc, parent_id, crafted, first.subou_id);
    abort 0
}
