/// Default configs for the delegation types (`delegation_ops`), as
/// `ProposalTypeInit`s to pass as `config_overrides` to an OU constructor or
/// to use as the config of an `EnableProposalType` vote.
///
/// Every type here holds an 80%-floor bit (TREASURY_WITHDRAW, VAULT_BORROW
/// or VAULT_EXTRACT), so 80% approval is the lowest the framework accepts.
///
/// Voting window. A vote on another OU's proposal only counts if it lands
/// before that proposal's deadline, and a staked OU's default window is 7
/// days. The vote type's own path (voting window, plus execution delay, plus
/// time to execute) must fit inside it:
///
/// | OU | CastDelegateVote | Time to cast |
/// |---|---|---|
/// | Board | majority, 80%, 2-day window, no delay | as soon as a majority signs |
/// | Staked | 10% turnout, 80%, 3-day window, no delay, early pass | 3 days, sooner on early pass |
///
/// A staked OU that needs to answer faster hands its delegate's vote to a
/// Board SubOU (`board_vote_type_init` on the SubOU, the vote moved with
/// `AssignDelegateVoter`) and keeps the stake itself, or redelegates its
/// stake to a delegate it trusts.
///
/// The types that move funds or the vote (join, stake, redelegate, unstake,
/// assign) keep the usual pace for each governance type: a Board majority,
/// or 10% turnout and a 1-day delay on a staked OU so holders see a decision
/// before it runs.
module armature_proposals::delegation_setup;

use armature::ou::{Self, ProposalTypeInit};
use armature::proposal::{Self, ProposalConfig};
use armature_proposals::assign_delegate_voter::AssignDelegateVoter;
use armature_proposals::cast_delegate_vote::CastDelegateVote;
use armature_proposals::join_as_delegate::JoinAsDelegate;
use armature_proposals::redelegate_stake::RedelegateStake;
use armature_proposals::stake_to_delegate::StakeToDelegate;
use armature_proposals::type_permissions;
use armature_proposals::unstake_to_treasury::UnstakeToTreasury;
use std::ascii::String;

/// More than half the board must vote: on a board of two or more, no single
/// member can pass a delegation type alone, and `submit_vote_execute` aborts.
const BOARD_MAJORITY_QUORUM: u16 = 5_001;
/// Staked turnout, the same as the framework's staked default.
const STAKED_QUORUM: u16 = 1_000;
const APPROVAL_THRESHOLD: u16 = 8_000;
const MANAGE_EXPIRY_MS: u64 = 604_800_000; // 7 days
const BOARD_VOTE_EXPIRY_MS: u64 = 172_800_000; // 2 days
const STAKED_VOTE_EXPIRY_MS: u64 = 259_200_000; // 3 days
const STAKED_MANAGE_DELAY_MS: u64 = 86_400_000; // 1 day

// === Board ===

/// Every delegation type for coin `T` on a Board OU. `coin_label` names `T`
/// in the display keys, e.g. "SUI" gives "JoinAsDelegate<SUI>". Enables
/// CastDelegateVote and AssignDelegateVoter too, so call it once per OU; for
/// a second coin use `board_stake_type_inits`.
public fun board_type_inits<T>(coin_label: String): vector<ProposalTypeInit> {
    let mut v = board_stake_type_inits<T>(coin_label);
    v.push_back(board_vote_type_init());
    v.push_back(board_assign_voter_type_init());
    v
}

/// The four types for coin `T` that move stake, on a Board OU: a majority of
/// the board, 80% approval, a 7-day window, no delay.
public fun board_stake_type_inits<T>(coin_label: String): vector<ProposalTypeInit> {
    stake_type_inits<T>(coin_label, board_manage_config())
}

/// CastDelegateVote on a Board OU: a majority of the board, 80% approval, a
/// 2-day window, no delay. Also the type a Board SubOU needs to vote with a
/// delegate its staked parent assigned to it.
public fun board_vote_type_init(): ProposalTypeInit {
    ou::new_type_init<CastDelegateVote>(b"CastDelegateVote".to_ascii_string(), board_vote_config())
}

/// AssignDelegateVoter on a Board OU, at the pace of the stake-moving types.
public fun board_assign_voter_type_init(): ProposalTypeInit {
    assign_voter_type_init(board_manage_config())
}

// === Staked ===

