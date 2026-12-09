/// `deny_list_ops`: a regulated coin's `DenyCapV2` in an OU's vault, the
/// deny list and global pause it drives, and the handlers' own checks.
/// Permission bits and borrow scope are covered in `type_permission_tests`.
#[test_only]
module armature_proposals::deny_list_ops_tests;

use armature::board_voting;
use armature::capability_vault::CapabilityVault;
use armature::emergency::EmergencyFreeze;
use armature::governance;
use armature::ou::{Self, OU};
use armature::proposal::{Self, Proposal, ProposalConfig};
use armature_proposals::adopt_deny_cap::{Self, AdoptDenyCap};
use armature_proposals::coin_pause::{Self, PauseCoin};
use armature_proposals::deny_addresses::{Self, DenyAddresses, UndenyAddresses};
use armature_proposals::deny_list_ops;
use armature_proposals::regulated_coin_for_testing::{Self, REGULATED_COIN_FOR_TESTING as REG};
use armature_proposals::return_deny_cap::{Self, ReturnDenyCap};
use armature_proposals::type_permissions;
use std::string;
use std::type_name::TypeName;
use sui::clock::{Self, Clock};
use sui::coin::{Self, DenyCapV2, TreasuryCap};
use sui::deny_list::{Self, DenyList};
use sui::test_scenario::{Self as ts, Scenario};

const CREATOR: address = @0xA;
const ALICE: address = @0xB;
const BOB: address = @0xC;
const CAROL: address = @0xD;
const NEW_HOLDER: address = @0xE;

/// One-time witness of a second regulated coin.
public struct DENY_LIST_OPS_TESTS has drop {}

// === Helpers ===

/// One member's YES passes it; holds `bits` and `scope`.
fun cfg(bits: u64, scope: vector<TypeName>): ProposalConfig {
    proposal::new_config(5_000, 8_000, 0, 604_800_000, 0, 0)
        .with_permissions(bits)
        .with_borrow_scope(scope)
}

/// A one-member board OU with every deny-list type enabled at its
/// `type_permissions` bits and scope. Returns the OU's ID.
fun setup(sc: &mut Scenario): ID {
    sc.next_tx(CREATOR);
    let ou_id = ou::create(
        &governance::init_board(vector[CREATOR]),
        string::utf8(b"Currency"),
        string::utf8(b""),
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    let mut ou = sc.take_shared_by_id<OU>(ou_id);
    let scope = type_permissions::deny_cap_scope<REG>();
    ou.test_enable_type<AdoptDenyCap<REG>>(
        b"AdoptDenyCap".to_ascii_string(),
        cfg(type_permissions::adopt_deny_cap(), vector[]),
    );
    ou.test_enable_type<DenyAddresses<REG>>(
        b"DenyAddresses".to_ascii_string(),
        cfg(type_permissions::deny_list(), scope),
    );
    ou.test_enable_type<UndenyAddresses<REG>>(
        b"UndenyAddresses".to_ascii_string(),
        cfg(type_permissions::deny_list(), scope),
    );
    ou.test_enable_type<PauseCoin<REG>>(
        b"PauseCoin".to_ascii_string(),
        cfg(type_permissions::deny_list(), scope),
    );
    ou.test_enable_type<ReturnDenyCap<REG>>(
        b"ReturnDenyCap".to_ascii_string(),
        cfg(type_permissions::return_deny_cap(), vector[]),
    );
    ts::return_shared(ou);
    ou_id
}

/// Run `$f(ou, vault, freeze, clock, ctx)` on the OU `$ou_id` in one tx.
macro fun with_ou(
    $sc: &mut Scenario,
    $ou_id: ID,
    $f: |&mut OU, &mut CapabilityVault, &EmergencyFreeze, &Clock, &mut TxContext|,
) {
    let sc = $sc;
    sc.next_tx(CREATOR);
    let mut ou = sc.take_shared_by_id<OU>($ou_id);
    let mut vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let clock = clock::create_for_testing(sc.ctx());
    $f(&mut ou, &mut vault, &freeze, &clock, sc.ctx());
    clock.destroy_for_testing();
    ts::return_shared(freeze);
    ts::return_shared(vault);
    ts::return_shared(ou);
}

/// Store a fresh `DenyCapV2<REG>` in the OU's vault. Returns its ID.
fun store_deny_cap(sc: &mut Scenario, ou_id: ID, allow_global_pause: bool): ID {
    let mut cap_id = object::id_from_address(@0x0);
    with_ou!(sc, ou_id, |_ou, vault, _freeze, _clock, ctx| {
        let cap = regulated_coin_for_testing::deny_cap(allow_global_pause, ctx);
        cap_id = object::id(&cap);
        vault.store_cap_for_testing(cap);
    });
    cap_id
}

fun deny(sc: &mut Scenario, ou_id: ID, dl: &mut DenyList, cap_id: ID, addrs: vector<address>) {
    with_ou!(sc, ou_id, |ou, vault, freeze, clock, ctx| {
        let ticket = board_voting::submit_vote_execute(
            ou,
            option::none(),
            deny_addresses::new_deny<REG>(cap_id, addrs),
            freeze,
            clock,
            ctx,
        );
        deny_list_ops::execute_deny_addresses<REG>(vault, dl, ticket, ctx);
    });
}

// === Custody ===

#[test]
fun adopt_through_a_vote_then_return() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = setup(&mut sc);
    let clock = clock::create_for_testing(sc.ctx());

    sc.next_tx(CREATOR);
    {
        let ou = sc.take_shared_by_id<OU>(ou_id);
        board_voting::submit_proposal(
            &ou,
            option::none(),
            adopt_deny_cap::new<REG>(),
            &clock,
            sc.ctx(),
        );
        ts::return_shared(ou);
    };
    sc.next_tx(CREATOR);
    {
        let mut p = sc.take_shared<Proposal<AdoptDenyCap<REG>>>();
        let ou = sc.take_shared_by_id<OU>(ou_id);
        board_voting::vote(&mut p, &ou, true, &clock, sc.ctx());
        ts::return_shared(ou);
        ts::return_shared(p);
    };
    // The executor owns the cap and hands it over with the ticket.
    let mut cap_id = object::id_from_address(@0x0);
    sc.next_tx(CREATOR);
    {
        let mut ou = sc.take_shared_by_id<OU>(ou_id);
        let mut vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
        let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
        let p = sc.take_shared<Proposal<AdoptDenyCap<REG>>>();
        let cap = regulated_coin_for_testing::deny_cap(true, sc.ctx());
        cap_id = object::id(&cap);
        let ticket = board_voting::ticket_from_vote(&mut ou, p, &freeze, &clock, sc.ctx());
        deny_list_ops::execute_adopt_deny_cap<REG>(&mut vault, cap, ticket);
        assert!(vault.ids_for_type<DenyCapV2<REG>>() == vector[cap_id]);
        ts::return_shared(freeze);
        ts::return_shared(vault);
        ts::return_shared(ou);
    };

    with_ou!(&mut sc, ou_id, |ou, vault, freeze, clock, ctx| {
        let ticket = board_voting::submit_vote_execute(
            ou,
            option::none(),
            return_deny_cap::new<REG>(cap_id, NEW_HOLDER),
            freeze,
            clock,
            ctx,
        );
        deny_list_ops::execute_return_deny_cap<REG>(vault, ticket);
        assert!(vault.ids_for_type<DenyCapV2<REG>>().is_empty());
    });
    sc.next_tx(NEW_HOLDER);
    let cap = sc.take_from_address_by_id<DenyCapV2<REG>>(NEW_HOLDER, cap_id);
    ts::return_to_address(NEW_HOLDER, cap);
    clock.destroy_for_testing();
    sc.end();
}

