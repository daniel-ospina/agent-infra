#!/usr/bin/env python3
"""tools/fleet/liveness.test.py — the #1178 acceptance suite.

64 tests with 137 paired mutations: every mutation re-
introduces the defect its test exists to catch, so "the test fails without the
fix" is an EXECUTED claim rather than an asserted one. Two prior artifacts in
this repo claimed mutation evidence they did not have; this file makes the
evidence mechanical. (These numbers are the measured ones, and they are DIGITS so
that `check_header_counts()` can hold every occurrence to the suite: the opening
sentence above, and the two command examples below. A count in a verification
artifact is a claim like any other.)
Seven of them pin the #1254 TURN-BOUNDARY rule:
``wedged`` requires positive evidence of an OPEN turn, so a turn-ended lane
is never a stall and a frozen lane with an unreadable boundary abstains. Two
more close cycle-1 review findings on that rule: a message carrying tool calls
is OPEN unless its stop reason discards them (on ``length`` pi fails those calls
and continues the turn, so it is OPEN), and a ``compaction`` as the last entry
abstains rather than letting the turn before it decide. T20 (#1272) closes the
other direction: `turn-ended` is an EXPLICIT terminal set, and a stopReason
outside it abstains on a call-free message (`turn-unknown:<value>`) instead of
defaulting to resting (a call-carrying message is decided by the call-carrying
rule first).

    python3 tools/fleet/liveness.test.py                # the 64 tests, green
    python3 tools/fleet/liveness.test.py --mutations     # each mutation, RED (137)

`--mutations` writes a mutated copy of the module (or of the identity library)
to a temp dir and runs the paired test against it in a subprocess — the real
file is never modified. A mutation whose paired test PASSES is reported as a
failure of the suite (a test that cannot catch its own defect is decoration).

Injected, never guessed:
  * LIVENESS_MODULE      — the module under test (default: ./liveness.py)
  * PI_PID_IDENTITY_LIB  — the probe CLI (default: ../../scripts/lib/pid-identity.sh)
"""

from __future__ import annotations

import contextlib
import dataclasses
import datetime
import importlib.util
import io
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
MODULE_PATH = os.path.normpath(os.path.join(HERE, "liveness.py"))
LIB_PATH = os.path.normpath(os.path.join(HERE, "..", "..", "scripts", "lib", "pid-identity.sh"))

os.environ.setdefault("PI_PID_IDENTITY_LIB", LIB_PATH)


def _load_module():
    path = os.environ.get("LIVENESS_MODULE") or MODULE_PATH
    spec = importlib.util.spec_from_file_location("fleet_liveness_under_test", path)
    mod = importlib.util.module_from_spec(spec)
    # Register BEFORE exec: dataclasses resolves string annotations through
    # sys.modules[cls.__module__] (a file-loaded module is otherwise absent).
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)  # type: ignore[union-attr]
    return mod


liv = _load_module()

# ── the clock and the bounds, expressed once ─────────────────────────────
M = 60 * 1000
H = 3600 * 1000
NOW_S = 1_789_000_000
NOW_MS = NOW_S * 1000
PROBE_EPOCH = 1_760_000_000
PROBE_LSTART = "Thu Sep 18 14:40:00 2026"


# ── tiny test runner (the suite is a script, not a pytest module) ────────
TESTS = []


def test(name):
    def deco(fn):
        TESTS.append((name, fn))
        return fn
    return deco


class Failure(AssertionError):
    pass


def check(cond, msg):
    if not cond:
        raise Failure(msg)


def C(pid, observed, kind="tag", start=None):
    return liv.Candidate(pid=pid, observed=observed, kind=kind, start_seconds=start)


def _iso(ms):
    """pi's entry-level `timestamp`: ISO-8601 UTC, millisecond precision."""
    return datetime.datetime.fromtimestamp(ms / 1000.0, datetime.timezone.utc) \
        .strftime("%Y-%m-%dT%H:%M:%S.") + "%03dZ" % (ms % 1000)


def ev(**kw):
    base = dict(sid="sid-1", now_ms=NOW_MS, jsonl_grew=False, jsonl_age_ms=H)
    base.update(kw)
    return liv.Evidence(**base)


# #1254 — the turn boundary. The exact entry shapes pi writes (measured over 426
# live session files), and the two Turn values the ladder distinguishes.
def entry(role, **msg):
    base = {"role": role}
    base.update(msg)
    return {"type": "message", "message": base}


def assistant_tooluse(*calls):
    return entry("assistant", stopReason="toolUse",
                 content=[{"type": "toolCall", "name": n, "id": i} for n, i in calls])


COMPLETE_TURN = liv.Turn(False, "turn-ended", "terminal stopReason=stop")
OPEN_TURN = liv.Turn(True, "turn-open:pending-tool-call", "unanswered bash(call_test)")


# ── the probe shim (a fake `ps` + `date`, mirroring the reaper's test shim) ──
PS_SHIM = """#!/usr/bin/env bash
[ "${1:-}" = "-axo" ] || exit 1
[ "@FAIL@" = "1" ] && exit 1
cat "@SOURCE@"
"""

DATE_SHIM = """#!/usr/bin/env bash
arg=""
for a in "$@"; do
    case "$a" in %*|+%s|-j|-f|-d) continue ;; esac
    arg="$a"
done
if [ "$arg" = "Sat Jan  1 00:00:00 2000" ]; then echo 946684800; exit 0; fi
hit="$(awk -F'\\t' -v k="$arg" '$1==k {print $2}' "@LOOKUP@" | head -1)"
[ -n "$hit" ] && { echo "$hit"; exit 0; }
exit 1
"""


def ps_row(pid, lstart=PROBE_LSTART, stat="S", cmd="/usr/local/bin/pi"):
    return "%d 1 %d ttys001 %s %s 1234 %s" % (pid, pid, lstart, stat, cmd)


@contextlib.contextmanager
def ps_env(rows, *, ps_fail=False, lookup=None):
    """Point PS_BIN/DATE_BIN at hermetic shims for the duration of the block."""
    d = tempfile.mkdtemp(prefix="liv-probe-")
    try:
        src = os.path.join(d, "ps-source")
        with open(src, "w", encoding="utf-8") as fh:
            fh.write("\n".join(rows) + ("\n" if rows else ""))
        ps = os.path.join(d, "ps")
        with open(ps, "w", encoding="utf-8") as fh:
            fh.write(PS_SHIM.replace("@FAIL@", "1" if ps_fail else "0").replace("@SOURCE@", src))
        os.chmod(ps, 0o755)
        look = os.path.join(d, "date.lookup")
        with open(look, "w", encoding="utf-8") as fh:
            for key, val in (lookup or {PROBE_LSTART: PROBE_EPOCH}).items():
                fh.write("%s\t%d\n" % (key, val))
        dt = os.path.join(d, "date")
        with open(dt, "w", encoding="utf-8") as fh:
            fh.write(DATE_SHIM.replace("@LOOKUP@", look))
        os.chmod(dt, 0o755)
        saved = {k: os.environ.get(k) for k in ("PS_BIN", "DATE_BIN")}
        os.environ["PS_BIN"] = ps
        os.environ["DATE_BIN"] = dt
        try:
            yield
        finally:
            for key, val in saved.items():
                if val is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = val
    finally:
        shutil.rmtree(d, ignore_errors=True)


@contextlib.contextmanager
def temp_store(payload):
    d = tempfile.mkdtemp(prefix="liv-store-")
    try:
        path = os.path.join(d, "pi-hook-sessions.json")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(payload if isinstance(payload, str) else json.dumps(payload))
        yield path, d
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ══════════════════════════════════════════════════════════════════════════
# T1 — pid reuse. The fence DEFEATS reuse: an unrelated process that inherited a
# dead session's pid is not its holder. (Spec §4.1 says "→ dead"; C1 says
# off-fence must ABSTAIN. This test implements C1 — the mandatory fix — and
# asserts "not a holder, never dead". See the report.)
# ══════════════════════════════════════════════════════════════════════════
@test("T1 pid-reuse: the fence defeats the reused pid (never a holder, never dead)")
def t1_pid_reuse():
    v = liv.evaluate(ev(candidates=[C(100, "off-fence", start=1000)]))
    check(v.state != "dead", "an off-fence (reused) pid must never witness dead; got %s/%s" % (v.state, v.reason))
    check(v.state == "unknown", "a reused pid is an identity uncertainty -> unknown; got %s" % v.state)
    check(v.reason == "off-fence" or "off-fence" in v.detail,
          "the evidence must name off-fence: reason=%s detail=%s" % (v.reason, v.detail))

    v2 = liv.evaluate(ev(candidates=[C(100, "holder", start=1000)], jsonl_age_ms=5 * M))
    check(v2.state == "running-quiet" and v2.holder_pid == 100,
          "the on-fence incarnation is the holder; got %s" % (v2,))

    live = os.getpid()
    with ps_env([ps_row(live)]):
        reused = liv.probe_pid(live, PROBE_EPOCH + 100)
        same = liv.probe_pid(live, PROBE_EPOCH + 3)
    check(reused.rc == 2 and reused.status == "off-fence",
          "a pid whose lstart is +100s off the record must be off-fence/exit 2; got rc=%s status=%s (%s)"
          % (reused.rc, reused.status, reused.detail))
    check(same.rc == 0 and same.status == "holder",
          "a pid within +3s of the record is the holder; got rc=%s status=%s" % (same.rc, same.status))


# ══════════════════════════════════════════════════════════════════════════
# T2 — the HEADLINE (C1). A live process whose recorded pidStartSeconds is
# off-fence (stale, wrong, or unparseable) must abstain, never die.
# ══════════════════════════════════════════════════════════════════════════
@test("T2 off-fence live holder -> unknown, never dead (C1)")
def t2_off_fence_abstains():
    v = liv.evaluate(ev(candidates=[C(100, "off-fence", start=1000)]))
    check(v.state == "unknown", "a live off-fence holder must be unknown; got %s/%s" % (v.state, v.reason))
    check(v.state != "dead", "off-fence must never witness dead (C1)")

    v2 = liv.evaluate(ev(candidates=[C(100, "unreadable", start=None)]))
    check(v2.state == "unknown" and v2.state != "dead",
          "an unusable record stamp must be unknown; got %s/%s" % (v2.state, v2.reason))

    v3 = liv.evaluate(ev(candidates=[C(100, "absent", start=1000), C(200, "off-fence", start=2000)]))
    check(v3.state == "unknown",
          "one off-fence candidate must block dead even with an absent sibling; got %s" % v3.state)

    check(liv.is_dead_evidence([]) is False, "the dead predicate must be non-vacuous")
    check(liv.is_dead_evidence([C(1, "off-fence")]) is False, "off-fence is not dead evidence")


# ══════════════════════════════════════════════════════════════════════════
# T3 — an unrecorded live writer (C2). A resumed session holds a STALE record
# (dead pid) while the live process carries no tag; its argv names the session.
# ══════════════════════════════════════════════════════════════════════════
@test("T3 stale record + untagged live writer -> not dead (argv candidate source, C2)")
def t3_argv_candidate_source():
    sessions = {"sid-1": {"pid": 100, "pidStartSeconds": 1000, "cwd": "/x"}}

    def probe_fn(pid, start, kind):
        return "holder" if kind == "argv" else "absent"

    cands = liv.collect_candidates("sid-1", sessions, [200], probe_fn)
    kinds = sorted(c.kind for c in cands)
    check(kinds == ["argv", "tag"],
          "the candidate set must UNION the store record and the argv claim; got %s" % kinds)
    v = liv.evaluate(ev(candidates=cands, jsonl_grew=False, jsonl_age_ms=5 * M))
    check(v.state == "running-quiet",
          "an unrecorded live writer must not be dead; got %s/%s" % (v.state, v.reason))
    check(v.holder_pid == 200, "the argv-claiming pid is the holder; got %s" % v.holder_pid)

    sessions2 = {"sid-1": {"pid": 100, "pidStartSeconds": 1000,
                           "priorProcessGenerations": [{"pid": 300, "startSeconds": 900}]}}

    def probe_fn2(pid, start, kind):
        return "holder" if pid == 300 else "absent"

    cands2 = liv.collect_candidates("sid-1", sessions2, [], probe_fn2)
    check(len(cands2) == 2, "prior generations must be candidates; got %s" % [c.pid for c in cands2])
    v2 = liv.evaluate(ev(candidates=cands2, jsonl_grew=False, jsonl_age_ms=5 * M))
    check(v2.state == "running-quiet" and v2.holder_pid == 300,
          "a live prior generation is a holder; got %s" % (v2,))

    with ps_env([ps_row(700, cmd="node /x/pi --session sid-1"), ps_row(701, cmd="node /x/pi")]):
        pids, ok = liv.argv_candidates("sid-1")
    check(ok and pids == [700],
          "argv-candidates must find exactly the --session pid; got ok=%s pids=%s" % (ok, pids))


# ══════════════════════════════════════════════════════════════════════════
# T4 — a failed `ps` read is UNKNOWN, never "absent" (C3).
# ══════════════════════════════════════════════════════════════════════════
@test("T4 unreadable ps -> unknown, never dead (C3)")
def t4_ps_unreadable():
    check(liv.observed_from_probe(2, "unknown") == "unreadable",
          "exit 2 must map to an abstention, not absence")
    check(liv.observed_from_probe(2, "off-fence") == "off-fence", "off-fence must survive the mapping")
    check(liv.observed_from_probe(1, "absent") == "absent", "exit 1 + absent is the dead witness")
    check(liv.observed_from_probe(1, "zombie") == "zombie", "exit 1 + zombie is the dead witness")
    check(liv.observed_from_probe(0, "holder") == "holder", "exit 0 is the holder")

    with ps_env([], ps_fail=True):
        res = liv.probe_pid(1000, 1000)
    check(res.rc == 2,
          "a failed ps read must be exit 2 (unknown), never 1 (absent); got rc=%s (%s)" % (res.rc, res.detail))
    observed = liv.observed_from_probe(res.rc, res.status)
    check(observed == "unreadable", "a failed read is unreadable; got %s" % observed)

    v = liv.evaluate(ev(candidates=[C(1000, observed)]))
    check(v.state != "dead", "a manufactured dead from a failed command is the C3 defect; got %s" % v.state)
    check(v.state == "unknown", "a failed read abstains; got %s" % v.state)

    with temp_store({"sessions": {"sid-1": {"pid": 1000, "pidStartSeconds": 1000, "cwd": "/x"}}}) as (path, d):
        with ps_env([], ps_fail=True):
            e = liv.gather("sid-1", store_path=path, sessions_dir=os.path.join(d, "sessions"), now_ms=NOW_MS)
    check(e.ps_ok is False, "gather must report ps_ok=False when the read failed")
    check(liv.evaluate(e).state != "dead", "a degraded gather must never produce dead")


# ══════════════════════════════════════════════════════════════════════════
# T5 — an empty candidate set abstains; "all are gone" is vacuously true of
# nothing (C4).
# ══════════════════════════════════════════════════════════════════════════
@test("T5 empty candidate set -> unknown (no-holder-record), never dead (C4)")
def t5_empty_candidate_set():
    v = liv.evaluate(ev(candidates=[]))
    check(v.state == "unknown", "an empty candidate set must abstain; got %s" % v.state)
    check(v.reason == "no-holder-record", "the abstention must be named; got %s" % v.reason)
    check(liv.is_dead_evidence([]) is False,
          "the dead predicate must require a NON-EMPTY candidate set (vacuity guard)")


# ══════════════════════════════════════════════════════════════════════════
# T6 — a zombie is a corpse, not a holder; a zombie pi with a frozen JSONL is
# dead (a dead lane must not read wedged).
# ══════════════════════════════════════════════════════════════════════════
@test("T6 zombie pi + frozen JSONL -> dead")
def t6_zombie():
    v = liv.evaluate(ev(candidates=[C(100, "zombie")]))
    check(v.state == "dead", "a zombie incarnation is gone; got %s/%s" % (v.state, v.reason))

    with ps_env([ps_row(4242, stat="Z", cmd="/usr/local/bin/pi <defunct>")]):
        res = liv.probe_pid(4242, PROBE_EPOCH)
    check(res.rc == 1 and res.status == "zombie",
          "a Z stat must be a zombie witness (exit 1); got rc=%s status=%s (%s)" % (res.rc, res.status, res.detail))
    v2 = liv.evaluate(ev(candidates=[C(4242, liv.observed_from_probe(res.rc, res.status))]))
    check(v2.state == "dead", "the zombie row must produce dead; got %s" % v2.state)

    check(liv.evaluate(ev(candidates=[C(4242, "zombie")])).state != "running-quiet", "a zombie is not liveness")


# ══════════════════════════════════════════════════════════════════════════
# T7 — ghost tag + live tag. The UNION is the safety rule: choosing the newest
# (or the first) record would call a live lane dead.
# ══════════════════════════════════════════════════════════════════════════
@test("T7 ghost tag + live tag -> running-quiet (the union, not one record)")
def t7_ghost_tag():
    cands = [C(100, "off-fence", start=1000), C(200, "holder", start=2000)]
    v = liv.evaluate(ev(candidates=cands, jsonl_age_ms=5 * M))
    check(v.state == "running-quiet", "a live tag must win over a ghost tag; got %s/%s" % (v.state, v.reason))
    check(v.holder_pid == 200, "the fenced live tag is the holder; got %s" % v.holder_pid)
    check(v.state != "dead", "a ghost tag must never make a live lane dead")


# ══════════════════════════════════════════════════════════════════════════
# T8 — JSONL growth with no fenced holder. Growth is positive liveness evidence,
# so it is running-quiet (exactly ONE verdict) and never dead (C6).
# ══════════════════════════════════════════════════════════════════════════
@test("T8 JSONL growing, no fenced holder -> running-quiet, never dead (C6)")
def t8_growth_without_holder():
    v = liv.evaluate(ev(candidates=[C(100, "absent")], jsonl_grew=True, jsonl_age_ms=0))
    check(v.state == "running-quiet", "growth is liveness: got %s/%s" % (v.state, v.reason))
    check(v.reason == "jsonl-grew(writer-unidentified)",
          "the evidence must name the un-fenced writer; got %s" % v.reason)
    check(v.state != "dead", "a growing lane must never be dead")

    v2 = liv.evaluate(ev(candidates=[], jsonl_grew=True, jsonl_age_ms=0))
    check(v2.state == "running-quiet",
          "growth with NO candidates is still exactly one verdict: running-quiet; got %s" % v2.state)

    check(v.state in liv.STATES and isinstance(v.reason, str) and v.reason,
          "a verdict is one state plus its reason")


# ══════════════════════════════════════════════════════════════════════════
# T9 — the hung-tool veto expires at the WATCHDOG's per-shape bound (C5): S = 20
# min (tool-silence), 30 min (tool-dead's CPU conjunct), and the age backstop's
# 4h while the turn is ACTIVE / min(4h, 30min) when it is NOT.
# ══════════════════════════════════════════════════════════════════════════
@test("T9 hung tool: the veto expires at the watchdog's per-shape bound, incl. turn-inactive 30min (C5)")
def t9_hung_tool_bound():
    def hung(**kw):
        base = dict(tools_in_flight=1, tool_updates=False, cpu_advanced=False)
        base.update(kw)
        return liv.Tool(**base)

    # (a) 3h, zero CPU, zero output, turn ACTIVE -> the 4h age backstop -> quiet.
    v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=3 * H,
                        tool=hung(tool_age_ms=3 * H, turn_active=True)))
    check(v.state == "running-quiet",
          "a 3h hung tool under the ACTIVE 4h backstop is still running-quiet; got %s/%s" % (v.state, v.reason))

    # (b) turn INACTIVE -> bound = min(4h, 30min) = 30min -> 31min expires it.
    v2 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=31 * M,
                         tool=hung(tool_age_ms=31 * M, turn_active=False), jsonl_turn=OPEN_TURN))
    check(v2.state == "wedged",
          "a turn-inactive hung tool past 30min is wedged-eligible; got %s/%s" % (v2.state, v2.reason))

    # (c) 29min turn-inactive -> still vetoing (the bound is not too eager).
    v3 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=29 * M,
                         tool=hung(tool_age_ms=29 * M, turn_active=False)))
    check(v3.state == "running-quiet", "29min is inside the turn-inactive bound; got %s" % v3.state)

    # (d) the comparison is STRICT `>`: exactly at the bound does not expire.
    v4 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=30 * M,
                         tool=hung(tool_age_ms=30 * M, turn_active=False)))
    check(v4.state == "running-quiet", "exactly at the bound must NOT expire (strict >); got %s" % v4.state)

    # (e) tool-silence shape: S = 20min, not load-scaled, and not 4h. Since
    #     #5389 the clause ALSO requires positive no-progress evidence, so the
    #     fixture arms the CPU channel (as the watchdog's own #5389 fixtures do)
    #     instead of relying on silence alone — silence alone is now `unknown`,
    #     which correctly falls to the age backstop rather than expiring.
    stopped = dict(tool_updates=True, cpu_advanced=True, cpu_stall_ms=31 * M)
    v5 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M,
                         tool=hung(silence_age_ms=21 * M, tool_age_ms=31 * M, **stopped),
                         jsonl_turn=OPEN_TURN))
    check(v5.state == "wedged",
          "a streamed-then-silent, CPU-flat tool past S=20min is wedged-eligible; got %s/%s"
          % (v5.state, v5.reason))
    v6 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=19 * M,
                         tool=hung(silence_age_ms=19 * M, tool_age_ms=31 * M, **stopped)))
    check(v6.state == "running-quiet", "19min is inside S; got %s" % v6.state)

    check(liv.tool_stall_ms() == 4 * H,
          "getToolStallMs() == 2/3 x 6h = 4h; got %s" % liv.tool_stall_ms())
    check(liv.STREAM_STALL_MS == 20 * M, "S is the watchdog's DEFAULT_STREAM_STALL_MS (20min)")


# ══════════════════════════════════════════════════════════════════════════
# T10 — the input-consumption veto is BOUNDED at 72h, and it NEVER gates dead
# (C9, #947).
# ══════════════════════════════════════════════════════════════════════════
@test("T10 non-idle record: stale past 72h does not veto; fresh does; dead is never vetoed (C9)")
def t10_record_veto_bound():
    stale = liv.Record(non_idle=True, updated_at=NOW_S - 100 * 3600)
    fresh = liv.Record(non_idle=True, updated_at=NOW_S - 3600)

    v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=30 * M, record=stale,
                        jsonl_turn=OPEN_TURN))
    check(v.state == "wedged",
          "a non-idle record stale past 72h must not immunise the lane; got %s/%s" % (v.state, v.reason))

    v2 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=30 * M, record=fresh))
    check(v2.state == "running-quiet",
          "a FRESH non-idle record vetoes wedged; got %s/%s" % (v2.state, v2.reason))
    # #1273: the veto's reason is named in the corrected prose (how a
    # turn-ended lane reaches running-quiet), so it is pinned here rather than
    # asserted in prose alone.
    check(v2.reason == "record-non-idle-fresh",
          "the veto names its own reason; got %s" % v2.reason)

    v3 = liv.evaluate(ev(candidates=[C(1, "absent")], jsonl_grew=False, jsonl_age_ms=H, record=fresh))
    check(v3.state == "dead",
          "a record must NEVER veto dead — that re-creates the five-hour loss; got %s/%s" % (v3.state, v3.reason))

    v4 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=30 * M,
                         record=liv.Record(non_idle=True, updated_at=None)))
    check(v4.state == "running-quiet",
          "an unusable updatedAt keeps the veto (fail closed); got %s" % v4.state)

    v5 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=30 * M,
                         record=liv.Record(non_idle=False, updated_at=NOW_S - 3600),
                         jsonl_turn=OPEN_TURN))
    check(v5.state == "wedged", "an idle record never vetoes; got %s" % v5.state)

    check(liv.RECORD_VETO_MS == 72 * H, "the #947 bound is 3 x 24h = 72h")


# ══════════════════════════════════════════════════════════════════════════
# T11 — a legitimately CPU-flat nested `task` must not read wedged (C8): the
# watchdog's CPU attribution allowlist is {"bash"} and excludes `task`.
# ══════════════════════════════════════════════════════════════════════════
@test("T11 nested task, CPU-flat -> not wedged (C8)")
def t11_nested_task_cpu_flat():
    flat = dict(tools_in_flight=1, tool_updates=False, cpu_advanced=True,
                cpu_stall_ms=35 * M, tool_age_ms=35 * M, turn_active=True)

    task = liv.Tool(name="task", **flat)
    check(liv.cpu_attributable(task) is False, "`task` is deliberately absent from the CPU allowlist")
    v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=35 * M, tool=task))
    check(v.state == "running-quiet",
          "a CPU-flat nested task is legitimately quiet, not wedged; got %s/%s" % (v.state, v.reason))

    bash = liv.Tool(name="bash", **flat)
    check(liv.cpu_attributable(bash) is True, "`bash` IS attributable")
    v2 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=35 * M, tool=bash,
                         jsonl_turn=OPEN_TURN))
    check(v2.state == "wedged",
          "the same shape for an attributable tool IS wedged-eligible (tool-dead); got %s" % v2.state)

    check(liv.CPU_LIVENESS_TOOL_NAMES == frozenset({"bash"}),
          "the allowlist must be exactly the watchdog's CPU_LIVENESS_TOOL_NAMES")


# ══════════════════════════════════════════════════════════════════════════
# T12 — evidence insufficiency abstains with a NAMED reason; it never guesses a
# verdict (and never manufactures dead).
# ══════════════════════════════════════════════════════════════════════════
@test("T12 missing/garbage store or ps -> unknown + a named reason")
def t12_named_abstention():
    v = liv.evaluate(ev(store_ok=False, candidates=[]))
    check(v.state == "unknown" and v.reason == "store-unreadable",
          "an unreadable store must abstain naming the store; got %s/%s" % (v.state, v.reason))

    v2 = liv.evaluate(ev(ps_ok=False, candidates=[C(1, "absent")]))
    check(v2.state == "unknown" and v2.reason == "ps-unreadable",
          "an unreadable ps must abstain naming ps; got %s/%s" % (v2.state, v2.reason))
    check(v2.state != "dead", "an unreadable ps must never manufacture dead")

    v3 = liv.evaluate(ev(candidates=[C(1, "unreadable")]))
    check(v3.state == "unknown" and v3.state != "dead",
          "a garbage probe result abstains; got %s/%s" % (v3.state, v3.reason))

    v4 = liv.evaluate(ev(candidates=[C(1, "absent")], jsonl_grew=None, jsonl_age_ms=None))
    check(v4.state == "unknown" and v4.reason == "jsonl-age-unknown",
          "an unreadable JSONL cannot prove non-growth -> abstain; got %s/%s" % (v4.state, v4.reason))

    with temp_store("{not json") as (path, _d):
        ok, sessions = liv.load_store(path)
    check(ok is False and sessions == {}, "a corrupt store must fail closed")
    with temp_store({"version": 1, "agentHookFailureReportTimestamps": {}}) as (path2, _d2):
        ok2, _ = liv.load_store(path2)
    check(ok2 is False, "a store with no session records must fail closed")

    # every abstention names itself — never a bare "unknown".
    for verdict in (v, v2, v3, v4):
        check(verdict.reason and verdict.reason != "unknown",
              "an abstention must carry a NAMED reason; got %r" % verdict.reason)


# ══════════════════════════════════════════════════════════════════════════
# T13 — a frozen transcript is NOT a stall (#1254). A turn that ended with a
# terminal stopReason is RESTING: the fleet's normal state. It must never read
# `wedged`, however long it is quiet short of the retirement proof.
# ══════════════════════════════════════════════════════════════════════════
@test("T13 turn-ended + frozen -> running-quiet/turn-ended, never wedged (#1254)")
def t13_turn_ended_is_not_wedged():
    complete = liv.turn_from_entry(entry("assistant", stopReason="stop"))
    check(complete.stalled is False, "a terminal stopReason ends the turn; got %s" % complete)
    check(complete.reason == "turn-ended", "the boundary names itself; got %s" % complete.reason)

    for age in (21 * M, H, 23 * H):
        v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=age, jsonl_turn=complete))
        check(v.state == "running-quiet",
              "a resting lane must be running-quiet; got %s/%s at age=%d" % (v.state, v.reason, age))
        check(v.reason == "turn-ended", "the reason names the boundary; got %s" % v.reason)
        check(v.holder_pid == 1, "the fenced holder is still named; got %s" % v.holder_pid)

    # EVERY terminal stopReason on a message carrying NO tool calls ends the
    # turn — the call-carrying cases are T18's (#1254 P0).
    for stop in ("stop", "length", "error", "aborted"):
        t = liv.turn_from_entry(entry("assistant", stopReason=stop))
        v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=2 * H, jsonl_turn=t))
        check(v.state == "running-quiet" and v.reason == "turn-ended",
              "stopReason=%s is terminal; got %s/%s" % (stop, v.state, v.reason))

    # The retirement proof is UNCHANGED: past it the lane is `idle`, not resting
    # and not wedged (the reaper's own 24h proof still owns that band).
    v_idle = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=25 * H,
                             jsonl_turn=complete))
    check(v_idle.state == "idle" and v_idle.reason == "jsonl-old",
          "past the idle proof a turn-ended lane is idle; got %s/%s" % (v_idle.state, v_idle.reason))


# ══════════════════════════════════════════════════════════════════════════
# T14 — the inverse, and the whole point of the fix: a transcript frozen with an
# OPEN turn IS a stall, and the verdict names the open call so the report says
# WHY. Dropping this half would make `wedged` unreachable (the fail-open
# direction) — the #1178 incident shape.
# ══════════════════════════════════════════════════════════════════════════
@test("T14 a frozen OPEN turn -> wedged, naming the open call (#1254)")
def t14_open_turn_is_wedged():
    t = liv.turn_from_entry(assistant_tooluse(("bash", "call_00_ABC"), ("read", "call_01_DEF")))
    check(t.stalled is True, "an unanswered tool call is an open turn; got %s" % t)
    check(t.reason == "turn-open:pending-tool-call", "the open shape is named; got %s" % t.reason)
    v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=t))
    check(v.state == "wedged", "an open turn frozen past S is a stall; got %s/%s" % (v.state, v.reason))
    check(v.reason == "turn-open:pending-tool-call", "the reason names the open shape; got %s" % v.reason)
    check("bash" in v.detail and "call_00_ABC" in v.detail,
          "the verdict names the unanswered call; got detail=%r" % v.detail)

    tr = liv.turn_from_entry(entry("toolResult", toolName="bash", toolCallId="call_00_XYZ",
                                   content=[{"type": "text", "text": "ok"}]))
    check(tr.stalled is True and tr.reason == "turn-open:awaiting-assistant",
          "a toolResult with no reply after it is an open turn; got %s" % tr)
    v2 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=tr))
    check(v2.state == "wedged", "a toolResult frozen past S is a stall; got %s" % v2.state)
    check("call_00_XYZ" in v2.detail, "the verdict names the result's call; got %r" % v2.detail)

    u = liv.turn_from_entry(entry("user", content=[{"type": "text", "text": "hello"}]))
    check(u.stalled is True and u.reason == "turn-open:awaiting-response",
          "an unanswered prompt is an open turn; got %s" % u)
    v3 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=u))
    check(v3.state == "wedged", "an unanswered prompt frozen past S is a stall; got %s" % v3.state)

    ns = liv.turn_from_entry(entry("assistant", content=[{"type": "text", "text": "x"}]))
    check(ns.stalled is True and ns.reason == "turn-open:no-terminal-stop",
          "an assistant message with no stopReason is not terminal; got %s" % ns)


# ══════════════════════════════════════════════════════════════════════════
# T15 — the boundary is the transcript's LAST entry. A forward scan would return
# an ancient turn and call a live mid-turn lane resting (or the reverse), which
# is why the read is bounded AND backwards. Non-message trailers (a compaction
# / model_change record) carry no boundary and must not change the answer.
# ══════════════════════════════════════════════════════════════════════════
@test("T15 the turn boundary is the transcript's LAST entry, read backwards (#1254)")
def t15_tail_read():
    d = tempfile.mkdtemp(prefix="liv-jsonl-")
    try:
        path = os.path.join(d, "session.jsonl")
        lines = [
            entry("user", content=[{"type": "text", "text": "hello"}]),
            entry("assistant", stopReason="stop", content=[{"type": "text", "text": "early"}]),
            assistant_tooluse(("bash", "call_LAST")),
        ]
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("\n".join(json.dumps(e) for e in lines) + "\n")
        t = liv.turn_from_jsonl(path)
        check(t is not None and t.stalled is True,
              "the LAST (open) boundary decides, not the first; got %s" % t)
        check("call_LAST" in t.detail, "the last call is the one named; got %r" % t.detail)

        # A compaction trailer is not a turn boundary AT ALL: it abstains (#1254
        # P1, T19) rather than letting the open turn before it decide.
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"type": "compaction", "summary": "…"}) + "\n")
        t2 = liv.turn_from_jsonl(path)
        check(t2 is not None and t2.abstain is True and t2.reason == "tail-after-compaction",
              "a compaction trailer abstains rather than deciding; got %s" % t2)
        # A NON-compaction trailer keeps the boundary: the last message decides.
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps({"type": "model_change"}) + "\n")
        t2b = liv.turn_from_jsonl(path)
        check(t2b is not None and "call_LAST" in t2b.detail,
              "a non-compaction trailer must not change the boundary; got %s" % t2b)

        # A terminal assistant message flips it to resting.
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry("assistant", stopReason="stop",
                                      content=[{"type": "text", "text": "done"}])) + "\n")
        t3 = liv.turn_from_jsonl(path)
        check(t3 is not None and t3.stalled is False and t3.reason == "turn-ended",
              "the new last entry flips the verdict; got %s" % t3)

        # gather() wires the boundary in (hermetic store + probe shims).
        sessions = os.path.join(d, "sessions")
        os.makedirs(os.path.join(sessions, "--x--"))
        sfile = os.path.join(sessions, "--x--", "2026-01-01T00-00-00-000Z_sid-1.jsonl")
        shutil.copy(path, sfile)
        os.utime(sfile, (NOW_S - 1800, NOW_S - 1800))
        payload = {"sessions": {"sid-1": {"pid": 555, "pidStartSeconds": PROBE_EPOCH,
                                           "cwd": "/x", "agentLifecycle": "idle",
                                           "runtimeStatus": "idle"}}}
        with temp_store(payload) as (store, _sd):
            with ps_env([ps_row(555)]):
                e = liv.gather("sid-1", store_path=store, sessions_dir=sessions, now_ms=NOW_MS)
        check(e.jsonl_turn is not None and e.jsonl_turn.stalled is False,
              "gather must carry the boundary; got %s" % e.jsonl_turn)
        check(e.jsonl_age_ms is not None and e.jsonl_age_ms > liv.STREAM_STALL_MS,
              "the fixture must be frozen past S; got %s" % e.jsonl_age_ms)
        g = liv.evaluate(e)
        check(g.state == "running-quiet" and g.reason == "turn-ended",
              "a turn-ended lane past S is resting, not wedged; got %s/%s" % (g.state, g.reason))
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ══════════════════════════════════════════════════════════════════════════
# T16 — `dead` is untouched. It is decided from fenced-holder identity BEFORE
# the ladder, so no turn classification may reach it: a turn-ended lane whose
# every incarnation is gone is STILL dead, and a stalled one is too. Nothing
# added for #1254 may move the one state the classifier exists to report.
# ══════════════════════════════════════════════════════════════════════════
@test("T16 dead is decided before the turn ladder — never gated by turn state (#1254)")
def t16_dead_unchanged():
    for turn in (None, COMPLETE_TURN, OPEN_TURN,
                 liv.Turn(True, "turn-open:awaiting-response", "user prompt")):
        v = liv.evaluate(ev(candidates=[C(100, "absent")], jsonl_grew=False,
                            jsonl_age_ms=H, jsonl_turn=turn))
        check(v.state == "dead",
              "a gone incarnation is dead whatever the turn state; got %s/%s" % (v.state, v.reason))
        check("100:absent" in v.witnesses, "the death witness is named; got %s" % (v.witnesses,))
        check(v.holder_pid is None, "dead has no holder; got %s" % v.holder_pid)

    check(liv.is_dead_evidence([]) is False, "the dead predicate stays non-vacuous")
    check(liv.is_dead_evidence([C(1, "off-fence")]) is False, "off-fence is not a death witness")
    check(liv.is_dead_evidence([C(1, "absent")]) is True, "absent is the death witness")


