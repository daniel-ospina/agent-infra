#!/bin/bash
# ============================================================
# state-doc.sh — deliver a SHIPPED instruction surface into $DEST/state/, and prove it (#4319)
# ============================================================
#
# THE DEFECT THIS CLOSES. `~/.pi/agent/state/LANE-BRIEF-PREAMBLE.md` is READ by the harness —
# `scripts/orchestrator-harness/spawn-gate.sh` appends `mandate-preflight.sh`'s block to every dispatch
# brief, and that block names this file — and it was INSTALLED BY NOTHING. No repo file of that name
# existed, `pi-bootstrap/setup.sh` states that its farm never copies into `$DEST/state/`, and
# `pi-bootstrap/cell-install.sh` had no leg for it either. Measured 2026-12-04: 4 of the 5 cmux cells had
# no preamble at all, so a rule added to it reached one box out of five, and `mandate-preflight` reported
# `MISSING` on every dispatch on the other four (agent-infra#4319).
#
# ⛔ N DOCUMENTS, ONE LEG — and it was written general on purpose. The SECOND reader of this same defect is
# `TORTOISE-GRAPH-BRIEF.md` (named by `mandate-preflight.sh`, ordered by tortoise's `AGENTS.md` skill table,
# and the graph's write path per `skills/research/SKILL.md`): no copy of it existed on any box either. It is
# delivered by adding a ROW to `state_doc_srcs_rel` in `pi-bootstrap/setup.sh` — this file needed no change
# for it, which is the property to preserve: a per-document install, verify or backup path is how one leg
# becomes two, and two legs are how a Mac and a cell come to disagree about what "installed" means.
#
# WHAT A "state document" IS, AND WHY IT IS NOT A FARMED SCRIPT. It is an instruction surface that is
# SHIPPED (authored in this repo, identical on every box) but READ from `$DEST/state/`, because that is
# the path the readers resolve — `mandate-preflight.sh` derives it from `$CELL_HOME/.pi/agent/state`.
# It therefore cannot ride the script farm (destination `scripts/`), and it is not runtime state: nothing
# on a box writes it. The one-way direction is the point — the REPO copy is the source of truth, and a
# box-local edit is overwritten on the next install (kept once, loudly, as `.bak-bootstrap`, so
# hand-authored text is never destroyed in silence).
#
# ⛔ "INSTALLED" IS NOT THE VERDICT — THE READ-BACK IS. The installer's exit code says a `cp` returned 0;
# it does not say the bytes are the shipped ones, and the whole class this file exists for is a copy that
# landed somewhere a reader does not look (or did not land at all) while the installer reported success.
# So `state_doc_install` always ends in `state_doc_verify`, and both callers (`pi-bootstrap/setup.sh` on a
# Mac, `pi-bootstrap/cell-install.sh` on a cell) act on ITS verdict. AGENTS.md states the same rule for
# the deployed surface: "the installer's exit is not the verdict".
#
# SOURCEABLE, and tested without either installer:
#   . "$(dirname "$0")/lib/state-doc.sh"
#   state_doc_install "$INFRA_ROOT/templates/LANE-BRIEF-PREAMBLE.md" "$DEST/state/LANE-BRIEF-PREAMBLE.md"
#   state_doc_verify  "$INFRA_ROOT/templates/LANE-BRIEF-PREAMBLE.md" "$DEST/state/LANE-BRIEF-PREAMBLE.md"
#
# ⛔ EVERY VERDICT IS A DIFFERENT FACT WITH A DIFFERENT REMEDY, so none is collapsed into another:
#   0  OK             present and byte-identical to the shipped source          (no action)
#   1  MISSING        nothing at the destination                                (run the installer)
#   2  SOURCE-MISSING the CHECKOUT does not ship it                             (incomplete checkout — do NOT
#                                                                               read this as "the box is
#                                                                               missing it"; re-clone)
#   3  DIFFERS        present, but not the shipped bytes                        (stale or hand-edited copy:
#                                                                               re-run the installer, and
#                                                                               move any local rule into the
#                                                                               REPO copy first)
#   4  IRREGULAR      the path is occupied by something that is not a regular file (a directory, or a
#                     SYMLINK — which does not carry the bytes and dangles when its checkout is reaped,
#                     the #427 reason a real copy is used everywhere else)
#   5  UNREADABLE     present and regular, but its bytes cannot be read       (`chmod`, not `ship`)
#   6  WRITE-FAILED   the write itself failed (mkdir/cp/mv) — a full disk or a permission problem, whose
#                     remedy is to fix `$DEST` and re-run, NEVER "re-run the installer" as if the bytes
#                     were merely absent
# Collapsing DIFFERS into MISSING (or UNREADABLE into MISSING) would send the operator to the wrong
# remedy — the lesson `mandate-preflight.sh` records for its own three collectors.
#
# NO FILE-SCOPE SHELL OPTIONS: this file is SOURCEABLE, and `pi-bootstrap/setup.sh` runs `set -euo
# pipefail` while `cell-install.sh` runs `set -uo pipefail`. A `set -e` sourced into the latter would
# change its failure behaviour, so every function here returns a status and the CALLER decides.

