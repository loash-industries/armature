/// The checks `staked_voting` shares with `board_voting`, exercised through
/// the staked entry points: which types an OU takes and when, whose proposal
/// an OU may vote on or execute, the freeze, the pauses, the execution delay
/// and window, the cooldown and the read-only execute variants. Each has a
/// Board twin in `board_voting_tests`, `proposal_tests`, `freeze_path_tests`
/// or `controller_tests`. Ends with a staked migration from SpawnOU to
/// TransferAssets.
///
/// Fixture: `staked_voting_tests::setup_full` (D1 600, D2 300, D3 100 of SUI,
/// executor EXEC) with this module's `Guarded` type enabled under the config
/// each test names.
///
/// Times are set relative to `t0`, the time of the clock a test creates: from
/// sui 1.84 a test Clock starts at the scenario's time, which each
/// transaction advances by 1 ms, not at 0.
#[test_only]
module armature::staked_guard_tests;

use armature::capability_vault::CapabilityVault;
use armature::emergency::{Self, EmergencyFreeze, FreezeAdminCap};
use armature::enable_proposal_type::{Self, EnableProposalType};
use armature::governance;
use armature::lifecycle_ops;
use armature::ou::{Self, OU};
use armature::permissions;
use armature::proposal::{Self, ExecutionTicket, Proposal, ProposalConfig};
use armature::spawn_ou::{Self, SpawnOU};
use armature::staked_voting;
use armature::staked_voting_tests as svt;
use armature::transfer_assets::{Self, TransferAssets};
use armature::treasury_vault::TreasuryVault;
use armature::update_metadata::{Self, UpdateMetadata};
use armature_staking::staking::{Self, DelegateCap, StakingRegistry};
use std::internal;
use std::string;
use std::type_name;
use sui::clock::{Self, Clock};
use sui::coin;
use sui::sui::SUI;
use sui::test_scenario::{Self as ts, Scenario};

const CREATOR: address = @0xA;
const EXEC: address = @0xE0;
const D1: address = @0xD1;
/// Registers as a delegate of the second OU only.
const LONER: address = @0xD5;
const FREEZE_ADMIN: address = @0xFA;

const DAY: u64 = 86_400_000;
const WEEK: u64 = 604_800_000;

/// Test payload type, enabled on the fixture OU as "Guarded".
public struct Guarded has drop, store {}

/// A type no OU enables.
public struct Unlisted has drop, store {}

// === Fixture ===

/// Quorum 10%, threshold 50%, 7-day voting, no delay, no cooldown.
fun base(): ProposalConfig { svt::cfg(1_000, 5_000, 0, false) }

/// `base` with a 1-day execution delay.
fun delayed(): ProposalConfig { svt::cfg(1_000, 5_000, DAY, false) }

/// `base` with a 1-day cooldown.
fun with_cooldown(): ProposalConfig { proposal::new_config(1_000, 5_000, 0, WEEK, 0, DAY) }

/// The staked fixture OU with `Guarded` enabled under `config`. Returns in a
/// fresh transaction from CREATOR, who holds the OU's FreezeAdminCap.
fun setup(config: ProposalConfig): (Scenario, ID) {
    let (mut sc, ou_id) = svt::setup_full(1, 1, 1, vector[EXEC], vector[600, 300, 100], base());
    let mut ou = sc.take_shared_by_id<OU>(ou_id);
    ou.test_enable_type<Guarded>(b"Guarded".to_ascii_string(), config);
    ts::return_shared(ou);
    sc.next_tx(CREATOR);
    (sc, ou_id)
}

