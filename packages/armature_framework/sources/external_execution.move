/// External-authorization bypass execution.
///
/// This module is the single sanctioned third path to mint an `ExecutionTicket<P>`,
/// alongside `board_voting::ticket_from_vote` (vote-then-execute) and
/// `controller::privileged_submit` (parent-board override via `SubOUControl`).
///
/// Extension packages that gate execution on *external state* — Character
/// ownership, token balance, soulbound attestation, oracle assertion, ZK proof —
/// implement their own authorization check, then present the OU's
/// `ExternalExecutionCap<P>` (which the OU received via `EnableBypassType<P>`)
/// to `ticket_from_cap` to mint the `ExecutionTicket<P>`.
///
/// All the safety machinery a vote-then-execute path runs through
/// (slot lookup by type, freeze, execution pause, controller pause,
/// cooldown, record_execution) lives behind the cap-gated function so every
/// bypass mechanism inherits it for free. The cap is the only on-chain
/// opt-in: an OU without a cap for `P` cannot have one of its proposals
/// of type `P` execute via this path, regardless of the extension package.
module armature::external_execution;

use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::disable_bypass_type::{Self, DisableBypassType};
use armature::emergency::EmergencyFreeze;
use armature::enable_bypass_type::{Self, EnableBypassType};
use armature::ou::{Self, OU};
use armature::permissions;
use armature::proposal::{Self, ExecutionTicket, ExternalExecutionCap, ProposalConfig};
use armature::utils;
use std::internal::Permit;
use std::string::String;
use std::type_name::{Self, TypeName};
use sui::clock::Clock;
use sui::event;
use sui::package::UpgradeCap;

// === Errors ===

const EOUNotActive: u64 = 0;
const ETypeNotEnabled: u64 = 1;
const EExecutionPaused: u64 = 2;
const EControllerPaused: u64 = 3;
/// The handler's `NewType` does not match the type pinned in the payload, or
/// the display key in the payload does not match the slot's display key.
const ETypeMismatch: u64 = 4;
const ECooldownActive: u64 = 5;
const EOUIdMismatch: u64 = 6;
const EVaultOUMismatch: u64 = 7;
const EApprovalFloorNotMet: u64 = 8;
const ESubOUBlockedType: u64 = 9;
const ECapNotFound: u64 = 10;
const ESelfBootstrapDenied: u64 = 11;
/// Config sets cooldown_ms > 0 and composable_allowed = true simultaneously.
const EComposableCooldownConflict: u64 = 13;
/// `ticket_from_cap_readonly` called for a type with cooldown_ms > 0. Cooldown
/// tracking writes the type's slot, so those types must use `ticket_from_cap`.
const ECooldownRequiresMutableOU: u64 = 14;
/// The type's slot holds a bit in `bypass_forbidden_bits`: a no-vote path may
/// not change the authority graph (type registry, lifecycle, cap custody,
/// freeze). Checked when the bypass is enabled and again at every mint, so a
/// later UpdateProposalConfig grant cannot open it either.
const EBypassForbiddenBits: u64 = 15;
/// The type's borrow scope holds a type in `bypass_forbidden_scope`. Checked
/// when the bypass is enabled and again at every mint, like the bits.
const EBypassForbiddenScope: u64 = 16;

// === Constants ===

/// 80% approval floor for EnableBypassType (basis points), enforced at execute
/// time against the whole board's weight. Mirrored by
/// `ou::ENABLE_BYPASS_TYPE_MIN_THRESHOLD`; the two MUST stay in sync. `ou`
/// holds every stored EnableBypassType config to quorum × threshold ≥ this
/// floor, so a proposal that passes its vote always clears this check.
const ENABLE_BYPASS_APPROVAL_FLOOR_BPS: u64 = 8_000;

/// The EnableBypassType execution floor on a staked OU: 80% YES of votes cast
/// at 40% turnout (`ou::staked_admin_turnout_bps`) implies YES of at least 32%
/// of total stake, which `ou` holds every staked EnableBypassType config to.
const STAKED_ENABLE_BYPASS_APPROVAL_FLOOR_BPS: u64 = 3_200;

// Self-bootstrap forbidden types — see `assert_not_bypass_forbidden` below.

// === Public Functions ===

/// Permission bits a bypass-enabled type may never hold: TYPE_ADMIN, MIGRATE,
/// VAULT_EXTRACT and FREEZE. Each changes who may do what (the type registry,
/// the OU's lifecycle, capability custody, the emergency freeze), and a path
/// that executes without a vote must not be able to change that. Mirrors
/// `assert_not_bypass_forbidden`, which refuses the bypass meta-types themselves.
public fun bypass_forbidden_bits(): u64 {
    permissions::type_admin()
        | permissions::migrate()
        | permissions::vault_extract()
        | permissions::emergency_freeze()
}

