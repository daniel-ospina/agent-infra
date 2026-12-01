#!/usr/bin/env bash
# cell-checkout-converge.sh — converge a box's LANE-BASE checkout on its upstream, without ever
# discarding uncommitted work (agent-infra#3932, ask 2: "give the shared checkout a sanctioned
# fast-forward").
#
# ── WHAT WAS MISSING ────────────────────────────────────────────────────────────────────────────
# #3932 ask 1 shipped and is verified: `cell-lane-preflight.sh` now REFUSES a stale base
# (`LANE_CAPABILITY=refused why=stale-code`, exit 3) instead of reporting `ok` on a box 524 commits
# behind. The REPORTING half is closed. The REMEDIATION half was not: the refusal names prose
# ("Advance the checkout the reading NAMED … with `git -C <repo> pull --ff-only origin main` or the
# cell's deploy path"), and nothing in the fleet offers that verb. Measured 2026-11-11 on all four
# reachable cells (`#3932` comment 7283387776): every one REFUSED, so the fleet had ZERO usable cell
# capacity while every resource reading looked healthy — and the refusal's own remedy was prose that
# an unattended lane cannot execute safely, because:
#
#   · TWO OF THE FOUR were DETACHED HEAD (c2, c4) — `pull --ff-only` has no branch to advance, so the
#     documented remedy is not merely inconvenient there, it is inapplicable.
#   · TWO CARRIED LARGE DIRTY SETS (c3 76 files, c5 493). `pull` refuses on those, and the two moves
#     that "work" (`reset --hard`, `clean`) are the SILENT-DESTRUCTION-OF-WORK class this fleet has
#     recorded more than once. A dirty set on a cell can be someone's ONLY copy.
#   · `AGENT_ALLOW_MAIN_EDITS=1 <cmd>` does not reach the main-checkout guard as a prefix (#3932 ask 3),
#     so the documented hatch is not a road either.
#
# ── WHAT THIS IS ────────────────────────────────────────────────────────────────────────────────
# ONE pass that answers "make this checkout current, losslessly, or refuse and say why". It is a
# REMEDY, not a second instrument: every reading it takes is the same one `cell-lane-preflight.sh`
# takes, and its final move is `hub-worktree.sh refresh` — the repo's existing, sanctioned
# fast-forward — so no git verb that can lose work is authored here.
#
# ⛔ IT ADDS NO STALENESS THRESHOLD. `CELL_PREFLIGHT_MAX_BEHIND` is the ONE number that decides
# "stale" and it lives in the preflight. This pass converges whenever `behind > 0` (a fast-forward of
# zero commits is free) and never invents a second boundary for the gate to disagree with. When
# `--verify` is given it runs the preflight itself and records that instrument's OWN verdict line, so
# "is this box admissible now" is answered by the gate, not by this script's opinion.
#
# ── WHY ADVANCE-IN-PLACE AND NOT A FRESH CHECKOUT ──────────────────────────────────────────────
# The alternative model is the ephemeral worker: a fresh container/VM (or clone) per job, which makes
# staleness impossible by construction (GitLab's Docker executor runs each job in "a separate and
# isolated container"; its Docker Autoscaler "creates instances on demand" from a per-runner autoscaling
# group). It is the right model where the instance is disposable — and it is the wrong one HERE, on
# evidence this repo already holds: a cell's value is its 16 cores plus a warm uv/venv cache, ~110
# registered worktrees, and 20-70 GB of reusable installs (#1852/#2159, #1932's per-lane .venv rule).
# Re-cloning per dispatch throws that away and moves the disk problem from "reap well" to "refill
# faster", on boxes that reached 0 bytes free under the current rate (#3268, #3277/#3278).
# So the model is ADVANCE-IN-PLACE, and the missing piece of that model is exactly what a reconciler
# is for: a control loop that tracks a desired state (upstream tip) and "acts to bring the current
# state closer to the desired state" (Kubernetes' own definition of the controller pattern). GitOps
# makes the same move explicit by publishing drift as a first-class, machine-readable verdict rather
# than a log line (`argocd app diff` exits 1 on a diff, 0 when none) — which is the shape the
# preflight's `why=stale-code` already has. What this pass supplies is the ACT half.
#
# ⛔ RECORDED DECISIONS THIS HONOURS (no reopen required, and none is attempted):
#   · Durable Paths — nothing is parked under `/tmp` by this pass; it mutates the checkout it is
#     pointed at, in place.
#   · #2034 — the bounded, scheduled reaper for the cell's disk sinks. This pass reclaims NOTHING and
#     is not a reaper; a box under the disk floor is a REFUSAL here, never something to clean up.
#   · `docs/ops/fleet-liveness.md` — every reading it could not take is printed as `unknown` with the
#     reason, and an absence is never reported as a verdict.
#   · #3268 — fail-closed on the un-safe side: a dirty tree that cannot be CAPTURED, a detached head
#     that carries commits, a diverged or ahead base: each is a named refusal, never a guess. This pass
#     never resolves one by hand.
#
# ── USAGE ──────────────────────────────────────────────────────────────────────────────────────
#   cell-checkout-converge.sh --repo <checkout> [--repo <checkout>…]   report only (default)
#   cell-checkout-converge.sh --repo <checkout> --apply                  capture + advance
#   cell-checkout-converge.sh --repo <checkout> --apply --verify         … then run the preflight
#   cell-checkout-converge.sh --status                                   the last pass record
#   cell-checkout-converge.sh --help
#
# Repeatable `--repo` is deliberate: a cell usually carries more than one lane base (agent-infra and
# tortoise), and converging one while refusing the other is a half-repaired box.
#
# Exit: 0 every named repo converged or already current
#       1 operational failure (nothing was destructively touched)
#       2 usage error
#       3 REFUSED — at least one repo could not be converged losslessly; its named reason is on the
#         `converge=refused` line and in the pass record. A caller must not treat this as "still
#         working on it": nothing else will happen without a human or a fixed cause.
#       4 ALREADY RUNNING — another pass holds the lock.
#
# States printed per repo, one line each (grep `^converge `):
#   converge=current    behind=0 already; nothing touched
#   converge=advanced   clean base fast-forwarded behind_before=N -> behind_after=0
#   converge=salvaged   dirty set CAPTURED to a pushed branch, then advanced; the ref is named
#   converge=attached   detached HEAD carrying nothing of its own, attached to main, then advanced
#   converge=would-…    the same decisions in report-only mode; nothing touched
#   converge=refused    why=<reason> — nothing destructive was done
#
# ⛔ A REFUSAL IS NEVER SILENT AND NEVER A CLEANUP. `why=salvage-refused` in particular means the
# sanctioned capture declined, and the next actor is a HUMAN — this pass does not look for a way round
# it, because the only ways round it discard work.
set -uo pipefail