/// Every delegation type for coin `T` on a staked OU. Call once per OU; for
/// a second coin use `staked_stake_type_inits`.
public fun staked_type_inits<T>(coin_label: String): vector<ProposalTypeInit> {
    let mut v = staked_stake_type_inits<T>(coin_label);
    v.push_back(staked_vote_type_init());
    v.push_back(staked_assign_voter_type_init());
    v
}

/// The four types for coin `T` that move stake, on a staked OU: 10% turnout,
/// 80% approval, a 7-day window, a 1-day delay.
public fun staked_stake_type_inits<T>(coin_label: String): vector<ProposalTypeInit> {
    stake_type_inits<T>(coin_label, staked_manage_config())
}

/// CastDelegateVote on a staked OU: 10% turnout, 80% approval, a 3-day
/// window, no delay, early pass on.
public fun staked_vote_type_init(): ProposalTypeInit {
    ou::new_type_init<CastDelegateVote>(b"CastDelegateVote".to_ascii_string(), staked_vote_config())
}

/// AssignDelegateVoter on a staked OU, at the pace of the stake-moving types:
/// 10% turnout, 80% approval, a 7-day window, a 1-day delay.
public fun staked_assign_voter_type_init(): ProposalTypeInit {
    assign_voter_type_init(staked_manage_config())
}

// === Configs ===

/// Base config of the types that move stake on a Board OU (no bits).
public fun board_manage_config(): ProposalConfig {
    proposal::new_config(BOARD_MAJORITY_QUORUM, APPROVAL_THRESHOLD, 0, MANAGE_EXPIRY_MS, 0, 0)
}

/// CastDelegateVote's config on a Board OU, with its bits.
public fun board_vote_config(): ProposalConfig {
    vote_grant(
        proposal::new_config(
            BOARD_MAJORITY_QUORUM,
            APPROVAL_THRESHOLD,
            0,
            BOARD_VOTE_EXPIRY_MS,
            0,
            0,
        ),
    )
}

/// Base config of the types that move stake on a staked OU (no bits).
public fun staked_manage_config(): ProposalConfig {
    proposal::new_config(
        STAKED_QUORUM,
        APPROVAL_THRESHOLD,
        0,
        MANAGE_EXPIRY_MS,
        STAKED_MANAGE_DELAY_MS,
        0,
    )
}

/// CastDelegateVote's config on a staked OU, with its bits.
public fun staked_vote_config(): ProposalConfig {
    vote_grant(proposal::new_config(
        STAKED_QUORUM,
        APPROVAL_THRESHOLD,
        0,
        STAKED_VOTE_EXPIRY_MS,
        0,
        0,
    ).with_early_pass(true))
}

// === Internal ===

fun vote_grant(config: ProposalConfig): ProposalConfig {
    config.with_permissions(type_permissions::cast_delegate_vote())
}

fun assign_voter_type_init(base: ProposalConfig): ProposalTypeInit {
    ou::new_type_init<AssignDelegateVoter>(
        b"AssignDelegateVoter".to_ascii_string(),
        base.with_permissions(type_permissions::assign_delegate_voter()),
    )
}

/// The four stake-moving types for `T`, each on `base` with its own bits and
/// borrow scope.
fun stake_type_inits<T>(coin_label: String, base: ProposalConfig): vector<ProposalTypeInit> {
    vector[
        ou::new_type_init<JoinAsDelegate<T>>(
            key(b"JoinAsDelegate", coin_label),
            base.with_permissions(type_permissions::stake_from_treasury()),
        ),
        ou::new_type_init<StakeToDelegate<T>>(
            key(b"StakeToDelegate", coin_label),
            base.with_permissions(type_permissions::stake_from_treasury()),
        ),
        ou::new_type_init<RedelegateStake<T>>(
            key(b"RedelegateStake", coin_label),
            base
                .with_permissions(type_permissions::redelegate_stake())
                .with_borrow_scope(type_permissions::held_stake_scope<T>()),
        ),
        ou::new_type_init<UnstakeToTreasury<T>>(
            key(b"UnstakeToTreasury", coin_label),
            base.with_permissions(type_permissions::unstake_to_treasury()),
        ),
    ]
}

/// "<name><<label>>", e.g. "JoinAsDelegate<SUI>".
fun key(name: vector<u8>, label: String): String {
    let mut k = name.to_ascii_string();
    k.append(b"<".to_ascii_string());
    k.append(label);
    k.append(b">".to_ascii_string());
    k
}
