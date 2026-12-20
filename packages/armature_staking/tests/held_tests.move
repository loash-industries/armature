/// Held stakes, bound delegates and the `DelegateCap` loan. A held stake must
/// count exactly like a `Stake` and return exactly what was staked. A bound
/// delegate must vote only through its issuer's witness, for its current
/// voter, and only its principal may move that vote. A loan must never let
/// anyone destroy an account's cap.
#[test_only]
module armature_staking::held_tests;

use armature_staking::staking::{
    Self,
    Delegate,
    DelegateCap,
    HeldStake,
    Stake,
    StakingRegistry,
    TotalStake
};
use std::type_name;
use sui::coin::{Self, Coin};
use sui::test_scenario::{Self as ts, Scenario};

public struct TOKEN has drop {}

/// The issuer under test: stands in for a proposals module's witness.
public struct AUTH has drop {}

/// Another module's witness.
public struct OTHER_AUTH has drop {}

const ALICE: address = @0xA;
const BOB: address = @0xB;
/// Stands in for an OU's vault: it receives held stakes.
const VAULT: address = @0x7A;

fun scope_a(): ID { object::id_from_address(@0x5A) }

fun scope_b(): ID { object::id_from_address(@0x5B) }

/// The principal a bound delegate is registered for (an OU's ID).
fun ou_a(): ID { object::id_from_address(@0x0A) }

fun ou_b(): ID { object::id_from_address(@0x0B) }

fun mint(amount: u64, ctx: &mut TxContext): Coin<TOKEN> {
    coin::mint_for_testing<TOKEN>(amount, ctx)
}

/// Registry, scopes A and B for TOKEN, account delegates for ALICE and BOB in
/// scope A.
fun setup(): Scenario {
    let mut sc = ts::begin(ALICE);
    staking::init_for_testing(sc.ctx());
    sc.next_tx(ALICE);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::init_scope<TOKEN>(&mut reg, scope_a());
        staking::init_scope<TOKEN>(&mut reg, scope_b());
        staking::register_delegate<TOKEN>(&mut reg, scope_a(), sc.ctx());
        ts::return_shared(reg);
    };
    sc.next_tx(BOB);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::register_delegate<TOKEN>(&mut reg, scope_a(), sc.ctx());
        ts::return_shared(reg);
    };
    sc
}

fun registry_id(): ID { ts::most_recent_id_shared<StakingRegistry>().destroy_some() }

fun delegate_of(sc: &Scenario, scope: ID, owner: address): Delegate<TOKEN> {
    let addr = staking::delegate_address<TOKEN>(registry_id(), scope, owner);
    sc.take_shared_by_id<Delegate<TOKEN>>(object::id_from_address(addr))
}

fun total_of(sc: &Scenario, scope: ID): TotalStake<TOKEN> {
    let addr = staking::total_stake_address<TOKEN>(registry_id(), scope);
    sc.take_shared_by_id<TotalStake<TOKEN>>(object::id_from_address(addr))
}

/// Register AUTH's bound delegate for `principal` in scope A with `amount`
/// staked, and send the stake to VAULT. Returns the delegate's ID.
fun join(sc: &mut Scenario, principal: ID, amount: u64): ID {
    sc.next_tx(ALICE);
    // Find the total before taking the registry: `registry_id` reads it.
    let mut total = total_of(sc, scope_a());
    let mut reg = sc.take_shared<StakingRegistry>();
    let (delegate_id, stake) = staking::register_bound_delegate_with_stake(
        AUTH {},
        &mut reg,
        &mut total,
        principal,
        mint(amount, sc.ctx()),
        sc.ctx(),
    );
    transfer::public_transfer(stake, VAULT);
    ts::return_shared(reg);
    ts::return_shared(total);
    delegate_id
}

/// AUTH's bound delegate for `principal` in scope A.
fun bound(sc: &Scenario, principal: ID): Delegate<TOKEN> {
    delegate_of(sc, scope_a(), staking::bound_owner<AUTH>(principal))
}

/// Lend AUTH's cap for `voter` on the delegate of `principal` and return it.
fun lend_and_return(sc: &mut Scenario, principal: ID, voter: ID) {
    sc.next_tx(ALICE);
    let d = bound(sc, principal);
    let (cap, loan) = staking::lend_delegate_cap(AUTH {}, &d, voter, sc.ctx());
    assert!(staking::cap_delegate(&cap) == object::id(&d));
    assert!(staking::loan_delegate(&loan) == object::id(&d));
    staking::return_delegate_cap(cap, loan);
    ts::return_shared(d);
}

