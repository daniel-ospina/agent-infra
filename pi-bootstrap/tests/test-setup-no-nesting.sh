#!/bin/bash
# ============================================================
# test-setup-no-nesting.sh — regression test for issue #93
#
# Verifies that pi-bootstrap/setup.sh:
#   (a) never NESTS cp -R copies into existing destination dirs
#       (BSD `cp -R SRC DEST` with an existing DEST creates
#        dest/agents/agents/... and never updates the active files);
#   (b) refreshes the ACTIVE ~/.pi/agent files on re-runs (repo
#       updates flow in, dest mutations get overwritten by source);
#   (c) preserves the extension/skills symlink farm regardless of
#       the repo's clone path (realpath comparison, not a
#       "/agent-infra" path substring).
#
# Runs the REAL setup.sh against a temp HOME. npm is stubbed so the
# test is hermetic and needs no network. The repo itself is only read
# (a single temporary marker file is added to pi-config and removed
# on exit via trap).
#
# Usage:  bash pi-bootstrap/tests/test-setup-no-nesting.sh
# Exit:   0 = all assertions passed, 1 = at least one failure.
# ============================================================
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/pi-setup-test.XXXXXX")"
HOME_DIR="$TMP/home"
CLONE="$TMP/repos/clone"          # symlink alias of the repo — no "agent-infra" in path
DEST="$HOME_DIR/.pi/agent"
RUNS_LOG="$TMP/runs.log"
FAILURES=0
SRC_MARKER=""                     # set later; guarded in cleanup
SPEC_FIXTURE=""                   # #2841: a temporary pi-config/extensions entry, guarded in cleanup

cleanup() {
  [ -n "$SRC_MARKER" ] && rm -f "$SRC_MARKER"
  [ -n "$SPEC_FIXTURE" ] && rm -f "$SPEC_FIXTURE"
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $1" >&2
  FAILURES=$((FAILURES + 1))
}

# --- hermetic environment -------------------------------------------------
mkdir -p "$HOME_DIR" "$TMP/bin" "$TMP/repos"
cat > "$TMP/bin/npm" <<'EOF'
#!/bin/bash
# Stub: setup.sh runs `npm install` per extension; keep the test offline.
exit 0
EOF
chmod +x "$TMP/bin/npm"
# #446 regression: this test runs the REAL setup.sh under a temp HOME, and
# setup.sh invokes scripts/install-launchd.sh (real launchd, real gui domain).
# Pre-fix, install-launchd bootstrapped the REAL domain with temp-home plists
# whose paths die with this test's TMP dir — observed: provider-latency-
# tripwire registered to a deleted pi-setup-test.*/home path, runs=0 (#446).
# Two-layer defense: (1) this shim shadows the real launchctl so ANY call is
# recorded (exit 99 — a call is a test failure by definition); (2) the
# installer's own temp-HOME guard refuses before calling launchctl, so the
# shim log stays empty. A non-empty log or a missing guard message fails the
# test. The installer happy-path stays covered hermetically by
# scripts/install-launchd.test.sh (fake HOME + shim + ELDATO_ALLOW_TEST_HOME=1).
cat > "$TMP/bin/launchctl" <<'EOF'
#!/bin/bash
# #446: real launchctl must NEVER be reachable from this temp-HOME setup test.
echo "UNEXPECTED launchctl call: $*" >> "${LAUNCHCTL_LOG:?}"
exit 99
EOF
chmod +x "$TMP/bin/launchctl"
# #4672: keep patch-pi-retry.sh strictly inside $TMP so setup tests never touch the host Pi package.
unset PI_NODE_ROOT
cat > "$TMP/bin/pi" <<'EOF'
#!/bin/bash
exit 0
EOF
chmod +x "$TMP/bin/pi"
export LAUNCHCTL_LOG="$TMP/launchctl.log"
: > "$LAUNCHCTL_LOG"
export PATH="$TMP/bin:$PATH"
export HOME="$HOME_DIR"
export CODEX_HOME="$HOME_DIR/isolated codex"
cat > "$TMP/bin/codex" <<'EOF'
#!/bin/bash
touch "$HOME/unexpected-provider"
exit 1
EOF
chmod +x "$TMP/bin/codex"
case "$(command -v pi)" in "$TMP"/*) ;; *) fail "pi resolved outside fixture TMP: $(command -v pi)" ;; esac
case "$(command -v npm)" in "$TMP"/*) ;; *) fail "npm resolved outside fixture TMP: $(command -v npm)" ;; esac

# Run setup.sh from a clone path that does NOT contain "agent-infra", proving
# farm-link recognition is realpath-based, not substring-based.
ln -s "$ROOT" "$CLONE"

# Pre-created farm links, both spellings:
#   1. target via the clone path (no "agent-infra" substring) — old code missed this
#   2. target via the physical repo path (like the live farm) — old code passed by luck
mkdir -p "$DEST/extensions"
ln -s "$CLONE/extensions/mcp-client" "$DEST/extensions/mcp-client"
ln -s "$ROOT/extensions/shared"      "$DEST/extensions/shared"

# --- helpers --------------------------------------------------------------
# Assert no directory exists whose basename equals its parent's basename
# (the `dest/agents/agents` nesting signature) under $1.
check_no_nesting() {
  local base="$1" label="$2" found d
  found="$(find "$base" -type d -print 2>/dev/null | while IFS= read -r d; do
    if [ "$(basename "$(dirname "$d")")" = "$(basename "$d")" ]; then
      echo "$d"
    fi
  done)"
  if [ -n "$found" ]; then
    fail "$label: self-nesting directories found under $base:"
    echo "$found" >&2
  else
    echo "ok: no self-nesting under $base"
  fi
}

# Assert every materialized extension under $1 matches extensions/ byte-for-byte
# (single source of truth, issue #95). Entries named after $2... are skipped
# (they are farm symlinks in this run, not materialized copies). Test files are
# never shipped (pi-config wires only real extensions).
check_content_matches() {
  local dest_ext="$1" label="$2" base e s
  shift 2
  for e in "$ROOT"/extensions/*; do
    [ -e "$e" ] || continue
    base="$(basename "$e")"
    case "$base" in
      *.test.ts|*.spec.ts|*.test.js|*.spec.js) continue ;;
    esac
    for s in "$@"; do
      [ "$s" = "$base" ] && continue 2
    done
    [ -e "$dest_ext/$base" ] || { fail "$label: installed $base missing"; continue; }
    # ⛔ The installed copy is EXPECTED to differ from the source in exactly one way:
    # `setup.sh` sweeps test files OUT of the farm (#1509/#2841), so a nested
    # `*.test.ts` exists in `extensions/<dir>/` and not in the farm copy. Diffing
    # without excluding those names indicted a CORRECT copy — measured 2026-10-28,
    # 34 of this suite's 36 failures were this assertion and every one of them was
    # false, from the day #2849's sweep landed. The exclusion list is `setup.sh`'s own
    # executable-test set: one definition, used by the writer and by this assertion.
    if diff -rq -x '*.test.ts' -x '*.spec.ts' -x '*.test.js' -x '*.spec.js' \
         "$e" "$dest_ext/$base" >/dev/null 2>&1; then
      echo "ok: $label installed $base == extensions/$base"
    else
      fail "$label: installed $base differs from extensions/$base (stale copy!)"
    fi
  done
}

# Assert the #36/#101 fixes are present in the INSTALLED code (the exact drift
# issue #95 caught: fresh machines shipping pre-fix extensions).
check_fix_markers() {
  local ext="$1" label="$2"
  grep -q "getSubAgentPath" "$ext/subagent/index.ts" \
    || fail "$label: installed subagent missing getSubAgentPath (#101 fix not shipped)"
  grep -q "#36" "$ext/builtin-tools/index.ts" \
    || fail "$label: installed builtin-tools missing #36 PATH augmentation"
}

# #562 — merge-gate scripts farm parity: EVERY entry of `merge_gate_srcs` must be farmed to
# $DEST/scripts/ and byte-match the repo copy (the repo copy is CI-tested;
# production mints execute the ~/.pi copy — drift is a silent partial
# deployment of an enforcement-critical script).
# ⛔ THE ARRAY IS THE LIST, NOT THIS FUNCTION (P3, fresh review of #2288): this used to hard-code
# `record-review.sh`, so the SECOND member of the farm it was extended for (`review-pr.sh`, the seam
# that mints every `clean` record) drifted undetected by the very suite that exists to catch it.
# `farm_array_entries` is the one reader of a declared array (#1872), so a third member is covered
# the day it is declared.
check_record_review_farmed() {
  local label="$1"
  local entry dest declared=0 checked=0
  local line
  line="$(farm_array_entries merge_gate_srcs)"
  [ -n "$line" ] \
    || { fail "$label: could not read the merge_gate_srcs array from setup.sh (wrapped across lines?) — 0 declared entries must never read as clean"; return; }
  for entry in $line; do
    declared=$((declared+1))
    dest="$DEST/scripts/$entry"
    [ -f "$ROOT/scripts/$entry" ] \
      || { fail "$label: merge_gate_srcs declares '$entry' but scripts/$entry does not exist"; continue; }
    [ -f "$dest" ] \
      || { fail "$label: $entry not farmed into scripts/ (merge-gate farm missing or silently skipped)"; continue; }
    # ⛔ THE BIT IS PART OF THE CONTRACT (P3, fresh review of #2288): the lane brief and the
    # code-review skill tell a lander to TYPE this path, so a farmed-but-not-executable copy is a
    # seam nobody can invoke — and existence + byte-equality alone reported it clean, while
    # setup.sh discarded a failing `chmod +x` with `|| true`.
    [ -x "$dest" ] \
      || fail "$label: $entry is farmed but NOT EXECUTABLE ($dest) — a lander cannot type it"
    if diff -q "$ROOT/scripts/$entry" "$dest" >/dev/null 2>&1; then
      checked=$((checked+1))
    else
      fail "$label: farmed $entry differs from scripts/$entry (stale copy!)"
    fi
  done
  if [ "$checked" -eq "$declared" ] && [ "$checked" -gt 0 ]; then
    echo "ok: $label merge_gate_srcs farm byte-identical for $checked/$declared declared entries (#562)"
  fi
  # #1362 D1 — record-review.sh resolves its diff normalizer from a SIBLING
  # directory (`<script dir>/lib/diff-normalize.py`). Farming the producer
  # without the normalizer degrades it to the raw pre-#1362 digest, so the
  # sibling must be farmed too and byte-match the repo copy.
  local norm="$DEST/scripts/lib/diff-normalize.py"
  [ -f "$norm" ] \
    || { fail "$label: lib/diff-normalize.py not farmed into scripts/lib/ (#1362 normalizer farm missing)"; return; }
  if diff -q "$ROOT/scripts/lib/diff-normalize.py" "$norm" >/dev/null 2>&1; then
    echo "ok: $label farmed lib/diff-normalize.py == repo copy (#1362)"
  else
    fail "$label: farmed lib/diff-normalize.py differs from scripts/lib/diff-normalize.py (stale copy!)"
  fi
  # agent-infra#4105 — the SAME sibling contract for the code-identity helper, and it is not optional
  # decoration: absent, `code_identity_carry` returns 1 at its `[ -s "$CODE_IDENTITY_PY" ]` guard on
  # every head move, so the farmed recorder (the copy the merge rail actually runs) behaves exactly as
  # it did before #4105 while the repo copy the §21 vectors drive stays green.
  local ci="$DEST/scripts/lib/code-identity.py"
  [ -f "$ci" ] \
    || { fail "$label: lib/code-identity.py not farmed into scripts/lib/ — record-review.sh resolves it as its own sibling, so the #4105 code-identity carry arm would be INERT on this box"; return; }
  if diff -q "$ROOT/scripts/lib/code-identity.py" "$ci" >/dev/null 2>&1; then
    echo "ok: $label farmed lib/code-identity.py == repo copy (#4105)"
  else
    fail "$label: farmed lib/code-identity.py differs from scripts/lib/code-identity.py (stale copy!)"
  fi
}

# #1719 — the runner-label gate is the FALLBACK when GitHub-hosted CI is unhealthy: the launchd
# job com.tortoise.ci-runner-gate executes $DEST/scripts/ci_runner_gate.sh. Farming is what makes
# the REPO copy the copy that runs — without it the box keeps executing a hand-made duplicate (a
# merged fix never reaches it) and a second box has no fallback gate at all.
check_ci_runner_gate_farmed() {
  local label="$1"
  local dest="$DEST/scripts/ci_runner_gate.sh"
  [ -f "$dest" ] \
    || { fail "$label: ci_runner_gate.sh not farmed into scripts/ — the launchd job would execute a hand-made duplicate (#1719)"; return; }
  if diff -q "$ROOT/scripts/ci_runner_gate.sh" "$dest" >/dev/null 2>&1; then
    echo "ok: $label farmed ci_runner_gate.sh == repo copy (#1719)"
  else
    fail "$label: farmed ci_runner_gate.sh differs from scripts/ci_runner_gate.sh (stale copy!)"
  fi
}

# #1552 — pin the `fleet_srcs` farm's DECLARED list, because "the array says it" and "the box has
# it" are different claims and nothing sat between them. The loop that consumes the array SKIPS an
# entry whose repo file is absent (`[ -f "$f" ] || continue`), so a declared-but-unlanded entry fails
# SILENT; and the farm's whole purpose is that the REPO copy is the copy that RUNS, so a stale
# destination is the failure it exists against. 27 of the 36 entries joined in #1552 (the laptop-only
# lane layer: ask-owner.py, lane-guard.py, safe-send.sh, turn-classify.py, orchestrator-heartbeat.sh
# and the rest).
#
# ⚠️ SCOPE — what this guard does NOT cover, stated so nobody over-reads the green:
#   * It pins the DECLARED set only. The COMPLETENESS half — "is every producer of this layer
#     delivered by some farm array at all?" — is `check_producer_population` /
#     `check_producer_farm_declared` below, and since #1899 their SUBJECT is DERIVED from the exec
#     sites in the farmed consumers rather than hand-listed: a fresh farm came to carry every
#     CONSUMER without the executable it calls (five producers joined `fleet_srcs` on 2026-10-16
#     for exactly that reason), and a hand list could not contain the producer that had fallen out
#     (fail-open, #1899). Two remain a DECLARED gap, named there with their owning issue.
#   * It cannot see a stale DEPLOYED copy or an un-restarted long-lived process: it diffs repo bytes
#     against a $DEST that THIS run just populated. #1738 is the NEAR-MISS that prompted looking for
#     this gap, NOT an instance of it: #1738's own evidence records the deployed file as
#     BYTE-IDENTICAL to origin/main, so the DEPLOYED COPY WAS CURRENT (delivered by some path other
#     than this farm — `lane-watchdog.py` was in no farm array when #1738 was diagnosed; it joined
#     `fleet_srcs` in #1552) — what failed there was the
#     INVOCATION. (The mechanism WAS found, in a later comment on #1738 titled "Root cause — found,
#     and fixed in production": bash's parse-once semantics — the running loop had already parsed its
#     body, so the edited launch block was never reached. That is a DIFFERENT mechanism from
#     repo↔live identity, which is the point: #1738's deployed bytes were correct.) So #1738 must not
#     be cited as a repo↔live identity failure; that instrument is #1760/#1759's, not this one.
check_fleet_srcs_farmed() {
  local label="$1"
  local line entry dest checked=0 declared=0
  # ONE reader of the array (see `farm_array_entries`) — a second inline regex here is how the readers
  # diverge, and a reader that stops matching reports a farmed array as empty.
  line="$(farm_array_entries fleet_srcs)"
  [ -n "$line" ] \
    || { fail "$label: could not read the fleet_srcs array from setup.sh (wrapped across lines? — ci_runner_gate.test.sh reads it the same way)"; return; }
  for entry in $line; do
    declared=$((declared+1))
    [ -f "$ROOT/scripts/$entry" ] \
      || { fail "$label: fleet_srcs declares '$entry' but scripts/$entry does not exist — the farm skips it SILENTLY"; continue; }
    dest="$DEST/scripts/$entry"
    [ -f "$dest" ] \
      || { fail "$label: fleet_srcs entry '$entry' was NOT farmed into scripts/ (silent skip)"; continue; }
    if diff -q "$ROOT/scripts/$entry" "$dest" >/dev/null 2>&1; then
      checked=$((checked+1))
    else
      fail "$label: farmed $entry differs from scripts/$entry (stale copy!)"
    fi
  done
  # The summary must never print `ok:` on a run that failed entries (review: an `ok:` beside a
  # FAIL is the same false-clean read this whole function exists to close), so the prefix is
  # decided by the count, not printed unconditionally. `declared -gt 0` is required too: a
  # whitespace-only array (`fleet_srcs=( )`) makes the anchored sed capture " ", runs the loop
  # zero times, and would otherwise satisfy `0 -eq 0` and report a clean 0/0 — the maximal
  # silent skip reported as green (review finding, mutation-verified).
  if [ "$declared" -gt 0 ] && [ "$checked" -eq "$declared" ]; then
    echo "ok: $label fleet_srcs farm byte-identical for $checked/$declared declared entries (#1552)"
  else
    echo "PARTIAL: $label fleet_srcs farm verified only $checked/$declared declared entries (#1552)"
    # `PARTIAL:` is a summary line, not a failure token — so on its own the guard would still exit 0
    # on a zero-declared array (a sibling assertion catches it today only incidentally). Make the
    # summary authoritative: zero declared entries IS the failure.
    [ "$declared" -gt 0 ] \
      || fail "$label: fleet_srcs declared ZERO entries — array empty or unreadable, and 0/0 must never read as clean"
  fi
  # ⛔ ORDER MATTERS FOR ONE PAIR (#1872). The farm copies in ARRAY ORDER and `[ -f "$f" ] || continue`
  # skips a missing source, so a farm interrupted between these two files leaves a partial pair —
  # and only ONE direction of that pair is safe: a NEW `pr-doctor.py` beside an OLD `objective.py`
  # is refused at import by the driver's seam (loud), while a NEW beat beside an OLD driver is
  # silent, because the assertion lives in the driver. The array is otherwise unordered, so a
  # future "let's sort this list" edit would restore the silent window with the suite still green.
  # This turns that comment into a gate.
  local idx_driver=0 idx_classifier=0 i=0
  for entry in $line; do
    i=$((i+1))
    [ "$entry" = "pr-doctor.py" ] && idx_driver=$i
    [ "$entry" = "objective.py" ] && idx_classifier=$i
  done
  if [ "$idx_driver" -gt 0 ] && [ "$idx_classifier" -gt 0 ] && [ "$idx_driver" -gt "$idx_classifier" ]; then
    fail "$label: fleet_srcs lists objective.py ($idx_classifier) BEFORE pr-doctor.py ($idx_driver) — the\
 farm copies in array order, and only the driver-first order makes an interrupted farm FAIL LOUDLY\
 (the driver's import seam); the reverse order is silent (#1872)"
  fi
  # ⛔ AND ABSENCE IS NOT A PASS (#1872 review round 4). The order assertion above is VACUOUS when
  # either index is 0, so the pair needs a presence half too — but be honest about WHICH gate is
  # load-bearing here (#1872 review round 13 re-measured this on the merged tree): since #1899 the
  # DERIVED population gate in this same file already fails a deleted `pr-doctor.py`
  # (`producer(s) exec'd by a farmed consumer and DELIVERED BY NOTHING: pr-doctor.py`), because both
  # files are exec'd by farmed consumers. So the unique value of THIS block is the ORDER assertion,
  # which the derived gate does not check; the presence loop below is defence-in-depth for the pair,
  # and it stays because it names the consequence (a NEW beat beside an OLD driver is SILENT) rather
  # than a generic "undelivered producer". (Before the merge this suite was GREEN on that deletion —
  # that measurement is what motivated the block, and #1899 has since closed the same hole from the
  # other direction.)
  #
  # ⛔ AND USE THE SHARED READER, NOT A HAND-WRITTEN MATCH (#1872). `farm_array_entries` returns ONE
  # ENTRY PER LINE (`tr -s ' ' '\n'`), so a `case " $line " in *" $entry "*` test never matches — it
  # reported BOTH files absent while the array declared both, and the reversal run was green only
  # because that assertion is vacuous when either index is 0. `farm_declares` is the whole-word
  # membership idiom the rest of this file uses (a plain `grep -F` is satisfied by `pr-doctor.py.old`),
  # and it REQUIRES the explicit root: its signature is `<array> <entry> [repo-root]` and the body
  # reads `"$3"`, so a two-argument call is an unbound variable under this file's `set -u` (measured:
  # BOTH files were reported absent while the array declared both).
  for entry in pr-doctor.py objective.py; do
    farm_declares fleet_srcs "$entry" "$ROOT" \
      || fail "$label: fleet_srcs no longer declares '$entry' — the PAIR of driver/classifier\
 is undelivered, and its drift is exactly what the import seam refuses at runtime (#1872)"
  done
}

# #5135 — red-triage.py's delivery is NESTED in fleet_srcs, not FLAT in mcp_harness_srcs: it resolves
# its only sibling as `Path(__file__).with_name("spend-governor.sh")`, and that sibling resolves
# `../lib/box.sh` (farmed by lib_srcs). A flat copy in `$DEST/scripts/` would look for its governor at
# `$DEST/scripts/spend-governor.sh`, and a flat governor would look for `$DEST/lib/box.sh` — a
# directory nothing writes. Pin the decision AND the deployed sibling chain, so neither a missing
# entry nor a move to the flat array reads as delivered.
check_red_triage_farmed() {
  local label="$1"
  local before="$FAILURES"
  local src="$ROOT/scripts/orchestrator-harness/red-triage.py"
  local dest="$DEST/scripts/orchestrator-harness/red-triage.py"
  local gov_src="$ROOT/scripts/orchestrator-harness/spend-governor.sh"
  local gov_dest="$DEST/scripts/orchestrator-harness/spend-governor.sh"
  local box_src="$ROOT/scripts/lib/box.sh"
  local box_dest="$DEST/scripts/lib/box.sh"
  farm_declares fleet_srcs "orchestrator-harness/red-triage.py" "$ROOT" \
    || fail "$label: fleet_srcs no longer declares orchestrator-harness/red-triage.py (NESTED) — the sibling-preserving delivery entry is gone (#5135)"
  if farm_declares mcp_harness_srcs "red-triage.py" "$ROOT"; then
    fail "$label: red-triage.py is declared in mcp_harness_srcs — that farms FLAT into \$DEST/scripts/ and breaks Path(__file__).with_name('spend-governor.sh'); one delivery decision only (#5135)"
  fi
  if _harness_not_farmed_pinned "red-triage.py"; then
    fail "$label: red-triage.py is in HARNESS_DIR_NOT_FARMED — it IS delivered NESTED by fleet_srcs, so the pin contradicts the farm (#5135)"
  fi
  [ -f "$src" ] || { fail "$label: scripts/orchestrator-harness/red-triage.py no longer exists — the farm declaration is STALE (#5135)"; return; }
  [ -f "$dest" ] || { fail "$label: red-triage.py not farmed at \$DEST/scripts/orchestrator-harness/ (NESTED) — a farm-only box gets NO SUCH FILE (#5135)"; return; }
  diff -q "$src" "$dest" >/dev/null 2>&1 \
    || fail "$label: farmed orchestrator-harness/red-triage.py differs from its repo copy (stale copy!)"
  grep -Fq 'Path(__file__).with_name("spend-governor.sh")' "$dest" \
    || fail "$label: deployed red-triage.py no longer resolves its spend-governor.sh sibling via Path(__file__).with_name — the nested placement contract changed (#5135)"
  [ -f "$gov_dest" ] || { fail "$label: red-triage.py sibling spend-governor.sh missing at \$DEST/scripts/orchestrator-harness/ — Path(__file__).with_name('spend-governor.sh') would find nothing on a farmed triage launch (#5135)"; return; }
  diff -q "$gov_src" "$gov_dest" >/dev/null 2>&1 \
    || fail "$label: farmed orchestrator-harness/spend-governor.sh differs from its repo copy (stale copy!)"
  [ -f "$box_dest" ] || { fail "$label: spend-governor.sh dependency lib/box.sh missing at \$DEST/scripts/lib/box.sh — its ../lib/box.sh sibling is broken on a farm-only box (#5135)"; return; }
  diff -q "$box_src" "$box_dest" >/dev/null 2>&1 \
    || fail "$label: farmed lib/box.sh differs from its repo copy (stale copy!)"
  if [ "$FAILURES" -eq "$before" ]; then
    echo "ok: $label red-triage.py is farm-delivered NESTED with spend-governor.sh beside it and lib/box.sh at ../lib (#5135)"
  fi
}

# ---------------------------------------------------------------------------------------------
# #1552 + #1899 — PRODUCER COMPLETENESS, and its population is DERIVED, never hand-listed.
#
# `check_fleet_srcs_farmed` above can only pin whatever the arrays DECLARE, so it reports a clean
# "N/N" for a farm whose CONSUMERS are all present and whose PRODUCERS are all undelivered (measured
# 2026-10-16: the lane layer's producers were in NO farm array, so a fresh `$DEST/scripts` got
# `pr-doctor.py`/`lane-scan-fallback.sh` without the `lane-actions.py` they exec, `cadence-timer.sh`
# without `cadence-nudge.sh`, `live-workspaces-publisher.py` without `publish-live-workspaces.py`, and
# `orchestrator-heartbeat.sh` without `objective.py`). #1552 added this check to close that half.
#
# #1899 — THE SUBJECT WAS THE DEFECT. Until #1899 that check's subject was a HAND-WRITTEN list of
# seven, chosen by measurement rather than by the set of producers actually exec'd, so it could not
# contain the one producer that had already fallen out. Measured on `origin/main` at #1899:
#
#   scripts/orchestrator-heartbeat.sh:636 — a `fleet_srcs` consumer — execs
#     TRV=$(/usr/bin/python3 "$HOME/.pi/agent/state/lane-triage.py" 2>/dev/null) \
#       && eval "$TRV" || log "NOTE triage unavailable -- mechanical verdicts stand"
#
# `lane-triage.py` is no repo file (that exec site is its only reference in a farmed consumer) and is in
# NO farm array, `setup.sh` never creates `$DEST/state/`, and the exec site fails SILENTLY — while the
# gate printed its whole verdict over a SEVEN-name subject:
#   DECLARED-GAP: run1 lane producers in a farm array: 5/7 (2 not carried here, owned by #1553: …) (#1552)
# (`ok: run1 all 7 …` is the same function's clean arm, taken on a tree without those two exemptions.)
# Both lines are truthful ABOUT THE SUBJECT and blind to the 8th producer, which the subject structurally
# could not contain: the gap it disclosed was a gap in the HAND LIST, not in the farm. An instrument
# whose population cannot contain the producer it was written for is fail-open no matter which of its two
# arms it prints (category A, #1899).
#
# THE FIX IS THE POPULATION, NOT ONE MORE NAME. `derive_lane_producers` walks the EXEC SITES: it
# starts from every file a farm array delivers — plus `LAUNCHD_ENTRY_PRODUCERS`, the one production
# entrypoint whose caller is not in this repo — and closes TRANSITIVELY over the producers those
# files exec. Adding an exec site now changes the derived set, and the set is PINNED
# (`LANE_PRODUCERS_CANONICAL`) so the change must be DISPOSITIONED — delivered by a farm array,
# exempted with an owning issue, or named as a `state/` residual with an owning issue — never
# absorbed — into `LANE_PRODUCERS_EXEMPT` (deliverable but withheld), or
# `LANE_PRODUCERS_STATE_RESIDUAL` / `LANE_PRODUCERS_FOREIGN_RESIDUAL` (a class the farm cannot carry) —
# never. A hand list can fall behind the code; a derivation cannot fall behind itself.
#
# ⛔ THE EXTRACTION FORMS ARE THE DECLARED SURFACE, and every one is PROVEN LIVE by the `forms-probe`
# below. A static scan cannot see a syntax it does not know, and that is the one blind spot this
# design keeps — stated here so it is not mistaken for "covers everything":
#   F1  bash sibling     "$SCRIPTS/<n>"  "${SCRIPT_DIR}/<n>"  "${SCRIPTDIR}/<n>"  "$SCRIPTS/lib/<n>"
#   F2  bash self-dir    "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/<n>" and the bare
#       "$(dirname "${BASH_SOURCE[0]}")/lib/<n>" spelling (pi-reap-idle.sh:138)
#   F3  agent-dir path   any `agent/scripts/<n>` (flat farm dest) or `agent/state/<p>` — spelled
#       absolutely, so `"$HOME/.pi/agent/scripts/objective.py"` (cadence-nudge.sh:292) is seen too
#   F3b agent-dir join   the same path as a python join LIST, one segment per argument
#       (`os.path.join(HOME, ".pi", "agent", "scripts", "lane-status.py")`; the RETIRED
#       `retired/queue-dispatch.py:93-94` carried two of them until #1874)
#   F4  python scripts   os.path.join(SCRIPTS|SCRIPT_DIR|HERE, "…"[, "…"])  — every alternative probed,
#       and a MULTI-SEGMENT join is re-joined with `/` (`join(SCRIPTS,"lib","x.sh")` -> `lib/x.sh`)
#   F4c python self-dir  os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib", "<n>") — the
#       python counterpart of F2, LIVE at lane-watchdog.py:94-95 (and at the RETIRED
#       `retired/queue-dispatch.py` until #1874)
#   F4b python f-string  f"{SCRIPTS|SCRIPT_DIR|HERE}/<n>"  and  f"{STATE|STATE_DIR}/<n>"
#       (turn-classify.py:929, turn-end.py:310) — the SAME destination in a different syntax, and the
#       spelling two consumers already use, so a new exec site beside them is not a theoretical case
#   F5  python state     os.path.join(STATE|STATE_DIR, "<n>")          — every alternative probed
#   F7  python pathlib   Path(SCRIPTS|SCRIPT_DIR|HERE|STATE|STATE_DIR) / "<n>" (8 modules under scripts/
#       already `import pathlib`) — a division expression, not a call, so F4's regex cannot see it
#   F8  bash state       "$STATE/<p>"  "${STATE}/<p>"  "$STATE_DIR/<p>" — the state class's F1
#       (its last LIVE instance was the beat's `$STATE/queues/refresh-queues.py`, retired with the
#       lane-table dispatcher by #1874; the form stays because the class can reappear in any farmed
#       consumer, and the forms-probe below proves the extractor synthetically, not from a live site).
#       It needs its OWN form, not an F1 alternative, because the class must come out `state:`; the sub-path is KEPT
#       (the F5 residual), so `queues/<n>` and a flat `<n>` never collapse into one entry
#   F6  foreign absolute a `/Users|/home/.../<dir>/<n>.py|sh` that is NOT the agent dir: a consumer exec'ing
#       a file from ANOTHER checkout — `session-postmortem.sh:27` (eldato's `scripts/`) and
#       `safe-send.sh:146` (tortoise's `tools/cmux_dispatch.py`), which is WHY this form is
#       directory-agnostic. The farm cannot deliver these, so they are DISCLOSED, never silently absorbed.
#       ⛔ BOTH live instances have now LEFT this class by being FIXED, not by the form narrowing: #1921
#       vendored the postmortem producer as a `lib:` sibling, and #1957 replaced `safe-send.sh`'s single
#       absolute literal with an ordered CANDIDATE LIST (`scripts/lib/cmux-dispatch-path.sh`) whose first
#       entry is the FARM DESTINATION — so the derivation now reports `script:cmux_dispatch.py`
#       (undelivered here, disclosed with an owner) instead of a `foreign:` path one box happens to have.
#       The form stays: the class can reappear in any farmed consumer, and a path DOCUMENTED counts.
#
# ⛔ ONE CLASSIFIER, NOT SIX. Every form whose match is a BARE RELATIVE NAME funnels it through
# `_producer_kind` (F4, F4b, F4c, F5, F7, F8), so `lib/<n>` means `lib:` and `<sub>/<n>` means `other:` in all
# of them. (F3, F3b and F6 classify with `sed`, not through
# the classifier — that is deliberate: they match an ALREADY-qualified shape, and F3's `agent/scripts/<sub>/<n>`
# therefore lands on `script:<sub>/<n>` — with ONE deliberate exception, `agent/scripts/lib/<n>` -> `lib:<n>`,
# which mirrors the classifier so a library path documented in a consumer is not misfiled as an undelivered
# `script:lib/<n>` (live: tools/fleet/lane_liveness.py:99 documents `~/.pi/agent/scripts/lib/pid-identity.sh`). That is why the `script:fleet/<n>` delivery branch exists below, and
# it is probed: do not delete it as unreachable.) The join forms used to hardcode `script:`, which filed
# `os.path.join(SCRIPTS,"lib","x.sh")` under `script:lib/x.sh` — neither delivered nor disclosed, and invisible
# to the pin (which only sees what the scan FINDS), so the SUMMARY stayed `0 undelivered-and-undisclosed`. A `..` the normalization cannot resolve is DROPPED by that classifier,
# never guessed into an entry — the `forms-probe` fixture keeps one and asserts it is absent.
#
# ⚠️ DECLARED RESIDUALS of the extraction — do not describe these as covered:
#   ⛔ THE FIRST ONE HAS A LIVE MEMBER ON THIS TREE, so none of them is hypothetical:
#     `scripts/cloud-cell-quiesce.sh` (farmed) locates `cloud-cell-supervisor.sh` by trying
#     `"$REPO/scripts/…"`, `"$O/…"` and two `/tmp/<repo>/scripts/…` paths — a variable-held prefix and
#     a cross-repo path, i.e. residual (1) and residual (4) at once.
#     ⛔ THE DELIVERY HALF IS NO LONGER THE PROBLEM, AND THE REASON MOVED. `cloud-cell-supervisor.sh`
#     IS farmed by this landing (`fleet_srcs`, #1938), so a fresh farm DOES receive it at
#     `$DEST/scripts/cloud-cell-supervisor.sh`. What still fails is the quiesce's OWN CANDIDATE LIST:
#     it never looks in `$DEST/scripts/`, so on a farm-only box with no clone it still prints
#     `supervisor: <none found — will start tmux directly>` and falls back to `tmux kill-server`.
#     ⛔ That is the residual now, recorded rather than papered over. Adding `$DEST/scripts` to that
#     list is NOT done here: it changes what the quiesce will EXEC on a box where both a clone and a
#     farm exist, which is a behaviour decision of its own, not a side effect of a farm entry.
#     (The degradation is safe — the unbudgeted `tmux kill-server` still sweeps — which is why this
#     can stay a recorded residual rather than a blocker.)
#   (1) a path PREFIX held in a variable set elsewhere (`X="$HOME/foo"; "$X/scripts/y.sh"`),
#   (2) a producer reached through a registry/plugin table,
#   (3) a `..`-relative join that is not `../scripts/` (e.g. the python `os.path.join(here, "..",
#       "..", "scripts", ...)` form) — the producer it reaches is still in the population when any
#       OTHER site names it, which is how `lib:pid-identity.sh` is held today,
#   (4) a cross-repo path NOT spelled `/Users|/home` (e.g. `$HOME/other-repo/scripts/x.sh`),
#   (5) an F5 `state/` producer is keyed on its BASENAME (the join prefix lives in another variable), so
#       two same-named state files reached only that way would collapse to one entry — an F3-spelled one
#       keeps its sub-path and cannot.
# A match inside a COMMENT counts on purpose: a path DOCUMENTED in a consumer is still a path the
# fleet depends on being delivered.
#
# ⚠️ THE `state/` CLASS — `setup.sh` never creates or copies into `$DEST/state/` (no `mkdir`/`cp`
# target there; measured at #1899), so a `state/`-resident producer is undelivered on EVERY fresh
# farm: the consumer is farmed, and broken. The farm cannot close that by copying — the file has to
# exist in the repo first (#1552 is the umbrella). Each one is therefore NAMED with the issue that
# owns it, and an UNNAMED one FAILS, so a new `state/` exec site cannot enter silently.
# `lane-verdict.py` had no owner anywhere until this derivation found it: `lane-actions.py:80,1530`
# loads it as the verdict-key loader and silently degrades to `RULE` without it.
# #1874 retired `claim.py`'s and `queues/refresh-queues.py`'s only consumers (the lane-table
# dispatcher and the beat's refresh step), so both LEFT this class in the same landing: an entry here
# for a producer nobody execs is STALE, and the stale check below FAILS on it.
LANE_PRODUCERS_STATE_RESIDUAL="lane-confirm.py:#1797 lane-triage.py:#1553 lane-verdict.py:#1552"
# ⚠️ THE `foreign/` CLASS — a producer a farmed consumer execs from ANOTHER checkout by absolute
# path. Delivered by that repo's own process, never by this farm, and absent from every box that
# lacks the checkout — so it is DISCLOSED with an owner and an undisclosed one FAILS. Measured
# 2026-10-17: TWO sites, ONE after #1921. `session-postmortem.sh:27` defaulted to the eldato repo's
# `scripts/postmortem.sh`, and that consumer then wrote a postmortem whose transcript-pattern section
# was replaced by a one-line "not found" note, on every box but the owner's (#1921) — #1921 VENDORED
# that producer as `scripts/lib/transcript-patterns.sh` and the consumer now resolves it as a SIBLING,
# so the site is gone and with it the `foreign:postmortem.sh` entry: the producer is `lib:` now, not
# foreign. `safe-send.sh:146` ran a CROSS-CHECKOUT `…/tortoise/tools/cmux_dispatch.py` — and this
# class's first form required the
# parent directory to be `scripts/`, so that one was invisible while the line above claimed the class was
# complete: the widening is #1899's (PR #1958), and it is why the form is directory-agnostic now.
# ⛔ #1957 then REMOVED that site — the second member to leave this class by being FIXED: the consumer
# resolves the producer from an ordered candidate list (`scripts/lib/cmux-dispatch-path.sh`) whose first
# entry is the FARM DESTINATION, so the derivation reports `script:cmux_dispatch.py` (delivered by no
# array HERE, disclosed in `LANE_PRODUCERS_EXEMPT` with #1957 — the same disposition `ai_pr_status.py`
# has, because this repo does not contain the file and no array can carry it). A missing producer is now
# REFUSED with the full list of paths tried, in place of running an interpreter against a literal that
# only one box happened to have.
LANE_PRODUCERS_FOREIGN_RESIDUAL="nonblocking-dispatch.sh:#4067 orch-loop.sh:#2413"
# `orch-loop.sh` joined this class on 2026-11-06 with agent-infra#2413 (PR #3413). It is NOT a delivered
# producer and NOT a farm gap this PR can close: the entry comes from `watchdog-loop.sh`'s own MEASURED
# example of where the controller lives on a Mac — `bash /home/cmux/harness/<sha>/scripts/
# orchestrator-harness/orch-loop.sh` — which the derivation reads as a cross-checkout exec site. That
# path is rendered by the harness deploy (`install.sh`'s `HARNESS_PIN_DIR`), not by any `fleet_srcs`
# entry, so this farm can never carry it. ⛔ NO ISSUE TRACKS *WHETHER* the pinned harness entry points should
# ever be farmed — that question is undecided — and the earlier pointer here was WRONG: it named #1938,
# which is the SUPERVISOR-delivery residual this PR closes on merge and which never covered `orch-loop.sh`
# — a reader following it landed on an issue about a different file. The DISCLOSURE itself is owned, by the
# `LANE_PRODUCERS_FOREIGN_RESIDUAL` value two lines up: `orch-loop.sh:#2413` (the class was widened for it
# on 2026-11-06, PR #3413), and the gate's own remedy names that owner — so do not read the sentence below
# as claiming this entry is unowned; it is owned, and only the FARMING question is open.
# The disclosure stands on its own as the record: `orch-loop.sh` is a `foreign:` producer (another
# checkout), delimited by `LANE_PRODUCERS_FOREIGN_RESIDUAL` above, and whether the pinned harness entry
# points are ever farmed is undecided rather than owned. The site only becomes VISIBLE here because
# this PR is what first farms `orchestrator-harness/watchdog-loop.sh` — before it, the consumer was
# outside the scanned population.
# DISCLOSED with an owner, which the gate's own remedy names, instead of left as an undelivered
# producer that only shows up on a fresh box.
# `nonblocking-dispatch.sh` joined on 2026-11-20 with agent-infra#4067 — the SAME class as `orch-loop.sh`,
# and it entered for the same reason: the one site the derivation sees is a MEASURED example, not a farmed
# path. `scripts/pr-doctor.py:2520` quotes a real verdict line (`VERDICT=UNDELIVERED next=repair-chain
# chain=/home/cmux/orchestrator/nonblocking-dispatch.sh`), and that absolute path is the DISPATCHER'S
# DEPLOYED location — `$O`, seeded from the CLONE's harness dir by the cross-box deploy
# (`scripts/deploy-crossbox.sh:153` `cp -p "$H"/*.sh "$O"/`, `$H` set at `:43`), and from the PIN by
# `scripts/orchestrator-harness/deploy-harness.sh:504` (temp+rename) — two callers, one destination.
# `scripts/orchestrator-harness/install.sh:1725` is NOT the installer: it is the DRIFT list that asserts each
# of these files IS present in `$O` (`:1740-1741` `[ -f "$O/$f" ] || DRIFTED` then `diff -q "$SHIPPED/$f"`),
# which is the evidence that the dispatcher is part of the deployed set. NO farm array in
# `pi-bootstrap/setup.sh` delivers it (measured 2026-11-20: `rg -n 'nonblocking-dispatch' pi-bootstrap/setup.sh`
# → no entry, rc 1).
# ⛔ AND A FARM COULD NOT SUBSTITUTE FOR THE CLONE EVEN IF ONE DID: every flat farm entry is written to
# `$DEST/scripts/<base>` (`pi-bootstrap/setup.sh:1185` `dest="$DEST/scripts/$base"`), a DIFFERENT path from
# the `$O` the derived edge names — so a registration would leave THIS `foreign:` entry intact (the derived
# set would still contain it, and the gate would still be red) while putting a SECOND, independently-drifting
# copy of the dispatcher on the box, which is #4067's titled defect rather than a fix for it. (`setup.sh:666`
# states the neighbouring `graph_srcs` hazard — "a pair declared in BOTH is copied twice" — but the DESTINATION
# mismatch above is what decides this one; do not cite the duplication hazard as the reason.)
# ⛔ THE RESIDUE HAZARD: this entry records a FACT, it does not fix the DIVERGENCE that #4067 is titled for
# (each cell runs whatever its own checkout carries, which is how pi-cell-3 held a `T="${4:-3000}"` literal).
# The stale-disclosure check below DOES catch the site MOVING OUT of the clone: the derivation then stops
# yielding `foreign:nonblocking-dispatch.sh`, and the entry reads declared-but-NOT-APPLIED. It does NOT catch
# a farm array starting to deliver the file — the `foreign)` arm of the applied-record case consults only
# this list and never a delivery lookup, so the entry would stay APPLIED and the run green. That asymmetry is
# why the deletion is owed by the CHANGE, not by the check: delete this entry in the same change that lands a
# delivery mechanism for the path `pr-doctor.py` names, so the record cannot outlive its reason (#1899).
# ⚠️ DELIVERABLE producers still withheld from every farm array, both owned by #1553 and unchanged
# from #1552/#1795: `lane-status.py`'s DESTINATION copy is AHEAD of the repo (1993 repo / 2005 live
# lines at the 2026-10-15 measurement; the live copy carries the #1777 abstention text), so farming
# the repo copy would OVERWRITE the running classifier; and `heartbeat-loop.sh` is byte-identical but
# held back only because `lane-status.py` is. #1553 declares both in `lane_root_srcs`; when it lands
# both take the membership branch and this list becomes STALE, which the stale check below FAILS —
# delete the entries then, so the exemption cannot outlive its reason.
# `repo-target.sh` joined on 2026-11-01 (#3174) — a DISCLOSED GAP, not a delivery, and the reason is a
# DERIVATION defect rather than a farm one. A farmed consumer names it through the ORCHESTRATOR payload
# (`install-repair-service.sh`: `"$HERE/orchestrator-harness/repo-target.sh"` then `"$O/repo-target.sh"`),
# and the derivation does not model `$O` as a destination: an `$O/<n>` join classifies as `script:<n>`,
# i.e. as if it were flat in `$DEST/scripts/`, where no array carries it. In reality `$O` is filled by
# `deploy-mac-orchestrator.sh`'s whole-directory archive of `scripts/orchestrator-harness/` — the same
# surface that delivers `brief-gate.sh`/`capacity.sh` through the `other:` branch above. Exempting here
# keeps the gap NAMED (DECLARED-GAP, never a silent delivery) until #3174 decides between modelling `$O`
# as its own kind in `derive_lane_producers` and adding an `harness_srcs` farm array. It cannot outlive
# its reason: the stale-disclosure check FAILS the moment it becomes delivered.
#
# `install-ci-runner-x64.sh` and `runner_autoscale.py` joined on 2026-10-30 (#2403), because THIS PR
# farms a NEW consumer that reaches both: `fleet_srcs` now carries `install-runner-autoscale-timer.sh`,
# which resolves the pass it schedules and the provisioner that pass fills with. NO farm array can
# deliver them as declared today — `fleet_srcs` sources FLAT `scripts/<base>` while the pass lives at
# `scripts/orchestrator-harness/runner_autoscale.py`, and the provisioner lives in `tools/`. They are
# therefore WITHHELD, not re-pinned: every box resolves the pass from a checkout first
# (`$INFRA_ROOT/scripts/orchestrator-harness/`, `$AGENT_INFRA_PATH/...`), and the `${HOME}/.pi/agent/
# scripts/` candidate is the last resort — the same shape as `lane-status.py` above, where farming a
# repo copy would overwrite a live one. #2403 owns whether the pass is farmed; until it is decided, an
# undeclared entry here would grow the `DELIVERED BY NOTHING` set by two names while the PR reported
# itself clean (measured: this landing adds exactly `script:install-ci-runner-x64.sh` and
# `script:runner_autoscale.py` to it).
# `cloud-cell-doctor.sh` was EXEMPTED HERE on 2026-11-06 (#3530) and is now DELIVERED instead — the
# exemption is GONE because its stated reason was false. It read "it does not exist at
# `scripts/cloud-cell-doctor.sh` at all … whose file list is not one of FARM_ARRAYS": but
# `mcp_harness_srcs` IS in `FARM_ARRAYS` below, and it is precisely the src-one-down / dest-flat array
# that writes `$INFRA_ROOT/scripts/orchestrator-harness/<base>` to `$DEST/scripts/<base>` — exactly
# the path `cloud-cell-supervisor.sh`'s `doctor_path()` resolves as
# `$(dirname "$SUP_SELF")/cloud-cell-doctor.sh` (:4530), and `run_role` `die`s without it (:4550).
# The doctor is now a member of that array, so it arrives beside the farmed supervisor.
# ⛔ THE FALSE BLOCK THIS REMOVED is why it matters and must not come back: the `script)` disposition
# branch below enumerated FOUR flat arrays and not `mcp_harness_srcs`, so farming the doctor and
# dropping this exemption went RED — `DELIVERED BY NOTHING: cloud-cell-doctor.sh` — over a file
# `setup.sh` then delivers. That was the in-file "natural remedy for a false block is to widen the
# exemption list, i.e. to weaken the gate" hazard firing for real. The branch now consults every flat
# array `FARM_ARRAYS` names.
LANE_PRODUCERS_EXEMPT="lane-status.py:#1553 lane-relaunch.py:#1553 heartbeat-loop.sh:#1553 install-ci-runner-x64.sh:#2403 runner_autoscale.py:#2403 repo-target.sh:#3174 ai_pr_status.py:#2413 cmux_dispatch.py:#1957"
# A ROOT of the derivation rather than a producer found by it: `heartbeat-loop.sh` is run by a launchd job
# on the owner's box (no plist template in this repo names it; the label `com.tortoise.heartbeat-loop`
# appears only in a comment at scripts/lane-status.py:41) and NO farmed consumer execs it (measured at
# #1899: zero exec sites, comments only). Every
# entry here is REPORTED as a producer as well as scanned, because it must be delivered too. Without
# this root the derivation would silently DROP `lane-watchdog.py` — exec'd ONLY by it — i.e. lose two
# producers the old hand list covered; that is the same error in the other direction, and it would
# read as a clean smaller population.
LAUNCHD_ENTRY_PRODUCERS="heartbeat-loop.sh"
# The farm arrays whose DELIVERED files are derivation roots, and the REPO directory each one reads
# its entries from. `fleet_tools` is the odd one: it is farmed from `tools/fleet/` into
# `$DEST/scripts/fleet/`, so its consumers exec producers from a destination neither `fleet_srcs` nor
# `lib_srcs` describes. A `*_srcs`/`fleet_tools` array that setup.sh declares but this list omits FAILS
# the run (`declared_farm_arrays`, below) — the root set is checked, not trusted.
# ⚠️ ROOTS DELIBERATELY OUT OF SCOPE, named so the gap is visible: (a) setup.sh's DIRECTORY-GLOB farm
# into `$DEST/scripts/checkout-hygiene/` (a loop over `scripts/checkout-hygiene/*`, not an array — no
# entry list exists to pin), and (b) `pi-bootstrap/cell-install.sh`'s own `lane_srcs`/`FARM_LAYOUT`,
# which is a DIFFERENT installer with its own destination layout. A producer exec'd only from one of
# those is not in this population; extending here means teaching `farm_source_dir` that destination.
FARM_ARRAYS="fleet_srcs merge_gate_srcs fleet_tools lane_root_srcs lib_srcs graph_srcs mcp_harness_srcs mcp_module_srcs"
farm_source_dir() { # <array-name> -> the repo dir its entries are read from
  case "$1" in
    lib_srcs)    printf 'scripts/lib' ;;
    fleet_tools) printf 'tools/fleet' ;;
    # #3486 farms `lane_registry.py` FLAT into `$DEST/scripts/` from the harness subdirectory, so its
    # SOURCE dir is one down even though its destination is not — the reason it is its own array and
    # not a `fleet_srcs` member (that array resolves every source as `$INFRA_ROOT/scripts/$base`).
    # `cloud-cell-doctor.sh` rides the same array and the same src-one-down / dest-flat shape, which is
    # the destination `cloud-cell-supervisor.sh`'s `doctor_path()` resolves beside itself.
    # ⛔ THIS ARM IS PROBED, not merely asserted: PROBE_CLOSURE declares an `mcp_harness_srcs` root whose
    # source lives at `scripts/orchestrator-harness/` and which execs a producer. Delete this arm and
    # that root resolves to `scripts/mcp-root.py` (absent) → skipped → its producer silently leaves the
    # population → the closure comparison names it. Without that probe the arm was UNFALSIFIABLE: the
    # only live entry (`lane_registry.py`) execs nothing, so no mutation of this diff could redden it
    # (#3442 rule 3, the inert-assertion class).
    mcp_harness_srcs) printf 'scripts/orchestrator-harness' ;;
    mcp_module_srcs) printf 'mcp-servers/orchestrator' ;;
    *)           printf 'scripts' ;;
  esac
}
# The DESTINATION KIND a farm array writes into — the other half of the fact `farm_source_dir` carries,
# and the one the delivery ladder needs. Read BY NAME from `FARM_ARRAYS` (see `delivered_flat`), so a
# new flat array is consulted the moment it joins the list — which the root-set floor below already
# requires of every array setup.sh declares.
# ⛔ EACH KIND IS READ OFF setup.sh's OWN COPY-LOOP DESTINATION, not guessed and NOT cited by line
# number: `flat` is `dest="$DEST/scripts/$base"`, `lib` is `dest="$DEST/scripts/lib/$base"`, `fleet`
# is `dest="$DEST/scripts/fleet/$base"`. The arrays are named here rather than the lines because the
# lines DRIFT on every rebase — an earlier head of this comment cited `:647/:692/:959/:1001/:760/:852`
# and ALL SIX were stale within one base move, which is the same defect class as a stale pin (a
# comment a next lane quotes as authority must still be true). Re-derive with
# `grep -n '<array>=(\|dest="$DEST/scripts' pi-bootstrap/setup.sh` if a line is ever needed.
# ⛔ EVERY ARRAY IN `FARM_ARRAYS` IS NAMED BELOW, and `unknown` is the default. The previous version
# defaulted to `flat`, which was a FALSE PASS in the one direction this gate exists to refuse: an
# array added to `FARM_ARRAYS` that writes a SUBDIRECTORY (`$DEST/scripts/lib/<n>`) was unknown here,
# read as `flat`, and therefore CREDITED with delivering `<n>` where `$DEST/scripts/<n>` does not
# exist — a `script:<n>` producer reading DELIVERED over nothing. The comment above it claimed the
# default was fail-CLOSED ("false-BLOCKS loudly … instead of reading as delivered"); it was inverted.
# Two independent guards now make the promise true, and neither relies on the default being lucky:
# `delivered_flat` credits ONLY `flat` (so `unknown` can never be a false PASS), and
# `check_farm_dest_kinds` below FAILS LOUDLY naming every `unknown` member (so an unmapped array
# cannot be silently skipped either). Probe: `dest-kind-probe`.
# ⛔ A PROBE SEAM, and it is EMPTY in every real run. It exists because the ladder probe needs a
# SYNTHETIC flat array, and a probe that adds its own name to the map above would be testing the MAP
# instead of the ladder — the exact hand-list circularity the ladder probe was written to break. The
# seam can only ever supply a KIND for a name the probe itself passed; it cannot add a name to any
# list, so a `delivered_flat` reverted to a fixed list still reddens `ladder-probe` (that list would
# not contain `zz_flat_srcs` at all). (`cap_int_seam` is the same shape, for the same reason.)
FARM_DEST_KIND_SEAM=""
farm_dest_kind() { # <array-name> -> flat | lib | fleet | unknown
  local a="$1"
  if [ -n "$FARM_DEST_KIND_SEAM" ]; then
    case " $FARM_DEST_KIND_SEAM " in *" $a "*) printf 'flat'; return 0 ;; esac
  fi
  case "$a" in
    fleet_srcs|merge_gate_srcs|lane_root_srcs|graph_srcs|mcp_harness_srcs|mcp_module_srcs) printf 'flat' ;;
    lib_srcs)    printf 'lib' ;;
    fleet_tools) printf 'fleet' ;;
    *)           printf 'unknown' ;;
  esac
}
# ── THE HARNESS-DIRECTORY CENSUS (agent-infra#4388) ───────────────────────────────────────────────
# ⛔ THE GAP THIS CLOSES, MEASURED. #4388 merged `scripts/orchestrator-harness/spend-governor.sh` and
# `docs/ops/spend-governor.md`, and NO farm array declared the tool: `grep -c spend-governor
# pi-bootstrap/setup.sh` was 0, so no farm ever delivered it and `~/.pi/agent/scripts/orchestrator-harness/`
# held three files. EVERY gate in this repo was green over that:
#   * `check-farm-drift.sh` grades the files the farm DECLARES against the deployed tree. A name in no
#     array is not graded at all, so an unshipped tool reads as "nothing to compare" — the
#     absence-is-not-evidence class, one level up from the one that file documents;
#   * the exec-site derivation below only reaches a producer some FARMED consumer EXECS, and this tool
#     had no callers anywhere (measured: 0 references outside its own three files), so no scan saw it.
# ⛔ A DIRECTORY-WIDE RULE IS WRONG HERE, and this arm does not implement one. `scripts/orchestrator-harness/`
# is delivered WHOLESALE to `$O` — by `deploy-mac-orchestrator.sh`'s archive of the directory,
# `scripts/orchestrator-harness/deploy-harness.sh`, and `pi-bootstrap/cell-install.sh`'s own layout — which
# is why 81 of its 90 non-test executables are legitimately in NO farm array (`farm_source_dir`'s neighbour
# prose records the same `$O` surface for `brief-gate.sh`/`capacity.sh`). The farm writes a DIFFERENT
# destination (`$DEST/scripts/`, the stable path an operator, launchd job or systemd unit types), and only
# the tools something resolves THERE belong in it. So the population is not derivable from the directory;
# it is a DECISION per tool. This arm PINS the decision instead of guessing it: every non-test executable
# is either farm-declared or named below, and both directions are checked, so
#   * a NEW tool reddens BY NAME until someone decides — the decision #4388 never forced, and
#   * a name that has since been farmed or deleted reddens as a STALE decision, so the record cannot
#     outlive its reason (#1899's stale-disclosure rule).
# ⛔ IT ADDS NO SECOND OPINION ABOUT THE FARM: it reads the SAME arrays through `farm_array_entries`
# (#1872's one reader) and `farm_source_dir`, and it deploys, copies and grades no bytes — the bytes stay
# `check-farm-drift.sh`'s question. The one thing it must not be is SILENT, so every FAIL names the file.
# Format: bare file names in `scripts/orchestrator-harness/`, sorted. Tests are absent by the same rule
# that keeps them out of every farm array (see `derive_harness_dir_census`).
# `cell-remote-dispatch.sh` (#4424) is DELIVERED BY the supervisor's harness manifest, not a pi-bootstrap
# farm: `cloud-cell-supervisor.sh`'s worker list names it (with parallel registrations in
# `orchestrator-harness/install.sh` and `check-single-source.sh`), and it is SOURCED by `orch-loop.sh`
# from the same directory (`Sourcing contract: no top-level side effects when sourced`), so it needs no
# `../lib/` sibling and no `$DEST/scripts/` placement. Same family as `orch-loop.sh`/`worker-terminal.sh`,
# already pinned below — it landed without a census decision, and #3259 is that class.
# ⛔ `gate-policy.sh` LEFT THIS LIST WITH agent-infra#4428, and the reason is the list's own rule —
# "one decision, not two". It was pinned as deliberately-NOT-farmed; then
# `install-runner-orphan-reaper.sh` became a FARMED consumer that runs it with `--unit-veto` before it
# will install anything, which made the pin a claim the farm contradicts: a farm-only box would have
# had the installer without the judge it promises to consult (#1552/#1899). So it is DELIVERED now
# (`setup.sh`'s `fleet_srcs`, nested) and the pin entry is deleted rather than left to disagree.
HARNESS_DIR_NOT_FARMED="
adopt-fix.sh ai-drainer.sh box-status.sh branch-claim-hook.sh branch-claim.sh capacity.sh cell-lane-preflight.sh
cell-remote-dispatch.sh
chain-merge.sh check-class.py check-deployed-drift.sh check-port-drift.sh check-single-source.sh ci-queue.sh claim-reaper-pass.sh
claim-reaper.sh claims.sh controller-state.sh cycle-record.sh deploy-harness.sh disk-floor.sh dispatch-merge.sh
fix-one.sh fix-push.sh fixture-hermetic.sh gh-auth.sh gh-cred.py gh-limit.py
harness-provenance.sh harness-refresh.sh harness-roles.sh install-drainer-timer.sh install.sh key-gate.sh lander.sh
lane-artifacts.sh lane-env.sh lane-exec.sh lane-launch.sh lane-loop.sh lane-merge.sh
lane-reap.sh lane-report-gate.sh lane.sh launchd-controller.sh launchd-cycle.sh live-ownership.sh mac-self-pin.sh mandate-preflight.sh
media-holders.sh merge-one.sh merge-rate.sh merge-reminder.py merged-not-closed.sh multi-repo-controller.sh nochk-guard.sh
nochk-resolve.py nonblocking-dispatch.sh orch-loop.sh orch-pin-exec.sh orphaned-harness.sh park-human.sh pi-done-not-exited.py plist-program.sh
pr-owner-liveness.sh pr-sickness.sh pr-state.sh provision-lane-registry.py rail-refusal.sh refresh-candidates.sh repo-authority.sh
repo-target.sh report.sh reviewer-preflight.sh runner_autoscale.py selftest.sh spawn-gate.sh stall-fix.sh
t3-lane-dispatch.sh uv-env.sh verify-landing-chain.sh worker-terminal.sh wt-lifecycle.sh
"
# derive_harness_dir_census <repo-root> -> `scripts/orchestrator-harness/<n>`, one per line, sorted.
# TESTS ARE NOT MEMBERS: the farm never ships them (`landability.test.sh`/`rail-bg.test.sh` are excluded the
# same way), so they are not part of this decision either. The exclusion covers the SUITE spellings this
# directory uses — `*.test.sh`, `test-*.sh` (test-cascade/test-claims/test-crossbox/test-gates),
# `test_*.py`, `*.test.py` — and nothing else, so a tool that merely mentions "test" must still be decided.
# BOUNDED on purpose: one directory glob, never a recursive walk (AGENTS.md's Search rule).
derive_harness_dir_census() { # <repo-root> -> 1 when the directory itself is absent
  local root="${1:-$ROOT}" d f
  d="$root/scripts/orchestrator-harness"
  [ -d "$d" ] || return 1
  for f in "$d"/*.sh "$d"/*.py; do
    [ -f "$f" ] || continue
    case "${f##*/}" in *.test.sh|test-*.sh|test_*.py|*.test.py) continue ;; esac
    printf 'scripts/orchestrator-harness/%s\n' "${f##*/}"
  done | sort
  return 0
}
# _harness_dir_declared <repo-root> -> `scripts/orchestrator-harness/<n>` ANY farm array delivers, sorted.
# ONE reader of the arrays and ONE of each array's source dir, so this arm cannot disagree with the producer
# derivation about what "declared" means: `fleet_srcs` reads `scripts/` (so a `orchestrator-harness/x.sh`
# entry lands at `scripts/orchestrator-harness/x.sh`) and `mcp_harness_srcs` reads the harness dir itself.
# ⛔ NO PRODUCER IS PIPED INTO A QUIET `grep` (#841/#864, `scripts/check-no-sigpipe-grep.sh`): under
# `pipefail` the quiet grep exits at its FIRST match while the producer is still writing, the producer
# takes SIGPIPE, and the pipeline reports FAILURE — so a check can redden over the thing it did not
# measure. The filter is a shell `case` (an over-string) and the capture is a variable, never a pipe
# into `grep -q`. Same assertions, different plumbing.
_harness_dir_declared() { # <repo-root>
  local root="${1:-$ROOT}" a src entries line
  for a in $FARM_ARRAYS; do
    src="$(farm_source_dir "$a")"
    entries="$(farm_array_entries "$a" "$root")"
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      case "$src/$line" in
        scripts/orchestrator-harness/*) printf '%s\n' "$src/$line" ;;
      esac
    done <<<"$entries"
  done | sort -u
}
# _harness_not_farmed_pinned <basename> -> 0 when the decision list carries it (whole-word, #1872's idiom:
# a plain substring match is satisfied by `lane-bound.sh.old`, i.e. by the rename that undelivers it)
_harness_not_farmed_pinned() { # <basename>
  local e
  for e in $HARNESS_DIR_NOT_FARMED; do [ "$e" = "$1" ] && return 0; done
  return 1
}
# check_harness_dir_census <repo-root> [<label>] — both directions, every FAIL naming the file.
# Always returns 0: the verdict is the FAILURES counter (the suite's idiom), so a probe can run it.
check_harness_dir_census() { # <repo-root> [<label>]
  local root="${1:-$ROOT}" label="${2:-run1}"
  local census declared entry base n_census=0 n_declared=0 n_pinned=0 bad=0
  if ! census="$(derive_harness_dir_census "$root")"; then
    fail "$label: there is no scripts/orchestrator-harness/ under $root — a census that cannot be built has verified nothing (#4388)"
    return 0
  fi
  if [ -z "$census" ]; then
    fail "$label: the harness-dir census came out EMPTY — an empty population is not a clean one (0/0 never reads as clean, #4388)"
    return 0
  fi
  declared="$(_harness_dir_declared "$root")"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    n_census=$((n_census+1))
    base="${entry##*/}"
    if grep -Fxq -- "$entry" <<<"$declared"; then
      n_declared=$((n_declared+1))
      # ⛔ ONE DECISION, NOT TWO (#3253/#3374): a name that is farm-declared AND pinned as not-farmed is
      # the same defect those two issues measured one destination over — two answers to "who delivers
      # this file". It cannot happen by accident here, so it is checked rather than assumed.
      if _harness_not_farmed_pinned "$base"; then
        fail "$label: $base is FARM-DECLARED and also in HARNESS_DIR_NOT_FARMED — delete the pin entry, one decision not two (#3253/#3374)"
        bad=$((bad+1))
      fi
      continue
    fi
    if _harness_not_farmed_pinned "$base"; then n_pinned=$((n_pinned+1)); continue; fi
    # ⛔ NO BACKTICKS IN THIS MESSAGE. A double-quoted string is still a shell string: the first cut of
    # this line wrapped the two destination names in backticks and the SUITE's own run executed them,
    # printing a FAIL whose remedy read "(nested for a  sibling,  for a  sibling)" — the shell ate both
    # commands and the operator got a message with the answer missing (the AGENTS.md commit-message rule,
    # in a string instead of a heredoc).
    fail "$label: $base is in scripts/orchestrator-harness/ and in NO farm array — no farm ships it, so a box that resolves it under \$DEST/scripts gets NO SUCH FILE (#4388). Decide: add it to the array whose DESTINATION it needs — fleet_srcs (NESTED) when it resolves a ../lib/ sibling, mcp_harness_srcs (FLAT) when it resolves a sibling in \$DEST/scripts/ — or pin it in HARNESS_DIR_NOT_FARMED saying where it IS delivered"
    bad=$((bad+1))
  done <<EOF_CENSUS
