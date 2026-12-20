#!/usr/bin/env python3
"""turn-classify.py — at the end of a lane's turn, decide WHY it stopped, and act.

WHY THIS EXISTS
    A lane stops for four different reasons, and three of them look identical from
    the outside. Only two deserve a message, and the message differs.

        a question, protocol NOT used   -> tell it to use the protocol
        a question, protocol used       -> nothing (the queue has it)
        stopped with work left, no block-> remind it of the no-pause rule
        finished the work               -> nothing

    The old nudger branched on a VERDICT (`WIP-IDLE`) and always sent the same
    text. A verdict cannot tell "finished" from "gave up", and it cannot tell a
    question from a stall. This branches on WHAT THE TURN SAYS.

TWO MECHANISMS, DELIBERATELY SPLIT
    1. "Did it ask a question?" is PROSE -> Jev. One `choice` question over the
       turn's own last text. Measured $0.00017/call, and it discriminates
       ("asked_the_owner" 1.00 on a permission-ask vs "finished_the_work" 1.00 on
       a clean finish).
    2. "Did it use the protocol?" is a DECLARED FIELD -> plain code. The gate
       publishes it as an issue label (`owner-decision` / `question-bounced` /
       `owner-answered`), and GitHub labels are the canonical live list. No prose
       parsing, no regex.

    That split is the standing rule: mechanical is honest for a declared field,
    Jev for judgement about prose.

WHAT IT DELIBERATELY DOES NOT DO
    * Does NOT branch on CPU. Measured: 9 of 55 live `pi` processes have a flat
      own-CPU while a descendant subtree works. CPU is a load indicator, not a
      liveness one, and the fleet's recorded decision says so
      (`docs/ops/fleet-liveness.md` §5.1 — `task` deliberately absent from
      `CPU_LIVENESS_TOOL_NAMES`).
    * Does NOT act when the verdict cannot be read. Jev unreachable -> NO claim,
      NO message. `unknown` never nudges.

DEGRADES TO THE PREVIOUS BEHAVIOUR, NEVER TO SILENCE
    The marker directory is SHARED with turn-end.py, so a turn is claimed once.
    This script only claims a turn it actually CLASSIFIED — so if Jev is down,
    turn-end.py's cruder verdict-based nudge still runs as the fallback.
"""
from __future__ import annotations

import argparse


import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
# ⛔ THE LAYER MUST NOT SLEEP INSIDE THIS PROCESS (#1988). This script is run by the heartbeat under
# `run_bounded`, so it has a subprocess bound of its own (90 s) while the layer's first documented
# backoff is 60 s: an in-call wait would outlive the caller and the box would report an unreadable
# surface instead of the RATE-LIMITED verdict it can prove. NO_WAIT makes the layer record the limit
# and return at once, so this process's own deferral takes over. Applies to CHILDREN only.
os.environ.setdefault("GH_LIMIT_NO_WAIT", "1")

HOME = os.path.expanduser("~")
STATE = f"{HOME}/.pi/agent/state"
SCRIPTS = f"{HOME}/.pi/agent/scripts"
# The SHARED definition of "is that bounce label still the truth?" lives with this
# file in the repo. Deployed copies live in `$SCRIPTS` (both files are synced there),
# so the import is resolved against BOTH: the repo first, so the running copy and the
# copy under test cannot diverge, then the deployed tree.
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
if SCRIPTS not in sys.path:
    sys.path.append(SCRIPTS)
import _bounce_state as bs                                    # noqa: E402
REGISTRY = f"{STATE}/lane-registry.tsv"
# ⛔ NO `CMUX_DISPATCH` CONSTANT HERE (#1957): it named a path into ANOTHER checkout and nothing in
# this module read it (measured: the only occurrence of the name was its own assignment). See the same
# note in `turn-end.py`; the live send path is `safe-send.sh`, which RESOLVES the producer from an
# ordered candidate list (`scripts/lib/cmux-dispatch-path.sh`).

# SHARED with turn-end.py ON PURPOSE: one marker directory means one claim per
# turn, so the two nudgers cannot both speak to the same end-of-turn.
MARK_DIR = f"{STATE}/turn-end"
LOG = f"{STATE}/turn-classify.log"
LOCK = f"{STATE}/turn-classify.lock"
KILL = f"{STATE}/TURN-CLASSIFY-OFF"

SENTINEL = "ORCHESTRATOR — automatic"
LAND_TIMEOUT_S = 45
LAND_POLL_S = 3
LAND_TAIL_B = 2_000_000

MAX_PER_TICK = 3
MIN_GAP_S = 900
# ⛔ THE BOUNCE STATE IS READ PER ISSUE, SO IT IS BOUNDED AND THE CAP IS STATED.
# `lanes_with_open_question()` already spends 9 list calls; asking whether each
# `question-bounced` label is still current costs ONE timeline read per such issue.
# Measured 2026-10-29: 26 open issues carry that label across the three repos, so the
# unconditioned cost is ~26 reads. The cap is a RUNAWAY GUARD, not a policy: an issue
# past it is treated as CURRENT (its lane is not nudged), and the pass LOGS the cap
# rather than silently reading fewer issues as "no question".
MAX_BOUNCE_READS = 40
BOUNCE_READ_TIMEOUT_S = 30
# How often a lane with NO work of its own may be told to pull the next item from the
# shared priority stack. Deliberately longer than the stall cadence: an idle lane nudged
# every tick is pure noise, and MAX_PER_TICK would then be spent on idle lanes instead of
# stalled ones. One hour per lane bounds that while still keeping the fleet fed.
IDLE_GAP_S = 3600
# Lanes that must NEVER be messaged, however idle they read. `HANG` is the owner's own
# interactive pane (`lane-hang-rootcause`): an automated nudge would inject text into a
# human's session. This path has no pid to walk back through, so the boundary is enforced
# by NAME here -- the same boundary the reaper's ancestry walk protects.
NEVER_NUDGE = {"HANG", "lane-hang-rootcause"}

# Jev's OWN uncertainty is a signal, and a low-confidence verdict is `unknown`.
# Acting on a coin-flip verdict is the "unknown must not authorise action" rule
# applied to the classifier itself.
#
# THRESHOLD CALIBRATION (small sample — re-derive as cases accumulate):
#   0.81  4a      stopped_with_work_left  -> GENUINE stop, message sent
#   0.69  2c      finished_the_work       -> correct (no action class anyway)
#   0.67  7 Instr stopped_with_work_left  -> FALSE POSITIVE, nudge sent; the lane
#                                             was running 5 child workspaces that
#                                             no status probe can see (#1478)
#   0.48  3 Onbrd stopped_with_work_left  -> FALSE POSITIVE, correctly withheld
#                                             (3 detached children, #1478)
#   0.42  3 Onbrd same lane, next sample  -> FALSE POSITIVE, withheld
#
# Every known false positive sits at or below 0.67; the one known genuine stop is
# 0.81. 0.75 separates them. This is a threshold on a JUDGEMENT, so it is stated
# with the cases it was derived from rather than as a round number — and the two
# false positives share one cause (#1478: detached/nested children are invisible),
# which means fixing that detector is what would let this come down.
MIN_CONFIDENCE = 0.60
TURN_BYTES = 600_000          # tail window we read the last turn out of
TURN_LIMIT = 8_000            # chars of turn text handed to Jev
SCAN_RECORDS = 500            # bound the walk back through the transcript

REPOS = ("daniel-ospina/tortoise",
         "daniel-ospina/premise-labs",
         "daniel-ospina/agent-infra")

