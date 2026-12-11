#!/bin/bash
# ============================================================
# test-pin-preflight.sh — #4373: a dirty checkout blocks the pin BY NAME, before the farm-retirement
# check can misname it, and the install banner stops reading Done!
#
# One behaviour, tested at the grain a user sees it: "an install over a checkout that is pinned in
# place by an uncommitted change refuses, names the paths and both exits, and reports failure".
#
# ⛔ THE CLASSIFICATION SURFACE IS THE POINT. The first version of this suite exercised ONE porcelain
# form (`M `) and was green over an untested parser — so a STAGED RENAME (`R  old -> new`, parsed as a
# path literally named `"old -> new"`) slipped through and the pre-flight returned 0 while
# `git checkout --detach <pin>` aborted. That is the exact chain this file exists to remove, one layer
# down (review 7563453404, P1-1). So every form git can put in front of the checkout is graded here:
# rename, copy, typechange, deletion, unmerged — each one measured against the REAL `git checkout` in
# its fixture, not against a reading of git's documentation.
#
# Usage:  bash pi-bootstrap/tests/test-pin-preflight.sh
# Exit:   0 = all assertions passed, 1 = at least one failure.
# ============================================================
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="$ROOT/pi-bootstrap/lib/pin-preflight.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pi-pin-preflight-test.XXXXXX")"
FAILURES=0
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

fail() { echo "FAIL: $1" >&2; FAILURES=$((FAILURES + 1)); }
ok()   { echo "ok   $1"; }

# ── a fixture checkout: HEAD and "the pin" differ on alpha.py, beta.py, beta2.py, plus a path the pin
# CREATES (delta.py) — so every class below has a path the pin touches and a path it does not ────────
REPO="$TMP/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.email t@example.test
git -C "$REPO" config user.name  Test
printf 'one\n' > "$REPO/alpha.py"; printf 'one\n' > "$REPO/beta.py"
printf 'one\n' > "$REPO/beta2.py"; printf 'one\n' > "$REPO/gamma.py"
git -C "$REPO" add alpha.py beta.py beta2.py gamma.py
git -C "$REPO" commit -qm one
# c2 changes alpha.py only — PIN_OLD. beta.py/beta2.py are untouched as of here.
printf 'two\n' > "$REPO/alpha.py"
git -C "$REPO" commit -qam two
PIN_OLD="$(git -C "$REPO" rev-parse HEAD)"
# c3 — PIN_NEW. Touches alpha.py, beta.py, beta2.py and CREATES delta.py. gamma.py stays untouched.
printf 'three\n' > "$REPO/alpha.py"; printf 'two\n' > "$REPO/beta.py"
printf 'pinb2\n' > "$REPO/beta2.py"; printf 'new\n' > "$REPO/delta.py"
git -C "$REPO" add alpha.py beta.py beta2.py delta.py
git -C "$REPO" commit -qm three
PIN_NEW="$(git -C "$REPO" rev-parse HEAD)"
# c_mv — a pin that MOVES alpha.py to renamed.py. Used to prove a staged rename is caught when the pin
# touches the DESTINATION, not just when it touches the source.
git -C "$REPO" checkout -q --detach "$PIN_OLD"
git -C "$REPO" checkout -q -b mvpin
git -C "$REPO" mv alpha.py renamed.py
printf 'moved\n' > "$REPO/renamed.py"
git -C "$REPO" commit -qam mv
PIN_MV="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" checkout -q --detach "$PIN_OLD"

# shellcheck source=../lib/pin-preflight.sh
. "$LIB"

