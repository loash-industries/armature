#[test_only]
module armature_proposals::vault_ops_tests;

use armature::board_voting;
use armature::capability_vault::{Self, CapabilityVault, SubOUControl};
use armature::emergency::EmergencyFreeze;
use armature::governance;
use armature::ou::{Self, OU};
use armature::permissions;
use armature::proposal::{Self, ExecutionTicket, ProposalConfig};
use armature::tribe;
use armature_proposals::adopt_cap::{Self, AdoptCap};
use armature_proposals::pause_execution::{Self, PauseSubOUExecution};
use armature_proposals::release_cap::{Self, ReleaseCap};
use armature_proposals::subou_ops;
use armature_proposals::type_permissions;
use armature_proposals::vault_ops;
use armature_staking::staking::{HeldDelegateCap, HeldStake};
use std::string;
use sui::clock;
use sui::coin::{DenyCapV2, TreasuryCap};
use sui::event;
use sui::package::UpgradeCap;
use sui::sui::SUI;
use sui::test_scenario::{Self, Scenario};

const CREATOR: address = @0xA;
const SUBOU_MEMBER: address = @0xC;
const RECIPIENT: address = @0xD;

public struct GLYPH has drop {}

public struct TestCap has key, store { id: UID }

public struct OtherCap has key, store { id: UID }

/// Payload type of the synthetic requests that wire the SubOU and release its
/// control, standing in for a third-party extract type.
public struct Wiring has drop, store {}

/// The OUs of `setup` and their vaults: `parent` controls `subou` until its
/// control is released; `adopter` is unrelated.
public struct Ids has copy, drop {
    parent: ID,
    subou: ID,
    adopter: ID,
    parent_vault: ID,
    adopter_vault: ID,
}

fun cfg(bits: u64, scope: vector<std::type_name::TypeName>): ProposalConfig {
    proposal::new_config(5_000, 8_000, 0, 604_800_000, 0, 0)
        .with_permissions(bits)
        .with_borrow_scope(scope)
}

fun enable_adopt(ou: &mut OU) {
    ou.test_enable_type<AdoptCap>(
        b"AdoptCap".to_ascii_string(),
        cfg(type_permissions::adopt_cap(), vector[]),
    );
}

/// Create `parent` (board [CREATOR]) with `subou` (board [CREATOR,
/// SUBOU_MEMBER]) wired under it, and `adopter` (board [CREATOR]). AdoptCap
/// is enabled on `adopter` and `subou`. When `release` is true, `subou`'s
/// control is then extracted from `parent`'s vault and sent to CREATOR.
fun setup(scenario: &mut Scenario, release: bool): Ids {
    let init = governance::init_board(vector[CREATOR]);
    let parent = ou::create(&init, string::utf8(b"Parent"), string::utf8(b""), scenario.ctx());
    let adopter = ou::create(&init, string::utf8(b"Adopter"), string::utf8(b""), scenario.ctx());

    scenario.next_tx(CREATOR);
    let parent_vault;
    let subou = {
        let parent_ou = scenario.take_shared_by_id<OU>(parent);
        parent_vault = parent_ou.capability_vault_id();
        let mut vault = scenario.take_shared_by_id<CapabilityVault>(parent_vault);
        let wire = proposal::new_permitted_request_for_testing<Wiring>(
            parent,
            object::id_from_address(@0x1),
            permissions::vault_store() | permissions::vault_extract(),
        );
        let subou = tribe::create_wired_subou(
            vector[CREATOR, SUBOU_MEMBER],
            string::utf8(b"Sub"),
            string::utf8(b""),
            CREATOR,
            &mut vault,
            &wire,
            vector[],
            scenario.ctx(),
        );
        proposal::consume_execution_request_for_testing(wire);
        test_scenario::return_shared(vault);
        test_scenario::return_shared(parent_ou);
        subou
    };

    scenario.next_tx(CREATOR);
    let adopter_vault;
    {
        let mut adopter_ou = scenario.take_shared_by_id<OU>(adopter);
        adopter_vault = adopter_ou.capability_vault_id();
        let mut subou_ou = scenario.take_shared_by_id<OU>(subou);
        enable_adopt(&mut adopter_ou);
        adopter_ou.test_enable_type<ReleaseCap>(
            b"ReleaseCap".to_ascii_string(),
            cfg(type_permissions::release_cap(), vector[]),
        );
        enable_adopt(&mut subou_ou);
        test_scenario::return_shared(subou_ou);
        test_scenario::return_shared(adopter_ou);
    };

    if (release) {
        scenario.next_tx(CREATOR);
        let mut vault = scenario.take_shared_by_id<CapabilityVault>(parent_vault);
        let release = proposal::new_permitted_request_for_testing<Wiring>(
            parent,
            object::id_from_address(@0x2),
            permissions::vault_extract(),
        );
        let control_id = vault.ids_for_type<SubOUControl>()[0];
        let control: SubOUControl = vault.extract_cap(control_id, &release);
        proposal::consume_execution_request_for_testing(release);
        transfer::public_transfer(control, CREATOR);
        test_scenario::return_shared(vault);
    };

    Ids { parent, subou, adopter, parent_vault, adopter_vault }
}

