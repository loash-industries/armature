/// OU stake delegation, end to end through governance: an OU (Board or
/// Staked) stakes its treasury coins in staked OU B, votes on B's proposal
/// with that weight, B executes the proposal the vote carried, and unstaking
/// returns every token to the OU's own treasury.
///
/// Fixture: staked OU B (coin SUI, executor EXEC) whose own delegate D1 holds
/// 400 staked by itself, and D2 registered with nothing. B's test proposal is
/// a CharterUpdate (staked defaults: 10% turnout, 50% approval, 7-day
/// window, 1-day delay). D1 votes NO with 400, so B's proposal passes only
/// if the acting OU's YES of 1000 counts.
#[test_only]
module armature_proposals::delegation_ops_tests;

use armature::admin_ops;
use armature::board_voting;
use armature::capability_vault::CapabilityVault;
use armature::charter::Charter;
use armature::emergency::EmergencyFreeze;
use armature::governance;
use armature::org;
use armature::ou::{Self, OU};
use armature::proposal::{ExecutionTicket, Proposal};
use armature::staked_voting;
use armature::treasury_vault::TreasuryVault;
use armature::update_metadata::{Self, UpdateMetadata};
use armature_proposals::assign_delegate_voter::{Self, AssignDelegateVoter};
use armature_proposals::cast_delegate_vote::{Self, CastDelegateVote};
use armature_proposals::delegation_ops::{Self, DelegationAuth};
use armature_proposals::delegation_setup;
use armature_proposals::join_as_delegate::{Self, JoinAsDelegate};
use armature_proposals::redelegate_stake;
use armature_proposals::stake_to_delegate::{Self, StakeToDelegate};
use armature_proposals::tribe_setup;
use armature_proposals::type_permissions;
use armature_proposals::unstake_to_treasury::{Self, UnstakeToTreasury};
use armature_staking::staking::{
    Self,
    Delegate,
    DelegateCap,
    HeldStake,
    StakingRegistry,
    TotalStake
};
use std::string::{Self, String};
use sui::clock::{Self, Clock};
use sui::coin;
use sui::sui::SUI;
use sui::test_scenario::{Self as ts, Scenario};

/// A's board.
const MEMBER: address = @0xA;
const MEMBER2: address = @0xA2;
/// B's own delegate; stakes D1_STAKE to itself.
const D1: address = @0xD1;
/// A second delegate in B, with nothing staked.
const D2: address = @0xD2;
/// B's executor.
const EXEC: address = @0xE0;
/// A's own delegate when A is staked, and the holder who stakes to it.
const A_DELEGATE: address = @0xAD;
const A_HOLDER: address = @0xA0;
/// A second delegate in A's own scope.
const A_OTHER_DELEGATE: address = @0xA3;
/// The board of A's Officers SubOU (committee mode).
const OFFICER: address = @0x0F;
const FREEZE_ADMIN: address = @0xFA;

const DAY: u64 = 86_400_000;
const WEEK: u64 = 604_800_000;
const A_FUNDS: u64 = 1_000;
const D1_STAKE: u64 = 400;
const A_OWN_STAKE: u64 = 500;
const NEW_URI: vector<u8> = b"ipfs://set-by-delegate-vote";

// === Fixture: registry and B ===

/// The staking registry, and staked OU B with D1 (400, staked by itself) and
/// D2 (nothing). Returns (registry ID, B's ID), in epoch 0.
fun setup_b(sc: &mut Scenario): (ID, ID) {
    sc.next_tx(EXEC);
    staking::init_for_testing(sc.ctx());
    sc.next_tx(EXEC);
    let reg = ts::most_recent_id_shared<StakingRegistry>().destroy_some();
    let b = ou::create(
        &governance::init_staked<SUI>(1, 1, 1, vector[EXEC]),
        string::utf8(b"B"),
        string::utf8(b"ipfs://b"),
        sc.ctx(),
    );
    init_scope(sc, reg, b);
    register(sc, reg, b, D1);
    register(sc, reg, b, D2);
    stake(sc, reg, b, D1, D1, D1_STAKE);
    (reg, b)
}

fun init_scope(sc: &mut Scenario, reg: ID, scope: ID) {
    sc.next_tx(EXEC);
    let mut r = sc.take_shared_by_id<StakingRegistry>(reg);
    staking::init_scope<SUI>(&mut r, scope);
    ts::return_shared(r);
}

fun register(sc: &mut Scenario, reg: ID, scope: ID, who: address) {
    sc.next_tx(who);
    let mut r = sc.take_shared_by_id<StakingRegistry>(reg);
    staking::register_delegate<SUI>(&mut r, scope, sc.ctx());
    ts::return_shared(r);
}

/// `holder` stakes `amount` to `owner`'s account delegate in `scope`.
fun stake(sc: &mut Scenario, reg: ID, scope: ID, holder: address, owner: address, amount: u64) {
    sc.next_tx(holder);
    let mut d = delegate(sc, reg, scope, owner);
    let mut t = total(sc, reg, scope);
    staking::stake(&mut d, &mut t, coin::mint_for_testing<SUI>(amount, sc.ctx()), sc.ctx());
    ts::return_shared(d);
    ts::return_shared(t);
}

fun delegate_id(reg: ID, scope: ID, owner: address): ID {
    object::id_from_address(staking::delegate_address<SUI>(reg, scope, owner))
}

fun delegate(sc: &Scenario, reg: ID, scope: ID, owner: address): Delegate<SUI> {
    sc.take_shared_by_id<Delegate<SUI>>(delegate_id(reg, scope, owner))
}

fun total(sc: &Scenario, reg: ID, scope: ID): TotalStake<SUI> {
    let addr = staking::total_stake_address<SUI>(reg, scope);
    sc.take_shared_by_id<TotalStake<SUI>>(object::id_from_address(addr))
}

/// The owner address of OU `ou_id`'s bound delegate, in any scope.
fun ou_owner(ou_id: ID): address { staking::bound_owner<DelegationAuth>(ou_id) }

