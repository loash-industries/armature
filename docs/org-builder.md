# Building Any Organization in One Transaction

`armature::org` has two fixed shapes: `create_configured` makes one OU, and
`create_org_configured` makes a top OU with an Officers SubOU and a Members
SubOU under it. `OrgBuilder` makes any other shape. A PTB starts it, adds
SubOUs one call at a time under any OU already in it, adjusts type slots, and
finishes it, all in one transaction.

```
begin ──► add_subou ×N ──► disable_type / pin_to_subous ×N ──► finish
```

The calls can come in any order between `begin` and `finish`, except that an
OU must be added before anything names it.

## The Calls

| Call | What it does |
|---|---|
| `org::begin(gov, name, uri, overrides, freeze_admin): (OrgBuilder, ID)` | Creates the top OU, Board or Staked, with `overrides` over its default slots. Its FreezeAdminCap goes to `freeze_admin`. Returns the builder and the top OU's ID. |
| `builder.add_subou(parent_id, board, name, uri, overrides, freeze_admin): ID` | Creates a Board SubOU under `parent_id`, which may be the top OU or any SubOU already added. Its SubOUControl goes into the parent's vault. Its FreezeAdminCap goes to the `freeze_admin` address, or into the parent's vault when `freeze_admin` is none. Emits SubOUCreated and SubOUConfigured. Returns its ID. |
| `builder.disable_type<T>(ou_id)` | Removes type `T` from an OU in the builder, as a DisableProposalType vote would straight after creation. |
| `builder.pin_to_subous<T>(ou_id, subou_ids)` | Sets the `borrow_ids` of type `T` on `ou_id` to the SubOUControls of `subou_ids`, which must be its direct SubOUs. A request of `T` from that OU can then borrow or loan only those SubOUs' controls. What a pin does not limit is below. |
| `builder.top_id(): ID` | The top OU's ID. |
| `org::finish(builder): ID` | Shares every OU and vault. Returns the top OU's ID. |

Nothing is shared before `finish`. `OrgBuilder` has no abilities, so a
transaction that never calls `finish` aborts and leaves nothing behind.

## Examples

A top OU with two peer SubOUs:

```
let (mut b, top) = org::begin(gov, name, uri, overrides, sender);
b.add_subou(top, devs, b"Developers", …);
b.add_subou(top, treasurers, b"Currency", …);
org::finish(b);
```

A top OU whose SubOU has its own SubOU:

```
let (mut b, top) = org::begin(gov, name, uri, overrides, sender);
let ops = b.add_subou(top, officers, b"Operations", …);
b.add_subou(ops, crew, b"Logistics", …);
org::finish(b);
```

A single OU is `begin` followed by `finish`, the same as `create_configured`
except that the FreezeAdminCap can go to any address.

## What Each OU Can Be Given

Every OU, top or SubOU, gets its own name, metadata, board or governance,
overrides, disabled types, pins, and freeze admin.

- Overrides set any type's quorum, approval threshold, propose threshold,
  expiry, execution delay, cooldown and, for staked OUs, early pass. They also
  enable types that are not on by default. They go through `ou`'s
  construction checks, so every floor a vote would face still holds.
- `disable_type` turns off default types the OU should not start with. The
  six core types (EnableProposalType, DisableProposalType, EnableBypassType,
  DisableBypassType, TransferFreezeAdmin, and UnfreezeProposalType) can never
  be disabled, so no OU can lock itself out of its own governance. A disabled
  type can be turned back on later with EnableProposalType.
- A SubOU's FreezeAdminCap can go to an address or stay in its parent's
  vault. An address can halt the SubOU's proposal types for up to a week. In
  the parent's vault the cap is held as a CreateConfiguredSubOU vote holds it,
  and the parent can later spin the SubOU out, since SpinOutSubOU takes the
  cap from there. A cap sent to an address can be moved into the vault later
  by an AdoptCap vote in the parent, which the cap's holder executes, after
  which the SubOU can be spun out. No built-in type uses a vaulted cap to
  freeze the SubOU.
- `pin_to_subous` works on types whose borrow scope holds SubOUControl, such as
  PauseSubOUExecution or ReclaimCapFromSubOU, so a parent with several SubOUs
  can act on some of them with one type and not the others. A pin limits what
  a request may borrow or loan, and nothing else. Extracting a cap needs only
  VAULT_EXTRACT and ignores borrow IDs, so a type that also holds that bit can
  still take any control out of the vault. Of the built-in types, only
  SpinOutSubOU pairs a SubOUControl scope with VAULT_EXTRACT, and its handler
  spins out only the SubOU whose control it loaned. A pin names SubOUs, not
  subtrees: a request made with a pinned control is privileged on that SubOU,
  so the pin does not narrow what it may do there, including with the
  controls of that SubOU's own SubOUs. Borrow IDs also apply to every cap type
  in the scope, not only SubOUControl, so pinning a type whose scope holds
  other caps stops it borrowing them.

## What Stays Fixed

- SubOUs are always Board. A staked top OU takes its own ID as its staking
  scope; call `staking::init_scope` for it in the same PTB.
- SubOUs cannot have the SubOU-blocked types (CreateSubOU,
  CreateConfiguredSubOU, SpawnOU, SpinOutSubOU, and the bypass meta-types),
  whether by override or later by vote. A SubOU's own SubOUs exist only if the
  builder makes them.
- Each SubOU is controlled by its parent's vault, as a
  CreateConfiguredSubOU proposal would have made it. The fixed shapes
  (`create_org_configured`, `tribe::create_tribe`) and
  `tribe::create_wired_subou` always send a SubOU's FreezeAdminCap to an
  address, so their SubOUs can be spun out only after the parent adopts that
  cap with AdoptCap.
- The parent still needs controller types enabled (for example from
  `tribe_setup`) to act on its SubOUs.
- All OUs start at the framework's current version floor.

## Events

Each OU emits what every new OU emits: OUCreated, then OUBoardInitialized or
OUStakedInitialized, then a TypeSlotAdded for each default slot and each
override that adds a type, and a TypeSlotConfigUpdated for each override that
reconfigures one. Each SubOU then emits SubOUCreated and SubOUConfigured, the
pair a CreateConfiguredSubOU vote emits, so an indexer links it to its parent
the same way however it was made. `disable_type` emits TypeSlotRemoved and
`pin_to_subous` emits TypeSlotConfigUpdated, as the votes they stand in for
would. `create_org_configured` and `tribe::create_wired_subou` emit the same
SubOU pair.

## Size

With default slots an OU costs 16 events, and each override one more. Sui
allows 1,024 events in a transaction, so one builder transaction holds about
60 OUs, fewer when they carry many overrides. A larger organization can be
built in one transaction and extended by vote.