PROG="$(basename "$0")"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HUB_WT="$SELF_DIR/hub-worktree.sh"

log_line() { printf '%s\n' "$*"; }
err()      { printf '%s: %s\n' "$PROG" "$*" >&2; }

MODE=report
VERIFY=0
REPOS=()

usage() {
  cat <<'USAGE'
cell-checkout-converge.sh — converge a box's LANE-BASE checkout on its upstream, losslessly.

  cell-checkout-converge.sh --repo <checkout> [--repo <checkout>…]      report only (DEFAULT)
  cell-checkout-converge.sh --repo <checkout>… --apply                  capture + advance
  cell-checkout-converge.sh --repo <checkout>… --apply --verify         … then run the preflight
  cell-checkout-converge.sh --status                                    read the last pass record
  cell-checkout-converge.sh --help

The default is REPORT-ONLY: it says what it would do and touches nothing. `--apply` is the only way
anything moves, and every move is delegated to `hub-worktree.sh` (salvage / refresh) — the repo's
sanctioned verbs — so this file authors no git verb that can discard work.

Refusals (exit 3, nothing destructive done):
  not-a-main-checkout        a linked worktree is a LANE's tree; this pass only ever moves a base
  no-local-main              no `main`/`master` branch to advance onto
  main-held-by-worktree      another worktree has the base branch checked out
  detached-ahead             the detached HEAD carries commits main does not have
  ahead | diverged          the base carries commits an advance cannot carry forward (`behind > 0`
                            plus local commits IS divergence, so there is one label, not two)
  salvage-refused            the sanctioned capture declined (a HUMAN is next, not a retry)
  sanctioned-path-refuses    `hub-worktree.sh` refused; its own reason is printed verbatim
  fetch-failed               the upstream could not be refreshed, so there is no distance to trust
  lock-held                  another pass is mid-flight (exit 4)

Env: CELL_CONVERGE_STATE_DIR (default: the cell's own state dir)
Exit: 0 converged/current · 1 failure · 2 usage · 3 refused · 4 already running
USAGE
}

# ── side effects: a lock and a record, both under the cell's OWN durable state dir ─────────────
# ⛔ THE LOCK IS A DIRECTORY, NOT A FILE LOCK. `flock` is absent on macOS bash-3.2 and the fleet runs
# this family on both platforms; `mkdir` is atomic everywhere and needs no free space beyond an inode
# (#3268's ENOSPC lesson is that a lock which cannot be CREATED must not be read as "a pass holds it" —
# mkdir distinguishes the two by errno, which a plain `[ -d ]` test does not).
state_dir() {
  if [ -n "${CELL_CONVERGE_STATE_DIR:-}" ]; then printf '%s' "$CELL_CONVERGE_STATE_DIR"; return 0; fi
  if [ -n "${O:-}" ]; then printf '%s/cell-checkout-converge' "$O"; return 0; fi
  # One derivation of a cell's home (#3453): consume the resolver, never a second literal.
  local lib="$SELF_DIR/../lib/cell-home.sh" home=""
  if [ -f "$lib" ]; then
    # shellcheck disable=SC1090
    . "$lib" >/dev/null 2>&1 && home="$(cell_home_resolve 2>/dev/null || true)"
  fi
  [ -n "$home" ] || home="${HOME:-}"
  printf '%s/orchestrator/cell-checkout-converge' "$home"
}

acquire_lock() { # <dir> -> 0 acquired, 4 held/uncreatable-in-use, 1 could not create at all
  local d="$1/lock"
  if mkdir "$d" 2>/dev/null; then
    printf '%s\n' "$$" >"$d/pid" 2>/dev/null || true
    return 0
  fi
  # A lock whose directory exists but whose pid is gone is a CRASHED pass, not a live one. It is
  # reported (never silently stolen) unless CELL_CONVERGE_BREAK_LOCK=1 says an operator knows it is
  # stale — the same "never reap on an inference" posture the fleet applies to orphaned processes.
  local pid=""
  [ -f "$d/pid" ] && pid="$(cat "$d/pid" 2>/dev/null || true)"
  case "$pid" in
    ''|*[!0-9]*) : ;;
    *) if ! kill -0 "$pid" 2>/dev/null; then
         if [ "${CELL_CONVERGE_BREAK_LOCK:-0}" = "1" ]; then rm -rf "$d" 2>/dev/null; return 1; fi
         err "a previous pass left its lock at $d and pid $pid is gone — refusing to guess it is stale; re-run with CELL_CONVERGE_BREAK_LOCK=1 to clear it"
         return 4
       fi ;;
  esac
  return 4
}
release_lock() { rm -rf "$1/lock" 2>/dev/null || true; }

