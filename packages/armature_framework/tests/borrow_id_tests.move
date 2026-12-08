/// Borrow IDs: `ProposalConfig.borrow_ids` pins a type's borrows to specific
/// capability instances, in addition to its borrow scope. Empty means no ID
/// restriction. The IDs ride on the request like the scope does, the vault
/// checks them on every borrow and loan, they never widen the scope, and
/// changing them is a grant only the type-admin meta-types may make.
#[test_only]
module armature::borrow_id_tests;

use armature::admin_ops;
use armature::board_voting;
use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::composite::{Self, CompositeFrame};
use armature::composite_payload::CompositePayload;
use armature::create_subou::{Self, CreateSubOU};
use armature::emergency::{EmergencyFreeze, FreezeAdminCap};
use armature::enable_proposal_type;
use armature::external_execution;
use armature::governance;
use armature::lifecycle_ops;
use armature::org;
use armature::ou::{Self, OU};
use armature::permissions;
use armature::proposal::{Self, Proposal};
use armature::spin_out_subou::{Self, SpinOutSubOU};
use armature::update_proposal_config::{Self, UpdateProposalConfig};
use std::internal;
use std::string;
use std::type_name::{Self, TypeName};
use sui::clock;
use sui::test_scenario;

const CREATOR: address = @0xA;

/// A type granted VAULT_BORROW over CapA, with borrow IDs chosen per test.
public struct Pinned has drop, store {}

/// Some other type, used as the requester in grant-rule tests.
public struct Other has drop, store {}

public struct CapA has key, store { id: UID }

public struct CapB has key, store { id: UID }

fun scope_of<T>(): vector<TypeName> { vector[type_name::with_defining_ids<T>()] }

fun pinned_name(): TypeName { type_name::with_defining_ids<Pinned>() }

fun fake_id(): ID { object::id_from_address(@0x1234) }

/// Two CapA instances and one CapB in the vault.
public struct Caps has copy, drop { a1: ID, a2: ID, b: ID }

fun create_ou(scenario: &mut test_scenario::Scenario) {
    scenario.next_tx(CREATOR);
    let init = governance::init_board(vector[CREATOR]);
    ou::create(&init, string::utf8(b"OU"), string::utf8(b""), scenario.ctx());
}

/// Store two CapA and one CapB, then enable `Pinned` with VAULT_BORROW,
/// `scope` and no borrow IDs.
fun setup(scenario: &mut test_scenario::Scenario, scope: vector<TypeName>): Caps {
    create_ou(scenario);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let mut vault = scenario.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let a1 = CapA { id: object::new(scenario.ctx()) };
    let a2 = CapA { id: object::new(scenario.ctx()) };
    let b = CapB { id: object::new(scenario.ctx()) };
    let caps = Caps { a1: object::id(&a1), a2: object::id(&a2), b: object::id(&b) };
    vault.store_cap_for_testing(a1);
    vault.store_cap_for_testing(a2);
    vault.store_cap_for_testing(b);
    let config = proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0)
        .with_permissions(permissions::vault_borrow())
        .with_borrow_scope(scope);
    ou.test_enable_type<Pinned>(b"Pinned".to_ascii_string(), config);
    test_scenario::return_shared(vault);
    test_scenario::return_shared(ou);
    caps
}

/// `setup`, then pin `Pinned` to the IDs `$pick` chooses from the stored caps.
macro fun setup_pinned(
    $scenario: &mut test_scenario::Scenario,
    $scope: vector<TypeName>,
    $pick: |Caps| -> vector<ID>,
): Caps {
    let scenario = $scenario;
    let caps = setup(scenario, $scope);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let config = ou.type_config_by_name(&pinned_name()).with_borrow_ids($pick(caps));
    ou.test_update_config<Pinned>(config);
    test_scenario::return_shared(ou);
    caps
}

/// Execute a single-vote `Pinned` ticket and run `$f` on its request and the
/// vault. The request must carry its slot's borrow IDs.
macro fun with_pinned_request(
    $scenario: &mut test_scenario::Scenario,
    $f: |&proposal::ExecutionRequest<Pinned>, &mut CapabilityVault|,
) {
    let scenario = $scenario;
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let mut vault = scenario.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);
    let ticket = board_voting::submit_vote_execute<Pinned>(
        &mut ou,
        option::none(),
        Pinned {},
        &freeze,
        &clock,
        scenario.ctx(),
    );
    let req = ticket.ticket_request(internal::permit());
    assert!(req.req_borrow_ids() == ou.type_config_by_name(&pinned_name()).borrow_ids());
    $f(req, &mut vault);
    ticket.discharge(internal::permit());
    clock.destroy_for_testing();
    test_scenario::return_shared(freeze);
    test_scenario::return_shared(vault);
    test_scenario::return_shared(ou);
}