fun set_voter(sc: &mut Scenario, principal: ID, voter: ID) {
    sc.next_tx(ALICE);
    let mut d = bound(sc, principal);
    let mut total = total_of(sc, scope_a());
    staking::set_bound_voter(AUTH {}, &mut d, &mut total, principal, voter, sc.ctx());
    ts::return_shared(d);
    ts::return_shared(total);
}

// === Registration ===

#[test]
fun register_with_stake_binds_and_stakes() {
    let mut sc = setup();
    let delegate_id = join(&mut sc, ou_a(), 250);
    let owner = staking::bound_owner<AUTH>(ou_a());
    sc.next_tx(VAULT);
    {
        let d = bound(&sc, ou_a());
        assert!(object::id(&d) == delegate_id);
        assert!(staking::delegate_owner(&d) == owner);
        assert!(staking::delegate_scope(&d) == scope_a());
        assert!(staking::delegate_power(&d) == 250);
        assert!(staking::is_bound(&d));
        assert!(staking::bound_issuer(&d) == type_name::with_defining_ids<AUTH>());
        assert!(staking::bound_principal(&d) == ou_a());
        assert!(staking::bound_voter(&d) == ou_a());

        let stake = sc.take_from_sender<HeldStake<TOKEN>>();
        assert!(staking::held_stake_amount(&stake) == 250);
        assert!(staking::held_stake_delegate(&stake) == delegate_id);

        let total = total_of(&sc, scope_a());
        assert!(staking::total_power(&total) == 250);

        ts::return_shared(d);
        ts::return_shared(total);
        sc.return_to_sender(stake);
    };
    sc.next_tx(VAULT);
    {
        let reg = sc.take_shared<StakingRegistry>();
        assert!(staking::delegate_exists<TOKEN>(&reg, scope_a(), owner));
        ts::return_shared(reg);
    };
    sc.end();
}

#[test]
fun register_bound_delegate_then_stake_held() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    let delegate_id = {
        let mut reg = sc.take_shared<StakingRegistry>();
        let id = staking::register_bound_delegate<TOKEN, AUTH>(
            AUTH {},
            &mut reg,
            scope_a(),
            ou_a(),
        );
        ts::return_shared(reg);
        id
    };
    sc.next_tx(ALICE);
    {
        let mut d = bound(&sc, ou_a());
        assert!(object::id(&d) == delegate_id);
        let mut total = total_of(&sc, scope_a());
        assert!(staking::delegate_power(&d) == 0);
        let stake = staking::stake_held(
            AUTH {},
            &mut d,
            &mut total,
            ou_a(),
            mint(40, sc.ctx()),
            sc.ctx(),
        );
        assert!(staking::delegate_power(&d) == 40);
        assert!(staking::total_power(&total) == 40);
        transfer::public_transfer(stake, VAULT);
        ts::return_shared(d);
        ts::return_shared(total);
    };
    sc.end();
}

#[test]
/// Each principal gets its own delegate, and so does each issuer for the
/// same principal: the owner address is derived from both.
fun delegates_differ_by_principal_and_issuer() {
    let mut sc = setup();
    let a = join(&mut sc, ou_a(), 10);
    let b = join(&mut sc, ou_b(), 20);
    assert!(a != b);
    assert!(staking::bound_owner<AUTH>(ou_a()) != staking::bound_owner<AUTH>(ou_b()));
    assert!(staking::bound_owner<AUTH>(ou_a()) != staking::bound_owner<OTHER_AUTH>(ou_a()));
    sc.next_tx(ALICE);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::register_bound_delegate<TOKEN, OTHER_AUTH>(
            OTHER_AUTH {},
            &mut reg,
            scope_a(),
            ou_a(),
        );
        ts::return_shared(reg);
    };
    sc.next_tx(ALICE);
    {
        let da = bound(&sc, ou_a());
        let db = bound(&sc, ou_b());
        let other = delegate_of(&sc, scope_a(), staking::bound_owner<OTHER_AUTH>(ou_a()));
        assert!(staking::delegate_power(&da) == 10);
        assert!(staking::delegate_power(&db) == 20);
        assert!(object::id(&other) != a);
        assert!(staking::bound_issuer(&other) == type_name::with_defining_ids<OTHER_AUTH>());
        ts::return_shared(da);
        ts::return_shared(db);
        ts::return_shared(other);
    };
    sc.end();
}

