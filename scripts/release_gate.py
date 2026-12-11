#!/usr/bin/env python3
"""Release gate and records for release.yml (ARMATURE-55, ADR 0001).

Subcommands:

  graph                         Print each package's local dependencies.
  source-hash PKG [--rev REV]   Print the package's source hash at REV (default HEAD).
  check --env E --package P     The source-equals-chain gate. Fails unless every local
                                dependency of P, direct or transitive, has the source it
                                was last released with in deployments/E.json, and P itself
                                needs a release: its source changed, or a dependency has a
                                newer recorded version than P links (--allow-unchanged
                                skips that). Lists dependents that will lag.
  plan --env E --package P [--include-deps] [--include-dependents]
                                A release train: P, optionally its dependencies and its
                                dependents, in dependency order, each marked released or
                                pending. The next step is the first pending one. The
                                records are the train's state, so re-running after a
                                records PR merges, or after a proposal expires, resumes it.
  record --env E --package P ...
                                After an executed upgrade: write the new version into
                                deployments/E.json (moving the previous one into history)
                                and into packages/P/Published.toml.

A package needs a release when its source hash differs from its record, or when a
dependency's recorded version is newer than the one recorded in its `linked` map (the
dependency versions its current release links). The source hash covers what reaches the bytecode: the git tree of packages/P/sources and
the blob of packages/P/Move.toml. Published.toml, Move.lock and tests/ are left out, so a
records PR does not change it. See docs/adr/0001-release-trains.md.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tomllib
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKAGES = ROOT / "packages"
DEPLOYMENTS = ROOT / "deployments"


class GateError(Exception):
    pass


def git(*args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=ROOT, check=True, capture_output=True, text=True
    ).stdout.strip()


def package_dirs() -> dict[str, Path]:
    """Move package name -> directory, for every package under packages/."""
    out = {}
    for d in sorted(PACKAGES.iterdir()):
        manifest = d / "Move.toml"
        if manifest.is_file():
            name = tomllib.loads(manifest.read_text())["package"]["name"]
            out[name] = d
    return out


def dir_names() -> dict[str, str]:
    """Directory name -> Move package name. Deployment records key by directory."""
    return {d.name: name for name, d in package_dirs().items()}


def local_deps(pkg_dir: Path) -> list[str]:
    """Directory names of the package's local dependencies."""
    manifest = tomllib.loads((pkg_dir / "Move.toml").read_text())
    deps = []
    for spec in manifest.get("dependencies", {}).values():
        if isinstance(spec, dict) and "local" in spec:
            deps.append((pkg_dir / spec["local"]).resolve().name)
    return sorted(deps)


def graph() -> dict[str, list[str]]:
    """Directory name -> directory names of its local dependencies."""
    return {d.name: local_deps(d) for d in package_dirs().values()}


def closure(g: dict[str, list[str]], pkg: str) -> list[str]:
    """Every transitive local dependency of pkg, dependencies first."""
    order: list[str] = []
    seen: set[str] = set()

    def visit(p: str, stack: tuple[str, ...]) -> None:
        if p in stack:
            raise GateError(f"dependency cycle: {' -> '.join(stack + (p,))}")
        if p in seen:
            return
        for d in g.get(p, []):
            visit(d, stack + (p,))
        seen.add(p)
        order.append(p)

    visit(pkg, ())
    return [p for p in order if p != pkg]


def dependents(g: dict[str, list[str]], pkg: str) -> list[str]:
    """Every package that depends on pkg, directly or transitively."""
    return sorted(p for p in g if p != pkg and pkg in closure(g, p))


def source_hash(pkg: str, rev: str = "HEAD") -> str:
    tree = git("rev-parse", f"{rev}:packages/{pkg}/sources")
    manifest = git("rev-parse", f"{rev}:packages/{pkg}/Move.toml")
    return hashlib.sha256(f"sources {tree}\nmanifest {manifest}\n".encode()).hexdigest()


def load_deployments(env: str) -> dict:
    path = DEPLOYMENTS / f"{env}.json"
    if not path.is_file():
        raise GateError(f"no deployments/{env}.json: nothing is recorded for env {env}")
    return json.loads(path.read_text())


def stale_links(records: dict, g: dict[str, list[str]], pkg: str) -> dict[str, list[int]]:
    """Dependencies whose recorded version is newer than the one pkg links:
    {dep: [linked, recorded]}. Packages without a `linked` map are not judged."""
    linked = records.get(pkg, {}).get("linked")
    if linked is None:
        return {}
    out = {}
    for dep in closure(g, pkg):
        rec = records.get(dep)
        if rec is None:
            continue
        have = linked.get(dep)
        if have is None or rec["version"] > have:
            out[dep] = [have, rec["version"]]
    return out


