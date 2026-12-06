#[test_only]
module armature_staking::staking_tests;

use armature_staking::staking::{Self, Delegate, TotalStake, Stake, StakingRegistry, DelegateCap};
use sui::coin::{Self, Coin};
use sui::test_scenario::{Self as ts, Scenario};

public struct TOKEN has drop {}
public struct OTHER has drop {}

const ALICE: address = @0xA;
const BOB: address = @0xB;
const CAROL: address = @0xC;

fun scope_a(): ID { object::id_from_address(@0x5A) }

fun scope_b(): ID { object::id_from_address(@0x5B) }

fun mint(amount: u64, ctx: &mut TxContext): Coin<TOKEN> {
    coin::mint_for_testing<TOKEN>(amount, ctx)
}

/// Registry, one scope (A) for TOKEN, delegates for ALICE and BOB in scope A.
fun setup(): Scenario {
    let mut sc = ts::begin(ALICE);
    staking::init_for_testing(sc.ctx());
    sc.next_tx(ALICE);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::init_scope<TOKEN>(&mut reg, scope_a());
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

fun registry_id(): ID {
    ts::most_recent_id_shared<StakingRegistry>().destroy_some()
}

fun delegate_of(sc: &Scenario, owner: address): Delegate<TOKEN> {
    let addr = staking::delegate_address<TOKEN>(registry_id(), scope_a(), owner);
    sc.take_shared_by_id<Delegate<TOKEN>>(object::id_from_address(addr))
}

fun total_of(sc: &Scenario): TotalStake<TOKEN> {
    let addr = staking::total_stake_address<TOKEN>(registry_id(), scope_a());
    sc.take_shared_by_id<TotalStake<TOKEN>>(object::id_from_address(addr))
}

// === Registry ===

#[test]
fun registry_finds_scope_and_delegates() {
    let mut sc = setup();
    sc.next_tx(CAROL);
    {
        let reg = sc.take_shared<StakingRegistry>();
        assert!(staking::scope_exists<TOKEN>(&reg, scope_a()));
        assert!(!staking::scope_exists<TOKEN>(&reg, scope_b()));
        assert!(!staking::scope_exists<OTHER>(&reg, scope_a()));
        assert!(staking::delegate_exists<TOKEN>(&reg, scope_a(), ALICE));
        assert!(staking::delegate_exists<TOKEN>(&reg, scope_a(), BOB));
        assert!(!staking::delegate_exists<TOKEN>(&reg, scope_a(), CAROL));
        assert!(!staking::delegate_exists<TOKEN>(&reg, scope_b(), ALICE));
        ts::return_shared(reg);
    };
    sc.next_tx(CAROL);
    {
        let d = delegate_of(&sc, ALICE);
        assert!(staking::delegate_owner(&d) == ALICE);
        assert!(staking::delegate_scope(&d) == scope_a());
        assert!(staking::delegate_power(&d) == 0);
        ts::return_shared(d);
        let t = total_of(&sc);
        assert!(staking::total_scope(&t) == scope_a());
        ts::return_shared(t);
    };
    sc.next_tx(ALICE);
    {
        let cap = sc.take_from_sender<DelegateCap>();
        let d = delegate_of(&sc, ALICE);
        assert!(staking::cap_delegate(&cap) == object::id(&d));
        ts::return_shared(d);
        sc.return_to_sender(cap);
    };
    sc.end();
}

#[test, expected_failure(abort_code = staking::EScopeExists)]
fun second_total_for_same_scope_aborts() {
    let mut sc = setup();
    sc.next_tx(CAROL);
    let mut reg = sc.take_shared<StakingRegistry>();
    staking::init_scope<TOKEN>(&mut reg, scope_a());
    abort 0
}

#[test]
fun same_scope_other_coin_and_other_scope_are_separate() {
    let mut sc = setup();
    sc.next_tx(CAROL);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        staking::init_scope<OTHER>(&mut reg, scope_a());
        staking::init_scope<TOKEN>(&mut reg, scope_b());
        staking::register_delegate<TOKEN>(&mut reg, scope_b(), sc.ctx());
        ts::return_shared(reg);
    };
    sc.next_tx(ALICE);
    {
        let mut reg = sc.take_shared<StakingRegistry>();
        // ALICE already has a scope-A delegate; scope B is a separate key.
        staking::register_delegate<TOKEN>(&mut reg, scope_b(), sc.ctx());
        ts::return_shared(reg);
    };
    sc.end();
}