/// A second staked OU on SUI with the same executor. Its scope is its own ID.
fun other_ou(sc: &mut Scenario): ID {
    sc.next_tx(CREATOR);
    let id = ou::create(
        &governance::init_staked<SUI>(1, 1, 1, vector[EXEC]),
        string::utf8(b"Other"),
        string::utf8(b""),
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    id
}

/// Submit `payload` as delegate `who`. Returns the proposal's ID, in a fresh
/// transaction from `who`.
fun submit<P: store>(sc: &mut Scenario, ou_id: ID, who: address, payload: P, clock: &Clock): ID {
    sc.next_tx(who);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let scope = ou.governance().staked_scope();
    let d = svt::take_delegate(sc, scope, who);
    let cap = sc.take_from_sender<DelegateCap>();
    let t = svt::take_total(sc, scope);
    staked_voting::submit_proposal<P, SUI>(
        &ou,
        &d,
        &cap,
        &t,
        option::none(),
        payload,
        clock,
        sc.ctx(),
    );
    ts::return_shared(ou);
    ts::return_shared(d);
    ts::return_shared(t);
    sc.return_to_sender(cap);
    sc.next_tx(who);
    ts::most_recent_id_shared<Proposal<P>>().destroy_some()
}

/// Vote YES on `prop_id` as delegate `who`, passing the OU `ou_id`.
fun vote_yes<P: store>(sc: &mut Scenario, ou_id: ID, prop_id: ID, who: address, clock: &Clock) {
    sc.next_tx(who);
    let mut prop = sc.take_shared_by_id<Proposal<P>>(prop_id);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let d = svt::take_delegate(sc, ou.governance().staked_scope(), who);
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d, &cap, true, clock, sc.ctx());
    ts::return_shared(prop);
    ts::return_shared(ou);
    ts::return_shared(d);
    sc.return_to_sender(cap);
}

fun finalize<P: store>(sc: &mut Scenario, ou_id: ID, prop_id: ID, clock: &Clock) {
    sc.next_tx(CREATOR);
    let mut prop = sc.take_shared_by_id<Proposal<P>>(prop_id);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    staked_voting::finalize(&mut prop, &ou, clock);
    ts::return_shared(prop);
    ts::return_shared(ou);
}

/// Submit `payload` as D1, vote YES with D1's 600 of 1000, and finalize at the
/// deadline, a week after the clock's current time. Leaves the clock there.
fun pass<P: store>(sc: &mut Scenario, ou_id: ID, payload: P, clock: &mut Clock): ID {
    let prop_id = submit(sc, ou_id, D1, payload, clock);
    vote_yes<P>(sc, ou_id, prop_id, D1, clock);
    let now = clock.timestamp_ms();
    clock.set_for_testing(now + WEEK);
    finalize<P>(sc, ou_id, prop_id, clock);
    prop_id
}

/// Two Guarded proposals submitted at the clock's current time, both passed
/// at the deadline, a week later. Leaves the clock there.
fun two_passed(sc: &mut Scenario, ou_id: ID, clock: &mut Clock): (ID, ID) {
    let first = submit(sc, ou_id, D1, Guarded {}, clock);
    let second = submit(sc, ou_id, D1, Guarded {}, clock);
    vote_yes<Guarded>(sc, ou_id, first, D1, clock);
    vote_yes<Guarded>(sc, ou_id, second, D1, clock);
    let now = clock.timestamp_ms();
    clock.set_for_testing(now + WEEK);
    finalize<Guarded>(sc, ou_id, first, clock);
    finalize<Guarded>(sc, ou_id, second, clock);
    (first, second)
}

/// `staked_voting::ticket_from_vote` as delegate `who`.
fun execute_as_delegate<P: store>(
    sc: &mut Scenario,
    ou_id: ID,
    prop_id: ID,
    who: address,
    clock: &Clock,
): ExecutionTicket<P> {
    sc.next_tx(who);
    let mut ou = sc.take_shared_by_id<OU>(ou_id);
    let prop = sc.take_shared_by_id<Proposal<P>>(prop_id);
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let d = svt::take_delegate(sc, ou.governance().staked_scope(), who);
    let cap = sc.take_from_sender<DelegateCap>();
    let ticket = staked_voting::ticket_from_vote<P, SUI>(
        &mut ou,
        prop,
        &d,
        &cap,
        &freeze,
        clock,
        sc.ctx(),
    );
    ts::return_shared(freeze);
    ts::return_shared(ou);
    ts::return_shared(d);
    sc.return_to_sender(cap);
    ticket
}