/// The ID of OU `ou_id`'s bound delegate in `scope`.
fun ou_delegate_id(reg: ID, scope: ID, ou_id: ID): ID { delegate_id(reg, scope, ou_owner(ou_id)) }

fun power_of(sc: &mut Scenario, reg: ID, scope: ID, owner: address): u64 {
    sc.next_tx(EXEC);
    let d = delegate(sc, reg, scope, owner);
    let p = staking::delegate_power(&d);
    ts::return_shared(d);
    p
}

fun total_power(sc: &mut Scenario, reg: ID, scope: ID): u64 {
    sc.next_tx(EXEC);
    let t = total(sc, reg, scope);
    let p = staking::total_power(&t);
    ts::return_shared(t);
    p
}

// === Fixture: the acting OU A ===

fun label(): std::ascii::String { b"SUI".to_ascii_string() }

/// Board OU A with every delegation type at its defaults, funded with A_FUNDS.
fun setup_board_a(sc: &mut Scenario, board: vector<address>): ID {
    sc.next_tx(MEMBER);
    let a = org::create_configured(
        &governance::init_board(board),
        string::utf8(b"A"),
        string::utf8(b""),
        delegation_setup::board_type_inits<SUI>(label()),
        sc.ctx(),
    );
    fund(sc, a, A_FUNDS);
    a
}

/// Staked OU A (coin SUI, its own scope) with every delegation type at its
/// defaults, A_HOLDER staking A_OWN_STAKE to A_DELEGATE, funded with A_FUNDS.
fun setup_staked_a(sc: &mut Scenario, reg: ID): ID {
    sc.next_tx(A_HOLDER);
    let a = org::create_configured(
        &governance::init_staked<SUI>(1, 1, 1, vector[]),
        string::utf8(b"A"),
        string::utf8(b""),
        delegation_setup::staked_type_inits<SUI>(label()),
        sc.ctx(),
    );
    stake_into_a(sc, reg, a);
    fund(sc, a, A_FUNDS);
    a
}

fun stake_into_a(sc: &mut Scenario, reg: ID, a: ID) {
    init_scope(sc, reg, a);
    register(sc, reg, a, A_DELEGATE);
    stake(sc, reg, a, A_HOLDER, A_DELEGATE, A_OWN_STAKE);
}

fun fund(sc: &mut Scenario, ou_id: ID, amount: u64) {
    sc.next_tx(MEMBER);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let mut t = sc.take_shared_by_id<TreasuryVault>(ou.treasury_id());
    t.deposit(coin::mint_for_testing<SUI>(amount, sc.ctx()), sc.ctx());
    ts::return_shared(t);
    ts::return_shared(ou);
}

fun treasury_balance(sc: &mut Scenario, ou_id: ID): u64 {
    sc.next_tx(EXEC);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let t = sc.take_shared_by_id<TreasuryVault>(ou.treasury_id());
    let bal = t.balance<SUI>();
    ts::return_shared(t);
    ts::return_shared(ou);
    bal
}

fun vault_ids<T: key + store>(sc: &mut Scenario, ou_id: ID): vector<ID> {
    sc.next_tx(EXEC);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let v = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let ids = v.ids_for_type<T>();
    ts::return_shared(v);
    ts::return_shared(ou);
    ids
}

fun only_id<T: key + store>(sc: &mut Scenario, ou_id: ID): ID {
    let ids = vault_ids<T>(sc, ou_id);
    assert!(ids.length() == 1);
    ids[0]
}

// === Board path ===
//
// A test transaction can take a shared object only once, as a PTB would pass
// it once, so each helper below takes the acting OU from its caller.

/// One board member submits, votes and executes `payload` on Board OU `ou`
/// (`board_voting::submit_vote_execute`). Needs a board where one vote is a
/// majority.
fun board_ticket<P: store>(
    sc: &mut Scenario,
    ou: &mut OU,
    payload: P,
    clock: &Clock,
): ExecutionTicket<P> {
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let t = board_voting::submit_vote_execute(
        ou,
        option::none(),
        payload,
        &freeze,
        clock,
        sc.ctx(),
    );
    ts::return_shared(freeze);
    t
}

fun run_join(
    sc: &mut Scenario,
    reg: ID,
    ou: &OU,
    scope: ID,
    t: ExecutionTicket<JoinAsDelegate<SUI>>,
) {
    let mut treasury = sc.take_shared_by_id<TreasuryVault>(ou.treasury_id());
    let mut vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let mut r = sc.take_shared_by_id<StakingRegistry>(reg);
    let mut tot = total(sc, reg, scope);
    delegation_ops::execute_join_as_delegate<SUI>(
        ou,
        &mut treasury,
        &mut vault,
        &mut r,
        &mut tot,
        t,
        sc.ctx(),
    );
    ts::return_shared(treasury);
    ts::return_shared(vault);
    ts::return_shared(r);
    ts::return_shared(tot);
}

fun board_join(sc: &mut Scenario, reg: ID, a: ID, scope: ID, clock: &Clock) {
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = board_ticket(sc, &mut ou, join_as_delegate::new<SUI>(scope, A_FUNDS), clock);
    run_join(sc, reg, &ou, scope, t);
    ts::return_shared(ou);
}

/// Vote with the delegate `owner` owns in B on B's proposal `prop_id`,
/// through `ticket` (minted by `ou`).
fun run_cast(
    sc: &mut Scenario,
    reg: ID,
    ou: &OU,
    b: ID,
    prop_id: ID,
    owner: address,
    ticket: ExecutionTicket<CastDelegateVote>,
    clock: &Clock,
) {
    let target = sc.take_shared_by_id<OU>(b);
    let mut prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
    let d = delegate(sc, reg, b, owner);
    delegation_ops::execute_cast_delegate_vote<UpdateMetadata, SUI>(
        ou,
        &target,
        &mut prop,
        &d,
        ticket,
        clock,
        sc.ctx(),
    );
    ts::return_shared(target);
    ts::return_shared(prop);
    ts::return_shared(d);
}