/// Vote `payload` through on `ou_id` (one vote passes) and return the ticket.
/// The caller takes a vault by ID and runs a handler. A scenario cannot take
/// the same shared object twice in one transaction, so `ou_id`'s OU is done.
fun vote<P: drop + store>(scenario: &mut Scenario, ou_id: ID, payload: P): ExecutionTicket<P> {
    let mut ou = scenario.take_shared_by_id<OU>(ou_id);
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = board_voting::submit_vote_execute(
        &mut ou,
        option::none(),
        payload,
        &freeze,
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    test_scenario::return_shared(freeze);
    test_scenario::return_shared(ou);
    ticket
}

fun take_vault(scenario: &Scenario, vault_id: ID): CapabilityVault {
    scenario.take_shared_by_id<CapabilityVault>(vault_id)
}

/// Mint a TestCap to CREATOR and return its ID.
fun mint_test_cap(scenario: &mut Scenario): ID {
    scenario.next_tx(CREATOR);
    let cap = TestCap { id: object::new(scenario.ctx()) };
    let id = object::id(&cap);
    transfer::public_transfer(cap, CREATOR);
    scenario.next_tx(CREATOR);
    id
}

/// Adopt CREATOR's TestCap into the adopter under `payload`.
fun adopt_test_cap(scenario: &mut Scenario, ids: &Ids, payload: AdoptCap) {
    let ticket = vote(scenario, ids.adopter, payload);
    let mut vault = take_vault(scenario, ids.adopter_vault);
    let cap = scenario.take_from_sender<TestCap>();
    vault_ops::execute_adopt_cap(&mut vault, cap, ticket);
    test_scenario::return_shared(vault);
}

/// Adopt CREATOR's SubOUControl into `ou_id` under `payload`, for `subou_id`
/// (which may be `ou_id` itself).
fun adopt_control(scenario: &mut Scenario, ou_id: ID, subou_id: ID, payload: AdoptCap) {
    let mut ou = scenario.take_shared_by_id<OU>(ou_id);
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let mut vault = scenario.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = board_voting::submit_vote_execute(
        &mut ou,
        option::none(),
        payload,
        &freeze,
        &clock,
        scenario.ctx(),
    );
    let control = scenario.take_from_sender<SubOUControl>();
    if (subou_id == ou_id) {
        vault_ops::execute_adopt_subou_control(&mut vault, control, &ou, ticket);
    } else {
        let subou = scenario.take_shared_by_id<OU>(subou_id);
        vault_ops::execute_adopt_subou_control(&mut vault, control, &subou, ticket);
        test_scenario::return_shared(subou);
    };
    clock.destroy_for_testing();
    test_scenario::return_shared(vault);
    test_scenario::return_shared(freeze);
    test_scenario::return_shared(ou);
}

/// The released control's ID, held by CREATOR.
fun held_control_id(scenario: &Scenario): ID {
    let ids = test_scenario::ids_for_sender<SubOUControl>(scenario);
    ids[0]
}

// === AdoptCap: any cap ===

#[test]
/// A cap held at an address enters the vault by vote, with one CapAdopted.
fun adopt_cap_e2e() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    let cap_id = mint_test_cap(&mut scenario);

    adopt_test_cap(&mut scenario, &ids, adopt_cap::new<TestCap>(cap_id));
    assert!(event::events_by_type<vault_ops::CapAdopted>().length() == 1);
    assert!(event::events_by_type<vault_ops::SubOUControlAdopted>().is_empty());

    scenario.next_tx(CREATOR);
    let vault = take_vault(&scenario, ids.adopter_vault);
    assert!(vault.contains(cap_id));
    assert!(vault.ids_for_type<TestCap>() == vector[cap_id]);
    test_scenario::return_shared(vault);
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ECapIdMismatch)]
fun adopt_cap_wrong_cap_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    mint_test_cap(&mut scenario);
    let other = object::id_from_address(@0xBEEF);
    adopt_test_cap(&mut scenario, &ids, adopt_cap::new<TestCap>(other));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ETypeMismatch)]