# ── readings (all read-only) ───────────────────────────────────────────────────────────────────
git_() { git -C "$1" "${@:2}" 2>/dev/null; }

count_behind() { # <repo> -> digits, or empty when unreadable
  local n
  n="$(git_ "$1" rev-list --count HEAD..origin/main)"
  case "$n" in ''|*[!0-9]*) printf '' ;; *) printf '%s' "$n" ;; esac
}
count_ahead() {
  local n
  n="$(git_ "$1" rev-list --count origin/main..HEAD)"
  case "$n" in ''|*[!0-9]*) printf '' ;; *) printf '%s' "$n" ;; esac
}
dirty_count() { # tracked-modified + untracked, the same set salvage captures
  local out
  out="$(git -C "$1" -c core.quotepath=false status --porcelain=v1 --untracked-files=all 2>/dev/null)" || { printf 'unknown'; return 0; }
  case "$out" in '') printf '0' ;; *) printf '%s\n' "$out" | grep -c . ;; esac
}

# Is the base branch checked out by a DIFFERENT worktree? `git worktree list --porcelain` is one read.
branch_held_elsewhere() { # <repo> <branch> -> 0 held elsewhere
  local out cur="" path="" br=""
  out="$(git_ "$1" worktree list --porcelain)" || return 1
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) path="${line#worktree }"; cur="" ;;
      "branch "*)   cur="${line#branch }" ;;
      "")
        if [ -n "$cur" ] && [ "$cur" = "refs/heads/$2" ] && [ "$path" != "$1" ]; then return 0; fi
        path=""; cur="" ;;
    esac
  done <<EOF
