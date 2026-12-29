#!/usr/bin/env bash
# nonblocking-dispatch.test.sh — a dispatch that lands its files but starts no lane must FAIL LOUDLY.
#
# ⛔ THE DEFECT (measured on pi-cell-1, 2026-10-31). The dispatcher printed
#     launched <name> pid=<n> branch=<b> cap=3000s
# for a lane that never existed: the brief and launcher files were written, a transport round-trip
# timed out at `chmod +x`, and `ps` on the box showed 0 `pi` processes while a beat reported
# "dispatched". The exit status was 0 in both cases — a dispatch and a non-dispatch were
# indistinguishable to every caller.
#
# Every assertion here is BEHAVIOURAL: the REAL shipped script runs against a stubbed `$O`
# (`spawn-gate.sh` provides `run_agent`, `brief-gate.sh` admits), so the arms drive the launch path
# itself rather than grepping it.
#
#   T1  the worker exits immediately (a refusal / a `pi` that cannot start) → NOT STARTED + rc 75
#   T2  the worker stays alive                                          → launched + rc 0
#   T3  T1's failure NAMES the cell-side state (pid, log, bytes, last log line)
#   T4  no dispatch-log row is written for a failed launch (a row is a claim a lane started)
#   T5  the successful path still writes its row (the assertion must not eat the record)
#
# Hermetic: no network, no gh, no pi. Run: bash nonblocking-dispatch.test.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
DISPATCH="$HERE/nonblocking-dispatch.sh"
# Clear Git's repository-local selectors before any fixture Git action (git githooks guidance).
if ! _git_local_env="$(git rev-parse --local-env-vars 2>/dev/null)" || [ -z "$_git_local_env" ]; then
  echo "❌ cannot enumerate Git repository selectors" >&2
  exit 1
fi
unset $_git_local_env
unset _git_local_env
TMP="$(mktemp -d "${TMPDIR:-/tmp}/nonblocking-dispatch-test.XXXXXX")"
mkdir -p "$TMP/home" "$TMP/tmp"
HOME="$TMP/home"; TMPDIR="$TMP/tmp"; export HOME TMPDIR
# Isolate the suite from the caller's controller/harness env: the product legitimately prefers
# O_WORK over O, so a fixture that sets only O would otherwise execute the caller's live harness.
for _v in $(compgen -e 2>/dev/null | grep -E '^(GIT_|O_WORK$|ENV_FILE$|RECV_HARNESS_DIR$|AGENT_INFRA_PATH$|CELL_HOME$|REPO$|CLAIM_REPO$|WORKTREE$|GH_REPO$|LANE_REGISTRY_REPO$|HARNESS_REPO$|BRIEF_GATE_CALLER$)' 2>/dev/null || true); do
  unset "$_v"
done
# A competing temporary controller that would be selected if any fixture invocation inherited O_WORK.
COMPETING_CONTROLLER="$TMP/competing-controller"
mkdir -p "$COMPETING_CONTROLLER"
cat > "$COMPETING_CONTROLLER/spawn-gate.sh" <<EOF
printf 'SELECTED\\n' > "$COMPETING_CONTROLLER/marker"
echo "[competing-controller] selected" >&2
exit 78
EOF
O_WORK="$COMPETING_CONTROLLER"; export O_WORK
PIDS=()
cleanup() {
  local p
  for p in ${PIDS[@]+"${PIDS[@]}"}; do kill -9 "$p" 2>/dev/null; done
  rm -rf "$TMP"
}
trap cleanup EXIT
PASS=0; FAIL=0
ok()  { echo "  ✅ $1"; PASS=$((PASS+1)); }
bad() { echo "  ❌ $1"; FAIL=$((FAIL+1)); }

[ -f "$DISPATCH" ] || { echo "❌ no dispatcher at $DISPATCH"; exit 1; }
command -v git >/dev/null || { echo "❌ git required"; exit 1; }

WT="$TMP/wt"; mkdir -p "$WT"
git -C "$WT" init -q 2>/dev/null || { echo "❌ cannot init a fixture worktree"; exit 1; }
git -C "$WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init 2>/dev/null

# Run the dispatcher against ONE fixture root, scrubbing inherited controller settings.
run_dispatch() { # <O> <settle> <args…>
  local _o="$1" _settle="$2"; shift 2
  env -u ENV_FILE -u RECV_HARNESS_DIR -u AGENT_INFRA_PATH -u CELL_HOME \
      -u REPO -u CLAIM_REPO -u WORKTREE -u GH_REPO \
      -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE \
      HOME="$HOME" TMPDIR="$TMPDIR" O="$_o" O_WORK="$_o" NB_START_SETTLE="$_settle" \
      bash "$DISPATCH" "$@"
}

ledger_rows() { # <path> → row count; absent=0, existing-unreadable=UNREADABLE
  local p="$1" n
  [ -e "$p" ] || { printf '0'; return 0; }
  [ -f "$p" ] && [ -r "$p" ] || { printf 'UNREADABLE'; return 0; }
  n="$(wc -l < "$p" 2>/dev/null | tr -d ' ')" || n=""
  case "$n" in ''|*[!0-9]*) printf 'UNREADABLE' ;; *) printf '%s' "$n" ;; esac
  return 0
}

# ── the stub $O: the SHIPPED script's own resolvers find these first ──────────────────────────────
mkO() { # mkO <dir> <run_agent-body>
  local o="$1" body="$2"
  mkdir -p "$o"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$o/brief-gate.sh"
  printf '#!/usr/bin/env bash\ncase "$1" in --section) echo "RESEARCH FIRST: INTERNAL: stub" ;; esac\nexit 0\n' > "$o/reviewer-preflight.sh"
  printf '%s\n' \
    'brief_gate_lib() { printf "%s/brief-gate.sh" "$O"; }' \
    'brief_gate_run() { return 0; }' \
    'brief_gate_role() { printf worker; }' \
    "run_agent() { $body; }" > "$o/spawn-gate.sh"
  printf '%s\n' 'apply_gate_policy() { GP_MODE=bypassed; }' > "$o/gate-policy.sh"
}

BRIEF="$TMP/brief.md"; printf 'do the thing\n' > "$BRIEF"

echo "T1 — a worker that exits immediately is NOT a dispatch"
O1="$TMP/o1"; mkO "$O1" 'echo "[stub] refusing to start" >> "$2"; return 1'
out1="$(run_dispatch "$O1" 4 t1 "$WT" "$BRIEF" 30 2>&1)"; rc1=$?
if [ "$rc1" = 75 ]; then ok "exit 75 on a launch that started nothing (got $rc1)"; else bad "expected exit 75, got $rc1: $out1"; fi
case "$out1" in *"launched t1"*) bad "still printed the false success 'launched t1'";; *) ok "no 'launched' line for a dead worker";; esac
case "$out1" in *"FAILED EARLY"*) ok "says FAILED EARLY (started then died, rc=1)";; *) bad "does not say FAILED EARLY: $out1";; esac
case "$out1" in *"NOT STARTED"*) bad "calls a worker that RAN 'NOT STARTED' (the re-dispatch trap)";; *) ok "does not claim 'nothing started' about a worker that exited";; esac

echo "T1b — a proxy that vanishes with NO exit status is NOT STARTED"
O1B="$TMP/o1b"; mkO "$O1B" 'exec true'
out1b="$(run_dispatch "$O1B" 4 t1b "$WT" "$BRIEF" 30 2>&1)"; rc1b=$?
if [ "$rc1b" = 75 ]; then ok "exit 75 when the worker vanished without an rc (got $rc1b)"; else bad "expected exit 75, got $rc1b: $out1b"; fi
case "$out1b" in *"NOT STARTED"*) ok "says NOT STARTED when nothing can be run at all";; *) bad "does not say NOT STARTED: $out1b";; esac

echo "T6 — a worker that STARTS AND FINISHES cleanly is not a failed launch (review P1)"
O6="$TMP/o6"; mkO "$O6" 'echo "[stub] lane ran and finished" >> "$2"; return 0'
out6="$(run_dispatch "$O6" 3 t6 "$WT" "$BRIEF" 30 2>&1)"; rc6=$?
if [ "$rc6" = 0 ]; then ok "exit 0 for a clean early finish"; else bad "a completed worker must not fail the dispatch (rc=$rc6: $out6)"; fi
case "$out6" in *"finished early"*) ok "names the early finish";; *) bad "does not name the early finish: $out6";; esac
case "$out6" in *"NOT STARTED"*) bad "reported a worker that RAN as NOT STARTED";; *) ok "does not misreport it as never-started";; esac
rows6="$(ledger_rows "$O6/bg/dispatch-log.tsv")"
case "$rows6" in UNREADABLE) bad "the existing dispatch ledger is unreadable (not an empty ledger)" ;; *[!0-9]*|'') bad "dispatch ledger row count is malformed: '$rows6'" ;; *) if [ "$rows6" -ge 1 ]; then ok "records the row (the work happened)"; else bad "no dispatch-log row for a completed worker"; fi ;; esac

echo "T7 — rc=0 with an EMPTY log is still not a dispatch (round-2 review, P1)"
O7="$TMP/o7"; mkO "$O7" 'return 0'
out7="$(run_dispatch "$O7" 2 t7 "$WT" "$BRIEF" 30 2>&1)"; rc7=$?
if [ "$rc7" = 75 ]; then ok "exit 75 when the worker returned 0 and wrote nothing"; else bad "expected 75, got $rc7: $out7"; fi
case "$out7" in *"NOT STARTED"*) ok "says NOT STARTED for a silent rc=0";; *) bad "does not say NOT STARTED: $out7";; esac
rows7="$(ledger_rows "$O7/bg/dispatch-log.tsv")"
case "$rows7" in 0) ok "no dispatch-log row minted" ;; UNREADABLE) bad "the existing dispatch ledger is unreadable (not an empty ledger)" ;; *) bad "$rows7 row(s) minted for a silent rc=0" ;; esac

echo "T3 — the failure names the CELL-SIDE state"
for needle in "pid=" "rc=" "log=" "bytes" "last log line"; do
  case "$out1" in *"$needle"*) ok "names $needle";; *) bad "failure does not name $needle: $out1";; esac
done
case "$out1" in *"refusing to start"*) ok "quotes the worker's own last log line";; *) bad "does not surface the worker's log: $out1";; esac

echo "T4 — a failed launch writes NO dispatch-log row"
rows1="$(ledger_rows "$O1/bg/dispatch-log.tsv")"
case "$rows1" in 0) ok "0 rows recorded for the failed launch" ;; UNREADABLE) bad "the existing dispatch ledger is unreadable (not an empty ledger)" ;; *) bad "$rows1 row(s) recorded for a launch that started nothing" ;; esac

echo "T2 — a worker that stays alive IS a dispatch"
O2="$TMP/o2"; mkO "$O2" 'echo "[stub] lane up" >> "$2"; sleep 60'
out2="$(run_dispatch "$O2" 4 t2 "$WT" "$BRIEF" 30 2>&1)"; rc2=$?
# reap the fixture worker first, so the suite cannot leak it (fixture-hermetic.sh's rule)
pid2="$(cat "$O2/bg/t2.pid" 2>/dev/null || echo)"
[ -n "$pid2" ] && PIDS+=("$pid2")
if [ "$rc2" = 0 ]; then ok "exit 0 for a live worker"; else bad "expected exit 0, got $rc2: $out2"; fi
case "$out2" in *"launched t2"*) ok "prints 'launched t2'";; *) bad "missing 'launched' line: $out2";; esac
if [ -n "$pid2" ] && kill -0 "$pid2" 2>/dev/null; then ok "the asserted pid is a LIVE process (pid=$pid2)"; else bad "pid '$pid2' is not alive after a claimed launch"; fi

