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
# fast-forward.
#
# ⛔ WHAT IS DELEGATED AND WHAT IS NOT, stated precisely because the difference is what a future editor
# leans on. THREE mutating moves exist and none of them is authored here:
#   · the CAPTURE  → `hub-worktree.sh salvage`   (commits + pushes a branch)
#   · the ADVANCE  → `hub-worktree.sh refresh`   (fast-forward, with its ignored-collision guard)
#   · the ATTACH   → `cell-checkout-converge-attach.sh` (detached HEAD → base branch)
# The attach is a real `git checkout`, so it is a MOVE and not a no-op; it is `git checkout <branch>`,
# which protects UNTRACKED files and SILENTLY OVERWRITES IGNORED ones (measured: rc 0, no warning, the
# hub-local content gone — so this is NOT the "it refuses, nothing can be lost" verb an earlier draft of
# this header described), and the sub-script re-runs every failsafe at the point of mutation — including
# the shared `ignored-collision.sh` predicate, which is what makes the ignore case safe. It is delegated
# rather than inlined for the reason that matters operationally:
# the main-worktree-guard cannot statically prove a bare `git checkout` safe, so authoring it here made
# this whole file — `--help` and its own suite included — unrunnable from a hub-rooted session.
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
#   converge=salvaged   dirty set CAPTURED to a pushed branch, then advanced; the ref is named. This
#                       is also the verdict for a DETACHED+dirty box: the capture runs first, then the
#                       attach, then the advance (an attach refuses a dirty tree, so the other order
#                       can never succeed — #4283 review defect 1)
#   converge=attached   detached HEAD carrying nothing of its own, attached to main, then advanced
#   converge=would-…    the same decisions in report-only mode; nothing touched
#   converge=refused    why=<reason> — nothing destructive was done
#
# ⛔ REPORT MODE'S `0` MEANS "THE READINGS WERE TAKEN", NOT "THE BOX IS CURRENT". A `would-…` verdict is
# a successful REPORT of an unconverged box, so the pass record stores `applied=0 ok=unknown
# verdict=reported` for it and never `converged` — a record that claimed an effect it did not produce is
# the false PASS this whole family exists to remove. A caller that needs "is it current" reads the
# per-subject line, not the exit code.
#
# ⛔ A REFUSAL IS NEVER SILENT AND NEVER A CLEANUP. `why=salvage-refused` in particular means the
# sanctioned capture declined, and the next actor is a HUMAN — this pass does not look for a way round
# it, because the only ways round it discard work.
set -uo pipefail

PROG="$(basename "$0")"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
HUB_WT="$SELF_DIR/hub-worktree.sh"
ATTACH_SH="$SELF_DIR/cell-checkout-converge-attach.sh"
IGNORED_SH="$SELF_DIR/ignored-collision.sh"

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

