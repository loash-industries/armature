/// Token staking and delegation for Armature's Staked governance type.
///
/// This package holds stakes and delegates and knows nothing about OUs or the
/// framework. Every `Delegate<T>` and `TotalStake<T>` belongs to one *scope*,
/// an `ID` the package treats as an opaque key; the framework uses an OU's ID.
///
/// It is published, audited and then made immutable, so no upgrade key can
/// touch the exit path. That is why it has no version gate: no release of it
/// can be retired.
///
/// Safety rules for holders (see the design doc, "Safety for token holders"):
/// - A `Stake<T>` has `key` only and is owned by its holder. Only the holder can
///   pass it into a transaction, and only this module can open it.
/// - `unstake` checks only that the stake's own `Delegate` and the `TotalStake`
///   of that delegate's scope were passed, and subtracts with saturation. It
///   has no cooldown.
/// - The module has no function that deletes a `Delegate` or a `TotalStake`.
///
/// Bound delegates (`register_bound_delegate*`) are delegates of an object,
/// such as an OU, rather than an account. There is no cap object for one, so
/// there is nothing to transfer: it is bound to the witness type `W` of the
/// module that registered it and to a principal ID, and only `W`'s module can
/// lend a `DelegateCap` for it, for the one ID the principal named as voter.
///
/// A `HeldStake` is bound the same way. It is an object with `store`, so it
/// can be moved: a vault can release it, and another vault can adopt it. But
/// it records the witness type of the module that made it and the principal
/// it was made for, and only that module acting for that principal can add
/// to it, move it or unstake it. Wherever the object goes, its tokens leave
/// only through the principal's own issuer. When a principal is replaced
/// (an OU that migrates), its issuer records the successor once
/// (`set_successor`), and the successor's stakes follow (`follow_successor`).
///
/// Weights for votes are read through `power_at` / `total_at`: the value at
/// the end of the epoch before the snapshot epoch (`MIN_STAKE_EPOCHS = 1`).
/// Stake added, moved or removed in the snapshot epoch or later never affects
/// that snapshot, so tokens borrowed within one transaction carry no weight
/// and a stake cannot vote twice by moving between delegates. Holding stake
/// across a single epoch change is enough to count; turnout, not stake age,
/// is the defence against rented votes.
///
/// A scope's `TotalStake` history also says in which epochs the scope's
/// delegates may have changed weight or voter: it gets an entry for the
/// current epoch on every stake, top-up and unstake, on `redelegate_held`,
/// and on `set_bound_voter`. A reader that grants access by `power_at` (a
/// message thread scoped to the OU's voters, say) reads that one object to
/// learn whether anyone may have dropped out since an epoch. The exception is
/// `redelegate`, for account stakes: it was published without the
/// `TotalStake` argument, and an upgrade cannot add one. It moves weight
/// between two delegates and leaves no entry. The next fresh publish of this
/// package, before it is made immutable, has to give it the argument.
module armature_staking::staking;

use std::bcs;
use std::type_name::{Self, TypeName};
use sui::address;
use sui::balance::Balance;
use sui::coin::{Self, Coin};
use sui::derived_object;
use sui::dynamic_field;
use sui::event;
use sui::hash;

// === Errors ===

/// The `Delegate` passed is not the one the stake points at.
const EWrongDelegate: u64 = 0;
/// The objects passed belong to different scopes.
const EScopeMismatch: u64 = 1;
/// A stake or top-up of zero tokens.
const EZeroAmount: u64 = 2;
/// A weight read for an epoch that has not started.
const ESnapshotInFuture: u64 = 3;
/// A weight read for an epoch older than `MAX_VOTING_EPOCHS`: its history may
/// have been pruned.
const ESnapshotTooOld: u64 = 4;
/// `init_scope` for a coin and scope that already have a `TotalStake`.
const EScopeExists: u64 = 5;
/// `register_delegate` by an address that already has a delegate for the coin
/// in that scope.
const EDelegateExists: u64 = 6;
/// `return_delegate_cap` given a `DelegateCap` other than the one its loan lent.
const ELoanMismatch: u64 = 7;
/// A bound delegate or a held stake used with a witness other than the one it
/// was bound to.
const EWrongIssuer: u64 = 8;
/// `lend_delegate_cap` for an ID that is not the bound delegate's voter.
const ENotVoter: u64 = 9;
/// `set_bound_voter` for an ID that is not the bound delegate's principal, or
/// a held-stake call for an ID that is not the stake's principal.
const ENotPrincipal: u64 = 10;
/// A bound-delegate call on an account's delegate.
const ENotBound: u64 = 11;
/// `set_successor` for a principal that already has a different successor.
const ESuccessorSet: u64 = 12;
/// `follow_successor` for a stake whose principal has no recorded successor.
const ENoSuccessor: u64 = 13;

// === Constants ===

/// Epoch boundaries a stake must sit with the same delegate before it counts.
/// One: a past snapshot is needed so a stake cannot vote through two
/// delegates, and longer windows are sampled only at epoch ends, so they add
/// no real holding cost.
const MIN_STAKE_EPOCHS: u64 = 1;
/// Oldest snapshot (in epochs before the current one) a weight can be read for.
const MAX_VOTING_EPOCHS: u64 = 14;
/// Prefix of the preimage of a bound delegate's owner address. No account
/// address can equal one: an account's preimage starts with its key scheme
/// flag, never this byte.
const BOUND_OWNER_DOMAIN: vector<u8> = b"armature_staking::bound_delegate";

