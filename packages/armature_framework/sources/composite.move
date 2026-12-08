/// Option E — Frame + Pipeline composable proposal protocol.
///
/// A CompositeFrame is created by the submitter, populated with typed step
/// payloads via add_step<P>, then handed to submit_composite which computes
/// the effective ProposalConfig (component-wise max across all step configs),
/// enforces submission-time floors for floor-gated step types, and shares
/// both the frame and a Proposal<CompositePayload>.
///
/// At execution time, begin_pipeline issues a Pipeline hot potato from the
/// authorized Proposal<CompositePayload>. advance_step<P> extracts each step
/// payload by value, enforces per-step freeze and cooldown, and returns a
/// scoped ExecutionRequest<P> for the existing single-action handler. The
/// caller sequences these in PTB order. finalize_pipeline consumes the hot
/// potato after all steps have been advanced.
module armature::composite;

use armature::composite_payload::{Self, CompositePayload};
use armature::emergency::EmergencyFreeze;
use armature::enable_proposal_type::EnableProposalType;
use armature::ou::{Self, CreateConfiguredSubOU, OU};
use armature::proposal::{Self, ExecutionTicket, ProposalConfig};
use armature::update_proposal_config::UpdateProposalConfig;
use armature::version;
use std::string::String;
use std::type_name::{Self, TypeName};
use sui::clock::Clock;
use sui::dynamic_field as df;
use sui::event;
use sui::vec_map::{Self, VecMap};

// === Errors ===

const ENotComposable: u64 = 0;
const EStepTypeMismatch: u64 = 1;
const EFrameMismatch: u64 = 2;
const EPipelineComplete: u64 = 3;
const EPipelineIncomplete: u64 = 4;
const ECompositeNesting: u64 = 5;
const EOUIdMismatch: u64 = 6;
const EOUNotActive: u64 = 7;
const EFloorNotMet: u64 = 8;
const EEmptyFrame: u64 = 9;
/// A type with cooldown_ms > 0 reached advance_step (defence-in-depth).
const ECooldownTypeNotComposable: u64 = 11;
/// begin_pipeline called with an unsealed CompositeFrame.
const EFrameNotSealed: u64 = 12;
/// Frame write operation attempted after seal_frame.
const EFrameAlreadySealed: u64 = 13;
/// Frame step_type_keys or step_types do not match the voted-on payload.
const EFrameContentsMismatch: u64 = 14;
/// delete_exhausted_frame called before all steps have been extracted.
const EFrameNotExhausted: u64 = 15;
/// EnableProposalType and UpdateProposalConfig steps must go through
/// add_enable_proposal_type_step / add_update_proposal_config_step, which can
/// read the payload.
const EUseTypedStep: u64 = 16;
/// A step would grant or change permission bits. Grants are standalone-only:
/// composite step tickets carry no vote weights to check a grant floor against.
const EGrantInComposite: u64 = 17;
/// An UpdateProposalConfig step names a display key no enabled type carries.
const ETargetNotEnabled: u64 = 18;
/// advance_step on an OU whose execution is paused.
const EExecutionPaused: u64 = 19;
/// advance_step on a SubOU whose controller has paused it.
const EControllerPaused: u64 = 20;
/// advance_step for a step type the OU has since disabled.
const ETypeNotEnabled: u64 = 21;
/// Board submit_composite by a member whose weight is below the effective
/// propose_threshold (the highest of the Composite slot's and every step's),
/// as `board_voting::EProposeThresholdNotMet` is for a standalone proposal.
const EProposeThresholdNotMet: u64 = 22;

// === Constants ===

/// Maximum steps in a single composite proposal. Guards against unbounded PTBs.
const MAX_COMPOSITE_STEPS: u64 = 16;

/// 80% floor for EnableProposalType steps inside a composite (basis points).
const ENABLE_APPROVAL_FLOOR_BPS: u64 = 8_000;