$out

EOF
  if [ -n "$cur" ] && [ "$cur" = "refs/heads/$2" ] && [ "$path" != "$1" ]; then return 0; fi
  return 1
}

# ── the sanctioned moves ──────────────────────────────────────────────────────────────────────
# ⛔ A SALVAGE BRANCH IS NAMED AFTER THE SUBJECT, THE BOX AND THE SECOND, so two cells salvaging at
# once cannot collide and the captured ref is self-describing to the human who has to find it.
salvage_branch() { # <repo>
  printf 'salvage/cell-%s-%s' \
    "$(hostname 2>/dev/null | tr -d '\n' | tr -c 'a-zA-Z0-9._-' '-')" \
    "$(date -u +%Y%m%dT%H%M%SZ)"
}

run_salvage() { # <repo> ; sets SALVAGE_REF on success, SALVAGE_OUT on refusal
  local repo="$1" br out rc
  br="$(salvage_branch "$repo")"
  out="$(bash "$HUB_WT" salvage "$br" "$repo" 2>&1)"; rc=$?
  SALVAGE_OUT="$out"
  if [ "$rc" -ne 0 ]; then
    SALVAGE_REF=""
    # The /tmp arm is worth naming separately: it is the one refusal whose cause is a RULE rather than
    # this box's state, and the reader needs to know the difference (see the pass header).
    case "$out" in
      *"refusing a /tmp main repo"*) SALVAGE_WHY=tmp-repo-refused ;;
      *)                             SALVAGE_WHY=salvage-refused ;;
    esac
    return 1
  fi
  SALVAGE_REF="$br"
  return 0
}

run_refresh() { # <repo> ; sets REFRESH_OUT
  REFRESH_OUT="$(bash "$HUB_WT" refresh --repo "$1" 2>&1)"; local rc=$?
  [ "$rc" -eq 0 ]
}

