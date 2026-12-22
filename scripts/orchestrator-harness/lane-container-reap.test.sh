#!/usr/bin/env bash
# lane-container-reap.test.sh — hermetic self-check for lane-container-reap.sh (#2868).
#
# WHY THIS SUITE EXISTS. The reaper DELETES containers, so a green suite that only proves "it runs"
# is worthless. Each leg below pins one deletion gate, in BOTH directions where it can — so a gate
# reverted (deleted) REDDENS the leg that needs it:
#
#   AGE          a container younger than MIN_AGE is KEPT (too-recent), however orphaned it looks;
#                the SAME container past MIN_AGE is reaped — so dropping the age arm breaks both.
#   PROCESS      a foreign process whose argv names the container (or its PR token) KEEPS it
#                (live-process); a name held ONLY by the reaper's own row is EXCLUDED (self-exclusion
#                — a witness that reads its own reader would report every container as live).
#   CLAIM        a live claim ref in the snapshot KEEPS the PR container (claim-live); an absent
#                ref reaps it.
#   WORKTREE     a `fdb-lane-<slug>` whose slug is listed in git worktree KEEPS it (worktree-live);
#                an absent slug reaps it.
#   PROTECTED    the shared instances are never candidates, whatever their age.
#   OUTSIDE      a name outside the managed patterns is not a row at all.
#   FAIL-CLOSED  an unreadable ps / docker aborts the WHOLE pass (exit 3), never "kept".
#
# #3372 added the cases the SCHEDULED pass needs, each of which is red on the pre-#3372 script (measured:
# 23 assertions, including a fail-OPEN where a FAILED claims fetch reaped a container):
#   L/L2  REAL date parsing of Go RFC3339Nano fractions — with the host's date, and with the host's date
#         unable to parse at all (stock macOS), where the pass used to report every container as
#         `unreadable-age` and exit 0.
#   M     `HARNESS_SCRIPT_PATH` under a piped `bash -s` (the macOS TCC launcher's shape), and an
#         unreadable `git worktree list` ABSTAINING instead of reading as "owner gone".
#   N     zero containers is a CLEAN pass; an unreadable `docker ps` is still fail-closed.
#   O     the `#2466` claims-snapshot header: `failed`/unreadable ABSTAIN, genuinely absent only KEEPs.
#   P     the durable per-container log, the atomic status record, and the overlap lock (defer on a live
#         holder without touching the record; reclaim a dead holder's stale lock).
#
# Hermetic by construction: stub `docker`/`ps`/`git`/`date`/`timeout` shims on a fake PATH, a fake
# claim snapshot and worktree list, a pinned clock. No real container is ever removed.
#
# Run: bash scripts/orchestrator-harness/lane-container-reap.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REAPER="$HERE/lane-container-reap.sh"
PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }
eq()   { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got: $1, want: $2)"; fi; }
has()  { case "$1" in *"$2"*) ok "$3" ;; *) bad "$3 (missing: $2)"; esac; }
hasnt(){ case "$1" in *"$2"*) bad "$3 (unexpected: $2)" ;; *) ok "$3" ;; esac; }

REAL_SHA1="$(command -v sha1sum || echo sha1sum)"
T="$(mktemp -d "${TMPDIR:-/tmp}/lane-container-reap-test.XXXXXX")"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/bin" "$T/state"

NOW=1790000000                      # pinned clock; the suite never reads the real one
MIN_AGE=14400
# ⛔ A REAL DIRECTORY, NOT `/repo` (agent-infra#1974). The reaper now resolves REPO through the box's
# ONE resolver, which PROVES the value is a checkout — so a fixture path that exists nowhere would be
# refused before any arm ran. (That is the defect the resolver removes: `/repo`, `/tmp/cell` and a
# developer's home directory were all "paths the script invented" and the arms could not tell.)
REPO="$T/repo"
mkdir -p "$REPO"
SNAP="$T/state/claims-snapshot"
RM_LOG="$T/rm.log"
export NOW MIN_AGE REPO SNAP RM_LOG

# two distinct Created timestamps: OLD (past MIN_AGE) and NEW (inside MIN_AGE)
RFC_OLD="2026-09-14T10:00:00Z"; EPOCH_OLD=$(( NOW - 86400 ))
RFC_NEW="2026-09-20T10:00:00Z"; EPOCH_NEW=$(( NOW - 60 ))
export RFC_OLD EPOCH_OLD RFC_NEW EPOCH_NEW

# ── the shims ─────────────────────────────────────────────────────────────────────────────────────
# `timeout` is a passthrough that `exec`s the command, so the `ps` stub's $PPID IS the reaper's own
# pid — which is what lets the self-exclusion leg place a row on the reaper itself.
cat > "$T/bin/timeout" <<'SH'
#!/bin/sh
shift
exec "$@"
SH

# `date` answers two shapes: `+%s` (now) and `-u -d <rfc3339> +%s` (a container's Created epoch).
cat > "$T/bin/date" <<'SH'
#!/bin/sh
case " $* " in
  *" -d "*)
    # the rfc3339 is the 3rd arg (after -u -d); map it back to an epoch
    for a in "$@"; do case "$a" in -u|-d|+%s) ;; *) rfc="$a" ;; esac; done
    if [ "$rfc" = "$RFC_NEW" ]; then printf '%s\n' "$EPOCH_NEW"; else printf '%s\n' "$EPOCH_OLD"; fi
    ;;
  *) printf '%s\n' "$NOW" ;;
esac
SH

# `docker` answers: ps -a (name, state, and an optional 3rd column marking a `ci` LABEL), inspect
# (one Created per name), rm -f (recorded). DOCKER_CREATED_MAP (name<TAB>created) overrides inspect, so a
# case can hand the reaper EXACTLY the timestamp shape it is about (Go RFC3339Nano, whole seconds,
# garbage). DOCKER_PS_FAIL/DOCKER_EMPTY model an unreadable daemon and a reachable-but-empty one.
# ⛔ THE THIRD ps COLUMN IS HOW A LABEL IS EXPRESSED. The reaper's single `docker ps` asks for
# `{{.Label "tortoise-ci-falkordb"}}` and `{{.Label "tortoise-ci-postgres"}}`; a list row whose third
# column is `ci` therefore answers the first label, which is what `--ci-only`/`population` classify on.
# ⛔ DOCKER_INSPECT_FAIL_AFTER=1 makes an inspect succeed ONCE and then fail with a NON-"no such" error,
# which is the TOCTOU window `remove_one()` must ABSTAIN on (a real daemon refusing, not the container
# having vanished).
cat > "$T/bin/docker" <<'SH'
#!/bin/sh
case " $* " in
  *" ps -a "*)
    [ "${DOCKER_PS_FAIL:-0}" = 1 ] && exit 1
    [ "${DOCKER_EMPTY:-0}" = 1 ] && exit 0
    awk -F'\t' '{ printf "%s\t%s\t%s\t\n", $1, $2, ($3 == "ci" ? "tortoise-ci-falkordb" : "") }' "$DOCKER_LIST"
    ;;
  *" inspect "*)
    name=""
    for a in "$@"; do case "$a" in -*) ;; *) name="$a" ;; esac; done
    if [ "${DOCKER_INSPECT_FAIL_AFTER:-0}" = 1 ] && [ -n "${DOCKER_CNT_DIR:-}" ]; then
        n="$(cat "$DOCKER_CNT_DIR/$name" 2>/dev/null || echo 0)"
        n=$((n + 1))
        printf '%s\n' "$n" > "$DOCKER_CNT_DIR/$name"
        if [ "$n" -gt 1 ]; then
            printf 'Error response from daemon: driver failed programming external connectivity\n' >&2
            exit 1
        fi
    fi
    # DOCKER_GONE models a container that disappears mid-pass (the lane's own `reap_orphans()` does
    # exactly that). DOCKER_GONE_AFTER=1 makes it vanish only AFTER one successful inspect, which is the
    # removal re-check window.
    if [ -n "${DOCKER_GONE:-}" ] && [ "$name" = "$DOCKER_GONE" ]; then
        if [ "${DOCKER_GONE_AFTER:-0}" = 1 ] && [ -n "${DOCKER_CNT_DIR:-}" ]; then
            n="$(cat "$DOCKER_CNT_DIR/$name" 2>/dev/null || echo 0)"
            if [ "$n" -gt 0 ]; then printf 'Error: No such object: %s\n' "$name" >&2; exit 1; fi
            printf '%s\n' "$((n + 1))" > "$DOCKER_CNT_DIR/$name"
        else
            printf 'Error: No such object: %s\n' "$name" >&2; exit 1
        fi
    fi
    # ⛔ A SUCCESSFUL INSPECT THAT WARNS ON STDERR. Canonical shape: `Error loading config file:
    # ~/.docker/config.json: permission denied`, printed for every subcommand when the unit's derived
    # HOME differs from the account that created that file. If stderr is merged into the VALUE the pass
    # abstains — removing nothing — for ever, on a healthy daemon.
    if [ "${DOCKER_WARN:-0}" = 1 ]; then
        printf 'WARNING: Error loading config file: /home/x/.docker/config.json: permission denied\n' >&2
    fi
    if [ -n "${DOCKER_CREATED_MAP:-}" ] && [ -f "$DOCKER_CREATED_MAP" ]; then
        v="$(awk -F'\t' -v n="$name" '$1 == n { print $2; exit }' "$DOCKER_CREATED_MAP")"
        [ -n "$v" ] && { printf '%s\n' "$v"; exit 0; }
    fi
    if [ -n "${NEW_NAMES:-}" ] && grep -Fxq "$name" "$NEW_NAMES" 2>/dev/null; then
        printf '%s\n' "$RFC_NEW"
    else
        printf '%s\n' "$RFC_OLD"
    fi
    ;;
  *" rm -f "*)
    name=""
    for a in "$@"; do case "$a" in -f|rm) ;; *) name="$a" ;; esac; done
    printf '%s\n' "$name" >> "$RM_LOG"
    exit 0
    ;;
