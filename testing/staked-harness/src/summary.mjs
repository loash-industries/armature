// Render results/summary.md from the harness state and the raw per-tx log.
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const pct = (xs, p) => {
  if (!xs.length) return 0;
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor(s.length * p))];
};
const sum = (xs) => xs.reduce((a, b) => a + b, 0);
/** MIST → SUI with 4 decimals; gas here ranges from ~0.001 to a few SUI. */
const sui = (mist) => (mist / 1e9).toFixed(4);
const secs = (ms) => (ms >= 120_000 ? `${(ms / 60_000).toFixed(1)} min` : `${(ms / 1000).toFixed(0)} s`);
const esc = (s) => String(s).replaceAll('|', '\\|');

// Display order; anything else is appended.
const OP_ORDER = [
  'fund (100 recipients/PTB)', 'mint (100 recipients/PTB)', 'create_ou + init_scope', 'register_delegate',
  'stake', 'add_stake', 'redelegate', 'unstake', 'submit_proposal', 'vote',
  'early pass: vote + ticket_from_vote + execute (one PTB)', 'reclaim_receipt', 'finalize',
  'ticket_from_vote_by_executor + execute', 'delete_expired_proposal',
];

export function writeSummary(S, { resultsDir, txLog, nDelegates, nStakers, conc, burst }) {
  const rows = existsSync(txLog) ? readFileSync(txLog, 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l)) : [];
  const ok = rows.filter((r) => r.ok);
  const L = [];
  const checks = [...S.checks, ...S.negatives.map((n) => ({ pass: n.pass }))];
  const passed = checks.filter((c) => c.pass).length;

  L.push('# Staked governance localnet harness: results', '');
  L.push(
    `${S.mode === 'deadline' ? 'Deadline' : 'Fast'} run, ${S.started} → ${S.finished}: **${secs(S.runMs)} end to end** (localnet start and publish included). ` +
      `${nDelegates} delegates, ${nStakers} stakers, concurrency ${conc}, burst ${burst}, ${S.epochMs / 1000} s epochs. ` +
      `**${passed}/${checks.length} checks passed.** ${ok.length} successful transactions.`,
    '',
  );
  L.push(
    `Packages: armature_staking \`${S.pkg.staking}\`, armature_framework \`${S.pkg.framework}\` (the harness branch, which adds \`ou::create_configured\`), gov_coin \`${S.pkg.gov}\`. ` +
      `Staked OU \`${S.ou.id}\`: min_quorum 100,000 GOV, min_vote_power 1,000 GOV, min_propose_bps 200 (2%), one designated executor; CharterUpdate overridden to early pass, no delay, 1-hour expiry; UpdateFreezeConfig to no early pass, no delay, 1-hour expiry. Second staked OU on the same coin \`${S.ou2.id}\`.`,
    '',
  );
  if (S.notes?.length) {
    L.push('Notes:', '');
    for (const n of S.notes) L.push(`- ${n}`);
    L.push('');
  }

  L.push('## Phases', '', '| Phase | Wall time |', '| --- | --- |');
  for (const [k, v] of Object.entries(S.phaseMs ?? {})) L.push(`| ${k} | ${secs(v)} |`);
  L.push('');

  L.push('## Checks', '', '| Check | Result | Detail |', '| --- | --- | --- |');
  for (const c of S.checks) L.push(`| ${esc(c.name)} | ${c.pass ? 'pass' : '**FAIL**'} | ${esc(c.detail)} |`);
  L.push('');
  L.push('## Negative checks', '', '| Attempt | Expected | Aborted with | Result |', '| --- | --- | --- | --- |');
  for (const n of S.negatives) L.push(`| ${esc(n.name)} | ${n.expected ?? 'any abort'} | ${esc(n.got).slice(0, 160)} | ${n.pass ? 'pass' : '**FAIL**'} |`);
  L.push('');

  L.push('## Throughput and contention', '');
  L.push(
    "Every stake, top-up and unstake writes the OU's `TotalStake`; the burst also writes one `Delegate`; the vote burst writes one `Proposal`. Latency is submit to effects per transaction, retries included.",
    '',
  );
  L.push('| Batch | Txs | Concurrency | Wall | Tx/s | p50 | p95 | Max | Retries | Failures |', '| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |');
  for (const [k, t] of Object.entries(S.timings)) {
    L.push(`| ${k} | ${t.txs} | ${t.concurrency} | ${(t.wallMs / 1000).toFixed(1)} s | ${t.tps} | ${t.p50ms} ms | ${t.p95ms} ms | ${t.maxMs} ms | ${t.retries} | ${t.failures} |`);
  }
  L.push('');

  // Gas per operation.
  L.push('## Gas per operation', '');
  L.push(
    'From `effects.gasUsed`, in SUI at localnet\'s reference gas price. **Net** = computation + storage − rebate: what the sender is out after the transaction. **Non-refundable** is `nonRefundableStorageFee`: the part of the storage rebate the network keeps when objects are rewritten or deleted (about 1% of their storage cost); nobody ever gets it back. A negative net means the transaction freed more storage than it used.',
    '',
  );
  L.push(
    '| Operation | n | Computation p50 | Storage p50 | Rebate p50 | Non-refundable p50 | Net p50 | Net p95 | Net total | Non-refundable total |',
    '| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |',
  );
  const ops = [...new Set(ok.map((r) => r.op))].filter((o) => !o.startsWith('negative'));
  ops.sort((a, b) => (OP_ORDER.indexOf(a) + 1 || 99) - (OP_ORDER.indexOf(b) + 1 || 99));
  for (const op of ops) {
    const rs = ok.filter((r) => r.op === op);
    const c = (k) => rs.map((r) => r[k]);
    L.push(
      `| ${op} | ${rs.length} | ${sui(pct(c('computation'), 0.5))} | ${sui(pct(c('storage'), 0.5))} | ${sui(pct(c('rebate'), 0.5))} | ${sui(pct(c('nonRefundable'), 0.5))} | ${sui(pct(c('net'), 0.5))} | ${sui(pct(c('net'), 0.95))} | ${sui(sum(c('net')))} | ${sui(sum(c('nonRefundable')))} |`,
    );
  }
  for (const p of S.publishGas ?? []) L.push(`| publish ${p.what} | 1 | ${sui(p.computation)} | ${sui(p.storage)} | ${sui(p.rebate)} | ${sui(p.nonRefundable)} | ${sui(p.net)} | ${sui(p.net)} | ${sui(p.net)} | ${sui(p.nonRefundable)} |`);
  const neg = rows.filter((r) => r.op.startsWith('negative'));
  if (neg.length) {
    L.push('');
    L.push(`Failed (negative-check) transactions pay computation only: ${neg.length} of them, ${sui(sum(neg.map((r) => r.net)))} SUI in total.`);
  }
  L.push('');

  // Per-staker lifetime.
  const by = new Map();
  for (const r of ok.filter((x) => x.who !== null && x.who !== undefined)) {
    if (!by.has(r.who)) by.set(r.who, []);
    by.get(r.who).push(r);
  }
  const lifetimes = [...by.entries()].filter(([, rs]) => rs.some((r) => r.op === 'stake') && rs.some((r) => r.op === 'unstake'));
  const lt = (f) => lifetimes.map(([, rs]) => f(rs));
  const kinds = (rs) => rs.map((r) => r.op).filter((o) => o !== 'stake' && o !== 'unstake');
  L.push('## Per-staker lifetime cost (stake through unstake)', '');
  L.push(
    `Each staker's own transactions summed: stake, any add_stake or redelegate, and unstake. ${lifetimes.length} stakers completed the full cycle. The \`Stake\` object's storage is refunded on unstake (less the non-refundable fee), so **net** is what holding a stake cost them for good. It does not include their share of the gas-funding transfer (${sui(sum(ok.filter((r) => r.op.startsWith('fund')).map((r) => r.net)) / Math.max(1, nStakers + nDelegates + 1))} SUI per address, paid by the deployer).`,
    '',
  );
  L.push('| Staker path | Stakers | Computation p50 | Storage p50 | Rebate p50 | Non-refundable p50 | Net p50 | Net p95 | Net max |', '| --- | --- | --- | --- | --- | --- | --- | --- | --- |');
  const groups = new Map();
  for (const [who, rs] of lifetimes) {
    const k = ['stake', ...kinds(rs), 'unstake'].join(' → ');
    if (!groups.has(k)) groups.set(k, []);
    groups.get(k).push(rs);
  }
  const line = (label, list) => {
    const tot = (rs, k) => sum(rs.map((r) => r[k]));
    const c = (k) => list.map((rs) => tot(rs, k));
    L.push(`| ${label} | ${list.length} | ${sui(pct(c('computation'), 0.5))} | ${sui(pct(c('storage'), 0.5))} | ${sui(pct(c('rebate'), 0.5))} | ${sui(pct(c('nonRefundable'), 0.5))} | ${sui(pct(c('net'), 0.5))} | ${sui(pct(c('net'), 0.95))} | ${sui(Math.max(...c('net')))} |`);
  };
  for (const [k, list] of groups) line(k, list);
  line('**all stakers**', lifetimes.map(([, rs]) => rs));
  void lt;
  L.push('');
  L.push('Raw per-transaction rows (op, staker index, digest, epoch, latency, retries, all four gas fields and net) are in `.work/txlog.jsonl`, which is not committed.', '');
  writeFileSync(join(resultsDir, 'summary.md'), L.join('\n'));
}