/// A TYPE_ADMIN request of type `P`.
fun admin_req<P>(ou: &OU): proposal::ExecutionRequest<P> {
    proposal::new_permitted_request_for_testing<P>(ou.id(), fake_id(), permissions::type_admin())
}

// === The IDs ride on the request and the vault checks them ===

#[test]
/// A pinned cap can be borrowed, mutably borrowed and loaned.
fun pinned_cap_borrows_and_loans() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    with_pinned_request!(&mut scenario, |req, vault| {
        let _r: &CapA = vault.borrow_cap(caps.a1, req);
        let _m: &mut CapA = vault.borrow_cap_mut(caps.a1, req);
        let (cap, loan) = vault.loan_cap<CapA, Pinned>(caps.a1, req);
        vault.return_cap(cap, loan);
    });
    scenario.end();
}

#[test, expected_failure(abort_code = proposal::EBorrowIdDenied)]
/// Another instance of an in-scope type is out of reach when the IDs are set.
fun other_instance_of_scoped_type_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    with_pinned_request!(&mut scenario, |req, vault| {
        let _r: &CapA = vault.borrow_cap(caps.a2, req);
    });
    scenario.end();
}

#[test, expected_failure(abort_code = proposal::EBorrowIdDenied)]
fun borrow_mut_checks_ids() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    with_pinned_request!(&mut scenario, |req, vault| {
        let _m: &mut CapA = vault.borrow_cap_mut(caps.a2, req);
    });
    scenario.end();
}

#[test, expected_failure(abort_code = proposal::EBorrowIdDenied)]
fun loan_checks_ids() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    with_pinned_request!(&mut scenario, |req, vault| {
        let (cap, loan) = vault.loan_cap<CapA, Pinned>(caps.a2, req);
        vault.return_cap(cap, loan);
    });
    scenario.end();
}

#[test]
/// Empty IDs keep today's behaviour: every instance of an in-scope type.
fun empty_ids_reach_every_instance_in_scope() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |_| vector[]);
    with_pinned_request!(&mut scenario, |req, vault| {
        let _r1: &CapA = vault.borrow_cap(caps.a1, req);
        let _r2: &CapA = vault.borrow_cap(caps.a2, req);
    });
    scenario.end();
}

#[test, expected_failure(abort_code = proposal::EBorrowScopeDenied)]
/// Naming a cap's ID does not reach it when its type is outside the scope.
fun ids_never_widen_the_scope() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1, c.b]);
    with_pinned_request!(&mut scenario, |req, vault| {
        let _r: &CapB = vault.borrow_cap(caps.b, req);
    });
    scenario.end();
}

#[test]
/// IDs may pin instances of several in-scope types at once.
fun ids_across_scoped_types() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut scope = scope_of<CapA>();
    scope.append(scope_of<CapB>());
    let caps = setup_pinned!(&mut scenario, scope, |c| vector[c.a2, c.b]);
    with_pinned_request!(&mut scenario, |req, vault| {
        let _a: &CapA = vault.borrow_cap(caps.a2, req);
        let _b: &CapB = vault.borrow_cap(caps.b, req);
        assert!(!req.req_may_borrow_id(&type_name::with_defining_ids<CapA>(), caps.a1));
    });
    scenario.end();
}

#[test]
/// A privileged (controller) request ignores the IDs like it ignores the scope.
fun privileged_request_ignores_ids() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        let vault = scenario.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
        let req = proposal::new_privileged_request_for_testing<Other>(
            ou.id(),
            fake_id(),
        ).with_borrow_ids_for_testing(vector[caps.a1]);
        let _cap: &CapA = vault.borrow_cap(caps.a2, &req);
        proposal::consume_execution_request_for_testing(req);
        test_scenario::return_shared(vault);
        test_scenario::return_shared(ou);
    };
    scenario.end();
}

// === Changing the IDs is a grant ===

