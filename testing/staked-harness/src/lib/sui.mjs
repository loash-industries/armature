// Localnet plumbing for the staked-governance harness: RPC client, CLI
// test-publish into an ephemeral pubfile, faucet, a retrying executor that
// records gas and latency, and Move abort parsing. Adapted from
// testing/gas-harness/src/lib/sui.mjs.
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { SuiJsonRpcClient } from '@mysten/sui/jsonRpc';
import { requestSuiFromFaucetV2 } from '@mysten/sui/faucet';
import { Ed25519Keypair } from '@mysten/sui/keypairs/ed25519';
import { Transaction } from '@mysten/sui/transactions';

export const RPC_URL = process.env.SUI_RPC_URL ?? 'http://127.0.0.1:9000';
export const FAUCET_URL = process.env.SUI_FAUCET_URL ?? 'http://127.0.0.1:9123';
export const BUILD_ENV = 'testnet_stillness';
export const PUBLISH_BUDGET = 5_000_000_000n;

export const client = new SuiJsonRpcClient({ url: RPC_URL, network: 'localnet' });
export const RESPONSE_OPTIONS = { showEffects: true, showEvents: true, showObjectChanges: true, showBalanceChanges: true };

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export async function fund(address, times = 1) {
  for (let i = 0; i < times; i++) await requestSuiFromFaucetV2({ host: FAUCET_URL, recipient: address });
}

/** A private `sui` client config + keystore under `dir`, so ~/.sui is never touched. */
export function ensureCliConfig(dir) {
  const cfg = join(dir, 'client.yaml');
  if (existsSync(cfg)) return cfg;
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, 'sui.keystore'), '[]');
  writeFileSync(
    cfg,
    `---\nkeystore:\n  File: ${join(dir, 'sui.keystore')}\nenvs:\n  - alias: localnet\n    rpc: "${RPC_URL}"\n    ws: ~\nactive_env: localnet\nactive_address: ~\n`,
  );
  execFileSync('sui', ['client', '--client.config', cfg, 'new-address', 'ed25519', 'deployer', '--json'], { stdio: 'ignore' });
  return cfg;
}

/** The CLI deployer's keypair, read from the private keystore (flag byte + 32-byte secret). */
export function cliKeypair(dir) {
  const [entry] = JSON.parse(readFileSync(join(dir, 'sui.keystore'), 'utf8'));
  return Ed25519Keypair.fromSecretKey(Buffer.from(entry, 'base64').subarray(1));
}

/** `sui client test-publish` with an ephemeral pubfile; returns { packageId, response }. */
export function testPublish({ dir, cliConfig, pubfile }) {
  let out;
  try {
    out = execFileSync(
      'sui',
      [
        'client', '--client.config', cliConfig, 'test-publish',
        '--build-env', BUILD_ENV, '--pubfile-path', pubfile,
        '--gas-budget', String(PUBLISH_BUDGET), '--json',
      ],
      { cwd: dir, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], maxBuffer: 256 * 1024 * 1024 },
    );
  } catch (e) {
    throw new Error(`test-publish failed in ${dir}:\n${e.stdout ?? ''}\n${e.stderr ?? ''}`);
  }
  const start = out.search(/^\{/m);
  if (start < 0) throw new Error(`test-publish produced no JSON in ${dir}:\n${out}`);
  const res = JSON.parse(out.slice(start));
  if (res.effects?.status?.status !== 'success') {
    throw new Error(`publish of ${dir} failed: ${JSON.stringify(res.effects?.status)}`);
  }
  const packageId = res.objectChanges.find((c) => c.type === 'published').packageId;
  return { packageId, response: res };
}

export function gasOf(effects) {
  const g = effects.gasUsed;
  const n = (k) => Number(g[k]);
  return {
    computation: n('computationCost'),
    storage: n('storageCost'),
    rebate: n('storageRebate'),
    nonRefundable: n('nonRefundableStorageFee'),
    net: n('computationCost') + n('storageCost') - n('storageRebate'),
  };
}

const RETRYABLE_STATUS = /congestion|Cancelled|cancelled/;