# ── one repo ──────────────────────────────────────────────────────────────────────────────────
# Prints exactly one `converge ` line and returns the verdict code. Every path that refuses does so
# BEFORE any mutation, and the two mutating paths are ordered so a capture always precedes a move.
converge_one() { # <repo>
  local repo="$1" behind_before="" behind_after="" ahead="" dirty="" branch="" head_before="" head_after=""
  local did=""

  if [ ! -d "$repo/.git" ]; then
    # A linked worktree carries a `.git` FILE. It belongs to a LANE and is never moved here: the lane
    # owns its HEAD, and moving it under a running lane is the destroy-work class outright.
    printf 'converge=refused repo=%s why=not-a-main-checkout behind=unknown\n' "$repo"
    return 3
  fi
  git_ "$repo" rev-parse --is-inside-work-tree >/dev/null || {
    printf 'converge=refused repo=%s why=not-a-git-work-tree behind=unknown\n' "$repo"; return 3; }

  # Which branch is the base? `main` first (the fleet's default), then `master`.
  if   git_ "$repo" rev-parse --verify --quiet refs/heads/main >/dev/null;   then branch=main
  elif git_ "$repo" rev-parse --verify --quiet refs/heads/master >/dev/null; then branch=master
  else
    printf 'converge=refused repo=%s why=no-local-main behind=unknown\n' "$repo"; return 3
  fi

  head_before="$(git_ "$repo" rev-parse --short HEAD)"

  # ⛔ THE FETCH IS NOT OPTIONAL AND NOT OPPORTUNISTIC. Without it `origin/main` is a local cache and
  # `behind` is a reading about the last fetch, not about the world — the exact false PASS the
  # preflight's own header records. A failed fetch is a refusal, never `behind=0`.
  if ! git_ "$repo" fetch --quiet origin "$branch" >/dev/null; then
    printf 'converge=refused repo=%s why=fetch-failed behind=unknown head=%s\n' "$repo" "$head_before"
    return 3
  fi
  git_ "$repo" rev-parse --verify --quiet "origin/$branch" >/dev/null || {
    printf 'converge=refused repo=%s why=no-upstream behind=unknown ref=origin/%s\n' "$repo" "$branch"
    return 3; }

  # ⛔ HEAD IS THE SOURCE OF TRUTH FOR "WHICH BRANCH IS THIS TREE ON". `branch` above answers "which
  # base branch EXISTS to advance onto"; these are different questions, and conflating them made the
  # pass report `branch=main` about a tree standing on `feat/x` (measured on the fixture).
  local cur_branch
  cur_branch="$(git_ "$repo" branch --show-current)"

  behind_before="$(count_behind "$repo")"
  [ -n "$behind_before" ] || {
    printf 'converge=refused repo=%s why=rev-list-unreadable behind=unknown\n' "$repo"; return 3; }

  # ── 0. OFF-BASE BRANCH: NEVER THE SUBJECT OF AN ADVANCE ─────────────────────────────────────
  # A base checkout standing on a feature branch is the "stranded branch" case. Advancing `main`
  # would not help it and force-moving it would abandon whatever the branch is for — so it is named
  # and left exactly as it is, at ANY distance behind (including zero).
  if [ -n "$cur_branch" ] && [ "$cur_branch" != "$branch" ]; then
    printf 'converge=refused repo=%s why=off-base-branch head_branch=%s base=%s behind=%s\n' \
      "$repo" "$cur_branch" "$branch" "$behind_before"
    return 3
  fi

  # ── 0b. DETACHED HEAD: ATTACH, BUT ONLY WHEN NOTHING IS CARRIED ─────────────────────────────
  # ⛔ THIS RUNS BEFORE THE `behind=0` SHORT-CIRCUIT, DELIBERATELY (measured on the fixture). Two of the
  # four cells in #3932 were DETACHED **and** at their tip, so a pass that answered `current` on
  # `behind=0` would leave the detached shape in place forever — and the next dispatch that tries to
  # advance it hits "no branch to advance", which is the state that made the documented
  # `pull --ff-only` remedy inapplicable on half the fleet. Attaching a detached HEAD that carries NO
  # commit of its own is lossless by construction; one that carries commits is refused outright.
  if [ -z "$cur_branch" ]; then
    ahead_detached="$(count_ahead "$repo")"
    case "$ahead_detached" in ''|*[!0-9]*) ahead_detached="" ;; esac
    if [ -n "$ahead_detached" ] && [ "$ahead_detached" -gt 0 ]; then
      printf 'converge=refused repo=%s why=detached-ahead ahead=%s behind=%s\n' \
        "$repo" "$ahead_detached" "$behind_before"
      return 3
    fi
    if branch_held_elsewhere "$repo" "$branch"; then
      printf 'converge=refused repo=%s why=main-held-by-worktree branch=%s behind=%s\n' \
        "$repo" "$branch" "$behind_before"
      return 3
    fi
    if [ "$MODE" != "apply" ]; then
      printf 'converge=would-attach repo=%s head=%s behind=%s branch=%s\n' \
        "$repo" "$head_before" "$behind_before" "$branch"
      return 0
    fi
    if ! git -C "$repo" checkout --quiet "$branch" 2>/dev/null; then
      printf 'converge=refused repo=%s why=attach-failed behind=%s branch=%s\n' \
        "$repo" "$behind_before" "$branch"
      return 3
    fi
    did="attached"
    cur_branch="$branch"
    head_before="$(git_ "$repo" rev-parse --short HEAD)"
  fi

  if [ "$behind_before" -eq 0 ]; then
    # `ahead=` is reported even here: a base that carries unpushed commits is NOT a convergence
    # problem (there is nothing to advance onto), but it IS something the reader must see, and the
    # `current` line would otherwise imply a clean, empty-of-local-work base.
    ahead="$(count_ahead "$repo")"
    case "$ahead" in ''|*[!0-9]*) ahead=unknown ;; esac
    if [ "$did" = "attached" ]; then
      printf 'converge=attached repo=%s behind_before=0 behind_after=0 ahead=%s head=%s branch=%s\n' \
        "$repo" "$ahead" "$head_before" "$cur_branch"
      return 0
    fi
    printf 'converge=current repo=%s behind=0 ahead=%s head=%s branch=%s\n' \
      "$repo" "$ahead" "$head_before" "${cur_branch:-detached}"
    return 0
  fi

  dirty="$(dirty_count "$repo")"
  # An unreadable status is NOT "clean": a pass that cannot see the working tree must not move it
  # (the same fail-closed rule the sanitised advance path re-checks at the point of mutation).
  [ "$dirty" = "unknown" ] && {
    printf 'converge=refused repo=%s why=status-unreadable behind=%s\n' "$repo" "$behind_before"; return 3; }
  ahead="$(count_ahead "$repo")"
  case "$ahead" in ''|*[!0-9]*) ahead="" ;; esac

  # ── 1. UNCOMMITTED WORK IS CAPTURED FIRST, ALWAYS ────────────────────────────────────────────
  # ⛔ ORDER IS THE SAFETY PROPERTY. A capture can only ever ADD a recoverable ref; an advance before
  # a capture is the irreversible direction. So salvage runs first, and a refusal here ends the repo:
  # there is no fallback that moves a tree whose work could not be preserved.
  if [ "$dirty" != "0" ]; then
    if [ "$MODE" != "apply" ]; then
      printf 'converge=would-salvage repo=%s dirty=%s behind=%s branch=%s\n' \
        "$repo" "$dirty" "$behind_before" "$branch"
      return 0
    fi
    if ! run_salvage "$repo"; then
      printf 'converge=refused repo=%s why=%s dirty=%s behind=%s\n' \
        "$repo" "${SALVAGE_WHY:-salvage-refused}" "$dirty" "$behind_before"
      printf '%s\n' "$SALVAGE_OUT" | sed 's/^/  salvage: /' >&2
      return 3
    fi
    did="salvaged"
    # The capture moves the tree back to base+CLEAN, so re-read: the salvaged commit is on the
    # salvage branch, never on the base, and the base is now ff-able.
    head_before="$(git_ "$repo" rev-parse --short HEAD)"
    ahead="$(count_ahead "$repo")"
    case "$ahead" in ''|*[!0-9]*) ahead="" ;; esac
  fi

  # ── 2. (the detached case was settled in 0b, before the current short-circuit) ──────────────

  # ── 3. AHEAD IS ALWAYS A REFUSAL, AND WITH `behind > 0` IT IS ALWAYS `diverged` ────────────────
  # ⛔ THERE IS NO `ahead` LABEL HERE, DELIBERATELY. Reaching this point means `behind > 0`, i.e. the
  # upstream carries commits HEAD lacks; a HEAD that ALSO carries commits is therefore divergent by
  # definition. The `behind=0 + ahead>0` case is answered by the `current` arm above (nothing to
  # advance onto), so a separate `ahead` arm here would be a branch that can never fire — the
  # inert-enforcer shape this fleet keeps removing — so it does not exist.
  ahead="$(count_ahead "$repo")"
  case "$ahead" in
    ''|*[!0-9]*) printf 'converge=refused repo=%s why=ahead-unreadable behind=%s\n' "$repo" "$behind_before"; return 3 ;;
    0) : ;;
    *) printf 'converge=refused repo=%s why=diverged ahead=%s behind=%s\n' "$repo" "$ahead" "$behind_before";
       return 3 ;;
  esac

  # ── 4. THE ADVANCE, DELEGATED ───────────────────────────────────────────────────────────────
  if [ "$MODE" != "apply" ]; then
    printf 'converge=would-advance repo=%s behind=%s head=%s branch=%s\n' \
      "$repo" "$behind_before" "$head_before" "$branch"
    return 0
  fi
  if ! run_refresh "$repo"; then
    # `hub-worktree.sh` re-checks cleanliness and the ignored-collision case at the point of mutation,
    # so a refusal here is a real one and its own words are the most useful thing to print.
    case "$REFRESH_OUT" in
      *"refusing a /tmp main repo"*)
        printf 'converge=refused repo=%s why=tmp-repo-refused behind=%s\n' "$repo" "$behind_before" ;;
      *)
        printf 'converge=refused repo=%s why=sanctioned-path-refuses behind=%s\n' "$repo" "$behind_before" ;;
    esac
    printf '%s\n' "$REFRESH_OUT" | sed 's/^/  refresh: /' >&2
    return 3
  fi

  head_after="$(git_ "$repo" rev-parse --short HEAD)"
  behind_after="$(count_behind "$repo")"
  case "$behind_after" in ''|*[!0-9]*) behind_after=unknown ;; esac
  local verdict="advanced"
  case "$did" in
    salvaged) verdict="salvaged" ;;
    attached) verdict="attached" ;;
  esac
  printf 'converge=%s repo=%s behind_before=%s behind_after=%s head_before=%s head_after=%s branch=%s%s\n' \
    "$verdict" "$repo" "$behind_before" "$behind_after" "$head_before" "$head_after" "$branch" \
    "${SALVAGE_REF:+ salvaged_ref=$SALVAGE_REF}"

  # ⛔ A `salvaged` LINE WITHOUT ITS REF WOULD BE THE ONE THING THIS PASS MUST NEVER BE: a report that
  # uncommitted work moved somewhere it cannot name.
  if [ "$verdict" = "salvaged" ] && [ -z "${SALVAGE_REF:-}" ]; then
    err "internal: salvage reported success but named no ref — refusing to record it"
    return 1
  fi

  # behind_after must be 0; anything else means the advance did not reach the tip and the reading is
  # the point, not a rounding error.
  if [ "$behind_after" != "0" ]; then
    printf 'converge=refused repo=%s why=still-behind behind_after=%s\n' "$repo" "$behind_after"
    return 3
  fi
  return 0
}

