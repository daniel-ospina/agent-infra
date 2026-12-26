#!/usr/bin/env python3
"""turn-end.py — act on a lane that has FINISHED A TURN, instead of waiting for
a human to notice.

WHAT IT DOES
    For every lane whose verdict is `WIP-IDLE` (the lane stopped mid-work: work in
    flight, nothing running) and whose session file has NOT grown since we last
    spoke to it, send one nudge telling it to continue.

    Nothing else. It does NOT touch `DONE-IDLE` (a lane that finished: choosing the
    next issue needs the lane->label->rank judgement the orchestrator holds, and
    auto-nudging there manufactures work), `WEDGED` (recovering a wedged lane is a
    diagnosis, not a message), `WAITING-CHILD` (its child is still writing) or
    `LONG-TOOL` (a declared budget is still running).

WHY THE `WIP-IDLE`-ONLY SCOPE
    The owner's own words were "mid WIP and have no question => nudge to continue".
    "Mid WIP" is exactly what `WIP-IDLE` names, and it is the one verdict where the
    next action is unambiguous: the lane has work in flight, so `continue` is right
    whoever is right about anything else. Every other verdict needs a judgement
    this script cannot make from a session file.

THE MEMORY IS A FILE SIZE, NOT A DATABASE
    The dedup key is the session file's byte length, recorded in a small marker
    file per lane. A lane that has taken a turn has a BIGGER file; a lane sitting
    still has the same number. So the marker goes stale on its own the moment the
    lane does anything, with no TTL to tune and no state to migrate. This is the
    same trick as the question gate's label: the cheapest durable fact that already
    exists is the state.

    A lane that is nudged and answers "I am blocked" grows its file, so it becomes
    eligible again after the next quiet period. That is intended: a lane that keeps
    stopping mid-work is a lane the orchestrator should keep prodding. The blast
    radius is bounded instead by MAX_PER_TICK and by LANE-NUDGE-OFF.

WHY IT SKIPS A LANE HOLDING A QUESTION
    A lane that has already posted a question carries a `RESEARCH:` declaration in
    its transcript. Detecting that is MECHANICAL — it reads a declared field, it
    does not judge prose — so it is text matching, not a "does this feel readable"
    classifier. When it fires, the scan in ask-owner.py owns that lane and this
    script stays quiet, which is the owner's stated rule.

    NOTE the tension, deliberately recorded: the beta plan's §5 says a question
    never stalls the lane, so a lane holding a question SHOULD arguably be nudged
    to carry on with the unblocked part. This script honours the owner's literal
    instruction instead (skip), because a skipped nudge is the safe direction — the
    lane waits for the owner exactly as it does today, and the question is queued
    where the owner will see it. Flip SKIP_IF_QUESTION to change that.

    ⛔ AND THE `question-bounced` LABEL COUNTS ONLY WHILE IT IS CURRENT
    (agent-infra#2844). The rule above is "do not nudge a lane that HOLDS a
    question"; keying it on the label's PRESENCE makes it fire on a lane that holds
    NONE. `question-bounced` is a projection — it records that a bounce happened,
    not that the question is still pending — and nothing re-validates it. Measured
    2026-10-29: of the 26 open issues carrying it, 22 had thread activity NEWER than
    the label's own `labeled` event. So each such issue's own timeline is consulted
    through `_bounce_state.py` (the ONE definition, shared with `turn-classify.py`
    and `undelivered-answers.py`), and a bounce the thread has overtaken does not
    suppress this lane's nudge. This STRENGTHENS the owner's rule rather than
    reversing it: the skip is for a lane holding a question, and a stale label is
    evidence of no question at all. `owner-decision` is NOT checked — that is the
    queue's live membership, which the thread moving on does not contradict (the
    same split `turn-classify.py` records).

    The cost is ONE timeline read per `question-bounced` issue, so it is bounded
    twice (count AND wall clock, see MAX_BOUNCE_READS / BOUNCE_BUDGET_S) and
    fails CLOSED: an issue past either bound, or a timeline that could not be read,
    keeps the label's authority — the lane is not nudged, exactly as before.

USAGE
    python3 turn-end.py [--dry-run] [--limit-seconds 30] [--check-human-gates]

EXIT
    0 always when it ran; 1 for a usage/lock problem, or for `--check-human-gates`
    when an OPEN human-gate brief tied to a local T3 thread is unpinned/unconfirmed. `PANE_ONLY` and
    `SUBMIT_FAILED` claim the current `(sid, size)` with `delivered=False` and
    `send_verdict` so a payload already on the pane/composer is never re-sent;
    `UNVERIFIED`, `NO-VERDICT`, and unlanded `NO-USABLE-CHECKER` record
    `last_attempt`/`delivered=False`/`send_verdict` without claiming `(sid, size)`
    or overwriting `turn-classify.py`'s shared `verdict`/`last` keys so the next
    tick retries after `MIN_GAP_S`.
"""

from __future__ import annotations

import argparse


import hashlib
import json
import os
import re
import subprocess
import sys
import time
# ⛔ THE LAYER MUST NOT SLEEP INSIDE THIS PROCESS (#1988). This script is run by the heartbeat under
# `run_bounded`, so it has a subprocess bound of its own (90 s) while the layer's first documented
# backoff is 60 s: an in-call wait would outlive the caller and the box would report an unreadable
# surface instead of the RATE-LIMITED verdict it can prove. NO_WAIT makes the layer record the limit
# and return at once, so this process's own deferral takes over. Applies to CHILDREN only.
os.environ.setdefault("GH_LIMIT_NO_WAIT", "1")

HOME = os.path.expanduser("~")
STATE = f"{HOME}/.pi/agent/state"
SCRIPTS = f"{HOME}/.pi/agent/scripts"

