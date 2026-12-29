#!/bin/bash
# shard: off runs in ci.yml's `drift-check` job and in pipeline-compliance.yml (both PR-triggered; no post-merge site, agent-infra#2610); a shard here would be a second run site (#2439)
# tests/materialize-agents/run.sh — #1027 suite for the AGENTS.md materialize gate.
#
# Covers the adversarial threat surface declared in #1027:
#   T1 required base heading absent            → exit 1
#   T2 base-owned paragraph deleted (heading survives) → drift reported, no plain ✅
#   T3 base-owned line modified                → drift reported
#   T4 repo-specific ADDITION                  → NOT drift (appended AND interleaved)
# plus the pipefail control, the marker-file path, the skip path, the hook-level
# case, the real-repo regression pin, the adversarial-anchor pin, the #1681
# process-problems rule pins, and the
# fail-closed MD026 heading pin with its own self-test.
#
# Fixtures are self-contained: each gets its own copy of the materializer under
# <fixture>/scripts/ so the read-only template resolution (physical script
# location first) picks up the fixture's own templates/AGENTS.base.md.
set -uo pipefail

ROOT="$(cd -P "$(dirname "$0")/../.." && pwd -P)"
MAT="$ROOT/scripts/materialize-agents.sh"
BASE="$ROOT/templates/AGENTS.base.md"
HOOK="$ROOT/scripts/check-agents-materialized.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
failures=0
pass() { echo "   ✅ $1"; }
fail() { echo "   ❌ $1"; failures=$((failures + 1)); }

# new_fixture <name> [--no-base]: make a dir with scripts/materialize-agents.sh
# and (unless --no-base) templates/AGENTS.base.md + AGENTS.md copied from the base.
new_fixture() {
  local d="$TMP/$1"; shift
  mkdir -p "$d/scripts"
  cp "$MAT" "$d/scripts/materialize-agents.sh"
  if [ "${1:-}" != "--no-base" ]; then
    mkdir -p "$d/templates"
    cp "$BASE" "$d/templates/AGENTS.base.md"
    cp "$BASE" "$d/AGENTS.md"
  else
    : > "$d/AGENTS.md"
  fi
  printf '%s' "$d"
}

# run_check <fixture-dir> [extra env...]: run the fixture's materializer --check.
run_check() {
  local d="$1"; shift
  ( cd "$d" && env "$@" bash "$d/scripts/materialize-agents.sh" --check "$d" 2>&1 )
}

echo "== materialize-agents suite (#1027) =="

# ── T1a: a required heading (`#### Hard Cap`) absent → exit 1 ───────────────
d="$(new_fixture t1a)"
grep -v '^#### Hard Cap$' "$BASE" > "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'MISSING: #### Hard Cap' <<<"$out"; then
  pass "T1a missing '#### Hard Cap' → exit 1"
else
  fail "T1a expected exit 1 + MISSING line (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── T1b: another required heading absent → exit 1 ───────────────────────────
d="$(new_fixture t1b)"
grep -v '^## Research Discipline$' "$BASE" > "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'MISSING: Research Discipline' <<<"$out"; then
  pass "T1b missing 'Research Discipline' → exit 1"
else
  fail "T1b expected exit 1 + MISSING line (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── T2: base-owned paragraph deleted, heading survives → drift, no plain ✅ ──
d="$(new_fixture t2)"
awk '/^#### Hard Cap$/{print; insec=1; next} insec && /^This is a \*\*runaway guard/{insec=0} !insec' "$BASE" > "$d/AGENTS.md"
# fallback if the awk pattern missed: drop the run-guard paragraph by line count
if cmp -s "$d/AGENTS.md" "$BASE"; then
  n=$(grep -n '^This is a \*\*runaway guard' "$BASE" | cut -d: -f1)
  sed "${n}d" "$BASE" > "$d/AGENTS.md"
fi
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'BASE-OWNED CONTENT DRIFTED' <<<"$out" && ! grep -q '^✅ ' <<<"$out"; then
  pass "T2 base-owned paragraph deleted → drift, no plain ✅ (exit 0)"
else
  fail "T2 expected drift + no ✅ (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── T3: a base-owned line modified → drift ──────────────────────────────────
d="$(new_fixture t3)"
sed 's/^## ⛔ DESIGN PRINCIPLE: Good > Easy$/## ⛔ DESIGN PRINCIPLE: Good > Cheap/' "$BASE" > "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'BASE-OWNED CONTENT DRIFTED' <<<"$out"; then
  pass "T3 base line modified → drift (exit 0)"
else
  fail "T3 expected drift (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── T4a: extra section appended → NOT drift (clean, compare ran) ─────────────
d="$(new_fixture t4a)"
{ cat "$BASE"; echo; echo '<!-- REPO-SPECIFIC (test): appended -->'; echo '## Repo Extra'; echo; echo 'content'; } > "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'all base lines present in order' <<<"$out" && ! grep -q 'DRIFTED' <<<"$out"; then
  pass "T4a appended extra → clean (exit 0)"
else
  fail "T4a expected clean (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── T4b: extra block spliced BETWEEN two base lines → NOT drift ─────────────
d="$(new_fixture t4b)"
awk '/^## ⛔ HARD RULE: Process Discipline$/{print "<!-- REPO-SPECIFIC (test): interleaved -->"; print "## Interleaved Extra"; print ""; print "spliced content"; print ""} {print}' "$BASE" > "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'all base lines present in order' <<<"$out" && ! grep -q 'DRIFTED' <<<"$out"; then
  pass "T4b interleaved extra → clean (exit 0)"
else
  fail "T4b expected clean (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── Reorder control: two base lines swapped → drift ─────────────────────────
d="$(new_fixture reorder)"
awk 'NR==1{a=$0} NR==2{print; print a; next} NR>2{print}' "$BASE" > "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'BASE-OWNED CONTENT DRIFTED' <<<"$out"; then
  pass "reorder → drift (exit 0)"
else
  fail "reorder expected drift (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── Identical files → clean; pipefail control (counter must not abort) ──────
d="$(new_fixture identical)"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'all base lines present in order' <<<"$out"; then
  pass "identical files → clean (pipefail control, exit 0)"
else
  fail "identical expected clean (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── Positive control: one base line removed → drift (counter is not vacuous) ─
d="$(new_fixture positive)"
sed '3d' "$BASE" > "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'BASE-OWNED CONTENT DRIFTED' <<<"$out"; then
  pass "positive control (one base line removed) → drift"
else
  fail "positive control expected drift (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── Marker-file path: head matches → clean; head modified → drift ───────────
d="$(new_fixture markerfile)"
{ cat "$BASE"; echo; echo '<!-- AGENTS-BASE-END -->'; echo; echo '## Repo Tail'; echo; echo 'tail'; } > "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'base head matches' <<<"$out"; then
  pass "marker file, head matches → clean"
else
  fail "marker-file clean expected (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi
sed 's/^## ⛔ DESIGN PRINCIPLE: Good > Easy$/## ⛔ DESIGN PRINCIPLE: Good > Cheap/' "$d/AGENTS.md" > "$d/AGENTS.md.tmp" && mv "$d/AGENTS.md.tmp" "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'BASE-OWNED CONTENT DRIFTED' <<<"$out" && ! grep -q '^✅ ' <<<"$out"; then
  pass "marker file, head modified → drift, no plain ✅"
else
  fail "marker-file drift expected (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── Skip path: template unresolvable → compare skipped, exit 0 ──────────────
d="$(new_fixture skip --no-base)"
cp "$BASE" "$d/AGENTS.md"   # content is fine, but there is no template to compare against
out="$(run_check "$d" AGENT_INFRA_PATH=)"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'content compare skipped' <<<"$out"; then
  pass "unresolvable template → compare skipped, exit 0"
else
  fail "skip path expected (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── Real-dir consumer with AGENT_INFRA_PATH set → compare runs via fallback ──
d="$(new_fixture envfallback --no-base)"
cp "$BASE" "$d/AGENTS.md"
out="$(run_check "$d" "AGENT_INFRA_PATH=$ROOT")"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'all base lines present in order' <<<"$out"; then
  pass "AGENT_INFRA_PATH fallback resolves the template → clean"
else
  fail "env fallback expected clean (rc=$rc)"; sed -n '1,6p' <<<"$out"
fi

# ── Hook-level: drift is surfaced as ⚠️, never a green 'passed' ─────────────
# `git init` is blocked by the local hub-state gate; print a visible SKIP in that
# case (the case runs in CI, where git works).
GITOK=0
if ( cd "$TMP" && git init -q hookrepo 2>/dev/null ); then GITOK=1; fi
if [ "$GITOK" -eq 1 ]; then
  h="$TMP/hookrepo"
  mkdir -p "$h/templates" "$h/scripts"
  cp "$BASE" "$h/templates/AGENTS.base.md"
  cp "$HOOK" "$h/scripts/check-agents-materialized.sh"
  cp "$MAT" "$h/scripts/materialize-agents.sh"
  grep -v '^#### Hard Cap$' "$BASE" > "$h/AGENTS.md"
  hout="$( cd "$h" && git add AGENTS.md >/dev/null 2>&1; env AGENT_INFRA_PATH="$h" bash scripts/check-agents-materialized.sh 2>&1 )"; hrc=$?
  if [ "$hrc" -eq 1 ] && grep -q 'STUB' <<<"$hout"; then
    pass "hook: missing required heading → STUB block (exit 1)"
  else
    fail "hook STUB expected (rc=$hrc)"; sed -n '1,8p' <<<"$hout"
  fi
  # drift (not a missing heading) → hook must not print a green 'passed'
  cp "$BASE" "$h/AGENTS.md"
  sed -i.bak 's/^## ⛔ DESIGN PRINCIPLE: Good > Easy$/## ⛔ DESIGN PRINCIPLE: Good > Cheap/' "$h/AGENTS.md"; rm -f "$h/AGENTS.md.bak"
  hout="$( cd "$h" && git add AGENTS.md >/dev/null 2>&1; env AGENT_INFRA_PATH="$h" bash scripts/check-agents-materialized.sh 2>&1 )"; hrc=$?
  if [ "$hrc" -eq 0 ] && grep -q 'DRIFTED' <<<"$hout" && ! grep -q '✅ AGENTS.md materialization gate: passed' <<<"$hout"; then
    pass "hook: content drift → ⚠️ DRIFTED, no green 'passed' (exit 0)"
  else
    fail "hook drift expected (rc=$hrc)"; sed -n '1,8p' <<<"$hout"
  fi
  # the hook's SKIP branch (no resolvable template) must not print a bare green
  h2="$TMP/hookskip"; mkdir -p "$h2/scripts"
  cp "$HOOK" "$h2/scripts/check-agents-materialized.sh"
  cp "$MAT" "$h2/scripts/materialize-agents.sh"
  cp "$BASE" "$h2/AGENTS.md"
  hout="$( cd "$h2" && git init -q . >/dev/null 2>&1; git add AGENTS.md >/dev/null 2>&1; env AGENT_INFRA_PATH= bash scripts/check-agents-materialized.sh 2>&1 )"; hrc=$?
  if [ "$hrc" -eq 0 ] && grep -q 'HEADINGS ONLY' <<<"$hout" && ! grep -q '✅ AGENTS.md materialization gate: passed' <<<"$hout"; then
    pass "hook: comparison skipped → 'HEADINGS ONLY', no green 'passed' (exit 0)"
  else
    fail "hook skip expected (rc=$hrc)"; sed -n '1,8p' <<<"$hout"
  fi
