#!/usr/bin/env python3
"""batch-land.py — drive a GROUP of pull requests through the landing rail, in one round.

WHAT PROBLEM THIS SOLVES (agent-infra#4176, the owner's directive of 2026-11-20)
-------------------------------------------------------------------------------
Landing was decided ONE PR AT A TIME. Each candidate got its own rail run, its own base
integration and its own merge, so the first landing moved `main` and re-conflicted the rest of the
queue: measured, `five merges landed and left eight of eleven open PRs CONFLICTING`. The related
cost is re-reviews: a fixer (or a base move) pushes, the head moves, and the head-bound attestation
dies even when the reviewed DIFF is unchanged.

This driver answers, for a whole group, in ONE landability read (`bulk.plan`, the same
implementation `bulk.py` prints), which PRs the rail can take right now; then it lands exactly
those, in order, ONE rail at a time, through `rail-bg.sh` — which drives `scripts/atomic-land.sh`,
the FULL landing unit (base update → CI wait → record carry-forward → admin-merge).

⛔ DEFAULT MODE IS A THROUGHPUT CHANGE, NEVER A GATE CHANGE. Without `--review-gated`, nothing here
bypasses CI, the review gate or the attestation: every rail run inside is `atomic-land.sh`, which
re-reads the lane terminal, the base comparison, the evaluated tree and the evidence exactly as it
does when a human runs it. What batching removes is the *repeated work*: one landability read instead
of one per PR, and an ORDER so a sibling's landing does not race the next PR's base integration.
Under explicit `--review-gated` (OVERRIDES: full-CI-wait precondition, owner ruling 2026-12-10),
opted-in repos may land verified `AT`/`CARRY` non-conflicting PRs via `gh pr merge --squash --admin
--match-head-commit` (with API merged read-back and per-row `CARRY` re-validation after sibling
merges) while remaining fail-closed on draft, conflict, missing attestation, head mismatch,
unmeasured checks, and any failed/in-flight/cancelled/stale/skipped `surface-guard`.

FAIL CLOSED, AND "REFUSE THE BATCH" MEANS REFUSE ALL OF IT
----------------------------------------------------------
The rule from #4176 is explicit: *anything that cannot be verified must refuse the batch, not skip
the PR*. So a row this driver could not READ (`BLOCKED(unreadable)` — a `gh` failure, a record it
cannot parse) refuses the WHOLE batch (exit 3, nothing dispatched). A row it read and found
unlandable (`NEEDS-REVIEW`, `BLOCKED(checks-in-flight)`, …) is a *verified answer*: it is named in
the plan with its reason and left out of the dispatch — that is a decision about that PR, not an
unverifiable one about the group. A head that no longer matches the live head refuses the batch too:
the group was planned against revisions that no longer exist, and the rail would be asked to land
code nobody planned for. Those heads come from BOTH sources — the `head` column of `--prs-file`
(what `auto-rail.sh` supplies) and `--expect-head`, which is merged over it and wins on a clash — so
the file's own plan is re-checked against the live heads, not just a pin the caller thought to pass.

EXIT CODES
----------
  0  every LAND row landed — or, with --dry-run, the plan was printed (NOTHING was dispatched, so a
     plan that contains LAND rows also exits 0 there: on this path `0` means "the plan printed", never
     "landed"). A row the PLAN refused (NEEDS-REVIEW, BLOCKED(...)) does not affect the exit in either
     direction — it is a verified answer, printed in the plan.
  1  the batch ran and at least one LAND row did not land (refused by the rail / killed / still running
     at the bound), or NO row was landable at all
  2  usage or environment error (no rail, no normalizer, unreadable --prs-file, unreadable --repo-dir)
  3  the batch was REFUSED before anything was dispatched (an unverifiable row, or a head mismatch)

USAGE
-----
  batch-land.py [--repo owner/name] [--repo-dir PATH] [--land-dir PATH] [--out-dir PATH]
                [--jobs N] [--rail-max S] [--max-kills N] [--review-gated] [--dry-run]
                [--expect-head PR=sha,...] [--prs-file FILE] [pr...]

  --repo        the PR's repo (default: `gh repo view` in --repo-dir)
  --repo-dir    the checkout carrying scripts/lib/diff-normalize.py — the ONE implementation of the
                review-evidence normalization (agent-infra #1362 D1). NEVER the PR's repo.
  --land-dir    the tree carrying atomic-land.sh (default: the checkout/farm this script lives in)
  --out-dir     where the per-PR rail verdict files are written when the input carries no path
  --rail-max S  per-PR wall bound. A rail still running at the bound has its recorded rail pid
                TERM'd — but ONLY after that pid's argv is fenced: it must NAME `atomic-land.sh` AND
                carry `<pr>` as a standalone token (the pid rail-run records is the RECORDER's
                subshell, which `exec`s the rail, so its argv is the rail's own). A pid that cannot
                be proven to still be THAT rail is NOT signalled, and rail-run records `killed` when
                it is (its own state — this driver invents nothing).
  --max-kills N bound the kills recorded against ONE head in the head-keyed ledger (default 2; refuses
                < 1). At the cap the head is SKIPPED (`state=skipped verdict=bound-kills`) rather than
                re-driven, because a wedge that reproduces at one revision reproduces on every pass — a
                NEW head re-arms it (the ledger is keyed on the head).
  --dry-run     print the plan and dispatch nothing.

The input is PR numbers on the command line, or a `--prs-file` whose FIRST column is a PR number
(# comments and blank lines skipped, so `gh pr list` output and a hand-typed list both work).
`auto-rail.sh` supplies the richer form, `pr<TAB>head<TAB>out-file`, which is also accepted — and
its SECOND column is LOAD-BEARING: it is folded into the expect map (with `--expect-head` merged
over it), so a file whose planned head is no longer the live head refuses the whole batch.
"""