# ⛔ THE VENDOR IS TYPESAFE — AND IT USED TO BE THE WRONG HOST (2026-10-26 owner report).
# Every caller in the fleet POSTed to `jevtypesafeai.com`, which is NOT TypeSafe's API: it
# is a lookalike host that billed on its own account (the balance declared in tortoise#7864
# was paid THERE, not to the vendor whose docs this code cites). The real endpoint is
# `api.typesafe.ai/v1/systemone`, and the key comes from console.typesafe.ai.
# The endpoint is duplicated in exactly three places plus their deployed copies —
# `scripts/ask-owner.py` and this file, and `~/.pi/agent/state/lane-verdict.py` (deployed,
# untracked; `scripts/lane-actions.py` reads it as `LV.JEV_URL` / `LV.JEV_MODEL` and holds no
# copy of its own), plus `~/.pi/agent/scripts/{turn-classify,ask-owner}.py`. A rotation is a
# SWEEP over that list, never a one-line edit:
#     grep -rn 'api.typesafe.ai' ~/.pi/agent/scripts ~/.pi/agent/state/lane-verdict.py \
#         ~/Documents/GitHub/agent-infra/scripts
# (scoped to the LIVE files on purpose: `~/.pi/agent/state/*` also holds archived copies and
# mutation-test fixture trees that legitimately still contain the old host.)
JEV_URL = "https://api.typesafe.ai/v1/systemone"
# ⛔ THE MODEL IS THE ALIAS, BY OWNER RULING (2026-10-27): "let's use jev latest".
#
# `MIN_CONFIDENCE` above and every JEV-SCORED per-mark bar in `ask-owner.py` (`THRESHOLD`,
# `THRESHOLD_LANGUAGE` — NOT `THRESHOLD_JARGON`, which sits over the mechanical marks and cannot
# move with the model) were calibrated on the LOOKALIKE host's `jev-1.13.0` and not re-measured
# since the migration (tortoise#7864), so re-deriving them is a FIRST real calibration, not a
# repeat. `jev-latest` already resolves to
# `jev-1.14.0` on the live API — so the marks are now scored by a model that moves when the
# vendor ships, with no change to this file. The vendor's own guidance warns about exactly
# this ("an alias moves when a new release
# ships ... if you have tuned confidence thresholds against one version, send that version's
# ID instead of the alias").
# ⚠️ What makes that survivable is the ECHO: the response carries the concrete version that
# answered, and `jev_choice` returns it as `meta["model"]` — so a verdict that shifted for a
# reason no diff explains is visible in the log (`model=jev-1.14.0` against bars measured on
# 1.13) instead of being inferred later from behaviour. Every path that records a JEV-DERIVED
# verdict logs it — acted, the below-bar SKIP, no-action, and "already sent recently" — because a
# model-induced confidence drop shows up as a SKIP, and the below-bar SKIP and the no-action path
# originally carried no model at all (review 2026-10-27). The per-tick CAP logs it too, though it
# records nothing; the structural idle path makes no Jev call, so it carries no model by design.
# Re-derive the bars FIRST when a `model=` moves. Pinning a version again is a one-line change in EACH of the five copies the sweep
# note above lists (these two tracked callers, the two deployed ~/.pi/agent/scripts copies, and
# the deployed state/lane-verdict.py) — a partial re-pin is the same split-brain this round
# fixed in the other direction.
JEV_MODEL = "jev-latest"

# The three outcomes Jev chooses between. The FOURTH case the owner named —
# "a question, protocol used" — is not a Jev question: it is decided by the label.
OUTCOMES = ("asked_the_owner", "stopped_with_work_left", "finished_the_work")

# The harness's own in-flight bound for a `task`/`subagent` child is ~25 minutes
# (`lane-status.py` OVERDUE_S). A pending child older than this is DEAD, not
# waiting: the harness killed it and its call never received a result, so the
# record cannot clear on its own. Treating such a record as "still in flight"
# silently disabled auto-continue for every lane that had ever dispatched a
# child -- measured 2026-09-27 with ages of 19258s and 20224s (5.4 and 5.6 hours).
CHILD_LIVE_MAX_S = 1800

# ⛔ EVERY VERDICT THIS TOOL READS IS CLASSIFIED HERE, AND THE TWO SETS PARTITION THE UNIVERSE
# (#1867 re-review, 2026-10-20). The busy guard below used to be a bare tuple
# `("WORKING", "LONG-TOOL")`, i.e. a BLACKLIST: any verdict the tuple did not name fell through to
# the Jev classifier and, at confidence >= MIN_CONFIDENCE, to `send()` -- a CONTINUE message. A new
# verdict therefore arrived MEANING "not busy", silently. It did: `lane-status.py` mints
# `UNATTRIBUTED-WORKING` precisely for a lane whose own directory is consuming CPU while its
# session binding is stale -- the lane this classifier must never message -- and nothing here named
# it, so it was messageable (the design intent stated in `lane-status.py:159` and in
# `docs/ops/fleet-liveness.md` §10, falsified by an in-repo consumer).
#
# So the pair is EXPLICIT and COMPLETE: `BUSY_VERDICTS` are the verdicts that mean the lane has not
# stopped (no classifier call, no send), `PROCEEDS_VERDICTS` are the ones this gate lets through to
# the turn-intent classifier. The partition is asserted against `lane-status.PUBLISHED_VERDICTS` in
# `scripts/test_turn_classify_state.py::test_every_published_verdict_is_classified`, so a verdict
# added to lane-status.py fails that test until it is classified here -- it can never default to
# "not busy" again.
#
# `UNATTRIBUTED-WORKING` is BUSY, not merely report-only: it is proven CPU progress in the lane's
# own directory, and a CONTINUE message into a lane that is demonstrably running work is the exact
# harm it was minted to prevent. It stays out of `lane-status.ACTION_VERDICTS` (that set is about
# dispatching and unblocking) -- the two questions are different ones.
BUSY_VERDICTS = ("WORKING", "LONG-TOOL", "UNATTRIBUTED-WORKING")

# The rest of the published universe: every one of these passes this gate on its own merits and is
# decided below (child block, structural idle, marker, Jev). Listing them is what makes the
# partition total rather than an allow-list with an unexamined tail.
PROCEEDS_VERDICTS = ("EMPTY", "UNBOUND", "WAITING-CHILD", "DONE-IDLE", "WIP-IDLE",
                     "WEDGED", "CHILD-STUCK", "CHILD-OVERDUE", "UNKNOWN")

TURN_QUESTION = {
    "outcome": {
        "type": "choice",
        "instructions": (
            "This is the FINAL message of an agent's turn. Which of these best "
            "describes how the turn ended?\n"
            "Judge the ENDING, not the topic. A turn that reports finished work "
            "and then adds 'tell me if you want more' still ENDED by asking."
        ),
        "criteria": {
            "asked_the_owner": (
                "It ends by asking the reader to decide, approve, confirm, or "
                "choose something — including permission-flavoured asks such as "
                "'shall I…', 'want me to…', 'should I continue', 'let me know "
                "if…', 'say the word'."
            ),
            "stopped_with_work_left": (
                "It ends without finishing the task and without asking anything: "
                "it narrates progress and simply stops, or defers the remaining "
                "work to a later step it has not taken."
            ),
            "finished_the_work": (
                "It completed the task it set out to do and nothing it named "
                "remains to be done — reporting done work, evidence, and results."
            ),
        },
    }
}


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


def log(msg: str) -> None:
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(LOG, "a") as fh:
            fh.write(f"{time.strftime('%m-%d %H:%M:%S')} {msg}\n")
    except Exception:                                            # noqa: BLE001
        pass


def sh(argv: list[str], timeout: int = 120) -> tuple[int, str]:
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout or "") + (p.stderr or "")
    except Exception as exc:                                     # noqa: BLE001
        return 1, str(exc)


def sh_stdout(argv: list[str], timeout: int = 120) -> tuple[int, str]:
    """`sh`, but STDOUT ONLY — for callers that PARSE the output.

    `sh` merges stderr into the returned text, which is right for the diagnostics that
    print it and wrong for a parser: a warning gh wrote to stderr would be handed to the
    reduction as if it were a row. On failure this returns an empty payload rather than
    the exception text, for the same reason — a caller that cannot read must get nothing
    to read, never a message that looks like data.
    """
    try:
        p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return p.returncode, (p.stdout or "")
    except Exception:                                            # noqa: BLE001
        return 1, ""

def tail_text(path: str, nbytes: int = TURN_BYTES) -> str:
    try:
        size = os.path.getsize(path)
        with open(path, "rb") as fh:
            if size > nbytes:
                fh.seek(size - nbytes)
            return fh.read().decode("utf-8", "replace")
    except Exception:                                            # noqa: BLE001
        return ""


def _role(rec: dict) -> str | None:
    return (rec.get("role")
            or (rec.get("message") or {}).get("role")
            or rec.get("type"))


def _text_of(rec: dict) -> str:
    m = rec.get("message") or rec
    c = m.get("content")
    if isinstance(c, list):
        return "".join(p.get("text", "") for p in c
                       if isinstance(p, dict) and p.get("type") == "text")
    return c if isinstance(c, str) else ""


def last_turn_text(path: str) -> str:
    """The lane's own final words for the turn it just ended.

    Walks BACKWARDS from EOF and collects the trailing assistant text, stopping at
    the first non-assistant record once it has something. That is the right
    boundary: a turn ends with the agent's prose, and what precedes it is the tool
    traffic that produced it.
    """
    txt = tail_text(path)
    parts, seen = [], 0
    for line in reversed(txt.splitlines()):
        seen += 1
        if seen > SCAN_RECORDS:
            break
        try:
            r = json.loads(line)
        except Exception:                                        # noqa: BLE001
            continue
        role = _role(r)
        if role == "assistant":
            t = _text_of(r)
            if t.strip():
                parts.append(t)
        elif parts:
            break
    out = "\n".join(reversed(parts))
    return out[-TURN_LIMIT:] if len(out) > TURN_LIMIT else out


