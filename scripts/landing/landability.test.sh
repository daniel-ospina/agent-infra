#!/usr/bin/env bash
# scripts/landing/landability.test.sh — the regression pin for scripts/landing/landability.py.
#
# WHY THIS EXISTS (P2, fresh review of #1550). The module shipped with "the runs above are the
# verification" — but two of the four defects a fresh review found were PURE-FUNCTION defects that
# a handful of synthetic inputs would have caught, and the runs exercised only the live-API path:
#
#   1. `check_state`'s name sets mixed `None` (an unnamed run, which `newest_per_app_and_name`
#      deliberately supports) with a str, and `sorted()` raised TypeError — a crash in the one tool
#      a merge-duty lane runs to decide whether it may land.
#   2. `parse_ndjson` silently dropped a line it could not parse, so a truncated check surface lost
#      that run; if the dropped line was the only red, the verdict fell through to `AT` — a false
#      "checks clear".
#   3. `merge_base_of` returned "" on a failed read and the caller turned it into a REPOINT,
#      inviting a re-review of content that had not moved.
#   4. `record_binding` reported `diff-changed` for a diff it never measured (a draft/not-open PR).
#
# Every assertion below is about an OBSERVABLE: the returned value, or the named failure raised.
# Nothing here needs the network, a checkout, or `gh`.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PYTHON="${PYTHON:-python3}"

if ! command -v "$PYTHON" >/dev/null 2>&1; then
  echo "⚠ landability.test.sh: no $PYTHON — cannot run (this is a NAMED skip, not a pass)" >&2
  exit 2
fi

