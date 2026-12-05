module armature::governance;

use std::type_name::{Self, TypeName};
use sui::table::{Self, Table};
use sui::vec_set;

// === Errors ===

const EEmptyBoard: u64 = 0;
const EDuplicateBoardMember: u64 = 1;
const ENotBoardMember: u64 = 2;
/// set_board called with nothing to add and nothing to remove.
const ENoBoardChange: u64 = 3;
/// A Board-only operation (roster read or write) on a Staked config.
const ENotBoardGovernance: u64 = 4;
/// A Staked-only operation on a Board config.
const ENotStakedGovernance: u64 = 5;
/// `min_quorum` of zero: a staked OU must name a minimum turnout in tokens.
const EZeroMinQuorum: u64 = 6;
/// `min_vote_power` of zero: a delegate with no weight could vote.
const EZeroMinVotePower: u64 = 7;
/// `min_propose_bps` of zero or above 10,000.
const EInvalidMinProposeBps: u64 = 8;
/// More than `MAX_EXECUTORS` designated executors, or a duplicate.
const EInvalidExecutors: u64 = 9;

// === Constants ===

/// Vote weight of each board member. Every Board vote path reads it from here.
const BOARD_MEMBER_VOTE_WEIGHT: u64 = 1;
/// Most designated executors a staked OU may list.
const MAX_EXECUTORS: u64 = 16;

/// The OU's governance model, fixed at creation.
///
/// **Board**: one member, one vote. The roster may be mutated by authorized
/// proposal handlers. It lives in a `Table`, not inline, so the OU root's size
/// does not grow with the board: Sui charges the non-refundable storage fee and
/// per-byte computation on the whole object on every write. The roster is
/// versioned. `roster_version` increments once per membership change (a single
/// add or remove, or a whole batch), and every member records the versions at
/// which they joined and left. A proposal stores the version current at its
/// creation instead of copying the roster, and eligibility to vote on it is
/// "was a member at that version" (see `was_member_at`). Members who leave
/// therefore keep their entry: deleting it would make proposals created while
/// they were a member unverifiable.
///
/// **Staked**: delegates of one Sui coin type vote with the weight staked to
/// them in `armature_staking`, fixed per proposal by an epoch snapshot (see
/// `staked_voting`). `scope` keys the OU's stakes, delegates and total in the
/// staking package: the OU's own ID at creation, or its predecessor's scope for
/// a SpawnOU successor with the same coin. The per-delegate checkpoint history
/// in `armature_staking` supplies each voter's weight at every past snapshot,
/// which the Board roster layout could not.
public enum GovernanceConfig has store {
    Board {
        members: Table<address, Member>,
        member_count: u64,
        roster_version: u64,
    },
    Staked {
        coin: TypeName,
        scope: ID,
        /// Tokens; votes cast must reach it (staking-only rule). At least 1.
        min_quorum: u64,
        /// Tokens; least weight that may propose or vote. At least 1.
        min_vote_power: u64,
        /// Least share of total stake (basis points) that may propose. 1..=10,000.
        min_propose_bps: u16,
        /// At most 16; may execute passed proposals, never vote or propose.
        executors: vector<address>,
    },
}

/// Membership history of one address. One tenure per stint on the board, in
/// order; only the last may be open. Kept after the address leaves.
public struct Member has drop, store {
    tenures: vector<Tenure>,
}

/// One stint on the board: a member from roster version `joined` until
/// version `left` (exclusive), or still a member if `left` is none.
public struct Tenure has copy, drop, store {
    joined: u64,
    left: Option<u64>,
}

/// Initialization payload for creating an OU with a specific governance model.
/// Consumed once during OU creation.
///
/// `InitStaked` has no scope field: `ou` sets the scope to the new OU's ID, and
/// only the SpawnOU handler passes a predecessor's scope on. No caller can
/// name an existing scope and adopt its delegates.
public enum GovernanceTypeInit has copy, drop, store {
    InitBoard { initial_members: vector<address> },
    InitStaked {
        coin: TypeName,
        min_quorum: u64,
        min_vote_power: u64,
        min_propose_bps: u16,
        executors: vector<address>,
    },
}

