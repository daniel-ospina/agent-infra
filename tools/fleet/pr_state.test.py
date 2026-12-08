#!/usr/bin/env python3
"""tools/fleet/pr_state.test.py — the #2866 acceptance suite (HERMETIC: a stub `gh`, no network).

    python3 tools/fleet/pr_state.test.py              # the tests
    python3 tools/fleet/pr_state.test.py --mutations  # every rule, REVERTED (each must redden)
    python3 tools/fleet/pr_state.test.py --list       # what is pinned

WHY THE MUTATIONS RUN
---------------------
"Every rule gets a test that reddens when the rule is reverted" is a claim about the SUITE, and an
asserted claim is worth nothing (this repo has already shipped two artifacts that claimed mutation
evidence they did not have). `--mutations` writes a mutated copy of the module to a temp dir, runs
the paired test against it IN A SUBPROCESS, and reports a FAILURE when the test still passes: a
test that cannot catch its own defect is decoration. The real file is never modified.

WHAT IS PINNED, AND THE DEFECT EACH RULE PREVENTS
------------------------------------------------
  cancelled-not-red     a cancelled/stale check is NOT a failure. Most "red PRs" measured on
                        2026-10-26 were cancelled runs; calling one a failure spends a fixer and a
                        fresh CI pass on a healthy head.
  unknown-is-red        an undocumented — or null — conclusion is RED. An allow-list of known-bad
                        conclusions is the failure mode AGENTS.md names: an unnamed value must
                        never fall through a gap.
  newest-attempt        the newest attempt per group wins by check-run id, never by payload order
                        (a re-run ADDS a row; GitHub keeps both).
  group-by-workflow     two workflows sharing a job name are TWO groups, so one cannot mask the
                        other (measured in this repo: two `packaging-smoke` runs).
  empty-is-not-green    no check groups is NOREAD, never green.
  conflict-first        CONFLICTING outranks every check verdict.
  draft-first           a draft cannot merge, so nothing it runs can make it mergeable.
  close-stale           changed_files == 0.
  authority             the review requirement comes from the repo's own required checks; an
                        unreadable protection endpoint is an ABSTENTION, never "no review needed".
  attest-scopes         no record → REVIEW in a gate repo, and NOT a defect in a rail repo.
  at-head               attested at head + mergeable + no red → LAND.
  carry                 head moved, reviewed DIFF unchanged → LAND (the gate's own carried arm;
                        a rule that refused this would reverse a recorded decision).
  owes-review           head moved, diff CHANGED → WAIT with both shas, never LAND (#10104).
  diff-unreadable       a diff that could not be READ is a RETRY, not a re-review.
  short-sha             a short/partial recorded sha never binds a full head.
  marker-only           an attestation on the PR body but not in this box's store is NOT ready: the
                        rail's gate reads the store, so LAND here would be a false ready.
  flake-evidence        RERUN-FLAKE only on positive evidence — the same group PASSING on an earlier
                        attempt at the SAME head. `cancelled`/`stale` are non-red for the verdict but
                        are not passes, so they are not evidence (a "passed on an earlier attempt"
                        claim withholds a real red from repair: the fixer declines, the lander
                        waits). This arm used to accept them.
  flake-bound           a group that has already been retried is a defect, not another re-run.
  inherited-red         a red that main's head also carries is not this tree's to fix.
  suppress-in-flight    ONLY `queued` runs are cancelled; a run re-read as in_progress is never
                        cancelled (the measurement-artifact rule: re-measure at the moment of action).
  suppress-scope        only REVIEW / REPAIR-CONFLICT / FIX-RED rows are suppressed.
  suppress-ledger       every cancelled run id is recorded, and `--cancelled` prints its re-trigger.
  unreadable-board      an unreadable listing exits 2 — an unreadable board is never "no open PRs".
  pagination            `--paginate` emits one JSON object per PAGE; a two-page answer must not be
                        read as half a surface.
  no-check-surface      an empty (but READ) check surface is WAIT:no-check-surface and never LAND — and
                        it carries the empty surface's own reason, not "could not be read".
  in-flight             a surface with anything still running is WAIT:in-flight, never LAND. Together
                        with the arm above this is the last thing between "nothing read yet" and a
                        merge; neither was pinned when the reviewer found them.
  mergeable-unknown     a mergeability GitHub has not computed is a WAIT, never a guessed MERGEABLE.
  queued-unreadable     an unreadable queued-run inventory renders `?`, never `0` (the code's comment
                        claimed this; the code printed 0, which is also `--suppress`'s before= figure).
  action-needs-only     `--action` without `--only` REFUSES (exit 2): the row it would print belongs
                        to whichever PR sorts first in the whole table.
  empty-body-is-a-read-error
                        an EMPTY or TRUNCATED API body is a failed READ, never an empty surface (and
                        never an uncaught JSONDecodeError): `gh` exits 0 with no body when a token or
                        proxy eats the answer, which used to arrive as `[]` — the same reason a
                        genuinely check-free PR gets.
  suppress-unknown-queue
                        a `--suppress` pass that could enumerate NOTHING exits 2 and says so; it used
                        to report `cancelled=0` and exit 0 — a success signal for a pass that never
                        ran.
  workflow-listing-unreadable
                        a failed read of the head's RUN LISTING is a failed SURFACE read, never "no
                        workflow names": `{}` is the "nothing is named" answer, which puts every
                        attempt in its own `?unknown:<run>` group, so a job whose newest attempt
                        PASSED is reddened by an older failing one and a fixer is sent at a green head.
  authority-not-a-list  a branch-protection answer that is not a LIST is an ABSTENTION, never "no
                        required checks": `null`/a bare string parsed as an empty context list
                        classifies a review-GATED repo as `rail` and lets an unattested PR land. `[]`
                        stays `rail` (a legitimate "no required checks").
"""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE = os.path.join(HERE, "pr_state.py")
REPO = "daniel-ospina/tortoise"