#[test, expected_failure(abort_code = ou::EPermissionChangeNotAllowed)]
/// A non-meta TYPE_ADMIN request may not set IDs, even though it narrows.
fun narrowing_ids_needs_meta_type() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |_| vector[]);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let req = admin_req<Other>(&ou);
    let narrowed = ou.type_config_by_name(&pinned_name()).with_borrow_ids(vector[caps.a1]);
    ou.update_proposal_config(pinned_name(), narrowed, &req);
    abort 0
}

#[test, expected_failure(abort_code = ou::EPermissionChangeNotAllowed)]
/// Clearing the IDs widens the type to every in-scope instance.
fun clearing_ids_needs_meta_type() {
    let mut scenario = test_scenario::begin(CREATOR);
    setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let req = admin_req<Other>(&ou);
    let cleared = ou.type_config_by_name(&pinned_name()).with_borrow_ids(vector[]);
    ou.update_proposal_config(pinned_name(), cleared, &req);
    abort 0
}

#[test, expected_failure(abort_code = ou::EPermissionChangeNotAllowed)]
/// Enabling a type with IDs is a grant too.
fun enable_with_ids_needs_meta_type() {
    let mut scenario = test_scenario::begin(CREATOR);
    create_ou(&mut scenario);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let req = admin_req<Other>(&ou);
    let config = proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0).with_borrow_ids(vector[
        fake_id(),
    ]);
    ou.enable_proposal_type<Pinned, Other>(b"Pinned".to_ascii_string(), config, &req);
    abort 0
}

#[test]
/// A non-meta TYPE_ADMIN request may still reconfigure a type when it leaves
/// the IDs as they are.
fun unchanged_ids_need_no_meta_type() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let req = admin_req<Other>(&ou);
    let old = ou.type_config_by_name(&pinned_name());
    let config = proposal::new_config(1, 8_000, 0, old.expiry_ms() * 2, 0, 0)
        .with_permissions(old.permissions())
        .with_borrow_scope(old.borrow_scope())
        .with_borrow_ids(old.borrow_ids());
    ou.update_proposal_config(pinned_name(), config, &req);
    assert!(ou.type_config_by_name(&pinned_name()).borrow_ids() == vector[caps.a1]);
    proposal::consume_execution_request_for_testing(req);
    test_scenario::return_shared(ou);
    scenario.end();
}

#[test]
/// The UpdateProposalConfig handler moves the pin from one instance to
/// another, and a later request reaches only the new one.
fun update_proposal_config_handler_moves_pin() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let payload = update_proposal_config::new(
            b"Pinned".to_ascii_string(),
            option::none(),
            option::none(),
            option::none(),
            option::none(),
            option::none(),
            option::none(),
            option::none(),
        ).with_borrow_ids(vector[caps.a2]);
        let ticket = proposal::new_standalone_ticket_for_testing<UpdateProposalConfig>(
            ou.id(),
            fake_id(),
            payload,
            1,
            1,
        );
        admin_ops::execute_update_proposal_config(&mut ou, ticket);
        let config = ou.type_config_by_name(&pinned_name());
        assert!(config.borrow_ids() == vector[caps.a2]);
        assert!(config.borrow_scope() == scope_of<CapA>());
        test_scenario::return_shared(ou);
    };
    with_pinned_request!(&mut scenario, |req, vault| {
        let _r: &CapA = vault.borrow_cap(caps.a2, req);
        assert!(!req.req_may_borrow_id(&type_name::with_defining_ids<CapA>(), caps.a1));
    });
    scenario.end();
}

// === Framework types ===

#[test]
/// A framework type's scope is fixed, but its IDs may be set: they only
/// narrow, so SpinOutSubOU can be pinned to one SubOUControl.
fun framework_type_may_be_pinned() {
    let mut scenario = test_scenario::begin(CREATOR);
    create_ou(&mut scenario);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let spin = type_name::with_defining_ids<SpinOutSubOU>();
    let config = proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0);
    ou.test_enable_type<SpinOutSubOU>(b"SpinOutSubOU".to_ascii_string(), config);
    let req = admin_req<UpdateProposalConfig>(&ou);
    let pinned = ou.type_config_by_name(&spin).with_borrow_ids(vector[fake_id()]);
    ou.update_proposal_config(spin, pinned, &req);
    let stored = ou.type_config_by_name(&spin);
    assert!(stored.borrow_ids() == vector[fake_id()]);
    assert!(stored.borrow_scope() == scope_of<SubOUControl>());
    proposal::consume_execution_request_for_testing(req);
    test_scenario::return_shared(ou);
    scenario.end();
}