# ── THE TRIAGE ROUTER (agent-infra#4046) ──────────────────────────────────────────────────────
# This box's only other question guard, above, keys on the ISSUE LABEL — so a lane that asked the
# owner in its PANE and never posted the labelled comment is invisible to it, reads `WIP-IDLE`, and
# receives "CONTINUE IT". The router closes that hole: it decides from the lane's OWN last turn, and
# its precedence puts `user-question` above `idle-continue` so the nudge cannot be the answer to a
# question. `may_continue()` is the one predicate this file gates on.
#
# The import is GUARDED and its absence is LOGGED, never silent: `triage.py` is farmed into
# `$SCRIPTS/fleet` beside `liveness.py` (pi-bootstrap `fleet_tools`), and on a box that predates that
# farm this script must keep nudging exactly as it did rather than stop the fleet — but it must also
# SAY so, because a router that is absent looks identical to a wave of lanes that need nothing.
sys.path.insert(0, os.path.join(SCRIPTS, "fleet"))
try:
    import liveness as _liveness        # noqa: E402  the #1254 open-turn contract
    import triage as _triage            # noqa: E402  the precedence router
    _ROUTER = ""
except Exception as _exc:                 # noqa: BLE001  — a missing/broken router must not stop the nudge path
    _liveness = None
    _triage = None
    _ROUTER = f"{_exc.__class__.__name__}: {_exc}"

LOG = f"{STATE}/turn-end.log"
MARK_DIR = f"{STATE}/turn-end"
KILL = f"{STATE}/HEARTBEAT-OFF"
NUDGE_KILL = f"{STATE}/LANE-NUDGE-OFF"
LOCK = f"{STATE}/turn-end.lock"
# ⛔ NO `CMUX_DISPATCH` CONSTANT HERE (#1957). This module used to define
# `f"{HOME}/Documents/GitHub/tortoise/tools/cmux_dispatch.py"` — a path into ANOTHER checkout, and a
# DEAD one: nothing in this file ever read it (measured: the only occurrence of the name was its own
# assignment). A dead copy of that literal is not harmless, it is a decoy — it tells the next reader
# this nudger dispatches through tortoise's tool, and it carries the same Mac-shaped assumption that
# made `safe-send.sh`'s send path dead on every box but the owner's. The live send path is
# `safe-send.sh`, which now RESOLVES the producer (`scripts/lib/cmux-dispatch-path.sh`).

# A lane must have been quiet this long before we speak. Below it, a lane that has
# simply paused between tool calls would be interrupted.
REPOS = ("daniel-ospina/tortoise",
         "daniel-ospina/premise-labs",
         "daniel-ospina/agent-infra")

IDLE_MIN_S = 600
# Per tick. The loop runs every 5 minutes; a quiet fleet nudges nobody.
MAX_PER_TICK = 3
# Never nudge the same lane more often than this, even if its file changed. A lane
# that answers and immediately goes quiet again should not be spoken to twice in
# one sitting.
MIN_GAP_S = 900
# See the module docstring: this implements the owner's literal rule.
SKIP_IF_QUESTION = True

# ⛔ THE BOUNCE STATE IS READ PER ISSUE, SO IT IS BOUNDED TWICE — BY COUNT AND BY WALL
# CLOCK — AND BOTH BOUNDS FAIL CLOSED. `lanes_with_open_question()` asks whether each
# `question-bounced` label is still current, which costs ONE timeline read per such issue.
# Measured 2026-10-29: 26 open issues carry that label across the three repos, so the
# unconditioned cost is ~26 reads. This script runs under the heartbeat's `run_bounded`
# (90 s for the whole tick, see the #1988 note above) and the question scan is only ONE of
# its calls, so a count cap alone would let a slow gh eat the pass and this fallback
# nudger would never run at all. Past EITHER bound the remaining issues are treated as
# CURRENT (their lane is not nudged) and the cap is LOGGED — never silently dropped, and
# never read as "no question".
MAX_BOUNCE_READS = 40
BOUNCE_READ_TIMEOUT_S = 10
BOUNCE_BUDGET_S = 25

# ⛔ THE TRANSCRIPT GUARD WAS DEAD CODE - DO NOT RESURRECT IT.
# `DECL_RE = ^\s*RESEARCH:\s*skill=` matched **0** times against a session tail that
# contained the substring **26** times (measured on 2c Pack compile). In a .jsonl the
# declaration is inside a JSON string on one physical line, so re.M's ^ never lands on
# it; decoding the records does not save it either, because the lane's own text carries
# the line as `` `RESEARCH: ...` `` (backtick-prefixed). The guard now reads the ISSUE'S
# LABEL - the gate's own output - which is authoritative and needs no prose parsing.
DECL_RE = re.compile(r"^\s*RESEARCH:\s*skill=", re.M)   # kept for reference only
DECL_RE = re.compile(r"^\s*RESEARCH:\s*skill=", re.M)

# ⛔ DELIVERY IS VERIFIED AGAINST THE ARTIFACT, NOT THE DISPATCHER'S EXIT CODE.
# `cmux_dispatch.py send` returned rc=1 with
#   "not consumed (not-at-the-head-of-latest-submitted-message) — recovery: release-only"
# while the lane's session file demonstrably contained the brief verbatim and the
# lane had started working on it (measured 2026-09-25, lane `7 Instrumentation`).
# That is the #5204 false-negative class, and it is fatal to a naive caller: rc!=0
# means "do not record this as delivered", so the next tick would send the SAME
# brief again, forever. So the exit code is only a HINT — the verdict comes from
# the transcript, which is where the message actually has to appear.
NUDGE_SENTINEL = "ORCHESTRATOR — automatic dispatch"
# How long to poll the transcript when the dispatcher says the send was not
# consumed. Measured cost of the NEGATIVE path: a full timeout. With MAX_PER_TICK
# lanes that is 3 x this, on top of lane-status's own sample window — so it must
# stay comfortably under the loop's 300 s interval, because a tick that overruns
# its interval is a tick that silently skips. 45 s leaves ~150 s of margin.
LAND_TIMEOUT_S = 45
LAND_POLL_S = 3