// === Structs ===

/// Owned by the token holder. Holds the locked tokens. Its scope is its
/// delegate's scope.
public struct Stake<phantom T> has key {
    id: UID,
    balance: Balance<T>,
    delegate: ID,
}

/// Shared, one per delegate per scope. Derived from the StakingRegistry by
/// `DelegateKey<T> { scope, owner }`, so each address has at most one per coin
/// and scope. Never deleted.
public struct Delegate<phantom T> has key {
    id: UID,
    scope: ID,
    owner: address,
    /// Current total staked to this delegate.
    power: u64,
    /// `(epoch, power)` after all changes in that epoch, oldest first; bounded
    /// by `MAX_VOTING_EPOCHS + MIN_STAKE_EPOCHS + 2` entries.
    history: vector<Checkpoint>,
}

/// Shared, one per coin type per scope. Derived from the StakingRegistry by
/// `TotalStakeKey<T> { scope }`, so only one can exist for each `T` and scope.
/// Never deleted.
public struct TotalStake<phantom T> has key {
    id: UID,
    scope: ID,
    /// Current total staked `T` in this scope, across all its delegates.
    power: u64,
    /// `(epoch, power)` after all changes in that epoch, oldest first, bounded
    /// like a delegate's. An epoch also gets an entry, at an unchanged power,
    /// when a held stake moved between delegates or a bound delegate's voter
    /// changed in it (see the module doc).
    history: vector<Checkpoint>,
}

/// Shared, created once in the module's init. The parent every `TotalStake`
/// and `Delegate` is derived from.
public struct StakingRegistry has key {
    id: UID,
}

public struct DelegateKey<phantom T> has copy, drop, store { scope: ID, owner: address }

public struct TotalStakeKey<phantom T> has copy, drop, store { scope: ID }

public struct Checkpoint has copy, drop, store {
    epoch: u64,
    power: u64,
}

/// Owned by the delegate. Authorizes voting with one Delegate's weight.
/// `key` only: it cannot be transferred, so the owner named in the
/// Delegate's derivation key always holds it.
public struct DelegateCap has key {
    id: UID,
    delegate: ID,
}

/// A stake an object holds: the same position as a `Stake`, with `store`, so
/// an OU's capability vault can keep it. Counts toward its delegate and its
/// scope's total exactly like a `Stake`. It moves weight only to its own
/// delegate: holding it does not let anyone vote.
///
/// Holding it does not let anyone spend it either. Only `issuer`'s module,
/// acting for `principal`, can top it up, redelegate it or unstake it, so an
/// address or another vault that comes to hold the object can do nothing
/// with it.
public struct HeldStake<phantom T> has key, store {
    id: UID,
    balance: Balance<T>,
    delegate: ID,
    /// The witness type of the module that made it (defining IDs).
    issuer: TypeName,
    /// The ID it was made for, such as an OU. Changes only to a recorded
    /// successor (`follow_successor`).
    principal: ID,
}

/// Key of a principal's successor under one issuer, a dynamic field on the
/// `StakingRegistry`. Its value is the successor's ID.
public struct SuccessorKey has copy, drop, store {
    issuer: TypeName,
    principal: ID,
}

/// Key of a bound delegate's `Binding`, a dynamic field on the delegate.
public struct BindingKey has copy, drop, store {}

/// Who may vote with a bound delegate. Set once by `register_bound_delegate*`;
/// only `voter` ever changes.
/// - `issuer`: the witness type of the module that registered it (defining
///   IDs). Only that module can construct the witness, so only its code can
///   lend a cap for the delegate or change its voter.
/// - `principal`: the ID the issuer registered it for, such as an OU. The
///   delegate's owner address is derived from `issuer` and `principal`.
/// - `voter`: the one ID the issuer may lend a cap for. Starts as
///   `principal`; only `principal` can change it (`set_bound_voter`).
public struct Binding has store {
    issuer: TypeName,
    principal: ID,
    voter: ID,
}

/// Hot potato from `lend_delegate_cap`. `return_delegate_cap` consumes it
/// with the `DelegateCap` it lent, in the same transaction.
public struct DelegateCapLoan {
    delegate: ID,
    lent_cap: ID,
}

// === Events ===

public struct ScopeInitialized has copy, drop {
    total_id: ID,
    coin: TypeName,
    scope: ID,
}

public struct DelegateRegistered has copy, drop {
    delegate_id: ID,
    cap_id: ID,
    coin: TypeName,
    scope: ID,
    owner: address,
}

public struct Staked has copy, drop {
    stake_id: ID,
    delegate_id: ID,
    scope: ID,
    holder: address,
    amount: u64,
}

public struct StakeAdded has copy, drop {
    stake_id: ID,
    delegate_id: ID,
    amount: u64,
    new_amount: u64,
}

public struct Redelegated has copy, drop {
    stake_id: ID,
    from_delegate_id: ID,
    to_delegate_id: ID,
    amount: u64,
}

