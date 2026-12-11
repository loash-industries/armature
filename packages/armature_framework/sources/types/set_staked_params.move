module armature::set_staked_params;

use std::internal::{Self, Permit};

/// Replace a staked OU's minimum quorum, minimum vote power, minimum propose
/// share and designated executors. The coin and the scope never change.
///
/// Holds TYPE_ADMIN and follows the staked type-admin rule (quorum at least
/// `ou::staked_admin_turnout_bps`, threshold at least 80%, execution delay at
/// least 2 days, no early pass). Open proposals keep the minimum quorum and
/// minimum vote power they were created with; a propose-share change applies to
/// the next submission and an executor change applies at once.
public struct SetStakedParams has drop, store {
    min_quorum: u64,
    min_vote_power: u64,
    min_propose_bps: u16,
    executors: vector<address>,
}

// === Constructor ===

public fun new(
    min_quorum: u64,
    min_vote_power: u64,
    min_propose_bps: u16,
    executors: vector<address>,
): SetStakedParams {
    SetStakedParams { min_quorum, min_vote_power, min_propose_bps, executors }
}

// === Accessors ===

public fun min_quorum(self: &SetStakedParams): u64 { self.min_quorum }

public fun min_vote_power(self: &SetStakedParams): u64 { self.min_vote_power }

public fun min_propose_bps(self: &SetStakedParams): u16 { self.min_propose_bps }

public fun executors(self: &SetStakedParams): vector<address> { self.executors }

// === Handler authority ===

/// `Permit<SetStakedParams>` for this package's handler: the only way to spend
/// or close an `ExecutionTicket<SetStakedParams>` (see `proposal::ticket_request`).
public(package) fun permit(): Permit<SetStakedParams> { internal::permit() }
