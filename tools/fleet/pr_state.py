#!/usr/bin/env python3
"""tools/fleet/pr_state.py — THE PR STATE ROUTER (agent-infra #2866).

ONE command. ONE row per open PR. ONE action per row, with a machine-readable reason.

    python3 tools/fleet/pr_state.py --repo owner/name                  # the table
    python3 tools/fleet/pr_state.py --repo owner/name --json           # the same rows
    python3 tools/fleet/pr_state.py --repo owner/name --only 1234      # one row (actor seam)
    python3 tools/fleet/pr_state.py --repo owner/name --suppress       # cancel queued CI on
    python3 tools/fleet/pr_state.py --repo owner/name --suppress --terminal-only   # MERGED/CLOSED arm
    python3 tools/fleet/pr_state.py --repo owner/name --cancelled      # what was cancelled + re-trigger
    python3 tools/fleet/pr_state.py --repo owner/name --suppress --dry-run

WHY IT EXISTS (#2866, measured 2026-10-26 on daniel-ospina/tortoise)
--------------------------------------------------------------------
A 30-PR backlog was triaged BY HAND into ready / needs-review / conflicting / red. That
classification decides what the whole fleet does next, and it was a throwaway script:

    100 queued CI runs, ~19 of them on PRs that could not merge (unreviewed or conflicting);
    7 fully merge-ready PRs idle behind them; 5 runners online of 16 advertised.

Each actor already knows a slice — `admin-merge.sh` merges one PR safely, `pr-doctor.py` pushes a
fix, `refresh-candidates.sh` picks issues, `record-review.sh` binds an attestation to a sha,
`pr-sickness.sh` selects red PRs, `collision_preflight.py` says who holds an issue — and NONE of
them answers "what does this PR need next, and should anything be running for it right now". So
"do not spend CI on a head that cannot merge" has no home, and the fleet substitutes volume: run
everything, cancel later.

WHAT IT IS NOT
--------------
* It never merges. `LAND` means "the rail may run", never "merge unseen".
* It never calls `record-review.sh` to write a record (it calls `--print-diff-hash`, the READ-ONLY
  seam `record-review.sh` documents for exactly this comparison).
* It never cancels a RUNNING job. Suppression cancels only runs whose status is re-read as
  `queued` at the moment of the cancel; every cancelled id is recorded so re-trigger is mechanical.
* It is not a second landing path: `admin-merge.sh` is the only merge path and is untouched.

THE VERDICT IS BY POLARITY, ON THE NEWEST ATTEMPT PER GROUP (#2866 non-negotiable)
---------------------------------------------------------------------------------
Groups are `(app.slug, workflow, job name)`. The workflow is NOT in a check-run payload, so it is
resolved from `details_url` (`…/actions/runs/<run>/job/<job>`) through the head's run listing; a run
the listing cannot name becomes its OWN group (`?unknown:<run>`) — an unresolvable workflow must
never merge two workflows into one group. Newest attempt wins by check-run **id** (GitHub keeps every
attempt and a re-run ADDS a row, so one commit can carry the same job both `failure` and `success`):

    green      success | neutral | skipped
    non-red    cancelled | stale          ← ⛔ NOT failures. Most "red PRs" measured on 2026-10-26
                                            were cancelled runs; treating one as a failure spends a
                                            fixer and a fresh CI pass on a healthy head.
    in flight  queued | in_progress | waiting | requested | pending
    RED        everything else — including a conclusion GitHub has not documented and a null one

An EMPTY surface is `NOREAD`, never green: a missing check is not a passing one.

THE ONE ACTION PER ROW, IN PRECEDENCE ORDER
-------------------------------------------
    CLOSE-STALE          changed_files == 0 — the diff is gone; nothing to run, nothing to merge
    WAIT:draft           a draft PR cannot merge, so nothing it runs can make it mergeable
    REPAIR-CONFLICT      mergeable == CONFLICTING — no CI result can matter until the branch has main
    FIX-RED              a real red attributable to this tree — run the FAILING job, not the suite
    RERUN-FLAKE          the same group passed on an EARLIER attempt at this SAME head — `rerun --failed`
    WAIT:inherited-red   the same (app, workflow, job) is red at main's head — a fixer cannot fix it
    REVIEW               nothing at this head to approve (see FIDELITY)
    WAIT:attested-elsewhere  an attestation is on the PR body but not in this box's store
    WAIT:owes-review     the record is at another head and the reviewed DIFF changed
    WAIT:diff-unreadable the record is at another head and the live diff could not be READ (retry)
    WAIT:in-flight       no red, ≥1 group running — it becomes an answer on its own; do not touch it
    WAIT:no-check-surface  the surface could not be read or carries no groups — never "green"
    WAIT:mergeable-unknown  GitHub has not computed mergeability yet
    WAIT:authority-unreadable  branch protection unreadable, so "is review required" is unknown
    LAND                 attested at this head (or carried — below) + mergeable + no real red

FIDELITY: `attested_sha == head_sha`, AND THE CONTRADICTION TEST THAT RESHAPED IT
---------------------------------------------------------------------------------
The issue's literal rule is "LAND requires attested_sha == head_sha; a mismatch is a refusal".
Taken literally it CONTRADICTS A RECORDED DECISION: the review gate deliberately CARRIES a record
across a moved head when the reviewed diff is byte-identical (`extensions/review-enforcer/index.ts`
— the `carried` arm; `record-review.sh --check-carry`; issues #1351/#1690/#2982/#2349). A rule that
refused every moved head would false-block every legitimate carry and reopen that decision through
a side door, so this module implements the DECISION, not the literal wording:

    at-head        attested_sha == head_sha                          → LAND eligible
    carried        head moved, record.diff_sha256 == the live diff    → LAND eligible (as the gate does)
    owes-review    head moved, the diff differs (or has no digest)    → WAIT, the two shas printed
    diff-unreadable  the comparison could not be made                 → WAIT: RETRY, never re-review

`owes-review` is #10104 exactly: PR tortoise #10104 merged at `f66d56949` while its review was
written at `f46cc23ee`. Benign there (the diff carried), and the same row would have shown the
mismatch BEFORE anyone spent a merge attempt on it.

SUPPRESSION (the policy that actually saves the CI) — TWO ARMS
---------------------------------------------------------------
ARM 1, `head-about-to-change`. A row in `REVIEW`, `REPAIR-CONFLICT` or `FIX-RED` has a head that is
ABOUT TO CHANGE, so its queued runs are cancelled before they are spent. Nothing in flight is ever
cancelled (`status == queued` re-read per run, immediately before the cancel — a stale reading must
not cancel a job that has started). Every cancelled run is written to an append-only JSONL ledger with
repo, PR, head, run id, workflow and the action that justified it, and `--cancelled` prints those rows
WITH the re-trigger command for each. Re-trigger is otherwise automatic: a push starts the new head's
runs.

ARM 2, `terminal` (the MERGED/CLOSED arm, #2866). The population ARM 1 cannot even see: a queued run
whose branch has NO OPEN PR at all. Measured on daniel-ospina/tortoise 2026-12-04 — 142 queued runs,
**75 on MERGED PRs**, 15 on superseded heads, 37 current, 12 on main, 3 unmatched: ≈63% could gate
nothing. `scripts/ci-queue-hygiene.sh` (the supersession reader) deliberately KEEPS the no-open-PR
population — absence of an open PR is not evidence of death — and `read_prs` above is an OPEN-PR
listing, so ARM 1's per-row loop never reaches those runs at all. The missing arm is therefore a
DIFFERENT, STRONGER premise, not a loosened one:

    a queued run is dead when (head repository full name, branch) resolves to a PR that is
    AFFIRMATIVELY MERGED or CLOSED — a terminal PR has no live head, so no one can ever read
    the run's conclusion.

**The reader that owns this arm is THIS MODULE** (farmed in `fleet_tools`, so it exists on the boxes);
`scripts/ci-queue-hygiene.sh` stays the supersession reader for open PRs and its header says so
rather than silently diverging. No third queue reader is added.

Every refusal in ARM 1 is kept verbatim and ARM 2 adds its own, all in the cancel-nothing direction:

    default branch (main)     never touched — main validates what shipped (python-ci.yml:126)
    in_progress               never touched — the queue read is `status=queued` and every cancel
                              re-reads the run, so a started job escapes (measurement-artifact rule)
    open PR on the branch     the open arm owns it (current head, the keyed branch, or the bare branch
                              name of any open PR — the last is the fallback that keeps the abstention
                              when `headRepository` is absent)
    not this PR's head AND
    created after the close   ⛔ A TERMINAL PR PROVES A *BRANCH NAME* DEAD, NOT A RUN. Branch names are
                              reusable (`staging`, `release/2.0`, `fix/x`), so a queued run from a
                              PUSH AFTER the merge/close, on a head that is not the PR's head, is
                              fresh work with no PR yet: KEEP it. A run is covered only when its head
                              IS the PR's head, or when it PREDATES the close. (An unreadable
                              created_at keeps the run — the class cannot be excluded.)
    fork head repository      not ours to judge (the supersession reader's standing refusal)
    unkeyable key             no branch, no head repository, or a name that is not exactly owner/name
    no PR in ANY state        KEEP — absence of a PR is not evidence of death (`refs/pull/<N>/head|merge`
                              is the exception that proves the rule: that ref IS PR N's own ref, so
                              it is read by number — one PR, no filter, no collision — and the same
                              terminal test applies)
    key collision             the REST `head=owner:ref` filter is OWNER-scoped, so a same-owner fork
                              (o/r vs o/r-fork) matches it; a returned PR whose head repository is not
                              EXACTLY the run's, or whose head ref is not exactly the branch, is
                              dropped — never aliased onto the key
    a full/`unreadable` read  a closed-PR read that fails, or returns a full page (possibly
                              truncated), proves nothing for that branch: KEEP it
    population incomplete     with `--only`, or when the open-PR listing may be truncated (`--limit`
                              rows returned), a SUPERSEDED head of an unlisted open PR would look
                              terminal — so the arm is DISABLED and says why
    workflow_dispatch         a human deliberately started it; cancelling that intent is the
                              over-block direction, so it is kept (narrower than the owner's rule,
                              in the safe direction)
    grace window              a PR closed seconds ago — a merge that is still finishing is not a
                              supersession yet (`PR_STATE_TERMINAL_GRACE_S`, default 300)

⛔ NEVER RE-TRIGGER A TERMINAL RUN. Its PR is merged or closed, so `gh run rerun` would only re-spend
a runner on a conclusion nobody can read (and #14658: re-running a stale run cancels the live head's
run). Ledger rows from this arm therefore carry `arm="terminal"`, the proving PR number and its
state, and `--cancelled` prints NO re-trigger command for them.

Exit codes: 0 the table was produced (whatever it decided); 2 the pass could not be made (the PR
listing, the queue, or the authority could not be read — an unreadable read is never "nothing to
do"; and a DISABLED terminal arm is not "nothing to cancel"). `--suppress` returns 2 when the cancel
pass could not be completed.

Environment seams (all optional; tests drive them):
    PR_STATE_GH        the gh binary (default `gh`)
    PR_STATE_REVIEWS   the review store (default `~/.pi/agent/reviews`)
    PR_STATE_RECORD_SH record-review.sh, for `--print-diff-hash` (default: resolved beside this tree)
    PR_STATE_LEDGER    the suppression ledger (default `${O:-$HOME/orchestrator}/state/pr-state-suppressed.jsonl`)
    PR_STATE_TERMINAL_GRACE_S  the MERGED/CLOSED arm's grace window in seconds (default 300)
    PR_STATE_TERMINAL_LIMIT    the most distinct branches the terminal arm will read (default 200)
    PR_STATE_QUEUE_PAGES       the most pages of 100 queued runs the inventory read will take
                               (default 10 = 1000 runs). A queue LARGER than that is a FAILED read, not
                               a partial one: the pass reports `?`, cancels nothing and exits 2, and the
                               refusal names this knob as the remedy.
    REVIEW_GATE        the review-gate check name (default `ai-review-gate`)
"""

