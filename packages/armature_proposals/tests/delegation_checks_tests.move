/// Each object a delegation handler takes is tied to the ticket's OU or to
/// the payload. These tests pass one wrong object at a time and expect the
/// check that names it. The flows in `delegation_ops_tests` only ever pass
/// the right objects, so without these a dropped check would go unnoticed.
///
/// Tickets are synthesized with every permission bit, so a test reaches the
/// check it names and nothing else decides the outcome.
#[test_only]
module armature_proposals::delegation_checks_tests;

use armature::capability_vault::CapabilityVault;
use armature::governance;
use armature::lifecycle_ops;
use armature::ou::{Self, OU};
use armature::proposal::{Self, ExecutionTicket, Proposal};
use armature::spawn_ou;
use armature::staked_voting;
use armature::treasury_vault::TreasuryVault;
use armature::update_metadata::{Self, UpdateMetadata};
use armature_proposals::assign_delegate_voter;
use armature_proposals::cast_delegate_vote;
use armature_proposals::delegation_ops::{Self, DelegationAuth};
use armature_proposals::join_as_delegate;
use armature_proposals::redelegate_stake;
use armature_proposals::stake_to_delegate;
use armature_proposals::unstake_to_treasury;
use armature_staking::staking::{
    Self,
    Delegate,
    DelegateCap,
    HeldStake,
    StakingRegistry,
    TotalStake
};
use std::string;
use sui::clock;
use sui::coin;
use sui::sui::SUI;
use sui::test_scenario::{Self as ts, Scenario};

const ADMIN: address = @0xA;
/// Account delegates in B's scope.
const D1: address = @0xD1;
const D2: address = @0xD2;
const FUNDS: u64 = 1_000;

/// `a` acts in these tests. `c` is another Board OU, whose objects stand in
/// for "not the ticket's". `b` is the staked OU that `a` stakes and votes in.
public struct World has copy, drop { reg: ID, a: ID, b: ID, c: ID }

fun board(sc: &mut Scenario, name: vector<u8>): ID {
    ou::create(
        &governance::init_board(vector[ADMIN]),
        string::utf8(name),
        string::utf8(b""),
        sc.ctx(),
    )
}

/// The three OUs, B's scope with delegates D1 (100 staked) and D2, and
/// FUNDS in A's treasury.
fun world(): (Scenario, World) {
    let mut sc = ts::begin(ADMIN);
    staking::init_for_testing(sc.ctx());
    sc.next_tx(ADMIN);
    let reg = ts::most_recent_id_shared<StakingRegistry>().destroy_some();
    let a = board(&mut sc, b"A");
    let c = board(&mut sc, b"C");
    let b = ou::create(
        &governance::init_staked<SUI>(1, 1, 1, vector[]),
        string::utf8(b"B"),
        string::utf8(b""),
        sc.ctx(),
    );
    let w = World { reg, a, b, c };
    sc.next_tx(D1);
    {
        let mut r = sc.take_shared_by_id<StakingRegistry>(reg);
        staking::init_scope<SUI>(&mut r, b);
        staking::register_delegate<SUI>(&mut r, b, sc.ctx());
        ts::return_shared(r);
    };
    sc.next_tx(D2);
    {
        let mut r = sc.take_shared_by_id<StakingRegistry>(reg);
        staking::register_delegate<SUI>(&mut r, b, sc.ctx());
        ts::return_shared(r);
    };
    sc.next_tx(D1);
    {
        let mut d = delegate(&sc, w, b, D1);
        let mut t = total(&sc, w, b);
        staking::stake(&mut d, &mut t, coin::mint_for_testing<SUI>(100, sc.ctx()), sc.ctx());
        ts::return_shared(d);
        ts::return_shared(t);
    };
    sc.next_tx(ADMIN);
    {
        let ou = the_ou(&sc, a);
        let mut t = treasury(&sc, &ou);
        t.deposit(coin::mint_for_testing<SUI>(FUNDS, sc.ctx()), sc.ctx());
        ts::return_shared(t);
        ts::return_shared(ou);
    };
    sc.next_tx(ADMIN);
    (sc, w)
}

