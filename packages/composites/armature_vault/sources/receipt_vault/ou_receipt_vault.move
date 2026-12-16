/// OU receipt vault (`ou_receipt_vault`) — an OU-gated accumulator for warehouse
/// receipts with a dynamic, multi-principal access-control list.
///
/// Players mint standard `multicoin::Balance` receipts via the warehouse_receipts
/// package, then deposit them here. The vault accepts only receipts from the SSU's
/// specific collection (locked at initialization) and accumulates balances per
/// `asset_id` in dynamic object fields.
///
/// Access control:
///   - Each operation is gated by a *role*: `Deposit`, `Withdraw`, or `Edit`.
///   - Each role maps to a list of *principals*. A principal is one of:
///       * `Player { addr }`  — satisfied when `ctx.sender() == addr`,
///       * `Machine { addr }` — same check as `Player`, for a service or bot key
///         that is not an on-chain Player, or
///       * `Ou { ou_id }`     — satisfied when the caller passes the matching `&OU`
///         (`org.id() == ou_id`) and is one of its board members.
///     A caller passes a role check if they satisfy *any* principal listed for it.
///   - `Edit` is ACL administration: holders may batch grant/revoke principals on
///     every role, `Edit` included, via `grant`/`revoke`. The people who can
///     *administer* the vault need not be the people who can *use* it — e.g. AWAR
///     officers hold `Edit` while AWAR/WOLF members hold `Deposit`/`Withdraw`.
///   - Roles are not tied to principal kinds: `Edit`, like every role, may be
///     held by any `Player`, `Machine`, or `Ou` principal and is granted through
///     `grant`. `grant_edit_ou` is a convenience that takes a live `&OU` witness,
///     so the granted Ou id is known to reference a real OU.
///   - **Anchor.** Every vault has one *anchor* OU (`anchor_ou_id`), set at init
///     and always listed on `Edit`. Nobody can revoke it (`EAnchorNotRevocable`),
///     so the anchor's board can always take the vault back: after a board member
///     is removed, the board revokes whatever principals that member granted.
///     An `Ou` principal is satisfied by *any one* board member, so without the
///     anchor a single member could list a principal they alone control — their
///     own `Player`, or an OU they created with themselves as its only member —
///     and revoke the board's OU, keeping the vault after removal (ARMATURE-43).
///   - The anchor changes only by `rotate_anchor_to_successor`, and only to the
///     successor the anchor OU itself recorded by vote when it began migrating
///     (`OUStatus::Migrating`). No single member can move it.
///   - Every `Edit` holder is still trusted while it holds `Edit`: it can grant
///     itself `Withdraw` and drain the vault. The anchor bounds the damage to what
///     is taken before the board acts; it does not make `Edit` safe to hand out.
///   - **Registry.** The registry keys a vault by (storage unit, registrant OU,
///     anchor OU), and `lookup` takes all three. A client looks a vault up with
///     the anchor it expects (for a members vault, the officers OU), so a vault
///     anchored to anyone else is never found under that key, whoever registered
///     it. Only a board member of the registrant can register a vault for it, and
///     only by acting through the vault's anchor can it be re-keyed or freed.
///   - Invariants on `revoke`: (0) the anchor stays on `Edit`
///     (`EAnchorNotRevocable`), (1) `Edit` can never be emptied (`ELastEditor`;
///     a backstop, since the anchor always remains), and (2) the caller must
///     still satisfy `Edit` via `editor_org` after the batch
///     (`EEditorWouldLockSelf`).
///
/// Why the OU indirection (and not a flat address list): it makes board-membership
/// changes and OU *migration* work without re-listing addresses. A migrated OU
/// gets a new object id. The migration path: the anchor OU votes to migrate
/// (SpawnOU sets its status to `Migrating { successor_ou_id }`); anyone then calls
/// `rotate_anchor_to_successor`, which lists the successor on `Edit` and makes it
/// the anchor (re-keying the registry); the successor's board revokes the old OU
/// when it is ready.
///
/// Run the rotation before the old OU can be destroyed. `ou::destroy` is
/// permissionless once the OU is migrating and its treasury, capability vault and
/// entries are empty, and a destroyed anchor can't be rotated, which freezes the
/// vault's `Edit` for good. The successor is created inside the SpawnOU call, so
/// the rotation can't share its transaction. If the anchor OU holds nothing when
/// SpawnOU executes, deposit a dust coin into its treasury first
/// (`treasury_vault::deposit` is permissionless) so destruction waits for a
/// `TransferAssets` that runs after the rotation.
///
/// The `multicoin` and `warehouse_receipts` types used here MUST resolve to the
/// same on-chain packages the receipts are minted from (the trinary-exchange
/// c8-live publish) — otherwise the `Balance` / `VaultConfig` types diverge and
/// receipts cannot be deposited.
///
/// Since Cycle 8 (world v1) a storage unit is a world `Entity`, and
/// `storage_unit_id` throughout this module is that entity's id, read from the
/// warehouse_receipts `VaultConfig` bound to it.
module armature_vault::ou_receipt_vault {
    use armature::ou::OU;
    use multicoin::multicoin::Balance;
    use roles::acl::{Self as acl, Principal};
    use sui::{dynamic_object_field as dof, event, table::{Self, Table}, vec_map::{Self, VecMap}};
    use warehouse_receipts::vault::VaultConfig;

