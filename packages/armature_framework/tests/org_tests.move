/// `armature::org`: the public constructors for a single configured OU and for
/// a top OU (Board or Staked) with Board Officers and Members SubOUs, and the
/// `tribe` constructors as wrappers over them.
#[test_only]
module armature::org_tests;

use armature::add_member::AddMember;
use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::create_subou::CreateSubOU;
use armature::emergency::FreezeAdminCap;
use armature::enable_proposal_type::EnableProposalType;
use armature::governance;
use armature::org;
use armature::ou::{Self, OU};
use armature::proposal::{Self, ProposalConfig};
use armature::set_board::SetBoard;
use armature::set_staked_params::SetStakedParams;
use armature::spawn_ou::SpawnOU;
use armature::tribe;
use armature::update_metadata::UpdateMetadata;
use armature::update_proposal_config::UpdateProposalConfig;
use std::string;
use sui::sui::SUI;
use sui::test_scenario::{Self as ts, Scenario};

const CREATOR: address = @0xA;
const TOP_MEMBER: address = @0xB;
const OFFICER_A: address = @0xC;
const OFFICER_B: address = @0xD;
const MEMBER_A: address = @0xE;
const MEMBER_B: address = @0xF;
const OFFICER_ADMIN: address = @0x10;
const MEMBER_ADMIN: address = @0x11;
const EXEC: address = @0xE0;

const HOUR: u64 = 3_600_000;
const DAY: u64 = 86_400_000;
const WEEK: u64 = 604_800_000;

public struct TestProposal has drop {}

// === Helpers ===

fun staked_init(): governance::GovernanceTypeInit {
    governance::init_staked<SUI>(100, 1, 1, vector[EXEC])
}

fun create_org(sc: &mut Scenario, top_gov: &governance::GovernanceTypeInit): (ID, ID, ID) {
    sc.next_tx(CREATOR);
    org::create_org_configured(
        top_gov,
        vector[OFFICER_A, OFFICER_B],
        vector[MEMBER_A, MEMBER_B],
        string::utf8(b"Top"),
        string::utf8(b"Officers"),
        string::utf8(b"Members"),
        string::utf8(b"top"),
        string::utf8(b"officers"),
        string::utf8(b"members"),
        OFFICER_ADMIN,
        MEMBER_ADMIN,
        vector[],
        vector[],
        vector[],
        sc.ctx(),
    )
}

fun create_tribe(sc: &mut Scenario): (ID, ID, ID) {
    sc.next_tx(CREATOR);
    tribe::create_tribe(
        vector[CREATOR, TOP_MEMBER],
        vector[OFFICER_A, OFFICER_B],
        vector[MEMBER_A, MEMBER_B],
        string::utf8(b"Top"),
        string::utf8(b"Officers"),
        string::utf8(b"Members"),
        string::utf8(b"top"),
        string::utf8(b"officers"),
        string::utf8(b"members"),
        OFFICER_ADMIN,
        MEMBER_ADMIN,
        sc.ctx(),
    )
}

/// The ID of the OU that the single SubOUControl in `owner`'s vault controls.
fun controlled_subou(sc: &mut Scenario, owner: ID): ID {
    sc.next_tx(CREATOR);
    let ou = sc.take_shared_by_id<OU>(owner);
    let vault_id = ou.capability_vault_id();
    ts::return_shared(ou);
    let mut vault = sc.take_shared_by_id<CapabilityVault>(vault_id);
    let ids = vault.ids_for_type<SubOUControl>();
    assert!(ids.length() == 1);
    let req = proposal::new_execution_request_for_testing<TestProposal>(
        vault.ou_id(),
        object::id_from_address(@0xBEEF),
    ).with_borrow_scope_for_testing(vector[std::type_name::with_defining_ids<SubOUControl>()]);
    let (ctrl, loan) = vault.loan_cap<SubOUControl, TestProposal>(ids[0], &req);
    let subou = ctrl.subou_id();
    vault.return_cap(ctrl, loan);
    proposal::consume(req);
    ts::return_shared(vault);
    subou
}