fun adopt_cap_wrong_type_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    let cap_id = mint_test_cap(&mut scenario);
    adopt_test_cap(&mut scenario, &ids, adopt_cap::new<OtherCap>(cap_id));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::EVaultOuMismatch)]
fun adopt_cap_vault_mismatch_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    let cap_id = mint_test_cap(&mut scenario);
    let ticket = vote(&mut scenario, ids.adopter, adopt_cap::new<TestCap>(cap_id));
    let mut vault = take_vault(&scenario, ids.parent_vault);
    let cap = scenario.take_from_sender<TestCap>();
    vault_ops::execute_adopt_cap(&mut vault, cap, ticket);
    test_scenario::return_shared(vault);
    scenario.end();
}

#[test, expected_failure(abort_code = adopt_cap::EHasOwnAdoptType)]
fun adopt_cap_refuses_treasury_cap() {
    adopt_cap::new<TreasuryCap<GLYPH>>(object::id_from_address(@0xBEEF));
}

#[test, expected_failure(abort_code = adopt_cap::EHasOwnAdoptType)]
fun adopt_cap_refuses_upgrade_cap() {
    adopt_cap::new<UpgradeCap>(object::id_from_address(@0xBEEF));
}

#[test]
/// Only `TreasuryCap` is refused from `sui::coin`; a deny cap is not.
fun adopt_cap_takes_other_coin_caps() {
    let payload = adopt_cap::new<DenyCapV2<GLYPH>>(object::id_from_address(@0xBEEF));
    assert!(!payload.is_subou_control());
}

#[test, expected_failure(abort_code = vault_ops::EUseAdoptSubOUControl)]
fun adopt_cap_refuses_subou_control() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, true);
    scenario.next_tx(CREATOR);
    let control_id = held_control_id(&scenario);
    let ticket = vote(&mut scenario, ids.adopter, adopt_cap::new<SubOUControl>(control_id));
    let mut vault = take_vault(&scenario, ids.adopter_vault);
    let control = scenario.take_from_sender<SubOUControl>();
    vault_ops::execute_adopt_cap(&mut vault, control, ticket);
    test_scenario::return_shared(vault);
    scenario.end();
}

// === AdoptCap: SubOUControl ===