    // === Roles ===

    public enum Role has copy, drop, store {
        Deposit,
        Withdraw,
        Edit,
    }

    public fun role_deposit(): Role { Role::Deposit }

    public fun role_withdraw(): Role { Role::Withdraw }

    public fun role_edit(): Role { Role::Edit }

    // === Errors ===

    #[error(code = 0)]
    const ENotAuthorized: vector<u8> =
        b"Sender does not satisfy any principal for the required role";
    #[error(code = 1)]
    const EInsufficientVaultBalance: vector<u8> = b"Insufficient balance in the receipt vault";
    #[error(code = 2)]
    const EWrongCollection: vector<u8> =
        b"Receipt collection_id does not match this vault's collection";
    #[error(code = 3)]
    const EVaultAlreadyExists: vector<u8> =
        b"A receipt vault already exists for this OU at this storage unit";
    #[error(code = 4)]
    const ELastEditor: vector<u8> =
        b"Cannot remove the last Edit principal — the vault would be unadministrable";
    #[error(code = 5)]
    const EInvalidArguments: vector<u8> =
        b"Invalid arguments (e.g. parallel vectors of different lengths)";
    #[error(code = 6)]
    const EZeroAmount: vector<u8> = b"Amount must be greater than zero";
    #[error(code = 7)]
    const EEditorWouldLockSelf: vector<u8> =
        b"Revocation would leave the caller unable to administer the vault";
    #[error(code = 8)]
    const EVaultNonEmpty: vector<u8> =
        b"Vault holds at least one non-empty asset balance — drain before deinit";
    #[error(code = 9)]
    const EVaultRegistryMismatch: vector<u8> = b"Registry slot does not point at this vault";
    // Code 10 (EStorageUnitMismatch) is retired: since Cycle 8 the storage unit is
    // read from the VaultConfig, so there is no separate StorageUnit to mismatch.
    // Code 11 (EEmptyEditPrincipals) is retired: the anchor is always on `Edit`.
    #[error(code = 12)]
    const EAnchorNotRevocable: vector<u8> =
        b"The anchor OU cannot be revoked from Edit; it moves only to its migration successor";
    #[error(code = 13)]
    const EAnchorMismatch: vector<u8> = b"The passed OU is not this vault's anchor";
    #[error(code = 14)]
    const EAnchorNotMigrating: vector<u8> =
        b"The anchor OU is not migrating, so it has no successor to rotate to";
    #[error(code = 15)]
    const ENotSuccessor: vector<u8> =
        b"The passed OU is not the successor the anchor OU recorded";
    #[error(code = 16)]
    const EAnchorRequired: vector<u8> =
        b"This call must be made acting as the vault's anchor OU";

    // === Structs ===

    /// Composite key used in the registry table: the SSU, the *registrant* OU the
    /// vault was registered for, and the vault's *anchor* OU. The anchor is part
    /// of the key so that a vault anchored to an OU the registrant's board doesn't
    /// trust can never sit where a client looks for the trusted one.
    public struct VaultKey has copy, drop, store {
        storage_unit_id: ID,
        registrant_ou_id: ID,
        anchor_ou_id: ID,
    }

    /// Shared singleton registry mapping (storage_unit_id, registrant_ou_id,
    /// anchor_ou_id) → vault id.
    public struct OuReceiptVaultRegistry has key {
        id: UID,
        vaults: Table<VaultKey, ID>,
    }

    /// Shared per-(StorageUnit, ...) vault.
    /// Accepts only receipts from `collection_id`. Per-asset balances are stored as
    /// dynamic object fields keyed by asset_id (u64). The ACL maps each role to its
    /// list of principals.
    public struct OuReceiptVault has key {
        id: UID,
        storage_unit_id: ID,
        collection_id: ID,
        acl: VecMap<Role, vector<Principal>>,
        /// M2: number of asset_ids with a live dynamic-object-field entry. Bumped
        /// by `deposit_receipt` when a new asset_id is added; decremented by
        /// `withdraw_receipt` when the last balance for an asset_id is drained.
        /// `deinitialize_ou_vault` asserts this is zero before freeing the
        /// registry slot.
        non_empty_assets: u64,
        /// M2: which registrant OU the registry currently keys this vault under.
        /// Set at init from `registrant_org.id()`; updated by `update_registry_key`.
        /// `deinitialize_ou_vault` uses this to find the right slot to remove,
        /// so the caller doesn't need to track migration history out-of-band.
        registrant_ou_id: ID,
        /// The OU that is always on `Edit` and can't be revoked (see the module
        /// doc). Set at init; changed only by `rotate_anchor_to_successor`.
        anchor_ou_id: ID,
    }

    // === Module initializer ===

    fun init(ctx: &mut TxContext) {
        transfer::share_object(OuReceiptVaultRegistry {
            id: object::new(ctx),
            vaults: table::new(ctx),
        });
    }

    // === Events ===

