#!/usr/bin/env bash
# cell-remote-dispatch.test.sh — Hermetic test suite for #4066 cloud-cell-first remote dispatch,
# 3-rule PR-scoped manifest-diff state sync, batched remote-cell liveness/reap, fail-closed local
# fallback, issue batch sentinel contract, orch-loop wiring, and deploy manifest coverage.
#
# Hermetic: zero network calls, zero live cmux calls, zero writes outside $TMP.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CAP="$HERE/capacity.sh"
WT="$HERE/worker-terminal.sh"
CRD="$HERE/cell-remote-dispatch.sh"
LOOP="$HERE/orch-loop.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/crd-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Disk-admission neutralisation for the provision seam this suite drives (hook in
# cell-remote-dispatch.sh): all four terms exported, so no arm is decided by THIS HOST's free space.
export DISK_MIN_FREE_MB=1 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0

PASS=0; FAIL=0
ck() {
  local label="$1" rc="$2"
  if [ "$rc" -eq 0 ]; then
    printf '  ✅ %s\n' "$label"
    PASS=$((PASS + 1))
  else
    printf '  ❌ %s\n' "$label"
    FAIL=$((FAIL + 1))
  fi
}

qF() { grep -qF -- "$1" <<<"$2"; }
qE() { grep -qE -- "$1" <<<"$2"; }

# Ensure every test cell stub has isolated fake home/repo/orchestrator dirs under $TMP/cells/<vm>.
setup_fake_cell() {
  local vm="$1" repo_name="${2:-tortoise}"
  local croot="$TMP/cells/$vm"
  mkdir -p "$croot/$repo_name" "$croot/orchestrator/state" "$croot/orchestrator/logs" "$croot/tmux-sessions"
  # Minimal stub worker-terminal.sh on the fake cell that records the exact spawn and marks session alive.
  cat > "$croot/orchestrator/worker-terminal.sh" <<'EOF_CWT'
wt_spawn() {
  local name="$1" cwd="$2"; shift 2; local cmd="$*"
  local sdir="${WT_DIR:-$O/state}"
  mkdir -p "$sdir" "$HOME/tmux-sessions"
  printf '%s\n' "$cwd" > "$HOME/tmux-sessions/$name.cwd"
  printf '%s\n' "$cmd" > "$HOME/tmux-sessions/$name.cmd"
  : > "$HOME/tmux-sessions/$name.alive"
  if [ -f "$HOME/fail-spawn" ]; then
    rm -f "$HOME/tmux-sessions/$name.alive"
    return 1
  fi
  return 0
}
EOF_CWT
}

# Fake `cmux vm exec` driver: maps `<vm_id> -- bash -lc <cmd>` to an isolated subshell whose
# HOME=$TMP/cells/<vm_id>, with a fake `tmux` binary on PATH reading `$HOME/tmux-sessions/*.alive`,
# and logs every exec invocation to `$EXEC_LOG`.
FAKE_BIN="$TMP/fakebin"
mkdir -p "$FAKE_BIN"
cat > "$FAKE_BIN/tmux" <<'EOF_TMUX'
#!/usr/bin/env bash
case "${1:-}" in
  list-sessions)
    if [ -f "$HOME/tmux-error" ]; then
      echo "error connecting to /tmp/tmux-1000/default (Permission denied)" >&2
      exit 1
    fi
    shopt -s nullglob 2>/dev/null || true
    files=("$HOME/tmux-sessions/"*.alive)
    if [ "${#files[@]}" -eq 0 ] || [ ! -e "${files[0]}" ]; then
      echo "no server running on /tmp/tmux-1000/default" >&2
      exit 1
    fi
    for f in "${files[@]}"; do
      b="$(basename "$f" .alive)"
      printf '%s\n' "$b"
    done
    exit 0 ;;
  list-panes)
    exit 0 ;;
  kill-session)
    # args: kill-session -t =<name>
    shift
    target=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "-t" ]; then target="${2#=}"; shift 2; continue; fi
      shift
    done
    if [ -f "$HOME/tmux-unkillable" ]; then
      exit 0
    fi
    rm -f "$HOME/tmux-sessions/$target.alive"
    exit 0 ;;
  has-session)
    shift
    target=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "-t" ]; then target="${2#=}"; shift 2; continue; fi
      shift
    done
    if [ -f "$HOME/tmux-error" ]; then
      echo "error connecting to /tmp/tmux-1000/default (Permission denied)" >&2
      exit 1
    fi
    if [ -f "$HOME/tmux-sessions/$target.alive" ]; then
      exit 0
    fi
    echo "can't find session: $target" >&2
    exit 1 ;;
esac
exit 0
EOF_TMUX
chmod +x "$FAKE_BIN/tmux"

FAKE_EXEC="$TMP/fake-cmux-exec.sh"
cat > "$FAKE_EXEC" <<'EOF_FEXEC'
#!/usr/bin/env bash
vm="$1"; shift
[ "${1:-}" = "--" ] && shift
[ -n "${EXEC_LOG:-}" ] && printf '%s\n' "$vm" >> "$EXEC_LOG"
croot="$CELLS_ROOT/$vm"
if [ -f "$croot/unreachable" ]; then
  exit 255
fi
if [ -f "$croot/drop-mid-exec" ]; then
  # Simulate remote dispatch-merge.sh printing CRD_DM_RAN=1 then losing connection (no CRD_DM_EXIT).
  printf 'CRD_DM_RAN=1\n'
  exit 255
fi
if [ -f "$croot/timeout-mid-exec" ]; then
  printf 'CRD_DM_RAN=1\n'
  exit 124
fi
# Rewrite hardcoded CELL_ROOT='/home/cmux' inside remote script to our isolated $croot so tests stay 100% hermetic.
HOME="$croot" PATH="$FAKE_BIN:$PATH" "$@"
EOF_FEXEC
chmod +x "$FAKE_EXEC"

# Source the real production libraries
# shellcheck source=/dev/null
. "$CAP"
# shellcheck source=/dev/null
. "$WT"
# shellcheck source=/dev/null
. "$CRD"

export CELLS_ROOT="$TMP/cells"
export FAKE_BIN
export CRD_CMUX_EXEC="$FAKE_EXEC"

echo "==> cell-remote-dispatch.test.sh ($HERE)"

# ── §1 R2: wt_spawn remote-hook contract + fail-closed local fallback + orch-loop:8662 fix ────
echo
echo "── §1 R2: wt_spawn fail-closed remote hook & orch-loop:8662 refuse verdict ──"

O1="$TMP/mac1"; mkdir -p "$O1/state" "$O1/logs"
setup_fake_cell "vm-cell-1" "tortoise"
# Use cell root equal to our fake cell directory so remote script paths resolve hermetically.
(
  export O="$O1" O_WORK="$O1" WT_DIR="$O1/state" LOG="$O1/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-1"
  export CRD_CELL_O="$TMP/cells/vm-cell-1/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-1 10.238.144.3 vm-cell-1"
  export CAP_ELIGIBLE_CELLS="10.238.144.3 42 6500 cmux"
  export WT_REMOTE_DISPATCH_FN="crd_wt_spawn"
  local_fb_deny() {
    return 1
  }
  export WT_LOCAL_FALLBACK_OK_FN="local_fb_deny"
  printf '%s\n%s\n%s\n%s\n' "/Users/daniel/GitHub/tortoise" "premise-labs/tortoise" "42" "feat/safe-branch" > "$O1/state/argv-42"

  wt_spawn "fix-42" "/Users/daniel/GitHub/tortoise" "bash '$O1/fix-one.sh' --argv '$O1/state/argv-42'"
  rc=$?
  exit "$rc"
)
ck "(R2.1) wt_spawn routes to eligible cloud cell when Mac fallback is denied (kind=remote-cell + created=<epoch>)" \
   "$([ "$?" -eq 0 ] \
      && grep -qx 'kind=remote-cell' "$O1/state/worker-fix-42" \
      && grep -qx 'vm=vm-cell-1' "$O1/state/worker-fix-42" \
      && grep -qE '^created=[0-9]+$' "$O1/state/worker-fix-42" \
      && [ -f "$TMP/cells/vm-cell-1/tmux-sessions/fix-42.alive" ] && echo 0 || echo 1)"

# Remote fails (rc=2) + overloaded Mac (WT_LOCAL_FALLBACK_OK_FN returns 1) -> REFUSED rc 1, zero local spawn!
LOCAL_HIT="$TMP/local-hit.flag"; rm -f "$LOCAL_HIT"
(
  export O="$O1" WT_DIR="$O1/state" LOG="$O1/orch.log"
  fake_rem_fail() {
    return 2
  }
  fake_local_overloaded() {
    return 1
  }
  wt_launcher() {
    printf 'hit\n' > "$LOCAL_HIT"
    printf 'none'
  }
  WT_REMOTE_DISPATCH_FN="fake_rem_fail" WT_LOCAL_FALLBACK_OK_FN="fake_local_overloaded" \
    wt_spawn "fix-43" "/tmp" "echo hi"
) > "$TMP/r2_over.out" 2>&1; _r2_rc=$?
_r2_over="$(cat "$TMP/r2_over.out")"
ck "(R2.2) wt_spawn REFUSES (rc=1) when remote returns 2 and Mac fallback is overloaded (never reaches local launcher)" \
   "$([ "$_r2_rc" -eq 1 ] && [ ! -f "$LOCAL_HIT" ] && qF 'REFUSED fix-43' "$_r2_over" && echo 0 || echo 1)"

# Remote fails (rc=2) + WT_LOCAL_FALLBACK_OK_FN UNSET -> REFUSED rc 1 (fail-closed!)
rm -f "$LOCAL_HIT"
(
  export O="$O1" WT_DIR="$O1/state" LOG="$O1/orch.log"
  fake_rem_fail() {
    return 2
  }
  wt_launcher() {
    printf 'hit\n' > "$LOCAL_HIT"
    printf 'none'
  }
  WT_REMOTE_DISPATCH_FN="fake_rem_fail" WT_LOCAL_FALLBACK_OK_FN="" \
    wt_spawn "fix-44" "/tmp" "echo hi"
) > "$TMP/r2_unset.out" 2>&1; _r2_urc=$?
_r2_unset="$(cat "$TMP/r2_unset.out")"
ck "(R2.3) wt_spawn REFUSES (rc=1) when remote returns 2 and WT_LOCAL_FALLBACK_OK_FN is unset (fail-closed)" \
   "$([ "$_r2_urc" -eq 1 ] && [ ! -f "$LOCAL_HIT" ] && echo 0 || echo 1)"

# Mutation proof (R2): disarm WT_LOCAL_FALLBACK_OK_FN check in a copy of worker-terminal.sh -> falls through to local launcher!
sed 's|if \[ -n "\${WT_LOCAL_FALLBACK_OK_FN:-}" \] && declare -f "\$WT_LOCAL_FALLBACK_OK_FN" >/dev/null 2>&1 && "\$WT_LOCAL_FALLBACK_OK_FN"; then|if true; then   # MUTANT: no fallback guard|' "$WT" > "$TMP/wt-nofb.sh"
ck "  …mutant really disarmed WT_LOCAL_FALLBACK_OK_FN" "$([ "$(grep -c 'MUTANT: no fallback guard' "$TMP/wt-nofb.sh")" -eq 1 ] && echo 0 || echo 1)"
rm -f "$LOCAL_HIT"
bash -c '. "$1"; _hit="$2"; fake_rem_fail(){ return 2; }; fake_local_over(){ return 1; }; wt_launcher(){ printf "hit\n" > "$_hit"; printf "none"; }; O="$3" WT_DIR="$3/state" WT_REMOTE_DISPATCH_FN=fake_rem_fail WT_LOCAL_FALLBACK_OK_FN=fake_local_over wt_spawn fix-43 /tmp "echo hi" >/dev/null 2>&1' _ "$TMP/wt-nofb.sh" "$LOCAL_HIT" "$O1" || true
ck "  …mutation control: without WT_LOCAL_FALLBACK_OK_FN guard, overloaded Mac falls through to local launcher" \
   "$([ -f "$LOCAL_HIT" ] && echo 0 || echo 1)"

# Remote fails (rc=2) + Mac idle (WT_LOCAL_FALLBACK_OK_FN returns 0) -> reaches local launcher!
rm -f "$LOCAL_HIT"
(
  export O="$O1" WT_DIR="$O1/state" LOG="$O1/orch.log"
  fake_rem_fail() {
    return 2
  }
  fake_local_idle() {
    return 0
  }
  wt_launcher() {
    printf 'hit\n' > "$LOCAL_HIT"
    printf 'none'
  }
  WT_REMOTE_DISPATCH_FN="fake_rem_fail" WT_LOCAL_FALLBACK_OK_FN="fake_local_idle" \
    wt_spawn "fix-45" "/tmp" "echo hi" >/dev/null 2>&1 || true
)
ck "(R2.4) wt_spawn falls back to local launcher when remote returns 2 and WT_LOCAL_FALLBACK_OK_FN returns 0" \
   "$([ -f "$LOCAL_HIT" ] && echo 0 || echo 1)"

# orch-loop.sh:8662 refuse verdict parsing -> CAP_STATE=refuse -> :9136 GATE_WHY
_r2_gv="$(
  CAP_VERDICT="refuse bound=load_per_cpu detail=mac:load_per_cpu, cmux:disk evaluated=2 eligible=0"
  CAP_STATE=""; CAP_PLACE=""; CAP_BOUND=""; CAP_WHY=""
  eval "$(awk '/case "\${CAP_VERDICT:-}" in/{f=1} f{print} f && /esac/{exit}' "$LOOP")"
  GATE_WHY=""; GATE_VEC=""; OPEN_N=0; LANDING_FLOOR=25; MP_PRIORITY=""
  FORK_STARVED=0; CAP_FORK_BOUND_SELF=""; LANES_UNKNOWN=0; L=10; MAX_LOAD=40; LANES=0; MAX_LANES=4
  SWTOTAL=0; SWFREE=9999; MEM_UNKNOWN=0; MEMAVAIL_MB=4000; MIN_MEM_FREE_MB=500; CIQ=0; CRD_ACTIVE=0
  eval "$(awk '/# \[gatevec:begin\]/{f=1; next} /# \[gatevec:end\]/{exit} f{print}' "$LOOP")"
  printf 'STATE=%s BOUND=%s WHY=%s\n' "$CAP_STATE" "$CAP_BOUND" "$GATE_WHY"
)"
ck "(R2.5) orch-loop.sh parses 'refuse bound=load_per_cpu ...' into CAP_STATE=refuse and GATE_WHY=capacity-placement(bound=load_per_cpu ...)" \
   "$(qF 'STATE=refuse' "$_r2_gv" && qF 'BOUND=load_per_cpu' "$_r2_gv" && qF 'WHY=capacity-placement(bound=load_per_cpu no-eligible-box)' "$_r2_gv" && echo 0 || echo 1)"