$census
EOF_CENSUS
  # STALE DECISION — the other direction. A pinned name that no longer exists is a record outliving its
  # reason; it must not sit there looking like a decision about a file nobody has.
  for entry in $HARNESS_DIR_NOT_FARMED; do
    if ! grep -Fxq -- "scripts/orchestrator-harness/$entry" <<<"$census"; then
      fail "$label: HARNESS_DIR_NOT_FARMED lists $entry but scripts/orchestrator-harness/$entry does not exist — a decision about a file that is gone is STALE; delete the entry (#1899)"
      bad=$((bad+1))
    fi
  done
  # ⛔ THE ok: LINE IS GATED ON `bad`, NOT ON THE COUNTS. The first cut of this arm printed
  # "90 executable(s) = 9 farm-declared + 81 decided-not-farmed, 0 undecided" WHILE the run had just
  # FAILED over an undecided file — a green summary line over a red verdict, which is the same false-PASS
  # shape this whole arm exists to remove, reproduced inside it (measured on the bite probe).
  if [ "$bad" -eq 0 ] && [ "$n_census" -gt 0 ] && [ "$n_declared" -gt 0 ] && [ "$n_pinned" -gt 0 ]; then
    echo "ok: $label harness-dir census: $n_census executable(s) = $n_declared farm-declared + $n_pinned decided-not-farmed, 0 undecided (#4388)"
  fi
  return 0
}
# ── THE FLEET-TOOLS CENSUS (agent-infra#3259) ─────────────────────────────────────────────────────
# ⛔ THE GAP THIS CLOSES, MEASURED. `tools/fleet/outcome_canary.py`, `successor_preflight.py`,
# `fleet_snapshot.py` and `dispatch_preflight.py` shipped in main while `fleet_tools=(...)` named only
# ten of the fourteen non-test `tools/fleet/*.py`. On a farm-only box the missing files never reached
# `$DEST/scripts/fleet/`, `lane_liveness.py` rendered the dispatch population UNMEASURED, and no gate
# in this repo saw the omission: `check-farm-drift.sh` grades the deployed population (a never-farmed
# file is absent from both sides), and the harness-dir census covers only `scripts/orchestrator-harness/`.
# So the population is pinned repo-side, the same shape as #4388: every non-test `tools/fleet/*.py`
# is either farm-declared or named in `FLEET_TOOLS_NOT_FARMED` with a reason, both directions checked.
# Format: bare file names in `tools/fleet/`, sorted. Tests are absent by the same rule that keeps them
# out of every farm array. EMPTY today because every shipped non-test tool belongs in the farm.
FLEET_TOOLS_NOT_FARMED=""
# derive_fleet_tools_census <repo-root> -> `tools/fleet/<n>`, one per line, sorted.
# TESTS ARE NOT MEMBERS: the farm never ships them, and this directory uses BOTH spellings —
# `*.test.py` (most suites) and `test_*.py` (`test_remote_dispatch.py`). BOUNDED on purpose: one
# directory glob, never a recursive walk (AGENTS.md's Search rule).
derive_fleet_tools_census() { # <repo-root> -> 1 when the directory itself is absent
  local root="${1:-$ROOT}" d f
  d="$root/tools/fleet"
  [ -d "$d" ] || return 1
  for f in "$d"/*.py; do
    [ -f "$f" ] || continue
    case "${f##*/}" in *.test.py|test_*.py) continue ;; esac
    printf 'tools/fleet/%s\n' "${f##*/}"
  done | sort
  return 0
}
# _fleet_tools_declared <repo-root> -> `tools/fleet/<n>` the fleet_tools array declares, sorted.
# ONE reader of the array (`farm_array_entries`), so this arm cannot disagree with the farm summary
# assertion or the producer derivation about what is declared.
_fleet_tools_declared() { # <repo-root>
  local root="${1:-$ROOT}" entries entry
  entries="$(farm_array_entries fleet_tools "$root")"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    printf 'tools/fleet/%s\n' "$entry"
  done <<< "$entries" | sort -u
}
# _fleet_tool_not_farmed_pinned <basename> -> 0 when the decision list carries it (whole-word)
_fleet_tool_not_farmed_pinned() { # <basename>
  local e
  for e in $FLEET_TOOLS_NOT_FARMED; do [ "$e" = "$1" ] && return 0; done
  return 1
}
# check_fleet_tools_census <repo-root> [<label>] — both directions, every FAIL naming the file.
# Always returns 0: the verdict is the FAILURES counter (the suite's idiom), so a probe can run it.
check_fleet_tools_census() { # <repo-root> [<label>]
  local root="${1:-$ROOT}" label="${2:-run1}"
  local census declared entry entry_base n_census=0 n_declared=0 n_pinned=0 bad=0 declared_entry
  if ! census="$(derive_fleet_tools_census "$root")"; then
    fail "$label: there is no tools/fleet/ under $root — a census that cannot be built has verified nothing (#3259)"
    return 0
  fi
  if [ -z "$census" ]; then
    fail "$label: the fleet-tools census came out EMPTY — an empty population is not a clean one (0/0 never reads as clean, #3259)"
    return 0
  fi
  declared="$(_fleet_tools_declared "$root")"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    n_census=$((n_census+1))
    entry_base="${entry##*/}"
    if grep -Fxq -- "$entry" <<<"$declared"; then
      n_declared=$((n_declared+1))
      if _fleet_tool_not_farmed_pinned "$entry_base"; then
        fail "$label: $entry_base is FARM-DECLARED and also in FLEET_TOOLS_NOT_FARMED — delete the pin entry, one decision not two (#3259/#1899)"
        bad=$((bad+1))
      fi
      continue
    fi
    if _fleet_tool_not_farmed_pinned "$entry_base"; then n_pinned=$((n_pinned+1)); continue; fi
    fail "$label: $entry_base is in tools/fleet/ and in NO farm array — no farm ships it, so a farm-only box resolving \$DEST/scripts/fleet/$entry_base gets NO SUCH FILE (#3259/#1552). Decide: add it to fleet_tools in pi-bootstrap/setup.sh when it is a shipped fleet tool, or pin it in FLEET_TOOLS_NOT_FARMED saying why it is NOT farmed / where it IS delivered"
    bad=$((bad+1))
  done <<< "$census"
  # The OTHER direction: a declaration naming a file the repo does not ship is stale too (a typo or a
  # renamed/deleted tool leaves a farm entry that `setup.sh` reports as `farm_missing`).
  while IFS= read -r declared_entry; do
    [ -n "$declared_entry" ] || continue
    if ! grep -Fxq -- "$declared_entry" <<<"$census"; then
      declared_entry="${declared_entry#tools/fleet/}"
      fail "$label: fleet_tools declares $declared_entry but tools/fleet/$declared_entry does not exist — STALE declaration; fix the name or remove it (#3259)"
      bad=$((bad+1))
    fi
  done <<< "$declared"
  # STALE DECISION — a pinned name that no longer exists must not sit there looking like a decision.
  for entry in $FLEET_TOOLS_NOT_FARMED; do
    if ! grep -Fxq -- "tools/fleet/$entry" <<<"$census"; then
      fail "$label: FLEET_TOOLS_NOT_FARMED lists $entry but tools/fleet/$entry does not exist — a decision about a file that is gone is STALE; delete the entry (#1899)"
      bad=$((bad+1))
    fi
  done
  # ⛔ GATED ON `bad`, NEVER ON THE COUNTS ALONE; and NO `n_pinned -gt 0` floor, because the real
  # decision list is empty today and a non-empty-pin requirement would suppress the clean line.
  if [ "$bad" -eq 0 ] && [ "$n_census" -gt 0 ] && [ "$n_declared" -gt 0 ]; then
    echo "ok: $label fleet-tools census: $n_census tool(s) = $n_declared farm-declared + $n_pinned decided-not-farmed, 0 undecided (#3259)"
  fi
  return 0
}
# THE DEST-KIND FLOOR: every member of `FARM_ARRAYS` must have a KNOWN destination kind. `delivered_flat`
# refusing an `unknown` kind keeps it from being a false PASS, but on its own it would make an unmapped
# array read as `DELIVERED BY NOTHING` — a false BLOCK over a file setup.sh really writes. So the
# unmapped array is NAMED and FAILED here instead, which is the "fail-closed loudly" the comment has
# always promised. Mirrors `check_farm_arrays`: the same `_DEST_KIND_RAN` sentinel proves the wiring,
# and `dest-kind-probe` proves each direction on a synthetic tree.
check_farm_dest_kinds() { # <label>
  _DEST_KIND_RAN=1  # proof-of-wiring sentinel: asserted at the end of the #1899 block (see there)
  local label="$1" a miss=""
  for a in $FARM_ARRAYS; do
    [ "$(farm_dest_kind "$a")" = unknown ] && miss="$miss $a"
  done
  if [ -n "$miss" ]; then
    fail "$label: farm array(s) in FARM_ARRAYS with NO destination kind in farm_dest_kind:$miss — an unknown kind is credited with nothing by delivered_flat and skipped silently, so its producers read DELIVERED BY NOTHING over files setup.sh writes; add each array to farm_dest_kind (flat|lib|fleet) (#1899)"
    return
  fi
  echo "ok: $label every FARM_ARRAYS member has a known destination kind ($(printf '%s\n' $FARM_ARRAYS | grep -c .) mapped) (#1899)"
}
# The arrays setup.sh actually declares (a destination-agnostic floor for the list above).
declared_farm_arrays() { # <repo-root>
  # NO end anchor: a declaration WRAPPED across lines is still a declaration, and an anchored regex
  # would miss it — the array would then be invisible here and its consumers unscanned, silently. The
  # one-line requirement itself is enforced by `check_fleet_srcs_farmed`, not by this floor.
  sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=(.*/\1/p' "$1/pi-bootstrap/setup.sh" \
    | grep -E '(_srcs$|^fleet_tools$)' | sort -u
}
# The floor as a FUNCTION so it is probeable on a synthetic tree (a floor no probe exercises is a floor
# nobody knows still fires). Fails when setup.sh declares an array this derivation does not read.
check_farm_arrays() { # <repo-root> <label>
  _FLOOR_RAN=1  # proof-of-wiring sentinel: asserted at the end of the #1899 block (see there)
  local root="$1" label="$2" a miss=""
  for a in $(declared_farm_arrays "$root"); do
    case " $FARM_ARRAYS " in *" $a "*) ;; *) miss="$miss $a" ;; esac
  done
  if [ -n "$miss" ]; then
    fail "$label: farm array(s) declared in setup.sh that the producer derivation does NOT read:$miss — their consumers' producers are invisible; add each array and its source dir to FARM_ARRAYS / farm_source_dir (#1899)"
    return
  fi
  echo "ok: $label the derivation reads every farm array setup.sh declares ($(printf '%s\n' $FARM_ARRAYS | grep -c .) read:$(printf ' %s' $FARM_ARRAYS)) (#1899)"
}
# SNAPSHOT PIN of the derived population — a DRIFT CONTROL on the derivation, never its subject (the
# subject is what `derive_lane_producers` FINDS). It exists because every silent failure of this
# guard is a SILENTLY DIFFERENT population: an extraction regex that stops matching, a consumer whose
# farm entry is renamed, an exec site that moves to a form the scan does not know. The set comparison
# below turns each of those into a FAIL that NAMES the added/removed producer, instead of a quieter
# green over a population that shrank — which is exactly the #1899 defect.
# Format: `kind:name`, kind ∈ script | lib | state | foreign | other.
LANE_PRODUCERS_CANONICAL="
script:admin-merge.sh script:ai_pr_status.py script:ask-owner.py script:atomic-land.sh script:beta-progress.py
script:bg-rescue-wip.sh script:brief-gate.sh script:cadence-nudge.sh script:ci_exemption.py
script:cloud-cell-doctor.sh script:cloud-cell-supervisor.sh script:cmux_dispatch.py
script:conflict-rebase-timer.sh script:conflict-rebase.py script:disk-reaper-run.sh script:disk-reaper.sh
script:fleet-cost-report.sh script:fleet-schedule.py script:goal-state.py script:harness-apply-pass.sh
script:heartbeat-loop.sh script:install-ci-runner-x64.sh script:install-controller-service.sh
script:landing/batch-land.py script:lane-actions.py script:lane-bound.sh script:lane-container-reap.sh
script:lane-guard.py script:lane-relaunch.py script:lane-route.py script:lane-scan-fallback.sh
script:lane-status.py script:lane-watchdog.py script:lane_registry.py script:merge-queue.py
script:objective.py script:orchestrator-harness/gate-policy.sh script:orchestrator-heartbeat.sh
script:pi-cache-reap.sh script:pi-reap-worktrees-launchd.py script:pi-reap-worktrees.sh
script:pr-doctor-trigger.py script:pr-doctor.py script:pr-repair-loop.sh script:publish-live-workspaces.py
script:question_triage.py script:reap-lane-venvs.sh script:reap-runner-orphans.py script:record-review.sh
script:registry-sync.sh script:repo-slug.sh script:repo-target.sh script:runner_autoscale.py
script:safe-send.sh script:session-postmortem.sh script:tortoise_graph_client.py script:turn-classify.py
script:turn-end.py script:undelivered-answers.py script:venv-real-cost.py script:watch-truncation.sh
script:wip-sweep.sh
lib:beat-pair.sh lib:bounded.sh lib:box.sh lib:cell-dns-diag.sh lib:cell-home.sh lib:cmux-dispatch-path.sh
lib:cmux-nudge-send.sh lib:cmux_payload.py lib:code-identity.py lib:diff-normalize.py lib:live-paths.sh
lib:pid-identity.sh lib:systemd-unit-parse.sh lib:tmp_scratch.py lib:transcript-patterns.sh
state:lane-confirm.py state:lane-triage.py state:lane-verdict.py
foreign:nonblocking-dispatch.sh foreign:orch-loop.sh
other:fleet/owner_question_workspace.py other:landing/batch-land.py other:orchestrator-harness/brief-gate.sh
other:orchestrator-harness/capacity.sh other:orchestrator-harness/cloud-cell-doctor.sh
other:orchestrator-harness/repo-slug.sh
"