#[test]
/// A released control enters another OU's vault by vote, with CapAdopted and
/// SubOUControlAdopted, and that OU can then act as the SubOU's controller.
fun adopt_subou_control_e2e() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, true);
    scenario.next_tx(CREATOR);
    let control_id = held_control_id(&scenario);

    adopt_control(
        &mut scenario,
        ids.adopter,
        ids.subou,
        adopt_cap::new<SubOUControl>(control_id),
    );
    assert!(event::events_by_type<vault_ops::CapAdopted>().length() == 1);
    assert!(event::events_by_type<vault_ops::SubOUControlAdopted>().length() == 1);

    // The adopter pauses the SubOU through the adopted control.
    scenario.next_tx(CREATOR);
    {
        let mut adopter = scenario.take_shared_by_id<OU>(ids.adopter);
        adopter.test_enable_type<PauseSubOUExecution>(
            b"PauseSubOUExecution".to_ascii_string(),
            cfg(type_permissions::subou_control(), type_permissions::subou_control_scope()),
        );
        test_scenario::return_shared(adopter);
    };
    scenario.next_tx(CREATOR);
    {
        let mut adopter = scenario.take_shared_by_id<OU>(ids.adopter);
        let mut vault = scenario.take_shared_by_id<CapabilityVault>(adopter.capability_vault_id());
        let freeze = scenario.take_shared_by_id<EmergencyFreeze>(adopter.emergency_freeze_id());
        let mut subou = scenario.take_shared_by_id<OU>(ids.subou);
        let clock = clock::create_for_testing(scenario.ctx());
        assert!(vault.ids_for_type<SubOUControl>() == vector[control_id]);
        assert!(subou.controller_cap_id() == &option::some(control_id));
        let ticket = board_voting::submit_vote_execute(
            &mut adopter,
            option::none(),
            pause_execution::new_pause(control_id),
            &freeze,
            &clock,
            scenario.ctx(),
        );
        subou_ops::execute_pause_subou_execution(&mut vault, &mut subou, ticket, scenario.ctx());
        assert!(subou.is_controller_paused());
        clock.destroy_for_testing();
        test_scenario::return_shared(subou);
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(vault);
        test_scenario::return_shared(adopter);
    };
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ESelfControl)]
/// A SubOU cannot adopt its own control.
fun adopt_subou_control_refuses_self() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, true);
    scenario.next_tx(CREATOR);
    let control_id = held_control_id(&scenario);
    adopt_control(&mut scenario, ids.subou, ids.subou, adopt_cap::new<SubOUControl>(control_id));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::EControlMismatch)]
fun adopt_subou_control_wrong_subou_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, true);
    scenario.next_tx(CREATOR);
    let control_id = held_control_id(&scenario);
    adopt_control(&mut scenario, ids.adopter, ids.parent, adopt_cap::new<SubOUControl>(control_id));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ENotRegisteredControl)]
/// A control for the SubOU that is not its registered one is refused.
fun adopt_subou_control_unregistered_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    scenario.next_tx(CREATOR);
    let forged = capability_vault::new_subou_control_for_testing(ids.subou, scenario.ctx());
    let forged_id = object::id(&forged);
    transfer::public_transfer(forged, CREATOR);
    scenario.next_tx(CREATOR);
    adopt_control(&mut scenario, ids.adopter, ids.subou, adopt_cap::new<SubOUControl>(forged_id));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ETypeMismatch)]
fun adopt_subou_control_wrong_type_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, true);
    scenario.next_tx(CREATOR);
    let control_id = held_control_id(&scenario);
    adopt_control(&mut scenario, ids.adopter, ids.subou, adopt_cap::new<TestCap>(control_id));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ECapIdMismatch)]
fun adopt_subou_control_wrong_cap_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, true);
    scenario.next_tx(CREATOR);
    let other = object::id_from_address(@0xBEEF);
    adopt_control(&mut scenario, ids.adopter, ids.subou, adopt_cap::new<SubOUControl>(other));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::EVaultOuMismatch)]
fun adopt_subou_control_vault_mismatch_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, true);
    scenario.next_tx(CREATOR);
    let control_id = held_control_id(&scenario);
    let ticket = vote(&mut scenario, ids.adopter, adopt_cap::new<SubOUControl>(control_id));
    let mut vault = take_vault(&scenario, ids.parent_vault);
    let control = scenario.take_from_sender<SubOUControl>();
    let subou = scenario.take_shared_by_id<OU>(ids.subou);
    vault_ops::execute_adopt_subou_control(&mut vault, control, &subou, ticket);
    test_scenario::return_shared(subou);
    test_scenario::return_shared(vault);
    scenario.end();
}

