/// `tribe_setup::create_org` / `create_org_configured`: a staked top OU with
/// Board Officers and Members SubOUs, the controller types seeded under the
/// staked policy, and a controller proposal run end to end through
/// `staked_voting`.
#[test_only]
module armature_proposals::org_setup_tests;

use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::emergency::EmergencyFreeze;
use armature::governance;
use armature::ou::OU;
use armature::proposal::Proposal;
use armature::staked_voting;
use armature::staked_voting_tests;
use armature_proposals::controller_batch_add_members::ControllerBatchAddMembers;
use armature_proposals::controller_batch_remove_members::ControllerBatchRemoveMembers;
use armature_proposals::pause_execution::{Self, PauseSubOUExecution, UnpauseSubOUExecution};
use armature_proposals::reclaim_cap_from_subou::ReclaimCapFromSubOU;
use armature_proposals::subou_ops;
use armature_proposals::transfer_cap_to_subou::TransferCapToSubOU;
use armature_proposals::tribe_setup;
use std::string;
use sui::clock;
use sui::sui::SUI;
use sui::test_scenario::{Self as ts, Scenario};

const CREATOR: address = @0xA;
const OFFICER: address = @0xB;
const MEMBER: address = @0xC;
const OFFICER_FREEZE_ADMIN: address = @0xE;
const MEMBER_FREEZE_ADMIN: address = @0xF;
const EXEC: address = @0xE0;

const DAY: u64 = 86_400_000;
const WEEK: u64 = 604_800_000;

// === Helpers ===

fun create_org(sc: &mut Scenario, top_gov: &governance::GovernanceTypeInit): (ID, ID, ID) {
    sc.next_tx(CREATOR);
    tribe_setup::create_org(
        top_gov,
        vector[OFFICER],
        vector[MEMBER],
        string::utf8(b"Top"),
        string::utf8(b"Officers"),
        string::utf8(b"Members"),
        string::utf8(b""),
        string::utf8(b""),
        string::utf8(b""),
        OFFICER_FREEZE_ADMIN,
        MEMBER_FREEZE_ADMIN,
        sc.ctx(),
    )
}

/// A staked org governed by SUI with delegates D1 (600) and D2 (400), both
/// aged in. Returns in epoch 3, in a fresh transaction from CREATOR.
fun staked_org(): (Scenario, ID, ID) {
    let mut sc = ts::begin(CREATOR);
    let (top, officers, _members) = create_org(
        &mut sc,
        &governance::init_staked<SUI>(1, 1, 1, vector[EXEC]),
    );
    staked_voting_tests::stake_for_scope(&mut sc, top, vector[600, 400]);
    (sc, top, officers)
}

fun top_control_id(sc: &mut Scenario, top: ID): ID {
    sc.next_tx(CREATOR);
    let ou = sc.take_shared_by_id<OU>(top);
    let vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let id = vault.ids_for_type<SubOUControl>()[0];
    ts::return_shared(vault);
    ts::return_shared(ou);
    id
}

fun vote_pause(sc: &mut Scenario, top: ID, who: address, clock: &clock::Clock) {
    sc.next_tx(who);
    let mut prop = sc.take_shared<Proposal<PauseSubOUExecution>>();
    let ou = sc.take_shared_by_id<OU>(top);
    let d = staked_voting_tests::take_delegate(sc, top, who);
    let cap = staked_voting_tests::take_cap(sc);
    staked_voting::vote(&mut prop, &ou, &d, &cap, true, clock, sc.ctx());
    ts::return_shared(prop);
    ts::return_shared(ou);
    ts::return_shared(d);
    sc.return_to_sender(cap);
}

// === Tests ===

#[test]
/// A staked top OU gets the controller types under the staked policy; the
/// Officers SubOU keeps the Board single-vote policy.
fun staked_org_seeds_staked_controller_policy() {
    let mut sc = ts::begin(CREATOR);
    let (top, officers, members) = create_org(
        &mut sc,
        &governance::init_staked<SUI>(1, 1, 1, vector[EXEC]),
    );
    sc.next_tx(CREATOR);
    let top_ou = sc.take_shared_by_id<OU>(top);
    let off_ou = sc.take_shared_by_id<OU>(officers);
    let mem_ou = sc.take_shared_by_id<OU>(members);
    assert!(top_ou.is_staked() && !off_ou.is_staked() && !mem_ou.is_staked());

    let pause = top_ou.type_config<PauseSubOUExecution>();
    assert!(pause.quorum() == 1_000 && pause.approval_threshold() == 8_000);
    assert!(pause.execution_delay_ms() == DAY && pause.expiry_ms() == WEEK);
    assert!(top_ou.type_config<ControllerBatchAddMembers>().quorum() == 1_000);
    assert!(top_ou.type_config<ControllerBatchRemoveMembers>().quorum() == 1_000);
    assert!(top_ou.type_config<UnpauseSubOUExecution>().quorum() == 5_000);
    assert!(top_ou.type_config<ReclaimCapFromSubOU>().quorum() == 5_000);
    assert!(top_ou.type_config<TransferCapToSubOU>().quorum() == 5_000);

    assert!(off_ou.type_config<PauseSubOUExecution>().quorum() == 1);
    assert!(off_ou.type_config<PauseSubOUExecution>().execution_delay_ms() == 0);
    assert!(!mem_ou.is_type_enabled<PauseSubOUExecution>());

    ts::return_shared(top_ou);
    ts::return_shared(off_ou);
    ts::return_shared(mem_ou);
    sc.end();
}

