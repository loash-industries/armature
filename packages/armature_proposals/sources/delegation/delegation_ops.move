/// Handlers that let an OU, Board or Staked, stake its own treasury coins in
/// another OU's staking scope, delegate them, and vote with them.
///
/// Every position stays with the OU: each `HeldStake` lives in its capability
/// vault, and unstaking deposits every token back into its own treasury. No
/// handler here sends a coin or a stake to an address.
///
/// A `HeldStake` is an object, so other proposal types can move it: to a
/// SubOU's vault, to a migration successor, or to an address through a
/// `ReleaseCap` built by a package version from before `ReleaseCap` refused
/// it. Moving it gives nobody its tokens. The stake is bound in
/// `armature_staking` to `DelegationAuth` and to the OU that staked it, so
/// only that OU's own UnstakeToTreasury turns it back into coins, and only
/// into that OU's treasury. A stake held anywhere else does nothing until it
/// is back in that OU's vault.
///
/// The one hand-over is migration. A migrating OU names its successor on
/// chain, and `record_successor` copies that into the staking registry, where
/// it outlives the predecessor. A successor's handlers then take over the
/// stakes its predecessor made.
///
/// The OU's delegate is a bound delegate (`staking::register_bound_delegate*`)
/// for witness `DelegationAuth` and the OU's ID. It has no cap object, so its
/// vote cannot be transferred, released or extracted from a vault. Only this
/// module can make a `DelegationAuth`, and every handler here acts for the
/// ticket's OU (`ticket_ou_id`), never for an ID from a payload: the OU votes
/// with its delegate only through its own governance, and only it can hand
/// the vote to another OU (`AssignDelegateVoter`) or take it back.
///
/// Voting lends a `DelegateCap` for this transaction
/// (`staking::lend_delegate_cap`), passes it to `staked_voting::vote`, and
/// returns it. The framework is unchanged: to the target OU this is an
/// ordinary delegate's vote.
///
/// An OU may not stake, delegate or vote in its own staking scope (EOwnScope,
/// EOwnOU): its treasury would otherwise vote on its own proposals. That rule
/// cannot see loops through other OUs (A stakes in B while B controls A); an
/// org that builds one has to watch for it.
module armature_proposals::delegation_ops;

use armature::capability_vault::CapabilityVault;
use armature::ou::OU;
use armature::proposal::{ExecutionTicket, Proposal};
use armature::staked_voting;
use armature::treasury_vault::TreasuryVault;
use armature_proposals::assign_delegate_voter::{Self, AssignDelegateVoter};
use armature_proposals::cast_delegate_vote::{Self, CastDelegateVote};
use armature_proposals::join_as_delegate::{Self, JoinAsDelegate};
use armature_proposals::redelegate_stake::{Self, RedelegateStake};
use armature_proposals::stake_to_delegate::{Self, StakeToDelegate};
use armature_proposals::type_permissions;
use armature_proposals::unstake_to_treasury::{Self, UnstakeToTreasury};
use armature_staking::staking::{Self, Delegate, HeldStake, StakingRegistry, TotalStake};
use std::type_name;
use sui::clock::Clock;
use sui::event;

// === Errors ===

/// A vault or treasury passed is not the ticket OU's.
const EVaultOUMismatch: u64 = 0;
/// The OU passed is not the ticket's OU.
const EOUMismatch: u64 = 1;
/// The target scope is the acting OU's own staking scope.
const EOwnScope: u64 = 2;
/// The `TotalStake` passed is not the payload's scope.
const EScopeMismatch: u64 = 3;
/// The `Delegate` passed is not the one the payload names.
const EDelegateMismatch: u64 = 4;
/// The `Proposal` passed is not the payload's.
const EProposalMismatch: u64 = 5;
/// The target `OU` passed is not the payload's.
const ETargetOUMismatch: u64 = 6;
/// The target OU is the acting OU.
const EOwnOU: u64 = 7;
/// The voter `OU` passed is not the payload's.
const EVoterOUMismatch: u64 = 8;
/// `record_successor` for an OU that is not migrating: it has no successor.
const ENotMigrating: u64 = 9;

/// Most successors a stake follows in one call. An OU migrates rarely; a
/// stake further behind than this is brought forward over several calls.
const MAX_SUCCESSOR_HOPS: u64 = 8;

// === Witness ===

/// The witness this module binds its delegates to. It has no constructor
/// outside this module and is never returned, so only these handlers can vote
/// with, or reassign, a delegate this module registered.
public struct DelegationAuth has drop {}

// === Events ===

public struct JoinedAsDelegate has copy, drop {
    ou_id: ID,
    coin_type: std::ascii::String,
    scope: ID,
    delegate_id: ID,
    stake_id: ID,
    amount: u64,
}