echo "T5 — the successful path still records its dispatch"
rows2="$(ledger_rows "$O2/bg/dispatch-log.tsv")"
case "$rows2" in UNREADABLE) bad "the existing dispatch ledger is unreadable (not an empty ledger)" ;; *[!0-9]*|'') bad "dispatch ledger row count is malformed: '$rows2'" ;; *) if [ "$rows2" -ge 1 ]; then ok "dispatch-log row written for the live launch"; else bad "no dispatch-log row for a live launch"; fi ;; esac

echo "T8 — TERM teardown records .end (signal=TERM) before .rc while HUP stays ignored (#2833 Track 1)"
O8="$TMP/o8"; mkO "$O8" 'echo "[stub] lane up" >> "$2"; sleep 60 & sp=$!; wait "$sp"'
out8="$(run_dispatch "$O8" 4 t8 "$WT" "$BRIEF" 30 2>&1)"; rc8=$?
pid8="$(cat "$O8/bg/t8.pid" 2>/dev/null || echo)"
[ -n "$pid8" ] && PIDS+=("$pid8")
if [ "$rc8" = 0 ] && [ -n "$pid8" ]; then
  kill -HUP "$pid8" 2>/dev/null || true
  sleep 0.3
  if kill -0 "$pid8" 2>/dev/null; then ok "HUP ignored: worker survives SIGHUP (trap '' HUP preserved)"; else bad "worker died on SIGHUP"; fi
  kill -TERM "$pid8" 2>/dev/null || true
  for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -s "$O8/bg/t8.rc" ] && break
    sleep 0.1
  done
  rc8_val="$(cat "$O8/bg/t8.rc" 2>/dev/null || echo)"
  end8="$(cat "$O8/bg/t8.end" 2>/dev/null || echo)"
  st8="$(run_dispatch "$O8" 4 --status t8 2>&1)"
  if [ "$rc8_val" = "143" ]; then ok "TERM recorded .rc=143"; else bad "expected .rc=143, got '$rc8_val'"; fi
  case "$end8" in *"signal=TERM"*) ok "TERM recorded signal=TERM in .end";; *) bad ".end missing signal=TERM: $end8";; esac
  case "$st8" in *"end: signal=TERM"*) ok "--status surfaces end: signal=TERM even when tree/rescue empty";; *) bad "--status missing signal=TERM: $st8";; esac
else
  bad "T8 worker failed to start (rc=$rc8 pid=$pid8): $out8"
fi

# ── R1/R2 (#4152): both reads and the worker measure the selected worktree ─────────────────────
# Two disposable origins with the SAME issue number. A keyed absence claim only fits the worktree
# whose origin holds no matching refs/wip/*. The shipped brief-gate.sh and the shipped brief_gate_run
# (sourced from spawn-gate.sh; only run_agent is a harmless stand-in) judge the brief twice.
echo "R1/R2 — repository binding across both checks and the worker"
R="$TMP/r4152"; mkdir -p "$R" "$R/bin" "$R/home" "$R/caller" "$R/o/bg"
REAL_GIT="$(command -v git)"
ln -s "$(cd "$HERE/../lib" && pwd)" "$R/lib" 2>/dev/null || true
mk_repo() { # <name>
  local n="$1" b="$R/$1"
  git init -q --bare "$b-origin.git" || return 1
  git -C "$b-origin.git" symbolic-ref HEAD refs/heads/main 2>/dev/null || true
  git init -q "$b-seed" || return 1
  git -C "$b-seed" checkout -q -b main 2>/dev/null || true
  git -C "$b-seed" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "init $n" || return 1
  git -C "$b-seed" remote add origin "$b-origin.git"
  git -C "$b-seed" push -q origin main || return 1
  git -C "$b-seed" worktree add -q -b fix/4152 "$b-wt" main || return 1
}
mk_repo target && mk_repo peer || { bad "R1 fixture: could not create two disposable origins"; }
TARGET_WT="$(cd "$R/target-wt" && pwd -P)"
TARGET_ORIGIN="$R/target-origin.git"; PEER_ORIGIN="$R/peer-origin.git"; PEER_WT="$(cd "$R/peer-wt" && pwd -P)"
add_wip() { local sha; sha="$(printf '%s\n' "$2" | "$REAL_GIT" -C "$1" hash-object -w --stdin)" || return 1; "$REAL_GIT" -C "$1" update-ref "refs/wip/$2" "$sha"; }
del_wip() { "$REAL_GIT" -C "$1" update-ref -d "refs/wip/$2" 2>/dev/null || true; }
cat > "$R/bin/trace_dest.py" <<'PYTRACE'
import json, os, shlex, sys

def upload_dest(argv):
    if not isinstance(argv, list) or not argv:
        return None
    if len(argv) == 1 and isinstance(argv[0], str):
        try:
            parts = shlex.split(argv[0])
        except ValueError:
            parts = argv[0].split()
    else:
        parts = [str(x) for x in argv]
    if len(parts) >= 2 and os.path.basename(parts[0]) == "git-upload-pack":
        return parts[1]
    if len(parts) >= 3 and os.path.basename(parts[0]) == "git" and parts[1] == "upload-pack":
        return parts[2]
    return None

dest = None
try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                ev = json.loads(line)
            except Exception:
                continue
            if ev.get("event") == "child_start" and ev.get("child_class") == "transport/file":
                d = upload_dest(ev.get("argv"))
                if d:
                    dest = d
                    break
            if ev.get("event") == "start":
                d = upload_dest(ev.get("argv"))
                if d:
                    dest = d
                    break
except OSError:
    pass
if dest:
    sys.stdout.write(dest)
