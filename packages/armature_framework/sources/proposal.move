module armature::proposal;

use armature::governance::{Self, GovernanceConfig};
use armature::permissions;
use armature::utils;
use armature::version;
use std::internal::Permit;
use std::string::String;
use std::type_name::TypeName;
use sui::clock::Clock;
use sui::dynamic_field as df;
use sui::event;
use sui::vec_map::{Self, VecMap};

// === Errors ===

const EInvalidQuorum: u64 = 0;
const EInvalidApprovalThreshold: u64 = 1;
const EInvalidExpiryMs: u64 = 2;
const ENotActive: u64 = 3;
const ENotPassed: u64 = 4;
const EAlreadyVoted: u64 = 5;
const ENotInSnapshot: u64 = 6;
const ENotEligible: u64 = 7;
const EDelayNotElapsed: u64 = 8;
const ECooldownActive: u64 = 9;
const ENotExpired: u64 = 10;
#[allow(unused_const)]
const ETypeNotEnabled: u64 = 11;
const EExecutionPaused: u64 = 12;
const EOUNotActive: u64 = 15;
const ECapOUMismatch: u64 = 16;
/// ticket_yes_weight or ticket_total_snapshot_weight called on a non-vote-path ticket.
const ENotStandaloneTicket: u64 = 17;
/// execute called on a Passed proposal after its execution window closed.
const EExecutionWindowClosed: u64 = 19;
/// vote called on an Active proposal after its voting period (expiry_ms) ended.
const EVotingClosed: u64 = 20;
/// The request's type does not hold the permission bits a mutator requires
/// (see armature::permissions), and the request is not privileged.
const EPermissionDenied: u64 = 21;
/// The request's type may borrow from the vault (VAULT_BORROW) but the cap
/// type is not in its `borrow_scope`, and the request is not privileged.
const EBorrowScopeDenied: u64 = 22;
/// A Board vote path used on a staked proposal, or a staked path on a Board one.
const EWrongSnapshotKind: u64 = 23;
/// A staked vote after `snapshot + MAX_VOTING_EPOCHS` epochs. Through
/// `staked_voting::vote` the weight read aborts first, with
/// `armature_staking::staking::ESnapshotTooOld` at the same limit.
const EVotingEpochsExceeded: u64 = 24;
/// A staked vote with less weight than the proposal's `min_vote_power`.
const EBelowMinVotePower: u64 = 25;
/// `finalize` before the voting deadline.
const EVotingNotEnded: u64 = 26;
/// `finalize` on a proposal whose tally does not pass.
const ENotPassing: u64 = 27;
/// `reclaim_receipt` before the voting deadline.
const EReceiptLocked: u64 = 28;
/// `reclaim_receipt` for a delegate with no receipt on this proposal.
const ENoReceipt: u64 = 29;
/// The cap type is in the request's `borrow_scope`, but its `borrow_ids` is
/// non-empty and does not name this cap, and the request is not privileged.
const EBorrowIdDenied: u64 = 30;
/// `with_borrow_ids` given more than MAX_BORROW_IDS IDs.
const ETooManyBorrowIds: u64 = 31;
/// `with_borrow_ids` given the same ID twice.
const EDuplicateBorrowId: u64 = 32;

// === Constants ===

/// Most capability IDs one type's `borrow_ids` may name. Every borrow scans
/// the list and every request copies it, so it stays short.
const MAX_BORROW_IDS: u64 = 32;

const MIN_EXPIRY_MS: u64 = 3_600_000; // 1 hour
/// Epochs after its snapshot that a staked proposal still takes votes. Must
/// equal `armature_staking::staking::max_voting_epochs()`, which also stops
/// weight reads past it.
const MAX_VOTING_EPOCHS: u64 = 14;

// === Structs ===

/// Per-proposal-type configuration. Copied into each Proposal at creation time.
public struct ProposalConfig has copy, drop, store {
    quorum: u16,
    approval_threshold: u16,
    propose_threshold: u64,
    /// How long voting stays open, and how long a passed proposal stays
    /// executable once its execution delay has elapsed.
    expiry_ms: u64,
    execution_delay_ms: u64,
    cooldown_ms: u64,
    /// Whether this type may appear as a step in a composite proposal.
    /// Deny-by-default: false for all types unless explicitly set to true via
    /// UpdateProposalConfig. Floor-gated and governance-sensitive types stay false.
    composable_allowed: bool,
    /// Bits from `armature::permissions` naming the OU-wide mutations a
    /// request of this type may perform. Deny-by-default: 0 unless set via
    /// `with_permissions`.
    permissions: u64,
    /// The capability types (`std::type_name::with_defining_ids`) a request of
    /// this type may borrow or loan from the CapabilityVault. VAULT_BORROW
    /// says the type may borrow; this says which caps. Deny-by-default: empty
    /// unless set via `with_borrow_scope`, and an empty scope borrows nothing.
    /// Scopes a bit to a resource so, for example, a type minting one coin
    /// cannot reach the UpgradeCap or a SubOUControl in the same vault.
    borrow_scope: vector<TypeName>,
    /// Staked OUs only: whether a proposal of this type passes as soon as no
    /// remaining vote could change the outcome (see `record_staked_vote`).
    /// Off by default; no effect on Board OUs, which already pass on reaching
    /// quorum.
    early_pass: bool,
    /// The capability object IDs a request of this type may borrow or loan,
    /// checked in addition to `borrow_scope`, never instead of it. Empty
    /// means no ID restriction: any cap whose type is in `borrow_scope`.
    /// Non-empty pins the type to these instances, for example one
    /// SubOUControl among several, which a type scope cannot tell apart.
    borrow_ids: vector<ID>,
}

/// The powers a request carries from its type's slot: permission bits,
/// borrow scope and borrow IDs (see ProposalConfig). The mint functions take
/// one Grant so a new grant field is added in one place.
public struct Grant has copy, drop {
    permissions: u64,
    borrow_scope: vector<TypeName>,
    borrow_ids: vector<ID>,
}

/// What fixes a proposal's voters and their weights. `total_snapshot_weight`
/// stays a field of `Proposal` and means the same for both: all weight that
/// can vote on the proposal.
public enum Snapshot has copy, drop, store {
    /// Board: the members at this roster version.
    Roster { version: u64 },
    /// Staked: delegates' lowest weights over the stake-age window before
    /// `epoch`. `min_quorum` and `min_vote_power` are copied from the OU at
    /// submission, so a later SetStakedParams change moves neither for an open vote.
    Epoch {
        epoch: u64,
        min_quorum: u64,
        min_vote_power: u64,
    },
}

/// Dynamic field on a staked Proposal, keyed by the voting Delegate's ID.
public struct VoteReceiptKey has copy, drop, store { delegate: ID }

/// A delegate's vote on a staked proposal: stops double voting.
public struct VoteReceipt has drop, store { approve: bool, weight: u64 }

/// Status of a live proposal. Active -> Passed is the only transition.
/// Execution and expiry delete the proposal, so neither is a stored status;
/// ProposalExecuted and ProposalExpired record them.
public enum ProposalStatus has copy, drop, store {
    Active,
    Passed,
}

/// Hot-potato authorization token emitted by execute().
/// Must be consumed by the proposal type's handler in the same PTB.
/// P is phantom — it exists only as a type tag to bind the request
/// to the correct handler at the type level.
///
/// `permissions` are the bits P's slot on the OU held when the request was
/// minted; every mint path reads the slot. Mutators check them with
/// `assert_permitted`, so a request authorizes only what its type was granted.
///
/// `privileged` is true only for requests minted by a parent OU's controller
/// override (controller::privileged_submit). A privileged request passes
/// every permission check on its target SubOU, whatever bits it carries.
public struct ExecutionRequest<phantom P> {
    ou_id: ID,
    proposal_id: ID,
    permissions: u64,
    /// P's slot `borrow_scope` when the request was minted (see ProposalConfig).
    borrow_scope: vector<TypeName>,
    /// P's slot `borrow_ids` when the request was minted (see ProposalConfig).
    borrow_ids: vector<ID>,
    privileged: bool,
    /// Version floor (see `version`) of the object that minted it. Every
    /// consumer checks it, so retired code can't finish work begun on it.
    min_version: u64,
}

