#[test_only]
module armature::controller_tests;

use armature::board_voting;
use armature::capability_vault::{Self, CapabilityVault, SubOUControl};
use armature::controller;
use armature::emergency::EmergencyFreeze;
use armature::governance;
use armature::ou::{Self, OU};
use armature::proposal::{Self, Proposal, ProposalCreated, ProposalExecuted, ProposalPayloadCreated};
use std::internal;
use std::string;
use sui::clock;
use sui::event;
use sui::test_scenario;

// === Test addresses ===

const CREATOR: address = @0xA;
const MEMBER_B: address = @0xB;

// === Test payload ===

public struct TestPayload has drop, store {
    value: u64,
}

// === Helpers ===

fun create_ou(scenario: &mut test_scenario::Scenario) {
    scenario.next_tx(CREATOR);
    {
        let init = governance::init_board(vector[CREATOR, MEMBER_B]);
        ou::create(
            &init,
            string::utf8(b"Parent OU"),
            string::utf8(b"https://example.com/logo.png"),
            scenario.ctx(),
        );
    };
}

// === Test 1: privileged_submit records the execution in events only ===

#[test]
/// privileged_submit returns an ExecutionRequest bound to the SubOU's ID and
/// creates no Proposal object: ProposalCreated, ProposalPayloadCreated and
/// ProposalExecuted carry the audit record, including the payload.
fun privileged_submit_records_execution_in_events() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);

    // Create parent OU
    create_ou(&mut scenario);

    // Create SubOU
    scenario.next_tx(CREATOR);
    let subou_id = {
        let init = governance::init_board(vector[CREATOR]);
        let (subou, freeze_cap) = ou::create_subou(
            &init,
            string::utf8(b"SubOU"),
            string::utf8(b"https://example.com/sub.png"),
            scenario.ctx(),
        );
        let control = capability_vault::new_subou_control_for_testing(
            object::id(&subou),
            scenario.ctx(),
        );

        let subou_id = object::id(&subou);
        let control_id = object::id(&control);
        transfer::public_transfer(control, CREATOR);
        sui::test_utils::destroy(freeze_cap);
        ou::share_subou(subou, control_id);
        subou_id
    };

    // Submit the privileged proposal in its own transaction so its effects
    // only reflect what privileged_submit does.
    scenario.next_tx(CREATOR);
    {
        let subou = scenario.take_shared_by_id<OU>(subou_id);
        let control = scenario.take_from_sender<SubOUControl>();
        let metadata = option::some(string::utf8(b"Privileged test"));

        let req = controller::privileged_submit(
            &control,
            &subou,
            b"TestPayload".to_ascii_string(),
            metadata,
            TestPayload { value: 42 },
            scenario.ctx(),
        );

        // Verify the request is bound to the SubOU
        assert!(req.req_ou_id() == subou_id);

        let created = event::events_by_type<ProposalCreated>();
        assert!(created.length() == 1);
        assert!(created[0].created_event_proposal_id() == req.req_proposal_id());
        assert!(created[0].created_event_metadata_ipfs() == metadata);

        let payloads = event::events_by_type<ProposalPayloadCreated>();
        assert!(payloads.length() == 1);
        assert!(payloads[0].payload_event_bcs() == std::bcs::to_bytes(&TestPayload { value: 42 }));

        let executed = event::events_by_type<ProposalExecuted>();
        assert!(executed.length() == 1);
        assert!(executed[0].executed_event_proposal_id() == req.req_proposal_id());

        controller::privileged_consume(req, &control);

        scenario.return_to_sender(control);
        test_scenario::return_shared(subou);
    };

    let effects = scenario.next_tx(CREATOR);
    assert!(effects.created().is_empty());
    assert!(effects.num_user_events() == 3);

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 2: privileged_submit rejects mismatched SubOUControl ===

