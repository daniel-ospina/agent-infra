#!/usr/bin/env bash
# reap-runner-cache.test.sh — the `runner-cache` class (agent-infra#4168) and the arms that make it safe.
#
# Run: bash scripts/reap-runner-cache.test.sh
# Exits 0 when ALL assertions pass, 1 on any failure.
#
# ⛔ EVERY CASE IS MUTATION-CHECKED, on the rule this repo already applies to the #2542 classes: a test
# that passes against a broken script proves nothing, so each case runs TWICE — once against the real
# file (must PASS) and once against a MUTANT of that file with the case's own arm neutered (must FAIL).
# If a mutation cannot be applied (the source line moved), the suite says so and counts it a failure: a
# stale mutation is a case that has silently stopped checking anything.
#
# COVERAGE — the four arms the brief names, one case each:
#   A  TWO INSTALLS, one with a job in flight and one idle → the idle `.cache` is REAPED, the live one
#      is KEPT and named (`skipped-live`). ⛔ THIS INVOCATION PASSES NO `--max-mb`, so the live bound
#      resolves to `0` and what this case pins is the DISABLED-BOUND arm — the pre-#4216 skip-whole —
#      NOT the class's default, which `CACHE-LIVE`/`CACHE-ARMED` pin. The class's one correctness
#      property is "never delete a live job's WORK": the work sinks keep the skip, the `.cache` is
#      bounded by SIZE (#4216), so "a cache deleted under a live job fails the job" is NOT this
#      class's policy and is not what this case asserts.
#      Mutant: `if [ "$live" = 0 ]; then` -> `if false; then` (the skip arm deleted).
#   B  NO CHURN: a cache below the size bound and scratch younger than the age bound are BOTH KEPT and
#      named, and nothing is removed — while an aged entry in the same install IS reaped, so the two
#      gates are shown to be the only difference.
#      Mutant: `elif [ -n "$sz" ] && [ "$sz" -lt "$MIN_CACHE_MB" ]; then` -> `elif false; then`.
#   C  THE SIZE TRIGGER, BOTH DIRECTIONS, through `disk-reaper.sh`: above the threshold NO class runs
#      (the record says `not-run`, with the reading it took), below it the class runs; and a pass
#      STOPS at the per-pass cap, leaving the remaining candidates for the next tick.
#      Mutant: `[ "$mb" -lt "$thr" ]` -> `[ "$mb" -gt "$thr" ]` (the PER-TARGET trigger inverted —
#      #4460 moved this comparison off the box-wide `$RUNNER_CACHE_TRIGGER_FREE_MB`) — the "it fired"
#      assertion reddens. The cap is mutated separately. ⛔ Its anchor asserts its own match count (see
#      `require_single_anchor`), because the previous spelling of this line left the mutation silently
#      unapplied and the case reporting coverage it did not have (#4377 review, P0 / #4336 class).
#   D  AN UNREADABLE PROCESS CENSUS REMOVES NOTHING and exits 3: an install's liveness cannot be proved,
#      so neither its cache nor its scratch may go.
#      Mutant: `if [ "$CENSUS" != "ok" ]; then LIVE_REASON="census-unreadable"; return 2; fi` -> deleted.
#   F  THE PROBE IS RE-ASKED, PER INSTALL: a job that STARTS during the pass is caught by the re-probe and
#      the cache is kept (`reason=toctou:worker-running`). The census fixture ANSWERS DIFFERENTLY on the
#      second call, which is the only way to tell a re-probe from a frozen table.
#      Mutant: `census_refresh() { census_read; }` -> `{ :; }` (the refresh stops re-reading).
#   G  THE SAME PROPERTY FOR THE SHARED PER-BOX CACHE ROOT, which no row covered at all: the entry is
#      kept when an install starts a job mid-pass. Same mutant (the shared arm asks the population
#      question through the same refresh).
#   H  A RE-PROBE THAT CANNOT ANSWER KEEPS THE CANDIDATE and the pass fails closed (rc 3) — the arm that
#      replaces the unreachable `_live = 2` branch. Same mutant.
#   I  A CANDIDATE BIGGER THAN THE WHOLE PER-PASS CAP IS STILL TAKEN (once), and the cap still bounds the
#      pass afterwards; the measured population is 21–50 GB against a 20 GB default, so refusing it is
#      an inert enforcer that never frees the box.
#      Mutant: the oversized-admission guard -> `if false; then`.
#   J  THE `REAP_RC_LOG` SEAM IS HONOURED, not exported-and-ignored: the pass log lands at the pinned
#      path and NOT at the default one, which is what the entry point relies on when the state dir has
#      fallen back to tmpfs.
#      Mutant: `REAP_RC_LOG:-` -> `REAP_RC_LOG_IGNORED:-` (the seam stops being read).
#   E  THE INSTALL MARKER IS THE SCOPE, not the size bound: a directory the glob matches but which
#      carries no `bin/Runner.Listener` is untouched while the real install in the same run is reaped.
#      Its neighbour's cache is ABOVE the size bound on purpose — otherwise `below-min-cache` would
#      protect it and the case would pass for a reason unrelated to the marker (#4169 review, NOTE-3).
#      Mutant: `is_install() { … }` -> `is_install() { true; }`.
#   P  THE SHARED ROOT'S DEFAULT HAS ONE SOURCE, AND IT IS THE LAYOUT — not `${RUNNER_ROOT:-…}` in the
#      reaper's OWN environment. The pool writes to `${RUNNER_CACHE_ROOT-$RUNNER_ROOT/_cache}` and puts
#      every install at `$RUNNER_ROOT/gh-runner-*`, so a discovered install's parent `_cache` IS the
#      pool's cache root on any box, whatever a scheduled unit renders into its `Environment=` (neither
#      renders `RUNNER_ROOT`, which is what falsified the previous "one source" claim on `/opt`).
#      Mutant: the derived candidate -> removed.
#   Q  THE SHARED ROOT'S LIVENESS GATE IS NOT VACUOUS. With NO install discovered, `any_live_now` walks
#      an empty list and answers "not live" without reading anything — so the census must be asked
#      instead, and an unattributable runner process means liveness is UNKNOWN and nothing is removed.
#      Mutant: the population witness -> removed.
#   R  THE SHARED ROOT IS PRESSURE-GATED, NOT AGE-GATED: kept above the free-space trigger, reaped below
#      it, and KEPT when the probe cannot answer (a warm cache is not a leak, and an hourly pass must not
#      empty it on a healthy box).
#      Mutant: the free-space gate -> removed.
#   V  THE REMOVAL IS A RENAME, THEN A DELETE: the candidate is `mv`d to `<path>.reaping.<pid>` (ONE
#      syscall) before the recursive free, so the liveness probe has to be correct only up to the
#      rename instead of for the whole 21–50 GB delete — the window in which a job that starts
#      mid-pass reads a half-deleted cache. No `.reaping.` name survives a successful free.
#      Mutant: `mv_path` neutered (the path never leaves, so nothing may be deleted either).
#   W  AN UNSIZED CANDIDATE CLAIMS THE WHOLE CAP: a `du` that times out (`mb=?`) used to collapse to
#      `pending=0`, leaving a `du`-timeout pass UNCAPPED while the record printed `max_mb=`. `freed_mb`
#      stays a measured number (the claim is tracked apart from it).
#      Mutant: the `?` -> `MAX_MB` claim removed.
#   X  A SYMLINKED `.cache` IS A POLICY KEEP, NOT AN ABSTENTION: it used to be counted `unmeasurable`,
#      and any unmeasurable forces rc 3 — so the ordinary operator remedy (symlink the cache onto a big
#      disk) reddened the hourly reaper forever. Named, and the link and its target are untouched.
#      Mutant: the symlink policy arm -> removed (the link becomes a reap candidate).
#   Y  A CACHE THE PRESSURE GATE KEEPS COSTS ONE `df`, NOT A `du`: the free-space gate is read FIRST and
#      the size only when the pass may act, so the reading prints `cache_mb=not-measured(<why>)` and the
#      SUMMARY counts `cache_mb_unmeasured=` (cache_mb= is then a lower bound). Under pressure the size
#      IS taken — the CONTROL that proves the cheap path is not a broken probe.
#      Mutant: the warm arm measures anyway (the pre-fix `du` per install).
#   CACHE-LIVE  THE CACHE SINK IS BOUNDED BY SIZE, NOT BY THE ABSENCE OF A HOLDER (#4216). Two installs,
#      both with a running job (a `Runner.Worker` in the fixture table), both above the bound → each is
#      pruned DOWN TO the bound in the same pass, oldest entries first, with the cache directory and
#      its newest entries left in place, and `pruned_mb=`/`cache_mb_before=`/`cache_mb_after=` reported
#      per install. This is the measured defect: a real cell pass at 417 MB free reclaimed NOTHING with
#      71 GB of cache behind two running jobs.
#      Mutant: the excess computation forced to 0 (the bound removed → nothing is ever over the cap).
#   CACHE-SKIP  UNDER the bound there is NO CHURN (every entry stays, `pruned_mb=0`, `pruned=0`), while
#      the NON-cache sinks in the SAME live install — aged `_work/_temp` scratch, an aged `_diag` log —
#      are STILL not reaped and the install still counts in `skipped_live`. The asymmetry is the point:
#      a work sink under a live holder is work that cannot be re-downloaded.
#      Mutant: the live arm deleted (`if [ "$live" = 0 ]` -> `if false`) — the scratch AND the cache go.
#   CACHE-UNREADABLE  A cache this pass cannot SIZE is skipped and counted `unmeasurable` (rc 3): the
#      excess over the bound IS the delete plan, so an unmeasured size is an abstention, not a licence.
#      Mutant: the unreadable-size skip deleted (an empty size reads as "0, under the cap").
#   CACHE-ARMED  THE LINE THAT ARMS THE WHOLE FIX: with no `REAP_RC_LIVE_CACHE_CAP_MB` set, the bound IS
#      `--max-mb` — the only dial `disk-reaper.sh` forwards. Every other prune case set the seam, so that
#      line replacing itself with `:` left both suites green while the fix shipped INERT on every
#      entry-point pass (`max_mb=20480 live_cache_cap_mb=0`).
#      Mutant: the arming line -> `:`.
#   CACHE-UNCAPPED  `--max-mb 0` is the cap's "uncapped" and the live bound's "free nothing": the
#      reversal is NAMED in the journal, not silent.
#      Mutant: the disabled-bound warning -> unreachable.
#   CACHE-UNANSWERABLE  ONE broken `df` gets ONE verdict: the live arm is the same abstention
#      (`install-free-unmeasurable`, rc 3) an idle install gets, not a clean `skipped_live` (rc 0) over
#      the one population the bound exists for.
#      Mutant: the live unanswerable-probe arm -> unreachable (falls through to `live-cache-unmeasurable`).
#   CACHE-DESCEND  A unit BIGGER than what is left to shed is DESCENDED into, so shedding 6 MB from a
#      10 MB cache does not delete a whole `pip/` tree; the children go, the unit survives.
#      Mutants: the descent branch -> always whole-delete; `PRUNE_MAX_DEPTH=0`.
#   CACHE-BUDGET  A unit is admitted up to the REMAINING per-pass budget, never up to the install's whole
#      excess: install A spends part of the cap, and B's 18 MB unit (bigger than the 14 MB left, smaller
#      than its 19 MB excess) must be descended into. Pre-fix, one tick freed 26 MB against a 20 MB cap
#      while the dry run in the same window previewed 14 MB.
#      Mutant: the prune target back to `$excess_kb`.
#   CACHE-NOPRUNABLE  An over-bound install whose entries cannot be removed is KEPT BY NAME **and
#      COUNTED** — the arm incremented no outcome counter at all, so it vanished from `pruned=`,
#      `kept=` and `skipped_live=` simultaneously (a full filesystem then read `verdict=ok`).
#      Mutant: the `KEPT++` on that arm removed.
#
# ⛔ THE TWO AGE GATES EACH GET A MUTANT (`B2` scratch, `B3` logs) — the log one only became visible
# after `case_b`'s fixture gained a SECOND young log: with a single one, the newest-log keep answered
# for the age gate and the row passed on a tree where the gate had been deleted (#4169 review, P2).
#
# Hermetic: every fixture is under $T, HOME is redirected, the state dir and the install globs are
# explicit `$T/...` paths, and the census uses fixture rows or a single test child — NOTHING here can read or delete
# the real box's `/opt/gh-runner-*`.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OWNER="$HERE/reap-runner-cache.sh"
REAPER="$HERE/disk-reaper.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }
CASE_FAIL=0
case_check() { # <0|1> <message>
    if [ "$1" = 0 ]; then printf '     · %s\n' "$2"; return 0; fi
    printf '     ✗ %s\n' "$2"; CASE_FAIL=$((CASE_FAIL + 1)); return 1
}
expect_pass() { local l="$1"; shift; if ( CASE_FAIL=0; "$@" ); then ok "$l"; else bad "$l"; fi; }
expect_fail() { local l="$1"; shift
    if ( CASE_FAIL=0; "$@" ); then bad "$l — MUTANT SURVIVED: the arm is not covered by this case"
    else ok "$l"; fi; }

for f in "$OWNER" "$REAPER"; do
    [ -f "$f" ] || { printf 'FATAL: %s missing — this suite tests the runner-cache class and its owner\n' "$f"; exit 1; }
done

T="$(mktemp -d "${TMPDIR:-/tmp}/rrc-test.XXXXXX")"
T="$(cd "$T" && pwd -P)"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT

# ⛔ THE BOX'S OWN HARNESS ENV MUST NOT LEAK IN: a present-but-wrong `DISK_REAPER_*` would make a case
# fail for the box's reason rather than the code's.
unset UV_CACHE_DIR DISK_REAPER_ONLY DISK_REAPER_REPOS DISK_REAPER_RUNNER_CACHE_GLOBS \
      DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS DISK_REAPER_RUNNER_CACHE_MIN_MB \
      DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB \
      REAP_RC_GLOBS REAP_RC_SHARED_GLOBS REAP_RC_MIN_CACHE_MB REAP_RC_PS_BIN \
      REAP_RC_DF_BIN REAP_RC_INSTALL_TRIGGER_FREE_MB REAP_RC_LIVE_CACHE_CAP_MB 2>/dev/null || true
# ⛔ BOTH FREE-SPACE GATES ARE PINNED OFF FOR THE WHOLE SUITE, because they read the BOX: this host has
# 70+ GB free, so the 40960 default would keep every shared root AND every install `.cache` and make the
# reap cases vacuous. `case_r` exercises the shared gate and `case_t` the install gate, each with a `df`
# STUB, so both directions and the unmeasurable arm are deterministic instead of host-dependent.
export REAP_RC_SHARED_TRIGGER_FREE_MB=0
export REAP_RC_INSTALL_TRIGGER_FREE_MB=0
export HOME="$T/home"; mkdir -p "$HOME"

# apply_mutation <src> <dest> <sed-expression> — write the mutant; FAIL LOUDLY when nothing changed.
apply_mutation() {
    local src="$1" dest="$2" expr="$3"
    mkdir -p "$(dirname "$dest")"
    ln -sfn "$HERE/lib" "$(dirname "$dest")/lib"
    sed "$expr" "$src" >"$dest" 2>/dev/null || return 1
    cmp -s "$src" "$dest" && return 1              # the expression matched nothing: a STALE mutation
    bash -n "$dest" 2>/dev/null || return 1        # a syntax error is not a mutation of behaviour
    chmod +x "$dest"
    return 0
}
# require_single_anchor <file> <exact-line> <label> — assert a mutation anchor matches EXACTLY once.
# ⛔ `apply_mutation`'s `cmp -s` refuses a pattern that matched NOTHING, which is the stale-anchor trap
# as it is normally met. It does NOT refuse a pattern that matched the WRONG number of lines: a rewrite
# that leaves the comparison duplicated (a loop body extracted into a function, an arm copied for a
# second sink) still compares unequal, `apply_mutation` still succeeds, and the mutation modifies some
# other site while the case goes on reporting the arm as mutant-checked — #4336 again, silently. So the
# one mutation whose production line this repo has already moved once asserts its OWN count, and a
# future rewrite fails HERE, loudly, naming the count — instead of disarming the proof.
require_single_anchor() {
    local src="$1" line="$2" label="$3" n
    n="$(grep -c -x -F "$line" "$src" 2>/dev/null)"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" = 1 ] && return 0
    printf '  ❌ %s: the anchor matches %s line(s) in %s, not 1 — the mutant would not bite the arm the case measures\n' \
        "$label" "$n" "$(basename "$src")"
    return 1
}

# ── fixtures ───────────────────────────────────────────────────────────────────────────────────
# mk_install <dir> — a minimal runner INSTALL: the marker `bin/Runner.Listener` is what makes a directory
# an install (the class never trusts the glob alone).
mk_install() {
    mkdir -p "$1/bin" "$1/_work/_temp" "$1/_diag"
    : >"$1/bin/Runner.Listener"
}
# mk_cache <install> <mb> — `mb` MiB of real bytes under <install>/.cache (0 = an empty cache dir).
mk_cache() {
    mkdir -p "$1/.cache/pip"
    if [ "${2:-0}" -gt 0 ]; then
        dd if=/dev/zero of="$1/.cache/pip/blob" bs=1M count="$2" >/dev/null 2>&1
    else
        : >"$1/.cache/pip/blob"
    fi
}
# mk_cache_entries <install> <n> <mb-each> — <n> top-level cache entries of <mb> MiB each, with entry i
# aged i days: `ent1` is the NEWEST and `ent$n` the OLDEST. ⛔ DISTINCT MTIMES ARE THE WHOLE FIXTURE for
# "oldest entries first" (#4216): with one shared mtime the order is undefined and a case asserting which
# entries survived would be asserting nothing.
# ⛔ AND THE AGES RUN AGAINST THE COLLATING ORDER ON PURPOSE (#4220 review, P2). Numbering `ent1` OLDEST made
# glob order (`for e in "$dir"/*` → `ent1, ent2, ent3, ent4`) IDENTICAL to mtime order, so deleting
# `sort -n -k1,1` from `prune_walk` left every row green: the fixture and the code's own fallback ordering
# agreed, and the one safety property the prune has under a live holder — NEWEST survive — was unpinned.
# With `ent1` newest, only the sort can produce oldest-first, and a prune that loses it deletes the
# hottest entries first, exactly the inversion the header's "oldest first" exists to prevent.
mk_cache_entries() {
    local inst="$1" n="$2" mb="$3" i
    mkdir -p "$inst/.cache"
    for i in $(seq 1 "$n"); do
        mkdir -p "$inst/.cache/ent$i"
        dd if=/dev/zero of="$inst/.cache/ent$i/blob" bs=1M count="$mb" >/dev/null 2>&1
        age_path "$inst/.cache/ent$i" "$i"
        age_path "$inst/.cache/ent$i/blob" "$i"
    done
}
# kv <line> <key> — the `key=value` field of an owner report line, or empty.
kv() { printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1; }
# idle_work <install> — make the install's `_work` read IDLE. ⛔ THE FIXTURE MUST BE GENUINELY IDLE:
# the class treats a listener PLUS content a JOB WROTE under `_work` inside the freshness window as "a job
# is running" (the conservative direction the brief asks for). `mk_install` creates `_work/_temp` EMPTY,
# and an empty sink contributes nothing to the witness (the sink's own mtime is deliberately NOT a
# freshness reading — see `case_s`), so this helper only has to age the two directories the AGE gates
# read. It ages `_temp` as well, which keeps every fixture honest about the pre-fix behaviour it was
# written against: an aged sink is idle under both readings.
idle_work() {
    age_path "$1/_work/_temp" 1
    age_path "$1/_diag" 1
}
age_path() { # <path> <days>
    local when=$(( $(date +%s) - $2 * 86400 - 3600 ))
    touch -d "@$when" "$1" 2>/dev/null \
        || touch -t "$(date -r "$when" +%Y%m%d%H%M 2>/dev/null || printf 202001010000)" "$1" 2>/dev/null || true
}
# mk_ps <file> <install> live|idle — a FIXTURE process table. `live` carries a Runner.Worker (the
# decisive witness: Actions spawns one per job), `idle` carries only the listener.
mk_ps() {
    : >"$1"
    printf '  4242 %s/bin/Runner.Listener run --startuptype service\n' "$2" >>"$1"
    [ "$3" = live ] && printf '  4243 %s/bin/Runner.Worker spawnclient 42 43\n' "$2" >>"$1"
    return 0
}
# ps_stub — ONE stub that `cat`s the table named by $RC_TEST_PS_TABLE, so the owner's `ps -axww -o
# pid=,command=` call is answered by a fixture and never by the box.
PS_STUB="$T/ps-stub"
cat >"$PS_STUB" <<'STUB'
#!/bin/sh
case "$*" in
    "-p 91 -o comm=") echo Runner.Worker; exit 0 ;;
    "-p 92 -o comm=") echo dotnet; exit 0 ;;
    "-p 93 -o comm=") echo '  grep '; exit 0 ;;
    "-p 94 -o comm=") echo /usr/bin/grep; exit 0 ;;
    "-p 96 -o comm=") echo '  /usr/bin/dotnet '; exit 0 ;;
    "-p 97 -o comm=") echo grep; exit 0 ;;
    "-p "*) exit 1 ;;
esac
cat "$RC_TEST_PS_TABLE"
STUB
chmod +x "$PS_STUB"

# ps_seq_stub — a census whose ANSWER CHANGES BETWEEN CALLS. ⛔ This is the only fixture that can observe
# a RE-PROBE: a stub that always answers the same thing cannot tell "the table was re-read" from "the
# frozen copy was consulted", which is exactly the defect #4169's review found in the documented
# `toctou` arm. `$RC_TEST_PS_SEQ` lists one table path per line (call N reads line N, the last repeats),
# and `RC_TEST_PS_FAIL_AFTER=<n>` makes every call after the n-th answer NOTHING (the unreadable arm).
PS_SEQ_STUB="$T/ps-stub-seq"
cat >"$PS_SEQ_STUB" <<'STUB'
#!/bin/sh
if [ "$1" = -p ]; then
    if [ -n "${RC_TEST_CHILD:-}" ] && [ "$2" = "$RC_TEST_CHILD" ]; then exec ps "$@"; fi
    exec "${0%-seq}" "$@"
fi
n=$(cat "$RC_TEST_PS_SEQ_N" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s' "$n" >"$RC_TEST_PS_SEQ_N"
if [ "${RC_TEST_PS_FAIL_AFTER:-0}" -gt 0 ] && [ "$n" -gt "${RC_TEST_PS_FAIL_AFTER:-0}" ]; then exit 1; fi
total=$(grep -c . "$RC_TEST_PS_SEQ")
[ "$n" -gt "$total" ] && n="$total"
table=$(sed -n "${n}p" "$RC_TEST_PS_SEQ") || exit 1
if [ "$table" = child ]; then exec ps -ww -p "$RC_TEST_CHILD" -o pid=,command=; fi
cat "$table"
STUB
chmod +x "$PS_SEQ_STUB"

# run_owner <owner> <fixture-base> <ps-table> [extra args…] — prints the owner's output.
run_owner() {
    local owner="$1" base="$2" table="$3"; shift 3
    RC_TEST_PS_TABLE="$table" REAP_RC_PS_BIN="$PS_STUB" \
    REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
    REAP_RC_SHARED_GLOBS="$base/no-shared" \
    REAP_RC_STATE_DIR="$base/state" \
    bash "$owner" "$@" 2>&1
}

# ── A: a live install's cache is KEPT (the DISABLED-BOUND arm — no `--max-mb`), the idle one is reaped ──
case_a() { # <owner-script>
    local owner="$1" base live idle out rc
    base="$(mktemp -d "$T/a.XXXXXX")"
    live="$base/gh-runner-live"; idle="$base/gh-runner-idle"
    mk_install "$live"; mk_install "$idle"
    mk_cache "$live" 2; mk_cache "$idle" 2
    idle_work "$live"; idle_work "$idle"
    # BOTH tables are fresh enough to reap; the ONLY difference is the Runner.Worker line.
    mk_ps "$base/ps" "$live" live
    printf '  4244 %s/bin/Runner.Listener run\n' "$idle" >>"$base/ps"
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -d "$live/.cache" ] && echo 0 || echo 1)" "the install with a JOB IN FLIGHT kept its cache"
    case_check "$(grep -qF "SKIPPED-LIVE $live" <<<"$out" && echo 0 || echo 1)" \
               "and it is SKIPPED BY NAME (SKIPPED-LIVE $live)"
    case_check "$(grep -qF 'reason=skipped-live:worker-running' <<<"$out" && echo 0 || echo 1)" \
               "the skip NAMES the witness (worker-running), not just a verdict"
    case_check "$([ ! -e "$idle/.cache" ] && echo 0 || echo 1)" \
               "an IDENTICAL idle install in the same run HAD its cache reaped (the witness is the only difference)"
    case_check "$(grep -qF "REAPED $idle/.cache" <<<"$out" && echo 0 || echo 1)" "and the reap is reported with its path"
    # The reading an operator needs (#2344): per-install cache MB and the live verdict, on the summary.
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*skipped_live=1' <<<"$out" && echo 0 || echo 1)" \
               "the SUMMARY carries skipped_live=1 (the count, not only the row)"
    case_check "$(grep -qE "INSTALL $live cache_mb=2 live=yes" <<<"$out" && echo 0 || echo 1)" \
               "and the per-install READING is printed (cache_mb=… live=yes)"
    return $((CASE_FAIL > 0))
}