/// Capability that authorizes producing an `ExecutionRequest<P>` for a
/// specific OU without going through a vote. The cap is the on-chain
/// opt-in for bypass execution: an OU that passes `EnableBypassType<P>`
/// receives one of these in its `CapabilityVault`. Extension packages
/// that wrap an external authorization condition (Character ownership,
/// token balance, attestation, oracle assertion, etc.) borrow the cap
/// and pass it to `external_execution::ticket_from_cap`.
///
/// Scoped per (OU, proposal type): a cap for tribe Alpha's AutojoinOU
/// cannot mint a request for tribe Beta, nor for any other proposal type.
/// Construction is framework-internal; outside code cannot fabricate one.
public struct ExternalExecutionCap<phantom P> has key, store {
    id: UID,
    ou_id: ID,
}

/// Hot potato — no abilities. Created only by the three framework mint functions.
/// Carries the owned payload and a package-private closeout tag recording
/// which path minted the ticket (and, on the vote path, its vote weights).
/// Only `P`'s handler can close it, via `discharge()` with a `Permit<P>`.
public struct ExecutionTicket<P> {
    request: ExecutionRequest<P>,
    payload: P,
    closeout: Closeout,
}

/// Package-private: external code cannot construct or hold a Closeout value.
/// `Standalone` captures vote-weight data for approval-floor checks.
public enum Closeout has drop {
    Standalone {
        yes_weight: u64,
        total_snapshot_weight: u64,
    },
    Composite,
    External,
}

/// A shared proposal object. Generic over the payload type P.
/// Created by proposal::create and voted on. Execution (execute) and expiry
/// (delete_expired_proposal) delete it and return its storage deposit.
public struct Proposal<P: store> has key {
    id: UID,
    ou_id: ID,
    type_key: std::ascii::String,
    proposer: address,
    metadata_ipfs: Option<String>,
    payload: P,
    /// Board: the roster version at creation (governance::was_member_at; the
    /// roster itself is not copied). Staked: the snapshot epoch and the OU's
    /// minimums at submission.
    snapshot: Snapshot,
    total_snapshot_weight: u64,
    /// Board votes. Stays empty on a staked proposal, whose votes are
    /// `VoteReceipt` dynamic fields so the object does not grow with turnout.
    votes_cast: VecMap<address, bool>,
    yes_weight: u64,
    no_weight: u64,
    config: ProposalConfig,
    created_at_ms: u64,
    passed_at_ms: Option<u64>,
    status: ProposalStatus,
    /// Version floor (see `version`): the OU's floor at submit.
    min_version: u64,
    /// `min_version` as the creating release set it. Never raised. Below
    /// `MIN_SUPPORTED` means a retired release created the proposal, so its
    /// votes and tally were counted by retired code: current code will not
    /// vote on, finalize or execute it (`check_minted_floor`).
    minted_floor: u64,
}

// === Events ===

public struct ProposalCreated has copy, drop {
    proposal_id: ID,
    ou_id: ID,
    type_key: std::ascii::String,
    proposer: address,
    metadata_ipfs: Option<String>,
}

/// Records the full BCS-serialised payload at proposal creation time.
/// Payload remains queryable via this event after the proposal is deleted.
/// Emitted for both vote-path and external-path proposals.
public struct ProposalPayloadCreated has copy, drop {
    proposal_id: ID,
    ou_id: ID,
    payload_bcs: vector<u8>,
}

public struct VoteCast has copy, drop {
    proposal_id: ID,
    ou_id: ID,
    voter: address,
    approve: bool,
    weight: u64,
}

public struct ProposalPassed has copy, drop {
    proposal_id: ID,
    ou_id: ID,
    yes_weight: u64,
    no_weight: u64,
}

public struct ProposalExecuted has copy, drop {
    proposal_id: ID,
    ou_id: ID,
    executor: address,
}

public struct ProposalExpired has copy, drop {
    proposal_id: ID,
    ou_id: ID,
}

/// Emitted with `VoteCast` on a staked vote: the voting Delegate, which
/// `VoteCast.voter` (the cap holder) does not name.
public struct StakedVoteCast has copy, drop {
    proposal_id: ID,
    ou_id: ID,
    delegate_id: ID,
    voter: address,
    approve: bool,
    weight: u64,
}

/// Emitted when a staked proposal passes before its deadline (early pass).
public struct ProposalPassedEarly has copy, drop {
    proposal_id: ID,
    ou_id: ID,
}

/// Emitted when a delegate reclaims its vote receipt's storage deposit.
public struct VoteReceiptReclaimed has copy, drop {
    proposal_id: ID,
    delegate_id: ID,
}

// === ProposalConfig ===

/// Create and validate a new ProposalConfig.
/// Aborts if quorum not in [1, 10000], approval_threshold not in [5000, 10000],
/// or expiry_ms < 1 hour.
///
/// There is no upper bound on expiry_ms or execution_delay_ms: deadlines
/// saturate at u64::MAX, so an enormous value means "never expires". A Passed
/// proposal under such a config can then only leave the chain by being
/// executed; delete_expired_proposal never opens for it. Accepted by design.
public fun new_config(
    quorum: u16,
    approval_threshold: u16,
    propose_threshold: u64,
    expiry_ms: u64,
    execution_delay_ms: u64,
    cooldown_ms: u64,
): ProposalConfig {
    assert!(quorum >= 1 && quorum <= 10_000, EInvalidQuorum);
    assert!(approval_threshold >= 5_000 && approval_threshold <= 10_000, EInvalidApprovalThreshold);
    assert!(expiry_ms >= MIN_EXPIRY_MS, EInvalidExpiryMs);
    ProposalConfig {
        quorum,
        approval_threshold,
        propose_threshold,
        expiry_ms,
        execution_delay_ms,
        cooldown_ms,
        composable_allowed: false,
        permissions: 0,
        borrow_scope: vector[],
        early_pass: false,
        borrow_ids: vector[],
    }
}

public fun quorum(self: &ProposalConfig): u16 { self.quorum }

public fun approval_threshold(self: &ProposalConfig): u16 { self.approval_threshold }

public fun propose_threshold(self: &ProposalConfig): u64 { self.propose_threshold }

public fun expiry_ms(self: &ProposalConfig): u64 { self.expiry_ms }

public fun execution_delay_ms(self: &ProposalConfig): u64 { self.execution_delay_ms }

public fun cooldown_ms(self: &ProposalConfig): u64 { self.cooldown_ms }

public fun composable_allowed(self: &ProposalConfig): bool { self.composable_allowed }

/// Return a copy of this config with `composable_allowed` set to `allowed`.
/// Used by governance (UpdateProposalConfig) to open a type for composite proposals.
public fun with_composable_allowed(mut self: ProposalConfig, allowed: bool): ProposalConfig {
    self.composable_allowed = allowed;
    self
}

public fun permissions(self: &ProposalConfig): u64 { self.permissions }

/// Whether this config holds every bit of `bits` (see armature::permissions).
public fun has_permission(self: &ProposalConfig, bits: u64): bool {
    permissions::contains(self.permissions, bits)
}

/// Return a copy of this config with its permissions replaced by `bits`.
/// Aborts with permissions::EUnknownPermission if `bits` sets an undefined bit.
/// Building a config grants nothing: the OU checks who may write one with
/// bits, and at what approval floor, when the config is stored.
public fun with_permissions(mut self: ProposalConfig, bits: u64): ProposalConfig {
    permissions::assert_valid(bits);
    self.permissions = bits;
    self
}

/// Whether proposals of this type may pass early on a staked OU.
public fun early_pass(self: &ProposalConfig): bool { self.early_pass }

/// Return a copy of this config with `early_pass` set. Building a config grants
/// nothing: the OU checks where it may be stored (never on a staked
/// type-admin type).
public fun with_early_pass(mut self: ProposalConfig, allowed: bool): ProposalConfig {
    self.early_pass = allowed;
    self
}

/// The capability types a request of this type may borrow or loan.
public fun borrow_scope(self: &ProposalConfig): vector<TypeName> { self.borrow_scope }

/// Whether `cap` is in this config's borrow scope.
public fun may_borrow(self: &ProposalConfig, cap: &TypeName): bool {
    self.borrow_scope.contains(cap)
}

/// Return a copy of this config with its borrow scope replaced by `scope`.
/// Like `with_permissions`, building a config grants nothing: the OU checks
/// who may write one when it is stored, under the same rules as bits.
public fun with_borrow_scope(mut self: ProposalConfig, scope: vector<TypeName>): ProposalConfig {
    self.borrow_scope = scope;
    self
}

/// The capability IDs a request of this type may borrow or loan; empty
/// means any cap whose type is in `borrow_scope`.
public fun borrow_ids(self: &ProposalConfig): vector<ID> { self.borrow_ids }

