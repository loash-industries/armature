/// Voting for OUs governed by stake (`governance::GovernanceConfig::Staked`).
/// The staked counterpart of `board_voting`, and the only framework module that
/// reads from `armature_staking`.
///
/// Stakes and delegates live in the separate, immutable `armature_staking`
/// package and never touch an OU. This module only reads weights from it:
/// a delegate's weight at a proposal's snapshot epoch (`staking::power_at`) and
/// the OU's total stake there (`staking::total_at`). It writes only proposals
/// (and, for types with a cooldown, the OU's last-executed timestamp).
///
/// Every delegate call takes `&Delegate<T>` and `&DelegateCap`, checks that the
/// cap belongs to that delegate, that `T` is the OU's coin, and that the
/// delegate's scope is the OU's scope; calls that read the total check the same
/// for `TotalStake`. A `DelegateCap` has `key` only and cannot be transferred,
/// so only the delegate can pass it.
///
/// Everything after the vote is unchanged: a passed proposal mints the same
/// `ExecutionTicket<P>` `board_voting` mints, and existing handlers consume it.
module armature::staked_voting;

use armature::composite::{Self, CompositeFrame};
use armature::composite_payload::CompositePayload;
use armature::emergency::EmergencyFreeze;
use armature::enable_proposal_type::EnableProposalType;
use armature::ou::{Self, OU};
use armature::proposal::{Self, ExecutionTicket, Proposal, ProposalConfig};
use armature::utils;
use armature_staking::staking::{Self, Delegate, DelegateCap, TotalStake};
use std::string::String;
use std::type_name::{Self, TypeName};
use sui::clock::Clock;

// === Errors ===

const EOUNotActive: u64 = 0;
const ETypeNotEnabled: u64 = 1;
const EOUIdMismatch: u64 = 2;
const EControllerPaused: u64 = 3;
/// The proposer's weight is below the type's `propose_threshold`.
const EProposeThresholdNotMet: u64 = 4;
/// EnableProposalType submitted under a config below its 80% floor.
const EFloorNotMet: u64 = 5;
/// A `_readonly` entry point for a type with cooldown_ms > 0.
const ECooldownRequiresMutableOU: u64 = 6;
/// `T` is not the OU's coin.
const EWrongCoin: u64 = 7;
/// The `Delegate` or `TotalStake` belongs to another scope than the OU's.
const EWrongScope: u64 = 8;
/// The `DelegateCap` is not the passed delegate's.
const ECapMismatch: u64 = 9;
/// The proposer's weight is below the OU's `min_vote_power`.
const EBelowMinVotePower: u64 = 10;
/// The proposer's weight is below `min_propose_bps` of the total snapshot weight.
const EBelowMinProposeShare: u64 = 11;

/// 80% approval floor for EnableProposalType proposals (basis points), as in
/// `board_voting`.
const ENABLE_APPROVAL_FLOOR_BPS: u64 = 8_000;

// === Submit ===

/// Submit a proposal of type `P` on a staked OU, as `delegate`. The snapshot is
/// the current epoch: the proposal records the OU's total stake at it as its
/// total snapshot weight, and copies the OU's `min_quorum` and
/// `min_vote_power`. The delegate's weight at the snapshot must reach the
/// type's `propose_threshold`, the OU's `min_vote_power`, and `min_propose_bps`
/// of the total snapshot weight. Runs the checks `board_voting::submit_proposal`
/// runs (OU active, type enabled, floors).
#[allow(lint(share_owned, custom_state_change))]
public fun submit_proposal<P: store, T>(
    ou: &OU,
    delegate: &Delegate<T>,
    cap: &DelegateCap,
    total: &TotalStake<T>,
    metadata_ipfs: Option<String>,
    payload: P,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    ou.check_version();
    assert_delegate(ou, delegate, cap);
    assert_total(ou, total);
    let name = type_name::with_defining_ids<P>();
    assert_submittable(ou, &name);

    let config = ou.type_config_by_name(&name);
    assert_enable_floor(&name, &config);

    let epoch = ctx.epoch();
    let total_weight = staking::total_at(total, epoch, ctx);
    assert_may_propose(ou, &config, staking::power_at(delegate, epoch, ctx), total_weight);

    let gov = ou.governance();
    proposal::create_staked<P>(
        ou.id(),
        ou.type_display_key_by_name(&name),
        ctx.sender(),
        metadata_ipfs,
        payload,
        config,
        epoch,
        total_weight,
        gov.min_quorum(),
        gov.min_vote_power(),
        ou.min_version(),
        clock,
        ctx,
    );
}