// === ids_allow ===

#[test]
fun ids_allow_semantics() {
    let a = object::id_from_address(@0x1);
    let b = object::id_from_address(@0x2);
    assert!(proposal::ids_allow(&vector[], a));
    assert!(proposal::ids_allow(&vector[a], a));
    assert!(!proposal::ids_allow(&vector[a], b));
    assert!(proposal::ids_allow(&vector[a, b], b));
}

// === Every mint path carries the IDs ===
//
// An empty list means no ID restriction, so a path that dropped the IDs would
// widen a pinned type to every in-scope instance. Each path below runs a
// pinned type and checks its request.

/// One-member board config that passes on the proposer's vote, with no delay.
fun quick_config(): proposal::ProposalConfig {
    proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0)
}

#[test]
/// board_voting::ticket_from_vote on a shared proposal.
fun ticket_from_vote_carries_ids() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        board_voting::submit_proposal(&ou, option::none(), Pinned {}, &clock, scenario.ctx());
        test_scenario::return_shared(ou);
    };
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        let mut prop = scenario.take_shared<Proposal<Pinned>>();
        board_voting::vote(&mut prop, &ou, true, &clock, scenario.ctx());
        test_scenario::return_shared(prop);
        test_scenario::return_shared(ou);
    };
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let freeze = scenario.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
        let prop = scenario.take_shared<Proposal<Pinned>>();
        let ticket = board_voting::ticket_from_vote(
            &mut ou,
            prop,
            &freeze,
            &clock,
            scenario.ctx(),
        );
        assert!(ticket.ticket_request(internal::permit()).req_borrow_ids() == vector[caps.a1]);
        ticket.discharge(internal::permit());
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(ou);
    };
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
/// external_execution::ticket_from_cap (the bypass path).
fun ticket_from_cap_carries_ids() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    let clock = clock::create_for_testing(scenario.ctx());
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let freeze = scenario.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
        let cap = proposal::new_external_execution_cap_for_testing<Pinned>(
            ou.id(),
            scenario.ctx(),
        );
        let ticket = external_execution::ticket_from_cap(
            &cap,
            &mut ou,
            &freeze,
            option::none(),
            Pinned {},
            internal::permit(),
            &clock,
            scenario.ctx(),
        );
        assert!(ticket.ticket_request(internal::permit()).req_borrow_ids() == vector[caps.a1]);
        ticket.discharge(internal::permit());
        proposal::destroy_external_execution_cap_for_testing(cap);
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(ou);
    };
    clock.destroy_for_testing();
    scenario.end();
}

/// Build, submit and pass a composite whose steps `$add` puts in the frame.
macro fun passed_composite(
    $scenario: &mut test_scenario::Scenario,
    $clock: &clock::Clock,
    $add: |&mut CompositeFrame, &OU|,
) {
    let scenario = $scenario;
    let clock = $clock;
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        ou.test_update_config<CompositePayload>(quick_config());
        let mut frame = composite::new_frame(ou.id(), scenario.ctx());
        $add(&mut frame, &ou);
        composite::submit_composite(&ou, frame, option::none(), clock, scenario.ctx());
        test_scenario::return_shared(ou);
    };
    scenario.next_tx(CREATOR);
    {
        let ou = scenario.take_shared<OU>();
        let mut prop = scenario.take_shared<Proposal<CompositePayload>>();
        board_voting::vote(&mut prop, &ou, true, clock, scenario.ctx());
        test_scenario::return_shared(prop);
        test_scenario::return_shared(ou);
    };
}

/// Execute the passed single-step composite: advance its one step of type
/// `$P` and hand the step ticket and the OU to `$f`.
macro fun run_single_step<$P: store>(
    $scenario: &mut test_scenario::Scenario,
    $clock: &clock::Clock,
    $f: |proposal::ExecutionTicket<$P>, &mut OU|,
) {
    let scenario = $scenario;
    let clock = $clock;
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let mut frame = scenario.take_shared<CompositeFrame>();
    let prop = scenario.take_shared<Proposal<CompositePayload>>();
    let ticket = board_voting::ticket_from_vote(&mut ou, prop, &freeze, clock, scenario.ctx());
    let pipeline = composite::begin_pipeline(&ou, &frame, ticket);
    let (step, pipeline) = composite::advance_step<$P>(
        &mut ou,
        &mut frame,
        pipeline,
        &freeze,
        clock,
    );
    $f(step, &mut ou);
    composite::finalize_pipeline(pipeline);
    test_scenario::return_shared(frame);
    test_scenario::return_shared(freeze);
    test_scenario::return_shared(ou);
}

