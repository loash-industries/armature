# armature_vault

Shared resources whose access is a role-based list of principals keyed on [armature](https://github.com/loash-industries/armature) OU identity. Two modules use it:

- [`ou_receipt_vault`](#armature_vaultou_receipt_vault): a vault for [warehouse receipts](https://github.com/loash-industries/warehouse-receipts) on one Storage Unit.
- [`keyspace`](#armature_vaultkeyspace): an access list for Seal-encrypted content stored off-chain.

Both depend on [`roles::acl`](#rolesacl) for the caller identity.

- [docs/keyspace-indexing.md](../../../docs/keyspace-indexing.md): rebuilding keyspace state from events.
- [docs/registrant-ou-edit-decoupling.md](../../../docs/registrant-ou-edit-decoupling.md): why the vault's registry key and its `Edit` role are separate.

## `roles::acl`

The caller identity lives in the [`roles`](../../primitives/roles) primitive. A `Principal` is one of:

- `player(addr)`: satisfied when the sender is `addr`.
- `machine(addr)`: the same check, for a service or bot key that isn't an on-chain Player.
- `ou(ou_id)`: satisfied when the caller passes that `&OU` and is one of its current board members.

Each module defines its own `Role` enum and maps each role to a list of principals. A caller holds a role if they satisfy **any** principal listed for it.

**Every role check takes an `&OU`,** including checks a `player` or `machine` principal passes. Those principals match whatever OU is passed, so a caller listed directly may pass any OU.

Until Cycle 8 the vault shipped its own copy as `armature_vault::acl`. Cycle 8's fresh publish switched it to `roles::acl`, so a `Principal` is now a `roles` type: build one with `<roles package>::acl::ou(...)` etc., not the vault's package ID.

## `armature_vault::ou_receipt_vault`

Players mint `multicoin::Balance` receipts with the warehouse_receipts package, which turns items in an EVE storage unit (a world v1 `Entity`) into fungible bearer tokens, then deposit them here.

### Lifecycle

1. **`initialize_ou_vault`**: a board member of `registrant_org` creates a vault for one Storage Unit. They pass the SSU's warehouse_receipts `VaultConfig`: the vault takes both the SSU (the config's `entity_id`) and the collection from it, and accepts only receipts from that collection. They also pass an **anchor** OU (`anchor_org`, see below), which is always on `Edit`, and the starting principals for each role; any list may be empty. The SSU owner doesn't need to sign.
2. **`deposit_receipt`**: a `Deposit` holder adds a receipt from the vault's collection. Balances are kept per `asset_id` in dynamic object fields. Zero-value receipts are rejected.
3. **`withdraw_receipt`**: a `Withdraw` holder takes an amount of one `asset_id` and receives it as a `Balance`.
4. **`deinitialize_ou_vault`**: once every balance is drained, the anchor's board (acting as the anchor OU) frees the registry slot and clears the ACL, the anchor included. Shared objects can't be deleted, so the vault stays on-chain, but no one can satisfy any role on it and `lookup` no longer finds it.

### Roles

| Role | Allows |
|---|---|
| `Deposit` | `deposit_receipt` |
| `Withdraw` | `withdraw_receipt` |
| `Edit` | `grant`, `revoke`, `grant_edit_ou` |
| `Edit`, acting as the anchor OU | `update_registry_key`, `deinitialize_ou_vault` |

- **`grant` and `revoke`** take parallel vectors of roles and principals, so one call can change several roles. Pairs that are already present (or absent) are skipped without an event.
- **`grant_edit_ou`** gives `Edit` to an OU passed as `&OU`, so the granted ID is known to be a real OU. `grant` accepts any ID.
- **`revoke` can't take the vault from its anchor.** It aborts if a pair names the anchor OU on `Edit` (`EAnchorNotRevocable`), if `Edit` would be left empty (`ELastEditor`, a backstop), or if the caller would no longer satisfy `Edit` through the OU they passed (`EEditorWouldLockSelf`).

The people who administer a vault need not be the people who use it. For a store shared by two OUs and one player, run by one OU's officers:

```
deposit  => [ ou(awar_members), ou(wolf_members), player(protodroid) ]
withdraw => [ ou(awar_members), ou(wolf_members), player(protodroid) ]
edit     => [ ou(awar_officers) ]
```

### Anchor

Every vault has one anchor OU, set by `initialize_ou_vault` and read with `anchor_ou_id`. It is always listed first on `Edit`, and nobody can revoke it, not even its own board.

An `ou` principal is satisfied by **any one** of the OU's board members. Without an anchor, a single member could list a principal they alone control (their own `player`, or an OU they create with themselves as its only member) and then revoke the board's OU, keeping the vault after the board removes them. With the anchor, the board can always revoke whatever a removed member granted.

The anchor doesn't make `Edit` safe to hand out: any `Edit` holder can grant itself `Withdraw` and drain the vault while it holds `Edit`. It bounds the damage to what is taken before the board acts.

### Registry

A shared `OuReceiptVaultRegistry`, created at publish, maps `(storage_unit_id, registrant_ou_id, anchor_ou_id)` to a vault ID. `lookup(registry, ssu, registrant, anchor)` reads it. There is one vault per Storage Unit, registrant OU and anchor OU.

`registrant_org` sets the registry key and who may initialize. It doesn't get `Edit` unless it is listed in `edit_principals`. So a vault can be found under the members' OU while only the officers' OU administers it.

**Look vaults up with the anchor you trust.** Any one board member of the registrant can initialize a vault for it, with any anchor, including an OU only they control. The anchor is part of the key, so such a vault sits under a different key and never displaces, or is found in place of, the vault anchored to the OU the client expects (for a members vault, the officers OU).

`update_registry_key` moves a vault to a new registrant, for example after the registrant migrated. The caller must act as the vault's anchor and be a board member of the new registrant, so nobody can move a vault into another OU's slot. It emits `RegistryKeyUpdatedEvent`.

### Moving to a new OU

A migrated OU gets a new object ID. Because a principal names an OU by ID, the board can move without re-listing addresses. The anchor moves only to the successor the anchor OU itself voted for:

1. The anchor OU passes a `SpawnOU` vote, which creates the new OU and sets the old one's status to `Migrating { successor_ou_id }`.
2. Anyone calls `rotate_anchor_to_successor(registry, vault, &old_ou, &new_ou)`. It lists the new OU on `Edit`, makes it the anchor and moves the registry entry to `(ssu, registrant, new_ou)`; the old OU stays on `Edit` as an ordinary principal during cutover.
3. Move caps and coins to the new OU. **Do step 2 before the old OU can be destroyed.** `ou::destroy` is permissionless once the OU is migrating and its treasury, capability vault and entries are empty, and a destroyed anchor can't be rotated, which freezes the vault's `Edit` for good. The new OU is created inside the `SpawnOU` call, so step 2 can't run in the same transaction. If the anchor OU holds nothing when `SpawnOU` executes, first deposit a dust coin into its treasury (`treasury_vault::deposit` is permissionless), so destruction waits for a `TransferAssets` you run after step 2.
4. `update_registry_key` if the vault was registered under the old OU as registrant.
5. The new OU's board `revoke`s the old OU's `Edit` principal.

### Events

| Event | Emitted by |
|---|---|
| `VaultInitializedEvent` | `initialize_ou_vault` |
| `AnchorSetEvent` | `initialize_ou_vault` (no previous anchor), `rotate_anchor_to_successor` |
| `AclGrantedEvent` | `initialize_ou_vault` (once per starting `Edit`/`Deposit`/`Withdraw` principal, the anchor included), `grant`, `grant_edit_ou`, `rotate_anchor_to_successor` (if the successor wasn't on `Edit`) |
| `AclRevokedEvent` | `revoke` |
| `DepositEvent` | `deposit_receipt` |
| `WithdrawEvent` | `withdraw_receipt` |
| `VaultDeinitializedEvent` | `deinitialize_ou_vault` |
| `RegistryKeyUpdatedEvent` | `update_registry_key` (new registrant), `rotate_anchor_to_successor` (new anchor) |

ACL events are emitted only for real changes, so an indexer can rebuild the current ACL from them, with two caveats:

- **Each role's list is a set.** `initialize_ou_vault` drops duplicates from its starting lists and emits one `AclGrantedEvent` per stored principal, and `revoke` removes the principal and emits one `AclRevokedEvent`.
- **`VaultDeinitializedEvent` revokes everything.** `deinitialize_ou_vault` empties the whole ACL without emitting any `AclRevokedEvent`.

`VaultInitializedEvent`, `VaultDeinitializedEvent` and `RegistryKeyUpdatedEvent` carry both halves of the registry key (registrant and anchor), so an indexer can rebuild the registry from them.

## `armature_vault::keyspace`

Ported from loash-industries/keyspace. A `Keyspace` is a shared access list for content encrypted with [Seal](https://github.com/MystenLabs/seal) and stored off-chain, for example on Walrus. Each `EncryptedEntry` is a shared pointer to one blob.

### Roles

| Role | Allows |
|---|---|
| `Grant` | `grant`, `multi_grant`, `revoke`, `multi_revoke` |
| `Read` | `seal_approve`: the Seal key server releases decryption keys |
| `Write` | `publish_entry`, `update_entry`, `edit_entry`, `edit_description` |

- **Creating.** `create_keyspace` makes a personal keyspace with the sender in all three roles. `create_keyspace_for_ou` is called by a board member of an OU, takes an **anchor** OU (`anchor_org`) and a separate principal list per role (any may be empty), and records the OU as `registrant_ou_id` in `KeyspaceCreated`.
- **Anchor.** An OU keyspace's anchor is always on `Grant` and nobody can revoke it, so its board can always revoke what a removed member granted, the same rule as the receipt vault's [anchor](#anchor) (ARMATURE-46). It moves only through `rotate_anchor_to_successor`, to the successor the anchor OU recorded by vote. Read it with `anchor_ou_id` (none for a personal keyspace).
- **Changing access.** Unlike the vault, `grant` aborts on a principal that is already listed and `revoke` aborts on one that isn't. `revoke` can't empty `Grant`, `Read` or `Write`.
- **Seal key IDs** must start with the keyspace's object ID. `seal_approve` checks those 32 bytes, then the `Read` role.

### Re-encryption

Seal can't take back a key a reader already has. So each `Read` grant or revoke bumps the keyspace's `version`, and each entry records the `epoch` it was encrypted under. An entry whose epoch is behind `version` should be re-encrypted:

- **`update_entry`** replaces the URI with a re-encrypted blob and sets the epoch to the current version. It aborts if the entry is already current.
- **`edit_entry`** replaces the URI without changing the epoch, for a content change under the same key.

### Events

Every state change emits an event, so an indexer can rebuild keyspaces, ACLs, versions and entries without reading objects. See [docs/keyspace-indexing.md](../../../docs/keyspace-indexing.md).

## Dependencies

| Dependency | Source | Why |
|---|---|---|
| armature | local `packages/armature_framework` | Provides `armature::ou::OU`. Links the framework's record for the build env. |
| roles | local `packages/primitives/roles` | Provides `roles::acl::Principal`. |
| multicoin | trinary-exchange `e039a40` `packages/multicoin` | The commit recording the c8-live publish, so a deposited `Balance` is the type warehouse_receipts mints. |
| warehouse_receipts | trinary-exchange `e039a40` `packages/warehouse_receipts` | Provides `VaultConfig`, bound to one world entity. |
| core, inventory, power | world-contracts `0e7d048` | world v1, the rev warehouse_receipts pins. Only the init tests use them directly. |

When you bump a pin, bump the matching `*_REV` in [.github/workflows/vault-move-test.yml](../../../.github/workflows/vault-move-test.yml) too.

The package declares only the `live` env (the cycle-8 play server, on testnet until mainnet). On `live` it is `@armature/vault-c8-live-v0`, package `0x40ca736918d208c8f57534fbdc7b93bc352dfba7b28a27d15334c83951b2bc7f` with the `OuReceiptVaultRegistry` at `0xcb72b7c01d750c1a1970e61eb7673000d2e0157f6a4eea5e57da1344ca39cc69`, linking `@armature/roles-c8-live-v0` (`0x360218eda287cbcf39325cf7e0c11cfdd316f5903ac91aa32de4688e8a18ae7c`). The cycle-7 lineage on `testnet_stillness` (`0xf447556abd7a92cc8690d626e1dd85dd40510c4a4dd75dcb5671f88ddfaec87e`, built against the pre-v1 world) stays in `Published.toml` as history; it can't be rebuilt from this source.

## Build & test

```bash
cd packages/composites/armature_vault
sui move build --build-env live
sui move test  --build-env live
```

- `tests/ou_receipt_vault_tests.move`: ACL, deposit, withdraw, registry and deinit paths, on vaults built with `new_for_testing`.
- `tests/ou_receipt_vault_init_tests.move`: `initialize_ou_vault` against a real world v1 storage unit and its `VaultConfig`.
- `tests/keyspace_tests.move`: keyspace roles, versions and entries.
