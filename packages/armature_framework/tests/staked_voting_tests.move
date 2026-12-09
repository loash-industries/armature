/// Staked governance: `governance::GovernanceConfig::Staked`, `staked_voting`
/// and the staked rules in `proposal`, `ou`, `composite`, `admin_ops`,
/// `lifecycle_ops` and `external_execution`. Follows the "Framework" list of
/// the design doc's "Verification before launch".
///
/// Fixture: a staked OU governed by SUI, its scope's TotalStake, and delegates
/// D1..Dn with the amounts each test asks for, all staked by HOLDER in epoch 0
/// and aged in by `staking::min_stake_epochs()` epoch boundaries.
///
/// Times are set relative to `t0`, the time of the clock a test creates: from
/// sui 1.84 a test Clock starts at the scenario's time, which each
/// transaction advances by 1 ms, not at 0.
#[test_only]
module armature::staked_voting_tests;

use armature::admin_ops;
use armature::board_voting;
use armature::capability_vault::CapabilityVault;
use armature::charter::Charter;
use armature::composite::{Self, CompositeFrame};
use armature::composite_payload::CompositePayload;
use armature::emergency::EmergencyFreeze;
use armature::enable_bypass_type;
use armature::enable_proposal_type::EnableProposalType;
use armature::encrypted_entry;
use armature::external_execution;
use armature::governance;
use armature::lifecycle_ops;
use armature::ou::{Self, OU};
use armature::permissions;
use armature::proposal::{Self, Proposal, ProposalConfig};
use armature::set_board::SetBoard;
use armature::set_staked_params::{Self, SetStakedParams};
use armature::spawn_ou::{Self, SpawnOU};
use armature::staked_voting;
use armature::transfer_assets::TransferAssets;
use armature::update_metadata::{Self, UpdateMetadata};
use armature::update_proposal_config::{Self, UpdateProposalConfig};
use armature_staking::staking::{Self, Delegate, DelegateCap, Stake, StakingRegistry, TotalStake};
use std::internal;
use std::string;
use std::type_name;
use sui::clock::{Self, Clock};
use sui::coin;
use sui::sui::SUI;
use sui::test_scenario::{Self as ts, Scenario};

const CREATOR: address = @0xA;
const HOLDER: address = @0xB0;
const EXEC: address = @0xE0;
const OUTSIDER: address = @0xF0;
/// Freeze admin named in SpawnOU payloads.
const FREEZE_ADMIN: address = @0xFA;

const DAY: u64 = 86_400_000;
const WEEK: u64 = 604_800_000;

/// Test payload type, enabled on the fixture OU as "Payload".
public struct Payload has drop, store {}

public fun payload(): Payload { Payload {} }

/// A second coin, for wrong-coin checks.
public struct OTHER has drop {}

/// A type to bypass-enable.
public struct Bypassed has drop, store {}

// === Fixture ===

public fun delegate_addr(i: u64): address {
    vector[@0xD1, @0xD2, @0xD3, @0xD4, @0xD5][i]
}

public fun cfg(quorum: u16, threshold: u16, delay: u64, early: bool): ProposalConfig {
    proposal::new_config(quorum, threshold, 0, WEEK, delay, 0).with_early_pass(early)
}

fun registry_id(): ID { ts::most_recent_id_shared<StakingRegistry>().destroy_some() }

public fun take_delegate(sc: &Scenario, scope: ID, owner: address): Delegate<SUI> {
    let addr = staking::delegate_address<SUI>(registry_id(), scope, owner);
    sc.take_shared_by_id<Delegate<SUI>>(object::id_from_address(addr))
}

public fun take_total(sc: &Scenario, scope: ID): TotalStake<SUI> {
    let addr = staking::total_stake_address<SUI>(registry_id(), scope);
    sc.take_shared_by_id<TotalStake<SUI>>(object::id_from_address(addr))
}

/// A staked OU (coin SUI) with the given parameters, "Payload" enabled under
/// `payload_config`, and one delegate per entry of `amounts` (D1, D2, ...),
/// each staked that amount by HOLDER in epoch 0. Returns in epoch 3, when the
/// stakes count, in a fresh transaction from CREATOR.
public fun setup_full(
    min_quorum: u64,
    min_vote_power: u64,
    min_propose_bps: u16,
    executors: vector<address>,
    amounts: vector<u64>,
    payload_config: ProposalConfig,
): (Scenario, ID) {
    let mut sc = ts::begin(CREATOR);
    staking::init_for_testing(sc.ctx());
    sc.next_tx(CREATOR);
    let ou_id = ou::create(
        &governance::init_staked<SUI>(min_quorum, min_vote_power, min_propose_bps, executors),
        string::utf8(b"Staked"),
        string::utf8(b""),
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::init_scope<SUI>(&mut reg, ou_id);
        ts::return_shared(reg);
        let mut ou = sc.take_shared<OU>();
        ou.test_enable_type<Payload>(b"Payload".to_ascii_string(), payload_config);
        ts::return_shared(ou);
    };
    let mut i = 0;
    while (i < amounts.length()) {
        sc.next_tx(delegate_addr(i));
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::register_delegate<SUI>(&mut reg, ou_id, sc.ctx());
        ts::return_shared(reg);
        i = i + 1;
    };
    i = 0;
    while (i < amounts.length()) {
        sc.next_tx(HOLDER);
        let mut d = take_delegate(&sc, ou_id, delegate_addr(i));
        let mut t = take_total(&sc, ou_id);
        let c = coin::mint_for_testing<SUI>(amounts[i], sc.ctx());
        staking::stake(&mut d, &mut t, c, sc.ctx());
        ts::return_shared(d);
        ts::return_shared(t);
        i = i + 1;
    };
    let mut e = 0u64;
    while (e < staking::min_stake_epochs()) {
        sc.next_epoch(CREATOR);
        e = e + 1;
    };
    sc.next_tx(CREATOR);
    (sc, ou_id)
}

