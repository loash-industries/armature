module armature_proposals::assign_delegate_voter;

use std::internal::Permit;

/// Let OU `voter_ou` vote with bound delegate `delegate`, which this OU
/// registered with `JoinAsDelegate`, in place of whoever votes with it now.
/// Name this OU itself to take the vote back. The stake stays where it is;
/// only the right to vote moves, and only this OU can move it again.
public struct AssignDelegateVoter has drop, store {
    delegate: ID,
    voter_ou: ID,
}

// === Constructor ===

public fun new(delegate: ID, voter_ou: ID): AssignDelegateVoter {
    AssignDelegateVoter { delegate, voter_ou }
}

// === Accessors ===

public fun delegate(self: &AssignDelegateVoter): ID { self.delegate }

public fun voter_ou(self: &AssignDelegateVoter): ID { self.voter_ou }

// === Handler authority ===

/// `Permit<AssignDelegateVoter>` for this package's handler: the only way to
/// spend or close an `ExecutionTicket<AssignDelegateVoter>` (see
/// `proposal::ticket_request`).
public(package) fun permit(): Permit<AssignDelegateVoter> { internal::permit() }