    public struct VaultInitializedEvent has copy, drop {
        vault_id: ID,
        registrant_ou_id: ID,
        anchor_ou_id: ID,
        storage_unit_id: ID,
        collection_id: ID,
    }

    /// Emitted when a vault's registry key changes: by `update_registry_key` (new
    /// registrant) and by `rotate_anchor_to_successor` (new anchor). Indexers
    /// rebuilding the registry move the vault from the previous key to the new one.
    public struct RegistryKeyUpdatedEvent has copy, drop {
        vault_id: ID,
        storage_unit_id: ID,
        previous_registrant_ou_id: ID,
        registrant_ou_id: ID,
        previous_anchor_ou_id: ID,
        anchor_ou_id: ID,
        by: address,
    }

    /// M2: emitted when a vault is deinitialized — its registry slot is freed and
    /// its ACL is wiped. The vault object itself remains as an orphan (Sui shared
    /// objects cannot be deleted), but is no longer discoverable via `lookup` and
    /// no caller can satisfy any role on it.
    public struct VaultDeinitializedEvent has copy, drop {
        vault_id: ID,
        /// The `registrant_ou_id` component of the `VaultKey` that was freed —
        /// equivalently `vault.registrant_ou_id` at the moment of deinit. After
        /// a prior `update_registry_key` migration this is the *current* registrant
        /// OU id, not the original initializer's. Indexers should treat it as the
        /// registry-key half, not the caller's identity.
        registrant_ou_id: ID,
        /// The `anchor_ou_id` component of the freed key.
        anchor_ou_id: ID,
        by: address,
    }

    public struct DepositEvent has copy, drop {
        vault_id: ID,
        collection_id: ID,
        asset_id: u64,
        amount: u64,
        depositor: address,
    }

    public struct WithdrawEvent has copy, drop {
        vault_id: ID,
        collection_id: ID,
        asset_id: u64,
        amount: u64,
        withdrawer: address,
    }

    public struct AclGrantedEvent has copy, drop {
        vault_id: ID,
        role: Role,
        principal: Principal,
        by: address,
    }

    public struct AclRevokedEvent has copy, drop {
        vault_id: ID,
        role: Role,
        principal: Principal,
        by: address,
    }

    /// Emitted when a vault's anchor is set: at init (`previous_anchor_ou_id`
    /// none) and on `rotate_anchor_to_successor` (the old anchor).
    public struct AnchorSetEvent has copy, drop {
        vault_id: ID,
        anchor_ou_id: ID,
        previous_anchor_ou_id: Option<ID>,
        by: address,
    }

    // === Authorization (internal) ===

    /// True if `sender` satisfies *some* principal listed for `role`, using `org` as
    /// the OU context. False if the role is absent or no principal matches.
    fun satisfies_role(vault: &OuReceiptVault, role: Role, org: &OU, sender: address): bool {
        if (!vault.acl.contains(&role)) { return false };
        let principals = vault.acl.get(&role);
        let n = principals.length();
        let mut i = 0;
        while (i < n) {
            if (acl::satisfies(&principals[i], org, sender)) {
                return true
            };
            i = i + 1;
        };
        false
    }

    /// Aborts with `ENotAuthorized` unless `satisfies_role` holds.
    fun assert_role(vault: &OuReceiptVault, role: Role, org: &OU, sender: address) {
        assert!(satisfies_role(vault, role, org, sender), ENotAuthorized);
    }

    // === Public: lifecycle ===