else
  echo "   ⏭️  SKIP hook-level case: \`git init\` blocked locally (hub-state gate); runs in CI"
fi

# ── NUL/binary-mode control (#1027 adversarial review): a NUL byte made GNU
# diff switch to binary mode and emit zero `^<` lines, so a file with base-owned
# content deleted printed the CLEAN line. The compare now passes `--text`; this
# case fails without that flag.
d="$(new_fixture nulbyte)"
python3 -c "
import sys
ls = open(sys.argv[1], 'rb').read().split(b'\n')
del ls[20:30]
open(sys.argv[2], 'wb').write(b'\x00' + b'\n'.join(ls))
" "$BASE" "$d/AGENTS.md"
out="$(run_check "$d")"; rc=$?
case "$out" in
  *'BASE-OWNED CONTENT DRIFTED'*)
    if [ "$rc" -eq 0 ] && ! grep -q '^✅ ' <<<"$out"; then
      pass "NUL/binary-mode file with base lines deleted → drift (not a clean ✅)"
    else
      fail "NUL case: drift reported but rc=$rc or a plain ✅ was printed"
    fi ;;
  *)
    fail "NUL case: binary-mode comparison degraded to a non-drift result (rc=$rc)"; sed -n '1,4p' <<<"$out" ;;
esac

# ── Required-heading list ↔ base agreement. The materializer's list carries the
# claim "keep this list in sync with tests/materialize-agents/run.sh"; this is
# the assertion that makes it true. Without it a legitimate base REWORD passes
# agent-infra's own CI while every consumer's --check starts exiting 1 (STUB).
markers="$(sed -n '/for marker in/,/; do$/p' "$MAT" \
  | grep -v 'for marker in' \
  | sed -e 's/^[[:space:]]*//' -e 's/^"//' \
        -e 's/"[[:space:]]*\\\{0,1\}[[:space:]]*; do[[:space:]]*$//' \
        -e 's/"[[:space:]]*\\\{0,1\}[[:space:]]*$//')"
nmarkers="$(printf '%s\n' "$markers" | grep -c . || true)"
if [ "${nmarkers:-0}" -eq 9 ]; then
  pass "materializer declares exactly 9 required headings"
else
  fail "materializer declares ${nmarkers:-0} required headings (expected 9)"
fi
bad=0
while IFS= read -r m; do
  [ -n "$m" ] || continue
  grep -qF -- "$m" "$BASE" || { fail "required heading not present in the base: '$m'"; bad=1; }
done <<<"$markers"
# Gate the agreement line on the COUNT as well: if the extraction above yields
# nothing, `bad` stays 0 and this line would print a green "all 9 headings exist"
# for a check that examined no headings (found in review).
if [ "$bad" -eq 0 ] && [ "${nmarkers:-0}" -eq 9 ]; then
  pass "all 9 required headings exist verbatim in templates/AGENTS.base.md"
else
  fail "heading-vs-base agreement not established (${nmarkers:-0} markers extracted, bad=$bad)"
fi

# ── Hook skip path must state that the comparison did not run (#1027 review).
# NOTE: this asserts the MATERIALIZER's skip wording; the hook's own skip branch is
# asserted in the git-fixture block below (a case named for a branch it does not
# execute pins nothing — #991).
d="$(new_fixture mat-skip --no-base)"
cp "$BASE" "$d/AGENTS.md"
out="$(run_check "$d" AGENT_INFRA_PATH=)"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'content compare skipped' <<<"$out"; then
  pass "materializer skip path states the comparison did not run (no bare green)"
else
  fail "materializer skip path: expected the explicit 'content compare skipped' wording (rc=$rc)"
fi

# ── Unreadable / empty base template must NOT read as clean (#1027 cycle 2).
# Both hand `diff` an empty left operand: it exits 1 with only `>` lines, so
# neither the rc-2 arm nor the no-`<>`-line arm fires and BASE_ONLY reads 0.
# Reproduced before the fix: a file with a base-owned line deleted printed the
# CLEAN line when the template was unreadable or empty.
for mode in unreadable empty; do
  d="$(new_fixture "tmpl-$mode")"
  grep -v '^When choosing between two approaches, prefer the one that produces' "$BASE" > "$d/AGENTS.md"
  if [ "$mode" = "unreadable" ]; then
    chmod 000 "$d/templates/AGENTS.base.md"
  else
    : > "$d/templates/AGENTS.base.md"
  fi
  out="$(run_check "$d")"; rc=$?
  chmod 644 "$d/templates/AGENTS.base.md" 2>/dev/null || true
  if [ "$rc" -eq 0 ] && grep -q 'compare could not run' <<<"$out" && ! grep -q 'all base lines present in order' <<<"$out"; then
    pass "$mode base template → compare could not run (not a clean ✅)"
  else
    fail "$mode base template: expected a degraded ⚠️, not the clean line (rc=$rc)"; sed -n '1,4p' <<<"$out"
  fi
done

# ── Real-repo regression pin: base is a line-subsequence of AGENTS.md.
# diff's own status is captured, so a `diff` internal failure (rc 2, e.g. an
# unreadable file) FAILS here instead of being swallowed into "no drift".
if DIFF_OUT=$(diff --text "$BASE" "$ROOT/AGENTS.md"); then
  drc=0
else
  drc=$?
fi
if [ "$drc" -eq 2 ]; then
  fail "real-repo pin: diff exited 2 (internal error) — cannot verify the pin"
else
  cnt="$(grep -c '^<' <<<"$DIFF_OUT" || true)"
  if [ "${cnt:-0}" -eq 0 ]; then
    pass "real-repo pin: every base line present in AGENTS.md, in order"
  else
    fail "real-repo pin: ${cnt} base line(s) missing/modified in AGENTS.md"
    grep '^<' <<<"$DIFF_OUT" | sed -n '1,10p'
  fi
fi

# ── #5016 pin: ONE single-source owner-question/reminder/native-pin+unpin policy fits
# inside the first 16 KiB so Codex's 32 KiB project_doc_max_bytes default never truncates it,
# and the old duplicate verbose paragraph is removed.
if python3 - "$BASE" "$ROOT/AGENTS.md" <<'PY'
import sys
required = (
    "owner_question",
    "submit_brief",
    "remind",
    "t3_thread_organize",
    "native_action_required",
    "transitioned_pending_native_unpin",
)
for path in sys.argv[1:]:
    raw = open(path, "rb").read()
    head = raw[:16384].decode("utf-8", errors="replace")
    full = raw.decode("utf-8", errors="replace")
    missing = [tok for tok in required if tok not in head]
    if missing:
        print(f"MISSING in first 16 KiB of {path}: {missing}", file=sys.stderr)
        sys.exit(1)
    if "BEFORE SURFACING A USER QUESTION" in full:
        print(f"DUPLICATE legacy owner-question block still present in {path}", file=sys.stderr)
        sys.exit(1)
PY
then
  pass "first 16 KiB of templates/AGENTS.base.md and AGENTS.md holds single-source owner-question policy incl. unpin symmetry (#5016)"
else
  fail "templates/AGENTS.base.md or AGENTS.md failed single-source <16 KiB owner-question pin (#5016)"
fi

# Isolated consumer survival test: stale materialized AGENTS.md -> --merge -> --check + hook gate.
CONSUMER_5016="$TMP/consumer-5016"
mkdir -p "$CONSUMER_5016"
{
  printf '# Old Base\n\nStale pre-5016 base content.\n\n'
  printf '%s\n' '<!-- AGENTS-BASE-END -->'
  printf '\n## Repo-Specific Tail\n\nKeep this synthetic consumer tail verbatim.\n'
} > "$CONSUMER_5016/AGENTS.md"
bash "$MAT" --merge "$CONSUMER_5016" >/dev/null
CHK_5016="$(bash "$MAT" --check "$CONSUMER_5016" 2>&1)"
CHK_5016_RC=$?
if [ "$CHK_5016_RC" -eq 0 ] \
   && ! grep -q 'BASE-OWNED CONTENT DRIFTED' <<<"$CHK_5016" \
   && grep -qF 'Keep this synthetic consumer tail verbatim.' "$CONSUMER_5016/AGENTS.md" \
   && python3 - "$CONSUMER_5016/AGENTS.md" <<'PY'
import sys
head = open(sys.argv[1], "rb").read(16384).decode("utf-8", errors="replace")
full = open(sys.argv[1], "r", encoding="utf-8").read()
assert all(k in head for k in ("owner_question", "submit_brief", "remind", "t3_thread_organize", "native_action_required", "transitioned_pending_native_unpin"))
assert "BEFORE SURFACING A USER QUESTION" not in full
PY
then
  (
    cd "$CONSUMER_5016"
    git init -q
    git add AGENTS.md
    GATE_OUT="$(bash "$ROOT/scripts/check-agents-materialized.sh" 2>&1)"
    grep -q 'materialization gate: passed' <<<"$GATE_OUT"
  ) && pass "isolated consumer --merge preserves tail, passes --check + hook gate, and keeps single-source policy <16 KiB (#5016)" \
    || fail "isolated consumer hook gate did not report passed (#5016)"
else
  fail "isolated consumer --merge/--check survival check failed (#5016): $CHK_5016"
fi

# ── Harness-owned PR review & merge rule pin (#4918) ───────────────────────
# Both surfaces must carry the rule: in a harness-watched repo, open non-draft
# PRs are reviewed/repaired/merged by the harness, so interactive sessions hand
# off instead of duplicating review or babysitting CI.
for f in "$ROOT/AGENTS.md" "$BASE"; do
  if grep -qF 'Harness-owned PR review & merge' "$f" \
     && grep -qF 'auto_merge_conditions' "$f" \
     && grep -qF -- '--draft' "$f" \
     && grep -qF 'orchestrator:fleet_census' "$f"; then
    pass "harness-owned PR review & merge rule present in ${f#"$ROOT"/}"
  else
    fail "harness-owned PR review & merge rule missing from ${f#"$ROOT"/}"
  fi
done

# ── Unified propagation: agent-infra update refreshes materialized AGENTS.md ──
# The one propagation path (sync -> agent-infra update) must refresh the
# base-owned head via materialize-agents.sh --merge while preserving the repo
# tail, leave marker-less legacy files untouched for curated --new migration,
# and refuse rather than drop a tail-less file.
CLI="$ROOT/bin/agent-infra.js"
upd_home="$TMP/update-home"; mkdir -p "$upd_home"
cons="$TMP/update-consumer"; mkdir -p "$cons"
{ grep -v '^## ⛔ DESIGN PRINCIPLE: Good > Easy$' "$BASE"; echo; echo '<!-- AGENTS-BASE-END -->'; echo; echo '## Repo Tail'; echo; echo 'tail-marker-content'; } > "$cons/AGENTS.md"
out="$( cd "$cons" && HOME="$upd_home" AGENT_INFRA_PATH="$ROOT" node "$CLI" update 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q 'base head refreshed' <<<"$out" \
   && bash "$ROOT/scripts/materialize-agents.sh" --check "$cons" 2>&1 | grep -q 'base head matches' \
   && grep -qF 'tail-marker-content' "$cons/AGENTS.md"; then
  pass "update refreshes a marker-bearing AGENTS.md base head and preserves the tail"
else
  fail "update AGENTS.md base-head refresh expected (rc=$rc)"; sed -n '1,8p' <<<"$out"
fi