#[test, expected_failure(abort_code = staking::EDelegateExists)]
/// One issuer registers at most one delegate per principal and scope.
fun second_bound_delegate_for_principal_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    join(&mut sc, ou_a(), 10);
    abort 0
}

#[test]
/// The same principal may have a delegate in another scope.
fun bound_delegate_per_scope() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    sc.next_tx(ALICE);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::register_bound_delegate<TOKEN, AUTH>(AUTH {}, &mut reg, scope_b(), ou_a());
        ts::return_shared(reg);
    };
    sc.next_tx(ALICE);
    {
        let d = delegate_of(&sc, scope_b(), staking::bound_owner<AUTH>(ou_a()));
        assert!(staking::delegate_scope(&d) == scope_b());
        ts::return_shared(d);
    };
    sc.end();
}

// === Weights ===

#[test]
/// A held stake and an account stake of the same size, made in the same
/// epoch, read the same weight at every snapshot, and the total counts both.
fun held_stake_counts_like_account_stake() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    {
        let mut da = delegate_of(&sc, scope_a(), ALICE);
        let mut db = delegate_of(&sc, scope_a(), BOB);
        let mut total = total_of(&sc, scope_a());
        staking::stake(&mut da, &mut total, mint(100, sc.ctx()), sc.ctx());
        let held = staking::stake_held(
            AUTH {},
            &mut db,
            &mut total,
            ou_a(),
            mint(100, sc.ctx()),
            sc.ctx(),
        );
        transfer::public_transfer(held, VAULT);
        // Same epoch: neither counts yet.
        assert!(staking::power_at(&da, sc.ctx().epoch(), sc.ctx()) == 0);
        assert!(staking::power_at(&db, sc.ctx().epoch(), sc.ctx()) == 0);
        ts::return_shared(da);
        ts::return_shared(db);
        ts::return_shared(total);
    };
    sc.next_epoch(ALICE);
    sc.next_tx(ALICE);
    {
        let da = delegate_of(&sc, scope_a(), ALICE);
        let db = delegate_of(&sc, scope_a(), BOB);
        let total = total_of(&sc, scope_a());
        let e = sc.ctx().epoch();
        assert!(staking::power_at(&da, e, sc.ctx()) == 100);
        assert!(staking::power_at(&db, e, sc.ctx()) == 100);
        assert!(staking::total_at(&total, e, sc.ctx()) == 200);
        assert!(staking::delegate_history_length(&da) == staking::delegate_history_length(&db));
        ts::return_shared(da);
        ts::return_shared(db);
        ts::return_shared(total);
    };
    sc.end();
}

#[test]
fun add_stake_held_tops_up() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 100);
    sc.next_tx(VAULT);
    {
        let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut d = bound(&sc, ou_a());
        let mut total = total_of(&sc, scope_a());
        staking::add_stake_held(
            AUTH {},
            &mut stake,
            &mut d,
            &mut total,
            ou_a(),
            mint(50, sc.ctx()),
            sc.ctx(),
        );
        assert!(staking::held_stake_amount(&stake) == 150);
        assert!(staking::delegate_power(&d) == 150);
        assert!(staking::total_power(&total) == 150);
        sc.return_to_sender(stake);
        ts::return_shared(d);
        ts::return_shared(total);
    };
    sc.end();
}

#[test]
fun redelegate_held_moves_weight_and_keeps_total() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 300);
    sc.next_tx(VAULT);
    {
        let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut from = bound(&sc, ou_a());
        let mut to = delegate_of(&sc, scope_a(), BOB);
        let mut total = total_of(&sc, scope_a());
        staking::redelegate_held(
            AUTH {},
            &mut stake,
            &mut from,
            &mut to,
            &mut total,
            ou_a(),
            sc.ctx(),
        );
        assert!(staking::held_stake_delegate(&stake) == object::id(&to));
        assert!(staking::delegate_power(&from) == 0);
        assert!(staking::delegate_power(&to) == 300);
        assert!(staking::total_power(&total) == 300);
        sc.return_to_sender(stake);
        ts::return_shared(from);
        ts::return_shared(to);
        ts::return_shared(total);
    };
    sc.end();
}