/// 80% floor for self-targeting UpdateProposalConfig steps inside a composite (basis points).
const SELF_UPDATE_APPROVAL_FLOOR_BPS: u64 = 8_000;

// === Key type for dynamic-field step storage ===

public struct StepKey has copy, drop, store { index: u64 }

// === Structs ===

/// Owned during submission; shared before voting.
/// Holds per-step payloads as dynamic fields keyed by StepKey { index }.
/// Immutable after sealing — advance_step only removes fields, never adds.
///
/// SECURITY INVARIANT: This module MUST NOT expose `&mut UID` (`uid_mut`) for
/// CompositeFrame. `df::add` / `df::remove` take `&mut UID` directly and would
/// bypass the seal check. Only `advance_step` (framework-internal) is permitted
/// to call `df::remove` on `frame.id`; no public `uid_mut` accessor may exist.
public struct CompositeFrame has key, store {
    id: UID,
    /// Set to true by seal_frame; never unset. All public write ops assert !sealed.
    sealed: bool,
    /// Tracks how many step payloads have been extracted by advance_step.
    /// Used by delete_exhausted_frame to verify all steps have run.
    steps_extracted: u64,
    ou_id: ID,
    step_type_keys: vector<std::ascii::String>,
    step_types: vector<TypeName>,
    /// Version floor (see `version`): MIN_SUPPORTED at `new_frame`, never
    /// raised while the frame is unsealed (owned frames can't be swept, so a
    /// frame built by a retired release must be refused, not laundered), and
    /// raised to the OU's floor in `submit_composite`.
    min_version: u64,
}

/// Hot-potato step sequencer. No abilities — must be consumed in the same PTB
/// via finalize_pipeline after all steps have been advanced.
///
/// `last_executed_snapshot` captures each step type's last-executed timestamp at begin_pipeline
/// time. advance_step checks cooldowns against this snapshot so that two steps
/// sharing a type_key within the same composite don't block each other.
public struct Pipeline {
    frame_id: ID,
    ou_id: ID,
    composite_proposal_id: ID,
    current_step: u64,
    total_steps: u64,
    last_executed_snapshot: VecMap<TypeName, u64>,
    /// Version floor (see `version`) of the ticket and frame it began from.
    min_version: u64,
}

// === Events ===

/// Emitted by submit_composite so indexers can correlate the CompositeFrame
/// with the Proposal<CompositePayload> created in the same PTB. The proposal
/// also emits ProposalCreated (with type_key="Composite"), which carries the
/// proposal_id; the frame_id here is the cross-reference key.
public struct CompositeSubmitted has copy, drop {
    frame_id: ID,
    ou_id: ID,
    step_count: u64,
    proposer: address,
}

// === Submission: frame construction ===

/// Create a new CompositeFrame owned by the caller. Steps are added via add_step<P>.
/// Required creation sequence:
/// 1. new_frame(ou_id, ctx)
/// 2. add_step<P>(...) for each step
/// 3. composite::seal_frame(&mut frame)   ← frame is now immutable to callers
/// 4. submit_composite(ou, frame, ...)   ← seals internally if not already sealed
public fun new_frame(ou_id: ID, ctx: &mut TxContext): CompositeFrame {
    CompositeFrame {
        id: object::new(ctx),
        sealed: false,
        steps_extracted: 0,
        ou_id,
        step_type_keys: vector[],
        step_types: vector[],
        min_version: version::min_supported(),
    }
}