def load_module():
    path = os.environ.get("PR_STATE_MODULE") or MODULE
    spec = importlib.util.spec_from_file_location("pr_state_under_test", path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


# ── the harness ───────────────────────────────────────────────────────────────────────────────
TESTS = []


def test(name):
    def deco(fn):
        TESTS.append((name, fn))
        return fn
    return deco


STUB = r'''#!/usr/bin/env python3
import json, os, re, sys
from urllib.parse import unquote
D = os.environ["PR_STATE_STUB_DIR"]
def jload(name, default=None):
    p = os.path.join(D, name)
    if not os.path.exists(p):
        if default is not None:
            return default
        sys.stderr.write("stub gh: no fixture %s\n" % name); sys.exit(1)
    with open(p) as f:
        return json.load(f)
def emit(obj):
    sys.stdout.write(obj if isinstance(obj, str) else json.dumps(obj)); sys.exit(0)
a = sys.argv[1:]
if a[:2] == ["pr", "list"]:
    limit = 100
    if "--limit" in a:
        limit = int(a[a.index("--limit") + 1])
    emit(jload("prs.json")[:limit])
if a[:2] == ["pr", "view"]:
    n = a[2]
    p = os.path.join(D, "view-%s.json" % n)
    emit(jload("view-%s.json" % n) if os.path.exists(p) else jload("view.json"))
if a and a[0] == "api":
    rest = [x for x in a[1:] if not x.startswith("-") and "/" in x]
    path = rest[-1] if rest else ""
    if "check-runs" in path:
        sha = re.search(r"/commits/([0-9a-f]+)/", path).group(1)
        pages = [x for x in os.listdir(D) if x.startswith("checks-%s." % sha)]
        if not pages:
            sys.stderr.write("stub gh: no check surface for %s\n" % sha); sys.exit(1)
        # one JSON object per page, exactly like `gh api --paginate`
        emit("".join(json.dumps(jload(p)) for p in sorted(pages)))
    if "actions/runs" in path and "status=queued" in path:
        page = re.search(r"[?&]page=(\d+)", path)
        page = page.group(1) if page else "1"
        p = "queued-%s.json" % page
        emit(jload(p) if os.path.exists(os.path.join(D, p)) else jload("queued-1.json"))
    if "actions/runs" in path and "head_sha=" in path:
        sha = re.search(r"head_sha=([0-9a-f]+)", path).group(1)
        emit(jload("runs-%s.json" % sha, {"total_count": 0, "workflow_runs": []}))
    m = re.search(r"actions/runs/(\d+)$", path)
    if m:
        emit(jload("run-%s.json" % m.group(1)))
    m = re.search(r"actions/runs/(\d+)/cancel$", path)
    if m:
        errp = os.path.join(D, "cancel-%s.err" % m.group(1))
        if os.path.exists(errp):
            sys.stderr.write(open(errp).read()); sys.exit(1)
        with open(os.path.join(D, "cancelled.log"), "a") as f:
            f.write(m.group(1) + "\n")
        emit({})
    if "git/ref/heads" in path:
        emit(jload("ref.json"))
    if "protection/required_status_checks" in path:
        emit(jload("contexts.json"))
    # ── the terminal arm's two surfaces (#2866 merged/closed arm) ──────────────────────────────
    if re.match(r"^repos/[^/?]+/[^/?]+$", path.rstrip("/")):
        emit(jload("repo.json", {"default_branch": "main"}))
    if "/pulls" in path and "state=closed" in path:
        branch = unquote(path.split("head=", 1)[1]) if "head=" in path else ""
        branch = branch.split(":", 1)[-1]
        key = branch.replace("/", "_")
        errp = os.path.join(D, "closed-%s.err" % key)
        if os.path.exists(errp):
            sys.stderr.write(open(errp).read()); sys.exit(1)
        emit(jload("closed-%s.json" % key, []))
    m = re.search(r"repos/[^/]+/[^/]+/pulls/(\d+)$", path)
    if m:
        errp = os.path.join(D, "pull-%s.err" % m.group(1))
        if os.path.exists(errp):
            sys.stderr.write(open(errp).read()); sys.exit(1)
        emit(jload("pull-%s.json" % m.group(1)))
    sys.stderr.write("stub gh: unhandled %r\n" % path); sys.exit(1)
sys.stderr.write("stub gh: unhandled argv %r\n" % a); sys.exit(1)
'''

RECORD_STUB = r'''#!/usr/bin/env bash
# stands in for `record-review.sh --print-diff-hash` (the ONE diff-identity implementation)
v="${PR_STATE_STUB_DIFF:-}"
if [ -z "$v" ] || [ "$v" = "FAIL" ]; then
  echo "record-review: the diff could not be read" >&2
  exit 3
fi
printf 'ok\t%s\n' "$v"
'''


class World:
    """One fixture world: a fake repo, a fake store, a fake ledger, a stub gh."""

    def __init__(self):
        self.dir = tempfile.mkdtemp(prefix="prstate-test-")
        self.store = os.path.join(self.dir, "reviews")
        self.ledger = os.path.join(self.dir, "state", "suppressed.jsonl")
        os.makedirs(self.store, exist_ok=True)
        self.stub = os.path.join(self.dir, "bin")
        os.makedirs(self.stub, exist_ok=True)
        gh = os.path.join(self.stub, "gh")
        with open(gh, "w") as f:
            f.write(STUB)
        os.chmod(gh, 0o755)
        rec = os.path.join(self.dir, "record-review.sh")
        with open(rec, "w") as f:
            f.write(RECORD_STUB)
        os.chmod(rec, 0o755)
        self.record_sh = rec
        self.main_sha = "a" * 40
        self.ref(self.main_sha)
        self.contexts(["ai-review-gate", "python-ci-gate"])
        self.queued([])
        self.diff("b" * 64)
        self.write("runs-%s.json" % self.main_sha, {"total_count": 0, "workflow_runs": []})

    # fixtures
    def write(self, name, obj):
        with open(os.path.join(self.dir, name), "w") as f:
            json.dump(obj, f)

    def prs(self, rows):
        self.write("prs.json", rows)

    def pr(self, number, head, mergeable="MERGEABLE", draft=False, files=3, body="",
           head_repo=REPO):
        row = {"number": number, "headRefOid": head, "headRefName": "b-%d" % number,
               "isDraft": draft, "mergeable": mergeable, "changedFiles": files, "body": body}
        if head_repo is not None:
            row["headRepository"] = {"nameWithOwner": head_repo}
        return row

    def view(self, obj):
        self.write("view.json", obj)

    def checks(self, sha, rows, split=False):
        """rows: (app, job, status, conclusion, id, run). `split` writes them as TWO pages."""
        runs = [{"name": job, "status": st, "conclusion": cc, "id": cid,
                 "app": {"slug": app},
                 "details_url": "https://github.com/x/actions/runs/%s/job/%s" % (run, cid)}
                for (app, job, st, cc, cid, run) in rows]
        if not split:
            self.write("checks-%s.1.json" % sha, {"total_count": len(runs), "check_runs": runs})
            return
        half = max(1, len(runs) // 2)
        self.write("checks-%s.1.json" % sha, {"total_count": len(runs), "check_runs": runs[:half]})
        self.write("checks-%s.2.json" % sha, {"total_count": len(runs), "check_runs": runs[half:]})

    def workflows(self, sha, mapping):
        self.write("runs-%s.json" % sha,
                   {"total_count": len(mapping),
                    "workflow_runs": [{"id": int(k), "name": v} for k, v in mapping.items()]})

    def queued(self, rows):
        """rows: (head_sha, run_id, workflow name)"""
        self.write("queued-1.json",
                   {"total_count": len(rows),
                    "workflow_runs": [{"id": rid, "head_sha": head, "name": name,
                                       "status": "queued", "event": "pull_request"}
                                      for (head, rid, name) in rows]})

    def queued_full(self, rows):
        """rows: dicts with head_sha / id / name / branch / repo / event (the terminal arm's fields).

        The terminal arm keys on the RUN's own (head repository, branch) AND binds the run to the
        proving PR by `head_sha` / `created_at`, so all four are fixture inputs — a fixture without
        them would make every row UNKEYABLE (or unprovable) and the arm would look correct while
        testing nothing. `created_at` defaults to the distant past, i.e. "predates every close".
        """
        self.write("queued-1.json",
                   {"total_count": len(rows),
                    "workflow_runs": [{"id": r["id"], "head_sha": r["head_sha"],
                                       "head_branch": r.get("branch", ""),
                                       "head_repository": {"full_name": r.get("repo", "")},
                                       "name": r.get("name", "CI"), "status": "queued",
                                       "created_at": r.get("created_at", "2025-01-01T00:00:00Z"),
                                       "event": r.get("event", "pull_request")}
                                      for r in rows]})

    def closed_pr(self, branch, number, state="MERGED", closed_at="2026-01-01T00:00:00Z",
                  head_repo=REPO, ref=None, append=False, head_sha=None):
        """Add a CLOSED/MERGED PR to the fixture the terminal arm reads, in REST `pulls` payload shape."""
        name = "closed-%s.json" % (ref if ref is not None else branch).replace("/", "_")
        rows = []
        if append and os.path.exists(os.path.join(self.dir, name)):
            with open(os.path.join(self.dir, name)) as f:
                rows = json.load(f)
        rows.append({"number": number, "state": "closed",
                     "merged_at": closed_at if state == "MERGED" else None,
                     "closed_at": closed_at,
                     "head": {"ref": branch if ref is None else ref,
                              "sha": head_sha if head_sha is not None else "0" * 40,
                              "repo": {"full_name": head_repo}}})
        self.write(name, rows)

    def closed_fail(self, branch, why="the pulls endpoint answered 500"):
        """Make the closed-PR read for `branch` FAIL, so the arm must keep those runs."""
        with open(os.path.join(self.dir, "closed-%s.err" % branch.replace("/", "_")), "w") as f:
            f.write(why + "\n")

    def pull(self, number, state="MERGED", closed_at="2026-01-01T00:00:00Z", head_repo=REPO,
             ref="fix/x", head_sha="1" * 40):
        """The single-PR `pulls/<n>` fixture the `refs/pull/<N>/*` read consumes."""
        self.write("pull-%d.json" % number, {
            "number": number, "state": "closed" if state != "OPEN" else "open",
            "merged_at": closed_at if state == "MERGED" else None,
            "closed_at": closed_at if state != "OPEN" else None,
            "head": {"ref": ref, "sha": head_sha, "repo": {"full_name": head_repo}}})

    def run_status(self, run_id, status):
        self.write("run-%s.json" % run_id, {"id": int(run_id), "status": status})

    def cancel_fails(self, run_id, why="gh: Cannot cancel a workflow run that is not in progress. (HTTP 409)"):
        """Make the cancel POST for `run_id` fail with the given `gh` stderr line."""
        with open(os.path.join(self.dir, "cancel-%s.err" % run_id), "w") as f:
            f.write(why + "\n")

    def ref(self, sha):
        self.write("ref.json", {"object": {"sha": sha}})

    def contexts(self, names):
        self.write("contexts.json", names)

    def no_contexts(self):
        p = os.path.join(self.dir, "contexts.json")
        if os.path.exists(p):
            os.unlink(p)

    def diff(self, value):
        self.stub_diff = value

    def record(self, pr, head, diff=None, repo=REPO, short=False):
        name = "%s-%s.json" % (repo.replace("/", "-"), pr)
        with open(os.path.join(self.store, name), "w") as f:
            json.dump({"pr": pr, "repo": repo, "head_sha": head,
                       "diff_sha256": self.stub_diff if diff is None else diff,
                       "verdict": "clean"}, f)

    # run
    def env(self):
        e = dict(os.environ)
        e.update({
            "PR_STATE_GH": os.path.join(self.stub, "gh"),
            "PR_STATE_STUB_DIR": self.dir,
            "PR_STATE_STUB_DIFF": self.stub_diff,
            "PR_STATE_REVIEWS": self.store,
            "PR_STATE_LEDGER": self.ledger,
            "PR_STATE_RECORD_SH": self.record_sh,
            "O": self.dir,
            "REVIEW_GATE": "ai-review-gate",
        })
        e.pop("PR_STATE_MODULE", None)
        return e

    def use(self):
        """Point the IN-PROCESS module at this world."""
        os.environ.update(self.env())

    def cli(self, *args):
        mod = os.environ.get("PR_STATE_MODULE") or MODULE
        env = self.env()                 # THIS world's fixtures, never a previous test's leftovers
        if os.environ.get("PR_STATE_MODULE"):
            env["PR_STATE_MODULE"] = os.environ["PR_STATE_MODULE"]
        p = subprocess.run([sys.executable, mod] + list(args), capture_output=True, text=True, env=env)
        return p.returncode, p.stdout, p.stderr

    def cancelled_ids(self):
        p = os.path.join(self.dir, "cancelled.log")
        if not os.path.exists(p):
            return []
        return [l.strip() for l in open(p) if l.strip()]

    def cleanup(self):
        shutil.rmtree(self.dir, ignore_errors=True)


def rows_of(w, *a, **k):
    w.use()
    return load_module().build_rows(REPO, **k if k else {"limit": 100})


def by_pr(rows):
    return {r["pr"]: r for r in rows}


def one(w, pr=7, **kw):
    w.prs([w.pr(pr, kw.pop("head", "1" * 40), **kw)])
    return by_pr(rows_of(w))[pr]


# ── the green surface: one green check group, resolvable workflow ─────────────────────────────
def green(w, sha="1" * 40, run="900", job="unit", app="github-actions", wf="Python CI"):
    w.checks(sha, [(app, job, "completed", "success", 11, run)])
    w.workflows(sha, {run: wf})


# ══════════════════════════════════════════════════════════════════════════════════════════════
@test("cancelled-not-red")
def _(M):
    """A cancelled check is NOT a failure — the measured 2026-10-26 misreading."""
    r = M.verdict([{"app": "a", "workflow": "W", "job": "j", "status": "completed",
                    "conclusion": "cancelled", "id": 1, "run": "9"}])
    assert r["verdict"] != "RED", r
    r2 = M.verdict([{"app": "a", "workflow": "W", "job": "j", "status": "completed",
                     "conclusion": "stale", "id": 1, "run": "9"}])
    assert r2["verdict"] != "RED", r2


@test("unknown-is-red")
def _(M):
    """Every conclusion outside the allow-list is RED — undocumented and null included."""
    for concl in ("weird-new-value", "", None):
        r = M.verdict([{"app": "a", "workflow": "W", "job": "j", "status": "completed",
                        "conclusion": concl, "id": 1, "run": "9"}])
        assert r["verdict"] == "RED", (concl, r)


@test("newest-attempt")
def _(M):
    """Newest attempt per group by id, not by payload order."""
    rows = [{"app": "a", "workflow": "W", "job": "j", "status": "completed",
             "conclusion": "success", "id": 99, "run": "9"},
            {"app": "a", "workflow": "W", "job": "j", "status": "completed",
             "conclusion": "failure", "id": 1, "run": "9"}]
    assert M.verdict(rows)["verdict"] == "GREEN", M.verdict(rows)
    rows.reverse()
    assert M.verdict(rows)["verdict"] == "GREEN", M.verdict(rows)


@test("group-by-workflow")
def _(M):
    """One workflow's green cannot mask another workflow's red on the same job name."""
    rows = [{"app": "a", "workflow": "one", "job": "packaging-smoke", "status": "completed",
             "conclusion": "success", "id": 50, "run": "1"},
            {"app": "a", "workflow": "two", "job": "packaging-smoke", "status": "completed",
             "conclusion": "failure", "id": 40, "run": "2"}]
    assert M.verdict(rows)["verdict"] == "RED", M.verdict(rows)


@test("empty-is-not-green")
def _(M):
    assert M.verdict([])["verdict"] == "NOREAD"


@test("conflict-first")
def _(M):
    w = World()
    try:
        w.prs([w.pr(7, "1" * 40, mergeable="CONFLICTING")])
        w.checks("1" * 40, [("github-actions", "unit", "completed", "failure", 1, "9")])
        w.workflows("1" * 40, {"9": "CI"})
        assert by_pr(rows_of(w))[7]["action"] == "REPAIR-CONFLICT"
    finally:
        w.cleanup()


@test("draft-first")
def _(M):
    w = World()
    try:
        w.prs([w.pr(7, "1" * 40, draft=True)])
        green(w, "1" * 40)
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:draft", r
    finally:
        w.cleanup()


@test("close-stale")
def _(M):
    w = World()
    try:
        w.prs([w.pr(7, "1" * 40, files=0)])
        green(w, "1" * 40)
        assert by_pr(rows_of(w))[7]["action"] == "CLOSE-STALE"
    finally:
        w.cleanup()


@test("authority")
def _(M):
    """An unreadable protection endpoint is an ABSTENTION — never 'no review needed'."""
    w = World()
    try:
        w.prs([w.pr(7, "1" * 40)])
        green(w, "1" * 40)
        w.no_contexts()
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:authority-unreadable", r
    finally:
        w.cleanup()


@test("attest-scopes")
def _(M):
    """Gate repo: no record is REVIEW. Rail repo: no record is not a defect."""
    w = World()
    try:
        w.prs([w.pr(7, "1" * 40)])
        green(w, "1" * 40)
        assert by_pr(rows_of(w))[7]["action"] == "REVIEW"
        w.contexts(["pipeline-compliance"])          # a rail repo
        assert by_pr(rows_of(w))[7]["action"] == "LAND"
    finally:
        w.cleanup()


@test("at-head")
def _(M):
    w = World()
    try:
        w.prs([w.pr(7, "1" * 40)])
        green(w, "1" * 40)
        w.record(7, "1" * 40)
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "LAND" and r["fidelity"] == "at-head", r
    finally:
        w.cleanup()


@test("carry")
def _(M):
    """Head moved, reviewed DIFF unchanged → LAND. The gate's own carried arm (recorded decision)."""
    w = World()
    try:
        w.prs([w.pr(7, "2" * 40)])
        green(w, "2" * 40)
        w.diff("c" * 64)
        w.record(7, "1" * 40, diff="c" * 64)
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "LAND" and r["fidelity"] == "carried", r
    finally:
        w.cleanup()


@test("owes-review")
def _(M):
    """Head moved, diff CHANGED → WAIT with both shas, never LAND (#10104)."""
    w = World()
    try:
        w.prs([w.pr(7, "2" * 40)])
        green(w, "2" * 40)
        w.diff("d" * 64)
        w.record(7, "1" * 40, diff="c" * 64)
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:owes-review", r
        assert "111111111111" in r["reason"] and "222222222222" in r["reason"], r["reason"]
    finally:
        w.cleanup()


@test("no-digest")
def _(M):
    """ABSENCE IS NOT IDENTITY: a record with no usable digest cannot bind a moved head."""
    f = M.fidelity({"head_sha": "1" * 40, "diff_sha256": ""}, "2" * 40, lambda: (True, "c" * 64))
    assert f["state"] == "owes-review", f
    f = M.fidelity({"head_sha": "1" * 40, "diff_sha256": "not-a-digest"}, "2" * 40,
                   lambda: (True, "c" * 64))
    assert f["state"] == "owes-review", f

    def must_not_read():
        raise AssertionError("the live diff was read for a record that carries no digest")
    assert M.fidelity({"head_sha": "1" * 40, "diff_sha256": ""}, "2" * 40, must_not_read)["state"] == "owes-review"


@test("diff-unreadable")
def _(M):
    """A diff that could not be READ is a RETRY — not a re-review."""
    w = World()
    try:
        w.prs([w.pr(7, "2" * 40)])
        green(w, "2" * 40)
        w.diff("FAIL")
        w.record(7, "1" * 40, diff="c" * 64)
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:diff-unreadable", r
    finally:
        w.cleanup()


@test("short-sha")
def _(M):
    """A short recorded sha cannot bind a full head, in either direction."""
    rec = {"head_sha": "abc1234", "diff_sha256": "c" * 64}
    f = M.fidelity(rec, "abc1234" + "f" * 33, lambda: (True, "c" * 64))
    assert f["state"] == "owes-review", f


@test("marker-only")
def _(M):
    """An attestation on the PR body is not in this box's store → never LAND."""
    w = World()
    try:
        head = "1" * 40
        body = "review recorded: reviews/7.json verdict=clean @ %s diff=%s (daniel-ospina/tortoise)" % (head, "c" * 64)
        w.prs([w.pr(7, head, body=body)])
        green(w, head)
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:attested-elsewhere", r
    finally:
        w.cleanup()


@test("marker-rail")
def _(M):
    """In a RAIL repo the review marker is informational: it must not block a green, mergeable PR.

    The rail posts its own head-bound evidence and its gate does not consume a review record, so an
    attestation that lives only on another box's store is not a reason to withhold LAND there.
    """
    w = World()
    try:
        head = "1" * 40
        body = "review recorded: reviews/7.json verdict=clean @ %s diff=%s (daniel-ospina/tortoise)" % (head, "c" * 64)
        w.prs([w.pr(7, head, body=body)])
        green(w, head)
        w.contexts(["pipeline-compliance"])          # rail authority: no review gate required
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "LAND", r
    finally:
        w.cleanup()


@test("flake-evidence")
def _(M):
    """RERUN-FLAKE needs the same group passing on an EARLIER attempt at the SAME head."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.record(7, head)
        w.workflows(head, {"900": "CI"})
        # attempt 1 PASSED, attempt 2 failed → flake
        w.checks(head, [("github-actions", "unit", "completed", "failure", 22, "900"),
                        ("github-actions", "unit", "completed", "success", 11, "900")])
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "RERUN-FLAKE", r
        # no earlier pass → an ordinary red, and a fixer is the right action
        w.checks(head, [("github-actions", "unit", "completed", "failure", 22, "900"),
                        ("github-actions", "unit", "completed", "failure", 11, "900")])
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "FIX-RED", r
        # ⛔ A CANCELLED EARLIER ATTEMPT IS NOT A PASS. `cancelled`/`stale` are non-red for the
        # VERDICT — that rule is untouched — but the claim RERUN-FLAKE prints is "PASSED on an
        # earlier attempt at this same head", and a group whose only other attempt was cancelled has
        # never been shown to work. Spending a re-run on it is a guess dressed as evidence, and both
        # consumers act on the answer: the fixer declines the head (pr-sickness.sh) and the lander
        # exits 11 WAITING instead of spending a FIX — a real red withheld from repair.
        w.checks(head, [("github-actions", "unit", "completed", "failure", 22, "900"),
                        ("github-actions", "unit", "completed", "cancelled", 11, "900")])
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "FIX-RED", r
        assert "passed on an earlier attempt" not in r["reason"], r
        w.checks(head, [("github-actions", "unit", "completed", "failure", 22, "900"),
                        ("github-actions", "unit", "completed", "stale", 11, "900")])
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "FIX-RED", r
        # ⛔ BOTH DIRECTIONS OF THE PAIR. `passing_attempt` is computed twice — on the row that opens
        # the group and on every later attempt — and `read_check_rows` preserves stream order, so an
        # earlier CANCELLED row can arrive FIRST. Pinning only the red-first order left the opening
        # arm unpinned (revert it alone and the suite stayed green while the action flipped to
        # RERUN-FLAKE), which is the same defect wearing the other row order.
        w.checks(head, [("github-actions", "unit", "completed", "cancelled", 11, "900"),
                        ("github-actions", "unit", "completed", "failure", 22, "900")])
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "FIX-RED", r
        assert "passed on an earlier attempt" not in r["reason"], r
    finally:
        w.cleanup()


@test("no-check-surface")
def _(M):
    """An empty — but successfully READ — check surface is WAIT:no-check-surface, never LAND.

    ⛔ This arm and `in-flight` are the two answers that stand between "nothing was read yet" and
    LAND. Deleting either used to leave the suite 26/26 green, so the PR's own claim ("every rule,
    reverted, must redden") did not cover them.
    """
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.record(7, head)
        w.checks(head, [])
        w.workflows(head, {})
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:no-check-surface", r
        # …and the reason is the EMPTY SURFACE's own, not the "could not be read" one: a surface that
        # was read and is empty must not be reported as unread (the reader would go looking for a
        # permissions problem that does not exist).
        assert "empty surface" in r["reason"], r
        # ⛔ THE OTHER DIRECTION, which is the one that costs a diagnosis: a surface that could NOT be
        # read must never borrow the empty-surface reason. Deleting `read_ok = False` used to leave
        # the suite green while the failed read was relabelled "empty surface" — a permissions/token
        # problem hidden behind "there is nothing there".
        os.remove(os.path.join(w.dir, "checks-%s.1.json" % head))
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:no-check-surface", r
        assert "could not be read" in r["reason"], r
        assert "empty surface" not in r["reason"], r
    finally:
        w.cleanup()


@test("in-flight")
def _(M):
    """A check surface with something still running is WAIT:in-flight, never LAND."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.record(7, head)
        w.checks(head, [("github-actions", "unit", "in_progress", "", 11, "900")])
        w.workflows(head, {"900": "CI"})
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:in-flight", r
        assert "in flight" in r["reason"], r
    finally:
        w.cleanup()


@test("mergeable-unknown")
def _(M):
    """A mergeability GitHub has not computed yet is a WAIT, never a guessed MERGEABLE."""
    ev = {"changed_files": 3, "is_draft": False, "mergeable": "UNKNOWN",
          "checks": {"verdict": "GREEN", "groups": 1, "red": [], "in_flight": 0, "reason": ""},
          "authority": "gate", "review_required": True, "attest": None,
          "fidelity": {"state": "absent", "detail": ""}}
    assert M.action_for(ev)[0] == "WAIT:mergeable-unknown", M.action_for(ev)
    # `null` is the same answer — the endpoint has not computed it, which is not "mergeable".
    ev["mergeable"] = None
    assert M.action_for(ev)[0] == "WAIT:mergeable-unknown", M.action_for(ev)


@test("queued-unreadable")
def _(M):
    """An UNREADABLE queue renders `?`, never `0` — the difference the code's own comment claims.

    The `0` is indistinguishable from a genuinely empty queue, and this table is the operator's only
    queue reading (its count is also `--suppress`'s `before=` figure).
    """
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        green(w, head)
        w.record(7, head)
        os.remove(os.path.join(w.dir, "queued-1.json"))     # the inventory read now fails
        rows = rows_of(w)
        assert rows and rows[0]["queued_known"] is False, rows
        table = M.render_table(rows, REPO)
        assert "? queued runs on ? PRs" in table, table
        assert "Q is UNKNOWN on every row, not 0" in table, table
        assert "\t0\t" not in table.splitlines()[-1], table
        # CONTROL: a queue that was READ and is empty still renders 0 (the arm is not "never count").
        w.queued([])
        rows = rows_of(w)
        assert rows[0]["queued_known"] is True, rows
        assert " 0 queued runs on 0 PRs" in M.render_table(rows, REPO), M.render_table(rows, REPO)
    finally:
        w.cleanup()


@test("empty-body-is-a-read-error")
def _(M):
    """An EMPTY or TRUNCATED body is a FAILED READ — never "this surface is empty".

    `gh` exits 0 with no body when a token/proxy layer eats the answer, and a body cut mid-object is a
    truncated read. Both used to arrive as `[]` (the same `empty surface` reason a genuinely
    check-free PR gets — a failed read dressed as "no checks configured") or as an uncaught
    `JSONDecodeError` (a traceback and exit 1 instead of the documented exit 2 + named reason).
    """
    d = tempfile.mkdtemp(prefix="prstate-body-")
    try:
        gh = os.path.join(d, "gh")
        body = os.path.join(d, "body")
        with open(gh, "w") as f:
            f.write('#!/usr/bin/env bash\ncat "$(dirname "$0")/body"\nexit 0\n')
        os.chmod(gh, 0o755)
        prev = os.environ.get("PR_STATE_GH")
        os.environ["PR_STATE_GH"] = gh
        try:
            for content, why in (("", "an EMPTY body"),
                                 ('{"total_count": 1, "check_runs": [{"id": 5', "a TRUNCATED body")):
                with open(body, "w") as f:
                    f.write(content)
                try:
                    got = M.gh_stream(["api", "repos/o/r/commits/abc/check-runs"])
                except M.ReadError as e:
                    assert "not JSON" in str(e) or "EMPTY" in str(e), e
                else:
                    raise AssertionError("%s was read as %r — a failed read must not look like an "
                                         "empty surface" % (why, got))
            # CONTROL: a readable page still returns its object (the arm is not "always raise").
            with open(body, "w") as f:
                f.write('{"total_count": 0, "check_runs": []}')
            assert M.gh_stream(["api", "repos/o/r/commits/abc/check-runs"]) == [
                {"total_count": 0, "check_runs": []}], "a readable page must still be read"
        finally:
            if prev is None:
                os.environ.pop("PR_STATE_GH", None)
            else:
                os.environ["PR_STATE_GH"] = prev
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("suppress-unknown-queue")
def _(M):
    """`--suppress` over an unreadable queue cancels nothing and SAYS SO (exit 2) — never `cancelled=0`, exit 0."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.checks(head, [("github-actions", "unit", "completed", "failure", 11, "900")])
        w.workflows(head, {"900": "CI"})
        os.remove(os.path.join(w.dir, "queued-1.json"))      # the inventory cannot be read
        rc, out, err = w.cli("--repo", REPO, "--suppress")
        assert rc == 2, (rc, out, err)
        assert "NOTHING was cancelled" in err, err
        assert w.cancelled_ids() == [], w.cancelled_ids()
        # ⛔ AND `--only` MUST TOO: it forces `terminal_err` to None (the arm is not applicable there),
        # so without the report setting `rc` that mode exited 0 over an inventory it never read.
        w.view(w.pr(7, head))
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--only", "7")
        assert rc == 2, (rc, out, err)
        assert "could not be read" in err, err
        # CONTROL: with a readable inventory the pass still runs and still exits 0.
        w.queued([(head, 4242, "CI")])
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--dry-run")
        assert rc == 0, (rc, out, err)
        assert "suppress (dry-run): PR #7" in out, out
    finally:
        w.cleanup()


@test("workflow-listing-unreadable")
def _(M):
    """A failed read of the head's RUN LISTING is a failed surface read, not "no workflow names".

    `resolve_workflows` used to answer `{}` on a read failure. `{}` is the "nothing is named" answer,
    which puts every ATTEMPT of a job in its own `?unknown:<run>` group — the newest attempt stops
    winning, so a job whose newest attempt PASSED is reddened by an older failing one and a fixer is
    dispatched at a green head (FIX-RED, a burned FIX round), while the reason attributes the newest
    verdict to the older run.
    """
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        green(w, head)
        w.record(7, head)
        # the run listing is the ONE read that fails (the stub cannot parse the fixture → rc 1)
        with open(os.path.join(w.dir, "runs-%s.json" % head), "w") as f:
            f.write("not json")
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:no-check-surface", r
        assert "could not be read" in r["reason"], r
    finally:
        w.cleanup()


@test("authority-not-a-list")
def _(M):
    """A protection answer that is not a LIST is an ABSTENTION, never "no required checks".

    `null`, a bare string, an HTML error page — all answer 200 and none of them is the documented
    payload. Reading them as an empty context list classifies a review-GATED repo as `rail`, drops
    `review_required`, and lets an unattested PR report LAND. `[]` is a legitimate "no required
    checks" and must keep answering `rail`.
    """
    for body in (None, "oops", {"unexpected": 1}):
        w = World()
        try:
            head = "1" * 40
            w.write("contexts.json", body)
            w.prs([w.pr(7, head)])
            green(w, head)
            r = by_pr(rows_of(w))[7]
            assert r["action"] == "WAIT:authority-unreadable", (body, r)
        finally:
            w.cleanup()
    # CONTROL: an empty LIST is "no required checks" — a rail repo, and no review record is owed.
    w = World()
    try:
        head = "1" * 40
        w.write("contexts.json", [])
        w.prs([w.pr(7, head)])
        green(w, head)
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "LAND", r
    finally:
        w.cleanup()


@test("action-needs-only")
def _(M):
    """`--action` without `--only` REFUSES: the row it would print is another PR's answer."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        green(w, head)
        w.record(7, head)
        rc, out, err = w.cli("--repo", REPO, "--action")
        assert rc == 2, (rc, out, err)
        assert "--only" in err, err
        assert out.strip() == "", out
        # CONTROL: with `--only` the seam still answers its one TSV row on exit 0. (`--only` reads the
        # PR with `gh pr view`, so that is the fixture this arm needs.)
        w.view(w.pr(7, head))
        rc, out, err = w.cli("--repo", REPO, "--action", "--only", "7")
        assert rc == 0, (rc, out, err)
        assert out.split("\t")[0] in ("LAND", "REVIEW"), out
    finally:
        w.cleanup()


@test("flake-bound")
def _(M):
    """A group already retried is a defect, not another re-run."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.record(7, head)
        w.workflows(head, {"900": "CI"})
        w.checks(head, [("github-actions", "unit", "completed", "failure", 33, "900"),
                        ("github-actions", "unit", "completed", "success", 22, "900"),
                        ("github-actions", "unit", "completed", "failure", 11, "900")])
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "FIX-RED" and "flaked" in r["reason"], r
    finally:
        w.cleanup()


@test("inherited-red")
def _(M):
    """A red that main's head also carries is not this tree's to fix."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.record(7, head)
        w.workflows(head, {"900": "drift-guard"})
        w.checks(head, [("github-actions", "drift-guard", "completed", "failure", 11, "900")])
        w.checks(w.main_sha, [("github-actions", "drift-guard", "completed", "failure", 5, "77")])
        w.workflows(w.main_sha, {"77": "drift-guard"})
        r = by_pr(rows_of(w))[7]
        assert r["action"] == "WAIT:inherited-red", r
    finally:
        w.cleanup()


@test("suppress-in-flight")
def _(M):
    """Only `queued` runs are cancelled: a run re-read as in_progress is NEVER cancelled."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.checks(head, [("github-actions", "unit", "completed", "success", 11, "900")])
        w.workflows(head, {"900": "CI"})
        w.queued([(head, "501", "CI"), (head, "502", "CI")])
        w.run_status("501", "queued")
        w.run_status("502", "in_progress")          # it started between the read and the cancel
        rc, out, err = w.cli("--repo", REPO, "--suppress")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == ["501"], w.cancelled_ids()
        assert "502" in out and "NOT cancelled" in out, out
    finally:
        w.cleanup()


@test("suppress-scope")
def _(M):
    """Only REVIEW / REPAIR-CONFLICT / FIX-RED heads are suppressed; a WAIT row keeps its CI."""
    w = World()
    try:
        h1, h2 = "1" * 40, "2" * 40
        w.prs([w.pr(7, h1), w.pr(8, h2)])
        green(w, h1)
        w.checks(h2, [("github-actions", "unit", "in_progress", None, 12, "901")])
        w.workflows(h2, {"901": "CI"})
        w.queued([(h1, "601", "CI"), (h2, "602", "CI")])
        w.run_status("601", "queued")
        w.run_status("602", "queued")
        w.diff("e" * 64)
        w.record(7, "3" * 40, diff="c" * 64)        # PR 7 is attested at another head → WAIT
        rows = by_pr(rows_of(w))
        assert rows[7]["action"] == "WAIT:owes-review", rows[7]
        assert rows[8]["action"] == "REVIEW", rows[8]
        rc, out, err = w.cli("--repo", REPO, "--suppress")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == ["602"], w.cancelled_ids()
    finally:
        w.cleanup()


@test("suppress-ledger")
def _(M):
    """Every cancelled run is recorded, and `--cancelled` prints its re-trigger command."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        green(w, head)
        w.queued([(head, "701", "CI")])
        w.run_status("701", "queued")
        rc, out, err = w.cli("--repo", REPO, "--suppress")
        assert rc == 0, (rc, err)
        with open(w.ledger) as f:
            led = [json.loads(l) for l in f if l.strip()]
        assert led and led[0]["run_id"] == "701" and led[0]["pr"] == 7, led
        rc, out, err = w.cli("--cancelled")
        assert rc == 0 and "gh run rerun 701" in out, out
    finally:
        w.cleanup()


@test("terminal-merged")
def _(M):
    """A queued run whose branch's PR is AFFIRMATIVELY MERGED is cancelled, recorded with the proving PR."""
    w = World()
    try:
        w.prs([])                                          # no open PR on that branch at all
        w.queued_full([{"head_sha": "1" * 40, "id": "801", "branch": "fix/gone", "repo": REPO}])
        w.run_status("801", "queued")
        w.closed_pr("fix/gone", 4242, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == ["801"], (w.cancelled_ids(), out, err)
        with open(w.ledger) as f:
            led = [json.loads(l) for l in f if l.strip()]
        assert led[0]["arm"] == "terminal" and led[0]["pr"] == 4242, led
        assert led[0]["pr_state"] == "MERGED" and "merged" in led[0]["reason"], led
        rc, out, err = w.cli("--cancelled")
        assert "NEVER (PR #4242 MERGED)" in out, out
        assert "gh run rerun 801" not in out, out              # ⛔ never re-trigger a terminal run
    finally:
        w.cleanup()


@test("terminal-closed")
def _(M):
    """A CLOSED (unmerged) PR is decisive too: the branch's work is terminal either way."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "1" * 40, "id": "802", "branch": "fix/abandoned", "repo": REPO}])
        w.run_status("802", "queued")
        w.closed_pr("fix/abandoned", 4243, state="CLOSED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == ["802"], (w.cancelled_ids(), out, err)
        with open(w.ledger) as f:
            led = [json.loads(l) for l in f if l.strip()]
        assert led[0]["pr_state"] == "CLOSED" and "pr-closed-unmerged" in led[0]["reason"], led
    finally:
        w.cleanup()


@test("terminal-open-current")
def _(M):
    """A run on an OPEN PR's current head is never touched by the terminal arm (the open arm owns it)."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        green(w, head)
        w.queued_full([{"head_sha": head, "id": "803", "branch": "b-7", "repo": REPO}])
        w.run_status("803", "queued")
        w.closed_pr("b-7", 4244, state="MERGED")          # a terminal PR on the SAME key — still not ours
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "open-pr-on-branch" in out, out
    finally:
        w.cleanup()


@test("terminal-main")
def _(M):
    """A run on the DEFAULT branch is never cancelled — main validates what shipped."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "2" * 40, "id": "804", "branch": "main", "repo": REPO,
                        "event": "push"}])
        w.run_status("804", "queued")
        w.closed_pr("main", 4245, state="MERGED")          # even with a "terminal PR" on the key
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "default-branch(main)" in out, out
    finally:
        w.cleanup()


@test("terminal-unkeyable")
def _(M):
    """UNKEYABLE keys are kept: no branch, a head repository that is not exactly owner/name, no PR at all."""
    w = World()
    try:
        w.prs([])
        w.queued_full([
            {"head_sha": "3" * 40, "id": "805", "branch": "", "repo": REPO},
            {"head_sha": "4" * 40, "id": "806", "branch": "fix/x", "repo": "not-a-repo-name"},
            {"head_sha": "5" * 40, "id": "807", "branch": "fix/no-pr", "repo": REPO},
            {"head_sha": "6" * 40, "id": "808", "branch": "fix/forked", "repo": REPO},
        ])
        for rid in ("805", "806", "807", "808"):
            w.run_status(rid, "queued")
        # a PR on the SAME branch whose head repository is a same-owner FORK — the REST filter is
        # owner-scoped, so it comes back; the re-key must drop it rather than alias it onto the key.
        w.closed_pr("fix/forked", 4246, state="MERGED", head_repo=REPO + "-fork")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "unkeyable" in out, out
        assert "absence is not evidence" in out, out                       # \"no PR in any state\"
    finally:
        w.cleanup()


@test("terminal-fork-run")
def _(M):
    """A run whose head repository is a FORK is kept, even with a merged PR on the matching branch."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "7" * 40, "id": "809", "branch": "patch-1",
                        "repo": "someone/tortoise"}])
        w.run_status("809", "queued")
        w.closed_pr("patch-1", 4247, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "foreign-head-repository" in out, out
    finally:
        w.cleanup()


@test("terminal-grace")
def _(M):
    """A PR closed inside the grace window proves nothing yet — a merge still finishing is not a supersession."""
    w = World()
    try:
        just_now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 5))
        w.prs([])
        w.queued_full([{"head_sha": "8" * 40, "id": "810", "branch": "fix/fresh", "repo": REPO}])
        w.run_status("810", "queued")
        w.closed_pr("fix/fresh", 4248, state="MERGED", closed_at=just_now)
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "grace" in out, out
    finally:
        w.cleanup()