from __future__ import annotations

import calendar
import json
import os
import re
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import quote

# ── the ONE polarity (#2866). Nothing below may re-decide a conclusion. ───────────────────────
GREEN = frozenset({"success", "neutral", "skipped"})
NONRED = GREEN | {"cancelled", "stale"}
IN_FLIGHT = frozenset({"queued", "in_progress", "waiting", "requested", "pending"})

# The three actions whose head is about to change, so their queued CI is spent for nothing.
SUPPRESS_ACTIONS = frozenset({"REVIEW", "REPAIR-CONFLICT", "FIX-RED"})

# The terminal arm's ledger tag (#2866): a run cancelled BECAUSE ITS PR IS MERGED/CLOSED. It is never
# re-triggered, so `--cancelled` prints no command for a row carrying it.
TERMINAL_ARM = "terminal"
DEFAULT_TERMINAL_GRACE_S = 300
DEFAULT_TERMINAL_LIMIT = 200

# An `owner/name` that is EXACTLY that — the supersession reader's key discipline. A name with a
# second `/` could print the same `repo`+`/`+`branch` key as another repository's branch.
OWNER_NAME = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")

FULL_SHA = re.compile(r"^[0-9a-f]{40}$")
HEX64 = re.compile(r"^[0-9a-f]{64}$")
DETAILS_RUN = re.compile(r"/actions/runs/(\d+)")
# `refs/pull/<N>/head|merge` — GitHub's own per-PR refs. The PR number is IN the ref, so this key is
# unique to that PR by construction (a same-owner fork cannot collide with it).
PULL_REF = re.compile(r"^refs/pull/(\d+)/(?:head|merge)$")
MARKER = re.compile(
    r"review recorded: reviews/(\d+)\.json verdict=(?P<verdict>[a-z][a-z-]*) @ "
    r"(?P<sha>[0-9a-f]{7,40})(?: diff=(?P<diff>[0-9a-f]{64}))?"
)

DEFAULT_REVIEW_GATE = "ai-review-gate"


def env(name: str) -> str:
    return (os.environ.get(name) or "").strip()


def gh_bin() -> str:
    return env("PR_STATE_GH") or "gh"


# ══════════════════════════════════════════════════════════════════════════════════════════════
# PURE CORE — every function here is a decision over evidence, and every one is mutation-pinned in
# pr_state.test.py. No network, no filesystem, no clock.
# ══════════════════════════════════════════════════════════════════════════════════════════════


def verdict(rows):
    """The check-run verdict: RED | WAIT | GREEN | NOREAD, plus the groups behind it.

    `rows` are dicts with app / workflow / job / status / conclusion / id / run. Grouping is
    (app, workflow, job) — a workflow that cannot be resolved keeps its own group via its run id —
    and the newest attempt per group wins by check-run id.
    """
    groups = {}
    for r in rows:
        run = str(r.get("run") or "")
        workflow = (r.get("workflow") or "").strip() or ("?unknown:%s" % run if run else "?unknown")
        key = ((r.get("app") or "").strip(), workflow, (r.get("job") or "").strip())
        try:
            cid = int(r.get("id") or 0)
        except (TypeError, ValueError):
            cid = 0
        g = groups.get(key)
        if g is None:
            groups[key] = {"key": key, "id": cid, "status": (r.get("status") or "").strip().lower(),
                           "conclusion": (r.get("conclusion") or "").strip().lower(),
                           "run": run, "attempts": 1,
                           "passing_attempt": (r.get("conclusion") or "").strip().lower() in GREEN,
                           "passing_status": (r.get("status") or "").strip().lower() in IN_FLIGHT}
        else:
            g["attempts"] += 1
            concl = (r.get("conclusion") or "").strip().lower()
            # ⛔ GREEN, NOT NONRED. `passing_attempt` is the evidence RERUN-FLAKE spends CI on, and
            # the claim it prints is "PASSED on an earlier attempt at this same head". A cancelled or
            # stale attempt is non-red for the VERDICT (it must never count as a failure) but it is
            # not a pass: a group whose only other attempt was cancelled has never been shown to
            # work, so re-running it is a guess dressed as evidence — and both consumers act on that
            # answer (the fixer declines the head, the lander exits 11 instead of spending a FIX).
            if concl in GREEN:
                g["passing_attempt"] = True
            if cid >= g["id"]:
                g.update({"id": cid, "status": (r.get("status") or "").strip().lower(),
                          "conclusion": concl, "run": run})

    if not groups:
        return {"verdict": "NOREAD", "groups": 0, "red": [], "in_flight": 0,
                "reason": "empty surface (no check groups) — a missing check is not green"}

    red, in_flight = [], 0
    for g in groups.values():
        if g["status"] in IN_FLIGHT:
            in_flight += 1
            continue
        if g["conclusion"] in NONRED:
            continue
        # ⛔ ANY OTHER CONCLUSION IS RED — including a null one and one GitHub has not documented.
        red.append({
            "group": "/".join(p for p in g["key"][1:] if p),
            "app": g["key"][0], "workflow": g["key"][1], "job": g["key"][2],
            "run": g["run"], "conclusion": g["conclusion"] or "null",
            "attempts": g["attempts"], "passing_attempt": g["passing_attempt"],
        })

    if red:
        return {"verdict": "RED", "groups": len(groups), "red": red, "in_flight": in_flight,
                "reason": "%d of %d groups red" % (len(red), len(groups))}
    if in_flight:
        return {"verdict": "WAIT", "groups": len(groups), "red": [], "in_flight": in_flight,
                "reason": "%d of %d groups in flight" % (in_flight, len(groups))}
    return {"verdict": "GREEN", "groups": len(groups), "red": [], "in_flight": 0,
            "reason": "%d groups, none red" % len(groups)}


def parse_markers(body):
    """Every attestation marker on a PR body, in body order.

    `record-review.sh` writes `review recorded: reviews/<pr>.json verdict=<v> @ <sha> diff=<hash>
    (<owner>/<repo>)`. Several may stand on one body (a record re-minted at a new head); the caller
    picks by head, and never invents one from a partial match.
    """
    out = []
    for m in MARKER.finditer(body or ""):
        out.append({"verdict": m.group("verdict"), "head_sha": m.group("sha").lower(),
                    "diff_sha256": (m.group("diff") or "").lower(), "source": "marker"})
    return out


def choose_marker(body, head):
    """The marker that speaks for THIS head, else the last one written. None when there is none."""
    marks = parse_markers(body)
    if not marks:
        return None
    for m in marks:
        if m["head_sha"] == (head or "").lower():
            return m
    return marks[-1]


def fidelity(record, head, diff_read):
    """`attested_sha == head_sha`, in the shape the review gate itself decides it.

    `diff_read` is called ONLY when the head moved and the record carries a digest; it returns
    `(True, hash)` or `(False, reason)`.
    """
    if not record or not record.get("head_sha"):
        return {"state": "absent", "detail": "no attestation record"}
    attested = (record.get("head_sha") or "").lower()
    live_head = (head or "").lower()
    if attested == live_head:
        return {"state": "at-head", "detail": "attested at this head"}
    # A PREFIX IS NOT AN IDENTITY, in either direction: a record written with a short sha does not
    # bind a full head (the gate compares exactly), so it can never make LAND eligible.
    if not FULL_SHA.match(attested):
        return {"state": "owes-review",
                "detail": "attested at %s (not a full sha, so it cannot bind) → head %s" % (attested, live_head)}
    digest = (record.get("diff_sha256") or "").lower()
    if not HEX64.match(digest):
        # ABSENCE IS NOT IDENTITY: a record with no usable digest falls through to a fresh review,
        # exactly as the gate's own `head_advanced` arm does. It is decided WITHOUT reading the live
        # diff — a comparison whose left side does not exist is not a comparison.
        return {"state": "owes-review",
                "detail": "attested at %s, head is %s, record carries no diff digest" % (attested[:12], live_head[:12])}
    ok, got = diff_read()
    if not ok:
        return {"state": "diff-unreadable",
                "detail": "attested at %s, head is %s, live diff unreadable: %s" % (attested[:12], live_head[:12], got)}
    if got == digest:
        return {"state": "carried",
                "detail": "attested at %s, head moved to %s, reviewed diff unchanged (%s)" % (attested[:12], live_head[:12], digest[:12])}
    return {"state": "owes-review",
            "detail": "attested at %s, head is %s, the reviewed diff CHANGED (%s → %s)" % (attested[:12], live_head[:12], digest[:12], (got or "-")[:12])}


def inherited_reds(pr_reds, main_reds):
    """The red groups this PR shares with main's head — a fixer cannot fix those, and must not try."""
    if not main_reds:
        return []
    return [r for r in pr_reds if (r["app"], r["workflow"], r["job"]) in main_reds]


