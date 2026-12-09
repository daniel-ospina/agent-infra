#!/bin/bash
# ============================================================
# pin-preflight.sh — "is this checkout PINNED IN PLACE by a dirty file?" (#4373)
#
# SOURCEABLE by both installers (pi-bootstrap/setup.sh on a laptop, pi-bootstrap/cell-install.sh
# on a Linux cell) so ONE rule decides this, and so the rule is testable without running either
# installer:
#
#   . "$(dirname "$0")/lib/pin-preflight.sh"
#   pin_preflight "$INFRA_ROOT" "$DEST/state/HARNESS-PIN" || exit 1
#
# ── THE DEFECT THIS REPLACES (measured on `pi-cell-2`, 2026-12-09) ───────────────────────────────
# The box's harness checkout was 147 commits behind its own pin, because ONE staged file refused the
# move:
#
#   $ git -C /home/cmux/agent-infra status --porcelain
#   M  scripts/ci_exemption.py                    # staged, 25 days old
#   $ git checkout --detach b5e5858a
#       scripts/ci_exemption.py
#   Please commit your changes or stash them before you switch branches.
#   Aborting
#
# The operator then ran the install, and it reported a DIFFERENT defect entirely:
#
#   ERROR: scripts/lane-route.py was DECLARED and INSTALLED here by a previous run, and is now
#          NEITHER farmed NOR retired.  TWO causes are possible, with OPPOSITE remedies …
#
# ⛔ BOTH OFFERED CAUSES WERE WRONG HERE. The checkout was not "older by intent" (farm-retire's
# cause 2) and nothing had left the farm (cause 1) — it was **pinned in place by a dirty file**.
# The operator was offered a farm-retirement edit that would have been actively wrong to make, and
# the install still ended with its success banner (`Done!`), so the box read as converged while
# executing 147-commit-old bytes. That is the false-PASS class (#4336).
#
# ── THE RULE ─────────────────────────────────────────────────────────────────────────────────────
# Before the install farms from a tree, answer ONE question: **would this tree's dirty state block
# the checkout to the pin?** If it would, refuse and NAME THE PATHS. The refusal runs BEFORE
# `farm_check_declared_shrink`, which is what misnames the cause today — ordering is the fix, not a
# new message printed after the wrong one.
#
# ── WHAT IS **NOT** A BLOCK (this is what keeps a pre-flight from breaking a fleet) ──────────────
#   * HEAD **at** the pin, dirty: the documented hot-fix path (edit a farmed script, re-run the
#     install). The tree IS at the pin, so no checkout is being blocked. PASS.
#   * HEAD behind the pin but CLEAN: nothing blocks the move; the pin simply has not been applied,
#     which `check-farm-drift.sh` already reports loudly (rc=2). PASS — this pre-flight must not
#     become a second, staler opinion about pin identity.
#   * a dirty path the pin did NOT touch: `git checkout --detach <pin>` succeeds for it, so it
#     blocks nothing. PASS. (A dev checkout on a Mac is exactly this shape most of the time, and
#     refusing it would break the hot-fix path the installers explicitly support.)
#   * no pin record at all: a fact, not an anomaly. PASS with a NOTE — never silent, and never a
#     refusal invented out of a record that is not there.
#
# ── ⛔ "I COULD NOT TELL" IS NOT "CLEAN" (return 2) ─────────────────────────────────────────────
# The pin record is read through three states and only ONE of them is "nothing to grade":
#   absent            → 0 + note (a fresh box legitimately has no pin; refusing it would break
#                       bring-up, and inventing a pin out of nothing is the worse error)
#   present, EMPTY    → 0 + note (it names no commit — same fact as absent, but said out loud)
#   present but NOT A READABLE FILE, or naming a commit this checkout cannot resolve → **2**
#     Neither state is a clean checkout: something is recorded and this pre-flight cannot grade it,
#     and in the second case `git checkout --detach <pin>` cannot even run, so the harness can never
#     reach the pin it is graded against. Both callers turn 2 into a refusal, because the alternative
#     was measured: the run printed `⚠️ farm: COULD NOT VERIFY (exit 2) — this is NOT a pass` and then
#     ended on its `Done!` banner anyway. A note that prints and a run that still says "installed" is
#     the same false-PASS class this file exists against (#4336).
#     ⛔ This is NOT a second opinion about pin IDENTITY (that stays `check-farm-drift.sh`'s): it says
#     only that THIS pre-flight could not answer, and that is never reported as a pass.
#
# ── ⛔ PRESERVE FIRST — the pre-flight NEVER offers to discard ─────────────────────────────────
# The measured resolution of #4373 did not discard the staged draft: it committed it to
# `wip/cell2-ci-exemption-draft-20261209` @ `8347717f0` and THEN detached to the pin. Nothing was
# lost — and the draft was, in fact, strictly superseded by `origin/main`. It was still preserved.
# So this message names exactly TWO exits (commit, or preserve onto a wip branch) and **never**
# suggests `git checkout -- .` / `git reset --hard` / `git clean` / "discard". A pre-flight that
# makes discarding the easy exit is how the next operator loses a change worth keeping, and it
# cannot know the file's worth: it judges only whether the path blocks the move.
# ============================================================