/// Append a typed step payload to the frame. The step's proposal type is `P`
/// itself; its slot on the OU supplies the config and display key. Aborts if:
/// - The step count would exceed MAX_COMPOSITE_STEPS
/// - P is CompositePayload (self-nesting is unconditionally blocked)
/// - P is EnableProposalType or UpdateProposalConfig (EUseTypedStep): use
/// add_enable_proposal_type_step / add_update_proposal_config_step
/// - P is CreateConfiguredSubOU (EGrantInComposite): its overrides grant
/// permission bits to the new SubOU, and grants are standalone-only
/// - The type is not enabled in the OU
/// - The type's ProposalConfig has composable_allowed = false
public fun add_step<P: store>(frame: &mut CompositeFrame, ou: &OU, payload: P) {
    frame.check_frame_build_version();
    ou.check_version();
    let step_type = type_name::with_defining_ids<P>();
    assert!(
        step_type != type_name::with_defining_ids<EnableProposalType>()
            && step_type != type_name::with_defining_ids<UpdateProposalConfig>(),
        EUseTypedStep,
    );
    assert!(step_type != type_name::with_defining_ids<CreateConfiguredSubOU>(), EGrantInComposite);
    add_step_unchecked(frame, ou, payload);
}

/// add_step for an EnableProposalType step. Aborts with EGrantInComposite if
/// the new type's config holds any permission bits, a borrow scope or borrow
/// IDs: grant them with a standalone vote instead.
///
/// It also aborts if the type being enabled is a framework type with fixed
/// bits or a fixed borrow scope. `ou::enable_proposal_type` gives such a type
/// its fixed grant whatever the config says, so an empty config is still a
/// grant. Without this a composite could re-enable a disabled SpinOutSubOU
/// or TransferAssets, and SpinOutSubOU would come back without the borrow
/// IDs it was pinned to.
public fun add_enable_proposal_type_step(
    frame: &mut CompositeFrame,
    ou: &OU,
    payload: EnableProposalType,
) {
    frame.check_frame_build_version();
    ou.check_version();
    assert!(payload.config().permissions() == 0, EGrantInComposite);
    assert!(payload.config().borrow_scope().is_empty(), EGrantInComposite);
    assert!(payload.config().borrow_ids().is_empty(), EGrantInComposite);
    let new_type = payload.type_name();
    assert!(
        ou::framework_permissions(&new_type) == 0
            && ou::framework_borrow_scope(&new_type).is_empty(),
        EGrantInComposite,
    );
    add_step_unchecked(frame, ou, payload);
}

/// add_step for an UpdateProposalConfig step. Aborts with EGrantInComposite if
/// the payload would change the target type's permission bits, borrow scope
/// or borrow IDs, and with ETargetNotEnabled if it sets any of them for a
/// display key no type carries. Borrow IDs compare as a set, in any order.
/// A step that leaves all three alone composes as before.
///
/// The step is stored without its grant fields (`without_grant`), so when it
/// executes it leaves the target's grant as it is then. Storing an equal
/// value would write it back at execution and undo any grant a standalone
/// vote made between building the frame and executing it.
public fun add_update_proposal_config_step(
    frame: &mut CompositeFrame,
    ou: &OU,
    payload: UpdateProposalConfig,
) {
    frame.check_frame_build_version();
    ou.check_version();
    let bits = payload.permissions();
    let scope = payload.borrow_scope();
    let ids = payload.borrow_ids();
    if (bits.is_some() || scope.is_some() || ids.is_some()) {
        let target = ou.type_for_display_key(&payload.target_type_key());
        assert!(target.is_some(), ETargetNotEnabled);
        let current = ou.type_config_by_name(target.borrow());
        assert!(
            (bits.is_none() || bits.destroy_some() == current.permissions())
                && (scope.is_none() || scope.destroy_some() == current.borrow_scope())
                && (ids.is_none()
                    || proposal::same_borrow_ids(&ids.destroy_some(), &current.borrow_ids())),
            EGrantInComposite,
        );
    };
    add_step_unchecked(frame, ou, payload.without_grant());
}