# ── verify: the GATE answers "is this box admissible", not this script ────────────────────────
run_verify() { # <repo> -> echoes the preflight's verdict line(s)
  local pre="$SELF_DIR/../orchestrator-harness/cell-lane-preflight.sh"
  [ -f "$pre" ] || { printf 'verify=unknown reason=preflight-absent path=%s\n' "$pre"; return 1; }
  # ⛔ NO THRESHOLD IS PASSED HERE. The gate's own default (CELL_PREFLIGHT_MAX_BEHIND) is the one
  # number that decides "stale"; overriding it here would be a second instrument by the back door.
  local out rc
  out="$(bash "$pre" --repo "$1" 2>&1)"; rc=$?
  printf '%s\n' "$out" | grep -F 'LANE_CAPABILITY=' || printf 'verify=unknown reason=no-verdict-line rc=%s\n' "$rc"
  return "$rc"
}

# ── pass record ──────────────────────────────────────────────────────────────────────────────
write_record() { # <ok> <rc> <verdict> — the per-subject lines are already on stdout
  local dir="$1" ok="$2" rc="$3" verdict="$4" epoch iso tmp
  epoch="$(date -u +%s)"; iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  tmp="$dir/last-pass.env.tmp-$$"
  {
    printf 'epoch=%s\niso=%s\nmode=%s\nok=%s\nrc=%s\nverdict=%s\n' "$epoch" "$iso" "$MODE" "$ok" "$rc" "$verdict"
    printf 'subjects=%s\n' "$SUBJECTS"
    printf 'lines<<EOR_\n%s\nEOR_\n' "$SUBJECT_LINES"
  } >"$tmp" 2>/dev/null && mv -f "$tmp" "$dir/last-pass.env" 2>/dev/null || {
    err "could not write the pass record at $dir/last-pass.env — the run's readings are on stdout above"
    return 1
  }
  # One JSONL line per pass, appended: the history is what answers "did this pass ever run on this
  # box", which a single last-pass record cannot (the #2198 class: an installed pass whose classes
  # never run reads identical to one that ran clean).
  printf '{"epoch":%s,"iso":"%s","mode":"%s","ok":%s,"rc":%s,"verdict":"%s","subjects":%s}\n' \
    "$epoch" "$iso" "$MODE" "$ok" "$rc" "$verdict" "$SUBJECTS" >>"$dir/history.jsonl" 2>/dev/null || true
  return 0
}