/// Whether `ids` lets a request reach the cap `cap_id`: it is empty (no ID
/// restriction) or names `cap_id`.
public fun ids_allow(ids: &vector<ID>, cap_id: ID): bool {
    ids.is_empty() || ids.contains(&cap_id)
}

/// Return a copy of this config with its borrow IDs replaced by `ids`.
/// Aborts with ETooManyBorrowIds past MAX_BORROW_IDS and with
/// EDuplicateBorrowId if an ID repeats. Building a config grants nothing: the
/// OU checks who may write one when it is stored, and treats any change to
/// the set of IDs like a borrow-scope change.
public fun with_borrow_ids(mut self: ProposalConfig, ids: vector<ID>): ProposalConfig {
    assert_valid_borrow_ids(&ids);
    self.borrow_ids = ids;
    self
}

/// Abort unless `ids` is a valid borrow-ID set: at most MAX_BORROW_IDS
/// (ETooManyBorrowIds) and no ID twice (EDuplicateBorrowId). Everything that
/// builds a list of borrow IDs runs this (`with_borrow_ids` here and on the
/// UpdateProposalConfig payload), so a bad list fails when it is built, not
/// when a passed proposal executes.
public(package) fun assert_valid_borrow_ids(ids: &vector<ID>) {
    let n = ids.length();
    assert!(n <= MAX_BORROW_IDS, ETooManyBorrowIds);
    let mut i = 0;
    while (i < n) {
        let mut j = i + 1;
        while (j < n) {
            assert!(ids[i] != ids[j], EDuplicateBorrowId);
            j = j + 1;
        };
        i = i + 1;
    };
}

public fun max_borrow_ids(): u64 { MAX_BORROW_IDS }

/// Whether `a` and `b` name the same set of IDs, in any order.
public fun same_borrow_ids(a: &vector<ID>, b: &vector<ID>): bool {
    a.all!(|id| b.contains(id)) && b.all!(|id| a.contains(id))
}

/// This config's grant: the powers a request of its type carries.
public(package) fun grant(self: &ProposalConfig): Grant {
    Grant {
        permissions: self.permissions,
        borrow_scope: self.borrow_scope,
        borrow_ids: self.borrow_ids,
    }
}

/// The empty grant: no bits, no scope, no IDs (a controller override, whose
/// type may have no slot).
public(package) fun no_grant(): Grant {
    Grant { permissions: 0, borrow_scope: vector[], borrow_ids: vector[] }
}

/// Whether a proposal with these weights passes: votes cast meet `quorum` of
/// the snapshot weight, and YES votes meet `approval_threshold` of votes cast.
public(package) fun passes(
    self: &ProposalConfig,
    yes_weight: u64,
    no_weight: u64,
    total_snapshot_weight: u64,
): bool {
    let total_voted = yes_weight + no_weight;
    total_voted > 0
        && utils::gte_bps(total_voted, total_snapshot_weight, (self.quorum as u64))
        && utils::gte_bps(yes_weight, total_voted, (self.approval_threshold as u64))
}

/// Whether a staked tally passes at its deadline: `passes`, and votes cast
/// reach `min_quorum`.
public(package) fun passes_staked(
    self: &ProposalConfig,
    yes_weight: u64,
    no_weight: u64,
    total_snapshot_weight: u64,
    min_quorum: u64,
): bool {
    self.passes(yes_weight, no_weight, total_snapshot_weight)
        && yes_weight + no_weight >= min_quorum
}

/// Whether a staked tally has passed already, whatever the remaining weight
/// does: assume all of it votes NO. Votes cast meet `quorum` of the total and
/// `min_quorum`, and YES meets `approval_threshold` of the whole total (the
/// total is all weight that can vote, so YES / final votes cast can only be
/// higher).
public(package) fun passes_early(
    self: &ProposalConfig,
    yes_weight: u64,
    no_weight: u64,
    total_snapshot_weight: u64,
    min_quorum: u64,
): bool {
    let total_voted = yes_weight + no_weight;
    total_voted > 0
        && total_snapshot_weight > 0
        && total_voted >= min_quorum
        && utils::gte_bps(total_voted, total_snapshot_weight, (self.quorum as u64))
        && utils::gte_bps(yes_weight, total_snapshot_weight, (self.approval_threshold as u64))
}

/// Abort with ECooldownActive if the type last executed less than
/// `cooldown_ms` before `now_ms`.
fun assert_cooldown_elapsed(self: &ProposalConfig, last_executed_at_ms: Option<u64>, now_ms: u64) {
    if (self.cooldown_ms > 0 && last_executed_at_ms.is_some()) {
        let last = last_executed_at_ms.destroy_some();
        assert!(now_ms >= utils::saturating_add(last, self.cooldown_ms), ECooldownActive);
    };
}

// === ProposalStatus helpers ===

public fun is_active(self: &ProposalStatus): bool {
    match (self) {
        ProposalStatus::Active => true,
        _ => false,
    }
}

public fun is_passed(self: &ProposalStatus): bool {
    match (self) {
        ProposalStatus::Passed => true,
        _ => false,
    }
}

// === Proposal ===

/// Return the payload of a pending proposal.
/// Handlers should read payload via ticket_payload() rather than this accessor.
public fun payload<P: store>(self: &Proposal<P>): &P { &self.payload }

/// Return the OU ID this proposal belongs to.
public fun ou_id<P: store>(self: &Proposal<P>): ID { self.ou_id }

/// Return the proposal's current status.
public fun status<P: store>(self: &Proposal<P>): &ProposalStatus { &self.status }

/// Return the proposal's type key.
public fun type_key<P: store>(self: &Proposal<P>): std::ascii::String { self.type_key }

/// The ProposalConfig snapshotted when the proposal was created.
public fun config<P: store>(self: &Proposal<P>): &ProposalConfig { &self.config }

/// Return the proposal's yes weight.
public fun yes_weight<P: store>(self: &Proposal<P>): u64 { self.yes_weight }

/// Return the proposal's no weight.
public fun no_weight<P: store>(self: &Proposal<P>): u64 { self.no_weight }

/// Return the total snapshot weight used for quorum/threshold calculations.
public fun total_snapshot_weight<P: store>(self: &Proposal<P>): u64 {
    self.total_snapshot_weight
}

/// Roster version a Board proposal was created at. Its voters are the members
/// at this version. Aborts EWrongSnapshotKind on a staked proposal.
public fun snapshot_version<P: store>(self: &Proposal<P>): u64 {
    match (&self.snapshot) {
        Snapshot::Roster { version } => *version,
        Snapshot::Epoch { .. } => abort EWrongSnapshotKind,
    }
}

/// What fixes this proposal's voters and weights.
public fun snapshot<P: store>(self: &Proposal<P>): &Snapshot { &self.snapshot }

/// True for a staked (epoch-snapshot) proposal.
public fun is_staked_proposal<P: store>(self: &Proposal<P>): bool {
    match (&self.snapshot) {
        Snapshot::Roster { .. } => false,
        Snapshot::Epoch { .. } => true,
    }
}

/// Snapshot epoch of a staked proposal. Aborts EWrongSnapshotKind on Board.
public fun snapshot_epoch<P: store>(self: &Proposal<P>): u64 {
    match (&self.snapshot) {
        Snapshot::Epoch { epoch, .. } => *epoch,
        Snapshot::Roster { .. } => abort EWrongSnapshotKind,
    }
}

/// `min_quorum` copied into a staked proposal at submission.
public fun snapshot_min_quorum<P: store>(self: &Proposal<P>): u64 {
    match (&self.snapshot) {
        Snapshot::Epoch { min_quorum, .. } => *min_quorum,
        Snapshot::Roster { .. } => abort EWrongSnapshotKind,
    }
}

/// `min_vote_power` copied into a staked proposal at submission.
public fun snapshot_min_vote_power<P: store>(self: &Proposal<P>): u64 {
    match (&self.snapshot) {
        Snapshot::Epoch { min_vote_power, .. } => *min_vote_power,
        Snapshot::Roster { .. } => abort EWrongSnapshotKind,
    }
}

public fun created_at_ms<P: store>(self: &Proposal<P>): u64 { self.created_at_ms }

public fun passed_at_ms<P: store>(self: &Proposal<P>): Option<u64> { self.passed_at_ms }

/// End of the voting period: `expiry_ms` after creation.
public fun voting_deadline<P: store>(self: &Proposal<P>): u64 { self.voting_deadline_ms() }

