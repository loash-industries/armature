/// CreateConfiguredSubOU: CreateSubOU with proposal-type overrides. The SubOU
/// is wired like CreateSubOU's (SubOUControl and FreezeAdminCap in the parent's
/// vault) and its overrides pass the SubOU construction checks.
#[test_only]
module armature::create_configured_subou_tests;

use armature::board_voting;
use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::composite;
use armature::emergency::{EmergencyFreeze, FreezeAdminCap};
use armature::governance;
use armature::lifecycle_ops;
use armature::ou::{Self, CreateConfiguredSubOU, OU, ProposalTypeInit};
use armature::permissions;
use armature::proposal::{Self, ProposalConfig};
use armature::spawn_ou::SpawnOU;
use armature::transfer_assets::TransferAssets;
use armature::update_metadata::UpdateMetadata;
use std::string;
use sui::clock;
use sui::test_scenario::{Self, Scenario};

const CREATOR: address = @0xA;
const MEMBER: address = @0xB;

/// Single vote: one member's YES meets quorum and the 80% floor.
fun single_vote(): ProposalConfig {
    proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0)
}

/// A non-default UpdateMetadata config, so the override is visible.
fun metadata_config(): ProposalConfig {
    proposal::new_config(2_500, 9_000, 0, 86_400_000, 0, 0)
}

/// A parent OU (board [CREATOR]) with CreateConfiguredSubOU enabled.
fun parent(scenario: &mut Scenario): ID {
    scenario.next_tx(CREATOR);
    let init = governance::init_board(vector[CREATOR]);
    let ou_id = ou::create(&init, string::utf8(b"Parent"), string::utf8(b""), scenario.ctx());
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared_by_id<OU>(ou_id);
    ou.test_enable_type<CreateConfiguredSubOU>(
        b"CreateConfiguredSubOU".to_ascii_string(),
        single_vote(),
    );
    test_scenario::return_shared(ou);
    ou_id
}

/// The capability vault of `ou_id`.
fun vault_of(scenario: &mut Scenario, ou_id: ID): ID {
    scenario.next_tx(CREATOR);
    let ou = scenario.take_shared_by_id<OU>(ou_id);
    let id = ou.capability_vault_id();
    test_scenario::return_shared(ou);
    id
}

/// Vote a CreateConfiguredSubOU with `overrides` through `ou_id` in one PTB
/// and execute it against the vault `vault_id`.
fun create(
    scenario: &mut Scenario,
    ou_id: ID,
    vault_id: ID,
    overrides: vector<ProposalTypeInit>,
): ID {
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared_by_id<OU>(ou_id);
    let mut vault = scenario.take_shared_by_id<CapabilityVault>(vault_id);
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(ou.emergency_freeze_id());
    let clock = clock::create_for_testing(scenario.ctx());
    let payload = ou::new_create_configured_subou(
        string::utf8(b"Release approvers"),
        vector[CREATOR, MEMBER],
        string::utf8(b"ipfs://sub"),
        overrides,
    );
    let ticket = board_voting::submit_vote_execute(
        &mut ou,
        option::none(),
        payload,
        &freeze,
        &clock,
        scenario.ctx(),
    );
    lifecycle_ops::execute_create_configured_subou(&mut vault, ticket, scenario.ctx());
    let subou_id = lifecycle_ops::last_created_subou_id_for_testing();
    clock.destroy_for_testing();
    test_scenario::return_shared(freeze);
    test_scenario::return_shared(vault);
    test_scenario::return_shared(ou);
    subou_id
}

#[test]
fun create_configured_subou_e2e() {
    let mut scenario = test_scenario::begin(CREATOR);
    let parent_id = parent(&mut scenario);
    let vault_id = vault_of(&mut scenario, parent_id);
    let subou_id = create(
        &mut scenario,
        parent_id,
        vault_id,
        vector[
            // Reconfigures a default slot.
            ou::new_type_init<UpdateMetadata>(
                b"CharterUpdate".to_ascii_string(),
                metadata_config(),
            ),
            // Enables a type the SubOU defaults don't have; it gets its fixed bits.
            ou::new_type_init<TransferAssets>(
                b"TransferAssets".to_ascii_string(),
                proposal::new_config(5_000, 8_000, 0, 604_800_000, 0, 0),
            ),
        ],
    );

    scenario.next_tx(CREATOR);
    let parent = scenario.take_shared_by_id<OU>(parent_id);
    let vault = scenario.take_shared_by_id<CapabilityVault>(parent.capability_vault_id());
    let subou = scenario.take_shared_by_id<OU>(subou_id);

    // Custody, as CreateSubOU: the control and the SubOU's freeze cap are in
    // the parent's vault, and the SubOU is controlled by that control.
    let controls = vault.ids_for_type<SubOUControl>();
    assert!(controls.length() == 1);
    assert!(subou.controller_cap_id() == option::some(controls[0]));
    assert!(vault.ids_for_type<FreezeAdminCap>().length() == 1);

    // Board and overrides.
    assert!(subou.governance().is_board_member(CREATOR));
    assert!(subou.governance().is_board_member(MEMBER));
    let metadata = subou.type_config<UpdateMetadata>();
    assert!(metadata.quorum() == 2_500 && metadata.approval_threshold() == 9_000);
    assert!(metadata.expiry_ms() == 86_400_000);
    assert!(metadata.permissions() == permissions::metadata());
    let transfer = subou.type_config<TransferAssets>();
    assert!(
        transfer.permissions() == (permissions::treasury_withdraw() | permissions::vault_extract()),
    );
    // Not default-enabled on the SubOU, and never enableable there.
    assert!(!subou.is_type_enabled<CreateConfiguredSubOU>());

    test_scenario::return_shared(subou);
    test_scenario::return_shared(vault);
    test_scenario::return_shared(parent);
    scenario.end();
}