# (R2.6) orch-loop.sh CAP_LOCAL_ELIGIBLE passes $(cap_now) to cap_bound_hit so an eligible idle Mac
# allows can_spawn_local_issue() while an over-ceiling Mac refuses it (fresh-review Finding #1).
_r2_loc="$(
  _now=1700000000
  CAP_NOW="$_now"
  CAP_REC="host=macbook ncpu=10 load1=50 lpc=5 lanes=0 disk_free_mb=80000 mem_free_mb=12000 at=$_now procs=300 procs_max=5000 fork=1 boxid=mac-local boot=1700000001"
  L=5; MAX_LOAD=40; MEM_UNKNOWN=0; MEMAVAIL_MB=8000; MIN_MEM_FREE_MB=500; LANES_UNKNOWN=0; LANES=0; MAX_LANES=4
  eval "$(grep -m1 '^mem_spawn_ok() {' "$LOOP")"
  eval "$(grep -m1 '^can_spawn_local() {' "$LOOP")"
  eval "$(grep -m1 '^can_spawn_local_issue() {' "$LOOP")"
  _cap_loc_line="$(grep -F 'cap_bound_hit "$CAP_REC"' "$LOOP" | head -1)"
  CAP_LOCAL_ELIGIBLE=0
  eval "$_cap_loc_line"
  _ok_rc=0; can_spawn_local_issue || _ok_rc=$?
  CAP_REC="host=macbook ncpu=10 load1=9500 lpc=950 lanes=0 disk_free_mb=80000 mem_free_mb=12000 at=$_now procs=300 procs_max=5000 fork=1 boxid=mac-local boot=1700000001"
  CAP_LOCAL_ELIGIBLE=0
  eval "$_cap_loc_line"
  _bad_rc=0; can_spawn_local_issue || _bad_rc=$?
  printf 'OK_RC=%s BAD_RC=%s\n' "$_ok_rc" "$_bad_rc"
)"
ck "(R2.6) orch-loop.sh CAP_LOCAL_ELIGIBLE passes cap_now -> idle Mac allows can_spawn_local_issue, over-ceiling Mac refuses ($_r2_loc)" \
   "$(qF 'OK_RC=0' "$_r2_loc" && qF 'BAD_RC=1' "$_r2_loc" && echo 0 || echo 1)"

# ── §2 R3: Metacharacter branch safety, cell repo path & box-local exclusions ──────────────────
echo
echo "── §2 R3: metacharacter safety, cell repo translation & box-local exclusions ──"

O2="$TMP/mac2"; mkdir -p "$O2/state" "$O2/logs"
setup_fake_cell "vm-cell-2" "tortoise"
PWN_FILE="$TMP/pwned-by-branch"
rm -f "$PWN_FILE"
EVIL_BR="feat/x\$(touch $PWN_FILE);'quote'\"dq\"\`id\`|cat"
printf '%s\n%s\n%s\n%s\n' "/Users/danielospina/Documents/GitHub/tortoise" "premise-labs/tortoise" "77" "$EVIL_BR" > "$O2/state/argv-77"
# Plant box-local files on BOTH Mac and cell, plus stale non-box-local files on cell.
for bl in mergeclaim-77.lock .mergeclaim-77 run-fix-77.sh env-fix-77.sh wreap-fix-77 spendcount-77-HEAD1 fixcount-77 conflictcount-77 fixspend-77-HEAD1; do
  printf 'mac-%s\n' "$bl" > "$O2/state/$bl"
  printf 'cell-%s\n' "$bl" > "$TMP/cells/vm-cell-2/orchestrator/state/$bl"
done
printf 'stale-gate\n' > "$TMP/cells/vm-cell-2/orchestrator/state/fixgate-77-OLD"
printf 'stale-park\n' > "$TMP/cells/vm-cell-2/orchestrator/state/parked-77"
printf 'mac-rail\n' > "$O2/state/railcount-77"

(
  export O="$O2" O_WORK="$O2" WT_DIR="$O2/state" LOG="$O2/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-2"
  export CRD_CELL_O="$TMP/cells/vm-cell-2/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-2 10.238.144.4 vm-cell-2"
  export CAP_ELIGIBLE_CELLS="10.238.144.4 30 6500 cmux"
  crd_wt_spawn "fix-77" "/Users/danielospina/Documents/GitHub/tortoise" "bash '$O2/fix-one.sh' --argv '$O2/state/argv-77'"
)
rc_mc=$?
_cell_argv1="$(sed -n '1p' "$TMP/cells/vm-cell-2/orchestrator/state/argv-77" 2>/dev/null)"
_cell_argv4="$(sed -n '4p' "$TMP/cells/vm-cell-2/orchestrator/state/argv-77" 2>/dev/null)"
_cell_cmd="$(cat "$TMP/cells/vm-cell-2/tmux-sessions/fix-77.cmd" 2>/dev/null)"
ck "(R3.1) metacharacter branch is never shell-executed and arrives verbatim in cell argv-77 with cell repo path" \
   "$([ "$rc_mc" -eq 0 ] && [ ! -f "$PWN_FILE" ] \
      && [ "$_cell_argv1" = "$TMP/cells/vm-cell-2/tortoise" ] \
      && [ "$_cell_argv4" = "$EVIL_BR" ] \
      && ! qF '/Users/' "$_cell_cmd" \
      && qF "$TMP/cells/vm-cell-2/orchestrator/fix-one.sh" "$_cell_cmd" && echo 0 || echo 1)"

_bl_ok=0
for bl in mergeclaim-77.lock .mergeclaim-77 run-fix-77.sh env-fix-77.sh wreap-fix-77 spendcount-77-HEAD1 fixcount-77 conflictcount-77 fixspend-77-HEAD1; do
  [ "$(cat "$TMP/cells/vm-cell-2/orchestrator/state/$bl")" = "cell-$bl" ] || _bl_ok=1
  ! grep -q "^$bl " "$O2/state/worker-fix-77.manifest" 2>/dev/null || _bl_ok=1
done
# Neither remote state nor manifest may contain .worker-* / .crd-tmp-* / .crd-pull-* temp dotfiles (fresh-review Finding #2).
_dot_leak="$(find "$TMP/cells/vm-cell-2/orchestrator/state" -maxdepth 1 \( -name '.worker-*' -o -name '.crd-tmp-*' -o -name '.crd-pull-*' \) 2>/dev/null)"
_man_dot="$(grep -E '^\.(worker|crd-tmp|crd-pull)-' "$O2/state/worker-fix-77.manifest" 2>/dev/null || true)"
ck "(R3.2) box-local files & .worker-/.crd-* temp dotfiles are neither pre-cleared nor pushed nor put in manifest; stale remote fixgate/parked ARE pre-cleared" \
   "$([ "$_bl_ok" -eq 0 ] \
      && [ -z "$_dot_leak" ] && [ -z "$_man_dot" ] \
      && [ ! -f "$TMP/cells/vm-cell-2/orchestrator/state/fixgate-77-OLD" ] \
      && [ ! -f "$TMP/cells/vm-cell-2/orchestrator/state/parked-77" ] \
      && [ "$(cat "$TMP/cells/vm-cell-2/orchestrator/state/railcount-77")" = "mac-rail" ] && echo 0 || echo 1)"

# ── §3 R3: 3-rule manifest-diff PR state sync scenarios ──────────────────────────────────────
echo
echo "── §3 R3: 3-rule manifest-diff PR state sync across fix / merge / review ──"

# (R3.3) fix-* no needsfix-$HEAD1 resurrection + downstream merge-one.sh outputs + merged.done mtime
O3="$TMP/mac3"; mkdir -p "$O3/state" "$O3/logs"
setup_fake_cell "vm-cell-3" "tortoise"
printf '%s\n%s\n%s\n%s\n' "/Users/d/tortoise" "org/tortoise" "88" "fix/pr88" > "$O3/state/argv-88"
printf 'old-findings\n' > "$O3/state/needsfix-88-HEAD1"
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "fix-88" "/Users/d/tortoise" "bash '$O3/fix-one.sh' --argv '$O3/state/argv-88'"
)
# Simulate Mac post-spawn delete of needsfix-88-HEAD1
rm -f "$O3/state/needsfix-88-HEAD1"
# Simulate remote fix-one.sh chaining into merge-one.sh: writes new findings + reviewround + old-mtime merged.done, then exits
printf 'new-findings\n' > "$TMP/cells/vm-cell-3/orchestrator/state/needsfix-88-HEAD2"
printf 'HEAD2 2\n' > "$TMP/cells/vm-cell-3/orchestrator/state/reviewround-88"
printf 'merged\n' > "$TMP/cells/vm-cell-3/orchestrator/state/merged-88.done"
touch -t 202001010000 "$TMP/cells/vm-cell-3/orchestrator/state/merged-88.done"
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/fix-88.alive"
(
  export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"
  crd_reap_finished_workers
)
_recent_land="$(find "$O3/state" -maxdepth 1 -name 'merged-88.done' -mmin -5 2>/dev/null)"
ck "(R3.3) fix-* reap: no needsfix-HEAD1 resurrection, syncs downstream needsfix-HEAD2/reviewround/merged.done with fresh local mtime" \
   "$([ ! -f "$O3/state/needsfix-88-HEAD1" ] \
      && [ -f "$O3/state/needsfix-88-HEAD2" ] \
      && [ "$(cat "$O3/state/reviewround-88")" = "HEAD2 2" ] \
      && [ -n "$_recent_land" ] \
      && [ ! -f "$O3/state/worker-fix-88" ] && [ ! -f "$O3/state/worker-fix-88.manifest" ] && echo 0 || echo 1)"