# ── B: NO CHURN — a small cache and young scratch are KEPT, aged scratch is reaped ───────────────
case_b() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/b.XXXXXX")"
    inst="$base/gh-runner-b"
    mk_install "$inst"
    mk_cache "$inst" 0                       # 0 MB: below the DEFAULT size bound (256 MB)
    # ⛔ THE "YOUNG" ENTRY IS 1 DAY OLD, NOT FRESH. Two independent gates read this install: the AGE bound
    # (`REAP_RC_SCRATCH_DAYS`) and the LIVENESS window (`REAP_RC_JOB_WINDOW_S`, 900 s). A file written a
    # moment ago sits INSIDE the liveness window, so the install is LIVE and nothing under it is touched —
    # the age assertion then passes for the wrong reason (and did, in `case_l`). 1 day is younger than the
    # 7-day age bound and older than the 15-minute window, which is the only fixture that isolates the
    # AGE gate from the liveness one.
    printf 'young\n' >"$inst/_work/_temp/step.sh"; age_path "$inst/_work/_temp/step.sh" 1
    printf 'old\n'   >"$inst/_work/_temp/old-step.sh"; age_path "$inst/_work/_temp/old-step.sh" 9
    # ⛔ TWO YOUNG `_diag` LOGS, AND THE ASSERTED ONE IS THE OLDER (#4169 review, P2). With a SINGLE
    # young log the row could not redden when the age gate was deleted: the file was trivially
    # `newest_log`, so the unconditional newest-log keep answered for the age gate and the assertion
    # passed on a tree with no age bound at all — a dead-weight assertion under agent-infra#3442 rule 3.
    # The asserted log is now 2 days old with a 1-day-old sibling beside it, so ONLY the age gate can
    # keep it; `MUT_B3` deletes that gate and reddens the row.
    printf 'younger-still\n' >"$inst/_diag/Runner_1.log"; age_path "$inst/_diag/Runner_1.log" 2
    printf 'youngest\n'      >"$inst/_diag/Runner_2.log"; age_path "$inst/_diag/Runner_2.log" 1
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --scratch-days 7 --log-days 7)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -d "$inst/.cache" ] && echo 0 || echo 1)" \
               "a cache BELOW the size bound is NOT reclaimed (no re-download for no space)"
    case_check "$(grep -qF 'reason=below-min-cache' <<<"$out" && echo 0 || echo 1)" \
               "and it is KEPT BY NAME with the reason (reason=below-min-cache)"
    case_check "$([ -f "$inst/_work/_temp/step.sh" ] && echo 0 || echo 1)" \
               "scratch YOUNGER than the age bound is NOT reclaimed"
    case_check "$(grep -qF 'reason=too-young' <<<"$out" && echo 0 || echo 1)" "and it is named (reason=too-young)"
    case_check "$([ -f "$inst/_diag/Runner_1.log" ] && echo 0 || echo 1)" "a young _diag log is NOT reclaimed"
    case_check "$(grep -qF "KEPT   $inst/_diag/Runner_1.log reason=too-young" <<<"$out" && echo 0 || echo 1)" \
               "and the OLDER of two young logs is kept BY THE AGE GATE (reason=too-young), not by the newest-log keep"
    case_check "$([ ! -f "$inst/_work/_temp/old-step.sh" ] && echo 0 || echo 1)" \
               "an AGED scratch entry in the SAME install WAS reaped (the age gate is the only difference)"
    return $((CASE_FAIL > 0))
}

# ── C: the SIZE TRIGGER (both directions) and the PER-PASS CAP, through the entry point ─────────
case_c() { # <reaper> <owner-script>
    local reaper="$1" owner="$2" base inst_a inst_b out rc rec
    base="$(mktemp -d "$T/c.XXXXXX")"
    inst_a="$base/gh-runner-a"; inst_b="$base/gh-runner-b"
    mk_install "$inst_a"; mk_install "$inst_b"
    mk_cache "$inst_a" 2; mk_cache "$inst_b" 2
    idle_work "$inst_a"; idle_work "$inst_b"
    mk_ps "$base/ps" "$inst_a" idle
    printf '  4244 %s/bin/Runner.Listener run\n' "$inst_b" >>"$base/ps"
    # ── (1) ABOVE the threshold: NOT FIRED, and no class runs ────────────────────────────────────
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           DISK_REAPER_STATE_DIR="$base/s-low" \
           DISK_REAPER_RUNNER_CACHE_GLOBS="$base/gh-runner-*" \
           DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS="$base/no-shared" \
           DISK_REAPER_RUNNER_CACHE_MIN_MB=1 \
           DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB=1 \
           RUNNER_CACHE_REAPER="$owner" \
           bash "$reaper" --apply --size-trigger 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'C1 rc=%s\n%s\n' "$rc" "$out" >&2
    rec="$(cat "$base/s-low/disk-reaper-cache.status" 2>/dev/null)"
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "above the threshold the pass exits 0 (rc=$rc)"
    case_check "$(grep -qF 'size-trigger NOT fired' <<<"$out" && echo 0 || echo 1)" \
               "it says the trigger did not fire"
    case_check "$(grep -qE 'size-trigger NOT fired.*free=.*threshold_mb=1' <<<"$out" && echo 0 || echo 1)" \
               "and prints the READING it used (free=… threshold_mb=1) — a gate that acts without the number it read is a wish (#2344)"
    case_check "$(grep -qF 'verdict_runner_cache=not-run' <<<"$rec" && echo 0 || echo 1)" \
               "and the record says the class did NOT run (not-run), never a measured zero"
    case_check "$([ -d "$inst_a/.cache" ] && echo 0 || echo 1)" "nothing was reclaimed while above the threshold"
    # ── (2) BELOW the threshold: FIRES, and the per-pass CAP stops it after one install ─────────
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           DISK_REAPER_STATE_DIR="$base/s-high" \
           DISK_REAPER_RUNNER_CACHE_GLOBS="$base/gh-runner-*" \
           DISK_REAPER_RUNNER_CACHE_SHARED_GLOBS="$base/no-shared" \
           DISK_REAPER_RUNNER_CACHE_MIN_MB=1 \
           DISK_REAPER_RUNNER_CACHE_TRIGGER_FREE_MB=999999999 \
           DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB=3 \
           RUNNER_CACHE_REAPER="$owner" \
           bash "$reaper" --apply --size-trigger 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'C2 rc=%s\n%s\n' "$rc" "$out" >&2
    rec="$(cat "$base/s-high/disk-reaper-cache.status" 2>/dev/null)"
    case_check "$(grep -qF 'size-trigger FIRED' <<<"$out" && echo 0 || echo 1)" "below the threshold the trigger FIRES"
    case_check "$(grep -qE 'capped=1' <<<"$out" && echo 0 || echo 1)" "and the pass reports that it hit the per-pass cap (capped=1)"
    case_check "$(grep -qF 'reason=pass-cap' <<<"$out" && echo 0 || echo 1)" "the candidate it did not reach is NAMED (reason=pass-cap)"
    case_check "$([ "$(grep -c '^REAPED ' <<<"$out")" = 1 ] && echo 0 || echo 1)" \
               "exactly ONE 2MB cache was reclaimed against a 3MB cap (the second would have exceeded it)"
    case_check "$([ -e "$inst_a/.cache" ] || [ -e "$inst_b/.cache" ] && echo 0 || echo 1)" \
               "the OTHER install's cache SURVIVED the capped pass (the next tick continues)"
    case_check "$(grep -qE 'capped_runner_cache=1' <<<"$rec" && echo 0 || echo 1)" "and the RECORD carries capped_runner_cache=1"
    case_check "$(grep -qF 'freed_mb_runner_cache=' <<<"$rec" && echo 0 || echo 1)" "with the freed figure in the same record"
    return $((CASE_FAIL > 0))
}

# ── D: an UNREADABLE census removes NOTHING and fails closed ─────────────────────────────────────
case_d() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/d.XXXXXX")"
    inst="$base/gh-runner-d"
    mk_install "$inst"; mk_cache "$inst" 2
    printf 'old\n' >"$inst/_work/_temp/step.sh"; age_path "$inst/_work/_temp/step.sh" 9
    idle_work "$inst"
    out="$(REAP_RC_PS_BIN=/nonexistent/ps \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_SCRATCH_DAYS=7 REAP_RC_LOG_DAYS=7 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "an unreadable process census FAILS CLOSED (rc=$rc, want 3)"
    case_check "$(grep -qF 'census=unreadable' <<<"$out" && echo 0 || echo 1)" "and the census state is named (census=unreadable)"
    case_check "$([ -d "$inst/.cache" ] && echo 0 || echo 1)" "NOTHING was removed: the cache is still there"
    case_check "$([ -f "$inst/_work/_temp/step.sh" ] && echo 0 || echo 1)" "and neither was the aged scratch"
    case_check "$(grep -qF 'reason=census-unreadable' <<<"$out" && echo 0 || echo 1)" \
               "the install is KEPT BY NAME with the reason (reason=census-unreadable)"
    return $((CASE_FAIL > 0))
}

# ── F: the probe is RE-ASKED per install — a job that STARTS mid-pass keeps its cache ────────
case_f() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/f.XXXXXX")"
    inst="$base/gh-runner-f"
    mk_install "$inst"; mk_cache "$inst" 2; idle_work "$inst"
    # Call 1 (pass start) sees an IDLE install; every call after sees a Runner.Worker — i.e. a job
    # started while the pass was classifying. ⛔ The difference between the two tables is the ONLY thing
    # that can keep the cache, so a frozen census MUST reap it and this case must redden.
    mk_ps "$base/ps-idle" "$inst" idle
    printf ' 4243 %s/bin.2.338.2/Runner.Worker spawnclient 1 2\n' "$inst" >"$base/ps-live"
    printf '%s\n%s\n' "$base/ps-idle" "$base/ps-live" >"$base/seq"
    rm -f "$base/n"
    out="$(RC_TEST_PS_SEQ="$base/seq" RC_TEST_PS_SEQ_N="$base/n" REAP_RC_PS_BIN="$PS_SEQ_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --min-cache-mb 1 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -d "$inst/.cache" ] && echo 0 || echo 1)" \
               "the cache of an install whose job STARTED mid-pass is NOT removed"
    case_check "$(grep -qF 'reason=toctou:worker-running' <<<"$out" && echo 0 || echo 1)" \
               "and the skip NAMES the re-probe and its witness (reason=toctou:worker-running)"
    return $((CASE_FAIL > 0))
}

# ── G: the SHARED per-box cache root gets the same re-probe (the population's question) ──────
case_g() { # <owner-script>
    local owner="$1" base inst shared out rc
    base="$(mktemp -d "$T/g.XXXXXX")"
    inst="$base/gh-runner-g"; shared="$base/shared/_cache"
    mk_install "$inst"; mk_cache "$inst" 0        # below the size bound: this install is not a candidate
    idle_work "$inst"
    mkdir -p "$shared/pip"; dd if=/dev/zero of="$shared/pip/blob" bs=1M count=2 >/dev/null 2>&1
    mk_ps "$base/ps-idle" "$inst" idle
    printf ' 4243 %s/bin.2.338.2/Runner.Worker spawnclient 1 2\n' "$inst" >"$base/ps-live"
    printf '%s\n%s\n' "$base/ps-idle" "$base/ps-live" >"$base/seq"
    rm -f "$base/n"
    out="$(RC_TEST_PS_SEQ="$base/seq" RC_TEST_PS_SEQ_N="$base/n" REAP_RC_PS_BIN="$PS_SEQ_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$shared" REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -d "$shared/pip" ] && echo 0 || echo 1)" \
               "a SHARED-root entry is NOT emptied when an install starts a job mid-pass"
    case_check "$(grep -qF 'reason=toctou:worker-running' <<<"$out" && echo 0 || echo 1)" \
               "and the skip NAMES the re-probe (no row covered the shared root before this case)"
    return $((CASE_FAIL > 0))
}

# ── H: a re-probe that CANNOT ANSWER keeps the candidate and fails closed ───────────────────
case_h() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/h.XXXXXX")"
    inst="$base/gh-runner-h"
    mk_install "$inst"; mk_cache "$inst" 2; idle_work "$inst"
    mk_ps "$base/ps-idle" "$inst" idle
    printf '%s\n' "$base/ps-idle" >"$base/seq"
    rm -f "$base/n"
    # Call 1 answers; every later call answers NOTHING — the probe that can no longer prove anything.
    out="$(RC_TEST_PS_FAIL_AFTER=1 RC_TEST_PS_SEQ="$base/seq" RC_TEST_PS_SEQ_N="$base/n" \
           REAP_RC_PS_BIN="$PS_SEQ_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --min-cache-mb 1 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "a re-probe that cannot answer FAILS CLOSED (rc=$rc, want 3)"
    case_check "$([ -d "$inst/.cache" ] && echo 0 || echo 1)" "and the candidate is KEPT, not removed on a stale reading"
    case_check "$(grep -qF 'reason=toctou-census-unreadable' <<<"$out" && echo 0 || echo 1)" \
               "the arm is REACHABLE and named (reason=toctou-census-unreadable) — it was dead code before"
    return $((CASE_FAIL > 0))
}

# ── I: a candidate BIGGER than the whole cap is still taken (the inert-enforcer shape) ──────────
# ⛔ THE TWO INSTALLS ARE NOT ORDERED ON PURPOSE: `compgen -G` returns matches in filesystem order, not
# lexical order, so an assertion that names WHICH one went first is a flake. The property is
# order-independent in both directions — the oversized cache must be GONE either way, and pre-fix it
# survives either way (refused as `0 + 5 > 3` when it is first; refused after the small one eats the
# cap when it is second). That is what makes this row redden on the pre-fix code deterministically.
case_i() { # <owner-script>
    local owner="$1" base big small out rc
    base="$(mktemp -d "$T/i.XXXXXX")"
    big="$base/gh-runner-big"; small="$base/gh-runner-small"
    mk_install "$big"; mk_install "$small"
    mk_cache "$big" 5; mk_cache "$small" 2
    idle_work "$big"; idle_work "$small"
    mk_ps "$base/ps" "$big" idle
    printf '  4244 %s/bin/Runner.Listener run\n' "$small" >>"$base/ps"
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 3 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(grep -qF "REAPED $big/.cache" <<<"$out" && echo 0 || echo 1)" \
               "a 5MB cache against a 3MB cap IS reclaimed — NEVER refused on every tick (the measured 21-50GB population against the 20GB default)"
    case_check "$([ ! -e "$big/.cache" ] && echo 0 || echo 1)" "and it is really gone, not merely reported"
    # ⛔ THE "the cap still bounds the pass" ROW THAT USED TO SIT HERE IS GONE (#4169 review, P3). It was
    # `[ "$(grep -c '^REAPED ' <<<"$out")" -le 2 ]` over a fixture with exactly TWO candidates — true on
    # the pre-fix owner and under every mutant in this file, i.e. a row that READS as coverage of the cap
    # while asserting nothing (agent-infra#3442 rule 3). It cannot simply be given a third candidate
    # either: the oversized-admission property this case DOES pin requires the big cache to be reached
    # while less than the cap has been freed, so a small candidate ordered before it can consume the cap
    # and defer it — the two properties are not simultaneously assertable on one fixture, and `compgen`
    # decides the order. The cap's real bound is covered by `case_c`(2) ("exactly ONE 2MB cache was
    # reclaimed against a 3MB cap"), whose `MUT_C2` reddens it.
    return $((CASE_FAIL > 0))
}

# ── J: the REAP_RC_LOG seam is HONOURED (the entry point exports it on its fallback path) ──────
# ⛔ An exported seam the owner ignores reads as a seam that does not exist, and on the state-dir
# fallback path — a box with a FULL DISK, i.e. exactly when this class matters — the log then lands in
# `$HOME` instead of the fallback state dir. The sibling owners honour `REAP_RW_LOG`/`REAP_AW_LOG`; the
# three must not disagree about the same fact.
case_j() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/j.XXXXXX")"
    inst="$base/gh-runner-j"
    mk_install "$inst"; mk_cache "$inst" 0; idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" \
           REAP_RC_STATE_DIR="$base/state" REAP_RC_LOG="$base/pinned/own.log" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -f "$base/pinned/own.log" ] && echo 0 || echo 1)" \
               "REAP_RC_LOG is HONOURED: the pass log landed at the pinned path"
    case_check "$(grep -qF 'SUMMARY' "$base/pinned/own.log" 2>/dev/null && echo 0 || echo 1)" \
               "and it carries the SUMMARY (the durable artifact, not an empty file)"
    case_check "$([ ! -e "$base/state/runner-cache-reap.log" ] && echo 0 || echo 1)" \
               "while the default path was NOT used (the seam is not merely ignored)"
    return $((CASE_FAIL > 0))
}

# ── K: an EXPLICIT glob that matched directories but NO INSTALL is a REFUSAL, not a measured zero ──
# ⛔ This is the blocking finding from the #4169 review. The refusal gate asked "did any pattern match a
# DIRECTORY", so a seam that matched a tree carrying no `bin/Runner.Listener` (a broken install, a
# `gh-runner-*` leftover, a seam one component short) passed it, fell through to "measured empty
# population", and exited 0 with `census=ok installs=0` — the record then read `verdict=ok` over the
# sink the class exists to free. Both shapes of "matched no install" now refuse with `census=no-roots`,
# which the entry point already maps to `misconfigured`.
# Mutant: the `if [ "$RC_EXPLICIT" = 1 ]; then` refusal gate -> `if false; then`.
case_k() { # <owner-script>
    local owner="$1" base out rc
    base="$(mktemp -d "$T/k.XXXXXX")"
    mkdir -p "$base/gh-runner-broken/bin" "$base/gh-runner-broken/.cache/pip"
    dd if=/dev/zero of="$base/gh-runner-broken/.cache/pip/blob" bs=1M count=2 >/dev/null 2>&1
    mk_ps "$base/ps" "$base/gh-runner-broken" idle
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" \
               "a matched directory carrying NO install marker FAILS CLOSED (rc=$rc, want 3) — it used to exit 0 with census=ok"
    case_check "$(grep -qF 'census=no-roots' <<<"$out" && echo 0 || echo 1)" \
               "and publishes census=no-roots (the state the entry point maps to misconfigured)"
    case_check "$(grep -qE 'matched [0-9]+ director(y|ies) \[' <<<"$out" && echo 0 || echo 1)" \
               "the refusal NAMES what it matched and why it is not an install"
    case_check "$(grep -qF 'bin/Runner.Listener' <<<"$out" && echo 0 || echo 1)" \
               "and names the marker the directory is missing"
    case_check "$(grep -qF 'NONE carries the install marker' <<<"$out" && grep -qF 'REAP_RC_GLOBS' <<<"$out" && echo 0 || echo 1)" \
               "pointing at the seam, not at the box"
    case_check "$([ -d "$base/gh-runner-broken/.cache/pip" ] && echo 0 || echo 1)" "nothing was removed"
    return $((CASE_FAIL > 0))
}

# ── L: a SHARED root that IS — or CONTAINS — an install is REFUSED before any delete ─────────────
# ⛔ The shared root is decided by a GLOB, so the one-token error it invites (`$RUNNER_ROOT` instead of
# `$RUNNER_ROOT/_cache`) is a delete surface over the runner INSTALL tree — and the liveness gate does
# not save it, because a runner between jobs is idle BY DESIGN. Two `stat`s, and a refusal that ends the
# pass (rc 3, `census=refused`) instead of a partial sweep.
# Mutant: the root-is-an-install guard -> `if false; then`.
case_l() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/l.XXXXXX")"
    inst="$base/gh-runner-l"
    # ⛔ THE INSTALL ARM IS GIVEN NOTHING TO DO, DELIBERATELY. The install is a legitimate target of
    # `REAP_RC_GLOBS` in this fixture, so a cache above the size bound — or an aged scratch entry — is
    # reaped by the INSTALL arm, correctly, and this case's "nothing was deleted" rows would then be
    # describing the wrong arm. Worse, the pre-fix suite passed those rows for a FALSE reason: writing
    # `aged.sh` into `_work/_temp` bumped the SINK's mtime, the install read `busy-work`, and nothing was
    # swept because of the P1 self-poisoning bug rather than because of the refusal under test.
    mk_install "$inst"; mk_cache "$inst" 0; idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    # The seam names the INSTALL itself (the one-token error) as the shared cache root.
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$inst" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "a shared root that IS an install FAILS CLOSED (rc=$rc, want 3)"
    case_check "$(grep -qF "REFUSED $inst reason=shared-root-is-an-install" <<<"$out" && echo 0 || echo 1)" \
               "and it is REFUSED BY NAME with the reason (REFUSED … reason=shared-root-is-an-install)"
    case_check "$(grep -qF 'census=refused' <<<"$out" && echo 0 || echo 1)" \
               "the pass publishes census=refused (a state distinct from an abstention)"
    case_check "$([ -f "$inst/bin/Runner.Listener" ] && echo 0 || echo 1)" \
               "the install's MARKER survived (the pass never entered its entries)"
    case_check "$(grep -qF 'reaped=0' <<<"$out" && echo 0 || echo 1)" \
               "and NOTHING at all was removed by any arm in that pass (reaped=0) — the refusal is not a partial sweep"
    case_check "$(grep -qF 'refused=1' <<<"$out" && echo 0 || echo 1)" "the count is printed (refused=1), not implied"
    return $((CASE_FAIL > 0))
}

# ── L2: a shared root that CONTAINS an install (the parent — the exact one-token error) ─────────
# Mutant: the contains-an-install guard -> `if false; then`.
case_l2() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/l2.XXXXXX")"
    inst="$base/gh-runner-l2/inner"
    mk_install "$inst"; idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*/inner" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/gh-runner-l2" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "a shared root that CONTAINS an install FAILS CLOSED (rc=$rc, want 3)"
    case_check "$(grep -qF 'reason=shared-root-contains-an-install' <<<"$out" && echo 0 || echo 1)" \
               "and names the reason (reason=shared-root-contains-an-install) with the entry it found"
    case_check "$([ -f "$inst/bin/Runner.Listener" ] && echo 0 || echo 1)" "the install underneath is INTACT"
    return $((CASE_FAIL > 0))
}

# ── M: cache_mb is the CLASS'S total, so it includes the shared root ────────────────────────────
# ⛔ The layout the durable half creates: every write goes to `XDG_CACHE_HOME` (the shared root), the
# per-install `.cache` dirs stay empty. The reading then reported `cache_mb=0` beside a non-zero
# `freed_mb` in the same record — a number contradicting itself in a class whose rule is "the numbers
# are printed, not implied".
# Mutant: the shared-root accumulate -> removed (the marker comment is what makes this surgical).
case_m() { # <owner-script>
    local owner="$1" base inst shared out rc
    base="$(mktemp -d "$T/m.XXXXXX")"
    inst="$base/gh-runner-m"; shared="$base/shared/_cache"
    mk_install "$inst"; mk_cache "$inst" 0; idle_work "$inst"
    mkdir -p "$shared/pip"; dd if=/dev/zero of="$shared/pip/blob" bs=1M count=3 >/dev/null 2>&1
    mk_ps "$base/ps" "$inst" idle
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$shared" REAP_RC_MIN_CACHE_MB=1000 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(grep -qE 'cache_mb=[1-9][0-9]*' <<<"$(grep -F 'SUMMARY class=runner-cache' <<<"$out")" && echo 0 || echo 1)" \
               "cache_mb counts the SHARED root the durable half creates (it read 0 while the bytes were here)"
    case_check "$(grep -qE 'INSTALL .*cache_mb=0 ' <<<"$out" && echo 0 || echo 1)" \
               "while the per-install cache really is empty in the same pass — the two readings are not the same number by accident"
    return $((CASE_FAIL > 0))
}

# ── N: the listener's CURRENT `_diag` log is KEPT; the aged closed ones are still reaped ─────────
# ⛔ `_diag/Runner_<ts>-utc.log` is held OPEN by the listener, so unlinking it reclaims ~0 bytes while
# the `du` taken before the delete credits FREED_MB for bytes no `df` will show — and the box loses the
# diagnostics for the next failure.
# Mutant: the newest-log keep -> `if false; then`.
case_n() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/n.XXXXXX")"
    inst="$base/gh-runner-n"
    mk_install "$inst"; mk_cache "$inst" 0; idle_work "$inst"
    printf 'older\n' >"$inst/_diag/Runner_20200101-utc.log"; age_path "$inst/_diag/Runner_20200101-utc.log" 20
    printf 'current\n' >"$inst/_diag/Runner_20200102-utc.log"; age_path "$inst/_diag/Runner_20200102-utc.log" 9
    # Both are AGED (past REAP_RC_LOG_DAYS=7); only the NEWEST is the listener's open one.
    mk_ps "$base/ps" "$inst" idle
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_LOG_DAYS=7 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -f "$inst/_diag/Runner_20200102-utc.log" ] && echo 0 || echo 1)" \
               "the NEWEST aged log is KEPT (a live listener holds it open: unlinking it frees no bytes)"
    case_check "$(grep -qF 'reason=newest-log' <<<"$out" && echo 0 || echo 1)" "and it is named (reason=newest-log)"
    case_check "$([ ! -f "$inst/_diag/Runner_20200101-utc.log" ] && echo 0 || echo 1)" \
               "while an OLDER aged log in the same install WAS reaped (the age bound still binds)"
    return $((CASE_FAIL > 0))
}

# ── O: the `_work` freshness witness is ARGV-INDEPENDENT ────────────────────────────────────────
# ⛔ It used to be gated BEHIND a literal `$inst/bin/Runner.Listener` / `$inst/run.sh` argv match, so an
# install whose listener argv is `./run.sh` (or a canonicalised path, or a renamed run.sh) fell to
# `no-listener` and had its cache reaped while a job was running. The witness is now asked first.
# Mutant: the `_work` freshness gate -> `if false; then`.
case_o() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/o.XXXXXX")"
    inst="$base/gh-runner-o"
    mk_install "$inst"; mk_cache "$inst" 2
    # A JOB JUST STARTED: it WRITES INTO `_work/_temp`, which is what a running job does (and what the
    # witness must read). ⛔ NOT `_temp`'s OWN mtime: that is the directory this class deletes into, so
    # reading it is the self-poisoning `case_s` pins (#4169 review, P1).
    printf 'jobstep\n' >"$inst/_work/_temp/current-step.sh"
    printf '  4242 ./run.sh --startuptype service\n' >"$base/ps"           # argv the literal match misses
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -d "$inst/.cache" ] && echo 0 || echo 1)" \
               'a FRESH `_work` keeps the cache even when the listener argv does not match the literal (argv-independent witness)'
    case_check "$(grep -qF 'reason=skipped-live:busy-work' <<<"$out" && echo 0 || echo 1)" \
               "and the skip names THAT witness (reason=skipped-live:busy-work)"
    case_check "$(grep -qF 'live=yes' <<<"$out" && echo 0 || echo 1)" "the installation reading says live=yes"
    return $((CASE_FAIL > 0))
}

