/// The Armature Network Token (ARMNT).
///
/// Publishing creates the currency in Sui's coin registry and hands the
/// publisher two caps:
///
/// - `TreasuryCap<ARMNT>`: mints and burns, with no supply limit. The
///   supply is never fixed or made burn-only, so whoever holds this cap can
///   keep minting and burning. An OU takes it over with an `AdoptCurrency`
///   proposal and then mints and burns by vote.
/// - `MetadataCap<ARMNT>`: changes the name, description and icon URL in
///   the coin registry.
///
/// No coins exist at publish: the supply starts at zero. The coin is not
/// regulated, so no address can be blocked and transfers cannot be paused.
///
/// The registry holds the `Currency<ARMNT>` at 0xc until someone calls
/// `coin_registry::finalize_registration` in a later transaction; anyone
/// may call it.
///
/// The package holds no logic of its own beyond `init`, so it never needs
/// an upgrade: make it immutable after publishing.
module armature_token::armnt;

use std::string;
use sui::coin_registry;

const DECIMALS: u8 = 9;
const SYMBOL: vector<u8> = b"ARMNT";
const NAME: vector<u8> = b"Armature Network Token";
const DESCRIPTION: vector<u8> =
    b"The Armature Network Token. Its supply is managed by Armature governance, which can mint and burn by vote.";
const ICON_URL: vector<u8> = b"https://armature.network/icons/favicon.svg";

/// One-time witness, and the coin's type: `armature_token::armnt::ARMNT`.
public struct ARMNT has drop {}

fun init(otw: ARMNT, ctx: &mut TxContext) {
    let (currency, treasury_cap) = coin_registry::new_currency_with_otw(
        otw,
        DECIMALS,
        string::utf8(SYMBOL),
        string::utf8(NAME),
        string::utf8(DESCRIPTION),
        string::utf8(ICON_URL),
        ctx,
    );
    let metadata_cap = currency.finalize(ctx);

    let publisher = ctx.sender();
    transfer::public_transfer(treasury_cap, publisher);
    transfer::public_transfer(metadata_cap, publisher);
}

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ARMNT {}, ctx)
}

#[test_only]
public fun decimals(): u8 { DECIMALS }

#[test_only]
public fun icon_url(): vector<u8> { ICON_URL }