fun config_of<P>(ou: &OU): Option<ProposalConfig> {
    if (ou.is_type_enabled<P>()) option::some(ou.type_config<P>()) else option::none()
}

/// The same configs for the same types, on two OUs.
fun assert_same_slots(a: &OU, b: &OU) {
    assert!(config_of<AddMember>(a) == config_of<AddMember>(b));
    assert!(config_of<SetBoard>(a) == config_of<SetBoard>(b));
    assert!(config_of<CreateSubOU>(a) == config_of<CreateSubOU>(b));
    assert!(config_of<SpawnOU>(a) == config_of<SpawnOU>(b));
    assert!(config_of<UpdateMetadata>(a) == config_of<UpdateMetadata>(b));
    assert!(config_of<EnableProposalType>(a) == config_of<EnableProposalType>(b));
    assert!(config_of<UpdateProposalConfig>(a) == config_of<UpdateProposalConfig>(b));
    assert!(config_of<SetStakedParams>(a) == config_of<SetStakedParams>(b));
}

// === create_configured ===

#[test]
fun create_configured_applies_staked_overrides() {
    let mut sc = ts::begin(CREATOR);
    let ou_id = org::create_configured(
        &staked_init(),
        string::utf8(b"Configured"),
        string::utf8(b""),
        vector[
            ou::new_type_init<UpdateMetadata>(
                b"CharterUpdate".to_ascii_string(),
                proposal::new_config(1_000, 5_000, 0, HOUR, 0, 0).with_early_pass(true),
            ),
        ],
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    let ou = sc.take_shared_by_id<OU>(ou_id);
    assert!(ou.is_staked());
    assert!(ou.governance().staked_scope() == ou_id);
    let meta = ou.type_config<UpdateMetadata>();
    assert!(meta.early_pass() && meta.execution_delay_ms() == 0 && meta.expiry_ms() == HOUR);
    ts::return_shared(ou);
    // Every companion object is shared, including the vault.
    let vault = sc.take_shared<CapabilityVault>();
    ts::return_shared(vault);
    sc.end();
}

#[test, expected_failure(abort_code = ou::EStakedAdminFloor)]
fun create_configured_refuses_staked_admin_below_floor() {
    let mut sc = ts::begin(CREATOR);
    org::create_configured(
        &staked_init(),
        string::utf8(b"Configured"),
        string::utf8(b""),
        vector[
            ou::new_type_init<UpdateProposalConfig>(
                b"UpdateProposalConfig".to_ascii_string(),
                proposal::new_config(1_000, 8_000, 0, WEEK, 2 * DAY, 0),
            ),
        ],
        sc.ctx(),
    );
    sc.end();
}

#[test, expected_failure(abort_code = ou::EWrongGovernanceType)]
fun create_configured_refuses_roster_type_on_staked() {
    let mut sc = ts::begin(CREATOR);
    org::create_configured(
        &staked_init(),
        string::utf8(b"Configured"),
        string::utf8(b""),
        vector[
            ou::new_type_init<AddMember>(
                b"AddMember".to_ascii_string(),
                proposal::new_config(5_000, 5_000, 0, WEEK, 0, 0),
            ),
        ],
        sc.ctx(),
    );
    sc.end();
}

#[test, expected_failure(abort_code = ou::EComposableCooldownConflict)]
/// AddMember is composable by default. An override that adds a cooldown keeps
/// it composable, which the vote paths refuse, so the constructor does too.
fun create_configured_refuses_cooldown_on_a_composable_type() {
    let mut sc = ts::begin(CREATOR);
    org::create_configured(
        &governance::init_board(vector[CREATOR]),
        string::utf8(b"Configured"),
        string::utf8(b""),
        vector[
            ou::new_type_init<AddMember>(
                b"AddMember".to_ascii_string(),
                proposal::new_config(5_000, 5_000, 0, WEEK, 0, DAY),
            ),
        ],
        sc.ctx(),
    );
    sc.end();
}

#[test]
fun create_configured_board_matches_ou_create() {
    let mut sc = ts::begin(CREATOR);
    let gov = governance::init_board(vector[CREATOR]);
    let a = org::create_configured(
        &gov,
        string::utf8(b"A"),
        string::utf8(b""),
        vector[],
        sc.ctx(),
    );
    let b = ou::create(&gov, string::utf8(b"B"), string::utf8(b""), sc.ctx());
    sc.next_tx(CREATOR);
    let ou_a = sc.take_shared_by_id<OU>(a);
    let ou_b = sc.take_shared_by_id<OU>(b);
    assert!(!ou_a.is_staked());
    assert_same_slots(&ou_a, &ou_b);
    ts::return_shared(ou_a);
    ts::return_shared(ou_b);
    sc.end();
}

// === create_org_configured ===

#[test]
fun staked_org_has_staked_top_and_board_subous_wired() {
    let mut sc = ts::begin(CREATOR);
    let (top, officers, members) = create_org(&mut sc, &staked_init());
    sc.next_tx(CREATOR);
    {
        let top_ou = sc.take_shared_by_id<OU>(top);
        let off_ou = sc.take_shared_by_id<OU>(officers);
        let mem_ou = sc.take_shared_by_id<OU>(members);
        // A staked top OU takes its own ID as its scope.
        assert!(top_ou.is_staked());
        assert!(top_ou.governance().staked_scope() == top);
        assert!(top_ou.is_type_enabled<SetStakedParams>());
        assert!(!top_ou.is_type_enabled<AddMember>());
        // The SubOUs are Board, with the given members.
        assert!(!off_ou.is_staked() && !mem_ou.is_staked());
        assert!(off_ou.governance().member_count() == 2);
        assert!(off_ou.is_governance_member(OFFICER_A));
        assert!(mem_ou.is_governance_member(MEMBER_B));
        assert!(off_ou.controller_cap_id().is_some());
        assert!(mem_ou.controller_cap_id().is_some());
        ts::return_shared(top_ou);
        ts::return_shared(off_ou);
        ts::return_shared(mem_ou);
    };
    assert!(controlled_subou(&mut sc, top) == officers);
    assert!(controlled_subou(&mut sc, officers) == members);
    sc.end();
}

#[test]
fun board_org_matches_tribe() {
    let mut sc = ts::begin(CREATOR);
    let (t_top, t_off, t_mem) = create_tribe(&mut sc);
    let (o_top, o_off, o_mem) = create_org(
        &mut sc,
        &governance::init_board(vector[CREATOR, TOP_MEMBER]),
    );
    sc.next_tx(CREATOR);
    let pairs = vector[vector[t_top, o_top], vector[t_off, o_off], vector[t_mem, o_mem]];
    let mut i = 0;
    while (i < 3) {
        let a = sc.take_shared_by_id<OU>(pairs[i][0]);
        let b = sc.take_shared_by_id<OU>(pairs[i][1]);
        assert!(!a.is_staked() && !b.is_staked());
        assert!(a.governance().member_count() == b.governance().member_count());
        assert!(a.controller_cap_id().is_some() == b.controller_cap_id().is_some());
        assert_same_slots(&a, &b);
        ts::return_shared(a);
        ts::return_shared(b);
        i = i + 1;
    };
    assert!(controlled_subou(&mut sc, o_top) == o_off);
    assert!(controlled_subou(&mut sc, o_off) == o_mem);
    sc.end();
}

#[test, expected_failure(abort_code = ou::EStakedAdminFloor)]
fun staked_org_top_overrides_meet_staked_floors() {
    let mut sc = ts::begin(CREATOR);
    sc.next_tx(CREATOR);
    org::create_org_configured(
        &staked_init(),
        vector[OFFICER_A],
        vector[MEMBER_A],
        string::utf8(b"Top"),
        string::utf8(b"Officers"),
        string::utf8(b"Members"),
        string::utf8(b""),
        string::utf8(b""),
        string::utf8(b""),
        OFFICER_ADMIN,
        MEMBER_ADMIN,
        vector[
            ou::new_type_init<EnableProposalType>(
                b"EnableProposalType".to_ascii_string(),
                proposal::new_config(1_000, 8_000, 0, WEEK, 2 * DAY, 0),
            ),
        ],
        vector[],
        vector[],
        sc.ctx(),
    );
    sc.end();
}

// === create_configured_with_subous ===

const SUBOU_ADMIN: address = @0x12;

/// Every SubOU `owner`'s vault controls, in no particular order.
fun controlled_subous(sc: &mut Scenario, owner: ID): vector<ID> {
    sc.next_tx(CREATOR);
    let ou = sc.take_shared_by_id<OU>(owner);
    let vault_id = ou.capability_vault_id();
    ts::return_shared(ou);
    let mut vault = sc.take_shared_by_id<CapabilityVault>(vault_id);
    let ids = vault.ids_for_type<SubOUControl>();
    let req = proposal::new_execution_request_for_testing<TestProposal>(
        vault.ou_id(),
        object::id_from_address(@0xBEEF),
    ).with_borrow_scope_for_testing(vector[std::type_name::with_defining_ids<SubOUControl>()]);
    let mut subous = vector[];
    ids.do!(|id| {
        let (ctrl, loan) = vault.loan_cap<SubOUControl, TestProposal>(id, &req);
        subous.push_back(ctrl.subou_id());
        vault.return_cap(ctrl, loan);
    });
    proposal::consume(req);
    ts::return_shared(vault);
    subous
}

/// The OUs whose FreezeAdminCaps `holder` owns.
fun freeze_caps_of(sc: &mut Scenario, holder: address): vector<ID> {
    sc.next_tx(holder);
    let mut ous = vector[];
    ts::ids_for_address<FreezeAdminCap>(holder).do!(|id| {
        let cap = sc.take_from_address_by_id<FreezeAdminCap>(holder, id);
        ous.push_back(cap.admin_cap_ou_id());
        ts::return_to_address(holder, cap);
    });
    ous
}

fun subou_spec(
    name: vector<u8>,
    board: vector<address>,
    overrides: vector<ou::ProposalTypeInit>,
): ou::CreateConfiguredSubOU {
    ou::new_create_configured_subou(
        string::utf8(name),
        board,
        string::utf8(b""),
        overrides,
    )
}

fun create_with_subous(
    sc: &mut Scenario,
    gov: &governance::GovernanceTypeInit,
    subous: vector<ou::CreateConfiguredSubOU>,
): (ID, vector<ID>) {
    sc.next_tx(CREATOR);
    org::create_configured_with_subous(
        gov,
        string::utf8(b"Top"),
        string::utf8(b"top"),
        vector[],
        subous,
        SUBOU_ADMIN,
        sc.ctx(),
    )
}

#[test]
fun with_subous_top_controls_each_subou() {
    let mut sc = ts::begin(CREATOR);
    let charter = proposal::new_config(1, 5_000, 0, DAY, 0, 0);
    let (top, subous) = create_with_subous(
        &mut sc,
        &governance::init_board(vector[CREATOR, TOP_MEMBER]),
        vector[
            subou_spec(
                b"Developers",
                vector[OFFICER_A, OFFICER_B],
                vector[
                    ou::new_type_init<UpdateMetadata>(b"CharterUpdate".to_ascii_string(), charter),
                ],
            ),
            subou_spec(b"Currency", vector[MEMBER_A], vector[]),
        ],
    );
    assert!(subous.length() == 2);

    // Both SubOUs hang directly off the top OU's vault.
    let controlled = controlled_subous(&mut sc, top);
    assert!(controlled.length() == 2);
    assert!(controlled.contains(&subous[0]) && controlled.contains(&subous[1]));

    sc.next_tx(CREATOR);
    {
        let top_ou = sc.take_shared_by_id<OU>(top);
        let dev = sc.take_shared_by_id<OU>(subous[0]);
        let cur = sc.take_shared_by_id<OU>(subous[1]);
        assert!(top_ou.controller_cap_id().is_none());
        assert!(top_ou.governance().member_count() == 2);
        // In `subous` order, each with its own board and overrides.
        assert!(dev.is_governance_member(OFFICER_A) && dev.is_governance_member(OFFICER_B));
        assert!(!dev.is_governance_member(CREATOR));
        assert!(dev.type_config<UpdateMetadata>().quorum() == 1);
        assert!(cur.governance().member_count() == 1 && cur.is_governance_member(MEMBER_A));
        assert!(cur.type_config<UpdateMetadata>().quorum() != 1);
        // SubOU defaults: no hierarchy types.
        assert!(!dev.is_type_enabled<CreateSubOU>() && !dev.is_type_enabled<SpawnOU>());
        assert!(dev.controller_cap_id().is_some() && cur.controller_cap_id().is_some());
        assert!(dev.controller_cap_id() != cur.controller_cap_id());
        ts::return_shared(top_ou);
        ts::return_shared(dev);
        ts::return_shared(cur);
    };

    // The sender holds the top OU's freeze cap; SUBOU_ADMIN holds the SubOUs'.
    assert!(freeze_caps_of(&mut sc, CREATOR) == vector[top]);
    let sub_caps = freeze_caps_of(&mut sc, SUBOU_ADMIN);
    assert!(sub_caps.length() == 2);
    assert!(sub_caps.contains(&subous[0]) && sub_caps.contains(&subous[1]));
    sc.end();
}

#[test]
fun with_subous_staked_top_gets_board_subous() {
    let mut sc = ts::begin(CREATOR);
    let (top, subous) = create_with_subous(
        &mut sc,
        &staked_init(),
        vector[subou_spec(b"Developers", vector[OFFICER_A], vector[])],
    );
    assert!(controlled_subous(&mut sc, top) == subous);
    sc.next_tx(CREATOR);
    let top_ou = sc.take_shared_by_id<OU>(top);
    let dev = sc.take_shared_by_id<OU>(subous[0]);
    assert!(top_ou.is_staked() && top_ou.governance().staked_scope() == top);
    assert!(!dev.is_staked() && dev.is_governance_member(OFFICER_A));
    ts::return_shared(top_ou);
    ts::return_shared(dev);
    sc.end();
}

#[test]
fun with_no_subous_matches_create_configured() {
    let mut sc = ts::begin(CREATOR);
    let gov = governance::init_board(vector[CREATOR, TOP_MEMBER]);
    let (top, subous) = create_with_subous(&mut sc, &gov, vector[]);
    assert!(subous.is_empty());
    assert!(controlled_subous(&mut sc, top).is_empty());
    sc.next_tx(CREATOR);
    let single = org::create_configured(
        &gov,
        string::utf8(b"Single"),
        string::utf8(b""),
        vector[],
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    let a = sc.take_shared_by_id<OU>(top);
    let b = sc.take_shared_by_id<OU>(single);
    assert_same_slots(&a, &b);
    ts::return_shared(a);
    ts::return_shared(b);
    sc.end();
}

#[test, expected_failure(abort_code = ou::EBlockedProposalType)]
fun with_subous_refuses_a_blocked_type_on_a_subou() {
    let mut sc = ts::begin(CREATOR);
    create_with_subous(
        &mut sc,
        &governance::init_board(vector[CREATOR]),
        vector[
            subou_spec(
                b"Developers",
                vector[OFFICER_A],
                vector[
                    ou::new_type_init<CreateSubOU>(
                        b"CreateSubOU".to_ascii_string(),
                        proposal::new_config(5_000, 8_000, 0, WEEK, 0, 0),
                    ),
                ],
            ),
        ],
    );
    sc.end();
}

#[test, expected_failure(abort_code = ou::EStakedAdminFloor)]
fun with_subous_staked_top_overrides_meet_staked_floors() {
    let mut sc = ts::begin(CREATOR);
    sc.next_tx(CREATOR);
    org::create_configured_with_subous(
        &staked_init(),
        string::utf8(b"Top"),
        string::utf8(b""),
        vector[
            ou::new_type_init<EnableProposalType>(
                b"EnableProposalType".to_ascii_string(),
                proposal::new_config(1_000, 8_000, 0, WEEK, 2 * DAY, 0),
            ),
        ],
        vector[subou_spec(b"Developers", vector[OFFICER_A], vector[])],
        SUBOU_ADMIN,
        sc.ctx(),
    );
    sc.end();
}