esac
exit 0
SH

# `ps` emits the fixture table (space-separated pid ppid etime args), plus the reaper's own row at $PPID.
# ⛔ THE `etime` COLUMN IS NOT DECORATION: the `ci` census derives a `Runner.Worker`'s START from it
# (`now - etime`), so a fixture without it would be unparseable and every `ci` container would abstain.
cat > "$T/bin/ps" <<'SH'
#!/bin/sh
printf '%s %s %s %s\n' "$PPID" "1" "00:05" "/bin/bash lane-container-reap.sh"
printf '%s %s %s %s\n' "1" "0" "09-08:09:08" "/sbin/init"
cat "$PS_FIXTURE"
SH

# `git` answers the resolver's proof and `worktree list --porcelain`. The proof arm is what makes the
# fixture honest: `STUB_IS_CHECKOUT=0` models a directory that is NOT a checkout, which is the shape
# the reaper must refuse rather than sweep. GIT_CALL_LOG records every invocation, so an arm can prove
# that `--ci-only` never touched git at all.
cat > "$T/bin/git" <<'SH'
#!/bin/sh
[ -n "${GIT_CALL_LOG:-}" ] && printf '%s\n' "$*" >> "$GIT_CALL_LOG"
case " $* " in
  *" rev-parse --show-toplevel "*)
    if [ "${STUB_IS_CHECKOUT:-1}" = 1 ]; then printf '%s\n' "$REPO"; exit 0; fi
    exit 1 ;;
  *" worktree list "*)
    [ "${STUB_WT_FAIL:-0}" = 1 ] && exit 1
    cat "$WORKTREE_LIST"
    ;;
