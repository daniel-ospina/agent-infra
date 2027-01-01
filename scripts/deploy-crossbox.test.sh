#!/usr/bin/env bash
# deploy-crossbox.test.sh — regression contract for the seed announcement in scripts/deploy-crossbox.sh
# (agent-infra#2346, same root as #2041).
#
# WHAT IS PINNED:
#   A. the seed count is THIS run's copied/verified scripts, never an unfiltered count of $O (which
#      already holds files from earlier deploys);
#   B. a failed `cp` exits non-zero with a FATAL and prints no `seeded` line over a populated target;
#   C. a read/verification failure also fails closed with no `seeded` line.
#
# HERMETIC: a throwaway bare origin + clone under a temp dir; tmux and sleep are stubs on PATH so
# no live controller session is touched and no real delay is waited. Bash 3.2-safe.
# Run: bash scripts/deploy-crossbox.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CROSSBOX="${CROSSBOX_UNDER_TEST:-$HERE/deploy-crossbox.sh}"
[ -f "$CROSSBOX" ] || { echo "❌ missing $CROSSBOX"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "❌ deploy-crossbox.test.sh: git is required" >&2; exit 2; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }

T="$(mktemp -d "${TMPDIR:-/tmp}/deploy-crossbox-test.XXXXXX")" || exit 2
cleanup() { chmod -R u+rwX "$T" 2>/dev/null; rm -rf "$T" 2>/dev/null; }
trap cleanup EXIT

# ── shared stubs: tmux is RECORDED, never real; sleep is a no-op ───────────────────────────────
STUBS="$T/stubs"; mkdir -p "$STUBS"
printf '%s\n' '#!/usr/bin/env bash' \
  'printf "%s\n" "$*" >> "${CROSSBOX_TEST_DIR:-/dev/null}/tmux.log"' \
  'exit 0' > "$STUBS/tmux"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$STUBS/sleep"
chmod +x "$STUBS/tmux" "$STUBS/sleep" || { echo "❌ cannot chmod stubs in $STUBS" >&2; exit 2; }

# SAFETY PREFLIGHT: never let a non-executable stub fall through to the REAL tmux (which would
# kill live sessions). Refuse the whole suite if the recorded tmux stub does not win PATH lookup.
PRE_AT="$(PATH="$STUBS:$PATH" sh -c 'command -v tmux' 2>/dev/null)" || PRE_AT=""
PRE_SL="$(PATH="$STUBS:$PATH" sh -c 'command -v sleep' 2>/dev/null)" || PRE_SL=""
if [ "$PRE_AT" != "$STUBS/tmux" ] || [ "$PRE_SL" != "$STUBS/sleep" ]; then
  echo "  ⛔ REFUSING TO RUN: stub lookup failed (tmux=${PRE_AT:-none} sleep=${PRE_SL:-none}) — real tmux could run" >&2
  echo "  PASS=0 FAIL=0 (refused — nothing was run)" >&2
  exit 1
fi

# make_world <name> — bare origin + clone with a harness-shaped main; pre-seeds $O with 5 stale .sh.
make_world() {
  local d seed origin ai
  d="$T/$1"; seed="$d/seed"; origin="$d/origin.git"; ai="$d/cell-ai"
  mkdir -p "$d/bin" "$d/cell-home" "$d/O" || return 1
  git init --bare -q "$origin" || return 1
  git -C "$origin" symbolic-ref HEAD refs/heads/main || return 1
  git init -q "$seed" || return 1
  git -C "$seed" symbolic-ref HEAD refs/heads/main || return 1
  mkdir -p "$seed/scripts/orchestrator-harness" || return 1
  cp "$HERE/orchestrator-harness/repo-slug.sh" "$seed/scripts/orchestrator-harness/repo-slug.sh" || return 1
  printf '#!/usr/bin/env bash\n# claims\n' > "$seed/scripts/orchestrator-harness/claims.sh" || return 1
  printf '#!/usr/bin/env bash\n# test-claims\n' > "$seed/scripts/orchestrator-harness/test-claims.sh" || return 1
  printf '#!/usr/bin/env bash\n# refs/claims\n' > "$seed/scripts/orchestrator-harness/orch-loop.sh" || return 1
  printf '#!/usr/bin/env bash\n# extra harness script\n' > "$seed/scripts/orchestrator-harness/extra.sh" || return 1
  git -C "$seed" add . || return 1
  git -C "$seed" -c user.email=test@example.invalid -c user.name=Test commit -q -m init || return 1
  git -C "$seed" remote add origin "$origin" || return 1
  git -C "$seed" push -q origin main || return 1
  git clone -q "$origin" "$ai" || return 1
  [ "$(git -C "$ai" symbolic-ref --short HEAD 2>/dev/null)" = main ] || return 1
  local i=1
  while [ "$i" -le 5 ]; do
    printf '#!/usr/bin/env bash\n# stale target script %s\n' "$i" > "$d/O/stale$i.sh" || return 1
    i=$((i + 1))
  done
  return 0
}