// === GovernanceTypeInit constructors ===

/// Create an InitBoard payload for OU creation.
public fun init_board(initial_members: vector<address>): GovernanceTypeInit {
    GovernanceTypeInit::InitBoard { initial_members }
}

/// Create an InitStaked payload for an OU governed by stakes of coin `T`.
/// Aborts if `min_quorum` or `min_vote_power` is zero, if `min_propose_bps` is
/// zero or above 10,000, or if `executors` has more than 16 entries or a
/// duplicate. `T` must be a coin people actually hold; this cannot check that.
public fun init_staked<T>(
    min_quorum: u64,
    min_vote_power: u64,
    min_propose_bps: u16,
    executors: vector<address>,
): GovernanceTypeInit {
    assert_staked_params(min_quorum, min_vote_power, min_propose_bps, &executors);
    GovernanceTypeInit::InitStaked {
        coin: type_name::with_defining_ids<T>(),
        min_quorum,
        min_vote_power,
        min_propose_bps,
        executors,
    }
}

/// The initial board members listed in an init payload; empty for InitStaked.
public fun init_members(self: &GovernanceTypeInit): vector<address> {
    match (self) {
        GovernanceTypeInit::InitBoard { initial_members } => *initial_members,
        GovernanceTypeInit::InitStaked { .. } => vector[],
    }
}

/// True for an InitStaked payload.
public fun init_is_staked(self: &GovernanceTypeInit): bool {
    match (self) {
        GovernanceTypeInit::InitBoard { .. } => false,
        GovernanceTypeInit::InitStaked { .. } => true,
    }
}

/// The coin an InitStaked payload names. Aborts ENotStakedGovernance on InitBoard.
public fun init_coin(self: &GovernanceTypeInit): TypeName {
    match (self) {
        GovernanceTypeInit::InitStaked { coin, .. } => *coin,
        GovernanceTypeInit::InitBoard { .. } => abort ENotStakedGovernance,
    }
}

// === GovernanceConfig constructors ===

/// Create a Board governance config from an InitBoard payload. Initial members
/// join at roster version 0.
public(package) fun new_board(init: &GovernanceTypeInit, ctx: &mut TxContext): GovernanceConfig {
    assert!(!init.init_is_staked(), ENotBoardGovernance);
    let initial_members = init.init_members();
    assert!(initial_members.length() > 0, EEmptyBoard);
    assert_no_duplicates(&initial_members);
    let mut members = table::new<address, Member>(ctx);
    initial_members.do!(|addr| join(&mut members, addr, 0));
    GovernanceConfig::Board {
        members,
        member_count: initial_members.length(),
        roster_version: 0,
    }
}

/// Create a Staked governance config from an InitStaked payload, keyed by
/// `scope`. Only `ou` calls it: with the new OU's ID, or with a staked
/// predecessor's scope for a SpawnOU successor.
public(package) fun new_staked(init: &GovernanceTypeInit, scope: ID): GovernanceConfig {
    match (init) {
        GovernanceTypeInit::InitStaked {
            coin,
            min_quorum,
            min_vote_power,
            min_propose_bps,
            executors,
        } => {
            assert_staked_params(*min_quorum, *min_vote_power, *min_propose_bps, executors);
            GovernanceConfig::Staked {
                coin: *coin,
                scope,
                min_quorum: *min_quorum,
                min_vote_power: *min_vote_power,
                min_propose_bps: *min_propose_bps,
                executors: *executors,
            }
        },
        GovernanceTypeInit::InitBoard { .. } => abort ENotStakedGovernance,
    }
}

/// Destroy the config. A Board roster's entries are dropped with the table and
/// their storage deposits are not returned: a Table cannot be enumerated.
public(package) fun destroy(self: GovernanceConfig) {
    match (self) {
        GovernanceConfig::Board { members, .. } => members.drop(),
        GovernanceConfig::Staked { .. } => {},
    }
}

// === Governance type ===

/// True for a Board config.
public fun is_board(self: &GovernanceConfig): bool {
    match (self) {
        GovernanceConfig::Board { .. } => true,
        GovernanceConfig::Staked { .. } => false,
    }
}