# ── P: the SHARED root's default comes from the LAYOUT, not from this process' env ────────────
# ⛔ THE FALSIFIED CLAIM (#4169 review, BLOCKING). The default derived `${RUNNER_ROOT:-…}/_cache`
# from the reaper's OWN environment, and NEITHER scheduled artifact renders `RUNNER_ROOT` — so on the
# documented `RUNNER_ROOT=/opt` layout (the cells' real shape: installs at `/opt/gh-runner-*`, cache at
# `/opt/_cache`) the reaper derived `/tmp/actions-runner/_cache`, matched nothing, and reported `ok` while
# the pool filled a directory no glob covered. The fixture below is that layout, with `RUNNER_ROOT`
# UNSET — the derivation must not need it.
# Mutant: the derived candidate -> removed.
case_p() { # <owner-script>
    local owner="$1" base root inst shared out rc pool_root
    base="$(mktemp -d "$T/p.XXXXXX")"
    root="$base/opt"
    inst="$root/gh-runner-x64"; shared="$root/_cache"
    mk_install "$inst"; mk_cache "$inst" 0; idle_work "$inst"
    mkdir -p "$shared/pip"; dd if=/dev/zero of="$shared/pip/blob" bs=1M count=3 >/dev/null 2>&1
    mk_ps "$base/ps" "$inst" idle
    # ⛔ NO `REAP_RC_SHARED_GLOBS` OVERRIDE and NO `RUNNER_ROOT`: only the derivation can find `$shared`.
    out="$(cd "$base" && RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$root/gh-runner-*" REAP_RC_EXPLICIT=1 \
           env -u RUNNER_ROOT -u RUNNER_CACHE_ROOT -u REAP_RC_SHARED_GLOBS \
           REAP_RC_MIN_CACHE_MB=1 REAP_RC_SHARED_TRIGGER_FREE_MB=0 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ ! -e "$shared/pip" ] && echo 0 || echo 1)" \
               "the pool's cache root beside the installs IS swept with no RUNNER_ROOT and no shared-glob override"
    case_check "$(grep -qF "shared_root=derived (" <<<"$out" && grep -qF "$shared" <<<"$out" && echo 0 || echo 1)" \
               "and the pass NAMES the derived candidate it reached (shared_root=derived …)"
    # ⛔ THE CROSS-TOOL PIN the earlier round admitted it did not have: the pool's OWN expression, read
    # from the pool, resolves to the directory this case just swept. A change to either tool's layout
    # reddens here instead of silently re-opening the sink.
    pool_root="$(cd "$HERE" && env -u RUNNER_CACHE_ROOT RUNNER_ROOT="$root" bash -c \
        "$(sed -n 's/^CACHE_ROOT=/CACHE_ROOT=/p' "$HERE/ci_runner_pool.sh" | head -1); printf '%s' \"\$CACHE_ROOT\"" 2>/dev/null)"
    case_check "$([ "$pool_root" = "$shared" ] && echo 0 || echo 1)" \
               "and the POOL's own CACHE_ROOT expression resolves to that same directory (tools=$pool_root layout=$shared)"
    return $((CASE_FAIL > 0))
}

# ── Q: the shared root's liveness gate is NOT VACUOUS when no install was discovered ───────────
# ⛔ `any_live_now` walks `$INSTALL_DIRS`; with an EMPTY population it returns "not live" having read
# nothing, and the shared root was emptied on the authority of a question nobody asked. If the process
# census carries a listener/worker that no discovered install accounts for, an install lives OUTSIDE the
# globs and may be reading that root right now: liveness is UNKNOWN, nothing is removed, rc 3.
# Mutant: the population witness -> removed.
case_q() { # <owner-script>
    local owner="$1" base shared out rc
    base="$(mktemp -d "$T/q.XXXXXX")"
    shared="$base/shared/_cache"
    mkdir -p "$shared/pip"; dd if=/dev/zero of="$shared/pip/blob" bs=1M count=2 >/dev/null 2>&1
    # A runner process for an install that this pass's glob does NOT match (it lives elsewhere).
    printf '  4242 %s/elsewhere/gh-runner-z/bin/Runner.Listener run\n' "$base" >"$base/ps"
    printf '  4243 %s/elsewhere/gh-runner-z/bin/Runner.Worker spawnclient 1 2\n' "$base" >>"$base/ps"
    # Zero installs WITHOUT the explicit-seam refusal (`REAP_RC_EXPLICIT=0` is the documented way to say
    # "these globs are the defaults, a measured-empty box is not a refusal").
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=0 \
           REAP_RC_SHARED_GLOBS="$shared" REAP_RC_SHARED_TRIGGER_FREE_MB=0 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ -d "$shared/pip" ] && echo 0 || echo 1)" \
               "with ZERO installs discovered and a runner process nobody accounts for, the SHARED root is UNTOUCHED"
    case_check "$(grep -qF "KEPT   $shared reason=unattributed-runner-process" <<<"$out" && echo 0 || echo 1)" \
               "and it is KEPT BY NAME (reason=unattributed-runner-process), not silently"
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" \
               "the pass FAILS CLOSED (rc=$rc, want 3) — an empty population is not proof of idleness"
    return $((CASE_FAIL > 0))
}

# ── R: the SHARED root is PRESSURE-gated, not reaped on every tick ─────────────────────────────
# ⛔ #4169 review, P3: it had no size bound of its own and the HOURLY pass ran no free-space gate, so a
# box with hundreds of GB free had its warm machine-wide cache emptied every hour and every job
# re-downloaded the same packages. Both directions plus the unmeasurable arm, with a `df` STUB so the
# reading is a fixture and not this host's disk.
# Mutant: the free-space gate -> removed.
case_r() { # <owner-script>
    local owner="$1" base shared out rc df_stub
    base="$(mktemp -d "$T/r.XXXXXX")"
    shared="$base/shared/_cache"
    mk_ps "$base/ps" "$base/gh-runner-r" idle
    df_stub="$base/df-stub"
    cat >"$df_stub" <<'STUB'
#!/bin/sh
case "${RC_TEST_DF_MODE:-ok}" in
    fail) exit 1 ;;
esac
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fixture %s 0 %s 0%% /\n' 999999 "$(( ${RC_TEST_DF_FREE_MB:-0} * 1024 ))"
STUB
    chmod +x "$df_stub"
    mk_install "$base/gh-runner-r"; mk_cache "$base/gh-runner-r" 0; idle_work "$base/gh-runner-r"
    run_df() { # <free-mb> <mode> — one fresh fixture + one pass, prints the owner output
        rm -rf "$shared"; mkdir -p "$shared/pip"
        dd if=/dev/zero of="$shared/pip/blob" bs=1M count=2 >/dev/null 2>&1
        RC_TEST_DF_FREE_MB="$1" RC_TEST_DF_MODE="$2" REAP_RC_DF_BIN="$df_stub" \
        RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
        REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
        REAP_RC_SHARED_GLOBS="$shared" REAP_RC_SHARED_TRIGGER_FREE_MB=40960 \
        REAP_RC_MIN_CACHE_MB=1 REAP_RC_STATE_DIR="$base/state" \
        bash "$owner" --apply 2>&1
    }
    # (1) ABOVE the trigger: a healthy box keeps its warm cache.
    out="$(run_df 200000 ok)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'R1 rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "above the trigger the pass exits 0 (rc=$rc)"
    case_check "$([ -d "$shared/pip" ] && echo 0 || echo 1)" \
               "a WARM shared cache on a box with 200 GB free is KEPT (the hourly pass is not a cache evictor)"
    case_check "$(grep -qF 'reason=shared-free-above-trigger' <<<"$out" && echo 0 || echo 1)" \
               "and the keep NAMES the reading and the threshold (reason=shared-free-above-trigger)"
    # (2) BELOW the trigger: the frequent pass's case, reaped.
    out="$(run_df 1000 ok)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'R2 rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ ! -e "$shared/pip" ] && echo 0 || echo 1)" \
               "BELOW the trigger the shared root IS reaped (the pressure gate is not an inert enforcer)"
    # (3) THE PROBE CANNOT ANSWER: keep it and fail closed — never "unknown" read as "safe to delete".
    out="$(run_df 1000 fail)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'R3 rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ -d "$shared/pip" ] && echo 0 || echo 1)" \
               'a df that cannot answer KEEPS the root (an unanswerable gate is not a delete permission)'
    case_check "$(grep -qF 'reason=free-unmeasurable' <<<"$out" && echo 0 || echo 1)" \
               "and it is named (reason=free-unmeasurable)"
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "and the pass fails closed (rc=$rc, want 3)"
    return $((CASE_FAIL > 0))
}

# ── S: the class never poisons the witness it proves IDLENESS with (#4169 review, P1) ─────────
# ⛔ THE DEFECT THIS PINS: `_work/_temp` is a DIRECT CHILD of `_work`, and `rm` of an entry inside it
# sets `_temp`'s OWN mtime to now. While the witness read the SINK'S OWN mtime, the class's first scratch
# delete made its own pass look like a running job: scratch entry #2 was skipped `toctou:busy-work`, the
# `_diag` arm after it was skipped too, and the poisoned mtime OUTLIVED the pass — the next tick (10 min
# against a 900 s window) reported a job that never ran and skipped that install's `.cache` whole. So the
# fixture below is the normal state on the boxes #4168 measured (leftover aged `_temp` entries): TWO aged
# scratch entries and TWO aged logs, all reclaimable, in ONE pass.
# Mutant: the witness stops descending into the sink (MUT_S), i.e. it reads `_temp`'s own mtime again.
case_s() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/s.XXXXXX")"
    inst="$base/gh-runner-s"
    mk_install "$inst"; mk_cache "$inst" 0
    printf 'young\n' >"$inst/_work/_temp/young-step.sh"; age_path "$inst/_work/_temp/young-step.sh" 1
    printf 'old one\n' >"$inst/_work/_temp/old-1.sh"; age_path "$inst/_work/_temp/old-1.sh" 9
    printf 'old two\n' >"$inst/_work/_temp/old-2.sh"; age_path "$inst/_work/_temp/old-2.sh" 9
    printf 'older\n' >"$inst/_diag/Runner_20200101-utc.log"; age_path "$inst/_diag/Runner_20200101-utc.log" 20
    printf 'current\n' >"$inst/_diag/Runner_20200102-utc.log"; age_path "$inst/_diag/Runner_20200102-utc.log" 9
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --scratch-days 7 --log-days 7)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ ! -f "$inst/_work/_temp/old-1.sh" ] && echo 0 || echo 1)" \
               "the FIRST aged scratch entry is reaped"
    case_check "$([ ! -f "$inst/_work/_temp/old-2.sh" ] && echo 0 || echo 1)" \
               'the SECOND aged scratch entry is reaped IN THE SAME PASS (removing the first must not look like a job)'
    case_check "$([ ! -f "$inst/_diag/Runner_20200101-utc.log" ] && echo 0 || echo 1)" \
               'and the `_diag` arm still runs after a scratch delete (it was skipped too)'
    case_check "$([ -f "$inst/_diag/Runner_20200102-utc.log" ] && echo 0 || echo 1)" \
               "while the listener's CURRENT log is still kept (the age policy is unchanged)"
    case_check "$([ -f "$inst/_work/_temp/young-step.sh" ] && echo 0 || echo 1)" \
               "and young scratch is still kept (the age gate still binds)"
    case_check "$(grep -qF 'reason=toctou:busy-work' <<<"$out" && echo 1 || echo 0)" \
               'the pass NEVER claims a job is running when none is (no reason=toctou:busy-work)'
    return $((CASE_FAIL > 0))
}

# ── T: the per-install `.cache` is PRESSURE-gated on ITS OWN filesystem (#4169 review, P2) ─────
# ⛔ The entry point's `--size-trigger` fires when ANY filesystem its glob PREFIXES resolve to is low,
# and those prefixes include `/tmp` and `$HOME`. On a box whose `/tmp` is a small tmpfs it fired the pass
# every 10 minutes while the RUNNERS' filesystem held hundreds of GB free — and the pass then flushed
# every idle install's warm cache, because the install arm had no free-space condition at all (only the
# shared root did). Three directions plus the unmeasurable arm, with a `df` STUB so the reading is a
# fixture and not this host's disk.
# Mutant: the install-arm gate removed (MUT_T).
case_t() { # <owner-script>
    local owner="$1" base inst out rc df_stub
    base="$(mktemp -d "$T/t.XXXXXX")"
    inst="$base/gh-runner-t"
    df_stub="$base/df-stub"
    cat >"$df_stub" <<'STUB'
#!/bin/sh
case "${RC_TEST_DF_MODE:-ok}" in
    fail) exit 1 ;;
esac
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fixture %s 0 %s 0%% /\n' 999999 "$(( ${RC_TEST_DF_FREE_MB:-0} * 1024 ))"
STUB
    chmod +x "$df_stub"
    mk_install "$inst"; idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    run_t() { # <free-mb> <mode> — one FRESH 2MB cache + one pass, prints the owner output
        rm -rf "$inst/.cache"; mk_cache "$inst" 2
        RC_TEST_DF_FREE_MB="$1" RC_TEST_DF_MODE="$2" REAP_RC_DF_BIN="$df_stub" \
        RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
        REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
        REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_INSTALL_TRIGGER_FREE_MB=40960 \
        REAP_RC_MIN_CACHE_MB=1 REAP_RC_STATE_DIR="$base/state" \
        bash "$owner" --apply 2>&1
    }
    # (1) ABOVE the trigger: the install's filesystem does not need the bytes — keep the warm cache.
    out="$(run_t 200000 ok)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'T1 rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "above the trigger the pass exits 0 (rc=$rc)"
    case_check "$([ -e "$inst/.cache/pip/blob" ] && echo 0 || echo 1)" \
               'a WARM per-install cache on a filesystem with 200 GB free is KEPT (the trigger firing is not a delete licence)'
    case_check "$(grep -qF 'reason=install-free-above-trigger' <<<"$out" && echo 0 || echo 1)" \
               'and the keep NAMES its own filesystem reading (reason=install-free-above-trigger)'
    # (2) BELOW the trigger: this filesystem needs the space, so the idle cache goes.
    out="$(run_t 1000 ok)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'T2 rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ ! -e "$inst/.cache" ] && echo 0 || echo 1)" \
               'BELOW the trigger the install cache IS reaped (the gate is not an inert enforcer)'
    # (3) THE PROBE CANNOT ANSWER: keep it and fail closed.
    out="$(run_t 1000 fail)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'T3 rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ -e "$inst/.cache/pip/blob" ] && echo 0 || echo 1)" \
               'a df that cannot answer KEEPS the install cache (an unanswerable gate is not a delete permission)'
    case_check "$(grep -qF 'reason=install-free-unmeasurable' <<<"$out" && echo 0 || echo 1)" \
               'and it is named (reason=install-free-unmeasurable)'
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "and the pass fails closed (rc=$rc, want 3)"
    return $((CASE_FAIL > 0))
}

# ── U: a shared re-probe accounts for workers outside the installation list (#4169 review, P3) ──
# An unattributed worker appears after an idle, known installation was checked.
case_u() { # <owner-script>
    local owner="$1" base shared out rc df_stub
    base="$(mktemp -d "$T/u.XXXXXX")"
    shared="$base/shared/_cache"
    mkdir -p "$shared/pip"; dd if=/dev/zero of="$shared/pip/blob" bs=1M count=2 >/dev/null 2>&1
    # TWO census answers: (1) no runner process at all — a real proof of idleness for the Q gate;
    # (2) a Runner.Worker for an install this pass's globs do NOT match, appearing mid-pass.
    printf '  1 /usr/bin/init\n' >"$base/ps1"
    printf '  4243 %s/elsewhere/gh-runner-z/bin/Runner.Worker spawnclient 1 2\n' "$base" >"$base/ps2"
    printf '%s\n%s\n' "$base/ps1" "$base/ps2" >"$base/ps-seq"
    df_stub="$base/df-stub"
    cat >"$df_stub" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fixture %s 0 %s 0%% /\n' 999999 "$(( ${RC_TEST_DF_FREE_MB:-1000} * 1024 ))"
STUB
    chmod +x "$df_stub"
    mk_install "$base/gh-runner-known"
    out="$(RC_TEST_DF_FREE_MB=1000 REAP_RC_DF_BIN="$df_stub" \
           RC_TEST_PS_SEQ="$base/ps-seq" RC_TEST_PS_SEQ_N="$base/ps-n" REAP_RC_PS_BIN="$PS_SEQ_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=0 \
           REAP_RC_SHARED_GLOBS="$shared" REAP_RC_SHARED_TRIGGER_FREE_MB=40960 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'U rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ -d "$shared/pip" ] && echo 0 || echo 1)" \
               "a new unattributed worker protects a shared root alongside known installs"
    case_check "$(grep -qF 'reason=toctou:unattributed-runner-process' <<<"$out" && echo 0 || echo 1)" \
               "and the keep NAMES the fresh census witness (reason=toctou:unattributed-runner-process)"
    case_check "$(grep -qF 'installs=1' <<<"$out" && echo 0 || echo 1)" \
               "and the pass really had a known install alongside the unassigned worker"
    return $((CASE_FAIL > 0))
}

# ── V: THE REMOVAL IS A RENAME, THEN A DELETE (#4169 review, P2) ───────────────────────────────
# ⛔ THE DEFECT THIS PINS: `census_refresh` → liveness probe → `rm -rf` is a check-then-act whose window
# is the WHOLE recursive delete (`REAP_RC_DU_TIMEOUT=120` already concedes minutes on a 21–50 GB tree).
# A listener that picks up a job one second after the probe reads a half-deleted `.cache` for the rest
# of the free — the failing job the class exists to prevent. The candidate is therefore `mv`d to
# `<path>.reaping.<pid>` FIRST (one syscall, so the probe only has to be correct up to it) and the
# renamed tree is freed afterwards.
# Mutant: `mv_path` neutered — the rename is what makes the path stop existing, so nothing is removed
# and the entry is reported `quarantine-failed` (rc 4). That is the assertion's only discriminator.
case_v() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/v.XXXXXX")"
    inst="$base/gh-runner-v"
    mk_install "$inst"; mk_cache "$inst" 2; idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'V rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ ! -e "$inst/.cache" ] && echo 0 || echo 1)" "the idle cache is reclaimed"
    case_check "$(grep -qF "REAPED $inst/.cache how=rm-quarantined" <<<"$out" && echo 0 || echo 1)" \
               "and the record says HOW (how=rm-quarantined: renamed out of a live job's reach, then freed)"
    # ⛔ NO QUARANTINE MAY SURVIVE A SUCCESSFUL FREE: a leftover `.reaping.` tree is bytes nothing in
    # this class matches again, i.e. a leak created by the very fix that closes the window.
    case_check "$( [ -z "$(compgen -G "$inst/.cache.reaping.*" 2>/dev/null)" ] && echo 0 || echo 1)" \
               "the quarantined name does not survive a successful free (no '.reaping.' leftover)"
    return $((CASE_FAIL > 0))
}

# ── W: AN UNSIZED CANDIDATE CLAIMS THE WHOLE CAP (#4169 review, P3) ─────────────────────────────
# ⛔ THE DEFECT THIS PINS: `cap_reached "${size%%[!0-9]*}"` collapsed every `?` (a `du` that timed out
# on a 40–50 GB tree) to `pending=0`, so such a pass was UNCAPPED while its record still printed
# `max_mb=` and the docs promised the cap stops a pass that fires 144×/day. The `du` stub below fails
# for every path, which is exactly the shape of a timed-out probe.
# Mutant: the `?` -> `MAX_MB` claim removed — both caches are then reaped against a 1MB cap.
case_w() { # <owner-script>
    local owner="$1" base a b out rc du_stub
    base="$(mktemp -d "$T/w.XXXXXX")"
    a="$base/gh-runner-w1"; b="$base/gh-runner-w2"
    mk_install "$a"; mk_install "$b"
    mk_cache "$a" 2; mk_cache "$b" 2
    idle_work "$a"; idle_work "$b"
    mk_ps "$base/ps" "$a" idle
    du_stub="$base/du-stub"
    printf '#!/bin/sh\nexit 1\n' >"$du_stub"; chmod +x "$du_stub"
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" REAP_RC_DU_BIN="$du_stub" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" \
           REAP_RC_MIN_CACHE_MB=1 REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 1 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'W rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$( [ "$(grep -c '^REAPED ' <<<"$out")" = 1 ] && echo 0 || echo 1)" \
               "an UNSIZED candidate claims the whole cap: exactly ONE is reaped against --max-mb 1"
    case_check "$(grep -qE 'capped=1' <<<"$out" && echo 0 || echo 1)" "and the pass reports capped=1"
    case_check "$(grep -qF 'reason=pass-cap' <<<"$out" && echo 0 || echo 1)" \
               "the candidate it did not reach is NAMED (reason=pass-cap)"
    case_check "$(grep -qE 'freed_mb=0 ' <<<"$out" && echo 0 || echo 1)" \
               "and freed_mb stays a MEASURED number: an unmeasured tree credits nothing to it"
    return $((CASE_FAIL > 0))
}

# ── X: A SYMLINKED `.cache` IS A POLICY KEEP, NOT AN ABSTENTION (#4169 review, P3) ──────────────
# ⛔ THE DEFECT THIS PINS: a symlinked `.cache` — the ordinary operator remedy for a small root volume
# — was counted `unmeasurable`, and ANY unmeasurable forces rc 3, so the hourly reaper reddened on a
# healthy box FOREVER with no seam to accept the layout. Nothing is unknown: the class never follows a
# symlink in a delete path, and the line names the entry.
# Mutant: the symlink arm deleted — the link is then a reap candidate and the operator's link is
# destroyed (the class deletes the LINK, which is harmless to the target but is still not its to take).
case_x() { # <owner-script>
    local owner="$1" base inst target out rc
    base="$(mktemp -d "$T/x.XXXXXX")"
    inst="$base/gh-runner-x"; target="$base/big-disk-cache"
    mk_install "$inst"; idle_work "$inst"
    mkdir -p "$target/pip"; dd if=/dev/zero of="$target/pip/blob" bs=1M count=2 >/dev/null 2>&1
    ln -s "$target" "$inst/.cache"
    mk_ps "$base/ps" "$inst" idle
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'X rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" \
               "a symlinked cache does NOT fail the pass closed (rc=$rc, want 0 — it used to force 3)"
    case_check "$([ -L "$inst/.cache" ] && echo 0 || echo 1)" "the operator's LINK is untouched"
    case_check "$([ -f "$target/pip/blob" ] && echo 0 || echo 1)" "and so is the tree it points at (never followed in a delete path)"
    case_check "$(grep -qF "KEPT   $inst/.cache reason=symlinked-cache" <<<"$out" && echo 0 || echo 1)" \
               "and it is KEPT BY NAME as the policy decision it is (reason=symlinked-cache)"
    case_check "$(grep -qE 'unmeasurable=0' <<<"$out" && echo 0 || echo 1)" \
               "it is NOT counted unmeasurable (an abstention would drive rc 3)"
    return $((CASE_FAIL > 0))
}

# ── Y: A CACHE THE PRESSURE GATE KEEPS COSTS ONE `df`, NOT A `du` (#4169 review, P3) ─────────────
# ⛔ THE COST THIS PINS: `df` is one syscall, `du` on a 50 GB cache is minutes, and the gate that KEEPS
# an entry does not need its size. The size used to be taken unconditionally at the TOP of
# `sweep_install`, so a `--size-trigger` pass that fired on an unrelated small filesystem paid a `du`
# of every install's cache to decide nothing — while the docs claimed a tick costs one `df`. The `du`
# stub below RECORDS every invocation, so "was it measured?" is an observation and not a reading.
# Mutant: the warm arm measures anyway (the pre-fix shape) — the recorded `du` calls appear.
case_y() { # <owner-script>
    local owner="$1" base inst warm_log cold_log out rc df_stub du_stub
    base="$(mktemp -d "$T/y.XXXXXX")"
    inst="$base/gh-runner-y"
    df_stub="$base/df-stub"; du_stub="$base/du-stub"
    cat >"$df_stub" <<'STUB'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fixture %s 0 %s 0%% /\n' 999999 "$(( ${RC_TEST_DF_FREE_MB:-0} * 1024 ))"
STUB
    chmod +x "$df_stub"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$RC_TEST_DU_LOG"\nprintf "2048\\t%%s\\n" "$2"\n' >"$du_stub"
    chmod +x "$du_stub"
    warm_log="$base/du-warm.log"; cold_log="$base/du-cold.log"
    run_y() { # <free-mb> <du-log>
        rm -rf "$inst/.cache"; mk_cache "$inst" 2
        RC_TEST_DF_FREE_MB="$1" RC_TEST_DU_LOG="$2" \
        REAP_RC_DF_BIN="$df_stub" REAP_RC_DU_BIN="$du_stub" \
        RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
        REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
        REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_INSTALL_TRIGGER_FREE_MB=40960 \
        REAP_RC_MIN_CACHE_MB=1 REAP_RC_STATE_DIR="$base/state" \
        bash "$owner" --apply 2>&1
    }
    mk_install "$inst"; idle_work "$inst"; mk_ps "$base/ps" "$inst" idle
    : >"$warm_log"; : >"$cold_log"
    out="$(run_y 200000 "$warm_log")"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf 'Y1 rc=%s\n%s\n' "$rc" "$out" >&2
    case_check "$([ -e "$inst/.cache/pip/blob" ] && echo 0 || echo 1)" "a WARM cache is kept"
    case_check "$([ ! -s "$warm_log" ] && echo 0 || echo 1)" \
               "and it is NOT du-measured at all (the gate keeps it without needing its size)"
    case_check "$(grep -qF "INSTALL $inst cache_mb=not-measured(free-above-trigger)" <<<"$out" && echo 0 || echo 1)" \
               "the reading SAYS the size was not taken (cache_mb=not-measured(...)), not '?'-as-unmeasurable"
    case_check "$(grep -qE 'cache_mb_unmeasured=1' <<<"$out" && echo 0 || echo 1)" \
               "and the SUMMARY counts it, because cache_mb= is then a lower bound"
    # CONTROL: under pressure the size IS measured, so the assertion above can vary.
    out="$(run_y 1000 "$cold_log")"
    case_check "$([ -s "$cold_log" ] && echo 0 || echo 1)" \
               "CONTROL: under pressure the cache IS du-measured (the cheap path is not a broken probe)"
    case_check "$(grep -qE 'cache_mb_unmeasured=0' <<<"$out" && echo 0 || echo 1)" \
               "CONTROL: and nothing is reported unmeasured on that pass"
    return $((CASE_FAIL > 0))
}