/// Staking for an OU created elsewhere (e.g. by `org`): create the registry,
/// the scope's TotalStake, one delegate per entry of `amounts` (D1, D2, ...),
/// each staked that amount by HOLDER, then age the stakes in. Returns in a
/// fresh transaction from CREATOR. For dependent packages, which cannot name
/// `armature_staking` directly.
public fun stake_for_scope(sc: &mut Scenario, scope: ID, amounts: vector<u64>) {
    sc.next_tx(CREATOR);
    staking::init_for_testing(sc.ctx());
    sc.next_tx(CREATOR);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::init_scope<SUI>(&mut reg, scope);
        ts::return_shared(reg);
    };
    let mut i = 0;
    while (i < amounts.length()) {
        sc.next_tx(delegate_addr(i));
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::register_delegate<SUI>(&mut reg, scope, sc.ctx());
        ts::return_shared(reg);
        i = i + 1;
    };
    i = 0;
    while (i < amounts.length()) {
        sc.next_tx(HOLDER);
        let mut d = take_delegate(sc, scope, delegate_addr(i));
        let mut t = take_total(sc, scope);
        let c = coin::mint_for_testing<SUI>(amounts[i], sc.ctx());
        staking::stake(&mut d, &mut t, c, sc.ctx());
        ts::return_shared(d);
        ts::return_shared(t);
        i = i + 1;
    };
    let mut e = 0u64;
    while (e < staking::min_stake_epochs()) {
        sc.next_epoch(CREATOR);
        e = e + 1;
    };
    sc.next_tx(CREATOR);
}

/// The sender's DelegateCap.
public fun take_cap(sc: &Scenario): DelegateCap { sc.take_from_sender<DelegateCap>() }

/// D1 600, D2 300, D3 100 (total 1000); min_quorum 1, min_vote_power 1,
/// min_propose_bps 1, executor EXEC; Payload at quorum 10%, threshold 50%,
/// no delay, no early pass.
public fun setup(): (Scenario, ID) {
    setup_full(1, 1, 1, vector[EXEC], vector[600, 300, 100], cfg(1_000, 5_000, 0, false))
}

/// Submit a Payload proposal as delegate `who`.
public fun submit(sc: &mut Scenario, ou_id: ID, who: address, clock: &Clock) {
    sc.next_tx(who);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let d = take_delegate(sc, ou_id, who);
    let cap = sc.take_from_sender<DelegateCap>();
    let t = take_total(sc, ou_id);
    staked_voting::submit_proposal<Payload, SUI>(
        &ou,
        &d,
        &cap,
        &t,
        option::none(),
        Payload {},
        clock,
        sc.ctx(),
    );
    ts::return_shared(ou);
    ts::return_shared(d);
    ts::return_shared(t);
    sc.return_to_sender(cap);
}

/// Vote on the latest Payload proposal as delegate `who`.
public fun vote(sc: &mut Scenario, ou_id: ID, who: address, approve: bool, clock: &Clock) {
    sc.next_tx(who);
    let mut prop = sc.take_shared<Proposal<Payload>>();
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let d = take_delegate(sc, ou_id, who);
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d, &cap, approve, clock, sc.ctx());
    ts::return_shared(prop);
    ts::return_shared(ou);
    ts::return_shared(d);
    sc.return_to_sender(cap);
}

/// A request for `ou_id` carrying exactly `bits`.
fun req_with<P>(ou_id: ID, bits: u64): proposal::ExecutionRequest<P> {
    proposal::new_permitted_request_for_testing<P>(ou_id, object::id_from_address(@0x1), bits)
}

fun status_is_active(sc: &Scenario): bool {
    let prop = sc.take_shared<Proposal<Payload>>();
    let active = prop.status().is_active();
    ts::return_shared(prop);
    active
}

fun take_stake_for(sc: &Scenario, delegate_id: ID): Stake<SUI> {
    let ids = ts::ids_for_sender<Stake<SUI>>(sc);
    let mut i = 0;
    while (i < ids.length()) {
        let s = sc.take_from_sender_by_id<Stake<SUI>>(ids[i]);
        if (staking::stake_delegate(&s) == delegate_id) return s;
        sc.return_to_sender(s);
        i = i + 1;
    };
    abort 0
}

// === Creation and defaults ===

#[test]
fun staked_ou_has_own_scope_and_staked_defaults() {
    let (mut sc, ou_id) = setup();
    let ou = sc.take_shared<OU>();
    let gov = ou.governance();
    assert!(ou.is_staked());
    assert!(gov.staked_scope() == ou_id);
    assert!(gov.staked_coin() == type_name::with_defining_ids<SUI>());
    assert!(gov.executors() == vector[EXEC]);
    assert!(!ou.is_type_enabled<SetBoard>());
    assert!(ou.is_type_enabled<SetStakedParams>());
    assert!(!ou.is_type_enabled<SpawnOU>());
    assert!(!ou.is_type_enabled<TransferAssets>());
    let admin = ou.type_config<UpdateProposalConfig>();
    assert!(admin.quorum() == ou::staked_admin_turnout_bps());
    assert!(admin.approval_threshold() == 8_000);
    assert!(admin.execution_delay_ms() == 2 * DAY);
    assert!(!admin.early_pass());
    let meta = ou.type_config<UpdateMetadata>();
    assert!(meta.quorum() == 1_000 && meta.approval_threshold() == 5_000);
    assert!(meta.execution_delay_ms() == DAY && meta.expiry_ms() == WEEK);
    assert!(!ou.is_governance_member(CREATOR));
    ts::return_shared(ou);
    sc.end();
}

#[test, expected_failure(abort_code = governance::EInvalidExecutors)]
fun seventeen_executors_refused() {
    let mut executors = vector[];
    let mut i = 0u64;
    while (i < 17) {
        executors.push_back(sui::address::from_u256((i + 1) as u256));
        i = i + 1;
    };
    governance::init_staked<SUI>(1, 1, 1, executors);
}

#[test, expected_failure(abort_code = governance::EZeroMinQuorum)]
fun zero_min_quorum_refused() {
    governance::init_staked<SUI>(0, 1, 1, vector[]);
}

#[test, expected_failure(abort_code = governance::EInvalidMinProposeBps)]
fun zero_min_propose_bps_refused() {
    governance::init_staked<SUI>(1, 1, 0, vector[]);
}

#[test, expected_failure(abort_code = governance::EZeroMinVotePower)]
fun zero_min_vote_power_refused() {
    governance::init_staked<SUI>(1, 0, 1, vector[]);
}

#[test, expected_failure(abort_code = ou::EStakedSubOU)]
fun staked_subou_refused() {
    let mut sc = ts::begin(CREATOR);
    let (_subou, _cap) = ou::create_subou_for_testing(
        &governance::init_staked<SUI>(1, 1, 1, vector[]),
        string::utf8(b"Sub"),
        string::utf8(b""),
        sc.ctx(),
    );
    abort 0
}

// === Snapshot weights ===