def release_state(records: dict, g: dict[str, list[str]], pkg: str) -> dict:
    """Whether pkg needs a release in this env, and why."""
    rec = records.get(pkg)
    if rec is None:
        return {"package": pkg, "state": "unrecorded", "reasons": ["no record"]}
    reasons = []
    if rec.get("sourceHash") != source_hash(pkg):
        reasons.append("source changed" if rec.get("sourceHash") else "no sourceHash")
    for dep, (have, now) in stale_links(records, g, pkg).items():
        reasons.append(f"links {dep} v{have}, recorded v{now}")
    return {"package": pkg, "state": "pending" if reasons else "released", "reasons": reasons}


def topo(g: dict[str, list[str]], pkgs: set[str]) -> list[str]:
    """pkgs in dependency order (dependencies first), ties by name."""
    order: list[str] = []
    for p in sorted(g):
        for q in closure(g, p) + [p]:
            if q in pkgs and q not in order:
                order.append(q)
    return order


def plan(env: str, pkg: str, include_deps: bool, include_dependents: bool) -> dict:
    g = graph()
    if pkg not in g:
        raise GateError(f"unknown package {pkg}; packages: {', '.join(sorted(g))}")
    records = load_deployments(env)["packages"]
    members = {pkg}
    if include_deps:
        members |= set(closure(g, pkg))
    if include_dependents:
        members |= {d for d in dependents(g, pkg) if d in records}
        if include_deps:
            for d in list(members):
                members |= set(closure(g, d))
    steps = [release_state(records, g, p) for p in topo(g, members)]
    for s in steps:
        if s["state"] == "unrecorded":
            raise GateError(
                f"{s['package']} has no record in deployments/{env}.json; publish and record it "
                "before it can be part of a train"
            )
    # Every step must pass the gate in turn: anything a step depends on outside
    # the train has to be released already.
    for member in members:
        for dep in closure(g, member):
            if dep not in members and release_state(records, g, dep)["state"] != "released":
                raise GateError(
                    f"{member} depends on {dep}, which has unreleased changes and is not in "
                    "this train; set include_deps or release it first"
                )
    pending = [s["package"] for s in steps if s["state"] == "pending"]
    nxt = pending[0] if pending else None
    return {"env": env, "package": pkg, "steps": steps, "next": nxt}


def check(env: str, pkg: str, allow_unchanged: bool) -> dict:
    g = graph()
    if pkg not in g:
        raise GateError(f"unknown package {pkg}; packages: {', '.join(sorted(g))}")
    records = load_deployments(env)["packages"]
    if pkg not in records:
        raise GateError(
            f"{pkg} has no record in deployments/{env}.json; publish it and record it first"
        )

    stale = []
    for dep in closure(g, pkg):
        rec = records.get(dep)
        if rec is None:
            raise GateError(f"dependency {dep} has no record in deployments/{env}.json")
        recorded = rec.get("sourceHash")
        if recorded is None:
            raise GateError(f"dependency {dep} has no sourceHash in deployments/{env}.json")
        if recorded != source_hash(dep):
            stale.append(dep)
    if stale:
        raise GateError(
            "local dependencies have unreleased changes, so the build would link on-chain "
            "code that differs from the source it compiles against. Release them first, in "
            f"this order: {', '.join(stale)}"
        )

    current = source_hash(pkg)
    state = release_state(records, g, pkg)
    unchanged = state["state"] == "released"
    if unchanged and not allow_unchanged:
        raise GateError(
            f"{pkg} is unchanged since its last release in {env} (sourceHash {current[:12]}) "
            "and links its dependencies' recorded versions; nothing to release"
        )

    lagging = [d for d in dependents(g, pkg) if d in records]
    return {
        "package": pkg,
        "env": env,
        "sourceHash": current,
        "unchanged": unchanged,
        "reasons": state["reasons"],
        "dependencies": closure(g, pkg),
        "lagging": lagging,
        "upgradeCap": records[pkg]["upgradeCap"],
        "publishedAt": records[pkg]["publishedAt"],
        "version": records[pkg]["version"],
    }


def set_published_toml(pkg: str, env: str, published_at: str, version: int, toolchain: str) -> None:
    """Rewrite published-at, version and toolchain-version in [published.<env>]."""
    path = PACKAGES / pkg / "Published.toml"
    text = path.read_text()
    header = f"[published.{env}]"
    start = text.find(header)
    if start < 0:
        raise GateError(f"{path} has no {header} section")
    end = text.find("\n[", start + len(header))
    end = len(text) if end < 0 else end + 1
    section = text[start:end]
    updates = {
        "published-at": f'"{published_at}"',
        "version": str(version),
        "toolchain-version": f'"{toolchain}"',
    }
    for key, value in updates.items():
        section, n = re.subn(rf"(?m)^{re.escape(key)} = .*$", f"{key} = {value}", section)
        if n != 1:
            raise GateError(f"{path} [{env}]: expected one {key} line, found {n}")
    path.write_text(text[:start] + section + text[end:])