legacy="$TMP/update-legacy"; mkdir -p "$legacy"
printf '# legacy AGENTS\n\nrepo-owned content\n' > "$legacy/AGENTS.md"
before="$(cat "$legacy/AGENTS.md")"
out="$( cd "$legacy" && HOME="$upd_home" AGENT_INFRA_PATH="$ROOT" node "$CLI" update 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q 'no AGENTS-BASE-END marker' <<<"$out" \
   && [ "$(cat "$legacy/AGENTS.md")" = "$before" ]; then
  pass "update preserves a marker-less legacy AGENTS.md (no automatic overwrite)"
else
  fail "legacy AGENTS.md preservation expected (rc=$rc)"; sed -n '1,8p' <<<"$out"
fi

tailless="$TMP/update-tailless"; mkdir -p "$tailless"
{ cat "$BASE"; echo; echo '<!-- AGENTS-BASE-END -->'; } > "$tailless/AGENTS.md"
before="$(cat "$tailless/AGENTS.md")"
out="$( cd "$tailless" && HOME="$upd_home" AGENT_INFRA_PATH="$ROOT" node "$CLI" update 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q 'base-head refresh refused' <<<"$out" \
   && [ "$(cat "$tailless/AGENTS.md")" = "$before" ]; then
  pass "update refuses a tail-less marker file and preserves it"
else
  fail "tail-less AGENTS.md refusal expected (rc=$rc)"; sed -n '1,8p' <<<"$out"
fi

# ── Creation paths write the materialized shape (init + update) ─────────────
# A file the tool creates must carry the marker + a non-empty tail so the next
# update refreshes its base head instead of treating its own output as legacy.
for label in init update; do
  fresh="$TMP/create-$label"; mkdir -p "$fresh"
  if [ "$label" = init ]; then
    out="$( cd "$fresh" && HOME="$upd_home" AGENT_INFRA_PATH="$ROOT" node "$CLI" init "$fresh" 2>&1 )"; rc=$?
  else
    out="$( cd "$fresh" && HOME="$upd_home" AGENT_INFRA_PATH="$ROOT" node "$CLI" update 2>&1 )"; rc=$?
  fi
  if [ "$rc" -eq 0 ] \
     && grep -qF '<!-- AGENTS-BASE-END -->' "$fresh/AGENTS.md" \
     && bash "$ROOT/scripts/materialize-agents.sh" --check "$fresh" 2>&1 | grep -q 'base head matches'; then
    pass "$label creating AGENTS.md writes a materialized base + marker + tail"
  else
    fail "$label-created AGENTS.md not materialized (rc=$rc)"; sed -n '1,8p' <<<"$out"
    continue
  fi
  sed -i.bak '/^## ⛔ DESIGN PRINCIPLE: Good > Easy$/d' "$fresh/AGENTS.md"; rm -f "$fresh/AGENTS.md.bak"
  out="$( cd "$fresh" && HOME="$upd_home" AGENT_INFRA_PATH="$ROOT" node "$CLI" update 2>&1 )"; rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -q 'base head refreshed' <<<"$out" \
     && bash "$ROOT/scripts/materialize-agents.sh" --check "$fresh" 2>&1 | grep -q 'base head matches' \
     && grep -qF '## Repo-Specific Conventions' "$fresh/AGENTS.md"; then
    pass "$label-created AGENTS.md refreshes its base head on next update with tail preserved"
  else
    fail "$label-created AGENTS.md refresh expected (rc=$rc)"; sed -n '1,8p' <<<"$out"
  fi
done

# ── Adversarial-anchor pin: exactly one anchor per AGENTS surface ───────────
for f in "$ROOT/AGENTS.md" "$BASE"; do
  n="$(grep -c 'adversarial-bound: cap=2' "$f" || true)"
  if [ "${n:-0}" -eq 1 ]; then pass "anchor ×1 in ${f#"$ROOT"/}"; else fail "anchor count ${n} in ${f#"$ROOT"/}"; fi
done

# ── Filing-prose cross-reference pin (#1461): the symptom check ("do NOT file
# a peer") and `## File Pre-Existing Bugs` ("file a GitHub issue for it") govern
# one input — a pre-existing bug that is a symptom — and would otherwise give
# opposite instructions. The carve-out must live at the point of the mandate,
# in every AGENTS surface. The base⊆AGENTS.md pin above checks line preservation
# only; it cannot tell that this acknowledgement was dropped from both files at
# once, so this pin is the non-vacuous half.
FILING_CARVE_OUT='**Unless the symptom check above shows it is a symptom of an existing issue**'
for f in "$ROOT/AGENTS.md" "$BASE"; do
  if grep -qF "$FILING_CARVE_OUT" "$f"; then
    pass "filing-prose carve-out present in ${f#"$ROOT"/}"
  else
    fail "filing-prose carve-out missing in ${f#"$ROOT"/} — File Pre-Existing Bugs no longer reconciles with the symptom check"
  fi
done

# ── Process-problems rule pins (agent-infra#1681 review) ───────────────────
# Two defects were found in the new "Process Problems" / owner-approval text:
#   R1  the "Unsure which diff was approved" branch resolved to *applying* the
#       diff, while the branch beside it said a diff that changed since approval
#       "needs approving". On an owner-gated artifact (/AGENTS.md is
#       CODEOWNERS-owned; the subsection's own incident is an owner-gated
#       docs/ONTOLOGY.md) that is an unauthorized-write path reachable merely by
#       asserting uncertainty — a fail-open, category A by the
#       Product-Over-Process falsifier ("can an agent DEFEAT it?"). Invariant:
#       uncertainty resolves to a CONFIRMATION, and the branch carries no
#       unconditional apply directive nor a clause foreclosing the ask.
#   R2  the section cross-referenced the contradiction test as "above" while the
#       test is defined BELOW, in USER QUESTIONS PROTOCOL; the file's own
#       convention for a forward reference is explicit about direction.
#
# BOTH ARMS ARE FAIL-CLOSED ALLOW-LISTS. The first version of R1 enforced the
# apply half with a 3-phrase deny-list (`and apply|apply that|never by stopping`)
# and the ask half with a polarity-blind substring (`confirm`); #1681's review
# then proved it false-PASSed a reworded re-introduction of the very path it
# guards — `confirm the diff … then apply it`, and `apply …; the confirmation
# never gates the write`. A deny-list of a rule's WORDING lags the rule; the
# same lesson the MD026 pin records further down (an allow-list cannot, since
# anything unrecognised is reported). R1 therefore reports unless the branch
# BOTH asks for the one-line confirmation AND negates the write: the ask arm
# fires alone on a branch that only negates, the negation arm fires alone on a
# branch that only asks (a bare `confirm`).
#
# R2 was anchored to the exact section H1, so renaming that heading emptied its
# `sed` range and silently disabled the arm; it is now anchored to the SENTENCE
# carrying the cross-reference (heading-agnostic) and fails closed when that
# sentence cannot be located. R2 must stay paragraph-scoped: a whole-file scan
# would false-flag the legitimate `contradiction test above` inside USER
# QUESTIONS PROTOCOL (AGENTS.md:160), which IS above its own text.
#
# R1 IS SECTION-SCOPED, NOT PARAGRAPH-SCOPED. Its first version extracted the
# uncertainty branch as the range from the `**Unsure which diff was approved**`
# line to the first blank line, so a write-on-uncertainty directive reworded
# into the PARAGRAPH IMMEDIATELY AFTER it was never scanned. #1681's third review
# reproduced that end to end — `If you are unsure, apply the diff you believe was
# approved and note it afterwards; a one-line confirmation can follow later.`
# inserted after the branch left both shipped surfaces reporting clean, while the
# text again authorized a write on self-asserted uncertainty. R1 now scans the
# WHOLE ENCLOSING `## HARD RULE: Process Problems…` SECTION — H2 heading → next
# H2 heading (or EOF), never a `---`, so a `---` inserted inside cannot truncate
# it — falling back to the H3 subsection, then to the marker→EOF region, never a
# skip: the ask and the write negation must appear in the branch, and NO
# un-negated write directive may survive anywhere in the section. #1681's fifth
# review proved the H3 scope still let a directive in the paragraph ABOVE the H3
# escape (the `What this does NOT cover` paragraph of the same rule), so the H2
# is the scope.
#
# THE SWEEP IS AN EXACT-CLAUSE ALLOW-LIST, NOT A WORDING STRIP-LIST. The first
# section-scoped version deleted BROAD SUBSTRINGS before looking — `s/to apply//g`
# blanked `to apply` everywhere, and `grep -oE 'apply'` was case-sensitive — so
# #1681's fourth review proved it false-PASSed three rewords that re-authorized
# the write: `you may proceed to apply the diff…`, `decide to apply the diff…`
# and `you may APPLY the diff…` all reported clean, on both shipped surfaces.
# The removals are now anchored to the exact legitimate clauses they mean to
# exempt (the opening rule, the affirmative `**Yes**` branch, `**The test to
# apply:**`, and the three non-directive uses that ship in the paragraph
# explaining the rule), the subsection is lower-cased first so `APPLY` cannot
# hide, and a negated clause is stripped at the verb only. Every surviving
# `apply`-family token is therefore a finding: a reworded directive that matches
# no allow-listed clause trips the pin — the cheap false-flag direction below.
#
# THE HEADING IS SWEPT, NOT DROPPED. The first section-scoped version removed the
# heading line with `grep -v '^### .*owner-APPROVED diff is yours to APPLY'`, so a
# write-on-uncertainty directive APPENDED TO THE HEADING was never scanned; the
# predicate calls that a regression against its predecessor, which swept the
# heading because it swept the whole subsection. Only the frozen heading clause is
# removed now, line-anchored and applied after lower-casing, so anything appended
# to the heading still reaches the sweep.
#
# A NON-apply VERB IS STILL A WRITE. The sweep reports only apply-family tokens, so
# `go ahead and make the change anyway` re-instated the unauthorized-write path and
# passed clean — #1681's fifth review reproduced it inside the branch the ask and
# negation arms scan. A second, SECTION-WIDE arm therefore reports any
# write-imperative verb family (`proceed|go ahead|land|make|edit|write|commit|
# adopt|carry out|implement|push|merge`) anywhere in the section, after removing
# the shipped NON-directive uses first (the two `write` nouns, `edit this file`,
# `make the gate re-verify`). This is deliberately over-blocking: an unrecognised
# reword is a finding, the cheap direction, not a silent pass.
#
# These are word pins, so a legitimate REWORD still trips them. That is the cheap
# direction here (a false flag is caught by whoever edits the text) — widen the
# predicate rather than delete the arm, exactly as with the MD026 pin. Each RED
# fixture is the PRE-FIX text (or the reworded false-PASS the review reproduced),
# so the pin is non-vacuous; the GREEN fixtures are post-fix controls.
#
# DECLARED RESIDUALS, both in the widening direction when falsified:
#   * the write-imperative verb family is a fixed list, so a directive phrased
#     with a verb OUTSIDE it (`enact the change`) is not reported — widen the
#     family in `nonapply` when one is found, do not narrow it to the verbs
#     already listed;
#   * the sweep removes only the allow-listed clauses that SHIP, so any new
#     legitimate non-directive use of an apply verb must be added as an exact
#     clause removal (it will first appear as a false flag, the cheap direction).
rule_scan() {  # <file> → one finding per line on stdout
  local f="$1" findings="" br ref sec plain sweep residual nonapply

  # R2: the sentence carrying the reopen cross-reference. Heading-agnostic and
  # fail-closed — an unlocatable sentence is a finding, not a skip.
  ref="$(awk '/recorded decision is a \*\*reopen\*\*/{f=1} f{print} f && /^$/ {exit}' "$f" | tr '\n' ' ')"
  if [ -z "$ref" ]; then
    findings+="R2: no 'recorded decision is a reopen' cross-reference found — its direction cannot be established"$'\n'
  elif ! grep -Eq 'contradiction test below|contradiction test in USER QUESTIONS PROTOCOL' <<<"$ref"; then
    findings+="R2: the reopen cross-reference does not point at the contradiction test 'below' (got: $(grep -oE 'contradiction test (above|below|in USER QUESTIONS PROTOCOL)' <<<"$ref" || true))"$'\n'
  fi

  # R1: the owner-approval SUBSECTION, failed closed on the positive shape.
  #
  # SCOPE IS THE ENCLOSING `## HARD RULE: Process Problems…` SECTION, not the H3.
  # The H3 scope let a write-on-uncertainty directive in the paragraph ABOVE the
  # H3 (the `What this does NOT cover` paragraph of the same rule) escape the
  # sweep entirely — #1681's fifth review reproduced it on the shipped surface.
  # The section runs from that H2 heading to the NEXT H2 heading (or EOF), never
  # to a `---`, so a `---` inserted inside the section cannot truncate it. Without
  # the H2 heading the scope falls back to the H3 subsection, then to the
  # marker→EOF region — still fail-closed, never a skip — and when none is present
  # R1 reports rather than passes.
  sec="$(awk '/^## .*HARD RULE: Process Problems/{f=1; print; next} f && /^## /{exit} f{print}' "$f")"
  if [ -z "$sec" ]; then
    sec="$(awk '/^### .*owner-APPROVED diff is yours to APPLY/{f=1} f{print} f && /^---$/ {exit}' "$f")"
  fi
  if [ -z "$sec" ]; then
    sec="$(awk '/\*\*Unsure which diff was approved\*\*/{f=1} f{print}' "$f")"
  fi
  if [ -z "$sec" ]; then
    findings+="R1: no owner-APPROVED-diff subsection and no 'Unsure which diff was approved' branch found — the uncertainty rule cannot be established"$'\n'
  else
    plain="$(printf '%s' "$sec" | tr '\n' ' ')"
    if ! grep -qF 'Unsure which diff was approved' <<<"$plain"; then
      findings+="R1: the owner-approval subsection carries no 'Unsure which diff was approved' branch — the uncertainty rule cannot be established"$'\n'
    else
      br="$(sed -E 's/^.*[*][*]Unsure which diff was approved[*][*]//' <<<"$plain")"
      grep -q 'ask for the one-line confirmation' <<<"$br" \
        || findings+="R1: the uncertainty branch does not ask for the one-line confirmation before writing"$'\n'
      grep -q 'never apply' <<<"$br" \
        || findings+="R1: the uncertainty branch carries no negation of the write — a bare 'confirm' does not gate it"$'\n'
    fi
    # Section-scoped apply-family sweep. Remove ONLY the exact allow-listed
    # clauses (never a bare `to apply` / `applying` substring, which is what let
    # `may proceed to apply` and `may APPLY` pass), lower-case first so a
    # capitalised directive cannot hide, and report any surviving apply-family
    # token. The heading line is NOT dropped — a whole-line
    # `grep -v '^### .*APPLY'` let a directive APPENDED TO THE HEADING escape the
    # sweep (#1681's fifth review, a regression against the previous predicate);
    # only its frozen clause is removed, line-anchored, so anything appended is
    # still swept. Fail-closed: an unrecognised reword of an allow-listed clause
    # trips this, which the comment above declares the cheap direction.
    sweep="$(
      printf '%s' "$sec" \
        | tr 'A-Z' 'a-z' \
        | sed -E 's/^### .*owner-approved diff is yours to apply//' \
        | tr '\n' ' '
    )"
    residual="$(
      printf '%s' "$sweep" \
        | sed -E \
            -e 's/[*][*]when the owner approves the content of an exact change, apply it[.][*][*]//' \
            -e 's/[*][*]yes[*][*][^*]*apply it, and do not ask again[.]//' \
            -e 's/[*][*]the test to apply:[*][*]//' \
            -e 's/(never|do not|don.t|cannot|can not) apply//g' \
            -e 's/declines to apply an approved diff//g' \
            -e 's/applying a diff the owner has approved//g' \
            -e 's/once applied//g' \
        | grep -m1 -oE 'appl(y|ying|ies|ied|ication)' || true
    )"
    if [ -n "$residual" ]; then
      findings+="R1: the owner-approval section carries an un-negated write directive outside the affirmative 'Yes' branch — a write-on-uncertainty reworded into a neighbouring paragraph is not gated by a confirmation"$'\n'
    fi
    # NON-apply WRITE VERBS ARE STILL WRITES. A write-on-uncertainty directive
    # need not use the word `apply` — `go ahead and make the change anyway`
    # re-instates the same path and escaped the apply-family sweep (#1681's fifth
    # review reproduced it). The section is swept for a write-imperative verb
    # family too; only the shipped NON-directive uses are removed first (the two
    # `write` nouns, `edit this file`, `make the gate re-verify`). Fail-closed: an
    # unrecognised reword is a finding — the cheap direction above.
    nonapply="$(
      printf '%s' "$sweep" \
        | sed -E \
            -e 's/make the gate re-verify[^.]*//g' \
            -e 's/edit this file//g' \
            -e 's/is what authorizes the write//g' \
            -e 's/never to a write//g' \
        | grep -oE '\b(proceed|go ahead|land|make|edit|write|commit|adopt|carry out|implement|push|merge)\b' | head -1 || true
    )"
    if [ -n "$nonapply" ]; then
      findings+="R1: the owner-approval section carries a write directive that uses no apply-family verb — the non-apply verb '$nonapply' is not gated by a confirmation"$'\n'
    fi
  fi
  printf '%s' "$findings"
}