// === Exit ===

#[test]
/// Unstaking a held stake returns exactly the tokens put in, deletes the
/// stake, and takes its weight off the delegate and the total.
fun unstake_held_returns_exact_tokens() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 700);
    sc.next_tx(VAULT);
    {
        let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut d = bound(&sc, ou_a());
        let mut total = total_of(&sc, scope_a());
        staking::add_stake_held(
            AUTH {},
            &mut stake,
            &mut d,
            &mut total,
            ou_a(),
            mint(55, sc.ctx()),
            sc.ctx(),
        );
        let coin = staking::unstake_held(AUTH {}, stake, &mut d, &mut total, ou_a(), sc.ctx());
        assert!(coin.value() == 755);
        assert!(staking::delegate_power(&d) == 0);
        assert!(staking::total_power(&total) == 0);
        transfer::public_transfer(coin, VAULT);
        ts::return_shared(d);
        ts::return_shared(total);
    };
    sc.next_tx(VAULT);
    assert!(!ts::has_most_recent_for_sender<HeldStake<TOKEN>>(&sc));
    sc.end();
}

#[test]
/// Unstaking leaves account stakers in the same scope untouched.
fun unstake_held_leaves_account_stakes() {
    let mut sc = setup();
    sc.next_tx(BOB);
    {
        let mut db = delegate_of(&sc, scope_a(), BOB);
        let mut total = total_of(&sc, scope_a());
        staking::stake(&mut db, &mut total, mint(90, sc.ctx()), sc.ctx());
        ts::return_shared(db);
        ts::return_shared(total);
    };
    join(&mut sc, ou_a(), 10);
    sc.next_tx(VAULT);
    {
        let stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut d = bound(&sc, ou_a());
        let mut total = total_of(&sc, scope_a());
        assert!(staking::total_power(&total) == 100);
        let coin = staking::unstake_held(AUTH {}, stake, &mut d, &mut total, ou_a(), sc.ctx());
        assert!(coin.value() == 10);
        assert!(staking::total_power(&total) == 90);
        transfer::public_transfer(coin, VAULT);
        ts::return_shared(d);
        ts::return_shared(total);
    };
    sc.next_tx(BOB);
    {
        let s = sc.take_from_sender<Stake<TOKEN>>();
        assert!(staking::stake_amount(&s) == 90);
        sc.return_to_sender(s);
    };
    sc.end();
}

#[test, expected_failure(abort_code = staking::EWrongDelegate)]
fun unstake_held_wrong_delegate_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    sc.next_tx(VAULT);
    let stake = sc.take_from_sender<HeldStake<TOKEN>>();
    let mut other = delegate_of(&sc, scope_a(), BOB);
    let mut total = total_of(&sc, scope_a());
    let coin = staking::unstake_held(AUTH {}, stake, &mut other, &mut total, ou_a(), sc.ctx());
    transfer::public_transfer(coin, VAULT);
    abort 0
}

#[test, expected_failure(abort_code = staking::EScopeMismatch)]
fun stake_held_wrong_scope_total_aborts() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    let mut d = delegate_of(&sc, scope_a(), ALICE);
    let mut total_b = total_of(&sc, scope_b());
    let stake = staking::stake_held(
        AUTH {},
        &mut d,
        &mut total_b,
        ou_a(),
        mint(1, sc.ctx()),
        sc.ctx(),
    );
    transfer::public_transfer(stake, VAULT);
    abort 0
}

#[test, expected_failure(abort_code = staking::EZeroAmount)]
fun register_with_zero_stake_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 0);
    abort 0
}

// === Lending ===

#[test]
fun issuer_lends_for_principal() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    lend_and_return(&mut sc, ou_a(), ou_a());
    sc.end();
}

#[test, expected_failure(abort_code = staking::EWrongIssuer)]
/// Another module's witness cannot vote with the delegate.
fun lend_with_other_issuer_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    sc.next_tx(ALICE);
    let d = bound(&sc, ou_a());
    let (_cap, _loan) = staking::lend_delegate_cap(OTHER_AUTH {}, &d, ou_a(), sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotVoter)]
