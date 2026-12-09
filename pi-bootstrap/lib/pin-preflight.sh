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
#   * no pin record, or an unreadable/unresolvable pin: nothing to be pinned to. PASS with a NOTE —
#     never silent, and never a refusal invented out of a record that is not there.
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

# pin_preflight_dirty_paths <repo> — the paths whose TRACKED state is dirty, one per line.
# Untracked (`??`) entries are deliberately excluded here: they do not refuse a checkout on their
# own. (A pin that ADDS one of those paths refuses the switch too — that class is added by the
# caller from the pin's own diff, so each class is reported as what it is.)
pin_preflight_dirty_paths() {
    local repo="$1"
    git -C "$repo" status --porcelain 2>/dev/null | while IFS= read -r line; do
        case "${line:0:2}" in
            '??') continue ;;    # untracked: not a tracked change
        esac
        # `<XY> <path>` — 3 characters of status+space, then the path verbatim (spaces preserved).
        printf '%s\n' "${line:3}"
    done
}

# pin_preflight_paths_differing <repo> <pin> — the paths that differ between HEAD and <pin>.
pin_preflight_paths_differing() {
    local repo="$1" pin="$2"
    git -C "$repo" diff --name-only HEAD "$pin" 2>/dev/null
}

# pin_preflight <repo> <pin-file> — 0 = the tree can be (and is not blocked from being) at the pin;
# 1 = it CANNOT, and the blocking paths have been named on stderr. Read-only: it never moves,
# stashes, commits or removes anything.
pin_preflight() {
    local repo="$1" pin_file="$2" pin head dirty differing blocking=() n path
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
        printf '    note: the pin record %s exists but cannot be READ as a file — the dirty-checkout\n' \
               "$pin_file" >&2
        printf '          pre-flight could not run; that is NOT the same as a clean checkout\n' >&2
        return 0
    fi
    pin="$(head -1 "$pin_file" 2>/dev/null | tr -d '[:space:]')"
    [ -n "$pin" ] || return 0
    # An unresolvable pin is the `check-farm-drift.sh` rc=2 class, which already reports both shas.
    git -C "$repo" rev-parse --verify --quiet "$pin^{commit}" >/dev/null 2>&1 || {
        printf '    note: the pin record names %s, which this checkout cannot resolve — the\n' "$pin" >&2
        printf '          dirty-checkout pre-flight could not grade it (pin identity is check-farm-drift'"'"'s\n' >&2
        printf '          verdict, not this one)\n' >&2
        return 0
    }
    head="$(git -C "$repo" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)"
    [ -n "$head" ] || return 0
    # ALREADY AT THE PIN: no checkout is being blocked. A dirty tree here is the hot-fix path.
    [ "$head" = "$(git -C "$repo" rev-parse --verify --quiet "$pin^{commit}" 2>/dev/null)" ] && return 0
    dirty="$(pin_preflight_dirty_paths "$repo")"
    [ -n "$dirty" ] || return 0
    differing="$(pin_preflight_paths_differing "$repo" "$pin")"
    [ -n "$differing" ] || return 0
    # INTERSECTION: a dirty path the pin does not touch cannot block the switch.
    while IFS= read -r path; do
        [ -n "$path" ] || continue
        while IFS= read -r n; do
            [ -n "$n" ] || continue
            [ "$n" = "$path" ] && { blocking+=("$path"); break; }
        done <<< "$differing"
    done <<< "$dirty"
    [ "${#blocking[@]}" -gt 0 ] || return 0

    local joined="" p
    for p in "${blocking[@]}"; do
        [ -n "$joined" ] && joined+=", "
        joined+="$p"
    done
    # ⛔ THE MESSAGE HAS TWO JOBS AND NO THIRD: name the paths, and name BOTH honest exits. It may
    # not offer to discard (see the header) and it may not name a farm-retirement remedy, because
    # the checkout is not old by intent — it is pinned in place by the paths it just listed.
    printf '%s path(s) staged/modified block the checkout to %s: %s\n' \
           "${#blocking[@]}" "$(printf '%s' "$pin" | cut -c1-12)" "$joined" >&2
    printf '  exit: commit them, or preserve them (a wip branch: git switch -c wip/<what>-<date> &&\n' >&2
    printf '        git commit, then git checkout --detach %s), then re-run.\n' \
           "$(printf '%s' "$pin" | cut -c1-12)" >&2
    printf '  ⛔ Do NOT discard them to make this pass: the file may be the only copy of a change\n' >&2
    printf '     worth keeping, and this pre-flight cannot judge its worth — only that it blocks.\n' >&2
    return 1
}