from __future__ import annotations

import argparse
import importlib.util
import os
import re
import sys
from pathlib import Path

_LANDING_DIR = os.path.dirname(os.path.abspath(__file__))
if _LANDING_DIR not in sys.path:
    sys.path.append(_LANDING_DIR)

import bulk  # noqa: E402  (sibling import by absolute path above)
import landability  # noqa: E402


def _load_surface_policy():
    if "surface_policy" in sys.modules:
        return sys.modules["surface_policy"]
    sp_path = Path(__file__).resolve().parent.parent / "orchestrator-harness" / "surface_policy.py"
    spec = importlib.util.spec_from_file_location("surface_policy", sp_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load surface_policy.py from {sp_path}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["surface_policy"] = mod
    spec.loader.exec_module(mod)
    return mod

PR_COL = re.compile(r"^\s*(\d+)\b")
# The rail's own words for the refusals that only a NEW HEAD can change — `auto-rail.sh`'s
# `cooldown_for` greps its per-PR verdict file for exactly these tokens to choose the long cooldown.
# A batch result is transcribed into that same file, so the same vocabulary is what keeps the
# cooldown honest rather than shortening every batched refusal to the transient retry.
HEAD_ONLY_TOKENS = re.compile(r"CONFLICT|DRAFT|DENIED", re.IGNORECASE)
# `killed` is rail-run's own state (its exit code 21) — never a refusal, and never a landing.
TERMINAL_BAD = ("refused", "killed", "gone-without-verdict", "exited-zero", "unknown", "")


def die(msg, code=2):
    print(f"batch-land: {msg}", file=sys.stderr)
    return code


def read_input(path, cli_prs):
    """-> list of (pr, expect_head|None, out_path|None). Raises OSError on an unreadable file."""
    rows = []
    text = ""
    if path:
        if path == "-":
            text = sys.stdin.read()
        else:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                text = fh.read()
    for line in text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        m = PR_COL.match(line)
        if not m:
            continue
        fields = [f for f in line.split("\t")]
        head = fields[1].strip() if len(fields) > 1 else ""
        out = fields[2].strip() if len(fields) > 2 else ""
        rows.append((m.group(1), head or None, out or None))
    for pr in cli_prs:
        if not pr.isdigit():
            raise ValueError(f"PR must be numeric (got {pr!r})")
        rows.append((pr, None, None))
    seen, out = set(), []
    for r in rows:
        if r[0] in seen:
            continue
        seen.add(r[0])
        out.append(r)
    return out


def parse_expect(spec):
    """`--expect-head 3=<sha>,7=<sha>` -> {pr: sha}. A malformed spec is a usage error."""
    if not spec:
        return {}
    out = {}
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "=" not in part:
            raise ValueError(f"--expect-head entry {part!r} is not PR=sha")
        pr, sha = part.split("=", 1)
        pr, sha = pr.strip(), sha.strip().lower()
        if not pr.isdigit() or not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise ValueError(f"--expect-head entry {part!r} is not PR=<40-hex sha>")
        out[pr] = sha
    return out


def find_up(start, rel):
    """Walk up from `start` for the first `<dir>/rel` that exists. The farm and a checkout are both
    covered by one walk: on the farm the landing instruments are `$DEST/scripts/landing/` beside a
    flat `$DEST/scripts/atomic-land.sh`, and in a checkout `repo/scripts/landing/` beside
    `repo/scripts/atomic-land.sh` — the shared ancestor differs, the relative shape does not."""
    d = os.path.abspath(start)
    while True:
        cand = os.path.normpath(os.path.join(d, rel))
        if os.path.isfile(cand):
            return cand
        parent = os.path.dirname(d)
        if parent == d:
            return None
        d = parent


def rail_bg_path():
    here = os.path.dirname(os.path.abspath(__file__))
    cand = os.path.join(here, "rail-bg.sh")
    return cand if os.path.isfile(cand) else None


def find_land_dir(explicit):
    """The directory carrying `atomic-land.sh` — `scripts/` in a checkout, `$DEST/scripts` on the farm.

    The return value is the directory that HOLDS the rail, and the caller passes it to `rail-bg.sh` as
    `LAND_RAIL` explicitly, so neither the farm's flat layout nor a checkout's nested one has to be
    guessed by the rail CLI. Both layouts are found by the same walk-up from this file's own directory
    because the relative shape is shared: `<something>/scripts/landing/` sits beside `atomic-land.sh`
    one directory up in a checkout AND on a farm.
    """
    if explicit:
        for cand in (os.path.join(explicit, "scripts", "atomic-land.sh"), os.path.join(explicit, "atomic-land.sh")):
            if os.path.isfile(cand):
                return os.path.dirname(cand)
        return None
    here = os.path.dirname(os.path.abspath(__file__))
    p = find_up(here, "atomic-land.sh")
    return os.path.dirname(p) if p else None


def landability_repo_dir(explicit):
    """The checkout whose `scripts/lib/diff-normalize.py` the review contract is defined in."""
    if explicit:
        return explicit
    here = os.path.dirname(os.path.abspath(__file__))
    p = find_up(here, os.path.join("scripts", "lib", "diff-normalize.py"))
    if not p:
        return None
    return p[: -len("/scripts/lib/diff-normalize.py")]


def row_record(rec):
    """(record verdict, reviewed head, diff_sha256, findings) from a landability row — coerced at the
    print boundary like `landability.report` does, because the record is an unqualified, editable
    file."""
    if not isinstance(rec, dict):
        return ("", "", "", "")
    diff = rec.get("diff_sha256")
    findings = rec.get("findings")
    return (
        str(rec.get("verdict") or ""),
        str(rec.get("head_sha") or ""),
        str(diff or "") if isinstance(diff, str) else "",
        str(findings) if isinstance(findings, (int, str)) and str(findings) else "",
    )


CI_ONLY_BLOCKS = frozenset({
    "BLOCKED(checks-failed)",
    "BLOCKED(checks-in-flight)",
    "BLOCKED(checks-untested)",
})


def _surface_guard_blocked(row, repo=""):
    """Delegate Option A+ surface gating unconditionally to surface_policy.row_surface_blocked()."""
    return _load_surface_policy().row_surface_blocked(row, fallback_repo=repo)


def plan_rows(rows, expect, review_gated=False, repo=""):
    """Split the bulk read into LAND / REFUSED / UNVERIFIABLE, and re-check the expected heads.

    OVERRIDES: full-CI-wait precondition in `batch-land.py` — owner ruling 2026-12-10: under
    `--review-gated`, a non-draft, non-conflicting PR with a verified `AT` or `CARRY` review
    record (and without a failed, in-flight, untested, or not-tested `surface-guard`) may
    batch-land without waiting on bloated CI.
    """
    land, refused, unverifiable, mismatched = [], [], [], []
    for r in rows:
        pr = str(r["pr"])
        if "error" in r:
            unverifiable.append((pr, r.get("error") or "unreadable"))
            continue
        live = str(r.get("head") or "").lower()
        if pr in expect and live != expect[pr]:
            mismatched.append((pr, expect[pr], live))
            continue
        verdict = r.get("verdict") or "UNKNOWN"
        binding = r.get("binding") or ""
        if _surface_guard_blocked(r, repo=repo):
            sv = r.get("surface_verdict") or "MISSING"
            refused.append((pr, f"BLOCKED(surface-policy:{sv})"))
        elif verdict in ("AT", "CARRY"):
            land.append(r)
        elif review_gated and verdict in CI_ONLY_BLOCKS and binding in ("AT", "CARRY"):
            land.append(r)
        else:
            refused.append((pr, verdict))
    return land, refused, unverifiable, mismatched


def audit_line(r, action, reason=""):
    rv, rh, rdiff, rfind = row_record(r.get("record"))
    return (
        "BATCH-ROW pr={pr} action={action}{reason} verdict={verdict} binding={binding} "
        "head={head} diff={diff} findings={find} record_verdict={rv} record_head={rh}".format(
            pr=r.get("pr"),
            action=action,
            reason=f" reason={reason}" if reason else "",
            verdict=r.get("verdict"),
            binding=r.get("binding"),
            head=str(r.get("head") or "")[:12] or "-",
            diff=str(r.get("live_diff") or "")[:12] or "-",
            find=rfind or "-",
            rv=rv or "-",
            rh=rh[:12] or "-",
        )
    )


def kill_ledger(out_dir, repo, pr, head):
    slug = re.sub(r"[^A-Za-z0-9._-]", "-", repo)
    return os.path.join(out_dir or ".", f"batch-bound-kills-{slug}-{pr}-{head[:12]}")


def rail_pid_identity(pid, pr):
    """Is `pid` STILL the rail this driver recorded? -> (fenced: bool, argv: str).

    `rail_pid` is read out of rail-run's own row and the signal may be sent up to `--rail-max`
    later, so the NUMBER alone proves nothing: pids are reused, and signalling a stranger is
    unrecoverable.

    ⛔ THE IDENTITY IS THE **RAIL'S** OWN ARGV, NOT THE RECORDER'S (#4176 review round 2, P1). This
    fence used to require `rail-run.sh` + `__exec`, which is the argv the RECORDER starts with — but
    `rail_pid` is the pid of the recorder's SUBSHELL, and that subshell `exec`s the rail: `rail-run.sh`
    runs `( trap - HUP TERM INT; exec bash "$rail" "$@" ) &` and records `railpid=$!`
    (`scripts/rail-run.sh`:1232-1234). After the `exec` the live argv is
    `bash <…>/atomic-land.sh <PR> …`, which matches NEITHER token — so the fence never matched, every
    bound answered `NOT-KILLED`, the ledger never armed, and a batched rail had NO lifetime bound at
    all (the batch path launches `rail-run.sh` directly, never through `lane-bound.sh`), re-introducing
    #4001 and breaking the "one ordered round" invariant.

    So: `ps` must SUCCEED, the argv must name `atomic-land.sh`, AND this row's PR must appear as a
    STANDALONE token. The last clause is what keeps a recycled pid that happens to be another PR's rail
    from being signalled.

    ⛔ THIS ABSTAINS, IT DOES NOT GUESS — the same direction `scripts/lib/pid-identity.sh` (#1178)
    takes for the fleet's other kill path: a failed `ps`, empty output, or an argv that does not
    match is UNCERTAINTY, never evidence of death and never licence to signal.
    """
    try:
        r = run(["ps", "-p", str(pid), "-o", "args="])
    except OSError:
        return (False, "")
    if r.returncode != 0:
        return (False, "")
    argv = (r.stdout or "").strip()
    if not argv:
        return (False, "")
    if "atomic-land.sh" not in argv:
        return (False, argv)
    if not re.search(r"\s%s(?:\s|$)" % re.escape(str(pr)), argv):
        return (False, argv)
    return (True, argv)


def record_kill(out_dir, led_path, head, pid, argv):
    """Append one kill to the head-keyed ledger. NEVER raises.

    ⛔ THE LEDGER IS AN OPTIMISATION, THE LANDINGS ARE THE JOB. `write_out` has always swallowed
    `OSError`; this append did not, so a `PermissionError` on `--out-dir` (or on the CWD-relative
    default) killed the driver BETWEEN rows — the remaining LAND rows were never dispatched, no
    BATCH-SUMMARY was printed, and the `--max-kills` cap could never arm. A loud line instead.
    """
    try:
        os.makedirs(out_dir or ".", exist_ok=True)
        with open(led_path, "a", encoding="utf-8") as fh:
            fh.write(f"{head}\t{pid}\t{argv}\n")
        return True
    except OSError as exc:
        print(
            f"BATCH-LEDGER-FAILED path={led_path}: {exc} — the kill was made but NOT counted, so "
            f"--max-kills cannot arm at this head; the group continues",
            file=sys.stderr,
        )
        return False


def kill_count(path):
    """Rows in this head's kill ledger.

    ⛔ ABSENT IS NOT UNREADABLE (review cycle 14, P2). No ledger file means this head has never been
    killed, so 0 is a MEASUREMENT. A ledger that EXISTS but cannot be read — a directory at that path,
    a mode we cannot open, a decode error — is UNCERTAINTY, and this used to answer 0 for it too, which
    made `--max-kills` silently unable to arm: a head that deterministically wedges at its rail bound
    was then re-driven every pass for ever, the exact #4001 shape the knob exists to stop. So an
    unreadable ledger RAISES and the caller refuses that row, because a bound that cannot be counted
    must not report "room left". Same discipline as `rail_pid_identity`: a failed read is UNCERTAINTY,
    never evidence of death.
    """
    try:
        fh = open(path, "r", encoding="utf-8")
    except FileNotFoundError:
        # ⛔ `FileNotFoundError` IS NOT THE SAME QUESTION AS "NO LEDGER". It is raised BOTH when no
        # file is there (the measurement this returns 0 for — `record_kill` creates the file and its
        # parents before ever writing a row, so a head that was killed has one) AND when the path is a
        # DANGLING SYMLINK: found, pointed at nothing, resolvable by nobody. Returning 0 for that second
        # case is the same defect the docstring above forbids one level down — a bound that cannot be
        # counted reporting "room left" — so the two are separated here rather than conflated.
        if os.path.lexists(path):
            raise
        return 0
    with fh:
        return sum(1 for ln in fh if ln.strip())


def run(cmd, env=None, timeout=None):
    """One subprocess, no shell — the driver composes argv itself, so nothing is word-split twice."""
    import subprocess

    return subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=timeout)