PYTRACE
_nbd_shq() { local s="${1:-}" q="'"; printf "'%s'" "${s//$q/$q\\$q$q}"; }
mkdir -p "$R/canary_bin"
cat > "$R/canary_bin/none" <<'CANARY'
#!/usr/bin/env bash
printf 'hit\n' >> "${CANARY_HIT:?}"
echo "canary executed" >&2
exit 99
CANARY
chmod +x "$R/canary_bin/none"
(
  export CANARY_HIT="$R/canary.hit"
  PATH="$R/canary_bin:$PATH"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'real_git=%s\n' "$(_nbd_shq "$REAL_GIT")"
    printf 'trace_py=%s\n' "$(_nbd_shq "$R/bin/trace_dest.py")"
    cat <<'EOS'
log="${GIT_CALL_LOG:-/dev/null}"
{ printf 'GIT_CALL'; for a in "$@"; do printf '\t%s' "$a"; done; printf '\n'; } >> "$log"
# Observe the physical repository selected by each ACTUAL saved-ref read (via git Trace2's file
# transport upload-pack destination, handling both child-argv forms and paths with spaces) and the
# number of reads. Resolution-only commands (remote get-url, ls-remote --get-url) are never reads.
selected="$(pwd -P)"; prev=""; is_ls=0; resolution_only=0
for a in "$@"; do
  if [ "$prev" = "-C" ]; then
    case "$a" in /*) _p="$a" ;; *) _p="$selected/$a" ;; esac
    if [ -d "$_p" ]; then selected="$(cd -P -- "$_p" 2>/dev/null && pwd -P)"; else selected="UNRESOLVED"; fi
  fi
  case "$a" in
    ls-remote) is_ls=1 ;;
    --get-url|--help) resolution_only=1 ;;
  esac
  prev="$a"
done
_fail_origin_read=0; _prev_arg=""; _has_config=0; _has_origin_url=0
for _a in "$@"; do
  [ "$_prev_arg" = "remote" ] && [ "$_a" = "get-url" ] && _fail_origin_read=1
  [ "$_a" = "config" ] && _has_config=1
  [ "$_a" = "remote.origin.url" ] && _has_origin_url=1
  _prev_arg="$_a"
done
[ "$_has_config" = 1 ] && [ "$_has_origin_url" = 1 ] && _fail_origin_read=1
if [ "$_fail_origin_read" = 1 ] && [ -n "${FAIL_ORIGIN_READ_WT:-}" ] \
   && [ "$selected" = "$(cd -P -- "$FAIL_ORIGIN_READ_WT" 2>/dev/null && pwd -P)" ]; then
  exit 128
fi
# Transition after the dispatcher has durably recorded its foreground admission (the .started stamp)
# and before the worker grades: anchor on the observed stamp, not on a particular git command spelling.
if [ -n "${AFTER_ADMIT_ORIGIN_TO:-}" ] && [ -n "${AFTER_ADMIT_STAMP:-}" ] \
   && [ -n "${AFTER_ADMIT_WT:-}" ] && [ -n "${AFTER_ADMIT_MARKER:-}" ] \
   && [ -f "$AFTER_ADMIT_STAMP" ] && [ ! -f "$AFTER_ADMIT_MARKER" ] \
   && [ "$selected" = "$(cd -P -- "$AFTER_ADMIT_WT" 2>/dev/null && pwd -P)" ]; then
  "$real_git" -C "$selected" remote set-url origin "$AFTER_ADMIT_ORIGIN_TO" \
    || "$real_git" -C "$selected" remote add origin "$AFTER_ADMIT_ORIGIN_TO"
  : > "$AFTER_ADMIT_MARKER"
fi
# Break the worktree's .git after the dispatcher durably recorded its foreground admission: the
# worker's re-check must refuse the now-unreadable checkout, never admit it as the recorded `none`.
if [ -n "${AFTER_ADMIT_BREAK_GIT:-}" ] && [ -n "${AFTER_ADMIT_STAMP:-}" ] \
   && [ -n "${AFTER_ADMIT_MARKER:-}" ] \
   && [ -f "$AFTER_ADMIT_STAMP" ] && [ ! -f "$AFTER_ADMIT_MARKER" ]; then
  if [ -e "$AFTER_ADMIT_BREAK_GIT/.git" ]; then
    mv "$AFTER_ADMIT_BREAK_GIT/.git" "$AFTER_ADMIT_BREAK_GIT/.git.broken-4152"
  fi
  : > "$AFTER_ADMIT_MARKER"
fi
if [ "$is_ls" = 1 ] && [ "$resolution_only" = 0 ]; then
  _tf="$(mktemp "${TMPDIR:-/tmp}/nb-git-trace.XXXXXX")"
  GIT_TRACE2_EVENT="$_tf" "$real_git" "$@"; rc=$?
  _dest="$(python3 "$trace_py" "$_tf" 2>/dev/null || true)"
  rm -f "$_tf"
  printf 'GIT_LS_READ\t%s\t%s\t%s\n' "$selected" "$_dest" "$rc" >> "$log"
  if [ "$rc" -eq 0 ] && [ -n "${LATE_REF_ORIGIN:-}" ] && [ ! -f "${LATE_REF_MARKER:?}" ] \
     && [ "$selected" = "$(cd -P -- "${LATE_REF_WT:?}" 2>/dev/null && pwd -P)" ]; then
    sha="$(printf 'late\n' | "$real_git" -C "$LATE_REF_ORIGIN" hash-object -w --stdin)"
    "$real_git" -C "$LATE_REF_ORIGIN" update-ref "${LATE_REF_NAME:-refs/wip/issue-4152-late}" "$sha"
    : > "$LATE_REF_MARKER"
  fi
  if [ -n "${LATE_ORIGIN_TO:-}" ] && [ ! -f "${LATE_ORIGIN_MARKER:?}" ] \
     && [ "$selected" = "$(cd -P -- "${LATE_ORIGIN_WT:?}" 2>/dev/null && pwd -P)" ]; then
    "$real_git" -C "$LATE_ORIGIN_WT" remote set-url origin "$LATE_ORIGIN_TO" \
      || "$real_git" -C "$LATE_ORIGIN_WT" remote add origin "$LATE_ORIGIN_TO"
    : > "$LATE_ORIGIN_MARKER"
  fi
  exit "$rc"
fi
exec "$real_git" "$@"
EOS
  }
) >"$R/bin/git" 2>"$R/gen_git.err"
chmod 755 "$R/bin/git"
[ ! -s "$R/gen_git.err" ] && ok "git stub generation emits zero stderr (#4812)" || bad "git stub generation emitted stderr: $(cat "$R/gen_git.err")"
[ ! -e "$R/canary.hit" ] && ok "git stub generation never executed PATH none canary" || bad "git stub generation executed PATH none canary"
bash -n "$R/bin/git" 2>/dev/null && ok "generated git stub passes bash -n" || bad "generated git stub failed bash -n"
grep -Fq '`none`' "$R/bin/git" && ok "generated git stub preserves literal \`none\`" || bad "generated git stub lost literal \`none\`"
grep -Fq "'late\n'" "$R/bin/git" && ok "generated git stub preserves unescaped 'late\\n'" || bad "generated git stub lost unescaped 'late\\n'"
mkdir -p "$R/pyguard"
cat > "$R/pyguard/sitecustomize.py" <<'EOS'
import os, sys
marker = os.environ.get("PY_ORIGIN_MARKER", "")
if marker:
    for arg in sys.argv:
        if marker in str(arg):
            with open(os.environ["PY_ORIGIN_LEAK"], "a", encoding="utf-8") as fh:
                fh.write(str(arg) + "\n")
            raise SystemExit(97)
if os.environ.get("FAIL_ORIGIN_HASH") == "1":
    raise SystemExit(1)
EOS
# Fixture $O: real brief-gate.sh + the real spawn-gate.sh functions (brief_gate_run is the shipped
# second check); run_agent is replaced by a harmless stand-in that invokes the real second check and
# only signals a model turn after it admits the brief.
ln -sf "$HERE/brief-gate.sh" "$R/o/brief-gate.sh"
cat > "$R/o/spawn-gate.sh" <<EOS
#!/usr/bin/env bash
. "$HERE/spawn-gate.sh"
run_agent() {
  local t="\${1:-}" log="\${2:-}" prompt="\${3:-}" label="\${4:-agent}" _wm=""
  [ -f "\$prompt" ] && _wm="\$(awk '/ACCEPTED-PROMPT-MARKER-4152/ { print; exit }' "\$prompt" 2>/dev/null)"
  {
    echo "WORKER_PWD=\$(pwd -P)"
    echo "WORKER_TOP=\$(git rev-parse --show-toplevel 2>/dev/null)"
    echo "WORKER_GITDIR=\$(git rev-parse --git-dir 2>/dev/null)"
    echo "WORKER_REPO=\${REPO:-}"
    echo "WORKER_CLAIM_REPO=\${CLAIM_REPO:-}"
    echo "WORKER_GIT_ENV_DIR=\${GIT_DIR:-}"
    echo "WORKER_GIT_ENV_TRACE=\${GIT_TRACE:-}"
    echo "WORKER_PROMPT_EXISTS=\$([ -f "\$prompt" ] && echo 1 || echo 0)"
    echo "WORKER_PROMPT_MARKER=\$_wm"
  } >> "\$log"
  brief_gate_run "\$prompt" "\$(brief_gate_role)" "\${BRIEF_ROUND:-}" >> "\$log" 2>&1
  local brc=\$?
  if [ "\$brc" != 0 ]; then echo "WORKER_REJECTED=\$brc" >> "\$log"; return "\$brc"; fi
  echo "MODEL_TURN=1" >> "\$log"
  [ -n "\${PI_STUB_LOG:-}" ] && printf '%s\\n' "\$label" >> "\$PI_STUB_LOG"
  return 0
}
EOS
mk_keyed_brief() { # <path>
  cat > "$1" <<'EOS'
## RESEARCH FIRST

INTERNAL: read repo issue 4152 and its comments.
EXTERNAL: git manual pages for -C and rev-parse.
RUNG: 3 — web_fetch
CONTRADICTION TEST: no recorded decision reaches this work

## PREVIOUS WORK — do not skip

CLAIM: unclaimed
WIP: issue-4152 -> none (measured: git ls-remote --refs origin refs/wip/* at 2026-12-15T05:00Z)
BRANCH: fix/4152 -> none
WORKTREE: none
PRIOR: no previous attempt
EOS
}
WORKER_RUN() { # <name> <wt> <brief> <cwd> [env assignments…]
  local _n="$1" _wt="$2" _br="$3" _cwd="$4"; shift 4
  _OUT="$( cd "$_cwd" && env -u O_WORK -u REPO -u CLAIM_REPO -u BRIEF_GATE_NO_TELEMETRY \
      -u BRIEF_GATE_SKIP_TELEMETRY \
      O="$R/o" PATH="$R/bin:$PATH" HOME="$R/home" \
      BRIEF_GATE_TELEMETRY_LOG="$R/telemetry.tsv" \
      PI_STUB_LOG="$R/pi.log" GIT_CALL_LOG="$R/git.log" NB_START_SETTLE=2 \
      "$@" bash "$DISPATCH" "$_n" "$_wt" "$_br" 5 2>&1 )"
  _RC=$?
  printf '%s\n' "$_OUT" > "$R/$_n.out"
}
ls_reads() { # every saved-ref read's selected physical repository, in order
  awk -F'\t' '$1=="GIT_LS_READ" { print $2 }' "$R/git.log" 2>/dev/null
}
ls_reads_summary() { ls_reads | tr '\n' ',' | sed 's/,$//'; }
saved_ref_reads_ok() { # <expected_count> <expected_physical_repo> <expected-destination> [expect_status=0|fail]
  local want_n="$1" want_repo="$2" want_dest="${3:-}" expect="${4:-0}" got_n bad
  got_n="$(awk -F'\t' '$1=="GIT_LS_READ"{n++} END{print n+0}' "$R/git.log" 2>/dev/null)" || return 1
  [ "$got_n" = "$want_n" ] || return 1
  [ "$want_n" = 0 ] && return 0
  [ -n "$want_repo" ] && [ -n "$want_dest" ] || return 1
  bad="$(awk -F'\t' -v wr="$want_repo" -v wd="$want_dest" -v want_status="$expect" '
    $1 != "GIT_LS_READ" { next }
    NF != 4 || $2 == "" || $3 == "" || $4 == "" { print "malformed"; exit }
    $2 != wr { print "repo:" $2; exit }
    $3 != wd { print "dest:" $3; exit }
    want_status == "0" && $4 != "0" { print "status:" $4; exit }
    want_status == "fail" && ($4 !~ /^[0-9]+$/ || $4 == "0") { print "status:" $4; exit }
  ' "$R/git.log" 2>/dev/null)" || return 1
  [ -z "$bad" ]
}
ls_reads_dest() { awk -F'\t' '$1=="GIT_LS_READ" { print $3 }' "$R/git.log" 2>/dev/null | tr '\n' ',' | sed 's/,$//'; }
PEER_GD="$R/peer-seed/.git/worktrees/peer-wt"
for _case in unset matching repo-peer claim-peer both-peer gitdir-peer; do
  : > "$R/git.log"; : > "$R/pi.log"; rm -f "$R/pi.log"; del_wip "$TARGET_ORIGIN" issue-4152-target; del_wip "$TARGET_ORIGIN" issue-4152-late; del_wip "$PEER_ORIGIN" issue-4152-peer
  mk_keyed_brief "$R/brief.md"
  case "$_case" in
    unset)      sel=() ;;
    matching)   sel=(REPO="$TARGET_WT" CLAIM_REPO="$TARGET_WT") ;;
    repo-peer)  sel=(REPO="$PEER_WT") ;;
    claim-peer) sel=(CLAIM_REPO="$PEER_WT") ;;
    both-peer)  sel=(REPO="$PEER_WT" CLAIM_REPO="$PEER_WT") ;;
    gitdir-peer) sel=(GIT_DIR="$PEER_GD" GIT_TRACE="$R/git-trace.log") ;;
  esac
  WORKER_RUN "r1-$_case" "$TARGET_WT" "$R/brief.md" "$R/caller" ${sel[@]+"${sel[@]}"}
  logf="$R/o/bg/r1-$_case.log"
  if [ "$_RC" = 0 ] && grep -qF "WORKER_PWD=$TARGET_WT" "$logf" 2>/dev/null \
     && grep -qF "WORKER_TOP=$TARGET_WT" "$logf" 2>/dev/null \
     && grep -qE '^WORKER_GITDIR=.*/target-seed/\.git/worktrees/target-wt$' "$logf" 2>/dev/null \
     && grep -qF "WORKER_REPO=$TARGET_WT" "$logf" 2>/dev/null \
     && grep -qF "WORKER_CLAIM_REPO=$TARGET_WT" "$logf" 2>/dev/null \
     && grep -qxF "WORKER_GIT_ENV_DIR=" "$logf" 2>/dev/null \
     && grep -qF 'MODEL_TURN=1' "$logf" 2>/dev/null \
     && saved_ref_reads_ok 2 "$TARGET_WT" "$TARGET_ORIGIN"; then
    ok "R1a/$_case: both reads and the worker measured the target checkout (rc=0, exactly 2 target ls-remote reads)"
  else
    bad "R1a/$_case: expected target-only measurements (rc=$_RC, ls reads=[$(ls_reads_summary)] log=$(tr '\n' ' ' < "$logf" 2>/dev/null | cut -c1-220))"
  fi
done
if grep -qxF "WORKER_GIT_ENV_TRACE=$R/git-trace.log" "$R/o/bg/r1-gitdir-peer.log" 2>/dev/null \
   && [ -s "$R/git-trace.log" ]; then
  ok "R1a/gitdir-peer: the peer's exported Git directory is cleared for the worker while unrelated tracing survives"
else
  bad "R1a/gitdir-peer: tracing was not preserved or the Git directory was not cleared: $(grep -E 'WORKER_GIT_ENV_' "$R/o/bg/r1-gitdir-peer.log" 2>/dev/null | tr '\n' ' ')"
fi
# Peer-only saved ref: selecting the peer must not change the target verdict.
del_wip "$TARGET_ORIGIN" issue-4152-target; del_wip "$TARGET_ORIGIN" issue-4152-late; add_wip "$PEER_ORIGIN" issue-4152-peer
: > "$R/git.log"; : > "$R/telemetry.tsv"; mk_keyed_brief "$R/brief.md"
WORKER_RUN r1-peer-only "$TARGET_WT" "$R/brief.md" "$R/caller" REPO="$PEER_WT" CLAIM_REPO="$PEER_WT" GIT_DIR="$PEER_GD"
if [ "$_RC" = 0 ] && saved_ref_reads_ok 2 "$TARGET_WT" "$TARGET_ORIGIN" && grep -qF 'MODEL_TURN=1' "$R/o/bg/r1-peer-only.log" 2>/dev/null \
   && [ "$(wc -l < "$R/telemetry.tsv" 2>/dev/null | tr -d ' ')" = 1 ] \
   && [ "$(awk -F'\t' '$3=="nonblocking-dispatch" && $5=="admitted" {n++} END{print n+0}' "$R/telemetry.tsv" 2>/dev/null)" = 1 ]; then
  ok "R1b a ref held ONLY by the peer origin does not refuse the target brief (both reads target, worker ran, one admission for the two brief checks)"
else
  bad "R1b peer-only ref affected the target (rc=$_RC ls reads=[$(ls_reads_summary)] telemetry=[$(tr '\n' ' ' < "$R/telemetry.tsv" 2>/dev/null | cut -c1-180)]): $(tr '\n' ' ' < "$R/o/bg/r1-peer-only.log" 2>/dev/null | cut -c1-220)"
fi
# Target-only saved ref: the keyed absence claim must now be refused (80) with no worker started.
del_wip "$PEER_ORIGIN" issue-4152-peer; add_wip "$TARGET_ORIGIN" issue-4152-target
: > "$R/git.log"; : > "$R/pi.log"; mk_keyed_brief "$R/brief.md"
WORKER_RUN r1-target-only "$TARGET_WT" "$R/brief.md" "$R/caller" REPO="$PEER_WT" CLAIM_REPO="$PEER_WT" GIT_DIR="$PEER_GD"
if [ "$_RC" = 80 ] && [ ! -s "$R/o/bg/r1-target-only.log" ] \
   && saved_ref_reads_ok 1 "$TARGET_WT" "$TARGET_ORIGIN" && grep -qF 'CONTRADICTS' "$R/r1-target-only.out" 2>/dev/null; then
  ok "R1c a target-only saved ref refuses the incorrect absence claim with 80 before any worker (one target read)"
else
  bad "R1c target contradiction expected rc=80 with no worker (rc=$_RC ls reads=[$(ls_reads_summary)] out=$(head -c 220 "$R/r1-target-only.out"))"
fi
# A target ref added between the two reads must refuse the worker with no model turn.
del_wip "$TARGET_ORIGIN" issue-4152-target
: > "$R/git.log"; : > "$R/pi.log"; rm -f "$R/late.marker"; mk_keyed_brief "$R/brief.md"
WORKER_RUN r1-late "$TARGET_WT" "$R/brief.md" "$R/caller" REPO="$PEER_WT" CLAIM_REPO="$PEER_WT" \
  LATE_REF_ORIGIN="$TARGET_ORIGIN" LATE_REF_WT="$TARGET_WT" LATE_REF_MARKER="$R/late.marker"
if [ "$_RC" = 75 ] && saved_ref_reads_ok 2 "$TARGET_WT" "$TARGET_ORIGIN" \
   && grep -qF 'WORKER_REJECTED=80' "$R/o/bg/r1-late.log" 2>/dev/null \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r1-late.log" 2>/dev/null \
   && [ ! -s "$R/pi.log" ]; then
  ok "R1d a target ref added between the reads refuses the worker (80, launcher 75) with no model turn"
else
  bad "R1d late target ref expected worker refusal with no model turn (rc=$_RC ls reads=[$(ls_reads_summary)] log=$(tr '\n' ' ' < "$R/o/bg/r1-late.log" 2>/dev/null | cut -c1-240))"
fi
del_wip "$TARGET_ORIGIN" issue-4152-late 2>/dev/null || true
# Relative worktree and relative prompt resolve to the same physical target, not the caller's cwd.
: > "$R/git.log"; rm -f "$R/pi.log"; mk_keyed_brief "$R/rel-brief.md"
WORKER_RUN r2-rel "r4152/target-wt" "r4152/rel-brief.md" "$TMP"
if [ "$_RC" = 0 ] && grep -qF "WORKER_PWD=$TARGET_WT" "$R/o/bg/r2-rel.log" 2>/dev/null \
   && grep -qF 'WORKER_PROMPT_EXISTS=1' "$R/o/bg/r2-rel.log" 2>/dev/null \
   && saved_ref_reads_ok 2 "$TARGET_WT" "$TARGET_ORIGIN" \
   && grep -qF 'MODEL_TURN=1' "$R/o/bg/r2-rel.log" 2>/dev/null; then
  ok "R2a relative worktree and relative prompt resolve physically and both reads measure the target"
else
  bad "R2a relative paths were not preserved (rc=$_RC ls reads=[$(ls_reads_summary)] log=$(tr '\n' ' ' < "$R/o/bg/r2-rel.log" 2>/dev/null | cut -c1-220))"
fi
# Deterministic alias on every platform: the same worktree and brief reached through a symlinked
# parent whose name contains a space. Logical spellings differ, but both saved-ref reads select the
# same physical target and the worker runs on that target.
ln -s "$R" "$TMP/alias link" 2>/dev/null || bad "R2a-alias fixture: could not create aliased parent"
: > "$R/git.log"; rm -f "$R/pi.log"; mk_keyed_brief "$R/rel-brief.md"
WORKER_RUN r2-alias "alias link/target-wt" "alias link/rel-brief.md" "$TMP"
if [ "$_RC" = 0 ] && grep -qF "WORKER_PWD=$TARGET_WT" "$R/o/bg/r2-alias.log" 2>/dev/null \
   && grep -qF "WORKER_TOP=$TARGET_WT" "$R/o/bg/r2-alias.log" 2>/dev/null \
   && grep -qF 'WORKER_PROMPT_EXISTS=1' "$R/o/bg/r2-alias.log" 2>/dev/null \
   && grep -qF 'MODEL_TURN=1' "$R/o/bg/r2-alias.log" 2>/dev/null \
   && saved_ref_reads_ok 2 "$TARGET_WT" "$TARGET_ORIGIN"; then
  ok "R2a-alias an aliased parent with a space selects the physical target for both reads and the worker"
else
  bad "R2a-alias aliased parent was not measured as the target (rc=$_RC ls reads=[$(ls_reads_summary)] log=$(tr '\n' ' ' < "$R/o/bg/r2-alias.log" 2>/dev/null | cut -c1-220))"
fi
# The original missing-list refusal still holds through the dispatcher, and its diagnostic
# keeps the caller's relative spelling (as `--check` from that directory does) while execution
# still uses the resolved physical worktree and prompt.
mkdir -p "$R/caller/rel brief"
awk 'BEGIN{s=0} /^## PREVIOUS WORK/{s=1} s==0{print}' "$R/brief.md" > "$R/caller/rel brief/no-pw.md"
: > "$R/git.log"
WORKER_RUN r1-nopw "../target-wt" "rel brief/no-pw.md" "$R/caller"
NO_PW_CHECK="$( cd "$R/caller" && env -u O_WORK -u REPO -u CLAIM_REPO \
    O="$R/o" PATH="$R/bin:$PATH" HOME="$R/home" BRIEF_GATE_NO_TELEMETRY=1 \
    bash "$R/o/brief-gate.sh" --check "rel brief/no-pw.md" worker 0 "../target-wt" 2>&1 )"
NO_PW_CHECK_RC=$?
awk '/^\[brief-gate\] REFUSED/{f=1} f' "$R/r1-nopw.out" > "$R/r1e-disp.body"
printf '%s\n' "$NO_PW_CHECK" | awk '/^\[brief-gate\] REFUSED/{f=1} f' > "$R/r1e-check.body"
if [ "$_RC" = 80 ] && [ "$NO_PW_CHECK_RC" = 80 ] \
   && grep -qF 'a `## PREVIOUS WORK` heading' "$R/r1e-disp.body" 2>/dev/null \
   && grep -qF 'include the key' "$R/r1e-disp.body" 2>/dev/null \
   && [ -s "$R/r1e-check.body" ] \
   && diff -q "$R/r1e-disp.body" "$R/r1e-check.body" >/dev/null 2>&1 \
   && saved_ref_reads_ok 0 "$TARGET_WT" \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r1-nopw.log" 2>/dev/null; then
  ok "R1e the missing-list refusal matches --check from the caller's directory using the relative spelling, with no worker"
else
  bad "R1e missing-list refusal or diagnostic agreement regressed (rc=$_RC check_rc=$NO_PW_CHECK_RC ls reads=[$(ls_reads_summary)] out=$(head -c 300 "$R/r1-nopw.out") diff=$(diff -u "$R/r1e-check.body" "$R/r1e-disp.body" 2>&1 | head -c 300))"
fi
# Paths resolved physically from the caller: an alias followed by `..` must select the same file an
# open() would, not a same-named sibling in the logical parent. The sibling is a real repository with
# the local peer origin and saved work only there, so a logical first check refuses both controls.
PC="$R/pathcase"; mkdir -p "$PC/real/sub" "$PC/caller" "$PC/wt"
git -C "$R/target-seed" worktree add -q -b fix/pathcase "$PC/real/wt" main
PC_WT="$(cd -P "$PC/real/wt" && pwd -P)"
git -C "$PC/wt" init -q 2>/dev/null
git -C "$PC/wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m decoy 2>/dev/null
git -C "$PC/wt" remote add origin "$PEER_ORIGIN" 2>/dev/null || true
ln -s "$PC/real/sub" "$PC/alias"
del_wip "$TARGET_ORIGIN" issue-4152-target; del_wip "$TARGET_ORIGIN" issue-4152-late; del_wip "$PEER_ORIGIN" issue-4152-peer
add_wip "$PEER_ORIGIN" issue-4152-peer
mk_keyed_brief "$PC/real/brief.md"
cp "$PC/real/brief.md" "$PC/brief.md"
cp "$PC/brief.md" "$PC/decoy.orig"
awk '{ if ($0 ~ /^PRIOR:/) $0 = $0 " ACCEPTED-PROMPT-MARKER-4152"; print }' \
  "$PC/real/brief.md" > "$PC/real/brief.marked" && mv "$PC/real/brief.marked" "$PC/real/brief.md"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r2-paths "alias/../wt" "alias/../brief.md" "$PC"
logp="$R/o/bg/r2-paths.log"
if [ "$_RC" = 0 ] \
   && grep -qF "WORKER_PWD=$PC_WT" "$logp" 2>/dev/null \
   && grep -qF "WORKER_TOP=$PC_WT" "$logp" 2>/dev/null \
   && grep -qF 'MODEL_TURN=1' "$logp" 2>/dev/null \
   && grep -qF 'WORKER_PROMPT_MARKER=PRIOR: no previous attempt ACCEPTED-PROMPT-MARKER-4152' "$logp" 2>/dev/null \
   && saved_ref_reads_ok 2 "$PC_WT" "$TARGET_ORIGIN" \
   && cmp -s "$PC/brief.md" "$PC/decoy.orig" 2>/dev/null \
   && ! grep -qF 'ACCEPTED-PROMPT-MARKER-4152' "$PC/brief.md" 2>/dev/null; then
  ok "R2b an alias followed by .. selects the physical worktree and prompt; the worker consumed the accepted marker, both reads were physical target, and the sibling is unchanged"
else
  bad "R2b alias/.. paths resolved wrongly (rc=$_RC ls=[$(ls_reads_summary)] prompts=$(grep -E 'WORKER_PROMPT|MODEL_TURN' "$logp" 2>/dev/null | tr '\n' ' ' | cut -c1-300) sibling_marker=$(grep -cF 'ACCEPTED-PROMPT-MARKER-4152' "$PC/brief.md" 2>/dev/null))"
fi
# With the decoy sibling absent, the physical prompt must still be found (the old logical lookup said no prompt file).
rm -f "$PC/brief.md"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r2-paths-absent "alias/../wt" "alias/../brief.md" "$PC"
logp2="$R/o/bg/r2-paths-absent.log"
if [ "$_RC" = 0 ] \
   && grep -qF "WORKER_PWD=$PC_WT" "$logp2" 2>/dev/null \
   && grep -qF 'MODEL_TURN=1' "$logp2" 2>/dev/null \
   && grep -qF 'WORKER_PROMPT_MARKER=PRIOR: no previous attempt ACCEPTED-PROMPT-MARKER-4152' "$logp2" 2>/dev/null \
   && saved_ref_reads_ok 2 "$PC_WT" "$TARGET_ORIGIN" \
   && [ ! -e "$PC/brief.md" ]; then
  ok "R2c when the logical sibling is absent the physical prompt and worktree are still found, consumed and launched"
else
  bad "R2c absent logical sibling broke launch of the physical prompt (rc=$_RC ls=[$(ls_reads_summary)] prompts=$(grep -E 'WORKER_PROMPT|MODEL_TURN' "$logp2" 2>/dev/null | tr '\n' ' ' | cut -c1-300))"
fi
# Separate outage control: an unreachable target keeps the existing UNVERIFIED admission on the
# physical target, with the sibling still untouched and never measured as the source.
git -C "$PC/real/wt" remote set-url origin "$R/missing-origin.git"
mk_keyed_brief "$PC/real/brief.md"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r2-outage "alias/../wt" "alias/../brief.md" "$PC"
logp3="$R/o/bg/r2-outage.log"
if [ "$_RC" = 0 ] \
   && grep -qF "WORKER_PWD=$PC_WT" "$logp3" 2>/dev/null \
   && grep -qF 'MODEL_TURN=1' "$logp3" 2>/dev/null \
   && saved_ref_reads_ok 2 "$PC_WT" "$R/missing-origin.git" fail \
   && grep -qF 'UNVERIFIED' "$R/r2-outage.out" "$logp3" 2>/dev/null \
   && [ ! -e "$PC/brief.md" ]; then
  ok "R2d an unreachable target keeps UNVERIFIED on the physical target and the logical sibling is neither measured nor written"
else
  bad "R2d outage control regressed (rc=$_RC ls=[$(ls_reads_summary)] prompt=$(grep -E 'WORKER_PROMPT|MODEL_TURN' "$logp3" 2>/dev/null | tr '\n' ' ' | cut -c1-220) out=$(head -c 220 "$R/r2-outage.out"))"
fi
git -C "$PC/real/wt" remote set-url origin "$TARGET_ORIGIN"

# ── R3 (#4152): effective fetch destination is the FIRST URL with local rewrite applied ─────────
# The foreground check, the recorded order and the worker's second check must agree on the
# destination. A change during the foreground check is refused before any worker/model turn.
echo "R3 — effective fetch destination and late destination change"
sha_of_text() { python3 -c 'import hashlib,sys;sys.stdout.write(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest())' "$1"; }
stamp_origin_hash_of() { awk -F= '$1=="origin_hash"{print $2; exit}' "$R/o/bg/$1.started" 2>/dev/null; }
del_wip "$TARGET_ORIGIN" issue-4152-target; del_wip "$TARGET_ORIGIN" issue-4152-late; del_wip "$PEER_ORIGIN" issue-4152-peer
mk_keyed_brief "$R/brief.md"
mk_r3_seed() { # <tag> <branch> <wt>
  local _sd="$R/r3seed-$1"
  git init -q "$_sd"
  git -C "$_sd" checkout -q -b main
  git -C "$_sd" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "r3 seed $1"
  git -C "$_sd" remote add origin "$TARGET_ORIGIN"
  git -C "$_sd" worktree add -q -b "$2" "$3" main
}
# Two-address control: the UNSELECTED second origin holds a conflicting saved ref, so a read of
# the last address would refuse; the actual transport destination must be the first address.
del_wip "$TARGET_ORIGIN" issue-4152-target; add_wip "$PEER_ORIGIN" issue-4152-peer
PWH="$R/r3multi-wt"
mk_r3_seed multi fix/r3multi "$PWH"
PWH_PHYS="$(cd -P -- "$PWH" 2>/dev/null && pwd -P)"
git -C "$PWH" config --add remote.origin.url "$PEER_ORIGIN"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3-multi "$PWH" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-multi.log" 2>/dev/null \
   && [ "$(stamp_origin_hash_of r3-multi)" = "$(sha_of_text "$TARGET_ORIGIN")" ] \
   && [ "$(stamp_origin_hash_of r3-multi)" != "$(sha_of_text "$PEER_ORIGIN")" ] \
   && saved_ref_reads_ok 2 "$PWH_PHYS" "$TARGET_ORIGIN"; then
  ok "R3a a two-address origin reads and records the effective FIRST fetch destination; the unselected peer's saved ref is ignored"
else
  bad "R3a order stamp did not record the first fetch destination (rc=$_RC stamp=$(stamp_origin_hash_of r3-multi) target=$(sha_of_text "$TARGET_ORIGIN") peer=$(sha_of_text "$PEER_ORIGIN") ls=[$(ls_reads_summary)] dest=[$(ls_reads_dest)])"
fi
# Rewrite control: the UNSELECTED raw target holds the conflicting saved ref; the rewritten peer is
# the actual transport destination.
del_wip "$PEER_ORIGIN" issue-4152-peer; add_wip "$TARGET_ORIGIN" issue-4152-target
RWH="$R/r3rew-wt"
mk_r3_seed rew fix/r3rew "$RWH"
RWH_PHYS="$(cd -P -- "$RWH" 2>/dev/null && pwd -P)"
git -C "$RWH" config "url.$PEER_ORIGIN.insteadOf" "$TARGET_ORIGIN"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3-rewrite "$RWH" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-rewrite.log" 2>/dev/null \
   && [ "$(stamp_origin_hash_of r3-rewrite)" = "$(sha_of_text "$PEER_ORIGIN")" ] \
   && [ "$(stamp_origin_hash_of r3-rewrite)" != "$(sha_of_text "$TARGET_ORIGIN")" ] \
   && saved_ref_reads_ok 2 "$RWH_PHYS" "$PEER_ORIGIN"; then
  ok "R3b a local URL rewrite reads and records the effective rewritten destination; the unselected raw target's saved ref is ignored"
else
  bad "R3b order stamp ignored local URL rewriting (rc=$_RC stamp=$(stamp_origin_hash_of r3-rewrite) target=$(sha_of_text "$TARGET_ORIGIN") peer=$(sha_of_text "$PEER_ORIGIN") ls=[$(ls_reads_summary)] dest=[$(ls_reads_dest)])"
fi
# During-foreground change: one target read, then the origin changes before the foreground check
# returns -> refused 72 before any worker/stamp. Compare the physical expected checkout.
del_wip "$TARGET_ORIGIN" issue-4152-target; del_wip "$PEER_ORIGIN" issue-4152-peer
LWH="$R/r3late-wt"
mk_r3_seed late fix/r3late "$LWH"
LWH_PHYS="$(cd -P -- "$LWH" 2>/dev/null && pwd -P)"
: > "$R/git.log"; rm -f "$R/pi.log" "$R/late-origin.marker"
WORKER_RUN r3-lateorigin "$LWH" "$R/brief.md" "$R/caller" \
  LATE_ORIGIN_TO="$PEER_ORIGIN" LATE_ORIGIN_WT="$LWH" LATE_ORIGIN_MARKER="$R/late-origin.marker"
if [ "$_RC" = 72 ] && [ -f "$R/late-origin.marker" ] \
   && [ "$(git -C "$LWH" remote get-url origin 2>/dev/null)" = "$PEER_ORIGIN" ] \
   && saved_ref_reads_ok 1 "$LWH_PHYS" "$TARGET_ORIGIN" \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-lateorigin.log" 2>/dev/null \
   && [ ! -f "$R/o/bg/r3-lateorigin.started" ] \
   && [ ! -s "$R/pi.log" ] \
   && grep -qiE 'destination|repository' "$R/r3-lateorigin.out" 2>/dev/null; then
  ok "R3c a destination change during the foreground check is refused before the worker with one target read and no model turn"
else
  bad "R3c late destination change was not refused before the worker (rc=$_RC ls=[$(ls_reads_summary)] dest=[$(ls_reads_dest)] log=$(tr '\n' ' ' < "$R/o/bg/r3-lateorigin.log" 2>/dev/null | cut -c1-220) out=$(head -c 220 "$R/r3-lateorigin.out"))"
fi
# After-admission change: the origin changes AFTER the dispatcher records its accepted destination
# digest and BEFORE the worker's own grading check. The worker must durably refuse 72 with one
# original read, zero peer reads and no model turn; restoring the destination permits both checks.
del_wip "$TARGET_ORIGIN" issue-4152-target; del_wip "$PEER_ORIGIN" issue-4152-peer
add_wip "$PEER_ORIGIN" issue-4152-peer
LAWH="$R/r3lateadmit-wt"
mk_r3_seed lateadmit fix/r3lateadmit "$LAWH"
LAWH_PHYS="$(cd -P -- "$LAWH" 2>/dev/null && pwd -P)"
: > "$R/git.log"; rm -f "$R/pi.log" "$R/after-admit.marker" "$R/o/bg/r3d-lateafter.started"
WORKER_RUN r3d-lateafter "$LAWH" "$R/brief.md" "$R/caller" \
  AFTER_ADMIT_ORIGIN_TO="$PEER_ORIGIN" AFTER_ADMIT_WT="$LAWH_PHYS" \
  AFTER_ADMIT_STAMP="$R/o/bg/r3d-lateafter.started" \
  AFTER_ADMIT_MARKER="$R/after-admit.marker"
_r3d_rc="$(cat "$R/o/bg/r3d-lateafter.rc" 2>/dev/null || true)"
if [ "$_RC" = 75 ] && [ "$_r3d_rc" = 72 ] && [ -f "$R/after-admit.marker" ] \
   && [ "$(git -C "$LAWH" remote get-url origin 2>/dev/null)" = "$PEER_ORIGIN" ] \
   && [ "$(stamp_origin_hash_of r3d-lateafter)" = "$(sha_of_text "$TARGET_ORIGIN")" ] \
   && grep -qF 'REFUSED' "$R/o/bg/r3d-lateafter.log" 2>/dev/null \
   && saved_ref_reads_ok 1 "$LAWH_PHYS" "$TARGET_ORIGIN" \
   && ! grep -qF 'WORKER_REJECTED' "$R/o/bg/r3d-lateafter.log" 2>/dev/null \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r3d-lateafter.log" 2>/dev/null \
   && [ ! -s "$R/pi.log" ]; then
  ok "R3d a destination change after foreground admission before worker grading gives a durable worker refusal 72 with one target read, zero peer reads and no model turn"
else
  bad "R3d post-admission destination change mishandled (launcher=$_RC worker_rc=$_r3d_rc marker=$([ -f "$R/after-admit.marker" ] && echo yes || echo no) ls=[$(ls_reads_summary)] dest=[$(ls_reads_dest)] log=$(tr '\n' ' ' < "$R/o/bg/r3d-lateafter.log" 2>/dev/null | cut -c1-260) out=$(head -c 200 "$R/r3d-lateafter.out"))"
fi
git -C "$LAWH" remote set-url origin "$TARGET_ORIGIN"
: > "$R/git.log"; rm -f "$R/pi.log" "$R/after-admit.marker"
WORKER_RUN r3d-restored "$LAWH" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && saved_ref_reads_ok 2 "$LAWH_PHYS" "$TARGET_ORIGIN" \
   && grep -qF 'MODEL_TURN=1' "$R/o/bg/r3d-restored.log" 2>/dev/null \
   && ! grep -qF 'WORKER_REJECTED' "$R/o/bg/r3d-restored.log" 2>/dev/null; then
  ok "R3d restoring the destination after the post-admission change permits both checks and a successful inert worker on the target"
else
  bad "R3d restored destination mishandled (rc=$_RC ls=[$(ls_reads_summary)] dest=[$(ls_reads_dest)] log=$(tr '\n' ' ' < "$R/o/bg/r3d-restored.log" 2>/dev/null | cut -c1-240))"
fi

# No configured origin is a stable local state, recorded as none; adding or removing one across either
# grading boundary is refused, and a local read or hash failure is not mistaken for absence.
del_wip "$TARGET_ORIGIN" issue-4152-target; del_wip "$PEER_ORIGIN" issue-4152-peer
add_wip "$PEER_ORIGIN" issue-4152-peer
NWH="$R/r3noorigin-wt"; mk_r3_seed noorigin fix/r3noorigin "$NWH"
NWH_PHYS="$(cd -P -- "$NWH" 2>/dev/null && pwd -P)"
"$REAL_GIT" -C "$NWH" remote remove origin
mk_keyed_brief "$R/brief.md"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3-none "$NWH" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-none.log" 2>/dev/null \
   && [ "$(stamp_origin_hash_of r3-none)" = "none" ]; then
  ok "R3e a worktree with no configured origin launches normally and records origin_hash=none"
else
  bad "R3e no-origin launch mishandled (rc=$_RC stamp=$(stamp_origin_hash_of r3-none) ls=[$(ls_reads_summary)] log=$(tr '\n' ' ' < "$R/o/bg/r3-none.log" 2>/dev/null | cut -c1-220) out=$(head -c 200 "$R/r3-none.out"))"
fi
: > "$R/git.log"; rm -f "$R/pi.log" "$R/none-late.marker"
WORKER_RUN r3-none-late "$NWH" "$R/brief.md" "$R/caller" \
  LATE_ORIGIN_TO="$TARGET_ORIGIN" LATE_ORIGIN_WT="$NWH_PHYS" LATE_ORIGIN_MARKER="$R/none-late.marker"
if [ "$_RC" = 72 ] && [ -f "$R/none-late.marker" ] && [ ! -f "$R/o/bg/r3-none-late.started" ] \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-none-late.log" 2>/dev/null \
   && [ ! -s "$R/pi.log" ] \
   && grep -qiE 'destination|repository' "$R/r3-none-late.out" 2>/dev/null; then
  ok "R3e adding an origin during the foreground check is refused before the worker (none recorded before, digest after)"
else
  bad "R3e added origin during foreground check mishandled (rc=$_RC marker=$([ -f "$R/none-late.marker" ] && echo yes || echo no) ls=[$(ls_reads_summary)] out=$(head -c 220 "$R/r3-none-late.out"))"
fi
"$REAL_GIT" -C "$NWH" remote remove origin
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3-none-restored "$NWH" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-none-restored.log" 2>/dev/null \
   && [ "$(stamp_origin_hash_of r3-none-restored)" = "none" ]; then
  ok "R3e removing the added origin restores the original no-origin launch"
else
  bad "R3e restored no-origin launch mishandled (rc=$_RC stamp=$(stamp_origin_hash_of r3-none-restored) out=$(head -c 200 "$R/r3-none-restored.out"))"
fi
: > "$R/git.log"; rm -f "$R/pi.log" "$R/none-after.marker"
WORKER_RUN r3-none-after "$NWH" "$R/brief.md" "$R/caller" \
  AFTER_ADMIT_ORIGIN_TO="$TARGET_ORIGIN" AFTER_ADMIT_WT="$NWH_PHYS" \
  AFTER_ADMIT_STAMP="$R/o/bg/r3-none-after.started" AFTER_ADMIT_MARKER="$R/none-after.marker"
_r3na_rc="$(cat "$R/o/bg/r3-none-after.rc" 2>/dev/null || true)"
if [ "$_RC" = 75 ] && [ "$_r3na_rc" = 72 ] && [ -f "$R/none-after.marker" ] \
   && [ "$(stamp_origin_hash_of r3-none-after)" = "none" ] \
   && grep -qF 'REFUSED' "$R/o/bg/r3-none-after.log" 2>/dev/null \
   && ! grep -qF 'WORKER_REJECTED' "$R/o/bg/r3-none-after.log" 2>/dev/null \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-none-after.log" 2>/dev/null \
   && [ ! -s "$R/pi.log" ]; then
  ok "R3e adding an origin after foreground admission before worker grading gives a durable refusal 72 and no model turn"
else
  bad "R3e post-admission added origin mishandled (launcher=$_RC worker_rc=$_r3na_rc marker=$([ -f "$R/none-after.marker" ] && echo yes || echo no) log=$(tr '\n' ' ' < "$R/o/bg/r3-none-after.log" 2>/dev/null | cut -c1-240))"
fi
# A local read failure on a no-origin checkout must be refused as unreadable, never recorded `none`.
"$REAL_GIT" -C "$NWH" remote remove origin 2>/dev/null || true
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3-none-readfail "$NWH" "$R/brief.md" "$R/caller" FAIL_ORIGIN_READ_WT="$NWH_PHYS"
if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3-none-readfail.started" ] \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-none-readfail.log" 2>/dev/null \
   && saved_ref_reads_ok 0 "$NWH_PHYS" \
   && grep -qiE 'unreadable.*destination|destination.*unreadable' "$R/r3-none-readfail.out" 2>/dev/null; then
  ok "R3e a local origin read failure on a no-origin checkout is refused (not recorded none) with an unreadable-destination diagnosis"
else
  bad "R3e local origin read failure mishandled (rc=$_RC ls=[$(ls_reads_summary)] out=$(head -c 220 "$R/r3-none-readfail.out"))"
fi
"$REAL_GIT" -C "$NWH" remote set-url origin "$TARGET_ORIGIN" 2>/dev/null \
  || "$REAL_GIT" -C "$NWH" remote add origin "$TARGET_ORIGIN"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3-none-hashfail "$NWH" "$R/brief.md" "$R/caller" \
  PYTHONPATH="$R/pyguard" FAIL_ORIGIN_HASH=1
if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3-none-hashfail.started" ] \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-none-hashfail.log" 2>/dev/null \
   && saved_ref_reads_ok 0 "$NWH_PHYS" \
   && grep -qiE 'unreadable.*destination|destination.*unreadable' "$R/r3-none-hashfail.out" 2>/dev/null; then
  ok "R3e a local origin hash failure is refused before grading with an unreadable-destination diagnosis"
else
  bad "R3e local origin hash failure mishandled (rc=$_RC ls=[$(ls_reads_summary)] out=$(head -c 220 "$R/r3-none-hashfail.out"))"
fi
# Breaking .git after the foreground check on a no-origin checkout: the worker's re-check must refuse
# the broken checkout as unreadable, not admit it as the recorded `none`.
"$REAL_GIT" -C "$NWH" remote remove origin 2>/dev/null || true
: > "$R/git.log"; rm -f "$R/pi.log" "$R/none-break.marker" "$R/o/bg/r3-none-break.started"
WORKER_RUN r3-none-break "$NWH" "$R/brief.md" "$R/caller" \
  AFTER_ADMIT_BREAK_GIT="$NWH_PHYS" \
  AFTER_ADMIT_STAMP="$R/o/bg/r3-none-break.started" \
  AFTER_ADMIT_MARKER="$R/none-break.marker"
_r3nb_rc="$(cat "$R/o/bg/r3-none-break.rc" 2>/dev/null || true)"
if [ "$_RC" = 75 ] && [ "$_r3nb_rc" = 72 ] && [ -f "$R/none-break.marker" ] \
   && [ "$(stamp_origin_hash_of r3-none-break)" = "none" ] \
   && grep -qF 'REFUSED' "$R/o/bg/r3-none-break.log" 2>/dev/null \
   && ! grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-none-break.log" 2>/dev/null \
   && [ ! -s "$R/pi.log" ]; then
  ok "R3e breaking .git after foreground admission on a no-origin checkout gives a durable worker refusal 72 and no model turn"
else
  bad "R3e broken .git mishandled (launcher=$_RC worker_rc=$_r3nb_rc marker=$([ -f "$R/none-break.marker" ] && echo yes || echo no) stamp=$(stamp_origin_hash_of r3-none-break) log=$(tr '\n' ' ' < "$R/o/bg/r3-none-break.log" 2>/dev/null | cut -c1-220))"
fi
# Restore the checkout for the fixtures that follow.
[ -e "$NWH/.git.broken-4152" ] && mv "$NWH/.git.broken-4152" "$NWH/.git" 2>/dev/null || true

# Exact address hashing: the effective origin with spaces and non-ASCII characters is hashed on stdin
# without a trailing newline and is never passed as an argv value to the hash helper.
ODD_ORIGIN="$R/target origin-ñ.git"; ln -sfn "$TARGET_ORIGIN" "$ODD_ORIGIN"
OWH="$R/r3odd-wt"; mk_r3_seed odd fix/r3odd "$OWH"
OWH_PHYS="$(cd -P -- "$OWH" 2>/dev/null && pwd -P)"
"$REAL_GIT" -C "$OWH" remote set-url origin "$ODD_ORIGIN"
: > "$R/py-args.log"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3-odd "$OWH" "$R/brief.md" "$R/caller" \
  PYTHONPATH="$R/pyguard" PY_ORIGIN_MARKER="$ODD_ORIGIN" PY_ORIGIN_LEAK="$R/py-args.log"
if [ "$_RC" = 0 ] && grep -qF 'MODEL_TURN=1' "$R/o/bg/r3-odd.log" 2>/dev/null \
   && [ "$(stamp_origin_hash_of r3-odd)" = "$(sha_of_text "$ODD_ORIGIN")" ] \
   && [ ! -s "$R/py-args.log" ] \
   && saved_ref_reads_ok 2 "$OWH_PHYS" "$ODD_ORIGIN"; then
  ok "R3f an origin with spaces and non-ASCII characters hashes its exact address on stdin, matches both reads and passes no raw address as an argument"
else
  bad "R3f exact origin hashing mishandled (rc=$_RC stamp=$(stamp_origin_hash_of r3-odd) want=$(sha_of_text "$ODD_ORIGIN") args=$([ -s "$R/py-args.log" ] && echo leaked || echo none) ls=[$(ls_reads_summary)] dest=[$(ls_reads_dest)] out=$(head -c 200 "$R/r3-odd.out"))"
fi

# ── R3g (#4152): origin identity isolates global/system config and fails closed on empty/URL-less,
# nested-walk-up and broken config (config.worktree / [include]) ─────────────────────────────────
del_wip "$TARGET_ORIGIN" issue-4152-target; del_wip "$PEER_ORIGIN" issue-4152-peer
mk_keyed_brief "$R/brief.md"

# (a) a global $HOME/.gitconfig origin never overrides the local origin, nor fabricates one for `none`.
printf '[remote "origin"]\n\turl = %s\n' "$PEER_ORIGIN" > "$R/home/.gitconfig"
GGW="$R/r3g-global-wt"; mk_r3_seed global fix/r3gglobal "$GGW"
"$REAL_GIT" -C "$GGW" remote set-url origin "$TARGET_ORIGIN"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-global "$GGW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && [ "$(stamp_origin_hash_of r3g-global)" = "$(sha_of_text "$TARGET_ORIGIN")" ] \
   && [ "$(stamp_origin_hash_of r3g-global)" != "$(sha_of_text "$PEER_ORIGIN")" ]; then
  ok "R3g/global a global \$HOME/.gitconfig origin does not override the checkout's local origin"
else
  bad "R3g/global local origin was overridden (rc=$_RC stamp=$(stamp_origin_hash_of r3g-global) want=$(sha_of_text "$TARGET_ORIGIN") out=$(head -c 200 "$R/r3g-global.out"))"
fi
"$REAL_GIT" -C "$GGW" remote remove origin
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-global-none "$GGW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && [ "$(stamp_origin_hash_of r3g-global-none)" = "none" ]; then
  ok "R3g/global-none a global \$HOME/.gitconfig does not fabricate an origin for a none checkout"
else
  bad "R3g/global-none global origin was fabricated (rc=$_RC stamp=$(stamp_origin_hash_of r3g-global-none) out=$(head -c 200 "$R/r3g-global-none.out"))"
fi
rm -f "$R/home/.gitconfig"

# (b) an empty `url =` refuses as empty-origin (never hashing the literal `origin`); a URL-less
# `[remote "origin"]` resolves as none.
EOW="$R/r3g-empty-wt"; mk_r3_seed empty fix/r3gempty "$EOW"
"$REAL_GIT" -C "$EOW" config remote.origin.url ''
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-empty "$EOW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-empty.started" ] \
   && grep -qF 'empty-origin' "$R/r3g-empty.out" 2>/dev/null; then
  ok "R3g/empty an empty remote.origin.url is refused as unreadable (empty-origin), never hashed"
