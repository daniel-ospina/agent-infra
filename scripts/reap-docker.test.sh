#!/usr/bin/env bash
# reap-docker.test.sh — the `docker` class owner (agent-infra#4165) and the arms that make it safe.
#
# Run: bash scripts/reap-docker.test.sh
# Exits 0 when ALL assertions pass, 1 on any failure.
#
# ⛔ EVERY CASE IS MUTATION-CHECKED, on the rule this repo already applies to the #2542 classes: a test
# that passes against a broken script proves nothing, so each case runs TWICE — once against the real
# file (must PASS) and once against a MUTANT of that file with the case's own arm neutered (must FAIL).
# If a mutation cannot be applied (the production line moved), the suite says so and counts a failure:
# a stale mutation is a case that has silently stopped checking anything (#4336).
#
# COVERAGE — one case per safety property the owner's header states:
#   A   THE AGE GATE AND THE PREFIX GATE. An aged orphaned `buildx_buildkit_builder-*` container is
#       REAPED; a YOUNG one in the same run is KEPT by name; an unrelated container is not even a
#       candidate (this class owns ONE population, not the box).
#       Mutants: the age comparison; the prefix predicate (every container a candidate).
#   B   A ZERO/SENTINEL CREATION TIME IS `unmeasurable`, NEVER "old" — `0001-01-01T00:00:00Z` (Go's
#       zero time), an EMPTY string, and a pre-2000 epoch are all KEPT, counted, and the census reads
#       `partial`. This is the fail-OPEN direction that would otherwise delete a live builder.
#       Mutant: the pre-2000 bound removed (the zero value becomes maximally aged).
#   C   THE PROTECTED-NAME LIST IS A REAL SECOND GATE, not decoration. Run against a mutant that
#       widens the prefix predicate to `*` (every container a candidate), the shared DBs and the
#       lane-container-reap population are still KEPT and named `reason=protected`; an ordinary
#       container in the same run IS reaped (so the widened prefix is demonstrably in force).
#       Mutant: the prefix widened AND the protected list neutered — then they are removed.
#   D   THE VOLUME ARMS ARE DEFAULT-ARMED (DISARMABLE WITH `--no-volumes`) AND VERSION-GATED. Docker < 23 gets NO
#       `volume prune` (pre-23 removes NAMED volumes too); an unreadable server version gets none
#       either and the census reads `partial`; a >= 23 daemon gets it; a DISARMED pass still COUNTS
#       the opportunity. And a `--dry-run` invokes ZERO `docker * prune` commands.
#       Mutants: the volume arming gate; the pre-23 version gate; each dry-run guard.
#   E   `reclaimed_any` IS PARSED, NOT ASSUMED: `Total reclaimed space: 1.2GB` and BuildKit's
#       tab-separated `Total:\t1.45GB` both read as a reclaim; `0B` and `Total:\t0B` read as ZERO and
#       claim no candidate.
#       Mutant: the BuildKit `Total:` arm removed (a real build-cache reclaim reads as 0B).
#   F   THE DAEMON CLASSIFICATION — FOUR states, only one of them benign. absent → rc 0; permission
#       denied → rc 3 unreadable; daemon stopped with its data root on disk → rc 3 (the #2605/#2606
#       false-PASS shape one layer down); daemon stopped with NO data root → rc 0.
#       Mutant: the `daemon-stopped-bytes-present` fail-closed exit turned green.
#   G   AN UNREADABLE PROCESS CENSUS REMOVES NOTHING and exits 3 — an aged orphaned container that
#       WOULD be reaped stays, because "I could not ask who holds it" is not "nobody holds it".
#       Mutant: the initial census gate removed.
#   H   THE PROBE IS RE-ASKED IMMEDIATELY BEFORE THE REMOVAL (TOCTOU). The census fixture answers
#       EMPTY first and NAMES THE BUILDER on the second call, so a build that started during the pass
#       keeps its builder — a stub that always answered the same thing could not tell a re-probe from
#       the frozen table.
#       Mutant: the re-probe neutered (the stale, permissive census is reused).
#   I   A DANGLING NAMED VOLUME THAT IS NOT BUILDKIT STATE IS NEVER TOUCHED, even with volumes ARMED —
#       `falkordb_data` / `postgres_data` are a STOPPED SERVICE's data (#907 / #1678).
#       Mutant: the buildx-state predicate widened to `*`.
#   J   EVERY NUMERIC SEAM IS VALIDATED AT STARTUP — a leading zero (octal in `$(( ))`, decimal in
#       `[ ]`), a non-number, and a ZERO age floor (which deletes the gate itself) are refusals, never
#       defaults.
#       Mutant: the leading-zero refusal removed.
#
# Hermetic: the docker client and the process census are FIXTURE STUBS ($T/docker, $T/ps-*), HOME is
# redirected, and every fixture lives under $T. NOTHING here can talk to a real daemon or read the real
# box's process-selected containers.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OWNER="$HERE/reap-docker.sh"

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

[ -f "$OWNER" ] || { printf 'FATAL: %s missing — this suite tests the docker class owner\n' "$OWNER"; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/rd-test.XXXXXX")"
T="$(cd "$T" && pwd -P)"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT

# ⛔ THE BOX'S OWN HARNESS ENV MUST NOT LEAK IN: a present-but-wrong seam would make a case fail for the
# box's reason rather than the code's.
unset REAP_DOCKER_BUILDX_MIN_AGE_SECONDS REAP_DOCKER_VOLUME_MIN_AGE_SECONDS \
      REAP_DOCKER_IMAGE_MIN_AGE_HOURS REAP_DOCKER_CACHE_MIN_AGE_HOURS \
      REAP_DOCKER_CMD_TIMEOUT_SECONDS REAP_DOCKER_ROOT_DIR REAP_DOCKER_VOLUMES \
      REAP_DOCKER_BIN REAP_DOCKER_PS_BIN REAP_DOCKER_NOW_EPOCH REAP_DOCKER_DRY_RUN 2>/dev/null || true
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

# ── fixtures ───────────────────────────────────────────────────────────────────────────────────
# THE DOCKER STUB. Every answer comes from a fixture file under $DK_STATE, so ONE stub serves every
# case and no case depends on a real daemon. `$DK_CALLS` records every argv, which is how the
# "a dry run invokes ZERO prune verbs" arms are asserted (a log line would not prove the verb ran).
DOCKER_STUB="$T/docker"
cat >"$DOCKER_STUB" <<'STUB'
#!/bin/sh
[ -n "${DK_CALLS:-}" ] && printf '%s\n' "$*" >>"$DK_CALLS"
case "${1:-}" in
  info)
    if [ -n "${DK_INFO_FAIL:-}" ]; then printf '%s\n' "$DK_INFO_FAIL" >&2; exit 1; fi
    case "$*" in *DockerRootDir*) printf '%s\n' "${DK_ROOT:-/fixture/docker}" ;; esac
    exit 0 ;;
  ps)
    [ -n "${DK_PS_FAIL:-}" ] && exit 1
    case "$*" in
      *"--no-trunc --format {{.ID}}"*)
        if [ -f "$DK_STATE/recheck" ] && [ "$(grep -Fxc -- "$*" "$DK_CALLS")" -gt 1 ]; then
          cat "$DK_STATE/recheck" || exit 1
          exit "${DK_RECHECK_RC:-0}"
        fi
        cat "$DK_STATE/ps-cids" 2>/dev/null ;;
      *"--no-trunc --format {{.Image}}"*) cat "$DK_STATE/ps-images" 2>/dev/null ;;
      *) cat "$DK_STATE/ps-a" 2>/dev/null ;;
    esac
    exit 0 ;;
  inspect)   # inspect --format <fmt> <id...>
    if [ -n "${DK_IMG_MODE:-}" ]; then
      kind=$2
      if [ "$kind" = --type=container ]; then shift; fi
      fmt=$3
      shift 3
      for _arg in "$@"; do
        if [ -f "$DK_STATE/cimg.$_arg" ]; then
          [ "$fmt" = '{{.ID}} {{.Image}}' ] && printf '%s ' "$_arg"
          cat "$DK_STATE/cimg.$_arg"
        elif [ -f "$DK_STATE/imeta.$_arg" ]; then cat "$DK_STATE/imeta.$_arg";
        elif [ -f "$DK_STATE/created.$_arg" ]; then cat "$DK_STATE/created.$_arg";
        fi
      done
      if [ -f "$DK_STATE/inspect.err" ] && [ "$kind" = --type=container ]; then
        cat "$DK_STATE/inspect.err" >&2
        exit "${DK_INSPECT_RC:-1}"
      fi
    else
      cat "$DK_STATE/created.${4:-}" 2>/dev/null
    fi
    exit 0 ;;
  images)
    # DK_IMAGES_FAIL still emits the listing before failing: a mutant that ignores the rc must
    # then be able to reach `image rm`, or the zero-rm assertion below proves nothing.
    cat "$DK_STATE/images" 2>/dev/null
    [ -n "${DK_IMAGES_FAIL:-}" ] && exit 1
    exit 0 ;;
  volume)
    case "${2:-}" in
      ls) cat "$DK_STATE/vols" 2>/dev/null; exit 0 ;;
      inspect) cat "$DK_STATE/vcreated.${5:-}" 2>/dev/null; exit 0 ;;
      rm) exit "${DK_VOL_RM_RC:-0}" ;;
      prune) printf '%s\n' "${DK_VOL_PRUNE_OUT:-Total reclaimed space: 0B}"; exit 0 ;;
    esac
    exit 0 ;;
  version) printf '%s\n' "${DK_SRV-29.1.3}"; exit 0 ;;
  system)
    if [ -n "${DK_DF_FAIL:-}" ]; then exit 1; fi
    cat "$DK_STATE/df" 2>/dev/null
    exit 0 ;;
  rm) exit "${DK_RM_RC:-0}" ;;
  image)
    if [ "${2:-}" = "rm" ]; then
      [ -n "${DK_IMAGE_RM_FAIL:-}" ] && { printf '%s\n' "$DK_IMAGE_RM_FAIL" >&2; exit 1; }
      if [ -n "${DK_IMAGE_RM_OUT:-}" ]; then
        printf '%s\n' "$DK_IMAGE_RM_OUT"
      else
        printf 'Untagged: %s\nDeleted: sha256:stub\n' "${3:-}"
      fi
      exit 0
    fi
    cat "$DK_STATE/image.out" 2>/dev/null || printf 'Total reclaimed space: 0B\n'; exit 0 ;;
  builder) cat "$DK_STATE/builder.out" 2>/dev/null || printf 'Total:\t0B\n'; exit 0 ;;