fun board_cast(
    sc: &mut Scenario,
    reg: ID,
    a: ID,
    b: ID,
    prop_id: ID,
    approve: bool,
    clock: &Clock,
) {
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let payload = cast_delegate_vote::new(ou_delegate_id(reg, b, a), b, prop_id, approve);
    let t = board_ticket(sc, &mut ou, payload, clock);
    run_cast(sc, reg, &ou, b, prop_id, ou_owner(a), t, clock);
    ts::return_shared(ou);
}

/// Unstake `ou`'s held stake whose delegate is `owner`'s in `scope`.
fun run_unstake(
    sc: &mut Scenario,
    reg: ID,
    ou: &OU,
    scope: ID,
    owner: address,
    t: ExecutionTicket<UnstakeToTreasury<SUI>>,
) {
    let mut treasury = sc.take_shared_by_id<TreasuryVault>(ou.treasury_id());
    let mut vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let mut d = delegate(sc, reg, scope, owner);
    let mut tot = total(sc, reg, scope);
    let staking_reg = sc.take_shared_by_id<StakingRegistry>(reg);
    delegation_ops::execute_unstake_to_treasury<SUI>(
        &mut treasury,
        &mut vault,
        &staking_reg,
        &mut d,
        &mut tot,
        t,
        sc.ctx(),
    );
    ts::return_shared(staking_reg);
    ts::return_shared(treasury);
    ts::return_shared(vault);
    ts::return_shared(d);
    ts::return_shared(tot);
}

fun board_unstake(sc: &mut Scenario, reg: ID, a: ID, scope: ID, owner: address, clock: &Clock) {
    let stake_id = only_id<HeldStake<SUI>>(sc, a);
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = board_ticket(sc, &mut ou, unstake_to_treasury::new<SUI>(stake_id), clock);
    run_unstake(sc, reg, &ou, scope, owner, t);
    ts::return_shared(ou);
}

// === B's proposal ===

/// D1 submits a CharterUpdate on B. Returns the proposal's ID.
fun b_submit(sc: &mut Scenario, reg: ID, b: ID, clock: &Clock): ID {
    sc.next_tx(D1);
    {
        let ou = sc.take_shared_by_id<OU>(b);
        let d = delegate(sc, reg, b, D1);
        let cap = sc.take_from_sender<DelegateCap>();
        let t = total(sc, reg, b);
        staked_voting::submit_proposal<UpdateMetadata, SUI>(
            &ou,
            &d,
            &cap,
            &t,
            option::none(),
            update_metadata::new(string::utf8(NEW_URI)),
            clock,
            sc.ctx(),
        );
        ts::return_shared(ou);
        ts::return_shared(d);
        ts::return_shared(t);
        sc.return_to_sender(cap);
    };
    sc.next_tx(D1);
    ts::most_recent_id_shared<Proposal<UpdateMetadata>>().destroy_some()
}

/// D1 votes on B's proposal with its own DelegateCap.
fun d1_vote(sc: &mut Scenario, reg: ID, b: ID, prop_id: ID, approve: bool, clock: &Clock) {
    sc.next_tx(D1);
    let mut prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
    let ou = sc.take_shared_by_id<OU>(b);
    let d = delegate(sc, reg, b, D1);
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d, &cap, approve, clock, sc.ctx());
    ts::return_shared(prop);
    ts::return_shared(ou);
    ts::return_shared(d);
    sc.return_to_sender(cap);
}

fun tally(sc: &mut Scenario, prop_id: ID): (u64, u64, u64) {
    sc.next_tx(EXEC);
    let prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
    let (yes, no, total) = (prop.yes_weight(), prop.no_weight(), prop.total_snapshot_weight());
    ts::return_shared(prop);
    (yes, no, total)
}

/// Close B's vote at its deadline, wait out the 1-day delay, and have EXEC
/// execute the CharterUpdate. Aborts `proposal::ENotPassing` if it lost.
fun b_finalize_and_execute(sc: &mut Scenario, b: ID, prop_id: ID, clock: &mut Clock) {
    clock.increment_for_testing(WEEK + 1);
    sc.next_tx(EXEC);
    {
        let mut prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
        let ou = sc.take_shared_by_id<OU>(b);
        staked_voting::finalize(&mut prop, &ou, clock);
        ts::return_shared(prop);
        ts::return_shared(ou);
    };
    clock.increment_for_testing(DAY);
    sc.next_tx(EXEC);
    {
        let mut ou = sc.take_shared_by_id<OU>(b);
        let prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
        let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
        let mut charter = sc.take_shared_by_id<Charter>(ou.charter_id());
        let t = staked_voting::ticket_from_vote_by_executor(
            &mut ou,
            prop,
            &freeze,
            clock,
            sc.ctx(),
        );
        admin_ops::execute_update_metadata(&mut charter, t);
        ts::return_shared(ou);
        ts::return_shared(freeze);
        ts::return_shared(charter);
    };
}

fun charter_uri(sc: &mut Scenario, ou_id: ID): String {
    sc.next_tx(EXEC);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    let c = sc.take_shared_by_id<Charter>(ou.charter_id());
    let uri = *c.metadata_uri();
    ts::return_shared(c);
    ts::return_shared(ou);
    uri
}

// === Staked path for A ===

/// A_DELEGATE submits `payload` on staked OU A.
fun a_submit<P: store>(sc: &mut Scenario, reg: ID, a: ID, payload: P, clock: &Clock) {
    sc.next_tx(A_DELEGATE);
    let ou = sc.take_shared_by_id<OU>(a);
    let d = delegate(sc, reg, a, A_DELEGATE);
    let cap = sc.take_from_sender<DelegateCap>();
    let t = total(sc, reg, a);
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
}