/// The staked counterpart of `composite::submit_composite`: same frame, same
/// effective config (early pass only if every step allows it), same floors.
/// The proposer is checked against the effective config as in `submit_proposal`.
#[allow(lint(share_owned, custom_state_change))]
public fun submit_composite<T>(
    ou: &OU,
    frame: CompositeFrame,
    delegate: &Delegate<T>,
    cap: &DelegateCap,
    total: &TotalStake<T>,
    metadata_ipfs: Option<String>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    ou.check_version();
    frame.check_frame_build_version();
    composite::check_submittable(ou, &frame);
    assert_delegate(ou, delegate, cap);
    assert_total(ou, total);

    let (payload, effective, floor, frame_id, step_count) = composite::seal_and_share(ou, frame);

    let epoch = ctx.epoch();
    let total_weight = staking::total_at(total, epoch, ctx);
    assert_may_propose(ou, &effective, staking::power_at(delegate, epoch, ctx), total_weight);

    let proposer = ctx.sender();
    let gov = ou.governance();
    proposal::create_staked<CompositePayload>(
        ou.id(),
        ou.type_display_key<CompositePayload>(),
        proposer,
        metadata_ipfs,
        payload,
        effective,
        epoch,
        total_weight,
        gov.min_quorum(),
        gov.min_vote_power(),
        floor,
        clock,
        ctx,
    );
    composite::emit_submitted(frame_id, ou.id(), step_count, proposer);
}

// === Vote ===

/// Vote YES or NO on a staked proposal of `ou` with `delegate`'s weight at the
/// proposal's snapshot. Final: no abstain, no change. Takes the OU and the
/// `Delegate` read-only, so voting never competes with stakers for a delegate
/// and never writes the OU or `TotalStake`. Applies early pass if the type
/// allows it (see `proposal::record_staked_vote`).
public fun vote<P: store, T>(
    proposal: &mut Proposal<P>,
    ou: &OU,
    delegate: &Delegate<T>,
    cap: &DelegateCap,
    approve: bool,
    clock: &Clock,
    ctx: &TxContext,
) {
    proposal.check_proposal_version_mut();
    ou.check_version();
    assert_delegate(ou, delegate, cap);
    assert!(proposal.ou_id() == ou.id(), EOUIdMismatch);
    let weight = staking::power_at(delegate, proposal.snapshot_epoch(), ctx);
    proposal.record_staked_vote(object::id(delegate), ctx.sender(), weight, approve, clock, ctx);
}

/// After the voting deadline, mark a staked proposal whose tally passes as
/// Passed. Anyone may call it. Aborts `proposal::ENotPassing` if it does not
/// pass; a losing proposal is deleted with `proposal::delete_expired_proposal`.
public fun finalize<P: store>(proposal: &mut Proposal<P>, ou: &OU, clock: &Clock) {
    proposal.check_proposal_version_mut();
    ou.check_version();
    ou.governance().assert_staked();
    assert!(proposal.ou_id() == ou.id(), EOUIdMismatch);
    proposal.finalize(clock);
}

/// After the voting deadline, delete the caller's vote receipt on `proposal`
/// and return its storage deposit. Optional: a receipt left until execution or
/// expiry is orphaned with the proposal.
public fun reclaim_receipt<P: store>(proposal: &mut Proposal<P>, cap: &DelegateCap, clock: &Clock) {
    proposal.check_proposal_version_mut();
    proposal.reclaim_receipt(staking::cap_delegate(cap), clock);
}