#[test]
/// Fixed bits like CreateSubOU, whatever the enabling config says.
fun create_configured_subou_holds_create_subou_bits() {
    let mut scenario = test_scenario::begin(CREATOR);
    let parent_id = parent(&mut scenario);
    scenario.next_tx(CREATOR);
    let parent = scenario.take_shared_by_id<OU>(parent_id);
    let bits = permissions::vault_store() | permissions::vault_extract();
    assert!(parent.type_config<CreateConfiguredSubOU>().permissions() == bits);
    assert!(
        ou::framework_permissions(&std::type_name::with_defining_ids<CreateConfiguredSubOU>()) == bits,
    );
    assert!(ou::is_subou_blocked_type(&std::type_name::with_defining_ids<CreateConfiguredSubOU>()));
    test_scenario::return_shared(parent);
    scenario.end();
}

#[test, expected_failure(abort_code = ou::EBlockedProposalType)]
fun create_configured_subou_blocked_type_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let parent_id = parent(&mut scenario);
    let vault_id = vault_of(&mut scenario, parent_id);
    let _ = create(
        &mut scenario,
        parent_id,
        vault_id,
        vector[ou::new_type_init<SpawnOU>(b"SpawnOU".to_ascii_string(), single_vote())],
    );
    abort
}

#[test, expected_failure(abort_code = ou::EBlockedProposalType)]
/// A SubOU can't be given CreateConfiguredSubOU itself (no nested creation).
fun create_configured_subou_nested_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let parent_id = parent(&mut scenario);
    let vault_id = vault_of(&mut scenario, parent_id);
    let _ = create(
        &mut scenario,
        parent_id,
        vault_id,
        vector[
            ou::new_type_init<CreateConfiguredSubOU>(
                b"CreateConfiguredSubOU".to_ascii_string(),
                single_vote(),
            ),
        ],
    );
    abort
}

#[test, expected_failure(abort_code = ou::EThresholdBelowMinimum)]
/// TransferAssets holds 80%-floor bits; a 50% override is refused.
fun create_configured_subou_under_floor_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let parent_id = parent(&mut scenario);
    let vault_id = vault_of(&mut scenario, parent_id);
    let _ = create(
        &mut scenario,
        parent_id,
        vault_id,
        vector[
            ou::new_type_init<TransferAssets>(
                b"TransferAssets".to_ascii_string(),
                proposal::new_config(5_000, 5_000, 0, 604_800_000, 0, 0),
            ),
        ],
    );
    abort
}

#[test, expected_failure(abort_code = lifecycle_ops::EVaultOUMismatch)]
fun create_configured_subou_vault_mismatch_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let parent_id = parent(&mut scenario);
    scenario.next_tx(CREATOR);
    let init = governance::init_board(vector[CREATOR]);
    let other_id = ou::create(&init, string::utf8(b"Other"), string::utf8(b""), scenario.ctx());
    let other_vault = vault_of(&mut scenario, other_id);
    let _ = create(&mut scenario, parent_id, other_vault, vector[]);
    abort
}

#[test, expected_failure(abort_code = composite::EGrantInComposite)]
/// Its overrides are grants, and grants are standalone-only.
fun create_configured_subou_refused_in_composite() {
    let mut scenario = test_scenario::begin(CREATOR);
    let parent_id = parent(&mut scenario);
    scenario.next_tx(CREATOR);
    let parent = scenario.take_shared_by_id<OU>(parent_id);
    let mut frame = composite::new_frame(parent_id, scenario.ctx());
    frame.add_step(
        &parent,
        ou::new_create_configured_subou(
            string::utf8(b"S"),
            vector[CREATOR],
            string::utf8(b""),
            vector[],
        ),
    );
    abort
}