Refusals (exit 3, nothing destructive done) — ONE label per arm, and every one of these is emitted by
some arm (a label advertised here that no run can print is how a `--help` starts lying):
  not-a-main-checkout        a linked worktree is a LANE's tree; this pass only ever moves a base
  not-a-git-work-tree        the path has a .git but is not a work tree
  no-local-main              no `main`/`master` branch to advance onto
  no-upstream                the base branch has no `origin/<base>`
  main-held-by-worktree      another worktree has the base branch checked out
  detached-ahead             the detached HEAD carries commits the base does not have
  diverged                   the base carries commits an advance cannot carry forward (`behind > 0`
                             plus local commits IS divergence, so there is one label, not two). On a
                             DETACHED hub the commits counted are the LOCAL BASE BRANCH's, because the
                             pass attaches first and advances second — so the refusal can arrive before
                             either move, carrying `local_base_ahead=`. Refused in the PLAN, in both
                             modes: advertising `would-attach` for it was a measured false PASS
  off-base-branch            the base checkout stands on a branch that is not the base
  salvage-refused            the sanctioned capture produced NO ref on the origin (a HUMAN is next)
  capture-left-residue       the capture LANDED (ref on the line) but the hub still holds residue
                             `hub-worktree.sh` leaves for a human, so the advance could not proceed
  sanctioned-path-refuses    `hub-worktree.sh` refused for another reason; its own words are printed
  ignored-collision          the move this pass would make writes a path this hub holds as a local
                             IGNORED file (a hub's `.env`, typically). `git checkout`, `git reset
                             --hard` AND a plain `git merge` all overwrite an ignored path SILENTLY
                             (measured), and `--no-overwrite-ignore` aborts only on the FAST-FORWARD
                             path — a non-fast-forward merge ignores it (measured) — so the predicate,
                             not the flag, is the guard. `salvage` captures no ignored content, so
                             nothing could recover it.
                             Asked of the SHARED `ignored-collision.sh`, the same predicate both
                             moves use, in BOTH modes; `target=` names the ref it would write
  ignored-collision-unreadable  that predicate could not answer, so nothing may be assumed about the
                             paths the move would write (fail closed, never fail open)
  tmp-repo-refused           the sanctioned path refuses a main repo under /tmp that this box does NOT
                             declare durable — a SCRATCH copy. A cell's own clone under /tmp IS durable
                             and converges (see Env below); the refusal names the line that declares it
  fetch-failed               the upstream could not be refreshed, so there is no distance to trust
  rev-list-unreadable        the distance could not be counted at all
  ahead-unreadable           the ahead count could not be taken
  status-unreadable          `git status` failed — a tree this pass cannot see is never moved
  precheck-unreadable        `hub-worktree.sh precheck` could not answer, so nothing may be assumed
                             about the delegated path's own guards (fail closed, never fail open)
  precheck-refused           `hub-worktree.sh precheck` refused and named no code of its own, so this
                             pass reports the refusal under a label that says where the answer came
                             from rather than inventing the delegate's reason
  attach-failed              attaching the detached HEAD failed; nothing was moved. Both modes read the
                             same plan, so a report can no longer say `would-attach` over this. Carries
                             `base_ahead=` — commits HEAD has that the LOCAL base branch does not (a
                             DIFFERENT relation from `ahead=`, which is against `origin/<base>`) — and
                             `dirty=`, because this refusal can fire before the capture, leaving a dirty
                             set in place. Remedy: fast-forward the local base to HEAD (or capture first
                             with `hub-worktree.sh salvage`), then re-run
  behind-unreadable          the advance reported success and the re-read could not confirm the distance
  still-behind               the upstream moved between the advance and the re-read
  lock-held                  another pass is mid-flight (exit 4)

⛔ REPORT MODE NAMES THE VERDICT APPLY MODE WILL PRODUCE. `would-salvage` / `would-attach` /
`would-advance` are the same labels apply emits, minus the prefix; `current` is unprefixed in both
because nothing moves. (These are the strings the code actually prints — an earlier cut of this text
advertised `would-salvaged` / `would-attached`, which NO run can emit, so a caller keying on the
documented form matched nothing. A label advertised here that no run can print is how a `--help`
starts lying.) A report that advertises a plan its own apply run refuses is a false PASS on
the surface an operator decides from, so the two are computed from ONE plan and the suite asserts they
agree.

Env: CELL_CONVERGE_STATE_DIR (default: the cell's own state dir)
     CELL_DURABLE_ROOTS         colon-separated roots hub-worktree.sh treats as durable on this box —
                                how a cell's primary clone under /tmp (e.g. /tmp/cell-t3) is admitted
                                without moving it. $AGENT_INFRA_PATH and $CELL_HOME are always honoured.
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

# ⛔ "CANNOT CREATE" AND "HELD" ARE DIFFERENT ANSWERS AND MUST NOT SHARE A CODE. A lock that cannot be
# created (ENOSPC — the measured cell condition this file cites twice — or an unwritable state dir) was
# previously reported as `why=lock-held` exit 4, i.e. "wait for a pass that does not exist", with nothing
# on stderr: an unattended loop wedged permanently on a full disk. `mkdir` distinguishes the two by
# whether the directory exists afterwards, and the distinction is now load-bearing:
#   0 acquired · 1 CANNOT CREATE (operational failure) · 4 HELD by a pass (live, or dead with a note).
acquire_lock() { # <dir>
  local d="$1/lock" msg pid=""
  msg="$(mkdir "$d" 2>&1)"; local rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$$" >"$d/pid" 2>/dev/null || true
    return 0
  fi
  if [ ! -d "$d" ]; then
    err "cannot create the lock at $d — this is NOT another pass: ${msg:-mkdir failed}"
    return 1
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

# ⛔ THE BASE REF IS A PARAMETER, NEVER THE LITERAL `origin/main`. The pass deliberately accepts a
# `master` base (see the branch selection below), so measuring against a hardcoded `origin/main` made the
# `master` arm unreachable AND reported `why=rev-list-unreadable` — a label that describes broken git
# plumbing — on a perfectly healthy `master` box, which an unattended loop would retry forever. (Found by
# review; measured on a master-only fixture: `behind origin/master = 2`, refused as unreadable.)
count_behind() { # <repo> <base> -> digits, or empty when unreadable
  local n
  n="$(git_ "$1" rev-list --count "HEAD..origin/$2")"
  case "$n" in ''|*[!0-9]*) printf '' ;; *) printf '%s' "$n" ;; esac
}
count_ahead() { # <repo> <base>
  local n
  n="$(git_ "$1" rev-list --count "origin/$2..HEAD")"
  case "$n" in ''|*[!0-9]*) printf '' ;; *) printf '%s' "$n" ;; esac
}
# ⛔ THE ATTACH READS A DIFFERENT RELATION, SO THE PLAN MUST READ IT TOO (agent-infra#4283 review, F1).
# `attach.sh` refuses when HEAD carries commits `refs/heads/<base>` does not; `count_ahead` above measures
# `origin/<base>..HEAD`. Those differ whenever the LOCAL base branch trails its upstream — a detached HEAD
# parked exactly on the upstream tip has `ahead=0` upstream but is 2 ahead of a local `main` that is 2
# behind. Planned from the upstream relation alone that box is `KIND=attached` → report `would-attach` rc 0,
# while the attach refuses `why=attach-failed`: the one false PASS this pass must never emit. Read the
# attach's OWN predicate here so report and apply cannot disagree.
count_ahead_local() { # <repo> <base> — commits HEAD carries that the LOCAL base branch does not
  local n
  n="$(git_ "$1" rev-list --count "refs/heads/$2..HEAD")"
  case "$n" in ''|*[!0-9]*) printf '' ;; *) printf '%s' "$n" ;; esac
}
# ⛔ THE THIRD RELATION, AND IT IS THE ONE THAT MAKES `would-attach` HONEST WHEN THE LOCAL BASE HAS ITS OWN
# COMMITS. A detached hub is attached FIRST and advanced SECOND, so after the attach the diverged gate
# reads `origin/<base>..HEAD` where HEAD is now the LOCAL BASE — i.e. exactly `origin/<base>..refs/heads/<base>`.
# Planned from `origin/<base>..HEAD` alone (the detached HEAD), those local-base-only commits are
# INVISIBLE: report said `converge=would-attach` rc 0 while apply attached and then refused
# `why=diverged ahead=1 behind=1` — the false PASS this pass exists to remove, and it left the box
# half-moved. Read the relation apply will actually use (measured on the fixture; agent-infra#4283
# review round 4, Reviewer B).
count_local_base_ahead() { # <repo> <base> — commits the LOCAL base branch carries that the upstream lacks
  local n
  n="$(git_ "$1" rev-list --count "origin/$2..refs/heads/$2")"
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

# ⛔ THE CAPTURE IS CLASSIFIED BY ITS ARTIFACT, NOT BY ITS EXIT CODE — the exit code is a liar here in
# both directions. `hub-worktree.sh salvage` COMMITS AND PUSHES the branch and *then* exits 1 when the hub
# still holds residue it deliberately left for a human (a staged index entry, a `.worktrees/` dir that was
# not gitignored). Keying on the code therefore reported `why=salvage-refused` — "the next actor is a
# human, nothing was captured" — over a run that had just pushed the work to the origin, and threw away
# the ref name. That is precisely the one thing this pass must never do: report that work moved somewhere
# it cannot name. So the question asked is "does the branch exist on the origin?", and the residue becomes
# a warning on a SUCCESSFUL capture.
run_salvage() { # <repo> ; sets SAVED_REF on capture, SALVAGE_OUT/SALVAGE_WHY otherwise
  local repo="$1" br out rc
  br="$(salvage_branch)"
  out="$(bash "$HUB_WT" salvage "$br" "$repo" 2>&1)"; rc=$?
  SALVAGE_OUT="$out"
  SAVED_REF=""
  if git_ "$repo" ls-remote --exit-code --heads origin "refs/heads/$br" >/dev/null 2>&1; then
    SAVED_REF="$br"
    [ "$rc" -eq 0 ] || SALVAGE_RESIDUE="the capture LANDED on $br but the hub still holds residue it leaves for a human (see the salvage block) — the advance below will refuse, which is correct"
    return 0
  fi
  # The /tmp arm is worth naming separately: it is the one refusal whose cause is a RULE rather than
  # this box's state, and the reader needs to know the difference (see the pass header).
  case "$out" in
    *"refusing a /tmp main repo"*) SALVAGE_WHY=tmp-repo-refused ;;
    *)                             SALVAGE_WHY=salvage-refused ;;
  esac
  return 1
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
  local cur_branch="" did="" kind="" capture="" detached="" KIND="" residue="" pc_out="" pc_why=""
  local local_ahead="" local_base_ahead=""

  # ⛔ EXACTLY ONE `converge=` LINE PER REPO, EMITTED ONLY AT THE POINT THE VERDICT IS KNOWN. An earlier
  # form printed the success line and THEN tested `behind_after`, so a repo whose upstream advanced
  # between the advance and the re-read emitted `converge=advanced … behind_after=2` followed by
  # `converge=refused … why=still-behind` — and a caller keying on the first line read a failure as
  # success. One writer, one line, after every reading is in.
  emit() { # <rc> <kind> <fields...>
    local rc="$1" k="$2"; shift 2
    printf 'converge=%s repo=%s %s%s%s\n' "$k" "$repo" "$*" \
      "${SAVED_REF:+ salvaged_ref=$SAVED_REF}" "${residue:+ residue=yes}"
    return "$rc"
  }

  if [ ! -d "$repo/.git" ]; then
    # A linked worktree carries a `.git` FILE. It belongs to a LANE and is never moved here: the lane
    # owns its HEAD, and moving it under a running lane is the destroy-work class outright.
    emit 3 refused "why=not-a-main-checkout behind=unknown"
    return 3
  fi
  git_ "$repo" rev-parse --is-inside-work-tree >/dev/null || {
    emit 3 refused "why=not-a-git-work-tree behind=unknown"; return 3; }

  # Which branch is the base? `main` first (the fleet's default), then `master`.
  if   git_ "$repo" rev-parse --verify --quiet refs/heads/main >/dev/null;   then branch=main
  elif git_ "$repo" rev-parse --verify --quiet refs/heads/master >/dev/null; then branch=master
  else
    emit 3 refused "why=no-local-main behind=unknown"
    return 3
  fi

  head_before="$(git_ "$repo" rev-parse --short HEAD)"

  # ⛔ THE FETCH IS NOT OPTIONAL AND NOT OPPORTUNISTIC. Without it `origin/$branch` is a local cache and
  # `behind` is a reading about the last fetch, not about the world — the exact false PASS the
  # preflight's own header records. A failed fetch is a refusal, never `behind=0`.
  if ! git_ "$repo" fetch --quiet origin "$branch" >/dev/null; then
    emit 3 refused "why=fetch-failed behind=unknown head=$head_before"
    return 3
  fi
  git_ "$repo" rev-parse --verify --quiet "origin/$branch" >/dev/null || {
    emit 3 refused "why=no-upstream behind=unknown ref=origin/$branch"
    return 3; }

  # ⛔ HEAD IS THE SOURCE OF TRUTH FOR "WHICH BRANCH IS THIS TREE ON". `branch` above answers "which
  # base branch EXISTS to advance onto"; these are different questions, and conflating them made the
  # pass report `branch=main` about a tree standing on `feat/x` (measured on the fixture).
  cur_branch="$(git_ "$repo" branch --show-current)"

  behind_before="$(count_behind "$repo" "$branch")"
  [ -n "$behind_before" ] || {
    emit 3 refused "why=rev-list-unreadable behind=unknown base=$branch"
    return 3; }

  # ── 0. THE WORKING TREE IS READ BEFORE ANY MOVE ──────────────────────────────────────────────
  # ⛔ READ ONCE, HERE, BEFORE THE ATTACH. It used to be read after the detached arm, so a detached AND
  # dirty box reported only `would-attach` — hiding the capture that the apply run would (correctly) do
  # first, and, on a capture that declines, hiding the refusal that follows. The reading is the whole
  # decision input; it must precede every arm that decides.
  dirty="$(dirty_count "$repo")"
  [ "$dirty" = "unknown" ] || :   # an unreadable status is handled at the arm that needs it below

  # ── 0a. OFF-BASE BRANCH: NEVER THE SUBJECT OF AN ADVANCE ────────────────────────────────────
  # A base checkout standing on a feature branch is the "stranded branch" case. Advancing `main`
  # would not help it and force-moving it would abandon whatever the branch is for — so it is named
  # and left exactly as it is, at ANY distance behind (including zero).
  if [ -n "$cur_branch" ] && [ "$cur_branch" != "$branch" ]; then
    emit 3 refused "why=off-base-branch head_branch=$cur_branch base=$branch behind=$behind_before"
    return 3
  fi

  # ── 0b. DETACHED HEAD: ATTACH, BUT ONLY WHEN NOTHING IS CARRIED ─────────────────────────────
  # ⛔ THIS RUNS BEFORE THE `behind=0` SHORT-CIRCUIT, DELIBERATELY (measured on the fixture). Two of the
  # four cells in #3932 were DETACHED **and** at their tip, so a pass that answered `current` on
  # `behind=0` would leave the detached shape in place forever — and the next dispatch that tries to
  # advance it hits "no branch to advance", which is the state that made the documented
  # `pull --ff-only` remedy inapplicable on half the fleet.
  #
  # ⛔ THE MOVE ITSELF IS DELEGATED to cell-checkout-converge-attach.sh, which re-runs every failsafe at
  # the point of mutation. Two reasons, and the second is the one that bit: the main-worktree-guard's
  # script-content walk cannot statically prove a bare `git checkout` safe, so authoring it here made
  # the whole file — including its `--help` and its test suite — unrunnable from a hub-rooted session.
  # (Same delegation, same reason, as hub-worktree-refresh-advance.sh.)
  # ── 0b. THE PLAN: DECIDED FROM READINGS ONLY, BEFORE ANY MOVE ────────────────────────────────
  # ⛔ ONE DECISION, TWO MODES, AND THE MODES MUST AGREE. The measured defect this replaces: a
  # **detached AND dirty** box — c2's own shape, detached HEAD with 84 dirty files — reported
  # `would-attach` while `--apply` refused `why=attach-failed`, because the attach ran BEFORE the
  # capture and an attach refuses a dirty tree. A report that names a plan its own apply mode cannot
  # execute is the false PASS this pass exists to remove: an operator reading `would-attach` concludes
  # the box is repairable, and it is not.
  #
  # So KIND is computed HERE, from the readings, and BOTH modes emit that one verdict (`would-$KIND`
  # when nothing may move). Apply then performs exactly the moves KIND names, in the one lossless order.
  detached=0
  [ -z "$cur_branch" ] && detached=1

  # An unreadable status is NOT "clean": a pass that cannot see the working tree must not move it
  # (the same fail-closed rule the delegated advance re-checks at the point of mutation).
  if [ "$dirty" = "unknown" ]; then
    emit 3 refused "why=status-unreadable behind=$behind_before"
    return 3
  fi

  ahead="$(count_ahead "$repo" "$branch")"
  case "$ahead" in ''|*[!0-9]*) emit 3 refused "why=ahead-unreadable behind=$behind_before"; return 3 ;; esac

  if [ "$detached" = "1" ] && [ "$ahead" -gt 0 ]; then
    emit 3 refused "why=detached-ahead ahead=$ahead behind=$behind_before"
    return 3
  fi
  # `main` held by a lane's worktree: the attach cannot succeed, and it is not this box's problem to
  # resolve — so it is named before anything moves, in both modes.
  if [ "$detached" = "1" ] && branch_held_elsewhere "$repo" "$branch"; then
    emit 3 refused "why=main-held-by-worktree branch=$branch behind=$behind_before"
    return 3
  fi
  # `behind > 0` plus local commits IS divergence. Read HERE rather than only after the moves, so
  # report mode refuses it too: `would-advance` over a base apply refuses as `diverged` is the same
  # class of lie as `would-attach` was.
  if [ "$detached" = "0" ] && [ "$behind_before" -gt 0 ] && [ "$ahead" -gt 0 ]; then
    emit 3 refused "why=diverged ahead=$ahead behind=$behind_before"
    return 3
  fi
  # The attach's own predicate, gated in BOTH modes for the same reason as `diverged` above: a detached
  # HEAD that would strand commits against the LOCAL base branch cannot be attached, so report mode must
  # not advertise `would-attach` for it. The label is the one `attach.sh` emits, so the two vocabularies
  # cannot drift; an unreadable count is a refusal, never a 0.
  local_ahead="$(count_ahead_local "$repo" "$branch")"
  case "$local_ahead" in ''|*[!0-9]*) emit 3 refused "why=ahead-unreadable behind=$behind_before"; return 3 ;; esac
  if [ "$detached" = "1" ] && [ "$local_ahead" -gt 0 ]; then
    # `dirty=` is CARRIED on this line deliberately: this gate fires BEFORE the capture decision, so a
    # detached-and-dirty box with a trailing local base is refused BEFORE its dirty set is pushed to a
    # salvage ref (re-ordering would reintroduce the false PASS this gate closes — report cannot know a
    # capture outcome). A refusal that leaves uncommitted work in place must SAY so, or the operator
    # cannot tell this box needs a capture from one that merely needs a fast-forward.
    emit 3 refused "why=attach-failed base_ahead=$local_ahead behind=$behind_before dirty=$dirty"
    return 3
  fi
  # ⛔ THE POST-ATTACH DIVERGENCE, REFUSED BEFORE THE MOVE INSTEAD OF AFTER IT. A detached hub whose LOCAL
  # base carries a commit the upstream lacks is divergence the moment it is attached — but the `diverged`
  # gate ABOVE (section 0b) is `detached = 0`, because it measures `origin/<base>..HEAD` and on a detached
  # HEAD those are not the base's commits; the `diverged` arm BELOW (section 3) is only reached AFTER the
  # move. So apply attached, then refused `why=diverged`, while report had already said `would-attach`: the operator is told the box is repairable and it is not, and the tree was left on the
  # base branch by a run that reports a refusal. Measured. The relation is the one the post-attach advance
  # reads (`origin/<base>..refs/heads/<base>`), and the label is the one apply emits, so the two modes
  # agree on the word as well as the refusal.
  if [ "$detached" = "1" ] && [ "$behind_before" -gt 0 ]; then
    local_base_ahead="$(count_local_base_ahead "$repo" "$branch")"
    case "$local_base_ahead" in
      ''|*[!0-9]*) emit 3 refused "why=rev-list-unreadable behind=$behind_before"; return 3 ;;
    esac
    if [ "$local_base_ahead" -gt 0 ]; then
      emit 3 refused "why=diverged local_base_ahead=$local_base_ahead behind=$behind_before dirty=$dirty"
      return 3
    fi
  fi

  # ── 0c. ASK THE DELEGATED PATH'S PRE-MUTATION GUARD, BEFORE PLANNING ────────────────────────
  # ⛔ REPORT MODE MUST REFUSE WHAT APPLY MODE REFUSES, INCLUDING WHEN THE REFUSAL LIVES ONE LEVEL DOWN.
  # Measured on pi-cell-4: an UNDECLARED `/tmp` checkout reported `converge=would-salvage` (rc 0) while
  # `--apply` refused `why=tmp-repo-refused` — because the /tmp guard runs inside `hub-worktree.sh`, which
  # report mode never reaches. That is the same defect class as `would-attach` over a dirty tree, one
  # level further out. The guard is therefore ASKED (`hub-worktree.sh precheck`, read-only, creates
  # nothing) rather than mirrored here: a second copy of the predicate would be free to drift from the
  # one that actually refuses.
  pc_out="$(bash "$HUB_WT" precheck --repo "$repo" 2>&1)"
  case "$pc_out" in
    *"precheck=refused why="*)
      printf '%s\n' "$pc_out" | sed 's/^/  precheck: /' >&2
      pc_why="${pc_out#*precheck=refused why=}"; pc_why="${pc_why%% *}"
      emit 3 refused "why=${pc_why:-precheck-refused} behind=$behind_before"
      return 3 ;;
    *"precheck=ok"*) : ;;
    *)
      # ⛔ NO VERDICT LINE IS A REFUSAL — WHATEVER THE EXIT CODE, AND THE EXIT CODE IS NOT THE TEST.
      # A `precheck` that printed neither line has not answered, and an unknown answer must never read as
      # "the delegated path will accept this". The exit code cannot decide it, because a STALE paired copy
      # of `hub-worktree.sh` (one from before `precheck` existed) parses `precheck <path>` as CREATE mode:
      # branch `precheck`, exit 0, a NEW WORKTREE. Keyed on rc, that made a REPORT-ONLY run — which the
      # contract calls "nothing touched", `applied=0` — create a branch and a worktree on the hub and then
      # report success. Measured by review against the mixed pair; both lines are now required.
      printf '%s\n' "$pc_out" | sed 's/^/  precheck: /' >&2
      emit 3 refused "why=precheck-unreadable behind=$behind_before"
      return 3 ;;
  esac

  # ── 0d. THE IGNORED-COLLISION GUARD, ASKED — IN BOTH MODES ──────────────────────────────────
  # ⛔ A MOVE MUST NOT WRITE OVER A HUB-LOCAL IGNORED PATH, AND THE PLAN MUST KNOW IT TOO. `git status
  # --porcelain` is EMPTY for an ignored file, so every gate above passes; the attach's own predicate is
  # satisfied by construction when the detached HEAD is an ancestor of the base; and `salvage` captures
  # no ignored junk — so a detached hub with a local `.env` at a path the base writes was ATTACHED, the
  # file overwritten without a word, no ref to recover from, and the pass record said
  # `applied=1 ok=1 verdict=converged` (measured; agent-infra#4283 review at d0c6ba2d1). The advance arm
  # refused the identical collision, which is what made the attach's silence a defect rather than a
  # design choice.
  #
  # ASKED, not mirrored: the predicate is `ignored-collision.sh`, the same file the advance and the
  # attach run at their point of mutation. A second copy here would be free to drift from the one that
  # actually refuses — and a report that advertises a plan its own apply refuses is the false PASS this
  # pass exists to remove, which is why both modes are gated.
  #
  # WHICH RELATIONS: the attach writes `refs/heads/<base>`; the advance writes `origin/<base>`. A
  # detached box that is also behind does BOTH (attach, then advance), so both are asked — refusing the
  # second one here, before the attach, is strictly better than moving the tree and then refusing.
  ask_targets=""
  if [ "$detached" = "1" ]; then
    ask_targets="refs/heads/$branch"
    [ "$behind_before" -gt 0 ] && ask_targets="$ask_targets origin/$branch"
  elif [ "$behind_before" -gt 0 ]; then
    ask_targets="origin/$branch"
  fi
  for tgt in $ask_targets; do
    ign_rc=0
    ign_out="$(bash "$IGNORED_SH" "$repo" "$tgt" 2>&1)" || ign_rc=$?
    case "$ign_rc" in
      0) : ;;
      3) printf '%s\n' "$ign_out" | sed 's/^/  ignored: /' >&2
         emit 3 refused "why=ignored-collision base=$branch target=$tgt behind=$behind_before dirty=$dirty"
         return 3 ;;
      *) printf '%s\n' "$ign_out" | sed 's/^/  ignored: /' >&2
         emit 3 refused "why=ignored-collision-unreadable base=$branch target=$tgt behind=$behind_before"
         return 3 ;;
    esac
  done

  # ⛔ THE CAPTURE IS DECIDED FIRST, AND IT PRECEDES THE ATTACH. One reason per shape, and both are
  # measured rather than theoretical:
  #   · DETACHED + DIRTY (the cell shape): the attach refuses a dirty tree, so a capture that runs
  #     after it can never run at all — the box can never converge. The capture is HEAD-relative, so
  #     it works on a detached HEAD; that is why `hub-worktree.sh salvage` accepts one.
  #   · ATTACHED + DIRTY + BEHIND: the advance refuses a dirty tree, so the capture precedes it too.
  # A dirty base that needs NO move (on its base, `behind=0`) is left exactly as it is and reported
  # `current` with its `dirty=` count: this pass converges a checkout, it does not tidy one.
  capture=0
  if [ "$dirty" != "0" ] && { [ "$detached" = "1" ] || [ "$behind_before" -gt 0 ]; }; then capture=1; fi

  if [ "$detached" = "1" ]; then KIND=attached; else KIND=advanced; fi
  [ "$capture" = "1" ] && KIND=salvaged
  if [ "$detached" = "0" ] && [ "$behind_before" -eq 0 ]; then KIND=current; fi

  PLAN_FIELDS="dirty=$dirty behind=$behind_before"
  [ "$detached" = "1" ] && PLAN_FIELDS="dirty=$dirty behind=$behind_before branch=$branch head=$head_before"
  # A NO-OP IS NOT A "WOULD". Nothing moves for `current`, so the report says the same word the apply run
  # would (`would-current` would imply an effect that neither mode has), and it carries the same fields.
  [ "$KIND" = "current" ] && PLAN_FIELDS="behind=0 ahead=$ahead head=$head_before branch=${cur_branch:-detached} dirty=$dirty"

  if [ "$MODE" != "apply" ]; then
    # The label an operator already knows, not a mechanical `would-$KIND` (`would-advanced` is not a
    # sentence and changes a vocabulary the refusal remedy points at). The MAPPING is total: every KIND
    # has a report label, so a new KIND cannot ship with no report form — and the suite asserts the pair
    # agree, which is the property that actually matters (report must not advertise more than apply does).
    case "$KIND" in
      current)  emit 0 current     "$PLAN_FIELDS" ;;
      advanced) emit 0 would-advance "$PLAN_FIELDS" ;;
      salvaged) emit 0 would-salvage "$PLAN_FIELDS" ;;
      attached) emit 0 would-attach  "$PLAN_FIELDS" ;;
      *) err "internal: no report label for KIND=$KIND — refusing to guess one"; emit 1 refused "why=internal-no-report-label"; return 1 ;;
    esac
    return 0
  fi

  # ── 1. THE CAPTURE, BEFORE ANY MOVE THAT WOULD REFUSE A DIRTY TREE ───────────────────────────
  # ⛔ ORDER IS THE SAFETY PROPERTY. A capture can only ever ADD a recoverable ref; an advance — or an
  # attach — before a capture is the irreversible direction. A refusal here ends the repo: there is no
  # fallback that moves a tree whose work could not be preserved, and that is exactly the guarantee
  # suite arm N pins.
  if [ "$capture" = "1" ]; then
    if ! run_salvage "$repo"; then
      printf '%s\n' "$SALVAGE_OUT" | sed 's/^/  salvage: /' >&2
      emit 3 refused "why=${SALVAGE_WHY:-salvage-refused} dirty=$dirty behind=$behind_before"
      return 3
    fi
    # A capture that LANDED but left residue is a success with a warning, and the ref is on the line.
    if [ -n "${SALVAGE_RESIDUE:-}" ]; then
      residue="yes"
      err "$SALVAGE_RESIDUE"
    fi
    did="salvaged"
    # The capture moves the tree back to HEAD+clean when it fully succeeds (on a detached HEAD it is
    # still detached — attaching is the NEXT move, not this one's), so re-read before the attach.
    head_before="$(git_ "$repo" rev-parse --short HEAD)"
    dirty="$(dirty_count "$repo")"
  fi

  # ── 2. THE ATTACH — DETACHED ONLY, AND NOW CLEAN ─────────────────────────────────────────────
  # ⛔ THE MOVE ITSELF IS DELEGATED to cell-checkout-converge-attach.sh, which re-runs every failsafe at
  # the point of mutation. Two reasons, and the second is the one that bit: the main-worktree-guard's
  # script-content walk cannot statically prove a bare `git checkout` safe, so authoring it here made
  # the whole file — including its `--help` and its test suite — unrunnable from a hub-rooted session.
  # (Same delegation, same reason, as hub-worktree-refresh-advance.sh.)
  if [ "$detached" = "1" ]; then
    if ! ATTACH_OUT="$(bash "$ATTACH_SH" "$repo" "$branch" 2>&1)"; then
      printf '%s\n' "$ATTACH_OUT" | sed 's/^/  attach: /' >&2
      # ⛔ `base_ahead=` IS EMITTED BY BOTH PRODUCERS OF THIS LABEL. The other one is the plan-stage gate
      # above; `--help` documents the field unconditionally, so a producer that omitted it would make the
      # documented contract false for this arm (review round 3). At this point it is 0 by construction —
      # the plan-stage gate already refused any `> 0` — and saying so is what keeps the field honest.
      emit 3 refused "why=attach-failed base_ahead=$local_ahead behind=$behind_before branch=$branch dirty=$dirty"
      return 3
    fi
    [ "$did" = "salvaged" ] || did="attached"
    cur_branch="$branch"
    head_before="$(git_ "$repo" rev-parse --short HEAD)"
  fi

  if [ "$behind_before" -eq 0 ]; then
    # `ahead=` is reported even here: a base that carries unpushed commits is NOT a convergence
    # problem (there is nothing to advance onto), but it IS something the reader must see, and the
    # `current` line would otherwise imply a clean, empty-of-local-work base.
    # ⛔ RE-READ AFTER THE ATTACH. `ahead` was taken against a DETACHED HEAD, so on the `attached` arm it
    # describes the PRE-move commit: a detached hub at the upstream tip whose LOCAL base carried an
    # unpushed commit emitted `ahead=0` on a success line whose `head=` was already the post-attach head
    # (measured). One line mixing a pre-move reading with a post-move head misdescribes the box, and that
    # is the defect class this pass exists to remove — the same family as `head_before=` being rewritten.
    [ "$detached" = "1" ] && ahead="$(count_ahead "$repo" "$branch")"
    case "$ahead" in ''|*[!0-9]*) ahead=unknown ;; esac
    if [ "$detached" = "1" ]; then
      emit 0 "$KIND" "behind_before=0 behind_after=0 ahead=$ahead head=$head_before branch=$cur_branch dirty=$dirty"
      return 0
    fi
    emit 0 current "behind=0 ahead=$ahead head=$head_before branch=${cur_branch:-detached} dirty=$dirty"
    return 0
  fi

  # ── 3. AHEAD IS ALWAYS A REFUSAL, AND WITH `behind > 0` IT IS ALWAYS `diverged` ────────────────
  # ⛔ THERE IS NO `ahead` LABEL HERE, DELIBERATELY. Reaching this point means `behind > 0`, i.e. the
  # upstream carries commits HEAD lacks; a HEAD that ALSO carries commits is therefore divergent by
  # definition. The `behind=0 + ahead>0` case is answered by the `current` arm above (nothing to
  # advance onto), so a separate `ahead` arm here would be a branch that can never fire — the
  # inert-enforcer shape this fleet keeps removing — so it does not exist, and `--help` must not
  # advertise it either.
  ahead="$(count_ahead "$repo" "$branch")"
  case "$ahead" in
    ''|*[!0-9]*) emit 3 refused "why=ahead-unreadable behind=$behind_before"; return 3 ;;
    0) : ;;
    *) emit 3 refused "why=diverged ahead=$ahead behind=$behind_before"; return 3 ;;
  esac

  # ── 4. THE ADVANCE, DELEGATED ───────────────────────────────────────────────────────────────
  if [ "$MODE" != "apply" ]; then
    emit 0 would-advance "behind=$behind_before head=$head_before branch=$branch dirty=$dirty"
    return 0
  fi
  if ! run_refresh "$repo"; then
    # `hub-worktree.sh` re-checks cleanliness and the ignored-collision case at the point of mutation,
    # so a refusal here is a real one and its own words are the most useful thing to print.
    # ⛔ THE DOMINANT CAUSE IS NAMED FIRST: a capture that landed with residue leaves the tree dirty, so
    # the advance refuses — and reporting that as `sanctioned-path-refuses` alone would send the reader
    # hunting in hub-worktree.sh for a defect that is a human's leftover staged entry.
    printf '%s\n' "$REFRESH_OUT" | sed 's/^/  refresh: /' >&2
    case "$REFRESH_OUT" in
      *"refusing a /tmp main repo"*) emit 3 refused "why=tmp-repo-refused behind=$behind_before" ;;
      *)
        if [ "$dirty" != "0" ]; then
          emit 3 refused "why=capture-left-residue dirty=$dirty behind=$behind_before"
        else
          emit 3 refused "why=sanctioned-path-refuses behind=$behind_before"
        fi ;;
    esac
    return 3
  fi

  head_after="$(git_ "$repo" rev-parse --short HEAD)"
  behind_after="$(count_behind "$repo" "$branch")"
  if [ -z "$behind_after" ]; then
    # The advance reported success and the re-read could not be taken. The pass knows it cannot say the
    # repo converged, so it says exactly that — the old label (`still-behind`) claimed a measured
    # distance it did not have.
    emit 3 refused "why=behind-unreadable head_after=$head_after branch=$branch"
    return 3
  fi
  if [ "$behind_after" != "0" ]; then
    # The upstream moved between the advance and the re-read. Nothing is wrong with the move; the repo
    # is simply not at the tip any more, and saying so is the point of the re-read.
    emit 3 refused "why=still-behind behind_after=$behind_after"
    return 3
  fi
  # ⛔ THE FINAL LABEL IS THE ONE THE PLAN PUBLISHED, NOT A SECOND DERIVATION. It used to be recomputed
  # from `did=`, i.e. from what the run happened to do — so a later edit to the arms could make apply
  # emit a different verdict than the report predicted, with nothing to notice it. `KIND` is the plan;
  # this is the same value, so the two modes cannot drift apart silently.
  kind="$KIND"
  # ⛔ A `salvaged` LINE WITHOUT ITS REF WOULD BE THE ONE THING THIS PASS MUST NEVER BE: a report that
  # uncommitted work moved somewhere it cannot name. `emit` appends it from SAVED_REF, so this asserts
  # the field rather than trusting it.
  if [ "$kind" = "salvaged" ] && [ -z "${SAVED_REF:-}" ]; then
    err "internal: a capture is being reported with no ref — refusing to claim it"
    emit 1 refused "why=internal-no-ref"
    return 1
  fi
  emit 0 "$kind" "behind_before=$behind_before behind_after=0 head_before=$head_before head_after=$head_after branch=$branch dirty=$dirty"
  return 0
}