esac
exit 0
STUB
chmod +x "$DOCKER_STUB"

# THE PROCESS-CENSUS STUBS. `ps_stub` always answers `$DK_STATE/ps-table`; `ps_seq_stub` answers
# `ps-table` on the FIRST call and `ps-table2` after it — the only fixture that can observe a re-probe.
# ⛔ EVERY STUB EMITS A BASELINE ROW. An EMPTY `ps -axo` is treated by the owner as an UNREADABLE
# census (correctly — a real process table is never empty), so a fixture that answered nothing would
# make every case fail closed for a fixture reason and hide what each case measures.
PS_STUB="$T/ps-stub"
cat >"$PS_STUB" <<'STUB'
#!/bin/sh
printf '  1 /sbin/init\n'
cat "$DK_STATE/ps-table" 2>/dev/null
exit 0
STUB
chmod +x "$PS_STUB"
PS_SEQ_STUB="$T/ps-seq-stub"
cat >"$PS_SEQ_STUB" <<'STUB'
#!/bin/sh
n=$(cat "$DK_STATE/ps-seq-n" 2>/dev/null || printf 0)
n=$((n + 1))
printf '%s' "$n" >"$DK_STATE/ps-seq-n"
printf '  1 /sbin/init\n'
if [ "$n" -le 1 ]; then cat "$DK_STATE/ps-table" 2>/dev/null; else cat "$DK_STATE/ps-table2" 2>/dev/null; fi
exit 0
STUB
chmod +x "$PS_SEQ_STUB"
PS_FAIL_STUB="$T/ps-fail-stub"
cat >"$PS_FAIL_STUB" <<'STUB'
#!/bin/sh
exit 1
STUB
chmod +x "$PS_FAIL_STUB"
# ⛔ FAILS ONLY THE FIRST CALL. `case_g` measures the INITIAL census gate; with a stub that fails
# EVERY call the re-probe inside `reap_one_container` would keep the candidate on its own, and a mutant
# that removed the initial gate would look identical to the real file — a survivable (vacuous) case.
PS_FAIL_FIRST_STUB="$T/ps-fail-first-stub"
cat >"$PS_FAIL_FIRST_STUB" <<'STUB'
#!/bin/sh
n=$(cat "$DK_STATE/ps-fff-n" 2>/dev/null || printf 0)
n=$((n + 1))
printf '%s' "$n" >"$DK_STATE/ps-fff-n"
[ "$n" -le 1 ] && exit 1
printf '  1 /sbin/init\n'
cat "$DK_STATE/ps-table" 2>/dev/null
exit 0
STUB
chmod +x "$PS_FAIL_FIRST_STUB"

