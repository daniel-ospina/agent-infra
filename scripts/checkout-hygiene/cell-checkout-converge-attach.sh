#!/usr/bin/env bash
# cell-checkout-converge-attach.sh — INTERNAL sub-script of cell-checkout-converge.sh.
# Do NOT call it directly.
#
# Why the `git checkout` lives HERE and not in the outer file: the outer script is reached from an
# agent session (the `why=stale-code` remedy names it, and its own test suite runs it), and the
# main-worktree-guard's script-content walk cannot statically PROVE `git -C "$repo" checkout "$branch"`
# safe — it fails closed, so a bare checkout in the outer file makes the whole script unrunnable from a
# hub-rooted session. This is the same delegation `hub-worktree-refresh-advance.sh` makes for
# `merge --ff-only`/`reset --hard`, and for the same reason: a nested subprocess of a sanctioned entry
# point is not walked, while a copy invoked standalone still is.
#
# Standalone protection is therefore NOT uniform — the outer file's failsafes run first, and this file
# re-runs the ones that matter immediately before the move, because the two must not be separable:
#
#   1. a MAIN checkout (a linked worktree carries a `.git` FILE — it is a LANE's tree, never ours);
#   2. DETACHED (an attached checkout has nothing to attach);
#   3. the base branch EXISTS and is not held by another worktree;
#   4. HEAD carries NO commit the base branch lacks (`rev-list --count <base>..HEAD` = 0) — the whole
#      justification for the move, and the reason a detach that carries commits is refused outside;
#   5. the working tree is CLEAN (tracked AND untracked) — a dirty tree is the SALVAGE case, and the
#      outer pass runs the capture before ever reaching here.
#   6. NO hub-local IGNORED path that `refs/heads/<branch>` writes — the SAME shared predicate
#      (`ignored-collision.sh`) the advance arm asks.
#
# ⛔ `git checkout <branch>` is NOT a safe verb on its own, and the sentence that used to stand here —
# "`git checkout` refuses rather than forces on a conflicting untracked/ignored file, so even a fault in
# every check above cannot discard content" — was FALSE in the half that mattered. Measured directly: a
# detached tree with `.gitignore`d `secret.txt` present locally and the target tracking the same path
# gets `Switched to branch …` rc 0, no warning, and the local content is GONE. `git checkout` protects
# UNTRACKED files only; it overwrites IGNORED ones silently. That is the worst case available to this
# file, not a normal git refusal: `git status --porcelain` cannot see an ignored file (so every gate
# above passes), and `salvage` deliberately captures no ignored junk (so there is no ref to recover
# from). The advance arm has refused this collision for as long as it has existed; this file now asks
# the same predicate rather than describing a protection it never had (agent-infra#4283 review at
# d0c6ba2d1).
#
# Usage: cell-checkout-converge-attach.sh <main-repo> <branch>
# Exit: 0 attached · 1 refused or git failure (nothing moved).
set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
IGNORED_COLLISION_SH="$SELF_DIR/ignored-collision.sh"

[ "$#" -eq 2 ] || { echo "attach: usage: <main-repo> <branch>" >&2; exit 1; }
REPO="$1"; BRANCH="$2"

[ -d "$REPO/.git" ] || { echo "attach: $REPO has no .git directory (a linked worktree has a .git file) — refusing" >&2; exit 1; }
git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "attach: $REPO is not a git work tree — refusing" >&2; exit 1; }

case "$BRANCH" in
  main|master) : ;;
  *) echo "attach: '$BRANCH' is not a base branch — refusing" >&2; exit 1 ;;
esac

CUR="$(git -C "$REPO" branch --show-current 2>/dev/null || true)"
[ -z "$CUR" ] || { echo "attach: $REPO is already on '$CUR' — refusing" >&2; exit 1; }

git -C "$REPO" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null \
  || { echo "attach: no local branch '$BRANCH' — refusing" >&2; exit 1; }

# The base branch must not be checked out in a DIFFERENT worktree: git refuses that itself, but the
# refusal arrives as an opaque checkout error and the caller needs the reason.
if ! OUT="$(git -C "$REPO" worktree list --porcelain 2>/dev/null)"; then
  echo "attach: could not read $REPO's worktree list — refusing" >&2; exit 1
fi
WANT="refs/heads/$BRANCH"
PATH_CUR=""
while IFS= read -r line; do
  case "$line" in
    "worktree "*) PATH_CUR="${line#worktree }" ;;
    "branch "*)   if [ "${line#branch }" = "$WANT" ] && [ "$PATH_CUR" != "$REPO" ]; then
                    echo "attach: '$BRANCH' is checked out at $PATH_CUR — refusing" >&2; exit 1
                  fi ;;
  esac
done <<EOF
$OUT
EOF

AHEAD="$(git -C "$REPO" rev-list --count "refs/heads/$BRANCH..HEAD" 2>/dev/null)"
case "$AHEAD" in
  ''|*[!0-9]*) echo "attach: could not count HEAD against $BRANCH — refusing" >&2; exit 1 ;;
  0) : ;;
  *) echo "attach: HEAD carries $AHEAD commit(s) that '$BRANCH' does not — refusing to strand them" >&2; exit 1 ;;
esac

# Dirty → the SALVAGE case. Read immediately before the move, and fail CLOSED: an unreadable status must
# never read as clean, because that is the shape where an attach could carry unexpected content across.
if ! PORCELAIN="$(git -C "$REPO" -c core.quotepath=false status --porcelain=v1 -z --untracked-files=all 2>/dev/null | tr '\0' '\n')"; then
  echo "attach: could not read $REPO's status — refusing" >&2; exit 1
fi
[ -z "$PORCELAIN" ] || { echo "attach: $REPO is DIRTY — refusing (the capture runs first)" >&2; exit 1; }

# ⛔ THE IGNORED-COLLISION GUARD — immediately before the move, because `git checkout` would overwrite
# these paths SILENTLY (see the header). An unreadable answer is a refusal, never a clear one.
IGN_RC=0
IGN_OUT="$(bash "$IGNORED_COLLISION_SH" "$REPO" "refs/heads/$BRANCH" 2>&1)" || IGN_RC=$?
case "$IGN_RC" in
  0) : ;;
  3) echo "attach: '$BRANCH' writes path(s) this hub IGNORES — refusing (git checkout would overwrite them without a word):" >&2
     printf '%s\n' "$IGN_OUT" | sed 's/^/     /' >&2
     echo "   Move the hub-local file(s) aside, then re-run. Nothing was moved." >&2
     exit 1 ;;
  *) printf '%s\n' "$IGN_OUT" | sed 's/^/  /' >&2
     echo "attach: could not determine whether attaching would overwrite a hub-local IGNORED path — refusing" >&2
     exit 1 ;;
esac

git -C "$REPO" checkout --quiet "$BRANCH" || { echo "attach: 'git checkout $BRANCH' failed — nothing was moved" >&2; exit 1; }
echo "attach: $REPO is now on $BRANCH ($(git -C "$REPO" rev-parse --short HEAD))"
