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


class TrainScenario(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name) / "armature"
        run(ROOT.parent, "git", "clone", "-q", "--depth", "1", f"file://{ROOT}", str(self.repo))
        # Test the working tree's script and records, not only what's committed.
        for rel in ("scripts/release_gate.py", "deployments/ptu.json"):
            (self.repo / rel).write_text((ROOT / rel).read_text())
        self.git("add", "-A")
        self.commit("test: working tree")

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

    def plan(self, *flags):
        p = self.gate("plan", "--env", "ptu", "--package", "armature_framework", *flags)
        return json.loads(p.stdout)

    def touch_framework(self):
        f = self.repo / "packages/armature_framework/sources/version.move"
        f.write_text(f.read_text() + "\n// change\n")
        self.git("add", "-A")
        self.commit("change framework")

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

    def test_nothing_pending_on_main(self):
        self.assertIsNone(self.plan("--include-dependents")["next"])

    def test_framework_then_proposals_train(self):
        self.touch_framework()

        # Proposals alone is refused: its dependency has unreleased changes.
        p = self.gate("check", "--env", "ptu", "--package", "armature_proposals",
                      "--allow-unchanged", check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("Release them first, in this order: armature_framework", p.stderr)

        # The train proposes the framework first, and lists proposals as pending too
        # only once the framework is recorded at a new version.
        first = self.plan("--include-dependents")
        self.assertEqual(first["next"], "armature_framework")
        states = {s["package"]: s["state"] for s in first["steps"]}
        # armature_mvr links the framework too (armature#212).
        self.assertEqual(states, {"armature_framework": "pending", "armature_proposals": "released",
                                  "armature_mvr": "released"})

        self.record("armature_framework", 3)
        rec = json.loads((self.repo / "deployments/ptu.json").read_text())["packages"]
        self.assertEqual(rec["armature_framework"]["linked"], {"armature_staking": 1})

        # Resuming: framework is released, proposals now has to relink.
        second = self.plan("--include-dependents")
        self.assertEqual(second["next"], "armature_proposals")
        reasons = {s["package"]: s["reasons"] for s in second["steps"]}
        self.assertEqual(reasons["armature_proposals"], ["links armature_framework v2, recorded v3"])
        # And the gate now lets proposals through without --allow-unchanged.
        self.gate("check", "--env", "ptu", "--package", "armature_proposals")

        self.record("armature_proposals", 4)
        rec = json.loads((self.repo / "deployments/ptu.json").read_text())["packages"]
        self.assertEqual(
            rec["armature_proposals"]["linked"],
            {"armature_staking": 1, "armature_framework": 3},
        )
        # armature_mvr links the framework as well, so it relinks last.
        self.assertEqual(self.plan("--include-dependents")["next"], "armature_mvr")
        self.record("armature_mvr", 2)
        self.assertIsNone(self.plan("--include-dependents")["next"])

    def test_without_dependents_the_train_is_one_step(self):
        self.touch_framework()
        p = self.plan()
        self.assertEqual([s["package"] for s in p["steps"]], ["armature_framework"])

    def test_include_deps_pulls_in_an_unreleased_dependency(self):
        self.touch_framework()
        p = self.gate("plan", "--env", "ptu", "--package", "armature_proposals", check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("set include_deps", p.stderr)
        p = json.loads(
            self.gate("plan", "--env", "ptu", "--package", "armature_proposals",
                      "--include-deps").stdout
        )
        self.assertEqual(p["next"], "armature_framework")
        self.assertEqual(
            [s["package"] for s in p["steps"]],
            ["armature_staking", "armature_framework", "armature_proposals"],
        )

    def test_record_refuses_a_skipped_version(self):
        p = self.gate("record", "--env", "ptu", "--package", "armature_framework",
                      "--published-at", "0x1", "--version", "5", "--tx-digest", "TX",
                      "--upgrade-digest", "00", "--commit", "HEAD", "--toolchain", "1.86.0",
                      check=False)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("refusing to record version 5", p.stderr)


if __name__ == "__main__":
    os.environ.pop("GITHUB_OUTPUT", None)
    unittest.main()