# ── fixture helpers ───────────────────────────────────────────────────────────────────────────
# mk_state <dir> — a fresh fixture state dir (census, container list, volume list, prune outputs).
mk_state() {
    local d="$1"
    mkdir -p "$d" "$d/root"
    : >"$d/ps-a"
    : >"$d/ps-table"
    : >"$d/ps-table2"
    : >"$d/vols"
    : >"$d/df"
    : >"$d/calls"
    : >"$d/images"
    : >"$d/ps-cids"
    : >"$d/ps-images"
    printf 'Total reclaimed space: 0B\n' >"$d/image.out"
    printf 'Total:\t0B\n' >"$d/builder.out"
    printf '0' >"$d/ps-seq-n"
    printf '0' >"$d/ps-fff-n"
    printf '%s\n' "$d"
}
# add_container <state> <id> <name> <created-rfc3339>
add_container() {
    printf '%s\t%s\n' "$2" "$3" >>"$1/ps-a"
    printf '%s\n' "$4" >"$1/created.$2"
}
# add_volume <state> <name> <created-rfc3339>
add_volume() {
    printf '%s\n' "$2" >>"$1/vols"
    printf '%s\n' "$3" >"$1/vcreated.$2"
}
ANCIENT="2020-01-01T00:00:00.123456789Z"     # Go's RFC3339Nano with NINE fractional digits
RECENT_DATE_NOW() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# run_owner <state> <rc-var> <args...> — run the owner against the fixture; output on stdout.
# The census/state/seams all point inside $T, so no case can reach the box.
run_owner() {
    local state="$1"; shift
    DK_STATE="$state" DK_CALLS="$state/calls" \
    REAP_DOCKER_BIN="${RD_BIN:-$DOCKER_STUB}" \
    REAP_DOCKER_PS_BIN="${RD_PS:-$PS_STUB}" \
    REAP_DOCKER_ROOT_DIR="${RD_ROOT:-$state/root}" \
    bash "${RD_OWNER:-$OWNER}" "$@" 2>&1
}
kv() { printf '%s\n' "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1; }
# called <state> <pattern> — 0 when a recorded docker argv matches the fixed pattern.
called() { grep -qF -- "$2" "$1/calls" 2>/dev/null; }

# ── A: the age gate and the prefix gate ───────────────────────────────────────────────────────
case_a() { # <owner-script>
    local owner="$1" base out rc
    base="$(mk_state "$T/a")"
    add_container "$base" c1 buildx_buildkit_builder-old0000000 "$ANCIENT"
    add_container "$base" c2 buildx_buildkit_builder-young0000 "$(RECENT_DATE_NOW)"
    add_container "$base" c3 an-ordinary-service-container "$ANCIENT"
    out="$(RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    [ -n "${DRD_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(called "$base" 'rm -f c1' && echo 0 || echo 1)" \
               "the AGED orphaned buildx builder IS removed"
    case_check "$(grep -qF 'REAPED buildx_buildkit_builder-old0000000' <<<"$out" && echo 0 || echo 1)" \
               "and the removal is reported with its name"
    case_check "$(called "$base" 'rm -f c2' && echo 1 || echo 0)" \
               "a YOUNG buildx builder in the same run is NOT removed (the age gate)"
    case_check "$(grep -qF 'KEPT   buildx_buildkit_builder-young0000 reason=too-young' <<<"$out" && echo 0 || echo 1)" \
               "and it is KEPT BY NAME with the reason (reason=too-young)"
    case_check "$(called "$base" 'rm -f c3' && echo 1 || echo 0)" \
               "an unrelated container is NOT a candidate at all (this class owns ONE population)"
    return $((CASE_FAIL > 0))
}

# ── B: a zero/sentinel creation time is unmeasurable, never "old" ──────────────────────────────
case_b() { # <owner-script>
    local owner="$1" base out rc summ
    base="$(mk_state "$T/b")"
    add_container "$base" z1 buildx_buildkit_builder-zero00000 "0001-01-01T00:00:00Z"
    add_container "$base" z2 buildx_buildkit_builder-empty0000 ""
    add_container "$base" z3 buildx_buildkit_builder-pre2000 "1999-06-01T00:00:00Z"
    out="$(RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    [ -n "${DRD_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    summ="$(grep -F 'SUMMARY class=docker' <<<"$out")"
    # ⛔ NOT `grep -c`: grep prints "0" AND exits 1 on no match, so `$(grep -c … || printf 0)` yields
    # "0\n0" and a `[ … = 0 ]` guard reddens on the very state it is meant to accept.
    case_check "$( { called "$base" 'rm -f z1' || called "$base" 'rm -f z2' || called "$base" 'rm -f z3'; } && echo 1 || echo 0)" \
               "NO container with a zero/sentinel creation time was removed"
    case_check "$(grep -qF 'buildx_buildkit_builder-zero00000 reason=unmeasurable-created' <<<"$out" && echo 0 || echo 1)" \
               "the Go zero time (0001-01-01) is KEPT as unmeasurable — not read as 'maximally aged'"
    case_check "$(grep -qF 'buildx_buildkit_builder-empty0000 reason=unmeasurable-created' <<<"$out" && echo 0 || echo 1)" \
               "an EMPTY creation time is KEPT as unmeasurable"
    case_check "$(grep -qF 'buildx_buildkit_builder-pre2000 reason=unmeasurable-created' <<<"$out" && echo 0 || echo 1)" \
               "a PRE-2000 epoch is KEPT as unmeasurable (a broken clock is not proof of age)"
    case_check "$([ "$(kv "$summ" unmeasurable)" = 3 ] && echo 0 || echo 1)" \
               "and all three are COUNTED in unmeasurable=3 (got $(kv "$summ" unmeasurable))"
    case_check "$([ "$(kv "$summ" census)" = partial ] && echo 0 || echo 1)" \
               "the census therefore reads PARTIAL, never a clean ok over three abstentions (got $(kv "$summ" census))"
    return $((CASE_FAIL > 0))
}

# ── C: the PROTECTED-NAME list is a real second gate ─────────────────────────────────────────
# ⛔ THIS CASE RUNS THE OWNER WITH A WIDENED PREFIX ON PURPOSE (mutation `WIDE`). The shipped prefix
# (`^buildx_buildkit_builder-`) already excludes every shared-DB name, so the protected list is
# unreachable in production — which means a case run against the REAL file cannot tell a live second
# gate from a decorative one. `WIDE` makes them candidates, and only `is_protected_name` can keep them.
case_c() { # <owner-script>
    local owner="$1" base out rc names n
    base="$(mk_state "$T/c")"
    add_container "$base" p1 falkordb                 "$ANCIENT"
    add_container "$base" p2 falkordb-16379           "$ANCIENT"
    add_container "$base" p3 falkordb-6673-legacy-1t  "$ANCIENT"
    add_container "$base" p4 fdb-lane-abc123          "$ANCIENT"
    add_container "$base" p5 w6213-fdb                "$ANCIENT"
    add_container "$base" p6 some-job-pg              "$ANCIENT"
    add_container "$base" p7 tortoise-ci-runner       "$ANCIENT"
    add_container "$base" p8 buildx_buildkit_builder-dead00000 "$ANCIENT"
    out="$(RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    [ -n "${DRD_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(called "$base" 'rm -f p8' && echo 0 || echo 1)" \
               "the ordinary buildx builder in the SAME run is reaped (the widened prefix really is in force)"
    # ⛔ THIS CASE IS ONLY EVER RUN AGAINST THE WIDENED-PREFIX MUTANT (see the driver below): against
    # the shipped file every protected name is out of scope by prefix, so the list would be a live
    # gate no assertion could see. `MUT_C_NOPROT` widens the prefix AND neuters the list, and the
    # assertion below is what reddens.
    n=0
    for names in p1 p2 p3 p4 p5 p6 p7; do
        called "$base" "rm -f $names" || n=$((n + 1))
    done
    case_check "$([ "$n" = 7 ] && echo 0 || echo 1)" \
               "every protected / lane-container-reap name survives ($n of 7 untouched)"
    case_check "$(grep -qF 'KEPT   falkordb reason=protected' <<<"$out" && echo 0 || echo 1)" \
               "and the keep NAMES the gate (reason=protected), so a reader can tell it from 'too young'"
    case_check "$(grep -qF 'KEPT   fdb-lane-abc123 reason=protected' <<<"$out" && echo 0 || echo 1)" \
               "…including the lane-container-reap population (fdb-lane-*)"
    case_check "$(grep -qF 'KEPT   falkordb-6673-legacy-1t reason=protected' <<<"$out" && echo 0 || echo 1)" \
               "…and the falkordb-<port>-* population, which is #3372's, not this class's"
    case_check "$(called "$base" 'rm -f p6' && echo 1 || echo 0)" \
               "a *-pg container is NOT removed"
    return $((CASE_FAIL > 0))
}

# ── D: the volume arms are default-armed, version-gated, and dry-run-safe ────────────────────
case_d() { # <owner-script>
    local owner="$1" base out rc
    # (1) pre-23 daemon: the volume verb must NOT be attempted, and the skip increments unmeasurable.
    base="$(mk_state "$T/d1")"
    add_volume "$base" buildx_buildkit_builder-old_state "$ANCIENT"
    out="$(DK_SRV=22.06.0-beta.0 RD_OWNER="$owner" run_owner "$base" --apply --volumes)"; rc=$?
    case_check "$(called "$base" 'volume prune' && echo 1 || echo 0)" \
               "a pre-23 daemon gets NO 'volume prune' — on that version it removes NAMED unused volumes too"
    case_check "$(grep -qF 'server 22.06.0-beta.0 < 23.0' <<<"$out" && echo 0 || echo 1)" \
               "and the skip NAMES the version and the reason"
    case_check "$([ "$(kv "$(grep -F 'SUMMARY class=docker' <<<"$out")" census)" = partial ] && echo 0 || echo 1)" \
               "the census reads PARTIAL (a verb this pass could not safely run is an abstention)"
    # (2) >= 23: the verb runs.
    base="$(mk_state "$T/d2")"
    add_volume "$base" buildx_buildkit_builder-old_state "$ANCIENT"
    out="$(DK_SRV=29.1.3 RD_OWNER="$owner" run_owner "$base" --apply --volumes)"; rc=$?
    case_check "$(called "$base" 'volume prune -f' && echo 0 || echo 1)" \
               "a >= 23.0 daemon DOES get 'volume prune -f' (anonymous-only by the daemon's own default)"
    # (3) an unreadable server version: skip, named.
    base="$(mk_state "$T/d3")"
    out="$(DK_SRV= RD_OWNER="$owner" run_owner "$base" --apply --volumes)"; rc=$?
    case_check "$(called "$base" 'volume prune' && echo 1 || echo 0)" \
               "an UNREADABLE server version gets no volume prune (blast radius unestablished)"
    case_check "$(grep -qF 'server version unreadable' <<<"$out" && echo 0 || echo 1)" \
               "and the skip says so"
    # (4) DISARMED (`--no-volumes`): no volume verb, the opportunity is still COUNTED and named.
    base="$(mk_state "$T/d4")"
    add_volume "$base" buildx_buildkit_builder-old_state "$ANCIENT"
    out="$(DK_SRV=29.1.3 RD_OWNER="$owner" run_owner "$base" --apply --no-volumes)"; rc=$?
    case_check "$(called "$base" 'volume rm' && echo 1 || echo 0)" \
               "with --no-volumes nothing is removed from the volume population"
    case_check "$(grep -qF 'volume:buildx_buildkit_builder-old_state reason=volumes-disarmed' <<<"$out" && echo 0 || echo 1)" \
               "and the candidate is KEPT-BY-NAME with the arming state, not silently dropped"
    case_check "$([ "$(kv "$(grep -F 'SUMMARY class=docker' <<<"$out")" candidates)" -ge 1 ] && echo 0 || echo 1)" \
               "the opportunity is COUNTED in candidates= (so 'docker is fine' and 'disarmed' differ)"
    # (4b) DEFAULT-ARMED: plain `--apply` (no `--volumes` flag) reaps named buildx state volumes + runs anonymous prune.
    base="$(mk_state "$T/d4b")"
    add_volume "$base" buildx_buildkit_builder-old_state "$ANCIENT"
    out="$(DK_SRV=29.1.3 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "plain --apply exits 0 (rc=$rc)"
    case_check "$(called "$base" 'volume rm buildx_buildkit_builder-old_state' && echo 0 || echo 1)" \
               "plain --apply (no --volumes flag) reaps aged buildx_*_state volumes by default"
    case_check "$(called "$base" 'volume prune -f' && echo 0 || echo 1)" \
               "and plain --apply runs 'volume prune -f' on a >= 23.0 daemon"
    # (5) A DRY RUN INVOKES ZERO PRUNE VERBS — asserted from the recorded argv, not from a log line.
    base="$(mk_state "$T/d5")"
    add_volume "$base" buildx_buildkit_builder-old_state "$ANCIENT"
    printf 'Images\t3.4GB (100%%)\nBuild Cache\t1.2GB (10%%)\n' >"$base/df"
    out="$(DK_SRV=29.1.3 RD_OWNER="$owner" run_owner "$base" --dry-run --volumes)"; rc=$?
    case_check "$(grep -q ' prune' "$base/calls" 2>/dev/null && echo 1 || echo 0)" \
               "a --dry-run invokes ZERO 'docker … prune' verbs (checked against the recorded argv)"
    case_check "$([ "$rc" = 5 ] && echo 0 || echo 1)" \
               "and it exits 5 — a dry run with work present must say so (rc=$rc)"
    return $((CASE_FAIL > 0))
}

# ── E: reclaimed_any is PARSED, not assumed ──────────────────────────────────────────────────
case_e() { # <owner-script>
    local owner="$1" base out summ
    # (1) docker's own `Total reclaimed space:` figure.
    base="$(mk_state "$T/e1")"
    printf 'Total reclaimed space: 1.2GB\n' >"$base/image.out"
    out="$(RD_OWNER="$owner" run_owner "$base" --apply)"; summ="$(grep -F 'SUMMARY class=docker' <<<"$out")"
    case_check "$([ "$(kv "$summ" reclaimed_any)" = 1 ] && echo 0 || echo 1)" \
               "'Total reclaimed space: 1.2GB' reads as a reclaim (reclaimed_any=1)"
    # (2) BuildKit's tab-separated `Total:` line.
    base="$(mk_state "$T/e2")"
    printf '\x1b[1mID\x1b[0m\t\tRECLAIMABLE\nabc\t\t1.45GB\nTotal:\t1.45GB\n' >"$base/builder.out"
    out="$(RD_OWNER="$owner" run_owner "$base" --apply)"; summ="$(grep -F 'SUMMARY class=docker' <<<"$out")"
    case_check "$([ "$(kv "$summ" reclaimed_any)" = 1 ] && echo 0 || echo 1)" \
               "BuildKit's tab-separated 'Total:\\t1.45GB' ALSO reads as a reclaim"
    # (3) zero, in both spellings, claims NOTHING.
    base="$(mk_state "$T/e3")"
    printf 'Total reclaimed space: 0B\n' >"$base/image.out"
    printf 'Total:\t0B\n' >"$base/builder.out"
    out="$(RD_OWNER="$owner" run_owner "$base" --apply)"; summ="$(grep -F 'SUMMARY class=docker' <<<"$out")"
    case_check "$([ "$(kv "$summ" reclaimed_any)" = 0 ] && echo 0 || echo 1)" \
               "'0B' / 'Total:\\t0B' read as ZERO (nothing was reclaimed)"
    case_check "$(grep -qF 'REAPED kind=' <<<"$out" && echo 1 || echo 0)" \
               "and a 0B report claims NO candidate (so a df delta cannot be misattributed to this class)"
    return $((CASE_FAIL > 0))
}

# ── F: the four daemon states ────────────────────────────────────────────────────────────────
case_f() { # <owner-script>
    local owner="$1" base out rc
    # (1) no docker binary at all -> a MEASUREMENT, rc 0.
    base="$(mk_state "$T/f1")"
    out="$(RD_BIN=/nonexistent/docker RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "no docker binary: rc=0 (rc=$rc)"
    case_check "$(grep -qF 'census=absent' <<<"$out" && echo 0 || echo 1)" \
               "…and the census says ABSENT (a measurement, not a failed read)"
    # (2) permission denied -> FAIL-CLOSED 3.
    base="$(mk_state "$T/f2")"
    out="$(DK_INFO_FAIL='permission denied while trying to connect to the Docker daemon socket' RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "a DENIED socket: rc=3, not a green row over unprunable gigabytes (rc=$rc)"
    case_check "$(grep -qF 'census=unreadable' <<<"$out" && echo 0 || echo 1)" "…census=unreadable"
    # (3) daemon stopped BUT the data root is on disk -> FAIL-CLOSED 3 (#2605/#2606 one layer down).
    base="$(mk_state "$T/f3")"
    out="$(DK_INFO_FAIL='Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?' RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" \
               "a STOPPED daemon whose data root EXISTS is rc=3 — the bytes are there and unmeasured (rc=$rc)"
    case_check "$(grep -qF 'census=daemon-stopped-bytes-present' <<<"$out" && echo 0 || echo 1)" \
               "…and the census names that state, so it cannot be read as 'nothing to reclaim'"
    # (4) daemon stopped and NO data root -> a true clean abstention, rc 0.
    base="$(mk_state "$T/f4")"
    out="$(DK_INFO_FAIL='Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?' \
           RD_ROOT="$base/absent-root" RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" \
               "a stopped daemon with NO data root is rc=0 (the ordinary macOS-with-Desktop-closed box) (rc=$rc)"
    case_check "$(grep -qF 'census=daemon-stopped ' <<<"$out" && echo 0 || echo 1)" "…census=daemon-stopped"
    return $((CASE_FAIL > 0))
}

# ── G: an unreadable census removes nothing ─────────────────────────────────────────────────
case_g() { # <owner-script>
    local owner="$1" base out rc
    base="$(mk_state "$T/g")"
    add_container "$base" c1 buildx_buildkit_builder-old0000000 "$ANCIENT"
    out="$(RD_PS="$PS_FAIL_FIRST_STUB" RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    [ -n "${DRD_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "an unreadable process census is FAIL-CLOSED (rc=$rc)"
    case_check "$(called "$base" 'rm -f' && echo 1 || echo 0)" \
               "and NOTHING is removed — 'I could not ask who holds it' is not 'nobody holds it'"
    case_check "$(grep -qF 'CENSUS UNREADABLE' <<<"$out" && echo 0 || echo 1)" "the abstention is NAMED on stdout"
    return $((CASE_FAIL > 0))
}

# ── H: the probe is re-asked immediately before the removal (TOCTOU) ─────────────────────────
case_h() { # <owner-script>
    local owner="$1" base out rc
    base="$(mk_state "$T/h")"
    add_container "$base" c1 buildx_buildkit_builder-race000000 "$ANCIENT"
    # FIRST census: empty (no build). SECOND (the re-probe): the builder is named.
    : >"$base/ps-table"
    printf '  9911 docker buildx build --builder builder-race00000 .\n' >"$base/ps-table2"
    out="$(RD_PS="$PS_SEQ_STUB" RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    [ -n "${DRD_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(called "$base" 'rm -f c1' && echo 1 || echo 0)" \
               "a build that STARTED during the pass keeps its builder — the removal is refused"
    case_check "$(grep -qF 'reason=toctou:live-process' <<<"$out" && echo 0 || echo 1)" \
               "and the keep says WHY (reason=toctou:live-process), not just 'kept'"
    return $((CASE_FAIL > 0))
}

# ── I: a dangling NAMED volume that is not BuildKit state is never touched ──────────────────
case_i() { # <owner-script>
    local owner="$1" base out rc
    base="$(mk_state "$T/i")"
    add_volume "$base" falkordb_data      "$ANCIENT"
    add_volume "$base" postgres_data      "$ANCIENT"
    add_volume "$base" bb               "$ANCIENT"
    out="$(DK_SRV=29.1.3 RD_OWNER="$owner" run_owner "$base" --apply --volumes)"; rc=$?
    [ -n "${DRD_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "the pass exits 0 (rc=$rc)"
    case_check "$(called "$base" 'volume rm falkordb_data' && echo 1 || echo 0)" \
               "a named volume with no holder is a STOPPED SERVICE's data — never removed (falkordb_data)"
    case_check "$(called "$base" 'volume rm postgres_data' && echo 1 || echo 0)" \
               "…nor postgres_data"
    case_check "$(grep -qF 'OUT-OF-SCOPE volume:falkordb_data' <<<"$out" && echo 0 || echo 1)" \
               "and it is DISCLOSED as out of scope, so 'we did not take it' cannot read as 'there was nothing'"
    return $((CASE_FAIL > 0))
}

# ── J: every numeric seam is validated at startup ───────────────────────────────────────────
case_j() { # <owner-script>
    local owner="$1" base out rc
    base="$(mk_state "$T/j")"
    out="$(REAP_DOCKER_BUILDX_MIN_AGE_SECONDS=08 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 2 ] && echo 0 || echo 1)" "a LEADING-ZERO age (octal in \$(( )), decimal in [ ]) is refused (rc=$rc)"
    case_check "$(grep -qF 'leading zero' <<<"$out" && echo 0 || echo 1)" "…and the refusal says why"
    out="$(REAP_DOCKER_BUILDX_MIN_AGE_SECONDS=4h RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 2 ] && echo 0 || echo 1)" "a non-numeric age is refused, never defaulted (rc=$rc)"
    out="$(REAP_DOCKER_IMAGE_MIN_AGE_HOURS=0 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 2 ] && echo 0 || echo 1)" \
               "a ZERO age floor is refused — it deletes the age gate the whole class rests on (rc=$rc)"
    case_check "$(called "$base" 'prune' && echo 1 || echo 0)" \
               "and a refused startup runs NO docker verb at all"
    return $((CASE_FAIL > 0))
}

# ── K: Docker 29 containerd explicit aged-unused image fallback (Config.Labels=null) ─────────
case_k() { # <owner-script>
    local owner="$1" base out rc db
    db="$(printf '%064d' 1)"
    base="$(mk_state "$T/k")"
    # Simulate Docker 29 returning 0B from image prune while 5 images exist:
    printf 'Total reclaimed space: 0B\n' >"$base/image.out"
    printf 'Images\t0B (0%%)\n' >"$base/df"
    # (1) aged unlabelled smoke image -> MUST BE REAPED
    printf 'sha256:img1\ttortoise-selfhost:smoke-123\n' >>"$base/images"
    printf '%s\t\n' "$ANCIENT" >"$base/imeta.sha256:img1"
    # (2) aged image with ci.persist=true -> MUST BE KEPT
    printf 'sha256:img2\tbase-keep:latest\n' >>"$base/images"
    printf '%s\ttrue\n' "$ANCIENT" >"$base/imeta.sha256:img2"
    # (3) young unlabelled image -> MUST BE KEPT
    printf 'sha256:img3\ttortoise-selfhost:smoke-999\n' >>"$base/images"
    printf '%s\t\n' "$(RECENT_DATE_NOW)" >"$base/imeta.sha256:img3"
    # (4) aged unlabelled image with zero/sentinel Created -> MUST BE KEPT + unmeasurable
    printf 'sha256:img4\tbad-ts:latest\n' >>"$base/images"
    printf '0001-01-01T00:00:00Z\t\n' >"$base/imeta.sha256:img4"
    # (5) aged unlabelled image referenced by a container -> MUST BE KEPT
    local live
    live="sha256:$(printf '%064d' 5)"
    printf '%s\tactive-db:16\n' "$live" >>"$base/images"
    printf '%s\t\n' "$ANCIENT" >"$base/imeta.$live"
    printf '%s\n' "$db" >"$base/ps-cids"
    printf '%s\n' "$live" >"$base/cimg.$db"
    printf 'active-db:16\n' >"$base/ps-images"

    # Dry run surfaces only img1 without calling `image rm`
    out="$(DK_IMG_MODE=1 RD_OWNER="$owner" run_owner "$base" --dry-run)"; rc=$?
    case_check "$([ "$rc" = 5 ] && echo 0 || echo 1)" "K dry-run exits 5 when aged unused image exists (rc=$rc)"
    case_check "$(grep -qF 'WOULD-REMOVE image:tortoise-selfhost:smoke-123' <<<"$out" && echo 0 || echo 1)" \
               "K dry-run reports aged unlabelled smoke image"
    case_check "$(called "$base" 'image rm' && echo 1 || echo 0)" \
               "K dry-run invokes zero 'image rm' calls"

    : >"$base/calls"
    out="$(DK_IMG_MODE=1 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    [ -n "${DRD_DEBUG:-}" ] && printf '%s\n' "$out" >&2
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "K apply exits 0 (rc=$rc)"
    case_check "$(called "$base" 'image rm tortoise-selfhost:smoke-123' && echo 0 || echo 1)" \
               "K aged unlabelled smoke image IS removed (no -f)"
    case_check "$(called "$base" 'image rm -f' && echo 1 || echo 0)" \
               "K never passes -f to docker image rm"
    case_check "$(called "$base" 'image rm base-keep:latest' && echo 1 || echo 0)" \
               "K ci.persist=true image is NOT removed"
    case_check "$(called "$base" 'image rm tortoise-selfhost:smoke-999' && echo 1 || echo 0)" \
               "K young image is NOT removed"
    case_check "$(called "$base" 'image rm bad-ts:latest' && echo 1 || echo 0)" \
               "K zero/sentinel Created image is NOT removed"
    case_check "$(called "$base" 'image rm active-db:16' && echo 1 || echo 0)" \
               "K container-referenced image is NOT removed"
    case_check "$(grep -qF 'REAPED image:tortoise-selfhost:smoke-123' <<<"$out" && echo 0 || echo 1)" \
               "K logs REAPED for smoke image"
    case_check "$(grep -qF 'reason=ci.persist' <<<"$out" && echo 0 || echo 1)" \
               "K logs ci.persist keep reason"
    case_check "$(grep -qF 'unmeasurable=1' <<<"$out" && echo 0 || echo 1)" \
               "K counts sentinel Created as unmeasurable=1"
    case_check "$(grep -qF 'reclaimed_any=1' <<<"$out" && echo 0 || echo 1)" \
               "K sets reclaimed_any=1 when image rm emits Deleted:"

    # (6) docker images failure -> fail-closed (unmeasurable>=1, zero image rm)
    local b_ifail
    b_ifail="$(mk_state "$T/k-imgfail")"
    printf 'Total reclaimed space: 0B\n' >"$b_ifail/image.out"
    printf 'Images\t0B (0%%)\n' >"$b_ifail/df"
    printf 'sha256:img1\ttortoise-selfhost:smoke-123\n' >>"$b_ifail/images"
    printf '%s\t\n' "$ANCIENT" >"$b_ifail/imeta.sha256:img1"
    out="$(DK_IMG_MODE=1 DK_IMAGES_FAIL=1 RD_OWNER="$owner" run_owner "$b_ifail" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "K(images-fail) exits 0 with partial census (rc=$rc)"
    case_check "$(grep -qF 'census=partial' <<<"$out" && echo 0 || echo 1)" "K(images-fail) marks census=partial"
    case_check "$(grep -qF 'ARM4 explicit image scan NOT measured' <<<"$out" && echo 0 || echo 1)" "K(images-fail) logs fail-closed reason"
    case_check "$(called "$b_ifail" 'image rm' && echo 1 || echo 0)" "K(images-fail) invokes zero image rm calls"

    # (7) docker ps -a failure -> fail-closed (unmeasurable>=1, zero image rm)
    local b_pfail
    b_pfail="$(mk_state "$T/k-psfail")"
    printf 'Total reclaimed space: 0B\n' >"$b_pfail/image.out"
    printf 'Images\t0B (0%%)\n' >"$b_pfail/df"
    printf 'sha256:img1\ttortoise-selfhost:smoke-123\n' >>"$b_pfail/images"
    printf '%s\t\n' "$ANCIENT" >"$b_pfail/imeta.sha256:img1"
    out="$(DK_IMG_MODE=1 DK_PS_FAIL=1 RD_OWNER="$owner" run_owner "$b_pfail" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "K(ps-fail) exits 0 with partial census (rc=$rc)"
    case_check "$(grep -qF 'census=partial' <<<"$out" && echo 0 || echo 1)" "K(ps-fail) marks census=partial"
    case_check "$(grep -qF 'ARM4 explicit image scan SKIPPED' <<<"$out" && echo 0 || echo 1)" "K(ps-fail) logs fail-closed reason"
    case_check "$(called "$b_pfail" 'image rm' && echo 1 || echo 0)" "K(ps-fail) invokes zero image rm calls"

    # (8) TOCTOU live-process ref appearing on re-probe -> KEPT, zero image rm
    local b_toctou
    b_toctou="$(mk_state "$T/k-toctou")"
    printf 'Total reclaimed space: 0B\n' >"$b_toctou/image.out"
    printf 'Images\t0B (0%%)\n' >"$b_toctou/df"
    printf 'sha256:img1\ttortoise-selfhost:smoke-123\n' >>"$b_toctou/images"
    printf '%s\t\n' "$ANCIENT" >"$b_toctou/imeta.sha256:img1"
    : >"$b_toctou/ps-table"
    printf '  9912 docker run --rm tortoise-selfhost:smoke-123\n' >"$b_toctou/ps-table2"
    out="$(DK_IMG_MODE=1 RD_PS="$PS_SEQ_STUB" RD_OWNER="$owner" run_owner "$b_toctou" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "K(toctou) exits 0 (rc=$rc)"
    case_check "$(called "$b_toctou" 'image rm' && echo 1 || echo 0)" "K(toctou) keeps image when re-probe sees live process"
    case_check "$(grep -qF 'reason=toctou:live-process' <<<"$out" && echo 0 || echo 1)" "K(toctou) logs reason=toctou:live-process"

    # (9) image rm conflict -> KEPT in-use-refused, rc=0
    local b_conf
    b_conf="$(mk_state "$T/k-conflict")"
    printf 'Total reclaimed space: 0B\n' >"$b_conf/image.out"
    printf 'Images\t0B (0%%)\n' >"$b_conf/df"
    printf 'sha256:img1\ttortoise-selfhost:smoke-123\n' >>"$b_conf/images"
    printf '%s\t\n' "$ANCIENT" >"$b_conf/imeta.sha256:img1"
    out="$(DK_IMG_MODE=1 DK_IMAGE_RM_FAIL='Error response from daemon: conflict: image is being used' RD_OWNER="$owner" run_owner "$b_conf" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "K(rm-conflict) exits 0 (rc=$rc)"
    case_check "$(grep -qF 'reason=in-use-refused' <<<"$out" && echo 0 || echo 1)" "K(rm-conflict) logs reason=in-use-refused"
    case_check "$(grep -qF 'failed=0' <<<"$out" && echo 0 || echo 1)" "K(rm-conflict) leaves failed=0"

    # (10) image rm hard error -> ERR, failed=1, rc=4
    local b_err
    b_err="$(mk_state "$T/k-err")"
    printf 'Total reclaimed space: 0B\n' >"$b_err/image.out"
    printf 'Images\t0B (0%%)\n' >"$b_err/df"
    printf 'sha256:img1\ttortoise-selfhost:smoke-123\n' >>"$b_err/images"
    printf '%s\t\n' "$ANCIENT" >"$b_err/imeta.sha256:img1"
    out="$(DK_IMG_MODE=1 DK_IMAGE_RM_FAIL='permission denied' RD_OWNER="$owner" run_owner "$b_err" --apply)"; rc=$?
    case_check "$([ "$rc" = 4 ] && echo 0 || echo 1)" "K(rm-error) exits 4 (rc=$rc)"
    case_check "$(grep -qF 'reason=remove-failed' <<<"$out" && echo 0 || echo 1)" "K(rm-error) logs reason=remove-failed"
    case_check "$(grep -qF 'failed=1' <<<"$out" && echo 0 || echo 1)" "K(rm-error) increments failed=1"

    # (11) tag-only Untagged: removal (no Deleted:) -> REAPED logged, reclaimed_any=0
    local b_tag
    b_tag="$(mk_state "$T/k-tagonly")"
    printf 'Total reclaimed space: 0B\n' >"$b_tag/image.out"
    printf 'Images\t0B (0%%)\n' >"$b_tag/df"
    printf 'sha256:img1\ttortoise-selfhost:smoke-123\n' >>"$b_tag/images"
    printf '%s\t\n' "$ANCIENT" >"$b_tag/imeta.sha256:img1"
    out="$(DK_IMG_MODE=1 DK_IMAGE_RM_OUT='Untagged: tortoise-selfhost:smoke-123' RD_OWNER="$owner" run_owner "$b_tag" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "K(tag-only) exits 0 (rc=$rc)"
    case_check "$(grep -qF 'REAPED image:tortoise-selfhost:smoke-123' <<<"$out" && echo 0 || echo 1)" "K(tag-only) logs REAPED"
    case_check "$(grep -qF 'reclaimed_any=0' <<<"$out" && echo 0 || echo 1)" "K(tag-only) leaves reclaimed_any=0 without Deleted:"
    return $((CASE_FAIL > 0))
}

# The live tag changed, so only the inspect result can protect the old image.
case_inspect_race() {
    local owner="$1" base out rc err live status db gone other
    base="$(mk_state "$T/inspect-race")"
    live="sha256:$(printf '%064d' 5)"
    db="$(printf '%064d' 1)"
    gone="$(printf '%064d' 2)"
    other="$(printf '%064d' 3)"
    printf 'db:moved\n' >"$base/ps-images"
    printf '%s\n' "$live" >"$base/cimg.$db"
    printf '%s\tdb:old\nsha256:unused\tunused:old\n' "$live" >"$base/images"
    printf '%s\t\n' "$ANCIENT" >"$base/imeta.$live"
    printf '%s\t\n' "$ANCIENT" >"$base/imeta.sha256:unused"
    # A short ID reported missing would evade an exact match against the full ID.
    printf '%s\n' "$gone" >"$base/recheck"
    printf 'Error response from daemon: No such container: %s\n' "${gone:0:12}" >"$base/inspect.err"
    for err in shortened blank embedded-blank trailing-blank malformed duplicate; do
        : >"$base/calls"
        case "$err" in
            shortened) printf '%s\n' "${gone:0:12}" ;;
            blank) printf '\n' ;;
            embedded-blank) printf '%s\n\n%s\n' "$db" "$gone" ;;
            trailing-blank) printf '%s\n\n' "$db" ;;
            malformed) printf 'G%s\n' "${gone:1}" ;;
            duplicate) printf '%s\n' "$db" "$db" ;;
        esac >"$base/ps-cids"
        out="$(DK_IMG_MODE=1 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
        case_check "$([ "$rc" = 0 ] && grep -q 'census=partial .*unmeasurable=1 ' <<<"$out" && echo 0 || echo 1)" "partial census on $err initial IDs"
        case_check "$(called "$base" 'image rm' && echo 1 || echo 0)" "zero removals on $err initial IDs"
        case_check "$(called "$base" 'inspect --type=container' && echo 1 || echo 0)" "reject $err initial IDs before inspect"
    done
    : >"$base/calls"
    : >"$base/ps-cids"
    out="$(DK_IMG_MODE=1 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && grep -q 'census=ok .*unmeasurable=0 ' <<<"$out" && called "$base" 'image rm unused:old' && echo 0 || echo 1)" "empty initial listing permits cleanup"
    printf '%s\n' "$db" >"$base/recheck"
    printf '%s\n' "$db" "$gone" >"$base/ps-cids"
    for err in "Error: No such object: $gone" "error: no such object: $gone" \
               "Error response from daemon: No such container: $gone"; do
        : >"$base/calls"
        printf '%s\n' "$err" >"$base/inspect.err"
        out="$(DK_IMG_MODE=1 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
        case_check "$([ "$rc" = 0 ] && grep -q 'census=ok .*unmeasurable=0 ' <<<"$out" && echo 0 || echo 1)" "complete scan after $err"
        case_check "$([ "$(grep '^image rm ' "$base/calls")" = 'image rm unused:old' ] && echo 0 || echo 1)" "protect the inspected survivor's image and remove only unused:old after $err"
    done
    case_check "$(called "$base" 'inspect --type=container --format' && echo 0 || echo 1)" "avoid generic inspect masking daemon errors"
    # Docker can report the same missing-container message for HTTP 403, 500 and 404.
    printf '%s\n' "$db" "$other" "$gone" >"$base/ps-cids"
    printf 'Error response from daemon: No such container: %s\n' "$other" "$gone" >"$base/inspect.err"
    for err in still-listed failed malformed blank; do
        : >"$base/calls"
        status=0
        case "$err" in
            still-listed) printf '%s\n' "$db" "$gone" >"$base/recheck" ;;
            failed) status=1; : >"$base/recheck" ;;
            malformed) printf '%s\ninvalid\n' "$db" >"$base/recheck" ;;
            blank) printf '\n' >"$base/recheck" ;;
        esac
        out="$(DK_IMG_MODE=1 DK_RECHECK_RC="$status" RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
        case_check "$([ "$rc" = 0 ] && grep -q 'census=partial .*unmeasurable=1 ' <<<"$out" && echo 0 || echo 1)" "partial census on $err recheck"
        case_check "$(called "$base" 'image rm' && echo 1 || echo 0)" "zero removals on $err recheck"
        case_check "$([ "$(grep -Fxc 'ps -a --no-trunc --format {{.ID}}' "$base/calls")" = 2 ] && echo 0 || echo 1)" "one recheck for two missing IDs ($err)"
    done
    : >"$base/calls"
    : >"$base/recheck"
    printf '%s\n' "$other" "$gone" >"$base/ps-cids"
    out="$(DK_IMG_MODE=1 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && grep -q 'census=ok .*unmeasurable=0 ' <<<"$out" && called "$base" 'image rm unused:old' && echo 0 || echo 1)" "successful empty recheck confirms all containers gone"
    for err in 'Error response from daemon: not supported' 'permission denied' 'Error: No such object: unrelated' \
               "Error: No such object: $gone"$'\nError response from daemon: unavailable' \
               "Error: No such object: $db" 'timeout' 'missing result' 'bad digest' 'silent failure' 'false success'; do
        : >"$base/calls"
        status=1
        printf '%s\n' "$live" >"$base/cimg.$db"
        printf '%s\n' "$db" "$gone" >"$base/ps-cids"
        case "$err" in
            timeout) status=124; printf 'Error: No such object: %s\n' "$gone" >"$base/inspect.err" ;;
            'bad digest') printf 'sha256:bad\n' >"$base/cimg.$db"; printf 'Error: No such object: %s\n' "$gone" >"$base/inspect.err" ;;
            'silent failure') printf '%s\n' "$db" >"$base/ps-cids"; : >"$base/inspect.err" ;;
            'false success') status=0; printf 'Error: No such object: %s\n' "$gone" >"$base/inspect.err" ;;
            'missing result') status=0; : >"$base/inspect.err" ;;
            *) printf '%s\n' "$err" >"$base/inspect.err" ;;
        esac
        out="$(DK_IMG_MODE=1 DK_INSPECT_RC="$status" RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
        case_check "$(called "$base" 'inspect --type=container' && echo 0 || echo 1)" "reached inspect for $err"
        case_check "$([ "$rc" = 0 ] && grep -q 'census=partial .*unmeasurable=1 ' <<<"$out" && echo 0 || echo 1)" "partial census on $err"
        case_check "$(called "$base" 'image rm' && echo 1 || echo 0)" "zero removals on $err"
    done
    return $((CASE_FAIL > 0))
}