# (R3.4) Non-REV_PAID merge-$PR updates reviewdisp-$PR (OLDHEAD 2 -> NEWHEAD 1) and preserves untouched fixgate-* vs deletes it on merge
printf '%s\n%s\n%s\n%s\n' "/Users/d/tortoise" "org/tortoise" "89" "feat/pr89" > "$O3/state/argv-89"
printf 'OLDHEAD 2\n' > "$O3/state/reviewdisp-89"
printf 'unconsumed-gate\n' > "$O3/state/fixgate-89-OLDHEAD"
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "merge-89" "/Users/d/tortoise" "REQ='ci' REVIEW_GATE='ai' bash '$O3/merge-one.sh' --argv '$O3/state/argv-89'"
)
printf 'NEWHEAD 1\n' > "$TMP/cells/vm-cell-3/orchestrator/state/reviewdisp-89"
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/merge-89.alive"
( export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"; crd_reap_finished_workers; )
ck "(R3.4) non-REV_PAID merge-* updates reviewdisp (OLDHEAD 2 -> NEWHEAD 1) and preserves untouched Mac fixgate-*" \
   "$([ "$(cat "$O3/state/reviewdisp-89")" = "NEWHEAD 1" ] && [ -f "$O3/state/fixgate-89-OLDHEAD" ] && echo 0 || echo 1)"

# Now a merging merge-89 deletes fixgate-89-OLDHEAD on remote -> Rule B deletes it on Mac!
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "merge-89" "/Users/d/tortoise" "REQ='ci' REVIEW_GATE='ai' bash '$O3/merge-one.sh' --argv '$O3/state/argv-89'"
)
rm -f "$TMP/cells/vm-cell-3/orchestrator/state/fixgate-89-OLDHEAD"
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/merge-89.alive"
( export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"; crd_reap_finished_workers; )
ck "  …and when merge-* deletes fixgate-* on merge, Rule B deletes it on Mac" \
   "$([ ! -f "$O3/state/fixgate-89-OLDHEAD" ] && echo 0 || echo 1)"

# (R3.5) 2-case 1st-attempt REV_PAID=1 review-$PR sentinel test (NO-VERDICT vs NEEDS-FIX/CLEAN)
printf '%s\n%s\n%s\n%s\n' "/Users/d/tortoise" "org/tortoise" "90" "feat/pr90" > "$O3/state/argv-90"
rm -f "$O3/state/reviewdisp-90"
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "review-90" "/Users/d/tortoise" "REV_PAID=1 REV_ROUND=1 REQ='ci' REVIEW_GATE='ai' bash '$O3/merge-one.sh' --argv '$O3/state/argv-90'"
)
# Mac records post-spawn count after wt_spawn returns 0
printf 'HEAD90 1\n' > "$O3/state/reviewdisp-90"
# Case A: NO-VERDICT -> remote leaves _crd_paid 0 sentinel untouched -> Rule C keeps Mac's HEAD90 1!
_rem_sent="$(cat "$TMP/cells/vm-cell-3/orchestrator/state/reviewdisp-90" 2>/dev/null)"
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/review-90.alive"
( export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"; crd_reap_finished_workers; )
ck "(R3.5a) 1st-attempt REV_PAID=1 review-* NO-VERDICT: sentinel seeded and Mac post-spawn reviewdisp preserved" \
   "$([ "$_rem_sent" = "_crd_paid 0" ] && [ "$(cat "$O3/state/reviewdisp-90")" = "HEAD90 1" ] && echo 0 || echo 1)"

# Case B: NEEDS-FIX/CLEAN -> remote deletes reviewdisp-90 -> Rule B deletes Mac's reviewdisp-90!
rm -f "$O3/state/reviewdisp-90"
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "review-90" "/Users/d/tortoise" "REV_PAID=1 REV_ROUND=1 REQ='ci' REVIEW_GATE='ai' bash '$O3/merge-one.sh' --argv '$O3/state/argv-90'"
)
printf 'HEAD90 1\n' > "$O3/state/reviewdisp-90"
rm -f "$TMP/cells/vm-cell-3/orchestrator/state/reviewdisp-90"
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/review-90.alive"
( export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"; crd_reap_finished_workers; )
ck "(R3.5b) 1st-attempt REV_PAID=1 review-* NEEDS-FIX/CLEAN: remote deletion propagates to delete Mac reviewdisp" \
   "$([ ! -f "$O3/state/reviewdisp-90" ] && echo 0 || echo 1)"

# (R3.6) Conflict-arm remote fixgate-* single-refund decrementing conflictcount (NOT fixcount) + same-cell retry no double refund
printf '%s\n%s\n%s\n%s\n' "/Users/d/tortoise" "org/tortoise" "91" "feat/pr91" > "$O3/state/argv-91"
printf '3\n' > "$O3/state/fixcount-91"
printf '2\n' > "$O3/state/conflictcount-91"
printf 'conflictcount\n' > "$O3/state/spendcount-91-HEAD91"
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "fix-91" "/Users/d/tortoise" "bash '$O3/fix-one.sh' --argv '$O3/state/argv-91'"
)
printf 'disk-low\n' > "$TMP/cells/vm-cell-3/orchestrator/state/fixgate-91-HEAD91"
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/fix-91.alive"
( export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"; crd_reap_finished_workers; )
ck "(R3.6a) conflict-arm remote fixgate-* refunds conflictcount (2->1), leaves fixcount (3) untouched, clears spendcount" \
   "$([ "$(cat "$O3/state/conflictcount-91")" = "1" ] \
      && [ "$(cat "$O3/state/fixcount-91")" = "3" ] \
      && [ ! -f "$O3/state/spendcount-91-HEAD91" ] \
      && [ -f "$O3/state/fixgate-91-HEAD91" ] && echo 0 || echo 1)"

# Same-cell retry without writing fixgate-* -> pre-clear removes remote fixgate-*, so NO second refund!
printf 'conflictcount\n' > "$O3/state/spendcount-91-HEAD91"
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "fix-91" "/Users/d/tortoise" "bash '$O3/fix-one.sh' --argv '$O3/state/argv-91'"
)
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/fix-91.alive"
( export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"; crd_reap_finished_workers; )
ck "(R3.6b) same-cell retry pre-clears stale remote fixgate-* -> zero double-refund (conflictcount stays 1)" \
   "$([ "$(cat "$O3/state/conflictcount-91")" = "1" ] && echo 0 || echo 1)"

# (R3.7) Additive parked-* never deleted by Rule B; cross-cell railcount persistence; fixbail-* sync + fixspend survival
printf '%s\n%s\n%s\n%s\n' "/Users/d/tortoise" "org/tortoise" "92" "feat/pr92" > "$O3/state/argv-92"
printf 'HEAD92\n' > "$O3/state/parked-92"
printf 'human-note\n' > "$O3/state/parkreason-92"
printf 'human\n' > "$O3/state/parkorigin-92"
printf 'HEAD92 1\n' > "$O3/state/railcount-92"
printf 'fixcount\n' > "$O3/state/spendcount-92-HEAD92"
: > "$O3/state/fixspend-92-HEAD92"
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "fix-92" "/Users/d/tortoise" "bash '$O3/fix-one.sh' --argv '$O3/state/argv-92'"
)
# Remote deletes parked-92, updates railcount-92 to 2, writes fixbail-92-HEAD92
rm -f "$TMP/cells/vm-cell-3/orchestrator/state/parked-92" "$TMP/cells/vm-cell-3/orchestrator/state/parkreason-92" "$TMP/cells/vm-cell-3/orchestrator/state/parkorigin-92"
printf 'HEAD92 2\n' > "$TMP/cells/vm-cell-3/orchestrator/state/railcount-92"
printf 'cross-box-refusal\n' > "$TMP/cells/vm-cell-3/orchestrator/state/fixbail-92-HEAD92"
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/fix-92.alive"
( export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"; crd_reap_finished_workers; )
ck "(R3.7) additive parked-* survives remote delete; railcount persists (2); fixbail synced while spendcount/fixspend survive" \
   "$([ -f "$O3/state/parked-92" ] && [ -f "$O3/state/parkreason-92" ] && [ -f "$O3/state/parkorigin-92" ] \
      && [ "$(cat "$O3/state/railcount-92")" = "HEAD92 2" ] \
      && [ -f "$O3/state/fixbail-92-HEAD92" ] \
      && [ -f "$O3/state/spendcount-92-HEAD92" ] && [ -f "$O3/state/fixspend-92-HEAD92" ] && echo 0 || echo 1)"

# (R3.8) #4416 role=review: revbail-* excluded on push, revtransportrefund-* synced both ways, Mac reviewdisp-* Rule A preserved
_h93="cccccccccccccccccccccccccccccccccccccccc"
printf '%s\n%s\n%s\n%s\n' "/Users/d/tortoise" "org/tortoise" "93" "feat/pr93" > "$O3/state/argv-93"
printf '%s 1\n' "$_h93" > "$O3/state/reviewdisp-93"
: > "$O3/state/revbail-93-$_h93"
printf '1\n' > "$O3/state/revtransportrefund-93-$_h93"
(
  export O="$O3" O_WORK="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3" CRD_CELL_O="$TMP/cells/vm-cell-3/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-3 10.238.144.5 vm-cell-3" CAP_ELIGIBLE_CELLS="10.238.144.5 20 6500 cmux"
  crd_wt_spawn "review-93" "/Users/d/tortoise" "REV_PAID=1 bash '$O3/merge-one.sh' --argv '$O3/state/argv-93'"
)
_r38_push_ok=0
if [ ! -e "$TMP/cells/vm-cell-3/orchestrator/state/revbail-93-$_h93" ] \
   && [ "$(cat "$TMP/cells/vm-cell-3/orchestrator/state/revtransportrefund-93-$_h93" 2>/dev/null)" = "1" ]; then
  _r38_push_ok=1
fi
ck "(R3.8a) role=review push excludes Mac revbail-* while carrying revtransportrefund-* (1) to remote cell" \
   "$([ "$_r38_push_ok" -eq 1 ] && echo 0 || echo 1)"
# Clear Mac stale revbail so reap proves the remote one synced back; remote writes revbail, bumps refund->2, tampers reviewdisp->99
rm -f "$O3/state/revbail-93-$_h93"
: > "$TMP/cells/vm-cell-3/orchestrator/state/revbail-93-$_h93"
printf '2\n' > "$TMP/cells/vm-cell-3/orchestrator/state/revtransportrefund-93-$_h93"
printf '%s 99\n' "$_h93" > "$TMP/cells/vm-cell-3/orchestrator/state/reviewdisp-93"
rm -f "$TMP/cells/vm-cell-3/tmux-sessions/review-93.alive"
( export O="$O3" WT_DIR="$O3/state" LOG="$O3/orch.log" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cell-3"; crd_reap_finished_workers; )
ck "(R3.8b) role=review reap syncs remote revbail-* & revtransportrefund-* (2) back while preserving Mac reviewdisp-* Rule A (1)" \
   "$([ -f "$O3/state/revbail-93-$_h93" ] \
      && [ "$(cat "$O3/state/revtransportrefund-93-$_h93" 2>/dev/null)" = "2" ] \
      && [ "$(cat "$O3/state/reviewdisp-93" 2>/dev/null)" = "$_h93 1" ] && echo 0 || echo 1)"

# ── §4 R3: crd_dispatch_issues 4-outcome sentinel contract ───────────────────────────────────
echo
echo "── §4 R3: crd_dispatch_issues 4-outcome sentinel contract (pre-exec, 3/72/78, 0/1, absent) ──"

O4="$TMP/mac4"; mkdir -p "$O4/state" "$O4/logs"
setup_fake_cell "vm-dm-bad" "tortoise"
rm -rf "$TMP/cells/vm-dm-bad/tortoise"   # missing repo -> pre-exec fails BEFORE CRD_DM_RAN=1
setup_fake_cell "vm-dm-ok" "tortoise"
cat > "$TMP/cells/vm-dm-ok/orchestrator/dispatch-merge.sh" <<'EOF_DMOK'
#!/usr/bin/env bash
repo="$1" slug="$2"; shift 2
# Verify forwarded CLAIM_COMMIT arrived
cat "$O/state/issueclaim-101" > "$HOME/got-claim-101" 2>/dev/null || true
# Simulate: 101 spawned, 102 refused & dropped from remote dispatched.txt, 103 kept (#3511)
printf '101\n' > "$O/.dispatched-ids"
grep -vx '102' "$O/dispatched.txt" > "$O/dispatched.txt.tmp" && mv "$O/dispatched.txt.tmp" "$O/dispatched.txt"
exit 0
EOF_DMOK
chmod +x "$TMP/cells/vm-dm-ok/orchestrator/dispatch-merge.sh"

# Override CRD_CELL_REPO_ROOT dynamically per VM inside FAKE_EXEC by using a shared cell root per test
# For multi-cell failover test, put BOTH cells' repos under $TMP/cells/vm-dm-bad vs vm-dm-ok by having
# fake-exec pass $HOME as CELL_ROOT via a tiny wrapper for dispatch tests.
FAKE_EXEC_DM="$TMP/fake-cmux-exec-dm.sh"
cat > "$FAKE_EXEC_DM" <<'EOF_FEDM'
#!/usr/bin/env bash
vm="$1"; shift
[ "${1:-}" = "--" ] && shift
[ -n "${EXEC_LOG:-}" ] && printf '%s\n' "$vm" >> "$EXEC_LOG"
croot="$CELLS_ROOT/$vm"
[ -f "$croot/unreachable" ] && exit 255
if [ -f "$croot/drop-mid-exec" ]; then printf 'CRD_DM_RAN=1\n'; exit 255; fi
if [ -f "$croot/timeout-mid-exec" ]; then printf 'CRD_DM_RAN=1\n'; exit 124; fi
# Bind /home/cmux-virtual -> $croot via symlink swap for this invocation (sequential test)
ln -sfn "$croot" "$VIRT_ROOT"
HOME="$croot" PATH="$FAKE_BIN:$PATH" "$@"
EOF_FEDM
chmod +x "$FAKE_EXEC_DM"
export VIRT_ROOT="$TMP/virt-cmux"

# Outcome 1 -> failover from vm-dm-bad (missing repo, CRD_DM_RAN absent) to vm-dm-ok (Outcome 3: rc 0, drops 102, keeps 101 & 103)
printf '101\n102\n103\n' > "$O4/dispatched.txt"
printf 'CLAIM_COMMIT=abc123def\n' > "$O4/state/issueclaim-101"
printf 'CLAIM_COMMIT=def456abc\n' > "$O4/state/issueclaim-102"
printf 'CLAIM_COMMIT=ghi789abc\n' > "$O4/state/issueclaim-103"
DM_LOG="$TMP/dm-exec.log"; : > "$DM_LOG"
(
  export O="$O4" O_WORK="$O4" WT_DIR="$O4/state" LOG="$O4/orch.log"
  export CRD_CMUX_EXEC="$FAKE_EXEC_DM" EXEC_LOG="$DM_LOG"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT" CRD_CELL_O="$VIRT_ROOT/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'c-bad 10.0.0.1 vm-dm-bad\nc-ok 10.0.0.2 vm-dm-ok\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "/Users/d/tortoise" "org/tortoise" 101 102 103
)
rc_dm1=$?
ck "(R3.8) crd_dispatch_issues: pre-exec failure fails over to Cell 2, forwards CLAIM_COMMIT, syncs .dispatched-ids, mirrors ONLY remote-dropped row 102" \
   "$([ "$rc_dm1" -eq 0 ] \
      && [ "$(cat "$TMP/cells/vm-dm-ok/got-claim-101" 2>/dev/null)" = "CLAIM_COMMIT=abc123def" ] \
      && [ "$(cat "$O4/.dispatched-ids" 2>/dev/null)" = "101" ] \
      && grep -qx '101' "$O4/dispatched.txt" \
      && ! grep -qx '102' "$O4/dispatched.txt" \
      && grep -qx '103' "$O4/dispatched.txt" \
      && [ -f "$O4/state/issueclaim-101" ] && [ -f "$O4/state/issueclaim-103" ] \
      && [ ! -f "$O4/state/issueclaim-102" ] && echo 0 || echo 1)"

# Outcome 2: CRD_DM_RAN=1 + CRD_DM_EXIT in {3, 72, 78} -> terminal stop (NO failover to Cell 2), fenced release + drop Mac rows
for _code in 3 72 78; do
  setup_fake_cell "vm-dm-rc$_code" "tortoise"
  cat > "$TMP/cells/vm-dm-rc$_code/orchestrator/dispatch-merge.sh" <<EOF_DMR
#!/usr/bin/env bash
exit $_code
EOF_DMR
  chmod +x "$TMP/cells/vm-dm-rc$_code/orchestrator/dispatch-merge.sh"
  printf '201\n202\n' > "$O4/dispatched.txt"
  printf 'CLAIM_COMMIT=c201\n' > "$O4/state/issueclaim-201"
  printf 'CLAIM_COMMIT=c202\n' > "$O4/state/issueclaim-202"
  REL_LOG="$TMP/rel-$_code.log"; : > "$REL_LOG"
  DM_LOG2="$TMP/dm-exec-$_code.log"; : > "$DM_LOG2"
  (
    export O="$O4" O_WORK="$O4" WT_DIR="$O4/state" LOG="$O4/orch.log"
    export CRD_CMUX_EXEC="$FAKE_EXEC_DM" EXEC_LOG="$DM_LOG2"
    export CRD_CELL_REPO_ROOT="$VIRT_ROOT" CRD_CELL_O="$VIRT_ROOT/orchestrator"
    export CAP_CELL_FIRST=1 CRD_ACTIVE=1
    CAP_VM_MAP="$(printf 'c1 10.0.0.1 vm-dm-rc%s\nc2 10.0.0.2 vm-dm-ok\n' "$_code")"
    CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
    export CAP_VM_MAP CAP_ELIGIBLE_CELLS
    claim_issue_release_record() {
      printf '%s\n' "$3" >> "$REL_LOG"
      return 0
    }
    crd_dispatch_issues "/Users/d/tortoise" "org/tortoise" 201 202
  )
  _got_rc=$?
  ck "(R3.9 rc=$_code) CRD_DM_RAN=1 + CRD_DM_EXIT=$_code stops with NO failover, runs fenced release for 201/202, drops Mac dispatched.txt rows" \
     "$([ "$_got_rc" -eq "$_code" ] \
        && [ "$(wc -l < "$DM_LOG2" | tr -d ' ')" -eq 2 ] \
        && grep -qx '201' "$REL_LOG" && grep -qx '202' "$REL_LOG" \
        && ! grep -qx '201' "$O4/dispatched.txt" && ! grep -qx '202' "$O4/dispatched.txt" \
        && [ ! -f "$O4/state/issueclaim-201" ] && [ ! -f "$O4/state/issueclaim-202" ] && echo 0 || echo 1)"
done

# Outcome 4: CRD_DM_RAN=1 + CRD_DM_EXIT ABSENT (timeout 124 / transport drop 255) -> NO failover, KEEP claims & Mac dispatched.txt rows!
for _mode in drop-mid-exec timeout-mid-exec; do
  setup_fake_cell "vm-dm-$_mode" "tortoise"
  : > "$TMP/cells/vm-dm-$_mode/$_mode"
  printf '301\n302\n' > "$O4/dispatched.txt"
  printf 'CLAIM_COMMIT=c301\n' > "$O4/state/issueclaim-301"
  printf 'CLAIM_COMMIT=c302\n' > "$O4/state/issueclaim-302"
  REL_LOG="$TMP/rel-$_mode.log"; : > "$REL_LOG"
  DM_LOG4="$TMP/dm-exec-$_mode.log"; : > "$DM_LOG4"
  (
    export O="$O4" O_WORK="$O4" WT_DIR="$O4/state" LOG="$O4/orch.log"
    export CRD_CMUX_EXEC="$FAKE_EXEC_DM" EXEC_LOG="$DM_LOG4"
    export CRD_CELL_REPO_ROOT="$VIRT_ROOT" CRD_CELL_O="$VIRT_ROOT/orchestrator"
    export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=1
    export CAP_CELL_FIRST=1 CRD_ACTIVE=1
    CAP_VM_MAP="$(printf 'c1 10.0.0.1 vm-dm-%s\nc2 10.0.0.2 vm-dm-ok\n' "$_mode")"
    CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
    export CAP_VM_MAP CAP_ELIGIBLE_CELLS
    claim_issue_release_record() {
      printf '%s\n' "$3" >> "$REL_LOG"
      return 0
    }
    crd_dispatch_issues "/Users/d/tortoise" "org/tortoise" 301 302
  )
  _got_rc4=$?
  ck "(R3.10 $_mode) CRD_DM_RAN=1 with CRD_DM_EXIT absent stops with NO failover (same-cell bounded probe only) AND KEEPS claims + Mac dispatched.txt rows" \
     "$([ "$_got_rc4" -ne 0 ] \
        && [ "$(grep -c "vm-dm-$_mode" "$DM_LOG4")" -eq 3 ] \
        && ! grep -q 'vm-dm-ok' "$DM_LOG4" \
        && [ ! -s "$REL_LOG" ] \
        && grep -qx '301' "$O4/dispatched.txt" && grep -qx '302' "$O4/dispatched.txt" \
        && [ -f "$O4/state/issueclaim-301" ] && [ -f "$O4/state/issueclaim-302" ] && echo 0 || echo 1)"
done

# Outcome 1 exhausted + local fallback ineligible -> releases claims & drops Mac rows, rc=1
printf '401\n' > "$O4/dispatched.txt"
printf 'CLAIM_COMMIT=c401\n' > "$O4/state/issueclaim-401"
REL_LOG="$TMP/rel-exhaust.log"; : > "$REL_LOG"
(
  export O="$O4" O_WORK="$O4" WT_DIR="$O4/state" LOG="$O4/orch.log"
  export CRD_CMUX_EXEC="$FAKE_EXEC_DM"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT" CRD_CELL_O="$VIRT_ROOT/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="c-bad 10.0.0.1 vm-dm-bad"
  export CAP_ELIGIBLE_CELLS="10.0.0.1 10 9000 cmux"
  deny_fb() {
    return 1
  }
  export CRD_ISSUE_LOCAL_FALLBACK_OK_FN="deny_fb"
  claim_issue_release_record() {
    printf '%s\n' "$3" >> "$REL_LOG"
    return 0
  }
  crd_dispatch_issues "/Users/d/tortoise" "org/tortoise" 401
)
_rc_exh=$?
ck "(R3.11) all cells fail pre-exec + local fallback ineligible -> releases claims, drops Mac dispatched.txt, rc=1" \
   "$([ "$_rc_exh" -eq 1 ] && grep -qx '401' "$REL_LOG" && ! grep -qx '401' "$O4/dispatched.txt" && [ ! -f "$O4/state/issueclaim-401" ] && echo 0 || echo 1)"

# ── §5 R4: Batched per-VM liveness, standalone fail-closed unknown, wt_close & stale local log ─
echo
echo "── §5 R4: batched O(VMs) liveness, fail-closed unknown/close & stale local log protection ──"

O5="$TMP/mac5"; mkdir -p "$O5/state" "$O5/logs"
setup_fake_cell "vm-bat-a" "tortoise"
setup_fake_cell "vm-bat-b" "tortoise"
: > "$TMP/cells/vm-bat-a/tmux-sessions/fix-10.alive"
# fix-11 is dead on vm-bat-a; vm-bat-b is unreachable
: > "$TMP/cells/vm-bat-b/unreachable"

printf 'kind=remote-cell\nvm=vm-bat-a\nremote_name=fix-10\npr=10\nrole=fix\ncreated=1700000000\n' > "$O5/state/worker-fix-10"
printf 'kind=remote-cell\nvm=vm-bat-a\nremote_name=fix-11\npr=11\nrole=fix\ncreated=1700000000\n' > "$O5/state/worker-fix-11"
printf 'kind=remote-cell\nvm=vm-bat-b\nremote_name=fix-12\npr=12\nrole=fix\ncreated=1700000000\n' > "$O5/state/worker-fix-12"

BAT_LOG="$TMP/bat-exec.log"; : > "$BAT_LOG"
_tbl5="$(
  export O="$O5" WT_DIR="$O5/state" WT_TABLE_TTL=0 EXEC_LOG="$BAT_LOG"
  export CRD_CMUX_EXEC="$FAKE_EXEC_DM" CRD_CELL_REPO_ROOT="$VIRT_ROOT"
  wt_table 2>/dev/null
)"
_bat_n="$(wc -l < "$BAT_LOG" | tr -d ' ')"
ck "(R4.1) wt_table batches 3 remote workers across 2 VMs in strictly 2 execs: alive, dead, unknown" \
   "$([ "$_bat_n" -eq 2 ] \
      && grep -qx $'fix-10\talive' <<<"$_tbl5" \
      && grep -qx $'fix-11\tdead' <<<"$_tbl5" \
      && grep -qx $'fix-12\tunknown' <<<"$_tbl5" && echo 0 || echo 1)"

# Standalone worker-terminal.sh WITHOUT crd_remote_alive_table -> fail-closed unknown (NEVER dead!)
_tbl_sa="$(bash -c '. "$1"; O="$2" WT_DIR="$2/state" WT_TABLE_TTL=0 wt_table 2>/dev/null' _ "$WT" "$O5")"
ck "(R4.2) standalone worker-terminal.sh without crd_remote_alive_table marks remote-cell as unknown (fail-closed)" \
   "$(grep -qx $'fix-10\tunknown' <<<"$_tbl_sa" && grep -qx $'fix-11\tunknown' <<<"$_tbl_sa" && ! grep -q $'\tdead' <<<"$_tbl_sa" && echo 0 || echo 1)"

# Mutation proof (R4): disarm remote-cell arm in wt_table -> falls through to terminal/dead!
sed 's|if \[ "\$kind" = "remote-cell" \]; then|if false; then   # MUTANT: no remote-cell table arm|' "$WT" > "$TMP/wt-norct.sh"
ck "  …mutant really disarmed remote-cell table arm" "$([ "$(grep -c 'MUTANT: no remote-cell table arm' "$TMP/wt-norct.sh")" -eq 1 ] && echo 0 || echo 1)"
_tbl_sam="$(bash -c 'cmux(){ echo "{\"screens\":[],\"terminals\":[]}"; }; export -f cmux; . "$1"; O="$2" WT_DIR="$2/state" WT_TABLE_TTL=0 wt_table 2>/dev/null' _ "$TMP/wt-norct.sh" "$O5")"
ck "  …mutation control: without remote-cell arm, live remote worker reads dead under empty cmux tree" \
   "$(grep -qx $'fix-10\tdead' <<<"$_tbl_sam" && echo 0 || echo 1)"

# wt_close on remote-cell: without helper OR when remote refuses death -> rc=1 and keeps record + .manifest!
printf 'railcount-10 abc\n' > "$O5/state/worker-fix-10.manifest"
bash -c '. "$1"; O="$2" WT_DIR="$2/state" WT_TABLE_TTL=0 wt_close fix-10' _ "$WT" "$O5" >/dev/null 2>&1; _rc_cl_no=$?
ck "(R4.3) wt_close without crd_remote_close returns 1 and preserves worker-fix-10 + .manifest" \
   "$([ "$_rc_cl_no" -eq 1 ] && [ -f "$O5/state/worker-fix-10" ] && [ -f "$O5/state/worker-fix-10.manifest" ] && echo 0 || echo 1)"

# With crd_remote_close + unkillable remote session -> rc=1 and preserves record + .manifest!
: > "$TMP/cells/vm-bat-a/tmux-unkillable"
( export O="$O5" WT_DIR="$O5/state" WT_TABLE_TTL=0 CRD_CMUX_EXEC="$FAKE_EXEC_DM" CRD_CELL_REPO_ROOT="$VIRT_ROOT"; wt_close fix-10; ) >/dev/null 2>&1; _rc_cl_unk=$?
ck "(R4.4) wt_close when remote session cannot be proven dead returns 1 and preserves record + .manifest" \
   "$([ "$_rc_cl_unk" -eq 1 ] && [ -f "$O5/state/worker-fix-10" ] && [ -f "$O5/state/worker-fix-10.manifest" ] && echo 0 || echo 1)"

# Remove unkillable -> wt_close proves remote dead, returns 0, removes BOTH record AND .manifest!
rm -f "$TMP/cells/vm-bat-a/tmux-unkillable"
( export O="$O5" WT_DIR="$O5/state" WT_TABLE_TTL=0 CRD_CMUX_EXEC="$FAKE_EXEC_DM" CRD_CELL_REPO_ROOT="$VIRT_ROOT"; wt_close fix-10; ) >/dev/null 2>&1; _rc_cl_ok=$?
ck "(R4.5) wt_close when remote session is proven dead returns 0 and removes both worker-fix-10 and .manifest" \
   "$([ "$_rc_cl_ok" -eq 0 ] && [ ! -f "$O5/state/worker-fix-10" ] && [ ! -f "$O5/state/worker-fix-10.manifest" ] && echo 0 || echo 1)"

# Stale local $O/logs/fix-99.log must NOT cause measure_ownership_sets to mark live remote fix-99 WEDGED_SET
O5B="$TMP/mac5b"; mkdir -p "$O5B/state" "$O5B/logs"
printf 'kind=remote-cell\nvm=vm-bat-a\nremote_name=fix-99\npr=99\nrole=fix\ncreated=1700000000\n' > "$O5B/state/worker-fix-99"
printf 'old local log\n' > "$O5B/logs/fix-99.log"
touch -t 202001010000 "$O5B/logs/fix-99.log"
(
  O="$O5B" WT_DIR="$O5B/state" CYCLE_T0=1700000000 STALE_MIN=40
  wt_table() {
    printf 'fix-99\talive\n'
  }
  worker_log_name() {
    printf '%s.log\n' "$1"
  }
  pr_in_set() {
    case " $1 " in *" $2 "*) return 0 ;; *) return 1 ;; esac
  }
  is_limit() {
    case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
  }
  eval "$(awk '/^measure_ownership_sets\(\)/{f=1} f{print} f && /^}$/{exit}' "$LOOP")"
  eval "$(awk '/^_wedge_min\(\)/{f=1} f{print} f && /^}$/{exit}' "$LOOP")"
  measure_ownership_sets
  printf 'WORK=[%s] WED=[%s]\n' "$WORKING_PR_SET" "$WEDGED_SET"
) > "$TMP/mo_res.out"
_mo_res="$(cat "$TMP/mo_res.out")"
ck "(R4.6) pre-existing stale local fix-99.log does NOT mark live remote-cell fix-99 WEDGED_SET (keeps 99 in WORKING_PR_SET)" \
   "$(qF 'WORK=[ 99 ]' "$_mo_res" && qF 'WED=[ ]' "$_mo_res" && echo 0 || echo 1)"

