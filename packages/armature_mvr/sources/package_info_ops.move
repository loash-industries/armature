/// Handler for `CreatePackageInfo`, and the config an OU enables it with.
module armature_mvr::package_info_ops;

use armature::capability_vault::CapabilityVault;
use armature::permissions;
use armature::proposal::ExecutionTicket;
use armature_mvr::create_package_info::{Self, CreatePackageInfo};
use package_info::package_info;
use std::type_name::{Self, TypeName};
use sui::event;
use sui::package::UpgradeCap;

// === Errors ===

const EVaultOuMismatch: u64 = 0;
/// The loaned cap's package is not the payload's `package_id`.
const EPackageMismatch: u64 = 1;

// === Events ===

public struct PackageInfoCreated has copy, drop {
    ou_id: ID,
    cap_id: ID,
    package_id: ID,
    package_info_id: ID,
    recipient: address,
}

// === Config ===

/// Permission bits `CreatePackageInfo` needs: it loans the UpgradeCap.
/// `VAULT_BORROW` is an 80% bit, so the enabling config needs
/// `approval_threshold >= 8000`.
public fun permissions(): u64 { permissions::vault_borrow() }

/// Borrow scope for `CreatePackageInfo`: only `UpgradeCap`.
public fun borrow_scope(): vector<TypeName> {
    vector[type_name::with_defining_ids<UpgradeCap>()]
}

// === Handler ===

/// Execute a `CreatePackageInfo` proposal: loan the voted UpgradeCap, create
/// its MVR `PackageInfo`, send it to the voted recipient and return the cap.
/// Aborts with `EPackageMismatch` unless the cap upgrades the voted package.
public fun execute_create_package_info(
    vault: &mut CapabilityVault,
    ticket: ExecutionTicket<CreatePackageInfo>,
    ctx: &mut TxContext,
) {
    assert!(vault.ou_id() == ticket.ticket_ou_id(), EVaultOuMismatch);

    let payload = ticket.ticket_payload();
    let cap_id = payload.cap_id();
    let package_id = payload.package_id();
    let recipient = payload.recipient();

    let (mut cap, loan) = vault.loan_cap<UpgradeCap, CreatePackageInfo>(
        cap_id,
        ticket.ticket_request(create_package_info::permit()),
    );
    assert!(cap.upgrade_package() == package_id, EPackageMismatch);

    let info = package_info::new(&mut cap, ctx);
    let package_info_id = object::id(&info);
    package_info::transfer(info, recipient);

    vault.return_cap(cap, loan);

    event::emit(PackageInfoCreated {
        ou_id: vault.ou_id(),
        cap_id,
        package_id,
        package_info_id,
        recipient,
    });

    ticket.discharge(create_package_info::permit());
}