@test("terminal-read-fail")
def _(M):
    """A closed-PR read that FAILS proves nothing: the branch's runs are kept and the reason is printed."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "9" * 40, "id": "811", "branch": "fix/unreadable", "repo": REPO}])
        w.run_status("811", "queued")
        w.closed_fail("fix/unreadable")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "closed-pr-read-failed" in out, out
    finally:
        w.cleanup()


@test("terminal-truncated")
def _(M):
    """A FULL page of closed PRs may be truncated, so it cancels nothing (fail-closed, not partial)."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "a" * 40, "id": "812", "branch": "fix/many", "repo": REPO}])
        w.run_status("812", "queued")
        for i in range(100):
            w.closed_pr("fix/many", 5000 + i, state="MERGED", append=True)
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "may be truncated" in out, out
    finally:
        w.cleanup()


@test("terminal-dispatch")
def _(M):
    """A `workflow_dispatch` run is a human act: kept even on a merged PR's branch."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "b" * 40, "id": "813", "branch": "fix/gone", "repo": REPO,
                        "event": "workflow_dispatch"}])
        w.run_status("813", "queued")
        w.closed_pr("fix/gone", 4249, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "workflow_dispatch" in out, out
    finally:
        w.cleanup()


@test("terminal-in-flight")
def _(M):
    """The terminal arm re-reads before cancelling: a run that has STARTED is never cancelled."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "c" * 40, "id": "814", "branch": "fix/gone", "repo": REPO}])
        w.run_status("814", "in_progress")
        w.closed_pr("fix/gone", 4250, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "NOT cancelled" in out, out
    finally:
        w.cleanup()


@test("terminal-population-truncated")
def _(M):
    """An open-PR listing that may be TRUNCATED disables the arm: an unlisted PR's head would look terminal."""
    w = World()
    try:
        w.prs([w.pr(7, "d" * 40), w.pr(8, "e" * 40)])
        w.queued_full([{"head_sha": "f" * 40, "id": "815", "branch": "fix/x", "repo": REPO}])
        w.run_status("815", "queued")
        w.closed_pr("fix/x", 4251, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only", "--limit", "2")
        assert rc == 2, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "DISABLED" in err and "not known complete" in err, err
    finally:
        w.cleanup()


@test("terminal-cancel-refused")
def _(M):
    """A REFUSED cancel is a SKIP, not a failed pass — and the run never vanishes from the accounting.

    Measured on tortoise 2026-12-07: three runs created 2026-11-05 still read `status=queued` 32 days
    later, but GitHub answers `409 Cannot cancel a workflow run that is not in progress`. Raising on
    that made the pass exit 2 AND dropped four runs out of its own output ("6 proven dead", two rows).
    """
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "d" * 40, "id": "816", "branch": "fix/gone", "repo": REPO}])
        w.run_status("816", "queued")
        w.cancel_fails("816")
        w.closed_pr("fix/gone", 4252, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, out, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "NOT cancelled" in out and "refused" in out and "816" in out, out
        assert "proven dead" in out and "1 proven dead" in out, out
    finally:
        w.cleanup()


@test("terminal-cancel-forbidden")
def _(M):
    """A PERMISSIONS failure is NOT a state refusal: it stays loud (exit 2), never a quiet skip."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "e" * 40, "id": "817", "branch": "fix/gone", "repo": REPO}])
        w.run_status("817", "queued")
        w.cancel_fails("817", why="gh: Must have admin rights to Repository. (HTTP 403)")
        w.closed_pr("fix/gone", 4253, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 2, (rc, out, err)
        assert "403" in err, err
        assert "817" in out, out                       # still accounted for, not dropped
    finally:
        w.cleanup()


@test("terminal-pull-ref")
def _(M):
    """`refs/pull/<N>/head` is read BY NUMBER: a merged PR's merge-ref run is cancelled, an open one is not.

    Without this arm that class is permanently undrainable — measured on tortoise 2026-12-07, three
    `refs/pull/15320/head` runs on a PR that had merged, refused for ever as "no PR in any state"
    because no PR's `head.ref` is literally `refs/pull/15320/head`.
    """
    w = World()
    try:
        w.prs([])
        w.queued_full([
            {"head_sha": "1" * 40, "id": "818", "branch": "refs/pull/15320/head", "repo": REPO,
             "event": "pull_request_target"},
            {"head_sha": "2" * 40, "id": "819", "branch": "refs/pull/15516/merge", "repo": REPO,
             "event": "pull_request_target"},
        ])
        for rid in ("818", "819"):
            w.run_status(rid, "queued")
        w.pull(15320, state="MERGED")
        w.pull(15516, state="OPEN")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == ["818"], (w.cancelled_ids(), out, err)
        assert "#15320 MERGED" in out, out
        assert "run 819" in out and "KEPT" in out, out
        # The OPEN PR must be refused as NOT TERMINAL — not merely fall through on a unreadable
        # timestamp, which would make the arm look correct while never proving the discrimination.
        assert "no merged or closed PR" in out, out
    finally:
        w.cleanup()


@test("terminal-fresh-push")
def _(M):
    """A PUSH AFTER the merge, on a head that is not the PR's head, is fresh work on a reused branch name.

    The class the P0 was reproduced on: `staging` (or `release/2.0`, or a `fix/x` pushed again after
    the merge) has a MERGED PR from months ago; the new push has no PR yet, so `(repo, branch)` alone
    would cancel a live run — and the ledger would mark it NEVER re-triggered while nothing re-creates
    it (the push already happened).
    """
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "9" * 40, "id": "820", "branch": "staging", "repo": REPO,
                        "event": "push", "created_at": "2026-06-01T00:00:00Z"}])
        w.run_status("820", "queued")
        w.closed_pr("staging", 1111, state="MERGED", closed_at="2026-01-01T00:00:00Z",
                    head_sha="0" * 40)
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "fresh work on a reusable branch name" in out, out
    finally:
        w.cleanup()


@test("terminal-pr-head-after-close")
def _(M):
    """A run created AFTER the close whose head IS the PR's head is still covered (the merge flush)."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "9" * 40, "id": "821", "branch": "fix/gone", "repo": REPO,
                        "created_at": "2026-12-08T00:00:00Z"}])
        w.run_status("821", "queued")
        w.closed_pr("fix/gone", 4254, state="MERGED", closed_at="2026-01-01T00:00:00Z",
                    head_sha="9" * 40)
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == ["821"], (w.cancelled_ids(), out, err)
        assert "IS the PR's head" in out, out
    finally:
        w.cleanup()