/// Capability types a bypass-enabled type may never hold in its borrow scope,
/// so a bypass request can never borrow or loan one (`capability_vault`
/// checks the scope on every borrow and loan). A loaned `UpgradeCap` upgrades
/// a package to code of the executor's choosing; a loaned `SubOUControl`
/// drives the SubOU. Both stay behind a vote whatever module mints bypass
/// tickets, since this does not rely on who holds `Permit<P>`.
///
/// The list holds only caps that rewrite the framework's rules (`UpgradeCap`
/// replaces the code that enforces them) or escape them (`SubOUControl`
/// yields privileged requests that skip the child's bits and scopes). Other
/// caps a vault may hold, such as `FreezeAdminCap`, `TreasuryCap<T>` or world
/// `OwnerCap`s, act within the rules and are left out on purpose: an OU may
/// grant one to a bypass type by an 80% vote, optionally pinned with
/// `borrow_ids`. Such a bypass is only as safe as the extension's rule for
/// producing `Permit<P>`, which the OU's config does not control.
public fun bypass_forbidden_scope(): vector<TypeName> {
    vector[type_name::with_defining_ids<UpgradeCap>(), type_name::with_defining_ids<SubOUControl>()]
}

// === Events ===

/// Emitted when a proposal is created and executed atomically through the
/// external-authorization bypass path. Indexers can use this to distinguish
/// bypass executions from vote-then-execute and controller bypass.
public struct ExternalExecutionCreated has copy, drop {
    ou_id: ID,
    type_key: std::ascii::String,
    submitter: address,
}

/// Emitted when an OU opts into bypass execution for a proposal type.
public struct BypassEnabled has copy, drop {
    ou_id: ID,
    type_key: std::ascii::String,
    cap_id: ID,
}

/// Emitted when an OU opts out of bypass execution for a proposal type.
public struct BypassDisabled has copy, drop {
    ou_id: ID,
    type_key: std::ascii::String,
    cap_id: ID,
}

/// Mint an ExecutionTicket authorized by an `ExternalExecutionCap<P>`,
/// bypassing the vote, and records the execution timestamp for cooldown
/// tracking. No Proposal object is created; ProposalCreated,
/// ProposalPayloadCreated and ProposalExecuted are the audit record.
///
/// The proposal type is `P` itself: its slot on the OU supplies the config
/// and display key, so no separate type key or binding check is needed.
///
/// Asserts (in order):
/// 1. Cap is scoped to this OU
/// 2. OU is Active (not Migrating)
/// 3. `P` has a slot (is enabled)
/// 4. OU execution is not paused
/// 5. SubOU is not controller-paused
/// 6. `P` is not frozen
/// 7. Cooldown for `P` has elapsed
///
/// Requires `Permit<P>`, so only `P`'s own module can mint a bypass ticket.
/// The cap sits in the shared vault and anyone can borrow it; the external
/// authorization check (Character ownership, token balance, ...) must live
/// next to `P` and run before the mint. A type whose payload constructor is
/// public cannot be minted from outside its module with a payload of the
/// caller's choosing.
///
/// For types with cooldown_ms = 0 prefer `ticket_from_cap_readonly`, which
/// leaves the OU untouched.
public fun ticket_from_cap<P: store>(
    cap: &ExternalExecutionCap<P>,
    ou: &mut OU,
    freeze: &EmergencyFreeze,
    metadata_ipfs: Option<String>,
    payload: P,
    _: Permit<P>,
    clock: &Clock,
    ctx: &mut TxContext,
): ExecutionTicket<P> {
    ou.check_version_mut();
    freeze.check_version();
    let ticket = ticket_from_cap_core(cap, ou, freeze, metadata_ipfs, payload, clock, false, ctx);
    ou.record_execution(type_name::with_defining_ids<P>(), clock.timestamp_ms());
    ticket
}

/// `ticket_from_cap` for types with cooldown_ms = 0, taking the OU by immutable
/// reference. The last-executed timestamp only feeds cooldown checks, so it is
/// not recorded and nothing on the OU is written; the OU can be an immutable
/// shared input that takes no write lock.
///
/// Requires `Permit<P>` (see `ticket_from_cap`).
/// Aborts with ECooldownRequiresMutableOU if the type's cooldown_ms > 0.
public fun ticket_from_cap_readonly<P: store>(
    cap: &ExternalExecutionCap<P>,
    ou: &OU,
    freeze: &EmergencyFreeze,
    metadata_ipfs: Option<String>,
    payload: P,
    _: Permit<P>,
    clock: &Clock,
    ctx: &mut TxContext,
): ExecutionTicket<P> {
    ou.check_version();
    freeze.check_version();
    ticket_from_cap_core(cap, ou, freeze, metadata_ipfs, payload, clock, true, ctx)
}