#[test, expected_failure(abort_code = controller::EControlMismatch)]
/// privileged_submit aborts when SubOUControl.subou_id != subou.id().
fun privileged_submit_rejects_wrong_control() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);

    create_ou(&mut scenario);

    scenario.next_tx(CREATOR);
    {
        let init = governance::init_board(vector[CREATOR]);
        let (subou, freeze_cap) = ou::create_subou(
            &init,
            string::utf8(b"SubOU"),
            string::utf8(b"https://example.com/sub.png"),
            scenario.ctx(),
        );

        // Create SubOUControl pointing to a DIFFERENT ID
        let wrong_control = capability_vault::new_subou_control_for_testing(
            object::id_from_address(@0xDEAD),
            scenario.ctx(),
        );

        let req = controller::privileged_submit(
            &wrong_control,
            &subou,
            b"TestPayload".to_ascii_string(),
            option::some(string::utf8(b"Should fail")),
            TestPayload { value: 1 },
            scenario.ctx(),
        );

        controller::privileged_consume(req, &wrong_control);
        sui::test_utils::destroy(wrong_control);
        sui::test_utils::destroy(freeze_cap);
        transfer::public_share_object(subou);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 3: privileged_consume rejects mismatched request ===

#[test, expected_failure(abort_code = controller::EControlMismatch)]
/// privileged_consume aborts when the ExecutionRequest's OU ID doesn't
/// match the SubOUControl's subou_id.
fun privileged_consume_rejects_wrong_control() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);

    create_ou(&mut scenario);

    scenario.next_tx(CREATOR);
    {
        let init = governance::init_board(vector[CREATOR]);
        let (mut subou, freeze_cap) = ou::create_subou(
            &init,
            string::utf8(b"SubOU"),
            string::utf8(b"https://example.com/sub.png"),
            scenario.ctx(),
        );

        let correct_control = capability_vault::new_subou_control_for_testing(
            object::id(&subou),
            scenario.ctx(),
        );
        subou.set_controller_for_testing(object::id(&correct_control));
        let wrong_control = capability_vault::new_subou_control_for_testing(
            object::id_from_address(@0xDEAD),
            scenario.ctx(),
        );

        let req = controller::privileged_submit(
            &correct_control,
            &subou,
            b"TestPayload".to_ascii_string(),
            option::some(string::utf8(b"Privileged test")),
            TestPayload { value: 1 },
            scenario.ctx(),
        );

        // Try to consume with the wrong control — should abort
        controller::privileged_consume(req, &wrong_control);

        sui::test_utils::destroy(correct_control);
        sui::test_utils::destroy(wrong_control);
        sui::test_utils::destroy(freeze_cap);
        transfer::public_share_object(subou);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 4: authorize_execution blocks when controller_paused ===

#[test, expected_failure(abort_code = board_voting::EControllerPaused)]
/// authorize_execution aborts when the SubOU's controller_paused flag is set.
fun authorize_execution_blocks_when_controller_paused() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);

    // Create an OU
    create_ou(&mut scenario);

    // Enable test type and submit a proposal
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let config = proposal::new_config(5_000, 5_000, 0, 3_600_000, 0, 0);
        ou.test_enable_type<TestPayload>(b"TestPayload".to_ascii_string(), config);
        test_scenario::return_shared(ou);
    };

    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal(
            &ou,
            option::some(string::utf8(b"Test proposal")),
            TestPayload { value: 99 },
            &clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };

    // Vote to pass
    scenario.next_tx(CREATOR);
    {
        let mut prop = scenario.take_shared<Proposal<TestPayload>>();
        let vote_ou = scenario.take_shared_by_id<OU>(prop.ou_id());
        board_voting::vote(&mut prop, &vote_ou, true, &clock, scenario.ctx());
        test_scenario::return_shared(vote_ou);
        test_scenario::return_shared(prop);
    };

    // Set controller_paused via privileged mechanism
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        // Simulate controller_paused by using set_controller_paused with a fake exec req
        let req = proposal::new_privileged_request_for_testing<TestPayload>(
            ou.id(),
            object::id_from_address(@0xBEEF),
        );
        ou.set_controller_paused(true, &req);
        proposal::consume_execution_request_for_testing(req);
        test_scenario::return_shared(ou);
    };

    // Try to execute — should abort with EControllerPaused
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        let freeze = scenario.take_shared<EmergencyFreeze>();

        let req = board_voting::ticket_from_vote(
            &mut ou,
            prop,
            &freeze,
            &clock,
            scenario.ctx(),
        );

        req.discharge(internal::permit());
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(ou);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 5: privileged_submit rejects inactive SubOU ===

#[test, expected_failure(abort_code = controller::EOUNotActive)]
/// privileged_submit aborts when the SubOU status is not Active (e.g., Migrating).
fun privileged_submit_rejects_inactive_subou() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);

    create_ou(&mut scenario);

    scenario.next_tx(CREATOR);
    {
        let init = governance::init_board(vector[CREATOR]);
        let (mut subou, freeze_cap) = ou::create_subou(
            &init,
            string::utf8(b"SubOU"),
            string::utf8(b"https://example.com/sub.png"),
            scenario.ctx(),
        );

        let control = capability_vault::new_subou_control_for_testing(
            object::id(&subou),
            scenario.ctx(),
        );
        subou.set_controller_for_testing(object::id(&control));

        // Transition SubOU to Migrating
        subou.enable_transfer_assets_for_testing();
        let req = proposal::new_execution_request_for_testing<TestPayload>(
            object::id(&subou),
            object::id_from_address(@0xBEEF),
        );
        subou.set_migrating(object::id_from_address(@0xDEAD), &req);
        proposal::consume_execution_request_for_testing(req);

        // Try privileged_submit on inactive SubOU — should abort
        let req = controller::privileged_submit(
            &control,
            &subou,
            b"TestPayload".to_ascii_string(),
            option::some(string::utf8(b"Should fail")),
            TestPayload { value: 1 },
            scenario.ctx(),
        );

        controller::privileged_consume(req, &control);
        sui::test_utils::destroy(control);
        sui::test_utils::destroy(freeze_cap);
        transfer::public_share_object(subou);
    };

    clock.destroy_for_testing();
    scenario.end();
}