/// A_DELEGATE votes YES on A's live proposal of type P.
fun a_vote_yes<P: store>(sc: &mut Scenario, reg: ID, a: ID, clock: &Clock) {
    sc.next_tx(A_DELEGATE);
    let mut prop = sc.take_shared<Proposal<P>>();
    let ou = sc.take_shared_by_id<OU>(a);
    let d = delegate(sc, reg, a, A_DELEGATE);
    let cap = sc.take_from_sender<DelegateCap>();
    staked_voting::vote(&mut prop, &ou, &d, &cap, true, clock, sc.ctx());
    ts::return_shared(prop);
    ts::return_shared(ou);
    ts::return_shared(d);
    sc.return_to_sender(cap);
}

/// Submit and vote `payload` on A, then close the vote at its deadline and
/// wait out `delay`. Leaves the proposal Passed and executable.
fun a_pass_at_deadline<P: store>(
    sc: &mut Scenario,
    reg: ID,
    a: ID,
    payload: P,
    delay: u64,
    clock: &mut Clock,
) {
    a_submit(sc, reg, a, payload, clock);
    a_vote_yes<P>(sc, reg, a, clock);
    clock.increment_for_testing(WEEK + 1);
    sc.next_tx(A_DELEGATE);
    {
        let mut prop = sc.take_shared<Proposal<P>>();
        let ou = sc.take_shared_by_id<OU>(a);
        staked_voting::finalize(&mut prop, &ou, clock);
        ts::return_shared(prop);
        ts::return_shared(ou);
    };
    clock.increment_for_testing(delay);
}

/// A_DELEGATE mints the ticket of `ou`'s passed proposal of type P. The
/// caller starts the transaction as A_DELEGATE and takes `ou`.
fun a_ticket<P: store>(sc: &mut Scenario, reg: ID, ou: &mut OU, clock: &Clock): ExecutionTicket<P> {
    let prop = sc.take_shared<Proposal<P>>();
    let d = delegate(sc, reg, ou.id(), A_DELEGATE);
    let cap = sc.take_from_sender<DelegateCap>();
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let t = staked_voting::ticket_from_vote(ou, prop, &d, &cap, &freeze, clock, sc.ctx());
    ts::return_shared(d);
    ts::return_shared(freeze);
    sc.return_to_sender(cap);
    t
}

fun staked_join(sc: &mut Scenario, reg: ID, a: ID, b: ID, clock: &mut Clock) {
    a_pass_at_deadline(sc, reg, a, join_as_delegate::new<SUI>(b, A_FUNDS), DAY, clock);
    sc.next_tx(A_DELEGATE);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = a_ticket<JoinAsDelegate<SUI>>(sc, reg, &mut ou, clock);
    run_join(sc, reg, &ou, b, t);
    ts::return_shared(ou);
}

fun staked_unstake(sc: &mut Scenario, reg: ID, a: ID, b: ID, owner: address, clock: &mut Clock) {
    let stake_id = only_id<HeldStake<SUI>>(sc, a);
    a_pass_at_deadline(sc, reg, a, unstake_to_treasury::new<SUI>(stake_id), DAY, clock);
    sc.next_tx(A_DELEGATE);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = a_ticket<UnstakeToTreasury<SUI>>(sc, reg, &mut ou, clock);
    run_unstake(sc, reg, &ou, b, owner, t);
    ts::return_shared(ou);
}

// === End to end ===

#[test]
/// Board OU A stakes 1000 in B as its own delegate, votes YES on B's
/// proposal against D1's NO (400), B executes the proposal, and unstaking
/// returns all 1000 to A's treasury and leaves B's stake as it was.
fun board_ou_stakes_votes_and_returns_to_treasury() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);

    board_join(&mut sc, reg, a, b, &clock);
    assert!(treasury_balance(&mut sc, a) == 0);
    only_id<HeldStake<SUI>>(&mut sc, a);
    assert!(power_of(&mut sc, reg, b, ou_owner(a)) == A_FUNDS);
    assert!(total_power(&mut sc, reg, b) == D1_STAKE + A_FUNDS);

    // The stake counts from the next epoch.
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    d1_vote(&mut sc, reg, b, prop_id, false, &clock);
    board_cast(&mut sc, reg, a, b, prop_id, true, &clock);
    let (yes, no, tot) = tally(&mut sc, prop_id);
    assert!(yes == A_FUNDS && no == D1_STAKE && tot == D1_STAKE + A_FUNDS);

    // The vote decides B's proposal: it passes and B executes it.
    b_finalize_and_execute(&mut sc, b, prop_id, &mut clock);
    assert!(charter_uri(&mut sc, b) == string::utf8(NEW_URI));

    // Unstaking returns every token to A's treasury.
    board_unstake(&mut sc, reg, a, b, ou_owner(a), &clock);
    assert!(treasury_balance(&mut sc, a) == A_FUNDS);
    assert!(vault_ids<HeldStake<SUI>>(&mut sc, a).is_empty());
    assert!(power_of(&mut sc, reg, b, ou_owner(a)) == 0);
    assert!(total_power(&mut sc, reg, b) == D1_STAKE);
    assert!(power_of(&mut sc, reg, b, D1) == D1_STAKE);

    clock.destroy_for_testing();
    sc.end();
}