# ── CACHE-LIVE: the cache sink is bounded by SIZE, not by the absence of a holder (#4216) ────────
# MEASURED 2026-11-23 on pi-cell-3: a real `--size-trigger --apply` pass reported `reaped=0
# skipped_live=2` while two installs held 71 GB of cache between them and the box had 417 MB free —
# every install with a big cache had a running job, so the class was CORRECT AND INERT AT ONCE. The
# cache is the ONE sink where a live holder does not mean work to lose (it is content-addressed and
# regenerates), so it is pruned to the bound WHILE the holder runs, oldest entries first, with the
# directory and its newest entries left in place.
# Mutant: the excess computation forced to 0 (the bound removed — nothing is ever over the cap).
case_cache_live() { # <owner-script>
    local owner="$1" base a b out rc cap=4 line after pruned
    base="$(mktemp -d "$T/x.XXXXXX")"
    a="$base/gh-runner-a"; b="$base/gh-runner-b"
    mk_install "$a"; mk_install "$b"
    # ~8 MB each against a 4 MB bound: both are ABOVE it, and both have a job in flight.
    mk_cache_entries "$a" 4 2; mk_cache_entries "$b" 4 2
    idle_work "$a"; idle_work "$b"
    mk_ps "$base/ps" "$a" live
    printf '  4244 %s/bin/Runner.Worker spawnclient 42 43\n' "$b" >>"$base/ps"
    out="$(REAP_RC_LIVE_CACHE_CAP_MB="$cap" \
           RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 100 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    line="$(grep -F "PRUNED $a/.cache" <<<"$out")"
    after="$(kv "$line" cache_mb_after)"; pruned="$(kv "$line" pruned_mb)"
    case_check "$([ -n "$line" ] && echo 0 || echo 1)" \
               "an install WITH A RUNNING JOB still gets its cache PRUNED — the busy box reclaims"
    case_check "$([ -n "$after" ] && [ "$after" -le "$cap" ] && echo 0 || echo 1)" \
               "install A is pruned DOWN TO THE CAP (cache_mb_after=${after:-?} ≤ cap=${cap}MB)"
    case_check "$([ "${pruned:-0}" -ge 1 ] && echo 0 || echo 1)" \
               "and pruned_mb=${pruned:-?} is reported for THAT install (not only as a pass total)"
    case_check "$(grep -qF 'cache_mb_before=8' <<<"$line" && echo 0 || echo 1)" \
               "the row carries the BEFORE reading too (cache_mb_before=8)"
    case_check "$([ -d "$a/.cache" ] && echo 0 || echo 1)" \
               "the cache DIRECTORY is never removed for a live install (a job must always find a cache)"
    case_check "$([ -d "$a/.cache/ent1" ] && [ -d "$a/.cache/ent2" ] && echo 0 || echo 1)" \
               "its NEWEST entries are kept (ent1, ent2) — glob order is NOT age order, so only the sort keeps them"
    case_check "$([ ! -e "$a/.cache/ent3" ] && [ ! -e "$a/.cache/ent4" ] && echo 0 || echo 1)" \
               "and the OLDEST entries went first (ent4, then ent3) — oldest-first, not an arbitrary sweep"
    line="$(grep -F "PRUNED $b/.cache" <<<"$out")"
    after="$(kv "$line" cache_mb_after)"
    case_check "$([ -n "$after" ] && [ "$after" -le "$cap" ] && echo 0 || echo 1)" \
               "the SECOND live install is pruned to the cap in the SAME pass (cache_mb_after=${after:-?} ≤ ${cap}MB)"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*pruned=2 ' <<<"$out" && echo 0 || echo 1)" \
               "the SUMMARY counts both (pruned=2) — the count cannot be inferred from freed_mb"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*skipped_live=0' <<<"$out" && echo 0 || echo 1)" \
               "and neither install is reported as skipped_live: the cache class ACTED on them"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*pruned_mb=[1-9][0-9]*' <<<"$out" && echo 0 || echo 1)" \
               "with the bytes attributed to the prune (pruned_mb=) beside freed_mb"
    return $((CASE_FAIL > 0))
}

# ── CACHE-SKIP: UNDER the bound there is NO CHURN, and the NON-cache sinks keep the live rule ─────
# Two things at once, because they are one line of policy (#4216): the cache is bounded by SIZE (so an
# install under the bound is untouched, live or not), while `_work/_temp` and `_diag` are still skipped
# WHOLE for a live holder — there, a live holder means work that cannot be re-downloaded. Both sinks
# sit in the SAME live install, so neither assertion can pass for the other's reason.
# ⛔ THE MUTANT REDDENS EXACTLY ONE ROW, AND IT IS THE NAMING ONE (#4220 review, P3). The earlier text
# here claimed `if false` makes "the aged scratch and the cache" get reaped — that cannot happen: with
# `live_cache_prune` no longer called, the live install falls through to the IDLE path, where `reap_one`
# re-probes liveness and keeps BOTH the cache and the aged scratch as `reason=toctou:worker-running`.
# Nothing is deleted, so no delete-related row can distinguish. What the mutant actually removes is the
# bound-naming keep (`reason=live-cache-under-cap bound_mb=8`), i.e. the "why is my cache still here"
# answer; `skipped_live=1` still holds because the TOCTOU probe incremented it. The non-cache-sinks face
# is therefore a POLICY assertion that no mutation of this diff can vary (the same class of row as
# CACHE-LIVE's "the directory is never removed"); what pins the live-skip WITNESS is `case_a`, which the
# same mutant reddens on its `reason=skipped-live:worker-running` row.
# Mutant: the live arm deleted (`if [ "$live" = 0 ]` -> `if false`) — no prune is attempted, so the keep
# stops naming the bound it was measured against.
case_cache_skip() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/xs.XXXXXX")"
    inst="$base/gh-runner-under"
    mk_install "$inst"
    mk_cache_entries "$inst" 2 2                 # ~4 MB against an 8 MB bound: UNDER it
    # AGED in both non-cache sinks: only the live holder can keep them (the age bound is 7 days).
    printf 'old\n' >"$inst/_work/_temp/old-step.sh"; age_path "$inst/_work/_temp/old-step.sh" 9
    printf 'old\n' >"$inst/_diag/Runner_old.log";    age_path "$inst/_diag/Runner_old.log" 9
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" live
    out="$(REAP_RC_LIVE_CACHE_CAP_MB=8 \
           RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 100 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(grep -qF 'reason=live-cache-under-cap bound_mb=8' <<<"$out" && echo 0 || echo 1)" \
               "a cache UNDER the bound is NOT pruned, and the keep NAMES the bound it was measured against"
    case_check "$(grep -qF 'pruned_mb=0' <<<"$out" && echo 0 || echo 1)" \
               "pruned_mb=0 is printed rather than left to be inferred"
    case_check "$([ -f "$inst/.cache/ent1/blob" ] && [ -f "$inst/.cache/ent2/blob" ] && echo 0 || echo 1)" \
               "NO CHURN: every cache entry is still there, byte for byte"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*pruned=0 ' <<<"$out" && echo 0 || echo 1)" \
               "and the SUMMARY reports pruned=0 (not a blank field)"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*skipped_live=1' <<<"$out" && echo 0 || echo 1)" \
               "the install still counts as skipped_live (a live holder, and nothing needed pruning)"
    case_check "$([ -f "$inst/_work/_temp/old-step.sh" ] && echo 0 || echo 1)" \
               "THE ASYMMETRY: aged scratch under a live holder is STILL not reaped (a non-cache sink)"
    case_check "$([ -f "$inst/_diag/Runner_old.log" ] && echo 0 || echo 1)" \
               "and neither is an aged _diag log — the prune is scoped to the cache sink only"
    return $((CASE_FAIL > 0))
}

# ── CACHE-UNREADABLE: a cache this pass cannot SIZE is skipped and counted, never guessed at ─────
# The excess over the bound IS the delete plan, so a size the probe could not answer leaves no plan: it
# is an abstention (`unmeasurable`), the cache is untouched, and the pass fails closed (rc 3).
# Mutant: the unreadable-size skip deleted — the empty size becomes "0, under the cap" and the pass
# reports a clean run over a cache it never measured.
case_cache_unreadable() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/xu.XXXXXX")"
    inst="$base/gh-runner-unreadable"
    mk_install "$inst"; mk_cache_entries "$inst" 2 2
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" live
    out="$(REAP_RC_LIVE_CACHE_CAP_MB=8 REAP_RC_DU_BIN=/nonexistent/du \
           RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 100 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "an unreadable cache size FAILS CLOSED (rc=$rc, want 3)"
    case_check "$(grep -qF 'reason=live-cache-unmeasurable' <<<"$out" && echo 0 || echo 1)" \
               "the install is KEPT BY NAME with the reason (reason=live-cache-unmeasurable)"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*unmeasurable=1' <<<"$out" && echo 0 || echo 1)" \
               "and counted (unmeasurable=1), so the pass's verdict is not a clean run"
    case_check "$([ -f "$inst/.cache/ent1/blob" ] && [ -f "$inst/.cache/ent2/blob" ] && echo 0 || echo 1)" \
               "NOTHING was pruned under a holder: an unmeasured excess is not a delete plan"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*pruned=0 ' <<<"$out" && echo 0 || echo 1)" \
               "and the SUMMARY says pruned=0"
    return $((CASE_FAIL > 0))
}

# ── CACHE-ARMED: the line that ARMS the whole fix has coverage, and it arms from `--max-mb` alone ──
# ⛔ THE ONE LINE THIS ENTIRE CHANGE HANGS ON (#4220 review, P2): `LIVE_CACHE_CAP_MB="$MAX_MB"` when the
# seam is unset. `disk-reaper.sh` forwards `--max-mb` and NOTHING else, so without that line every
# entry-point pass resolves the bound to 0 and the prune is silently disabled on every box — the fix
# shipping INERT while its record reads `max_mb=20480 live_cache_cap_mb=0`. Before this case every case
# that could reach the prune set `REAP_RC_LIVE_CACHE_CAP_MB` explicitly, and the only `--max-mb` cases had
# no live install, so `LIVE_CACHE_CAP_MB="$MAX_MB"` could be replaced by `:` with both suites green.
# Mutant: the arming line neutered (`LIVE_CACHE_CAP_MB="$MAX_MB"` -> `:`).
case_cache_armed() { # <owner-script>
    local owner="$1" base inst out rc line
    base="$(mktemp -d "$T/xa.XXXXXX")"
    inst="$base/gh-runner-armed"
    mk_install "$inst"; mk_cache_entries "$inst" 4 2      # ~8 MB against the 4 MB `--max-mb`
    idle_work "$inst"; mk_ps "$base/ps" "$inst" live
    # ⛔ NO `REAP_RC_LIVE_CACHE_CAP_MB` IN THIS INVOCATION: the bound must come from `--max-mb` alone.
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 4 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    line="$(grep -F "PRUNED $inst/.cache" <<<"$out")"
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -n "$line" ] && echo 0 || echo 1)" \
               "a live install's cache above an ARMED-BY-DEFAULT bound IS pruned (--max-mb 4 and no seam)"
    case_check "$(grep -qF 'cap_mb=4' <<<"$line" && echo 0 || echo 1)" \
               "and the row names the bound the default resolved to (cap_mb=4)"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*max_mb=4 live_cache_cap_mb=4' <<<"$out" && echo 0 || echo 1)" \
               "the record shows the resolution: max_mb=4 live_cache_cap_mb=4 (not live_cache_cap_mb=0)"
    case_check "$(grep -qF 'live cache bound DISABLED' <<<"$out" && echo 1 || echo 0)" \
               "and NO disabled-bound warning is printed (the bound IS armed)"
    return $((CASE_FAIL > 0))
}

# ── CACHE-UNCAPPED: `--max-mb 0` disables the bound, and the reversal is SAID, never silent ──────
# ⛔ ONE DIAL, TWO OPPOSITE MEANINGS (#4220 review, P3). `DISK_REAPER_RUNNER_CACHE_PASS_CAP_MB=0` is
# documented on the entry point as "0 = uncapped", and forwarded verbatim as `--max-mb` — which the unset
# seam resolves into the live cache BOUND, where 0 is the strictest possible setting: free nothing. So
# "no limit on what this pass may free" also silently restores the pre-#4216 skip-whole behaviour on the
# population the cap was written for. `disk-reaper.sh` states the rule for the sibling trigger dial ("a
# policy that reverses on one dial must never reverse silently") and printed a warning for it; this one
# was silent. The configuration stays legitimate — it is NAMED, once, in the pass journal.
# Mutant: the startup warning line -> unreachable.
case_cache_uncapped() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/xu0.XXXXXX")"
    inst="$base/gh-runner-uncapped"
    mk_install "$inst"; mk_cache_entries "$inst" 4 2
    idle_work "$inst"; mk_ps "$base/ps" "$inst" live
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 0 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(grep -qF 'live cache bound DISABLED by --max-mb 0' <<<"$out" && echo 0 || echo 1)" \
               "the reversal is NAMED in the pass journal (live cache bound DISABLED by --max-mb 0)"
    case_check "$(grep -qF 'by REAP_RC_LIVE_CACHE_CAP_MB=0' <<<"$out" && echo 1 || echo 0)" \
               "and it does NOT blame the explicit seam, which was never set"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*max_mb=0 live_cache_cap_mb=0' <<<"$out" && echo 0 || echo 1)" \
               "the record carries both resolutions (max_mb=0 live_cache_cap_mb=0)"
    case_check "$([ -f "$inst/.cache/ent1/blob" ] && echo 0 || echo 1)" \
               "and the documented behaviour still holds: the live cache is skipped WHOLE, untouched"
    return $((CASE_FAIL > 0))
}

# ── CACHE-EMPTYSEAM: a SET-BUT-EMPTY bound seam is a REFUSAL, never a silent `0` ───────────────
# ⛔ THE ONE LINE THAT ARMS THE FIX CARRIED A COMMENT CLAIMING A REFUSAL IT DID NOT PERFORM (#4220
# review, P2). `LIVE_CACHE_CAP_MB="${REAP_RC_LIVE_CACHE_CAP_MB:-0}"` turns a set-but-EMPTY seam into the
# string `0`, which `_seam_ok` then accepts as valid — so a unit rendered as
# `Environment=REAP_RC_LIVE_CACHE_CAP_MB=` (no value: the ordinary way this mistake arrives) produced the
# bound DISABLED (the pre-#4216 skip-whole — the fix shipping inert), the startup warning SILENT (it
# requires the seam to be UNSET), and a per-install journal line MISATTRIBUTING it to "the explicit
# seam" for a `0` nobody wrote. This pins the file's own contract: "Env seams (each validated at
# startup; a garbage value is a refusal, never a default)".
# Mutant: the refusal made unreachable.
case_cache_emptyseam() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/xe0.XXXXXX")"
    inst="$base/gh-runner-emptyseam"
    mk_install "$inst"; mk_cache_entries "$inst" 4 2      # 8 MB, over the 4 MB `--max-mb`
    idle_work "$inst"; mk_ps "$base/ps" "$inst" live
    # ⛔ SET but EMPTY — not absent. The suite unsets the seam globally, so this is the only state that
    # reaches the `:-0` default with `LIVE_CACHE_CAP_SET=1`.
    out="$(REAP_RC_LIVE_CACHE_CAP_MB= RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 4 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "a SET-BUT-EMPTY seam FAILS CLOSED (rc=$rc, want 3)"
    case_check "$(grep -qF 'REAP_RC_LIVE_CACHE_CAP_MB is SET but EMPTY' <<<"$out" && echo 0 || echo 1)" \
               "the refusal NAMES the seam and the state (SET but EMPTY)"
    case_check "$(grep -qE '^(PRUNED|SKIPPED-LIVE|WOULD-PRUNE|SUMMARY) ' <<<"$out" && echo 1 || echo 0)" \
               "and NOTHING was swept or recorded — the refusal is a startup refusal, not a mid-pass skip"
    case_check "$([ -f "$inst/.cache/ent1/blob" ] && echo 0 || echo 1)" \
               "the cache is untouched (the silent-'0' path would have skipped it whole and exited 0)"
    return $((CASE_FAIL > 0))
}

# ── CACHE-UNANSWERABLE: one broken `df` probe gets ONE verdict, on a live install too ────────────
# ⛔ THE SAME PROBE, TWO OPPOSITE VERDICTS (#4220 review, P2). On an IDLE install an unanswerable
# free-space probe is an abstention (`reason=install-free-unmeasurable`, rc 3 — see `case_t` T3). On a
# LIVE one it was a clean `skipped_live` with rc 0 — and the live population is exactly the one the bound
# exists for, so a broken `df` on a busy box produced `verdict=ok` over a class that reclaimed nothing:
# "correct and inert", the measured defect restated. The live arm is now the same abstention.
# Mutant: the unanswerable-probe arm in `live_cache_prune` -> unreachable (it then falls through to the
# unreadable-SIZE arm, which names `reason=live-cache-unmeasurable` — a different verdict).
case_cache_unanswerable() { # <owner-script>
    local owner="$1" base inst out rc df_stub
    base="$(mktemp -d "$T/xua.XXXXXX")"
    inst="$base/gh-runner-dfblind"
    df_stub="$base/df-stub"
    cat >"$df_stub" <<'STUB'
#!/bin/sh
exit 1
STUB
    chmod +x "$df_stub"
    mk_install "$inst"; mk_cache_entries "$inst" 4 2
    idle_work "$inst"; mk_ps "$base/ps" "$inst" live
    out="$(REAP_RC_LIVE_CACHE_CAP_MB=4 REAP_RC_DF_BIN="$df_stub" \
           RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_INSTALL_TRIGGER_FREE_MB=40960 \
           REAP_RC_MIN_CACHE_MB=1 REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 100 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "a broken df on a LIVE install FAILS CLOSED (rc=$rc, want 3)"
    case_check "$(grep -qF 'reason=install-free-unmeasurable' <<<"$out" && echo 0 || echo 1)" \
               "the keep NAMES the broken probe (reason=install-free-unmeasurable) — the same reason an idle install gets"
    case_check "$(grep -qF 'reason=live-cache-unmeasurable' <<<"$out" && echo 1 || echo 0)" \
               "and it is NOT the unreadable-SIZE verdict (this pass never asked for a size at all)"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*unmeasurable=1' <<<"$out" && echo 0 || echo 1)" \
               "and the SUMMARY counts it (unmeasurable=1, which is what forces rc 3)"
    case_check "$([ -f "$inst/.cache/ent1/blob" ] && echo 0 || echo 1)" \
               "NOTHING is pruned on an unanswerable pressure gate"
    return $((CASE_FAIL > 0))
}

# ── CACHE-DESCEND: a unit BIGGER than what is left to shed is entered, not deleted whole ────────
# ⛔ THE DESCENT ARM IS WHAT KEEPS A 30 GB `pip/` TREE ALIVE (#4220 review, P3). Shedding 6 MB from a
# 10 MB cache must not mean deleting the whole `pip/` tree: a unit larger than the remaining need is
# DESCENDED into and its oldest children go instead. Before this case every fixture unit was ~2 MB
# against a 4 MB excess, so whole-delete was always taken and BOTH the descent branch and
# `PRUNE_MAX_DEPTH` could be neutered with nothing reddening — the one new behaviour with no pinned
# expectation (its overshoot, bounded by one subtree, was disclosed in the code and asserted nowhere).
# Mutants: the descent branch forced to whole-delete; and `PRUNE_MAX_DEPTH=0` (the depth guard, which
# takes the same branch at depth 0).
case_cache_descend() { # <owner-script>
    local owner="$1" base inst out rc line entries after i
    base="$(mktemp -d "$T/xd.XXXXXX")"
    inst="$base/gh-runner-deep"
    mk_install "$inst"; mkdir -p "$inst/.cache/pip"
    # ONE 10 MB unit made of five 2 MB children: a cache of 10 MB against a 4 MB bound is a 6 MB excess,
    # so `pip` (10 MB) is bigger than the need and only the descent can shed it.
    for i in 1 2 3 4 5; do
        mkdir -p "$inst/.cache/pip/c$i"
        dd if=/dev/zero of="$inst/.cache/pip/c$i/blob" bs=1M count=2 >/dev/null 2>&1
        age_path "$inst/.cache/pip/c$i" "$i"
        age_path "$inst/.cache/pip/c$i/blob" "$i"
    done
    age_path "$inst/.cache/pip" 1
    idle_work "$inst"; mk_ps "$base/ps" "$inst" live
    out="$(REAP_RC_LIVE_CACHE_CAP_MB=4 RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 100 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    line="$(grep -F "PRUNED $inst/.cache" <<<"$out")"
    after="$(kv "$line" cache_mb_after)"; entries="$(kv "$line" entries)"
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -d "$inst/.cache/pip" ] && echo 0 || echo 1)" \
               "the unit LARGER than the need is DESCENDED into, not deleted whole (.cache/pip survives)"
    case_check "$([ "${entries:-0}" -ge 2 ] && echo 0 || echo 1)" \
               "several CHILDREN went instead of one parent (entries=${entries:-?} ≥ 2)"
    case_check "$([ -n "$after" ] && [ "$after" -le 4 ] && echo 0 || echo 1)" \
               "and the cache still lands at or under the bound (cache_mb_after=${after:-?} ≤ 4MB)"
    case_check "$(grep -qF 'reason=live-cache-no-prunable-entry' <<<"$out" && echo 1 || echo 0)" \
               "the prune really removed something (no live-cache-no-prunable-entry)"
    return $((CASE_FAIL > 0))
}

# ── CACHE-BUDGET: a unit may not be admitted up to the EXCESS, only up to what is LEFT of the cap ──
# ⛔ ONE TICK MUST NOT FREE ~30.6 GB AGAINST A 20 GB CAP (#4220 review, P1). The walk's target used to be
# the install's whole excess (`PW_NEED_KB=$excess_kb`) while the per-pass cap was only a PRE-CHECK per
# unit, so a unit as large as the EXCESS was admitted whole even when the budget had 1818 MB left: on this
# PR's own measured population install A shed 18662 MB, and install B then deleted a whole 12000 MB `pip/`
# entry with 1818 MB of budget — while the SAME pass's dry run previewed `REAP 1818MB`, and the
# whole-cache path (`cap_reached`) refuses exactly that candidate. The two modes must select the same
# candidates. Fixture: install A (4 entries × 2 MB against a 3 MB bound) sheds ~6 MB of a 20 MB cap;
# install B holds ONE 18 MB unit (nine 2 MB children) plus 4 MB of small entries against the same 3 MB
# bound — a 19 MB excess with only 14 MB of budget left. It must DESCEND into the 18 MB unit, never admit
# it whole (which took the pass to 26 MB). ⛔ THE TWO INSTALLS SIT UNDER TWO SEPARATE GLOB PATTERNS ON
# PURPOSE: `compgen -G` answers in READDIR order, not name order (measured), so a name-ordered fixture
# would let the budget consumer be swept SECOND and the case would assert nothing. `RC_GLOBS` is split
# one PATTERN per word and the outer loop is in order, so the pattern order IS the sweep order.
# Mutant: the pre-fix target restored (`PW_NEED_KB=$excess_kb`).
case_cache_budget() { # <owner-script>
    local owner="$1" base a b out rc la lb i total
    base="$(mktemp -d "$T/xb.XXXXXX")"
    mkdir -p "$base/f1" "$base/f2"
    a="$base/f1/gh-runner-1"; b="$base/f2/gh-runner-2"
    mk_install "$a"; mk_install "$b"
    mk_cache_entries "$a" 4 2                       # 8 MB → 5 MB excess: sheds ~6 MB of the 20 MB cap
    mkdir -p "$b/.cache/big"
    for i in 1 2 3 4 5 6 7 8 9; do                   # ONE 18 MB unit, nine 2 MB children
        mkdir -p "$b/.cache/big/c$i"
        dd if=/dev/zero of="$b/.cache/big/c$i/blob" bs=1M count=2 >/dev/null 2>&1
        age_path "$b/.cache/big/c$i" "$i"
        age_path "$b/.cache/big/c$i/blob" "$i"
    done
    mk_cache_entries "$b" 2 2                       # + 4 MB of small entries (ent1, ent2)
    age_path "$b/.cache/big" 9                      # the big unit is the OLDEST: visited first
    idle_work "$a"; idle_work "$b"
    mk_ps "$base/ps" "$a" live
    printf '  4244 %s/bin/Runner.Worker spawnclient 42 43\n' "$b" >>"$base/ps"
    out="$(REAP_RC_LIVE_CACHE_CAP_MB=3 \
           RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/f1/* $base/f2/*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 20 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    la="$(grep -F "PRUNED $a/.cache" <<<"$out")"; lb="$(grep -F "PRUNED $b/.cache" <<<"$out")"
    total=$(( $(kv "$la" pruned_mb) + $(kv "$lb" pruned_mb) ))
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -n "$la" ] && [ -n "$lb" ] && echo 0 || echo 1)" \
               "both live installs are pruned in the ONE pass (so the budget, not the cap, is what stops B)"
    case_check "$(grep -qF "INSTALL $a " <<<"$out" && grep -qF "INSTALL $b " <<<"$out" && echo 0 || echo 1)" \
               "CONTROL: both installs were read by this pass (the pattern order is the sweep order)"
    case_check "$([ -d "$b/.cache/big" ] && echo 0 || echo 1)" \
               "the 18 MB unit was DESCENDED into — it is bigger than the budget the prune had left (big survives)"
    case_check "$([ "$total" -le 20 ] && echo 0 || echo 1)" \
               "the pass freed ${total}MB in total, never past its 20MB cap (admitting the unit whole took it to 26MB)"
    case_check "$([ "$(kv "$lb" pruned_mb)" -le 16 ] && echo 0 || echo 1)" \
               "install B's prune is bounded by its REMAINING budget (pruned_mb=$(kv "$lb" pruned_mb) ≤ 16, its excess is 19)"
    # ⛔ A PRUNE THE CAP TRUNCATED MUST SAY SO IN THE RECORD (#4220 review, P3). The walk's own
    # `reason=pass-cap` arm is unreachable once `PW_NEED_KB` is clamped to the same budget (the loop
    # breaks on `PW_NEED_KB -gt 0` first), so this pass used to publish `capped=0 remaining=0` about the
    # very prune the cap had cut short — and `capped` is the field `scripts/disk-reaper.sh` documents as
    # "the per-pass cap stopped it, and the next tick continues". Install B above IS the clamped one.
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*capped=1 ' <<<"$out" && echo 0 || echo 1)" \
               "and the pass SAYS the cap truncated it (capped=1, not the capped=0 a clamped prune used to report)"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*remaining=1 ' <<<"$out" && echo 0 || echo 1)" \
               "naming the one candidate it leaves for the next tick (remaining=1)"
    return $((CASE_FAIL > 0))
}