else
  bad "R3g/empty empty origin mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-empty.out"))"
fi
# A trailing empty `url =` reset after a valid URL is refused as empty-origin: `config --get`
# evaluates the LAST entry, so the earlier URL must never be hashed.
"$REAL_GIT" -C "$EOW" remote set-url origin "$TARGET_ORIGIN"
"$REAL_GIT" -C "$EOW" config --add remote.origin.url ''
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-empty-reset "$EOW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-empty-reset.started" ] \
   && grep -qF 'empty-origin' "$R/r3g-empty-reset.out" 2>/dev/null; then
  ok "R3g/empty-reset a trailing empty url = reset after a valid URL is refused as unreadable (empty-origin), never hashing the earlier URL"
else
  bad "R3g/empty-reset trailing empty url reset mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-empty-reset.out"))"
fi
# A whitespace-only `url = "   "` is refused as empty-origin (`tr -d '[:space:]'` strips it for the
# check while `$_u` stays byte-exact for the sha256 that is never reached).
"$REAL_GIT" -C "$EOW" config --replace-all remote.origin.url "$TARGET_ORIGIN"
"$REAL_GIT" -C "$EOW" config remote.origin.url '   '
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-empty-ws "$EOW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-empty-ws.started" ] \
   && grep -qF 'empty-origin' "$R/r3g-empty-ws.out" 2>/dev/null; then
  ok "R3g/empty-ws a whitespace-only remote.origin.url is refused as unreadable (empty-origin), never hashed"
