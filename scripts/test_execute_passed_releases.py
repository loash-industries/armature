#!/usr/bin/env python3
"""Tests for execute_passed_releases.py's planning, with no network.

    python3 -m unittest scripts/test_execute_passed_releases.py
"""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import execute_passed_releases as epr  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
LIVE_OU = "0xf8e7f8bf0f2452ad0f0c135c7a32497db6f4678165772b43d6a2ad9e1d0464fc"
PTU_OU = "0x3858470a0025e0b29d82e8932969ae4de86a9c2668c345044718e07bf0d12f36"
P1 = "0x671c98c111afb28f6456bd6dfb5b6d5e529e35fcf576ad1f5b4427c8648f573d"
P2 = "0x00000000000000000000000000000000000000000000000000000000000000b2"
NOW = 1_800_000_000_000


def created(pid, ou, type_key="ProposeUpgrade"):
    return {"proposal_id": pid, "ou_id": ou, "type_key": type_key}


def status(env="live", st="Passed", by_signer=True, executable=NOW - 1, expires=NOW + 1):
    return {
        "env": env,
        "status": st,
        "proposedBySigner": by_signer,
        "executableAtMs": executable,
        "expiresAtMs": expires,
    }


LIVE = {"env": "live", "network": "testnet", "framework": "0x1", "ous": {LIVE_OU}}


class Plan(unittest.TestCase):
    def test_dispatches_a_passed_proposal_nobody_picked_up(self):
        got = epr.plan([LIVE], {"live": [created(P1, LIVE_OU)]}, {P1: status()}, [], NOW)
        self.assertEqual(got, [("live", P1)])

    def test_skips_one_a_run_already_names(self):
        for title in (
            f"Release: execute {P1} on live",
            "Release: execute 0x671C98C111AFB28F6456BD6DFB5B6D5E529E35FCF576AD1F5B4427C8648F573D on live",
        ):
            got = epr.plan([LIVE], {"live": [created(P1, LIVE_OU)]}, {P1: status()}, [title], NOW)
            self.assertEqual(got, [], title)

    def test_a_short_id_in_a_run_name_counts(self):
        got = epr.plan(
            [LIVE], {"live": [created(P2, LIVE_OU)]}, {P2: status()}, ["Release: execute 0xb2 on live"], NOW
        )
        self.assertEqual(got, [])

    def test_skips_what_cannot_execute_now(self):
        cases = {
            "active": status(st="Active"),
            "executed or expired": None,
            "not signer-api's": status(by_signer=False),
            "in its execution delay": status(executable=NOW + 1),
            "not passed yet": status(executable=None),
            "past its expiry": status(expires=NOW),
        }
        for name, s in cases.items():
            got = epr.plan([LIVE], {"live": [created(P1, LIVE_OU)]}, {P1: s}, [], NOW)
            self.assertEqual(got, [], name)

    def test_skips_other_ous_and_other_proposal_types(self):
        events = [created(P1, PTU_OU), created(P2, LIVE_OU, "EnableProposalType")]
        got = epr.plan([LIVE], {"live": events}, {P1: status(), P2: status()}, [], NOW)
        self.assertEqual(got, [])

    def test_uses_the_env_signer_api_reports_and_dispatches_once(self):
        # testnet_stillness and ptu share a release team, so both list it.
        a = {"env": "ptu", "network": "testnet", "framework": "0x2", "ous": {PTU_OU}}
        b = {"env": "testnet_stillness", "network": "testnet", "framework": "0x3", "ous": {PTU_OU}}
        ev = [created(P1, PTU_OU)]
        got = epr.plan([a, b], {"ptu": ev, "testnet_stillness": ev}, {P1: status(env="testnet_stillness")}, [], NOW)
        self.assertEqual(got, [("testnet_stillness", P1)])


class LoadEnvs(unittest.TestCase):
    def test_reads_the_real_records(self):
        envs = {e["env"]: e for e in epr.load_envs(ROOT / "deployments")}
        self.assertIn("live", envs)
        self.assertIn(LIVE_OU, envs["live"]["ous"])
        self.assertEqual(
            envs["live"]["framework"],
            "0x32b1f98d0083a082e6b75a62471960c07f54efc6f37bf620278d06b2fd8e9a32",
        )

    def test_skips_a_record_without_framework_or_custody(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "x.json").write_text(json.dumps({"network": "testnet", "packages": {}}))
            self.assertEqual(epr.load_envs(d), [])


if __name__ == "__main__":
    unittest.main()