/// Whether `delegate` has voted on this staked proposal.
public fun has_receipt<P: store>(self: &Proposal<P>, delegate: ID): bool {
    df::exists(&self.id, VoteReceiptKey { delegate })
}

public fun max_voting_epochs(): u64 { MAX_VOTING_EPOCHS }

// === Lifecycle: create ===

/// Create a new proposal and share it. Snapshots the roster by recording its
/// current version and total weight. The caller has checked that the proposer
/// is a board member.
/// `is_ou_active` must be true — prevents proposals on Migrating OUs.
#[allow(lint(share_owned))]
public(package) fun create<P: store>(
    ou_id: ID,
    type_key: std::ascii::String,
    proposer: address,
    metadata_ipfs: Option<String>,
    payload: P,
    config: ProposalConfig,
    governance: &GovernanceConfig,
    is_ou_active: bool,
    min_version: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    assert!(is_ou_active, EOUNotActive);
    let snapshot = Snapshot::Roster { version: governance.roster_version() };
    let total_snapshot_weight = governance.board_vote_total_weight();
    create_internal(
        ou_id,
        type_key,
        proposer,
        metadata_ipfs,
        payload,
        config,
        snapshot,
        total_snapshot_weight,
        min_version,
        clock,
        ctx,
    );
}

/// Create a staked proposal and share it. `total_snapshot_weight` is the OU's
/// total stake at `epoch` (`armature_staking::staking::total_at`); the caller
/// (`staked_voting`) has read it and checked the proposer.
#[allow(lint(share_owned))]
public(package) fun create_staked<P: store>(
    ou_id: ID,
    type_key: std::ascii::String,
    proposer: address,
    metadata_ipfs: Option<String>,
    payload: P,
    config: ProposalConfig,
    epoch: u64,
    total_snapshot_weight: u64,
    min_quorum: u64,
    min_vote_power: u64,
    min_version: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    create_internal(
        ou_id,
        type_key,
        proposer,
        metadata_ipfs,
        payload,
        config,
        Snapshot::Epoch { epoch, min_quorum, min_vote_power },
        total_snapshot_weight,
        min_version,
        clock,
        ctx,
    );
}

#[allow(lint(share_owned))]
fun create_internal<P: store>(
    ou_id: ID,
    type_key: std::ascii::String,
    proposer: address,
    metadata_ipfs: Option<String>,
    payload: P,
    config: ProposalConfig,
    snapshot: Snapshot,
    total_snapshot_weight: u64,
    min_version: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    // Serialise before moving into the Option so the event captures the payload.
    let payload_bcs = std::bcs::to_bytes(&payload);
    let floor = version::floor_for_new(min_version);

    let proposal = Proposal<P> {
        id: object::new(ctx),
        ou_id,
        type_key,
        proposer,
        metadata_ipfs,
        payload,
        snapshot,
        total_snapshot_weight,
        votes_cast: vec_map::empty(),
        yes_weight: 0,
        no_weight: 0,
        config,
        created_at_ms: clock.timestamp_ms(),
        passed_at_ms: option::none(),
        status: ProposalStatus::Active,
        min_version: floor,
        minted_floor: floor,
    };

    let proposal_id = object::id(&proposal);

    event::emit(ProposalCreated {
        proposal_id,
        ou_id,
        type_key,
        proposer,
        metadata_ipfs,
    });

    event::emit(ProposalPayloadCreated { proposal_id, ou_id, payload_bcs });

    transfer::share_object(proposal);
}

// === Lifecycle: vote ===

/// Cast a vote on an active proposal. The voting period must not have ended
/// (see `voting_deadline_ms`), the voter must have been a board member at the
/// proposal's snapshot version and must not have already voted. If quorum and
/// threshold are met, the proposal transitions to Passed.
///
/// `governance` must belong to the proposal's OU; the public entry point,
/// board_voting::vote, checks that.
public(package) fun record_vote<P: store>(
    self: &mut Proposal<P>,
    governance: &GovernanceConfig,
    approve: bool,
    clock: &Clock,
    ctx: &TxContext,
) {
    self.check_minted_floor();
    assert!(self.status.is_active(), ENotActive);
    assert!(clock.timestamp_ms() < self.voting_deadline_ms(), EVotingClosed);

    let voter = ctx.sender();

    // Voter must have been a member when the proposal was created
    let version = self.snapshot_version_or_abort();
    assert!(governance.was_member_at(voter, version), ENotInSnapshot);

    // No double voting
    assert!(!self.votes_cast.contains(&voter), EAlreadyVoted);

    let weight = governance::member_vote_weight();

    // Record vote
    self.votes_cast.insert(voter, approve);
    if (approve) {
        self.yes_weight = self.yes_weight + weight;
    } else {
        self.no_weight = self.no_weight + weight;
    };

    let proposal_id = object::id(self);

    event::emit(VoteCast {
        proposal_id,
        ou_id: self.ou_id,
        voter,
        approve,
        weight,
    });

    if (self.config.passes(self.yes_weight, self.no_weight, self.total_snapshot_weight)) {
        self.status = ProposalStatus::Passed;
        self.passed_at_ms = option::some(clock.timestamp_ms());

        event::emit(ProposalPassed {
            proposal_id,
            ou_id: self.ou_id,
            yes_weight: self.yes_weight,
            no_weight: self.no_weight,
        });
    };
}

/// Record a delegate's vote on a staked proposal. `weight` is the delegate's
/// weight at the proposal's snapshot (`staking::power_at`) and `voter` the
/// `DelegateCap` holder; `staked_voting::vote` has checked both, the coin and
/// the scope. Requires an Active proposal, a time before the voting deadline,
/// a current epoch of at most `snapshot + MAX_VOTING_EPOCHS`, a weight of at
/// least the proposal's `min_vote_power`, and no receipt for the delegate.
///
/// The outcome is decided at the deadline (`finalize`), except on a type that
/// opted in to early pass: then the vote that makes the outcome certain
/// passes the proposal at once and it takes no more votes.
public(package) fun record_staked_vote<P: store>(
    self: &mut Proposal<P>,
    delegate: ID,
    voter: address,
    weight: u64,
    approve: bool,
    clock: &Clock,
    ctx: &TxContext,
) {
    self.check_minted_floor();
    assert!(self.status.is_active(), ENotActive);
    let now = clock.timestamp_ms();
    assert!(now < self.voting_deadline_ms(), EVotingClosed);
    let (epoch, min_quorum, min_vote_power) = self.epoch_snapshot_or_abort();
    assert!(ctx.epoch() <= epoch + MAX_VOTING_EPOCHS, EVotingEpochsExceeded);
    assert!(weight >= min_vote_power, EBelowMinVotePower);
    let key = VoteReceiptKey { delegate };
    assert!(!df::exists(&self.id, key), EAlreadyVoted);
    df::add(&mut self.id, key, VoteReceipt { approve, weight });

    if (approve) {
        self.yes_weight = self.yes_weight + weight;
    } else {
        self.no_weight = self.no_weight + weight;
    };

    let proposal_id = object::id(self);
    event::emit(VoteCast { proposal_id, ou_id: self.ou_id, voter, approve, weight });
    event::emit(StakedVoteCast {
        proposal_id,
        ou_id: self.ou_id,
        delegate_id: delegate,
        voter,
        approve,
        weight,
    });

    if (
        self.config.early_pass
            && self
                .config
                .passes_early(self.yes_weight, self.no_weight, self.total_snapshot_weight, min_quorum)
    ) {
        self.status = ProposalStatus::Passed;
        self.passed_at_ms = option::some(now);
        event::emit(ProposalPassed {
            proposal_id,
            ou_id: self.ou_id,
            yes_weight: self.yes_weight,
            no_weight: self.no_weight,
        });
        event::emit(ProposalPassedEarly { proposal_id, ou_id: self.ou_id });
    };
}

/// Record the result of a staked proposal after its voting deadline: mark it
/// Passed if its tally passes (`passes_staked`), else abort ENotPassing.
/// Anyone may call it. `passed_at_ms` is set to the deadline, not the time of
/// the call, so nobody can move the execution window by finalizing late.
public(package) fun finalize<P: store>(self: &mut Proposal<P>, clock: &Clock) {
    self.check_minted_floor();
    assert!(self.status.is_active(), ENotActive);
    let (_, min_quorum, _) = self.epoch_snapshot_or_abort();
    let deadline = self.voting_deadline_ms();
    assert!(clock.timestamp_ms() >= deadline, EVotingNotEnded);
    assert!(
        self
            .config
            .passes_staked(self.yes_weight, self.no_weight, self.total_snapshot_weight, min_quorum),
        ENotPassing,
    );
    self.status = ProposalStatus::Passed;
    self.passed_at_ms = option::some(deadline);
    event::emit(ProposalPassed {
        proposal_id: object::id(self),
        ou_id: self.ou_id,
        yes_weight: self.yes_weight,
        no_weight: self.no_weight,
    });
}