#[test, expected_failure(abort_code = staking::EDelegateExists)]
fun second_delegate_for_same_address_and_scope_aborts() {
    let mut sc = setup();
    sc.next_tx(ALICE);
    let mut reg = sc.take_shared<StakingRegistry>();
    staking::register_delegate<TOKEN>(&mut reg, scope_a(), sc.ctx());
    abort 0
}

// === Snapshot timing ===

#[test]
fun stake_counts_after_one_epoch_boundary_and_removal_is_immediate() {
    let mut sc = setup();
    // Epoch 0: CAROL stakes 100 to ALICE.
    sc.next_tx(CAROL);
    {
        let mut d = delegate_of(&sc, ALICE);
        let mut t = total_of(&sc);
        let c = mint(100, sc.ctx());
        staking::stake(&mut d, &mut t, c, sc.ctx());
        ts::return_shared(d);
        ts::return_shared(t);
    };
    let mut epoch = 0u64;
    while (epoch < 1) {
        sc.next_epoch(CAROL);
        epoch = epoch + 1;
    };
    // Epoch 1: proposals created now see 100 (end of epoch 0).
    sc.next_tx(CAROL);
    {
        let d = delegate_of(&sc, ALICE);
        let t = total_of(&sc);
        assert!(staking::power_at(&d, 1, sc.ctx()) == 100);
        assert!(staking::power_at(&d, 0, sc.ctx()) == 0);
        assert!(staking::total_at(&t, 1, sc.ctx()) == 100);
        ts::return_shared(d);
        ts::return_shared(t);
    };
    // Epoch 1: CAROL unstakes. Snapshot 1 keeps 100; snapshot 2 drops to 0.
    sc.next_tx(CAROL);
    {
        let mut d = delegate_of(&sc, ALICE);
        let mut t = total_of(&sc);
        let s = sc.take_from_sender<Stake<TOKEN>>();
        let c = staking::unstake(s, &mut d, &mut t, sc.ctx());
        assert!(c.value() == 100);
        c.burn_for_testing();
        assert!(staking::power_at(&d, 1, sc.ctx()) == 100);
        ts::return_shared(d);
        ts::return_shared(t);
    };
    sc.next_epoch(CAROL);
    sc.next_tx(CAROL);
    {
        let d = delegate_of(&sc, ALICE);
        let t = total_of(&sc);
        assert!(staking::power_at(&d, 2, sc.ctx()) == 0);
        assert!(staking::power_at(&d, 1, sc.ctx()) == 100);
        assert!(staking::total_at(&t, 2, sc.ctx()) == 0);
        ts::return_shared(d);
        ts::return_shared(t);
    };
    sc.end();
}

#[test]
fun stake_added_during_window_counts_only_once_aged() {
    let mut ctx = tx_context::dummy();
    let mut d = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let s1 = staking::stake_for_testing(&mut d, &mut t, mint(50, &mut ctx), &mut ctx); // epoch 0
    advance(&mut ctx, 2);
    let s2 = staking::stake_for_testing(&mut d, &mut t, mint(30, &mut ctx), &mut ctx); // epoch 2
    advance(&mut ctx, 3); // epoch 5
    // Each snapshot reads the end of the epoch before it: 50 until the end of
    // epoch 2, then 80.
    assert!(staking::power_at(&d, 1, &ctx) == 50);
    assert!(staking::power_at(&d, 2, &ctx) == 50);
    assert!(staking::power_at(&d, 3, &ctx) == 80);
    assert!(staking::power_at(&d, 5, &ctx) == 80);
    assert!(staking::total_at(&t, 5, &ctx) == 80);
    burn(staking::unstake(s1, &mut d, &mut t, &mut ctx));
    burn(staking::unstake(s2, &mut d, &mut t, &mut ctx));
    staking::destroy_delegate_for_testing(d);
    staking::destroy_total_for_testing(t);
}

