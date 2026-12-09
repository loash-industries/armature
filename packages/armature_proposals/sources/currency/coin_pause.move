module armature_proposals::coin_pause;

use std::internal::{Self, Permit};

/// Turn on coin `T`'s global pause with the `DenyCapV2<T>` the OU holds
/// (adopted with `AdoptCap`): no address can use `Coin<T>` as a transaction input from
/// then on, and none can receive it from the next epoch
/// (`coin::deny_list_v2_enable_global_pause`). Aborts in the handler if the
/// cap was made without `allow_global_pause`.
///
/// Separate from `UnpauseCoin` so each can have its own approval rules: a
/// fast pause, a slower unpause.
public struct PauseCoin<phantom T> has drop, store {
    deny_cap_id: ID,
}

/// Turn coin `T`'s global pause off (`coin::deny_list_v2_disable_global_pause`).
/// Inputs work again at once; receiving resumes at the next epoch.
public struct UnpauseCoin<phantom T> has drop, store {
    deny_cap_id: ID,
}

// === Constructors ===

public fun new_pause<T>(deny_cap_id: ID): PauseCoin<T> {
    PauseCoin { deny_cap_id }
}

public fun new_unpause<T>(deny_cap_id: ID): UnpauseCoin<T> {
    UnpauseCoin { deny_cap_id }
}

// === Accessors ===

public fun pause_cap_id<T>(self: &PauseCoin<T>): ID { self.deny_cap_id }

public fun unpause_cap_id<T>(self: &UnpauseCoin<T>): ID { self.deny_cap_id }

// === Handler authority ===

/// `Permit<PauseCoin<T>>` for this package's handler: the only way to spend
/// or close an `ExecutionTicket<PauseCoin<T>>` (see `proposal::ticket_request`).
public(package) fun pause_permit<T>(): Permit<PauseCoin<T>> { internal::permit() }

/// `Permit<UnpauseCoin<T>>` for this package's handler.
public(package) fun unpause_permit<T>(): Permit<UnpauseCoin<T>> { internal::permit() }