_reap_ord="$(grep -nE '^  declare -f crd_reap_finished_workers|^  reap_stale_workers$' "$LOOP")"
_l_crd="$(printf '%s\n' "$_reap_ord" | grep 'crd_reap_finished_workers' | head -1 | cut -d: -f1)"
_l_rsw="$(printf '%s\n' "$_reap_ord" | grep 'reap_stale_workers$' | head -1 | cut -d: -f1)"
ck "(R4.7) orch-loop.sh invokes crd_reap_finished_workers BEFORE reap_stale_workers (lines ${_l_crd:-?} < ${_l_rsw:-?})" \
   "$([ -n "${_l_crd:-}" ] && [ -n "${_l_rsw:-}" ] && [ "$_l_crd" -lt "$_l_rsw" ] && echo 0 || echo 1)"

# ── §6 R5: orch-loop.sh integration (can_spawn, [prsick-pass], [gatevec], [cascade], passive-yield) ─
echo
echo "── §6 R5: orch-loop.sh integration gates & #3446 ordering ──"

_cs_line="$(grep -m1 '^can_spawn() {' "$LOOP")"
(
  eval "$_cs_line"
  mem_spawn_ok() {
    return 1
  }
  crd_has_eligible_cell() {
    return 0
  }
  L=999; MAX_LOAD=40; LANES_UNKNOWN=1
  can_spawn && echo YES || echo NO
) > "$TMP/cs_over.out"
_cs_over="$(cat "$TMP/cs_over.out")"
(
  eval "$_cs_line"
  mem_spawn_ok() {
    return 1
  }
  crd_has_eligible_cell() {
    return 1
  }
  L=999; MAX_LOAD=40; LANES_UNKNOWN=1
  can_spawn && echo YES || echo NO
) > "$TMP/cs_none.out"
_cs_none="$(cat "$TMP/cs_none.out")"
ck "(R5.1) single-line can_spawn() admits when Mac overloaded + crd_has_eligible_cell=0, refuses when no eligible cell" \
   "$([ "$_cs_over" = "YES" ] && [ "$_cs_none" = "NO" ] && echo 0 || echo 1)"

# [gatevec]: CRD_ACTIVE=1 clears load/lanes/swap/mem from GATE_WHY, but NEVER bypasses FORK_STARVED / CAP_FORK_BOUND_SELF!
_gv_crd="$(
  GATE_WHY=""; GATE_VEC=""; OPEN_N=0; LANDING_FLOOR=25; MP_PRIORITY=""
  FORK_STARVED=0; CAP_FORK_BOUND_SELF=""; LANES_UNKNOWN=1; L=200; MAX_LOAD=40; LANES=4; MAX_LANES=0
  CAP_STATE="place"; CAP_PLACE="cmux"; CAP_BOUND=""
  SWTOTAL=1000; SWFREE=100; MIN_SWAP_FREE=600; MEM_UNKNOWN=1; MEMAVAIL_MB=100; MIN_MEM_FREE_MB=500; CIQ=0
  CRD_ACTIVE=1
  eval "$(awk '/# \[gatevec:begin\]/{f=1; next} /# \[gatevec:end\]/{exit} f{print}' "$LOOP")"
  printf 'WHY=[%s]\n' "$GATE_WHY"
)"
_gv_fork="$(
  GATE_WHY=""; GATE_VEC=""; OPEN_N=0; LANDING_FLOOR=25; MP_PRIORITY=""
  FORK_STARVED=1; FORK_WHY="fork_starved"; CAP_FORK_BOUND_SELF=""; LANES_UNKNOWN=0; L=200; MAX_LOAD=40; LANES=0; MAX_LANES=0
  CAP_STATE="place"; CAP_PLACE="cmux"; CAP_BOUND=""
  SWTOTAL=0; SWFREE=9999; MEM_UNKNOWN=0; MEMAVAIL_MB=4000; MIN_MEM_FREE_MB=500; CIQ=0
  CRD_ACTIVE=1
  eval "$(awk '/# \[gatevec:begin\]/{f=1; next} /# \[gatevec:end\]/{exit} f{print}' "$LOOP")"
  printf 'WHY=[%s]\n' "$GATE_WHY"
)"
ck "(R5.2) [gatevec] with CRD_ACTIVE=1 clears local load/lanes/swap/mem from GATE_WHY, while FORK_STARVED remains unbypassed" \
   "$([ "$_gv_crd" = "WHY=[]" ] && qF 'fork_starved' "$_gv_fork" && echo 0 || echo 1)"

# [cascade]: with CRD_ACTIVE=1 and local MAX_LANES=0, CASCADE_ROOM > 0 and CASCADE_ISSUE_SLOTS > 0!
(
  O="$TMP/cas-o"; mkdir -p "$O/state"; printf '101\n102\n' > "$O/candidates.txt"; : > "$O/state/last-open-prs"
  MAX_LANES=0; LANES=0; WORKERS=0; UPN=0; UPN_WORK=0; OPEN_N=0; SEL_TOTAL=0; BATCH=4; CRD_ACTIVE=1
  mp_reason() {
    :
  }
  can_spawn() {
    return 0
  }
  is_num() {
    case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
  }
  is_limit() {
    is_num "${1:-}"
  }
  cascade_issue_slots() {
    echo $(( $1 - $2 ))
  }
  cascade_level() {
    CASCADE_LEVEL=5; CASCADE_LEVEL_NAME=issues
  }
  eval "$(awk '/# \[cascade:begin\]/{f=1; next} /# \[cascade:end\]/{exit} f{print}' "$LOOP")"
  printf 'SLOTS=%s ROOM=%s WAIT=%s\n' "$CASCADE_ISSUE_SLOTS" "$CASCADE_ROOM" "$CASCADE_WAIT"
) > "$TMP/cas_crd.out"
_cas_crd="$(cat "$TMP/cas_crd.out")"
ck "(R5.3) [cascade] with CRD_ACTIVE=1 and local MAX_LANES=0 yields CASCADE_ROOM>0, CASCADE_ISSUE_SLOTS>0, CASCADE_WAIT=0 ($_cas_crd)" \
   "$(qF 'SLOTS=4' "$_cas_crd" && qF 'ROOM=4' "$_cas_crd" && qF 'WAIT=0' "$_cas_crd" && echo 0 || echo 1)"

# [prsick-pass] admits when crd_has_eligible_cell=0 and Mac load1 >= MAX_LOAD
ck "(R5.4) [prsick-pass] checks crd_has_eligible_cell before closing PS_MAXSPAWN on local load1" \
   "$(awk '/# \[prsick-pass:begin\]/{f=1} /# \[prsick-pass:end\]/{exit} f{print}' "$LOOP" | grep -qF 'crd_has_eligible_cell' && echo 0 || echo 1)"

# Passive-yield arm gated off when CRD_ACTIVE=1, AND CAP_PROBED_CELLS merged strictly AFTER cap_fleet_line_from
_py_line="$(grep -F 'if [ "${CAP_STATE:-unavailable}" = "place" ]' "$LOOP" | head -1)"
_l_fl="$(awk '/^    elif \[ -z "\${CAP_REC:-}" \]; then/{f=1; next} f && /^    else$/{f=2; next} f==2 && /cap_fleet_line_from/{print NR; exit}' "$LOOP")"
_l_mg="$(awk '/^    elif \[ -z "\${CAP_REC:-}" \]; then/{f=1; next} f && /^    else$/{f=2; next} f==2 && /CAP_PROBED_CELLS/{print NR; exit}' "$LOOP")"
_l_pl="$(awk '/^    elif \[ -z "\${CAP_REC:-}" \]; then/{f=1; next} f && /^    else$/{f=2; next} f==2 && /CAP_VERDICT=/{print NR; exit}' "$LOOP")"
ck "(R5.5) passive-yield arm skips when CRD_ACTIVE=1, and CAP_PROBED_CELLS merges strictly AFTER cap_fleet_line_from and BEFORE cap_place (${_l_fl:-?}<${_l_mg:-?}<${_l_pl:-?})" \
   "$(qF '[ "${CRD_ACTIVE:-0}" != "1" ]' "$_py_line" \
      && [ -n "${_l_fl:-}" ] && [ -n "${_l_mg:-}" ] && [ -n "${_l_pl:-}" ] \
      && [ "$_l_fl" -lt "$_l_mg" ] && [ "$_l_mg" -lt "$_l_pl" ] && echo 0 || echo 1)"

