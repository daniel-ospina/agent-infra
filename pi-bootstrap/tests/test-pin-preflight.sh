#!/bin/bash
# ============================================================
# test-pin-preflight.sh — #4373: a dirty checkout blocks the pin BY NAME, before the farm-retirement
# check can misname it, and the install banner stops reading Done!
#
# One behaviour, tested at the grain a user sees it: "an install over a checkout that is pinned in
# place by a staged file refuses, names the paths and both exits, and reports failure".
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

# ── a fixture checkout: three commits, so "the pin" and "HEAD" can differ ─────
REPO="$TMP/repo"
mkdir -p "$REPO"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.email t@example.test
git -C "$REPO" config user.name  Test
printf 'one\n' > "$REPO/alpha.py"; printf 'one\n' > "$REPO/beta.py"
git -C "$REPO" add alpha.py beta.py
git -C "$REPO" commit -qm one
# c2 changes alpha.py — so alpha.py is a path the pin's diff TOUCHES, beta.py is not.
printf 'two\n' > "$REPO/alpha.py"
git -C "$REPO" commit -qam two
PIN_OLD="$(git -C "$REPO" rev-parse HEAD)"
printf 'three\n' > "$REPO/alpha.py"
git -C "$REPO" commit -qam three
PIN_NEW="$(git -C "$REPO" rev-parse HEAD)"

# shellcheck source=../lib/pin-preflight.sh
. "$LIB"

pinfile() { printf '%s\n' "$1" > "$TMP/pin"; printf '%s' "$TMP/pin"; }
# reset_fixture <ref> — a clean fixture at <ref>; the graded tree state is the NEXT thing set.
reset_fixture() { git -C "$REPO" checkout -q --detach "$1" 2>/dev/null; git -C "$REPO" reset -q --hard; git -C "$REPO" clean -qfd; }

# ── A. the measured case: HEAD behind the pin, a STAGED file on a path the pin changed ──────────
git -C "$REPO" checkout -q --detach "$PIN_OLD"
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

# ── B/C/D/E/F. every way this pre-flight must NOT block (this is how such a gate breaks a fleet) ─
reset_fixture "$PIN_OLD"                                                                # clean, behind
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "B: a CLEAN checkout behind the pin is not blocked (nothing to refuse)" \
                || fail "B: a clean checkout behind the pin was blocked (rc=$rc): $out"

reset_fixture "$PIN_NEW"; printf 'x\n' >> "$REPO/alpha.py"                             # dirty AT pin
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "C: a dirty checkout ALREADY AT THE PIN is not blocked (the hot-fix path)" \
                || fail "C: the hot-fix path was blocked: a dirty tree at the pin must pass (rc=$rc): $out"

reset_fixture "$PIN_OLD"; printf 'x\n' >> "$REPO/beta.py"                              # untouched path
out="$(pin_preflight "$REPO" "$(pinfile "$PIN_NEW")" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "D: a dirty path the pin does NOT touch is not blocked (it cannot refuse the switch)" \
                || fail "D: a dirty path the pin does not touch was blocked (a false block): $out"

reset_fixture "$PIN_OLD"; rmdir "$TMP/nopin" 2>/dev/null
out="$(pin_preflight "$REPO" "$TMP/nopin" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && ok "E: no pin record ⇒ nothing to grade (fresh box), never a refusal invented" \
                || fail "E: no pin record was refused (rc=$rc): $out"

# ── W1. the wiring exists in BOTH installers (catches a fix applied to one platform only) ───────
for f in pi-bootstrap/setup.sh pi-bootstrap/cell-install.sh; do
  grep -q 'pin_preflight ' "$ROOT/$f" \
    && ok "W1: $f runs the pre-flight" \
    || fail "W1: $f does not run the pre-flight — a dirty checkout would go unreported there"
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
# pre-flight call to its `exit 1`, is scanned for the banner at ANY indentation and in any quoting,
# because a mutation that re-adds it will not spell it the way the success path does.
pre="$(grep -n 'pin_preflight "' "$ROOT/pi-bootstrap/setup.sh" | head -1 | cut -d: -f1)"
ref="$(awk -v s="$pre" 'NR>s && /^[[:space:]]*exit 1$/ {print NR; exit}' "$ROOT/pi-bootstrap/setup.sh")"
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
echo "PASS: the dirty-checkout pre-flight refuses by name, before the farm-retirement check, and never reports success"