# ── CACHE-NOPRUNABLE: an install kept OVER the bound is COUNTED, and a failed listing is an ABSTENTION ──
# ⛔ EVERY KEEP MUST INCREMENT AN OUTCOME COUNTER (#4220 review, P2). `live-cache-no-prunable-entry`
# incremented NOTHING — not `kept`, not `skipped_live`, not `unmeasurable` — while `kept=` is published in
# the entry point's class line. So an install whose cache is OVER the bound and was not pruned vanished
# from `pruned=`, `kept=`, `skipped_live=` and `unmeasurable=` simultaneously. The fixture forces that arm
# without needing a full filesystem: the quarantine RENAME fails, so the walk finishes having removed no
# unit at all — the same state a `PW_STOP=listing-failed` full filesystem produces. The row must be
# counted, and nothing may be reported as pruned. (`listing-failed` additionally forces `unmeasurable`,
# i.e. rc 3; it is not reachable in a fixture whose temp dir is writable, so this case pins the
# counted-keep half on the stop it can.)
# ⛔ THE RENAME IS DEFEATED BY A STUBBED `mv`, NOT BY `chmod` (#4220 review, P3). It used to be
# `chmod 555 "$inst/.cache"`, which rests on directory write permission denying the rename — a NON-ROOT
# property (root's CAP_DAC_OVERRIDE bypasses it). On a uid-0 host (the fleet's container cells) the prune
# SUCCEEDED, so the case false-REDDED for a reason that is not the code, and `CACHE-NOPRUNABLE mutant:`
# then passed *because the case was already red* — the `KEPT++` removal recorded as covered while nothing
# tested it (agent-infra#3442 rule 2, inverted). `atomic_free` renames first and VERIFIES the move, so a
# `mv` that cannot run means nothing can be removed on any uid; shadowing it for this invocation is the
# same shape as the `ps`/`df`/`du` stubs and needs no skip arm.
# Mutant: the `KEPT++` on that arm removed.
case_cache_noprunable() { # <owner-script>
    local owner="$1" base inst out rc line
    base="$(mktemp -d "$T/xn.XXXXXX")"
    inst="$base/gh-runner-stuck"
    mk_install "$inst"; mk_cache_entries "$inst" 4 2      # 8 MB against a 4 MB bound
    idle_work "$inst"; mk_ps "$base/ps" "$inst" live
    mkdir -p "$base/stubbin"                              # every removal is a rename, so nothing can go
    printf '#!/bin/sh\nexit 1\n' >"$base/stubbin/mv"
    chmod +x "$base/stubbin/mv"
    out="$(PATH="$base/stubbin:$PATH" \
           REAP_RC_LIVE_CACHE_CAP_MB=4 RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --max-mb 100 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    line="$(grep -F "reason=live-cache-no-prunable-entry" <<<"$out")"
    case_check "$([ -n "$line" ] && echo 0 || echo 1)" \
               "an over-bound cache whose entries cannot be removed is KEPT BY NAME (reason=live-cache-no-prunable-entry)"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*kept=1 ' <<<"$out" && echo 0 || echo 1)" \
               "and it is COUNTED in kept=1 — an over-bound install cannot disappear from every outcome counter"
    case_check "$(grep -qE 'SUMMARY class=runner-cache .*pruned=0 ' <<<"$out" && echo 0 || echo 1)" \
               "while pruned=0 says the bound was not met (the one thing this pass cannot claim)"
    case_check "$([ -f "$inst/.cache/ent1/blob" ] && echo 0 || echo 1)" \
               "and every entry is still on disk (nothing was removed behind the failed rename)"
    return $((CASE_FAIL > 0))
}