#[test]
/// composite::advance_step.
fun composite_step_carries_ids() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let config = ou.type_config_by_name(&pinned_name()).with_composable_allowed(true);
        ou.test_update_config<Pinned>(config);
        test_scenario::return_shared(ou);
    };
    passed_composite!(&mut scenario, &clock, |frame, ou| composite::add_step(frame, ou, Pinned {}));
    run_single_step!<Pinned>(&mut scenario, &clock, |step, _ou| {
        assert!(step.ticket_request(internal::permit()).req_borrow_ids() == vector[caps.a1]);
        step.discharge(internal::permit());
    });
    clock.destroy_for_testing();
    scenario.end();
}

// === A composite cannot change the IDs ===

#[test]
/// An UpdateProposalConfig step that restates the target's IDs when the frame
/// is built must not write them back at execution: a standalone vote that
/// moved the pin in between stands.
fun composite_step_does_not_revert_a_later_pin() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1]);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let config = ou.type_config<UpdateProposalConfig>().with_composable_allowed(true);
        ou.test_update_config<UpdateProposalConfig>(config);
        test_scenario::return_shared(ou);
    };
    passed_composite!(&mut scenario, &clock, |frame, ou| {
        let payload = update_proposal_config::new(
            b"Pinned".to_ascii_string(),
            option::none(),
            option::none(),
            option::none(),
            option::some(1_209_600_000),
            option::none(),
            option::none(),
            option::none(),
        ).with_borrow_ids(vector[caps.a1]);
        composite::add_update_proposal_config_step(frame, ou, payload);
    });
    // A standalone vote moves the pin to a2 before the composite executes.
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let config = ou.type_config_by_name(&pinned_name()).with_borrow_ids(vector[caps.a2]);
        ou.test_update_config<Pinned>(config);
        test_scenario::return_shared(ou);
    };
    run_single_step!<UpdateProposalConfig>(&mut scenario, &clock, |step, ou| {
        admin_ops::execute_update_proposal_config(ou, step);
        let config = ou.type_config_by_name(&pinned_name());
        assert!(config.expiry_ms() == 1_209_600_000);
        assert!(config.borrow_ids() == vector[caps.a2]);
    });
    clock.destroy_for_testing();
    scenario.end();
}

#[test]
/// A step may restate the IDs in another order: that is no change.
fun composite_step_may_restate_ids_in_any_order() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1, c.a2]);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let config = ou.type_config<UpdateProposalConfig>().with_composable_allowed(true);
    ou.test_update_config<UpdateProposalConfig>(config);
    let mut frame = composite::new_frame(ou.id(), scenario.ctx());
    let payload = update_proposal_config::new(
        b"Pinned".to_ascii_string(),
        option::none(),
        option::none(),
        option::none(),
        option::some(1_209_600_000),
        option::none(),
        option::none(),
        option::none(),
    ).with_borrow_ids(vector[caps.a2, caps.a1]);
    composite::add_update_proposal_config_step(&mut frame, &ou, payload);
    transfer::public_transfer(frame, CREATOR);
    test_scenario::return_shared(ou);
    scenario.end();
}

#[test, expected_failure(abort_code = composite::EGrantInComposite)]
/// A disabled SpinOutSubOU cannot come back through a composite. Enabling it
/// restores its fixed VAULT_BORROW and SubOUControl scope with no borrow IDs,
/// whatever the step's config says, so it would return without the pin it
/// held before.
fun composite_cannot_reenable_spin_out() {
    let mut scenario = test_scenario::begin(CREATOR);
    create_ou(&mut scenario);
    scenario.next_tx(CREATOR);
    let ou = scenario.take_shared<OU>();
    let mut frame = composite::new_frame(ou.id(), scenario.ctx());
    let payload = enable_proposal_type::new(
        b"SpinOutSubOU".to_ascii_string(),
        type_name::with_defining_ids<SpinOutSubOU>(),
        proposal::new_config(8_000, 10_000, 0, 604_800_000, 0, 0),
    );
    composite::add_enable_proposal_type_step(&mut frame, &ou, payload);
    abort 0
}

