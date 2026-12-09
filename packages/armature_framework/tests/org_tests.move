/// `armature::org`: the public constructors for a single configured OU and for
/// a top OU (Board or Staked) with Board Officers and Members SubOUs, the
/// `tribe` constructors as wrappers over them, and `OrgBuilder`.
#[test_only]
module armature::org_tests;

use armature::add_member::AddMember;
use armature::board_voting;
use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::composite_payload::CompositePayload;
use armature::create_subou::CreateSubOU;
use armature::disable_proposal_type::DisableProposalType;
use armature::emergency::{EmergencyFreeze, FreezeAdminCap};
use armature::enable_proposal_type::EnableProposalType;
use armature::governance;
use armature::lifecycle_ops;
use armature::org;
use armature::ou::{Self, OU};
use armature::proposal::{Self, ProposalConfig};
use armature::set_board::SetBoard;
use armature::set_staked_params::SetStakedParams;
use armature::spawn_ou::SpawnOU;
use armature::spin_out_subou::{Self, SpinOutSubOU};
use armature::tribe;
use armature::update_metadata::UpdateMetadata;
use armature::update_proposal_config::UpdateProposalConfig;
use std::string;
use sui::clock;
use sui::event;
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

// === OrgBuilder ===

const TOP_ADMIN: address = @0x12;
const SUBOU_ADMIN: address = @0x13;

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

fun begin_board(sc: &mut Scenario, overrides: vector<ou::ProposalTypeInit>): (org::OrgBuilder, ID) {
    sc.next_tx(CREATOR);
    org::begin(
        &governance::init_board(vector[CREATOR, TOP_MEMBER]),
        string::utf8(b"Top"),
        string::utf8(b"top"),
        overrides,
        TOP_ADMIN,
        sc.ctx(),
    )
}

fun add(
    sc: &mut Scenario,
    b: &mut org::OrgBuilder,
    parent: ID,
    name: vector<u8>,
    board: vector<address>,
    overrides: vector<ou::ProposalTypeInit>,
): ID {
    b.add_subou(
        parent,
        board,
        string::utf8(name),
        string::utf8(b""),
        overrides,
        option::some(SUBOU_ADMIN),
        sc.ctx(),
    )
}

fun spin_out_init(): ou::ProposalTypeInit {
    ou::new_type_init<SpinOutSubOU>(
        b"SpinOutSubOU".to_ascii_string(),
        proposal::new_config(5_000, 10_000, 0, WEEK, 0, 0),
    )
}

#[test]
fun builder_top_only_matches_create_configured() {
    let mut sc = ts::begin(CREATOR);
    let (b, top) = begin_board(&mut sc, vector[]);
    assert!(b.top_id() == top);
    assert!(b.finish() == top);
    assert!(controlled_subous(&mut sc, top).is_empty());

    sc.next_tx(CREATOR);
    let single = org::create_configured(
        &governance::init_board(vector[CREATOR, TOP_MEMBER]),
        string::utf8(b"Single"),
        string::utf8(b""),
        vector[],
        sc.ctx(),
    );
    sc.next_tx(CREATOR);
    let a = sc.take_shared_by_id<OU>(top);
    let c = sc.take_shared_by_id<OU>(single);
    assert_same_slots(&a, &c);
    assert!(a.controller_cap_id().is_none());
    ts::return_shared(a);
    ts::return_shared(c);
    // The top OU's freeze cap goes to `freeze_admin`, not the sender.
    assert!(freeze_caps_of(&mut sc, TOP_ADMIN) == vector[top]);
    sc.end();
}

