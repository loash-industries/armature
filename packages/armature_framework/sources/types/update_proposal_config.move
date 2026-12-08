module armature::update_proposal_config;

use armature::proposal;
use std::internal::{Self, Permit};
use std::type_name::TypeName;

/// Update one or more ProposalConfig fields for a given proposal type.
/// Fields set to none are left unchanged. `permissions`, `borrow_scope` and
/// `borrow_ids` are set with `with_permissions` / `with_borrow_scope` /
/// `with_borrow_ids`; changing any of them is subject to the grant rules in
/// `ou::update_proposal_config`.
/// When targeting UpdateProposalConfig itself, the handler enforces
/// an 80% super-majority approval floor at execution time.
public struct UpdateProposalConfig has drop, store {
    target_type_key: std::ascii::String,
    quorum: Option<u16>,
    approval_threshold: Option<u16>,
    propose_threshold: Option<u64>,
    expiry_ms: Option<u64>,
    execution_delay_ms: Option<u64>,
    cooldown_ms: Option<u64>,
    composable_allowed: Option<bool>,
    permissions: Option<u64>,
    borrow_scope: Option<vector<TypeName>>,
    /// Staked OUs: whether the target type may pass early. None leaves the
    /// target's value unchanged.
    early_pass: Option<bool>,
    /// The target type's borrow IDs (see `proposal::ProposalConfig`). None
    /// leaves them unchanged; Some(vector[]) clears the ID restriction.
    borrow_ids: Option<vector<ID>>,
}

// === Constructor ===

public fun new(
    target_type_key: std::ascii::String,
    quorum: Option<u16>,
    approval_threshold: Option<u16>,
    propose_threshold: Option<u64>,
    expiry_ms: Option<u64>,
    execution_delay_ms: Option<u64>,
    cooldown_ms: Option<u64>,
    composable_allowed: Option<bool>,
): UpdateProposalConfig {
    UpdateProposalConfig {
        target_type_key,
        quorum,
        approval_threshold,
        propose_threshold,
        expiry_ms,
        execution_delay_ms,
        cooldown_ms,
        composable_allowed,
        permissions: option::none(),
        borrow_scope: option::none(),
        early_pass: option::none(),
        borrow_ids: option::none(),
    }
}

/// Also replace the target type's permission bits with `bits`.
public fun with_permissions(mut self: UpdateProposalConfig, bits: u64): UpdateProposalConfig {
    self.permissions = option::some(bits);
    self
}

/// Also set whether the target type may pass early (staked OUs).
public fun with_early_pass(mut self: UpdateProposalConfig, allowed: bool): UpdateProposalConfig {
    self.early_pass = option::some(allowed);
    self
}

/// Also replace the target type's borrow scope with `scope`.
public fun with_borrow_scope(
    mut self: UpdateProposalConfig,
    scope: vector<TypeName>,
): UpdateProposalConfig {
    self.borrow_scope = option::some(scope);
    self
}

/// Also replace the target type's borrow IDs with `ids`. An empty vector
/// clears the ID restriction, leaving only the borrow scope. Aborts like
/// `ProposalConfig::with_borrow_ids` (proposal::ETooManyBorrowIds,
/// proposal::EDuplicateBorrowId), so a list the handler would refuse cannot
/// be submitted and voted on.
public fun with_borrow_ids(mut self: UpdateProposalConfig, ids: vector<ID>): UpdateProposalConfig {
    proposal::assert_valid_borrow_ids(&ids);
    self.borrow_ids = option::some(ids);
    self
}

/// Drop the permission, borrow-scope and borrow-ID fields, so executing the
/// payload leaves the target's grant unchanged. composite stores its
/// UpdateProposalConfig steps this way (see
/// `composite::add_update_proposal_config_step`).
public(package) fun without_grant(mut self: UpdateProposalConfig): UpdateProposalConfig {
    self.permissions = option::none();
    self.borrow_scope = option::none();
    self.borrow_ids = option::none();
    self
}

// === Accessors ===

public fun target_type_key(self: &UpdateProposalConfig): std::ascii::String { self.target_type_key }

public fun quorum(self: &UpdateProposalConfig): Option<u16> { self.quorum }

public fun approval_threshold(self: &UpdateProposalConfig): Option<u16> { self.approval_threshold }

public fun propose_threshold(self: &UpdateProposalConfig): Option<u64> { self.propose_threshold }

public fun expiry_ms(self: &UpdateProposalConfig): Option<u64> { self.expiry_ms }

public fun execution_delay_ms(self: &UpdateProposalConfig): Option<u64> { self.execution_delay_ms }

public fun cooldown_ms(self: &UpdateProposalConfig): Option<u64> { self.cooldown_ms }

public fun composable_allowed(self: &UpdateProposalConfig): Option<bool> { self.composable_allowed }

public fun permissions(self: &UpdateProposalConfig): Option<u64> { self.permissions }

public fun borrow_scope(self: &UpdateProposalConfig): Option<vector<TypeName>> {
    self.borrow_scope
}

public fun early_pass(self: &UpdateProposalConfig): Option<bool> { self.early_pass }

public fun borrow_ids(self: &UpdateProposalConfig): Option<vector<ID>> { self.borrow_ids }

// === Handler authority ===

/// `Permit<UpdateProposalConfig>` for this package's handler: the only way to spend or close
/// an `ExecutionTicket<UpdateProposalConfig>` (see `proposal::ticket_request`).
public(package) fun permit(): Permit<UpdateProposalConfig> { internal::permit() }