# ══════════════════════════════════════════════════════════════════════════
# T17 — absence of turn evidence is an ABSTENTION, and the bounds are verbatim.
# An unreadable boundary must not fall into `wedged` (that is the original
# defect with a different trigger), an OPEN turn inside S is still just quiet,
# and no bound is load-rescaled.
# ══════════════════════════════════════════════════════════════════════════
@test("T17 unclassifiable turn -> unknown; bounds verbatim and unscaled (#1254)")
def t17_unknown_turn_and_bounds():
    v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=None))
    check(v.state == "unknown", "an unreadable boundary abstains; got %s/%s" % (v.state, v.reason))
    check(v.reason == "turn-state-unknown", "the abstention is named; got %s" % v.reason)

    v2 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=19 * M, jsonl_turn=OPEN_TURN))
    check(v2.state == "running-quiet" and v2.reason == "quiet-within-bound",
          "an open turn inside S is still quiet; got %s/%s" % (v2.state, v2.reason))
    v3 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=20 * M, jsonl_turn=OPEN_TURN))
    check(v3.state == "running-quiet", "exactly at S does NOT yet license wedged (strict >); got %s" % v3.state)
    v4 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=20 * M + 1, jsonl_turn=OPEN_TURN))
    check(v4.state == "wedged", "one ms past S does; got %s" % v4.state)

    check(liv.STREAM_STALL_MS == 20 * M, "S is the watchdog's verbatim 20min bound; got %s" % liv.STREAM_STALL_MS)
    check(liv.IDLE_MS == 24 * H, "the idle proof is the reaper's verbatim 24h; got %s" % liv.IDLE_MS)
    check(liv.turn_from_jsonl(None) is None, "no path is no boundary")
    check(liv.turn_from_jsonl("/nonexistent/nope.jsonl") is None, "an unreadable file is no boundary")


# ══════════════════════════════════════════════════════════════════════════
# T18 — the cycle-1 P0 (#1254). A message CARRYING tool calls is OPEN unless its
# stop reason is one under which pi DISCARDS the calls. On `length` pi FAILS the
# calls and CONTINUES the turn, so a `length` message with calls leaves the turn
# open, not resting. Measured over the 426 live session files in
# ~/.pi/agent/sessions: toolUse 147,466 with calls / 147,431 with a following
# result; error 115 with calls / 0 with a result; length 78 with calls / 78 with
# a result — EVERY one of those 78 results is `isError: true` ("Tool call ... was
# not executed"), i.e. the calls were FAILED, not executed; aborted 16 with calls
# / 0 with a result.
# ══════════════════════════════════════════════════════════════════════════
@test("T18 tool calls decide openness: `length`+calls OPEN, `error`/`aborted`+calls ENDED (#1254 P0)")
def t18_call_carrying_stop_reasons():
    # (a) `length` with calls leaves the turn OPEN — pi fails those calls
    #     (`failToolCallsFromTruncatedMessage`; all 78 results carry isError).
    t = liv.turn_from_entry(entry("assistant", stopReason="length",
                                  content=[{"type": "toolCall", "name": "bash",
                                            "id": "call_00_LEN"}]))
    check(t.stalled is True, "`length` with calls is an open turn; got %s" % t)
    check(t.reason == "turn-open:pending-tool-call", "the open shape is named; got %s" % t.reason)
    v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=t))
    check(v.state == "wedged", "a `length`+calls turn frozen past S is a stall; got %s/%s" % (v.state, v.reason))
    check("call_00_LEN" in v.detail, "the verdict names the unanswered call; got %r" % v.detail)

    # (b) `error` and `aborted` DISCARD their calls (0/115, 0/16) -> ENDED.
    for stop in ("error", "aborted"):
        t2 = liv.turn_from_entry(entry("assistant", stopReason=stop,
                                       content=[{"type": "toolCall", "name": "bash",
                                                 "id": "call_00_%s" % stop}]))
        check(t2.stalled is False and t2.reason == "turn-ended",
              "`%s` discards its calls and ends the turn; got %s" % (stop, t2))
        v2 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=t2))
        check(v2.state == "running-quiet" and v2.reason == "turn-ended",
              "a `%s`+calls lane is resting, never wedged; got %s/%s" % (stop, v2.state, v2.reason))

    # (c) a TERMINAL stopReason with NO tool calls stays ended — the resting case
    # #1254 fixed must not regress.
    for stop in ("stop", "length", "error", "aborted"):
        t3 = liv.turn_from_entry(entry("assistant", stopReason=stop,
                                       content=[{"type": "text", "text": "done"}]))
        check(t3.stalled is False and t3.reason == "turn-ended",
              "stopReason=%s with no calls is terminal; got %s" % (stop, t3))

    # (d) `toolUse` with no parseable call is still non-terminal.
    t4 = liv.turn_from_entry(entry("assistant", stopReason="toolUse"))
    check(t4.stalled is True and t4.reason == "turn-open:pending-tool-call",
          "`toolUse` with no parseable call is still open; got %s" % t4)

    check(liv.CALL_DISCARDING_STOP_REASONS == frozenset({"error", "aborted"}),
          "the discard set is exactly the measured discarders; got %s" % liv.CALL_DISCARDING_STOP_REASONS)


# ══════════════════════════════════════════════════════════════════════════
# T19 — the cycle-1 P1 (#1254). A `compaction` as the LAST entry is an
# ABSTENTION: pi writes it BETWEEN turns (483 compaction entries over the 426
# live session files, 477 followed by a message entry and 357 of those an open
# assistant/toolUse), so it is not evidence that the turn before it ended.
# ══════════════════════════════════════════════════════════════════════════
@test("T19 compaction tail -> unknown/tail-after-compaction, never a decided turn (#1254 P1)")
def t19_compaction_tail_abstains():
    d = tempfile.mkdtemp(prefix="liv-compaction-")
    try:
        path = os.path.join(d, "session.jsonl")

        def write(entries):
            with open(path, "w", encoding="utf-8") as fh:
                for e in entries:
                    fh.write(json.dumps(e) + "\n")

        # A terminal assistant message followed by a compaction: the compaction
        # must not let the terminal message decide (it is not evidence of rest).
        write([entry("assistant", stopReason="stop", content=[{"type": "text", "text": "ok"}]),
               {"type": "compaction", "summary": "…"}])
        t = liv.turn_from_jsonl(path)
        check(t is not None and t.abstain is True, "a compaction tail abstains; got %s" % t)
        check(t.reason == "tail-after-compaction", "the abstention is named; got %s" % t.reason)
        v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=t))
        check(v.state == "unknown" and v.reason == "tail-after-compaction",
              "a compaction tail is unknown, never wedged and never resting; got %s/%s"
              % (v.state, v.reason))

        # The OPEN shape is the fail-open case: an open turn + a compaction tail
        # must NOT fall through to `wedged`.
        write([assistant_tooluse(("bash", "call_00_OPEN")),
               {"type": "compaction", "summary": "…"}])
        t2 = liv.turn_from_jsonl(path)
        check(t2 is not None and t2.abstain is True and t2.reason == "tail-after-compaction",
              "an open turn + compaction tail abstains rather than wedging; got %s" % t2)
        v2 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=t2))
        check(v2.state == "unknown", "the open-turn compaction tail is an abstention; got %s" % v2.state)

        # Other trailers keep the existing behaviour: the previous message decides.
        for trailer in ("model_change", "session", "thinking_level_change"):
            write([entry("assistant", stopReason="stop", content=[{"type": "text", "text": "ok"}]),
                   {"type": trailer}])
            t3 = liv.turn_from_jsonl(path)
            check(t3 is not None and t3.stalled is False and t3.reason == "turn-ended",
                  "a %s trailer leaves the previous message deciding; got %s" % (trailer, t3))
        write([assistant_tooluse(("bash", "call_00_NEXT")), {"type": "model_change"}])
        t4 = liv.turn_from_jsonl(path)
        check(t4 is not None and t4.stalled is True and "call_00_NEXT" in t4.detail,
              "a non-compaction trailer keeps the open boundary; got %s" % t4)

        # A non-message, non-compaction entry passed directly carries no boundary.
        check(liv.turn_from_entry({"type": "model_change"}).reason == "no-turn-yet",
              "turn_from_entry stays total for a non-message entry")
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ══════════════════════════════════════════════════════════════════════════
# T20 — the classifier's default is FAIL-CLOSED (#1272). `turn-ended` is an
# explicit terminal SET, not the fall-through for every stop reason the code has
# never seen. `turn-ended` means RESTING — unescalatable and never `wedged` — so
# a default that lands there reads a genuinely suspended lane as merely quiet,
# the fail-open shape the module's own principle forbids.
#
# Terminality (`TERMINAL_STOP_REASONS`): `stop` and `length` end a completed
# turn; `error` and `aborted` END THE AGENT RUN outright — pi's loop returns
# before any tool batch (`pi-agent-core/dist/agent-loop.js:124-128`) — so all
# four are terminal on a CALL-FREE message. On a message CARRYING calls the
# call-carrying rule is decided FIRST, so `length`/`stop` + calls stay OPEN and
# an unrecognized reason + calls is OPEN too; only a call-free unrecognized
# reason ABSTAINS, naming the value.
#
# Reachability: measured over 7,820 transcripts / 384,657 assistant messages in
# ~/.pi/agent/sessions and ~/.pi/agent/task-sessions, the only stopReason values
# that occur are exactly `stop` / `toolUse` / `error` / `length` / `aborted`, so
# the abstention is LATENT today (0 cases). What this pins is the DEFAULT's
# direction, not a live misclassification; `pending` (pi-ai's in-flight
# placeholder) and `deferred` (settled by pi's harness runtime as
# `deferred.suspended`) are values pi's contract names but the corpus does not
# yet produce, and both are deliberately NOT terminal.
# ══════════════════════════════════════════════════════════════════════════
@test("T20 an unrecognized stopReason ABSTAINS (turn-unknown:<value>), never turn-ended (#1272)")
def t20_unrecognized_stop_reason_abstains():
    # (a) The four KNOWN terminal values still end the turn on a call-free
    #     message — the fix changes the default, not the decisions.
    for stop in ("stop", "length", "error", "aborted"):
        t = liv.turn_from_entry(entry("assistant", stopReason=stop,
                                      content=[{"type": "text", "text": "…"}]))
        check(t.stalled is False and t.reason == "turn-ended" and t.abstain is False,
              "`%s` with no calls still ends the turn; got %s" % (stop, t))

    # (b) An unrecognized, non-terminal value with no calls is NOT `turn-ended`:
    #     it abstains, names the value, and the ladder returns `unknown`.
    for stop in ("deferred", "deferred.suspended", "pending", "quotaExceeded"):
        t2 = liv.turn_from_entry(entry("assistant", stopReason=stop,
                                       content=[{"type": "text", "text": "…"}]))
        check(t2.stalled is False,
              "an unrecognized stop reason is not POSITIVELY open; got %s" % t2)
        check(t2.abstain is True,
              "an unrecognized stop reason must ABSTAIN, never read as resting; got %s" % t2)
        check(t2.reason == "turn-unknown:%s" % stop,
              "the abstention names the unrecognized value; got %s" % t2.reason)
        v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=t2))
        check(v.state == "unknown" and v.reason == "turn-unknown:%s" % stop,
              "`%s` frozen past S is unknown, never resting and never wedged; got %s/%s"
              % (stop, v.state, v.reason))

    # (c) The non-terminal set is untouched: `toolUse` with no parseable call is
    #     still an open turn, and a missing stopReason still reads open.
    t3 = liv.turn_from_entry(entry("assistant", stopReason="toolUse",
                                   content=[{"type": "text", "text": "…"}]))
    check(t3.stalled is True and t3.reason == "turn-open:pending-tool-call",
          "`toolUse` with no parseable call is still open; got %s" % t3)
    t4 = liv.turn_from_entry(entry("assistant", content=[{"type": "text", "text": "…"}]))
    check(t4.stalled is True and t4.reason == "turn-open:no-terminal-stop",
          "a missing stopReason is still open; got %s" % t4)

    # (d) The call-carrying rule is decided FIRST and outranks the new
    #     abstention: `stop`+calls and an UNRECOGNIZED reason + calls are OPEN
    #     (NOT an abstention), because the message may be awaiting its results.
    for stop in ("stop", "deferred", "quotaExceeded"):
        t5 = liv.turn_from_entry(entry("assistant", stopReason=stop,
                                       content=[{"type": "toolCall", "name": "bash",
                                                 "id": "call_00_%s" % stop}]))
        check(t5.stalled is True and t5.abstain is False
              and t5.reason == "turn-open:pending-tool-call",
              "`%s`+calls is an OPEN turn, never an abstention; got %s" % (stop, t5))
        v5 = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=t5))
        check(v5.state == "wedged",
              "`%s`+calls frozen past S is a stall, not resting; got %s/%s"
              % (stop, v5.state, v5.reason))

    # (e) The terminal set is a DECISION, not a fall-through: it must not be
    #     empty (then nothing reads resting) and must contain the four measured
    #     terminal values.
    check(liv.TERMINAL_STOP_REASONS == frozenset({"stop", "length", "error", "aborted"}),
          "the terminal set is explicit; got %s" % (liv.TERMINAL_STOP_REASONS,))
    check(liv.NON_TERMINAL_STOP_REASONS == frozenset({"toolUse"}),
          "the non-terminal set is unchanged; got %s" % (liv.NON_TERMINAL_STOP_REASONS,))


def _claim(scope="local", lease="live", pid=93756):
    """A ref-claim row for the #1777 tests (the incident's own shape)."""
    host = {"local": "Daniels-MacBook-Air-new", "foreign": "cmux", "unknown": ""}.get(scope, "")
    return liv.Claim(
        ref="refs/claims/8697-f5282009634e", key="8697-f5282009634e", pr="8697",
        sha12="f5282009634e", owner="%s:%d" % (host, pid) if scope != "unknown" else "?",
        owner_host=host, owner_pid=(pid if scope != "unknown" else None),
        lease_until=(NOW_S + 1800 if lease == "live" else (NOW_S - 1800 if lease == "expired" else None)),
        lease_state=lease, scope=scope, commit="c0ffee", age_s=600,
    )


def _claim_ev(**kw):
    kw.setdefault("candidates", [])
    return ev(**kw)


@test("T25 an unreadable ref-claim namespace ABSTAINS (claims-unreadable), never dead (#1777)")
def t25_claims_unreadable_abstains():
    cr = liv.ClaimRead(readable=False, present=False, claims=(),
                       source="origin:https://example.invalid/r.git",
                       detail="ls-remote rc=128 (auth)")
    v = liv.evaluate(_claim_ev(claim_read=cr))
    check(v.state == "unknown",
          "an unreadable namespace is an abstention, never free/dead; got %s" % v.state)
    check(v.reason == "claims-unreadable", "the abstention is named; got %s" % v.reason)
    check(v.holder_pid is None, "no incarnation may be asserted from an unreadable read")
    check("rc=128" in v.detail, "the cause is surfaced; got %r" % v.detail)
    # The load-bearing distinction: unreadable is NOT an absence — proven by the
    # reason CHANGING when the same empty claim set is readable, not by re-asserting
    # the fixture we just built (a self-fulfilling check proves nothing).
    v_empty = liv.evaluate(_claim_ev(claim_read=liv.ClaimRead(readable=True, present=False)))
    check(v_empty.reason == "no-claim-visible" and v_empty.reason != v.reason,
          "an unreadable read and a genuinely empty read must be DIFFERENT reasons")


@test("T26 a readable namespace with no claim ABSTAINS (no-claim-visible) and declares the gap (#1777)")
def t26_no_claim_visible_abstains():
    cr = liv.ClaimRead(readable=True, present=False, claims=(),
                       siblings=("1525-aaaaaaaaaaaa",), source="origin:x")
    v = liv.evaluate(_claim_ev(claim_read=cr))
    check(v.state == "unknown", "no claim visible must not read as free; got %s" % v.state)
    check(v.reason == "no-claim-visible", "got %s" % v.reason)
    # The disclosure is the fix: the read declares the gap it cannot cover.
    check("NOT freedom" in v.detail, "the absence disclosure is rendered; got %r" % v.detail)
    check("HEAD-scoped" in v.detail, "the HEAD-scoping is named; got %r" % v.detail)
    check("1525-aaaaaaaaaaaa" in v.detail,
          "the other heads of the PR are disclosed rather than silently dropped; got %r" % v.detail)
    check(liv.NO_CLAIM_DISCLOSURE in v.detail, "the fixed disclosure text is used verbatim")


@test("T27 a claim verdict NEVER sets holder_pid; owner identity rides in detail (#1777/#1178)")
def t27_claim_never_sets_holder_pid():
    live = _claim(scope="local", lease="live")
    for cr in (liv.ClaimRead(readable=True, present=True, claims=(live,)),
               liv.ClaimRead(readable=True, present=True, claims=(_claim(scope="foreign"),)),
               liv.ClaimRead(readable=True, present=True,
                             claims=(_claim(scope="local", lease="expired"),))):
        v = liv.evaluate(_claim_ev(claim_read=cr))
        check(v.holder_pid is None,
              "a claim records no process start, so no incarnation may be asserted; got %r"
              % (v.holder_pid,))
    v = liv.evaluate(_claim_ev(claim_read=liv.ClaimRead(readable=True, present=True,
                                                       claims=(live,))))
    check(v.state == "unknown" and v.reason == "claim-held", "got %s/%s" % (v.state, v.reason))
    # "who holds this?" IS answered — as non-liveness detail.
    check("owner=Daniels-MacBook-Air-new:93756" in v.detail,
          "the owner identity is reported; got %r" % v.detail)
    check("lease=live" in v.detail and "scope=local" in v.detail,
          "the lease state and scope are reported; got %r" % v.detail)
    check("age_s=600" in v.detail,
          "the claim age is reported as non-liveness detail; got %r" % v.detail)
    check("not asserted" in v.detail,
          "the reason states that process liveness is NOT asserted; got %r" % v.detail)


@test("T28 EVERY claim-shaped verdict ABSTAINS: unknown, named, no holder_pid (#1777 adversarial B1-B9)")
def t28_claim_verdicts_all_abstain():
    seen = set()
    for readable in (True, False):
        for present in (True, False):
            for scope in ("local", "foreign", "unknown"):
                for lease in ("live", "expired", "unknown"):
                    claims = (_claim(scope=scope, lease=lease),) if present else ()
                    cr = liv.ClaimRead(readable=readable, present=present, claims=claims,
                                       source="origin:x")
                    v = liv.evaluate(_claim_ev(claim_read=cr))
                    check(v.state == "unknown",
                          "readable=%s present=%s scope=%s lease=%s -> %s (must be unknown)"
                          % (readable, present, scope, lease, v.state))
                    check(v.reason in liv.CLAIM_REASONS, "unlisted reason %r" % (v.reason,))
                    check(v.holder_pid is None, "no claim verdict may set holder_pid")
                    # lane_liveness escalates `dead` ONLY; an unknown can never file.
                    check(v.state not in ("dead", "wedged", "idle", "running-quiet"),
                          "a claim-shaped query must never reach a session state; got %s" % v.state)
                    seen.add(v.reason)
    check(seen == set(liv.CLAIM_REASONS),
          "the six reasons must be a PARTITION: reachable+exhaustive; got %s" % sorted(seen))
    check(len(liv.CLAIM_REASONS) == 6, "the reason set is explicit; got %r" % (liv.CLAIM_REASONS,))
    # The five-state vocabulary still has exactly five states — a claim adds no state.
    check(liv.STATES == ("dead", "running-quiet", "wedged", "idle", "unknown"),
          "the state vocabulary is unchanged; got %r" % (liv.STATES,))


@test("T29 session evidence OUTRANKS a claim; dead stays unreachable for a claim (#1777)")
def t29_claims_do_not_override_session_evidence():
    live = _claim(scope="local", lease="live")
    cr = liv.ClaimRead(readable=True, present=True, claims=(live,))
    # (a) A growing transcript is positive liveness evidence — decided first, so a
    #     claim can never suppress it.
    v = liv.evaluate(ev(candidates=[], jsonl_grew=True, claim_read=cr))
    check(v.state == "running-quiet" and v.reason.startswith("jsonl-grew"),
          "a growing lane still reads jsonl-grew over a claim; got %s/%s" % (v.state, v.reason))
    check(v.reason != "claim-held", "the claim must not have decided this verdict")
    # (b) A session lane whose incarnations are gone still reads dead — a claim
    #     attached to it must not change that.
    v2 = liv.evaluate(ev(candidates=[C(11, "absent")], jsonl_grew=False, claim_read=cr))
    check(v2.state == "dead",
          "a claim must not mask a session lane's death; got %s/%s" % (v2.state, v2.reason))
    # (c) `dead` needs a NON-EMPTY candidate set — the vacuity guard (C4) is what
    #     makes a claim-shaped Evidence structurally unable to read dead.
    check(liv.is_dead_evidence([]) is False, "the C4 vacuity guard is load-bearing")
    v3 = liv.evaluate(_claim_ev(candidates=[], jsonl_grew=False, claim_read=cr))
    check(v3.state == "unknown", "a claim-shaped Evidence never reads dead; got %s" % v3.state)


@test("T30 the claim logic is INERT when claim_read is None — existing verdicts unchanged (#1777)")
def t30_claim_logic_inert_without_claim_read():
    # (state, reason, evidence) — the reason is pinned too, because a mutation that
    # silently swaps the ABSTENTION REASON changes what the operator reads.
    cases = (
        ("dead", "incarnations-absent",
         ev(candidates=[C(11, "absent")], jsonl_grew=False, jsonl_age_ms=H)),
        ("unknown", "no-holder-record", ev(candidates=[])),
        ("running-quiet", "jsonl-grew", ev(candidates=[C(11, "holder")], jsonl_grew=True)),
        ("idle", "jsonl-old", ev(candidates=[C(11, "holder")], jsonl_age_ms=25 * H)),
        ("unknown", "ps-unreadable", ev(candidates=[], ps_ok=False)),
        ("unknown", "store-unreadable", ev(candidates=[], store_ok=False)),
        ("unknown", "off-fence", ev(candidates=[C(11, "off-fence")])),
    )
    for want_state, want_reason, e in cases:
        check(e.claim_read is None, "the fixture must exercise the inert path")
        v = liv.evaluate(e)
        check((v.state, v.reason) == (want_state, want_reason),
              "claim logic must be inert for a session caller (want %s/%s, got %s/%s)"
              % (want_state, want_reason, v.state, v.reason))
    check(hasattr(liv, "claim_verdict") and hasattr(liv, "ClaimRead"),
          "the claim vocabulary exists but is reachable only via claim_read")


@test("T31 the mutation harness cannot read a NON-RUNNING test as 'caught' (#1777)")
def t31_mutation_verdict_requires_a_real_failure():
    """Pinned by a direct truth-table assertion, not a paired mutation.

    A mutation is caught only when the paired test RAN and FAILED. The pre-fix
    harness used `returncode != 0`, and `run_tests` ALSO returns 1 when the filter
    matched nothing (``PASS=0 FAIL=0``) — so a renamed test id, or a typo in the
    map, reported every mutation CAUGHT while verifying nothing: a false-PASS
    generator inside the very evidence the suite's mutation claims rest on. The
    decision lives in THIS file, which the harness never mutates, so it is pinned
    where it lives (the same truth table is pinned in `claim_lanes.test.py` L23).
    """
    caught = _mutation_verdict
    check(caught(0, "PASS=1 FAIL=0") is False, "a green run is not a caught mutation")
    check(caught(1, "PASS=0 FAIL=1") is True, "a failed paired test IS caught")
    check(caught(1, "PASS=0 FAIL=0") is False,
          "a filter that matched NO test is not a caught mutation")
    check(caught(1, "  ok   T1 x\nPASS=1 FAIL=0\n") is False, "same, with noise around it")
    check(caught(1, "FAIL T1 x\nPASS=0 FAIL=2\n") is True, "more than one failure counts")
    check(caught(1, "") is False, "an unparseable run is not a caught mutation")


# ══════════════════════════════════════════════════════════════════════════
# The mutation map: each entry reintroduces the defect its test catches.
# ══════════════════════════════════════════════════════════════════════════
# ═══════════════════════════════════════════════════════════════════
# T21 — #5389 (a): the in-flight tool is read from the lane's OWN transcript.
# `docs/ops/fleet-liveness.md` §5 item 2 measured that NO store record carries
# `toolsInFlight`, so `ev.tool` was always None and the veto never fired. The
# fixtures below use pi's REAL entry shape — `timestamp` at the ENTRY level,
# `message` nested — because a shape the parser cannot read is exactly how a
# check silently never matches.
# ═══════════════════════════════════════════════════════════════════
@test("T21 the in-flight tool is derived from the lane's own transcript (#5389 a)")
def t21_tool_from_jsonl():
    d = tempfile.mkdtemp(prefix="liv-jsonl-")
    try:
        path = os.path.join(d, "session.jsonl")

        def real(role, ts_ms, **msg):
            base = {"role": role}
            base.update(msg)
            return {"type": "message", "id": "e", "parentId": None,
                    "timestamp": _iso(ts_ms), "message": base}

        def write(entries):
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("\n".join(json.dumps(e) for e in entries) + "\n")

        started = NOW_MS - 21 * M  # frozen 21 min: past S=20min, inside 4h

        # (a) the tail is an assistant message carrying a call with no result
        #     — a tool IS in flight, and its age is the CALL's age.
        write([
            real("user", started - 60_000, content=[{"type": "text", "text": "go"}]),
            real("assistant", started, stopReason="toolUse",
                 content=[{"type": "toolCall", "name": "bash", "id": "call_A"}]),
        ])
        t = liv.tool_from_jsonl(path, NOW_MS, silence_age_ms=21 * M)
        check(t is not None and t.tools_in_flight == 1, "one call in flight; got %s" % t)
        check(t.name == "bash", "the in-flight call's name; got %r" % t.name)
        check(t.tool_age_ms == 21 * M, "the age is the CALL's age; got %s" % t.tool_age_ms)
        check(t.tool_updates is False and t.cpu_advanced is False and t.cpu_stall_ms == 0,
              "the two underivable fields stay at the FAIL-CLOSED default; got %s" % t)

        # (b) an answered call is not in flight.
        write([
            real("assistant", started, stopReason="toolUse",
                 content=[{"type": "toolCall", "name": "bash", "id": "call_A"}]),
            real("toolResult", started + 1000, toolName="bash", toolCallId="call_A",
                 content=[{"type": "text", "text": "done"}]),
        ])
        check(liv.tool_from_jsonl(path, NOW_MS) is None,
              "a matching toolResult means nothing is in flight")

        # (c) a call the stop reason DISCARDS is not in flight either — the veto
        #     and the turn boundary must not disagree about openness.
        write([real("assistant", started, stopReason="error",
                    content=[{"type": "toolCall", "name": "bash", "id": "call_A"}])])
        check(liv.tool_from_jsonl(path, NOW_MS) is None,
              "`error` discards its calls (CALL_DISCARDING_STOP_REASONS)")

        # (d) a compaction trailer abstains, exactly as the turn boundary does.
        write([
            real("assistant", started, stopReason="toolUse",
                 content=[{"type": "toolCall", "name": "bash", "id": "call_A"}]),
            {"type": "compaction", "summary": "…"},
        ])
        check(liv.tool_from_jsonl(path, NOW_MS) is None,
              "a compaction trailer decides nothing, so no tool is asserted")

        # (e) an UNREADABLE entry timestamp must NOT leave the age UNKNOWN.
        #     An unknown age never expires (`_exceeds(None, ...)` is False) and a
        #     derived tool can reach ONLY the age backstop — so `None` would make
        #     the veto PERMANENT: the lane would read `running-quiet/tool-in-flight`
        #     forever and `idle` would become unreachable (T9: the veto must never
        #     be forever). The fallback is the transcript's OWN mtime, which is a
        #     real measurement and still grows while the file is frozen.
        write([{"type": "message", "id": "e", "message": {
            "role": "assistant", "stopReason": "toolUse",
            "content": [{"type": "toolCall", "name": "bash", "id": "call_A"}]}}])
        os.utime(path, ((NOW_MS - 26 * M) / 1000.0,) * 2)
        unaged = liv.tool_from_jsonl(path, NOW_MS)
        check(unaged is not None and unaged.tool_age_ms is not None,
              "an undated call must fall back to the transcript's age, never None")
        check(abs(unaged.tool_age_ms - 26 * M) <= 2000,
              "the fallback is the transcript's own mtime age; got %s" % unaged.tool_age_ms)
        check(liv.tool_veto_expired(unaged) is False,
              "26min is inside the 4h backstop, so the veto still holds")
        check(liv.tool_veto_expired(dataclasses.replace(unaged, tool_age_ms=5 * H)) is True,
              "and past the 4h backstop it EXPIRES — the veto is BOUNDED (T9)")

        # (g) cycle-3: if the call cannot be dated from ANY source (the entry
        #     stamp is absent AND the file cannot be stat'd) then NO Tool is
        #     asserted. A Tool with an unmeasurable age would make the veto
        #     permanent (`_exceeds(None, bound)` is False) \u2014 the one outcome
        #     T9 forbids \u2014 and the honest reading is the module's own
        #     `jsonl-age-unknown` abstention, never a phantom veto.
        write([{"type": "message", "id": "e", "message": {
            "role": "assistant", "stopReason": "toolUse",
            "content": [{"type": "toolCall", "name": "bash", "id": "call_A"}]}}])
        real_stat = os.stat
        attempts = []

        def flaky(target, *a, **k):
            attempts.append(target)
            if len(attempts) > 1:      # let _last_message_entry read; fail the fallback
                raise OSError("simulated stat failure")
            return real_stat(target, *a, **k)

        try:
            os.stat = flaky
            undatable = liv.tool_from_jsonl(path, NOW_MS)
        finally:
            os.stat = real_stat
        check(len(attempts) >= 2,
              "the fixture must actually reach the mtime fallback; got %d stat(s)" % len(attempts))
        check(undatable is None,
              "an undateable call must assert NO veto (an unmeasurable age would be FOREVER)")

        # (h) #5389 review F2: a FUTURE-dated entry stamp must not pin the age at
        #     0 forever. A writer host with a wrong clock (a VM booting on a bad
        #     RTC before NTP corrects it) stamps the entry ahead of the
        #     classifier's clock; a bare `now - started` clamps to 0 and STAYS 0,
        #     so the 4h AGE backstop is never reached and the veto is PERMANENT —
        #     `idle` becomes unreachable (T9: never forever). The transcript's own
        #     mtime is a genuine LOWER bound on the call's age (the file is written
        #     at or after the call), so it bounds the age from the other side too.
        write([real("assistant", NOW_MS + 10 * H, stopReason="toolUse",
                    content=[{"type": "toolCall", "name": "bash", "id": "call_A"}])])
        os.utime(path, ((NOW_MS - 5 * H) / 1000.0,) * 2)
        future = liv.tool_from_jsonl(path, NOW_MS)
        check(future is not None and future.tool_age_ms is not None,
              "a future-stamped in-flight call is still a tool")
        check(future.tool_age_ms >= 5 * H - 2000,
              "a future stamp is bounded by the transcript's own mtime, never 0; got %s"
              % future.tool_age_ms)
        check(liv.tool_veto_expired(future) is True,
              "and past the 4h backstop it EXPIRES — a future stamp is not a permanent veto (T9)")

        # (f) no file / an empty file is an ABSTENTION, never a tool.
        check(liv.tool_from_jsonl(None, NOW_MS) is None, "no path -> no assertion")
        check(liv.tool_from_jsonl(os.path.join(d, "absent.jsonl"), NOW_MS) is None,
              "a missing transcript -> no assertion")
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ═══════════════════════════════════════════════════════════════════
# T22 — #5389 (b)/(c) on the FLEET side: the veto mirrors the watchdog's new
# rule. CPU is a SPARE signal: `progressing` SUPPRESSES the expiry, and an
# `unknown` channel may not expire it either — it falls to the AGE backstop, so
# the veto is slower but never forever (T9's own law).
# ═══════════════════════════════════════════════════════════════════
@test("T22 the veto requires no-progress evidence; progressing suppresses; unknown falls to the age backstop (#5389 b/c)")
def t22_in_flight_progress_mirror():
    def tool(**kw):
        base = dict(tools_in_flight=1, tool_updates=True)
        base.update(kw)
        return liv.Tool(**base)

    # The sentinel trap, pinned FIRST: `cpu_stall_ms=0` with the latch ARMED is
    # the strongest progress evidence there is (advanced on this very tick),
    # never "unknown". The measured #5387 cut had exactly this shape.
    check(liv.in_flight_progress(tool(cpu_advanced=True, cpu_stall_ms=0)) == "progressing",
          "armed latch + cpu_stall_ms=0 is PROGRESSING, not unknown")
    check(liv.in_flight_progress(tool(cpu_advanced=False, cpu_stall_ms=0)) == "unknown",
          "an unarmed latch is the not-probed sentinel -> unknown")
    check(liv.in_flight_progress(tool(cpu_advanced=True, cpu_stall_ms=31 * M)) == "no-progress",
          "demonstrated work then flat past C=30min -> no-progress")
    check(liv.in_flight_progress(tool(cpu_advanced=True, cpu_stall_ms=29 * M)) == "progressing",
          "flat under C is still progressing")
    # TASK_CPU_STALL_MS=0 disables the channel; the operator did not thereby
    # authorise a cut on it.
    check(liv.in_flight_progress(tool(cpu_advanced=True, cpu_stall_ms=99 * M), 0) == "unknown",
          "a disabled CPU bound reads unknown, never no-progress")
    check(liv.in_flight_progress(tool(cpu_advanced=True, cpu_stall_ms=None)) == "unknown",
          "an unmeasured stall is unknown")

    # (b) silence past S with PROGRESS -> the veto HOLDS (was: expired -> wedged).
    check(liv.tool_veto_expired(tool(cpu_advanced=True, cpu_stall_ms=0,
                                     silence_age_ms=60 * M, tool_age_ms=60 * M)) is False,
          "tool-silence must not expire on a PROGRESSING tool")
    # ...but progress is a reprieve from S, NEVER an exemption from the age
    # backstop: the watchdog's `tool-stall` clause has no CPU conjunct, so it
    # cuts a tool whose CPU is still advancing once the backstop is passed.
    check(liv.tool_veto_expired(tool(cpu_advanced=True, cpu_stall_ms=0,
                                     silence_age_ms=5 * H, tool_age_ms=5 * H)) is True,
          "a PROGRESSING tool is still bounded at the 4h age backstop")
    # silence past S with demonstrated-then-flat CPU -> the watchdog WOULD cut.
    check(liv.tool_veto_expired(tool(cpu_advanced=True, cpu_stall_ms=31 * M,
                                     silence_age_ms=21 * M, tool_age_ms=31 * M)) is True,
          "no-progress past S expires the veto")
    # (c) unknown does NOT expire on S — but it is not forever either.
    check(liv.tool_veto_expired(tool(cpu_advanced=False, silence_age_ms=21 * M,
                                     tool_age_ms=21 * M, turn_active=True)) is False,
          "an unreadable CPU channel may not expire the veto at S")
    check(liv.tool_veto_expired(tool(cpu_advanced=False, silence_age_ms=5 * H,
                                     tool_age_ms=5 * H, turn_active=True)) is True,
          "...but the 4h AGE backstop still bounds it — never forever")

    # F1 (#5389 review, cycle 2): a clause that does NOT fire must fall through
    # to the backstop. A no-progress tool whose silence is still inside S used to
    # hold the veto open at ANY age; the watchdog cuts it at the progress-blind
    # `tool-stall` backstop, so the classifier must too (T9: never forever).
    check(liv.tool_veto_expired(tool(cpu_advanced=True, cpu_stall_ms=31 * M,
                                     silence_age_ms=19 * M, tool_age_ms=5 * H)) is True,
          "a no-progress tool inside S is still bounded by the age backstop")
    check(liv.tool_veto_expired(tool(cpu_advanced=True, cpu_stall_ms=31 * M,
                                     silence_age_ms=None, tool_age_ms=5 * H)) is True,
          "an OMITTED streamAgeMs must not hold the veto open forever either")

    # End-to-end: the SAME evidence reads running-quiet with the fix.
    v = liv.evaluate(ev(candidates=[C(1, "holder")], jsonl_age_ms=60 * M, jsonl_turn=OPEN_TURN,
                        tool=tool(cpu_advanced=True, cpu_stall_ms=0,
                                  silence_age_ms=60 * M, tool_age_ms=60 * M)))
    check(v.state == "running-quiet" and v.reason == "tool-in-flight",
          "a progressing tool keeps the lane off `wedged`; got %s/%s" % (v.state, v.reason))