// === The IDs are a set ===

#[test]
/// A non-meta TYPE_ADMIN reconfigure that lists the same IDs in another
/// order changes nothing it needs a meta-type for.
fun reordered_ids_need_no_meta_type() {
    let mut scenario = test_scenario::begin(CREATOR);
    let caps = setup_pinned!(&mut scenario, scope_of<CapA>(), |c| vector[c.a1, c.a2]);
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let req = admin_req<Other>(&ou);
    let config = ou.type_config_by_name(&pinned_name()).with_borrow_ids(vector[caps.a2, caps.a1]);
    ou.update_proposal_config(pinned_name(), config, &req);
    proposal::consume_execution_request_for_testing(req);
    test_scenario::return_shared(ou);
    scenario.end();
}

#[test, expected_failure(abort_code = proposal::EDuplicateBorrowId)]
fun duplicate_ids_abort() {
    let a = object::id_from_address(@0x1);
    proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0).with_borrow_ids(vector[a, a]);
}

#[test]
fun max_ids_accepted() {
    let mut ids = vector[];
    let mut i = 0;
    while (i < proposal::max_borrow_ids()) {
        ids.push_back(object::id_from_address(sui::address::from_u256((i + 1) as u256)));
        i = i + 1;
    };
    let config = proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0).with_borrow_ids(ids);
    assert!(config.borrow_ids().length() == proposal::max_borrow_ids());
}

#[test, expected_failure(abort_code = proposal::ETooManyBorrowIds)]
fun too_many_ids_abort() {
    let mut ids = vector[];
    let mut i = 0;
    while (i <= proposal::max_borrow_ids()) {
        ids.push_back(object::id_from_address(sui::address::from_u256((i + 1) as u256)));
        i = i + 1;
    };
    proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0).with_borrow_ids(ids);
}

