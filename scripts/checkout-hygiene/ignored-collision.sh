#!/usr/bin/env bash
# ignored-collision.sh — READ-ONLY: would moving this work tree from HEAD to <target-ref> write over a
# hub-local IGNORED path?
#
# ⛔ WHY THIS IS A SEPARATE FILE. `git checkout` refuses to overwrite an UNTRACKED file and **silently
# overwrites an IGNORED one** — measured: a detached tree with `.gitignore`d `secret.txt` present locally
# and `main` tracking the same path, `git checkout main` → rc 0, no warning, the local content is gone.
# A plain `git merge` does the same (measured: "Merge made by the 'ort' strategy", rc 0, ignored content
# replaced) — and `--no-overwrite-ignore` only aborts on the FAST-FORWARD path; on a non-fast-forward
# merge it does NOT abort (measured, git 2.43.0: the flag plus a real merge commit → rc 0, content
# replaced). `git reset --hard` overwrites silently too. So the predicate — not the flag — is the guard,
# and every move this repo makes on a hub needs the SAME one before it. The two that exist — the attach
# (`cell-checkout-converge-attach.sh`) and the advance (`hub-worktree-refresh-advance.sh`) — must not
# carry two copies free to drift apart. One copy, asked by both. (The advance refused this collision while
# the attach destroyed the file: the same defect, one arm over — agent-infra#4283 review at d0c6ba2d1.)
#
# Read-only by construction: `git diff`, `git ls-tree`, `git ls-files` and `git check-ignore` (which
# consults the index, so a TRACKED path that merely matches an ignore pattern is not mis-flagged).
# Nothing here writes a ref, an index entry or a worktree file.
#
# ⛔ EVERY ONE OF THOSE READS IS FAIL-CLOSED, AND THAT IS NOT DECORATION — it is the property the whole
# file exists for, one level in. A verdict of `0` means the question was ANSWERED. The naive forms are
# indistinguishable from a clean answer:
#   · `git check-ignore -z --stdin < "$HIT_LIST"` with an UNOPENABLE list is the shell's status 1, which
#     is also check-ignore's own "no path is ignored" — measured: rc 1 for a missing list, rc 1 for an
#     empty one. Guarding only `RC -gt 1` therefore read a vanished list as "nothing is ignored".
#   · an unguarded `printf … >> "$HIT_LIST"` shrinks the candidate list silently while the hit count
#     still increments — measured under ENOSPC/`/dev/full`: `write error: No space left on device`, and
#     the script went on to exit 0. (The inline block this was extracted from ran under `set -euo
#     pipefail`, where the same failure aborted; losing `-e` in the extraction re-opened it.)
#   · an unguarded `UP_MODE="$(git ls-tree …)"` turns a failed read into an empty mode, i.e. "the target
#     does not replace this directory with a non-directory", skipping the subtree scan.
#   · ⛔ AND THE VERDICT ITSELF MUST NOT BE TAKEN FROM A SCRATCH FILE'S PATH. The candidates and the
#     scratch output are all `mktemp` files under `$TMPDIR`, which on a CELL is the durable root every
#     lane shares — so a sweep (or any same-uid cleanup) can unlink one mid-run, and the window is the
#     whole run (it scales with the diff: measured seconds, not milliseconds, on a large one). Measured
#     against an earlier cut that re-opened
#     the files by path per candidate and decided with `[ -s "$COLLIDE_FILE" ]`: unlinking either file
#     made a real collision read as `rc 0`, "no collision". So today: the append side is ONE checked fd
#     (`exec 6>>`), the read-back is a checked open (`exec 8<`) that REFUSES if the path no longer
#     resolves, and the verdict is a shell FLAG set where a collision is found — never a stat of a path.
#     The candidate walk stays file-fed because a pipe would put the loop in a subshell and lose the flag.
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

# ⛔ THE FD PLAN BELOW USES FIXED NUMBERS (4-8) — SO THE INVARIANT IS "NONE OF THEM IS ALREADY TAKEN".
# Two wrong beliefs got this wrong twice, so both are stated:
#   · bash does NOT put its script-reader fd at `limit-1`. It takes the HIGHEST FREE fd below
#     `min(limit, 256)` (measured: limit 16 → 15 plain; but with fds 9-15 inherited → 8, and with 8-15
#     inherited → 7; limit 64 with 8..63 inherited → 7). An inherited fd block therefore lands the
#     reader exactly on one of the fixed fds AT LIMITS A FLOOR CALLS SAFE: measured `rc 0` over a real
#     collision, end to end through the attach (the hub-local ignored file was overwritten). A `limit`
#     floor cannot express that, which is why it was the wrong check.
#   · `ulimit -n` prints the WORD `unlimited` for an infinite table (bash's spelling of
#     RLIM_INFINITY). That is the MOST headroom available, not an unreadable answer, so it must not be
#     treated as one (it would refuse every move on such a box, forever).
# So: a non-numeric limit means "no ceiling to respect", and the real check is that every fixed fd is
# FREE. `/dev/fd/N` reports this shell's own table, so it sees an inherited fd AND the script reader
# itself (measured: limit 16 with 8-15 held → fd 7 shows OPEN, and 7 is the reader).
LIMIT="$(ulimit -n 2>/dev/null)" || LIMIT=""
case "$LIMIT" in
  ''|*[!0-9]*) : ;;                              # 'unlimited' (or unreadable): no ceiling to respect
  *) [ "$LIMIT" -ge 10 ] || { echo "ignored-collision: fd table too small (ulimit -n=$LIMIT, need >= 10) — cannot determine" >&2; exit 1; } ;;
