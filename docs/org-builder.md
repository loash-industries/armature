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
| `builder.add_subou(parent_id, board, name, uri, overrides, freeze_admin): ID` | Creates a Board SubOU under `parent_id`, which may be the top OU or any SubOU already added. Its SubOUControl goes into the parent's vault and its FreezeAdminCap to `freeze_admin`. Returns its ID. |
| `builder.disable_type<T>(ou_id)` | Removes type `T` from an OU in the builder, as a DisableProposalType vote would straight after creation. |
| `builder.pin_to_subous<T>(ou_id, subou_ids)` | Sets the `borrow_ids` of type `T` on `ou_id` to the SubOUControls of `subou_ids`, which must be its direct SubOUs. A request of `T` from that OU can then reach only those SubOUs. |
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
- `pin_to_subous` works on types whose borrow scope holds SubOUControl, such as
  PauseSubOUExecution or ReclaimCapFromSubOU, so a parent with several SubOUs
  can act on some of them with one type and not the others.

## What Stays Fixed

- SubOUs are always Board. A staked top OU takes its own ID as its staking
  scope; call `staking::init_scope` for it in the same PTB.
- SubOUs cannot have the SubOU-blocked types (CreateSubOU,
  CreateConfiguredSubOU, SpawnOU, SpinOutSubOU, and the bypass meta-types),
  whether by override or later by vote. A SubOU's own SubOUs exist only if the
  builder makes them.
- Each SubOU is controlled by its parent's vault, exactly as a
  CreateConfiguredSubOU proposal would have made it. The parent still needs
  controller types enabled (for example from `tribe_setup`) to act on it.
- All OUs start at the framework's current version floor.