print_status() {
  local dir; dir="$(state_dir)"
  if [ ! -f "$dir/last-pass.env" ]; then
    printf 'converge-status=never dir=%s\n' "$dir"
    printf '  (no pass has run on this box — an installed pass that never ran is NOT a passing pass)\n'
    return 1
  fi
  sed "s|^|  |" "$dir/last-pass.env"
  printf 'converge-status=recorded dir=%s\n' "$dir"
  return 0
}

# ── arg parsing ──────────────────────────────────────────────────────────────────────────────
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo)
      [ "$#" -ge 2 ] && [ -n "$2" ] || { err "--repo needs a path"; exit 2; }
      REPOS+=("$2"); shift 2 ;;
    --repo=*) REPOS+=("${1#--repo=}"); shift ;;
    --apply)  MODE=apply; shift ;;
    --verify) VERIFY=1; shift ;;
    --status) print_status; exit $? ;;
    --help|-h) usage; exit 0 ;;
    *) err "unknown argument '$1' (try --help)"; exit 2 ;;
  esac
done

if [ "${#REPOS[@]}" -eq 0 ]; then
  # ⛔ NO REPO IS A REFUSAL, NOT A SILENT NO-OP. `#2198` is the measured shape of the other choice: an
  # installer that resolved no repo, WARNED, installed the unit anyway, and certified the box READY over
  # a pass whose classes never ran. A converge pass that converges nothing must not read as success.
  err "no --repo given — a pass that converges nothing must not report success (#2198). Name the lane-base checkout(es) on this box."
  exit 2