# The replacement starts after the image-reference listing. Even a non-forced
# removal can untag app:active while app:other still names the same image.
case_inspect_replacement() {
    local owner="$1" base out rc gone replacement db app live scenario
    gone="$(printf '%064d' 1)"
    replacement="$(printf '%064d' 2)"
    db="$(printf '%064d' 3)"
    app="sha256:$(printf '%064d' 4)"
    live="sha256:$(printf '%064d' 5)"
    for scenario in alone with-survivor; do
        base="$(mk_state "$T/replacement-$scenario")"
        printf '%s\tapp:active\n%s\tapp:other\n' "$app" "$app" >"$base/images"
        printf '%s\t\n' "$ANCIENT" >"$base/imeta.$app"
        printf '%s\n' "$app" >"$base/cimg.$replacement"
        printf '%s\n' "$gone" >"$base/ps-cids"
        printf 'Error response from daemon: No such container: %s\n' "$gone" >"$base/inspect.err"
        printf '%s\n' "$replacement" >"$base/recheck"
        if [ "$scenario" = with-survivor ]; then
            printf '%s\n' "$db" >>"$base/ps-cids"
            printf '%s\n' "$live" >"$base/cimg.$db"
            printf '%s\n' "$db" >>"$base/recheck"
        fi
        out="$(DK_IMG_MODE=1 RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
        case_check "$([ "$rc" = 0 ] && grep -q 'census=partial .*unmeasurable=1 ' <<<"$out" && echo 0 || echo 1)" "partial census on replacement ($scenario)"
        case_check "$(grep -qF 'lists a newly observed container absent from the inspected census' <<<"$out" && echo 0 || echo 1)" "identify replacement ($scenario)"
        case_check "$(called "$base" 'image rm' && echo 1 || echo 0)" "zero removals on replacement ($scenario)"
    done
    return $((CASE_FAIL > 0))
}