#[test]
fun builder_peer_subous_hang_off_the_top_vault() {
    let mut sc = ts::begin(CREATOR);
    let charter = proposal::new_config(1, 5_000, 0, DAY, 0, 0);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    let dev = add(
        &mut sc,
        &mut b,
        top,
        b"Developers",
        vector[OFFICER_A, OFFICER_B],
        vector[ou::new_type_init<UpdateMetadata>(b"CharterUpdate".to_ascii_string(), charter)],
    );
    let cur = add(&mut sc, &mut b, top, b"Currency", vector[MEMBER_A], vector[]);
    b.finish();

    let controlled = controlled_subous(&mut sc, top);
    assert!(controlled.length() == 2);
    assert!(controlled.contains(&dev) && controlled.contains(&cur));
    assert!(controlled_subous(&mut sc, dev).is_empty());

    sc.next_tx(CREATOR);
    {
        let top_ou = sc.take_shared_by_id<OU>(top);
        let dev_ou = sc.take_shared_by_id<OU>(dev);
        let cur_ou = sc.take_shared_by_id<OU>(cur);
        assert!(top_ou.controller_cap_id().is_none());
        assert!(dev_ou.is_governance_member(OFFICER_A) && dev_ou.is_governance_member(OFFICER_B));
        assert!(!dev_ou.is_governance_member(CREATOR));
        assert!(dev_ou.type_config<UpdateMetadata>().quorum() == 1);
        assert!(cur_ou.governance().member_count() == 1);
        assert!(cur_ou.type_config<UpdateMetadata>().quorum() != 1);
        // SubOU defaults: no hierarchy types.
        assert!(!dev_ou.is_type_enabled<CreateSubOU>() && !dev_ou.is_type_enabled<SpawnOU>());
        assert!(dev_ou.controller_cap_id().is_some() && cur_ou.controller_cap_id().is_some());
        assert!(dev_ou.controller_cap_id() != cur_ou.controller_cap_id());
        ts::return_shared(top_ou);
        ts::return_shared(dev_ou);
        ts::return_shared(cur_ou);
    };

    let sub_caps = freeze_caps_of(&mut sc, SUBOU_ADMIN);
    assert!(sub_caps.length() == 2 && sub_caps.contains(&dev) && sub_caps.contains(&cur));
    sc.end();
}

#[test]
fun builder_nests_subous_to_any_depth() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    let a = add(&mut sc, &mut b, top, b"A", vector[OFFICER_A], vector[]);
    let a1 = add(&mut sc, &mut b, a, b"A1", vector[MEMBER_A], vector[]);
    let a1x = add(&mut sc, &mut b, a1, b"A1x", vector[MEMBER_B], vector[]);
    let bb = add(&mut sc, &mut b, top, b"B", vector[OFFICER_B], vector[]);
    let a2 = add(&mut sc, &mut b, a, b"A2", vector[MEMBER_B], vector[]);
    b.finish();

    let under_top = controlled_subous(&mut sc, top);
    assert!(under_top.length() == 2 && under_top.contains(&a) && under_top.contains(&bb));
    let under_a = controlled_subous(&mut sc, a);
    assert!(under_a.length() == 2 && under_a.contains(&a1) && under_a.contains(&a2));
    assert!(controlled_subous(&mut sc, a1) == vector[a1x]);
    assert!(controlled_subous(&mut sc, a1x).is_empty());
    assert!(controlled_subous(&mut sc, bb).is_empty());

    sc.next_tx(CREATOR);
    let deep = sc.take_shared_by_id<OU>(a1x);
    assert!(deep.controller_cap_id().is_some() && deep.is_governance_member(MEMBER_B));
    ts::return_shared(deep);
    sc.end();
}

#[test]
fun builder_staked_top_gets_board_subous() {
    let mut sc = ts::begin(CREATOR);
    sc.next_tx(CREATOR);
    let (mut b, top) = org::begin(
        &staked_init(),
        string::utf8(b"Top"),
        string::utf8(b""),
        vector[],
        CREATOR,
        sc.ctx(),
    );
    let dev = add(&mut sc, &mut b, top, b"Developers", vector[OFFICER_A], vector[]);
    b.finish();
    assert!(controlled_subous(&mut sc, top) == vector[dev]);
    sc.next_tx(CREATOR);
    let top_ou = sc.take_shared_by_id<OU>(top);
    let dev_ou = sc.take_shared_by_id<OU>(dev);
    assert!(top_ou.is_staked() && top_ou.governance().staked_scope() == top);
    assert!(!dev_ou.is_staked() && dev_ou.is_governance_member(OFFICER_A));
    ts::return_shared(top_ou);
    ts::return_shared(dev_ou);
    sc.end();
}

