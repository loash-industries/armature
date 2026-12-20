#!/usr/bin/env python3
"""Dispatch release.yml's execute for release proposals that passed and that no
run has picked up (docs/releases.md, "How a Release Happens").

The releases page dispatches execute when the vote that passes a proposal is
cast there. This covers the rest: a vote cast anywhere else, and envs whose
release team no releases page lists. On 2026-12-20 the live armature_staking
upgrade passed and sat unexecuted for that reason. release-execute-passed.yml
runs this every 15 minutes.

For each env in deployments/, it lists the ProposeUpgrade proposals signer-api's
release seat created on the env's framework (ProposalCreated events from that
sender), keeps those on one of the env's custody OUs, and asks signer-api for
each one's status. A proposal that is Passed, that signer-api submitted and that
can execute now, and whose expiry hasn't passed, gets one execute dispatch, unless a release run already names it
(release.yml's run-name carries the proposal ID). A failed execute run still
names it, so a failure is left for a person rather than retried.

    RELEASE_SIGNER=0x… python3 scripts/execute_passed_releases.py

Environment: RELEASE_SIGNER (required), SIGNER_API_URL, GH_REPO and GH_TOKEN
(for gh), DRY_RUN=1 to list without dispatching.
"""

import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GRAPHQL = {
    "testnet": "https://graphql.testnet.sui.io/graphql",
    "mainnet": "https://graphql.mainnet.sui.io/graphql",
}
# A proposal expires seven days after it's created, so older events can't name
# one that still needs executing. Runs are listed over the same span.
LOOKBACK_DAYS = 8
EVENTS = 50
# Cloudflare in front of signer-api refuses Python's default User-Agent (403).
USER_AGENT = "armature-execute-passed-releases"

CREATED_QUERY = """query($type: String!, $sender: SuiAddress!, $last: Int!) {
  events(last: $last, filter: { type: $type, sender: $sender }) {
    nodes { contents { json } }
  }
}"""


def norm(addr):
    """A Sui address, lowercase and padded to 64 hex digits."""
    a = addr.lower()
    if a.startswith("0x"):
        a = a[2:]
    return "0x" + a.rjust(64, "0")


def load_envs(deployments_dir):
    """Each env's network, framework original ID and custody OUs."""
    envs = []
    for path in sorted(Path(deployments_dir).glob("*.json")):
        d = json.loads(path.read_text())
        packages = d.get("packages") or {}
        framework = (packages.get("armature_framework") or {}).get("originalId")
        ous = {
            norm(p["custody"]["ou"])
            for p in packages.values()
            if isinstance(p, dict) and (p.get("custody") or {}).get("ou")
        }
        if not framework or not ous:
            continue
        envs.append(
            {
                "env": path.stem,
                "network": d.get("network", "testnet"),
                "framework": norm(framework),
                "ous": ous,
            }
        )
    return envs


def upgrade_proposals(events, ous):
    """Proposal IDs of ProposeUpgrade proposals on the given OUs."""
    out = []
    for e in events:
        j = e or {}
        if j.get("type_key") != "ProposeUpgrade":
            continue
        if norm(str(j.get("ou_id", "0x0"))) not in ous:
            continue
        out.append(norm(str(j["proposal_id"])))
    return out


def due(status, now_ms):
    """Whether signer-api's status says the proposal can execute now."""
    if not status or status.get("status") != "Passed":
        return False
    if not status.get("proposedBySigner"):
        return False
    at = status.get("executableAtMs")
    if at is None or at > now_ms:
        return False
    # Past its expiry a passed proposal is most likely superseded (ptu's
    # armature_framework proposal of 2026-12-11 was). Leave it to a person.
    exp = status.get("expiresAtMs")
    return exp is None or now_ms < exp


def picked_up(proposal_id, run_titles):
    """Whether a release run's name carries this proposal ID, in any form."""
    pid = norm(proposal_id)
    return any(
        norm(m) == pid
        for t in run_titles
        for m in re.findall(r"0x[0-9a-fA-F]{1,64}", t)
    )


def plan(envs, created, statuses, run_titles, now_ms):
    """The (env, proposal ID) pairs to dispatch execute for.

    created maps env name to the ProposalCreated event JSONs from the seat,
    statuses maps proposal ID to signer-api's status (None once executed or
    expired). The env dispatched is the one signer-api reports: two envs can
    share one release team.
    """
    out, seen = [], set()
    for e in envs:
        for pid in upgrade_proposals(created.get(e["env"], []), e["ous"]):
            if pid in seen:
                continue
            seen.add(pid)
            s = statuses.get(pid)
            if not due(s, now_ms) or picked_up(pid, run_titles):
                continue
            out.append((s["env"], pid))
    return out


# === I/O ===


def post_json(url, body):
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode(),
        headers={"content-type": "application/json", "user-agent": USER_AGENT},
    )
    with urllib.request.urlopen(req, timeout=30) as res:
        return json.load(res)


def created_events(network, framework, signer):
    url = GRAPHQL[network]
    r = post_json(
        url,
        {
            "query": CREATED_QUERY,
            "variables": {
                "type": f"{framework}::proposal::ProposalCreated",
                "sender": signer,
                "last": EVENTS,
            },
        },
    )
    if r.get("errors"):
        raise RuntimeError(f"{url}: {r['errors']}")
    return [n["contents"]["json"] for n in r["data"]["events"]["nodes"]]


def signer_status(api, proposal_id):
    req = urllib.request.Request(
        f"{api}/v1/armature/releases/{proposal_id}", headers={"user-agent": USER_AGENT}
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as res:
            return json.load(res)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise


def release_run_titles():
    since = (datetime.now(timezone.utc) - timedelta(days=LOOKBACK_DAYS)).strftime("%Y-%m-%d")
    out = subprocess.run(
        [
            "gh", "api", "--paginate",
            f"repos/{{owner}}/{{repo}}/actions/workflows/release.yml/runs?per_page=100&created=%3E%3D{since}",
            "--jq", ".workflow_runs[].display_title",
        ],
        check=True, capture_output=True, text=True,
    ).stdout
    return [t for t in out.splitlines() if t]


def dispatch(env, proposal_id):
    subprocess.run(
        [
            "gh", "workflow", "run", "release.yml", "--ref", "main",
            "-f", f"env={env}", "-f", "action=execute", "-f", f"proposal_id={proposal_id}",
        ],
        check=True,
    )


def main():
    signer = os.environ.get("RELEASE_SIGNER")
    if not signer:
        sys.exit("RELEASE_SIGNER is not set")
    signer = norm(signer)
    api = os.environ.get("SIGNER_API_URL", "https://signer-api.trinary.exchange").rstrip("/")
    dry = bool(os.environ.get("DRY_RUN"))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")

    envs = load_envs(ROOT / "deployments")
    created, statuses = {}, {}
    for e in envs:
        created[e["env"]] = created_events(e["network"], e["framework"], signer)
        for pid in upgrade_proposals(created[e["env"]], e["ous"]):
            if pid not in statuses:
                statuses[pid] = signer_status(api, pid)
    todo = plan(envs, created, statuses, release_run_titles(), int(time.time() * 1000))

    lines = ["### Passed releases"]
    for env, pid in todo:
        lines.append(f"- `{pid}` on {env}: " + ("would dispatch execute" if dry else "execute dispatched"))
        if not dry:
            dispatch(env, pid)
    if not todo:
        lines.append("Nothing waiting: every passed release proposal has a run.")
    print("\n".join(lines))
    if summary:
        with open(summary, "a") as f:
            f.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    main()