public struct StakedToDelegate has copy, drop {
    ou_id: ID,
    coin_type: std::ascii::String,
    scope: ID,
    delegate_id: ID,
    stake_id: ID,
    amount: u64,
}

public struct StakeRedelegated has copy, drop {
    ou_id: ID,
    stake_id: ID,
    from_delegate_id: ID,
    to_delegate_id: ID,
}

public struct StakeReturnedToTreasury has copy, drop {
    ou_id: ID,
    coin_type: std::ascii::String,
    stake_id: ID,
    amount: u64,
}

public struct DelegateVoterAssigned has copy, drop {
    ou_id: ID,
    delegate_id: ID,
    voter_ou: ID,
}

public struct DelegateVoteCast has copy, drop {
    ou_id: ID,
    target_ou: ID,
    proposal_id: ID,
    delegate_id: ID,
    approve: bool,
}

// === Handlers ===

/// Execute JoinAsDelegate: withdraw the amount, register this OU's bound
/// delegate in the payload's scope with it staked to itself, and keep the
/// stake in the capability vault. Aborts with `staking::EDelegateExists` if
/// the OU already has a delegate there: use StakeToDelegate to add to it.
/// Needs TREASURY_WITHDRAW and VAULT_STORE.
public fun execute_join_as_delegate<T>(
    ou: &OU,
    treasury: &mut TreasuryVault,
    vault: &mut CapabilityVault,
    registry: &mut StakingRegistry,
    total: &mut TotalStake<T>,
    ticket: ExecutionTicket<JoinAsDelegate<T>>,
    ctx: &mut TxContext,
) {
    let ou_id = ticket.ticket_ou_id();
    assert_own_objects(ou, ou_id, treasury.ou_id(), vault.ou_id());
    let payload = ticket.ticket_payload();
    let scope = payload.scope();
    let amount = payload.amount();
    assert!(staking::total_scope(total) == scope, EScopeMismatch);
    assert_not_own_scope(ou, scope);

    let req = ticket.ticket_request(join_as_delegate::permit<T>());
    let coin = treasury.withdraw<T, JoinAsDelegate<T>>(amount, req, ctx);
    let (delegate_id, stake) = staking::register_bound_delegate_with_stake(
        DelegationAuth {},
        registry,
        total,
        ou_id,
        coin,
        ctx,
    );
    let stake_id = object::id(&stake);
    vault.store_cap(stake, req);

    event::emit(JoinedAsDelegate {
        ou_id,
        coin_type: type_name::with_original_ids<T>().into_string(),
        scope,
        delegate_id,
        stake_id,
        amount,
    });
    ticket.discharge(join_as_delegate::permit<T>());
}

/// Execute StakeToDelegate: withdraw the amount, stake it to the payload's
/// delegate, and keep the stake in the capability vault.
/// Needs TREASURY_WITHDRAW and VAULT_STORE.
public fun execute_stake_to_delegate<T>(
    ou: &OU,
    treasury: &mut TreasuryVault,
    vault: &mut CapabilityVault,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    ticket: ExecutionTicket<StakeToDelegate<T>>,
    ctx: &mut TxContext,
) {
    let ou_id = ticket.ticket_ou_id();
    assert_own_objects(ou, ou_id, treasury.ou_id(), vault.ou_id());
    let payload = ticket.ticket_payload();
    let amount = payload.amount();
    assert!(object::id(delegate) == payload.delegate(), EDelegateMismatch);
    let scope = staking::delegate_scope(delegate);
    assert_not_own_scope(ou, scope);

    let req = ticket.ticket_request(stake_to_delegate::permit<T>());
    let coin = treasury.withdraw<T, StakeToDelegate<T>>(amount, req, ctx);
    let stake = staking::stake_held(DelegationAuth {}, delegate, total, ou_id, coin, ctx);
    let stake_id = object::id(&stake);
    vault.store_cap(stake, req);

    event::emit(StakedToDelegate {
        ou_id,
        coin_type: type_name::with_original_ids<T>().into_string(),
        scope,
        delegate_id: object::id(delegate),
        stake_id,
        amount,
    });
    ticket.discharge(stake_to_delegate::permit<T>());
}

