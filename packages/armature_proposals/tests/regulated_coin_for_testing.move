/// A regulated test coin, for the deny-list types. A `DenyCapV2` can only be
/// made with a currency, and a currency only with its one-time witness, so the
/// coin is this module's witness type.
#[test_only]
#[allow(deprecated_usage)]
module armature_proposals::regulated_coin_for_testing;

use sui::coin::{Self, DenyCapV2};
use sui::test_utils;

public struct REGULATED_COIN_FOR_TESTING has drop {}

/// A fresh `DenyCapV2` for the test coin. The TreasuryCap and metadata made
/// with it are destroyed.
public fun deny_cap(
    allow_global_pause: bool,
    ctx: &mut TxContext,
): DenyCapV2<REGULATED_COIN_FOR_TESTING> {
    let (treasury_cap, deny_cap, metadata) = coin::create_regulated_currency_v2(
        test_utils::create_one_time_witness<REGULATED_COIN_FOR_TESTING>(),
        0,
        b"REG",
        b"Regulated",
        b"",
        option::none(),
        allow_global_pause,
        ctx,
    );
    std::unit_test::destroy(treasury_cap);
    std::unit_test::destroy(metadata);
    deny_cap
}