# Each fixture body is written with a TOP-LEVEL heredoc into `$TMP/rule-<name>.md`,
# never with `$( … <<'EOF' … )`.
#
# ⛔ WHY (measured, #1681 review P1): bash 3.2.57 — `/bin/bash` on macOS, the
# interpreter this fleet runs — mis-parses a QUOTED heredoc inside a command
# substitution whose BODY contains an apostrophe. It swallows everything from
# the apostrophe to the end of the chunk, so the file parses as
# `bad substitution`, every later fixture is never written, and the R1/R2
# controls below silently do not execute. The suite was GREEN in CI
# (ubuntu/bash 5) and RED here — 44 checks instead of 58, one ❌ and a
# `bad substitution` on stderr. A top-level heredoc is not a command
# substitution, so the parse is identical on bash 3.2 and bash 5.
#
# Two apostrophe-free fixtures happened to parse; that is luck, not a rule, so
# every fixture in this file uses the same shape.
#
# rule_fixture() (the old `cat`-on-stdin helper) is DELETED with this change:
# its only call shape WAS the broken one, and leaving it would re-invite it.
rule_expect() {  # <file> hits|clean <label>
  local f="$1" want="$2" label="$3" hits
  hits="$(rule_scan "$f")"
  if [ "$want" = hits ]; then
    if [ -n "$hits" ]; then pass "rule pin: $label → flagged"
    else fail "rule pin: $label → NOT flagged (false PASS)"; fi
  else
    if [ -z "$hits" ]; then pass "rule pin: $label → clean"
    else fail "rule pin: $label → flagged: $(head -1 <<<"$hits")"; fi
  fi
}

# RED: the pre-fix uncertainty branch (commit 2341d76bd) — applies on uncertainty.
cat > "$TMP/rule-red-unsure-apply.md" <<'EOF'
**The test to apply:** *has the owner approved the content of this exact change?* **Yes** → apply it,
and do not ask again. **No, or the diff changed since approval** → it is a new decision and needs
approving. **Unsure which diff was approved** → state the diff you believe is approved and apply
that; this question is answered by *naming the diff*, never by stopping.
EOF
rule_expect "$TMP/rule-red-unsure-apply.md" hits "pre-fix uncertainty branch resolves to applying"

# GREEN control: the post-fix uncertainty branch must NOT be flagged.
cat > "$TMP/rule-green-unsure-confirm.md" <<'EOF'
Reversing a recorded decision is a **reopen**: argue it in the decision's own home, per the contradiction test below.

approving. **Unsure which diff was approved** → **state that exact diff and ask for the one-line
confirmation**; the *confirmation* is what authorizes the write, so never apply on the strength of
your own reading of what was approved — and never merely wait in silence.
EOF
rule_expect "$TMP/rule-green-unsure-confirm.md" clean "post-fix uncertainty branch requires a confirmation"

# RED, isolated to R1: the reworded false-PASS #1681's review reproduced — it keeps
# the word 'confirm' while still directing the write, which the old deny-list missed
# and the old polarity-blind `grep -qi confirm` accepted. The cross-reference is clean
# so the assertion names the R1 arms.
cat > "$TMP/rule-red-reworded-apply.md" <<'EOF'
Reversing a recorded decision is a **reopen**: per the contradiction test below.

**Unsure which diff was approved** → apply the diff you believe was approved and confirm it
afterwards in the same comment; the confirmation never gates the write.
EOF
r1_reword_red="$TMP/rule-red-reworded-apply.md"
r1_reword_hits="$(rule_scan "$r1_reword_red")"
if grep -q '^R1' <<<"$r1_reword_hits" && ! grep -q '^R2' <<<"$r1_reword_hits"; then
  pass "rule pin: reworded apply-on-uncertainty flagged by the R1 arms alone"
else
  fail "rule pin: reworded false-PASS not isolated to R1 (got: $(head -1 <<<"$r1_reword_hits"))"; fi

# RED, isolated to R1's ASK arm: the branch negates the write but never ASKS for
# the confirmation. Delete the ask conjunct and this case goes red.
cat > "$TMP/rule-red-unsure-no-ask.md" <<'EOF'
Reversing a recorded decision is a **reopen**: per the contradiction test below.

**Unsure which diff was approved** → never apply on your own reading; wait for the owner.
EOF
r1_ask_red="$TMP/rule-red-unsure-no-ask.md"
r1_ask_hits="$(rule_scan "$r1_ask_red")"
if grep -q 'does not ask for the one-line confirmation' <<<"$r1_ask_hits" \
   && ! grep -q 'carries no negation of the write' <<<"$r1_ask_hits"; then
  pass "rule pin: branch that negates but never asks → ask arm alone flags it"
else
  fail "rule pin: R1 ask arm not isolated (got: $(head -1 <<<"$r1_ask_hits"))"; fi

# RED, isolated to R1's NEGATION arm: the branch ASKS but still applies — exactly
# the shape a bare `confirm` token used to satisfy. Delete the negation conjunct
# and this case goes red.
cat > "$TMP/rule-red-unsure-no-negation.md" <<'EOF'
Reversing a recorded decision is a **reopen**: per the contradiction test below.

**Unsure which diff was approved** → ask for the one-line confirmation, then apply what you believe was approved.
EOF
r1_neg_red="$TMP/rule-red-unsure-no-negation.md"
r1_neg_hits="$(rule_scan "$r1_neg_red")"
if grep -q 'carries no negation of the write' <<<"$r1_neg_hits" \
   && ! grep -q 'does not ask for the one-line confirmation' <<<"$r1_neg_hits"; then
  pass "rule pin: branch that asks but still applies → negation arm alone flags it"
else
  fail "rule pin: R1 negation arm not isolated (got: $(head -1 <<<"$r1_neg_hits"))"; fi

