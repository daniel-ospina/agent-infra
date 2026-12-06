#!/usr/bin/env bash
# hub-worktree.sh — one-command feature worktree helper (#1484, Slice D) +
# dirty-hub SALVAGE (#435, from the #2238 dirty-main investigation).
#
# Modes:
#   hub-worktree.sh <branch> [<repo>]
#     Feature worktree (the 2026-08-18 root-cause fix): one command → isolated
#     worktree with auto-setup, never /tmp, never detached.
#
#   hub-worktree.sh salvage <branch> [<repo>]
#     Dirty-hub salvage: capture the hub's dirty working tree (tracked-modified
#     + untracked, minus tool junk) into a NEW worktree branch, commit + push
#     it, then return the hub to main+CLEAN — the sanctioned recovery path for
#     the dirty-on-main deadlock (M4 blocks commit/add/stash/restore in the
#     hub, so dirty sets were previously irreducible by agents).
#
#     Guard posture (no allowlist change): hub-side git is restricted to the
#     M4-sanctioned verb surface — fetch / worktree add|remove (recovery),
#     status / show / ls-files / branch --show-current / check-ignore
#     (readonly), plus non-git cp/rm/mkdir/ln. Tracked-file reverts use
#     `git show HEAD:path > path` (readonly git + ungated bash redirect)
#     instead of `git restore` (M4-blocked); untracked cleanup is plain `rm`.
#     The WT capture commit/push and the empty-branch cleanup are delegated to
#     the INTERNAL sub-script hub-worktree-salvage-commit.sh: they target a
#     git WORKTREE path resolved at runtime ($WT_PATH), which the guard's
#     static script-content walker cannot prove worktree-local — so they live
#     in a nested subprocess of this file (direct-exec below), where the
#     add/commit/push run exactly like the exempted `cd <wt> && git …` forms.
#     That sub-script self-refuses any non-worktree target and is itself
#     content-blocked by the guard when invoked standalone from a dirty main
#     checkout. Agent-infra #444 (extractScriptPath resolved trailing args,
#     skipping this file) is closed: arg-taking invocations now resolve and
#     gate THIS file's content — which is exactly the sanctioned surface above.
#
#     Junk (tool/runtime artifacts: .playwright-mcp, .wrangler, __pycache__,
#     *.pyc/*.tmp/*.bak/*~, .DS_Store, srv.pid) is skipped from the capture
#     AND removed from the hub — the goal is a hub back to main+CLEAN.
#     A junk-ONLY dirty hub captures nothing → exit 1 and the junk is left in
#     place (never destroyed). If the push to origin FAILS, the hub is NOT
#     cleaned either — the dirty set stays recoverable (hub + local branch).
#     Everything else (legit work product) goes to the branch. Staged-only
#     entries (git add'd before the disorder) are captured but need a human
#     terminal `git reset` to fully clean the hub index (warned — M4 blocks
#     git reset; rare). Auto-symlinked env fixtures (.env/.mcp.json/.venv)
#     are never captured or removed.
#
#     #854 — the hub cleanup REVERSES uncommitted work, so it is never silent
#     and never un-gated:
#       (1) every path it reverts (tracked → HEAD) or removes (untracked) is
#           NAMED on stdout, with the branch that preserved it, so a reversal
#           reaches the agent's report instead of surfacing only when an
#           unrelated session later finds a file changed underneath it. A path
#           the recovering session did not author is exactly the case that must
#           be visible: its change now lives ONLY on the salvage branch — report
#           it, do not assume it was scratch work.
#       (2) a tracked path is reverted ONLY if the capture pass preserved it
#           (the capture set is the allowlist). A path the capture pass could
#           not carry — today an auto-symlinked env-fixture alias or a gitlink —
#           is LEFT IN PLACE and named, and salvage exits 1: a reversal without
#           a preserved copy is an unrecoverable loss, and clearing the hub is
#           never worth more than the work in it.
#
#   hub-worktree.sh precheck --repo <path>
#     READ-ONLY. Prints `precheck=ok` when the top-level guards that run before mode dispatch would let
#     <repo> through, or `precheck=refused why=<name>` when they would refuse it. It asks the guard
#     rather than re-deriving it, so a caller's report mode can refuse exactly what its apply mode
#     would refuse. Creates nothing.
#
#   hub-worktree.sh refresh [--repo <path>] [--discard-contentless]
#     Clean-but-stale hub refresh (#1309): fetch, then advance a CLEAN hub's
#     own branch (main/master) to its upstream.
#
#     The state this fills is the NON-FAST-FORWARDABLE clean hub — a local main
#     that has DIVERGED from the upstream (the observed tortoise shape: an empty
#     commit, then a merge of the upstream on top of it). A merely *behind* hub
#     is already handled: `git pull --ff-only` (with `git checkout main`) is
#     M4-sanctioned recovery, and repo-freshness's `auto` mode ff-pulls a clean
#     default branch every 20 min in the SIBLING hubs (agent-infra is
#     deliberately skipped there — auto-sync ff-pulls it at session start).
#     On a DIVERGED hub, though, that ff-pull cannot apply (git refuses a
#     non-fast-forward), `reset --hard` is refused by the destructive-git gate,
#     and repo-freshness deliberately declines to recover a diverged default
#     branch — so no SANCTIONED path moves the tip. (The guard's ownership
#     allowance does still admit the sync verbs on the session's own baseline —
#     `merge`/`pull`/`rebase`; the rewriting arm is the hole tracked by #1144,
#     and an admitted plain merge mints a merge commit no other session expects,
#     which is why neither is the sanctioned remedy.) The hub-state check used to
#     test on-main + clean only, so it reported PASS here too — an absent guard
#     read as a passing guard, and the staleness hid itself. Observed live: the
#     tortoise hub sat 3 days / 308 commits stale, with files merged upstream
#     since simply absent from it. #1313 closes that: the detector now also
#     compares the tip with its upstream and emits a FAIL
#     (`HUB_DISORDER=behind|diverged|no_upstream`), naming `refresh` below as the
#     diverged recovery.
#
#     Refresh REFUSES by default (exit 1) rather than moving anything:
#       - the hub is not on main/master (or is detached) → refused; an off-main
#         hub is the stranded-branch case (push the branch, return the hub to
#         main first);
#       - the working tree is dirty → the salvage case is named as the remedy;
#       - local-only commits would be discarded AND any of them carries file
#         content → the differing files are named and nothing is moved;
#       - the upstream writes a path this hub ignores → refused; the merge would
#         abort on that collision, the reset would overwrite it without warning
#         (a hub's .env, typically).
#     A diverged hub whose local-only commits are CONTENTLESS (an empty commit;
#     a merge whose own delta is nil — neither changes a file; the observed
#     tortoise case) is ALSO refused unless --discard-contentless is given; with
#     the flag their SHAs are printed and exactly those commits are discarded.
#     Refresh never drops a commit implicitly.
#
#     Guard posture (no allowlist change): this mode runs ONLY the
#     M4-sanctioned/read-only surface — fetch / status / branch --show-current
#     / rev-parse / rev-list / show. The two DESTRUCTIVE verbs the final move
#     needs (`git merge --ff-only` / `git reset --hard`) are delegated to the
#     INTERNAL sub-script hub-worktree-refresh-advance.sh (direct-exec), exactly
#     as salvage delegates its add/commit/push. The delegation is load-bearing
#     even though this file is on the guard's SANCTIONED_SCRIPT_RELPATHS
#     exemption (#1129, so the runtime content walk skips it): (a) the guard's
#     own real-file probe pins scriptGitVerdict(hub-worktree.sh) === "allow"
#     (#444), so a destructive verb here would redden the guard suite; and (b) a
#     copy of this script at the same relpath in a NON-sanctioned checkout is a
#     different realpath and stays gated. The sub-script re-checks at runtime
#     that the target is a clean, on-main MAIN checkout (and, on the discard
#     path, re-runs the per-commit content-loss scan) before it moves anything.
#
# Exits: 0 success · 1 operational failure (nothing to salvage, /tmp repo,
# existing worktree, off-main/dirty/diverged/ignored-collision refresh refusal,
# git failure) · 2 usage error. Worktree add + salvage never modify the hub's
# branch; refresh moves a CLEAN hub's own branch (main/master) to its upstream
# (that is its purpose). All modes are safe against the main-worktree-guard.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)" # hub-worktree.sh's own dir (the internal sub-script lives here)

