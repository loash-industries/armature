/// ARMATURE-45: one abort test per gated function, part 4 (staked governance:
/// `staked_voting`, the staked `admin_ops` entry points and
/// `ou::set_staked_params`). See `version_gate_tests` for the conventions.
/// The staking package is immutable and has no gate; it is not covered here.
#[test_only]
module armature::version_gate_tests_staked;

use armature::admin_ops;
use armature::composite;
use armature::emergency::EmergencyFreeze;
use armature::ou::OU;
use armature::permissions;
use armature::proposal::{Self, Proposal};
use armature::set_staked_params;
use armature::staked_voting;
use armature::staked_voting_tests::{Self as fixture, Payload, take_delegate, take_total};
use armature::update_proposal_config;
use armature::version;
use armature::version_gate_tests::retired;
use armature_staking::staking::DelegateCap;
use sui::clock;
use sui::sui::SUI;
use sui::test_scenario::Scenario;

const D1: address = @0xD1;

fun retired_ou(sc: &Scenario): OU {
    let mut ou = sc.take_shared<OU>();
    ou.set_min_version_for_testing(retired());
    ou
}

fun retired_proposal(sc: &Scenario): Proposal<Payload> {
    let mut prop = sc.take_shared<Proposal<Payload>>();
    prop.set_proposal_min_version_for_testing(retired());
    prop
}

/// The staked fixture with one live Payload proposal, in a fresh transaction from D1.
fun with_proposal(): (Scenario, ID) {
    let (mut sc, ou_id) = fixture::setup();
    let clock = clock::create_for_testing(sc.ctx());
    fixture::submit(&mut sc, ou_id, D1, &clock);
    clock.destroy_for_testing();
    sc.next_tx(D1);
    (sc, ou_id)
}

