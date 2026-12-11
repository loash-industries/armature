#!/usr/bin/env python3
"""Fail if a Move package is over Sui's package size limit.

Sui refuses to publish or upgrade a package larger than the protocol's
`max_move_package_size` (102,400 bytes). It measures the package object, not
just its bytecode (`MovePackage::size` in crates/sui-types/src/move_package.rs):

    8                                     (version)
    + sum(len(module name) + len(module bytes))
    + sum(len(module name) + len(type name) + 32)   per struct and enum
    + 72                                  per linkage entry (each dependency,
                                          the Sui system packages included)

The type origin table lists every type the package has ever defined, so this
count matches an upgrade only while no type has been deleted, which an
upgrade can't do anyway.

armature_framework sits within a few dozen bytes of the limit, so this check
runs on every pull request. It builds each package (`sui move build`) and
reads its types and dependencies from `sui move summary`.

Run from the repo root:
    python3 scripts/check_package_size.py [package dir ...]
With no arguments, checks every package under packages/. Set SUI to the CLI
to use (default: sui).
"""

import glob
import json
import os
import subprocess
import sys
import tempfile

LIMIT = 102_400
SUI = os.environ.get("SUI", "sui")


def package_name(path: str) -> str:
    with open(os.path.join(path, "Move.toml")) as f:
        for line in f:
            key, _, value = line.partition("=")
            if key.strip() == "name":
                return value.strip().strip('"')
    raise SystemExit(f"{path}: no package name in Move.toml")


def package_size(path: str) -> int:
    name = package_name(path)
    subprocess.run(
        [SUI, "move", "build", "--path", path],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    modules = glob.glob(os.path.join(path, "build", name, "bytecode_modules", "*.mv"))
    if not modules:
        raise SystemExit(f"{path}: no bytecode under build/{name}")
    size = 8
    for m in modules:
        size += len(os.path.basename(m)[: -len(".mv")]) + os.path.getsize(m)

    with tempfile.TemporaryDirectory() as out:
        subprocess.run(
            [SUI, "move", "summary", "--path", path, "--output-directory", out],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        # One folder per package: this one (named by its address name) and
        # each dependency, the linkage table's entries.
        folders = [
            d for d in os.listdir(out) if os.path.isdir(os.path.join(out, d))
        ]
        own = {
            os.path.basename(m)[: -len(".mv")] for m in modules
        }
        root = next(
            (
                d
                for d in folders
                if {f[: -len(".json")] for f in os.listdir(os.path.join(out, d))}
                == own
            ),
            None,
        )
        if root is None:
            raise SystemExit(f"{path}: couldn't find its own summary")
        for f in glob.glob(os.path.join(out, root, "*.json")):
            with open(f) as fh:
                summary = json.load(fh)
            module = os.path.basename(f)[: -len(".json")]
            for t in list(summary.get("structs", {})) + list(summary.get("enums", {})):
                size += len(module) + len(t) + 32
        size += 72 * (len(folders) - 1)
    return size


def main() -> int:
    paths = sys.argv[1:] or sorted(
        d for d in glob.glob("packages/*") if os.path.isfile(os.path.join(d, "Move.toml"))
    )
    failed = False
    for path in paths:
        size = package_size(path)
        headroom = LIMIT - size
        status = "ok" if headroom >= 0 else "error"
        print(f"{status}: {path} is {size:,} bytes, {headroom:,} under the {LIMIT:,} limit")
        failed |= headroom < 0
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