# ⛔ EVERY gh CALL MUST REACH THE LIMIT LAYER (#1988). These tools are the heartbeat's children, and
# `heartbeat-loop.sh` pins a PATH (`~/bin`, `~/.pi/agent/shims`, `/opt/homebrew/bin`) in which the
# real gh OUTRANKS the seeded shims — so a bare `"gh"` here is unserialised and un-backed-off against
# the account four boxes share. The layer's path comes from `$O`, never from PATH, so the caller's
# PATH cannot defeat it; with no `$O` the bare name keeps the old behaviour.
def _gh_layer():
    o = os.environ.get("O", "")
    if not o:
        return None
    for c in (os.path.join(o, "gh-rest", "gh"), os.path.join(o, "gh-limit", "gh")):
        if os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    return None


GH = _gh_layer() or "gh"

# The SHARED definition of "is that bounce label still the truth?" lives with this file in
# the repo (scripts/_bounce_state.py) and is farmed to `$SCRIPTS` before its consumers.
# Resolved repo-first, deployed-second, so the copy under test and the running copy cannot
# diverge — the same two-step `turn-classify.py` uses.
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
if SCRIPTS not in sys.path:
    sys.path.append(SCRIPTS)
import _bounce_state as bs                                    # noqa: E402


def log(msg: str) -> None:
    try:
        with open(LOG, "a") as fh:
            fh.write(f"{time.strftime('%m-%d %H:%M:%S')} {msg}\n")
    except Exception:
        pass


def sh(argv: list[str], timeout: int = 120) -> tuple[int, str]:
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except Exception as exc:                                   # noqa: BLE001
        return 999, f"{type(exc).__name__}: {exc}"


def sh_stdout(argv: list[str], timeout: int = 120) -> tuple[int, str]:
    """`sh`, but STDOUT ONLY — for callers that PARSE the output.

    `sh` merges stderr into the returned text, which is right for the diagnostics that
    print it and wrong for a parser: a warning gh wrote to stderr would be handed to the
    reduction as if it were a row. Same seam, same reason as `turn-classify.py`'s.
    """
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout or "")
    except Exception as exc:                                   # noqa: BLE001
        return 999, ""


def tail_text(path: str, nbytes: int = 400_000) -> str:
    """The last `nbytes` of a session file.

    A session file is read from the TAIL because these files reach tens of MB and
    the only question here is what the lane did recently. Reading 400 KB costs
    nothing; reading 24 MB per lane per tick does not.
    """
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as fh:
            if size > nbytes:
                fh.seek(size - nbytes)
            return fh.read().decode("utf-8", "replace")
    except Exception:
        return ""


def session_path(sid: str) -> str | None:
    import glob
    hits = glob.glob(f"{HOME}/.pi/agent/sessions/*/*{sid}*.jsonl")
    if not hits:
        return None
    return max(hits, key=os.path.getmtime)


def marker_path(lane: str) -> str:
    slug = hashlib.sha1(lane.encode()).hexdigest()[:12]
    return f"{MARK_DIR}/{slug}.json"


def read_marker(lane: str) -> dict:
    try:
        with open(marker_path(lane)) as fh:
            return json.load(fh)
    except Exception:
        return {}


def write_marker(lane: str, **kw) -> None:
    cur = read_marker(lane)
    cur.update(kw)
    try:
        os.makedirs(MARK_DIR, exist_ok=True)
        tmp = marker_path(lane) + ".tmp"
        with open(tmp, "w") as fh:
            json.dump(cur, fh)
        os.replace(tmp, marker_path(lane))
    except Exception as exc:                                   # noqa: BLE001
        log(f"ERR could not write marker for {lane}: {exc}")


_CMUX_PAYLOAD_CACHE = None


def _load_cmux_payload():
    """Load `scripts/lib/cmux_payload.py` (repo-first, then $AGENT_INFRA_PATH, then farmed $SCRIPTS)."""
    global _CMUX_PAYLOAD_CACHE
    import importlib.util
    here = os.path.dirname(os.path.abspath(__file__))
    candidates = [os.path.join(here, "lib", "cmux_payload.py")]
    infra = os.environ.get("AGENT_INFRA_PATH", "")
    if infra:
        candidates.append(os.path.join(infra, "scripts", "lib", "cmux_payload.py"))
    candidates.append(os.path.join(os.path.expanduser("~"), ".pi", "agent", "scripts", "lib", "cmux_payload.py"))
    for path in candidates:
        if not os.path.isfile(path):
            continue
        try:
            mtime_ns = os.stat(path).st_mtime_ns
            if _CMUX_PAYLOAD_CACHE and _CMUX_PAYLOAD_CACHE[0] == path and _CMUX_PAYLOAD_CACHE[1] == mtime_ns:
                return _CMUX_PAYLOAD_CACHE[2]
            spec = importlib.util.spec_from_file_location("_cmux_payload_lib", path)
            if spec and spec.loader:
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                if hasattr(mod, "deliver_verified"):
                    _CMUX_PAYLOAD_CACHE = (path, mtime_ns, mod)
                    return mod
        except Exception:                                      # noqa: BLE001
            continue
    return None


def _deliver_via_payload(ws: str, msg: str, session_file: str | None,
                         pre: int | None) -> tuple[str, str, int]:
    """Route nudge delivery through `cmux_payload.deliver_verified`, with raw `NO-USABLE-CHECKER` fallback."""
    mod = _load_cmux_payload()
    if mod is not None:
        vtimeout = mod.resolve_verify_timeout(
            "TURN_END_VERIFY_TIMEOUT", max(LAND_TIMEOUT_S, mod.DEFAULT_VERIFY_TIMEOUT_S), 180.0
        )
        verdict, diag = mod.deliver_verified(
            ws, msg, timeout_s=vtimeout, session_file=session_file, session_base=pre
        )
        return (verdict or "NO-VERDICT"), diag, 0
    flat = " ".join(msg.split())
    rc2, out2 = sh(["cmux", "send", "--workspace", ws, flat + "\n"], timeout=45)
    err = " ".join((out2 or "").split())[:140]
    return "NO-USABLE-CHECKER", f" diag=[payload checker unavailable; cmux={err}] rc={rc2}", rc2


