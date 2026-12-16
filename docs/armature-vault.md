# armature-vault

These packages moved here from
[Algorithmic-Warfare/armature-vault](https://github.com/Algorithmic-Warfare/armature-vault)
(its `cycle-8` branch), whose git history stays there. Paths below are relative to this repo.

An OU-gated vault for **warehouse receipts** on EVE Frontier, with a dynamic,
multi-principal access-control list keyed on [armature](https://github.com/loash-industries/armature)
OU identity.

It is a descendant of the warehouse-receipts `tribe_vault`, but the access-control
source is **armature OU membership** instead of a raw in-game `tribe_id`, and the
ACL is dynamic and role-based rather than a single fixed tribe. It lives in its own
package (not inside `armature_world_bridge`) because that bridge is transitional and
the vault outlives it.

## Packages

Packages are grouped into three tiers under `packages/`, plus unpublished
integration tests:

- **`primitives/`**: shared building blocks with no lifecycle of their own. They
  depend only on external pins, never on another package in this repo.
- **`composites/`**: packages that own shared objects and state and have an
  end-to-end lifecycle (a vault, an agreement type). They depend on primitives
  and external pins, never on each other or on extensions.
- **`extensions/`**: opt-in packages that attach to a composite's extension
  points (rules, observers and so on), authorized through
  `Permit<T>`. They depend on primitives, plus the one composite they extend
  if they only work with that one, and never on each other. Anything that
  needs armature, world-contracts or another outside system lives here rather
  than in a composite's core.
- **`integration/`**: test-only packages that exercise packages from different
  tiers together. Sui's package manager has no dev-dependencies, so a
  test-only link from an extension to a composite would otherwise become a
  published dependency. They have no sources, are never published, and
  nothing depends on them.

| Package | Depends on | What it is |
|---|---|---|
| [`primitives/roles`](../packages/primitives/roles) | armature | The shared `Principal` (player, machine or OU board member) for role-gated packages. `agreement_roles` uses it now; `armature_vault` moves to it at its next fresh publish |
| [`primitives/agreements`](../packages/primitives/agreements) | multicoin | What every agreement type shares: requests and requirements (how extensions gate an action), `Spec` (an exact multicoin amount) and `payout` (sending a balance, or splitting it by bps) |
| [`composites/armature_vault`](../packages/composites/armature_vault) | armature, roles, multicoin, warehouse_receipts (world v1 through it) | The OU-gated receipt vault and keyspace described below |
| [`composites/hauling_agreements`](../packages/composites/hauling_agreements) | agreements, multicoin | Collateralized hauling agreements with optional accept rules and observers ([design](agreements/design.md), [user paths](agreements/user-paths.md)) |
| [`extensions/agreement_roles`](../packages/extensions/agreement_roles) | agreements, roles, armature | A claim gate that limits an agreement action to a list of principals: one player (a reservation), machine keys, or an OU's board |
| [`integration/hauling_claim_tests`](../packages/integration/hauling_claim_tests) | agreements, roles, hauling_agreements, agreement_roles, armature, multicoin | Unpublished. End-to-end tests of the claim gate on hauling agreements |

`agreement_roles`' gate takes any `agreements` request, so it gates every
agreement type without depending on one. The lister of a hauling agreement
attaches it with `draft.require_to_accept(claim::requirement(principals))`.

CI checks each package's direct dependencies against the `deps` list in its
[`.github/workflows/vault-move-test.yml`](../.github/workflows/vault-move-test.yml) matrix entry, so `hauling_agreements` can
never gain anything beyond multicoin and `agreements`, and `agreement_roles`
never an agreement type. Keep that matrix and this table in sync.

## What it does

Players mint standard `multicoin::Balance` receipts via the `warehouse_receipts`
package (which "digitalizes" EVE `StorageUnit` items into fungible bearer tokens),
then deposit those receipts here. The vault:

- accepts only receipts from the SSU's bound `collection_id`,
- accumulates balances per `asset_id` in dynamic object fields,
- gates every operation behind a **role** whose **principals** are checked at call time.

## Access model

Three roles — `Deposit`, `Withdraw`, `Edit` — each mapping to a list of **principals**.
A principal is one of:

- `player::${address}` — satisfied when `ctx.sender()` equals the address,
- `machine::${address}` — the same check as `player`, for a service or bot key
  that is not an on-chain Player, or
- `ou::${ou_id}` — satisfied when the caller passes the matching `&OU` and is one
  of its board members.

A caller passes a role check if they satisfy **any** principal listed for that role.

`Edit` is **ACL administration**: holders may batch grant/revoke principals on any
role (including `Edit`). The administrators need not be users — e.g. AWAR officers
hold `Edit` while AWAR/WOLF members hold `Deposit`/`Withdraw`.

### Example

A shared store where AWAR and WOLF members plus Protodroid can deposit/withdraw,
administered by AWAR officers:

```
deposit  => [ ou(awar_members), ou(wolf_members), player(protodroid) ]
withdraw => [ ou(awar_members), ou(wolf_members), player(protodroid) ]
edit     => [ ou(awar_officers) ]
```

If Protodroid goes rogue, an AWAR officer calls `revoke` (invoking as
`&awar_officers_ou`) to drop `player(protodroid)` from `deposit` and `withdraw`.

## Why the OU indirection (migration)

A migrated OU gets a **new object id**. The OU principal expresses "the current
board" by id. Each vault has an **anchor** OU that is always on `Edit` and can't be
revoked, so the board can always undo what one rogue member granted. The migration
path moves the anchor only to the successor the anchor OU voted for:

1. the anchor OU votes `SpawnOU`, which records its successor (`Migrating`),
2. anyone calls `rotate_anchor_to_successor`, listing the successor on `Edit` and
   making it the anchor (old + new editors coexist). Do this before the old OU
   can be destroyed: a destroyed anchor can't be rotated,
3. migrate caps/coins to the new OU object,
4. the new board revokes the old `Edit` principal.

See [the vault README](../packages/composites/armature_vault/README.md#anchor) for why
the anchor exists (ARMATURE-43).

## Dependencies & environments

- `roles` (local, `packages/primitives/roles`) — the caller identity
  (`roles::acl::Principal`). The vault shipped its own `armature_vault::acl` copy
  through Cycle 7 and switched at the Cycle 8 fresh publish.
- `armature` (framework, local `packages/armature_framework`) — OU identity
  (`armature::ou::OU`) / `is_governance_member`.
- `multicoin` and `warehouse_receipts` from trinary-exchange `e039a40`, the commit
  that records their c8-live publish, so `multicoin::Balance` receipts are the same
  on-chain type across the deposit boundary.
- world v1 (`core`, `inventory`, `power`) at world-contracts `0e7d048`, the rev
  warehouse_receipts pins. A storage unit is a world `Entity`; the vault reads its
  id from the warehouse_receipts `VaultConfig`.

**Target env:** `live` (armature_vault). The other tiered packages still declare
`testnet_stillness`; roles also declares `live`.

```
cd packages/<tier>/<package>
sui move build --build-env testnet_stillness   # armature_vault: --build-env live
sui move test  --build-env testnet_stillness
```

### Test coverage

```
python3 scripts/vault_move_coverage.py [--uncovered] [--min 80]
```

Prints line, function, branch and bytecode coverage for each source file and writes
LCOV, CSV and JSON reports to `coverage/vault/`. It needs a Sui CLI built with the `tracing`
feature: the release binaries that `suiup` installs have it, a `cargo install` build
does not. Set `SUI=/path/to/sui` to choose which binary it uses.