/// An UpdateProposalConfig payload for `Pinned` that changes nothing yet.
fun blank_update(): UpdateProposalConfig {
    update_proposal_config::new(
        b"Pinned".to_ascii_string(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
        option::none(),
    )
}

#[test, expected_failure(abort_code = proposal::EDuplicateBorrowId)]
/// The UpdateProposalConfig payload checks its IDs when it is built, so a
/// list the handler would refuse fails at submission, not after the vote.
fun update_payload_duplicate_ids_abort() {
    let a = object::id_from_address(@0x1);
    blank_update().with_borrow_ids(vector[a, a]);
}

#[test, expected_failure(abort_code = proposal::ETooManyBorrowIds)]
fun update_payload_too_many_ids_abort() {
    let mut ids = vector[];
    let mut i = 0;
    while (i <= proposal::max_borrow_ids()) {
        ids.push_back(object::id_from_address(sui::address::from_u256((i + 1) as u256)));
        i = i + 1;
    };
    blank_update().with_borrow_ids(ids);
}

#[test]
/// The payload still takes a full list, and an empty one to clear the IDs.
fun update_payload_accepts_valid_ids() {
    let mut ids = vector[];
    let mut i = 0;
    while (i < proposal::max_borrow_ids()) {
        ids.push_back(object::id_from_address(sui::address::from_u256((i + 1) as u256)));
        i = i + 1;
    };
    assert!(blank_update().with_borrow_ids(ids).borrow_ids() == option::some(ids));
    assert!(blank_update().with_borrow_ids(vector[]).borrow_ids() == option::some(vector[]));
}

#[test]
fun same_borrow_ids_semantics() {
    let a = object::id_from_address(@0x1);
    let b = object::id_from_address(@0x2);
    assert!(proposal::same_borrow_ids(&vector[], &vector[]));
    assert!(proposal::same_borrow_ids(&vector[a, b], &vector[b, a]));
    assert!(!proposal::same_borrow_ids(&vector[a], &vector[a, b]));
    assert!(!proposal::same_borrow_ids(&vector[a, b], &vector[a]));
    assert!(!proposal::same_borrow_ids(&vector[], &vector[a]));
}

// === Pinning SpinOutSubOU ===

/// A SubOU the parent created: its ID, its SubOUControl and FreezeAdminCap.
public struct Child has copy, drop { subou_id: ID, control: ID, freeze_cap: ID }

/// The parent OU (from `create_ou`) creates a SubOU through CreateSubOU.
fun create_child(scenario: &mut test_scenario::Scenario, clock: &clock::Clock): Child {
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let mut vault = scenario.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let controls_before = vault.ids_for_type<SubOUControl>();
    let freezes_before = vault.ids_for_type<FreezeAdminCap>();
    let ticket = board_voting::submit_vote_execute<CreateSubOU>(
        &mut ou,
        option::none(),
        create_subou::new(string::utf8(b"Child"), vector[CREATOR], string::utf8(b"")),
        &freeze,
        clock,
        scenario.ctx(),
    );
    lifecycle_ops::execute_create_subou(&mut vault, ticket, scenario.ctx());
    let control = new_id(&vault.ids_for_type<SubOUControl>(), &controls_before);
    let freeze_cap = new_id(&vault.ids_for_type<FreezeAdminCap>(), &freezes_before);
    let req = proposal::new_privileged_request_for_testing<Other>(ou.id(), fake_id());
    let cap: &SubOUControl = vault.borrow_cap(control, &req);
    let subou_id = cap.subou_id();
    proposal::consume_execution_request_for_testing(req);
    test_scenario::return_shared(freeze);
    test_scenario::return_shared(vault);
    test_scenario::return_shared(ou);
    Child { subou_id, control, freeze_cap }
}

/// The one ID in `after` that is not in `before`.
fun new_id(after: &vector<ID>, before: &vector<ID>): ID {
    let fresh = (*after).filter!(|id| !before.contains(id));
    assert!(fresh.length() == 1);
    fresh[0]
}

/// A parent OU with two SubOUs, and SpinOutSubOU pinned to the first one's
/// control. Returns (parent_id, first, second).
fun setup_two_children(
    scenario: &mut test_scenario::Scenario,
    clock: &clock::Clock,
): (ID, Child, Child) {
    create_ou(scenario);
    scenario.next_tx(CREATOR);
    let parent_id;
    {
        let mut ou = scenario.take_shared<OU>();
        parent_id = ou.id();
        ou.test_enable_type<CreateSubOU>(b"CreateSubOU".to_ascii_string(), quick_config());
        ou.test_enable_type<SpinOutSubOU>(b"SpinOutSubOU".to_ascii_string(), quick_config());
        test_scenario::return_shared(ou);
    };
    let first = create_child(scenario, clock);
    let second = create_child(scenario, clock);
    let control = first.control;
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared_by_id<OU>(parent_id);
        let spin = type_name::with_defining_ids<SpinOutSubOU>();
        let config = ou.type_config_by_name(&spin).with_borrow_ids(vector[control]);
        ou.test_update_config<SpinOutSubOU>(config);
        test_scenario::return_shared(ou);
    };
    (parent_id, first, second)
}

/// Vote and execute SpinOutSubOU on the parent for `child`.
fun spin_out(
    scenario: &mut test_scenario::Scenario,
    clock: &clock::Clock,
    parent_id: ID,
    child: Child,
) {
    let Child { subou_id, control, freeze_cap } = child;
    scenario.next_tx(CREATOR);
    let mut parent = scenario.take_shared_by_id<OU>(parent_id);
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(parent.emergency_freeze_id());
    let mut vault = scenario.take_shared_by_id<CapabilityVault>(parent.capability_vault_id());
    let mut subou = scenario.take_shared_by_id<OU>(subou_id);
    let mut subou_vault = scenario.take_shared_by_id<CapabilityVault>(subou.capability_vault_id());
    let config = proposal::new_config(5_000, 8_000, 0, 604_800_000, 0, 0);
    let ticket = board_voting::submit_vote_execute<SpinOutSubOU>(
        &mut parent,
        option::none(),
        spin_out_subou::new(subou_id, control, freeze_cap, config, config, config),
        &freeze,
        clock,
        scenario.ctx(),
    );
    lifecycle_ops::execute_spin_out_subou(
        &mut vault,
        &mut subou_vault,
        &mut subou,
        ticket,
        scenario.ctx(),
    );
    assert!(subou.controller_cap_id().is_none());
    assert!(subou_vault.contains(freeze_cap));
    assert!(!vault.contains(freeze_cap));
    test_scenario::return_shared(subou_vault);
    test_scenario::return_shared(subou);
    test_scenario::return_shared(vault);
    test_scenario::return_shared(freeze);
    test_scenario::return_shared(parent);
}