/// The issuer cannot lend for an ID that is not the voter.
fun lend_for_other_voter_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    lend_and_return(&mut sc, ou_a(), ou_b());
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotBound)]
/// An account's delegate is not bound: no witness can lend its cap.
fun lend_for_account_delegate_aborts() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    let d = delegate_of(&sc, scope_a(), ALICE);
    assert!(!staking::is_bound(&d));
    let (_cap, _loan) = staking::lend_delegate_cap(AUTH {}, &d, ou_a(), sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staking::ELoanMismatch)]
/// Two loans cannot be returned crosswise.
fun return_swapped_loans_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    sc.next_tx(ALICE);
    let d = bound(&sc, ou_a());
    let (cap1, loan1) = staking::lend_delegate_cap(AUTH {}, &d, ou_a(), sc.ctx());
    let (cap2, loan2) = staking::lend_delegate_cap(AUTH {}, &d, ou_a(), sc.ctx());
    staking::return_delegate_cap(cap2, loan1);
    staking::return_delegate_cap(cap1, loan2);
    abort 0
}

#[test, expected_failure(abort_code = staking::ELoanMismatch)]
/// A loan cannot be used to destroy an account's DelegateCap.
fun return_account_cap_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    sc.next_tx(ALICE);
    let d = bound(&sc, ou_a());
    let (_lent, loan) = staking::lend_delegate_cap(AUTH {}, &d, ou_a(), sc.ctx());
    let alice_cap = sc.take_from_sender<DelegateCap>();
    staking::return_delegate_cap(alice_cap, loan);
    abort 0
}

// === Voter ===

#[test]
/// The principal hands the vote to another ID, which can then vote, and
/// takes it back, after which the principal votes again.
fun principal_moves_vote_and_takes_it_back() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    set_voter(&mut sc, ou_a(), ou_b());
    sc.next_tx(ALICE);
    {
        let d = bound(&sc, ou_a());
        assert!(staking::bound_voter(&d) == ou_b());
        assert!(staking::bound_principal(&d) == ou_a());
        ts::return_shared(d);
    };
    lend_and_return(&mut sc, ou_a(), ou_b());
    set_voter(&mut sc, ou_a(), ou_a());
    lend_and_return(&mut sc, ou_a(), ou_a());
    sc.end();
}

#[test, expected_failure(abort_code = staking::ENotVoter)]
/// While another ID votes, the principal cannot.
fun principal_cannot_vote_while_assigned() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    set_voter(&mut sc, ou_a(), ou_b());
    lend_and_return(&mut sc, ou_a(), ou_a());
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotVoter)]
/// Once the principal takes the vote back, the old voter cannot vote.
fun old_voter_cannot_vote_after_reclaim() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    set_voter(&mut sc, ou_a(), ou_b());
    set_voter(&mut sc, ou_a(), ou_a());
    lend_and_return(&mut sc, ou_a(), ou_b());
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
/// The voter cannot pass the vote on or keep it from the principal.
fun voter_cannot_set_voter() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    set_voter(&mut sc, ou_a(), ou_b());
    sc.next_tx(ALICE);
    let mut d = bound(&sc, ou_a());
    let mut total = total_of(&sc, scope_a());
    staking::set_bound_voter(AUTH {}, &mut d, &mut total, ou_b(), ou_b(), sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staking::EWrongIssuer)]
fun other_issuer_cannot_set_voter() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    sc.next_tx(ALICE);
    let mut d = bound(&sc, ou_a());
    let mut total = total_of(&sc, scope_a());
    staking::set_bound_voter(OTHER_AUTH {}, &mut d, &mut total, ou_a(), ou_b(), sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotBound)]
fun set_voter_on_account_delegate_aborts() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    let mut d = delegate_of(&sc, scope_a(), ALICE);
    let mut total = total_of(&sc, scope_a());
    staking::set_bound_voter(AUTH {}, &mut d, &mut total, ou_a(), ou_b(), sc.ctx());
    abort 0
}

// === The scope's record of changes ===
//
// A reader that grants access by `power_at` asks the scope's `TotalStake`
// whether anything changed in an epoch. Stake coming in or going out writes
// an entry by changing the total. A held stake moving between delegates and
// a bound delegate changing voter change no total, so they write the entry
// on purpose.