#[allow(lint(share_owned))]
fun add_step_unchecked<P: store>(frame: &mut CompositeFrame, ou: &OU, payload: P) {
    assert!(!frame.sealed, EFrameAlreadySealed);
    assert!(frame.ou_id == ou.id(), EOUIdMismatch);
    assert!(frame.step_type_keys.length() < MAX_COMPOSITE_STEPS, EPipelineComplete);

    let step_type = type_name::with_defining_ids<P>();
    assert!(step_type != type_name::with_defining_ids<CompositePayload>(), ECompositeNesting);
    assert!(ou.is_type_name_enabled(&step_type), ENotComposable);

    let step_config = ou.type_config_by_name(&step_type);
    assert!(step_config.composable_allowed(), ENotComposable);

    frame.step_type_keys.push_back(ou.type_display_key_by_name(&step_type));
    frame.step_types.push_back(step_type);
    df::add(&mut frame.id, StepKey { index: frame.step_type_keys.length() - 1 }, payload);
}

/// Submit a composite proposal. Consumes the frame (which is shared internally),
/// computes the effective ProposalConfig as the component-wise max of all step
/// configs and the "Composite" type's own OU config, enforces submission-time
/// floors for floor-gated step types, and creates a Proposal<CompositePayload>.
///
/// The effective config governs the vote threshold, quorum, delays and who may
/// propose. Because it is the max across all constituent steps, the composite
/// can never pass under weaker requirements than any individual step would
/// require standalone. The proposer is checked against its propose_threshold
/// as `board_voting::submit_proposal` checks a standalone proposal
/// (EProposeThresholdNotMet).
#[allow(lint(share_owned, custom_state_change))]
public fun submit_composite(
    ou: &OU,
    frame: CompositeFrame,
    metadata_ipfs: Option<String>,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    ou.check_version();
    frame.check_frame_build_version();
    check_submittable(ou, &frame);

    let proposer = ctx.sender();
    ou.governance().assert_board_member(proposer);

    let (payload, effective, floor, frame_id, step_count) = seal_and_share(ou, frame);

    let propose_threshold = effective.propose_threshold();
    if (propose_threshold > 0) {
        let weight = ou.governance().proposer_weight(proposer);
        assert!(weight >= propose_threshold, EProposeThresholdNotMet);
    };

    proposal::create<CompositePayload>(
        ou.id(),
        ou.type_display_key<CompositePayload>(),
        proposer,
        metadata_ipfs,
        payload,
        effective,
        ou.governance(),
        true,
        floor,
        clock,
        ctx,
    );

    // proposal::create emits ProposalCreated (type_key="Composite") with the
    // proposal_id. Emit CompositeSubmitted so indexers can join frame ↔ proposal
    // on the shared frame_id without needing to join on block position.
    emit_submitted(frame_id, ou.id(), step_count, proposer);
}

/// Checks every composite submission runs before the proposer check: versions,
/// the frame's OU, OU active, frame non-empty, Composite enabled. Shared by
/// `submit_composite` and `staked_voting::submit_composite`.
public(package) fun check_submittable(ou: &OU, frame: &CompositeFrame) {
    ou.check_version();
    frame.check_frame_build_version();
    assert!(frame.ou_id == ou.id(), EOUIdMismatch);
    assert!(ou.status().is_active(), EOUNotActive);
    assert!(!frame.step_type_keys.is_empty(), EEmptyFrame);
    assert!(ou.is_type_enabled<CompositePayload>(), ENotComposable);
}

/// The rest of a composite submission after the proposer check: compute the
/// effective config (component-wise max of the Composite base config and every
/// step's, early pass only if all allow it), enforce the floor-gated step
/// floors, raise the frame's version floor, seal and share it. Returns the
/// payload, the effective config, the proposal's version floor, the frame ID
/// and the step count. Shared by both voting modules.
#[allow(lint(share_owned, custom_state_change))]
public(package) fun seal_and_share(
    ou: &OU,
    mut frame: CompositeFrame,
): (CompositePayload, ProposalConfig, u64, ID, u64) {
    // Compute effective config: component-wise max of the "Composite" base config
    // and every step type's config. This guarantees no step can weaken the bar.
    let effective = compute_effective_config(ou, &frame.step_types);

    // Submission-time floor enforcement for floor-gated step types.
    // Mirrors board_voting::submit_proposal's EnableProposalType check but
    // operating on the composite's effective approval_threshold.
    assert_composite_floors(&frame.step_types, effective.approval_threshold());

    let frame_id = object::id(&frame);
    let step_type_keys = copy_ascii_vec(&frame.step_type_keys);
    let step_types = copy_type_name_vec(&frame.step_types);

    let payload = composite_payload::new(frame_id, step_type_keys, step_types);

    let step_count = frame.step_type_keys.length();

    // The shared frame and the proposal take the OU's floor, raised to this
    // release's MIN_SUPPORTED.
    let mut floor = frame.min_version;
    if (ou.min_version() > floor) floor = ou.min_version();
    let floor = version::raised(floor);
    frame.min_version = floor;

    // Seal the frame before sharing so no caller can mutate it after the vote.
    seal_frame(&mut frame);

    // Share the frame; it is now immutable to callers (sealed + no public write API).
    transfer::public_share_object(frame);

    (payload, effective, floor, frame_id, step_count)
}