/// Delete `delegate`'s vote receipt after the voting deadline; its storage
/// rebate goes to the transaction's gas payer. A receipt not reclaimed before
/// the proposal is executed or expires is orphaned with the deleted object.
public(package) fun reclaim_receipt<P: store>(self: &mut Proposal<P>, delegate: ID, clock: &Clock) {
    let (_, _, _) = self.epoch_snapshot_or_abort();
    assert!(clock.timestamp_ms() >= self.voting_deadline_ms(), EReceiptLocked);
    let key = VoteReceiptKey { delegate };
    assert!(df::exists(&self.id, key), ENoReceipt);
    let _: VoteReceipt = df::remove(&mut self.id, key);
    event::emit(VoteReceiptReclaimed { proposal_id: object::id(self), delegate_id: delegate });
}

fun snapshot_version_or_abort<P: store>(self: &Proposal<P>): u64 {
    match (&self.snapshot) {
        Snapshot::Roster { version } => *version,
        Snapshot::Epoch { .. } => abort EWrongSnapshotKind,
    }
}

fun epoch_snapshot_or_abort<P: store>(self: &Proposal<P>): (u64, u64, u64) {
    match (&self.snapshot) {
        Snapshot::Epoch { epoch, min_quorum, min_vote_power } => (
            *epoch,
            *min_quorum,
            *min_vote_power,
        ),
        Snapshot::Roster { .. } => abort EWrongSnapshotKind,
    }
}

// === Lifecycle: expire ===

/// Delete a proposal that can no longer be executed, and emit ProposalExpired.
/// Anyone may call it; the storage rebate goes to the transaction's gas payer.
///
/// An Active proposal expires `expiry_ms` after creation. A Passed proposal
/// expires when its execution window closes (see `execution_deadline_ms`).
/// A staked Active proposal whose tally passes (it awaits `finalize`) is
/// treated as passed at its deadline: it expires only when that execution
/// window closes, so nobody can delete a winning proposal at the deadline.
/// Aborts with ENotExpired before then. Deadlines saturate at u64::MAX, so a
/// proposal whose config makes the sum overflow never expires (see new_config).
///
/// P must have `drop`: the payload is destroyed, never handed to the caller.
public fun delete_expired_proposal<P: store + drop>(proposal: Proposal<P>, clock: &Clock) {
    proposal.check_proposal_version();
    let now = clock.timestamp_ms();
    let deadline = match (&proposal.status) {
        ProposalStatus::Active => {
            let voting_deadline = proposal.voting_deadline_ms();
            if (proposal.is_unfinalized_winner()) {
                utils::saturating_add(
                    utils::saturating_add(voting_deadline, proposal.config.execution_delay_ms),
                    proposal.config.expiry_ms,
                )
            } else voting_deadline
        },
        ProposalStatus::Passed => proposal.execution_deadline_ms(),
    };
    assert!(now >= deadline, ENotExpired);

    let Proposal { id, ou_id, .. } = proposal;
    event::emit(ProposalExpired { proposal_id: id.to_inner(), ou_id });
    id.delete();
}

/// A staked Active proposal whose tally would pass at its deadline.
fun is_unfinalized_winner<P: store>(self: &Proposal<P>): bool {
    match (&self.snapshot) {
        Snapshot::Roster { .. } => false,
        Snapshot::Epoch { min_quorum, .. } => self
            .config
            .passes_staked(
                self.yes_weight,
                self.no_weight,
                self.total_snapshot_weight,
                *min_quorum,
            ),
    }
}

/// End of an Active proposal's voting period: `expiry_ms` after creation.
/// Saturates at u64::MAX (see new_config).
fun voting_deadline_ms<P: store>(self: &Proposal<P>): u64 {
    utils::saturating_add(self.created_at_ms, self.config.expiry_ms)
}

/// End of a Passed proposal's execution window: it opens when the execution
/// delay elapses and stays open for `expiry_ms`. Saturates at u64::MAX, so a
/// config with an enormous delay or expiry never expires rather than aborting.
/// Aborts if not Passed.
fun execution_deadline_ms<P: store>(self: &Proposal<P>): u64 {
    utils::saturating_add(
        utils::saturating_add(*self.passed_at_ms.borrow(), self.config.execution_delay_ms),
        self.config.expiry_ms,
    )
}

// === Lifecycle: execute ===

/// Execute a passed proposal and delete it. Returns the payload alongside an
/// ExecutionRequest hot potato carrying `grant` (the type's current slot
/// grant); the storage rebate goes to the transaction's
/// gas payer. The executor must be a current board member (`execute`), or
/// pass the caller's eligibility check (`execute_eligible`). Checks the
/// execution window (see `execution_deadline_ms`) and cooldown (time since
/// last execution of this type in the OU). Callers wrap both return values
/// into a ticket via proposal::new_ticket_standalone.
public(package) fun execute<P: store>(
    self: Proposal<P>,
    governance: &GovernanceConfig,
    last_executed_at_ms: Option<u64>,
    execution_paused: bool,
    grant: Grant,
    min_version: u64,
    clock: &Clock,
    ctx: &TxContext,
): (P, ExecutionRequest<P>) {
    let eligible = governance.is_board_member(ctx.sender());
    execute_eligible(
        self,
        eligible,
        last_executed_at_ms,
        execution_paused,
        grant,
        min_version,
        clock,
        ctx,
    )
}

/// `execute` with executor eligibility decided by the caller
/// (`staked_voting`: delegate weight or the executor list).
public(package) fun execute_eligible<P: store>(
    self: Proposal<P>,
    executor_eligible: bool,
    last_executed_at_ms: Option<u64>,
    execution_paused: bool,
    grant: Grant,
    min_version: u64,
    clock: &Clock,
    ctx: &TxContext,
): (P, ExecutionRequest<P>) {
    self.check_proposal_version();
    self.check_minted_floor();
    assert!(!execution_paused, EExecutionPaused);
    assert!(self.status.is_passed(), ENotPassed);

    let executor = ctx.sender();

    assert!(executor_eligible, ENotEligible);

    let now = clock.timestamp_ms();
    let passed_at = *self.passed_at_ms.borrow();

    // Check execution delay
    if (self.config.execution_delay_ms > 0) {
        assert!(
            now >= utils::saturating_add(passed_at, self.config.execution_delay_ms),
            EDelayNotElapsed,
        );
    };
    assert!(now < self.execution_deadline_ms(), EExecutionWindowClosed);

    self.config.assert_cooldown_elapsed(last_executed_at_ms, now);

    // Deleting the object is the replay protection: nothing can execute it twice.
    let Proposal { id, ou_id, payload, min_version: proposal_floor, .. } = self;
    let proposal_id = id.to_inner();
    id.delete();
    let min_version = if (proposal_floor > min_version) proposal_floor else min_version;

    event::emit(ProposalExecuted {
        proposal_id,
        ou_id,
        executor,
    });

    (
        payload,
        ExecutionRequest<P> {
            ou_id,
            proposal_id,
            permissions: grant.permissions,
            borrow_scope: grant.borrow_scope,
            borrow_ids: grant.borrow_ids,
            privileged: false,
            min_version: version::raised(min_version),
        },
    )
}

// === Lifecycle: single-PTB executions ===
//
// Executions that finish inside one PTB never materialise a Proposal object:
// nobody else needs to vote on it, and a shared audit object would lock a
// storage deposit per execution that nobody reclaims. The events a shared
// proposal would emit over its lifetime are emitted instead, under a proposal
// ID that is minted like an object ID, and form the audit record.

