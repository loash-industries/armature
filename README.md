<p align="center">
  <img src="assets/armature-cover.png" alt="Armature Project banner">
</p>

# Armature

A programmable OU protocol on the [Sui](https://sui.io) blockchain. Armature provides the organizational primitives — governance, treasury, capability vaults, charters, and proposals — for decentralized communities to coordinate without admin keys or backdoors.

Built for the [EVE Frontier](https://evefrontier.com) ecosystem, but general-purpose by design.

Players use Armature to represent their tribes, alliances, and syndicates on-chain. It gives organizations the tools to scale, capture player-generated value, and build relationships backed by code guarantees — no handshake deals, no trust assumptions. The goal: a civilizational mesh woven from one repeated, powerful primitive.

> **[Watch the demo →](https://youtu.be/P60Oe7JcIio)** | **[Read the whitepaper →](https://github.com/loash-industries/armature/releases/latest)** | **[View the roadmap →](ROADMAP.md)**

## Architecture

```
Move contracts (Sui)  →  Rust indexer  →  PostgreSQL  →  React UI
```

This repo contains the on-chain Move packages only. The indexer lives in `armature-indexer` (separate repo).

## Repository Structure

```
├── packages/
│   ├── armature_framework/     # Core Move modules (15)
│   │   └── sources/            #   ou, proposal, governance, treasury_vault,
│   │                           #   capability_vault, charter, emergency,
│   │                           #   board_voting, controller, tribe, composite,
│   │                           #   encrypted_entry, external_execution,
│   │                           #   spend_guard, utils
│   ├── armature_proposals/     # Proposal type modules
│   │   └── sources/
│   │       ├── admin/          #   metadata, proposal config, enable/disable types
│   │       ├── board/          #   set board
│   │       ├── currency/       #   mint, burn, allowances, currency ops
│   │       ├── security/       #   freeze config, exemptions, admin transfer
│   │       ├── subou/         #   create, spawn, spin-out, pause, asset/cap transfer
│   │       ├── treasury/       #   send coin, small payments, inter-OU transfers
│   │       └── upgrade/        #   package upgrades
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

The protocol is split into three packages:

- **armature_framework** — Core OU primitive: lifecycle, governance config, treasury vault, capability vault, charter, emergency freeze, board voting, tribe management, and the proposal execution engine (hot-potato pattern).
- **armature_proposals** — Concrete proposal types organized by domain: admin, board, currency, security, sub-OU, treasury, and upgrades.
- **armature_world_bridge** — Integration layer for the EVE Frontier world-contracts.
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