// === ReleaseCap ===

/// Adopt CREATOR's TestCap into the adopter, then release it under `payload`
/// with the handler typed `T`.
fun adopt_then_release<T: key + store>(scenario: &mut Scenario, ids: &Ids, payload: ReleaseCap) {
    let ticket = vote(scenario, ids.adopter, payload);
    let mut vault = take_vault(scenario, ids.adopter_vault);
    vault_ops::execute_release_cap<T>(&mut vault, ticket);
    test_scenario::return_shared(vault);
}

/// A TestCap adopted into the adopter's vault; returns its ID.
fun adopted_test_cap(scenario: &mut Scenario, ids: &Ids): ID {
    let cap_id = mint_test_cap(scenario);
    adopt_test_cap(scenario, ids, adopt_cap::new<TestCap>(cap_id));
    scenario.next_tx(CREATOR);
    cap_id
}

#[test]
/// A vaulted cap leaves for the voted recipient, with one CapReleased, and
/// the vault no longer lists it.
fun release_cap_e2e() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    let cap_id = adopted_test_cap(&mut scenario, &ids);

    adopt_then_release<TestCap>(&mut scenario, &ids, release_cap::new<TestCap>(cap_id, RECIPIENT));
    assert!(event::events_by_type<vault_ops::CapReleased>().length() == 1);

    scenario.next_tx(RECIPIENT);
    let cap = scenario.take_from_sender_by_id<TestCap>(cap_id);
    scenario.return_to_sender(cap);
    let vault = take_vault(&scenario, ids.adopter_vault);
    assert!(!vault.contains(cap_id));
    assert!(vault.ids_for_type<TestCap>().is_empty());
    test_scenario::return_shared(vault);
    scenario.end();
}

#[test]
/// Release and adopt round-trip: the recipient can adopt the cap back.
fun release_then_adopt_back() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    let cap_id = adopted_test_cap(&mut scenario, &ids);
    adopt_then_release<TestCap>(&mut scenario, &ids, release_cap::new<TestCap>(cap_id, CREATOR));
    scenario.next_tx(CREATOR);
    adopt_test_cap(&mut scenario, &ids, adopt_cap::new<TestCap>(cap_id));
    scenario.next_tx(CREATOR);
    let vault = take_vault(&scenario, ids.adopter_vault);
    assert!(vault.ids_for_type<TestCap>() == vector[cap_id]);
    test_scenario::return_shared(vault);
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ETypeMismatch)]
/// The handler's type must be the voted type.
fun release_cap_wrong_type_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    let cap_id = adopted_test_cap(&mut scenario, &ids);
    adopt_then_release<OtherCap>(&mut scenario, &ids, release_cap::new<TestCap>(cap_id, RECIPIENT));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ECapNotHeld)]
/// A voted type that matches the handler but not the stored cap aborts
/// before any extract.
fun release_cap_mislabeled_type_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    let cap_id = adopted_test_cap(&mut scenario, &ids);
    adopt_then_release<OtherCap>(
        &mut scenario,
        &ids,
        release_cap::new<OtherCap>(cap_id, RECIPIENT),
    );
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::ECapNotHeld)]
fun release_cap_missing_cap_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    adopted_test_cap(&mut scenario, &ids);
    let other = object::id_from_address(@0xBEEF);
    adopt_then_release<TestCap>(&mut scenario, &ids, release_cap::new<TestCap>(other, RECIPIENT));
    scenario.end();
}

#[test, expected_failure(abort_code = vault_ops::EVaultOuMismatch)]
fun release_cap_vault_mismatch_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let ids = setup(&mut scenario, false);
    let cap_id = adopted_test_cap(&mut scenario, &ids);
    let ticket = vote(&mut scenario, ids.adopter, release_cap::new<TestCap>(cap_id, RECIPIENT));
    let mut vault = take_vault(&scenario, ids.parent_vault);
    vault_ops::execute_release_cap<TestCap>(&mut vault, ticket);
    test_scenario::return_shared(vault);
    scenario.end();
}