# pin_preflight_nul_to_lines — git's `-z` path list (NUL-separated, UNQUOTED) as one path per line.
# `-z` is used everywhere below because `--name-only`'s newline form QUOTES a path that needs it
# (C-quoted, octal escapes); NUL is the interface that never re-encodes a name. A path containing a
# literal newline is the one shape this join cannot represent — git's porcelain could not either, and
# it cannot be printed as a message line.
pin_preflight_nul_to_lines() {
    while IFS= read -r -d '' p; do printf '%s\n' "$p"; done
}

# pin_preflight_dirty_paths <repo> — every path whose STAGED-OR-WORKTREE state differs from HEAD,
# one per line. This is the whole classification surface, and it is asked of git rather than parsed
# out of porcelain's pretty-printed records:
#
#   ⛔ `--no-renames` IS LOAD-BEARING. With rename/copy detection on (git's default), a staged
#   `alpha.py -> renamed.py` collapses to ONE name — the destination — so the SOURCE path that the
#   checkout actually refuses on is absent from the set and the intersection below comes up empty.
#   Measured on this fixture: `git diff --name-only HEAD` → `renamed.py` alone while
#   `git checkout --detach <pin>` aborted on `alpha.py` (the same false PASS one layer down). Asking
#   git NOT to pair them yields the delete+add pair, i.e. the set git itself grades.
#
# Coverage, each verified by running the real `git checkout` in a fixture: staged/unstaged/partial
# edits (`M`), staged additions, staged DELETIONS, renames (`R`), typechanges (`T` file↔symlink), copies
# (whether or not `status.renames=copies` makes porcelain spell a `C`), and unmerged (`UU`). Untracked
# (`??`) is excluded HERE and handled as its own class by pin_preflight_untracked_at_pin_adds — it does
# not refuse the switch on its own, only where the pin would create the same path.
pin_preflight_dirty_paths() {
    local repo="$1"
    git -C "$repo" diff --name-only -z --no-renames HEAD 2>/dev/null \
        | pin_preflight_nul_to_lines
}

# pin_preflight_paths_differing <repo> <pin> — the paths that differ between HEAD and <pin>.
pin_preflight_paths_differing() {
    local repo="$1" pin="$2"
    git -C "$repo" diff --name-only -z --no-renames HEAD "$pin" 2>/dev/null \
        | pin_preflight_nul_to_lines
}