def action_for(ev):
    """THE ROW. One action, first match wins, and the reason is part of the answer.

    Precedence is "what must happen FIRST in time": an action that would be thrown away by the next
    one (reviewing a tree that is about to be rebased, running CI on a conflicting head) is not the
    next action.
    """
    checks = ev["checks"]
    att = ev.get("attest")
    fid = ev.get("fidelity") or {"state": "absent", "detail": "no attestation record"}

    if ev.get("authority") in (None, "unreadable"):
        # ⛔ FAIL CLOSED. "Is a review required here?" decides REPORT vs LAND, so an unreadable
        # protection endpoint must not answer it — the repo-authority.sh precedent (#1764).
        return "WAIT:authority-unreadable", "branch protection could not be read: %s" % (ev.get("authority_reason") or "no reason recorded")

    if ev.get("changed_files") == 0:
        return "CLOSE-STALE", "the PR carries no changed files — superseded, nothing to run or merge"

    if ev.get("is_draft"):
        # A draft cannot merge, so NOTHING it runs can make it mergeable. Not suppressed: marking a
        # draft ready does not move the head, so a cancelled run would not come back by itself.
        return "WAIT:draft", "draft PR — a draft cannot merge, so its CI cannot make it mergeable"

    if ev.get("mergeable") == "CONFLICTING":
        return "REPAIR-CONFLICT", "mergeable == CONFLICTING — no CI result matters until the branch has main"

    if ev.get("mergeable") in (None, "", "UNKNOWN"):
        return "WAIT:mergeable-unknown", "GitHub has not computed mergeability yet (mergeable=%s)" % (ev.get("mergeable") or "null")

    if checks["verdict"] == "RED":
        reds = checks["red"]
        inherited = inherited_reds(reds, ev.get("main_reds") or set())
        if inherited and len(inherited) == len(reds):
            r = inherited[0]
            return "WAIT:inherited-red", "%s is also red at main's head — not this tree's to fix" % r["group"]
        # RERUN-FLAKE needs POSITIVE evidence that this exact tree passed this exact job: an earlier
        # attempt of the SAME group, at THIS head, whose conclusion is a PASS (GREEN — `cancelled` and
        # `stale` are non-red for the verdict but are not passes, so they are not evidence). A red with
        # only a green at an OLDER head is not that evidence (the tree changed), and "it looks flaky"
        # is not
        # evidence at all. The bound is GitHub's own arithmetic: a re-run re-executes the SAME sha, so
        # the loop is finite only because we stop recommending it.
        flaked = [r for r in reds if r["passing_attempt"] and r["attempts"] < 3]
        if flaked:
            r = flaked[0]
            ev["_rerun_run"] = r["run"]          # the seam prints `gh run rerun <id> --failed`
            return "RERUN-FLAKE", "%s passed on an earlier attempt at this same head (attempts=%d) — rerun the FAILED jobs of run %s once" % (r["group"], r["attempts"], r["run"] or "?")
        retried = [r for r in reds if r["passing_attempt"]]
        if retried:
            r = retried[0]
            return "FIX-RED", "%s flaked on %d attempts at this head — a job that has flaked more than once is a defect, not a re-run" % (r["group"], r["attempts"])
        r = reds[0]
        more = "" if len(reds) == 1 else " (+%d more red)" % (len(reds) - 1)
        return "FIX-RED", "%s is %s%s — run the failing job of run %s, not the suite" % (r["group"], r["conclusion"], more, r["run"] or "?")

    review_required = ev.get("review_required")
    if att is None:
        if review_required:
            return "REVIEW", "no attestation at this head (store: %s)" % (ev.get("store") or "absent")
        # A repo whose merge contract does not consume a review record (the rail posts its own
        # head-bound evidence — repo-authority.sh `rail`): absence is not a defect there.
        fid = {"state": "n/a", "detail": "review not required by this repo's contract"}

    if fid["state"] == "absent" and att is not None:      # a record object that carried no head
        fid = {"state": "owes-review", "detail": "attestation record carries no readable head"}
    if fid["state"] == "owes-review":
        return "WAIT:owes-review", fid["detail"]
    if fid["state"] == "diff-unreadable":
        return "WAIT:diff-unreadable", fid["detail"] + " — RETRY the comparison; an unread diff is not a changed diff"
    if review_required and att is not None and att.get("source") == "marker" \
       and fid["state"] in ("at-head", "carried"):
        # The gate reads THIS BOX's store, not the PR body: an attestation recorded elsewhere would
        # be refused by the rail, so reporting LAND here would be a false ready.
        return "WAIT:attested-elsewhere", "attested at %s on the PR body only — not in this box's store (%s)" % ((att.get("head_sha") or "?")[:12], ev.get("store") or "absent")

    if checks["verdict"] == "NOREAD":
        return "WAIT:no-check-surface", checks["reason"]
    if checks["verdict"] == "WAIT":
        return "WAIT:in-flight", checks["reason"] + " — it becomes an answer on its own; touching it is the waste"

    state = fid["state"]
    return "LAND", "attested %s + mergeable + no real red on %d groups" % (state, checks["groups"])


def row_action(ev):
    """`action_for`, with the WAIT reason made machine-readable (the colon form the issue names)."""
    action, reason = action_for(ev)
    return action, reason


# ══════════════════════════════════════════════════════════════════════════════════════════════
# THE READ LAYER. Every read is a subprocess; none of it decides anything.
# ══════════════════════════════════════════════════════════════════════════════════════════════


class ReadError(Exception):
    """A read that failed. NEVER converted into "nothing there" by a caller."""


def gh(args, timeout=60):
    """One `gh` call. Returns stdout; raises ReadError on a NON-ZERO answer.

    An EMPTY body is deliberately NOT checked here: `cancel_run`'s `POST …/cancel` answers 202 with no
    body, so a global emptiness rule would report a successful cancel as failed. The JSON readers
    (`gh_json`, `gh_stream`) own that check, and both raise ReadError on an empty body.
    """
    cmd = [gh_bin()] + list(args)
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError) as e:
        raise ReadError("%s: %s" % (" ".join(cmd[:3]), e))
    if p.returncode != 0:
        msg = (p.stderr or p.stdout or "").strip().splitlines()
        raise ReadError("%s exited %d: %s" % (" ".join(cmd[:4]), p.returncode, (msg[0] if msg else "no output")[:200]))
    return p.stdout


def gh_json(args, timeout=60):
    out = gh(args, timeout=timeout)
    try:
        return json.loads(out)
    except ValueError:
        raise ReadError("%s returned a body that is not JSON (%d bytes)" % (" ".join(args[:3]), len(out)))


def gh_stream(args, timeout=180):
    """`gh api --paginate` emits ONE JSON OBJECT PER PAGE. Walk the stream, never just the first.

    ⛔ AN EMPTY OR TRUNCATED BODY IS A FAILED READ, NOT AN EMPTY SURFACE. `gh` exits 0 with no body
    when a token/proxy layer eats the answer, and a body cut mid-object is a truncated read — both
    used to arrive as `[]` (indistinguishable from "this PR has no checks", the exact confusion the
    NOREAD arm exists to prevent) or as an uncaught `JSONDecodeError` (a traceback and exit 1 instead
    of the documented `exit 2` with a named reason). The guard lives HERE and not in `gh()` because
    `cancel_run`'s `POST …/cancel` legitimately answers with an empty 202 body.
    """
    out = gh(args, timeout=timeout)
    if not (out or "").strip():
        raise ReadError("%s returned an EMPTY body — a failed read, not an empty surface" % " ".join(args[:3]))
    dec, i, items = json.JSONDecoder(), 0, []
    while i < len(out):
        while i < len(out) and out[i] in " \n\r\t":
            i += 1
        if i >= len(out):
            break
        try:
            obj, i = dec.raw_decode(out, i)
        except ValueError as e:
            raise ReadError("%s returned a body that is not JSON (%d bytes, %s)" % (" ".join(args[:3]), len(out), e))
        if isinstance(obj, list):
            items.extend(obj)
        elif isinstance(obj, dict) and isinstance(obj.get("items"), list):
            items.extend(obj["items"])
        elif obj is not None:
            items.append(obj)
    return items


def read_prs(repo, limit, only=None):
    """The candidate set. `mergeable` comes from the list read where GitHub has computed it."""
    fields = "number,headRefOid,headRefName,isDraft,mergeable,changedFiles,body,headRepository"
    if only is not None:
        pr = gh_json(["pr", "view", str(only), "--repo", repo, "--json", fields])
        return [pr]
    prs = gh_json(["pr", "list", "--repo", repo, "--state", "open", "--limit", str(limit), "--json", fields])
    if not isinstance(prs, list):
        raise ReadError("the open-PR listing was not a list")
    return prs


def confirm_mergeable(repo, pr):
    """GitHub computes mergeability lazily; a single-PR read is what triggers it (lander.sh, measured).

    Only called for a row that would otherwise be WAIT:mergeable-unknown, and re-read once: an
    UNKNOWN that persists is reported as UNKNOWN, never guessed into MERGEABLE.
    """
    for _ in range(2):
        try:
            d = gh_json(["pr", "view", str(pr), "--repo", repo, "--json", "mergeable,isDraft"])
        except ReadError:
            return None
        if d.get("mergeable") in ("MERGEABLE", "CONFLICTING"):
            return d["mergeable"]
        time.sleep(1.0)
    return None


def read_check_rows(repo, sha):
    """The head's check surface, every attempt: (app.slug, workflow, job) rows for `verdict`."""
    items = gh_stream(["api", "--paginate",
                       "repos/%s/commits/%s/check-runs?per_page=100&filter=all" % (repo, sha)])
    runs = []
    for item in items:
        if item.get("total_count") is not None and "check_runs" in item:
            runs.extend(item.get("check_runs") or [])
        elif item.get("name") is not None:
            runs.append(item)
    rows = []
    for r in runs:
        m = DETAILS_RUN.search(r.get("details_url") or "")
        rows.append({
            "app": ((r.get("app") or {}).get("slug") or ""),
            "workflow": "",                      # resolved by resolve_workflows()
            "job": r.get("name") or "",
            "status": r.get("status") or "",
            "conclusion": r.get("conclusion") or "",
            "id": r.get("id") or 0,
            "run": m.group(1) if m else "",
        })
    return rows


def resolve_workflows(repo, sha):
    """run id → workflow name, from the head's own run listing (one call for the whole head).

    A check-run payload carries no workflow, and `details_url` carries only the run id, so this is
    the resolution step the grouping rule needs. A run the listing does not name stays unnamed and
    becomes its own group — never silently merged with another workflow's same-named job.

    ⛔ A FAILED LISTING IS `None`, NOT `{}` — and that is load-bearing. `{}` is the "nothing is named"
    answer, which puts EVERY attempt of a job in its own `?unknown:<run>` group; the newest attempt no
    longer wins, so a job whose newest attempt PASSED is reddened by an older failing one and a fixer
    is dispatched at a green head. Both callers turn `None` into their own read-failure arm.
    """
    out = {}
    try:
        items = gh_stream(["api", "--paginate",
                           "repos/%s/actions/runs?head_sha=%s&per_page=100" % (repo, sha)])
    except ReadError:
        return None
    for run in items:
        runs = run.get("workflow_runs") if isinstance(run.get("workflow_runs"), list) else [run]
        for r in runs:
            if r.get("id") is not None:
                out[str(r["id"])] = (r.get("name") or "").strip()
    return out