public(package) fun emit_submitted(frame_id: ID, ou_id: ID, step_count: u64, proposer: address) {
    event::emit(CompositeSubmitted { frame_id, ou_id, step_count, proposer });
}

// === Execution: pipeline lifecycle ===

/// Begin pipeline execution for a passed composite proposal.
/// Takes the ExecutionTicket<CompositePayload> from ticket_from_vote.
/// Verifies the frame is sealed and its contents match what was voted on.
/// Returns a Pipeline hot potato that enforces forward-only step ordering.
public fun begin_pipeline(
    ou: &OU,
    frame: &CompositeFrame,
    ticket: ExecutionTicket<CompositePayload>,
): Pipeline {
    ou.check_version();
    frame.check_version();
    ticket.check_ticket_version();
    assert!(ou.id() == ticket.ticket_ou_id(), EOUIdMismatch);
    let payload = ticket.ticket_payload();
    assert!(payload.frame_id() == object::id(frame), EFrameMismatch);

    // Verify the frame was sealed at proposal creation and has not been modified.
    assert!(frame.is_sealed(), EFrameNotSealed);
    assert!(*payload.step_type_keys() == frame.step_type_keys(), EFrameContentsMismatch);
    assert!(*payload.step_types() == frame.step_types(), EFrameContentsMismatch);

    let total_steps = payload.step_count();
    let last_executed_snapshot = snapshot_last_executed(ou, payload.step_types());
    let ou_id = ticket.ticket_ou_id();
    let composite_proposal_id = ticket.ticket_proposal_id();
    let ticket_floor = ticket.ticket_min_version();
    let mut min_version = if (frame.min_version > ticket_floor) frame.min_version else ticket_floor;
    if (ou.min_version() > min_version) min_version = ou.min_version();
    let min_version = version::raised(min_version);

    // Consume the composite-level ticket; the Pipeline hot potato takes over.
    ticket.discharge(composite_payload::permit());

    Pipeline {
        frame_id: object::id(frame),
        ou_id,
        composite_proposal_id,
        current_step: 0,
        total_steps,
        last_executed_snapshot,
        min_version,
    }
}