"$PYTHON" - "$DIR/landability.py" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("landability", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

ok = 0


def ck(cond, label, detail=""):
    global ok
    if cond:
        ok += 1
        print(f"  ✅ {label}")
    else:
        print(f"  ❌ {label}{(' — ' + str(detail)) if detail else ''}")
        raise SystemExit(1)


# (1) an UNNAMED run beside a named one is a supported shape, not a crash
runs = [
    {"id": 2, "name": None, "status": "in_progress", "conclusion": None, "app": {"slug": "gh"}},
    {"id": 1, "name": "build", "status": "in_progress", "conclusion": None, "app": {"slug": "gh"}},
]
try:
    _g, in_flight, failed, untested, not_tested = m.check_state(runs)
    ck("build" in in_flight, "check_state: a named in-flight run is reported", in_flight)
    ck(
        any(s.startswith("<unnamed:") for s in in_flight),
        "check_state: an UNNAMED in-flight run is attributable, not a TypeError",
        in_flight,
    )
except TypeError as exc:  # the exact defect this pins
    ck(False, "check_state: unnamed + named runs must not raise", exc)

# (2) a line we cannot read is an ABSTENTION, never an absent check
for bad in ('{"id":1}\nnot json\n', "null\n", '{"id":1}\n"x"\n'):
    try:
        m.parse_ndjson(bad)
    except m.Failure:
        ck(True, f"parse_ndjson: {bad.splitlines()[-1]!r} raises a NAMED failure")
    else:
        ck(False, f"parse_ndjson: {bad.splitlines()[-1]!r} was silently dropped")
ck(m.parse_ndjson('{"id":1}\n\n{"id":2}\n') == [{"id": 1}, {"id": 2}],
   "parse_ndjson: well-formed lines (and a blank one) still parse")

# (1b) EVERY name set, not just in_flight: `not_tested` (neutral/skipped) and `untested`
# (cancelled/stale) are separate sets, and a partial fix left the same TypeError in one of them
# (caught by VGATE on this change). One unnamed + one named run per conclusion class.
for concl in ("in_progress", "skipped", "cancelled", "neutral", "failure"):
    runs = [
        {"id": 2, "name": None, "status": "completed" if concl != "in_progress" else "in_progress",
         "conclusion": None if concl == "in_progress" else concl, "app": {"slug": "gh"}},
        {"id": 1, "name": "build", "status": "completed" if concl != "in_progress" else "in_progress",
         "conclusion": None if concl == "in_progress" else concl, "app": {"slug": "gh"}},
    ]
    try:
        res = m.check_state(runs)
    except TypeError as exc:
        ck(False, f"check_state: unnamed+named {concl} run must not raise", exc)
    # ⛔ THE ASSERTION CONSUMES THE RESULT (P2, fresh review): an unconditional `ck(True, …)` is a
    # no-op that cannot fail, so it would keep ticking if the call above were dropped in a refactor
    # — and it was 5 of the 17 assertions quoted as evidence of coverage. Shape-check the tuple.
    ck(
        len(res) == 5
        and all(isinstance(x, list) for x in res)
        and any(str(n).startswith("<unnamed:") for n in (res[1] + res[2] + res[3] + res[4])),
        f"check_state: unnamed+named {concl} runs are attributable in every name set",
        res,
    )

# (3) an unreadable merge base RAISES; it is never reported as a repoint
real = m.gh_text
m.gh_text = lambda argv, d: (1, "", "HTTP 502 from the API")
try:
    m.merge_base_of("o/r", "main", "a" * 40, ".")
except m.Failure as exc:
    ck("could not read the merge base" in str(exc),
       "merge_base_of: an unreadable read names the read it could not take", exc)
else:
    ck(False, "merge_base_of: an unreadable read must not answer ''")
finally:
    m.gh_text = real
m.gh_text = lambda argv, d: (0, "f" * 40 + "\n", "")
ck(m.merge_base_of("o/r", "main", "a" * 40, ".") == "f" * 40,
   "merge_base_of: a successful read returns the sha")
m.gh_text = real

# (4) an UNMEASURED diff is not a changed diff
rec = {"verdict": "clean", "head_sha": "a" * 40, "diff_sha256": "b" * 64}
ck(m.record_binding(rec, "c" * 40, "") == "NEEDS-REVIEW(diff-unmeasured)",
   "record_binding: a diff that was never measured is a NAMED abstention")
ck(m.record_binding(rec, "c" * 40, "b" * 64) == "CARRY",
   "record_binding: a byte-identical diff still carries")
ck(m.record_binding(rec, "c" * 40, "d" * 64) == "NEEDS-REVIEW(diff-changed)",
   "record_binding: a genuinely different diff still reads changed")
ck(m.record_binding(rec, "a" * 40, "") == "AT",
   "record_binding: a head match is AT without needing the diff")

# (5) a record that parses to a NON-OBJECT is an abstention, never a traceback (P2, fresh review):
# `main()` catches only Failure, and bulk.py catches only Failure too, so an AttributeError here
# aborted a whole batch. Exercised through read_record() with a real file in a temp HOME.
import tempfile, os, json as _json
_tmp = tempfile.mkdtemp()
os.makedirs(os.path.join(_tmp, ".pi", "agent", "reviews"), exist_ok=True)
with open(os.path.join(_tmp, ".pi", "agent", "reviews", "1.json"), "w") as _fh:
    _json.dump([], _fh)          # array-shaped legacy record: parses, but is not an object
_old_home = os.environ.get("HOME")
os.environ["HOME"] = _tmp
try:
    rec, path = m.read_record("daniel-ospina/agent-infra", 1)
    ck(rec is None and path is not None,
       "read_record: a non-object record is an ABSTENTION (never a crash)", (rec, path))
    ck(m.record_binding(rec, "c" * 40, "b" * 64) == "NEEDS-REVIEW(no-record)",
       "record_binding: an unreadable record reads as no-record, not an AttributeError")
finally:
    if _old_home is None:
        os.environ.pop("HOME", None)
    else:
        os.environ["HOME"] = _old_home

# (5b) the record's FIELDS are coerced, not trusted (P2, fresh review): a hand-edited legacy record
# with a non-string head_sha / diff_sha256 must abstain, never raise AttributeError (which main()
# does not catch, so bulk.py aborted a whole batch).
ck(m.record_binding({"verdict": "clean", "head_sha": 12345, "diff_sha256": "b" * 64},
                    "a" * 40, "b" * 64) == "CARRY",
   "record_binding: a non-string head_sha does not crash, and does not match the head")
ck(m.record_binding({"verdict": "clean", "head_sha": "c" * 40, "diff_sha256": 999},
                    "a" * 40, "b" * 64) == "NEEDS-REVIEW(no-diff-identity)",
   "record_binding: a non-string digest is an abstention (at a non-matching head)")
# (5c) the PRINTER is the last unguarded read of the same field class (P1, fresh review):
# `report()` sliced `head_sha` directly, so the record blessed by the assertion above computed a
# correct CARRY verdict and then raised TypeError — exit 1 with a traceback, on the tool a
# merge-duty lane runs to decide whether it may land. Printing must not be able to crash.
_res = {"pr": "1", "repo": "o/r", "state": "OPEN", "draft": False, "head": "a" * 40,
        "branch": "b", "base": "main", "mergeable": "MERGEABLE", "merge_state": "CLEAN",
        "record": {"verdict": "clean", "head_sha": 12345, "diff_sha256": 999,
                   "merge_base_sha": {"not": "a string"}, "reviewed_at": "t"},
        "record_file": "/x/1.json", "live_diff": "b" * 64, "checks_total": 1,
        "in_flight": [], "failed": [], "untested": [], "not_tested": [],
        "base_repointed": False, "binding": "CARRY", "verdict": "CARRY"}
import io, contextlib
_buf = io.StringIO()
try:
    with contextlib.redirect_stdout(_buf):
        m.report(_res)
    ck("record: verdict=clean" in _buf.getvalue(),
       "report(): a non-string record field is coerced, not sliced", _buf.getvalue()[:120])
except Exception as exc:
    ck(False, "report(): a non-string record field must not crash", f"{type(exc).__name__}: {exc}")

# (6) `check()`'s PRECEDENCE LADDER — the fail-open guard the tool actually runs (P2, fresh review):
# `elif not runs: BLOCKED(checks-unmeasured)` is the only arm that stops an EMPTY check surface from
# falling through to the record binding, i.e. to `AT` on a head nobody tested. It was unpinned: a
# reorder that dropped it left every assertion green. These stub the read layer, so no network.
import types

PR = {"state": "OPEN", "isDraft": False, "headRefOid": "a" * 40, "baseRefName": "main",
      "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "headRefName": "b"}
_rec = {"verdict": "clean", "head_sha": "a" * 40, "diff_sha256": "b" * 64}

def run_check(*, pr=None, runs="", diff=b"diff --git a/x b/x\n+1\n", record=_rec, bytes_rc=0,
              merge_base=None, base_tip=None, base_tip_rc=0, calls=None):
    saved = (m.gh_text, m.gh_bytes, m.read_record, m.normalize)
    prj = dict(PR, **(pr or {}))

    def _gh_text(argv, d):
        if calls is not None:
            calls.append(list(argv))
        if argv[:2] == ["pr", "view"]:
            return (0, __import__("json").dumps(prj), "")
        # `merge_base_of` reads `compare/<base>...<head>`; without this arm the stub below would
        # hand it the CHECK-RUN surface and the two reads would be indistinguishable (P2, fresh
        # review: the base-repointed arm of the ladder was unpinnable for exactly that reason).
        if merge_base is not None and any("compare/" in str(x) for x in argv):
            return (0, merge_base + "\n", "")
        # `base_tip_committed_at` reads `repos/<repo>/commits/<base>`. Same reason as the arm
        # above: it must be distinguishable from the check-run surface, or the supersession
        # answer would be computed from a check-run body.
        # ⛔ `/check-runs` lives under `repos/<repo>/commits/<head>/` TOO, so this arm must exclude
        # it or the check-run surface itself is answered as a base-tip timestamp.
        if base_tip is not None and any(
            str(x).startswith("repos/") and "/commits/" in str(x) and "check-runs" not in str(x)
            for x in argv
        ):
            return (base_tip_rc, base_tip + "\n", "")
        if any("check-runs" in str(x) for x in argv):
            _jq = argv[argv.index("--jq") + 1] if "--jq" in argv else ""
            if "total_count" in _jq:
                _j = __import__("json")
                _items = [_j.loads(l) for l in runs.splitlines() if l.strip()]
                return (0, _j.dumps({"total_count": len(_items), "check_runs": _items}) + "\n", "")
        return (0, runs, "")

    m.gh_text = _gh_text
    m.gh_bytes = lambda argv, d: types.SimpleNamespace(returncode=bytes_rc, stdout=diff, stderr=b"")
    m.read_record = lambda repo, n: (record, "/home/x/.pi/agent/reviews/1.json")
    m.normalize = lambda raw, n: raw
    try:
        return m.check(1, "o/r", ".", "/fake/diff-normalize.py")
    finally:
        m.gh_text, m.gh_bytes, m.read_record, m.normalize = saved

# (6b) truncated / bool total_count REST check-runs MUST raise Failure (fail-closed, #4747).
for _bad_label, _bad_payload in [
    ("short page (total_count > len)", '{"total_count": 2, "check_runs": [{"id": 1, "name": "t", "status": "completed", "conclusion": "success"}]}\n'),
    ("bool total_count", '{"total_count": true, "check_runs": [{"id": 1, "name": "t", "status": "completed", "conclusion": "success"}]}\n'),
]:
    _saved = (m.gh_text, m.gh_bytes, m.read_record, m.normalize)
    def _bad_gh(argv, d, _bp=_bad_payload):
        if argv[:2] == ["pr", "view"]:
            return (0, __import__("json").dumps(PR), "")
        return (0, _bp, "")
    m.gh_text = _bad_gh
    m.gh_bytes = lambda argv, d: types.SimpleNamespace(returncode=0, stdout=b"diff --git a/x b/x\n+1\n", stderr=b"")
    m.read_record = lambda repo, n: (_rec, "/home/x/.pi/agent/reviews/1.json")
    m.normalize = lambda raw, n: raw
    try:
        m.check(1, "o/r", ".", "/fake/diff-normalize.py")
        ck(False, f"check(): {_bad_label} MUST raise Failure")
    except m.Failure:
        ck(True, f"check(): {_bad_label} raises Failure (fail-closed)")
    finally:
        m.gh_text, m.gh_bytes, m.read_record, m.normalize = _saved

# an EMPTY check surface must never read as clean, even with a matching record and a matching diff
r = run_check(runs="")
ck(r["verdict"] == "BLOCKED(checks-unmeasured)",
   "check(): an EMPTY check surface is BLOCKED(checks-unmeasured), never AT", r["verdict"])
# a RED check outranks an in-flight one, and both are named
r = run_check(runs='{"id":1,"name":"t","status":"completed","conclusion":"failure"}\n'
                    '{"id":2,"name":"u","status":"in_progress","conclusion":null}\n')
ck(r["verdict"].startswith("BLOCKED(checks-failed)"), "check(): a failed check outranks in-flight", r["verdict"])
ck(r["failed"] == ["t"] and r["in_flight"] == ["u"],
   "check(): the failed and in-flight sets are both reported", (r["failed"], r["in_flight"]))
# DRAFT outranks a conflict, and a conflict outranks a clean surface
r = run_check(pr={"isDraft": True, "mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY"})
ck(r["verdict"] == "BLOCKED(draft)", "check(): draft outranks merge-conflict", r["verdict"])
r = run_check(pr={"mergeable": "CONFLICTING", "mergeStateStatus": "DIRTY"})
ck(r["verdict"] == "BLOCKED(merge-conflict)", "check(): a conflict blocks", r["verdict"])

# ⛔ THE THREE UNPINNED LADDER ARMS (P2, fresh review). The four cases above leave `untested`,
# `not-tested` and `base-repointed` unconstrained: a regression that moved the `untested` arm BELOW
# the record binding would report a head whose newest attempt is `cancelled` as `AT`/`CARRY` — a
# false clear, the class this file exists to defend — with every assertion above still green.
# (a) `cancelled`/`stale` ran but exercised nothing → BLOCKED, never a clear
r = run_check(runs='{"id":1,"name":"t","status":"completed","conclusion":"cancelled"}\n')
ck(r["verdict"] == "BLOCKED(checks-untested)",
   "check(): a cancelled head is BLOCKED(checks-untested), never AT", r["verdict"])
# (b) `skipped`/`neutral` are green for TREE HEALTH and credit nothing in the rail's vocabulary —
# deliberately NOT a blocking reason (blocking on them would refuse every PR, not the vacuous ones).
r = run_check(runs='{"id":1,"name":"t","status":"completed","conclusion":"skipped"}\n')
ck(r["verdict"] == "AT",
   "check(): a skipped job does NOT block a head-bound record", r["verdict"])
# (c) a base repoint leaves every head-bound check green while the certified diff is not the diff
# that would merge, so it must outrank the (empty) check surface.
r = run_check(
    runs="",
    record={"verdict": "clean", "head_sha": "a" * 40, "diff_sha256": "b" * 64,
            "merge_base_sha": "e" * 40},
    merge_base="f" * 40,
)
ck(r["verdict"] == "BLOCKED(base-repointed)",
   "check(): base-repointed outranks checks-unmeasured", r["verdict"])
# a 2xx body that is NOT a diff must not be hashed and reported as "changed"
try:
    run_check(diff=b'{"message":"Not Found"}')
except m.Failure as exc:
    ck("no diff entry boundary" in str(exc),
       "check(): a 2xx NON-DIFF body is a NAMED failure, never diff-changed", exc)
else:
    ck(False, "check(): a 2xx non-diff body was hashed as content")

# (7) A RED PRODUCED AGAINST A BASE THAT HAS SINCE MOVED IS REPORTED, NEVER UPGRADED TO A VERDICT
# (measured 2026-11-30: #4261's `pipeline-compliance` red started at 03:26, before `main`'s tip at
# 20:13 — and no re-run can mint a missing review record, so a first version of this that changed the
# verdict to `...-at-superseded-base` and printed "a re-run is the remedy, not a fix to this PR" was
# inverted for the one PR whose real blocker it named. The partition is a FACT about WHEN a run
# started; it is not an attribution of WHY it failed, and it never moves the verdict.)
#
# The PURE function first, because every ordering decision lives there and needs no stubs:
sup, live, meas = m.partition_reds_by_base(
    [{"name": "t", "started_at": "2026-11-30T11:01:48Z"}], "2026-11-30T20:13:39Z")
ck(meas is True and sup == ["t"] and live == [],
   "partition_reds_by_base: a red started before the base moved is listed as such", (sup, live, meas))
sup, live, meas = m.partition_reds_by_base(
    [{"name": "t", "started_at": "2026-11-30T20:57:48Z"}], "2026-11-30T20:13:39Z")
ck(meas is True and sup == [] and live == ["t"],
   "partition_reds_by_base: a red started AFTER the base moved is NOT in the superseded list", (sup, live))
# ⛔ THE BOUNDARY IS THE MUTANT'S TARGET: `<=` instead of `<` would call a run that started at the
# exact instant the base landed "superseded", and no other assertion in this file would notice.
sup, live, meas = m.partition_reds_by_base(
    [{"name": "t", "started_at": "2026-11-30T20:13:39Z"}], "2026-11-30T20:13:39Z")
ck(sup == [] and live == ["t"],
   "partition_reds_by_base: EQUAL timestamps land on the not-superseded side (the `<=` mutant's target)", (sup, live))
# a MIXED set is partitioned, never collapsed — this is the #4261 shape (stale shards + a live gate)
sup, live, meas = m.partition_reds_by_base(
    [{"name": "shard", "started_at": "2026-11-30T03:26:15Z"},
     {"name": "gate", "started_at": "2026-11-30T20:57:48Z"}], "2026-11-30T20:13:39Z")
ck(sup == ["shard"] and live == ["gate"],
   "partition_reds_by_base: a MIXED set is partitioned, not collapsed", (sup, live))
# ⛔ NO MEASUREMENT IS NEVER A CLAIM: a null/unparseable start or an unreadable base time must not
# put anything in the superseded list. A null `started_at` is what a QUEUED attempt looks like.
sup, live, meas = m.partition_reds_by_base([{"name": "t", "started_at": None}], "2026-11-30T20:13:39Z")
ck(sup == [] and live == ["t"] and meas is True,
   "partition_reds_by_base: a NULL start time is not evidence of staleness", (sup, live))
sup, live, meas = m.partition_reds_by_base([{"name": "t", "started_at": "not-a-timestamp"}], "2026-11-30T20:13:39Z")
ck(sup == [] and live == ["t"], "partition_reds_by_base: an unparseable start is not evidence either", (sup, live))
sup, live, meas = m.partition_reds_by_base([{"name": "t", "started_at": "2026-11-30T11:01:48Z"}], None)
ck(sup == [] and live == [] and meas is False,
   "partition_reds_by_base: no readable base time ⇒ measured=False and NOTHING claimed", (sup, live, meas))
ck(m.parse_gh_ts("2026-11-30T20:13:39Z") is not None and m.parse_gh_ts("") is None
   and m.parse_gh_ts(None) is None and m.parse_gh_ts(12345) is None,
   "parse_gh_ts: a bare `Z` parses; empty/None/non-str do not")

# …then the wiring through `check()`, so the ladder is pinned and not just the helper:
# ⛔ THE VERDICT IS UNCHANGED BY THE PARTITION. This is the assertion that would have caught the
# first version: a stale red is still `BLOCKED(checks-failed)`, so no consumer reads a new word and
# no report advises a remedy the timestamps cannot prove.
RED_OLD = '{"id":1,"name":"t","status":"completed","conclusion":"failure","started_at":"2026-11-30T11:01:48Z"}\n'
r = run_check(runs=RED_OLD, base_tip="2026-11-30T20:13:39Z")
ck(r["verdict"] == "BLOCKED(checks-failed)",
   "check(): a red that started before the base moved does NOT change the verdict", r["verdict"])
ck(r["checks_base"][0] == ["t"] and r["checks_base"][1] == [],
   "check(): …it is reported on `checks-base` instead", r["checks_base"])
RED_NEW = '{"id":1,"name":"t","status":"completed","conclusion":"failure","started_at":"2026-11-30T20:57:48Z"}\n'
r = run_check(runs=RED_NEW, base_tip="2026-11-30T20:13:39Z")
ck(r["checks_base"][0] == [] and r["checks_base"][1] == ["t"],
   "check(): a red that started after the base moved lands in the second list", r["checks_base"])
# ⛔ AN UNREADABLE BASE TIP — driven through the rc!=0 arm, not by leaving the stub unarmed (P2, fresh
# review: the unarmed stub falls through to the CHECK-RUN body, so it proved only that a check-run
# JSON is not a timestamp, and deleting `if rc != 0: return None` left every assertion green).
r = run_check(runs=RED_OLD, base_tip="2026-11-30T20:13:39Z", base_tip_rc=1)
ck(r["verdict"] == "BLOCKED(checks-failed)" and r["checks_base"] == ([], [], False),
   "check(): an UNREADABLE base tip (rc!=0) ⇒ measured=False, nothing claimed, no Failure",
   (r["verdict"], r["checks_base"]))
# ⛔ `status == "completed"` IS LOAD-BEARING (P3, fresh review: the predicate was unpinned, so it
# could be dropped with the suite green — and one in-flight attempt would inject a null `started_at`
# and silently disable the partition).
r = run_check(runs='{"id":1,"name":"t","status":"in_progress","conclusion":null}\n'
                    '{"id":2,"name":"u","status":"completed","conclusion":"failure","started_at":"2026-11-30T11:01:48Z"}\n',
              base_tip="2026-11-30T20:13:39Z")
# ⛔ BOTH BUCKETS ARE ASSERTED. Asserting only `[0] == ["u"]` left the predicate deletable: with it
# removed the in-flight `t` lands in the SECOND bucket and `[0]` is still `["u"]`, so the row passed
# (measured by the fresh review). `[1] == []` is what makes an admitted in-flight attempt red.
ck(r["checks_base"][0] == ["u"] and r["checks_base"][1] == [],
   "check(): an IN-FLIGHT attempt is not admitted to EITHER bucket (the completed predicate)",
   r["checks_base"])
# ⛔ COST CONTROL: the base-tip read is ONE call, and ONLY when there is a red. A green surface has no
# base-relative question to ask, so it must not pay it (this runs on every census row).
_base_reads = lambda cs: sum(1 for a in cs if any(
    str(x).startswith("repos/") and "/commits/" in str(x) and "check-runs" not in str(x) for x in a))
calls = []
run_check(runs=RED_OLD, base_tip="2026-11-30T20:13:39Z", calls=calls)
ck(_base_reads(calls) == 1, "check(): exactly ONE base-tip read when there is a red", calls)
calls = []
run_check(runs='{"id":1,"name":"t","status":"completed","conclusion":"success","started_at":"2026-11-30T11:01:48Z"}\n',
          base_tip="2026-11-30T20:13:39Z", calls=calls)
ck(_base_reads(calls) == 0,
   "check(): ZERO base-tip reads on a green surface (the census must not pay it)", calls)
# ⛔ `report()` MUST NOT KeyError on a result dict built without `checks_base` (P3, fresh review) —
# `report` is the print boundary this file hardens repeatedly, and every sibling read uses `.get`.
import io as _io
import contextlib as _ctx
_res = {"pr": 1, "repo": "o/r", "state": "OPEN", "draft": False, "mergeable": "MERGEABLE",
        "merge_state": "BLOCKED", "head": "a" * 40, "branch": "b", "base": "main", "record": None,
        "record_file": None, "live_diff": "c" * 64, "checks_total": 1, "in_flight": [],
        "failed": ["t"], "untested": [], "not_tested": [], "base_repointed": False,
        "binding": "NEEDS-REVIEW(no-record)", "verdict": "BLOCKED(checks-failed)"}
_buf = _io.StringIO()
with _ctx.redirect_stdout(_buf):
    m.report(_res)
ck("checks-base: UNMEASURED" in _buf.getvalue(),
   "report(): a result dict WITHOUT `checks_base` prints UNMEASURED, never KeyError", _buf.getvalue()[-200:])

# ⛔ THE MEASURED BRANCH — ⛔ THIS IS THE LINE THE PR EXISTS TO SHIP (P1, fresh review of #4274).
# Every assertion above tests `partition_reds_by_base`'s RETURN VALUE. None of them executed the
# one sentence the change adds to an operator's screen, so DELETING the whole `else:` print left the
# suite at 47/47 green — the deliverable was never executed by its own test. This block drives
# `report()` with a MEASURED partition and pins the printed sentence: the tip, BOTH field names, and
# each name inside the bucket the helper put it in (so a mutant that swaps the two lists reddens).
_res2 = dict(_res)
_res2["checks_base"] = (["bash-suites (4)"], ["pipeline-compliance"], True)
_res2["checks_base_tip"] = "2026-11-30T20:13:39Z"
_buf = _io.StringIO()
with _ctx.redirect_stdout(_buf):
    m.report(_res2)
_out = _buf.getvalue()
ck("checks-base: base-tip-committed=2026-11-30T20:13:39Z" in _out
   and "started-before-base-move=['bash-suites (4)']" in _out
   and "started-after-or-unknown=['pipeline-compliance']" in _out,
   "report(): a MEASURED partition prints the tip and BOTH buckets, each in the helper's own list",
   _out[-400:])
ck("UNMEASURED" not in _out,
   "report(): a MEASURED partition never also prints the UNMEASURED refusal", _out[-400:])
# ⛔ THE FALSE CLAIM IS PINNED AS ABSENT. "a red … can only be re-tested by a re-run" was wrong: a
# re-run replays the SAME merge commit (same `GITHUB_SHA`), so it re-measures the base that already
# moved and an inherited red survives it. The line must state that mechanism, not the old advice.
ck("can only be re-tested by a re-run" not in _out,
   "report(): the line does NOT claim a re-run re-tests the stale base (it cannot — same merge commit)",
   _out[-400:])
ck("a re-run replays THIS SAME merge commit" in _out,
   "report(): the line states the true mechanism — a re-run replays the same merge commit",
   _out[-400:])

# ⛔ FAIL-CLOSED AT THE PRINT BOUNDARY — the worst direction is excusing a real failure, so an
# UNMEASURED read must print the REFUSAL and never an empty partition (which reads as "none of my
# reds predate the move"). `checks_base_tip` is deliberately a REAL timestamp here: the branch must
# be chosen on `measured`, not on the tip being non-empty — that is the mutant this reddens.
_res3 = dict(_res)
_res3["checks_base"] = ([], [], False)
_res3["checks_base_tip"] = "2026-11-30T20:13:39Z"
_buf = _io.StringIO()
with _ctx.redirect_stdout(_buf):
    m.report(_res3)
_out = _buf.getvalue()
ck("UNMEASURED" in _out
   and "base-tip-committed=" not in _out
   and "started-before-base-move=" not in _out,
   "report(): an UNMEASURED read refuses — never an empty partition, even with a readable tip",
   _out[-400:])

# ⛔ ROUND 8 [P2]: `_load_surface_policy()` must serialize cold concurrent loads and never publish
# or leave a partially-executed module in `sys.modules`; failed `exec_module` must raise `Failure`.
import importlib.util as _ilu, sys as _sys, threading as _thr
for _trial in range(5):
    _sys.modules.pop("surface_policy", None)
    _bar = _thr.Barrier(8)
    _mods = []
    _errs = []
    _res_lock = _thr.Lock()
    def _worker():
        try:
            _bar.wait()
            _loaded = m._load_surface_policy()
            _has = hasattr(_loaded, "fetch_rest_check_runs") and hasattr(_loaded, "evaluate_surface_policy")
            with _res_lock:
                _mods.append((_loaded, _has))
        except Exception as _exc:
            with _res_lock:
                _errs.append(_exc)
    _threads = [_thr.Thread(target=_worker) for _ in range(8)]
    for _t in _threads:
        _t.start()
    for _t in _threads:
        _t.join()
    ck(not _errs and len(_mods) == 8 and all(_h for _, _h in _mods)
       and len({id(_mo) for _mo, _ in _mods}) == 1,
       f"_load_surface_policy(): concurrent cold load trial {_trial} returns one initialized module",
       (_errs, len(_mods)))

_sys.modules.pop("surface_policy", None)
_orig_spec_from_file = _ilu.spec_from_file_location
_missing_sp = os.path.join(_tmp, "does-not-exist-surface_policy.py")
try:
    _ilu.spec_from_file_location = lambda name, path, *a, **kw: _orig_spec_from_file(name, _missing_sp, *a, **kw)
    _exec_err = None
    try:
        m._load_surface_policy()
    except Exception as _exc:
        _exec_err = _exc
    ck(isinstance(_exec_err, m.Failure) and "surface_policy" not in _sys.modules,
       "_load_surface_policy(): failed exec_module raises Failure and leaves sys.modules clean",
       (_exec_err, "surface_policy" in _sys.modules))
finally:
    _ilu.spec_from_file_location = _orig_spec_from_file
_recovered = m._load_surface_policy()
ck(hasattr(_recovered, "fetch_rest_check_runs") and hasattr(_recovered, "evaluate_surface_policy"),
   "_load_surface_policy(): subsequent load succeeds cleanly after exec_module failure",
   _recovered)

# ⛔ ROUND 8 [P3]: missing headRefOid must raise Failure, not ConfigError from fetch_rest_check_runs.
_head_err = None
try:
    run_check(pr={"headRefOid": ""})
except Exception as _exc:
    _head_err = _exc
ck(isinstance(_head_err, m.Failure),
   "check(): missing headRefOid raises Failure (not ConfigError/ValueError)",
   (type(_head_err).__name__ if _head_err else None, str(_head_err)))

print(f"── landability.test.sh: {ok} assertions passed ──")
PY
