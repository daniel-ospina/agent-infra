#!/usr/bin/env python3
"""landability.py — for ONE pull request: does the RECORDED review still bind the
current head, and are the head's checks clear?

VERDICTS (exactly these four words; a parenthetical names the reason when the
word alone is not the answer):

    AT             the review record names the CURRENT head
    CARRY          the record is from an older head but its `diff_sha256` equals
                   today's normalized diff — i.e. the reviewed CONTENT is
                   unchanged by the head move (see "What CARRY does not prove")
    NEEDS-REVIEW   no record, an unaccepted verdict, or the reviewed content
                   changed
    BLOCKED        the PR cannot be driven through the rail right now: not open,
                   draft, merge conflict, base repointed, or the head's checks
                   are not all clear

⛔ THE VERDICT WORD IS NEVER QUALIFIED BY WHEN A CHECK RAN. A red whose attempt started before the
base branch last moved is reported on its own `checks-base:` line — a fact about WHEN it ran — and
the verdict stays plain `BLOCKED(checks-failed)`. An earlier version of this module minted a
`checks-failed-at-superseded-base` reason for that case and printed "a re-run is the remedy, not a
fix to this PR"; it was wrong, and the counter-example is why: #4261's `pipeline-compliance` red
predated the base move AND no re-run can mint the review record it is missing. See
`partition_reds_by_base`'s docstring for the full account.

`BLOCKED` wins the VERDICT line when it applies, but the record answer is always
printed on the `record-binding:` line — so a blocked PR still reports whether a
fresh review is needed. Precedence, in order: not-open/draft, merge conflict,
base repointed, checks unmeasured (no check-run at all), checks failed, checks in
flight, checks untested, then the record binding.

WHAT `CARRY` DOES NOT PROVE — the producer's carry-forward needs TWO conditions,
and this tool can only verify the HMAC-signed PR marker when a gate key is present.
    This tool compares the local record file (or an HMAC-verified GitHub PR
    body/comment marker from a remote cell) against the live normalized diff:
    that is the content-unchanged condition. `record-review.sh`'s carry-forward
    additionally requires verifiable signed evidence in the PR body and refuses
    a remote `clean-low` marker that carries no `merge_base_sha`. A pre-#1362
    marker carrying the legacy raw digest is ACCEPTED by the producer (its
    `PRIOR_DIFF_ALT` alternation) but reads `NEEDS-REVIEW(no-diff-identity)` here.
    `CARRY` therefore means "the reviewed content is unchanged", NOT "the rail's
    carry-forward will fire". Read the rail's step [3/4] output for that.

WHY IT IS NOT CALLED `preflight.py` — read this before renaming it
-----------------------------------------------------------------
The fleet already mandates a tool called `collision_preflight.py` (it lives in the
`tortoise` repo at `tools/collision_preflight.py`): the DISPATCH-side gate that
answers a DIFFERENT question ("is issue N already being worked?") from DIFFERENT
inputs (an issue number; open/closed PRs by title and head ref, branches, `git
worktree list`, assignee/claims) and with DIFFERENT verdicts (`CLEAN` /
`COLLISION` / `INCOMPLETE`). It is referenced BY NAME in `tortoise`'s `AGENTS.md`
and in four of this repo's skills. This script is a LANDING-side, advisory check,
and a shared name invites a future lane to substitute one for the other — an
advisory landability check standing in for the mandated collision gate, or a
dispatch gate's `CLEAN` read as a landing verdict. It is named for the question
it answers, as the collision gate is.

WHAT IT DOES NOT DO: review, record, merge or dispatch. Its answer is an input
to a decision, never the decision.

Usage:
  landability.py <pr> [--repo owner/name] [--repo-dir PATH]

  --repo owner/name   repo for the gh calls. Default: resolved with
                      `gh repo view` in --repo-dir.
  --repo-dir PATH     the checkout the normalizer is read from and gh runs in.
                      Default: the current directory.

Exit: 0 = a verdict was printed; 2 = the question could not be answered (gh
      failure, no repo, no normalizer) — never a guess.
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import importlib.util
import json
import os
import re
import subprocess
import sys
import threading
from datetime import datetime, timezone
from pathlib import Path


_SURFACE_POLICY_LOCK = threading.Lock()


def _load_surface_policy():
    with _SURFACE_POLICY_LOCK:
        existing = sys.modules.get("surface_policy")
        if existing is not None:
            return existing
        sp_path = Path(__file__).resolve().parent.parent / "orchestrator-harness" / "surface_policy.py"
        spec = importlib.util.spec_from_file_location("surface_policy", sp_path)
        if spec is None or spec.loader is None:
            raise Failure(f"cannot load surface_policy.py from {sp_path}")
        mod = importlib.util.module_from_spec(spec)
        try:
            spec.loader.exec_module(mod)
        except Exception as exc:
            sys.modules.pop("surface_policy", None)
            raise Failure(f"cannot load surface_policy.py from {sp_path}: {exc}") from exc
        sys.modules["surface_policy"] = mod
        return mod

# Mirrors ACCEPTED_VERDICTS in atomic-land.sh and
# extensions/review-enforcer/index.ts. If that list widens, widen this one too.
ACCEPTED_VERDICTS = ("clean", "clean-micro", "clean-low")

# The green allow-list AGENTS.md's "Reading verification state" rule defines:
# only these are green. Anything completed that is not green and not UNTESTED is
# RED — including a conclusion GitHub has not documented yet, and a null one.
GREEN = ("success", "neutral", "skipped")
# Non-red, but NOT green: the job ran and exercised nothing, so it cannot count
# as the head having been TESTED.
UNTESTED = ("cancelled", "stale")
# Green for the tree-health question, but NOT "tested" for the rail's: the rail's
# own vacuity guard credits only success|failure|timed_out
# (`scripts/check-lane-tested.sh`, `admin-merge.sh`). Reported, never used to
# block — see the note in check_state().
NOT_TESTED = ("neutral", "skipped")


class Failure(Exception):
    """A condition the tool can name and must not guess past."""


def gh_bytes(args, cwd):
    """Run gh, returning the CompletedProcess with stdout/stderr as BYTES.

    Bytes matter for the diff: the review digest is sha256 over the normalizer's
    byte output, and a text decode/replace would change it.

    An exec failure (gh absent from PATH) is raised as a `Failure`, not an
    `OSError`: the documented contract is "2 = it could not answer", and an
    uncaught exception here would exit 1 with a traceback — and would kill a whole
    bulk.py batch, since its per-row handler catches only this type.
    """
    gh_bin = os.environ.get("AGENT_GH_REAL") or "gh"
    try:
        return subprocess.run([gh_bin, *args], capture_output=True, cwd=cwd, input=None)
    except OSError as exc:
        raise Failure(
            f"could not execute gh ({exc}) — is the GitHub CLI installed and on PATH?"
        )


def gh_text(args, cwd):
    r = gh_bytes(args, cwd)
    return (
        r.returncode,
        (r.stdout or b"").decode("utf-8", "replace"),
        (r.stderr or b"").decode("utf-8", "replace"),
    )


def resolve_repo(explicit, repo_dir):
    if explicit:
        return explicit
    rc, out, err = gh_text(
        ["repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"], repo_dir
    )
    name = out.strip()
    if rc != 0 or "/" not in name:
        raise Failure(
            "could not resolve the repo — pass --repo owner/name "
            f"(gh repo view failed in {repo_dir}: {err.strip()[:200] or 'no stderr'})"
        )
    return name


def resolve_normalizer(repo_dir):
    path = os.path.join(repo_dir, "scripts", "lib", "diff-normalize.py")
    if not os.path.isfile(path):
        raise Failure(
            f"the review-evidence diff normalizer is missing: {path}. The CARRY "
            "answer is unprovable without it — the digest is sha256 over its "
            "output, and it is the ONE implementation of that normalization "
            "(agent-infra #1362 D1). Point --repo-dir at a checkout that carries "
            "scripts/lib/diff-normalize.py."
        )
    return path


def normalize(raw, normalizer):
    try:
        r = subprocess.run(
            [sys.executable, "-I", normalizer], input=raw, capture_output=True
        )
    except OSError as exc:
        raise Failure(f"could not execute {sys.executable} on {normalizer}: {exc}")
    if r.returncode != 0:
        raise Failure(
            f"{normalizer} exited {r.returncode}: "
            f"{(r.stderr or b'').decode('utf-8', 'replace').strip()[:200]}"
        )
    return r.stdout


def parse_ndjson(text):
    out = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            parsed = json.loads(line)
        except ValueError:
            # ⛔ A LINE WE CANNOT READ IS NOT AN ABSENT CHECK (P2, fresh review). This used
            # to `continue`, so a truncated/partial surface silently lost that run — and if
            # the dropped line was the only red, `failed` came back empty and the verdict
            # fell through to `AT`: a false "checks clear", the exact class the module's
            # own note guards against ("a truncated page reads as absent checks"). An
            # unreadable surface must be BLOCKED, never clear.
            raise Failure(
                f"unparseable check-run line: {line[:120]!r} "
                "(a partial read is not an absent check)"
            )
        if not isinstance(parsed, dict):
            raise Failure(
                f"check-run line is not an object: {line[:120]!r} "
                "(a partial read is not an absent check)"
            )
        out.append(parsed)
    return out


def read_record(repo, pr):
    """The review record, repo-qualified first — mirrors atomic-land.sh read_record.

    `<owner>-<repo>-<PR>.json` wins; the legacy `<PR>.json` is accepted only when
    it names no repo, or names THIS one.
    """
    owner, _, name = repo.partition("/")
    reviews = os.path.expanduser("~/.pi/agent/reviews")
    qualified = os.path.join(reviews, f"{owner}-{name}-{pr}.json")
    legacy = os.path.join(reviews, f"{pr}.json")
    candidate = None
    if os.path.isfile(qualified):
        candidate = qualified
    elif os.path.isfile(legacy):
        try:
            with open(legacy, "rb") as fh:
                rec_repo = json.load(fh).get("repo", "")
        except Exception:
            rec_repo = ""
        if not rec_repo or rec_repo == repo:
            candidate = legacy
    if candidate is None:
        return None, None
    try:
        with open(candidate, "rb") as fh:
            parsed = json.load(fh)
    except Exception:
        return None, candidate
    # ⛔ A RECORD THAT PARSES TO A NON-OBJECT IS AN ABSTENTION, NOT A CRASH (P2, fresh review). A
    # legacy `<PR>.json` is not repo-qualified, so a foreign/hand-edited/array-shaped file is
    # reachable; returning it made `record_binding`'s `record.get("verdict")` raise AttributeError,
    # and `main()` catches only `Failure` — so the tool exited 1 with a traceback and `bulk.py`'s
    # `except Failure` let the exception escape `ThreadPoolExecutor.map`, aborting the WHOLE batch.
    # The same guard `parse_ndjson` applies to a check-run line, applied to the record read.
    if not isinstance(parsed, dict):
        return None, candidate
    return parsed, candidate


_SIGNED_MARKER_RE = re.compile(
    r"^(review recorded: reviews/(\d+)\.json verdict=([A-Za-z0-9_-]+) @ "
    r"([0-9a-f]{40})(?: diff=([0-9a-f]{64}))? \(([^)]+)\)[^\r\n]*) sig=([0-9a-f]{64})$"
)
_TRUSTED_ASSOCIATIONS = frozenset({"OWNER", "MEMBER", "COLLABORATOR"})


def _gate_key():
    """HMAC signing key for PR review markers — mirrors atomic-land.sh:866-870."""
    raw = os.environ.get("AI_REVIEW_GATE_KEY") or ""
    if not raw:
        key_path = os.path.expanduser("~/.pi/agent/.ai-review-gate-key")
        try:
            with open(key_path, "r", encoding="utf-8") as fh:
                raw = fh.read()
        except (OSError, UnicodeDecodeError):
            raw = ""
    return "".join(raw.split())


def _parse_signed_markers(text, repo, pr, key_b):
    """Return all HMAC-SHA256 verified review records in `text` (in order)."""
    if not isinstance(text, str) or not text:
        return []
    pr_s = str(pr)
    repo_l = (repo or "").lower()
    out = []
    for line in text.split("\n"):
        m = _SIGNED_MARKER_RE.match(line)
        if not m:
            continue
        if m.group(2) != pr_s or m.group(6).lower() != repo_l:
            continue
        expect = hmac.new(key_b, m.group(1).encode("utf-8"), hashlib.sha256).hexdigest()
        if not hmac.compare_digest(m.group(7).lower(), expect):
            continue
        out.append({
            "verdict": m.group(3),
            "head_sha": m.group(4).lower(),
            "diff_sha256": (m.group(5) or "").lower(),
            "repo": repo,
            "source": "github-hmac",
        })
    return out


def _channel_pick(records, head, live_diff):
    """From one ordered channel (PR body OR trusted comments), pick its active record for (head, live_diff)."""
    at_head = None
    at_diff = None
    latest = None
    for rec in records:
        latest = rec
        if head and head_matches(rec.get("head_sha"), head):
            at_head = rec
        if live_diff and rec.get("diff_sha256") and rec.get("diff_sha256") == live_diff:
            at_diff = rec
    return at_head or at_diff or latest


def read_remote_records(repo, pr, body, comments=None, head="", live_diff=""):
    """Read HMAC-SHA256 verified review records from PR body and trusted comments independently.

    Evaluates `body` and `comments` (restricted to OWNER/MEMBER/COLLABORATOR) as separate
    channels so an older comment cannot overwrite a newer body `not-clean` marker and an
    untrusted user on a public repo cannot replay a signed `clean` line.
    Fail-closed: returns [] if no gate key is configured or no signature verifies.
    """
    key = _gate_key()
    if not key:
        return []
    key_b = key.encode("utf-8")
    channels = []
    body_recs = _parse_signed_markers(body or "", repo, pr, key_b)
    if body_recs:
        picked = _channel_pick(body_recs, head, live_diff)
        if picked is not None:
            channels.append((picked, "github-body:hmac"))
    comment_recs = []
    if isinstance(comments, list):
        for c in comments:
            if not isinstance(c, dict):
                continue
            assoc = str(c.get("authorAssociation") or c.get("author_association") or "").upper()
            if assoc not in _TRUSTED_ASSOCIATIONS:
                continue
            comment_recs.extend(_parse_signed_markers(c.get("body") or "", repo, pr, key_b))
    if comment_recs:
        picked = _channel_pick(comment_recs, head, live_diff)
        if picked is not None:
            channels.append((picked, "github-comment:hmac"))
    return channels


def _select_record(local_rec, local_file, remote_channels, head, live_diff=""):
    """Choose the authoritative record across local disk + HMAC-verified GitHub channels.

    Precedence:
    1. Head-bound records: if ANY channel binds `head` with a non-accepted verdict, fail closed
       and return that rejection; otherwise prefer local (preserves merge_base_sha/findings),
       else remote.
    2. Diff-bound (CARRY) records (when `live_diff` is measured): same fail-closed rule across
       channels whose `diff_sha256 == live_diff`.
    3. Fallback: local if present, else first remote channel, else (None, None).
    """
    all_entries = []
    if local_rec is not None:
        all_entries.append((local_rec, local_file, True))
    for rec, src in remote_channels or []:
        if rec is not None:
            all_entries.append((rec, src, False))
    if not all_entries:
        return None, local_file

    def _pick_tier(tier):
        if not tier:
            return None
        for rec, src, _is_local in tier:
            if rec.get("verdict") not in ACCEPTED_VERDICTS:
                return rec, src
        for rec, src, is_local in tier:
            if is_local:
                return rec, src
        return tier[0][0], tier[0][1]

    head_tier = [e for e in all_entries if head and head_matches(e[0].get("head_sha"), head)]
    picked = _pick_tier(head_tier)
    if picked is not None:
        return picked

    if live_diff:
        diff_tier = [e for e in all_entries if e[0].get("diff_sha256") == live_diff]
        picked = _pick_tier(diff_tier)
        if picked is not None:
            return picked

    return all_entries[0][0], all_entries[0][1]


def head_matches(record_sha, head):
    """True when the record names exactly this head.

    Recorded shas are full 40-hex (record-review.sh writes git rev-parse), but a
    short sha is accepted as a prefix rather than treated as a changed head.
    """
    if not record_sha or not head:
        return False
    # ⛔ COERCE AT THE BOUNDARY (P2, fresh review): the record is an unqualified legacy file that can
    # be hand-edited, so a non-string `head_sha` reached `.lower()` and raised AttributeError —
    # exit 1 with a traceback (main() catches only Failure) and a whole `bulk.py` batch aborted,
    # the same blast radius the non-object guard above closes one level up. Coercing keeps the
    # direction fail-closed: a value that is not the head does not match it.
    a, b = str(record_sha).lower(), str(head).lower()
    if a == b:
        return True
    n = min(len(a), len(b))
    if n < 7:
        return False
    return a[:n] == b[:n] and (len(a) == n or len(b) == n)


def record_binding(record, head, live_diff):
    """The record's binding to the head (local file or HMAC-verified remote PR marker).
    See "WHAT `CARRY` DOES NOT PROVE" in the module docstring for what the rail checks on top."""
    if record is None:
        return "NEEDS-REVIEW(no-record)"
    verdict = record.get("verdict")
    if verdict not in ACCEPTED_VERDICTS:
        return f"NEEDS-REVIEW(verdict={verdict or 'none'})"
    # Fail closed on remote `clean-low` markers: PR markers do not carry `merge_base_sha`,
    # so base-repointing cannot be verified (mirrors record-review.sh --recover-body #2872).
    if verdict == "clean-low" and record.get("source") == "github-hmac" and not record.get("merge_base_sha"):
        return "NEEDS-REVIEW(clean-low-no-merge-base)"
    if head_matches(record.get("head_sha"), head):
        return "AT"
    diff = record.get("diff_sha256")
    # A non-string digest is not an identity we can compare — same abstention as an absent one.
    if not diff or not isinstance(diff, str):
        return "NEEDS-REVIEW(no-diff-identity)"
    if not live_diff:
        # ⛔ NOT MEASURED IS NOT CHANGED (P2, fresh review). For a not-open/draft PR this
        # function used to return `NEEDS-REVIEW(diff-changed)` from a comparison that never
        # happened (the report prints `live diff: none` two lines above) — telling a lane a
        # byte-identical draft had changed and must be re-reviewed. Same rule the module
        # already applies to check-runs: an unmeasured read is a NAMED abstention.
        return "NEEDS-REVIEW(diff-unmeasured)"
    if diff == live_diff:
        return "CARRY"
    return "NEEDS-REVIEW(diff-changed)"


def merge_base_of(repo, base, head, repo_dir):
    """The merge base of base...head — the commit that identifies the certified
    content. INVARIANT under a base that merely ADVANCES; it moves exactly when
    the base is repointed or rewritten. Mirrors atomic-land.sh's `merge_base_of`.

    ⛔ AN UNREADABLE READ IS AN ANSWER WE DO NOT HAVE, NEVER A REPOINT (P1, fresh
    review). This used to return "" on any non-zero `gh` exit (rate limit, 5xx,
    network) and the caller turned the empty string into `base_repointed = True`,
    printing `BLOCKED(base-repointed)` — "the record's merge base is not this PR's
    merge base" — from a comparison that never happened. That invites the
    re-review-and-re-record remedy this module exists to prevent, and it breaks
    the module's own contract ("2 = the question could not be answered … never a
    guess"). The rail names the empty read instead of claiming a repoint
    (atomic-land.sh:1321-1342); so does this."""
    rc, out, err = gh_text(
        ["api", f"repos/{repo}/compare/{base}...{head}", "--jq", ".merge_base_commit.sha"],
        repo_dir,
    )
    sha = out.strip()
    if rc != 0 or not sha:
        raise Failure(
            f"could not read the merge base of {base}...{head[:12]}: "
            f"{err.strip()[:200] or 'no stderr'}"
        )
    return sha


def parse_gh_ts(s):
    """An RFC3339 timestamp as an aware datetime, or None.

    GitHub emits `2026-11-30T20:13:46Z`. Before 3.11, `fromisoformat` REJECTS a bare `Z` outright
    (it is stricter than `strptime`, whose `%z` limitation is a different quirk — the first version
    of this comment conflated them), so the swap to `+00:00` is explicit rather than
    version-dependent: this module runs on whatever `python3` the box has, and a timestamp it cannot
    read must degrade to `None` ("not measured"), never to a guessed time.
    """
    if not isinstance(s, str) or not s.strip():
        return None
    t = s.strip()
    if t.endswith("Z") or t.endswith("z"):
        t = t[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(t)
    except ValueError:
        return None
    return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def partition_reds_by_base(red_runs, base_committed_at):
    """Split the failing checks by whether they were STARTED BEFORE the base branch last moved.

    WHY THIS IS NOT A VERDICT. A `pull_request` run executes against `refs/pull/N/merge` — the head
    merged into the base AS IT WAS when the run started — and the check-runs stay attached to the
    head sha. So a red produced before the base advanced measured a base that no longer exists.

    ⛔ A RE-RUN DOES NOT RE-MEASURE IT (measured 2026-11-30, and the earlier version of this
    paragraph — and the printed line — said the opposite). `gh run rerun` replays the ORIGINAL
    event: per GitHub's own documentation it "will also use the same `GITHUB_SHA` (commit SHA) and
    `GITHUB_REF` (git ref) of the original event that triggered the workflow run". For a
    `pull_request` run `GITHUB_SHA` is the merge commit `refs/pull/N/merge` pointed at when the run
    was CREATED, so a re-run executes that SAME stale base again and an inherited red survives it
    (only flake clears). Re-measuring against the base as it is NOW needs a NEW run — a new
    `pull_request` event (an update-branch / new merge-queue attempt), not a replay of the old one.
    See `scripts/landing/README.md` §3 "What re-running actually re-evaluates".

    That is a useful fact to REPORT. It is NOT a reason to change the verdict, and this function
    exists in the shape it does because a first attempt DID change it and was wrong in the one
    direction that matters:

      MEASURED 2026-11-30, PR #4261 at head `9c0f2c1e4`: its `pipeline-compliance` red started
      `03:26:15Z`, before `main`'s tip (`20:13:39Z`) — so "every red predates the move" was TRUE,
      and the PR was reported as `...-at-superseded-base` with the printed advice "a re-run is the
      remedy, not a fix to this PR". But `check-pipeline-compliance.sh 4261` fails check (c) with
      **no head-bound code-review record**, and NO re-run can mint a review record. The advice was
      exactly inverted for the live blocker. Recency of the failing attempt is NOT attribution:
      "started before the base moved" is a NECESSARY condition for staleness, never a SUFFICIENT one.

    So this only ever REPORTS, and it reports the TIMESTAMP FACT and nothing else. The caller prints
    WHICH REDS STARTED BEFORE THE BASE MOVED versus which did not — never the word "superseded",
    which would assert a CAUSE the timestamps cannot establish (the earlier version of this
    docstring kept that word in the contract it documented while the print site forbade it; the
    vocabulary is now the printed one throughout) — and leaves the verdict alone. The operator gets
    the partition and decides, and no sentence tells them to skip a fix that is genuinely owed.

    Returns `(started_before, started_after_or_unknown, measured)`:

      started_before              names whose newest ATTEMPT has a readable `started_at` STRICTLY
                                  before the base tip's commit time
      started_after_or_unknown    every other red name — including any whose start time is missing,
                                  null or unparseable, because a red is never placed in the first
                                  list without a measurement
      measured                    True only when the base tip time was readable, i.e. the partition
                                  means anything at all

    CONSERVATIVE BY CONSTRUCTION: an unreadable base time answers `([], [], False)` rather than
    putting every red in the first list.
    """
    base_at = parse_gh_ts(base_committed_at)
    if base_at is None:
        return [], [], False
    started_before, started_after_or_unknown = [], []
    for r in red_runs:
        name = run_name(r)
        started = parse_gh_ts(r.get("started_at"))
        if started is not None and started < base_at:
            started_before.append(name)
        else:
            # A null/unparseable start (a queued attempt has no `started_at`) is NOT evidence of
            # staleness — it is the absence of evidence, and it lands on the second side.
            started_after_or_unknown.append(name)
    return sorted(started_before), sorted(started_after_or_unknown), True


def base_tip_committed_at(repo, base, repo_dir):
    """The commit time of the base branch's tip, or None when it cannot be read.

    ⛔ AN UNREADABLE READ IS NOT A ZERO, and it is not an error either. This is an ADVISORY
    refinement of a verdict the caller already has (`checks-failed`), so a failure to read it
    must degrade the answer to today's behaviour rather than raise `Failure` and turn a
    readable verdict into exit 2. `merge_base_of()` raises for the opposite reason: without a
    merge base there is no answer at all, so guessing would be the defect.
    """
    rc, out, err = gh_text(
        ["api", f"repos/{repo}/commits/{base}", "--jq", ".commit.committer.date"],
        repo_dir,
    )
    if rc != 0:
        return None
    return out.strip() or None


def run_name(run):
    """The run's name, or a stable placeholder for an UNNAMED run.

    ⛔ NEVER `None` IN A NAME SET (P2, fresh review). `newest_per_app_and_name`
    deliberately supports unnamed runs (`name or "\x00unnamed:<id>"`, mirroring the
    rail's #1353 fix), so a check surface that mixes one unnamed run with a named
    one made `sorted()` raise `TypeError: '<' not supported between 'str' and
    'NoneType'` — a crash in the one tool a merge-duty lane runs to decide whether
    it may land, and `bulk.py` catches only `Failure`, so it aborted a whole batch.
    """
    name = run.get("name")
    return name or f"<unnamed:{run.get('id')}>"


def newest_per_app_and_name(runs):
    """One attempt per check, newest by id.

    Grouping key: `(app slug, job name)`, with the run's OWN id joining the key
    when the name is empty. Two deliberate decisions:

    * NOT `check_suite.id` — every re-run gets its own suite, so grouping by suite
      would shatter one check into one group per attempt and "newest" would stop
      meaning anything.
    * The run id joins the key for an UNNAMED run, mirroring the rail's own fix
      (#1353): "a newer unnamed non-red" must not "SUPERSEDE an older unnamed red
      and discard it before classification". Two unnamed runs would otherwise
      collapse into one group and the newer would hide the older.

    DECLARED RESIDUAL — accepted, not fixed: this key cannot separate two
    DIFFERENT workflows that publish the same job name (every Actions check-run
    carries the same app slug, so the slug does not separate them), and the newest
    of one can mask the other. `scripts/admin-merge.sh` keys the same way and
    AGENTS.md records this as that rail's accepted residual; this instrument
    adopts it deliberately to stay within ~3 API calls, because separating them
    needs a per-run workflow resolution — one extra API call per check-run.
    """
    groups = {}
    for r in runs:
        name = r.get("name")
        key = ((r.get("app") or {}).get("slug"), name or f"\x00unnamed:{r.get('id')}")
        if key not in groups or r.get("id", 0) > groups[key].get("id", 0):
            groups[key] = r
    return list(groups.values())


def check_state(runs):
    groups = newest_per_app_and_name(runs)
    in_flight = sorted({run_name(r) for r in groups if r.get("status") != "completed"})
    failed = sorted(
        {
            run_name(r)
            for r in groups
            if r.get("status") == "completed"
            and r.get("conclusion") not in GREEN + UNTESTED
        }
    )
    untested = sorted(
        {
            run_name(r)
            for r in groups
            if r.get("status") == "completed" and r.get("conclusion") in UNTESTED
        }
    )
    # `neutral`/`skipped` are green for the tree-health question but credit nothing
    # in the rail's own `tested` vocabulary. Reported so the lane can see it; NOT a
    # blocking reason, because conditional jobs are routinely skipped on every PR
    # and blocking on them would refuse every PR rather than the vacuous ones. The
    # rail's per-lane vacuity guard is what actually decides "was THIS lane tested".
    not_tested = sorted(
        {
            # ⛔ run_name(), not the raw field — this is the FOURTH name set and the one a partial
            # fix misses (VGATE, #1550): an unnamed completed `skipped` run beside a named one
            # raised the same TypeError here, in the same function the docstring above claims fixed.
            run_name(r)
            for r in groups
            if r.get("status") == "completed" and r.get("conclusion") in NOT_TESTED
        }
    )
    return groups, in_flight, failed, untested, not_tested


def fetch_pr_comments(repo, pr, repo_dir):
    """Paginated REST read of PR issue comments with author_association (never truncates at 100)."""
    rc, out, err = gh_text(
        [
            "api",
            f"repos/{repo}/issues/{pr}/comments?per_page=100",
            "--paginate",
            "--jq",
            ".[] | {author_association, body}",
        ],
        repo_dir,
    )
    if rc != 0:
        raise Failure(
            f"could not read comments of {repo}#{pr}: "
            f"{err.strip()[:200] or out.strip()[:200] or 'no stderr'}"
        )
    return parse_ndjson(out)


def check(pr, repo, repo_dir, normalizer, require_hmac=False):
    """Answer for one PR. Returns a dict; raises Failure when it cannot answer.

    When `require_hmac=True`, unsigned local `~/.pi/agent/reviews/*.json` files cannot
    authorize `AT`/`CARRY` — only cryptographically verified `github-hmac` PR markers are
    accepted (fail-closed for the `verify-admin-merge-evidence.sh` gate).
    """
    rc, out, err = gh_text(
        [
            "pr", "view", str(pr), "--repo", repo,
            "--json", "state,isDraft,headRefOid,mergeable,mergeStateStatus,headRefName,baseRefName,body,changedFiles,baseRefOid",
        ],
        repo_dir,
    )
    if rc != 0:
        raise Failure(f"gh pr view {pr} failed: {err.strip()[:200] or out.strip()[:200]}")
    try:
        d = json.loads(out)
    except ValueError:
        raise Failure(f"gh pr view {pr} returned unparseable JSON: {out.strip()[:200]}")
    # ⛔ A PR BODY THAT PARSES TO A NON-OBJECT IS AN ABSTENTION (P2, fresh review). `gh pr view`
    # answered, but with a shape this tool cannot read, so every `.get()` below would raise
    # AttributeError — which `main()` does not catch and `bulk.py`'s `except Failure` does not
    # either, so one bad row aborted the WHOLE batch from `ThreadPoolExecutor.map`. Same guard
    # `parse_ndjson` applies to a check-run line and `read_record` applies to a record.
    if not isinstance(d, dict):
        raise Failure(
            f"gh pr view {pr} returned a non-object JSON body: {out.strip()[:200]}"
        )

    head = d.get("headRefOid") or ""
    base = d.get("baseRefName") or ""
    if require_hmac:
        local_rec, local_file = None, None
    else:
        local_rec, local_file = read_record(repo, pr)
    record, record_file = local_rec, local_file

    state = d.get("state")
    draft = bool(d.get("isDraft"))
    in_flight = failed = untested = not_tested = []
    runs = []
    live_diff = ""
    base_repointed = False
    checks_base = ([], [], False)
    checks_base_tip = None
    surface_verdict = None
    surface_guard_state = None
    surface_files_state = None
    if state == "OPEN" and not draft:
        if not isinstance(head, str) or not head.strip():
            raise Failure(f"gh pr view {pr} returned missing or invalid headRefOid")
        r = gh_bytes(
            ["api", f"repos/{repo}/pulls/{pr}",
             "-H", "Accept: application/vnd.github.v3.diff"],
            repo_dir,
        )
        if r.returncode != 0:
            raise Failure(
                f"could not read the diff of {repo}#{pr}: "
                f"{(r.stderr or b'').decode('utf-8', 'replace').strip()[:200]}"
            )
        raw = r.stdout or b""
        # ⛔ A 2xx WHOSE BODY IS NOT A DIFF IS NOT A DIFF (P2, fresh review). A 200 carrying an error
        # body (`{"message":"Not Found"}`) used to be normalized and hashed as if it were content, so
        # the tool printed the definite claim `NEEDS-REVIEW(diff-changed)` — "the reviewed content
        # changed" — from a read that returned no diff, inviting the re-review this module exists to
        # prevent. The producer refuses to hash such a body for exactly this reason
        # (record-review.sh::diff_fetch_once → rc 4 `nondiff`, "#1398 … NEVER hashed"). Only a
        # NON-EMPTY body is checked: 0 bytes still means `diff-unmeasured`, as it did before.
        if raw and not raw.lstrip().startswith(b"diff --git "):
            raise Failure(
                f"could not read the diff of {repo}#{pr}: the body carries no diff entry "
                "boundary (an error body is not a diff)"
            )
        normalized = normalize(raw, normalizer)
        live_diff = hashlib.sha256(normalized).hexdigest() if normalized else ""
        comments = fetch_pr_comments(repo, pr, repo_dir) if _gate_key() else []
        remote_channels = read_remote_records(
            repo, pr, d.get("body") or "", comments, head=head, live_diff=live_diff
        )
        record, record_file = _select_record(local_rec, local_file, remote_channels, head, live_diff=live_diff)
        # Sole paginated REST check-runs fetcher (#4747): validates total_count (rejects bool/short).
        _sp = _load_surface_policy()
        _last_gh_err = []

        def _land_gh_text(gh_args):
            _rc, _out, _err = gh_text(list(gh_args), repo_dir)
            if _rc != 0:
                _msg = _err.strip()[:200] or _out.strip()[:200] or "no stderr"
                _last_gh_err.append(_msg)
                raise RuntimeError(_msg)
            return _out

        runs, runs_complete = _sp.fetch_rest_check_runs(repo, head, gh_text_fn=_land_gh_text)
        if not runs_complete:
            _detail = _last_gh_err[-1] if _last_gh_err else "incomplete or invalid check-runs pagination"
            raise Failure(f"could not read the check-runs at {head[:12]}: {_detail}")
        surface_verdict, surface_guard_state, surface_files_state = _sp.evaluate_surface_policy(
            repo,
            pr,
            head_sha=head,
            expected_base_ref=base,
            live_head_sha=head,
            live_base_ref=base,
            base_sha=d.get("baseRefOid"),
            changed_files=d.get("changedFiles"),
            diff_text=raw.decode("utf-8", "replace"),
            check_runs=runs,
            check_runs_complete=runs_complete,
            gh_text_fn=_land_gh_text,
        )
        groups, in_flight, failed, untested, not_tested = check_state(runs)
        # ⛔ ONLY WHEN THERE IS A RED, so the common green path pays NO extra API call: a PR with
        # no failing check has no base-relative question to ask. One call, never one per check.
        # The RED population here is `groups`' completed non-green non-untested members — the same
        # predicate `check_state` uses to build `failed`, restated because we need the RUN (for its
        # `started_at`), not just its name. `status == "completed"` is load-bearing: an in-flight
        # attempt has no `started_at`, and admitting one would put a `None` into the partition.
        if failed:
            red_runs = [
                r
                for r in groups
                if r.get("status") == "completed"
                and r.get("conclusion") not in GREEN + UNTESTED
            ]
            checks_base_tip = base_tip_committed_at(repo, base, repo_dir)
            checks_base = partition_reds_by_base(red_runs, checks_base_tip)
        # A record that NAMES its merge base (clean-low, #1348) must be bound to
        # the SAME merge base the PR has now: a base repoint leaves every
        # head-bound check passing while the certified diff is no longer the diff
        # that would merge. This mirrors the rail's own pre-unit arm (B10). A
        # `clean`/`clean-micro` record carries no base field, so this cannot fire
        # for it — the same declared residual the rail documents.
        rec_mb = (record or {}).get("merge_base_sha")
        if rec_mb and head_matches((record or {}).get("head_sha"), head):
            # merge_base_of() raises when the read cannot be taken, so `live_mb` is a
            # MEASURED sha here and only a real difference is a repoint.
            live_mb = merge_base_of(repo, base, head, repo_dir)
            base_repointed = live_mb != rec_mb

    else:
        comments = fetch_pr_comments(repo, pr, repo_dir) if _gate_key() else []
        remote_channels = read_remote_records(
            repo, pr, d.get("body") or "", comments, head=head, live_diff=""
        )
        record, record_file = _select_record(local_rec, local_file, remote_channels, head, live_diff="")

    binding = record_binding(record, head, live_diff)
    if state != "OPEN":
        verdict = f"BLOCKED(not-open:{state})"
    elif draft:
        verdict = "BLOCKED(draft)"
    elif d.get("mergeable") == "CONFLICTING" or d.get("mergeStateStatus") == "DIRTY":
        # A conflict is a definite blocker: `gh pr update-branch` refuses and the
        # merge cannot happen. `UNKNOWN` is transient (GitHub computes
        # mergeability lazily), so it is deliberately NOT read as a conflict.
        verdict = "BLOCKED(merge-conflict)"
    elif base_repointed:
        verdict = "BLOCKED(base-repointed)"
    elif not runs:
        # AN EMPTY SURFACE IS UNMEASURED, NOT GREEN — the same rule
        # `admin-merge.sh` applies. Nothing ran at this head, so nothing about it
        # has been checked and no green can be read from the absence.
        verdict = "BLOCKED(checks-unmeasured)"
    elif failed:
        # ⛔ THE VERDICT IS DELIBERATELY UNCHANGED, and `checks-base:` below carries the base-relative
        # fact instead. A first version of this minted a `…-at-superseded-base` reason here, which
        # told an operator "a re-run is the remedy, not a fix to this PR" for #4261 — a PR whose real
        # blocker was a MISSING REVIEW RECORD that no re-run can mint. A report may not advise a
        # remedy it cannot prove; the partition it prints is falsifiable, the advice was not.
        verdict = "BLOCKED(checks-failed)"
    elif in_flight:
        verdict = "BLOCKED(checks-in-flight)"
    elif untested:
        verdict = "BLOCKED(checks-untested)"
    else:
        verdict = binding

    return {
        "pr": str(pr),
        "repo": repo,
        "state": state,
        "draft": draft,
        "head": head,
        "branch": d.get("headRefName") or "",
        "base": base,
        "mergeable": d.get("mergeable"),
        "merge_state": d.get("mergeStateStatus"),
        "record": record,
        "record_file": record_file,
        "live_diff": live_diff,
        "checks_total": len(runs),
        "in_flight": in_flight,
        "failed": failed,
        "untested": untested,
        "not_tested": not_tested,
        "base_repointed": base_repointed,
        "checks_base": checks_base,  # (started_before_base_move, started_after_or_unknown, measured)
        "checks_base_tip": checks_base_tip,
        "surface_verdict": surface_verdict,
        "surface_guard_state": surface_guard_state,
        "surface_files_state": surface_files_state,
        "binding": binding,
        "verdict": verdict,
    }


def report(res):
    rec = res["record"] or {}
    print(
        f"PR {res['pr']}  repo={res['repo']}  state={res['state']}  "
        f"draft={str(res['draft']).lower()}  mergeable={res['mergeable']}  "
        f"mergeState={res['merge_state']}  head={res['head'][:12]}  "
        f"branch={res['branch']}  base={res['base']}"
    )
    if res["record"] is None:
        print(f"record: NONE ({res['record_file'] or 'no record file'})")
    else:
        # ⛔ COERCE AT THE PRINT BOUNDARY TOO (P1, fresh review). `head_matches()` and
        # `record_binding()` were hardened against a non-string field, but this slice is one call
        # AFTER them: a legacy record with `"head_sha": 12345` computed a correct verdict and then
        # raised `TypeError: 'int' object is not subscriptable` — exit 1 with a traceback, on the
        # one tool a merge-duty lane runs to decide whether it may land. The record is an
        # unqualified, hand-editable file, so every field read must be a `str` at the point of use.
        print(
            f"record: verdict={rec.get('verdict')} head={str(rec.get('head_sha') or '')[:12]} "
            f"diff={str(rec.get('diff_sha256') or '')[:12] or 'none'} "
            f"merge_base={str(rec.get('merge_base_sha') or '')[:12] or 'none'} "
            f"reviewed={rec.get('reviewed_at')} file={res['record_file']}"
        )
    print(f"live diff: {res['live_diff'][:12] or 'none'}")
    if res["state"] == "OPEN" and not res["draft"]:
        print(
            f"checks: total={res['checks_total']} in-flight={res['in_flight']} "
            f"failed(newest)={res['failed']} untested(newest)={res['untested']} "
            f"not-tested(newest)={len(res['not_tested'])}"
        )
        # Only printed when the question was ASKED (there is a red) — so its absence never reads as
        # "the checks measured the current base". ⛔ NO REMEDY IS ADVISED HERE, and no re-run is
        # named as one: a re-run replays the SAME merge commit (`GITHUB_SHA`), so it re-measures the
        # stale base and cannot clear an inherited red — only flake clears. See the function docstring.
        if res.get("failed"):
            sup, live, measured = res.get("checks_base") or ([], [], False)
            if not measured:
                print(
                    "checks-base: UNMEASURED (the base branch tip could not be read) — no red is "
                    "claimed to predate the base move"
                )
            else:
                # ⛔ THE FIELD NAMES ARE THE LITERAL FACT — which attempts started before the base
                # tip moved — and deliberately not "superseded", which asserts a CAUSE the timestamps
                # cannot establish. `pipeline-compliance` lands in the first list for #4261 and nothing
                # any run does mints a record; the partition says where the timestamps fall.
                print(
                    # `measured` is True only when the tip parsed, so `checks_base_tip` is a real
                    # timestamp here — there is no 'UNREADABLE' fallback to print (an earlier version
                    # had one, and it was dead code no assertion could reach).
                    f"checks-base: base-tip-committed={res.get('checks_base_tip')} "
                    f"started-before-base-move={sup} started-after-or-unknown={live} "
                    "(a red that started before the base tip moved was measured against a base "
                    "that has since moved — but a re-run replays THIS SAME merge commit, so it "
                    "re-measures the old base and an inherited red survives it: this is a fact "
                    "about WHEN it ran, never an attribution of why it failed, and never advice "
                    "to skip a fix that is owed)"
                )
        if res["base_repointed"]:
            print("base: the record's merge base is not this PR's merge base (repointed or rewritten)")
    else:
        print("checks: not read (PR is not an open, non-draft pull request)")
    print(f"record-binding: {res['binding']}")
    print(f"VERDICT: {res['verdict']}")


def build_parser():
    p = argparse.ArgumentParser(
        prog="landability.py",
        description=(
            "Does this PR's recorded review still bind its head, and are its "
            "checks clear? Prints record-binding + VERDICT."
        ),
        epilog="VERDICT words: " + " / ".join(("AT", "CARRY", "NEEDS-REVIEW", "BLOCKED")),
    )
    p.add_argument("pr", help="pull request number")
    p.add_argument("--repo", default=None, help="owner/name (default: gh repo view in --repo-dir)")
    p.add_argument("--repo-dir", default=".", help="checkout to read the normalizer from (default: .)")
    return p


def main(argv=None):
    args = build_parser().parse_args(argv)
    if not str(args.pr).isdigit():
        print(f"landability: PR must be numeric (got {args.pr!r})", file=sys.stderr)
        return 2
    repo_dir = os.path.abspath(os.path.expanduser(args.repo_dir))
    try:
        if not os.path.isdir(repo_dir):
            raise Failure(f"--repo-dir is not a directory: {repo_dir}")
        repo = resolve_repo(args.repo, repo_dir)
        normalizer = resolve_normalizer(repo_dir)
        report(check(args.pr, repo, repo_dir, normalizer))
    except Failure as exc:
        print(f"GH-FAIL {exc}", file=sys.stderr)
        return 2
    except Exception as exc:  # noqa: BLE001 — see the comment; this IS the documented contract
        # ⛔ THE DOCUMENTED CONTRACT IS "0 = a verdict was printed; 2 = it could not answer" (P1,
        # fresh review). Anything the `Failure` path does not name used to escape as an
        # undocumented exit 1 with a traceback, and `bulk.py` catches only `Failure`, so it also
        # aborted a whole batch. An unexpected exception means NO verdict was answered — that is
        # exit 2, named, never a guess and never a crash. `SystemExit`/`KeyboardInterrupt` are
        # BaseExceptions and still propagate, so Ctrl-C is not swallowed here.
        print(f"GH-FAIL {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