# ── L: a FULL / must not fail the class closed on its scratch/census file (#4361) ────────────────
# MEASURED 2026-12-19 on pi-cell-4 (0 bytes free on `/`): /tmp was unusable, the process-census file
# could not be written, and the docker class failed closed on the pass it was needed. bounded.sh now
# falls back to a writable tmpfs candidate; this arm proves the OWNER uses that fallback and discloses it,
# and that with NO writable scratch anywhere it still fails closed rather than reaping blind.
case_l() { # <owner-script>
    local owner="$1" base out rc lfb
    base="$(mk_state "$T/l")"
    add_container "$base" c1 buildx_buildkit_builder-old0000000 "$ANCIENT"
    lfb="$T/lfb"; rm -rf "$lfb"; mkdir -p "$lfb"
    out="$(TMPDIR="$T/l-no-such-tmpdir" TB_BOUND_TMP_FALLBACKS="$lfb" RD_OWNER="$owner" run_owner "$base" --apply)"; rc=$?
    case_check "$([ "$rc" = 0 ] && echo 0 || echo 1)" "L a pass with an unusable TMPDIR still runs via the tmpfs fallback (rc=$rc)"
    case_check "$(called "$base" 'rm -f' && echo 0 || echo 1)" "L … and the aged builder is really reaped"
    case_check "$(grep -qF 'scratch fallback' <<<"$out" && echo 0 || echo 1)" "L … and the scratch fallback is disclosed on the class output"
    # Negative control: no writable scratch anywhere is still fail-closed, never a blind pass.
    local base2
    base2="$(mk_state "$T/l-none")"
    add_container "$base2" c1 buildx_buildkit_builder-old0000000 "$ANCIENT"
    out="$(TMPDIR="$T/l-no-such-tmpdir" TB_BOUND_TMP_FALLBACKS="" RD_OWNER="$owner" run_owner "$base2" --apply)"; rc=$?
    case_check "$([ "$rc" = 3 ] && echo 0 || echo 1)" "L with no writable scratch anywhere the class still FAILS CLOSED (rc=$rc)"
    case_check "$(grep -qF 'CENSUS UNREADABLE' <<<"$out" && echo 0 || echo 1)" "L … and names the unreadable census"
    case_check "$(called "$base2" 'rm -f' && echo 1 || echo 0)" "L … and removes nothing blind"
    return $((CASE_FAIL > 0))
}