#[test]
/// Staked OU A does the same through its own staked votes: JoinAsDelegate at
/// its defaults (7-day window, 1-day delay), CastDelegateVote by early pass,
/// UnstakeToTreasury at its defaults.
fun staked_ou_stakes_votes_and_returns_to_treasury() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_staked_a(&mut sc, reg);
    sc.next_epoch(EXEC);

    staked_join(&mut sc, reg, a, b, &mut clock);
    assert!(treasury_balance(&mut sc, a) == 0);
    let a_in_b = ou_delegate_id(reg, b, a);

    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    d1_vote(&mut sc, reg, b, prop_id, false, &clock);

    // A_DELEGATE holds all of A's stake, so its YES passes A's vote type early
    // and A votes in B at once.
    a_submit(&mut sc, reg, a, cast_delegate_vote::new(a_in_b, b, prop_id, true), &clock);
    a_vote_yes<CastDelegateVote>(&mut sc, reg, a, &clock);
    sc.next_tx(A_DELEGATE);
    {
        let mut ou = sc.take_shared_by_id<OU>(a);
        let t = a_ticket<CastDelegateVote>(&mut sc, reg, &mut ou, &clock);
        run_cast(&mut sc, reg, &ou, b, prop_id, ou_owner(a), t, &clock);
        ts::return_shared(ou);
    };
    let (yes, no, _) = tally(&mut sc, prop_id);
    assert!(yes == A_FUNDS && no == D1_STAKE);

    b_finalize_and_execute(&mut sc, b, prop_id, &mut clock);
    assert!(charter_uri(&mut sc, b) == string::utf8(NEW_URI));

    staked_unstake(&mut sc, reg, a, b, ou_owner(a), &mut clock);
    assert!(treasury_balance(&mut sc, a) == A_FUNDS);
    assert!(total_power(&mut sc, reg, b) == D1_STAKE);
    // A's own stake in its own scope is untouched.
    assert!(power_of(&mut sc, reg, a, A_DELEGATE) == A_OWN_STAKE);

    clock.destroy_for_testing();
    sc.end();
}

// === Committee mode ===

/// Staked top OU A (its own scope, A_HOLDER staking to A_DELEGATE, funded)
/// with the stake-moving types and AssignDelegateVoter, and its Board
/// Officers SubOU (board [OFFICER]) with CastDelegateVote and, so tests can
/// show it is refused, AssignDelegateVoter. Returns (A, Officers).
fun setup_committee(sc: &mut Scenario, reg: ID): (ID, ID) {
    sc.next_tx(A_HOLDER);
    let mut top = delegation_setup::staked_stake_type_inits<SUI>(label());
    top.push_back(delegation_setup::staked_assign_voter_type_init());
    let (a, officers, _members) = tribe_setup::create_org_configured(
        &governance::init_staked<SUI>(1, 1, 1, vector[]),
        vector[OFFICER],
        vector[OFFICER],
        string::utf8(b"A"),
        string::utf8(b"Officers"),
        string::utf8(b"Members"),
        string::utf8(b""),
        string::utf8(b""),
        string::utf8(b""),
        FREEZE_ADMIN,
        FREEZE_ADMIN,
        top,
        vector[
            delegation_setup::board_vote_type_init(),
            delegation_setup::board_assign_voter_type_init(),
        ],
        vector[],
        sc.ctx(),
    );
    stake_into_a(sc, reg, a);
    fund(sc, a, A_FUNDS);
    (a, officers)
}

/// Staked OU A votes, at AssignDelegateVoter's defaults, to let `voter`
/// vote with A's delegate in B.
fun a_assign_voter(sc: &mut Scenario, reg: ID, a: ID, b: ID, voter: ID, clock: &mut Clock) {
    let payload = assign_delegate_voter::new(ou_delegate_id(reg, b, a), voter);
    a_pass_at_deadline(sc, reg, a, payload, DAY, clock);
    sc.next_tx(A_DELEGATE);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = a_ticket<AssignDelegateVoter>(sc, reg, &mut ou, clock);
    let mut d = delegate(sc, reg, b, ou_owner(a));
    let mut tot = total(sc, reg, b);
    if (voter == a) {
        delegation_ops::execute_assign_delegate_voter<SUI>(&ou, &mut d, &mut tot, t, sc.ctx());
    } else {
        let v = sc.take_shared_by_id<OU>(voter);
        delegation_ops::execute_assign_delegate_voter<SUI>(&v, &mut d, &mut tot, t, sc.ctx());
        ts::return_shared(v);
    };
    // The scope records that a voter changed in this epoch.
    assert!(staking::total_changed_in(&tot, sc.ctx().epoch()));
    ts::return_shared(tot);
    ts::return_shared(d);
    ts::return_shared(ou);
}

/// The Officers' board votes, through CastDelegateVote, with A's delegate in B.
fun officers_cast(
    sc: &mut Scenario,
    reg: ID,
    officers: ID,
    a: ID,
    b: ID,
    prop_id: ID,
    clock: &Clock,
) {
    sc.next_tx(OFFICER);
    let mut off = sc.take_shared_by_id<OU>(officers);
    let payload = cast_delegate_vote::new(ou_delegate_id(reg, b, a), b, prop_id, true);
    let t = board_ticket(sc, &mut off, payload, clock);
    run_cast(sc, reg, &off, b, prop_id, ou_owner(a), t, clock);
    ts::return_shared(off);
}

/// A, staked, votes directly with its delegate in B: A_DELEGATE holds all of
/// A's stake, so its YES passes CastDelegateVote early.
fun a_cast(sc: &mut Scenario, reg: ID, a: ID, b: ID, prop_id: ID, clock: &Clock) {
    let payload = cast_delegate_vote::new(ou_delegate_id(reg, b, a), b, prop_id, true);
    a_submit(sc, reg, a, payload, clock);
    a_vote_yes<CastDelegateVote>(sc, reg, a, clock);
    sc.next_tx(A_DELEGATE);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = a_ticket<CastDelegateVote>(sc, reg, &mut ou, clock);
    run_cast(sc, reg, &ou, b, prop_id, ou_owner(a), t, clock);
    ts::return_shared(ou);
}