else
  bad "R3g/empty-ws whitespace-only origin mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-empty-ws.out"))"
fi
"$REAL_GIT" -C "$EOW" config --unset remote.origin.url 2>/dev/null || true
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-urlless "$EOW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && [ "$(stamp_origin_hash_of r3g-urlless)" = "none" ]; then
  ok "R3g/urlless a URL-less [remote \"origin\"] resolves as none, never hashing the literal 'origin'"
else
  bad "R3g/urlless URL-less remote mishandled (rc=$_RC stamp=$(stamp_origin_hash_of r3g-urlless) out=$(head -c 200 "$R/r3g-urlless.out"))"
fi

# (c) removing the .git file of a NESTED linked worktree fails closed instead of walking up to the
# enclosing primary (whose origin would otherwise be admitted).
NGP="$R/r3g-nested"; git init -q "$NGP"
git -C "$NGP" checkout -q -b main 2>/dev/null || true
git -C "$NGP" -c user.email=t@t -c user.name=t commit -q --allow-empty -m nested
git -C "$NGP" remote add origin "$TARGET_ORIGIN"
git -C "$NGP" worktree add -q -b fix/nested "$NGP/.worktrees/nwt" main
NGW="$NGP/.worktrees/nwt"
rm -f "$NGW/.git"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-nested "$NGW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-nested.started" ] \
   && grep -qF 'origin-read' "$R/r3g-nested.out" 2>/dev/null; then
  ok "R3g/nested a nested linked worktree whose .git vanished fails closed (origin-read), never walking up to the primary"