def read_queued_runs(repo, page_limit=10):
    """The repo's QUEUED runs as a FLAT list — one paginated read, not one call per PR.

    Each row carries the `(head repository, branch)` identity the terminal arm keys on, plus the
    created_at/event the arm's own refusals need. A row the API does not name keeps empty strings
    (never a guessed value), and `run_key` turns those into UNKEYABLE rather than a key.

    ⛔ A READ THAT RAN OUT OF PAGES IS A FAILED READ, NOT A COMPLETE ONE (#2866 review, cycle 7). The
    loop stops at `page_limit*100` runs; when `total_count` says there are more, the STOPPED list used
    to be returned as if it were the whole queue — so a repo in the queue-debt state this arm exists
    for (1500 queued, measured in a fixture) reported `known: true, queued_runs: 1000` and an arm
    summary that read "examined the queue". It now raises, which is what the OTHER possibly-truncated
    read in this module already does (`read_closed_prs`: a full page raises). The caller turns that into
    `?` (never `0`) and a `--suppress` pass exits 2 — cancelling nothing.
    """
    out, page, total = [], 1, 0
    # NOTE ON THE ROW-COUNT INVARIANT (#2866 review, cycle 9): completeness is counted in ROWS, and the
    # read is offset-paginated (`page*100`), so a queue that COMPLETES runs while it is being read can
    # shift a run past the window and leave it unread while `len(out) == total`. That direction is safe
    # — the run stays `queued`, so the NEXT pass reads it, and nothing is cancelled on the strength of
    # a run that was never seen — and it is not silently reported as an error either. What is refused
    # is the arithmetic that can be PROVEN wrong: a short page, an empty page with rows outstanding, a
    # missing/unnamed `total_count`, and a total above the budget.
    while page <= page_limit:
        d = gh_json(["api", "repos/%s/actions/runs?status=queued&per_page=100&page=%d" % (repo, page)])
        runs = d.get("workflow_runs") or []
        tc = d.get("total_count")
        if not isinstance(tc, int) or isinstance(tc, bool):
            # A missing/unnamed total cannot confirm completeness, so it is a FAILED read — the same
            # rule as an empty body. (`or 0` used to make every completeness check unfireable.)
            raise ReadError("the queued-run read (page %d) carried no numeric total_count (%r) — "
                            "completeness cannot be confirmed" % (page, tc))
        total = tc
        for r in runs:
            out.append({
                "id": r.get("id"), "name": r.get("name") or "", "workflow_id": r.get("workflow_id"),
                "status": r.get("status") or "", "event": r.get("event") or "",
                "created_at": r.get("created_at") or "", "head_sha": r.get("head_sha") or "",
                "branch": r.get("head_branch") or "",
                "head_repo": ((r.get("head_repository") or {}).get("full_name") or ""),
            })
        if not runs or page * 100 >= total:
            break
        page += 1
    # ⛔ TWO DIFFERENT SHORTFALLS, AND THEY MUST NOT BE CONFUSED (#2866 review, cycles 8-10).
    #
    # 1. THE PAGE BUDGET RAN OUT (`page > page_limit` with rows outstanding) is PROVABLE truncation:
    #    full pages were served and `total_count` still reports more. That is a REFUSAL — the queue is
    #    larger than this pass reads, and the reason names the knob that fixes it.
    # 2. ANY OTHER SHORTFALL is AMBIGUOUS and is reported as PARTIAL, never as a failure and never as a
    #    complete count. Two shapes produce it and they are indistinguishable from one page: a proxy
    #    clamping `per_page` (30 of 90 rows — a real understatement) and GitHub's own live churn (12
    #    rows for `total_count: 13`, one run completing as the answer was built — measured on tortoise
    #    2026-12-07). Refusing both disabled the arms on a healthy queue; accepting both silently
    #    understated the queue 3x. So the count is REPORTED AS `N+` (`queue.partial`), the runs that WERE
    #    read stay usable — a missing run is the safe direction, since it stays queued for the next pass
    #    and nothing is cancelled on the strength of a run that was never read.
    if page > page_limit and len(out) < total:
        raise ReadError("read %d of %d queued runs before the %d-page budget ran out — refusing to "
                        "report a partial queue as the whole one (raise PR_STATE_QUEUE_PAGES)"
                        % (len(out), total, page_limit))
    return out, {"total": total, "partial": len(out) < total}


def group_by_head(runs):
    """head sha → its queued runs (the shape the per-row suppression loop consumes)."""
    by_head = {}
    for r in runs:
        by_head.setdefault(r.get("head_sha") or "", []).append(r)
    return by_head


def read_queued(repo, page_limit=10):
    """The repo's QUEUED runs, keyed by head sha: one paginated read, not one call per PR."""
    return group_by_head(read_queued_runs(repo, page_limit=page_limit)[0])


def read_main_reds(repo, base="main"):
    """The (app, workflow, job) groups red at main's head — main's newest attempt per group."""
    try:
        ref = gh_json(["api", "repos/%s/git/ref/heads/%s" % (repo, base)])
        sha = ((ref.get("object") or {}).get("sha") or "")
        if not sha:
            return None
        rows = read_check_rows(repo, sha)
        names = resolve_workflows(repo, sha)
        if names is None:
            # Main's workflow names are part of the same read: without them main's own groups are
            # split the same way, so "is this job red at main?" cannot be answered. Unknown main
            # keeps this tree's red (the caller's documented fallback), never "main is green".
            return None
        for r in rows:
            r["workflow"] = names.get(r["run"], "")
        v = verdict(rows)
        return {(x["app"], x["workflow"], x["job"]) for x in v["red"]}
    except ReadError:
        # Unreadable main is NOT "main is green": the caller reports no inherited set and keeps its red.
        return None


def read_authority(repo, base="main"):
    """`gate` | `rail` | `unreadable` — is the review gate part of THIS repo's required checks?

    Not a config file: it is the repo's own branch protection, the same source `repo-authority.sh`
    reads (#1764). Unreadable is a NAMED abstention, never "no review required".
    """
    gate = env("REVIEW_GATE") or DEFAULT_REVIEW_GATE
    try:
        ctx = gh_json(["api", "repos/%s/branches/%s/protection/required_status_checks/contexts" % (repo, base)])
    except ReadError as e:
        return "unreadable", str(e)
    if isinstance(ctx, dict) and isinstance(ctx.get("contexts"), list):
        ctx = ctx["contexts"]
    elif not isinstance(ctx, list):
        # ⛔ A BODY THAT IS NOT A LIST IS AN ABSTENTION, NOT "NO REQUIRED CHECKS". `null`, a bare
        # string or an HTML error page all parse as JSON-or-not yet answer 200; reading them as an
        # empty context list classifies a review-GATED repo as `rail`, which drops `review_required`
        # and lets an unattested PR report LAND — the fail-open this function exists to prevent.
        # `[]` (a legitimate "no required checks") still answers `rail`.
        return "unreadable", "the required-status-checks contexts were not a list (%s)" % type(ctx).__name__
    names = [c if isinstance(c, str) else ((c or {}).get("context") or "") for c in (ctx or [])]
    return ("gate" if gate in names else "rail"), "required: %s" % ", ".join(n for n in names if n)


def read_local_record(repo, pr):
    """The record the RAIL's gate reads: this box's store, qualified name first, then legacy."""
    store = env("PR_STATE_REVIEWS") or os.path.expanduser("~/.pi/agent/reviews")
    owner, _, name = (repo or "").partition("/")
    cands = [os.path.join(store, "%s-%s-%s.json" % (owner.lower(), name.lower(), pr)),
             os.path.join(store, "%s-%s-%s.json" % (owner, name, pr)),
             os.path.join(store, "%s.json" % pr)]
    for path in cands:
        if not os.path.exists(path):
            continue
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                rec = json.load(fh)
        except (OSError, ValueError):
            # Exists but unreadable is NOT absent — say so rather than answering "no attestation".
            return {"error": "record exists at %s but could not be read" % path}
        if not isinstance(rec, dict):
            return {"error": "record at %s is not an object" % path}
        rec_repo = (rec.get("repo") or "").strip().lower()
        if rec_repo and rec_repo != (repo or "").lower():
            continue                       # another repo's PR of the same number
        return {"verdict": rec.get("verdict") or "", "head_sha": (rec.get("head_sha") or "").lower(),
                "diff_sha256": (rec.get("diff_sha256") or "").lower(), "source": "file", "path": path}
    return None


def record_sh():
    if env("PR_STATE_RECORD_SH"):
        return env("PR_STATE_RECORD_SH")
    here = os.path.dirname(os.path.abspath(__file__))
    for cand in (os.path.join(here, "..", "..", "scripts", "record-review.sh"),
                 os.path.join(env("O") or os.path.expanduser("~/orchestrator"), "record-review.sh")):
        if os.path.isfile(cand):
            return os.path.normpath(cand)
    return ""


def live_diff_hash(pr, repo):
    """The ONE diff-identity implementation (record-review.sh's documented read seam)."""
    sh = record_sh()
    if not sh:
        return False, "record-review.sh not found for the live diff read"
    try:
        p = subprocess.run(["bash", sh, "--print-diff-hash", str(pr), repo],
                           capture_output=True, text=True, timeout=180)
    except (OSError, subprocess.SubprocessError) as e:
        return False, "the diff read did not run: %s" % e
    line = (p.stdout or "").strip().splitlines()
    if p.returncode != 0 or not line:
        return False, (p.stderr or p.stdout or "no output").strip().splitlines()[0][:160]
    parts = line[-1].split("\t")
    status = parts[0] if parts else ""
    digest = (parts[1] if len(parts) > 1 else "").lower()
    if status != "ok" or not HEX64.match(digest):
        return False, "status=%s digest=%s" % (status or "?", (digest or "-")[:12])
    return True, digest


# ══════════════════════════════════════════════════════════════════════════════════════════════
# THE PASS — evidence per PR, then the one action.
# ══════════════════════════════════════════════════════════════════════════════════════════════