/// Execute RedelegateStake: point the vault's held stake at the payload's
/// delegate. `from` is the stake's current delegate and `total` its scope's
/// total, which records that weight moved in this epoch. The stake must be
/// this OU's, or one a predecessor of this OU made (`staking::ENotPrincipal`).
/// Needs VAULT_BORROW with `HeldStake<T>` in the borrow scope.
public fun execute_redelegate_stake<T>(
    ou: &OU,
    vault: &mut CapabilityVault,
    registry: &StakingRegistry,
    from: &mut Delegate<T>,
    to: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    ticket: ExecutionTicket<RedelegateStake<T>>,
    ctx: &TxContext,
) {
    let ou_id = ticket.ticket_ou_id();
    assert_own_objects(ou, ou_id, ou_id, vault.ou_id());
    let payload = ticket.ticket_payload();
    let stake_id = payload.stake_id();
    assert!(object::id(to) == payload.to_delegate(), EDelegateMismatch);
    assert_not_own_scope(ou, staking::delegate_scope(to));

    let req = ticket.ticket_request(redelegate_stake::permit<T>());
    let stake: &mut HeldStake<T> = vault.borrow_cap_mut(stake_id, req);
    let from_delegate_id = staking::held_stake_delegate(stake);
    inherit(registry, stake, ou_id);
    staking::redelegate_held(DelegationAuth {}, stake, from, to, total, ou_id, ctx);

    event::emit(StakeRedelegated {
        ou_id,
        stake_id,
        from_delegate_id,
        to_delegate_id: object::id(to),
    });
    ticket.discharge(redelegate_stake::permit<T>());
}

/// Execute UnstakeToTreasury: take the held stake out of the vault, unstake
/// it, and deposit every token into this OU's treasury. `delegate` is the
/// stake's delegate and `total` its scope's total. The stake must be this
/// OU's, or one a predecessor of this OU made (`staking::ENotPrincipal`): a
/// stake another OU made stays locked, whoever's vault holds it.
/// Needs VAULT_EXTRACT.
public fun execute_unstake_to_treasury<T>(
    treasury: &mut TreasuryVault,
    vault: &mut CapabilityVault,
    registry: &StakingRegistry,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    ticket: ExecutionTicket<UnstakeToTreasury<T>>,
    ctx: &mut TxContext,
) {
    let ou_id = ticket.ticket_ou_id();
    assert!(treasury.ou_id() == ou_id && vault.ou_id() == ou_id, EVaultOUMismatch);
    let stake_id = ticket.ticket_payload().stake_id();

    let req = ticket.ticket_request(unstake_to_treasury::permit<T>());
    let mut stake: HeldStake<T> = vault.extract_cap(stake_id, req);
    inherit(registry, &mut stake, ou_id);
    let coin = staking::unstake_held(DelegationAuth {}, stake, delegate, total, ou_id, ctx);
    let amount = coin.value();
    treasury.deposit(coin, ctx);

    event::emit(StakeReturnedToTreasury {
        ou_id,
        coin_type: type_name::with_original_ids<T>().into_string(),
        stake_id,
        amount,
    });
    ticket.discharge(unstake_to_treasury::permit<T>());
}

/// Execute AssignDelegateVoter: let `voter_ou` vote with this OU's bound
/// `delegate`; name this OU to take the vote back. Only the OU the delegate
/// was registered for can do this (`staking::ENotPrincipal`), so an OU that
/// was handed the vote cannot pass it on or keep it. `total` is the
/// delegate's scope's total, which records that a voter changed in this
/// epoch.
/// Needs VAULT_EXTRACT: like moving a cap out of the vault, it moves who acts
/// with the OU's stake, so it keeps the 80% floor.
public fun execute_assign_delegate_voter<T>(
    voter_ou: &OU,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    ticket: ExecutionTicket<AssignDelegateVoter>,
    ctx: &TxContext,
) {
    let ou_id = ticket.ticket_ou_id();
    let payload = ticket.ticket_payload();
    let voter_id = payload.voter_ou();
    assert!(voter_ou.id() == voter_id, EVoterOUMismatch);
    assert!(object::id(delegate) == payload.delegate(), EDelegateMismatch);
    // The voter must be able to vote there: not the scope's own OU.
    assert_not_own_scope(voter_ou, staking::delegate_scope(delegate));

    let req = ticket.ticket_request(assign_delegate_voter::permit());
    req.assert_permitted(type_permissions::assign_delegate_voter());
    staking::set_bound_voter(DelegationAuth {}, delegate, total, ou_id, voter_id, ctx);

    event::emit(DelegateVoterAssigned {
        ou_id,
        delegate_id: object::id(delegate),
        voter_ou: voter_id,
    });
    ticket.discharge(assign_delegate_voter::permit());
}

