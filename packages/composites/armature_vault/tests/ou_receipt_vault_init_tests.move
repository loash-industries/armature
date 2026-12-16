/// Tests for `ou_receipt_vault::initialize_ou_vault` against a real world v1
/// storage unit (an `Entity` with an Inventory) and its warehouse_receipts
/// `VaultConfig`.
///
/// The rest of the suite builds vaults with `new_for_testing`; this module pays
/// for the world bootstrap (entity → inventory → owner cap → vault config) so
/// the init path, its registry entry and the SSU binding run on real objects.
#[test_only]
module armature_vault::ou_receipt_vault_init_tests {
    use armature::{governance, ou::{Self, OU}};
    use armature_vault::ou_receipt_vault::{Self as vault, OuReceiptVault, OuReceiptVaultRegistry};
    use core::{
        access_cap::AccessCap,
        admin_service,
        entity::{Self, Entity},
        test_helpers::{claim, setup, take_acl, take_registry}
    };
    use inventory::inventory as inv;
    use power::power_grid;
    use roles::acl;
    use std::string::utf8;
    use sui::{clock, test_scenario as ts};
    use warehouse_receipts::{receipt, vault::{Self as wr_vault, VaultConfig, VaultRegistry}};

    // The world's admin (core::test_helpers seeds it).
    const ADMIN: address = @0xA;
    // Owns the storage unit.
    const SSU_OWNER: address = @0xC;
    // Board member of the members OU (the registrant).
    const MEMBER: address = @0xD1;
    // Board member of the officers OU (holds Edit).
    const OFFICER: address = @0xE1;
    const OUTSIDER: address = @0xF1;

    const SSU_ITEM_ID: u64 = 90002;
    const SSU2_ITEM_ID: u64 = 90003;
    const INV: u64 = 0x51;
    const CAPACITY: u64 = 1_000_000;
    const DRAW: u64 = 1_000_000_000;

    // === World bootstrap ===

    /// Objects shared by the bootstrap, by ID.
    public struct World has drop {
        storage_unit: ID,
        vault_config: ID,
    }

    fun setup_world(sc: &mut ts::Scenario): World {
        ts::next_tx(sc, ADMIN);
        setup(sc);
        wr_vault::init_for_testing(sc.ctx());
        vault::init_for_testing(sc.ctx());
        anchor_storage_unit(sc, SSU_ITEM_ID)
    }

    /// A storage unit as the game builds one: an entity with a power grid and an
    /// Inventory, whose transferable owner cap goes to SSU_OWNER, who then turns
    /// it into a warehouse receipt vault.
    fun anchor_storage_unit(sc: &mut ts::Scenario, item_id: u64): World {
        ts::next_tx(sc, ADMIN);
        let storage_unit = {
            let mut registry = take_registry(sc);
            let acl = take_acl(sc);
            let clock = clock::create_for_testing(sc.ctx());
            let mut e = claim(&mut registry, &acl, item_id, sc.ctx());

            let mut req = power_grid::install(&mut e, false, &clock, sc.ctx());
            admin_service::verify_admin(&mut req, &acl, sc.ctx());
            e.complete_request(req);
            let mut req = inv::install(
                &mut e,
                INV,
                1,
                option::none(),
                CAPACITY,
                DRAW,
                power_grid::firm(),
                0,
                0,
                false,
                &clock,
                sc.ctx(),
            );
            admin_service::verify_admin(&mut req, &acl, sc.ctx());
            e.complete_request(req);
            let mut req = e.mint_access(SSU_OWNER, true, sc.ctx());
            admin_service::verify_admin(&mut req, &acl, sc.ctx());
            e.complete_request(req);

            let id = e.id();
            entity::share(e);
            clock.destroy_for_testing();
            ts::return_shared(acl);
            ts::return_shared(registry);
            id
        };

        // The SSU owner creates the warehouse_receipts VaultConfig for it.
        ts::next_tx(sc, SSU_OWNER);
        let vault_config = {
            let mut registry = ts::take_shared<VaultRegistry>(sc);
            let mut e = ts::take_shared_by_id<Entity>(sc, storage_unit);
            let cap = ts::take_from_sender<AccessCap>(sc);
            let (pending, operator) = receipt::create_vault_with_held_cap(
                &mut registry,
                &mut e,
                cap,
                INV,
                sc.ctx(),
            );
            let id = object::id(receipt::pending_vault_config(&pending));
            receipt::share_vault(pending);
            transfer::public_transfer(operator, SSU_OWNER);
            ts::return_shared(e);
            ts::return_shared(registry);
            id
        };

        World { storage_unit, vault_config }
    }