#[test]
/// A Board top OU through `create_org` gets exactly what `create_tribe` gives.
fun board_org_matches_create_tribe() {
    let mut sc = ts::begin(CREATOR);
    let (o_top, _, _) = create_org(&mut sc, &governance::init_board(vector[CREATOR]));
    sc.next_tx(CREATOR);
    let (t_top, _, _) = tribe_setup::create_tribe(
        vector[CREATOR],
        vector[OFFICER],
        vector[MEMBER],
        string::utf8(b"Top"),
        string::utf8(b"Officers"),
        string::utf8(b"Members"),
        string::utf8(b""),
        string::utf8(b""),
        string::utf8(b""),
        OFFICER_FREEZE_ADMIN,
        MEMBER_FREEZE_ADMIN,
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    let o = sc.take_shared_by_id<OU>(o_top);
    let t = sc.take_shared_by_id<OU>(t_top);
    assert!(o.type_config<PauseSubOUExecution>() == t.type_config<PauseSubOUExecution>());
    assert!(o.type_config<TransferCapToSubOU>() == t.type_config<TransferCapToSubOU>());
    assert!(
        o.type_config<ControllerBatchAddMembers>() == t.type_config<ControllerBatchAddMembers>(),
    );
    assert!(o.type_config<PauseSubOUExecution>().quorum() == 1);
    ts::return_shared(o);
    ts::return_shared(t);
    sc.end();
}

#[test]
/// Delegates of a staked top OU pause its Officers SubOU: submit, vote, wait
/// for the deadline, finalize, wait out the 1-day delay, execute.
fun staked_org_pauses_officers_through_staked_voting() {
    let (mut sc, top, officers) = staked_org();
    let control_id = top_control_id(&mut sc, top);
    let mut clock = clock::create_for_testing(sc.ctx());
    // From sui 1.84 a test Clock starts at the scenario's time, not 0.
    let t0 = clock.timestamp_ms();

    // D1 submits.
    let d1 = staked_voting_tests::delegate_addr(0);
    let d2 = staked_voting_tests::delegate_addr(1);
    sc.next_tx(d1);
    {
        let ou = sc.take_shared_by_id<OU>(top);
        let d = staked_voting_tests::take_delegate(&sc, top, d1);
        let cap = staked_voting_tests::take_cap(&sc);
        let t = staked_voting_tests::take_total(&sc, top);
        staked_voting::submit_proposal<PauseSubOUExecution, SUI>(
            &ou,
            &d,
            &cap,
            &t,
            option::none(),
            pause_execution::new_pause(control_id),
            &clock,
            sc.ctx(),
        );
        ts::return_shared(ou);
        ts::return_shared(d);
        ts::return_shared(t);
        sc.return_to_sender(cap);
    };
    vote_pause(&mut sc, top, d1, &clock);
    vote_pause(&mut sc, top, d2, &clock);

    // Decided at the deadline, then the 1-day delay.
    clock.set_for_testing(t0 + WEEK);
    sc.next_tx(CREATOR);
    {
        let mut prop = sc.take_shared<Proposal<PauseSubOUExecution>>();
        let ou = sc.take_shared_by_id<OU>(top);
        staked_voting::finalize(&mut prop, &ou, &clock);
        assert!(prop.status().is_passed());
        ts::return_shared(prop);
        ts::return_shared(ou);
    };
    clock.set_for_testing(t0 + WEEK + DAY);

    sc.next_tx(d1);
    {
        let mut ou = sc.take_shared_by_id<OU>(top);
        let prop = sc.take_shared<Proposal<PauseSubOUExecution>>();
        let d = staked_voting_tests::take_delegate(&sc, top, d1);
        let cap = staked_voting_tests::take_cap(&sc);
        let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
        let mut vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
        let mut off_ou = sc.take_shared_by_id<OU>(officers);
        let ticket = staked_voting::ticket_from_vote(
            &mut ou,
            prop,
            &d,
            &cap,
            &freeze,
            &clock,
            sc.ctx(),
        );
        subou_ops::execute_pause_subou_execution(&mut vault, &mut off_ou, ticket, sc.ctx());
        assert!(off_ou.is_controller_paused());
        ts::return_shared(off_ou);
        ts::return_shared(vault);
        ts::return_shared(freeze);
        ts::return_shared(ou);
        ts::return_shared(d);
        sc.return_to_sender(cap);
    };

    clock.destroy_for_testing();
    sc.end();
}