/// Execute CastDelegateVote: vote on the target OU's proposal with the weight
/// of bound `delegate`, whose voter must be this OU (`staking::ENotVoter`).
/// `ou` is the acting OU and `target_ou` the staked OU that owns `proposal`.
/// The vote itself runs every check `staked_voting::vote` runs (coin, scope,
/// snapshot weight, deadline, one vote per delegate).
/// Needs VAULT_BORROW: it acts with the stake the vault holds, so it keeps
/// the 80% floor.
public fun execute_cast_delegate_vote<P: store, T>(
    ou: &OU,
    target_ou: &OU,
    proposal: &mut Proposal<P>,
    delegate: &Delegate<T>,
    ticket: ExecutionTicket<CastDelegateVote>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let ou_id = ticket.ticket_ou_id();
    assert!(ou.id() == ou_id, EOUMismatch);
    let payload = ticket.ticket_payload();
    let target_id = payload.target_ou();
    let proposal_id = payload.proposal_id();
    let approve = payload.approve();
    assert!(target_ou.id() == target_id, ETargetOUMismatch);
    assert!(target_id != ou_id, EOwnOU);
    assert!(object::id(proposal) == proposal_id, EProposalMismatch);
    assert!(object::id(delegate) == payload.delegate(), EDelegateMismatch);
    assert_not_own_scope(ou, staking::delegate_scope(delegate));

    let req = ticket.ticket_request(cast_delegate_vote::permit());
    req.assert_permitted(type_permissions::cast_delegate_vote());
    let (cap, loan) = staking::lend_delegate_cap(DelegationAuth {}, delegate, ou_id, ctx);
    staked_voting::vote(proposal, target_ou, delegate, &cap, approve, clock, ctx);
    staking::return_delegate_cap(cap, loan);

    event::emit(DelegateVoteCast {
        ou_id,
        target_ou: target_id,
        proposal_id,
        delegate_id: object::id(delegate),
        approve,
    });
    ticket.discharge(cast_delegate_vote::permit());
}

// === Migration ===

/// Record a migrating OU's successor in the staking registry, so the
/// successor can use the stakes its predecessor made. Anyone may call it:
/// the OU itself says who its successor is, and that never changes. Calling
/// it again does nothing.
///
/// Call it before the predecessor is destroyed. `ou::destroy` needs
/// an empty vault, so the stakes move to the successor first, and without
/// this record they would stay locked there.
public fun record_successor(predecessor: &OU, registry: &mut StakingRegistry) {
    let status = predecessor.status();
    assert!(status.is_migrating(), ENotMigrating);
    staking::set_successor(
        DelegationAuth {},
        registry,
        predecessor.id(),
        status.successor_ou_id(),
    );
}

// === Views ===

/// Whether `delegate` is an OU's: a bound delegate this module registered
/// (`JoinAsDelegate`), whose principal and voter are OU IDs. Anyone can
/// register a bound delegate under a witness of their own that names any OU,
/// so a caller that grants something to an OU's delegate checks this first.
public fun is_ou_delegate<T>(delegate: &Delegate<T>): bool {
    delegate.is_bound() &&
    delegate.bound_issuer() == type_name::with_defining_ids<DelegationAuth>()
}

// === Internal ===

/// Abort unless `ou`, the treasury and the vault (by their OU IDs) are all
/// the ticket's OU.
fun assert_own_objects(ou: &OU, ou_id: ID, treasury_ou: ID, vault_ou: ID) {
    assert!(ou.id() == ou_id, EOUMismatch);
    assert!(treasury_ou == ou_id && vault_ou == ou_id, EVaultOUMismatch);
}

/// Bring a stake a predecessor of `ou_id` made forward to `ou_id`, one
/// recorded successor at a time. A stake that is already this OU's, or whose
/// line of successors does not reach this OU, is left for the staking call
/// to accept or refuse.
fun inherit<T>(registry: &StakingRegistry, stake: &mut HeldStake<T>, ou_id: ID) {
    let mut hops = 0;
    while (hops < MAX_SUCCESSOR_HOPS && staking::held_stake_principal(stake) != ou_id) {
        let principal = staking::held_stake_principal(stake);
        if (staking::successor_of<DelegationAuth>(registry, principal).is_none()) return;
        staking::follow_successor(DelegationAuth {}, registry, stake);
        hops = hops + 1;
    }
}

/// Abort with EOwnScope if `scope` is the acting OU's own: its staking scope
/// if it is staked, or its ID, which is the scope a staked OU takes.
fun assert_not_own_scope(ou: &OU, scope: ID) {
    assert!(scope != ou.id(), EOwnScope);
    let gov = ou.governance();
    assert!(!gov.is_staked() || gov.staked_scope() != scope, EOwnScope);
}

// === Test helpers ===

#[test_only]
/// The witness, so a test can make a stake bound to an OU without a vote.
public fun auth_for_testing(): DelegationAuth { DelegationAuth {} }