// === Deny list ===

#[test]
fun deny_then_undeny() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = setup(&mut sc);
    let cap_id = store_deny_cap(&mut sc, ou_id, false);
    let mut dl = deny_list::new_for_testing(sc.ctx());

    // Denying an address twice is harmless.
    deny(&mut sc, ou_id, &mut dl, cap_id, vector[ALICE, BOB, ALICE]);
    assert!(coin::deny_list_v2_contains_next_epoch<REG>(&dl, ALICE));
    assert!(coin::deny_list_v2_contains_next_epoch<REG>(&dl, BOB));
    assert!(!coin::deny_list_v2_contains_next_epoch<REG>(&dl, CAROL));

    // Undenying CAROL, never denied, is harmless too.
    with_ou!(&mut sc, ou_id, |ou, vault, freeze, clock, ctx| {
        let ticket = board_voting::submit_vote_execute(
            ou,
            option::none(),
            deny_addresses::new_undeny<REG>(cap_id, vector[BOB, CAROL]),
            freeze,
            clock,
            ctx,
        );
        deny_list_ops::execute_undeny_addresses<REG>(vault, &mut dl, ticket, ctx);
    });
    assert!(coin::deny_list_v2_contains_next_epoch<REG>(&dl, ALICE));
    assert!(!coin::deny_list_v2_contains_next_epoch<REG>(&dl, BOB));

    std::unit_test::destroy(dl);
    sc.end();
}

#[test, expected_failure(abort_code = deny_addresses::ENoAddresses)]
fun deny_refuses_an_empty_list() {
    deny_addresses::new_deny<REG>(object::id_from_address(@0x1), vector[]);
}

#[test, expected_failure(abort_code = deny_addresses::ETooManyAddresses)]
fun undeny_refuses_too_many_addresses() {
    let mut addrs = vector[];
    (deny_addresses::max_addresses() + 1).do!(
        |i| addrs.push_back(
            sui::address::from_u256(
                i as u256,
            ),
        ),
    );
    deny_addresses::new_undeny<REG>(object::id_from_address(@0x1), addrs);
}

#[test]
fun deny_accepts_the_most_addresses() {
    let mut addrs = vector[];
    deny_addresses::max_addresses().do!(|i| addrs.push_back(sui::address::from_u256(i as u256)));
    deny_addresses::new_deny<REG>(object::id_from_address(@0x1), addrs);
}