def evidence_for(repo, pr, authority, queued_by_head, main_reds_getter):
    """Everything one row needs, read once. Returns the `ev` dict `action_for` consumes."""
    number = pr.get("number")
    head = (pr.get("headRefOid") or "").lower()
    ev = {
        "number": number, "head": head, "branch": pr.get("headRefName") or "",
        "mergeable": pr.get("mergeable"), "is_draft": bool(pr.get("isDraft")),
        "changed_files": pr.get("changedFiles"),
        "authority": (authority or (None, ""))[0],
        "authority_reason": (authority or (None, ""))[1],
        "review_required": (authority or (None, ""))[0] == "gate",
        "attest": None, "fidelity": {"state": "absent", "detail": "no attestation record"},
        "main_reds": set(), "queued": [], "queued_known": queued_by_head is not None,
        "store": env("PR_STATE_REVIEWS") or os.path.expanduser("~/.pi/agent/reviews"),
        "checks": {"verdict": "NOREAD", "groups": 0, "red": [], "in_flight": 0, "reason": "not read"},
    }
    if ev["mergeable"] in (None, "", "UNKNOWN"):
        got = confirm_mergeable(repo, number)
        if got:
            ev["mergeable"] = got

    rows, names, read_ok = [], {}, True
    if head:
        try:
            rows = read_check_rows(repo, head)
            names = resolve_workflows(repo, head)
            if names is None:
                # The workflow names are what STOP one workflow's same-named job masking another; a
                # failed read of them does not degrade to "unnamed", it fails the surface read.
                raise ReadError("the head's run listing could not be read — the workflow that owns "
                                "each check cannot be resolved, so the groups cannot be trusted")
        except ReadError as e:
            read_ok = False
            rows = []                  # a failed surface read keeps NO rows (there is no evidence)
            ev["checks"] = {"verdict": "NOREAD", "groups": 0, "red": [], "in_flight": 0,
                            "reason": "the check surface could not be read: %s" % e}
    for r in rows:
        r["workflow"] = names.get(r["run"], "")
    if read_ok:
        # ⛔ A SURFACE THAT WAS READ AND IS EMPTY IS STILL `verdict([])` — NOREAD with its own
        # reason ("empty surface (no check groups) — a missing check is not green"). Gating this on
        # `rows` reported an empty surface as "not read" and left the NOREAD arm's own reason
        # unreachable, so the one row a reader sees was wrong about WHY it was waiting.
        ev["checks"] = verdict(rows)

    ev["queued"] = [q for q in ((queued_by_head or {}).get(head) or [])] if head else []
    #      ^ ⛔ AN UNNAMED HEAD IS NOT AN IDENTITY (#2866 review, cycle 6). `group_by_head` buckets runs
    #      whose `head_sha` the API did not name under `""`, and a PR row whose `headRefOid` is also
    #      `""` would then CLAIM those runs — a real pass cancelled two runs on unrelated branches off
    #      a value the API never supplied (reproduced). The terminal arm already refuses that aliasing
    #      (`run_key` → UNKEYABLE); the per-row arm gets the same refusal here, and the inventory count
    #      stays complete because the runs remain in the map.

    rec = read_local_record(repo, number)
    if isinstance(rec, dict) and rec.get("error"):
        ev["attest"] = {"source": "file-unreadable", "head_sha": "", "verdict": ""}
        ev["fidelity"] = {"state": "owes-review",
                          "detail": "a review record exists and could not be read — %s" % rec["error"]}
    else:
        if rec is None:
            rec = choose_marker(pr.get("body") or "", head)
        if rec is not None:
            ev["attest"] = rec
            ev["fidelity"] = fidelity(rec, head, lambda: live_diff_hash(number, repo))

    if ev["checks"]["verdict"] == "RED":
        # ONE main read per pass, lazily: main's head is the same question for every row, and
        # re-reading it per red PR is how a triage tool becomes the load it is meant to remove.
        ev["main_reds"] = main_reds_getter() or set()
    return ev


def build_rows(repo, limit=100, only=None, threads=6, ctx=None):
    """The table. Raises ReadError when the pass cannot be made — never an empty table.

    `ctx` (optional dict) is filled with the POPULATION the terminal arm needs to decide whether it
    may act at all: the open PRs' heads and `(head repository, branch)` keys, whether that listing is
    known COMPLETE, and the flat queued-run inventory. It is passed in rather than returned so the
    table's shape (and every caller of it) stays unchanged.
    """
    prs = read_prs(repo, limit, only=only)
    authority = read_authority(repo)
    queued_runs, queue_error, qinfo = None, None, {"total": 0, "partial": False}
    pages = 10
    try:
        try:
            pages = max(1, int(env("PR_STATE_QUEUE_PAGES") or 10))
        except ValueError:
            pages = 10
        queued_runs, qinfo = read_queued_runs(repo, page_limit=pages)
        queued_by_head = group_by_head(queued_runs)
    except ReadError as e:
        # The REASON is kept, not discarded (#2866 review, cycle 8): a budget/shape refusal is not a
        # transient network error, and the remedy the caller prints must be the one that works.
        queue_error = str(e)
        # ⛔ AN UNREADABLE QUEUE IS NOT AN EMPTY QUEUE. `None` (not `{}`) is what carries that
        # difference to the renderer, which prints `?` — a `0` here would be indistinguishable from
        # a genuinely empty queue and would silently understate the operator's only queue reading
        # (and `--suppress`'s `before=` figure). It also disables suppression, which CANCELS NOTHING
        # in that state — and says so with exit 2 rather than reporting an empty pass as success.
        queued_by_head = None
    if ctx is not None:
        ctx["queued_runs"] = queued_runs
        ctx["queued_known"] = queued_by_head is not None
        ctx["queue_error"] = queue_error
        ctx["queue_pages"] = pages
        ctx["queue_total"] = qinfo.get("total") or 0
        ctx["queue_partial"] = bool(qinfo.get("partial"))
        ctx["open_heads"] = {(p.get("headRefOid") or "").lower() for p in prs if p.get("headRefOid")}
        ctx["open_keys"] = {run_key(((p.get("headRepository") or {}).get("nameWithOwner") or ""),
                                     p.get("headRefName") or "") for p in prs}
        ctx["open_keys"].discard(None)
        # The BARE branch names of the open population, as the terminal arm's last abstention guard:
        # a `gh` that does not return `headRepository` leaves `open_keys` empty, and a superseded head
        # of a listed open PR must still be kept.
        ctx["open_branches"] = {(p.get("headRefName") or "") for p in prs if p.get("headRefName")}
        # ⛔ A LISTING THAT RETURNED `limit` ROWS MAY BE TRUNCATED, and a superseded head of an
        # unlisted open PR would then look terminal — the one way this arm could cancel live work.
        # `--only` is a one-PR population by construction, so it cannot ever answer it either.
        ctx["open_complete"] = (only is None and len(prs) < limit)
        ctx["open_count"] = len(prs)
        ctx["limit"] = limit
        ctx["only"] = only
    cache = {}
    lock = threading.Lock()

    def main_reds_once():
        with lock:
            if "v" not in cache:
                cache["v"] = read_main_reds(repo)
            return cache["v"]

    with ThreadPoolExecutor(max_workers=max(1, threads)) as pool:
        evs = list(pool.map(lambda p: evidence_for(repo, p, authority, queued_by_head, main_reds_once), prs))
    rows = []
    for ev in evs:
        action, reason = row_action(ev)
        rows.append({
            "pr": ev["number"], "head_sha": ev["head"], "branch": ev["branch"],
            "mergeable": ev["mergeable"], "is_draft": ev["is_draft"],
            "changed_files": ev["changed_files"],
            "attested_sha": (ev["attest"] or {}).get("head_sha") or None,
            "attestation_source": (ev["attest"] or {}).get("source"),
            "fidelity": ev["fidelity"]["state"], "fidelity_detail": ev["fidelity"]["detail"],
            "checks_verdict": ev["checks"]["verdict"],
            "red_groups": [r["group"] for r in ev["checks"]["red"]],
            "in_flight": ev["checks"]["in_flight"], "groups": ev["checks"]["groups"],
            "queued_runs": [q["id"] for q in ev["queued"]],
            "queued_known": ev["queued_known"],
            "rerun_run": ev.get("_rerun_run") or "",
            "action": action, "reason": reason,
        })
    rows.sort(key=lambda r: (r["action"], r["pr"]))
    return rows


# ══════════════════════════════════════════════════════════════════════════════════════════════
# POLICY 1b — THE MERGED/CLOSED ARM (#2866). Cancels queued runs whose branch's PR is AFFIRMATIVELY
# terminal — the population no per-row loop can reach, because `build_rows` is an OPEN-PR listing.
# ══════════════════════════════════════════════════════════════════════════════════════════════


def run_key(head_repo, branch):
    """(head repository full name, branch) — the supersession reader's key discipline, or None.

    ⛔ THE KEY IS THE HEAD *REPOSITORY*, NOT THE OWNER: an owner cannot separate `o/repo` from
    `o/repo-fork` (GitHub allows a same-organisation fork), so an owner-keyed map lets a fork's
    `patch-1` decide our `patch-1`'s fate. A name that is not EXACTLY `owner/name` is UNKEYABLE — it
    is refused, never aliased onto an empty-owner key — because a key is `repo`+`/`+`branch` with no
    escaping, so `o/r` + `feat/x` and `o/r/feat` + `x` would print the same key.
    """
    full = (head_repo or "").strip().lower()
    br = (branch or "").strip()
    if not br or not full or full.count("/") != 1 or not OWNER_NAME.match(full):
        return None
    return (full, br)


def _ts(value):
    """A GitHub UTC timestamp → epoch seconds, or None when it cannot be READ."""
    s = (value or "").strip()
    if not s:
        return None
    try:
        return calendar.timegm(time.strptime(s[:19], "%Y-%m-%dT%H:%M:%S"))
    except ValueError:
        return None


def read_default_branch(repo):
    """The repo's default branch, or None. `None` disables the terminal arm — never "no main"."""
    try:
        d = gh_json(["api", "repos/%s" % repo])
    except ReadError:
        return None
    name = ((d or {}).get("default_branch") or "").strip()
    return name or None


