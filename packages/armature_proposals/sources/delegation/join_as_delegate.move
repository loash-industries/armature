module armature_proposals::join_as_delegate;

use std::internal::Permit;

/// Withdraw `amount` of `T` from the treasury and make this OU a delegate in
/// staking scope `scope` (another OU's), with that amount staked to itself.
/// The delegate is bound to this OU (`staking::register_bound_delegate`):
/// there is no cap, and only this OU's governance votes with it, or hands
/// the vote to another OU with `AssignDelegateVoter`. The `HeldStake` goes
/// into this OU's capability vault.
public struct JoinAsDelegate<phantom T> has drop, store {
    scope: ID,
    amount: u64,
}

// === Constructor ===

public fun new<T>(scope: ID, amount: u64): JoinAsDelegate<T> {
    JoinAsDelegate { scope, amount }
}

// === Accessors ===

public fun scope<T>(self: &JoinAsDelegate<T>): ID { self.scope }

public fun amount<T>(self: &JoinAsDelegate<T>): u64 { self.amount }

// === Handler authority ===

/// `Permit<JoinAsDelegate>` for this package's handler: the only way to spend
/// or close an `ExecutionTicket<JoinAsDelegate>` (see `proposal::ticket_request`).
public(package) fun permit<T>(): Permit<JoinAsDelegate<T>> { internal::permit() }