/// Submit, cast the proposer's YES vote on, and execute a proposal in one PTB
/// (board_voting::submit_vote_execute). Emits ProposalCreated,
/// ProposalPayloadCreated, VoteCast, ProposalPassed and ProposalExecuted, in
/// the order a shared proposal would, and returns a Standalone ticket carrying
/// the vote weights so execution-time approval-floor checks behave identically.
///
/// The caller has checked that the proposer is a board member and that their
/// single vote passes (`passes`). This function enforces the checks `execute`
/// would: execution not paused, no execution delay, cooldown elapsed.
public(package) fun execute_single_vote<P: store>(
    ou_id: ID,
    type_key: std::ascii::String,
    proposer: address,
    metadata_ipfs: Option<String>,
    payload: P,
    config: &ProposalConfig,
    yes_weight: u64,
    total_snapshot_weight: u64,
    last_executed_at_ms: Option<u64>,
    execution_paused: bool,
    min_version: u64,
    clock: &Clock,
    ctx: &mut TxContext,
): ExecutionTicket<P> {
    assert!(!execution_paused, EExecutionPaused);
    assert!(config.execution_delay_ms == 0, EDelayNotElapsed);
    config.assert_cooldown_elapsed(last_executed_at_ms, clock.timestamp_ms());

    let proposal_id = fresh_proposal_id(ctx);
    let payload_bcs = std::bcs::to_bytes(&payload);

    event::emit(ProposalCreated { proposal_id, ou_id, type_key, proposer, metadata_ipfs });
    event::emit(ProposalPayloadCreated { proposal_id, ou_id, payload_bcs });
    event::emit(VoteCast {
        proposal_id,
        ou_id,
        voter: proposer,
        approve: true,
        weight: yes_weight,
    });
    event::emit(ProposalPassed { proposal_id, ou_id, yes_weight, no_weight: 0 });
    event::emit(ProposalExecuted { proposal_id, ou_id, executor: proposer });

    new_ticket_standalone(
        ExecutionRequest {
            ou_id,
            proposal_id,
            permissions: config.permissions,
            borrow_scope: config.borrow_scope,
            borrow_ids: config.borrow_ids,
            privileged: false,
            min_version: version::raised(min_version),
        },
        payload,
        yes_weight,
        total_snapshot_weight,
    )
}

/// Record an execution authorised by a capability rather than a vote
/// (external_execution::ticket_from_cap, controller::privileged_submit) and
/// return its ExecutionRequest. Emits ProposalCreated, ProposalPayloadCreated
/// and ProposalExecuted; there is no vote, so no VoteCast or ProposalPassed.
/// The payload is only serialised into the event; the caller keeps it.
///
/// `grant` is the type's slot grant (`no_grant()` for a controller override,
/// whose type may have no slot). `privileged`
/// marks a controller override: only controller::privileged_submit passes
/// true. The bypass path passes false, so a bypass request is held to the
/// bits and scope its type holds like any other.
public(package) fun privileged_execute<P: store>(
    ou_id: ID,
    type_key: std::ascii::String,
    proposer: address,
    metadata_ipfs: Option<String>,
    payload: &P,
    grant: Grant,
    privileged: bool,
    min_version: u64,
    ctx: &mut TxContext,
): ExecutionRequest<P> {
    let proposal_id = fresh_proposal_id(ctx);
    let payload_bcs = std::bcs::to_bytes(payload);

    event::emit(ProposalCreated { proposal_id, ou_id, type_key, proposer, metadata_ipfs });
    event::emit(ProposalPayloadCreated { proposal_id, ou_id, payload_bcs });
    event::emit(ProposalExecuted { proposal_id, ou_id, executor: proposer });

    ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: grant.permissions,
        borrow_scope: grant.borrow_scope,
        borrow_ids: grant.borrow_ids,
        privileged,
        min_version: version::raised(min_version),
    }
}

/// Mint a proposal ID for an execution that has no Proposal object. It comes
/// from the transaction's object-ID counter, so it is unique and never equals
/// the ID of a real proposal or any other object.
fun fresh_proposal_id(ctx: &mut TxContext): ID {
    object::id_from_address(ctx.fresh_object_address())
}

// === ExecutionRequest ===

/// Create an unprivileged ExecutionRequest holding no bits. Only callable
/// within the framework package. Test-only.
#[test_only]
public(package) fun new_execution_request<P>(
    ou_id: ID,
    proposal_id: ID,
    min_version: u64,
): ExecutionRequest<P> {
    ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: 0,
        borrow_scope: vector[],
        borrow_ids: vector[],
        privileged: false,
        min_version: version::raised(min_version),
    }
}

public fun req_ou_id<P>(self: &ExecutionRequest<P>): ID { self.ou_id }

public fun req_proposal_id<P>(self: &ExecutionRequest<P>): ID { self.proposal_id }

/// Whether this request is a controller override (see ExecutionRequest).
public fun req_is_privileged<P>(self: &ExecutionRequest<P>): bool { self.privileged }

/// The permission bits this request carries (see ExecutionRequest).
public fun req_permissions<P>(self: &ExecutionRequest<P>): u64 { self.permissions }

/// Whether this request may perform mutations requiring every bit of `bits`:
/// it is privileged, or carries them all.
public fun req_has_permission<P>(self: &ExecutionRequest<P>, bits: u64): bool {
    self.privileged || permissions::contains(self.permissions, bits)
}

/// Abort with EPermissionDenied unless `req_has_permission(bits)`. Every
/// framework mutator that acts on a request calls this after checking the
/// request's OU.
public fun assert_permitted<P>(self: &ExecutionRequest<P>, bits: u64) {
    assert!(self.req_has_permission(bits), EPermissionDenied);
}

/// The capability types this request may borrow or loan (see ExecutionRequest).
public fun req_borrow_scope<P>(self: &ExecutionRequest<P>): vector<TypeName> {
    self.borrow_scope
}

/// The capability IDs this request may borrow or loan; empty means any cap
/// its `borrow_scope` admits (see ExecutionRequest).
public fun req_borrow_ids<P>(self: &ExecutionRequest<P>): vector<ID> {
    self.borrow_ids
}

/// Whether this request may borrow the capability `cap_id` of type `cap`: it
/// is privileged, or `cap` is in its borrow scope and its borrow IDs are
/// empty or name `cap_id`. Checked in addition to VAULT_BORROW, never
/// instead of it.
public fun req_may_borrow_id<P>(self: &ExecutionRequest<P>, cap: &TypeName, cap_id: ID): bool {
    self.privileged
        || (self.borrow_scope.contains(cap) && ids_allow(&self.borrow_ids, cap_id))
}

/// Abort unless `req_may_borrow_id(cap, cap_id)`: EBorrowScopeDenied if `cap`
/// is outside the borrow scope, EBorrowIdDenied if the type is in scope but
/// the borrow IDs exclude `cap_id`. The vault's borrow and loan functions
/// call this after `assert_permitted(VAULT_BORROW)`.
public fun assert_may_borrow<P>(self: &ExecutionRequest<P>, cap: &TypeName, cap_id: ID) {
    if (self.req_may_borrow_id(cap, cap_id)) return;
    assert!(self.borrow_scope.contains(cap), EBorrowScopeDenied);
    abort EBorrowIdDenied
}

/// Consume the execution request. Framework-internal only.
public(package) fun consume<P>(req: ExecutionRequest<P>) {
    let ExecutionRequest {
        ou_id: _,
        proposal_id: _,
        permissions: _,
        borrow_scope: _,
        borrow_ids: _,
        privileged: _,
        min_version,
    } = req;
    version::assert_stamp_supported(min_version);
}

// === ExternalExecutionCap ===

/// Returns the OU this cap is scoped to.
public fun cap_ou_id<P>(self: &ExternalExecutionCap<P>): ID { self.ou_id }

/// Create an ExternalExecutionCap, authorized by an active ExecutionRequest.
/// Restricted to `public(package)` so the only caller is the framework's
/// own `external_execution::execute_enable_bypass_type<NewType>` handler.
/// This prevents the cross-type escalation where any caller holding any
/// `ExecutionRequest<Auth>` could mint a cap for an unrelated proposal type.
public(package) fun new_external_execution_cap<Auth, P>(
    req: &ExecutionRequest<Auth>,
    ctx: &mut TxContext,
): ExternalExecutionCap<P> {
    ExternalExecutionCap<P> { id: object::new(ctx), ou_id: req.ou_id }
}

/// Permanently destroy an ExternalExecutionCap.
/// Restricted to `public(package)` so only the framework's
/// `external_execution::execute_disable_bypass_type<NewType>` handler can
/// destroy a cap. The request asserts the cap belongs to the same OU.
public(package) fun destroy_external_execution_cap<Auth, P>(
    cap: ExternalExecutionCap<P>,
    req: &ExecutionRequest<Auth>,
) {
    assert!(cap.ou_id == req.ou_id, ECapOUMismatch);
    let ExternalExecutionCap { id, ou_id: _ } = cap;
    id.delete();
}