pinfile() { printf '%s\n' "$1" > "$TMP/pin"; printf '%s' "$TMP/pin"; }
# reset_fixture <ref> — a clean fixture at <ref>; the graded tree state is the NEXT thing set.
# ⛔ IT VERIFIES ITSELF. A case that runs on a stale fixture proves NOTHING, and the failure mode is
# silent in the dangerous direction: a leftover tracked file at a path the case calls untracked turns
# a genuine refusal into "the checkout succeeded" — a green test over a broken gate. `merge --abort`
# first, because a conflicted index (case A7) is not cleared by checkout alone.
reset_fixture() {
    git -C "$REPO" merge --abort >/dev/null 2>&1
    git -C "$REPO" checkout -q -f --detach "$1" 2>/dev/null
    git -C "$REPO" reset -q --hard "$1"
    git -C "$REPO" clean -qfd
    [ "$(git -C "$REPO" rev-parse HEAD)" = "$1" ] \
      && [ -z "$(git -C "$REPO" status --porcelain)" ] \
      || fail "fixture: reset to $1 did not produce a clean tree (HEAD=$(git -C \"$REPO\" rev-parse --short HEAD))"
}

# ── A. the measured case: HEAD behind the pin, a STAGED file on a path the pin changed ──────────
reset_fixture "$PIN_OLD"
printf 'draft\n' >> "$REPO/alpha.py"
git -C "$REPO" add alpha.py          # staged, exactly like the 25-day-old ci_exemption.py
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
if [ "$rc" -ne 1 ]; then
  fail "A: a staged file blocking the checkout to the pin was NOT refused (rc=$rc): $out"
elif ! grep -q '^1 path(s) staged/modified block the checkout to' <<<"$out"; then
  fail "A: the refusal does not count/name the blocking path in the documented shape: $out"
elif ! grep -q 'alpha.py' <<<"$out"; then
  fail "A: the refusal does not name the blocking path: $out"
elif ! grep -qi 'commit them, or preserve them' <<<"$out"; then
  fail "A: the refusal does not name BOTH honest exits (commit | preserve): $out"
elif ! grep -qi 'wip branch' <<<"$out"; then
  fail "A: the refusal does not name the preserve-on-a-wip-branch exit: $out"
elif grep -Eqi 'git (checkout -- \.|reset --hard|clean -|stash)' <<<"$out"; then
  fail "A: the refusal OFFERS TO DISCARD — the anti-fix (preserve first): $out"
elif grep -q 'DECLARED and INSTALLED' <<<"$out"; then
  fail "A: the refusal repeats the farm-retirement misnaming: $out"
else
  ok "A: a staged file that blocks the pin is refused, by name, with both honest exits and no discard"
fi

# ── A2/A3. RENAME — P1-1. `git status --porcelain` spells this `R  alpha.py -> renamed.py`; a parser
# that re-splits that record gets the path `alpha.py -> renamed.py`, which matches NOTHING, so the
# first version of this file returned 0 here while the real checkout aborted. Graded twice: the pin
# touching the rename's SOURCE, and the pin touching its DESTINATION.
reset_fixture "$PIN_OLD"
git -C "$REPO" mv alpha.py renamed.py
# measured ground truth, recorded so this test cannot drift from git: the switch is refused, on alpha.py
if git -C "$REPO" checkout -q --detach "$PIN_NEW" 2>/dev/null; then
  fail "A2: fixture is invalid — a staged rename did NOT block the checkout, so this case proves nothing"
else
  out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
  if [ "$rc" -ne 1 ]; then
    fail "A2: a STAGED RENAME that blocks the checkout was NOT refused (rc=$rc): $out"
  elif ! grep -q 'alpha\.py' <<<"$out"; then
    fail "A2: the refusal does not name the path the checkout actually refuses on (alpha.py): $out"
  elif grep -q -- '->' <<<"$out"; then
    fail "A2: the refusal printed a porcelain rename RECORD ('->') instead of real paths: $out"
  else
    ok "A2: a staged RENAME blocking the pin is refused, naming real paths (pin touches the source)"
  fi
fi

reset_fixture "$PIN_OLD"
git -C "$REPO" mv alpha.py renamed.py
if git -C "$REPO" checkout -q --detach "$PIN_MV" 2>/dev/null; then
  fail "A3: fixture is invalid — a staged rename did NOT block the checkout to the moving pin"