else
  bad "R3g/nested nested walk-up mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-nested.out"))"
fi

# (d) a broken [include] or config.worktree refuses as unreadable (origin-read), never `none`; a
# valid [include] still resolves.
BIW="$R/r3g-include-wt"; mk_r3_seed include fix/r3ginclude "$BIW"
"$REAL_GIT" -C "$BIW" remote remove origin
printf 'not valid [[[\n' > "$R/broken-include.cfg"
"$REAL_GIT" -C "$BIW" config --add include.path "$R/broken-include.cfg"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-include-broken "$BIW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-include-broken.started" ] \
   && grep -qF 'origin-read' "$R/r3g-include-broken.out" 2>/dev/null; then
  ok "R3g/include-broken a broken [include] is refused as unreadable (origin-read), never none"
else
  bad "R3g/include-broken broken include mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-include-broken.out"))"
fi
BIVW="$R/r3g-include-valid-wt"; mk_r3_seed incvalid fix/r3gincvalid "$BIVW"
"$REAL_GIT" -C "$BIVW" remote remove origin
printf '[remote "origin"]\n\turl = %s\n' "$TARGET_ORIGIN" > "$R/valid-include.cfg"
"$REAL_GIT" -C "$BIVW" config --add include.path "$R/valid-include.cfg"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-include-valid "$BIVW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && [ "$(stamp_origin_hash_of r3g-include-valid)" = "$(sha_of_text "$TARGET_ORIGIN")" ]; then
  ok "R3g/include-valid a valid [include] supplying the origin still resolves and hashes"