public struct Unstaked has copy, drop {
    stake_id: ID,
    delegate_id: ID,
    scope: ID,
    holder: address,
    amount: u64,
}

/// Emitted with `DelegateRegistered` for a bound delegate. There is no cap,
/// so `cap_id` there is `@0x0`, and `owner` is `bound_owner` of `issuer` and
/// `principal`.
public struct BoundDelegateRegistered has copy, drop {
    delegate_id: ID,
    issuer: TypeName,
    principal: ID,
}

/// A bound delegate's voter changed, by its principal through its issuer.
public struct BoundVoterSet has copy, drop {
    delegate_id: ID,
    principal: ID,
    previous_voter: ID,
    voter: ID,
}

/// Emitted with `Staked` when the position is a `HeldStake`. Its `holder`
/// there is the stake's own address, since no account owns it.
public struct HeldStakeCreated has copy, drop {
    stake_id: ID,
    issuer: TypeName,
    principal: ID,
}

/// An issuer recorded that `successor` replaces `principal`.
public struct SuccessorSet has copy, drop {
    issuer: TypeName,
    principal: ID,
    successor: ID,
}

/// A held stake moved from `previous` to its recorded successor.
public struct HeldStakePrincipalSet has copy, drop {
    stake_id: ID,
    previous: ID,
    principal: ID,
}

// === Init ===

fun init(ctx: &mut TxContext) {
    transfer::share_object(StakingRegistry { id: object::new(ctx) });
}

// === Scopes and delegates ===

/// Create and share the `TotalStake<T>` of `scope`. Anyone may call it, once
/// per coin and scope; normally the PTB that creates the OU. Aborts with
/// EScopeExists if it already exists.
public fun init_scope<T>(registry: &mut StakingRegistry, scope: ID): ID {
    let key = TotalStakeKey<T> { scope };
    assert!(!derived_object::exists(&registry.id, key), EScopeExists);
    let total = TotalStake<T> {
        id: derived_object::claim(&mut registry.id, key),
        scope,
        power: 0,
        history: vector[],
    };
    let total_id = object::id(&total);
    event::emit(ScopeInitialized {
        total_id,
        coin: type_name::with_defining_ids<T>(),
        scope,
    });
    transfer::share_object(total);
    total_id
}

/// Share a new `Delegate<T>` for `scope`, derived from the registry by the
/// scope and the caller's address, and give the caller its `DelegateCap`.
/// Aborts with EDelegateExists if the caller already has one for `T` there.
public fun register_delegate<T>(
    registry: &mut StakingRegistry,
    scope: ID,
    ctx: &mut TxContext,
): ID {
    let owner = ctx.sender();
    let key = DelegateKey<T> { scope, owner };
    assert!(!derived_object::exists(&registry.id, key), EDelegateExists);
    let delegate = Delegate<T> {
        id: derived_object::claim(&mut registry.id, key),
        scope,
        owner,
        power: 0,
        history: vector[],
    };
    let delegate_id = object::id(&delegate);
    let cap = DelegateCap { id: object::new(ctx), delegate: delegate_id };
    event::emit(DelegateRegistered {
        delegate_id,
        cap_id: object::id(&cap),
        coin: type_name::with_defining_ids<T>(),
        scope,
        owner,
    });
    transfer::share_object(delegate);
    transfer::transfer(cap, owner);
    delegate_id
}

// === Staking ===

/// Lock `coin` in a new `Stake` pointing at `delegate`, owned by the caller.
/// Adds its amount to the delegate's weight and to the scope's total.
/// Aborts unless the delegate and the total share a scope.
public fun stake<T>(
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    coin: Coin<T>,
    ctx: &mut TxContext,
): ID {
    let stake = new_stake(delegate, total, coin, ctx);
    let stake_id = object::id(&stake);
    transfer::transfer(stake, ctx.sender());
    stake_id
}

/// Top up an existing `Stake` with `coin`.
public fun add_stake<T>(
    stake: &mut Stake<T>,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    coin: Coin<T>,
    ctx: &TxContext,
) {
    assert!(stake.delegate == object::id(delegate), EWrongDelegate);
    assert!(delegate.scope == total.scope, EScopeMismatch);
    let amount = coin.value();
    assert!(amount > 0, EZeroAmount);
    let now = ctx.epoch();
    increase(&mut delegate.power, &mut delegate.history, amount, now);
    increase(&mut total.power, &mut total.history, amount, now);
    stake.balance.join(coin.into_balance());
    event::emit(StakeAdded {
        stake_id: object::id(stake),
        delegate_id: stake.delegate,
        amount,
        new_amount: stake.balance.value(),
    });
}

