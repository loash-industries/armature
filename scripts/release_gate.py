#!/usr/bin/env python3
"""Release gate and records for release.yml (ARMATURE-55, ADR 0002).

Every package is released on its own. There are no trains: a release never
releases or relinks another package.

Subcommands:

  graph                         Print each package's local dependencies.
  source-hash PKG [--rev REV]   Print the package's source hash at REV (default HEAD).
  check --env E --package P     The gate. Fails unless every local dependency of P,
                                direct or transitive, has the source it was last
                                released with in deployments/E.json (a local
                                dependency compiles from source but links the version
                                its Published.toml names, so the two must agree), and
                                P's own source changed since its last release
                                (--allow-unchanged skips that, to relink an unchanged
                                package against newer dependencies).
  changed --base B --head H     The packages a push to main should propose, per env:
                                each recorded package whose source changed between B
                                and H, or whose local dependency's record changed
                                (it was blocked on that dependency and now isn't), and
                                which differs from its record. Each is marked blocked
                                when a dependency still has unreleased changes.
  package-dir NAME              Print the directory under packages/ of package NAME: its
                                directory name (what signer-api's release metadata
                                carries) or its Move name.
  record --env E --package P ...
                                After an executed upgrade: write the new version into
                                deployments/E.json (moving the previous one into history)
                                and into packages/P/Published.toml.

A package needs a release when its source hash differs from its record. The source
hash covers what reaches the bytecode: the git tree of packages/P/sources and the
blob of packages/P/Move.toml (P may sit deeper, as packages/composites/armature_vault
does; records still key by its directory name). Published.toml, Move.lock and tests/ are left out, so a
records PR does not change it. See docs/adr/0002-independent-releases.md.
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
    """Move package name -> directory, for every package under packages/, at any
    depth (packages/composites/armature_vault). Records key by directory name, so
    two packages may not share one."""
    out: dict[str, Path] = {}
    by_dir: dict[str, Path] = {}
    for manifest in sorted(PACKAGES.rglob("Move.toml")):
        d = manifest.parent
        if any(part == "build" or part.startswith(".") for part in d.relative_to(PACKAGES).parts):
            continue
        if d.name in by_dir:
            raise GateError(
                f"two packages named {d.name}: {by_dir[d.name].relative_to(ROOT)} and "
                f"{d.relative_to(ROOT)}; deployment records key by directory name"
            )
        by_dir[d.name] = d
        name = tomllib.loads(manifest.read_text())["package"]["name"]
        out[name] = d
    return out


def package_dir(name: str) -> Path | None:
    """The directory of a package named by directory or by Move name."""
    dirs = package_dirs()
    by_dir = {d.name: d for d in dirs.values()}
    return by_dir.get(name) or dirs.get(name)


def package_path(pkg: str) -> str:
    """packages/... path of the package with directory name pkg, relative to the repo."""
    d = {d.name: d for d in package_dirs().values()}.get(pkg)
    return d.relative_to(ROOT).as_posix() if d else f"packages/{pkg}"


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


TABLE_HEADER = re.compile(rb"^\s*\[[A-Za-z0-9_.-]+\]\s*(#.*)?$")


def without_environments(manifest: bytes) -> bytes:
    """Move.toml minus its [environments] table, from that header up to the next one.

    [environments] only names the chain each build env targets: adding an env never
    changes the bytecode an existing env builds, so it must not make every recorded
    release look stale. signer-api's release-train.ts strips it the same way.
    """
    out, skip = [], False
    for line in manifest.split(b"\n"):
        if TABLE_HEADER.match(line):
            skip = line.split(b"#", 1)[0].strip() == b"[environments]"
        if not skip:
            out.append(line)
    return b"\n".join(out)


def git_blob_hash(content: bytes) -> str:
    return hashlib.sha1(b"blob %d\0" % len(content) + content).hexdigest()


def source_hash(pkg: str, rev: str = "HEAD") -> str:
    """sha256 over the git tree of sources/ and the blob of Move.toml without [environments].

    A manifest with no [environments] table hashes exactly as its git blob.
    """
    path = package_path(pkg)
    tree = git("rev-parse", f"{rev}:{path}/sources")
    raw = subprocess.run(
        ["git", "show", f"{rev}:{path}/Move.toml"], cwd=ROOT, check=True, capture_output=True
    ).stdout
    manifest = git_blob_hash(without_environments(raw))
    return hashlib.sha256(f"sources {tree}\nmanifest {manifest}\n".encode()).hexdigest()


def source_hash_at(pkg: str, rev: str) -> str | None:
    """The source hash at rev, or None when the package doesn't exist there."""
    try:
        return source_hash(pkg, rev)
    except subprocess.CalledProcessError:
        return None