esac
# ⛔ AND THE PROBE'S OWN NEGATIVES MUST BE EARNED. `[ -e /dev/fd/N ]` is FALSE wherever /dev/fd does not
# resolve (a chroot, /proc unmounted, an empty /dev), so "the fd is free" and "I cannot see the fd table"
# were the same answer — MEASURED with the committed bytes in an empty-/dev mount namespace: every probe
# said free, `exec 7<` then replaced bash's script reader, and the rest of the program was parsed out of
# the DIFF'S PATH BYTES (rc 127 with ordinary names, rc 0 when a changed path is a command name). So an fd
# the protocol never assigns (9) is opened on a path that needs no /dev, and the probe must SEE it.
# The control uses fd 1, which is ALWAYS open and which this protocol never assigns. ⛔ NOT a freshly
# opened fd: at a small limit the fd we opened could itself BE the script reader, and clobbering it is the
# failure being guarded against (measured: a probe on fd 9 at `ulimit -n 10` replaced bash's reader and the
# run answered rc 0).
_fd_probe_ok=0
[ -e "/dev/fd/1" ] && _fd_probe_ok=1
if [ "$_fd_probe_ok" != "1" ]; then
  echo "ignored-collision: the fd table cannot be inspected on this host (/dev/fd does not resolve) — cannot determine" >&2
  exit 1
fi
for _fd in 4 5 6 7 8; do
  if [ -e "/dev/fd/$_fd" ]; then
    echo "ignored-collision: fd $_fd is already in use in this shell, so the scratch fds cannot be reserved safely — cannot determine" >&2
    exit 1
  fi
done

git -C "$REPO" rev-parse --verify --quiet "$TARGET" >/dev/null 2>&1 \
  || { echo "ignored-collision: '$TARGET' does not resolve in $REPO — cannot determine the paths a move would write" >&2; exit 1; }

DIFF_LIST="$(mktemp "${TMPDIR:-/tmp}/ignored-collision-diff.XXXXXX")" \
  || { echo "ignored-collision: could not create a scratch file" >&2; exit 1; }
HIT_LIST="$(mktemp "${TMPDIR:-/tmp}/ignored-collision-hits.XXXXXX")" \
  || { rm -f "$DIFF_LIST"; echo "ignored-collision: could not create a scratch file" >&2; exit 1; }
NAMES_LIST="$(mktemp "${TMPDIR:-/tmp}/ignored-collision-names.XXXXXX")" \
  || { rm -f "$DIFF_LIST" "$HIT_LIST"; echo "ignored-collision: could not create a scratch file" >&2; exit 1; }
trap 'rm -f "${DIFF_LIST:-}" "${HIT_LIST:-}" "${NAMES_LIST:-}"' EXIT

# The changed-path list: written by a checked command, read back through a CHECKED fd. An unopenable
# list would otherwise present as an empty one — "no changed paths", i.e. no collision.
if ! git -C "$REPO" diff --name-only -z HEAD "$TARGET" > "$DIFF_LIST"; then
  echo "ignored-collision: could not diff $REPO's HEAD against $TARGET" >&2
  exit 1
fi
if ! exec 7< "$DIFF_LIST"; then
  echo "ignored-collision: could not reopen the changed-path list at $DIFF_LIST" >&2
  exit 1
fi
# The candidate list is appended through ONE pre-opened fd, so an unlink mid-loop cannot silently start a
# fresh file and drop the candidates already collected (which would shrink the list while HITS rose).
if ! exec 6>> "$HIT_LIST"; then
  echo "ignored-collision: could not open the candidate list at $HIT_LIST" >&2
  exit 1
fi

COLLIDES=""      # newline-separated collision names, as TEXT (a shell variable cannot hold NUL)
FOUND=0          # ⛔ THE VERDICT. Set where a collision is FOUND, never re-derived from a path.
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
  if ! printf '%s\0' "$HIT" >&6; then
    echo "ignored-collision: could not record the candidate path '$HIT'" >&2
    exit 1
  fi
  HITS=$((HITS + 1))
  # A directory at the changed path that the target replaces with a non-directory: the ignored entries
  # inside it die with it, and no changed path names them — so record those entries themselves (not the
  # directory, which is tracked and not itself ignored).
  if [ "$HIT" = "$P" ] && [ -d "$REPO/$P" ]; then
    # A failed read must not become an empty mode, which reads as "not replaced by a non-directory" and
    # skips the subtree scan entirely.
    if ! UP_MODE="$(git -C "$REPO" ls-tree "$TARGET" -- "$P" 2>/dev/null | sed -n '1s/ .*//p')"; then
      echo "ignored-collision: could not read $TARGET's mode for '$P'" >&2
      exit 1
    fi
    if [ -n "$UP_MODE" ] && [ "$UP_MODE" != "040000" ]; then
      if ! SUBTREE="$(git -C "$REPO" ls-files -z --others --ignored --exclude-standard -- "$P" | tr '\0' '\n')"; then
        echo "ignored-collision: could not list the ignored files under '$P'" >&2
        exit 1
      fi
      if [ -n "$SUBTREE" ]; then
        FOUND=1
        COLLIDES="${COLLIDES}${SUBTREE}"$'\n'
      fi
    fi
  fi