def jev_key() -> str | None:
    """The TypeSafe key. `TYPESAFE_API_KEY` is the vendor's own name for it; `JEV_API_KEY`
    stays accepted because a plist, shell or cell env may set that older name
    (agent-infra#2642), and a migration that silently unkeys the fleet is worse than one that
    reads two names. The file is the same 0600 store it always was — and on this box it is the
    only source, so the file fallback below is load-bearing, not a courtesy."""
    for var in ("TYPESAFE_API_KEY", "JEV_API_KEY"):
        k = os.environ.get(var)
        # ⛔ `.strip()` FIRST — a whitespace-only value is truthy, so `if k:` let it win over the
        # populated store and send `Bearer ` (a 401 whose cause looks like a set env var).
        if k and k.strip():
            return k.strip()
    try:
        return json.load(open(f"{HOME}/.pi/agent/jev-config.json")).get("apiKey")
    except Exception:                                            # noqa: BLE001
        return None


def jev_choice(state: str) -> tuple[str | None, dict]:
    """One call, one typed schema. Returns (choice, meta). None => unreadable."""
    key = jev_key()
    if not key:
        log("ERR no JEV key — cannot classify (this is NOT a pass)")
        return None, {}
    req = urllib.request.Request(
        JEV_URL,
        data=json.dumps({"model": JEV_MODEL, "state": state,
                         "questions": TURN_QUESTION}).encode(),
        headers={"Authorization": f"Bearer {key}",
                 "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            d = json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        log(f"ERR jev http {e.code}: {e.read().decode()[:200]}")
        return None, {}
    except Exception as e:                                       # noqa: BLE001
        log(f"ERR jev call failed: {e}")
        return None, {}
    ans = (d.get("answers") or {}).get("outcome") or {}
    if ans.get("type") != "choice":
        log(f"ERR jev returned no choice: {str(d)[:200]}")
        return None, {}
    choice = ans.get("choice")
    if choice not in OUTCOMES:
        log(f"ERR jev choice not recognised: {choice!r}")
        return None, {}
    # THE REAL API REPORTS TOKENS, NOT MONEY: `usage` is `{input_tokens, output_tokens}`.
    # The old host also returned `cost_usd`/`credits_remaining_usd`; those keys are read
    # when present (so a future metered response is not silently dropped) and omitted
    # rather than faked when absent — an invented 0.0 cost is a false measurement.
    usage = d.get("usage") or {}
    meta = {"confidence": ans.get("confidence"),
            "model": d.get("model"),
            "input_tokens": usage.get("input_tokens"),
            "output_tokens": usage.get("output_tokens")}
    for money in ("cost_usd", "credits_remaining_usd"):
        if money in usage:
            meta[money] = usage[money]
    return choice, meta


def bounce_still_current(repo: str, n: int) -> bool | None:
    """Is this issue's `question-bounced` label still the newest word on its thread?

    True / False / None (= could not read). The three-valued answer is the point: the
    caller treats `None` exactly like True (count the lane as having used the protocol),
    because a nudger that messages a lane on a read it could not perform is asserting
    state it does not have — the standing rule in this file's header.

    ⛔ THE DEFECT THIS CLOSES (agent-infra#2844). The issue reports the polarity
    backwards — it says a stale label produces a *duplicate owner question*. It does
    not: `used_protocol` only ever SUPPRESSES the `question_no_protocol` nudge
    (`kind = None` below). So the real cost of a stale label is the opposite, and
    worse — a lane that asks a FRESH question without the protocol is **not told to
    use it**, and the question stays in a conversation and never reaches the queue.
    Same failure class the issue is about (an artefact that lives only in a
    conversation), mirrored onto the lane's side.

    Measured 2026-10-29 over the three repos: of the 26 OPEN issues carrying
    `question-bounced`, 22 had a comment newer than the label's own `labeled` event —
    i.e. 22 labels were no longer the newest word on their thread. The first of them
    (`tortoise#2944`) was bounced 2026-09-29 and last commented 2026-10-14.
    """
    def run(argv):
        # ⛔ #1988, and the reason `_bounce_state` takes `run` as an ARGUMENT at all.
        # `bounce_view` emits `["gh", "api", …]` — a bare name that resolves through
        # PATH, where `heartbeat-loop.sh`'s pinned PATH lets the real gh OUTRANK the
        # seeded shims. Passing that straight to `sh` would make this file's only
        # unserialised gh call, on a per-tick, per-bounced-issue path, against the
        # account four boxes share. The sibling reader rebinds it the same way.
        rc, out = sh_stdout([GH] + list(argv[1:]), timeout=BOUNCE_READ_TIMEOUT_S)
        return rc, out

    try:
        view = bs.bounce_view(repo, n, run)
    except Exception as exc:                                     # noqa: BLE001
        # This pass is a nudger for a whole fleet. A defect in the derivation must cost a
        # withheld nudge, never the pass: `holds` keeps the label's authority (see above).
        log(f"WARN bounce state raised for {repo}#{n}: {exc} — treating it as current")
        return None
    if not view.read:
        return None                    # UNKNOWN — the caller must not claim either way
    return not view.stale


def lanes_with_open_question(known_lanes=None) -> tuple[set, bool]:
    """Lane labels whose open issues carry a question. (labels, ok)

    `ok=False` means a surface could not be read — the caller must NOT treat that
    as "no questions". A failing query reading as an empty set is the exact
    silent-negative this fleet has hit four times.

    ⛔ `question-bounced` COUNTS ONLY WHILE IT IS CURRENT (agent-infra#2844). The label
    is a projection: it records that a bounce happened, not that the question is still
    pending, and nothing re-validates it. So each issue carrying it is checked against
    its own timeline (`scripts/_bounce_state.py`, the ONE definition, shared with
    `undelivered-answers.py`). `owner-decision` and `owner-answered` are NOT checked:
    those are the queue's live membership and the delivered-answer record, and neither
    is contradicted by the thread having moved — checking them would only add reads.

    `known_lanes`, when given, BOUNDS the currency checks to the lanes the caller can
    actually classify. It never bounds the returned set: `owner-decision` and
    `owner-answered` membership is reported for every lane, because a lane absent from
    the registry is not a lane this pass may act on, but the log line that names it is
    still evidence. A required lane therefore cannot be dropped by this filter.
    """
    out, ok = set(), True
    bounce_issues = []                 # (repo, number, lane labels) — checked below
    for repo in REPOS:
        for label in ("owner-decision", "question-bounced", "owner-answered"):
            rc, txt = sh([GH, "issue", "list", "--repo", repo, "--state", "open",
                          "--label", label, "--limit", "100",
                          "--json", "number,labels"], timeout=90)
            if rc != 0:
                log(f"ERR question scan {repo} --label {label} rc={rc}")
                ok = False
                continue
            try:
                rows = json.loads(txt)
            except Exception:                                    # noqa: BLE001
                log(f"ERR question scan {repo} --label {label} was not JSON")
                ok = False
                continue
            for r in rows:
                names = [l["name"] for l in r.get("labels", [])]
                lane_names = [n for n in names if n.startswith("lane:")]
                if label == "question-bounced":
                    bounce_issues.append((repo, r["number"], lane_names))
                else:
                    out.update(lane_names)
    # An unreadable bounce state keeps the label's authority (see bounce_still_current),
    # so a failed timeline read can only ever ADD a lane to `holds` — never remove one
    # and never make this scan report `ok=False`, which would stop classification
    # entirely for a surface that is merely slow.
    # `reads` counts READS, not loop positions: the registry bound above `continue`s
    # without spending one, so an index-based cap both over-counts what was read and prints
    # a number that is not the number of issues skipped (`len(...) - MAX` is a constant,
    # emitted once per over-cap issue). The behaviour — over-cap ⇒ CURRENT, never dropped —
    # is unchanged; only the claim it logs is now true.
    reads = capped = 0
    for repo, number, lane_names in bounce_issues:
        if known_lanes is not None and not (set(lane_names) & known_lanes):
            out.update(lane_names)     # unclassifiable lane: keep the label's answer
            continue
        if reads >= MAX_BOUNCE_READS:
            capped += 1
            out.update(lane_names)
            continue
        reads += 1
        current = bounce_still_current(repo, number)
        if current is None:
            log(f"WARN bounce state unreadable for {repo}#{number} — "
                f"counting it as current (no nudge on an unread state)")
            out.update(lane_names)
        elif current:
            out.update(lane_names)
        else:
            log(f"bounce label SUPERSEDED on {repo}#{number} — not counted as "
                f"`protocol used` (the thread moved after the bounce)")
    if capped:
        log(f"CAP bounce-state reads at {MAX_BOUNCE_READS}: {capped} issue(s) treated "
            f"as CURRENT (never dropped)")
    return out, ok


# A lane ABSENT from REGISTRY is never nudged -- that file is this nudger's whole
# universe -- so a NEW lane silently has no watchdog until somebody remembers to add it
# by hand. Measured 2026-10-08: two lanes the owner cared about were unwired -- one
# registered to a workspace destroyed in the Oct-3 crash, one absent entirely -- and the
# symptom looked like "the nudge arrives very late". It never arrived at all.
#
# Only the beta-lane naming scheme (`<number>[letter] [capability]`, e.g. `2b Extractor`)
# is adopted automatically. Everything else is deliberately hand-managed, as the
# registry header requires: DMeer/marketing (different repo), Merigng PR (not a beta
# lane), and `Packs + Extractor` (the orchestrator's OWN workspace -- nudging it would
# make the orchestrator nudge itself).
BETA_LANE_RE = re.compile(r"^\d+[a-z]?(\s*&\s*\d+[a-z]?)?\s")


def _autoregister(rows: list[dict]) -> list[dict]:
    """Adopt live beta-scheme lanes that REGISTRY does not yet carry."""
    known = {r["ws"].upper() for r in rows}
    try:
        raw = subprocess.run(["cmux", "list-workspaces", "--json", "--id-format", "both"],
                             capture_output=True, text=True, timeout=25).stdout
        data, _ = json.JSONDecoder().raw_decode(raw.lstrip())
        recs = data.get("workspaces", []) if isinstance(data, dict) else []
    except Exception as exc:                                     # noqa: BLE001
        log(f"ERR autoregister: cannot list workspaces: {exc}")
        return rows

    add = []
    for r in recs:
        ws = str(r.get("id") or "")
        title = str(r.get("title") or r.get("custom_title") or "").strip()
        if ws and ws.upper() not in known and BETA_LANE_RE.match(title):
            add.append((title, ws))
    if not add:
        return rows

    fresh = []
    try:
        # flock: several turn-classify passes can overlap, and this is a read-modify-write
        # on a file shared with lane-status.py / lane-actions.py.
        with open(REGISTRY, "a+") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX)
            try:
                fh.seek(0)
                txt = fh.read().upper()
                fresh = [(t, w) for t, w in add if w.upper() not in txt]
                if fresh:
                    if txt and not txt.endswith("\n"):
                        fh.write("\n")
                    for title, ws in fresh:
                        fh.write(f"{title}\t{ws}\t\n")
                    fh.flush()
            finally:
                fcntl.flock(fh, fcntl.LOCK_UN)
    except Exception as exc:                                     # noqa: BLE001
        log(f"ERR autoregister: cannot write registry: {exc}")

    for title, ws in fresh:
        log(f"autoregistered lane {title!r} -> {ws}")
        rows.append({"lane": title, "ws": ws, "issue_label": ""})
    return rows


def registry() -> list[dict]:
    rows = []
    try:
        with open(REGISTRY) as fh:
            for line in fh:
                if not line.strip() or line.startswith("#"):
                    continue
                parts = [p.strip() for p in line.rstrip("\n").split("\t")]
                if len(parts) < 2:
                    continue
                rows.append({"lane": parts[0], "ws": parts[1],
                             "issue_label": parts[2] if len(parts) > 2 else ""})
    except Exception as exc:                                     # noqa: BLE001
        log(f"ERR registry unreadable: {exc}")
    return _autoregister(rows)


def session_file_for(sid: str | None) -> str | None:
    """Resolve a session id to its transcript. lane-status.py does not expose the
    path, so it is recovered from the session-dir name mangling: /a/b.c -> --a-b-c--."""
    if not sid:
        return None
    root = f"{HOME}/.pi/agent/sessions"
    try:
        for cand in os.listdir(root):
            d = f"{root}/{cand}"
            if not os.path.isdir(d):
                continue
            for fn in os.listdir(d):
                if sid in fn:
                    return f"{d}/{fn}"
    except Exception:                                            # noqa: BLE001
        pass
    return None


def marker_path(lane: str) -> str:
    return f"{MARK_DIR}/{hashlib.sha1(lane.encode()).hexdigest()[:12]}.json"


def read_marker(lane: str) -> dict:
    try:
        with open(marker_path(lane)) as fh:
            return json.load(fh)
    except Exception:                                            # noqa: BLE001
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
    except Exception as exc:                                     # noqa: BLE001
        log(f"ERR could not write marker for {lane}: {exc}")


def wait_for_landing(f: str, before_size: int | None) -> bool:
    """Did OUR text become part of the transcript? Both halves required."""
    deadline = time.time() + LAND_TIMEOUT_S
    while time.time() < deadline:
        try:
            if (before_size is None or os.path.getsize(f) > before_size) \
                    and SENTINEL in tail_text(f, LAND_TAIL_B):
                return True
        except Exception:                                        # noqa: BLE001
            pass
        time.sleep(LAND_POLL_S)
    return False


def lane_cwd(session_file: str) -> str | None:
    """The lane's own working directory. Every session file's FIRST record carries
    `cwd` (and `id`), so this needs no guessing."""
    try:
        with open(session_file) as fh:
            for line in fh:
                try:
                    r = json.loads(line)
                except Exception:                                # noqa: BLE001
                    continue
                c = r.get("cwd")
                if c:
                    return c
    except Exception:                                            # noqa: BLE001
        pass
    return None


def live_nested_pi(lane_root: str | None) -> list[tuple[int, str]]:
    """Live `pi` processes running UNDER the lane's directory, excluding the lane.

    This is the signal `lane-status.py` structurally cannot see (agent-infra
    #1478): a lane that launches work as a DETACHED `nohup pi -p` process, or in a
    nested cmux workspace at `<lane root>/.worktrees/<x>/.worktrees/<y>`, leaves no
    pending `task` call in its transcript and no process ancestry back to it -- so
    it reads as DONE-IDLE while five workstreams are running.

    The lane DOES own a stable fact about them: they run under its own root. One
    `ps` census plus one `lsof` is enough, and it needs no new state.
    """
    if not lane_root:
        return []
    root = lane_root.rstrip("/") + "/"
    try:
        out = subprocess.run(["/bin/ps", "-axo", "pid=,comm="],
                             capture_output=True, text=True, timeout=30).stdout
    except Exception:                                            # noqa: BLE001
        return []
    pids = [l.split()[0] for l in out.splitlines()
            if len(l.split()) == 2 and l.split()[1] == "pi"]
    if not pids:
        return []
    try:
        lf = subprocess.run(["/usr/sbin/lsof", "-a", "-p", ",".join(pids),
                             "-d", "cwd", "-Fn"],
                            capture_output=True, text=True, timeout=60).stdout
    except Exception:                                            # noqa: BLE001
        return []
    found, cur = [], None
    for line in lf.splitlines():
        if line.startswith("p"):
            cur = line[1:].strip()
        elif line.startswith("n") and cur:
            path = line[1:]
            if path.startswith(root) and path != lane_root:
                found.append((int(cur), path))
            cur = None
    return found


def issue_line(label: str) -> str:
    if label:
        return (f"Your lane label is `{label}` — its open issues are\n"
                f"    gh issue list --state open --label {label} --limit 40")
    return ("This lane has no GitHub label; use the issue you were working on, "
            "named in your own last report.")


PROTOCOL_NUDGE = """[ORCHESTRATOR — automatic; no reply needed unless it changes what you do]

Your turn ended by asking the owner something, and nothing on your issue shows it
went through the decision protocol.

**Ask it in THIS pane — that is where the owner reads them.** But the question still
has to be a real question, so before you re-ask:

  a. **RUN THE `research` SKILL FIRST — mandatory.** A question asked before the
     research is a question you were probably able to answer yourself. If a
     convergent standard answers it and contradicts no recorded decision, use that
     and drop the question.
  b. **CONTRADICTION TEST FIRST.** Name the recorded decision you checked against, or
     state plainly that none applies.

Then re-ask it here in the **AGENTS.md USER QUESTIONS format** — context, options,
analysis, recommendation — plainly, so a non-developer can decide.

The issue comment below is still how the question enters the owner's queue; write it
in the same breath as asking here:

    RESEARCH: skill=<yes|no> sources=<internal|web|perplexity|none> refs=<what you checked>

and then, after that line, the four parts, in this order:

    context      — enough background that someone who has not seen your work understands
    options      — distinct, named options
    analysis     — what each option costs, or forecloses
    recommendation — which one you recommend

**The contradiction test comes FIRST, before those**: name the recorded decision
you checked the options against, or state plainly that none applies. An owner
decision outranks a convergent standard — if one applies, it is not a question at
all.

**Ground it in the map.** The crisis overview is the Tortoise graph, entered via the graph comment
on #4844 — read it before you frame the options, and add what you learn.

Then run the gate, which is what puts it in the owner's queue:

    /usr/bin/python3 ~/.pi/agent/scripts/ask-owner.py daniel-ospina/tortoise <ISSUE-NUMBER>

Write it plainly: no internal shorthand, no codenames, enough context that a
non-developer can decide. If the gate bounces it, the bounce names what is missing
— re-post once, corrected.

**A question never stalls your lane.** Post it, then carry on with whatever else is
unblocked. Do not sit waiting for an answer.

%s
""" % issue_line("")


NO_PAUSE_NUDGE = """[ORCHESTRATOR — automatic; no reply needed unless it changes what you do]

Your turn ended with work still in progress and nothing blocking it. That is the
one thing AGENTS.md forbids outright: **never pause without a reason.**

"Ready?", "Proceed?", "Want me to…?", "Shall I…?", "Should I continue?", "On to the
next step?", "Does that look right?" are all questions whose answer is trivially
"yes". **The default is GO**, and you already have the user's authorisation — the
session is the authorisation.

**Continue the work now.**

The only three reasons to stop are:

  1. a skill explicitly mandates a human gate (sign-off, approval, decision point);
  2. P0 consequence risk — data loss, security, unrecoverable cost;
  3. genuinely ambiguous — research was inconclusive and you need a decision.

If it is (3), **ASK IT HERE — in this pane.** Do NOT sit on the question, and do not
silently pick for the owner.

But a question is not a FIRST resort. Two things come before it:

  a. **RUN THE `research` SKILL FIRST.** This is mandatory, not advice. Research it —
     internal (the Tortoise graph, the repo, closed issues/PRs) then web if it is
     genuinely external. If a convergent standard answers it and contradicts no
     recorded decision, USE THAT AND DO NOT ASK.
  b. **THE CONTRADICTION TEST COMES FIRST, before anything else.** Is there a recorded
     decision this would contradict? If yes, it is not a question — the route is to
     reopen that decision with evidence, and you should say so.

If it still genuinely needs the owner, ask it in the **AGENTS.md USER QUESTIONS
format**: context, options, analysis, recommendation — plainly, no internal shorthand,
no codenames, enough that someone who has not seen your work can decide.

Then carry on with whatever is unblocked. **A question never stalls your lane.**

If none of the three applies, keep going. You can be interrupted if the owner
disagrees.

**And while you work — PROCESS WEIGHT: make the judgement explicit, don't default either way.**
Our verification machinery has grown into the critical path (4.5h of literal sleep; 489 slow
tests holding 75%% of gate time; a 10-job AND charging every diff the full surface; an
unsharded 17.5-min carve-out), so bureaucracy is a real cost we are actively solving for. But
OVER-COMPENSATING is a failure too: deleting a check that prevents a real failure is not
eliminating bureaucracy, it is removing a guard rail. The target is the LEAST machinery that
makes the behaviour genuinely trustworthy. So for any non-product artifact you add or remove,
say in one line WHICH FAILURE it prevents or caused (point at it happening), and whether
deleting it tomorrow would harm the PRODUCT or only the PROCESS. A lopsided ratio of
tests/guards/config around a small change is a SMELL pointing at a missing seam - sometimes
genuinely earned, in which case one line saying why is enough.

%s
""" % issue_line("")


OBJECTIVE_CACHE = "~/.pi/agent/state/objective.last"
# ⛔ A DIRECT FILE READ INHERITS NONE OF THE CACHE'S OWN GATES (2026-10-06).
# objective.py serves its cache only while (a) the file is younger than its serve window and
# (b) the cached `main=` still matches the live head. This reader opens the FILE directly, so
# it inherits NEITHER: a heartbeat that stops refreshing (logged `TICK FAILED rc=143` on
# 2026-10-06 17:52) leaves the last reading in place and every brief keeps serving it -- with
# no age attached to it. MEASURED, and it cost a dispatch cycle: a brief ordered the fleet
# "MAIN IS RED -- THIS OVERRIDES YOUR NORMAL NEXT STEP" at main=RED@c502a32b9, and by the time
# the lane acted the failed attempt (20:40:33Z) had been superseded by a successful re-run
# (20:52:17Z) and main had moved on to 8cede9c7bb. The red was TRUE when measured and FALSE
# when obeyed, and nothing in the text let a reader tell the difference. So: disclose the age,
# and never let an old reading issue an unqualified order to the whole fleet.
OBJECTIVE_FRESH_S = 900      # window within which a reading may be presented as CURRENT


def _state_age_s():
    """Seconds since the objective cache was MEASURED, or None if unreadable.

    Line 1 is written only on a real measurement, so it carries the age of the READING (not
    of the file) -- which is exactly what a reader needs and what was missing.
    """
    from datetime import datetime, timezone
    try:
        with open(os.path.expanduser(OBJECTIVE_CACHE)) as fh:
            first = fh.readline().strip()
        dt = datetime.fromisoformat(first.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return max(0.0, (datetime.now(timezone.utc) - dt).total_seconds())
    except Exception:
        return None


def objective_line() -> str:
    """The owner's objective + live state, read from objective.py's cache (ZERO API cost).

    objective.py self-caches and the heartbeat refreshes it, so every nudge reads the file
    for free. A nudge that names the objective is the difference between "go find work" and
    "go find work that drains the queue" -- and the state also tells the lane when MAIN IS
    RED, which is the one condition no lane can fix from inside its own worktree.

    The numbers in the state line are INDICATORS (queue depth, main health, CI critical
    path), not pass/fail targets: the owner's ruling (#6792) is that the objective is
    qualitative, and CI time in particular is a guideline. `waiting < 10` is the one real
    target, and it is the queue depth itself.

    `state_age=` is appended so a reading can never again be obeyed as if it were current.
    """
    line = ""
    try:
        with open(os.path.expanduser(OBJECTIVE_CACHE)) as fh:
            for ln in fh:
                ln = ln.strip()
                if ln.startswith("OBJECTIVE "):
                    line = ln
                    break
    except Exception:
        return ""
    if not line:
        return ""
    age = _state_age_s()
    return line + (" state_age=%dm" % int(age // 60) if age is not None else " state_age=?")


def main_red_directive() -> str:
    """Make a red main OVERRIDE the lane's own next step, not just appear in its nudge.

    Without this the nudge only INFORMS: a lane reads 'main=RED' and still works its own
    backlog, while nothing can merge. The measured cost of that on 2026-09-29 was hours
    of lane work that could not land. The hedge matters as much as the directive -- telling
    every idle lane to fix main would put five lanes on one file, so it explicitly defers
    to whoever already holds it.
    """
    if "VERDICT=FIX-MAIN" not in objective_line():
        return ""
    age = _state_age_s()
    if age is not None and age > OBJECTIVE_FRESH_S:
        return (
            "\n⚠️ A CACHED READING (age ~%dm) REPORTS main=RED — RE-VERIFY BEFORE PARKING ANY WORK.\n"
            "This reader opens the objective cache directly, so it inherits neither the cache's serve\n"
            "window nor its head-liveness check, and a red can clear inside the reading's own age (a\n"
            "successful re-run supersedes the failed attempt; a merge moves the head). Re-measure at\n"
            "the live head first — `objective.py --json`, or the check-runs on `git rev-parse\n"
            "origin/main` — and if main is green, carry on with your lane's own next item. Do not park\n"
            "work on a reading this old, and do not report it as current either.\n" % (age // 60)
        )
    return (
        "\n⛔ MAIN IS RED — THIS OVERRIDES YOUR NORMAL NEXT STEP. Nothing can merge while the\n"
        "required gate is red on main, so the highest-leverage work in the fleet is the FIX, not\n"
        "your lane's own backlog. FIRST check whether it is already held: look for an open PR\n"
        "touching the failing job's files, and for a lane whose last message names it. If nobody\n"
        "holds it, that IS your next item — read the failing job log on the sha in CURRENT STATE\n"
        "above, name the failing test, and fix the cause. If it IS held, do NOT duplicate it;\n"
        "take the highest-ranked unheld item instead and say which lane holds the fix.\n"
        "If you hold IN-FLIGHT merge/batch probes cut against this red main (branches testing a\n"
        "group of PRs on the red base), PARK them: they cannot land while main is red, and their\n"
        "queued runs spend the runner capacity the fix's required checks are waiting for. Measured\n"
        "2026-09-29: two such probes held ~24 of ~20-25 available job slots while the one-line fix\n"
        "sat with four required checks QUEUED, so the probes starved the very fix that would have\n"
        "let them land. Re-cut them once main is green -- do not delete the work.\n"
    )


def gh_blocked_directive() -> str:
    """GitHub's REST API is refusing the WHOLE fleet -- redirect lanes, never let them retry.

    WHY THIS EXISTS (measured 2026-09-29 05:00 UTC): 27 lanes plus the orchestrator share ONE
    GitHub account, so all REST calls draw on one budget. The fleet hit GitHub's SECONDARY
    (burst) limit -- invisible in `gh api rate_limit`, which still reported core 5000/5000 --
    and every `gh` call began failing with "API rate limit exceeded for user ID 81560491".
    The trap is that a secondary limit is RESET by continued requests: my own retries at t+45s,
    +75s and +105s each kept it alive. So the directive must be explicit that retrying is the
    harm, and it must name what still works -- the git protocol is untouched (fetch, rebase,
    push, ls-remote all returned rc=0 while every gh call failed), which is exactly the work
    the conflict slices need. Without this, GH-BLOCKED reads as "cannot work" and the fleet
    both stalls AND hammers the limit it is waiting on.
    """
    if "gh=RATE-LIMITED" not in objective_line():
        return ""
    return (
        "\n\u26d4 GITHUB IS RATE-LIMITING THE WHOLE FLEET \u2014 DO NOT RETRY `gh` IN A LOOP.\n"
        "All lanes share one account, so the calls are ONE budget, and a tight retry RESETS the\n"
        "cooldown \u2014 retrying is the harm, not the wait. The GIT protocol is NOT affected: fetch,\n"
        "rebase, push and ls-remote all still work. So do LOCAL work while this lasts \u2014 rebase,\n"
        "resolve conflicts, run tests \u2014 and do not poll PR or check state. Only a LAND needs the\n"
        "API, and the API will be there when it is done.\n"
    )


NEXT_WORK_NUDGE = """[ORCHESTRATOR — automatic; no reply needed unless it changes what you do]
THE OBJECTIVE (owner ruling #6792): DRAIN THE PR BACKLOG — land all the good work without
discarding useful work — and have a merge system fast and safe enough that this does not recur.
CI speed is a KEY COMPONENT of that, not the objective: the <10min figure is a GUIDELINE, not a
pass/fail target, and it must not outrank draining the queue.
CURRENT STATE: """ + (objective_line() or "objective.py has not run yet; the heartbeat refreshes it") + main_red_directive() + gh_blocked_directive() + """
You ended cleanly with nothing left in your lane. Do NOT idle — and do not invent work either.

1. READ THE MAP: the CI-and-merge overview is the Tortoise graph
   (`docker://:@127.0.0.1:16379/tortoise`), entered via the graph comment on #4844 — read it
   first, then the PRIORITY STACK (restated on #6134).
   ⚠️ PIN THE IPv4 LOOPBACK: `localhost` resolves `::1` FIRST on this box and port 16379 has a
   SECOND, near-empty FalkorDB there, so `localhost:16379` silently reads/writes the wrong graph
   (tortoise #6666 — the P0 that looked like data loss). `127.0.0.1` is the canonical instance.
2. TAKE THE HIGHEST-RANKED ITEM NOBODY HOLDS. Ownership lives in the graph plus open PRs and
   branches, NEVER in what a pane claims — including yours. Read the ranking from the graph
   (step 1); do NOT trust any list written here. This brief once HARD-CODED one ("the three
   live streams right now", 11 issue numbers) and when it was finally checked 6 of the 11
   were already CLOSED or MERGED — including one that was not a CI issue at all. A stale list
   is worse than none: it sends a lane to dead work AND it contradicts step 1, which is the
   authority. So there is no list here by design. If you want one, read it from the graph.
3. COLLISION PRE-FLIGHT and it must exit 0: `python3 tools/collision_preflight.py <N> --repo .`
   exit 1 = someone holds it, take the next; exit 2 = unverified, do NOT start on a guess.
4. CLAIM IT: assignee plus a one-line claim comment. Then work it to a PR.
5. NURTURE THE MAP: write back every finding as a point carrying its NUMBER, wired to the cause it
   bears on; if it contradicts a node, wire refutes and supersede it. A finding left in your
   session dies with it, and the next lane re-derives it.

PROCESS WEIGHT — a nudge, not a rule: we want LESS bureaucracy, not more. Where a root-cause fix
makes process unnecessary, DELETING it is a good outcome — report the removal as a deliverable.
Do not over-correct: removing verification that prevents a real observed failure is not
simplification, it is removing a guard rail. Evidence decides, not the count.

If nothing is unheld and unblocked, say so in ONE line and stop.

%s
""" % issue_line("")


def build_message(kind: str, label: str) -> str:
    if kind == "question_no_protocol":
        body = PROTOCOL_NUDGE
    elif kind == "idle_next_work":
        body = NEXT_WORK_NUDGE
    else:
        body = NO_PAUSE_NUDGE
    return body.replace(issue_line(""), issue_line(label))


# ── THE SEND-BOUNDARY GUARD ───────────────────────────────────────────────────
# `idle_next_work` is the ONE nudge in this file that ASSERTS the lane has nothing
# in flight; every other kind queues a continuation to a lane we believe is working,
# where queueing is the intended behaviour. So only this kind must be re-verified.
#
# WHY A SECOND CHECK IS NEEDED AT ALL: `st` is a REAL `lane-status.py --json` read
# (line ~770), so the verdict is not a stored snapshot -- but that ONE read costs
# ~88s, and the loop then makes a JEV call per lane BEFORE it reaches the send. A
# lane's verdict is therefore minutes old by the time its own nudge fires, and the
# classifier's own warning applies: "a lane running a long tool call writes nothing
# until it returns", so a lane that started a test suite after the snapshot still
# reads DONE-IDLE. That is exactly the 2026-10-01 incident -- a lane ACTIVELY
# WORKING was sidetracked -- just through this door instead of the dispatcher's.
#
# The fix reuses the proven guard rather than adding a second idle heuristic: ONE
# implementation of "is this lane consumable right now", used by every door. On an
# unestablished answer it WITHHOLDS (exit != 0), and it writes no marker, so the lane
# is simply re-considered on the next tick -- a nudge is never worth a sidetrack.
def consumable_now(ws: str, lane: str) -> tuple[bool, str]:
    guard = os.environ.get(
        "TURN_CLASSIFY_GUARD",
        os.path.join(HOME, ".pi", "agent", "scripts", "lane-guard.py"),
    )
    if not os.path.exists(guard):
        return False, "guard absent (%s) -- refusing to assert idleness" % guard
    try:
        rc, out = sh([
            "/usr/bin/python3", guard,
            "--ws", ws, "--label", lane,
        ], timeout=90)
    except Exception as exc:                                     # noqa: BLE001
        return False, "guard failed: %s" % exc
    return rc == 0, " ".join((out or "").split())[:160]


_CMUX_PAYLOAD_CACHE = None


def _load_cmux_payload():
    """Load `scripts/lib/cmux_payload.py` (repo-first, then $AGENT_INFRA_PATH, then farmed $SCRIPTS)."""
    global _CMUX_PAYLOAD_CACHE
    import importlib.util
    candidates = [os.path.join(_HERE, "lib", "cmux_payload.py")]
    infra = os.environ.get("AGENT_INFRA_PATH", "")
    if infra:
        candidates.append(os.path.join(infra, "scripts", "lib", "cmux_payload.py"))
    candidates.append(os.path.join(SCRIPTS, "lib", "cmux_payload.py"))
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


def send(lane: str, ws: str, msg: str, f: str | None,
         before_size: int | None, dry: bool) -> str:
    if dry:
        return "WOULD-SEND"
    # ── DELIVERY MECHANISM (#1187 / #4881) ────────────────────────────────────
    # Route through scripts/lib/cmux_payload.py deliver_verified (not
    # tools/cmux_dispatch.py's 180s free-composer gate), failing closed on any
    # verdict other than VERIFIED. Raw queueing send runs only when the checker
    # is unavailable (NO-USABLE-CHECKER), certified only by wait_for_landing.
    mod = _load_cmux_payload()
    if mod is not None:
        vtimeout = mod.resolve_verify_timeout(
            "TURN_CLASSIFY_VERIFY_TIMEOUT", max(LAND_TIMEOUT_S, mod.DEFAULT_VERIFY_TIMEOUT_S), 180.0
        )
        verdict, diag = mod.deliver_verified(
            ws, msg, timeout_s=vtimeout, session_file=f, session_base=before_size
        )
        verdict = verdict or "NO-VERDICT"
        if verdict == "VERIFIED":
            return f"SENT (verdict=VERIFIED){diag}"
        if verdict in ("PANE_ONLY", "SUBMIT_FAILED"):
            return f"NOT-SUBMITTED (verdict={verdict}){diag}"
        return f"UNVERIFIED (verdict={verdict}){diag}"
    flat = " ".join(msg.split())
    rc, out = sh(["cmux", "send", "--workspace", ws, flat + "\n"], timeout=45)
    landed = bool(f) and wait_for_landing(f, before_size)
    if landed:
        return "SENT (checker unavailable; transcript confirms)"
    return "UNVERIFIED (verdict=NO-USABLE-CHECKER) rc=%d %s" % (
        rc, " ".join((out or "").split())[:140])


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--lane", help="classify only this lane (testing)")
    ap.add_argument("--print-turn", action="store_true",
                    help="print the extracted turn text and exit")
    a = ap.parse_args(argv)

    if os.path.exists(KILL):
        log("SKIP kill file present")
        return 0
    if not a.dry_run:
        try:
            os.makedirs(STATE, exist_ok=True)
            lk = open(LOCK, "w")
            fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except Exception:                                        # noqa: BLE001
            log("SKIP lock held")
            return 0

    # ⛔ THE REGISTRY IS READ FIRST SO THE QUESTION SCAN CAN BE BOUNDED BY IT. Checking
    # whether each bounced issue's label is still current costs one timeline read; an
    # issue whose lane is not in the registry cannot influence `used_protocol` (that set is
    # only consulted for rows below), so asking about it is pure spend. Measured
    # 2026-10-29: 26 open issues carried `question-bounced`, of which only a handful named
    # a live lane. Nothing else about the order changes: `holds` is still resolved before
    # any lane is classified.
    rows = registry()
    if a.lane:
        rows = [r for r in rows if r["lane"] == a.lane]
    if not rows:
        log("no lanes to classify")
        return 0

    # A failing question scan must NOT read as "no questions" — it makes every
    # lane look like it never used the protocol, which would nudge healthy lanes.
    holds, scan_ok = lanes_with_open_question({r.get("issue_label") for r in rows})
    if not scan_ok:
        log("SKIP question scan incomplete — refusing to classify (fail closed)")
        return 0
    if holds:
        log("protocol used (queued): " + ", ".join(sorted(holds)))

    # One lane-status sample gives sid/size/verdict for every lane at once.
    # TIMEOUT 180s -> 75s (2026-10-05). The parent is bounded to ~150s by the pass
    # (`slack()`), so a 180s child could only ever be KILLED BY ITS OWN PARENT'S DEATH --
    # measured as `STALL turn-classify.py exceeded 150s` on every pass. A subprocess must
    # never outlive the bound of the thing that waits for it: on timeout the fallback is to
    # return without classifying, which withholds a nudge rather than sending a blind one.
    rc, out = sh(["/usr/bin/python3", f"{SCRIPTS}/lane-status.py",
                  "--json", "--sample", "0"], timeout=75)
    if rc != 0:
        log(f"ERR lane-status rc={rc}")
        return 0
    try:
        live = {r["lane"]: r for r in json.loads(out)}
    except Exception:                                            # noqa: BLE001
        log("ERR lane-status was not JSON")
        return 0

    sent = 0
    for r in rows:
        lane = r["lane"]
        st = live.get(lane) or {}
        sid, size = st.get("sid"), st.get("size")
        f = st.get("file")

        # ⛔ A LANE WAITING ON A CHILD HAS NOT STOPPED. Measured on the first dry
        # run: `1 Capture`, `2a` and `2b` all read `stopped_with_work_left` while
        # each had a child in flight -- three messages that would have been wrong.
        # A turn that ends because the lane dispatched work and is waiting is the
        # healthy case, and the standing rule is explicit: do not message a lane
        # whose child is still writing. A *parked* child is the reaper's problem,
        # not a nudge's.
        if st.get("child"):
            cage = (st.get("child") or {}).get("age")
            # A LIVE child is bounded by the harness's own ~25-minute in-flight
            # limit. Past that bound the child is DEAD -- the harness killed it --
            # and its call simply never received a result, so the pending record
            # can never clear by itself. Measured 2026-09-27: lanes were skipped
            # with "child in flight (age 19258s / 20224s)" -- 5.4 and 5.6 HOURS --
            # which disabled auto-continue for every lane that had EVER dispatched
            # a child, and is why lanes sat quiet for 11-15 hours while this
            # classifier ran clean every 5 minutes. A dead child is not a wait.
            if cage is not None and cage > CHILD_LIVE_MAX_S:
                log(f"STALE-CHILD {lane}: child age {cage}s > {CHILD_LIVE_MAX_S}s -- the "
                    f"harness killed it, so the lane is STOPPED, not waiting; classifying")
            else:
                log(f"SKIP {lane}: child in flight (age {cage}s) -- not stopped")
                continue
        # The signal lane-status cannot see: work running UNDER this lane's own
        # directory, detached or in a nested workspace. Without this, a lane at
        # five concurrent workstreams reads `DONE-IDLE` and gets told to continue.
        #
        # SCOPED TO A LANE IN ITS OWN WORKTREE, because a prefix rule is only true
        # there. Measured: `4a` sits in the MAIN checkout and so "contains" 22 live
        # pi processes that belong to other lanes -- a lane does not own other
        # lanes' worktrees. A lane under `.../.worktrees/<x>` does own what is under
        # it (measured: `7 Instrumentation` -> 13 live pi, its five workstreams).
        #
        # RESIDUAL, stated rather than hidden: a lane that launches detached
        # children OUTSIDE its root stays invisible here. Measured: `3 Onboarding`
        # runs three `nohup pi -p` children in `/private/tmp/b3-*` and reports 0.
        # It declares them itself in `/tmp/b3-<issue>.pid`, which is the field a
        # future detector should read (agent-infra #1478) rather than infer.
        cwd = lane_cwd(f)
        if cwd and "/.worktrees/" in cwd:
            nested = live_nested_pi(cwd)
            if nested:
                log(f"SKIP {lane}: {len(nested)} live pi process(es) under its own "
                    f"root (nested/detached) -- not stopped")
                continue
        if st.get("verdict") in ("EMPTY", "UNBOUND"):
            # Not "the lane is dead" -- the pane provides no session binding, so
            # this lane cannot be attributed and therefore cannot be messaged.
            # Stated as unattributable so a live lane is never dismissed as absent.
            log(f"SKIP {lane}: session unattributable (no cmux resume binding)")
            continue
        # ── BUSY VERDICTS ARE DECIDED BY lane-status, NOT BY AN LLM ────────────
        # A lane mid-turn or mid-tool has not stopped, so spending a classifier call
        # to have it tell us so is pure waste -- and it is not merely waste, it is
        # MISINFORMATION. The decline is logged as `stopped_with_work_left at
        # confidence 0.4x -- unknown, not acting`, which reads in the log like a stuck
        # lane that needs rescue. Measured 2026-09-28: that exact line is why `4a` and
        # `8 Hosted` were reported as needing rescue when BOTH WERE WORKING -- 4a was
        # running a 10-minute `sleep 600` CI poll on PR #5287 (verdict LONG-TOOL), and
        # 8 Hosted was waiting on a LIVE VGATE child under
        # `.worktrees/fix/6144-required-set-sync` (verdict WAITING-CHILD, child 548s with
        # a writing transcript and a live pid). The verdict is authoritative for
        # liveness; the classifier is only needed for the turn's INTENT. Pay it only then.
        #
        # ⛔ AND THE SET IS CLOSED (#1867 re-review). `UNATTRIBUTED-WORKING` -- proven CPU progress
        # in the lane's own directory with an unattributable binding -- belonged here and was not
        # here, so this consumer still messaged exactly the lane it was minted to protect. See
        # BUSY_VERDICTS: the busy/proceeds pair partitions lane-status's published verdicts, and a
        # test asserts that partition, so the next new verdict cannot arrive as "not busy".
        if (st.get("verdict") or "").upper() in BUSY_VERDICTS:
            log(f"SKIP {lane}: verdict {st.get('verdict')} -- busy, not stopped "
                f"(no classifier call)")
            continue
        if not f:
            f = session_file_for(sid)
        if not f or not os.path.exists(f):
            continue
        if not sid or size is None:
            continue

        m = read_marker(lane)

        # ── STRUCTURAL IDLE PATH ──────────────────────────────────────────────
        # A lane with NO work of its own is the lane best placed to pull the next item
        # from the shared priority stack, and that is a STRUCTURAL fact rather than a
        # reading of its prose: no WIP verdict, no LIVE child (the block above already
        # continued on one), no nested or detached pi under its own root (also above).
        # So it is deliberately NOT routed through Jev or MIN_CONFIDENCE.
        #
        # MEASURED 2026-09-28 14:26 -- the reason this path exists. Every idle lane was
        # classified `stopped_with_work_left` at confidence 0.39-0.51, below the 0.60
        # gate, so the nudger logged "unknown, not acting" and declined EVERY time.
        # #6160 was filed and then sat with no assignee and zero comments while three
        # lanes read DONE-IDLE. A structural fact routed through an LLM confidence gate
        # is a structural fact that gets dropped.
        #
        # SECOND, INDEPENDENT BLOCK on exactly those lanes: the claimed-turn skip below
        # examines a lane ONCE PER TURN. An idle lane produces no new turn, so once its
        # last turn was claimed (as a no-action `finished_the_work`) it was never looked
        # at again -- permanent silence by construction. This path therefore runs BEFORE
        # that skip and gates on TIME, not on turn identity.
        verdict = (st.get("verdict") or "").upper()
        if verdict in ("DONE-IDLE", "WIP-IDLE") and lane not in NEVER_NUDGE:
            # The cooldown must key on the last NEXT-WORK nudge, not on the last claim
            # of ANY kind. `m` is a single per-lane marker overwritten by every decision,
            # including a no-action one -- so keying on `m.last` alone suppressed the
            # nudge for a full hour from an unrelated event. Measured 2026-09-28 14:29:
            # `3 Onboarding` (DONE-IDLE) logged "next-work nudge within 3600s" on its
            # FIRST eligible tick, because a no-action claim minutes earlier had set the
            # marker. Gate on the verdict that means "we sent this lane to look for work".
            last_idle = int(m.get("last") or 0) if m.get("verdict") == "idle_next_work" else 0
            idle_gap = (IDLE_GAP_S if (m.get("acted", True)
                        or str(m.get("result") or "").startswith("NOT-SUBMITTED"))
                        else MIN_GAP_S)
            if time.time() - last_idle < idle_gap:
                log(f"SKIP {lane}: {verdict}, next-work nudge within {idle_gap}s")
                continue
            if a.dry_run:
                log(f"{lane}: {verdict} -> WOULD-SEND idle_next_work")
                continue
            if sent >= MAX_PER_TICK:
                log(f"CAP {MAX_PER_TICK}: {lane} deferred")
                break
            # RE-VERIFY AT THE SEND BOUNDARY: the verdict was sampled up to minutes
            # ago (the --json read is ~88s, then a JEV call per preceding lane).
            ok, why = consumable_now(r["ws"], lane)
            if not ok:
                log(f"{lane}: {verdict} -> WITHHELD at send boundary: {why}")
                continue                       # no marker: re-considered next tick
            msg = build_message("idle_next_work", r.get("issue_label") or "")
            result = send(lane, r["ws"], msg, f, size, False)
            after = os.path.getsize(f) if f and os.path.exists(f) else size
            verified = (result == "SENT" or result.startswith("SENT "))
            if verified:
                write_marker(lane, sid=sid, size=after, last=int(time.time()),
                             verdict="idle_next_work", acted=True, result=result)
                sent += 1
            elif result.startswith("NOT-SUBMITTED"):
                write_marker(lane, sid=sid, size=size, last=int(time.time()),
                             verdict="idle_next_work", acted=False, result=result)
            else:
                write_marker(lane, last=int(time.time()),
                             verdict="idle_next_work", acted=False, result=result)
            log(f"{lane}: {verdict} -> idle_next_work :: {result}")
            continue

        if m.get("sid") == sid and m.get("size") == size:
            continue                       # this exact turn is already claimed
        if (m.get("acted") is False
                and str(m.get("result") or "").startswith(("UNVERIFIED", "SENT-FAILED"))
                and time.time() - (m.get("last") or 0) < MIN_GAP_S):
            continue

        turn = last_turn_text(f)
        if a.print_turn:
            print(f"=== {lane} ({sid[:8]}) ===")
            print(turn[-1500:] if turn else "(no assistant text found)")
            continue
        if not turn.strip():
            log(f"NOTE {lane}: no assistant text in this turn — not claimed")
            continue

        choice, meta = jev_choice(
            f"Lane: {lane}\nIssue label: {r['issue_label'] or '(none)'}\n\n"
            f"--- the turn's final message ---\n{turn}"
        )
        if choice is None:
            # fail closed AND do not claim: turn-end.py's cruder nudge remains the
            # fallback, so a Jev outage degrades rather than going silent.
            log(f"{lane}: verdict unreadable — not claimed")
            continue

        used_protocol = r["issue_label"] in holds
        if choice == "asked_the_owner" and used_protocol:
            kind = None                    # owner's class 2 — no automation
        elif choice == "asked_the_owner":
            kind = "question_no_protocol"
        elif choice == "stopped_with_work_left":
            kind = "no_pause"
        elif choice == "finished_the_work":
            # A lane that ENDS CLEANLY is the lane best placed to pull the next item from
            # the shared priority stack. Leaving this as `kind = None` is why finished
            # lanes sat DONE-IDLE indefinitely while the graph held unclaimed work:
            # #6160 was filed and then sat with zero comments and no assignee, and three
            # lanes the heartbeat listed as DONE-IDLE never saw it.
            kind = "idle_next_work"
        else:
            kind = None                    # unclassified — no automation

        conf = meta.get("confidence")
        if kind and conf is not None and conf < MIN_CONFIDENCE:
            log(f"SKIP {lane}: {choice} at confidence {conf} < {MIN_CONFIDENCE} "
                f"(model={meta.get('model')}) "
                f"-- unknown, not acting (not claimed, so this turn stays open)")
            continue
        if kind and sent >= MAX_PER_TICK:
            log(f"CAP {MAX_PER_TICK}: {lane} deferred (model={meta.get('model')})")
            break

        # Claim the turn in BOTH cases. A "no action" decision must be recorded,
        # or turn-end.py would second-guess it with its cruder verdict.
        # A dry run claims NOTHING: claiming it would make the real pass skip this
        # turn, which is how a dry run silently disables the thing it is testing.
        if not kind:
            if not a.dry_run:
                write_marker(lane, sid=sid, size=size, last=int(time.time()),
                             verdict=choice, acted=False)
            log(f"{lane}: {choice} -> no action "
                f"(protocol={'yes' if used_protocol else 'no'}, conf={conf}, "
                f"model={meta.get('model')})")
            continue

        now = time.time()
        gap = IDLE_GAP_S if kind == "idle_next_work" else MIN_GAP_S
        if m.get("acted", True) and now - (m.get("last") or 0) < gap and m.get("verdict") == choice:
            log(f"SKIP {lane}: {kind} already sent recently "
                f"(model={meta.get('model')})")
            if not a.dry_run:
                write_marker(lane, sid=sid, size=size, last=m.get("last", now),
                             verdict=choice, acted=True)
            continue

        msg = build_message(kind, r["issue_label"])
        result = send(lane, r["ws"], msg, f, size, a.dry_run)
        after = os.path.getsize(f) if os.path.exists(f) else size
        verified = (result == "SENT" or result.startswith("SENT "))
        if not a.dry_run:
            if verified:
                write_marker(lane, sid=sid, size=after, last=int(now),
                             verdict=choice, acted=True, result=result)
                sent += 1
            elif result.startswith("NOT-SUBMITTED"):
                write_marker(lane, sid=sid, size=size, last=int(now),
                             verdict=choice, acted=False, result=result)
            else:
                write_marker(lane, last=int(now),
                             verdict=choice, acted=False, result=result)
        else:
            sent += 1
        spend = (f"cost=${meta['cost_usd']}" if "cost_usd" in meta
                 else f"tokens={meta.get('input_tokens')}/{meta.get('output_tokens')}")
        log(f"{lane}: {choice} -> {kind} :: {result} "
            f"(conf={conf}, model={meta.get('model')}, {spend})")

    if sent == 0 and not a.print_turn:
        log("OK no lane needed a message")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