run_crossbox() {
  local d="$T/$1"
  : > "$d/tmux.log"
  PATH="$d/bin:$STUBS:$PATH" CROSSBOX_TEST_DIR="$d" \
  AI="$d/cell-ai" CELL_HOME="$d/cell-home" O="$d/O" \
  REPO="$d/cell-ai" OR="owner/repo" SCOPE=broad MAX_LANES=3 \
  bash "$CROSSBOX" > "$d/out" 2>&1
}

echo "==> deploy-crossbox seed count (#2346) ($HERE)"
echo "    scratch: $T"

# ── A. count is this run's copies, not a pre-existing listing ──────────────────────────────────
if ! make_world a; then
  bad "A fixture failed"; echo "  PASS=$PASS FAIL=$FAIL"; exit 1
fi
D="$T/a"
run_crossbox a; RC=$?
[ "$RC" -eq 0 ] && ok "A0 the fixture deploy succeeds (rc=0)" \
  || bad "A0 fixture deploy exited $RC: $(tail -5 "$D/out")"
grep -q "seeded $D/O with 5 scripts copied from $D/cell-ai/scripts/orchestrator-harness (claims.sh present)" "$D/out" \
  && ok "A1 the seed line reports the 5 scripts THIS run copied, not the 10 then present in \$O" \
  || bad "A1 wrong seed line: $(grep -m1 'seeded ' "$D/out")"
grep -q 'with 10 scripts' "$D/out" \
  && bad "A1b the pre-existing target listing (10 scripts) was printed as this run's evidence" \
  || ok "A1b …and the 5 pre-existing target scripts did not inflate the count"
[ -f "$D/O/extra.sh" ] && cmp -s "$D/cell-ai/scripts/orchestrator-harness/extra.sh" "$D/O/extra.sh" \
  && ok "A1c the counted source script landed byte-identical in \$O" \
  || bad "A1c the counted script did not land in \$O"

# ── B. failed copy fails closed, no seeded line over the populated target ──────────────────────
if ! make_world b; then
  bad "B fixture failed"; echo "  PASS=$PASS FAIL=$FAIL"; exit 1
fi
D="$T/b"
printf '%s\n' '#!/usr/bin/env bash' 'exit 1' > "$D/bin/cp"; chmod +x "$D/bin/cp"
run_crossbox b; RC=$?
[ "$RC" -ne 0 ] && ok "B1 a failed seed copy exits non-zero (rc=$RC)" \
  || bad "B1 a failed seed copy exited 0"
grep -q 'FATAL: seed failed' "$D/out" \
  && ok "B1b the copy failure is LOUD and named" \
  || bad "B1b no FATAL seed-failed line: $(tail -3 "$D/out")"
grep -q 'seeded ' "$D/out" \
  && bad "B1c a failed seed still announced 'seeded' over the pre-existing target: $(grep -m1 'seeded ' "$D/out")" \
  || ok "B1c …and no 'seeded' line was printed over the populated target"
[ ! -f "$D/O/claims.sh" ] \
  && ok "B1d nothing was copied by the failing seed" \
  || bad "B1d a file landed despite cp failing"

# ── C. read/verification failure fails closed too ──────────────────────────────────────────────
if ! make_world c; then
  bad "C fixture failed"; echo "  PASS=$PASS FAIL=$FAIL"; exit 1
fi
D="$T/c"
printf '%s\n' '#!/usr/bin/env bash' 'exit 2' > "$D/bin/cmp"; chmod +x "$D/bin/cmp"
run_crossbox c; RC=$?
[ "$RC" -ne 0 ] && ok "C1 a read/verification failure exits non-zero (rc=$RC)" \
  || bad "C1 an unverifiable seed exited 0"
grep -q 'FATAL: seed verification failed' "$D/out" \
  && ok "C1b the verification failure is LOUD and named" \
  || bad "C1b no FATAL seed-verification line: $(tail -3 "$D/out")"
grep -q 'seeded ' "$D/out" \
  && bad "C1c an unverified seed still announced 'seeded': $(grep -m1 'seeded ' "$D/out")" \
  || ok "C1c …and no 'seeded' line was printed"

echo
echo "  PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
