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
use armature::emergency::EmergencyFreeze;
use armature::governance;
use armature::ou::{Self, OU};
use armature::permissions;
use armature::proposal;
use armature::spin_out_subou::SpinOutSubOU;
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