# ── mutations ────────────────────────────────────────────────────────────────────────────────
MUT_DIR="$T/mut"; mkdir -p "$MUT_DIR"
MUT_A_AGE="$MUT_DIR/a-age.sh"
MUT_A_PREFIX="$MUT_DIR/a-prefix.sh"
MUT_B_ZERO="$MUT_DIR/b-zero.sh"
MUT_C_WIDE="$MUT_DIR/c-wide.sh"
MUT_C_NOPROT="$MUT_DIR/c-noprot.sh"
MUT_D_ARM="$MUT_DIR/d-arm.sh"
MUT_D_VER="$MUT_DIR/d-ver.sh"
MUT_D_DRY3="$MUT_DIR/d-dry3.sh"
MUT_D_DRY4="$MUT_DIR/d-dry4.sh"
MUT_E_TOTAL="$MUT_DIR/e-total.sh"
MUT_F_STOPPED="$MUT_DIR/f-stopped.sh"
MUT_G_CENSUS="$MUT_DIR/g-census.sh"
MUT_H_REPROBE="$MUT_DIR/h-reprobe.sh"
MUT_I_SCOPE="$MUT_DIR/i-scope.sh"
MUT_J_SEAM="$MUT_DIR/j-seam.sh"
MUT_K_PERSIST="$MUT_DIR/k-persist.sh"
MUT_K_INUSE="$MUT_DIR/k-inuse.sh"
MUT_K_IMGFAIL="$MUT_DIR/k-imgfail-guard.sh"
MUT_L_SCRATCH="$MUT_DIR/l-scratch.sh"