/// Advance the pipeline by one step. Validates that `ou` is the pipeline's
/// OU and is not execution- or controller-paused, checks the caller-supplied
/// type P against the recorded TypeName and that it is still enabled,
/// enforces the per-step freeze check against the OU's own freeze, asserts
/// the type has no cooldown (cooldown-bearing types are prohibited from
/// composites), extracts the payload, and returns
/// (ExecutionTicket<P>, next_pipeline: Pipeline)
///
/// Pass the ticket to the unified execute_* handler for P.
/// The returned Pipeline must be used in the next advance_step or
/// finalize_pipeline call.
public fun advance_step<P: store>(
    ou: &mut OU,
    frame: &mut CompositeFrame,
    pipeline: Pipeline,
    freeze: &EmergencyFreeze,
    clock: &Clock,
): (ExecutionTicket<P>, Pipeline) {
    ou.check_version_mut();
    frame.check_version_mut();
    pipeline.check_pipeline_version();
    freeze.check_version();
    assert!(ou.id() == pipeline.ou_id, EOUIdMismatch);
    assert!(object::id(frame) == pipeline.frame_id, EFrameMismatch);
    assert!(pipeline.current_step < pipeline.total_steps, EPipelineComplete);
    // Re-checked per step: an earlier step (or the controller) may have paused
    // the OU or disabled a later step's type since the composite was voted.
    assert!(!ou.is_execution_paused(), EExecutionPaused);
    assert!(!ou.is_controller_paused(), EControllerPaused);

    let step_idx = pipeline.current_step;
    let expected_type = frame.step_types[step_idx];

    assert!(type_name::with_defining_ids<P>() == expected_type, EStepTypeMismatch);
    assert!(ou.is_type_name_enabled(&expected_type), ETypeNotEnabled);

    freeze.assert_not_frozen<P>(pipeline.ou_id, clock);

    let step_config = ou.type_config_by_name(&expected_type);

    // Cooldown-bearing types are prohibited from composites unless explicitly
    // opted-in via composable_allowed (enforced at config-write time by
    // assert_config_composability). Assert here as defence-in-depth.
    assert!(
        step_config.cooldown_ms() == 0 || step_config.composable_allowed(),
        ECooldownTypeNotComposable,
    );

    ou.record_execution(expected_type, clock.timestamp_ms());

    let payload: P = df::remove(&mut frame.id, StepKey { index: step_idx });
    frame.steps_extracted = frame.steps_extracted + 1;

    // The step ticket takes the highest floor among the pipeline, and the OU
    // and frame as raised above.
    let mut step_floor = pipeline.min_version;
    if (ou.min_version() > step_floor) step_floor = ou.min_version();
    if (frame.min_version > step_floor) step_floor = frame.min_version;
    let ticket = proposal::new_ticket_composite<P>(
        pipeline.ou_id,
        pipeline.composite_proposal_id,
        payload,
        step_config.grant(),
        step_floor,
    );

    let Pipeline {
        frame_id,
        ou_id,
        composite_proposal_id,
        current_step: _,
        total_steps,
        last_executed_snapshot,
        min_version,
    } = pipeline;

    let next = Pipeline {
        frame_id,
        ou_id,
        composite_proposal_id,
        current_step: step_idx + 1,
        total_steps,
        last_executed_snapshot,
        min_version,
    };

    (ticket, next)
}

/// Consume the Pipeline hot potato after all steps have been advanced.
/// Aborts if any steps remain unexecuted.
public fun finalize_pipeline(pipeline: Pipeline) {
    pipeline.check_pipeline_version();
    assert!(pipeline.current_step == pipeline.total_steps, EPipelineIncomplete);
    let Pipeline {
        frame_id: _,
        ou_id: _,
        composite_proposal_id: _,
        current_step: _,
        total_steps: _,
        last_executed_snapshot: _,
        min_version: _,
    } = pipeline;
}

/// Delete an exhausted CompositeFrame whose every step payload has been extracted.
/// Safe to call by any party — the on-chain record is preserved in events.
/// The caller receives the Sui storage rebate.
/// Aborts if any step payloads remain unextracted (EFrameNotExhausted).
public fun delete_exhausted_frame(frame: CompositeFrame) {
    frame.check_version();
    let CompositeFrame {
        id,
        sealed: _,
        steps_extracted,
        ou_id: _,
        step_type_keys,
        step_types: _,
        min_version: _,
    } = frame;
    assert!(steps_extracted == step_type_keys.length(), EFrameNotExhausted);
    object::delete(id);
}

// === Sealing ===

/// Lock the frame after all step payloads have been added. Irreversible.
/// Called by submit_composite automatically; can also be called explicitly
/// before submit_composite if the caller wants to verify the seal.
public(package) fun seal_frame(frame: &mut CompositeFrame) {
    assert!(!frame.sealed, EFrameAlreadySealed);
    frame.sealed = true;
}