# ── verify: the GATE answers "is this box admissible", not this script ────────────────────────
run_verify() { # <repo> -> prints the preflight's verdict line(s); 0 ok · 3 the box refused · 1 cannot verify
  # `CELL_CONVERGE_PREFLIGHT_SH` is a TEST seam (a stub with a known verdict), in the same spirit as the
  # repo's other `*_SH` seams: it names the instrument, and the verdict it returns is still the
  # instrument's own. It is not a place to hide a threshold.
  local pre="${CELL_CONVERGE_PREFLIGHT_SH:-$SELF_DIR/../orchestrator-harness/cell-lane-preflight.sh}"
  # ⛔ A MISSING INSTRUMENT IS AN OPERATIONAL FAILURE (1), NOT A REFUSAL BY THE BOX (3). Mapping it to 3
  # let a caller keying on "the box refused" publish a checkout remedy for a box whose preflight was
  # simply not deployed — a remedy that cannot possibly help.
  [ -f "$pre" ] || { printf 'verify=unknown reason=preflight-absent path=%s\n' "$pre"; return 1; }
  # ⛔ NO THRESHOLD IS PASSED HERE. The gate's own default (CELL_PREFLIGHT_MAX_BEHIND) is the one
  # number that decides "stale"; overriding it here would be a second instrument by the back door.
  local out rc line
  out="$(bash "$pre" --repo "$1" 2>&1)"; rc=$?
  line="$(printf '%s\n' "$out" | grep -F 'LANE_CAPABILITY=' || true)"
  # A probe that ran and printed no verdict line is CANNOT-VERIFY, exactly as its own exit table says:
  # every caller must refuse on rc=2. So 1, not 0 and not 3.
  [ -n "$line" ] || { printf 'verify=unknown reason=no-verdict-line rc=%s\n' "$rc"; return 1; }
  printf '%s\n' "$line"
  case "$rc" in
    0) return 0 ;;
    3|85) return 3 ;;
    *) return 1 ;;
  esac
}

