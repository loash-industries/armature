/// The Armature Network Token (ARMNT), the governance token of the Armature
/// Network. The network is run by a staked OU (`governance::init_staked<ARMNT>`):
/// holders stake ARMNT behind a delegate, and delegates vote with that weight.
///
/// Publishing creates the currency in Sui's coin registry and hands the
/// publisher two caps:
///
/// - `TreasuryCap<ARMNT>`: mints and burns, with no supply limit. The
/// supply is never fixed or made burn-only, so whoever holds this cap can
/// keep minting and burning. An OU takes it over with an `AdoptCurrency`
/// proposal and then mints and burns by vote.
/// - `MetadataCap<ARMNT>`: changes the name, description and icon URL in
/// the coin registry.
///
/// Publishing also mints the initial supply, 100,000 ARMNT, to the publisher.
/// The coin is not regulated, so no address can be blocked and transfers cannot be paused.
///
/// The registry holds the `Currency<ARMNT>` at 0xc until someone calls
/// `coin_registry::finalize_registration` in a later transaction; anyone
/// may call it.
///
/// The package holds no logic of its own beyond `init`, so it never needs
/// an upgrade: make it immutable after publishing.
module armature_token::armnt;

use std::string;
use sui::coin;
use sui::coin_registry;

const DECIMALS: u8 = 9;
const SYMBOL: vector<u8> = b"ARMNT";
const NAME: vector<u8> = b"Armature Network Token";
const DESCRIPTION: vector<u8> =
    b"ARMNT is the governance token of the Armature Network, the on-chain framework for running organizations on Sui. Holders stake ARMNT behind a delegate, and delegates propose and vote with that weight on how the network is run: upgrades to the Armature packages, spending from the network treasury, and how much ARMNT is minted or burned.";
const ICON_URL: vector<u8> = b"https://armature.network/icons/favicon.svg";
/// 100,000 ARMNT in base units (9 decimals), minted to the publisher at publish.
const INITIAL_SUPPLY: u64 = 100_000_000_000_000;

/// One-time witness, and the coin's type: `armature_token::armnt::ARMNT`.
public struct ARMNT has drop {}

fun init(otw: ARMNT, ctx: &mut TxContext) {
    let (currency, mut treasury_cap) = coin_registry::new_currency_with_otw(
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
    coin::mint_and_transfer(&mut treasury_cap, INITIAL_SUPPLY, publisher, ctx);
    transfer::public_transfer(treasury_cap, publisher);
    transfer::public_transfer(metadata_cap, publisher);
}

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ARMNT {}, ctx)
}

// === Read-only views of the constants init used (added in v2) ===

/// The coin's name, as registered in its Currency at publish.
public fun name(): vector<u8> { NAME }

/// The coin's symbol, as registered in its Currency at publish.
public fun symbol(): vector<u8> { SYMBOL }

public fun decimals(): u8 { DECIMALS }

/// The supply minted to the publisher at publish. Total supply moves with
/// minting and burning; read it from the TreasuryCap.
public fun initial_supply(): u64 { INITIAL_SUPPLY }

public fun icon_url(): vector<u8> { ICON_URL }