# ── mutations ─────────────────────────────────────────────────────────────────────────────────
MUT_A="$T/mut-a.sh"; MUT_B="$T/mut-b.sh"; MUT_C="$T/mut-c.sh"; MUT_C2="$T/mut-c2.sh"; MUT_D="$T/mut-d.sh"
MUT_E="$T/mut-e.sh"; MUT_F="$T/mut-f.sh"; MUT_I="$T/mut-i.sh"; MUT_J="$T/mut-j.sh"
MUT_K="$T/mut-k.sh"; MUT_L="$T/mut-l.sh"; MUT_L2="$T/mut-l2.sh"; MUT_M="$T/mut-m.sh"
MUT_N="$T/mut-n.sh"; MUT_O="$T/mut-o.sh"
MUT_P="$T/mut-p.sh"; MUT_Q="$T/mut-q.sh"; MUT_R="$T/mut-r.sh"
MUT_S="$T/mut-s.sh"; MUT_T="$T/mut-t.sh"; MUT_B2="$T/mut-b2.sh"; MUT_U="$T/mut-u.sh"
MUT_B3="$T/mut-b3.sh"; MUT_V="$T/mut-v.sh"; MUT_W="$T/mut-w.sh"; MUT_X="$T/mut-x.sh"
MUT_Y="$T/mut-y.sh"
MUT_Z="$T/mut-z.sh"; MUT_ZF="$T/mut-zf.sh"; MUT_ZS="$T/mut-zs.sh"; MUT_ZD="$T/mut-zd.sh"
MUT_ZO="$T/mut-zo.sh"; MUT_ZG="$T/mut-zg.sh"
MUT_CL="$T/mut-cl.sh"; MUT_CU="$T/mut-cu.sh"
MUT_CS="$T/mut-cs.sh"; MUT_CA="$T/mut-ca.sh"; MUT_CW="$T/mut-cw.sh"
MUT_CN="$T/mut-cn.sh"; MUT_CD="$T/mut-cd.sh"; MUT_CP="$T/mut-cp.sh"
MUT_CB="$T/mut-cb.sh"; MUT_CK="$T/mut-ck.sh"
MUT_CT="$T/mut-ct.sh"; MUT_CE="$T/mut-ce.sh"
mut_ok=1
apply_mutation "$OWNER" "$MUT_A" 's/^    if \[ "\$live" = 0 \]; then$/    if false; then/' \
    || { printf '  ❌ mutation A could not be applied (the skip-live arm moved) — that case now covers nothing\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_B" 's/^        elif \[ -n "\$sz" \] && \[ "\$sz" -lt "\$MIN_CACHE_MB" \]; then$/        elif false; then/' \
    || { printf '  ❌ mutation B could not be applied (the size bound moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_D" 's/^    if \[ "\$CENSUS" != "ok" \]; then LIVE_REASON="census-unreadable"; return 2; fi$/    :/' \
    || { printf '  ❌ mutation D could not be applied (the census gate moved)\n'; mut_ok=0; }
# ⛔ THE MARKER TEST IS THE ONLY THING PROTECTING A GLOB-MATCHED NEIGHBOUR, so it gets its own mutant:
# case E's neighbour carries a cache ABOVE the size bound precisely so the bound cannot answer for it.
apply_mutation "$OWNER" "$MUT_E" 's/^is_install() { .*$/is_install() { true; }/' \
    || { printf '  ❌ mutation E could not be applied (the install marker test moved)\n'; mut_ok=0; }
# ⛔ THE ANCHOR MOVED WITH #4460, AND LEAVING IT BEHIND IS THE #4336 CLASS ITSELF (agent-infra#4377).
# The trigger comparison used to read `[ "$mb" -lt "$RUNNER_CACHE_TRIGGER_FREE_MB" ]`; the derived
# default replaced it with a PER-TARGET threshold (`thr="$(resolve_trigger_mb "$tgt")"`), so this
# mutation stopped applying — `apply_mutation` refused, `mut_ok=0`, and `case C` (THE SIZE TRIGGER,
# BOTH DIRECTIONS) went on reporting itself as coverage while proving nothing. That is the exact
# defect this repo files as #4336, and it shipped a RED `bash-suites` until it was caught in review.
# The anchor tracks the CURRENT comparison; `apply_mutation`'s `cmp -s` guard is what makes a future
# move loud instead of silent (it returns 1 rather than mutating nothing).
# ⛔ THE ANCHOR AND THE LITERAL BELOW ARE ONE UNIT: they must move TOGETHER with the production line,
# and the count assert is what says so out loud. The mutation inverts the per-target comparison; the
# assert pins that this file's anchor still names the line the case actually measures.
MUT_C_LINE='        [ "$mb" -lt "$thr" ] && low=1'
require_single_anchor "$REAPER" "$MUT_C_LINE" 'mutation C' \
    || { printf '  ❌ mutation C could not be applied (the trigger comparison moved)\n'; mut_ok=0; }
apply_mutation "$REAPER" "$MUT_C" 's/^        \[ "\$mb" -lt "\$thr" \] && low=1$/        [ "$mb" -gt "$thr" ] \&\& low=1/' \
    || { printf '  ❌ mutation C could not be applied (the trigger comparison moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_C2" 's/^    \[ "\$(( FREED_MB + UNSIZED_MB + pending ))" -gt "\$MAX_MB" \]$/    false/' \
    || { printf '  ❌ mutation C2 could not be applied (the cap test moved)\n'; mut_ok=0; }
# ⛔ THE TOCTOU MUTANT NEUTERS THE RE-READ, NOT THE WHOLE ARM: with the refresh stubbed to `:` the probe
# still runs and still consults a census — a FROZEN one — which is precisely the defect the finding
# described. If the case only reddened when the arm was deleted outright, it would not be testing that
# the probe is fresh.
apply_mutation "$OWNER" "$MUT_F" 's/^census_refresh() { census_read; }$/census_refresh() { :; }/' \
    || { printf '  ❌ mutation F could not be applied (the census re-read moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_J" 's/REAP_RC_LOG:-/REAP_RC_LOG_IGNORED:-/' \
    || { printf '  ❌ mutation J could not be applied (the log seam moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_I" 's/^    if \[ "\$pending" -gt "\$MAX_MB" \] && \[ "\$(( FREED_MB + UNSIZED_MB ))" -lt "\$MAX_MB" \]; then$/    if false; then/' \
    || { printf '  ❌ mutation I could not be applied (the oversized-candidate guard moved)\n'; mut_ok=0; }
# ⛔ K — the EXPLICIT-seam refusal gate (the blocking #4169 finding). Without it a glob that matched a
# directory but no install exits 0 with `census=ok installs=0`: an inert class reading healthy.
apply_mutation "$OWNER" "$MUT_K" 's/^    if \[ "\$RC_EXPLICIT" = 1 \]; then$/    if false; then/' \
    || { printf '  ❌ mutation K could not be applied (the explicit-glob refusal gate moved)\n'; mut_ok=0; }
# ⛔ L — the SHARED-root scope guards, one mutant each: the root that IS an install, and the root that
# CONTAINS one (the parent — the exact one-token error the seam invites).
apply_mutation "$OWNER" "$MUT_L" 's/^    if is_install "\$root"; then$/    if false; then/' \
    || { printf '  ❌ mutation L could not be applied (the shared-root-is-an-install guard moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_L2" 's/^    if \[ -n "\$is_inst" \]; then$/    if false; then/' \
    || { printf '  ❌ mutation L2 could not be applied (the shared-root-contains-an-install guard moved)\n'; mut_ok=0; }
# ⛔ M — the shared-root reading is REMOVED from the class total (the marker comment makes it surgical:
# the same accumulate line exists in `sweep_install`, and a bare match would mutate both).
apply_mutation "$OWNER" "$MUT_M" 's/^    case "\$sz" in .*shared-root reading joins the class total$/    :   # shared-root reading joins the class total/' \
    || { printf '  ❌ mutation M could not be applied (the shared-root accumulate moved)\n'; mut_ok=0; }
# ⛔ N — the newest `_diag` log is no longer kept (an open file's unlink reclaims nothing and loses the
# diagnostics of the next failure).
apply_mutation "$OWNER" "$MUT_N" 's/^            if \[ -n "\$newest_log" \] && \[ "\$f" = "\$newest_log" \]; then$/            if false; then/' \
    || { printf '  ❌ mutation N could not be applied (the newest-log keep moved)\n'; mut_ok=0; }
# ⛔ O — the ARGV-INDEPENDENT `_work` witness is deleted (the pre-fix shape: only a literal listener
# argv could make a job visible).
apply_mutation "$OWNER" "$MUT_O" 's/^    if ! newest="\$(work_witness "\$d")"; then .*$/    newest=0/' \
    || { printf '  ❌ mutation O could not be applied (the argv-independent _work witness moved)\n'; mut_ok=0; }
# ⛔ P — the DERIVED shared root (the layout is the one source; the env-derived default was falsified by
# the units' own environments).
apply_mutation "$OWNER" "$MUT_P" 's/^    add_shared_dir "\$_p\/_cache" derived$/    :/' \
    || { printf '  ❌ mutation P could not be applied (the derived shared candidate moved)\n'; mut_ok=0; }
# ⛔ Q — the population witness: without it an EMPTY install population answers "not live" vacuously.
apply_mutation "$OWNER" "$MUT_Q" 's/^        if proc_has "listener ?" || proc_has "worker ?"; then$/        if false; then/' \
    || { printf '  ❌ mutation Q could not be applied (the population witness moved)\n'; mut_ok=0; }
# ⛔ R — the free-space gate on the shared root (a warm cache is not a leak).
apply_mutation "$OWNER" "$MUT_R" 's/^    if \[ "\$SHARED_TRIGGER_FREE_MB" -gt 0 \]; then$/    if false; then/' \
    || { printf '  ❌ mutation R could not be applied (the shared free-space gate moved)\n'; mut_ok=0; }
# ⛔ S — the P1 fix's OWN mutant: the witness stops descending INTO the sink, i.e. it reads `_temp`'s own
# mtime again (the pre-fix reading). `case_s` reddens because the second aged entry, and the whole `_diag`
# arm, are then skipped as a job that is not running.
apply_mutation "$OWNER" "$MUT_S" 's/^        if \[ "\$f" = "\$d\/_temp" \]; then$/        if false; then/' \
    || { printf '  ❌ mutation S could not be applied (the sink-excluding witness moved)\n'; mut_ok=0; }
# ⛔ T — the install-arm pressure gate removed: the pass returns to flushing every idle warm cache.
apply_mutation "$OWNER" "$MUT_T" 's/^        elif \[ "\$INSTALL_TRIGGER_FREE_MB" -gt 0 \] && \[ "\$_press" -ge "\$INSTALL_TRIGGER_FREE_MB" \]; then$/        elif false; then/' \
    || { printf '  ❌ mutation T could not be applied (the install free-space gate moved)\n'; mut_ok=0; }
# ⛔ B2 — the #4169 review's rule-3 gap: the `_work/_temp` AGE gate shipped no mutant, so a regression that
# WIDENED the bound was reachable but uncatchable. `case_b` asserts young scratch is kept BY NAME, so a
# `false` here reaps it and reddens the case.
apply_mutation "$OWNER" "$MUT_B2" 's/^        if \[ "\$fm" -gt "\$cutoff_s" \]; then$/        if false; then/' \
    || { printf '  ❌ mutation B2 could not be applied (the _work/_temp age gate moved)\n'; mut_ok=0; }
# The shared refresh must propagate an unknown result from an individual install.
apply_mutation "$OWNER" "$MUT_U" 's/any_live_now; _live=$?/any_live_now; _live=1/' \
    || { printf '  ❌ mutation U could not be applied\n'; mut_ok=0; }
# ⛔ B3 — the SECOND age gate (`_diag` logs). The suite shipped a mutant for the scratch bound (`B2`) and
# none for the log bound, so DELETING the log gate was invisible: the row that named it was kept by the
# newest-log arm instead (#4169 review, P2). `case_b` now asserts an OLDER young log beside a newer one,
# which only this gate can keep.
apply_mutation "$OWNER" "$MUT_B3" 's/^            if \[ "\$fm" -gt "\$cutoff_l" \]; then$/            if false; then/' \
    || { printf '  ❌ mutation B3 could not be applied (the _diag age gate moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_Z" 's/^CENSUS_CHUNK=256$/CENSUS_CHUNK=1/' \
    || { printf '  ❌ mutation Z could not be applied (CENSUS_CHUNK moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_ZF" 's/^                CENSUS_CHUNK_FALLBACK=\$((CENSUS_CHUNK_FALLBACK + 1))$/                :/' \
    || { printf '  ❌ mutation ZF could not be applied (the chunk-fallback counter moved)\n'; mut_ok=0; }
# ⛔ ZS — the symlink filter in the NEWEST scan (the delete loop's own `-L` arm is a different line).
apply_mutation "$OWNER" "$MUT_ZS" 's/^            \[ -L "\$f" \] && continue$/            :/' \
    || { printf '  ❌ mutation ZS could not be applied (the newest-scan symlink filter moved)\n'; mut_ok=0; }
# ⛔ ZD — the PER-ENTRY reset of the deferred-size flag (a function-local that, left set, made the
# deferral sticky and put the per-file `du` back).
apply_mutation "$OWNER" "$MUT_ZD" 's/^            _need_du=0$/            :/' \
    || { printf '  ❌ mutation ZD could not be applied (the per-entry _need_du reset moved)\n'; mut_ok=0; }
# ⛔ ZO — the DEFERRAL itself: sweep this install's scratch right here instead of registering it, which
# is the pre-fix interleaved order. The registration's two-line append is kept, so the mutant still
# parses (it sweeps twice; the ORDER is what the row reads).
apply_mutation "$OWNER" "$MUT_ZO" 's|^    SCRATCH_PENDING="\${SCRATCH_PENDING}\${d}$|    sweep_scratch "$d"; SCRATCH_PENDING="${SCRATCH_PENDING}${d}|' \
    || { printf '  ❌ mutation ZO could not be applied (the scratch deferral moved)\n'; mut_ok=0; }
# ⛔ ZG — the census SHAPE gate (a one-field line must not put the mtime in the size cell).
apply_mutation "$OWNER" "$MUT_ZG" 's#awk .NF != 2.*#awk "{ exit 0 }"#' \
    || { printf '  ❌ mutation ZG could not be applied (the census shape gate moved)\n'; mut_ok=0; }
# ⛔ V — the ATOMIC removal: `mv` out of the way, then free. Neutering the rename is the pre-fix
# check-then-act (nothing is moved, so nothing may be deleted either).
apply_mutation "$OWNER" "$MUT_V" 's/^mv_path() { mv -- "\$1" "\$2" 2>\/dev\/null; }$/mv_path() { :; }/' \
    || { printf '  ❌ mutation V could not be applied (the quarantine rename moved)\n'; mut_ok=0; }
# ⛔ W — an UNSIZED candidate claims the whole cap (reverting it makes a `du`-timeout pass uncapped).
apply_mutation "$OWNER" "$MUT_W" 's/^    case "\$size" in .*_pending="\$MAX_MB" ;; esac$/    :/' \
    || { printf '  ❌ mutation W could not be applied (the unsized-cap claim moved)\n'; mut_ok=0; }
# ⛔ X — a symlinked `.cache` is KEPT as policy; deleting the arm makes the operator's link a candidate.
apply_mutation "$OWNER" "$MUT_X" 's/^        if \[ -L "\$cache" \]; then$/        if false; then/' \
    || { printf '  ❌ mutation X could not be applied (the symlink policy arm in the cache block moved)\n'; mut_ok=0; }
# ⛔ Y — the warm-cache arm measures anyway (the pre-fix shape: a `du` per install on every tick).
apply_mutation "$OWNER" "$MUT_Y" 's/^            warm)         _defer="free-above-trigger" ;;$/            warm)         _defer=""; sz="$(du_mb "$cache")" || sz="" ;;/' \
    || { printf '  ❌ mutation Y could not be applied (the deferred-size arm moved)\n'; mut_ok=0; }
# ⛔ CL — THE LIVE CACHE BOUND REMOVED (#4216). The excess is what authorises a prune at all, so forcing
# it to 0 makes every live install "under the cap" and restores the measured defect: a busy box
# reclaims nothing. `case_cache_live` reddens because the cache is still 20 MB against an 8 MB bound.
apply_mutation "$OWNER" "$MUT_CL" 's/^    excess_kb=\$(( before \* 1024 - LIVE_CACHE_CAP_MB \* 1024 ))$/    excess_kb=0/' \
    || { printf '  ❌ mutation CL could not be applied (the live-cache excess computation moved)\n'; mut_ok=0; }
# ⛔ CU — THE UNREADABLE-SIZE SKIP REMOVED (#4216). An empty size then reads as "0, under the cap" and
# the pass reports a clean run over a cache whose excess was never measured.
apply_mutation "$OWNER" "$MUT_CU" 's/^    if \[ -z "\$before" \]; then$/    if false; then/' \
    || { printf '  ❌ mutation CU could not be applied (the unreadable-size skip moved)\n'; mut_ok=0; }
# ⛔ CS — THE OLDEST-FIRST SORT REMOVED (#4220 review, P2). `prune_walk` globs the directory and then
# sorts it; the fixture now names the NEWEST entry FIRST (`ent1` is 1 day old), so with the sort gone the
# walk deletes in glob order — the hottest entries first, the exact inversion "oldest first" exists to
# prevent. Before the fixture changed, glob order and mtime order were identical and this mutant survived.
apply_mutation "$OWNER" "$MUT_CS" 's|^    done < <(sort -n -k1,1 "\$listing" 2>/dev/null)$|    done < "\$listing"|' \
    || { printf '  ❌ mutation CS could not be applied (the oldest-first sort moved)\n'; mut_ok=0; }
# ⛔ CA — THE ARMING LINE NEUTERED (#4220 review, P2). `disk-reaper.sh` forwards `--max-mb` and nothing
# else, so without this line every entry-point pass resolves the live bound to 0 and the whole fix ships
# INERT while its record reads `max_mb=20480 live_cache_cap_mb=0`. No case reached the prune without the
# seam set before `case_cache_armed` existed.
apply_mutation "$OWNER" "$MUT_CA" 's/^if \[ "\$LIVE_CACHE_CAP_SET" = 0 \]; then LIVE_CACHE_CAP_MB="\$MAX_MB"; fi$/:/' \
    || { printf '  ❌ mutation CA could not be applied (the live-bound arming line moved)\n'; mut_ok=0; }
# ⛔ CW — THE DISABLED-BOUND WARNING REMOVED (#4220 review, P3). `--max-mb 0` means "uncapped" for the
# pass and "free nothing" for the live bound; the reversal must be named, not silent.
apply_mutation "$OWNER" "$MUT_CW" 's/^if \[ "\$LIVE_CACHE_CAP_SET" = 0 \] && \[ "\$LIVE_CACHE_CAP_MB" -le 0 \]; then$/if false; then/' \
    || { printf '  ❌ mutation CW could not be applied (the disabled-bound warning moved)\n'; mut_ok=0; }
# ⛔ CN — THE UNANSWERABLE-PROBE ARM MADE UNREACHABLE (#4220 review, P2). The live arm then falls through
# to the unreadable-SIZE arm, which is a different verdict (`live-cache-unmeasurable`) — so one broken `df`
# stops getting two opposite answers depending on whether a job is running.
apply_mutation "$OWNER" "$MUT_CN" 's/^    if \[ "\$press" = "unanswerable" \]; then$/    if false; then/' \
    || { printf '  ❌ mutation CN could not be applied (the unanswerable-probe arm in live_cache_prune moved)\n'; mut_ok=0; }
# ⛔ CD — THE DESCENT ARM FORCED TO WHOLE-DELETE (#4220 review, P3). The branch exists so that shedding
# 6 MB from a 10 MB cache does not delete a whole `pip/` tree; every fixture unit used to be small enough
# that the whole-delete branch was always taken, so this could be neutered with nothing reddening.
apply_mutation "$OWNER" "$MUT_CD" 's/^        if \[ "\$esize" -le "\$PW_NEED_KB" \] || \[ "\$depth" -ge "\$PRUNE_MAX_DEPTH" \] || \[ ! -d "\$e" \]; then$/        if true; then/' \
    || { printf '  ❌ mutation CD could not be applied (the descent branch moved)\n'; mut_ok=0; }
# ⛔ CP — `PRUNE_MAX_DEPTH` REACHED AT DEPTH 0: the depth guard takes the same whole-delete branch, so a
# zero depth bound is the same defect through the other condition.
apply_mutation "$OWNER" "$MUT_CP" 's/^PRUNE_MAX_DEPTH=8$/PRUNE_MAX_DEPTH=0/' \
    || { printf '  ❌ mutation CP could not be applied (PRUNE_MAX_DEPTH moved)\n'; mut_ok=0; }
# ⛔ CB — THE PRE-FIX PRUNE TARGET (#4220 review, P1). Admitting a unit up to the whole EXCESS let one
# tick free ~30.6 GB against a 20 GB cap; the budget clamp is the fix.
apply_mutation "$OWNER" "$MUT_CB" 's/^    PW_NEED_KB=\$(( planned_mb \* 1024 ))$/    PW_NEED_KB=$excess_kb/' \
    || { printf '  ❌ mutation CB could not be applied (the clamped prune target moved)\n'; mut_ok=0; }
# ⛔ CK — THE UNCOUNTED KEEP ON `live-cache-no-prunable-entry` (#4220 review, P2): an over-bound install
# then vanishes from every outcome counter at once.
apply_mutation "$OWNER" "$MUT_CK" '/^    if \[ "\$PW_UNITS" -eq 0 \]; then$/,/^        case "\$PW_STOP" in$/ s/^        KEPT=\$((KEPT + 1))$/        :/' \
    || { printf '  ❌ mutation CK could not be applied (the counted keep in the no-prunable-entry arm moved)\n'; mut_ok=0; }
# ⛔ CT — THE CAP-TRUNCATION REPORT REMOVED (#4220 review, P3). A prune clamped to what was LEFT of the
# per-pass budget reported `capped=0 remaining=0`, because the walk's own `reason=pass-cap` arm is
# unreachable once the target is clamped to the same number. The record's own field then answered "no"
# about the pass the cap had cut short, and `note_runner_cache=` said nothing remained for the next tick.
apply_mutation "$OWNER" "$MUT_CT" 's/^    if \[ "\$MAX_MB" -gt 0 \] && \[ "\$planned_mb" -lt "\$(( excess_kb \/ 1024 ))" \]; then$/    if false; then/' \
    || { printf '  ❌ mutation CT could not be applied (the cap-truncation report moved)\n'; mut_ok=0; }
# ⛔ CE — THE SET-BUT-EMPTY SEAM REFUSAL REMOVED (#4220 review, P2). The seam then resolves to `0` via
# `:-0`, which `_seam_ok` accepts — the bound is DISABLED (pre-#4216 skip-whole), the startup warning is
# silent (it requires the seam to be UNSET), and the journal blames "the explicit seam" for a `0` nobody
# wrote. `case_cache_emptyseam` reddens on the exit code and on the missing refusal.
apply_mutation "$OWNER" "$MUT_CE" 's/^if \[ -n "\${REAP_RC_LIVE_CACHE_CAP_MB+set}" \] && \[ -z "\${REAP_RC_LIVE_CACHE_CAP_MB:-}" \]; then$/if false; then/' \
    || { printf '  ❌ mutation CE could not be applied (the set-but-empty seam refusal moved)\n'; mut_ok=0; }

printf '── ran with %s ──\n' "${BASH_VERSION%%(*}"
expect_pass "A a live install is SKIPPED and the idle one is reaped" case_a "$OWNER"
expect_pass "B a small cache and young scratch are KEPT; aged scratch is reaped" case_b "$OWNER"
expect_pass "C the size trigger fires only below the threshold, and a pass is capped" case_c "$REAPER" "$OWNER"
expect_pass "D an unreadable census removes nothing and fails closed" case_d "$OWNER"
expect_pass "F a job that starts mid-pass keeps its cache (the probe IS re-read)" case_f "$OWNER"
expect_pass "G the SHARED cache root re-probes the population too" case_g "$OWNER"
expect_pass "H a re-probe that cannot answer keeps the candidate and fails closed" case_h "$OWNER"
expect_pass "I a candidate bigger than the whole cap is still taken, once" case_i "$OWNER"
expect_pass "J the REAP_RC_LOG seam is honoured" case_j "$OWNER"
expect_pass "K an EXPLICIT glob matching directories but NO install is a REFUSAL" case_k "$OWNER"
expect_pass "L a shared root that IS an install is REFUSED before any delete" case_l "$OWNER"
expect_pass "L2 a shared root that CONTAINS an install is REFUSED (the parent, one token short)" case_l2 "$OWNER"
expect_pass "M cache_mb counts the SHARED root, not only the per-install .cache dirs" case_m "$OWNER"
expect_pass "N the listener's CURRENT _diag log is kept; older aged logs are reaped" case_n "$OWNER"
expect_pass "O a fresh _work keeps the cache without a literal listener argv match" case_o "$OWNER"
expect_pass "P the pool's cache root is reached from the LAYOUT, with no RUNNER_ROOT and no override" case_p "$OWNER"
expect_pass "Q zero installs + an unattributable runner process keeps the shared root (rc 3)" case_q "$OWNER"
expect_pass "R the shared root is pressure-gated: kept when warm, reaped when low, kept when unanswerable" case_r "$OWNER"
expect_pass "S aged scratch and logs are ALL reclaimed in one pass (the class cannot poison its own witness)" case_s "$OWNER"
expect_pass "T the install cache is pressure-gated on its own filesystem: warm kept, low reaped, unanswerable kept" case_t "$OWNER"
expect_pass "U a late, unattributed worker protects a known population" case_u "$OWNER"
expect_pass "V the removal is a RENAME then a delete (how=rm-quarantined, no leftover)" case_v "$OWNER"
expect_pass "W an UNSIZED candidate claims the whole per-pass cap" case_w "$OWNER"
expect_pass "X a symlinked .cache is a POLICY keep, not an abstention (rc 0, link untouched)" case_x "$OWNER"
expect_pass "Y a warm cache costs one df and no du (and says its size was not measured)" case_y "$OWNER"
expect_pass "CACHE-LIVE both live installs are pruned down to the bound, oldest entries first" case_cache_live "$OWNER"
expect_pass "CACHE-SKIP under the bound no churn; non-cache sinks keep the live rule" case_cache_skip "$OWNER"
expect_pass "CACHE-UNREADABLE an unsizeable cache is skipped, counted, and fails closed" case_cache_unreadable "$OWNER"
expect_pass "CACHE-ARMED the bound arms from --max-mb alone (the entry point forwards nothing else)" case_cache_armed "$OWNER"
expect_pass "CACHE-UNCAPPED --max-mb 0 disables the bound and NAMES the reversal" case_cache_uncapped "$OWNER"
expect_pass "CACHE-UNANSWERABLE a broken df probes the SAME verdict on a live install (rc 3, not a clean skip)" case_cache_unanswerable "$OWNER"
expect_pass "CACHE-DESCEND a unit bigger than the need is entered, not deleted whole" case_cache_descend "$OWNER"
expect_pass "CACHE-BUDGET a unit is admitted up to the REMAINING BUDGET, never up to the excess" case_cache_budget "$OWNER"
expect_pass "CACHE-NOPRUNABLE an over-bound install kept unremovable is COUNTED" case_cache_noprunable "$OWNER"
expect_pass "CACHE-EMPTYSEAM a set-but-EMPTY bound seam is a REFUSAL, not a silent 0" case_cache_emptyseam "$OWNER"

printf '\n── mutations: each arm must redden the case that covers it ──\n'
[ "$mut_ok" = 1 ] || bad "one or more mutations could not be applied (see above)"
expect_fail "A mutant: the skip-live arm deleted"                      case_a "$MUT_A"
expect_fail "B mutant: the size bound deleted"                         case_b "$MUT_B"
expect_fail "C mutant: the trigger comparison inverted"                case_c "$MUT_C" "$OWNER"
expect_fail "C2 mutant: the per-pass cap never reached"                case_c "$REAPER" "$MUT_C2"
expect_fail "D mutant: the census gate deleted"                        case_d "$MUT_D"
# E's mutant is applied HERE but asserted at the scope case itself (below), because `case_scope` is
# defined after this block — an `expect_fail` naming an undefined function is "command not found",
# which reads as a caught mutant while proving nothing.
expect_fail "F mutant: the re-probe stops RE-READING the census"         case_f "$MUT_F"
expect_fail "G mutant: the re-probe stops RE-READING (shared root arm)"  case_g "$MUT_F"
expect_fail "H mutant: the re-probe stops RE-READING (unreadable arm)"  case_h "$MUT_F"
expect_fail "I mutant: the oversized-candidate guard deleted"            case_i "$MUT_I"
expect_fail "J mutant: the log seam is ignored"                         case_j "$MUT_J"
expect_fail "K mutant: the explicit-glob refusal gate deleted"          case_k "$MUT_K"
expect_fail "L mutant: a shared root that IS an install is swept"       case_l "$MUT_L"
expect_fail "L2 mutant: a shared root CONTAINING an install is swept"   case_l2 "$MUT_L2"
expect_fail "M mutant: the shared-root reading is not counted"          case_m "$MUT_M"
expect_fail "N mutant: the newest (open) _diag log is reaped too"       case_n "$MUT_N"
expect_fail "O mutant: the argv-independent _work witness deleted"      case_o "$MUT_O"
expect_fail "P mutant: the derived shared candidate removed"             case_p "$MUT_P"
expect_fail "Q mutant: the population witness removed (vacuous liveness)" case_q "$MUT_Q"
expect_fail "R mutant: the shared free-space gate removed"               case_r "$MUT_R"
expect_fail "S mutant: the witness reads the sink's own mtime again"      case_s "$MUT_S"
expect_fail "T mutant: the install free-space gate removed"               case_t "$MUT_T"
expect_fail "B2 mutant: the _work/_temp age gate removed"                 case_b "$MUT_B2"
expect_fail "U mutant: the refreshed population verdict is discarded" case_u "$MUT_U"
expect_fail "B3 mutant: the _diag age gate removed"                        case_b "$MUT_B3"
expect_fail "V mutant: the rename that makes the path vanish is neutered"  case_v "$MUT_V"
expect_fail "W mutant: an unsized candidate claims nothing of the cap"     case_w "$MUT_W"
expect_fail "X mutant: the symlinked-cache policy arm deleted"             case_x "$MUT_X"
expect_fail "Y mutant: a warm cache is du-measured anyway"                 case_y "$MUT_Y"
expect_fail "CACHE-LIVE mutant: the live cache bound removed"            case_cache_live "$MUT_CL"
expect_fail "CACHE-UNREADABLE mutant: the unreadable-size skip removed"  case_cache_unreadable "$MUT_CU"
expect_fail "CACHE-LIVE mutant: the OLDEST-FIRST sort removed (glob order is not age order)" case_cache_live "$MUT_CS"
expect_fail "CACHE-ARMED mutant: the live-bound arming line neutered (bound stays 0 = inert fix)" case_cache_armed "$MUT_CA"
expect_fail "CACHE-UNCAPPED mutant: the disabled-bound warning removed" case_cache_uncapped "$MUT_CW"
expect_fail "CACHE-UNANSWERABLE mutant: the live unanswerable-probe arm unreachable" case_cache_unanswerable "$MUT_CN"
expect_fail "CACHE-DESCEND mutant: the descent arm forced to whole-delete" case_cache_descend "$MUT_CD"
expect_fail "CACHE-DESCEND mutant: PRUNE_MAX_DEPTH reached at depth 0" case_cache_descend "$MUT_CP"
expect_fail "CACHE-BUDGET mutant: the prune target back to the whole excess" case_cache_budget "$MUT_CB"
expect_fail "CACHE-NOPRUNABLE mutant: the counted keep removed" case_cache_noprunable "$MUT_CK"
expect_fail "CACHE-BUDGET mutant: the cap-truncation report removed (capped=0 over a cut-short prune)" case_cache_budget "$MUT_CT"
expect_fail "CACHE-EMPTYSEAM mutant: the set-but-empty seam refusal removed (bound silently 0)" case_cache_emptyseam "$MUT_CE"
expect_fail "CACHE-SKIP mutant: the live arm deleted (the keep stops NAMING the bound)" case_cache_skip "$MUT_A"

printf '\n── the BATCHED census: the population is measured per CHUNK, and one bad operand costs one chunk ──\n'
# ⛔ WHY THIS CASE EXISTS AT ALL (#4361 review, P2): every other `_diag` fixture holds one or two logs, so
# none of them crosses `CENSUS_CHUNK=256` and none could tell a batched census from a per-file one — and
# "per file" IS the defect this change removes (4 process spawns per log = the whole 30-minute pass
# budget on the measured 26 787-log installs). A case that asserts only which files were reaped cannot
# see the difference, because both spellings reap the same files; the fixture therefore COUNTS the
# `stat` invocations through a wrapper and asserts the SHAPE of the population's measurement.
STAT_COUNT_STUB="$T/stat-count-stub"
cat >"$STAT_COUNT_STUB" <<'STUB'
#!/bin/sh
n=$#
n=$(( n - 2 ))
printf '%s\n' "$n" >>"$RC_TEST_STAT_LOG"
exec stat "$@"
STUB
chmod +x "$STAT_COUNT_STUB"
# A `stat` that CANNOT answer a multi-operand call, for the chunk-fallback arm. GNU `stat` exits 1 when
# ONE operand cannot be read while still printing the others, so this is the real-world shape (a log
# that vanished between the glob and the call), not a synthetic one.
STAT_FLAKY_STUB="$T/stat-flaky-stub"
cat >"$STAT_FLAKY_STUB" <<'STUB'
#!/bin/sh
n=$#
n=$(( n - 2 ))
[ "$n" -gt 1 ] && exit 1
exec stat "$@"
STUB
chmod +x "$STAT_FLAKY_STUB"
# A `stat` whose census answer is non-numeric for EXACTLY ONE path, and only in `%b` form: the chunk
# falls back, that one entry ends up with an EMPTY cell (`_bad`), and its age is still answerable — which
# is the only shape in which the deferred-`du` arm is reached at all.
STAT_NAN_STUB="$T/stat-nan-stub"
cat >"$STAT_NAN_STUB" <<'STUB'
#!/bin/sh
fmt="$2"
n=$#
n=$(( n - 2 ))
last=""
for a in "$@"; do last="$a"; done
[ "$n" -gt 1 ] && exit 1
case "$fmt" in
    *%b*) case "$last" in *Runner_a002.log) printf 'NAN 0\n'; exit 0 ;; esac ;;
esac
exec stat "$@"
STUB
chmod +x "$STAT_NAN_STUB"
# A `du` that COUNTS its invocations, for the deferred-size arm.
DU_COUNT_STUB="$T/du-count-stub"
cat >"$DU_COUNT_STUB" <<'STUB'
#!/bin/sh
printf 'x\n' >>"$RC_TEST_DU_LOG"
exec du "$@"
STUB
chmod +x "$DU_COUNT_STUB"
# A `stat` that answers with ONE field (a timestamp) per operand. That shape, taken at face value, puts
# the MTIME in the BLOCK cell — a numeric, plausible size — which would fabricate `freed_mb` and exhaust
# the per-pass cap. The census must reject the shape and fall back to the per-file path.
STAT_ONEFIELD_STUB="$T/stat-onefield-stub"
cat >"$STAT_ONEFIELD_STUB" <<'STUB'
#!/bin/sh
n=$#
n=$(( n - 2 ))
i=0
while [ "$i" -lt "$n" ]; do printf '1796000000\n'; i=$(( i + 1 )); done
exit 0
STUB
chmod +x "$STAT_ONEFIELD_STUB"

# ── Z: a population BIGGER THAN ONE CHUNK is censused in batches, and the newest log still survives ─
case_z() { # <owner-script>
    local owner="$1" base inst out rc i n=260 singles batches
    base="$(mktemp -d "$T/z.XXXXXX")"
    inst="$base/gh-runner-z"
    mk_install "$inst"
    # 259 AGED logs (30 d) + one aged-but-NEWEST (8 d, still past the 7-day bound), so the survivor can
    # only be explained by the newest-log keep — and with 260 entries the population spans two chunks.
    # ⛔ THE NAMES ARE ZERO-PADDED SO GLOSSARY ORDER IS NUMERIC ORDER (#4361 review round 2, P2): with
    # `Runner_1..Runner_259` the glob sorts `Runner_1` FIRST and `Runner_999` LAST, so the chunk each
    # entry lands in was the opposite of what the labels said. `a001..a259` puts `a999` in the LAST
    # chunk by construction, and `a001`/`a259` are then readable as "first chunk" and "second chunk"
    # without the reader having to re-derive LC_COLLATE.
    for i in $(seq 1 259); do
        printf 'x\n' >"$inst/_diag/Runner_a$(printf '%03d' "$i").log"
        age_path "$inst/_diag/Runner_a$(printf '%03d' "$i").log" 30
    done
    printf 'newest\n' >"$inst/_diag/Runner_a999.log"
    age_path "$inst/_diag/Runner_a999.log" 8
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    : >"$base/stat.log"
    out="$(RC_TEST_STAT_LOG="$base/stat.log" REAP_RC_STAT_BIN="$STAT_COUNT_STUB" \
           RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --log-days 7 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    singles="$(awk '$1 == 1' "$base/stat.log" | wc -l | tr -d ' ')"
    batches="$(awk '$1 > 1' "$base/stat.log" | wc -l | tr -d ' ')"
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ "$batches" -ge 2 ] && echo 0 || echo 1)" \
               "the population was censused in BATCHES ($batches multi-operand \`stat\` calls for 260 logs)"
    case_check "$([ "$singles" -le 1 ] && echo 0 || echo 1)" \
               "and NOT one \`stat\` per file ($singles single-operand calls — at most the one flavour probe)"
    case_check "$(grep -qF "KEPT   $inst/_diag/Runner_a999.log reason=newest-log" <<<"$out" && echo 0 || echo 1)" \
               "the newest log — in the LAST chunk — is still KEPT by name (reason=newest-log)"
    case_check "$([ -f "$inst/_diag/Runner_a999.log" ] && echo 0 || echo 1)" "and it still exists afterwards"
    case_check "$([ ! -f "$inst/_diag/Runner_a001.log" ] && echo 0 || echo 1)" \
               "while an AGED log from the FIRST chunk was reaped (the whole population was measured)"
    case_check "$([ ! -f "$inst/_diag/Runner_a259.log" ] && echo 0 || echo 1)" \
               "and so was an AGED log from the SECOND chunk — both sides of the boundary, not just one"
    case_check "$(grep -qF 'candidates=259 ' <<<"$out" && echo 0 || echo 1)" \
               "and the census counted all 259 candidates (candidates=259)"
    return $((CASE_FAIL > 0))
}

# ── ZS: a `_diag` SYMLINK cannot win the newest-log keep (so the real newest is not reaped) ─────────
# ⛔ PRE-EXISTING BUG IN THE BLOCK THIS CHANGE REWRITES, pinned here because nothing else covered it
# (#4361 review round 2, P2): the newest scan admitted symlinks while the removal loop skips them, so a
# fresh `_diag/*.log` symlink (`ln -s` gives it a NOW mtime) took `newest_log`, protected nothing, and
# let the listener's REAL current log be aged-and-reaped — against the promise that exactly one file per
# install is kept.
case_zs() { # <owner-script>
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/zs.XXXXXX")"
    inst="$base/gh-runner-zs"
    mk_install "$inst"
    printf 'newest\n' >"$inst/_diag/Runner_a999.log"; age_path "$inst/_diag/Runner_a999.log" 8
    printf 'old\n'    >"$inst/_diag/Runner_a001.log"; age_path "$inst/_diag/Runner_a001.log" 30
    printf 'target\n' >"$base/outside.log"
    ln -s "$base/outside.log" "$inst/_diag/Runner_cur.log"
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --log-days 7)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -f "$inst/_diag/Runner_a999.log" ] && echo 0 || echo 1)" \
               "the REAL newest log survives (a fresh symlink beside it did not steal the keep)"
    case_check "$(grep -qF "KEPT   $inst/_diag/Runner_a999.log reason=newest-log" <<<"$out" && echo 0 || echo 1)" \
               "and it is the file NAMED as the newest (reason=newest-log)"
    case_check "$([ -L "$inst/_diag/Runner_cur.log" ] && echo 0 || echo 1)" "the symlink itself is never followed or removed"
    case_check "$([ ! -f "$inst/_diag/Runner_a001.log" ] && echo 0 || echo 1)" "while the AGED plain log beside them was reaped"
    return $((CASE_FAIL > 0))
}

# ── ZF: one un-answerable operand re-measures ITS CHUNK, and says so in the journal ─────────────
case_zf() { # <owner-script>
    local owner="$1" base inst out rc i
    base="$(mktemp -d "$T/zf.XXXXXX")"
    inst="$base/gh-runner-zf"
    mk_install "$inst"
    for i in 1 2 3 4 5; do
        printf 'x\n' >"$inst/_diag/Runner_${i}.log"
        age_path "$inst/_diag/Runner_${i}.log" 30
    done
    printf 'newest\n' >"$inst/_diag/Runner_999.log"
    age_path "$inst/_diag/Runner_999.log" 8
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(REAP_RC_STAT_BIN="$STAT_FLAKY_STUB" \
           RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --log-days 7 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(grep -qF "KEPT   $inst/_diag/Runner_999.log reason=newest-log" <<<"$out" && echo 0 || echo 1)" \
               "the newest log survives the fallback (reason=newest-log)"
    case_check "$([ ! -f "$inst/_diag/Runner_1.log" ] && echo 0 || echo 1)" \
               "and the aged logs are STILL reaped — one un-readable operand does not abandon the population"
    case_check "$(grep -qF 'census_fallback chunks=1' <<<"$out" && echo 0 || echo 1)" \
               "the fallback is NAMED in the journal (census_fallback chunks=1), not silent"
    return $((CASE_FAIL > 0))
}
# ── ZD: the deferred `du` is PER ENTRY — one un-answerable cell must not re-size the rest ──────────────
# ⛔ THE SHAPE THAT CAUGHT A REAL BUG (#4361 VGATE, round 3): `_need_du` is a function-local, so setting
# it in the degraded arm and never clearing it made the deferral STICKY — after ONE un-answerable cell
# every following healthy entry re-ran `du` and had its census-derived size overwritten, which is the
# per-file fork this whole change removes. The fixture needs a population where exactly ONE entry has an
# un-answerable census while its age is still answerable, and a `du` that COUNTS calls: with the reset,
# 1 call; without it, one per healthy entry after the bad one.
case_zd() { # <owner-script>
    local owner="$1" base inst out rc i du_calls
    base="$(mktemp -d "$T/zd.XXXXXX")"
    inst="$base/gh-runner-zd"
    mk_install "$inst"
    for i in 001 002 003 004 005; do
        printf 'x\n' >"$inst/_diag/Runner_a${i}.log"
        age_path "$inst/_diag/Runner_a${i}.log" 30
    done
    printf 'newest\n' >"$inst/_diag/Runner_a999.log"; age_path "$inst/_diag/Runner_a999.log" 8
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    : >"$base/du.log"
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           RC_TEST_DU_LOG="$base/du.log" REAP_RC_DU_BIN="$DU_COUNT_STUB" \
           REAP_RC_STAT_BIN="$STAT_NAN_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --log-days 7 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    du_calls="$(wc -l <"$base/du.log" | tr -d ' ')"
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ ! -f "$inst/_diag/Runner_a002.log" ] && echo 0 || echo 1)" \
               "the entry with the un-answerable CENSUS is still handled (its age was answerable)"
    case_check "$([ ! -f "$inst/_diag/Runner_a004.log" ] && echo 0 || echo 1)" \
               "and a healthy entry AFTER it is still reaped"
    case_check "$([ "$du_calls" = 1 ] && echo 0 || echo 1)" \
               "and du ran ONCE — only for the un-answerable cell ($du_calls call(s), not one per healthy entry)"
    return $((CASE_FAIL > 0))
}

# ── ZO: the DEFERRAL is the fix — every install's cache is swept BEFORE any install's logs ──────────
# ⛔ THE HEADLINE ARM HAD NO ROW (#4361 review round 4, P2), and that was measured: reverting the
# registration to an immediate `sweep_scratch` reddened NOTHING in this suite. The pass's whole failure
# was that a 26 787-log census in install 1 made install N's cache unreachable, so the ORDER is the fix —
# and the journal's own line order asserts it deterministically, with no timer and no fork budget:
# install `za`'s `_diag` lines must come AFTER install `zb`'s `.cache` line, even though `za` sorts
# first and its log arm is the expensive one.
case_zo() { # <owner-script>
    local owner="$1" base a b out rc cache_line diag_line i
    base="$(mktemp -d "$T/zo.XXXXXX")"
    a="$base/gh-runner-za"; b="$base/gh-runner-zb"
    mk_install "$a"; mk_install "$b"
    mk_cache "$b" 2
    for i in 1 2 3 4 5; do
        printf 'x\n' >"$a/_diag/Runner_o${i}.log"; age_path "$a/_diag/Runner_o${i}.log" 30
    done
    printf 'newest\n' >"$a/_diag/Runner_o999.log"; age_path "$a/_diag/Runner_o999.log" 8
    idle_work "$a"; idle_work "$b"
    mk_ps "$base/ps" "$a" idle
    printf '  4244 %s/bin/Runner.Listener run\n' "$b" >>"$base/ps"
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_MIN_CACHE_MB=1 \
           REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --log-days 7 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    cache_line="$(printf '%s\n' "$out" | grep -n "^REAPED .*$b/.cache " | head -1 | cut -d: -f1)"
    diag_line="$(printf '%s\n' "$out" | grep -n "$a/_diag/" | head -1 | cut -d: -f1)"
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ ! -e "$b/.cache" ] && echo 0 || echo 1)" "the SECOND install's cache was reaped"
    case_check "$([ ! -f "$a/_diag/Runner_o1.log" ] && echo 0 || echo 1)" "and the FIRST install's aged logs were reaped too"
    case_check "$([ -n "$cache_line" ] && [ -n "$diag_line" ] && [ "$cache_line" -lt "$diag_line" ] && echo 0 || echo 1)" \
               "and the CACHE line comes BEFORE the first LOG line (cache=$cache_line diag=$diag_line) — the deferral held"
    return $((CASE_FAIL > 0))
}

# ── ZG: a one-field census line must be REJECTED, not read as "mtime = size" ─────────────────────────
# ⛔ THE SHAPE GATE (#4361 review round 5, P2): on a line with no space, `${line##* }` returns the WHOLE
# line, so the block cell becomes the mtime — numeric, so the `_bad` guard never fires and
# `sz = mtime / 2048` fabricates ~877 000 MiB per log. Measured consequences before the gate: a false
# `freed_mb`, and `cap_reached` then keeping every later candidate `reason=pass-cap` — a fabricated
# number exhausting the one gate that stops the pass from becoming the load problem it exists to fix.
case_zg() { # <owner-script>
    local owner="$1" base inst out rc i freed
    base="$(mktemp -d "$T/zg.XXXXXX")"
    inst="$base/gh-runner-zg"
    mk_install "$inst"
    for i in 1 2 3 4 5 6; do printf 'x\n' >"$inst/_diag/Runner_g${i}.log"; done
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(REAP_RC_STAT_BIN="$STAT_ONEFIELD_STUB" \
           RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --log-days 7 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    freed="$(printf '%s\n' "$out" | sed -n 's/.*freed_mb=\([0-9]*\).*/\1/p' | tail -1)"
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(grep -qF 'census_fallback chunks=1' <<<"$out" && echo 0 || echo 1)" \
               "the mis-shaped chunk was rejected and re-measured (census_fallback chunks=1)"
    case_check "$([ -f "$inst/_diag/Runner_g1.log" ] && echo 0 || echo 1)" \
               "one log survives as the newest keep (the give-away mtime is still a usable AGE)"
    case_check "$([ ! -f "$inst/_diag/Runner_g2.log" ] && echo 0 || echo 1)" \
               "and the others were still reaped on their real per-file measurements"
    case_check "$([ -n "$freed" ] && [ "$freed" -lt 100 ] && echo 0 || echo 1)" \
               "and NO fabricated size reached the ledger (freed_mb=${freed:-?}, not ~877000 per log)"
    return $((CASE_FAIL > 0))
}

expect_pass "Z  a population bigger than one chunk is censused in BATCHES (not one stat per file)" case_z "$OWNER"
expect_fail "Z mutant: the batching removed (CENSUS_CHUNK=1 = one stat per file again)"          case_z "$MUT_Z"
expect_pass "ZF one un-answerable operand re-measures its chunk and the journal says so"        case_zf "$OWNER"
expect_fail "ZF mutant: the chunk-fallback counter removed (a silent per-file fallback)"        case_zf "$MUT_ZF"
expect_pass "ZS a _diag symlink cannot steal the newest-log keep from the real newest log"      case_zs "$OWNER"
expect_fail "ZS mutant: the newest scan admits symlinks again (the real newest is reaped)"       case_zs "$MUT_ZS"
expect_pass "ZD the deferred du is per ENTRY, not sticky (one bad cell does not re-size the rest)" case_zd "$OWNER"
expect_fail "ZD mutant: the per-entry reset removed (the deferral becomes sticky)"            case_zd "$MUT_ZD"

expect_pass "ZO every install's CACHE is swept before any install's logs (the deferral held)"    case_zo "$OWNER"
expect_fail "ZO mutant: the scratch arm back IN the install loop (cache behind logs again)"      case_zo "$MUT_ZO"

expect_pass "ZG a one-field census line is REJECTED (no mtime-equals-size fabrication)" case_zg "$OWNER"
expect_fail "ZG mutant: the census shape gate removed (the mtime becomes the size cell)"     case_zg "$MUT_ZG"

printf '\n── the owner never removes anything it was not asked to ──\n'
# ⛔ A SCOPE CASE, not a policy one: the owner is handed a tree that contains an install AND an
# unrelated neighbour, and must leave the neighbour alone. It is the shape the family has already been
# bitten by (`REAPED …/gh-runner-x//bin`, a seam one component short).
# ⛔ AND IT MUST BE THE MARKER THAT PROTECTS THE NEIGHBOUR, NOT THE SIZE BOUND (#4169 review, NOTE-3).
# The neighbour used to hold a 0 MB cache while `REAP_RC_MIN_CACHE_MB=1`, so `is_install() { true; }`
# still KEPT it as `below-min-cache` and every row stayed green: the case passed for a reason unrelated
# to what it claims to pin, and the mutant that deletes the marker test survived it. The neighbour now
# carries a cache ABOVE the bound, so only `is_install` can keep it — proven by `MUT_E` below.
case_scope() {
    local base outer out rc owner="${1:-$OWNER}"
    base="$(mktemp -d "$T/e.XXXXXX")"
    outer="$base/not-a-runner"; mkdir -p "$outer/.cache/keep"
    # 2 MB of REAL bytes: above `REAP_RC_MIN_CACHE_MB=1` below, so the SIZE bound cannot keep this
    # neighbour — only the install marker can.
    dd if=/dev/zero of="$outer/.cache/keep/blob" bs=1M count=2 >/dev/null 2>&1
    mk_install "$base/gh-runner-ok"; mk_cache "$base/gh-runner-ok" 2; idle_work "$base/gh-runner-ok"
    mk_ps "$base/ps" "$base/gh-runner-ok" idle
    # The glob matches the NEIGHBOUR too; only a marker-carrying install may be reaped.
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/*" REAP_RC_EXPLICIT=1 REAP_RC_SHARED_GLOBS="$base/no-shared" \
           REAP_RC_MIN_CACHE_MB=1 REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ -d "$outer/.cache/keep" ] && echo 0 || echo 1)" \
               "a directory matched by the glob but WITHOUT the install marker is untouched"
    case_check "$([ ! -e "$base/gh-runner-ok/.cache" ] && echo 0 || echo 1)" \
               "while the real install in the same run WAS reaped"
    return $((CASE_FAIL > 0))
}
expect_pass "E only a directory carrying bin/Runner.Listener is ever touched" case_scope
expect_fail "E mutant: the install marker test deleted"                 case_scope "$MUT_E"

# ── ZY: per-file too-young _diag lines are capped at 20 while KEPT count stays exact ───────────────
case_zy() { # <owner-script>
    local owner="$1" base inst out rc i young_lines kept_cnt
    base="$(mktemp -d "$T/zy.XXXXXX")"
    inst="$base/gh-runner-zy"
    mk_install "$inst"
    for i in $(seq 1 30); do printf 'x\n' >"$inst/_diag/Runner_y${i}.log"; done
    idle_work "$inst"
    mk_ps "$base/ps" "$inst" idle
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
           REAP_RC_GLOBS="$base/gh-runner-*" REAP_RC_EXPLICIT=1 \
           REAP_RC_SHARED_GLOBS="$base/no-shared" REAP_RC_STATE_DIR="$base/state" \
           bash "$owner" --apply --log-days 7 2>&1)"; rc=$?
    [ -n "${DRC_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    young_lines="$(printf '%s\n' "$out" | grep -c 'reason=too-young (newer than 7d)$' || true)"
    kept_cnt="$(printf '%s\n' "$out" | grep '^reap-runner-cache: SUMMARY ' | sed -n 's/.* kept=\([0-9]*\).*/\1/p' | tail -1)"
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$([ "$young_lines" = 20 ] && echo 0 || echo 1)" "per-file too-young lines capped at 20 (got $young_lines)"
    case_check "$(grep -qF 'summary_too_young_suppressed=10' <<<"$out" && echo 0 || echo 1)" \
               "summary discloses suppressed=10"
    case_check "$([ "$kept_cnt" = 30 ] && echo 0 || echo 1)" "exact kept=30 preserved (got ${kept_cnt:-?})"
    return $((CASE_FAIL > 0))
}
expect_pass "ZY >25 young _diag logs cap per-file output at 20 with exact KEPT count" case_zy "$OWNER"

# A new destructive caller needs an explicit classification and a corresponding fixture.
check_removal_sites() {
    local sites
    sites="$(awk '/^[[:space:]]*(reap_one|atomic_free)[[:space:]]/ { $1=$1; print }' "$1" | LC_ALL=C sort)" || return 1
    [ "$sites" = 'atomic_free "$e"
atomic_free "$path"
reap_one "$cache" "${sz2:-?}" cache "$d"
reap_one "$e" "${sz2:-?}" shared-cache "-"
reap_one "$f" "${sz:-?}" diag "$d"
reap_one "$f" "${sz:-?}" scratch "$d"' ]
}
expect_pass "all removal sites classified" check_removal_sites "$OWNER"
{ cat "$OWNER" && printf '    atomic_free "$extra"\n'; } >"$T/unclassified.sh" || exit 1
expect_fail "unclassified removal is detected" check_removal_sites "$T/unclassified.sh"

# Model ps selection, including a different user's worker. Omitting 'a' hides that row.
case_versioned() {
    local owner="$1" base inst idle out rc user
    base="$(mktemp -d "$T/versioned.XXXXXX")"
    inst="$base/gh-runner-a.1"; idle="$base/gh-runner-a.1-2"
    mk_install "$inst"; mk_install "$idle"
    mv "$inst/bin" "$inst/bin.2.338.2"
    ln -s bin.2.338.2 "$inst/bin"
    printf 'job\n' >"$inst/_work/_temp/old"; age_path "$inst/_work/_temp/old" 10
    printf 'log\n' >"$inst/_diag/old.log"; age_path "$inst/_diag/old.log" 10
    : >"$inst/_diag/new.log"
    mkdir -p "$base/_cache/pip"
    cat >"$base/ps-users" <<'PS'
#!/bin/sh
case "$*" in
    "-p 8 -o comm="|"-p 9 -o comm="|"-p 10 -o comm=") echo grep; exit 0 ;;
esac
cat "$RC_TEST_PS_TABLE"
case " $* " in
    *" -axww "*) cat "$RC_TEST_PS_TABLE.workers" ;;
    *) grep '^cmux ' "$RC_TEST_PS_TABLE.users" | cut -d' ' -f2- ;;
esac
PS
    chmod +x "$base/ps-users"
    mk_ps "$base/ps" "$inst" idle
    printf '  7 %s/bin/Runner.Listener run\n  8 grep %s/bin/Runner.Worker\n' "$idle" "$idle" >>"$base/ps"
    printf '  9 %s -F %s/bin/Runner.Worker\n  10 grep -F %s/bin/Runner.Worker\n' "$(command -v grep)" "$idle" "$idle" >>"$base/ps"
    for user in cmux ci-runner; do
        mk_cache "$inst" 2; mk_cache "$idle" 2
        printf '%s 91 %s/bin.2.338.2/Runner.Worker spawnclient 1 2\n' "$user" "$inst" >"$base/ps.users"
        cut -d' ' -f2- "$base/ps.users" >"$base/ps.workers"
        out="$(PS_STUB="$base/ps-users" run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        case_check "$([ "$rc" = 0 ] && grep -Fq "INSTALL $inst cache_mb=2 live=yes reason=worker-running" <<<"$out" && echo 0 || echo 1)" "$user versioned worker wins over stale work and listener"
        case_check "$([ -f "$inst/.cache/pip/blob" ] && [ -f "$inst/_work/_temp/old" ] && [ -f "$inst/_diag/old.log" ] && [ -f "$inst/_diag/new.log" ] && [ -d "$base/_cache/pip" ] && echo 0 || echo 1)" "$user keeps cache, scratch, diagnostics and shared entries"
        case_check "$([ ! -e "$idle/.cache" ] && echo 0 || echo 1)" "idle sibling still reclaims under pressure despite unrelated grep"
    done
    # Later probes use the ordinary listener-only table.
    mk_ps "$base/ps" "$inst" idle
    printf ' 93 %s/bin.2.330.0/Runner.Worker (deleted)\n' "$inst" >"$base/old"
    out="$(run_owner "$owner" "$base" "$base/old" --apply --min-cache-mb 1)"; rc=$?
    case_check "$([ "$rc" = 0 ] && [ -f "$inst/.cache/pip/blob" ] && grep -Fq 'live=yes reason=worker-running' <<<"$out" && echo 0 || echo 1)" "deleted worker remains live after update"
    printf '%s\n%s\n' "$base/ps" "$base/old" >"$base/seq"
    out="$(RC_TEST_PS_SEQ="$base/seq" RC_TEST_PS_SEQ_N="$base/n" PS_STUB="$PS_SEQ_STUB" run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    case_check "$([ "$rc" = 0 ] && [ -f "$inst/.cache/pip/blob" ] && grep -Fq 'reason=toctou:worker-running' <<<"$out" && echo 0 || echo 1)" "deleted worker protects the slot on refresh"
    printf ' 92 dotnet %s/bin.2.330.0/Runner.Worker.dll (deleted)\n' "$inst" >>"$base/ps"
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    case_check "$([ "$rc" = 0 ] && [ -f "$inst/.cache/pip/blob" ] && grep -Fq 'live=yes reason=worker-running' <<<"$out" && echo 0 || echo 1)" "old deleted DLL survives a second pass after bin moves"
    return $((CASE_FAIL > 0))
}

case_unknown() {
    local owner="$1" base inst out rc mode
    for mode in work malformed unassigned late ambiguous refreshed multiple; do
        base="$(mktemp -d "$T/unknown.XXXXXX")"
        inst="$base/gh-runner-a"
        mk_install "$inst"; mk_cache "$inst" 2; mkdir -p "$base/_cache/pip"
        : >"$inst/_diag/new.log"
        : >"$inst/_diag/old.log"; age_path "$inst/_diag/old.log" 10
        : >"$inst/_work/_temp/old"; age_path "$inst/_work/_temp/old" 10
        mk_ps "$base/ps" "$inst" idle
        case "$mode" in
            work) chmod 000 "$inst/_work"; if [ -r "$inst/_work" ]; then chmod 700 "$inst/_work"; mv "$inst/_work" "$inst/hidden"; ln -s missing "$inst/_work"; fi ;;
            malformed) printf 'not a process\n' >"$base/ps" ;;
            unassigned) printf ' 42 /outside/bin.2.338.2/Runner.Worker\n' >>"$base/ps" ;;
            late) printf ' 42 ./Runner.Worker spawnclient\n' >"$base/late" ;;
            multiple) printf ' 91 %s/bin/Runner.Worker %s/bin/Runner.Listener\n' "$inst" "$inst" >"$base/ps" ;;
            ambiguous|refreshed)
                ln -s "$inst" "$base/Runner.Listener link"
                printf ' 91 %s/Runner.Listener link/bin.2.338.2/Runner.Worker spawnclient\n' "$base" >"$base/late"
                [ "$mode" = ambiguous ] && cp "$base/late" "$base/ps" ;;
        esac
        printf '%s\n%s\n' "$base/ps" "$base/late" >"$base/seq"
        [ -f "$base/late" ] || cp "$base/ps" "$base/late"
        out="$(RC_TEST_PS_SEQ="$base/seq" RC_TEST_PS_SEQ_N="$base/n" PS_STUB="$PS_SEQ_STUB" run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        if [ "$mode" = work ] && [ ! -L "$inst/_work" ]; then chmod 700 "$inst/_work"; fi
        case_check "$([ -f "$inst/_diag/old.log" ] && [ -f "$inst/_diag/new.log" ] && { [ -f "$inst/_work/_temp/old" ] || [ -f "$inst/hidden/_temp/old" ]; } && echo 0 || echo 1)" "$mode keeps scratch and diagnostics"
        case_check "$([ "$rc" = 3 ] && [ -f "$inst/.cache/pip/blob" ] && [ -d "$base/_cache/pip" ] && grep -Eq 'live=unknown|reason=toctou:unattributed-runner-process' <<<"$out" && echo 0 || echo 1)" "$mode evidence defers both removal paths with a diagnostic"
    done
    return $((CASE_FAIL > 0))
}