def wait_for_landing(f: str, before_size: int | None) -> bool:
    """Did the brief actually become part of the lane's transcript?

    Both halves are required. `grew` catches "the file moved at all", and the
    sentinel catches "it moved because of OUR message" rather than because the lane
    happened to be mid-turn. The pre-send size comes from the same lane-status
    sample that decided to nudge, so `grew` is measured against a real floor and
    not against a value read after the send.
    """
    deadline = time.time() + LAND_TIMEOUT_S
    while time.time() < deadline:
        try:
            if (before_size is None or os.path.getsize(f) > before_size) \
                    and NUDGE_SENTINEL in tail_text(f):
                return True
        except Exception:
            pass
        time.sleep(LAND_POLL_S)
    return False


def build_wip_nudge(lane: str, label: str, quiet_min: int, recent: list[str]) -> str:
    label_line = (f"Your lane label is `{label}` — its open issues are "
                  f"`gh issue list --state open --label {label} --limit 40`."
                  if label else
                  "This lane has no GitHub label; your issue is named on the "
                  "issue you were working.")
    last = "\n".join(f"  - {r}" for r in recent) or "  - (nothing readable)"
    return f"""[ORCHESTRATOR — automatic; no reply needed unless it changes what you do]

Your session has not moved for {quiet_min} minutes and nothing is running in this
lane, so you appear to have stopped mid-work. Your last recorded activity:

{last}

Work is in flight, so the next action is unambiguous: CONTINUE IT. Do not stop to
ask whether to proceed — the default is GO.

If instead you are waiting on the owner, do not wait. A question never stalls the
lane. Put the question on your issue as ONE comment whose FIRST line is:

    RESEARCH: skill=<yes|no> sources=<internal|web|perplexity|none> refs=<file:line, url, issue#>

The gate reads that comment and either queues it for the owner or sends it back
with a template. Then, in the same turn, carry on with the part of the work that
is NOT blocked by it. Before asking anything, check the canon in this repo —
`docs/ONTOLOGY.md` records what we WANT, not what is current, plus
`docs/architecture/EXTRACTOR-V4-ARCHITECTURE.md` and
`docs/architecture/STORAGE-ARCHITECTURE.md`.

{label_line}

Reply with one line saying what you are doing next, then do it.
"""


def bounce_still_current(repo: str, n: int):
    """True / False / None — is `question-bounced` on this issue still the newest word?

    `None` means the timeline could not be read, and the caller MUST keep the label's
    authority: an unread state is not evidence that a question is gone, and this is a
    nudger, so the only safe direction on a failed read is the pre-fix behaviour (skip).
    """
    def run(argv):
        # ⛔ #1988, and the reason `_bounce_state.bounce_view` takes `run` as an ARGUMENT.
        # `bounce_view` emits `["gh", "api", …]` — a bare name that resolves through PATH,
        # where `heartbeat-loop.sh`'s pinned PATH lets the real gh OUTRANK the seeded
        # shims. Passing it straight to `sh` would make this the file's only unserialised
        # gh call, per tick, against the account four boxes share. Both sibling readers
        # rebind it the same way, and stdout-only because the output is PARSED.
        rc, out = sh_stdout([GH] + list(argv[1:]), timeout=BOUNCE_READ_TIMEOUT_S)
        return rc, out

    try:
        view = bs.bounce_view(repo, n, run)
    except Exception as exc:                                     # noqa: BLE001
        log(f"WARN bounce state raised for {repo}#{n}: {exc} — treating it as current")
        return None
    if not view.read:
        return None                    # UNKNOWN — the caller must not claim either way
    return not view.stale


