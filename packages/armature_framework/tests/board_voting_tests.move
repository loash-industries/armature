#[test_only]
module armature::board_voting_tests;

use armature::board_voting;
use armature::composite;
use armature::composite_payload::CompositePayload;
use armature::emergency::EmergencyFreeze;
use armature::governance;
use armature::ou::{Self, OU};
use armature::proposal::{Self, Proposal};
use armature::set_board::{Self, SetBoard};
use std::internal;
use std::string;
use sui::clock::{Self, Clock};
use sui::test_scenario;

// === Test addresses ===

const CREATOR: address = @0xA;
const MEMBER_B: address = @0xB;
const MEMBER_C: address = @0xC;
const MEMBER_D: address = @0xD;
const MEMBER_E: address = @0xE;
const MEMBER_F: address = @0xF;
const MEMBER_G: address = @0x10;
const MEMBER_H: address = @0x11;
const MEMBER_I: address = @0x12;
const MEMBER_J: address = @0x13;

// === Test payloads ===

public struct TestPayload has drop, store {
    value: u64,
}

public struct AltPayload has drop, store {
    label: u64,
}

// === Helpers ===

fun create_ou_with_members(scenario: &mut test_scenario::Scenario, members: vector<address>) {
    scenario.next_tx(CREATOR);
    {
        let init = governance::init_board(members);
        ou::create(
            &init,
            string::utf8(b"Test OU"),
            string::utf8(b"https://example.com/logo.png"),
            scenario.ctx(),
        );
    };
}

/// Enable the TestPayload type on the OU with the given config.
fun enable_test_payload(scenario: &mut test_scenario::Scenario, config: proposal::ProposalConfig) {
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        ou.test_enable_type<TestPayload>(b"TestPayload".to_ascii_string(), config);
        test_scenario::return_shared(ou);
    };
}

fun submit_proposal_with_config(
    scenario: &mut test_scenario::Scenario,
    clock: &Clock,
    quorum: u16,
    threshold: u16,
) {
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        // Temporarily set a custom config by using proposal::create directly
        let config = proposal::new_config(
            quorum,
            threshold,
            0,
            3_600_000, // 1 hour expiry
            0,
            0,
        );
        proposal::create<TestPayload>(
            ou.id(),
            b"SetBoard".to_ascii_string(),
            CREATOR,
            option::some(string::utf8(b"ipfs://test")),
            TestPayload { value: 42 },
            config,
            ou.governance(),
            ou.status().is_active(),
            armature::version::min_supported(),
            clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };
}

fun vote_as(scenario: &mut test_scenario::Scenario, voter: address, approve: bool, clock: &Clock) {
    scenario.next_tx(voter);
    {
        let mut prop = scenario.take_shared<Proposal<TestPayload>>();
        let vote_ou = scenario.take_shared_by_id<OU>(prop.ou_id());
        board_voting::vote(&mut prop, &vote_ou, approve, clock, scenario.ctx());
        test_scenario::return_shared(vote_ou);
        test_scenario::return_shared(prop);
    };
}

// === Test 1: Single member yes passes ===

#[test]
/// 1/1 = 100%, passes any threshold.
fun test_board__single_member_yes_passes() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR]);
    submit_proposal_with_config(&mut scenario, &clock, 5_000, 5_000);

    vote_as(&mut scenario, CREATOR, true, &clock);

    // Check passed
    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_passed());
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 2: Unanimous 3 member passes ===

#[test]
/// 3/3 = 100%, passes.
fun test_board__unanimous_3_member_passes() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B, MEMBER_C]);
    // quorum 10000 (100%) so all 3 must vote before it can pass
    submit_proposal_with_config(&mut scenario, &clock, 10_000, 5_000);

    vote_as(&mut scenario, CREATOR, true, &clock);
    vote_as(&mut scenario, MEMBER_B, true, &clock);
    vote_as(&mut scenario, MEMBER_C, true, &clock);

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_passed());
        assert!(prop.yes_weight() == 3);
        assert!(prop.no_weight() == 0);
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 3: 2 of 3 yes passes at 66% threshold ===