#[test]
fun total_snapshot_weight_is_scope_total_including_delegates_below_min_vote_power() {
    let (mut sc, ou_id) = setup_full(
        1,
        150,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, false),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    sc.next_tx(CREATOR);
    {
        let prop = sc.take_shared<Proposal<Payload>>();
        assert!(prop.total_snapshot_weight() == 1_000);
        assert!(prop.is_staked_proposal());
        assert!(prop.snapshot_epoch() == staking::min_stake_epochs());
        assert!(prop.snapshot_min_vote_power() == 150);
        ts::return_shared(prop);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = proposal::EBelowMinVotePower)]
fun delegate_below_min_vote_power_cannot_vote() {
    let (mut sc, ou_id) = setup_full(
        1,
        150,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, false),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD3, true, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::EBelowMinVotePower)]
fun delegate_below_min_vote_power_cannot_propose() {
    let (mut sc, ou_id) = setup_full(
        1,
        150,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, false),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD3, &clock);
    abort 0
}

#[test]
fun proposer_at_exactly_min_propose_share_may_submit() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        3_000,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, false),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD2, &clock); // 300 / 1000 = 30%
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = staked_voting::EBelowMinProposeShare)]
fun proposer_below_min_propose_share_refused() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        3_000,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, false),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD3, &clock); // 10% < 30%
    abort 0
}

#[test, expected_failure(abort_code = proposal::EAlreadyVoted)]
fun same_delegate_cannot_vote_twice() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD3, true, &clock);
    vote(&mut sc, ou_id, @0xD3, false, &clock);
    abort 0
}

#[test]
fun redelegation_mid_vote_and_late_stake_do_not_count() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    // HOLDER moves D1's stake to D2 after the snapshot, and stakes 5000 more to D3.
    sc.next_tx(HOLDER);
    {
        let mut d1 = take_delegate(&sc, ou_id, @0xD1);
        let mut d2 = take_delegate(&sc, ou_id, @0xD2);
        let mut d3 = take_delegate(&sc, ou_id, @0xD3);
        let mut t = take_total(&sc, ou_id);
        let mut s = take_stake_for(&sc, object::id(&d1));
        staking::redelegate(&mut s, &mut d1, &mut d2, sc.ctx());
        staking::stake(&mut d3, &mut t, coin::mint_for_testing<SUI>(5_000, sc.ctx()), sc.ctx());
        sc.return_to_sender(s);
        ts::return_shared(d1);
        ts::return_shared(d2);
        ts::return_shared(d3);
        ts::return_shared(t);
    };
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    vote(&mut sc, ou_id, @0xD2, true, &clock);
    vote(&mut sc, ou_id, @0xD3, false, &clock);
    sc.next_tx(CREATOR);
    {
        let prop = sc.take_shared<Proposal<Payload>>();
        // Snapshot weights: D1 600 + D2 300 YES, D3 100 NO. Nothing counted twice.
        assert!(prop.yes_weight() == 900);
        assert!(prop.no_weight() == 100);
        assert!(prop.total_snapshot_weight() == 1_000);
        ts::return_shared(prop);
    };
    clock.destroy_for_testing();
    sc.end();
}

// === Coin and scope checks ===

#[test, expected_failure(abort_code = staked_voting::EWrongCoin)]
fun delegate_of_other_coin_aborts() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    sc.next_tx(OUTSIDER);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::register_delegate<OTHER>(&mut reg, ou_id, sc.ctx());
        ts::return_shared(reg);
    };
    sc.next_tx(OUTSIDER);
    let mut prop = sc.take_shared<Proposal<Payload>>();
    let ou = sc.take_shared<OU>();
    let addr = staking::delegate_address<OTHER>(registry_id(), ou_id, OUTSIDER);
    let d = sc.take_shared_by_id<Delegate<OTHER>>(object::id_from_address(addr));
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d, &cap, true, &clock, sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::EWrongScope)]
fun delegate_of_other_scope_aborts() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    let other_scope = object::id_from_address(@0x5C0);
    sc.next_tx(OUTSIDER);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::register_delegate<SUI>(&mut reg, other_scope, sc.ctx());
        ts::return_shared(reg);
    };
    sc.next_tx(OUTSIDER);
    let mut prop = sc.take_shared<Proposal<Payload>>();
    let ou = sc.take_shared<OU>();
    let d = take_delegate(&sc, other_scope, OUTSIDER);
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d, &cap, true, &clock, sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::ECapMismatch)]
fun cap_of_other_delegate_aborts() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    sc.next_tx(@0xD1);
    let mut prop = sc.take_shared<Proposal<Payload>>();
    let ou = sc.take_shared<OU>();
    let d2 = take_delegate(&sc, ou_id, @0xD2);
    let cap1 = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d2, &cap1, true, &clock, sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staked_voting::EWrongScope)]
fun total_of_other_scope_aborts_on_submit() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    let other_scope = object::id_from_address(@0x5C0);
    sc.next_tx(@0xD1);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::init_scope<SUI>(&mut reg, other_scope);
        ts::return_shared(reg);
    };
    sc.next_tx(@0xD1);
    let ou = sc.take_shared<OU>();
    let d = take_delegate(&sc, ou_id, @0xD1);
    let cap = sc.take_from_sender<DelegateCap>();
    let t = take_total(&sc, other_scope);
    staked_voting::submit_proposal<Payload, SUI>(
        &ou,
        &d,
        &cap,
        &t,
        option::none(),
        Payload {},
        &clock,
        sc.ctx(),
    );
    abort 0
}

#[test]
fun stake_in_another_ou_does_not_change_this_ous_total() {
    let (mut sc, ou_id) = setup();
    let other_scope = object::id_from_address(@0x5C0);
    sc.next_tx(HOLDER);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::init_scope<SUI>(&mut reg, other_scope);
        staking::register_delegate<SUI>(&mut reg, other_scope, sc.ctx());
        ts::return_shared(reg);
    };
    sc.next_tx(HOLDER);
    {
        let mut d = take_delegate(&sc, other_scope, HOLDER);
        let mut t = take_total(&sc, other_scope);
        staking::stake(&mut d, &mut t, coin::mint_for_testing<SUI>(9_000, sc.ctx()), sc.ctx());
        ts::return_shared(d);
        ts::return_shared(t);
    };
    sc.next_tx(CREATOR);
    let t = take_total(&sc, ou_id);
    assert!(staking::total_power(&t) == 1_000);
    ts::return_shared(t);
    sc.end();
}

// === Quorum, deadline, finalize ===