# ── state_doc_trim <row> ────────────────────────────────────────────────────
# Prints <row> with leading and trailing whitespace removed (nothing at all for a whitespace-only row).
# ONE definition of "what a declared row is", called by `pi-bootstrap/setup.sh`'s install loop; the cell's
# reader applies the SAME rule in python (`read_state_doc_set`: `r.strip()`), and this function is where a
# reader can be changed without the other drifting — an indented or wrapped multi-line declaration must mean
# the same thing on a Mac and on a cell, and the failure when it does not is a FALSE BLOCK on one platform
# with a "re-clone agent-infra" remedy that is wrong.
# POSIX-class trims via parameter expansion (bash 3.2 has no `${var##*( )}` without extglob).
state_doc_trim() {
  local row="${1:-}"
  row="${row#"${row%%[![:space:]]*}"}"
  row="${row%"${row##*[![:space:]]}"}"
  printf '%s' "$row"
}

# ── state_doc_verify <src> <dest> ────────────────────────────────────────────
# Prints exactly one line: `<VERDICT> <dest>`. Never writes; safe to call from a `--verify` mode, which
# must not mutate the box it is grading. <src> is the SHIPPED file (in the checkout), <dest> the installed
# copy.
state_doc_verify() {
  local src="${1:-}" dest="${2:-}"
  if [ -z "$src" ] || [ -z "$dest" ]; then
    printf 'SOURCE-MISSING %s\n' "${dest:-<no dest given>}"
    return 2
  fi
  # THE CHECKOUT IS CHECKED FIRST. If the source is absent there is no expected value, so every question
  # about <dest> ("absent?", "stale?") would be answered against nothing — and "the box is missing it" is
  # then a false report about an incomplete checkout.
  if [ ! -f "$src" ]; then
    printf 'SOURCE-MISSING %s\n' "$src"
    return 2
  fi
  # `-L` BEFORE `-e`: a symlink whose target is gone is not `-e`, and reporting that as MISSING would
  # prescribe "ship the file" for a box that already has a link to it.
  if [ -L "$dest" ] || { [ -e "$dest" ] && [ ! -f "$dest" ]; }; then
    printf 'IRREGULAR %s\n' "$dest"
    return 4
  fi
  if [ ! -e "$dest" ]; then
    printf 'MISSING %s\n' "$dest"
    return 1
  fi
  if [ ! -r "$dest" ]; then
    printf 'UNREADABLE %s\n' "$dest"
    return 5
  fi
  if cmp -s "$src" "$dest"; then
    printf 'OK %s\n' "$dest"
    return 0
  fi
  printf 'DIFFERS %s\n' "$dest"
  return 3
}

# ── state_doc_install <src> <dest> ───────────────────────────────────────────
# Installs <src> at <dest> and ENDS IN `state_doc_verify`. Returns the verdict's status (0 only when the
# installed bytes are the shipped bytes), and prints the caller-visible line(s) on stdout: the verdict
# line, plus a NOTE when a differing pre-existing copy was preserved.
#
# ATOMIC, for the #3991 reason. A lane READS this file at dispatch time (`mandate-preflight.sh` runs on
# every dispatch and the harness appends a block NAMING it), so a plain `cp` — which opens the
# destination `O_TRUNC` and only then writes — gives a concurrent reader a zero-byte or half-written
# preamble, i.e. a lane that "read" nothing while every instrument says the file is present. Copy to a
# sibling temp, then `rename(2)` into place: a reader sees the previous complete file or the new one.
state_doc_install() {
  local src="${1:-}" dest="${2:-}" dir tmp
  if [ -z "$src" ] || [ -z "$dest" ]; then
    printf 'SOURCE-MISSING %s\n' "${dest:-<no dest given>}"
    return 2
  fi
  if [ ! -f "$src" ]; then
    printf 'SOURCE-MISSING %s\n' "$src"
    return 2
  fi
  dir="$(dirname "$dest")"
  # ⛔ THIS LEG CREATES `$DEST/state/` ITSELF, AND THAT IS A DELIBERATE EXCEPTION TO A REAL STATEMENT.
  # `pi-bootstrap/setup.sh` says no FARM ARRAY copies into `$DEST/state/` and that remains true — but the
  # directory is NOT otherwise absent forever: `farm_record_declared` (`pi-bootstrap/lib/farm-retire.sh`)
  # already does `mkdir -p "$dest/state"` for its snapshot. It is created HERE anyway because this leg runs
  # FIRST (before the UNFARM leg, deliberately: the preamble must land on a box whose farm is broken), and
  # because the CELL path can reach `--verify` with nothing having created it. Stating the real creator
  # matters: a comment claiming this leg was "the one thing that creates state/" would be false, and the
  # next reader would move the ordering for the wrong reason.
  # stderr from `mkdir` is NOT discarded: "Permission denied" or "No space left on device" is the only
  # line that names WHY, and this file's whole contract is that a caller is told the real cause rather
  # than a verdict whose remedy is wrong.
  # A SYMLINKED PARENT is refused for the reason the destination symlink is: the bytes would land in
  # whatever checkout `$DEST/state` points at (dirtying that tree) while the installed path carries
  # nothing of its own — and the read-back would still say OK, because it compares through the link.
  if [ -L "$dir" ]; then
    printf 'IRREGULAR %s\n' "$dir"
    return 4
  fi
  if ! mkdir -p "$dir"; then
    printf 'WRITE-FAILED %s\n' "$dest"
    return 6
  fi
  # A DIRECTORY at the destination: `mv -f file dir` MOVES INTO it and exits 0, so without this the leg
  # would report a successful install over a path where nothing landed (the hazard farm_install names).
  if [ -d "$dest" ] && [ ! -L "$dest" ]; then
    printf 'IRREGULAR %s\n' "$dest"
    return 4
  fi
  # A symlink is replaced, not followed: writing through it would land the bytes in whatever checkout it
  # points at (and dangle later), leaving the installed path carrying nothing.
  if [ -L "$dest" ]; then
    rm -f "$dest" || { printf 'IRREGULAR %s\n' "$dest"; return 4; }
  fi
  # PRESERVE A DIFFERING PRE-EXISTING COPY, LOUDLY, before overwriting it. The repo copy is the source of
  # truth, so overwriting is the intended direction — but this file was hand-authored state on the
  # orchestrator's own box for months (that is how it existed with no source of truth), and a rule that
  # only ever lived there would otherwise be deleted by the first install with nothing to recover it. Same
  # `.bak-bootstrap` convention setup.sh already uses for a pre-existing `$DEST/bin/pi`.
  # ⛔ WRITTEN ONCE, AND A SYMLINK IS NEVER FOLLOWED. Two measured defects made both halves necessary:
  # a second install overwrote the backup with the THEN-current copy, so the hand-authored text the first
  # install promised to keep was gone after two runs; and `cp -f` onto a symlinked `.bak-bootstrap` writes
  # THROUGH the link, turning "preserve this" into an overwrite of an arbitrary file outside `$DEST`.
  # A backup that already exists is left exactly as it is (the OLDEST hand-authored copy is the one worth
  # keeping — every later one is the repo's own bytes or a partial edit of them).
  if [ -e "$dest" ] && [ ! -L "$dest" ] && ! cmp -s "$src" "$dest"; then
    if [ -e "$dest.bak-bootstrap" ] || [ -L "$dest.bak-bootstrap" ]; then
      # ⛔ SAY WHAT ACTUALLY HAPPENS. The backup is written ONCE (the oldest hand-authored bytes are the ones
      # worth keeping — every later copy is the repo's own bytes or a partial edit of them), so the copy
      # found NOW is DISCARDED. A NOTE reading "preserved" while this copy is thrown away would tell an
      # operator their local edit survived when it did not — worse than no note at all.
      printf 'NOTE the pre-existing %s DIFFERED from the shipped copy and is being REPLACED; %s.bak-bootstrap already exists and still holds the FIRST differing copy (written once), not these bytes\n' \
        "$dest" "$dest"
    else
      # stderr is NOT discarded here either: the `else` branch below says the copy could not be preserved,
      # and on a full disk or a permission problem the `cp:` line is the only thing that says WHY.
      if cp -f "$dest" "$dest.bak-bootstrap"; then
        printf 'NOTE the pre-existing %s DIFFERED from the shipped copy; it is preserved at %s.bak-bootstrap\n' \
          "$dest" "$dest"
      else
        printf 'NOTE the pre-existing %s DIFFERED from the shipped copy and could NOT be preserved; overwriting it\n' \
          "$dest" >&2
      fi
    fi
  fi
  tmp="$dest.tmp.$$"
  if [ -d "$tmp" ]; then
    printf 'IRREGULAR %s\n' "$tmp"
    return 4
  fi
  # stderr is NOT discarded on the copy or the rename: a full disk is a documented failure mode and
  # `cp: No space left on device` is the only line that names it.
  if cp -f "$src" "$tmp" && chmod 0644 "$tmp" && mv -f "$tmp" "$dest"; then
    state_doc_verify "$src" "$dest"
    return $?
  fi
  rm -f "$tmp" 2>/dev/null || true
  # A WRITE failure is NOT "the file is absent": its remedy is "fix $DEST — permissions or free space, then
  # re-run", and prescribing `re-run the installer` (what MISSING renders) sends an operator to repeat the
  # identical failing action. A full disk is a measured cell failure mode (cell-3 at 126 MB free).
  printf 'WRITE-FAILED %s\n' "$dest"
  return 6
}

# ── state_doc_problem <verdict-line> ────────────────────────────────────────
# Renders the ONE sentence a human needs for a failed verdict line, so both installers say the same thing
# about the same state instead of each inventing its own wording (they disagree the day one is edited).
# Prints the reason and returns 1 for every non-OK verdict; returns 0 and prints nothing for `OK`.
state_doc_problem() {
  local verdict="${1%% *}" path="${1#* }"
  case "$verdict" in
    OK) return 0 ;;
    MISSING)
      printf '%s is ABSENT — the mandate it carries was never delivered to this box (re-run the installer; nothing installs it on demand)' "$path" ;;
    WRITE-FAILED)
      printf '%s could not be WRITTEN — a full disk or a permission problem on its directory, not a missing file (fix that, then re-run the installer; re-running unchanged will fail the same way)' "$path" ;;
    SOURCE-MISSING)
      printf 'the CHECKOUT does not ship %s — this is an incomplete checkout, NOT a missing install (re-clone agent-infra); the deployed copy was left untouched' "$path" ;;
    DIFFERS)
      printf '%s is NOT the shipped bytes — a stale or hand-edited copy; the repo copy is the source of truth, so move the local rule into templates/ and re-run the installer' "$path" ;;
    IRREGULAR)
      printf '%s is occupied by something that is not a regular file (a directory, or a symlink that does not carry the bytes) — move it aside, then re-run the installer' "$path" ;;
    UNREADABLE)
      printf '%s exists but cannot be READ — a permission problem, not a missing file (chmod, then re-check)' "$path" ;;
    *)
      printf 'CANNOT VERIFY %s (unrecognised verdict %s)' "$path" "${verdict:-<none>}" ;;
  esac
  return 1
}