#[test]
/// 2/2 voting, 100% yes — passes with 66% threshold.
/// Quorum: (2) * 10000 = 20000 >= 6600 * 3 = 19800 ✓
/// Threshold: 2 * 10000 = 20000 >= 6600 * 2 = 13200 ✓
fun test_board__2_of_3_yes_passes_at_66() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B, MEMBER_C]);
    submit_proposal_with_config(&mut scenario, &clock, 6_600, 6_600);

    vote_as(&mut scenario, CREATOR, true, &clock);
    // After first vote: quorum = 1*10000=10000 vs 6600*3=19800 → not met
    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_active());
        test_scenario::return_shared(prop);
    };

    vote_as(&mut scenario, MEMBER_B, true, &clock);
    // After second vote: quorum = 2*10000=20000 vs 6600*3=19800 → met ✓
    // Threshold: 2*10000=20000 vs 6600*2=13200 → met ✓

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_passed());
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 4: 1 of 3 yes fails at 66% quorum ===

#[test]
/// 1/1 voting, 100% yes — but quorum not met at 66%.
/// Quorum: 1*10000=10000 vs 6600*3=19800 → not met.
fun test_board__1_of_3_yes_fails_at_66() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B, MEMBER_C]);
    submit_proposal_with_config(&mut scenario, &clock, 6_600, 5_000);

    vote_as(&mut scenario, CREATOR, true, &clock);

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_active()); // Still active — quorum not met
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 5: Exact quorum boundary ===

#[test]
/// Quorum at exactly required level.
/// 3 members, quorum=6667 (66.67%). 2 vote → 2*10000=20000 vs 6667*3=20001 → NOT met.
/// Need exact boundary: quorum=6666, 2 vote → 20000 vs 6666*3=19998 → met.
fun test_board__exact_quorum_boundary() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B, MEMBER_C]);
    // Quorum 6666 = 66.66%. With 3 members, need 2*10000=20000 >= 6666*3=19998 → met
    submit_proposal_with_config(&mut scenario, &clock, 6_666, 5_000);

    vote_as(&mut scenario, CREATOR, true, &clock);
    vote_as(&mut scenario, MEMBER_B, true, &clock);

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_passed());
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 6: Below quorum does not pass ===

#[test]
/// Not enough voters participated.
/// 3 members, quorum=6667 (66.67%). 2 vote → 2*10000=20000 vs 6667*3=20001 → not met.
fun test_board__below_quorum_does_not_pass() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B, MEMBER_C]);
    submit_proposal_with_config(&mut scenario, &clock, 6_667, 5_000);

    vote_as(&mut scenario, CREATOR, true, &clock);
    vote_as(&mut scenario, MEMBER_B, true, &clock);

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_active()); // Quorum NOT met
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 7: Threshold boundary 50 percent ===

#[test]
/// 1 yes / 1 no = 50% — passes at threshold 5000 (50%).
/// Quorum: 2*10000=20000 vs 5000*3=15000 → met ✓
/// Threshold: 1*10000=10000 vs 5000*2=10000 → met (>=) ✓
fun test_board__threshold_boundary_50_percent() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B, MEMBER_C]);
    submit_proposal_with_config(&mut scenario, &clock, 5_000, 5_000);

    vote_as(&mut scenario, CREATOR, true, &clock);
    vote_as(&mut scenario, MEMBER_B, false, &clock);

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_passed());
        assert!(prop.yes_weight() == 1);
        assert!(prop.no_weight() == 1);
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 8: No votes majority fails ===

#[test]
/// 1 yes / 2 no — does not pass.
/// Quorum 10000 (100%) ensures all must vote.
/// Threshold: 1*10000=10000 vs 5000*3=15000 → not met.
fun test_board__no_votes_majority_fails() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B, MEMBER_C]);
    // quorum 10000 (100%) so all 3 must vote before quorum is met
    submit_proposal_with_config(&mut scenario, &clock, 10_000, 5_000);

    vote_as(&mut scenario, CREATOR, true, &clock);
    vote_as(&mut scenario, MEMBER_B, false, &clock);
    vote_as(&mut scenario, MEMBER_C, false, &clock);

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_active()); // 1/3 yes = 33%, threshold 50% not met
        assert!(prop.yes_weight() == 1);
        assert!(prop.no_weight() == 2);
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 9: Abstention not counted in threshold ===

