/// The permission bits each armature_proposals payload type needs, for the
/// config that enables it: a `ProposalTypeInit` override at OU creation, or
/// the config in an `EnableProposalType` / `EnableBypassType` payload. A type
/// enabled without them aborts with `proposal::EPermissionDenied` when its
/// handler runs. Configs holding an 80% bit (see `ou::permission_floor`)
/// need `approval_threshold >= 8000`.
///
/// Framework types (`armature::types`) are not listed: their bits are fixed
/// by `ou::framework_permissions`.
module armature_proposals::type_permissions;

use armature::capability_vault::SubOUControl;
use armature::permissions;
use armature_staking::staking::HeldStake;
use std::type_name::{Self, TypeName};
use sui::coin::{DenyCapV2, TreasuryCap};
use sui::package::UpgradeCap;

/// SendCoin<T>, SendCoinToOU<T>, SendSmallPayment<T>: they withdraw from the treasury.
public fun treasury_spend(): u64 { permissions::treasury_withdraw() }

/// AdoptCurrency<T>: stores the TreasuryCap in the capability vault.
public fun adopt_currency(): u64 { permissions::vault_store() }

/// MintCoin<T>, MintAllowance<T>: borrow the TreasuryCap mutably to mint.
public fun mint(): u64 { permissions::vault_borrow() }

/// Borrow scope for MintCoin<T>, MintAllowance<T>, BurnCoin<T>: only
/// `TreasuryCap<T>`, so a type minting one coin cannot reach any other cap.
public fun currency_scope<T>(): vector<TypeName> {
    vector[type_name::with_defining_ids<TreasuryCap<T>>()]
}

/// ConfigureMintAllowance<T>: writes only its own type-state, so no bits.
public fun configure_mint_allowance(): u64 { 0 }

/// BurnCoin<T>: withdraws the coins and borrows the TreasuryCap to burn them.
public fun burn_coin(): u64 { permissions::treasury_withdraw() | permissions::vault_borrow() }

/// ReturnCurrencyCap<T>: extracts the TreasuryCap.
public fun return_currency_cap(): u64 { permissions::vault_extract() }

/// DenyAddresses<T>, UndenyAddresses<T>, PauseCoin<T>, UnpauseCoin<T>: borrow
/// the DenyCapV2 mutably to change the deny list.
public fun deny_list(): u64 { permissions::vault_borrow() }

/// Borrow scope for DenyAddresses<T>, UndenyAddresses<T>, PauseCoin<T> and
/// UnpauseCoin<T>: only `DenyCapV2<T>`, so a type managing one coin's deny
/// list cannot reach any other cap.
public fun deny_cap_scope<T>(): vector<TypeName> {
    vector[type_name::with_defining_ids<DenyCapV2<T>>()]
}

/// AdoptUpgradeCap: stores the UpgradeCap in the capability vault.
public fun adopt_upgrade_cap(): u64 { permissions::vault_store() }

/// AdoptCap: stores any cap, a SubOUControl included, in the capability vault.
public fun adopt_cap(): u64 { permissions::vault_store() }

/// ReleaseCap: extracts one cap from the capability vault and sends it to an
/// address.
public fun release_cap(): u64 { permissions::vault_extract() }

/// ProposeUpgrade: loans the UpgradeCap.
public fun propose_upgrade(): u64 { permissions::vault_borrow() }

/// Borrow scope for ProposeUpgrade: only `UpgradeCap`.
public fun propose_upgrade_scope(): vector<TypeName> {
    vector[type_name::with_defining_ids<UpgradeCap>()]
}

/// TransferCapToSubOU: extracts the cap and hands it to the SubOU's vault.
public fun transfer_cap_to_subou(): u64 { permissions::vault_extract() }

/// ReclaimCapFromSubOU: loans the SubOUControl and stores the reclaimed cap.
public fun reclaim_cap_from_subou(): u64 {
    permissions::vault_borrow() | permissions::vault_store()
}

/// PauseSubOUExecution, UnpauseSubOUExecution, ControllerBatchAddMembers,
/// ControllerBatchRemoveMembers: loan the SubOUControl; the SubOU-side
/// change runs on a privileged request.
public fun subou_control(): u64 { permissions::vault_borrow() }

/// Borrow scope for ReclaimCapFromSubOU, PauseSubOUExecution,
/// UnpauseSubOUExecution, ControllerBatchAddMembers and
/// ControllerBatchRemoveMembers: only `SubOUControl`.
public fun subou_control_scope(): vector<TypeName> {
    vector[type_name::with_defining_ids<SubOUControl>()]
}

/// JoinAsDelegate<T>, StakeToDelegate<T>: withdraw from the treasury and
/// store the held stake (and, for JoinAsDelegate, the held cap) in the vault.
public fun stake_from_treasury(): u64 {
    permissions::treasury_withdraw() | permissions::vault_store()
}

/// RedelegateStake<T>: borrow the held stake mutably to point it elsewhere.
public fun redelegate_stake(): u64 { permissions::vault_borrow() }

/// Borrow scope for RedelegateStake<T>: only `HeldStake<T>`.
public fun held_stake_scope<T>(): vector<TypeName> {
    vector[type_name::with_defining_ids<HeldStake<T>>()]
}

/// UnstakeToTreasury<T>: extract the held stake; the tokens go back to the
/// treasury by a permissionless deposit.
public fun unstake_to_treasury(): u64 { permissions::vault_extract() }

/// CastDelegateVote: vote with the weight of the stake the vault holds. No
/// object is borrowed (the OU's delegate is bound to it, with no cap); the
/// handler asserts the bit so the type keeps its 80% floor.
public fun cast_delegate_vote(): u64 { permissions::vault_borrow() }

/// AssignDelegateVoter: move who votes with the OU's bound delegate, as
/// TransferCapToSubOU moves a cap. The handler asserts the bit so the type
/// keeps its 80% floor.
public fun assign_delegate_voter(): u64 { permissions::vault_extract() }