# ═══════════════════════════════════════════════════════════════════
# T23 — the measured #5387 false cut, reproduced end to end and hermetic:
# a fenced holder, a transcript frozen 21 min, the tail carrying an unanswered
# `bash`. `gather` must derive the tool from that transcript and the lane must
# read `running-quiet/tool-in-flight` — NOT `wedged/turn-open:pending-tool-call`.
# The control (the same evidence with `tool=None`, i.e. today's wiring) is
# asserted too, so the test proves the veto is LOAD-BEARING and not vacuous.
# ═══════════════════════════════════════════════════════════════════
@test("T23 the #5387 false cut: an unanswered transcript call keeps the lane off `wedged` (#5389 a+b)")
def t23_false_cut_reproduced():
    d = tempfile.mkdtemp(prefix="liv-jsonl-")
    try:
        frozen = NOW_MS - 21 * M
        sessions = os.path.join(d, "sessions")
        os.makedirs(os.path.join(sessions, "--x--"))
        sfile = os.path.join(sessions, "--x--", "2026-01-01T00-00-00-000Z_sid-1.jsonl")
        entries = [
            {"type": "message", "id": "a", "timestamp": _iso(frozen - 60_000),
             "message": {"role": "user", "content": [{"type": "text", "text": "grep"}]}},
            # The measured shape: an in-flight `bash` that has streamed and then
            # gone quiet, with the turn still OPEN (no toolResult after it).
            {"type": "message", "id": "b", "timestamp": _iso(frozen),
             "message": {"role": "assistant", "stopReason": "toolUse",
                         "content": [{"type": "toolCall", "name": "bash", "id": "call_A"}]}},
        ]
        with open(sfile, "w", encoding="utf-8") as fh:
            fh.write("\n".join(json.dumps(e) for e in entries) + "\n")
        os.utime(sfile, (frozen / 1000.0, frozen / 1000.0))

        payload = {"sessions": {"sid-1": {"pid": 555, "pidStartSeconds": PROBE_EPOCH,
                                           "cwd": "/x", "agentLifecycle": "idle",
                                           "runtimeStatus": "idle"}}}
        with temp_store(payload) as (store, _sd):
            with ps_env([ps_row(555)]):
                e = liv.gather("sid-1", store_path=store, sessions_dir=sessions, now_ms=NOW_MS)

        check(e.tool is not None and e.tool.tools_in_flight == 1,
              "gather must derive the in-flight tool from the transcript; got %s" % e.tool)
        check(e.jsonl_turn is not None and e.jsonl_turn.stalled is True,
              "the tail is a positively OPEN turn; got %s" % e.jsonl_turn)
        check(e.jsonl_age_ms > liv.STREAM_STALL_MS, "the fixture is frozen past S")

        v = liv.evaluate(e)
        check(v.state == "running-quiet" and v.reason == "tool-in-flight",
              "a lane inside one long read is quiet, never wedged; got %s/%s" % (v.state, v.reason))
        # The row must name the UNWRITTEN call the veto holds on — the same
        # evidence the `wedged` row renders — or the report cannot say which
        # step it is waiting for (#5389 review cycle 1 P1).
        check("call_A" in v.detail,
              "the tool-in-flight verdict names the in-flight call; got %r" % v.detail)

        # THE CONTROL: strip the derived tool (today's wiring, 0 of 1011 records)
        # and the same evidence reads `wedged`. Without this the test could pass
        # on a lane that was never wedged-shaped to begin with.
        v_no_tool = liv.evaluate(dataclasses.replace(e, tool=None))
        check(v_no_tool.state == "wedged",
              "control: with NO tool the same evidence IS wedged; got %s/%s"
              % (v_no_tool.state, v_no_tool.reason))
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ═══════════════════════════════════════════════════════════════════
# T24 — #5389 review (cycle 4, P2). A `length`-truncated assistant message
# carrying tool calls is an OPEN turn whose calls pi has ALREADY FAILED
# (`failToolCallsFromTruncatedMessage`; all 78 measured results after a
# `length`+calls message carry `isError: true`, "Tool call ... was not
# executed"). OPEN and IN FLIGHT are different conditions for this shape: the
# turn is open, but no tool is running. The transcript-derived veto must not
# manufacture one from the truncated message, or the lane stands quiet
# (`running-quiet/tool-in-flight`, held to the 4 h age backstop) where the
# watchdog's zero-tool `stream-stall` cut at S = 20 min — the fail-open
# divergence `docs/ops/fleet-liveness.md` §6 forbids. T18 pins the OPEN half;
# this pins the veto half, so the two can never be conflated again.
# ═══════════════════════════════════════════════════════════════════
@test("T24 a `length`-truncated call is OPEN but NOT in flight: no phantom tool veto (#5389 P2)")
def t24_length_truncated_call_is_not_a_tool():
    d = tempfile.mkdtemp(prefix="liv-length-")
    try:
        path = os.path.join(d, "session.jsonl")
        frozen = NOW_MS - 21 * M  # past S=20min, inside the 4h backstop

        def real(role, ts_ms, **msg):
            base = {"role": role}
            base.update(msg)
            return {"type": "message", "id": "e", "parentId": None,
                    "timestamp": _iso(ts_ms), "message": base}

        # pi's `length` truncation FAILS the message's calls; the turn continues.
        write_entries = [real("assistant", frozen, stopReason="length",
                             content=[{"type": "toolCall", "name": "bash",
                                       "id": "call_LEN"}])]
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("\n".join(json.dumps(e) for e in write_entries) + "\n")
        os.utime(path, (frozen / 1000.0, frozen / 1000.0))

        # (a) The turn boundary still reads OPEN, exactly as T18 pins it.
        turn = liv.turn_from_jsonl(path)
        check(turn is not None and turn.stalled is True
              and turn.reason == "turn-open:pending-tool-call",
              "a `length`+calls turn is still OPEN; got %s" % turn)

        # (b) ... but NO tool is in flight: pi failed the calls, so the veto
        #     abstains rather than manufacturing a tool from the truncation.
        check(liv.tool_from_jsonl(path, NOW_MS, silence_age_ms=21 * M) is None,
              "a `length`-FAILED call is not an in-flight tool; the veto must not "
              "manufacture one from a truncated message")

        # (c) End to end: a frozen, fenced, OPEN length-truncated lane is WEDGED
        #     at S (the watchdog's zero-tool `stream-stall`), never held quiet to
        #     the 4h backstop by a phantom veto.
        tool = liv.tool_from_jsonl(path, NOW_MS, silence_age_ms=21 * M)
        e = ev(candidates=[C(1, "holder")], jsonl_age_ms=21 * M, jsonl_turn=turn,
               tool=tool)
        v = liv.evaluate(e)
        check(v.state == "wedged" and v.reason == "turn-open:pending-tool-call",
              "a phantom veto must not suppress the honest `wedged` verdict; got %s/%s"
              % (v.state, v.reason))
        check("call_LEN" in v.detail,
              "the wedged row names the open (failed) call; got %r" % v.detail)

        # (d) The sibling case is unchanged: `toolUse` IS in flight (T23's
        #     shape), so this test cannot pass by disabling the derivation.
        write_entries = [real("assistant", frozen, stopReason="toolUse",
                             content=[{"type": "toolCall", "name": "bash",
                                       "id": "call_FLY"}])]
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("\n".join(json.dumps(e) for e in write_entries) + "\n")
        os.utime(path, (frozen / 1000.0, frozen / 1000.0))
        flying = liv.tool_from_jsonl(path, NOW_MS, silence_age_ms=21 * M)
        check(flying is not None and flying.tools_in_flight == 1,
              "a `toolUse` call is still derived as in flight; got %s" % flying)
    finally:
        shutil.rmtree(d, ignore_errors=True)


# ══════════════════════════════════════════════════════════════════════════
# THE LOG-LANE AXIS (T32–T55) — a lane that writes a log and no transcript
# ══════════════════════════════════════════════════════════════════════════
# 24 tests, in the same groups the §13 regression contract states (keep the two
# in step — a banner naming only T32–T38 told a reader the axis was 7 tests and
# left T43–T51 covered by nothing the owning section named):
#   T32–T38 VERDICT · T39–T42 ACQUISITION · T43–T44 BINDING · T45–T46 drop-reason
#   + census binding · T47–T49 broken readings + fact-naming · T50–T52 the
#   corroboration and no-verdict population · T53–T54 the `/proc` reader's own
#   abstentions · T55 the abstention-masking refusal.
#
# ⛔ THIS BANNER IS AN INDEX, SO IT IS PINNED BY THE TESTS IT NAMES. It carried the
# PRE-REASSIGNMENT map for a round (`T32–T51`, `20 tests`, "T50 the
# abstention-masking refusal · T51 the /proc reader's own abstention") after the
# #3404 train rebase moved those behaviours to T54/T55 — and it pointed the reader
# at T50, which is the `LOG_STATES` vocabulary pin and stays GREEN when the masking
# guard is deleted. A stale index is how the guard shipped unpinned in the first
# place, so the ids here are the measured ones: T50 = LOG_STATES vocabulary, T51 =
# `gather_log_lane`'s `rc=na` witness, T52 = the no-bound-verdict population,
# T53 = `_sum_subtree`, T54 = the `/proc` reader, T55 = the masking refusal.
#
# These are the MUTATION tests the 2026-11-03 measurement demands. Each one is
# stated so that it FAILS against the pre-fix behaviour (for the VERDICT group
# that behaviour is a reader keyed on the log's mtime, with one state for "not
# growing"): the paired Mutation below re-introduces exactly that behaviour and
# the suite reports the test RED.
def LR(**kw):
    base = dict(readable=True, present=True, path="/tmp/L-x.log")
    base.update(kw)
    return liv.LogRead(**base)


@test("T32 a static LOG + a growing TRANSCRIPT reads `working` — log mtime is not liveness")
def t32():
    # The `pi -p` shape: the log froze 40 minutes ago while the lane works hard.
    # mtime alone says "dead". The transcript's growth says "working".
    v = liv.log_lane_verdict(LR(size_delta=0, transcript_grew=True, cpu_delta_cs=0,
                                alive=True, age_ms=40 * M))
    check(v.state == "working",
          "a static log with a growing transcript is WORKING; got %s/%s" % (v.state, v.reason))
    check(v.reason == "progress:transcript", "the reason names the signal; got %r" % v.reason)

    # …and the `pi -p --no-session` shape, which has NO transcript at all: the
    # CPU delta on the lane's process tree is the signal that survives a silent
    # tool call. 154 CPU-seconds burned = tortoise #5387's measured lane.
    v2 = liv.log_lane_verdict(LR(size_delta=0, transcript_grew=None, cpu_delta_cs=15_400,
                                 alive=True, age_ms=3 * H))
    check(v2.state == "working" and v2.reason == "progress:cpu",
          "a CPU-advancing lane with a byte-identical log is WORKING; got %s/%s"
          % (v2.state, v2.reason))


@test("T33 a lane whose process EXITED with no verdict is `no-verdict`, never `frozen`")
def t33():
    for age in (10 * M, 3 * H, 30 * H):
        v = liv.log_lane_verdict(LR(alive=False, verdict="", size_delta=0,
                                    transcript_grew=False, cpu_delta_cs=0, age_ms=age))
        check(v.state == "no-verdict",
              "an exited process that told us nothing reads `no-verdict`, got %s (age %d)"
              % (v.state, age))
        check(v.state != "frozen", "an exited process is TERMINAL, never frozen")
        check("the process ended and wrote no verdict" in v.detail,
              "the detail says what happened; got %r" % v.detail)
    # And it is the SAME answer through the dispatcher a consumer calls.
    v = liv.evaluate(liv.Evidence(log_read=LR(alive=False, verdict="")))
    check(v.state == "no-verdict", "evaluate() reaches the log axis; got %s" % v.state)


@test("T34 static log + static transcript + zero CPU delta for the WINDOW reads `frozen`")
def t34():
    v = liv.log_lane_verdict(LR(alive=True, size_delta=0, transcript_grew=False,
                                cpu_delta_cs=0, age_ms=liv.LOG_FREEZE_MS + M))
    check(v.state == "frozen", "both signals flat past the window is frozen; got %s/%s"
          % (v.state, v.reason))
    check("freeze_ms=%d" % liv.LOG_FREEZE_MS in v.detail,
          "frozen STATES its inactivity window; got %r" % v.detail)
    check("window_ms=%d" % liv.LOG_WINDOW_MS in v.detail,
          "…and names the SAMPLE window separately, so a reader can tell them apart; got %r"
          % v.detail)
    # A sub-tolerance CPU twitch is NOT progress (the stated tolerance does work).
    v2 = liv.log_lane_verdict(LR(alive=True, size_delta=0, transcript_grew=False,
                                 cpu_delta_cs=liv.LOG_CPU_TOL_CS, age_ms=liv.LOG_FREEZE_MS + M))
    check(v2.state == "frozen", "a delta at the tolerance is NOT progress; got %s" % v2.state)
    # …and INSIDE the window a flat stretch is the fleet's normal resting state.
    v3 = liv.log_lane_verdict(LR(alive=True, size_delta=0, transcript_grew=False,
                                 cpu_delta_cs=0, age_ms=liv.LOG_FREEZE_MS - M))
    check(v3.state == "working" and v3.reason == "within-window",
          "flat but inside the window is not frozen; got %s/%s" % (v3.state, v3.reason))


@test("T35 a lane with NO log and NO transcript is the ABSTENTION, never `dead`")
def t35():
    v = liv.log_lane_verdict(liv.LogRead(readable=False, present=False, path=""))
    check(v.state == "unknown", "an absent log is an abstention; got %s/%s" % (v.state, v.reason))
    check(v.state != "dead" and v.state != "no-verdict",
          "an absence is NOT a death witness (the `no-log-evidence` refusal)")
    check(v.reason == "log-unreadable", "the reason is named; got %r" % v.reason)
    # A lane whose signals could not be READ abstains too — never "flat".
    v2 = liv.log_lane_verdict(LR(alive=True, size_delta=None, transcript_grew=None,
                                 cpu_unreadable=True, age_ms=3 * H))
    check(v2.state == "unknown" and v2.reason == "no-progress-signal-readable",
          "an unreadable signal must never convict; got %s/%s" % (v2.state, v2.reason))
    # ⛔ AND ONE UNREADABLE SIGNAL IS ENOUGH (the `or` conjunct). With `and` this case
    # fell through to `frozen`: a readable-but-flat log plus an unreadable CPU channel
    # is EXACTLY the shape of a lane working through a long silent tool call, so the
    # conjunction would have rebuilt the log-mtime defect inside the fix.
    v3 = liv.log_lane_verdict(LR(alive=True, size_delta=0, transcript_grew=False,
                                 cpu_unreadable=True, cpu_delta_cs=None,
                                 age_ms=liv.LOG_FREEZE_MS + H))
    check(v3.state == "unknown",
          "a flat log with an UNREAD CPU channel is an abstention, never frozen; got %s"
          % v3.state)
    v4 = liv.log_lane_verdict(LR(alive=True, size_delta=None, transcript_grew=True,
                                 cpu_delta_cs=0, age_ms=liv.LOG_FREEZE_MS + H))
    check(v4.state == "working",
          "a growing transcript with an unread log delta is still WORKING (progress is "
          "a veto, not a conjunction); got %s" % v4.state)
    # ⛔ A NEGATIVE DELTA IS A BROKEN READING, NOT A FLAT ONE. A stable subtree cannot
    # LOSE CPU, so a negative delta means one of the two reads was incomplete — the
    # same rule `lane-reap.sh` states for its own two-sample CPU gate. Read as "flat",
    # it froze a lane that may be working (measured with real `ps`: a silent tool loop
    # spawning short-lived CPU children read -200 cs on 2 of 5 trials).
    v5 = liv.log_lane_verdict(LR(alive=True, size_delta=0, transcript_grew=False,
                                 cpu_delta_cs=-200, age_ms=liv.LOG_FREEZE_MS + H))
    check(v5.state == "unknown" and v5.reason == "no-progress-signal-readable",
          "a negative CPU delta abstains, never freezes; got %s/%s" % (v5.state, v5.reason))


@test("T36 the log axis is INERT for session queries, and cannot mask session evidence (#1777 B7)")
def t36():
    # (a) INERT: with no log_read the ladder answers exactly as it always has.
    base = ev(jsonl_grew=False, jsonl_age_ms=H, candidates=[])
    check(liv.evaluate(base).reason == "no-holder-record",
          "the session ladder is untouched when log_read is None")
    check(liv.evaluate(ev(log_read=None, candidates=[])).reason == "no-holder-record",
          "an explicit None is the same as an absent field")
    # (b) B7: BOTH kinds of evidence in one query is REFUSED by name, not resolved
    # by whichever axis happens to be checked first.
    v = liv.evaluate(ev(log_read=LR(alive=False, verdict="finished")))
    check(v.state == "unknown" and v.reason == "log-read-on-session-query",
          "a log read on a session query is refused by name; got %s/%s" % (v.state, v.reason))
    # (c) THE TREE'S STEP 2/3 SLOTS ARE EVIDENCE ON THE SAME AXIS (rebase union of #3382).
    #     Neither side of that merge wrote this clause: on main the two slots did not
    #     exist, and on the #3382 branch this guard did not — so a union that left them
    #     off lets the log axis silently DISCARD a CPU delta or in-flight child the
    #     caller handed us. Same #1777 B7 shape, introduced by the merge itself.
    for kw in ({"cpu": liv.CpuSample(advanced=True, delta_s=1.5)},
               {"child": liv.ChildEvidence(sid="c-1", in_flight=True)}):
        q = liv.Evidence(log_read=LR(alive=True, size_delta=0, cpu_delta_cs=0, age_ms=H), **kw)
        v = liv.evaluate(q)
        check(v.state == "unknown" and v.reason == "log-read-on-session-query",
              "a log read beside %s is refused by name; got %s/%s"
              % (sorted(kw), v.state, v.reason))
    # (d) AND THE INERT DIRECTION: `None` is NOT evidence, so an explicit None slot
    #     must not trip the refusal — otherwise the new clause would silently disable
    #     the whole log axis for every caller that constructs Evidence positionally.
    v = liv.evaluate(liv.Evidence(log_read=LR(alive=True, size_delta=0, cpu_delta_cs=0,
                                              age_ms=H), cpu=None, child=None))
    check(v.reason != "log-read-on-session-query",
          "an explicit None CPU/child slot is not evidence; got %s/%s" % (v.state, v.reason))


@test("T37 the bound's verdict is PARSED, and only a verdict WITH A CLEAN rc means finished")
def t37():
    line = ("[lane-bound] VERDICT verdict=finished tag=lane pid=42 rc=0 elapsed=612s "
            "wall_bound=3300s idle_bound=1200s silent=3s bytes=9124 bytes_delta=0 "
            "cpu_cs=15400 cpu_delta_cs=1200 tol_cs=10 cpu_unreadable=0 signal=none log=/tmp/L-x.log")
    check(liv.parse_bound_verdict(line) == "finished", "the real line parses")
    check(liv.parse_bound_line(line) == ("finished", "0"),
          "the rc travels with the verdict; got %r" % (liv.parse_bound_line(line),))
    check(liv.parse_bound_verdict("nothing here") == "", "no line is NO verdict, not some verdict")
    check(liv.parse_bound_verdict("[lane-bound] VERDICT verdict=invented-later rc=0") == "",
          "an unrecognised verdict token is NOT adopted (it would decide an unmodelled state)")
    check(liv.parse_bound_verdict("".join([line, "\n"]) + line) == "finished",
          "the LAST line wins (one status line, but a re-run may append)")
    # ⛔ THE LAST LINE WINS EVEN WHEN ITS TOKEN IS UNRECOGNISED. Keeping the last
    # RECOGNISED verdict adopts a STALE one: `…finished…` then `…needs-review…` read as
    # `finished` — the false-PASS class this axis exists to remove.
    check(liv.parse_bound_line(line + "\n[lane-bound] VERDICT verdict=needs-review tag=t rc=0\n")
          == ("", None),
          "an unrecognised FINAL token is no-verdict, never the previous verdict")
    # ⛔ …AND THE *LINE* MUST BE LOCATED, NOT THE TOKEN. A final marker whose token the
    # token regex cannot match (uppercase, absent, or spaced) is still the FINAL LINE, so
    # it must yield NO VERDICT — not silently promote the previous `finished`. Measured
    # before this fix: all three cases below returned ('finished', '0').
    for final in ("[lane-bound] VERDICT verdict=FINISHED tag=t pid=7 rc=0",
                  "[lane-bound] VERDICT tag=t pid=7 rc=0",
                  "[lane-bound] VERDICT verdict = stalled tag=t pid=7 rc=0"):
        check(liv.parse_bound_line(line + "\n" + final + "\n") == ("", None),
              "an unmatchable FINAL marker is no-verdict, never the previous one: %r" % final)
        # …and the pid is read off that SAME final line, so the two parsers cannot
        # disagree about which line is "the line" (they did while each kept its own
        # last-MATCH loop).
        check(liv.parse_bound_pid(line + "\n" + final + "\n") == "7",
              "the pid comes from the FINAL line, not the earlier one: %r" % final)
    # ⛔ `rc=` is the LAST one on the line: a non-greedy match took the first, so an
    # earlier `tag=rc=7` made a completed lane read `no-verdict`.
    check(liv.parse_bound_line("[lane-bound] VERDICT verdict=finished tag=rc=7 pid=42 rc=0\n")
          == ("finished", "0"),
          "the real rc= wins over an earlier rc=-shaped field")
    # ⛔ AND THE rc TOKEN IS BOUNDED: an exit status is a small number, so a runaway
    # token is UNREADABLE and abstains rather than being interpolated into the reason.
    # ⛔ AND THE UNREADABLE CASE IS ITS OWN FACT (`"?"`), NOT "absent" (`None`). Collapsing
    # them made the verdict publish "no rc= on the line" over a line that carried one.
    check(liv.parse_bound_line("[lane-bound] VERDICT verdict=finished pid=1 rc=%s\n"
                               % ("9" * 40)) == ("finished", "?"),
          "a runaway rc token is PRESENT-BUT-UNREADABLE, not absent")
    check(liv.parse_bound_line("[lane-bound] VERDICT verdict=finished pid=1 rc=0x0\n")
          == ("finished", "?"), "a non-numeric rc token is present-but-unreadable")
    check(liv.parse_bound_line("[lane-bound] VERDICT verdict=finished pid=1\n")
          == ("finished", None), "a line with NO rc= is the ABSENT fact")
    # …and the verdict's DETAIL must say which of the two it actually saw.
    _v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="?"))
    check(_v.state == "unknown" and _v.reason == "finished-rc-unreadable",
          "a present-but-unreadable rc abstains; got %s/%s" % (_v.state, _v.reason))
    check("PRESENT and UNREADABLE" in (_v.detail or ""),
          "…and says it was PRESENT; got %r" % (_v.detail,))
    _v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc=None))
    check("no readable `rc=` was supplied" in (_v.detail or ""),
          "…while an absent rc says it was not supplied; got %r" % (_v.detail,))
    check("on the line" not in (_v.detail or ""),
          "…and neither wording claims a LINE (the census has none); got %r" % (_v.detail,))
    check(liv.parse_bound_line("[lane-bound] VERDICT verdict=finished pid=1 rc=255\n")
          == ("finished", "255"), "a real 3-digit status is still read")

    # ⛔ `verdict=finished` IS NOT "the turn completed". `lane-bound.sh` writes it
    # whenever NO BOUND FIRED and puts the child's real status in `rc=` on the same
    # line — MEASURED: `lane-bound.sh run --log L -- sh -c 'exit 7'` emits
    # `verdict=finished … rc=7`. Reading that as `finished` is a false PASS over lost
    # work: nobody re-dispatches it.
    v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="7"))
    check(v.state == "no-verdict", "a crashed lane under verdict=finished is NOT finished; got %s"
          % v.state)
    check(v.reason == "bound-finished-rc:7", "the rc is named; got %r" % v.reason)
    # `na` is `watch` mode's UNCONDITIONAL shape (`lane-bound.sh`'s `V_RC=na`), and `watch`
    # is the mode `spawn-gate.sh`'s `run_agent` uses for EVERY lane/fixer/worker.
    # `run` mode — the only one that puts the child's real status on the
    # bound line — is never used by the fleet. So `rc=na` carries NO completion fact:
    # a lane that COMPLETED and a lane that CRASHED / was OOM-killed / died to an
    # external signal write the identical `verdict=finished rc=na`. Accepting
    # `na` on its own made the rc conjunct INERT for the whole production population.
    # It must be CORROBORATED by the launcher's own `[timeout] agent … rc=` line.
    v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="na"))
    check(v.state == "unknown" and v.reason == "finished-rc-uncorroborated",
          "`rc=na` alone is NOT completion evidence; got %s/%s" % (v.state, v.reason))
    v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="na", runner_rc="0"))
    check(v.state == "finished", "`rc=na` corroborated by a launcher rc=0 is finished; got %s"
          % v.state)
    for bad_rc in ("7", "137", "1"):
        v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="na", runner_rc=bad_rc))
        check(v.state == "no-verdict",
              "`rc=na` + a launcher rc=%s is NOT finished; got %s" % (bad_rc, v.state))
        check(v.reason == "bound-finished-runner-rc:%s" % bad_rc,
              "the launcher's rc is named; got %r" % v.reason)
    # ⛔ THE LAUNCHER IS CONSULTED FOR EVERY ACCEPTED `rc=`, NOT ONLY `na` (review P1).
    # §13.4's `no-verdict` row says a non-zero `rc=` "on the bound line OR ON THE
    # LAUNCHER LINE" is `no-verdict`, while its own `rc=0` row said the launcher is "not
    # consulted" — and the code implemented the narrower one. Measured before this pin:
    # `LogRead(verdict="finished", rc="0", runner_rc="7")` -> `finished`, a false PASS of
    # exactly the class this axis exists to remove. `rc=0` only reaches here from `run`
    # mode (production is `watch`: `V_RC=na`), a hand-edited `$log.lanebound`, or a foreign
    # producer — the population where a disagreement must resolve FAIL-CLOSED.
    v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="0", runner_rc="7"))
    check(v.state == "no-verdict" and v.reason == "bound-finished-runner-rc:7",
          "`rc=0` + a launcher rc=7 DISAGREE, so completion is not established; got %s/%s"
          % (v.state, v.reason))
    # …and the agreement/absence directions still complete, so the guard is not a blanket
    # refusal of the `run`-mode shape.
    for ok_runner in ("0", None):
        v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="0",
                                    runner_rc=ok_runner))
        check(v.state == "finished",
              "`rc=0` with the launcher rc=%r still completes; got %s"
              % (ok_runner, v.state))
    # ⛔ THE LAUNCHER LINE IS PARSED LAST-WINS, and its pid is what binds it to an
    # incarnation (an earlier dispatch's `[timeout]` line is still in the same log).
    check(liv.parse_runner_line(
        "[timeout] agent pid=4242 wall_limit=3300s elapsed=9s rc=7\n"
        "[timeout] agent pid=4242 wall_limit=3300s elapsed=99s rc=0") == ("4242", "0"),
          "the LAST launcher rc= wins")
    check(liv.parse_runner_line("no launcher line here") == ("", None),
          "no launcher line is no witness, never rc=0")
    # ⛔ AND AN UNREADABLE LAUNCHER STATUS IS NO WITNESS EITHER — at the VERDICT door, not
    # just in the parser. The shipped producer is strict (`\brc=(\d{1,3})\b`), so only a
    # DIRECT caller reaches the door with a junk token; consuming it raw decoded any
    # non-"0" value as "the child did NOT complete" — including `""` (the census's own
    # "present but not read" shape) — and interpolated a runaway token whole into
    # `reason`. The doc's matrix already promises `unknown` for this row.
    for junk_runner in ("0x0", "exit:0", "\u00b2", "9" * 400, ""):
        v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="na",
                                   runner_rc=junk_runner))
        check(v.state == "unknown" and v.reason == "finished-rc-uncorroborated",
              "an unreadable launcher status must ABSTAIN at the door; got %s/%s"
              % (v.state, v.reason))
        check(len(v.reason) < 64,
              "…and must not be interpolated into the reason; got %d chars" % len(v.reason))
    for good_runner in ("7", "137", "255"):
        v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="na",
                                    runner_rc=good_runner))
        check(v.state == "no-verdict"
              and v.reason == "bound-finished-runner-rc:%s" % good_runner,
              "a real launcher status is still named; got %s/%s" % (v.state, v.reason))
    # An rc that cannot be read is an ABSTENTION, never an assumed success.
    v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc=None))
    check(v.state == "unknown" and v.reason == "finished-rc-unreadable",
          "a verdict without a readable rc abstains; got %s/%s" % (v.state, v.reason))
    # ⛔ AN UNREADABLE `rc` IS NOT A NEGATIVE FACT AT *THIS* DOOR EITHER. Both shipped
    # producers apply a 1-10-digit-or-`na` allow-list, but a DIRECT caller — the reader
    # §13.5 says is next — could hand the verdict function any token, and it published
    # `bound-finished-rc:0x0`: the positive claim "the child did NOT complete" from nothing
    # readable, which is the shape the census column had to be fixed for. Same for a
    # runaway token, which was interpolated whole into `reason`.
    for junk_rc in ("0x0", "exit:0", "\u00b2", "9" * 40):
        v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc=junk_rc))
        check(v.state == "unknown" and v.reason == "finished-rc-unreadable",
              "an unreadable rc token must ABSTAIN at the verdict door too; got %s/%s"
              % (v.state, v.reason))
        check(len(v.reason) < 64,
              "…and must not be interpolated into the reason; got %d chars" % len(v.reason))
    # …while a REAL status still names itself, so the guard is not a blanket abstain.
    for good_rc in ("7", "255", "137"):
        v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc=good_rc))
        check(v.state == "no-verdict" and v.reason == "bound-finished-rc:%s" % good_rc,
              "a real non-zero status is still named; got %s/%s" % (v.state, v.reason))

    # A bound KILL is real death (mechanism 3), and it must not read `finished`.
    for killed in ("stalled", "exceeded-wallclock"):
        v = liv.log_lane_verdict(LR(alive=False, verdict=killed, rc="143"))
        check(v.state == "dead",
              "verdict=%s is real death, not a finish; got %s" % (killed, v.state))
        check(v.reason == "bound-verdict:%s" % killed, "the verdict is named; got %r" % v.reason)
    v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="0"))
    check(v.state == "finished" and v.reason == "bound-verdict:finished",
          "verdict=finished with rc=0 is `finished`; got %s/%s" % (v.state, v.reason))

    # ⛔ A RECOGNISED VERDICT WITH NO `rc=` ABSTAINS (it must reach
    # `finished-rc-unreadable`), it must NOT be swallowed into "no verdict".
    check(liv.parse_bound_line("[lane-bound] VERDICT verdict=finished tag=t pid=1 elapsed=5s")
          == ("finished", None), "a recognised verdict with no rc= keeps its token")
    check(liv.log_lane_verdict(LR(alive=False, verdict="finished", rc=None)).reason
          == "finished-rc-unreadable", "…and abstains rather than guessing")
    # ⛔ an `rc=` in a LATER field must not supply the exit status
    check(liv.parse_bound_line(
        "[lane-bound] VERDICT verdict=finished tag=t pid=1 rc=0 log=/tmp/L-rc=5.log")
        == ("finished", "0"), "the rc= scan stops at ` log=`")
    # ⛔ AN UNMODELLED TOKEN IS NOT A VERDICT, even when a direct caller supplies one
    # (the reader §13.5 says is next must not be able to turn a new spelling into `dead`).
    v = liv.log_lane_verdict(LR(alive=False, verdict="needs-review", rc="0"))
    check(v.state == "no-verdict",
          "an unmodelled verdict token must not publish `dead`; got %s/%s" % (v.state, v.reason))


@test("T38 the three lanes MEASURED on 2026-11-03 decide correctly (the before/after table)")
def t38():
    # `land-10762`: log frozen 18:46, called dead at 19:07 (21 min), and its tail is
    # `session (27 turns, 2 PRs) saved` + the reflect-hook ran. It FINISHED.
    v = liv.log_lane_verdict(LR(alive=False, verdict="finished", rc="0", size_delta=0,
                                transcript_grew=None, cpu_delta_cs=0, age_ms=21 * M,
                                size=412))
    check(v.state == "finished", "land-10762 finished; got %s/%s" % (v.state, v.reason))
    # `harness-provision-cells`: 210 B artefact, `[verification-gate] ✅ 7 files verified`
    # + `[review-enforcer] ✅ 3 reviewer dispatches`, no lane-bound verdict line at all.
    v = liv.log_lane_verdict(LR(alive=False, verdict="", size=210, size_delta=0,
                                cpu_delta_cs=0, age_ms=60 * M))
    check(v.state == "no-verdict",
          "harness-provision-cells finished without a verdict ⇒ `no-verdict`; got %s" % v.state)
    check(v.state != "dead", "a finished lane must never read dead")
    # `p0-10537` / `p0-5064`: genuinely frozen — re-dispatch was necessary.
    v = liv.log_lane_verdict(LR(alive=True, size_delta=0, transcript_grew=False,
                                cpu_delta_cs=0, age_ms=3 * H))
    check(v.state == "frozen", "a genuinely frozen lane reads frozen; got %s" % v.state)