# RE-CUT 2026-12-24 (#4962, computed by `--cut` from the CODE): ONE pin line added,
# `script:question_triage.py` — farmed to `$DEST/scripts/` by `mcp_module_srcs` and loaded by the
# farmed `scripts/turn-end.py` for the fail-loud human-gate audit.
# RE-CUT 2026-12-22 (#3259, computed by `--cut` from the CODE, never hand-typed): ONE entry re-added,
# `script:safe-send.sh`. Farming `tools/fleet/outcome_canary.py` makes its `_safe_send_path`
# (`~/.pi/agent/scripts/safe-send.sh`) a scanned producer site; `fleet_srcs` already delivers it
# (`setup.sh:910`), so this is a re-pin of the derived population, not an exemption.
# RE-CUT 2026-12-20 (#1187, computed by --cut from the CODE, never hand-typed): ONE pin line added,
# `lib:cmux-nudge-send.sh` (added to `lib_srcs` in `pi-bootstrap/setup.sh:1124`, sourced by
# `orchestrator-heartbeat.sh` and `cadence-nudge.sh`), nothing removed (`script:ci_exemption.py` kept).
# RE-CUT 2026-12-20 (#3567, computed by --cut from the CODE, never hand-typed): ONE pin line added,
# `script:ci_exemption.py` (already farmed in `merge_gate_srcs`, setup.sh:1369; exposed to F2 via
# `$(dirname -- "$_cfs_real")/ci_exemption.py` in `admin-merge.sh`), nothing removed.
# RE-CUT 2026-12-11 (#3372, computed by `--cut` from the CODE, never hand-typed): ONE pin line added,
# `script:lane-container-reap.sh`, nothing removed. It is the reaper the new hourly unit runs; before the
# farm entry existed the REAPER was a producer the scanned population could not see, so the unit could
# have pointed anywhere and this pin would still have read green.
# RE-CUT 2026-12-11 (#4428, computed by `--cut` from the CODE, never hand-typed): TWO pin lines added,
# nothing removed — `script:reap-runner-orphans.py` (exec'd by `install-runner-orphan-reaper.sh`, which
# this change also farms) and `lib:systemd-unit-parse.sh` (sourced by that installer, which is the
# second adopter of the shared unit parser). ⛔ `install-runner-orphan-reaper.sh` itself is NOT in this
# pin, and that is correct rather than an omission: this population is the set of PRODUCERS a farmed
# consumer executes, and nothing executes the installer — it is the operator entry point. It is
# delivered by `fleet_srcs` (which is what makes it reachable on a farm-only box) and that delivery is
# a different control.
# RE-CUT 2026-12-08 (#4308, computed by `--cut` from the CODE, never hand-typed): THREE pin lines added
# (`script:landing/batch-land.py`, `script:lane-bound.sh`, `other:landing/batch-land.py`), nothing
# removed. They are all exec sites of `orchestrator-harness/auto-rail.sh`, which this change is what
# first FARMS — before it, the consumer was outside the scanned population, so its producers were
# invisible and nothing about them could be pinned or dispositioned.
# ⛔ THE TWO KINDS FOR `batch-land.py` ARE NOT A DUPLICATE PIN LINE, they are TWO SPELLINGS of one file and
# both needed a disposition. `auto-rail.sh` resolves it over a FOUR-rung candidate list because the
# controller runs from `$O` or `~/.pi/agent/state/`, so `dirname "$0"` says nothing about where `landing/`
# is (`#4001`; the reason is recorded in the function's own comment). F3 reads rung 1 (`$HOME/.pi/agent/scripts/landing/batch-land.py`) as
# `script:landing/batch-land.py` — delivered, because `fleet_srcs` carries the nested word
# `landing/batch-land.py` and the copy loop keeps the `/` — and F1 reads rung 3
# (`$(dirname "$here")/scripts/landing/batch-land.py`) as `other:landing/batch-land.py`. ⛔ THE SECOND
# SPELLING EXPOSED A GATE DEFECT, not a farm defect: the `other)` disposition arm had no
# flat-array-membership test, so it reported `DELIVERED BY NOTHING` over a file `fleet_srcs` has carried
# since #4176, and the remedy its own FAIL printed ("add it to the farm array whose destination it
# belongs in") was ALREADY SATISFIED — leaving a dishonest `LANE_PRODUCERS_EXEMPT` entry as the only way
# to green. The arm now calls `delivered_flat` like the `script)` arm does, and both directions are probed
# (`dispo-probe-other-nested-flat` / `-gap`).
# `script:lane-bound.sh` is the OTHER half and it was a REAL farm gap: `auto-rail.sh` is farmed NESTED by
# `fleet_srcs` (`$DEST/scripts/orchestrator-harness/auto-rail.sh`), so its `$here/lane-bound.sh` rung is
# `$DEST/scripts/orchestrator-harness/lane-bound.sh`, which NO array writes; the flat
# `$HOME/.pi/agent/scripts/lane-bound.sh` rung is the only one a farm-only box can fill and it is now
# carried by `mcp_harness_srcs` (src `scripts/orchestrator-harness/`, dest flat) — the same array that
# carries `lane_bound_path()`'s flat rung for any other harness consumer, and the same destination
# `scripts/orchestrator-harness/install.sh` installs the bound into for the pinned harness.
# Without it `lane_bound_path()` returns 1 and EVERY pass is REFUSED AT STARTUP: `auto-rail.sh` is `set -u`
# only, so the assignment leaves `LANE_BOUND` empty and the STARTUP ladder's bound check logs
# `REFUSED: no usable rail lifetime bound …` and `exit 3`. ⛔ WHICH refusal fires depends on the box —
# `RAIL_SCRIPT` defaults under `$HOME/rail-hub/`, so a farm-only box with no rail-hub is stopped by the
# gh-shim or "rail not found" refusal FIRST; the bound refusal is what a box that has a rail-hub and
# lacks only this file prints. Cited by MESSAGE, never by line: this file's own `farm_dest_kind` note
# records six line citations going stale inside one base move, and these had already drifted on
# `origin/main`.
# ⛔ NOT the #1552 silent-success shape: this refusal is
# LOUD and CORRECT (an unbounded rail is the #4001 defect it may not fall back to), and #1552 is a missing
# file that reads as success — the gate's own name for the DEFECT is `DELIVERED BY NOTHING: lane-bound.sh`.

# RE-CUT 2026-11-27 (computed by `--cut` from the CODE, never hand-typed): ONE PIN LINE added
# (`lib:code-identity.py`), nothing removed. `scripts/record-review.sh` resolves
# `$(dirname "${BASH_SOURCE[0]}")/lib/code-identity.py` for its #4105 code-identity carry arm, and F2's
# extractor sees that sibling — correctly, because it IS a producer a farmed consumer execs. It was
# DELIVERED BY NOTHING (`lib_srcs` in `pi-bootstrap/setup.sh` did not list it), which is the same
# `producer(s) exec'd by a farmed consumer and DELIVERED BY NOTHING` failure (agent-infra#1552/#1899)
# that `repo-slug.sh` and `brief-gate.sh` produced above — and the one that matters most here, because
# the farmed `record-review.sh` IS the merge gate: without the sibling its owner-move arm returns 1 on
# every head move and behaves exactly as it did before #4105, while the repo copy the §21 vectors drive
# stays green. It is now in `setup.sh`'s `lib_srcs`, whose destination is the sibling `scripts/lib/`
# the recorder resolves.
# RE-CUT 2026-11-20 (computed from the CODE, never hand-typed): ONE PIN LINE added
# (`foreign:nonblocking-dispatch.sh`), nothing removed — the 69 entries on `origin/main` plus this one.
# It is a producer a farmed consumer EXECS whose derived site is a MEASURED example of a DEPLOYED path:
# `scripts/pr-doctor.py:2520` quotes `chain=/home/cmux/orchestrator/nonblocking-dispatch.sh`, which
# `deploy-crossbox.sh:153` and `deploy-harness.sh:504` write to `$O` — NOT to `$DEST/scripts/<base>`. No
# farm array delivers it (measured 2026-11-20: no `nonblocking-dispatch` entry in `pi-bootstrap/setup.sh`,
# rc 1), so a registration could not even substitute for the clone. It is therefore DISCLOSED as a
# `foreign:` residual with an owner (#4067), the same disposition `orch-loop.sh:#2413` took — and the
# entry records a FACT; it does not close #4067's divergence, so it is owed a DELETION by the change that
# lands a delivery for the path `pr-doctor.py` names, so the record cannot outlive its reason (#1899).
# RE-CUT 2026-12-02 (#4176): ONE PIN LINE added (`script:atomic-land.sh`), nothing removed.
# `scripts/landing/rail-bg.sh` became a FARMED consumer on this change (it joins `fleet_srcs` so a
# deployed box can resolve the batch machinery at all), and it EXECS `atomic-land.sh` — first at
# `$LAND_DIR/scripts/atomic-land.sh`, else at `${SCRIPT_DIR}/atomic-land.sh`, where `SCRIPT_DIR` is this
# script's own directory's PARENT (the FARM's flat `$DEST/scripts/atomic-land.sh`, which is what a
# farm-only box has). `atomic-land.sh` is delivered by `fleet_srcs` already, so this is an ADDED exec
# site, not an owed delivery: the derivation now sees it and the pin states it.
# ⛔ THE SPELLING OF THAT RUNG IS PART OF THIS PIN, NOT A STYLE CHOICE (measured while re-cutting it).
# It was first written `"$SELF_DIR/../atomic-land.sh"`, and `_producer_kind`'s `*..*` arm files a `..`
# path as a DECLARED RESIDUAL rather than a `script:` producer — so the exec was invisible to the
# derivation and this pin went RED for a REMOVED producer. ⛔ AND IT USED TO STAY GREEN ON PROSE: the
# scan greps the whole file and does not strip comments, so `rail-bg.sh`'s own DOC BLOCK spelling the F1
# form satisfied the pin on its own. MEASURED on this change (#4176 review round 2) by running THIS
# file's `_producer_scan` on a copy with the code rung reverted to inline `..`:
#   · before the doc block was de-spelled — 1 `script:atomic-land.sh`, derived from the COMMENT alone;
#   · the code rung reverted today        — 0, i.e. the producer disappears and this pin goes RED;
#   · the code rung intact                — 1, derived from `rail_candidates()`.
# So the pin now tracks the CODE, and the variable form is what it tracks. The doc block describes the
# rung WITHOUT spelling the path ("the rail in this script's PARENT directory") for exactly that reason;
# do not re-spell it there, and do not inline the `..` back into `rail_candidates()`. Order in the
# literal below is irrelevant to the comparison (both sides are sorted), so the entry is placed
# alphabetically rather than re-cutting the whole block.
# RE-CUT 2026-11-11 (computed by `--cut` from the CODE, never hand-typed): ONE PIN LINE added
# (`script:brief-gate.sh`), nothing removed. `worker-supply.sh` — farmed by `fleet_srcs` — now walks the
# dispatcher's own four-rung ladder (#3958), and its FLAT rung `$HOME/.pi/agent/scripts/brief-gate.sh` is
# an exec site the derivation correctly calls a `script:` producer; it was DELIVERED BY NOTHING, which is
# the same failure `repo-slug.sh` produced below. It is now in `setup.sh`'s `mcp_harness_srcs` (src
# `scripts/orchestrator-harness/`, dest FLAT `$DEST/scripts/`), which IS that rung — so the pin states a
# delivery that now exists; it does not excuse an absence. The delivery is what makes the #3958
# revalidation a check rather than a formality on a box with no checkout: without it `brief_verdict`
# answers 78 on every pass and the refused fossil is re-offered exactly as before.
# RE-CUT 2026-11-10 (computed by `--cut` from the CODE, never hand-typed): `script:repo-slug.sh` and
# `other:orchestrator-harness/repo-slug.sh` ADDED, nothing removed. `repo-slug.sh` was a producer a
# farmed consumer EXECS (the doctor, `cloud-cell-doctor.sh:160`) and that NO farm array delivered — the
# `producer(s) exec'd by a farmed consumer and DELIVERED BY NOTHING: repo-slug.sh` failure (#1552/#1899).
# It is now in `setup.sh`'s `mcp_harness_srcs` (src `scripts/orchestrator-harness/`, dest FLAT
# `$DEST/scripts/`, which is `$SELF_DIR` for the farmed doctor), so both population rows are real. Two
# lines, no exemption: the pin states the delivery that now exists, it does not excuse the absence.
# RE-CUT 2026-11-09 (computed from the population, never hand-typed): `lib:cell-home.sh` ADDED, nothing
# removed. `agent-infra#3453` puts `cell-home.sh` in `setup.sh`'s `lib_srcs` and
# `scripts/harness-apply-pass.sh` resolves it as a `lib/` sibling, so it is a lane producer this pin has
# to name — without it the pin failed with `ADDED: lib:cell-home.sh`, i.e. a farm that delivers the
# resolver reads as drift. One line, no exemption.
# RE-CUT 2026-11-07 (computed by `--cut`, never hand-typed): NINE PIN LINES added, NONE removed,
# covering EIGHT distinct files — the doctor appears twice, as `script:cloud-cell-doctor.sh` (the flat
# `$DEST/scripts/` location) and as `other:orchestrator-harness/cloud-cell-doctor.sh` (the $O payload).
# `admin-merge.sh`, `cloud-cell-doctor.sh`×2, `cloud-cell-supervisor.sh`,
# `install-controller-service.sh`, `fleet-schedule.py`, `pi-cache-reap.sh`, `reap-lane-venvs.sh`,
# `registry-sync.sh`.
#
# FOUR of the eight were `DELIVERED BY NOTHING` — the #1552 shape the same run names: a fresh
# `$DEST/scripts` gets a farmed consumer WITHOUT the executable it calls. Verified against the CODE,
# not the diff (#1899):
#   · `cloud-cell-quiesce.sh` (fleet_srcs) resolves and EXECs the supervisor — the candidate
#     `for c in "$REPO/scripts/cloud-cell-supervisor.sh" …` loop (:44-49, through its `done`) sets `SW`,
#     and the exec is `[ -n "$SW" ] && bash "$SW" stop` (:139). ⛔ The loop and the exec are 90 lines
#     apart; an earlier version of this bullet cited `:44-55` for both, which covered the loop plus
#     unrelated comment text and never reached the exec — the claim was right and the citation was not.
#     That is the defect this file's P3 rule removes, stated further down in this same block: cite the
#     FUNCTION and let `grep -n` find the line, rather than a number that a base move can strand.
#   · `cloud-cell-supervisor.sh` execs `cloud-cell-doctor.sh` — `doctor_path()` (:4530) and
#     `die "cloud-cell-doctor.sh not found …"` (:4550) — and names `install-controller-service.sh
#     --install` as its own repair (:3654, :4264).
#   · `cloud-cell-doctor.sh` execs the rail: `${SUPERVISOR:+$(dirname "$SUPERVISOR")/admin-merge.sh}`
#     (:1153) and `$CELL_HOME/.pi/agent/scripts/admin-merge.sh` (:1157).
# So all four are FARMED rather than exempt, each into the FLAT array whose destination its consumer
# resolves:
#   · `cloud-cell-supervisor.sh` + `install-controller-service.sh` → `fleet_srcs` (destination
#     `$DEST/scripts/`, beside the `cloud-cell-quiesce.sh` that calls them);
#   · `cloud-cell-doctor.sh` → `mcp_harness_srcs`, the src-one-down / dest-flat array
#     (`scripts/orchestrator-harness/` → `$DEST/scripts/`) — exactly what `doctor_path()` resolves as
#     `$(dirname "$SUP_SELF")/cloud-cell-doctor.sh` beside the farmed supervisor. It was EXEMPTED
#     under #3530 on the claim that no farm array could carry it; that claim was false (the array's
#     loop is content-agnostic and `cell-install.sh:FARM_LAYOUT` already maps it), and the exemption
#     is DELETED — it would now read STALE;
#   · `admin-merge.sh` → `merge_gate_srcs` (flat `$DEST/scripts/`). Its independent corroboration is
#     `record-review.sh`'s always-review-the-full-surface list, which carries `scripts/admin-merge.sh`
#     BY NAME (`review_full_surface_path`) — ⛔ NOT "beside `verify-admin-merge-evidence.sh`":
#     that string does not occur in `record-review.sh` at all (`grep -c` = 0), and the pair shares no
#     list. The rail is genuinely exec'd by a farmed consumer, which is what justifies the farm entry.
#     (No line number here on purpose — an earlier version of this block cited `:719` and the real
#     line had moved to `:729`, which is the very defect this file's P3 fix removes. Cite the
#     function and let `grep -n admin-merge.sh scripts/record-review.sh` find it.)
#     ⛔ THAT SAME LIST IS THE CORROBORATION FOR THE RAIL'S HELPER TRIO: it names
#     `scripts/ci-failure-set.sh` and, two comments below it, "Rail-exec'd decision modules:
#     `admin-merge.sh` execs BOTH of these" — `ci_exemption.py` and `ci-workflow-pr-evaluable.sh`.
#     So `record-review.sh` ALREADY graded all three as rail-owning files; `merge_gate_srcs` was the
#     only list that had not caught up, which is why the rail was farmed without them.
# The remaining FOUR were already DELIVERED and are a pure re-pin: `fleet-schedule.py`,
# `pi-cache-reap.sh`, `reap-lane-venvs.sh`, `registry-sync.sh` (all members of `fleet_srcs`).
# The closure already scanned the three cell scripts as producers, so farming them adds no new
# producers — it only DELIVERS the ones the adjacent consumer calls.
#
# RE-CUT 2026-11-09 (computed by `--cut`, never hand-typed): TWO entries added, NONE removed —
# `script:conflict-rebase-timer.sh` and `script:conflict-rebase.py`. Neither is this PR's producer:
# they arrive from `main` (agent-infra#2698 / #3760, `9ff6cf0bc`), which added BOTH to
# `pi-bootstrap/setup.sh`'s `fleet_srcs` — and that entry is what makes each exec site below
# resolvable from a farm, so the derivation sees them for the first time. The re-cut happened at this
# PR's REBASE onto that main, and the ORDER of the literal above changed with it because `--cut`
# regenerates the whole block from the DERIVED population; the set-diff against the pre-rebase pin is
# exactly `{added: the two names, removed: none}`, and that diff is the review artifact.
# Verified against the CODE, not the diff (#1899):
#   · `conflict-rebase-timer.sh` — the rendered unit's `ExecStart=/bin/bash {{TIMER}} start --once`
#     (templates/systemd/eldato-conflict-rebase.service) is fed by `install-conflict-rebase-timer.sh`'s
#     candidate loop, whose second entry is `${HOME}/.pi/agent/scripts/conflict-rebase-timer.sh` — the
#     F3 agent-dir form, i.e. THIS array's destination, so the scan can follow it;
#   · `conflict-rebase.py` — its `$SELF_DIR` sibling in that wrapper:
#     `BOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/conflict-rebase.py"`.
# Both are DELIVERED by the same `fleet_srcs` entry that put the wrapper on the box (setup.sh states
# the reason in its own comment: farming the wrapper without the bot installs a unit whose every tick
# exits 127 while `list-timers` reads green), so this is a re-pin of the derived population, NOT a
# `LANE_PRODUCERS_EXEMPT` entry — an exemption would claim a deliverable producer is withheld.
#
# `script:harness-apply-pass.sh` joined on 2026-10-23 (PR #2427): the harness-apply timer's unit and
# its plist exec the pass (`install-harness-apply-timer.sh` renders both from templates/), so it is a
# producer a farmed consumer EXECS. It is DELIVERED — `pi-bootstrap/setup.sh`'s `fleet_srcs` farms it,
# which is what makes the timer able to run on a cell at all — so this is a re-pin of the derived
# population, not an exemption. Verified against the CODE, not the diff (#1899): the exec site is
# `templates/systemd/eldato-harness-apply.service` + `templates/launchd/harness-apply/*.plist`, both
# naming `$HOME/.pi/agent/scripts/harness-apply-pass.sh`.
# `script:disk-reaper-run.sh` joined on 2026-10-24 (#2354, PR #2361): the scheduled wrapper the
# timer unit execs, ADDED to `fleet_srcs` in the same landing (a fresh $DEST/scripts otherwise gets
# `install-disk-reaper-timer.sh` + `disk-reaper.sh` without the entry point the unit calls — the exact
# #1552/#1899 shape). It is DELIVERED — `fleet_srcs` is what puts it at $DEST/scripts/disk-reaper-run.sh
# — so this is a re-pin of the derived population, NOT a `LANE_PRODUCERS_EXEMPT` entry.
#
# `script:tortoise_graph_client.py` joined on 2026-11-03 (agent-infra#3253, PR #3374):
# `tortoise-graph.sh` — the ONE way a lane reads/writes the hosted graph — execs it as the SIBLING
# `$(dirname "$0")/tortoise_graph_client.py`, so a farm that carried the wrapper alone would ship a
# script whose interpreter is missing. Both are DELIVERED by `pi-bootstrap/setup.sh`'s `graph_srcs`,
# flat into $DEST/scripts — the array that puts them at $DEST/scripts/tortoise_graph_client.py — so
# this is a re-pin of the derived population, NOT a `LANE_PRODUCERS_EXEMPT` entry. Verified against
# the CODE (#1899): the exec site is `scripts/tortoise-graph.sh`'s
# `exec python3 "$(dirname "$0")/tortoise_graph_client.py"`. Measured 2026-11-03 on the cmux box,
# which carried a HAND-COPIED (never farmed) client at /tmp/cell-home/.pi/agent/scripts:
# `check-farm-drift.sh` reported both files STALE and NOT farm-declared, exit 3 (a deploy cannot fix
# it) — the state this declaration removes. ⛔ ONE declaration, not two: #3253 landed the pair in
# `fleet_srcs` and #3374 landed the dedicated `graph_srcs` (a farm loop that reports a MISSING entry
# loudly, the same class `merge_gate_srcs` uses); declaring them in both would copy each file twice
# and make `farm_declared_rel` list it twice, so the pair lives in `graph_srcs` ONLY.
#
# `script:record-review.sh` joined on 2026-10-21 (PR #2288, #2287): `review-pr.sh` is now farmed by
# the SAME `merge_gate_srcs` array and EXECS it, so the derivation sees the recorder as a producer
# for the first time. It is DELIVERED — that array is what puts it at $DEST/scripts/record-review.sh
# (and that is why `review-pr.sh` could ever find its recorder) — so this is a re-pin of the derived
# population, NOT a `LANE_PRODUCERS_EXEMPT` entry: an exemption would claim a deliverable producer is
# withheld, which is the opposite of what the farm does.
#
# `script:pi-reap-worktrees-launchd.py` joined on 2026-10-20 (PR #2173): the consolidated disk
# reaper's macOS LaunchAgent execs it (a launchd-spawned `bash` cannot read a repo under ~/Documents,
# so the checkout's interpreter reads the script and hands it to bash on stdin). It is DELIVERED —
# `pi-bootstrap/setup.sh`'s `fleet_srcs` farms it — so this is a re-pin of the derived population,
# not an exemption.
#
# `lib:transcript-patterns.sh` joined on 2026-10-17 (#1921) and `foreign:postmortem.sh` LEFT in the
# same landing, which is the derivation doing its job: the exec site did not vanish, it CHANGED KIND —
# the consumer now execs a sibling that `lib_srcs` farms, and the old foreign reference is gone.
# ⛔ THE SAME THING HAPPENED AGAIN IN #1957, and it is the reason `script:cmux_dispatch.py` is here and
# `foreign:cmux_dispatch.py` is not: `scripts/safe-send.sh` stopped naming one checkout's absolute path
# and now resolves the producer from an ordered candidate list in `scripts/lib/cmux-dispatch-path.sh`
# (a new `lib:` entry, DELIVERED by `lib_srcs`) whose FIRST candidate is the farm destination. So the
# derivation sees the producer at `$DEST/scripts/cmux_dispatch.py` — a place a delivery CAN arrive, and
# one this repo cannot fill (the file is tortoise's) — which is exactly the `LANE_PRODUCERS_EXEMPT`
# disposition `ai_pr_status.py` already has. ⛔ It is NOT a delivery and NOT a re-pin: nothing here farms
# it, and the consumer refuses loudly (naming every path it tried) when no candidate exists.
# agent-infra#1874 (the lane-table dispatcher's retirement) removed FIVE entries in one landing, and
# each was verified against the CODE rather than accepted from the diff — the pin's own warning:
#   * `script:queue-dispatch.py` — the file MOVED to `scripts/orchestrator-harness/retired/`; it is
#     farmed by nothing and executed by nothing, so it is no longer a producer this farm owes.
#   * `script:queue_verdicts.py` — farmed only as that dispatcher's BY-PATH import (#1937, which
#     landed while the dispatcher was live). It moved beside the dispatcher into `retired/`, so the
#     exec site left live code with it; a farm entry for it left `fleet_srcs` in the same commit.
#   * `state:claim.py` and `state:queues/refresh-queues.py` — their only consumers were that
#     dispatcher's `claim_next()` and the `refresh-queues.py` step in `heartbeat-loop.sh`, both
#     removed in the same landing. The queue FILES stay on disk for the record; nothing reads them.
#   * `script:safe-send.sh` — `safe-send.sh` itself still exists and is still farmed; it LOST its only
#     live invoker (the dispatcher) in #1874, so it left the producer population then. #3259 re-added
#     it: farming `tools/fleet/outcome_canary.py` exposes its `~/.pi/agent/scripts/safe-send.sh`
#     candidate to the F3 scan, and `fleet_srcs` delivers that path.
# A REMOVED entry is normally the "exec site was lost" signal; here it was verified against the CODE
# (`grep -n 'postmortem.sh' scripts/session-postmortem.sh` finds only the `POSTMORTEM_SH` override and
# the sibling default), not against the pin.

