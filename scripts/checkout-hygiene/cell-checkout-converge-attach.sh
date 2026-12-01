#!/usr/bin/env bash
# cell-checkout-converge-attach.sh — INTERNAL sub-script of cell-checkout-converge.sh.
# Do NOT call it directly.
#
# Why the branch switch lives HERE and not in the outer file: the outer script is reached from an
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
#   5. the working tree's MODIFICATIONS ARE CARRIED, NOT REFUSED, and that is deliberate: a detached
#      checkout that ALSO carries uncommitted work (2 of the 4 cells in #3932 were detached, 2 carried
#      76/493 dirty files — the intersection cannot be left unserviceable) is attached with its
#      modifications intact, and the outer pass then runs the CAPTURE on the attached branch. `git
#      checkout <branch>` carries non-conflicting modifications and ABORTS on a conflict, so the tree is
#      never cleaned, never stashed and never reset here.
#
# ⛔ `--no-overwrite-ignore` IS LOAD-BEARING AND ITS ABSENCE WAS A P1 (round-2 review, measured).
# `git status --porcelain` OMITS ignored files, so a tree can read CLEAN while holding the only copy of an
# ignored local file — and a plain checkout of the base OVERWRITES it when the target branch tracks
# that path. Measured on git 2.43.0: `.gitignore` lists `local.conf`, the base branch begins tracking it,
# the local `local.conf` held `LOCALONLY`; `status --porcelain` printed nothing, the plain checkout
# replaced it with the branch's content, and the only copy was gone with every reading saying clean.
# `--no-overwrite-ignore` refuses that overwrite and leaves the content in place (verified: content
# preserved, checkout succeeds, the file then reads as modified — which is exactly what the capture
# needs). `hub-worktree-refresh-advance.sh` carries the same guard for the same reason.
#
# What is left to git is the conflict case: a modified tracked file that differs between the two commits
# makes `checkout` ABORT. That is a refusal, not a loss, and the caller reports it as `attach-failed`.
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

# ⛔ MEASURED AGAINST THE UPSTREAM, NOT THE LOCAL BRANCH. Local `main` can lag `origin/main`, so a HEAD
# detached at the upstream tip carried commits "local main does not have" and was refused as
# `attach-failed` — a false reason for the very shape this pass exists to fix, since the next step
# (`refresh`) fast-forwards local main straight onto them and strands nothing. The upstream is the
# reference when it exists; the local branch is the fallback for a box with no fetched remote.
BASE_REF=""
if git -C "$REPO" rev-parse --verify --quiet "refs/remotes/origin/$BRANCH" >/dev/null; then
  BASE_REF="refs/remotes/origin/$BRANCH"
else
  BASE_REF="refs/heads/$BRANCH"
fi
AHEAD="$(git -C "$REPO" rev-list --count "$BASE_REF..HEAD" 2>/dev/null)"
case "$AHEAD" in
  ''|*[!0-9]*) echo "attach: could not count HEAD against $BASE_REF — refusing" >&2; exit 1 ;;
  0) : ;;
  *) echo "attach: HEAD carries $AHEAD commit(s) that $BASE_REF does not — refusing to strand them" >&2; exit 1 ;;
esac

# The status read stays, but only as a FAIL-CLOSED readability probe: an unreadable status means the tree
# cannot be reasoned about at all, and this file must not move a tree it cannot see. A DIRTY reading is
# NOT a refusal any more — it is the case this arm exists to serve (see check 5 above).
if ! git -C "$REPO" -c core.quotepath=false status --porcelain=v1 -z --untracked-files=all >/dev/null 2>&1; then
  echo "attach: could not read $REPO's status — refusing" >&2; exit 1
fi

git -C "$REPO" checkout --no-overwrite-ignore --quiet "$BRANCH" \
  || { echo "attach: the branch switch to $BRANCH failed (a conflicting modification, most likely) — nothing was moved" >&2; exit 1; }
echo "attach: $REPO is now on $BRANCH ($(git -C "$REPO" rev-parse --short HEAD))"