#[test, expected_failure(abort_code = deny_list_ops::ECapNotInVault)]
fun deny_refuses_a_cap_not_in_the_vault() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = setup(&mut sc);
    store_deny_cap(&mut sc, ou_id, false);
    let mut dl = deny_list::new_for_testing(sc.ctx());
    deny(&mut sc, ou_id, &mut dl, object::id_from_address(@0xDEAD), vector[ALICE]);
    abort 0
}

/// A payload naming another cap in the vault (here a TreasuryCap) aborts
/// before anything is borrowed.
#[test, expected_failure(abort_code = deny_list_ops::ECapTypeMismatch)]
fun deny_refuses_a_cap_of_another_type() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = setup(&mut sc);
    let mut other_id = object::id_from_address(@0x0);
    with_ou!(&mut sc, ou_id, |_ou, vault, _freeze, _clock, ctx| {
        let cap = coin::create_treasury_cap_for_testing<REG>(ctx);
        other_id = object::id(&cap);
        vault.store_cap_for_testing<TreasuryCap<REG>>(cap);
    });
    let mut dl = deny_list::new_for_testing(sc.ctx());
    deny(&mut sc, ou_id, &mut dl, other_id, vector[ALICE]);
    abort 0
}

/// Another coin's DenyCapV2 in the same vault cannot be named for this coin.
#[test, expected_failure(abort_code = deny_list_ops::ECapTypeMismatch)]
#[allow(deprecated_usage)]
fun deny_refuses_another_coins_deny_cap() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = setup(&mut sc);
    let mut other_id = object::id_from_address(@0x0);
    with_ou!(&mut sc, ou_id, |_ou, vault, _freeze, _clock, ctx| {
        let (treasury, cap, metadata) = coin::create_regulated_currency_v2(
            sui::test_utils::create_one_time_witness<DENY_LIST_OPS_TESTS>(),
            0,
            b"O",
            b"O",
            b"",
            option::none(),
            false,
            ctx,
        );
        std::unit_test::destroy(treasury);
        std::unit_test::destroy(metadata);
        other_id = object::id(&cap);
        vault.store_cap_for_testing(cap);
    });
    let mut dl = deny_list::new_for_testing(sc.ctx());
    deny(&mut sc, ou_id, &mut dl, other_id, vector[ALICE]);
    abort 0
}

/// The handler refuses another OU's vault, even one holding the named cap.
#[test, expected_failure(abort_code = deny_list_ops::EVaultOUMismatch)]
fun deny_refuses_another_ous_vault() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = setup(&mut sc);
    let other_ou = setup(&mut sc);
    let cap_id = store_deny_cap(&mut sc, other_ou, false);
    let mut dl = deny_list::new_for_testing(sc.ctx());
    sc.next_tx(CREATOR);
    let mut ou = sc.take_shared_by_id<OU>(ou_id);
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let other = sc.take_shared_by_id<OU>(other_ou);
    let mut other_vault = sc.take_shared_by_id<CapabilityVault>(other.capability_vault_id());
    let clock = clock::create_for_testing(sc.ctx());
    let ticket = board_voting::submit_vote_execute(
        &mut ou,
        option::none(),
        deny_addresses::new_deny<REG>(cap_id, vector[ALICE]),
        &freeze,
        &clock,
        sc.ctx(),
    );
    deny_list_ops::execute_deny_addresses<REG>(&mut other_vault, &mut dl, ticket, sc.ctx());
    abort 0
}

// === Global pause ===

#[test]
fun pause_turns_on_the_global_pause() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = setup(&mut sc);
    let cap_id = store_deny_cap(&mut sc, ou_id, true);
    let mut dl = deny_list::new_for_testing(sc.ctx());
    with_ou!(&mut sc, ou_id, |ou, vault, freeze, clock, ctx| {
        let ticket = board_voting::submit_vote_execute(
            ou,
            option::none(),
            coin_pause::new_pause<REG>(cap_id),
            freeze,
            clock,
            ctx,
        );
        deny_list_ops::execute_pause_coin<REG>(vault, &mut dl, ticket, ctx);
    });
    assert!(coin::deny_list_v2_is_global_pause_enabled_next_epoch<REG>(&dl));
    std::unit_test::destroy(dl);
    sc.end();
}

/// A coin made without `allow_global_pause` cannot be paused at all.
#[test, expected_failure(abort_code = coin::EGlobalPauseNotAllowed)]
fun pause_aborts_without_allow_global_pause() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = setup(&mut sc);
    let cap_id = store_deny_cap(&mut sc, ou_id, false);
    let mut dl = deny_list::new_for_testing(sc.ctx());
    with_ou!(&mut sc, ou_id, |ou, vault, freeze, clock, ctx| {
        let ticket = board_voting::submit_vote_execute(
            ou,
            option::none(),
            coin_pause::new_pause<REG>(cap_id),
            freeze,
            clock,
            ctx,
        );
        deny_list_ops::execute_pause_coin<REG>(vault, &mut dl, ticket, ctx);
    });
    abort 0
}