# An array's entries, one per line. An ABSENT array (`lane_root_srcs`, until #1553) yields nothing:
# it is the population floor and the pin that refuse an emptied delivery set, never this reader.
# <root> defaults to this checkout; the closure probe passes a synthetic tree.
farm_array_entries() { # <array-name> [repo-root]
  sed -n "s/^$1=(\(.*\))$/\1/p" "${2:-$ROOT}/pi-bootstrap/setup.sh" | tr -s ' ' '\n' | sed '/^$/d'
}
# Whole-word membership, the `ci_runner_gate.test.sh` idiom: a plain `grep -F` for the basename is
# also satisfied by `lane-actions.py.old`, i.e. by the exact rename that leaves the producer
# undelivered. `tr` splits the array on whitespace, `grep -Fxq` requires the whole entry.
farm_declares() { # <array-name> <entry> [<repo-root>|<setup.sh>] -> 0 when the array carries the entry as a word
  # The third argument arrives in TWO shapes and BOTH are in use: a REPO ROOT (the population floor
  # and the closure probes pass "$ROOT"/"$root") and an explicit setup.sh FILE (check_orphan_reaper_farmed
  # and its non-vacuity probe pass a throwaway COPY, so the real file is never perturbed). Handling only
  # one of them reads an empty array for the other — which reports "not declared" for an entry that IS
  # declared, i.e. a false FAIL, and in the probe direction a false "the check did not fire".
  local arr="$1" entry="$2" where="${3:-$ROOT}" line
  if [ -f "$where" ]; then
    line="$(sed -n "s/^${arr}=(\(.*\))$/\1/p" "$where")"
  else
    line="$(farm_array_entries "$arr" "$where")"
  fi
  [ -n "$line" ] || return 1
  printf '%s\n' "$line" | tr -s ' ' '\n' | sed '/^$/d' | grep -Fxq -- "$entry"
}
# Is <entry> delivered FLAT into `$DEST/scripts/` by ANY array in `FARM_ARRAYS`? The ladder the `script)`
# disposition branch consults — a FUNCTION so it is probeable on a synthetic tree, and DRIVEN BY
# `FARM_ARRAYS` so that "a future flat array cannot reintroduce the gap" is a property of the CODE.
# ⛔ IT WAS A HAND LIST OF FIVE NAMES until the 2026-11-07 review of this PR: correct on that day and
# silently wrong the day a sixth flat array landed (exactly the false block that made the
# `cloud-cell-doctor.sh` exemption look necessary). A comment promising enumeration while the code
# hand-lists is the class the next lane quotes back as authority.
# ⛔ PROBED, not merely asserted: `ladder-probe` below declares `zz_flat_srcs`, a name NO hand list
# could contain, and asserts a member of it is delivered. Replace this loop with any fixed list and
# that probe reddens.
# ⛔ AND THE KIND TEST IS AN ALLOW-LIST ON PURPOSE (`= flat`, not `!= lib`): an array whose kind
# `farm_dest_kind` does not know is `unknown` and is credited with NOTHING here. With the old
# `* -> flat` default, a NEW subdir-dest array read as flat-delivered — a `<n>` reported DELIVERED at
# `$DEST/scripts/<n>` that setup.sh actually writes to `$DEST/scripts/lib/<n>` — i.e. a false PASS.
# The matching loud half is `check_farm_dest_kinds`, so the array is NAMED rather than silently
# skipped; both directions are probed by `dest-kind-probe`.
delivered_flat() { # <entry> <repo-root>
  local entry="$1" root="${2:-$ROOT}" a
  for a in $FARM_ARRAYS; do
    [ "$(farm_dest_kind "$a")" = flat ] || continue
    farm_declares "$a" "$entry" "$root" && return 0
  done
  return 1
}
# A repo-relative path as a population entry.
producer_kind_of() { # <scripts/... path>
  case "$1" in
    scripts/lib/*)  printf 'lib:%s' "${1#scripts/lib/}" ;;
    scripts/*/*)    printf 'other:%s' "${1#scripts/}" ;;
    scripts/*)      printf 'script:%s' "${1#scripts/}" ;;
    *)              printf 'other:%s' "$1" ;;
  esac
}
# One consumer's exec sites as population entries. Every form is `|| true`-guarded: a `grep` that
# matches nothing exits 1, and this file runs under `set -e -o pipefail`.
# A path RELATIVE to a scripts dir -> "<kind>:<name>", the single classifier every form funnels through
# (the forms would otherwise disagree about what `lib/<n>` or `<sub>/<n>` means — and the join forms USED
# to hardcode `script:` for anything they matched, so `os.path.join(SCRIPTS, "lib", "x.sh")` and
# `f"{SCRIPTS}/lib/x.sh"` came out as `script:lib/x.sh`: neither delivered nor disclosed, and — worse —
# INVISIBLE, because the pin only sees what the scan FINDS, so a producer reached only that way changed
# nothing and the SUMMARY stayed `0 undelivered-and-undisclosed`. Latent on this tree: no live site names
# a sub-path through a join today.)
_producer_kind() { # <relative-path-or-name> [default-kind]
  case "$1" in
    '')          return ;;
    *..*)        return ;;   # unresolved relative segment: a DECLARED residual (header), never a guess
    lib/*)       printf 'lib:%s\n' "${1#lib/}" ;;
    # A sub-path under a `state/` destination stays `state:` (it is still state-resident); anywhere else
    # it is `other:` so the farm's subdir delivery branches can see it.
    */*)         case "${2:-script}" in
                   state) printf 'state:%s\n' "$1" ;;
                   *)     printf 'other:%s\n' "$1" ;;
                 esac ;;
    *.py|*.sh)   printf '%s:%s\n' "${2:-script}" "$1" ;;
  esac
}
# Fleet HERE is scripts/fleet/. In a sibling-then-parent candidate list,
# the parent is the flat farm route (the hooks also accept legacy siblings).
_farm_join_source() {
  case "$1" in
    */tools/fleet/*.py)
      awk '
        function emit(line, nextline, parent) {
          parent = line
          if (line ~ /^[[:space:]]*os\.path\.join\(HERE, "[^"]+"\),$/) {
            sub(/HERE,/, "os.path.dirname(HERE),", parent)
            if (parent == nextline) { print line; return }
          }
          gsub(/os\.path\.join\(HERE,/, "os.path.join(SCRIPTS, \"fleet\",", line)
          print line
        }
        NR > 1 { emit(prev, $0) }
        { prev = $0 }
        END { emit(prev, "") }
      ' "$1" ;;
    *) cat "$1" ;;
  esac
}
_producer_scan() { # <file> -> "<kind>:<name>" lines
  local f="$1" rel line
  # F1 + F2 — a path anchored at the consumer's OWN directory: $SCRIPTS / $SCRIPT_DIR / `... && pwd)` /
  # a bare `$(dirname "${BASH_SOURCE[0]}")`. Normalized before classification, because `..` segments
  # resolve relative to that directory: `$SCRIPTS/../scripts/x.sh` IS the flat farm destination.
  rel="$(
    { grep -ohE '\$\{?(SCRIPTS|SCRIPT_DIR|SCRIPTDIR)\}?/[A-Za-z0-9_./-]+\.(py|sh)' "$f" 2>/dev/null || true
      grep -ohE 'pwd\)/[A-Za-z0-9_./-]+\.(py|sh)' "$f" 2>/dev/null || true
      grep -ohE '\$\(dirname[^)]*\)/[A-Za-z0-9_./-]+\.(py|sh)' "$f" 2>/dev/null || true
    } | sed -E -e 's|^\$\{?[A-Z_]+\}?/||' -e 's|^pwd\)/||' -e 's|^\$\(dirname[^)]*\)/||' \
        -e 's|^\.\./scripts/||' -e 's|[^/]+/\.\./||' -e 's|[^/]+/\.\./||' -e 's|^scripts/||'
  )"
  # Unresolved `..` after normalization is a DECLARED residual (header), never a guess — the classifier
  # drops it. `lib/` -> lib:, any other sub-path -> other:, a bare name -> script:.
  printf '%s\n' "$rel" | while IFS= read -r line; do _producer_kind "$line"; done
  # F3 — an ABSOLUTE path inside the AGENT DIR, in either of its two homes: `agent/scripts/<n>` is the
  # flat farm destination (cadence-nudge.sh:292 spells it that way, which `$SCRIPTS` alone cannot see)
  # and `agent/state/<p>` is the state class. The state side keeps its SUB-PATH where the source gives
  # one — only the F5 side cannot (its join prefix lives in another variable; header residual), so a
  # new `state/<dir>/<n>` cannot inherit an existing residual's owner.
  { grep -ohE 'agent/(scripts|state)/[A-Za-z0-9_./-]+\.(py|sh)' "$f" 2>/dev/null || true; } \
    | sed -E 's|^agent/scripts/lib/|lib:|; s|^agent/scripts/|script:|; s|^agent/state/|state:|'
  # F3b — the SAME agent-dir path written as a python join LIST, one segment per argument (live at
  # `turn-classify.py:820`, and at the RETIRED `retired/queue-dispatch.py:93-94` until #1874). F3's
  # contiguous-string regex cannot see it,
  # and a consumer that adds an exec next to those lines inherits the spelling — so an unhandled F3b
  # would let a producer no array delivers enter the population as NOTHING, which is #1899 itself.
  { grep -ohE 'os\.path\.join\((HOME|[A-Z_]+), *"[^"]*", *"agent", *"(scripts|state)", *"[A-Za-z0-9_-]+\.(py|sh)"\)' "$f" 2>/dev/null || true; } \
    | sed -E 's|.*"agent", *"scripts", *"([^"]+)"\)|script:\1|; s|.*"agent", *"state", *"([^"]+)"\)|state:\1|'
  # F4 / F5 — python path joins (the `lane-actions.py` / `live-workspaces-publisher.py` shape). The
  # matched name may be a SUB-PATH (`os.path.join(SCRIPTS, "lib", "x.sh")`, and the f-string form
  # `f"{SCRIPTS}/lib/x.sh"` below): F1 already declares `$SCRIPTS/lib/<n>` for bash, so the join forms owe
  # the same destination the same meaning — hence `_producer_kind`, never a hardcoded `script:`.
  # ...and a join may take SEVERAL quoted segments, so EVERY segment is captured and re-joined with `/`
  # (`os.path.join(SCRIPTS, "lib", "x.sh")` -> `lib/x.sh`). A single-segment regex silently missed the
  # sub-path form, which then read as `other:`-shaped garbage or as nothing at all.
  _farm_join_source "$f" \
    | { grep -oE 'os\.path\.join\((SCRIPTS|SCRIPT_DIR|HERE)(, *"[A-Za-z0-9_./-]*")+' || true; } \
    | sed -E 's|^os\.path\.join\([A-Z_]+,? *||; s|" *, *"|/|g; s|^"||; s|"$||' \
    | while IFS= read -r line; do _producer_kind "$line" script; done
  { grep -ohE 'os\.path\.join\((STATE|STATE_DIR)(, *"[A-Za-z0-9_./-]*")+' "$f" 2>/dev/null || true; } \
    | sed -E 's|^os\.path\.join\([A-Z_]+,? *||; s|" *, *"|/|g; s|^"||; s|"$||' \
    | while IFS= read -r line; do _producer_kind "$line" state; done
  # F4c — the python INLINE SELF-DIR join: `os.path.join(os.path.dirname(os.path.abspath(__file__)),
  # "lib", "<n>")`. This is the python counterpart of F2 (bash self-dir) and it is spelled LIVE twice in
  # this farmed layer — `lane-watchdog.py:94-95` (its `lib_path()`), plus the RETIRED
  # `retired/queue-dispatch.py` until #1874 — so a new
  # producer added beside either call is not a theoretical case: no form saw this prefix, and an exec site
  # written that way would have entered the population as NOTHING while the SUMMARY stayed clean.
  { grep -ohE 'os\.path\.join\(os\.path\.dirname\([^)]*__file__[^)]*\)+(, *"[A-Za-z0-9_./-]*")+' "$f" 2>/dev/null || true; } \
    | sed -E -e 's/^.*__file__[^"]*//' -e 's/^[^"]*"//' -e 's/" *, *"/\//g' -e 's/["]+\)*$//' \
    | while IFS= read -r line; do _producer_kind "$line" script; done
  # F4b — the same destination as a python F-STRING (live at `turn-classify.py:929` and
  # `turn-end.py:310`: `f"{SCRIPTS}/lane-status.py"`). A different syntax from F4's literal join, and
  # the spelling TWO consumers already use — so an exec site added beside them would have been derived
  # as NOTHING while both the pin and the disposition stayed green. That is #1899's blindness one
  # syntax down, and the declared surface omitted it.
  { grep -ohE 'f"\{(SCRIPTS|SCRIPT_DIR|HERE)\}/[A-Za-z0-9_./-]+\.(py|sh)"' "$f" 2>/dev/null || true; } \
    | sed -E 's|.*\{.*\}/(.*)"|\1|' | while IFS= read -r line; do _producer_kind "$line" script; done
  { grep -ohE 'f"\{(STATE|STATE_DIR)\}/[A-Za-z0-9_./-]+\.(py|sh)"' "$f" 2>/dev/null || true; } \
    | sed -E 's|.*\{.*\}/(.*)"|\1|' | while IFS= read -r line; do _producer_kind "$line" state; done
  # F7 — pathlib division: `Path(SCRIPTS) / "<n>"` (8 modules under scripts/ already `import pathlib`).
  { grep -ohE '(pathlib\.)?Path\((SCRIPTS|SCRIPT_DIR|HERE|STATE|STATE_DIR)\) */ *"[A-Za-z0-9_./-]+\.(py|sh)"' "$f" 2>/dev/null || true; } \
    | sed -E 's|.*Path\(STATE(_DIR)?\) */ *"(.*)"|state \2|; s|.*Path\([A-Z_]+\) */ *"(.*)"|\1|' \
    | while IFS= read -r line; do
        case "$line" in
          state\ *) _producer_kind "${line#state }" state ;;
          *)         _producer_kind "$line" script ;;
        esac
      done
  # F8 — the bash STATE sibling: `"$STATE/<p>"` / `"${STATE}/<p>"` / `"$STATE_DIR/<p>"`, the state
  # class's equivalent of F1 (STATE="$HOME/.pi/agent/state", set at heartbeat-loop.sh:54). Its last
  # LIVE instance — `$STATE/queues/refresh-queues.py` at :415 — was retired by #1874 with the
  # lane-table dispatcher, so no live site uses F8 today; the form is KEPT because the next
  # `$STATE/<p>` exec site is exactly the blindness #1899 exists to refuse, and this scanner must
  # already see it. It needs its OWN form rather than an F1 alternative:
  # F1's classify strip is generic, so a `$STATE/` line reaching it would file as `other:`, not `state:`.
  # The sub-path is KEPT (the F5 residual): `queues/<n>` and a flat `<n>` are different files.
  { grep -ohE '\$\{?(STATE|STATE_DIR)\}?/[A-Za-z0-9_./-]+\.(py|sh)' "$f" 2>/dev/null || true; } \
    | sed -E 's|^\$\{?[A-Z_]+\}?/||' | while IFS= read -r line; do _producer_kind "$line" state; done
  # F6 — an ABSOLUTE path OUTSIDE the agent dir: another checkout's file. ANY directory, not just `scripts/`:
  # the first version of this form hardcoded `<…>/scripts/<n>` and therefore could not see
  # `scripts/safe-send.sh:146`, which ran `…/tortoise/tools/cmux_dispatch.py` — a producer in a DIFFERENT
  # checkout, in no farm array, undisclosed, while the gate printed `DECLARED-FOREIGN: … 1` as if that were the
  # whole class (#1957). A cross-checkout `tools/`, `bin/` or `lib/` is the same failure as `scripts/`.
  # ⛔ TWO LIVE SITES USE THIS FORM (corrected 2026-11-20 — the sentence that stood here said there were
  # NONE, and it had already been false for two weeks): `scripts/pr-doctor.py:2520` documents the
  # dispatcher's DEPLOYED path (`chain=/home/cmux/orchestrator/nonblocking-dispatch.sh`, which is how
  # `foreign:nonblocking-dispatch.sh` entered the population, #4067) and `orchestrator-harness/
  # watchdog-loop.sh`'s MEASURED harness-pin example is `foreign:orch-loop.sh` (#2413). #1957 really did
  # remove the LAST FARMABLE-DESTINATION site — `safe-send.sh` now resolves the producer from a candidate
  # list, so its entry is `script:cmux_dispatch.py` at the FARM DESTINATION — and that is what the earlier
  # sentence was written about; it was never true of this form as a whole. The form is KEPT for the same
  # reason F8 is: the class can reappear in any farmed consumer, and a scanner that had to be re-widened to
  # see it would report `0 undelivered-and-undisclosed` meanwhile — #1899's own failure shape. The DECLARED-
  # FORM fixture (`foreign:f6-home.sh foreign:f6-tools.py`) is what keeps it non-inert; `foreign:orch-loop.sh`
  # is a LIVE population entry (#2413), not a probe.
  # BOTH agent dirs are excluded — F3 owns `agent/scripts/<n>` and `agent/state/<p>`, so the state producer
  # (`lane-confirm.py`, orchestrator-heartbeat.sh:336) does not also surface here as a duplicate `foreign:`.
  { grep -ohE '/(Users|home)/[A-Za-z0-9_./-]+/[A-Za-z0-9_-]+\.(py|sh)' "$f" 2>/dev/null || true; } \
    | { grep -vE '/agent/(scripts|state)/' || true; } | sed -E 's|.*/||; s|^|foreign:|'
}
# Is this entry the SAME FILE as the one being scanned — a usage line, a docstring example, a
# canonical-location comment — or a DIFFERENT file that merely shares its basename? Basename equality alone
# is too coarse: `scripts/entry.sh` exec'ing `$SCRIPTS/lib/entry.sh` names a DIFFERENT executable, and
# dropping it shrinks the population silently (the pin only pins what the scan FINDS, so nothing notices).
# So a basename match is a SELF edge only when the entry's implied repo path is absent (a state/ or foreign/
# location the file documents about itself) or IS the scanned file.
_self_edge() { # <root> <scanned-rel-path> <entry> -> 0 when the entry IS the scanned file
  local root="$1" p="$2" e="$3" base="${p##*/}" implied
  [ "${e#*:}" = "$base" ] || return 1          # a different basename: never a self edge
  case "${e%%:*}" in
    script) implied="scripts/$base" ;;
    lib)    implied="scripts/lib/$base" ;;
    other)  implied="scripts/${e#other:}" ;;
    # state:/foreign/: a location this repo does not hold, so the file can only be documenting ITSELF
    # there (`map-sessions.py`'s usage block names `~/.pi/agent/state/map-sessions.py`).
    *)      return 0 ;;
  esac
  [ -f "$root/$implied" ] && [ "$implied" != "$p" ] && return 1
  return 0
}
# derive_lane_producers <repo-root> [entrypoint...] -> "<kind>:<name>" lines, sorted, de-duplicated
#
# ROOTS = every file the arrays in `FARM_ARRAYS` deliver (each read from its own source dir — see
# `farm_source_dir`) plus each ENTRYPOINT argument, which is REPORTED as a producer as well as scanned.
# CLOSURE = scan every producer that exists in the repo, to a fixpoint, so a producer's OWN producers
# are in the population — that is how `lane-watchdog.py` is reached from `heartbeat-loop.sh`, and
# `publish-live-workspaces.py` from `live-workspaces-publisher.py`. Each file is scanned ONCE (the
# done-list persists across passes), and the arrays are read from <repo-root>, so the closure probe
# below can drive a synthetic tree instead of this checkout.
derive_lane_producers() {
  local root="$1"; shift
  local scan="$TMP/producer-scan.list" done_list="$TMP/producer-done.list" found="$TMP/producer-found.list"
  local pass=0 n_before n_after a e p
  : > "$scan"; : > "$done_list"; : > "$found"
  for a in $FARM_ARRAYS; do
    farm_array_entries "$a" "$root" | sed "s|^|$(farm_source_dir "$a")/|" >> "$scan"
  done
  for e in "$@"; do printf '%s\n' "$e" >> "$scan"; done
  sort -u -o "$scan" "$scan"
  while :; do
    pass=$((pass+1))
    n_before="$(wc -l < "$scan" | tr -d ' ')"
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      [ -f "$root/$p" ] || continue
      if grep -Fxq -- "$p" "$done_list"; then continue; fi
      printf '%s\n' "$p" >> "$done_list"
      # Drop SELF-edges (see `_self_edge`): a file naming its own deployed path is not a producer of
      # itself, but a file naming a DIFFERENT file that shares its basename IS one.
      _producer_scan "$root/$p" | while IFS= read -r e; do
        _self_edge "$root" "$p" "$e" || printf '%s\n' "$e"
      done >> "$found"
    done < "$scan"
    sort -u -o "$found" "$found"
    # Queue every found producer that EXISTS in the repo, so its own exec sites are scanned next pass.
    while IFS= read -r p; do
      case "$p" in
        script:*) printf 'scripts/%s\n' "${p#script:}" ;;
        lib:*)    printf 'scripts/lib/%s\n' "${p#lib:}" ;;
        # `other:fleet/<n>` is farmed from `tools/fleet/`, NOT from the destination path — enqueueing
        # `scripts/fleet/<n>` would silently make it a leaf and drop its own producers.
        other:fleet/*) printf 'tools/fleet/%s\n' "${p#other:fleet/}" ;;
        other:*)  printf 'scripts/%s\n' "${p#other:}" ;;
      esac
    done < "$found" >> "$scan"
    sort -u -o "$scan" "$scan"
    n_after="$(wc -l < "$scan" | tr -d ' ')"
    [ "$n_after" -eq "$n_before" ] && break
    # A runaway guard, not a bound on quality: the closure is 2–3 passes on this repo.
    [ "$pass" -lt 8 ] || { echo "producer closure did not converge in $pass passes" >&2; return 3; }
  done
  # The ENTRYPOINTS are producers in their own right (they must be delivered too), so report them —
  # one path per argument: a whitespace-joined value here would stop being scanned the moment a second
  # entrypoint joined the list, and report itself as `other:`.
  for e in "$@"; do producer_kind_of "$e"; printf '\n'; done >> "$found"
  sort -u "$found"
}

# _owner_of <"name:#issue ..."> <name> -> prints the owner, non-zero when the name is not listed.
_owner_of() {
  local item
  for item in $1; do
    case "$item" in "$2:"*) printf '%s' "${item#*:}"; return 0 ;; esac
  done
  return 1
}
# The DRIFT CONTROL: the derived population must BE the pinned set, both ways. Every way this guard
# can silently stop seeing a producer shows up here as a set difference that NAMES the entry.
check_producer_population() { # <label> <derived-population>
  local label="$1" derived="$2" added removed
  _PIN_RAN=1   # proof-of-wiring sentinel: asserted at the end of the #1899 block (see there)
  local dset cset
  dset="$(printf '%s\n' $derived | sed '/^$/d' | sort)"
  cset="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | sed '/^$/d' | sort)"
  if [ -z "$dset" ]; then
    fail "$label: the DERIVED producer population is EMPTY — 0/0 must never read as clean, and a scan that found nothing has verified nothing (#1899)"
    return
  fi
  if [ "$dset" = "$cset" ]; then
    echo "ok: $label derived producer population ($(printf '%s\n' "$dset" | wc -l | tr -d ' ') entries) == the pinned set (#1899)"
    return
  fi
  printf '%s\n' "$cset" > "$TMP/producer.pop.canonical"
  printf '%s\n' "$dset" > "$TMP/producer.pop.derived"
  added="$(comm -13 "$TMP/producer.pop.canonical" "$TMP/producer.pop.derived" | tr '\n' ' ')"
  removed="$(comm -23 "$TMP/producer.pop.canonical" "$TMP/producer.pop.derived" | tr '\n' ' ')"
  fail "$label: the DERIVED producer population is not the pinned set — a producer moved. ADDED: ${added:-none} | REMOVED: ${removed:-none}. An ADDED producer is one a farmed consumer now EXECS: give it a disposition (a farm array; LANE_PRODUCERS_EXEMPT with an owning issue for a deliverable-but-withheld producer; LANE_PRODUCERS_STATE_RESIDUAL or LANE_PRODUCERS_FOREIGN_RESIDUAL with an owning issue for a class the farm cannot carry) and re-pin. A REMOVED producer means an exec site was lost or the extraction stopped seeing a form — verify the CODE, not the pin (#1899)"
}
# The DISPOSITION: every derived producer must be DELIVERED by a farm array, EXEMPTED with an owning
# issue, or DISCLOSED as a `state/`- or `foreign/`-resident residual with an owning issue. Never `ok:`
# while any gap — including a stale disclosure — remains, and the tally is printed either way.
check_producer_farm_declared() { # <label> <derived-population>
  _DISPO_RAN=1  # proof-of-wiring sentinel: asserted at the end of the #1899 block (see there)
  local label="$1" pop="$2" pair kind name owner n=0 delivered=0 missing="" missing_n=0
  local gap="" gap_n=0 residual="" residual_n=0 foreign="" foreign_n=0 stale="" item sub base
  local applied=" "   # kind-qualified names a DISCLOSURE actually did work for THIS run
  local root="${3:-$ROOT}"   # a probe may point the delivery lookup at a synthetic tree
  for pair in $pop; do
    [ -n "$pair" ] || continue
    kind="${pair%%:*}"; name="${pair#*:}"
    n=$((n+1))
    case "$kind" in
      state)
        # The farm cannot deliver this class at all — see the header. Named-and-owned is the only
        # honest state; UNNAMED is a failure, so a new `state/` exec site cannot slip in.
        if owner="$(_owner_of "$LANE_PRODUCERS_STATE_RESIDUAL" "$name")"; then
          residual_n=$((residual_n+1)); residual="$residual $name($owner)"
          applied="$applied state:$name "
        else
          missing="$missing state/$name"; missing_n=$((missing_n+1))
        fi
        continue ;;
      foreign)
        # Outside this repo by absolute path: deliverable by another checkout, never by this farm.
        if owner="$(_owner_of "$LANE_PRODUCERS_FOREIGN_RESIDUAL" "$name")"; then
          foreign_n=$((foreign_n+1)); foreign="$foreign $name($owner)"
          applied="$applied foreign:$name "
        else
          missing="$missing foreign/$name"; missing_n=$((missing_n+1))
        fi
        continue ;;
      lib)
        if farm_declares lib_srcs "$name" "$root"; then delivered=$((delivered+1)); continue; fi ;;
      script)
        # Every FLAT array counts: `lane_root_srcs` is absent on this tree until #1553 (the membership
        # branch simply goes false), and `merge_gate_srcs` also lands in `$DEST/scripts/`.
        # ⛔ `mcp_harness_srcs` is a FLAT destination too, and omitting it was a FALSE BLOCK, not a
        # conservative default: it copies `scripts/orchestrator-harness/<base>` to `$DEST/scripts/<base>`
        # (`setup.sh`, the loop under `mcp_harness_srcs=`), so a producer it delivers IS at the flat
        # `agent/scripts/<n>` location every other arm here is testing for. Before this arm existed the
        # gate refused the CORRECT remedy for `cloud-cell-doctor.sh` — farm it, drop the #3530
        # exemption — with `DELIVERED BY NOTHING`, over a file `setup.sh` then wrote; the documented
        # remedy for a false block is to widen the exemption list, i.e. to WEAKEN the gate.
        # ⛔ The arrays are enumerated BY NAME from `FARM_ARRAYS` (`delivered_flat`), NOT re-listed here.
        # A hand list would make the guarantee manual: the root-set floor above refuses an array that
        # setup.sh declares and `FARM_ARRAYS` omits, but it knows nothing about THIS ladder, so a sixth
        # flat array in both places would pass the floor, pass the derivation, and still read
        # `DELIVERED BY NOTHING` over a file setup.sh then writes. `ladder-probe` proves the enumeration.
        if delivered_flat "$name" "$root"; then
          delivered=$((delivered+1)); continue
        fi
        # The fleet directory IS a real deployed location (`setup.sh` mkdirs `$DEST/scripts/fleet/`), so
        # an exec spelled `agent/scripts/fleet/<n>` arrives here as `script:fleet/<n>` and is delivered by
        # `fleet_tools` exactly like the `other:fleet/<n>` spelling. Without this it would be a FALSE BLOCK
        # — and the natural remedy for a false block is to widen the exemption list, i.e. to weaken the gate.
        if [ "${name%%/*}" = "fleet" ] && [ "$name" != "${name##*/}" ] \
           && farm_declares fleet_tools "${name##*/}" "$root"; then
          delivered=$((delivered+1)); continue
        fi ;;
      other)
        # A subdirectory destination is delivered by ANY of the routes below, and EVERY one of them is
        # checked before the disclosure path — otherwise the check false-blocks a file that IS farmed
        # (and the natural "fix" for a false block is to weaken the list, i.e. to make the gate worse).
        # ⛔ NO ORDINALS IN THIS LIST, deliberately: it said "TWO ways" and then "a THIRD delivery
        # surface" until #4308 added a route, at which point both counts were silently wrong while the
        # bullets were right — a comment a next lane quotes as authority must still be true.
        #   * a NESTED entry of a FLAT array. The copy loop writes `dest="$DEST/scripts/$base"` and
        #     `$base` KEEPS its `/`, so the word `landing/batch-land.py` in `fleet_srcs` delivers
        #     `$DEST/scripts/landing/batch-land.py` — exactly what `other:landing/batch-land.py` denotes.
        #     ⛔ This arm was MISSING and it was a FALSE BLOCK, measured on #4308: `auto-rail.sh` resolves
        #     `batch-land.py` over a candidate list whose FIRST rung is
        #     `$HOME/.pi/agent/scripts/landing/batch-land.py`, F3 reads that rung as
        #     `script:landing/batch-land.py` (delivered, by this very membership) while
        #     `$(dirname "$here")/scripts/landing/batch-land.py` reads as `other:landing/batch-land.py`,
        #     which fell through to the exemption path and reported `DELIVERED BY NOTHING` over a file
        #     `fleet_srcs` has carried since #4176. The remedy the FAIL printed — "add it to the farm
        #     array whose destination it belongs in" — was ALREADY DONE, so the only action left was to
        #     weaken the gate with a false exemption. `delivered_flat` is the same membership test the
        #     `script)` arm uses, so this arm is that arm's `other:` counterpart, not a second ladder.
        #   * `fleet_tools` farms `tools/fleet/` INTO `$DEST/scripts/fleet/`, so a `$SCRIPTS/fleet/<n>`
        #     exec site is delivered by that array;
        #   * setup.sh also DIRECTORY-GLOB farms `scripts/checkout-hygiene/*` (a loop, not an array), so
        #     any member of that source dir is delivered without appearing in any array. Checked against
        #     the SOURCE dir, which is what the loop iterates.
        sub="${name%%/*}"; base="${name##*/}"
        if delivered_flat "$name" "$root"; then
          delivered=$((delivered+1)); continue
        fi
        if [ "$sub" = "fleet" ] && farm_declares fleet_tools "$base" "$root"; then
          delivered=$((delivered+1)); continue
        fi
        # ...and the ORCHESTRATOR payload is ANOTHER delivery surface: `deploy-mac-orchestrator.sh`
        # archives the WHOLE `scripts/orchestrator-harness/` directory into `$O`
        # (`git archive … scripts/orchestrator-harness | tar -x -C "$STAGE"`), which is a different
        # installer with its own destination layout — the gap this file's header names as out of
        # scope. A producer a farmed consumer execs from there IS delivered, so it must not read as a
        # gap: the natural remedy for a false block is to widen an exemption list, i.e. to WEAKEN the
        # gate. Keyed on the deploy script's own archive line AND the file's existence, so the
        # allowance is derived from the code and dies the moment that deployment stops shipping it.
        if [ "$sub" = "orchestrator-harness" ] && [ -f "$root/scripts/$name" ] \
           && grep -q 'archive .*scripts/orchestrator-harness' "$root/scripts/deploy-mac-orchestrator.sh" 2>/dev/null; then
          delivered=$((delivered+1)); continue
        fi
        # ...and the loop SKIPS some members (`setup.sh`: `*.plist|*.test.*) continue`), so a skipped file
        # is NOT delivered — counting it as delivered is the gate's central false negative.
        case "$base" in
          *.plist|*.test.*) ;;
          *) if [ "$sub" = "checkout-hygiene" ] && [ -f "$root/scripts/$name" ]; then
               delivered=$((delivered+1)); continue
             fi ;;
        esac ;;
      *)
        missing="$missing unknown-kind:$kind"; missing_n=$((missing_n+1))
        continue ;;
    esac
    if owner="$(_owner_of "$LANE_PRODUCERS_EXEMPT" "$name")"; then
      gap_n=$((gap_n+1)); gap="$gap $name($owner)"
      # EXEMPT is `script:`, `lib:` AND `other:` (every kind that falls through the case above), so the
      # applied record carries the kind that ACTUALLY routed here.
      applied="$applied $kind:$name "
    else
      missing="$missing $name"; missing_n=$((missing_n+1))
    fi
  done
  # A disclosure that outlives its reason is its own silent failure — and its reason is that it WAS
  # APPLIED, not that the producer still exists. Testing "is it in the population" is inert in exactly
  # the direction that matters: once #1553 delivers `lane-status.py` the exemption stays "live"
  # forever, and if a later PR drops it from `lane_root_srcs` the leftover exemption absorbs the
  # regression as a DECLARED-GAP line instead of a FAIL. So the test is membership of the APPLIED set
  # (a delivered producer is never in it, and neither is one no longer found at all), and it is
  # KIND-QUALIFIED — a bare-name match would let a `state:` disclosure survive on a same-named
  # `script:` producer, which is what happens when #1552 moves a file into `scripts/` and farms it.
  # EXEMPT spans three kinds (script | lib | other), and each is applied by the case above.
  for item in $LANE_PRODUCERS_EXEMPT; do
    case "$applied" in
      *" script:${item%%:*} "*|*" lib:${item%%:*} "*|*" other:${item%%:*} "*) ;;
      *) stale="$stale ${item%%:*}" ;;
    esac
  done
  for item in $LANE_PRODUCERS_STATE_RESIDUAL; do
    case "$applied" in *" state:${item%%:*} "*) ;; *) stale="$stale state:${item%%:*}" ;; esac
  done
  for item in $LANE_PRODUCERS_FOREIGN_RESIDUAL; do
    case "$applied" in *" foreign:${item%%:*} "*) ;; *) stale="$stale foreign:${item%%:*}" ;; esac
  done
  if [ "$n" -lt 1 ]; then
    fail "$label: the producer population handed to this check is EMPTY — 0/0 must never read as clean (#1899)"
    return
  fi
  [ -z "$stale" ] \
    || fail "$label: STALE disclosure — declared but NOT APPLIED this run (its producer is delivered now, moved, or gone):$stale — delete it from LANE_PRODUCERS_EXEMPT / LANE_PRODUCERS_STATE_RESIDUAL / LANE_PRODUCERS_FOREIGN_RESIDUAL, so an exemption cannot outlive its reason (#1899)"
  [ -z "$missing" ] \
    || fail "$label: producer(s) exec'd by a farmed consumer and DELIVERED BY NOTHING:$missing — a fresh \$DEST/scripts gets the farmed consumer without the executable it calls (#1552/#1899). Remedy: add it to the farm array whose destination it belongs in (see FARM_ARRAYS / farm_source_dir), or — if no array can carry it — to the list for its KIND and the owning issue: LANE_PRODUCERS_EXEMPT (a deliverable producer withheld on purpose), LANE_PRODUCERS_STATE_RESIDUAL (state/-resident) or LANE_PRODUCERS_FOREIGN_RESIDUAL (another checkout) — then re-cut LANE_PRODUCERS_CANONICAL"
  # ALWAYS report the split — a check whose only clean line is unreachable (the state class can never
  # be delivered) leaves a reader unable to tell "nothing is missing" from "this never ran".
  if [ "$gap_n" -gt 0 ]; then
    # Echo the names ACTUALLY exempted THIS run, never the static list: after a partial #1553
    # landing a full-list echo contradicts its own count.
    echo "DECLARED-GAP: $label deliverable lane producers still withheld: $gap_n/$n ($gap) (#1552)"
  fi
  if [ "$residual_n" -gt 0 ]; then
    echo "DECLARED-RESIDUAL: $label state/-resident producers exec'd by a farmed consumer and deliverable by NO farm array: $residual_n ($residual) — those consumers ship broken on a fresh box (#1899)"
  fi
  if [ "$foreign_n" -gt 0 ]; then
    echo "DECLARED-FOREIGN: $label producers exec'd from ANOTHER checkout by absolute path: $foreign_n ($foreign) — absent from every box without that checkout (#1899)"
  fi
  if [ -z "$missing" ] && [ -z "$stale" ] && [ "$gap_n" -eq 0 ] && [ "$residual_n" -eq 0 ] && [ "$foreign_n" -eq 0 ]; then
    echo "ok: $label all $delivered derived lane producers declared in a farm array (#1552/#1899)"
  fi
  echo "SUMMARY: $label $n derived producer(s) = $delivered delivered + $((gap_n+residual_n+foreign_n)) disclosed with an owning issue + $missing_n undelivered-and-undisclosed + $(printf '%s\n' ${stale:-} | grep -c . || true) stale disclosure(s) (#1899)"
}

# ---------------------------------------------------------------------------------------------
# PROBES. Each one runs in a COMMAND SUBSTITUTION, so its FAILURES increments cannot leak into this
# suite's counter (the PR #1855 pattern, generalised) — and each asserts a FAILURE the guard must
# produce, so a guard that stopped firing reads as the defect it is rather than as a green.
# ...and a variant that returns WHAT the probe SAID, for the probes whose point is not "it failed" but
# "it failed for the reason it exists". A probe that only counts FAILURES passes for the wrong reason
# the moment any other defect in the same call also fails — measured: the kind-qualified staleness probe
# was satisfied by an unrelated undelivered-producer failure, so a KIND-BLIND mutation survived it.
producer_probe_msg() { # <check-fn> <label> <population> -> merged output, FAILURES restored
  local fn="$1" saved="$FAILURES" out
  shift
  out="$("$fn" "$@" 2>&1)"
  FAILURES="$saved"
  printf '%s' "$out"
}
producer_probe() { # <check-fn> <label> <population> -> the FAILURES delta, on stdout
  local fn="$1" saved="$FAILURES" delta
  shift
  "$fn" "$@" >/dev/null 2>&1
  delta=$((FAILURES - saved))
  FAILURES="$saved"
  printf '%s' "$delta"
}

check_orphan_reaper_farmed() { # [<label>] [<setup.sh>]
  local label="${1:-run1}" setup_file="${2:-$ROOT/pi-bootstrap/setup.sh}" entry="pi-reap-orphans.sh"
  if ! farm_declares fleet_srcs "$entry" "$setup_file"; then
    fail "$label: '$entry' is declared by NO farm array — the com.eldato.pi-reap-orphans job execs \$DEST/scripts/$entry, so the farm would schedule a job whose script is missing (#1862/#1863)"
    return
  fi
  [ -f "$ROOT/scripts/$entry" ] \
    || { fail "$label: fleet_srcs declares '$entry' but scripts/$entry does not exist — the farm skips it SILENTLY"; return; }
  [ -f "$DEST/scripts/$entry" ] \
    || { fail "$label: '$entry' is declared but was NOT farmed into \$DEST/scripts (silent skip) — the scheduled job would find no script"; return; }
  echo "ok: $label the orphan reaper is DECLARED in fleet_srcs and farmed (#1862/#1863)"
}

# NON-VACUITY PROBE for the check above: it must FIRE on an array that lacks the reaper. Runs against
# a THROWAWAY copy of setup.sh with `pi-reap-orphans.sh` removed, so the real file is never
# perturbed; FAILURES is restored exactly as in `producer_probe`.
orphan_probe() { # <probe-label> <setup-copy> -> prints the FAILURES delta
  local saved_failures="$FAILURES" delta
  check_orphan_reaper_farmed "$1" "$2" >/dev/null 2>&1
  delta=$((FAILURES - saved_failures))
  FAILURES="$saved_failures"
  printf '%s' "$delta"
}
PROBE_SETUP_NO_REAPER="$TMP/setup-no-reaper.sh"
sed 's/ pi-reap-orphans\.sh//' "$ROOT/pi-bootstrap/setup.sh" > "$PROBE_SETUP_NO_REAPER"
# Test the ARRAY, not the whole file: `pi-reap-orphans.sh` also appears in setup.sh's comments, so a
# whole-file grep would refuse a correctly-built fixture.
if sed -n 's/^fleet_srcs=(\(.*\))$/\1/p' "$PROBE_SETUP_NO_REAPER" | tr -s ' ' '\n' | grep -Fxq -- 'pi-reap-orphans.sh'; then
  fail "probe fixture's fleet_srcs still carries pi-reap-orphans.sh — the reaper-membership non-vacuity probe cannot run"
elif [ "$(orphan_probe "reaper-probe-absent" "$PROBE_SETUP_NO_REAPER")" -gt 0 ]; then
  echo "ok: the reaper-membership guard FIRES when pi-reap-orphans.sh is absent from fleet_srcs (non-vacuous)"
else
  fail "the reaper-membership guard did NOT fire on an array without pi-reap-orphans.sh — it reads absent as clean"
fi

# FORMS — every extraction form the header declares, on one synthetic consumer pair (hermetic: no
# repo file is touched). A form dropped from `_producer_scan` without being dropped from the header
# fails HERE, which is what keeps the declared surface and the implemented one the same surface. One
# line per form; a form with no line here is a form nobody proved live.
PROBE_FORMS="$TMP/producer-forms"
mkdir -p "$PROBE_FORMS"
cat > "$PROBE_FORMS/consumer.sh" <<'PROBE_FORMS_EOF'
#!/bin/bash
A=$(/usr/bin/python3 "$SCRIPTS/peer.py" 2>/dev/null)                                    # F1 flat
. "$SCRIPTS/lib/shared.sh"                                                              # F1 lib
NORMALIZER="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/normalize.py"       # F2 pwd)
LIB2="${LIB2:-$(dirname "${BASH_SOURCE[0]}")/lib/second.sh}"                            # F2 dirname
FEED=$(/usr/bin/python3 "$HOME/.pi/agent/scripts/flat-home.py" 2>/dev/null)             # F3 scripts
TRV=$(/usr/bin/python3 "$HOME/.pi/agent/state/lane-triage.py" 2>/dev/null)              # F3 state
SUB=$(/usr/bin/python3 "$HOME/.pi/agent/state/queues/claim.py" 2>/dev/null)             # F3 sub-path
SD=$(/usr/bin/python3 "${SCRIPT_DIR}/f1-scriptdir.py" 2>/dev/null)                  # F1 ${SCRIPT_DIR}
SD2=$(/usr/bin/python3 "${SCRIPTDIR}/f1-scriptdir2.py" 2>/dev/null)                     # F1 ${SCRIPTDIR}
JOINL=$(/usr/bin/python3 "$HOME/.pi/agent/scripts/f3b-flat.py" 2>/dev/null)              # F3b sh join-list
FAR=$(cat /tmp/pm.txt | bash /Users/someone/Documents/GitHub/eldato/scripts/postmortem.sh)  # F6 /Users
FAR2=$(cat /tmp/pm.txt | bash /home/someone/scripts/f6-home.sh)                         # F6 /home
FAR3=$(cat /tmp/pm.txt | bash /Users/someone/Documents/GitHub/otherrepo/tools/f6-tools.py)   # F6 non-scripts dir
EXCL=$(cat /tmp/pm.txt | bash /home/someone/agent/scripts/f6-excluded.py)               # F6 exclusion: DROPPED
NEAR="$SCRIPTS/../scripts/normalized.py"                                                # norm: ^../scripts/
MID="$SCRIPTS/a/../b/../norm-mid.py"                                                    # norm: x/../ twice
PREF="$(dirname "${BASH_SOURCE[0]}")/scripts/norm-prefixed.py"                          # norm: ^scripts/
UP="$SCRIPTS/../elsewhere/unresolved-relative.py"                                       # declared residual: must be DROPPED
S8A=$(/usr/bin/python3 "$STATE/f8-state.py" 2>/dev/null)                                # F8 $STATE
S8B=$(/usr/bin/python3 "${STATE_DIR}/f8-statedir.py" 2>/dev/null)                       # F8 ${STATE_DIR}
S8C=$(/usr/bin/python3 "$STATE/queues/f8-queues.py" --apply)                            # F8 sub-path
(F3b's non-HOME variable is proven on the join-LIST shape in consumer.py — see VB there.)
PROBE_FORMS_EOF
cat > "$PROBE_FORMS/consumer.py" <<'PROBE_FORMS_EOF'
import os, pathlib
from pathlib import Path
HERE = os.path.dirname(os.path.abspath(__file__))
STATE = os.path.join(HERE, os.pardir, "state")
PUBLISH = os.path.join(HERE, "publish-live-workspaces.py")          # F4 HERE
SD = os.path.join(SCRIPT_DIR, "f4-scriptdir.py")                    # F4 SCRIPT_DIR
SC = os.path.join(SCRIPTS, "f4-scripts.py")                         # F4 SCRIPTS
LV = os.path.join(STATE, "lane-verdict.py")                         # F5 STATE
LVD = os.path.join(STATE_DIR, "f5-statedir.py")                     # F5 STATE_DIR
JFLAT = os.path.join(HOME, ".pi", "agent", "scripts", "f3b-flat-py.py")      # F3b (py join list)
JSTATE = os.path.join(HOME, ".pi", "agent", "state", "f3b-state.py")         # F3b (py join list)
FS = f"{SCRIPTS}/f4b-scripts.py"                                            # F4b SCRIPTS
FSD = f"{SCRIPT_DIR}/f4b-scriptdir.py"                                      # F4b SCRIPT_DIR
FSH = f"{HERE}/f4b-here.py"                                                 # F4b HERE
FSS = f"{STATE_DIR}/f5b-state.py"                                           # F5 as an f-string
FSS2 = f"{STATE}/f5b-state2.py"                                             # F5 as an f-string (STATE)
FSL = f"{SCRIPTS}/lib/f4b-lib.sh"                                           # F4b sub-path -> lib:
JL = os.path.join(SCRIPTS, "lib", "f4-lib.sh")                              # F4 sub-path -> lib:
P7 = pathlib.Path(SCRIPTS) / "f7-scripts.py"                                # F7 scripts
P8 = str(pathlib.Path(STATE_DIR) / "f7-state.py")                           # F7 STATE_DIR
P9 = pathlib.Path(SCRIPT_DIR) / "f7-scriptdir.py"                           # F7 SCRIPT_DIR
P10 = pathlib.Path(HERE) / "f7-here.py"                                     # F7 HERE
P11 = pathlib.Path(STATE) / "f7-state2.py"                                  # F7 STATE
P12 = Path(SCRIPTS) / "f7-bare.py"                                          # F7 bare (from pathlib import Path)
VB = os.path.join(PI_AGENT, ".pi", "agent", "scripts", "f3b-var.py")   # F3b: a variable that is not HOME
SDC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "f4c-selfdir.py")     # F4c
SDCL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "lib", "f4c-lib.sh") # F4c lib
PROBE_FORMS_EOF
# Two ABSENCES carry a property each, and they are different properties:
#   * `f6-excluded.py` IS expected as `script:f6-excluded.py` (F3 sees any `agent/scripts/<n>`, absolute or
#     not) and is ABSENT as `foreign:f6-excluded.py` — the F6 `/agent/scripts/` exclusion is what keeps it out
#     of the foreign kind, so deleting that exclusion adds a member and goes red;
#   * `unresolved-relative.py` is ABSENT entirely: a `..` the normalization cannot resolve is a DECLARED
#     residual and must be DROPPED, never guessed into an entry. Deleting the guard adds
#     `other:../elsewhere/...` and goes red.
# ⛔ EVERY NAME BELOW IS UNIQUE TO ITS SPELLING. A name shared by two forms proves neither: mutate one
# alternation and the other form still emits the name, the probe stays green, and the header goes on
# claiming a spelling that is dead. (Reviewer B proved exactly that on the pre-fix probes.)
forms_want="$(printf '%s\n' \
  foreign:f6-home.sh foreign:f6-tools.py foreign:postmortem.sh lib:f4-lib.sh lib:f4b-lib.sh lib:f4c-lib.sh lib:normalize.py \
  lib:second.sh lib:shared.sh \
  script:f1-scriptdir.py script:f1-scriptdir2.py script:f3b-flat-py.py script:f3b-flat.py \
  script:f4-scriptdir.py script:f4-scripts.py script:f4b-here.py script:f4b-scriptdir.py \
  script:f3b-var.py script:f4b-scripts.py script:f4c-selfdir.py script:f6-excluded.py \
  script:f7-bare.py \
  script:f7-here.py script:f7-scriptdir.py script:f7-scripts.py \
  script:flat-home.py script:norm-mid.py script:norm-prefixed.py \
  script:normalized.py script:peer.py script:publish-live-workspaces.py \
  state:f3b-state.py state:f5-statedir.py state:f5b-state.py state:f5b-state2.py \
  state:f7-state.py state:f7-state2.py state:f8-state.py state:f8-statedir.py \
  state:lane-triage.py \
  state:lane-verdict.py state:queues/claim.py state:queues/f8-queues.py | sort)"
