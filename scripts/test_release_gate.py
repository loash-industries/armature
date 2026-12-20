#!/usr/bin/env python3
"""Scenario tests for release_gate.py, run in a throwaway clone of this repo.

    python3 -m unittest scripts/test_release_gate.py
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def run(cwd, *args, check=True):
    return subprocess.run(args, cwd=cwd, check=check, capture_output=True, text=True)


class IndependentReleases(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name) / "armature"
        run(ROOT.parent, "git", "clone", "-q", "--depth", "1", f"file://{ROOT}", str(self.repo))
        # Test the working tree's script and records, not only what's committed.
        for rel in ("scripts/release_gate.py", "deployments/ptu.json", "deployments/live.json"):
            (self.repo / rel).write_text((ROOT / rel).read_text())
        self.git("add", "-A")
        self.commit("test: working tree")
        self.settle_records()

    def settle_records(self):
        """Start every scenario with nothing waiting to be released.

        The fixtures are the real records. A branch that changes a package has
        not released it yet, so on that branch the package's dependents would
        start out blocked, and scenarios that expect a clean start would fail
        for a reason that has nothing to do with the gate. Mark each recorded
        package as released at the source this tree has.
        """
        for env in ("ptu", "live"):
            path = self.repo / f"deployments/{env}.json"
            data = json.loads(path.read_text())
            for pkg, rec in data["packages"].items():
                if "sourceHash" not in rec:
                    continue
                current = self.gate("source-hash", pkg).stdout.strip()
                if rec["sourceHash"] != current:
                    rec["sourceHash"] = current
            path.write_text(json.dumps(data, indent=2) + "\n")
        self.git("add", "-A")
        self.commit("test: settle records")

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args):
        return run(self.repo, "git", *args).stdout.strip()

    def commit(self, msg):
        run(
            self.repo,
            "git",
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "commit",
            "-q",
            "--allow-empty",
            "-m",
            msg,
        )

    def gate(self, *args, check=True):
        p = run(self.repo, sys.executable, "scripts/release_gate.py", *args, check=False)
        if check and p.returncode != 0:
            self.fail(f"release_gate {' '.join(args)} failed: {p.stderr}")
        return p

    def changed(self, base, env="ptu"):
        """Planned releases on env. The fixtures are the real records, and
        other envs (live) release the same packages, so the scenarios below
        look at ptu's plans only."""
        p = self.gate("changed", "--base", base)
        return {
            (c["env"], c["package"]): c["blockedBy"]
            for c in json.loads(p.stdout)
            if c["env"] == env
        }

    def touch(self, pkg, msg=None):
        f = sorted((self.repo / f"packages/{pkg}/sources").glob("*.move"))[0]
        f.write_text(f.read_text() + "\n// change\n")
        self.git("add", "-A")
        self.commit(msg or f"change {pkg}")

    def touch_framework(self):
        f = self.repo / "packages/armature_framework/sources/version.move"
        f.write_text(f.read_text() + "\n// change\n")
        self.git("add", "-A")
        self.commit("change framework")

    def next_version(self, pkg):
        """The version after the one recorded for pkg on ptu: the tests run on
        the live records, which move with every release."""
        data = json.loads((self.repo / "deployments/ptu.json").read_text())
        return data["packages"][pkg]["version"] + 1

    def record(self, pkg, version):
        self.gate(
            "record",
            "--env",
            "ptu",
            "--package",
            pkg,
            "--published-at",
            f"0x{version:064x}",
            "--version",
            str(version),
            "--tx-digest",
            "TX",
            "--upgrade-digest",
            "00",
            "--commit",
            "HEAD",
            "--toolchain",
            "1.86.0",
        )
        self.git("add", "-A")
        self.commit(f"records {pkg} v{version}")

    def test_package_dir_takes_directory_or_move_name(self):
        # signer-api's release metadata carries the directory name; the
        # framework's Move name differs ("armature").
        for name in ("armature_framework", "armature"):
            self.assertEqual(self.gate("package-dir", name).stdout.strip(), "armature_framework")
        self.assertNotEqual(self.gate("package-dir", "nope", check=False).returncode, 0)

    def test_nothing_changed_proposes_nothing(self):
        self.assertEqual(self.changed("HEAD"), {})

    def test_adding_an_env_is_not_a_change(self):
        # [environments] only names chains; a new env (c8-live) must not make
        # every recorded release in the other envs look stale.
        base = self.git("rev-parse", "HEAD")
        for pkg in ("armature_staking", "armature_framework", "armature_proposals"):
            f = self.repo / f"packages/{pkg}/Move.toml"
            f.write_text(f.read_text().replace('ptu = "4c78adac"\n', 'ptu = "4c78adac"\n# a new world\nnew_env = "4c78adac"\n'))
        self.git("add", "-A")
        self.commit("add an env")
        self.assertEqual(self.changed(base), {})

    def test_other_manifest_changes_still_count(self):
        base = self.git("rev-parse", "HEAD")
        f = self.repo / "packages/armature_staking/Move.toml"
        f.write_text(f.read_text().replace('version = "0.0.1"', 'version = "0.0.2"'))
        self.git("add", "-A")
        self.commit("bump manifest version")
        self.assertIn(("ptu", "armature_staking"), self.changed(base))

    def test_framework_releases_alone(self):
        base = self.git("rev-parse", "HEAD")
        self.touch_framework()

        # The push proposes the framework only; its dependents are left alone.
        self.assertEqual(self.changed(base), {("ptu", "armature_framework"): []})
        # live is held by its own release team and auto-proposes too.
        self.assertEqual(self.changed(base, "live"), {("live", "armature_framework"): []})
        self.gate("check", "--env", "ptu", "--package", "armature_framework")

        before_records = self.git("rev-parse", "HEAD")
        self.record("armature_framework", self.next_version("armature_framework"))
        rec = json.loads((self.repo / "deployments/ptu.json").read_text())["packages"]
        self.assertEqual(rec["armature_framework"]["linked"], {"armature_staking": 1})

        # Recording the framework doesn't make proposals or mvr a release: they
        # have no changes of their own and keep their old linkage.
        self.assertEqual(self.changed(before_records), {})
        p = self.gate("check", "--env", "ptu", "--package", "armature_proposals", check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("is unchanged since its last release", p.stderr)
        # Relinking stays possible, on purpose.
        self.gate("check", "--env", "ptu", "--package", "armature_proposals", "--allow-unchanged")

    def test_dependent_with_own_changes_waits_for_its_dependency(self):
        base = self.git("rev-parse", "HEAD")
        self.touch_framework()
        self.touch("armature_proposals")

        # Both changed in one push: proposals is blocked until the framework is out.
        self.assertEqual(
            self.changed(base),
            {("ptu", "armature_framework"): [], ("ptu", "armature_proposals"): ["armature_framework"]},
        )
        p = self.gate("check", "--env", "ptu", "--package", "armature_proposals", check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("Release them first: armature_framework", p.stderr)

        # The framework's records merge unblocks proposals, which has changes of
        # its own; mvr, which has none, still isn't proposed.
        before_records = self.git("rev-parse", "HEAD")
        self.record("armature_framework", self.next_version("armature_framework"))
        self.assertEqual(self.changed(before_records), {("ptu", "armature_proposals"): []})
        self.gate("check", "--env", "ptu", "--package", "armature_proposals")

    def test_auto_propose_false_is_skipped(self):
        base = self.git("rev-parse", "HEAD")
        path = self.repo / "deployments/ptu.json"
        data = json.loads(path.read_text())
        data["packages"]["armature_framework"]["autoPropose"] = False
        path.write_text(json.dumps(data, indent=2) + "\n")
        self.git("add", "-A")
        self.commit("opt out")
        self.touch_framework()
        self.assertEqual(self.changed(base), {})

    def test_record_refuses_a_skipped_version(self):
        skipped = self.next_version("armature_framework") + 1
        p = self.gate("record", "--env", "ptu", "--package", "armature_framework",
                      "--published-at", "0x1", "--version", str(skipped), "--tx-digest", "TX",
                      "--upgrade-digest", "00", "--commit", "HEAD", "--toolchain", "1.86.0",
                      check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn(f"refusing to record version {skipped}", p.stderr)

    # armature_trading on live depends on armature_vault and roles, which sit in
    # subdirectories of packages/. Records key them by directory name.
    def live_check(self, *extra):
        return self.gate("check", "--env", "live", "--package", "armature_trading", *extra,
                         check=False)

    def test_nested_dependencies_are_hashed_at_their_own_path(self):
        p = self.live_check("--allow-unchanged")
        self.assertEqual(p.returncode, 0, p.stderr)
        out = json.loads(p.stdout)
        self.assertEqual(out["dependencies"][-2:], ["roles", "armature_vault"])
        self.assertEqual(
            self.gate("source-hash", "armature_vault").stdout.strip(),
            json.loads((self.repo / "deployments/live.json").read_text())["packages"][
                "armature_vault"
            ]["sourceHash"],
        )

    def test_a_nested_dependency_with_changes_blocks_its_dependent(self):
        f = self.repo / "packages/composites/armature_vault/sources"
        f = sorted(f.rglob("*.move"))[0]
        f.write_text(f.read_text() + "\n// change\n")
        self.git("add", "-A")
        self.commit("change vault")
        p = self.live_check("--allow-unchanged")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("Release them first: armature_vault", p.stderr)

    def test_a_record_path_must_name_the_package_directory(self):
        path = self.repo / "deployments/live.json"
        data = json.loads(path.read_text())
        data["packages"]["roles"]["path"] = "packages/composites/roles"
        path.write_text(json.dumps(data, indent=2) + "\n")
        self.git("add", "-A")
        self.commit("wrong path")
        p = self.live_check("--allow-unchanged")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("roles is at packages/primitives/roles, but its record says", p.stderr)

    def test_two_packages_may_not_share_a_directory_name(self):
        dup = self.repo / "packages/extensions/roles"
        dup.mkdir()
        (dup / "Move.toml").write_text('[package]\nname = "roles2"\n')
        self.git("add", "-A")
        self.commit("duplicate roles")
        p = self.gate("graph", check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("two packages named roles", p.stderr)


if __name__ == "__main__":
    os.environ.pop("GITHUB_OUTPUT", None)
    unittest.main()