#[test, expected_failure(abort_code = release_cap::EHasOwnReleaseType)]
fun release_cap_refuses_treasury_cap() {
    release_cap::new<TreasuryCap<GLYPH>>(object::id_from_address(@0xBEEF), RECIPIENT);
}

#[test, expected_failure(abort_code = release_cap::EReleasesControl)]
fun release_cap_refuses_subou_control() {
    release_cap::new<SubOUControl>(object::id_from_address(@0xBEEF), RECIPIENT);
}

#[test, expected_failure(abort_code = release_cap::EReleasesBypassCap)]
fun release_cap_refuses_bypass_cap() {
    release_cap::new<proposal::ExternalExecutionCap<PauseSubOUExecution>>(
        object::id_from_address(@0xBEEF),
        RECIPIENT,
    );
}

#[test, expected_failure(abort_code = release_cap::EReleasesHeldStake)]
fun release_cap_refuses_held_stake() {
    release_cap::new<HeldStake<GLYPH>>(object::id_from_address(@0xBEEF), RECIPIENT);
}

#[test, expected_failure(abort_code = release_cap::EReleasesHeldStake)]
fun release_cap_refuses_held_stake_of_any_coin() {
    release_cap::new<HeldStake<SUI>>(object::id_from_address(@0xBEEF), RECIPIENT);
}

#[test, expected_failure(abort_code = release_cap::EReleasesHeldDelegateCap)]
fun release_cap_refuses_held_delegate_cap() {
    release_cap::new<HeldDelegateCap>(object::id_from_address(@0xBEEF), RECIPIENT);
}

#[test]
/// Deny caps, upgrade caps and freeze caps are allowed.
fun release_cap_takes_other_caps() {
    let id = object::id_from_address(@0xBEEF);
    assert!(release_cap::new<DenyCapV2<GLYPH>>(id, RECIPIENT).recipient() == RECIPIENT);
    assert!(release_cap::new<UpgradeCap>(id, RECIPIENT).cap_id() == id);
    release_cap::new<armature::emergency::FreezeAdminCap>(id, RECIPIENT);
}

#[test]
/// A SubOU's FreezeAdminCap held by its parent can be released, after which
/// the parent no longer holds it.
fun release_subou_freeze_cap() {
    let mut scenario = test_scenario::begin(CREATOR);
    let init = governance::init_board(vector[CREATOR]);
    let parent = ou::create(&init, string::utf8(b"Parent"), string::utf8(b""), scenario.ctx());
    scenario.next_tx(CREATOR);
    let (vault_id, freeze_cap_id) = {
        let mut parent_ou = scenario.take_shared_by_id<OU>(parent);
        parent_ou.test_enable_type<ReleaseCap>(
            b"ReleaseCap".to_ascii_string(),
            cfg(type_permissions::release_cap(), vector[]),
        );
        let vault_id = parent_ou.capability_vault_id();
        let mut vault = scenario.take_shared_by_id<CapabilityVault>(vault_id);
        let cap = armature::emergency::new_admin_cap_for_testing(
            object::id_from_address(@0x5),
            scenario.ctx(),
        );
        let freeze_cap_id = object::id(&cap);
        vault.store_cap_for_testing(cap);
        test_scenario::return_shared(vault);
        test_scenario::return_shared(parent_ou);
        (vault_id, freeze_cap_id)
    };
    scenario.next_tx(CREATOR);
    let ticket = vote(
        &mut scenario,
        parent,
        release_cap::new<armature::emergency::FreezeAdminCap>(freeze_cap_id, RECIPIENT),
    );
    let mut vault = take_vault(&scenario, vault_id);
    vault_ops::execute_release_cap<armature::emergency::FreezeAdminCap>(&mut vault, ticket);
    assert!(!vault.contains(freeze_cap_id));
    test_scenario::return_shared(vault);
    scenario.end();
}