else
  bad "R3g/include-valid valid include mishandled (rc=$_RC stamp=$(stamp_origin_hash_of r3g-include-valid) out=$(head -c 200 "$R/r3g-include-valid.out"))"
fi
BCW="$R/r3g-wtcfg-wt"; mk_r3_seed wtcfg fix/r3gwtcfg "$BCW"
"$REAL_GIT" -C "$BCW" remote remove origin
"$REAL_GIT" -C "$BCW" config extensions.worktreeConfig true
BCW_GD="$("$REAL_GIT" -C "$BCW" rev-parse --absolute-git-dir 2>/dev/null)"
[ -n "$BCW_GD" ] && [ -d "$BCW_GD" ] && printf 'not valid [[[\n' > "$BCW_GD/config.worktree"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-wtcfg-broken "$BCW" "$R/brief.md" "$R/caller"
if [ -n "$BCW_GD" ] && [ -f "$BCW_GD/config.worktree" ] \
   && [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-wtcfg-broken.started" ] \
   && grep -qF 'origin-read' "$R/r3g-wtcfg-broken.out" 2>/dev/null; then
  ok "R3g/wtcfg-broken a broken config.worktree is refused as unreadable (origin-read), never none"
else
  bad "R3g/wtcfg-broken broken config.worktree mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-wtcfg-broken.out"))"
fi
VCW="$R/r3g-wtcfg-valid-wt"; mk_r3_seed wtcfgvalid fix/r3gwtcfgvalid "$VCW"
"$REAL_GIT" -C "$VCW" remote remove origin
"$REAL_GIT" -C "$VCW" config extensions.worktreeConfig true
"$REAL_GIT" -C "$VCW" config --worktree remote.origin.url "$TARGET_ORIGIN"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-wtcfg-valid "$VCW" "$R/brief.md" "$R/caller"
if [ "$_RC" = 0 ] && [ "$(stamp_origin_hash_of r3g-wtcfg-valid)" = "$(sha_of_text "$TARGET_ORIGIN")" ]; then
  ok "R3g/wtcfg-valid a valid config.worktree supplying the origin still resolves and hashes"
else
  bad "R3g/wtcfg-valid valid config.worktree mishandled (rc=$_RC stamp=$(stamp_origin_hash_of r3g-wtcfg-valid) out=$(head -c 200 "$R/r3g-wtcfg-valid.out"))"
fi