/**
 * Build with `build()` (called again on every retry so gas and object versions
 * are re-resolved), sign, execute and wait. Retries RPC errors and
 * congestion cancellations up to 6 times. Returns
 * { res, ok, error, ms, retries }. Throws on a Move failure unless
 * `allowFailure`.
 */
export async function run(build, signer, { budget = 100_000_000n, allowFailure = false } = {}) {
  let retries = 0;
  const t0 = performance.now();
  for (;;) {
    let res;
    let digest = null;
    try {
      const tx = build();
      tx.setSenderIfNotSet(signer.toSuiAddress());
      tx.setGasBudgetIfNotSet(budget);
      const bytes = await tx.build({ client });
      digest = await tx.getDigest({ client });
      const { signature } = await signer.signTransaction(bytes);
      res = await client.executeTransactionBlock({ transactionBlock: bytes, signature, options: RESPONSE_OPTIONS });
      await client.waitForTransaction({ digest: res.digest });
    } catch (e) {
      // The transaction may have landed even though the call threw (an RPC
      // timeout, or the machine slept mid-call). Re-sending it would run a
      // non-idempotent call twice, so look the digest up first.
      if (digest) {
        try {
          res = await client.waitForTransaction({ digest, options: RESPONSE_OPTIONS, timeout: 30_000 });
        } catch {
          res = null;
        }
      }
      if (!res) {
        if (retries++ < 6) {
          await sleep(250 * retries);
          continue;
        }
        throw e;
      }
    }
    const status = res.effects?.status;
    if (status?.status !== 'success' && RETRYABLE_STATUS.test(status?.error ?? '') && retries++ < 6) {
      await sleep(250 * retries);
      continue;
    }
    const ms = performance.now() - t0;
    const ok = status?.status === 'success';
    if (!ok && !allowFailure) throw new Error(`tx ${res.digest} failed: ${status?.error}`);
    return { res, ok, error: ok ? null : status?.error, ms, retries };
  }
}

/** "staked_voting::assert_delegate abort 8" from a MoveAbort error string. */
export function parseAbort(error) {
  const m = /name: Identifier\("(\w+)"\) \}, function: \d+, instruction: \d+, function_name: Some\("(\w+)"\) \}, (\d+)\)/.exec(
    error ?? '',
  );
  if (!m) return { module: null, fn: null, code: null, raw: error };
  return { module: m[1], fn: m[2], code: Number(m[3]), raw: error };
}

/** Map of module -> code -> constant name, parsed from Move sources. */
export function abortNames(files) {
  const map = {};
  for (const f of files) {
    const src = readFileSync(f, 'utf8');
    const mod = /^module \w+::(\w+);/m.exec(src)?.[1];
    if (!mod) continue;
    map[mod] ??= {};
    for (const m of src.matchAll(/^const (E\w+): u64 = (\d+);/gm)) map[mod][Number(m[2])] = m[1];
  }
  return map;
}

export async function pool(items, n, fn) {
  const out = new Array(items.length);
  let next = 0;
  await Promise.all(
    Array.from({ length: Math.min(n, items.length) }, async () => {
      while (next < items.length) {
        const i = next++;
        out[i] = await fn(items[i], i);
      }
    }),
  );
  return out;
}

export async function currentEpoch() {
  return Number((await client.getLatestSuiSystemState()).epoch);
}

export async function clockMs() {
  const o = await client.getObject({ id: '0x6', options: { showContent: true } });
  return Number(o.data.content.fields.timestamp_ms);
}

export async function fields(id) {
  const o = await client.getObject({ id, options: { showContent: true } });
  return o.data?.content?.fields ?? null;
}

export async function multiFields(ids) {
  const out = new Map();
  for (let i = 0; i < ids.length; i += 50) {
    const res = await client.multiGetObjects({ ids: ids.slice(i, i + 50), options: { showContent: true } });
    for (const o of res) if (o.data) out.set(o.data.objectId, o.data.content.fields);
  }
  return out;
}

export function createdOf(res, suffix) {
  return (res.objectChanges ?? []).filter((c) => c.type === 'created' && c.objectType.includes(suffix));
}

export { Transaction, Ed25519Keypair };
