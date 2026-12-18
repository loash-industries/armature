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
/// Weights for votes are read through `power_at` / `total_at`: the value at
/// the end of the epoch before the snapshot epoch (`MIN_STAKE_EPOCHS = 1`).
/// Stake added, moved or removed in the snapshot epoch or later never affects
/// that snapshot, so tokens borrowed within one transaction carry no weight
/// and a stake cannot vote twice by moving between delegates. Holding stake
/// across a single epoch change is enough to count; turnout, not stake age,
/// is the defence against rented votes.
module armature_staking::staking;

use std::type_name::{Self, TypeName};
use sui::balance::Balance;
use sui::coin::{Self, Coin};
use sui::derived_object;
use sui::event;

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

// === Constants ===

/// Epoch boundaries a stake must sit with the same delegate before it counts.
/// One: a past snapshot is needed so a stake cannot vote through two
/// delegates, and longer windows are sampled only at epoch ends, so they add
/// no real holding cost.
const MIN_STAKE_EPOCHS: u64 = 1;
/// Oldest snapshot (in epochs before the current one) a weight can be read for.
const MAX_VOTING_EPOCHS: u64 = 14;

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
/// scope's total exactly like a `Stake`.
public struct HeldStake<phantom T> has key, store {
    id: UID,
    balance: Balance<T>,
    delegate: ID,
}

/// The right to vote with one delegate's weight, in a form an object can
/// hold (`store`). Made only by `register_held_delegate*`, whose delegate's
/// owner (its derivation key) is this cap's own address, so no account can
/// hold that delegate's `DelegateCap`. Whoever holds this cap can vote with
/// the delegate through `lend_delegate_cap`; unlike `DelegateCap` it can
/// change hands, and stakers who delegate to it trust its holder.
public struct HeldDelegateCap has key, store {
    id: UID,
    delegate: ID,
}