#[test]
/// Non-voters don't count toward yes/no.
/// 3 members, only 1 votes yes. Quorum=1 (0.01%), threshold=5000 (50%).
/// Quorum: 1*10000=10000 vs 1*3=3 → met ✓
/// Threshold: 1*10000=10000 vs 5000*1=5000 → met ✓
/// Passes because abstainer doesn't count toward no.
fun test_board__abstention_not_counted_in_threshold() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B, MEMBER_C]);
    // Low quorum so 1 voter is enough
    submit_proposal_with_config(&mut scenario, &clock, 1, 5_000);

    vote_as(&mut scenario, CREATOR, true, &clock);

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_passed()); // Abstentions don't count as no
        assert!(prop.yes_weight() == 1);
        assert!(prop.no_weight() == 0);
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 10: Large board 10 members ===

#[test]
/// 7/10 = 70% — passes at 66% threshold.
/// Quorum 7000 (70%) so need 7 of 10 to vote before quorum is met.
/// After 7th yes: 7*10000=70000 >= 7000*10=70000 → met ✓
/// Threshold: 7*10000=70000 >= 6600*7=46200 → met ✓
fun test_board__large_board_10_members() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(
        &mut scenario,
        vector[
            CREATOR,
            MEMBER_B,
            MEMBER_C,
            MEMBER_D,
            MEMBER_E,
            MEMBER_F,
            MEMBER_G,
            MEMBER_H,
            MEMBER_I,
            MEMBER_J,
        ],
    );
    submit_proposal_with_config(&mut scenario, &clock, 7_000, 6_600);

    // 7 yes votes
    vote_as(&mut scenario, CREATOR, true, &clock);
    vote_as(&mut scenario, MEMBER_B, true, &clock);
    vote_as(&mut scenario, MEMBER_C, true, &clock);
    vote_as(&mut scenario, MEMBER_D, true, &clock);
    vote_as(&mut scenario, MEMBER_E, true, &clock);
    vote_as(&mut scenario, MEMBER_F, true, &clock);
    vote_as(&mut scenario, MEMBER_G, true, &clock);

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_passed());
        assert!(prop.yes_weight() == 7);
        assert!(prop.no_weight() == 0);
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 11: propose_threshold = 0 never blocks (default) ===

#[test]
/// propose_threshold = 0 (default): threshold check is skipped entirely.
/// Any board member can propose regardless. Baseline backward-compat test.
fun test_propose_threshold__zero_never_blocks() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B]);
    enable_test_payload(&mut scenario, proposal::new_config(5_000, 5_000, 0, 3_600_000, 0, 0));

    // propose_threshold = 0 — submit should succeed
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal(
            &ou,
            option::none(),
            TestPayload { value: 1 },
            &clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_active());
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 12: propose_threshold = 1 passes for board member ===

#[test]
/// propose_threshold = 1: board member weight = 1, exactly meets threshold.
fun test_propose_threshold__at_board_weight_passes() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B]);

    // propose_threshold = 1 — board member weight is 1, should still pass
    enable_test_payload(&mut scenario, proposal::new_config(5_000, 5_000, 1, 3_600_000, 0, 0));

    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal(
            &ou,
            option::none(),
            TestPayload { value: 2 },
            &clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_active());
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 13: propose_threshold = 2 blocks any board member ===

#[test, expected_failure(abort_code = armature::board_voting::EProposeThresholdNotMet)]
/// propose_threshold = 2: board member weight = 1, below threshold → abort.
/// In Board governance each member has weight 1, so threshold > 1 is unreachable.
fun test_propose_threshold__above_board_weight_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B]);

    // propose_threshold = 2 — impossible to meet for any board member
    enable_test_payload(&mut scenario, proposal::new_config(5_000, 5_000, 2, 3_600_000, 0, 0));

    // Submit should abort with EProposeThresholdNotMet
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal(
            &ou,
            option::none(),
            TestPayload { value: 3 },
            &clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === Test 13b: a composite keeps the propose_threshold ===

/// Submit a one-step TestPayload composite as CREATOR.
fun submit_test_composite(scenario: &mut test_scenario::Scenario, clock: &Clock) {
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        let mut frame = composite::new_frame(ou.id(), scenario.ctx());
        composite::add_step(&mut frame, &ou, TestPayload { value: 3 });
        composite::submit_composite(&ou, frame, option::none(), clock, scenario.ctx());
        test_scenario::return_shared(ou);
    };
}

#[test, expected_failure(abort_code = armature::composite::EProposeThresholdNotMet)]
/// A type no board member may propose alone (propose_threshold 2) may not be
/// proposed inside a composite either.
fun test_propose_threshold__composite_keeps_step_threshold() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B]);
    enable_test_payload(
        &mut scenario,
        proposal::new_config(5_000, 5_000, 2, 3_600_000, 0, 0).with_composable_allowed(true),
    );
    submit_test_composite(&mut scenario, &clock);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = armature::composite::EProposeThresholdNotMet)]