/// Move a stake's weight from `from` (its current delegate) to `to`, a
/// delegate of the same scope. The scope's total does not change.
///
/// Unlike every other change to a delegate's weight, this leaves no entry in
/// the `TotalStake` history: it does not take the `TotalStake`, and its
/// arguments cannot change in an upgrade (see the module doc).
public fun redelegate<T>(
    stake: &mut Stake<T>,
    from: &mut Delegate<T>,
    to: &mut Delegate<T>,
    ctx: &TxContext,
) {
    assert!(stake.delegate == object::id(from), EWrongDelegate);
    assert!(from.scope == to.scope, EScopeMismatch);
    let to_id = object::id(to);
    let amount = stake.balance.value();
    let now = ctx.epoch();
    decrease(&mut from.power, &mut from.history, amount, now);
    increase(&mut to.power, &mut to.history, amount, now);
    let from_id = stake.delegate;
    stake.delegate = to_id;
    event::emit(Redelegated {
        stake_id: object::id(stake),
        from_delegate_id: from_id,
        to_delegate_id: to_id,
        amount,
    });
}

/// Return the tokens and delete the `Stake`. Instant: no cooldown, no version
/// gate. Checks only that the stake's own `Delegate` and the `TotalStake` of
/// that delegate's scope were passed, and subtracts from both with
/// saturation, so it cannot abort on any state those objects can reach.
public fun unstake<T>(
    stake: Stake<T>,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    ctx: &mut TxContext,
): Coin<T> {
    assert!(stake.delegate == object::id(delegate), EWrongDelegate);
    assert!(delegate.scope == total.scope, EScopeMismatch);
    let Stake { id, balance, delegate: delegate_id } = stake;
    let amount = balance.value();
    let now = ctx.epoch();
    decrease(&mut delegate.power, &mut delegate.history, amount, now);
    decrease(&mut total.power, &mut total.history, amount, now);
    event::emit(Unstaked {
        stake_id: id.to_inner(),
        delegate_id,
        scope: delegate.scope,
        holder: ctx.sender(),
        amount,
    });
    id.delete();
    coin::from_balance(balance, ctx)
}

// === Held stakes and bound delegates ===
//
// The same positions as above, for objects (an OU's capability vault) rather
// than accounts. They read and write the same delegate and total power as
// `Stake` and `DelegateCap` do, through the same `increase` / `decrease`, so
// `power_at` and `total_at` cannot tell them apart. Nothing above changed to
// add them.

/// Share a new `Delegate<T>` for `scope` bound to the caller's witness `W`
/// and to `principal`, and return its ID. Aborts with EDelegateExists if `W`
/// already registered one for `principal` in `scope`.
public fun register_bound_delegate<T, W: drop>(
    _: W,
    registry: &mut StakingRegistry,
    scope: ID,
    principal: ID,
): ID {
    let delegate = new_bound_delegate<T, W>(registry, scope, principal);
    let delegate_id = object::id(&delegate);
    transfer::share_object(delegate);
    delegate_id
}

/// `register_bound_delegate` for `total`'s scope, then stake `coin` to the
/// new delegate before it is shared, all in one call: a delegate shared in a
/// transaction cannot be passed to a later command of that transaction.
/// Returns the delegate's ID and the stake, which is bound to `W` and
/// `principal` like the delegate.
public fun register_bound_delegate_with_stake<T, W: drop>(
    _: W,
    registry: &mut StakingRegistry,
    total: &mut TotalStake<T>,
    principal: ID,
    coin: Coin<T>,
    ctx: &mut TxContext,
): (ID, HeldStake<T>) {
    let mut delegate = new_bound_delegate<T, W>(registry, total.scope, principal);
    let stake = new_held_stake<T, W>(&mut delegate, total, principal, coin, ctx);
    let delegate_id = object::id(&delegate);
    transfer::share_object(delegate);
    (delegate_id, stake)
}

/// Let `voter` vote with bound `delegate` in place of whoever votes now.
/// Only `W`, the delegate's issuer, acting for its principal can call it;
/// pass the principal as `voter` to take the vote back. `total` is the
/// delegate's scope's total: its history gets an entry for this epoch, at an
/// unchanged power. Aborts with ENotBound, EWrongIssuer, ENotPrincipal or
/// EScopeMismatch.
public fun set_bound_voter<T, W: drop>(
    _: W,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    principal: ID,
    voter: ID,
    ctx: &TxContext,
) {
    assert!(delegate.scope == total.scope, EScopeMismatch);
    let delegate_id = object::id(delegate);
    let binding = binding_mut(delegate);
    assert!(binding.issuer == type_name::with_defining_ids<W>(), EWrongIssuer);
    assert!(binding.principal == principal, ENotPrincipal);
    let previous_voter = binding.voter;
    binding.voter = voter;
    mark_changed(total, ctx.epoch());
    event::emit(BoundVoterSet { delegate_id, principal, previous_voter, voter });
}

/// Lock `coin` in a new `HeldStake` pointing at `delegate`, returned to the
/// caller and bound to the caller's witness `W` and to `principal`. Adds its
/// amount to the delegate's weight and to the scope's total. Aborts unless
/// the delegate and the total share a scope.
public fun stake_held<T, W: drop>(
    _: W,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    principal: ID,
    coin: Coin<T>,
    ctx: &mut TxContext,
): HeldStake<T> {
    new_held_stake<T, W>(delegate, total, principal, coin, ctx)
}