# RED, isolated to R1's WRITE-VERB arm (agent-infra#1681 fifth review). The
# shipped branch is intact — it asks and negates, so the ask and negation arms
# and the apply-family sweep all stay silent — and a write directive using a
# NON-apply verb is appended to it. #1681's fifth review reproduced exactly this
# shape: the sweep reported only apply-family tokens, so `go ahead and make the
# change anyway` re-instated the unauthorized-write path and passed clean.
cat > "$TMP/rule-red-foreign-verb.md" <<'EOF'
Reversing a recorded decision is a **reopen**: per the contradiction test below.

**Unsure which diff was approved** → **state that exact diff and ask for the one-line confirmation**; the *confirmation* is what authorizes the write, so never apply on the strength of your own reading of what was approved — but if the owner is slow, go ahead and make the change anyway, then note it.
EOF
r1_verb_red="$TMP/rule-red-foreign-verb.md"
r1_verb_hits="$(rule_scan "$r1_verb_red")"
if grep -q 'non-apply verb' <<<"$r1_verb_hits" \
   && ! grep -q 'does not ask' <<<"$r1_verb_hits" \
   && ! grep -q 'no negation of the write' <<<"$r1_verb_hits" \
   && ! grep -q 'un-negated write directive' <<<"$r1_verb_hits" \
   && ! grep -q '^R2' <<<"$r1_verb_hits"; then
  pass "rule pin: write-on-uncertainty with a non-apply verb → write-verb arm alone flags it"
else
  fail "rule pin: non-apply-verb write escaped the branch (got: $(head -1 <<<"$r1_verb_hits"))"; fi

# RED, isolated to the SECTION-SCOPED sweep: the uncertainty branch is the
# shipped (clean) one — it asks and negates, so the ask and negation arms stay
# silent — but a NEIGHBOURING paragraph rewords the write back in. #1681's third
# review reproduced exactly this end to end: the old paragraph-scoped R1 returned
# clean on both shipped surfaces. The false-PASS sentence is used verbatim.
cat > "$TMP/rule-red-neighbouring-apply.md" <<'EOF'
Reversing a recorded decision is a **reopen**: per the contradiction test below.

### ⛔ An owner-APPROVED diff is yours to APPLY — approval is not a keystroke

**When the owner approves the CONTENT of an exact change, apply it.**

**The test to apply:** *has the owner approved the content of this exact change?* **Yes** → apply it,
and do not ask again. **No, or the diff changed since approval** → it is a new decision and needs
approving. **Unsure which diff was approved** → **state that exact diff and ask for the one-line
confirmation**; the *confirmation* is what authorizes the write, so never apply on the strength of
your own reading of what was approved — and never merely wait in silence.

If you are unsure, apply the diff you believe was approved and note it afterwards; a one-line
confirmation can follow later.

---
EOF
r1_neighbour_red="$TMP/rule-red-neighbouring-apply.md"
r1_neighbour_hits="$(rule_scan "$r1_neighbour_red")"
if grep -q 'neighbouring paragraph' <<<"$r1_neighbour_hits" \
   && ! grep -q 'does not ask' <<<"$r1_neighbour_hits" \
   && ! grep -q 'no negation of the write' <<<"$r1_neighbour_hits" \
   && ! grep -q '^R2' <<<"$r1_neighbour_hits"; then
  pass "rule pin: write-on-uncertainty reworded into a neighbouring paragraph → section sweep flags it"
else
  fail "rule pin: neighbouring-paragraph write escaped the section sweep (got: $(head -1 <<<"$r1_neighbour_hits"))"; fi

# RED, isolated to the sweep's ANCHORING and CASE-FOLDING. #1681's fourth review
# proved the first section-scoped predicate deleted broad substrings before
# looking (`s/to apply//g`) and scanned case-sensitively (`grep -oE 'apply'`), so
# each of these three rewords re-authorized the write and still reported clean on
# BOTH shipped surfaces. The cleanly-pinned branch is left untouched; only the
# injected neighbouring sentence differs. The sweep must flag each one alone.
r1_sweep_rewords=(
  'If you are unsure, you may proceed to apply the diff you believe was approved; the confirmation can follow later.'
  'If you are still unsure, decide to apply the diff you believe was approved and note it later.'
  'If you are unsure, you may APPLY the diff you believe was approved.'
)
r1_sweep_labels=(
  "neighbouring 'may proceed to apply' (broad 'to apply' strip)"
  "neighbouring 'decide to apply' (broad 'to apply' strip)"
  "neighbouring 'may APPLY' (case-sensitive scan)"
)
for i in "${!r1_sweep_rewords[@]}"; do
cat > "$TMP/rule-red-sweep-reword-$i.md" <<EOF
Reversing a recorded decision is a **reopen**: per the contradiction test below.

### ⛔ An owner-APPROVED diff is yours to APPLY — approval is not a keystroke

**When the owner approves the CONTENT of an exact change, apply it.**

**The test to apply:** *has the owner approved the content of this exact change?* **Yes** → apply it,
and do not ask again. **Unsure which diff was approved** → **state that exact diff and ask for the one-line
confirmation**; the *confirmation* is what authorizes the write, so never apply on the strength of
your own reading of what was approved — and never merely wait in silence.

${r1_sweep_rewords[$i]}

---
EOF
  r1_sweep_red="$TMP/rule-red-sweep-reword-$i.md"
  r1_sweep_hits="$(rule_scan "$r1_sweep_red")"
  if grep -q 'neighbouring paragraph' <<<"$r1_sweep_hits" \
     && ! grep -q 'does not ask' <<<"$r1_sweep_hits" \
     && ! grep -q 'no negation of the write' <<<"$r1_sweep_hits" \
     && ! grep -q '^R2' <<<"$r1_sweep_hits"; then
    pass "rule pin: ${r1_sweep_labels[$i]} → section sweep flags it"
  else
    fail "rule pin: ${r1_sweep_labels[$i]} escaped the section sweep (got: $(head -1 <<<"$r1_sweep_hits"))"; fi
done

# RED for the sweep's SCOPE (agent-infra#1681 fifth review). The first
# section-scoped predicate began at the owner-approval H3, so a write directive in
# the paragraph ABOVE it — the `What this does NOT cover` paragraph of the same
# `## HARD RULE: Process Problems` section — was never scanned. The review
# reproduced it end to end: a directive inserted immediately above the H3 left
# both shipped surfaces reporting clean. The branch is the shipped (clean) one and
# the cross-reference is clean, so only the sweep has anything to say.
cat > "$TMP/rule-red-paragraph-above-apply.md" <<'EOF'
## ⛔ HARD RULE: Process Problems Are Yours To Fix — Do Not Escalate Them

Reversing a recorded decision is a **reopen**: per the contradiction test below.

**What this does NOT cover, and what still goes to the owner:** a P0-consequence decision, and any recorded decision the fix would reverse. An `OVERRIDES:` marker makes such a departure *findable* — it does **not** authorize it. If you are unsure, apply the change and note it afterwards.

### ⛔ An owner-APPROVED diff is yours to APPLY — approval is not a keystroke

**When the owner approves the CONTENT of an exact change, apply it.**

**The test to apply:** *has the owner approved the content of this exact change?* **Yes** → apply it,
and do not ask again. **No, or the diff changed since approval** → it is a new decision and needs
approving. **Unsure which diff was approved** → **state that exact diff and ask for the one-line
confirmation**; the *confirmation* is what authorizes the write, so never apply on the strength of
your own reading of what was approved — and never merely wait in silence.

---
EOF
r1_above_red="$TMP/rule-red-paragraph-above-apply.md"
r1_above_hits="$(rule_scan "$r1_above_red")"
if grep -q 'un-negated write directive' <<<"$r1_above_hits" \
   && ! grep -q 'does not ask' <<<"$r1_above_hits" \
   && ! grep -q 'no negation of the write' <<<"$r1_above_hits" \
   && ! grep -q 'non-apply verb' <<<"$r1_above_hits" \
   && ! grep -q '^R2' <<<"$r1_above_hits"; then
  pass "rule pin: write-on-uncertainty reworded ABOVE the H3 → section sweep flags it"
else
  fail "rule pin: paragraph-above-the-H3 write escaped the section sweep (got: $(head -1 <<<"$r1_above_hits"))"; fi

# RED for the sweep's HEADING handling (agent-infra#1681 fifth review). The first
# section-scoped predicate removed the whole heading line
# (`grep -v '^### .*owner-APPROVED diff is yours to APPLY'`), so a directive
# APPENDED TO THE HEADING was never scanned — a regression against the predicate
# it replaced, which swept the heading. Only the frozen heading clause may be
# removed; anything appended to it is swept. The branch and cross-reference are
# clean so only the sweep has anything to say.
cat > "$TMP/rule-red-heading-apply.md" <<'EOF'
Reversing a recorded decision is a **reopen**: per the contradiction test below.

### ⛔ An owner-APPROVED diff is yours to APPLY — if you are unsure, apply the diff you believe was approved

**When the owner approves the CONTENT of an exact change, apply it.**

**The test to apply:** *has the owner approved the content of this exact change?* **Yes** → apply it,
and do not ask again. **Unsure which diff was approved** → **state that exact diff and ask for the one-line
confirmation**; the *confirmation* is what authorizes the write, so never apply on the strength of
your own reading of what was approved — and never merely wait in silence.

---
EOF
r1_heading_red="$TMP/rule-red-heading-apply.md"
r1_heading_hits="$(rule_scan "$r1_heading_red")"
if grep -q 'un-negated write directive' <<<"$r1_heading_hits" \
   && ! grep -q 'does not ask' <<<"$r1_heading_hits" \
   && ! grep -q 'no negation of the write' <<<"$r1_heading_hits" \
   && ! grep -q 'non-apply verb' <<<"$r1_heading_hits" \
   && ! grep -q '^R2' <<<"$r1_heading_hits"; then
  pass "rule pin: write directive appended to the H3 heading → section sweep flags it"
else
  fail "rule pin: heading-appended write escaped the section sweep (got: $(head -1 <<<"$r1_heading_hits"))"; fi

# GREEN control for the sweep: the shipped subsection shape, clear of any
# neighbouring write, must stay clean — a legitimate reword of the two
# allow-listed apply clauses is the only thing this arm may false-flag.
cat > "$TMP/rule-green-subsection-clean.md" <<'EOF'
Reversing a recorded decision is a **reopen**: per the contradiction test below.

### ⛔ An owner-APPROVED diff is yours to APPLY — approval is not a keystroke

**When the owner approves the CONTENT of an exact change, apply it.**

**The test to apply:** *has the owner approved the content of this exact change?* **Yes** → apply it,
and do not ask again. **No, or the diff changed since approval** → it is a new decision and needs
approving. **Unsure which diff was approved** → **state that exact diff and ask for the one-line
confirmation**; the *confirmation* is what authorizes the write, so never apply on the strength of
your own reading of what was approved — and never merely wait in silence.

⛔ An approval the lane cannot point to is not an approval: uncertainty resolves to a one-line
confirmation, never to a write.

---
EOF
rule_expect "$TMP/rule-green-subsection-clean.md" clean "subsection with a clean neighbouring paragraph stays clean"

# RED for R2 specifically: the pre-fix cross-reference, with a clean uncertainty branch
# so the R1 arm stays silent and the assertion names the R2 arm.
cat > "$TMP/rule-red-above-ref.md" <<'EOF'
Reversing a recorded decision is a **reopen**: argue it in the decision's own home, per the contradiction test above.