    /// Initialize a vault on the storage unit (world entity) `vault_config` is bound to.
    ///
    /// The caller must be a board member of `registrant_org`. `registrant_org` is
    /// used only as the registry key and for caller authorization — it is NOT
    /// automatically seeded into the Edit role.
    ///
    /// `anchor_org` becomes the vault's anchor (see the module doc): it is listed
    /// first on `Edit` and can never be revoked. The live `&OU` witness guarantees
    /// the anchor is a real OU, so its board can always be reached.
    ///
    /// `deposit_principals`, `withdraw_principals`, and `edit_principals` are the
    /// caller-supplied initial ACL entries for those roles — pass empty vectors to
    /// leave a role with no principals (Edit still holds the anchor) and populate
    /// it later via `grant`/`grant_edit_ou`. Listing the anchor in
    /// `edit_principals` is allowed and adds nothing.
    ///
    /// This separation lets deployers express "officers have Edit, members have
    /// Deposit/Withdraw" in a single init call: pass the officer OU as
    /// `anchor_org` and the member OU's Ou principal in
    /// `deposit_principals`/`withdraw_principals`, with the member OU as
    /// `registrant_org` so the vault is directly discoverable under the member
    /// OU's registry key.
    ///
    /// Duplicates in any list are dropped.
    ///
    /// Reverts if a vault for this (SSU, registrant_org, anchor_org) already exists.
    ///
    /// F1 (#3): `vault_config` is the `warehouse_receipts::vault::VaultConfig` for
    /// the SSU. It is the on-chain authoritative record that a specific
    /// `Collection` was created for a specific world entity: warehouse_receipts
    /// derives exactly one config per entity and only it can create one. Both
    /// `storage_unit_id` (the config's `entity_id`) and `collection_id` come from
    /// the config, so a caller cannot pair a collection with the wrong SSU and
    /// permanently misconfigure the vault.
    ///
    /// No owner `AccessCap` for the SSU is required: any board member of
    /// `registrant_org` may call this, so the SSU owner and the OU board member
    /// can be different accounts.
    public fun initialize_ou_vault(
        registry: &mut OuReceiptVaultRegistry,
        registrant_org: &OU,
        anchor_org: &OU,
        vault_config: &VaultConfig,
        deposit_principals: vector<Principal>,
        withdraw_principals: vector<Principal>,
        edit_principals: vector<Principal>,
        ctx: &mut TxContext,
    ) {
        assert!(registrant_org.is_governance_member(ctx.sender()), ENotAuthorized);

        // F1: the SSU and the collection both come from the VaultConfig.
        let storage_unit_id = vault_config.entity_id();
        let collection_id = vault_config.collection_id();

        let registrant_ou_id = registrant_org.id();
        let anchor_ou_id = anchor_org.id();
        let key = VaultKey { storage_unit_id, registrant_ou_id, anchor_ou_id };
        assert!(!table::contains(&registry.vaults, key), EVaultAlreadyExists);

        // Each role's list is a set: `remove_principal` removes one copy, so a
        // duplicate seeded here would survive a revoke.
        let mut vault_acl = vec_map::empty<Role, vector<Principal>>();
        if (!deposit_principals.is_empty()) {
            vault_acl.insert(Role::Deposit, dedup(deposit_principals));
        };
        if (!withdraw_principals.is_empty()) {
            vault_acl.insert(Role::Withdraw, dedup(withdraw_principals));
        };
        vault_acl.insert(Role::Edit, with_anchor_first(anchor_ou_id, edit_principals));

        let vault = OuReceiptVault {
            id: object::new(ctx),
            storage_unit_id,
            collection_id,
            acl: vault_acl,
            non_empty_assets: 0,
            registrant_ou_id,
            anchor_ou_id,
        };
        let vault_id = object::id(&vault);

        event::emit(VaultInitializedEvent {
            vault_id,
            registrant_ou_id,
            anchor_ou_id,
            storage_unit_id,
            collection_id,
        });

        let sender = ctx.sender();
        event::emit(AnchorSetEvent {
            vault_id,
            anchor_ou_id,
            previous_anchor_ou_id: option::none(),
            by: sender,
        });
        let mut role_idx = 0;
        while (role_idx < vault.acl.length()) {
            let (role, principals) = vault.acl.get_entry_by_idx(role_idx);
            let n = principals.length();
            let mut i = 0;
            while (i < n) {
                event::emit(AclGrantedEvent {
                    vault_id,
                    role: *role,
                    principal: principals[i],
                    by: sender,
                });
                i = i + 1;
            };
            role_idx = role_idx + 1;
        };

        table::add(&mut registry.vaults, key, vault_id);
        transfer::share_object(vault);
    }

    // === Public: deposit / withdraw ===

    /// Deposit a warehouse receipt. The caller must satisfy the `Deposit` role using
    /// `org` as their OU context (or be a bare `Player` or `Machine` deposit
    /// principal, in which case any `&OU` may be passed). Receipt must belong to the
    /// vault's collection.
    public fun deposit_receipt(
        vault: &mut OuReceiptVault,
        org: &OU,
        receipt: Balance,
        ctx: &mut TxContext,
    ) {
        let sender = ctx.sender();
        assert_role(vault, Role::Deposit, org, sender);
        assert!(receipt.collection_id() == vault.collection_id, EWrongCollection);
        // M4/L2: reject zero-value deposits so a Deposit-only principal cannot
        // unilaterally grow the vault's DOF set with phantom entries.
        assert!(receipt.value() > 0, EZeroAmount);

        let asset_id = receipt.asset_id();
        let amount = receipt.value();

        if (dof::exists(&vault.id, asset_id)) {
            let stored: &mut Balance = dof::borrow_mut(&mut vault.id, asset_id);
            stored.join(receipt, ctx);
        } else {
            dof::add(&mut vault.id, asset_id, receipt);
            // M2: new asset_id slot — bump the live-asset counter.
            vault.non_empty_assets = vault.non_empty_assets + 1;
        };

        event::emit(DepositEvent {
            vault_id: object::id(vault),
            collection_id: vault.collection_id,
            asset_id,
            amount,
            depositor: sender,
        });
    }