#[test]
fun without_early_pass_a_winning_tally_stays_active_until_finalized_at_the_deadline() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, DAY, false),
    );
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    vote(&mut sc, ou_id, @0xD2, true, &clock);
    sc.next_tx(CREATOR);
    assert!(status_is_active(&sc));
    // Finalized five days late: the clock still starts at the deadline.
    clock.set_for_testing(t0 + WEEK + 5 * DAY);
    sc.next_tx(OUTSIDER);
    {
        let mut prop = sc.take_shared<Proposal<Payload>>();
        let ou = sc.take_shared<OU>();
        staked_voting::finalize(&mut prop, &ou, &clock);
        assert!(prop.status().is_passed());
        assert!(prop.passed_at_ms() == option::some(t0 + WEEK));
        ts::return_shared(prop);
        ts::return_shared(ou);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = proposal::EVotingNotEnded)]
fun finalize_before_deadline_aborts() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    sc.next_tx(OUTSIDER);
    let mut prop = sc.take_shared<Proposal<Payload>>();
    let ou = sc.take_shared<OU>();
    staked_voting::finalize(&mut prop, &ou, &clock);
    abort 0
}

#[test, expected_failure(abort_code = proposal::ENotPassing)]
fun tally_meeting_quorum_but_not_min_quorum_does_not_pass() {
    // min_quorum 1500 tokens, more than all stake: quorum 10% is met, min_quorum is not.
    let (mut sc, ou_id) = setup_full(
        1_500,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true),
    );
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    vote(&mut sc, ou_id, @0xD2, true, &clock);
    vote(&mut sc, ou_id, @0xD3, true, &clock);
    sc.next_tx(CREATOR);
    assert!(status_is_active(&sc)); // no early pass either
    clock.set_for_testing(t0 + WEEK);
    sc.next_tx(OUTSIDER);
    let mut prop = sc.take_shared<Proposal<Payload>>();
    let ou = sc.take_shared<OU>();
    staked_voting::finalize(&mut prop, &ou, &clock);
    abort 0
}

#[test]
fun set_staked_params_does_not_move_minimums_of_open_proposals() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    sc.next_tx(CREATOR);
    {
        let mut ou = sc.take_shared<OU>();
        let r = req_with<Payload>(ou_id, permissions::type_admin());
        ou.set_staked_params(500, 7, 9, vector[], &r);
        proposal::consume_execution_request_for_testing(r);
        assert!(ou.governance().min_quorum() == 500);
        assert!(ou.governance().min_vote_power() == 7);
        assert!(ou.governance().min_propose_bps() == 9);
        assert!(ou.governance().executors() == vector[]);
        ts::return_shared(ou);
        let prop = sc.take_shared<Proposal<Payload>>();
        assert!(prop.snapshot_min_quorum() == 1);
        assert!(prop.snapshot_min_vote_power() == 1);
        ts::return_shared(prop);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test]
fun set_staked_params_handler_applies_payload() {
    let (mut sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let ticket = proposal::new_standalone_ticket_for_testing(
        ou_id,
        object::id_from_address(@0x1),
        set_staked_params::new(10, 2, 5, vector[EXEC, OUTSIDER]),
        0,
        0,
    );
    admin_ops::execute_set_staked_params(&mut ou, ticket);
    assert!(ou.governance().min_quorum() == 10);
    assert!(ou.governance().executors() == vector[EXEC, OUTSIDER]);
    ts::return_shared(ou);
    sc.end();
}

#[test, expected_failure(abort_code = governance::EZeroMinQuorum)]
fun set_staked_params_refuses_zero_min_quorum() {
    let (sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::type_admin());
    ou.set_staked_params(0, 1, 1, vector[], &r);
    abort 0
}

// === Early pass ===

#[test]
fun early_pass_triggers_at_exactly_threshold_of_total_and_not_one_unit_below() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[499, 1, 500],
        cfg(1_000, 5_000, 0, true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock); // 499 YES of 1000: one unit short
    sc.next_tx(CREATOR);
    assert!(status_is_active(&sc));
    vote(&mut sc, ou_id, @0xD2, true, &clock); // 500 YES: certain
    sc.next_tx(CREATOR);
    {
        let prop = sc.take_shared<Proposal<Payload>>();
        assert!(prop.status().is_passed());
        assert!(prop.passed_at_ms() == option::some(t0));
        ts::return_shared(prop);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test]
fun early_pass_never_triggers_while_quorum_is_unmet() {
    // quorum 60%: 500 YES of 1000 is half of all stake but only 50% turnout.
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[499, 1, 500],
        cfg(6_000, 5_000, 0, true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD3, true, &clock);
    sc.next_tx(CREATOR);
    assert!(status_is_active(&sc));
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = proposal::ENotActive)]
fun early_passed_proposal_takes_no_more_votes() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    vote(&mut sc, ou_id, @0xD2, false, &clock);
    abort 0
}

#[test]
fun vote_early_pass_and_ticket_in_one_transaction() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    sc.next_tx(@0xD1);
    {
        let mut prop = sc.take_shared<Proposal<Payload>>();
        let mut ou = sc.take_shared<OU>();
        let freeze = sc.take_shared<EmergencyFreeze>();
        let d = take_delegate(&sc, ou_id, @0xD1);
        let cap = sc.take_from_sender<DelegateCap>();
        staked_voting::vote(&mut prop, &ou, &d, &cap, true, &clock, sc.ctx());
        let ticket = staked_voting::ticket_from_vote<Payload, SUI>(
            &mut ou,
            prop,
            &d,
            &cap,
            &freeze,
            &clock,
            sc.ctx(),
        );
        assert!(ticket.ticket_yes_weight() == 600);
        assert!(ticket.ticket_total_snapshot_weight() == 1_000);
        ticket.discharge(internal::permit<Payload>());
        ts::return_shared(ou);
        ts::return_shared(freeze);
        ts::return_shared(d);
        sc.return_to_sender(cap);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test]
fun composite_early_pass_only_if_every_step_allows_it() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true).with_composable_allowed(true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    {
        let mut ou = sc.take_shared<OU>();
        let base = ou.type_config<CompositePayload>();
        ou.test_update_config<CompositePayload>(base.with_early_pass(true));
        ts::return_shared(ou);
    };
    // Payload (early) + UpdateMetadata (not early): no early pass.
    submit_composite_of(&mut sc, ou_id, true, &clock);
    sc.next_tx(CREATOR);
    {
        let prop = sc.take_shared<Proposal<CompositePayload>>();
        assert!(!prop.config().early_pass());
        ts::return_shared(prop);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test]
fun composite_of_early_pass_steps_may_pass_early() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true).with_composable_allowed(true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    {
        let mut ou = sc.take_shared<OU>();
        let base = ou.type_config<CompositePayload>();
        ou.test_update_config<CompositePayload>(base.with_early_pass(true));
        ts::return_shared(ou);
    };
    submit_composite_of(&mut sc, ou_id, false, &clock);
    sc.next_tx(CREATOR);
    {
        let prop = sc.take_shared<Proposal<CompositePayload>>();
        assert!(prop.config().early_pass());
        ts::return_shared(prop);
    };
    clock.destroy_for_testing();
    sc.end();
}