def read_closed_prs(repo, head_repo, branch):
    """Closed/merged PRs whose head is EXACTLY (head_repo, branch). Raises ReadError on a bad read.

    The REST filter is `head=<owner>:<ref>`, and its user component is an OWNER — so it returns a
    same-owner fork's PR too. Every answer is therefore RE-KEYED: a PR whose head repository is not
    exactly `head_repo`, or whose head ref is not exactly `branch`, is a collision and is dropped.

    ⛔ A FAILED OR FULL-PAGE READ PROVES NOTHING. A read that errors, or answers with a full 100-row
    page (so the answer may be truncated), raises — and the caller KEEPS that branch's runs. This is
    a destructive arm: silence is a refusal, never a supersession.

    `refs/pull/<N>/head|merge` takes a direct single-PR read instead: that ref IS PR N's own ref, so
    the identity is in the URL and no owner-scoped filter (or key collision) is involved. Without
    this arm a merge-ref run is permanently undrainable — measured on tortoise 2026-12-07, three
    `refs/pull/15320/head` runs whose PR had merged, refused for ever as "no PR in any state".
    """
    m = PULL_REF.match((branch or "").strip())
    if m:
        n = int(m.group(1))
        p = gh_json(["api", "repos/%s/pulls/%d" % (repo, n)])
        if not isinstance(p, dict):
            raise ReadError("the PR #%d read for %s answered %s, not an object" % (n, branch, type(p).__name__))
        full = ((((p.get("head") or {}).get("repo") or {}).get("full_name") or "")).strip().lower()
        if full != head_repo:
            return []                                    # not this key's PR — same refusal as a collision
        if not (p.get("merged_at") or (p.get("state") or "").strip().lower() == "closed"):
            return []                                    # still open: no terminal state to prove
        return [{"number": p.get("number") or n,
                 "state": "MERGED" if p.get("merged_at") else "CLOSED",
                 "closed_at": p.get("merged_at") or p.get("closed_at") or "",
                 "head_sha": ((p.get("head") or {}).get("sha") or "")}]
    owner = head_repo.split("/")[0]
    path = "repos/%s/pulls?state=closed&per_page=100&head=%s:%s" % (
        repo, quote(owner, safe=""), quote(branch, safe=""))
    out = gh_json(["api", path])
    if not isinstance(out, list):
        raise ReadError("the closed-PR read for %s answered %s, not a list" % (branch, type(out).__name__))
    if len(out) >= 100:
        raise ReadError("the closed-PR read for %s returned a full page (%d rows) — the answer may be "
                        "truncated" % (branch, len(out)))
    got = []
    for p in out:
        head = (p or {}).get("head") or {}
        full = ((head.get("repo") or {}).get("full_name") or "").strip().lower()
        ref = (head.get("ref") or "").strip()
        if full != head_repo or ref != branch:
            continue                                    # a key collision, not our PR
        closed = (p.get("merged_at") or p.get("closed_at") or "")
        got.append({"number": p.get("number"),
                    "state": "MERGED" if p.get("merged_at") else "CLOSED",
                    "closed_at": closed,
                    "head_sha": (head.get("sha") or "")})
    return got


def run_proven_terminal(run, pr):
    """Is THIS run provably covered by the terminal PR? (bool, why). Pure.

    ⛔ A TERMINAL PR PROVES A *BRANCH NAME* DEAD, WHICH IS NOT THE SAME AS PROVING A RUN DEAD. A branch
    name is reusable: `staging`, `release/2.0` and `fix/x` are pushed again after their PR merges, and
    a queued run from that push has no PR *yet* — so `(head repository, branch)` alone would cancel
    live work, and the ledger would then mark it `NEVER` re-triggered, so nothing re-creates it (the
    push already happened). Measured shape: `ci-queue-hygiene.sh` KEEPs a `staging` line for exactly
    this reason; this arm must not remove that guard while adding its own.

    So the run is bound to the proving PR by DATA, not by a branch name:

        covered  the run's head IS the PR's head (a merge-flush or re-run of a known-dead head)
        covered  the run PREDATES the PR's close (nothing it could conclude was still awaited)
        keep     the run POSTDATES the close and its head is not the PR's head — fresh work on a
                 reusable branch name (`created_at` is unreadable ⇒ keep: the class cannot be excluded)

    An unreadable timestamp is never "before the close": absence of evidence is a refusal here too.
    """
    hs = (run.get("head_sha") or "").strip().lower()
    ph = (pr.get("head_sha") or "").strip().lower()
    if hs and ph and hs == ph:
        return True, "the run's head IS the PR's head"
    run_ts, close_ts = _ts(run.get("created_at")), _ts(pr.get("closed_at"))
    if run_ts is None:
        return False, ("the run's created_at could not be read, so 'created after the close' cannot be "
                       "excluded")
    if close_ts is None:
        return False, "the proving PR's close time could not be read"
    if run_ts <= close_ts:
        return True, "the run predates the PR's close"
    return False, ("a push AFTER PR #%s terminated — head %s is not the PR's head and the run postdates "
                   "the close %s, so it is fresh work on a reusable branch name" % (
                       pr.get("number"), hs[:12] or "?", pr.get("closed_at") or "?"))


def terminal_verdict(key, prs, now, grace_s):
    """("cancel" | "keep", proving PR, reason) for ONE key and its closed PRs. Pure.

    `cancel` requires POSITIVE evidence: a PR that is affirmatively MERGED or CLOSED, and whose close
    is older than the grace window. Everything else is `keep` WITH its reason — an unproven branch is
    never cancelled, and "no PR in any state" is a refusal, not a supersession.
    """
    if not prs:
        return "keep", None, "no merged or closed PR for this branch/ref — absence is not evidence"
    decisive = sorted(prs, key=lambda p: (p.get("closed_at") or ""), reverse=True)[0]
    closed_at = _ts(decisive.get("closed_at"))
    if closed_at is None:
        return "keep", None, "PR #%s carries no readable close timestamp" % decisive.get("number")
    age = int(now - closed_at)
    if age < grace_s:
        return "keep", None, "PR #%s closed %ds ago (< %ds grace) — a merge still finishing is not a " \
                             "supersession" % (decisive.get("number"), age, grace_s)
    label = "pr-merged" if decisive.get("state") == "MERGED" else "pr-closed-unmerged"
    return ("cancel", decisive,
            "%s(#%s, closed %s) — the branch's PR is terminal" % (
                label, decisive.get("number"), (decisive.get("closed_at") or "?")))


def terminal_arm(repo, ctx, threads=6, now=None):
    """Which queued runs are provably dead because their branch's PR is merged/closed.

    Returns (todo, kept, error). `todo` rows are cancellable; `kept` rows are the audit trail of every
    refusal (a refusal is logged as loudly as a cancel); `error` is set when the ARM may not act AT
    ALL — never when it merely declines one branch. Every arm-disabling condition is fail-closed:
    nothing is cancelled and the reason is named.
    """
    now = time.time() if now is None else now
    runs = ctx.get("queued_runs")
    if runs is None:
        return [], [], ("the queued-run inventory could not be read — the terminal arm cancelled "
                        "nothing (an unreadable queue is not an empty one)")
    if not ctx.get("open_complete"):
        return [], [], ("the open-PR population is not known complete (%d rows read, --limit %s, "
                        "--only %s) — a superseded head of an UNLISTED open PR would look terminal, "
                        "so the arm is DISABLED" % (ctx.get("open_count", 0), ctx.get("limit"),
                                                    "yes" if ctx.get("only") else "no"))
    default_branch = read_default_branch(repo)
    if not default_branch:
        return [], [], ("the repository's default branch could not be read — main's runs are never "
                        "cancelled, so the arm cannot tell main from a branch: DISABLED")
    repo_lc, open_heads = repo.strip().lower(), ctx.get("open_heads") or set()
    open_keys, open_branches = ctx.get("open_keys") or set(), ctx.get("open_branches") or set()
    kept, buckets = [], {}
    for r in runs:
        key = run_key(r.get("head_repo"), r.get("branch"))
        if (r.get("branch") or "") == default_branch:
            kept.append({"run_id": r.get("id"), "branch": r.get("branch"),
                         "why": "default-branch(%s)" % default_branch})
            continue
        if key is None:
            kept.append({"run_id": r.get("id"), "branch": r.get("branch"),
                         "why": "unkeyable — no branch, or a head repository that is not exactly owner/name"})
            continue
        if (r.get("head_sha") or "").lower() in open_heads or key in open_keys \
                or (r.get("branch") or "") in open_branches:
            # ⛔ THREE guards, not one: a CURRENT head, the keyed branch, and the BARE BRANCH NAME of
            # any open PR. The last one is the fallback that makes the abstention survive a `gh` that
            # does not return `headRepository` (then every open key is unbuildable) — without it a
            # SUPERSEDED head of a listed open PR would be cancelled and ledgered `NEVER` re-triggered.
            # A branch-name match over-keeps when a fork shares the name, which is the safe direction.
            kept.append({"run_id": r.get("id"), "branch": key[1],
                         "why": "open-pr-on-branch — the head-about-to-change arm owns it"})
            continue
        if key[0] != repo_lc:
            kept.append({"run_id": r.get("id"), "branch": key[1],
                         "why": "foreign-head-repository(%s) — not ours to judge" % key[0]})
            continue
        if (r.get("event") or "").strip().lower() == "workflow_dispatch":
            kept.append({"run_id": r.get("id"), "branch": key[1],
                         "why": "workflow_dispatch — a human deliberately started it"})
            continue
        buckets.setdefault(key, []).append(r)
    try:
        budget = max(1, int(env("PR_STATE_TERMINAL_LIMIT") or DEFAULT_TERMINAL_LIMIT))
    except ValueError:
        budget = DEFAULT_TERMINAL_LIMIT
    if len(buckets) > budget:
        return [], kept, ("%d distinct branches carry queued runs, above the %d-branch read budget — "
                          "refusing to act on a partial read: nothing cancelled" % (len(buckets), budget))
    try:
        grace_s = max(0, int(env("PR_STATE_TERMINAL_GRACE_S") or DEFAULT_TERMINAL_GRACE_S))
    except ValueError:
        grace_s = DEFAULT_TERMINAL_GRACE_S
    prs_by_key, unreadable = {}, {}
    with ThreadPoolExecutor(max_workers=max(1, threads)) as pool:
        futs = {k: pool.submit(read_closed_prs, repo, k[0], k[1]) for k in buckets}
        for k, f in futs.items():
            try:
                prs_by_key[k] = f.result()
            except ReadError as e:
                unreadable[k] = str(e)
    todo = []
    for k, rs in buckets.items():
        if k in unreadable:
            for r in rs:
                kept.append({"run_id": r.get("id"), "branch": k[1],
                             "why": "closed-pr-read-failed — %s" % unreadable[k]})
            continue
        state, pr, reason = terminal_verdict(k, prs_by_key.get(k) or [], now, grace_s)
        for r in rs:
            if state != "cancel":
                kept.append({"run_id": r.get("id"), "branch": k[1], "why": reason})
                continue
            covered, why = run_proven_terminal(r, pr)
            if not covered:
                kept.append({"run_id": r.get("id"), "branch": k[1], "why": why})
                continue
            todo.append({"run_id": r.get("id"), "branch": k[1], "head_sha": r.get("head_sha") or "",
                         "pr": pr["number"], "pr_state": pr["state"], "closed_at": pr["closed_at"],
                         "reason": "%s — %s" % (reason, why), "arm": TERMINAL_ARM, "action": TERMINAL_ARM})
    return todo, kept, None


# ══════════════════════════════════════════════════════════════════════════════════════════════
# POLICY 1 — SUPPRESSION. Cancels QUEUED runs on heads whose row says the head is about to change.
# ══════════════════════════════════════════════════════════════════════════════════════════════


def ledger_path():
    if env("PR_STATE_LEDGER"):
        return env("PR_STATE_LEDGER")
    state = os.path.join(env("O") or os.path.expanduser("~/orchestrator"), "state")
    return os.path.join(state, "pr-state-suppressed.jsonl")