@test("T39 `_cpu_time_cs` accepts BOTH platforms' `ps` time spellings, and a bad row abstains")
def t39():
    # GNU: mm:ss / hh:mm:ss / dd-hh:mm:ss.  BSD/macOS: MM:SS.cc / HH:MM:SS.cc.
    cases = {
        "00:00": 0, "00:03": 300, "1:02": 6200, "01:02:03": 372300,
        "2-01:02:03": 17652300,
        # ⛔ THE MAC SHAPE. The Mac is where `cmux.app` fleet ancestry (and therefore
        # the fleet's lanes) lives, so rejecting the fractional form made S2
        # permanently unreadable there.
        "0:00.50": 50, "1:02.33": 6233, "1:02:03.45": 372345,
        "": None, "garbage": None, "1:99": None, "1:02:60": None,
        # ⛔ A DIGIT RUN LONGER THAN ANY REAL `time=` FIELD IS NOT A TIME. `.isdigit()`
        # admits 5000 digits and `int()` then raises "Exceeds the limit (4300 digits)" —
        # where this function's contract, and `subtree_cpu_cs`'s, is `None`. The DAYS
        # component is bounded too, so the raise cannot come back through that field.
        "9" * 5000: None, ("9" * 4301) + "-00:01": None,
        "9" * 7: None, ("9" * 7) + "-00:01:00": None,
        "\u00b2:00": None, "1:\u00b200": None,
    }
    for text, want in cases.items():
        got = liv._cpu_time_cs(text)
        check(got == want, "_cpu_time_cs(%r) => %r, wanted %r" % (text, got, want))

    d = tempfile.mkdtemp(prefix="liv-ps-")
    try:
        table = os.path.join(d, "table")
        shim = os.path.join(d, "ps")

        def run(body):
            with open(table, "w", encoding="utf-8") as fh:
                fh.write(body)
            with open(shim, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\ncat %s\n" % table)
            os.chmod(shim, 0o755)
            return liv.subtree_cpu_cs(100, ps_bin=shim)

        # root 100 (1 s) + child 101 (2 s) + grandchild 102 (0.5 s) = 3.5 s = 350 cs
        got = run("100 1 00:01\n101 100 00:02\n102 101 0:00.50\n200 1 09:00\n")
        check(got == 350, "the subtree sum is root+descendants only; got %r" % (got,))
        # An unparseable row INSIDE the subtree abstains the whole total — a smaller
        # total is how a busy tree reads flat.
        got = run("100 1 00:01\n101 100 nope\n")
        check(got is None, "an unread member abstains the total, never undercounts; got %r" % (got,))
        # …but an unparseable row OUTSIDE it is irrelevant.
        got = run("100 1 00:01\n999 1 nope\n")
        check(got == 100, "a sibling's bad row does not affect our subtree; got %r" % (got,))
        check(liv.subtree_cpu_cs(4242, ps_bin=shim) is None, "an absent pid is not 0 CPU")
        check(liv.subtree_cpu_cs(100, ps_bin=os.path.join(d, "nope")) is None,
              "an unreadable ps is an abstention")
        # ⛔ `_parent_of` MUST NOT RAISE EITHER. It reaches its `ps` fallback when `/proc`
        # has no row (an exited pid), and it is called from the BINDING path — i.e. exactly
        # when a terminal state is being decided. `.isdigit()` admits a 5000-digit run and
        # `int()` then raises, where this helper's contract is `None`.
        dead_pid = 2 ** 31 - 1          # never live, so /proc always misses
        for junk in ("9" * 5000, "\u00b2", "abc"):
            with open(table, "w", encoding="utf-8") as fh:
                fh.write(junk + "\n")
            with open(shim, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\ncat %s\n" % table)
            os.chmod(shim, 0o755)
            old_ps = os.environ.get("PS_BIN")
            os.environ["PS_BIN"] = shim
            try:
                got_parent = liv._parent_of(dead_pid)
            finally:
                if old_ps is None:
                    os.environ.pop("PS_BIN", None)
                else:
                    os.environ["PS_BIN"] = old_ps
            check(got_parent is None,
                  "an unreadable ppid row abstains, never raises: %r -> %r"
                  % (junk[:12], got_parent))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T40 `gather_log_lane` turns every failure path into the ABSTENTION, never a state")
def t40():
    d = tempfile.mkdtemp(prefix="liv-log-")
    try:
        log = os.path.join(d, "L-x.log")
        vfile = os.path.join(d, "verdict")
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("working...\n")

        lr = liv.gather_log_lane(log, os.getpid(), sample=False, now_ms=NOW_MS)
        check(lr.readable and lr.present, "the log reads")
        check(lr.size == 11, "the size is read; got %r" % (lr.size,))
        check(lr.verdict == "", "no verdict line means no verdict; got %r" % (lr.verdict,))
        check(lr.size_delta is None and lr.cpu_delta_cs is None,
              "with sample=False the deltas are NOT READ (None), never 0")
        check(lr.alive is None, "an unfenceable pid (no start time) is an ABSTENTION")
        check(liv.evaluate(liv.Evidence(log_read=lr)).state == "unknown",
              "an unreadable identity/CPU abstains")

        # ⛔ THE SECOND SAMPLE HAS ITS OWN FAILURE ARM, AND IT HAD ZERO COVERAGE. A log
        # that disappears between the two readings must abstain (`unreadable-on-second-read`)
        # and must NOT hand back a fabricated flat `size_delta=0` — the same "an unread value
        # is not zero" rule as the mode-000 case, one door down. Replacing that arm with
        # `lr.size_delta = 0` used to leave the suite at PASS=57 FAIL=0, which also made this
        # test's own title ("every failure path") untrue.
        vanish = os.path.join(d, "L-vanish.log")
        with open(vanish, "w", encoding="utf-8") as fh:
            fh.write("working...\n")

        def _unlink_then_sleep(_seconds):
            os.unlink(vanish)

        lr = liv.gather_log_lane(vanish, os.getpid(), sample=True,
                                 sleep_fn=_unlink_then_sleep, now_ms=NOW_MS)
        check(not lr.readable and (lr.detail or "").startswith("unreadable-on-second-read:"),
              "a log that vanishes between samples is UNREADABLE, said so; got readable=%r "
              "detail=%r" % (lr.readable, lr.detail))
        check(lr.size_delta is None,
              "and its byte channel is NOT published as a flat 0; got %r" % (lr.size_delta,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "unknown" and v.reason == "log-unreadable",
              "so it ABSTAINS; got %s/%s %s" % (v.state, v.reason, v.detail))

        lr = liv.gather_log_lane(os.path.join(d, "nope.log"), os.getpid(), sample=False,
                                 now_ms=NOW_MS)
        check(not lr.readable and not lr.present, "absent is absent")
        check(liv.evaluate(liv.Evidence(log_read=lr)).state == "unknown",
              "an absent log must never publish a state")

        lr = liv.gather_log_lane(d, os.getpid(), sample=False, now_ms=NOW_MS)
        check(not lr.readable and lr.present, "present-but-unreadable is its own fact")
        check((lr.detail or "").startswith("not-a-regular-file:"),
              "and it NAMES that fact (`not-a-regular-file:`), rather than reporting a generic "
              "unreadable — the doc gives them different reasons and a reader routes on it; "
              "got %r" % (lr.detail,))
        check(liv.evaluate(liv.Evidence(log_read=lr)).state == "unknown",
              "an unreadable log must never publish a state")

        # ⛔ A REGULAR FILE THAT STATS BUT CANNOT BE OPENED IS THE SAME FACT (measured
        # false FROZEN). `S_ISREG` alone decided `readable`, so a mode-000 log passed the
        # check, `_log_tail` swallowed the EACCES and returned "", and the second sample
        # computed `size_delta = st_size - st_size = 0` from a channel it never read —
        # published as a positively FLAT one, so a LIVE lane read `frozen/no-progress
        # bytes_delta=0`. `skip` on a platform where the mode cannot be enforced (root).
        noperm = os.path.join(d, "L-noperm.log")
        with open(noperm, "w", encoding="utf-8") as fh:
            fh.write("working...\n")
        os.utime(noperm, (NOW_MS / 1000.0 - 7200, NOW_MS / 1000.0 - 7200))
        os.chmod(noperm, 0)
        try:
            _probe = open(noperm, "rb")
        except OSError:
            _can_enforce = True
        else:
            _probe.close()
            _can_enforce = False   # running as root: mode 000 does not deny us
        if _can_enforce:
            lr = liv.gather_log_lane(noperm, os.getpid(), sample=True, sleep_fn=lambda _s: None,
                                     now_ms=NOW_MS)
            check(lr.present and not lr.readable,
                  "a mode-000 regular file is PRESENT but NOT READABLE; got present=%r "
                  "readable=%r detail=%r" % (lr.present, lr.readable, lr.detail))
            check(lr.size_delta is None,
                  "its byte channel must NOT be published as a flat 0; got %r" % (lr.size_delta,))
            v = liv.evaluate(liv.Evidence(log_read=lr))
            check(v.state == "unknown" and v.reason == "log-unreadable",
                  "a mode-000 log ABSTAINS, never `frozen` (measured: it froze a live lane); "
                  "got %s/%s %s" % (v.state, v.reason, v.detail))
        os.chmod(noperm, 0o600)

        # the verdict FILE outranks the log's tail, and the rc travels with it
        me = os.getpid()
        with open(log, "a", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=stalled tag=t pid=%d rc=143 foo=1\n" % me)
        with open(vfile, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=t pid=%d rc=0 foo=1\n" % me)
        lr = liv.gather_log_lane(log, me, verdict_file=vfile, sample=False, now_ms=NOW_MS)
        check((lr.verdict, lr.rc) == ("finished", "0"),
              "the verdict file wins and its rc travels; got %r" % ((lr.verdict, lr.rc),))
        check(lr.verdict_source == "verdict-file", "the source is declared; got %r" % lr.verdict_source)
        lr = liv.gather_log_lane(log, me, sample=False, now_ms=NOW_MS)
        check((lr.verdict, lr.rc, lr.verdict_source) == ("stalled", "143", "log"),
              "the log tail is the fallback; got %r"
              % ((lr.verdict, lr.rc, lr.verdict_source),))

        # (e) a GENUINELY absent pid with a readable log is the TERMINAL branch: the tree
        # is gone and there is no usable verdict, so `no-verdict` — never `frozen`. A
        # reaped child's pid is deterministically absent from `ps`.
        clean_log = os.path.join(d, "L-no-verdict.log")
        with open(clean_log, "w", encoding="utf-8") as fh:
            fh.write("finished its work, said nothing\n")
        child = subprocess.Popen([sys.executable, "-c", "pass"])
        dead_pid = child.pid
        child.wait()
        lr = liv.gather_log_lane(clean_log, dead_pid, sample=False, now_ms=NOW_MS)
        check(lr.alive is False, "a reaped pid is positively absent; got %r" % (lr.alive,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "no-verdict", "absent tree + no verdict is `no-verdict`; got %s" % v.state)
        check(v.state != "frozen", "an absent tree is TERMINAL, never frozen")
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T41 the `--log-census` seam decodes STRICTLY: an unrecognised token is not a death witness")
def t41():
    d = tempfile.mkdtemp(prefix="liv-census-")
    try:
        log = os.path.join(d, "L.log")
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("x")
        gone = os.path.join(d, "deleted-L.log")   # never created: a pruned/deleted log
        as_dir = os.path.join(d, "adir")
        os.makedirs(as_dir)

        def census(lines, argv=None):
            buf = io.StringIO()
            old = sys.stdin
            sys.stdin = io.StringIO("\n".join(lines) + "\n")
            try:
                with contextlib.redirect_stdout(buf):
                    rc = liv._log_lane_cli(argv or ["--log-census"])
            finally:
                sys.stdin = old
            return rc, [ln.split("\t") for ln in buf.getvalue().splitlines()]

        rc, rows = census([
            "%s\t%s\t0\t0\t\t1\t200000\t9\t0" % (11, log),
            # ⛔ `alive=2` is NOT READ — it used to decode as a POSITIVE False, i.e. a
            # death witness manufactured out of an unreadable field.
            "12\t%s\t0\t0\t\t2\t3000000\t9\t0" % log,
            # ⛔ an unrecognised `transcript_grew` token must not decode as a flat `False`
            # (the same `_tri` allow-list row 12 pins for `alive`); with the byte channel
            # unread the row abstains either way, so ROW 12 is what discriminates it.
            "13\t%s\t?\t0\t\t1\t3000000\t9\tmaybe" % log,
            "14\t%s\t0\t0\tfinished\t0\t3000000\t412\t\t0" % log,
            "15\t-\t?\t?\t\t?\t?\t?\t?",
            # ⛔ each of the guards below is discriminated by exactly one row: without
            # them a dropped guard leaves the whole suite green.
            "24\t%s\t0\t0\tneeds-review\t0\t3000000\t9\t0" % log,
            "25\t%s\t0\t?\t\t1\t3000000\t9\t0" % log,
            "26\t-\t?\t?\t\t0\t3000000\t?\t?",
            # the seam must not ASSERT a log is readable: an absent one abstains, and a
            # deleted log with a verdict must not publish `dead`.
            "27\t%s\t0\t0\t\t1\t3000000\t9\t0" % gone,
            "28\t%s\t0\t0\tfinished\t0\t3000000\t9\t\t0" % gone,
            "29\t%s\t0\t0\t\t1\t3000000\t9\t0" % as_dir,
            # a NEGATIVE cpu delta is a broken reading, not a flat one
            "30\t%s\t0\t-200\t\t1\t3000000\t9\t0" % log,
            # ⛔ AN IMPLAUSIBLE NUMBER IS NOT A READING. `int()` accepts a 40-digit cell, so
            # a runaway `size_delta`/`age_ms` became a STATE and was interpolated whole.
            # Each of these three must abstain exactly as an unread cell does.
            "34\t%s\t%s\t0\t\t1\t1000\t100\t?\t\t34" % (log, "9" * 40),
            "35\t%s\t0\t%s\t\t1\t1000\t100\t?\t\t35" % (log, "9" * 40),
            "36\t%s\t0\t0\t\t1\t%s\t100\t?\t\t36" % (log, "9" * 40),
            # ⛔ AN UNREADABLE EXIT STATUS IS NOT A NEGATIVE FACT — the same rule the
            # bound line and the launcher line apply. This column used to accept any
            # non-empty, non-`?` token, so `0x0` published `no-verdict/bound-finished-rc:0x0`
            # (the positive claim "the child did NOT complete") where the log path for the
            # SAME bytes abstains as `finished-rc-unreadable` — and a runaway token was
            # interpolated whole into the reason.
            "31\t%s\t0\t0\tfinished\t0\t3000000\t9\t?\t0x0\t31" % log,
            "32\t%s\t0\t0\tfinished\t0\t3000000\t9\t?\t%s\t32" % (log, "9" * 40),
            # …and a REAL non-zero status still names itself, so the guard is not a
            # blanket abstain.
            "33\t%s\t0\t0\tfinished\t0\t3000000\t9\t?\t7\t33" % log,
            # a FROZEN row, so the census's `window_ms=` assertion covers that branch too.
            "40\t%s\t0\t0\t\t1\t3000000\t9\t0" % log,
        ])
        by_pid = {r[0]: (r[1], r[2]) for r in rows}
        full = {r[0]: r for r in rows}
        # ⛔ THE CENSUS OWNS NO SAMPLE WINDOW, SO IT MUST NOT NAME ONE (review P1). Its deltas
        # come from the CALLER (columns 3/4), so the census never measures over a window at
        # all — yet it interpolated the module default into every row's `detail`, telling a
        # machine reader (whose contract is `window_ms=` = "the span the deltas were taken
        # over") that flat deltas spanned 30 s. It now publishes `?`, the same "NOT READ"
        # convention the row format uses everywhere else.
        for row_pid in ("11", "25", "40"):
            detail = full[row_pid][3] if len(full[row_pid]) > 3 else ""
            check("window_ms=?" in detail,
                  "a census row must not CLAIM a sample window it never measured (pid %s); "
                  "got %r" % (row_pid, detail))
        # ⛔ AND AN UNREAD CPU IS `cpu_unreadable=1`, NOT `0` (review P2). Column 4 is `?`
        # for NOT READ, which IS the unread case; leaving the flag at its `False` default
        # made one detail line assert both "the CPU channel was not read" and "the CPU
        # channel was not unread".
        d25 = full["25"][3] if len(full["25"]) > 3 else ""
        check("cpu_delta_cs=?" in d25 and "cpu_unreadable=1" in d25,
              "a `?` CPU cell must report cpu_unreadable=1, never 0 alongside it; got %r"
              % (d25,))
        check(by_pid["11"] == ("working", "within-window"), "row 11: %r" % (by_pid["11"],))
        check(by_pid["12"][0] == "unknown",
              "an unreadable `alive` must ABSTAIN, not publish a terminal state; got %r"
              % (by_pid["12"],))
        check(by_pid["13"][0] == "unknown",
              "an unrecognised transcript token must ABSTAIN; got %r" % (by_pid["13"],))
        check(by_pid["14"] == ("finished", "bound-verdict:finished"),
              "row 14: %r" % (by_pid["14"],))
        check(by_pid["15"][0] == "unknown", "row 15: %r" % (by_pid["15"],))
        check(by_pid["24"][0] != "dead",
              "an unrecognised verdict token must not publish a state; got %r" % (by_pid["24"],))
        check(by_pid["24"][0] == "no-verdict",
              "row 24 is an exited lane with no usable verdict: %r" % (by_pid["24"],))
        check(by_pid["25"][0] == "unknown",
              "an unread CPU channel at the seam must ABSTAIN, never freeze; got %r"
              % (by_pid["25"],))
        check(by_pid["26"][0] == "unknown",
              "no resolvable log must ABSTAIN even with alive=0; got %r" % (by_pid["26"],))
        check(by_pid["27"][0] == "unknown",
              "an ABSENT log must abstain, never publish a state; got %r" % (by_pid["27"],))
        check(by_pid["28"][0] != "dead",
              "a deleted log with a verdict must NOT publish `dead`; got %r" % (by_pid["28"],))
        check(by_pid["28"][0] == "unknown", "row 28: %r" % (by_pid["28"],))
        check(by_pid["29"][0] == "unknown",
              "a directory is not a readable log; got %r" % (by_pid["29"],))
        # …and the census NAMES the fact, so the `S_ISREG` guard is pinned rather than
        # merely subsumed by the read proof (a directory also fails `open()`).
        d29 = full["29"][3] if len(full["29"]) > 3 else ""
        check(d29.startswith("not-a-regular-file:"),
              "the census must name `not-a-regular-file:`, not a generic unreadable; got %r" % (d29,))

        # ⛔ AND THE CENSUS'S OWN READ PROOF IS PINNED BY A MODE-000 ROW. A directory never
        # reaches the `open()` (the `S_ISREG` check above refuses it first), so rows 29/27/28
        # cannot see the census arm's read proof AT ALL: deleting it left the whole suite at
        # PASS=57 FAIL=0 while the identical row read `frozen/no-progress bytes_delta=0` from a
        # byte channel that was never read. `skip` where the mode cannot be enforced (root).
        noperm = os.path.join(d, "L-census-noperm.log")
        with open(noperm, "w", encoding="utf-8") as fh:
            fh.write("x")
        os.chmod(noperm, 0)
        try:
            open(noperm, "rb").close()
        except OSError:
            _census_can_enforce = True
        else:
            _census_can_enforce = False
        if _census_can_enforce:
            rc_np, rows_np = census(["77\t%s\t0\t0\t\t1\t3000000\t6\t0\t\t77" % noperm])
            row_np = rows_np[0] if rows_np else ["", "", "", ""]
            check(row_np[1] == "unknown" and row_np[2] == "log-unreadable",
                  "a mode-000 census row must ABSTAIN (the census's read proof), not publish "
                  "`frozen` from an unread byte channel; got %r rc=%r" % (row_np, rc_np))
            d_np = row_np[3] if len(row_np) > 3 else ""
            check(d_np.startswith("unreadable:"),
                  "and it names `unreadable:`; got %r" % (d_np,))
        os.chmod(noperm, 0o600)
        check(by_pid["30"][0] == "unknown",
              "a NEGATIVE cpu delta is a broken reading, not a flat one; got %r"
              % (by_pid["30"],))
        # ⛔ AND THE DETAIL MUST AGREE WITH THE STATE (review P2). The state abstains BECAUSE
        # the reading is broken, so `cpu_unreadable` must say so — the census used to derive
        # the flag from `?` alone and print `cpu_delta_cs=-200 cpu_unreadable=0`, one detail
        # line reporting the channel as fine beside the number it refuses to trust. The
        # acquisition path normalises the identical fact to `cpu_unreadable=True` +
        # `cpu_delta_cs=None` (`A NEGATIVE DELTA IS NOT 'FLAT'`), so the two surfaces now agree.
        d30 = full["30"][3] if len(full["30"]) > 3 else ""
        check("cpu_unreadable=1" in d30,
              "a NEGATIVE cpu delta must report cpu_unreadable=1 beside the value it "
              "refuses to trust; got %r" % (d30,))
        check(by_pid["31"][0] == "unknown",
              "an unreadable `rc` at the seam must ABSTAIN, never claim a crash; got %r"
              % (by_pid["31"],))
        check(by_pid["32"][0] == "unknown",
              "a runaway `rc` token must ABSTAIN, not be interpolated into the reason; got %r"
              % (by_pid["32"][:1] + (by_pid["32"][1][:40],),))
        check(len(by_pid["32"][1]) < 64,
              "the reason must not carry a runaway token verbatim; got %d chars"
              % len(by_pid["32"][1]))
        check(by_pid["33"] == ("no-verdict", "bound-finished-rc:7"),
              "a REAL non-zero rc is still named; got %r" % (by_pid["33"],))
        for row in ("34", "35", "36"):
            check(by_pid[row][0] == "unknown",
                  "an IMPLAUSIBLE number must ABSTAIN, never become a state (row %s); got %r"
                  % (row, by_pid[row]))
        # ⛔ A PER-LANE FLAG MUST BE REFUSED, NOT SILENTLY DROPPED. `--verdict-file`,
        # `--transcript`, `--start-seconds` and `--json` were ACCEPTED AND IGNORED: measured
        # with a valid `$log.lanebound`, the single-lane arm published `finished` for a file
        # the census then published as `no-verdict / process-gone-no-verdict` — "the lane told
        # us nothing" for a lane that finished — and `--json` changed nothing about the TSV.
        # Both exited 0, so no caller could tell. A refusal is the surface's own contract.
        # ⛔ `--window-ms` IS THE WORSE CASE AND IS LISTED HERE FOR THAT REASON (review P1).
        # It was not merely ignored — the census INTERPOLATED it into every row's `detail` as
        # `window_ms=`, while the deltas came from the caller over the caller's own window.
        # Measured before the refusal: `--log-census --window-ms 5` on a row with
        # `age_ms=3000000` published `window_ms=5`, i.e. it told a reader that flat deltas were
        # measured over 5 ms. A lying diagnostic is worse than a dropped flag.
        for argv in (["--log-census", "--json"],
                     ["--log-census", "--verdict-file", os.path.join(d, "V")],
                     ["--log-census", "--transcript", os.path.join(d, "T")],
                     ["--log-census", "--start-seconds", "5"],
                     ["--log-census", "--no-sample"],
                     ["--log-census", "--window-ms", "5"]):
            refuse_rc, refuse_rows = census([], argv)
            check(refuse_rc == 2,
                  "%r must be REFUSED, not ignored; got rc=%r" % (argv[1:], refuse_rc))
            check(refuse_rows == [], "…and must publish no rows; got %r" % (refuse_rows,))
        check(rc == 3, "an abstaining census exits 3 (cannot-verify); got %r" % (rc,))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T42 the SAMPLED path takes a REAL two-reading delta, in the right direction")
def t42():
    d = tempfile.mkdtemp(prefix="liv-sample-")
    try:
        log = os.path.join(d, "L.log")
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("a")
        seq = iter([100, 900])           # 1.00 s -> 9.00 s CPU across the window
        orig = liv.subtree_cpu_cs
        liv.subtree_cpu_cs = lambda pid, ps_bin=None: next(seq)

        def sleeper(_seconds):
            with open(log, "a", encoding="utf-8") as fh:
                fh.write("bbbb")

        try:
            lr = liv.gather_log_lane(log, os.getpid(), sample=True, sleep_fn=sleeper,
                                     window_ms=1000, now_ms=NOW_MS)
        finally:
            liv.subtree_cpu_cs = orig
        check(lr.cpu_delta_cs == 800,
              "the CPU delta is second-minus-first; got %r" % (lr.cpu_delta_cs,))
        check(lr.size_delta == 4, "the byte delta is second-minus-first; got %r" % (lr.size_delta,))
        # …and the direction MATTERS: a flat/negative delta is what freezes a busy lane.
        live = dataclasses.replace(lr, alive=True, age_ms=3 * H)
        v = liv.log_lane_verdict(live)
        check(v.state == "working", "a sampled lane with real progress is working; got %s" % v.state)
        check(v.reason == "progress:bytes+cpu", "both signals are named; got %r" % v.reason)
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T43 a verdict left by an EARLIER dispatch is not this lane's (the appended log)")


def t43():
    d = tempfile.mkdtemp(prefix="liv-stale-")
    try:
        log = os.path.join(d, "lane-3.log")
        # `lane.sh` APPENDS (`tee -a` / `>>`) and nothing truncates the file, so the
        # previous dispatch's verdict stays in the 8 KiB tail.
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane 3] cwd=/repo\n")
            # pid 1 is a LIVE process outside this tree: the binding is verifiable,
            # so the drop is named `stale`. (An unverifiable/dead line pid is named
            # `unbound` and is dropped too — see the second case below.)
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=1 rc=0 "
                     "elapsed=612s log=%s\n" % log)
            fh.write("[lane 3] exited 0\n=== next dispatch ===\n")

        child = subprocess.Popen([sys.executable, "-c", "pass"])
        dead = child.pid
        child.wait()

        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
        check(lr.verdict == "",
              "a verdict naming ANOTHER incarnation is DROPPED; got %r" % (lr.verdict,))
        check("stale-bound-verdict" in lr.detail, "and says why; got %r" % lr.detail)

        # An UNVERIFIABLE line pid (an earlier dispatch's child, now reaped) is dropped
        # as well: the over-refusal direction is the only acceptable one, and the state
        # is still terminal-and-honest (`no-verdict`), never `finished`, never `dead`.
        with open(log, "w", encoding="utf-8") as fh:
            # A pid that CANNOT exist: `#define PID_MAX_DEFAULT 4194304` on Linux, so
            # 2**31-1 is never live. (`424242` was used here and is a perfectly legal
            # pid on any host — on a box where it happened to run, `_pid_within`
            # returned False, the reason became `stale`, and this assertion went RED for
            # a non-defect: a false RED in the acceptance suite.)
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%d rc=0 "
                     "log=%s\n" % (2 ** 31 - 1, log))
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
        check(lr.verdict == "", "an unverifiable binding is dropped; got %r" % (lr.verdict,))
        check("unbound-bound-verdict" in lr.detail, "and named; got %r" % lr.detail)
        check(liv.evaluate(liv.Evidence(log_read=lr)).state == "no-verdict",
              "still terminal, still honest")

        # ⛔ A `pid=` PRESENT BUT UNUSABLE IS "PRESENT" (`"?"`), NOT "ABSENT" (`""`). The
        # LOCATOR used to be `pid=([0-9]+)`, so every non-all-digit form produced NO match
        # -> `""` -> ADOPTED -> a previous dispatch's `verdict=finished` published as this
        # lane's terminal state (the stale-verdict FALSE PASS this axis exists to remove),
        # while the census dropped the identical token. Executed on the REAL path.
        for bad in ("?", "0x1f", "", "abc", "-1", "1e5"):
            with open(log, "w", encoding="utf-8") as fh:
                fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%s rc=0 "
                         "log=%s\n" % (bad, log))
            lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
            v = liv.evaluate(liv.Evidence(log_read=lr))
            check(v.state == "no-verdict",
                  "an unusable `pid=` (%r) must be DROPPED, never adopted as finished; got %s"
                  % (bad, v.state))
            check("unbound-bound-verdict" in (lr.detail or ""),
                  "…and named as unbound; got %r" % (lr.detail,))
        # …while a line that names NO pid at all is still the adopted-and-declared shape.
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane rc=0 log=%s\n" % log)
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
        check("bound-verdict-without-pid" in (lr.detail or ""),
              "a genuinely pid-less line is adopted AND declared; got %r" % (lr.detail,))

        # ⛔ RE-GATHER: the previous sub-case already dropped its verdict, so evaluating
        # that stale `LogRead` asserted a conclusion about an object the appended log
        # never reached — "asserted evidence it does not have", the class this suite's
        # own header warns about.
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane 3] cwd=/repo\n")
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=1 rc=0 "
                     "elapsed=612s log=%s\n" % log)
            fh.write("[lane 3] exited 0\n=== next dispatch ===\n")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
        check(lr.verdict == "", "the appended log's stale verdict is dropped; got %r"
              % (lr.verdict,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "no-verdict",
              "the previous dispatch's `finished` must NOT be published as this lane's; got %s"
              % v.state)
        check(v.state != "finished" and v.state != "dead",
              "never a false PASS and never a death")
        check("stale-bound-verdict" in v.detail,
              "the reason travels into the verdict; got %r" % v.detail)

        # …and a verdict naming THIS incarnation is still adopted.
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane 3] cwd=/repo\n")
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%d rc=0 log=%s\n"
                     % (dead, log))
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
        check(lr.verdict == "finished", "a bound verdict IS adopted; got %r" % (lr.verdict,))
        # …an UNUSABLE pid token (5000 digits: int() would raise "Exceeds the limit") is
        # DROPPED, never adopted and never an exception.
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%s rc=0\n"
                     % ("9" * 5000))
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
        check(lr.verdict == "", "an unusable pid token is dropped; got %r" % (lr.verdict,))
        check("unbound-bound-verdict" in lr.detail, "and named; got %r" % lr.detail)
        check("invalid-bound-verdict-pid" not in lr.detail,
              "the CAP is what dropped it, not the fallback guard; got %r" % lr.detail)
        # …and the FALLBACK guard is executed too, not just asserted: a caller that
        # bypasses `parse_bound_pid` hands a non-pid token straight to the binding.
        bad = liv.LogRead(verdict="finished", verdict_line_pid="\u00b2\u00b2",
                          verdict_source="caller")
        why, _ = liv._bind_verdict(bad, os.getpid())
        check(why and "invalid-bound-verdict-pid" in why,
              "a non-pid token is dropped by name, never int()-ed: got %r" % (why,))
        # …and one with NO `pid=` at all is adopted but declared unbound.
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane rc=0\n")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
        check(lr.verdict == "finished", "an unbound verdict is adopted; got %r" % (lr.verdict,))
        check("bound-verdict-without-pid" in liv.evaluate(liv.Evidence(log_read=lr)).detail,
              "and the PUBLISHED verdict says it is unbound (a reader cannot otherwise "
              "tell a verified binding from an unbound one)")
        # ⛔ A `pid=` FIELD THAT IS PRESENT BUT UNPARSEABLE IS *NOT* AN ABSENT ONE (review P2).
        # "absent from the line" is the ADOPT row of the doc's binding table; "a pid that cannot
        # be resolved" is the DROP row. Collapsing the two into "" published a verdict whose
        # binding was never checked — the same fail-open class, one surface over from the
        # census's column 11.
        #
        # ⛔ AND THE PRODUCER IS NAMED NARROWLY ON PURPOSE. An earlier version of this comment
        # said `pid=abc` was "reachable from the shipped writer" via `lane-bound.sh --pid`. A
        # later reviewer FALSIFIED that: `--pid` is verbatim at `:161`, but `watch` mode refuses
        # a non-numeric pid first (`:465` -> `pid_alive`, `case "${1:-}" in *[!0-9]*) return 1`
        # at `:234`) and `run` mode overwrites `PID=$!` (`:475`). Measured:
        # `lane-bound.sh watch --pid abc` -> "refusing: ... not a live process", rc=2, nothing
        # emitted. So this arm is defence in depth against a FOREIGN / hand-edited
        # `$log.lanebound`, a restored state dir, or a future producer — not a live bypass. The
        # guard is still required by the doc's binding table, and `_bind_verdict`'s
        # `invalid-bound-verdict-pid` arm existed already but was unreachable from the parser.
        for tok in ("abc", "?", "0x10"):
            with open(log, "w", encoding="utf-8") as fh:
                fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%s rc=0\n" % tok)
            lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
            check(lr.verdict == "",
                  "a PRESENT-but-unusable pid=%r is dropped, not adopted; got %r"
                  % (tok, lr.verdict))
            check("unbound-bound-verdict" in lr.detail,
                  "and dropped with the SAME reason the census gives; got %r" % lr.detail)
            check("bound-verdict-without-pid" not in lr.detail,
                  "never claiming the field was absent when it was present; got %r" % lr.detail)
        # …and the boundary is not over-broad: `ppid=` is not a `pid=` field, and a line with
        # neither is still the ADOPT row. A `\\b` needs a non-word char before `p`, which is
        # the one thing keeping this guard from swallowing a legitimate unbound line.
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane ppid=77 rc=0\n")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS)
        check(lr.verdict == "finished",
              "`ppid=` is not a `pid=` field — the line is still adopted; got %r" % (lr.verdict,))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T44 a stale --verdict-file is bound like the tail, and cannot outrank a fresh log line")