forms_got="$({ _producer_scan "$PROBE_FORMS/consumer.sh"; _producer_scan "$PROBE_FORMS/consumer.py"; } | sort -u)"
if [ "$forms_got" = "$forms_want" ]; then
  echo "ok: every declared extraction form AND spelling (F1 \$SCRIPTS/\${SCRIPT_DIR}/\${SCRIPTDIR}/lib, F2 pwd/dirname, F3 + F3b agent-dir, F4 SCRIPTS/SCRIPT_DIR/HERE, F4b f-string for both classes, F7 pathlib, F4c python self-dir, F8 bash \$STATE/\$STATE_DIR (with a sub-path), F5 STATE/STATE_DIR, F6 foreign; joins and f-strings routed through ONE classifier so a sub-path lands on lib:/other:) and ALL THREE normalization rules ('^../scripts/', 'x/../' twice, '^scripts/') are LIVE in _producer_scan (#1899)"
else
  fail "the extraction forms do not match the DECLARED surface — got:$(printf '\n  %s' $forms_got | tr '\n' '|') want:$(printf '\n  %s' $forms_want | tr '\n' '|') (#1899)"
fi
# CLOSURE — the derivation must close TRANSITIVELY (a producer's own producers are in the population)
# and must REPORT an entrypoint handed to it, from a synthetic tree so the probe cannot drift with the
# real repo.
PROBE_CLOSURE="$TMP/producer-closure"
mkdir -p "$PROBE_CLOSURE/scripts" "$PROBE_CLOSURE/scripts/lib" "$PROBE_CLOSURE/scripts/orchestrator-harness" \
  "$PROBE_CLOSURE/pi-bootstrap" "$PROBE_CLOSURE/tools/fleet"
printf 'fleet_srcs=(root.sh)\nlib_srcs=(lib-root.sh)\nmerge_gate_srcs=()\nfleet_tools=(tool-fleet.py)\nmcp_harness_srcs=(mcp-root.py)\n' > "$PROBE_CLOSURE/pi-bootstrap/setup.sh"
printf '#!/bin/bash\nY=$(/usr/bin/python3 "$SCRIPTS/hop1.py")\n' > "$PROBE_CLOSURE/scripts/root.sh"
printf '#!/bin/bash\nZ=$(/usr/bin/python3 "$SCRIPTS/hop2.py")\n' > "$PROBE_CLOSURE/scripts/hop1.py"
# A subdirectory dest (`$SCRIPTS/fleet/<n>`) must be followed to its REAL source dir (`tools/fleet/`),
# not to `scripts/fleet/` (which does not exist) — enqueueing the destination path would silently make
# this a leaf and drop `hop-deep.py` from the population.
printf '#!/bin/bash\nW=$(/usr/bin/python3 "$HOME/.pi/agent/state/lane-x.py")\nX=$(/usr/bin/python3 "$SCRIPTS/fleet/other-tool.py")\n' > "$PROBE_CLOSURE/scripts/hop2.py"
printf '#!/bin/bash\nD=$(/usr/bin/python3 "$SCRIPTS/hop-deep.py")\n' > "$PROBE_CLOSURE/tools/fleet/other-tool.py"
# A farm ROOT read from its OWN source dir, not from `scripts/` — proves `farm_source_dir` is applied.
cat > "$PROBE_CLOSURE/tools/fleet/tool-fleet.py" <<'PYFLEET'
driver = os.path.join(SCRIPTS, "hop-fleet.py")
helper = os.path.join(HERE, "sibling.py")
candidates = [
    os.path.join(HERE, "shared.py"),
    os.path.join(os.path.dirname(HERE), "shared.py"),
]
PYFLEET
# A lib ROOT: `farm_source_dir lib_srcs` must read it from `scripts/lib/`, not `scripts/`. Its own exec
# site is the proof — with the arm wrong the root is never found, `hop4.py` silently leaves the
# population, and the set comparison stays green because it compares two sets that agree.
printf '#!/bin/bash\nL4=$(/usr/bin/python3 "$SCRIPTS/hop4.py")\n' > "$PROBE_CLOSURE/scripts/lib/lib-root.sh"
# An `mcp_harness_srcs` ROOT — the SAME proof for the src-one-down / dest-flat arm (`scripts/
# orchestrator-harness/` → `$DEST/scripts/`). Its live entry (`lane_registry.py`) execs nothing, so
# without this root deleting the arm reddens NOTHING: `scripts/lane_registry.py` does not exist and the
# `[ -f ]` guard skips it silently. That is #3442 rule 3 exactly — an assertion whose value cannot vary
# under any mutation of the diff. With this root, deleting the arm resolves `mcp-root.py` under
# `scripts/` (absent) and `hop-mcp.py` leaves the population, which the comparison NAMES.
printf '#!/bin/bash\nMC=$(/usr/bin/python3 "$SCRIPTS/hop-mcp.py")\n' > "$PROBE_CLOSURE/scripts/orchestrator-harness/mcp-root.py"
printf '#!/bin/bash\nS=$(/usr/bin/python3 "$SCRIPTS/lib/shared.sh")\n' > "$PROBE_CLOSURE/scripts/entry.sh"
# SAME BASENAME, DIFFERENT FILE: `entry3.sh` execs `lib/entry3.sh`. The self-edge filter must keep it —
# a basename-blind filter drops it, the closure never enqueues `scripts/lib/entry3.sh`, and `hop5.py`
# silently leaves the population (the pin stays green because it compares two sets that agree).
printf '#!/bin/bash\nE3=$(/usr/bin/python3 "$SCRIPTS/lib/entry3.sh")\n' > "$PROBE_CLOSURE/scripts/entry3.sh"
printf '#!/bin/bash\nH5=$(/usr/bin/python3 "$SCRIPTS/hop5.py")\n' > "$PROBE_CLOSURE/scripts/lib/entry3.sh"
printf '#!/bin/bash\nS2=$(/usr/bin/python3 "$SCRIPTS/hop3.py")\n' > "$PROBE_CLOSURE/scripts/entry2.sh"
# `root.sh` and `tool-fleet.py` are farm ROOTS, not found producers; `entry.sh`/`entry2.sh` are
# ENTRYPOINTS, so they ARE reported (every one of them — a second entrypoint that went unreported would
# be exactly the hand-list gap this gate exists to close).
closure_want="$(printf '%s\n' \
  lib:entry3.sh lib:shared.sh other:fleet/other-tool.py other:fleet/sibling.py script:shared.py script:entry.sh script:entry2.sh \
  script:entry3.sh script:hop-deep.py \
  script:hop-fleet.py script:hop-mcp.py script:hop1.py script:hop2.py script:hop3.py script:hop4.py \
  script:hop5.py state:lane-x.py | sort)"
closure_got="$(derive_lane_producers "$PROBE_CLOSURE" scripts/entry.sh scripts/entry2.sh scripts/entry3.sh | sort -u)"
if [ "$closure_got" = "$closure_want" ]; then
  echo "ok: the producer closure is TRANSITIVE, follows a subdir dest to its real source dir, reads each root from its own dir (fleet_tools, lib_srcs AND the src-one-down mcp_harness_srcs), keeps a SAME-BASENAME substrate that is a different file, and reports EVERY entrypoint (6 hops + 3 entrypoints) (#1899)"
else
  fail "the producer closure is not transitive — got:$(printf '\n  %s' $closure_got | tr '\n' '|') want:$(printf '\n  %s' $closure_want | tr '\n' '|') (#1899)"
fi
# FARM-ARRAY FLOOR — an array setup.sh declares but the derivation does not read must FAIL. Without
# this probe the floor could be deleted and the only visible consequence would be a smaller population.
PROBE_FLOOR="$TMP/producer-floor"
mkdir -p "$PROBE_FLOOR/pi-bootstrap"
printf 'fleet_srcs=(a.sh)\nlib_srcs=()\nmerge_gate_srcs=()\nfleet_tools=()\nbrand_new_srcs=(b.sh)\n' > "$PROBE_FLOOR/pi-bootstrap/setup.sh"
if [ "$(producer_probe check_farm_arrays "$PROBE_FLOOR" "floor-probe")" -gt 0 ]; then
  echo "ok: a farm array the derivation does NOT read trips the root-set floor (#1899)"
else
  fail "an unread farm array did NOT trip the root-set floor — an unscanned array means invisible producers (#1899)"
fi
# DELIVERY-LADDER PROBE — the `script)` branch must consult `FARM_ARRAYS` BY NAME, never a hand list.
# A fixed list can only be as right as the day it was typed; this probe declares an array
# (`zz_flat_srcs`) that NO list in this file contains, adds it to `FARM_ARRAYS` the way setup.sh
# requires, and asserts a member of it is delivered. Two controls keep the green meaningful: an array
# absent from `FARM_ARRAYS` is NOT consulted (so the first assertion is about the enumeration and not
# about "everything reads delivered"), and a `lib_srcs` member is NOT flat (it lands at
# `$DEST/scripts/lib/<n>`, so calling `script:<n>` delivered would be a false PASS of exactly the
# kind the missing `mcp_harness_srcs` arm produced in the other direction).
# ⛔ `zz_flat_srcs`'s DESTINATION KIND comes from `FARM_DEST_KIND_SEAM`, not from the map above: the
# probe must not edit the map it is testing against (see the seam's own comment). Everything else in
# this probe — the membership in `FARM_ARRAYS`, the entry name, the delivered answer — is the real
# code path.
PROBE_LADDER="$TMP/producer-ladder"
mkdir -p "$PROBE_LADDER/pi-bootstrap"
printf 'fleet_srcs=(flat-x.sh)\nlib_srcs=(lib-x.sh)\nmerge_gate_srcs=()\ngraph_srcs=()\nmcp_harness_srcs=()\nzz_flat_srcs=(zz-flat-producer.sh)\n' > "$PROBE_LADDER/pi-bootstrap/setup.sh"
if ( FARM_ARRAYS="$FARM_ARRAYS zz_flat_srcs" FARM_DEST_KIND_SEAM="zz_flat_srcs"; delivered_flat zz-flat-producer.sh "$PROBE_LADDER" ); then
  echo "ok: the delivery ladder enumerates FARM_ARRAYS BY NAME — a flat array no hand list names still delivers its producer (#1899)"
else
  fail "the delivery ladder does not consult FARM_ARRAYS by name — a sixth flat array reads DELIVERED BY NOTHING over a file setup.sh writes, i.e. the false block whose documented remedy weakens the gate (#1899)"
fi
# The control is a SINGLE-VARIABLE one: the seam still says `zz_flat_srcs` is flat, so the only
# difference from the assertion above is membership in `FARM_ARRAYS`. Without the seam this would
# also be testing the kind map, and a green would say less than it appears to.
if ( FARM_DEST_KIND_SEAM="zz_flat_srcs"; delivered_flat zz-flat-producer.sh "$PROBE_LADDER" ); then
  fail "the delivery ladder delivers from an array FARM_ARRAYS does NOT name — the root-set floor is the only thing enforcing membership, so a member of an unread array reads as delivered (#1899)"
else
  echo "ok: an array absent from FARM_ARRAYS is NOT consulted (positive control for the ladder probe) (#1899)"
fi
if ( delivered_flat lib-x.sh "$PROBE_LADDER" ); then
  fail "the delivery ladder reports a lib_srcs member as FLAT-delivered — it lands at \$DEST/scripts/lib/<n>, so a script:<n> consumer still finds nothing, which is a false PASS (#1899)"
else
  echo "ok: a lib_srcs member is NOT flat-delivered (farm_dest_kind is consulted, not bypassed) (#1899)"
fi
# DEST-KIND PROBE — the two directions the `farm_dest_kind` default must get right, asserted on a
# SYNTHETIC tree because the live tree cannot express either one: today every `FARM_ARRAYS` member is
# mapped, so no real array can exercise the unknown arm and a bug in it would be invisible (#3442
# rule 3). `zz_subdir_srcs` writes `$DEST/scripts/lib/`, i.e. a SUBDIRECTORY destination — the shape
# the old `* -> flat` default mis-graded.
#   1. NO FALSE PASS: `delivered_flat` must NOT credit an unknown-kind array's member as flat, or a
#      `script:<n>` consumer reads DELIVERED over `$DEST/scripts/<n>` that nothing writes.
#   2. NO SILENT SKIP: `check_farm_dest_kinds` must FAIL LOUDLY naming the array, or the honest
#      remedy for that false block would be to widen another list (i.e. weaken the gate).
#   3. POSITIVE CONTROL: the REAL `FARM_ARRAYS` passes the floor. Without it a `check_farm_dest_kinds`
#      that failed unconditionally would satisfy (2) and redden every run.
PROBE_DESTKIND="$TMP/producer-destkind"
mkdir -p "$PROBE_DESTKIND/pi-bootstrap"
printf 'fleet_srcs=(flat-x.sh)\nzz_subdir_srcs=(subdir-producer.sh)\n' > "$PROBE_DESTKIND/pi-bootstrap/setup.sh"
if ( FARM_ARRAYS="$FARM_ARRAYS zz_subdir_srcs"; delivered_flat subdir-producer.sh "$PROBE_DESTKIND" ); then
  fail "the delivery ladder credits an UNKNOWN-destination array as flat — a <n> written to \$DEST/scripts/lib/<n> is reported DELIVERED at \$DEST/scripts/<n>, which is the false PASS the fail-closed default was supposed to prevent (#1899)"
else
  echo "ok: a member of an array with an UNKNOWN destination kind is NOT credited as flat-delivered (no false PASS) (#1899)"
fi
if ( FARM_ARRAYS="$FARM_ARRAYS zz_subdir_srcs"; producer_probe check_farm_dest_kinds "dest-kind-probe" ) | grep -q '^0$'; then
  fail "an array in FARM_ARRAYS with NO destination kind did NOT trip the dest-kind floor — it is silently skipped, so its producers read DELIVERED BY NOTHING over files setup.sh writes (#1899)"
else
  echo "ok: an UNKNOWN-destination array in FARM_ARRAYS trips the dest-kind floor by name (fail-closed LOUDLY, not silently) (#1899)"
fi
if ( producer_probe check_farm_dest_kinds "dest-kind-real" ) | grep -q '^0$'; then
  echo "ok: the REAL FARM_ARRAYS passes the dest-kind floor (positive control — every declared array is mapped) (#1899)"
else
  fail "the dest-kind floor FAILS on the real FARM_ARRAYS — an array setup.sh declares has no farm_dest_kind arm, so its destination is unknown (#1899)"
fi
# DRIFT PIN — a population that cannot be built, or that shrank, substituted or GREW, must never read
# as clean. The GROWTH case is #1899's own defect: an exec site no farm array delivers.
#
# The population this run is judged on, derived ONCE. Both checks below consume the SAME value, so the
# population that is PINNED and the population that is DISPOSITIONED can never disagree.
# FIRST: the derivation's ROOT set must cover every farm array setup.sh declares, or a consumer the
# farm delivers is never scanned and its producers are invisible — a silently smaller population, which
# is the #1899 defect one level up. The list of arrays is checked against setup.sh, not trusted.
# The TWO real-tree invocations below are the only detectors of a population that silently SHRANK (a
# form `forms-probe` does not cover) and of an unread farm array. Every probe calls these functions
# directly, so a probe set alone cannot see the wiring: deleting either invocation leaves the suite green.
# They are proven by the SENTINEL assertion at the end of this block, NOT by re-asserting their output —
# an output assertion cannot tell "never ran" from "ran and failed", and reporting a drift failure as
# "its invocation is unproven" sends the reader to the wrong file.
check_farm_arrays "$ROOT" "run1"
check_farm_dest_kinds "run1"
# #4388 — the harness-directory census: every non-test executable in `scripts/orchestrator-harness/` is
# farm-declared or pinned as decided-not-farmed, so a merged tool the farm never ships stops being
# invisible. Repo-side only (arrays + the directory), so it runs once, here.
check_harness_dir_census "$ROOT" "run1"
# #3259 — fleet-tools census: every non-test tools/fleet/*.py is farm-declared or pinned with a reason.
check_fleet_tools_census "$ROOT" "run1"
# NON-VACUITY PROBES for that arm, on a SYNTHETIC tree, so the arm is proven able to fail rather than
# merely present (#3442 rule 3, the inert-assertion class). The FAIL must NAME the file: an arm that
# reddens without naming what to decide sends the reader to the wrong place.
PROBE_CENSUS="$TMP/census-probe"
mkdir -p "$PROBE_CENSUS/scripts/orchestrator-harness" "$PROBE_CENSUS/pi-bootstrap"
printf 'fleet_srcs=(orchestrator-harness/declared.sh)\n' > "$PROBE_CENSUS/pi-bootstrap/setup.sh"
: > "$PROBE_CENSUS/scripts/orchestrator-harness/declared.sh"
: > "$PROBE_CENSUS/scripts/orchestrator-harness/undecided.sh"
: > "$PROBE_CENSUS/scripts/orchestrator-harness/declared.test.sh"
# (a) UNDECIDED — a tool in the directory that no array declares. This is #4388's own shape.
# ⛔ CAPTURE, THEN TEST THE CAPTURE (#841/#864): the probe's output is a PRODUCER like any other, and a
# pipe into `grep -q` lets that grep exit at its first match and kill the probe with SIGPIPE under
# `pipefail` — the arm would then read as "did not redden by name" over a probe that reddened.
probe_out="$(producer_probe_msg check_harness_dir_census "$PROBE_CENSUS" "census-probe-added")"
if grep -q 'undecided.sh is in scripts/orchestrator-harness/ and in NO farm array' <<<"$probe_out"; then
  echo "ok: an UNDECLARED harness tool reddens the census arm BY NAME (#4388)"
else
  fail "the census arm did NOT redden by name over an undeclared harness tool — it cannot see the #4388 gap"
fi
# (b) THE TEST FILE IS NOT A MEMBER — the probe tree carries `declared.test.sh`, and (a) above must have
# complained about `undecided.sh` ONLY. Asserted so the exclusion cannot quietly widen to real tools.
probe_out="$(producer_probe_msg check_harness_dir_census "$PROBE_CENSUS" "census-probe-tests")"
if grep -q 'declared.test.sh' <<<"$probe_out"; then
  fail "the census arm graded a *.test.sh as a farm decision — tests are not part of the layer, and this arm is a membership test rather than a census"
else
  echo "ok: the census arm excludes test suites (*.test.sh) from the decision population (#4388)"
fi
# (c) DECIDED-NOT-FARMED MUST BE SILENT — the positive control: pin the undeclared file and require 0.
if [ "$( HARNESS_DIR_NOT_FARMED="undecided.sh" producer_probe check_harness_dir_census "$PROBE_CENSUS" "census-probe-clean" )" = "0" ]; then
  echo "ok: a PINNED harness tool passes the census arm (the decision is the remedy, not a red every run)"
else
  fail "a pinned harness tool still FAILED the census arm — the arm reddens over a decision that was made, i.e. a false block"
fi
# (d) STALE DECISION — a pinned name that is not in the directory.
probe_out="$( HARNESS_DIR_NOT_FARMED="gone.sh undecided.sh" producer_probe_msg check_harness_dir_census "$PROBE_CENSUS" "census-probe-stale" )"
if grep -q 'gone.sh does not exist' <<<"$probe_out"; then
  echo "ok: a STALE census decision reddens by name (#1899)"
else
  fail "a LISTED name that does not exist did NOT redden the census arm — the decision list can outlive its reason"
fi
# #3259 — NON-VACUITY PROBES for the fleet-tools census, on SYNTHETIC trees, so every arm is proven
# able to fail rather than merely present. Each FAIL must NAME the file/decision.
PROBE_FLEET="$TMP/fleet-tools-census-probe"
mkdir -p "$PROBE_FLEET/pi-bootstrap" "$PROBE_FLEET/tools/fleet"
printf 'fleet_tools=(declared.py)\n' > "$PROBE_FLEET/pi-bootstrap/setup.sh"
: > "$PROBE_FLEET/tools/fleet/declared.py"
: > "$PROBE_FLEET/tools/fleet/undecided.py"
: > "$PROBE_FLEET/tools/fleet/declared.test.py"
: > "$PROBE_FLEET/tools/fleet/test_remote.py"
# (a) UNDECIDED — a non-test tool in the directory that fleet_tools does not declare.
probe_out="$(producer_probe_msg check_fleet_tools_census "$PROBE_FLEET" "fleet-census-probe-added")"
if grep -q 'undecided.py is in tools/fleet/ and in NO farm array' <<<"$probe_out"; then
  echo "ok: an UNDECLARED fleet tool reddens the fleet-tools census BY NAME (#3259)"
else
  fail "the fleet-tools census did NOT redden by name over an undeclared tool — it cannot see the #3259 gap"
fi
# (b) BOTH TEST SPELLINGS ARE NOT MEMBERS — `*.test.py` and `test_*.py`.
if grep -Eq 'declared\.test\.py|test_remote\.py' <<<"$probe_out"; then
  fail "the fleet-tools census graded a test suite as a farm decision — tests are not part of the layer"
else
  echo "ok: the fleet-tools census excludes *.test.py and test_*.py from the decision population (#3259)"
fi
# (c) DECIDED-NOT-FARMED MUST BE SILENT, and a CLEAN population with an EMPTY decision list must still
# print its summary line (the harness census's `n_pinned > 0` floor would suppress it).
probe_out="$( FLEET_TOOLS_NOT_FARMED="undecided.py" producer_probe_msg check_fleet_tools_census "$PROBE_FLEET" "fleet-census-probe-clean" )"
if [ "$( FLEET_TOOLS_NOT_FARMED="undecided.py" producer_probe check_fleet_tools_census "$PROBE_FLEET" "fleet-census-probe-clean" )" = "0" ] \
   && grep -q 'ok: fleet-census-probe-clean fleet-tools census: 2 tool(s) = 1 farm-declared + 1 decided-not-farmed, 0 undecided' <<<"$probe_out"; then
  echo "ok: a PINNED fleet tool passes the census arm AND the clean summary line prints (#3259)"
else
  fail "a pinned fleet tool failed the census arm or its clean summary line was suppressed (output: $probe_out)"
fi
PROBE_FLEET_CLEAN="$TMP/fleet-tools-census-clean"
mkdir -p "$PROBE_FLEET_CLEAN/pi-bootstrap" "$PROBE_FLEET_CLEAN/tools/fleet"
printf 'fleet_tools=(declared.py second.py)\n' > "$PROBE_FLEET_CLEAN/pi-bootstrap/setup.sh"
: > "$PROBE_FLEET_CLEAN/tools/fleet/declared.py"
: > "$PROBE_FLEET_CLEAN/tools/fleet/second.py"
probe_out="$(producer_probe_msg check_fleet_tools_census "$PROBE_FLEET_CLEAN" "fleet-census-probe-emptypin" )"
if [ "$(producer_probe check_fleet_tools_census "$PROBE_FLEET_CLEAN" "fleet-census-probe-emptypin" )" = "0" ] \
   && grep -q 'ok: fleet-census-probe-emptypin fleet-tools census: 2 tool(s) = 2 farm-declared + 0 decided-not-farmed, 0 undecided' <<<"$probe_out"; then
  echo "ok: an EMPTY FLEET_TOOLS_NOT_FARMED list still prints the clean census line (#3259)"
else
  fail "the clean census line was suppressed with an EMPTY FLEET_TOOLS_NOT_FARMED list (output: $probe_out)"
fi
# (d) STALE PIN — a pinned name that is not in the directory.
probe_out="$( FLEET_TOOLS_NOT_FARMED="gone.py undecided.py" producer_probe_msg check_fleet_tools_census "$PROBE_FLEET" "fleet-census-probe-stale" )"
if grep -q 'gone.py does not exist' <<<"$probe_out"; then
  echo "ok: a STALE fleet-tools decision reddens by name (#3259)"
else
  fail "a LISTED fleet tool that does not exist did NOT redden the census arm"
fi
# (e) CONTRADICTION — the same name declared AND pinned is one decision, not two.
probe_out="$( FLEET_TOOLS_NOT_FARMED="declared.py" producer_probe_msg check_fleet_tools_census "$PROBE_FLEET" "fleet-census-probe-contra" )"
if grep -q 'declared.py is FARM-DECLARED and also in FLEET_TOOLS_NOT_FARMED' <<<"$probe_out"; then
  echo "ok: a FARM-DECLARED fleet tool also pinned as not-farmed reddens by name (#3259)"
else
  fail "the declared+pinned contradiction arm did NOT redden by name"
fi
# (f) DECLARED-BUT-MISSING — a stale declaration naming a file the repo does not ship.
PROBE_FLEET_MISSING="$TMP/fleet-tools-census-missing"
mkdir -p "$PROBE_FLEET_MISSING/pi-bootstrap" "$PROBE_FLEET_MISSING/tools/fleet"
printf 'fleet_tools=(declared.py missing.py)\n' > "$PROBE_FLEET_MISSING/pi-bootstrap/setup.sh"
: > "$PROBE_FLEET_MISSING/tools/fleet/declared.py"
probe_out="$(producer_probe_msg check_fleet_tools_census "$PROBE_FLEET_MISSING" "fleet-census-probe-missing-decl" )"
if grep -q 'fleet_tools declares missing.py but tools/fleet/missing.py does not exist' <<<"$probe_out"; then
  echo "ok: a STALE fleet_tools declaration reddens by name (#3259)"
else
  fail "a fleet_tools entry naming a non-existent file did NOT redden the census arm"
fi
# (g) EMPTY/TESTS-ONLY POPULATION and MISSING DIRECTORY — non-vacuity floors, never 0/0 clean.
PROBE_FLEET_EMPTY="$TMP/fleet-tools-census-empty"
mkdir -p "$PROBE_FLEET_EMPTY/pi-bootstrap" "$PROBE_FLEET_EMPTY/tools/fleet"
printf 'fleet_tools=()\n' > "$PROBE_FLEET_EMPTY/pi-bootstrap/setup.sh"
: > "$PROBE_FLEET_EMPTY/tools/fleet/only.test.py"
: > "$PROBE_FLEET_EMPTY/tools/fleet/test_only.py"
probe_out="$(producer_probe_msg check_fleet_tools_census "$PROBE_FLEET_EMPTY" "fleet-census-probe-empty")"
if grep -q 'fleet-tools census came out EMPTY' <<<"$probe_out"; then
  echo "ok: a TESTS-ONLY fleet-tools population reddens as EMPTY, never 0/0 clean (#3259)"
else
  fail "an EMPTY fleet-tools census did NOT redden — an empty population must never read clean"
fi
PROBE_FLEET_NODIR="$TMP/fleet-tools-census-nodir"
mkdir -p "$PROBE_FLEET_NODIR/pi-bootstrap"
printf 'fleet_tools=()\n' > "$PROBE_FLEET_NODIR/pi-bootstrap/setup.sh"
probe_out="$(producer_probe_msg check_fleet_tools_census "$PROBE_FLEET_NODIR" "fleet-census-probe-nodir")"
if grep -q 'there is no tools/fleet/ under' <<<"$probe_out"; then
  echo "ok: a MISSING tools/fleet/ directory reddens the census arm (#3259)"
else
  fail "a missing tools/fleet/ directory did NOT redden the census arm"
fi
LANE_PRODUCERS_DERIVED=""
_ENTRY_ARGS=""
for _e in $LAUNCHD_ENTRY_PRODUCERS; do _ENTRY_ARGS="$_ENTRY_ARGS scripts/$_e"; done
# shellcheck disable=SC2086  # $_ENTRY_ARGS is a deliberate word list of entrypoint paths
if LANE_PRODUCERS_DERIVED="$(derive_lane_producers "$ROOT" $_ENTRY_ARGS)"; then
  :
else
  fail "could not derive the producer population (the exec-site closure did not converge) — refusing to report completeness over a population the guard could not build (#1899)"
fi
check_producer_population "producer-set" "$LANE_PRODUCERS_DERIVED"
# ⛔ (agent-infra#4176 review round 2, P2) PROSE MUST NOT BE ABLE TO SATISFY THIS PIN. `_producer_scan`
# greps the WHOLE file and does not strip comments, so a doc block spelling the F1 form is a producer as
# far as the pin is concerned. `rail-bg.sh`'s rung on `atomic-land.sh` is the live case (MEASURED: with an
# inline `..` in `rail_candidates()` and the F1 form left in the header, the derivation still produced
# `script:atomic-land.sh` — from the COMMENT). So: delete `rail_candidates()` from a COPY and require the
# entry to VANISH. If it survives, some other line (a comment, a doc) is what the pin is really reading.
# MUTANT this reddens: re-spelling the path in `rail-bg.sh`'s header — the copy still yields the entry and
# the assertion fails, naming the file that must be de-spelled.
_rb="$ROOT/scripts/landing/rail-bg.sh"
if [ -f "$_rb" ]; then
  _rb_copy="$TMP/rail-bg.no-ladder.sh"
  awk '/^rail_candidates\(\) *\{/ { skip = 1 } skip && /^\}/ { skip = 0; next } !skip' "$_rb" > "$_rb_copy"
  if grep -q '^rail_candidates' "$_rb_copy"; then
    fail "producer-set: could not remove rail_candidates() from the probe copy of rail-bg.sh, so the prose check below cannot run"
  else
    _rb_from_code="$(_producer_scan "$_rb_copy" | grep -c '^script:atomic-land.sh$' || true)"
    if [ "${_rb_from_code:-0}" -eq 0 ]; then
      echo "ok: producer-set: rail-bg.sh's atomic-land.sh entry comes from CODE, not prose (0 entries once rail_candidates() is removed)"
    elif grep -qE '\$\{?(SCRIPTS|SCRIPT_DIR|SCRIPTDIR)\}?/atomic-land\.sh' "$_rb"; then
      fail "producer-set: rail-bg.sh still derives script:atomic-land.sh with rail_candidates() removed, and a line spelling the F1 form is present — a producer PINNED SATISFIED BY PROSE (#1899). Describe that rung without spelling the path (agent-infra#4176)."
    else
      fail "producer-set: rail-bg.sh still derives script:atomic-land.sh with rail_candidates() removed, and no F1 form was found — find what else in the file is being read as an exec site"
    fi
  fi
else
  fail "producer-set: no rail-bg.sh at $_rb, so the prose-satisfies-the-pin check cannot run — a check that silently skips is a check nobody knows ran"
fi
# ══════════════════════════════════════════════════════════════════════════════════════════════
# `--cut` — THE COMPUTED RE-CUT REMEDY FOR `LANE_PRODUCERS_CANONICAL`.
#
# The pin above is a LITERAL snapshot and it must STAY one: the drift control's whole value is that
# the expected set comes from an INDEPENDENT oracle (a recorded commit), not from the derivation
# under test. A pin computed at compare time would compare the derivation to itself — a tautology,
# an inert control that can no longer FAIL on the thing it exists to catch (agent-infra #3174).
#
# What must never happen is the OTHER failure: a human HAND-TYPING the new value when a producer
# legitimately moves. That is the stale-pin class this repo has already paid for twice (#3122,
# #3124: a hand-carried digest drifted from the artifact it pinned). So the remedy is COMPUTED, the
# same way `test-sanctioned-identity.mjs --cut` and `check-false-pass-shapes.sh --update-baseline`
# produce theirs: this mode prints the exact block derived from THIS tree's code, and the resulting
# diff is the review artifact. The value is never invented, only re-derived.
#
# (The remainder of the file is SKIPPED: `--cut` is a remedy, not a test run.)
cut_pin_block() { # <derived-population on stdin> -> the pin body, kind-ordered, wrapped at 110 cols
  awk -v W=110 '
    NF { kind=$0; sub(/:.*/, "", kind); n[kind]++; e[kind, n[kind]]=$0 }
    END {
      split("script lib state foreign other", order, " ")
      for (i=1; i<=5; i++) {
        k=order[i]; if (!n[k]) continue
        line=""
        for (j=1; j<=n[k]; j++) {
          v=e[k, j]
          if (line == "")            { line=v }
          else if (length(line)+1+length(v) > W) { print line; line=v }
          else                        { line=line " " v }
        }
        if (line != "") print line
      }
    }'
}
if [ "${1:-}" = "--cut" ]; then
  if [ -z "$LANE_PRODUCERS_DERIVED" ]; then
    echo "cut: REFUSED — the derivation produced an EMPTY population, and an empty population is not a pin (0/0 never reads as clean)" >&2
    exit 1
  fi
  printf '<<<PIN-BEGIN>>>\n'
  printf '%s\n' "$LANE_PRODUCERS_DERIVED" | cut_pin_block
  printf '<<<PIN-END>>>\n'
  printf 'cut: %s entr(y|ies) derived from the CODE at %s\n' \
    "$(printf '%s\n' "$LANE_PRODUCERS_DERIVED" | grep -c .)" "$ROOT" >&2
  exit 0
fi
# EMPTY — the maximal silent skip: a scan that found nothing has verified nothing, and 0/0 must never
# read as clean (the H1 probe from PR #1855, now against the derivation instead of a hand list).
# Asserted on the MESSAGE, not the count: an empty set ALSO trips the set comparison, so a count-only
# assertion is satisfied with the empty-population branch deleted (mutation-verified).
case "$(producer_probe_msg check_producer_population "pin-probe-empty" "")" in
  *"population is EMPTY"*)
    echo "ok: an EMPTY derived population trips the population floor (0/0 never reads as clean)" ;;
  *) fail "an EMPTY derived population did NOT trip the population floor — the guard read 0/0 as clean" ;;
esac
# UNDERSIZED — one producer dropped, every remaining entry delivered or dispositioned, so ONLY the set
# comparison can catch it: the exact shape of a delivery set that lost an entry.
POP_SHORT="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | grep -vx 'script:objective.py' | tr '\n' ' ')"
if [ "$(producer_probe check_producer_population "pin-probe-short" "$POP_SHORT")" -gt 0 ]; then
  echo "ok: a DROPPED producer trips the population pin (the set is bound, not merely counted)"
else
  fail "a DROPPED producer did NOT trip the population pin — an undersized population read as clean"
fi
# COUNT-PRESERVING substitution (review H7, PR #1855, carried forward): drop `objective.py` and
# duplicate `lane-actions.py`, so the size is unchanged and only a SET comparison can see it.
POP_SWAP="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | grep -vx 'script:objective.py' | tr '\n' ' ')"
POP_SWAP="$POP_SWAP script:lane-actions.py"
if [ "$(producer_probe check_producer_population "pin-probe-swap" "$POP_SWAP")" -gt 0 ]; then
  echo "ok: a COUNT-PRESERVING substitution trips the population pin (set binding, not a count floor)"
else
  fail "a COUNT-PRESERVING substitution did NOT trip the population pin — objective.py read as guarded while absent"
fi
# GROWTH — #1899 ITSELF. A producer a farmed consumer has started to exec is an ADDITION to the
# population, and an addition must be dispositioned rather than absorbed: pre-#1899 the gate could not
# see `lane-triage.py` at all and printed `ok: all 7 ...` over it.
POP_ADDED="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | tr '\n' ' ') script:newly-exec.py"
if [ "$(producer_probe check_producer_population "pin-probe-added" "$POP_ADDED")" -gt 0 ]; then
  echo "ok: a NEWLY EXEC'D producer trips the population pin (never a quieter green — #1899)"
else
  fail "a NEWLY EXEC'D producer did NOT trip the population pin — the derivation can grow silently (#1899)"
fi
# DISPOSITION — the two directions of the `state/` class. A NAMED residual is a disclosed gap (not a
# failure: #1553 owns `lane-triage.py`); an UNNAMED one is a producer no array delivers and no issue
# owns, which must fail rather than join a growing list of silent gaps. The probe population is the
# PINNED set — tree-independent, and complete, so the stale-disclosure rule (which spans BOTH
# disclosure lists) is satisfied inside the probe instead of firing on a deliberately partial one.
POP_PROBE="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | tr '\n' ' ')"
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-owned-state" "$POP_PROBE")" -gt 0 ]; then
  fail "a NAMED state residual FAILED the disposition check — an owned disclosure must not read as a defect (#1899)"