    /// Withdraw a specific amount for a given asset_id. The caller must satisfy the
    /// `Withdraw` role using `org` as their OU context. Returns the split Balance.
    public fun withdraw_receipt(
        vault: &mut OuReceiptVault,
        org: &OU,
        asset_id: u64,
        amount: u64,
        ctx: &mut TxContext,
    ): Balance {
        let sender = ctx.sender();
        assert_role(vault, Role::Withdraw, org, sender);
        // F3: reject zero-amount withdrawals so indexers don't see spurious WithdrawEvents.
        assert!(amount > 0, EZeroAmount);

        assert!(dof::exists(&vault.id, asset_id), EInsufficientVaultBalance);
        let stored: &mut Balance = dof::borrow_mut(&mut vault.id, asset_id);
        assert!(stored.value() >= amount, EInsufficientVaultBalance);

        let withdrawn = stored.split(amount, ctx);

        if (stored.value() == 0) {
            let zero: Balance = dof::remove(&mut vault.id, asset_id);
            zero.destroy_zero();
            // M2: asset_id slot drained — decrement the live-asset counter.
            vault.non_empty_assets = vault.non_empty_assets - 1;
        };

        event::emit(WithdrawEvent {
            vault_id: object::id(vault),
            collection_id: vault.collection_id,
            asset_id,
            amount,
            withdrawer: sender,
        });

        withdrawn
    }

    // === Public: ACL administration (Edit role) ===

    /// Batch-grant principals to roles. The caller must satisfy the `Edit` role using
    /// `editor_org` as their OU context. `roles` and `principals` are parallel vectors
    /// (same length); each (role, principal) pair is added if not already present.
    public fun grant(
        vault: &mut OuReceiptVault,
        editor_org: &OU,
        roles: vector<Role>,
        principals: vector<Principal>,
        ctx: &TxContext,
    ) {
        let sender = ctx.sender();
        assert_role(vault, Role::Edit, editor_org, sender);
        // F5: distinct error code so callers can tell bad-input from auth failure.
        assert!(roles.length() == principals.length(), EInvalidArguments);

        let vault_id = object::id(vault);
        let n = roles.length();
        let mut i = 0;
        while (i < n) {
            let role = roles[i];
            let principal = principals[i];
            // L1: only emit on real state change.
            let changed = add_principal(vault, role, principal);
            if (changed) {
                event::emit(AclGrantedEvent { vault_id, role, principal, by: sender });
            };
            i = i + 1;
        };
    }

    /// Grant the Edit role to an OU, validated by a live `&OU` witness. Unlike
    /// `grant`, which accepts any principal, this guarantees the Ou id references
    /// a real OU.
    public fun grant_edit_ou(
        vault: &mut OuReceiptVault,
        editor_org: &OU,
        target_org: &OU,
        ctx: &TxContext,
    ) {
        let sender = ctx.sender();
        assert_role(vault, Role::Edit, editor_org, sender);

        let vault_id = object::id(vault);
        let principal = acl::ou(target_org.id());
        let changed = add_principal(vault, Role::Edit, principal);
        if (changed) {
            event::emit(AclGrantedEvent {
                vault_id,
                role: Role::Edit,
                principal,
                by: sender,
            });
        };
    }

    /// Batch-revoke principals from roles. The caller must satisfy the `Edit` role
    /// using `editor_org`. Each (role, principal) pair is removed if present.
    /// Aborts `EAnchorNotRevocable` if any pair names the anchor OU on `Edit`
    /// (move it with `rotate_anchor_to_successor` instead), and `ELastEditor` if a
    /// revocation would leave `Edit` with no principals.
    public fun revoke(
        vault: &mut OuReceiptVault,
        editor_org: &OU,
        roles: vector<Role>,
        principals: vector<Principal>,
        ctx: &TxContext,
    ) {
        let sender = ctx.sender();
        assert_role(vault, Role::Edit, editor_org, sender);
        // F5: distinct error code for bad input vs. auth failure.
        assert!(roles.length() == principals.length(), EInvalidArguments);

        let vault_id = object::id(vault);
        let n = roles.length();

        // L1: track which (role, principal) pairs actually changed state. Defer all
        // event emission until after the brick-guards (F2) and only emit for real
        // changes (L1).
        let anchor = acl::ou(vault.anchor_ou_id);
        let mut changed_mask: vector<bool> = vector[];
        let mut i = 0;
        while (i < n) {
            let role = roles[i];
            let principal = principals[i];
            // ARMATURE-43: the anchor never leaves Edit, so its board can always
            // undo what a removed member granted.
            assert!(role != Role::Edit || principal != anchor, EAnchorNotRevocable);
            let changed = remove_principal(vault, role, principal);
            changed_mask.push_back(changed);
            i = i + 1;
        };

        // Brick-guard 1: Edit list must remain non-empty. A backstop: the anchor
        // check above already keeps one Edit principal. The Edit entry itself
        // still exists: assert_role above required it, and remove_principal
        // never removes a role's entry.
        assert!(vault.acl.get(&Role::Edit).length() > 0, ELastEditor);
        // H1: brick-guard 2 — the caller must still satisfy Edit using editor_org,
        // so an editor can't lock itself out by mistake. This is the post-state
        // version of assert_role(Edit, ...) — it would have succeeded entering
        // revoke; the assertion forces it to still hold on exit.
        assert!(satisfies_role(vault, Role::Edit, editor_org, sender), EEditorWouldLockSelf);

        // F2 + L1: emit events only now (after guards), and only for state-changing pairs.
        let mut j = 0;
        while (j < n) {
            if (changed_mask[j]) {
                event::emit(AclRevokedEvent {
                    vault_id,
                    role: roles[j],
                    principal: principals[j],
                    by: sender,
                });
            };
            j = j + 1;
        };
    }