/// Wrapping a step in a composite doesn't lower its `propose_threshold`: the
/// effective config takes the highest of the base and every step, so D1
/// (weight 600) can't submit a composite whose Payload step asks for 601.
#[test, expected_failure(abort_code = staked_voting::EProposeThresholdNotMet)]
fun composite_keeps_a_step_propose_threshold() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        proposal::new_config(1_000, 5_000, 601, WEEK, 0, 0).with_composable_allowed(true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit_composite_of(&mut sc, ou_id, false, &clock);
    abort 0
}

#[test]
fun composite_effective_propose_threshold_is_the_highest_step() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        proposal::new_config(1_000, 5_000, 600, WEEK, 0, 0).with_composable_allowed(true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit_composite_of(&mut sc, ou_id, false, &clock);
    sc.next_tx(CREATOR);
    {
        let prop = sc.take_shared<Proposal<CompositePayload>>();
        assert!(prop.config().propose_threshold() == 600);
        ts::return_shared(prop);
    };
    clock.destroy_for_testing();
    sc.end();
}

/// Submit a composite as D1: a Payload step, plus an UpdateMetadata step if
/// `with_metadata`.
fun submit_composite_of(sc: &mut Scenario, ou_id: ID, with_metadata: bool, clock: &Clock) {
    sc.next_tx(@0xD1);
    let ou = sc.take_shared<OU>();
    let mut frame = composite::new_frame(ou_id, sc.ctx());
    composite::add_step(&mut frame, &ou, Payload {});
    if (with_metadata) {
        composite::add_step(&mut frame, &ou, update_metadata::new(string::utf8(b"ipfs://x")));
    };
    let d = take_delegate(sc, ou_id, @0xD1);
    let cap = sc.take_from_sender<DelegateCap>();
    let t = take_total(sc, ou_id);
    staked_voting::submit_composite<SUI>(&ou, frame, &d, &cap, &t, option::none(), clock, sc.ctx());
    ts::return_shared(ou);
    ts::return_shared(d);
    ts::return_shared(t);
    sc.return_to_sender(cap);
}

#[test]
fun update_proposal_config_without_early_pass_keeps_it_and_with_it_sets_it() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true),
    );
    let mut ou = sc.take_shared<OU>();
    let keep = update_proposal_config::new(
        b"Payload".to_ascii_string(),
        option::some(2_000),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
    );
    admin_ops::execute_update_proposal_config(
        &mut ou,
        proposal::new_standalone_ticket_for_testing(
            ou_id,
            object::id_from_address(@0x1),
            keep,
            0,
            0,
        ),
    );
    assert!(ou.type_config<Payload>().quorum() == 2_000);
    assert!(ou.type_config<Payload>().early_pass());
    let off = update_proposal_config::new(
        b"Payload".to_ascii_string(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
    ).with_early_pass(false);
    admin_ops::execute_update_proposal_config(
        &mut ou,
        proposal::new_standalone_ticket_for_testing(
            ou_id,
            object::id_from_address(@0x2),
            off,
            0,
            0,
        ),
    );
    assert!(!ou.type_config<Payload>().early_pass());
    ts::return_shared(ou);
    sc.end();
}

// === Execution eligibility ===

#[test]
fun designated_executor_executes_a_passed_proposal() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[EXEC],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    sc.next_tx(EXEC);
    {
        let prop = sc.take_shared<Proposal<Payload>>();
        let mut ou = sc.take_shared<OU>();
        let freeze = sc.take_shared<EmergencyFreeze>();
        let ticket = staked_voting::ticket_from_vote_by_executor(
            &mut ou,
            prop,
            &freeze,
            &clock,
            sc.ctx(),
        );
        ticket.discharge(internal::permit<Payload>());
        ts::return_shared(ou);
        ts::return_shared(freeze);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test]
/// A staked ticket carries its type's borrow IDs (an empty list would mean no
/// ID restriction, so dropping them here would widen a pinned type).
fun staked_ticket_carries_borrow_ids() {
    let ids = vector[object::id_from_address(@0x77)];
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[EXEC],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true).with_borrow_ids(ids),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    sc.next_tx(EXEC);
    {
        let prop = sc.take_shared<Proposal<Payload>>();
        let mut ou = sc.take_shared<OU>();
        let freeze = sc.take_shared<EmergencyFreeze>();
        let ticket = staked_voting::ticket_from_vote_by_executor(
            &mut ou,
            prop,
            &freeze,
            &clock,
            sc.ctx(),
        );
        assert!(ticket.ticket_request(internal::permit<Payload>()).req_borrow_ids() == ids);
        ticket.discharge(internal::permit<Payload>());
        ts::return_shared(ou);
        ts::return_shared(freeze);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = proposal::ENotEligible)]