def lanes_with_open_question(known_lanes=None) -> set:
    """Lane labels whose open issues carry a question. (labels)

    A question is ONE comment on an ISSUE, so the issue's labels are the fact and the
    lane's transcript is not. Attribution is by the issue's own `lane:*` label; an
    issue with no lane label is REPORTED (never guessed) — same rule as
    ask-owner.py's lane_workspace().

    ⛔ `question-bounced` COUNTS ONLY WHILE IT IS CURRENT (agent-infra#2844). The label is
    a projection — it records that a bounce happened, not that the question is still
    pending — so each issue carrying it is checked against its own timeline through
    `scripts/_bounce_state.py`, the ONE definition shared with `turn-classify.py` and
    `undelivered-answers.py`. Before this, the label's PRESENCE returned the lane, and
    `main()` skipped its `WIP-IDLE` nudge — so a bounce the thread had overtaken silenced
    the fallback nudger for a lane that held no question at all (22 of 26 measured
    label-carriers were stale). `owner-decision` is NOT checked: that is the queue's live
    membership, which the thread moving on does not contradict, and checking it would only
    add reads for no claim.

    `known_lanes`, when given, BOUNDS the currency checks to lanes the caller can act on.
    It never bounds the RETURNED set — a lane outside the bound keeps the label's answer,
    because this set is also the log line that says a question is queued.
    """
    out = set()
    bounce_issues = []                 # (repo, number, lane labels) — checked below
    for repo in REPOS:
        for label in ("owner-decision", "question-bounced"):
            rc, txt = sh([GH, "issue", "list", "--repo", repo, "--state", "open",
                          "--label", label, "--limit", "100",
                          "--json", "number,labels"], timeout=90)
            if rc != 0:
                # Fail LOUD: an unreadable surface must never read as "no questions".
                log(f"ERR guard: {repo} --label {label} rc={rc} :: {txt.strip()[:120]}")
                continue
            try:
                rows = json.loads(txt)
            except Exception:
                log(f"ERR guard: {repo} --label {label} was not JSON")
                continue
            for r in rows:
                ls = [l["name"] for l in r.get("labels", [])]
                mine = [l for l in ls if l.startswith("lane:")]
                if not mine:
                    log(f"NOTE guard: {repo}#{r['number']} holds a question but has "
                        f"no lane:* label - cannot attribute, not guessing")
                    continue
                if label == bs.BOUNCE:
                    bounce_issues.append((repo, r["number"], mine))
                else:
                    out.update(mine)
    # A read that failed — or an issue past the cap — keeps the label's authority, so the
    # bound can only ever ADD a lane. It can never make this scan look empty.
    # `reads` counts READS, not loop positions: the registry bound below `continue`s without
    # spending one. Both bounds are stated in the log, once, with the number they affected.
    reads = capped = 0
    deadline = time.monotonic() + BOUNCE_BUDGET_S
    for repo, number, mine in bounce_issues:
        if known_lanes is not None and not (set(mine) & known_lanes):
            out.update(mine)           # cannot act on this lane: keep the label's answer
            continue
        if reads >= MAX_BOUNCE_READS or time.monotonic() >= deadline:
            capped += 1
            out.update(mine)
            continue
        reads += 1
        current = bounce_still_current(repo, number)
        if current is None:
            log(f"WARN bounce state unreadable for {repo}#{number} — counting it as "
                f"current (no nudge on an unread state)")
            out.update(mine)
        elif current:
            out.update(mine)
        else:
            log(f"bounce label SUPERSEDED on {repo}#{number} — NOT counted as a held "
                f"question, so its lane is still nudged")
    if capped:
        log(f"CAP bounce-state reads ({MAX_BOUNCE_READS} reads OR {BOUNCE_BUDGET_S}s): "
            f"{capped} issue(s) treated as CURRENT (never dropped)")
    return out


def suppress_and_route(lane: str, route, pending=None, row=None) -> None:
    """The loop's non-nudge branch, extracted so it can be TESTED as the branch it is.

    ⛔ SUPPRESSING THE NUDGE IS NOT ROUTING THE QUESTION (round 4, #4046 P1). Until this branch
    existed, every arm was reachable only by a hand-run CLI and a test fixture: nothing in production
    ever created the question lane, so the issue's second requirement was delivered by no running code
    and a lane that asked was silently un-nudged — which looks exactly like a lane that needs nothing.

    Extracted from the loop for the same reason `route_gate` was: `main()` shells out to
    `lane-status.py` and cannot be driven hermetically, so a branch left inline is a branch no test
    can fail. The suite drives THIS and asserts that only a `user-question` route reaches the arms.
    """
    log(f"SKIP {lane}: route={route.route}"
        f"{('/' + route.subcase) if route.subcase else ''}"
        f" action={route.action} — {route.reason}")
    if route.route == "user-question":
        if pending is not None:
            # ⛔ THE FULL ROW, NOT A LANE NAME (round 6, #4046 P0). This appended `{"lane": lane}`, and
            # the CLI rebuilds `Evidence` from the row it is handed — so every batched lane arrived
            # with no `sid`/`ws`/`verdict`, re-decided to `none`/`none`, and was logged as
            # `verified=true` for an action nothing took. Deliverable 2 was delivered by no running
            # code, one layer below the fix that was supposed to deliver it.
            pending.append(dict(row or {"lane": lane}))
        else:
            _apply_question_route(lane)