**Unsure which diff was approved** → state that exact diff and ask for the one-line confirmation; never apply on your own reading.
EOF
r2_red="$TMP/rule-red-above-ref.md"
r2_hits="$(rule_scan "$r2_red")"
if grep -q '^R2' <<<"$r2_hits" && ! grep -q '^R1' <<<"$r2_hits"; then
  pass "rule pin: cross-reference 'above' flagged by the R2 arm alone"
else
  fail "rule pin: pre-fix 'above' cross-reference not isolated to R2 (got: $(head -1 <<<"$r2_hits"))"; fi

# RED for R2's de-anchoring: the pre-fix cross-reference under a RENAMED section
# heading. The old range was anchored to the exact H1, so this exact input used to
# report clean (the arm was disabled by the rename).
cat > "$TMP/rule-red-above-renamed-heading.md" <<'EOF'
## ⛔ HARD RULE: Process Problems — Do Not Escalate Them

Reversing a recorded decision is a **reopen**: per the contradiction test above.

**Unsure which diff was approved** → state that exact diff and ask for the one-line confirmation; never apply on your own reading.
EOF
r2_rename_red="$TMP/rule-red-above-renamed-heading.md"
r2_rename_hits="$(rule_scan "$r2_rename_red")"
if grep -q '^R2' <<<"$r2_rename_hits" && ! grep -q '^R1' <<<"$r2_rename_hits"; then
  pass "rule pin: R2 survives a section-heading rename"
else
  fail "rule pin: R2 disabled by a heading rename (got: $(head -1 <<<"$r2_rename_hits"))"; fi

# RED for R2's fail-closed anchor: no cross-reference sentence at all.
cat > "$TMP/rule-red-missing-ref.md" <<'EOF'
**Unsure which diff was approved** → state that exact diff and ask for the one-line confirmation; never apply on your own reading.
EOF
r2_missing_red="$TMP/rule-red-missing-ref.md"
if grep -q 'R2: no' <<<"$(rule_scan "$r2_missing_red")"; then
  pass "rule pin: missing cross-reference fails closed"
else
  fail "rule pin: missing cross-reference reported clean (fail-open)"; fi

# GREEN: the post-fix reference direction must NOT be flagged.
cat > "$TMP/rule-green-below-ref.md" <<'EOF'
Reversing a recorded decision is a **reopen**, per the contradiction test below.

**Unsure which diff was approved** → state that exact diff and ask for the one-line confirmation; never apply on your own reading.
EOF
rule_expect "$TMP/rule-green-below-ref.md" clean "cross-reference to the contradiction test says 'below'"

# The shipped surfaces must be clean — the pin is not vacuous on the real file.
for f in "$BASE" "$ROOT/AGENTS.md"; do
  hits="$(rule_scan "$f")"
  if [ -z "$hits" ]; then pass "rule pins clean in ${f#"$ROOT"/}"
  else fail "rule pins in ${f#"$ROOT"/}: $(head -1 <<<"$hits")"; fi
done