    /// Move the anchor to the successor the anchor OU recorded when it began
    /// migrating, and list the successor on `Edit`. Permissionless: the authority
    /// is the anchor OU's own vote, which set `OUStatus::Migrating {
    /// successor_ou_id }`. The old OU stays on `Edit` as an ordinary principal, so
    /// both boards can act during cutover; the successor's board revokes it later.
    ///
    /// Call it before the old OU's last `TransferAssets`. `ou::destroy` is
    /// permissionless once its treasury and capability vault are empty, and a
    /// destroyed anchor can't be passed here.
    ///
    /// The anchor is part of the registry key, so the vault moves to (SSU,
    /// registrant, successor) in `registry`.
    ///
    /// Aborts `EAnchorMismatch` unless `anchor_org` is the anchor,
    /// `EAnchorNotMigrating` unless it is migrating, `ENotSuccessor` unless
    /// `successor_org` is its recorded successor, `ENotAuthorized` on a
    /// deinitialized vault, `EVaultRegistryMismatch` if the registry slot doesn't
    /// point at this vault, and `EVaultAlreadyExists` if the successor's key is
    /// taken (by a vault the successor anchors, which its board can free).
    public fun rotate_anchor_to_successor(
        registry: &mut OuReceiptVaultRegistry,
        vault: &mut OuReceiptVault,
        anchor_org: &OU,
        successor_org: &OU,
        ctx: &TxContext,
    ) {
        // A deinitialized vault has an empty ACL; don't bring it back.
        assert!(vault.acl.contains(&Role::Edit), ENotAuthorized);
        let previous = vault.anchor_ou_id;
        assert!(anchor_org.id() == previous, EAnchorMismatch);
        let status = anchor_org.status();
        assert!(status.is_migrating(), EAnchorNotMigrating);
        let successor_ou_id = successor_org.id();
        assert!(status.successor_ou_id() == successor_ou_id, ENotSuccessor);

        let vault_id = object::id(vault);
        let sender = ctx.sender();
        let storage_unit_id = vault.storage_unit_id;
        let registrant_ou_id = vault.registrant_ou_id;
        move_registry_slot(
            registry,
            vault_id,
            VaultKey { storage_unit_id, registrant_ou_id, anchor_ou_id: previous },
            VaultKey { storage_unit_id, registrant_ou_id, anchor_ou_id: successor_ou_id },
            sender,
        );
        vault.anchor_ou_id = successor_ou_id;
        let principal = acl::ou(successor_ou_id);
        if (add_principal(vault, Role::Edit, principal)) {
            event::emit(AclGrantedEvent { vault_id, role: Role::Edit, principal, by: sender });
        };
        event::emit(AnchorSetEvent {
            vault_id,
            anchor_ou_id: successor_ou_id,
            previous_anchor_ou_id: option::some(previous),
            by: sender,
        });
    }

    // === Registry maintenance ===

    /// F4: re-key the registry entry for this vault to a new registrant OU, e.g.
    /// after the registrant migrated. The anchor half of the key is unchanged.
    ///
    /// The caller must act through the vault's anchor (`editor_org` is the anchor
    /// and the caller is on its board, `EAnchorRequired`; holding `Edit` as a
    /// `Player` or `Machine` is not enough) and be a board member of `new_registrant_org`
    /// (`ENotAuthorized`), the same check `initialize_ou_vault` makes of the
    /// registrant. Aborts `EVaultRegistryMismatch` if the current slot doesn't
    /// point at this vault and `EVaultAlreadyExists` if the new one is taken.
    ///
    /// This does NOT alter the ACL. It only keeps `lookup(...)` discoverable
    /// under the new registrant OU's identity.
    public fun update_registry_key(
        registry: &mut OuReceiptVaultRegistry,
        vault: &mut OuReceiptVault,
        editor_org: &OU,
        new_registrant_org: &OU,
        ctx: &TxContext,
    ) {
        let sender = ctx.sender();
        assert_role(vault, Role::Edit, editor_org, sender);
        // Acting as the anchor means sitting on its board: a Player or Machine
        // Edit principal satisfies `assert_role` with any OU passed in.
        assert!(
            editor_org.id() == vault.anchor_ou_id && editor_org.is_governance_member(sender),
            EAnchorRequired,
        );
        assert!(new_registrant_org.is_governance_member(sender), ENotAuthorized);

        let storage_unit_id = vault.storage_unit_id;
        let anchor_ou_id = vault.anchor_ou_id;
        let new_registrant_ou_id = new_registrant_org.id();
        move_registry_slot(
            registry,
            object::id(vault),
            VaultKey { storage_unit_id, registrant_ou_id: vault.registrant_ou_id, anchor_ou_id },
            VaultKey { storage_unit_id, registrant_ou_id: new_registrant_ou_id, anchor_ou_id },
            sender,
        );
        // M2: keep the vault's self-reported registrant org in sync so
        // `deinitialize_ou_vault` can later find the right slot to free.
        vault.registrant_ou_id = new_registrant_ou_id;
    }