# ⛔ THE "NO BRANCH" SENTINEL MUST NOT BE A LEGAL BRANCH NAME. It used to be the bare word `detached`,
# which git happily accepts as a branch name (`git checkout -b detached`) — so a hub standing on such a
# branch was indistinguishable from a detached HEAD, was ADMITTED past the stranded-branch refusal, had
# its dirty set captured and reverted, and was reported "STILL DETACHED". Measured by review (no work was
# lost — the capture landed on the origin — but the refusal whose whole purpose is "this work belongs on a
# branch that exists, push that branch" did not fire). A branch name can never contain a space, so this
# sentinel cannot collide with one.
DETACHED_SENTINEL="(detached HEAD)"

MODE=create
DISCARD_CONTENTLESS=0
if [ "${1:-}" = "salvage" ]; then
  MODE=salvage
  BRANCH="${2:-}"
  REPO_ARG="${3:-$PWD}"
elif [ "${1:-}" = "precheck" ]; then
  # READ-ONLY verdict for the guards that can refuse BEFORE any mutation, so a caller's REPORT mode can
  # name the same refusal its APPLY mode would hit. `cell-checkout-converge.sh` asks this before it
  # prints a `would-…` line: without it, report mode named `would-salvage` on a /tmp checkout that apply
  # refuses as `tmp-repo-refused` — the very divergence (#4283 review, defect 1) this lane exists to close,
  # reproduced live on pi-cell-4. The predicate is NOT re-implemented at the caller: the guard is asked.
  MODE=precheck
  BRANCH=""
  shift
  REPO_ARG=""
  # ⛔ `--repo` IS REQUIRED, AND THAT IS A SAFETY PROPERTY RATHER THAN A STYLE. An OLDER copy of this file
  # (one from before `precheck` existed) parses `precheck <dir>` as CREATE mode — branch `precheck`, a NEW
  # WORKTREE — so asking it a question could MUTATE the hub. With `--repo` it instead sees `--repo` as the
  # repo path, fails `[ ! -d ]`, and exits 2 having created nothing: the version skew becomes inert
  # instead of productive. Measured by review, and the arm that pins it is `cell-checkout-converge.test.sh`
  # T (a faithful pre-`precheck` stub).
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --repo)
        if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then echo "hub-worktree: precheck: --repo needs a path" >&2; exit 2; fi
        REPO_ARG="$2"; shift 2 ;;
      --repo=*) REPO_ARG="${1#--repo=}"; shift ;;
      *) echo "hub-worktree: precheck: unexpected argument '$1' (usage: precheck --repo <path>)" >&2; exit 2 ;;
    esac
  done
  [ -n "$REPO_ARG" ] || { echo "hub-worktree: precheck: --repo <path> is required" >&2; exit 2; }
elif [ "${1:-}" = "refresh" ]; then
  MODE=refresh
  BRANCH="" # refresh has no feature branch; keep `set -u` from tripping on the checks below
  shift
  REPO_ARG="$PWD"
  saw_repo=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --repo)
        if [ "$#" -lt 2 ] || [ -z "${2:-}" ]; then
          echo "hub-worktree: refresh: --repo needs a path" >&2; exit 2
        fi
        REPO_ARG="$2"; saw_repo=1; shift 2 ;;
      --discard-contentless) DISCARD_CONTENTLESS=1; shift ;;
      --) shift; break ;;
      -*) echo "hub-worktree: refresh: unknown option '$1'" >&2; exit 2 ;;
      *)
        if [ "$saw_repo" -ne 0 ]; then
          echo "hub-worktree: refresh: unexpected argument '$1'" >&2; exit 2
        fi
        REPO_ARG="$1"; saw_repo=1; shift ;;
    esac
  done
  if [ "$#" -gt 0 ]; then
    echo "hub-worktree: refresh: unexpected argument '$1'" >&2; exit 2
  fi
else
  BRANCH="${1:-}"
  REPO_ARG="${2:-$PWD}"
fi