/// `staked_voting::ticket_from_vote_readonly` as delegate `who`.
fun execute_readonly_as_delegate<P: store>(
    sc: &mut Scenario,
    ou_id: ID,
    prop_id: ID,
    who: address,
    clock: &Clock,
): ExecutionTicket<P> {
    sc.next_tx(who);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let prop = sc.take_shared_by_id<Proposal<P>>(prop_id);
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let d = svt::take_delegate(sc, ou.governance().staked_scope(), who);
    let cap = sc.take_from_sender<DelegateCap>();
    let ticket = staked_voting::ticket_from_vote_readonly<P, SUI>(
        &ou,
        prop,
        &d,
        &cap,
        &freeze,
        clock,
        sc.ctx(),
    );
    ts::return_shared(freeze);
    ts::return_shared(ou);
    ts::return_shared(d);
    sc.return_to_sender(cap);
    ticket
}

/// `staked_voting::ticket_from_vote_by_executor` as EXEC, passing the OU `ou_id`.
fun execute_as_executor<P: store>(
    sc: &mut Scenario,
    ou_id: ID,
    prop_id: ID,
    clock: &Clock,
): ExecutionTicket<P> {
    sc.next_tx(EXEC);
    let mut ou = sc.take_shared_by_id<OU>(ou_id);
    let prop = sc.take_shared_by_id<Proposal<P>>(prop_id);
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let ticket = staked_voting::ticket_from_vote_by_executor(
        &mut ou,
        prop,
        &freeze,
        clock,
        sc.ctx(),
    );
    ts::return_shared(freeze);
    ts::return_shared(ou);
    ticket
}

/// `staked_voting::ticket_from_vote_by_executor_readonly` as EXEC.
fun execute_readonly_as_executor<P: store>(
    sc: &mut Scenario,
    ou_id: ID,
    prop_id: ID,
    clock: &Clock,
): ExecutionTicket<P> {
    sc.next_tx(EXEC);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let prop = sc.take_shared_by_id<Proposal<P>>(prop_id);
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let ticket = staked_voting::ticket_from_vote_by_executor_readonly(
        &ou,
        prop,
        &freeze,
        clock,
        sc.ctx(),
    );
    ts::return_shared(freeze);
    ts::return_shared(ou);
    ticket
}

/// Replace the config of `Guarded`'s slot, leaving open proposals as they are.
fun set_guarded_config(sc: &mut Scenario, ou_id: ID, config: ProposalConfig) {
    sc.next_tx(CREATOR);
    let mut ou = sc.take_shared_by_id<OU>(ou_id);
    ou.test_update_config<Guarded>(config);
    ts::return_shared(ou);
}

fun last_executed(sc: &mut Scenario, ou_id: ID): Option<u64> {
    sc.next_tx(CREATOR);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let last = ou.last_executed_ms<Guarded>();
    ts::return_shared(ou);
    last
}

// === Submit ===

#[test, expected_failure(abort_code = staked_voting::EOUNotActive)]
/// A Migrating OU takes only the migration-allowed type, TransferAssets.
fun submit_on_a_migrating_ou_refuses_other_types() {
    let (mut sc, ou_id) = setup(base());
    let clock = clock::create_for_testing(sc.ctx());
    {
        let mut ou = sc.take_shared_by_id<OU>(ou_id);
        ou.enable_transfer_assets_for_testing();
        let ticket = proposal::new_standalone_ticket_for_testing(
            ou_id,
            object::id_from_address(@0x1),
            spawn_ou::new(
                governance::init_staked<SUI>(1, 1, 1, vector[EXEC]),
                string::utf8(b"Next"),
                string::utf8(b""),
                FREEZE_ADMIN,
            ),
            0,
            0,
        );
        lifecycle_ops::execute_spawn_ou(&mut ou, ticket, sc.ctx());
        assert!(ou.status().is_migrating());
        ts::return_shared(ou);
    };
    submit(&mut sc, ou_id, D1, Guarded {}, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::ETypeNotEnabled)]
fun submit_refuses_a_type_the_ou_has_not_enabled() {
    let (mut sc, ou_id) = setup(base());
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, D1, Unlisted {}, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::EProposeThresholdNotMet)]
fun submit_refuses_a_proposer_one_unit_below_the_propose_threshold() {
    // D1 holds 600; the type asks for 601.
    let (mut sc, ou_id) = setup(proposal::new_config(1_000, 5_000, 601, WEEK, 0, 0));
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, D1, Guarded {}, &clock);
    abort 0
}