/// True for a Staked config.
public fun is_staked(self: &GovernanceConfig): bool { !self.is_board() }

/// Abort ENotBoardGovernance unless this is a Board config.
public fun assert_board(self: &GovernanceConfig) {
    assert!(self.is_board(), ENotBoardGovernance);
}

/// Abort ENotStakedGovernance unless this is a Staked config.
public fun assert_staked(self: &GovernanceConfig) {
    assert!(self.is_staked(), ENotStakedGovernance);
}

// === Staked accessors (abort ENotStakedGovernance on Board) ===

public fun staked_coin(self: &GovernanceConfig): TypeName {
    match (self) {
        GovernanceConfig::Staked { coin, .. } => *coin,
        GovernanceConfig::Board { .. } => abort ENotStakedGovernance,
    }
}

public fun staked_scope(self: &GovernanceConfig): ID {
    match (self) {
        GovernanceConfig::Staked { scope, .. } => *scope,
        GovernanceConfig::Board { .. } => abort ENotStakedGovernance,
    }
}

public fun min_quorum(self: &GovernanceConfig): u64 {
    match (self) {
        GovernanceConfig::Staked { min_quorum, .. } => *min_quorum,
        GovernanceConfig::Board { .. } => abort ENotStakedGovernance,
    }
}

public fun min_vote_power(self: &GovernanceConfig): u64 {
    match (self) {
        GovernanceConfig::Staked { min_vote_power, .. } => *min_vote_power,
        GovernanceConfig::Board { .. } => abort ENotStakedGovernance,
    }
}

public fun min_propose_bps(self: &GovernanceConfig): u16 {
    match (self) {
        GovernanceConfig::Staked { min_propose_bps, .. } => *min_propose_bps,
        GovernanceConfig::Board { .. } => abort ENotStakedGovernance,
    }
}

public fun executors(self: &GovernanceConfig): vector<address> {
    match (self) {
        GovernanceConfig::Staked { executors, .. } => *executors,
        GovernanceConfig::Board { .. } => abort ENotStakedGovernance,
    }
}

/// True if `addr` is one of a staked OU's designated executors; false on Board.
public fun is_executor(self: &GovernanceConfig, addr: address): bool {
    match (self) {
        GovernanceConfig::Staked { executors, .. } => executors.contains(&addr),
        GovernanceConfig::Board { .. } => false,
    }
}

public fun max_executors(): u64 { MAX_EXECUTORS }

/// Replace a staked OU's parameters (SetStakedParams). The coin and scope
/// never change. Same checks as `init_staked`.
public(package) fun set_staked_params(
    self: &mut GovernanceConfig,
    new_min_quorum: u64,
    new_min_vote_power: u64,
    new_min_propose_bps: u16,
    new_executors: vector<address>,
) {
    assert_staked_params(new_min_quorum, new_min_vote_power, new_min_propose_bps, &new_executors);
    match (self) {
        GovernanceConfig::Staked {
            min_quorum,
            min_vote_power,
            min_propose_bps,
            executors,
            ..,
        } => {
            *min_quorum = new_min_quorum;
            *min_vote_power = new_min_vote_power;
            *min_propose_bps = new_min_propose_bps;
            *executors = new_executors;
        },
        GovernanceConfig::Board { .. } => abort ENotStakedGovernance,
    }
}

fun assert_staked_params(
    min_quorum: u64,
    min_vote_power: u64,
    min_propose_bps: u16,
    executors: &vector<address>,
) {
    assert!(min_quorum > 0, EZeroMinQuorum);
    assert!(min_vote_power > 0, EZeroMinVotePower);
    assert!(min_propose_bps > 0 && min_propose_bps <= 10_000, EInvalidMinProposeBps);
    assert!(executors.length() <= MAX_EXECUTORS, EInvalidExecutors);
    let mut seen = vec_set::empty<address>();
    executors.do_ref!(|addr| {
        assert!(!seen.contains(addr), EInvalidExecutors);
        seen.insert(*addr);
    });
}

// === GovernanceConfig accessors ===