    /// M2: free the registry slot for this vault's (SSU, `vault.registrant_ou_id`,
    /// `vault.anchor_ou_id`) key and effectively brick the vault by clearing its
    /// ACL. The caller must act through the anchor (`editor_org` is the anchor and
    /// the caller is on its board, `EAnchorRequired`), and the vault must be empty
    /// (`non_empty_assets == 0`).
    /// Only the anchor may do this because it wipes the anchor too.
    ///
    /// Sui shared objects cannot be deleted once shared (see
    /// `sui::transfer::share_object` doc: "once an object is shared, it will stay
    /// shared forever"). So this function does not destroy the vault object — it
    /// orphans it. Subsequent `deposit_receipt` / `withdraw_receipt` / `grant` /
    /// `revoke` / `grant_edit_ou` / `update_registry_key` calls all go through
    /// `assert_role(...)` which now aborts `ENotAuthorized` because the ACL is
    /// empty. The orphan is harmless: no DOFs, no admin path, not discoverable
    /// via the registry.
    ///
    /// After `update_registry_key` or `rotate_anchor_to_successor` the slot is
    /// keyed by the new OU ids. The vault tracks both halves (`registrant_ou_id`,
    /// `anchor_ou_id`) and uses them to locate the slot.
    public fun deinitialize_ou_vault(
        registry: &mut OuReceiptVaultRegistry,
        vault: &mut OuReceiptVault,
        editor_org: &OU,
        ctx: &TxContext,
    ) {
        let sender = ctx.sender();
        assert_role(vault, Role::Edit, editor_org, sender);
        // Acting as the anchor means sitting on its board: a Player or Machine
        // Edit principal satisfies `assert_role` with any OU passed in.
        assert!(
            editor_org.id() == vault.anchor_ou_id && editor_org.is_governance_member(sender),
            EAnchorRequired,
        );
        assert!(vault.non_empty_assets == 0, EVaultNonEmpty);

        let key = VaultKey {
            storage_unit_id: vault.storage_unit_id,
            registrant_ou_id: vault.registrant_ou_id,
            anchor_ou_id: vault.anchor_ou_id,
        };
        // The registry slot must exist and point at *this* vault. Mirrors the
        // cross-vault safety check in `update_registry_key`.
        assert!(table::contains(&registry.vaults, key), EInvalidArguments);
        assert!(*table::borrow(&registry.vaults, key) == object::id(vault), EVaultRegistryMismatch);
        let vault_id = table::remove(&mut registry.vaults, key);
        let freed_registrant_ou_id = vault.registrant_ou_id;

        // Brick the ACL. Any subsequent assert_role aborts ENotAuthorized.
        while (!vault.acl.is_empty()) {
            vault.acl.pop();
        };

        event::emit(VaultDeinitializedEvent {
            vault_id,
            registrant_ou_id: freed_registrant_ou_id,
            anchor_ou_id: vault.anchor_ou_id,
            by: sender,
        });
    }

    // === ACL mutation (internal) ===

    /// Returns true iff the principal was actually added (i.e. state changed).
    fun add_principal(vault: &mut OuReceiptVault, role: Role, principal: Principal): bool {
        if (!vault.acl.contains(&role)) {
            vault.acl.insert(role, vector[principal]);
            return true
        };
        let list = vault.acl.get_mut(&role);
        if (list.contains(&principal)) {
            return false
        };
        list.push_back(principal);
        true
    }

    /// `Ou { anchor_ou_id }` followed by `principals`, without duplicates.
    fun with_anchor_first(anchor_ou_id: ID, principals: vector<Principal>): vector<Principal> {
        let mut out = vector[acl::ou(anchor_ou_id)];
        principals.do!(|p| if (!out.contains(&p)) out.push_back(p));
        out
    }

    /// `principals` in order, without duplicates.
    fun dedup(principals: vector<Principal>): vector<Principal> {
        let mut out = vector[];
        principals.do!(|p| if (!out.contains(&p)) out.push_back(p));
        out
    }

    /// Move this vault's registry entry from `old_key` to `new_key`. Aborts
    /// `EVaultRegistryMismatch` unless `old_key` points at `vault_id`, and
    /// `EVaultAlreadyExists` if `new_key` is taken.
    fun move_registry_slot(
        registry: &mut OuReceiptVaultRegistry,
        vault_id: ID,
        old_key: VaultKey,
        new_key: VaultKey,
        by: address,
    ) {
        // Cross-vault safety: the slot must really hold this vault.
        assert!(table::contains(&registry.vaults, old_key), EVaultRegistryMismatch);
        assert!(*table::borrow(&registry.vaults, old_key) == vault_id, EVaultRegistryMismatch);
        assert!(!table::contains(&registry.vaults, new_key), EVaultAlreadyExists);
        table::remove(&mut registry.vaults, old_key);
        table::add(&mut registry.vaults, new_key, vault_id);
        event::emit(RegistryKeyUpdatedEvent {
            vault_id,
            storage_unit_id: new_key.storage_unit_id,
            previous_registrant_ou_id: old_key.registrant_ou_id,
            registrant_ou_id: new_key.registrant_ou_id,
            previous_anchor_ou_id: old_key.anchor_ou_id,
            anchor_ou_id: new_key.anchor_ou_id,
            by,
        });
    }