else
  echo "ok: a NAMED state residual is a disclosed gap, not a failure (no false block)"
fi
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-unowned-state" "$POP_PROBE state:unowned-producer.py")" -gt 0 ]; then
  echo "ok: an UNOWNED state producer trips the disposition check (a new state/ exec site cannot enter silently)"
else
  fail "an UNOWNED state producer did NOT trip the disposition check — a producer no farm delivers read as clean (#1899)"
fi
# THE GATE'S CENTRAL PROPERTY, pinned as a probe: a derived `script:`/`lib:` producer that is in NO
# farm array and in NO disclosure list must FAIL. Without this probe the whole disposition half could
# be reduced to `missing="$missing"` and every other probe would still pass — a green gate with the
# #1899 hole re-opened one line down. (Not hypothetical: reviewer B proved it by mutation on the
# pre-fix tree.)
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-undelivered-script" "$POP_PROBE script:newly-exec.py")" -gt 0 ]; then
  echo "ok: an UNDELIVERED, UNEXEMPTED script producer trips the disposition check (#1899)"
else
  fail "an UNDELIVERED script producer did NOT trip the disposition check — the gate's central property is unproven"
fi
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-undelivered-lib" "$POP_PROBE lib:newly-exec.sh")" -gt 0 ]; then
  echo "ok: an UNDELIVERED, UNEXEMPTED lib producer trips the disposition check (#1899)"
else
  fail "an UNDELIVERED lib producer did NOT trip the disposition check"
fi
# ...and the FOREIGN class the same way: a cross-checkout producer must be disclosed, never absorbed.
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-unowned-foreign" "$POP_PROBE foreign:elsewhere.sh")" -gt 0 ]; then
  echo "ok: an UNDISCLOSED foreign producer trips the disposition check (#1899)"
else
  fail "an UNDISCLOSED foreign producer did NOT trip the disposition check"
fi
# SUBDIRECTORY DEST — both directions. `$SCRIPTS/fleet/<n>` IS delivered (by `fleet_tools`, from
# `tools/fleet/`), so it must not be reported as undelivered; anything else in a subdir has no array and
# must be disclosed. Without the first direction the check would false-block a legitimately farmed file
# and the natural fix would be to widen the exemption list — i.e. to make it weaker.
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-other-delivered" "$POP_PROBE other:fleet/liveness.py")" -gt 0 ]; then
  fail "a subdir dest DELIVERED by fleet_tools FAILED the disposition check — a legitimately farmed file must not read as a gap (#1899)"
else
  echo "ok: a subdir dest carried by fleet_tools is DELIVERED, not a gap (no false block)"
fi
# `fleet/<n>` arrives as EITHER `other:fleet/<n>` or `script:fleet/<n>` depending on the spelling, and
# `setup.sh` mkdirs `$DEST/scripts/fleet/` for the same array — so both must be delivered, or the day
# someone writes the other spelling the gate false-blocks and the fix looks like widening the exemptions.
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-script-fleet" "$POP_PROBE script:fleet/liveness.py")" -gt 0 ]; then
  fail "a fleet/ producer spelled \`script:fleet/<n>\` FAILED the disposition check — the same destination as \`other:fleet/<n>\` must be delivered by fleet_tools (#1899)"
else
  echo "ok: a fleet/ producer is DELIVERED under either spelling (other:fleet/ and script:fleet/)"
fi
# WHOLE-WORD MEMBERSHIP. `farm_declares` matches with `grep -Fxq`, and EVERY delivery decision in this
# check rides on it: weaken it to a substring match and an array entry that was merely RENAMED
# (`lane-actions.py` -> `lane-actions.py.old`) reads as delivering `lane-actions.py`, i.e. the gate
# reports a producer delivered on the strength of a different filename — the #1899 direction exactly.
PROBE_WHOLEWORD="$TMP/producer-wholeword"
mkdir -p "$PROBE_WHOLEWORD/pi-bootstrap"
printf 'fleet_srcs=(lane-actions.py.old)\nlib_srcs=()\nmerge_gate_srcs=()\nlane_root_srcs=()\n' \
  > "$PROBE_WHOLEWORD/pi-bootstrap/setup.sh"
WHOLEWORD_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-wholeword" "script:lane-actions.py" "$PROBE_WHOLEWORD")"
case "$WHOLEWORD_MSG" in
  *"DELIVERED BY NOTHING"*"lane-actions.py"*)
    echo "ok: array membership is WHOLE-WORD — a renamed entry does not count as delivering the original" ;;
  *) fail "a renamed array entry (lane-actions.py.old) counted as delivering lane-actions.py — \`farm_declares\` is matching a SUBSTRING, so a producer can read as delivered while nothing farms it (#1899)" ;;
esac
# ⛔ THE PROBE MUST BE ABLE TO FAIL (review of the head, MEASURED). It used to ask about
# `state:refresh-queues.py`, the flat spelling of the residual `queues/refresh-queues.py` — but that
# entry LEFT `LANE_PRODUCERS_STATE_RESIDUAL` when #1874 retired its only consumer, so from that
# landing on the probe asked about a name NO disclosure covers and passed for the trivial reason
# ("nothing is disclosed"). Measured with a substring-broken `_owner_of`: GREEN before the deletion,
# GREEN after it. The probe now uses a name that PREFIXES a surviving entry —
# `state:lane-confirm` vs the disclosure `state:lane-confirm.py:#1797` — so an exact matcher still
# refuses it (no `lane-confirm:` item exists) and a substring matcher adopts it and REDs. That is
# the property the probe exists to hold, and it is graded by a fixture that can go red.
OWNER_SUB_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-owner-exact" "state:lane-confirm")"
case "$OWNER_SUB_MSG" in
  *"DELIVERED BY NOTHING"*"state/lane-confirm"*)
    echo "ok: a disclosure entry is matched by its WHOLE name — a truncated path does not adopt a producer" ;;
  *) fail "a producer was adopted by a disclosure entry for a DIFFERENT name ($(printf '%s' "$OWNER_SUB_MSG" | head -c 300)) — \`_owner_of\` is matching a substring (#1899)" ;;
esac
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-other-undelivered" "$POP_PROBE other:subnew/x.py")" -gt 0 ]; then
  echo "ok: an UNDELIVERED subdir producer trips the disposition check (#1899)"
else
  fail "an UNDELIVERED subdir producer did NOT trip the disposition check"
fi
# ...and the GLOB-farmed directory is delivered without any array entry, so a member must not be
# reported as a gap. `setup.sh` copies `scripts/checkout-hygiene/*` in a loop; the check asks the
# SOURCE dir, which is what that loop iterates.
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-glob-delivered" "$POP_PROBE other:checkout-hygiene/corruption_canary.py")" -gt 0 ]; then
  fail "a member of the GLOB-farmed dir FAILED the disposition check — a delivered file must not read as a gap (#1899)"
else
  echo "ok: a member of the directory-GLOB farm (scripts/checkout-hygiene/) is DELIVERED, not a gap"
fi
# ...but the loop's own SKIP rules (`*.plist|*.test.*) continue`) mean a member it does NOT copy is not
# delivered. Counting it as delivered is the gate's central false negative: the producer is absent from a
# fresh farm and nothing says so.
GLOB_SKIP_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-glob-skipped" \
  "$POP_PROBE other:checkout-hygiene/deepseek-balance-watch.test.sh")"
case "$GLOB_SKIP_MSG" in
  *"DELIVERED BY NOTHING"*)
    echo "ok: a member the glob loop SKIPS (*.test.*) is NOT counted as delivered" ;;
  *) fail "a file the glob loop SKIPS was counted as delivered — the delivery branch ignores setup.sh's own skip rules (#1899)" ;;
esac
# ...and the FOREIGN list's own remedy must work: a cross-checkout producer disclosed there is a
# DECLARED-FOREIGN line, not a FAIL. (The remedy string used to name only two of the three lists, so
# following it for a `foreign:` producer produced a STALE + DELIVERED-BY-NOTHING pair.)
_FOREIGN_SAVED_LIST="$LANE_PRODUCERS_FOREIGN_RESIDUAL"
LANE_PRODUCERS_FOREIGN_RESIDUAL="$_FOREIGN_SAVED_LIST elsewhere.sh:#1234"
FOREIGN_REMEDY_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-foreign-disclosed" "$POP_PROBE foreign:elsewhere.sh")"
LANE_PRODUCERS_FOREIGN_RESIDUAL="$_FOREIGN_SAVED_LIST"
case "$FOREIGN_REMEDY_MSG" in
  *FAIL*) fail "a foreign producer DISCLOSED in LANE_PRODUCERS_FOREIGN_RESIDUAL was reported as a defect — the remedy its own FAIL prints does not work for foreign: ($(printf '%s' "$FOREIGN_REMEDY_MSG" | head -c 300))" ;;
  *"DECLARED-FOREIGN"*) echo "ok: a foreign producer disclosed in LANE_PRODUCERS_FOREIGN_RESIDUAL is a declared residual, not a failure (the remedy works)" ;;
  *) fail "a disclosed foreign producer produced neither a failure nor a DECLARED-FOREIGN line" ;;
esac
# EXEMPT must be USABLE for the kinds that are routed to it. `lib:` and `other:` producers fall through
# to it (only `state:`/`foreign:` have their own lists), so an exempted one must be a disclosed gap and
# produce NO failure — otherwise the FAIL's own remedy ("add it to LANE_PRODUCERS_EXEMPT") does not
# work for two of the five kinds, and the only guidance printed is the one action that breaks the run.
_EXEMPT_SAVED="$LANE_PRODUCERS_EXEMPT"
LANE_PRODUCERS_EXEMPT="$_EXEMPT_SAVED newlib.sh:#1234"
LIB_EXEMPT_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-lib-exempt" "$POP_PROBE lib:newlib.sh")"
LANE_PRODUCERS_EXEMPT="$_EXEMPT_SAVED subdir/x.py:#1234"
OTHER_EXEMPT_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-other-exempt" "$POP_PROBE other:subdir/x.py")"
LANE_PRODUCERS_EXEMPT="$_EXEMPT_SAVED"
case "$LIB_EXEMPT_MSG" in
  *FAIL*) fail "an EXEMPTED lib producer was still reported as a defect — the FAIL remedy does not work for lib: ($(printf '%s' "$LIB_EXEMPT_MSG" | head -c 300))" ;;
  *) echo "ok: an EXEMPTED lib producer is a disclosed gap, not a failure (the remedy works)" ;;
esac
case "$OTHER_EXEMPT_MSG" in
  *FAIL*) fail "an EXEMPTED subdir producer was still reported as a defect — the FAIL remedy does not work for other: ($(printf '%s' "$OTHER_EXEMPT_MSG" | head -c 300))" ;;
  *) echo "ok: an EXEMPTED subdir producer is a disclosed gap, not a failure (the remedy works)" ;;
esac
# A NESTED producer a FLAT array DOES carry is delivered at `$DEST/scripts/<sub>/<n>` (the copy loop's
# `dest="$DEST/scripts/$base"` keeps the `/`), so it must NOT read as a gap. Probed in BOTH directions:
# the positive arm is the live `landing/batch-land.py` membership, and the negative arm is a sibling of
# the same SHAPE (`subdir/…`) that no array carries — without it, an arm that delivered EVERY `other:`
# entry would pass the positive probe alone, i.e. the false PASS the ladder exists to refuse.
NESTED_FLAT_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-other-nested-flat" "$POP_PROBE other:landing/batch-land.py")"
case "$NESTED_FLAT_MSG" in
  *FAIL*) fail "a NESTED producer carried by a FLAT array read as DELIVERED BY NOTHING — the remedy the FAIL prints ('add it to the farm array whose destination it belongs in') is already satisfied, so the only action left is a dishonest exemption (#4308): $(printf '%s' "$NESTED_FLAT_MSG" | grep 'DELIVERED BY NOTHING' | head -c 300)" ;;
  *) echo "ok: a NESTED producer carried by a FLAT array is delivered (a farm entry is not a gap, #4308)" ;;
esac
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-other-nested-gap" "$POP_PROBE other:nosuchdir/nosuch-producer.py")" -gt 0 ]; then
  echo "ok: an UNDECLARED nested producer still trips the disposition check (the nested-delivery arm is membership, not a blanket pass)"
else
  fail "an UNDECLARED nested producer passed — delivering every other: entry is a false PASS, not a fix (#4308)"
fi
# STALE-AFTER-DELIVERY — the direction the whole stale rule exists for, and the one a "is it still in
# the population" test CANNOT see: once #1553 lands, `lane-status.py` is delivered, so its exemption is
# inert — and an inert exemption would absorb a LATER regression (the file dropped back out of
# `lane_root_srcs`) as a harmless DECLARED-GAP line instead of a FAIL. Synthesised here with a tree
# whose `lane_root_srcs` carries it, so the probe does not depend on #1553 having landed.
PROBE_DELIVERED="$TMP/producer-delivered"
mkdir -p "$PROBE_DELIVERED/pi-bootstrap"
printf 'fleet_srcs=(%s)\nlib_srcs=(%s)\nmerge_gate_srcs=(record-review.sh)\nlane_root_srcs=(lane-status.py)\n' \
  "$(farm_array_entries fleet_srcs | tr '\n' ' ')" "$(farm_array_entries lib_srcs | tr '\n' ' ')" \
  > "$PROBE_DELIVERED/pi-bootstrap/setup.sh"
DELIVERED_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-stale-delivered" "$POP_PROBE" "$PROBE_DELIVERED")"
case "$DELIVERED_MSG" in
  *"STALE disclosure"*"lane-status.py"*)
    case "$DELIVERED_MSG" in
      *"DELIVERED BY NOTHING:  lane-status.py"*|*"DELIVERED BY NOTHING: lane-status.py"*)
        fail "the stale-after-delivery probe also reported lane-status.py as undelivered — it is not testing what it claims" ;;
      *) echo "ok: a disclosure whose producer is now DELIVERED is STALE (an exemption cannot outlive its reason)" ;;
    esac ;;
  *) fail "a delivery that makes an exemption inert did NOT trip the stale check — the exemption would silently absorb a later regression (#1899)" ;;
esac
# EMPTY POPULATION at THIS check (the pin has its own empty probe; this one proves the disposition half
# cannot read 0/0 as clean if it is ever called with a population the derivation failed to build).
# Asserted on the MESSAGE: with an empty population the STALE channel also fires (nothing was applied),
# so a count-only assertion is satisfied with the empty-population branch deleted — the same defect cycle
# 3 fixed for the pin. Asserted a second time with every disclosure list EMPTIED, which is the state the
# #1553 cleanup produces: there the stale channel is silent, and the empty-population branch is the ONLY
# thing standing between 0/0 and a clean read.
case "$(producer_probe_msg check_producer_farm_declared "dispo-probe-empty" "")" in
  *"population handed to this check is EMPTY"*)
    echo "ok: an EMPTY population handed to the disposition check trips it (0/0 never reads as clean)" ;;
  *) fail "an EMPTY population passed the disposition check — 0/0 read as clean (#1899)" ;;
esac
_EXEMPT_SAVED2="$LANE_PRODUCERS_EXEMPT"; _STATE_SAVED="$LANE_PRODUCERS_STATE_RESIDUAL"
_FOREIGN_SAVED="$LANE_PRODUCERS_FOREIGN_RESIDUAL"
LANE_PRODUCERS_EXEMPT=""; LANE_PRODUCERS_STATE_RESIDUAL=""; LANE_PRODUCERS_FOREIGN_RESIDUAL=""
case "$(producer_probe_msg check_producer_farm_declared "dispo-probe-empty-bare" "")" in
  *"population handed to this check is EMPTY"*)
    echo "ok: an EMPTY population trips the disposition check with ALL disclosure lists empty (the stale channel cannot mask it)" ;;
  *) fail "0/0 read as clean once the disclosure lists were emptied — the empty-population branch is the only guard and it did not fire (#1899)" ;;
esac
LANE_PRODUCERS_EXEMPT="$_EXEMPT_SAVED2"; LANE_PRODUCERS_STATE_RESIDUAL="$_STATE_SAVED"
LANE_PRODUCERS_FOREIGN_RESIDUAL="$_FOREIGN_SAVED"
# THE REPORT LINES ARE PART OF THE GATE. A SUMMARY that adds up differently, an `ok:` printed beside a
# FAIL, or inverted ADDED/REMOVED labels are all ways the instrument lies while still exiting correctly —
# none of the probes above looks at them.
# The disclosed member of this probe population is `state:lane-confirm.py` (#1797): it has to be a name
# its disclosure list ACTUALLY carries, and it stopped being `state:claim.py` when #1874 retired that
# file's only consumer and the entry left `LANE_PRODUCERS_STATE_RESIDUAL` with it.
DUP_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-report" \
  "state:lane-confirm.py script:heartbeat-loop.sh script:undelivered-demo.py")"
case "$DUP_MSG" in
  *"SUMMARY: dispo-probe-report 3 derived producer(s) = 0 delivered + 2 disclosed with an owning issue + 1 undelivered-and-undisclosed"*)
    echo "ok: the SUMMARY tallies delivered + disclosed + undelivered against the population (3 = 0 + 2 + 1)" ;;
  *) fail "the SUMMARY arithmetic is wrong — it must satisfy n == delivered + disclosed + undelivered: $(printf '%s' "$DUP_MSG" | grep 'SUMMARY:' | head -c 200)" ;;
esac
case "$DUP_MSG" in
  *"ok: dispo-probe-report"*)
    fail "an affirmative \`ok:\` was printed on a run with a FAIL — that is the false-clean read this whole check exists to close (#1552/#1899)" ;;
  *) echo "ok: no \`ok:\` line is printed while a producer is undelivered" ;;
esac
# ADDED vs REMOVED are swapped by `comm -13`/`comm -23`; a population with one of each must name them on the
# right sides, or a reader is sent to the wrong file.
POP_MOVED="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | grep -vx 'script:objective.py' | tr '\n' ' ') script:moved-in.py"
MOVED_MSG="$(producer_probe_msg check_producer_population "pin-probe-moved" "$POP_MOVED")"
case "$MOVED_MSG" in
  *"ADDED: script:moved-in.py"*"REMOVED: script:objective.py"*)
    echo "ok: an ADDED producer and a REMOVED one are named on the right sides of the pin's report" ;;
  *) fail "the pin's ADDED/REMOVED labels are wrong or missing: $(printf '%s' "$MOVED_MSG" | head -c 300)" ;;
esac
# STALE DISCLOSURE — the reverse direction: a name that is exempted or residual but that the derivation
# no longer finds is describing a world that no longer exists, and must be deleted rather than trusted.
POP_STALE="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | grep -vx 'script:lane-status.py' | tr '\n' ' ')"
# ...and the STALE column of the SUMMARY (a hardcoded 0 there would misreport one column while the rest
# stays right — the same class of lie the report probes exist to close).
STALE_COL_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-stale-column" "$POP_STALE")"
case "$STALE_COL_MSG" in
  *"+ 1 stale disclosure(s)"*)
    echo "ok: the SUMMARY reports the stale-disclosure count (1 stale, not a hardcoded 0)" ;;
  *) fail "the SUMMARY does not report its stale-disclosure count: $(printf '%s' "$STALE_COL_MSG" | grep 'SUMMARY:' | head -c 200)" ;;
esac
if [ "$(producer_probe check_producer_farm_declared "dispo-probe-stale-exempt" "$POP_STALE")" -gt 0 ]; then
  echo "ok: a STALE exemption trips the disposition check (an exemption cannot outlive its reason)"
else
  fail "a STALE exemption did NOT trip the disposition check — a disclosure whose producer is gone read as clean"
fi
# ...and EACH disclosure list's stale leg must be LIVE, not just the exempt one. The loop above walks three
# lists; the probe above removes an `EXEMPT` producer, so it observes ONE leg and a one-line deletion of the
# FOREIGN leg left the suite green (found by a fresh review of #4067, whose new entry is covered by exactly
# that leg). Every disclosure list is therefore exercised with a producer declared ONLY in it, removed from
# the population — `applied` cannot carry it, so a live leg reports it STALE and a missing one stays silent.
POP_STALE_FOREIGN="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | grep -vx 'foreign:orch-loop.sh' | tr '\n' ' ')"
STALE_FOREIGN_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-stale-foreign" "$POP_STALE_FOREIGN")"
case "$STALE_FOREIGN_MSG" in
  *"STALE disclosure"*"foreign:orch-loop.sh"*)
    echo "ok: a foreign disclosure whose producer left the population is STALE (the FOREIGN stale leg is live)" ;;
  *) fail "a foreign disclosure survived its producer leaving the population — the FOREIGN leg of the stale loop is missing (#1899): $(printf '%s' "$STALE_FOREIGN_MSG" | grep 'STALE\|SUMMARY' | head -c 200)" ;;
esac
# ...and the FOREIGN leg must be KIND-QUALIFIED, like the EXEMPT and STATE legs below. The probe directly
# above cannot see that property: it removes `foreign:orch-loop.sh` from the population OUTRIGHT, so no
# same-named producer of another kind survives to keep the entry alive, and a KIND-BLIND matcher
# (`*":${item%%:*} "*`) still reads it stale — measured 2026-11-20, when that mutation left this whole
# suite at rc 0. So the population is rebuilt the way `dispo-probe-stale-kind` does it: strip the
# `foreign:` entry and re-introduce the same BASENAME as a `script:` producer, disclosed for the duration
# so it reaches `applied` (`check_producer_farm_declared` records `applied` as `$kind:$name`).
# Kind-qualified ⇒ the foreign entry is STILL stale; kind-blind ⇒ it reads as applied and stays silent.
POP_STALE_FOREIGN_KIND="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | grep -vx 'foreign:orch-loop.sh' | tr '\n' ' ') script:orch-loop.sh"
_STALE_FK_EXEMPT="$LANE_PRODUCERS_EXEMPT"
LANE_PRODUCERS_EXEMPT="$_STALE_FK_EXEMPT orch-loop.sh:#9999"
STALE_FOREIGN_KIND_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-stale-foreign-kind" "$POP_STALE_FOREIGN_KIND")"
LANE_PRODUCERS_EXEMPT="$_STALE_FK_EXEMPT"
# ⛔ THE PRECONDITION IS ASSERTED, because the property below is CONDITIONAL on it. The discrimination
# only exists while the same-named `script:` producer actually REACHES `applied`: the day a farm array
# delivers `orch-loop.sh`, `delivered_flat` returns BEFORE the EXEMPT arm (`delivered=$((delivered+1));
# continue`), so `applied` never records `script:orch-loop.sh` — and then a KIND-BLIND matcher reads
# `foreign:orch-loop.sh` stale exactly like the kind-qualified one, i.e. the probe stays GREEN while the
# property it exists for is gone. Live today (`grep -c orch-loop pi-bootstrap/setup.sh` → 0), silently
# vacuous the day that changes (review of #4067, P3). The DECLARED-GAP line echoes the names the EXEMPT
# arm applied THIS run, so it is direct evidence of `applied`, not a proxy for it.
case "$STALE_FOREIGN_KIND_MSG" in
  *"DECLARED-GAP"*"orch-loop.sh(#9999)"*)
    echo "ok: the FOREIGN kind probe's same-named OTHER-KIND producer reached \`applied\` (script:orch-loop.sh disclosed for the probe) — its discriminating power is live, not vacuous" ;;
  *) fail "the FOREIGN kind probe is VACUOUS on this tree: 'script:orch-loop.sh' did not reach \`applied\` (no DECLARED-GAP line naming it), so a KIND-BLIND matcher would read foreign:orch-loop.sh stale exactly like the correct one and this probe could no longer witness the property — pick a basename no farm array delivers, or retire the probe if the whole class is gone (#1899)" ;;
esac
case "$STALE_FOREIGN_KIND_MSG" in
  *"STALE disclosure"*"foreign:orch-loop.sh"*)
    echo "ok: a FOREIGN disclosure is matched by KIND — a same-named producer in another kind does not keep it alive" ;;
  *)
    # ⛔ THIS ROW CANNOT, ON ITS OWN, TELL THE TWO CAUSES APART — a KIND-BLIND matcher and a MISSING
    # FOREIGN leg are BOTH silent for a foreign entry. Naming one of them as the cause is what the
    # liveness row above was corrected for (review of #4067, P3: a deletion of the FOREIGN loop made
    # this row report KIND-BLIND, a cause it never observed). The leg-live probe IS the discriminator:
    # it strips the entry from the population OUTRIGHT, so a LIVE leg reports it stale under ANY matcher,
    # while a missing leg reports nothing. Attribute from its message, never from this row's own silence.
    case "$STALE_FOREIGN_MSG" in
      *"STALE disclosure"*"foreign:orch-loop.sh"*)
        fail "a FOREIGN disclosure survived on the strength of a same-named producer in another kind — the FOREIGN staleness matcher is KIND-BLIND (#1899); probe said: $(printf '%s' "$STALE_FOREIGN_KIND_MSG" | grep 'STALE\|SUMMARY' | head -c 300)" ;;
      *)
        fail "the FOREIGN stale loop reported NOTHING for foreign:orch-loop.sh — the FOREIGN leg is MISSING (the leg-live row above names that same cause), so this row cannot witness the KIND property at all; it is NOT evidence of a kind-blind matcher (#1899); probe said: $(printf '%s' "$STALE_FOREIGN_KIND_MSG" | grep 'STALE\|SUMMARY' | head -c 300)" ;;
    esac ;;
esac
# ...and staleness is KIND-QUALIFIED: `lane-triage.py` as a `script:` producer does NOT keep its
# `state:` residual alive. This is the shape of a #1553 landing that farms the file — without the kind
# in the match, the residual would survive on the strength of a same-named producer in another dir.
POP_STALE_KIND="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | grep -vx 'state:lane-triage.py' | tr '\n' ' ') script:lane-triage.py"
# ⛔ The probe MUST put a same-named producer into the APPLIED set, or it proves nothing: with
# `script:lane-triage.py` merely present-but-undelivered, `applied` stays empty for it and the stale
# channel fires under a kind-blind matcher too. Exempting it for the duration is what makes the two
# implementations differ — shipped code names `state:lane-triage.py`, a kind-blind one stays silent.
_STALE_KIND_EXEMPT="$LANE_PRODUCERS_EXEMPT"
LANE_PRODUCERS_EXEMPT="$_STALE_KIND_EXEMPT lane-triage.py:#9999"
# Asserted on the MESSAGE, not on the count: `script:lane-triage.py` is (correctly) also reported as
# undelivered here, so a count-only assertion is satisfied by that failure and a KIND-BLIND mutation
# would survive it. This probe is about the STALE channel specifically.
STALE_KIND_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-stale-kind" "$POP_STALE_KIND")"
LANE_PRODUCERS_EXEMPT="$_STALE_KIND_EXEMPT"
# ...and the SAME property for the EXEMPT channel: an exemption whose producer has MOVED to a `state:` slot
# must go stale. Without this probe the EXEMPT matcher can be made kind-blind (`*":${name} "*`) and every
# other probe still passes, because the population above never has the exempted name in a disclosed slot.
POP_STALE_EXEMPT_KIND="$(printf '%s\n' $LANE_PRODUCERS_CANONICAL | grep -vx 'script:lane-status.py' | tr '\n' ' ') state:lane-status.py"
_STATE_RESIDUAL_SAVED="$LANE_PRODUCERS_STATE_RESIDUAL"
LANE_PRODUCERS_STATE_RESIDUAL="$_STATE_RESIDUAL_SAVED lane-status.py:#9999"
STALE_EXEMPT_KIND_MSG="$(producer_probe_msg check_producer_farm_declared "dispo-probe-stale-exempt-kind" "$POP_STALE_EXEMPT_KIND")"
LANE_PRODUCERS_STATE_RESIDUAL="$_STATE_RESIDUAL_SAVED"
case "$STALE_EXEMPT_KIND_MSG" in
  *"STALE disclosure"*"lane-status.py"*)
    echo "ok: an EXEMPTION whose producer moved is STALE under the KIND it moved to (exempt matcher is kind-qualified)" ;;
  *) fail "an exemption survived its producer moving to another kind — the EXEMPT staleness matcher is KIND-BLIND (#1899)" ;;
esac
case "$STALE_KIND_MSG" in
  *"STALE disclosure"*"state:lane-triage.py"*)
    echo "ok: a disclosure is matched by KIND — a same-named producer elsewhere does not keep it alive" ;;
  *)
    fail "a state disclosure survived on the strength of a same-named script producer — the stale check is KIND-BLIND (#1899); probe said: $(printf '%s' "$STALE_KIND_MSG" | head -c 400)" ;;
esac

# #1178 — shared-library farm: scripts/lib/pid-identity.sh must land at
# $DEST/scripts/lib/pid-identity.sh, byte-identical to the repo copy, and the
# farmed reaper (which resolves the library from its OWN sibling directory) must
# actually load it. Farming the reaper without the library re-arms the hourly
# com.eldato.pi-session-reaper job with a fail-closed exit-3 abort on every pass.
check_identity_lib_farmed() {
  local label="$1"
  local dest="$DEST/scripts/lib/pid-identity.sh"
  local reaper="$DEST/scripts/pi-reap-idle.sh"
  [ -f "$dest" ] \
    || { fail "$label: lib/pid-identity.sh not farmed into scripts/lib/ (#1178 lib farm missing)"; return; }
  if diff -q "$ROOT/scripts/lib/pid-identity.sh" "$dest" >/dev/null 2>&1; then
    echo "ok: $label farmed lib/pid-identity.sh == repo copy (#1178)"
  else
    fail "$label: farmed lib/pid-identity.sh differs from scripts/lib/pid-identity.sh (stale copy!)"
  fi
  [ -f "$reaper" ] \
    || { fail "$label: pi-reap-idle.sh missing from the farm — cannot test its library resolution"; return; }
  # The farmed reaper sources the library BEFORE it parses argv, so a missing or
  # broken library IS the exit-3 "identity library missing" abort. `--help` is
  # the read-only mode: it signals nothing and touches no store.
  local out rc
  out="$(bash "$reaper" --help 2>&1)" && rc=0 || rc=$?
  if [ "$rc" -eq 0 ] && ! grep -q "identity library missing" <<<"$out"; then
    echo "ok: $label farmed reaper resolves sibling lib/pid-identity.sh (--help rc=0)"
  else
    fail "$label: farmed reaper could not load its library (rc=$rc): $(head -1 <<<"$out")"
  fi
}

# #1178 unit 3 — fleet-tools farm: the scheduled lane-liveness report driver
# (tools/fleet/lane_liveness.py in the REPO) and its sibling classifier
# (tools/fleet/liveness.py) must land under $DEST/scripts/fleet/, byte-identical
# to the repo copies, in the layout that makes liveness.lib_path() resolve to the
# FARMED library (scripts/fleet/ <-> scripts/lib/ preserved). Farming the driver
# without the classifier is the driver's loud exit-2 "cannot import" abort on
# every 30-minute pass; farming either into a repo symlink is the #427 TCC
# failure (launchd cannot read ~/Documents).
#
# #1277: the farmed destination is scripts/fleet/, NEVER tools/fleet/. Repo
# copies stay in the repo's tools/fleet/ (pi's scan only looks at
# ~/.pi/agent/tools/) — do not rename the source directory.
check_fleet_tools_farmed() {
  local label="$1"
  local driver="$DEST/scripts/fleet/lane_liveness.py"
  local classifier="$DEST/scripts/fleet/liveness.py"
  [ -f "$driver" ] \
    || { fail "$label: lane_liveness.py not farmed into scripts/fleet/ (#1178 unit 3 farm missing)"; return; }
  [ -f "$classifier" ] \
    || { fail "$label: liveness.py not farmed beside the driver (the import would exit 2)"; return; }
  if diff -q "$ROOT/tools/fleet/lane_liveness.py" "$driver" >/dev/null 2>&1; then
    echo "ok: $label farmed lane_liveness.py == repo copy (#1178)"
  else
    fail "$label: farmed lane_liveness.py differs from tools/fleet/lane_liveness.py (stale copy!)"
  fi
  if diff -q "$ROOT/tools/fleet/liveness.py" "$classifier" >/dev/null 2>&1; then
    echo "ok: $label farmed liveness.py == repo copy (#1178)"
  else
    fail "$label: farmed liveness.py differs from tools/fleet/liveness.py (stale copy!)"
  fi
  # #3259 — DERIVED FROM THE ARRAY, not a hand list: every tool in fleet_tools must land byte-identical
  # in scripts/fleet/, so a newly-added array entry is pinned by this arm automatically. The driver and
  # classifier above are diffed specifically (and are skipped here to avoid duplicate output).
  local base tool_decl
  tool_decl="$(farm_array_entries fleet_tools)"
  if [ -z "$tool_decl" ]; then
    fail "$label: fleet_tools is empty or unreadable — the fleet-tools byte check has no population (#3259)"
    return
  fi
  for base in $tool_decl; do
    case "$base" in lane_liveness.py|liveness.py) continue ;; esac
    if diff -q "$ROOT/tools/fleet/$base" "$DEST/scripts/fleet/$base" >/dev/null 2>&1; then
      echo "ok: $label farmed $base == repo copy (#3259)"
    else
      fail "$label: farmed $base differs from (or is missing vs) tools/fleet/$base"
    fi
  done
  # Both hooks load their workspace helper before argument parsing. Isolate
  # startup from the checkout, user site and any configured override paths.
  local hook
  for hook in codex_owner_question_hook.py antigravity_owner_question_hook.py; do
    if (cd "$TMP" && env -i HOME="$HOME_DIR" PATH="$PATH" python3 -IB "$DEST/scripts/fleet/$hook" --help >/dev/null); then
      echo "ok: $label farmed $hook imports its workspace helper"
    else
      fail "$label: farmed $hook failed to start from scripts/fleet/"
    fi
  done
  # The farmed driver must actually start from the farmed layout: it imports its
  # sibling classifier and forks the shared identity library. `--help` is the
  # read-only mode (no cmux call, no store read, no issue); the pinned
  # PI_PID_IDENTITY_LIB is the farmed library, never the repo's.
  local out rc
  out="$(cd "$TMP" && env HOME="$HOME_DIR" \
         PI_PID_IDENTITY_LIB="$DEST/scripts/lib/pid-identity.sh" \
         python3 "$driver" --help 2>&1)" && rc=0 || rc=$?
  if [ "$rc" -eq 0 ] && ! grep -q "cannot import" <<<"$out"; then
    echo "ok: $label farmed driver imports its classifier (--help rc=0)"
  else
    fail "$label: farmed lane-liveness driver failed to start (rc=$rc): $(head -1 <<<"$out")"
  fi
}

# #1277 — the DURABLE regression guard. pi's startup scan
# (dist/migrations.js checkDeprecatedExtensionDirs) treats ANY entry in
# ~/.pi/agent/tools/ other than fd/rg/fd.exe/rg.exe as a legacy "custom tools"
# directory. On a hit it prints a deprecation notice and then BLOCKS in an
# untimed keypress wait (showDeprecationWarnings: stdin.once("data") with no
# timeout and no end/error handler) — so one stray entry there hangs EVERY
# fresh interactive pi boot, which is the entire fleet's dispatch path. This
# asserts the FINAL state independently of setup.sh's own guard, so removing
# that guard still leaves the regression caught.
check_tools_dir_clean() {
  local label="$1" stray="" entry
  [ -d "$DEST/tools" ] \
    || { echo "ok: $label no $DEST/tools/ at all (nothing for pi's scan to reject)"; return; }
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    case "$(printf '%s' "$entry" | tr '[:upper:]' '[:lower:]')" in
      fd|rg|fd.exe|rg.exe) ;;   # pi's own auto-extracted binaries — permitted
      .*) ;;                    # hidden entries are ignored by pi's check too
      *) stray="$stray $entry" ;;
    esac
  done <<< "$(ls -A "$DEST/tools" 2>/dev/null)"
  if [ -n "$stray" ]; then
    fail "$label: $DEST/tools/ has non-fd/rg entries:$stray — pi blocks interactive boot on these (#1277)"
  else
    echo "ok: $label \$DEST/tools/ has no non-fd/rg entry (pi's startup scan stays quiet)"
  fi
}

# #1277 migration — a machine that ALREADY has the deprecated farm must end up
# without it, or the freeze persists (the farm re-created the directory within
# minutes of a local workaround, which is why the repo had to change).
check_legacy_tools_farm_removed() {
  local label="$1"
  if [ -e "$DEST/tools/fleet" ]; then
    fail "$label: deprecated $DEST/tools/fleet/ still present (the pi boot-blocker survives the migration)"
  else
    echo "ok: $label deprecated tools/fleet/ is gone (#1277 migration)"
  fi
}