fun delegate_id(w: World, scope: ID, owner: address): ID {
    object::id_from_address(staking::delegate_address<SUI>(w.reg, scope, owner))
}

fun delegate(sc: &Scenario, w: World, scope: ID, owner: address): Delegate<SUI> {
    sc.take_shared_by_id<Delegate<SUI>>(delegate_id(w, scope, owner))
}

/// The owner address of an OU's bound delegate.
fun bound(ou_id: ID): address { staking::bound_owner<DelegationAuth>(ou_id) }

fun total(sc: &Scenario, w: World, scope: ID): TotalStake<SUI> {
    let addr = staking::total_stake_address<SUI>(w.reg, scope);
    sc.take_shared_by_id<TotalStake<SUI>>(object::id_from_address(addr))
}

fun the_ou(sc: &Scenario, id: ID): OU { sc.take_shared_by_id<OU>(id) }

fun treasury(sc: &Scenario, ou: &OU): TreasuryVault {
    sc.take_shared_by_id<TreasuryVault>(ou.treasury_id())
}

fun vault(sc: &Scenario, ou: &OU): CapabilityVault {
    sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id())
}

/// A ticket for `payload` on OU `ou_id`, holding every permission bit.
fun ticket<P: store>(ou_id: ID, payload: P): ExecutionTicket<P> {
    proposal::new_standalone_ticket_for_testing(
        ou_id,
        object::id_from_address(@0x1),
        payload,
        0,
        0,
    )
}

/// A joins B with FUNDS, so A has a bound delegate there and a held stake
/// in its vault. Returns the stake's ID.
fun join(sc: &mut Scenario, w: World): ID {
    sc.next_tx(ADMIN);
    let a = the_ou(sc, w.a);
    let mut t = treasury(sc, &a);
    let mut v = vault(sc, &a);
    let mut tot = total(sc, w, w.b);
    let mut r = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::execute_join_as_delegate<SUI>(
        &a,
        &mut t,
        &mut v,
        &mut r,
        &mut tot,
        ticket(w.a, join_as_delegate::new<SUI>(w.b, FUNDS)),
        sc.ctx(),
    );
    let stake_id = v.ids_for_type<HeldStake<SUI>>()[0];
    ts::return_shared(a);
    ts::return_shared(t);
    ts::return_shared(v);
    ts::return_shared(tot);
    ts::return_shared(r);
    sc.next_tx(ADMIN);
    stake_id
}

/// A scope whose ID is A's own, with D2's delegate in it. Nothing in the
/// handlers lets A stake there; a stake could still arrive by `AdoptCap`.
fun own_scope_delegate(sc: &mut Scenario, w: World): ID {
    sc.next_tx(D2);
    let mut r = sc.take_shared_by_id<StakingRegistry>(w.reg);
    staking::init_scope<SUI>(&mut r, w.a);
    staking::register_delegate<SUI>(&mut r, w.a, sc.ctx());
    ts::return_shared(r);
    sc.next_tx(ADMIN);
    delegate_id(w, w.a, D2)
}

/// D1 opens a proposal on B once its stake counts. Returns the proposal's ID.
fun b_proposal(sc: &mut Scenario, w: World): ID {
    sc.next_epoch(D1);
    sc.next_tx(D1);
    {
        let b = the_ou(sc, w.b);
        let d = delegate(sc, w, w.b, D1);
        let cap = sc.take_from_sender<DelegateCap>();
        let tot = total(sc, w, w.b);
        let clock = clock::create_for_testing(sc.ctx());
        staked_voting::submit_proposal<UpdateMetadata, SUI>(
            &b,
            &d,
            &cap,
            &tot,
            option::none(),
            update_metadata::new(string::utf8(b"ipfs://x")),
            &clock,
            sc.ctx(),
        );
        clock.destroy_for_testing();
        ts::return_shared(b);
        ts::return_shared(d);
        ts::return_shared(tot);
        sc.return_to_sender(cap);
    };
    sc.next_tx(ADMIN);
    ts::most_recent_id_shared<Proposal<UpdateMetadata>>().destroy_some()
}

// === JoinAsDelegate ===