#[test]
/// Committee mode: staked top OU A keeps the stake and hands only the vote
/// to its Board Officers SubOU, which votes in B. A still unstakes to its
/// own treasury, and takes the vote back.
fun committee_subou_votes_with_parents_stake() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let (a, officers) = setup_committee(&mut sc, reg);
    sc.next_epoch(EXEC);

    staked_join(&mut sc, reg, a, b, &mut clock);
    a_assign_voter(&mut sc, reg, a, b, officers, &mut clock);
    sc.next_tx(EXEC);
    {
        let d = delegate(&sc, reg, b, ou_owner(a));
        assert!(staking::bound_principal(&d) == a);
        assert!(staking::bound_voter(&d) == officers);
        ts::return_shared(d);
    };
    // The stake never left A.
    only_id<HeldStake<SUI>>(&mut sc, a);
    assert!(vault_ids<HeldStake<SUI>>(&mut sc, officers).is_empty());

    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    d1_vote(&mut sc, reg, b, prop_id, false, &clock);
    officers_cast(&mut sc, reg, officers, a, b, prop_id, &clock);
    let (yes, _, _) = tally(&mut sc, prop_id);
    assert!(yes == A_FUNDS);

    b_finalize_and_execute(&mut sc, b, prop_id, &mut clock);
    assert!(charter_uri(&mut sc, b) == string::utf8(NEW_URI));

    // A takes the vote back, then unstakes to its own treasury.
    a_assign_voter(&mut sc, reg, a, b, a, &mut clock);
    sc.next_tx(EXEC);
    {
        let d = delegate(&sc, reg, b, ou_owner(a));
        assert!(staking::bound_voter(&d) == a);
        ts::return_shared(d);
    };
    staked_unstake(&mut sc, reg, a, b, ou_owner(a), &mut clock);
    assert!(treasury_balance(&mut sc, a) == A_FUNDS);
    assert!(treasury_balance(&mut sc, officers) == 0);

    clock.destroy_for_testing();
    sc.end();
}

#[test, expected_failure(abort_code = staking::ENotPrincipal)]
/// The Officers hold A's vote but cannot pass it on: only A can.
fun committee_cannot_reassign_parents_vote() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let (a, officers) = setup_committee(&mut sc, reg);
    sc.next_epoch(EXEC);
    staked_join(&mut sc, reg, a, b, &mut clock);
    a_assign_voter(&mut sc, reg, a, b, officers, &mut clock);

    sc.next_tx(OFFICER);
    let mut off = sc.take_shared_by_id<OU>(officers);
    let payload = assign_delegate_voter::new(ou_delegate_id(reg, b, a), officers);
    let t = board_ticket(&mut sc, &mut off, payload, &clock);
    let mut d = delegate(&sc, reg, b, ou_owner(a));
    let mut tot = total(&sc, reg, b);
    delegation_ops::execute_assign_delegate_voter<SUI>(&off, &mut d, &mut tot, t, sc.ctx());
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotVoter)]
/// While the Officers hold A's vote, A cannot vote with it directly.
fun parent_cannot_vote_while_assigned() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let (a, officers) = setup_committee(&mut sc, reg);
    sc.next_tx(A_HOLDER);
    {
        // A needs CastDelegateVote for this test.
        let mut ou = sc.take_shared_by_id<OU>(a);
        ou.test_enable_type<CastDelegateVote>(
            b"CastDelegateVote".to_ascii_string(),
            delegation_setup::staked_vote_config(),
        );
        ts::return_shared(ou);
    };
    sc.next_epoch(EXEC);
    staked_join(&mut sc, reg, a, b, &mut clock);
    a_assign_voter(&mut sc, reg, a, b, officers, &mut clock);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    a_cast(&mut sc, reg, a, b, prop_id, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotVoter)]
/// Once A takes the vote back, the Officers cannot vote with it.
fun committee_cannot_vote_after_reclaim() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let (a, officers) = setup_committee(&mut sc, reg);
    sc.next_epoch(EXEC);
    staked_join(&mut sc, reg, a, b, &mut clock);
    a_assign_voter(&mut sc, reg, a, b, officers, &mut clock);
    a_assign_voter(&mut sc, reg, a, b, a, &mut clock);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    officers_cast(&mut sc, reg, officers, a, b, prop_id, &clock);
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EOwnScope)]
/// A cannot hand its vote in B to B itself.
fun assign_vote_to_target_ou_aborts() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let (a, _officers) = setup_committee(&mut sc, reg);
    sc.next_epoch(EXEC);
    staked_join(&mut sc, reg, a, b, &mut clock);
    a_assign_voter(&mut sc, reg, a, b, b, &mut clock);
    abort 0
}

#[test]
/// A stakes to B's existing delegate D1, moves the stake to D2, then unstakes
/// from D2 back to its treasury.
fun stake_to_delegate_redelegate_and_unstake() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);

    sc.next_tx(MEMBER);
    {
        let mut ou = sc.take_shared_by_id<OU>(a);
        let t = board_ticket(
            &mut sc,
            &mut ou,
            stake_to_delegate::new<SUI>(delegate_id(reg, b, D1), A_FUNDS),
            &clock,
        );
        let mut treasury = sc.take_shared_by_id<TreasuryVault>(ou.treasury_id());
        let mut vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
        let mut d = delegate(&sc, reg, b, D1);
        let mut tot = total(&sc, reg, b);
        delegation_ops::execute_stake_to_delegate<SUI>(
            &ou,
            &mut treasury,
            &mut vault,
            &mut d,
            &mut tot,
            t,
            sc.ctx(),
        );
        ts::return_shared(ou);
        ts::return_shared(treasury);
        ts::return_shared(vault);
        ts::return_shared(d);
        ts::return_shared(tot);
    };
    assert!(power_of(&mut sc, reg, b, D1) == D1_STAKE + A_FUNDS);

    let stake_id = only_id<HeldStake<SUI>>(&mut sc, a);
    sc.next_tx(MEMBER);
    {
        let mut ou = sc.take_shared_by_id<OU>(a);
        let t = board_ticket(
            &mut sc,
            &mut ou,
            redelegate_stake::new<SUI>(stake_id, delegate_id(reg, b, D2)),
            &clock,
        );
        let mut vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
        let mut from = delegate(&sc, reg, b, D1);
        let mut to = delegate(&sc, reg, b, D2);
        let mut tot = total(&sc, reg, b);
        let staking_reg = sc.take_shared_by_id<StakingRegistry>(reg);
        delegation_ops::execute_redelegate_stake<SUI>(
            &ou,
            &mut vault,
            &staking_reg,
            &mut from,
            &mut to,
            &mut tot,
            t,
            sc.ctx(),
        );
        ts::return_shared(staking_reg);
        // The scope's total is unchanged, and records that weight moved.
        assert!(staking::total_power(&tot) == D1_STAKE + A_FUNDS);
        assert!(staking::total_changed_in(&tot, sc.ctx().epoch()));
        ts::return_shared(tot);
        ts::return_shared(ou);
        ts::return_shared(vault);
        ts::return_shared(from);
        ts::return_shared(to);
    };
    assert!(power_of(&mut sc, reg, b, D1) == D1_STAKE);
    assert!(power_of(&mut sc, reg, b, D2) == A_FUNDS);
    assert!(total_power(&mut sc, reg, b) == D1_STAKE + A_FUNDS);

    board_unstake(&mut sc, reg, a, b, D2, &clock);
    assert!(treasury_balance(&mut sc, a) == A_FUNDS);
    assert!(power_of(&mut sc, reg, b, D2) == 0);
    assert!(total_power(&mut sc, reg, b) == D1_STAKE);

    clock.destroy_for_testing();
    sc.end();
}