#[test]
fun proposer_at_exactly_the_propose_threshold_may_submit() {
    let (mut sc, ou_id) = setup(proposal::new_config(1_000, 5_000, 600, WEEK, 0, 0));
    let clock = clock::create_for_testing(sc.ctx());
    let prop_id = submit(&mut sc, ou_id, D1, Guarded {}, &clock);
    let prop = sc.take_shared_by_id<Proposal<Guarded>>(prop_id);
    assert!(prop.status().is_active());
    ts::return_shared(prop);
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = staked_voting::EFloorNotMet)]
/// No stored config can sit below the 80% floor (`ou` refuses it), so the slot
/// is put there with the test-only setter, as the Board twin does.
fun submit_refuses_enable_proposal_type_under_a_config_below_its_floor() {
    let (mut sc, ou_id) = setup(base());
    let clock = clock::create_for_testing(sc.ctx());
    {
        let mut ou = sc.take_shared_by_id<OU>(ou_id);
        ou.test_update_config<EnableProposalType>(svt::cfg(4_000, 7_999, 2 * DAY, false));
        ts::return_shared(ou);
    };
    let payload = enable_proposal_type::new(
        b"Unlisted".to_ascii_string(),
        type_name::with_defining_ids<Unlisted>(),
        base(),
    );
    submit(&mut sc, ou_id, D1, payload, &clock);
    abort 0
}

// === Vote ===

#[test, expected_failure(abort_code = staked_voting::EOUIdMismatch)]
/// A delegate of one OU cannot vote on another OU's proposal by passing its own.
fun vote_refuses_a_proposal_of_another_ou() {
    let (mut sc, ou_id) = setup(base());
    let clock = clock::create_for_testing(sc.ctx());
    let prop_id = submit(&mut sc, ou_id, D1, Guarded {}, &clock);
    let other = other_ou(&mut sc);
    // LONER is a delegate of the other OU. The check comes before the weight
    // read, so it needs no stake.
    sc.next_tx(LONER);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::init_scope<SUI>(&mut reg, other);
        staking::register_delegate<SUI>(&mut reg, other, sc.ctx());
        ts::return_shared(reg);
    };
    vote_yes<Guarded>(&mut sc, other, prop_id, LONER, &clock);
    abort 0
}

#[test, expected_failure(abort_code = proposal::EVotingClosed)]
fun vote_at_the_deadline_aborts() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    let prop_id = submit(&mut sc, ou_id, D1, Guarded {}, &clock);
    clock.set_for_testing(t0 + WEEK);
    vote_yes<Guarded>(&mut sc, ou_id, prop_id, D1, &clock);
    abort 0
}

#[test]
fun vote_at_the_epoch_limit_still_counts() {
    let (mut sc, ou_id) = setup(base());
    let clock = clock::create_for_testing(sc.ctx());
    let prop_id = submit(&mut sc, ou_id, D1, Guarded {}, &clock);
    let mut e = 0;
    while (e < staking::max_voting_epochs()) {
        sc.next_epoch(CREATOR);
        e = e + 1;
    };
    vote_yes<Guarded>(&mut sc, ou_id, prop_id, D1, &clock);
    sc.next_tx(CREATOR);
    let prop = sc.take_shared_by_id<Proposal<Guarded>>(prop_id);
    assert!(prop.yes_weight() == 600);
    ts::return_shared(prop);
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = staking::ESnapshotTooOld)]
/// One epoch past `snapshot + MAX_VOTING_EPOCHS` the weight read aborts.
/// `proposal::EVotingEpochsExceeded` sits at the same limit and comes second.
fun vote_past_the_epoch_limit_aborts_in_the_weight_read() {
    let (mut sc, ou_id) = setup(base());
    let clock = clock::create_for_testing(sc.ctx());
    let prop_id = submit(&mut sc, ou_id, D1, Guarded {}, &clock);
    let mut e = 0;
    while (e <= staking::max_voting_epochs()) {
        sc.next_epoch(CREATOR);
        e = e + 1;
    };
    vote_yes<Guarded>(&mut sc, ou_id, prop_id, D1, &clock);
    abort 0
}

// === Execute: whose proposal, which type ===