# #1178 unit 4 — the PROMOTED liveness read in tools/fleet/fleet-health.py.
#
# Its `PID DEAD` used to come from `_alive(pid)` = a bare `os.kill(pid, 0)`: no
# start-time fence, no zombie rule. It now reads through the FARMED
# scripts/lib/pid-identity.sh via its sibling classifier's probe boundary (the
# same library the kill-path reaper sources). These controls pin both directions:
#
#   * the dead witness still FIRES — an absent pid, and a ZOMBIE. A zombie is the
#     crisp pre-fix failure: `os.kill(zombie, 0)` SUCCEEDS, so the bare existence
#     check read a defunct process as a live lane (no flag at all).
#   * an unresolvable read ABSTAINS as `PID ? (...)`, never `PID DEAD` — for pid
#     REUSE (off-fence), for a broken `ps`, for an unusable recorded start, and
#     when the canonical library is ABSENT. That last leg is the NEGATIVE control:
#     a "promotion" that fell back to a bare existence check prints `PID DEAD`
#     with no library on disk, and this test fails.
#   * an ABSTENTION must not SUPPRESS the quiet/CPU suspect ladder (#1178 A-class):
#     a stale lane whose identity could not be read is still a SUSPECT, never a
#     clean `✅ no suspects`. The same holds one level up: an unreadable or
#     shape-drifted HOOK STORE reports the scan INCOMPLETE with exit 1, and still
#     lists any suspect the ladder found.
#
# The positive legs are HERMETIC about the environment (see `run_promotion`), so a
# green pin also proves the scripts/fleet/ <-> scripts/lib/ RELATIVE layout survived
# the farm: move the farmed library and they degrade to `PID ? (unreadable)`.
check_fleet_health_promotion() {
  local label="$1"
  local tool="$DEST/scripts/fleet/fleet-health.py"
  local lib="$DEST/scripts/lib/pid-identity.sh"
  local phome="$TMP/prom-home"
  local sid="01a08ca6-3539-71ed-a0d7-7cee52feee03"   # lane B1 (the LANES hardcode)
  local store="$phome/.cmuxterm/pi-hook-sessions.json"
  local zpid_file="$TMP/zombie.pid" zparent="" zpid="" zstat="" out rc=0

  [ -f "$tool" ] || { fail "$label: farmed fleet-health.py missing — the promotion is unpinnable"; return; }
  [ -f "$lib" ]  || { fail "$label: farmed lib/pid-identity.sh missing — the promotion cannot load the rule"; return; }
  # fleet-health.py writes its CPU-delta cache to ~/.pi/agent/state/fleet-health-prev.json
  # and RAISES FileNotFoundError when that directory is absent (it does not create it).
  # A fresh HOME has no state/, so create the three directories the tool reads/writes.
  mkdir -p "$phome/.cmuxterm" "$phome/.pi/agent/state" "$phome/.pi/agent/sessions"
  rm -f "$zpid_file"

  # A ZOMBIE fixture: a child that exited and was never reaped, held by a live
  # parent for the duration of the checks. `os.kill(zpid, 0)` succeeds on it.
  python3 -c 'import os,sys,time
p = os.fork()
if p == 0:
    os._exit(0)
open(sys.argv[1], "w").write(str(p))
time.sleep(60)' "$zpid_file" &
  zparent=$!
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    [ -s "$zpid_file" ] && { zpid="$(cat "$zpid_file")"; break; }
    sleep 0.2
  done
  # Pin the fixture's IDENTITY, not just its pid: a zombie that gets reaped before the
  # assertion degrades to plain `absent`, and the leg below would then pass for the wrong
  # reason (`PID DEAD` from absence, not from the zombie rule).
  [ -n "$zpid" ] && zstat="$(ps -o stat= -p "$zpid" 2>/dev/null | tr -d ' ')"

  # write_prom_store <pid> [startSeconds|__absent__] — one lane record. A start of
  # 1000000000 is deliberately far from any real start: it is only reached AFTER a
  # presence check, so an absent pid is still absent and a live pid is off-fence.
  write_prom_store() {
    local pid="$1" start="${2:-1000000000}"
    if [ "$start" = "__absent__" ]; then
      printf '{"sessions":{"%s":{"sessionId":"%s","pid":%s,"agentLifecycle":"running"}}}' \
        "$sid" "$sid" "$pid" > "$store"
    else
      printf '{"sessions":{"%s":{"sessionId":"%s","pid":%s,"pidStartSeconds":%s,"agentLifecycle":"running"}}}' \
        "$sid" "$sid" "$pid" "$start" > "$store"
    fi
  }
  # run_promotion [NAME=value ...] — HERMETIC by construction. PI_PID_IDENTITY_LIB,
  # PS_BIN and DATE_BIN are UNSET so the tool must resolve the FARMED library by
  # RELATIVE position (scripts/fleet/ <-> scripts/lib/): liveness.lib_path() prefers the
  # env var, so an exported value (the lane-liveness plist pins it) would silently
  # replace the farmed library and make the whole layout pin vacuous. Extra NAME=value
  # arguments are applied on top — leg (d) uses that for its explicit override.
  run_promotion() {
    # ⛔ STRIP THE suite's `launchctl` POISON FROM PATH FOR THIS LEG. The poison shim exists to prove
    # `setup.sh` never calls the real `launchctl`; running a DIFFERENT tool under it makes
    # `shutil.which("launchctl")` succeed on a Linux box, where fleet-health.py's "no launchd" guard
    # would otherwise hold, and its (correct) abstention alarm then makes the tool exit 1 — an exit
    # code this leg does not pin. Restoring a PATH without the shim lets that guard apply, so the
    # reaper channel stays out of a lane-identity assertion.
    local clean=""
    local d
    local IFS=:
    for d in $PATH; do
      case "$d" in "$TMP/bin") continue ;; esac
      clean="${clean:+$clean:}$d"
    done
    unset IFS
    env -u PI_PID_IDENTITY_LIB -u PS_BIN -u DATE_BIN PATH="$clean" HOME="$phome" "$@" python3 "$tool" 2>&1
  }

  # (a) absent pid → the dead witness still fires.
  write_prom_store 999999
  # Captured, not aborting: this leg asserts on the tool's OUTPUT (a PID DEAD row), and under
  # `set -e` a non-zero tool status would kill the suite with the explanation discarded — the trap
  # this file already documents for a sibling call site.
  out="$(run_promotion)" || true
  if grep -q "PID DEAD" <<<"$out"; then
    echo "ok: $label absent pid reads PID DEAD through the farmed library"
  else
    fail "$label: absent pid did NOT read PID DEAD — the promotion disabled the witness: $(grep -E '^B1 ' <<<"$out")"
  fi

  # (b) pid REUSE: a live pid whose recorded start is off-fence → abstain.
  write_prom_store "$$"
  out="$(run_promotion)" || true
  if grep -q "PID DEAD" <<<"$out"; then
    fail "$label: a LIVE pid with an off-fence start read PID DEAD (fence bypass)"
  elif grep -q "PID ? (off-fence)" <<<"$out"; then
    echo "ok: $label live-but-off-fence pid ABSTAINS as PID ? (off-fence), never PID DEAD"
  else
    fail "$label: off-fence pid neither abstained nor read dead: $(grep -E '^B1 ' <<<"$out")"
  fi

  # (c) zombie → PID DEAD. The pre-fix bare existence check could not, and the probe
  # detail must be the ZOMBIE rule, not plain absence.
  if [[ "$zstat" == Z* ]]; then
    write_prom_store "$zpid"
    out="$(run_promotion)" || true
    if grep -q "PID DEAD" <<<"$out"; then
      echo "ok: $label zombie pid ($zpid, stat=$zstat) reads PID DEAD (no bare-existence read is possible)"
    else
      fail "$label: zombie pid read neither PID DEAD nor an abstention: $(grep -E '^B1 ' <<<"$out")"
    fi
  else
    fail "$label: the zombie fixture is not a zombie (stat='${zstat:-none}') — the A4 pin did not run"
  fi
  [ -n "$zparent" ] && kill "$zparent" 2>/dev/null || true

  # (d) NEGATIVE control — the canonical library absent.
  write_prom_store 999999
  # ⛔ CAPTURED, NOT ABORTING. This leg asserts on the tool's OUTPUT; under `set -e` a non-zero tool
  # status kills the suite with the diagnostic discarded (the trap this file documents for its
  # siblings). fleet-health legitimately exits 1 on a box with a reaper schedule and no pass record —
  # an unrelated channel this leg does not pin.
  out="$(run_promotion "PI_PID_IDENTITY_LIB=/nonexistent/pid-identity.sh")" || true
  if grep -q "PID DEAD" <<<"$out"; then
    fail "$label: NEGATIVE CONTROL FAILED — with the canonical library absent fleet-health.py still printed PID DEAD (bare-existence fallback)"
  elif grep -q "PID ? (unreadable)" <<<"$out"; then
    echo "ok: $label NEGATIVE CONTROL — library absent ⇒ PID ? (unreadable), never PID DEAD"
  else
    fail "$label: NEGATIVE CONTROL inconclusive — library absent yielded neither PID DEAD nor an abstention: $(grep -E '^B1 ' <<<"$out")"
  fi

  # (e) the `ps` READ fails (live pid, valid start) → abstain, never PID DEAD.
  # `PS_BIN` is the library's own documented injection point for exactly this shape.
  write_prom_store "$$"
  out="$(run_promotion PS_BIN=/nonexistent/ps)" || true
  if grep -q "PID DEAD" <<<"$out"; then
    fail "$label: a failed ps read rendered PID DEAD (a read that did not happen is not a death witness)"
  elif grep -q "PID ? (unreadable)" <<<"$out"; then
    echo "ok: $label broken ps read ABSTAINS as PID ? (unreadable), never PID DEAD"
  else
    fail "$label: broken ps read neither abstained nor read dead: $(grep -E '^B1 ' <<<"$out")"
  fi

  # (f)+(g) an UNUSABLE recorded start (absent / negative) with a LIVE pid → abstain.
  write_prom_store "$$" __absent__
  out="$(run_promotion)" || true
  if grep -q "PID DEAD" <<<"$out"; then
    fail "$label: a record with NO pidStartSeconds read PID DEAD (an unfenceable start must abstain)"
  elif grep -q "PID ? (unreadable)" <<<"$out"; then
    echo "ok: $label missing pidStartSeconds ABSTAINS as PID ? (unreadable), never PID DEAD"
  else
    fail "$label: missing pidStartSeconds neither abstained nor read dead: $(grep -E '^B1 ' <<<"$out")"
  fi
  write_prom_store "$$" -1
  out="$(run_promotion)" || true
  if grep -q "PID DEAD" <<<"$out"; then
    fail "$label: pidStartSeconds=-1 read PID DEAD (an unusable start must abstain)"
  elif grep -q "PID ? (unreadable)" <<<"$out"; then
    echo "ok: $label pidStartSeconds=-1 ABSTAINS as PID ? (unreadable), never PID DEAD"
  else
    fail "$label: pidStartSeconds=-1 neither abstained nor read dead: $(grep -E '^B1 ' <<<"$out")"
  fi

  # (h) an ABSTENTION must not SUPPRESS the suspect ladder: off-fence + a STALE
  # transcript is still a suspect, never a clean report. The stale transcript is reused by
  # leg (i), which needs a lane to remain suspect while the STORE is unusable.
  local tfile="$phome/.pi/agent/sessions/--stale--/x_$sid.jsonl"
  mkdir -p "$(dirname "$tfile")"
  python3 -c 'import os,sys,time
open(sys.argv[1], "a").close()
os.utime(sys.argv[1], (time.time() - 1200, time.time() - 1200))' "$tfile"
  write_prom_store "$$"
  # ⛔ MAKE THE CPU-DELTA BRANCH DETERMINISTIC (review cycle 14, finding 1). The strict anchor below
  # requires the lane to be filed as a SUSPECT, and the ladder files one only when it prints a `**`
  # verdict. It prints the `(identity unmatched — not attributable)` form instead whenever the
  # recorded pid CONSUMED CPU — so whether this leg passed depended on whether a whole-second
  # `ps -o cputime=` tick landed between run (g) and this one. That is not a fixture, it is a race.
  # Seeding the previous snapshot with an IMPOSSIBLY LARGE cpu seconds makes the delta negative, so
  # the ladder deterministically prints `** SUSPECT: quiet Ns AND no CPU consumed **` and the leg
  # asserts its stated property rather than whichever branch the host happened to take.
  # (review cycle 14 also found the previous relaxation WRONG: accepting the
  # `quiet … identity unmatched — not attributable` row made this leg pass on a body whose summary
  # read `✅ no suspects` over a 20-minute-stale lane — the exact state its own header says must fail.
  # The relaxation is gone; only the suspect bullet is accepted again.)
  mkdir -p "$phome/.pi/agent/state"
  python3 -c 'import json,sys,time
json.dump({sys.argv[2]: {"cpu": 1e9, "at": time.time()}}, open(sys.argv[1], "w"))' \
    "$phome/.pi/agent/state/fleet-health-prev.json" "$$"
  out="$(run_promotion)" || true
  if grep -q "PID DEAD" <<<"$out"; then
    fail "$label: off-fence + stale transcript read PID DEAD"
  # ⛔ THE LANE'S OWN BULLET, NOT THE `suspect(s)` TOKEN (measured 2026-11-03). `fleet-health.py`'s
  # census now files `- census: LANE CENSUS MISMATCH ...` in the same list, so on any box with a
  # running `pi` process the generic token is satisfied by the CENSUS ALONE — even when this
  # lane's suspect was dropped, which is exactly the regression this leg exists to catch. Keyed on
  # the lane bullet so only the lane's own suspect can satisfy it. The delta is seeded above, so the
  # bullet is deterministic and no relaxation is needed.
  elif grep -q "PID ? (off-fence)" <<<"$out" && grep -qE '^[[:space:]]+- B1:' <<<"$out"; then
    echo "ok: $label an abstaining lane with a stale transcript stays a SUSPECT (the abstention does not suppress the ladder)"
  else
    fail "$label: abstention SUPPRESSED the suspect ladder — a stale lane read as clean: $(grep -E '^B1 |no suspects' <<<"$out")"
  fi

  # (i) the DATA SOURCE abstains: an unreadable store and a shape-drifted store must each
  # report the scan INCOMPLETE with exit 1 — never `no suspects` — AND must still list a
  # suspect the ladder found (a failed read may not suppress it either). The exit code is
  # captured with `|| rc=$?` because `out="$(cmd)"; rc=$?` aborts the suite under `set -e`.
  printf '{"sessions":{' > "$store"
  rc=0; out="$(run_promotion)" || rc=$?
  # Same reasoning as (h): pin the LANE's bullet. (Here the census is silent because the store
  # read failed, but the token must not be satisfiable by any other channel that happens to file
  # a suspect — this assertion is about the stale LANE, and must stay about it.)
  if [ "$rc" -eq 1 ] && grep -q "INCOMPLETE" <<<"$out" && grep -qE '^[[:space:]]+- B1:' <<<"$out"; then
    echo "ok: $label unreadable hook store ⇒ INCOMPLETE (exit 1) and the stale lane is still a SUSPECT"
  else
    fail "$label: unreadable hook store did not abstain (rc=$rc): $(grep -E '^B1 |no suspects|INCOMPLETE' <<<"$out")"
  fi
  printf '{"sessions":{"drift":{"pid":%s}}}' "$$" > "$store"
  rc=0; out="$(run_promotion)" || rc=$?
  if [ "$rc" -eq 1 ] && grep -q "INCOMPLETE" <<<"$out"; then
    echo "ok: $label shape-drifted hook store ⇒ INCOMPLETE (exit 1), never 'no suspects'"
  else
    fail "$label: shape-drifted hook store did not abstain (rc=$rc): $(grep -E '^B1 |no suspects|INCOMPLETE' <<<"$out")"
  fi
  write_prom_store 999999
  rm -f "$tfile"
}

mkdir "$TMP/setup-bin"
FIXTURE_PYTHON="$(command -v python3)"
export FIXTURE_PYTHON
cat > "$TMP/setup-bin/python3" <<'EOF'
#!/bin/bash
case " $* " in
  *"codex_owner_question_hook.py prompt "*|*"codex_owner_question_hook.py stop "*)
    touch "$HOME/unexpected-provider"
    exit 1 ;;
esac
if [[ "${FIXTURE_CHECK_UNAVAILABLE:-}" = 1 && "$*" == *codex_owner_question_hook* && "$*" == *"$CODEX_HOME"* ]]; then
  echo PRIVATE_FIXTURE >&2
  exit 7
fi
exec "$FIXTURE_PYTHON" "$@"
EOF
chmod +x "$TMP/setup-bin/python3"

run_setup() {
  echo "---- setup.sh run (HOME=$HOME_DIR) ----" >> "$RUNS_LOG"
  local rc=0
  PATH="$TMP/setup-bin:$PATH" bash "$CLONE/pi-bootstrap/setup.sh" >"$TMP/setup.out" 2>"$TMP/setup.err" || rc=$?
  cat "$TMP/setup.out" "$TMP/setup.err" >> "$RUNS_LOG"
  [ "$rc" = 0 ] || { tail -15 "$TMP/setup.err" >&2; return "$rc"; }
  if [ "$#" -gt 0 ]; then
    local line
    ! grep -qF 'Codex owner-question hooks' "$TMP/setup.out" || fail "Codex advisory on stdout"
    line="$(grep -F 'Codex owner-question hooks' "$TMP/setup.err" || true)"
    [ "$line" = "$1" ] || fail "Codex owner-question hooks advisory mismatch for $1"
    ! grep -qE 'PRIVATE_FIXTURE|sha256:aaaa' "$RUNS_LOG" || fail "Codex config leaked"
    [ ! -e "$HOME/unexpected-provider" ] || fail "Codex provider or hook executed"
  fi
}

seed_codex_hooks() {
  local script="$DEST/scripts/fleet/codex_owner_question_hook.py"
  cat > "$TMP/hooks.expected" <<EOF
{"hooks":{
  "UserPromptSubmit":[{"hooks":[{"type":"command","command":"$script prompt","timeout":5}]}],
  "Stop":[{"hooks":[{"type":"command","command":"touch '$HOME/unexpected-provider' # PRIVATE_FIXTURE"},
                    {"type":"command","command":"$script stop","timeout":$1}]}]
}}
EOF
  local enabled=false
  [ "$1" != 10 ] || enabled=true
  cat > "$TMP/config.expected" <<EOF
[hooks.state."$CODEX_HOME/hooks.json:stop:0:1"]
enabled = $enabled
trusted_hash = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
EOF
  if [ "$enabled" = true ]; then
    cat >> "$TMP/config.expected" <<EOF
[hooks.state."$CODEX_HOME/hooks.json:user_prompt_submit:0:0"]
enabled = true
trusted_hash = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
EOF
  fi
  cp "$TMP/hooks.expected" "$CODEX_HOME/hooks.json"
  cp "$TMP/config.expected" "$CODEX_HOME/config.toml"
  touch -t 200001010000 "$CODEX_HOME/hooks.json" "$CODEX_HOME/config.toml"
  codex_metadata > "$TMP/codex.metadata"
}

codex_metadata() {
  python3 -IBS -c 'import os, sys
for path in sys.argv[1:]:
    s = os.lstat(path)
    print(s.st_ino, s.st_mode, s.st_mtime_ns)' "$CODEX_HOME/hooks.json" "$CODEX_HOME/config.toml"
}

check_codex_preserved() {
  codex_metadata | cmp -s "$TMP/codex.metadata" - || fail "Codex files rewritten or permissions changed"
  cmp -s "$TMP/hooks.expected" "$CODEX_HOME/hooks.json" || fail "Codex hooks changed"
  cmp -s "$TMP/config.expected" "$CODEX_HOME/config.toml" || fail "Codex trust changed"
}

# #1277 — a setup run that is EXPECTED to be refused by the tools/ guard. The
# log header deliberately does NOT match '^---- setup.sh run', so it stays out
# of the #446 setup-run count (a guard-refused run never reaches
# install-launchd and so never prints the temp-HOME refusal). Prints the exit
# code on stdout for the caller to assert on.
run_setup_expect_guard_fail() {
  echo "---- guard probe: setup.sh with a stray \$DEST/tools/ entry (HOME=$HOME_DIR) ----" >> "$RUNS_LOG"
  local rc=0
  bash "$CLONE/pi-bootstrap/setup.sh" >> "$RUNS_LOG" 2>&1 || rc=$?
  echo "$rc"
}

# --- run 1: fresh install -------------------------------------------------
# ── #2841 — the farm must never hold a test file pi would EXECUTE ────────────────
# Seeded BEFORE the first run because setup.sh's farm is copy-only: what a PREVIOUS
# run (or any other writer) left behind stays there until the sweep removes it — and
# pi EXECUTES every top-level `.ts`/`.js` in the farm
# (`collectAutoExtensionEntries`), so a stale one runs its suite at every session
# start. The seed covers setup.sh's whole set, not just `*.test.ts`: the pre-#2841
# guard matched that name alone, while `.spec.ts`, `.test.js` and `.spec.js` are
# loaded by the same loader.
#  • leak-nest/inner.test.ts is NESTED: inert to the loader (a subdirectory is
#    resolved through package.json/index), but still farm junk — the sweep removes it.
#  • local-testkit.ts is the OVER-DELETE CONTROL: a name that CONTAINS "test" and is
#    not a test file must SURVIVE. A sweep keyed on `*test*` would pass every removal
#    assertion below while deleting real local extras from the farm.
#  • leak-nest/node_modules/dep/parse.test.js is the WALK's over-delete control: a
#    THIRD-PARTY test inside an installed dependency. `npm install` put it there and
#    never re-extracts it, and the loader skips `node_modules` (so does check 6's
#    nested arm), so the sweep must PRUNE it rather than delete it. Measured
#    2026-10-28: 169 of this farm's 232 name-matching files sat under `/node_modules/`.
mkdir -p "$DEST/extensions/leak-nest" "$DEST/extensions/leak-nest/node_modules/dep"
for leak in stale.test.ts stale.spec.ts stale.test.js stale.spec.js leak-nest/inner.test.ts; do
  : > "$DEST/extensions/$leak"
done
: > "$DEST/extensions/local-testkit.ts"
: > "$DEST/extensions/leak-nest/node_modules/dep/parse.test.js"

# Same defect through the COPY-LOOP half (not just the sweep): a farm-source entry
# named `*.spec.ts` must never be copied into $DEST. `pi-config/extensions` ships no
# spec file today, so this is the only way to exercise that arm — a temporary REAL
# file there (the #93 marker below uses the same trick) removed by the trap.
SPEC_FIXTURE="$ROOT/pi-bootstrap/pi-config/extensions/zz-setup-test-2841.spec.ts"
: > "$SPEC_FIXTURE"

echo "== run 1: fresh install"
run_setup ""
[ ! -e "$CODEX_HOME" ] || fail "inactive Codex home created"
! grep -qF 'Codex owner-question hooks' "$RUNS_LOG" || fail "inactive Codex advisory"

[ -f "$DEST/agents/verifier.md" ] \
  || fail "agents not materialized (verifier.md missing)"
[ -f "$DEST/behavior-control/config.json" ] \
  || fail "behavior-control not materialized (config.json missing)"
if [ -d "$DEST/skills" ] && [ ! -L "$DEST/skills" ]; then
  echo "ok: skills is a real folder"
else
  fail "skills should be a real folder after fresh install"
fi
[ -f "$DEST/extensions/subagent/index.ts" ] \
  || fail "subagent extension not materialized at top level"
[ -f "$DEST/extensions/audit-logger.ts" ] \
  || fail "single-file extension not copied (audit-logger.ts missing)"
check_no_nesting "$DEST" "dest"
check_no_nesting "$ROOT/extensions" "repo-extensions"

# #2841 — neither half of the guard left a test file in the farm, and neither removed
# a non-test file (the over-delete control). Asserted on the REAL setup.sh run above,
# not on the pattern's text.
for leak in stale.test.ts stale.spec.ts stale.test.js stale.spec.js leak-nest/inner.test.ts \
            zz-setup-test-2841.spec.ts; do
  if [ -e "$DEST/extensions/$leak" ]; then
    fail "#2841: $leak survived setup.sh — pi EXECUTES a top-level .ts/.js in the farm as an extension, so a test file there runs its suite at every session start"
  else
    echo "ok: #2841 setup.sh left no $leak in the farm"
  fi
done
if [ -f "$DEST/extensions/local-testkit.ts" ]; then
  echo "ok: #2841 the over-delete control (local-testkit.ts) SURVIVED — the sweep keys on test-file names, not on 'test'"
else
  fail "#2841: local-testkit.ts was deleted from the farm — the sweep over-deletes (a name containing 'test' is not a test file)"
fi
# The WALK's over-delete control: a third-party test inside an installed dependency.
# `node_modules` is not the farm's to sweep — the loader skips it, check 6's nested arm
# skips it, and npm never re-extracts an already-installed package, so a delete here is
# permanent damage to the tree (#2841 review).
if [ -f "$DEST/extensions/leak-nest/node_modules/dep/parse.test.js" ]; then
  echo "ok: #2841 node_modules is PRUNED — a dependency's own parse.test.js SURVIVED the sweep"
else
  fail "#2841: the sweep deleted a test file out of a farm dependency's node_modules — npm will not re-extract it, and the loader never executes it"
fi
if [ -L "$DEST/extensions/mcp-client" ]; then
  echo "ok: farm link mcp-client kept"
else
  fail "farm link mcp-client was replaced by a materialized copy"
fi
if [ -L "$DEST/extensions/shared" ]; then
  echo "ok: farm link shared kept"
else
  fail "farm link shared was replaced by a materialized copy"
fi
[ "$(readlink "$DEST/extensions/mcp-client")" = "$CLONE/extensions/mcp-client" ] \
  || fail "mcp-client link target changed (now: $(readlink "$DEST/extensions/mcp-client" 2>/dev/null))"
[ "$(readlink "$DEST/extensions/shared")" = "$ROOT/extensions/shared" ] \
  || fail "shared link target changed (now: $(readlink "$DEST/extensions/shared" 2>/dev/null))"
grep -q "farm symlinks kept" "$RUNS_LOG" \
  || fail "run 1 did not report kept farm links"
check_content_matches "$DEST/extensions" "run1" mcp-client shared
check_fix_markers "$DEST/extensions" "run1"
check_record_review_farmed "run1"
check_ci_runner_gate_farmed "run1"
check_fleet_srcs_farmed "run1"
check_red_triage_farmed "run1"
check_producer_farm_declared "run1" "$LANE_PRODUCERS_DERIVED"
# ⛔ THE THREE INVOCATIONS ABOVE ARE THE GATE. Every probe in this block calls these functions directly
# (inside `producer_probe*`, i.e. a command substitution, which cannot set a variable in this shell), so
# the probes prove the FUNCTIONS but never that the suite still CALLS them: before this assertion, all
# three lines could be deleted and the run still printed 196 `ok:` with 0 FAIL while the whole
# disposition gate — the thing #1899 exists for — silently stopped running. The sentinels below can
# only be set by a real invocation, and `SUMMARY`/`DECLARED-*` lines vanishing in a `tee`d transcript is
# not a signal anything reads.
[ "${_FLOOR_RAN:-0}" = 1 ] \
  || fail "run1: the root-set floor NEVER RAN on the real tree — its invocation is missing or was skipped, so an unread farm array would go unnoticed (#1899)"
[ "${_DEST_KIND_RAN:-0}" = 1 ] \
  || fail "run1: the dest-kind floor NEVER RAN on the real tree — its invocation is missing or was skipped, so a FARM_ARRAYS member with no farm_dest_kind arm would be credited with nothing and skipped silently (#1899)"
[ "${_PIN_RAN:-0}" = 1 ] \
  || fail "run1: the population pin NEVER RAN on the real tree — its invocation is missing or was skipped, so a silently SHRUNK population would read as clean (#1899)"
[ "${_DISPO_RAN:-0}" = 1 ] \
  || fail "run1: the DISPOSITION gate NEVER RAN on the real tree — its invocation is missing or was skipped, which is the #1899 defect itself (a green run over an unjudged population)"
check_orphan_reaper_farmed "run1"
check_identity_lib_farmed "run1"
check_fleet_tools_farmed "run1"
# #3259 non-vacuity probe for the generalized byte-diff arm: mutate a newly-farmed tool in the
# deployed tree and require check_fleet_tools_farmed to FAIL naming it; restore the copy immediately.
if [ -f "$DEST/scripts/fleet/fleet_snapshot.py" ]; then
  printf '\n# fleet-diff probe\n' >> "$DEST/scripts/fleet/fleet_snapshot.py"
  probe_out="$(producer_probe_msg check_fleet_tools_farmed "fleet-diff-probe")"
  cp -p "$ROOT/tools/fleet/fleet_snapshot.py" "$DEST/scripts/fleet/fleet_snapshot.py"
  if grep -q 'fleet_snapshot.py differs from (or is missing vs) tools/fleet/fleet_snapshot.py' <<<"$probe_out"; then
    echo "ok: a DRIFTED farmed fleet tool reddens check_fleet_tools_farmed BY NAME (#3259)"
  else
    fail "a drifted fleet_snapshot.py did NOT redden the generalized byte-diff arm (output: $probe_out)"
  fi
else
  fail "fleet_snapshot.py was not farmed — the generalized byte-diff probe has nothing to mutate (#3259)"
fi
check_fleet_health_promotion "run1"
# ⛔ DERIVED FROM `merge_gate_srcs`, for the same reason as the lib-farm pin below (#1897):
# this assertion used to pin the literal `1 copied (record-review.sh, #562)`, so farming a
# legitimate SECOND merge-gate script (review-pr.sh, #2287) turned a correct farm into a CI
# red — caught by the seam's own fresh-context review of PR #2288, not by CI. Read the count
# and names FROM the array, so a red here means what it exists to mean: a sibling that landed
# undeclared, or a summary that lies about what it farmed.
merge_decl="$(farm_array_entries merge_gate_srcs | tr '\n' ' ')"
merge_n="$(printf '%s\n' "$merge_decl" | wc -w | tr -d ' ')"
if [ -z "${merge_n:-}" ] || [ "$merge_n" -eq 0 ]; then
  fail "run 1: could not read the merge_gate_srcs array from setup.sh — the merge-gate farm assertion cannot be derived (#562)"
else
  # ⛔ `|| true`: this file runs `set -euo pipefail`, so an UNGUARDED `grep -m1` in a command
  # substitution ABORTS THE SUITE when the line is absent — which is exactly the case the assertion
  # exists for: the `*)` branch never prints its diagnostic, and every assertion after this block
  # (the lib farm, identity-lib, fleet-tools, runs 1b/2) is silently skipped. Red for the wrong
  # reason, with the evidence gone. The `lib_line` block below carried the same latent shape.
  merge_line="$(grep -m1 'scripts merge-gate farm: [0-9][0-9]* copied' "$RUNS_LOG" || true)"
  case "$merge_line" in
    *"scripts merge-gate farm: $merge_n copied"*) ;;
    *) fail "run 1 did not report the merge-gate scripts farm copies (expected $merge_n copied, #562/#984): ${merge_line:-<no merge-gate-farm line at all>}" ;;
  esac
  for merge_base in $merge_decl; do
    case "$merge_line" in
      *"$merge_base"*) ;;
      *) fail "run 1: the merge-gate farm summary does not NAME the declared script '$merge_base' — a summary that omits a script it farmed misreports the farm (#1897/#562)" ;;
    esac
  done
fi
# ⛔ DERIVED FROM `lib_srcs`, NOT HARD-CODED (#1897). This used to pin the literal string `2 copied
# (pid-identity.sh + diff-normalize.py)` — so adding a legitimate THIRD lib (beat-pair.sh, the
# recap/beat rule both readers share) turned a correct farm into a CI red. Read the expected count and
# names FROM the array, so the assertion fails for the reason it exists (a sibling that landed
# undeclared, or a summary that lies about what was farmed) instead of on every addition.
lib_decl="$(farm_array_entries lib_srcs | tr '\n' ' ')"
lib_n="$(printf '%s\n' "$lib_decl" | wc -w | tr -d ' ')"
if [ -z "${lib_n:-}" ] || [ "$lib_n" -eq 0 ]; then
  fail "run 1: could not read the lib_srcs array from setup.sh — the lib-farm assertion cannot be derived"
else
  lib_line="$(grep -m1 'scripts lib farm: [0-9][0-9]* copied' "$RUNS_LOG" || true)"
  case "$lib_line" in
    *"scripts lib farm: $lib_n copied"*) ;;
    *) fail "run 1 did not report the shared-library farm copies (expected $lib_n copied, #1178/#1362): ${lib_line:-<no lib-farm line at all>}" ;;
  esac
  for lib_base in $lib_decl; do
    case "$lib_line" in
      *"$lib_base"*) ;;
      *) fail "run 1: the lib-farm summary does not NAME the declared lib '$lib_base' — a summary that omits a lib it farmed misreports the farm (#1897)" ;;
    esac
  done
fi
# SAME DERIVATION for the fleet-tools farm (#1777 adds claim_lanes.py to it): the count comes from the
# ARRAY, so a declared sixth tool cannot turn a correct farm into a red, and a summary that lies about
# how many it copied is still caught.
tools_decl="$(farm_array_entries fleet_tools | tr '\n' ' ')"
tools_n="$(printf '%s\n' "$tools_decl" | wc -w | tr -d ' ')"
if [ -z "${tools_n:-}" ] || [ "$tools_n" -eq 0 ]; then
  fail "run 1: could not read the fleet_tools array from setup.sh — the fleet-tools farm assertion cannot be derived"
else
  tools_line="$(grep -m1 'scripts/fleet farm: [0-9][0-9]* copied' "$RUNS_LOG")"
  case "$tools_line" in
    *"scripts/fleet farm: $tools_n copied"*) ;;
    *) fail "run 1 did not report the fleet-tools farm copy (expected $tools_n copied, #1178/#1777): ${tools_line:-<no fleet-tools farm line at all>}" ;;
  esac
  for tool_base in $tools_decl; do
    # The summary spells the tools with HYPHENS (`lane-liveness`), the array with underscores.
    tool_norm="$(printf '%s' "${tool_base%.py}" | tr '_' '-')"
    case "$tools_line" in
      *"$tool_norm"*) ;;
      *) fail "run 1: the fleet-tools summary does not NAME the declared tool '$tool_base' — a summary that omits a tool it farmed misreports the farm (#1777)" ;;
    esac
  done
fi
check_tools_dir_clean "run1-final"

# --- run 1b: #1277 legacy migration + durable regression guard -----------------
# The defect: the farm used to write $DEST/tools/fleet/, which is pi's RETIRED
# custom-tools namespace. pi's startup scan rejects ANY non-fd/rg entry there and
# then waits for a keypress with no timeout, so a farmed host cannot boot an
# interactive pi at all — and the farm re-created the directory within minutes,
# so a machine-local workaround was not durable. Both halves are pinned here:
# the migration that REMOVES a pre-existing legacy farm, and the guard that makes
# the farm FAIL LOUD rather than recreate one.
echo "== run 1b: legacy tools/fleet migration + tools/ regression guard (#1277)"
mkdir -p "$DEST/tools/fleet"
for f in lane_liveness.py liveness.py claim_lanes.py fleet-health.py map-sessions.py; do
  echo "# legacy farm replica (the pi boot-blocker)" > "$DEST/tools/fleet/$f"
done
if [ -f "$DEST/tools/fleet/lane_liveness.py" ]; then
  echo "ok: legacy tools/fleet/ fixture staged"
else
  fail "legacy tools/fleet/ fixture was not staged — the migration cannot be tested"
fi
mkdir -p "$CODEX_HOME"
run_setup "Codex owner-question hooks: UserPromptSubmit=missing Stop=missing. Execution unobserved. Inspect /hooks."
[ ! -e "$CODEX_HOME/hooks.json" ] && [ ! -e "$CODEX_HOME/config.toml" ] || fail "Codex files created"
check_legacy_tools_farm_removed "run1b"
check_tools_dir_clean "run1b"
if [ -d "$DEST/tools" ]; then
  fail "legacy run left $DEST/tools/ behind (it was empty after fleet/ was removed)"
else
  echo "ok: empty \$DEST/tools/ removed once the legacy farm was migrated out (#1277)"
fi
check_fleet_tools_farmed "run1b"
check_ci_runner_gate_farmed "run1b"

# The guard must FAIL, not warn, when a non-fd/rg entry reappears — the exact
# re-introduction path the farm itself took. fd/rg stay permitted (pi extracts
# those binaries there), so the stray is a differently-named file.
mkdir -p "$DEST/tools"
echo "# a re-introduced non-pi tool" > "$DEST/tools/custom-fleet-tool.py"
guard_rc="$(run_setup_expect_guard_fail)"
if [ "$guard_rc" -ne 0 ]; then
  echo "ok: setup.sh exits $guard_rc on a non-fd/rg entry in \$DEST/tools/ (#1277 guard)"
else
  fail "setup.sh exited 0 with a stray entry in \$DEST/tools/ — the guard does not fail on re-introduction"
fi
if grep -q "non-fd/rg entries" "$RUNS_LOG"; then
  echo "ok: the guard names the non-fd/rg entry and refuses (#1277)"
else
  fail "the guard did not name the non-fd/rg entry in its output"
fi
if grep -q "custom-fleet-tool.py" "$RUNS_LOG"; then
  echo "ok: the guard names the offending entry"
else
  fail "the guard did not name the offending entry (custom-fleet-tool.py)"
fi
# fd/rg alone must NOT trip the guard, and must survive the migration.
rm -f "$DEST/tools/custom-fleet-tool.py"
for b in fd rg; do echo '#!/bin/sh' > "$DEST/tools/$b"; done
seed_codex_hooks 17
run_setup "Codex owner-question hooks: UserPromptSubmit=registered,trust-absent Stop=drifted,disabled,trust-unverified. Execution unobserved. Inspect /hooks."
check_codex_preserved
check_tools_dir_clean "run1b-fd-rg"
if [ -f "$DEST/tools/fd" ] && [ -f "$DEST/tools/rg" ]; then
  echo "ok: fd/rg alone keep \$DEST/tools/ intact and the guard silent (pi's own binaries survive)"
else
  fail "fd/rg were removed from \$DEST/tools/ — the migration must touch fleet/ only"
fi
rm -rf "$DEST/tools"

# --- run 2: re-run must refresh the ACTIVE files --------------------------
# (a) a dest mutation must be overwritten by the source (content-merge);
# (b) a NEW source file must propagate to the active dir.
echo "== run 2: re-run refresh"
echo "# machine-local mutation" >> "$DEST/agents/verifier.md"
echo "# stale farm mutation" >> "$DEST/scripts/record-review.sh"   # #562 farm refresh
echo "# stale farm mutation" >> "$DEST/scripts/review-pr.sh"       # #562 farm refresh (the seam, P3 #2288)
if [ -f "$DEST/scripts/ci_runner_gate.sh" ]; then
  echo "# stale farm mutation" >> "$DEST/scripts/ci_runner_gate.sh"  # #1719 farm refresh
fi
if [ -f "$DEST/scripts/lane-guard.py" ]; then
  echo "# stale farm mutation" >> "$DEST/scripts/lane-guard.py"  # #1552 farm refresh (lane layer)
fi
if [ -f "$DEST/scripts/lib/pid-identity.sh" ]; then
  echo "# stale farm mutation" >> "$DEST/scripts/lib/pid-identity.sh"  # #1178 farm refresh
