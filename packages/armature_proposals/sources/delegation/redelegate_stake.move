module armature_proposals::redelegate_stake;

use std::internal::Permit;

/// Point the `HeldStake<T>` with ID `stake_id` in this OU's capability vault
/// at `to_delegate`, a delegate in the same scope.
public struct RedelegateStake<phantom T> has drop, store {
    stake_id: ID,
    to_delegate: ID,
}

// === Constructor ===

public fun new<T>(stake_id: ID, to_delegate: ID): RedelegateStake<T> {
    RedelegateStake { stake_id, to_delegate }
}

// === Accessors ===

public fun stake_id<T>(self: &RedelegateStake<T>): ID { self.stake_id }

public fun to_delegate<T>(self: &RedelegateStake<T>): ID { self.to_delegate }

// === Handler authority ===

/// `Permit<RedelegateStake>` for this package's handler: the only way to spend
/// or close an `ExecutionTicket<RedelegateStake>` (see `proposal::ticket_request`).
public(package) fun permit<T>(): Permit<RedelegateStake<T>> { internal::permit() }