fun address_not_in_executor_list_cannot_execute() {
    let (mut sc, ou_id) = setup_full(
        1,
        1,
        1,
        vector[EXEC],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    sc.next_tx(OUTSIDER);
    let prop = sc.take_shared<Proposal<Payload>>();
    let mut ou = sc.take_shared<OU>();
    let freeze = sc.take_shared<EmergencyFreeze>();
    let _t = staked_voting::ticket_from_vote_by_executor(&mut ou, prop, &freeze, &clock, sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = proposal::ENotEligible)]
fun delegate_below_min_vote_power_cannot_execute() {
    let (mut sc, ou_id) = setup_full(
        1,
        150,
        1,
        vector[],
        vector[600, 300, 100],
        cfg(1_000, 5_000, 0, true),
    );
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    sc.next_tx(@0xD3);
    let prop = sc.take_shared<Proposal<Payload>>();
    let mut ou = sc.take_shared<OU>();
    let freeze = sc.take_shared<EmergencyFreeze>();
    let d = take_delegate(&sc, ou_id, @0xD3);
    let cap = sc.take_from_sender<DelegateCap>();
    let _t = staked_voting::ticket_from_vote<Payload, SUI>(
        &mut ou,
        prop,
        &d,
        &cap,
        &freeze,
        &clock,
        sc.ctx(),
    );
    abort 0
}

// === Composite end to end ===

#[test]
fun composite_passes_and_runs_its_pipeline_on_a_staked_ou() {
    let (mut sc, ou_id) = setup();
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    sc.next_tx(@0xD1);
    {
        let ou = sc.take_shared<OU>();
        let mut frame = composite::new_frame(ou_id, sc.ctx());
        composite::add_step(&mut frame, &ou, update_metadata::new(string::utf8(b"ipfs://new")));
        let d = take_delegate(&sc, ou_id, @0xD1);
        let cap = sc.take_from_sender<DelegateCap>();
        let t = take_total(&sc, ou_id);
        staked_voting::submit_composite<SUI>(
            &ou,
            frame,
            &d,
            &cap,
            &t,
            option::none(),
            &clock,
            sc.ctx(),
        );
        ts::return_shared(ou);
        ts::return_shared(d);
        ts::return_shared(t);
        sc.return_to_sender(cap);
    };
    sc.next_tx(@0xD1);
    {
        let mut prop = sc.take_shared<Proposal<CompositePayload>>();
        let ou = sc.take_shared<OU>();
        let d = take_delegate(&sc, ou_id, @0xD1);
        let cap = sc.take_from_sender<DelegateCap>();
        staked_voting::vote(&mut prop, &ou, &d, &cap, true, &clock, sc.ctx());
        ts::return_shared(prop);
        ts::return_shared(ou);
        ts::return_shared(d);
        sc.return_to_sender(cap);
    };
    clock.set_for_testing(t0 + WEEK);
    sc.next_tx(OUTSIDER);
    {
        let mut prop = sc.take_shared<Proposal<CompositePayload>>();
        let ou = sc.take_shared<OU>();
        staked_voting::finalize(&mut prop, &ou, &clock);
        ts::return_shared(prop);
        ts::return_shared(ou);
    };
    clock.set_for_testing(t0 + WEEK + DAY); // the 1-day execution delay
    sc.next_tx(@0xD1);
    {
        let prop = sc.take_shared<Proposal<CompositePayload>>();
        let mut ou = sc.take_shared<OU>();
        let mut frame = sc.take_shared<CompositeFrame>();
        let freeze = sc.take_shared<EmergencyFreeze>();
        let mut charter = sc.take_shared<Charter>();
        let d = take_delegate(&sc, ou_id, @0xD1);
        let cap = sc.take_from_sender<DelegateCap>();
        let ticket = staked_voting::ticket_from_vote<CompositePayload, SUI>(
            &mut ou,
            prop,
            &d,
            &cap,
            &freeze,
            &clock,
            sc.ctx(),
        );
        let pipeline = composite::begin_pipeline(&ou, &frame, ticket);
        let (step, pipeline) = composite::advance_step<UpdateMetadata>(
            &mut ou,
            &mut frame,
            pipeline,
            &freeze,
            &clock,
        );
        admin_ops::execute_update_metadata(&mut charter, step);
        composite::finalize_pipeline(pipeline);
        ts::return_shared(ou);
        ts::return_shared(frame);
        ts::return_shared(freeze);
        ts::return_shared(charter);
        ts::return_shared(d);
        sc.return_to_sender(cap);
    };
    clock.destroy_for_testing();
    sc.end();
}

// === Expiry and receipts ===

#[test, expected_failure(abort_code = proposal::ENotExpired)]
fun winning_unfinalized_proposal_cannot_be_deleted_at_the_deadline() {
    let (mut sc, ou_id) = setup();
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    clock.set_for_testing(t0 + WEEK);
    sc.next_tx(OUTSIDER);
    let prop = sc.take_shared<Proposal<Payload>>();
    proposal::delete_expired_proposal(prop, &clock);
    abort 0
}

#[test]
fun winning_unfinalized_proposal_expires_when_its_window_closes() {
    let (mut sc, ou_id) = setup();
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    clock.set_for_testing(t0 + 2 * WEEK); // deadline + delay 0 + expiry
    sc.next_tx(OUTSIDER);
    let prop = sc.take_shared<Proposal<Payload>>();
    proposal::delete_expired_proposal(prop, &clock);
    clock.destroy_for_testing();
    sc.end();
}

#[test]
fun losing_proposal_expires_at_the_deadline() {
    let (mut sc, ou_id) = setup();
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, false, &clock);
    clock.set_for_testing(t0 + WEEK);
    sc.next_tx(OUTSIDER);
    let prop = sc.take_shared<Proposal<Payload>>();
    proposal::delete_expired_proposal(prop, &clock);
    clock.destroy_for_testing();
    sc.end();
}

#[test]
fun receipt_is_reclaimable_after_the_deadline() {
    let (mut sc, ou_id) = setup();
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD2, false, &clock);
    clock.set_for_testing(t0 + WEEK);
    sc.next_tx(@0xD2);
    {
        let mut prop = sc.take_shared<Proposal<Payload>>();
        let cap = sc.take_from_sender<DelegateCap>();
        let delegate_id = staking::cap_delegate(&cap);
        assert!(prop.has_receipt(delegate_id));
        staked_voting::reclaim_receipt(&mut prop, &cap, &clock);
        assert!(!prop.has_receipt(delegate_id));
        ts::return_shared(prop);
        sc.return_to_sender(cap);
    };
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = proposal::EReceiptLocked)]
fun receipt_is_locked_before_the_deadline() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD2, false, &clock);
    sc.next_tx(@0xD2);
    let mut prop = sc.take_shared<Proposal<Payload>>();
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::reclaim_receipt(&mut prop, &cap, &clock);
    abort 0
}

// === Config floors ===

#[test]
fun staked_admin_config_at_forty_percent_turnout_is_accepted() {
    // On Board, 40% x 80% = 32% would fail the whole-board rule.
    let (sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::type_admin());
    let name = type_name::with_defining_ids<UpdateProposalConfig>();
    let config = proposal::new_config(4_000, 8_000, 0, WEEK, 2 * DAY, 0).with_permissions(
        permissions::type_admin(),
    );
    ou.update_proposal_config(name, config, &r);
    proposal::consume_execution_request_for_testing(r);
    ts::return_shared(ou);
    sc.end();
}

#[test, expected_failure(abort_code = ou::EStakedAdminFloor)]
fun staked_admin_config_below_forty_percent_quorum_refused() {
    let (sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::type_admin());
    let name = type_name::with_defining_ids<UpdateProposalConfig>();
    let config = proposal::new_config(3_999, 8_000, 0, WEEK, 2 * DAY, 0).with_permissions(
        permissions::type_admin(),
    );
    ou.update_proposal_config(name, config, &r);
    abort 0
}

