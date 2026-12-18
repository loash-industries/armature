module armature_proposals::stake_to_delegate;

use std::internal::Permit;

/// Withdraw `amount` of `T` from the treasury and stake it to `delegate`,
/// an existing delegate in another OU's staking scope. The `HeldStake` goes
/// into this OU's capability vault.
public struct StakeToDelegate<phantom T> has drop, store {
    delegate: ID,
    amount: u64,
}

// === Constructor ===

public fun new<T>(delegate: ID, amount: u64): StakeToDelegate<T> {
    StakeToDelegate { delegate, amount }
}

// === Accessors ===

public fun delegate<T>(self: &StakeToDelegate<T>): ID { self.delegate }

public fun amount<T>(self: &StakeToDelegate<T>): u64 { self.amount }

// === Handler authority ===

/// `Permit<StakeToDelegate>` for this package's handler: the only way to spend
/// or close an `ExecutionTicket<StakeToDelegate>` (see `proposal::ticket_request`).
public(package) fun permit<T>(): Permit<StakeToDelegate<T>> { internal::permit() }