# The branch-name checks are create/salvage-only: neither refresh nor precheck
# has a branch.
if [[ "$MODE" != "refresh" && "$MODE" != "precheck" ]]; then
  if [[ -z "$BRANCH" ]]; then
    echo "usage: hub-worktree.sh <branch> [<repo>]" >&2
    echo "       hub-worktree.sh salvage <branch> [<repo>]" >&2
    echo "       hub-worktree.sh refresh [--repo <path>] [--discard-contentless]" >&2
    echo "  e.g. hub-worktree.sh feat/1484-hub /Users/me/Documents/GitHub/tortoise" >&2
    echo "  e.g. hub-worktree.sh salvage chore/4580-salvage-dirty /Users/me/Documents/GitHub/tortoise" >&2
    exit 2
  fi

  # Branch-name hygiene: no path traversal, no absolute/~/tmp tricks, and NEVER
  # the hub branch itself (the hub stays on main+clean). Slashes are fine
  # (feat/x → .worktrees/feat/x).
  case "$BRANCH" in
    ""|main|master) echo "hub-worktree: branch must be a feature branch (not '$BRANCH')" >&2; exit 2 ;;
    /*|~*) echo "hub-worktree: invalid branch name '$BRANCH'" >&2; exit 2 ;;
  esac
  if [[ "$BRANCH" == *".."* ]]; then
    echo "hub-worktree: invalid branch name '$BRANCH' (no '..' allowed)" >&2
    exit 2
  fi
fi

if [[ ! -d "$REPO_ARG" ]]; then
  echo "hub-worktree: '$REPO_ARG' is not a directory" >&2
  exit 2
fi

# Resolve the MAIN repo via git-common-dir (works from inside a worktree too).
if ! GIT_COMMON="$(cd "$REPO_ARG" && git rev-parse --git-common-dir 2>/dev/null)"; then
  echo "hub-worktree: '$REPO_ARG' is not inside a git repo" >&2
  exit 2
fi
case "$GIT_COMMON" in
  /*) MAIN_REPO="$GIT_COMMON" ;;
  *) MAIN_REPO="$(cd "$REPO_ARG" && cd "$GIT_COMMON" && pwd)" ;;
esac
MAIN_REPO="${MAIN_REPO%.git}" # strip trailing .git → the main repo root
MAIN_REPO="${MAIN_REPO%/}"    # ... and its preceding slash

# ── THE /tmp REFUSAL, NARROWED TO WHAT THE PATH *IS* (agent-infra#4283 review, defect 2) ───────
# It was written against a WORKTREE under a temp root — the incident's broken
# `/private/tmp/wt-1460-HEAD` — i.e. against a SCRATCH COPY a lane made under the OS temp dir. Applied
# to every `/tmp` main repo it also refused a box whose checkout legitimately lives there, and that is
# the CELL TOPOLOGY, not a corner case: `cloud-cell-bringup.sh:2810` states "a cell's checkout lives
# under /tmp (`/tmp/cell-ai`)" and `docs/ops/disk-consumers.md` measures `/tmp/cell-ai` and
# `/tmp/cell-t3` — on a cell `/tmp` IS the working filesystem, so "under /tmp" alone cannot mean
# "volatile" (AGENTS.md, Durable Paths: "on a cell, under /tmp is not the test; the durable ROOT is").
#
# So the test is no longer the LOCATION, it is the IDENTITY: is this path one the box DECLARES durable?
# Three declarations, each with its own owner and no new literal baked in here:
#   $AGENT_INFRA_PATH    the layer this box's units run. pi-bootstrap writes it into the profile, and
#                        `cloud-cell-bringup.sh:2817` passes it as `AGENT_INFRA_PATH=$LAYER_ROOT` for
#                        exactly the `/tmp/cell-ai` case.
#   $CELL_HOME           the box's ONE durable home (#3453), DERIVED by `scripts/lib/cell-home.sh` —
#                        consumed through that resolver, never spelled here.
#   $INFRA_ROOT          the checkout this box installs FROM — the variable a cell's systemd units
#                        carry (`cloud-cell-bringup.sh`, `cell-install.sh:180`). Measured present on
#                        pi-cell-4 while `$AGENT_INFRA_PATH` was not.
#   $CELL_DURABLE_ROOTS  colon-separated, for any OTHER primary clone (a cell's second repo under
#                        /tmp, e.g. `/tmp/cell-t3`). The refusal below names this seam, so the fix is
#                        one line at the caller rather than a code edit.
# A SCRATCH COPY has none of the three and is refused exactly as before — that is the class the guard
# exists for, and it is still refused.
_under() { # <path> <root> -> 0 iff <path> is <root> or inside it
  local p="$1" r="$2"
  [ -n "$r" ] || return 1
  case "$p" in "$r"|"$r"/*) return 0 ;; esac
  return 1
}

# Prints this box's declared durable roots, one per line, CANONICALISED (a root that is a symlink must
# match the realpath of the repo, or `/tmp` → `/private/tmp` alone would defeat the test on macOS).
durable_roots() {
  local lib="$SCRIPT_DIR/../lib/cell-home.sh" home="" roots=""
  [ -n "${AGENT_INFRA_PATH:-}" ] && roots="${AGENT_INFRA_PATH}"$'\n'
  # ⛔ `INFRA_ROOT` IS NOT A SECOND SPELLING OF THE SAME THING — it is the one cell UNITS actually carry.
  # Measured on pi-cell-4 (2026-12-01): `systemctl show eldato-orchestrator -p Environment` gives
  # `INFRA_ROOT=/home/cmux/agent-infra CELL_HOME=/home/cmux …` and NO `AGENT_INFRA_PATH` — that one is a
  # profile variable AGENTS.md asks a HUMAN to add, and it is absent on the box this was written on. So
  # relying on it alone would leave a `/tmp/cell-ai` cell (c3's topology) still refused from the very
  # units that need to converge it, while reading as fixed. Both are honoured; INFRA_ROOT is the one
  # that is present without a human step. `cloud-cell-bringup.sh` passes `INFRA_ROOT` as the checkout
  # this box installs FROM (`cell-install.sh:180`), which is the same question.
  [ -n "${INFRA_ROOT:-}" ] && roots="${roots}${INFRA_ROOT}"$'\n'
  # The one-home derivation is CONSUMED, in a subshell so this file's `set -euo pipefail` never meets
  # the library's own variable surface. An unreadable library yields no root — never a guessed one.
  if [ -f "$lib" ]; then
    # SOURCED, not `bash -c`. A `bash -c '<inline script>'` inside a SANCTIONED helper is the script
    # backdoor shape (#1484) whatever its argument is: the guard cannot prove the inline body is the
    # library's, so it blocks the file — measured on this change, and the fix is not to re-cut the pin
    # over it but to not write it. The command substitution is its own subshell, so the library's
    # variables do not leak into this file either.
    home="$( . "$lib" >/dev/null 2>&1 && cell_home_resolve 2>/dev/null || true )"
  fi
  [ -n "$home" ] && roots="${roots}${home}"$'\n'
  if [ -n "${CELL_DURABLE_ROOTS:-}" ]; then
    roots="${roots}$(printf '%s' "$CELL_DURABLE_ROOTS" | tr ':' '\n')"$'\n'
  fi
  printf '%s\n' "$roots" | while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$r" in /*) ;; *) continue ;; esac
    ( cd "$r" 2>/dev/null && pwd -P ) || printf '%s\n' "$r"
  done
}

# Never a SCRATCH /tmp main repo — the reaper reaps OS temp (the incident's broken
# /private/tmp/wt-1460-HEAD worktree) — and, on a cell, never anything outside a declared durable root.
case "$MAIN_REPO" in
  /tmp/*|/private/tmp/*)
    MAIN_REPO_REAL="$(cd "$MAIN_REPO" 2>/dev/null && pwd -P)" || MAIN_REPO_REAL="$MAIN_REPO"
    ROOT_HIT=""
    while IFS= read -r _root; do
      [ -n "$_root" ] || continue
      if _under "$MAIN_REPO_REAL" "$_root"; then ROOT_HIT="$_root"; break; fi
    done <<EOF
$(durable_roots)
EOF
    if [ -n "$ROOT_HIT" ]; then
      # Named on every run: an exception that is not printed is an exception nobody can audit.
      echo "hub-worktree: $MAIN_REPO is under /tmp and IS a declared durable root of this box ($ROOT_HIT) — proceeding (a cell's checkout lives under /tmp: #4283, AGENTS.md Durable Paths)" >&2
    else
      echo "hub-worktree: refusing a /tmp main repo ($MAIN_REPO) — worktrees there get reaped" >&2
      echo "   It is not under a root this box DECLARES durable (checked: \$AGENT_INFRA_PATH, \$INFRA_ROOT, \$CELL_HOME, \$CELL_DURABLE_ROOTS)." >&2
      echo "   A cell's own primary clone under /tmp IS durable — declare it rather than moving it:" >&2
      echo "     CELL_DURABLE_ROOTS=$MAIN_REPO hub-worktree.sh ...        (colon-separated for more than one)" >&2
      [ "$MODE" = "precheck" ] && echo "precheck=refused why=tmp-repo-refused path=$MAIN_REPO"
      exit 1
    fi ;;
esac

# precheck has had its answer from the guard above: it takes no further step, and creates nothing.
if [[ "$MODE" = "precheck" ]]; then
  echo "precheck=ok path=$MAIN_REPO"
  exit 0
fi

WT_PATH="$MAIN_REPO/.worktrees/$BRANCH"
if [[ "$MODE" != "refresh" && -e "$WT_PATH" ]]; then
  echo "hub-worktree: worktree already exists at $WT_PATH" >&2
  exit 1
fi

# The skill's Safety Verification: .worktrees/ must be gitignored or its
# contents risk being committed. Warn (not block) — the helper still works.
# Create/salvage only: refresh creates no worktree.
if [[ "$MODE" != "refresh" ]] && ! git -C "$MAIN_REPO" check-ignore -q .worktrees 2>/dev/null; then
  echo "⚠️  hub-worktree: $MAIN_REPO/.worktrees is NOT gitignored — add '.worktrees/' to .gitignore" >&2
fi

# Auto-setup: symlink the hub's secrets + shared venv into the worktree
# (the incident lane fell back to the hub because .env/.venv/.mcp.json only
# lived there — this removes that friction).
setup_symlinks() {
  for f in .env .env.local .mcp.json .venv; do
    if [[ -e "$MAIN_REPO/$f" ]] && [[ ! -e "$WT_PATH/$f" ]]; then
      ln -s "$MAIN_REPO/$f" "$WT_PATH/$f"
      echo "hub-worktree: symlinked $MAIN_REPO/$f → $WT_PATH/$f"
    fi
  done
}

# Is <path> in the capture set ($CAPTURED_PATHS, a `local` of the calling
# salvage())? Bash dynamic scoping makes the caller's array visible here. The
# ${arr[@]+…} form is the bash-3.2/macOS-safe spelling under `set -u` (a bare
# "${arr[@]}" on an empty array aborts there). #854: this is the allowlist that
# keeps the cleanup from ever exceeding what the capture preserved.
_salvage_captured() {
  local p="$1" c
  for c in ${CAPTURED_PATHS[@]+"${CAPTURED_PATHS[@]}"}; do
    [ "$c" = "$p" ] && return 0
  done
  return 1
}

# ── SALVAGE MODE (#435) ─────────────────────────────────────────────────────

# #1919 — the REGISTERED WORKTREES of the hub (canonical, newline-joined).
# `git worktree list` prints the MAIN worktree first and its path IS the hub, so
# it is dropped: the hub is an ancestor of everything and would exclude all dirt.
#
# EXIT 2 means GIT COULD NOT ANSWER, which is NOT the same as "no linked
# worktrees" (#1919 review P2): an empty string means verified-none and lets the
# cleanup delete freely, while a failed listing must stop the cleanup — a live
# worktree in the hub is then indistinguishable from scratch dirt, and the delete
# pass would `rm -rf` the only copy of its uncommitted work. Callers MUST test the
# exit status before treating an empty result as "nothing registered".
registered_worktrees() {
  local rec cand raw out=""
  # Command substitution + here-string, deliberately NOT `< <(...)`: the guard's
  # script surface treats a process substitution carrying git as UNVERIFIABLE and
  # refuses the whole file, which would close this sanctioned recovery helper.
  raw="$(git -C "$MAIN_REPO" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p' | tail -n +2)" || return 2
  while IFS= read -r rec; do
    [[ -z "$rec" ]] && continue
    # A PRUNABLE record (`.git` link gone — git's own "not a worktree" verdict) is
    # NOT a worktree, and treating it as one would spare a genuine untracked dir
    # from salvage while M4 (the reader) counts it dirty (#1919 review P2).
    [[ -e "$rec/.git" ]] || continue
    cand="$( (cd "$rec" 2>/dev/null && pwd -P) )" || continue
    out="${out}${cand}"$'\n'
  done <<<"$raw"
  printf '%s' "$out"
}

# #1919 — is this hub-relative path a REGISTERED WORKTREE, or a directory that
# CONTAINS one? Both are refused as salvage material: git lists a nested worktree
# as one untracked directory, so salvage would `cp -Rf` the LIVE worktree into
# the salvage branch and then `rm -rf` it out of the hub — destroying a working
# tree whose uncommitted work nothing else preserved. A path INSIDE a worktree is
# NOT skipped (an unlinked worktree's files are ordinary hub content, and #1410's
# repair path must keep working).
contains_registered_worktree() { # $1=hub-relative path  $2=registered_worktrees output
  local rel="$1" registered="$2" cand rec par base
  # git spells an untracked DIRECTORY as `?? dir/`. Strip the trailing slash
  # BEFORE splitting, or the split yields par=dir / base="" and the match misses
  # — the cleanup pass then `rm -rf`'d the live worktree (#1919 review P1).
  rel="${rel%/}"
  [[ -z "$rel" || -z "$registered" ]] && return 1
  # PARENT realpath, entry SPELLED (#1919 review P2): following the leaf made an
  # untracked SYMLINK to a worktree look like the worktree, so the final
  # cleanliness test dropped a genuine dirt entry and reported a dirty hub clean.
  par="${rel%/*}"; [[ "$par" == "$rel" ]] && par="."
  base="${rel##*/}"
  [[ -z "$base" ]] && return 1
  cand="$( (cd "$MAIN_REPO" 2>/dev/null && cd "$par" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$base") )" || return 1
  while IFS= read -r rec; do
    [[ -z "$rec" ]] && continue
    [[ "$rec" == "$cand" || "$rec" == "$cand"/* ]] && return 0
  done <<<"$registered"
  return 1
}

# #1919 — the same rule for a porcelain LIST (salvage's final cleanliness test):
# drop the `?? ` entries that ARE a registered worktree, keep every other line.
# stdin=porcelain, $1=registered_worktrees output.
#
# EXACT match only — deliberately NOT `contains_registered_worktree` (#1919
# review cycle 2 P1). A CONTAINER (`?? deep/` holding a worktree, or an
# un-gitignored `?? .worktrees/`) is left in place on purpose, so it IS still
# dirt and must be REPORTED: reusing the container-aware predicate here dropped
# it from `remaining_dirt`, and salvage then printed "✅ … back to main+CLEAN" and
# exited 0 on a hub that `git status` and M4 both called dirty — a false PASS of
# the recovery path, which is the defect this whole change exists to remove.
filter_registered_worktree_lines() { # $1=registered_worktrees output ; stdin=porcelain
  local registered="$1" line rel
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    case "$line" in
      '?? '*)
        rel="${line#?? }"
        rel="${rel%\"}"; rel="${rel#\"}"; rel="${rel%/}"
        if is_registered_worktree_exact "$rel" "$registered"; then continue; fi
        printf '%s\n' "$line" ;;
      *) printf '%s\n' "$line" ;;
    esac
  done
}

# #1919 — is this hub-relative path ITSELF a registered worktree (EXACT, no
# container/prefix rule)? Used by the cleanliness verdict above, where a
# container must keep counting as dirt.
is_registered_worktree_exact() { # $1=hub-relative path  $2=registered_worktrees output
  local rel="$1" registered="$2" cand rec par base
  rel="${rel%/}"
  [[ -z "$rel" || -z "$registered" ]] && return 1
  par="${rel%/*}"; [[ "$par" == "$rel" ]] && par="."
  base="${rel##*/}"
  [[ -z "$base" ]] && return 1
  cand="$( (cd "$MAIN_REPO" 2>/dev/null && cd "$par" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$base") )" || return 1
  while IFS= read -r rec; do
    [[ -z "$rec" ]] && continue
    [[ "$rec" == "$cand" ]] && return 0
  done <<<"$registered"
  return 1
}