#[test, expected_failure(abort_code = staked_voting::EOUIdMismatch)]
/// An executor of two OUs cannot run one OU's passed proposal on the other.
fun execute_refuses_a_proposal_of_another_ou() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    let other = other_ou(&mut sc);
    let _t = execute_as_executor<Guarded>(&mut sc, other, prop_id, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::ETypeNotEnabled)]
fun execute_refuses_a_type_disabled_since_the_vote() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    sc.next_tx(CREATOR);
    {
        let mut ou = sc.take_shared_by_id<OU>(ou_id);
        ou.test_disable_type<Guarded>();
        ts::return_shared(ou);
    };
    let _t = execute_as_executor<Guarded>(&mut sc, ou_id, prop_id, &clock);
    abort 0
}

// === Execute: freeze and pauses ===

#[test, expected_failure(abort_code = emergency::EFrozen)]
fun execute_refuses_a_frozen_type() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    sc.next_tx(CREATOR);
    {
        let ou = sc.take_shared_by_id<OU>(ou_id);
        let mut freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
        let cap = sc.take_from_sender<FreezeAdminCap>();
        freeze.freeze_type<Guarded>(&cap, &clock);
        sc.return_to_sender(cap);
        ts::return_shared(freeze);
        ts::return_shared(ou);
    };
    let _t = execute_as_executor<Guarded>(&mut sc, ou_id, prop_id, &clock);
    abort 0
}

#[test, expected_failure(abort_code = proposal::EExecutionPaused)]
fun execute_refuses_while_execution_is_paused() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    sc.next_tx(CREATOR);
    {
        let mut ou = sc.take_shared_by_id<OU>(ou_id);
        let r = proposal::new_permitted_request_for_testing<Guarded>(
            ou_id,
            object::id_from_address(@0x1),
            permissions::pause(),
        );
        ou.set_execution_paused(true, &r);
        proposal::consume_execution_request_for_testing(r);
        ts::return_shared(ou);
    };
    let _t = execute_as_executor<Guarded>(&mut sc, ou_id, prop_id, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::EControllerPaused)]
/// No real path pauses a staked OU this way: only a SubOU has a controller,
/// and staked SubOUs are refused. A hand-built controller request stands in
/// for one, so the check is pinned for the day they are allowed.
fun execute_refuses_a_controller_paused_ou() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    sc.next_tx(CREATOR);
    {
        let mut ou = sc.take_shared_by_id<OU>(ou_id);
        let r = proposal::new_privileged_request_for_testing<Guarded>(
            ou_id,
            object::id_from_address(@0x1),
        );
        ou.set_controller_paused(true, &r);
        proposal::consume_execution_request_for_testing(r);
        ts::return_shared(ou);
    };
    let _t = execute_as_executor<Guarded>(&mut sc, ou_id, prop_id, &clock);
    abort 0
}

// === Execute: delay and window ===

#[test, expected_failure(abort_code = proposal::EDelayNotElapsed)]
fun execute_one_ms_before_the_delay_elapses_aborts() {
    let (mut sc, ou_id) = setup(delayed());
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    clock.set_for_testing(t0 + WEEK + DAY - 1);
    let _t = execute_as_delegate<Guarded>(&mut sc, ou_id, prop_id, D1, &clock);
    abort 0
}

#[test, expected_failure(abort_code = proposal::EExecutionWindowClosed)]
/// The window is `expiry_ms` long and opens when the delay elapses.
fun execute_when_the_window_closes_aborts() {
    let (mut sc, ou_id) = setup(delayed());
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    clock.set_for_testing(t0 + WEEK + DAY + WEEK);
    let _t = execute_as_delegate<Guarded>(&mut sc, ou_id, prop_id, D1, &clock);
    abort 0
}

#[test]
/// The delay runs from the deadline, whenever `finalize` is called: finalized
/// a day late, the proposal executes at once. The `&mut OU` path records the
/// execution time on the type's slot.
fun execution_delay_runs_from_the_deadline_not_from_finalize() {
    let (mut sc, ou_id) = setup(delayed());
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    let prop_id = submit(&mut sc, ou_id, D1, Guarded {}, &clock);
    vote_yes<Guarded>(&mut sc, ou_id, prop_id, D1, &clock);
    clock.set_for_testing(t0 + WEEK + DAY);
    finalize<Guarded>(&mut sc, ou_id, prop_id, &clock);
    execute_as_delegate<Guarded>(&mut sc, ou_id, prop_id, D1, &clock).discharge(
        internal::permit<Guarded>(),
    );
    assert!(last_executed(&mut sc, ou_id) == option::some(t0 + WEEK + DAY));
    clock.destroy_for_testing();
    sc.end();
}

