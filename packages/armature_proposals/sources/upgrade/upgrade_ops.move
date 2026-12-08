module armature_proposals::upgrade_ops;

use armature::capability_vault::{CapabilityVault, CapLoan};
use armature::proposal::ExecutionTicket;
use armature_proposals::adopt_upgrade_cap::{Self, AdoptUpgradeCap};
use armature_proposals::propose_upgrade::{Self, ProposeUpgrade};
use sui::event;
use sui::package::{Self, UpgradeCap, UpgradeTicket, UpgradeReceipt};

// === Errors ===

const EVaultOuMismatch: u64 = 0;
/// The cap's package is not the payload's `package_id`.
const EPackageMismatch: u64 = 1;
/// The cap passed in is not the payload's `cap_id`.
const ECapIdMismatch: u64 = 2;

// === Structs ===

/// Hot potato holding the loaned UpgradeCap between `execute_propose_upgrade`
/// and `commit_upgrade`. The cap never reaches the caller, so the executor
/// cannot restrict its policy, authorize a second digest, or otherwise use it
/// beyond the approved upgrade.
public struct PendingUpgrade {
    cap: UpgradeCap,
    loan: CapLoan,
}

// === Events ===

public struct UpgradeCapAdopted has copy, drop {
    ou_id: ID,
    cap_id: ID,
    package_id: ID,
    policy: u8,
}

public struct UpgradeAuthorized has copy, drop {
    ou_id: ID,
    cap_id: ID,
    package_id: ID,
    policy: u8,
}

// === Handlers ===

/// Execute an AdoptUpgradeCap proposal: store `cap` in the capability vault.
/// The executor passes the cap by value, so they must own it. Aborts unless
/// `cap` is the voted cap (`ECapIdMismatch`) of the voted package
/// (`EPackageMismatch`).
public fun execute_adopt_upgrade_cap(
    vault: &mut CapabilityVault,
    cap: UpgradeCap,
    ticket: ExecutionTicket<AdoptUpgradeCap>,
) {
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOuMismatch);

    let payload = ticket.ticket_payload();
    let cap_id = object::id(&cap);
    assert!(cap_id == payload.cap_id(), ECapIdMismatch);
    assert!(cap.upgrade_package() == payload.package_id(), EPackageMismatch);
    let package_id = payload.package_id();
    let policy = cap.upgrade_policy();

    vault.store_cap(cap, ticket.ticket_request(adopt_upgrade_cap::permit()));

    event::emit(UpgradeCapAdopted { ou_id: vault.ou_id(), cap_id, package_id, policy });

    ticket.discharge(adopt_upgrade_cap::permit());
}

/// Step 1: Authorize a package upgrade.
/// Loans the UpgradeCap from the vault, calls `package::authorize_upgrade`,
/// and returns the UpgradeTicket plus a PendingUpgrade holding the cap.
/// The caller must follow with `commit_upgrade` in the same PTB
/// after the PTB `Upgrade` command.
/// Aborts with `EPackageMismatch` unless the loaned cap upgrades the payload's
/// `package_id`, so the package voters saw is the one upgraded.
public fun execute_propose_upgrade(
    vault: &mut CapabilityVault,
    ticket: ExecutionTicket<ProposeUpgrade>,
): (UpgradeTicket, PendingUpgrade) {
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOuMismatch);

    let payload = ticket.ticket_payload();

    let (mut cap, loan) = vault.loan_cap<UpgradeCap, ProposeUpgrade>(
        payload.cap_id(),
        ticket.ticket_request(propose_upgrade::permit()),
    );
    assert!(cap.upgrade_package() == payload.package_id(), EPackageMismatch);

    let upgrade_ticket = package::authorize_upgrade(
        &mut cap,
        payload.policy(),
        *payload.digest(),
    );

    event::emit(UpgradeAuthorized {
        ou_id: vault.ou_id(),
        cap_id: payload.cap_id(),
        package_id: payload.package_id(),
        policy: payload.policy(),
    });

    ticket.discharge(propose_upgrade::permit());

    (upgrade_ticket, PendingUpgrade { cap, loan })
}

/// Step 2: Commit the upgrade and return the UpgradeCap to the vault.
/// Called after the PTB `Upgrade` command produces an UpgradeReceipt.
public fun commit_upgrade(
    vault: &mut CapabilityVault,
    pending: PendingUpgrade,
    receipt: UpgradeReceipt,
) {
    let PendingUpgrade { mut cap, loan } = pending;
    package::commit_upgrade(&mut cap, receipt);
    vault.return_cap(cap, loan);
}