def cancel_run(repo, run_id):
    """Cancel ONE run, after re-reading it. A run that is no longer `queued` is NEVER cancelled.

    Returns (cancelled, why). A run that has STARTED is skipped, never cancelled.

    ⛔ A REFUSAL IS NOT A FAILURE, AND IT MUST NOT BE REPORTED AS ONE. GitHub refuses the cancel of a
    run it considers finished while the run still reads `status=queued` (measured 2026-12-07 on
    tortoise: three runs created 2026-11-05, still `queued` 32 days later, answer
    `409 Cannot cancel a workflow run that is not in progress`; `gh run cancel` says
    "Cannot cancel a workflow run that is completed" for the same ids). Raising on that made the pass
    exit 2 and the run vanish from its own accounting. The refusal is returned as a SKIP with the
    API's own words, so the pass stays complete and the run stays visible as queue debt a human must
    resolve. Every OTHER failure (a 403, a 5xx, an unreadable answer) still raises — a permissions
    problem must be loud.
    """
    cur = gh_json(["api", "repos/%s/actions/runs/%s" % (repo, run_id)])
    status = (cur.get("status") or "").strip().lower()
    if status != "queued":
        return False, "status is %r now, not queued — not cancelled" % (status or "?")
    try:
        gh(["api", "-X", "POST", "repos/%s/actions/runs/%s/cancel" % (repo, run_id)])
    except ReadError as e:
        msg = str(e)
        if "(HTTP 409)" in msg or "Cannot cancel" in msg:
            return False, ("GitHub refused the cancel while the run still reads queued (%s) — the run "
                           "stays in the queue and is reported, never silently dropped" % msg[:200])
        raise
    return True, "cancelled while queued"


def suppress(repo, rows, dry_run=False, terminal=None):
    """Cancel queued runs for rows whose head is about to change — and for terminal-PR runs.

    `terminal` is the merged/closed arm's own `todo` (see `terminal_arm`). It is a SEPARATE
    population — runs on branches with no open PR — so it cannot be derived from `rows`, and it is
    passed in already-decided so this function stays a cancel loop with one re-read per run.

    ⛔ A PASS THAT COULD NOT ENUMERATE ANYTHING IS NOT A PASS THAT FOUND NOTHING — but the INVENTORY
    failure is reported by `main`, ONCE, in every pass mode, with its reason (#2866 review, cycle 9).
    The generic sentence that used to live here was wrong for the refusal cases it also covered: a
    queue above the page budget or a SHORT page never "succeeds on a re-run", so "re-run `--suppress`
    when the read succeeds" was a remedy that could never be taken — and on a repo with open PRs it was
    the LAST line on the wire, after the accurate one.
    """
    todo = [r for r in rows if r["action"] in SUPPRESS_ACTIONS]
    terminal = list(terminal or [])
    cancelled, skipped, error = [], [], None
    if not todo and not terminal:
        return cancelled, skipped, error

    def attempt(item):
        """One cancel, re-read immediately before the POST (a stale read must not stop a live job).

        ⛔ EVERY ATTEMPT LANDS IN `cancelled` OR `skipped`. An item that fell through — as four did
        while a refused cancel raised out of the loop — leaves the printed arithmetic short of the
        work it claims ("6 proven dead" with two rows shown), which is the unaccounted-work class the
        supersession reader counts its skips to avoid.
        """
        nonlocal error
        try:
            ok, why = cancel_run(repo, item["run_id"])
        except ReadError as e:
            error = str(e)
            skipped.append({"pr": item.get("pr"), "run_id": item["run_id"],
                            "why": "the cancel could not be completed — %s" % e})
            return
        if ok:
            cancelled.append(dict(item, why=why))
        else:
            skipped.append({"pr": item.get("pr"), "run_id": item["run_id"], "why": why})

    for r in todo:
        for run_id in r["queued_runs"]:
            item = {"pr": r["pr"], "head_sha": r["head_sha"], "run_id": run_id,
                    "action": r["action"], "reason": r["reason"], "arm": "head-about-to-change"}
            if dry_run:
                cancelled.append(dict(item, dry_run=True))
            else:
                attempt(item)
    for t in terminal:
        if dry_run:
            cancelled.append(dict(t, dry_run=True))
        else:
            attempt(t)
    if cancelled and not dry_run:
        path = ledger_path()
        try:
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "a", encoding="utf-8") as fh:
                for c in cancelled:
                    fh.write(json.dumps(dict(c, repo=repo, ts=int(time.time()),
                                             event="ci-suppressed"), sort_keys=True) + "\n")
        except OSError as e:
            # ⛔ A CANCEL THAT WAS NOT RECORDED IS A LOST GATE, not a cosmetic gap: refuse to call
            # the pass complete (the caller turns this into exit 2) and say exactly what was lost.
            error = "cancelled %d run(s) but the ledger could not be written (%s): %s" % (
                len(cancelled), path, e)
    return cancelled, skipped, error


def print_cancelled(limit=200):
    """What was cancelled, and the command that re-triggers each — mechanically, one line per run."""
    path = ledger_path()
    if not os.path.isfile(path):
        print("no suppression ledger at %s — nothing has been cancelled on this box" % path)
        return 0
    rows = []
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rows.append(json.loads(line))
            except ValueError:
                continue
    if not rows:
        print("ledger %s is empty" % path)
        return 0
    print("# %d suppressed run(s) — re-trigger one with the printed command (same sha, same event)" % len(rows))
    print("# PR\tHEAD\tRUN\tACTION\tRETRIGGER")
    for r in rows[-limit:]:
        if r.get("arm") == TERMINAL_ARM:
            # ⛔ NEVER RE-TRIGGER A TERMINAL RUN. Its PR is merged/closed, so a re-run re-spends a
            # runner on a conclusion no one can read — and (#14658) re-running a stale run cancels
            # the live head's run. The column says why instead of printing a command that must not run.
            trig = "NEVER (PR #%s %s)" % (r.get("pr", "?"), r.get("pr_state", "terminal"))
        else:
            trig = "gh run rerun %s" % r.get("run_id", "?")
        print("%s\t%s\t%s\t%s\t%s" % (
            r.get("pr", "?"), (r.get("head_sha") or "?")[:12], r.get("run_id", "?"),
            r.get("action", "?"), trig))
    return 0


# ══════════════════════════════════════════════════════════════════════════════════════════════
# RENDER + CLI
# ══════════════════════════════════════════════════════════════════════════════════════════════

TABLE_COLS = ("PR", "HEAD", "ATTESTED", "FIDELITY", "MERGEABLE", "CHECKS", "Q", "ACTION", "REASON")


def render_table(rows, repo, queued_known=None, queued_partial=False):
    out = []
    with_q = [r for r in rows if r["queued_runs"]]
    # ⛔ A QUEUE READ THAT FAILED RENDERS AS `?`, NEVER `0`. Every row carries the same flag (it is a
    # property of the one inventory read), so it is stated once in the header and once in the Q
    # column; `0` is reserved for a queue that was actually READ and is empty.
    #
    # ⛔ AND AN EMPTY ROW SET MAKES `all(...)` VACUOUSLY TRUE (#2866 review, cycle 4). `all()` over no
    # rows answers "known", so "every PR merged, no open PRs" + a failed queue read rendered
    # `0 queued runs on 0 PRs` at exit 0 — a measurement where the queue was never read, in exactly
    # the state the merged/closed arm exists for. The caller's own flag therefore WINS when it has one;
    # the row-derived value is only the fallback for a caller that has no inventory of its own.
    if queued_known is None:
        queued_known = all(r.get("queued_known", True) for r in rows)
    green = sum(1 for r in rows if r["checks_verdict"] == "GREEN")
    red = sum(1 for r in rows if r["checks_verdict"] == "RED")
    hist = {}
    for r in rows:
        hist[r["action"]] = hist.get(r["action"], 0) + 1
    out.append("# pr-state %s — %d open PRs: %d MERGEABLE, %d CONFLICTING, %d checks GREEN, %d RED, %s queued runs on %s PRs" % (
        repo, len(rows),
        sum(1 for r in rows if r["mergeable"] == "MERGEABLE"),
        sum(1 for r in rows if r["mergeable"] == "CONFLICTING"),
        green, red,
        (("%d%s" % (sum(len(r["queued_runs"]) for r in rows), "+" if queued_partial else ""))
         if queued_known else "?"),
        ("%d" % len(with_q)) if queued_known else "?"))
    if not queued_known:
        out.append("# the queued-run inventory could not be read — Q is UNKNOWN on every row, not 0 "
                   "(an unreadable queue is not an empty queue); no queued run can be enumerated, so "
                   "a --suppress pass cancels nothing and says so (exit 2)")
    out.append("# actions: " + " ".join("%s=%d" % (k, hist[k]) for k in sorted(hist)))
    out.append("")
    out.append("\t".join(TABLE_COLS))
    for r in rows:
        out.append("\t".join([
            str(r["pr"]),
            (r["head_sha"] or "?")[:12],
            (r["attested_sha"] or "-")[:12],
            r["fidelity"],
            str(r["mergeable"] or "null"),
            r["checks_verdict"] + ("" if r["checks_verdict"] != "RED" else "(%d)" % len(r["red_groups"])),
            str(len(r["queued_runs"])) if r.get("queued_known", True) else "?",
            r["action"],
            r["reason"],
        ]))
    return "\n".join(out)