@test("terminal-open-branch-guard")
def _(M):
    """A SUPERSEDED head on a listed OPEN PR's branch stays kept — with and without `headRepository`.

    The second half is the fallback: a `gh` that does not return `headRepository` leaves every open
    key unbuildable, and without the bare-branch guard the arm would cancel that live branch's
    superseded run and ledger it `NEVER` re-triggered.
    """
    for with_repo in (True, False):
        w = World()
        try:
            open_head = "a" * 40
            w.prs([w.pr(8, open_head, head_repo=REPO if with_repo else None)])
            w.queued_full([{"head_sha": "c" * 40, "id": "950", "branch": "b-8", "repo": REPO}])
            w.run_status("950", "queued")
            w.closed_pr("b-8", 900, state="MERGED")
            rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
            assert rc == 0, (rc, err)
            assert w.cancelled_ids() == [], (with_repo, w.cancelled_ids(), out, err)
            assert "open-pr-on-branch" in out, (with_repo, out)
        finally:
            w.cleanup()


@test("terminal-disabled-exits-2")
def _(M):
    """A DISABLED arm exits 2 — a pass that could not read its population is never "nothing to do"."""
    w = World()
    try:
        w.prs([w.pr(7, "d" * 40), w.pr(8, "e" * 40)])
        w.queued([])
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only", "--limit", "2")
        assert rc == 2, (rc, out, err)
        assert "DISABLED" in err, err
    finally:
        w.cleanup()