#[test]
/// `is_ou_delegate` is true for the delegate JoinAsDelegate registers and
/// false for an account's delegate.
fun is_ou_delegate_tells_an_ous_delegate_from_an_accounts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    board_join(&mut sc, reg, a, b, &clock);

    sc.next_tx(MEMBER);
    {
        let ours = delegate(&sc, reg, b, ou_owner(a));
        let account = delegate(&sc, reg, b, D1);
        assert!(delegation_ops::is_ou_delegate(&ours));
        assert!(!delegation_ops::is_ou_delegate(&account));
        ts::return_shared(ours);
        ts::return_shared(account);
    };
    clock.destroy_for_testing();
    sc.end();
}

// === Rules ===

#[test, expected_failure(abort_code = armature::proposal::EBelowMinVotePower)]
/// A stake made in the snapshot epoch has no weight on that proposal, so a
/// treasury cannot stake and vote in one go.
fun stake_in_snapshot_epoch_does_not_count() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    sc.next_epoch(EXEC);
    board_join(&mut sc, reg, a, b, &clock);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    board_cast(&mut sc, reg, a, b, prop_id, true, &clock);
    abort 0
}

#[test, expected_failure(abort_code = armature::proposal::EAlreadyVoted)]
fun second_vote_by_same_ou_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    board_join(&mut sc, reg, a, b, &clock);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    board_cast(&mut sc, reg, a, b, prop_id, true, &clock);
    board_cast(&mut sc, reg, a, b, prop_id, false, &clock);
    abort 0
}

#[test, expected_failure(abort_code = armature::proposal::EVotingClosed)]
fun vote_after_targets_deadline_aborts() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    board_join(&mut sc, reg, a, b, &clock);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    clock.increment_for_testing(WEEK + 1);
    board_cast(&mut sc, reg, a, b, prop_id, true, &clock);
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EDelegateMismatch)]
/// The vote uses only the delegate the payload names, never one passed in.
fun vote_with_another_delegate_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    board_join(&mut sc, reg, a, b, &clock);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let payload = cast_delegate_vote::new(ou_delegate_id(reg, b, a), b, prop_id, true);
    let t = board_ticket(&mut sc, &mut ou, payload, &clock);
    run_cast(&mut sc, reg, &ou, b, prop_id, D1, t, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotBound)]
/// An OU cannot vote with an account's delegate, even one its board names.
fun vote_with_account_delegate_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let payload = cast_delegate_vote::new(delegate_id(reg, b, D1), b, prop_id, true);
    let t = board_ticket(&mut sc, &mut ou, payload, &clock);
    run_cast(&mut sc, reg, &ou, b, prop_id, D1, t, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staking::ENotVoter)]
/// An OU cannot vote with another OU's delegate: each votes only its own.
fun vote_with_another_ous_delegate_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    let c = setup_board_a(&mut sc, vector[MEMBER]);
    board_join(&mut sc, reg, c, b, &clock);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let payload = cast_delegate_vote::new(ou_delegate_id(reg, b, c), b, prop_id, true);
    let t = board_ticket(&mut sc, &mut ou, payload, &clock);
    run_cast(&mut sc, reg, &ou, b, prop_id, ou_owner(c), t, &clock);
    abort 0
}