#[test, expected_failure(abort_code = delegation_ops::EOUMismatch)]
/// The OU passed decides the own-scope check, so it must be the ticket's.
fun join_with_another_ou_aborts() {
    let (mut sc, w) = world();
    let a = the_ou(&sc, w.a);
    let c = the_ou(&sc, w.c);
    let mut t = treasury(&sc, &a);
    let mut v = vault(&sc, &a);
    let mut tot = total(&sc, w, w.b);
    let mut r = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::execute_join_as_delegate<SUI>(
        &c,
        &mut t,
        &mut v,
        &mut r,
        &mut tot,
        ticket(w.a, join_as_delegate::new<SUI>(w.b, FUNDS)),
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EVaultOUMismatch)]
fun join_with_another_ous_vault_aborts() {
    let (mut sc, w) = world();
    let a = the_ou(&sc, w.a);
    let c = the_ou(&sc, w.c);
    let mut t = treasury(&sc, &a);
    let mut v = vault(&sc, &c);
    let mut tot = total(&sc, w, w.b);
    let mut r = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::execute_join_as_delegate<SUI>(
        &a,
        &mut t,
        &mut v,
        &mut r,
        &mut tot,
        ticket(w.a, join_as_delegate::new<SUI>(w.b, FUNDS)),
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EOwnScope)]
/// A SpawnOU successor with the same coin keeps its predecessor's scope, so
/// its own scope is not its own ID. It still may not stake there.
fun successor_joining_its_inherited_scope_aborts() {
    let (mut sc, w) = world();
    // B spawns B2, which inherits B's scope (B's ID).
    let mut b = the_ou(&sc, w.b);
    b.enable_transfer_assets_for_testing();
    lifecycle_ops::execute_spawn_ou(
        &mut b,
        ticket(
            w.b,
            spawn_ou::new(
                governance::init_staked<SUI>(1, 1, 1, vector[]),
                string::utf8(b"B2"),
                string::utf8(b""),
                ADMIN,
            ),
        ),
        sc.ctx(),
    );
    let b2 = b.status().successor_ou_id();
    ts::return_shared(b);
    sc.next_tx(ADMIN);

    let successor = the_ou(&sc, b2);
    assert!(successor.governance().staked_scope() == w.b);
    assert!(successor.id() != w.b);
    let mut t = treasury(&sc, &successor);
    let mut v = vault(&sc, &successor);
    let mut tot = total(&sc, w, w.b);
    let mut r = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::execute_join_as_delegate<SUI>(
        &successor,
        &mut t,
        &mut v,
        &mut r,
        &mut tot,
        ticket(b2, join_as_delegate::new<SUI>(w.b, FUNDS)),
        sc.ctx(),
    );
    abort 0
}

// === StakeToDelegate ===

#[test, expected_failure(abort_code = delegation_ops::EDelegateMismatch)]
/// The vote named D1. The executor can't stake the treasury to D2 instead.
fun stake_to_another_delegate_aborts() {
    let (mut sc, w) = world();
    let a = the_ou(&sc, w.a);
    let mut t = treasury(&sc, &a);
    let mut v = vault(&sc, &a);
    let mut d2 = delegate(&sc, w, w.b, D2);
    let mut tot = total(&sc, w, w.b);
    delegation_ops::execute_stake_to_delegate<SUI>(
        &a,
        &mut t,
        &mut v,
        &mut d2,
        &mut tot,
        ticket(w.a, stake_to_delegate::new<SUI>(delegate_id(w, w.b, D1), FUNDS)),
        sc.ctx(),
    );
    abort 0
}

// === RedelegateStake ===

