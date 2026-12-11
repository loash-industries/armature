#[test_only, allow(deprecated_usage)]
module armature_mvr::package_info_ops_tests;

use armature::board_voting;
use armature::capability_vault::CapabilityVault;
use armature::emergency::EmergencyFreeze;
use armature::governance;
use armature::ou::{Self, OU};
use armature::proposal;
use armature_mvr::create_package_info::{Self, CreatePackageInfo};
use armature_mvr::package_info_ops;
use package_info::package_info::PackageInfo;
use std::string;
use sui::clock;
use sui::package::{Self, UpgradeCap};
use sui::test_scenario;

const CREATOR: address = @0xA;
const HOLDER: address = @0xB;

// === Helpers ===

fun create_ou(scenario: &mut test_scenario::Scenario) {
    scenario.next_tx(CREATOR);
    {
        let init = governance::init_board(vector[CREATOR]);
        ou::create(
            &init,
            string::utf8(b"Release team"),
            string::utf8(b"https://example.com/logo.png"),
            scenario.ctx(),
        );
    };
}

fun enable_type(scenario: &mut test_scenario::Scenario, with_scope: bool) {
    scenario.next_tx(CREATOR);
    {
        let mut ou = scenario.take_shared<OU>();
        let config = proposal::new_config(8_000, 8_000, 0, 604_800_000, 0, 0).with_permissions(
            package_info_ops::permissions(),
        );
        let config = if (with_scope) {
            config.with_borrow_scope(package_info_ops::borrow_scope())
        } else {
            config
        };
        ou.test_enable_type<CreatePackageInfo>(b"CreatePackageInfo".to_ascii_string(), config);
        test_scenario::return_shared(ou);
    };
}

fun store_upgrade_cap(scenario: &mut test_scenario::Scenario, package_id: ID): ID {
    scenario.next_tx(CREATOR);
    let cap_id;
    {
        let mut vault = scenario.take_shared<CapabilityVault>();
        let cap = package::test_publish(package_id, scenario.ctx());
        cap_id = object::id(&cap);
        vault.store_cap_for_testing(cap);
        test_scenario::return_shared(vault);
    };
    cap_id
}

/// Vote `payload` through (single-member board) and execute it.
fun create(scenario: &mut test_scenario::Scenario, payload: CreatePackageInfo) {
    scenario.next_tx(CREATOR);
    let mut ou = scenario.take_shared<OU>();
    let mut vault = scenario.take_shared<CapabilityVault>();
    let freeze = scenario.take_shared<EmergencyFreeze>();
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = board_voting::submit_vote_execute(
        &mut ou,
        option::none(),
        payload,
        &freeze,
        &clock,
        scenario.ctx(),
    );
    package_info_ops::execute_create_package_info(&mut vault, ticket, scenario.ctx());
    clock.destroy_for_testing();
    test_scenario::return_shared(freeze);
    test_scenario::return_shared(vault);
    test_scenario::return_shared(ou);
}

// === Tests ===

#[test]
/// The recipient gets a PackageInfo for the vaulted cap's package, and the cap
/// is back in the vault afterwards.
fun creates_package_info_and_returns_cap() {
    let mut scenario = test_scenario::begin(CREATOR);
    create_ou(&mut scenario);
    enable_type(&mut scenario, true);
    let package_id = object::id_from_address(@0xABC1);
    let cap_id = store_upgrade_cap(&mut scenario, package_id);

    create(&mut scenario, create_package_info::new(cap_id, package_id, HOLDER));

    scenario.next_tx(HOLDER);
    {
        let info = scenario.take_from_address<PackageInfo>(HOLDER);
        assert!(info.package_address() == package_id.to_address());
        assert!(info.upgrade_cap_id() == cap_id);
        scenario.return_to_sender(info);

        let vault = scenario.take_shared<CapabilityVault>();
        assert!(vault.contains(cap_id));
        assert!(vault.ids_for_type<UpgradeCap>() == vector[cap_id]);
        test_scenario::return_shared(vault);
    };

    scenario.end();
}

#[test, expected_failure(abort_code = package_info_ops::EPackageMismatch)]
/// A payload naming a package the cap does not upgrade aborts, so voters
/// always see the package the PackageInfo is for.
fun wrong_package_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    create_ou(&mut scenario);
    enable_type(&mut scenario, true);
    let cap_id = store_upgrade_cap(&mut scenario, object::id_from_address(@0xABC1));

    create(
        &mut scenario,
        create_package_info::new(cap_id, object::id_from_address(@0xBAD), HOLDER),
    );

    scenario.end();
}

#[test, expected_failure]
/// A cap ID the vault doesn't hold aborts in the framework's loan.
fun unknown_cap_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    create_ou(&mut scenario);
    enable_type(&mut scenario, true);
    let package_id = object::id_from_address(@0xABC1);
    store_upgrade_cap(&mut scenario, package_id);

    create(
        &mut scenario,
        create_package_info::new(object::id_from_address(@0xD00D), package_id, HOLDER),
    );

    scenario.end();
}

#[test, expected_failure(abort_code = armature::proposal::EBorrowScopeDenied)]
/// Enabled without the UpgradeCap borrow scope, the loan is refused.
fun missing_borrow_scope_aborts() {
    let mut scenario = test_scenario::begin(CREATOR);
    create_ou(&mut scenario);
    enable_type(&mut scenario, false);
    let package_id = object::id_from_address(@0xABC1);
    let cap_id = store_upgrade_cap(&mut scenario, package_id);

    create(&mut scenario, create_package_info::new(cap_id, package_id, HOLDER));

    scenario.end();
}

#[test]
fun payload_accessors() {
    let cap_id = object::id_from_address(@0x1);
    let package_id = object::id_from_address(@0x2);
    let payload = create_package_info::new(cap_id, package_id, HOLDER);
    assert!(payload.cap_id() == cap_id);
    assert!(payload.package_id() == package_id);
    assert!(payload.recipient() == HOLDER);
}