#[test, expected_failure(abort_code = ou::EStakedAdminFloor)]
fun staked_admin_config_with_short_delay_refused() {
    let (sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::type_admin());
    let name = type_name::with_defining_ids<EnableProposalType>();
    let config = proposal::new_config(4_000, 8_000, 0, WEEK, 2 * DAY - 1, 0).with_permissions(
        permissions::type_admin(),
    );
    ou.update_proposal_config(name, config, &r);
    abort 0
}

#[test, expected_failure(abort_code = ou::EStakedAdminFloor)]
fun staked_admin_config_with_early_pass_refused() {
    let (sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::type_admin());
    let name = type_name::with_defining_ids<SetStakedParams>();
    let config = proposal::new_config(4_000, 8_000, 0, WEEK, 2 * DAY, 0)
        .with_permissions(permissions::type_admin())
        .with_early_pass(true);
    ou.update_proposal_config(name, config, &r);
    abort 0
}

#[test, expected_failure(abort_code = ou::EStakedExpiryTooLong)]
fun staked_config_longer_than_thirteen_days_refused() {
    let (sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::type_admin());
    let name = type_name::with_defining_ids<Payload>();
    let config = proposal::new_config(1_000, 5_000, 0, ou::staked_max_expiry_ms() + 1, 0, 0);
    ou.update_proposal_config(name, config, &r);
    abort 0
}

#[test, expected_failure(abort_code = ou::EWrongGovernanceType)]
fun board_roster_type_cannot_be_enabled_on_a_staked_ou() {
    let (sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::type_admin());
    ou.enable_proposal_type<SetBoard, Payload>(
        b"SetBoard".to_ascii_string(),
        proposal::new_config(1_000, 5_000, 0, WEEK, 0, 0),
        &r,
    );
    abort 0
}

#[test, expected_failure(abort_code = ou::EWrongGovernanceType)]
fun set_staked_params_cannot_be_enabled_on_a_board_ou() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = ou::create(
        &governance::init_board(vector[CREATOR]),
        string::utf8(b"Board"),
        string::utf8(b""),
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::type_admin());
    ou.enable_proposal_type<SetStakedParams, Payload>(
        b"SetStakedParams".to_ascii_string(),
        proposal::new_config(8_000, 10_000, 0, WEEK, 0, 0),
        &r,
    );
    abort 0
}

// === EnableBypassType execution floor (32% on staked) ===

fun bypass_ticket(
    ou_id: ID,
    yes: u64,
    total: u64,
): proposal::ExecutionTicket<enable_bypass_type::EnableBypassType> {
    proposal::new_standalone_ticket_for_testing(
        ou_id,
        object::id_from_address(@0x1),
        enable_bypass_type::new(
            b"Bypassed".to_ascii_string(),
            type_name::with_defining_ids<Bypassed>(),
            proposal::new_config(1_000, 5_000, 0, WEEK, 0, 0),
        ),
        yes,
        total,
    )
}

#[test]
fun bypass_floor_passes_at_exactly_thirty_two_percent_of_total_stake() {
    let (mut sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let mut vault = sc.take_shared<CapabilityVault>();
    external_execution::execute_enable_bypass_type<Bypassed>(
        &mut ou,
        &mut vault,
        bypass_ticket(ou_id, 320, 1_000),
        sc.ctx(),
    );
    assert!(ou.is_type_enabled<Bypassed>());
    ts::return_shared(ou);
    ts::return_shared(vault);
    sc.end();
}

#[test, expected_failure(abort_code = external_execution::EApprovalFloorNotMet)]
fun bypass_floor_refuses_one_unit_below_thirty_two_percent() {
    let (mut sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let mut vault = sc.take_shared<CapabilityVault>();
    external_execution::execute_enable_bypass_type<Bypassed>(
        &mut ou,
        &mut vault,
        bypass_ticket(ou_id, 319, 1_000),
        sc.ctx(),
    );
    abort 0
}

// === Board entry points refuse a staked OU ===

#[test, expected_failure(abort_code = governance::ENotBoardGovernance)]
fun board_submit_proposal_aborts_on_staked_ou() {
    let (mut sc, _) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    let ou = sc.take_shared<OU>();
    board_voting::submit_proposal(&ou, option::none(), Payload {}, &clock, sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = governance::ENotBoardGovernance)]
fun board_submit_vote_execute_aborts_on_staked_ou() {
    let (mut sc, _) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    let mut ou = sc.take_shared<OU>();
    let freeze = sc.take_shared<EmergencyFreeze>();
    let _t = board_voting::submit_vote_execute(
        &mut ou,
        option::none(),
        Payload {},
        &freeze,
        &clock,
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = governance::ENotBoardGovernance)]
fun board_vote_aborts_on_staked_proposal() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    submit(&mut sc, ou_id, @0xD1, &clock);
    sc.next_tx(@0xD1);
    let mut prop = sc.take_shared<Proposal<Payload>>();
    let ou = sc.take_shared<OU>();
    board_voting::vote(&mut prop, &ou, true, &clock, sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = governance::ENotBoardGovernance)]
fun board_composite_aborts_on_staked_ou() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    let ou = sc.take_shared<OU>();
    let mut frame = composite::new_frame(ou_id, sc.ctx());
    composite::add_step(&mut frame, &ou, update_metadata::new(string::utf8(b"x")));
    composite::submit_composite(&ou, frame, option::none(), &clock, sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = governance::ENotBoardGovernance)]
