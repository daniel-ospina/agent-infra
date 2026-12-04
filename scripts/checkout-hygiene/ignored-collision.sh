#!/usr/bin/env bash
# ignored-collision.sh — READ-ONLY: would moving this work tree from HEAD to <target-ref> write over a
# hub-local IGNORED path?
#
# ⛔ WHY THIS IS A SEPARATE FILE. `git checkout` refuses to overwrite an UNTRACKED file and **silently
# overwrites an IGNORED one** — measured: a detached tree with `.gitignore`d `secret.txt` present locally
# and `main` tracking the same path, `git checkout main` → rc 0, no warning, the local content is gone.
# A plain `git merge` does the same (measured: "Merge made by the 'ort' strategy", rc 0, ignored content
# replaced) — only `git merge --no-overwrite-ignore` aborts — and `git reset --hard` overwrites silently
# too. So every move this repo makes on a hub needs the SAME path-aware predicate before it, and the two
# that exist — the attach (`cell-checkout-converge-attach.sh`) and the advance
# (`hub-worktree-refresh-advance.sh`) — must not carry two copies free to drift apart. One copy,
# asked by both. (The advance refused this collision while the attach destroyed the file: the same
# defect, one arm over — agent-infra#4283 review at d0c6ba2d1.)
#
# Read-only by construction: `git diff`, `git ls-tree`, `git ls-files` and `git check-ignore` (which
# consults the index, so a TRACKED path that merely matches an ignore pattern is not mis-flagged).
# Nothing here writes a ref, an index entry or a worktree file.
#
# ⛔ EVERY ONE OF THOSE READS IS FAIL-CLOSED, AND THAT IS NOT DECORATION — it is the property the whole
# file exists for, one level in. A verdict of `0` means the question was ANSWERED. So each read below
# either runs behind a checked pre-opened fd or has its own `||` arm, because the naive forms are
# indistinguishable from a clean answer:
#   · `git check-ignore -z --stdin < "$HIT_LIST"` with an UNOPENABLE list is the shell's status 1, which
#     is also check-ignore's own "no path is ignored" — measured: rc 1 for a missing list, rc 1 for an
#     empty one. Guarding only `RC -gt 1` therefore read a vanished list as "nothing is ignored".
#   · an unguarded `printf … >> "$HIT_LIST"` shrinks the candidate list silently while the hit count
#     still increments — measured under ENOSPC/`/dev/full`: `write error: No space left on device`, and
#     the script went on to exit 0. (The inline block this was extracted from ran under `set -euo
#     pipefail`, where the same failure aborted; losing `-e` in the extraction re-opened it — found by
#     three reviewers at the next round.)
#   · an unguarded `UP_MODE="$(git ls-tree …)"` turns a failed read into an empty mode, i.e. "the target
#     does not replace this directory with a non-directory", skipping the subtree scan.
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
# The diff list is read back through a CHECKED fd: an unopenable list would otherwise present as an empty
# one — "no changed paths", i.e. no collision — which is the same fail-open as the input redirect below.
if ! exec 7< "$DIFF_LIST"; then
  echo "ignored-collision: could not reopen the changed-path list at $DIFF_LIST" >&2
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
  # Guarded: a failure here would silently SHRINK the candidate list while the count still rose, and a
  # short list is indistinguishable from "fewer collisions" at the other end.
  if ! printf '%s\0' "$HIT" >> "$HIT_LIST"; then
    echo "ignored-collision: could not record the candidate path '$HIT'" >&2
    exit 1
  fi
  HITS=$((HITS + 1))
  # A directory at the changed path that the target replaces with a non-directory: the ignored entries
  # inside it die with it, and no changed path names them — so record those entries themselves (not the
  # directory, which is tracked and not itself ignored).
  if [ "$HIT" = "$P" ] && [ -d "$REPO/$P" ]; then
    # Guarded: a failed read must not become an empty mode, which reads as "not replaced by a
    # non-directory" and skips the subtree scan entirely.
    if ! UP_MODE="$(git -C "$REPO" ls-tree "$TARGET" -- "$P" 2>/dev/null | sed -n '1s/ .*//p')"; then
      echo "ignored-collision: could not read $TARGET's mode for '$P'" >&2
      exit 1
    fi
    if [ -n "$UP_MODE" ] && [ "$UP_MODE" != "040000" ]; then
      if ! git -C "$REPO" ls-files -z --others --ignored --exclude-standard -- "$P" >&9; then
        echo "ignored-collision: could not list the ignored files under '$P'" >&2
        exit 1
      fi
    fi
  fi
done <&7
exec 7<&-
if [ "$HITS" -gt 0 ]; then
  # The input is a CHECKED pre-opened fd: `git … < "$HIT_LIST"` with an unopenable list is rc 1, which is
  # ALSO check-ignore's "no path is ignored" — so the naive form turns a vanished list into a clean answer.
  if ! exec 8< "$HIT_LIST"; then
    echo "ignored-collision: could not open the candidate list at $HIT_LIST" >&2
    exit 1
  fi
  # One batched `check-ignore --stdin` (a stale hub's diff is thousands of paths; one process per path
  # would be thousands of subprocesses).
  RC=0
  git -C "$REPO" check-ignore -z --stdin <&8 >&9 || RC=$?
  exec 8<&-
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