def _confirm_merged(repo, pr, timeout=60):
    """Positive API read-back of merged state (#1549) — never infer merged from merge rc alone."""
    import json
    try:
        v = run(["gh", "pr", "view", pr, "--repo", repo, "--json", "state,mergedAt"], timeout=timeout)
    except Exception:
        return "UNREADABLE"
    if v.returncode != 0:
        return "UNREADABLE"
    try:
        d = json.loads(v.stdout or "{}")
    except Exception:
        return "UNREADABLE"
    if d.get("state") == "MERGED" or d.get("mergedAt"):
        return "true"
    if d.get("state") in ("OPEN", "CLOSED"):
        return "false"
    return "UNREADABLE"


def drive_review_gated(land, args, repo, repo_dir=None, normalizer=None):
    """Land verified AT/CARRY PRs sequentially via `--squash --admin --match-head-commit`."""
    import subprocess

    landed, bad = [], []
    for r in land:
        pr = str(r["pr"])
        head = str(r.get("head") or "")
        rv, _rh, rdiff, _rfind = row_record(r.get("record"))
        # Re-validate CARRY rows after a prior sibling merged, because main moved and the diff may
        # no longer match the certified diff_sha256.
        if landed and r.get("binding") == "CARRY" and repo_dir and normalizer:
            try:
                fresh = landability.check(pr, repo, repo_dir, normalizer)
            except Exception as exc:
                write_out(args, repo, pr, f"BATCH-RAIL pr={pr} mode=review-gated head={head} state=refused rc=2 confirmed_merged=false\nCARRY-REVALIDATE-FAILED: {exc}\n")
                print(f"BATCH-RESULT pr={pr} head={head[:12]} state=refused reason=carry-revalidate-failed", flush=True)
                bad.append(pr)
                continue
            re_land, _re_ref, _re_unv, _re_mis = plan_rows([fresh], {pr: head.lower()}, review_gated=True, repo=repo)
            if not re_land:
                write_out(args, repo, pr, f"BATCH-RAIL pr={pr} mode=review-gated head={head} state=refused rc=1 confirmed_merged=false\nCARRY-STALE verdict={fresh.get('verdict')} binding={fresh.get('binding')}\n")
                print(f"BATCH-RESULT pr={pr} head={head[:12]} state=refused reason=carry-stale verdict={fresh.get('verdict')} binding={fresh.get('binding')}", flush=True)
                bad.append(pr)
                continue
        # Live Option A+ re-check right before direct merge (#4747): never trust a stale surface_verdict.
        _sp = _load_surface_policy()
        effective_repo = r.get("repo") or repo
        try:
            sp_active = _sp.is_active_repo(effective_repo)
        except Exception as exc:
            write_out(args, repo, pr, f"BATCH-RAIL pr={pr} mode=review-gated head={head} state=refused rc=2 confirmed_merged=false\nSURFACE-POLICY-REFUSED error={exc}\n")
            print(f"BATCH-RESULT pr={pr} head={head[:12]} state=refused reason=surface-policy-error error={exc}", flush=True)
            bad.append(pr)
            continue
        if sp_active:
            expected_base = str(r.get("base") or "").strip()
            if not _sp.verdict_allows_land(r.get("surface_verdict")) or not expected_base:
                sv_plan = r.get("surface_verdict") or "MISSING"
                write_out(args, repo, pr, f"BATCH-RAIL pr={pr} mode=review-gated head={head} state=refused rc=1 confirmed_merged=false\nSURFACE-POLICY-REFUSED verdict={sv_plan} base={expected_base or '-'}\n")
                print(f"BATCH-RESULT pr={pr} head={head[:12]} state=refused reason=surface-policy-refused verdict={sv_plan}", flush=True)
                bad.append(pr)
                continue

            def _bl_gh_text(gh_args):
                gres = run(["gh", *gh_args], timeout=args.rail_max)
                if gres.returncode != 0:
                    raise RuntimeError((gres.stderr or gres.stdout or "").strip()[:200])
                return gres.stdout or ""

            try:
                live_verdict, _, _ = _sp.evaluate_surface_policy(
                    effective_repo,
                    pr,
                    head_sha=head,
                    expected_base_ref=expected_base,
                    gh_text_fn=_bl_gh_text,
                )
            except Exception as exc:
                write_out(args, repo, pr, f"BATCH-RAIL pr={pr} mode=review-gated head={head} state=refused rc=2 confirmed_merged=false\nSURFACE-POLICY-REFUSED error={exc}\n")
                print(f"BATCH-RESULT pr={pr} head={head[:12]} state=refused reason=surface-policy-error error={exc}", flush=True)
                bad.append(pr)
                continue
            if not _sp.verdict_allows_land(live_verdict):
                write_out(args, repo, pr, f"BATCH-RAIL pr={pr} mode=review-gated head={head} state=refused rc=1 confirmed_merged=false\nSURFACE-POLICY-REFUSED verdict={live_verdict}\n")
                print(f"BATCH-RESULT pr={pr} head={head[:12]} state=refused reason=surface-policy-refused verdict={live_verdict}", flush=True)
                bad.append(pr)
                continue
        print(
            f"BATCH-DISPATCH pr={pr} mode=review-gated head={head[:12]} binding={r.get('binding')} "
            f"verdict={r.get('verdict')} record_verdict={rv or '-'}",
            flush=True,
        )
        try:
            res = run(
                [
                    "gh", "pr", "merge", pr,
                    "--repo", repo,
                    "--squash", "--admin",
                    "--match-head-commit", head,
                ],
                timeout=args.rail_max,
            )
            out = (res.stdout or "") + (res.stderr or "")
            rc = res.returncode
        except subprocess.TimeoutExpired as exc:
            out = f"TIMEOUT after {args.rail_max}s: {exc}"
            rc = 124
        confirmed = _confirm_merged(repo, pr)
        merged_ok = (rc == 0) and (confirmed == "true")
        state = "landed" if merged_ok else ("killed" if rc == 124 else "refused")
        head_only = "CONFLICTED\n" if (not merged_ok and re.search(r"conflict|not mergeable|DIRTY", out, re.I)) else ""
        tail = f"\n{head_only}" if head_only else ""
        combined = (
            f"BATCH-RAIL pr={pr} mode=review-gated head={head} state={state} rc={rc} "
            f"confirmed_merged={confirmed}{tail}\n{out}"
        )
        write_out(args, repo, pr, combined)
        print(
            f"BATCH-RESULT pr={pr} head={head[:12]} diff={rdiff[:12] or '-'} state={state} "
            f"rc={rc} merged={confirmed} verdict={r.get('verdict')}",
            flush=True,
        )
        if merged_ok:
            landed.append(pr)
        else:
            bad.append(pr)
    return landed, bad


