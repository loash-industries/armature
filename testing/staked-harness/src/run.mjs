#!/usr/bin/env node
// Staked-governance localnet harness. Publishes armature_staking +
// armature_framework (current checkout) + a governance coin, then drives a
// staked OU with N delegates and M stakers through staking, aging, invariant
// checks, a vote burst, negative checks, an early-pass proposal (vote, pass and
// execute in one PTB) and a full unstake teardown.
//
//   node src/run.mjs                 # fast: 10 s epochs, a few minutes
//   node src/run.mjs --deadline      # adds the 1-hour deadline path: 5-min epochs, ~75 min
//   node src/run.mjs --reset         # start over (same localnet)
//
// The harness starts its own localnet (`sui start --force-regenesis`) when none
// is running, and restarts it when it started the one that is running and the
// epoch length does not fit the mode. Every phase and every item inside a phase
// is resumable: state lives in .work/state.json, and on a restart anything that
// landed on chain but was not saved is reconciled from the chain.
import { spawn } from 'node:child_process';
import { appendFileSync, existsSync, mkdirSync, openSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';
import {
  abortNames, client, clockMs, cliKeypair, createdOf, currentEpoch, Ed25519Keypair, ensureCliConfig, fields, fund,
  gasOf, multiFields, parseAbort, pool, run, sleep, testPublish, Transaction,
} from './lib/sui.mjs';
import { writeSummary } from './summary.mjs';

const harnessDir = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const repoRoot = resolve(harnessDir, '..', '..');
const workDir = join(harnessDir, '.work');
const resultsDir = join(harnessDir, 'results');
const statePath = join(workDir, 'state.json');
const txLog = join(workDir, 'txlog.jsonl');
const pidPath = join(workDir, 'localnet.pid');

const { values: opts } = parseArgs({
  options: {
    delegates: { type: 'string', default: '15' },
    stakers: { type: 'string', default: '800' },
    concurrency: { type: 'string', default: '100' },
    burst: { type: 'string', default: '200' },
    deadline: { type: 'boolean', default: false },
    reset: { type: 'boolean', default: false },
  },
});
const N_DELEGATES = Number(opts.delegates);
const N_STAKERS = Number(opts.stakers);
const CONC = Number(opts.concurrency);
const N_BURST = Number(opts.burst);
const MODE = opts.deadline ? 'deadline' : 'fast';
// Fast: aging takes ~30 s. Deadline: the 14-epoch vote cap (70 min) must exceed
// the 1-hour minimum voting period, so epochs must be at least ~4.5 min.
const EPOCH_MS = MODE === 'fast' ? 10_000 : 300_000;
if (N_DELEGATES < 15) throw new Error('the scenario needs at least 15 delegates (13 voters, one small, one dust)');

const DECIMALS = 1_000_000n;
const tok = (n) => BigInt(n) * DECIMALS;
const MIN_QUORUM = tok(100_000);
const MIN_VOTE_POWER = tok(1_000);
const MIN_PROPOSE_BPS = 200; // 2%
const HOUR = 3_600_000;
const MIN_STAKE_EPOCHS = 3;
const MAX_VOTING_EPOCHS = 14;

const log = (...a) => console.error(`[${new Date().toISOString().slice(11, 19)}]`, ...a);

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------

mkdirSync(workDir, { recursive: true });
mkdirSync(resultsDir, { recursive: true });
const reviver = (k, v) => (typeof v === 'string' && /^-?\d+n$/.test(v) ? BigInt(v.slice(0, -1)) : v);
const fresh = () => ({ done: [], checks: [], negatives: [], deltas: [], timings: {}, notes: [], publishGas: [], started: new Date().toISOString() });
let S = !opts.reset && existsSync(statePath) ? JSON.parse(readFileSync(statePath, 'utf8'), reviver) : fresh();
if (opts.reset) rmSync(txLog, { force: true });
let lastSave = 0;
const save = (force = true) => {
  if (!force && Date.now() - lastSave < 2_000) return;
  lastSave = Date.now();
  writeFileSync(statePath, JSON.stringify(S, (k, v) => (typeof v === 'bigint' ? `${v}n` : v), 2));
};

const kp = (secret) => Ed25519Keypair.fromSecretKey(secret);
const newKey = () => {
  const k = Ed25519Keypair.generate();
  return { secret: k.getSecretKey(), address: k.toSuiAddress() };
};

/** Append a tx's gas and timing to the raw log. `who` tags staker transactions for lifetime cost. */
function record(op, r, who = null) {
  const g = gasOf(r.res.effects);
  appendFileSync(
    txLog,
    JSON.stringify({ op, who, digest: r.res.digest, ok: r.ok, error: r.error ? String(r.error).slice(0, 300) : null, ms: Math.round(r.ms), retries: r.retries, epoch: Number(r.res.effects.executedEpoch), ...g }) + '\n',
  );
  return r;
}

function check(name, pass, detail = '') {
  S.checks.push({ name, pass, detail: String(detail) });
  log(`${pass ? 'PASS' : 'FAIL'} ${name}${detail ? ` — ${detail}` : ''}`);
  save();
}

const NAMES = abortNames(
  ['armature_staking/sources/staking.move', ...['staked_voting', 'proposal', 'ou', 'governance'].map((m) => `armature_framework/sources/${m}.move`)].map(
    (p) => join(repoRoot, 'packages', p),
  ),
);

async function negative(name, expect, build, signer) {
  if (S.negatives.some((n) => n.name === name)) return;
  const r = await run(build, signer, { allowFailure: true, budget: 200_000_000n });
  record(`negative: ${name}`, r);
  const a = parseAbort(r.error);
  const got = a.module ? `${a.module}::${NAMES[a.module]?.[a.code] ?? a.code} (${a.code})` : r.ok ? 'no abort' : String(r.error);
  const pass = !r.ok && (!expect || got.includes(expect));
  S.negatives.push({ name, expected: expect, got, pass });
  log(`${pass ? 'PASS' : 'FAIL'} negative ${name}: ${got}`);
  save();
}

// ---------------------------------------------------------------------------
// Localnet
// ---------------------------------------------------------------------------

const pidAlive = (pid) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

async function epochDurationMs() {
  return Number((await client.getLatestSuiSystemState()).epochDurationMs);
}

async function ensureLocalnet() {
  let reachable = await client.getChainIdentifier().then(() => true, () => false);
  if (reachable) {
    const dur = await epochDurationMs();
    if (dur === EPOCH_MS) return;
    const ours = existsSync(pidPath) ? Number(readFileSync(pidPath, 'utf8')) : null;
    if (!ours || !pidAlive(ours)) {
      throw new Error(`a localnet with ${dur} ms epochs is running and the harness did not start it; ${MODE} mode needs ${EPOCH_MS} ms. Stop it, or start one with \`sui start --with-faucet --force-regenesis --epoch-duration-ms ${EPOCH_MS}\``);
    }
    log(`restarting the harness's localnet: ${dur} ms epochs, ${MODE} mode needs ${EPOCH_MS} ms`);
    process.kill(ours);
    for (let i = 0; i < 60 && pidAlive(ours); i++) await sleep(500);
    reachable = false;
  }
  log(`starting localnet (${EPOCH_MS} ms epochs)`);
  const out = openSync(join(workDir, 'localnet.log'), 'a');
  const child = spawn('sui', ['start', '--with-faucet', '--force-regenesis', '--epoch-duration-ms', String(EPOCH_MS)], {
    detached: true,
    stdio: ['ignore', out, out],
  });
  child.unref();
  writeFileSync(pidPath, String(child.pid));
  for (let i = 0; ; i++) {
    if (i > 240) throw new Error('localnet did not come up; see .work/localnet.log');
    const ok = await client.getChainIdentifier().then(() => true, () => false);
    if (ok) {
      const faucet = await fetch(`${process.env.SUI_FAUCET_URL ?? 'http://127.0.0.1:9123'}/`).then(() => true, () => false);
      if (faucet) break;
    }
    await sleep(500);
  }
}

// ---------------------------------------------------------------------------
// Distribution plan (deterministic)
// ---------------------------------------------------------------------------

function mulberry32(seed) {
  return () => {
    seed |= 0;
    seed = (seed + 0x6d2b79f5) | 0;
    let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

/**
 * 5 whales (1,000,000 GOV, one per delegate 0-4), 50 mid holders (10,000 GOV),
 * a long tail (10-1,000 GOV), two stakers on the small delegate 13 (1,500 GOV
 * each: above min_vote_power, below the 2% propose share) and one dust staker
 * on delegate 14 (500 GOV, below min_vote_power). Mid and tail pick delegates
 * 0-12 by a Zipf law; the burst group all stakes to delegate 0.
 */
function plan() {
  const rnd = mulberry32(8);
  const zipf = (n) => {
    const w = Array.from({ length: n }, (_, i) => 1 / (i + 1));
    let x = rnd() * w.reduce((a, b) => a + b, 0);
    for (let i = 0; i < n; i++) if ((x -= w[i]) <= 0) return i;
    return n - 1;
  };
  const stakers = [];
  for (let i = 0; i < N_STAKERS; i++) {
    let amount;
    let delegate;
    if (i < 5) [amount, delegate] = [tok(1_000_000), i];
    else if (i < 55) [amount, delegate] = [tok(10_000), zipf(13)];
    else if (i === N_STAKERS - 3 || i === N_STAKERS - 2) [amount, delegate] = [tok(1_500), 13];
    else if (i === N_STAKERS - 1) [amount, delegate] = [tok(500), 14];
    else [amount, delegate] = [tok(10 + Math.floor(rnd() * 991)), zipf(13)];
    stakers.push({ i, ...newKey(), amount, delegate, group: 'spread' });
  }
  const tail = stakers.filter((s) => s.i >= 55 && s.i < N_STAKERS - 3);
  for (const s of tail.slice(0, N_BURST)) Object.assign(s, { delegate: 0, group: 'burst' });
  const rest = tail.slice(N_BURST);
  rest.slice(0, 40).forEach((s) => (s.role = 'adder'));
  rest.slice(40, 80).forEach((s) => (s.role = 'mover'));
  rest.slice(80, 110).forEach((s) => (s.role = 'leaver'));
  return stakers;
}

// ---------------------------------------------------------------------------
// Move call helpers
// ---------------------------------------------------------------------------

const T = () => ({
  gov: `${S.pkg.gov}::gov::GOV`,
  meta: `${S.pkg.framework}::update_metadata::UpdateMetadata`,
  frz: `${S.pkg.framework}::update_freeze_config::UpdateFreezeConfig`,
});
const stk = (fn) => `${S.pkg.staking}::staking::${fn}`;
const fw = (mod, fn) => `${S.pkg.framework}::${mod}::${fn}`;
const deployerKp = () => cliKeypair(join(workDir, 'sui'));
const epochOf = (r) => Number(r.res.effects.executedEpoch);

async function powerAt(delegateIds, totalId, snapshot) {
  const tx = new Transaction();
  for (const id of delegateIds) tx.moveCall({ target: stk('power_at'), typeArguments: [T().gov], arguments: [tx.object(id), tx.pure.u64(snapshot)] });
  if (totalId) tx.moveCall({ target: stk('total_at'), typeArguments: [T().gov], arguments: [tx.object(totalId), tx.pure.u64(snapshot)] });
  const res = await client.devInspectTransactionBlock({ sender: S.deployerAddress, transactionBlock: tx });
  if (res.effects.status.status !== 'success') throw new Error(`power_at devInspect failed: ${res.effects.status.error}`);
  return res.results.map((r) => Buffer.from(r.returnValues[0][0]).readBigUInt64LE());
}

/** Expected power_at(s) from recorded deltas: the lowest end-of-epoch value over s-3..s-1. */
function expectedAt(key, s) {
  const endOf = (e) => S.deltas.filter((d) => d.key === key && d.epoch <= e).reduce((a, d) => a + BigInt(d.delta), 0n);
  let min = null;
  for (let e = s - MIN_STAKE_EPOCHS; e <= s - 1; e++) {
    const v = e < 0 ? 0n : endOf(e);
    if (min === null || v < min) min = v;
  }
  return min;
}
const delta = (key, amount, epoch) => S.deltas.push({ key, delta: amount.toString(), epoch });

async function timed(label, items, conc, fn) {
  if (!items.length) return;
  const t0 = performance.now();
  const rs = (await pool(items, conc, fn)).filter(Boolean);
  const wall = performance.now() - t0;
  if (!rs.length) return;
  const lat = rs.map((r) => r.ms).sort((a, b) => a - b);
  S.timings[label] = {
    txs: rs.length, concurrency: conc, wallMs: Math.round(wall), tps: +(rs.length / (wall / 1000)).toFixed(1),
    p50ms: Math.round(lat[Math.floor(lat.length * 0.5)]), p95ms: Math.round(lat[Math.floor(lat.length * 0.95)]), maxMs: Math.round(lat.at(-1)),
    retries: rs.reduce((a, r) => a + r.retries, 0), failures: rs.filter((r) => !r.ok).length,
  };
  log(`${label}: ${JSON.stringify(S.timings[label])}`);
  save();
}

/** Stakers whose stake landed on chain but was not saved (a crash mid-batch). */
async function reconcileStakes() {
  const missing = S.stakers.filter((s) => !s.stakeId && !s.failed);
  if (!missing.length) return;
  let found = 0;
  await pool(missing, 25, async (s) => {
    const { data } = await client.getOwnedObjects({
      owner: s.address,
      filter: { StructType: `${S.pkg.staking}::staking::Stake<${T().gov}>` },
      options: { showContent: true, showPreviousTransaction: true },
    });
    if (!data.length) return;
    const o = data[0].data;
    const tx = await client.getTransactionBlock({ digest: o.previousTransaction, options: { showEffects: true } });
    const e = Number(tx.effects.executedEpoch);
    s.stakeId = o.objectId;
    s.staked = BigInt(o.content.fields.balance);
    delta(`d${s.delegate}`, s.staked, e);
    delta('total', s.staked, e);
    found++;
  });
  if (found) {
    S.notes.push(`Reconciled ${found} stakes that landed on chain before a crash.`);
    save();
  }
}

// ---------------------------------------------------------------------------
// Setup phases
// ---------------------------------------------------------------------------

async function publish() {
  S.chainId = await client.getChainIdentifier();
  const cliDir = join(workDir, 'sui');
  rmSync(cliDir, { recursive: true, force: true });
  const cliConfig = ensureCliConfig(cliDir);
  const deployer = deployerKp();
  S.deployerAddress = deployer.toSuiAddress();

  const needSui = BigInt(N_STAKERS) * 300_000_000n + BigInt(N_DELEGATES + 2) * 2_000_000_000n + 20_000_000_000n;
  for (let i = 0; ; i++) {
    const bal = BigInt((await client.getBalance({ owner: S.deployerAddress })).totalBalance);
    if (bal >= needSui) break;
    if (i > 120) throw new Error(`faucet funding stalled at ${bal}`);
    await fund(S.deployerAddress).catch(() => sleep(1_000));
  }
  const { data: coins } = await client.getCoins({ owner: S.deployerAddress, limit: 200 });
  if (coins.length > 1) {
    await run(() => {
      const tx = new Transaction();
      tx.setGasPayment(coins.map(({ coinObjectId, version, digest }) => ({ objectId: coinObjectId, version, digest })));
      tx.transferObjects([tx.gas], S.deployerAddress);
      return tx;
    }, deployer, { budget: 50_000_000n });
  }
  const pubfile = join(workDir, 'pub.toml');
  rmSync(pubfile, { force: true });
  const pub = (dir, what) => {
    log(`publishing ${what}`);
    const p = testPublish({ dir, cliConfig, pubfile });
    S.publishGas.push({ what, ...gasOf(p.response.effects) });
    return p;
  };
  const staking = pub(join(repoRoot, 'packages/armature_staking'), 'armature_staking');
  const framework = pub(join(repoRoot, 'packages/armature_framework'), 'armature_framework');
  const gov = pub(join(harnessDir, 'move/gov_coin'), 'gov_coin');
  S.pkg = { staking: staking.packageId, framework: framework.packageId, gov: gov.packageId };
  S.registryId = createdOf(staking.response, '::staking::StakingRegistry')[0].objectId;
  S.treasuryCapId = createdOf(gov.response, '::coin::TreasuryCap<')[0].objectId;
  S.delegates = Array.from({ length: N_DELEGATES }, () => newKey());
  S.executor = newKey();
  S.stakers = plan();
}

async function createOus() {
  const deployer = deployerKp();
  const mkOu = async (name, overrides) => {
    const r = await run(() => {
      const tx = new Transaction();
      const init = tx.moveCall({
        target: fw('governance', 'init_staked'),
        typeArguments: [T().gov],
        arguments: [tx.pure.u64(MIN_QUORUM), tx.pure.u64(MIN_VOTE_POWER), tx.pure.u16(MIN_PROPOSE_BPS), tx.pure.vector('address', [S.executor.address])],
      });
      const inits = overrides.map(([type, key, early]) => {
        let cfg = tx.moveCall({
          target: fw('proposal', 'new_config'),
          arguments: [tx.pure.u16(1_000), tx.pure.u16(5_000), tx.pure.u64(0), tx.pure.u64(HOUR), tx.pure.u64(0), tx.pure.u64(0)],
        });
        cfg = tx.moveCall({ target: fw('proposal', 'with_early_pass'), arguments: [cfg, tx.pure.bool(early)] });
        return tx.moveCall({ target: fw('ou', 'new_type_init'), typeArguments: [type], arguments: [tx.pure.string(key), cfg] });
      });
      const vec = tx.makeMoveVec({ type: `${S.pkg.framework}::ou::ProposalTypeInit`, elements: inits });
      const ouId = tx.moveCall({ target: fw('org', 'create_configured'), arguments: [init, tx.pure.string(name), tx.pure.string(''), vec] });
      tx.moveCall({ target: stk('init_scope'), typeArguments: [T().gov], arguments: [tx.object(S.registryId), ouId] });
      return tx;
    }, deployer, { budget: 1_000_000_000n });
    record('create_ou + init_scope', r);
    const one = (s) => createdOf(r.res, s)[0].objectId;
    return { id: one('::ou::OU'), charterId: one('::charter::Charter'), freezeId: one('::emergency::EmergencyFreeze'), totalId: one('::staking::TotalStake<') };
  };
  S.ou ??= await mkOu('Staked harness OU', [
    [T().meta, 'CharterUpdate', true],
    [T().frz, 'UpdateFreezeConfig', false],
  ]);
  save();
  S.ou2 ??= await mkOu('Second OU on the same coin', []);
  log(`OU ${S.ou.id}, OU2 ${S.ou2.id}`);
  S.org ??= await mkOrg();
  save();
  await checkOrg();
}

/** A staked top OU with Board Officers and Members SubOUs, through org::create_org_configured. */
async function mkOrg() {
  const deployer = deployerKp();
  const r = await run(() => {
    const tx = new Transaction();
    const init = tx.moveCall({
      target: fw('governance', 'init_staked'),
      typeArguments: [T().gov],
      arguments: [tx.pure.u64(MIN_QUORUM), tx.pure.u64(MIN_VOTE_POWER), tx.pure.u16(MIN_PROPOSE_BPS), tx.pure.vector('address', [S.executor.address])],
    });
    const empty = () => tx.makeMoveVec({ type: `${S.pkg.framework}::ou::ProposalTypeInit`, elements: [] });
    const ids = tx.moveCall({
      target: fw('org', 'create_org_configured'),
      arguments: [
        init,
        tx.pure.vector('address', [S.delegates[0].address]),
        tx.pure.vector('address', [S.delegates[1].address]),
        tx.pure.string('Staked org'),
        tx.pure.string('Officers'),
        tx.pure.string('Members'),
        tx.pure.string(''),
        tx.pure.string(''),
        tx.pure.string(''),
        tx.pure.address(deployer.toSuiAddress()),
        tx.pure.address(deployer.toSuiAddress()),
        empty(),
        empty(),
        empty(),
      ],
    });
    tx.moveCall({ target: stk('init_scope'), typeArguments: [T().gov], arguments: [tx.object(S.registryId), ids[0]] });
    return tx;
  }, deployer, { budget: 2_000_000_000n });
  record('create_org (staked top + 2 Board SubOUs) + init_scope', r);
  const ous = createdOf(r.res, '::ou::OU');
  const ev = (r.res.events ?? []).find((e) => e.type.endsWith('::ou::OUStakedInitialized'));
  const top = ev?.parsedJson?.ou_id;
  const subs = ous.map((o) => o.objectId).filter((id) => id !== top);
  return { top, subs, vaults: createdOf(r.res, '::capability_vault::CapabilityVault').map((o) => o.objectId) };
}

async function checkOrg() {
  if (S.checks.some((c) => c.name.startsWith('org:'))) return;
  const top = await fields(S.org.top);
  const gov = JSON.stringify(top.governance);
  check('org: top OU is staked with its own ID as scope', gov.includes('Staked') && gov.includes(S.org.top.slice(2)), S.org.top);
  let boardSubs = 0;
  let controlled = 0;
  for (const id of S.org.subs) {
    const f = await fields(id);
    if (JSON.stringify(f.governance).includes('Board')) boardSubs++;
    if (f.controller_cap_id) controlled++;
  }
  check('org: Officers and Members SubOUs are Board and controlled', boardSubs === 2 && controlled === 2, `${boardSubs} Board, ${controlled} controlled`);
  check('org: one capability vault each for top, officers and members', S.org.vaults.length === 3, `${S.org.vaults.length} vaults`);
}

async function fundAll() {
  const deployer = deployerKp();
  const payees = [
    ...S.delegates.map((d) => [d.address, 2_000_000_000n]),
    [S.executor.address, 2_000_000_000n],
    ...S.stakers.map((s) => [s.address, 300_000_000n]),
  ];
  S.fundedBatches ??= 0;
  for (let b = S.fundedBatches; b * 100 < payees.length; b++) {
    const batch = payees.slice(b * 100, b * 100 + 100);
    record('fund (100 recipients/PTB)', await run(() => {
      const tx = new Transaction();
      const out = tx.splitCoins(tx.gas, batch.map(([, a]) => tx.pure.u64(a)));
      batch.forEach(([addr], j) => tx.transferObjects([out[j]], addr));
      return tx;
    }, deployer, { budget: 2_000_000_000n }));
    S.fundedBatches = b + 1;
    save();
  }
  log(`funded ${payees.length} addresses`);
}

async function mintAll() {
  const deployer = deployerKp();
  const todo = S.stakers.filter((s) => !s.coinId);
  for (let i = 0; i < todo.length; i += 100) {
    const batch = todo.slice(i, i + 100);
    const r = record('mint (100 recipients/PTB)', await run(() => {
      const tx = new Transaction();
      for (const s of batch) {
        const c = tx.moveCall({ target: '0x2::coin::mint', typeArguments: [T().gov], arguments: [tx.object(S.treasuryCapId), tx.pure.u64(s.amount)] });
        tx.transferObjects([c], s.address);
      }
      return tx;
    }, deployer, { budget: 2_000_000_000n }));
    for (const c of createdOf(r.res, `::coin::Coin<${T().gov}>`)) {
      const s = batch.find((x) => x.address === c.owner.AddressOwner);
      if (s) s.coinId = c.objectId;
    }
    save();
  }
  if (!S.deployerCoinId) {
    const r = await run(() => {
      const tx = new Transaction();
      tx.transferObjects([tx.moveCall({ target: '0x2::coin::mint', typeArguments: [T().gov], arguments: [tx.object(S.treasuryCapId), tx.pure.u64(tok(5_000))] })], S.deployerAddress);
      return tx;
    }, deployer, { budget: 500_000_000n });
    S.deployerCoinId = createdOf(r.res, `::coin::Coin<${T().gov}>`)[0].objectId;
  }
  const adders = S.stakers.filter((s) => s.role === 'adder' && !s.extraCoinId);
  if (adders.length) {
    const r = record('mint (100 recipients/PTB)', await run(() => {
      const tx = new Transaction();
      for (const s of adders) tx.transferObjects([tx.moveCall({ target: '0x2::coin::mint', typeArguments: [T().gov], arguments: [tx.object(S.treasuryCapId), tx.pure.u64(tok(100))] })], s.address);
      return tx;
    }, deployer, { budget: 2_000_000_000n }));
    for (const c of createdOf(r.res, `::coin::Coin<${T().gov}>`)) adders.find((s) => s.address === c.owner.AddressOwner).extraCoinId = c.objectId;
  }
}

async function registerDelegates() {
  const reg = async (signer, scope) => {
    const r = record('register_delegate', await run(() => {
      const tx = new Transaction();
      tx.moveCall({ target: stk('register_delegate'), typeArguments: [T().gov], arguments: [tx.object(S.registryId), tx.pure.id(scope)] });
      return tx;
    }, signer, { budget: 200_000_000n }));
    return { delegateId: createdOf(r.res, '::staking::Delegate<')[0].objectId, capId: createdOf(r.res, '::staking::DelegateCap')[0].objectId };
  };
  await pool(S.delegates.filter((d) => !d.delegateId), N_DELEGATES, async (d) => {
    Object.assign(d, await reg(kp(d.secret), S.ou.id));
    save(false);
  });
  S.ou2Delegate ??= await reg(kp(S.delegates[0].secret), S.ou2.id);
}

async function stakeAll() {
  await reconcileStakes();
  const stakeOne = async (s) => {
    if (s.stakeId) return null;
    const d = S.delegates[s.delegate];
    const r = record('stake', await run(() => {
      const tx = new Transaction();
      tx.moveCall({ target: stk('stake'), typeArguments: [T().gov], arguments: [tx.object(d.delegateId), tx.object(S.ou.totalId), tx.object(s.coinId)] });
      return tx;
    }, kp(s.secret), { allowFailure: true }), s.i);
    if (!r.ok) {
      s.failed = r.error;
      return r;
    }
    s.stakeId = createdOf(r.res, '::staking::Stake<')[0].objectId;
    s.staked = s.amount;
    delta(`d${s.delegate}`, s.amount, epochOf(r));
    delta('total', s.amount, epochOf(r));
    save(false);
    return r;
  };
  await timed('stake: spread over delegates 0-14', S.stakers.filter((s) => s.group === 'spread' && !s.stakeId), CONC, stakeOne);
  await timed('stake: burst at delegate 0', S.stakers.filter((s) => s.group === 'burst' && !s.stakeId), N_BURST, stakeOne);
  S.failedStakes = S.stakers.filter((s) => s.failed).length;
  save();
}

async function mixedOps() {
  await timed('add_stake', S.stakers.filter((s) => s.role === 'adder' && s.stakeId && !s.added), CONC, async (s) => {
    const d = S.delegates[s.delegate];
    const r = record('add_stake', await run(() => {
      const tx = new Transaction();
      tx.moveCall({ target: stk('add_stake'), typeArguments: [T().gov], arguments: [tx.object(s.stakeId), tx.object(d.delegateId), tx.object(S.ou.totalId), tx.object(s.extraCoinId)] });
      return tx;
    }, kp(s.secret)), s.i);
    s.staked += tok(100);
    s.added = true;
    delta(`d${s.delegate}`, tok(100), epochOf(r));
    delta('total', tok(100), epochOf(r));
    save(false);
    return r;
  });
  await timed('redelegate', S.stakers.filter((s) => s.role === 'mover' && s.stakeId && !s.moved), CONC, async (s) => {
    const from = s.delegate;
    const to = (from + 1 + (s.i % 12)) % 13;
    const r = record('redelegate', await run(() => {
      const tx = new Transaction();
      tx.moveCall({ target: stk('redelegate'), typeArguments: [T().gov], arguments: [tx.object(s.stakeId), tx.object(S.delegates[from].delegateId), tx.object(S.delegates[to].delegateId)] });
      return tx;
    }, kp(s.secret)), s.i);
    delta(`d${from}`, -s.staked, epochOf(r));
    delta(`d${to}`, s.staked, epochOf(r));
    s.delegate = to;
    s.moved = true;
    save(false);
    return r;
  });
  await timed('unstake (mid-run)', S.stakers.filter((s) => s.role === 'leaver' && s.stakeId && !s.unstaked), CONC, (s) => unstakeOne(s));
  if (!S.ou2StakeId) {
    const r = record('stake', await run(() => {
      const tx = new Transaction();
      tx.moveCall({ target: stk('stake'), typeArguments: [T().gov], arguments: [tx.object(S.ou2Delegate.delegateId), tx.object(S.ou2.totalId), tx.object(S.deployerCoinId)] });
      return tx;
    }, deployerKp()));
    S.ou2StakeId = createdOf(r.res, '::staking::Stake<')[0].objectId;
  }
  S.lastChangeEpoch = Math.max(...S.deltas.map((d) => d.epoch));
  log(`setup done; changes span epochs ${Math.min(...S.deltas.map((d) => d.epoch))}..${S.lastChangeEpoch}; failed stakes ${S.failedStakes}`);
}

async function unstakeOne(s) {
  const d = S.delegates[s.delegate];
  const r = record('unstake', await run(() => {
    const tx = new Transaction();
    tx.transferObjects([tx.moveCall({ target: stk('unstake'), typeArguments: [T().gov], arguments: [tx.object(s.stakeId), tx.object(d.delegateId), tx.object(S.ou.totalId)] })], s.address);
    return tx;
  }, kp(s.secret)), s.i);
  const back = r.res.balanceChanges.find((b) => b.coinType === T().gov && b.owner?.AddressOwner === s.address);
  s.returned = back ? BigInt(back.amount) : 0n;
  s.unstaked = true;
  delta(`d${s.delegate}`, -s.staked, epochOf(r));
  delta('total', -s.staked, epochOf(r));
  save(false);
  return r;
}

// ---------------------------------------------------------------------------
// Age and invariants
// ---------------------------------------------------------------------------

async function age() {
  const target = S.lastChangeEpoch + MIN_STAKE_EPOCHS;
  for (;;) {
    const e = await currentEpoch();
    if (e >= target) break;
    log(`aging: epoch ${e}, waiting for ${target}`);
    await sleep(Math.min(30_000, EPOCH_MS / 2));
  }
}

async function invariants() {
  const live = S.stakers.filter((s) => s.stakeId && !s.unstaked);
  const stakeObjs = await multiFields(live.map((s) => s.stakeId));
  let mismatched = 0;
  const sums = new Map();
  for (const s of live) {
    const f = stakeObjs.get(s.stakeId);
    const bal = BigInt(f.balance);
    if (bal !== s.staked || f.delegate !== S.delegates[s.delegate].delegateId) mismatched++;
    sums.set(f.delegate, (sums.get(f.delegate) ?? 0n) + bal);
  }
  check('every Stake object matches the harness record', mismatched === 0, `${live.length} stakes, ${mismatched} mismatched`);
  const dObjs = await multiFields(S.delegates.map((d) => d.delegateId));
  let bad = 0;
  let maxHist = 0;
  for (const d of S.delegates) {
    const f = dObjs.get(d.delegateId);
    maxHist = Math.max(maxHist, f.history.length);
    if (BigInt(f.power) !== (sums.get(d.delegateId) ?? 0n)) bad++;
  }
  check('each Delegate.power equals the sum of stakes pointing at it', bad === 0, `${N_DELEGATES} delegates, ${bad} off`);
  const total = BigInt((await fields(S.ou.totalId)).power);
  const sumAll = [...sums.values()].reduce((a, b) => a + b, 0n);
  check('TotalStake.power equals the sum of all stakes in the scope', total === sumAll, `${total} vs ${sumAll}`);
  const total2 = BigInt((await fields(S.ou2.totalId)).power);
  check("OU 2's TotalStake holds only OU 2's stake", total2 === tok(5_000), `${total2}`);
  check('delegate histories stay within 19 checkpoints', maxHist <= MIN_STAKE_EPOCHS + MAX_VOTING_EPOCHS + 2, `max ${maxHist}`);

  // Snapshot rule. Leave two epochs of margin at the old end: with 10 s epochs
  // the chain can move on between reads.
  const now = await currentEpoch();
  const lo = Math.max(0, now - (MAX_VOTING_EPOCHS - 2));
  let compared = 0;
  const wrong = [];
  let sumOk = true;
  for (let s = now; s >= lo; s--) {
    const vals = await powerAt(S.delegates.map((d) => d.delegateId), S.ou.totalId, s);
    const tot = vals.pop();
    vals.forEach((v, i) => {
      compared++;
      const exp = expectedAt(`d${i}`, s);
      if (v !== exp) wrong.push(`d${i}@${s}: ${v} != ${exp}`);
    });
    compared++;
    const expT = expectedAt('total', s);
    if (tot !== expT) wrong.push(`total@${s}: ${tot} != ${expT}`);
    if (tot < vals.reduce((a, b) => a + b, 0n)) sumOk = false;
  }
  const span = `${Math.min(...S.deltas.map((d) => d.epoch))}..${S.lastChangeEpoch}`;
  check(
    'power_at / total_at follow the snapshot rule (lowest of the 3 prior epoch ends)',
    wrong.length === 0,
    `${compared} reads, snapshots ${lo}..${now}, stake changes in epochs ${span}${wrong.length ? `; ${wrong.slice(0, 5).join('; ')}` : ''}`,
  );
  check('total_at >= sum of power_at at every snapshot', sumOk);
}

// ---------------------------------------------------------------------------
// Proposals: vote burst, negatives, early pass
// ---------------------------------------------------------------------------

const submitTx = (d, type, payload) => () => {
  const tx = new Transaction();
  tx.moveCall({
    target: fw('staked_voting', 'submit_proposal'),
    typeArguments: [type, T().gov],
    arguments: [tx.object(S.ou.id), tx.object(d.delegateId), tx.object(d.capId), tx.object(S.ou.totalId), tx.pure.option('string', null), payload(tx), tx.object.clock()],
  });
  return tx;
};
const metaPayload = (cid) => (tx) => tx.moveCall({ target: fw('update_metadata', 'new'), arguments: [tx.pure.string(cid)] });
const frzPayload = (ms) => (tx) => tx.moveCall({ target: fw('update_freeze_config', 'new'), arguments: [tx.pure.u64(ms)] });
const voteTx = (propId, type, d, approve) => (tx = new Transaction()) => {
  tx.moveCall({
    target: fw('staked_voting', 'vote'),
    typeArguments: [type, T().gov],
    arguments: [tx.object(propId), tx.object(S.ou.id), tx.object(d.delegateId), tx.object(d.capId), tx.pure.bool(approve), tx.object.clock()],
  });
  return tx;
};
const weightOf = (r) => {
  const ev = r.res.events.find((e) => e.type.endsWith('::proposal::VoteCast'));
  return ev ? BigInt(ev.parsedJson.weight) : null;
};

/** Submit an UpdateFreezeConfig proposal (no early pass) and read its snapshot weights. */
async function submitTarget() {
  const d1 = S.delegates[1];
  const r = record('submit_proposal', await run(submitTx(d1, T().frz, frzPayload(3 * 86_400_000)), kp(d1.secret), { budget: 500_000_000n }));
  const id = createdOf(r.res, '::proposal::Proposal<')[0].objectId;
  const f = await fields(id);
  const snapshot = epochOf(r);
  const w = await powerAt(S.delegates.map((d) => d.delegateId), S.ou.totalId, snapshot);
  const total = w.pop();
  S.target = { id, snapshot, createdAtMs: Number(f.created_at_ms), total, weights: w, voted: [] };
  check('proposal records the total stake at its snapshot', BigInt(f.total_snapshot_weight) === total, `${f.total_snapshot_weight} vs ${total} at epoch ${snapshot}`);
}

async function proposals() {
  if (!S.target) await submitTarget();
  const P = S.target;

  // Stake added after the snapshot does not change the vote weight.
  if (!P.voted.includes(5)) {
    const s = S.stakers.find((x) => x.delegate === 5 && x.stakeId && !x.unstaked && x.group === 'spread');
    const r0 = await run(() => {
      const tx = new Transaction();
      tx.transferObjects([tx.moveCall({ target: '0x2::coin::mint', typeArguments: [T().gov], arguments: [tx.object(S.treasuryCapId), tx.pure.u64(tok(50_000))] })], s.address);
      return tx;
    }, deployerKp(), { budget: 500_000_000n });
    const coinId = createdOf(r0.res, `::coin::Coin<${T().gov}>`)[0].objectId;
    const d = S.delegates[5];
    const r = record('add_stake', await run(() => {
      const tx = new Transaction();
      tx.moveCall({ target: stk('add_stake'), typeArguments: [T().gov], arguments: [tx.object(s.stakeId), tx.object(d.delegateId), tx.object(S.ou.totalId), tx.object(coinId)] });
      return tx;
    }, kp(s.secret)), s.i);
    s.staked += tok(50_000);
    delta('d5', tok(50_000), epochOf(r));
    delta('total', tok(50_000), epochOf(r));
    const rv = record('vote', await run(voteTx(P.id, T().frz, d, true), kp(d.secret), { budget: 500_000_000n }));
    P.voted.push(5);
    const w = weightOf(rv);
    const live = BigInt((await fields(d.delegateId)).power);
    check('stake added after the snapshot does not change the vote weight', w === P.weights[5] && live > w, `vote weight ${w}, snapshot weight ${P.weights[5]}, live power ${live}`);
  }

  // Vote burst on one proposal: delegates 0-13 at once, 11 and 12 vote NO.
  const voters = S.delegates.slice(0, 14).map((d, i) => [d, i]).filter(([, i]) => !P.voted.includes(i));
  if (voters.length) {
    await timed('vote burst on one proposal', voters, voters.length, async ([d, i]) => {
      const r = record('vote', await run(voteTx(P.id, T().frz, d, !(i === 11 || i === 12)), kp(d.secret), { budget: 500_000_000n }));
      P.voted.push(i);
      save(false);
      return r;
    });
    const f = await fields(P.id);
    const expYes = P.weights.slice(0, 14).reduce((a, w, i) => a + (i === 11 || i === 12 ? 0n : w), 0n);
    const expNo = P.weights[11] + P.weights[12];
    check('vote burst: tally equals the sum of snapshot weights', BigInt(f.yes_weight) === expYes && BigInt(f.no_weight) === expNo, `yes ${f.yes_weight}/${expYes}, no ${f.no_weight}/${expNo}`);
    check('a type without early pass stays Active past quorum and threshold', f.status.variant === 'Active', f.status.variant);
  }

  // Negative checks.
  await negative('double vote', 'EAlreadyVoted', voteTx(P.id, T().frz, S.delegates[0], true), kp(S.delegates[0].secret));
  await negative('delegate below min_vote_power votes', 'EBelowMinVotePower', voteTx(P.id, T().frz, S.delegates[14], true), kp(S.delegates[14].secret));
  await negative("delegate from OU 2's scope votes on OU 1", 'EWrongScope', voteTx(P.id, T().frz, S.ou2Delegate, true), kp(S.delegates[0].secret));
  await negative('stake with a scope-2 delegate and the scope-1 total', 'EScopeMismatch', () => {
    const tx = new Transaction();
    const z = tx.moveCall({ target: '0x2::coin::zero', typeArguments: [T().gov] });
    tx.moveCall({ target: stk('stake'), typeArguments: [T().gov], arguments: [tx.object(S.ou2Delegate.delegateId), tx.object(S.ou.totalId), z] });
    return tx;
  }, kp(S.delegates[0].secret));
  await negative('submit below min_propose_bps', 'EBelowMinProposeShare', submitTx(S.delegates[13], T().meta, metaPayload('ipfs://below-share')), kp(S.delegates[13].secret));
  await negative('finalize before the deadline', 'EVotingNotEnded', () => {
    const tx = new Transaction();
    tx.moveCall({ target: fw('staked_voting', 'finalize'), typeArguments: [T().frz], arguments: [tx.object(P.id), tx.object(S.ou.id), tx.object.clock()] });
    return tx;
  }, kp(S.executor.secret));
  await negative('delete a winning proposal before its deadline', 'ENotExpired', () => {
    const tx = new Transaction();
    tx.moveCall({ target: fw('proposal', 'delete_expired_proposal'), typeArguments: [T().frz], arguments: [tx.object(P.id), tx.object.clock()] });
    return tx;
  }, kp(S.executor.secret));
  save();

  await earlyPass();
}

/** Delegate 0 submits a CharterUpdate (early pass); delegates vote by descending
 * weight; the deciding vote, ticket_from_vote_readonly and the handler share one PTB. */
async function earlyPass() {
  if (S.early?.done) return;
  const d0 = S.delegates[0];
  if (!S.early) {
    const r = record('submit_proposal', await run(submitTx(d0, T().meta, metaPayload('ipfs://early-pass')), kp(d0.secret), { budget: 500_000_000n }));
    const id = createdOf(r.res, '::proposal::Proposal<')[0].objectId;
    const snapshot = epochOf(r);
    const w = await powerAt(S.delegates.map((d) => d.delegateId), S.ou.totalId, snapshot);
    const total = w.pop();
    S.early = { id, snapshot, total, weights: w, voted: [] };
    save();
  }
  const E = S.early;
  const order = E.weights.slice(0, 13).map((w, i) => [w, i]).sort((a, b) => (b[0] > a[0] ? 1 : -1));
  let yes = E.voted.reduce((a, i) => a + E.weights[i], 0n);
  for (const [w, i] of order) {
    if (E.voted.includes(i)) continue;
    const d = S.delegates[i];
    const after = yes + w;
    const deciding = after * 10_000n >= 5_000n * E.total && after * 10_000n >= 1_000n * E.total && after >= MIN_QUORUM;
    if (!deciding) {
      record('vote', await run(voteTx(E.id, T().meta, d, true), kp(d.secret), { budget: 500_000_000n }));
      E.voted.push(i);
      yes = after;
      save();
      const st = (await fields(E.id)).status.variant;
      if (st !== 'Active') {
        check('early pass does not trigger before the bound', false, `status ${st} after ${E.voted.length} votes`);
        return;
      }
      continue;
    }
    const rr = record('early pass: vote + ticket_from_vote + execute (one PTB)', await run(() => {
      const tx = voteTx(E.id, T().meta, d, true)(new Transaction());
      const ticket = tx.moveCall({
        target: fw('staked_voting', 'ticket_from_vote_readonly'),
        typeArguments: [T().meta, T().gov],
        arguments: [tx.object(S.ou.id), tx.object(E.id), tx.object(d.delegateId), tx.object(d.capId), tx.object(S.ou.freezeId), tx.object.clock()],
      });
      tx.moveCall({ target: fw('admin_ops', 'execute_update_metadata'), arguments: [tx.object(S.ou.charterId), ticket] });
      return tx;
    }, kp(d.secret), { budget: 500_000_000n, allowFailure: true }));
    const passed = rr.res.events.some((e) => e.type.endsWith('::proposal::ProposalPassed'));
    const executed = rr.res.events.some((e) => e.type.endsWith('::proposal::ProposalExecuted'));
    const charter = JSON.stringify(await fields(S.ou.charterId));
    E.votes = E.voted.length + 1;
    E.done = true;
    check(
      'early pass: the deciding vote passes and executes in one PTB',
      rr.ok && passed && executed && charter.includes('ipfs://early-pass'),
      rr.ok ? `${E.votes} votes, YES ${after / DECIMALS} of ${E.total / DECIMALS} GOV (${Number((after * 10_000n) / E.total) / 100}%)` : rr.error,
    );
    return;
  }
  check('early pass: a deciding vote was found', false, 'all delegates voted without reaching the bound');
}

// ---------------------------------------------------------------------------
// Deadline path (opt-in): wait out the hour, reclaim, finalize, execute by executor
// ---------------------------------------------------------------------------

async function deadline() {
  const P = S.target;
  const due = P.createdAtMs + HOUR;
  if ((await clockMs()) > due + HOUR) {
    throw new Error('the target proposal\'s execution window has already closed (the localnet clock may have jumped after a machine sleep); rerun with --reset');
  }
  for (;;) {
    const now = await clockMs();
    if (now >= due + 5_000) break;
    log(`deadline: ${Math.round((due - now) / 60_000)} min left`);
    await sleep(Math.min(60_000, Math.max(5_000, due - now)));
  }
  if ((await clockMs()) > due + HOUR - 10 * 60_000) {
    throw new Error('the localnet clock jumped past most of the execution window (machine sleep?); rerun with --reset under caffeinate');
  }
  await negative('delete a winning proposal after its deadline, inside its window', 'ENotExpired', () => {
    const tx = new Transaction();
    tx.moveCall({ target: fw('proposal', 'delete_expired_proposal'), typeArguments: [T().frz], arguments: [tx.object(P.id), tx.object.clock()] });
    return tx;
  }, kp(S.executor.secret));

  const ev = await client.queryEvents({ query: { MoveEventType: `${S.pkg.framework}::proposal::VoteReceiptReclaimed` }, limit: 100 });
  const already = new Set(ev.data.filter((e) => e.parsedJson.proposal_id === P.id).map((e) => e.parsedJson.delegate_id));
  const reclaimers = P.voted.slice(0, P.voted.length - 3).map((i) => S.delegates[i]);
  for (const d of reclaimers) {
    if (already.has(d.delegateId)) continue;
    record('reclaim_receipt', await run(() => {
      const tx = new Transaction();
      tx.moveCall({ target: fw('staked_voting', 'reclaim_receipt'), typeArguments: [T().frz], arguments: [tx.object(P.id), tx.object(d.capId), tx.object.clock()] });
      return tx;
    }, kp(d.secret), { budget: 200_000_000n }));
  }
  check('receipts reclaimed after the deadline', true, `${reclaimers.length} reclaimed, 3 left to be orphaned at execution`);

  await negative('non-executor executes', 'ENotEligible', () => {
    const tx = new Transaction();
    tx.moveCall({ target: fw('staked_voting', 'finalize'), typeArguments: [T().frz], arguments: [tx.object(P.id), tx.object(S.ou.id), tx.object.clock()] });
    const t = tx.moveCall({ target: fw('staked_voting', 'ticket_from_vote_by_executor_readonly'), typeArguments: [T().frz], arguments: [tx.object(S.ou.id), tx.object(P.id), tx.object(S.ou.freezeId), tx.object.clock()] });
    tx.moveCall({ target: fw('freeze_ops', 'execute_update_freeze_config'), arguments: [tx.object(S.ou.freezeId), t] });
    return tx;
  }, kp(S.delegates[2].secret));

  const signer = kp(S.executor.secret);
  record('finalize', await run(() => {
    const tx = new Transaction();
    tx.moveCall({ target: fw('staked_voting', 'finalize'), typeArguments: [T().frz], arguments: [tx.object(P.id), tx.object(S.ou.id), tx.object.clock()] });
    return tx;
  }, signer, { budget: 200_000_000n }));
  const f = await fields(P.id);
  check('finalize marks the proposal Passed with passed_at = the deadline', f.status.variant === 'Passed' && Number(f.passed_at_ms) === due, `status ${f.status.variant}, passed_at ${f.passed_at_ms}, deadline ${due}`);
  const re = record('ticket_from_vote_by_executor + execute', await run(() => {
    const tx = new Transaction();
    const t = tx.moveCall({ target: fw('staked_voting', 'ticket_from_vote_by_executor_readonly'), typeArguments: [T().frz], arguments: [tx.object(S.ou.id), tx.object(P.id), tx.object(S.ou.freezeId), tx.object.clock()] });
    tx.moveCall({ target: fw('freeze_ops', 'execute_update_freeze_config'), arguments: [tx.object(S.ou.freezeId), t] });
    return tx;
  }, signer, { budget: 500_000_000n }));
  const frz = await fields(S.ou.freezeId);
  check('designated executor executes the passed proposal', re.ok && Number(frz.max_freeze_duration_ms) === 3 * 86_400_000, `max_freeze_duration_ms ${frz.max_freeze_duration_ms}`);
}

// ---------------------------------------------------------------------------
// Teardown
// ---------------------------------------------------------------------------

async function teardown() {
  // A stake whose unstake landed but was not saved: its object is gone.
  const live = S.stakers.filter((s) => s.stakeId && !s.unstaked);
  const objs = await multiFields(live.map((s) => s.stakeId));
  for (const s of live.filter((x) => !objs.has(x.stakeId))) {
    const { data } = await client.queryTransactionBlocks({ filter: { FromAddress: s.address }, options: { showBalanceChanges: true }, limit: 5, order: 'descending' });
    const back = data.flatMap((t) => t.balanceChanges ?? []).find((b) => b.coinType === T().gov && BigInt(b.amount) > 0n);
    s.returned = back ? BigInt(back.amount) : 0n;
    s.unstaked = true;
    S.notes.push(`Reconciled the unstake of staker ${s.i} from the chain.`);
  }
  await timed('unstake (everyone)', S.stakers.filter((s) => s.stakeId && !s.unstaked), CONC, (s) => unstakeOne(s));
  if (!S.ou2Unstaked) {
    record('unstake', await run(() => {
      const tx = new Transaction();
      tx.transferObjects([tx.moveCall({ target: stk('unstake'), typeArguments: [T().gov], arguments: [tx.object(S.ou2StakeId), tx.object(S.ou2Delegate.delegateId), tx.object(S.ou2.totalId)] })], S.deployerAddress);
      return tx;
    }, deployerKp()));
    S.ou2Unstaked = true;
  }
  const everyone = S.stakers.filter((s) => s.stakeId);
  const wrong = everyone.filter((s) => s.returned !== s.staked);
  check('every staker got back exactly what they staked', wrong.length === 0, `${everyone.length} stakers, ${wrong.length} wrong`);
  const dObjs = await multiFields(S.delegates.map((d) => d.delegateId));
  const nonzero = S.delegates.filter((d) => BigInt(dObjs.get(d.delegateId).power) !== 0n).length;
  const t1 = BigInt((await fields(S.ou.totalId)).power);
  const t2 = BigInt((await fields(S.ou2.totalId)).power);
  check('all delegate powers and both totals return to zero', nonzero === 0 && t1 === 0n && t2 === 0n, `${nonzero} nonzero delegates, totals ${t1} / ${t2}`);
}

// ---------------------------------------------------------------------------

const PHASES = [
  ['publish', publish], ['create OUs', createOus], ['fund', fundAll], ['mint', mintAll], ['register delegates', registerDelegates],
  ['stake', stakeAll], ['mixed operations', mixedOps], ['age', age], ['invariants', invariants], ['proposals', proposals],
  ...(MODE === 'deadline' ? [['deadline', deadline]] : []),
  ['teardown', teardown],
];

async function main() {
  const t0 = Date.now();
  await ensureLocalnet();
  const chainId = await client.getChainIdentifier();
  if (S.chainId && S.chainId !== chainId) {
    log('new localnet: starting over');
    S = fresh();
    rmSync(txLog, { force: true });
  }
  if (S.mode && S.mode !== MODE) throw new Error(`state is from a ${S.mode} run; rerun with ${S.mode === 'deadline' ? '--deadline' : 'no --deadline'} or --reset`);
  S.mode = MODE;
  S.epochMs = EPOCH_MS;
  for (const [name, fn] of PHASES) {
    if (S.done.includes(name)) continue;
    const p0 = Date.now();
    log(`=== ${name}`);
    await fn();
    S.done.push(name);
    S.phaseMs = { ...(S.phaseMs ?? {}), [name]: (S.phaseMs?.[name] ?? 0) + Date.now() - p0 };
    save();
  }
  S.finished = new Date().toISOString();
  S.runMs = (S.runMs ?? 0) + (Date.now() - t0);
  save();
  writeSummary(S, { resultsDir, txLog, nDelegates: N_DELEGATES, nStakers: N_STAKERS, conc: CONC, burst: N_BURST });
  log(`done in ${((Date.now() - t0) / 1000).toFixed(0)} s; summary in results/summary.md`);
}

main().catch((e) => {
  save();
  console.error(e);
  process.exit(1);
});