mut_ok=1
apply_mutation "$OWNER" "$MUT_A_AGE" 's/^        if \[ "\$age" -lt "\$REAP_DOCKER_BUILDX_MIN_AGE_SECONDS" \]; then$/        if false; then/' \
    || { printf '  ❌ mutation A(age) could not be applied (the age comparison moved)\n'; mut_ok=0; }
# The prefix predicate is a one-line case arm; the mutation makes EVERY name a candidate.
apply_mutation "$OWNER" "$MUT_A_PREFIX" 's/^    case "\${1:-}" in buildx_buildkit_builder-\*) return 0 ;; esac$/    case "${1:-}" in *) return 0 ;; esac/' \
    || { printf '  ❌ mutation A(prefix) could not be applied (the prefix predicate moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_B_ZERO" 's/^    \[ "\$e" -ge 946684800 \] || return 1$/    :/' \
    || { printf '  ❌ mutation B(zero-guard) could not be applied (the pre-2000 bound moved)\n'; mut_ok=0; }
# C is a PAIR: the widened prefix alone must still KEEP the protected names (so `case_c` runs green
# against it), and widening the prefix while neutering the list must remove them.
apply_mutation "$OWNER" "$MUT_C_WIDE" 's/^    case "\${1:-}" in buildx_buildkit_builder-\*) return 0 ;; esac$/    case "${1:-}" in *) return 0 ;; esac/' \
    || { printf '  ❌ mutation C(wide) could not be applied\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_C_NOPROT" \
    's/^    case "\${1:-}" in buildx_buildkit_builder-\*) return 0 ;; esac$/    case "${1:-}" in *) return 0 ;; esac/; s/^is_protected_name() { # <name>$/is_protected_name() { return 1; # <name>/' \
    || { printf '  ❌ mutation C(noprot) could not be applied\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_D_ARM" 's/^        if \[ "\$VOLUMES" != 1 \]; then$/        if false; then/' \
    || { printf '  ❌ mutation D(arm) could not be applied (the volume arming gate moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_D_VER" 's/^    if \[ "\$SERVER_MAJOR" -lt 23 \]; then$/    if false; then/' \
    || { printf '  ❌ mutation D(version) could not be applied (the pre-23 gate moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_D_DRY3" 's/^    if is_dry; then arm3_report_dry "\$srv"; return 0; fi$/    :/' \
    || { printf '  ❌ mutation D(dry arm3) could not be applied (the arm-3 dry-run guard moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_D_DRY4" 's/^    if is_dry; then arm4_report_dry; return 0; fi$/    :/' \
    || { printf '  ❌ mutation D(dry arm4) could not be applied (the arm-4 dry-run guard moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_E_TOTAL" 's/^            Total:\*)$/            __never__)/' \
    || { printf '  ❌ mutation E(Total:) could not be applied (the BuildKit total arm moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_F_STOPPED" 's/^            if \[ -d "\$ROOT_DIR" \]; then$/            if false; then/' \
    || { printf '  ❌ mutation F(stopped) could not be applied (the data-root test moved)\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_G_CENSUS" 's/^if ! ps_read; then$/if false; then/' \
    || { printf '  ❌ mutation G(census gate) could not be applied\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_H_REPROBE" 's/^    if ! ps_read; then$/    if false; then/' \
    || { printf '  ❌ mutation H(re-probe) could not be applied\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_I_SCOPE" 's/^is_buildx_state_volume() {$/is_buildx_state_volume() { return 0; #/' \
    || { printf '  ❌ mutation I(volume scope) could not be applied\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_J_SEAM" 's/^        0\*) printf /        x*) printf /' \
    || { printf '  ❌ mutation J(leading zero) could not be applied\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_K_PERSIST" 's/^        if \[ "\$persist" = "true" \]; then$/        if false; then/' \
    || { printf '  ❌ mutation K(ci.persist) could not be applied\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_K_INUSE" 's/^        if _image_in_use "\$img_id" "\$refs" "\$used_img_ids" "\$used_img_refs"; then$/        if false; then/' \
    || { printf '  ❌ mutation K(in-use) could not be applied\n'; mut_ok=0; }
apply_mutation "$OWNER" "$MUT_K_IMGFAIL" '/^arm4_reap_aged_unused_images() {/,/^}/ s/^    if \[ "\$_irc" -ne 0 \]; then$/    if false; then/' \
    || { printf '  ❌ mutation K(images-fail guard) could not be applied (the images rc guard moved)\n'; mut_ok=0; }
# L: the owner ignores bounded.sh's fallback dir and writes its census on ${TMPDIR:-/tmp} anyway.
apply_mutation "$OWNER" "$MUT_L_SCRATCH" 's#^BOUND_TMP=.*#BOUND_TMP="${TMPDIR:-/tmp}"#' \
    || { printf '  ❌ mutation L(scratch fallback) could not be applied (the BOUND_TMP line moved)\n'; mut_ok=0; }
[ "$mut_ok" = 1 ] || bad "one or more mutations could not be applied — the cases they back cover nothing"

printf '── reap-docker.test.sh ──────────────────────────────────────────────\n'

expect_pass "A  the age gate reaps an aged builder and keeps the young one"              case_a "$OWNER"
expect_fail "A mutant: the age comparison removed (the young builder is reaped too)"     case_a "$MUT_A_AGE"
expect_fail "A mutant: the prefix predicate widened (every container a candidate)"       case_a "$MUT_A_PREFIX"

expect_pass "B  a zero/sentinel creation time is unmeasurable, never 'old'"               case_b "$OWNER"
expect_fail "B mutant: the pre-2000 bound removed (0001-01-01 becomes maximally aged)"    case_b "$MUT_B_ZERO"

expect_pass "C  protected / lane-container-reap names survive a WIDENED prefix"           case_c "$MUT_C_WIDE"
expect_fail "C mutant: prefix widened AND the protected list neutered (DB removed)"      case_c "$MUT_C_NOPROT"

expect_pass "D  the volume arms: default-armed (--no-volumes disarms), version-gated, dry-run safe" case_d "$OWNER"
expect_fail "D mutant: the volume arming gate removed (a disarmed pass deletes a volume)" case_d "$MUT_D_ARM"
expect_fail "D mutant: the pre-23 version gate removed (named volumes at risk)"           case_d "$MUT_D_VER"
expect_fail "D mutant: the arm-3 dry-run guard removed (a dry run prunes)"                case_d "$MUT_D_DRY3"
expect_fail "D mutant: the arm-4 dry-run guard removed (a dry run prunes images)"         case_d "$MUT_D_DRY4"

expect_pass "E  reclaimed_any is PARSED from docker's own figures (both spellings)"       case_e "$OWNER"
expect_fail "E mutant: the BuildKit 'Total:' arm removed (a real reclaim reads as 0B)"    case_e "$MUT_E_TOTAL"

expect_pass "F  the four daemon states, only one of them benign"                          case_f "$OWNER"
expect_fail "F mutant: the data-root test neutered (stopped daemon with data on disk reads rc=0)" case_f "$MUT_F_STOPPED"

expect_pass "G  an unreadable process census removes NOTHING"                             case_g "$OWNER"
expect_fail "G mutant: the initial census gate removed (it reaps blind)"                  case_g "$MUT_G_CENSUS"

expect_pass "H  a build that STARTS during the pass keeps its builder (TOCTOU re-probe)"  case_h "$OWNER"
expect_fail "H mutant: the re-probe neutered (the stale census is reused)"                case_h "$MUT_H_REPROBE"

expect_pass "I  a dangling NAMED volume that is not BuildKit state is never touched"      case_i "$OWNER"
expect_fail "I mutant: the buildx-state predicate widened (falkordb_data removed)"        case_i "$MUT_I_SCOPE"

expect_pass "J  a leading-zero / non-numeric / zero age floor is REFUSED at startup"      case_j "$OWNER"
expect_fail "J mutant: the leading-zero refusal removed (octal read as decimal)"          case_j "$MUT_J_SEAM"

expect_pass "ARM4 classifies vanished containers and refuses incomplete scans" case_inspect_race "$OWNER"
expect_pass "ARM4 protects multi-tag images when a replacement appears during recheck" case_inspect_replacement "$OWNER"
expect_pass "K  Docker 29 null-label fallback reaps aged unused image and respects guards" case_k "$OWNER"
expect_fail "K mutant: ci.persist check neutered (persisted image removed)"                case_k "$MUT_K_PERSIST"
expect_fail "K mutant: container-reference check neutered (in-use image removed)"          case_k "$MUT_K_INUSE"
expect_fail "K mutant: images-fail rc guard removed (unreadable listing proceeds to image rm)" case_k "$MUT_K_IMGFAIL"

expect_pass "L  an unusable TMPDIR falls back to a writable scratch dir (full / must not fail closed)" case_l "$OWNER"
expect_fail "L mutant: the owner ignores the fallback and writes on /tmp — the full-disk fail-closed shape" case_l "$MUT_L_SCRATCH"

printf '\n──────────────────────────────\n'
printf 'passed: %s   failed: %s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
exit 0
