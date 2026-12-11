/// CreateConfiguredSubOU with armature_proposals types in its overrides: a
/// parent votes (single vote) a SubOU into existence with ProposeUpgrade and
/// SendCoin<SUI> enabled, and the SubOU can use the granted bits at once.
#[test_only]
module armature_proposals::create_configured_subou_tests;

use armature::board_voting;
use armature::capability_vault::{CapabilityVault, SubOUControl};
use armature::emergency::{EmergencyFreeze, FreezeAdminCap};
use armature::governance;
use armature::lifecycle_ops;
use armature::ou::{Self, CreateConfiguredSubOU, OU};
use armature::proposal::{Self, ProposalConfig};
use armature::treasury_vault::TreasuryVault;
use armature_proposals::propose_upgrade::ProposeUpgrade;
use armature_proposals::send_coin::{Self, SendCoin};
use armature_proposals::treasury_ops;
use armature_proposals::type_permissions;
use std::string;
use sui::clock;
use sui::coin;
use sui::sui::SUI;
use sui::test_scenario;

const CREATOR: address = @0xA;
const APPROVER: address = @0xB;
const RECIPIENT: address = @0xC;

/// One member's YES passes (quorum 1 bps), at the 80% floor, no delay.
fun single_vote(): ProposalConfig {
    proposal::new_config(1, 8_000, 0, 604_800_000, 0, 0)
}

/// Whole-board approval for upgrades: 100% turnout, 80% approval, 1-day delay.
fun upgrade_config(): ProposalConfig {
    proposal::new_config(10_000, 8_000, 0, 604_800_000, 86_400_000, 0)
        .with_permissions(type_permissions::propose_upgrade())
        .with_borrow_scope(type_permissions::propose_upgrade_scope())
}

#[test]
fun create_configured_subou_with_proposals_types_e2e() {
    let mut scenario = test_scenario::begin(CREATOR);
    let clock = clock::create_for_testing(scenario.ctx());
    let init = governance::init_board(vector[CREATOR]);
    let parent_id = ou::create(&init, string::utf8(b"Org"), string::utf8(b""), scenario.ctx());

    // Parent: single-vote CreateConfiguredSubOU.
    let control_id;
    let subou_id;
    scenario.next_tx(CREATOR);
    {
        let mut parent = scenario.take_shared_by_id<OU>(parent_id);
        parent.test_enable_type<CreateConfiguredSubOU>(
            b"CreateConfiguredSubOU".to_ascii_string(),
            single_vote(),
        );
        test_scenario::return_shared(parent);
    };
    scenario.next_tx(CREATOR);
    {
        let mut parent = scenario.take_shared_by_id<OU>(parent_id);
        let mut vault = scenario.take_shared_by_id<CapabilityVault>(parent.capability_vault_id());
        let freeze = scenario.take_shared_by_id<EmergencyFreeze>(parent.emergency_freeze_id());
        let payload = ou::new_create_configured_subou(
            string::utf8(b"Package upgrade approvers"),
            vector[CREATOR, APPROVER],
            string::utf8(b"ipfs://approvers"),
            vector[
                ou::new_type_init<ProposeUpgrade>(
                    b"ProposeUpgrade".to_ascii_string(),
                    upgrade_config(),
                ),
                ou::new_type_init<SendCoin<SUI>>(
                    b"SendCoin<SUI>".to_ascii_string(),
                    single_vote().with_permissions(type_permissions::treasury_spend()),
                ),
            ],
        );
        let ticket = board_voting::submit_vote_execute(
            &mut parent,
            option::none(),
            payload,
            &freeze,
            &clock,
            scenario.ctx(),
        );
        lifecycle_ops::execute_create_configured_subou(&mut vault, ticket, scenario.ctx());
        subou_id = lifecycle_ops::last_created_subou_id_for_testing();
        // Custody as CreateSubOU: control and freeze cap in the parent's vault.
        assert!(vault.ids_for_type<SubOUControl>().length() == 1);
        assert!(vault.ids_for_type<FreezeAdminCap>().length() == 1);
        control_id = vault.ids_for_type<SubOUControl>()[0];
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(vault);
        test_scenario::return_shared(parent);
    };

    // The SubOU has both slots with the voted configs.
    scenario.next_tx(CREATOR);
    assert!(subou_id != parent_id);
    {
        let subou = scenario.take_shared_by_id<OU>(subou_id);
        assert!(subou.controller_cap_id() == option::some(control_id));
        let upgrade = subou.type_config<ProposeUpgrade>();
        assert!(upgrade.quorum() == 10_000 && upgrade.execution_delay_ms() == 86_400_000);
        assert!(upgrade.permissions() == type_permissions::propose_upgrade());
        assert!(upgrade.borrow_scope() == type_permissions::propose_upgrade_scope());
        let send = subou.type_config<SendCoin<SUI>>();
        assert!(send.permissions() == type_permissions::treasury_spend());
        test_scenario::return_shared(subou);
    };

    // The granted bits work: one member single-vote-executes a SendCoin<SUI>.
    scenario.next_tx(CREATOR);
    {
        let mut subou = scenario.take_shared_by_id<OU>(subou_id);
        let mut treasury = scenario.take_shared_by_id<TreasuryVault>(subou.treasury_id());
        let freeze = scenario.take_shared_by_id<EmergencyFreeze>(subou.emergency_freeze_id());
        treasury.deposit(coin::mint_for_testing<SUI>(100, scenario.ctx()), scenario.ctx());
        let ticket = board_voting::submit_vote_execute(
            &mut subou,
            option::none(),
            send_coin::new<SUI>(RECIPIENT, 40),
            &freeze,
            &clock,
            scenario.ctx(),
        );
        treasury_ops::execute_send_coin(&mut treasury, ticket, scenario.ctx());
        assert!(treasury.balance<SUI>() == 60);
        test_scenario::return_shared(freeze);
        test_scenario::return_shared(treasury);
        test_scenario::return_shared(subou);
    };

    clock.destroy_for_testing();
    scenario.end();
}