# Break work visibility or ps only after an idle reading.
case_late_unknown() {
    local owner="$1" base inst out rc mode reason
    for mode in work malformed; do
        base="$(mktemp -d "$T/late.XXXXXX")"
        inst="$base/gh-runner-a"
        mk_install "$inst"; mk_cache "$inst" 2; mkdir -p "$base/_cache/pip"
        mk_ps "$base/ps" "$inst" idle
        cat >"$base/ps-change" <<'PS'
#!/bin/sh
base=$(dirname "$0")
if [ -e "$base/read" ]; then
    if [ "$CHANGE" = malformed ]; then echo invalid; exit 0; fi
    if [ -d "$base/gh-runner-a/_work" ]; then
        mv "$base/gh-runner-a/_work" "$base/hidden" || exit 1
        ln -s missing "$base/gh-runner-a/_work" || exit 1
    fi
fi
: >"$base/read"
cat "$RC_TEST_PS_TABLE"
PS
        chmod +x "$base/ps-change"
        out="$(CHANGE="$mode" PS_STUB="$base/ps-change" run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        reason=toctou:work-unreadable
        [ "$mode" = malformed ] && reason=toctou-census-unreadable
        case_check "$([ "$rc" = 3 ] && grep -Fq 'live=no reason=idle-listener' <<<"$out" && echo 0 || echo 1)" "$mode changes from idle to unknown"
        case_check "$([ -f "$inst/.cache/pip/blob" ] && grep -Fq "$inst/.cache reason=$reason" <<<"$out" && echo 0 || echo 1)" "$mode refresh protects the installation"
        case_check "$([ -d "$base/_cache/pip" ] && grep -Fq "$base/_cache/pip reason=$reason" <<<"$out" && echo 0 || echo 1)" "$mode refresh protects the shared entry"
    done
    return $((CASE_FAIL > 0))
}
expect_pass "late loss of evidence keeps local and shared data" case_late_unknown "$OWNER"
if apply_mutation "$OWNER" "$T/lost-unknown.sh" 's/\[ "$rc" = 1 \] || return "$rc"/[ "$rc" != 0 ] || return 0/'; then
    expect_fail "mutant loses a shared consumer with unknown work" case_late_unknown "$T/lost-unknown.sh"
else
    bad "stale shared-consumer mutation"
fi

case_uv() {
    local owner="$1" base inst out rc mode
    for mode in idle live; do
        base="$(mktemp -d "$T/uv.XXXXXX")"
        inst="$base/gh-runner-a"
        mk_install "$inst"; mk_cache "$inst" 3
        mv "$inst/.cache/pip" "$inst/.cache/uv"
        mkdir -p "$base/_cache/uv"; : >"$base/_cache/uv/lock"
        mk_ps "$base/ps" "$inst" "$mode"
        out="$(REAP_RC_LIVE_CACHE_CAP_MB=1 run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        case_check "$([ "$rc" = 0 ] && [ -f "$inst/.cache/uv/blob" ] && [ -f "$base/_cache/uv/lock" ] && grep -Fq 'reason=uv-managed' <<<"$out" && echo 0 || echo 1)" "$mode uv trees require managed maintenance"
    done
    return $((CASE_FAIL > 0))
}

case_alias() {
    local owner="$1" base inst out rc path
    base="$(mktemp -d "$T/alias.XXXXXX")"
    inst="$base/gh-runner-a"
    mk_install "$inst"; mk_cache "$inst" 2
    ln -s "$inst" "$base/gh-runner-alias"
    for path in "$inst" "$base/gh-runner-alias"; do
        printf ' 42 %s/bin.2.338.2/Runner.Worker\n' "$path" >"$base/ps"
        out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        case_check "$([ "$rc" = 0 ] && [ -f "$inst/.cache/pip/blob" ] && grep -Fq 'live=yes reason=worker-running' <<<"$out" && grep -Fq 'installs=1' <<<"$out" && echo 0 || echo 1)" "one protected physical slot for worker path $path"
    done
    return $((CASE_FAIL > 0))
}
case_custom_uv() {
    local owner="$1" base inst out rc mode
    for mode in live idle; do
        base="$(mktemp -d "$T/custom.XXXXXX")"
        inst="$base/gh-runner-a"
        mk_install "$inst"; mk_cache "$inst" 2
        mkdir -p "$base/_cache/custom" "$inst/.cache/python/wheels"
        : >"$inst/.cache/python/wheels/CACHEDIR.TAG"
        : >"$base/_cache/custom/lock"
        mk_ps "$base/ps" "$inst" "$mode"
        out="$(UV_CACHE_DIR="$base/_cache/custom" REAP_RC_LIVE_CACHE_CAP_MB=1 run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        case_check "$([ "$rc" = 0 ] && [ -f "$base/_cache/custom/lock" ] && [ -f "$inst/.cache/pip/blob" ] && [ -f "$inst/.cache/python/wheels/CACHEDIR.TAG" ] && grep -Fq 'reason=uv-managed' <<<"$out" && echo 0 || echo 1)" "$mode protects a configured shared path and nested managed cache"
    done
    return $((CASE_FAIL > 0))
}
expect_pass "aliases never bypass live detection" case_alias "$OWNER"
expect_pass "custom uv cache boundaries" case_custom_uv "$OWNER"
expect_pass "versioned workers across accounts" case_versioned "$OWNER"
expect_pass "unknown at census and recheck" case_unknown "$OWNER"
expect_pass "defer uv on live, idle and shared paths" case_uv "$OWNER"
case_no_install() {
    local owner="$1" base out rc
    base="$(mktemp -d "$T/empty.XXXXXX")"
    mkdir -p "$base/_cache/pip"
    printf ' 1 /sbin/init\n' >"$base/ps"
    out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" \
        REAP_RC_GLOBS="$base/no-install" REAP_RC_EXPLICIT=0 \
        REAP_RC_SHARED_GLOBS="$base/_cache" REAP_RC_STATE_DIR="$base/state" \
        bash "$owner" --apply 2>&1)"; rc=$?
    case_check "$([ "$rc" = 0 ] && [ -d "$base/_cache/pip" ] && grep -Fq 'reason=no-runner-install' <<<"$out" && echo 0 || echo 1)" "shared data stays on a host without runners"
    return $((CASE_FAIL > 0))
}
expect_pass "no installs, no shared changes" case_no_install "$OWNER"