fi
if [ -f "$DEST/scripts/lib/diff-normalize.py" ]; then
  echo "# stale farm mutation" >> "$DEST/scripts/lib/diff-normalize.py"  # #1362 farm refresh
fi
# #3259 — mutate EVERY declared fleet tool (derived from fleet_tools, not a hand list) so the
# re-run refresh is exercised for the whole population, including newly-farmed tools.
while IFS= read -r fleet_base; do
  [ -n "$fleet_base" ] || continue
  if [ -f "$DEST/scripts/fleet/$fleet_base" ]; then
    echo "# stale farm mutation" >> "$DEST/scripts/fleet/$fleet_base"
  else
    fail "run 2 setup: declared fleet tool $fleet_base was not deployed before the refresh mutation"
  fi
done <<< "$(farm_array_entries fleet_tools)"
SRC_MARKER="$ROOT/pi-bootstrap/pi-config/agents/zz-setup-test-marker.md"
echo "# issue-93 test marker" > "$SRC_MARKER"

seed_codex_hooks 10
run_setup "Codex owner-question hooks: UserPromptSubmit=registered,trust-unverified Stop=registered,trust-unverified. Execution unobserved. Inspect /hooks."
check_codex_preserved

if [ -f "$DEST/agents/zz-setup-test-marker.md" ]; then
  echo "ok: new source file propagated to active dir on re-run"
else
  fail "new source file did not propagate to active dir on re-run"
fi
if grep -q "machine-local mutation" "$DEST/agents/verifier.md"; then
  fail "dest mutation survived re-run (active file was not refreshed)"
else
  echo "ok: dest mutation reverted by source on re-run"
fi
check_record_review_farmed "run2"
check_ci_runner_gate_farmed "run2"
if [ ! -f "$DEST/scripts/ci_runner_gate.sh" ]; then
  : # already reported by check_ci_runner_gate_farmed "run2" (a missing file is not "refreshed")
elif grep -q "stale farm mutation" "$DEST/scripts/ci_runner_gate.sh"; then
  fail "stale farm mutation survived re-run (farmed ci_runner_gate.sh was not refreshed)"
else
  echo "ok: farmed ci_runner_gate.sh refreshed on re-run (#1719)"
fi
check_identity_lib_farmed "run2"
check_fleet_tools_farmed "run2"
# #1552 — the refresh half, not just the membership half. run1 pins "the declared list landed";
# run2 re-runs check_fleet_srcs_farmed over ALL 36 declared entries against a mutated destination,
# so every mutated entry must be overwritten by the repo copy. That is the property the farm exists
# for and the one #1552 measured drift against (a stale destination cannot be seen from run1's
# freshly-populated $DEST). The representative-entry sentinel on lane-guard.py below is a SECOND,
# independent assertion that the mutation is really gone.
check_fleet_srcs_farmed "run2"
check_red_triage_farmed "run2"
if [ ! -f "$DEST/scripts/lane-guard.py" ]; then
  : # already reported by check_fleet_srcs_farmed "run2" (a missing file is not "refreshed")
elif grep -q "stale farm mutation" "$DEST/scripts/lane-guard.py"; then
  fail "stale farm mutation survived re-run (farmed lane-guard.py was not refreshed)"
else
  echo "ok: farmed lane-guard.py refreshed on re-run (#1552)"
fi
while IFS= read -r fleet_base; do
  [ -n "$fleet_base" ] || continue
  if [ ! -f "$DEST/scripts/fleet/$fleet_base" ]; then
    continue   # already reported by check_fleet_tools_farmed "run2" (missing is not "refreshed")
  fi
  if grep -q "stale farm mutation" "$DEST/scripts/fleet/$fleet_base" 2>/dev/null; then
    fail "stale farm mutation survived re-run (farmed $fleet_base was not refreshed)"
  else
    echo "ok: farmed $fleet_base refreshed on re-run (#3259)"
  fi
done <<< "$(farm_array_entries fleet_tools)"
check_tools_dir_clean "run2"
if grep -q "stale farm mutation" "$DEST/scripts/record-review.sh"; then
  fail "stale farm mutation survived re-run (farmed record-review.sh was not refreshed)"
else
  echo "ok: farmed record-review.sh refreshed on re-run (#562)"
fi
if grep -q "stale farm mutation" "$DEST/scripts/review-pr.sh"; then
  fail "stale farm mutation survived re-run (farmed review-pr.sh was not refreshed)"
else
  echo "ok: farmed review-pr.sh refreshed on re-run (#562, #2288)"
fi
if [ ! -f "$DEST/scripts/lib/pid-identity.sh" ]; then
  : # already reported by check_identity_lib_farmed "run2" (missing file is not "refreshed")
elif grep -q "stale farm mutation" "$DEST/scripts/lib/pid-identity.sh"; then
  fail "stale farm mutation survived re-run (farmed lib/pid-identity.sh was not refreshed)"
else
  echo "ok: farmed lib/pid-identity.sh refreshed on re-run (#1178)"
fi
if [ ! -f "$DEST/scripts/lib/diff-normalize.py" ]; then
  : # already reported by check_record_review_farmed "run2" (missing file is not "refreshed")
elif grep -q "stale farm mutation" "$DEST/scripts/lib/diff-normalize.py"; then
  fail "stale farm mutation survived re-run (farmed lib/diff-normalize.py was not refreshed)"
else
  echo "ok: farmed lib/diff-normalize.py refreshed on re-run (#1362)"
fi
[ ! -d "$DEST/agents/agents" ] || fail "nesting appeared after re-run"
check_no_nesting "$DEST" "dest-after-rerun"
check_no_nesting "$ROOT/extensions" "repo-extensions-after-rerun"
if [ -L "$DEST/extensions/mcp-client" ] && [ -L "$DEST/extensions/shared" ]; then
  echo "ok: farm links survived re-run"
else
  fail "farm links lost on re-run"
fi

# --- run 3: stale/foreign links are replaced, not followed -----------------
echo "== run 3: stale/foreign symlink replacement"
ln -s "/nonexistent/pi-93-target" "$DEST/extensions/tortoise-capture"   # broken
ln -s "$TMP/foreign-checkout/extensions" "$DEST/extensions/slack-bridge" # foreign

# Simulate an unavailable diagnostic without interfering with the other setup steps.
FIXTURE_CHECK_UNAVAILABLE=1 run_setup "Codex owner-question hooks: check unavailable. Execution unobserved. Inspect /hooks."
check_codex_preserved

if [ -d "$DEST/extensions/tortoise-capture" ] && [ ! -L "$DEST/extensions/tortoise-capture" ]; then
  echo "ok: broken symlink tortoise-capture replaced with a real folder"
else
  fail "broken symlink tortoise-capture was not replaced (still a link or missing)"
fi
if [ -d "$DEST/extensions/slack-bridge" ] && [ ! -L "$DEST/extensions/slack-bridge" ]; then
  echo "ok: foreign symlink slack-bridge replaced with a real folder"
else
  fail "foreign symlink slack-bridge was not replaced"
fi
[ -f "$DEST/extensions/tortoise-capture/index.ts" ] \
  || fail "replaced tortoise-capture is missing content"
check_no_nesting "$DEST" "dest-after-run3"
if [ -L "$DEST/extensions/mcp-client" ] && [ -L "$DEST/extensions/shared" ]; then
  echo "ok: good farm links still kept after run 3"
else
  fail "good farm links lost during stale-link replacement"
fi

# --- run 4: skills farm symlink preservation ---------------------------------
echo "== run 4: skills farm"
# Point the skills farm into this repo via the clone path (no "agent-infra") —
# the realpath comparison must keep it; the old substring grep would miss it.
rm -rf "$DEST/skills"
ln -s "$CLONE/skills" "$DEST/skills"

run_setup

if [ -L "$DEST/skills" ] && [ "$(readlink "$DEST/skills")" = "$CLONE/skills" ]; then
  echo "ok: skills farm symlink kept (clone-path target)"
else
  fail "skills farm symlink was not kept (now: $(readlink "$DEST/skills" 2>/dev/null || echo 'not a link'))"
fi

# Foreign skills symlink → ordinary setup.sh refuses and preserves link; bound --reconcile replaces it (#4672).
rm -rf "$DEST/skills"
ln -s "$TMP/foreign-skills" "$DEST/skills"

foreign_rc="$(run_setup_expect_guard_fail)"
if [ "$foreign_rc" -ne 0 ] && [ -L "$DEST/skills" ] && [ "$(readlink "$DEST/skills")" = "$TMP/foreign-skills" ]; then
  echo "ok: ordinary setup.sh refused (rc=$foreign_rc) and preserved foreign skills symlink"
else
  fail "ordinary setup.sh did not refuse/preserve foreign skills symlink (rc=$foreign_rc)"
fi
reconcile_tok="$(sed -n 's/.*--reconcile \([0-9a-f]\{24\}\).*/\1/p' "$RUNS_LOG" | tail -1)"
if [ -z "$reconcile_tok" ]; then
  fail "foreign skills symlink refusal emitted no bound --reconcile token"
else
  TORTOISE_SKILLS_RECONCILE_TOKEN="$reconcile_tok" run_setup
fi

if [ -d "$DEST/skills" ] && [ ! -L "$DEST/skills" ]; then
  echo "ok: foreign skills symlink replaced with a real folder after explicit --reconcile"
else
  fail "foreign skills symlink was not replaced with a real folder after explicit --reconcile"
fi
[ -d "$DEST/skills" ] && [ -n "$(ls -A "$DEST/skills" | head -1)" ] \
  || fail "replaced skills folder is empty"

# --- run 5: completely fresh extensions install (no pre-existing farm) --------
# The exact issue #95 acceptance: a machine with NO prior state must receive the
# CURRENT extension code, as real materialized copies (not links to a clone).
echo "== run 5: fresh extensions install, zero pre-existing links"
rm -rf "$DEST/extensions"
run_setup

links_found="$(find "$DEST/extensions" -maxdepth 1 -type l 2>/dev/null | wc -l | tr -d ' ')"
if [ "$links_found" -eq 0 ]; then
  echo "ok: fresh install materialized real copies (no symlinks)"
else
  fail "fresh install left $links_found symlink(s) in $DEST/extensions"
fi
check_content_matches "$DEST/extensions" "run5"
check_fix_markers "$DEST/extensions" "run5"
check_no_nesting "$DEST" "dest-after-run5"

# --- run 6: stale materialized copies self-heal on re-run ---------------------
# A previously-bootstrapped machine has real copies (possibly stale). Re-running
# setup.sh must refresh them to CURRENT extensions/ content.
echo "== run 6: stale DEST copies refreshed to current extensions/ content"
echo "# stale mutation" >> "$DEST/extensions/subagent/index.ts"
echo "# stale mutation" >> "$DEST/extensions/builtin-tools/index.ts"
run_setup
check_content_matches "$DEST/extensions" "run6"
check_fix_markers "$DEST/extensions" "run6"

# --- the pi spawn-point gate (#1884) --------------------------------------
# setup.sh installs spawn-gate.sh AS `pi` in $DEST/bin — first on this fleet's PATH — because the
# gate must sit where `pi` is born, not where a caller remembers to source it. Pinned BY ARTIFACT and
# BY BEHAVIOUR (a byte comparison alone would pass on a copy that cannot run): the INSTALLED file is
# driven as `pi`, with MAX_LOAD=0 as the deterministic refusal lever and a fake real pi behind it.
# ⛔ MEM_MIN_AVAIL_MB=1 NEUTRALISES THE MEMORY ARM (#2387), and the exit code is ASSERTED — both
# because of the same defect, measured here: the shim now checks MEMORY BEFORE load, so on a
# memory-tight box the refusal arm "passed" on a MEMORY refusal (it only asserted that the real `pi`
# did not run — no exit code at all) while the positive control FAILED. A green refusal over a red
# control is the false-pass shape this suite exists to remove, so the arm now pins 76 AND the floor
# is pinned out of the way.
# The defect this exists for: a hand-written runner that sourced nothing started lanes on a box at
# load 258 against its own ceiling of 100, with no refusal, no log line and no count.
echo "== the pi spawn-point gate (#1884)"
GATE_SRC="$ROOT/scripts/orchestrator-harness/spawn-gate.sh"
GATE_DST="$DEST/bin/pi"
if [ -f "$GATE_DST" ] && cmp -s "$GATE_SRC" "$GATE_DST"; then
  echo "ok: setup.sh installed the spawn-point gate byte-identical at \$DEST/bin/pi"
else
  fail "setup.sh did not install the spawn-point gate at $GATE_DST (missing or stale) — every \`pi\` a hand-written runner starts would be ungated and silent"
fi
if [ -x "$GATE_DST" ]; then
  echo "ok: the installed gate is executable (PATH skips a non-executable entry, silently)"
else
  fail "$GATE_DST is not executable — PATH would resolve past the gate"
fi
mkdir -p "$TMP/gate-real"
printf '#!/usr/bin/env bash\nprintf RAN > "%s"\n' "$TMP/gate-ran" > "$TMP/gate-real/pi"
chmod +x "$TMP/gate-real/pi"
rm -f "$TMP/gate-ran"
# ⛔ THE REFUSAL IS THE EXPECTED OUTCOME, SO IT MUST NOT TRIP `set -e` (line 23). Written as
# `pi … ; _grc=$?` the shell ABORTED on the gate's own 76 before `_grc` was ever assigned — the suite
# exited 76 with 239 log lines and no recap, so the two real FAILs below were never reported and the
# arm read as a harness crash. Capture the status the way the positive control below already does.
# ⛔ THE INSTRUMENT IS PINNED TO THE TREE UNDER TEST, NOT TO THE BOX (#3531). The gate reaches the
# LOAD arm only through `capacity.sh`, and `spawn-gate.sh` resolves it from `${O:-}`, its own dir,
# `${AGENT_INFRA_PATH}/scripts/orchestrator-harness`, `${HOME}/orchestrator` and
# `${HOME}/.pi/agent/scripts` — in that order. Nothing in this arm used to pin ANY of them, so the
# verdict depended on ambient box state and DISAGREED between a lane and CI on the SAME commit:
#   · measured 2026-11-07 on a lane box (`O=/home/cmux/orchestrator`, `AGENT_INFRA_PATH` set, both
#     with a `capacity.sh`): rc 76, arm GREEN; reproduced the CI red only under
#     `env -u O -u AGENT_INFRA_PATH`;
#   · on CI both are unset and `$HOME` is the temp dir, so no candidate resolves -> the gate answers
#     `nodeploy` (`capacity.sh is not reachable from this spawn gate`) and exits 83 — the two FAILs
#     below, `FAILURES: 2`, byte-identical on `5fb383ac` (pre-fix) and after it.
# ⛔ THE GREEN WAS THE WORSE HALF: on a box with an ambient payload the arm certified the LOAD gate
# using `/home/cmux/orchestrator/capacity.sh`, a file from OUTSIDE the tree under test — so it could
# pass while this repo's own `capacity.sh` was broken. Pin BOTH inputs: `O=` empties the first
# candidate (the gate skips it on `[ -n ]`), and `AGENT_INFRA_PATH="$CLONE"` points the third at the
# repo being installed, which is also the copy that installed this gate. A `$CLONE` whose
# capacity.sh is incomplete then REFUSES loudly under 83 instead of borrowing a working copy.
_grc=0
HOME="$HOME_DIR" O= AGENT_INFRA_PATH="$CLONE" MAX_LOAD=0 MEM_MIN_AVAIL_MB=1 PATH="$DEST/bin:$TMP/gate-real:$PATH" pi -p "gate probe" >/dev/null 2>&1 || _grc=$?
if [ "$_grc" -eq 76 ] && [ ! -e "$TMP/gate-ran" ]; then
  echo "ok: the installed gate REFUSED a spawn at MAX_LOAD=0 with the LOAD code 76 (the real pi never ran)"
elif [ ! -e "$TMP/gate-ran" ]; then
  # ⛔ A REFUSAL FOR ANOTHER CAUSE IS NOT THIS ARM'S SUBJECT (review, P2). Without the code check a
  # memory (the gate's own PI_GATE_MEM_REFUSED) or fork (78) refusal satisfied a LOAD assertion, and the positive control below then
  # failed — the suite reporting its own subject as broken on a box where nothing was wrong with it.
  fail "the installed gate refused at MAX_LOAD=0 for some OTHER cause (rc=$_grc, expected 76) — the load arm cannot be asserted over it"
else
  fail "the installed gate allowed a spawn at MAX_LOAD=0 — 'spawn nothing' is not enforced"
fi
HOME="$HOME_DIR" O= AGENT_INFRA_PATH="$CLONE" MAX_LOAD=999999999 MEM_MIN_AVAIL_MB=1 PATH="$DEST/bin:$TMP/gate-real:$PATH" pi -p "gate probe" >/dev/null 2>&1 || true
if [ -e "$TMP/gate-ran" ]; then
  echo "ok: POSITIVE CONTROL — below the ceiling the installed gate EXECs the real pi"
else
  fail "the installed gate blocked a spawn below the ceiling: every refusal above would be vacuous"
fi
# A re-run must REFRESH a mutated copy: a stale gate is worse than a missing one (the missing one is
# loud; the stale one certifies a ceiling it no longer applies).
rm -f "$TMP/gate-ran"
echo "# drift injected by the test" >> "$GATE_DST"
run_setup
if cmp -s "$GATE_SRC" "$GATE_DST"; then
  echo "ok: a mutated spawn-point gate was REFRESHED by the re-run (the repo copy is the copy that runs)"
else
  fail "a cell-local mutation of the spawn-point gate survived the re-run"
fi

# --- farm installs are ATOMIC (#3991) --------------------------------------
# `$DEST/scripts` is the directory the box EXECUTES, and a lane calls its gates WHILE a farm runs
# (this farm runs at session_start; a re-run also happens mid-merge). So a torn copy is not
# cosmetic: `record-review.sh` truncated at the wrong instant mints an attestation from half a
# file. The pre-#3991 legs did `cp -f "$f" "$dest"` and then `chmod +x "$dest"` — TWO windows on
# the DESTINATION itself (O_TRUNC-then-write, then a file that exists but cannot be executed). The
# property that closes both is that the install never writes THROUGH the existing destination
# inode: it writes a sibling temp, sets the bit THERE, and rename(2)s it into place.
#
# ARM 1 — static: every script farm leg calls `farm_install`, no leg truncates or chmods the
#   destination directly (the two spellings that ARE the defect), and the spawn-point gate at
#   `$DEST/bin/pi` — the name every lane's `pi` resolves to — goes through it as well.
# ARM 2/3 — behavioural, deterministic and RACE-FREE: the REAL helper is extracted from the
#   installer under test and driven. A write-through install SUCCEEDS in a READ-ONLY destination
#   directory (the existing file is writable; the directory bit is irrelevant to it) while a
#   temp+rename install CANNOT (it must create a new name in that directory), so the two are
#   distinguishable without sampling for a race — and the assertion that the previous copy is
#   still byte-identical AND still executable is the "leaving any previous copy in place" contract
#   every leg now relies on. ARM 3 pins the success arm: new bytes land, EXECUTABLE, no temp left.
echo "== farm installs are atomic (#3991)"
SETUP_SH="$ROOT/pi-bootstrap/setup.sh"
atomic_calls="$(grep -c 'farm_install "' "$SETUP_SH" || true)"
# 8 = the seven script farm legs + the $DEST/bin/pi spawn-point gate. `-ge` (never `-eq`) so a leg
# ADDED later does not red this arm for the COUNT alone; a leg REMOVED, or one that stops calling the
# helper, drops the count below 8 and fails here.
# ⛔ WHAT THIS ARM DOES NOT DO: it counts call sites, so it does not pin a NEW leg that is written
# with a different spelling (`cp -f "$src" "$dest"`, `install -m 755 …`, `chmod 755 "$dest"`).
# The three pattern arms below are what bind a literal revert; a ninth leg using other variables is
# caught by review, not by this count — do not read the count as "future legs are covered".
if [ "$atomic_calls" -ge 8 ]; then
  echo "ok: $atomic_calls install site(s) go through farm_install (temp + chmod + rename)"
else
  fail "only $atomic_calls install site(s) call farm_install — #3991 requires all 8 (checkout-hygiene, fleet, mcp-harness, lib, fleet-tools, merge-gate, graph, bin/pi)"
fi
if grep -nE '^[[:space:]]*cp -f "\$f" "\$dest"' "$SETUP_SH" >/dev/null; then
  fail "a farm leg still writes THROUGH the destination ('cp -f \"\$f\" \"\$dest\"') — a concurrent reader can observe a zero-byte or half-written gate (#3991)"
else
  echo "ok: no farm leg truncates the destination in place"
fi
if grep -nE '^[[:space:]]*chmod \+x "\$dest"' "$SETUP_SH" >/dev/null; then
  fail "a farm leg chmods the DESTINATION after installing it — the file exists non-executable in between (#3991)"
else
  echo "ok: no farm leg chmods the destination (the bit is set on the temp, before the rename)"
fi
# `$DEST/bin/pi` is the spawn point EVERY lane resolves (`$DEST/bin` is first on PATH), so a torn or
# not-yet-`x` copy there is a broken `pi` for a session starting at that instant — the same class,
# on the binary that starts every lane.
if grep -nE '^[[:space:]]*cp -f "\$SPAWN_GATE_SRC".*"\$DEST/bin/pi"' "$SETUP_SH" >/dev/null; then
  fail "the spawn-point gate is still installed with a bare 'cp -f … \"\$DEST/bin/pi\"' — a lane spawning mid-write can exec a truncated pi (#3991)"
else
  echo "ok: the spawn-point gate is installed through farm_install too (never a torn \$DEST/bin/pi)"
fi
ATOM_DIR="$TMP/atomic"
mkdir -p "$ATOM_DIR"
printf '#!/bin/bash\necho OLD\n' > "$ATOM_DIR/gate.sh"
chmod 755 "$ATOM_DIR/gate.sh"
printf '#!/bin/bash\necho NEW\n' > "$TMP/atomic-src.sh"
atomic_fn="$(sed -n '/^farm_install() {/,/^}/p' "$SETUP_SH")"
if [ -z "$atomic_fn" ]; then
  fail "farm_install() is not defined in $SETUP_SH — the atomic install path cannot be driven"
else
  eval "$atomic_fn"
  # ARM 3: the success arm.
  if farm_install "$TMP/atomic-src.sh" "$ATOM_DIR/gate.sh" \
     && cmp -s "$TMP/atomic-src.sh" "$ATOM_DIR/gate.sh" \
     && [ -x "$ATOM_DIR/gate.sh" ]; then
    echo "ok: a successful install lands the new bytes and they are EXECUTABLE"
  else
    fail "farm_install did not land an executable copy of the new bytes at $ATOM_DIR/gate.sh"
  fi
  if find "$ATOM_DIR" -maxdepth 1 -name 'gate.sh.tmp.*' -print -quit 2>/dev/null | grep -q .; then
    fail "farm_install left a temp file beside the destination — a reader can find a half-written name (#3991)"
  else
    echo "ok: a successful install leaves no temp file behind"
  fi
  # ARM 3b: a DIRECTORY at the predictable scratch name. On a FRESH destination an unguarded install
  # would `cp` into that directory and `mv` it onto `$dest` — rc=0, the leg counts a copy, and
  # `$DEST/scripts/<gate>` is a DIRECTORY. Two details make this arm honest, and both were measured
  # against the real helper: (1) the destination must NOT pre-exist — with an existing regular file
  # `mv` refuses on its own (`cannot overwrite non-directory ... with directory`), returning the same
  # rc=1 and the same untouched destination as the guard, so the arm would pass with the guard deleted;
  # (2) the refusal's OWN words must be seen, or `mv`'s message impersonates it.
  rm -f "$ATOM_DIR/fresh.sh"
  rm -rf "$ATOM_DIR/fresh.sh.tmp.$$"
  mkdir -p "$ATOM_DIR/fresh.sh.tmp.$$"
  scratch_rc=0
  scratch_err="$(farm_install "$TMP/atomic-src.sh" "$ATOM_DIR/fresh.sh" 2>&1)" || scratch_rc=$?
  if [ "$scratch_rc" -eq 0 ]; then
    fail "farm_install reported SUCCESS with a DIRECTORY at its scratch name — nothing was delivered at $ATOM_DIR/fresh.sh"
  elif [ -e "$ATOM_DIR/fresh.sh" ]; then
    fail "the scratch-directory refusal still left something at $ATOM_DIR/fresh.sh"
  elif ! grep -q 'refusing to use it as scratch' <<<"$scratch_err"; then
    fail "the scratch-directory refusal did not say so in its own words (got: $scratch_err) — mv's refusal would satisfy this arm just as well"
  else
    echo "ok: a directory at the scratch name is refused, in its own words, with nothing delivered"
  fi
  rm -rf "$ATOM_DIR/fresh.sh.tmp.$$"

  # ARM 2: the discriminator. A write-through install succeeds here; a temp+rename cannot.
  printf '#!/bin/bash\necho OLD\n' > "$ATOM_DIR/gate.sh"
  chmod 755 "$ATOM_DIR/gate.sh"
  atomic_old="$(cat "$ATOM_DIR/gate.sh")"
  cp "$ATOM_DIR/gate.sh" "$TMP/atomic-old.sh"
  if [ "$(id -u)" -eq 0 ]; then
    echo "ok: read-only-directory arm skipped (running as root, where the mode bits prove nothing)"
  else
    chmod a-w "$ATOM_DIR"
    atomic_rc=0
    farm_install "$TMP/atomic-src.sh" "$ATOM_DIR/gate.sh" || atomic_rc=$?
    chmod u+w "$ATOM_DIR"
    if [ "$atomic_rc" -eq 0 ]; then
      fail "farm_install SUCCEEDED with a read-only destination directory — it wrote THROUGH the existing destination inode instead of creating a sibling temp and renaming it (#3991)"
    elif ! cmp -s "$TMP/atomic-old.sh" "$ATOM_DIR/gate.sh" || [ ! -x "$ATOM_DIR/gate.sh" ]; then
      fail "a failed install did NOT leave the previous copy intact and executable ($ATOM_DIR/gate.sh) — a lane merging at that instant loses a runnable gate"
    else
      echo "ok: a failed install leaves the previous copy byte-identical AND executable, and does not write through it"
    fi
  fi
  # ARM 4: a DIRECTORY at the destination is REFUSED, in its own words, with nothing delivered.
  # `mv -f file existing-dir` MOVES INTO it and exits 0, so without the helper's guard this path
  # reports SUCCESS while the declared path stays empty — "a farm that reports success over a file it
  # did not deliver" (#1931/#1924), a shape a `cp -f` implementation cannot fail either. Measured
  # against the real helper, not assumed: with the `[ -d "$dest" ]` guard deleted this arm reds on
  # "reported SUCCESS". The refusal's OWN words are asserted as well, so `mv` failing for an
  # unrelated reason cannot satisfy this arm in the guard's place (the poison ARM 3b names).
  rm -rf "$ATOM_DIR/dirgate.sh"
  mkdir -p "$ATOM_DIR/dirgate.sh"
  dirgate_rc=0
  dirgate_err="$(farm_install "$TMP/atomic-src.sh" "$ATOM_DIR/dirgate.sh" 2>&1)" || dirgate_rc=$?
  if [ "$dirgate_rc" -eq 0 ]; then
    fail "farm_install reported SUCCESS with a DIRECTORY at the destination ($ATOM_DIR/dirgate.sh) — 'mv -f file dir' moves the file INTO it and exits 0, so the leg would count a copy it never delivered (#3991)"
  elif [ -e "$ATOM_DIR/dirgate.sh/atomic-src.sh" ]; then
    fail "farm_install moved the source INTO the destination directory ($ATOM_DIR/dirgate.sh/atomic-src.sh) instead of refusing — the declared path stays empty while the leg reports a failure for the wrong reason"
  elif ! grep -q 'refusing to install over it' <<<"$dirgate_err"; then
    fail "the destination-directory refusal did not say so in its own words (got: $dirgate_err) — mv's own refusal would satisfy this arm just as well"
  else
    echo "ok: a DIRECTORY at the destination is REFUSED in its own words, with nothing delivered"
  fi
fi

# --- #4672: sync.sh local-remote copied-refusal & linked-consumer preflight ---
echo "== #4672: sync.sh copied-profile refusal and linked-consumer pre-pull guard"
SYNC_FX="$TMP/sync-fx"
mkdir -p "$SYNC_FX/origin.git" "$SYNC_FX/repo-copied" "$SYNC_FX/home-copied" "$SYNC_FX/home-linked" "$SYNC_FX/home-t3"
git init --bare -q -b main "$SYNC_FX/origin.git"
# Build the fixture from HEAD's tree, never `git clone "$ROOT"`: a shallow CI checkout
# (fetch-depth 1) clones as shallow, and a push out of a shallow repo is rejected
# ("shallow update not allowed" / unpacker error on the missing parents).
git init -q -b main "$SYNC_FX/repo-copied"
git -C "$ROOT" archive HEAD | tar -x -C "$SYNC_FX/repo-copied"
# Copy current working-tree scripts/skills under test into the fixture repo before committing.
cp "$ROOT/sync.sh" "$SYNC_FX/repo-copied/sync.sh"
cp "$ROOT/pi-bootstrap/setup.sh" "$SYNC_FX/repo-copied/pi-bootstrap/setup.sh"
cp "$ROOT/scripts/sync-tortoise-skills.mjs" "$ROOT/scripts/sync-tortoise-skills-fs.py" "$ROOT/scripts/tortoise-skills.json" "$ROOT/scripts/frontmatter-validate.mjs" "$SYNC_FX/repo-copied/scripts/"
cp "$ROOT/skills/tortoise-decide/SKILL.md" "$SYNC_FX/repo-copied/skills/tortoise-decide/SKILL.md"
cp "$ROOT/skills/how-to-use-tortoise/SKILL.md" "$SYNC_FX/repo-copied/skills/how-to-use-tortoise/SKILL.md"
mkdir -p "$SYNC_FX/repo-copied/skills/optimization-loop"
cp "$ROOT/skills/optimization-loop/SKILL.md" "$SYNC_FX/repo-copied/skills/optimization-loop/SKILL.md"
git -C "$SYNC_FX/repo-copied" config user.email test@example.invalid
git -C "$SYNC_FX/repo-copied" config user.name Test
git -C "$SYNC_FX/repo-copied" remote add origin "$SYNC_FX/origin.git"
git -C "$SYNC_FX/repo-copied" add -A -f
git -C "$SYNC_FX/repo-copied" commit -q -m "seed-working-tree"
git -C "$SYNC_FX/repo-copied" push -q origin main
git -C "$SYNC_FX/repo-copied" fetch -q origin

# Advance origin twice (single-jump + skip-release jump) modifying skills/tortoise-decide/SKILL.md.
git clone -q "$SYNC_FX/origin.git" "$SYNC_FX/pusher"
git -C "$SYNC_FX/pusher" config user.email test@example.invalid
git -C "$SYNC_FX/pusher" config user.name Test
printf '\n<!-- jump1 -->\n' >> "$SYNC_FX/pusher/skills/tortoise-decide/SKILL.md"
git -C "$SYNC_FX/pusher" add skills/tortoise-decide/SKILL.md
git -C "$SYNC_FX/pusher" commit -q -m "jump1"
git -C "$SYNC_FX/pusher" push -q origin main
printf '\n<!-- jump2 -->\n' >> "$SYNC_FX/pusher/skills/tortoise-decide/SKILL.md"
git -C "$SYNC_FX/pusher" add skills/tortoise-decide/SKILL.md
git -C "$SYNC_FX/pusher" commit -q -m "jump2"
git -C "$SYNC_FX/pusher" push -q origin main
HEAD_BEFORE="$(git -C "$SYNC_FX/repo-copied" rev-parse HEAD)"

# 1. Linked Pi farm refuses pull BEFORE moving HEAD across skip-release jump.
mkdir -p "$SYNC_FX/home-linked/.pi/agent"
ln -s "$SYNC_FX/repo-copied/skills" "$SYNC_FX/home-linked/.pi/agent/skills"
linked_rc=0
linked_out="$(HOME="$SYNC_FX/home-linked" PATH="$TMP/bin:$PATH" bash "$SYNC_FX/repo-copied/sync.sh" 2>&1)" || linked_rc=$?
HEAD_AFTER_LINKED="$(git -C "$SYNC_FX/repo-copied" rev-parse HEAD)"
if [ "$linked_rc" -ne 0 ] && [ "$HEAD_AFTER_LINKED" = "$HEAD_BEFORE" ] && grep -q 'linked-skills-consumer' <<<"$linked_out"; then
  echo "ok: sync.sh refused pre-pull on linked Pi skills farm (HEAD unchanged)"
else
  fail "sync.sh did not block linked Pi farm pull (rc=$linked_rc head=$HEAD_AFTER_LINKED out=$linked_out)"
fi

# 2. Linked T3 Antigravity symlink refuses pull BEFORE moving HEAD.
mkdir -p "$SYNC_FX/home-t3/.pi/agent" "$SYNC_FX/home-t3/.t3/userdata/providers/antigravity/p1/config/skills"
ln -s "$SYNC_FX/repo-copied/skills/tortoise-decide" "$SYNC_FX/home-t3/.t3/userdata/providers/antigravity/p1/config/skills/tortoise-decide"
t3_rc=0
t3_out="$(HOME="$SYNC_FX/home-t3" T3_USERDATA_DIR="$SYNC_FX/home-t3/.t3/userdata" PATH="$TMP/bin:$PATH" bash "$SYNC_FX/repo-copied/sync.sh" 2>&1)" || t3_rc=$?
HEAD_AFTER_T3="$(git -C "$SYNC_FX/repo-copied" rev-parse HEAD)"
if [ "$t3_rc" -ne 0 ] && [ "$HEAD_AFTER_T3" = "$HEAD_BEFORE" ] && grep -q 't3-antigravity-skill' <<<"$t3_out"; then
  echo "ok: sync.sh refused pre-pull on linked T3 Antigravity symlink (HEAD unchanged)"
else
  fail "sync.sh did not block linked T3 Antigravity symlink pull (rc=$t3_rc head=$HEAD_AFTER_T3 out=$t3_out)"
fi

# 3. Copied profile: pull moves HEAD, then setup refuses edited skill before scripts refresh and records incomplete status.
HOME="$SYNC_FX/home-copied" PATH="$TMP/bin:$PATH" node "$SYNC_FX/repo-copied/scripts/sync-tortoise-skills.mjs" --bootstrap "$SYNC_FX/home-copied/.pi/agent/skills" --repo "$SYNC_FX/repo-copied" >/dev/null
printf '\n# local-user-edit\n' >> "$SYNC_FX/home-copied/.pi/agent/skills/tortoise-decide/SKILL.md"
copied_rc=0
copied_out="$(HOME="$SYNC_FX/home-copied" PATH="$TMP/bin:$PATH" bash "$SYNC_FX/repo-copied/sync.sh" 2>&1)" || copied_rc=$?
HEAD_AFTER_COPIED="$(git -C "$SYNC_FX/repo-copied" rev-parse HEAD)"
copied_status="$(HOME="$SYNC_FX/home-copied" PATH="$TMP/bin:$PATH" node "$SYNC_FX/repo-copied/scripts/sync-tortoise-skills.mjs" --read-status --dest "$SYNC_FX/home-copied/.pi/agent/skills" --json)"
if [ "$copied_rc" -ne 0 ] && [ "$HEAD_AFTER_COPIED" != "$HEAD_BEFORE" ] \
  && grep -q '# local-user-edit' "$SYNC_FX/home-copied/.pi/agent/skills/tortoise-decide/SKILL.md" \
  && grep -q '"incomplete": true' <<<"$copied_status" \
  && grep -q '"moved": true' <<<"$copied_status" \
  && grep -q '"scriptsPhase": "not-run"' <<<"$copied_status" \
  && grep -q '"skillOutcome": "refused"' <<<"$copied_status" \
  && grep -q 'managed skills bootstrap refused' <<<"$copied_status"; then
  echo "ok: sync.sh preserved edited skill after pull and recorded moved=true + scripts=not-run + skillOutcome=refused"
else
  fail "sync.sh copied refusal/status mismatch (rc=$copied_rc status=$copied_status out=$copied_out)"
fi

# --- done -----------------------------------------------------------------
# #446: every setup.sh run happened under the temp HOME; the launchctl shim
# must be SILENT (no call escaped to any launchctl) and the installer's
# temp-HOME guard must have refused every time (message present per run).
# Darwin-only in practice (setup.sh reaches install-launchd only on Darwin);
# guarded so a hypothetical Linux CI run can't fail on these assertions.
if [[ "$(uname)" == "Darwin" ]]; then
  setup_runs="$(grep -c '^---- setup.sh run' "$RUNS_LOG")"
  if [ -s "$LAUNCHCTL_LOG" ]; then
    fail "launchctl was called $setup_runs setup-run(s) in: $(cat "$LAUNCHCTL_LOG" | head -1)"
  elif [ "$setup_runs" -ge 1 ]; then
    echo "ok: zero launchctl calls across $setup_runs setup runs (real domain untouched)"
  else
    fail "no setup.sh runs recorded — cannot verify launchctl isolation"
  fi
  guard_hits="$(grep -c 'refusing to manage launchd jobs' "$RUNS_LOG" || true)"
  if [ "$guard_hits" -eq "$setup_runs" ] && [ "$setup_runs" -ge 1 ]; then
    echo "ok: temp-HOME guard fired on all $setup_runs runs"
  else
    fail "temp-HOME guard fired $guard_hits/$setup_runs runs (expected every run)"
  fi
else
  echo "ok: launchctl-isolation assertions skipped (non-Darwin)"
fi
if [ "$FAILURES" -gt 0 ]; then
  echo ""
  echo "FAILURES: $FAILURES — full output: $RUNS_LOG" >&2
  echo "---- last run log ----" >&2
  tail -40 "$RUNS_LOG" >&2 || true
  exit 1
fi
echo ""
echo "OK: no nesting, active files refreshed, farm links preserved (clone path: $CLONE)"