// === Execute ===

/// Mint an ExecutionTicket for a passed staked proposal and delete the
/// proposal, as `delegate`. The delegate's weight for the current epoch
/// (`power_at` at the current epoch, never the live power) must reach the
/// proposal type's `propose_threshold` and the OU's `min_vote_power`. Records
/// the execution timestamp for cooldown tracking.
public fun ticket_from_vote<P: store, T>(
    ou: &mut OU,
    prop: Proposal<P>,
    delegate: &Delegate<T>,
    cap: &DelegateCap,
    freeze: &EmergencyFreeze,
    clock: &Clock,
    ctx: &TxContext,
): ExecutionTicket<P> {
    ou.check_version_mut();
    freeze.check_version();
    assert_delegate(ou, delegate, cap);
    let eligible = delegate_may_execute(ou, &prop, delegate, ctx);
    let ticket = ticket_core(ou, prop, freeze, clock, false, eligible, ctx);
    ou.record_execution(type_name::with_defining_ids<P>(), clock.timestamp_ms());
    ticket
}

/// `ticket_from_vote` for types with cooldown_ms = 0, taking the OU by
/// immutable reference and recording nothing on it.
public fun ticket_from_vote_readonly<P: store, T>(
    ou: &OU,
    prop: Proposal<P>,
    delegate: &Delegate<T>,
    cap: &DelegateCap,
    freeze: &EmergencyFreeze,
    clock: &Clock,
    ctx: &TxContext,
): ExecutionTicket<P> {
    ou.check_version();
    freeze.check_version();
    assert_delegate(ou, delegate, cap);
    let eligible = delegate_may_execute(ou, &prop, delegate, ctx);
    ticket_core(ou, prop, freeze, clock, true, eligible, ctx)
}

/// `ticket_from_vote` for a designated executor: the sender must be in the
/// OU's executor list. Executors can execute but never propose or vote.
public fun ticket_from_vote_by_executor<P: store>(
    ou: &mut OU,
    prop: Proposal<P>,
    freeze: &EmergencyFreeze,
    clock: &Clock,
    ctx: &TxContext,
): ExecutionTicket<P> {
    ou.check_version_mut();
    freeze.check_version();
    ou.governance().assert_staked();
    let eligible = ou.governance().is_executor(ctx.sender());
    let ticket = ticket_core(ou, prop, freeze, clock, false, eligible, ctx);
    ou.record_execution(type_name::with_defining_ids<P>(), clock.timestamp_ms());
    ticket
}

/// `ticket_from_vote_by_executor` for types with cooldown_ms = 0.
public fun ticket_from_vote_by_executor_readonly<P: store>(
    ou: &OU,
    prop: Proposal<P>,
    freeze: &EmergencyFreeze,
    clock: &Clock,
    ctx: &TxContext,
): ExecutionTicket<P> {
    ou.check_version();
    freeze.check_version();
    ou.governance().assert_staked();
    let eligible = ou.governance().is_executor(ctx.sender());
    ticket_core(ou, prop, freeze, clock, true, eligible, ctx)
}

// === Internal ===

