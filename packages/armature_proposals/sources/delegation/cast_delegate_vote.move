module armature_proposals::cast_delegate_vote;

use std::internal::Permit;

/// Vote `approve` on proposal `proposal_id` of staked OU `target_ou`, with the
/// weight of bound delegate `delegate`, whose voter is this OU (its own, from
/// `JoinAsDelegate`, or one its principal assigned to it with
/// `AssignDelegateVoter`). Final, like every staked vote.
public struct CastDelegateVote has drop, store {
    delegate: ID,
    target_ou: ID,
    proposal_id: ID,
    approve: bool,
}

// === Constructor ===

public fun new(delegate: ID, target_ou: ID, proposal_id: ID, approve: bool): CastDelegateVote {
    CastDelegateVote { delegate, target_ou, proposal_id, approve }
}

// === Accessors ===

public fun delegate(self: &CastDelegateVote): ID { self.delegate }

public fun target_ou(self: &CastDelegateVote): ID { self.target_ou }

public fun proposal_id(self: &CastDelegateVote): ID { self.proposal_id }

public fun approve(self: &CastDelegateVote): bool { self.approve }

// === Handler authority ===

/// `Permit<CastDelegateVote>` for this package's handler: the only way to
/// spend or close an `ExecutionTicket<CastDelegateVote>` (see
/// `proposal::ticket_request`).
public(package) fun permit(): Permit<CastDelegateVote> { internal::permit() }