def _apply_question_routes(rows, timeout: int = 120) -> None:
    """Route the asking lanes' questions through `scripts/lane-route.py --apply`, ONCE, bounded.

    ⛔ THE ROWS ARE HANDED OVER, NOT RE-READ (round 5, #4046 P2). This tick already holds the
    `lane-status.py` rows; letting the CLI re-derive them meant ONE FULL FLEET SCAN PER ASKING LANE,
    inside a tick whose slack `heartbeat-loop.sh` floors at 20 s. `--stdin` takes the same JSON
    shape, so the CLI pays no scan at all.

    ⛔ CAPPED AND BOUNDED. At most `MAX_PER_TICK` lanes per pass — the same cap the delivery path
    honours — so a fleet of asking lanes cannot turn one tick into an unbounded sequence of
    subprocesses, and a 120 s budget rather than 300 s: the caller runs under that slack floor, so a
    child outliving the pass is a child killed mid-send.

    ⛔ IT CANNOT RAISE INTO THE TICK. The worst case is the previous behaviour (suppress the nudge
    and log), and a routing failure is LOGGED with its reason, so a question that never reaches the
    panel has a visible cause instead of reading as a lane that wants nothing.
    """
    lanes = [r for r in (rows or []) if isinstance(r, dict)]
    if not lanes:
        return
    if len(lanes) > MAX_PER_TICK:
        # ⛔ A DROPPED LANE MUST BE VISIBLE (round 6, #4046 P2). Slicing silently starved the 4th+
        # asking lane forever when the first three stayed `user-question` in a stable order — the
        # delivery path already logs its own cap, so this one does too.
        log(f"CAP reached at {MAX_PER_TICK}; {len(lanes) - MAX_PER_TICK} asking lane(s) deferred to "
            f"next tick: " + ", ".join((r.get("lane") or "?") for r in lanes[MAX_PER_TICK:]))
        lanes = lanes[:MAX_PER_TICK]
    cli = os.path.join(SCRIPTS, "lane-route.py")
    if not os.path.exists(cli):
        log(f"ROUTE-SKIP {len(lanes)} lane(s): lane-route.py is not on this box ({cli}) — the "
            f"question(s) were NOT routed, and their nudges are suppressed rather than sent")
        return
    payload_file = os.path.join(STATE, f"triage-apply-{os.getpid()}.json")
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(payload_file, "w") as fh:
            json.dump(lanes, fh)
        # ⛔ `--only-route user-question` (round 6, #4046 P2). Handing the rows over means the CLI
        # RE-DECIDES from them, and a lane that resumed mid-tick could decide `send-continue` — whose
        # arm then polls for up to `RESUME_BOUND_S` (120 s) INSIDE this 120 s budget, so the parent
        # kills a child that was working. This batch exists to route questions; anything else the
        # fresh evidence earns is the CLI's job on its own schedule, not this tick's.
        p = subprocess.run([sys.executable or "python3", cli, "--apply", "--json",
                            "--only-route", "user-question", "--stdin", payload_file],
                           capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as exc:
        log(f"ROUTE-SKIP: lane-route.py failed ({exc.__class__.__name__}) — question(s) NOT routed")
        return
    finally:
        try:
            os.unlink(payload_file)
        except OSError:
            pass
    try:
        blob = json.loads(p.stdout or "[]")
    except ValueError:
        blob = []
    routed = 0
    for item in (blob if isinstance(blob, list) else []):
        res = (item.get("result") or {})
        routed += 1
        # ⛔ A READING ARM IS NOT AN EFFECT (round 6, #4046 P2): `verified` on `wait`/`inspect`/
        # `refuse`/`none` means "the reading was produced", so printing `verified=true` for it is the
        # conflation `asserts_lane` was added to remove.
        if res.get("asserts_lane") is False:
            state = "read"
        else:
            state = "verified=" + str(bool(res.get("verified"))).lower()
        log(f"ROUTE {item.get('lane') or '?'}: {res.get('action') or '?'} {state} "
            f"— {(res.get('detail') or '')[:140]}")
    if routed == 0:
        log(f"ROUTE-SKIP rc={p.returncode}: lane-route.py returned no route for "
            f"{len(lanes)} asking lane(s) — nothing was routed")


def _apply_question_route(lane: str, timeout: int = 120) -> None:
    """Single-lane form, kept for the suite and for an operator routing one lane by hand."""
    _apply_question_routes([{"lane": lane}], timeout=timeout)


def _ax_bounce_text(lane: str, refusal: dict) -> str:
    failures = refusal.get("exact_failures") or []
    lines = []
    for f in failures:
        if isinstance(f, dict):
            lines.append("%s: %s" % (f.get("code") or f.get("field") or "failure",
                                     f.get("message") or f))
        else:
            lines.append(str(f))
    msg = ("[owner_question BOUNCE] refused=true. exact_failures=%s. exact_fix=%s"
           % ("; ".join(lines) or "opaque/unclassifiable question",
              refusal.get("exact_fix") or "Add plain context, defined options, research and a recommendation."))
    suggested = refusal.get("suggested")
    if suggested:
        msg += " suggested=%s" % suggested
    return msg


def route_gate(row, session_path=None):
    """`(may_nudge, Route)` for a `lane-status.py` row — the ONE place this file asks the router.

    ⛔ EXTRACTED SO THE GATE CAN BE TESTED AS A GATE (fresh-context review round 3, #4046 P2). While
    this lived inline in `main()`'s loop, a change that stopped calling it — or that built the Evidence
    differently from what `scripts/lane-route.py` builds — left every suite green, because `main()`
    shells out to `lane-status.py` and cannot be driven hermetically. The loop still owns the `continue`;
    `tests`/`tools/fleet/triage.test.py` drives THIS with real rows.

    ⛔ `steerable` IS PASSED (sid, ws, session_path), NOT `sid` ALONE. A live `pi` on this fleet has argv
    exactly `pi`, so the argv probe alone answers `None` for every ordinary lane — which made this file
    nudge nobody. See `triage.steerable`'s docstring for the second, affirmative proof (an interactive
    session bound to a workspace) and why a `pi -p --no-session` lane cannot satisfy either.

    ⛔ PASSIVE QUESTION SAFETY NET (#4897). When the shared question_triage module is available,
    its triage resolves the mechanical ask: trivial asks become `not-asked` (auto-continue), opaque
    asks become a 3-part AX bounce, and genuine asks stay user-questions. A missing module falls
    back to the mechanical detector (logged by triage), never silent.
    """
    last_text = _triage.last_text_from_jsonl(session_path) if session_path else ""
    detail = None
    if (_triage is not None and hasattr(_triage, "ask_signal_detail")
            and os.environ.get("ORCH_QUESTION_TRIAGE_PASSIVE", "1") != "0"):
        try:
            detail = _triage.ask_signal_detail(
                last_text, context="lane last turn", lane_id=row.get("lane") or "")
        except Exception as exc:                                   # noqa: BLE001
            log(f"WARN question triage passive net failed ({type(exc).__name__}: {exc}) — "
                f"falling back to mechanical asks_owner")
    ev_kwargs = {
        "lane": row.get("lane") or "",
        "turn": _liveness.turn_from_jsonl(session_path) if session_path else None,
        "last_text": last_text,
        "ask_signal": (detail or {}).get("ask_signal") or "",
        "lane_verdict": row.get("verdict") or "",
        "steerable": _triage.steerable(row.get("sid"), ws=row.get("ws"), session_path=session_path),
    }
    if detail is not None:
        ev_kwargs["question_triage"] = detail
    ev = _triage.Evidence(**ev_kwargs)
    if detail and detail.get("opaque") and detail.get("ask_signal") == _triage.ASKED:
        may, r = _triage.may_continue(ev)
        if r.route == "user-question":
            msg = _ax_bounce_text(row.get("lane") or "", detail.get("refusal") or {})
            try:
                bounced = _triage.Route(
                    route=r.route, action=r.action, proof=r.proof,
                    reason=(r.reason + " — opaque question bounced back with 3-part AX refusal: " + msg),
                    subcase="opaque", evidence=r.evidence)
            except Exception:                                      # noqa: BLE001
                bounced = r
            return may, bounced
    return _triage.may_continue(ev)


def _send_opaque_bounce(lane: str, row: dict, sid: str, size, route,
                        dry_run: bool, now: int) -> bool:
    """Return an opaque question to its lane with the 3-part AX refusal (#4897)."""
    bounce_msg = route.reason
    if dry_run:
        print(f"--- WOULD BOUNCE {lane} (opaque question) ---\n{bounce_msg}")
        return True
    flat = " ".join(bounce_msg.split())
    rc2, out2 = sh(["cmux", "send", "--workspace", row["ws"], flat + "\n"], timeout=45)
    if rc2 == 0:
        write_marker(lane, sid=sid, size=size, last=now)
        log(f"BOUNCE {lane} opaque question returned with 3-part AX refusal")
        return True
    log(f"ERR bounce {lane} rc={rc2} :: {out2.strip()[:140]}")
    return False


def _load_question_triage_for_audit():
    """Load the shared question_triage module for the human-gate audit."""
    import importlib.util
    if _triage is not None and hasattr(_triage, "question_triage_module"):
        try:
            mod = _triage.question_triage_module()
            if mod is not None:
                return mod
        except Exception:  # noqa: BLE001
            pass
    here = _HERE
    repo_root = os.path.dirname(here) if os.path.basename(here) == "scripts" else here
    candidates = [
        os.environ.get("ORCH_QUESTION_TRIAGE_MODULE", ""),
        os.path.join(repo_root, "mcp-servers", "orchestrator", "question_triage.py"),
        os.path.join(SCRIPTS, "question_triage.py"),
    ]
    infra = os.environ.get("AGENT_INFRA_PATH", "")
    if infra:
        candidates.append(os.path.join(infra, "mcp-servers", "orchestrator",
                                       "question_triage.py"))
    candidates.append(os.path.join(os.path.expanduser("~"), ".pi", "agent", "mcp-servers",
                                   "orchestrator", "question_triage.py"))
    for path in candidates:
        if path and os.path.isfile(path):
            try:
                spec = importlib.util.spec_from_file_location("question_triage_turn_end", path)
                mod = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(mod)
                return mod
            except Exception:  # noqa: BLE001
                continue
    return None


def check_open_human_gates(t3_client=None) -> dict:
    """Fail-loud turn-end audit (#4962): an OPEN posted human_gate brief tied to a local
    T3 thread MUST be pinned (and confirmed pinned); otherwise log + marker loudly."""
    qt = _load_question_triage_for_audit()
    if qt is None:
        err = "question_triage module unavailable"
        log("ERR human-gate audit unavailable: question_triage module not found — "
            "cannot confirm OPEN human gates are surfaced")
        res = {"ok": False, "checked": 0, "pinned": 0, "error": err,
               "violations": [{"receipt_id": "-", "thread_id": None, "lane_id": "",
                                "issue_ref": "", "reason": "unconfirmed", "error": err}]}
    else:
        try:
            res = qt.audit_open_human_gates(t3_client=t3_client)
        except Exception as exc:  # noqa: BLE001
            err = "%s: %s" % (type(exc).__name__, exc)
            log(f"ERR human-gate audit raised {err}")
            res = {"ok": False, "checked": 0, "pinned": 0, "error": err,
                   "violations": [{"receipt_id": "-", "thread_id": None, "lane_id": "",
                                    "issue_ref": "", "reason": "unconfirmed", "error": err}]}
    violations = res.get("violations") or []
    for v in violations:
        log("ERR HUMAN-GATE-UNPINNED receipt=%s thread=%s issue=%s reason=%s error=%s"
            % (v.get("receipt_id") or "-", v.get("thread_id") or "-",
               v.get("issue_ref") or "-", v.get("reason") or "-", v.get("error") or "-"))
    marker = os.path.join(STATE, "human-gate-unpinned.json")
    if violations:
        try:
            os.makedirs(STATE, exist_ok=True)
            tmp = marker + ".tmp.%d" % os.getpid()
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump({"at": int(time.time()), "violations": violations}, fh, indent=2)
            os.replace(tmp, marker)
        except Exception as exc:  # noqa: BLE001
            log(f"ERR could not write human-gate audit marker: {exc}")
        log("ERR HUMAN-GATE-AUDIT FAILED: %d OPEN human_gate receipt(s) not pinned or "
            "unconfirmed — refusing to treat the human gate as surfaced" % len(violations))
    else:
        try:
            os.unlink(marker)
        except OSError:
            pass
    return res


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--sample", type=float, default=12.0)
    ap.add_argument("--check-human-gates", action="store_true",
                    help="audit OPEN human_gate receipts vs local T3 pin state; exit 1 on failure")
    a = ap.parse_args(argv)

    if a.check_human_gates:
        res = check_open_human_gates()
        print(json.dumps(res, sort_keys=True))
        return 0 if res.get("ok") else 1

    if not a.dry_run:
        check_open_human_gates()

    if os.path.exists(NUDGE_KILL):
        log("SKIP lane-nudge kill file present")
        return 0

    # One tick at a time. A tick can spend a minute in cmux delivery, and the loop
    # interval is 5 minutes, so overlap is possible on a slow box — and two ticks
    # racing would double-nudge.
    if os.path.exists(LOCK) and not a.dry_run:
        try:
            age = time.time() - os.path.getmtime(LOCK)
        except Exception:
            age = 0
        if age < 900:
            log(f"SKIP lock held ({int(age)}s old)")
            return 0
    if not a.dry_run:
        try:
            with open(LOCK, "w") as fh:
                fh.write(str(os.getpid()))
        except Exception:
            pass

    try:
        rc, out = sh(["/usr/bin/python3", f"{SCRIPTS}/lane-status.py",
                      "--json", "--sample", str(a.sample)], timeout=300)
        if rc != 0:
            log(f"ERR lane-status rc={rc} :: {out.strip()[:140]}")
            return 0
        try:
            rows = json.loads(out)
        except Exception:
            log("ERR lane-status output was not JSON")
            return 0

        now = time.time()
        sent = 0
        # ⛔ ASKING LANES ARE BATCHED (round 5, #4046 P2). Applying a route per lane spawned one
        # `lane-route.py` per asking lane, each re-running the WHOLE `lane-status.py` scan. The rows
        # are already in hand, so they are handed to the CLI (`--stdin`) in ONE call after the loop.
        asking_rows = []
        holds_question = lanes_with_open_question()
        if holds_question:
            log(f"guard: {len(holds_question)} lane(s) hold a question: "
                + ", ".join(sorted(holds_question)))
        if _ROUTER:
            # ⛔ AN ABSENT ROUTER MUST NOT LOOK LIKE A QUIET FLEET. #4046's guard is the thing that
            # stops "continue" reaching a lane that asked its question in its PANE; without it this
            # pass is back to the pre-#4046 behaviour, and a reader of the log has to be able to tell
            # those two states apart in one line.
            log(f"NOTE router unavailable ({_ROUTER}) — the label guard above is the ONLY question "
                f"guard this pass; a pane-asked question can still be nudged")
        for r in rows:
            if r.get("verdict") != "WIP-IDLE":
                continue
            lane = r["lane"]
            issue_label = r.get("issue_label") or ""
            stale = r.get("stale_s") or 0
            if stale < IDLE_MIN_S:
                continue
            sid, size = r.get("sid"), r.get("size")
            if not sid or size is None:
                continue
            m = read_marker(lane)
            if m.get("sid") == sid and m.get("size") == size:
                continue                      # already spoken to this exact state
            if now - max(m.get("last") or 0, m.get("last_attempt") or 0) < MIN_GAP_S:
                continue                      # spoke recently; let it breathe
            if sent >= MAX_PER_TICK:
                log(f"CAP reached at {MAX_PER_TICK}; {lane} deferred to next tick")
                break

            f = session_path(sid)
            if SKIP_IF_QUESTION and issue_label in holds_question:
                log(f"SKIP {lane} holds a question ({issue_label} carries a CURRENT "
                    f"owner-decision/question-bounced)")
                continue

            # ── THE ROUTER'S GATE (#4046) ────────────────────────────────────────────────────
            # ⛔ NEVER SEND "continue" TO A LANE WHOSE LAST TURN ASKS A QUESTION. Two rejections
            # carry that rule here, and neither is the generic one:
            #   * the route is not `idle-continue` (a question, a wedge subcase, or a refusal) —
            #     logged with the route AND the reason, so a lane that goes un-nudged has a visible
            #     cause rather than looking idle;
            #   * the incarnation is not provably steerable. A `pi -p` lane cannot take a second
            #     turn at all, so a send is a no-op that still writes a marker this fleet reads back
            #     as BUSY. An UNREAD probe refuses too — a withheld nudge costs one tick (the lane is
            #     reconsidered next pass), never the lane. `scripts/lane-route.py` prints the
            #     aggregate `router=refuse:N` line those refusals would otherwise be invisible in.
            if _triage is not None:
                _may, _route = route_gate(r, f)
                if not _may:
                    if _route.subcase == "opaque":
                        if _send_opaque_bounce(lane, r, sid, size, _route, a.dry_run, int(now)):
                            sent += 1
                        continue
                    suppress_and_route(lane, _route, pending=asking_rows if
                                       _route.route == "user-question" else None, row=r)
                    continue

            msg = build_wip_nudge(lane, r.get("issue_label") or "",
                                  int(stale // 60), r.get("recent") or [])
            if a.dry_run:
                print(f"--- WOULD NUDGE {lane} (quiet {int(stale//60)}m, "
                      f"size {size}) ---\n{msg}")
                sent += 1
                continue

            os.makedirs(STATE, exist_ok=True)
            pre = None
            if f:
                try:
                    pre = os.path.getsize(f)
                except Exception:
                    pre = None
            # ── DELIVERY MECHANISM (#1187 / #4881) ───────────────────────────
            # Route through scripts/lib/cmux_payload.py deliver_verified (not
            # tools/cmux_dispatch.py's 180s free-composer gate), keeping the
            # fail-closed VERIFIED-only delivery rule. If the checker is absent
            # or unusable, fall back to raw queueing send + wait_for_landing.
            verdict, diag, rc2 = _deliver_via_payload(r["ws"], msg, f, pre)
            if verdict == "VERIFIED":
                ok = True
                note = f" verdict=VERIFIED{diag}"
            elif verdict == "NO-USABLE-CHECKER":
                ok = f is not None and wait_for_landing(f, pre)
                note = f" verdict=NO-USABLE-CHECKER (transcript confirmed){diag}" if ok else ""
            else:
                ok = False
                note = ""
            if ok:
                landed_size = size
                if f:
                    try:
                        landed_size = os.path.getsize(f)
                    except Exception:
                        pass
                write_marker(lane, sid=sid, size=landed_size, last=int(now),
                             delivered=True, send_verdict=verdict)
                log(f"NUDGE {lane} delivered (quiet {int(stale//60)}m){note}")
                sent += 1
            elif verdict in ("PANE_ONLY", "SUBMIT_FAILED"):
                write_marker(lane, sid=sid, size=size, last=int(now),
                             delivered=False, send_verdict=verdict)
                log(f"ERR nudge {lane} verdict={verdict} rc={rc2}{diag}")
            else:
                write_marker(lane, last_attempt=int(now), delivered=False,
                             send_verdict=verdict)
                log(f"ERR nudge {lane} verdict={verdict} rc={rc2}{diag}")
        if asking_rows:
            _apply_question_routes(asking_rows)
        if sent == 0:
            log("OK no lane to nudge")
        return 0
    finally:
        if not a.dry_run:
            try:
                os.unlink(LOCK)
            except Exception:
                pass


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