/// Returns true after seal_frame has been called.
public fun is_sealed(frame: &CompositeFrame): bool {
    frame.sealed
}

/// Read-only accessor for content verification in begin_pipeline.
public fun step_type_keys(frame: &CompositeFrame): vector<std::ascii::String> {
    frame.step_type_keys
}

/// Read-only accessor for content verification in begin_pipeline.
public fun step_types(frame: &CompositeFrame): vector<TypeName> {
    frame.step_types
}

// === Internal ===

/// Compute the effective ProposalConfig for a composite as the component-wise
/// max of the "Composite" base config and each step type's config, including
/// expiry_ms, so no step gets a shorter voting period than it would alone.
/// propose_threshold is maxed too: it gates proposing in both governance
/// models (and executing on a staked OU, where it is a token amount), so
/// wrapping a step in a composite must not lower it. Early pass is on only if
/// the base config and every step allow it.
fun compute_effective_config(ou: &OU, step_types: &vector<TypeName>): ProposalConfig {
    let base = ou.type_config<CompositePayload>();

    let mut quorum = base.quorum();
    let mut approval_threshold = base.approval_threshold();
    let mut propose_threshold = base.propose_threshold();
    let mut expiry_ms = base.expiry_ms();
    let mut execution_delay_ms = base.execution_delay_ms();
    let mut cooldown_ms = base.cooldown_ms();
    let mut early_pass = base.early_pass();

    let mut i = 0;
    while (i < step_types.length()) {
        let step_config = ou.type_config_by_name(&step_types[i]);
        if (step_config.quorum() > quorum) { quorum = step_config.quorum() };
        if (step_config.approval_threshold() > approval_threshold) {
            approval_threshold = step_config.approval_threshold()
        };
        if (step_config.execution_delay_ms() > execution_delay_ms) {
            execution_delay_ms = step_config.execution_delay_ms()
        };
        if (step_config.propose_threshold() > propose_threshold) {
            propose_threshold = step_config.propose_threshold()
        };
        if (step_config.expiry_ms() > expiry_ms) { expiry_ms = step_config.expiry_ms() };
        if (step_config.cooldown_ms() > cooldown_ms) { cooldown_ms = step_config.cooldown_ms() };
        early_pass = early_pass && step_config.early_pass();
        i = i + 1;
    };

    proposal::new_config(
        quorum,
        approval_threshold,
        propose_threshold,
        expiry_ms,
        execution_delay_ms,
        cooldown_ms,
    ).with_early_pass(early_pass)
}

/// Enforce submission-time approval-threshold floors for floor-gated types
/// appearing as steps in the composite. Uses the already-computed
/// effective_threshold so any single floor-gated step raises the whole composite.
fun assert_composite_floors(step_types: &vector<TypeName>, effective_threshold: u16) {
    let enable_type = type_name::with_defining_ids<EnableProposalType>();
    let update_config_type = type_name::with_defining_ids<UpdateProposalConfig>();
    let mut i = 0;
    while (i < step_types.length()) {
        let step_type = step_types[i];

        if (step_type == enable_type) {
            assert!((effective_threshold as u64) >= ENABLE_APPROVAL_FLOOR_BPS, EFloorNotMet);
        };

        // UpdateProposalConfig: inspect the stored payload's target_type_key to detect
        // self-targeting. Because the payload is in a dynamic field (not readable without
        // moving it out), we apply the conservative floor to all UpdateProposalConfig
        // steps in composites — the payload-level check is only feasible for single-action
        // submissions (see admin_ops::propose_update_proposal_config).
        if (step_type == update_config_type) {
            assert!((effective_threshold as u64) >= SELF_UPDATE_APPROVAL_FLOOR_BPS, EFloorNotMet);
        };

        i = i + 1;
    };
}