/// The Composite slot's own propose_threshold applies too.
fun test_propose_threshold__composite_keeps_base_threshold() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B]);
    enable_test_payload(
        &mut scenario,
        proposal::new_config(5_000, 5_000, 0, 3_600_000, 0, 0).with_composable_allowed(true),
    );
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        ou.test_update_config<CompositePayload>(
            proposal::new_config(5_000, 5_000, 2, 3_600_000, 0, 0),
        );
        test_scenario::return_shared(ou);
    };
    submit_test_composite(&mut scenario, &clock);

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
/// A threshold a board member meets (1) still lets the member propose the
/// composite.
fun test_propose_threshold__composite_at_board_weight_passes() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000_000);

    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B]);
    enable_test_payload(
        &mut scenario,
        proposal::new_config(5_000, 5_000, 1, 3_600_000, 0, 0).with_composable_allowed(true),
    );
    submit_test_composite(&mut scenario, &clock);

    scenario.next_tx(CREATOR);
    assert!(test_scenario::has_most_recent_shared<Proposal<CompositePayload>>());

    clock.destroy_for_testing();
    scenario.end();
}

// =========================================================================
// Type-slot enforcement tests
// =========================================================================

fun create_ou_single_member_with_custom_key(scenario: &mut test_scenario::Scenario) {
    create_ou_with_members(scenario, vector[CREATOR]);
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let config = proposal::new_config(5_000, 5_000, 0, 3_600_000, 0, 0);
        ou.test_enable_type<TestPayload>(b"CustomKey".to_ascii_string(), config);
        test_scenario::return_shared(ou);
    };
}

#[test]
/// submit_proposal succeeds when the payload type has a slot; the proposal
/// records the slot's display key.
fun submit_proposal_succeeds_with_enabled_type() {
    let mut scenario = test_scenario::begin(CREATOR);
    let clock = clock::create_for_testing(scenario.ctx());

    create_ou_single_member_with_custom_key(&mut scenario);

    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal(
            &ou,
            option::none(),
            TestPayload { value: 1 },
            &clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.status().is_active());
        assert!(prop.type_key() == b"CustomKey".to_ascii_string());
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = armature::board_voting::ETypeNotEnabled)]
/// A payload type without a slot cannot be submitted, even though another type
/// is enabled on the OU. The slot is keyed by the Move type, so there is no
/// string key to spoof.
fun submit_proposal_aborts_for_type_without_slot() {
    let mut scenario = test_scenario::begin(CREATOR);
    let clock = clock::create_for_testing(scenario.ctx());

    create_ou_single_member_with_custom_key(&mut scenario);

    // AltPayload has no slot — only TestPayload does.
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal(
            &ou,
            option::none(),
            AltPayload { label: 99 },
            &clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
/// Default types are keyed by their framework payload type: a SetBoard payload
/// submits against the default "SetBoard" slot without any extra setup.
fun submit_proposal_default_type_uses_its_payload_slot() {
    let mut scenario = test_scenario::begin(CREATOR);
    let clock = clock::create_for_testing(scenario.ctx());

    create_ou_with_members(&mut scenario, vector[CREATOR]);

    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal(
            &ou,
            option::none(),
            set_board::new(vector[MEMBER_B], vector[]),
            &clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };

    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<SetBoard>>();
        assert!(prop.status().is_active());
        assert!(prop.type_key() == b"SetBoard".to_ascii_string());
        test_scenario::return_shared(prop);
    };

    clock.destroy_for_testing();
    scenario.end();
}

// === ticket_from_vote_readonly ===

/// Single-member OU with TestPayload enabled at the given cooldown; CREATOR submits
/// and votes YES, so one passed Proposal<TestPayload> is shared.
fun passed_test_proposal(scenario: &mut test_scenario::Scenario, clock: &Clock, cooldown_ms: u64) {
    create_ou_with_members(scenario, vector[CREATOR]);
    enable_test_payload(scenario, proposal::new_config(5_000, 5_000, 0, 3_600_000, 0, cooldown_ms));
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal<TestPayload>(
            &ou,
            option::none(),
            TestPayload { value: 7 },
            clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };
    vote_as(scenario, CREATOR, true, clock);
}

/// ticket_from_vote_readonly on the passed proposal; returns nothing, discharges the ticket.
fun ticket_readonly_and_discharge(scenario: &mut test_scenario::Scenario, clock: &Clock) {
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        let freeze = scenario.take_shared<EmergencyFreeze>();
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        let ticket = board_voting::ticket_from_vote_readonly(
            &ou,
            prop,
            &freeze,
            clock,
            scenario.ctx(),
        );
        assert!(ticket.ticket_payload().value == 7);
        ticket.discharge(internal::permit());
        assert!(ou.last_executed_ms<TestPayload>().is_none());
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(ou);
    };
}