/// Returns true if addr is a current board member. False on a Staked config.
public fun is_board_member(self: &GovernanceConfig, addr: address): bool {
    match (self) {
        GovernanceConfig::Board { members, .. } => {
            if (!members.contains(addr)) return false;
            let tenures = &members[addr].tenures;
            tenures[tenures.length() - 1].left.is_none()
        },
        GovernanceConfig::Staked { .. } => false,
    }
}

/// Returns true if addr was a board member at roster version `version`. A
/// member who joined at `version` counts; one who left at `version` does not.
/// False on a Staked config.
public fun was_member_at(self: &GovernanceConfig, addr: address, version: u64): bool {
    match (self) {
        GovernanceConfig::Board { members, .. } => {
            if (!members.contains(addr)) return false;
            members[addr]
                .tenures
                .any!(|t| t.joined <= version && (t.left.is_none() || *t.left.borrow() > version))
        },
        GovernanceConfig::Staked { .. } => false,
    }
}

/// Number of current board members. Zero on a Staked config.
public fun member_count(self: &GovernanceConfig): u64 {
    match (self) {
        GovernanceConfig::Board { member_count, .. } => *member_count,
        GovernanceConfig::Staked { .. } => 0,
    }
}

/// Current roster version. Increments once per membership change.
/// Aborts ENotBoardGovernance on a Staked config.
public fun roster_version(self: &GovernanceConfig): u64 {
    match (self) {
        GovernanceConfig::Board { roster_version, .. } => *roster_version,
        GovernanceConfig::Staked { .. } => abort ENotBoardGovernance,
    }
}

/// Vote weight of every board member.
public fun member_vote_weight(): u64 { BOARD_MEMBER_VOTE_WEIGHT }

/// Assert that this is a Board config (ENotBoardGovernance) and addr is a
/// current board member (ENotBoardMember).
public(package) fun assert_board_member(self: &GovernanceConfig, addr: address) {
    self.assert_board();
    assert!(self.is_board_member(addr), ENotBoardMember);
}

/// Weight `addr` votes with. Aborts with ENotBoardMember if `addr` is not a
/// current board member.
public(package) fun board_vote_weight(self: &GovernanceConfig, addr: address): u64 {
    self.assert_board_member(addr);
    BOARD_MEMBER_VOTE_WEIGHT
}

/// Total vote weight of the current board.
public(package) fun board_vote_total_weight(self: &GovernanceConfig): u64 {
    self.member_count() * BOARD_MEMBER_VOTE_WEIGHT
}

/// Returns the voting weight of addr in this governance config. Aborts with
/// ENotBoardMember if addr is not a current board member.
public(package) fun proposer_weight(self: &GovernanceConfig, addr: address): u64 {
    self.board_vote_weight(addr)
}

// === GovernanceConfig mutators ===

/// Add `to_add` to and remove `to_remove` from the board as one roster change.
/// Aborts if both lists are empty, if an address appears twice across the two
/// lists, if an address to add is already a member, if an address to remove is
/// not a member, or if the board would be left empty. All checks run before
/// any mutation.
public(package) fun set_board(
    self: &mut GovernanceConfig,
    to_add: vector<address>,
    to_remove: vector<address>,
) {
    self.assert_board();
    assert!(!to_add.is_empty() || !to_remove.is_empty(), ENoBoardChange);
    let mut all = to_add;
    all.append(to_remove);
    assert_no_duplicates(&all);
    to_add.do_ref!(|addr| assert!(!self.is_board_member(*addr), EDuplicateBoardMember));
    to_remove.do_ref!(|addr| self.assert_board_member(*addr));
    assert!(self.member_count() + to_add.length() > to_remove.length(), EEmptyBoard);

    let (members, member_count, roster_version) = board_fields_mut(self);
    let version = *roster_version + 1;
    to_remove.do!(|addr| leave(members, addr, version));
    to_add.do!(|addr| join(members, addr, version));
    *member_count = *member_count + to_add.length() - to_remove.length();
    *roster_version = version;
}

