module armature_proposals::unstake_to_treasury;

use std::internal::Permit;

/// Take the `HeldStake<T>` with ID `stake_id` out of this OU's capability
/// vault, unstake it, and deposit every token into this OU's treasury.
public struct UnstakeToTreasury<phantom T> has drop, store {
    stake_id: ID,
}

// === Constructor ===

public fun new<T>(stake_id: ID): UnstakeToTreasury<T> {
    UnstakeToTreasury { stake_id }
}

// === Accessors ===

public fun stake_id<T>(self: &UnstakeToTreasury<T>): ID { self.stake_id }

// === Handler authority ===

/// `Permit<UnstakeToTreasury>` for this package's handler: the only way to
/// spend or close an `ExecutionTicket<UnstakeToTreasury>` (see
/// `proposal::ticket_request`).
public(package) fun permit<T>(): Permit<UnstakeToTreasury<T>> { internal::permit() }