#[test, expected_failure(abort_code = delegation_ops::EDelegateMismatch)]
/// The vote named D1 as the new delegate. The executor can't pick D2.
fun redelegate_to_another_delegate_aborts() {
    let (mut sc, w) = world();
    let stake_id = join(&mut sc, w);
    let a = the_ou(&sc, w.a);
    let mut v = vault(&sc, &a);
    let mut from = delegate(&sc, w, w.b, bound(w.a));
    let mut to = delegate(&sc, w, w.b, D2);
    let mut tot = total(&sc, w, w.b);
    let staking_reg = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::execute_redelegate_stake<SUI>(
        &a,
        &mut v,
        &staking_reg,
        &mut from,
        &mut to,
        &mut tot,
        ticket(w.a, redelegate_stake::new<SUI>(stake_id, delegate_id(w, w.b, D1))),
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EOwnScope)]
/// A stake can't be pointed at a delegate in the OU's own scope.
fun redelegate_into_own_scope_aborts() {
    let (mut sc, w) = world();
    let stake_id = join(&mut sc, w);
    let own = own_scope_delegate(&mut sc, w);
    let a = the_ou(&sc, w.a);
    let mut v = vault(&sc, &a);
    let mut from = delegate(&sc, w, w.b, bound(w.a));
    let mut to = delegate(&sc, w, w.a, D2);
    let mut tot = total(&sc, w, w.b);
    let staking_reg = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::execute_redelegate_stake<SUI>(
        &a,
        &mut v,
        &staking_reg,
        &mut from,
        &mut to,
        &mut tot,
        ticket(w.a, redelegate_stake::new<SUI>(stake_id, own)),
        sc.ctx(),
    );
    abort 0
}

// === UnstakeToTreasury ===

#[test, expected_failure(abort_code = delegation_ops::EVaultOUMismatch)]
/// The coins go to the ticket OU's treasury. A deposit needs no permission,
/// so this check is all that stops the executor naming another treasury.
fun unstake_into_another_ous_treasury_aborts() {
    let (mut sc, w) = world();
    let stake_id = join(&mut sc, w);
    let a = the_ou(&sc, w.a);
    let c = the_ou(&sc, w.c);
    let mut t = treasury(&sc, &c);
    let mut v = vault(&sc, &a);
    let mut d = delegate(&sc, w, w.b, bound(w.a));
    let mut tot = total(&sc, w, w.b);
    let staking_reg = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::execute_unstake_to_treasury<SUI>(
        &mut t,
        &mut v,
        &staking_reg,
        &mut d,
        &mut tot,
        ticket(w.a, unstake_to_treasury::new<SUI>(stake_id)),
        sc.ctx(),
    );
    abort 0
}

// === AssignDelegateVoter ===

#[test, expected_failure(abort_code = delegation_ops::EVoterOUMismatch)]
/// The voter OU passed decides the own-scope check, so it must be the one
/// the vote named.
fun assign_with_another_voter_ou_aborts() {
    let (mut sc, w) = world();
    join(&mut sc, w);
    let c = the_ou(&sc, w.c);
    let mut d = delegate(&sc, w, w.b, bound(w.a));
    let mut tot = total(&sc, w, w.b);
    delegation_ops::execute_assign_delegate_voter<SUI>(
        &c,
        &mut d,
        &mut tot,
        ticket(w.a, assign_delegate_voter::new(delegate_id(w, w.b, bound(w.a)), w.a)),
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EDelegateMismatch)]
fun assign_another_delegate_aborts() {
    let (mut sc, w) = world();
    join(&mut sc, w);
    let a = the_ou(&sc, w.a);
    let mut d1 = delegate(&sc, w, w.b, D1);
    let mut tot = total(&sc, w, w.b);
    delegation_ops::execute_assign_delegate_voter<SUI>(
        &a,
        &mut d1,
        &mut tot,
        ticket(w.a, assign_delegate_voter::new(delegate_id(w, w.b, bound(w.a)), w.a)),
        sc.ctx(),
    );
    abort 0
}

// === CastDelegateVote ===