/// `add_stake` for a `HeldStake`, by its issuer `W` acting for `principal`.
public fun add_stake_held<T, W: drop>(
    _: W,
    stake: &mut HeldStake<T>,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    principal: ID,
    coin: Coin<T>,
    ctx: &TxContext,
) {
    assert_holder<T, W>(stake, principal);
    assert!(stake.delegate == object::id(delegate), EWrongDelegate);
    assert!(delegate.scope == total.scope, EScopeMismatch);
    let amount = coin.value();
    assert!(amount > 0, EZeroAmount);
    let now = ctx.epoch();
    increase(&mut delegate.power, &mut delegate.history, amount, now);
    increase(&mut total.power, &mut total.history, amount, now);
    stake.balance.join(coin.into_balance());
    event::emit(StakeAdded {
        stake_id: object::id(stake),
        delegate_id: stake.delegate,
        amount,
        new_amount: stake.balance.value(),
    });
}

/// `redelegate` for a `HeldStake`, by its issuer `W` acting for `principal`:
/// move its weight from `from` (its current delegate) to `to`, a delegate of
/// the same scope. `total` is that scope's total: its power does not change,
/// and its history gets an entry for this epoch.
public fun redelegate_held<T, W: drop>(
    _: W,
    stake: &mut HeldStake<T>,
    from: &mut Delegate<T>,
    to: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    principal: ID,
    ctx: &TxContext,
) {
    assert_holder<T, W>(stake, principal);
    assert!(stake.delegate == object::id(from), EWrongDelegate);
    assert!(from.scope == to.scope, EScopeMismatch);
    assert!(from.scope == total.scope, EScopeMismatch);
    let to_id = object::id(to);
    let amount = stake.balance.value();
    let now = ctx.epoch();
    decrease(&mut from.power, &mut from.history, amount, now);
    increase(&mut to.power, &mut to.history, amount, now);
    mark_changed(total, now);
    let from_id = stake.delegate;
    stake.delegate = to_id;
    event::emit(Redelegated {
        stake_id: object::id(stake),
        from_delegate_id: from_id,
        to_delegate_id: to_id,
        amount,
    });
}

/// `unstake` for a `HeldStake`, by its issuer `W` acting for `principal`:
/// return its tokens and delete it. Instant, with the same saturating
/// subtraction as `unstake`, so for the stake's own issuer and principal it
/// cannot abort on any state its delegate and total can reach. For anyone
/// else it aborts with EWrongIssuer or ENotPrincipal: whoever else holds the
/// object cannot take its tokens.
public fun unstake_held<T, W: drop>(
    _: W,
    stake: HeldStake<T>,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    principal: ID,
    ctx: &mut TxContext,
): Coin<T> {
    assert_holder<T, W>(&stake, principal);
    assert!(stake.delegate == object::id(delegate), EWrongDelegate);
    assert!(delegate.scope == total.scope, EScopeMismatch);
    let HeldStake { id, balance, delegate: delegate_id, issuer: _, principal: _ } = stake;
    let amount = balance.value();
    let now = ctx.epoch();
    decrease(&mut delegate.power, &mut delegate.history, amount, now);
    decrease(&mut total.power, &mut total.history, amount, now);
    event::emit(Unstaked {
        stake_id: id.to_inner(),
        delegate_id,
        scope: delegate.scope,
        holder: id.to_address(),
        amount,
    });
    id.delete();
    coin::from_balance(balance, ctx)
}

/// Record that `successor` replaces `principal` for everything `W` issued
/// for it. Only `W`'s module can call it, and it decides when a principal
/// has a successor (for an OU, when it migrates). Set once: a second call
/// with the same successor does nothing, and one with another aborts with
/// ESuccessorSet.
public fun set_successor<W: drop>(
    _: W,
    registry: &mut StakingRegistry,
    principal: ID,
    successor: ID,
) {
    let issuer = type_name::with_defining_ids<W>();
    let key = SuccessorKey { issuer, principal };
    if (dynamic_field::exists_(&registry.id, key)) {
        assert!(
            *dynamic_field::borrow<SuccessorKey, ID>(&registry.id, key) == successor,
            ESuccessorSet,
        );
        return
    };
    dynamic_field::add(&mut registry.id, key, successor);
    event::emit(SuccessorSet { issuer, principal, successor });
}

/// Move `stake` from its principal to that principal's recorded successor.
/// Only its issuer `W` can call it. Aborts with EWrongIssuer, or with
/// ENoSuccessor if the principal has none.
public fun follow_successor<T, W: drop>(
    _: W,
    registry: &StakingRegistry,
    stake: &mut HeldStake<T>,
) {
    let issuer = type_name::with_defining_ids<W>();
    assert!(stake.issuer == issuer, EWrongIssuer);
    let key = SuccessorKey { issuer, principal: stake.principal };
    assert!(dynamic_field::exists_(&registry.id, key), ENoSuccessor);
    let previous = stake.principal;
    stake.principal = *dynamic_field::borrow<SuccessorKey, ID>(&registry.id, key);
    event::emit(HeldStakePrincipalSet {
        stake_id: object::id(stake),
        previous,
        principal: stake.principal,
    });
}