// === Execute: cooldown ===

#[test, expected_failure(abort_code = proposal::ECooldownActive)]
fun second_execution_one_ms_inside_the_cooldown_aborts() {
    let (mut sc, ou_id) = setup(with_cooldown());
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    let (first, second) = two_passed(&mut sc, ou_id, &mut clock);
    execute_as_executor<Guarded>(&mut sc, ou_id, first, &clock).discharge(
        internal::permit<Guarded>(),
    );
    clock.set_for_testing(t0 + WEEK + DAY - 1);
    let _t = execute_as_executor<Guarded>(&mut sc, ou_id, second, &clock);
    abort 0
}

#[test]
fun second_execution_once_the_cooldown_has_elapsed_succeeds() {
    let (mut sc, ou_id) = setup(with_cooldown());
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    let (first, second) = two_passed(&mut sc, ou_id, &mut clock);
    execute_as_executor<Guarded>(&mut sc, ou_id, first, &clock).discharge(
        internal::permit<Guarded>(),
    );
    assert!(last_executed(&mut sc, ou_id) == option::some(t0 + WEEK));
    clock.set_for_testing(t0 + WEEK + DAY);
    execute_as_delegate<Guarded>(&mut sc, ou_id, second, D1, &clock).discharge(
        internal::permit<Guarded>(),
    );
    assert!(last_executed(&mut sc, ou_id) == option::some(t0 + WEEK + DAY));
    clock.destroy_for_testing();
    sc.end();
}

// === Execute: read-only variants ===

#[test]
fun readonly_execute_as_delegate_records_nothing_on_the_ou() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    execute_readonly_as_delegate<Guarded>(&mut sc, ou_id, prop_id, D1, &clock).discharge(
        internal::permit<Guarded>(),
    );
    assert!(last_executed(&mut sc, ou_id).is_none());
    clock.destroy_for_testing();
    sc.end();
}

#[test]
fun readonly_execute_by_executor_records_nothing_on_the_ou() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    execute_readonly_as_executor<Guarded>(&mut sc, ou_id, prop_id, &clock).discharge(
        internal::permit<Guarded>(),
    );
    assert!(last_executed(&mut sc, ou_id).is_none());
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = staked_voting::ECooldownRequiresMutableOU)]
/// The proposal was created under a cooldown; the slot has since dropped it.
fun readonly_execute_refuses_a_proposal_created_under_a_cooldown() {
    let (mut sc, ou_id) = setup(with_cooldown());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    set_guarded_config(&mut sc, ou_id, base());
    let _t = execute_readonly_as_delegate<Guarded>(&mut sc, ou_id, prop_id, D1, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::ECooldownRequiresMutableOU)]
/// The proposal was created with no cooldown; the slot has since gained one.
fun readonly_execute_by_executor_refuses_a_type_that_gained_a_cooldown() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());
    let prop_id = pass(&mut sc, ou_id, Guarded {}, &mut clock);
    set_guarded_config(&mut sc, ou_id, with_cooldown());
    let _t = execute_readonly_as_executor<Guarded>(&mut sc, ou_id, prop_id, &clock);
    abort 0
}

// === Migration end to end ===