fun upc_payload(): update_proposal_config::UpdateProposalConfig {
    update_proposal_config::new(
        b"Payload".to_ascii_string(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
    )
}

// === staked_voting ===

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun submit_proposal_retired_staked_voting() {
    let (mut sc, ou_id) = fixture::setup();
    sc.next_tx(D1);
    let clock = clock::create_for_testing(sc.ctx());
    let ou = retired_ou(&sc);
    let d = take_delegate(&sc, ou_id, D1);
    let cap = sc.take_from_sender<DelegateCap>();
    let t = take_total(&sc, ou_id);
    staked_voting::submit_proposal<Payload, SUI>(
        &ou,
        &d,
        &cap,
        &t,
        option::none(),
        fixture::payload(),
        &clock,
        sc.ctx(),
    );
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun submit_composite_retired_staked_voting() {
    let (mut sc, ou_id) = fixture::setup();
    sc.next_tx(D1);
    let clock = clock::create_for_testing(sc.ctx());
    let frame = composite::new_frame(ou_id, sc.ctx());
    let ou = retired_ou(&sc);
    let d = take_delegate(&sc, ou_id, D1);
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
    abort
}

/// The proposal's floor is raised; it is checked before the (live) OU.
#[test, expected_failure(abort_code = version::EVersionRetired)]
fun vote_retired_staked_voting() {
    let (mut sc, ou_id) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let mut prop = retired_proposal(&sc);
    let ou = sc.take_shared<OU>();
    let d = take_delegate(&sc, ou_id, D1);
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d, &cap, true, &clock, sc.ctx());
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun finalize_retired() {
    let (mut sc, _) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let mut prop = retired_proposal(&sc);
    let ou = sc.take_shared<OU>();
    staked_voting::finalize(&mut prop, &ou, &clock);
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun reclaim_receipt_retired() {
    let (mut sc, _) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let mut prop = retired_proposal(&sc);
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::reclaim_receipt(&mut prop, &cap, &clock);
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun ticket_from_vote_retired_staked_voting() {
    let (mut sc, ou_id) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let prop = sc.take_shared<Proposal<Payload>>();
    let freeze = sc.take_shared<EmergencyFreeze>();
    let mut ou = retired_ou(&sc);
    let d = take_delegate(&sc, ou_id, D1);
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
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun ticket_from_vote_readonly_retired_staked_voting() {
    let (mut sc, ou_id) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let prop = sc.take_shared<Proposal<Payload>>();
    let freeze = sc.take_shared<EmergencyFreeze>();
    let ou = retired_ou(&sc);
    let d = take_delegate(&sc, ou_id, D1);
    let cap = sc.take_from_sender<DelegateCap>();
    let _t = staked_voting::ticket_from_vote_readonly<Payload, SUI>(
        &ou,
        prop,
        &d,
        &cap,
        &freeze,
        &clock,
        sc.ctx(),
    );
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun ticket_from_vote_by_executor_retired() {
    let (mut sc, _) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let prop = sc.take_shared<Proposal<Payload>>();
    let freeze = sc.take_shared<EmergencyFreeze>();
    let mut ou = retired_ou(&sc);
    let _t = staked_voting::ticket_from_vote_by_executor(&mut ou, prop, &freeze, &clock, sc.ctx());
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun ticket_from_vote_by_executor_readonly_retired() {
    let (mut sc, _) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let prop = sc.take_shared<Proposal<Payload>>();
    let freeze = sc.take_shared<EmergencyFreeze>();
    let ou = retired_ou(&sc);
    let _t = staked_voting::ticket_from_vote_by_executor_readonly(
        &ou,
        prop,
        &freeze,
        &clock,
        sc.ctx(),
    );
    abort
}

// === admin_ops and ou ===

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun propose_update_proposal_config_staked_retired() {
    let (mut sc, ou_id) = fixture::setup();
    sc.next_tx(D1);
    let clock = clock::create_for_testing(sc.ctx());
    let ou = retired_ou(&sc);
    let d = take_delegate(&sc, ou_id, D1);
    let cap = sc.take_from_sender<DelegateCap>();
    let t = take_total(&sc, ou_id);
    admin_ops::propose_update_proposal_config_staked<SUI>(
        &ou,
        &d,
        &cap,
        &t,
        option::none(),
        upc_payload(),
        &clock,
        sc.ctx(),
    );
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun execute_set_staked_params_retired() {
    let (sc, ou_id) = fixture::setup();
    let mut ou = retired_ou(&sc);
    let ticket = proposal::new_standalone_ticket_for_testing(
        ou_id,
        object::id_from_address(@0x1),
        set_staked_params::new(1, 1, 1, vector[]),
        0,
        0,
    );
    admin_ops::execute_set_staked_params(&mut ou, ticket);
    abort
}

#[test, expected_failure(abort_code = version::EVersionRetired)]
fun set_staked_params_retired() {
    let (sc, ou_id) = fixture::setup();
    let mut ou = retired_ou(&sc);
    let r = proposal::new_permitted_request_for_testing<Payload>(
        ou_id,
        object::id_from_address(@0x1),
        permissions::type_admin(),
    );
    ou.set_staked_params(1, 1, 1, vector[], &r);
    abort
}

// === Minted floor (proposals a retired release created) ===

fun stale_minted_proposal(sc: &Scenario): Proposal<Payload> {
    let mut prop = sc.take_shared<Proposal<Payload>>();
    prop.set_proposal_minted_floor_for_testing(version::stale_stamp_for_testing());
    prop
}

#[test, expected_failure(abort_code = version::EMintedByRetiredVersion)]
fun vote_rejects_retired_minted_proposal_staked_voting() {
    let (mut sc, ou_id) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let mut prop = stale_minted_proposal(&sc);
    let ou = sc.take_shared<OU>();
    let d = take_delegate(&sc, ou_id, D1);
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d, &cap, true, &clock, sc.ctx());
    abort
}

#[test, expected_failure(abort_code = version::EMintedByRetiredVersion)]
fun finalize_rejects_retired_minted_proposal_staked_voting() {
    let (mut sc, _ou_id) = with_proposal();
    let clock = clock::create_for_testing(sc.ctx());
    let mut prop = stale_minted_proposal(&sc);
    let ou = sc.take_shared<OU>();
    staked_voting::finalize(&mut prop, &ou, &clock);
    abort
}