def main(argv):
    args = list(argv[1:])
    repo, limit, only = env("PR_STATE_REPO"), 100, None
    as_json = suppress_flag = dry_run = show_cancelled = action_only = terminal_only = False
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("-h", "--help"):
            print(__doc__)
            return 0
        elif a == "--repo":
            i += 1
            repo = args[i] if i < len(args) else None
        elif a == "--limit":
            i += 1
            try:
                limit = max(1, int(args[i]))
            except (IndexError, ValueError):
                print("pr-state: --limit needs an integer", file=sys.stderr)
                return 2
        elif a == "--only":
            i += 1
            try:
                only = int(args[i])
            except (IndexError, ValueError):
                print("pr-state: --only needs a PR number", file=sys.stderr)
                return 2
        elif a == "--json":
            as_json = True
        elif a == "--action":
            # The ACTOR SEAM (agent-infra #2866): one TSV row — `ACTION<TAB>rerun_run<TAB>reason` —
            # so a bash consumer needs no JSON parser and cannot disagree with this module about
            # the action. Exit 0 when a row was produced, 2 when the pass could not be made.
            action_only = True
        elif a == "--suppress":
            suppress_flag = True
        elif a == "--terminal-only":
            # The MERGED/CLOSED arm ALONE. The row arm is the tool's standing policy and cancels on
            # open PRs whose head is about to change; a pass that must not touch open PRs at all
            # (the arm's own measurement, or a box that wants only this population) says so here.
            terminal_only = True
        elif a == "--dry-run":
            dry_run = True
        elif a == "--cancelled":
            show_cancelled = True
        elif a == "--ledger":
            i += 1
            if i < len(args):
                os.environ["PR_STATE_LEDGER"] = args[i]
        else:
            print("pr-state: unknown argument %r (see --help)" % a, file=sys.stderr)
            return 2
        i += 1

    if show_cancelled:
        return print_cancelled()
    if not repo or "/" not in repo:
        print("pr-state: --repo owner/name is required (or PR_STATE_REPO)", file=sys.stderr)
        return 2
    if terminal_only and not suppress_flag:
        # A flag that narrows a pass that is not running would be a silent no-op: refuse it.
        print("pr-state: --terminal-only needs --suppress (it narrows the cancel pass)", file=sys.stderr)
        return 2
    if terminal_only and only is not None:
        # `--only` is a one-PR population, so the open-PR abstention cannot be established and the
        # terminal arm is not applicable (it is skipped without an error in the `--suppress` path).
        # Asking for the arm ALONE over that population could only ever cancel nothing, silently.
        print("pr-state: --terminal-only cannot be combined with --only (a one-PR population cannot "
              "prove any branch terminal)", file=sys.stderr)
        return 2
    if dry_run and not suppress_flag:
        # ⛔ THE SAME SILENT NO-OP AS `--terminal-only` WITHOUT `--suppress` (review, cycle 6). A
        # preview flag on a pass that is not running does nothing at all; an operator who meant the
        # documented `--suppress --dry-run` and dropped the `--suppress` got an ordinary table at
        # exit 0 and read it as "the preview found nothing to cancel".
        print("pr-state: --dry-run needs --suppress (it previews the cancel pass)", file=sys.stderr)
        return 2

    ctx = {}
    try:
        rows = build_rows(repo, limit=limit, only=only, ctx=ctx)
    except ReadError as e:
        # ⛔ AN UNREADABLE BOARD IS NOT AN EMPTY BOARD. Nothing is reported as "no open PRs".
        print("pr-state: the pass could not be made — %s" % e, file=sys.stderr)
        return 2

    if action_only:
        if only is None:
            # ⛔ `--action` ANSWERS FOR ONE PR. Without `--only` the row printed would be whichever
            # sorts first in the whole table — another PR's action, with exit 0, in the shape an
            # actor cannot tell apart from the one it asked about.
            print("pr-state: --action needs --only <pr> (one row, one PR)", file=sys.stderr)
            return 2
        if not rows:
            print("pr-state: no row for that PR (it is not in the open set) — nothing to act on",
                  file=sys.stderr)
            return 2
        r = rows[0]
        print("%s\t%s\t%s" % (r["action"], r["rerun_run"], r["reason"]))
        return 0

    rc = 0
    cancelled, skipped, err = [], [], None
    terminal_todo, terminal_kept, terminal_err, arm_ran = [], [], None, False

    def say(*a):
        """Progress for a cancel pass. With `--json` it goes to STDERR, so stdout stays ONE JSON body.

        Without this, `--suppress --json` printed the per-run lines ahead of the JSON and the body
        could not be parsed at all — which made the arm's own state (`ran` / `disabled`) unreachable
        in exactly the mode a machine consumer uses, the surface the JSON fields were added for.
        """
        print(*a, file=sys.stderr if as_json else sys.stdout)

    if suppress_flag:
        if only is not None:
            # NOT APPLICABLE, not a failure: a `--only` population is one PR, so the open-PR listing it
            # would have to contradict is not read at all. Skipped WITHOUT an error and without an
            # exit code, because there is no read that could have been made.
            terminal_todo, terminal_kept, terminal_err = [], [], None
        else:
            terminal_todo, terminal_kept, terminal_err = terminal_arm(repo, ctx)
        # ⛔ WHETHER THE ARM RAN IS A FACT, NOT AN INFERENCE FROM ITS EMPTY RESULT (#2866 review,
        # cycle 2). A skipped arm produces `[], [], None` too, so gating only on `terminal_err` made
        # `--suppress --only N` print "0 proven dead, 0 refused (of N queued run(s) read)" — an arm
        # that examined nothing, reported as an arm that examined the whole queue and declined.
        arm_ran = only is None and not terminal_err
        if not ctx.get("queued_known"):
            # The inventory failure, named ONCE, for every pass mode (a `--dry-run` or `--terminal-only`
            # pass never reaches the post-pass re-read, which was the only place this reason surfaced —
            # and there it was misdescribed as a consequence of the pass).
            print("suppress: the queued-run inventory could not be read — %s — NOTHING was cancelled, "
                  "in either arm (a budget or short-page refusal is not a transient 'try again')"
                  % (ctx.get("queue_error") or "unknown reason"), file=sys.stderr)
            rc = 2      # ⛔ AND IT MUST SET THE EXIT CODE: `--only` forces `terminal_err` to None, so the
                        # deleted generic guard was the only thing that made that mode exit non-zero.
        if terminal_err and ctx.get("queued_known"):
            # ⛔ A DISABLED ARM IS NOT "NOTHING TO DO" (#2866 review P1). The arm exists because the
            # population it drains is the LARGEST dead class in the queue; a pass that could not read
            # it must not report success, or a cron reads exit 0 as "queue drained" while 63% of the
            # queue was never examined. This matches the module's own contract ("2 the pass could not
            # be made … an unreadable read is never 'nothing to do'"), and the work the OTHER arm did
            # still stands and is reported.
            print("suppress: terminal arm DISABLED — %s" % terminal_err, file=sys.stderr)
            rc = 2
        if not terminal_only:
            cancelled, skipped, err = suppress(repo, rows, dry_run=dry_run, terminal=terminal_todo)
        else:
            cancelled, skipped, err = suppress(repo, [], dry_run=dry_run, terminal=terminal_todo)
        for c in cancelled:
            if c.get("arm") == TERMINAL_ARM:
                say("suppress%s: run %s on %s — PR #%s %s (%s)" % (
                    " (dry-run)" if c.get("dry_run") else "", c["run_id"], c.get("branch"),
                    c["pr"], c.get("pr_state"), c.get("reason")))
            else:
                say("suppress%s: PR #%s %s run %s (%s)" % (
                    " (dry-run)" if c.get("dry_run") else "", c["pr"], c["head_sha"][:12],
                    c["run_id"], c["action"]))
        for s in skipped:
            say("suppress: PR #%s run %s NOT cancelled — %s" % (s.get("pr"), s["run_id"], s["why"]))
        for k in terminal_kept:
            # EVERY refusal is printed, as the supersession reader logs its KEEPs: a pass can then be
            # audited from its output alone, and "cancelled nothing" carries the reasons that made it so.
            say("suppress: run %s on %s KEPT — %s" % (k.get("run_id"), k.get("branch") or "?", k.get("why")))
        if arm_ran:
            # The arm's own arithmetic, so a refusal is as visible as a cancel: `kept` carries every
            # branch the arm declined, and "no queued run was even eligible" cannot read as "clean".
            say("suppress: terminal arm — %d proven dead, %d refused (of %d queued run(s) read)" % (
                len(terminal_todo), len(terminal_kept), len(ctx.get("queued_runs") or [])))
        elif only is not None and not terminal_err:
            say("suppress: terminal arm — NOT APPLICABLE (--only %s: a one-PR population cannot "
                  "prove a branch terminal, so the closed-PR surface was never read)" % only)
        if not dry_run and ctx.get("queued_known"):
            # The measurement the issue asks for: the queue BEFORE and AFTER, re-read — never the
            # arithmetic from what we think we cancelled. ⛔ SKIPPED WHEN THE INVENTORY WAS UNREADABLE:
            # there was nothing cancelled, so a second read can only repeat the same cause (and it used
            # to misdescribe it as a consequence of the pass).
            try:
                after_runs, ainfo = read_queued_runs(repo, page_limit=ctx.get("queue_pages") or 10)
                after = "%d%s" % (len(after_runs), "+" if ainfo.get("partial") else "")
            except ReadError as e:
                after = None
                print("suppress: the queue could not be re-read after the pass (%s)" % e, file=sys.stderr)
            before = ("%d%s" % (len(ctx["queued_runs"]), "+" if ctx.get("queue_partial") else "")) \
                if ctx.get("queued_runs") is not None else "?"
            say("suppress: queued runs before=%s after=%s (cancelled=%d, not_cancelled=%d)" % (
                before, "?" if after is None else after, len(cancelled), len(skipped)))
        if err:
            print("suppress: %s" % err, file=sys.stderr)
            rc = 2

    if as_json:
        # ⛔ WHETHER THE ARM RAN IS IN THE MACHINE-READABLE SURFACE TOO (#2866 review, cycle 3). The
        # fleet's orchestrator MCP server reads this mode (`mcp-servers/orchestrator/server.py`), and
        # an empty `proven_dead` list is otherwise identical for "ran, proved nothing dead", "never
        # invoked" and "DISABLED" — the same defect the text path's `arm_ran` fixed, left uncovered
        # here. `disabled` carries the reason, so a consumer can never read silence as a clean pass.
        print(json.dumps({"repo": repo, "rows": rows,
                          "dry_run": dry_run,
                          "queue": {"known": ctx.get("queued_known"),
                                    "error": ctx.get("queue_error"),
                                    "partial": ctx.get("queue_partial"),
                                    "total": ctx.get("queue_total"),
                                    "queued_runs": (len(ctx["queued_runs"])
                                                    if ctx.get("queued_runs") is not None else None)},
                          "suppressed": cancelled, "not_cancelled": skipped,
                          "terminal_arm": {"ran": arm_ran,
                                           "not_applicable": bool(suppress_flag and only is not None),
                                           "disabled": terminal_err,
                                           "proven_dead": terminal_todo, "refused": terminal_kept},
                          "suppression_error": err}, indent=2, sort_keys=True))
    else:
        print(render_table(rows, repo, queued_known=ctx.get("queued_known"),
                           queued_partial=ctx.get("queue_partial")))
        if suppress_flag:
            print("")
            # ⛔ A DRY RUN CANCELS NOTHING AND WRITES NO LEDGER ROW (#2866 review, cycle 5). The would-be
            # cancels are collected so the per-run lines can be printed, but this summary — the line an
            # operator greps — claimed `# suppressed N queued run(s)` after a pass that sent no cancel
            # POST and created no ledger file, so `--cancelled` then said "nothing has been cancelled on
            # this box". The arithmetic carries its own label instead of borrowing the real one.
            if dry_run:
                print("# DRY RUN — %d run(s) WOULD be suppressed; nothing was cancelled and no ledger "
                      "row was written (%s)" % (len(cancelled), ledger_path()))
            else:
                print("# suppressed %d queued run(s); ledger: %s" % (len(cancelled), ledger_path()))
    return rc


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except ReadError as e:                      # a read failed outside a handled arm
        print("pr-state: %s" % e, file=sys.stderr)
        sys.exit(2)