def t44():
    d = tempfile.mkdtemp(prefix="liv-vfile-")
    try:
        log = os.path.join(d, "lane-1.log")
        vfile = os.path.join(d, "lane-1.log.lanebound")
        child = subprocess.Popen([sys.executable, "-c", "pass"])
        dead = child.pid
        child.wait()
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%d rc=0\n" % dead)

        # 1. The file names ANOTHER incarnation: dropped, named, and the fresh correctly
        #    bound line in the log's own tail is what gets adopted.
        with open(vfile, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=stalled tag=lane pid=1 rc=137\n")
        lr = liv.gather_log_lane(log, dead, verdict_file=vfile, sample=False, now_ms=NOW_MS)
        check(lr.verdict_source == "log",
              "the stale file must not outrank the lane's own line; got source=%r"
              % (lr.verdict_source,))
        check((lr.verdict, lr.rc) == ("finished", "0"),
              "and the bound log line is adopted; got %r" % ((lr.verdict, lr.rc),))

        # 2. The file names THIS incarnation: adopted from the file.
        with open(vfile, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=stalled tag=lane pid=%d rc=137\n" % dead)
        lr = liv.gather_log_lane(log, dead, verdict_file=vfile, sample=False, now_ms=NOW_MS)
        check((lr.verdict, lr.verdict_source) == ("stalled", "verdict-file"),
              "a bound file verdict IS adopted; got %r" % ((lr.verdict, lr.verdict_source),))

        # 3. No log line at all + a stale file: dropped, terminal, never `finished`.
        os.remove(log)
        with open(vfile, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=1 rc=0\n")
        lr = liv.gather_log_lane(log, dead, verdict_file=vfile, sample=False,
                                 now_ms=NOW_MS, window_ms=1)
        check(lr.verdict == "", "a stale file alone is dropped; got %r" % (lr.verdict,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state not in ("finished", "dead", "frozen"),
              "and no state is manufactured from it; got %s" % v.state)
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T45 the drop reason APPENDS to acquisition's own facts instead of replacing them")


def t45():
    d = tempfile.mkdtemp(prefix="liv-append-")
    try:
        log = os.path.join(d, "absent.log")          # never created
        vfile = os.path.join(d, "v")
        with open(vfile, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=1 rc=0\n")
        lr = liv.gather_log_lane(log, os.getpid(), verdict_file=vfile, sample=False,
                                 now_ms=NOW_MS, window_ms=1)
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "unknown", "an absent log is the abstention; got %s" % v.state)
        check("absent" in v.detail,
              "and the ABSENCE is still what it reports, not the binding note; got %r"
              % v.detail)
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T46 the --log-census seam enforces the verdict binding too (col 11 = verdict_pid)")


def t46():
    d = tempfile.mkdtemp(prefix="liv-census-")
    try:
        log = os.path.join(d, "L.log")
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("x\n")
        child = subprocess.Popen([sys.executable, "-c", "pass"])
        dead = child.pid
        child.wait()
        size = os.path.getsize(log)

        def row(verdict_pid):
            return ("%d\t%s\t0\t?\tfinished\t0\t999999\t%d\t?\t0\t%s\n"
                    % (dead, log, size, verdict_pid))

        # A verdict naming ANOTHER live incarnation must not be published.
        out = subprocess.run([sys.executable, liv.__file__, "--log-census"],
                             input=row("1").encode(), stdout=subprocess.PIPE).stdout.decode()
        check("finished" not in out,
              "the census must not publish another incarnation's verdict; got %r" % out)
        check("no-verdict" in out,
              "it must fall to the terminal-and-honest state; got %r" % out)

        # …and one naming THIS one still is.
        out = subprocess.run([sys.executable, liv.__file__, "--log-census"],
                             input=row(str(dead)).encode(),
                             stdout=subprocess.PIPE).stdout.decode()
        check("finished" in out,
              "a correctly bound census verdict IS published; got %r" % out)

        # ⛔ A PRESENT-BUT-UNUSABLE col 11 IS NOT AN ABSENT ONE. `?` is the census's own
        # documented "NOT READ" token, so a caller following the convention handed the
        # seam an unread pid — and collapsing that to "" fell through to the ADOPT arm
        # ("column 11 absent"), publishing a previous dispatch's `finished` while
        # `gather_log_lane` DROPPED the identical token. Measured before this fix: all
        # three tokens below published `finished`.
        for unusable in ("?", "zzz", "9" * 30):
            out = subprocess.run([sys.executable, liv.__file__, "--log-census"],
                                 input=row(unusable).encode(),
                                 stdout=subprocess.PIPE).stdout.decode()
            check("finished" not in out,
                  "a present-but-unusable col 11 (%r) must NOT publish the verdict; got %r"
                  % (unusable[:8], out))
            check("no-verdict" in out,
                  "…it falls to the honest terminal state; got %r" % out)
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T47 a SHRINKING log is a broken reading, never no-output (frozen is refused)")


def t47():
    # A log cannot lose bytes without activity. Read as "flat", a truncate/rotate during
    # the sample window froze a lane whose log had just been REWRITTEN.
    lr = liv.LogRead(readable=True, present=True, path="/x", size_delta=-990,
                     cpu_delta_cs=0, transcript_grew=None, alive=True,
                     age_ms=liv.LOG_FREEZE_MS + 60000, window_ms=liv.LOG_WINDOW_MS)
    v = liv.evaluate(liv.Evidence(log_read=lr))
    check(v.state == "unknown", "a shrink abstains; got %s/%s" % (v.state, v.reason))
    check(v.state != "frozen", "never frozen on a broken delta")
    # a POSITIVELY FLAT transcript must not rescue an unreadable byte channel: with
    # `is None` the shrink escaped to `frozen` on both shipped surfaces
    lr.transcript_grew = False
    v = liv.evaluate(liv.Evidence(log_read=lr))
    check(v.state == "unknown", "a shrink + flat transcript abstains; got %s/%s"
          % (v.state, v.reason))
    lr.transcript_grew = None
    # a genuinely flat log still freezes, so the guard is not a blanket abstain
    lr.size_delta = 0
    v = liv.evaluate(liv.Evidence(log_read=lr))
    check(v.state == "frozen", "a flat log still freezes; got %s" % v.state)
    # ⛔ A NEGATIVE LOG AGE IS A BROKEN READING, not "less than the freeze window". The
    # acquisition path clamps it (`max(0, …)`), so this is the census surface: read as
    # "nothing is happening YET", a negative age published `working/within-window` and the
    # freeze check could never fire — while the row printed its own contradicting evidence
    # (`age_ms=-1` beside `freeze_ms=`). Same rule the two deltas already get.
    for bad_age in (-1, -999999999):
        broken = liv.LogRead(readable=True, present=True, path="/x", size_delta=0,
                             cpu_delta_cs=0, transcript_grew=False, alive=True,
                             age_ms=bad_age, window_ms=liv.LOG_WINDOW_MS)
        v = liv.evaluate(liv.Evidence(log_read=broken))
        check(v.state == "unknown" and v.reason == "log-age-unreadable",
              "a negative age must ABSTAIN, never read as within-window; got %s/%s"
              % (v.state, v.reason))
    # …and a zero age is legitimate (the log was just written), so this is not a blanket rule.
    broken.age_ms = 0
    v = liv.evaluate(liv.Evidence(log_read=broken))
    check(v.state == "working", "a zero age is still within-window; got %s" % v.state)


@test("T48 the census survives the `?` it prints itself, and declares an unbound row")


def t48():
    d = tempfile.mkdtemp(prefix="liv-census2-")
    try:
        log = os.path.join(d, "L.log")
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("x")
        size = os.path.getsize(log)

        def census(text):
            r = subprocess.run([sys.executable, liv.__file__, "--log-census"],
                               input=text.encode(), stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE)
            return r.returncode, r.stdout.decode() + r.stderr.decode()

        # `?` is the census's OWN not-read token for every other column; int("?") used to
        # abort the whole run with a traceback after printing only the rows before it.
        rc, out = census("?\t%s\t0\t?\tfinished\t0\t999999\t%d\t?\t0\t1\n" % (log, size))
        check("Traceback" not in out, "a `?` pid must not abort the census; got %r" % out)
        check("finished" not in out, "and must not publish a state; got %r" % out)

        # an unusable pid token (5000 digits) must not raise out of int() either
        rc, out = census("%s\t%s\t0\t?\tfinished\t0\t999999\t%d\t?\t0\t1\n"
                         % ("9" * 5000, log, size))
        check("Traceback" not in out, "an unusable pid token must not abort; got %r" % out[:200])
        check("finished" not in out, "and must not publish a state; got %r" % out[:200])
        # A 10-column row carries no `verdict_pid`, so the adoption must be DECLARED.
        rc, out = census("123456\t%s\t0\t?\tfinished\t0\t999999\t%d\t?\t0\n" % (log, size))
        check("bound-verdict-without-pid" in out,
              "an unbound adoption is declared on the census surface; got %r" % out)

        # ⛔ COLUMN 11 PRESENT BUT UNRESOLVABLE IS NOT COLUMN 11 ABSENT (cycle-6 review, P2).
        # `?` is this census's own not-read token, and it used to be collapsed into "absent",
        # which took the ADOPT arm and published a verdict whose binding was never checked —
        # with a detail claiming `bound-verdict-without-pid`, i.e. "about a line that DID carry
        # a pid". The doc's binding table says a pid that cannot be resolved is DROPPED.
        rc, out = census("123456\t%s\t0\t?\tfinished\t0\t999999\t%d\t?\t0\t?\n" % (log, size))
        check("finished" not in out,
              "an UNRESOLVABLE col-11 pid must DROP the verdict, not adopt it; got %r" % out)
        check("bound-verdict-without-pid" not in out,
              "and must not claim the pid was absent — it was present and unusable; got %r" % out)
        check("unbound-bound-verdict" in out,
              "it must drop with the SAME reason `--verdict-file` gives; got %r" % out)
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T49 the no-progress abstention names the FACT, not only the class")


def t49():
    lr = liv.LogRead(readable=True, present=True, path="/x", size_delta=-990,
                     cpu_delta_cs=0, transcript_grew=None, alive=True,
                     age_ms=liv.LOG_FREEZE_MS + 1000, window_ms=liv.LOG_WINDOW_MS)
    v = liv.evaluate(liv.Evidence(log_read=lr))
    check(v.state == "unknown", "a broken byte read abstains; got %s" % v.state)
    check("bytes_delta=-990" in v.detail,
          "and the detail names WHAT was broken; got %r" % v.detail)
    # The census's `?` row is the same shape and must be equally legible.
    lr = liv.LogRead(readable=True, present=True, path="/x", size_delta=None,
                     cpu_delta_cs=0, transcript_grew=None, alive=True,
                     age_ms=liv.LOG_FREEZE_MS + 1000, window_ms=liv.LOG_WINDOW_MS)
    v = liv.evaluate(liv.Evidence(log_read=lr))
    check("bytes_delta=" in v.detail, "an unread field is named too; got %r" % v.detail)
    # `"\u00b2".isdigit()` is True but `int("\u00b2")` raises; the contract here is None.
    for bad in ("\u00b2:00", "1:\u00b200", "\u00b2-01:00:00", "0:00.\u00b2"):
        check(liv._cpu_time_cs(bad) is None,
              "a non-ASCII digit is unreadable, not an exception: %r" % bad)


@test("T50 the LOG STATES are a pinned vocabulary, and overlap the session tuple only on "
       "`dead`/`unknown`")
def t50():
    # ⛔ `STATES` IS FROZEN BY A TEST (it has been unchanged since #1178), and that freeze is
    # the reason this axis carries a SECOND tuple instead of widening the first. Without the
    # same pin here, a rename or an added log state kept all tests green while silently
    # breaking every consumer and the doc's disjointness claim.
    check(liv.LOG_STATES == ("working", "frozen", "finished", "no-verdict", "dead", "unknown"),
          "the log-state vocabulary is exactly the documented one; got %r" % (liv.LOG_STATES,))
    check(set(liv.LOG_STATES) & set(liv.STATES) == {"dead", "unknown"},
          "the two tuples overlap ONLY on dead/unknown; got %r"
          % (set(liv.LOG_STATES) & set(liv.STATES),))
    # …and the session tuple is still the frozen five, so the second tuple was not bought
    # by widening the first.
    check(liv.STATES == ("dead", "running-quiet", "wedged", "idle", "unknown"),
          "the session tuple is unchanged; got %r" % (liv.STATES,))


@test("T51 `gather_log_lane` POPULATES the `rc=na` witness and binds it to the incarnation")
def t51():
    # ⛔ THE ACQUISITION HALF, EXECUTED. T37 stacks `LR(..., runner_rc=...)` by hand, so the
    # pure verdict matrix is green even if `gather_log_lane` never fills the field — which is
    # exactly the "guard present, INERT in production" shape the previous round found in the
    # `rc` conjunct itself. And the witness is only this lane's if it names the SAME
    # incarnation: the log is APPENDED to across dispatches (`tee -a` / `>>`), so an earlier
    # dispatch's `[timeout] agent … rc=0` would otherwise corroborate a crash into a
    # completion. Both are asserted here against a REAL log and a REAL reaped pid.
    d = tempfile.mkdtemp(prefix="liv-runner-rc-")
    try:
        log = os.path.join(d, "lane.log")
        child = subprocess.Popen([sys.executable, "-c", "pass"])
        dead = child.pid
        child.wait()

        def write(runner_pid, runner_rc):
            with open(log, "w", encoding="utf-8") as fh:
                # `lane-bound.sh watch` writes `rc=na` UNCONDITIONALLY (`V_RC=na`) — this
                # is the fleet's real shape, not a contrivance.
                fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%d rc=na "
                         "elapsed=61s log=%s\n" % (dead, log))
                fh.write("[timeout] agent pid=%d wall_limit=3300s elapsed=61s rc=%s\n"
                         % (runner_pid, runner_rc))

        # (a) A launcher rc=0 for THIS incarnation corroborates `na` into completion.
        write(dead, "0")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        check(lr.rc == "na", "the bound line's `na` is read; got %r" % (lr.rc,))
        check(lr.runner_rc == "0",
              "gather_log_lane POPULATES runner_rc from the launcher line; got %r"
              % (lr.runner_rc,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "finished",
              "a corroborated `na` is finished through the REAL path; got %s/%s"
              % (v.state, v.reason))

        # (b) The launcher's rc is a CRASH — the same evidence that used to read `finished`.
        write(dead, "7")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "no-verdict" and v.reason == "bound-finished-runner-rc:7",
              "a crashed lane is NOT finished through the REAL path; got %s/%s"
              % (v.state, v.reason))

        # (c) A witness naming ANOTHER incarnation must not corroborate this verdict.
        write(2 ** 31 - 1, "0")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        check(lr.runner_rc is None,
              "a witness from another incarnation is NOT adopted; got %r" % (lr.runner_rc,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "unknown" and v.reason == "finished-rc-uncorroborated",
              "…and the lane abstains rather than assuming success; got %s/%s"
              % (v.state, v.reason))

        # (d) An UNREADABLE launcher rc is an ABSTENTION, never a negative fact — and it is
        # a DIFFERENT FACT from "no launcher line": the pid is still returned, so the
        # verdict can name what it could not read instead of asserting the line is absent.
        for junk in ("\u00b2", "0x0", "exit:0", "9" * 40):
            check(liv.parse_runner_line(
                "[timeout] agent pid=%d wall_limit=3300s elapsed=1s rc=%s" % (dead, junk))
                  == (str(dead), None),
                  "an unreadable launcher rc is NO witness, never a crash: %r" % junk)
        check(liv.parse_runner_line("[timeout] agent pid=%d wall_limit=1s" % dead)
              == (str(dead), None),
              "a launcher line with NO status is the same distinction")
        # ⛔ A LAUNCHER LINE WITH AN UNUSABLE `pid=` IS STILL A LINE. The LOCATOR used to
        # carry the pid allow-list, so such a line never matched and the verdict asserted
        # "no corroborating reading" over a log that had one (with a readable `rc=`).
        for bad_pid in ("0x1f", "?", "", "11111111111"):
            got = liv.parse_runner_line(
                "[timeout] agent pid=%s wall_limit=1s rc=0" % bad_pid)
            check(got == ("?", "0"),
                  "a line with an unusable pid is PRESENT and its rc is still read; %r"
                  % (got,))
        # …and the LOG-LEVEL detail names the fact rather than the absence.
        write(dead, "0x0")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "unknown" and v.reason == "finished-rc-uncorroborated",
              "an unreadable launcher status abstains; got %s/%s" % (v.state, v.reason))
        check("runner-rc-unreadable" in (v.detail or ""),
              "…and the detail names the UNREADABLE reading, not a missing line; got %r"
              % (v.detail,))
        check("no CORROBORATING launcher" in (v.detail or ""),
              "the static sentence claims no corroborating reading, not no line; got %r"
              % (v.detail,))
        # ⛔ …and an UNUSABLE pid is its own fact: named, and NEVER adopted (it can never
        # equal the verdict's own pid, so it falls to the abstention, not a completion).
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%d rc=na "
                     "elapsed=61s log=%s\n" % (dead, log))
            fh.write("[timeout] agent pid=0x1f wall_limit=3300s elapsed=61s rc=0\n")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "unknown",
              "a line with an unusable pid is NEVER adopted; got %s" % v.state)
        check("runner-pid-unreadable" in (v.detail or ""),
              "…and the detail says a line EXISTS with an unusable pid; got %r"
              % (v.detail,))
        # ⛔ THE COMPLETION-WATCHDOG LINE IS NOT A LAUNCHER REPORT — and the REAL shape is
        # `[task] sub-agent (pid N) completed but did not exit within 15s — killing
        # (completion watchdog — session_end already emitted; reaping post-completion
        # cleanup hang)` (`extensions/builtin-tools/index.ts`, the default `logFn`
        # prefix; fires post-`session_end` for a cleanup hang, not a mid-work crash). An
        # earlier revision of this fixture quoted a `[timeout] agent completed
        # but did not exit …` line that NO producer writes. The real line is skipped because
        # it carries no `[timeout] agent` marker at all — NOT because it lacks a `pid=` — and
        # getting that backwards would mis-describe which guard is doing the work.
        wd = ("[task] sub-agent (pid %d) completed but did not exit within 15s \u2014 "
              "killing (completion watchdog \u2014 session_end already emitted; reaping "
              "post-completion cleanup hang)" % dead)
        check(liv.parse_runner_line(wd) == ("", None),
              "the REAL completion-watchdog line is not a launcher report; got %r"
              % (liv.parse_runner_line(wd),))
        # ⛔ AND THE SEPARATE, DEFENSIVE ARM: a `[timeout] agent` marker whose `pid=` token is
        # ABSENT (a truncated or garbled write) is `absent`, never `present-but-unusable` —
        # that second diagnosis belongs to a token that IS there and cannot be read
        # (`runner-pid-unreadable`, above).
        check(liv.parse_runner_line("[timeout] agent wall_limit=1s rc=0") == ("", None),
              "a pid-less line is ABSENT, not present-but-unusable")
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%d rc=na "
                     "elapsed=61s log=%s\n" % (dead, log))
            fh.write("[timeout] agent pid=%d wall_limit=3300s elapsed=61s rc=0\n" % dead)
            fh.write(wd + "\n")
            fh.write("[timeout] agent wall_limit=1s rc=0\n")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "finished",
              "trailing non-launcher lines must not shadow the readable witness; got %s/%s"
              % (v.state, v.reason))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T52 a lane with NO bound verdict still REPORTS the launcher's rc (merge-one.sh)")