def load_deployments(env: str) -> dict:
    path = DEPLOYMENTS / f"{env}.json"
    if not path.is_file():
        raise GateError(f"no deployments/{env}.json: nothing is recorded for env {env}")
    return json.loads(path.read_text())


def unreleased(records: dict, pkg: str) -> list[str]:
    """Why pkg differs from its record in this env; empty when it doesn't."""
    rec = records.get(pkg)
    if rec is None:
        return ["no record"]
    if "path" in rec and rec["path"] != package_path(pkg):
        # signer-api refuses the same mismatch: the record is another directory's.
        raise GateError(f"{pkg} is at {package_path(pkg)}, but its record says {rec['path']}")
    recorded = rec.get("sourceHash")
    if recorded is None:
        return ["no sourceHash"]
    return [] if recorded == source_hash(pkg) else ["source changed"]


def blocked_by(records: dict, g: dict[str, list[str]], pkg: str) -> list[str]:
    """Local dependencies of pkg, direct or transitive, with unreleased changes."""
    return [dep for dep in closure(g, pkg) if unreleased(records, dep)]


def check(env: str, pkg: str, allow_unchanged: bool) -> dict:
    g = graph()
    if pkg not in g:
        raise GateError(f"unknown package {pkg}; packages: {', '.join(sorted(g))}")
    records = load_deployments(env)["packages"]
    if pkg not in records:
        raise GateError(
            f"{pkg} has no record in deployments/{env}.json; publish it and record it first"
        )

    for dep in closure(g, pkg):
        if dep not in records:
            raise GateError(f"dependency {dep} has no record in deployments/{env}.json")
    stale = blocked_by(records, g, pkg)
    if stale:
        raise GateError(
            "local dependencies have unreleased changes, so the build would link on-chain "
            "code that differs from the source it compiles against. Release them first: "
            f"{', '.join(stale)}"
        )

    current = source_hash(pkg)
    unchanged = not unreleased(records, pkg)
    if unchanged and not allow_unchanged:
        raise GateError(
            f"{pkg} is unchanged since its last release in {env} (sourceHash {current[:12]}); "
            "nothing to release. Set allow_unchanged to relink it against newer dependencies"
        )

    return {
        "package": pkg,
        "env": env,
        "sourceHash": current,
        "unchanged": unchanged,
        "dependencies": closure(g, pkg),
        "upgradeCap": records[pkg]["upgradeCap"],
        "publishedAt": records[pkg]["publishedAt"],
        "version": records[pkg]["version"],
    }


def envs() -> list[str]:
    return sorted(p.stem for p in DEPLOYMENTS.glob("*.json"))


def records_at(env: str, rev: str) -> dict:
    """The env's package records at rev; empty when the file doesn't exist there."""
    try:
        return json.loads(git("show", f"{rev}:deployments/{env}.json"))["packages"]
    except subprocess.CalledProcessError:
        return {}


def changed(base: str, head: str) -> list[dict]:
    """What a push from base to head should propose. Reads records and sources at
    head, which must be the checked-out commit."""
    g = graph()
    out = []
    for env in envs():
        records = load_deployments(env)["packages"]
        before = records_at(env, base)
        for pkg in sorted(records):
            rec = records[pkg]
            if pkg not in g or rec.get("autoPropose") is False:
                continue
            touched = source_hash_at(pkg, base) != source_hash_at(pkg, head)
            # A dependency released in this push may unblock a package that was
            # refused before. Only a package that has its own changes is proposed:
            # nothing is relinked just because a dependency moved.
            unblocked = any(
                before.get(dep, {}).get("version") != records.get(dep, {}).get("version")
                for dep in closure(g, pkg)
            )
            if not (touched or unblocked) or not unreleased(records, pkg):
                continue
            out.append(
                {
                    "env": env,
                    "package": pkg,
                    "blockedBy": blocked_by(records, g, pkg),
                }
            )
    return out


def set_published_toml(pkg: str, env: str, published_at: str, version: int, toolchain: str) -> None:
    """Rewrite published-at, version and toolchain-version in [published.<env>]."""
    path = ROOT / package_path(pkg) / "Published.toml"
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
    pd = sub.add_parser("package-dir")
    pd.add_argument("name")
    ch = sub.add_parser("changed")
    ch.add_argument("--base", required=True)
    ch.add_argument("--head", default="HEAD")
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
            write_github_output(
                {
                    "source_hash": result["sourceHash"],
                    "upgrade_cap": result["upgradeCap"],
                    "published_at": result["publishedAt"],
                    "version": result["version"],
                }
            )
        elif args.cmd == "package-dir":
            d = package_dir(args.name)
            if d is None:
                raise GateError(f"no package named {args.name!r} under packages/")
            print(d.name)
        elif args.cmd == "changed":
            print(json.dumps(changed(args.base, args.head), indent=2))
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
