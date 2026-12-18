/// Held stakes and delegates: `HeldStake`, `HeldDelegateCap` and the
/// `DelegateCap` loan. They must count exactly like `Stake` and `DelegateCap`,
/// return exactly what was staked, and never let a loan destroy an account's
/// cap.
#[test_only]
module armature_staking::held_tests;

use armature_staking::staking::{
    Self,
    Delegate,
    DelegateCap,
    HeldDelegateCap,
    HeldStake,
    Stake,
    StakingRegistry,
    TotalStake
};
use sui::coin::{Self, Coin};
use sui::test_scenario::{Self as ts, Scenario};

public struct TOKEN has drop {}

const ALICE: address = @0xA;
const BOB: address = @0xB;
/// Stands in for an OU: it receives held objects, as a vault would.
const VAULT: address = @0x7A;

fun scope_a(): ID { object::id_from_address(@0x5A) }

fun scope_b(): ID { object::id_from_address(@0x5B) }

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

/// Register a held delegate in scope A with `amount` staked, and send the cap
/// and the stake to VAULT. Returns the held cap's ID.
fun join(sc: &mut Scenario, amount: u64): ID {
    sc.next_tx(ALICE);
    // Find the total before taking the registry: `registry_id` reads it.
    let mut total = total_of(sc, scope_a());
    let mut reg = sc.take_shared<StakingRegistry>();
    let (cap, stake) = staking::register_held_delegate_with_stake(
        &mut reg,
        &mut total,
        mint(amount, sc.ctx()),
        sc.ctx(),
    );
    let cap_id = object::id(&cap);
    transfer::public_transfer(cap, VAULT);
    transfer::public_transfer(stake, VAULT);
    ts::return_shared(reg);
    ts::return_shared(total);
    cap_id
}

/// The held delegate whose cap is `cap_id`: its owner is the cap's address.
fun held_delegate(sc: &Scenario, cap_id: ID): Delegate<TOKEN> {
    delegate_of(sc, scope_a(), object::id_to_address(&cap_id))
}

// === Registration ===