    fun make_ou(sc: &mut ts::Scenario, creator: address): ID {
        ts::next_tx(sc, creator);
        let init = governance::init_board(vector[creator]);
        ou::create(&init, utf8(b"OU"), utf8(b"https://example.com/i.png"), sc.ctx())
    }

    /// Call `initialize_ou_vault` as `caller` with `w`'s VaultConfig, anchored
    /// to `anchor`.
    fun initialize(
        sc: &mut ts::Scenario,
        w: &World,
        caller: address,
        registrant: ID,
        anchor: ID,
        deposit: vector<acl::Principal>,
        withdraw: vector<acl::Principal>,
        edit: vector<acl::Principal>,
    ) {
        ts::next_tx(sc, caller);
        let mut registry = ts::take_shared<OuReceiptVaultRegistry>(sc);
        let org = ts::take_shared_by_id<OU>(sc, registrant);
        let config = ts::take_shared_by_id<VaultConfig>(sc, w.vault_config);
        if (anchor == registrant) {
            vault::initialize_ou_vault(
                &mut registry, &org, &org, &config, deposit, withdraw, edit, sc.ctx(),
            );
        } else {
            let anchor_ou = ts::take_shared_by_id<OU>(sc, anchor);
            vault::initialize_ou_vault(
                &mut registry, &org, &anchor_ou, &config, deposit, withdraw, edit, sc.ctx(),
            );
            ts::return_shared(anchor_ou);
        };
        ts::return_shared(config);
        ts::return_shared(org);
        ts::return_shared(registry);
    }

    // === Tests ===

    /// Init binds the vault to the SSU and its receipt collection, seeds the ACL
    /// from the caller's lists (leaving empty roles unset) and registers the
    /// vault under (SSU, registrant OU, anchor OU). Officers can then administer it and
    /// deinitialize it, which frees the registry slot.
    #[test]
    fun initialize_registers_and_seeds_acl() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let members = make_ou(&mut sc, MEMBER);
        let officers = make_ou(&mut sc, OFFICER);

        initialize(
            &mut sc,
            &w,
            MEMBER,
            members,
            officers,
            vector[acl::ou(members)],
            vector[],
            vector[acl::ou(officers)],
        );

        ts::next_tx(&mut sc, OFFICER);
        let mut registry = ts::take_shared<OuReceiptVaultRegistry>(&sc);
        let mut v = ts::take_shared<OuReceiptVault>(&sc);
        let config = ts::take_shared_by_id<VaultConfig>(&sc, w.vault_config);
        let officers_ou = ts::take_shared_by_id<OU>(&sc, officers);

        assert!(vault::lookup(&registry, w.storage_unit, members, officers) == option::some(object::id(&v)));
        // The anchor is part of the key: the same registrant with another anchor
        // finds nothing, and so does the anchor as registrant.
        assert!(vault::lookup(&registry, w.storage_unit, members, members).is_none());
        assert!(vault::lookup(&registry, w.storage_unit, officers, officers).is_none());
        assert!(vault::storage_unit_id(&v) == w.storage_unit);
        assert!(vault::collection_id(&v) == config.collection_id());
        assert!(vault::principals(&v, vault::role_deposit()) == vector[acl::ou(members)]);
        assert!(vault::principals(&v, vault::role_withdraw()) == vector[]);
        assert!(vault::principals(&v, vault::role_edit()) == vector[acl::ou(officers)]);

        // Revoking from the unset Withdraw role is a no-op.
        vault::revoke(
            &mut v,
            &officers_ou,
            vector[vault::role_withdraw()],
            vector[acl::player(OUTSIDER)],
            sc.ctx(),
        );
        assert!(vault::principals(&v, vault::role_withdraw()) == vector[]);