#[test, expected_failure(abort_code = armature::ou::EThresholdBelowMinimum)]
/// ProposeUpgrade holds VAULT_BORROW (80% floor); a 50% override is refused.
fun create_configured_subou_under_floor_upgrade_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    let clock = clock::create_for_testing(scenario.ctx());
    let init = governance::init_board(vector[CREATOR]);
    let parent_id = ou::create(&init, string::utf8(b"Org"), string::utf8(b""), scenario.ctx());
    scenario.next_tx(CREATOR);
    let mut parent = scenario.take_shared_by_id<OU>(parent_id);
    parent.test_enable_type<CreateConfiguredSubOU>(
        b"CreateConfiguredSubOU".to_ascii_string(),
        single_vote(),
    );
    let mut vault = scenario.take_shared_by_id<CapabilityVault>(parent.capability_vault_id());
    let freeze = scenario.take_shared_by_id<EmergencyFreeze>(parent.emergency_freeze_id());
    let payload = ou::new_create_configured_subou(
        string::utf8(b"S"),
        vector[CREATOR],
        string::utf8(b""),
        vector[
            ou::new_type_init<ProposeUpgrade>(
                b"ProposeUpgrade".to_ascii_string(),
                proposal::new_config(5_000, 5_000, 0, 604_800_000, 0, 0)
                    .with_permissions(type_permissions::propose_upgrade())
                    .with_borrow_scope(type_permissions::propose_upgrade_scope()),
            ),
        ],
    );
    let ticket = board_voting::submit_vote_execute(
        &mut parent,
        option::none(),
        payload,
        &freeze,
        &clock,
        scenario.ctx(),
    );
    lifecycle_ops::execute_create_configured_subou(&mut vault, ticket, scenario.ctx());
    abort
}