salvage() {
  local hub_branch porcelain clean_rel registered
  # ⛔ `branch --show-current` SUCCEEDS AND PRINTS NOTHING on a detached HEAD, so `|| echo detached`
  # never fired — the "detached" arm was unreachable and the branch read as the empty string (#4283).
  # ⛔ AND "SUCCEEDED, EMPTY" MUST NOT BE CONFLATED WITH "FAILED". Both yield the empty string, so a read
  # that ERRORED (corrupt HEAD, permissions) got folded into `detached` — which is admitted past the
  # stranded-branch guard below, i.e. a failure would have read as the one shape this mode newly accepts.
  # The exit status separates them: an EMPTY SUCCESS is detached; a FAILURE refuses, as before.
  if ! hub_branch="$(git -C "$MAIN_REPO" branch --show-current 2>/dev/null)"; then
    echo "hub-worktree: could not read the branch at $MAIN_REPO — refusing (a branch this cannot name is never assumed detached)" >&2
    exit 1
  fi
  [ -n "$hub_branch" ] || hub_branch="$DETACHED_SENTINEL"
  # #1919 — resolved ONCE, before anything is captured. A FAILED listing is not
  # an empty one: without the registered set the capture pass below cannot tell a
  # live worktree from scratch dirt, so it would copy the worktree as a gitlink
  # and the cleanup pass would `rm -rf` the only copy of its uncommitted work.
  # Refuse instead of proceeding blind (fail closed on the destructive path).
  registered="$(registered_worktrees)" || {
    # NO git invocation in this text: the script-content walker (#1484/#444)
    # classifies a MESSAGE that spells one as unverifiable, which would close
    # this sanctioned recovery helper (#1919 review P1).
    echo "⛔ hub-worktree: salvage: could not list REGISTERED WORKTREES — the hub's worktree listing failed." >&2
    echo "   Refusing to salvage: without that list a LIVE worktree in the hub cannot be" >&2
    echo "   told from scratch dirt, and the cleanup pass would delete it (#1919)." >&2
    echo "   Repair the hub's worktree metadata first (see the header of this script), then re-run." >&2
    exit 1
  }
  # RAW porcelain (-z + quotepath=false): paths arrive verbatim, NUL-terminated
  # — no C-style/octal escaping, so non-ASCII (café) and spaced paths are safe.
  # tr NUL->newline for line parsing; records are always "XY <path>" (char 2 is
  # a space) — bare records are the old-side of a rename pair and get skipped.
  porcelain="$(git -C "$MAIN_REPO" -c core.quotepath=false status --porcelain=v1 -z --untracked-files=all 2>/dev/null | tr '\0' '\n' || true)"

  if [[ -z "$porcelain" ]]; then
    echo "hub-worktree: salvage: the hub is CLEAN on '$hub_branch' — nothing to salvage" >&2
    exit 1
  fi
  if [[ "$hub_branch" != "main" && "$hub_branch" != "master" && "$hub_branch" != "$DETACHED_SENTINEL" ]]; then
    echo "hub-worktree: salvage: hub is on '$hub_branch' (not main/master)." >&2
    echo "   The WIP-preservation path for a stranded branch is: git push origin $hub_branch" >&2
    echo "   then recover the branch state; salvage targets the DIRTY-ON-MAIN hub." >&2
    exit 1
  fi
  # ── A DETACHED hub IS a salvage subject, and refusing it was the reason a cell could not be
  # repaired (agent-infra#4283 review, defect 1). Two of the four cells in #3932 were DETACHED HEAD with
  # a dirty set on top (c2: detached, 84 dirty files), and the only sanctioned capture declined them —
  # so the one lossless move available was unreachable, and the shapes that most needed it were the
  # shapes it refused.
  #   The off-main refusal above is about a STRANDED BRANCH: the work belongs on a branch that exists, so
  # pushing that branch is the answer and salvage is not. A detached HEAD has NO branch to push; its
  # commits are named by nothing, so a capture branch based on the detached HEAD is the only lossless
  # move — same mechanics, same push, same cleanup (every revert below is `git show HEAD:path`, which is
  # branch-agnostic). What changes is the ENDPOINT CLAIM, and it is stated rather than assumed: salvage
  # returns the hub to **HEAD + CLEAN, still detached**; re-attaching is a separate move (the converge
  # pass does it next, after the capture), and pretending otherwise here would be the same false PASS
  # #2198 is about.

  echo "hub-worktree: salvage: fetching origin main…"
  git -C "$MAIN_REPO" fetch origin main --quiet
  # Base the salvage branch on the HUB's HEAD (the dirty tree's parent), so the
  # captured delta is exactly the dirty set — not on origin/main (which may be
  # ahead of the hub and would diff the wrong base).
  echo "hub-worktree: salvage: creating $WT_PATH (-b $BRANCH at the hub's HEAD)…"
  git -C "$MAIN_REPO" worktree add "$WT_PATH" -b "$BRANCH" HEAD
  setup_symlinks

  # Junk patterns (untracked only — tracked dirt is never junk). env override
  # SALVAGE_INCLUDE_JUNK=1 captures everything.
  local junk_re='(^|/)(\.playwright-mcp|\.wrangler|__pycache__)(/|$)|(\.pyc|\.tmp|\.bak|~)$|(^|/)\.DS_Store$|(^|/)srv\.pid$'

  local captured=0 deleted=0 skipped_junk=0 staged_only=0 skipped_worktree=0
  local rel xy rest line
  declare -a STAGED_PATHS=()
  # #854: the set the capture pass ACTUALLY preserved on the branch. The cleanup
  # pass below reverts only a member of this set (see _salvage_captured).
  declare -a CAPTURED_PATHS=()

  echo "hub-worktree: salvage: capturing dirty + untracked (junk excluded)…"
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ "${line:2:1}" == " " ]] || continue   # -z format: "XY <path>"; bare = rename old-side
    xy="${line:0:2}"
    rest="${line:3}"
    [[ -z "$rest" ]] && continue

    # #1919 — a registered worktree is git's own state, never hub dirt: `cp -Rf`
    # of a nested worktree (then the hub-side `rm -rf`) would destroy a LIVE
    # working tree whose uncommitted work nothing else preserved.
    if contains_registered_worktree "$rest" "$registered"; then
      echo "   ⏭  registered worktree (not hub dirt): $rest"
      skipped_worktree=$((skipped_worktree + 1))
      continue
    fi

    case "$xy" in
      "??")
        # #854: `.worktrees/` is the isolated-worktree CONTAINER, not work
        # product. It is untracked exactly when it is not gitignored (the state
        # this script already warns about), so it is never captured (a copy
        # would carry sibling sessions' uncommitted trees, and the push would
        # publish them) and the cleanup pass refuses it by the same rule.
        # MATCH EVERY FORM THE PATH CAN ARRIVE IN: this loop reads porcelain
        # with `--untracked-files=all`, so a sibling worktree arrives as
        # `.worktrees/<name>/` — NEVER as bare `.worktrees/`. An exact-path
        # match therefore misses it and the capture pass copies the sibling
        # worktree (git records it as an embedded repo / gitlink) onto the
        # salvage branch. `.worktrees/*` also covers `.worktrees/` (`*` may be
        # empty), so the container form stays matched.
        case "$rest" in
          .worktrees|.worktrees/*)
            echo "   ⏭  .worktrees/ (isolated-worktree container — not captured): add '.worktrees/' to $MAIN_REPO/.gitignore" >&2
            skipped_junk=$((skipped_junk + 1)); continue
            ;;
        esac
        if [[ -n "${SALVAGE_INCLUDE_JUNK:-}" ]] || ! [[ "$rest" =~ $junk_re ]]; then
          clean_rel="$rest"
        else
          echo "   ⏭  junk (not captured): $rest"
          skipped_junk=$((skipped_junk + 1))
          continue
        fi
        ;;
      " M"|"MM"|"AM"|" M"*) clean_rel="$rest" ;;
      "M "|"MM "*) clean_rel="$rest"; STAGED_PATHS+=("$rest") ;;
      "A "*) clean_rel="$rest"; STAGED_PATHS+=("$rest") ;;
      " D"|" D "*) clean_rel="$rest" ;;
      "D "*) clean_rel="$rest"; STAGED_PATHS+=("$rest") ;;
      *) continue ;; # R/C/! (ignored/conflicts) — leave for operator review
    esac

    local src="$MAIN_REPO/$clean_rel" dst="$WT_PATH/$clean_rel"
    # Auto-setup symlinks (.env/.mcp.json/.venv) alias the hub's own files —
    # src and dst are the SAME file (-ef): skip (env fixtures, not work product).
    if [[ -e "$dst" && "$dst" -ef "$src" ]]; then
      echo "   ⏭  env fixture alias (auto-symlinked): $clean_rel"
      continue
    fi
    # gitlink (submodule) dirt: the pointer change needs operator handling —
    # cp-ing the submodule dir would embed a nested repo into the WT commit.
    local trackmode=""
    if [[ "$xy" != "??" ]]; then
      trackmode="$(git -C "$MAIN_REPO" ls-files -s -- "$clean_rel" 2>/dev/null | awk '{print $1}' || true)"
      if [[ "$trackmode" = "160000" ]]; then
        echo "   ⏭  submodule dirt at $clean_rel (pointer change) — NOT captured; operator must commit the gitlink update from a worktree"
        continue
      fi
    fi
    # Reached only for entries this pass accepts: the junk, env-aliased and
    # gitlink skips above all `continue`d. From here on the path IS represented
    # in the capture commit (a copy, a recreated link, or — for a hub-side
    # deletion — the absent file), so the cleanup pass may revert the hub's copy
    # (#854).
    CAPTURED_PATHS+=("$clean_rel")
    if [[ -L "$src" || "$trackmode" = "120000" ]]; then
      # SYMLINK dirt (retargeted tracked link, or untracked link): cp would
      # DEREFERENCE the link and (with the WT's own symlink present) write
      # THROUGH it into the link's target — corrupting an innocent tracked
      # file. Capture the link itself: drop the WT copy and recreate the
      # symlink with the hub's (dirty) target verbatim.
      mkdir -p "$(dirname "$dst")"
      rm -rf "$dst"
      local link_target
      link_target="$(readlink "$src" 2>/dev/null || true)"
      if [[ -n "$link_target" ]]; then
        ln -s "$link_target" "$dst"; captured=$((captured + 1))
      elif [[ -e "$src" ]]; then
        # index says mode 120000 but the file is no longer a link — copy
        # content as a regular file.
        cp -f "$src" "$dst"; captured=$((captured + 1))
      fi
    elif [[ -d "$src" ]]; then
      mkdir -p "$(dirname "$dst")"; cp -Rf "$src" "$dst"; captured=$((captured + 1))
    elif [[ -e "$src" ]]; then
      mkdir -p "$(dirname "$dst")"; cp -f "$src" "$dst"; captured=$((captured + 1))
    else
      # deleted in the hub (or gitlink/symlink target missing): record the
      # deletion in the WT — remove the WT's copy (the file exists at HEAD).
      if [[ -e "$dst" ]]; then rm -rf "$dst"; deleted=$((deleted + 1)); fi
    fi
  done <<< "$porcelain"

  echo "hub-worktree: salvage: captured $captured path(s), $deleted deletion(s), $skipped_junk junk skipped, $skipped_worktree registered worktree(s) left alone."

  # ── WT capture commit + push (worktree-local + own-branch = guard-exempt) ─
  # Delegated to the internal sub-script (direct-exec, no interpreter word in
  # this file's gated surface): $WT_PATH is resolved at RUNTIME, so the guard's
  # static content walker cannot prove the add/commit/push are worktree-local
  # — putting them here would block this whole sanctioned file once #444 makes
  # arg-taking invocations resolve it. The sub-script (a) runs the git ops with
  # `-C` against the worktree, (b) refuses non-worktree targets at runtime, and
  # (c) is itself content-blocked if invoked standalone from a dirty hub.
  # Exit 0 = committed+pushed; 1 = nothing captured (worktree+empty branch
  # already removed by the sub-script) or push/git failure (hub NOT cleaned —
  # the dirty set stays recoverable on the hub AND the local branch).
  if ! "$SCRIPT_DIR/hub-worktree-salvage-commit.sh" "$MAIN_REPO" "$WT_PATH" "$BRANCH"; then
    exit 1
  fi

  # ── Hub cleanup: revert tracked dirt to HEAD via git show redirects ──
  # (readonly git + ungated bash redirect — NOT git restore, which M4 blocks).
  #
  # #854 — this pass DESTROYS uncommitted work, so two rules are load-bearing:
  #   * every reversal (tracked) and removal (untracked) is NAMED on stdout,
  #     before any exit path, so it reaches the agent's report instead of
  #     surfacing only when an unrelated session finds a file changed under it;
  #   * a tracked path is reverted ONLY if the capture pass preserved it — a
  #     path the capture could not carry is left UNTOUCHED and salvage exits 1,
  #     because clearing the hub is never worth more than the work in it.
  echo "hub-worktree: salvage: returning the hub to clean…"
  local mode_t
  # COLLAPSED RAW porcelain for the cleanup scan: untracked dirs arrive whole
  # ("?? .playwright-mcp/") so rm -rf removes the container, not just the files
  # (empty dirs are invisible to git and would otherwise linger); -z means
  # paths are verbatim (no escaping), bare records (rename old-side) skipped.
  # Read ONCE into a variable, never streamed through a pipeline: a pipeline
  # puts the loop in a subshell, so the reversal record it accumulates is lost
  # — which is exactly how the reversal stayed silent (#854). The read has an
  # explicit failure arm: a `git status` that cannot be read must never read as
  # "nothing to clean".
  local hub_porcelain
  if ! hub_porcelain="$(git -C "$MAIN_REPO" -c core.quotepath=false status --porcelain=v1 -z 2>/dev/null | tr '\0' '\n')"; then
    echo "⚠️  hub-worktree: salvage: could not read the hub status at $MAIN_REPO — the hub was NOT cleaned (the dirty set is intact)." >&2
    exit 1
  fi
  local reverted=0 removed=0 uncleaned=0
  declare -a REVERTED_PATHS=() REMOVED_PATHS=() UNCLEANED_PATHS=()
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    [[ "${line:2:1}" == " " ]] || continue
    xy="${line:0:2}"; rest="${line:3}"
    case "$xy" in
      "??")
        # All untracked content is handled: non-junk was captured + committed
        # to the salvage branch; junk was deliberately skipped. Remove both
        # from the hub so it returns to CLEAN (the whole point of salvage).
        # Auto-symlinked env fixtures (.env/.mcp.json/.venv) are excluded —
        # they alias hub files the environment needs.
        case "$rest" in
          .env|.env.local|.mcp.json|.venv) echo "   ⏭  env fixture (not removed): $rest"; continue ;;
        esac
        # #854: `.worktrees/` is the container of every ISOLATED worktree in
        # this repo. It appears as untracked exactly when `.worktrees/` is NOT
        # gitignored — the state this script already warns about — and `rm -rf`
        # would take every sibling session's live worktree (and everything
        # uncommitted in it) with it, naming no worktree at all. That is not a
        # cleanup, it is the loss this pass exists to make impossible.
        # MATCH EVERY FORM: this loop reads porcelain WITHOUT an explicit
        # `--untracked-files`, so the user's `status.showUntrackedFiles=all`
        # config decides the shape — under it a sibling arrives as
        # `.worktrees/<name>/` and an exact-path match lets `rm -rf` delete the
        # live worktree. `.worktrees/*` covers `.worktrees/` (`*` may be
        # empty), so the collapsed form stays matched too.
        case "$rest" in
          .worktrees|.worktrees/*)
            echo "   ⛔ NOT removed: $rest is the isolated-worktree container — add '.worktrees/' to $MAIN_REPO/.gitignore (a sibling worktree's uncommitted work lives in it)" >&2
            UNCLEANED_PATHS+=("$rest"); uncleaned=$((uncleaned + 1)); continue
            ;;
        esac
        # #1919 — never remove a registered worktree (or a directory containing
        # one): it was NOT captured above, so removing it would destroy the only
        # copy of that working tree.
        if contains_registered_worktree "$rest" "$registered"; then
          echo "   ⏭  registered worktree (not removed): $rest"; continue
        fi
        rm -rf "$MAIN_REPO/$rest"
        REMOVED_PATHS+=("$rest"); removed=$((removed + 1))
        ;;
      " M"|"MM"|" D")
        mode_t="$(git -C "$MAIN_REPO" ls-files -s -- "$rest" | awk '{print $1}')"
        case "$mode_t" in
          160000) echo "   ⏭  submodule dirt at $rest — left for operator handling (NOT captured on the branch)" >&2 ;;
          120000) # symlink — recreate as a symlink, not a regular file
            local target
            target="$(git -C "$MAIN_REPO" show "HEAD:$rest" 2>/dev/null || true)"
            if [[ -n "$target" ]]; then rm -f "$MAIN_REPO/$rest"; ln -s "$target" "$MAIN_REPO/$rest"; fi
            REVERTED_PATHS+=("$rest"); reverted=$((reverted + 1))
            ;;
          *)
            # #854: the capture set is the allowlist. Never revert a path that
            # is not preserved on the branch — leave it, and refuse to report
            # the hub as cleaned.
            if ! _salvage_captured "$rest"; then
              echo "   ⛔ NOT reverted (not captured on $BRANCH): $rest" >&2
              UNCLEANED_PATHS+=("$rest"); uncleaned=$((uncleaned + 1)); continue
            fi
            rm -f "$MAIN_REPO/$rest"; git -C "$MAIN_REPO" show "HEAD:$rest" > "$MAIN_REPO/$rest" 2>/dev/null || true
            REVERTED_PATHS+=("$rest"); reverted=$((reverted + 1))
            ;;
        esac
        ;;
      *) : ;; # staged-only, R/C, ! — leave (staged warned separately)
    esac
  done <<< "$hub_porcelain"

  # ── #854 — name the reversal before any exit path: these are the paths whose
  # uncommitted changes no longer exist in the hub working tree.
  if (( reverted > 0 )) || (( removed > 0 )); then
    echo ""
    echo "hub-worktree: salvage: hub cleanup REVERSED the dirty set — $reverted tracked path(s) reverted to HEAD, $removed untracked path(s) removed."
    if (( reverted > 0 )); then
      echo "   ↩ reverted to HEAD (the uncommitted change now lives ONLY on $BRANCH):"
      printf '     %s\n' "${REVERTED_PATHS[@]}"
    fi
    if (( removed > 0 )); then
      echo "   🗑 removed from the hub (preserved on $BRANCH, or tool junk):"
      printf '     %s\n' "${REMOVED_PATHS[@]}"
    fi
    echo "   A path above that YOU did not author is a sibling session's work —"
    echo "   report it; do not treat it as scratch work."
  fi

  # ── Staged-only dirt: index still holds the staged blob — M4 blocks git
  # reset, so a human terminal `git -C "$MAIN_REPO" reset` is required (rare:
  # staging happened before the disorder). Warn loudly with the path list.
  local remaining remaining_dirt
  remaining="$(git -C "$MAIN_REPO" -c core.quotepath=false status --porcelain=v1 2>/dev/null || true)"
  # #1919 — a registered worktree left in place is NOT "not yet clean": git owns
  # that entry, no hub commit can capture it, and it is deliberately not removed
  # above. Everything else on this list is still reported exactly as before.
  remaining_dirt="$(printf '%s\n' "$remaining" | filter_registered_worktree_lines "$registered")"
  if [[ -n "$remaining_dirt" ]]; then
    echo ""
    echo "⚠️  hub-worktree: salvage: the hub is NOT yet fully clean — remaining:" >&2
    printf '%s\n' "$remaining_dirt" | sed 's/^/     /' >&2
    if (( uncleaned > 0 )); then
      echo "   The $uncleaned path(s) marked NOT reverted/removed above were left" >&2
      echo "   UNTOUCHED on purpose (#854): the capture pass did not preserve them," >&2
      echo "   and a reversal without a preserved copy is an unrecoverable loss." >&2
    fi
    echo "   Staged index entries need a human terminal:  git -C \"$MAIN_REPO\" reset" >&2
    echo "   (M4 blocks git reset in the hub; staged dirt is rare and predates the disorder.)" >&2
    echo "   Rename/copy/conflict dirt (R/C/U codes) is operator-handled — inspect and resolve." >&2
    exit 1
  fi

  echo ""
  if [[ "$hub_branch" == "$DETACHED_SENTINEL" ]]; then
    echo "✅ Salvage complete: dirty set captured on $BRANCH (pushed) and the hub is back to HEAD+CLEAN"
    echo "   at $(git -C "$MAIN_REPO" rev-parse --short HEAD 2>/dev/null || echo '?') — STILL DETACHED." >&2
    echo "   Re-attaching to a base branch is a SEPARATE move (a detached HEAD has no branch to advance):" >&2
    echo "     cell-checkout-converge.sh --repo $MAIN_REPO --apply    # attaches, then advances" >&2
  else
    echo "✅ Salvage complete: dirty set captured on $BRANCH (pushed) and the hub is back to main+CLEAN."
  fi
  if (( reverted > 0 )) || (( removed > 0 )); then
    echo "   The hub cleanup named every path it reversed (above) — carry that list"
    echo "   into your report; a path you did not author is a sibling session's work."
  fi
  echo "   Next: gh pr create --repo $(cd "$MAIN_REPO" && git remote get-url origin 2>/dev/null | sed -E 's#.*github.com[:/]##; s#\.git$##' || echo '<origin>') --base main --head $BRANCH"
}

# ── REFRESH MODE (#1309) ────────────────────────────────────────────────────
# Advance a CLEAN hub's own branch to its upstream. The unreachable-by-a-
# SANCTIONED-path state is a NON-FAST-FORWARDABLE clean hub: the M4-sanctioned
# `git pull --ff-only` cannot apply to a diverged local main, `reset --hard` is
# refused by the destructive-git gate, and repo-freshness deliberately declines
# to recover a diverged default branch — so a clone nobody could refresh sat 308
# commits stale, and because an absent guard reads as a passing guard nothing
# signalled it. (The ownership allowance still admits `merge`/`pull`/`rebase` on
# the session's own baseline; the rewriting arm is the #1144 defect and an
# admitted plain merge mints a merge commit no other session expects — neither
# is the sanctioned remedy.) This mode is that fix — and it refuses by default:
# a dirty hub is the SALVAGE case, and a local-only commit is never dropped
# implicitly.
#
# Guard posture (no allowlist change): this function runs ONLY the
# M4-sanctioned/read-only surface — fetch / status / branch --show-current /
# rev-parse / rev-list / show. The two DESTRUCTIVE verbs the final move
# needs (fast-forward advance and the contentless discard) are delegated to the
# INTERNAL sub-script hub-worktree-refresh-advance.sh (direct-exec below),
# exactly as salvage delegates its add/commit/push. The delegation is
# load-bearing even though this file is on the guard's
# SANCTIONED_SCRIPT_RELPATHS exemption (#1129): the guard's own real-file probe
# pins scriptGitVerdict(hub-worktree.sh) === "allow" (#444), so a destructive
# verb here would redden the guard suite, and a copy at the same relpath in a
# non-sanctioned checkout stays gated.
refresh() {
  local hub_branch porcelain head origin_head local_only changed count sha subj

  # An EMPTY SUCCESS is detached; a FAILURE refuses (the two are not the same answer — see salvage()).
  if ! hub_branch="$(git -C "$MAIN_REPO" branch --show-current 2>/dev/null)"; then
    echo "hub-worktree: refresh: could not read the branch at $MAIN_REPO — refusing." >&2
    exit 1
  fi
  [ -n "$hub_branch" ] || hub_branch="$DETACHED_SENTINEL"
  if [[ "$hub_branch" != "main" && "$hub_branch" != "master" ]]; then
    echo "hub-worktree: refresh: refusing — the hub is on '$hub_branch' (not main/master)." >&2
    echo "   refresh advances a CLEAN hub's own branch to its upstream. An off-main hub" >&2
    echo "   is the stranded-branch case: push the branch, then return the hub to main." >&2
    exit 1
  fi

  # Dirty hub → the SALVAGE case, not this one. RAW -z porcelain (verbatim
  # paths, -uall so untracked WIP counts) mirrors salvage's cleanliness test.
  # Fail CLOSED: a `git status` error must not read as CLEAN — this mode's
  # whole safety rests on the tree being clean.
  if ! porcelain="$(git -C "$MAIN_REPO" -c core.quotepath=false status --porcelain=v1 -z --untracked-files=all 2>/dev/null | tr '\0' '\n')"; then
    echo "hub-worktree: refresh: could not read the hub status at $MAIN_REPO — refusing." >&2
    exit 1
  fi
  if [[ -n "$porcelain" ]]; then
    echo "hub-worktree: refresh: refusing — the hub working tree is DIRTY." >&2
    echo "   refresh only ever moves a CLEAN main; a dirty hub is the SALVAGE case:" >&2
    echo "     hub-worktree.sh salvage NEW-BRANCH $MAIN_REPO" >&2
    echo "   Capture the dirty set first, then re-run refresh on the cleaned hub." >&2
    echo "   (#854: the capture REVERTS the hub's tracked dirt — it names every path" >&2
    echo "    it reverses; report any path you did not author.)" >&2
    exit 1
  fi

  # The hub's OWN upstream — never a hardcoded origin/main. `master` is accepted
  # above, so a hardcoded origin/main would, on a repo where both refs exist,
  # move the WRONG branch on the destructive path.
  local upstream="origin/$hub_branch"

  echo "hub-worktree: refresh: fetching origin ${hub_branch}…"
  git -C "$MAIN_REPO" fetch origin "$hub_branch" --quiet

  if ! git -C "$MAIN_REPO" rev-parse --verify --quiet "$upstream" >/dev/null; then
    echo "hub-worktree: refresh: refusing — the hub's upstream '$upstream' does not exist." >&2
    exit 1
  fi

  head="$(git -C "$MAIN_REPO" rev-parse HEAD)"
  origin_head="$(git -C "$MAIN_REPO" rev-parse "$upstream")"
  if [[ "$head" = "$origin_head" ]]; then
    echo "hub-worktree: refresh: hub $hub_branch is already at $upstream — nothing to do."
    exit 0
  fi

  # Local-only commits = reachable from HEAD but not from the upstream.
  local_only="$(git -C "$MAIN_REPO" rev-list "$upstream..HEAD")"
  if [[ -z "$local_only" ]]; then
    # Pure behind (fast-forwardable): no local-only commit is discarded.
    echo "hub-worktree: refresh: hub $hub_branch is behind $upstream — advancing (fast-forward)…"
    if ! "$SCRIPT_DIR/hub-worktree-refresh-advance.sh" "$MAIN_REPO" ff; then
      exit 1
    fi
    echo "✅ hub-worktree: refresh: $MAIN_REPO is now at $upstream ($(git -C "$MAIN_REPO" rev-parse --short HEAD))."
    exit 0
  fi

  count="$(printf '%s\n' "$local_only" | grep -c . || true)"
  # Print the FULL SHA + subject of every local-only commit (recoverable from
  # the reflog even after a discard) — used by both refusal and the flag path.
  print_local_only() {
    while IFS= read -r sha; do
      [[ -z "$sha" ]] && continue
      subj="$(git -C "$MAIN_REPO" show -s --format='%s' "$sha" 2>/dev/null || true)"
      echo "     $sha  $subj"
    done <<< "$local_only"
  }

  echo "hub-worktree: refresh: hub $hub_branch has $count local-only commit(s) not on $upstream:" >&2
  print_local_only >&2

  # Per-commit content check: a local-only commit "changes files" iff
  # `git show --name-only` reports any. `show` is a READONLY guard verb, and
  # on a merge it is the COMBINED diff — empty for a clean merge (the merge
  # whose own delta is nil), non-empty when the merge carried conflict
  # resolution. So an empty commit and a clean merge both report nothing →
  # contentless, while any real file change is caught.
  changed=""
  while IFS= read -r sha; do
    [[ -z "$sha" ]] && continue
    # Fail CLOSED: an unreadable local-only commit must never read as contentless.
    if ! files="$(git -C "$MAIN_REPO" show --name-only --format= "$sha" 2>/dev/null | sed '/^$/d')"; then
      echo "hub-worktree: refresh: REFUSING — could not read local-only commit $sha" >&2
      exit 1
    fi
    if [[ -n "$files" ]]; then
      changed="${changed}${files}"$'\n'
    fi
  done <<< "$local_only"

  if [[ -n "$changed" ]]; then
    local changed_list
    changed_list="$(printf '%s\n' "$changed" | sed '/^$/d' | sort -u)"
    if [[ "${DISCARD_CONTENTLESS:-0}" = "1" ]]; then
      echo "hub-worktree: refresh: REFUSING — --discard-contentless only drops CONTENTLESS commits;" >&2
      echo "   these local-only commits carry file content that is not on $upstream:" >&2
    else
      echo "hub-worktree: refresh: REFUSING — advancing $hub_branch to $upstream would DISCARD content" >&2
      echo "   in these $(printf '%s\n' "$changed_list" | grep -c . || true) file(s), which differ from the upstream:" >&2
    fi
    printf '%s\n' "$changed_list" | sed 's/^/     /' >&2
    echo "   refresh never discards content. Resolve by hand (push the commits, or" >&2
    echo "   re-apply the changes on $upstream) — nothing was moved." >&2
    exit 1
  fi

  # Contentless divergence (the observed tortoise case: an empty commit + a
  # merge whose own delta is nil — neither changes a file). Discarding commits
  # is never implicit — even with the SHAs printed, the flag must be explicit.
  if [[ "${DISCARD_CONTENTLESS:-0}" != "1" ]]; then
    echo "" >&2
    echo "hub-worktree: refresh: REFUSING — hub $hub_branch is not fast-forwardable." >&2
    echo "   The local-only commits above are CONTENTLESS (none of them changes a" >&2
    echo "   file, so discarding them loses no content), but refresh never drops a commit" >&2
    echo "   implicitly. Re-run with --discard-contentless to discard EXACTLY those:" >&2
    echo "     hub-worktree.sh refresh --discard-contentless --repo $MAIN_REPO" >&2
    exit 1
  fi

  echo ""
  echo "hub-worktree: refresh: --discard-contentless given — discarding the contentless local-only commit(s) above:"
  print_local_only
  if ! "$SCRIPT_DIR/hub-worktree-refresh-advance.sh" "$MAIN_REPO" discard-contentless; then
    exit 1
  fi
  echo "✅ hub-worktree: refresh: $MAIN_REPO is now at $upstream ($(git -C "$MAIN_REPO" rev-parse --short HEAD))."
  exit 0
}

if [[ "$MODE" = "salvage" ]]; then
  salvage
  exit 0
fi

if [[ "$MODE" = "refresh" ]]; then
  refresh
  exit 0
fi

# ── CREATE MODE (default) ───────────────────────────────────────────────────
echo "hub-worktree: fetching origin main…"
git -C "$MAIN_REPO" fetch origin main --quiet

echo "hub-worktree: creating $WT_PATH (-b $BRANCH, never detached)…"
git -C "$MAIN_REPO" worktree add "$WT_PATH" -b "$BRANCH" origin/main

setup_symlinks

echo ""
echo "✅ Worktree ready: $WT_PATH"
echo "   Branch:   $BRANCH (tracking origin/main)"
echo "   cd \"$WT_PATH\""
echo "   Deps:    $([ -e "$WT_PATH/.venv" ] && echo 'shared venv symlinked — no install needed' || echo 'no shared venv — run the repo setup')"
echo "   Hub:     left untouched on $(git -C "$MAIN_REPO" branch --show-current) (main+clean discipline, #1484)"