done <&7
exec 7<&-

if [ "$HITS" -gt 0 ]; then
  # The input is a CHECKED open: if an unlink has removed the path, this REFUSES rather than reading an
  # absent list as "nothing is ignored" (the rc conflation the naive `< "$HIT_LIST"` form has).
  if ! exec 8< "$HIT_LIST"; then
    echo "ignored-collision: the candidate list at $HIT_LIST no longer resolves — cannot determine" >&2
    exit 1
  fi
  # ⛔ PROVE THE REDIRECT INSTALLS BEFORE TRUSTING ANY STATUS THAT FOLLOWS IT. bash reports a failed
  # `<&8` install as status **1** — which is ALSO check-ignore's own "no path is ignored". Without the
  # probe below the two are the same number, so a failure to install the redirect reads as a CLEAN
  # answer: measured over a fixture with a REAL collision, `ulimit -n 9` → `rc 0` (the only output was
  # bash's `8: Bad file descriptor`), while the same fixture answers `rc 3` at any normal limit. Every
  # caller treats `0` as clear and proceeds to `git checkout` / `git reset --hard`. This is the same
  # conflation the `< "$HIT_LIST"` form had, one level in — the checked `exec 8<` protects the OPEN, not
  # the redirect at execution time.
  if ! ( : <&8 ); then
    echo "ignored-collision: could not install the candidate-list read on fd 8 — cannot determine" >&2
    exit 1
  fi
  # One batched `check-ignore --stdin` (a stale hub's diff is thousands of paths; one process per path
  # would be thousands of subprocesses), with its status taken from the COMMAND ALONE — not from a
  # pipeline, where a failing `tr` would mask it (measured: a `tr` exiting 1 turned a `check-ignore` error
  # AND a real collision into a clean `rc 0`).
  if ! exec 4>> "$NAMES_LIST"; then
    echo "ignored-collision: could not open the ignored-path list at $NAMES_LIST" >&2
    exit 1
  fi
  RC=0
  git -C "$REPO" check-ignore -z --stdin <&8 >&4 || RC=$?
  exec 4>&-
  exec 8<&-
  if [ "$RC" -gt 1 ]; then
    echo "ignored-collision: could not determine the ignore status of $REPO's local paths" >&2
    exit 1
  fi
  # ⛔ THE VERDICT IS `check-ignore`'s OWN CONTRACT — 0 means at least one path IS ignored — and it does
  # NOT depend on the names. The names are read afterwards, only to give the operator the remedy, and a
  # failure to read them is a REFUSAL rather than a silently smaller list.
  if [ "$RC" -eq 0 ]; then
    FOUND=1
    if ! exec 5< "$NAMES_LIST"; then
      echo "ignored-collision: could not reopen the ignored-path list at $NAMES_LIST" >&2
      exit 1
    fi
    NAMES_RC=0
    IGNORED_OUT="$(tr '\0' '\n' <&5)" || NAMES_RC=$?
    exec 5<&-
    if [ "$NAMES_RC" -ne 0 ]; then
      echo "ignored-collision: could not read the ignored-path names — cannot determine" >&2
      exit 1
    fi
    COLLIDES="${COLLIDES}${IGNORED_OUT}"$'\n'
  fi
fi
exec 6>&-

if [ "$FOUND" = "1" ]; then
  # Names are deduped for the operator's remedy. A path containing a newline is split across lines here —
  # cosmetic only: the VERDICT is $FOUND, so such a path cannot make the guard answer "clear".
  # ⛔ AND A FORMATTING FAILURE IS ANNOUNCED. The verdict legitimately stands (a collision WAS found), so
  # this is not a refusal — but `sed`/`sort` failing used to print the caller's "writes path(s) this hub
  # IGNORES — refusing:" with NOTHING after the colon and no explanation (measured), which loses the only
  # remedy the message carries. So the failure is named on stderr and the exit stays 3.
  NAMED_RC=0
  NAMED="$(printf '%s' "$COLLIDES" | sed '/^$/d' | sort -u)" || NAMED_RC=$?
  if [ "$NAMED_RC" -ne 0 ]; then
    echo "ignored-collision: a collision WAS found but the path list could not be formatted (sed/sort failed) — the colliding paths are not listed here" >&2
  else
    printf '%s\n' "$NAMED"
  fi
  exit 3
fi
exit 0