#[test]
fun register_with_stake_registers_derived_delegate_and_stakes() {
    let mut sc = setup();
    let cap_id = join(&mut sc, 250);
    let owner = object::id_to_address(&cap_id);
    sc.next_tx(VAULT);
    {
        let cap = sc.take_from_sender<HeldDelegateCap>();
        let d = held_delegate(&sc, cap_id);
        assert!(staking::held_cap_delegate(&cap) == object::id(&d));
        assert!(staking::delegate_owner(&d) == owner);
        assert!(staking::delegate_scope(&d) == scope_a());
        assert!(staking::delegate_power(&d) == 250);

        let stake = sc.take_from_sender<HeldStake<TOKEN>>();
        assert!(staking::held_stake_amount(&stake) == 250);
        assert!(staking::held_stake_delegate(&stake) == object::id(&d));

        let total = total_of(&sc, scope_a());
        assert!(staking::total_power(&total) == 250);

        ts::return_shared(d);
        ts::return_shared(total);
        sc.return_to_sender(cap);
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
fun register_held_delegate_then_stake_held() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    let cap_id = {
        let mut reg = sc.take_shared<StakingRegistry>();
        let cap = staking::register_held_delegate<TOKEN>(&mut reg, scope_a(), sc.ctx());
        let id = object::id(&cap);
        transfer::public_transfer(cap, VAULT);
        ts::return_shared(reg);
        id
    };
    sc.next_tx(ALICE);
    {
        let mut d = held_delegate(&sc, cap_id);
        let mut total = total_of(&sc, scope_a());
        assert!(staking::delegate_power(&d) == 0);
        let stake = staking::stake_held(&mut d, &mut total, mint(40, sc.ctx()), sc.ctx());
        assert!(staking::delegate_power(&d) == 40);
        assert!(staking::total_power(&total) == 40);
        transfer::public_transfer(stake, VAULT);
        ts::return_shared(d);
        ts::return_shared(total);
    };
    sc.end();
}

#[test]
fun each_held_delegate_is_distinct() {
    let mut sc = setup();
    let a = join(&mut sc, 10);
    let b = join(&mut sc, 20);
    assert!(a != b);
    sc.next_tx(ALICE);
    {
        let da = held_delegate(&sc, a);
        let db = held_delegate(&sc, b);
        assert!(object::id(&da) != object::id(&db));
        assert!(staking::delegate_power(&da) == 10);
        assert!(staking::delegate_power(&db) == 20);
        ts::return_shared(da);
        ts::return_shared(db);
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
        let held = staking::stake_held(&mut db, &mut total, mint(100, sc.ctx()), sc.ctx());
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
    let cap_id = join(&mut sc, 100);
    sc.next_tx(VAULT);
    {
        let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut d = held_delegate(&sc, cap_id);
        let mut total = total_of(&sc, scope_a());
        staking::add_stake_held(&mut stake, &mut d, &mut total, mint(50, sc.ctx()), sc.ctx());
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
    let cap_id = join(&mut sc, 300);
    sc.next_tx(VAULT);
    {
        let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut from = held_delegate(&sc, cap_id);
        let mut to = delegate_of(&sc, scope_a(), BOB);
        staking::redelegate_held(&mut stake, &mut from, &mut to, sc.ctx());
        assert!(staking::held_stake_delegate(&stake) == object::id(&to));
        assert!(staking::delegate_power(&from) == 0);
        assert!(staking::delegate_power(&to) == 300);
        let total = total_of(&sc, scope_a());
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
    let cap_id = join(&mut sc, 700);
    sc.next_tx(VAULT);
    {
        let mut stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut d = held_delegate(&sc, cap_id);
        let mut total = total_of(&sc, scope_a());
        staking::add_stake_held(&mut stake, &mut d, &mut total, mint(55, sc.ctx()), sc.ctx());
        let coin = staking::unstake_held(stake, &mut d, &mut total, sc.ctx());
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
    let cap_id = join(&mut sc, 10);
    sc.next_tx(VAULT);
    {
        let stake = sc.take_from_sender<HeldStake<TOKEN>>();
        let mut d = held_delegate(&sc, cap_id);
        let mut total = total_of(&sc, scope_a());
        assert!(staking::total_power(&total) == 100);
        let coin = staking::unstake_held(stake, &mut d, &mut total, sc.ctx());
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
    join(&mut sc, 10);
    sc.next_tx(VAULT);
    let stake = sc.take_from_sender<HeldStake<TOKEN>>();
    let mut other = delegate_of(&sc, scope_a(), BOB);
    let mut total = total_of(&sc, scope_a());
    let coin = staking::unstake_held(stake, &mut other, &mut total, sc.ctx());
    transfer::public_transfer(coin, VAULT);
    abort 0
}

#[test, expected_failure(abort_code = staking::EScopeMismatch)]
fun stake_held_wrong_scope_total_aborts() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    let mut d = delegate_of(&sc, scope_a(), ALICE);
    let mut total_b = total_of(&sc, scope_b());
    let stake = staking::stake_held(&mut d, &mut total_b, mint(1, sc.ctx()), sc.ctx());
    transfer::public_transfer(stake, VAULT);
    abort 0
}

#[test, expected_failure(abort_code = staking::EZeroAmount)]
fun register_with_zero_stake_aborts() {
    let mut sc = setup();
    join(&mut sc, 0);
    abort 0
}

// === Loans ===

#[test]
fun lent_cap_names_held_delegate() {
    let mut sc = setup();
    let cap_id = join(&mut sc, 10);
    sc.next_tx(VAULT);
    {
        let held = sc.take_from_sender<HeldDelegateCap>();
        let (cap, loan) = staking::lend_delegate_cap(&held, sc.ctx());
        assert!(staking::cap_delegate(&cap) == staking::held_cap_delegate(&held));
        assert!(staking::loan_held_cap(&loan) == cap_id);
        staking::return_delegate_cap(cap, loan);
        sc.return_to_sender(held);
    };
    sc.end();
}

#[test, expected_failure(abort_code = staking::ELoanMismatch)]
/// Two loans from one held cap cannot be returned crosswise.
fun return_swapped_loans_aborts() {
    let mut sc = setup();
    join(&mut sc, 10);
    sc.next_tx(VAULT);
    let held = sc.take_from_sender<HeldDelegateCap>();
    let (cap1, loan1) = staking::lend_delegate_cap(&held, sc.ctx());
    let (cap2, loan2) = staking::lend_delegate_cap(&held, sc.ctx());
    staking::return_delegate_cap(cap2, loan1);
    staking::return_delegate_cap(cap1, loan2);
    abort 0
}

#[test, expected_failure(abort_code = staking::ELoanMismatch)]
/// A loan cannot be used to destroy an account's DelegateCap.
fun return_account_cap_aborts() {
    let mut sc = setup();
    join(&mut sc, 10);
    sc.next_tx(VAULT);
    let held = sc.take_from_sender<HeldDelegateCap>();
    let (_lent, loan) = staking::lend_delegate_cap(&held, sc.ctx());
    sc.next_tx(ALICE);
    let alice_cap = sc.take_from_sender<DelegateCap>();
    staking::return_delegate_cap(alice_cap, loan);
    transfer::public_transfer(held, VAULT);
    abort 0
}