def drive(land, args, repo, land_dir, rail_bg, out_dir):
    """Land the rows in order, ONE rail at a time. Returns `(landed, bad)`."""
    import subprocess  # local: the module stays importable without a subprocess in the pure plan path

    env = dict(os.environ)
    env["LAND_REPO"] = repo
    env["LAND_DIR"] = land_dir
    env["LAND_RAIL"] = os.path.join(land_dir, "atomic-land.sh")
    env.setdefault("LAND_LOG_DIR", os.path.join(out_dir or "/tmp", "pi-batch-land"))
    os.makedirs(env["LAND_LOG_DIR"], exist_ok=True)

    landed, bad = [], []
    for r in land:
        pr = str(r["pr"])
        head = str(r.get("head") or "")
        rv, _rh, rdiff, rfind = row_record(r.get("record"))
        print(
            f"BATCH-DISPATCH pr={pr} head={head[:12]} binding={r.get('binding')} "
            f"verdict={r.get('verdict')} record_verdict={rv or '-'}",
            flush=True,
        )
        # ⛔ A HEAD THIS DRIVER HAS KILLED AT ITS BOUND REPEATEDLY IS NOT RE-DRIVEN (#4001's rule,
        # same knob, same key). A wedge that reproduces at one revision reproduces every time; the
        # driver's per-PR bound would otherwise re-kill it every pass and hold the group for ever.
        led = kill_ledger(args.out_dir, repo, pr, head)
        try:
            kills = kill_count(led)
        except (OSError, UnicodeDecodeError) as exc:
            # ⛔ UnicodeDecodeError is a ValueError, NOT an OSError — catching only OSError here would
            # let a corrupt ledger ABORT the whole group instead of refusing the one row, while the
            # docstring above (correctly) calls a decode error an unreadable-ledger case.
            print(
                f"BATCH-RESULT pr={pr} state=refused verdict=ledger-unreadable path={led}: {exc} — "
                f"the kill bound cannot be counted at this head, so it is not driven (uncertainty is "
                f"not 'room left under the cap')",
                flush=True,
            )
            bad.append(pr)
            continue
        if kills >= args.max_kills:
            print(
                f"BATCH-RESULT pr={pr} state=skipped verdict=bound-kills "
                f"kills={kills} cap={args.max_kills} — a NEW head re-arms it",
                flush=True,
            )
            bad.append(pr)
            continue
        start = run(["bash", rail_bg, "start", pr], env=env)
        if start.returncode != 0:
            write_out(args, repo, pr, f"BATCH-START-FAILED rc={start.returncode}\n{start.stdout}{start.stderr}")
            print(f"BATCH-RESULT pr={pr} state=start-failed rc={start.returncode}", flush=True)
            bad.append(pr)
            continue
        wait = run(["bash", rail_bg, "wait", pr, str(args.rail_max)], env=env)
        out = wait.stdout + wait.stderr
        state = "unknown"
        m = re.search(r"^RECOMMEND: \d+ (\S+)", out, re.M)
        if m:
            state = m.group(1).lower()
        # ⛔ THE BOUND IS ENFORCED, NOT MERELY REPORTED. `wait` returns rail-run's `running` code at
        # the bound; leaving that rail alive would hold this group (and the slot) for ever. The pid
        # comes from rail-run's OWN row, so the kill reaches the rail and rail-run records `killed` —
        # its verdict, not one invented here.
        if wait.returncode == 10 or "STILL RUNNING" in out:
            pid = ""
            pm = re.search(r"rail_pid=(\d+)", out)
            if pm:
                pid = pm.group(1)
            if pid:
                # ⛔ THE NUMBER IS NOT THE IDENTITY (#1178's rule, the same one `pid-identity.sh`
                # enforces for the other kill path). On ANY doubt nothing is signalled, no verdict is
                # invented for the row, and — crucially — NOTHING IS WRITTEN TO THE KILL LEDGER: a head
                # that never wedged must not be skipped on the next pass by a cap it never earned.
                fenced, pargv = rail_pid_identity(pid, pr)
                if not fenced:
                    print(
                        f"BATCH-BOUND pr={pr} head={head[:12]} elapsed>= {args.rail_max}s rail_pid={pid} "
                        f"NOT-KILLED pid={pid} reason=no-identity-fence — this pid does not provably name "
                        f"atomic-land.sh with PR {pr} as a standalone token (argv=[{pargv[:120] or 'unreadable'}]); "
                        "the rail's own state stands, no verdict is invented, and NO kill was recorded",
                        flush=True,
                    )
                    state = "pending"
                else:
                    print(
                        f"BATCH-BOUND pr={pr} head={head[:12]} elapsed>= {args.rail_max}s rail_pid={pid} "
                        f"fenced=[{pargv[:120]}] -> TERM",
                        flush=True,
                    )
                    signalled = False
                    try:
                        import signal

                        os.kill(int(pid), signal.SIGTERM)
                        signalled = True
                    except OSError as exc:
                        print(f"BATCH-BOUND pr={pr} could not TERM rail_pid={pid}: {exc}", flush=True)
                        # ⛔ A KILL THAT WAS NOT DELIVERED EARNS NO KILL CREDIT (#4176 review cycle 3, P2).
                        # `ESRCH` (the pid was reaped between the fence and the signal) or `EPERM` used
                        # to be recorded anyway, because `record_kill` ran unconditionally after the
                        # `try` — so an UNDELIVERED signal counted against the head, and two of them made
                        # `--max-kills` skip a head that had never wedged (`state=skipped
                        # verdict=bound-kills`) until a new head landed. A cap is only meaningful if a
                        # kill was actually MADE, so the record moved into the success path and the
                        # refusal says out loud that nothing was counted. The wait/re-read below still
                        # runs: the ROW's own state decides the verdict, not this driver.
                        print(
                            f"BATCH-BOUND pr={pr} NOT-KILLED pid={pid} reason=kill-failed "
                            "(nothing recorded)",
                            flush=True,
                        )
                    if signalled:
                        record_kill(out_dir, led, head, pid, pargv)
                    wait = run(["bash", rail_bg, "wait", pr, "120"], env=env)
                    out = wait.stdout + wait.stderr
                    m = re.search(r"^RECOMMEND: \d+ (\S+)", out, re.M)
                    state = m.group(1).lower() if m else "killed"
            else:
                print(
                    f"BATCH-BOUND pr={pr} head={head[:12]} could not read rail_pid from rail-run's row — "
                    "the rail is LEFT RUNNING and reported PENDING (an unkillable pid is not a refusal)",
                    flush=True,
                )
                state = "pending"
        confirmed = ""
        cm = re.search(r"^CONFIRMED merged=(\S+)", out, re.M)
        if cm:
            confirmed = cm.group(1)
        # ⛔ THE RAIL'S OWN TOKENS SURVIVE INTO THE PER-PR VERDICT FILE. `auto-rail.sh` chooses the
        # cooldown by grepping this file for CONFLICTED/DRAFT/DENIED; a batched refusal that threw the
        # rail's words away would be retried on the short cooldown for ever, which is the retry storm
        # this whole change removes.
        head_only = "CONFLICTED\n" if HEAD_ONLY_TOKENS.search(out) else ""
        tail = f"\n{head_only}" if head_only else ""
        combined = (
            f"BATCH-RAIL pr={pr} head={head} state={state} rc={wait.returncode} "
            f"confirmed_merged={confirmed or 'UNREADABLE'}{tail}\n{out}"
        )
        write_out(args, repo, pr, combined)
        merged_ok = state == "landed" and confirmed == "true"
        print(
            f"BATCH-RESULT pr={pr} head={head[:12]} diff={rdiff[:12] or '-'} state={state} "
            f"rc={wait.returncode} merged={confirmed or 'UNREADABLE'} verdict={r.get('verdict')}",
            flush=True,
        )
        if merged_ok:
            landed.append(pr)
        else:
            # A `landed` whose own recorded read did not confirm a merge is NOT a landing (#1549).
            bad.append(pr)
    return landed, bad


