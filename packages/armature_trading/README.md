# armature-trading

This package moved here from
[Algorithmic-Warfare/armature-trading](https://github.com/Algorithmic-Warfare/armature-trading)
(its `main` branch), whose git history stays there. It takes `armature_framework`,
`armature_vault` and `roles` from this repo by local path.

`armature_trading` is a standalone, optional Move package that lets an Armature
OU trade on the [Trinary Exchange](https://trinary.exchange) order book
(`triex`). Every trading operation (setup, deposit, place/cancel order, sweep)
runs through the `ExecutionTicket<P>` proposal pipeline in `armature_framework`.
Each one works on its own, inside a composite proposal, or through an
`ExternalExecutionCap`, with no changes to the framework.

## Target environment: `live` (cycle 8, c8-live)

| Dep | Source | Rev |
|-----|--------|-----|
| `armature` (framework) | this repo, `packages/armature_framework` | local |
| `armature_vault` | this repo, `packages/composites/armature_vault` | local |
| `roles` | this repo, `packages/primitives/roles` | local |
| `triex` | loash-industries/trinary-exchange `packages/triex` (live `0x16c12cd5…`) | `e039a40` |
| `multicoin` | loash-industries/trinary-exchange `packages/multicoin` (live `0x40a757c3…`) | `e039a40` |
| `token` (CRED) | loash-industries/cred `packages/token` | `843539e` |

`e039a40` is the trinary-exchange commit that records the c8-live publish
(trinary-exchange#52). armature_vault pins multicoin at the same commit, so the
`OuReceiptVault`'s `multicoin::Balance` and the `TradingAccount`'s are the same
type. `token` is pinned to the cred commit triex itself pins.

## How an OU holds a TradingAccount

A triex `TradingAccount` has a fixed `owner` address, and only the owner may
mint caps. An OU cannot sign as any address, so the account is owned by a
shared `TradingCustody` object. **`SetupTradingAccount`** (governance) creates
the custody and calls triex's `new_with_uid_owner_and_caps` (TRIEX-158) with
the custody's UID and the shared `FeePolicy` (triex version-gates account
creation and every `TradeProof` on it). triex returns the Deposit, Withdraw and Trade caps, and they
are stored in the custody in the same transaction. The account can trade as
soon as setup commits.

The caps never leave the custody. Only this package can borrow them, and every
handler checks that the custody belongs to the OU that approved the ticket.
Because nobody can sign as the custody's address, the owner-only triex functions
(`withdraw`, `mint_*_cap`, `revoke_trade_cap`, `register_trading_account`) are
never callable on the account.

An OU can run `SetupTradingAccount` more than once. Each run makes a separate
custody and account, and payloads name the account by ID.

## Modules

- `trading_ops`: the eleven `execute_*` handlers.
- `trading_custody`: the `TradingCustody` object and cap access
  limited to this package.
- `trading_permissions`: the permission bits each type needs in its enabling
  config.
- One payload module per type: `setup_trading_account`, `deposit_coin_to_book`,
  `deposit_from_ou_vault_to_book`, `create_multicoin_pool`, `place_limit_order`,
  `place_market_order`, `cancel_order`, `place_limit_order_coin`,
  `cancel_order_coin`, `sweep_coin_to_treasury`, `sweep_multicoin_to_ou_vault`.

See [docs/trading-proposal-types.md](../../docs/trading-proposal-types.md) for each type.

## Trade lifecycle

The framework's `TreasuryVault` holds only coins, so multicoin items move
between an armature_vault `OuReceiptVault` and the book.

**Selling items (ask):** `DepositFromOuVaultToBook` → `PlaceLimitOrder(is_bid=false)`
→ *(fill)* → `withdraw_settled_amounts_permissionless` → `SweepCoinToTreasury`.

**Buying items (bid):** `DepositCoinToBook` → `PlaceLimitOrder(is_bid=true)`
→ *(fill)* → `withdraw_settled_amounts_permissionless` → `SweepMulticoinToOuVault`.

Anyone can call `multicoin_pool::withdraw_settled_amounts_permissionless` (no
cap, no governance). A bot or an OU member runs it to move settled fills into
the TradingAccount before a sweep.

## Enabling the types

Enable each type on the OU with `EnableProposalType` (or a `ProposalTypeInit`
override at OU creation). Take the permission bits from `trading_permissions`:
`DepositCoinToBook<T>` and `CreateMulticoinPool<Q>` need `TREASURY_WITHDRAW`,
and the others need none. No
type borrows from the `CapabilityVault`, so every borrow scope stays empty.

The two `OuReceiptVault` handlers also need the executor to satisfy the vault's
ACL: its `Withdraw` role for `DepositFromOuVaultToBook` and its `Deposit` role
for `SweepMulticoinToOuVault`. With an `Ou { ou_id }` principal, that means the
executor is a board member of the ticket's OU.

## Build & test

```bash
cd packages/armature_trading
sui move build -e live
sui move test -e live
```

The tests cover setup, the deposit and sweep handlers, `CreateMulticoinPool`
and the coin-pool order handlers (`PlaceLimitOrderCoin`, `CancelOrderCoin`),
the last two also through `board_voting::submit_vote_execute`. The multicoin
order handlers (`PlaceLimitOrder`, `PlaceMarketOrder`, `CancelOrder`) are only
type-checked.

## Publishing for cycle 8

The c8 build is a fresh `live` lineage, not an upgrade of the
`testnet_stillness` package: the dependencies changed, and the setup and
coin-cancel handlers now take `&FeePolicy`. Publish to `live` with the
toolchain in `.sui-version` (`sui client publish -e live`), after triex,
armature and armature_vault, which are already published on live.

## Open items

- **Custody migration.** A custody is tied to one OU for good. Moving an
  account to a migrated OU would need a new governance type.
- **Coin-pair pools.** `Pool<Base, Quote>` supports limit orders and cancels
  only. There is no coin-pool market order and no coin-pool creation type.
