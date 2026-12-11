# The Armature Network Token

`armature_token` publishes the Armature Network Token (ARMNT). Its type is
`<package>::armnt::ARMNT`, its symbol is ARMNT, it has 9 decimals, and its
icon is `https://armature.network/icons/favicon.svg`, the same mark the
Armature site uses.

ARMNT is the governance token of the Armature Network. The network is run by a
staked OU (`governance::init_staked<ARMNT>`, see
[staked-governance.md](staked-governance.md)): holders stake ARMNT behind a
delegate, and delegates propose and vote with that weight on how the network is
run, including upgrades to the Armature packages, spending from the network
treasury, and how much ARMNT is minted or burned.

The description stored on chain, which wallets and explorers show, reads:

> ARMNT is the governance token of the Armature Network, the on-chain framework
> for running organizations on Sui. Holders stake ARMNT behind a delegate, and
> delegates propose and vote with that weight on how the network is run:
> upgrades to the Armature packages, spending from the network treasury, and
> how much ARMNT is minted or burned.

The holder of the `MetadataCap` can change it after publishing.

The package holds nothing but `init`. It depends on nothing in Armature and
nothing in Armature depends on it. An Organizational Unit (OU) manages the coin
with the currency proposal types in `armature_proposals`, the same way it would
manage any other coin.

## What Publishing Creates

Publishing registers the currency in Sui's coin registry and gives the
publisher two caps, plus the initial supply of 100,000 ARMNT
(`INITIAL_SUPPLY`, `100_000_000_000_000` base units) as one coin.

| Cap | What it does | How an OU takes it over |
|---|---|---|
| `TreasuryCap<ARMNT>` | Mints and burns | `AdoptCurrency<ARMNT>` |
| `MetadataCap<ARMNT>` | Changes the name, description, and icon in the coin registry | None: it stays with a person |

The supply is never fixed or made burn-only, so whoever holds the
`TreasuryCap` can keep minting and burning for as long as the coin exists.
The coin is not regulated: no address can be blocked from holding or
sending it, and its transfers cannot be paused. That cannot be added later.

## After Publishing

1. Make the package immutable. It has no logic beyond `init`, so an upgrade
   could add nothing, and the coin's type is fixed to the original package ID
   either way.
2. Call `coin_registry::finalize_registration<ARMNT>` with the coin registry
   (`0xc`) and the `Currency<ARMNT>` object waiting there. Anyone can call
   it, and it must come in a transaction after the publish. Until then,
   wallets and explorers that read the registry will not find the coin's
   name or icon.
3. Hand the `TreasuryCap` to the currency OU. Propose `AdoptCurrency<ARMNT>`
   and pass the cap into its handler when the proposal executes.
4. Add the coin to the coin registry in `dynamic-config-registry`, so the
   public CDN re-hosts its icon under the coin's type.
5. Distribute the initial 100,000 ARMNT from the publisher's wallet, for
   example into the network OU's treasury or to the first stakers. It sits in
   that one wallet until then.

## Minting and Burning Through an OU

Once the OU holds the `TreasuryCap`:

- `MintCoin<ARMNT>` mints by vote, either straight to an address or into
  the OU's own treasury.
- `MintAllowance<ARMNT>`, with `ConfigureMintAllowance<ARMNT>`, lets
  named addresses mint up to a set amount per call without a fresh vote.
- `BurnCoin<ARMNT>` burns from the OU's treasury. Anyone can deposit into
  that treasury, so returning coins to be burned needs no permission.
- `ReturnCurrencyCap<ARMNT>` hands the `TreasuryCap` back out of the OU.

## Deployments

Testnet (`testnet_stillness`, chain `4c78adac`), published 2026-12-09 from
commit 3fa2338. `finalize_registration` has been called.

| Object | ID |
|---|---|
| Package | `0x3855b1c6ec09d6f6f358154946b29eb19e1da99ab731e3aeda0568c5dfd92063` |
| Coin type | `0x3855b1c6ec09d6f6f358154946b29eb19e1da99ab731e3aeda0568c5dfd92063::armnt::ARMNT` |
| `Currency<ARMNT>` (shared, in the coin registry) | `0x0ddfcf3d68d9071e94d207203eff08bda970b923efc18ce92d6a14aa19426f2a` |
| `TreasuryCap<ARMNT>` | `0x52db3b341e2968adcabf199cbc88778011e4aa6016273f772c1d316742b82bfe` |
| `MetadataCap<ARMNT>` | `0x1bd95446428288befb208ebac1b4f53c163a92d60a9147fbee9bd98024edcc0f` |
| `UpgradeCap` | `0x661ebaa969d50ed4faa5c4ba7c8adfe2ca48581c082c8574997429132b3f8369` |
| Initial 100,000 ARMNT coin | `0x8c38ea4ac2dd6e14bc812a471e20b8b978faacd74ddad4995c83f664d4e0712a` |

The caps and the initial coin are held by the publisher,
`0x9fead0aa3f0fd21e97319f6a594ca05b4a6cfa392728cc0390a7ec66d1b6844b`.
Publish digest `5xcfoQbyzLfgojFzfPP5cQs23qcDH32pbN4Qi5PHZPS4`; registration
digest `ATdZGGSjG29pVzdCih2WVj1vzU5p8nE2LuKTHaz6E8Kq`.
