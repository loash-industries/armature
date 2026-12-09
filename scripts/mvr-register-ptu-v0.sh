#!/usr/bin/env bash
# One-time MAINNET registration of @armature/ptu-v0 (armature_framework on PTU).
#
# Run with the key that holds the armature.sui SuinsRegistration NFT
# (0xed5e05aef4976861b2c060b29e27ae4e6aadbbd4e155a6f2f9274beb9e8d5c33) active on
# a mainnet client env. In one transaction it:
#   1. registers the app `ptu-v0` under @armature (move_registry::register),
#   2. points its testnet (4c78adac) entry at the PTU PackageInfo and package,
#   3. sends the AppCap to the publisher, 0xe788…aeab, which can then repoint
#      the testnet entry (set_network) for later PTU versions without the NFT.
# Record the AppCap id in deployments/ptu.json (mvr.armature_framework.appCap).
#
# The testnet PackageInfo was created by 0xe788…aeab in
# EHhLMh83zic6gqtD35LHhfLFCWnYjEruHugW6Ka2uRXb; dry-run of this PTB as the
# NFT holder succeeded on 2026-12-09.
set -euo pipefail

MVR_CORE=0xbb97fa5af2504cc944a8df78dcb5c8b72c3673ca4ba8e4969a98188bf745ee54
MVR_REGISTRY=0x0e5d473a055b6b7d014af557a13ad9075157fdc19b6d51562a18511afd397727
ARMATURE_SUINS_NFT=0x67f7c95d69e2962fd473a625fd5469aa9d0b219a63f0e0a09f25cdb031950f0d
PACKAGE_INFO=0xcfc925b0929c6f8dd71648b0799ff9c27da45303f51fa79313d686cc3784e6c3
PACKAGE=0xf1eeda974fe7391c0dddb7d13c0c8297c5d7b1a698856507026b7e47dffc350d
APPCAP_RECIPIENT=0xe788b6ce6a6d972a6cf1fdc30f508de6ab76ccdd182c3f3de7d6663c4243aeab
TESTNET_CHAIN_ID=4c78adac

sui client ptb \
  --move-call "$MVR_CORE::move_registry::register" "@$MVR_REGISTRY" "@$ARMATURE_SUINS_NFT" '"ptu-v0"' @0x6 --assign appcap \
  --move-call 0x1::option::some "<0x2::object::ID>" "@$PACKAGE_INFO" --assign pinfo \
  --move-call 0x1::option::some "<address>" "@$PACKAGE" --assign pid \
  --move-call 0x1::option::none "<0x2::object::ID>" --assign null \
  --move-call "$MVR_CORE::app_info::new" pinfo pid null --assign appinfo \
  --move-call "$MVR_CORE::move_registry::set_network" "@$MVR_REGISTRY" appcap "\"$TESTNET_CHAIN_ID\"" appinfo \
  --transfer-objects "[appcap]" "@$APPCAP_RECIPIENT" \
  "$@"