#[test, expected_failure(abort_code = delegation_ops::EOUMismatch)]
/// The OU passed decides the own-scope check, so it must be the ticket's.
fun cast_as_another_ou_aborts() {
    let (mut sc, w) = world();
    join(&mut sc, w);
    let prop_id = b_proposal(&mut sc, w);
    let c = the_ou(&sc, w.c);
    let b = the_ou(&sc, w.b);
    let mut prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
    let d = delegate(&sc, w, w.b, bound(w.a));
    let clock = clock::create_for_testing(sc.ctx());
    delegation_ops::execute_cast_delegate_vote<UpdateMetadata, SUI>(
        &c,
        &b,
        &mut prop,
        &d,
        ticket(
            w.a,
            cast_delegate_vote::new(delegate_id(w, w.b, bound(w.a)), w.b, prop_id, true),
        ),
        &clock,
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::ETargetOUMismatch)]
fun cast_with_another_target_ou_aborts() {
    let (mut sc, w) = world();
    join(&mut sc, w);
    let prop_id = b_proposal(&mut sc, w);
    let a = the_ou(&sc, w.a);
    let c = the_ou(&sc, w.c);
    let mut prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
    let d = delegate(&sc, w, w.b, bound(w.a));
    let clock = clock::create_for_testing(sc.ctx());
    delegation_ops::execute_cast_delegate_vote<UpdateMetadata, SUI>(
        &a,
        &c,
        &mut prop,
        &d,
        ticket(
            w.a,
            cast_delegate_vote::new(delegate_id(w, w.b, bound(w.a)), w.b, prop_id, true),
        ),
        &clock,
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EOwnScope)]
/// An OU can't vote with a delegate of its own scope, whatever the target.
fun cast_with_a_delegate_of_own_scope_aborts() {
    let (mut sc, w) = world();
    let own = own_scope_delegate(&mut sc, w);
    let prop_id = b_proposal(&mut sc, w);
    let a = the_ou(&sc, w.a);
    let b = the_ou(&sc, w.b);
    let mut prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
    let d = delegate(&sc, w, w.a, D2);
    let clock = clock::create_for_testing(sc.ctx());
    delegation_ops::execute_cast_delegate_vote<UpdateMetadata, SUI>(
        &a,
        &b,
        &mut prop,
        &d,
        ticket(w.a, cast_delegate_vote::new(own, w.b, prop_id, true)),
        &clock,
        sc.ctx(),
    );
    abort 0
}

// === A stake is the OU's that made it ===
//
// A `HeldStake` can be moved between vaults, or to an address, by proposal
// types that know nothing about stakes. Wherever it lands, only the OU that
// staked it can turn it back into coins.

/// A stake of FUNDS bound to OU `principal`, made without a vote and put in
/// `holder`'s vault: where a stake ends up after `ReleaseCap` and `AdoptCap`,
/// `TransferCapToSubOU` or a migration's `TransferAssets`. Returns its ID.
fun stake_in_vault(sc: &mut Scenario, w: World, principal: ID, holder: ID): ID {
    sc.next_tx(ADMIN);
    let mut d = delegate(sc, w, w.b, D1);
    let mut tot = total(sc, w, w.b);
    let stake = staking::stake_held(
        delegation_ops::auth_for_testing(),
        &mut d,
        &mut tot,
        principal,
        coin::mint_for_testing<SUI>(FUNDS, sc.ctx()),
        sc.ctx(),
    );
    let stake_id = object::id(&stake);
    let ou = the_ou(sc, holder);
    let mut v = vault(sc, &ou);
    v.store_cap_for_testing(stake);
    ts::return_shared(v);
    ts::return_shared(ou);
    ts::return_shared(d);
    ts::return_shared(tot);
    sc.next_tx(ADMIN);
    stake_id
}

/// `holder` runs UnstakeToTreasury on `stake_id`, whose delegate is D1's.
fun unstake(sc: &mut Scenario, w: World, holder: ID, stake_id: ID) {
    sc.next_tx(ADMIN);
    let ou = the_ou(sc, holder);
    let mut t = treasury(sc, &ou);
    let mut v = vault(sc, &ou);
    let mut d = delegate(sc, w, w.b, D1);
    let mut tot = total(sc, w, w.b);
    let r = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::execute_unstake_to_treasury<SUI>(
        &mut t,
        &mut v,
        &r,
        &mut d,
        &mut tot,
        ticket(holder, unstake_to_treasury::new<SUI>(stake_id)),
        sc.ctx(),
    );
    ts::return_shared(ou);
    ts::return_shared(t);
    ts::return_shared(v);
    ts::return_shared(d);
    ts::return_shared(tot);
    ts::return_shared(r);
    sc.next_tx(ADMIN);
}

fun treasury_balance(sc: &Scenario, ou_id: ID): u64 {
    let ou = the_ou(sc, ou_id);
    let t = treasury(sc, &ou);
    let balance = t.balance<SUI>();
    ts::return_shared(t);
    ts::return_shared(ou);
    balance
}