    /// Returns true iff the principal was actually removed (i.e. state changed).
    fun remove_principal(vault: &mut OuReceiptVault, role: Role, principal: Principal): bool {
        if (!vault.acl.contains(&role)) {
            return false
        };
        let list = vault.acl.get_mut(&role);
        let (found, idx) = list.index_of(&principal);
        if (!found) {
            return false
        };
        list.remove(idx);
        true
    }

    // === View Functions ===

    /// Look up the vault registered for `registrant_ou_id` at `storage_unit_id`
    /// and anchored to `anchor_ou_id`. Pass the anchor you trust (for a members
    /// vault, the officers OU); a vault anchored elsewhere is not returned.
    public fun lookup(
        registry: &OuReceiptVaultRegistry,
        storage_unit_id: ID,
        registrant_ou_id: ID,
        anchor_ou_id: ID,
    ): Option<ID> {
        let key = VaultKey { storage_unit_id, registrant_ou_id, anchor_ou_id };
        if (table::contains(&registry.vaults, key)) {
            option::some(*table::borrow(&registry.vaults, key))
        } else {
            option::none()
        }
    }

    public fun storage_unit_id(vault: &OuReceiptVault): ID {
        vault.storage_unit_id
    }

    public fun collection_id(vault: &OuReceiptVault): ID {
        vault.collection_id
    }

    /// The anchor OU: always on `Edit`, never revocable (see the module doc).
    public fun anchor_ou_id(vault: &OuReceiptVault): ID {
        vault.anchor_ou_id
    }

    /// Returns the list of principals for a role (empty if the role is unset).
    public fun principals(vault: &OuReceiptVault, role: Role): vector<Principal> {
        if (vault.acl.contains(&role)) {
            *vault.acl.get(&role)
        } else {
            vector[]
        }
    }

    /// Returns the vault's accumulated balance for a given asset_id.
    public fun vault_balance(vault: &OuReceiptVault, asset_id: u64): u64 {
        if (dof::exists(&vault.id, asset_id)) {
            let stored: &Balance = dof::borrow(&vault.id, asset_id);
            stored.value()
        } else {
            0
        }
    }

    // === Test Functions ===

    /// Construct + share a vault directly, seeding the full ACL, bypassing the
    /// SSU/registry setup (anchoring a real StorageUnit needs the full world
    /// bootstrap; the ACL paths under test never touch the StorageUnit).
    ///
    /// The anchor is the first `Ou` principal on `Edit`, as `initialize_ou_vault`
    /// lists it first. With no `Ou` on `Edit` it is the zero ID, which no
    /// principal matches, so the vault has no anchor.
    #[test_only]
    public fun new_for_testing(
        storage_unit_id: ID,
        collection_id: ID,
        acl_map: VecMap<Role, vector<Principal>>,
        ctx: &mut TxContext,
    ): OuReceiptVault {
        let mut anchor_ou_id = object::id_from_address(@0x0);
        if (acl_map.contains(&Role::Edit)) {
            let edits = acl_map.get(&Role::Edit);
            let found = edits.find_index!(|p| acl::ou_id(p).is_some());
            if (found.is_some()) {
                anchor_ou_id = acl::ou_id(&edits[found.destroy_some()]).destroy_some();
            };
        };
        // `registrant_ou_id` is set to a sentinel zero-id by default. Tests
        // that *only* exercise ACL paths (most of the suite) can leave it alone.
        // Tests that touch the registry (lookup / update_registry_key /
        // deinitialize) MUST call `set_registrant_ou_id_for_testing` after
        // construction to match the key they register — otherwise
        // `deinitialize_ou_vault` will look up the sentinel slot and abort
        // `EInvalidArguments`. We intentionally don't assert non-zero in deinit
        // because the sentinel is a legitimate `ID` value in production, just
        // unlikely; the doc + helper make the test-side contract explicit.
        OuReceiptVault {
            id: object::new(ctx),
            storage_unit_id,
            collection_id,
            acl: acl_map,
            non_empty_assets: 0,
            registrant_ou_id: object::id_from_address(@0x0),
            anchor_ou_id,
        }
    }

    #[test_only]
    public fun set_registrant_ou_id_for_testing(
        vault: &mut OuReceiptVault,
        registrant_ou_id: ID,
    ) {
        vault.registrant_ou_id = registrant_ou_id;
    }

    #[test_only]
    public fun share_for_testing(vault: OuReceiptVault) {
        transfer::share_object(vault)
    }

    #[test_only]
    public fun init_for_testing(ctx: &mut TxContext) {
        init(ctx)
    }

    #[test_only]
    public fun register_for_testing(
        registry: &mut OuReceiptVaultRegistry,
        storage_unit_id: ID,
        registrant_ou_id: ID,
        anchor_ou_id: ID,
        vault_id: ID,
    ) {
        table::add(
            &mut registry.vaults,
            VaultKey { storage_unit_id, registrant_ou_id, anchor_ou_id },
            vault_id,
        );
    }
}