/// Start epoch 2 with 300 staked to AUTH's delegate for `ou_a` since epoch 0,
/// so the total's history has no entry for epoch 2 yet.
fun quiet_epoch(): Scenario {
    let mut sc = setup();
    join(&mut sc, ou_a(), 300);
    sc.next_epoch(ALICE);
    sc.next_epoch(ALICE);
    assert!(sc.ctx().epoch() == 2);
    sc
}

#[test]
fun redelegate_held_marks_the_epoch_on_the_total() {
    let mut sc = quiet_epoch();
    sc.next_tx(VAULT);
    {
        let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut from = bound(&sc, ou_a());
        let mut to = delegate_of(&sc, scope_a(), BOB);
        let mut total = total_of(&sc, scope_a());
        assert!(staking::total_changed_in(&total, 0));
        assert!(!staking::total_changed_in(&total, 1));
        assert!(!staking::total_changed_in(&total, 2));
        staking::redelegate_held(
            AUTH {},
            &mut stake,
            &mut from,
            &mut to,
            &mut total,
            ou_a(),
            sc.ctx(),
        );
        assert!(staking::total_changed_in(&total, 2));
        assert!(!staking::total_changed_in(&total, 1));
        // The mark moves no weight: live and snapshot totals read as before.
        assert!(staking::total_power(&total) == 300);
        assert!(staking::total_at(&total, 2, sc.ctx()) == 300);
        sc.return_to_sender(stake);
        ts::return_shared(from);
        ts::return_shared(to);
        ts::return_shared(total);
    };
    sc.next_epoch(ALICE);
    {
        let total = total_of(&sc, scope_a());
        assert!(staking::total_at(&total, 3, sc.ctx()) == 300);
        ts::return_shared(total);
    };
    sc.end();
}

#[test]
fun set_bound_voter_marks_the_epoch_on_the_total() {
    let mut sc = quiet_epoch();
    set_voter(&mut sc, ou_a(), ou_b());
    sc.next_tx(ALICE);
    {
        let total = total_of(&sc, scope_a());
        assert!(staking::total_changed_in(&total, 2));
        assert!(!staking::total_changed_in(&total, 1));
        assert!(staking::total_power(&total) == 300);
        assert!(staking::total_at(&total, 2, sc.ctx()) == 300);
        ts::return_shared(total);
    };
    sc.end();
}

#[test]
/// Two marks in one epoch, and a mark in an epoch that already has an entry,
/// keep one entry per epoch.
fun marks_in_one_epoch_share_an_entry() {
    let mut sc = quiet_epoch();
    set_voter(&mut sc, ou_a(), ou_b());
    set_voter(&mut sc, ou_a(), ou_a());
    sc.next_tx(ALICE);
    {
        let total = total_of(&sc, scope_a());
        // Epoch 0 (the stake) and epoch 2 (both marks).
        assert!(staking::total_history_length(&total) == 2);
        ts::return_shared(total);
    };
    sc.end();
}

#[test]
/// The gap the module doc names: an account stake's `redelegate` was
/// published without the `TotalStake`, so it leaves no entry.
fun account_redelegate_leaves_no_entry() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    {
        let mut from = delegate_of(&sc, scope_a(), ALICE);
        let mut total = total_of(&sc, scope_a());
        staking::stake(&mut from, &mut total, mint(50, sc.ctx()), sc.ctx());
        ts::return_shared(from);
        ts::return_shared(total);
    };
    sc.next_epoch(ALICE);
    sc.next_tx(ALICE);
    {
        let mut stake = sc.take_from_sender<Stake<TOKEN>>();
        let mut from = delegate_of(&sc, scope_a(), ALICE);
        let mut to = delegate_of(&sc, scope_a(), BOB);
        staking::redelegate(&mut stake, &mut from, &mut to, sc.ctx());
        let total = total_of(&sc, scope_a());
        assert!(!staking::total_changed_in(&total, 1));
        sc.return_to_sender(stake);
        ts::return_shared(from);
        ts::return_shared(to);
        ts::return_shared(total);
    };
    sc.end();
}