#[test]
fun builder_disables_default_types() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    let dev = add(&mut sc, &mut b, top, b"Developers", vector[OFFICER_A], vector[]);
    b.disable_type<CompositePayload>(top);
    b.disable_type<SetBoard>(dev);
    b.disable_type<AddMember>(dev);
    b.finish();

    sc.next_tx(CREATOR);
    let top_ou = sc.take_shared_by_id<OU>(top);
    let dev_ou = sc.take_shared_by_id<OU>(dev);
    assert!(!top_ou.is_type_enabled<CompositePayload>() && top_ou.is_type_enabled<SetBoard>());
    assert!(!dev_ou.is_type_enabled<SetBoard>() && !dev_ou.is_type_enabled<AddMember>());
    assert!(dev_ou.is_type_enabled<CompositePayload>());
    // The undisableable types stay.
    assert!(dev_ou.is_type_enabled<EnableProposalType>());
    assert!(dev_ou.is_type_enabled<DisableProposalType>());
    ts::return_shared(top_ou);
    ts::return_shared(dev_ou);
    sc.end();
}

#[test, expected_failure(abort_code = ou::EUndisableableType)]
fun builder_cannot_disable_an_undisableable_type() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    b.disable_type<EnableProposalType>(top);
    b.finish();
    sc.end();
}

#[test, expected_failure(abort_code = ou::ETypeNotEnabled)]
fun builder_cannot_disable_an_absent_type() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    b.disable_type<SpinOutSubOU>(top);
    b.finish();
    sc.end();
}

#[test]
fun builder_pins_a_type_to_chosen_subous() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[spin_out_init()]);
    let dev = add(&mut sc, &mut b, top, b"Developers", vector[OFFICER_A], vector[]);
    let cur = add(&mut sc, &mut b, top, b"Currency", vector[MEMBER_A], vector[]);
    b.pin_to_subous<SpinOutSubOU>(top, vector[cur]);
    b.finish();

    sc.next_tx(CREATOR);
    let top_ou = sc.take_shared_by_id<OU>(top);
    let dev_ou = sc.take_shared_by_id<OU>(dev);
    let cur_ou = sc.take_shared_by_id<OU>(cur);
    let ids = top_ou.type_config<SpinOutSubOU>().borrow_ids();
    assert!(ids == vector[*cur_ou.controller_cap_id().borrow()]);
    assert!(!ids.contains(dev_ou.controller_cap_id().borrow()));
    ts::return_shared(top_ou);
    ts::return_shared(dev_ou);
    ts::return_shared(cur_ou);
    sc.end();
}

#[test, expected_failure(abort_code = org::ENotDirectSubOU)]
fun builder_pins_only_direct_subous() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[spin_out_init()]);
    let a = add(&mut sc, &mut b, top, b"A", vector[OFFICER_A], vector[]);
    let a1 = add(&mut sc, &mut b, a, b"A1", vector[MEMBER_A], vector[]);
    b.pin_to_subous<SpinOutSubOU>(top, vector[a1]);
    b.finish();
    sc.end();
}

#[test, expected_failure(abort_code = ou::ENoSubOUControlScope)]
fun builder_pins_only_types_that_borrow_subou_controls() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    let a = add(&mut sc, &mut b, top, b"A", vector[OFFICER_A], vector[]);
    b.pin_to_subous<SetBoard>(top, vector[a]);
    b.finish();
    sc.end();
}