/// Shared body of the execute entry points: the checks `board_voting` runs
/// (OU active or migration-allowed, proposal of this OU, type enabled, not
/// controller-paused, not frozen) and the execution itself.
fun ticket_core<P: store>(
    ou: &OU,
    prop: Proposal<P>,
    freeze: &EmergencyFreeze,
    clock: &Clock,
    readonly: bool,
    eligible: bool,
    ctx: &TxContext,
): ExecutionTicket<P> {
    let name = type_name::with_defining_ids<P>();
    let is_active = ou.status().is_active();
    let is_migration_ok = ou.status().is_migrating()
        && ou::is_migration_allowed_type(&name);
    assert!(is_active || is_migration_ok, EOUNotActive);
    assert!(prop.ou_id() == ou.id(), EOUIdMismatch);
    assert!(ou.is_type_name_enabled(&name), ETypeNotEnabled);
    // No path reaches this today: only a SubOU can be controller-paused, and
    // staked SubOUs are refused (`ou::EStakedSubOU`). The check is here for
    // the day they are allowed.
    assert!(!ou.is_controller_paused(), EControllerPaused);
    assert!(
        !readonly || (ou.type_config_by_name(&name).cooldown_ms() == 0
            && prop.config().cooldown_ms() == 0),
        ECooldownRequiresMutableOU,
    );
    freeze.assert_not_frozen<P>(ou.id(), clock);

    let last_ms = ou.last_executed_ms_by_name(&name);
    let yes_weight = prop.yes_weight();
    let total_snapshot_weight = prop.total_snapshot_weight();

    let (payload, req) = proposal::execute_eligible(
        prop,
        eligible,
        last_ms,
        ou.is_execution_paused(),
        ou.type_config_by_name(&name).permissions(),
        ou.type_config_by_name(&name).borrow_scope(),
        ou.type_config_by_name(&name).borrow_ids(),
        ou.min_version(),
        clock,
        ctx,
    );

    proposal::new_ticket_standalone(req, payload, yes_weight, total_snapshot_weight)
}

/// Abort unless the OU is staked with coin `T` (EWrongCoin), the delegate
/// belongs to the OU's scope (EWrongScope) and `cap` is its cap (ECapMismatch).
fun assert_delegate<T>(ou: &OU, delegate: &Delegate<T>, cap: &DelegateCap) {
    let gov = ou.governance();
    gov.assert_staked();
    assert!(gov.staked_coin() == type_name::with_defining_ids<T>(), EWrongCoin);
    assert!(staking::delegate_scope(delegate) == gov.staked_scope(), EWrongScope);
    assert!(staking::cap_delegate(cap) == object::id(delegate), ECapMismatch);
}

/// Abort unless `total` is the `TotalStake` of the OU's scope.
fun assert_total<T>(ou: &OU, total: &TotalStake<T>) {
    assert!(staking::total_scope(total) == ou.governance().staked_scope(), EWrongScope);
}

/// OU must be Active, or Migrating with a migration-allowed type; the type
/// must have a slot.
fun assert_submittable(ou: &OU, name: &TypeName) {
    let is_active = ou.status().is_active();
    let is_migration_ok = ou.status().is_migrating()
        && ou::is_migration_allowed_type(name);
    assert!(is_active || is_migration_ok, EOUNotActive);
    assert!(ou.is_type_name_enabled(name), ETypeNotEnabled);
}

fun assert_enable_floor(name: &TypeName, config: &ProposalConfig) {
    if (*name == type_name::with_defining_ids<EnableProposalType>()) {
        assert!((config.approval_threshold() as u64) >= ENABLE_APPROVAL_FLOOR_BPS, EFloorNotMet);
    };
}

fun assert_may_propose(ou: &OU, config: &ProposalConfig, weight: u64, total_weight: u64) {
    let gov = ou.governance();
    assert!(weight >= config.propose_threshold(), EProposeThresholdNotMet);
    assert!(weight >= gov.min_vote_power(), EBelowMinVotePower);
    assert!(
        utils::gte_bps(weight, total_weight, (gov.min_propose_bps() as u64)),
        EBelowMinProposeShare,
    );
}

/// A delegate may execute if its weight for the current epoch reaches the
/// proposal type's `propose_threshold` and the OU's `min_vote_power`. Reads
/// `power_at` for the current epoch, never the live power, so stake added in
/// the same transaction cannot qualify an executor.
fun delegate_may_execute<P: store, T>(
    ou: &OU,
    prop: &Proposal<P>,
    delegate: &Delegate<T>,
    ctx: &TxContext,
): bool {
    let weight = staking::power_at(delegate, ctx.epoch(), ctx);
    weight >= prop.config().propose_threshold() && weight >= ou.governance().min_vote_power()
}