#[test]
/// Two-PTB path: the read-only ticket executes the proposal and records nothing on the OU.
fun ticket_from_vote_readonly__executes_without_recording() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);

    passed_test_proposal(&mut scenario, &clock, 0);
    ticket_readonly_and_discharge(&mut scenario, &clock);

    clock.destroy_for_testing();
    scenario.end();
}

#[test]
/// The &mut OU ticket_from_vote still records the execution timestamp.
fun ticket_from_vote__records_execution() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);

    passed_test_proposal(&mut scenario, &clock, 0);
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let freeze = scenario.take_shared<EmergencyFreeze>();
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        let ticket = board_voting::ticket_from_vote(
            &mut ou,
            prop,
            &freeze,
            &clock,
            scenario.ctx(),
        );
        ticket.discharge(internal::permit());
        assert!(ou.last_executed_ms<TestPayload>() == option::some(1_000));
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(ou);
    };

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = armature::board_voting::ETypeNotEnabled)]
/// Disabling a type cancels its already-passed proposals: the enabled check is
/// repeated at execution, not only at submission.
fun ticket_from_vote__type_disabled_after_pass_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);

    passed_test_proposal(&mut scenario, &clock, 0);
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        ou.test_disable_type<TestPayload>();
        test_scenario::return_shared(ou);
    };
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let freeze = scenario.take_shared<EmergencyFreeze>();
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        let ticket = board_voting::ticket_from_vote(
            &mut ou,
            prop,
            &freeze,
            &clock,
            scenario.ctx(),
        );
        ticket.discharge(internal::permit());
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(ou);
    };

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = armature::board_voting::ECooldownRequiresMutableOU)]
/// A type whose slot carries a cooldown cannot take the read-only path.
fun ticket_from_vote_readonly__slot_cooldown_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);

    passed_test_proposal(&mut scenario, &clock, 60_000);
    ticket_readonly_and_discharge(&mut scenario, &clock);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = armature::board_voting::ECooldownRequiresMutableOU)]
/// A cooldown raised on the slot after submission blocks the read-only path even
/// though the proposal's snapshot has none: later executions check the slot, so
/// the timestamp must be recorded.
fun ticket_from_vote_readonly__slot_only_cooldown_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);

    passed_test_proposal(&mut scenario, &clock, 0);
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        ou.test_update_config<TestPayload>(
            proposal::new_config(5_000, 5_000, 0, 3_600_000, 0, 60_000),
        );
        test_scenario::return_shared(ou);
    };
    ticket_readonly_and_discharge(&mut scenario, &clock);

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = armature::board_voting::ECooldownRequiresMutableOU)]
/// A proposal submitted while the type had a cooldown keeps that cooldown in its
/// snapshot; clearing the slot's cooldown afterwards does not open the read-only path.
fun ticket_from_vote_readonly__snapshot_cooldown_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);

    passed_test_proposal(&mut scenario, &clock, 60_000);
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        ou.test_update_config<TestPayload>(proposal::new_config(5_000, 5_000, 0, 3_600_000, 0, 0));
        test_scenario::return_shared(ou);
    };
    ticket_readonly_and_discharge(&mut scenario, &clock);

    clock.destroy_for_testing();
    scenario.end();
}

// === Minted floor: proposals a retired release created ===
//
// A proposal's `minted_floor` is set at creation and never raised. Below
// MIN_SUPPORTED, only a retired release can have created it, so its votes and
// tally were counted by retired code. Current code must not vote on or execute
// it, even after the sweep raised its `min_version`; it can only expire.