# pin_preflight_untracked_at_pin_adds <repo> <pin> — untracked (NOT ignored) paths that the pin
# CREATES. `git checkout --detach <pin>` refuses these too:
#
#   $ git status --porcelain           → ?? gamma.py
#   $ git checkout --detach <pin>      → error: The following untracked working tree files would be
#                                        overwritten by checkout: gamma.py
#
# Measured: identical CONTENT does not save it — git refuses, so this is a block, not a diff. Ignored
# files are excluded (`--exclude-standard`): git overwrites those without complaint, and a first-run
# farm install legitimately creates them, so grading them would break every fresh box.
pin_preflight_untracked_at_pin_adds() {
    local repo="$1" pin="$2" created untracked
    created="$(git -C "$repo" diff --name-only -z --no-renames --diff-filter=A HEAD "$pin" 2>/dev/null \
               | pin_preflight_nul_to_lines)"
    [ -n "$created" ] || return 0
    untracked="$(git -C "$repo" ls-files --others --exclude-standard -z 2>/dev/null \
                 | pin_preflight_nul_to_lines)"
    [ -n "$untracked" ] || return 0
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        while IFS= read -r n; do
            [ -n "$n" ] || continue
            [ "$n" = "$path" ] && { printf '%s\n' "$path"; break; }
        done <<< "$untracked"
    done <<< "$created"
}

# pin_preflight_join <path>… — the comma-joined form the messages print.
pin_preflight_join() {
    local joined="" p
    for p in "$@"; do
        [ -n "$joined" ] && joined+=", "
        joined+="$p"
    done
    printf '%s' "$joined"
}

# pin_preflight_intersect <list-a> <list-b> — lines present in BOTH lists, in <list-a> order.
pin_preflight_intersect() {
    local a="$1" b="$2" path n
    [ -n "$a" ] && [ -n "$b" ] || return 0
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        while IFS= read -r n; do
            [ -n "$n" ] && [ "$n" = "$path" ] && { printf '%s\n' "$path"; break; }
        done <<< "$b"
    done <<< "$a"
}