esac
exit 0
SH
chmod +x "$T/bin"/*

# $T/nodate-bin — the same stubs WITHOUT a `date`, for the legs that must exercise the HOST's own date
# chain. A date shim ahead of /bin/date would turn those legs into tests of the shim.
mkdir -p "$T/nodate-bin"
for _s in docker ps git timeout; do ln -sf "$T/bin/$_s" "$T/nodate-bin/$_s"; done

# ── helpers ──────────────────────────────────────────────────────────────────────────────────────
slug_for() { printf '%s' "$1" | "$REAL_SHA1" | cut -c1-10; }

# run_reaper <env…> — one pass with the stub PATH and seams.
# ⛔ `LANE_CONTAINER_CI_ONLY`/`REAP_CI_CLOCK_MARGIN_S` ARE SCRUBBED, NOT INHERITED (agent-infra#4435): this
# box may export either, and a leg that meant to test the default would silently grade the ambient value.
# A leg that WANTS a non-default asks for it through the REAPER_CI_ONLY / REAPER_CLOCK_MARGIN seams below.
run_reaper() {
    (
        PATH="$T/bin:$PATH"
        unset LANE_CONTAINER_CI_ONLY REAP_CI_CLOCK_MARGIN_S LANE_CONTAINER_STATE_DIR_FALLBACKS
        export LANE_CONTAINER_TMPFS_ROOT="$T/shm"
        export LANE_CONTAINER_DOCKER_BIN="$T/bin/docker"
        export LANE_CONTAINER_PS_BIN="$T/bin/ps"
        export LANE_CONTAINER_GIT_BIN="$T/bin/git"
        export LANE_CONTAINER_SHA1_BIN="$REAL_SHA1"
        export LANE_CONTAINER_DATE_BIN="$T/bin/date"
        export LANE_CONTAINER_TIMEOUT_BIN="$T/bin/timeout"
        export LANE_CONTAINER_REPO="$REPO"
        export LANE_CONTAINER_CLAIM_SNAPSHOT="$SNAP"
        export LANE_CONTAINER_MIN_AGE="$MIN_AGE"
        export LANE_CONTAINER_NOW="$NOW"
        export LANE_CONTAINER_LOG="${REAPER_LOG-}"
        export LANE_CONTAINER_STATE_DIR="$T/state"
        [ -n "${REAPER_STATUS:-}" ] && export LANE_CONTAINER_STATUS="$REAPER_STATUS"
        [ -n "${REAPER_LOCK:-}" ] && export LANE_CONTAINER_LOCK_FILE="$REAPER_LOCK"
        [ -n "${REAPER_CI_ONLY:-}" ] && export LANE_CONTAINER_CI_ONLY="$REAPER_CI_ONLY"
        [ -n "${REAPER_CLOCK_MARGIN:-}" ] && export REAP_CI_CLOCK_MARGIN_S="$REAPER_CLOCK_MARGIN"
        bash "$REAPER" "$@"
    )
}

# run_reaper_ci — the STANDALONE RUNNER shape (agent-infra#4435): no repo var, no checkout, and a git that
# records every call so an arm can assert the pass never consulted one.
run_reaper_ci() {
    (
        PATH="$T/bin:$PATH"
        unset LANE_CONTAINER_CI_ONLY REAP_CI_CLOCK_MARGIN_S LANE_CONTAINER_REPO REPO LANE_CONTAINER_STATE_DIR_FALLBACKS
        export LANE_CONTAINER_TMPFS_ROOT="$T/shm"
        export LANE_CONTAINER_DOCKER_BIN="$T/bin/docker"
        export LANE_CONTAINER_PS_BIN="$T/bin/ps"
        export LANE_CONTAINER_GIT_BIN="$T/bin/git"
        export LANE_CONTAINER_SHA1_BIN="$REAL_SHA1"
        export LANE_CONTAINER_DATE_BIN="$T/bin/date"
        export LANE_CONTAINER_TIMEOUT_BIN="$T/bin/timeout"
        export LANE_CONTAINER_CLAIM_SNAPSHOT="$SNAP"
        export LANE_CONTAINER_MIN_AGE="$MIN_AGE"
        export LANE_CONTAINER_NOW="$NOW"
        export LANE_CONTAINER_LOG="${REAPER_LOG-}"
        export LANE_CONTAINER_STATE_DIR="$T/state"
        [ -n "${REAPER_STATUS:-}" ] && export LANE_CONTAINER_STATUS="$REAPER_STATUS"
        [ -n "${REAPER_LOCK:-}" ] && export LANE_CONTAINER_LOCK_FILE="$REAPER_LOCK"
        [ -n "${REAPER_CI_ONLY:-}" ] && export LANE_CONTAINER_CI_ONLY="$REAPER_CI_ONLY"
        [ -n "${REAPER_CLOCK_MARGIN:-}" ] && export REAP_CI_CLOCK_MARGIN_S="$REAPER_CLOCK_MARGIN"
        bash "$REAPER" "$@"
    )
}

# run_reaper_nodate <env…> — the same pass with NO date pin, i.e. the HOST's own chain. That is the
# shape that was silently inert on macOS, so the suite has to run it rather than stub around it.
# ⛔ THE STUB BIN DIR IS *NOT* ON PATH HERE, DELIBERATELY: a `date` shim ahead of the host's would make
# this leg a test of the shim. Every other tool the pass needs is an explicit LANE_CONTAINER_*_BIN, so
# PATH only has to supply `date` (and python3) — the host's real ones. REAPER_PATH_PREPEND is how the
# fallback leg hides the host's date.
run_reaper_nodate() {
    (
        PATH="${REAPER_PATH_PREPEND:+$REAPER_PATH_PREPEND:}$T/nodate-bin:$PATH"
        unset LANE_CONTAINER_DATE_BIN LANE_CONTAINER_STATE_DIR_FALLBACKS
        export LANE_CONTAINER_TMPFS_ROOT="$T/shm"
        export LANE_CONTAINER_DOCKER_BIN="$T/bin/docker"
        export LANE_CONTAINER_PS_BIN="$T/bin/ps"
        export LANE_CONTAINER_GIT_BIN="$T/bin/git"
        export LANE_CONTAINER_SHA1_BIN="$REAL_SHA1"
        export LANE_CONTAINER_TIMEOUT_BIN="$T/bin/timeout"
        export LANE_CONTAINER_REPO="$REPO"
        export LANE_CONTAINER_CLAIM_SNAPSHOT="$SNAP"
        export LANE_CONTAINER_MIN_AGE="$MIN_AGE"
        export LANE_CONTAINER_NOW="$NOW"
        export LANE_CONTAINER_LOG=""
        export LANE_CONTAINER_STATE_DIR="$T/state"
        bash "$REAPER" "$@"
    )
}

# run_reaper_ci_nodate — the same standalone shape with the HOST date chain, for arms that hand the
# reaper a REAL RFC timestamp (the pinned fixture date answers OLD for anything it does not recognise).
run_reaper_ci_nodate() {
    (
        PATH="$T/nodate-bin:$PATH"
        unset LANE_CONTAINER_CI_ONLY REAP_CI_CLOCK_MARGIN_S LANE_CONTAINER_REPO REPO LANE_CONTAINER_DATE_BIN LANE_CONTAINER_STATE_DIR_FALLBACKS
        export LANE_CONTAINER_TMPFS_ROOT="$T/shm"
        export LANE_CONTAINER_DOCKER_BIN="$T/bin/docker"
        export LANE_CONTAINER_PS_BIN="$T/bin/ps"
        export LANE_CONTAINER_GIT_BIN="$T/bin/git"
        export LANE_CONTAINER_SHA1_BIN="$REAL_SHA1"
        export LANE_CONTAINER_TIMEOUT_BIN="$T/bin/timeout"
        export LANE_CONTAINER_CLAIM_SNAPSHOT="$SNAP"
        export LANE_CONTAINER_MIN_AGE="$MIN_AGE"
        export LANE_CONTAINER_NOW="$NOW"
        export LANE_CONTAINER_LOG=""
        export LANE_CONTAINER_STATE_DIR="$T/state"
        [ -n "${REAPER_CLOCK_MARGIN:-}" ] && export REAP_CI_CLOCK_MARGIN_S="$REAPER_CLOCK_MARGIN"
        bash "$REAPER" "$@"
    )
}

SLUG_OLD="$(slug_for "$REPO/.worktrees/fix-8888")"
SLUG_LIVE="$(slug_for "$REPO/.worktrees/fix-7777")"
SLUG_PROC="$(slug_for "$REPO/.worktrees/fix-6666")"

# ⛔ THE SNAPSHOT CARRIES THE #2466 HEADER, AND THE FIXTURE IS THE POINT (review P1). A headerless file
# is no longer evidence (its read instant is unknowable), so a fixture without one would test the
# refusal rather than the claim logic — and would have hidden the stale-`ok` fail-open this header's
# field 2 now closes.
write_snap() { # <read_at> <ok|failed> [extra rows…]
    printf '#claim-snapshot\t%s\t%s\t0\n' "$1" "$2" > "$SNAP"
    shift 2
    while [ $# -gt 0 ]; do printf '%s\n' "$1" >> "$SNAP"; shift; done
}
write_snap "$NOW" ok \
    "refs/claims/9665-abc123def456	box1:123	$(( NOW + 3600 ))" \
    "refs/claims/pr-9666	box1:123	$(( NOW + 3600 ))"
: > "$RM_LOG"

# DOCKER_LIST: name  state (2 columns; Created comes from `docker inspect`, not here)
cat > "$T/docker.list" <<EOF
cap9664-pg	running
fdb-lane-$SLUG_OLD	running
fdb-lane-$SLUG_LIVE	running
fix9665-pg	running
pr9666pg	running
fix9667-pg	running
falkordb	running
randombox	running
new9668-pg	running
EOF
export DOCKER_LIST="$T/docker.list"
printf 'new9668-pg\n' > "$T/new.names"
export NEW_NAMES="$T/new.names"

# PS_FIXTURE: live processes that name some containers (space-separated pid ppid etime args).
cat > "$T/ps.fixture" <<EOF
55555 1 00:05 /bin/bash -c docker exec fix9667-pg psql
66666 1 00:05 /bin/bash -c docker run --name fdb-lane-$SLUG_PROC redis-server
EOF
export PS_FIXTURE="$T/ps.fixture"

# WORKTREE_LIST: the live slug is listed; the old slug is gone.
cat > "$T/worktree.list" <<EOF
worktree $REPO
worktree $REPO/.worktrees/fix-7777
EOF
export WORKTREE_LIST="$T/worktree.list"

echo " A. a container past MIN_AGE with no process and no claim is WOULD-REMOVE"
out="$(run_reaper --dry-run)"
has "$out" "WOULD-REMOVE cap9664-pg" "old orphaned PR container is reaped"
has "$out" "WOULD-REMOVE fdb-lane-$SLUG_OLD" "old fdb-lane container whose worktree is gone is reaped"

echo " B. AGE: a container younger than MIN_AGE is KEPT too-recent (revert the age arm ⇒ it is reaped)"
out="$(run_reaper --dry-run)"
has "$out" "KEEP new9668-pg — too-recent" "young container is never a candidate"
hasnt "$out" "WOULD-REMOVE new9668-pg" "young container is not reaped"

echo " C. PROCESS: a foreign process naming the container KEEPS it live-process (revert ⇒ reaped)"
printf 'fdb-lane-%s\trunning\n' "$SLUG_PROC" >> "$T/docker.list"
out="$(run_reaper --dry-run)"
has "$out" "KEEP fix9667-pg — live-process" "a live argv witness refuses"
has "$out" "KEEP fdb-lane-$SLUG_PROC — live-process" "a live argv witness refuses a fdb-lane container too"
hasnt "$out" "WOULD-REMOVE fix9667-pg" "never reaped under a live witness"

echo " D. CLAIM: a live claim ref KEEPS the PR container claim-live (revert ⇒ reaped)"
out="$(run_reaper --dry-run)"
has "$out" "KEEP fix9665-pg — claim-live" "refs/claims/<pr>-* refuses"
has "$out" "KEEP pr9666pg — claim-live" "refs/claims/pr-<pr> refuses"

echo " E. WORKTREE: a listed slug KEEPS the fdb-lane container worktree-live (revert ⇒ reaped)"
out="$(run_reaper --dry-run)"
has "$out" "KEEP fdb-lane-$SLUG_LIVE — worktree-live" "a live worktree refuses"

echo " F. PROTECTED: the shared instance is never a candidate (revert ⇒ reaped)"
out="$(run_reaper --dry-run)"
has "$out" "KEEP falkordb — protected-shared" "shared falkordb is protected"
hasnt "$out" "WOULD-REMOVE falkordb" "shared falkordb is never reaped"

echo " G. OUTSIDE: a name outside the managed patterns is not a row at all"
out="$(run_reaper --dry-run)"
hasnt "$out" "randombox" "an unmanaged name is never touched"

echo " H. SELF-EXCLUSION: a name held by the REAPER'S OWN row is not a live witness (revert ⇒ live-process)"
# the reaper's own row (ps stub's $PPID) carries the container name; it must be excluded.
cat > "$T/bin/ps" <<'SH'
#!/bin/sh
printf '%s %s %s %s\n' "$PPID" "1" "00:05" "/bin/bash lane-container-reap.sh docker run --name self9999-pg"
printf '%s %s %s %s\n' "1" "0" "09-08:09:08" "/sbin/init"
cat "$PS_FIXTURE"
SH
chmod +x "$T/bin/ps"
: > "$T/ps.fixture"
printf 'self9999-pg\trunning\n' > "$T/docker.list"
: > "$T/new.names"
out="$(run_reaper --dry-run)"
has "$out" "WOULD-REMOVE self9999-pg" "the reaper's own row does not read as a live lane"

echo " I. FAIL-CLOSED: an unreadable ps aborts the whole pass (exit 3), never 'kept'"
cat > "$T/bin/ps" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$T/bin/ps"
out="$(run_reaper --dry-run)"; rc=$?
eq "$rc" "3" "unreadable ps exits 3"
has "$out" "CANNOT-VERIFY" "the abort is named"
hasnt "$out" "WOULD-REMOVE" "nothing is reaped on a blind pass"

echo " J. --apply actually removes the candidates (docker rm -f is recorded)"
cat > "$T/bin/ps" <<'SH'
#!/bin/sh
printf '%s %s %s %s\n' "$PPID" "1" "00:05" "/bin/bash lane-container-reap.sh"
printf '%s %s %s %s\n' "1" "0" "09-08:09:08" "/sbin/init"
cat "$PS_FIXTURE"
SH
chmod +x "$T/bin/ps"
: > "$T/ps.fixture"
printf 'cap9664-pg\trunning\n' > "$T/docker.list"
: > "$RM_LOG"
out="$(run_reaper --apply)"
has "$out" "REMOVED cap9664-pg" "apply removes the proven-gone container"
eq "$(cat "$RM_LOG")" "cap9664-pg" "docker rm -f was the exact removal"

# K. A REPO THAT IS NOT A CHECKOUT IS REFUSED, not swept (fresh-context review of #3833: the git stub's
# `STUB_IS_CHECKOUT=0` arm models exactly this shape and NOTHING set it, so the branch was dead and the
# fixture's own honesty claim was unexercised). ⛔ THE ATTRIBUTION IS THE DECLARED-VALUE VALIDATION, not
# the derivation's proof (fresh-context review of #3833, minor note — corrected): `run_reaper` exports
# `LANE_CONTAINER_REPO="$REPO"`, so `resolve_repo` takes the DECLARED arm and never enters the candidate
# loop; `STUB_IS_CHECKOUT=0` is what its `rev-parse --show-toplevel` answers there.
# The property is the one that matters either way: a directory that cannot prove it is a checkout must
# never reach a `docker rm -f`, and the refusal must name the value that is wrong rather than the
# library that is absent. The DERIVED arm's refusal shape is covered for real by
# `repo-checkout-required.test.sh` §B/§D3 and `repo-slug.test.sh` A11/A16.
echo " K. a REPO that is NOT a checkout is refused and sweeps nothing"
printf 'cap9664-pg\trunning\n' > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
out="$(STUB_IS_CHECKOUT=0 run_reaper --apply 2>&1)"; rc=$?
eq "$rc" "2" "a REPO that cannot prove it is a checkout exits 2 (rc=$rc)"
has "$out" "is not a git checkout" "the refusal names the value, not a missing library"
eq "$(cat "$RM_LOG")" "" "nothing was removed from a directory that is not a checkout"
hasnt "$out" "REMOVED" "no removal is claimed on the refusal"

# ─────────────────────────────────────────────────────────────────────────────────────────────────
# L–P: the #3372 behavioural cases. Each one fails on the PRE-fix script, and they assert BEHAVIOUR
# (what was reaped / kept / recorded), not the shape of the implementation underneath it.
# ─────────────────────────────────────────────────────────────────────────────────────────────────

echo " L. REAL date parsing: Go RFC3339Nano fractions are read without a date pin (macOS was inert here)"
# 2026-09-01 is ~13 days before the pinned NOW; 2026-09-14T10:00:00Z is ~800 s before it, i.e. INSIDE
# MIN_AGE. The values are chosen so the REAL epoch agrees with the intent — a fixture that fakes the
# epoch through a stub proves nothing about a parser.
cat > "$T/created.map" <<'EOF'
frac1001-pg	2026-09-01T10:00:00.12Z
frac1002-pg	2026-09-01T11:00:00.12345Z
frac1003-pg	2026-09-01T12:00:00.123456789Z
frac1004-pg	2026-09-21T14:12:20.123456789Z
EOF
cat > "$T/docker.list" <<'EOF'
frac1001-pg	running
frac1002-pg	running
frac1003-pg	running
frac1004-pg	running
EOF
: > "$T/ps.fixture"
out="$(DOCKER_CREATED_MAP="$T/created.map" run_reaper_nodate --dry-run)"; rc=$?
eq "$rc" "0" "a real-date pass completes (rc=$rc)"
has "$out" "WOULD-REMOVE frac1001-pg" "2-digit fraction (…:00.12Z) is parsed and reaped"
has "$out" "WOULD-REMOVE frac1002-pg" "5-digit fraction (…:00.12345Z) is parsed and reaped"
has "$out" "WOULD-REMOVE frac1003-pg" "9-digit fraction (…:00.123456789Z) is parsed and reaped"
has "$out" "KEEP frac1004-pg — too-recent" "a 9-digit fractional timestamp inside the age floor is KEPT (not 7 days old)"
hasnt "$out" "unreadable-age" "no container was misread as an unparseable age"

echo " L2. …and when the host's date(1) cannot parse at all, the python3 fallback still reaps"
# This is the stock-macOS shape: `date -u -d` is GNU-only, so the WHOLE chain before python fails.
# The failing date is hidden in its OWN dir and prepended, so the rest of the host PATH is untouched.
mkdir -p "$T/failbin"
cat > "$T/failbin/date" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$T/failbin/date"
out="$(REAPER_PATH_PREPEND="$T/failbin" DOCKER_CREATED_MAP="$T/created.map" run_reaper_nodate --dry-run)"; rc=$?
eq "$rc" "0" "the python fallback keeps the pass off the fail-closed path (rc=$rc)"
has "$out" "WOULD-REMOVE frac1002-pg" "a 5-digit fraction is parsed by the fallback (CPython <3.11 rejects it)"
has "$out" "WOULD-REMOVE frac1003-pg" "a 9-digit fraction is parsed by the fallback"
has "$out" "KEEP frac1004-pg — too-recent" "the fallback does not shift the age verdict"

echo " M. HARNESS_SCRIPT_PATH under a PIPED bash -s, and an unreadable worktree list ABSTAINS"
printf 'fdb-lane-%s\trunning\n' "$SLUG_OLD" > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
# `bash -s` is the shape the macOS TCC launcher uses: $0 is `bash` and BASH_SOURCE is empty, so the
# only way to find repo-slug.sh/lib/bounded.sh is the exported HARNESS_SCRIPT_PATH.
out="$( cd /tmp && PATH="$T/bin:$PATH" HARNESS_SCRIPT_PATH="$REAPER" \
      LANE_CONTAINER_DOCKER_BIN="$T/bin/docker" LANE_CONTAINER_PS_BIN="$T/bin/ps" \
      LANE_CONTAINER_GIT_BIN="$T/bin/git" LANE_CONTAINER_SHA1_BIN="$REAL_SHA1" \
      LANE_CONTAINER_DATE_BIN="$T/bin/date" LANE_CONTAINER_TIMEOUT_BIN="$T/bin/timeout" \
      LANE_CONTAINER_REPO="$REPO" LANE_CONTAINER_CLAIM_SNAPSHOT="$SNAP" \
      LANE_CONTAINER_MIN_AGE="$MIN_AGE" LANE_CONTAINER_NOW="$NOW" \
      LANE_CONTAINER_CI_ONLY=0 REAP_CI_CLOCK_MARGIN_S=60 \
      LANE_CONTAINER_LOG="" LANE_CONTAINER_STATE_DIR="$T/state" LANE_CONTAINER_TMPFS_ROOT="$T/shm" \
      bash -s -- --dry-run < "$REAPER" 2>&1 )"; rc=$?
eq "$rc" "0" "a piped run resolves its siblings from HARNESS_SCRIPT_PATH (rc=$rc)"
has "$out" "WOULD-REMOVE fdb-lane-$SLUG_OLD" "…and the pass actually judged the container"
# Now the TCC-EPERM shape: `git worktree list` fails. 'worktree-live' would be a silent lie.
out="$(STUB_WT_FAIL=1 run_reaper --dry-run)"; rc=$?
eq "$rc" "3" "an unreadable worktree list ABSTAINS rather than reading as 'owner gone' (rc=$rc)"
has "$out" "worktree-list-unreadable" "the abstention is named"
hasnt "$out" "WOULD-REMOVE" "nothing is reaped on an unreadable ownership record"

echo " N. ZERO containers is a CLEAN pass; an unreadable docker is still fail-closed"
out="$(DOCKER_EMPTY=1 run_reaper --apply)"; rc=$?
eq "$rc" "0" "a reachable daemon with no containers exits 0 (rc=$rc)"
has "$out" "candidates=0" "…with nothing judged"
out="$(DOCKER_PS_FAIL=1 run_reaper --apply)"; rc=$?
eq "$rc" "3" "an unreadable 'docker ps' still aborts (rc=$rc)"
has "$out" "CANNOT-VERIFY" "…and says so"

echo " O. claims snapshot: '#2466 failed' and an unreadable/untruncated file ABSTAIN; a missing one only KEEPS"
printf 'cap9664-pg\trunning\n' > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
write_snap "$NOW" failed
out="$(run_reaper --apply)"; rc=$?
eq "$rc" "3" "a FAILED claim fetch exits 3 (rc=$rc)"
has "$out" "claim-snapshot-failed" "the abstention is named"
eq "$(cat "$RM_LOG")" "" "nothing was removed on a failed claim fetch"
# ⛔ STALE-BUT-OK IS THE FAIL-OPEN THE REVIEW FOUND (#2466's own bound): a claim published since that
# read is simply not in the file, and its absence reads as freedom — so an old `ok` must ABSTAIN.
write_snap "$(( NOW - 100000 ))" ok
out="$(run_reaper --apply)"; rc=$?
eq "$rc" "3" "an `ok` header older than CLAIM_SNAPSHOT_MAX_AGE exits 3 (rc=$rc)"
has "$out" "claim-snapshot-failed" "the stale snapshot is refused, not believed"
eq "$(cat "$RM_LOG")" "" "nothing was removed on a stale snapshot"
# A read instant in the FUTURE is a clock jump, not freshness.
write_snap "$(( NOW + 100000 ))" ok
out="$(run_reaper --apply)"; rc=$?
eq "$rc" "3" "a FUTURE-dated header exits 3 (rc=$rc)"
eq "$(cat "$RM_LOG")" "" "nothing was removed on a future-dated snapshot"
# A headerless file carries no read instant at all: not evidence.
printf 'refs/claims/9665-abc123def456\tbox1:123\t%s\n' "$(( NOW + 3600 ))" > "$SNAP"
out="$(run_reaper --apply)"; rc=$?
eq "$rc" "3" "a HEADERLESS snapshot exits 3 (its freshness cannot be judged)"
eq "$(cat "$RM_LOG")" "" "nothing was removed on a headerless snapshot"
write_snap "$NOW" failed
chmod 000 "$SNAP"
out="$(run_reaper --apply 2>&1)"; rc=$?
chmod 644 "$SNAP"
eq "$rc" "3" "an UNREADABLE snapshot exits 3 (rc=$rc)"
eq "$(cat "$RM_LOG")" "" "nothing was removed on an unreadable snapshot"
write_snap "$NOW" ok
out="$(run_reaper --apply)"; rc=$?
eq "$rc" "0" "an OK snapshot with no matching ref reaps the orphan (rc=$rc)"
eq "$(cat "$RM_LOG")" "cap9664-pg" "the orphaned PR container was removed"
# A genuinely absent snapshot is not a controller host: KEEP the PR container, still reap fdb-lane-*.
rm -f "$SNAP"
printf 'cap9664-pg\trunning\nfdb-lane-%s\trunning\n' "$SLUG_OLD" > "$T/docker.list"
: > "$RM_LOG"
out="$(run_reaper --apply)"; rc=$?
eq "$rc" "0" "a missing snapshot is not an abort (rc=$rc)"
has "$out" "KEEP cap9664-pg — claim-snapshot-missing" "the PR container is KEPT when there is no snapshot"
eq "$(cat "$RM_LOG")" "fdb-lane-$SLUG_OLD" "…and fdb-lane-* still reaps"
# restore the shared snapshot for anything after this
write_snap "$NOW" ok \
    "refs/claims/9665-abc123def456	box1:123	$(( NOW + 3600 ))" \
    "refs/claims/pr-9666	box1:123	$(( NOW + 3600 ))"

echo " N2. a container that VANISHES mid-pass is a no-op, not a red pass (both windows)"
# ⛔ AN ALARM THAT FIRES ON SUCCESS IS HOW THE NEXT REAL ONE GETS IGNORED. A lane's own `reap_orphans()`
# removes its container while this pass is walking; the old shape recorded that as a fail-closed
# abstention (rc 3, "nothing reaped") over a pass that SUCCEEDED.
write_snap "$NOW" ok
printf 'gone1001-pg\trunning\nonly1002-pg\trunning\n' > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
mkdir -p "$T/cnt"; : > "$T/cnt/gone1001-pg"; : > "$T/cnt/only1002-pg"
# (a) it vanished between `docker ps` and its age read
out="$(DOCKER_GONE=gone1001-pg DOCKER_CNT_DIR="$T/cnt" run_reaper --apply)"; rc=$?
has "$out" "GONE gone1001-pg" "a container that vanished before its age read is reported GONE"
hasnt "$out" "unreadable-age" "…and is NOT counted as an unreadable age"
eq "$rc" "0" "…so the pass still exits 0 (a vanished container is not a failure) (rc=$rc)"
# (b) it vanished between the list and the REMOVAL re-check — on a ONE-container list, so a removal
# here could only be this container (an earlier draft listed a second reap-able one and the assertion
# then measured that one instead: the arm was measuring its own fixture).
: > "$T/cnt/only1002-pg"
printf 'only1002-pg\trunning\n' > "$T/docker.list"
: > "$RM_LOG"
out="$(DOCKER_GONE=only1002-pg DOCKER_GONE_AFTER=1 DOCKER_CNT_DIR="$T/cnt" run_reaper --apply 2>&1)"; rc=$?
has "$out" "GONE only1002-pg" "a container that vanished before the re-check is reported GONE"
eq "$rc" "0" "…and that is not a failure either (rc=$rc)"
eq "$(cat "$RM_LOG")" "" "nothing was removed (it was already gone)"

# …and the VALUE still comes from stdout only, at BOTH sites, when the inspect merely WARNS.
write_snap "$NOW" ok
printf 'warn1005-pg\trunning\n' > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
# ⛔ THE HOST CHAIN, NOT THE PINNED STUB: the stub `date` answers a number for ANY input, so a
# multi-line (stderr-merged) value would still "parse" and the arm would pass over the defect.
out="$(DOCKER_WARN=1 run_reaper_nodate --apply)"; rc=$?
has "$out" "REMOVED warn1005-pg" "a warning on inspect's stderr does not stop the removal"
eq "$rc" "0" "…and the pass still exits 0 (rc=$rc)"
eq "$(cat "$RM_LOG")" "warn1005-pg" "…and the container really was removed"

echo " N3. an UNPARSEABLE age ABSTAINS (loud), beside a parseable sibling that still reaps"
# ⛔ THE HOST'S OWN CHAIN, NOT THE PINNED STUB: the stub `date` answers a number for ANY input, so it
# cannot express "no parser can read this" — the leg would then be measuring the stub.
# ⛔ `keep` here made the pass exit 0 with ok=1 while NO container could be judged — the pre-#3372 macOS
# shape, still reachable when no parser works. Safe either way; abstaining is what makes it VISIBLE.
cat > "$T/created.map" <<'EOF'
bad1003-pg	not-a-timestamp
good1004-pg	2026-09-01T10:00:00Z
EOF
printf 'bad1003-pg\trunning\ngood1004-pg\trunning\n' > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
out="$(DOCKER_CREATED_MAP="$T/created.map" run_reaper_nodate --apply 2>&1)"; rc=$?
has "$out" "unreadable-age (abstained: never reap on uncertainty)" "the unreadable-age container ABSTAINS"
has "$out" "REMOVED good1004-pg" "…and the parseable sibling is still reaped"
eq "$rc" "3" "…and the pass reports rc 3 so the unit cannot read green (rc=$rc)"

echo " P. durable per-container audit log, atomic status record, and the overlap lock"
PSTATE="$T/pstate"
rm -rf "$PSTATE"; mkdir -p "$PSTATE"
PLOG="$PSTATE/lane-container-reap.log"; PSTATUS="$PSTATE/lane-container-reap.status"
PLOCK="$PSTATE/lane-container-reap.lock"
printf 'cap9664-pg\trunning\n' > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
out="$(REAPER_LOG="$PLOG" REAPER_STATUS="$PSTATUS" REAPER_LOCK="$PLOCK" run_reaper --apply)"; rc=$?
eq "$rc" "0" "an armed pass with a log + record exits 0 (rc=$rc)"
has "$(cat "$PLOG" 2>/dev/null)" "REMOVED cap9664-pg" "the per-container verdict is in the DURABLE log, not only stdout"
has "$(cat "$PSTATUS" 2>/dev/null)" "rc=0" "the status record carries the verdict"
has "$(cat "$PSTATUS" 2>/dev/null)" "ok=1" "…and the ok flag"
has "$(cat "$PSTATUS" 2>/dev/null)" "removed=1" "…and the removal count"
has "$(cat "$PSTATUS" 2>/dev/null)" "detail=ok" "…and a detail"
[ -e "$PLOCK" ] && bad "the lock is released after the pass" || ok "the lock is released after the pass"
# A second pass while a LIVE holder owns the lock must defer, and must NOT touch the record.
cp "$PSTATUS" "$PSTATE/status.before"
printf 'pid=%s\nepoch=%s\n' "$$" "$NOW" > "$PLOCK"
printf 'cap9664-pg\trunning\n' > "$T/docker.list"
: > "$RM_LOG"
out="$(REAPER_LOG="$PLOG" REAPER_STATUS="$PSTATUS" REAPER_LOCK="$PLOCK" run_reaper --apply)"; rc=$?
eq "$rc" "6" "a live holder defers the pass (rc=$rc)"
has "$out" "deferred lock-held" "the deferral is named"
eq "$(cat "$RM_LOG")" "" "a deferred pass removes nothing"
if cmp -s "$PSTATE/status.before" "$PSTATUS"; then ok "a deferred pass does not overwrite the holder's record"; else bad "a deferred pass overwrote the holder's record"; fi
# A lock whose holder is DEAD and whose age is past the limit is reclaimed, not deferred forever.
rm -f "$PLOCK"
printf 'pid=999999\nepoch=%s\n' "$(( NOW - 4000 ))" > "$PLOCK"
: > "$RM_LOG"
out="$(REAPER_LOG="$PLOG" REAPER_STATUS="$PSTATUS" REAPER_LOCK="$PLOCK" run_reaper --apply)"; rc=$?
eq "$rc" "0" "a dead holder's stale lock is reclaimed (rc=$rc)"
eq "$(cat "$RM_LOG")" "cap9664-pg" "…and the pass then does its work"
# ⛔ A LIVE HOLDER'S LOCK IS NEVER TAKEN, HOWEVER OLD ITS EPOCH LOOKS. This is the invariant the atomic
# reclaim exists to protect: `_stale` requires a dead pid AND age, and the file must SURVIVE with its
# original owner. (The interleaving the atomic `mv` + re-judge closes is not hermetically reproducible
# — two passes must race inside a few instructions — so the arm pins the RULE and the mechanism is
# reviewed rather than faked.)
: > "$RM_LOG"
printf 'pid=%s\nepoch=%s\n' "$$" "$(( NOW - 9000 ))" > "$PLOCK"
out="$(REAPER_LOG="$PLOG" REAPER_STATUS="$PSTATUS" REAPER_LOCK="$PLOCK" run_reaper --apply)"; rc=$?
eq "$rc" "6" "a STALE-epoch lock whose holder is ALIVE defers (rc=$rc)"
eq "$(cat "$RM_LOG")" "" "…and removes nothing"
has "$(cat "$PLOCK" 2>/dev/null)" "pid=$$" "…and the live holder's lock file is left intact"
rm -f "$PLOCK"

echo " P2. a FULL DISK must not stop the pass — state dir/lock/scratch fall back to a tmpfs candidate (#4361)"
# ⛔ MEASURED 2026-12-19 on pi-cell-4 at 0 bytes free on `/`: the reaper refused to start because it
# could not create its lock under $HOME/.pi/agent/state, and its mktemp scratch files on /tmp failed too.
# The state dir (lock/log/record/scratch) now falls back to a writable tmpfs candidate and DISCLOSES it;
# mutual exclusion is preserved through the canonical tmpfs lock and the configured-dir lock.
LFB="$T/lcrfb"; rm -rf "$LFB"; mkdir -p "$LFB"
: > "$LFB/notadir"     # a regular FILE, so mkdir -p $LFB/notadir/state fails (ENOTDIR)
run_reaper_fb() { # run_reaper_fb <state-dir> <fallbacks> <args...>
    local sd="$1" fb="$2"; shift 2
    (
        PATH="$T/bin:$PATH"
        unset LANE_CONTAINER_CI_ONLY REAP_CI_CLOCK_MARGIN_S LANE_CONTAINER_LOG LANE_CONTAINER_STATUS LANE_CONTAINER_LOCK_FILE
        export LANE_CONTAINER_TMPFS_ROOT="$LFB/shm"
        export LANE_CONTAINER_DOCKER_BIN="$T/bin/docker"
        export LANE_CONTAINER_PS_BIN="$T/bin/ps"
        export LANE_CONTAINER_GIT_BIN="$T/bin/git"
        export LANE_CONTAINER_SHA1_BIN="$REAL_SHA1"
        export LANE_CONTAINER_DATE_BIN="$T/bin/date"
        export LANE_CONTAINER_TIMEOUT_BIN="$T/bin/timeout"
        export LANE_CONTAINER_REPO="$REPO"
        export LANE_CONTAINER_CLAIM_SNAPSHOT="$SNAP"
        export LANE_CONTAINER_MIN_AGE="$MIN_AGE"
        export LANE_CONTAINER_NOW="$NOW"
        export LANE_CONTAINER_STATE_DIR="$sd"
        export LANE_CONTAINER_STATE_DIR_FALLBACKS="$fb"
        bash "$REAPER" "$@"
    )
}
write_snap "$NOW" ok
printf 'cap9664-pg\trunning\n' > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
FB1="$LFB/fb1"
out="$(run_reaper_fb "$LFB/notadir/state" "$FB1" --apply 2>&1)"; rc=$?
eq "$rc" "0" "P2a an unwritable state dir still RUNS the pass instead of refusing (rc=$rc)"
eq "$(cat "$RM_LOG")" "cap9664-pg" "P2a … and the container is really reaped"
has "$out" "state dir" "P2a … and the fallback is DISCLOSED on the pass output"
has "$out" "is unusable" "P2a … naming why"
has "$(cat "$FB1/lane-container-reap.status" 2>/dev/null)" "state_dir=$FB1" "P2a the record names the dir the pass actually used"
has "$(cat "$FB1/lane-container-reap.status" 2>/dev/null)" "state_dir_primary=$LFB/notadir/state" "P2a … and the configured dir it could not use"
has "$(cat "$FB1/lane-container-reap.status" 2>/dev/null)" "rc=0" "P2a … and is a normal pass record"
has "$(cat "$FB1/lane-container-reap.log" 2>/dev/null)" "REMOVED cap9664-pg" "P2a … with the durable log written to the fallback"
# ⛔ A SYMLINKED fallback candidate is REFUSED, not adopted: `-O` follows a symlink, so on a 1777
# /dev/shm a planted link to any dir this uid owns would become the pass's state/lock/log dir.
mkdir -p "$LFB/sym_target" "$LFB/fb_sym"
ln -s "$LFB/sym_target" "$LFB/sym_cand"
: > "$RM_LOG"
out="$(run_reaper_fb "$LFB/notadir/state" "$LFB/sym_cand:$LFB/fb_sym" --apply 2>&1)"; rc=$?
eq "$rc" "0" "P2a2 a symlinked fallback candidate is skipped and the next writable candidate is used (rc=$rc)"
has "$(cat "$LFB/fb_sym/lane-container-reap.status" 2>/dev/null)" "state_dir=$LFB/fb_sym" "P2a2 … and the record lands in the real fallback"
[ -e "$LFB/sym_target/lane-container-reap.status" ] && bad "P2a2 the symlink target was adopted as the state dir" || ok "P2a2 … and NOT in the symlink target"
# A writable configured dir is used unchanged — no fallback disclosure and no new record fields.
mkdir -p "$LFB/okstate"
: > "$RM_LOG"
out="$(run_reaper_fb "$LFB/okstate" "$LFB/unused" --apply 2>&1)"; rc=$?
eq "$rc" "0" "P2b a writable configured state dir still works (rc=$rc)"
hasnt "$out" "is unusable" "P2b … with no fallback disclosure"
hasnt "$(cat "$LFB/okstate/lane-container-reap.status" 2>/dev/null)" "state_dir_primary=" "P2b … and the normal record has no fallback field"
# A live holder of the CANONICAL lock defers any fallback pass (one name, one lock).
SHML="$LFB/shm/pi-lane-container-reap"
mkdir -p "$SHML"
printf 'pid=%s\nepoch=%s\n' "$$" "$NOW" > "$SHML/lane-container-reap.lock"
printf 'cap9664-pg\trunning\n' > "$T/docker.list"
: > "$RM_LOG"
out="$(run_reaper_fb "$LFB/notadir/state" "$LFB/fb2" --apply 2>&1)"; rc=$?
eq "$rc" "6" "P2c a live holder of the canonical lock defers the fallback pass (rc=$rc)"
has "$out" "deferred lock-held" "P2c … the deferral is named"
eq "$(cat "$RM_LOG")" "" "P2c … and a deferred pass removes nothing"
# The mirror ordering: a HEALTHY pass must defer to a live fallback holder on the same canonical lock.
out="$(run_reaper_fb "$LFB/okstate" "$LFB/unused" --apply 2>&1)"; rc=$?
eq "$rc" "6" "P2d a live canonical holder also defers a HEALTHY pass (rc=$rc) — both orderings covered"
eq "$(cat "$RM_LOG")" "" "P2d … and nothing is removed beside the live pass"
rm -f "$SHML/lane-container-reap.lock"
# A live holder of the CONFIGURED dir's lock defers a fallback pass (that pass started before `/` filled).
mkdir -p "$LFB/liveP"
printf 'pid=%s\nepoch=%s\n' "$$" "$NOW" > "$LFB/liveP/lane-container-reap.lock"
chmod 500 "$LFB/liveP"
: > "$RM_LOG"
out="$(run_reaper_fb "$LFB/liveP" "$LFB/fb3" --apply 2>&1)"; rc=$?
chmod 700 "$LFB/liveP"
eq "$rc" "6" "P2e a live holder of the configured dir lock defers the fallback pass (rc=$rc)"
has "$out" "deferred lock-held" "P2e … naming the deferral"
eq "$(cat "$RM_LOG")" "" "P2e … and no container is removed"
rm -f "$LFB/liveP/lane-container-reap.lock"
# Nothing writable anywhere is STILL a refusal, said out loud, naming every candidate.
out="$(run_reaper_fb "$LFB/notadir/state" "$LFB/notadir/fb" --apply 2>&1)"; rc=$?
eq "$rc" "3" "P2f no writable state dir anywhere is still a REFUSAL (3)"
has "$out" "no fallback was writable" "P2f … naming every candidate it tried"
eq "$(cat "$RM_LOG")" "" "P2f … and runs no pass behind the refusal"
# Restore the shared fixtures for the arms that follow.
write_snap "$NOW" ok \
    "refs/claims/9665-abc123def456	box1:123	$(( NOW + 3600 ))" \
    "refs/claims/pr-9666	box1:123	$(( NOW + 3600 ))"

# std_ps — restore the standard `ps` stub. Several arms replace it wholesale (a self-row witness, a
# header-only read), and an arm that forgot to restore it would silently measure the PREVIOUS arm.
std_ps() {
    cat > "$T/bin/ps" <<'SH'
#!/bin/sh
printf '%s %s %s %s\n' "$PPID" "1" "00:05" "/bin/bash lane-container-reap.sh"
printf '%s %s %s %s\n' "1" "0" "09-08:09:08" "/sbin/init"
cat "$PS_FIXTURE"
SH
    chmod +x "$T/bin/ps"
}

echo " Q. CI containers: provisioner names/labels classify as 'ci', proved against Runner.Worker liveness"
# ⛔ THE DEFECT (agent-infra#4435). `falkordb-6673-*` reached `population()` as `falkordb-[0-9]*` and the
# provisioner's ISSUE number (tortoise#6673) was read as a PR claim key — so on a standalone runner, which
# has no claims snapshot, every one of them was `keep claim-snapshot-missing` for ever (measured: 4 leaked
# 8-9 days on `pi-runner`). The proof is now the CI runner's own: a container created BEFORE every live
# `Runner.Worker` started cannot be in use.
# ⛔ REAL RFC timestamps, computed by the HOST's date against the pinned clock: these arms test ARITHMETIC
# (only the pinned fixture `date` would be exercised by a synthetic token, and that stub answers OLD for
# anything it does not recognise).
rfc_at() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null; }
RFC_WORKER10="$(rfc_at "$(( NOW - 36000 ))")"      # a Runner.Worker that started 10 h ago
RFC_YOUNG="$(rfc_at "$(( NOW - 20000 ))")"        # older than MIN_AGE, NEWER than that worker's start
if [ -z "$RFC_WORKER10" ] || [ -z "$RFC_YOUNG" ]; then
    bad "Q  the host's date cannot render an RFC timestamp — the causality arms cannot run"
else
    CI_PW="falkordb-6673-pw-2007164-25543-1-999-4321"
    CI_LEGACY="falkordb-6673-legacy-2007164-25543"
    CI_TORTOISE="tortoise-ci-pg-2007164"
    CI_LABEL="cilabel7777-pg"
    cat > "$T/ps.worker10" <<EOF
70001 1 10:00:00 /opt/gh-runner/bin/Runner.Worker spawnclient 123 456
EOF
    cat > "$T/ps.dotnet" <<EOF
70002 1 10:00:00 /usr/bin/dotnet /opt/gh-runner/bin/Runner.Worker.dll
EOF
    cat > "$T/ps.listener" <<EOF
70003 1 10:00:00 /usr/bin/dotnet /opt/gh-runner/bin/Runner.Listener.dll
EOF

    echo "== Q1: every provisioner family is 'ci' (label OR name), a real PR container stays 'pr', shared DBs protected =="
    printf '%s\texited\n%s\texited\n%s\texited\n%s\texited\tci\nfalkordb-1234-mydb\texited\nfalkordb\trunning\n' \
        "$CI_PW" "$CI_LEGACY" "$CI_TORTOISE" "$CI_LABEL" > "$T/docker.list"
    : > "$T/new.names"
    std_ps
    cp "$T/ps.worker10" "$T/ps.fixture"
    out="$(run_reaper --dry-run)"; rc=$?
    eq "$rc" "0" "Q1 a pass over the ci population completes (rc=$rc)"
    for _n in "$CI_PW" "$CI_LEGACY" "$CI_TORTOISE" "$CI_LABEL"; do
        has "$out" "WOULD-REMOVE $_n" "Q1 $_n is reaped once no live worker can own it"
    done
    hasnt "$out" "claim-snapshot-missing" "Q1 no ci container is judged against the claim snapshot (the #6673 misparse)"
    has "$out" "WOULD-REMOVE falkordb-1234-mydb" "Q1 an UNLABELLED falkordb-<PR>-* container is still a 'pr' name, and reaps with no claim"
    has "$out" "KEEP falkordb — protected-shared" "Q1 the shared instance is still never a candidate"

    echo "== Q2: a Runner.Worker that started AFTER the container KEEPS it (dotnet Runner.Worker.dll arm too) =="
    printf '%s\t%s\n' "$CI_PW" "$RFC_YOUNG" > "$T/created.map"
    printf '%s\texited\n' "$CI_PW" > "$T/docker.list"
    std_ps
    cp "$T/ps.dotnet" "$T/ps.fixture"
    out="$(DOCKER_CREATED_MAP="$T/created.map" run_reaper_nodate --dry-run)"; rc=$?
    eq "$rc" "0" "Q2 the pass completes (rc=$rc)"
    has "$out" "KEEP $CI_PW — ci-worker-live" "Q2 a dotnet Runner.Worker.dll row is recognised, and a worker younger than the container refuses"
    # …and the SAME row shape is NOT a worker: a Listener is not running jobs, so the container is reaped.
    cp "$T/ps.listener" "$T/ps.fixture"
    out="$(DOCKER_CREATED_MAP="$T/created.map" run_reaper_nodate --dry-run)"
    has "$out" "WOULD-REMOVE $CI_PW" "Q2 a Runner.Listener.dll row is NOT a worker witness (it runs no job)"

    echo "== Q3: the census reads the RAW table — the reaper's own Runner.Worker ancestor still counts =="
    # ⛔ THIS IS THE UNFILTERED-READ ARM: inside a CI job the reaper's own ancestor IS a Runner.Worker, and
    # `self_pids` excludes it. A census over the CLEANED table would answer "none" and certify every
    # container on the host as ownerless. The stub places the worker row on $PPID — the reaper's parent.
    cat > "$T/bin/ps" <<'SH'
#!/bin/sh
printf '%s %s %s %s\n' "$PPID" "1" "10:00:00" "/opt/gh-runner/bin/Runner.Worker spawnclient"
printf '%s %s %s %s\n' "1" "0" "09-08:09:08" "/sbin/init"
SH
    chmod +x "$T/bin/ps"
    : > "$T/ps.fixture"
    out="$(DOCKER_CREATED_MAP="$T/created.map" run_reaper_nodate --dry-run)"
    has "$out" "KEEP $CI_PW — ci-worker-live" "Q3 the self-excluded ancestor is still a census witness (raw, not cleaned)"

    echo "== Q4: the age floor and the exact-name witness still gate the ci population =="
    std_ps
    cp "$T/ps.worker10" "$T/ps.fixture"
    printf '%s\texited\n%s\texited\n' "$CI_PW" "$CI_LEGACY" > "$T/docker.list"
    printf '%s\n' "$CI_PW" > "$T/new.names"
    printf '90001 1 00:05 /bin/bash -c docker run --name %s redis-server\n' "$CI_LEGACY" >> "$T/ps.fixture"
    out="$(run_reaper --dry-run)"
    has "$out" "KEEP $CI_PW — too-recent" "Q4 a ci container inside the age floor is never a candidate"
    has "$out" "KEEP $CI_LEGACY — live-process" "Q4 an exact-name process witness refuses a ci container too"
    hasnt "$out" "WOULD-REMOVE $CI_LEGACY" "Q4 …and it is not reaped"
    : > "$T/new.names"
fi

echo " R. --ci-only: a standalone runner host — no repo, no claims, only the ci population judged"
CI_OLD="falkordb-6673-pw-424242-1-1-1-1"
GL="$T/gitcalls.log"
: > "$GL"
printf '%s\texited\ncap9664-pg\trunning\nfdb-lane-%s\trunning\n' "$CI_OLD" "$SLUG_OLD" > "$T/docker.list"
: > "$T/ps.fixture"
: > "$RM_LOG"
RIS2="$T/cistate"; rm -rf "$RIS2"; mkdir -p "$RIS2"
out="$(GIT_CALL_LOG="$GL" REAPER_LOG="$RIS2/log" REAPER_STATUS="$RIS2/lane-container-reap.status" \
      REAPER_LOCK="$RIS2/lock" run_reaper_ci --ci-only --dry-run)"; rc=$?
if [ -z "$RFC_WORKER10" ]; then
    bad "R  the host's date cannot render an RFC timestamp — the ci-only arms cannot run"
else
    eq "$rc" "0" "R --ci-only runs with NO repo and no checkout (rc=$rc)"
    has "$out" "WOULD-REMOVE $CI_OLD" "R the ci container is judged and reaped"
    has "$out" "KEEP cap9664-pg — ci-only-mode" "R a non-ci container is KEPT by mode, not abstained on"
    has "$out" "KEEP fdb-lane-$SLUG_OLD — ci-only-mode" "R …and so is a worktree container"
    eq "$(cat "$GL" 2>/dev/null)" "" "R git is NEVER consulted under --ci-only (no worktree list, no resolver proof)"
    has "$(cat "$RIS2/lane-container-reap.status" 2>/dev/null)" "scope=ci-only" "R the pass record says which scope it ran"
    has "$(cat "$RIS2/lane-container-reap.status" 2>/dev/null)" "repo=" "R …and carries an (empty) repo line rather than omitting it"
    # armed: the same pass removes ONLY the ci container
    out="$(GIT_CALL_LOG="$GL" REAPER_LOG="$RIS2/log" REAPER_STATUS="$RIS2/lane-container-reap.status" \
          REAPER_LOCK="$RIS2/lock" run_reaper_ci --ci-only --apply)"; rc=$?
    eq "$rc" "0" "R an ARMED --ci-only pass exits 0"
    eq "$(cat "$RM_LOG")" "$CI_OLD" "R …and removes exactly the ci container"
fi
out="$(run_reaper_ci --ci-only --repo "$REPO" --dry-run 2>&1)"; rc=$?
eq "$rc" "2" "R --ci-only --repo is REFUSED (rc=$rc)"
has "$out" "mutually exclusive" "R …and says why"
out="$(REAPER_CI_ONLY=2 run_reaper_ci --dry-run 2>&1)"; rc=$?
eq "$rc" "2" "R LANE_CONTAINER_CI_ONLY=2 is REFUSED (rc=$rc)"
# and the #1974 refusal is untouched: a bare invocation still needs a proved checkout.
printf 'cap9664-pg\trunning\n' > "$T/docker.list"
out="$(STUB_IS_CHECKOUT=0 run_reaper --apply 2>&1)"; rc=$?
eq "$rc" "2" "R a BARE invocation without a checkout still refuses (the #1974 gate is not weakened)"

echo " S. --ci-only fail-closed arms: an unreadable process AGE, a header-only ps, and an unreadable TOCTOU inspect"
SST="$T/sstate"; rm -rf "$SST"; mkdir -p "$SST"
printf '%s\texited\n' "$CI_OLD" > "$T/docker.list"
: > "$T/new.names"
: > "$RM_LOG"
: > "$T/ps.fixture"
if [ -z "$RFC_WORKER10" ]; then
    bad "S  the host's date cannot render an RFC timestamp — the fail-closed arms cannot run"
else
    std_ps
    # ── the process AGE is unreadable: a matched Runner.Worker whose etime is no POSIX shape ───────────
    cat > "$T/ps.badetime" <<'EOF'
70004 1 1:2 /opt/gh-runner/bin/Runner.Worker spawnclient
EOF
    cp "$T/ps.badetime" "$T/ps.fixture"
    out="$(REAPER_LOG="$SST/log" REAPER_STATUS="$SST/status" REAPER_LOCK="$SST/lock" \
          run_reaper_ci --ci-only --apply 2>&1)"; rc=$?
    eq "$rc" "3" "S an unparseable Runner.Worker etime ABSTAINS (rc=$rc) rather than certifying the host"
    has "$out" "ci-worker-unreadable" "S …and the abstention is named"
    eq "$(cat "$RM_LOG")" "" "S …and nothing was removed"
    # ── a header-only ps is a FAILED READ, not "no processes" ─────────────────────────────────────────
    cat > "$T/bin/ps" <<'SH'
#!/bin/sh
printf '  PID  PPID ELAPSED COMMAND\n'
SH
    chmod +x "$T/bin/ps"
    out="$(REAPER_LOG="$SST/log" REAPER_STATUS="$SST/status" REAPER_LOCK="$SST/lock" \
          run_reaper_ci --ci-only --apply 2>&1)"; rc=$?
    eq "$rc" "3" "S a header-only ps aborts the pass (rc=$rc)"
    has "$out" "CANNOT-VERIFY" "S …and says so"
    eq "$(cat "$RM_LOG")" "" "S …and nothing was removed on a blind pass"
    # ── an inspect that FAILS at the moment of removal (not "no such") ABSTAINS ──────────────────────
    std_ps
    cp "$T/ps.worker10" "$T/ps.fixture"
    mkdir -p "$T/scnt"; : > "$T/scnt/$CI_OLD"
    out="$(DOCKER_INSPECT_FAIL_AFTER=1 DOCKER_CNT_DIR="$T/scnt" \
          REAPER_LOG="$SST/log" REAPER_STATUS="$SST/status" REAPER_LOCK="$SST/lock" \
          run_reaper_ci --ci-only --apply 2>&1)"; rc=$?
    eq "$rc" "3" "S an unreadable inspect at REMOVAL abstains (rc=$rc) — never a delete on a read that failed"
    has "$out" "unreadable inspect at removal" "S …and the abstention names the window"
    eq "$(cat "$RM_LOG")" "" "S …and nothing was removed"

    std_ps
    echo "== S2: the clock margin is a BOUND, and an octal-looking value is decimal =="
    # margin=08: `$(( 08 ))` is an ERROR in bash (invalid octal) and an errored test is FALSE — fail OPEN.
    # The boundary is STRICT: created == oldest_start - margin is still "live"; one second earlier reaps.
    rfc_at "$(( NOW - 36008 ))" > "$T/rfc.keep"
    rfc_at "$(( NOW - 36009 ))" > "$T/rfc.reap"
    if [ -s "$T/rfc.keep" ] && [ -s "$T/rfc.reap" ]; then
        printf '%s\t%s\n' "falkordb-6673-pw-bound1" "$(cat "$T/rfc.keep")" > "$T/created.map"
        printf '%s\t%s\n' "falkordb-6673-pw-bound2" "$(cat "$T/rfc.reap")" >> "$T/created.map"
        printf 'falkordb-6673-pw-bound1\texited\nfalkordb-6673-pw-bound2\texited\n' > "$T/docker.list"
        out="$(REAPER_CLOCK_MARGIN=08 DOCKER_CREATED_MAP="$T/created.map" \
              run_reaper_ci_nodate --ci-only --dry-run 2>&1)"; rc=$?
        eq "$rc" "0" "S2 margin=08 is read as DECIMAL eight seconds (rc=$rc, not an octal arithmetic error)"
        has "$out" "KEEP falkordb-6673-pw-bound1 — ci-worker-live" "S2 created exactly AT the margin is still a live worker's"
        has "$out" "WOULD-REMOVE falkordb-6673-pw-bound2" "S2 one second earlier than the margin is proved ownerless"
        # …and a non-numeric margin is a USAGE refusal, not arithmetic on garbage.
        out="$(REAPER_CLOCK_MARGIN=nope run_reaper_ci --ci-only --dry-run 2>&1)"; rc=$?
        eq "$rc" "2" "S2 a non-numeric REAP_CI_CLOCK_MARGIN_S is refused (rc=$rc)"
    else
        bad "S2 the host's date cannot render the boundary timestamps"
    fi
fi
# restore the shared stubs for anything after this
std_ps
: > "$T/ps.fixture"
: > "$T/new.names"

echo "== --help: quoted heredoc preserves literal backticks with zero stderr (#4812) =="
mkdir -p "$T/canary_bin"
for _cn in ci Runner.Worker; do
    cat > "$T/canary_bin/$_cn" <<'CANARY'
#!/usr/bin/env bash
printf 'hit\n' >> "${CANARY_HIT:?}"
echo "canary executed" >&2
exit 99
CANARY
    chmod +x "$T/canary_bin/$_cn"
done
rm -f "$T/canary.hit"
rc=0
CANARY_HIT="$T/canary.hit" PATH="$T/canary_bin:$PATH" "${BASH:-bash}" "$REAPER" --help >"$T/help.out" 2>"$T/help.err" || rc=$?
eq "$rc" "0" "--help exits 0 under poisoned PATH"
if [ ! -s "$T/help.err" ]; then ok "--help emits zero stderr"; else bad "--help emitted stderr: $(cat "$T/help.err")"; fi
if [ ! -e "$T/canary.hit" ]; then ok "--help never executed PATH canaries (ci / Runner.Worker)"; else bad "--help executed a PATH canary"; fi
_help_txt="$(cat "$T/help.out")"
has "$_help_txt" "lane-container-reap.sh" "--help interpolates SCRIPT_NAME"
has "$_help_txt" "#2868" "--help interpolates ISSUE_REF"
if grep -Fq '`ci`' "$T/help.out" && grep -Fq '`Runner.Worker`' "$T/help.out"; then
    ok "--help preserves literal \`ci\` and \`Runner.Worker\`"
else
    bad "--help lost literal backtick tokens"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
exit 0