/// Assert the cap is scoped to the given OU. Framework-internal —
/// used by `external_execution::ticket_from_cap`.
public(package) fun assert_cap_for_ou<P>(cap: &ExternalExecutionCap<P>, ou_id: ID) {
    assert!(cap.ou_id == ou_id, ECapOUMismatch);
}

// === ExecutionTicket ===

/// Borrow the payload from a ticket. Borrow ends at last use; safe to call discharge after.
public fun ticket_payload<P>(ticket: &ExecutionTicket<P>): &P {
    &ticket.payload
}

/// Borrow the embedded ExecutionRequest for vault/OU auth calls.
///
/// Requires `Permit<P>`, which only the module defining `P` can mint
/// (`std::internal::permit`). The request is the only authority a ticket
/// carries, so only `P`'s own module (or its package, through a
/// `public(package)` permit helper) can spend it, and it spends it with the
/// arguments it reads from the approved payload. A ticket holder cannot hand
/// the request to a framework mutator with arguments of their own choosing.
public fun ticket_request<P>(ticket: &ExecutionTicket<P>, _: Permit<P>): &ExecutionRequest<P> {
    ticket.check_ticket_version();
    &ticket.request
}

/// Shortcut: OU ID from the embedded request.
public fun ticket_ou_id<P>(ticket: &ExecutionTicket<P>): ID {
    ticket.request.ou_id
}

/// Shortcut: proposal ID from the embedded request.
public fun ticket_proposal_id<P>(ticket: &ExecutionTicket<P>): ID {
    ticket.request.proposal_id
}

/// Shortcut: permission bits the embedded request carries.
public fun ticket_permissions<P>(ticket: &ExecutionTicket<P>): u64 {
    ticket.request.permissions
}

/// Returns true iff the ticket was minted via the vote path (Closeout::Standalone).
/// Use this to guard handlers that require a governance vote before reading vote weights.
public fun ticket_is_standalone<P>(ticket: &ExecutionTicket<P>): bool {
    match (&ticket.closeout) {
        Closeout::Standalone { .. } => true,
        _ => false,
    }
}

/// Yes weight at vote time. Only valid for Standalone (vote-path) tickets.
/// Aborts with ENotStandaloneTicket for Composite or External tickets.
/// Call ticket_is_standalone() first if the path is not statically known.
public fun ticket_yes_weight<P>(ticket: &ExecutionTicket<P>): u64 {
    match (&ticket.closeout) {
        Closeout::Standalone { yes_weight, .. } => *yes_weight,
        _ => abort ENotStandaloneTicket,
    }
}

/// Total snapshot weight at vote time. Only valid for Standalone tickets.
/// Aborts with ENotStandaloneTicket for Composite or External tickets.
public fun ticket_total_snapshot_weight<P>(ticket: &ExecutionTicket<P>): u64 {
    match (&ticket.closeout) {
        Closeout::Standalone { total_snapshot_weight, .. } => *total_snapshot_weight,
        _ => abort ENotStandaloneTicket,
    }
}

/// Consume the ticket and drop the payload.
/// P must have `drop` — all existing payload types satisfy this.
/// Requires `Permit<P>` (see `ticket_request`): only `P`'s handler can close a
/// ticket, so a ticket can only leave a PTB through that handler.
public fun discharge<P: store + drop>(ticket: ExecutionTicket<P>, _: Permit<P>) {
    let ExecutionTicket { request, payload: _, closeout: _ } = ticket;
    let ExecutionRequest {
        ou_id: _,
        proposal_id: _,
        permissions: _,
        borrow_scope: _,
        borrow_ids: _,
        privileged: _,
        min_version,
    } = request;
    version::assert_stamp_supported(min_version);
}

/// Like `discharge` but returns the payload instead of dropping it.
/// Use for payload types that lack `drop` (e.g., wrappers around `TreasuryCap`).
/// Requires `Permit<P>` (see `discharge`).
public fun discharge_returning_payload<P: store>(ticket: ExecutionTicket<P>, _: Permit<P>): P {
    let ExecutionTicket { request, payload, closeout: _ } = ticket;
    let ExecutionRequest {
        ou_id: _,
        proposal_id: _,
        permissions: _,
        borrow_scope: _,
        borrow_ids: _,
        privileged: _,
        min_version,
    } = request;
    version::assert_stamp_supported(min_version);
    payload
}

// === Framework-internal ticket constructors ===

/// Called by board_voting::ticket_from_vote.
public(package) fun new_ticket_standalone<P: store>(
    request: ExecutionRequest<P>,
    payload: P,
    yes_weight: u64,
    total_snapshot_weight: u64,
): ExecutionTicket<P> {
    ExecutionTicket {
        request,
        payload,
        closeout: Closeout::Standalone { yes_weight, total_snapshot_weight },
    }
}

/// Called by composite::advance_step with the step type's slot grant.
public(package) fun new_ticket_composite<P>(
    ou_id: ID,
    composite_proposal_id: ID,
    payload: P,
    grant: Grant,
    min_version: u64,
): ExecutionTicket<P> {
    ExecutionTicket {
        request: ExecutionRequest {
            ou_id,
            proposal_id: composite_proposal_id,
            permissions: grant.permissions,
            borrow_scope: grant.borrow_scope,
            borrow_ids: grant.borrow_ids,
            privileged: false,
            min_version: version::raised(min_version),
        },
        payload,
        closeout: Closeout::Composite,
    }
}

/// Called by external_execution::ticket_from_cap.
public(package) fun new_ticket_external<P>(
    request: ExecutionRequest<P>,
    payload: P,
): ExecutionTicket<P> {
    ExecutionTicket { request, payload, closeout: Closeout::External }
}

// === Version gate (ARMATURE-45, see `version`) ===

/// The version floor this request carries.
public fun req_min_version<P>(self: &ExecutionRequest<P>): u64 { self.min_version }

/// The version floor this ticket's request carries.
public fun ticket_min_version<P>(ticket: &ExecutionTicket<P>): u64 { ticket.request.min_version }

/// The oldest framework version allowed to act on this proposal.
public fun proposal_min_version<P: store>(self: &Proposal<P>): u64 { self.min_version }

/// The floor this proposal was created with. Never raised (see `minted_floor`).
public fun proposal_minted_floor<P: store>(self: &Proposal<P>): u64 { self.minted_floor }

/// Raise this proposal's floor to the running release's `MIN_SUPPORTED`.
/// Anyone may call it; it never lowers the floor.
public fun enforce_proposal_version<P: store>(self: &mut Proposal<P>) {
    self.check_proposal_version_mut()
}

/// Abort `version::EVersionRetired` if this release is retired for the request.
public(package) fun check_request_version<P>(self: &ExecutionRequest<P>) {
    version::assert_stamp_supported(self.min_version)
}

/// Abort `version::EVersionRetired` if this release is retired for the ticket.
public(package) fun check_ticket_version<P>(ticket: &ExecutionTicket<P>) {
    version::assert_stamp_supported(ticket.request.min_version)
}

/// Abort `version::EVersionRetired` if this release is retired for the proposal.
public(package) fun check_proposal_version<P: store>(self: &Proposal<P>) {
    version::assert_supported(self.min_version)
}

/// Abort `version::EMintedByRetiredVersion` if a retired release created this
/// proposal. Run by the paths that move a proposal toward execution (vote,
/// staked vote, finalize, execute), so a Passed proposal from a retired release
/// can't be turned into a current-stamped ticket. Expiry, receipt reclaim and
/// `enforce_proposal_version` skip it: they only clean up or raise, and must
/// not abort on a stale proposal.
public(package) fun check_minted_floor<P: store>(self: &Proposal<P>) {
    version::assert_stamp_supported(self.minted_floor)
}

/// `check_proposal_version`, then raise its floor to `MIN_SUPPORTED`.
public(package) fun check_proposal_version_mut<P: store>(self: &mut Proposal<P>) {
    self.min_version = version::check_and_raise(object::id(self), self.min_version);
}

// === Test Helpers ===

#[test_only]
/// Return `req` stamped with `min_version`, e.g. `version::retired_floor_for_testing()`.
public fun with_min_version_for_testing<P>(
    req: ExecutionRequest<P>,
    min_version: u64,
): ExecutionRequest<P> {
    let ExecutionRequest {
        ou_id,
        proposal_id,
        permissions,
        borrow_scope,
        borrow_ids,
        privileged,
        min_version: _,
    } = req;
    ExecutionRequest {
        ou_id,
        proposal_id,
        permissions,
        borrow_scope,
        borrow_ids,
        privileged,
        min_version,
    }
}