else
  out="$(pin_preflight "$REPO" "$(pinfile "$PIN_MV")" 2>&1)"; rc=$?
  [ "$rc" -eq 1 ] && grep -q 'renamed\.py' <<<"$out" \
    && ok "A3: a staged RENAME is refused when the pin touches its DESTINATION (renamed.py named)" \
    || fail "A3: a staged rename was not refused against a pin that MOVES the same file (rc=$rc): $out"
fi

# ── A4. COPY. `git status` reports a copied path as `A `/`M ` and (where copy detection is enabled)
# as `C  src -> dst`; the seam never parses the record, so only the PATH has to be right.
reset_fixture "$PIN_OLD"
cp "$REPO/alpha.py" "$REPO/beta2.py"; git -C "$REPO" add beta2.py
if git -C "$REPO" checkout -q --detach "$PIN_NEW" 2>/dev/null; then
  fail "A4: fixture is invalid — a staged copy did NOT block the checkout"
else
  out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
  [ "$rc" -eq 1 ] && grep -q 'beta2\.py' <<<"$out" \
    && ok "A4: a staged COPY onto a path the pin changes is refused (beta2.py named)" \
    || fail "A4: a staged copy was not refused (rc=$rc): $out"
fi

# ── A5. TYPECHANGE (`T  beta.py`, regular file → symlink). Porcelain's record for this carries a mode
# change, not a path form, but it is a tracked worktree state that refuses the switch.
reset_fixture "$PIN_OLD"
rm "$REPO/beta.py"; ln -s alpha.py "$REPO/beta.py"; git -C "$REPO" add beta.py
if git -C "$REPO" checkout -q --detach "$PIN_NEW" 2>/dev/null; then
  fail "A5: fixture is invalid — a staged typechange did NOT block the checkout"
else
  out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
  [ "$rc" -eq 1 ] && grep -q 'beta\.py' <<<"$out" \
    && ok "A5: a staged TYPECHANGE blocking the pin is refused (beta.py named)" \
    || fail "A5: a staged typechange was not refused (rc=$rc): $out"
fi

# ── A6. staged DELETION of a path the pin modifies (porcelain `D `) — the switch must restore the
# file and refuses.
reset_fixture "$PIN_OLD"
git -C "$REPO" rm -q alpha.py
if git -C "$REPO" checkout -q --detach "$PIN_NEW" 2>/dev/null; then
  fail "A6: fixture is invalid — a staged deletion did NOT block the checkout"
else
  out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
  [ "$rc" -eq 1 ] && grep -q 'alpha\.py' <<<"$out" \
    && ok "A6: a staged DELETION blocking the pin is refused (alpha.py named)" \
    || fail "A6: a staged deletion was not refused (rc=$rc): $out"
fi

# ── A7. UNMERGED (`UU`) — the checkout refuses outright: "you need to resolve your current index".
reset_fixture "$PIN_OLD"
git -C "$REPO" checkout -q -b conflictA
printf 'A\n' > "$REPO/alpha.py"; git -C "$REPO" commit -qam A
git -C "$REPO" checkout -q --detach "$PIN_OLD"
git -C "$REPO" checkout -q -b conflictB
printf 'B\n' > "$REPO/alpha.py"; git -C "$REPO" commit -qam B
git -C "$REPO" merge -q conflictA >/dev/null 2>&1
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
[ "$rc" -eq 1 ] && grep -q 'alpha\.py' <<<"$out" \
  && ok "A7: an UNMERGED path is refused (alpha.py named) — the index must be resolved first" \
  || fail "A7: an unmerged path was not refused (rc=$rc): $out"

# ── A8. UNTRACKED at a path the pin CREATES. `git checkout` refuses ("untracked working tree files
# would be overwritten"), even when the content is byte-identical. P2-1: this class was CLAIMED by the
# lib's header and implemented by nobody, so an untracked file at such a path passed.
reset_fixture "$PIN_OLD"
printf 'new\n' > "$REPO/delta.py"          # identical to the pin's content — still refused
if git -C "$REPO" checkout -q --detach "$PIN_NEW" 2>/dev/null; then
  fail "A8: fixture is invalid — an untracked path the pin creates did NOT block the checkout"
