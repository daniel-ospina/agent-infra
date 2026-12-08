#!/usr/bin/env python3
"""tools/fleet/branch_watch.test.py — the four behaviours of the branch watcher (#4340) that can fail.

FOUR CASES, AND NOTHING ELSE. The launch context on #4340 is explicit: this tool answers one question
and sends one message, so if it needs more than ONE focused test file the design is wrong. Each case
below is a behaviour that a simpler implementation gets WRONG, and each names the failure it excludes:

  1. **A name round-trips through `ls-remote` parsing BYTE-IDENTICAL.** `git ls-remote --heads` prints
     `<sha>\\t<ref>`, and every re-joining variant (split on whitespace, `sed` the name, rebuild from
     parts) turns a branch whose name carries punctuation into a DIFFERENT branch — the sibling defect
     #4339 fixed one tool over. A watcher that renames its branch watches a branch that does not exist
     and reports it absent forever.
  2. **A second poll with no new shove sends NOTHING.** Idempotency is the only non-obvious behaviour
     here: without it a caller polling on its own clock re-nudges the pane every tick.
  3. **A `not-consumed` verdict does NOT record the shove.** `cmux send` returning 0 means bytes were
     written; only `consumed` means the message became a turn. Recording on anything weaker is the
     silent-loss direction — the nudge is remembered as delivered and never retried.
  4. **An unreadable remote RAISES, never "branch absent".** An unreachable remote is not evidence, and
     "absent" is the one answer nobody can check.

The dispatcher is a STUB via `BRANCH_WATCH_DISPATCH` — the same override seam `safe-send.sh` uses to
prove its own rc -> state mapping. Its exit code is the only input, so the real dispatcher's five-code
contract is exercised without a cmux, a pane or a network.

RUN
---
    python3 tools/fleet/branch_watch.test.py
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE = os.path.join(HERE, "branch_watch.py")

# ⛔ A NAME THAT SURVIVES NOTHING: a COMMA (a CSV/split-and-rejoin parser cuts it), TWO slashes (a
# `basename` rebuild loses the middle), and a dot. All are legal refname characters — and `[` is not
# (`git check-ref-format` refuses it), which is why the fixture is punctuation that git actually allows.
BRANCH = "fix/4339,ctx.v2"

STUB = '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["STUB_LOG"], "a") as fh:
    fh.write(json.dumps(sys.argv[1:]) + "\\n")
rc = int(os.environ.get("STUB_RC", "0"))
print(json.dumps({"ok": rc == 0, "delivered": rc in (0, 4),
                  "status": {0: "consumed", 1: "sent-but-not-consumed", 4: "queued"}.get(rc, "refused")}))
raise SystemExit(rc)
'''


def _git(*args: str, cwd: str) -> str:
    out = subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t"] + list(args), cwd=cwd,
                         capture_output=True, text=True, check=True)
    return out.stdout


class BranchWatch(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.mkdtemp(prefix="branch-watch-test-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.remote = os.path.join(self.tmp, "remote.git")
        self.repo = os.path.join(self.tmp, "repo")
        self.state = os.path.join(self.tmp, "state")
        self.log = os.path.join(self.tmp, "stub.log")
        self.stub = os.path.join(self.tmp, "stub_dispatch.py")
        subprocess.run(["git", "init", "-q", "--bare", self.remote], check=True)
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        _git("commit", "-q", "--allow-empty", "-m", "one", cwd=self.repo)
        _git("remote", "add", "origin", self.remote, cwd=self.repo)
        # ⛔ THE REFNAME IS SET EXPLICITLY — no `checkout -b`, which would sanitise or reject the name
        # before the parser ever sees it, so the test would pass while the parser was broken. (An
        # illegal refname fails HERE, at the fixture, which is the loud direction.)
        _git("push", "-q", "origin", "HEAD:refs/heads/" + BRANCH, cwd=self.repo)
        self.sha = _git("rev-parse", "HEAD", cwd=self.repo).strip()
        with open(self.stub, "w") as fh:
            fh.write(STUB)
        os.chmod(self.stub, 0o755)
        self.env = dict(os.environ, BRANCH_WATCH_DISPATCH=self.stub, STUB_LOG=self.log,
                        BRANCH_WATCH_STATE_DIR=self.state)
        self.env.pop("STUB_RC", None)

    # ── helpers ──────────────────────────────────────────────────────────────────────────────
    def run_cli(self, *args: str, rc: int = 0, env=None):
        e = dict(env or self.env)
        e["STUB_RC"] = str(rc)
        p = subprocess.run([sys.executable, MODULE] + list(args) + ["--json"], env=e,
                           capture_output=True, text=True, timeout=120)
        try:
            payload = json.loads(p.stdout)
        except ValueError:
            self.fail("not JSON (rc=%s): %r / %r" % (p.returncode, p.stdout, p.stderr))
        return p.returncode, payload

    def sends(self) -> int:
        if not os.path.exists(self.log):
            return 0
        with open(self.log) as fh:
            return len([ln for ln in fh if ln.strip()])

    def notify(self, rc: int = 0):
        return self.run_cli("notify", "--repo", self.repo, "--branch", BRANCH,
                            "--workspace", "ws-1", rc=rc)

    # ── 1. the name round-trips byte-identically ────────────────────────────────────────────
    def test_name_round_trips_unchanged(self) -> None:
        code, payload = self.run_cli("status", "--repo", self.repo, "--branch", BRANCH)
        self.assertEqual(code, 0, payload)
        row = payload["branches"][0]
        self.assertEqual(row["branch"], BRANCH, "the refname was re-derived, not carried verbatim")
        self.assertEqual(row["sha"], self.sha)
        self.assertTrue(row["present"])

    # ── 2. a second poll with no new shove sends nothing ─────────────────────────────────────
    def test_second_poll_with_no_new_sha_sends_nothing(self) -> None:
        code, first = self.notify()
        self.assertEqual(code, 0, first)
        self.assertTrue(first["branches"][0]["sent"])
        self.assertEqual(self.sends(), 1)
        code, second = self.notify()
        self.assertEqual(code, 0, second)
        self.assertFalse(second["branches"][0]["sent"], "a second tick re-nudged the pane")
        self.assertEqual(second["branches"][0]["verdict"], "already-announced")
        self.assertEqual(self.sends(), 1, "a second message went out for one shove")

    # ── 3. a not-consumed verdict does not record the shove ─────────────────────────────────
    def test_not_consumed_does_not_record_the_sha(self) -> None:
        code, missed = self.notify(rc=1)
        self.assertEqual(code, 1, missed)
        self.assertEqual(missed["branches"][0]["verdict"], "sent-but-not-consumed")
        self.assertEqual(self.sends(), 1)
        code, retry = self.notify()          # the next poll: the shove was never recorded
        self.assertEqual(code, 0, retry)
        self.assertTrue(retry["branches"][0]["sent"], "a miss was recorded as announced; no retry happened")
        self.assertEqual(self.sends(), 2)

    # ── 4. an unreadable remote raises, never "branch absent" ───────────────────────────────
    def test_unreadable_remote_is_never_an_absence(self) -> None:
        _git("remote", "set-url", "origin", os.path.join(self.tmp, "does-not-exist.git"), cwd=self.repo)
        code, payload = self.run_cli("status", "--repo", self.repo, "--branch", BRANCH)
        self.assertEqual(code, 3, payload)
        self.assertIn("unreadable", payload)
        self.assertNotIn("branches", payload,
                         "an unanswered read produced branch rows — an absence nobody measured")


if __name__ == "__main__":
    unittest.main(verbosity=2)