def record(args: argparse.Namespace) -> dict:
    path = DEPLOYMENTS / f"{args.env}.json"
    data = load_deployments(args.env)
    rec = data["packages"].get(args.package)
    if rec is None:
        raise GateError(f"{args.package} has no record in deployments/{args.env}.json")
    if args.version != rec["version"] + 1:
        raise GateError(
            f"{args.package} is recorded at version {rec['version']}; refusing to record "
            f"version {args.version}"
        )
    previous = {
        k: rec[k]
        for k in (
            "version",
            "publishedAt",
            "digest",
            "txDigest",
            "sourceCommit",
            "sourceHash",
            "linked",
        )
        if k in rec
    }
    # The gate let this build through only if every dependency was released
    # and recorded, so the new version links each one's recorded version.
    g = graph()
    linked = {
        dep: data["packages"][dep]["version"]
        for dep in closure(g, args.package)
        if dep in data["packages"]
    }
    history = rec.setdefault("history", [])
    history.append(previous)
    rec.update(
        {
            "publishedAt": args.published_at,
            "version": args.version,
            "digest": args.tx_digest,
            "txDigest": args.tx_digest,
            "upgradeDigest": args.upgrade_digest,
            "sourceCommit": args.commit,
            "sourceHash": source_hash(args.package, args.commit),
            "linked": linked,
            "toolchain": args.toolchain,
            "releasedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        }
    )
    if args.proposal_id:
        rec["proposalId"] = args.proposal_id
    # Keep history last, so the current fields read first.
    rec["history"] = rec.pop("history")
    path.write_text(json.dumps(data, indent=2) + "\n")
    set_published_toml(args.package, args.env, args.published_at, args.version, args.toolchain)
    return rec


def write_github_output(values: dict) -> None:
    out = os.environ.get("GITHUB_OUTPUT")
    if not out:
        return
    with open(out, "a") as f:
        for k, v in values.items():
            if isinstance(v, (list, dict)):
                v = json.dumps(v)
            elif isinstance(v, bool):
                v = "true" if v else "false"
            f.write(f"{k}={v}\n")


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("graph")
    sh = sub.add_parser("source-hash")
    sh.add_argument("package")
    sh.add_argument("--rev", default="HEAD")
    c = sub.add_parser("check")
    c.add_argument("--env", required=True)
    c.add_argument("--package", required=True)
    c.add_argument("--allow-unchanged", action="store_true")
    pl = sub.add_parser("plan")
    pl.add_argument("--env", required=True)
    pl.add_argument("--package", required=True)
    pl.add_argument("--include-deps", action="store_true")
    pl.add_argument("--include-dependents", action="store_true")
    r = sub.add_parser("record")
    r.add_argument("--env", required=True)
    r.add_argument("--package", required=True)
    r.add_argument("--published-at", required=True)
    r.add_argument("--version", required=True, type=int)
    r.add_argument("--tx-digest", required=True)
    r.add_argument("--upgrade-digest", required=True, help="hex package digest the vote approved")
    r.add_argument("--commit", required=True)
    r.add_argument("--toolchain", required=True)
    r.add_argument("--proposal-id", default="")
    args = p.parse_args(argv)

    try:
        if args.cmd == "graph":
            for pkg, deps in graph().items():
                print(f"{pkg}: {', '.join(deps) or '-'}")
        elif args.cmd == "source-hash":
            print(source_hash(args.package, args.rev))
        elif args.cmd == "check":
            result = check(args.env, args.package, args.allow_unchanged)
            print(json.dumps(result, indent=2))
            if result["lagging"]:
                print(
                    f"note: dependents that will lag behind {args.package}: "
                    f"{', '.join(result['lagging'])}",
                    file=sys.stderr,
                )
            write_github_output(
                {
                    "source_hash": result["sourceHash"],
                    "lagging": result["lagging"],
                    "upgrade_cap": result["upgradeCap"],
                    "published_at": result["publishedAt"],
                    "version": result["version"],
                }
            )
        elif args.cmd == "plan":
            result = plan(args.env, args.package, args.include_deps, args.include_dependents)
            for st in result["steps"]:
                why = f" ({'; '.join(st['reasons'])})" if st["reasons"] else ""
                mark = "->" if st["package"] == result["next"] else "  "
                print(f"{mark} {st['package']}: {st['state']}{why}", file=sys.stderr)
            print(json.dumps(result, indent=2))
            write_github_output(
                {"next": result["next"] or "", "done": result["next"] is None}
            )
        elif args.cmd == "record":
            print(json.dumps(record(args), indent=2))
    except GateError as e:
        print(f"release gate: {e}", file=sys.stderr)
        if os.environ.get("GITHUB_ACTIONS"):
            print(f"::error::{e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