def write_out(args, repo, pr, text):
    path = args._out.get(pr)
    if not path:
        out_dir = args.out_dir or "/tmp"
        os.makedirs(out_dir, exist_ok=True)
        slug = re.sub(r"[^A-Za-z0-9._-]", "-", repo)
        path = os.path.join(out_dir, "batch-land-%s-%s.out" % (slug, pr))
    try:
        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)
    except OSError as exc:
        print(f"BATCH-OUT-FAILED pr={pr} path={path}: {exc}", file=sys.stderr)


def build_parser():
    p = argparse.ArgumentParser(
        prog="batch-land.py",
        description="Land a GROUP of PRs in one round through the rail (one landability read, ordered dispatch).",
    )
    p.add_argument("prs", nargs="*", help="PR numbers")
    p.add_argument("--repo", default=None, help="owner/name (default: gh repo view in --repo-dir)")
    p.add_argument("--repo-dir", default=None, help="checkout carrying scripts/lib/diff-normalize.py")
    p.add_argument("--land-dir", default=None, help="tree carrying atomic-land.sh")
    p.add_argument("--out-dir", default=None, help="where per-PR rail verdict files are written")
    p.add_argument("--prs-file", default=None, help="file of PR numbers, first column ('-' = stdin)")
    p.add_argument("--jobs", default="8", help="concurrent landability reads (default 8)")
    p.add_argument("--rail-max", default="3600", help="per-PR wall bound in seconds (default 3600)")
    p.add_argument("--max-kills", default="2", help="bound kills at one head before it is skipped (default 2)")
    p.add_argument("--expect-head", default=None, help="PR=sha,... the heads the group was planned against")
    p.add_argument("--review-gated", action="store_true", help="land AT/CARRY non-conflicting PRs via --admin without waiting on bloated CI")
    p.add_argument("--dry-run", action="store_true", help="print the plan, dispatch nothing")
    return p