#[test, expected_failure(abort_code = org::ENoSubOUs)]
fun builder_pin_needs_a_subou() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[spin_out_init()]);
    b.pin_to_subous<SpinOutSubOU>(top, vector[]);
    b.finish();
    sc.end();
}

#[test, expected_failure(abort_code = org::EUnknownOU)]
fun builder_refuses_an_unknown_parent() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, _top) = begin_board(&mut sc, vector[]);
    add(&mut sc, &mut b, object::id_from_address(@0xDEAD), b"A", vector[OFFICER_A], vector[]);
    b.finish();
    sc.end();
}

#[test, expected_failure(abort_code = ou::EBlockedProposalType)]
fun builder_refuses_a_blocked_type_on_a_subou() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    add(
        &mut sc,
        &mut b,
        top,
        b"A",
        vector[OFFICER_A],
        vector[
            ou::new_type_init<CreateSubOU>(
                b"CreateSubOU".to_ascii_string(),
                proposal::new_config(5_000, 8_000, 0, WEEK, 0, 0),
            ),
        ],
    );
    b.finish();
    sc.end();
}

#[test, expected_failure(abort_code = governance::EEmptyBoard)]
fun builder_refuses_an_empty_subou_board() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    add(&mut sc, &mut b, top, b"A", vector[], vector[]);
    b.finish();
    sc.end();
}

#[test, expected_failure(abort_code = ou::EStakedAdminFloor)]
fun builder_staked_top_overrides_meet_staked_floors() {
    let mut sc = ts::begin(CREATOR);
    sc.next_tx(CREATOR);
    let (b, _top) = org::begin(
        &staked_init(),
        string::utf8(b"Top"),
        string::utf8(b""),
        vector[
            ou::new_type_init<EnableProposalType>(
                b"EnableProposalType".to_ascii_string(),
                proposal::new_config(1_000, 8_000, 0, WEEK, 2 * DAY, 0),
            ),
        ],
        CREATOR,
        sc.ctx(),
    );
    b.finish();
    sc.end();
}

/// The SubOUControl ID that SubOU `subou` names as its controller.
fun control_of(sc: &mut Scenario, subou: ID): ID {
    sc.next_tx(CREATOR);
    let ou = sc.take_shared_by_id<OU>(subou);
    let id = *ou.controller_cap_id().borrow();
    ts::return_shared(ou);
    id
}

#[test]
fun builder_emits_the_subou_events_a_vote_would() {
    let mut sc = ts::begin(CREATOR);
    let charter = proposal::new_config(1, 5_000, 0, DAY, 0, 0);
    let (mut b, top) = begin_board(&mut sc, vector[]);
    let dev = add(
        &mut sc,
        &mut b,
        top,
        b"Developers",
        vector[OFFICER_A],
        vector[ou::new_type_init<UpdateMetadata>(b"CharterUpdate".to_ascii_string(), charter)],
    );
    let ops = add(&mut sc, &mut b, dev, b"Ops", vector[MEMBER_A], vector[]);
    b.finish();
    let created = event::events_by_type<lifecycle_ops::SubOUCreated>();
    let configured = event::events_by_type<lifecycle_ops::SubOUConfigured>();

    let dev_ctrl = control_of(&mut sc, dev);
    let ops_ctrl = control_of(&mut sc, ops);
    assert!(
        created == vector[
            lifecycle_ops::new_subou_created_for_testing(top, dev, dev_ctrl),
            lifecycle_ops::new_subou_created_for_testing(dev, ops, ops_ctrl),
        ],
    );
    assert!(
        configured == vector[
            lifecycle_ops::new_subou_configured_for_testing(
                top,
                dev,
                vector[ou::type_name_of<UpdateMetadata>().into_string()],
            ),
            lifecycle_ops::new_subou_configured_for_testing(dev, ops, vector[]),
        ],
    );
    sc.end();
}