#[test, expected_failure(abort_code = staking::EScopeMismatch)]
fun redelegate_held_with_another_scopes_total_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 300);
    sc.next_tx(VAULT);
    let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
    let mut from = bound(&sc, ou_a());
    let mut to = delegate_of(&sc, scope_a(), BOB);
    let mut total = total_of(&sc, scope_b());
    staking::redelegate_held(AUTH {}, &mut stake, &mut from, &mut to, &mut total, ou_a(), sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staking::EScopeMismatch)]
fun set_voter_with_another_scopes_total_aborts() {
    let mut sc = setup();
    join(&mut sc, ou_a(), 10);
    sc.next_tx(ALICE);
    let mut d = bound(&sc, ou_a());
    let mut total = total_of(&sc, scope_b());
    staking::set_bound_voter(AUTH {}, &mut d, &mut total, ou_a(), ou_b(), sc.ctx());
    abort 0
}

// === A held stake is bound to its issuer and principal ===
//
// The object has `store`, so it can end up anywhere: another vault, or an
// address. Whoever holds it, only its issuer acting for its principal can
// top it up, move it or unstake it.

/// AUTH's stake of 300 for `ou_a`, to its own bound delegate, taken from
/// VAULT with that delegate and the scope's total.
fun held(sc: &mut Scenario): (HeldStake<TOKEN>, Delegate<TOKEN>, TotalStake<TOKEN>) {
    join(sc, ou_a(), 300);
    sc.next_tx(VAULT);
    let stake = sc.take_from_sender<HeldStake<TOKEN>>();
    let total = total_of(sc, scope_a());
    (stake, bound(sc, ou_a()), total)
}

#[test]
fun held_stake_records_its_issuer_and_principal() {
    let mut sc = setup();
    let (stake, d, total) = held(&mut sc);
    assert!(staking::held_stake_issuer(&stake) == type_name::with_defining_ids<AUTH>());
    assert!(staking::held_stake_principal(&stake) == ou_a());
    sc.return_to_sender(stake);
    ts::return_shared(d);
    ts::return_shared(total);
    sc.end();
}