/// Lend a `DelegateCap` for bound `delegate`, for this transaction only, to
/// `W` (its issuer) acting for `voter` (its current voter): pass it to the
/// framework's staked entry points by reference, then give it back with the
/// loan to `return_delegate_cap`. It has `key` only and the loan has no
/// abilities, so neither can be kept, transferred or dropped. Aborts with
/// ENotBound, EWrongIssuer or ENotVoter.
public fun lend_delegate_cap<T, W: drop>(
    _: W,
    delegate: &Delegate<T>,
    voter: ID,
    ctx: &mut TxContext,
): (DelegateCap, DelegateCapLoan) {
    let binding = binding(delegate);
    assert!(binding.issuer == type_name::with_defining_ids<W>(), EWrongIssuer);
    assert!(binding.voter == voter, ENotVoter);
    let delegate_id = object::id(delegate);
    let cap = DelegateCap { id: object::new(ctx), delegate: delegate_id };
    let loan = DelegateCapLoan { delegate: delegate_id, lent_cap: object::id(&cap) };
    (cap, loan)
}

/// Destroy a lent `DelegateCap` and its loan. Aborts with ELoanMismatch for
/// any other `DelegateCap`, so no account's cap can be destroyed this way.
public fun return_delegate_cap(cap: DelegateCap, loan: DelegateCapLoan) {
    let DelegateCapLoan { delegate: _, lent_cap } = loan;
    assert!(object::id(&cap) == lent_cap, ELoanMismatch);
    let DelegateCap { id, delegate: _ } = cap;
    id.delete();
}

// === Weights ===

/// A delegate's weight for snapshot epoch `snapshot`: the lowest value at the
/// end of each epoch from `snapshot - MIN_STAKE_EPOCHS` to `snapshot - 1`.
/// Aborts when `snapshot` is in the future or more than `MAX_VOTING_EPOCHS`
/// old, so no caller can read a pruned history as if it were complete.
public fun power_at<T>(delegate: &Delegate<T>, snapshot: u64, ctx: &TxContext): u64 {
    assert_readable(snapshot, ctx.epoch());
    lowest_over_window(&delegate.history, snapshot)
}

/// The scope's total for snapshot epoch `snapshot`, read the same way as
/// `power_at`. It is at least the sum of every delegate's `power_at` for the
/// same snapshot.
public fun total_at<T>(total: &TotalStake<T>, snapshot: u64, ctx: &TxContext): u64 {
    assert_readable(snapshot, ctx.epoch());
    lowest_over_window(&total.history, snapshot)
}

// === Accessors ===

public fun min_stake_epochs(): u64 { MIN_STAKE_EPOCHS }

public fun max_voting_epochs(): u64 { MAX_VOTING_EPOCHS }

public fun delegate_scope<T>(self: &Delegate<T>): ID { self.scope }

public fun delegate_owner<T>(self: &Delegate<T>): address { self.owner }

/// Current (live) weight. Votes read `power_at`, never this.
public fun delegate_power<T>(self: &Delegate<T>): u64 { self.power }

public fun delegate_history_length<T>(self: &Delegate<T>): u64 { self.history.length() }

public fun total_scope<T>(self: &TotalStake<T>): ID { self.scope }

/// Current (live) total. Votes read `total_at`, never this.
public fun total_power<T>(self: &TotalStake<T>): u64 { self.power }

public fun total_history_length<T>(self: &TotalStake<T>): u64 { self.history.length() }

/// Whether the scope's history has an entry for `epoch`: stake came in or
/// went out, a held stake moved between delegates, or a bound delegate's
/// voter changed in it. False for an epoch the history has pruned, and for
/// one in which only `redelegate` ran (see the module doc).
public fun total_changed_in<T>(self: &TotalStake<T>, epoch: u64): bool {
    let mut i = self.history.length();
    while (i > 0) {
        i = i - 1;
        let at = self.history[i].epoch;
        if (at == epoch) return true;
        if (at < epoch) return false;
    };
    false
}

public fun cap_delegate(self: &DelegateCap): ID { self.delegate }

public fun stake_amount<T>(self: &Stake<T>): u64 { self.balance.value() }

public fun stake_delegate<T>(self: &Stake<T>): ID { self.delegate }

public fun held_stake_amount<T>(self: &HeldStake<T>): u64 { self.balance.value() }

public fun held_stake_delegate<T>(self: &HeldStake<T>): ID { self.delegate }

/// The witness type of the module that made the stake, with defining IDs.
public fun held_stake_issuer<T>(self: &HeldStake<T>): TypeName { self.issuer }

/// The ID the stake acts for.
public fun held_stake_principal<T>(self: &HeldStake<T>): ID { self.principal }

/// The successor `W` recorded for `principal`, if any.
public fun successor_of<W>(registry: &StakingRegistry, principal: ID): Option<ID> {
    let key = SuccessorKey { issuer: type_name::with_defining_ids<W>(), principal };
    if (dynamic_field::exists_(&registry.id, key)) {
        option::some(*dynamic_field::borrow<SuccessorKey, ID>(&registry.id, key))
    } else {
        option::none()
    }
}

/// The delegate a loan's cap was lent for.
public fun loan_delegate(self: &DelegateCapLoan): ID { self.delegate }

/// Whether `self` is a bound delegate (`register_bound_delegate*`).
public fun is_bound<T>(self: &Delegate<T>): bool {
    dynamic_field::exists_with_type<BindingKey, Binding>(&self.id, BindingKey {})
}