case_final_edges() {
    local owner="$1" base inst out rc read_at tag
    base="$(mktemp -d "$T/edges.XXXXXX")"
    inst="$base/gh-runner-a"; mk_install "$inst"; mk_cache "$inst" 2
    printf '#!/bin/sh\nexit 0\n' >"$base/tool"; chmod +x "$base/tool"
    printf ' 91 %s/tool /alias/bin.2.338.2/Runner.Worker spawnclient 1 2\n' "$base" >"$base/ps"
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    case_check "$([ "$rc" = 3 ] && grep -Fq 'live=unknown' <<<"$out" && [ -f "$inst/.cache/pip/blob" ] && echo 0 || echo 1)" \
        "an executable prefix cannot disprove an ambiguous worker alias (rc=$rc)"
    cat >"$base/last-ps" <<'STUB'
#!/bin/sh
echo x >>"$RC_TEST_PS_TABLE.read"
if [ "$(wc -l <"$RC_TEST_PS_TABLE.read")" -eq "$READ_AT" ]; then
    : >"$TAG"
fi
cat "$RC_TEST_PS_TABLE"
STUB
    chmod +x "$base/last-ps"
    # Read 1 selects the candidate. Reads 2 and 3 bracket the recursive scan.
    for read_at in 2 3; do
        inst="$base/slot-$read_at/gh-runner-a"; mk_install "$inst"; mk_cache "$inst" 2
        mk_ps "$base/ps" "$inst" idle
        : >"$base/ps.read"
        tag="$inst/.cache/CACHEDIR.TAG"
        [ "$read_at" = 2 ] && tag="$inst/.cache/pip/CACHEDIR.TAG"
        out="$(READ_AT="$read_at" TAG="$tag" PS_STUB="$base/last-ps" \
            run_owner "$owner" "${inst%/*}" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        case_check "$([ "$rc" = 0 ] && [ -f "$tag" ] && [ -f "$inst/.cache/pip/blob" ] &&
            grep -Fq 'reason=uv-managed' <<<"$out" && echo 0 || echo 1)" \
            "a tag at ${tag#"$inst"/} during census $read_at protects the cache (rc=$rc)"
    done
    return $((CASE_FAIL > 0))
}
expect_pass "final boundaries" case_final_edges "$OWNER"

case_spaced_worker() {
    local owner="$1" base inst out rc cmd pid
    base="$(mktemp -d "$T/spaced.XXXXXX")"
    inst="$base/gh-runner-a"
    mk_install "$inst"; mk_cache "$inst" 2
    ln -s "$inst" "$base/runner link"
    mkdir -p "$base/_cache/pip"
    : >"$inst/_work/_temp/old"; age_path "$inst/_work/_temp/old" 10
    : >"$inst/_diag/old.log"; age_path "$inst/_diag/old.log" 10
    : >"$inst/_diag/new.log"
    for cmd in "$base/runner link/bin.2.338.2/Runner.Worker" "dotnet $base/runner link/bin/Runner.Worker.dll"; do
        mk_ps "$base/ps" "$inst" idle
        pid=91
        [[ "$cmd" != "dotnet "* ]] || pid=92
        printf ' %s %s spawnclient 1 2 %s/run.sh\n' "$pid" "$cmd" "$base" >>"$base/ps"
        out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        case_check "$([ "$rc" = 0 ] && grep -Fq 'live=yes reason=worker-running' <<<"$out" &&
            [ -f "$inst/.cache/pip/blob" ] && [ -f "$inst/_work/_temp/old" ] &&
            [ -f "$inst/_diag/old.log" ] && [ -d "$base/_cache/pip" ] && echo 0 || echo 1)" \
            "spaced worker protects all sinks ($cmd)"
    done
    printf ' 91 %s/missing link/bin/Runner.Worker spawnclient\n' "$base" >"$base/ps"
    out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    case_check "$([ "$rc" = 3 ] && grep -Fq 'live=unknown' <<<"$out" && [ -f "$inst/.cache/pip/blob" ] && echo 0 || echo 1)" \
        "an unresolved spaced alias is unknown"
    return $((CASE_FAIL > 0))
}

# Keep the child alive through every refresh. Its argv[0] contains a space
# followed by slot B, but the executable belongs to slot A.
run_dotnet_case() (
    local child="" attempt table="$base/active" rc
    cd "$base" || exit 1
    trap '
        if [ -n "$child" ]; then
            kill "$child" 2>/dev/null
            wait "$child" 2>/dev/null
        fi
        if [[ "$mode" = hidden* ]]; then chmod 700 "$base/dotnet " || exit 1; fi
    ' EXIT
    if [ "$source" = linux ]; then
        mkdir -p "$a/bin.2.338.2" && cp "$(command -v sleep)" "$cmd" || exit 1
        "$cmd" 60 & child=$!
        for attempt in 1 2 3 4 5; do
            ps -ww -p "$child" -o pid=,command= >"$base/active" || exit 1
            grep -Fq "$cmd 60" "$base/active" && break
        done
        grep -Fq "$cmd 60" "$base/active" || exit 1
        table=child
    fi
    case "$mode" in
        hidden*) chmod 000 "$base/dotnet " || exit 1 ;;
        unlinked*) rm "$alias" || exit 1 ;;
    esac
    printf '%s\n' "$table" >>"$base/seq" || exit 1
    RC_TEST_CHILD="$child" REAP_RC_LIVE_CACHE_CAP_MB="$cap" RC_TEST_PS_SEQ="$base/seq" \
        RC_TEST_PS_SEQ_N="$base/n" PS_STUB="$PS_SEQ_STUB" \
        run_owner "$owner" "$base" "$base/idle" --apply --min-cache-mb 1
    rc=$?
    if [ -n "$child" ]; then kill -0 "$child" || exit 1; fi
    exit "$rc"
)

case_dotnet() {
    local owner="$1" mode phase base a b alias cmd pid out rc reason cap source variant
    for variant in alias alias-dll exec untracked relative relative-dll hidden hidden-dll unlinked unlinked-dll \
        linux-alias linux-relative linux-relative-dll linux-hidden linux-hidden-dll linux-unlinked linux-unlinked-dll \
        runtime roll listener mixed grep config native bare impostor missing normal padded; do
        source=fixture
        if [[ "$variant" = linux-* ]]; then
            [[ "$OSTYPE" = linux* ]] || continue
            source=linux
        fi
        mode="${variant#linux-}"
        for phase in initial refresh; do
            base="$(mktemp -d "$T/dotnet.XXXXXX")" || return 1
            a="$base/gh-runner-a"; b="$base/gh-runner-b"
            mk_install "$a"; mk_install "$b"; mk_cache "$a" 2; mk_cache "$b" 2
            mkdir -p "$base/_cache/pip"
            : >"$base/_cache/pip/blob"
            : >"$a/_work/_temp/old"; age_path "$a/_work/_temp/old" 10
            : >"$a/_diag/old.log"; age_path "$a/_diag/old.log" 10
            : >"$a/_diag/new.log"
            mk_ps "$base/idle" "$a" idle
            case "$mode" in
                alias|alias-dll|exec|untracked|relative*|hidden*|unlinked*)
                    alias="$base/dotnet $b"
                    [ "$mode" != exec ] || alias="$base/dotnet exec $b"
                    mkdir -p "${alias%/*}" || return 1
                    if [ "$mode" = untracked ]; then
                        mkdir "$alias" || return 1
                    else
                        ln -s "$a" "$alias" || return 1
                    fi
                    cmd="$alias/bin.2.338.2/Runner.Worker"
                    if [[ "$mode" = relative* ]]; then cmd="./${cmd#"$base"/}"; fi
                    if [[ "$mode" = *-dll ]]; then cmd="$cmd.dll"; fi ;;
                runtime) cmd="dotnet exec --runtimeconfig Runner.Worker.runtimeconfig.json Runner.Worker.dll spawnclient 1 2" ;;
                roll) cmd="dotnet --roll-forward Major Runner.Worker.dll" ;;
                listener|mixed) cmd="dotnet --roll-forward Major Runner.Listener.dll" ;;
                grep) cmd="grep Runner.Worker.dll file" ;;
                config) cmd="dotnet exec --runtimeconfig Runner.Worker.runtimeconfig.json other.dll" ;;
                native) cmd="dotnet $b/bin/Runner.Worker" ;;
                bare) cmd="dotnet Runner.Worker.dll" ;;
                normal|padded|impostor|missing) cmd="dotnet $b/bin/Runner.Worker.dll" ;;
            esac
            pid=91
            case "$mode" in
                grep) pid=94 ;;
                missing) pid=95 ;;
                padded) pid=96 ;;
                normal|native|bare|runtime|roll|listener|mixed|config) pid=92 ;;
            esac
            printf '%s %s\n' "$pid" "$cmd" >"$base/active"
            cap=0
            if [ "$mode" = mixed ]; then
                printf '93 %s/bin/Runner.Worker spawnclient\n' "$a" >>"$base/active"
                cap=1
            fi
            reason="live=unknown reason=unattributed-runner-process"
            if [ "$phase" = refresh ]; then
                printf '%s\n' "$base/idle" >"$base/seq"
                reason="reason=toctou:unattributed-runner-process"
            fi
            out="$(run_dotnet_case)"; rc=$?
            case "$mode" in
                normal|padded|grep|config)
                    case_check "$([ "$rc" = 0 ] && grep -Fq "REAPED $a/.cache" <<<"$out" &&
                        [ ! -e "$a/.cache" ] && [ ! -e "$a/_work/_temp/old" ] && [ ! -e "$a/_diag/old.log" ] &&
                        echo 0 || echo 1)" "$mode $phase allows idle sibling cleanup"
                    if [ "$mode" = normal ] || [ "$mode" = padded ]; then
                        case_check "$([ -f "$b/.cache/pip/blob" ] && grep -Fq 'worker-running' <<<"$out" &&
                            echo 0 || echo 1)" "$mode $phase attributes the DLL to its slot"
                    fi ;;
                *)
                    case_check "$([ "$rc" = 3 ] && grep -Fq "$reason" <<<"$out" &&
                        [ -f "$a/.cache/pip/blob" ] && [ -f "$a/_work/_temp/old" ] &&
                        [ -f "$a/_diag/old.log" ] && [ -f "$base/_cache/pip/blob" ] &&
                        echo 0 || echo 1)" "$variant $phase protects all sinks as unattributed (rc=$rc)" ;;
            esac
        done
    done
    return $((CASE_FAIL > 0))
}

case_grep_rows() {
    local owner="$1" base a b cmd pid out rc
    base="$(mktemp -d "$T/grep.XXXXXX")" || return 1
    a="$base/gh-runner-a"; b="$base/gh-runner-b"
    mk_install "$a"; mk_install "$b"
    for cmd in "grep $a/bin/Runner.Worker $b/bin/Runner.Listener" \
        "grep bin/Runner.Worker file" "grep -F [Runner.Worker]" \
        "grep ./bin/Runner.Worker file" "grep tools/bin/Runner.Worker file" \
        "grep -F ../bin/Runner.Listener"; do
        # The PID selects plain, padded or absolute grep, a worker, then a failed lookup.
        for pid in 97 93 94 91 95; do
            mk_cache "$a" 2 || return 1
            printf '%s %s\n' "$pid" "$cmd" >"$base/ps"
            out="$(run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
            if [ "$pid" = 97 ] || [ "$pid" = 93 ] || [ "$pid" = 94 ]; then
                case_check "$([ "$rc" = 0 ] && [ ! -e "$a/.cache" ] &&
                    grep -Fq "REAPED $a/.cache" <<<"$out" && echo 0 || echo 1)" \
                    "verified grep permits cleanup ($pid $cmd, rc=$rc)"
            else
                case_check "$([ "$rc" = 3 ] && [ -f "$a/.cache/pip/blob" ] &&
                    grep -Fq 'live=unknown reason=unattributed-runner-process' <<<"$out" && echo 0 || echo 1)" \
                    "unverified grep protects the cache ($pid $cmd, rc=$rc)"
            fi
        done
    done
    return $((CASE_FAIL > 0))
}

case_census_input() {
    local owner="$1" base inst out rc mode
    base="$(mktemp -d "$T/input.XXXXXX")"
    inst="$base/gh-runner-a"
    mk_install "$inst"; mk_cache "$inst" 2; mkdir -p "$base/_cache/pip"
    # Force the old here-string past the pipe threshold. Only the child is limited.
    awk -v d="$inst" 'BEGIN {for (i=1; i<=1600; i++) print i, d "/bin/Runner.Listener"; print 1601, d "/bin/Runner.Worker"}' >"$base/ps"
    out="$(trap '' XFSZ; ulimit -f 4 || exit 1
        run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    case_check "$([ "$rc" = 0 ] && grep -Fq 'live=yes reason=worker-running' <<<"$out" &&
        [ -f "$inst/.cache/pip/blob" ] && [ -d "$base/_cache/pip" ] && echo 0 || echo 1)" \
        "a file-size limit cannot erase the worker at the end of a large census"
    # The trailer must be the last complete row, with no bytes following it.
    cat >"$base/awk" <<'STUB'
#!/bin/sh
case "$*" in
    *observed*)
        # Drain ps before injecting a trailer so SIGPIPE cannot mask parser bugs.
        case "$INPUT_FAULT" in
            truncated) "$REAL_AWK" "$@" | sed '/^observed$/d' ;;
            failed) "$REAL_AWK" "$@"; exit 1 ;;
            dual-short|dual-swapped|dual-empty|token-pid|token-kind)
                cat >/dev/null || exit 1
                case "$INPUT_FAULT" in
                    dual-short) printf 'dual 91 worker\ndual-raw %s\n' "$SLOT" ;;
                    dual-swapped) printf 'dual 91 worker\ndual-alt ?\ndual-raw ?\n' ;;
                    dual-empty) printf 'dual 91 worker\ndual-raw ?\ndual-alt \n' ;;
                    token-pid) printf 'token worker invalid\n' ;;
                    token-kind) printf 'token unknown 91\n' ;;
                esac
                printf 'observed\n' ;;
            trailing|partial)
                cat >/dev/null || exit 1
                printf 'observed\nworker 91 %s' "$SLOT"
                if [ "$INPUT_FAULT" = trailing ]; then printf '\n'; fi ;;
        esac ;;
    *) exec "$REAL_AWK" "$@" ;;
esac
STUB
    chmod +x "$base/awk"
    for mode in truncated failed trailing partial dual-short dual-swapped dual-empty token-pid token-kind; do
        mk_cache "$inst" 2; mkdir -p "$base/_cache/pip"
        mk_ps "$base/ps" "$inst" idle
        out="$(REAL_AWK="$(command -v awk)" PATH="$base:$PATH" INPUT_FAULT="$mode" SLOT="$inst" \
            run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        case_check "$([ "$rc" = 3 ] && grep -Fq 'census=unreadable' <<<"$out" &&
            [ -f "$inst/.cache/pip/blob" ] && [ -d "$base/_cache/pip" ] && echo 0 || echo 1)" \
            "$mode census input cannot authorize deletion"
    done
    return $((CASE_FAIL > 0))
}

case_shared_overlap() {
    local owner="$1" base busy idle other shared out rc suffix
    for suffix in .cache .cache/pip; do
        base="$(mktemp -d "$T/overlap.XXXXXX")"
        busy="$base/gh-runner-a"; idle="$base/gh-runner-b"; other="$base/gh-runner-c"
        mk_install "$busy"; mk_install "$idle"; mk_install "$other"
        mk_cache "$idle" 2; mk_cache "$other" 2; mk_ps "$base/ps" "$busy" live
        shared="$idle/$suffix"
        out="$(RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$PS_STUB" REAP_RC_GLOBS="$base/gh-runner-*" \
            REAP_RC_SHARED_GLOBS="$shared" REAP_RC_STATE_DIR="$base/state" \
            bash "$owner" --apply --min-cache-mb 1 2>&1)"; rc=$?
        case_check "$([ "$rc" = 0 ] && grep -Fq "SKIPPED-LIVE $shared " <<<"$out" &&
            [ -f "$idle/.cache/pip/blob" ] && [ ! -e "$other/.cache" ] && echo 0 || echo 1)" \
            "busy consumer protects overlapping $suffix only"
    done
    return $((CASE_FAIL > 0))
}

case_shared_ancestors() {
    local owner="$1" base inst shared mode ps out rc
    for mode in tagged uv aliased late plain; do
        base="$(mktemp -d "$T/ancestors.XXXXXX")"
        inst="$base/gh-runner-a"; mk_install "$inst"; mk_ps "$base/ps" "$inst" idle
        shared="$inst/.cache/pip"
        ps="$PS_STUB"
        case "$mode" in
            tagged) mkdir -p "$inst/.cache"; : >"$inst/.cache/CACHEDIR.TAG" ;;
            uv) shared="$inst/.cache/uv/archive-v0" ;;
            aliased)
                mkdir -p "$inst/.cache/uv"
                ln -s "$inst/.cache/uv" "$base/link"
                shared="$base/link/archive-v0" ;;
            late)
                ps="$base/refresh"
                cat >"$ps" <<'STUB'
#!/bin/sh
if [ -f "$RC_TEST_PS_TABLE.read" ]; then : >"$TAG"; fi
: >"$RC_TEST_PS_TABLE.read"
cat "$RC_TEST_PS_TABLE"
STUB
                chmod +x "$ps" ;;
        esac
        mkdir -p "$shared"; : >"$shared/blob"
        out="$(TAG="$inst/.cache/CACHEDIR.TAG" RC_TEST_PS_TABLE="$base/ps" REAP_RC_PS_BIN="$ps" REAP_RC_GLOBS="$inst" \
            REAP_RC_SHARED_GLOBS="$shared" REAP_RC_STATE_DIR="$base/state" \
            bash "$owner" --apply 2>&1)"; rc=$?
        if [ "$mode" = plain ]; then
            case_check "$([ "$rc" = 0 ] && [ ! -e "$shared/blob" ] && grep -Fq 'reaped=1' <<<"$out" && echo 0 || echo 1)" \
                "an unprotected overlapping shared root remains reclaimable"
        else
            case_check "$([ "$rc" = 0 ] && [ -f "$shared/blob" ] && grep -Fq 'reason=uv-managed' <<<"$out" &&
                grep -Fq 'reaped=0' <<<"$out" && echo 0 || echo 1)" "$mode ancestor protects a nested shared root"
        fi
    done
    return $((CASE_FAIL > 0))
}

case_late_tag() {
    local owner="$1" base inst out rc mode tag blob
    for mode in idle shared live; do
        base="$(mktemp -d "$T/tag.XXXXXX")"
        inst="$base/gh-runner-a"; mk_install "$inst"; mk_ps "$base/ps" "$inst" "$mode"
        case "$mode" in
            idle) mk_cache "$inst" 2; tag="$inst/.cache/pip"; blob="$tag/blob" ;;
            shared) tag="$base/_cache"; mkdir -p "$tag/pip"; blob="$tag/pip/blob"; : >"$blob" ;;
            live) mk_cache_entries "$inst" 3 1; tag="$inst/.cache"; blob="$tag/ent3/blob" ;;
        esac
        # Trigger after selection, on the fresh census or on sizing the oldest live unit.
        cat >"$base/probe" <<'STUB'
#!/bin/sh
if [ "$1" = -sk ]; then
    if [ "$2" = "$TAG_DIR/ent3" ]; then : >"$TAG_DIR/CACHEDIR.TAG"; fi
    exec du "$@"
fi
if [ "$MODE" != live ] && [ -f "$RC_TEST_PS_TABLE.read" ]; then : >"$TAG_DIR/CACHEDIR.TAG"; fi
: >"$RC_TEST_PS_TABLE.read"
cat "$RC_TEST_PS_TABLE"
STUB
        chmod +x "$base/probe"
        out="$(MODE="$mode" TAG_DIR="$tag" PS_STUB="$base/probe" REAP_RC_DU_BIN="$base/probe" \
            REAP_RC_LIVE_CACHE_CAP_MB=1 run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
        case_check "$([ "$rc" = 0 ] && [ -f "$tag/CACHEDIR.TAG" ] && [ -f "$blob" ] &&
            grep -Fq 'reason=uv-managed' <<<"$out" && grep -Fq 'reaped=0' <<<"$out" && echo 0 || echo 1)" \
            "$mode keeps a cache tagged after selection"
    done
    return $((CASE_FAIL > 0))
}

case_live_scan() {
    local owner="$1" mode="$2" base inst oldest out rc reason
    base="$(mktemp -d "$T/live-scan.XXXXXX")" || return 1
    inst="$base/gh-runner-a"; mk_install "$inst"; mk_ps "$base/ps" "$inst" live
    mk_cache_entries "$inst" 5 1
    oldest="$inst/.cache/ent5"
    # Change the evidence after find visits the oldest candidate but before it returns.
    cat >"$base/find" <<'STUB'
#!/bin/sh
"$REAL_FIND" "$@" || exit 1
[ "$1" = "$OLDEST" ] || exit 0
case "$MODE" in
    tag) : >"$OLDEST/CACHEDIR.TAG" ;;
    listener) echo '92 dotnet --roll-forward Major Runner.Listener.dll' >>"$RC_TEST_PS_TABLE" ;;
    malformed) echo 'invalid census' >"$RC_TEST_PS_TABLE" ;;
esac
STUB
    chmod +x "$base/find"
    out="$(REAL_FIND="$(command -v find)" PATH="$base:$PATH" MODE="$mode" OLDEST="$oldest" REAP_RC_LIVE_CACHE_CAP_MB=2 \
        run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    case "$mode" in
        tag)
            case_check "$([ "$rc" = 0 ] && [ -f "$oldest/CACHEDIR.TAG" ] && [ -f "$oldest/blob" ] &&
                grep -Fq 'reason=uv-managed' <<<"$out" && grep -Fq 'reaped=0' <<<"$out" && echo 0 || echo 1)" \
                "live prune keeps the oldest candidate tagged during its scan" ;;
        clean)
            case_check "$([ "$rc" = 0 ] && [ -f "$inst/.cache/ent1/blob" ] && [ -f "$inst/.cache/ent2/blob" ] &&
                [ ! -e "$inst/.cache/ent3" ] && [ ! -e "$inst/.cache/ent4" ] && [ ! -e "$oldest" ] &&
                grep -Fq 'cache_mb_after=2 ' <<<"$out" && echo 0 || echo 1)" \
                "a valid census permits pruning to the live cap (rc=$rc)" ;;
        listener|malformed)
            reason=unattributed-runner-process
            if [ "$mode" = malformed ]; then reason=census-unreadable; fi
            case_check "$([ "$rc" = 3 ] && grep -Fq "KEPT   $oldest reason=toctou:$reason" <<<"$out" &&
                grep -Fq 'stopped=census-unknown' <<<"$out" && grep -Fq 'reaped=0 pruned=0 ' <<<"$out" &&
                [ -f "$inst/.cache/ent1/blob" ] && [ -f "$inst/.cache/ent2/blob" ] &&
                [ -f "$inst/.cache/ent3/blob" ] && [ -f "$inst/.cache/ent4/blob" ] &&
                [ -f "$oldest/blob" ] && echo 0 || echo 1)" \
                "live prune stops on $reason during the scan and keeps all five entries (rc=$rc)" ;;
        *) return 1 ;;
    esac
    return $((CASE_FAIL > 0))
}

case_scan_worker() {
    local owner="$1" after="$2" base inst out rc
    base="$(mktemp -d "$T/scan.XXXXXX")"
    inst="$base/gh-runner-a"; mk_install "$inst"; mk_cache "$inst" 2
    mk_ps "$base/ps" "$inst" idle
    mk_ps "$base/idle" "$inst" idle
    printf '%s\n' "$base/ps" >"$base/seq"
    cat >"$base/find" <<'STUB'
#!/bin/sh
if [ "$1" = "$SLOT/.cache" ] && [ "$(cat "$RC_TEST_PS_SEQ_N")" -ge "$AFTER" ]; then
    printf ' 91 %s/bin/Runner.Worker spawnclient\n' "$SLOT" >>"$RC_TEST_PS_TABLE"
fi
exec "$REAL_FIND" "$@"
STUB
    chmod +x "$base/find"
    out="$(REAL_FIND="$(command -v find)" PATH="$base:$PATH" SLOT="$inst" AFTER="$after" \
        PS_STUB="$PS_SEQ_STUB" RC_TEST_PS_SEQ="$base/seq" RC_TEST_PS_SEQ_N="$base/reads" \
        run_owner "$owner" "$base" "$base/ps" --apply --min-cache-mb 1)"; rc=$?
    if [ "$after" = 2 ]; then
        case_check "$([ "$rc" = 0 ] && [ -f "$inst/.cache/pip/blob" ] &&
            grep -Fq 'reason=toctou:worker-running' <<<"$out" && grep -Fq 'reaped=0' <<<"$out" && echo 0 || echo 1)" \
            "a worker starting during the recursive scan in reap_one keeps its cache"
    else
        # A second walk would start a worker after the last chance to observe it.
        case_check "$([ "$rc" = 0 ] && [ "$(cat "$base/reads")" = 3 ] &&
            cmp -s "$base/idle" "$base/ps" && [ ! -e "$inst/.cache" ] && grep -Fq 'reaped=1' <<<"$out" && echo 0 || echo 1)" \
            "an idle cache is reclaimed without another recursive scan after the final census"
    fi
    return $((CASE_FAIL > 0))
}

case_scratch_uv() {
    local owner="$1" base inst scratch out rc
    base="$(mktemp -d "$T/scratch-uv.XXXXXX")"
    inst="$base/gh-runner-a"; mk_install "$inst"; mk_ps "$base/ps" "$inst" idle
    scratch="$inst/_work/_temp"
    mkdir -p "$scratch/custom" "$scratch/parent/nested"
    : >"$scratch/custom/CACHEDIR.TAG"; : >"$scratch/custom/.lock"
    : >"$scratch/parent/nested/CACHEDIR.TAG"; : >"$scratch/plain"
    age_path "$scratch/custom" 10; age_path "$scratch/parent" 10; age_path "$scratch/plain" 10
    out="$(UV_CACHE_DIR="$scratch/custom" run_owner "$owner" "$base" "$base/ps" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && [ -f "$scratch/custom/.lock" ] && [ -f "$scratch/custom/CACHEDIR.TAG" ] &&
        [ -f "$scratch/parent/nested/CACHEDIR.TAG" ] && [ ! -e "$scratch/plain" ] && echo 0 || echo 1)" \
        "scratch protects configured and nested managed caches while reclaiming ordinary entries"
    mkdir -p "$scratch/configured/child"; : >"$scratch/configured/child/.lock"; age_path "$scratch/configured" 10
    out="$(UV_CACHE_DIR="$scratch/configured/child" run_owner "$owner" "$base" "$base/ps" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && [ -f "$scratch/configured/child/.lock" ] && echo 0 || echo 1)" \
        "configured scratch descendant is protected without a tag"
    return $((CASE_FAIL > 0))
}

case_unrelated_run() {
    local owner="$1" base inst out rc
    base="$(mktemp -d "$T/unrelated.XXXXXX")"
    inst="$base/gh-runner-a"; mk_install "$inst"; mk_ps "$base/ps" "$inst" idle
    mkdir -p "$base/_cache/pip"
    printf '#!/bin/sh\nexit 0\n' >"$base/run.sh"; chmod +x "$base/run.sh"
    printf ' 91 %s/run.sh\n' "$base" >>"$base/ps"
    out="$(run_owner "$owner" "$base" "$base/ps" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && [ ! -e "$base/_cache/pip" ] && grep -Fq 'kind=shared-cache' <<<"$out" && echo 0 || echo 1)" \
        "unrelated run.sh does not block shared reclaim"
    return $((CASE_FAIL > 0))
}

expect_pass "whitespace in worker aliases" case_spaced_worker "$OWNER"
expect_pass "dotnet aliases and standalone DLL tokens" case_dotnet "$OWNER"
expect_pass "multi-word grep rows require process verification" case_grep_rows "$OWNER"
expect_pass "census ingestion and trailer" case_census_input "$OWNER"
expect_pass "custom shared cache overlap" case_shared_overlap "$OWNER"
expect_pass "physical shared cache ancestors" case_shared_ancestors "$OWNER"
expect_pass "managed cache revalidation" case_late_tag "$OWNER"
expect_pass "live candidate revalidation" case_live_scan "$OWNER" tag
expect_pass "late unattributed listener during live prune" case_live_scan "$OWNER" listener
expect_pass "malformed census during live prune" case_live_scan "$OWNER" malformed
expect_pass "valid census during live prune" case_live_scan "$OWNER" clean
expect_pass "worker during tag scan" case_scan_worker "$OWNER" 2
expect_pass "no worker race after the final census" case_scan_worker "$OWNER" 3
expect_pass "managed scratch entries" case_scratch_uv "$OWNER"
expect_pass "unrelated run.sh" case_unrelated_run "$OWNER"

for mutation in version user population; do
    check=case_versioned
    case "$mutation" in
        version) expr='s@bin(.*)?[$]@bin$@' ;;
        user) expr='s/"$PS_BIN" -axww/"$PS_BIN" -xww/' ;;
        population) expr='s/if \[ "$INSTALLS" -eq 0 \]; then/if false; then/'; check=case_no_install ;;
    esac
    if apply_mutation "$OWNER" "$T/$mutation.sh" "$expr"; then
        expect_fail "mutant $mutation removes a required guard" "$check" "$T/$mutation.sh"
    else
        bad "stale $mutation mutation"
    fi
done

printf '\n──────────────────────────────\n'
printf 'passed: %s   failed: %s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
exit 0