// === EnableBypassType / DisableBypassType ===
//
// The payload types live in the leaf modules `enable_bypass_type` and
// `disable_bypass_type` so `ou` can name them when seeding default slots.
// The handlers live here (not in armature_proposals) because they mint
// `ExternalExecutionCap<NewType>` via a `public(package)` constructor.
// Keeping the handler in the same Move package as the constructor prevents
// the privilege-escalation path that arises when any caller holding any
// `ExecutionRequest<Auth>` could mint a cap for an unrelated proposal type.

// === Constructors ===

/// Build an `EnableBypassType` payload. `type_name` must be
/// `std::type_name::with_defining_ids<NewType>()` for the type the board is
/// approving; the handler asserts the executor's `NewType` matches it.
public fun new_enable_bypass_type(
    type_key: std::ascii::String,
    type_name: TypeName,
    config: ProposalConfig,
): EnableBypassType {
    enable_bypass_type::new(type_key, type_name, config)
}

public fun new_disable_bypass_type(type_key: std::ascii::String, cap_id: ID): DisableBypassType {
    disable_bypass_type::new(type_key, cap_id)
}

// === Accessors ===

public fun enable_type_key(self: &EnableBypassType): std::ascii::String { self.type_key() }

public fun enable_type_name(self: &EnableBypassType): TypeName { self.type_name() }

public fun enable_config(self: &EnableBypassType): &ProposalConfig { self.config() }

public fun disable_type_key(self: &DisableBypassType): std::ascii::String { self.type_key() }

public fun disable_cap_id(self: &DisableBypassType): ID { self.cap_id() }

// === Handlers ===

/// Execute an `EnableBypassType` proposal: enable a proposal type AND mint
/// an `ExternalExecutionCap<NewType>` into the OU's `CapabilityVault`.
/// Subsequent submissions of type `NewType` can skip the vote by going
/// through `ticket_from_cap` with the cap.
///
/// `NewType` must be the type pinned in the payload (ETypeMismatch otherwise),
/// so the executor cannot register a different type than the board approved.
///
/// Enforces an 80% approval floor on the actual vote weights, because every
/// future submission under this type will execute without a vote.
public fun execute_enable_bypass_type<NewType: store>(
    ou: &mut OU,
    vault: &mut CapabilityVault,
    ticket: ExecutionTicket<EnableBypassType>,
    ctx: &mut TxContext,
) {
    ou.check_version_mut();
    vault.check_version_mut();
    ticket.check_ticket_version();
    assert!(ou.id() == ticket.ticket_ou_id(), EOUIdMismatch);
    assert!(vault.ou_id() == ou.id(), EVaultOUMismatch);

    assert_not_bypass_forbidden<NewType>();
    let floor = if (ou.is_staked()) {
        STAKED_ENABLE_BYPASS_APPROVAL_FLOOR_BPS
    } else {
        ENABLE_BYPASS_APPROVAL_FLOOR_BPS
    };
    assert_approval_floor_ticket(&ticket, floor);

    let payload = ticket.ticket_payload();
    let new_type = type_name::with_defining_ids<NewType>();
    assert!(new_type == payload.type_name(), ETypeMismatch);
    let display_key = payload.type_key();
    let config = *payload.config();

    // Enforce the composability–cooldown mutual exclusion before the config is
    // committed. A bypass type with cooldown_ms > 0 must not be composable.
    assert!(config.cooldown_ms() == 0 || !config.composable_allowed(), EComposableCooldownConflict);
    assert_bypass_safe_bits(config.permissions());
    assert_bypass_safe_scope(&config);

    if (ou.controller_cap_id().is_some()) {
        assert!(!ou::is_subou_blocked_type(&new_type), ESubOUBlockedType);
    };

    let req = ticket.ticket_request(enable_bypass_type::permit());
    ou.enable_proposal_type<NewType, EnableBypassType>(display_key, config, req);

    let cap = proposal::new_external_execution_cap<EnableBypassType, NewType>(req, ctx);
    let cap_id = object::id(&cap);
    vault.store_cap(cap, req);

    event::emit(BypassEnabled { ou_id: ou.id(), type_key: display_key, cap_id });

    ticket.discharge(enable_bypass_type::permit());
}