# ── pass record ──────────────────────────────────────────────────────────────────────────────
write_record() { # <rc> <verdict> — `applied` is derived from MODE, never passed in
  local dir="$1" rc="$2" verdict="$3" epoch iso tmp applied ok
  epoch="$(date -u +%s)"; iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # ⛔ `applied=` IS ITS OWN FIELD AND `ok=` IS DERIVED FROM IT. A report-only run (the DEFAULT) used to
  # record `ok=1 verdict=converged` over a box that was still stale and dirty: nothing was applied, and
  # the record claimed the pass's effect. That is the exact false PASS the pass exists to remove, and
  # `history.jsonl` is what a monitor reads to answer "is this box converged". Report mode therefore
  # records `applied=0 ok=unknown verdict=reported` — the run's verdict is the per-subject `lines` block,
  # which is honest in both modes.
  case "$MODE" in
    apply) applied=1 ;;
    *)     applied=0 ;;
  esac
  if [ "$applied" = "1" ] && [ "$rc" = "0" ]; then ok=1; else ok=unknown; fi
  tmp="$dir/last-pass.env.tmp-$$"
  {
    printf 'epoch=%s\niso=%s\nmode=%s\napplied=%s\nok=%s\nrc=%s\nverdict=%s\n' \
      "$epoch" "$iso" "$MODE" "$applied" "$ok" "$rc" "$verdict"
    printf 'subjects=%s\n' "$SUBJECTS"
    printf 'lines<<EOR_\n%s\nEOR_\n' "$SUBJECT_LINES"
  } >"$tmp" 2>/dev/null && mv -f "$tmp" "$dir/last-pass.env" 2>/dev/null || {
    err "could not write the pass record at $dir/last-pass.env — the run's readings are on stdout above"
    return 1
  }
  # One JSONL line per pass, appended: the history is what answers "did this pass ever run on this
  # box", which a single last-pass record cannot (the #2198 class: an installed pass whose classes
  # never run reads identical to one that ran clean).
  # `ok` is unquoted when it is the NUMBER 1 and quoted otherwise: `{"ok":unknown}` is not JSON, and a
  # history file that cannot be parsed is a history nobody reads.
  case "$ok" in 1) _okv=1 ;; *) _okv="\"$ok\"" ;; esac
  printf '{"epoch":%s,"iso":"%s","mode":"%s","applied":%s,"ok":%s,"rc":%s,"verdict":"%s","subjects":%s}\n' \
    "$epoch" "$iso" "$MODE" "$applied" "$_okv" "$rc" "$verdict" "$SUBJECTS" >>"$dir/history.jsonl" 2>/dev/null || true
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

