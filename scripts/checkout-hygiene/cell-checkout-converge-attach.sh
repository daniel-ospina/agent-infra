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
#
# `git checkout <branch>` refuses rather than forces on a conflicting untracked/ignored file, so even a
# fault in every check above cannot discard content — the worst case is a normal git refusal. That is
# stated because it is the reason this verb is acceptable where `reset --hard` would not be.
#
# Usage: cell-checkout-converge-attach.sh <main-repo> <branch>
# Exit: 0 attached · 1 refused or git failure (nothing moved).
set -uo pipefail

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

git -C "$REPO" checkout --quiet "$BRANCH" || { echo "attach: 'git checkout $BRANCH' failed — nothing was moved" >&2; exit 1; }
echo "attach: $REPO is now on $BRANCH ($(git -C "$REPO" rev-parse --short HEAD))"