else
  out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
  [ "$rc" -eq 1 ] && grep -q 'delta\.py' <<<"$out" \
    && grep -q 'untracked path(s) the pin CREATES' <<<"$out" \
    && ok "A8: an untracked path the pin CREATES is refused, named as its own class" \
    || fail "A8: an untracked path the pin creates was not refused (rc=$rc): $out"
fi

# ── B/C/D/E. every way this pre-flight must NOT block (this is how such a gate breaks a fleet) ─────
reset_fixture "$PIN_OLD"                                                                # clean, behind
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "B: a CLEAN checkout behind the pin is not blocked (nothing to refuse)" \
                || fail "B: a clean checkout behind the pin was blocked (rc=$rc): $out"

reset_fixture "$PIN_NEW"; printf 'x\n' >> "$REPO/alpha.py"                             # dirty AT pin
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "C: a dirty checkout ALREADY AT THE PIN is not blocked (the hot-fix path)" \
                || fail "C: the hot-fix path was blocked: a dirty tree at the pin must pass (rc=$rc): $out"

reset_fixture "$PIN_OLD"; printf 'x\n' >> "$REPO/gamma.py"                             # untouched path
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "D: a dirty path the pin does NOT touch is not blocked (it cannot refuse the switch)" \
                || fail "D: a dirty path the pin does not touch was blocked (a false block): $out"

reset_fixture "$PIN_OLD"; rmdir "$TMP/nopin" 2>/dev/null
out="$(pin_preflight "$REPO" "$TMP/nopin" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "E: no pin record ⇒ nothing to grade (fresh box), never a refusal invented" \
                || fail "E: no pin record was refused (rc=$rc): $out"

# E2. an untracked path the pin does NOT create is not a block — the fleet must not break on first run.
reset_fixture "$PIN_OLD"; printf 'x\n' > "$REPO/gamma2.py"
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "E2: an untracked path the pin does NOT create is not blocked (no first-run breakage)" \
                || fail "E2: an unrelated untracked file was blocked (a false block — the fleet would not install): $out"

# E3. an EMPTY pin record names no commit: same fact as absent, and said out loud rather than silently.
reset_fixture "$PIN_OLD"; printf 'x\n' >> "$REPO/alpha.py"
: > "$TMP/pin-empty"
out="$(pin_preflight "$REPO" "$TMP/pin-empty" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && grep -qi 'EMPTY' <<<"$out" \
  && ok "E3: an EMPTY pin record ⇒ nothing to grade, with a note (not silent)" \
  || fail "E3: an empty pin record was not reported as nothing-to-grade with a note (rc=$rc): $out"

# ── P2-2. "I could not tell" is NOT "clean": present-but-unreadable and unresolvable are rc=2, which
# BOTH installers turn into a refusal. An ABSENT pin stays rc=0 (E) — failing a fact, not an anomaly.
reset_fixture "$PIN_OLD"; mkdir -p "$TMP/pin-dir"
out="$(pin_preflight "$REPO" "$TMP/pin-dir" 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && ok "P2-2a: a pin record that cannot be read as a file is rc=2 (unverifiable, not clean)" \
                || fail "P2-2a: an unreadable pin record returned rc=$rc, not 2 — 'could not tell' read as clean: $out"