# (e) legacy $GIT_COMMON_DIR/remotes/origin, branches/origin, insteadOf=origin, and remote.origin.vcs must never pass as `none`
LRW="$R/r3g-legacy-remote-wt"; mk_r3_seed lrleg fix/r3glrleg "$LRW"
"$REAL_GIT" -C "$LRW" remote remove origin
LR_CGD="$("$REAL_GIT" -C "$LRW" rev-parse --git-common-dir 2>/dev/null)"
case "$LR_CGD" in /*) ;; *) LR_CGD="$LRW/$LR_CGD" ;; esac
mkdir -p "$LR_CGD/remotes" "$LR_CGD/branches"
: > "$LR_CGD/remotes/origin"
: > "$R/git.log"; rm -f "$R/pi.log"
WORKER_RUN r3g-legacy-remotes "$LRW" "$R/brief.md" "$R/caller"
rm -f "$LR_CGD/remotes/origin"
if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-legacy-remotes.started" ] \
   && grep -qF 'origin-read' "$R/r3g-legacy-remotes.out" 2>/dev/null; then
  ln -s "$R/no-such-branch-remote" "$LR_CGD/branches/origin"
  : > "$R/git.log"; rm -f "$R/pi.log"
  WORKER_RUN r3g-legacy-branches "$LRW" "$R/brief.md" "$R/caller"
  rm -f "$LR_CGD/branches/origin"
  if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-legacy-branches.started" ] \
     && grep -qF 'origin-read' "$R/r3g-legacy-branches.out" 2>/dev/null; then
    "$REAL_GIT" -C "$LRW" config "url.${PEER_ORIGIN}.insteadOf" origin
    : > "$R/git.log"; rm -f "$R/pi.log"
    WORKER_RUN r3g-legacy-insteadof "$LRW" "$R/brief.md" "$R/caller"
    "$REAL_GIT" -C "$LRW" config --unset-all "url.${PEER_ORIGIN}.insteadOf" 2>/dev/null || true
    if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-legacy-insteadof.started" ] \
       && grep -qF 'origin-read' "$R/r3g-legacy-insteadof.out" 2>/dev/null; then
      "$REAL_GIT" -C "$LRW" config remote.origin.vcs helper
      : > "$R/git.log"; rm -f "$R/pi.log"
      WORKER_RUN r3g-legacy-vcs "$LRW" "$R/brief.md" "$R/caller"
      "$REAL_GIT" -C "$LRW" config --unset-all remote.origin.vcs 2>/dev/null || true
      if [ "$_RC" = 72 ] && [ ! -f "$R/o/bg/r3g-legacy-vcs.started" ] \
         && grep -qF 'origin-read' "$R/r3g-legacy-vcs.out" 2>/dev/null; then
        ok "R3g/legacy-remote legacy remotes/origin, branches/origin, insteadOf=origin, and remote.origin.vcs refuse as unreadable (origin-read), never none"
      else
        bad "R3g/legacy-remote remote.origin.vcs mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-legacy-vcs.out"))"
      fi
    else
      bad "R3g/legacy-remote insteadOf=origin mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-legacy-insteadof.out"))"
    fi
  else
    bad "R3g/legacy-remote branches/origin mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-legacy-branches.out"))"
  fi
else
  bad "R3g/legacy-remote remotes/origin mishandled (rc=$_RC out=$(head -c 200 "$R/r3g-legacy-remotes.out"))"
fi

echo "T9 — ledger_rows distinguishes absent, unreadable, and readable ledgers without shell diagnostics"
T9DIR="$TMP/ledger-rows"; mkdir -p "$T9DIR"
_t9abs="$(ledger_rows "$T9DIR/absent.tsv" 2>"$T9DIR/absent.err")"
if [ "$_t9abs" = "0" ] && [ ! -s "$T9DIR/absent.err" ]; then
  ok "an absent ledger reads as 0 rows with no shell diagnostic"
else
  bad "absent ledger read '$_t9abs' (stderr: '$(cat "$T9DIR/absent.err" 2>/dev/null)')"
fi
_t9dir="$T9DIR/is-a-dir"; mkdir -p "$_t9dir"
_t9unr="$(ledger_rows "$_t9dir" 2>"$T9DIR/unreadable.err")"
if [ "$_t9unr" = "UNREADABLE" ] && [ ! -s "$T9DIR/unreadable.err" ]; then
  ok "an existing unreadable ledger is reported as UNREADABLE, never read as 0 rows"
else
  bad "unreadable existing ledger read '$_t9unr' (stderr: '$(cat "$T9DIR/unreadable.err" 2>/dev/null)')"
fi
printf 'a\nb\n' > "$T9DIR/readable.tsv"
_t9rd="$(ledger_rows "$T9DIR/readable.tsv" 2>"$T9DIR/readable.err")"
if [ "$_t9rd" = "2" ] && [ ! -s "$T9DIR/readable.err" ]; then
  ok "a readable ledger returns its exact row count"
else
  bad "readable ledger read '$_t9rd' (stderr: '$(cat "$T9DIR/readable.err" 2>/dev/null)')"
fi

echo "T10 — #4704 prfix dispatch writes a scope marker + cgroup scope that survives setsid -f"
O10="$TMP/o10"
PRB="$TMP/prfix-probe.sh"
cat > "$PRB" <<'PROBE'
#!/usr/bin/env bash
set -u
O="${O:?}"
{
  printf 'scope_id=%s\n' "${PRFIX_SCOPE_ID:-}"
  printf 'scope_file=%s\n' "${PRFIX_SCOPE_FILE:-}"
  printf 'cgroup_env=%s\n' "${PRFIX_SCOPE_CGROUP:-}"
  printf 'parent_env=%s\n' "${PRFIX_SCOPE_PARENT_CGROUP:-}"
  if [ -n "${PRFIX_SCOPE_FILE:-}" ] && [ -f "$PRFIX_SCOPE_FILE" ]; then
    printf 'marker_scope=%s\n' "$(awk -F= '$1=="scope"{print $2; exit}' "$PRFIX_SCOPE_FILE")"
    printf 'marker_uid=%s\n' "$(awk -F= '$1=="uid"{print $2; exit}' "$PRFIX_SCOPE_FILE")"
  fi
  cat /proc/self/cgroup 2>/dev/null || true
} > "$O/bg/prfix-probe.out"
if command -v setsid >/dev/null 2>&1; then
  setsid -f bash -c 'env -u KIND -u PRFIX_SCOPE_FILE bash -c '\''cat /proc/self/cgroup > "$1/bg/prfix-detached.out" 2>/dev/null; printf "scope_id=%s\n" "${PRFIX_SCOPE_ID:-}" >> "$1/bg/prfix-detached.out"; printf "scope_file=%s\n" "${PRFIX_SCOPE_FILE:-}" >> "$1/bg/prfix-detached.out"; printf "fd=%s\n" "$(readlink "/proc/$$/fd/219" 2>/dev/null || true)" >> "$1/bg/prfix-detached.out"'\'' _ "$O"' >/dev/null 2>&1 || true
  i=0; while [ ! -s "$O/bg/prfix-detached.out" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i+1)); done
fi
PROBE
mkO "$O10" "echo '[stub] prfix probe ran' >> \"\$2\"; bash '$PRB'"
out10="$(run_dispatch "$O10" 4 p10 "$WT" "$BRIEF" 30 prfix 2>&1)"; rc10=$?
if [ "$rc10" = 0 ]; then ok "prfix dispatch succeeds (rc=0)"; else bad "prfix dispatch failed (rc=$rc10: $out10)"; fi
if [ -f "$O10/bg/p10.prfix-scope" ] && grep -q '^scope=eldato-prfix-' "$O10/bg/p10.prfix-scope" \
   && grep -qx "uid=$(id -u)" "$O10/bg/p10.prfix-scope"; then
  ok "prfix dispatch wrote its scope marker (scope=eldato-prfix-*, uid=$(id -u))"
else
  bad "prfix scope marker missing or malformed"
fi
if grep -q '^scope_id=eldato-prfix-' "$O10/bg/prfix-probe.out" 2>/dev/null \
   && grep -q '^marker_scope=eldato-prfix-' "$O10/bg/prfix-probe.out" 2>/dev/null; then
  ok "worker inherited PRFIX_SCOPE_ID and the marker path"
else
  bad "worker did not inherit the prfix scope identity"
fi
if grep -q '^cgroup_env=$' "$O10/bg/prfix-probe.out" 2>/dev/null \
   && grep -q '^parent_env=$' "$O10/bg/prfix-probe.out" 2>/dev/null; then
  ok "dispatcher did not export cgroup paths to the worker environment"
else
  bad "dispatcher exported PRFIX_SCOPE_CGROUP/PRFIX_SCOPE_PARENT_CGROUP into the worker env"
fi
if command -v setsid >/dev/null 2>&1; then
  if grep -q '^scope_id=eldato-prfix-' "$O10/bg/prfix-detached.out" 2>/dev/null \
     && grep -q '^scope_file=$' "$O10/bg/prfix-detached.out" 2>/dev/null; then
    ok "setsid -f + env -u KIND -u PRFIX_SCOPE_FILE descendant still carries PRFIX_SCOPE_ID"
  else
    bad "setsid -f descendant lost PRFIX_SCOPE_ID or kept an exported env marker path"
  fi
  if [ -d /proc/$$/fd ]; then
    if grep -q '^fd=.*\.prfix-scope$' "$O10/bg/prfix-detached.out" 2>/dev/null; then
      ok "inherited-fd lease survives setsid -f + env scrub"
    else
      bad "inherited-fd lease was not visible to the setsid -f descendant"
    fi
  fi
  if grep -q 'cgroup=.*eldato-prfix-' "$O10/bg/p10.prfix-scope" 2>/dev/null; then
    if grep -q '/eldato-prfix-' "$O10/bg/prfix-detached.out" 2>/dev/null; then
      ok "setsid -f + env -u KIND descendant stays in the eldato-prfix-* cgroup scope"
    else
      bad "setsid -f descendant left the prfix cgroup scope"
    fi
  fi
fi
if [ ! -e "$O2/bg/t2.prfix-scope" ]; then
  ok "a bg (non-prfix) dispatch writes no prfix scope marker"
else
  bad "a bg dispatch wrote a prfix scope marker"
fi

echo "T11 — #5051 real spawn-gate resolves PI_LANE_PROVIDER=codex from ENV_FILE without clobbering REPO"
O11="$TMP/o11"; H11="$TMP/home11"; B11="$TMP/bin11"; WT11="$TMP/wt11"
mkdir -p "$O11/bg" "$O11/state" "$O11/gh-rest" "$H11/.config/gh" "$B11" "$WT11"
git init -q --bare "$TMP/origin11.git" 2>/dev/null || bad "T11 fixture bare origin init failed"
git -C "$WT11" init -q 2>/dev/null || bad "T11 fixture git init failed"
git -C "$WT11" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init 2>/dev/null || bad "T11 fixture commit failed"
git -C "$WT11" remote add origin https://github.com/daniel-ospina/demo.git
git -C "$WT11" config url."$TMP/origin11.git".insteadOf https://github.com/daniel-ospina/demo.git
cp "$HERE/spawn-gate.sh" "$O11/spawn-gate.sh"
cp "$HERE/repo-slug.sh" "$O11/repo-slug.sh"
cp "$HERE/lane-bound.sh" "$O11/lane-bound.sh" 2>/dev/null || true
cp "$HERE/lane_registry.py" "$O11/lane_registry.py" 2>/dev/null || true
cp "$HERE/capacity.sh" "$O11/capacity.sh" 2>/dev/null || true
cp "$HERE/gh-auth.sh" "$O11/gh-auth.sh" 2>/dev/null || true
cat > "$O11/gh-rest/gh" <<'FGH11'
#!/usr/bin/env bash
case "$*" in
  *"auth status"*) exit 0 ;;
  *"state=open"*"--jq length"*) echo "0"; exit 0 ;;
  *"state=closed"*"merged_at"*) date +%s; exit 0 ;;
  *) echo "[]"; exit 0 ;;
esac
FGH11
chmod +x "$O11/gh-rest/gh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$O11/brief-gate.sh"
printf '#!/usr/bin/env bash\ncase "$1" in --section) echo "RESEARCH FIRST: INTERNAL: stub" ;; --delivery-brief) printf "COMMIT\n- **PR:** stub\n" ;; esac\nexit 0\n' > "$O11/reviewer-preflight.sh"
printf '%s\n' 'apply_gate_policy() { GP_MODE=bypassed; }' > "$O11/gate-policy.sh"
cat > "$B11/codex" <<'FCX11'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$NB11_ARGV"
printf 'REPO=%s\nCLAIM_REPO=%s\n' "${REPO:-}" "${CLAIM_REPO:-}" > "$NB11_ENV"
cat >/dev/null
sleep 3
echo "CLEAN 0 findings"
FCX11
chmod +x "$B11/codex"
cat > "$H11/keys.env" <<'KF11'
export PI_LANE_PROVIDER=codex
export PI_LANE_MODEL=gpt-6.2-sol
export REPO=/wrong/from-keys
export CLAIM_REPO=/wrong/from-keys
export MAX_LOAD=1
KF11
out11="$(env -u RECV_HARNESS_DIR -u AGENT_INFRA_PATH -u CELL_HOME -u PI_LANE_PROVIDER -u PI_LANE_MODEL \
  -u REPO -u CLAIM_REPO -u WORKTREE -u GH_REPO \
  HOME="$H11" TMPDIR="$TMPDIR" ENV_FILE="$H11/keys.env" \
  O="$O11" O_WORK="$O11" NB_START_SETTLE=2 \
  CODEX_BIN="$B11/codex" NB11_ARGV="$TMP/t11.argv" NB11_ENV="$TMP/t11.env" \
  LANE_PREFLIGHT=0 LANE_REGISTRY=0 MAX_LOAD=999999 MEM_MIN_AVAIL_MB=1 \
  DISK_MIN_FREE_MB=1 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0 \
  bash "$DISPATCH" t11 "$WT11" "$BRIEF" 30 2>&1)"; rc11=$?
pid11="$(cat "$O11/bg/t11.pid" 2>/dev/null || echo)"
[ -n "$pid11" ] && PIDS+=("$pid11")
for _i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  [ -s "$O11/bg/t11.rc" ] && break
  sleep 0.25
done
if [ "$rc11" = 0 ]; then ok "T11a dispatch succeeds with real spawn-gate + ENV_FILE codex"; else bad "T11a expected rc=0, got $rc11: $out11"; fi
if grep -qF 'provider=codex model=gpt-6.2-sol' "$O11/bg/t11.log" 2>/dev/null; then
  ok "T11b nonblocking-dispatch launched codex/gpt-6.2-sol from ENV_FILE"
else
  bad "T11b expected codex/gpt-6.2-sol in log: $(cat "$O11/bg/t11.log" 2>/dev/null)"
fi
WT_REAL_11="$(cd -P "$WT11" && pwd -P)"
if grep -qxF "REPO=$WT_REAL_11" "$TMP/t11.env" 2>/dev/null && grep -qxF "CLAIM_REPO=$WT_REAL_11" "$TMP/t11.env" 2>/dev/null; then
  ok "T11c ENV_FILE did not clobber REPO/CLAIM_REPO in the worker"
else
  bad "T11c unexpected worker REPO/CLAIM_REPO: $(cat "$TMP/t11.env" 2>/dev/null)"
fi

echo "I1 — the existing dispatcher cases never selected the competing ambient controller"
if [ ! -e "$COMPETING_CONTROLLER/marker" ]; then
  ok "fixture-only dispatch: the competing ambient controller's marker is untouched"
else
  bad "the competing ambient controller WAS executed — O_WORK leaked past the fixture"
fi

echo
echo "── $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || exit 1