# pin_preflight <repo> <pin-file> — 0 = the tree can be (and is not blocked from being) at the pin;
# 1 = it CANNOT, and the blocking paths have been named on stderr; 2 = the pin record exists but this
# pre-flight COULD NOT GRADE it (unreadable record, or a pin this checkout cannot resolve) — the
# callers refuse on 2 as well, because "could not tell" reported as a pass is a false PASS.
# Read-only: it never moves, stashes, commits or removes anything.
pin_preflight() {
    local repo="$1" pin_file="$2" pin head dirty differing created blocking=() untracked_blocking=()
    [ -n "$repo" ] && [ -d "$repo" ] || return 0
    git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || return 0   # not a checkout: nothing to grade
    # ⛔ A PIN RECORD IS READ THROUGH THREE STATES, never `[ -f ]` alone: absent is a fact (a fresh
    # box legitimately has none), while present-but-unreadable or present-but-not-a-file is an
    # ANOMALY and must be said out loud rather than read as "no pin".
    if [ ! -e "$pin_file" ]; then
        printf '    note: no pin record at %s — the dirty-checkout pre-flight had nothing to grade\n' \
               "$pin_file" >&2
        return 0
    fi
    if [ ! -f "$pin_file" ] || [ ! -r "$pin_file" ]; then
        printf '    pin record %s exists but cannot be READ as a regular file.\n' "$pin_file" >&2
        printf '    The dirty-checkout pre-flight could not grade this tree, and "could not tell" is\n' >&2
        printf '    NOT a clean checkout. Nothing has been farmed. Inspect that path (a directory or an\n' >&2
        printf '    unreadable file at a pin-record path is a defect in its own right), then re-run.\n' >&2
        return 2
    fi
    pin="$(head -1 "$pin_file" 2>/dev/null | tr -d '[:space:]')"
    if [ -z "$pin" ]; then
        printf '    note: the pin record %s is EMPTY — it names no commit, so the dirty-checkout\n' "$pin_file" >&2
        printf '          pre-flight had nothing to grade (same fact as no pin record, said out loud)\n' >&2
        return 0
    fi
    # An unresolvable pin is the `check-farm-drift.sh` rc=2 class — and it is ALSO the class where
    # `git checkout --detach <pin>` cannot run at all, so there is no "would the move be blocked"
    # question to answer. Grading it as a pass is how a box reports "installed" over a pin it can
    # never reach, so this returns 2 (unverifiable) and the callers refuse — naming pin IDENTITY as
    # check-farm-drift's verdict, never this one's.
    git -C "$repo" rev-parse --verify --quiet "$pin^{commit}" >/dev/null 2>&1 || {
        printf '    pin record %s names %s, which this checkout cannot resolve.\n' "$pin_file" "$pin" >&2
        printf '    The checkout to that pin cannot run at all, so the dirty-checkout pre-flight could not\n' >&2
        printf '    grade this tree — and "could not tell" is NOT a clean checkout. Nothing has been\n' >&2
        printf '    farmed. Pin IDENTITY is check-farm-drift.sh'"'"'s verdict (its rc=2 names both shas);\n' >&2
        printf '    this one only refuses to report a pass it could not earn.\n' >&2
        return 2
    }
    head="$(git -C "$repo" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)"
    [ -n "$head" ] || return 0
    # ALREADY AT THE PIN: no checkout is being blocked. A dirty tree here is the hot-fix path.
    [ "$head" = "$(git -C "$repo" rev-parse --verify --quiet "$pin^{commit}" 2>/dev/null)" ] && return 0
    dirty="$(pin_preflight_dirty_paths "$repo")"
    differing="$(pin_preflight_paths_differing "$repo" "$pin")"
    # INTERSECTION: a dirty path the pin does not touch cannot block the switch. Both sides come from
    # `git diff --name-only --no-renames`, so a rename/typechange/unmerged record is graded by the
    # PATHS it moves, never by porcelain's pretty-printed record for it.
    # ⛔ NO EARLY RETURN ON AN EMPTY `dirty`: the untracked class below is graded INDEPENDENTLY, and
    # an untracked-only tree (`dirty` empty, checkout still refused) is exactly the case P2-1 missed.
    local path
    if [ -n "$dirty" ] && [ -n "$differing" ]; then
        while IFS= read -r path; do
            [ -n "$path" ] && blocking+=("$path")
        done <<< "$(pin_preflight_intersect "$dirty" "$differing")"
    fi
    # The pin's own ADDITIONS are the other way an untracked path refuses the switch (P2-1).
    created="$(pin_preflight_untracked_at_pin_adds "$repo" "$pin")"
    while IFS= read -r path; do
        [ -n "$path" ] && untracked_blocking+=("$path")
    done <<< "$created"
    [ $(( ${#blocking[@]} + ${#untracked_blocking[@]} )) -gt 0 ] || return 0

    local short; short="$(printf '%s' "$pin" | cut -c1-12)"
    # ⛔ THE MESSAGE HAS TWO JOBS AND NO THIRD: name the paths (each class as what it is), and name
    # BOTH honest exits. It may not offer to discard (see the header) and it may not name a
    # farm-retirement remedy, because the checkout is not old by intent — it is pinned in place by
    # the paths it just listed.
    if [ "${#blocking[@]}" -gt 0 ]; then
        printf '%s path(s) staged/modified block the checkout to %s: %s\n' \
               "${#blocking[@]}" "$short" "$(pin_preflight_join "${blocking[@]}")" >&2
    fi
    if [ "${#untracked_blocking[@]}" -gt 0 ]; then
        printf '%s untracked path(s) the pin CREATES block the checkout to %s: %s\n' \
               "${#untracked_blocking[@]}" "$short" "$(pin_preflight_join "${untracked_blocking[@]}")" >&2
    fi
    printf '  exit: commit them, or preserve them (a wip branch: git switch -c wip/<what>-<date> &&\n' >&2
    printf '        git commit, then git checkout --detach %s), then re-run.\n' "$short" >&2
    printf '  ⛔ Do NOT discard them to make this pass: the file may be the only copy of a change\n' >&2
    printf '     worth keeping, and this pre-flight cannot judge its worth — only that it blocks.\n' >&2
    return 1
}