/// Mark the shared TestPayload proposal as created by a retired release.
fun take_stale_minted_proposal(scenario: &test_scenario::Scenario): Proposal<TestPayload> {
    let mut prop = scenario.take_shared<Proposal<TestPayload>>();
    prop.set_proposal_minted_floor_for_testing(armature::version::stale_stamp_for_testing());
    prop
}

#[test]
fun minted_floor__new_proposal_is_minted_at_min_supported() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);
    passed_test_proposal(&mut scenario, &clock, 0);
    scenario.next_tx(CREATOR);
    {
        let prop = scenario.take_shared<Proposal<TestPayload>>();
        assert!(prop.proposal_minted_floor() == armature::version::min_supported());
        assert!(prop.proposal_minted_floor() == prop.proposal_min_version());
        test_scenario::return_shared(prop);
    };
    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = armature::version::EMintedByRetiredVersion)]
/// The laundering route: a Passed proposal from a retired release can't be
/// turned into a current-stamped ticket.
fun minted_floor__ticket_from_vote_rejects_retired_proposal() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);
    passed_test_proposal(&mut scenario, &clock, 0);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let freeze = scenario.take_shared<EmergencyFreeze>();
    let prop = take_stale_minted_proposal(&scenario);
    let _ticket = board_voting::ticket_from_vote(&mut ou, prop, &freeze, &clock, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = armature::version::EMintedByRetiredVersion)]
fun minted_floor__ticket_from_vote_readonly_rejects_retired_proposal() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);
    passed_test_proposal(&mut scenario, &clock, 0);
    scenario.next_tx(CREATOR);
    let ou = scenario.take_shared<OU>();
    let freeze = scenario.take_shared<EmergencyFreeze>();
    let prop = take_stale_minted_proposal(&scenario);
    let _ticket = board_voting::ticket_from_vote_readonly(
        &ou,
        prop,
        &freeze,
        &clock,
        scenario.ctx(),
    );
    abort
}

#[test, expected_failure(abort_code = armature::version::EMintedByRetiredVersion)]
fun minted_floor__vote_rejects_retired_proposal() {
    let mut scenario = test_scenario::begin(CREATOR);
    let clock = clock::create_for_testing(scenario.ctx());
    create_ou_with_members(&mut scenario, vector[CREATOR, MEMBER_B]);
    enable_test_payload(&mut scenario, proposal::new_config(5_000, 5_000, 0, 3_600_000, 0, 0));
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal<TestPayload>(
            &ou,
            option::none(),
            TestPayload { value: 7 },
            &clock,
            scenario.ctx(),
        );
        test_scenario::return_shared(ou);
    };
    scenario.next_tx(CREATOR);
    let ou = scenario.take_shared<OU>();
    let mut prop = take_stale_minted_proposal(&scenario);
    board_voting::vote(&mut prop, &ou, true, &clock, scenario.ctx());
    abort
}

#[test, expected_failure(abort_code = armature::version::EMintedByRetiredVersion)]
/// The sweep raises `min_version` but leaves `minted_floor` alone, so a swept
/// retired proposal is still refused at execution.
fun minted_floor__sweep_does_not_launder_retired_proposal() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);
    passed_test_proposal(&mut scenario, &clock, 0);
    scenario.next_tx(CREATOR);
    {
        let mut prop = take_stale_minted_proposal(&scenario);
        let stale = armature::version::stale_stamp_for_testing();
        prop.set_proposal_min_version_for_testing(stale);
        proposal::enforce_proposal_version(&mut prop);
        assert!(prop.proposal_min_version() == armature::version::min_supported());
        assert!(prop.proposal_minted_floor() == stale);
        test_scenario::return_shared(prop);
    };
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let freeze = scenario.take_shared<EmergencyFreeze>();
    let prop = scenario.take_shared<Proposal<TestPayload>>();
    let _ticket = board_voting::ticket_from_vote(&mut ou, prop, &freeze, &clock, scenario.ctx());
    abort
}

#[test]
/// Cleanup still works: a retired proposal can be deleted once it expires, so
/// it never blocks anything.
fun minted_floor__retired_proposal_can_still_expire() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1_000);
    passed_test_proposal(&mut scenario, &clock, 0);
    scenario.next_tx(CREATOR);
    {
        let prop = take_stale_minted_proposal(&scenario);
        // passed at 1_000, no delay, 1-hour expiry
        clock.set_for_testing(1_000 + 3_600_000);
        proposal::delete_expired_proposal(prop, &clock);
    };
    clock.destroy_for_testing();
    scenario.end();
}