#[test, expected_failure(abort_code = staking::EWrongIssuer)]
/// Another module, even one naming the right principal, can't unstake it.
fun other_issuer_cannot_unstake_held() {
    let mut sc = setup();
    let (stake, mut d, mut total) = held(&mut sc);
    let coin = staking::unstake_held(OTHER_AUTH {}, stake, &mut d, &mut total, ou_a(), sc.ctx());
    coin.burn_for_testing();
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
/// The issuer can't unstake it for another principal: a stake that reached
/// another OU's vault stays locked there.
fun other_principal_cannot_unstake_held() {
    let mut sc = setup();
    let (stake, mut d, mut total) = held(&mut sc);
    let coin = staking::unstake_held(AUTH {}, stake, &mut d, &mut total, ou_b(), sc.ctx());
    coin.burn_for_testing();
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
fun other_principal_cannot_redelegate_held() {
    let mut sc = setup();
    let (mut stake, mut from, mut total) = held(&mut sc);
    let mut to = delegate_of(&sc, scope_a(), BOB);
    staking::redelegate_held(
        AUTH {},
        &mut stake,
        &mut from,
        &mut to,
        &mut total,
        ou_b(),
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = staking::EWrongIssuer)]
fun other_issuer_cannot_redelegate_held() {
    let mut sc = setup();
    let (mut stake, mut from, mut total) = held(&mut sc);
    let mut to = delegate_of(&sc, scope_a(), BOB);
    staking::redelegate_held(
        OTHER_AUTH {},
        &mut stake,
        &mut from,
        &mut to,
        &mut total,
        ou_a(),
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
fun other_principal_cannot_add_to_held() {
    let mut sc = setup();
    let (mut stake, mut d, mut total) = held(&mut sc);
    staking::add_stake_held(
        AUTH {},
        &mut stake,
        &mut d,
        &mut total,
        ou_b(),
        mint(1, sc.ctx()),
        sc.ctx(),
    );
    abort 0
}

// === Successors ===

fun set_successor(sc: &mut Scenario, principal: ID, successor: ID) {
    sc.next_tx(ALICE);
    let mut reg = sc.take_shared<StakingRegistry>();
    staking::set_successor(AUTH {}, &mut reg, principal, successor);
    ts::return_shared(reg);
}

#[test]
/// Once the issuer records a successor, the stake follows it: the successor
/// unstakes, and gets exactly the tokens.
fun stake_follows_a_recorded_successor() {
    let mut sc = setup();
    let (mut stake, mut d, mut total) = held(&mut sc);
    sc.return_to_sender(stake);
    ts::return_shared(d);
    ts::return_shared(total);
    set_successor(&mut sc, ou_a(), ou_b());
    // Recording it again changes nothing.
    set_successor(&mut sc, ou_a(), ou_b());

    sc.next_tx(VAULT);
    stake = sc.take_from_sender<HeldStake<TOKEN>>();
    total = total_of(&sc, scope_a());
    d = bound(&sc, ou_a());
    let reg = sc.take_shared<StakingRegistry>();
    assert!(staking::successor_of<AUTH>(&reg, ou_a()) == option::some(ou_b()));
    assert!(staking::successor_of<AUTH>(&reg, ou_b()).is_none());
    // Another issuer's records are its own.
    assert!(staking::successor_of<OTHER_AUTH>(&reg, ou_a()).is_none());
    staking::follow_successor(AUTH {}, &reg, &mut stake);
    assert!(staking::held_stake_principal(&stake) == ou_b());
    let coin = staking::unstake_held(AUTH {}, stake, &mut d, &mut total, ou_b(), sc.ctx());
    assert!(coin.value() == 300);
    coin.burn_for_testing();
    ts::return_shared(reg);
    ts::return_shared(d);
    ts::return_shared(total);
    sc.end();
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
/// After the stake has followed, the old principal can't use it.
fun predecessor_cannot_unstake_after_the_stake_followed() {
    let mut sc = setup();
    let (stake, d, total) = held(&mut sc);
    sc.return_to_sender(stake);
    ts::return_shared(d);
    ts::return_shared(total);
    set_successor(&mut sc, ou_a(), ou_b());
    sc.next_tx(VAULT);
    let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
    let mut total = total_of(&sc, scope_a());
    let mut d = bound(&sc, ou_a());
    let reg = sc.take_shared<StakingRegistry>();
    staking::follow_successor(AUTH {}, &reg, &mut stake);
    let coin = staking::unstake_held(AUTH {}, stake, &mut d, &mut total, ou_a(), sc.ctx());
    coin.burn_for_testing();
    abort 0
}

#[test, expected_failure(abort_code = staking::ENoSuccessor)]
fun follow_without_a_successor_aborts() {
    let mut sc = setup();
    let (mut stake, d, total) = held(&mut sc);
    ts::return_shared(d);
    ts::return_shared(total);
    let reg = sc.take_shared<StakingRegistry>();
    staking::follow_successor(AUTH {}, &reg, &mut stake);
    abort 0
}

#[test, expected_failure(abort_code = staking::ENoSuccessor)]
/// A successor another issuer recorded for the same principal doesn't count.
fun another_issuers_successor_does_not_count() {
    let mut sc = setup();
    let (stake, d, total) = held(&mut sc);
    sc.return_to_sender(stake);
    ts::return_shared(d);
    ts::return_shared(total);
    sc.next_tx(ALICE);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::set_successor(OTHER_AUTH {}, &mut reg, ou_a(), ou_b());
        ts::return_shared(reg);
    };
    sc.next_tx(VAULT);
    let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
    let reg = sc.take_shared<StakingRegistry>();
    staking::follow_successor(AUTH {}, &reg, &mut stake);
    abort 0
}

#[test, expected_failure(abort_code = staking::EWrongIssuer)]
fun other_issuer_cannot_move_the_stake_to_a_successor() {
    let mut sc = setup();
    let (stake, d, total) = held(&mut sc);
    sc.return_to_sender(stake);
    ts::return_shared(d);
    ts::return_shared(total);
    set_successor(&mut sc, ou_a(), ou_b());
    sc.next_tx(VAULT);
    let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
    let reg = sc.take_shared<StakingRegistry>();
    staking::follow_successor(OTHER_AUTH {}, &reg, &mut stake);
    abort 0
}

#[test, expected_failure(abort_code = staking::ESuccessorSet)]
/// A principal has one successor, for good.
fun a_second_successor_aborts() {
    let mut sc = setup();
    set_successor(&mut sc, ou_a(), ou_b());
    set_successor(&mut sc, ou_a(), scope_b());
    abort 0
}
