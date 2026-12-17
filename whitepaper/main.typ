#import "lib/template.typ": armature-paper

// Single source of truth for the whitepaper version.
// The release workflow greps this line and requires it to match the
// pushed `whitepaper/v*` tag. Bump it in the PR, not at tag time.
#let version = "v0.3.0"

#show: armature-paper.with(
  title: [Armature Project],
  subtitle: [A Programmable Organization Framework\ for Frontier Civilization],
  authors: (
    (
      name: "Ergod",
      affiliation: "ergod@awar.dev",
    ),
    (
      name: "Hecate",
      affiliation: "michael@loash.xyz",
    ),
  ),
  date: [Draft (#version) --- December 2026],
  abstract: [
    EVE Frontier gives players programmable primitives --- Smart Assemblies --- but no way
    to own and run them as a group. Trust is informal, assets sit in one leader's wallet,
    delegation is all or nothing, and nobody can prove who agreed to what.
    Armature is an on-chain organization framework on the Sui blockchain that removes
    those barriers. Its primitive is the organizational unit (OU): a governance root with
    a multi-coin treasury, a capability vault, a charter and an emergency freeze, each an
    independent shared object. An OU is governed by a board, one member one vote, or by
    stake, where token holders back delegates who vote with that weight.
    Nothing in an OU changes except through a typed proposal, and every proposal type
    carries an explicit grant: the permission bits that name the parts of the organization
    it may touch, and the capabilities it may borrow. Grants are deny-by-default, can be
    changed only by an 80% vote, and are checked by every function that changes state, so
    a decision approved for one purpose cannot be spent on another. Two paths act without
    a fresh vote --- a parent's control of the SubOUs beneath it, and an opt-in bypass
    authorized by an extension package --- and both are created, bounded and revocable by
    governance. Organizations grow by nesting SubOUs as teams with their own boards,
    treasuries and rules, bundle multi-step decisions into composite proposals that
    execute atomically, and migrate to a successor when they outgrow their design.
    As of December 2026 the framework, its proposal library, staking, the ARMNT
    governance token, the receipt vault and order-book trading are published for
    EVE Frontier's cycle 8 on Sui testnet, upgrades to those packages are themselves
    approved through an Armature organization, and players run their organizations
    through a web application at armature.network. Federation between sovereign
    organizations, a ticker registry and charter-enforced invariants remain planned.
  ],
)

#include "chapters/01-motivation.typ"
#include "chapters/02-ou-primitive.typ"
#include "chapters/03-members-governance.typ"
#include "chapters/04-treasury-capabilities.typ"
#include "chapters/05-proposals.typ"
#include "chapters/06-permissions.typ"
#include "chapters/07-charter.typ"
#include "chapters/08-security.typ"
#include "chapters/09-depth-abstraction.typ"
#include "chapters/10-application.typ"
#include "chapters/11-addressing.typ"
#include "chapters/12-organic-lifecycle.typ"
#include "chapters/13-status.typ"
