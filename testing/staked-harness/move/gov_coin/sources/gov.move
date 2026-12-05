/// Governance coin for the staked-governance localnet harness. The publisher
/// receives the TreasuryCap and mints for stakers.
module gov_coin::gov;

use sui::coin;

public struct GOV has drop {}

#[allow(deprecated_usage)]
fun init(witness: GOV, ctx: &mut TxContext) {
    let (cap, metadata) = coin::create_currency(
        witness,
        6,
        b"GOV",
        b"Harness governance coin",
        b"",
        option::none(),
        ctx,
    );
    transfer::public_freeze_object(metadata);
    transfer::public_transfer(cap, ctx.sender());
}