/// `ou_id`, a Board OU, spawns a Board successor. Returns the successor's ID.
fun migrate(sc: &mut Scenario, ou_id: ID): ID {
    sc.next_tx(ADMIN);
    let mut ou = the_ou(sc, ou_id);
    ou.enable_transfer_assets_for_testing();
    lifecycle_ops::execute_spawn_ou(
        &mut ou,
        ticket(
            ou_id,
            spawn_ou::new(
                governance::init_board(vector[ADMIN]),
                string::utf8(b"Next"),
                string::utf8(b""),
                ADMIN,
            ),
        ),
        sc.ctx(),
    );
    let successor = ou.status().successor_ou_id();
    ts::return_shared(ou);
    sc.next_tx(ADMIN);
    successor
}

fun record_successor(sc: &mut Scenario, w: World, predecessor: ID) {
    sc.next_tx(ADMIN);
    let ou = the_ou(sc, predecessor);
    let mut r = sc.take_shared_by_id<StakingRegistry>(w.reg);
    delegation_ops::record_successor(&ou, &mut r);
    ts::return_shared(ou);
    ts::return_shared(r);
    sc.next_tx(ADMIN);
}

#[test]
/// The OU that staked unstakes into its own treasury.
fun the_staking_ou_unstakes() {
    let (mut sc, w) = world();
    let stake_id = stake_in_vault(&mut sc, w, w.a, w.a);
    unstake(&mut sc, w, w.a, stake_id);
    assert!(treasury_balance(&sc, w.a) == 2 * FUNDS);
    sc.end();
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
/// A's stake in C's vault: C can't unstake it into its own treasury. This is
/// what stops a `ReleaseCap` of the stake, built by an old package version,
/// from handing A's coins to whoever adopts it.
fun another_ou_cannot_unstake_the_stake() {
    let (mut sc, w) = world();
    let stake_id = stake_in_vault(&mut sc, w, w.a, w.c);
    unstake(&mut sc, w, w.c, stake_id);
    abort 0
}

// === Migration ===

#[test]
/// A migrates to A2 and its stake moves to A2's vault. Once A's successor is
/// on record, A2 unstakes it into its own treasury.
fun successor_unstakes_its_predecessors_stake() {
    let (mut sc, w) = world();
    let a2 = migrate(&mut sc, w.a);
    let stake_id = stake_in_vault(&mut sc, w, w.a, a2);
    record_successor(&mut sc, w, w.a);
    // Recording it again does nothing.
    record_successor(&mut sc, w, w.a);
    unstake(&mut sc, w, a2, stake_id);
    assert!(treasury_balance(&sc, a2) == FUNDS);
    sc.end();
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
/// Without the record, the successor is just another OU.
fun successor_cannot_unstake_before_the_record() {
    let (mut sc, w) = world();
    let a2 = migrate(&mut sc, w.a);
    let stake_id = stake_in_vault(&mut sc, w, w.a, a2);
    unstake(&mut sc, w, a2, stake_id);
    abort 0
}

#[test]
/// A stake follows two migrations in one call.
fun stake_follows_two_migrations() {
    let (mut sc, w) = world();
    let a2 = migrate(&mut sc, w.a);
    let a3 = migrate(&mut sc, a2);
    let stake_id = stake_in_vault(&mut sc, w, w.a, a3);
    record_successor(&mut sc, w, w.a);
    record_successor(&mut sc, w, a2);
    unstake(&mut sc, w, a3, stake_id);
    assert!(treasury_balance(&sc, a3) == FUNDS);
    sc.end();
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
/// The record names A2. C, which also holds one of A's stakes, gains nothing.
fun a_record_helps_only_the_successor() {
    let (mut sc, w) = world();
    migrate(&mut sc, w.a);
    let stake_id = stake_in_vault(&mut sc, w, w.a, w.c);
    record_successor(&mut sc, w, w.a);
    unstake(&mut sc, w, w.c, stake_id);
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::ENotMigrating)]
/// Only an OU that has named a successor has one.
fun record_successor_of_an_active_ou_aborts() {
    let (mut sc, w) = world();
    record_successor(&mut sc, w, w.a);
    abort 0
}