/// Add a single member to the board. Aborts if already present.
public(package) fun add_board_member(self: &mut GovernanceConfig, member: address) {
    self.assert_board();
    assert!(!self.is_board_member(member), EDuplicateBoardMember);
    let (members, member_count, roster_version) = board_fields_mut(self);
    *roster_version = *roster_version + 1;
    join(members, member, *roster_version);
    *member_count = *member_count + 1;
}

/// Add multiple members to the board, skipping any address that is already
/// present. Aborts only on **internal duplicates** within `new_members`
/// (the same address listed twice in the input vector) — that case is
/// treated as proposer error, not benign overlap with current membership.
///
/// Returns (added, skipped): the addresses actually inserted and the
/// addresses that were already on the board, both in input order. The
/// caller is expected to surface `skipped` in its event so the on-chain
/// record reflects what actually happened, not just proposer intent.
/// The roster version advances once for the batch, and only if anything
/// was added.
public(package) fun add_board_members(
    self: &mut GovernanceConfig,
    new_members: vector<address>,
): (vector<address>, vector<address>) {
    self.assert_board();
    assert_no_duplicates(&new_members);
    let (skipped, added) = new_members.partition!(|addr| self.is_board_member(*addr));
    if (!added.is_empty()) {
        let (members, member_count, roster_version) = board_fields_mut(self);
        let version = *roster_version + 1;
        added.do_ref!(|addr| join(members, *addr, version));
        *member_count = *member_count + added.length();
        *roster_version = version;
    };
    (added, skipped)
}

/// Remove multiple members from the board atomically. Aborts if the input
/// contains duplicates, if any address is not on the board, or if removal
/// would leave the board empty. All checks run before any mutation.
public(package) fun remove_board_members(
    self: &mut GovernanceConfig,
    members_to_remove: vector<address>,
): vector<address> {
    assert_no_duplicates(&members_to_remove);
    members_to_remove.do_ref!(|addr| self.assert_board_member(*addr));
    assert!(self.member_count() > members_to_remove.length(), EEmptyBoard);

    let (members, member_count, roster_version) = board_fields_mut(self);
    let version = *roster_version + 1;
    members_to_remove.do_ref!(|addr| leave(members, *addr, version));
    *member_count = *member_count - members_to_remove.length();
    *roster_version = version;
    members_to_remove
}

/// Remove a single member from the board. Aborts if not present or if
/// removal would leave the board empty.
public(package) fun remove_board_member(self: &mut GovernanceConfig, member: address) {
    self.assert_board_member(member);
    assert!(self.member_count() > 1, EEmptyBoard);
    let (members, member_count, roster_version) = board_fields_mut(self);
    *roster_version = *roster_version + 1;
    leave(members, member, *roster_version);
    *member_count = *member_count - 1;
}

// === Internal ===

/// Mutable references to a Board config's fields. Aborts ENotBoardGovernance
/// on a Staked config.
fun board_fields_mut(
    self: &mut GovernanceConfig,
): (&mut Table<address, Member>, &mut u64, &mut u64) {
    match (self) {
        GovernanceConfig::Board { members, member_count, roster_version } => (
            members,
            member_count,
            roster_version,
        ),
        GovernanceConfig::Staked { .. } => abort ENotBoardGovernance,
    }
}

/// Open a tenure for `addr` at `version`. The caller has checked that `addr`
/// is not a current member.
fun join(members: &mut Table<address, Member>, addr: address, version: u64) {
    let tenure = Tenure { joined: version, left: option::none() };
    if (members.contains(addr)) {
        members[addr].tenures.push_back(tenure);
    } else {
        members.add(addr, Member { tenures: vector[tenure] });
    };
}

/// Close `addr`'s open tenure at `version`. The caller has checked that
/// `addr` is a current member.
fun leave(members: &mut Table<address, Member>, addr: address, version: u64) {
    let tenures = &mut members[addr].tenures;
    let last = tenures.length() - 1;
    tenures[last].left = option::some(version);
}

fun assert_no_duplicates(addrs: &vector<address>) {
    let mut seen = vec_set::empty<address>();
    addrs.do_ref!(|addr| {
        assert!(!seen.contains(addr), EDuplicateBoardMember);
        seen.insert(*addr);
    });
}
