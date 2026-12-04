#!/usr/bin/env bash
# ignored-collision.sh — READ-ONLY: would moving this work tree from HEAD to <target-ref> write over a
# hub-local IGNORED path?
#
# ⛔ WHY THIS IS A SEPARATE FILE. `git checkout` refuses to overwrite an UNTRACKED file and **silently
# overwrites an IGNORED one** — measured: a detached tree with `.gitignore`d `secret.txt` present locally
# and `main` tracking the same path, `git checkout main` → rc 0, no warning, the local content is gone.
# `git reset --hard` overwrites ignored paths silently too, while `git merge` just aborts. So every move
# this repo makes on a hub needs the SAME path-aware predicate before it, and the two that exist —
# the attach (`cell-checkout-converge-attach.sh`) and the advance
# (`hub-worktree-refresh-advance.sh`) — must not carry two copies free to drift apart. One copy,
# asked by both. (The advance refused this collision while the attach destroyed the file: the same
# defect, one arm over — agent-infra#4283 review at d0c6ba2d1.)
#
# Read-only by construction: `git diff`, `git ls-tree`, `git ls-files` and `git check-ignore` (which
# consults the index, so a TRACKED path that merely matches an ignore pattern is not mis-flagged).
# Nothing here writes a ref, an index entry or a worktree file.
#
# The test is path-aware and covers the ways a move can destroy hub-local ignored content:
#   - the diff of HEAD against the target gives the paths the move writes;
#   - for each changed path, the first existing component is the candidate — that path itself (a file, a
#     symlink, or a DIRECTORY the move would replace with a non-directory), or, when the path does not
#     exist, the nearest existing ancestor, which matters when it is a non-directory (it blocks writing
#     the path) or a symlink (git replaces it with a real directory) — a plain directory ancestor does
#     not;
#   - when the candidate at the changed path is a directory and the target replaces it with a
#     non-directory, the ignored entries INSIDE it are destroyed with it and no changed path names them,
#     so that subtree is scanned too.
#
# Usage: ignored-collision.sh <repo> <target-ref>
# Exit:  0 no collision (the question was ANSWERED) · 3 collision, the paths on stdout one per line ·
#        1 could not determine — the caller MUST refuse, because an unreadable answer is not "clear".
set -uo pipefail

[ "$#" -eq 2 ] || { echo "ignored-collision: usage: <repo> <target-ref>" >&2; exit 1; }
REPO="$1"; TARGET="$2"

git -C "$REPO" rev-parse --verify --quiet "$TARGET" >/dev/null 2>&1 \
  || { echo "ignored-collision: '$TARGET' does not resolve in $REPO — cannot determine the paths a move would write" >&2; exit 1; }

DIFF_LIST="$(mktemp "${TMPDIR:-/tmp}/ignored-collision-diff.XXXXXX")" \
  || { echo "ignored-collision: could not create a scratch file" >&2; exit 1; }
HIT_LIST="$(mktemp "${TMPDIR:-/tmp}/ignored-collision-hits.XXXXXX")" \
  || { rm -f "$DIFF_LIST"; echo "ignored-collision: could not create a scratch file" >&2; exit 1; }
COLLIDE_FILE="$(mktemp "${TMPDIR:-/tmp}/ignored-collision-collide.XXXXXX")" \
  || { rm -f "$DIFF_LIST" "$HIT_LIST"; echo "ignored-collision: could not create a scratch file" >&2; exit 1; }
trap 'rm -f "${DIFF_LIST:-}" "${HIT_LIST:-}" "${COLLIDE_FILE:-}"' EXIT

# Write through a pre-opened fd: with a plain `cmd >> file` a redirect-open failure and "nothing
# matched" are both status 1, which would read as a clean result — a fail-open in the very guard. The
# open below is checked instead, so the recorded status is the COMMAND's.
if ! exec 9>> "$COLLIDE_FILE"; then
  echo "ignored-collision: could not open the collision list at $COLLIDE_FILE" >&2
  exit 1
fi
if ! git -C "$REPO" diff --name-only -z HEAD "$TARGET" > "$DIFF_LIST"; then
  echo "ignored-collision: could not diff $REPO's HEAD against $TARGET" >&2
  exit 1
fi
HITS=0
while IFS= read -r -d '' P; do
  [ -z "$P" ] && continue
  HIT=""
  CUR="$P"
  while [ -n "$CUR" ]; do
    if [ -e "$REPO/$CUR" ] || [ -L "$REPO/$CUR" ]; then
      # The changed path itself is always a candidate (it may be a directory the move replaces with a
      # non-directory); an ancestor matters when it is a non-directory (which blocks writing the path)
      # or a SYMLINK, which git replaces with a real directory — a plain directory ancestor does not.
      if [ "$CUR" = "$P" ] || [ ! -d "$REPO/$CUR" ] || [ -L "$REPO/$CUR" ]; then HIT="$CUR"; fi
      break
    fi
    [ "$CUR" = "${CUR%/*}" ] && break
    CUR="${CUR%/*}"
  done
  [ -n "$HIT" ] || continue
  printf '%s\0' "$HIT" >> "$HIT_LIST"
  HITS=$((HITS + 1))
  # A directory at the changed path that the target replaces with a non-directory: the ignored entries
  # inside it die with it, and no changed path names them — so record those entries themselves (not the
  # directory, which is tracked and not itself ignored).
  if [ "$HIT" = "$P" ] && [ -d "$REPO/$P" ]; then
    UP_MODE="$(git -C "$REPO" ls-tree "$TARGET" -- "$P" 2>/dev/null | sed -n '1s/ .*//p')"
    if [ -n "$UP_MODE" ] && [ "$UP_MODE" != "040000" ]; then
      if ! git -C "$REPO" ls-files -z --others --ignored --exclude-standard -- "$P" >&9; then
        echo "ignored-collision: could not list the ignored files under '$P'" >&2
        exit 1
      fi
    fi
  fi
done < "$DIFF_LIST"
if [ "$HITS" -gt 0 ]; then
  # One batched `check-ignore --stdin` (a stale hub's diff is thousands of paths; one process per path
  # would be thousands of subprocesses).
  RC=0
  git -C "$REPO" check-ignore -z --stdin < "$HIT_LIST" >&9 || RC=$?
  if [ "$RC" -gt 1 ]; then
    echo "ignored-collision: could not determine the ignore status of $REPO's local paths" >&2
    exit 1
  fi
fi
exec 9>&-
if [ -s "$COLLIDE_FILE" ]; then
  tr '\0' '\n' < "$COLLIDE_FILE" | sed '/^$/d' | sort -u
  exit 3
fi
exit 0