/// Hot potato from `lend_delegate_cap`. `return_delegate_cap` consumes it
/// with the `DelegateCap` it lent, in the same transaction.
public struct DelegateCapLoan {
    held_cap: ID,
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

/// Emitted with `DelegateRegistered` when the delegate's voting right is a
/// `HeldDelegateCap`. Its `owner` there is the cap's address.
public struct HeldDelegateRegistered has copy, drop {
    delegate_id: ID,
    held_cap_id: ID,
}

/// Emitted with `Staked` when the position is a `HeldStake`. Its `holder`
/// there is the stake's own address, since no account owns it.
public struct HeldStakeCreated has copy, drop {
    stake_id: ID,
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

// === Held stakes and delegates ===
//
// The same positions as above, for objects (an OU's capability vault) rather
// than accounts. They read and write the same delegate and total power as
// `Stake` and `DelegateCap` do, through the same `increase` / `decrease`, so
// `power_at` and `total_at` cannot tell them apart. Nothing above changed to
// add them.

/// Share a new `Delegate<T>` for `scope` whose owner is the returned cap's
/// own address. The caller decides where the cap goes.
public fun register_held_delegate<T>(
    registry: &mut StakingRegistry,
    scope: ID,
    ctx: &mut TxContext,
): HeldDelegateCap {
    let (delegate, cap) = new_held_delegate<T>(registry, scope, ctx);
    transfer::share_object(delegate);
    cap
}

/// `register_held_delegate` for `total`'s scope, then stake `coin` to the
/// new delegate before it is shared, all in one call: a delegate shared in a
/// transaction cannot be passed to a later command of that transaction.
public fun register_held_delegate_with_stake<T>(
    registry: &mut StakingRegistry,
    total: &mut TotalStake<T>,
    coin: Coin<T>,
    ctx: &mut TxContext,
): (HeldDelegateCap, HeldStake<T>) {
    let (mut delegate, cap) = new_held_delegate<T>(registry, total.scope, ctx);
    let stake = new_held_stake(&mut delegate, total, coin, ctx);
    transfer::share_object(delegate);
    (cap, stake)
}

/// Lock `coin` in a new `HeldStake` pointing at `delegate`, returned to the
/// caller. Adds its amount to the delegate's weight and to the scope's total.
/// Aborts unless the delegate and the total share a scope.
public fun stake_held<T>(
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    coin: Coin<T>,
    ctx: &mut TxContext,
): HeldStake<T> {
    new_held_stake(delegate, total, coin, ctx)
}

/// `add_stake` for a `HeldStake`.
public fun add_stake_held<T>(
    stake: &mut HeldStake<T>,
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

/// `redelegate` for a `HeldStake`: move its weight from `from` (its current
/// delegate) to `to`, a delegate of the same scope.
public fun redelegate_held<T>(
    stake: &mut HeldStake<T>,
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

/// `unstake` for a `HeldStake`: return its tokens and delete it. Instant,
/// with the same checks and the same saturating subtraction as `unstake`, so
/// it cannot abort on any state its delegate and total can reach.
public fun unstake_held<T>(
    stake: HeldStake<T>,
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
    ctx: &mut TxContext,
): Coin<T> {
    assert!(stake.delegate == object::id(delegate), EWrongDelegate);
    assert!(delegate.scope == total.scope, EScopeMismatch);
    let HeldStake { id, balance, delegate: delegate_id } = stake;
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

/// Lend a `DelegateCap` for `held`'s delegate, for this transaction only:
/// pass it to the framework's staked entry points by reference, then give it
/// back with the loan to `return_delegate_cap`. It has `key` only and the
/// loan has no abilities, so neither can be kept, transferred or dropped.
public fun lend_delegate_cap(
    held: &HeldDelegateCap,
    ctx: &mut TxContext,
): (DelegateCap, DelegateCapLoan) {
    let cap = DelegateCap { id: object::new(ctx), delegate: held.delegate };
    let loan = DelegateCapLoan { held_cap: object::id(held), lent_cap: object::id(&cap) };
    (cap, loan)
}

/// Destroy a lent `DelegateCap` and its loan. Aborts with ELoanMismatch for
/// any other `DelegateCap`, so no account's cap can be destroyed this way.
public fun return_delegate_cap(cap: DelegateCap, loan: DelegateCapLoan) {
    let DelegateCapLoan { held_cap: _, lent_cap } = loan;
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

public fun cap_delegate(self: &DelegateCap): ID { self.delegate }

public fun stake_amount<T>(self: &Stake<T>): u64 { self.balance.value() }

public fun stake_delegate<T>(self: &Stake<T>): ID { self.delegate }

public fun held_stake_amount<T>(self: &HeldStake<T>): u64 { self.balance.value() }

public fun held_stake_delegate<T>(self: &HeldStake<T>): ID { self.delegate }

public fun held_cap_delegate(self: &HeldDelegateCap): ID { self.delegate }

/// The held cap a loan was taken against.
public fun loan_held_cap(self: &DelegateCapLoan): ID { self.held_cap }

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

/// An unshared `Delegate<T>` for `scope` and its `HeldDelegateCap`. The
/// delegate's owner is the cap's address, which is fresh, so no account and
/// no other cap can already hold that derivation key.
fun new_held_delegate<T>(
    registry: &mut StakingRegistry,
    scope: ID,
    ctx: &mut TxContext,
): (Delegate<T>, HeldDelegateCap) {
    let cap_uid = object::new(ctx);
    let owner = cap_uid.to_address();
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
    let cap = HeldDelegateCap { id: cap_uid, delegate: delegate_id };
    let held_cap_id = object::id(&cap);
    event::emit(DelegateRegistered {
        delegate_id,
        cap_id: held_cap_id,
        coin: type_name::with_defining_ids<T>(),
        scope,
        owner,
    });
    event::emit(HeldDelegateRegistered { delegate_id, held_cap_id });
    (delegate, cap)
}

/// `new_stake` for a `HeldStake`.
fun new_held_stake<T>(
    delegate: &mut Delegate<T>,
    total: &mut TotalStake<T>,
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
    let stake = HeldStake {
        id: object::new(ctx),
        balance: coin.into_balance(),
        delegate: delegate_id,
    };
    let stake_id = object::id(&stake);
    event::emit(Staked {
        stake_id,
        delegate_id,
        scope: delegate.scope,
        holder: object::id_to_address(&stake_id),
        amount,
    });
    event::emit(HeldStakeCreated { stake_id });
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