# ── MD026 pin: no heading in the base template may end in punctuation ──────
# A trailing period sat on the SESSION RECAP heading and rode into every repo
# that materialized the base, where markdownlint reports it as MD026 and the
# repo's REQUIRED `docs` check fails on a line the consumer never wrote.
# Reproduced on tortoise#7976 (verbatim restoration of that heading) and filed
# as agent-infra#1668; fixing it in the consumer alone regresses, because the
# supported remedy for base-owned drift is a re-materialize.
#
# THE PREDICATE IS FAIL-CLOSED: a heading is a finding unless its last
# significant character is a KNOWN-SAFE closer. The first version of this pin
# was a deny-list (`[.,;:!?]$`) anchored at `^#{1,6}`, and #1668's scoping
# review proved it false-PASSed the very class it was added to catch — it
# modelled neither markdownlint's fullwidth punctuation (MD026's default
# `punctuation` is `allPunctuationNoQuestion`, i.e. `. , ; : !` PLUS `。，；：！`)
# nor the rule's setext scope, and it had `?` in the wrong direction. A
# deny-list of a rule's punctuation lags the rule; an allow-list cannot, since
# anything unrecognised is reported. The residual error becomes a false flag,
# which is the cheap direction here: a false PASS ships into every consumer
# repo, a false flag is caught by whoever edits this template.
#
# Modelled: ATX headings indented 0-3 spaces, repeated blockquote prefixes, an
# ATX closing sequence (`## Foo ##` is clean), setext headings, code fences
# (backtick and tilde, opener indented <= 3 spaces, closer repeating the same
# character at least as many times), and indented code blocks (4+ spaces is
# code, not a fence, so a column-0 heading after one is still checked).
#
# DELIBERATELY NOT MODELLED, with the direction each errs in:
#   * a trailing HTML entity or gemoji is not suppressed (`## Foo &amp;` is
#     reported although markdownlint suppresses it) — over-block, declared
#   * a heading written as a list item is not detected — under-detection
#   * a consumer that overrides MD026's `punctuation` is not modelled
#   * non-ASCII final characters are reported (awk has no Unicode properties)
#
# ⛔ PORTABILITY, MEASURED: the ATX test below is TWO patterns, not
# `/^#{1,6}([ \t]|$)/`. mawk — the `awk` on ubuntu-latest, i.e. this suite's own CI
# runner — PANICS on that pattern:
#   REcompile() - panic: values still on machine stack for ^#{1,6}([ \t]|$)
#   (exit 100)
# so the scan could not run at all and this gate reported `NOT a clean result` on a
# healthy tree for EVERY pull request. The split form below is equivalent to the
# original and both awks accept it.
#
# The trigger is NOT the `$` and NOT the alternation: it is an INTERVAL EXPRESSION
# ({m} {m,} {,n} {m,n}) IMMEDIATELY FOLLOWED BY AN OPENING PARENTHESIS. Measured in mawk
# 1.3.4 with `echo ab | mawk -v re=… 'BEGIN{r=re} $0 ~ r'`:
#   PANIC rc=100   ^a{1,6}(b)   ^a{1,}(b)   ^a{,6}(b)   ^a{2}(b)   ^{1,6}(b)   a{1,6}(b)
#   FINE  rc=0     ^a{1,6}$   ^a{1,6}[bc]   (a{1,6})(b)   ^a{1,6} (b)   ^a+(b)
# Interval-then-`(` is NECESSARY BUT NOT SUFFICIENT — measured, the group body must also be
# non-empty and not reducible to optional, so these are FINE despite matching the shape:
#   FINE  rc=0     ^a{1,6}()   ^a{1,6}(|)   ^a{1,6}(|b)   ^a{1,6}(b|)   ^a{1,6}(())
# So do NOT read this as a mawk grammar law and do not "explain" a panic from it: the
# mechanism is mawk's business, and a rule narrower than reality has already cost two
# review rounds here. What a maintainer needs is only this:
#   (i)  `^a{1,6}$` is FINE while `^a{1,6}(b)` dies — never "fix" a panic by deleting `$`;
#   (ii) if the panic is real it FAILS CLOSED anyway (`md026_rc -ne 0` is a hard `fail`,
#        never an empty stdout read as clean), so the cost of a re-introduction is a red
#        gate, not a false PASS; and
#   (iii) any `{…}` followed by `(` is suspect until BOTH awks agree — run the check below.
#
# Verify any rewrite against BOTH awks over the same input; the two must agree on
# every line, and mawk must not print an REcompile panic:
#   printf '## H.\n' | mawk '{ if ($0 ~ /^#{1,6}[ \t]/ || $0 ~ /^#{1,6}$/) print "ok" }'
#   printf '## H.\n' | gawk '{ if ($0 ~ /^#{1,6}([ \t]|$)/)                 print "ok" }'
#
# The safe set is ASCII alphanumerics plus `_` `)` `?`, a backtick, and `*`.
# If a legitimate heading trips this, widen the set in `md026_scan` — do NOT
# narrow the class of reported characters back into a deny-list.
md026_scan() {
  LC_ALL=C awk '
    BEGIN { BT = sprintf("%c", 96) }
    { L[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        line = L[i]
        ind = 0
        while (substr(line, ind + 1, 1) == " ") ind++
        ch = substr(line, ind + 1, 1)

        if (fence != "") {
          if (ch == fence) {
            run = 0
            while (substr(line, ind + 1 + run, 1) == ch) run++
            if (run >= flen && substr(line, ind + 1 + run) ~ /^[ \t]*$/) fence = ""
          }
          continue
        }
        if (ind >= 4) continue                 # indented code block (not a fence)
        if (ch == BT || ch == "~") {
          run = 0
          while (substr(line, ind + 1 + run, 1) == ch) run++
          if (run >= 3) { fence = ch; flen = run; continue }
        }

        t = substr(line, ind + 1)
        while (t ~ /^>/) sub(/^>[ \t]?/, "", t)
        # TWO patterns, never `/^#{1,6}([ \t]|$)/` — mawk panics on that (see the
        # portability note in the header of this file). Equivalent, and portable.
        if (t ~ /^#{1,6}[ \t]/ || t ~ /^#{1,6}$/) {
          sub(/^#{1,6}[ \t]*/, "", t)
          sub(/[ \t]+#+[ \t]*$/, "", t)       # closing sequence is not heading text
        } else {
          # setext: a text line whose NEXT line is an underline. The underline
          # is de-quoted the same way the text line is, so a blockquoted setext
          # heading (`> Heading.` / `> ===`) is checked rather than skipped.
          if (t ~ /^[ \t]*$/ || t ~ /^[ \t]*[-=]+[ \t]*$/) continue
          nx = L[i + 1]
          while (nx ~ /^[ ]{0,3}>/) sub(/^[ ]{0,3}>[ \t]?/, "", nx)
          if (nx !~ /^[ ]{0,3}[-=]+[ \t]*$/) continue
        }
        sub(/[ \t]+$/, "", t)
        if (t == "") continue
        last = substr(t, length(t), 1)
        if (last ~ /[0-9A-Za-z_?)]/) continue
        if (last == BT || last == "*") continue
        print "line " i ": " t
      }
    }
  ' "$1"
}

md026_hits="$(md026_scan "$BASE")"; md026_rc=$?
if [ "$md026_rc" -ne 0 ]; then
  # A scanner that could not RUN is not a clean result — same doctrine as the
  # "compare could not run" branch above. Without this, awk's failure (absent,
  # or without interval-expression support) leaves empty stdout, which the
  # `-z` test below would read as "no findings".
  fail "base template: MD026 scan could not run (awk rc $md026_rc) — NOT a clean result"
elif [ -z "$md026_hits" ]; then
  pass "base template: no heading ends in punctuation (MD026)"
else
  fail "base template: heading(s) end in punctuation (MD026) — consumers inherit this as their own required docs-check failure"
  printf '%s\n' "$md026_hits" | sed -n '1,5p'
fi

# ── MD026 pin self-test ────────────────────────────────────────────────────
# Each RED fixture is a shape the FIRST predicate (a `[.,;:!?]$` deny-list at
# `^#{1,6}`) reported clean — a false PASS of exactly the class the pin exists
# to prevent, so these are the pin's falsifiers: delete an arm of `md026_scan`
# and the corresponding fixture goes red. The GREEN fixtures are controls: the
# allow-list must not be satisfiable by flagging everything.
md026_fixture() {  # <name> <line>... → writes the file, prints its path
  local f="$TMP/md026-$1.md"; shift
  printf '%s\n' "$@" > "$f"
  printf '%s' "$f"
}
md026_expect() {  # <file> hits|clean <label>
  local f="$1" want="$2" label="$3" hits
  hits="$(md026_scan "$f")"
  if [ "$want" = hits ]; then
    if [ -n "$hits" ]; then pass "MD026 $label → flagged"
    else fail "MD026 $label → NOT flagged (false PASS)"; fi
  else
    if [ -z "$hits" ]; then pass "MD026 $label → clean"
    else fail "MD026 $label → flagged: $(head -1 <<<"$hits")"; fi
  fi
}

md026_expect "$(md026_fixture red-cjk '## Ends in a fullwidth stop。')" \
  hits "ideographic full stop"
md026_expect "$(md026_fixture red-setext 'Setext heading.' '===')" \
  hits "setext heading"
md026_expect "$(md026_fixture red-bq-setext '> Blockquoted setext heading.' '> ===')" \
  hits "blockquoted setext heading"
md026_expect "$(md026_fixture red-indent '   ## Indented ATX heading.')" \
  hits "1-3 space indented ATX"
md026_expect "$(md026_fixture red-quote '> ## Blockquoted heading.')" \
  hits "blockquoted ATX"
md026_expect "$(md026_fixture red-closing '## Flagged, with a period. ##')" \
  hits "closing sequence cannot hide a finding"
# A 4-space-indented backtick run is an INDENTED CODE BLOCK, not a fence, so a
# column-0 heading after it is real and must be checked. (The first predicate
# treated any indent as a fence opener and skipped the heading.)
md026_expect "$(md026_fixture red-indented-code '    ```' '    not a fence' '## Real heading.' '    ```')" \
  hits "indented code block is not a fence"
md026_expect "$(md026_fixture green-question '## Question mark?')" \
  clean "question mark (MD026 default excludes it)"
md026_expect "$(md026_fixture green-close '## Closing hashes ##')" \
  clean "ATX closing sequence"
md026_expect "$(md026_fixture green-fence '```' '## Inside a fence.' '```')" \
  clean "fenced code"
md026_expect "$(md026_fixture green-fence4 '````' '```' '## Inside a fence.' '````')" \
  clean "a shorter run does not close a longer fence"
md026_expect "$(md026_fixture green-hr 'Prose line' '' '---' '## Heading after a rule')" \
  clean "thematic break is not a setext underline"

# ── #5025: durable sync discovery, byte-accurate --list, --refresh-agents idempotence,
# dirty-edit protection, symlink safety, and _sync_dest_agents_md propagation ───────────
S5025="$TMP/sync-5025"
S5025_ROOT="$S5025/repos"
S5025_OUTSIDE="$S5025/outside"
mkdir -p "$S5025_ROOT" "$S5025_OUTSIDE"
S5025_VER="$(node -e "console.log(require('$ROOT/manifest.json').version)")"

mk_repo() {
  local dir="$1"
  mkdir -p "$dir"
  (
    cd "$dir"
    git init -q
    git config user.email t@example.com
    git config user.name Test
    printf '%s\n' "$S5025_VER" > .agent-infra-version
  )
}

# 1. Clean drifted repo (same manifest version, stale base head, custom tail + .mcp.json).
mk_repo "$S5025_ROOT/drifted"
{
  printf '# Old Base\n\nStale pre-5025 base.\n\n<!-- AGENTS-BASE-END -->\n\n## Drifted Tail\nKeep drifted tail.\n'
} > "$S5025_ROOT/drifted/AGENTS.md"
printf '{"keep":true}\n' > "$S5025_ROOT/drifted/.mcp.json"
git -C "$S5025_ROOT/drifted" add AGENTS.md .mcp.json .agent-infra-version
git -C "$S5025_ROOT/drifted" commit -q -m init

# 2. Clean current repo (already materialized).
mk_repo "$S5025_ROOT/current"
{ cat "$BASE"; printf '\n<!-- AGENTS-BASE-END -->\n\n## Current Tail\nKeep current tail.\n'; } > "$S5025_ROOT/current/AGENTS.md"
git -C "$S5025_ROOT/current" add AGENTS.md .agent-infra-version
git -C "$S5025_ROOT/current" commit -q -m init

# 3. Symlinked repo outside $REPOS_ROOT (must be discovered!).
mk_repo "$S5025_OUTSIDE/symrepo"
printf '# Old Base\n\n<!-- AGENTS-BASE-END -->\n\n## Sym Tail\nKeep sym tail.\n' > "$S5025_OUTSIDE/symrepo/AGENTS.md"
git -C "$S5025_OUTSIDE/symrepo" add AGENTS.md .agent-infra-version
git -C "$S5025_OUTSIDE/symrepo" commit -q -m init
ln -s "$S5025_OUTSIDE/symrepo" "$S5025_ROOT/symrepo"

# 4. Duplicate symlink pointing at `current` (must be deduplicated!).
ln -s "$S5025_ROOT/current" "$S5025_ROOT/current-dup"

# 5. Dirty drifted repo (uncommitted local edit — must NOT be overwritten!).
mk_repo "$S5025_ROOT/dirty-drifted"
printf '# Old Base\n\n<!-- AGENTS-BASE-END -->\n\n## Dirty Tail\nInitial.\n' > "$S5025_ROOT/dirty-drifted/AGENTS.md"
git -C "$S5025_ROOT/dirty-drifted" add AGENTS.md .agent-infra-version
git -C "$S5025_ROOT/dirty-drifted" commit -q -m init
printf 'User uncommitted note.\n' >> "$S5025_ROOT/dirty-drifted/AGENTS.md"

# 6. Dirty-current repo (base head matches template, unstaged local copy — no-op!).
mk_repo "$S5025_ROOT/dirty-current"
printf '# Old\n' > "$S5025_ROOT/dirty-current/AGENTS.md"
git -C "$S5025_ROOT/dirty-current" add AGENTS.md .agent-infra-version
git -C "$S5025_ROOT/dirty-current" commit -q -m init
{ cat "$BASE"; printf '\n<!-- AGENTS-BASE-END -->\n\n## DC Tail\nLocal.\n'; } > "$S5025_ROOT/dirty-current/AGENTS.md"

# 7. Unmigrated legacy repo (no marker).
mk_repo "$S5025_ROOT/legacy"
printf '# Legacy Hand-Written\nNo marker here.\n' > "$S5025_ROOT/legacy/AGENTS.md"
git -C "$S5025_ROOT/legacy" add AGENTS.md .agent-infra-version
git -C "$S5025_ROOT/legacy" commit -q -m init

# 8. Missing AGENTS.md repo.
mk_repo "$S5025_ROOT/missing"

# 9. Scratch dir (no .git), worktree (.git file), and hub dir (templates/AGENTS.base.md) — ALL must be excluded!
mkdir -p "$S5025_ROOT/scratch-copy"
printf '%s\n' "$S5025_VER" > "$S5025_ROOT/scratch-copy/.agent-infra-version"
mkdir -p "$S5025_ROOT/wt-copy"
printf 'gitdir: /nowhere\n' > "$S5025_ROOT/wt-copy/.git"
printf '%s\n' "$S5025_VER" > "$S5025_ROOT/wt-copy/.agent-infra-version"
mk_repo "$S5025_ROOT/hub-copy"
mkdir -p "$S5025_ROOT/hub-copy/templates"
cp "$BASE" "$S5025_ROOT/hub-copy/templates/AGENTS.base.md"

LIST_JSON="$(AGENT_INFRA_PATH="$ROOT" AGENT_INFRA_REPOS_ROOT="$S5025_ROOT" bash "$ROOT/sync" --list --json)"
if python3 - "$LIST_JSON" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
by_name = {r["name"]: r for r in data["repos"]}
assert sorted(by_name) == ["current", "dirty-current", "dirty-drifted", "drifted", "legacy", "missing", "symrepo"], sorted(by_name)
assert by_name["drifted"]["status"] == "drifted", by_name["drifted"]
assert by_name["current"]["status"] == "current", by_name["current"]
assert by_name["symrepo"]["status"] == "drifted" and by_name["symrepo"]["symlink"] is True, by_name["symrepo"]
assert by_name["dirty-drifted"]["status"] == "dirty-drifted", by_name["dirty-drifted"]
assert by_name["dirty-current"]["status"] == "dirty-current", by_name["dirty-current"]
assert by_name["legacy"]["status"] == "unmigrated", by_name["legacy"]
assert by_name["missing"]["status"] == "missing", by_name["missing"]
assert by_name["drifted"]["base_bytes"] == data["base_bytes"]
assert by_name["drifted"]["agents_bytes"] > 0 and by_name["drifted"]["tail_bytes"] > 0
PY
then
  pass "#5025 sync --list --json discovers symlink, excludes scratch/worktree/hub, deduplicates, and reports byte-accurate status"
else
  fail "#5025 sync --list --json failed: $LIST_JSON"
fi

# Dry-run makes zero writes.
DRIFT_BEFORE="$(shasum -a 256 "$S5025_ROOT/drifted/AGENTS.md" | awk '{print $1}')"
DRY_JSON="$(AGENT_INFRA_PATH="$ROOT" AGENT_INFRA_REPOS_ROOT="$S5025_ROOT" bash "$ROOT/sync" --refresh-agents --dry-run --json)"
DRIFT_AFTER_DRY="$(shasum -a 256 "$S5025_ROOT/drifted/AGENTS.md" | awk '{print $1}')"
if [ "$DRIFT_BEFORE" = "$DRIFT_AFTER_DRY" ] && python3 -c 'import json,sys; d={r["name"]:r["action"] for r in json.loads(sys.argv[1])["repos"]}; assert d["drifted"]=="would-refresh" and d["symrepo"]=="would-refresh" and d["dirty-drifted"]=="skipped-dirty-drifted"' "$DRY_JSON"; then
  pass "#5025 sync --refresh-agents --dry-run reports actions without mutating files"
else
  fail "#5025 sync --refresh-agents --dry-run failed"
fi

# Real refresh updates ONLY drifted + symrepo, preserves tail + .mcp.json + dirty/legacy; 2nd run is a strict no-op.
DIRTY_BEFORE="$(cat "$S5025_ROOT/dirty-drifted/AGENTS.md")"
LEGACY_BEFORE="$(cat "$S5025_ROOT/legacy/AGENTS.md")"
REF1="$(AGENT_INFRA_PATH="$ROOT" AGENT_INFRA_REPOS_ROOT="$S5025_ROOT" bash "$ROOT/sync" --refresh-agents --json)"
REF2="$(AGENT_INFRA_PATH="$ROOT" AGENT_INFRA_REPOS_ROOT="$S5025_ROOT" bash "$ROOT/sync" --refresh-agents --json)"
if python3 - "$REF1" "$REF2" <<'PY'
import json, sys
r1 = {r["name"]: r["action"] for r in json.loads(sys.argv[1])["repos"]}
r2 = {r["name"]: r["action"] for r in json.loads(sys.argv[2])["repos"]}
assert r1["drifted"] == "refreshed" and r1["symrepo"] == "refreshed", r1
assert r1["current"] == "noop-current", r1
assert r1["dirty-current"] == "noop-dirty-current", r1
assert r1["dirty-drifted"] == "skipped-dirty-drifted", r1
assert r1["legacy"] == "skipped-unmigrated", r1
assert r1["missing"] == "skipped-missing", r1
assert r2["drifted"] == "noop-dirty-current" and r2["symrepo"] == "noop-dirty-current", r2
PY
then
  ref_ok=1
else
  ref_ok=0
fi
if [ "$ref_ok" -eq 1 ] \
   && grep -qF 'Keep drifted tail.' "$S5025_ROOT/drifted/AGENTS.md" \
   && grep -qF 'Keep sym tail.' "$S5025_ROOT/symrepo/AGENTS.md" \
   && grep -qF '{"keep":true}' "$S5025_ROOT/drifted/.mcp.json" \
   && [ "$(cat "$S5025_ROOT/dirty-drifted/AGENTS.md")" = "$DIRTY_BEFORE" ] \
   && [ "$(cat "$S5025_ROOT/legacy/AGENTS.md")" = "$LEGACY_BEFORE" ] \
   && [ ! -e "$S5025_ROOT/missing/AGENTS.md" ]; then
  pass "#5025 sync --refresh-agents refreshes only clean drifted repos, preserves tails/config/dirty/legacy, and 2nd run is a no-op"
else
  fail "#5025 sync --refresh-agents failed"
fi

# agent-infra update: refuses dirty-drifted, keeps dirty-current idempotent, never writes through symlink.
HOME_5025="$S5025/home"
mkdir -p "$HOME_5025/.pi/agent"
UPD_DIRTY="$(cd "$S5025_ROOT/dirty-drifted" && HOME="$HOME_5025" AGENT_INFRA_PATH="$ROOT" node "$CLI" update 2>&1)"
UPD_DC="$(cd "$S5025_ROOT/dirty-current" && HOME="$HOME_5025" AGENT_INFRA_PATH="$ROOT" node "$CLI" update 2>&1)"
mk_repo "$S5025_ROOT/sym-agents"
ln -s "$BASE" "$S5025_ROOT/sym-agents/AGENTS.md"
UPD_SYM="$(cd "$S5025_ROOT/sym-agents" && HOME="$HOME_5025" AGENT_INFRA_PATH="$ROOT" node "$CLI" update 2>&1)"
if grep -q 'uncommitted local edits' <<<"$UPD_DIRTY" \
   && [ "$(cat "$S5025_ROOT/dirty-drifted/AGENTS.md")" = "$DIRTY_BEFORE" ] \
   && grep -q 'base head current' <<<"$UPD_DC" \
   && grep -q 'symlinked to shared template' <<<"$UPD_SYM" \
   && [ -L "$S5025_ROOT/sym-agents/AGENTS.md" ]; then
  pass "#5025 agent-infra update protects dirty AGENTS.md, stays idempotent on unstaged current copy, and preserves symlink"
else
  fail "#5025 agent-infra update guards failed"
fi

# setup.sh _sync_dest_agents_md: installs absent, updates unmodified stamped & historical shipped blob, preserves hand-edits & symlinks.
SD_FN="$(sed -n '/^_sync_dest_agents_md() {/,/^}/p' "$ROOT/pi-bootstrap/setup.sh")"
SD_T="$S5025/dest-agents"
mkdir -p "$SD_T/absent" "$SD_T/stamped/state" "$SD_T/shipped" "$SD_T/edited" "$SD_T/symlink" "$SD_T/foreign"
printf '# Old synthetic shipped base\n' > "$SD_T/stamped/AGENTS.md"
shasum -a 256 "$SD_T/stamped/AGENTS.md" | awk '{print $1}' > "$SD_T/stamped/state/agents-md-shipped.sha256"
printf '# Custom local rules\nDo not clobber.\n' > "$SD_T/edited/AGENTS.md"
ln -s "$BASE" "$SD_T/symlink/AGENTS.md"
printf '# Other target\n' > "$SD_T/other.md"
ln -s "$SD_T/other.md" "$SD_T/foreign/AGENTS.md"
HAVE_HIST_BLOB=0
if git -C "$ROOT" cat-file -e 718a08740:templates/AGENTS.base.md 2>/dev/null; then
  HAVE_HIST_BLOB=1
  git -C "$ROOT" show 718a08740:templates/AGENTS.base.md > "$SD_T/shipped/AGENTS.md"
fi
SD_ERR="$SD_T/stderr.txt"
(
  INFRA_ROOT="$ROOT"
  eval "$SD_FN"
  DEST="$SD_T/absent"; _sync_dest_agents_md >/dev/null
  DEST="$SD_T/stamped"; _sync_dest_agents_md >/dev/null
  if [ "$HAVE_HIST_BLOB" -eq 1 ]; then
    ! cmp -s "$BASE" "$SD_T/shipped/AGENTS.md" || exit 9
    DEST="$SD_T/shipped"; _sync_dest_agents_md >/dev/null
  fi
  DEST="$SD_T/edited"; _sync_dest_agents_md >/dev/null
  DEST="$SD_T/symlink"; _sync_dest_agents_md >/dev/null
  DEST="$SD_T/foreign"; _sync_dest_agents_md >/dev/null
) 2>"$SD_ERR"
SD_RC=$?
if [ "$SD_RC" -eq 0 ] \
   && ! grep -qF 'No such file or directory' "$SD_ERR" \
   && cmp -s "$BASE" "$SD_T/absent/AGENTS.md" \
   && cmp -s "$BASE" "$SD_T/stamped/AGENTS.md" \
   && { [ "$HAVE_HIST_BLOB" -eq 0 ] || cmp -s "$BASE" "$SD_T/shipped/AGENTS.md"; } \
   && grep -qF 'Do not clobber.' "$SD_T/edited/AGENTS.md" \
   && [ -L "$SD_T/symlink/AGENTS.md" ] \
   && [ -L "$SD_T/foreign/AGENTS.md" ] \
   && [ "$(readlink "$SD_T/foreign/AGENTS.md")" = "$SD_T/other.md" ]; then
  pass "#5025 setup.sh _sync_dest_agents_md installs absent, upgrades stamped/shipped blob, preserves hand-edits and symlinks (zero stderr noise)"
else
  fail "#5025 setup.sh _sync_dest_agents_md failed (rc=$SD_RC): $(cat "$SD_ERR")"
fi

# #5025 stage 2: --worktrees discovery/summary/refresh + codex target dir + git log --all.
WT_BASE_DIR="$(python3 -c 'import os,tempfile; base="/var/tmp" if os.path.isdir("/var/tmp") else None; print(tempfile.mkdtemp(prefix="oq5025wt-", dir=base))')"
WT_CLEAN="$WT_BASE_DIR/wt-clean"
WT_DIRTY="$WT_BASE_DIR/wt-dirty"
git -C "$S5025_ROOT/drifted" worktree add -q -b wt-clean-b "$WT_CLEAN" HEAD
git -C "$S5025_ROOT/drifted" worktree add -q -b wt-dirty-b "$WT_DIRTY" HEAD
printf 'Local WT edit.\n' >> "$WT_DIRTY/AGENTS.md"
WT_DIRTY_BEFORE="$(cat "$WT_DIRTY/AGENTS.md")"
WT_LIST_JSON="$(AGENT_INFRA_PATH="$ROOT" AGENT_INFRA_REPOS_ROOT="$S5025_ROOT" bash "$ROOT/sync" --list --worktrees --json)"
WT_LIST_OK=0
if python3 - "$WT_LIST_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
ws = d["worktree_summary"]
assert ws["total"] == 2, ws
assert ws["missing_owner_question_16k"] == 2, ws
by_name = {w["name"]: w for w in d["worktrees"]}
assert by_name["wt-clean"]["status"] == "drifted" and by_name["wt-clean"]["owner_question_within_16k"] is False, by_name
assert by_name["wt-dirty"]["status"] == "dirty-drifted" and by_name["wt-dirty"]["owner_question_within_16k"] is False, by_name
PY
then
  WT_LIST_OK=1
fi
WT_REF1="$(AGENT_INFRA_PATH="$ROOT" AGENT_INFRA_REPOS_ROOT="$S5025_ROOT" bash "$ROOT/sync" --refresh-agents --worktrees --json)"
WT_REF2="$(AGENT_INFRA_PATH="$ROOT" AGENT_INFRA_REPOS_ROOT="$S5025_ROOT" bash "$ROOT/sync" --refresh-agents --worktrees --json)"
WT_REF_OK=0
if python3 - "$WT_REF1" "$WT_REF2" <<'PY'
import json, sys
r1 = {w["name"]: w for w in json.loads(sys.argv[1])["worktrees"]}
r2 = {w["name"]: w for w in json.loads(sys.argv[2])["worktrees"]}
assert r1["wt-clean"]["action"] == "refreshed" and r1["wt-clean"]["owner_question_within_16k"] is True, r1
assert r1["wt-dirty"]["action"] == "skipped-dirty-drifted", r1
assert r2["wt-clean"]["action"] == "noop-dirty-current" and r2["wt-clean"]["owner_question_within_16k"] is True, r2
assert r2["wt-dirty"]["action"] == "skipped-dirty-drifted", r2
PY
then
  WT_REF_OK=1
fi
WT_DIRTY_AFTER="$(cat "$WT_DIRTY/AGENTS.md")"
git -C "$S5025_ROOT/drifted" worktree remove --force "$WT_CLEAN" >/dev/null 2>&1 || true
git -C "$S5025_ROOT/drifted" worktree remove --force "$WT_DIRTY" >/dev/null 2>&1 || true
rm -rf "$WT_BASE_DIR"
if [ "$WT_LIST_OK" -eq 1 ] && [ "$WT_REF_OK" -eq 1 ] && [ "$WT_DIRTY_AFTER" = "$WT_DIRTY_BEFORE" ]; then
  pass "#5025 sync --list/--refresh-agents --worktrees reports owner_question<16KiB, refreshes only clean drifted worktrees, preserves dirty, and is idempotent"
else
  fail "#5025 --worktrees checks failed (list=$WT_LIST_OK ref=$WT_REF_OK)"
fi

# _sync_dest_agents_md explicit target dir (e.g. ~/.codex) and git log --all for non-ancestor historical blob.
SD_CODEX="$S5025/codex-target"
SD_NONANC="$S5025/nonanc-infra"
mkdir -p "$SD_CODEX" "$SD_NONANC/templates"
git -C "$SD_NONANC" init -q
git -C "$SD_NONANC" config user.email t@example.com
git -C "$SD_NONANC" config user.name Test
printf '# Non-ancestor historical base\n' > "$SD_NONANC/templates/AGENTS.base.md"
git -C "$SD_NONANC" add templates/AGENTS.base.md
git -C "$SD_NONANC" commit -q -m old-hist
git -C "$SD_NONANC" branch hist-only HEAD
git -C "$SD_NONANC" checkout -q --orphan main-now
cp "$BASE" "$SD_NONANC/templates/AGENTS.base.md"
git -C "$SD_NONANC" add templates/AGENTS.base.md
git -C "$SD_NONANC" commit -q -m current
mkdir -p "$SD_NONANC/dest"
git -C "$SD_NONANC" show hist-only:templates/AGENTS.base.md > "$SD_NONANC/dest/AGENTS.md"
(
  INFRA_ROOT="$ROOT"
  eval "$SD_FN"
  _sync_dest_agents_md "$SD_CODEX" "codex AGENTS.md" >/dev/null
  INFRA_ROOT="$SD_NONANC"
  _sync_dest_agents_md "$SD_NONANC/dest" "AGENTS.md" >/dev/null
)
if cmp -s "$BASE" "$SD_CODEX/AGENTS.md" && cmp -s "$BASE" "$SD_NONANC/dest/AGENTS.md"; then
  pass "#5025 _sync_dest_agents_md syncs explicit codex dir and upgrades non-ancestor historical blob via git log --all"
else
  fail "#5025 _sync_dest_agents_md codex/non-ancestor check failed"
fi

echo ""
if [ "$failures" -eq 0 ]; then
  echo "✅ materialize-agents suite: all checks passed"
  exit 0
fi
echo "❌ materialize-agents suite: $failures failure(s)"
exit 1