#[test]
fun fixed_shapes_emit_the_subou_events_a_vote_would() {
    let mut sc = ts::begin(CREATOR);
    let (top, officers, members) = create_tribe(&mut sc);
    let created = event::events_by_type<lifecycle_ops::SubOUCreated>();
    let configured = event::events_by_type<lifecycle_ops::SubOUConfigured>();

    let officers_ctrl = control_of(&mut sc, officers);
    let members_ctrl = control_of(&mut sc, members);
    assert!(
        created == vector[
            lifecycle_ops::new_subou_created_for_testing(top, officers, officers_ctrl),
            lifecycle_ops::new_subou_created_for_testing(officers, members, members_ctrl),
        ],
    );
    assert!(
        configured == vector[
            lifecycle_ops::new_subou_configured_for_testing(top, officers, vector[]),
            lifecycle_ops::new_subou_configured_for_testing(officers, members, vector[]),
        ],
    );
    sc.end();
}

#[test]
/// With no freeze admin, a SubOU's FreezeAdminCap goes into its parent's
/// vault, as a CreateConfiguredSubOU vote stores it, so the parent can later
/// spin the SubOU out.
fun builder_vaults_a_subou_freeze_cap_so_it_can_be_spun_out() {
    let mut sc = ts::begin(CREATOR);
    let (mut b, top) = begin_board(&mut sc, vector[spin_out_init()]);
    let dev = b.add_subou(
        top,
        vector[OFFICER_A],
        string::utf8(b"Developers"),
        string::utf8(b""),
        vector[],
        option::none(),
        sc.ctx(),
    );
    b.add_subou(
        dev,
        vector[MEMBER_A],
        string::utf8(b"Ops"),
        string::utf8(b""),
        vector[],
        option::none(),
        sc.ctx(),
    );
    b.finish();
    assert!(freeze_caps_of(&mut sc, SUBOU_ADMIN).is_empty());
    assert!(freeze_caps_of(&mut sc, CREATOR).is_empty());

    sc.next_tx(CREATOR);
    let clock = clock::create_for_testing(sc.ctx());
    let mut top_ou = sc.take_shared_by_id<OU>(top);
    let freeze = sc.take_shared_by_id<EmergencyFreeze>(top_ou.emergency_freeze_id());
    let mut top_vault = sc.take_shared_by_id<CapabilityVault>(top_ou.capability_vault_id());
    let mut dev_ou = sc.take_shared_by_id<OU>(dev);
    let mut dev_vault = sc.take_shared_by_id<CapabilityVault>(dev_ou.capability_vault_id());
    // Each cap sits in its own parent's vault: Developers' in the top OU's,
    // Ops' in Developers'.
    let dev_cap = top_vault.ids_for_type<FreezeAdminCap>();
    assert!(dev_cap.length() == 1);
    assert!(dev_vault.ids_for_type<FreezeAdminCap>().length() == 1);

    let control = *dev_ou.controller_cap_id().borrow();
    let cfg = proposal::new_config(5_000, 8_000, 0, WEEK, 0, 0);
    let ticket = board_voting::submit_vote_execute<SpinOutSubOU>(
        &mut top_ou,
        option::none(),
        spin_out_subou::new(dev, control, dev_cap[0], cfg, cfg, cfg),
        &freeze,
        &clock,
        sc.ctx(),
    );
    lifecycle_ops::execute_spin_out_subou(
        &mut top_vault,
        &mut dev_vault,
        &mut dev_ou,
        ticket,
        sc.ctx(),
    );
    assert!(dev_ou.controller_cap_id().is_none());
    assert!(top_vault.ids_for_type<FreezeAdminCap>().is_empty());
    assert!(dev_vault.contains(dev_cap[0]));
    assert!(dev_vault.ids_for_type<FreezeAdminCap>().length() == 2);

    ts::return_shared(dev_vault);
    ts::return_shared(dev_ou);
    ts::return_shared(top_vault);
    ts::return_shared(freeze);
    ts::return_shared(top_ou);
    clock.destroy_for_testing();
    sc.end();
}
