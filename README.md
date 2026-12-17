<p align="center">
  <img src="assets/armature-cover.png" alt="Armature Project banner">
</p>

# Armature

Armature lets a group of players run an organization on-chain: a shared treasury, a vault for the things the organization controls, a board or token holders who decide, and rules for who can approve what. The rules are enforced by Move contracts on [Sui](https://sui.io), so no single member can quietly get around them.

Built for [EVE Frontier](https://evefrontier.com) tribes, alliances and syndicates, and general-purpose by design.

**In brief**

- **One primitive.** An organizational unit (OU) is a governance root with a treasury, a capability vault, a charter and an emergency freeze. A tribe is one OU with teams (SubOUs) under it; an alliance is a tree of them.
- **Two ways to decide.** A board, one member one vote, or stake, where token holders back delegates who vote with that weight.
- **Everything is a typed proposal.** Paying someone, adding a member, minting a coin, upgrading a contract: each is a proposal type the organization has enabled, with its own quorum, approval threshold, delay and cooldown.
- **Least authority.** Each proposal type holds only the permissions the organization granted it, and every function that changes state checks them. An approved profile edit cannot be spent on a withdrawal. Changing a grant takes 80% of the whole board.
- **No keys to the assets.** Nobody can move an organization's coins or change its rules from outside its governance. The one standing key, the emergency freeze, can only halt, and a vote can always lift it.
- **Open to extension.** Any package can define new proposal types. An organization opts in with one vote and decides what they may touch.

**Status (December 2026).** The framework, the proposal library, staking, the ARMNT governance token, the receipt vault and order-book trading are published for EVE Frontier cycle 8, which runs on Sui testnet. Players run their organizations at [armature.network](https://armature.network). Upgrades to the core packages are approved through an Armature organization. Armature is not on mainnet yet, and federation, a ticker registry and charter-enforced invariants are planned. The whitepaper has the full design, the permission model, and the status of every package.

> **[Watch the demo →](https://youtu.be/P60Oe7JcIio)** | **[Read the whitepaper →](https://github.com/loash-industries/armature/releases/latest)** | **[View the roadmap →](ROADMAP.md)**

## Architecture

```
Move contracts (Sui)  →  Rust indexer  →  PostgreSQL  →  React UI
```

This repo contains the on-chain Move packages, their release tooling and the whitepaper. The indexer (`armature-indexer`) and the web application live in separate repositories.

## Repository Structure

```
├── packages/
│   ├── armature_framework/     # The kernel
│   │   └── sources/            #   ou, org, proposal, permissions, governance,
│   │       │                   #   board_voting, staked_voting, composite,
│   │       │                   #   treasury_vault, capability_vault, charter,
│   │       │                   #   emergency, controller, external_execution,
│   │       │                   #   tribe, encrypted_entry, spend_guard,
│   │       │                   #   version, utils
│   │       ├── types/          #   framework proposal payloads
│   │       └── handlers/       #   their handlers (admin, board, member,
│   │                           #   freeze, lifecycle)
│   ├── armature_proposals/     # Proposal type modules
│   │   └── sources/
│   │       ├── currency/       #   mint, burn, allowances, deny list, currency ops
│   │       ├── subou/          #   pause, controller member ops, cap transfer/reclaim
│   │       ├── treasury/       #   send coin, small payments, inter-OU transfers
│   │       ├── upgrade/        #   adopt upgrade caps, package upgrades
│   │       └── vault/          #   adopt and release capabilities
│   ├── armature_staking/       # Stakes and delegates for staked governance
│   ├── armature_token/         # The Armature Network Token (ARMNT)
│   ├── armature_mvr/           # Move Registry PackageInfo for vaulted packages
│   ├── armature_trading/       # OU trading on the Trinary Exchange order book
│   ├── primitives/             # Vault and agreements packages, in tiers
│   │   ├── roles/              #   (see docs/armature-vault.md): the shared
│   │   └── agreements/         #   Principal, and what every agreement shares
│   ├── composites/
│   │   ├── armature_vault/     #   OU-gated warehouse-receipt vault, keyspaces
│   │   └── hauling_agreements/ #   collateralized hauling agreements
│   ├── extensions/
│   │   └── agreement_roles/    #   claim gate: who may act on an agreement
│   ├── integration/
│   │   └── hauling_claim_tests/ #  unpublished end-to-end tests
│   └── armature_world_bridge/  # EVE Frontier world integration
├── specs/                      # Design docs, ADRs, and formal spec
├── proposals/                  # Proposal design docs and e2e tests
├── testing/                    # Test utilities
├── docs/                       # Development guides
├── scripts/                    # Deploy and utility scripts
├── docker/                     # Dockerfiles and deploy scripts
├── whitepaper/                 # Typst source (PDF is built, not committed)
├── docker-compose.dev.yml      # Full dev stack
├── Makefile                    # Dev task automation
└── package.json                # Node workspace root
```

## Quick Start

### Prerequisites

- Docker and Docker Compose v2+
- ~2 GB disk (for the Sui tools image)
- Ports 9000, 9123 available

### Run the full stack

```bash
make dev
```

This starts sui-localnet, deploys Armature packages, and creates a test OU.

To include EVE Frontier world-contracts (requires `make dev-deps` first):

```bash
docker compose -f docker-compose.dev.yml --profile world up
```

See [docs/local-dev.md](docs/local-dev.md) for the full development guide and troubleshooting.

### Makefile targets

| Target | Description |
|--------|-------------|
| `make dev` | Start the full stack (foreground) |
| `make dev-up` | Start the full stack (detached) |
| `make dev-down` | Stop all services |
| `make dev-reset` | Wipe volumes and redeploy from scratch |
| `make dev-logs` | Tail logs for all services |
| `make dev-ps` | Show running services |
| `make dev-deps` | Clone world-contracts (needed for `--profile world`) |
| `make dev-deps-update` | Update world-contracts to latest |
| `make deploy-world` | Re-run world-contracts deployment only |
| `make deploy-armature` | Re-run Armature deployment only |
| `make dev-docs` | Watch and recompile the whitepaper |
| `make build-docs` | Build the whitepaper PDF for release |
| `make clean` | Remove all Docker volumes and generated config |

To cut a new whitepaper version, see [docs/whitepaper-release.md](docs/whitepaper-release.md).

## Move Contracts

The core protocol is three packages, with companions around it:

- **armature_staking** — Stakes, delegates and totals for staked governance. Knows nothing about OUs, sits below the framework, and is meant to be made immutable after audit. See [docs/staked-governance.md](docs/staked-governance.md).
- **armature_framework** — The kernel: the OU and its treasury vault, capability vault, charter and emergency freeze; board and staked voting; the proposal execution engine (hot-potato pattern); permission bits and borrow scopes; composites; the SubOU hierarchy; bypass execution; migration; version gating; and the proposal types that change who may do what. See [internal_workings.md](packages/armature_framework/internal_workings.md).
- **armature_proposals** — The first-party library of proposal types: treasury spending, currency issuance, deny-list control, capability custody, SubOU control, package upgrades, and tribe setup. See [docs/proposal-types.md](docs/proposal-types.md).
- **armature_world_bridge** — Integration layer for the EVE Frontier world-contracts (autojoin).
- **armature_token** — The Armature Network Token (ARMNT). See [docs/armature-token.md](docs/armature-token.md).
- **armature_mvr** — One proposal type that creates a Move Registry `PackageInfo` for a package whose `UpgradeCap` an OU holds. See [docs/armature-mvr.md](docs/armature-mvr.md).
- **armature_trading** — Proposal types that let an OU trade on the [Trinary Exchange](https://trinary.exchange) order book through a custody-held `TradingAccount` (moved from Algorithmic-Warfare/armature-trading; see [its README](packages/armature_trading/README.md) and [docs/trading-proposal-types.md](docs/trading-proposal-types.md)).

```bash
# Build
sui move build --path packages/armature_framework

# Test
sui move test --path packages/armature_framework

# Format
bunx prettier-move -c packages/armature_framework/sources/**/*.move --write
```

### Vault and Agreements Packages

The OU-gated receipt vault (`armature_vault`) and the agreements packages
(`roles`, `agreements`, `hauling_agreements`, `agreement_roles`) moved here from
[Algorithmic-Warfare/armature-vault](https://github.com/Algorithmic-Warfare/armature-vault),
where its git history stays. They keep that repo's tiers under `packages/` (`primitives`,
`composites`, `extensions`, `integration`), whose dependency rules are in
[docs/armature-vault.md](docs/armature-vault.md). They still pin
`armature_framework` by git revision rather than by local path, and
[`.github/workflows/vault-move-test.yml`](.github/workflows/vault-move-test.yml)
builds and tests them and checks each package's pins and allowed dependencies.

```bash
cd packages/composites/armature_vault
sui move build --build-env testnet
sui move test --build-env testnet
```

## License

See [LICENSE](LICENSE) for details.