def main(argv=None):
    args = build_parser().parse_args(argv)
    try:
        args.jobs = int(args.jobs)
        args.rail_max = int(args.rail_max)
        args.max_kills = int(args.max_kills)
    except ValueError as exc:
        return die(f"numeric option is not an integer ({exc})")
    if min(args.jobs, args.rail_max, args.max_kills) < 1:
        return die("--jobs, --rail-max and --max-kills must each be >= 1 (a zero is a stall, not a bound)")

    try:
        targets = read_input(args.prs_file, args.prs)
        # ⛔ THE FILE'S OWN HEAD COLUMN IS THE PLAN'S HEAD MAP. It used to be parsed and dropped, so
        # NOTHING compared the group's planned revisions to the live ones in production (auto-rail
        # never passes `--expect-head`) — while the docstring and README both promised the guard. The
        # file heads are the base; an explicit `--expect-head` is merged OVER them and wins on a clash
        # (the caller's pin is the more specific statement of what it planned against).
        expect = {pr: h.lower() for pr, h, _o in targets if h}
        expect.update(parse_expect(args.expect_head))
    except OSError as exc:
        return die(f"cannot read --prs-file {args.prs_file}: {exc}")
    except ValueError as exc:
        return die(str(exc))
    if not targets:
        return die("no PRs given — pass numbers, or --prs-file FILE")
    args._out = {pr: out for pr, _h, out in targets if out}

    repo_dir = landability_repo_dir(args.repo_dir)
    if not repo_dir or not os.path.isdir(repo_dir):
        return die(
            "cannot find the checkout carrying scripts/lib/diff-normalize.py (the review contract's "
            "ONE normalization, #1362 D1) — pass --repo-dir. Without it a CARRY answer is unprovable."
        )
    try:
        repo = landability.resolve_repo(args.repo, repo_dir)
        normalizer = landability.resolve_normalizer(repo_dir)
    except landability.Failure as exc:
        return die(str(exc))

    rows = bulk.plan([pr for pr, _h, _o in targets], repo_dir, repo, normalizer, args.jobs)
    land, refused, unverifiable, mismatched = plan_rows(rows, expect, review_gated=args.review_gated, repo=repo)

    # ── the plan, always printed: the group is the decision this driver exists to make ─────────
    print(
        f"BATCH-PLAN repo={repo} n={len(rows)} land={len(land)} refused={len(refused)} "
        f"unverifiable={len(unverifiable)} head-mismatch={len(mismatched)}"
    )
    by_pr = {str(r["pr"]): r for r in rows if "error" not in r}
    for r in land:
        print(audit_line(r, "LAND"))
    for pr, verdict in refused:
        print(audit_line(by_pr[pr], "REFUSED", verdict))
    for pr, err in unverifiable:
        print(f"BATCH-ROW pr={pr} action=UNVERIFIABLE reason={err}")

    # ⛔ FAIL CLOSED, GROUP-SCOPED (the #4176 constraint): an unverifiable row or a head that moved
    # under the plan refuses the WHOLE batch. Skipping the bad row and landing the rest would merge
    # a group the caller never verified.
    if unverifiable:
        for pr, err in unverifiable:
            print(f"BATCH-REFUSED pr={pr} reason=unverifiable detail={err}", file=sys.stderr)
        print("BATCH-REFUSED-VERDICT nothing dispatched — an unreadable row is not a PR to skip", file=sys.stderr)
        return 3
    if mismatched:
        for pr, want, live in mismatched:
            print(
                f"BATCH-REFUSED pr={pr} reason=head-mismatch planned={want[:12] or '-'} live={live[:12] or '-'}",
                file=sys.stderr,
            )
        print("BATCH-REFUSED-VERDICT nothing dispatched — the group was planned against heads that no longer exist", file=sys.stderr)
        return 3

    if args.dry_run:
        print(f"BATCH-DRY-RUN would land: {' '.join(str(r['pr']) for r in land) or '(none)'}")
        return 0
    if not land:
        print("BATCH-DONE landed=0 — no row was landable; the reasons above are the answer")
        return 1

    if args.review_gated:
        landed, bad = drive_review_gated(land, args, repo, repo_dir=repo_dir, normalizer=normalizer)
    else:
        rail_bg = rail_bg_path()
        if not rail_bg:
            return die("no rail-bg.sh beside this script — the batch driver cannot drive the rail")
        land_dir = find_land_dir(args.land_dir)
        if not land_dir:
            return die(
                "cannot find atomic-land.sh (the FULL landing unit) in --land-dir or above this script — "
                "refusing to drive the rail through anything else"
            )
        landed, bad = drive(land, args, repo, land_dir, rail_bg, args.out_dir)
    not_run = [str(r["pr"]) for r in land if str(r["pr"]) not in landed and str(r["pr"]) not in bad]
    print(
        f"BATCH-SUMMARY landed={len(landed)} not-landed={len(bad) + len(not_run)} "
        f"refused-in-plan={len(refused)} of={len(land)} planned"
    )
    return 0 if landed and not (bad or not_run) else 1


if __name__ == "__main__":
    sys.exit(main())