out="$(pin_preflight "$REPO" "$(pinfile 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef')" 2>&1)"; rc=$?
[ "$rc" -eq 2 ] && ok "P2-2b: a pin this checkout cannot RESOLVE is rc=2 (the switch cannot run at all)" \
                || fail "P2-2b: an unresolvable pin returned rc=$rc, not 2 — the switch to it cannot even run: $out"

# ── W1. the wiring exists in BOTH installers (catches a fix applied to one platform only) ───────
for f in pi-bootstrap/setup.sh pi-bootstrap/cell-install.sh; do
  grep -q 'pin_preflight ' "$ROOT/$f" \
    && ok "W1: $f runs the pre-flight" \
    || fail "W1: $f does not run the pre-flight — a dirty checkout would go unreported there"
done

# ── W1b. BOTH installers turn rc=2 into a refusal. A caller that keeps `if ! pin_preflight` collapses
# 2 into 1 and prints the dirty-path remedy for a pin problem — the misnaming this PR exists to remove.
for f in pi-bootstrap/setup.sh pi-bootstrap/cell-install.sh; do
  grep -q 'pin_rc' "$ROOT/$f" && grep -q '\-eq 2' "$ROOT/$f" \
    && ok "W1b: $f refuses on rc=2 (unverifiable pin) instead of reporting success" \
    || fail "W1b: $f does not distinguish rc=2 — an unverifiable pin would end in 'Done!' there"
done

# ── W2. ORDERING — the whole bug. The pre-flight must be reached BEFORE the farm-retirement check,
# which is what misnamed the cause. Catches the reorder mutation (M2) without needing a fixture that
# can reach the farm legs.
for f in pi-bootstrap/setup.sh pi-bootstrap/cell-install.sh; do
  pre="$(grep -n 'pin_preflight "' "$ROOT/$f" | head -1 | cut -d: -f1)"
  shr="$(grep -n 'farm_check_declared_shrink "' "$ROOT/$f" | head -1 | cut -d: -f1)"
  if [ -z "$pre" ] || [ -z "$shr" ]; then
    fail "W2: $f does not carry both legs (pre=$pre shrink=$shr)"
  elif [ "$pre" -lt "$shr" ]; then
    ok "W2: $f refuses the dirty checkout BEFORE the farm-retirement check (line $pre < $shr)"
  else
    fail "W2: $f runs the pre-flight ($pre) AFTER the farm-retirement check ($shr) — the operator sees the misleading error first, which IS the bug"
  fi
done

# ── W3. the success banner is UNREACHABLE from the refusal. `Done!` over a refusal is the false-PASS
# class (#4336). Catches M3 (banner restored on the refusal path) — the whole refusal region, from the
# pre-flight call to its LAST `exit 1`, is scanned for the banner at ANY indentation and in any quoting,
# because a mutation that re-adds it will not spell it the way the success path does.
pre="$(grep -n 'pin_preflight "' "$ROOT/pi-bootstrap/setup.sh" | head -1 | cut -d: -f1)"
ref="$(awk -v s="$pre" 'NR>s && /^[[:space:]]*exit 1$/ {print NR}' "$ROOT/pi-bootstrap/setup.sh" | tail -1)"
banner="$(grep -n 'Done!' "$ROOT/pi-bootstrap/setup.sh" | tail -1 | cut -d: -f1)"
if [ -n "$ref" ] && [ -n "$banner" ] && [ "$ref" -lt "$banner" ]; then
  ok "W3: the refusal exits non-zero (line $ref) before the Done! banner (line $banner)"
else
  fail "W3: the refusal path does not exit non-zero before the Done! banner (refusal=$ref banner=$banner) — a refusal that ends in 'Done!' is a false PASS"
fi
region="$(sed -n "${pre},${ref}p" "$ROOT/pi-bootstrap/setup.sh")"
if grep -q 'Done!' <<<"$region"; then
  fail "W3: the refusal region prints 'Done!' — a refusal that reads as success is the false-PASS class"
else
  ok "W3: the refusal region (lines $pre-$ref) prints no Done!"
fi

echo ""
if [ "$FAILURES" -gt 0 ]; then
  echo "FAILED: $FAILURES assertion(s)" >&2
  exit 1
fi
echo "PASS: the dirty-checkout pre-flight refuses by name across every git classification form, before the farm-retirement check, and never reports success"
