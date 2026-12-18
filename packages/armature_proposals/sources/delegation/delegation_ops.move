/// Handlers that let an OU, Board or Staked, stake its own treasury coins in
/// another OU's staking scope, delegate them, and vote with them.
///
/// Every position stays with the OU: the `HeldStake` and `HeldDelegateCap`
/// live in its capability vault, and unstaking deposits every token back into
/// its own treasury. No handler sends a coin, a stake or a cap to an address.
///
/// Voting borrows the vault's `HeldDelegateCap`, lends a `DelegateCap` from
/// it for this transaction (`staking::lend_delegate_cap`), passes that to
/// `staked_voting::vote`, and returns it. The framework is unchanged: to the
/// target OU this is an ordinary delegate's vote.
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
use armature_proposals::cast_delegate_vote::{Self, CastDelegateVote};
use armature_proposals::join_as_delegate::{Self, JoinAsDelegate};
use armature_proposals::redelegate_stake::{Self, RedelegateStake};
use armature_proposals::stake_to_delegate::{Self, StakeToDelegate};
use armature_proposals::unstake_to_treasury::{Self, UnstakeToTreasury};
use armature_staking::staking::{
    Self,
    Delegate,
    HeldDelegateCap,
    HeldStake,
    StakingRegistry,
    TotalStake
};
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
/// The `Delegate` passed is not the one the payload or the held cap names.
const EDelegateMismatch: u64 = 4;
/// The `Proposal` passed is not the payload's.
const EProposalMismatch: u64 = 5;
/// The target `OU` passed is not the payload's.
const ETargetOUMismatch: u64 = 6;
/// The target OU is the acting OU.
const EOwnOU: u64 = 7;

// === Events ===

public struct JoinedAsDelegate has copy, drop {
    ou_id: ID,
    coin_type: std::ascii::String,
    scope: ID,
    delegate_id: ID,
    held_cap_id: ID,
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

public struct DelegateVoteCast has copy, drop {
    ou_id: ID,
    target_ou: ID,
    proposal_id: ID,
    delegate_id: ID,
    approve: bool,
}

// === Handlers ===

/// Execute JoinAsDelegate: withdraw the amount, register this OU as a delegate
/// in the payload's scope with it staked to itself, and keep the held cap and
/// the stake in the capability vault.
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
    let (cap, stake) = staking::register_held_delegate_with_stake(registry, total, coin, ctx);
    let delegate_id = staking::held_cap_delegate(&cap);
    let held_cap_id = object::id(&cap);
    let stake_id = object::id(&stake);
    vault.store_cap(cap, req);
    vault.store_cap(stake, req);

    event::emit(JoinedAsDelegate {
        ou_id,
        coin_type: type_name::with_original_ids<T>().into_string(),
        scope,
        delegate_id,
        held_cap_id,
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
    let stake = staking::stake_held(delegate, total, coin, ctx);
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
/// delegate. `from` is the stake's current delegate.
/// Needs VAULT_BORROW with `HeldStake<T>` in the borrow scope.
public fun execute_redelegate_stake<T>(
    ou: &OU,
    vault: &mut CapabilityVault,
    from: &mut Delegate<T>,
    to: &mut Delegate<T>,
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
    staking::redelegate_held(stake, from, to, ctx);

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
/// stake's delegate and `total` its scope's total.
/// Needs VAULT_EXTRACT.
public fun execute_unstake_to_treasury<T>(
    treasury: &mut TreasuryVault,
    vault: &mut CapabilityVault,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    ticket: ExecutionTicket<UnstakeToTreasury<T>>,
    ctx: &mut TxContext,
) {
    let ou_id = ticket.ticket_ou_id();
    assert!(treasury.ou_id() == ou_id && vault.ou_id() == ou_id, EVaultOUMismatch);
    let stake_id = ticket.ticket_payload().stake_id();

    let req = ticket.ticket_request(unstake_to_treasury::permit<T>());
    let stake: HeldStake<T> = vault.extract_cap(stake_id, req);
    let coin = staking::unstake_held(stake, delegate, total, ctx);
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

/// Execute CastDelegateVote: vote on the target OU's proposal with the weight
/// of the delegate whose held cap the vault holds. `ou` is the acting OU,
/// `target_ou` the staked OU that owns `proposal`, and `delegate` the held
/// cap's delegate. The vote itself runs every check `staked_voting::vote`
/// runs (coin, scope, snapshot weight, deadline, one vote per delegate).
/// Needs VAULT_BORROW with `HeldDelegateCap` in the borrow scope.
public fun execute_cast_delegate_vote<P: store, T>(
    ou: &OU,
    vault: &CapabilityVault,
    target_ou: &OU,
    proposal: &mut Proposal<P>,
    delegate: &Delegate<T>,
    ticket: ExecutionTicket<CastDelegateVote>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let ou_id = ticket.ticket_ou_id();
    assert_own_objects(ou, ou_id, ou_id, vault.ou_id());
    let payload = ticket.ticket_payload();
    let target_id = payload.target_ou();
    let proposal_id = payload.proposal_id();
    let approve = payload.approve();
    assert!(target_ou.id() == target_id, ETargetOUMismatch);
    assert!(target_id != ou_id, EOwnOU);
    assert!(object::id(proposal) == proposal_id, EProposalMismatch);
    assert_not_own_scope(ou, staking::delegate_scope(delegate));

    let req = ticket.ticket_request(cast_delegate_vote::permit());
    let held: &HeldDelegateCap = vault.borrow_cap(payload.held_cap_id(), req);
    assert!(staking::held_cap_delegate(held) == object::id(delegate), EDelegateMismatch);
    let (cap, loan) = staking::lend_delegate_cap(held, ctx);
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

// === Internal ===

/// Abort unless `ou`, the treasury and the vault (by their OU IDs) are all
/// the ticket's OU.
fun assert_own_objects(ou: &OU, ou_id: ID, treasury_ou: ID, vault_ou: ID) {
    assert!(ou.id() == ou_id, EOUMismatch);
    assert!(treasury_ou == ou_id && vault_ou == ou_id, EVaultOUMismatch);
}

/// Abort with EOwnScope if `scope` is the acting OU's own: its staking scope
/// if it is staked, or its ID, which is the scope a staked OU takes.
fun assert_not_own_scope(ou: &OU, scope: ID) {
    assert!(scope != ou.id(), EOwnScope);
    let gov = ou.governance();
    assert!(!gov.is_staked() || gov.staked_scope() != scope, EOwnScope);
}