fi

DIR="$(state_dir)"
if ! mkdir -p "$DIR" 2>/dev/null; then
  err "cannot create the state dir at $DIR"
  exit 1
fi

acquire_lock "$DIR"; LOCK_RC=$?
if [ "$LOCK_RC" -eq 4 ]; then
  printf 'converge=refused why=lock-held dir=%s\n' "$DIR"
  exit 4
elif [ "$LOCK_RC" -ne 0 ]; then
  # 1 means "cleared a stale lock, retry" — one retry only, so a live pass is never stomped in a loop.
  if ! acquire_lock "$DIR"; then
    printf 'converge=refused why=lock-held dir=%s\n' "$DIR"
    exit 4
  fi
fi
trap 'release_lock "$DIR"' EXIT

SUBJECTS=""          # a JSON array body: "path","path"
SUBJECT_LINES=""
WORST=0
for r in ${REPOS[@]+"${REPOS[@]}"}; do
  # Each subject is independent: one repo's refusal does not stop the pass touching the next, and the
  # WORST code is what the caller sees. A half-repaired box is reported as such, not hidden.
  out="$(converge_one "$r" 2>&1)"; rc=$?
  printf '%s\n' "$out"
  [ -n "$SUBJECTS" ] && SUBJECTS="$SUBJECTS,"
  SUBJECTS="$SUBJECTS\"$r\""
  SUBJECT_LINES="${SUBJECT_LINES}${out}"$'\n'
  case "$rc" in
    0) : ;;
    *) [ "$WORST" -eq 0 ] && WORST="$rc" ;;
  esac
done

if [ "$VERIFY" = "1" ]; then
  for r in ${REPOS[@]+"${REPOS[@]}"}; do
    run_verify "$r" || { [ "$WORST" -eq 0 ] && WORST=3; }
  done
fi

case "$WORST" in
  0) verdict=converged; ok=1 ;;
  3) verdict=refused;   ok=0 ;;
  *) verdict=failed;    ok=0 ;;
esac
write_record "$DIR" "$ok" "$WORST" "$verdict" || [ "$WORST" -ne 0 ] || WORST=1

printf 'converge-pass mode=%s verdict=%s rc=%s subjects=%s dir=%s\n' "$MODE" "$verdict" "$WORST" "${#REPOS[@]}" "$DIR"
exit "$WORST"