#[test]
/// SpinOutSubOU pinned to one SubOUControl spins that SubOU out.
fun pinned_spin_out_reaches_its_control() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);
    let (parent_id, first, _) = setup_two_children(&mut scenario, &clock);
    spin_out(&mut scenario, &clock, parent_id, first);
    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = proposal::EBorrowIdDenied)]
/// SpinOutSubOU pinned to one SubOUControl cannot spin out another SubOU.
fun pinned_spin_out_cannot_reach_another_control() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);
    let (parent_id, _, second) = setup_two_children(&mut scenario, &clock);
    spin_out(&mut scenario, &clock, parent_id, second);
    abort 0
}

#[test, expected_failure(abort_code = lifecycle_ops::EFreezeCapMismatch)]
/// SpinOutSubOU pinned to the first SubOU's control cannot hand the second
/// SubOU's FreezeAdminCap to the first: the cap is extracted with
/// VAULT_EXTRACT, which the pin does not limit, so the handler checks whose
/// cap it is.
fun pinned_spin_out_cannot_take_another_freeze_cap() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);
    let (parent_id, first, second) = setup_two_children(&mut scenario, &clock);
    let crafted = Child {
        subou_id: first.subou_id,
        control: first.control,
        freeze_cap: second.freeze_cap,
    };
    spin_out(&mut scenario, &clock, parent_id, crafted);
    abort 0
}

#[test, expected_failure(abort_code = lifecycle_ops::ESubOUMismatch)]
/// The SubOU object must be the payload's `subou_id`. Otherwise the pinned
/// control spins out the first SubOU while the payload, vault and
/// FreezeAdminCap name the second, which receives its own FreezeAdminCap
/// while still a SubOU.
fun spin_out_subou_object_must_match_payload() {
    let mut scenario = test_scenario::begin(CREATOR);
    let mut clock = clock::create_for_testing(scenario.ctx());
    clock.set_for_testing(1000);
    let (parent_id, first, second) = setup_two_children(&mut scenario, &clock);

    scenario.next_tx(CREATOR);
    let mut parent = scenario.take_shared_by_id<OU>(parent_id);
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(parent.emergency_freeze_id());
    let mut vault = scenario.take_shared_by_id<CapabilityVault>(parent.capability_vault_id());
    let mut first_ou = scenario.take_shared_by_id<OU>(first.subou_id);
    let second_ou = scenario.take_shared_by_id<OU>(second.subou_id);
    let mut second_vault = scenario.take_shared_by_id<
        CapabilityVault,
    >(second_ou.capability_vault_id());
    let config = proposal::new_config(5_000, 8_000, 0, 604_800_000, 0, 0);
    let ticket = board_voting::submit_vote_execute<SpinOutSubOU>(
        &mut parent,
        option::none(),
        spin_out_subou::new(
            second.subou_id,
            first.control,
            second.freeze_cap,
            config,
            config,
            config,
        ),
        &freeze,
        &clock,
        scenario.ctx(),
    );
    lifecycle_ops::execute_spin_out_subou(
        &mut vault,
        &mut second_vault,
        &mut first_ou,
        ticket,
        scenario.ctx(),
    );
    abort 0
}

#[test]
/// An org constructor override may pin SpinOutSubOU (not seeded by default,
/// so the override's config is stored as given).
fun constructor_override_pins_spin_out() {
    let mut scenario = test_scenario::begin(CREATOR);
    let control = fake_id();
    let ou_id = org::create_configured(
        &governance::init_board(vector[CREATOR]),
        string::utf8(b"OU"),
        string::utf8(b""),
        vector[
            ou::new_type_init<SpinOutSubOU>(
                b"SpinOutSubOU".to_ascii_string(),
                quick_config().with_borrow_ids(vector[control]),
            ),
        ],
        scenario.ctx(),
    );
    scenario.next_tx(CREATOR);
    let ou = scenario.take_shared_by_id<OU>(ou_id);
    let stored = ou.type_config<SpinOutSubOU>();
    assert!(stored.borrow_ids() == vector[control]);
    assert!(stored.borrow_scope() == scope_of<SubOUControl>());
    test_scenario::return_shared(ou);
    scenario.end();
}