        // Granting into the unset Withdraw role creates it.
        vault::grant(
            &mut v,
            &officers_ou,
            vector[vault::role_withdraw()],
            vector[acl::ou(members)],
            sc.ctx(),
        );
        assert!(vault::principals(&v, vault::role_withdraw()) == vector[acl::ou(members)]);

        vault::deinitialize_ou_vault(&mut registry, &mut v, &officers_ou, sc.ctx());
        assert!(vault::lookup(&registry, w.storage_unit, members, officers).is_none());
        assert!(vault::principals(&v, vault::role_edit()) == vector[]);

        ts::return_shared(officers_ou);
        ts::return_shared(config);
        ts::return_shared(v);
        ts::return_shared(registry);
        sc.end();
    }

    /// Every role list may be populated at init.
    #[test]
    fun initialize_seeds_every_role() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let members = make_ou(&mut sc, MEMBER);

        initialize(
            &mut sc,
            &w,
            MEMBER,
            members,
            members,
            vector[acl::ou(members)],
            vector[acl::player(SSU_OWNER)],
            vector[acl::ou(members)],
        );

        ts::next_tx(&mut sc, MEMBER);
        let v = ts::take_shared<OuReceiptVault>(&sc);
        assert!(vault::principals(&v, vault::role_deposit()) == vector[acl::ou(members)]);
        assert!(vault::principals(&v, vault::role_withdraw()) == vector[acl::player(SSU_OWNER)]);
        assert!(vault::principals(&v, vault::role_edit()) == vector[acl::ou(members)]);
        ts::return_shared(v);
        sc.end();
    }

    /// Only a board member of the registrant OU may initialize.
    #[test]
    #[expected_failure(abort_code = vault::ENotAuthorized)]
    fun initialize_by_non_member_aborts() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let members = make_ou(&mut sc, MEMBER);

        initialize(
            &mut sc,
            &w,
            OUTSIDER,
            members,
            members,
            vector[],
            vector[],
            vector[acl::ou(members)],
        );
        sc.end();
    }

    /// With no extra Edit principals, the anchor is the only editor.
    #[test]
    fun initialize_without_extra_editors_lists_only_the_anchor() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let members = make_ou(&mut sc, MEMBER);
        let officers = make_ou(&mut sc, OFFICER);

        initialize(
            &mut sc,
            &w,
            MEMBER,
            members,
            officers,
            vector[acl::ou(members)],
            vector[acl::ou(members)],
            vector[],
        );

        ts::next_tx(&mut sc, MEMBER);
        let v = ts::take_shared<OuReceiptVault>(&sc);
        assert!(vault::anchor_ou_id(&v) == officers);
        assert!(vault::principals(&v, vault::role_edit()) == vector[acl::ou(officers)]);
        ts::return_shared(v);
        sc.end();
    }

    /// The anchor is listed first on Edit, ahead of the extra editors, and a
    /// copy of it in `edit_principals` is dropped.
    #[test]
    fun initialize_lists_the_anchor_first_once() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let members = make_ou(&mut sc, MEMBER);
        let officers = make_ou(&mut sc, OFFICER);

        initialize(
            &mut sc,
            &w,
            MEMBER,
            members,
            officers,
            vector[],
            vector[],
            vector[acl::player(SSU_OWNER), acl::ou(officers), acl::ou(members)],
        );

        ts::next_tx(&mut sc, MEMBER);
        let v = ts::take_shared<OuReceiptVault>(&sc);
        assert!(
            vault::principals(&v, vault::role_edit())
                == vector[acl::ou(officers), acl::player(SSU_OWNER), acl::ou(members)],
        );
        ts::return_shared(v);
        sc.end();
    }

    /// The vault is bound to the SSU its VaultConfig was created for: a second
    /// SSU's config gives a vault on that SSU, with its own collection and its
    /// own registry slot.
    #[test]
    fun initialize_binds_the_configs_ssu() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let w2 = anchor_storage_unit(&mut sc, SSU2_ITEM_ID);
        let members = make_ou(&mut sc, MEMBER);
        assert!(w2.storage_unit != w.storage_unit);

        initialize(&mut sc, &w2, MEMBER, members, members, vector[], vector[], vector[]);

        ts::next_tx(&mut sc, MEMBER);
        let registry = ts::take_shared<OuReceiptVaultRegistry>(&sc);
        let v = ts::take_shared<OuReceiptVault>(&sc);
        let config = ts::take_shared_by_id<VaultConfig>(&sc, w2.vault_config);
        let other = ts::take_shared_by_id<VaultConfig>(&sc, w.vault_config);
        assert!(vault::storage_unit_id(&v) == w2.storage_unit);
        assert!(vault::collection_id(&v) == config.collection_id());
        assert!(vault::collection_id(&v) != other.collection_id());
        assert!(vault::lookup(&registry, w2.storage_unit, members, members) == option::some(object::id(&v)));
        assert!(vault::lookup(&registry, w.storage_unit, members, members).is_none());
        ts::return_shared(other);
        ts::return_shared(config);
        ts::return_shared(v);
        ts::return_shared(registry);
        sc.end();
    }

    /// One vault per (SSU, registrant OU).
    #[test]
    #[expected_failure(abort_code = vault::EVaultAlreadyExists)]
    fun initialize_twice_aborts() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let members = make_ou(&mut sc, MEMBER);

        initialize(
            &mut sc,
            &w,
            MEMBER,
            members,
            members,
            vector[],
            vector[],
            vector[acl::ou(members)],
        );
        initialize(
            &mut sc,
            &w,
            MEMBER,
            members,
            members,
            vector[],
            vector[],
            vector[acl::ou(members)],
        );
        sc.end();
    }

    // === Audit fixes (PR #28) ===

    /// One board member of `members` anchoring a vault to an OU only they control
    /// doesn't take the members' slot: the officers-anchored vault still
    /// initializes, and a lookup with the trusted anchor finds only it.
    #[test]
    fun a_rogue_anchor_does_not_take_the_registrants_slot() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let members = make_ou(&mut sc, MEMBER);
        let officers = make_ou(&mut sc, OFFICER);
        let rogue = make_ou(&mut sc, MEMBER);

        initialize(&mut sc, &w, MEMBER, members, rogue, vector[acl::ou(members)], vector[], vector[]);
        initialize(&mut sc, &w, MEMBER, members, officers, vector[acl::ou(members)], vector[], vector[]);

        ts::next_tx(&mut sc, OFFICER);
        let registry = ts::take_shared<OuReceiptVaultRegistry>(&sc);
        let trusted = vault::lookup(&registry, w.storage_unit, members, officers).destroy_some();
        let rogue_vault = vault::lookup(&registry, w.storage_unit, members, rogue).destroy_some();
        assert!(trusted != rogue_vault);
        let v = ts::take_shared_by_id<OuReceiptVault>(&sc, trusted);
        assert!(vault::anchor_ou_id(&v) == officers);
        ts::return_shared(v);
        ts::return_shared(registry);
        sc.end();
    }

    /// Duplicates in the init lists are dropped, so one revoke removes a
    /// principal for good.
    #[test]
    fun initialize_drops_duplicate_principals() {
        let mut sc = ts::begin(ADMIN);
        let w = setup_world(&mut sc);
        let members = make_ou(&mut sc, MEMBER);
        let officers = make_ou(&mut sc, OFFICER);
        let p = acl::player(OUTSIDER);

        initialize(
            &mut sc,
            &w,
            MEMBER,
            members,
            officers,
            vector[p, acl::ou(members), p],
            vector[p, p],
            vector[p, acl::ou(officers), p],
        );

        ts::next_tx(&mut sc, OFFICER);
        let mut v = ts::take_shared<OuReceiptVault>(&sc);
        let officers_ou = ts::take_shared_by_id<OU>(&sc, officers);
        assert!(vault::principals(&v, vault::role_deposit()) == vector[p, acl::ou(members)]);
        assert!(vault::principals(&v, vault::role_withdraw()) == vector[p]);
        assert!(vault::principals(&v, vault::role_edit()) == vector[acl::ou(officers), p]);

        vault::revoke(
            &mut v,
            &officers_ou,
            vector[vault::role_withdraw(), vault::role_edit()],
            vector[p, p],
            sc.ctx(),
        );
        assert!(vault::principals(&v, vault::role_withdraw()) == vector[]);
        assert!(vault::principals(&v, vault::role_edit()) == vector[acl::ou(officers)]);
        ts::return_shared(officers_ou);
        ts::return_shared(v);
        sc.end();
    }
}