# ⛔ NO RETRY LOOP, AND THE TWO FAILURES KEEP THEIR OWN CODES. A retry conflated them: `1` originally
# meant "a stale lock was cleared, try again", so a state dir that could NEVER host a lock was retried
# and then reported as `why=lock-held` exit 4 — "another pass is mid-flight" — which is the one thing it
# is not. Measured on a state dir holding a FILE where the lock belongs: rc=4 and no diagnostic.
acquire_lock "$DIR"; LOCK_RC=$?
case "$LOCK_RC" in
  0) : ;;
  1) exit 1 ;;   # cannot create — acquire_lock already printed why
  4) printf 'converge=refused why=lock-held dir=%s\n' "$DIR"; exit 4 ;;
  *) printf 'converge=failed why=lock-unexpected rc=%s dir=%s\n' "$LOCK_RC" "$DIR"; exit 1 ;;
esac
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
  # A path is DATA, not JSON syntax: a quote in a path would make `history.jsonl` unparseable, and an
  # unparseable history is a history nobody reads. Escaped rather than trusted.
  SUBJECTS="$SUBJECTS\"$(printf '%s' "$r" | sed 's/\\/\\\\/g; s/"/\\"/g')\""
  SUBJECT_LINES="${SUBJECT_LINES}${out}"$'\n'
  case "$rc" in
    0) : ;;
    *) [ "$WORST" -eq 0 ] && WORST="$rc" ;;
  esac