/// Snapshot the last-executed timestamp of every step type at begin_pipeline time.
/// Steps sharing a type record it once (VecMap keys are unique).
fun snapshot_last_executed(ou: &OU, step_types: &vector<TypeName>): VecMap<TypeName, u64> {
    let mut snapshot = vec_map::empty<TypeName, u64>();
    let mut i = 0;
    while (i < step_types.length()) {
        let step_type = step_types[i];
        if (!snapshot.contains(&step_type)) {
            let last = ou.last_executed_ms_by_name(&step_type);
            if (last.is_some()) {
                snapshot.insert(step_type, last.destroy_some());
            };
        };
        i = i + 1;
    };
    snapshot
}

/// Copy a vector<ascii::String> element-by-element (ascii::String has copy).
fun copy_ascii_vec(v: &vector<std::ascii::String>): vector<std::ascii::String> {
    let mut result = vector[];
    let mut i = 0;
    while (i < v.length()) {
        result.push_back(v[i]);
        i = i + 1;
    };
    result
}

/// Copy a vector<TypeName> element-by-element (TypeName has copy).
fun copy_type_name_vec(v: &vector<TypeName>): vector<TypeName> {
    let mut result = vector[];
    let mut i = 0;
    while (i < v.length()) {
        result.push_back(v[i]);
        i = i + 1;
    };
    result
}

// === Accessors ===

public fun pipeline_current_step(pipeline: &Pipeline): u64 { pipeline.current_step }

public fun pipeline_total_steps(pipeline: &Pipeline): u64 { pipeline.total_steps }

public fun max_composite_steps(): u64 { MAX_COMPOSITE_STEPS }

// === Version gate (ARMATURE-45, see `version`) ===

/// The oldest framework version allowed to act on this CompositeFrame.
public fun min_version(self: &CompositeFrame): u64 { self.min_version }

/// Raise this CompositeFrame's floor to the running release's `MIN_SUPPORTED`. Anyone
/// may call it on a shared (sealed) frame; it never lowers the floor. Run by
/// the sweep after a security upgrade. An unsealed frame is never raised, so
/// nobody can launder a frame built by a retired release: `add_step*` and
/// `submit_composite` refuse it (see `check_frame_build_version`). Here it gets
/// only the upper-bound check and is otherwise left alone. It must not abort
/// on a stale stamp: an unsealed frame can be shared (the struct has `store`),
/// and an abort here would revert every sweep batch that includes it.
public fun enforce_version(self: &mut CompositeFrame) {
    if (self.sealed) self.check_version_mut() else self.check_version()
}

/// Abort unless this release may build on or submit the unsealed frame `self`:
/// its floor must be at least `MIN_SUPPORTED` (`version::assert_stamp_supported`),
/// so a frame whose steps a retired release's `add_step` checked is refused.
public(package) fun check_frame_build_version(self: &CompositeFrame) {
    version::assert_stamp_supported(self.min_version)
}

/// Abort `version::EVersionRetired` if this release is retired for `self`.
public(package) fun check_version(self: &CompositeFrame) {
    version::assert_supported(self.min_version)
}

/// `check_version`, then raise the floor to `MIN_SUPPORTED`.
public(package) fun check_version_mut(self: &mut CompositeFrame) {
    self.min_version = version::check_and_raise(object::id(self), self.min_version);
}

/// The version floor this pipeline carries.
public fun pipeline_min_version(pipeline: &Pipeline): u64 { pipeline.min_version }

/// Abort `version::EVersionRetired` if this release is retired for the pipeline.
public(package) fun check_pipeline_version(pipeline: &Pipeline) {
    version::assert_stamp_supported(pipeline.min_version)
}

#[test_only]
public fun set_min_version_for_testing(self: &mut CompositeFrame, min_version: u64) {
    self.min_version = min_version;
}

#[test_only]
/// Return `pipeline` stamped with `min_version`, e.g. `version::retired_floor_for_testing()`.
public fun pipeline_with_min_version_for_testing(
    mut pipeline: Pipeline,
    min_version: u64,
): Pipeline {
    pipeline.min_version = min_version;
    pipeline
}
