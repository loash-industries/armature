# Staked governance localnet harness

End-to-end test of staked governance (`armature_staking` + `armature::staked_voting`, PR #186) on a local Sui network: a staked OU with 15 delegates and 800 stakers. Results of the last run are in [`results/summary.md`](results/summary.md).

## Run

```bash
cd testing/staked-harness
npm install
node src/run.mjs                # fast: ~3 minutes, 15 delegates, 800 stakers
node src/run.mjs --deadline     # adds the 1-hour deadline path: ~75 minutes
node src/run.mjs --reset        # start over on the running localnet
node src/run.mjs --stakers 100 --burst 20 --concurrency 50
```

On macOS, run long runs under `caffeinate -dims` so the machine does not sleep. A sleeping machine stalls the localnet clock, which then jumps forward when it wakes.

**Localnet.** The harness starts `sui start --with-faucet --force-regenesis` itself when nothing is listening on `127.0.0.1:9000`: 10 s epochs for the fast run, 5-minute epochs for `--deadline`. If it started the running localnet and the epoch length is wrong for the mode, it restarts it. It never touches a localnet it did not start; it stops with instructions instead. The fast and deadline paths need different epoch lengths. Votes abort 14 epochs after a proposal's snapshot, and the shortest voting period is 1 hour (`MIN_EXPIRY_MS`). So reaching a deadline needs epochs of at least ~4.5 minutes, and then stake takes ~15 minutes to age in.

**Restarts.** Every phase, and every item inside a phase (each funding batch, mint batch, delegate, stake, top-up, redelegation, vote, unstake), is recorded in `.work/state.json`. A rerun continues where it stopped. Anything that landed on chain but was not saved before a crash is reconciled from the chain, so nothing is staked twice. The executor computes each transaction's digest before sending it and checks that digest after an error, so a retry never runs a call twice. A new localnet (a different chain id) starts the state over.

The harness keeps its own `sui` client config and keystore in `.work/sui/`, so `~/.sui` is never touched. It publishes the packages from the current checkout.

## What it does

| Phase | What happens |
| --- | --- |
| publish | Funds a deployer from the faucet and test-publishes `armature_staking`, `armature_framework` and `move/gov_coin`. |
| create OUs | A staked OU made with `org::create_configured`, with `init_scope` in the same PTB. CharterUpdate gets early pass, no delay and a 1-hour expiry; UpdateFreezeConfig gets no early pass, no delay and a 1-hour expiry. Also a second staked OU on the same coin, and a staked org (`org::create_org_configured`: staked top OU, Board Officers and Members SubOUs) checked for scope, governance and control wiring. |
| fund, mint | Gas for 816 addresses and a skewed GOV distribution, 100 recipients per PTB: 5 whales, 50 mid holders, a long tail, one small delegate, one dust delegate. |
| register delegates | 15 delegates in the OU's scope, plus one in the second OU's scope. |
| stake | 600 stakers spread over delegates by a Zipf law at concurrency 100, then a burst of 200 at a single delegate. |
| mixed operations | 40 `add_stake`, 40 `redelegate`, 30 `unstake`, and one stake in the second OU's scope. |
| age | Waits 3 epoch boundaries past the last stake change. |
| invariants | Reads every `Stake`, `Delegate` and `TotalStake` and checks the sums. Checks `power_at` / `total_at` for every readable snapshot against the harness's own per-epoch record (the snapshot rule). Checks history length. |
| proposals | Submits an UpdateFreezeConfig proposal. Adds stake after its snapshot and checks the vote weight ignores it. Runs a 13-delegate vote burst and checks the tally and that the proposal stays Active. Runs seven negative checks. Then drives a CharterUpdate early-pass proposal where the deciding vote, `ticket_from_vote_readonly` and the handler share one PTB. |
| deadline (`--deadline` only) | Waits out the hour. Checks that a winning proposal can't be deleted inside its window. Reclaims most receipts, checks a non-executor cannot execute, finalizes, and executes through the designated executor. |
| teardown | Every staker unstakes. Checks each got back exactly what they staked and that every delegate and both totals return to zero. |

## Output

- `results/summary.md` (committed): checks, negative checks with their abort codes, throughput and contention, gas per operation (computation, storage, rebate, non-refundable storage fee, net; p50 / p95 / total) and the per-staker lifetime cost.
- `.work/txlog.jsonl`: one row per transaction with op, staker index, digest, epoch, latency, retries and every gas field.
- `.work/state.json`, `.work/localnet.log`, `.work/sui/`: run state, the localnet's log, the private client config.