@test("terminal-only-needs-a-population")
def _(M):
    """With `--only` the arm is NOT APPLICABLE: a `--suppress` pass skips it (rc 0), `--terminal-only` refuses."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.view(w.pr(7, head))
        green(w, head)
        w.queued([])
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--only", "7")
        assert rc == 0, (rc, out, err)
        assert "DISABLED" not in err, err
        # ⛔ A SKIPPED ARM MUST NOT PRINT THE ARM'S OWN ARITHMETIC: "0 proven dead, 0 refused (of N
        # queued run(s) read)" reads as "the arm examined the whole queue and declined", which is a
        # different fact from "the arm was never invoked".
        assert "NOT APPLICABLE" in out, out
        assert "proven dead" not in out, out
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only", "--only", "7")
        assert rc == 2, (rc, out, err)
        assert "cannot be combined with --only" in err, err
    finally:
        w.cleanup()


@test("terminal-unreadable-created-at")
def _(M):
    """An unreadable `created_at` cannot exclude "created after the close", so the run is KEPT."""
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "7" * 40, "id": "822", "branch": "fix/x", "repo": REPO,
                        "created_at": ""}])
        w.run_status("822", "queued")
        w.closed_pr("fix/x", 4255, state="MERGED", closed_at="2026-01-01T00:00:00Z",
                    head_sha="0" * 40)
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
        assert "created_at could not be read" in out, out
    finally:
        w.cleanup()


@test("terminal-json-arm-state")
def _(M):
    """`--json` says whether the arm RAN — an empty `proven_dead` is not the same fact as "it never ran".

    The fleet's orchestrator MCP server reads this mode, so a JSON body that cannot distinguish
    "ran, proved nothing dead" from "disabled" is the cycle-2 defect one surface over.
    """
    w = World()
    try:
        w.prs([w.pr(7, "d" * 40), w.pr(8, "e" * 40)])
        w.queued([])
        # (a) no --suppress at all: the arm was never invoked.
        rc, out, err = w.cli("--repo", REPO, "--json")
        assert rc == 0, (rc, err)
        body = json.loads(out)
        assert body["terminal_arm"]["ran"] is False, body["terminal_arm"]
        # (b) DISABLED (a possibly-truncated population): exit 2, and the reason is IN the JSON.
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--json", "--limit", "2")
        assert rc == 2, (rc, err)
        body = json.loads(out)
        arm = body["terminal_arm"]
        assert arm["ran"] is False and arm["disabled"], arm
        assert "not known complete" in arm["disabled"], arm
        # (c) NOT APPLICABLE (`--only`): exits 0, and the JSON says so rather than implying a pass.
        w.view(w.pr(7, "d" * 40))
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--json", "--only", "7")
        assert rc == 0, (rc, err)
        arm = json.loads(out)["terminal_arm"]
        assert arm["ran"] is False and arm["not_applicable"] is True and arm["disabled"] is None, arm
        # (d) THE ARM ACTUALLY RAN — otherwise a hardcoded `ran: False` would keep this test green
        # while the one consumer the field exists for reads every real drain as "skipped".
        w.prs([])
        w.queued_full([{"head_sha": "7" * 40, "id": "901", "branch": "fix/gone", "repo": REPO}])
        w.run_status("901", "queued")
        w.closed_pr("fix/gone", 4400, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--json", "--terminal-only")
        assert rc == 0, (rc, err)
        arm = json.loads(out)["terminal_arm"]
        assert arm["ran"] is True and arm["disabled"] is None and arm["not_applicable"] is False, arm
        assert [r["run_id"] for r in arm["proven_dead"]] == ["901"], arm
        # (e) A PREVIEW IS MARKED IN THE BODY. Dry-run entries are published under `suppressed` (they
        # are the would-be cancels), so without a top-level marker a consumer counts cancellations that
        # never happened and that `--cancelled` will never show.
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--json", "--terminal-only", "--dry-run")
        assert rc == 0, (rc, err)
        body = json.loads(out)
        assert body["dry_run"] is True and len(body["suppressed"]) == 1, body.get("suppressed")
        assert body["suppressed"][0]["dry_run"] is True, body["suppressed"][0]
    finally:
        w.cleanup()


@test("queued-inventory-truncated")
def _(M):
    """A queue larger than the page budget is a FAILED read, not the whole queue (fail-closed).

    Measured shape: `total_count: 1500` with a 10-page budget reported `known: true, queued_runs:
    1000` and an arm summary that read "examined the queue" — on exactly the queue-debt state this arm
    exists for, and while the module's other possibly-truncated read already raises on a full page.
    """
    w = World()
    try:
        w.prs([])
        w.write("queued-1.json", {"total_count": 1500,
                                  "workflow_runs": [{"id": 1000 + i, "head_sha": "%040d" % i,
                                                     "head_branch": "b-%d" % i,
                                                     "head_repository": {"full_name": REPO},
                                                     "name": "CI", "status": "queued",
                                                     "created_at": "2025-01-01T00:00:00Z"}
                                                    for i in range(100)]})
        rc, out, err = w.cli("--repo", REPO)
        assert rc == 0, (rc, err)
        assert "? queued runs on ? PRs" in out, out
        rc, out, err = w.cli("--repo", REPO, "--suppress")
        assert rc == 2, (rc, out, err)
        assert "partial queue" in err, err
        assert w.cancelled_ids() == [], w.cancelled_ids()
        # A dry run never reaches the post-pass re-read: the REASON must still be printed, and it must
        # be the cause (a budget), not the generic "could not be read".
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only", "--dry-run")
        assert rc == 2, (rc, out, err)
        assert "page budget" in err, err
        assert w.cancelled_ids() == [], w.cancelled_ids()
        # ...and the machine-readable surface carries it too.
        rc, out, err = w.cli("--repo", REPO, "--json")
        body = json.loads(out)
        assert body["queue"]["known"] is False and "page budget" in (body["queue"]["error"] or ""), body
        # A payload with NO total_count cannot confirm completeness either.
        w.write("queued-1.json", {"workflow_runs": [{"id": 7, "head_sha": "%040d" % 1,
                                                     "head_branch": "b", "name": "CI",
                                                     "head_repository": {"full_name": REPO}}]})
        rc, out, err = w.cli("--repo", REPO)
        assert "? queued runs on ? PRs" in out, out
        # A BOOLEAN total_count is not a count (`bool` is an `int` subclass, so `isinstance(tc, int)`
        # let a normalising proxy reopen the `or 0` hole: every completeness check went dead).
        for bad in (False, True):
            w.write("queued-1.json", {"total_count": bad,
                                      "workflow_runs": [{"id": 8, "head_sha": "%040d" % 1,
                                                         "head_branch": "b", "name": "CI",
                                                         "head_repository": {"full_name": REPO}}]})
            rc, out, err = w.cli("--repo", REPO)
            assert "? queued runs on ? PRs" in out, (bad, out)
    finally:
        w.cleanup()


@test("queued-total-churn")
def _(M):
    """A `total_count` that disagrees with its own page by one is CHURN, not truncation — measured live.

    GitHub answered `total_count: 13` with 12 rows (one run completed as the answer was built). Counting
    that as a failed read disabled BOTH arms on a healthy queue; a missing run is also the safe
    direction (it stays queued, so the next pass reads it).
    """
    w = World()
    try:
        w.prs([])
        w.write("queued-1.json", {"total_count": 13,
                                  "workflow_runs": [{"id": 4000 + i, "head_sha": "%040d" % i,
                                                     "head_branch": "b-%d" % i,
                                                     "head_repository": {"full_name": REPO},
                                                     "name": "CI", "status": "queued"}
                                                    for i in range(12)]})
        rc, out, err = w.cli("--repo", REPO, "--json")
        assert rc == 0, (rc, err)
        q = json.loads(out)["queue"]
        assert q["known"] is True and q["queued_runs"] == 12, q
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert "could not be read" not in err, err
    finally:
        w.cleanup()


@test("queued-short-page")
def _(M):
    """A SHORT page inside the budget is an incomplete read: a proxy clamping per_page must not pass.

    Measured shape: `per_page` clamped to 30, `total_count: 300` -> 90 rows returned with `known: true`;
    the budget test cannot see it, because 90 < 1000.
    """
    w = World()
    try:
        w.prs([])
        w.write("queued-1.json", {"total_count": 300,
                                  "workflow_runs": [{"id": 2000 + i, "head_sha": "%040d" % i,
                                                     "head_branch": "b-%d" % i,
                                                     "head_repository": {"full_name": REPO},
                                                     "name": "CI", "status": "queued"}
                                                    for i in range(30)]})
        rc, out, err = w.cli("--repo", REPO)
        assert rc == 0, (rc, err)
        # PARTIAL, and SAID SO: the count carries `+`, so a clamped page cannot be read as a complete
        # inventory. (It is neither a refusal — that disabled the arms on live churn — nor a silent
        # complete count, which understated a 90-run queue as 30.)
        assert "0+ queued runs on 0 PRs" in out, out
        rc, out, err = w.cli("--repo", REPO, "--json")
        q = json.loads(out)["queue"]
        assert q["known"] is True and q["partial"] is True, q
        assert q["queued_runs"] < q["total"] == 300, q
        # …and the runs that WERE read stay usable: a missing run is the safe direction.
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], w.cancelled_ids()
    finally:
        w.cleanup()


@test("queued-budget-override")
def _(M):
    """`PR_STATE_QUEUE_PAGES` is the remedy the refusal names, so raising it must actually work."""
    w = World()
    try:
        w.prs([])
        w.write("queued-1.json", {"total_count": 1500,
                                  "workflow_runs": [{"id": 3000 + i, "head_sha": "%040d" % i,
                                                     "head_branch": "b-%d" % i,
                                                     "head_repository": {"full_name": REPO},
                                                     "name": "CI", "status": "queued",
                                                     "created_at": "2025-01-01T00:00:00Z"}
                                                    for i in range(100)]})
        rc, out, err = w.cli("--repo", REPO)
        assert "? queued runs on ? PRs" in out, out           # default budget = 10 pages
        # DISTINCT pages: the same 100 rows served fifteen times would satisfy a row-count assertion
        # without proving the pagination advanced (review, cycle 9).
        for pg in range(1, 17):
            w.write("queued-%d.json" % pg, {"total_count": 1500,
                                            "workflow_runs": [{"id": pg * 1000 + i,
                                                               "head_sha": "%040d" % (pg * 100 + i),
                                                               "head_branch": "b-%d" % (i % 10),
                                                               "head_repository": {"full_name": REPO},
                                                               "name": "CI", "status": "queued",
                                                               "created_at": "2025-01-01T00:00:00Z"}
                                                              for i in range(100)]})
        os.environ["PR_STATE_QUEUE_PAGES"] = "16"
        try:
            rc, out, err = w.cli("--repo", REPO, "--json")
        finally:
            os.environ.pop("PR_STATE_QUEUE_PAGES", None)
        assert rc == 0, (rc, err)
        q = json.loads(out)["queue"]
        assert q["known"] is True and q["queued_runs"] == 1500, q
        # The MEASUREMENT the issue asks for must obey the same budget: a hard-wired 10-page re-read
        # reported `after=?` plus a refusal-shaped stderr line naming a knob the operator had just set.
        os.environ["PR_STATE_QUEUE_PAGES"] = "16"
        try:
            rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        finally:
            os.environ.pop("PR_STATE_QUEUE_PAGES", None)
        assert rc == 0, (rc, err)
        assert "could not be re-read" not in err, err
        assert "before=1500 after=1500" in out, out
    finally:
        w.cleanup()


@test("queued-unreadable-empty")
def _(M):
    """With NO open PRs an unreadable queue still renders `?`, never `0` — `all()` over no rows is vacuous.

    The state is not exotic: every PR merged (so `--state open` is empty) plus one transient/rejected
    `gh api …/actions/runs?status=queued` — i.e. exactly the state the merged/closed arm exists for.
    """
    w = World()
    try:
        w.prs([])                                        # no open PR → the vacuous-`all()` shape
        os.remove(os.path.join(w.dir, "queued-1.json"))   # …and the queue read now fails
        rc, out, err = w.cli("--repo", REPO)
        assert rc == 0, (rc, err)
        assert "? queued runs on ? PRs" in out, out
        assert "0 queued runs on 0 PRs" not in out, out
        assert "could not be read" in out, out
        # The machine-readable surface carries the same fact, or a consumer reads row_count 0.
        rc, out, err = w.cli("--repo", REPO, "--json")
        body = json.loads(out)
        assert body["queue"]["known"] is False and body["queue"]["queued_runs"] is None, body["queue"]
    finally:
        w.cleanup()


@test("dry-run-summary")
def _(M):
    """A DRY RUN never reports a cancellation, and never claims a ledger row it did not write.

    The would-be cancels ARE collected (so the per-run lines can print), so the summary — the line an
    operator greps — said `# suppressed N queued run(s); ledger: …` after a pass that sent no cancel
    POST and created no ledger file, and `--cancelled` then answered "nothing has been cancelled on
    this box". Only the arithmetic line was unlabelled; the per-run lines were already `(dry-run)`.
    """
    w = World()
    try:
        w.prs([])
        w.queued_full([{"head_sha": "6" * 40, "id": "902", "branch": "fix/gone", "repo": REPO}])
        w.run_status("902", "queued")
        w.closed_pr("fix/gone", 4401, state="MERGED")
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only", "--dry-run")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], w.cancelled_ids()
        assert "WOULD be suppressed" in out, out
        assert "# suppressed" not in out, out
        assert not os.path.exists(w.ledger), "a dry run wrote a ledger row"
        rc, led_out, err = w.cli("--cancelled")
        assert "nothing has been cancelled" in led_out, led_out
        # ⛔ THE OTHER DIRECTION: a REAL pass must print the real label. Without this half, an edit
        # that inverts/widens the condition (`if dry_run:` → `if True:`) ships a genuine drain that
        # reports itself as a preview — the operator reads "nothing was cancelled", never checks
        # `--cancelled`, and no re-trigger ever happens.
        rc, out, err = w.cli("--repo", REPO, "--suppress", "--terminal-only")
        assert rc == 0, (rc, err)
        assert "# suppressed 1 queued run(s)" in out, out
        assert "DRY RUN" not in out, out
        assert w.cancelled_ids() == ["902"], w.cancelled_ids()
    finally:
        w.cleanup()


@test("unnamed-head")
def _(M):
    """A PR row with NO head never claims queued runs whose head the API did not name (no `""` bucket).

    Reproduced pre-fix: a row with `headRefOid` absent and `mergeable: CONFLICTING` matched the `""`
    bucket and `--suppress` cancelled two runs on unrelated branches — the aliasing the terminal arm
    already refuses via UNKEYABLE.
    """
    w = World()
    try:
        w.prs([{"number": 7, "headRefName": "b-7", "isDraft": False, "mergeable": "CONFLICTING",
                "changedFiles": 3, "body": "", "headRepository": {"nameWithOwner": REPO}}])
        w.queued_full([{"head_sha": "", "id": "903", "branch": "stray", "repo": REPO},
                        {"head_sha": "", "id": "904", "branch": "other", "repo": REPO}])
        for rid in ("903", "904"):
            w.run_status(rid, "queued")
        r = by_pr(rows_of(w))[7]
        assert r["queued_runs"] == [], r
        rc, out, err = w.cli("--repo", REPO, "--suppress")
        assert rc == 0, (rc, err)
        assert w.cancelled_ids() == [], (w.cancelled_ids(), out, err)
    finally:
        w.cleanup()


@test("dry-run-needs-suppress")
def _(M):
    """`--dry-run` without `--suppress` is REFUSED, not silently ignored (the `--terminal-only` rule)."""
    w = World()
    try:
        w.prs([w.pr(7, "1" * 40)])
        w.queued([])
        rc, out, err = w.cli("--repo", REPO, "--dry-run")
        assert rc == 2, (rc, out, err)
        assert "--dry-run needs --suppress" in err, err
        assert "PR\tHEAD" not in out, out
    finally:
        w.cleanup()


@test("unreadable-board")
def _(M):
    """An unreadable listing exits 2 and prints NO table — never 'no open PRs'."""
    w = World()
    try:
        w.write("prs.json", [])                  # the stub answers `pr list` from this fixture…
        os.unlink(os.path.join(w.dir, "prs.json"))   # …and a MISSING fixture is a FAILED read
        rc, out, err = w.cli("--repo", REPO)
        assert rc == 2, (rc, out)
        assert "could not be made" in err, err
        assert "open PRs" not in out, out
    finally:
        w.cleanup()


@test("pagination")
def _(M):
    """`--paginate` emits one object per PAGE; two pages must be read as one surface."""
    w = World()
    try:
        head = "1" * 40
        w.prs([w.pr(7, head)])
        w.record(7, head)
        w.workflows(head, {"900": "CI", "901": "CI"})
        w.checks(head, [("github-actions", "a", "completed", "success", 11, "900"),
                        ("github-actions", "b", "completed", "failure", 12, "901")], split=True)
        r = by_pr(rows_of(w))[7]
        assert r["groups"] == 2, r
        assert r["action"] == "FIX-RED" and r["red_groups"] == ["CI/b"], r
    finally:
        w.cleanup()


# ── the mutations: (test, exact old text, exact new text, what reverting the rule looks like) ──
MUTATIONS = [
    ("cancelled-not-red",
     'NONRED = GREEN | {"cancelled", "stale"}', 'NONRED = GREEN',
     "a cancelled run is treated as a failure again"),
    ("unknown-is-red",
     'if g["conclusion"] in NONRED:\n            continue',
     'if g["conclusion"] in NONRED or g["conclusion"] not in ("failure", "timed_out", "action_required"):\n            continue',
     "conclusions become a known-bad allow-list, so an unnamed one falls through"),
    ("newest-attempt",
     'if cid >= g["id"]:', 'if False:',
     "the first row seen wins instead of the newest attempt by id"),
    ("group-by-workflow",
     'key = ((r.get("app") or "").strip(), workflow, (r.get("job") or "").strip())',
     'key = ((r.get("app") or "").strip(), "", (r.get("job") or "").strip())',
     "groups are keyed without the workflow, so one workflow masks another"),
    ("empty-is-not-green",
     'return {"verdict": "NOREAD", "groups": 0, "red": [], "in_flight": 0,',
     'return {"verdict": "GREEN", "groups": 0, "red": [], "in_flight": 0,',
     "an empty surface reads as green"),
    ("conflict-first",
     'if ev.get("mergeable") == "CONFLICTING":',
     'if ev.get("mergeable") == "CONFLICTING" and checks["verdict"] == "GREEN":',
     "a conflicting PR is only reported when its stale checks happen to be green"),
    ("draft-first",
     'if ev.get("is_draft"):', 'if False:',
     "a draft is routed to REVIEW/FIX-RED work that cannot make it mergeable"),
    ("close-stale",
     'if ev.get("changed_files") == 0:', 'if False:',
     "an empty diff is routed to review and CI"),
    ("authority",
     'if ev.get("authority") in (None, "unreadable"):', 'if False:',
     "an unreadable protection endpoint answers 'no review required'"),
    ("attest-scopes",
     'if review_required:', 'if False:',
     "a gate repo with no record is called ready"),
    ("at-head",
     'return "LAND", "attested %s + mergeable + no real red on %d groups" % (state, checks["groups"])',
     'return "WAIT:owes-review", "never land a ready PR"',
     "a fully attested, green, mergeable PR is refused (the over-block direction)"),
    ("carry", 'if got == digest:', 'if False:',
     "a moved head with an unchanged diff is refused (reverses the recorded carry decision)"),
    ("no-digest", '''    if not HEX64.match(digest):
        # ABSENCE IS NOT IDENTITY''', '''    if not HEX64.match(digest):
        return {"state": "at-head", "detail": "no digest, so assumed bound"}
    if False:
        # ABSENCE IS NOT IDENTITY''',
     "a record with no diff digest is assumed to bind the moved head"),
    ("diff-unreadable",
     'if fid["state"] == "diff-unreadable":', 'if False:',
     "an unreadable diff is reported as a changed diff (sends a lane to re-review)"),
    ("short-sha",
     'if not FULL_SHA.match(attested):', 'if False:',
     "a short recorded sha is allowed to bind a full head"),
    ("marker-only",
     'if review_required and att is not None and att.get("source") == "marker" \\',
     'if False and att.get("source") == "marker" \\',
     "an attestation recorded on another box reads as ready here"),
    ("marker-rail", 'if review_required and att is not None and att.get("source") == "marker" \\',
     'if att is not None and att.get("source") == "marker" \\',
     "a marker-only attestation blocks a rail repo that does not consume records at all"),
    ("flake-evidence",
     'flaked = [r for r in reds if r["passing_attempt"] and r["attempts"] < 3]',
     'flaked = [r for r in reds if r["attempts"] > 1]',
     "any red with more than one attempt is called a flake, with no evidence it ever passed"),
    ("flake-bound",
     'and r["attempts"] < 3', '',
     "a group that has already been retried gets another re-run, forever"),
    ("inherited-red",
     'if inherited and len(inherited) == len(reds):', 'if False:',
     "a fixer is dispatched at a red that main also carries"),
    ("suppress-in-flight",
     'if status != "queued":', 'if False:',
     "a run that has already STARTED is cancelled"),
    ("suppress-scope",
     'todo = [r for r in rows if r["action"] in SUPPRESS_ACTIONS]',
     'todo = [r for r in rows if True]',
     "every queued run is cancelled, including heads that are not about to change"),
    ("suppress-ledger",
     'fh.write(json.dumps(dict(c, repo=repo, ts=int(time.time()),',
     'fh.write(json.dumps(dict(ts=int(time.time()),',
     "the cancelled run id is not recorded, so re-trigger stops being mechanical"),
    ("unreadable-board",
     '''    except ReadError as e:
        # ⛔ AN UNREADABLE BOARD IS NOT AN EMPTY BOARD. Nothing is reported as "no open PRs".
        print("pr-state: the pass could not be made — %s" % e, file=sys.stderr)
        return 2''',
     '''    except ReadError as e:
        rows = []''',
     "an unreadable board is reported as a table with no PRs (exit 0)"),
    ("pagination",
     'obj, i = dec.raw_decode(out, i)',
     'obj, i = dec.raw_decode(out, i); items = [] if not items else items; break',
     "only the first page of a paginated read is used"),
    ("flake-evidence",
     '            if concl in GREEN:\n                g["passing_attempt"] = True',
     '            if concl in NONRED:\n                g["passing_attempt"] = True',
     "a CANCELLED earlier attempt counts as a pass, so a never-passing red is called a flake"),
    ("no-check-surface",
     '    if checks["verdict"] == "NOREAD":\n        return "WAIT:no-check-surface", checks["reason"]',
     '    if False:\n        return "WAIT:no-check-surface", checks["reason"]',
     "an empty check surface falls through to LAND (a missing check read as green)"),
    ("in-flight",
     '    if checks["verdict"] == "WAIT":',
     '    if False:',
     "a still-running check surface falls through to LAND"),
    ("mergeable-unknown",
     '    if ev.get("mergeable") in (None, "", "UNKNOWN"):',
     '    if False:',
     "an uncomputed mergeability is guessed into the merge path"),
    ("queued-unreadable",
     '        queued_by_head = None',
     '        queued_by_head = {}',
     "an unreadable queue renders as 0 queued runs (indistinguishable from an empty one)"),
    ("action-needs-only",
     '        if only is None:',
     '        if False:',
     "`--action` without `--only` answers with another PR's row"),
    ("no-check-surface",
     '    if read_ok:\n        # ⛔ A SURFACE THAT WAS READ AND IS EMPTY IS STILL `verdict([])`',
     '    if rows:\n        # ⛔ A SURFACE THAT WAS READ AND IS EMPTY IS STILL `verdict([])`',
     "an empty surface is reported as unread, so the reader chases a permissions problem"),
    ("flake-evidence",
     '"passing_attempt": (r.get("conclusion") or "").strip().lower() in GREEN,',
     '"passing_attempt": (r.get("conclusion") or "").strip().lower() in NONRED,',
     "the row that OPENS a group counts a cancelled attempt as a pass (same defect, other row order)"),
    ("no-check-surface",
     '            read_ok = False',
     '            read_ok = True',
     "a surface that could not be read is relabelled 'empty surface'"),
    ("queued-unreadable",
     '("%d" % len(with_q)) if queued_known else "?"',
     '("%d" % len(with_q))',
     "an unreadable inventory renders the PR count as a definite 0"),
    ("empty-body-is-a-read-error",
     '    if not (out or "").strip():\n        raise ReadError(',
     '    if False:\n        raise ReadError(',
     "an empty body is read as an empty surface (a failed read dressed as 'no checks configured')"),
    ("empty-body-is-a-read-error",
     '        except ValueError as e:',
     '        except ZeroDivisionError as e:',
     "a truncated body escapes as a JSONDecodeError traceback instead of a named ReadError"),
    ("suppress-unknown-queue",
     '        if not ctx.get("queued_known"):',
     '        if False:',
     "a suppression pass that could enumerate NOTHING reports success (cancelled=0, exit 0)"),
    ("queued-budget-override",
     '                after_runs, ainfo = read_queued_runs(repo, page_limit=ctx.get("queue_pages") or 10)',
     '                after_runs, ainfo = read_queued_runs(repo)',
     "the post-pass re-read ignores the page budget, so a raised knob still reports after=? and a refusal"),
    ("queued-inventory-truncated",
     '        if not isinstance(tc, int) or isinstance(tc, bool):',
     '        if not isinstance(tc, int):',
     "a BOOLEAN total_count passes the count check, so completeness cannot be confirmed and is not"),
    ("workflow-listing-unreadable",
     '"repos/%s/actions/runs?head_sha=%s&per_page=100" % (repo, sha)])\n    except ReadError:\n        return None',
     '"repos/%s/actions/runs?head_sha=%s&per_page=100" % (repo, sha)])\n    except ReadError:\n        return {}',
     "a failed run listing is read as 'nothing is named', so every attempt becomes its own group"),
    ("authority-not-a-list",
     '    elif not isinstance(ctx, list):',
     '    elif False:',
     "a non-list protection answer is read as 'no required checks', so a gated repo lands unattested"),
    ("workflow-listing-unreadable",
     '            if names is None:',
     '            if False:',
     "the evidence_for guard lets an unresolved workflow map through to the grouping"),
    # ── the MERGED/CLOSED arm (#2866) ────────────────────────────────────────────────────────
    ("terminal-merged",
     'got.append({"number": p.get("number"),\n                    "state": "MERGED" if p.get("merged_at") else "CLOSED",',
     'got.append({"number": p.get("number"),\n                    "state": "CLOSED" if p.get("merged_at") else "CLOSED",',
     "a merged PR is recorded as merely closed, losing the proof the ledger prints"),
    ("terminal-closed",
     '    label = "pr-merged" if decisive.get("state") == "MERGED" else "pr-closed-unmerged"',
     '    label = "pr-merged"',
     "a CLOSED (unmerged) PR is reported as merged"),
    ("terminal-open-current",
     '        if (r.get("head_sha") or "").lower() in open_heads or key in open_keys \\\n                or (r.get("branch") or "") in open_branches:',
     '        if False:',
     "the terminal arm judges branches that carry an OPEN PR (live work it must abstain on)"),
    ("terminal-main",
     '        if (r.get("branch") or "") == default_branch:',
     '        if False:',
     "a run on the DEFAULT branch is cancelled (main validates what shipped)"),
    ("terminal-unkeyable",
     '        if full != head_repo or ref != branch:\n            continue',
     '        if False:\n            continue',
     "an owner-scoped REST answer is aliased onto the key: a same-owner fork's PR decides our branch"),
    ("terminal-fork-run",
     '        if key[0] != repo_lc:',
     '        if False:',
     "a fork's run is judged by our repo's PRs"),
    ("terminal-grace",
     '    if age < grace_s:',
     '    if False:',
     "a PR closed seconds ago (a merge still finishing) is treated as a supersession"),
    ("terminal-read-fail",
     '            except ReadError as e:\n                unreadable[k] = str(e)',
     '            except ReadError as e:\n                prs_by_key[k] = [{"number": 0, "state": "MERGED", '
     '"closed_at": "2000-01-01T00:00:00Z"}]',
     "an UNREADABLE closed-PR answer is read as a merged PR, so its runs are cancelled"),
    ("terminal-truncated",
     '    if len(out) >= 100:',
     '    if False:',
     "a full page of closed PRs (possibly truncated) is accepted as proof"),
    ("terminal-dispatch",
     '        if (r.get("event") or "").strip().lower() == "workflow_dispatch":',
     '        if False:',
     "a human-dispatched run on a merged branch is cancelled"),
    ("terminal-in-flight",
     '            ok, why = cancel_run(repo, item["run_id"])',
     '            ok, why = True, "assumed still queued"',
     "the arm cancels on the STALE queue read instead of re-reading the run"),
    ("terminal-population-truncated",
     '    if not ctx.get("open_complete"):',
     '    if False:',
     "the arm acts on a possibly-truncated open-PR listing, so an unlisted PR's head looks terminal"),
    ("terminal-merged",
     '        if r.get("arm") == TERMINAL_ARM:',
     '        if False:',
     "`--cancelled` prints a RE-TRIGGER command for a merged PR's run"),
    ("terminal-cancel-refused",
     'if "(HTTP 409)" in msg or "Cannot cancel" in msg:',
     'if False:',
     "a refused cancel raises, so the pass fails and the run drops out of its own accounting"),
    ("terminal-cancel-forbidden",
     'if "(HTTP 409)" in msg or "Cannot cancel" in msg:',
     'if True:',
     "EVERY cancel failure is read as a state refusal, so a permissions problem is silenced"),
    ("terminal-cancel-forbidden",
     '            error = str(e)\n            skipped.append({"pr": item.get("pr"), "run_id": item["run_id"],',
     '            error = str(e)\n            return\n        if False:\n            skipped.append({"pr": item.get("pr"), "run_id": item["run_id"],',
     "an attempted cancel that failed is neither cancelled nor skipped (unaccounted work)"),
    ("terminal-pull-ref",
     '    m = PULL_REF.match((branch or "").strip())\n    if m:',
     '    m = PULL_REF.match((branch or "").strip())\n    if False:',
     "a `refs/pull/<N>/*` run is never readable by number, so merge-ref runs are undrainable"),
    ("terminal-pull-ref",
     '        if not (p.get("merged_at") or (p.get("state") or "").strip().lower() == "closed"):\n            return []',
     '        if False:\n            return []',
     "an OPEN PR's merge-ref run is treated as terminal"),
    # ── binding the run to the proving PR, and the arm's exit code (#2866 review P0/P1/P2) ────
    ("terminal-fresh-push",
     '            covered, why = run_proven_terminal(r, pr)',
     '            covered, why = True, ""',
     "a branch name alone proves a run dead, so a push after the merge is cancelled (live work)"),
    ("terminal-pr-head-after-close",
     '    if hs and ph and hs == ph:',
     '    if False:',
     "the run that IS the PR's head is refused once it postdates the close (a merge-flush run survives)"),
    ("terminal-merged",
     '    if run_ts <= close_ts:',
     '    if False:',
     "only an exact head match is covered, so every older run on the branch is kept"),
    ("terminal-unreadable-created-at",
     '    if run_ts is None:\n        return False,',
     '    if run_ts is None:\n        return True,',
     "an unreadable created_at is read as 'before the close', so the fresh-work class cannot be excluded"),
    ("terminal-open-branch-guard",
     '                or (r.get("branch") or "") in open_branches:',
     '                or False:',
     "without `headRepository` an open PR's superseded head is cancelled (the abstention disappears)"),
    ("terminal-disabled-exits-2",
     '            print("suppress: terminal arm DISABLED — %s" % terminal_err, file=sys.stderr)\n            rc = 2',
     '            print("suppress: terminal arm DISABLED — %s" % terminal_err, file=sys.stderr)',
     "a DISABLED arm exits 0, so a cron reads 'queue drained' over a pass that never ran"),
    ("terminal-only-needs-a-population",
     '    arm_ran = only is None and not terminal_err',
     '    arm_ran = not terminal_err',
     "a skipped arm prints the arm's own arithmetic, so \"examined nothing\" reads as \"declined everything\""),
    ("terminal-only-needs-a-population",
     '    if terminal_only and only is not None:',
     '    if False:',
     "`--terminal-only --only` silently cancels nothing instead of refusing"),
    ("terminal-json-arm-state",
     '                          "terminal_arm": {"ran": arm_ran,',
     '                          "terminal_arm": {"ran": True,',
     "`--json` reports an arm that ran for every pass, so a skipped/disabled arm reads as a clean one"),
    ("terminal-json-arm-state",
     '                                           "disabled": terminal_err,',
     '                                           "disabled": None,',
     "`--json` drops the DISABLED reason, so a consumer cannot tell an abstention from a clean pass"),
    ("terminal-json-arm-state",
     '        print(*a, file=sys.stderr if as_json else sys.stdout)',
     '        print(*a)',
     "`--suppress --json` mixes progress lines into stdout, so the JSON body cannot be parsed"),
    ("terminal-json-arm-state",
     '                          "terminal_arm": {"ran": arm_ran,',
     '                          "terminal_arm": {"ran": False,',
     "the JSON reports `ran: false` for every pass, so a real drain reads as a skipped arm"),
    ("queued-unreadable-empty",
     '    if queued_known is None:\n        queued_known = all(r.get("queued_known", True) for r in rows)',
     '    if True:\n        queued_known = all(r.get("queued_known", True) for r in rows)',
     "an EMPTY row set makes the queue flag vacuously known, so an unreadable queue renders 0"),
    ("queued-unreadable-empty",
     '                          "queue": {"known": ctx.get("queued_known"),',
     '                          "queue": {"known": True,',
     "the JSON claims the queue was read when it was not"),
    ("dry-run-summary",
     '            if dry_run:\n                print("# DRY RUN — %d run(s) WOULD be suppressed; nothing was cancelled and no ledger "',
     '            if False:\n                print("# DRY RUN — %d run(s) WOULD be suppressed; nothing was cancelled and no ledger "',
     "a dry run reports a cancel count under the real pass's label, so a preview reads as a drain"),
    ("dry-run-summary",
     '            if dry_run:\n                print("# DRY RUN — %d run(s) WOULD be suppressed; nothing was cancelled and no ledger "',
     '            if True:\n                print("# DRY RUN — %d run(s) WOULD be suppressed; nothing was cancelled and no ledger "',
     "a REAL drain labels itself as a preview, so the operator sees 'nothing was cancelled'"),
    ("unnamed-head",
     '    ev["queued"] = [q for q in ((queued_by_head or {}).get(head) or [])] if head else []',
     '    ev["queued"] = [q for q in ((queued_by_head or {}).get(head) or [])]',
     "an unnamed head is used as an identity key, so a row claims (and cancels) unrelated runs"),
    ("dry-run-needs-suppress",
     '    if dry_run and not suppress_flag:',
     '    if False:',
     "`--dry-run` without `--suppress` is a silent no-op, so a mistaken preview reads as a clean result"),
    ("terminal-json-arm-state",
     '                          "dry_run": dry_run,',
     '                          "dry_run": False,',
     "the JSON body has no dry-run marker, so a preview is counted as a drain"),
    ("queued-inventory-truncated",
     '    if page > page_limit and len(out) < total:',
     '    if False:',
     "a queue larger than the page budget is reported as the whole queue (a partial read dressed as complete)"),
    ("queued-total-churn",
     '    if page > page_limit and len(out) < total:',
     '    if len(out) < total:',
     "a total_count that differs from its own rows by one under churn DISABLES both arms on a healthy queue"),
    ("queued-short-page",
     '    return out, {"total": total, "partial": len(out) < total}',
     '    return out, {"total": total, "partial": False}',
     "a SHORT page is reported as a COMPLETE inventory, so a per_page-clamping proxy understates the queue"),
    ("suppress-unknown-queue",
     '            rc = 2      # ⛔ AND IT MUST SET THE EXIT CODE: `--only` forces `terminal_err` to None, so the',
     '            rc = 0      # ⛔ AND IT MUST SET THE EXIT CODE: `--only` forces `terminal_err` to None, so the',
     "an unreadable inventory exits 0 in `--only` mode (nothing enumerated, reported as a completed pass)"),
    ("queued-budget-override",
     '            pages = max(1, int(env("PR_STATE_QUEUE_PAGES") or 10))',
     '            pages = 10',
     "the refusal names a remedy that does nothing: the page budget is hard-wired"),
]


def run_selected(names=None):
    M = load_module()
    failures = 0
    for name, fn in TESTS:
        if names and name not in names:
            continue
        try:
            fn(M)
            print("ok   %s" % name)
        except AssertionError as e:
            failures += 1
            print("FAIL %s — %s" % (name, e))
        except Exception as e:                                   # noqa: BLE001
            failures += 1
            print("ERROR %s — %s: %s" % (name, type(e).__name__, e))
    return failures


def run_mutations():
    src = open(MODULE).read()
    bad = 0
    for (name, old, new, why) in MUTATIONS:
        if src.count(old) != 1:
            print("BAD MUTATION %-18s — the anchor appears %d times (must be exactly 1)" % (name, src.count(old)))
            bad += 1
            continue
        tmp = tempfile.mkdtemp(prefix="prstate-mut-")
        path = os.path.join(tmp, "pr_state.py")
        with open(path, "w") as f:
            f.write(src.replace(old, new, 1))
        env = dict(os.environ)
        env["PR_STATE_MODULE"] = path
        p = subprocess.run([sys.executable, os.path.abspath(__file__), "--only", name],
                           capture_output=True, text=True, env=env)
        if p.returncode == 0:
            print("FAIL mutation %-18s — the paired test still PASSED with the rule reverted (%s)" % (name, why))
            bad += 1
        else:
            print("ok   mutation %-18s — red, as it must be (%s)" % (name, why))
        shutil.rmtree(tmp, ignore_errors=True)
    return bad


def main(argv):
    args = argv[1:]
    if "--list" in args:
        for name, _ in TESTS:
            print(name)
        return 0
    if "--only" in args:
        return 1 if run_selected({args[args.index("--only") + 1]}) else 0
    failures = run_selected()
    print("\n%d test(s), %d failure(s)" % (len(TESTS), failures))
    if "--mutations" in args:
        print("\n── mutations ──")
        muts = run_mutations()
        total = len(MUTATIONS)
        print("\n%d mutation(s), %d not caught" % (total, muts))
        failures += muts
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