done

if [ "$VERIFY" = "1" ]; then
  for r in ${REPOS[@]+"${REPOS[@]}"}; do
    # ⛔ THE VERIFY READING IS RECORDED, NOT ONLY PRINTED. §3.17 and this file both say `--verify` records
    # the preflight's OWN verdict; it used to print it to stdout and leave the record's `lines` block with
    # the converge line alone — so the artifact an operator reads later never carried the gate's answer.
    # ⛔ AND ITS RC ALWAYS FOLDS. `|| { [ "$WORST" -eq 0 ] && WORST=3; }` discarded a verify failure
    # whenever converge had already produced 1 or 3 — one failure hiding a different one, on the surface
    # whose whole job is to say which states hold.
    vout="$(run_verify "$r" 2>&1)"; vrc=$?
    printf '%s\n' "$vout"
    SUBJECT_LINES="${SUBJECT_LINES}${vout}"$'\n'
    case "$vrc" in
      0) : ;;
      *) WORST="$vrc" ;;   # last word wins: the gate's answer is the more specific one
    esac
  done
fi

case "$WORST" in
  0) verdict=converged ;;
  1) verdict=failed ;;
  3) verdict=refused ;;
  *) verdict=failed ;;
esac
# A report-only run can be rc=0 with nothing applied — the verdict then says `reported`, never
# `converged`, so the record cannot be read as an effect that did not happen.
if [ "$MODE" != "apply" ] && [ "$WORST" = "0" ]; then verdict=reported; fi
write_record "$DIR" "$WORST" "$verdict" || [ "$WORST" -ne 0 ] || WORST=1

printf 'converge-pass mode=%s verdict=%s rc=%s subjects=%s dir=%s\n' "$MODE" "$verdict" "$WORST" "${#REPOS[@]}" "$DIR"
exit "$WORST"