#[test]
/// A staked OU migrates by its own votes: SpawnOU, then TransferAssets on the
/// Migrating OU. The successor is staked with the same coin, so it keeps the
/// scope and D1 proposes there at once, with no restake.
fun staked_ou_migrates_from_spawn_to_transfer_assets() {
    let (mut sc, ou_id) = setup(base());
    let mut clock = clock::create_for_testing(sc.ctx());

    // Both migration types are enabled ahead of the vote, under the staked
    // rules for each, and the treasury holds 500 SUI.
    let origin_treasury;
    let origin_vault;
    {
        let mut ou = sc.take_shared_by_id<OU>(ou_id);
        origin_treasury = ou.treasury_id();
        origin_vault = ou.capability_vault_id();
        ou.test_enable_type<SpawnOU>(
            b"SpawnOU".to_ascii_string(),
            svt::cfg(4_000, 8_000, 2 * DAY, false),
        );
        ou.test_enable_type<TransferAssets>(
            b"TransferAssets".to_ascii_string(),
            svt::cfg(1_000, 8_000, DAY, false),
        );
        let mut treasury = sc.take_shared_by_id<TreasuryVault>(origin_treasury);
        let funds = coin::mint_for_testing<SUI>(500, sc.ctx());
        treasury.deposit(funds, sc.ctx());
        ts::return_shared(treasury);
        ts::return_shared(ou);
    };

    // SpawnOU: vote, deadline, 2-day delay, execute.
    let spawn = spawn_ou::new(
        governance::init_staked<SUI>(1, 1, 1, vector[EXEC]),
        string::utf8(b"Next"),
        string::utf8(b""),
        FREEZE_ADMIN,
    );
    let spawn_id = pass(&mut sc, ou_id, spawn, &mut clock);
    let now = clock.timestamp_ms();
    clock.set_for_testing(now + 2 * DAY);
    sc.next_tx(D1);
    let successor;
    {
        let mut ou = sc.take_shared_by_id<OU>(ou_id);
        let prop = sc.take_shared_by_id<Proposal<SpawnOU>>(spawn_id);
        let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
        let d = svt::take_delegate(&sc, ou_id, D1);
        let cap = sc.take_from_sender<DelegateCap>();
        let ticket = staked_voting::ticket_from_vote<SpawnOU, SUI>(
            &mut ou,
            prop,
            &d,
            &cap,
            &freeze,
            &clock,
            sc.ctx(),
        );
        lifecycle_ops::execute_spawn_ou(&mut ou, ticket, sc.ctx());
        assert!(ou.status().is_migrating());
        successor = ou.status().successor_ou_id();
        ts::return_shared(freeze);
        ts::return_shared(ou);
        ts::return_shared(d);
        sc.return_to_sender(cap);
    };

    sc.next_tx(CREATOR);
    let successor_treasury;
    let successor_vault;
    {
        let next = sc.take_shared_by_id<OU>(successor);
        assert!(next.status().is_active());
        assert!(next.governance().staked_scope() == ou_id);
        successor_treasury = next.treasury_id();
        successor_vault = next.capability_vault_id();
        ts::return_shared(next);
    };

    // TransferAssets on the Migrating OU: vote, deadline, 1-day delay, execute.
    let transfer = transfer_assets::new(
        successor,
        successor_treasury,
        successor_vault,
        vector[type_name::with_original_ids<SUI>()],
        vector[],
    );
    let transfer_id = pass(&mut sc, ou_id, transfer, &mut clock);
    let now = clock.timestamp_ms();
    clock.set_for_testing(now + DAY);
    let ticket = execute_as_delegate<TransferAssets>(&mut sc, ou_id, transfer_id, D1, &clock);
    {
        let mut from = sc.take_shared_by_id<TreasuryVault>(origin_treasury);
        let from_vault = sc.take_shared_by_id<CapabilityVault>(origin_vault);
        let mut to = sc.take_shared_by_id<TreasuryVault>(successor_treasury);
        let mut moving = lifecycle_ops::begin_transfer_assets(&from, &from_vault, ticket);
        moving.transfer_coin<SUI>(&mut from, &mut to, sc.ctx());
        moving.finish_transfer_assets();
        assert!(from.balance<SUI>() == 0);
        assert!(to.balance<SUI>() == 500);
        ts::return_shared(to);
        ts::return_shared(from_vault);
        ts::return_shared(from);
    };

    // D1's stake, aged in the predecessor's scope, proposes on the successor.
    let on_successor = submit(
        &mut sc,
        successor,
        D1,
        update_metadata::new(string::utf8(b"cid")),
        &clock,
    );
    let prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(on_successor);
    assert!(prop.ou_id() == successor);
    assert!(prop.total_snapshot_weight() == 1_000);
    ts::return_shared(prop);

    clock.destroy_for_testing();
    sc.end();
}