def t52():
    # ⛔ THE POPULATION WITH NO BOUND AT ALL. `merge-one.sh`'s reviewer run is its own plain
    # sleep watchdog that never invokes `lane-bound.sh` (stated in that file's own correction
    # comment), so a finished reviewer run writes `[timeout] agent … rc=0` and NO
    # `[lane-bound] VERDICT` line — and `merge-one.sh` is named in this axis's population
    # (§13, first paragraph). The gather step used to consult the launcher line ONLY when the
    # bound line said `rc=na`, so for this population the witness was thrown away and the
    # verdict published "the process ended and told us nothing" over a log that said rc=0.
    d = tempfile.mkdtemp(prefix="liv-no-bound-")
    try:
        log = os.path.join(d, "merge-42.log")
        child = subprocess.Popen([sys.executable, "-c", "pass"])
        dead = child.pid
        child.wait()

        def write(line):
            with open(log, "w", encoding="utf-8") as fh:
                fh.write("[merge 42] reviewer started\n")
                if line:
                    fh.write(line)

        write("[timeout] agent pid=%d wall_limit=1800s elapsed=900s rc=0\n" % dead)
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        check(lr.verdict == "", "there is no bound line; got %r" % (lr.verdict,))
        check(lr.runner_rc == "0",
              "the launcher's rc is READ even with no bound verdict; got %r"
              % (lr.runner_rc,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "no-verdict",
              "no bound verdict is still an abstention, never `finished`; got %s/%s"
              % (v.state, v.reason))
        check("rc=0" in (v.detail or ""),
              "…but the detail reports what the launcher SAID; got %r" % (v.detail,))
        check("wrote NO bound verdict" in (v.detail or ""),
              "…and names a missing BOUND verdict as the gap; got %r" % (v.detail,))

        # A CRASHED reviewer is the same state and is still NOT `dead`: only the bound's own
        # kill verdict is death. It is also not a completion.
        write("[timeout] agent pid=%d wall_limit=1800s elapsed=900s rc=7\n" % dead)
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check(v.state == "no-verdict",
              "a crashed reviewer is not `dead` (no bound killed it); got %s" % v.state)
        check("rc=7" in (v.detail or ""), "…and rc=7 is reported; got %r" % (v.detail,))

        # NO launcher line at all keeps the old, honest answer.
        write("")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check("wrote no verdict" in (v.detail or ""),
              "with no witness at all the detail says so plainly; got %r" % (v.detail,))

        # The junk-token rule is ONE door: it applies on this path too.
        write("[timeout] agent pid=%d wall_limit=1800s elapsed=1s rc=0x0\n" % dead)
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        check(lr.runner_rc is None,
              "an unreadable launcher token is NO witness on this path either; got %r"
              % (lr.runner_rc,))

        # ⛔ AND THE BINDING STILL HOLDS WHEN THERE IS NO BOUND LINE. Widening the gate to
        # `if lr.readable:` must not turn the launcher line into a witness for a lane it
        # does not describe — the appended-log premise this axis states everywhere.
        # (a) a launcher line naming a pid that is NEITHER the queried pid NOR any bound
        #     pid is not this lane's witness.
        other = subprocess.Popen([sys.executable, "-c", "pass"])
        other_pid = other.pid
        other.wait()
        write("[timeout] agent pid=%d wall_limit=1800s elapsed=900s rc=0\n" % other_pid)
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        check(lr.runner_rc is None,
              "a launcher line naming ANOTHER incarnation is not adopted; got %r"
              % (lr.runner_rc,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check("reported rc=" not in (v.detail or ""),
              "…and the detail does not claim it heard an rc; got %r" % (v.detail,))

        # (b) ⛔ THE STALE PAIR — the regression the widened gate introduced and this arm
        #     exists to prevent. Dispatch 1 left BOTH a bound verdict and its own launcher
        #     line naming the SAME pid; the verdict is DROPPED as stale for the queried
        #     lane, so its incarnation must be dropped with it. Keeping
        #     `verdict_line_pid` let the launcher block bind dispatch 1's `rc=0` to
        #     dispatch 2 and publish "the launcher reported rc=0" for a lane that said
        #     nothing — a self-contradicting detail (`reported rc=0` next to
        #     `unbound-bound-verdict`).
        with open(log, "w", encoding="utf-8") as fh:
            fh.write("[lane-bound] VERDICT verdict=finished tag=lane pid=%d rc=na "
                     "elapsed=61s log=%s\n" % (other_pid, log))
            fh.write("[timeout] agent pid=%d wall_limit=3300s elapsed=61s rc=0\n"
                     % other_pid)
            fh.write("=== next dispatch ===\n")
        lr = liv.gather_log_lane(log, dead, sample=False, now_ms=NOW_MS, window_ms=1)
        check(lr.verdict == "", "the stale bound verdict is dropped; got %r" % (lr.verdict,))
        check(lr.verdict_line_pid == "",
              "the DROPPED verdict's incarnation is cleared with it; got %r"
              % (lr.verdict_line_pid,))
        check(lr.runner_rc is None,
              "a launcher line belonging to the DROPPED verdict is not adopted; got %r"
              % (lr.runner_rc,))
        v = liv.evaluate(liv.Evidence(log_read=lr))
        check("reported rc=" not in (v.detail or ""),
              "…and the detail never says it heard an rc from another dispatch; got %r"
              % (v.detail,))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T53 `_sum_subtree` ABSTAINS when a member's CPU is unread, never shrinking")
def t53():
    # ⛔ THE INVARIANT THE `/proc` READER USED TO BREAK, and it had NO test at all —
    # which is why an asserted invariant and an implementation could diverge unnoticed.
    # Dropping an unread member makes the total SMALLER, and a smaller total is how a
    # busy tree reads FLAT → `frozen` — the false negative this axis exists to remove.
    # The `ps` path always abstained (a malformed row -> `None`); `_proc_cpu_cs` silently
    # `continue`d, so a row it could not open or parse left the population entirely. It
    # now abstains too (a VANISHED pid is still `continue` — that one is genuinely gone).
    ppid = {100: 1, 101: 100, 102: 100, 103: 101}
    cpu = {100: 10, 101: 20, 102: 30, 103: 40, 999: 90}
    check(liv._sum_subtree(100, ppid, cpu) == 100,
          "a fully-read tree sums the root and every descendant; got %r"
          % (liv._sum_subtree(100, ppid, cpu),))
    check(liv._sum_subtree(100, ppid, cpu) is not None
          and liv._sum_subtree(100, ppid, cpu) < 190,
          "a process OUTSIDE the tree (999) is not counted")
    for unread in (100, 101, 102, 103):
        bad = dict(cpu)
        bad[unread] = None
        check(liv._sum_subtree(100, ppid, bad) is None,
              "an UNREAD member (%d) abstains the whole total; got %r"
              % (unread, liv._sum_subtree(100, ppid, bad)))
    check(liv._sum_subtree(100, ppid, {101: 20}) is None,
          "the root absent from the map is an abstention, never 0")
    check(liv._sum_subtree(100, ppid, {100: 10, 101: 20}) is None,
          "a descendant present in ppid but missing from cpu abstains too, never shrinks")


@test("T54 the `/proc` reader ABSTAINS on an unreadable/truncated member, never shrinks")
def t54():
    # ⛔ THE BRANCH THAT HAD NO EXECUTION AT ALL. `_proc_cpu_cs` read the real `/proc`
    # through a local literal, so its failure polarity could only be ASSERTED — and two
    # of its branches shrank the tree instead of abstaining, which is how a busy tree
    # reads flat → `frozen`. The root is now a seam (the pattern `successor_preflight.py`
    # ships as `DEFAULT_PROC_ROOT`), so the polarity is EXECUTED here.
    d = tempfile.mkdtemp(prefix="liv-proc-")
    try:
        def stat_line(pid, comm, ppid, utime, stime):
            # fields 3..15 (13 tokens): state ppid pgrp session tty_nr tpgid flags
            # minflt cminflt majflt cmajflt utime stime  — so rest[11]/rest[12] are
            # utime/stime exactly as the reader indexes them.
            toks = ["S", str(ppid)] + ["0"] * 9 + [str(utime), str(stime)]
            return "%d (%s) %s\n" % (pid, comm, " ".join(toks))

        def write(pid, text):
            with open(os.path.join(d, str(pid), "stat"), "w", encoding="utf-8") as fh:
                fh.write(text)

        for p in (500, 600, 700):
            os.makedirs(os.path.join(d, str(p)))

        # (a) a fully-readable tree: 500 -> 600 -> 700.
        write(500, stat_line(500, "lane", 1, 1, 2))
        write(600, stat_line(600, "pi", 500, 3, 4))
        write(700, stat_line(700, "tool", 600, 5, 6))
        m = liv._proc_cpu_cs(d)
        check(m is not None and set(m) == {500, 600, 700},
              "the fixture is read; got %r" % (m,))
        cs = lambda u, s: (u + s) * 100 // liv._CLK_TCK
        check(m[700][0] == 600, "ppid is field 4 via rest[1]; got %r" % (m[700],))
        check(m[700][1] == cs(5, 6),
              "cpu is utime+stime via rest[11]/rest[12]; got %r" % (m[700],))
        check(liv.subtree_cpu_cs(500, proc_root=d) == cs(1, 2) + cs(3, 4) + cs(5, 6),
              "the whole tree sums; got %r" % (liv.subtree_cpu_cs(500, proc_root=d),))

        # (b) a `comm` containing ')' must not shift the field decode (rfind).
        write(700, stat_line(700, "tool) x", 600, 5, 6))
        m = liv._proc_cpu_cs(d)
        check(m[700][0] == 600 and m[700][1] == cs(5, 6),
              "`comm` may contain ')'; the LAST ')' is the split; got %r" % (m[700],))

        # (c) ⛔ A TRUNCATED row must ABSTAIN, not detach the pid with ppid=0. This is
        # the residual shrink: (0, None) removed the pid AND its subtree from the walk.
        write(600, "600 (pi) S 500 0 0\n")
        try:
            liv._proc_cpu_cs(d)
            check(False, "a truncated stat row must RAISE _ProcUnreadable, not shrink")
        except liv._ProcUnreadable:
            check(True, "a truncated stat row abstains the read")
        check(liv.subtree_cpu_cs(500, proc_root=d) is None,
              "…and the caller ABSTAINS rather than returning a short total; got %r"
              % (liv.subtree_cpu_cs(500, proc_root=d),))
        # ⛔ AND IT ABSTAINS EVEN FOR A PID THE COARSER `ps` WOULD HAPPILY ANSWER.
        # Without this, "abstain" and "silently fall back to ps" are indistinguishable in
        # the fixture (neither ps nor the fixture knows pid 500), so the fallback the
        # `_ProcUnreadable` class exists to forbid would mutate GREEN. pid 1 always exists
        # on this host, so a fallback returns a NUMBER here and the assertion reddens.
        check(liv.subtree_cpu_cs(1, proc_root=d) is None,
              "an unread member ABSTAINS — it must not fall back to `ps` for a live pid; "
              "got %r" % (liv.subtree_cpu_cs(1, proc_root=d),))

        # (d) PRESENT BUT UNREADABLE (a directory where `stat` should be) is the same
        # abstention — uid-independent, so it holds for root too.
        write(600, stat_line(600, "pi", 500, 3, 4))
        os.remove(os.path.join(d, "600", "stat"))
        os.makedirs(os.path.join(d, "600", "stat"))
        try:
            liv._proc_cpu_cs(d)
            check(False, "an unreadable stat must RAISE _ProcUnreadable")
        except liv._ProcUnreadable:
            check(True, "an unreadable stat abstains the read")
        check(liv.subtree_cpu_cs(500, proc_root=d) is None,
              "…and the caller abstains, NEVER falling back to the coarser `ps`")

        # (e) NO procfs at all is a DIFFERENT fact: it is `None`, so the caller may fall
        # back to `ps` (macOS). The two must not collapse into one answer.
        check(liv._proc_cpu_cs(os.path.join(d, "nope-not-here")) is None,
              "a missing procfs is None (fallback), not an abstention")

        # (f) ⛔ A PID NAMED WITH NON-ASCII DIGITS. `str.isdigit()` is TRUE for '\u00b2' and
        # `int()` REJECTS it; the store below sits outside both try blocks, so such a name
        # raised `ValueError` straight out of `subtree_cpu_cs`. Same class as #3449.
        # (Case (d) left `600/stat` as a DIRECTORY, so the whole 600 entry is replaced.)
        shutil.rmtree(os.path.join(d, "600"))
        os.makedirs(os.path.join(d, "\u00b2\u00b3"))
        with open(os.path.join(d, "\u00b2\u00b3", "stat"), "w", encoding="utf-8") as fh:
            fh.write(stat_line(0, "odd", 1, 1, 1))
        try:
            m = liv._proc_cpu_cs(d)
            check(set(m) == {500, 700},
                  "a non-ASCII digit name is SKIPPED, not int()'d; got %r" % (m,))
        except ValueError as exc:
            check(False, "a non-ASCII digit name must not raise out of the reader: %s" % exc)
        shutil.rmtree(os.path.join(d, "\u00b2\u00b3"))
        os.makedirs(os.path.join(d, "600"))

        # (f2) ⛔ THE OTHER HALF OF THAT GUARD, AND it is LOAD-BEARING ON A REAL `/proc`:
        # its top level holds files AND dirs that are ASCII and not digits — `dma`,
        # `net`, `self`, `thread-self`, `cpuinfo`, … Without `isdigit()` the guard admits
        # `net`, `open('/proc/net/stat')` is ENOTDIR, and the WHOLE reading abstains —
        # permanently, on every Linux invocation. Case (f) pins `isascii()`; this pins
        # `isdigit()`, which nothing exercised before.
        os.makedirs(os.path.join(d, "self"))
        with open(os.path.join(d, "self", "stat"), "w", encoding="utf-8") as fh:
            fh.write(stat_line(0, "odd", 1, 1, 1))
        try:
            m = liv._proc_cpu_cs(d)
            check(set(m) == {500, 700},
                  "an ASCII non-digit name (`self`) is SKIPPED, never int()'d; got %r"
                  % (m,))
        except ValueError as exc:
            check(False, "an ASCII non-digit name must not reach int(): %s" % exc)
        shutil.rmtree(os.path.join(d, "self"))

        # (h) ⛔ ESRCH FROM THE READ. `open()` can succeed while the pid then exits, so
        # `.read()` raises `ProcessLookupError` — the same "genuinely GONE" fact as a
        # missing file, one syscall later. A fixture cannot produce that race, so `open`
        # is stubbed for exactly one path: without the arm it fell into the generic
        # `OSError` clause and abstained the WHOLE reading (measured 1 in 200 full walks
        # under a fork storm), so an unrelated process exiting blanked this lane's signal.
        import builtins
        real_open = builtins.open
        target = os.path.join(d, "700", "stat")

        class _Gone:
            def read(self):
                raise ProcessLookupError(3, "No such process")

        def _fake_open(path, *a, **k):
            if str(path) == target:
                return _Gone()
            return real_open(path, *a, **k)

        builtins.open = _fake_open
        try:
            m = liv._proc_cpu_cs(d)
            check(set(m) == {500},
                  "an ESRCH from the read is GONE (skipped), not unreadable; got %r" % (m,))
        except liv._ProcUnreadable:
            check(False, "an ESRCH from the read must NOT abstain the whole reading")
        finally:
            builtins.open = real_open

        # (g) ⛔ A STAT LINE WITH NO ')' MUST ABSTAIN — the third failure branch, which had
        # no fixture case and no mutation, so a `continue` there stayed GREEN while it
        # dropped the row from the population without abstaining (the shrink class).
        write(600, "600 pi S 500 0 0 0 0 0 0 0 0 3 4\n")
        try:
            liv._proc_cpu_cs(d)
            check(False, "a stat line with no ')' must RAISE _ProcUnreadable")
        except liv._ProcUnreadable:
            check(True, "a paren-less stat line abstains the read")
        check(liv.subtree_cpu_cs(500, proc_root=d) is None,
              "…and the caller abstains; got %r" % (liv.subtree_cpu_cs(500, proc_root=d),))

        # (i) ⛔ A FULL-LENGTH ROW WHOSE **ppid TOKEN IS NON-NUMERIC** MUST ABSTAIN TOO.
        # This is the PARSE arm, not the `)` arm: the row has a valid `)` and every field
        # present, so `rest[1]` exists — it is `int("abc")` that raises `ValueError`. The
        # `except` must therefore catch `ValueError` as well as `IndexError`, and only this
        # shape distinguishes them. Measured before this case existed (the #3404 train had
        # a pin for it that the rebase dropped): narrowing `except (IndexError, ValueError):`
        # to `except IndexError:` left PASS=55 FAIL=0, and `ValueError` would then escape
        # `_proc_cpu_cs` straight out of `subtree_cpu_cs`, whose contract is `None` or
        # `_ProcUnreadable` — an exception is not a state.
        write(600, "600 (pi) S abc 0 0 0 0 0 0 0 0 3 4\n")
        try:
            liv._proc_cpu_cs(d)
            check(False, "a non-numeric ppid must RAISE _ProcUnreadable, not skip the row")
        except liv._ProcUnreadable:
            check(True, "a non-numeric ppid abstains the read")
        except ValueError as exc:
            check(False, "a non-numeric ppid must not raise ValueError out of the reader: %s"
                  % exc)
        check(liv.subtree_cpu_cs(500, proc_root=d) is None,
              "…and the caller abstains rather than returning a short total; got %r"
              % (liv.subtree_cpu_cs(500, proc_root=d),))
    finally:
        shutil.rmtree(d, ignore_errors=True)


@test("T55 the masking refusal covers the session axis's ABSTENTIONS, not only its evidence")
def t55():
    """⛔ AN ABSTENTION IS EVIDENCE TOO (#1777 B7 on the log axis).

    `ps_ok=False` / `store_ok=False` ARE the session axis answering: they are the
    `unknown/ps-unreadable` and `unknown/store-unreadable` abstentions. The masking
    guard listed only the POSITIVE session fields, so a log read resolved over a
    FAILED read — and because the log axis CAN reach `frozen`, that did not merely
    mask the abstention, it CONVICTED a lane on evidence it had just discarded.

    ⛔ THIS TEST WAS LOST IN THE #3404 TRAIN REBASE AND IS RE-LANDED HERE AS T55.
    The train merged the guard into `evaluate` but not into this suite, and the PR's
    own T50 is the LOG_STATES vocabulary test — so the guard was pinned by nothing and
    deleting `not ev.ps_ok or not ev.store_ok` left the suite at PASS/FAIL=0.
    Measured before this test was restored: the guard removed -> PASS=54 FAIL=0.
    """
    lr_working = LR(alive=True, size_delta=7, transcript_grew=True, cpu_delta_cs=99,
                    age_ms=10, window_ms=liv.LOG_WINDOW_MS)
    lr_frozen = LR(alive=True, size_delta=0, transcript_grew=False, cpu_delta_cs=0,
                   age_ms=liv.LOG_FREEZE_MS + H, window_ms=liv.LOG_WINDOW_MS)

    # CONTROL FIRST — the guard must not be made non-vacuous by refusing everything.
    check(liv.evaluate(liv.Evidence(log_read=lr_working)).state == "working",
          "a log read with NO session evidence still resolves (it is not refused for existing)")
    check(liv.evaluate(liv.Evidence(log_read=lr_frozen)).state == "frozen",
          "…including the convicting state, which is legitimate on a CLEAN log-only query")

    for label, e in (
            ("working + ps_ok=False", liv.Evidence(log_read=lr_working, ps_ok=False)),
            ("working + store_ok=False", liv.Evidence(log_read=lr_working, store_ok=False)),
            # The discriminating one: without the fix this returns `frozen`, i.e. the log
            # axis CONVICTS on the exact reading it discarded.
            ("frozen + ps_ok=False", liv.Evidence(log_read=lr_frozen, ps_ok=False)),
            ("frozen + store_ok=False", liv.Evidence(log_read=lr_frozen, store_ok=False)),
    ):
        v = liv.evaluate(e)
        check(v.state == "unknown" and v.reason == "log-read-on-session-query",
              "a log read over a session ABSTENTION (%s) is refused by name; got %s/%s"
              % (label, v.state, v.reason))


@test("T56 the CPU tolerance is a RATE — a short `--window-ms` cannot freeze a working lane")
def t56():
    """⛔ THE TOLERANCE IS A RATE, NOT A FIXED DELTA (measured false FROZEN).

    `cpu_tol_cs` is quoted for `LOG_WINDOW_MS` (10 cs / 30 s ~= 3.3 mCPU), but
    `--window-ms` is caller-settable. Applying the raw constant at a shorter window
    silently raises the bar: a lane burning ~1% of a core accumulates 5 cs in 5 s,
    which is BELOW 10 — so a LIVE, WORKING lane read `frozen/no-progress`.

    Measured on this host, ONE CPU burner, the SAME instant:
      --window-ms 30000 -> working progress:cpu cpu+2891cs
      --window-ms 50    -> frozen no-progress ... cpu_delta_cs=9
    ``frozen`` on a working lane is the ~50% false-negative class (§13.1) this whole
    axis exists to delete, so the tolerance is scaled by the window that was used and
    the effective threshold is echoed.
    """
    def lr(**kw):
        base = dict(alive=True, size_delta=0, transcript_grew=False,
                    age_ms=liv.LOG_FREEZE_MS + H)
        base.update(kw)
        return LR(**base)

    # (a) THE DEFECT: at a short window, real CPU work IS progress.
    for w, delta in ((50, 9), (1000, 4), (5000, 5), (5000, 26)):
        v = liv.evaluate(liv.Evidence(log_read=lr(cpu_delta_cs=delta, window_ms=w)))
        check(v.state == "working" and "cpu" in v.reason,
              "window_ms=%d with cpu_delta_cs=%d is a WORKING lane; got %s/%s %s"
              % (w, delta, v.state, v.reason, v.detail))

    # (b) ⛔ NOT NEUTERED — a genuinely flat lane still freezes at EVERY window. This is
    # the half that stops the fix from being "make everything progress".
    for w in (50, 1000, 5000, liv.LOG_WINDOW_MS):
        v = liv.evaluate(liv.Evidence(log_read=lr(cpu_delta_cs=0, window_ms=w)))
        check(v.state == "frozen" and v.reason == "no-progress",
              "a FLAT lane still freezes at window_ms=%d; got %s/%s" % (w, v.state, v.reason))

    # …and the documented default threshold is unchanged and STRICT (`>`, not `>=`).
    v = liv.evaluate(liv.Evidence(log_read=lr(cpu_delta_cs=liv.LOG_CPU_TOL_CS,
                                             window_ms=liv.LOG_WINDOW_MS)))
    check(v.state == "frozen", "at the default window the tolerance is still STRICTLY above")
    v = liv.evaluate(liv.Evidence(log_read=lr(cpu_delta_cs=liv.LOG_CPU_TOL_CS + 1,
                                             window_ms=liv.LOG_WINDOW_MS)))
    check(v.state == "working", "one cs above the rated tolerance is progress")

    # (c) THE ECHO IS THE THRESHOLD THAT DECIDED, so a reader is never told about a
    # different number from the one applied.
    v = liv.evaluate(liv.Evidence(log_read=lr(cpu_delta_cs=5, window_ms=5000)))
    check("tol_cs=1" in (v.detail or "") and "window_ms=5000" in (v.detail or ""),
          "the detail echoes the SCALED tolerance actually applied; got %r" % (v.detail,))
    v = liv.evaluate(liv.Evidence(log_read=lr(cpu_delta_cs=0, window_ms=liv.LOG_WINDOW_MS)))
    check("tol_cs=10" in (v.detail or ""), "at the default window the echo is the rated 10")
    # An UNKNOWN window (the census seam, where the caller owns the samples) abstains from
    # scaling rather than inventing one — the tolerance stays the rated constant.
    v = liv.evaluate(liv.Evidence(log_read=lr(cpu_delta_cs=5, window_ms=None)))
    check("tol_cs=10" in (v.detail or ""),
          "window_ms=None does not scale (no span to scale by); got %r" % (v.detail,))


@test("T57 EVERY conjunct of the masking refusal is pinned ALONE, not only in aggregate")
def t57():
    """⛔ EIGHT OF THE TEN CONJUNCTS COULD BE DELETED WITH THE SUITE STILL GREEN.

    T36 drove the refusal through `ev()`, whose base sets `sid`, `jsonl_grew` AND
    `jsonl_age_ms` TOGETHER — so any one surviving conjunct kept the guard firing and a
    single deletion was invisible. Measured before this test, each of these removed
    alone left `PASS=55 FAIL=0`: `ev.sid`, `ev.claim_read`, `ev.candidates`, `ev.record`,
    `ev.jsonl_grew`, `ev.jsonl_age_ms`, `ev.tool`, `ev.jsonl_turn`.

    That is the same defect the file already records once ("the guard listed only
    POSITIVE session fields once" -> T55), and it lands as a false PASS in the MASKING
    direction: drop one conjunct and `Evidence(log_read=frozen, claim_read=...)` resolves
    to `frozen`, convicting a lane on evidence the query also carried, with a green suite
    and `--mutations` at 107/107.
    """
    lr_frozen = LR(alive=True, size_delta=0, transcript_grew=False, cpu_delta_cs=0,
                   age_ms=liv.LOG_FREEZE_MS + H, window_ms=liv.LOG_WINDOW_MS)

    # CONTROL FIRST: with ONLY log_read, the convicting state is legitimate — otherwise
    # "refuse everything" would pass this test.
    check(liv.evaluate(liv.Evidence(log_read=lr_frozen)).state == "frozen",
          "a clean log-only query still reaches frozen")

    # ONE field at a time. The sentinels are never inspected: the refusal must fire on
    # PRESENCE, which is exactly what masking is.
    lone = [
        ("sid", dict(sid="sid-1")),
        ("claim_read", dict(claim_read=object())),
        ("candidates", dict(candidates=[C(1, NOW_MS)])),
        ("record", dict(record=object())),
        ("jsonl_grew", dict(jsonl_grew=False)),
        ("jsonl_age_ms", dict(jsonl_age_ms=H)),
        ("tool", dict(tool=object())),
        ("jsonl_turn", dict(jsonl_turn=object())),
        ("ps_ok=False", dict(ps_ok=False)),
        ("store_ok=False", dict(store_ok=False)),
    ]
    for label, kw in lone:
        v = liv.evaluate(liv.Evidence(log_read=lr_frozen, **kw))
        check(v.state == "unknown" and v.reason == "log-read-on-session-query",
              "%s ALONE must refuse the log axis; got %s/%s %s"
              % (label, v.state, v.reason, v.detail))


@test("T52 `cpu-advanced` renders an UNREAD delta as `?`, never a fabricated `0.00s`")
def t52():
    """⛔ THE STEP-2 VETO'S DETAIL MUST NOT INVENT A MEASUREMENT.

    `(ev.cpu.delta_s or 0.0)` / `(ev.cpu.window_ms or 0)` turned `None` into `0`, and the MCP surface
    ALWAYS constructs `CpuSample(advanced=…, delta_s=None, window_ms=None)` (`server.py`), so every
    such verdict in the fleet rendered `cpu +0.00s over 0s (tolerance 0.10s)` beside a
    `running-quiet` state — the module's own contradicting-evidence class (the `bytes_delta=-990`
    fix) — and violated the rule `_n()` states a few lines below: an unread value is `?`, never `0`.

    This arm exists because the FIX for that defect had no test at all: reverting it left the whole
    suite green, so it could (and did) ship unpinned.
    """
    holder = liv.Candidate(pid=os.getpid(), observed=liv.HOLDER, kind="argv", start_seconds=None)
    base = dict(sid="sid-1", now_ms=NOW_MS, jsonl_grew=False, jsonl_age_ms=5 * M,
                candidates=[holder])
    # (1) THE UNREAD SHAPE — an advancing sample with no numbers, exactly what the MCP path builds.
    v = liv.evaluate(liv.Evidence(**base, cpu=liv.CpuSample(advanced=True)))
    check(v.state == "running-quiet" and v.reason == "cpu-advanced",
          "an advancing CPU sample is the step-2 veto; got %s/%s" % (v.state, v.reason))
    check("0.00s" not in v.detail and "over 0s" not in v.detail,
          "an UNREAD delta must not render as 0; got %r" % v.detail)
    check(v.detail == "cpu +? over ?",
          "both unread numbers render `?`, with no tolerance claim; got %r" % v.detail)
    # (2) THE READ SHAPE — real numbers still render, and the tolerance is stated with them.
    v = liv.evaluate(liv.Evidence(**base,
                                 cpu=liv.CpuSample(advanced=True, delta_s=0.5, window_ms=20000)))
    check(v.detail == "cpu +0.50s over 20s (tolerance 0.10s)",
          "a measured delta renders with its window and tolerance; got %r" % v.detail)
    # (3) AND THE VETO IS `is True`: an unattributable (`None`) or flat (`False`) sample is NOT
    #     progress — it must fall through the ladder rather than claim `cpu-advanced`.
    for adv in (None, False):
        v = liv.evaluate(liv.Evidence(**base, cpu=liv.CpuSample(advanced=adv)))
        check(v.reason != "cpu-advanced",
              "advanced=%r must not be read as progress; got %s/%s" % (adv, v.state, v.reason))


@test("T58 `tool_age_max` decides on the LAST PAIR — the #3987 fixture: three readings from "
      "ONE lane that was called wedged three times while working")
def t58():
    """⛔ ONE SAMPLE IS NOT A READING OF EITHER KIND (#4106).

    `task_status` reports the child's `tool_age_max` — how long its oldest open tool call has been
    open. A single number cannot distinguish *the same call is still open* from *a call just
    started*: 116 min is the first in one case and the second in the other. Measured cost: a
    WORKING `pi` task child (#3987) was called wedged **three times in one session**, each on a
    different single-sample inference (`no child process` — an `edit` writes in-process; `26 min,
    no file change` — it was running its test suite; `145 min, no file change` — `git status` was
    clean because it had ALREADY COMMITTED and kept working).

    The fixture is that lane's own recorded readings, `tool_age_max` 6,961,576 ms (116 min) then
    18,052 ms then 0 ms — the call ended, the child moved on — plus the shape that is genuinely
    hung (the same age across two samples, past the watchdog's own backstop).

    ⛔ THE BOUND IS CITED, NOT INVENTED: `tool_stall_ms()` (the watchdog's `tool-stall` age
    backstop, 4 h at the 6 h cap) and the comparison is STRICT `>`, exactly as
    `tool_veto_expired` states it — so a 116 min open call is PENDING, never wedged.
    """
    def hb(*ages, readable=True, in_flight=None):
        return liv.HeartbeatRead(
            readable=readable, source="fixture",
            samples=tuple(liv.HeartbeatSample(age_ms=a, in_flight=in_flight) for a in ages))

    def verdict(h):
        return liv.evaluate(liv.Evidence(heartbeat=h))

    # (1) THE SINGLE SAMPLE — the abstention the doctrine defines, for ANY age. Even an age far
    #     past the backstop is not a wedge on one reading: with nothing to compare it to, "still
    #     running" and "just started" are indistinguishable.
    for one in (6_961_576, 18_052, 0, 18_000_000):
        v = verdict(hb(one))
        check(v.state == "unknown" and v.reason == "tool-age-single-sample",
              "ONE sample (%d) must abstain, never decide; got %s/%s %s"
              % (one, v.state, v.reason, v.detail))
        check("samples=%d" % one in v.detail,
              "the abstention names the reading it could not use; got %r" % v.detail)

    # (2) THE RESET — #3987's actual sequence. The last pair DROPS, so the call that was open
    #     ENDED and the child moved on: positive liveness evidence, `running-quiet` (= alive).
    v = verdict(hb(6_961_576, 18_052))
    check(v.state == "running-quiet" and v.reason == "tool-age-reset",
          "a resetting age is MOVEMENT; got %s/%s %s" % (v.state, v.reason, v.detail))
    v = verdict(hb(6_961_576, 18_052, 0))
    check(v.state == "running-quiet" and v.reason == "tool-age-reset",
          "the three real readings end in a reset; got %s/%s" % (v.state, v.reason))

    # (3) THE SAME CALL, UNDER ITS BACKSTOP — the 116 min reading: PENDING. Not wedged (a long
    #     tool call is what a working child looks like), and not alive either (nothing moved).
    bound = liv.tool_stall_ms()
    check(bound == 4 * H, "the cited backstop is the watchdog's 4h; got %d" % bound)
    v = verdict(hb(6_961_576, 7_100_000))
    check(v.state == "unknown" and v.reason == "tool-age-open-pending",
          "a growing age UNDER the backstop is pending, not wedged; got %s/%s %s"
          % (v.state, v.reason, v.detail))
    check("bound=%dms" % bound in v.detail, "the detail states the bound; got %r" % v.detail)
    # No observable movement at all is also NOT a wedge (two equal readings cannot show a stall).
    v = verdict(hb(6_961_576, 6_961_576))
    check(v.state == "unknown" and v.reason == "tool-age-open-pending",
          "an unchanged age is pending, never wedged; got %s/%s" % (v.state, v.reason))

    # (4) THE SAME CALL, PAST ITS BACKSTOP — the shape that really is stuck. Strict `>`, the same
    #     comparison `tool_veto_expired` makes: at the bound the watchdog has not cut yet.
    v = verdict(hb(18_000_000, 18_100_000))
    check(v.state == "wedged" and v.reason == "tool-age-open-stable",
          "a stable age past the backstop is wedged; got %s/%s" % (v.state, v.reason))
    v = verdict(hb(bound, bound))
    check(v.reason == "tool-age-open-pending",
          "AT the bound is not past it (strict `>`); got %s/%s" % (v.state, v.reason))
    v = verdict(hb(bound, bound + 1))
    check(v.state == "wedged", "one ms past the bound is wedged; got %s/%s" % (v.state, v.reason))

    # (5) THE SOURCE'S OWN IN-FLIGHT COUNT DECIDES FIRST, when it states one. The parent does NOT
    #     reset `toolAgeMaxMs` at `tool_end` (`builtin-tools/index.ts:2765-2772`) and is safe only
    #     because its own clause requires `toolsInFlight > 0` — so an age with NO call open is a
    #     STALE MAX. Reading it as an open call is the same false-wedged class as #3987.
    v = verdict(hb(14_460_001, 14_460_001, in_flight=False))
    check(v.state == "running-quiet" and v.reason == "tool-age-no-call-open",
          "an age with no call in flight is a stale max, never a wedge; got %s/%s %s"
          % (v.state, v.reason, v.detail))
    # …and a stated IN-FLIGHT call keeps the pair semantics (this stays wedged, not excused).
    v = verdict(hb(18_000_000, 18_100_000, in_flight=True))
    check(v.state == "wedged", "an in-flight call past the bound is still wedged; got %s/%s"
          % (v.state, v.reason))

    # (6) NO HEARTBEAT AT ALL — an abstention with a NAMED reason, never a verdict. An absent
    #     reading is not a reading of zero, and silence decides nothing in either direction.
    for h in (hb(), hb(readable=False), hb(1, 2, readable=False)):
        v = verdict(h)
        check(v.state == "unknown" and v.reason == "heartbeat-unreadable",
              "an unreadable/absent heartbeat abstains; got %s/%s" % (v.state, v.reason))
    check(verdict(liv.HeartbeatRead(readable=False, detail="unreadable:/nope (FileNotFoundError)"))
          .detail.startswith("unreadable:/nope"),
          "the read failure's own fact is carried into the verdict")


@test("T59 the heartbeat axis is INERT, and MASKING is refused in BOTH directions")
def t59():
    """⛔ ONE AXIS PER QUERY, AND THE REFUSAL MUST WORK FROM EITHER SIDE.

    `heartbeat` is a third added axis, so it inherits the rule the claim axis and the log axis
    already follow (#1777 B7): supplying it TOGETHER with session/claim/CPU evidence must be
    refused BY NAME, never resolved by whichever arm happens to run first — a heartbeat read
    that won would DISCARD a supplied session verdict, and a log read that won would discard a
    supplied heartbeat. Both directions are pinned here because each one alone is a silent
    masking door.
    """
    hb = liv.HeartbeatRead(readable=True, source="fixture",
                           samples=(liv.HeartbeatSample(6_961_576), liv.HeartbeatSample(18_052)))
    # CONTROL FIRST: alone, the axis decides (`reset` → running-quiet), otherwise "refuse every
    # query" would pass this test.
    check(liv.evaluate(liv.Evidence(heartbeat=hb)).reason == "tool-age-reset",
          "a clean heartbeat-only query still reaches its verdict")

    # (1) ONE field of another axis at a time: the refusal fires on PRESENCE (the sentinels are
    #     never inspected — that IS what masking means).
    lone = [
        ("sid", dict(sid="sid-1")),
        ("claim_read", dict(claim_read=object())),
        ("candidates", dict(candidates=[C(1, NOW_MS)])),
        ("record", dict(record=object())),
        ("jsonl_grew", dict(jsonl_grew=False)),
        ("jsonl_age_ms", dict(jsonl_age_ms=H)),
        ("tool", dict(tool=object())),
        ("jsonl_turn", dict(jsonl_turn=object())),
        ("cpu", dict(cpu=liv.CpuSample(advanced=True))),
        ("child", dict(child=liv.ChildEvidence(in_flight=True))),
        ("ps_ok=False", dict(ps_ok=False)),
        ("store_ok=False", dict(store_ok=False)),
    ]
    for label, kw in lone:
        v = liv.evaluate(liv.Evidence(heartbeat=hb, **kw))
        check(v.state == "unknown" and v.reason == "heartbeat-on-session-query",
              "%s ALONE must refuse the heartbeat axis; got %s/%s %s"
              % (label, v.state, v.reason, v.detail))

    # (2) THE OTHER DIRECTION: a LOG query that also carries a heartbeat is refused by the LOG
    #     arm (it runs first), so neither axis can be masked by the other.
    lr = LR(alive=True, size_delta=0, transcript_grew=False, cpu_delta_cs=0,
            age_ms=liv.LOG_FREEZE_MS + H, window_ms=liv.LOG_WINDOW_MS)
    v = liv.evaluate(liv.Evidence(log_read=lr, heartbeat=hb))
    check(v.state == "unknown" and v.reason == "log-read-on-session-query",
          "a heartbeat must not be masked by a log read either; got %s/%s"
          % (v.state, v.reason))

    # (3) INERT WHEN ABSENT: a session query's verdict is EXACTLY what it was before the axis
    #     existed, field for field. Asserted against a LITERAL (not against the same call with
    #     `heartbeat=None`): two field-for-field identical `Evidence` instances take the same path
    #     by construction, so that comparison could never fail and pinned nothing.
    holder = liv.Candidate(pid=os.getpid(), observed=liv.HOLDER, kind="argv")
    session = dict(sid="sid-1", now_ms=NOW_MS, jsonl_grew=False, jsonl_age_ms=5 * M,
                   candidates=[holder])
    check(liv.evaluate(liv.Evidence(**session)).to_dict()
          == {"state": "running-quiet", "reason": "quiet-within-bound",
              "holder_pid": os.getpid(), "witnesses": [], "detail": ""},
          "the session ladder's verdict is unchanged by the new slot")


@test("T60 `tool_age_max` is READ from the three shapes the fleet really writes, in ORDER")
def t60():
    """ACQUISITION IS NOT A VERDICT — and order is the signal, so nothing here may re-sort.

    The same number appears in three places a reader might copy from, and all three are
    supported by ONE pattern: the child's own `[task-heartbeat] tick` marker, the `task_status`
    JSON view, and the watchdog's `Alive state:` diagnostic line (measured shapes, this repo).
    The source's in-flight count is read from the SAME line as the age, because an age from one
    tick and a count from another would let a stale max answer for a call that is not open.
    """
    marker = ("[task-heartbeat] tick nonce=abc tools=1 turn=1 stream_age_ms=6961576 "
              "tool_age_max_ms=6961576 tool_updates=1 cpu_ms=135910 cpu_stall_ms=0 "
              "cpu_advanced=1 saw_msg=1 saw_tool=1 progress=1")
    as_json = ('{"status": "alive", "heartbeat": {"markers": 634, "ticks": 343, '
               '"tools_in_flight": 1, "turn_active": true, "tool_age_max_ms": 18052}}')
    alive_state = ("Alive state: toolsInFlight=1 turnActive=true streamAgeMs=18052 "
                   "toolAgeMaxMs=18052 everSawRealActivity=true lastMarkerAgeMs=9000")
    snake = "tool_age_max=18052ms"     # the reader-facing rendering of the same field

    def ages(text, **kw):
        return [s.age_ms for s in liv.parse_heartbeat_samples(text, **kw)]

    check(ages(marker) == [6_961_576], "the tick marker parses")
    check(ages(as_json) == [18_052], "the task_status JSON parses")
    check(ages(alive_state) == [18_052], "the Alive state line parses")
    check(ages(snake) == [18_052], "the `ms`-suffixed spelling parses")
    check(ages("[task-heartbeat] ready nonce=abc") == [],
          "a line with no age is NOT a reading of 0")
    check(ages("") == [], "empty input yields no samples")
    # The IN-FLIGHT count comes from the same line, in all three shapes, and `None` when absent.
    check([s.in_flight for s in liv.parse_heartbeat_samples(marker)] == [True],
          "`tools=1` on the marker line is an in-flight call")
    check([s.in_flight for s in liv.parse_heartbeat_samples(as_json)] == [True],
          "`tools_in_flight` in the JSON is an in-flight call")
    check([s.in_flight for s in liv.parse_heartbeat_samples(alive_state)] == [True],
          "`toolsInFlight=` on the Alive state line is an in-flight call")
    check([s.in_flight for s in liv.parse_heartbeat_samples(
        "[task-heartbeat] tick nonce=abc tools=0 tool_age_max_ms=14460001")] == [False],
        "`tools=0` is NO call in flight — the stale-max shape")
    check([s.in_flight for s in liv.parse_heartbeat_samples(snake)] == [None],
        "a source that does not state a count yields None, never a guess")

    # ⛔ A TOKEN LONGER THAN 10 DIGITS IS NOT A READING. `int()` accepts it happily, so a
    #    shape-drifted line would become a real AGE and could clear the 4h backstop in one step.
    check(ages("tool_age_max_ms=99999999999999") == [],
          "an over-long token is DROPPED, never truncated into a reading")

    # ORDER IS PRESERVED — the last pair is the decision, so a sort would destroy the signal.
    three = "\n".join([
        marker,
        "[task-heartbeat] tick nonce=abc tools=1 turn=1 tool_age_max_ms=18052",
        "[task-heartbeat] tick nonce=abc tools=0 turn=1 tool_age_max_ms=0",
    ])
    check(ages(three) == [6_961_576, 18_052, 0],
          "samples stay in FILE order; got %r" % (ages(three),))

    # THE NONCE FENCE: another dispatch's markers are dropped when the caller names its own, and
    # a source that carries SEVERAL is a fence the axis cannot judge — so it abstains.
    check(ages(three + "\n[task-heartbeat] tick nonce=OTHER tools=1 tool_age_max_ms=9", nonce="abc")
          == [6_961_576, 18_052, 0],
          "a foreign dispatch's marker is not this child's evidence")
    mixed = liv.heartbeat_from_text(three + "\n[task-heartbeat] tick nonce=OTHER tools=0 "
                                            "tool_age_max_ms=0", source="fixture")
    check(mixed.nonces == ("abc", "OTHER"), "every distinct nonce is recorded; got %r"
          % (mixed.nonces,))
    v = liv.evaluate(liv.Evidence(heartbeat=mixed))
    check(v.state == "unknown" and v.reason == "heartbeat-ambiguous-nonce",
          "a multi-dispatch source abstains instead of letting the last marker decide; got %s/%s %s"
          % (v.state, v.reason, v.detail))

    # THE FILE DOOR, end to end: two ticks of one child's log ⇒ the reset verdict.
    tmp = tempfile.mkdtemp(prefix="liv-hb-")
    try:
        path = os.path.join(tmp, "child.log")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(three)
        hb = liv.gather_heartbeat(path)
        check(hb.readable and tuple(s.age_ms for s in hb.samples) == (6_961_576, 18_052, 0),
              "the whole file is read in order; got %r" % ([s.age_ms for s in hb.samples],))
        check(hb.source == path, "the read names its source")
        check(hb.age_ms is not None and hb.age_ms < liv.HEARTBEAT_TIMEOUT_MS,
              "a FRESH file carries a small source age; got %r" % hb.age_ms)
        check(not hb.ended, "a live child's log carries no end marker")
        # The child recomputes `tool_age_max_ms` from its CURRENT in-flight tools every tick, so
        # its last tick (`tools=0`) reports no open call: the file door's verdict is
        # `tool-age-no-call-open`, which is the same "alive" answer the reset pair gives.
        check(liv.evaluate(liv.Evidence(heartbeat=hb)).reason == "tool-age-no-call-open",
              "the file door feeds the same verdict (no call open on the last tick)")
        # A file with no age token is UNREADABLE (fail closed), never `0 ms`.
        none_path = os.path.join(tmp, "no-age.log")
        with open(none_path, "w", encoding="utf-8") as fh:
            fh.write("[task-heartbeat] ready nonce=abc\n")
        hb = liv.gather_heartbeat(none_path)
        check(not hb.readable and hb.samples == (),
              "a token-less file abstains; got readable=%r samples=%r" % (hb.readable, hb.samples))
        check(liv.evaluate(liv.Evidence(heartbeat=hb)).reason == "heartbeat-unreadable",
              "and the abstention is NAMED")
        # A file that cannot be read at all is the same abstention, with its own fact.
        hb = liv.gather_heartbeat(os.path.join(tmp, "absent.log"))
        check(not hb.readable and hb.detail.startswith("unreadable:"),
              "a missing file reports the failed read; got %r" % hb.detail)

        # ── THE CLI: the pair is REPEATABLE, because one flag that holds one reading would
        #    make the pre-fix error the only expressible query.
        def cli(*args):
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = liv.main(list(args))
            return rc, out.getvalue().strip(), err.getvalue().strip()

        rc, out, _ = cli("--tool-age-ms", "6961576", "--tool-age-ms", "18052")
        check(rc == 0 and out.startswith("running-quiet tool-age-reset"),
              "two samples decide at the CLI; got rc=%d %r" % (rc, out))
        rc, out, _ = cli("--tool-age-ms", "6961576")
        check(rc == 3 and out.startswith("unknown tool-age-single-sample"),
              "a single sample ABSTAINS at the CLI (rc 3); got rc=%d %r" % (rc, out))
        rc, out, _ = cli("--heartbeat", path)
        check(rc == 0 and "tool-age-no-call-open" in out,
              "`--heartbeat FILE` reads the child's own log; got rc=%d %r" % (rc, out))
        rc, out, _ = cli("--heartbeat-json", path)
        check(rc == 0 and "tool-age-no-call-open" in out, "`--heartbeat-json` is the same door")
        # Two sources of the SAME samples is refused: the axis decides on the LAST PAIR, so a
        # silent concatenation would let flag order change the verdict.
        rc, out, err = cli("--tool-age-ms", "5", "--heartbeat", path)
        check(rc == 2 and "one" in err, "two sample sources are refused; got rc=%d %r" % (rc, err))
        # A negative age is not a reading, and clamping it would rewrite the caller's sample.
        rc, out, err = cli("--tool-age-ms", "-1", "--tool-age-ms", "5")
        check(rc == 2, "a negative age is a usage error; got rc=%d %r" % (rc, err))
        # A two-axis query is a USAGE error (rc 2), not an abstention a caller would retry.
        rc, out, err = cli("--sid", "abc", "--tool-age-ms", "5", "--tool-age-ms", "9")
        check(rc == 2 and "separately" in err,
              "`--sid` with a heartbeat source is rc 2; got rc=%d %r" % (rc, err))
        # A nonce fence with no marker source advertises a fence that does not exist.
        rc, out, err = cli("--nonce", "abc", "--tool-age-ms", "5", "--tool-age-ms", "9")
        check(rc == 2, "`--nonce` without `--heartbeat` is a usage error; got rc=%d" % rc)
        # ⛔ A STATED SOURCE AGE ARMS THE FRESHNESS GATE ON THE STATED-PAIR DOOR TOO. The gate is
        #    a property of the READ, not of the door the samples came through: accepting
        #    `--source-age-ms` here and discarding it published `running-quiet` rc 0 for readings
        #    the caller had just said were old — the same 29-day-old-source class the FILE arm
        #    closes, reachable through the caller's own stated evidence.
        rc, out, _ = cli("--tool-age-ms", "6961576", "--tool-age-ms", "18052",
                         "--source-age-ms", str(29 * 24 * 3600 * 1000))
        check(rc == 3 and out.startswith("unknown heartbeat-stale"),
              "a STALE stated age abstains on the flag shape (rc 3); got rc=%d %r" % (rc, out))
        rc, out, _ = cli("--tool-age-ms", "6961576", "--tool-age-ms", "18052",
                         "--source-age-ms", "12000")
        check(rc == 0 and out.startswith("running-quiet tool-age-reset"),
              "a FRESH stated age still decides — the gate is ARMED, not asserted; "
              "got rc=%d %r" % (rc, out))
        # …and a flag that can never apply is refused by NAME, exactly as `--nonce` is above.
        rc, out, err = cli("--source-age-ms", "12000", "--sid", "abc")
        check(rc == 2 and "--source-age-ms" in err,
              "`--source-age-ms` on a session query is a usage error; got rc=%d %r" % (rc, err))
        # No evidence at all is still a usage error, not an abstention.
        rc, out, err = cli()
        check(rc == 2 and "usage" in err, "no evidence is a usage error; got rc=%d" % rc)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


@test("T61 a heartbeat SOURCE must be fresh, live and single-dispatch before any age is believed")
def t61():
    """⛔ THE AXIS WAS READING A FILE AND BELIEVING IT ABOUT *NOW*.

    Three measured false verdicts, all from the newest input on the surface (each reproduced at
    `origin/main`+the #4106 branch, 2026-11-17, so none of them is hypothetical):

      1. a **29-day-old** log of a long-gone child (mtime 2025-10-18) → `running-quiet` rc 0. The
         heartbeat is the CHILD's liveness signal, so a source past the watchdog's own heartbeat
         bound is a reading of something that stopped emitting: `heartbeat-stale`. Bound CITED
         (`HEARTBEAT_TIMEOUT_MS`, 30 min — the watchdog's own), never invented here.
      2. a **finished** run — the child's own `[task-heartbeat] session_end`, or the `task_status`
         view's `{"status": "done", "alive": false, "session_ended": true}` — carrying a stale
         `tool_age_max` → `wedged` for a run whose own bytes said it was over:
         `heartbeat-session-ended`. A finished run's tool age is HISTORY.
      3. `toolAgeMaxMs` with `toolsInFlight = 0`: the parent deliberately does not reset the max at
         `tool_end` (`builtin-tools/index.ts:2765-2772`) and is safe only because its own clause
         requires `toolsInFlight > 0` — so a big age with no call open is a STALE MAX, and
         `tool-age-no-call-open` (never `wedged`).

    Plus the fence: markers from SEVERAL dispatches (the forged-line case the nonce exists for)
    abstain (`heartbeat-ambiguous-nonce`) unless the caller names its own nonce.
    """
    def ev_text(text, **kw):
        return liv.evaluate(liv.Evidence(heartbeat=liv.heartbeat_from_text(text, source="t", **kw)))

    # (1) THE RUN IS OVER — both shapes the fleet writes.
    ended_marker = ("[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18000000\n"
                    "[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18010000\n"
                    "[task-heartbeat] session_end nonce=abc\n")
    v = ev_text(ended_marker)
    check(v.state == "unknown" and v.reason == "heartbeat-session-ended",
          "a child's own end marker outranks its last tool age; got %s/%s %s"
          % (v.state, v.reason, v.detail))
    done_dump = ('{"status": "done", "alive": false, "heartbeat": {"tools_in_flight": 0, '
                 '"session_ended": true, "tool_age_max_ms": 14460001}}\n') * 2
    v = ev_text(done_dump)
    check(v.state == "unknown" and v.reason == "heartbeat-session-ended",
          "a DONE status dump is not a wedged lane; got %s/%s" % (v.state, v.reason))
    # …and the LIVE dump of the same shape is NOT excused (the gate is on the terminal fact only).
    live_dump = '{"status": "alive", "heartbeat": {"tools_in_flight": 1, "tool_age_max_ms": 18000000}}\n'
    v = ev_text(live_dump + live_dump.replace("18000000", "18010000"))
    check(v.state == "wedged", "a live dump past the bound is still wedged; got %s/%s"
          % (v.state, v.reason))

    # (2) A STALE SOURCE DECIDES NOTHING. Driven through the FILE door so the mtime age is real.
    tmp = tempfile.mkdtemp(prefix="liv-hb-stale-")
    try:
        path = os.path.join(tmp, "old.log")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=6961576\n"
                     "[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18052\n")
        old = liv.time.time() - 29 * 24 * 3600
        os.utime(path, (old, old))
        hb = liv.gather_heartbeat(path)
        check(hb.age_ms is not None and hb.age_ms > liv.HEARTBEAT_TIMEOUT_MS,
              "the door reads a 29-day-old mtime age; got %r" % hb.age_ms)
        v = liv.evaluate(liv.Evidence(heartbeat=hb))
        check(v.state == "unknown" and v.reason == "heartbeat-stale",
              "a 29-day-old log must not publish a live state; got %s/%s %s"
              % (v.state, v.reason, v.detail))
        check("heartbeat bound" in v.detail, "the abstention cites the bound; got %r" % v.detail)
        # THE CONTROL: the same bytes, FRESH, do decide — otherwise "stale everything" passes.
        os.utime(path, None)
        v = liv.evaluate(liv.Evidence(heartbeat=liv.gather_heartbeat(path)))
        check(v.reason == "tool-age-reset", "the same bytes, fresh, decide; got %s/%s"
              % (v.state, v.reason))
        # The caller-STATED pair has no source age, so the staleness gate cannot invent one.
        stated = liv.HeartbeatRead(readable=True, source="flag",
                                   samples=(liv.HeartbeatSample(6961576),
                                            liv.HeartbeatSample(18052)))
        check(stated.age_ms is None
              and liv.evaluate(liv.Evidence(heartbeat=stated)).reason == "tool-age-reset",
              "a caller-stated pair carries no file age and is not gated on one")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    # (3) THE FENCE APPLIES TO EVERY LINE ONCE IT IS GIVEN — not only to `[task-heartbeat]` ones.
    #     The capture log is raw stdout+stderr (`extensions/shared/task-runs.ts:83`), so an
    #     appendable file accepted a forged `task_status`-shaped line THROUGH the fence and flipped
    #     `wedged` -> `running-quiet`. Measured before the fix:
    #     `--heartbeat forged.log --nonce abc` printed `running-quiet tool-age-no-call-open
    #     samples=18000000,18010000,3,4` rc 0 for a child whose own markers said `wedged`.
    forged = ("[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18000000\n"
              "[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18010000\n"
              '{"status": "alive", "heartbeat": {"tools_in_flight": 0, "tool_age_max_ms": 3}}\n'
              '{"status": "alive", "heartbeat": {"tools_in_flight": 0, "tool_age_max_ms": 4}}\n')
    v = ev_text(forged, nonce="abc")
    check(v.state == "wedged",
          "a line that cannot show the dispatch's nonce is not its evidence; got %s/%s %s"
          % (v.state, v.reason, v.detail))

    # (4) A CHILD'S OWN OUTPUT IS NOT ITS END MARKER. The source is the capture log (raw stdout), so
    #     a child that PRINTS the token — editing `task-heartbeat.ts`, quoting this doc — must not
    #     abstain its own diagnosis. The marker is recognised only as a LINE that IS the marker.
    prose = ("[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18000000\n"
             "[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18010000\n"
             "the marker is spelled [task-heartbeat] session_end nonce=abc\n")
    v = ev_text(prose)
    check(v.state == "wedged", "quoted prose must not read as an end marker; got %s/%s %s"
          % (v.state, v.reason, v.detail))
    # …and printing a `nonce=` TOKEN must not turn one dispatch's log into several: the HARVEST is
    # marker-scoped (the fence is not), so the ambiguity gate is about markers, not prose.
    printed_nonce = ("[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18000000\n"
                     "[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18010000\n"
                     "every marker carries nonce=${nonce} on its line\n")
    v = ev_text(printed_nonce)
    check(v.state == "wedged",
          "a PRINTED nonce token is not a second dispatch; got %s/%s %s"
          % (v.state, v.reason, v.detail))
    # …and another DISPATCH's end marker is fenced out with it, instead of poisoning the query.
    other_end = ("[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18000000\n"
                 "[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18010000\n"
                 "[task-heartbeat] session_end nonce=OTHER\n")
    check(ev_text(other_end, nonce="abc").state == "wedged",
          "a fenced-out dispatch's session_end is dropped, not read")
    check(ev_text(other_end).reason == "heartbeat-session-ended",
          "…while the unfenced read still sees it and abstains")

    # (5) A PIPE HAS NO AGE, SO IT MUST BE STATED. An unknown age silently skipped the staleness
    #     gate, and `cat old.log | liveness.py --heartbeat -` published `running-quiet` rc 0 for a
    #     29-day-old log. `--source-age-ms` is the caller's statement (it also covers a log COPIED
    #     off another box, whose mtime is the copy's, not the child's last emission).
    piped = ("[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=6961576\n"
             "[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18052\n")

    def through_pipe(text, **kw):
        real, sys.stdin = sys.stdin, io.StringIO(text)
        try:
            return liv.gather_heartbeat("-", **kw)
        finally:
            sys.stdin = real

    hb = through_pipe(piped, source_age_ms=29 * 24 * 3600 * 1000)
    check(hb.readable, "a stated age is enough for a pipe")
    v = liv.evaluate(liv.Evidence(heartbeat=hb))
    check(v.state == "unknown" and v.reason == "heartbeat-stale",
          "a pipe with a stated stale age abstains; got %s/%s" % (v.state, v.reason))
    hb = through_pipe(piped, source_age_ms=0)
    fresh = liv.evaluate(liv.Evidence(heartbeat=hb))
    check(fresh.reason == "tool-age-reset",
          "a fresh stated age decides; got %s/%s" % (fresh.state, fresh.reason))
    hb = liv.gather_heartbeat("-")
    check(not hb.readable and "--source-age-ms" in hb.detail,
          "a pipe with NO stated age is an abstention naming the flag; got %r" % hb.detail)

    # (3) THE FENCE, two ways: named nonce filters; several nonces abstain.
    mixed = ("[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18000000\n"
             "[task-heartbeat] tick nonce=abc tools=1 tool_age_max_ms=18010000\n"
             "[task-heartbeat] tick nonce=FORGED tools=0 tool_age_max_ms=0\n")
    v = ev_text(mixed)
    check(v.state == "unknown" and v.reason == "heartbeat-ambiguous-nonce",
          "a forged marker must not flip a wedged child; got %s/%s" % (v.state, v.reason))
    v = ev_text(mixed, nonce="abc")
    check(v.state == "wedged", "with the dispatch's own nonce the pair still decides; got %s/%s"
          % (v.state, v.reason))
    # A nonce that matches NOTHING is an abstention, not a silent empty read.
    v = ev_text(mixed, nonce="nope")
    check(v.state == "unknown" and v.reason == "heartbeat-unreadable",
          "a nonce matching no marker abstains; got %s/%s" % (v.state, v.reason))
    check("nonce=nope" in v.detail, "and names the fence it could not satisfy; got %r" % v.detail)


@test("T62 a mutation count names the HOST it was measured on, and a host-coupled mutant says so")
def t62():
    # ⛔ THE SAME SOURCE BYTES READ `MISSED=0` AND `MISSED=2` IN ONE ROUND (#4110 round 4). A fixer
    # measured on Linux, a reviewer reasoned from a macOS box, and NEITHER LINE NAMED ITS HOST — so
    # two facts about two boxes were argued as a contradiction about the code. The summary line is
    # the artifact a reader quotes, so the line carries the box; and a mutant whose catch depends on
    # the host DECLARES that dependency, so a miss reports it instead of implicating the source.
    host_rx = re.compile(r"^MUTATIONS=\d+ CAUGHT=\d+ MISSED=\d+ "
                         r"\([a-z0-9_]+/python\d+\.\d+\.\d+\)$")
    line = mutation_summary(132, 132, 0)
    check(host_rx.match(line) is not None,
          "the summary names the host it was measured on; got %r" % line)
    check(platform.system().lower() in line
          and "python%d.%d.%d" % sys.version_info[:3] in line,
          "…and that host is the RUNNING one, not a literal; got %r" % line)

    # NON-VACUITY: this is the shape both heads printed before this gate existed
    # (`66e9ec87c`/`4938f70cf` printed `MUTATIONS=132 CAUGHT=132 MISSED=0`; the macOS reading of
    # the same bytes printed `MUTATIONS=132 CAUGHT=131 MISSED=1`). The gate must REJECT it.
    pre_fix = "MUTATIONS=132 CAUGHT=131 MISSED=1"
    check(host_rx.match(pre_fix) is None,
          "the pre-fix line must NOT satisfy the host gate; got %r" % pre_fix)

    # A HOST-COUPLED mutant declares what its catch needs, and a MISS prints it.
    coupled = [m for m in MUTATIONS if m.requires]
    check(bool(coupled),
          "at least one host-coupled mutant is DECLARED — declaring none asserts every catch is "
          "host-free, which this suite cannot (the `/proc`→`ps` fixture needs a `ps` that answers)")
    proc_fallback = [m for m in coupled if "proc = None" in m.new]
    check(len(proc_fallback) == 1,
          "the `/proc` reader's `ps`-fallback mutant is the declared one — its fixture proves the "
          "fallback by asserting pid 1 gets NO number, which only a host whose `ps` can answer "
          "can distinguish; got %r" % [m.new for m in coupled])
    for m in coupled:
        note = _miss_note(m)
        check("REQUIRES" in note and m.requires in note,
              "a MISS names the requirement the host lacked; got %r" % note)
    plain = [m for m in MUTATIONS if not m.requires][0]
    check(_miss_note(plain) == "",
          "a host-free mutant adds no host note; got %r" % _miss_note(plain))


@test("T63 every mutant run is BOUNDED: stdin is DEVNULL and the wait has a timeout")
def t63():
    # ⛔ THE HARNESS ITSELF WAS THE HANG (#4110 round 5). T61(5) deliberately reads the REAL stdin
    # (that is how it proves the refusal happens BEFORE the read), so its paired mutant — the
    # source-age gate deleted — reached `sys.stdin.read()` on whatever stdin the RUNNER inherited.
    # CI handed it a non-tty (EOF ⇒ red); a terminal hands it a tty (blocks forever), and from a
    # tty `--mutations` therefore could not produce the evidence this header and docs §8 quote.
    # Both bounds are pinned here by BEHAVIOUR — a blocking fd 0 and a child that never exits — so
    # the rows fail on what the harness DOES, not on how its source is spelled.
    child = "import sys; sys.stdin.read(); print('PASS=0 FAIL=1'); sys.exit(1)"
    r, w = os.pipe()               # an open pipe: read() blocks until EOF, which never arrives
    saved = os.dup(0)
    try:
        os.dup2(r, 0)              # exactly what a tty (or a live pipe) hands a child
        rc, body, timed_out = _run_mutant({}, argv=[sys.executable, "-c", child], timeout=10)
    finally:
        os.dup2(saved, 0)
        os.close(saved)
        os.close(r)
        os.close(w)
    check(not timed_out and rc == 1,
          "a mutant that READS STDIN still finishes — it is given DEVNULL, so read() is EOF; "
          "got rc=%r timed_out=%r" % (rc, timed_out))
    check("PASS=0 FAIL=1" in body, "…and its own output still comes back; got %r" % body)

    rc, body, timed_out = _run_mutant(
        {}, argv=[sys.executable, "-c", "import time; time.sleep(8)"], timeout=1)
    check(timed_out and rc is None,
          "a mutant that never EXITS is REPORTED as a timeout instead of waited for; "
          "got rc=%r timed_out=%r" % (rc, timed_out))
    check(_mutation_caught(None, "PASS=0 FAIL=1\n", True) is False,
          "…and a timed-out run is NEVER counted as caught, however red its partial output looks")
    check(_mutation_caught(1, "PASS=0 FAIL=1\n", False) is True,
          "…while a completed RED run still is — the bound must not eat real catches")


class Mutation:
    def __init__(self, test_name, target, old, new, why, requires=""):
        self.test_name = test_name
        self.target = target          # "module" | "lib" | "harness" (a guard in THIS file)
        self.old = old
        self.new = new
        self.why = why
        # ⛔ THE HOST CAPABILITY this mutant needs in order to be CAUGHT — empty when the catch
        # is a property of the source alone. A mutation count is a measurement OF A BOX, not a
        # property of the code, and one round of this PR (#4110) produced `MISSED=0` and
        # `MISSED=2` for the SAME source bytes from two boxes. A coupled mutant that misses is
        # then a fact about the host, and the printed note says so instead of implicating the
        # code. T62 holds this to the suite.
        self.requires = requires


MUTATIONS = [
    # ⛔ A `harness` ANCHOR IS WRITTEN AS TWO ADJACENT LITERALS ON PURPOSE. A harness mutant's
    # anchor lives in THIS file, so a single literal would also match itself in this table: the
    # uniqueness check would see two hits and refuse to run. Do not "tidy" these into one string.
    #
    # ⛔ T62's TWO GUARDS ARE THE EVIDENCE LAYER ITSELF (#4110 round 6). Everything else in this
    # diff is mutation-attributed; these two were the exception — and they are the ones a reader
    # TRUSTS when quoting a count, so a silent regression puts the count back to being quoted
    # without its host and a host-coupled miss back to reading as a defect in the code.
    Mutation(
        "T62", "harness",
        'missed, platform.' + 'system().lower(),',
        'missed, "",',
        "the summary line loses its HOST again: `MUTATIONS=… CAUGHT=… MISSED=…` is quoted as a "
        "property of the CODE, and the same bytes then read 137/0 on Linux and 136/1 on macOS "
        "with nothing saying which box produced which",
    ),
    Mutation(
        "T62", "harness",
        '    if not mut.requires:' + '\n        return ""',
        '    return ""',
        "a host-coupled MISS stops naming the requirement the host lacked, so the miss reads as "
        "\"the code lost this behaviour\" — the misattribution T62 exists to stop",
    ),
    Mutation(
        "T63", "harness",
        '            stdin=subprocess.' + 'DEVNULL,',
        '            stdin=None,',
        "the mutant child inherits the CALLER's stdin again, so a mutant that reaches a READ "
        "(T61(5)'s pipe row, on the child's own fd 0) blocks forever on a tty: neither RED nor "
        "MISSED, and `--mutations` never returns — measured at the pre-fix head, 20s in "
        "`sys.stdin.read()` with no exit",
    ),
    Mutation(
        "T63", "harness",
        '            timeout=' + 'bound,',
        '            timeout=None,',
        "the wait loses its bound, so a mutant that never exits hangs the whole run instead of "
        "being REPORTED as a timeout — the failure the other half of this pair only bounds, not "
        "fixes",
    ),
    Mutation(
        "T63", "harness",
        '    return (not timed_out)' + ' and _mutation_verdict(returncode, body)',
        '    return _mutation_verdict(returncode, body)',
        "a timed-out run is scored on its partial output, so a hang whose truncated `PASS=0 "
        "FAIL=1` survived in the pipe reads as CAUGHT — a catch nobody observed",
    ),
    Mutation(
        "T58", "module",
        '        if len(hb.samples) < 2:',
        '        if not hb.samples:',
        "the single-sample ABSTENTION is deleted, so a one-reading query falls through to the "
        "pair comparison and raises IndexError on `samples[-2]` — the guard that turns one "
        "reading into `tool-age-single-sample` is gone rather than weakened (an EMPTY read never "
        "reaches this line: `not hb.samples` abstains above it), so this mutant reds by CRASH, not "
        "by the assertion T58(1) would name. What it PROVES is that the guard is load-bearing; "
        "the abstention's reason and rc are pinned by T58(1)/T60's rc-3 row against the INTACT "
        "code",
    ),
    Mutation(
        "T58", "module",
        '        if last.age_ms < prev.age_ms:',
        '        if last.age_ms > prev.age_ms:',
        "the asymmetry is INVERTED: a GROWING age reads as movement (alive) and a resetting "
        "age as a stable call, so #3987's real sequence reads `pending` and a hung call reads "
        "`running-quiet` — the false-alive direction",
    ),
    Mutation(
        "T58", "module",
        '        if _exceeds(last.age_ms, bound):',
        '        if False:',
        "a same-call age past the watchdog's backstop never reads `wedged` — the fail-OPEN "
        "direction: a genuinely hung tool call is unbounded again, which is the state the "
        "five-state ladder exists to name",
    ),
    Mutation(
        "T58", "module",
        '        if not hb.readable or not hb.samples:',
        '        if not hb.samples:',
        "an UNREADABLE source (nothing was read) is reported as a one-sample abstention — the "
        "`claims-unreadable` vs `no-claim-visible` collapse: `readable` is the load-bearing "
        "field, and a failed read must not wear the reason of a successful one",
    ),
    Mutation(
        "T59", "module",
        '    if ev.heartbeat is not None:\n        if axis_masking(ev, heartbeat=False):',
        '    if False:\n        if axis_masking(ev, heartbeat=False):',
        "the heartbeat axis is INERT — the #4106 input is accepted and silently ignored, so a "
        "two-sample reset or a hung call falls through to `no-holder-record` (the same class "
        "as a `--log` flag that does nothing)",
    ),
    Mutation(
        "T59", "module",
        '    return bool(heartbeat and ev.heartbeat is not None)',
        '    return False',
        "the LOG arm stops refusing a heartbeat, so `Evidence(log_read=…, heartbeat=…)` resolves "
        "to whichever arm runs first and DISCARDS the other axis — #1777 B7 rebuilt on a third "
        "axis, in the direction where the discarded reading is the only one about the child",
    ),
    Mutation(
        "T61", "module",
        '        if hb.ended:',
        '        if False:',
        "a FINISHED run's own end marker is ignored, so the stale tool age inside it decides — "
        "measured: a `{\"status\": \"done\", \"alive\": false}` dump reads `wedged` for a lane "
        "whose own bytes say it is over",
    ),
    Mutation(
        "T61", "module",
        '        if hb.age_ms is not None and _exceeds(hb.age_ms, HEARTBEAT_TIMEOUT_MS):',
        '        if False:',
        "the SOURCE-freshness gate is dropped, so a 29-day-old log of a long-gone child publishes "
        "`running-quiet` with rc 0 — a reading of something that stopped emitting, read as a state",
    ),
    Mutation(
        "T58", "module",
        '        if last.in_flight is False:',
        '        if False:',
        "the source's own in-flight count stops deciding, so a STALE `toolAgeMaxMs` (`tools=0`, the "
        "value the parent deliberately does not reset at `tool_end`) reads as an open call and "
        "convicts — the false-`wedged` class #4106 exists to remove",
    ),
    Mutation(
        "T61", "module",
        '        if got is not None and "[task-heartbeat]" in line and got.group(1) not in nonces:',
        '        if got is not None and got.group(1) not in nonces:',
        "the nonce HARVEST widens to every line, so a child that merely PRINTS a `nonce=` token in "
        "its own output reads as several dispatches and abstains a query whose answer was never in "
        "doubt (`heartbeat-ambiguous-nonce`)",
    ),
    Mutation(
        "T61", "module",
        '        if nonce and (got is None or got.group(1) != nonce):',
        '        if nonce and "[task-heartbeat]" in line and (got is None or got.group(1) != nonce):',
        "the nonce fence stops covering every line and covers only marker-shaped ones, so a forged "
        "`task_status` line in the run's appendable capture log flips `wedged` -> `running-quiet` "
        "THROUGH the fence (measured: `samples=18000000,18010000,3,4`, rc 0)",
    ),
    Mutation(
        "T61", "module",
        'r"^\\s*\\[task-heartbeat\\]\\s+session_end\\b"',
        'r"\\[task-heartbeat\\]\\s+session_end\\b"',
        "the end marker loses its LINE anchor, so any line that merely PRINTS the words — a child's "
        "own stdout in the capture log, this doc quoted — abstains the child's diagnosis",
    ),
    Mutation(
        "T61", "module",
        '        if source_age_ms is None:',
        '        if False:',
        "a PIPE stops requiring a stated age, so `cat old.log | liveness.py --heartbeat -` decides "
        "on an UNKNOWN source age — the freshness gate skipped exactly where it cannot be measured",
    ),
    Mutation(
        "T61", "module",
        '        if not hb.fenced_nonce and len(hb.nonces) > 1:',
        '        if False:',
        "the multi-dispatch fence is dropped: markers from SEVERAL nonces (what a forged line on "
        "the child's inherited fd 2 looks like) are read, and the last one decides — measured: one "
        "appended `nonce=FORGED … tool_age_max_ms=0` line flips `wedged` to `running-quiet`",
    ),
    Mutation(
        "T60", "module",
        '        if len(hb.samples) < 2:',
        '        if len(hb.samples) < 1:',
        "the single-sample ABSTENTION is deleted, so a ONE-reading query falls through to the "
        "pair comparison and raises IndexError on `samples[-2]` — the guard that turns one reading "
        "into `tool-age-single-sample` rc 3 is gone (an EMPTY read never reaches this line: "
        "`not hb.samples` abstains above it), so this mutant reds by CRASH, not by the assertion "
        "that T58(1) and T60's rc-3 row would name",
    ),
    Mutation(
        "T60", "module",
        'r"(?:tool_age_max_ms|tool_age_max|toolAgeMaxMs)[\\"\']?\\s*[=:]\\s*[\\"\']?(\\d{1,10})(?![0-9])"',
        'r"(?:tool_age_max_ms|tool_age_max|toolAgeMaxMs)[\\"\']?\\s*[=:]\\s*[\\"\']?(\\d{1,10})"',
        "the digit lookahead is dropped, so an over-long token is TRUNCATED to its first ten "
        "digits and becomes a real age — a shape-drifted line could then clear the 4h backstop "
        "in one step (`int()` accepts 40 digits happily)",
    ),
    Mutation(
        "T60", "module",
        '            tool_ages.append(age); i += 2; continue',
        '            tool_ages[:] = [age]; i += 2; continue',
        "`--tool-age-ms` keeps only the LAST sample instead of accumulating the pair, so the "
        "repeatable flag silently degrades every CLI query to the single-sample abstention — "
        "the axis becomes unusable while exiting 3 as if it had merely abstained",
    ),
    Mutation(
        "T52", "module",
        '                               % (_n(None if ev.cpu.delta_s is None else "%.2fs" % ev.cpu.delta_s),',
        '                               % ("%.2fs" % (ev.cpu.delta_s or 0.0),',
        "an unread delta renders as a MEASURED `+0.00s`, printing its own contradicting "
        "evidence beside a `running-quiet` state (the `bytes_delta=-990` class, and a "
        "violation of `_n()`'s \"unread is `?`, never `0`\" rule)",
    ),
    Mutation(
        "T32", "module",
        '    if kinds:\n        numbers = []',
        '    if False and kinds:\n        numbers = []',
        "the progress VETO is dropped, so a lane working through a long silent tool call "
        "reads `frozen` — the log-mtime-keyed behaviour the 2026-11-03 table measured",
    ),
    # ⛔ RESTORED FROM `main` (#3404). `08772f153` added this entry because "T38 was the ONE
    # test in the axis with no paired mutation, so nothing proved it could fail" — and the
    # branch's own `891f071f1` then dropped those three lines, replacing the slot with its
    # own T50 (`LOG_STATES`) mutation. At the pre-restore head `grep '"T38"'` was 0, so the
    # axis's own before/after table — the §13.1 measurement, the land-10762 false negative —
    # had no RED control while `--mutations` still printed a clean 105/105.
    Mutation(
        "T38", "module",
        'BOUND_FINISHED = frozenset({"finished"})',
        'BOUND_FINISHED = frozenset()',
        "an exited lane's `verdict=finished` reads `dead`, so the before/after table's "
        "FINISHED row convicts a lane that completed — the 2026-11-03 false negative "
        "(land-10762) that the whole §13.1 measurement exists to pin",
    ),
    Mutation(
        "T33", "module",
        '    if lr.alive is False:',
        '    if False and lr.alive is False:',
        "an EXITED process falls through to the freeze ladder, so a finished lane reads "
        "`frozen` and invites a re-dispatch that re-does finished work",
    ),
    Mutation(
        "T34", "module",
        '    if lr.age_ms < freeze_ms:',
        '    if lr.age_ms < 0:',
        "the freeze WINDOW is dropped, so any single flat reading convicts a live lane",
    ),
    Mutation(
        "T35", "module",
        '        return Verdict("unknown", "log-unreadable", detail=lr.detail or ("path=%s" % (lr.path or "?")))',
        '        return Verdict("dead", "log-unreadable", detail=lr.detail or ("path=%s" % (lr.path or "?")))',
        "an ABSENT log becomes a death witness — the `no-log-evidence` fail-open `lane-reap.sh` "
        "already refuses, reintroduced on the diagnostic",
    ),
    Mutation(
        "T36", "module",
        '    if ev.sid or ev.claim_read is not None or ev.candidates or ev.record is not None \\\n'
        '            or ev.jsonl_grew is not None or ev.jsonl_age_ms is not None \\\n'
        '            or ev.tool is not None or ev.jsonl_turn is not None \\\n'
        '            or ev.cpu is not None or ev.child is not None \\\n'
        '            or not ev.ps_ok or not ev.store_ok:\n',
        '    if False:\n',
        "the log axis accepts a query that ALSO carries session/claim evidence, so a log "
        "read can mask it (the #1777 B7 shape, reconstructed on the new axis)",
    ),
    Mutation(
        "T55", "module",
        '    if ev.sid or ev.claim_read is not None or ev.candidates or ev.record is not None \\\n'
        '            or ev.jsonl_grew is not None or ev.jsonl_age_ms is not None \\\n'
        '            or ev.tool is not None or ev.jsonl_turn is not None \\\n'
        '            or ev.cpu is not None or ev.child is not None \\\n'
        '            or not ev.ps_ok or not ev.store_ok:\n',
        '    if ev.sid or ev.claim_read is not None or ev.candidates or ev.record is not None \\\n'
        '            or ev.jsonl_grew is not None or ev.jsonl_age_ms is not None \\\n'
        '            or ev.tool is not None or ev.jsonl_turn is not None \\\n'
        '            or ev.cpu is not None or ev.child is not None:\n',
        "the masking refusal ignores the SESSION AXIS'S ABSTENTIONS, so a log read "
        "resolves over `unknown/ps-unreadable` — and a `frozen` log read then CONVICTS "
        "a lane on the evidence it discarded (the #1777 B7 shape on a new axis)",
    ),
    Mutation(
        "T37", "module",
        '            if verdict in BOUND_FINISHED:',
        '            if True:',
        "every bound verdict reads `finished`, so a lane the bound KILLED (stalled / "
        "exceeded-wallclock) is reported as having completed",
    ),
    Mutation(
        "T35", "module",
        '    if no_output or no_cpu:',
        '    if no_output and no_cpu:',
        "the abstention conjunct becomes `and`, so a flat log with an UNREADABLE CPU "
        "channel reads `frozen` — `frozen` on ONE signal, which is the log-mtime defect "
        "rebuilt inside its own fix",
    ),
    Mutation(
        "T36", "module",
        '    if ev.log_read is not None:\n        # \u26d4 THE REFUSAL',
        '    if True:\n        # \u26d4 THE REFUSAL',
        "the axis stops being INERT for session callers: every query enters the log "
        "branch, so a session verdict can be replaced by a log one (or by the refusal)",
    ),
    Mutation(
        "T37", "module",
        '                if rc not in BOUND_OK_RC:',
        '                if False:',
        "the rc conjunct is dropped, so `verdict=finished rc=7` — a CRASHED lane — reads "
        "`finished` and nobody re-dispatches the work it lost",
    ),
    Mutation(
        "T39", "module",
        '    return ((days * 24 + hh) * 3600 + mm * 60 + ss) * 100 + frac',
        '    return ((days * 24 + hh) * 3600 + mm * 60 + ss) * 100',
        "BSD/macOS fractional seconds are dropped, so a sub-second CPU delta reads as a "
        "smaller (or flat) number on the only platform where the fleet has lanes",
    ),
    Mutation(
        "T39", "module",
        '        if cpu.get(p) is None:\n',
        '        if False:\n',
        "an unparseable row inside the subtree is silently skipped, so the total "
        "undercounts and a busy tree reads flat -> `frozen`",
    ),
    Mutation(
        "T41", "module",
        '                return None  # "", "?", "2", "gone" \u2026 \u2014 NOT READ',
        '                return False',
        "the census seam decodes any unrecognised token as a POSITIVE False, i.e. it "
        "manufactures a death witness out of an unread field",
    ),
    Mutation(
        "T42", "module",
        '            lr.cpu_delta_cs = cpu1 - cpu0',
        '            lr.cpu_delta_cs = cpu0 - cpu1',
        "the sample delta is inverted, so every busy lane reads flat and freezes after the "
        "window (the sampled path had no test)",
    ),
    Mutation(
        "T35", "module",
        '    no_cpu = (lr.cpu_unreadable or lr.cpu_delta_cs is None or lr.cpu_delta_cs < 0)',
        '    no_cpu = (lr.cpu_unreadable or lr.cpu_delta_cs is None)',
        "a NEGATIVE CPU delta stops abstaining, so a broken reading reads as flat and "
        "freezes a lane that may be working (the rule `lane-reap.sh` states)",
    ),
    Mutation(
        "T37", "module",
        '        verdict = lr.verdict if lr.verdict in BOUND_VERDICTS else ""',
        '        verdict = lr.verdict',
        "the verdict function stops validating its input, so a direct caller can turn a "
        "future producer's token into `dead/bound-verdict:<it>`",
    ),
    Mutation(
        "T37", "module",
        '    head = line.split(" log=")[0]',
        '    head = line',
        "the rc= scan runs to the end of the line, so an `rc=` inside `log=` supplies the "
        "exit status",
    ),
    Mutation(
        "T41", "module",
        '                    if stat.S_ISREG(st.st_mode):',
        '                    if True:',
        "the census seam stops naming a non-regular path as its own FACT: it falls through to "
        "the read proof, so a directory is reported as a generic `unreadable:` "
        "(IsADirectoryError) instead of `not-a-regular-file:`. The state is the same, so this "
        "is pinned by the DETAIL — the doc distinguishes the two facts and a reader routes on "
        "the named reason",
    ),
    Mutation(
        "T40", "module",
        '        if not stat.S_ISREG(st.st_mode):',
        '        if False:',
        "a path that stats but is not a regular file stops naming itself as that fact and falls "
        "through to the read proof, so a directory is reported as `unreadable: "
        "(IsADirectoryError)` instead of `not-a-regular-file:` — and, on a platform where the "
        "open succeeds, a fifo/socket/device would be OPENED (a blocking read on every census "
        "row). Pinned by the named detail",
    ),
    Mutation(
        "T1", "lib",
        '    if [ "$diff" -le "$FENCE_TOLERANCE_SECONDS" ]; then',
        '    if [ "$diff" -ge 0 ]; then',
        "the fence is ignored, so any live pid reads as the holder — pid reuse is not defeated",
    ),
    Mutation(
        "T2", "module",
        'WITNESS_OBSERVED = frozenset({"absent", "zombie"})',
        'WITNESS_OBSERVED = frozenset({"absent", "zombie", "off-fence"})',
        "v4's rule: off-fence counts as a death witness, so a live lane reads dead (C1)",
    ),
    Mutation(
        "T3", "module",
        '    for pid in argv_pids or []:\n'
        '        pid = int(pid)\n'
        '        cands.append(Candidate(pid, probe_fn(pid, None, "argv"), "argv", None))\n'
        '    return cands',
        '    return cands',
        "no argv candidate source, so a stale record + untagged live writer reads dead (C2)",
    ),
    Mutation(
        "T4", "lib",
        '    case "$pid" in \'\'|*[!0-9]*) return 2 ;; esac\n'
        '    table="$(pid_ps_table)" || return 2',
        '    case "$pid" in \'\'|*[!0-9]*) return 2 ;; esac\n'
        '    table="$(pid_ps_table)" || return 1',
        "a failed read is conflated with absence, manufacturing dead out of a failed command (C3)",
    ),
    Mutation(
        "T5", "module",
        '    return bool(candidates) and all(c.observed in WITNESS_OBSERVED for c in candidates)',
        '    return all(c.observed in WITNESS_OBSERVED for c in candidates)',
        "the dead predicate becomes vacuously true for an empty candidate set (C4)",
    ),
    Mutation(
        "T6", "module",
        'WITNESS_OBSERVED = frozenset({"absent", "zombie"})',
        'WITNESS_OBSERVED = frozenset({"absent"})',
        "a zombie stops being a dead witness, so a dead lane reads unknown/wedged",
    ),
    Mutation(
        "T7", "module",
        '    holders = [c for c in cands if c.observed == HOLDER]',
        '    holders = [cands[0]] if cands and cands[0].observed == HOLDER else []',
        "one record (the first/newest) decides instead of the union — a ghost tag wins",
    ),
    Mutation(
        "T8", "module",
        '    if ev.jsonl_grew is True:',
        '    if ev.jsonl_grew is True and holders:',
        "growth without a fenced holder loses its liveness meaning and falls into the dead path (C6)",
    ),
    Mutation(
        "T9", "module",
        '    if tool.turn_active:\n'
        '        bound = tool_stall_ms(tool.hard_cap_ms)\n'
        '    else:\n'
        '        bound = min(tool_stall_ms(tool.hard_cap_ms), tool.heartbeat_timeout_ms)\n'
        '    return _exceeds(tool.tool_age_ms, bound)',
        '    bound = tool_stall_ms(tool.hard_cap_ms)\n'
        '    return _exceeds(tool.tool_age_ms, bound)',
        "the turn-inactive min(4h, 30min) branch is dropped — the fail-OPEN direction (C5)",
    ),
    Mutation(
        "T10", "module",
        '    return (now_s - ts) * 1000 <= veto_ms',
        '    return True',
        "the #947 veto is unbounded, so one record immunises a lane forever (C9)",
    ),
    Mutation(
        "T11", "module",
        '        if (not tool.tool_updates and cpu_attributable(tool)\n'
        '                and _exceeds(tool.tool_age_ms, STREAM_STALL_MS)):\n',
        '        if (not tool.tool_updates\n'
        '                and _exceeds(tool.tool_age_ms, STREAM_STALL_MS)):\n',
        "CPU-flatness of a non-attributable tool (nested `task`) arms the kill (C8)",
    ),
    Mutation(
        "T12", "module",
        '    if not ev.ps_ok:\n'
        '        return Verdict("unknown", "ps-unreadable")\n',
        '',
        "the ps-availability guard is removed, so a failed read falls into the dead path (C3)",
    ),
    Mutation(
        "T18", "module",
        'NON_TERMINAL_STOP_REASONS = frozenset({"toolUse"})',
        'NON_TERMINAL_STOP_REASONS = frozenset()',
        "`toolUse` with no parseable call goes terminal, so a mid-turn lane reads resting (fail-open)",
    ),
    Mutation(
        "T18", "module",
        'CALL_DISCARDING_STOP_REASONS = frozenset({"error", "aborted"})',
        'CALL_DISCARDING_STOP_REASONS = frozenset({"error", "aborted", "length"})',
        "the cycle-1 P0: `length`+calls is treated as discarding, so a still-running turn reads ended",
    ),
    Mutation(
        "T18", "module",
        '        if calls and stop not in CALL_DISCARDING_STOP_REASONS:',
        '        if calls and stop in NON_TERMINAL_STOP_REASONS:',
        "the pre-fix rule — only `toolUse` is open, so `length`+calls reads ended (P0)",
    ),
    Mutation(
        "T18", "module",
        'CALL_DISCARDING_STOP_REASONS = frozenset({"error", "aborted"})',
        'CALL_DISCARDING_STOP_REASONS = frozenset()',
        "`error`/`aborted` calls stop being discarded, so a discarded turn reads open (over-report)",
    ),
    Mutation(
        "T14", "module",
        '        if calls and stop not in CALL_DISCARDING_STOP_REASONS:\n'
        '            return Turn(True, "turn-open:pending-tool-call",\n'
        '                        "unanswered %s" % ", ".join(calls))\n',
        '        if calls and stop not in CALL_DISCARDING_STOP_REASONS:\n'
        '            return Turn(True, "turn-open:pending-tool-call", "")\n',
        "the verdict stops naming the open call, so the report no longer says why (#1254)",
    ),
    Mutation(
        "T19", "module",
        '    if (last_entry is not None and isinstance(last_entry, dict)\n'
        '            and last_entry.get("type") == "compaction"):\n'
        '        return turn_from_entry(last_entry)\n',
        '',
        "the compaction-tail abstention is dropped, so the turn before it decides (P1)",
    ),
    Mutation(
        "T19", "module",
        '    if isinstance(entry, dict) and entry.get("type") == "compaction":\n'
        '        return Turn(False, "tail-after-compaction",\n'
        '                    "a compaction entry is the last entry", abstain=True)\n',
        '',
        "turn_from_entry stops treating a compaction as no-boundary, so it reads as a decided turn",
    ),
    Mutation(
        "T17", "module",
        '    turn = ev.jsonl_turn\n'
        '    if turn is None:\n'
        '        return Verdict("unknown", "turn-state-unknown", holder_pid=holder.pid)\n',
        '    turn = ev.jsonl_turn or Turn(True, "turn-open:no-terminal-stop", "")\n'
        '    if turn is None:\n'
        '        return Verdict("unknown", "turn-state-unknown", holder_pid=holder.pid)\n',
        "an unclassifiable boundary is treated as an open turn — absence of evidence reads wedged (#1254)",
    ),
    Mutation(
        "T13", "module",
        '    if not turn.stalled:\n'
        '        return Verdict("running-quiet", turn.reason, holder_pid=holder.pid, detail=turn.detail)\n',
        '    if False:\n'
        '        return Verdict("running-quiet", turn.reason, holder_pid=holder.pid, detail=turn.detail)\n',
        "the turn-ended protection is dropped, so a merely-idle REPL reads wedged again (#1254)",
    ),
    Mutation(
        "T16", "module",
        '    holders = [c for c in cands if c.observed == HOLDER]',
        '    if ev.jsonl_turn is not None and ev.jsonl_turn.stalled:\n'
        '        return Verdict("unknown", "turn-open-hold")\n'
        '    holders = [c for c in cands if c.observed == HOLDER]',
        "the turn boundary gates identity, so a stalled lane with every incarnation gone stops being dead (#1254)",
    ),
    Mutation(
        "T15", "module",
        '        for raw in reversed(lines):',
        '        for raw in lines:',
        "the tail scan runs forward, so an ancient boundary decides instead of the last (#1254)",
    ),
    Mutation(
        "T20", "module",
        '        return Turn(False, "turn-unknown:%s" % stop, abstain=True)\n',
        '        return Turn(False, "turn-ended", "terminal stopReason=%s" % stop)\n',
        "the pre-fix fall-through returns: an unrecognized stop reason reads RESTING (fail-open, #1272)",
    ),
    Mutation(
        "T21", "module",
        '    if not isinstance(stamp, str) or not stamp:\n        return None\n',
        '    if not isinstance(stamp, str) or not stamp:\n        return 0\n',
        "an unreadable entry timestamp is read as 0, so the derived age becomes `now - 0` (~56 "
        "years) and EXCEEDS every backstop — the veto is EXPIRED on evidence the parser could not "
        "read, which is the FAIL-OPEN direction (#5389 a)",
    ),
    Mutation(
        "T22", "module",
        '    if progress == NO_PROGRESS:\n',
        '    if True:\n',
        "the pre-#5389 rule returns: silence ALONE expires the veto, so a tool still burning CPU "
        "is expired while progressing (tortoise #5387) — the false cut this mirrors (#5389 b)",
    ),
    Mutation(
        "T22", "module",
        '        if tool.tool_updates and _exceeds(tool.silence_age_ms, STREAM_STALL_MS):\n'
        '            return True\n',
        '        if tool.tool_updates:\n'
        '            return _exceeds(tool.silence_age_ms, STREAM_STALL_MS)\n',
        "the clause returns UNCONDITIONALLY, so a no-progress shape whose silence is still inside "
        "S never falls through to the age backstop and the veto is forever (T9; #5389 cycle-2 F1)",
    ),
    Mutation(
        "T21", "module",
        '    age = max(0, now_ms - started)\n',
        '    age = None\n',
        "the derived age is left UNMEASURABLE, and an unknown age never expires "
        "(`_exceeds(None, ...)` is False) — so the veto becomes PERMANENT and `idle` becomes "
        "unreachable (T9; #5389 review, cycles 1 and 3)",
    ),
    Mutation(
        "T21", "module",
        '        started = min(started, mtime_ms)\n',
        '        started = max(started, mtime_ms)\n',
        "a FUTURE-dated entry stamp is no longer bounded by the transcript's own mtime, so "
        "`now - started` clamps to 0 and STAYS 0 — the 4h age backstop is never reached and "
        "the veto is PERMANENT (T9; #5389 review F2)",
    ),
    Mutation(
        "T23", "module",
        '        tool = tool_from_jsonl(sfile, now, silence_age_ms=age)\n',
        '        tool = None\n',
        "the #5389 (a) wiring is removed: no store record carries the fields (0 of 1011), so the "
        "veto is dead again and a lane inside one long read reads `wedged`",
    ),
    Mutation(
        "T24", "module",
        '    if msg.get("stopReason") in CALL_FAILED_STOP_REASONS:\n        return None\n',
        '',
        "a `length`-truncated message's calls are treated as still in flight, so the veto "
        "manufactures a tool pi already FAILED and the lane stands quiet past S where the "
        "watchdog's zero-tool `stream-stall` cut (#5389 review P2)",
    ),
    Mutation(
        "T25", "module",
        '    if not cr.readable:',
        '    if False:',
        "a failed registry read is no longer distinguished from an empty one (B2/B3)",
    ),
    Mutation(
        "T26", "module",
        '    if not cr.claims:',
        '    if False and not cr.claims:',
        "an absence stops abstaining and falls through to another reason (the #1777 defect itself)",
    ),
    Mutation(
        "T27", "module",
        '        return Verdict("unknown", "claim-held",',
        '        return Verdict("unknown", "claim-held", holder_pid=held[0].owner_pid,',
        "an unprobeable claim asserts an incarnation by pid (a second identity rule, #1178)",
    ),
    Mutation(
        "T27", "module",
        '    if claim.age_s is not None:\n        parts.append("age_s=%d" % claim.age_s)\n',
        '',
        "the claim age is dropped from the detail, so a holder is no longer reported with its age",
    ),
    Mutation(
        "T28", "module",
        '        return Verdict("unknown", "claim-held",',
        '        return Verdict("running-quiet", "claim-held",',
        "a claim sheds its abstention and can be read as a green light by an exit-code consumer (B4)",
    ),
    Mutation(
        "T29", "module",
        '    if not holders:\n        if is_dead_evidence(cands):',
        '    if not holders:\n        if ev.claim_read is not None:\n            return claim_verdict(ev.claim_read)\n        if is_dead_evidence(cands):',
        "the claim block outranks session evidence and can mask a lane's death (B7)",
    ),
    Mutation(
        "T30", "module",
        '            if ev.claim_read is not None:\n                return claim_verdict(ev.claim_read)\n',
        '            return claim_verdict(ev.claim_read or ClaimRead())\n',
        "the None guard is gone, so every session abstention becomes a claim abstention",
    ),
    Mutation(
        "T43", "module",
        '    return tok if (tok.isascii() and tok.isdigit() and len(tok) <= 10) else "?"',
        '    return tok if (tok.isascii() and tok.isdigit() and len(tok) <= 10) else ""',
        "a `pid=` field that is PRESENT but unparseable (a FOREIGN / hand-edited verdict "
        "file, a restored state dir, or a future producer — NOT the shipped writer, which "
        "refuses a non-numeric `--pid`) is collapsed into \"no pid at all\", so the verdict "
        "is ADOPTED with the binding never checked — the binding table's DROP row published "
        "as its ADOPT row, one surface over from the census's column 11",
    ),
    Mutation(
        "T43", "module",
        '    if within is False:',
        '    if False:',
        "a verdict naming ANOTHER incarnation is adopted, so a previous dispatch's "
        "`finished` is published as this lane's — a false PASS over work nobody "
        "re-dispatches (the appended-log case)",
    ),
    Mutation(
        "T44", "module",
        '            lr.verdict_line_pid = parse_bound_pid(raw)',
        '            pass',
        "the verdict FILE is never bound, so a `$log.lanebound` left by an earlier "
        "dispatch is a false PASS and outranks the fresh bound log line",
    ),
    Mutation(
        "T44", "module",
        '        if why and lr.verdict_source == "verdict-file":',
        '        if False:',
        "a dropped file verdict BLOCKS the lane's own correctly-bound log line",
    ),
    Mutation(
        "T45", "module",
        '        if why:\n            lr.detail = " | ".join(x for x in (lr.detail, why) if x)',
        '        if why:\n            lr.detail = why',
        "the drop reason CLOBBERS acquisition's facts, publishing a different fact than "
        "the true one (`absent:<path>` lost)",
    ),
    Mutation(
        "T43", "module",
        '    return tok if (tok.isascii() and tok.isdigit() and len(tok) <= 10) else "?"',
        '    return tok',
        "the cap is gone, so an unusable pid token falls through to the FALLBACK guard: "
        "the drop reason becomes invalid-bound-verdict-pid instead of unbound-bound-verdict "
        "(and but for that guard, int() would raise out of gather_log_lane)",
    ),
    Mutation(
        "T49", "module",
        '            or not all(f.isascii() and f.isdigit() and len(f) <= 6 for f in fields)):',
        '            or not all(f.isdigit() and len(f) <= 6 for f in fields)):',
        "a non-ASCII digit passes .isdigit() and raises in int(), where _cpu_time_cs' "
        "contract is None on an unreadable read (the Mac `ps` path)",
    ),
    Mutation(
        "T46", "module",
        '            if lr.verdict:',
        '            if False:',
        "the census seam does not enforce the binding, so the fleet-wide surface stays "
        "fail-open on a previous dispatch's verdict",
    ),
    Mutation(
        "T47", "module",
        '                 and lr.transcript_grew is not True)',
        '                 and lr.transcript_grew is None)',
        "a NEGATIVE byte delta is read as a FLAT reading instead of a broken one, so a log "
        "that was just truncated or rotated freezes a lane that is working",
    ),
    Mutation(
        "T48", "module",
        '                    note = "bound-verdict-without-pid source=census"',
        '                    note = ""',
        "the census adopts an unbound 10-column row SILENTLY, so the fifth rule of the "
        "binding table is false on the fleet-wide surface",
    ),
    # ⛔ RESTORED FROM `main` (#3404), the sibling of round 5's T38. `main` proved BOTH census
    # pid-seam defects RED from one anchor; this branch's refactor moved `_pidtok` from
    # `… else "?"` to a wrapped `… else ""`, and only the PRESENT-BUT-UNUSABLE half was
    # re-homed (as T46's `_pidcol(10)` -> `_num(10)`). The DIGIT-CAP half was simply dropped,
    # so `--mutations` printed a clean 106/106 while nothing re-introduced it. Verified before
    # restoring: the anchor occurs exactly once (`liveness.py:3194`) and applying it reddens
    # T48 with the ValueError main's `why` describes.
    Mutation(
        "T48", "module",
        '                return (tok if tok.isascii() and tok.isdigit() and len(tok) <= 10\n'
        '                        else "")',
        '                return (tok if tok.isascii() and tok.isdigit()\n'
        '                        else "")',
        "the digit cap is gone, so an out-of-range row pid reaches int() BEFORE `_bind_verdict` "
        "decides and raises ValueError (the 4300-digit conversion limit), taking the whole "
        "census run down after printing only the rows before it",
    ),
    Mutation(
        "T43", "module",
        '    if not (line_pid.isascii() and line_pid.isdigit() and len(line_pid) <= 10):',
        '    if False:',
        "a caller that bypasses `parse_bound_pid` hands a non-numeric token to int(), so "
        "the drop becomes a ValueError out of `gather_log_lane`",
    ),
    # ── the 2026-11-04 review round: `rc=na` is not completion evidence ─────────────
    Mutation(
        "T37", "module",
        '                if rc == "na":',
        '                if False and rc == "na":',
        "the `rc=na` corroboration is dropped, so `watch` mode's unconditional token — the "
        "shape `spawn-gate.sh`'s `run_agent` writes for every lane via `lane-bound.sh "
        "watch` — is no longer required to be witnessed by the caller's rc line",
    ),
    Mutation(
        "T37", "module",
        '                    if runner_rc != "0":',
        '                    if False:',
        "the launcher's NON-ZERO rc is ignored, so a crashed / OOM-killed / "
        "externally-killed lane publishes `finished` — the false PASS over lost work the "
        "whole rc conjunct exists to remove",
    ),
    Mutation(
        "T37", "module",
        'globals()["_BOUND_LINE_RE"] = _re.compile(r"\\[lane-bound\\]\\s+VERDICT\\b")',
        'globals()["_BOUND_LINE_RE"] = _re.compile(r"\\[lane-bound\\]\\s+VERDICT\\b.*?\\bverdict=([a-z][a-z-]*)")',
        "the locator requires a MATCHABLE token again, so an UNMATCHABLE final marker "
        "(uppercase / absent / spaced token) is never found and the previous recognised "
        "verdict is silently promoted",
    ),
    Mutation(
        "T46", "module",
        '            verdict_pid = _pidcol(10)',
        '            verdict_pid = _num(10)',
        "a PRESENT-but-unusable col 11 collapses to \"absent\", so the census ADOPTS a "
        "previous dispatch's verdict that `gather_log_lane` drops",
    ),
    Mutation(
        "T50", "module",
        'LOG_STATES = ("working", "frozen", "finished", "no-verdict", "dead", "unknown")',
        'LOG_STATES = ("working", "frozen", "finished", "no-verdict", "dead", "unknown", "gone")',
        "the log-state vocabulary grows silently, breaking every consumer and the doc's "
        "disjointness claim while the whole suite stays green",
    ),
    # ── the ACQUISITION half: T51 fails if either of these is dropped ────────────────
    Mutation(
        "T51", "module",
        '    if lr.readable:\n        runner_pid, runner_rc = parse_runner_line(_log_tail(log_path))',
        '    if False:\n        runner_pid, runner_rc = parse_runner_line(_log_tail(log_path))',
        "gather_log_lane stops POPULATING the launcher witness, so every completed "
        "watch-mode lane loses its corroboration and reads `unknown` — the pure verdict "
        "matrix stays green because T37 stacks the field by hand",
    ),
    # ── the NO-BOUND-VERDICT population (`merge-one.sh`): T52 fails if either is dropped ──
    Mutation(
        "T52", "module",
        '        if runner_rc is not None:\n            return Verdict("no-verdict", "process-gone-no-verdict",',
        '        if False:\n            return Verdict("no-verdict", "process-gone-no-verdict",',
        "a lane with no bound verdict goes back to asserting it 'told us nothing' "
        "over a log whose launcher line said rc=0 — the merge-one.sh false negative",
    ),
    Mutation(
        "T52", "module",
        '    if lr.readable:\n        runner_pid, runner_rc = parse_runner_line(_log_tail(log_path))',
        '    if lr.rc == "na" and lr.readable:\n        runner_pid, runner_rc = parse_runner_line(_log_tail(log_path))',
        "the launcher witness is consulted ONLY for `rc=na` again, which discards it for "
        "every lane that has no bound line at all (`merge-one.sh`)",
    ),
    Mutation(
        "T51", "module",
        '            same_incarnation = ((runner_pid == lr.verdict_line_pid)',
        '            same_incarnation = (True or (runner_pid == lr.verdict_line_pid)',
        "the witness is not bound to an incarnation, so on an APPENDED log a previous "
        "dispatch's `[timeout] agent … rc=0` corroborates a crash into a completion",
    ),
    Mutation(
        "T51", "module",
        'globals()["_RUNNER_RC_TOKEN_RE"] = _re.compile(r"\\brc=(\\d{1,3})\\b")',
        'globals()["_RUNNER_RC_TOKEN_RE"] = _re.compile(r"\\brc=([^\\s]+)\\b")',
        "an UNREADABLE launcher status is accepted as a status again, so the acquisition "
        "path stops recording `runner-rc-unreadable` and the detail reverts to claiming "
        "the launcher line is ABSENT — a fact the log contradicts. (The state is guarded "
        "twice — the door normalises too — so the DETAIL is what discriminates here.)",
    ),
    # ── round 3: the unbounded bound-line token ───────────────────────────────────────
    # (the census `rc` column needs no mutation of its own: the allow-list lives at ONE
    # door — `log_lane_verdict` — and the `T37` "stops normalising `rc`" mutation below
    # is what discriminates it. A census-local copy was tried and reverted: it masked
    # its own mutation, since either copy alone produced the same observable state.)
    Mutation(
        "T37", "module",
        '        _BOUND_RC_RE = _re.compile(r"\\brc=([0-9]{1,10}|na)\\b")',
        '        _BOUND_RC_RE = _re.compile(r"\\brc=([0-9]+|na)\\b")',
        "an UNBOUNDED rc token matches a runaway value that then reads as a status and "
        "is interpolated whole into the reason",
    ),
    # ── round 4: the verdict door, and the silently-dropped census flags ─────────────
    Mutation(
        "T37", "module",
        '        elif (rc is not None and rc != "na"',
        '        elif False and (rc is not None and rc != "na"',
        "the verdict function stops normalising `rc`, so a DIRECT caller publishes "
        "`bound-finished-rc:0x0` — a negative fact from an unreadable status — that both "
        "shipped producers abstain on",
    ),
    Mutation(
        "T41", "module",
        '        if (log or pid is not None or vfile or transcript or start_seconds is not None\n'
        '                or as_json or not sample or window_ms_set):',
        '        if log or pid is not None:',
        "`--log-census` silently DROPS the per-lane flags again, so a `--verdict-file` that "
        "makes the single-lane arm say `finished` is ignored and the census publishes "
        "`no-verdict` for that lane with exit 0",
    ),
    Mutation(
        "T41", "module",
        '                or as_json or not sample or window_ms_set):',
        '                or as_json or not sample):',
        "`--log-census` accepts `--window-ms` again and interpolates it into every row's "
        "`detail`, so the census reports a window the caller's deltas were never measured "
        "over — a lying diagnostic, which is worse than a dropped flag",
    ),
    # ── round 5: the launcher status at the door, and a negative log age ───────────
    Mutation(
        "T41", "module",
        '                         cpu_unreadable=(cpu_delta is None or cpu_delta < 0),',
        '                         cpu_unreadable=(cpu_delta is None),',
        "a NEGATIVE cpu delta is reported as a FINE channel (`cpu_unreadable=0`) beside the "
        "value the verdict refuses to trust, so the detail and the abstention contradict "
        "each other on one line",
    ),
    Mutation(
        "T37", "module",
        '                if runner_rc is not None and runner_rc != "0":',
        '                if False and runner_rc is not None and runner_rc != "0":',
        "a CLEAN bound `rc=` stops consulting the launcher, so a bound line claiming `rc=0` "
        "publishes `finished` while the CALLER's own line says the child exited non-zero — "
        "the two disagree and completion is not established",
    ),
    Mutation(
        "T37", "module",
        '        if (runner_rc is not None',
        '        if False and (runner_rc is not None',
        "the verdict function stops normalising the LAUNCHER status, so a DIRECT caller's "
        "unreadable token becomes the positive claim \"the child did NOT complete\"",
    ),
    Mutation(
        "T47", "module",
        '    if lr.age_ms is None or lr.age_ms < 0:',
        '    if lr.age_ms is None:',
        "a NEGATIVE log age reads as \"less than the freeze window\" again, so a broken "
        "reading publishes `working/within-window` and the freeze check can never fire",
    ),
    # ── round 7: present-but-unreadable vs absent, and an implausible number ─────────
    Mutation(
        "T37", "module",
        '    return (verdict, "?" if _bound_rc_present_re().search(head) else None)',
        '    return (verdict, None)',
        "a PRESENT-but-unreadable `rc=` collapses into ABSENT again, so the detail claims "
        "\"no rc= on the line\" over a line that carried one — a fact the log contradicts",
    ),
    Mutation(
        "T41", "module",
        '                if not (body.isascii() and body.isdigit() and len(body) <= maxdigits):',
        '                if not (body.isascii() and body.isdigit()):',
        "an IMPLAUSIBLE census number (40 digits) is accepted as a reading again, so a "
        "runaway `size_delta`/`age_ms` becomes a state and is interpolated whole",
    ),
    # ── round 8: the launcher LOCATOR, and an unbounded digit run reaching int() ──────
    Mutation(
        "T51", "module",
        'globals()["_RUNNER_MARKER_RE"] = _re.compile(r"\\[timeout\\]\\s+agent\\b")',
        'globals()["_RUNNER_MARKER_RE"] = _re.compile(r"\\[timeout\\]\\s+agent\\s+pid=(\\d{1,10})\\b")',
        "the LOCATOR carries the pid allow-list again, so a launcher line with an unusable "
        "pid never matches and the verdict asserts \"no corroborating reading\" over a log "
        "that has one",
    ),
    Mutation(
        "T51", "module",
        '        elif runner_pid and runner_rc is None:',
        '        elif False:',
        "the \"present but unreadable\" runner fact is dropped, so the detail reverts to "
        "claiming no launcher line exists",
    ),
    Mutation(
        "T39", "module",
        '        if not (d.isascii() and d.isdigit() and len(d) <= 6):',
        '        if not (d.isascii() and d.isdigit()):',
        "the DAYS field is unbounded again, so a long digit run raises where the contract "
        "is `None`",
    ),
    Mutation(
        "T39", "module",
        '    return (int(out) if (out.isascii() and out.isdigit() and len(out) <= 10) else None)',
        '    return (int(out) if (out.isascii() and out.isdigit()) else None)',
        "`_parent_of`'s digit bound is dropped again, so an unreadable ppid row raises "
        "ValueError on the BINDING path, where the contract is `None`",
    ),
    Mutation(
        "T43", "module",
        'globals()["_BOUND_PID_RE"] = _re.compile(r"\\bpid=(\\S*)")',
        'globals()["_BOUND_PID_RE"] = _re.compile(r"\\bpid=([0-9]+)\\b")',
        "the bound-line PID LOCATOR carries the allow-list again, so an unusable `pid=` "
        "reads as ABSENT and is ADOPTED — a previous dispatch's `finished` published as "
        "this lane's terminal state",
    ),
    Mutation(
        "T52", "module",
        '            # queried lane — over-refusal is the safe direction here.\n            lr.verdict, lr.rc, lr.verdict_line_pid = "", None, ""',
        '            # queried lane — over-refusal is the safe direction here.\n            lr.verdict, lr.rc = "", None',
        "a DROPPED bound verdict keeps its incarnation, so the launcher block binds the "
        "refused dispatch's own `rc=0` to the queried lane and publishes 'the launcher "
        "reported rc=0' for a lane that said nothing (the stale-pair regression the "
        "widened gate introduced)",
    ),
    Mutation(
        "T52", "module",
        '                                if lr.verdict_line_pid else (runner_pid == str(pid)))',
        '                                if lr.verdict_line_pid else True)',
        "with NO bound line the launcher witness is adopted unconditionally, so ANY "
        "appended `[timeout] agent … rc=0` from an earlier dispatch corroborates this lane",
    ),
    Mutation(
        "T53", "module",
        '        if cpu.get(p) is None:\n            return None',
        '        if cpu.get(p) is None:\n            continue',
        "an unread member is SKIPPED instead of abstaining, so the subtree total shrinks "
        "and a busy tree reads flat -> `frozen` (the invariant `_sum_subtree` states and "
        "the `ps` path honours; `_proc_cpu_cs` used to violate it)",
    ),
    Mutation(
        "T54", "module",
        '            raise _ProcUnreadable("unreadable %s/%s/stat" % (root, name))',
        '            continue',
        "an UNREADABLE `/proc` member is dropped from the population instead of "
        "abstaining, so the subtree total shrinks and a busy tree reads flat -> `frozen`",
    ),
    Mutation(
        "T54", "module",
        '            raise _ProcUnreadable("truncated %s/%s/stat" % (root, name))',
        '            out[int(name)] = (0, None)\n            continue',
        "a TRUNCATED stat row is stored with ppid rewritten to 0 — detaching the pid and "
        "its whole subtree from the walk, with its cpu=None unreachable — the residual "
        "shrink that survived the first fix",
    ),
    Mutation(
        "T54", "module",
        '    except _ProcUnreadable:\n        return None',
        '    except _ProcUnreadable:\n        proc = None',
        "an unreadable `/proc` member FALLS BACK to the coarser `ps` instead of abstaining, "
        "which reads the same blind spot at whole-second resolution and returns a number",
        # This is the mutant the #4109 reading names as "T54 (/proc fallback)", and it is the
        # one that reads MISSED on a macOS box: t54() detects the fallback by asserting it yields
        # NO answer for pid 1 (`…/liveness.test.py`, "(c) … AND IT ABSTAINS EVEN FOR A PID THE
        # COARSER `ps` WOULD HAPPILY ANSWER", where a fallback that the host's `ps` cannot answer
        # returns None either way and the mutation goes GREEN). Declared, not silently absorbed.
        requires="a `ps` that answers for pid 1 in the Linux column/time shape the coarse reader "
                 "parses (measured CAUGHT on Linux under both python3.12.3 and python3.9.25)",
    ),
    Mutation(
        "T54", "module",
        '            raise _ProcUnreadable("unparseable %s/%s/stat" % (root, name))',
        '            continue',
        "a PAREN-LESS stat row is dropped from the population instead of abstaining — the "
        "third failure branch, which had no fixture case and no mutation",
    ),
    Mutation(
        "T54", "module",
        '        if not (name.isascii() and name.isdigit() and len(name) <= 10):',
        '        if not name.isdigit():',
        "`str.isdigit()` admits non-ASCII digits that `int()` rejects, so a non-ASCII name "
        "raises ValueError straight out of the reader (#3449's class)",
    ),
    Mutation(
        "T54", "module",
        '        except ProcessLookupError:',
        '        except ZeroDivisionError:',
        "an ESRCH from the READ is not caught, so it falls into the generic OSError clause "
        "and abstains the whole reading instead of treating the pid as gone (one unrelated "
        "process exiting blanks the lane's CPU signal)",
    ),
    Mutation(
        "T54", "module",
        '        if not (name.isascii() and name.isdigit() and len(name) <= 10):',
        '        if not (name.isascii() and len(name) <= 10):',
        "the `isdigit()` conjunct is dropped, so `net`/`self`/`dma` reach `open(root/net/stat)` "
        "-> ENOTDIR -> the WHOLE reading abstains on every real `/proc`",
    ),
    Mutation(
        "T54", "module",
        '        except (IndexError, ValueError):\n            # ⛔ THE SAME RULE ONE BRANCH DOWN',
        '        except IndexError:\n            # ⛔ THE SAME RULE ONE BRANCH DOWN',
        "a FULL-LENGTH row whose `ppid` token is non-numeric raises ValueError straight out "
        "of `_proc_cpu_cs` (the parse arm), escaping `subtree_cpu_cs`, whose contract is "
        "`None` or `_ProcUnreadable` — the `)` arm is caught either way, so only that shape "
        "distinguishes the two",
    ),
    Mutation(
        "T51", "module",
        '        if _RUNNER_PID_TOKEN_RE.search(cand) is None:',
        '        if False:',
        "a marker line with NO `pid=` token is taken as the launcher report again: it asserts "
        "a pid token existed AND shadows an earlier readable witness, downgrading a "
        "corroborated `finished` to `unknown`",
    ),
    Mutation(
        "T56", "module",
        '        eff_tol_cs = max(1, (int(cpu_tol_cs) * int(lr.window_ms)) // LOG_WINDOW_MS)',
        '        eff_tol_cs = cpu_tol_cs',
        "the tolerance goes back to a FIXED delta, so a lane WORKING at a short "
        "`--window-ms` reads `frozen` again (measured: cpu+9cs at `--window-ms 50`, "
        "cpu+4cs at 2000) — a false FROZEN on the state this axis exists to get right",
    ),
    Mutation(
        "T40", "module",
        '            try:\n                with open(log_path, "rb"):\n                    pass\n            except OSError as exc:',
        '            try:\n                pass\n            except OSError as exc:',
        "the READ PROOF is dropped, so `readable` is decided by `S_ISREG` alone again: a mode-000 "
        "regular file passes, its byte channel is never read, and `size_delta = st_size - st_size "
        "= 0` is published as a positively FLAT reading — a LIVE lane reads `frozen/no-progress`",
    ),
    Mutation(
        "T41", "module",
        '                        try:\n                            with open(path, "rb"):\n                                pass',
        '                        try:\n                            pass',
        "the CENSUS read proof is dropped, so a mode-000 row publishes `frozen/no-progress "
        "bytes_delta=0` from a byte channel it never read — measured on the census seam, the "
        "surface §13.5 names as the fleet reader's home (T41 row 77 pins it)",
    ),
    Mutation(
        "T40", "module",
        '            lr.readable = False\n            lr.detail = "unreadable-on-second-read:%s" % log_path',
        '            lr.size_delta = 0',
        "a log that vanishes between the two samples is published as a fabricated FLAT "
        "`size_delta=0` instead of abstaining — the same `unread is not zero` rule as the "
        "mode-000 case, one door down (T40's vanish case pins it)",
    ),
    Mutation(
        "T57", "module",
        'or ev.candidates or ev.record is not None',
        'or ev.record is not None',
        "ONE conjunct of the masking refusal is dropped — invisible before T57 because the "
        "guard was pinned only in aggregate (#1777 B7 rebuilt: a `frozen` log read then "
        "convicts a lane whose claim/candidate evidence the query carried)",
    ),
    Mutation(
        "T60", "module",
        '              else HeartbeatRead(readable=True, source="flag", age_ms=source_age_ms,',
        '              else HeartbeatRead(readable=True, source="flag",',
        "the caller's stated source age is DROPPED on the `--tool-age-ms` door, so a freshness "
        "gate that was asked for is never armed: readings the caller just said came from a "
        "29-day-old copy publish `running-quiet` rc 0 instead of the `heartbeat-stale` "
        "abstention — the flag becomes an inert advertisement, which is exactly what `--nonce` is "
        "refused for",
    ),
    Mutation(
        "T60", "module",
        '    if source_age_ms is not None and heartbeat_path is None and not tool_ages:',
        '    if False:',
        "`--source-age-ms` on a `--sid` query is accepted and silently discarded rather than "
        "refused, so the one query that can never honour the age reports success — a caller is "
        "told their provenance was used when the session ladder never read it",
    ),
]


def run_tests(only=None):
    passed = 0
    failed = 0
    for name, fn in TESTS:
        if only and name.split()[0] != only:
            continue
        try:
            fn()
        except Exception as exc:  # noqa: BLE001 - a test runner reports everything
            failed += 1
            print("  FAIL %s" % name)
            print("       %s: %s" % (exc.__class__.__name__, exc))
        else:
            passed += 1
            print("  ok   %s" % name)
    print("PASS=%d FAIL=%d" % (passed, failed))
    return failed == 0 and passed > 0


def _mutated_env(mut):
    tmp = tempfile.mkdtemp(prefix="liv-mutant-")
    if mut.target == "harness":
        # ⛔ THE HARNESS IS CODE TOO (#4110 round 5). A mutant that reverts a guard living in THIS
        # file cannot be expressed against the module, so the copy is of the suite itself. The
        # copy's own `HERE`/`MODULE_PATH` point at the temp dir, so both are handed in explicitly:
        # `LIVENESS_MODULE` is read first by `_load_module`, and `PI_PID_IDENTITY_LIB` is
        # `setdefault`ed below — an explicit value wins over the copy's derived path.
        with open(os.path.abspath(__file__), "r", encoding="utf-8") as fh:
            src = fh.read()
        if src.count(mut.old) != 1:
            raise SystemExit("mutation anchor not unique in %s (%d hits):\n%s"
                             % (os.path.abspath(__file__), src.count(mut.old), mut.old))
        out = os.path.join(tmp, "liveness.test.py")
        with open(out, "w", encoding="utf-8") as fh:
            fh.write(src.replace(mut.old, mut.new, 1))
        env = {"LIVENESS_MODULE": MODULE_PATH, "PI_PID_IDENTITY_LIB": LIB_PATH,
               "LIVENESS_ONLY": mut.test_name}
        return tmp, out, env
    if mut.target == "lib":
        with open(LIB_PATH, "r", encoding="utf-8") as fh:
            src = fh.read()
        if src.count(mut.old) != 1:
            raise SystemExit("mutation anchor not unique in %s (%d hits):\n%s"
                             % (LIB_PATH, src.count(mut.old), mut.old))
        os.makedirs(os.path.join(tmp, "lib"))
        out = os.path.join(tmp, "lib", "pid-identity.sh")
        with open(out, "w", encoding="utf-8") as fh:
            fh.write(src.replace(mut.old, mut.new, 1))
        env = {"LIVENESS_MODULE": MODULE_PATH, "PI_PID_IDENTITY_LIB": out,
               "LIVENESS_ONLY": mut.test_name}
    else:
        with open(MODULE_PATH, "r", encoding="utf-8") as fh:
            src = fh.read()
        if src.count(mut.old) != 1:
            raise SystemExit("mutation anchor not unique in %s (%d hits):\n%s"
                             % (MODULE_PATH, src.count(mut.old), mut.old))
        out = os.path.join(tmp, "liveness.py")
        with open(out, "w", encoding="utf-8") as fh:
            fh.write(src.replace(mut.old, mut.new, 1))
        env = {"LIVENESS_MODULE": out, "PI_PID_IDENTITY_LIB": LIB_PATH,
               "LIVENESS_ONLY": mut.test_name}
    return tmp, out, env


# ⛔ ONE MUTANT'S RUN IS BOUNDED, because a mutant can reach a READ (#4110 round 5). T61(5)
# calls `gather_heartbeat("-")` on the REAL stdin — that is how the row proves the refusal happens
# BEFORE the read — so its paired mutant (the source-age gate deleted) reaches `sys.stdin.read()`.
# A child spawned without `stdin=` inherits the CALLER's stdin, so from a tty or a live pipe that
# read never returns: the mutant is neither RED nor MISSED, `--mutations` never finishes, and the
# one command this header and docs §8 both print could not produce its own evidence locally. CI
# passed only because the runner hands the step a non-tty stdin, which reads EOF. DEVNULL makes
# the read an EOF for every future mutant; the timeout turns "hang" into a REPORTED outcome (PIT
# scores a timeout, it does not wait for one) instead of a silent wait.
MUTATION_TIMEOUT_S = 60


def _run_mutant(env, argv=None, timeout=None):
    """Run ONE mutant's paired test; return ``(returncode, body, timed_out)``.

    ``returncode`` is ``None`` when the wait was CUT OFF — a timed-out run has no exit status, and
    it must not be read as one (see :func:`_mutation_caught`).
    """
    argv = [sys.executable, os.path.abspath(__file__)] if argv is None else list(argv)
    bound = MUTATION_TIMEOUT_S if timeout is None else timeout
    try:
        proc = subprocess.run(
            argv,
            env=dict(os.environ, **env),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            timeout=bound,
        )
    except subprocess.TimeoutExpired as exc:
        return None, (exc.stdout or b"").decode("utf-8", "replace"), True
    return proc.returncode, proc.stdout.decode("utf-8", "replace"), False


def _mutation_caught(returncode, body: str, timed_out) -> bool:
    """Is this mutant CAUGHT? Only a COMPLETED run can be — a hang is not a catch."""
    return (not timed_out) and _mutation_verdict(returncode, body)


def _mutation_verdict(returncode: int, body: str) -> bool:
    """Is this mutation CAUGHT? Only if the paired test RAN and FAILED.

    ⛔ `returncode != 0` is NOT the test: ``run_tests`` also exits 1 when the
    filter matched nothing at all (``PASS=0 FAIL=0``), so a renamed test id — or a
    typo in the map — would report every mutation CAUGHT while verifying nothing.
    The runner publishes its own summary line, so the summary is the verdict.
    """
    if returncode == 0:
        return False
    for line in body.splitlines():
        m = re.match(r"\s*PASS=(\d+) FAIL=(\d+)\s*$", line)
        if m:
            return int(m.group(2)) > 0
    return False


def mutation_summary(total, caught, missed):
    """The ONE line a reader quotes, so it names the BOX it was measured on.

    ⛔ A COUNT WITHOUT ITS HOST IS NOT REPRODUCIBLE. Measured 2026-11-17 (#4110 round 4): the
    same source bytes reported `MUTATIONS=132 CAUGHT=132 MISSED=0` on Linux and
    `MUTATIONS=132 CAUGHT=131 MISSED=1` on macOS, and neither line named its host, so the two
    readings looked like a contradiction about the code. The suffix is DERIVED from the running
    interpreter and platform, never written by hand (`platform.system()`, `sys.version_info`).
    """
    return ("MUTATIONS=%d CAUGHT=%d MISSED=%d (%s/python%d.%d.%d)"
            % (total, caught, missed, platform.system().lower(),
               sys.version_info[0], sys.version_info[1], sys.version_info[2]))


def _miss_note(mut):
    """The disclosure a HOST-COUPLED mutant prints when it misses; empty otherwise.

    A MISSED line with no note reads as "the code lost this behaviour". For a coupled mutant it
    is not: the fixture cannot distinguish the mutant on this host, so the count travels with
    the host that produced it. T62 holds this to the suite.
    """
    if not mut.requires:
        return ""
    return ("      \u26a0\ufe0f  host-coupled mutant: it REQUIRES %s.\n"
            "          Missing it here is a fact about THIS HOST, not about the code — quote\n"
            "          the count together with the host that produced it.\n" % mut.requires)


def run_mutations():
    print("── MUTATION EVIDENCE — each mutation must make its paired test RED ──")
    print("   (the mutated file is written to a temp dir; the real source is never touched)\n")
    bad = 0
    for mut in MUTATIONS:
        tmp, out, env = _mutated_env(mut)
        try:
            rc, body, timed_out = _run_mutant(
                env, argv=[sys.executable, out if mut.target == "harness"
                           else os.path.abspath(__file__)])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        red = _mutation_caught(rc, body, timed_out)
        print("── %s mutation → %s ───────────────────────────────────────" % (mut.test_name, mut.why))
        for line in body.splitlines():
            print("   | %s" % line)
        if red:
            print("   ✅ RED (the paired test caught the defect, rc=%d)\n" % rc)
        else:
            bad += 1
            if timed_out:
                print("   ⚠️  TIMED OUT after %ds — the paired test never finished, so this "
                      "mutant caught NOTHING (a hang is not a catch)\n" % MUTATION_TIMEOUT_S)
            elif "PASS=0" in body and "FAIL=0" in body:
                print("   ❌ NOT RUN — no test matched `%s`; this mutation verified NOTHING\n"
                      % mut.test_name)
            else:
                print("   ❌ NOT RED — the paired test did NOT catch its own defect\n")
                note = _miss_note(mut)
                if note:
                    print(note)
    print(mutation_summary(len(MUTATIONS), len(MUTATIONS) - bad, bad))
    return bad == 0


def check_header_counts() -> int:
    """Hold EVERY count this file states to the measurement.

    ⛔ A COUNT IN A VERIFICATION ARTIFACT IS A CLAIM, and this header has been stale
    before: the first version of this gate read only the two command examples below,
    while its own docstring claimed it checked "these two numbers" in the opening
    sentence — so editing the sentence alone left the suite GREEN and the gate
    announcing a match it had never tested (measured: exit 0 with a wrong first
    sentence). Every occurrence is checked now, and the prose uses digits so the
    words-form cannot drift out of reach.

    Provenance, verified per commit rather than asserted (the first version of this
    docstring got it wrong and a reviewer falsified it): `main`'s baseline was 51/72
    (`origin/main:tools/fleet/liveness.test.py:20-21`), `dceeb68e8` moved the header
    53/93 -> 54/96, `aa424dafc` reached 99 -> 100, and the rescue commits after the
    #3404 rebase brought it here.
    """
    import re as _re
    with open(__file__, encoding="utf-8") as fh:
        src = fh.read()
    m_p = _re.search(r"^(\d+) tests with (\d+) paired mutations", src, _re.M)
    m_t = _re.search(r"# the (\d+) tests, green", src)
    m_m = _re.search(r"each mutation, RED \((\d+)\)", src)
    # (label, stated, measured) — one row per OCCURRENCE, so no copy can be skipped.
    rows = [
        ("opening sentence, tests", int(m_p.group(1)) if m_p else None, len(TESTS)),
        ("opening sentence, mutations", int(m_p.group(2)) if m_p else None, len(MUTATIONS)),
        (":run example, tests", int(m_t.group(1)) if m_t else None, len(TESTS)),
        (":run example, mutations", int(m_m.group(1)) if m_m else None, len(MUTATIONS)),
    ]
    bad = 0
    for label, stated, measured in rows:
        if stated != measured:
            print("   ❌ HEADER STALE — %s says %r, the suite holds %d"
                  % (label, stated, measured))
            bad += 1
    if not bad:
        print("   ok   every stated count matches the suite (%d tests, %d mutations)"
              % (len(TESTS), len(MUTATIONS)))
    return bad


def main(argv):
    if "--mutations" in argv:
        return 0 if run_mutations() else 1
    print("── #1178 liveness acceptance suite (%d tests) ──" % len(TESTS))
    ok = run_tests(os.environ.get("LIVENESS_ONLY"))
    # ⛔ run LAST so the counts above are the real ones, and only in the full-suite path:
    # the mutation harness runs one test in a subprocess and must not pay for this.
    if os.environ.get("LIVENESS_ONLY") is None:
        ok = (check_header_counts() == 0) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