#[test, expected_failure(abort_code = staking::EDelegateExists)]
/// An OU has one delegate per scope: a second join aborts.
fun second_join_in_same_scope_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    fund(&mut sc, a, A_FUNDS);
    board_join(&mut sc, reg, a, b, &clock);
    board_join(&mut sc, reg, a, b, &clock);
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EProposalMismatch)]
fun vote_on_other_proposal_than_voted_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    board_join(&mut sc, reg, a, b, &clock);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    sc.next_tx(MEMBER);
    let voted = object::id_from_address(@0xBAD);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let payload = cast_delegate_vote::new(ou_delegate_id(reg, b, a), b, voted, true);
    let t = board_ticket(&mut sc, &mut ou, payload, &clock);
    run_cast(&mut sc, reg, &ou, b, prop_id, ou_owner(a), t, &clock);
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EOwnOU)]
fun vote_naming_own_ou_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    board_join(&mut sc, reg, a, b, &clock);
    sc.next_epoch(EXEC);
    let prop_id = b_submit(&mut sc, reg, b, &clock);
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let payload = cast_delegate_vote::new(ou_delegate_id(reg, b, a), a, prop_id, true);
    let t = board_ticket(&mut sc, &mut ou, payload, &clock);
    let mut prop = sc.take_shared_by_id<Proposal<UpdateMetadata>>(prop_id);
    let d = delegate(&sc, reg, b, ou_owner(a));
    delegation_ops::execute_cast_delegate_vote<UpdateMetadata, SUI>(
        &ou,
        &ou,
        &mut prop,
        &d,
        t,
        &clock,
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EOwnScope)]
/// An OU cannot join the staking scope that bears its own ID.
fun join_own_scope_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, _b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    init_scope(&mut sc, reg, a);
    board_join(&mut sc, reg, a, a, &clock);
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EOwnScope)]
/// A staked OU cannot stake its treasury to one of its own delegates.
fun staked_ou_stake_to_own_delegate_aborts() {
    let mut sc = ts::begin(MEMBER);
    let mut clock = clock::create_for_testing(sc.ctx());
    let (reg, _b) = setup_b(&mut sc);
    let a = setup_staked_a(&mut sc, reg);
    // Any delegate in A's own scope, not only the one that executes.
    register(&mut sc, reg, a, A_OTHER_DELEGATE);
    sc.next_epoch(EXEC);
    let own = delegate_id(reg, a, A_OTHER_DELEGATE);
    a_pass_at_deadline(&mut sc, reg, a, stake_to_delegate::new<SUI>(own, A_FUNDS), DAY, &mut clock);
    sc.next_tx(A_DELEGATE);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = a_ticket<StakeToDelegate<SUI>>(&mut sc, reg, &mut ou, &clock);
    let mut treasury = sc.take_shared_by_id<TreasuryVault>(ou.treasury_id());
    let mut vault = sc.take_shared_by_id<CapabilityVault>(ou.capability_vault_id());
    let mut d = delegate(&sc, reg, a, A_OTHER_DELEGATE);
    let mut tot = total(&sc, reg, a);
    delegation_ops::execute_stake_to_delegate<SUI>(
        &ou,
        &mut treasury,
        &mut vault,
        &mut d,
        &mut tot,
        t,
        sc.ctx(),
    );
    abort 0
}

#[test, expected_failure(abort_code = delegation_ops::EScopeMismatch)]
/// JoinAsDelegate joins only the scope its payload names.
fun join_with_other_scopes_total_aborts() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER]);
    let c = object::id_from_address(@0xC);
    init_scope(&mut sc, reg, c);
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = board_ticket(&mut sc, &mut ou, join_as_delegate::new<SUI>(b, A_FUNDS), &clock);
    run_join(&mut sc, reg, &ou, c, t);
    abort 0
}

#[test, expected_failure(abort_code = armature::board_voting::EInsufficientVotingWeight)]
/// On a board of two, one member cannot cast the OU's stake alone: the
/// default quorum is more than half the board.
fun one_member_of_two_cannot_vote_alone() {
    let mut sc = ts::begin(MEMBER);
    let clock = clock::create_for_testing(sc.ctx());
    let (reg, b) = setup_b(&mut sc);
    let a = setup_board_a(&mut sc, vector[MEMBER, MEMBER2]);
    sc.next_tx(MEMBER);
    let mut ou = sc.take_shared_by_id<OU>(a);
    let t = board_ticket(
        &mut sc,
        &mut ou,
        cast_delegate_vote::new(
            object::id_from_address(@0xCA),
            b,
            object::id_from_address(@0x9),
            true,
        ),
        &clock,
    );
    run_cast(&mut sc, reg, &ou, b, object::id_from_address(@0x9), ou_owner(a), t, &clock);
    abort 0
}

// === Defaults ===

#[test]
/// The defaults hold every delegation type to 80% approval and give the vote
/// type a window that fits inside a staked OU's default 7-day vote.
fun default_configs() {
    let bv = delegation_setup::board_vote_config();
    assert!(bv.quorum() == 5_001 && bv.approval_threshold() == 8_000);
    assert!(bv.expiry_ms() == 2 * DAY && bv.execution_delay_ms() == 0);
    assert!(bv.permissions() == type_permissions::cast_delegate_vote());
    assert!(bv.borrow_scope().is_empty());

    let sv = delegation_setup::staked_vote_config();
    assert!(sv.quorum() == 1_000 && sv.approval_threshold() == 8_000);
    assert!(sv.expiry_ms() == 3 * DAY && sv.execution_delay_ms() == 0 && sv.early_pass());
    // Window plus delay plus a day to execute fits in B's 7 days.
    assert!(sv.expiry_ms() + sv.execution_delay_ms() + DAY < WEEK);

    let sm = delegation_setup::staked_manage_config();
    assert!(sm.quorum() == 1_000 && sm.approval_threshold() == 8_000);
    assert!(sm.execution_delay_ms() == DAY && !sm.early_pass());

    let bm = delegation_setup::board_manage_config();
    assert!(bm.quorum() == 5_001 && bm.approval_threshold() == 8_000);
    assert!(bm.execution_delay_ms() == 0);

    assert!(delegation_setup::board_type_inits<SUI>(label()).length() == 6);
    assert!(delegation_setup::staked_type_inits<SUI>(label()).length() == 6);
}

#[test]
/// The defaults pass the framework's floors on both governance types, and
/// a second coin can be added next to the first.
fun defaults_enable_on_board_and_staked_ous() {
    let mut sc = ts::begin(MEMBER);
    let mut board = delegation_setup::board_type_inits<SUI>(label());
    board.append(delegation_setup::board_stake_type_inits<OTHER>(b"OTHER".to_ascii_string()));
    org::create_configured(
        &governance::init_board(vector[MEMBER]),
        string::utf8(b"Board"),
        string::utf8(b""),
        board,
        sc.ctx(),
    );
    sc.next_tx(MEMBER);
    org::create_configured(
        &governance::init_staked<SUI>(1, 1, 1, vector[]),
        string::utf8(b"Staked"),
        string::utf8(b""),
        delegation_setup::staked_type_inits<SUI>(label()),
        sc.ctx(),
    );
    sc.end();
}

public struct OTHER has drop {}