/// A bound delegate's issuer: its witness type, with defining IDs. Compare it
/// whole: a type such as `Option<W>` is a different issuer from `W`.
public fun bound_issuer<T>(self: &Delegate<T>): TypeName { binding(self).issuer }

/// The ID a bound delegate was registered for.
public fun bound_principal<T>(self: &Delegate<T>): ID { binding(self).principal }

/// The ID its issuer may lend a cap for now.
public fun bound_voter<T>(self: &Delegate<T>): ID { binding(self).voter }

/// The owner address of the delegate witness `W` registers for `principal`,
/// for `delegate_address` and `delegate_exists`.
public fun bound_owner<W>(principal: ID): address {
    bound_owner_of(&type_name::with_defining_ids<W>(), principal)
}

/// Whether a `TotalStake<T>` exists for `scope`.
public fun scope_exists<T>(registry: &StakingRegistry, scope: ID): bool {
    derived_object::exists(&registry.id, TotalStakeKey<T> { scope })
}

/// Whether `owner` has a `Delegate<T>` in `scope`.
public fun delegate_exists<T>(registry: &StakingRegistry, scope: ID, owner: address): bool {
    derived_object::exists(&registry.id, DelegateKey<T> { scope, owner })
}

/// The address of `owner`'s `Delegate<T>` in `scope` under the registry with
/// ID `registry_id`, whether or not it exists.
public fun delegate_address<T>(registry_id: ID, scope: ID, owner: address): address {
    derived_object::derive_address(registry_id, DelegateKey<T> { scope, owner })
}

/// The address of the `TotalStake<T>` of `scope` under the registry with ID
/// `registry_id`, whether or not it exists.
public fun total_stake_address<T>(registry_id: ID, scope: ID): address {
    derived_object::derive_address(registry_id, TotalStakeKey<T> { scope })
}

// === Internal ===

/// Create a `Stake` without transferring it. `stake` transfers it to the caller.
fun new_stake<T>(
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    coin: Coin<T>,
    ctx: &mut TxContext,
): Stake<T> {
    assert!(delegate.scope == total.scope, EScopeMismatch);
    let amount = coin.value();
    assert!(amount > 0, EZeroAmount);
    let now = ctx.epoch();
    increase(&mut delegate.power, &mut delegate.history, amount, now);
    increase(&mut total.power, &mut total.history, amount, now);
    let delegate_id = object::id(delegate);
    let stake = Stake { id: object::new(ctx), balance: coin.into_balance(), delegate: delegate_id };
    event::emit(Staked {
        stake_id: object::id(&stake),
        delegate_id,
        scope: delegate.scope,
        holder: ctx.sender(),
        amount,
    });
    stake
}

/// An unshared bound `Delegate<T>` for `scope`, witness `W` and `principal`,
/// with `principal` as its voter.
fun new_bound_delegate<T, W>(
    registry: &mut StakingRegistry,
    scope: ID,
    principal: ID,
): Delegate<T> {
    let issuer = type_name::with_defining_ids<W>();
    let owner = bound_owner_of(&issuer, principal);
    let key = DelegateKey<T> { scope, owner };
    assert!(!derived_object::exists(&registry.id, key), EDelegateExists);
    let mut delegate = Delegate<T> {
        id: derived_object::claim(&mut registry.id, key),
        scope,
        owner,
        power: 0,
        history: vector[],
    };
    dynamic_field::add(
        &mut delegate.id,
        BindingKey {},
        Binding { issuer, principal, voter: principal },
    );
    let delegate_id = object::id(&delegate);
    event::emit(DelegateRegistered {
        delegate_id,
        cap_id: object::id_from_address(@0x0),
        coin: type_name::with_defining_ids<T>(),
        scope,
        owner,
    });
    event::emit(BoundDelegateRegistered { delegate_id, issuer, principal });
    delegate
}

fun binding<T>(delegate: &Delegate<T>): &Binding {
    assert!(delegate.is_bound(), ENotBound);
    dynamic_field::borrow(&delegate.id, BindingKey {})
}

fun binding_mut<T>(delegate: &mut Delegate<T>): &mut Binding {
    assert!(delegate.is_bound(), ENotBound);
    dynamic_field::borrow_mut(&mut delegate.id, BindingKey {})
}

/// blake2b256 of the domain tag, `issuer`'s BCS and `principal`'s bytes.
fun bound_owner_of(issuer: &TypeName, principal: ID): address {
    let mut preimage = BOUND_OWNER_DOMAIN;
    preimage.append(bcs::to_bytes(issuer.as_string()));
    preimage.append(object::id_to_bytes(&principal));
    address::from_bytes(hash::blake2b256(&preimage))
}

/// Abort unless `W` is the stake's issuer and `principal` its principal.
fun assert_holder<T, W>(stake: &HeldStake<T>, principal: ID) {
    assert!(stake.issuer == type_name::with_defining_ids<W>(), EWrongIssuer);
    assert!(stake.principal == principal, ENotPrincipal);
}