fun propose_update_proposal_config_aborts_on_staked_ou() {
    let (mut sc, _) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    let ou = sc.take_shared<OU>();
    let payload = update_proposal_config::new(
        b"Payload".to_ascii_string(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
    );
    admin_ops::propose_update_proposal_config(&ou, option::none(), payload, &clock, sc.ctx());
    abort 0
}

#[test]
fun staked_update_proposal_config_submission_works() {
    let (mut sc, ou_id) = setup();
    let clock = clock::create_for_testing(sc.ctx());
    sc.next_tx(@0xD1);
    {
        let ou = sc.take_shared<OU>();
        let d = take_delegate(&sc, ou_id, @0xD1);
        let cap = sc.take_from_sender<DelegateCap>();
        let t = take_total(&sc, ou_id);
        let payload = update_proposal_config::new(
            b"Payload".to_ascii_string(),
            option::some(2_000),
            option::none(),
            option::none(),
            option::none(),
            option::none(),
            option::none(),
            option::none(),
        );
        admin_ops::propose_update_proposal_config_staked<SUI>(
            &ou,
            &d,
            &cap,
            &t,
            option::none(),
            payload,
            &clock,
            sc.ctx(),
        );
        ts::return_shared(ou);
        ts::return_shared(d);
        ts::return_shared(t);
        sc.return_to_sender(cap);
    };
    sc.next_tx(CREATOR);
    let prop = sc.take_shared<Proposal<UpdateProposalConfig>>();
    assert!(prop.config().quorum() == ou::staked_admin_turnout_bps());
    ts::return_shared(prop);
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = governance::ENotBoardGovernance)]
fun encrypted_entry_aborts_on_staked_ou() {
    let (mut sc, _) = setup();
    let mut ou = sc.take_shared<OU>();
    encrypted_entry::publish_entry(&mut ou, string::utf8(b"loc"), string::utf8(b"desc"), sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = governance::ENotBoardGovernance)]
fun roster_mutator_aborts_on_staked_ou() {
    let (sc, ou_id) = setup();
    let mut ou = sc.take_shared<OU>();
    let r = req_with<Payload>(ou_id, permissions::board_set());
    ou.set_board_governance(vector[OUTSIDER], vector[], &r);
    abort 0
}

// === SpawnOU and the scope ===

fun spawn(sc: &mut Scenario, ou_id: ID, init: governance::GovernanceTypeInit): ID {
    let mut ou = sc.take_shared_by_id<OU>(ou_id);
    ou.enable_transfer_assets_for_testing();
    let ticket = proposal::new_standalone_ticket_for_testing(
        ou_id,
        object::id_from_address(@0x1),
        spawn_ou::new(init, string::utf8(b"Next"), string::utf8(b""), FREEZE_ADMIN),
        0,
        0,
    );
    lifecycle_ops::execute_spawn_ou(&mut ou, ticket, sc.ctx());
    let successor = ou.status().successor_ou_id();
    ts::return_shared(ou);
    successor
}

#[test]
fun spawn_ou_freeze_cap_goes_to_payload_admin_not_executor() {
    let (mut sc, ou_id) = setup();
    // OUTSIDER sends the execution; the payload names FREEZE_ADMIN.
    sc.next_tx(OUTSIDER);
    let successor = spawn(&mut sc, ou_id, governance::init_staked<SUI>(1, 1, 1, vector[]));
    sc.next_tx(FREEZE_ADMIN);
    let cap = sc.take_from_sender<armature::emergency::FreezeAdminCap>();
    assert!(cap.admin_cap_ou_id() == successor);
    sc.return_to_sender(cap);
    assert!(!ts::has_most_recent_for_address<armature::emergency::FreezeAdminCap>(OUTSIDER));
    sc.end();
}

#[test]
fun staked_successor_with_same_coin_keeps_the_scope() {
    let (mut sc, ou_id) = setup();
    let successor = spawn(&mut sc, ou_id, governance::init_staked<SUI>(1, 1, 1, vector[]));
    sc.next_tx(CREATOR);
    let next = sc.take_shared_by_id<OU>(successor);
    assert!(next.governance().staked_scope() == ou_id);
    ts::return_shared(next);
    // Existing stakes vote there with no restake: D1's delegate is in that scope.
    let d = take_delegate(&sc, ou_id, @0xD1);
    assert!(staking::delegate_scope(&d) == ou_id);
    ts::return_shared(d);
    sc.end();
}

#[test]
fun staked_successor_with_other_coin_gets_its_own_scope() {
    let (mut sc, ou_id) = setup();
    let successor = spawn(&mut sc, ou_id, governance::init_staked<OTHER>(1, 1, 1, vector[]));
    sc.next_tx(CREATOR);
    let next = sc.take_shared_by_id<OU>(successor);
    assert!(next.governance().staked_scope() == successor);
    ts::return_shared(next);
    sc.end();
}

#[test]
fun new_staked_ou_never_takes_an_existing_scope() {
    let (mut sc, ou_id) = setup();
    let other = ou::create(
        &governance::init_staked<SUI>(1, 1, 1, vector[]),
        string::utf8(b"Other"),
        string::utf8(b""),
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    let ou = sc.take_shared_by_id<OU>(other);
    assert!(ou.governance().staked_scope() == other);
    assert!(other != ou_id);
    ts::return_shared(ou);
    sc.end();
}

// === Harness reproduction: delete_expired_proposal on a winning, unfinalized proposal ===
// The localnet harness saw `delete_expired_proposal` succeed on a winning staked
// proposal. Its config was a 1-hour expiry with no execution delay, so the
// window is [deadline, deadline + 1 h); the delete landed 171.9 min after
// creation on the chain clock (the localnet clock had stalled while the
// machine slept, then caught up), i.e. after the window had closed. These
// tests pin the boundary with the same config and a mixed YES/NO tally.

const HOUR: u64 = 3_600_000;

fun setup_hour(): (Scenario, ID) {
    setup_full(
        1,
        1,
        1,
        vector[EXEC],
        vector[600, 300, 100],
        proposal::new_config(1_000, 5_000, 0, HOUR, 0, 0),
    )
}

/// Delete a winning proposal `t` ms after its creation.
fun winning_mixed_at(t: u64) {
    let (mut sc, ou_id) = setup_hour();
    let mut clock = clock::create_for_testing(sc.ctx());
    let t0 = clock.timestamp_ms();
    submit(&mut sc, ou_id, @0xD1, &clock);
    vote(&mut sc, ou_id, @0xD1, true, &clock);
    vote(&mut sc, ou_id, @0xD3, false, &clock);
    clock.set_for_testing(t0 + t);
    sc.next_tx(OUTSIDER);
    let prop = sc.take_shared<Proposal<Payload>>();
    proposal::delete_expired_proposal(prop, &clock);
    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = proposal::ENotExpired)]
fun harness_winning_proposal_refused_just_after_deadline() {
    winning_mixed_at(HOUR + 1);
}

#[test, expected_failure(abort_code = proposal::ENotExpired)]
fun harness_winning_proposal_refused_one_ms_before_window_closes() {
    winning_mixed_at(2 * HOUR - 1);
}

#[test]
fun harness_winning_proposal_deletable_when_window_closes() {
    winning_mixed_at(2 * HOUR);
}

#[test]
fun harness_winning_proposal_deletable_at_observed_chain_time() {
    // 171.9 min after creation, as on the localnet chain clock.
    winning_mixed_at(10_314_000);
}
