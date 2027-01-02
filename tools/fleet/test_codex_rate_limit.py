"""Hermetic Codex app-server and latch tests. No real login or model calls."""
import fcntl
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

from tools.fleet import codex_rate_limit as quota


STUB = r"""
import json, os, sys, time
assert sys.argv[1:] == ["app-server", "--stdio"]
with open(os.environ["PID_FILE"], "w") as f:
    print(os.getpid(), file=f)
init = json.loads(input())
assert init["method"] == "initialize" and init["params"]["clientInfo"]["name"]
print(json.dumps({"id": init["id"], "result": {"userAgent": "stub"}}), flush=True)
ack = json.loads(input())
assert ack["method"] == "initialized" and "id" not in ack
query = json.loads(input())
assert query["method"] == "account/rateLimits/read"
mode = os.environ.get("MODE")
if mode == "partial":
    print("{", end="", flush=True)
elif mode == "invalid":
    print("not json", flush=True)
elif mode == "error":
    print(json.dumps({"id": query["id"], "error": {"message": "private detail"}}), flush=True)
elif mode != "hang":
    print(json.dumps({"method": "account/updated"}))
    print(json.dumps({"id": 99 if mode == "wrong" else query["id"],
                      "result": json.loads(os.environ["RESULT"])}), flush=True)
time.sleep(30)
"""


class QuotaTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.state = self.root / "state.json"
        self.pid = self.root / "pid"
        self.binary = self.root / "codex"
        self.binary.write_text("#!" + sys.executable + "\n" + STUB)
        self.binary.chmod(0o700)
        env = patch.dict(os.environ, HOME=str(self.root), CODEX_BIN=str(self.binary),
                         CODEX_RATE_LIMIT_LATCH_PATH=str(self.state), PID_FILE=str(self.pid),
                         MODE="")
        env.start()
        self.addCleanup(env.stop)
        self.set_reading(42)

    def set_reading(self, pct, **fields):
        os.environ["RESULT"] = json.dumps({**fields, "rateLimits": {
            "primary": {"usedPercent": pct, "resetsAt": 4102444800}, "planType": "pro"}})

    def cli(self, *args):
        output = subprocess.check_output([sys.executable, quota.__file__, *args],
                                         text=True, timeout=5)
        self.assertEqual(len(output.splitlines()), 1)
        return json.loads(output)

    def assert_reaped(self):
        pid = int(self.pid.read_text())
        with self.assertRaises(ProcessLookupError):
            os.kill(pid, 0)
        with self.assertRaises(ChildProcessError):
            os.waitpid(pid, os.WNOHANG)
        self.pid.unlink()

    def test_healthy_protocol_and_reap(self):
        self.assertEqual(quota.probe_codex_rate_limits(),
                         dict(quota_ok=True, used_pct=42, plan_type="pro", resets_at=4102444800))
        self.assert_reaped()

    def test_secondary_and_multi_bucket(self):
        limits = {"primary": {"usedPercent": 100, "resetsAt": 4000000000},
                  "secondary": {"usedPercent": 105, "resetsAt": 4102444800}}
        os.environ["RESULT"] = json.dumps({"rateLimits": {"primary": {"usedPercent": 10}},
                                           "rateLimitsByLimitId": {"codex": limits}})
        reply = self.cli("sync")
        self.assertIs(reply["quota_ok"], False)
        self.assertEqual(reply["used_pct"], 105)
        self.assertEqual(reply["until"], 4102444800)
        self.assertTrue(reply["blocked"])
        self.assert_reaped()

    def test_unknown_reset_keeps_exhaustion_until_healthy_reading(self):
        for primary, secondary in ((None, 4102444800), (4102444800, None)):
            with self.subTest(primary=primary, secondary=secondary):
                os.environ["RESULT"] = json.dumps({"rateLimits": {
                    "primary": {"usedPercent": 100, "resetsAt": primary},
                    "secondary": {"usedPercent": 105, "resetsAt": secondary}}})
                result = self.cli("sync")
                self.assertTrue(result["blocked"])
                self.assertIsNone(result["resets_at"])
                self.assertIsNone(result["until"])
                self.assertTrue(quota.update_latch(self.state, "status", now=4102444801)["active"])
                self.set_reading(99)
                self.assertFalse(self.cli("sync")["active"])

    def test_timeout_and_partial_line(self):
        for mode in ("hang", "partial"):
            with self.subTest(mode=mode):
                os.environ["MODE"] = mode
                start = time.monotonic()
                response = quota.probe_codex_rate_limits(timeout=0.4)
                self.assertLess(time.monotonic() - start, 2)
                self.assertIsNone(response["quota_ok"])
                self.assertEqual(response["error"], "timeout")
                self.assert_reaped()

    def test_bad_rpc_does_not_reuse_or_erase_old_automatic_hold(self):
        self.set_reading(100)
        self.assertTrue(self.cli("sync")["active"])
        before = self.state.read_bytes()
        for mode in ("invalid", "wrong", "error"):
            with self.subTest(mode=mode):
                os.environ["MODE"] = mode
                response = self.cli("sync")
                self.assertIsNone(response["quota_ok"])
                self.assertFalse(response["blocked"])
                self.assertNotIn("private detail", str(response))
                self.assertEqual(before, self.state.read_bytes())
                self.assert_reaped()

    def test_invalid_reading_cannot_clear(self):
        self.set_reading(100)
        self.cli("sync")
        for result in ({}, {"rateLimits": {}},
                       {"rateLimits": {"primary": {"usedPercent": "100"}}},
                       {"rateLimits": {"primary": {"usedPercent": True}}},
                       {"rateLimits": {"primary": {"usedPercent": -1}}},
                       {"rateLimits": {"primary": {"usedPercent": 23, "resetsAt": "oops"}}}):
            with self.subTest(result=result):
                os.environ["RESULT"] = json.dumps(result)
                response = self.cli("sync")
                self.assertIsNone(response["quota_ok"])
                self.assertTrue(response["active"])
                self.assertFalse(response["blocked"])

    def test_usage_threshold_controls_only_the_quota_hold(self):
        for fields in ({}, {"ordinaryUsageAllowed": True}, {"ordinaryUsageAllowed": False}):
            with self.subTest(fields=fields):
                self.set_reading(100, **fields)
                exhausted = self.cli("sync")
                self.assertIs(exhausted["quota_ok"], False)
                self.assertTrue(exhausted["active"])
                self.assertTrue(exhausted["blocked"])
                self.set_reading(99, **fields)
                result = self.cli("sync")
                self.assertIs(result["quota_ok"], True)
                self.assertFalse(result["active"])
                self.assertFalse(result["blocked"])
                self.assertGreater(result["cleared"], exhausted["cleared"])

    def test_null_permission_cannot_confirm_recovery(self):
        self.set_reading(100, ordinaryUsageAllowed=None)
        exhausted = self.cli("sync")
        self.assertIs(exhausted["quota_ok"], False)
        self.assertTrue(exhausted["active"])
        self.assertTrue(exhausted["blocked"])
        before = self.state.read_bytes()

        self.set_reading(99, ordinaryUsageAllowed=None)
        unknown = self.cli("sync")
        self.assertIsNone(unknown["quota_ok"])
        self.assertEqual(unknown["error"], "permission-unavailable")
        self.assertTrue(unknown["active"])
        self.assertFalse(unknown["blocked"])
        self.assertEqual(unknown["cleared"], exhausted["cleared"])
        self.assertEqual(self.state.read_bytes(), before)

        self.set_reading(99, ordinaryUsageAllowed=True)
        recovered = self.cli("sync")
        self.assertIs(recovered["quota_ok"], True)
        self.assertFalse(recovered["active"])
        self.assertFalse(recovered["blocked"])
        self.assertGreater(recovered["cleared"], unknown["cleared"])

    def test_invalid_permission_cannot_clear(self):
        self.set_reading(100)
        self.assertTrue(self.cli("sync")["active"])
        for value in ("yes", 1):
            with self.subTest(value=value):
                self.set_reading(99, ordinaryUsageAllowed=value)
                result = self.cli("sync")
                self.assertIsNone(result["quota_ok"])
                self.assertTrue(result["active"])
                self.assertFalse(result["blocked"])

    def test_binary_resolution_and_missing_override(self):
        self.assertEqual(quota.resolve_codex_bin(), str(self.binary))
        os.environ["CODEX_BIN"] = str(self.root / "missing")
        self.assertIsNone(self.cli("probe")["quota_ok"])
        del os.environ["CODEX_BIN"]
        os.environ["PATH"] = str(self.root)
        self.assertEqual(quota.resolve_codex_bin(), str(self.binary))

    def test_watermark_and_last_ok_are_monotone(self):
        def latch(event, ok=0):
            return quota.update_latch(self.state, "latch", err_at=event, last_ok=ok, now=200)
        self.assertFalse(latch(50, 50)["active"])
        self.assertFalse(latch(49)["active"])
        self.assertTrue(latch(51)["active"])
        self.assertFalse(latch(51, 55)["active"])
        self.assertTrue(latch(99)["active"])
        quota.update_latch(self.state, "clear", now=100)
        self.assertEqual(quota.update_latch(self.state, "clear", now=80)["cleared"], 100)
        self.assertFalse(latch(100)["active"])
        self.assertTrue(latch(101)["active"])
        self.assertTrue(latch(50)["active"])

    def test_probe_sync_recovery_and_replay(self):
        self.set_reading(100)
        self.assertFalse(self.cli("probe")["quota_ok"])
        self.assertFalse(self.state.exists())
        self.assertTrue(self.cli("sync")["blocked"])
        self.assertEqual(self.cli("status")["until"], 4102444800)
        self.set_reading(99)
        result = self.cli("sync")
        self.assertFalse(result["active"])
        self.assertFalse(self.cli("latch", "--err-at", str(result["cleared"]))["active"])
        self.set_reading(100)
        self.assertTrue(self.cli("sync")["blocked"])

    def test_slow_response_cannot_undo_newer_clear_or_exhaustion(self):
        exhausted = {"quota_ok": False, "resets_at": 120}
        quota.update_latch(self.state, "clear", now=80)
        result = quota.update_latch(self.state, "sync", reading=exhausted, now=79)
        self.assertFalse(result["active"])
        quota.update_latch(self.state, "sync", reading=exhausted, now=90)
        result = quota.update_latch(self.state, "sync", reading={"quota_ok": True}, now=85)
        self.assertTrue(result["active"])

    def test_competing_writer_waits_for_short_transaction(self):
        with open(str(self.state) + ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            release = threading.Timer(0.05, fcntl.flock, args=(lock, fcntl.LOCK_UN))
            release.start()
            try:
                self.assertTrue(quota.update_latch(self.state, "latch")["active"])
            finally:
                release.join()

    def test_contended_lock_does_not_bypass_manual_hold(self):
        self.cli("latch")
        with open(str(self.state) + ".lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            result = self.cli("sync")
            self.assertTrue(result["blocked"])
            self.assertEqual(result["source"], "manual")
            self.assertIn("state_error", result)

    def test_both_concurrent_exhausted_callers_refuse(self):
        for start, reset in ((90, 200), (89, 180)):
            observed = dict(quota_ok=False, used_pct=100, resets_at=reset, plan_type="pro")
            with patch.object(quota, "probe_codex_rate_limits", return_value=observed), \
                    patch.object(sys, "argv", ["quota", "sync"]), \
                    patch("time.time", return_value=start), patch("sys.stdout", new_callable=io.StringIO) as out:
                self.assertEqual(quota.main(), 0)
                response = json.loads(out.getvalue())
            self.assertTrue(response["blocked"])
            self.assertEqual(response["resets_at"], 200)
            self.assertEqual(response["used_pct"], 100)

    def test_concurrent_error_keeps_live_exhaustion(self):
        quota.update_latch(self.state, "latch", now=101, err_at=101, until=300)
        result = quota.update_latch(self.state, "sync", now=100, reading={
            "quota_ok": False, "used_pct": 100, "resets_at": 300})
        self.assertIs(result["quota_ok"], False)
        self.assertEqual(result["source"], "error")
        self.assertEqual(result["resets_at"], 300)

    def test_success_during_manual_hold_prevents_replay_after_expiry(self):
        for command, args in [("sync", {"reading": {"quota_ok": True}}),
                              ("latch", {"err_at": 110, "last_ok": 120})]:
            with self.subTest(command=command):
                path = self.root / command
                quota.update_latch(path, "latch", now=100, until=130)
                result = quota.update_latch(path, command, now=120, **args)
                self.assertTrue(result["active"])
                self.assertEqual(result["source"], "manual")
                self.assertEqual(result["until"], 130)
                replay = quota.update_latch(path, "latch", now=131, err_at=110)
                self.assertFalse(replay["active"])
                self.assertEqual(replay["cleared"], 120)

    def test_manual_hold_survives_both_readings_and_expires(self):
        self.cli("latch", "--source", "manual", "--until", "4102444900")
        for pct in (10, 101):
            self.set_reading(pct)
            result = self.cli("sync")
            self.assertEqual(result["source"], "manual")
            self.assertEqual(result["until"], 4102444900)
            self.assertTrue(result["blocked"])
        self.assertFalse(quota.update_latch(self.state, "status", now=4102444900)["active"])
        self.assertFalse(self.cli("clear")["active"])

    def test_state_selection_and_other_providers(self):
        other = self.root / "other"
        other.write_text('{"providers":{"other":{}},"cleared":{"other":77}}')
        self.cli("latch", "--state", str(other))
        self.assertFalse(self.state.exists())
        self.assertEqual(json.loads(other.read_text())["providers"]["other"], {})
        self.assertEqual(json.loads(other.read_text())["cleared"]["other"], 77)
        del os.environ["CODEX_RATE_LIMIT_LATCH_PATH"]
        self.cli("latch")
        self.assertTrue((self.root / ".pi/agent/state/codex-rate-limit-latch.json").exists())

    def test_unreadable_state_does_not_mask_live_exhaustion(self):
        self.state.write_text("broken")
        self.set_reading(100)
        self.assertTrue(self.cli("sync")["blocked"])
        self.assertEqual(self.state.read_text(), "broken")


if __name__ == "__main__":
    unittest.main()