#[test]
fun redelegation_mid_window_never_counts_twice() {
    let mut ctx = tx_context::dummy();
    let mut a = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut b = staking::new_delegate_for_testing<TOKEN>(scope_a(), BOB, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let mut s = staking::stake_for_testing(&mut a, &mut t, mint(100, &mut ctx), &mut ctx);
    advance(&mut ctx, 4); // epoch 4
    staking::redelegate(&mut s, &mut a, &mut b, &ctx);
    // Snapshot 4 (created before the move): A 100, B 0.
    assert!(staking::power_at(&a, 4, &ctx) == 100);
    assert!(staking::power_at(&b, 4, &ctx) == 0);
    advance(&mut ctx, 1); // epoch 5
    // Snapshot 5 (end of 4): A lost it, B has it. Never both.
    assert!(staking::power_at(&a, 5, &ctx) == 0);
    assert!(staking::power_at(&b, 5, &ctx) == 100);
    assert!(staking::total_at(&t, 5, &ctx) == 100);
    advance(&mut ctx, 3); // epoch 8
    // Every snapshot counts the stake once: A up to 4, B from 5.
    let mut snap = 1;
    while (snap <= 8) {
        let sum = staking::power_at(&a, snap, &ctx) + staking::power_at(&b, snap, &ctx);
        assert!(sum == 100);
        snap = snap + 1;
    };
    assert!(staking::power_at(&b, 4, &ctx) == 0);
    assert!(staking::power_at(&a, 7, &ctx) == 0);
    burn(staking::unstake(s, &mut b, &mut t, &mut ctx));
    staking::destroy_delegate_for_testing(a);
    staking::destroy_delegate_for_testing(b);
    staking::destroy_total_for_testing(t);
}

#[test, expected_failure(abort_code = staking::ESnapshotInFuture)]
fun power_at_future_snapshot_aborts() {
    let mut ctx = tx_context::dummy();
    let d = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    staking::power_at(&d, 1, &ctx);
    abort 0
}

#[test, expected_failure(abort_code = staking::ESnapshotTooOld)]
fun power_at_snapshot_older_than_max_aborts() {
    let mut ctx = tx_context::dummy();
    let d = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    advance(&mut ctx, staking::max_voting_epochs() + 1);
    staking::power_at(&d, 0, &ctx);
    abort 0
}

#[test, expected_failure(abort_code = staking::ESnapshotTooOld)]
fun total_at_snapshot_older_than_max_aborts() {
    let mut ctx = tx_context::dummy();
    let t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    advance(&mut ctx, 20);
    staking::total_at(&t, 5, &ctx);
    abort 0
}

#[test, expected_failure(abort_code = staking::ESnapshotInFuture)]
fun total_at_future_snapshot_aborts() {
    let mut ctx = tx_context::dummy();
    let t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    staking::total_at(&t, 3, &ctx);
    abort 0
}

#[test]
fun oldest_readable_snapshot_is_max_voting_epochs_back() {
    let mut ctx = tx_context::dummy();
    let mut d = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let s = staking::stake_for_testing(&mut d, &mut t, mint(7, &mut ctx), &mut ctx);
    advance(&mut ctx, 3 + staking::max_voting_epochs());
    assert!(staking::power_at(&d, 3, &ctx) == 7);
    burn(staking::unstake(s, &mut d, &mut t, &mut ctx));
    staking::destroy_delegate_for_testing(d);
    staking::destroy_total_for_testing(t);
}

// === Pruning ===

#[test]
fun untouched_objects_keep_their_value_for_long_periods() {
    let mut ctx = tx_context::dummy();
    let mut d = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let s = staking::stake_for_testing(&mut d, &mut t, mint(42, &mut ctx), &mut ctx);
    advance(&mut ctx, 500);
    assert!(staking::power_at(&d, 500, &ctx) == 42);
    assert!(staking::power_at(&d, 486, &ctx) == 42);
    assert!(staking::total_at(&t, 500, &ctx) == 42);
    // A write long after: the old entry becomes the base, reads stay right.
    let s2 = staking::stake_for_testing(&mut d, &mut t, mint(8, &mut ctx), &mut ctx);
    assert!(staking::delegate_history_length(&d) <= 2);
    assert!(staking::power_at(&d, 500, &ctx) == 42);
    advance(&mut ctx, 3);
    assert!(staking::power_at(&d, 503, &ctx) == 50);
    assert!(staking::power_at(&d, 501, &ctx) == 50);
    burn(staking::unstake(s, &mut d, &mut t, &mut ctx));
    burn(staking::unstake(s2, &mut d, &mut t, &mut ctx));
    staking::destroy_delegate_for_testing(d);
    staking::destroy_total_for_testing(t);
}

#[test]
/// Writes every epoch for 80 epochs: history stays bounded, and every
/// readable snapshot matches a reference computed from the unpruned log.
fun pruning_keeps_history_bounded_and_reads_exact() {
    let mut ctx = tx_context::dummy();
    let mut d = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let mut stakes = vector<Stake<TOKEN>>[];
    let mut log = vector<u64>[]; // log[e] = value at end of epoch e
    let bound = staking::max_voting_epochs() + staking::min_stake_epochs() + 2;
    let mut rng = 0x9E3779B97F4A7C15u64;
    let mut e = 0;
    while (e < 80) {
        rng = xorshift(rng);
        // Two writes per epoch (so overwrite-in-place is exercised), sometimes one unstake.
        stakes.push_back(
            staking::stake_for_testing(&mut d, &mut t, mint(1 + rng % 50, &mut ctx), &mut ctx),
        );
        if (rng % 3 == 0 && stakes.length() > 1) {
            let idx = (rng >> 8) % stakes.length();
            let s = stakes.swap_remove(idx);
            burn(staking::unstake(s, &mut d, &mut t, &mut ctx));
        } else {
            stakes.push_back(
                staking::stake_for_testing(&mut d, &mut t, mint(1, &mut ctx), &mut ctx),
            );
        };
        assert!(staking::delegate_history_length(&d) <= bound);
        assert!(staking::total_history_length(&t) <= bound);
        log.push_back(staking::delegate_power(&d));
        // Every readable snapshot matches the reference.
        let max = staking::max_voting_epochs();
        let lo = if (e > max) e - max else 0;
        let mut s = lo;
        while (s <= e) {
            let expect = reference_lowest(&log, s);
            assert!(staking::power_at(&d, s, &ctx) == expect);
            assert!(staking::total_at(&t, s, &ctx) == expect);
            s = s + 1;
        };
        advance(&mut ctx, 1);
        e = e + 1;
    };
    drain(stakes, &mut d, &mut t, &mut ctx);
    staking::destroy_delegate_for_testing(d);
    staking::destroy_total_for_testing(t);
}

// === Randomized invariants ===

#[test]
/// Random sequences of stake, top-up, redelegate and unstake across four
/// delegates: each delegate's power equals the sum of the stakes pointing at
/// it, the total equals the sum of all stakes, and at every readable snapshot
/// the total is at least the sum of the delegates' weights.
fun random_sequences_keep_sums_exact() {
    let mut ctx = tx_context::dummy();
    let mut ds = vector[
        staking::new_delegate_for_testing<TOKEN>(scope_a(), @0x1, &mut ctx),
        staking::new_delegate_for_testing<TOKEN>(scope_a(), @0x2, &mut ctx),
        staking::new_delegate_for_testing<TOKEN>(scope_a(), @0x3, &mut ctx),
        staking::new_delegate_for_testing<TOKEN>(scope_a(), @0x4, &mut ctx),
    ];
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let mut stakes = vector<Stake<TOKEN>>[];
    let mut owner_idx = vector<u64>[]; // which delegate each stake points at
    let mut rng = 0xD1B54A32D192ED03u64;
    let mut step = 0u64;
    while (step < 160) {
        rng = xorshift(rng);
        let op = rng % 10;
        let di = (rng >> 16) % 4;
        let amount = 1 + (rng >> 24) % 1_000;
        if (op < 4 || stakes.is_empty()) {
            let s = staking::stake_for_testing(
                &mut ds[di],
                &mut t,
                mint(amount, &mut ctx),
                &mut ctx,
            );
            stakes.push_back(s);
            owner_idx.push_back(di);
        } else if (op < 6) {
            let si = (rng >> 40) % stakes.length();
            let cur = owner_idx[si];
            staking::add_stake(&mut stakes[si], &mut ds[cur], &mut t, mint(amount, &mut ctx), &ctx);
        } else if (op < 8) {
            let si = (rng >> 40) % stakes.length();
            let cur = owner_idx[si];
            if (cur != di) {
                move_between(&mut ds, &mut stakes[si], cur, di, &ctx);
                *&mut owner_idx[si] = di;
            };
        } else {
            let si = (rng >> 40) % stakes.length();
            let cur = owner_idx[si];
            let s = stakes.swap_remove(si);
            owner_idx.swap_remove(si);
            burn(staking::unstake(s, &mut ds[cur], &mut t, &mut ctx));
        };
        check_sums(&ds, &t, &stakes, &owner_idx);
        if (rng % 7 == 0) {
            advance(&mut ctx, 1 + (rng >> 50) % 3);
            check_snapshot_bound(&ds, &t, &ctx);
        };
        step = step + 1;
    };
    // Every stake can still exit.
    while (!stakes.is_empty()) {
        let s = stakes.pop_back();
        let cur = owner_idx.pop_back();
        burn(staking::unstake(s, &mut ds[cur], &mut t, &mut ctx));
    };
    assert!(staking::total_power(&t) == 0);
    stakes.destroy_empty();
    while (!ds.is_empty()) {
        let d = ds.pop_back();
        assert!(staking::delegate_power(&d) == 0);
        staking::destroy_delegate_for_testing(d);
    };
    ds.destroy_empty();
    staking::destroy_total_for_testing(t);
}

// === Exit ===

#[test]
fun unstake_succeeds_after_redelegations_topups_and_long_idle() {
    let mut ctx = tx_context::dummy();
    let mut a = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut b = staking::new_delegate_for_testing<TOKEN>(scope_a(), BOB, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let mut s = staking::stake_for_testing(&mut a, &mut t, mint(10, &mut ctx), &mut ctx);
    staking::add_stake(&mut s, &mut a, &mut t, mint(5, &mut ctx), &ctx);
    advance(&mut ctx, 2);
    staking::redelegate(&mut s, &mut a, &mut b, &ctx);
    staking::redelegate(&mut s, &mut b, &mut a, &ctx);
    advance(&mut ctx, 1_000);
    let c = staking::unstake(s, &mut a, &mut t, &mut ctx);
    assert!(c.value() == 15);
    burn(c);
    assert!(staking::delegate_power(&a) == 0 && staking::delegate_power(&b) == 0);
    assert!(staking::total_power(&t) == 0);
    staking::destroy_delegate_for_testing(a);
    staking::destroy_delegate_for_testing(b);
    staking::destroy_total_for_testing(t);
}

#[test, expected_failure(abort_code = staking::EWrongDelegate)]
fun unstake_with_wrong_delegate_aborts() {
    let mut ctx = tx_context::dummy();
    let mut a = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut b = staking::new_delegate_for_testing<TOKEN>(scope_a(), BOB, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let s = staking::stake_for_testing(&mut a, &mut t, mint(10, &mut ctx), &mut ctx);
    burn(staking::unstake(s, &mut b, &mut t, &mut ctx));
    abort 0
}

#[test, expected_failure(abort_code = staking::EScopeMismatch)]
fun stake_with_total_of_other_scope_aborts() {
    let mut ctx = tx_context::dummy();
    let mut a = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_b(), &mut ctx);
    let _s = staking::stake_for_testing(&mut a, &mut t, mint(10, &mut ctx), &mut ctx);
    abort 0
}

#[test, expected_failure(abort_code = staking::EScopeMismatch)]
fun redelegate_across_scopes_aborts() {
    let mut ctx = tx_context::dummy();
    let mut a = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut b = staking::new_delegate_for_testing<TOKEN>(scope_b(), BOB, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let mut s = staking::stake_for_testing(&mut a, &mut t, mint(10, &mut ctx), &mut ctx);
    staking::redelegate(&mut s, &mut a, &mut b, &ctx);
    abort 0
}

#[test, expected_failure(abort_code = staking::EScopeMismatch)]
fun unstake_with_total_of_other_scope_aborts() {
    let mut ctx = tx_context::dummy();
    let mut a = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let mut t2 = staking::new_total_for_testing<TOKEN>(scope_b(), &mut ctx);
    let s = staking::stake_for_testing(&mut a, &mut t, mint(10, &mut ctx), &mut ctx);
    burn(staking::unstake(s, &mut a, &mut t2, &mut ctx));
    abort 0
}

#[test, expected_failure(abort_code = staking::EZeroAmount)]
fun zero_stake_aborts() {
    let mut ctx = tx_context::dummy();
    let mut a = staking::new_delegate_for_testing<TOKEN>(scope_a(), ALICE, &mut ctx);
    let mut t = staking::new_total_for_testing<TOKEN>(scope_a(), &mut ctx);
    let _s = staking::stake_for_testing(&mut a, &mut t, mint(0, &mut ctx), &mut ctx);
    abort 0
}

// === Helpers ===

fun advance(ctx: &mut TxContext, n: u64) {
    let mut i = 0;
    while (i < n) {
        ctx.increment_epoch_number();
        i = i + 1;
    };
}

fun burn(c: Coin<TOKEN>) { c.burn_for_testing(); }

fun drain(
    mut stakes: vector<Stake<TOKEN>>,
    d: &mut Delegate<TOKEN>,
    t: &mut TotalStake<TOKEN>,
    ctx: &mut TxContext,
) {
    while (!stakes.is_empty()) {
        let s = stakes.pop_back();
        burn(staking::unstake(s, d, t, ctx));
    };
    stakes.destroy_empty();
}

fun xorshift(mut x: u64): u64 {
    x = x ^ (x << 13);
    x = x ^ (x >> 7);
    x = x ^ (x << 17);
    x
}

/// Lowest of log[s-w..s-1] (w = min_stake_epochs), zero for epochs before 0.
fun reference_lowest(log: &vector<u64>, s: u64): u64 {
    let w = staking::min_stake_epochs();
    if (s < w) return 0;
    let mut low = log[s - w];
    let mut e = s - w + 1;
    while (e < s) {
        if (log[e] < low) low = log[e];
        e = e + 1;
    };
    low
}

/// Redelegate `stake` from ds[i] to ds[j] (i != j): take both out of the
/// vector, move the stake, put them back in place.
fun move_between(
    ds: &mut vector<Delegate<TOKEN>>,
    stake: &mut Stake<TOKEN>,
    i: u64,
    j: u64,
    ctx: &TxContext,
) {
    let (lo, hi) = if (i < j) (i, j) else (j, i);
    let mut dhi = ds.remove(hi);
    let mut dlo = ds.remove(lo);
    if (i < j) staking::redelegate(stake, &mut dlo, &mut dhi, ctx)
    else staking::redelegate(stake, &mut dhi, &mut dlo, ctx);
    ds.insert(dlo, lo);
    ds.insert(dhi, hi);
}

fun check_sums(
    ds: &vector<Delegate<TOKEN>>,
    t: &TotalStake<TOKEN>,
    stakes: &vector<Stake<TOKEN>>,
    owner_idx: &vector<u64>,
) {
    let mut sums = vector[0, 0, 0, 0];
    let mut all = 0;
    let mut i = 0;
    while (i < stakes.length()) {
        let amt = staking::stake_amount(&stakes[i]);
        *&mut sums[owner_idx[i]] = sums[owner_idx[i]] + amt;
        all = all + amt;
        i = i + 1;
    };
    let mut k = 0;
    while (k < 4) {
        assert!(staking::delegate_power(&ds[k]) == sums[k]);
        k = k + 1;
    };
    assert!(staking::total_power(t) == all);
}

fun check_snapshot_bound(ds: &vector<Delegate<TOKEN>>, t: &TotalStake<TOKEN>, ctx: &TxContext) {
    let now = ctx.epoch();
    let max = staking::max_voting_epochs();
    let mut s = if (now > max) now - max else 0;
    while (s <= now) {
        let mut sum = 0;
        let mut k = 0;
        while (k < 4) {
            sum = sum + staking::power_at(&ds[k], s, ctx);
            k = k + 1;
        };
        assert!(staking::total_at(t, s, ctx) >= sum);
        s = s + 1;
    };
}