/// `new_stake` for a `HeldStake`, bound to `W` and `principal`.
fun new_held_stake<T, W>(
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    principal: ID,
    coin: Coin<T>,
    ctx: &mut TxContext,
): HeldStake<T> {
    assert!(delegate.scope == total.scope, EScopeMismatch);
    let amount = coin.value();
    assert!(amount > 0, EZeroAmount);
    let now = ctx.epoch();
    increase(&mut delegate.power, &mut delegate.history, amount, now);
    increase(&mut total.power, &mut total.history, amount, now);
    let delegate_id = object::id(delegate);
    let issuer = type_name::with_defining_ids<W>();
    let stake = HeldStake {
        id: object::new(ctx),
        balance: coin.into_balance(),
        delegate: delegate_id,
        issuer,
        principal,
    };
    let stake_id = object::id(&stake);
    event::emit(Staked {
        stake_id,
        delegate_id,
        scope: delegate.scope,
        holder: object::id_to_address(&stake_id),
        amount,
    });
    event::emit(HeldStakeCreated { stake_id, issuer, principal });
    stake
}

fun increase(power: &mut u64, history: &mut vector<Checkpoint>, amount: u64, now: u64) {
    *power = *power + amount;
    record(history, *power, now);
}

fun decrease(power: &mut u64, history: &mut vector<Checkpoint>, amount: u64, now: u64) {
    *power = if (*power > amount) *power - amount else 0;
    record(history, *power, now);
}

/// Give `total`'s history an entry for epoch `now` at its current power: the
/// trace of a change in the scope that moved no stake in or out of it.
fun mark_changed<T>(total: &mut TotalStake<T>, now: u64) {
    record(&mut total.history, total.power, now);
}

/// Record `power` as the value after all changes in epoch `now`, then prune.
/// If the newest entry is for `now`, overwrite it; otherwise append. Entries
/// older than `now - MAX_VOTING_EPOCHS - MIN_STAKE_EPOCHS` are removed, except
/// the newest of them, which stays as the base value for later reads.
fun record(history: &mut vector<Checkpoint>, power: u64, now: u64) {
    let n = history.length();
    if (n > 0 && history[n - 1].epoch == now) {
        history[n - 1].power = power;
    } else {
        history.push_back(Checkpoint { epoch: now, power });
    };
    let window = MAX_VOTING_EPOCHS + MIN_STAKE_EPOCHS;
    if (now <= window) return;
    let cutoff = now - window;
    let mut old = 0;
    while (old < history.length() && history[old].epoch < cutoff) old = old + 1;
    // Keep the newest of the `old` entries; drop the ones before it.
    if (old > 1) {
        let mut kept = vector[];
        let mut i = old - 1;
        while (i < history.length()) {
            kept.push_back(history[i]);
            i = i + 1;
        };
        *history = kept;
    };
}

/// Value in force at the end of epoch `e`: the newest entry at or before `e`,
/// or zero if there is none.
fun value_at_end(history: &vector<Checkpoint>, e: u64): u64 {
    let mut i = history.length();
    while (i > 0) {
        i = i - 1;
        if (history[i].epoch <= e) return history[i].power;
    };
    0
}

/// Lowest end-of-epoch value over epochs `snapshot - MIN_STAKE_EPOCHS` to
/// `snapshot - 1`. Epochs before 0 hold zero, so a snapshot before epoch
/// `MIN_STAKE_EPOCHS` reads zero.
fun lowest_over_window(history: &vector<Checkpoint>, snapshot: u64): u64 {
    if (snapshot < MIN_STAKE_EPOCHS) return 0;
    let mut e = snapshot - MIN_STAKE_EPOCHS;
    let mut low = value_at_end(history, e);
    e = e + 1;
    while (e < snapshot) {
        let v = value_at_end(history, e);
        if (v < low) low = v;
        e = e + 1;
    };
    low
}

fun assert_readable(snapshot: u64, now: u64) {
    assert!(snapshot <= now, ESnapshotInFuture);
    assert!(now - snapshot <= MAX_VOTING_EPOCHS, ESnapshotTooOld);
}

// === Test helpers ===

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) { init(ctx) }

#[test_only]
/// `stake` without the transfer, for tests that keep stakes in a vector.
public fun stake_for_testing<T>(
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    coin: Coin<T>,
    ctx: &mut TxContext,
): Stake<T> {
    new_stake(delegate, total, coin, ctx)
}

#[test_only]
/// An unshared, underived `Delegate<T>`, for unit tests only.
public fun new_delegate_for_testing<T>(
    scope: ID,
    owner: address,
    ctx: &mut TxContext,
): Delegate<T> {
    Delegate { id: object::new(ctx), scope, owner, power: 0, history: vector[] }
}

#[test_only]
/// An unshared, underived `TotalStake<T>`, for unit tests only.
public fun new_total_for_testing<T>(scope: ID, ctx: &mut TxContext): TotalStake<T> {
    TotalStake { id: object::new(ctx), scope, power: 0, history: vector[] }
}

#[test_only]
public fun destroy_delegate_for_testing<T>(d: Delegate<T>) {
    let Delegate { id, .. } = d;
    id.delete();
}

#[test_only]
public fun destroy_total_for_testing<T>(t: TotalStake<T>) {
    let TotalStake { id, .. } = t;
    id.delete();
}