# ── §7 R6: Half-deployed $O missing cell-remote-dispatch.sh fails check-single-source.sh ─────
echo
echo "── §7 R6: deploy & drift manifests cover cell-remote-dispatch.sh ──"

TMP_O="$TMP/half-deployed-o"; mkdir -p "$TMP_O"
# Copy every harness *.sh file EXCEPT cell-remote-dispatch.sh into $TMP_O
for _f in "$HERE"/*.sh; do
  _bn="$(basename "$_f")"
  [ "$_bn" = "cell-remote-dispatch.sh" ] && continue
  cp "$_f" "$TMP_O/$_bn"
done
_css_out="$(bash "$HERE/check-single-source.sh" --o "$TMP_O" 2>&1)"; _css_rc=$?
ck "(R6.1) check-single-source.sh --o <half-deployed \$O> exits 1 and names missing cell-remote-dispatch.sh (rc=$_css_rc)" \
   "$([ "$_css_rc" -eq 1 ] && qF 'cell-remote-dispatch.sh' "$_css_out" && echo 0 || echo 1)"

ck "(R6.2) install.sh DRIFTED list and cloud-cell-supervisor.sh check list both register cell-remote-dispatch.sh" \
   "$(grep -q 'for f in .*cell-remote-dispatch\.sh' "$HERE/install.sh" \
      && grep -q 'for w in .*cell-remote-dispatch\.sh' "$ROOT/scripts/cloud-cell-supervisor.sh" && echo 0 || echo 1)"

# ── §8 (#4994): default --surface auto picks headed T3 when probe passes, logs fallback reason,
#         honors explicit --surface headless override ─────────────────────────────────────────
echo
echo "── §8 (#4994): surface policy — auto→T3 when probe passes, explicit headless, logged fallback ──"

setup_fake_cell "vm-surf-t3" "demo"
cat > "$TMP/cells/vm-surf-t3/orchestrator/t3-lane-dispatch.sh" <<'EOF_T3OK'
#!/usr/bin/env bash
case "${1:-}" in
  --probe) printf '{"eligible":true,"reason":"","t3_version":"t3 v0.1.16","environment_id":"env-surf"}\n'; exit 0 ;;
esac
exit 1
EOF_T3OK
chmod +x "$TMP/cells/vm-surf-t3/orchestrator/t3-lane-dispatch.sh"

setup_fake_cell "vm-surf-no" "demo"
cat > "$TMP/cells/vm-surf-no/orchestrator/t3-lane-dispatch.sh" <<'EOF_T3NO'
#!/usr/bin/env bash
case "${1:-}" in
  --probe) printf '{"eligible":false,"reason":"no tunnel","t3_version":"t3 v0.1.16"}\n'; exit 78 ;;
esac
exit 1
EOF_T3NO
chmod +x "$TMP/cells/vm-surf-no/orchestrator/t3-lane-dispatch.sh"

setup_fake_cell "vm-surf-absent" "demo"

DRIVER="$TMP/remote_dispatch_stub.py"
cat > "$DRIVER" <<'EOF_DRV'
import json, os, sys
argv = sys.argv[1:]
with open(os.environ["CRD_DRIVER_LOG"], "a", encoding="utf-8") as fh:
    fh.write(json.dumps(argv) + "\n")
surf = ""
if "--surface" in argv:
    surf = argv[argv.index("--surface") + 1]
fb = os.environ.get("CRD_DRIVER_FALLBACK_REASON", "")
out = {"surface": surf, "outcome": "launched", "name": argv[argv.index("--name") + 1]}
if fb and surf == "headless":
    out["t3_fallback_reason"] = fb
print(json.dumps(out, sort_keys=True))
EOF_DRV

# (S8.1) default surface=auto picks headed T3 when the cell probe passes
S8_O="$TMP/mac-s8"; mkdir -p "$S8_O/state" "$S8_O/logs"
S8_BRIEF="$TMP/s8-brief.md"; printf '# brief\n' > "$S8_BRIEF"
S8_DRIVER_LOG="$TMP/s8-driver.log"; : > "$S8_DRIVER_LOG"
S8_SURF="$(unset CRD_SURFACE; export CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-t3" CRD_CELL_O="$TMP/cells/vm-surf-t3/orchestrator" LOG="$S8_O/orch.log"; crd_resolve_surface vm-surf-t3 1)"
S8_RC=$?
S8_AUTO_OUT="$(unset CRD_SURFACE; export CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-t3" CRD_CELL_O="$TMP/cells/vm-surf-t3/orchestrator" CRD_REMOTE_DISPATCH_PY="$DRIVER" CRD_DRIVER_LOG="$S8_DRIVER_LOG" LOG="$S8_O/orch.log"; crd_dispatch_lane vm-surf-t3 pi-cell-3 s8-t3 "$S8_BRIEF" org/repo feat/s8 main bg 2>&1)"
ck "(S8.1) default surface=auto picks headed T3 when probe passes (resolver=$S8_SURF driver --surface t3)" \
   "$([ "$S8_RC" -eq 0 ] && qF 't3' "$S8_SURF" && qF 'probe-ready' "$S8_SURF" \
      && grep -q '"--surface", "t3"' "$S8_DRIVER_LOG" && qF '"surface": "t3"' "$S8_AUTO_OUT" && echo 0 || echo 1)"

# (S8.2) probe fails -> explicit logged headless fallback reason
S8_NO_OUT="$(unset CRD_SURFACE; export CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-no" CRD_CELL_O="$TMP/cells/vm-surf-no/orchestrator" LOG="$S8_O/orch-no.log"; crd_resolve_surface vm-surf-no 1 2>"$TMP/s8-no.err")"
S8_NO_DRV_LOG="$TMP/s8-driver-no.log"; : > "$S8_NO_DRV_LOG"
S8_NO_RUN="$(unset CRD_SURFACE; export CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-no" CRD_CELL_O="$TMP/cells/vm-surf-no/orchestrator" CRD_REMOTE_DISPATCH_PY="$DRIVER" CRD_DRIVER_LOG="$S8_NO_DRV_LOG" CRD_DRIVER_FALLBACK_REASON="no tunnel" LOG="$S8_O/orch-no.log"; crd_dispatch_lane vm-surf-no pi-cell-3 s8-fb "$S8_BRIEF" org/repo feat/s8 main bg 2>&1)"
ck "(S8.2) probe failure logs explicit headless fallback reason and dispatches headless" \
   "$(qF 'headless' "$S8_NO_OUT" && qF 'no tunnel' "$S8_NO_OUT" \
      && grep -q 'surface=headless reason=t3-probe-unavailable: no tunnel' "$S8_O/orch-no.log" \
      && grep -q '"--surface", "headless"' "$S8_NO_DRV_LOG" && echo 0 || echo 1)"

# (S8.3) absent t3-lane-dispatch.sh is an explicit reason, never a crash
S8_ABS_OUT="$(unset CRD_SURFACE; export CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-absent" CRD_CELL_O="$TMP/cells/vm-surf-absent/orchestrator" LOG="$S8_O/orch-abs.log"; crd_resolve_surface vm-surf-absent 1 2>/dev/null)"
ck "(S8.3) absent t3-lane-dispatch.sh yields headless + explicit reason" \
   "$(qF 'headless' "$S8_ABS_OUT" && qF 't3-lane-dispatch.sh absent' "$S8_ABS_OUT" \
      && grep -q 'surface=headless reason=t3-probe-unavailable:' "$S8_O/orch-abs.log" && echo 0 || echo 1)"

# (S8.4) explicit --surface headless override skips the probe entirely and passes headless
S8_EXEC_LOG="$TMP/s8-exec.log"; : > "$S8_EXEC_LOG"
S8_HL_LOG="$TMP/s8-driver-hl.log"; : > "$S8_HL_LOG"
S8_HL_OUT="$(export CRD_SURFACE=headless CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-t3" CRD_CELL_O="$TMP/cells/vm-surf-t3/orchestrator" CRD_REMOTE_DISPATCH_PY="$DRIVER" CRD_DRIVER_LOG="$S8_HL_LOG" EXEC_LOG="$S8_EXEC_LOG" LOG="$S8_O/orch-hl.log"; crd_dispatch_lane vm-surf-t3 pi-cell-3 s8-hl "$S8_BRIEF" org/repo feat/s8 main bg 2>&1)"
S8_HL_RC=$?
S8_CLI="$(export CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-t3" CRD_CELL_O="$TMP/cells/vm-surf-t3/orchestrator" LOG="$S8_O/orch-cli.log" EXEC_LOG="$S8_EXEC_LOG"; bash "$CRD" --surface headless resolve-surface --vm vm-surf-t3 --json 2>/dev/null)"
ck "(S8.4) explicit --surface headless skips probe (zero cmux exec) and resolves/dispatches headless" \
   "$([ ! -s "$S8_EXEC_LOG" ] \
      && grep -q '"--surface", "headless"' "$S8_HL_LOG" \
      && qF 'explicit-headless' "$S8_CLI" && echo 0 || echo 1)"
# crd_dispatch_lane takes no --surface arg; explicit opt-out is via CRD_SURFACE (the CLI --surface sets it).
S8_CLI_SET="$(export CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-t3" CRD_CELL_O="$TMP/cells/vm-surf-t3/orchestrator" LOG="$S8_O/orch-cli.log"; bash "$CRD" --surface headless resolve-surface --vm vm-surf-t3 --json 2>/dev/null)"
ck "  …CLI --surface headless resolves explicit-headless without any cmux exec (${S8_CLI_SET})" \
   "$(qF '"surface": "headless"' "$S8_CLI_SET" && qF 'explicit-headless' "$S8_CLI_SET" && echo 0 || echo 1)"

# (S8.5) explicit --surface t3 fails closed when probe is unavailable (no silent downgrade)
S8_T3_LOG="$TMP/s8-driver-t3.log"; : > "$S8_T3_LOG"
S8_T3_ERR="$(export CRD_SURFACE=t3 CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-no" CRD_CELL_O="$TMP/cells/vm-surf-no/orchestrator" CRD_REMOTE_DISPATCH_PY="$DRIVER" CRD_DRIVER_LOG="$S8_T3_LOG" LOG="$S8_O/orch-t3.log"; crd_resolve_surface vm-surf-no 1 2>&1 >/dev/null; crd_dispatch_lane vm-surf-no pi-cell-3 s8-t3fail "$S8_BRIEF" org/repo feat/s8 main bg 2>&1; echo RC=$?)"
ck "(S8.5) explicit surface=t3 fails closed on unavailable probe (no driver call, explicit reason)" \
   "$(qF 'surface=t3 unavailable: no tunnel' "$S8_T3_ERR" && qF 'RC=78' "$S8_T3_ERR" && [ ! -s "$S8_T3_LOG" ] && echo 0 || echo 1)"

# (S8.6) crd_wt_spawn shell worker records surface=headless + explicit reason under auto
S8_O2="$TMP/mac-s8b"; mkdir -p "$S8_O2/state" "$S8_O2/logs"
setup_fake_cell "vm-surf-wt" "demo"
printf '%s\n%s\n%s\n%s\n' "/Users/d/demo" "org/demo" "88" "feat/s8" > "$S8_O2/state/argv-88"
(
  unset CRD_SURFACE
  export O="$S8_O2" O_WORK="$S8_O2" WT_DIR="$S8_O2/state" LOG="$S8_O2/orch.log"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-surf-wt" CRD_CELL_O="$TMP/cells/vm-surf-wt/orchestrator"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-8 10.238.144.8 vm-surf-wt" CAP_ELIGIBLE_CELLS="10.238.144.8 20 6500 cmux"
  crd_wt_spawn "fix-88" "/Users/d/demo" "bash '$S8_O2/fix-one.sh' --argv '$S8_O2/state/argv-88'"
)
ck "(S8.6) crd_wt_spawn records surface=headless + surface_reason=worker-command-not-headed-t3 with explicit log" \
   "$(grep -qx 'surface=headless' "$S8_O2/state/worker-fix-88" && grep -qx 'surface_reason=worker-command-not-headed-t3' "$S8_O2/state/worker-fix-88" && grep -q 'surface=headless reason=worker-command-not-headed-t3' "$S8_O2/orch.log" && echo 0 || echo 1)"

# ── §9 (#4994): automated issue dispatch selects headed T3 when the probe passes ──────────────
echo
echo "── §9 (#4994): crd_dispatch_issues auto→headed T3 issue lane (with headless fallback) ──"

setup_fake_cell "vm-t3issue" "demo"
T9_REPO="$TMP/cells/vm-t3issue/demo"
T9_ORIGIN="$TMP/t9-origin.git"
git init --bare -q "$T9_ORIGIN"
(
  cd "$T9_REPO" || exit 1
  git init -q -b main
  git config user.email test@example.invalid
  git config user.name test
  printf 'seed\n' > README.md
  git add README.md
  git commit -q -m seed
  git remote add origin "$T9_ORIGIN"
  git push -q -u origin main
  git fetch -q origin
)
T9_O="$TMP/cells/vm-t3issue/orchestrator"
cat > "$T9_O/t3-lane-dispatch.sh" <<'EOF_T3ISS'
#!/usr/bin/env bash
case "${1:-}" in
  --probe) printf '{"eligible":true,"reason":"","t3_version":"t3 v0.1.16"}\n'; exit 0 ;;
esac
printf '%s\n' "$*" >> "$HOME/t3-launch.log"
if [ -f "$HOME/t3-launch-fail" ]; then
  printf 'simulated t3 launch failure\n' >&2
  exit 78
fi
printf '{"surface":"t3","threadId":"mcp:issue-lane","link":"https://t3.example/thread/issue-lane"}\n'
exit 0
EOF_T3ISS
chmod +x "$T9_O/t3-lane-dispatch.sh"
cat > "$T9_O/lane.sh" <<'EOF_LANE'
#!/usr/bin/env bash
# Minimal stub of lane.sh: extract --repo-dir/--repo/issue/branch and write the prompt file.
repo_dir="" slug=""; pos=()
while [ $# -gt 0 ]; do
  case "$1" in
    --repo-dir) repo_dir="$2"; shift 2 ;;
    --repo) slug="$2"; shift 2 ;;
    *) pos+=("$1"); shift ;;
  esac
done
n="${pos[0]:-}"; br="${pos[1]:-}"
mkdir -p "$O/logs"
printf '%s\n' "$n.$$\$(date +%s)" > "$O/logs/lane-$n.owner"
printf 'outcome=done reason=dry-run keygate=unreached lane=%s rc=0\n' "$n" > "$O/logs/lane-$n.outcome"
printf '[lane %s] DRY RUN — prompt written; no agent started\n' "$n" >> "$O/logs/lane-$n.log"
printf '# stub brief for issue %s branch %s\n' "$n" "$br" > "$O/logs/prompt-$n.txt"
exit 0
EOF_LANE
chmod +x "$T9_O/lane.sh"
cat > "$T9_O/worker-terminal.sh" <<'EOF_WTT3'
wt_spawn() {
  local name="$1" cwd="$2"; shift 2; local cmd="$*"
  if [ -n "${WT_REMOTE_DISPATCH_FN:-}" ] && declare -f "$WT_REMOTE_DISPATCH_FN" >/dev/null 2>&1; then
    "$WT_REMOTE_DISPATCH_FN" "$name" "$cwd" "$cmd"
    return $?
  fi
  mkdir -p "$HOME/tmux-sessions"
  : > "$HOME/tmux-sessions/$name.alive"
  printf '%s\n' "$cmd" > "$HOME/tmux-sessions/$name.cmd"
  return 0
}
EOF_WTT3
cat > "$T9_O/dispatch-merge.sh" <<'EOF_DMT3'
#!/usr/bin/env bash
set -u
REPO="$1"; OR="$2"; shift 2
O="${O:-$HOME/orchestrator}"; mkdir -p "$O/logs" "$O/state"
. "$O/worker-terminal.sh"
wt_provision() {
  local repo="$1" rel="$2" br="$3" base="$4"
  git -C "$repo" worktree add -b "$br" "$repo/$rel" "$base" --quiet 2>/dev/null || \
    git -C "$repo" worktree add "$repo/$rel" "$br" --quiet
}
: > "$O/.dispatched-ids"
for N in "$@"; do
  WT="tm-$N"; BR="feat/$N-tm"
  git -C "$REPO" worktree add -b "$BR" "$REPO/.worktrees/$WT" origin/main --quiet
  WT_ABS="$REPO/.worktrees/$WT"
  if wt_spawn "lane-$N" "$WT_ABS" "bash '$O/lane.sh' --repo-dir '$REPO' --repo '$OR' $N '$BR'"; then
    echo "$N" >> "$O/.dispatched-ids"
  fi
  wt_spawn "chain-$N" "$REPO" "CHAIN_CLAIM_COMMIT='x' bash '$O/chain-merge.sh' '$REPO' '$OR' $N '$BR'" || true
done
exit 0
EOF_DMT3
chmod +x "$T9_O/dispatch-merge.sh"

T9_LOG="$TMP/t9.log"; : > "$T9_LOG"
(
  export O="$TMP/t9-mac" O_WORK="$TMP/t9-mac" WT_DIR="$TMP/t9-mac/state" LOG="$T9_LOG"
  mkdir -p "$O/state" "$O/logs"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-t3issue" CRD_CELL_O="$T9_O"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-t3issue 10.238.144.9 vm-t3issue" CAP_ELIGIBLE_CELLS="10.238.144.9 20 6500 cmux"
  unset CRD_SURFACE
  crd_dispatch_issues "$T9_REPO" "org/demo" 101
) > "$TMP/t9.out" 2>&1; T9_RC=$?
T9_LAUNCH="$(cat "$TMP/cells/vm-t3issue/t3-launch.log" 2>/dev/null || true)"
ck "(S9.1) issue batch on a probe-healthy cell launches lane-101 via t3-lane-dispatch.sh with lane.sh's generated brief; chain-101 still spawns headless" \
   "$([ "$T9_RC" -eq 0 ] \
      && qF '--name lane-101' "$T9_LAUNCH" && qF '--branch feat/101-tm' "$T9_LAUNCH" \
      && qF '--brief ' "$T9_LAUNCH" && qF '/logs/prompt-101.txt' "$T9_LAUNCH" \
      && [ ! -f "$TMP/cells/vm-t3issue/tmux-sessions/lane-101.alive" ] \
      && [ ! -e "$T9_O/logs/lane-101.outcome" ] && [ ! -e "$T9_O/logs/lane-101.owner" ] \
      && ! grep -q 'DRY RUN' "$T9_O/logs/lane-101.log" 2>/dev/null \
      && [ -f "$TMP/cells/vm-t3issue/tmux-sessions/chain-101.alive" ] \
      && [ -s "$TMP/cells/vm-t3issue/tmux-sessions/chain-101.cmd" ] \
      && grep -qx '101' "$T9_O/.dispatched-ids" && echo 0 || echo 1)"

# Failed T3 launch falls back to the headless lane in a restored worktree (explicit warning).
: > "$TMP/cells/vm-t3issue/t3-launch.log"
: > "$TMP/cells/vm-t3issue/t3-launch-fail"
(
  export O="$TMP/t9-mac" O_WORK="$TMP/t9-mac" WT_DIR="$TMP/t9-mac/state" LOG="$T9_LOG"
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-t3issue" CRD_CELL_O="$T9_O"
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  export CAP_VM_MAP="pi-cell-t3issue 10.238.144.9 vm-t3issue" CAP_ELIGIBLE_CELLS="10.238.144.9 20 6500 cmux"
  unset CRD_SURFACE
  crd_dispatch_issues "$T9_REPO" "org/demo" 102
) > "$TMP/t9b.out" 2>&1; T9B_RC=$?
rm -f "$TMP/cells/vm-t3issue/t3-launch-fail"
ck "(S9.2) failed T3 issue-lane launch falls back headless with explicit warning (lane-102 alive, worktree restored)" \
   "$([ "$T9B_RC" -eq 0 ] \
      && [ -f "$TMP/cells/vm-t3issue/tmux-sessions/lane-102.alive" ] \
      && [ ! -e "$T9_O/logs/lane-102.outcome" ] && [ ! -e "$T9_O/logs/lane-102.owner" ] \
      && grep -q 'WARNING: lane-102 t3 launch failed; restoring worktree and falling back headless' "$TMP/t9b.out" \
      && [ -d "$T9_REPO/.worktrees/tm-102" ] && echo 0 || echo 1)"

# S10: Linux tmux ENOENT ("error connecting to /tmp/tmux-1000/default (No such file or directory)")
# must be classified as empty/dead (not unknown), preventing leaked remote-cell review slot saturation.
T10_BIN="$TMP/t10-bin"
mkdir -p "$T10_BIN"
cat > "$T10_BIN/tmux" <<'EOF_T10_TMUX'
#!/usr/bin/env bash
echo "error connecting to /tmp/tmux-1000/default (No such file or directory)" >&2
exit 1
EOF_T10_TMUX
chmod +x "$T10_BIN/tmux"
T10_ALIVE_OUT="$(
  FAKE_BIN="$T10_BIN" crd_remote_alive_table "vm-t10" "review-17607 review-17609"
)" ; T10_ALIVE_RC=$?
T10_CLOSE_RC=0
FAKE_BIN="$T10_BIN" crd_remote_close "vm-t10" "review-17607" || T10_CLOSE_RC=$?
ck "(S10.1) crd_remote_alive_table classifies Linux tmux ENOENT as dead (not unknown)" \
   "$([ "$T10_ALIVE_RC" -eq 0 ] \
      && grep -qx 'review-17607	dead' <<<"$T10_ALIVE_OUT" \
      && grep -qx 'review-17609	dead' <<<"$T10_ALIVE_OUT" && echo 0 || echo 1)"
ck "(S10.2) crd_remote_close classifies Linux tmux ENOENT as proven closed" \
   "$([ "$T10_CLOSE_RC" -eq 0 ] && echo 0 || echo 1)"

# ── §11 (#5124): remote attempt receipts, descriptor isolation, bounded recovery ───────────────
echo
echo "── §11 (#5124): remote attempt receipts, descriptor isolation, bounded recovery ──"

setup_cut_cell() {
  local vm="$1" repo_name="${2:-demo}"
  local croot="$TMP/cells/$vm" repo="$TMP/cells/$vm/$repo_name" origin="$TMP/${vm}-origin.git" o="$TMP/cells/$vm/orchestrator"
  setup_fake_cell "$vm" "$repo_name"
  git init --bare -q "$origin"
  (
    cd "$repo" || exit 1
    git init -q -b main
    git config user.email test@example.invalid
    git config user.name test
    printf 'seed\n' > README.md
    git add README.md
    git commit -q -m seed
    git remote add origin "$origin"
    git push -q -u origin main
    git fetch -q origin
  )
  cp "$T9_O/t3-lane-dispatch.sh" "$o/t3-lane-dispatch.sh"
  cp "$T9_O/lane.sh" "$o/lane.sh"
  cat > "$o/worker-terminal.sh" <<'EOF_CUTWT'
wt_spawn() {
  local name="$1" cwd="$2"; shift 2; local cmd="$*"
  if [ -n "${WT_REMOTE_DISPATCH_FN:-}" ] && declare -f "$WT_REMOTE_DISPATCH_FN" >/dev/null 2>&1; then
    "$WT_REMOTE_DISPATCH_FN" "$name" "$cwd" "$cmd"
    return $?
  fi
  printf '%s\n' "$name" >> "$HOME/headless-spawns.log"
  mkdir -p "$HOME/tmux-sessions"
  : > "$HOME/tmux-sessions/$name.alive"
  printf '%s\n' "$cmd" > "$HOME/tmux-sessions/$name.cmd"
  return 0
}
EOF_CUTWT
  cat > "$o/dispatch-merge.sh" <<'EOF_CUTDM'
#!/usr/bin/env bash
set -u
REPO="$1"; OR="$2"; shift 2
O="${O:-$HOME/orchestrator}"; mkdir -p "$O/logs" "$O/state"
. "$O/worker-terminal.sh"
wt_provision() {
  local repo="$1" rel="$2" br="$3" base="$4"
  git -C "$repo" worktree add -b "$br" "$repo/$rel" "$base" --quiet 2>/dev/null || \
    git -C "$repo" worktree add "$repo/$rel" "$br" --quiet
}
: > "$O/.dispatched-ids"
for N in "$@"; do
  if [ -f "$HOME/pre-delay-$N" ]; then
    : > "$HOME/prestarted-$N"
    sleep "$(cat "$HOME/pre-delay-$N")"
  fi
  WT="tm-$N"; BR="feat/$N-tm"
  if [ -f "$HOME/stub-nowt" ]; then
    mkdir -p "$REPO/.worktrees/$WT"
  else
    git -C "$REPO" worktree add -b "$BR" "$REPO/.worktrees/$WT" origin/main --quiet
  fi
  WT_ABS="$REPO/.worktrees/$WT"
  if [ ! -f "$HOME/fail-lane-$N" ] && wt_spawn "lane-$N" "$WT_ABS" "bash '$O/lane.sh' --repo-dir '$REPO' --repo '$OR' $N '$BR'"; then
    echo "$N" >> "$O/.dispatched-ids"
    if [ -f "$HOME/pollute-ids" ]; then echo 999 >> "$O/.dispatched-ids"; fi
  fi
  if [ -f "$HOME/progress-$N" ] && [ -n "${DM_RECEIPT_FILE:-}" ]; then
    python3 - "$DM_RECEIPT_FILE" "$DM_RECEIPT_ATTEMPT" "$DM_RECEIPT_BATCH" "$OR" "$N" "$HOME/stale-$N" <<'PYCUT'
import json, os, sys, tempfile, time
path, attempt, batch_s, repo, n, stale_flag = sys.argv[1:7]
batch = batch_s.split()
idx = batch.index(n)
if os.path.exists(stale_flag):
    attempt = "stale-attempt"
d = {"version": 1, "attempt": attempt, "repo": repo, "batch": batch,
     "stage": "running", "dm_ran": 1, "started": batch[:idx + 1], "dropped": [],
     "writer": "dispatch-merge", "updated_at": int(time.time())}
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".", prefix=".receipt.", suffix=".tmp")
os.fchmod(fd, 0o600)
with os.fdopen(fd, "w") as fh:
    json.dump(d, fh)
    fh.write("\n")
os.replace(tmp, path)
PYCUT
    : > "$HOME/progressed-$N"
  fi
  if [ -f "$HOME/delay-$N" ]; then sleep "$(cat "$HOME/delay-$N")"; fi
  wt_spawn "chain-$N" "$REPO" "CHAIN_CLAIM_COMMIT='x' bash '$O/chain-merge.sh' '$REPO' '$OR' $N '$BR'" || true
done
if [ -f "$HOME/exit-code" ]; then exit "$(cat "$HOME/exit-code")"; fi
exit 0
EOF_CUTDM
  chmod +x "$o/dispatch-merge.sh"
}

FAKE_EXEC_CUT="$TMP/fake-cmux-exec-cut.sh"
cat > "$FAKE_EXEC_CUT" <<'EOF_CUTEXEC'
#!/usr/bin/env bash
vm="$1"; shift
[ "${1:-}" = "--" ] && shift
[ -n "${EXEC_LOG:-}" ] && printf '%s\n' "$vm" >> "$EXEC_LOG"
croot="$CELLS_ROOT/$vm"
[ -n "${VIRT_ROOT:-}" ] && ln -sfn "$croot" "$VIRT_ROOT"
[ -f "$croot/unreachable" ] && exit 255
mode="${CUT_MODE:-none}"
# The surface probe is the first exec on a fresh cell; do not cut its reply.
if [ "${CUT_PROBE_SKIP:-1}" = "1" ] && [ ! -f "$croot/.cut-probe-done" ]; then
  : > "$croot/.cut-probe-done"
  HOME="$croot" PATH="$FAKE_BIN:$PATH" "$@"
  exit $?
fi
if [ -f "$croot/.cut-done" ] || [ "$mode" = none ]; then
  HOME="$croot" PATH="$FAKE_BIN:$PATH" "$@"
  exit $?
fi
: > "$croot/.cut-done"
out="$croot/.cut.out"; rm -f "$out"
HOME="$croot" PATH="$FAKE_BIN:$PATH" "$@" > "$out" 2>&1 &
pid=$!
case "$mode" in
  after_startup)
    wait_file="${CUT_WAIT_FILE:-}"
    i=0
    while [ "$i" -lt 100 ]; do
      if [ -n "$wait_file" ]; then
        [ -f "$wait_file" ] && break
      elif [ -f "$croot/t3-launch.log" ] && [ -s "$croot/t3-launch.log" ]; then
        break
      fi
      i=$((i + 1)); sleep 0.05
    done
    printf 'CRD_DM_RAN=1\n'
    exit 1 ;;
  after_exit)
    wait "$pid" || true
    grep -E '^(CRD_DM_RAN=|CRD_DM_EXIT=)' "$out" 2>/dev/null || true
    exit 0 ;;
  after_result)
    wait "$pid" || true
    grep -v '^CRD_DM_DONE=1$' "$out" 2>/dev/null || true
    exit 0 ;;
  all)
    wait "$pid" || true
    exit 1 ;;
  *)
    wait "$pid" || true
    exit 1 ;;
esac
EOF_CUTEXEC
chmod +x "$FAKE_EXEC_CUT"

export VIRT_ROOT_CUT="$TMP/virt-cut"

# S11.1 drop after headed startup; delayed final receipt recovered on same cell, no fallback
setup_cut_cell "vm-cut-a1"; setup_cut_cell "vm-cut-b1"
printf '1\n' > "$TMP/cells/vm-cut-a1/delay-101"
O11A="$TMP/mac11a"; mkdir -p "$O11A/state" "$O11A/logs"
printf '101\n' > "$O11A/dispatched.txt"; printf 'CLAIM_COMMIT=c101\n' > "$O11A/state/issueclaim-101"
C11A_LOG="$TMP/cut1.exec"; : > "$C11A_LOG"
(
  export O="$O11A" O_WORK="$O11A" WT_DIR="$O11A/state" LOG="$O11A/orch.log"
  export CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11A_LOG" CUT_MODE=after_startup VIRT_ROOT="$VIRT_ROOT_CUT"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=6 CRD_RECEIPT_POLL=1 CRD_RECEIPT_CMD_TIMEOUT=3
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'a 10.0.0.1 vm-cut-a1\nb 10.0.0.2 vm-cut-b1\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a1/demo" "org/demo" 101
) > "$TMP/cut1.out" 2>&1; C11A_RC=$?
ck "(S11.1) drop after headed startup recovers one launch's ID from same-cell receipt with no second cell or fallback" \
   "$([ "$C11A_RC" -eq 0 ] \
      && [ "$(cat "$O11A/.dispatched-ids" 2>/dev/null)" = "101" ] \
      && grep -qx '101' "$O11A/dispatched.txt" && [ -f "$O11A/state/issueclaim-101" ] \
      && [ "$(wc -l < "$TMP/cells/vm-cut-a1/t3-launch.log")" -eq 1 ] \
      && [ ! -s "$TMP/cells/vm-cut-b1/t3-launch.log" ] \
      && [ ! -s "$TMP/cells/vm-cut-b1/headless-spawns.log" ] \
      && [ "$(grep -c 'vm-cut-a1' "$C11A_LOG")" -ge 3 ] \
      && ! grep -q 'vm-cut-b1' "$C11A_LOG" && echo 0 || echo 1)"

# S11.2 reply cut after CRD_DM_EXIT=0 (no IDs/result) still recovers via receipt
setup_cut_cell "vm-cut-a2"; setup_cut_cell "vm-cut-b2"
O11B="$TMP/mac11b"; mkdir -p "$O11B/state" "$O11B/logs"
printf '102\n' > "$O11B/dispatched.txt"; printf 'CLAIM_COMMIT=c102\n' > "$O11B/state/issueclaim-102"
C11B_LOG="$TMP/cut2.exec"; : > "$C11B_LOG"
(
  export O="$O11B" O_WORK="$O11B" WT_DIR="$O11B/state" LOG="$O11B/orch.log"
  export CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11B_LOG" CUT_MODE=after_exit VIRT_ROOT="$VIRT_ROOT_CUT"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'a 10.0.0.1 vm-cut-a2\nb 10.0.0.2 vm-cut-b2\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a2/demo" "org/demo" 102
) > "$TMP/cut2.out" 2>&1; C11B_RC=$?
ck "(S11.2) partial reply through CRD_DM_EXIT=0 recovers IDs, one launch, no failover" \
   "$([ "$C11B_RC" -eq 0 ] \
      && [ "$(cat "$O11B/.dispatched-ids" 2>/dev/null)" = "102" ] \
      && grep -qx '102' "$O11B/dispatched.txt" && [ -f "$O11B/state/issueclaim-102" ] \
      && [ "$(wc -l < "$TMP/cells/vm-cut-a2/t3-launch.log")" -eq 1 ] \
      && [ ! -s "$TMP/cells/vm-cut-b2/t3-launch.log" ] \
      && ! grep -q 'vm-cut-b2' "$C11B_LOG" && echo 0 || echo 1)"

# S11.3 reply cut before any output still recovers successfully started lane
setup_cut_cell "vm-cut-a3"; setup_cut_cell "vm-cut-b3"
O11C="$TMP/mac11c"; mkdir -p "$O11C/state" "$O11C/logs"
printf '103\n' > "$O11C/dispatched.txt"; printf 'CLAIM_COMMIT=c103\n' > "$O11C/state/issueclaim-103"
C11C_LOG="$TMP/cut3.exec"; : > "$C11C_LOG"
(
  export O="$O11C" O_WORK="$O11C" WT_DIR="$O11C/state" LOG="$O11C/orch.log"
  export CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11C_LOG" CUT_MODE=all VIRT_ROOT="$VIRT_ROOT_CUT"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'a 10.0.0.1 vm-cut-a3\nb 10.0.0.2 vm-cut-b3\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a3/demo" "org/demo" 103
) > "$TMP/cut3.out" 2>&1; C11C_RC=$?
ck "(S11.3) blank reply after remote success recovers IDs, one launch, no failover/release" \
   "$([ "$C11C_RC" -eq 0 ] \
      && [ "$(cat "$O11C/.dispatched-ids" 2>/dev/null)" = "103" ] \
      && grep -qx '103' "$O11C/dispatched.txt" && [ -f "$O11C/state/issueclaim-103" ] \
      && [ "$(wc -l < "$TMP/cells/vm-cut-a3/t3-launch.log")" -eq 1 ] \
      && [ ! -s "$TMP/cells/vm-cut-b3/t3-launch.log" ] && echo 0 || echo 1)"

# S11.4 stdin-draining child cannot consume wrapper commands; temp script cleaned
mkdir -p "$TMP/remote-tmp"
C11_STDIN="$(cd "$TMP/cells/vm-cut-a1" && TMPDIR="$TMP/remote-tmp" CRD_CMUX_EXEC="$FAKE_EXEC_CUT" CRD_CELL_REPO_ROOT="$TMP/cells/vm-cut-a1" \
  bash -c '. "$1"; _crd_exec_b64 5 vm-cut-a1 "$(printf "%s\\n" "printf STDIN_BEFORE=1" "bash -c \"cat >/dev/null 2>&1; exit 0\"" "echo STDIN_AFTER=1")"' _ "$CRD" 2>&1)"; C11_STDIN_RC=$?
ck "(S11.4) a child reading stdin cannot consume the rest of the remote script; temp script is removed" \
   "$([ "$C11_STDIN_RC" -eq 0 ] && qF 'STDIN_BEFORE=1' "$C11_STDIN" && qF 'STDIN_AFTER=1' "$C11_STDIN" \
      && [ -z "$(ls -A "$TMP/remote-tmp" 2>/dev/null)" ] && echo 0 || echo 1)"

# S11.5 non-final running receipt timeout preserves claims and records only proven starts
setup_cut_cell "vm-cut-a5"; setup_cut_cell "vm-cut-b5"
touch "$TMP/cells/vm-cut-a5/progress-104"; printf '2\n' > "$TMP/cells/vm-cut-a5/delay-104"
O11E="$TMP/mac11e"; mkdir -p "$O11E/state" "$O11E/logs"
printf '104\n' > "$O11E/dispatched.txt"; printf 'CLAIM_COMMIT=c104\n' > "$O11E/state/issueclaim-104"
C11E_LOG="$TMP/cut5.exec"; : > "$C11E_LOG"
(
  export O="$O11E" O_WORK="$O11E" WT_DIR="$O11E/state" LOG="$O11E/orch.log"
  export CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11E_LOG" CUT_MODE=after_startup VIRT_ROOT="$VIRT_ROOT_CUT"
  export CUT_WAIT_FILE="$TMP/cells/vm-cut-a5/progressed-104"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'a 10.0.0.1 vm-cut-a5\nb 10.0.0.2 vm-cut-b5\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a5/demo" "org/demo" 104
) > "$TMP/cut5.out" 2>&1; C11E_RC=$?
ck "(S11.5) non-final running receipt timeout records proven started ID while keeping claims and refusing failover" \
   "$([ "$C11E_RC" -ne 0 ] \
      && [ "$(cat "$O11E/.dispatched-ids" 2>/dev/null)" = "104" ] \
      && grep -qx '104' "$O11E/dispatched.txt" && [ -f "$O11E/state/issueclaim-104" ] \
      && [ "$(wc -l < "$TMP/cells/vm-cut-a5/t3-launch.log")" -eq 1 ] \
      && [ ! -s "$TMP/cells/vm-cut-b5/t3-launch.log" ] \
      && ! grep -q 'vm-cut-b5' "$C11E_LOG" && echo 0 || echo 1)"
# let the background remote wrapper finish before TMP cleanup
for _i in $(seq 1 50); do
  grep -q '"stage": "final"' "$TMP/cells/vm-cut-a5/orchestrator/state/crd-dispatch-receipts/"*.json 2>/dev/null && break
  sleep 0.1
done

# S11.6 stale/mismatched receipt cannot authorize success or cleanup
setup_cut_cell "vm-cut-a6"; setup_cut_cell "vm-cut-b6"
touch "$TMP/cells/vm-cut-a6/progress-106" "$TMP/cells/vm-cut-a6/stale-106"; printf '1\n' > "$TMP/cells/vm-cut-a6/delay-106"
O11F="$TMP/mac11f"; mkdir -p "$O11F/state" "$O11F/logs"
printf '106\n' > "$O11F/dispatched.txt"; printf 'CLAIM_COMMIT=c106\n' > "$O11F/state/issueclaim-106"
C11F_LOG="$TMP/cut6.exec"; : > "$C11F_LOG"
(
  export O="$O11F" O_WORK="$O11F" WT_DIR="$O11F/state" LOG="$O11F/orch.log"
  export CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11F_LOG" CUT_MODE=after_startup VIRT_ROOT="$VIRT_ROOT_CUT"
  export CUT_WAIT_FILE="$TMP/cells/vm-cut-a6/progressed-106"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'a 10.0.0.1 vm-cut-a6\nb 10.0.0.2 vm-cut-b6\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a6/demo" "org/demo" 106
) > "$TMP/cut6.out" 2>&1; C11F_RC=$?
ck "(S11.6) stale/mismatched receipt is rejected: no success, no release, no failover, claims kept" \
   "$([ "$C11F_RC" -ne 0 ] \
      && [ ! -e "$O11F/.dispatched-ids" ] \
      && grep -qx '106' "$O11F/dispatched.txt" && [ -f "$O11F/state/issueclaim-106" ] \
      && [ ! -s "$TMP/cells/vm-cut-b6/t3-launch.log" ] \
      && ! grep -q 'vm-cut-b6' "$C11F_LOG" \
      && grep -q 'no validated receipt' "$TMP/cut6.out" && echo 0 || echo 1)"
for _i in $(seq 1 50); do
  grep -q '"stage": "final"' "$TMP/cells/vm-cut-a6/orchestrator/state/crd-dispatch-receipts/"*.json 2>/dev/null && break
  sleep 0.1
done

# S11.7 unreachable/blackholed probe deadline is bounded and ambiguous ownership is kept
setup_cut_cell "vm-cut-a7"; setup_cut_cell "vm-cut-b7"
touch "$TMP/cells/vm-cut-a7/unreachable"
O11G="$TMP/mac11g"; mkdir -p "$O11G/state" "$O11G/logs"
printf '107\n' > "$O11G/dispatched.txt"; printf 'CLAIM_COMMIT=c107\n' > "$O11G/state/issueclaim-107"
C11G_LOG="$TMP/cut7.exec"; : > "$C11G_LOG"
(
  export O="$O11G" O_WORK="$O11G" WT_DIR="$O11G/state" LOG="$O11G/orch.log"
  export CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11G_LOG" CUT_MODE=none VIRT_ROOT="$VIRT_ROOT_CUT"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=1 CRD_RECEIPT_POLL=1 CRD_RECEIPT_CMD_TIMEOUT=1
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'a 10.0.0.1 vm-cut-a7\nb 10.0.0.2 vm-cut-b7\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a7/demo" "org/demo" 107
) > "$TMP/cut7.out" 2>&1; C11G_RC=$?
_C11G_N="$(grep -c 'vm-cut-a7' "$C11G_LOG" 2>/dev/null || true)"
ck "(S11.7) unreachable receipt probes respect the deadline (bounded exits), keep claims, and do not fail over" \
   "$([ "$C11G_RC" -ne 0 ] && [ "${_C11G_N:-0}" -ge 2 ] && [ "${_C11G_N:-0}" -le 4 ] \
      && ! grep -q 'vm-cut-b7' "$C11G_LOG" \
      && grep -qx '107' "$O11G/dispatched.txt" && [ -f "$O11G/state/issueclaim-107" ] \
      && [ ! -e "$O11G/.dispatched-ids" ] && echo 0 || echo 1)"

# S11.8 receipt validator rejects mismatched/malformed/contradictory records
C11_VAL_TSV="$TMP/validators.tsv"
python3 - "$C11_VAL_TSV" <<'PYVAL'
import base64, json, sys
p = sys.argv[1]
base = {"version":1,"attempt":"att1","repo":"org/demo","batch":["101","102"],
        "stage":"final","dm_ran":1,"dm_exit":0,"started":["101"],"dropped":["102"],
        "writer":"wrapper","updated_at":1}
def enc(o):
    return base64.b64encode(json.dumps(o,separators=(",",":")).encode()).decode()
cases = [
    ("valid", enc(base)),
    ("wrong-attempt", enc({**base,"attempt":"other"})),
    ("wrong-repo", enc({**base,"repo":"org/other"})),
    ("wrong-batch-order", enc({**base,"batch":["102","101"],"started":[],"dropped":[]})),
    ("pre-exec-ran1", enc({**base,"stage":"pre-exec","dm_ran":1,"dm_exit":None,"started":[],"dropped":[]})),
    ("final-ran0-started", enc({**base,"dm_ran":0,"dm_exit":97,"started":["101"],"dropped":[]})),
    ("final-ran2", enc({**base,"dm_ran":2})),
    ("terminal-with-started", enc({**base,"dm_exit":72})),
    ("overlap-started-dropped", enc({**base,"started":["101"],"dropped":["101"]})),
    ("unordered-started", enc({**base,"batch":["101","102","103"],"started":["103","101"],"dropped":[]})),
    ("bad-writer", enc({**base,"writer":"other"})),
    ("missing-exit", enc({k:v for k,v in base.items() if k!="dm_exit"})),
    ("allowed-unknown-exit", enc({**base,"dm_exit":7})),
]
with open(p,"w") as fh:
    for name, b64 in cases:
        fh.write(name + "\t" + b64 + "\n")
fh = open(p,"a")
fh.write("corrupt-b64\t!!!notbase64\n")
fh.write("corrupt-json\t" + base64.b64encode(b"{not json").decode() + "\n")
fh.close()
PYVAL
while IFS=$'\t' read -r _vname _vb64 <&3; do
  if [ "$_vname" = "valid" ]; then
    _crd_parse_dispatch_result att1 org/demo "101 102" "$_vb64"; _vrc=$?
    ck "(S11.8) validator accepts a valid final receipt" "$([ "$_vrc" -eq 0 ] && [ "$CRD_R_STAGE" = final ] && [ "$CRD_R_STARTED" = 101 ] && [ "$CRD_R_DROPPED" = 102 ] && echo 0 || echo 1)"
  elif [ "$_vname" = "allowed-unknown-exit" ]; then
    _crd_parse_dispatch_result att1 org/demo "101 102" "$_vb64"; _vrc=$?
    ck "(S11.8) validator accepts an unknown final exit with valid started/dropped sets" "$([ "$_vrc" -eq 0 ] && [ "$CRD_R_EXIT" = 7 ] && [ "$CRD_R_STARTED" = 101 ] && echo 0 || echo 1)"
  else
    _crd_parse_dispatch_result att1 org/demo "101 102" "$_vb64"; _vrc=$?
    ck "(S11.8) validator rejects $_vname" "$([ "$_vrc" -ne 0 ] && echo 0 || echo 1)"
  fi
done 3< "$C11_VAL_TSV"

# S11.9 real dispatch-merge writes attempt progress immediately before each chain spawn
RIG11="$TMP/dmrig11"; mkdir -p "$RIG11/o/logs" "$RIG11/o/state" "$RIG11/home" "$RIG11/repo"
cp "$HERE/dispatch-merge.sh" "$RIG11/dispatch-merge.sh"
cat > "$RIG11/repo-target.sh" <<'EOF_RTSTUB'
repo_target_assert() { echo "[repo-target] stub ok"; return 0; }
repo_target_branch_assert() { echo "[repo-target] stub branch ok"; return 0; }
EOF_RTSTUB
cat > "$RIG11/wt-lifecycle.sh" <<'EOF_WTSTUB'
wt_provision() { WT_RESULT="created stub"; return 0; }
wt_reap_if_empty() { WT_RESULT="reaped stub"; return 0; }
EOF_WTSTUB
cat > "$RIG11/o/worker-terminal.sh" <<'EOF_WTTERMSTUB'
wt_launcher() { printf 'stub'; }
wt_launcher_why() { printf 'stub'; }
wt_alive() { return 1; }
wt_close() { return 0; }
wt_count() { printf '0'; }
wt_spawn() {
  local name="$1" cwd="$2"; shift 2
  case "$name" in
    lane-*)
      [ -f "$HOME/fail-${name#lane-}" ] && return 1
      printf '%s\n' "$name" >> "$HOME/spawn.log"
      return 0 ;;
    chain-*)
      printf '%s\n' "$name" >> "$HOME/spawn.log"
      if [ -n "${DM_RECEIPT_FILE:-}" ] && [ -f "$DM_RECEIPT_FILE" ]; then
        cp "$DM_RECEIPT_FILE" "$HOME/progress-${name#chain-}.json"
      fi
      return 0 ;;
  esac
  return 0
}
EOF_WTTERMSTUB
cat > "$RIG11/o/claims.sh" <<'EOF_CLSTUB'
claim_issue_record_commit() { printf 'gen-stub'; return 0; }
claim_issue_release_record() { return 0; }
EOF_CLSTUB
touch "$RIG11/home/fail-203"
RIG11_REC="$TMP/dmrig11/receipt.json"
(
  cd "$RIG11" && HOME="$RIG11/home" O="$RIG11/o" O_WORK="$RIG11/o" \
    DM_RECEIPT_FILE="$RIG11_REC" DM_RECEIPT_ATTEMPT=att-real1 DM_RECEIPT_BATCH="201 202 203" DM_STAGGER_SECONDS=0 \
    bash "$RIG11/dispatch-merge.sh" "$RIG11/repo" "org/demo" 201 202 203
) > "$RIG11/out" 2>&1; C11R_RC=$?
C11R_FAST="$([ -f "$RIG11_REC" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["stage"], d["dm_ran"], d["writer"], " ".join(d["started"]))' "$RIG11_REC" 2>/dev/null || true)"
C11R_CHAIN201="$([ -f "$RIG11/home/progress-201.json" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["stage"], d["dm_ran"], d["writer"], " ".join(d["started"]))' "$RIG11/home/progress-201.json" 2>/dev/null || true)"
C11R_CHAIN202="$([ -f "$RIG11/home/progress-202.json" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["stage"], d["dm_ran"], d["writer"], " ".join(d["started"]))' "$RIG11/home/progress-202.json" 2>/dev/null || true)"
C11R_CHAIN203="$([ -f "$RIG11/home/progress-203.json" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["stage"], d["dm_ran"], d["writer"], " ".join(d["started"]))' "$RIG11/home/progress-203.json" 2>/dev/null || true)"
ck "(S11.9) real dispatch-merge persists running progress at each successful lane spawn before its chain spawn (failed lane excluded)" \
   "$([ "$C11R_RC" -eq 0 ] \
      && [ "$C11R_FAST" = "running 1 dispatch-merge 201 202" ] \
      && [ "$C11R_CHAIN201" = "running 1 dispatch-merge 201" ] \
      && [ "$C11R_CHAIN202" = "running 1 dispatch-merge 201 202" ] \
      && [ "$C11R_CHAIN203" = "running 1 dispatch-merge 201 202" ] \
      && [ "$(cat "$RIG11/o/.dispatched-ids" 2>/dev/null | tr '\n' ' ')" = "201 202 " ] \
      && echo 0 || echo 1)"
# S11.9b: a dispatch-merge with zero successful lane spawns still owns an empty progress receipt
RIG11B="$TMP/dmrig11b"; cp -a "$RIG11" "$RIG11B"
rm -f "$RIG11B/home/"* "$RIG11B/o/.dispatched-ids" "$RIG11B/receipt.json"
mkdir -p "$RIG11B/home"; touch "$RIG11B/home/fail-204"
RIG11B_REC="$RIG11B/receipt.json"
(
  cd "$RIG11B" && HOME="$RIG11B/home" O="$RIG11B/o" O_WORK="$RIG11B/o" \
    DM_RECEIPT_FILE="$RIG11B_REC" DM_RECEIPT_ATTEMPT=att-real2 DM_RECEIPT_BATCH="204" DM_STAGGER_SECONDS=0 \
    bash "$RIG11B/dispatch-merge.sh" "$RIG11B/repo" "org/demo" 204
) > "$RIG11B/out" 2>&1; C11RB_RC=$?
C11RB_STATE="$([ -f "$RIG11B_REC" ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["stage"], d["dm_ran"], d["writer"], len(d["started"]))' "$RIG11B_REC" 2>/dev/null || true)"
ck "(S11.9b) real dispatch-merge with zero successful lane spawns writes dispatch-merge-owned empty progress" \
   "$([ "$C11RB_RC" -eq 0 ] && [ "$C11RB_STATE" = "running 1 dispatch-merge 0" ] && echo 0 || echo 1)"

# S11.10 concurrent attempts on one cell keep separate receipt files and IDs
setup_cut_cell "vm-cut-a10"
touch "$TMP/cells/vm-cut-a10/stub-nowt" "$TMP/cells/vm-cut-a10/progress-108" "$TMP/cells/vm-cut-a10/progress-109" "$TMP/cells/vm-cut-a10/pollute-ids"
printf '1\n' > "$TMP/cells/vm-cut-a10/delay-108"; printf '1\n' > "$TMP/cells/vm-cut-a10/delay-109"
O11H1="$TMP/mac11h1"; O11H2="$TMP/mac11h2"
for _ho in "$O11H1" "$O11H2"; do mkdir -p "$_ho/state" "$_ho/logs"; done
printf '108\n' > "$O11H1/dispatched.txt"; printf 'CLAIM_COMMIT=c108\n' > "$O11H1/state/issueclaim-108"
printf '109\n' > "$O11H2/dispatched.txt"; printf 'CLAIM_COMMIT=c109\n' > "$O11H2/state/issueclaim-109"
C11H_REPO="$TMP/cells/vm-cut-a10/demo"
(
  export O="$O11H1" O_WORK="$O11H1" WT_DIR="$O11H1/state" LOG="$O11H1/orch.log"
  export CRD_SURFACE=headless CRD_CMUX_EXEC="$FAKE_EXEC_CUT" CUT_MODE=none
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cut-a10" CRD_CELL_O="$TMP/cells/vm-cut-a10/orchestrator"
  export CRD_RECEIPT_TIMEOUT=2 CRD_RECEIPT_POLL=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1 CAP_VM_MAP="c 10.0.0.1 vm-cut-a10" CAP_ELIGIBLE_CELLS="10.0.0.1 10 9000 cmux"
  crd_dispatch_issues "$C11H_REPO" "org/demo" 108
) > "$TMP/cut10a.out" 2>&1 & C11H_P1=$!
(
  export O="$O11H2" O_WORK="$O11H2" WT_DIR="$O11H2/state" LOG="$O11H2/orch.log"
  export CRD_SURFACE=headless CRD_CMUX_EXEC="$FAKE_EXEC_CUT" CUT_MODE=none
  export CRD_CELL_REPO_ROOT="$TMP/cells/vm-cut-a10" CRD_CELL_O="$TMP/cells/vm-cut-a10/orchestrator"
  export CRD_RECEIPT_TIMEOUT=2 CRD_RECEIPT_POLL=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1 CAP_VM_MAP="c 10.0.0.1 vm-cut-a10" CAP_ELIGIBLE_CELLS="10.0.0.1 10 9000 cmux"
  crd_dispatch_issues "$C11H_REPO" "org/demo" 109
) > "$TMP/cut10b.out" 2>&1 & C11H_P2=$!
wait "$C11H_P1"; C11H_RC1=$?
wait "$C11H_P2"; C11H_RC2=$?
C11H_FILES="$(ls "$TMP/cells/vm-cut-a10/orchestrator/state/crd-dispatch-receipts/"*.json 2>/dev/null | wc -l | tr -d ' ')"
C11H_UNIQ="$(python3 - "$TMP/cells/vm-cut-a10/orchestrator/state/crd-dispatch-receipts" <<'PYCONC'
import glob, json, os, sys
d = sys.argv[1]
seen = {}
for p in glob.glob(os.path.join(d, "*.json")):
    o = json.load(open(p))
    if o.get("stage") == "final" and o.get("dm_ran") == 1:
        seen[o.get("attempt")] = " ".join(o.get("started", []))
print(len(seen), " ".join(sorted(seen.values())))
PYCONC
)"
ck "(S11.10) concurrent attempts on one cell keep distinct final receipts and each records only its own started ID" \
   "$([ "$C11H_RC1" -eq 0 ] && [ "$C11H_RC2" -eq 0 ] \
      && [ "$(cat "$O11H1/.dispatched-ids" 2>/dev/null)" = "108" ] \
      && [ "$(cat "$O11H2/.dispatched-ids" 2>/dev/null)" = "109" ] \
      && [ "$C11H_FILES" = "2" ] && [ "$C11H_UNIQ" = "2 108 109" ] \
      && [ "$(grep -cx 'lane-108' "$TMP/cells/vm-cut-a10/headless-spawns.log")" -eq 1 ] \
      && [ "$(grep -cx 'lane-109' "$TMP/cells/vm-cut-a10/headless-spawns.log")" -eq 1 ] \
      && [ -f "$O11H1/state/issueclaim-108" ] && [ -f "$O11H2/state/issueclaim-109" ] && echo 0 || echo 1)"

# S11.11 a result line without the final confirmation marker is re-read from the receipt
setup_cut_cell "vm-cut-a11"
O11K="$TMP/mac11k"; mkdir -p "$O11K/state" "$O11K/logs"
printf '110\n' > "$O11K/dispatched.txt"; printf 'CLAIM_COMMIT=c110\n' > "$O11K/state/issueclaim-110"
C11K_LOG="$TMP/cut11.exec"; : > "$C11K_LOG"
(
  export O="$O11K" O_WORK="$O11K" WT_DIR="$O11K/state" LOG="$O11K/orch.log"
  export CRD_SURFACE=headless CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11K_LOG" CUT_MODE=after_result CUT_PROBE_SKIP=0 VIRT_ROOT="$VIRT_ROOT_CUT"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="c 10.0.0.1 vm-cut-a11"; CAP_ELIGIBLE_CELLS="10.0.0.1 10 9000 cmux"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a11/demo" "org/demo" 110
) > "$TMP/cut11.out" 2>&1; C11K_RC=$?
ck "(S11.11) reply missing CRD_DM_DONE=1 is not trusted; controller re-reads final receipt and succeeds once" \
   "$([ "$C11K_RC" -eq 0 ] && [ "$(cat "$O11K/.dispatched-ids" 2>/dev/null)" = "110" ] \
      && [ "$(grep -c 'vm-cut-a11' "$C11K_LOG")" -eq 2 ] \
      && [ "$(wc -l < "$TMP/cells/vm-cut-a11/headless-spawns.log")" -eq 2 ] && echo 0 || echo 1)"

# S11.12 unknown final exit publishes proven starts, keeps claims/rows, returns nonzero
setup_cut_cell "vm-cut-a12"; setup_cut_cell "vm-cut-b12"
printf '7\n' > "$TMP/cells/vm-cut-a12/exit-code"
O11L="$TMP/mac11l"; mkdir -p "$O11L/state" "$O11L/logs"
printf '111\n' > "$O11L/dispatched.txt"; printf 'CLAIM_COMMIT=c111\n' > "$O11L/state/issueclaim-111"
C11L_LOG="$TMP/cut12.exec"; : > "$C11L_LOG"
(
  export O="$O11L" O_WORK="$O11L" WT_DIR="$O11L/state" LOG="$O11L/orch.log"
  export CRD_SURFACE=headless CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11L_LOG" CUT_MODE=none CUT_PROBE_SKIP=0 VIRT_ROOT="$VIRT_ROOT_CUT"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'a 10.0.0.1 vm-cut-a12\nb 10.0.0.2 vm-cut-b12\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a12/demo" "org/demo" 111
) > "$TMP/cut12.out" 2>&1; C11L_RC=$?
ck "(S11.12) unknown final exit publishes proven started ID, keeps claims/rows, and returns nonzero without failover" \
   "$([ "$C11L_RC" -eq 7 ] && [ "$(cat "$O11L/.dispatched-ids" 2>/dev/null)" = "111" ] \
      && grep -qx '111' "$O11L/dispatched.txt" && [ -f "$O11L/state/issueclaim-111" ] \
      && [ "$(grep -cx 'lane-111' "$TMP/cells/vm-cut-a12/headless-spawns.log")" -eq 1 ] \
      && [ ! -s "$TMP/cells/vm-cut-b12/headless-spawns.log" ] && echo 0 || echo 1)"

# S11.13 proven-empty final exit 0 publishes an empty .dispatched-ids
setup_cut_cell "vm-cut-a13"
touch "$TMP/cells/vm-cut-a13/fail-lane-112"
O11M="$TMP/mac11m"; mkdir -p "$O11M/state" "$O11M/logs"
printf '112\n' > "$O11M/dispatched.txt"; printf 'CLAIM_COMMIT=c112\n' > "$O11M/state/issueclaim-112"
C11M_LOG="$TMP/cut13.exec"; : > "$C11M_LOG"
(
  export O="$O11M" O_WORK="$O11M" WT_DIR="$O11M/state" LOG="$O11M/orch.log"
  export CRD_SURFACE=headless CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11M_LOG" CUT_MODE=none CUT_PROBE_SKIP=0 VIRT_ROOT="$VIRT_ROOT_CUT"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="c 10.0.0.1 vm-cut-a13"; CAP_ELIGIBLE_CELLS="10.0.0.1 10 9000 cmux"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a13/demo" "org/demo" 112
) > "$TMP/cut13.out" 2>&1; C11M_RC=$?
ck "(S11.13) proven-empty final exit 0 publishes an empty .dispatched-ids file" \
   "$([ "$C11M_RC" -eq 0 ] && [ -f "$O11M/.dispatched-ids" ] && [ ! -s "$O11M/.dispatched-ids" ] \
      && grep -qx '112' "$O11M/dispatched.txt" && [ -f "$O11M/state/issueclaim-112" ] && echo 0 || echo 1)"

# S11.14 non-final running empty timeout never publishes a proven-empty .dispatched-ids
setup_cut_cell "vm-cut-a14"; setup_cut_cell "vm-cut-b14"
printf '2\n' > "$TMP/cells/vm-cut-a14/pre-delay-113"
O11N="$TMP/mac11n"; mkdir -p "$O11N/state" "$O11N/logs"
printf '113\n' > "$O11N/dispatched.txt"; printf 'CLAIM_COMMIT=c113\n' > "$O11N/state/issueclaim-113"
C11N_LOG="$TMP/cut14.exec"; : > "$C11N_LOG"
(
  export O="$O11N" O_WORK="$O11N" WT_DIR="$O11N/state" LOG="$O11N/orch.log"
  export CRD_SURFACE=headless CRD_CMUX_EXEC="$FAKE_EXEC_CUT" EXEC_LOG="$C11N_LOG" CUT_MODE=after_startup CUT_PROBE_SKIP=0 VIRT_ROOT="$VIRT_ROOT_CUT"
  export CUT_WAIT_FILE="$TMP/cells/vm-cut-a14/prestarted-113"
  export CRD_CELL_REPO_ROOT="$VIRT_ROOT_CUT" CRD_CELL_O="$VIRT_ROOT_CUT/orchestrator"
  export CRD_RECEIPT_TIMEOUT=0 CRD_RECEIPT_CMD_TIMEOUT=2
  export CAP_CELL_FIRST=1 CRD_ACTIVE=1
  CAP_VM_MAP="$(printf 'a 10.0.0.1 vm-cut-a14\nb 10.0.0.2 vm-cut-b14\n')"
  CAP_ELIGIBLE_CELLS="$(printf '10.0.0.1 10 9000 cmux\n10.0.0.2 20 9000 cmux\n')"
  export CAP_VM_MAP CAP_ELIGIBLE_CELLS
  crd_dispatch_issues "$TMP/cells/vm-cut-a14/demo" "org/demo" 113
) > "$TMP/cut14.out" 2>&1; C11N_RC=$?
ck "(S11.14) non-final running empty receipt timeout returns nonzero, publishes no .dispatched-ids, keeps claims/rows, no failover" \
   "$([ "$C11N_RC" -ne 0 ] && [ ! -e "$O11N/.dispatched-ids" ] \
      && grep -qx '113' "$O11N/dispatched.txt" && [ -f "$O11N/state/issueclaim-113" ] \
      && [ ! -s "$TMP/cells/vm-cut-b14/headless-spawns.log" ] \
      && ! grep -q 'vm-cut-b14' "$C11N_LOG" && echo 0 || echo 1)"
for _i in $(seq 1 50); do
  grep -q '"stage": "final"' "$TMP/cells/vm-cut-a14/orchestrator/state/crd-dispatch-receipts/"*.json 2>/dev/null && break
  sleep 0.1
done

echo
echo "───────────────────────────────────────────────────────────────────────────────"
echo "  passed: $PASS   failed: $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