#[test_only]
/// Return `ticket` with its request stamped with `min_version`.
public fun ticket_with_min_version_for_testing<P>(
    ticket: ExecutionTicket<P>,
    min_version: u64,
): ExecutionTicket<P> {
    let ExecutionTicket { request, payload, closeout } = ticket;
    ExecutionTicket {
        request: with_min_version_for_testing(request, min_version),
        payload,
        closeout,
    }
}

#[test_only]
/// Set the creation floor, e.g. `version::stale_stamp_for_testing()` to stand
/// in for a proposal a retired release created.
public fun set_proposal_minted_floor_for_testing<P: store>(self: &mut Proposal<P>, floor: u64) {
    self.minted_floor = floor;
}

#[test_only]
public fun set_proposal_min_version_for_testing<P: store>(
    self: &mut Proposal<P>,
    min_version: u64,
) {
    self.min_version = min_version;
}

#[test_only]
public fun created_event_proposal_id(e: &ProposalCreated): ID { e.proposal_id }

#[test_only]
public fun created_event_proposer(e: &ProposalCreated): address { e.proposer }

#[test_only]
public fun created_event_metadata_ipfs(e: &ProposalCreated): Option<String> { e.metadata_ipfs }

#[test_only]
public fun payload_event_proposal_id(e: &ProposalPayloadCreated): ID { e.proposal_id }

#[test_only]
public fun payload_event_bcs(e: &ProposalPayloadCreated): vector<u8> { e.payload_bcs }

#[test_only]
public fun vote_event_weight(e: &VoteCast): u64 { e.weight }

#[test_only]
public fun passed_event_yes_weight(e: &ProposalPassed): u64 { e.yes_weight }

#[test_only]
public fun executed_event_proposal_id(e: &ProposalExecuted): ID { e.proposal_id }

#[test_only]
/// Mint an ExternalExecutionCap<P> for testing without going through governance.
public fun new_external_execution_cap_for_testing<P>(
    ou_id: ID,
    ctx: &mut TxContext,
): ExternalExecutionCap<P> {
    ExternalExecutionCap<P> { id: object::new(ctx), ou_id }
}

#[test_only]
/// Synthesize an ExecutionRequest<P> for testing. Cross-package tests (e.g.
/// armature_world_bridge) need to thread a request between split-PTB test
/// transactions; production code can never call this because it's #[test_only].
/// The request carries every permission bit; use
/// `new_permitted_request_for_testing` to choose them.
public fun new_execution_request_for_testing<P>(ou_id: ID, proposal_id: ID): ExecutionRequest<P> {
    ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: permissions::all(),
        borrow_scope: vector[],
        borrow_ids: vector[],
        privileged: false,
        min_version: version::min_supported(),
    }
}

#[test_only]
/// Return `req` with its borrow scope replaced by `scope`.
public fun with_borrow_scope_for_testing<P>(
    req: ExecutionRequest<P>,
    scope: vector<TypeName>,
): ExecutionRequest<P> {
    let ExecutionRequest {
        ou_id,
        proposal_id,
        permissions,
        borrow_scope: _,
        borrow_ids,
        privileged,
        min_version,
    } = req;
    ExecutionRequest {
        ou_id,
        proposal_id,
        permissions,
        borrow_scope: scope,
        borrow_ids,
        privileged,
        min_version,
    }
}

#[test_only]
/// Return `req` with its borrow IDs replaced by `ids`.
public fun with_borrow_ids_for_testing<P>(
    req: ExecutionRequest<P>,
    ids: vector<ID>,
): ExecutionRequest<P> {
    let ExecutionRequest {
        ou_id,
        proposal_id,
        permissions,
        borrow_scope,
        borrow_ids: _,
        privileged,
        min_version,
    } = req;
    ExecutionRequest {
        ou_id,
        proposal_id,
        permissions,
        borrow_scope,
        borrow_ids: ids,
        privileged,
        min_version,
    }
}

#[test_only]
/// Synthesize an unprivileged ExecutionRequest<P> carrying exactly `bits`.
public fun new_permitted_request_for_testing<P>(
    ou_id: ID,
    proposal_id: ID,
    bits: u64,
): ExecutionRequest<P> {
    ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: bits,
        borrow_scope: vector[],
        borrow_ids: vector[],
        privileged: false,
        min_version: version::min_supported(),
    }
}

#[test_only]
/// Synthesize a privileged (controller-override) ExecutionRequest<P> for testing.
public fun new_privileged_request_for_testing<P>(ou_id: ID, proposal_id: ID): ExecutionRequest<P> {
    ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: 0,
        borrow_scope: vector[],
        borrow_ids: vector[],
        privileged: true,
        min_version: version::min_supported(),
    }
}

#[test_only]
/// Destroy an ExternalExecutionCap from a test scenario.
public fun destroy_external_execution_cap_for_testing<P>(cap: ExternalExecutionCap<P>) {
    let ExternalExecutionCap { id, ou_id: _ } = cap;
    id.delete();
}

#[test_only]
/// Consume a raw ExecutionRequest in tests (e.g. to drain the hot potato after
/// privileged_create or after manually constructing one via new_execution_request_for_testing).
public fun consume_execution_request_for_testing<P>(req: ExecutionRequest<P>) {
    let ExecutionRequest {
        ou_id: _,
        proposal_id: _,
        permissions: _,
        borrow_scope: _,
        borrow_ids: _,
        privileged: _,
        min_version: _,
    } = req;
}

#[test_only]
/// Synthesize an ExecutionTicket<P> with Standalone closeout and given vote weights.
/// Allows tests to exercise approval-floor checks without a real vote.
public fun new_standalone_ticket_for_testing<P: store>(
    ou_id: ID,
    proposal_id: ID,
    payload: P,
    yes_weight: u64,
    total_snapshot_weight: u64,
): ExecutionTicket<P> {
    let request = ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: permissions::all(),
        borrow_scope: vector[],
        borrow_ids: vector[],
        privileged: false,
        min_version: version::min_supported(),
    };
    ExecutionTicket {
        request,
        payload,
        closeout: Closeout::Standalone { yes_weight, total_snapshot_weight },
    }
}

#[test_only]
/// privileged_create variant that accepts a payload for testing purposes.
/// Returns an ExecutionTicket (Standalone closeout) with zero vote weights.
/// Like production privileged_create, it creates no Proposal object: the ID is
/// minted from the transaction and only the events are emitted.
public fun privileged_create_for_testing<P: store>(
    ou_id: ID,
    type_key: std::ascii::String,
    proposer: address,
    metadata_ipfs: Option<String>,
    payload: P,
    ctx: &mut TxContext,
): ExecutionTicket<P> {
    let proposal_id = fresh_proposal_id(ctx);

    event::emit(ProposalCreated {
        proposal_id,
        ou_id,
        type_key,
        proposer,
        metadata_ipfs,
    });

    event::emit(ProposalExecuted {
        proposal_id,
        ou_id,
        executor: proposer,
    });

    let request = ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: permissions::all(),
        borrow_scope: vector[],
        borrow_ids: vector[],
        privileged: false,
        min_version: version::min_supported(),
    };
    ExecutionTicket {
        request,
        payload,
        closeout: Closeout::Standalone { yes_weight: 0, total_snapshot_weight: 0 },
    }
}

#[test_only]
/// Synthesize an ExecutionTicket<P> with Composite closeout.
/// Allows tests to verify ENotStandaloneTicket abort paths.
public fun new_composite_ticket_for_testing<P: store>(
    ou_id: ID,
    proposal_id: ID,
    payload: P,
): ExecutionTicket<P> {
    let request = ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: permissions::all(),
        borrow_scope: vector[],
        borrow_ids: vector[],
        privileged: false,
        min_version: version::min_supported(),
    };
    ExecutionTicket { request, payload, closeout: Closeout::Composite }
}

#[test_only]
/// Synthesize an ExecutionTicket<P> with External closeout.
/// Allows tests to verify ENotStandaloneTicket abort paths.
public fun new_external_ticket_for_testing<P: store>(
    ou_id: ID,
    proposal_id: ID,
    payload: P,
): ExecutionTicket<P> {
    let request = ExecutionRequest {
        ou_id,
        proposal_id,
        permissions: permissions::all(),
        borrow_scope: vector[],
        borrow_ids: vector[],
        privileged: false,
        min_version: version::min_supported(),
    };
    ExecutionTicket { request, payload, closeout: Closeout::External }
}