/// Execute a `DisableBypassType` proposal: extract the specified
/// `ExternalExecutionCap<NewType>` from the vault, destroy it, and remove
/// the proposal type's slot in one atomic step.
///
/// The payload's display key must match `NewType`'s slot (ETypeMismatch),
/// so the executor cannot disable a different type than the board approved.
public fun execute_disable_bypass_type<NewType: store>(
    ou: &mut OU,
    vault: &mut CapabilityVault,
    ticket: ExecutionTicket<DisableBypassType>,
) {
    ou.check_version_mut();
    vault.check_version_mut();
    ticket.check_ticket_version();
    assert!(ou.id() == ticket.ticket_ou_id(), EOUIdMismatch);
    assert!(vault.ou_id() == ou.id(), EVaultOUMismatch);

    let payload = ticket.ticket_payload();
    let display_key = payload.type_key();
    let cap_id = payload.cap_id();

    let name = type_name::with_defining_ids<NewType>();
    assert!(ou.is_type_name_enabled(&name), ETypeNotEnabled);
    assert!(ou.type_display_key_by_name(&name) == display_key, ETypeMismatch);

    let cap_ids = vault.ids_for_type<ExternalExecutionCap<NewType>>();
    assert!(cap_ids.contains(&cap_id), ECapNotFound);

    let req = ticket.ticket_request(disable_bypass_type::permit());
    let cap: ExternalExecutionCap<NewType> = vault.extract_cap(cap_id, req);
    proposal::destroy_external_execution_cap(cap, req);

    ou.disable_proposal_type<DisableBypassType>(name, req);

    event::emit(BypassDisabled { ou_id: ou.id(), type_key: display_key, cap_id });

    ticket.discharge(disable_bypass_type::permit());
}

// === Internal ===

/// Shared body of `ticket_from_cap` and `ticket_from_cap_readonly`: every check
/// and effect except recording the execution timestamp.
fun ticket_from_cap_core<P: store>(
    cap: &ExternalExecutionCap<P>,
    ou: &OU,
    freeze: &EmergencyFreeze,
    metadata_ipfs: Option<String>,
    payload: P,
    clock: &Clock,
    readonly: bool,
    ctx: &mut TxContext,
): ExecutionTicket<P> {
    proposal::assert_cap_for_ou(cap, ou.id());
    assert!(ou.status().is_active(), EOUNotActive);
    let name = type_name::with_defining_ids<P>();
    assert!(ou.is_type_name_enabled(&name), ETypeNotEnabled);
    assert!(!ou.is_execution_paused(), EExecutionPaused);
    assert!(!ou.is_controller_paused(), EControllerPaused);

    let display_key = ou.type_display_key_by_name(&name);
    let config = ou.type_config_by_name(&name);
    assert_bypass_safe_bits(config.permissions());
    assert_bypass_safe_scope(&config);
    freeze.assert_not_frozen<P>(ou.id(), clock);

    let now = clock.timestamp_ms();
    let cooldown_ms = ou.type_config_by_name(&name).cooldown_ms();
    assert!(!readonly || cooldown_ms == 0, ECooldownRequiresMutableOU);
    if (cooldown_ms > 0) {
        let last_executed = ou.last_executed_ms_by_name(&name);
        if (last_executed.is_some()) {
            let last = last_executed.destroy_some();
            assert!(now >= last + cooldown_ms, ECooldownActive);
        };
    };

    event::emit(ExternalExecutionCreated {
        ou_id: ou.id(),
        type_key: display_key,
        submitter: ctx.sender(),
    });

    let req = proposal::privileged_execute(
        ou.id(),
        display_key,
        ctx.sender(),
        metadata_ipfs,
        &payload,
        ou.type_config_by_name(&name).grant(),
        false,
        ou.min_version(),
        ctx,
    );

    proposal::new_ticket_external(req, payload)
}

/// Abort with EBypassForbiddenBits if `bits` holds any of `bypass_forbidden_bits`.
fun assert_bypass_safe_bits(bits: u64) {
    assert!(bits & bypass_forbidden_bits() == 0, EBypassForbiddenBits);
}

/// Abort with EBypassForbiddenScope if `config` may borrow any of
/// `bypass_forbidden_scope`.
fun assert_bypass_safe_scope(config: &ProposalConfig) {
    bypass_forbidden_scope().do!(|t| assert!(!config.may_borrow(&t), EBypassForbiddenScope));
}

/// Refuse to bypass-enable the bypass meta-types themselves.
fun assert_not_bypass_forbidden<NewType>() {
    let new_type = type_name::with_defining_ids<NewType>();
    assert!(new_type != type_name::with_defining_ids<EnableBypassType>(), ESelfBootstrapDenied);
    assert!(new_type != type_name::with_defining_ids<DisableBypassType>(), ESelfBootstrapDenied);
}

/// Approval floor check for Standalone (vote-path) tickets.
/// Requires a Standalone ticket — path check comes first with a clear error.
fun assert_approval_floor_ticket<P>(ticket: &ExecutionTicket<P>, floor_bps: u64) {
    assert!(ticket.ticket_is_standalone(), EApprovalFloorNotMet);
    let total = ticket.ticket_total_snapshot_weight();
    // Reject zero-weight proposals (vacuous floor pass).
    assert!(total > 0, EApprovalFloorNotMet);
    assert!(utils::gte_bps(ticket.ticket_yes_weight(), total, floor_bps), EApprovalFloorNotMet);
}
