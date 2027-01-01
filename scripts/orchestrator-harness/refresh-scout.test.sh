#!/usr/bin/env bash
# refresh-scout.test.sh — the regression contract for agent-infra#1736.
#
# THE DEFECT. `refresh-candidates.sh` — the step that provisions the dispatch scout and refills the
# dispatch backlog — hardcoded a TORTOISE-shaped repo: `uv sync --extra embeddings --extra parity`
# (`embeddings`/`parity` are tortoise extras, and the target may have no `pyproject.toml` at all)
# and tortoise's `tools/collision_preflight.py` (which agent-infra does not carry). A cell pointed
# at a non-Python repo therefore aborted EVERY cycle, and because orch-loop.sh runs this script in a
# BACKGROUNDED subshell the non-zero exit could not fail the loop: the controller reported RUNNING
# with `lanes: 0` forever — a cell that looks alive and can only merge. Measured 2026-10-14 on the
# first cmux cloud cell pointed at agent-infra: `No 'pyproject.toml' found`.
#
# HOW THESE CHECKS ARE WRITTEN. Every check drives the SHIPPED script (or the shipped orch-loop.sh
# block, extracted verbatim) — never a re-implementation, which would pass on the broken copy too.
# The scout worktree is pre-created as a plain directory, so no real `git worktree`, network, uv or
# gh is touched: `gh` is a stub, `uv` is a stub pinned through SCOUT_UV, and `HOME` is a sandbox so
# the real tortoise checkout is never discovered by the fallback resolver.
#
# ⛔ WHY SCOUT_UV, NOT JUST A PATH STUB (agent-infra#1748 review). The shipped script used to
# hard-prepend /opt/homebrew/bin:/usr/local/bin, so a stub merely placed first in the CALLER's PATH
# was outranked by a real `uv` in those dirs — on the cmux cell (`/usr/local/bin/uv`) and on any
# Homebrew macOS box this suite silently ran the REAL `uv sync --extra …` (network, `.venv`
# writes), failed 4 checks, and reported a false "33 PASS". The script now appends those dirs and
# resolves `uv` through `${SCOUT_UV:-uv}`, so the stub below is authoritative regardless of what
# the host has installed.
#
# Run:  bash scripts/orchestrator-harness/refresh-scout.test.sh

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REFRESH="$HERE/refresh-candidates.sh"
LOOP="$HERE/orch-loop.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL+1)); echo "  ❌ $1"; }
ck()  { if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1"; fi; }
# mut <out-path> — produce a MUTATION COPY of the shipped script by running the Python program on stdin
# (`python3 - "$REFRESH" <out-path>`). Returns 0 only when the copy was WRITTEN; on a drifted anchor, on
# a NO-OP revert, or on anything else it prints ONE line and removes the partial file.
# ⛔ WHY THIS EXISTS (#2956 review, cosmetic). These controls guarded themselves with bare `assert`
# statements, so a control whose anchor had moved died with a PYTHON TRACEBACK — and a `src.replace()`
# that matched nothing wrote a copy IDENTICAL to the shipped script, i.e. a control that proves nothing
# while the suite still prints `ok`. A traceback is not a diagnosis and a vacuous control is not a
# control; both are now one clean ❌ on the arm's own `ck` line.
mut() {
  local out="$1" err
  if err="$(python3 - "$REFRESH" "$out" 2>&1)"; then
    [ -s "$out" ] && return 0
    err="the mutation program wrote nothing"
  fi
  rm -f "$out"
  echo "  (control not produced: ${err//$'\n'/ })"
  return 1
}
T="$(mktemp -d "${TMPDIR:-/tmp}/refresh-scout.XXXXXX")"
trap 'rm -rf "$T"' EXIT
echo "==> refresh-candidates scout-provisioning contract ($HERE)"

[ -f "$REFRESH" ] || { echo "  ❌ missing $REFRESH"; exit 1; }

# mk_gh_wrapper <case-dir> — present a stub's answer in the shape `gh api -i` REALLY produces (#1962).
# The shipped helper reads response HEADERS (`Link`, which is how it tells "the collection ended on a
# page boundary" from "the body vanished") as well as the body, so a stub that printed a bare JSON
# array would exercise nothing: the helper would split at a separator that is not there and read an
# empty body — measured, every listing came back with 0 rows. The case-specific answer stays in
# `gh.body`, untouched; this wrapper only adds the header block and passes stdout/stderr/rc through.
mk_gh_wrapper() {
  cat > "$1/bin/gh" <<'SH'
#!/bin/bash
d="$(cd "$(dirname "$0")" && pwd)"
if [ "$1" = api ] && [ "$2" = -i ]; then
  shift 2
  out="$("$d/gh.body" api "$@" 2>"$d/.gh.err")"; rc=$?
  [ -s "$d/.gh.err" ] && cat "$d/.gh.err" >&2
  rm -f "$d/.gh.err"
  [ "$rc" -eq 0 ] || exit "$rc"
  # An EMPTY answer emits headers and NO body — exactly what a 204 looks like. Appending a newline to
  # an empty answer would make a 1-byte body that the helper must read as "not a JSON array".
  if [ -n "$out" ]; then
    printf 'HTTP/2.0 200 OK\r\ncontent-type: application/json\r\n\r\n%s\n' "$out"
  else
    printf 'HTTP/2.0 204 No Content\r\ncontent-type: application/json\r\n\r\n'
  fi
  exit 0
fi
exec "$d/gh.body" "$@"
SH
  chmod +x "$1/bin/gh"
}

# mk_case <name> — a sandbox whose scout worktree already EXISTS as a plain dir (so the shipped
# script skips `git worktree add` and does not need a repo/remote). Sets $D.
D=""
mk_case() {
  D="$T/$1"; mkdir -p "$D/home" "$D/bin" "$D/o" "$D/repo/.worktrees/dispatch-scout"
  # `gh` succeeds and lists NOTHING: the reaper then sees a readable, empty answer (which it is
  # entitled to reap against) and the pool comes out empty unless a case stubs otherwise.
  printf '#!/bin/bash\nexit 0\n' > "$D/bin/gh.body"; chmod +x "$D/bin/gh.body"
  mk_gh_wrapper "$D"
  # ── a REAL git repo with a REAL (local, bare) origin, and the running registry (agent-infra#1850) ─
  # The pre-flight now reads `refs/claims/*` from the TARGET repo's origin before it certifies an
  # issue CLEAN, so the sandbox has to be a repo with an origin or every case would take the
  # "registry not installed" fallback and the gate below would never be exercised. The origin is a
  # bare dir in the sandbox: real git semantics (refs, fetch, ls-remote exit codes) and no network.
  # `$D/o/claims.sh` is the RUNNING copy — install.sh seeds it into $O — so the gate reads the same
  # file the daemon would.
  git init -q --bare "$D/origin.git"
  git init -q "$D/repo"
  git -C "$D/repo" remote add origin "$D/origin.git"
  cp "$HERE/claims.sh" "$D/o/claims.sh"
}
# mk_issue_claim <dir> <issue> <lease-seconds-from-now> — push a live issue claim to the sandbox
# origin, minted by the SHIPPED claims.sh (so the sandbox cannot drift from the real claim format).
# ⛔ NOT `CLAIM_REPO=… . claims.sh`: a variable assignment PREFIXING the `.` builtin is a TEMPORARY
# environment for that one command and bash RESTORES the variable afterwards, so the functions the
# sourced file defined see CLAIM_REPO UNSET — `_git` then dies with `CLAIM_REPO: unbound variable`
# under `set -u`, `_claim_commit` returns empty (its stderr is swallowed), and an empty commit in a
# `"$c:refs/…"` refspec is a DELETE, not a create. Assign in a SEPARATE statement.
mk_issue_claim() {   # <dir> <issue> <lease-seconds-from-now> [<owner-host>]
  local d="$1" n="$2" ttl="$3" who="${4:-peerbox}" c
  c="$( cd "$d/repo" || exit 1
        CLAIM_REPO="$d/repo"; CLAIM_OWNER_HOST="$who"; export CLAIM_REPO CLAIM_OWNER_HOST
        . "$HERE/claims.sh"
        _claim_commit "$who" "$(( $(date +%s) + ttl ))" )"
  [ -n "$c" ] || return 1
  git -C "$d/repo" push -q origin "$c:refs/claims/issue-$n"
}
# mk_t3_issue_claim <dir> <issue> <lease-seconds-from-now> — a live T3-owned issue claim (#4995).
mk_t3_issue_claim() {
  local d="$1" n="$2" ttl="$3" c
  c="$( cd "$d/repo" || exit 1
        CLAIM_REPO="$d/repo"; export CLAIM_REPO
        . "$HERE/claims.sh"
        _claim_commit "peerbox:t3:thread-xyz" "$(( $(date +%s) + ttl ))" )"
  [ -n "$c" ] || return 1
  git -C "$d/repo" push -q origin "$c:refs/claims/issue-$n"
}
# rf <dir> <refresh|check> [KEY=VAL ...] — runs the SHIPPED script hermetically; $OUT/$RC.
# RF_PATH overrides the constructed PATH for the one case that must have no `uv` on it. The ambient
# provisioning knobs are CLEARED every run, so a case's own values are the only ones in play and an
# operator's exported TORTOISE_REPO/TORTOISE/SCOUT_UV cannot leak into the sandbox.
# ⛔ $OR IS CLEARED TOO (agent-infra#1935 review). Every fixture here builds a bare LOCAL origin
# (`git init -q --bare "$D/origin.git"`), and `resolve_repo` tolerates a local-path origin only while
# the queue target is UNDECLARED (`OR_DECLARED=0`): a DECLARED $OR cannot be proven by a path, so it
# is refused. An operator's shell exporting $OR (a cell's keys.env does — measured on this box) then
# turned 114 arms of this suite red for a reason that has nothing to do with provisioning. A case
# that WANTS a declared target sets `OR=` on its own invocation (the acme/widget arms do), so
# clearing the ambient value costs nothing and makes the shard deterministic on any box.
#
# ⛔ CLEARING `$OR` IS NOT ENOUGH — THE MARKER FORCES THE SAME REFUSAL ON ITS OWN (#2953 lane,
# 2026-11-11, MEASURED on a fleet lane box). `refresh-candidates.sh` reads TWO knobs: `$OR_FROM_ENV`
# and the loop's declaration marker `OR_OPERATOR_DECLARED` (`orch-loop.sh:193-195` EXPORTS that marker
# on every cell, `1` when the operator named the target). `OR_DECLARED=1` survives a cleared `$OR`, and
# `OR` then FALLS BACK to `daniel-ospina/tortoise` — so a box whose env carries the marker refused
# every local-path fixture at `resolve_repo` (rc=3, a stage ABOVE the behaviour under test):
#
#     PASS=261 FAIL=221
#     ❌ (p1) --check does NOT fail a stale-tracking-ref FULL checkout (rc=3)
#     [refresh] NOT PROVISIONABLE: $REPO is …/repo, whose 'origin' is the local path …/origin.git —
#       it cannot prove it is a checkout of $OR (daniel-ospina/tortoise), and $OR was DECLARED
#
# Those 221 include (p1)/(p2), the arms that pin #2956's fix — so on the box the fleet actually runs
# this suite on, the shard could not discriminate the regression it exists for. The sibling suite paid
# for the same lesson in #3174 and clears BOTH; this one cleared only `$OR`.
# ⛔ THE CLEAR LIST IS WRITTEN ONCE, HERE, and every invocation site uses it (agent-infra#3174 review:
# two verbatim copies is how one copy drifts). A new ambient provisioning knob goes in this array and
# nowhere else; `(h)` exports both `$OR` knobs into the suite precisely so a drift reddens an arm
# instead of quietly making 221 of them meaningless. A case that WANTS a knob still sets it on its own
# invocation — GNU `env` applies `KEY=VAL` AFTER `-u KEY`, so the case's value is the one the pass sees.
OUT=""; RC=0
SCOUT_CLEAR=(-u TORTOISE_REPO -u TORTOISE -u SCOUT_UV -u SCOUT_PY -u SCOUT_UV_EXTRAS
             -u SCOUT_LOCK_STALE_SECS -u GH_HOST -u CELL_HOME -u GH_CONFIG_DIR
             -u OR -u OR_OPERATOR_DECLARED -u ORCH_QUESTION_TRIAGE
             -u ORCH_QUESTION_RECEIPT_REMOTE -u ORCH_QUESTION_RECEIPT_DIR
             -u ORCH_QUESTION_RECEIPT_HOST)
rf() {
  local dir="$1" mode="$2"; shift 2
  # `RF_LIMIT` overrides the candidate window (argv, which the shipped script reads as `$LIMIT`).
  # Only one case uses it, to prove a fixture's skip arm is REACHABLE when the window is wide — the
  # non-vacuity control for “the stop outranks the walk-past”.
  local args=("${RF_LIMIT:-6}"); [ "$mode" = check ] && args=(--check)
  local paths="${RF_PATH:-$dir/bin:$PATH}"
  # #4993: default to a stub owner-question helper returning NONE (exit 0 JSON); cases that need
  # the real gate override ORCH_QUESTION_TRIAGE in "$@" (GNU env applies later assignments last).
  if [ ! -f "$dir/bin/question-triage-stub.py" ]; then
    printf '%s\n' '#!/usr/bin/env python3' \
      'print('"'"'{"exit_code": 0, "found": false, "count": 0, "receipts": [], "authoritative": true, "lookup_status": "canonical"}'"'"')' \
      > "$dir/bin/question-triage-stub.py"
  fi
  OUT="$(env "${SCOUT_CLEAR[@]}" \
          HOME="$dir/home" PATH="$paths" REPO="$dir/repo" O="$dir/o" \
          ORCH_QUESTION_TRIAGE="$dir/bin/question-triage-stub.py" "$@" \
          bash "$REFRESH" "${args[@]}" 2>&1)"
  RC=$?
}
# mk_tool <path> — a stand-in pre-flight tool that answers CLEAN. Records argv + cwd when
# $TOOL_LOG is exported, so precedence and the `--repo .` cwd can be asserted.
mk_tool() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<'PY'
#!/usr/bin/env python3
import os, sys
log = os.environ.get("TOOL_LOG")
if log:
    with open(log, "a") as fh:
        fh.write("%s|%s\n" % (os.getcwd(), " ".join(sys.argv[1:])))
print("VERDICT: CLEAN")
PY
  chmod +x "$1"
}
# mk_gh_rest <case-dir> [issue-number] — the `gh` stub the SHIPPED refresh now talks to (#1962).
#   * The listings are REST: `gh api repos/…/issues…` / `…/pulls…` answer with REST objects, because
#     that is what the shipped script asks for. The GraphQL VERB forms (`gh issue list`, `gh pr list`)
#     are REFUSED with the cell's own message — a stub that still answered those would pass on the
#     PRE-FIX script too, so it could not tell the two transports apart at all.
#   * <issue-number> puts ONE unassigned, non-epic P0-blocker row in the pool; with no argument the
#     pool is genuinely EMPTY (a readable answer, not a failed read).
#   * `auth token` answers (a credential is stored) and `gh api rate_limit` reports a HEALTHY REST
#     bucket against a STARVED GraphQL one — the exact asymmetry the fix exists for.
#   * <issue-numbers> is a COMMA LIST, so a case can put more than one row in the pool (the release
#     rotation needs four). A single number still works — `mk_gh_one_issue` passes one.
#   * <pr-head-ref> makes the pulls listing answer with ONE PR whose head ref is that branch, which is
#     the only way a case can exercise the `pr` keep-fact (agent-infra#2183). The REST shape is
#     `[{"head":{"ref":…}}]` because `rest_list pulls … --jq '.[]|.head.ref'` projects exactly that.
mk_gh_rest() {
  local d="$1" nums="${2:-}" pref="${3:-}" rows='[]' pulls='[]' n first=1
  if [ -n "$nums" ]; then
    rows='['
    for n in ${nums//,/ }; do
      [ "$first" -eq 1 ] || rows="$rows,"
      first=0
      rows="$rows{\"number\":$n,\"title\":\"a pool candidate\",\"assignees\":[]}"
    done
    rows="$rows]"
  fi
  [ -n "$pref" ] && pulls="[{\"head\":{\"ref\":\"$pref\"}}]"
  cat > "$d/bin/gh.body" <<SH
#!/bin/bash
case "\$1 \$2" in
  "auth token") exit 0 ;;
  *" rate_limit"*) printf '%s\n' '{"resources":{"core":{"remaining":4321},"graphql":{"remaining":0}}}' ;;
  *"/pulls?"*) printf '%s\n' '$pulls' ;;        # the reaper's branch list (readable; empty by default)
  *"labels=P0-blocker"*) printf '%s\n' '$rows' ;;
  *"/issues?"*) printf '[]\n' ;;
  *) case "\$*" in
       "issue list"*|'pr list'*) echo 'GraphQL: API rate limit already exceeded for user ID 81560491.' >&2; exit 1 ;;
     esac
     printf '[]\n' ;;
esac
SH
  # ⛔ THE FILE JUST WRITTEN IS `gh.body`, NOT `gh` (review, measured): `chmod +x "$d/bin/gh"` here is
  # a no-op on a file `mk_gh_wrapper` immediately OVERWRITES (and then chmods itself), so the stub
  # escaped only by inheriting `mk_case`'s mode through `cat >`.
  chmod +x "$d/bin/gh.body"
  mk_gh_wrapper "$1"
}

# mk_tmux <dir> [lane-number ...] — a `tmux` stub. The reaper asks PATH-resolved `tmux ls -F` for the
# live `lane-N` sessions, so a stub in the case's bin dir is what the shipped code actually reads.
# With no numbers it answers "no sessions" (the harness's own ordinary state).
mk_tmux() {
  local d="$1"; shift
  { echo '#!/bin/bash'
    local n
    for n in "$@"; do printf 'printf "lane-%%s\\n" %s\n' "$n"; done
    echo 'exit 0'; } > "$d/bin/tmux"
  chmod +x "$d/bin/tmux"
}
# mk_git_fail <dir> — a `git` that fails ONLY on `ls-remote`, i.e. exactly the claim registry's read
# (`claims.sh`'s `_git` resolves `git` by bare name, so this intercepts it). Everything else is the
# real git, so the rest of the pass is unaffected: the point is an UNANSWERABLE registry, not a broken
# box. `claim_issue_preflight` maps a non-zero rc to INCOMPLETE, which the filter must treat as
# `claim-unknown` (keep + count) and never as freedom.
mk_git_fail() {
  local real; real="$(command -v git)"
  cat > "$1/bin/git" <<SH
#!/bin/bash
for a in "\$@"; do [ "\$a" = ls-remote ] && exit 128; done
exec "$real" "\$@"
SH
  chmod +x "$1/bin/git"
}
# mk_mktemp_fail <dir> <token> — a `mktemp` that refuses ONLY templates containing <token> and
# delegates every other argv to the REAL mktemp (the same shape as mk_git_fail for `git ls-remote`).
# It is the deterministic way to reach "the helper could not be created": the shipped script calls
# mktemp for the REST tempdir AND for the release sort, and only the second one is the state under
# test. Without it that branch needs a read-only /tmp or a full disk, i.e. it is never graded.
mk_mktemp_fail() {
  local real; real="$(command -v mktemp)"
  mkdir -p "$1/bin"
  cat > "$1/bin/mktemp" <<SH
#!/bin/bash
for a in "\$@"; do
  case "\$a" in *$2*) exit 1 ;; esac
done
exec "$real" "\$@"
SH
  chmod +x "$1/bin/mktemp"
}
# mk_tool_surface <path> <verdict> <surface-name> — a pre-flight that answers <verdict> and prints the
# producer's own `INCOMPLETE SURFACES` block naming <surface-name>, plus an `ADVISORY SURFACES` line
# that must NOT be mistaken for a failure. This is the vendored producer's documented stdout shape.
mk_tool_surface() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<PY
#!/usr/bin/env python3
print("VERDICT: $2")
print("INCOMPLETE SURFACES")
print("  [$3] claim gate: the FLEET BOARD could not answer")
print("ADVISORY SURFACES")
print("  [open PRs] looked fine")
PY
  chmod +x "$1"
}
# mk_uv_ok <dir> — a `uv` stub that RECORDS its argv and produces a runnable interpreter.
mk_uv_ok() {
  cat > "$1/bin/uv" <<EOF
#!/bin/bash
echo "\$*" >> "$1/uv-args"
mkdir -p .venv/bin
printf '#!/bin/bash\\nprintf "VERDICT: CLEAN\\\\n"\\n' > .venv/bin/python
chmod +x .venv/bin/python
exit 0
EOF
  chmod +x "$1/bin/uv"
}
# mk_old_python <path> — a python SHIM standing in for an interpreter OLDER than the pre-flight
# tool's minimum (3.12). It answers the version probe with a <3.12 answer and reproduces the tool's
# own guard (exit 3, NO `VERDICT`) for anything else — exactly what tortoise's
# tools/collision_preflight.py does under a 3.9/3.10 interpreter (tortoise #5128). Pinned through
# SCOUT_PY, so the case is deterministic even on a host whose /usr/local/bin/python3 is >=3.12.
mk_old_python() {
  cat > "$1" <<'SH'
#!/bin/bash
case "$1" in
  -c) case "${2:-}" in *version_info*) exit 1 ;; *) exit 0 ;; esac ;;
esac
echo "collision-preflight: requires Python >= 3.12 (got 3.9) — run it as \`uv run python tools/collision_preflight.py\`" >&2
exit 3
SH
  chmod +x "$1"
}
# mk_home_tool <path> — a pre-flight stand-in that answers CLEAN and RECORDS the HOME it ran under
# ($HOMELOG). "Which home did the pre-flight actually see?" is a property of the environment, and a
# suite that only inspects the script's own text cannot answer it.
mk_home_tool() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<'PY'
#!/usr/bin/env python3
import os
if os.environ.get("HOMELOG"):
    with open(os.environ["HOMELOG"], "a") as fh:
        fh.write("%s\n" % os.environ.get("HOME", ""))
print("VERDICT: CLEAN")
PY
  chmod +x "$1"
}
# mk_gh_noauth <case-dir> — a `gh` that answers the pool queries but is NOT authenticated. The
# gh-backed ISSUE/PR surfaces DECIDE a verdict; the git-read branches/worktrees are BLOCKING (a ref
# naming the issue forces a COLLISION) and the local-branch terminal lookup is itself a gh call that
# fails closed — so an unauthenticated gh is the environment the live cells actually had
# (measured 2026-10-16: `gh auth status` fails under HOME=/home/ubuntu and succeeds under
# HOME=/tmp/cell-home, on the same cell).
mk_gh_noauth() {
  cat > "$1/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth status") echo "To get started with GitHub CLI, please run: gh auth login" >&2; exit 1 ;;
  "auth token") echo "no oauth token found for github.com" >&2; exit 1 ;;
esac
# #1962: the pool query is a REST call now, so the row is answered on the REST URL.
case "$*" in *"labels=P0-blocker"*) printf '[{"number":42,"title":"a pool candidate","assignees":[]}]\n' ;; esac
exit 0
SH
  chmod +x "$1/bin/gh"
  mk_gh_wrapper "$1"
}
# mk_gh_stale_token <case-dir> — a gh with a STORED-BUT-UNVALIDATABLE credential: `auth status`
# exits 1 with the REAL output gh 2.97.0 prints behind a dead proxy (measured: `HTTPS_PROXY=
# http://127.0.0.1:1 gh auth status --hostname github.com` → "The token in ~/.config/gh/hosts.yml is
# invalid."), while `auth token` — an OFFLINE lookup of the stored credential — succeeds, and the API
# call fails with the SAME transport error (no HTTP status). This is the TRANSIENT case: the prose is
# exactly what a rejected credential prints, so a text-match discriminator cannot tell them apart —
# only the API's own answer can, and an unreachable API answers with no status at all.
mk_gh_stale_token() {
  cat > "$1/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth status")
    cat >&2 <<'EOM'
  X Failed to log in to github.com account nobody (~/.config/gh/hosts.yml)
  - Active account: true
  - The token in ~/.config/gh/hosts.yml is invalid.
EOM
    exit 1 ;;
  "auth token") exit 0 ;; # OFFLINE lookup succeeds: a credential IS stored
  *"api "*) echo 'Get "https://api.github.com/rate_limit": proxyconnect tcp: dial tcp 127.0.0.1:1: connect: connection refused' >&2; exit 1 ;;
esac
case "$*" in *"labels=P0-blocker"*) printf '[{"number":42,"title":"a pool candidate","assignees":[]}]\n' ;; esac
exit 0
SH
  chmod +x "$1/bin/gh"
  mk_gh_wrapper "$1"
}
# mk_gh_rejected <case-dir> — a gh with a STORED-BUT-REJECTED credential: `auth status` exits 1 with
# the SAME prose a dead proxy prints (so a prose matcher cannot tell them apart), `auth token` — an
# OFFLINE lookup — SUCCEEDS, and the ONLY thing separating it from an outage is the API's own answer:
# `gh api … rate_limit` prints `gh: Bad credentials (HTTP 401)` and exits 1 (measured on gh 2.97.0).
# A rejected credential is permanent — a retry cannot change it — so it MUST latch the marker rather
# than stay a silent transient, which is how a cell stays MERGE-ONLY while reporting RUNNING (#1736).
mk_gh_rejected() {
  cat > "$1/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth status")
    cat >&2 <<'EOM'
  X Failed to log in to github.com account nobody (~/.config/gh/hosts.yml)
  - Active account: true
  - The token in ~/.config/gh/hosts.yml is invalid.
EOM
    exit 1 ;;
  "auth token") exit 0 ;; # OFFLINE lookup succeeds: a credential IS stored
  *"api "*) echo 'gh: Bad credentials (HTTP 401)' >&2; exit 1 ;;
esac
case "$*" in *"labels=P0-blocker"*) printf '[{"number":42,"title":"a pool candidate","assignees":[]}]\n' ;; esac
exit 0
SH
  chmod +x "$1/bin/gh"
  mk_gh_wrapper "$1"
}
# mk_degraded_tool <path> — what the REAL pre-flight answers when its gh surfaces are unreadable:
# `VERDICT: COLLISION` (measured on the cells — a LANDED issue came back as a COLLISION under
# HOME=/home/ubuntu). The caller cannot tell that apart from a real collision, which is the whole
# reason an unreadable environment has to be refused BEFORE the tool is asked. Records argv.
mk_degraded_tool() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<'PY'
#!/usr/bin/env python3
import os, sys
if os.environ.get("TOOL_LOG"):
    with open(os.environ["TOOL_LOG"], "a") as fh:
        fh.write("%s|%s\n" % (os.getcwd(), " ".join(sys.argv[1:])))
print("VERDICT: COLLISION")
PY
  chmod +x "$1"
}

# ── 1) a repo with NO pyproject.toml must PROCEED, not abort (the measured defect) ──────────────
# Tortoise's tool is resolved through the fallback, and the venv step is skipped because it is
# genuinely NOT APPLICABLE — not because a failure was swallowed. The `uv` stub exits 99 and
# records, so "skipped" is proven by uv never being invoked.
mk_case no-pyproject
mk_tool "$D/tort/tools/collision_preflight.py"
printf '#!/bin/bash\necho "UV-WAS-CALLED $*" >> "%s/uv-args"\nexit 99\n' "$D" > "$D/bin/uv"; chmod +x "$D/bin/uv"
rf "$D" refresh TORTOISE_REPO="$D/tort" SCOUT_UV="$D/bin/uv"
[ "$RC" -eq 0 ] && ok "no pyproject.toml: the refresh PROCEEDS (rc=0, was an abort every cycle)" \
                || bad "no pyproject.toml: rc=$RC (want 0) — output: $OUT"
case "$OUT" in
  *"no pyproject.toml"*"skipping"*) ok "no pyproject.toml: the skip is NAMED as not-applicable" ;;
  *) bad "no pyproject.toml: the not-applicable skip is not reported — output: $OUT" ;;
esac
case "$OUT" in
  *"ABORT"*) bad "no pyproject.toml: still ABORTS — output: $OUT" ;;
  *) ok "no pyproject.toml: no ABORT (the silent-loop defect is gone)" ;;
esac
[ ! -e "$D/uv-args" ] && ok "no pyproject.toml: the venv step was NOT RUN (uv never invoked)" \
                      || bad "no pyproject.toml: uv was invoked — $(cat "$D/uv-args")"

# ── 1b) the bare-python3 fallback is VERSION-GATED (agent-infra#1748 review P1) ─────────────────
# The pre-flight tool refuses a <3.12 interpreter with exit 3 and NO `VERDICT` (tortoise #5128).
# Nothing here used to check the version, so a cell whose `python3` was the macOS CLT 3.9 shim (or
# Ubuntu 22.04's 3.10) had `--check` print CHECK OK, the refresh queue nothing and exit 0, and no
# `.refresh-blocked` marker written — merge-only and silent. On the PRE-FIX code SCOUT_PY did not
# exist, so the assertions below fail there (the real interpreter ran and the tool "answered").
mk_case old-python
mk_tool "$D/tort/tools/collision_preflight.py"
mk_old_python "$D/bin/oldpy"
rf "$D" check TORTOISE_REPO="$D/tort" SCOUT_PY="$D/bin/oldpy"
[ "$RC" -eq 3 ] && ok "--check: an interpreter older than the tool's minimum is REFUSED (rc=3)" \
               || bad "--check: accepted an old interpreter — rc=$RC — $OUT"
case "$OUT" in
  *"CHECK OK"*) bad "--check: printed CHECK OK for an old interpreter" ;;
  *) ok "--check: no CHECK OK for an old interpreter" ;;
esac
case "$OUT" in
  *"Python >= 3.12"*) ok "--check: the refusal names the tool's minimum (Python >= 3.12)" ;;
  *) bad "--check: the refusal does not name the minimum — output: $OUT" ;;
esac

# ── 1c) `--check` must REFUSE a box with NO jq (agent-infra#1962) ────────────────────────────────
# The listings are assembled with jq, so its absence is PERMANENT and LOCAL: `--check` used to print
# CHECK OK, cloud-cell-bringup.sh started the cell, and every refresh then reported
# `queue=UNREADABLE` forever — the "a cell that can only merge, and looks healthy" shape this check
# exists to refuse. One of the two guards this change added that had no assertion at all (measured:
# deleting it left the suite GREEN (measured), which is why the case exists).
# ⛔ DRIVEN AS AN EXTRACTED BLOCK, NOT through `--check`, because a fixture CANNOT build a jq-less
# box for the shipped entrypoint: the script re-appends `/opt/homebrew/bin:/usr/local/bin` to
# whatever PATH it is given (refresh-candidates.sh:88), and on a Homebrew Mac that is where jq lives.
# The two host-shaped alternatives were measured and BOTH fail: a PATH farm plus the raw `/bin` finds
# `/bin/jq` on any usrmerged distro (`/bin -> usr/bin`, so the exclusion is defeated by the second
# segment and the CI runner is RED), and a farm alone is still outranked by the appended dirs. The
# `uv` lens already paid for this exact trap — see SCOUT_UV / agent-infra#1748 just above. The block
# below is the shipped guard VERBATIM, so deleting the guard fails this case; a missing extraction is
# a FAILURE, never a skip.
# ⛔ THE END ANCHOR IS THE *NEXT SECTION*, not the guard's own output line: an anchor inside the
# block makes a harmless reword of that line run the extraction to EOF, where `command -v jq` matches
# `rest_list`'s own probe far below — the "guard present" branch then executes the whole script and
# the case fails for a reason that has nothing to do with jq (measured: 3 red assertions reading
# `MODE: unbound variable`). The independent marker cannot be moved by editing the guard, the size
# bound refuses an over-run, and the discriminator is the guard's own verdict text.
awk '/^  # ⛔ jq IS A PREREQUISITE OF THE LISTING READ/{f=1} f{print} f&&/^  # ── the CROSS-BOX CLAIM REGISTRY/{exit}' "$REFRESH" \
  | sed '$d' > "$T/jqguard.sh"
if [ -s "$T/jqguard.sh" ] && [ "$(wc -l < "$T/jqguard.sh")" -le 20 ] \
   && grep -q 'NOT PROVISIONABLE' "$T/jqguard.sh"; then
  # A wrapper, because the block ends in `return` and names the script's own exit code.
  { printf 'set -u\nEXIT_NOT_PROVISIONABLE=3\ncmd_check_jq() {\n'; cat "$T/jqguard.sh"; printf '}\ncmd_check_jq\n'; } > "$T/jqguard-run.sh"
  # An EMPTY PATH dir: `command -v jq` is unsatisfiable for real, with nothing host-dependent in it.
  # bash itself is invoked by absolute path, so an empty PATH cannot stop the driver running.
  NOJQ="$T/nojq-path"; mkdir -p "$NOJQ"
  OUTJ="$(PATH="$NOJQ" "$(command -v bash)" "$T/jqguard-run.sh" 2>&1)"; rcj=$?
  [ "$rcj" -eq 3 ] && ok "--check: a box WITHOUT jq is REFUSED by the guard (rc=3, not the transient retry code)" \
                  || bad "--check: the jq guard returned rc=$rcj (want 3) on a jq-less PATH — output: $OUTJ"
  case "$OUTJ" in
    *"NOT PROVISIONABLE"*jq*) ok "--check: the no-jq refusal is NOT PROVISIONABLE and names jq" ;;
    *) bad "--check: no NOT-PROVISIONABLE/jq verdict on a box with no jq — output: $OUTJ" ;;
  esac
  case "$OUTJ" in
    *"install jq"*) ok "--check: the no-jq refusal prescribes the fix (install jq)" ;;
    *) bad "--check: the no-jq refusal names no remedy — output: $OUTJ" ;;
  esac
  # ⛔ A jq THAT RESOLVES BUT DOES NOT RUN IS REFUSED TOO (#1962 review, MEASURED). The probe is by
  # EXECUTION, so a passing `command -v` is not a verdict: driven here with a jq that exits 1 — the
  # shape of a shim whose tool is missing (exit 127) or a wrong-architecture binary. This case exists
  # because the PRESENCE form read green against exactly this fixture: it printed `CHECK OK` rc=0 and
  # the helper then refused every page. Reverting the probe to `command -v` fails THIS assertion and
  # leaves the no-jq case above green, so the two cases pin different questions.
  BJ="$T/jqbroken"; mkdir -p "$BJ"
  printf '#!/bin/bash\nexit 1\n' > "$BJ/jq"; chmod +x "$BJ/jq"
  OUTB="$(PATH="$BJ" "$(command -v bash)" "$T/jqguard-run.sh" 2>&1)"; rcb=$?
  [ "$rcb" -eq 3 ] && ok "--check: a jq that RESOLVES but cannot RUN is REFUSED (rc=3, not a transient retry) — the probe is by execution, not presence" \
                  || bad "--check: a jq that cannot run returned rc=$rcb (want 3) — output: $OUTB"
else
  bad "the --check jq guard could not be extracted from the shipped refresh-candidates.sh (deleted, or its anchor moved)"
fi
# (run) the same interpreter on the refresh path must be PERMANENT (rc=3), so orch-loop.sh writes
# the merge-only marker instead of the script exiting 0 with an empty backlog.
mk_case old-python-run
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_old_python "$D/bin/oldpy"
# Seed a sentinel so "nothing queued" is DISCRIMINATING — an empty file cannot distinguish "nothing
# was queued" from "the backlog was clobbered" (the pattern used by the LANDED case below).
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh SCOUT_PY="$D/bin/oldpy"
[ "$RC" -eq 3 ] && ok "old interpreter (run): rc=3 (PERMANENT — a marker, not a silent 0)" \
               || bad "old interpreter (run): rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE"*) ok "old interpreter (run): the refusal is LOUD and named" ;;
  *) bad "old interpreter (run): no NOT PROVISIONABLE verdict — output: $OUT" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "old interpreter (run): queued candidates — $(cat "$D/o/candidates.txt" 2>/dev/null)" ;;
  *99*) ok "old interpreter (run): nothing is queued (seed 99 intact, #42 absent)" ;;
  *) bad "old interpreter (run): the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac

# ── 1c) a pre-flight that REFUSES TO RUN is PERMANENT, not a per-issue "no verdict" (#1748 P1) ──
# The tool's EXIT_USAGE (3) reports an unusable environment with NO `VERDICT` line. Absorbing that
# into the `*)` arm left the script exiting 0 and no marker written: RUNNING with `lanes: 0`. The
# stub reproduces exit 3 exactly. On the PRE-FIX code the `*)` arm runs and rc is 0.
mk_case preflight-usage
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
import sys
print("collision-preflight: simulated usage/environment failure", file=sys.stderr)
raise SystemExit(3)
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in *"labels=P0-blocker"*) printf '[{"number":42,"title":"a pool candidate","assignees":[]}]\n' ;; esac
exit 0
SH
chmod +x "$D/bin/gh"
# Seed a sentinel so "nothing queued" is DISCRIMINATING (see the LANDED case below).
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh
[ "$RC" -eq 3 ] && ok "pre-flight exits 3 (no VERDICT): the refresh is PERMANENT rc=3, not a silent 0" \
               || bad "pre-flight exits 3: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE"*) ok "pre-flight exits 3: the refusal is LOUD and named" ;;
  *) bad "pre-flight exits 3: no NOT PROVISIONABLE verdict — output: $OUT" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "pre-flight exits 3: queued candidates — $(cat "$D/o/candidates.txt" 2>/dev/null)" ;;
  *99*) ok "pre-flight exits 3: nothing is queued (seed 99 intact, #42 absent)" ;;
  *) bad "pre-flight exits 3: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac

# ── 1d) THE PRE-FLIGHT'S ENVIRONMENT IS A PRECONDITION, NOT A PER-CANDIDATE RESULT ─────────────
# The measured defect (2026-10-16, live cells). `cloud-cell-bringup.sh` documents friction #1
# (`cmux vm exec` runs as user `cmux` with HOME=/home/ubuntu, which is NOT created on the image) and
# repairs it IN ITS OWN PROCESS — a repair that cannot cross a process boundary, in a cell whose
# controller is not always started by bring-up. The refresh is what actually runs the pre-flight, so
# the repair belongs here too. Two failures are pinned below, each of which the pre-fix script
# absorbs silently:
#   (1) an UNUSABLE HOME  -> gh is unauthenticated there ($HOME/.config/gh), so the tool answers from
#                            partial evidence: measured on the cells, `VERDICT: COLLISION` ("a peer
#                            owns it") for an issue whose true verdict was `LANDED`. A collision is
#                            an ordinary answer, so the cell logs 309 collisions, ZERO clean verdicts,
#                            an empty backlog and `lanes: 0` — for ever, while reporting RUNNING.
#   (2) gh NOT AUTHENTICATED -> the same degradation, one layer in.
# Both cases fail on the PRE-FIX code for the right reason: it runs the tool anyway and reports an
# empty backlog as a healthy result.
echo; echo "── an unusable HOME is repaired by the refresh itself (the pre-flight's real precondition) ──"
mk_case home-unusable
mk_home_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
printf '#!/bin/bash\ncase "$*" in *"labels=P0-blocker"*) printf "[{\\"number\\":42,\\"title\\":\\"a pool candidate\\",\\"assignees\\":[]}]\\n" ;; esac\nexit 0\n' > "$D/bin/gh.body"
chmod +x "$D/bin/gh"
rf "$D" refresh HOME="$D/no-such-home" CELL_HOME="$D/cellhome" HOMELOG="$D/homelog"
[ "$RC" -eq 0 ] && ok "unusable HOME: the refresh still proceeds (rc=0)" \
                || bad "unusable HOME: rc=$RC — output: $OUT"
case "$OUT" in
  *"is not a writable directory"*) ok "unusable HOME: the substitution is NAMED, not silent" ;;
  *) bad "unusable HOME: no substitution reported — output: $OUT" ;;
esac
[ -d "$D/cellhome" ] && ok "unusable HOME: the cell home was created (self-heal)" \
                     || bad "unusable HOME: the cell home was never created"
[ "$(cat "$D/homelog" 2>/dev/null)" = "$D/cellhome" ] \
  && ok "unusable HOME: the pre-flight RAN under the writable home (HOME=$D/cellhome)" \
  || bad "unusable HOME: the pre-flight ran under '$(cat "$D/homelog" 2>/dev/null)' — a verdict from an unusable HOME is the defect"

# The other direction, so the repair cannot silently move a HOME that works: a writable HOME is used
# VERBATIM and no substitution is reported.
echo; echo "── a writable HOME is used verbatim (the repair is a no-op on a normal box) ──"
mk_case home-ok
mk_home_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
printf '#!/bin/bash\ncase "$*" in *"labels=P0-blocker"*) printf "[{\\"number\\":42,\\"title\\":\\"a pool candidate\\",\\"assignees\\":[]}]\\n" ;; esac\nexit 0\n' > "$D/bin/gh.body"
chmod +x "$D/bin/gh"
rf "$D" refresh HOMELOG="$D/homelog"
[ "$(cat "$D/homelog" 2>/dev/null)" = "$D/home" ] \
  && ok "writable HOME: the caller's HOME reached the tool unchanged" \
  || bad "writable HOME: the tool saw '$(cat "$D/homelog" 2>/dev/null)' instead of $D/home"
case "$OUT" in
  *"is not a writable directory"*) bad "writable HOME: a working HOME was reported as unusable" ;;
  *) ok "writable HOME: no substitution line" ;;
esac

echo; echo "── an unauthenticated gh REFUSES the pass instead of degrading every candidate ──"
mk_case gh-noauth
mk_degraded_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_noauth "$D"
# Seed a sentinel so "nothing queued" is DISCRIMINATING (see the LANDED case below).
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh TOOL_LOG="$D/tool-log"
# The MEASURED symptom is not a crash: an unreadable environment makes every candidate read as
# "a peer owns it", which is an ordinary answer. Pre-fix this case exits 0 having queued nothing and
# having logged a COLLISION for #42 — indistinguishable from a busy queue on a healthy cell.
case "$OUT" in
  *"collision — a peer owns it"*) bad "gh unauthenticated: a DEGRADED collision was reported as a real verdict" ;;
  *) ok "gh unauthenticated: no degraded collision is passed off as a real verdict" ;;
esac
[ "$RC" -eq 3 ] && ok "gh unauthenticated: rc=3 (PERMANENT — a marker, not a silent 0)" \
               || bad "gh unauthenticated: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE"*) ok "gh unauthenticated: the refusal is LOUD and named" ;;
  *) bad "gh unauthenticated: no NOT PROVISIONABLE verdict — output: $OUT" ;;
esac
case "$OUT" in
  *"HOME=$D/home"*) ok "gh unauthenticated: the refusal names the HOME the pre-flight would use" ;;
  *) bad "gh unauthenticated: the refusal does not name HOME — output: $OUT" ;;
esac
[ ! -e "$D/tool-log" ] && ok "gh unauthenticated: refused BEFORE spending on the pre-flight" \
                       || bad "gh unauthenticated: the pre-flight ran anyway — $(cat "$D/tool-log" 2>/dev/null)"
case "$OUT" in
  *"checked "*"backlog now"*) bad "gh unauthenticated: still reported a healthy empty backlog" ;;
  *) ok "gh unauthenticated: no \"checked N; backlog now 0\" over an unjudged pool" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "gh unauthenticated: queued candidates — $(cat "$D/o/candidates.txt" 2>/dev/null)" ;;
  *99*) ok "gh unauthenticated: nothing is queued (seed 99 intact, #42 absent)" ;;
  *) bad "gh unauthenticated: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac

# ── the host is READ from gh, never hardcoded ───────────────────────────────────────
# The pre-flight hands gh a host-LESS repo slug, so gh chooses the host, and the ONLY faithful probe
# is one that names none either. A stub is exactly the right instrument here: this one resolves the
# host the way gh does (GH_HOST, else the ONE configured host, else github.com — measured on gh
# 2.97.0) from the case's own hosts.yml, and refuses any call that names a different one. So the case
# fails the moment the script assumes a host: with a GHES-only config the pre-fix `--hostname
# github.com` finds no credential and latches the PERMANENT marker on an environment that can dispatch
# perfectly well (#1853 review). Reported already once: a `--json hosts`-derived host named the WRONG
# host for a two-GHES config and for a GHES config with GH_TOKEN set.
echo; echo "── the probe lets gh choose the host, rather than assuming github.com ──"
mk_case ghes-host
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mkdir -p "$D/home/.config/gh"
printf 'ghe.example.com:\n    oauth_token: x\n    user: n\n' > "$D/home/.config/gh/hosts.yml"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
# This stub's own model of gh's default host: GH_HOST, else the ONE configured host, else github.com.
CFG="${GH_CONFIG_DIR:-$HOME/.config/gh}/hosts.yml"
HOST="${GH_HOST:-}"
if [ -z "$HOST" ]; then
  n=$(grep -cE '^[^[:space:]#][^:]*:' "$CFG" 2>/dev/null || true)
  if [ "${n:-0}" = 1 ]; then HOST=$(grep -E '^[^[:space:]#][^:]*:' "$CFG" | head -1 | tr -d ':')
  else HOST=github.com; fi
fi
# A call that NAMES a host must name the one gh resolves. (The shipped script must name none at all;
# this arm exists so the pre-fix `--hostname github.com` is refused here rather than silently accepted.)
case "$*" in
  *"--hostname "*) named="${*##*--hostname }"; named="${named%% *}"
    if [ "$named" != "$HOST" ]; then printf 'no oauth token found for %s\n' "$named" >&2; exit 1; fi ;;
esac
# Only the configured enterprise host is authenticated in this case.
[ "$HOST" = github.com ] && { printf 'no oauth token found for github.com\n' >&2; exit 1; }
# The listings are REST (#1962). Answer them from the same authenticated host — otherwise the pool
# read fails and this case would be measuring the POOL instead of the host probe it exists for.
case "$*" in *"repos/"*) printf '[]\n'; exit 0 ;; esac
printf '{"resources":{}}\n'
exit 0
SH
chmod +x "$D/bin/gh"
rf "$D" refresh GH_LOG="$D/gh-log"
[ "$RC" -eq 0 ] && ok "GHES host: a cell gh is configured for an enterprise host is NOT refused" \
               || bad "GHES host: rc=$RC (want 0) — the probe assumed a host — output: $OUT"
grep -q -- '--hostname' "$D/gh-log" 2>/dev/null \
  && bad "GHES host: the probe NAMED a host — gh must choose it — '$(tr '\n' ' ' < "$D/gh-log" 2>/dev/null)'" \
  || ok "GHES host: no host is named — gh resolves it, so the probe cannot disagree with the pre-flight"
grep -q 'auth token' "$D/gh-log" 2>/dev/null \
  && ok "GHES host: the credential question is asked of gh" \
  || bad "GHES host: gh was never asked for a credential — '$(tr '\n' ' ' < "$D/gh-log" 2>/dev/null)'"

# ── an unreadable pool listing is NOT an empty backlog ───────────────────────────────────────────
# Each pool query records its OWN failure, so the abort fires whether the pool came out empty or NOT.
# The partial case below is the one a mere emptiness test misses: one tier's query fails while another
# returns rows, leaving a non-empty pool that silently drops a whole priority tier — the #8465
# priority inversion. Both shapes must abort LOUDLY and TRANSIENTLY: nothing here knows which host
# would come back, and a marker only a human can clear must not be latched on a guess (#1853 review).
echo; echo "── an unreadable pool listing is not an empty backlog ──"
mk_case pool-unreadable
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth token"*) exit 0 ;; # a credential IS stored
  # #1962: the listings are REST, so an unreadable HOST is modelled on `gh api`, not on the GraphQL
  # verb forms. A stub that failed `issue list` would leave every tier READ here and prove nothing.
  *"/issues?"*) echo 'gh: could not resolve host: ghe.example.com' >&2; exit 1 ;;
  *"repos/"*) printf '[]\n'; exit 0 ;;
esac
printf '{"resources":{}}\n'
exit 0
SH
chmod +x "$D/bin/gh"
rf "$D" refresh
[ "$RC" -eq 1 ] && ok "unreadable pool: rc=1 (TRANSIENT — the ambiguous case never latches the permanent marker)" \
               || bad "unreadable pool: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"candidate pool listing FAILED"*) ok "unreadable pool: the abort is LOUD and says the listing failed" ;;
  *) bad "unreadable pool: no refusal — output: $OUT" ;;
esac
case "$OUT" in
  *"P0-blocker"*) ok "unreadable pool: the abort names WHICH tier could not be read" ;;
  *) bad "unreadable pool: the abort does not name the tier — output: $OUT" ;;
esac
case "$OUT" in
  *"checked 0; backlog now"*) bad "unreadable pool: still reported a healthy empty backlog" ;;
  *) ok "unreadable pool: no \"checked N; backlog now 0\" over an unreadable pool" ;;
esac

# The PARTIAL shape: `.pool` is NON-EMPTY, so an emptiness test cannot see it.
echo; echo "── a PARTIALLY read pool is not a backlog (one tier failed, another returned rows) ──"
mk_case pool-partial
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth token"*) exit 0 ;;
  # #1962: each tier is a REST call carrying its own `labels=` filter, so "one tier failed and another
  # answered" is modelled on the URL the shipped script actually requests.
  *"labels=P0-blocker"*) echo 'gh: jq: error (at <stdin>:1): cannot index string' >&2; exit 1 ;;
  *"labels=P1-severe"*) printf '[{"number":4242,"title":"a pool candidate","assignees":[]}]\n'; exit 0 ;;
  *"repos/"*) printf '[]\n'; exit 0 ;;
esac
printf '{"resources":{}}\n'
exit 0
SH
chmod +x "$D/bin/gh"
rf "$D" refresh
[ "$RC" -eq 1 ] && ok "partial pool: rc=1 (TRANSIENT — a missing tier is not a short backlog)" \
               || bad "partial pool: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"P0-blocker"*) ok "partial pool: the abort names the tier that failed" ;;
  *) bad "partial pool: the abort does not name the failing tier — output: $OUT" ;;
esac
case "$OUT" in
  *"backlog now 1"*|*"+#4242"*) bad "partial pool: acted on a pool it could not read — output: $OUT" ;;
  *) ok "partial pool: the readable tier's issue is NOT queued as if the pool were complete" ;;
esac

# ── THE POOL'S READ STATE: EMPTY, PARTIAL and UNREADABLE are three DIFFERENT readings ────────
# agent-infra#1931. The refusals above were already correct, but the LOG could not tell them apart:
# a cell whose pool listing failed refused on 131 consecutive passes and dispatched nothing while 15
# PRs sat open, and every cycle line still read `backlog=0` — the same line a fleet with nothing to
# do prints. A layer that cannot see must not report an empty queue, so each outcome is now a NAMED
# state, persisted (with the epoch of the read) for the controller's heartbeat line.
# ⛔ NOT ONE of these assertions can pass on the pre-fix script: there is no `queue=` token anywhere
# in its output, it persists no state file, and it reports a PARTIAL read with the identical sentence
# it uses for a TOTAL one — i.e. the distinction these tests exist for does not exist there.
echo; echo "── the pool read state: EMPTY vs PARTIAL vs UNREADABLE, and never EMPTY by accident ──"

# (a) NO tier could be read -> UNREADABLE, and explicitly NOT EMPTY.
mk_case state-unreadable
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth token"*) exit 0 ;;
  *"/issues?"*) echo 'gh: API rate limit exceeded' >&2; exit 1 ;;
  *"repos/"*) printf '[]\n'; exit 0 ;;
esac
printf '{"resources":{}}\n'
exit 0
SH
chmod +x "$D/bin/gh"
rf "$D" refresh
[ "$RC" -eq 1 ] && ok "state/unreadable: refused TRANSIENT (rc=1) — a failed read is never a green 'nothing to do'" \
               || bad "state/unreadable: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"queue=UNREADABLE"*) ok "state/unreadable: the output SAYS queue=UNREADABLE" ;;
  *) bad "state/unreadable: the output never names the state — output: $OUT" ;;
esac
case "$OUT" in
  *"queue=EMPTY"*) bad "state/unreadable: a read that FAILED was reported as EMPTY — output: $OUT" ;;
  *) ok "state/unreadable: a failed read is NOT collapsed into EMPTY" ;;
esac
case "$(head -1 "$D/o/state/queue-state" 2>/dev/null)" in
  "UNREADABLE "*) ok "state/unreadable: the state is persisted for the heartbeat (state/queue-state)" ;;
  *) bad "state/unreadable: no state persisted — '$(head -1 "$D/o/state/queue-state" 2>/dev/null)'" ;;
esac

# (b) SOME tiers read, others not -> PARTIAL, naming what could not be read. It is a SUBSET, so it is
#     NOT the same reading as (a), and it still queues nothing.
mk_case state-partial
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth token"*) exit 0 ;;
  *"labels=P0-blocker"*) echo 'gh: server error' >&2; exit 1 ;;
  *"labels=P1-severe"*) printf '[{"number":4242,"title":"a pool candidate","assignees":[]}]\n'; exit 0 ;;
  *"repos/"*) printf '[]\n'; exit 0 ;;
esac
printf '{"resources":{}}\n'
exit 0
SH
chmod +x "$D/bin/gh"
rf "$D" refresh
[ "$RC" -eq 1 ] && ok "state/partial: refused TRANSIENT (rc=1)" || bad "state/partial: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"queue=PARTIAL(P0-blocker)"*) ok "state/partial: the output names the state AND the tiers it could not read" ;;
  *) bad "state/partial: the state does not name the unread tiers — output: $OUT" ;;
esac
case "$OUT" in
  *"queue=UNREADABLE"*) bad "state/partial: a PARTIAL read was reported as UNREADABLE — the two are different readings" ;;
  *) ok "state/partial: PARTIAL is not collapsed into UNREADABLE" ;;
esac
case "$(head -1 "$D/o/state/queue-state" 2>/dev/null)" in
  "PARTIAL(P0-blocker) "*) ok "state/partial: the persisted state names the unread tiers too" ;;
  *) bad "state/partial: persisted '$(head -1 "$D/o/state/queue-state" 2>/dev/null)' (want PARTIAL(P0-blocker) <epoch>)" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *4242*) bad "state/partial: queued a survivor of a partial read as if the pool were complete" ;;
  *) ok "state/partial: a partial read still queues NOTHING (#1736's rule, kept)" ;;
esac

# (c) EVERY tier read and genuinely empty -> EMPTY. This is the only answer that may mean "no work",
#     and it must still report the empty backlog (a successful empty read IS an empty backlog).
mk_case state-empty
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
rf "$D" refresh     # the default gh stub answers every listing with nothing
[ "$RC" -eq 0 ] && ok "state/empty: a successful empty read succeeds (rc=0)" \
               || bad "state/empty: rc=$RC (want 0) — output: $OUT"
case "$OUT" in
  *"queue=EMPTY"*) ok "state/empty: a read that succeeded and listed nothing says queue=EMPTY" ;;
  *) bad "state/empty: EMPTY is never named — output: $OUT" ;;
esac
case "$OUT" in
  *"checked 0; backlog now 0"*) ok "state/empty: EMPTY may report an empty backlog (it measured one)" ;;
  *) bad "state/empty: the successful empty read lost its backlog report — output: $OUT" ;;
esac
case "$(head -1 "$D/o/state/queue-state" 2>/dev/null)" in
  "EMPTY "*) ok "state/empty: the persisted state is EMPTY" ;;
  *) bad "state/empty: persisted '$(head -1 "$D/o/state/queue-state" 2>/dev/null)'" ;;
esac

# (d) EVERY tier read and NON-empty -> READ(n). A third readable answer, so a non-empty pool can never
#     be labelled EMPTY by a later code path that only tests emptiness.
mk_case state-read
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth token"*) exit 0 ;;
  *"labels=P1-severe"*) printf '[{"number":4242,"title":"a pool candidate","assignees":[]}]\n'; exit 0 ;;
  *"repos/"*) printf '[]\n'; exit 0 ;;
esac
printf '{"resources":{}}\n'
exit 0
SH
chmod +x "$D/bin/gh"
rf "$D" refresh
[ "$RC" -eq 0 ] && ok "state/read: a fully readable pool succeeds (rc=0)" || bad "state/read: rc=$RC (want 0) — output: $OUT"
case "$OUT" in
  *"queue=READ(1)"*) ok "state/read: a readable NON-empty pool is READ(n), not EMPTY" ;;
  *) bad "state/read: the readable non-empty pool is not named READ(n) — output: $OUT" ;;
esac
case "$OUT" in
  *"queue=EMPTY"*) bad "state/read: a non-empty pool was labelled EMPTY" ;;
  *) ok "state/read: a non-empty pool is never EMPTY" ;;
esac

# (e) THE HEARTBEAT CARRIES IT. The controller is where a human reads a cell's queue, so the cycle
#     line must carry the state — and the state must be READ BACK, with the age of the reading, by ONE
#     reader (a second vocabulary for the same fact is the defect this issue names). The shipped
#     reader is extracted and driven; a re-implementation would pass on a broken copy too.
echo; echo "── the heartbeat line carries the state (orch-loop.sh) ──"
awk '/^is_num\(\) \{/{print; exit}' "$LOOP" > "$T/isnum.sh"
awk '/^queue_state_token\(\) \{/{f=1} f{print} f&&/^}$/{exit}' "$LOOP" > "$T/qstate.sh"
if [ -s "$T/qstate.sh" ] && [ -s "$T/isnum.sh" ]; then
  ok "orch-loop: the pool-state reader is extractable from the shipped loop"
  QD="$T/qstate"; mkdir -p "$QD/state"
  # qs — the SHIPPED reader, over a state dir the case writes; no re-implementation of the format.
  qs() { ( O="$QD"; . "$T/isnum.sh"; . "$T/qstate.sh"; queue_state_token ); }
  rm -f "$QD/state/queue-state"
  [ "$(qs)" = "UNKNOWN" ] && ok "heartbeat: no recorded read is UNKNOWN — never EMPTY (absence is not a measurement of emptiness)" \
                          || bad "heartbeat: an absent state file read as '$(qs)' (want UNKNOWN)"
  for want in UNREADABLE "PARTIAL(P0-blocker)" EMPTY "READ(7)"; do
    printf '%s %s\n' "$want" "$(date +%s)" > "$QD/state/queue-state"
    case "$(qs)" in
      "$want""("*) ok "heartbeat: a recorded $want is carried, with the age of the reading" ;;
      *) bad "heartbeat: $want read as '$(qs)'" ;;
    esac
  done
  # A torn / foreign / hand-edited file must not be printed as a state: an unparseable record is
  # UNKNOWN, not evidence of an empty queue.
  printf 'garbage here\n' > "$QD/state/queue-state"
  [ "$(qs)" = "UNKNOWN" ] && ok "heartbeat: a torn/foreign state file is UNKNOWN, never a fabricated reading" \
                          || bad "heartbeat: a garbage state file read as '$(qs)'"
else
  bad "orch-loop: could not extract queue_state_token (or is_num) from the shipped loop"
fi
# The two lines a human actually reads beside `backlog=`: the per-cycle heartbeat line, and the
# funnel line that replaced the dishonest 'backlog empty' claim.
grep -q 'backlog=\$(wc -l.*queue=\$(queue_state_token)' "$LOOP" \
  && ok "orch-loop: the per-cycle heartbeat line carries the state beside the backlog" \
  || bad "orch-loop: the cycle line does not carry the pool state"
# ⛔ THE INVARIANT MOVED WITH THE DEFECT (agent-infra#2040). `[dispatch] backlog empty` is GONE:
# measured on all three cloud cells for hours, it printed `backlog empty queue=READ(223)` while 223
# candidates had been read and every one was filtered away — a claim that was false every cycle.
# The replacement must therefore satisfy TWO properties, and the second is the one that would have
# caught #2040: the funnel line always carries the queue state, AND it decomposes the funnel (it
# names where the candidates went) instead of asserting emptiness. An `==` on the funnel call alone
# would pass on a line that printed a bare "0 dispatched".
grep -q 'dispatch_funnel 0 "$(queue_state_token)"' "$LOOP" \
  && ok "orch-loop: the no-dispatch line carries the queue state (through the funnel)" \
  || bad "orch-loop: the no-dispatch line does not carry the queue state"
# Anchored on the EMITTING form (`echo "[dispatch] backlog empty…`), not on the phrase: the phrase
# still appears in the comments that record WHY it was removed, and a comment is not a claim.
# ── agent-infra#2019: the refresh gate must not be silenced by the queue it fills ──
# MEASURED live 2026-10-21: candidates.txt pinned at 6 (the refresh's own LIMIT), so `BL -lt 6` was
# permanently false and `state/refresh-funnel` was 29 HOURS old — the pool frozen, every issue
# created in that window invisible. The anti-thrash intent is kept as an AGE floor.
grep -q 'LATCH_MAX_AGE_MIN' "$LOOP" \
  && ok "#2019: the refresh gate carries an age bound beside the length test" \
  || bad "#2019: the refresh gate is length-only — a full queue silences the refresh forever"
grep -q '_funnel_age_min' "$LOOP" \
  && ok "#2019: the gate measures the AGE of the recorded pass, not only the queue length" \
  || bad "#2019: the gate cannot see the age of the recorded pass"
grep -q 'refreshing anyway (#2019)' "$LOOP" \
  && ok "#2019: a full-but-stale queue is refreshed, and says why in the log" \
  || bad "#2019: a full-but-stale queue is not refreshed (the latch)"
grep -q 'echo "\[dispatch\] backlog empty' "$LOOP" \
  && bad "orch-loop: 'backlog empty' is STILL printed — that claim is what hid a 223-candidate / 0-dispatched funnel for hours" \
  || ok "orch-loop: the false 'backlog empty' claim is gone (a filtered-to-zero funnel can no longer read as stillness)"
grep -q '^dispatch_funnel() {' "$LOOP" && grep -q 'candidates -> ' "$LOOP" \
  && ok "orch-loop: the dispatch funnel DECOMPOSES the pool (listed candidates -> per-reason counts -> dispatched)" \
  || bad "orch-loop: the funnel line does not decompose the pool"
# ⛔ AND #1909's SECOND WAY TO EMPTY THE BATCH SURVIVES THE MERGE — it rides the funnel instead of
# resurrecting the claim. The capacity transfer leaves `.batch` empty while the backlog is full (every
# candidate YIELDED to a peer), and #2040's replacement would otherwise be the only sentence — which
# is correct about the ceiling it names and silent about the one #1909 exists for. This pins BOTH
# halves: the yields reach the line, and they do so through the funnel, never through a revived
# `backlog empty` (which §(a) above forbids at the emitting form).
grep -q "dispatch_funnel 0 \"\$(queue_state_token)\" \"\" \"\" \"\${Y:-0}\"" "$LOOP" \
  && ok "orch-loop: the yielded-backlog reading rides the funnel (yields=<n>), so a fully-yielded batch cannot read as stillness" \
  || bad "orch-loop: the yield count never reaches the no-dispatch line — a fully-yielded backlog reads as stillness again (#1909)"

# ── an unwritable state dir REFUSES, it is not absorbed ───────────────────────────────────────
# `mkdir -p "$O"` was unchecked and every write below it was too, so a non-directory `$O` finished with
# `checked 0; backlog now` at rc 0 having persisted NOTHING: no marker for orch-loop, no candidates, a
# cell RUNNING with `lanes: 0`. That is the merge-only shape this change exists to remove, so it must
# refuse loudly rather than report a healthy empty queue (#1853 review).
echo; echo "── an unwritable state dir is refused, not absorbed ──"
mk_case unwritable-o
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
printf '#' > "$D/state-file" # a REGULAR FILE where $O must be a directory
OUT="$(env "${SCOUT_CLEAR[@]}" HOME="$D/home" PATH="$D/bin:$PATH" REPO="$D/repo" \
        O="$D/state-file" bash "$REFRESH" 2>&1)"; RC=$?
[ "$RC" -eq 1 ] && ok "unwritable \$O: rc=1 (TRANSIENT — loud, and no permanent marker)" \
               || bad "unwritable \$O: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"cannot create the state directory"*) ok "unwritable \$O: the abort names the state directory" ;;
  *) bad "unwritable \$O: no refusal — output: $OUT" ;;
esac
case "$OUT" in
  *"checked 0; backlog now"*) bad "unwritable \$O: still reported a healthy empty backlog" ;;
  *) ok "unwritable \$O: no \"checked N; backlog now 0\" over a state dir that was never written" ;;
esac

# The shape a FILE-existence test cannot see: `mkdir -p` SUCCEEDS on an existing read-only directory,
# and a STALE `.pool` from the previous run then satisfies `[ -f "$O/.pool" ]` — so the pass read the
# stale pool, reported `checked N; backlog now M` at rc 0, and persisted nothing (the writes to
# checked.txt / candidates.txt failed silently). Only a WRITE can tell a writable dir from a present
# one (#1853 review).
echo; echo "── a READ-ONLY state dir with a stale pool is refused, not reported as a backlog ──"
mk_case readonly-o
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 77
RF_PATH="$D/bin:$PATH" rf "$D" refresh               # a first, healthy run, so the stale state is real
printf '99\n' > "$D/o/.pool"                         # a STALE pool the next run must not inherit
chmod -R a-w "$D/o"
rf "$D" refresh
chmod -R u+w "$D/o" 2>/dev/null || true              # so the case's temp dir can be cleaned up
[ "$RC" -eq 1 ] && ok "read-only \$O: rc=1 (TRANSIENT — loud, and no permanent marker)" \
               || bad "read-only \$O: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"not WRITABLE"*) ok "read-only \$O: the abort says the state dir is not writable" ;;
  *) bad "read-only \$O: no refusal — output: $OUT" ;;
esac
case "$OUT" in
  *"backlog now 1"*|*"+#99"*) bad "read-only \$O: read the STALE pool as this run's backlog — output: $OUT" ;;
  *) ok "read-only \$O: the stale pool is not reported as this run's backlog" ;;
esac

# ── a CLEAN issue is not SUPPRESSED when its queue entry cannot be written ────────────────────
# `checked.txt` is the permanent suppression — reclaimed only for numbers that reached
# `dispatched.txt` — so writing it before the queue entry made a failed queue append an unrecoverable
# loss: the issue is never pre-flighted again, is never queued, and the pass still logs
# `+#N CLEAN -> backlog` and exits 0. Measured with `candidates.txt` unwritable: two consecutive
# passes reported success and the pre-flight ran once, ever (#1853 review). Every state write is now
# checked, and the recoverable one lands FIRST.
echo; echo "── a CLEAN issue is not suppressed when it was never queued ──"
mk_case queue-unwritable
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
mkdir -p "$D/o/candidates.txt" # a DIRECTORY where the queue file must be
rf "$D" refresh
# ⛔ rc=3, NOT rc=1 (review E-P2, cycle 5). A `candidates.txt` that is a DIRECTORY cannot be appended
# to on ANY pass, so the transient code meant a full pre-flight walk every cycle for ever with no
# `.refresh-blocked` and no reason in `status` — and the fixture below IS that state. The permanent
# channel is the one that stops the retry; the marker is what the loop greps to record why.
[ "$RC" -eq 3 ] && ok "queue unwritable: rc=3 (NOT PROVISIONABLE — the retry stops, the reason is named)" \
               || bad "queue unwritable: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE: cannot queue #42"*) ok "queue unwritable: the refusal carries the marker the loop greps" ;;
  *) bad "queue unwritable: no NOT PROVISIONABLE marker — output: $OUT" ;;
esac
case "$OUT" in
  *"cannot queue #42"*) ok "queue unwritable: the abort names the write that failed AND the issue" ;;
  *) bad "queue unwritable: no refusal — output: $OUT" ;;
esac
case "$OUT" in
  *"+#42"*) bad "queue unwritable: logged a queue entry that never landed" ;;
  *) ok "queue unwritable: no \"+#42 CLEAN -> backlog\" over an issue it did not queue" ;;
esac
if grep -qx 42 "$D/o/checked.txt" 2>/dev/null; then
  bad "queue unwritable: #42 was SUPPRESSED although it was never queued — it can never be dispatched again"
else
  ok "queue unwritable: #42 is NOT suppressed, so the next pass retries it"
fi

# `--check` is deliberately NOT where the gh precondition is judged. cloud-cell-supervisor.sh's
# cmd_check and cloud-cell-bringup.sh's check_gh (which its check_dispatch calls) each ALREADY run
# `gh auth status` themselves (under $CELL_HOME), and orchestrator-harness's selftest pins exactly
# one `gh auth status` call under `$CELL_HOME` for each of them — so a second `gh auth status` from
# here would redden an owned suite AND ask the question in the wrong layer: those
# checks run in the OPERATOR's shell, while the pre-flight inherits the HOME of whatever process
# actually started the controller. The run path is the enforcement point. This case pins that
# `--check` did not quietly acquire a second gh call or a new refusal.
echo; echo "── --check keeps its own verdict (the gh precondition belongs to the RUN path) ──"
mk_case gh-noauth-check
mk_tool "$D/tort/tools/collision_preflight.py"
mk_gh_noauth "$D"
rf "$D" check TORTOISE_REPO="$D/tort"
[ "$RC" -eq 0 ] && ok "--check: still answers its own question (rc=0) — the gh precondition is the run path's" \
               || bad "--check: rc=$RC — the operator-side gate must not acquire a second gh probe (selftest pins one gh call each)"

# ── 1e) ASSERT THE PROPERTY: A PASS THAT JUDGED NOTHING MUST SAY SO ──────────────────────────────
# `checked N; backlog now 0` over a non-empty pool is the reading the fleet has been stuck in — it
# looks like a healthy empty queue, and each `?no verdict` line is a per-candidate MASK of one
# environment failure. The assertion is the TRANSIENT code on purpose: a permanent environment
# failure has already refused above with the reason, so reaching here is a per-cycle anomaly that
# the next cycle should retry (orch-loop.sh logs `FAILED rc=1`). The second half of the case is the
# false-block guard: an EMPTY pool is a legitimate answer and must still exit 0.
echo; echo "── a pass that judged NOTHING does not report an empty backlog ──"
mk_case no-usable-verdict
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
print("VERDICT: INCOMPLETE (exit 2) — 1 surface(s) could not be queried (issue assignee/holder)")
raise SystemExit(2)
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
# Seed a sentinel so "nothing queued" is DISCRIMINATING (see the LANDED case below).
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh
[ "$RC" -ne 0 ] && ok "no usable verdict: the pass is NOT reported as success (rc=$RC)" \
               || bad "no usable verdict: rc=0 — an unjudged pool was reported as a healthy empty backlog"
case "$OUT" in
  *"judged NOTHING"*) ok "no usable verdict: the abort names what happened" ;;
  *) bad "no usable verdict: no explanation of the pass — output: $OUT" ;;
esac
case "$OUT" in
  *"checked "*"backlog now"*) bad "no usable verdict: still printed \"checked N; backlog now 0\"" ;;
  *) ok "no usable verdict: the false empty-backlog report is suppressed" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "no usable verdict: queued candidates — $(cat "$D/o/candidates.txt" 2>/dev/null)" ;;
  *99*) ok "no usable verdict: nothing is queued (seed 99 intact, #42 absent)" ;;
  *) bad "no usable verdict: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
# ...and the same script with an EMPTY pool must still exit 0 (the assertion is not a blanket refusal).
printf '#!/bin/bash\nexit 0\n' > "$D/bin/gh.body"
chmod +x "$D/bin/gh"
rf "$D" refresh
[ "$RC" -eq 0 ] && ok "no usable verdict: an EMPTY pool still exits 0 (no false block)" \
               || bad "no usable verdict: false block on an empty pool — rc=$RC — output: $OUT"

# ── 1f) LANDED IS A USABLE VERDICT (agent-infra#1853 review P1) ─────────────────────────────────
# The tool's fourth verdict is `VERDICT: LANDED (exit 4)` — an issue closed between the pool listing
# and the pre-flight. The parser matched only CLEAN|COLLISION, so a LANDED fell into the `*)` arm, was
# not counted by `usable`, and a pass of LANDEDs then tripped the "judged NOTHING" abort (rc=1). A
# LANDED is terminal and real, so it must count as a usable verdict — while never being queued.
mk_case landed-usable
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
print("VERDICT: LANDED (exit 4) — the issue's own state is CLOSED")
raise SystemExit(4)
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
# A sentinel makes the "not queued" assertion DISCRIMINATING: an empty candidates.txt is equally
# consistent with "nothing was queued" and "the backlog was clobbered", and it is empty on the
# pre-fix revision too. Seeding 99 proves #42 was neither added nor the file rewritten away.
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh
[ "$RC" -eq 0 ] && ok "LANDED: a pass of LANDEDs exits 0 (not the rc=1 abort)" \
               || bad "LANDED: rc=$RC (want 0 — LANDED must count as usable) — output: $OUT"
case "$OUT" in
  *"judged NOTHING"*) bad "LANDED: the abort fired on a usable LANDED verdict" ;;
  *) ok "LANDED: no \"judged NOTHING\" abort" ;;
esac
case "$OUT" in
  *"LANDED"*) ok "LANDED: the verdict is reported" ;;
  *) bad "LANDED: the verdict was not reported — output: $OUT" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "LANDED: a landed issue was queued (it must not enter candidates.txt)" ;;
  *99*) ok "LANDED: a landed issue is NOT queued (seed 99 intact, #42 absent)" ;;
  *) bad "LANDED: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac

# ── 1g) A DEGRADED COLLISION IS NOT A VERDICT (agent-infra#1853 review P2, #1328) ───────────────
# Measured on the live cells: an issue whose true verdict was LANDED came back as
# `VERDICT: COLLISION ... ALSO INCOMPLETE: 3 surface(s) could not be queried`. Counting that as usable
# would let a broken environment report a healthy `checked N; backlog now 0` — the exact reading this
# gate exists to refuse. Degraded collisions must NOT count, so the pass must abort (rc=1) instead.
mk_case degraded-collision
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
import os
if os.environ.get("RUNLOG"):
    with open(os.environ["RUNLOG"], "a") as fh:
        fh.write("ran\n")
print("VERDICT: COLLISION (exit 1) — the pre-flight could not name a holder")
print("  ALSO INCOMPLETE: 3 surface(s) could not be queried")
raise SystemExit(1)
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
# A sentinel makes the "nothing queued" assertion DISCRIMINATING (see the LANDED case): an empty
# file cannot distinguish "the degraded answer was not queued" from "the backlog was clobbered".
echo 99 > "$D/o/candidates.txt"
# RUNLOG records every invocation, because the ledger half of this case asserts on the pre-flight's
# OWN run record: the defect it pins is a run that never happened.
rf "$D" refresh RUNLOG="$D/deg-runs"
[ "$RC" -eq 1 ] && ok "degraded COLLISION: the pass aborts TRANSIENT (rc=1) instead of passing" \
               || bad "degraded COLLISION: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"checked "*"backlog now"*) bad "degraded COLLISION: still reported a healthy empty backlog" ;;
  *) ok "degraded COLLISION: no \"checked N; backlog now 0\" over a degraded answer" ;;
esac
case "$OUT" in
  *"DEGRADED"*) ok "degraded COLLISION: the degradation is NAMED" ;;
  *) bad "degraded COLLISION: the degradation is not reported — output: $OUT" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "degraded COLLISION: queued candidates — $(cat "$D/o/candidates.txt" 2>/dev/null)" ;;
  *99*) ok "degraded COLLISION: nothing is queued (seed 99 intact, #42 absent)" ;;
  *) bad "degraded COLLISION: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
# ── ... AND A DEGRADED ANSWER IS NEVER RECORDED IN THE COLLISION LEDGER (review finding #6) ────────
# This is the ledger's third safety property, and the one that keeps contract (a) — a degraded
# pre-flight is NEVER a verdict — intact ACROSS passes: suppressing a DEGRADED answer for a TTL would
# hide the merge-only / starved-read defect this script exists to surface (#1736), because the passes
# that stopped re-judging it are exactly the passes that would have SAID so. NOTHING pinned it:
# appending `COLLIDED_NEW` to the DEGRADED arm left this whole suite green (measured).
# ⛔ `-s`, NOT `-e`: the ledger file exists on every pass even when nothing is held (`#1729` P2), so
# existence proves nothing; EMPTINESS is the property. And the consequence is asserted on the
# pre-flight's own run record — the defect is a RUN THAT NEVER HAPPENED, which no log line reveals.
[ ! -s "$D/o/state/collided" ] \
  && ok "degraded COLLISION: state/collided is EMPTY — a degraded answer is never recorded (only a COLLISION is)" \
  || bad "degraded COLLISION: the ledger recorded a DEGRADED answer — [$(tr '\n' ' ' < "$D/o/state/collided" 2>/dev/null)] — a TTL of suppression for an ENVIRONMENT failure, which is the property the header promises"
[ "$(wc -l < "$D/deg-runs" 2>/dev/null | tr -d ' ')" = 1 ] \
  && ok "degraded COLLISION: pass 1 ran the pre-flight once" \
  || bad "degraded COLLISION: pass 1 ran the pre-flight $(wc -l < "$D/deg-runs" 2>/dev/null | tr -d ' ') time(s), want 1"
rf "$D" refresh RUNLOG="$D/deg-runs"
[ "$(wc -l < "$D/deg-runs" 2>/dev/null | tr -d ' ')" = 2 ] \
  && ok "degraded COLLISION: pass 2 JUDGED it again — a degraded answer is re-judged, never suppressed for a TTL" \
  || bad "degraded COLLISION: pass 2 did not run the pre-flight again ($(wc -l < "$D/deg-runs" 2>/dev/null | tr -d ' ') run(s) total) — the ledger suppressed a DEGRADED answer"
case "$OUT" in
  *"DEGRADED"*) ok "degraded COLLISION: the second pass still NAMES the degradation (a record does not silence it)" ;;
  *) bad "degraded COLLISION: the second pass is silent about the degradation — output: $OUT" ;;
esac

# ── 1i) THE PRE-FLIGHT'S HOLDER SURFACE NEEDS cmux — THE COLLECTOR MUST BE ABLE TO RUN IT ───────
# THE DEFECT (measured 2026-10-18, the drained-backlog P0). The collision pre-flight's
# `issue assignee/holder` surface reads lane liveness from the fleet board, and the board's ONLY
# source for it is `cmux sessions list --json --all` (tortoise `tools/fleet_state.py`
# `live_sessions()`). When that cannot run, `liveness_measured` is False, the board carries
# `orphans[kind=liveness-unmeasured]`, and the pre-flight refuses to read an unmeasured liveness as a
# dead owner (fail-closed, #8175) — so the surface is INCOMPLETE, EVERY candidate's verdict is
# unusable, and the refresh aborts BY DESIGN (#1736) on every cycle. Measured on the Mac fleet box:
# `candidates.txt: 0`, `checked.txt: 310`, pool READ(203), `lanes: 1`, and every pass logging
#   [refresh] ?#1981 INCOMPLETE from the pre-flight (it could not query every surface)
#   [refresh] ABORT: none of the 6 candidate(s) the pre-flight ran produced a usable verdict
# with `command -v cmux` failing under the daemon PATH
#   /Users/home/orchestrator/gh-rest:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
# (`cmux` lives in the app bundle /Applications/cmux.app/Contents/Resources/bin, which an interactive
# LOGIN shell gets from cmux's own shim setup — launchd reads no profile, and `install.sh` never probed
# it either, so a fresh install reproduced the same PATH).
#
# TWO CASES, because the repair has two halves and a host that HAS cmux would silently cover for both:
#   (A) the SHIPPED resolver, driven as an extracted block with a PATH that really cannot resolve cmux
#       — the only way to ask "does the repair happen?" on a box that already has the tool;
#   (B) the END-TO-END property: an unmeasurable holder surface aborts the pass and never reports an
#       empty backlog as "no work", while a measurable one queues the candidate.
# ⛔ A PRE-FLIGHT STAND-IN, not the real tortoise tool: this suite is offline and hermetic. It
# reproduces tortoise's fail-closed shape exactly (a surface that cannot be measured is INCOMPLETE, and
# an INCOMPLETE is never a verdict), so what is asserted is the SHIPPED script's behaviour.
echo; echo "── cmux: an unmeasurable holder surface drains the backlog, and the collector must repair it ──"
awk '/^resolve_cmux\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "$REFRESH" > "$T/cmux-resolver.sh"
if [ -s "$T/cmux-resolver.sh" ] && grep -q 'cmux.app/Contents/Resources/bin' "$T/cmux-resolver.sh"; then
  mk_cmux_stub() {  # <dir> — a cmux that answers `sessions list` and nothing else
    mkdir -p "$1"
    cat > "$1/cmux" <<'SH'
#!/bin/bash
[ "$1 $2" = "sessions list" ] || exit 2
printf '%s\n' '{"sessions":[]}'
SH
    chmod +x "$1/cmux"
  }
  CR="$T/cmuxres"; mkdir -p "$CR/bin" "$CR/home" "$CR/bare"
  # A PATH that cannot resolve cmux: the two dirs the shipped script appends are MASKED by an empty
  # PATH for the driver (the driver calls the function directly, so nothing else needs them).
  { echo 'set -u'; echo 'PATH="$1"; HOME="$2"; export PATH HOME'; cat "$T/cmux-resolver.sh"
    echo 'CMUX_HINT=""; if resolve_cmux; then printf "RESOLVED %s|%s\n" "$(command -v cmux)" "$PATH"; else echo "UNRESOLVED"; fi'
  } > "$CR/drive.sh"
  bash -n "$CR/drive.sh" && ok "cmux: the resolver driver parses" || bad "cmux: the resolver driver does not parse"
  mk_cmux_stub "$CR/home/Applications/cmux.app/Contents/Resources/bin"
  out="$(bash "$CR/drive.sh" "$CR/bare" "$CR/home")"
  # Non-vacuity FIRST: with the bundle on no PATH, the tool really is unqueryable — this is the
  # controller's state, and the assertion below is worthless without it.
  ( PATH="$CR/bare" command -v cmux >/dev/null 2>&1 ) \
    && bad "cmux: non-vacuity — 'cmux' resolves from a bare PATH, so the case cannot see the repair" \
    || ok "cmux: non-vacuity — a bare PATH cannot resolve cmux (the controller's shape)"
  case "$out" in
    *"RESOLVED $CR/home/Applications/cmux.app/Contents/Resources/bin/cmux|"*)
      ok "cmux: the SHIPPED resolver finds and uses \$HOME/Applications/cmux.app/Contents/Resources/bin" ;;
    *) bad "cmux: the resolver did not repair PATH — output: $out" ;;
  esac
  case "$out" in
    *"$CR/home/Applications/cmux.app/Contents/Resources/bin/cmux|"*) ok "cmux: 'cmux' resolves inside the app bundle afterwards" ;;
    *) bad "cmux: cmux still does not resolve after the repair — output: $out" ;;
  esac
  # ⛔ APPEND, NEVER PREPEND: that bundle directory also ships `open`, `ghostty`, `grok` and `muse`,
  # so prepending it would shadow /usr/bin/open for every child of the pass.
  case "$out" in
    *"|$CR/bare:$CR/home/Applications/cmux.app/Contents/Resources/bin") ok "cmux: the bundle directory is APPENDED (it cannot shadow /usr/bin/open)" ;;
    *) bad "cmux: the bundle directory was not appended last — output: $out" ;;
  esac
  # ...and with the seam honoured, and with nothing anywhere, the two clear answers.
  mk_cmux_stub "$CR/seam"
  out="$(bash "$CR/drive.sh" "$CR/bare" "$CR/bare" )"
  # ⛔ HOST-DEPENDENT BY NATURE, and stated rather than faked: the resolver's last candidate is the
  # SYSTEM bundle, so on a box that has /Applications/cmux.app the "nothing anywhere" state cannot be
  # built here. Assert the answer the host can actually give instead of skipping the case.
  if [ -x /Applications/cmux.app/Contents/Resources/bin/cmux ]; then
    case "$out" in
      *"RESOLVED /Applications/cmux.app/Contents/Resources/bin/cmux|"*)
        ok "cmux: with nothing under \$HOME the resolver falls back to the SYSTEM bundle (this host installs one)" ;;
      *) bad "cmux: the system-bundle fallback did not fire — output: $out" ;;
    esac
  else
    case "$out" in
      UNRESOLVED*) ok "cmux: nothing to resolve anywhere -> the resolver SAYS SO (it does not claim a repair)" ;;
      *) bad "cmux: an unresolvable cmux was reported as repaired — output: $out" ;;
    esac
  fi
  { echo 'set -u'; echo 'PATH="$1"; HOME="$2"; CMUX_BIN_DIR="$3"; export PATH HOME CMUX_BIN_DIR'; cat "$T/cmux-resolver.sh"
    echo 'CMUX_HINT=""; if resolve_cmux; then printf "RESOLVED %s\n" "$(command -v cmux)"; else echo "UNRESOLVED"; fi'
  } > "$CR/drive-seam.sh"
  out="$(bash "$CR/drive-seam.sh" "$CR/bare" "$CR/home" "$CR/seam")"
  case "$out" in *"$CR/seam/cmux"*) ok "cmux: \$CMUX_BIN_DIR is honoured (the operator seam works without a bundle)" ;;
                 *) bad "cmux: \$CMUX_BIN_DIR was ignored — output: $out" ;; esac
else
  bad "the cmux resolver could not be extracted from the shipped refresh-candidates.sh (deleted, or its anchor moved)"
fi

# (B) THE PROPERTY, end to end: the pass must ABORT when the holder surface cannot be measured, and
# QUEUE when it can. `$D/bin` is first on the pass's PATH, so the sandbox's cmux decides — a host that
# has its own cmux cannot make either case pass vacuously.
mk_holder_preflight() {  # <case-dir> — CLEAN iff `cmux sessions list` really runs
  mkdir -p "$1/repo/.worktrees/dispatch-scout/tools"
  cat > "$1/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
import shutil, subprocess, sys
cmux = shutil.which("cmux")
measured = bool(cmux) and subprocess.run(
    [cmux, "sessions", "list", "--json", "--all"],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
if measured:
    print("VERDICT: CLEAN")
    raise SystemExit(0)
print("SURFACE  issue assignee/holder  INCOMPLETE  0  the board's live-session store could not be read")
print("VERDICT: INCOMPLETE (exit 2) — 1 surface(s) could not be queried (issue assignee/holder); NOT clean")
raise SystemExit(2)
PY
  chmod +x "$1/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
}
mk_case cmux-unmeasurable
mk_holder_preflight "$D"
mk_gh_rest "$D" 42
printf '#!/bin/bash\nexit 127\n' > "$D/bin/cmux"; chmod +x "$D/bin/cmux"   # resolves, cannot run
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh
[ "$RC" -ne 0 ] && ok "cmux-unmeasurable: the pass ABORTS (rc=$RC) — an unjudged pool is not a success" \
               || bad "cmux-unmeasurable: rc=0 — a pass that judged nothing reported a healthy empty backlog"
case "$OUT" in
  *"judged NOTHING"*) ok "cmux-unmeasurable: the abort names what happened" ;;
  *) bad "cmux-unmeasurable: the abort does not name the cause — output: $OUT" ;;
esac
case "$OUT" in
  *"checked "*"backlog now"*) bad "cmux-unmeasurable: printed \"checked N; backlog now 0\" over judgments that never happened" ;;
  *) ok "cmux-unmeasurable: the false empty-backlog report is suppressed" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "cmux-unmeasurable: queued candidates from an unmeasurable verdict" ;;
  *99*) ok "cmux-unmeasurable: nothing is queued (seed 99 intact, #42 absent)" ;;
  *) bad "cmux-unmeasurable: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac

mk_case cmux-measurable
mk_holder_preflight "$D"
mk_gh_rest "$D" 42
cat > "$D/bin/cmux" <<'SH'
#!/bin/bash
[ "$1 $2" = "sessions list" ] || exit 2
printf '%s\n' '{"sessions":[]}'
SH
chmod +x "$D/bin/cmux"
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh
[ "$RC" -eq 0 ] && ok "cmux-measurable: the pass SUCCEEDS (rc=0) once the surface can be measured" \
               || bad "cmux-measurable: rc=$RC — output: $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "cmux-measurable: #42 reached the backlog — the property the drain was about" ;;
  *) bad "cmux-measurable: nothing queued — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
case "$OUT" in
  *"judged NOTHING"*) bad "cmux-measurable: the pass still aborted with a usable verdict available" ;;
  *) ok "cmux-measurable: no \"judged NOTHING\" abort" ;;
esac

# ── 1j) A NETWORK FAULT IS TRANSIENT, NOT PERMANENT (agent-infra#1853 review P1) ────────────────
# The discriminator is the PRESENCE OF A STORED CREDENTIAL, not gh's prose. MEASURED on gh 2.97.0
# behind a dead proxy (`HTTPS_PROXY=http://127.0.0.1:1`): a PURE transport fault still prints "The
# token in ~/.config/gh/hosts.yml is invalid.", so any text match on `invalid` classes an outage as
# a credential failure — while `gh auth token` (an OFFLINE lookup of the stored credential) succeeds.
# The stub below reproduces that exact prose, so this case FAILS on any text-matching discriminator.
mk_case gh-stale-token
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_stale_token "$D"
rf "$D" refresh
[ "$RC" -eq 1 ] && ok "stale token: rc=1 (TRANSIENT — not the permanent 3)" \
               || bad "stale token: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"TRANSIENT"*) ok "stale token: reported TRANSIENT (a stored credential is not a missing one)" ;;
  *) bad "stale token: no TRANSIENT verdict — output: $OUT" ;;
esac
case "$OUT" in
  *"NOT PROVISIONABLE"*) bad "stale token: the outage-shaped prose was called NOT PROVISIONABLE" ;;
  *) ok "stale token: not reported as NOT PROVISIONABLE" ;;
esac

# The other arm: NO credential is STORED (both `auth status` and the offline `auth token` fail) —
# the broken-HOME defect (#1328), which retrying cannot fix, so it is PERMANENT (rc=3).
mk_case gh-no-stored-token
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_noauth "$D"
rf "$D" refresh
[ "$RC" -eq 3 ] && ok "no stored credential: rc=3 (PERMANENT — retrying cannot conjure one)" \
               || bad "no stored credential: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE"*) ok "no stored credential: the refusal is LOUD and named" ;;
  *) bad "no stored credential: no NOT PROVISIONABLE verdict — output: $OUT" ;;
esac

# ── 1i) A STORED-BUT-REJECTED CREDENTIAL IS PERMANENT (agent-infra#1853 review P1) ──────────────
# The most common real credential failure: a stale/revoked token is STORED (`auth token` succeeds)
# but the API REJECTS it (HTTP 401). Returning TRANSIENT for ever leaves no marker and no escalation
# while the cell reports RUNNING with `lanes: 0` — the exact #1328/#1736 shape this PR removes. The
# API layer is the only signal that separates a rejected credential from an unreachable one
# (measured on gh 2.97.0: a bogus stored token prints `gh: Bad credentials (HTTP 401)`; a dead proxy
# prints no HTTP status at all).
mk_case gh-rejected
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rejected "$D"
rf "$D" refresh
[ "$RC" -eq 3 ] && ok "rejected credential: rc=3 (PERMANENT — a retry cannot change a 401)" \
               || bad "rejected credential: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE"*) ok "rejected credential: the refusal is LOUD and named" ;;
  *) bad "rejected credential: no NOT PROVISIONABLE verdict — output: $OUT" ;;
esac
case "$OUT" in
  *"HTTP 401"*) ok "rejected credential: the refusal names the 401 (the discriminating signal)" ;;
  *) bad "rejected credential: the refusal does not name the 401 — output: $OUT" ;;
esac

# mk_gh_flaky <case-dir> <issue-number> <fail-first-N> — a gh whose `api rate_limit` PROBE call fails
# the first <fail-first-N> times and SUCCEEDS afterwards (agent-infra#2830). Everything else is
# `mk_gh_rest`'s answer, so a pass that gets past the probe really enumerates and queues the row.
# ⛔ The counter lives in the case dir and NOT in the stub's memory: the probe is a separate process
# per attempt, so a counter that reset per invocation would make every attempt "the first" and the
# fix untestable.
mk_gh_flaky() {
  local d="$1" nums="${2:-}" fails="${3:-1}" rows='[]' n first=1
  if [ -n "$nums" ]; then
    rows='['
    for n in ${nums//,/ }; do
      [ "$first" -eq 1 ] || rows="$rows,"
      first=0
      rows="$rows{\"number\":$n,\"title\":\"a pool candidate\",\"assignees\":[]}"
    done
    rows="$rows]"
  fi
  cat > "$d/bin/gh.body" <<SH
#!/bin/bash
d="\$(cd "\$(dirname "\$0")" && pwd)"
case "\$1 \$2" in
  "auth token") exit 0 ;;
  *" rate_limit"*)
    c=0; [ -f "\$d/.rl-count" ] && c="\$(cat "\$d/.rl-count")"
    c=\$(( c + 1 )); printf '%s\\n' "\$c" > "\$d/.rl-count"
    if [ "\$c" -le $fails ]; then
      echo 'Get "https://api.github.com/rate_limit": proxyconnect tcp: dial tcp 127.0.0.1:1: connect: connection refused' >&2
      exit 1
    fi
    printf '%s\\n' '{"resources":{"core":{"remaining":4321},"graphql":{"remaining":4321}}}'
    ;;
  *"/pulls?"*) printf '%s\\n' '[]' ;;
  *"labels=P0-blocker"*) printf '%s\\n' '$rows' ;;
  *"/issues?"*) printf '[]\\n' ;;
  *) printf '[]\\n' ;;
esac
SH
  chmod +x "$d/bin/gh.body"
  mk_gh_wrapper "$d"
}

# ── 1l) ONE FLAKY PROBE CALL MUST NOT BLIND THE CYCLE (agent-infra#2830) ────────────────────────
# MEASURED: `[refresh]` failed on 39% (305/764) of the local box's cycles and 70% (102/145) of
# pi-cell-4's, and each of those cycles enumerated NOTHING — no candidates, no per-PR rows, no
# dispatch — because the precondition probe gave up after a SINGLE attempt. Run by hand seconds
# later, the same call answered rc=0 in 903-1872 ms on the same box (see the issue's table).
# So the contract is: a first-attempt failure is RETRIED inside the cycle, and only the LAST
# attempt's verdict counts — the same messages and the same exit code, so the fail-closed polarity
# is untouched (the second case below pins that half, and it is the half a false PASS would break).
mk_case probe-flaky-retry
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_flaky "$D" 42 1          # the probe's FIRST call fails, its SECOND answers
rf "$D" refresh GH_PROBE_ATTEMPTS=3 GH_PROBE_BUDGET=15
[ "$RC" -eq 0 ] && ok "flaky probe: rc=0 — one failed probe call no longer costs the whole cycle" \
                || bad "flaky probe: rc=$RC (want 0 — the retry must absorb one failure) — output: $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "flaky probe: the cycle still ENUMERATED #42 into the backlog" ;;
  *) bad "flaky probe: nothing queued — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
# NON-VACUITY, half 1: the retry really ran. A single attempt would leave the counter at 1 (the
# failing one) and the pass would have exited TRANSIENT before it ever succeeded.
rl="$(cat "$D/bin/.rl-count" 2>/dev/null || echo 0)"
[ "${rl:-0}" -ge 2 ] && ok "flaky probe: the probe was RE-TRIED (rate_limit calls=$rl, want >=2)" \
                     || bad "flaky probe: the probe was not retried (rate_limit calls=$rl, want >=2)"
case "$OUT" in
  *TRANSIENT*) bad "flaky probe: the absorbed failure was still reported TRANSIENT — output: $OUT" ;;
  *) ok "flaky probe: no TRANSIENT verdict once an attempt succeeded" ;;
esac

# The other arm — EVERY attempt fails. The polarity is the contract: the cycle must still refuse to
# dispatch, with the same TRANSIENT verdict and exit code it had on one attempt, and it must have
# SPENT its attempts before giving up (a probe that gives up early is the defect this pins).
mk_case probe-dead-probe
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_flaky "$D" 42 99         # no attempt ever answers
echo 99 > "$D/o/candidates.txt"   # a sentinel: "nothing queued" must be discriminating, not empty
rf "$D" refresh GH_PROBE_ATTEMPTS=3 GH_PROBE_BUDGET=15
[ "$RC" -eq 1 ] && ok "dead probe: rc=1 (TRANSIENT, unchanged from one attempt — a retry is not a verdict)" \
               || bad "dead probe: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *TRANSIENT*) ok "dead probe: still reported TRANSIENT (fail-closed, not a swallowed failure)" ;;
  *) bad "dead probe: no TRANSIENT verdict — output: $OUT" ;;
esac
case "$OUT" in
  *"did not answer with a 401"*) ok "dead probe: the refusal names the API non-answer (the same message)" ;;
  *) bad "dead probe: the refusal message changed — output: $OUT" ;;
esac
rl="$(cat "$D/bin/.rl-count" 2>/dev/null || echo 0)"
[ "${rl:-0}" -eq 3 ] && ok "dead probe: all 3 attempts were spent before giving up (rate_limit calls=$rl)" \
                     || bad "dead probe: gave up after ${rl:-0} attempt(s) (want exactly 3)"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "dead probe: DISPATCHED on a failed probe — the polarity is inverted" ;;
  *) ok "dead probe: nothing was queued (the sentinel is untouched)" ;;
esac

# ── 1j) A CLEAN THAT IS DEGRADED IS NOT A VERDICT (agent-infra#1853 review P2) ──────────────────
# The canonical producer never pairs `ALSO INCOMPLETE` with CLEAN, but `resolve_preflight` prefers
# the repo's OWN copy — so a VENDORED producer could, and a degraded CLEAN counted as usable would
# let a broken environment queue an issue it could not actually judge. The guard must drop it.
# ⛔ The report echoes the candidate's own `title:` line, so the marker match must be ANCHORED: an
# unanchored search would let an issue TITLE containing the phrase set the flag. Pinned by case 1k.
mk_case clean-degraded
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
print("VERDICT: CLEAN (exit 0) — the pre-flight could not query every surface")
print("  ALSO INCOMPLETE: 3 surface(s) could not be queried")
raise SystemExit(0)
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
# A sentinel makes "nothing queued" DISCRIMINATING: an empty file cannot distinguish "the degraded
# CLEAN was not queued" from "the backlog was clobbered".
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh
[ "$RC" -eq 1 ] && ok "CLEAN is DEGRADED: the pass aborts TRANSIENT (rc=1) — no usable verdict" \
               || bad "CLEAN is DEGRADED: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"CLEAN is DEGRADED"*) ok "CLEAN is DEGRADED: the degradation is NAMED" ;;
  *) bad "CLEAN is DEGRADED: the degradation is not reported — output: $OUT" ;;
esac
case "$OUT" in
  *"checked "*"backlog now"*) bad "CLEAN is DEGRADED: still reported a healthy backlog" ;;
  *) ok "CLEAN is DEGRADED: no \"checked N; backlog now M\" over a degraded CLEAN" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "CLEAN is DEGRADED: the degraded CLEAN was queued — $(cat "$D/o/candidates.txt" 2>/dev/null)" ;;
  *99*) ok "CLEAN is DEGRADED: not queued (seed 99 intact, #42 absent from candidates.txt)" ;;
  *) bad "CLEAN is DEGRADED: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
case "$(tr '\n' ' ' < "$D/o/checked.txt" 2>/dev/null)" in
  *42*) bad "CLEAN is DEGRADED: the degraded CLEAN was written to checked.txt (blacklisted)" ;;
  *) ok "CLEAN is DEGRADED: not written to checked.txt (left unchecked for the next pass)" ;;
esac

# ── 1k) A TITLE THAT QUOTES THE MARKER DOES NOT DEGRADE A CLEAN (agent-infra#1853 review P2) ─────
# The anchor on the `ALSO INCOMPLETE` match is LOAD-BEARING, not stylistic: the pre-flight report
# echoes the candidate's own `title:` line, so an unanchored search would let an ISSUE TITLE that
# contains the phrase set the degraded flag and silently drop a genuine CLEAN. This case FAILS on
# the unanchored form (`grep -q 'ALSO INCOMPLETE'`): the issue is left unchecked and never queued.
mk_case title-quotes-marker
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
print("title: fix the ALSO INCOMPLETE: reporting path")
print("VERDICT: CLEAN")
raise SystemExit(0)
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
rf "$D" refresh
[ "$RC" -eq 0 ] && ok "title quotes the marker: rc=0 (no \"judged NOTHING\" abort over a genuine CLEAN)" \
               || bad "title quotes the marker: rc=$RC (want 0) — output: $OUT"
case "$OUT" in
  *"DEGRADED"*) bad "title quotes the marker: a TITLE set the degraded flag — output: $OUT" ;;
  *) ok "title quotes the marker: the CLEAN is NOT read as DEGRADED" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "title quotes the marker: the genuinely-CLEAN candidate IS queued" ;;
  *) bad "title quotes the marker: the CLEAN was dropped — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac

# ── 2) the tool is resolved PER REPO: the repo's OWN copy wins, run from the scout with --repo . ─
# Structural, not textual: the stub tool records its cwd and argv, and the candidate it cleared must
# reach the backlog — which can only happen if the resolved tool actually ran.
mk_case own-tool
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
rf "$D" refresh TORTOISE_REPO="$D/tort" TOOL_LOG="$D/tool-log"
[ "$RC" -eq 0 ] && ok "own tool: the refresh proceeds (rc=0)" || bad "own tool: rc=$RC — $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "own tool: the pre-flighted CLEAN candidate reached the backlog" ;;
  *) bad "own tool: #42 was not queued — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
if [ -s "$D/tool-log" ]; then
  logline="$(head -1 "$D/tool-log")"
  case "$logline" in
    *"dispatch-scout"*) ok "own tool: it ran with the SCOUT as the cwd (cwd=$logline)" ;;
    *) bad "own tool: wrong cwd — $logline" ;;
  esac
  case "$logline" in
    *"42 --repo ."*) ok "own tool: the candidate number and --repo . were passed" ;;
    *) bad "own tool: unexpected argv — $logline" ;;
  esac
else
  bad "own tool: the resolved tool never ran (no tool-log) — output: $OUT"
fi

# ── 2b) TORTOISE_REPO is the CANONICAL knob; the legacy TORTOISE alias still resolves ───────────
# `TORTOISE_REPO` is what the rest of the harness uses (check-port-drift.sh, install-launchd.sh,
# hub-state-check.sh), so an operator who already exported it must not be told to set a variable
# they believe is set (agent-infra#1748 review). When BOTH are set the canonical one wins; the alias
# is exercised on its own so an existing keys.env keeps working.
mk_case canonical-wins
mk_tool "$D/tort-repo/tools/collision_preflight.py"
mk_tool "$D/tort-legacy/tools/collision_preflight.py"
rf "$D" check TORTOISE_REPO="$D/tort-repo" TORTOISE="$D/tort-legacy"
case "$OUT" in
  *"pre-flight tool=$(cd "$D/tort-repo" && pwd -P)/tools/collision_preflight.py"*) ok "TORTOISE_REPO: the canonical knob wins over the legacy alias" ;;
  *) bad "TORTOISE_REPO: did not win over TORTOISE — output: $OUT" ;;
esac
mk_case legacy-alias
mk_tool "$D/tort/tools/collision_preflight.py"
rf "$D" check TORTOISE="$D/tort"
[ "$RC" -eq 0 ] && ok "TORTOISE: the legacy alias still resolves a checkout (rc=0)" \
               || bad "TORTOISE alias: rc=$RC — $OUT"

# ── 3) NOTHING resolvable must be a LOUD refusal with the reason — never an empty backlog ───────
# rc=3 is the PERMANENT code orch-loop.sh keys on; a transient failure would be 1. The reason must
# be the missing tool, NOT the old, misleading "uv sync failed".
mk_case no-tool
# A sentinel makes "nothing queued" DISCRIMINATING (see the LANDED case): an empty file cannot
# distinguish "nothing was queued" from "the backlog was clobbered".
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh TORTOISE_REPO=
[ "$RC" -eq 3 ] && ok "no tool anywhere: rc=3 (PERMANENT — not the transient code)" \
               || bad "no tool anywhere: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE"*) ok "no tool anywhere: the refusal is LOUD and named" ;;
  *) bad "no tool anywhere: no NOT PROVISIONABLE verdict — output: $OUT" ;;
esac
# ⛔ THE REFUSAL MUST NAME WHERE IT LOOKED (2026-10-24). "no pre-flight could be resolved" is true of
# every possible cause, and each cause has a DIFFERENT fix, so an operator reading it has to guess
# which of the five paths the resolver tried. Pinned: the serviced repo's own copy (scout, then main
# checkout) AND every tortoise candidate are printed, in resolution order, with no fabricated path.
case "$OUT" in
  *"looked for (in this order):"*"$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"*)
    ok "no tool anywhere: the refusal names the paths it searched, scout copy first" ;;
  *) bad "no tool anywhere: the refusal does not name the searched paths — output: $OUT" ;;
esac
case "$OUT" in
  *"$D/home/Documents/GitHub/tortoise/tools/collision_preflight.py"*"$D/home/eldato/tortoise/tools/collision_preflight.py"*)
    ok "no tool anywhere: both conventional tortoise checkouts are named in order" ;;
  *) bad "no tool anywhere: the tortoise candidates are not both named — output: $OUT" ;;
esac
case "$OUT" in
  *"//tools/collision_preflight.py"*) bad "no tool anywhere: an empty candidate produced a fabricated path" ;;
  *) ok "no tool anywhere: no fabricated path from an empty variable" ;;
esac
case "$OUT" in
  *"uv sync failed"*) bad "no tool anywhere: misreported as a uv failure" ;;
  *) ok "no tool anywhere: not misreported as a uv/environment failure" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "no tool anywhere: candidates were queued — $(cat "$D/o/candidates.txt" 2>/dev/null)" ;;
  *99*) ok "no tool anywhere: nothing is queued (seed 99 intact, #42 absent)" ;;
  *) bad "no tool anywhere: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac

# ── 4) a REAL pyproject + a failing uv sync is TRANSIENT (rc=1), loud, and not swallowed ────────
# The other half of the distinction: an environment failure is NOT the not-applicable case.
mk_case uv-fails
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
printf '[project]\nname = "demo"\n' > "$D/repo/.worktrees/dispatch-scout/pyproject.toml"
printf '#!/bin/bash\necho "error: cache is read-only" >&2\nexit 1\n' > "$D/bin/uv"; chmod +x "$D/bin/uv"
rf "$D" refresh SCOUT_UV="$D/bin/uv"
[ "$RC" -eq 1 ] && ok "uv failure: rc=1 (TRANSIENT — distinct from the permanent 3)" \
               || bad "uv failure: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"uv sync failed"*) ok "uv failure: named as a provisioning failure" ;;
  *) bad "uv failure: not reported — output: $OUT" ;;
esac
case "$OUT" in
  *"cache is read-only"*) ok "uv failure: uv's own output is surfaced (not swallowed)" ;;
  *) bad "uv failure: uv output was swallowed — output: $OUT" ;;
esac

# ── 5) the extras are read from the PROJECT, not inherited from tortoise ────────────────────────
# `uv sync --extra X` ERRORS on an extra the pyproject does not declare, so a non-tortoise Python
# repo must not receive tortoise's `embeddings`/`parity`. Both directions are asserted.
mk_case extras-declared
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/repo/.worktrees/dispatch-scout/pyproject.toml" <<'TOML'
[project]
name = "demo"
[project.optional-dependencies]
embeddings = ["sentence-transformers>=3"]
parity = ["pyarrow>=17"]
[tool.other]
embeddings = true
TOML
mk_uv_ok "$D"
rf "$D" refresh SCOUT_UV="$D/bin/uv"
case "$(cat "$D/uv-args" 2>/dev/null)" in
  *"--extra embeddings"*"--extra parity"*) ok "extras: declared extras ARE applied" ;;
  *) bad "extras: declared extras not applied — '$(cat "$D/uv-args" 2>/dev/null)'" ;;
esac
mk_case extras-absent
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
printf '[project]\nname = "demo"\n' > "$D/repo/.worktrees/dispatch-scout/pyproject.toml"
mk_uv_ok "$D"
rf "$D" refresh SCOUT_UV="$D/bin/uv"
case "$(cat "$D/uv-args" 2>/dev/null)" in
  *"--extra"*) bad "extras: an undeclared extra was passed — '$(cat "$D/uv-args" 2>/dev/null)'" ;;
  *) ok "extras: no extras are invented for a project that declares none" ;;
esac

# ── 5b) SCOUT_UV PINS THE BINARY: a decoy `uv` earlier in PATH must NOT be the one executed ─────
# The shipped script used to hard-prepend the macOS dirs, so a caller's PATH could not pin `uv` and
# a real one shadowed the suite's stub (agent-infra#1748). SCOUT_UV is that pin, so the decoy — the
# FIRST `uv` on PATH — must be ignored. On the PRE-FIX code this fails: SCOUT_UV did not exist, the
# decoy (or the system `uv`) ran, and no `--extra` argv was ever recorded.
mk_case uv-override
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
printf '[project]\nname = "demo"\n[project.optional-dependencies]\nembeddings = ["sentence-transformers>=3"]\n' > "$D/repo/.worktrees/dispatch-scout/pyproject.toml"
mkdir -p "$D/decoybin"
printf '#!/bin/bash\necho "DECOY $*" >> "%s/decoy-args"\nexit 7\n' "$D" > "$D/decoybin/uv"; chmod +x "$D/decoybin/uv"
mk_uv_ok "$D"
RF_PATH="$D/decoybin:$D/bin:$PATH" rf "$D" refresh SCOUT_UV="$D/bin/uv"
case "$(cat "$D/uv-args" 2>/dev/null)" in
  *"--extra embeddings"*) ok "SCOUT_UV: the pinned stub ran — PATH order did not override it" ;;
  *) bad "SCOUT_UV: the pinned stub did not run — uv-args='$(cat "$D/uv-args" 2>/dev/null)'" ;;
esac
[ ! -e "$D/decoy-args" ] && ok "SCOUT_UV: the earlier-PATH decoy uv was never executed" \
                        || bad "SCOUT_UV: the PATH decoy ran — $(cat "$D/decoy-args" 2>/dev/null)"
RF_PATH=""

# ── 6) `--check`: the READ-ONLY verdict the cell's `start` gate uses ────────────────────────────
# (a) provisionable → rc 0, names the tool and the not-applicable venv, and writes NOTHING.
mk_case check-ok
mk_tool "$D/tort/tools/collision_preflight.py"
rf "$D" check TORTOISE_REPO="$D/tort"
[ "$RC" -eq 0 ] && ok "--check: a provisionable repo passes (rc=0)" || bad "--check: rc=$RC — $OUT"
WANT_TOOL="$(cd "$D/tort" && pwd -P)/tools/collision_preflight.py"
case "$OUT" in
  *"pre-flight tool=$WANT_TOOL"*) ok "--check: names the resolved tool" ;;
  *) bad "--check: does not name the resolved tool (want $WANT_TOOL) — output: $OUT" ;;
esac
case "$OUT" in
  *"NOT APPLICABLE"*) ok "--check: reports the venv step as not-applicable, not failed" ;;
  *) bad "--check: does not report the venv applicability — output: $OUT" ;;
esac
[ ! -e "$D/uv-args" ] && [ ! -e "$D/repo/.worktrees/dispatch-scout/.venv" ] \
  && ok "--check: read-only (no uv run, no .venv created)" \
  || bad "--check: mutated the tree — uv-args='$(cat "$D/uv-args" 2>/dev/null)'"

# (b) not provisionable → rc 3, with the reason and the fix.
mk_case check-bad
rf "$D" check TORTOISE_REPO=
[ "$RC" -eq 3 ] && ok "--check: a non-provisionable repo is REFUSED (rc=3)" || bad "--check: rc=$RC — $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE"*"set TORTOISE_REPO="*) ok "--check: the refusal carries the reason AND the fix" ;;
  *) bad "--check: refusal lacks reason/fix — output: $OUT" ;;
esac
# A repo whose pyproject is present but whose `uv` is missing must also refuse, and say so. `uv`
# is pinned through SCOUT_UV to a path that does not exist, so the case is deterministic on ANY
# host: stripping PATH alone could not work because the shipped script re-added /usr/local/bin,
# where a real `uv` lives on the cmux cell (`/usr/local/bin/uv`) — the case then read CHECK OK.
mk_case check-no-uv
mk_tool "$D/tort/tools/collision_preflight.py"
printf '[project]\nname = "demo"\n' > "$D/repo/.worktrees/dispatch-scout/pyproject.toml"
RF_PATH="$D/bin:/usr/bin:/bin:/usr/sbin:/sbin" rf "$D" check TORTOISE_REPO="$D/tort" SCOUT_UV="$D/bin/no-such-uv"
RF_PATH=""
[ "$RC" -ne 0 ] && ok "--check: a pyproject with no uv on PATH is refused" \
                || bad "--check: passed with no uv — output: $OUT"
case "$OUT" in
  *"'uv' is not runnable"*"SCOUT_UV="*) ok "--check: the refusal names uv and the resolution that failed" ;;
  *) bad "--check: the refusal does not name uv — output: $OUT" ;;
esac

# (c) a scout that does not exist yet: `--check` must judge the venv the REFRESH will use, not the
# main checkout's (agent-infra#1748 review P2). `--check` must not create the worktree, but reading
# `$REPO/.venv/bin/python` as evidence was a FALSE PASS: the refresh uses `$SC/.venv/bin/python`, so
# a repo with a main-checkout venv and a broken `uv` passed the probe, then failed `uv sync` and
# exited the TRANSIENT 1 — no marker, nothing in `status`, retried forever.
mk_case check-no-scout
mk_tool "$D/tort/tools/collision_preflight.py"
rm -rf "$D/repo/.worktrees/dispatch-scout"
mkdir -p "$D/repo/.venv/bin"
printf '#!/bin/bash\nexit 0\n' > "$D/repo/.venv/bin/python"; chmod +x "$D/repo/.venv/bin/python"
printf '[project]\nname = "demo"\n' > "$D/repo/pyproject.toml"
rf "$D" check TORTOISE_REPO="$D/tort" SCOUT_UV="$D/bin/no-such-uv"
[ "$RC" -ne 0 ] && ok "--check: no scout yet + a repo pyproject + no uv is REFUSED" \
                || bad "--check: FALSE PASS — the main checkout's .venv read as the scout venv"
case "$OUT" in
  *"CHECK OK"*) bad "--check: printed CHECK OK without ever probing uv" ;;
  *) ok "--check: no CHECK OK when the scout venv cannot be provisioned" ;;
esac
# The same shape with `uv` runnable must pass — a probe that only ever refuses is a false block.
printf '#!/bin/bash\nprintf "ok\\n"; exit 0\n' > "$D/bin/uv"; chmod +x "$D/bin/uv"
rf "$D" check TORTOISE_REPO="$D/tort" SCOUT_UV="$D/bin/uv"
[ "$RC" -eq 0 ] && ok "--check: a no-scout repo with uv runnable still passes (no false block)" \
               || bad "--check: false block — rc=$RC — $OUT"
case "$OUT" in
  *"to be provisioned"*) ok "--check: names the venv as to-be-provisioned (not the main checkout's)" ;;
  *) bad "--check: does not name the venv provisioning — output: $OUT" ;;
esac

# ── 7) orch-loop.sh: a permanent failure STOPS the retry loop and is loud (was silent, forever) ─
# The shipped refresh block is extracted VERBATIM (not re-implemented) and driven with stub scripts.
# The pre-fix block discarded the exit status (`( … ) &`), so both cases below were indistinguishable
# and the block re-spawned forever. `wait` is appended so the backgrounded subshell settles.
# ⛔ THE TERMINATOR IS THE NEXT SECTION, NOT THE FIRST `^  fi$` (agent-infra#2019). The block used
# to contain no nested `if`, so "the first 2-space `fi`" and "the block's own `fi`" were the same
# line. The age probe below adds a nested `if` at exactly 2-space indent, and the extractor then cut
# the block off at ITS `fi` — before `refresh-candidates.sh` — so the whole of §7 fell through to
# the `else` bad() and its 13 arms stopped running. Anchoring on the section that FOLLOWS the block
# is invariant to how many `if`s the block grows; the `grep -q 'refresh-candidates.sh'` guard below
# still fails loudly if the extraction truncates for any other reason.
{
  # The block now calls two helpers, so the shipped definitions are extracted too. Without them the
  # age probe's `file_mtime_epoch` is a NOT FOUND, the `&&` short-circuits and the age is pinned at
  # the "unknown" default — every arm below would pass on a block whose age test could be inverted.
  grep -m1 '^is_num()' "$LOOP"
  awk '/^file_mtime_epoch\(\)/{f=1} f{print} f&&/^}$/{exit}' "$LOOP"
  # ⛔ AND THE RECORD-CONTRACT HELPERS (agent-infra#2308): the spawn line now RESOLVES the refresh
  # (`resolve_refresh_sh`) instead of using a literal path, and the rc≠0 arm quotes the pass's own cause
  # (`refresh_record_snapshot` → `refresh_cause_brief`). A resolver that is not extracted here is
  # `command not found` → rc=127 → neither the 2 nor the 1 arm fires → the pass never runs and seven
  # arms below go red on a CORRECT loop (measured at 97d9c33: 342/7). The cause helpers, left out, made
  # the rc≠0 line silently print `— ` with an empty cause and left that behaviour UNGRADED.
  awk '/# \[refresh-record:begin\]/{f=1} f{print} f&&/# \[refresh-record:end\]/{exit}' "$LOOP"
  awk '/^refresh_record_snapshot\(\)/{f=1} f{print} f&&/^}$/{exit}' "$LOOP"
  awk '/^refresh_record_field\(\)/{f=1} f{print} f&&/^}$/{exit}' "$LOOP"
  awk '/^refresh_cause_brief\(\)/{f=1} f{print} f&&/^}$/{exit}' "$LOOP"
  awk '/---- 3\) background backlog refresh/{f=1} /agent-infra#1709 rec 4/{exit} f{print}' "$LOOP"
} > "$T/refreshblock.sh"
printf '\nwait\n' >> "$T/refreshblock.sh"
# The extraction must be COMPLETE for the same reason the guard below exists: a block that lost the
# resolver still "contains refresh-candidates.sh", so the old guard alone cannot see the truncation.
if [ -s "$T/refreshblock.sh" ] && grep -q 'refresh-candidates.sh' "$T/refreshblock.sh" \
   && grep -q '^resolve_refresh_sh()' "$T/refreshblock.sh" \
   && grep -q '^refresh_cause_brief()' "$T/refreshblock.sh"; then
  ok "orch-loop: the refresh block is extracted from the shipped loop"
  BL="$T/block"
  mkdir -p "$BL"
  : > "$BL/candidates.txt"
  # (a) PERMANENT (rc=3): a marker is written, the log names it, and the next cycle does NOT retry.
  # ⛔ THE STUB CARRIES THE RECORD WRITER: these fixtures model a REAL refresh script, and one without
  # it makes the loop log a SEED-SKEW line in every arm below — noise that masks the arm under test.
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 3\n' "$BL" > "$BL/refresh-candidates.sh"
  O="$BL" LOG="$BL/log" bash "$T/refreshblock.sh" >/dev/null 2>&1
  [ -s "$BL/.refresh-blocked" ] && ok "orch-loop: rc=3 writes the MERGE-ONLY marker" \
                                || bad "orch-loop: rc=3 wrote no marker"
  grep -q 'BLOCKED (permanent)' "$BL/log" 2>/dev/null \
    && ok "orch-loop: rc=3 is logged as a PERMANENT block" \
    || bad "orch-loop: rc=3 is not logged loudly — $(cat "$BL/log" 2>/dev/null)"
  invoked_before="$(wc -c < "$BL/invoked" | tr -d ' ')"
  O="$BL" LOG="$BL/log" bash "$T/refreshblock.sh" >/dev/null 2>&1
  invoked_after="$(wc -c < "$BL/invoked" | tr -d ' ')"
  [ "$invoked_before" = "$invoked_after" ] \
    && ok "orch-loop: a blocked refresh is NOT retried on the next cycle (the silent loop is killed)" \
    || bad "orch-loop: retried a permanently blocked refresh ($invoked_before -> $invoked_after)"
  grep -q 'blocked (not retrying)' "$BL/log" 2>/dev/null \
    && ok "orch-loop: the skip is visible (each cycle logs why)" \
    || bad "orch-loop: the skip is silent"
  # (b) TRANSIENT (rc=1): no marker, logged as transient, and the next cycle DOES retry.
  # ⛔ `REFRESH_RETRY_BACKOFF_S=0` IS LOAD-BEARING HERE, NOT A SHORTCUT (agent-infra#3584): the shipped
  # default is a 30 s then 60 s in-cycle backoff, and this arm drives the block twice — 180 s of real
  # `sleep` for a property that has nothing to do with the delay. The delay itself, its doubling, the
  # attempt cap and the total-sleep budget are graded in (b1)-(b9),(b11) plus (b3b) below — with REAL
  # delays in (b7)/(b8)/(b9), not a stubbed clock: (b9) sleeps 10 s + 20 s on purpose, because a clock
  # stub is what let the doubling go ungraded in the first place (review round 2, P3). ⛔ THE ARM LABELS
  # ARE NOT A CONTIGUOUS RANGE (fresh-context review, P2): there is no (b5) and no (b10) — this comment
  # used to cite "(b1)-(b11) … (b7)/(b8)/(b9)/(b10)" and a grep of the suite yields exactly
  # (b1) (b2) (b3) (b3b) (b4) (b6) (b7) (b8) (b9) (b11), so the citation named a fourth real-delay arm
  # that does not exist. Cite what is there.
  BL2="$T/block2"; mkdir -p "$BL2"; : > "$BL2/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BL2" > "$BL2/refresh-candidates.sh"
  O="$BL2" LOG="$BL2/log" REFRESH_RETRY_BACKOFF_S=0 bash "$T/refreshblock.sh" >/dev/null 2>&1
  [ ! -e "$BL2/.refresh-blocked" ] && ok "orch-loop: rc=1 (transient) writes no permanent marker" \
                                   || bad "orch-loop: rc=1 wrongly marked permanent"
  grep -q 'FAILED rc=1 after ' "$BL2/log" 2>/dev/null \
    && ok "orch-loop: rc=1 is logged as transient" \
    || bad "orch-loop: rc=1 is not distinguished — $(cat "$BL2/log" 2>/dev/null)"
  # ⛔ AND THE CAUSE IS QUOTED, NOT BLANK (review P2). With the cause helpers missing from the
  # extraction this line printed `— ` and the assertion above still passed, so "the pass's own cause is
  # reported" was ungraded. `refresh_cause_brief` renders `stage=<x>: <why>` even with no record.
  # ⛔ THE PIN NOW SPELLS THE ATTEMPT COUNT (agent-infra#3584): the line used to read "(transient —
  # retried next cycle)", which described a retry policy the pass did not actually have. What a reader
  # needs from it is WAS THIS THE FIRST REFUSAL OR THE LAST ONE, so the count is part of the pin — a
  # reword that drops it reddens this arm instead of passing on the old wording.
  grep -q 'FAILED rc=1 after 3 attempt(s) — stage=' "$BL2/log" 2>/dev/null \
    && ok "orch-loop: rc=1 quotes the pass's OWN cause (not an empty tail)" \
    || bad "orch-loop: the rc=1 line carries no cause — $(cat "$BL2/log" 2>/dev/null | tail -1)"
  before="$(wc -c < "$BL2/invoked" | tr -d ' ')"
  O="$BL2" LOG="$BL2/log" REFRESH_RETRY_BACKOFF_S=0 bash "$T/refreshblock.sh" >/dev/null 2>&1
  after="$(wc -c < "$BL2/invoked" | tr -d ' ')"
  [ "$before" != "$after" ] && ok "orch-loop: a transient failure IS retried next cycle" \
                            || bad "orch-loop: a transient failure was not retried"
  # (b1-b6) THE IN-CYCLE RETRY (agent-infra#3584). The defect the issue's STATUS comment measured: a
  # TRANSIENT refresh failure was retried ONLY when the next cycle came round — 15-161 minutes away
  # (#3585) — so a hiccup a 30 s retry clears cost HOURS of origination and nothing escalated in
  # between. These arms drive the SHIPPED block, so deleting the loop reddens them: an
  # invoke-count assertion cannot pass on a block that invokes the pass once.
  #
  # (b1) the retry happens INSIDE one invocation, and the count is the attempt cap.
  BLR1="$T/retry1"; mkdir -p "$BLR1"; : > "$BLR1/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR1" > "$BLR1/refresh-candidates.sh"
  O="$BLR1" LOG="$BLR1/log" REFRESH_RETRY_BACKOFF_S=0 REFRESH_RETRY_MAX_ATTEMPTS=3 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n4="$(wc -c < "$BLR1/invoked" | tr -d ' ')"
  [ "$n4" = "3" ] && ok "orch-loop: a transient pass is retried 3x INSIDE one cycle, not once per cycle" \
                   || bad "orch-loop: in-cycle retry count was $n4, expected 3 (the retry loop did not run)"
  [ "$(grep -c 'retrying in 0s, on a SHORT BOUNDED BACKOFF INSIDE this cycle' "$BLR1/log" 2>/dev/null)" = "2" ] \
    && ok "orch-loop: each in-cycle retry is LOGGED with its attempt number and delay" \
    || bad "orch-loop: retries are silent — $(grep -c 'TRANSIENT rc=1' "$BLR1/log" 2>/dev/null) transient line(s) in the log"
  grep -q 'TRANSIENT rc=1 (attempt 1/3) — retrying in 0s' "$BLR1/log" 2>/dev/null \
    && ok "orch-loop: the retry line names the attempt out of the cap (attempt 1/3)" \
    || bad "orch-loop: the retry line does not name attempt N/cap — $(grep 'TRANSIENT rc=1' "$BLR1/log" 2>/dev/null | head -1)"
  # (b2) the cap is HONOURED, not decorative: cap=1 means exactly one attempt.
  BLR2="$T/retry2"; mkdir -p "$BLR2"; : > "$BLR2/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR2" > "$BLR2/refresh-candidates.sh"
  O="$BLR2" LOG="$BLR2/log" REFRESH_RETRY_BACKOFF_S=0 REFRESH_RETRY_MAX_ATTEMPTS=1 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n5="$(wc -c < "$BLR2/invoked" | tr -d ' ')"
  [ "$n5" = "1" ] && ok "orch-loop: the attempt cap is honoured (cap=1 makes exactly 1 attempt)" \
                   || bad "orch-loop: cap=1 still made $n5 attempt(s) — the cap is decorative"
  # (b3) the TOTAL-SLEEP BUDGET is the bound that keeps a retrying pass from outliving
  # REFRESH_STALE_LOCK_MIN (a reaped-mid-run pass would be the concurrent double-pass the lock
  # exists to prevent). A delay that cannot fit the budget must be REFUSED, not shortened silently.
  BLR3="$T/retry3"; mkdir -p "$BLR3"; : > "$BLR3/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR3" > "$BLR3/refresh-candidates.sh"
  O="$BLR3" LOG="$BLR3/log" REFRESH_RETRY_BACKOFF_S=30 REFRESH_RETRY_BUDGET_S=1 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n6="$(wc -c < "$BLR3/invoked" | tr -d ' ')"
  [ "$n6" = "1" ] && ok "orch-loop: a delay that does not fit the retry budget is NOT slept (no attempt 2)" \
                   || bad "orch-loop: slept past the declared retry budget ($n6 attempts)"
  grep -q 'the 1s in-cycle retry budget is spent' "$BLR3/log" 2>/dev/null \
    && grep -q 'stale-lock guard reaping this pass while it still runs' "$BLR3/log" 2>/dev/null \
    && ok "orch-loop: the budget refusal is REPORTED, naming the stale-lock guard it protects" \
    || bad "orch-loop: the budget refusal is silent or does not name the guard it protects — $(grep 'TRANSIENT' "$BLR3/log" 2>/dev/null | tail -1)"
  # (b3d) AN UNMEASURABLE BUDGET FAILS CLOSED, NOT OPEN (fresh-context review, P2 — measured). Bash's
  # arithmetic does not ERROR on an empty operand: `$(false)` expands to nothing, so
  # `_elapsed=$(( $(false) - _t0 ))` yields `-0`/a NEGATIVE value, the comparison below is false
  # forever, and the only bound that counts PASS RUNTIME silently stops refusing — fail-open in a
  # guard whose whole job is to keep a retrying pass from outliving the stale-lock window. That is
  # exactly the fork-starved box `fork_gate` exists for (#2293), i.e. when the bound matters most.
  # The lever is a `date` shim that fails ONLY `+%s` and delegates every other form, so the pass and
  # the age probe keep working and the retry block is the thing under test. It DISCRIMINATES: on the
  # pre-fix block `_elapsed` reads 0, `0 + delay` never exceeds the budget, and this arm makes the
  # full 3 attempts with no refusal line (measured) — the assertion is on the count, not on a grep.
  BLR13="$T/retry13"; mkdir -p "$BLR13/shim"; : > "$BLR13/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR13" > "$BLR13/refresh-candidates.sh"
  {
    printf '#!/bin/bash\n'
    printf 'for a in "$@"; do case "$a" in +%%s) exit 1 ;; esac; done\n'
    printf 'exec "%s" "$@"\n' "$(command -v date)"
  } > "$BLR13/shim/date"
  chmod +x "$BLR13/shim/date"
  O="$BLR13" LOG="$BLR13/log" REFRESH_RETRY_BACKOFF_S=0 REFRESH_RETRY_BUDGET_S=300 \
    PATH="$BLR13/shim:$PATH" bash "$T/refreshblock.sh" >/dev/null 2>&1
  n13="$(wc -c < "$BLR13/invoked" | tr -d ' ')"
  [ "$n13" = "1" ] && ok "orch-loop: a FAILED clock read fails CLOSED (budget treated as spent: 1 attempt, not 3)" \
                    || bad "orch-loop: an unmeasurable budget failed OPEN — $n13 attempt(s) taken"
  grep -q 'in-cycle retry budget cannot be MEASURED' "$BLR13/log" 2>/dev/null \
    && grep -q 'stale-lock guard' "$BLR13/log" 2>/dev/null \
    && ok "orch-loop: the unmeasurable-budget refusal is REPORTED and names the guard it protects" \
    || bad "orch-loop: the unmeasurable budget is silent — $(grep 'TRANSIENT' "$BLR13/log" 2>/dev/null | tail -1)"
  # (b3b) THE BUDGET HAS A CEILING TIED TO THE GUARD, so a typo cannot re-create the very double-pass
  # this block exists to prevent (review round 2, P2 — measured). The `case` above only rejects junk, so
  # `3000` (one extra zero) was ACCEPTED and bought 2000 s of sleep against a 1200 s stale-lock window.
  # The lever is REFRESH_STALE_LOCK_MIN itself: at 1 the guard is 60 s, so the effective budget must be
  # `min(300, guard/2)` = 30 s and a 40 s backoff must be REFUSED on the FIRST attempt. Instant (no sleep
  # is taken), and it distinguishes: without the ceiling the 3000 s budget accepts the sleep.
  BLR11="$T/retry11"; mkdir -p "$BLR11"; : > "$BLR11/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR11" > "$BLR11/refresh-candidates.sh"
  O="$BLR11" LOG="$BLR11/log" REFRESH_STALE_LOCK_MIN=1 REFRESH_RETRY_BACKOFF_S=40 \
    REFRESH_RETRY_MAX_ATTEMPTS=3 REFRESH_RETRY_BUDGET_S=3000 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n11="$(wc -c < "$BLR11/invoked" | tr -d ' ')"
  grep -q 'the 30s in-cycle retry budget is spent' "$BLR11/log" 2>/dev/null \
    && ok "orch-loop: a budget at/past the stale-lock guard is REFUSED (3000 -> 30s against a 60s guard)" \
    || bad "orch-loop: a 3000s budget survived against a 60s stale-lock guard — $(grep 'TRANSIENT' "$BLR11/log" 2>/dev/null | tail -1)"
  [ "$n11" = "1" ] && ok "orch-loop: …and the over-guard budget makes ONE attempt, so nothing is slept" \
                    || bad "orch-loop: the over-guard budget still made $n11 attempt(s)"
  # (b3e) THE CEILING IS THE CAP, NOT THE GUARD (fresh-context review, P2 — measured). Comparing the
  # budget against the GUARD left a band uncovered: every value in `(cap, guard)` passed through
  # unclamped, and the block's own residual (`budget + one attempt runtime`) then crossed the guard. A
  # budget is a bound on SLEEP; the pass also RUNS. So the comparand has to be the headroom itself
  # (`_budget_cap` = half the guard), not the guard. The lever is a budget of 50 against a 60 s guard:
  # `(cap=30, guard=60)` contains it, so a guard-comparison accepts it unchanged and then sleeps past
  # the window, while a cap-comparison clamps it to 30 and refuses on the FIRST attempt. It grades the
  # BAND specifically, which (b3b) cannot: 3000 is above the guard, so BOTH comparands clamp it.
  # Distinguishes on the count (1 vs 2) AND on the quoted budget (30s vs 50s). The backoff is 40 for
  # that reason: at a 30 s backoff the FIRST sleep exactly fits a clamped 30 s budget (`>` is strict),
  # so both revisions make 2 attempts and only the message differs — a weaker arm. At 40 the pre-fix
  # block sleeps 40 s (2 attempts, outliving a 60 s guard once the pass's own runtime is added) while
  # the fixed block refuses on the FIRST attempt with nothing slept.
  BLR14="$T/retry14"; mkdir -p "$BLR14"; : > "$BLR14/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR14" > "$BLR14/refresh-candidates.sh"
  O="$BLR14" LOG="$BLR14/log" REFRESH_STALE_LOCK_MIN=1 REFRESH_RETRY_BACKOFF_S=40 \
    REFRESH_RETRY_MAX_ATTEMPTS=3 REFRESH_RETRY_BUDGET_S=50 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n14="$(wc -c < "$BLR14/invoked" | tr -d ' ')"
  grep -q 'the 30s in-cycle retry budget is spent' "$BLR14/log" 2>/dev/null \
    && ok "orch-loop: a budget INSIDE the (cap,guard) band is CLAMPED to the cap (50 -> 30s against a 60s guard)" \
    || bad "orch-loop: a 50s budget survived against a 60s guard — the band is uncovered — $(grep 'TRANSIENT' "$BLR14/log" 2>/dev/null | tail -1)"
  [ "$n14" = "1" ] && ok "orch-loop: …and the band budget makes ONE attempt, so the pass never outlives the guard" \
                    || bad "orch-loop: the band budget slept past the guard ($n14 attempts) — the reaped-mid-run double-pass"
  # (b3c) A LEADING-ZERO GUARD IS NOT OCTAL (fresh-context review, P0 — measured). This block is the
  # file's FIRST octal-sensitive arithmetic use of REFRESH_STALE_LOCK_MIN, and that knob's only
  # validation is the digit-only `case` at `orch-loop.sh:2571-2572`, which ACCEPTS `08`/`09` because
  # both are all-digits. A bare `$(( 08 * 60 ))` aborts with `08: value too great for base`, and the
  # measured consequence is not cosmetic: the pass was NEVER invoked, `.refresh.lock` was left on disk
  # (the `rm -rf` sits downstream of the abort), the block still exited 0, and in the controller's own
  # `while` shape that error aborts the enclosing loop — the cycle loop exits after ONE cycle at rc=0,
  # so KeepAlive does not restart it. `10#` is the fix; this arm is the regression case it lacked.
  # It distinguishes on the INVOKE COUNT: with `08` a correct block retries normally (3 attempts at
  # BACKOFF=0), a pre-fix block makes ZERO. Instant (the retry budget is never reached at 240 s).
  BLR12="$T/retry12"; mkdir -p "$BLR12"; : > "$BLR12/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR12" > "$BLR12/refresh-candidates.sh"
  O="$BLR12" LOG="$BLR12/log" REFRESH_STALE_LOCK_MIN=08 REFRESH_RETRY_BACKOFF_S=0 \
    REFRESH_RETRY_MAX_ATTEMPTS=3 REFRESH_RETRY_BUDGET_S=300 bash "$T/refreshblock.sh" >"$BLR12/out" 2>&1
  n12="$(wc -c < "$BLR12/invoked" 2>/dev/null | tr -d ' ')"
  [ "$n12" = "3" ] && ok "orch-loop: a leading-zero REFRESH_STALE_LOCK_MIN (08) does not abort the pass (3 attempts, as at 8)" \
                    || bad "orch-loop: REFRESH_STALE_LOCK_MIN=08 gave ${n12:-0} attempt(s), expected 3 — the guard is being read as octal"
  # The arm's stderr is captured (NOT discarded) so this assertion can actually fire: an arith aborts
  # to stderr, and a `/dev/null` here made it vacuous — the first version of this arm kept this line
  # GREEN against a mutated block, which is why the capture is load-bearing rather than tidy.
  ! grep -q 'value too great for base' "$BLR12/out" "$BLR12/log" 2>/dev/null \
    && ok "orch-loop: …and no octal arithmetic error was raised" \
    || bad "orch-loop: the leading-zero guard raised an octal arithmetic error — $(grep -h 'value too great for base' "$BLR12/out" "$BLR12/log" 2>/dev/null | tail -1)"
  # (b4) A PERMANENT REFUSAL IS NEVER RETRIED IN-CYCLE. rc=3 and rc=78 are verdicts about the BOX, not
  # the network; retrying them is the #1736 defect. (Arm (a) grades the across-cycle half.)
  BLR4="$T/retry4"; mkdir -p "$BLR4"; : > "$BLR4/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 3\n' "$BLR4" > "$BLR4/refresh-candidates.sh"
  O="$BLR4" LOG="$BLR4/log" REFRESH_RETRY_BACKOFF_S=0 REFRESH_RETRY_MAX_ATTEMPTS=3 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n7="$(wc -c < "$BLR4/invoked" | tr -d ' ')"
  [ "$n7" = "1" ] && ok "orch-loop: rc=3 (NOT PROVISIONABLE) is NOT retried in-cycle" \
                  || bad "orch-loop: rc=3 was retried $n7 times in one cycle — a permanent refusal looped"
  BLR5="$T/retry5"; mkdir -p "$BLR5"; : > "$BLR5/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 78\n' "$BLR5" > "$BLR5/refresh-candidates.sh"
  O="$BLR5" LOG="$BLR5/log" REFRESH_RETRY_BACKOFF_S=0 REFRESH_RETRY_MAX_ATTEMPTS=3 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n8="$(wc -c < "$BLR5/invoked" | tr -d ' ')"
  [ "$n8" = "1" ] && ok "orch-loop: rc=78 (a config refusal) is NOT retried in-cycle" \
                  || bad "orch-loop: rc=78 was retried $n8 times in one cycle — a config error looped"
  # (b6) THE KNOBS ARE VALIDATED, not trusted — and the arm must be able to attribute its red to the
  # guard it names (review round 2, F3). The first version drove `abc` against THREE redundant resets,
  # so deleting the `case` screen left this arm GREEN (the length test and the `[ -ge ]` fallback each
  # restored the default). Each knob now has exactly ONE rejecting guard, so `abc` measures THAT guard:
  # remove it and `abc` survives to `[ "$_att" -ge "abc" ]`, which errors (read as false), the cap never
  # fires, and the invoke count is no longer 3.
  BLR6="$T/retry6"; mkdir -p "$BLR6"; : > "$BLR6/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR6" > "$BLR6/refresh-candidates.sh"
  O="$BLR6" LOG="$BLR6/log" REFRESH_RETRY_BACKOFF_S=0 REFRESH_RETRY_MAX_ATTEMPTS=abc \
    REFRESH_RETRY_BUDGET_S=1 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n9="$(wc -c < "$BLR6/invoked" | tr -d ' ')"
  [ "$n9" = "3" ] && ok "orch-loop: a junk REFRESH_RETRY_MAX_ATTEMPTS falls back to the default (3), not to no cap" \
                   || bad "orch-loop: REFRESH_RETRY_MAX_ATTEMPTS=abc gave $n9 attempt(s), expected the default 3"
  # (b11) the same guard is what rejects an OUT-OF-RANGE value, so the ceiling is real too.
  BLR8="$T/retry8"; mkdir -p "$BLR8"; : > "$BLR8/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR8" > "$BLR8/refresh-candidates.sh"
  O="$BLR8" LOG="$BLR8/log" REFRESH_RETRY_BACKOFF_S=0 REFRESH_RETRY_MAX_ATTEMPTS=99 \
    bash "$T/refreshblock.sh" >/dev/null 2>&1
  n99="$(wc -c < "$BLR8/invoked" | tr -d ' ')"
  [ "$n99" = "3" ] && ok "orch-loop: an OVER-RANGE attempt cap is rejected by the same guard (99 -> default 3)" \
                    || bad "orch-loop: REFRESH_RETRY_MAX_ATTEMPTS=99 gave $n99 attempt(s), expected the default 3"
  # (b8) THE BUDGET IS WALL CLOCK, NOT THE SUM OF THE SLEEPS (review round 2, F1). The stub SLEEPS 2 s
  # per pass and the backoff is 0, so a sleeps-only accumulator sees 0 + 0 <= 1 and retries, while a
  # wall-clock deadline sees 2 s spent and refuses. That is the difference the finding is about: the
  # pass's own runtime is what can walk it past the stale-lock guard, not the backoff.
  BLR9="$T/retry9"; mkdir -p "$BLR9"; : > "$BLR9/candidates.txt"
  printf '#!/bin/bash\nsleep 2\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR9" > "$BLR9/refresh-candidates.sh"
  O="$BLR9" LOG="$BLR9/log" REFRESH_RETRY_BACKOFF_S=0 REFRESH_RETRY_BUDGET_S=1 \
    bash "$T/refreshblock.sh" >/dev/null 2>&1
  n9b="$(wc -c < "$BLR9/invoked" | tr -d ' ')"
  [ "$n9b" = "1" ] && ok "orch-loop: the retry budget counts PASS RUNTIME, not just the sleeps (wall clock)" \
                    || bad "orch-loop: a 2 s pass was retried against a 1 s budget ($n9b attempts) — the budget is summing sleeps only"
  # ⛔ THE ELAPSED FIGURE CANNOT BE PINNED TO AN EXACT INTEGER (#4258, MEASURED). `_elapsed` is WALL
  # CLOCK from before the first attempt to after it, so the 2 s `sleep` is a LOWER bound: the attempt's
  # own fork/exec, the `date` calls and the fixture's process start all add to it. An integer pin
  # therefore grades the box — the same tree reads `2s` standalone and `3s` inside this suite's run on a
  # loaded box (the reading that made the literal `(2s` pin red), and `2s` in both settings on a quiet
  # one. What the arm actually owes is that the refusal REPORTS the measured figure and that the figure
  # is AT LEAST the pass runtime — a sleeps-only accumulator reports 0 and still fails.
  # ⛔ AND A LOWER BOUND ALONE IS NOT ENOUGH (review of this fix, P2). The first cut matched
  # `([2-9]|[1-9][0-9]+)`, which accepts ANY number from 2 upward — measured: printing an EPOCH figure
  # (`1795853518s`) in place of the elapsed seconds left this arm GREEN, so a wrong clock passed as "the
  # wall clock it measured". The figure is read out and bounded on BOTH sides. ⛔ THE UPPER BOX IS 5 s,
  # NOT 600 (second review, P2): a band that wide also admits every OTHER plausible-but-unmeasured
  # figure this suite has in reach — the 300 s budget, the 20 s stale-lock window, a doubled
  # accumulator — so it graded "contains a number", not "reports the elapsed seconds". The residual is
  # stated, not hidden: the digit IS wall clock (2 s of `sleep` plus fork/exec), so a loaded box can
  # read 3-4 s, and 5 s keeps that tolerance while REJECTING the budget, the stale-lock window and any
  # epoch/millisecond figure. An exact `(2s` pin needs a fixed clock; the shim at arm (b3d) above is the
  # FAILING `date`, and binding a fixed clock here would rewrite what the neighbouring rows measure.
  n9c="$(sed -n 's/.*the 1s in-cycle retry budget is spent (\([0-9][0-9]*\)s of wall clock already spent on the attempts so far.*/\1/p' "$BLR9/log" 2>/dev/null | head -1)"
  case "${n9c:-}" in ''|*[!0-9]*) n9c=0 ;; esac
  if [ "$n9c" -ge 2 ] && [ "$n9c" -le 5 ]; then
    ok "orch-loop: the budget refusal REPORTS the wall clock it measured (${n9c}s — at least the 2s pass runtime, and not the budget / the stale-lock window / an epoch), so a reader can audit the bound"
  else
    bad "orch-loop: the budget refusal does not report a plausible elapsed pass time — got '${n9c}s' (want 2..5) — $(grep 'budget is spent' "$BLR9/log" 2>/dev/null | head -1)"
  fi
  # (b7) THE PER-DELAY CAP IS GRADED, not assumed. The backoff is set far ABOVE
  # `REFRESH_RETRY_MAX_DELAY_S`, so a passing arm proves the clamp ran and the LOGGED delay is the cap
  # (a delay that was merely short would pass a weaker assertion). The budget is raised out of the way
  # so the clamp, not the budget, is what this arm measures — (b3) is the arm that measures the budget.
  BLR7="$T/retry7"; mkdir -p "$BLR7"; : > "$BLR7/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR7" > "$BLR7/refresh-candidates.sh"
  O="$BLR7" LOG="$BLR7/log" REFRESH_RETRY_BACKOFF_S=1000 REFRESH_RETRY_MAX_DELAY_S=1 \
    REFRESH_RETRY_MAX_ATTEMPTS=2 REFRESH_RETRY_BUDGET_S=10 bash "$T/refreshblock.sh" >/dev/null 2>&1
  n7b="$(wc -c < "$BLR7/invoked" | tr -d ' ')"
  grep -q 'TRANSIENT rc=1 (attempt 1/2) — retrying in 1s' "$BLR7/log" 2>/dev/null \
    && ok "orch-loop: a backoff above REFRESH_RETRY_MAX_DELAY_S is CLAMPED to it (logged delay is the cap)" \
    || bad "orch-loop: the per-delay cap did not run — $(grep 'TRANSIENT rc=1' "$BLR7/log" 2>/dev/null | head -1)"
  [ "$n7b" = "2" ] && ok "orch-loop: the clamped delay still fits the budget, so the second attempt is made" \
                   || bad "orch-loop: a clamped delay was wrongly refused ($n7b attempt(s), expected 2)"
  # (b9) THE DOUBLING IS GRADED, not merely claimed (fresh-context review, P2 — measured). Every arm
  # above drives BACKOFF=0 or BACKOFF=1, and `0 * 2 = 0` while a 1 s value is clamped by the per-delay
  # cap — so DELETING the doubling loop from the shipped block left this suite at 469/0, i.e. the
  # "backoff doubling from REFRESH_RETRY_BACKOFF_S" that the PR body, the commit message and the
  # registry entry all assert was a claim nothing could lose. This arm sets a backoff that is neither 0
  # nor at the cap and lifts the budget far above the 30 s the two delays need — note it is NOT left at
  # 999: the headroom clamp rewrites it to 300 (guard 20m → cap 300), which is still an order of
  # magnitude over 30 s, so the ONLY thing that can produce the second delay is the doubling: 10 s then
  # 20 s. (`REFRESH_RETRY_MAX_DELAY_S=999` is what is genuinely pushed out of the way.)
  BLR10="$T/retry10"; mkdir -p "$BLR10"; : > "$BLR10/candidates.txt"
  printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\nexit 1\n' "$BLR10" > "$BLR10/refresh-candidates.sh"
  O="$BLR10" LOG="$BLR10/log" REFRESH_RETRY_BACKOFF_S=10 REFRESH_RETRY_MAX_DELAY_S=999 \
    REFRESH_RETRY_MAX_ATTEMPTS=3 REFRESH_RETRY_BUDGET_S=999 bash "$T/refreshblock.sh" >/dev/null 2>&1
  grep -q 'TRANSIENT rc=1 (attempt 1/3) — retrying in 10s' "$BLR10/log" 2>/dev/null \
    && ok "orch-loop: the first backoff is REFRESH_RETRY_BACKOFF_S (10s)" \
    || bad "orch-loop: the first retry delay is not the configured backoff — $(grep 'TRANSIENT rc=1' "$BLR10/log" 2>/dev/null | head -1)"
  grep -q 'TRANSIENT rc=1 (attempt 2/3) — retrying in 20s' "$BLR10/log" 2>/dev/null \
    && ok "orch-loop: the backoff DOUBLES per attempt (10s then 20s, not 10s twice)" \
    || bad "orch-loop: the backoff did not double — attempt 2 delay: $(grep 'attempt 2/3' "$BLR10/log" 2>/dev/null | head -1)"
  # (c) BOUND THE MARKER'S EVIDENCE TO THE CURRENT RUN (agent-infra#1853 review P2). $LOG is
  # append-only and never rotated, so a bare `grep 'NOT PROVISIONABLE' "$LOG"` would quote a
  # PREVIOUS cycle's refusal as this run's reason — presenting a cause that no longer fired. The
  # marker must quote the CURRENT run's line only. Stubs write NOTHING to the log on the pre-fix
  # code, so the evidence region is empty and only `[ -s marker ]` is ever asserted; the stale seed
  # below makes the bound TESTABLE — on the unbounded grep it appears in the marker.
  BL3="$T/block3"; mkdir -p "$BL3"; : > "$BL3/candidates.txt"
  printf '[refresh] NOT PROVISIONABLE: STALE PREVIOUS CYCLE REFUSAL\n' > "$BL3/log"
  printf '#!/bin/bash\necho "[refresh] NOT PROVISIONABLE: CURRENT CYCLE REFUSAL" >> "%s/log"\nrefresh_record_write() { :; }\nexit 3\n' "$BL3" > "$BL3/refresh-candidates.sh"
  chmod +x "$BL3/refresh-candidates.sh"
  O="$BL3" LOG="$BL3/log" bash "$T/refreshblock.sh" >/dev/null 2>&1
  grep -q 'CURRENT CYCLE REFUSAL' "$BL3/.refresh-blocked" 2>/dev/null \
    && ok "orch-loop: the marker quotes the CURRENT run's refusal" \
    || bad "orch-loop: the marker does not quote the current refusal — $(cat "$BL3/.refresh-blocked" 2>/dev/null)"
  grep -q 'STALE PREVIOUS CYCLE REFUSAL' "$BL3/.refresh-blocked" 2>/dev/null \
    && bad "orch-loop: the marker quoted a PREVIOUS cycle's refusal as this run's reason" \
    || ok "orch-loop: a previous cycle's refusal is NOT presented as this run's reason"
  # (d)+(e) THE LATCH, DRIVEN (agent-infra#2019). The three `grep`s in §6b pin the TEXT of the fix;
  # these two pin its BEHAVIOUR, because a grep passes on an age test that is inverted, mis-scaled,
  # or never reached — which is precisely the defect class here (a gate that can never fire).
  #   (d) queue FULL (6 = the refresh's own LIMIT) + a STALE recorded pass  -> refresh, and say why
  #   (e) queue FULL + a FRESH recorded pass                                -> no rebuild (anti-thrash)
  # The pass record's mtime is aged with `touch -t` (POSIX `[[CC]YY]MMDDhhmm`), portable to BSD and
  # GNU alike; a FRESH one is simply written now, so neither arm depends on the host clock's era.
  mk_latch_case() { # <dir> — a full queue and a recorded pass in $1/state
    mkdir -p "$1/state"
    printf 'a\nb\nc\nd\ne\nf\n' > "$1/candidates.txt"
    printf 'listed=0 judged=0 queued=0 landed=0 limit=6 at=%s\n' "$(date +%s)" > "$1/state/refresh-funnel"
    printf '#!/bin/bash\nprintf "x" >> "%s/invoked"\nrefresh_record_write() { :; }\n' "$1" > "$1/refresh-candidates.sh"
    chmod +x "$1/refresh-candidates.sh"
  }
  BL4="$T/block4"; mk_latch_case "$BL4"; touch -t 200001010000 "$BL4/state/refresh-funnel"
  O="$BL4" LOG="$BL4/log" bash "$T/refreshblock.sh" >/dev/null 2>&1
  [ -s "$BL4/invoked" ] && ok "#2019: a FULL queue whose recorded pass is STALE is refreshed" \
                        || bad "#2019: a full-but-stale queue did NOT refresh — the latch is frozen again"
  grep -q 'refreshing anyway (#2019)' "$BL4/log" 2>/dev/null \
    && ok "#2019: the latch says WHY a full queue was refreshed anyway" \
    || bad "#2019: the latch refreshed without naming its cause — $(cat "$BL4/log" 2>/dev/null)"
  BL5="$T/block5"; mk_latch_case "$BL5"
  O="$BL5" LOG="$BL5/log" bash "$T/refreshblock.sh" >/dev/null 2>&1
  [ ! -s "$BL5/invoked" ] && ok "#2019: a full queue with a FRESH pass is NOT rebuilt (anti-thrash kept)" \
                          || bad "#2019: a fresh pass did not suppress the rebuild — the age floor is gone"
else
  bad "orch-loop: could not extract the refresh block"
fi

# ── 8) the pre-flight CONSULTS THE ISSUE-CLAIM REGISTRY, and fails CLOSED (#1850) ──────────────
# The defect this section exists for: the pre-flight tool enumerates immutable history (PRs,
# branches, worktrees, assignee) — and branches/worktrees are PER-MACHINE, so a PEER's lane is
# invisible until it first pushes. Nothing assigns the issue on dispatch, so both boxes read CLEAN
# and both dispatch. The registry read is the surface that closes it, and these cases drive the
# SHIPPED refresh with a REAL claim ref on a REAL (local) origin.
#
# NON-VACUITY, MEASURED: on the pre-change refresh-candidates.sh all three cases fail — (a) and (b)
# because the candidate IS queued (nothing reads the registry), (c) because the warning line does not
# exist. Reproduce against the pre-change tree by checking out the base revision of the script.
mk_gh_one_issue() {   # <dir> — the REST `gh` stub with issue 42 in the pool (#1962: see mk_gh_rest)
  mk_gh_rest "$1" 42
  mk_gh_wrapper "$1"
}

# (a) A LIVE claim from another box: the issue is a COLLISION, not CLEAN. It must not be queued
#     (nothing is dispatched on a guess) and must NOT be blacklisted (a claim is a window, not a
#     verdict), so the next pass re-attempts it.
mk_case claim-collision
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_issue_claim "$D" 42 600 || bad "claim-collision: could not seed the peer's issue claim"
rf "$D" refresh
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "claim-collision: #42 was QUEUED although a peer holds the issue claim — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
  *) ok "claim-collision: a peer's LIVE issue claim keeps #42 OUT of the backlog" ;;
esac
case "$OUT" in
  *"COLLISION (cross-box issue claim)"*) ok "claim-collision: the verdict NAMES the cross-box claim (not the tool's own surface)" ;;
  *) bad "claim-collision: the collision is not attributed to the claim registry — output: $OUT" ;;
esac
case "$(tr '\n' ' ' < "$D/o/checked.txt" 2>/dev/null)" in
  *42*) bad "claim-collision: #42 was BLACKLISTED — a transient claim must be re-attempted, not suppressed" ;;
  *) ok "claim-collision: #42 is left UNCHECKED for the next pass" ;;
esac
# ⛔ AND the pass must still SUCCEED. A claim collision is a COLLISION — one of the three verdicts the
# `usable` contract counts — so an all-claim-held pool must not be read as "judged NOTHING". Without
# this the cell logged `FAILED rc=1` every cycle in exactly the cross-box-collision state this check
# exists for, while having printed a verdict per candidate (#1853 review).
[ "$RC" -eq 0 ] && ok "claim-collision: the pass SUCCEEDS (rc=0 — a claim collision is a usable verdict)" \
               || bad "claim-collision: rc=$RC (want 0) — a pool of peer-held issues was reported as judging NOTHING — output: $OUT"
case "$OUT" in
  *"judged NOTHING"*) bad "claim-collision: the pass aborted as if it had no verdict — output: $OUT" ;;
  *) ok "claim-collision: no \"judged NOTHING\" abort over a pool of peer-held issues" ;;
esac

# (a2) THE WITHHELD/ORPHAN SPLIT IS A MEASUREMENT, NOT A COLUMN OF ZEROS (agent-infra#2094).
# The incident's pass ended at `backlog now 0` over 192 readable candidates, and that line is the
# healthiest-looking output this script can print. The two counters added for #2094 must each be able
# to be NON-ZERO, or the operator gets a column that always reads 0 (the absence of a measurement is
# not a measurement of emptiness). (a) above already produced the WITHHELD case; assert it there.
# ⚠️ The matcher names the STABLE part of the line: since agent-infra#3203 the aggregate also covers a
# lease that cannot be parsed (an ABSTENTION counted as withheld), so "live" is no longer the whole
# story and the assertion is on the prefix both cases share.
case "$OUT" in
  *"WITHHELD by a cross-box claim"*) ok "claim-withheld: a peer-claim hold (live, or an unparseable-lease abstention) is counted as WITHHELD (the short backlog is claims, not an empty pool)" ;;
  *) bad "claim-withheld: the withheld aggregate did not print — output: $OUT" ;;
esac
case "$OUT" in
  *"held-by-live"*) ok "claim-withheld: the withheld line carries the held-by-live token" ;;
  *) bad "claim-withheld: the withheld line does not name held-by-live — output: $OUT" ;;
esac
# ⛔ THE SAME PASS MUST ALSO LEAVE THE LEDGER RECORD (merge of #1729 and #2094). The two halves come
# from different upstream changes — #2094 counts a peer-held candidate as WITHHELD, #1729 records it
# in `state/collided` so the NEXT pass walks past it at no network cost — and they met in ONE arm of
# the verdict `case`. A resolution that keeps either side alone still passes both sides' own suites
# (each asserts only its own half), so nothing but THIS assertion pins that one pass does both: the
# issue is withheld from the backlog AND written to the ledger. On the pre-#1729 code `state/collided`
# does not exist at all, so this fails there; on the pre-#2094 code the WITHHELD line above is absent.
case "$(tr '\n' ' ' < "$D/o/state/collided" 2>/dev/null)" in
  *" 42"*) ok "claim-withheld: the peer-held issue is ALSO written to the collision ledger (#1729 + #2094 in one arm)" ;;
  *) bad "claim-withheld: the peer-held issue was NOT recorded in the collision ledger — [$(tr '\n' ' ' < "$D/o/state/collided" 2>/dev/null)] (the next pass would re-buy the same pre-flight)" ;;
esac
mk_case claim-collision-t3
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_t3_issue_claim "$D" 42 600 || bad "claim-collision-t3: could not seed the T3 issue claim"
rf "$D" refresh
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "claim-collision-t3: #42 was QUEUED although a T3 thread holds the issue claim" ;;
  *) ok "claim-collision-t3: a live T3-owned issue claim keeps #42 OUT of the backlog" ;;
esac
case "$OUT" in
  *"COLLISION (cross-box issue claim)"*) ok "claim-collision-t3: the verdict NAMES the T3 cross-box claim" ;;
  *) bad "claim-collision-t3: the T3 claim collision is not attributed to the claim registry — output: $OUT" ;;
esac
case "$OUT" in
  *"held-by-live"*) ok "claim-collision-t3: the withheld reason is held-by-live (no pid probe of a T3 owner)" ;;
  *) bad "claim-collision-t3: the T3 claim did not read held-by-live — output: $OUT" ;;
esac

# ⛔ THE ORPHAN CASE IS DRIVEN BY THE REGISTRY'S OWN HOST RULE, not by a stub: the claim is stamped by
# a host this box names DEAD, so the pre-flight returns CLEAN and the issue is QUEUED — with the reason
# recorded. CLAIM_DEAD_HOSTS is passed through rf's env passthrough, exactly as an operator would
# configure a fleet box.
mk_case claim-orphan
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_issue_claim "$D" 42 600 deadbox || bad "claim-orphan: could not seed the orphaned issue claim"
rf "$D" refresh CLAIM_DEAD_HOSTS=deadbox
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "claim-orphan: an ORPHANED claim does NOT withhold the issue — it is queued for dispatch" ;;
  *) bad "claim-orphan: #42 was NOT queued although its only claim is orphaned — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)' output: $OUT" ;;
esac
case "$OUT" in
  *"ONLY claim is ORPHANED"*) ok "claim-orphan: the pass SAYS the claim was orphaned (previously this left no trace at all)" ;;
  *) bad "claim-orphan: the orphan reason was not reported — output: $OUT" ;;
esac
case "$OUT" in
  *"held-by-orphan"*) ok "claim-orphan: the reason carries the held-by-orphan token" ;;
  *) bad "claim-orphan: the reason does not carry held-by-orphan — output: $OUT" ;;
esac

# (b) The registry is UNREACHABLE (origin removed): INCOMPLETE — never CLEAN. A registry outage must
#     not become a duplicate dispatch, so nothing is queued and nothing is blacklisted either.
mk_case claim-unreachable
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
git -C "$D/repo" remote set-url origin "$D/no-such-origin-anywhere.git"
rf "$D" refresh
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "claim-unreachable: #42 was queued on an UNREADABLE registry — a false CLEAN" ;;
  *) ok "claim-unreachable: an unreadable registry queues NOTHING (INCOMPLETE, never CLEAN)" ;;
esac
case "$OUT" in
  *"INCOMPLETE"*) ok "claim-unreachable: the refusal is named INCOMPLETE" ;;
  *) bad "claim-unreachable: no INCOMPLETE verdict — output: $OUT" ;;
esac
case "$(tr '\n' ' ' < "$D/o/checked.txt" 2>/dev/null)" in
  *42*) bad "claim-unreachable: #42 was blacklisted on an unreadable registry" ;;
  *) ok "claim-unreachable: #42 is left unchecked, so an outage does not consume an issue" ;;
esac
# ⛔ A PASS THE REGISTRY ANSWERED NOTHING FOR IS NOT A HEALTHY PASS (2026-10-16 review). The per-issue
# lines scroll away and `lanes: 0` + `backlog=0` is exactly what a quiet box looks like, so an
# unreadable registry used to be indistinguishable from "no work available". The pass must exit
# TRANSIENT, and it must say the registry (not the pool) was the reason.
[ "$RC" = "1" ] && ok "claim-unreachable: the pass exits TRANSIENT (1), not 0 — an outage is not 'no work'" \
               || bad "claim-unreachable: rc=$RC — a pass that queued nothing on an unreadable registry read as healthy"
case "$OUT" in
  *"of 1 pre-flighted issues INCOMPLETE"*) ok "claim-unreachable: the aggregate names how many the registry could not answer for" ;;
  *) bad "claim-unreachable: no aggregate INCOMPLETE line — output: $OUT" ;;
esac

# (c) The registry is NOT INSTALLED: REFUSED (agent-infra#2466, reversing the old fallback).
#     A missing registry is a registry that cannot answer, and an answer nobody can read is not
#     evidence of freedom — the old behaviour queued the issue unclaimed, which is exactly the
#     duplicate dispatch the registry exists to prevent. The cost of the reversal is one command
#     (`deploy-harness.sh`), named in the refusal; the cost of the old behaviour was two lanes on
#     one issue, on a box that could neither take the claim nor see a peer's.
mk_case claim-absent
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
# A genuinely MISSING file — not a bogus path in the environment. `CLAIMS_SH` was a test seam that
# three production callers had begun to honour, which let an ambient value disable the gate in one
# of them and not the others; the path is `$O/claims.sh` everywhere now, so the absence is staged by
# removing the file (2026-10-16 review).
rm -f "$D/o/claims.sh"
rf "$D" refresh
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "claim-absent: #42 was QUEUED with no registry — a missing registry is not freedom" ;;
  *) ok "claim-absent: a candidate is NOT queued when the registry is missing (fail-closed)" ;;
esac
case "$OUT" in
  *"is NOT INSTALLED"*"INCOMPLETE, never CLEAN"*) ok "claim-absent: the refusal NAMES the missing registry and its polarity" ;;
  *) bad "claim-absent: the refusal does not name the missing registry — output: $OUT" ;;
esac
# ⛔ AND THE PASS IS RED, NOT QUIET: an INCOMPLETE that queues nothing must not read as "no work
# available". This is the aggregate contract the refresh already documents; with the fallback gone it
# is the ONLY signal that an unprovisioned box has stopped dispatching.
[ "$RC" -ne 0 ] && ok "claim-absent: the pass EXITS NON-ZERO (an unreadable registry is a red run)" \
  || bad "claim-absent: the pass exited 0 while refusing every candidate (a silent stop)"

# (f) A REASON MUST BELONG TO THE CANDIDATE IT IS PRINTED FOR (cycle-22 review). `CLAIM_RESULT` is a
#     shell GLOBAL that the CLEAN arm reads to decide whether to print "queued because its ONLY claim is
#     ORPHANED" and to count a reclaim. Every path that leaves a reason also sources the registry — and
#     claims.sh resets the global at source time — so the read was not stale in practice; but that is a
#     reachability argument spanning TWO FILES, and this block's own rule is that neither line may claim
#     an action the script did not take. The reset at the top of each candidate makes it local, and this
#     case is what keeps the reset from being deleted as unreachable: with the registry ABSENT there is
#     no source to reset the global, so an inherited value survives to the CLEAN arm.
mk_case claim-stale-reason
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"          # the pool holds issue 42
# ⛔ A REGISTRY THAT ANSWERS CLEAN BUT NEVER RESETS THE GLOBAL (agent-infra#2466). This case used to
# stage the hazard by REMOVING the registry — the absence used to reach the CLEAN arm and queue. It
# no longer does (a missing registry is INCOMPLETE, case (c)), so the fixture now stages the same
# hazard directly: a reader that returns CLEAN and leaves `CLAIM_RESULT` untouched. The walk's own
# per-candidate reset is what must stop the inherited reason being printed for #42.
printf 'claim_issue_preflight() { return 0; }\n' > "$D/o/claims.sh"
rf "$D" refresh "CLAIM_RESULT=the only claim on #9999 is ORPHANED (ghostbox:1: held-by-orphan)"
case "$OUT" in
  *"ONLY claim is ORPHANED"*) bad "claim-stale-reason: an inherited CLAIM_RESULT was attributed to THIS candidate — output: $OUT" ;;
  *) ok "claim-stale-reason: a leftover reason is NOT printed for a candidate that produced none" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "claim-stale-reason: ... and the candidate is queued on its own CLEAN verdict (the reset does not block)" ;;
  *) bad "claim-stale-reason: #42 was not queued — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac

# (e) A REGISTRY THAT CANNOT ANSWER THE QUESTION IS NOT EVIDENCE OF FREEDOM. `$O/claims.sh` exists
#     but predates the issue key (install.sh reports that drift; the daemon executes the $O copy), so
#     the reader has nothing to call. Calling the missing function would return 127 — a value the
#     CLEAN arm's `case` would read as neither 1 nor 2 and therefore QUEUE. It must read INCOMPLETE.
#     The stub is written explicitly (rather than taken from git) so the case cannot silently become
#     "the current file" on a branch where the functions exist. ⛔ It must stay free of any
#     `git … "$@"` delegation shape: an unresolved git VERB is what the checkout guard fails closed
#     on (`unverifiable-verb`), and it refused to run this suite when the stub carried one.
mk_case claim-stale-registry
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
printf '# a registry that predates the issue key: sourceable, no claim_issue_* functions\nCLAIM_TTL=1800\n' > "$D/o/claims.sh"
rf "$D" refresh
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "claim-stale-registry: #42 was queued by a registry that cannot answer the issue-claim question" ;;
  *) ok "claim-stale-registry: a registry that cannot answer queues NOTHING (INCOMPLETE)" ;;
esac
case "$OUT" in
  *"predates the issue-claim reader"*) ok "claim-stale-registry: the refusal NAMES the stale registry" ;;
  *) bad "claim-stale-registry: the reason is not named — output: $OUT" ;;
esac
# ⛔ AND IT IS A PROVISIONING FAILURE, NOT A PER-ISSUE ONE (2026-10-16 review). A stale $O/claims.sh is
# LOCAL and PERMANENT, so answering INCOMPLETE per issue queues nothing FOREVER while the cell still
# reports RUNNING — the "looks alive and can only merge" defect this script has been fixed for twice
# (#1748, #1736). rc=3 is what orch-loop.sh turns into `.refresh-blocked` (stop retrying, name it).
[ "$RC" = "3" ] && ok "claim-stale-registry: the pass exits NOT-PROVISIONABLE (3) so the cell is not read as healthy" \
                 || bad "claim-stale-registry: rc=$RC — a permanent local drift exited 0 and would be retried forever"
case "$OUT" in
  *"NOT PROVISIONABLE"*) ok "claim-stale-registry: the permanent drift is reported on the provisioning channel" ;;
  *) bad "claim-stale-registry: no NOT PROVISIONABLE line — output: $OUT" ;;
esac

# (g) ⛔ AN UNRECOGNISED VERDICT CODE IS NOT A LICENCE TO DISPATCH (2026-10-16 review). The CLEAN arm
#     was `case 1) … 2) … *) CLEAN`, so ANY other code — 127 from a missing function, or whatever a
#     foreign/newer/older registry returns — was read as CLEAN and QUEUED the issue: fail-OPEN in the
#     one place the block declares it never fails open. Only an explicit 0 may queue.
#     The stub is a sourceable registry whose reader answers 7, the shape a future/foreign copy has.
mk_case claim-unrecognised
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
printf '# a registry whose verdict code this caller does not know\nclaim_issue_preflight() { return 7; }\n' > "$D/o/claims.sh"
rf "$D" refresh
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "claim-unrecognised: #42 was QUEUED on an unrecognised verdict code — fail-OPEN" ;;
  *) ok "claim-unrecognised: an unrecognised verdict code queues NOTHING (INCOMPLETE, never CLEAN)" ;;
esac
case "$OUT" in
  *"UNRECOGNISED verdict"*) ok "claim-unrecognised: the reason names the unrecognised code" ;;
  *) bad "claim-unrecognised: the unrecognised verdict is not named — output: $OUT" ;;
esac
[ "$RC" = "1" ] && ok "claim-unrecognised: the pass exits TRANSIENT so it is not read as 'no work'" \
                 || bad "claim-unrecognised: rc=$RC (want 1)"

# (f) And the CLEAN path still works WITH the registry installed and NO claim: the gate must not be a
#     blanket refusal. (Case 2 above already covers this shape, but it now runs with a real origin and
#     the registry present — this makes the "no claim => CLEAN" half explicit.)
mk_case claim-free
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
rf "$D" refresh
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "claim-free: with the registry readable and no claim, #42 IS queued (no false block)" ;;
  *) bad "claim-free: #42 was not queued although nothing holds it — output: $OUT" ;;
esac

# ── 9) orch-loop.sh's DISPATCH claims the issue, and a REFUSED claim does not dispatch ───────
# The registry read above only stops a PEER from QUEUEING the issue; the claim itself is taken when
# the controller forms its batch, and that CAS is what makes two simultaneous boxes safe (both can
# read CLEAN before either claims). The shipped batch block is extracted VERBATIM and driven against
# a real local origin with a real claims.sh, so the assertion is about the shipped code, not a
# re-implementation.
# ⛔ ANCHORED ON THE BATCH BODY, NOT ON `if [ -z …GATE_WHY` (review round 7). That pattern also
# matches the RELEASE branch above it, so the extraction began ~40 lines early: the fixture ran code
# this section does not describe (and a `command not found` inside it is swallowed by the harness's
# `2>/dev/null`, which would blame "nothing was batched"). The batch body starts at `: > "$O/.batch"`,
# so the opening `if` is SYNTHESISED and the body is copied verbatim from there.
awk '/^    : > "\$O\/\.batch"; K=0$/ { print "  if [ -z \"$GATE_WHY\" ]; then"; f=1 } f { print } f && /^    done < / { exit }' \
  "$LOOP" > "$T/dispatchblock.sh"
printf '\nfi\n' >> "$T/dispatchblock.sh"
# ⛔ THE BLOCK'S OWN INPUTS MUST EXIST IN THE FIXTURE (agent-infra#2054). The batch body now asks the
# PRODUCT FLOOR which file to read (`FLOOR_N="$(floor_norm …)"; ORDER_FILE="$(floor_choose_order …)"`),
# and `done < "$ORDER_FILE"` is what the loop reads. Undefined here, those calls return 127, ORDER_FILE
# comes out EMPTY, and the fixture reported "nothing was batched" — blaming the claim gate for a missing
# stub (measured: 8 red in this suite when the floor landed). The daemon has these functions, so the
# fixture takes them from the same shipped file rather than re-implementing them.
{
  sed -n '/^floor_norm() {/,/^}/p' "$LOOP"
  sed -n '/^floor_order() {/,/^}/p' "$LOOP"
  sed -n '/^floor_choose_order() {/,/^}/p' "$LOOP"
  # agent-infra#2054: the emergency yield is asked from inside this block too, so it is extracted with the
  # other three — otherwise its call returns 127 here, FLOOR_EMERGENCY comes out empty, and the fixture
  # would silently grade a floor that never consulted an emergency.
  sed -n '/^floor_emergency() {/,/^}/p' "$LOOP"
  cat "$T/dispatchblock.sh"
} > "$T/dispatchblock.fns" && mv "$T/dispatchblock.fns" "$T/dispatchblock.sh"
grep -q 'floor_choose_order()' "$T/dispatchblock.sh" && grep -q 'floor_emergency()' "$T/dispatchblock.sh" || { echo "  FAIL the dispatch fixture could not extract the product-floor functions from the shipped loop"; FAIL=$((FAIL+1)); }
if [ -s "$T/dispatchblock.sh" ] && grep -q 'claim_issue_acquire' "$T/dispatchblock.sh"; then
  ok "orch-loop: the dispatch block (with the issue claim) is extractable from the shipped loop"
  # ⛔ THE ANCHOR MUST START AT THE DISPATCH BLOCK (review round 7). `if [ -z … && /GATE_WHY/` also
  # matches the RELEASE branch above it, so the extraction silently began ~40 lines early and embedded
  # a call (`mp_release`) this fixture does not define — swallowed by `2>/dev/null`, so a future
  # unguarded call there would report "nothing was batched" and blame the wrong block.
  # ⛔ AND THE SYNTHESISED `if` MUST MATCH THE SHIPPED GUARD (review round 8, P1). The fixture invents
  # its opening line, so replacing the shipped entry condition with `if true; then` — dispatch past
  # EVERY gate — stayed green. The line immediately above the anchor IS the shipped guard; assert it.
  _anchor_ln="$(grep -n '^    : > "\$O/\.batch"; K=0$' "$LOOP" | head -1 | cut -d: -f1)"
  _guard_line=""
  [ -n "$_anchor_ln" ] && _guard_line="$(sed -n "$(( _anchor_ln - 1 ))p" "$LOOP")"
  if [ "$_guard_line" = '  if [ -z "$GATE_WHY" ]; then' ]; then
    echo "  ok orch-loop: the batch block is guarded by [ -z \"\$GATE_WHY\" ] exactly as the fixture assumes"
    PASS=$((PASS+1))
  else
    echo "  FAIL the shipped guard above the batch body is not the one the fixture synthesises: '${_guard_line}'"
    FAIL=$((FAIL+1))
  fi
  if grep -q 'mp_release\|mp_block_marker\|mp_released_marker' "$T/dispatchblock.sh"; then
    echo "  FAIL the extracted dispatch block carries the release branch — the anchor is not the batch block"
    FAIL=$((FAIL+1))
  else
    echo "  ok orch-loop: the extracted block is the BATCH block, not the release branch above it"
    PASS=$((PASS+1))
  fi
  # db <sandbox> — run the shipped block with $O/candidates.txt = 42 and $BATCH=1. The registry is
  # the SHIPPED claims.sh, sourced from $O with CLAIM_REPO set exactly as the loop's own cycle does
  # (sourcing it here is what makes `declare -f claim_issue_acquire` true, as it is in the daemon).
  db() {
    local d="$1"
    ( O="$d/o" LOG="$d/log" BATCH=1 OR="acme/widget" REPO="$d/repo" GATE_WHY="" \
      bash -c 'CLAIM_REPO="$REPO"; . "$O/claims.sh"; . "$1"' _ "$T/dispatchblock.sh" ) >/dev/null 2>&1
  }
  # db_orph <sandbox> — the same drive with a DEAD-host roster, so an ORPHANED claim is reclaimed on the
  # dispatch path (agent-infra#2094's own repair). Separated because the roster is the input under test.
  db_orph() {
    local d="$1"
    ( O="$d/o" LOG="$d/log" BATCH=1 OR="acme/widget" REPO="$d/repo" GATE_WHY="" CLAIM_DEAD_HOSTS="$2" \
      bash -c 'CLAIM_REPO="$REPO"; . "$O/claims.sh"; . "$1"' _ "$T/dispatchblock.sh" ) >/dev/null 2>&1
  }
  # (i) NO claim exists: the issue is claimed, recorded in .batch/dispatched.txt, and the commit this
  #     box pushed is written to state/issueclaim-42 for chain-merge.sh's FENCED release.
  DB1="$T/db-ok"; mkdir -p "$DB1/o/state" "$DB1/repo"
  git init -q --bare "$DB1/origin.git"; git init -q "$DB1/repo"
  git -C "$DB1/repo" remote add origin "$DB1/origin.git"
  cp "$HERE/claims.sh" "$DB1/o/claims.sh"
  printf '42\n' > "$DB1/o/candidates.txt"; : > "$DB1/o/dispatched.txt"
  db "$DB1"
  case "$(tr '\n' ' ' < "$DB1/o/.batch" 2>/dev/null)" in
    *42*) ok "orch-loop dispatch: the issue IS batched once it holds the claim" ;;
    *) bad "orch-loop dispatch: nothing was batched — log: $(cat "$DB1/log" 2>/dev/null)" ;;
  esac
  case "$(tr '\n' ' ' < "$DB1/o/dispatched.txt" 2>/dev/null)" in
    *42*) ok "orch-loop dispatch: the cleared issue is recorded in dispatched.txt" ;;
    *) bad "orch-loop dispatch: dispatched.txt was not written" ;;
  esac
  [ -s "$DB1/o/state/issueclaim-42" ] && ok "orch-loop dispatch: the claimed commit is recorded for the fenced release" \
                                      || bad "orch-loop dispatch: state/issueclaim-42 is missing (no fenced release possible)"
  one_left="$(git -C "$DB1/repo" ls-remote origin 'refs/claims/*' | wc -l | tr -d ' ')"
  [ "$one_left" = "1" ] && ok "orch-loop dispatch: the claim ref IS on origin (one box can now see it)" \
                         || bad "orch-loop dispatch: expected 1 claim ref on origin, found $one_left"
  # (i-b) AN ORPHANED CLAIM IS RECLAIMED ON THE DISPATCH PATH, AND THE RECLAIM IS LOGGED (#2094).
  # ⛔ THIS PIN EXISTS BECAUSE THE BRANCH WAS UNPINNED (cycle-6 review): deleting the `[dispatch] #$ISS
  # claim $CLAIM_RESULT` line left every suite green, so the ONE signal an operator has that a rename
  # has been repaired could vanish silently. It is also the incident's exact path: the claim's host is
  # gone (a DEAD-host roster here), the acquire wins the CAS, and the issue must still be batched.
  DB4="$T/db-orphan"; mkdir -p "$DB4/o/state" "$DB4/repo"
  git init -q --bare "$DB4/origin.git"; git init -q "$DB4/repo"
  git -C "$DB4/repo" remote add origin "$DB4/origin.git"
  cp "$HERE/claims.sh" "$DB4/o/claims.sh"
  mk_issue_claim "$DB4" 42 600 deadbox || bad "orch-loop dispatch: could not seed the orphaned claim"
  printf '42\n' > "$DB4/o/candidates.txt"; : > "$DB4/o/dispatched.txt"
  db_orph "$DB4" deadbox
  case "$(tr '\n' ' ' < "$DB4/o/.batch" 2>/dev/null)" in
    *42*) ok "orch-loop dispatch: an ORPHANED claim is reclaimed and the issue IS batched" ;;
    *) bad "orch-loop dispatch: an orphaned claim blocked the issue — log: $(cat "$DB4/log" 2>/dev/null)" ;;
  esac
  case "$(cat "$DB4/log" 2>/dev/null)" in
    *"[dispatch] #42 claim "*) ok "orch-loop dispatch: the RECLAIM is logged on the dispatch path (held-by-orphan is visible, not silent)" ;;
    *) bad "orch-loop dispatch: the reclaim left no log line — log: $(cat "$DB4/log" 2>/dev/null)" ;;
  esac
  case "$(cat "$DB4/log" 2>/dev/null)" in
    *rphan*|*eclaim*) ok "orch-loop dispatch: the log line carries the orphan/reclaim token" ;;
    *) bad "orch-loop dispatch: the log line does not name the orphan reason" ;;
  esac

  # (i-c) NO REGISTRY AT ALL: NOT batched (agent-infra#2466). This arm used to warn and dispatch
  #       unclaimed — the fail-open that makes a second cell's work invisible to this one. The
  #       assertion is deliberately NEGATIVE (nothing batched, nothing in dispatched.txt) plus a log
  #       line that NAMES the cause, because the failure it prevents is silent by construction.
  DB5="$T/db-noregistry"; mkdir -p "$DB5/o/state" "$DB5/repo"
  git init -q --bare "$DB5/origin.git"; git init -q "$DB5/repo"
  git -C "$DB5/repo" remote add origin "$DB5/origin.git"
  # deliberately NO cp of claims.sh into $DB5/o
  printf '42\n' > "$DB5/o/candidates.txt"; : > "$DB5/o/dispatched.txt"
  db "$DB5"
  case "$(tr '\n' ' ' < "$DB5/o/.batch" 2>/dev/null)" in
    *42*) bad "orch-loop dispatch: #42 was batched with NO claim registry (an absent registry is not freedom)" ;;
    *) ok "orch-loop dispatch: with no registry the issue is NOT batched (fail-closed)" ;;
  esac
  case "$(tr '\n' ' ' < "$DB5/o/dispatched.txt" 2>/dev/null)" in
    *42*) bad "orch-loop dispatch: #42 reached dispatched.txt with no claim registry" ;;
    *) ok "orch-loop dispatch: with no registry dispatched.txt is untouched (the candidate stays retryable)" ;;
  esac
  case "$(cat "$DB5/log" 2>/dev/null)" in
    *"claim-unreadable"*"no registry at"*) ok "orch-loop dispatch: the refusal names claim-unreadable and the missing path" ;;
    *) bad "orch-loop dispatch: the refusal does not name the cause — log: $(cat "$DB5/log" 2>/dev/null)" ;;
  esac

  # (ii) a PEER already holds it: NOT batched, NOT in dispatched.txt (so the issue stays in
  #      candidates.txt for the next cycle), and no lane can be spawned for work another box owns.
  DB2="$T/db-held"; mkdir -p "$DB2/o/state" "$DB2/repo"
  git init -q --bare "$DB2/origin.git"; git init -q "$DB2/repo"
  git -C "$DB2/repo" remote add origin "$DB2/origin.git"
  cp "$HERE/claims.sh" "$DB2/o/claims.sh"
  mk_issue_claim "$DB2" 42 600 || bad "orch-loop dispatch: could not seed the peer's claim"
  printf '42\n' > "$DB2/o/candidates.txt"; : > "$DB2/o/dispatched.txt"
  db "$DB2"
  case "$(tr '\n' ' ' < "$DB2/o/.batch" 2>/dev/null)" in
    *42*) bad "orch-loop dispatch: a HELD issue was batched anyway" ;;
    *) ok "orch-loop dispatch: a claim held by a peer leaves the issue OUT of the batch" ;;
  esac
  case "$(tr '\n' ' ' < "$DB2/o/dispatched.txt" 2>/dev/null)" in
    *42*) bad "orch-loop dispatch: a HELD issue was blacklisted in dispatched.txt" ;;
    *) ok "orch-loop dispatch: a held issue is NOT blacklisted (it returns next cycle)" ;;
  esac
  [ ! -e "$DB2/o/state/issueclaim-42" ] && ok "orch-loop dispatch: no release record was written for a refused claim" \
                                        || bad "orch-loop dispatch: a release record exists for a claim this box never took"
  # (iii) ⛔ A REGISTRY TOO OLD TO TAKE A CLAIM MUST NOT DISPATCH UNCLAIMED (2026-10-16 review). The
  #       pre-flight refuses every issue on such a box (case (e): rc=3 NOT PROVISIONABLE), so
  #       dispatching here is the fail-open half of that same condition — an issue a peer may already
  #       own goes out with no claim at all, while the box's own reader calls the registry unusable.
  DB3="$T/db-stale"; mkdir -p "$DB3/o/state" "$DB3/repo"
  git init -q --bare "$DB3/origin.git"; git init -q "$DB3/repo"
  git -C "$DB3/repo" remote add origin "$DB3/origin.git"
  printf '# a registry that predates the issue key: sourceable, no claim_issue_* functions\nCLAIM_TTL=1800\n' > "$DB3/o/claims.sh"
  printf '42\n' > "$DB3/o/candidates.txt"; : > "$DB3/o/dispatched.txt"
  db "$DB3"
  case "$(tr '\n' ' ' < "$DB3/o/.batch" 2>/dev/null)" in
    *42*) bad "orch-loop dispatch: a STALE registry dispatched the issue UNCLAIMED (fail-open)" ;;
    *) ok "orch-loop dispatch: a stale registry stops the dispatch (no claim is possible on this box)" ;;
  esac
  case "$(cat "$DB3/log" 2>/dev/null)" in
    *"predates the issue key"*) ok "orch-loop dispatch: the stale registry is NAMED in the log, with the fix" ;;
    *) bad "orch-loop dispatch: the stale-registry stop is not explained — log: $(cat "$DB3/log" 2>/dev/null)" ;;
  esac
else
  bad "orch-loop: could not extract the dispatch block carrying claim_issue_acquire"
fi

# ── 10) chain-merge.sh releases the issue claim on EVERY exit path, and the release is FENCED ────
# Kept OUT of the block above on purpose: nested there, a failure to extract the DISPATCH block
# silently SKIPPED these assertions — coverage that disappears exactly when something else broke is
# not coverage. Both blocks now fail independently.
# The shipped function is extracted (not re-implemented) and driven directly; the 90-minute PR wait
# that follows it in the real script is not part of it.
awk '/^release_issue_claim\(\) \{/{f=1} f{print} f&&/^}$/{exit}' "$HERE/chain-merge.sh" > "$T/release.sh"
if [ -s "$T/release.sh" ] && grep -q 'claim_issue_release' "$T/release.sh"; then
    ok "chain-merge: the issue-claim release is extractable from the shipped script"
    RL1="$T/rl-ok"; mkdir -p "$RL1/o/state" "$RL1/repo"
    git init -q --bare "$RL1/origin.git"; git init -q "$RL1/repo"
    git -C "$RL1/repo" remote add origin "$RL1/origin.git"
    cp "$HERE/claims.sh" "$RL1/o/claims.sh"
    # The box's own claim, minted and pushed the way orch-loop.sh does it; its commit is the fence.
    # (Separate assignments, NOT a prefix on `.` — see mk_issue_claim's note.)
    own="$( cd "$RL1/repo" || exit 1
            CLAIM_REPO="$RL1/repo"; CLAIM_OWNER_HOST=selfbox; export CLAIM_REPO CLAIM_OWNER_HOST
            . "$HERE/claims.sh"
            _claim_commit selfbox "$(( $(date +%s) + 600 ))" )"
    [ -n "$own" ] || bad "chain-merge: could not mint the box's own issue claim"
    git -C "$RL1/repo" push -q origin "$own:refs/claims/issue-42"
    printf '%s\n' "$own" > "$RL1/o/state/issueclaim-42"
    # ⛔ Separate ASSIGNMENTS, not a variable prefix on `.` — a prefix is a temporary environment for
    # that one command and bash RESTORES it afterwards, so the extracted function would read O/N/REPO
    # UNSET and abort under `set -u` (measured: the release silently did nothing). claims.sh is
    # sourced first because the record/fence convention (`claim_issue_release_record`) lives THERE,
    # not in this function — one implementation, one writer convention (see its comment).
    ( O="$RL1/o"; LOG="$RL1/o/log"; N=42; REPO="$RL1/repo"; CLAIM_REPO="$RL1/repo"
      CHAIN_CLAIM_COMMIT="$own"; export O LOG N REPO CLAIM_REPO CHAIN_CLAIM_COMMIT
      . "$RL1/o/claims.sh"; . "$T/release.sh"; release_issue_claim ) >/dev/null 2>&1
    rl_left="$(git -C "$RL1/repo" ls-remote origin 'refs/claims/*' | wc -l | tr -d ' ')"
    [ "$rl_left" = "0" ] && ok "chain-merge: the issue claim IS released on the exit path" \
                          || bad "chain-merge: the issue claim survived the release ($rl_left refs)"
    [ ! -e "$RL1/o/state/issueclaim-42" ] && ok "chain-merge: the release record is cleaned up" \
                                          || bad "chain-merge: the release record was left behind"
    # FENCING: a peer reclaimed the ref (its commit is the tip); OUR stale record must not delete it.
    RL2="$T/rl-stale"; mkdir -p "$RL2/o/state" "$RL2/repo"
    git init -q --bare "$RL2/origin.git"; git init -q "$RL2/repo"
    git -C "$RL2/repo" remote add origin "$RL2/origin.git"
    cp "$HERE/claims.sh" "$RL2/o/claims.sh"
    stale="$( cd "$RL2/repo" || exit 1
              CLAIM_REPO="$RL2/repo"; CLAIM_OWNER_HOST=selfbox; export CLAIM_REPO CLAIM_OWNER_HOST
              . "$HERE/claims.sh"
              _claim_commit selfbox "$(( $(date +%s) - 5 ))" )"
    peerc="$( cd "$RL2/repo" || exit 1
              CLAIM_REPO="$RL2/repo"; CLAIM_OWNER_HOST=peerbox; export CLAIM_REPO CLAIM_OWNER_HOST
              . "$HERE/claims.sh"
              _claim_commit peerbox "$(( $(date +%s) + 600 ))" )"
    [ -n "$peerc" ] || bad "chain-merge: could not mint the peer's claim for the fencing case"
    git -C "$RL2/repo" push -q origin "$peerc:refs/claims/issue-42"
    printf '%s\n' "$stale" > "$RL2/o/state/issueclaim-42"
    ( O="$RL2/o"; LOG="$RL2/o/log"; N=42; REPO="$RL2/repo"; CLAIM_REPO="$RL2/repo"
      CHAIN_CLAIM_COMMIT="$stale"; export O LOG N REPO CLAIM_REPO CHAIN_CLAIM_COMMIT
      . "$RL2/o/claims.sh"; . "$T/release.sh"; release_issue_claim ) >/dev/null 2>&1
    after_stale="$(git -C "$RL2/repo" ls-remote origin refs/claims/issue-42 | awk '{print $1}')"
    [ "$after_stale" = "$peerc" ] && ok "chain-merge: a STALE holder cannot delete the WINNER's issue claim (fenced)" \
                                   || bad "chain-merge: the fenced release deleted a peer's claim (${after_stale:-<gone>} vs $peerc)"
    # ⛔ GENERATION GUARD (2026-10-16 review). The handover record is keyed on the ISSUE, so the SAME
    # box can become the holder again while this chain is still alive (its lease lapsed; the chain is
    # still waiting on a PR) — and the re-acquire OVERWRITES the record with the new commit. A trap
    # that read the file when it FIRED would then fence on that NEWER commit, which IS the ref tip, so
    # the OLD chain would delete the claim of the chain that legitimately holds it and a peer would
    # read the issue as free: the duplicate this registry exists to prevent, and a fail-OPEN.
    # The chain captured ITS OWN commit at start; the mismatch must refuse the release AND leave the
    # newer generation's record alone (that chain still has to release its own claim).
    RL3="$T/rl-generation"; mkdir -p "$RL3/o/state" "$RL3/repo"
    git init -q --bare "$RL3/origin.git"; git init -q "$RL3/repo"
    git -C "$RL3/repo" remote add origin "$RL3/origin.git"
    cp "$HERE/claims.sh" "$RL3/o/claims.sh"
    older="$( cd "$RL3/repo" || exit 1
              CLAIM_REPO="$RL3/repo"; CLAIM_OWNER_HOST=selfbox; export CLAIM_REPO CLAIM_OWNER_HOST
              . "$HERE/claims.sh"
              _claim_commit selfbox "$(( $(date +%s) - 60 ))" )"
    newer="$( cd "$RL3/repo" || exit 1
              CLAIM_REPO="$RL3/repo"; CLAIM_OWNER_HOST=selfbox; export CLAIM_REPO CLAIM_OWNER_HOST
              . "$HERE/claims.sh"
              _claim_commit selfbox "$(( $(date +%s) + 600 ))" )"
    [ -n "$older" ] && [ -n "$newer" ] || bad "chain-merge: could not mint both generations for the guard case"
    git -C "$RL3/repo" push -q origin "$newer:refs/claims/issue-42"
    printf '%s\n' "$newer" > "$RL3/o/state/issueclaim-42"
    ( O="$RL3/o"; LOG="$RL3/o/log"; N=42; REPO="$RL3/repo"; CLAIM_REPO="$RL3/repo"
      CHAIN_CLAIM_COMMIT="$older"; export O LOG N REPO CLAIM_REPO CHAIN_CLAIM_COMMIT
      . "$RL3/o/claims.sh"; . "$T/release.sh"; release_issue_claim ) >/dev/null 2>&1
    gen_left="$(git -C "$RL3/repo" ls-remote origin refs/claims/issue-42 | awk '{print $1}')"
    [ "$gen_left" = "$newer" ] && ok "chain-merge: an OLDER chain cannot release the NEWER generation's claim (generation guard)" \
                               || bad "chain-merge: the older chain deleted the newer generation's claim (${gen_left:-<gone>} vs $newer)"
    [ -e "$RL3/o/state/issueclaim-42" ] && ok "chain-merge: the newer generation's record is left for ITS own release" \
                                        || bad "chain-merge: the generation-refused release consumed the newer generation's record"
    # ⛔ THE CAPTURE IS WIRED, NOT JUST THE GUARD (cycle-2 adversarial review). Every case above
    # INJECTS CHAIN_CLAIM_COMMIT, so deleting chain-merge.sh's capture line would leave them all GREEN
    # while the guard went INERT in production: the trap would pass an empty expectation, so the
    # release would fence on the record's CURRENT value — the live holder's own commit, which IS the
    # ref tip — and delete it. Drive the SHIPPED capture statement itself, with the record present.
    # ⛔ THE WIRING NOW LIVES IN THE SPAWNER, NOT IN chain-merge.sh (adversarial review): the chain
    # must NOT read the record itself, because a manual re-run starts after a possible re-acquire and
    # would capture a generation it never took. So the assertion moved to `dispatch-merge.sh`'s spawn
    # line — the one place that is milliseconds after the write — and chain-merge must simply inherit.
    gen_line="$(sed -n '/^  chain_gen=/p' "$HERE/dispatch-merge.sh" | head -1)"
    spawn_line="$(sed -n '/CHAIN_CLAIM_COMMIT=.\$chain_gen./p' "$HERE/dispatch-merge.sh" | head -1)"
    if [ -z "$gen_line" ] || [ -z "$spawn_line" ]; then
      bad "dispatch-merge: the generation INJECTION is GONE from the chain spawn — every chain would start with no generation and never release (or, worse, a future edit reintroduces reading the record)"
    else
      cap_val="$( cd / && O="$RL3/o" N=42 REPO="$RL3/repo" CLAIM_REPO="$RL3/repo"
                  eval "$gen_line" >/dev/null 2>&1
                  printf '%s' "${chain_gen:-}" )"
      [ "$cap_val" = "$newer" ] \
        && ok "dispatch-merge: the spawn READS the record this dispatch wrote (the guard is WIRED)" \
        || bad "dispatch-merge: the spawn read '${cap_val:-<empty>}' (want $newer) — the generation guard is inert in production"
    fi
    # ...and chain-merge must NOT re-derive it from the record. Assert the shipped line is the
    # inherit-only form: if someone puts the file read back, a stale re-run captures a generation it
    # never took and deletes the newer holder's claim (reproduced).
    grep -qx 'CHAIN_CLAIM_COMMIT="${CHAIN_CLAIM_COMMIT:-}"' "$HERE/chain-merge.sh" \
      && [ "$(grep -c 'claim_issue_record_commit\|state/issueclaim-' "$HERE/chain-merge.sh")" = "0" ] \
      && ok "chain-merge: the generation is INHERITED, never read from the shared record (a manual re-run gets none and refuses)" \
      || bad "chain-merge: the generation is being re-derived from the record — a re-run after a re-acquire would capture a generation it never took"
    # ⛔ NO CAPTURED GENERATION → REFUSE THE RELEASE (acceptance-review finding). The capture is empty
    # when the handover record did not exist at chain start (orch-loop.sh's `claim_issue_record`
    # failed — the loop logs that this chain cannot fence its release) or when `$O/claims.sh` predates
    # the reader. Treating an EMPTY expectation as "read the record now" is right for
    # dispatch-merge.sh, whose release runs milliseconds after the write; it is WRONG here, where the
    # trap can fire hours later: the record then holds whatever generation is current — the newer
    # holder's OWN commit, which IS the ref tip — so the stale chain would delete a live claim.
    # Refusing costs one lease; deleting the wrong claim duplicates work on two boxes.
    ( O="$RL3/o"; LOG="$RL3/o/log"; N=42; REPO="$RL3/repo"; CLAIM_REPO="$RL3/repo"; CHAIN_CLAIM_COMMIT=""
      export O LOG N REPO CLAIM_REPO CHAIN_CLAIM_COMMIT
      . "$RL3/o/claims.sh"; . "$T/release.sh"; release_issue_claim ) >/dev/null 2>&1
    empty_left="$(git -C "$RL3/repo" ls-remote origin refs/claims/issue-42 | awk '{print $1}')"
    [ "$empty_left" = "$newer" ] \
      && ok "chain-merge: with NO captured generation the release is REFUSED (a stale chain cannot delete a newer claim)" \
      || bad "chain-merge: it released on an EMPTY captured generation (${empty_left:-<gone>} vs $newer)"
    case "$(cat "$RL3/o/log" 2>/dev/null)" in
      *"no captured claim generation"*) ok "chain-merge: ...and the no-generation refusal is NAMED in the log" ;;
      *) bad "chain-merge: the no-generation refusal is silent — log: $(cat "$RL3/o/log" 2>/dev/null)" ;;
    esac
else
    bad "chain-merge: could not extract release_issue_claim from the shipped script"
fi

# ── 11) dispatch-merge.sh releases the claim on the NO-CHAIN path (#1850) ─────────────────────
# The worktree could not be created, so no lane and no chain are spawned — and `chain-merge.sh`'s
# EXIT trap, the NORMAL release path, never runs. Nothing else would ever release the claim, so a
# single failed `git worktree add` would hold a FREE issue across every box for the whole lease
# (CLAIM_ISSUE_TTL, 3h) while the reaper returned the issue to a pool every box then reads as
# another box's live claim. The shipped helper is extracted and driven directly.
awk '/^release_issue_claim_unspawned\(\) \{/{f=1} f{print} f&&/^}$/{exit}' "$HERE/dispatch-merge.sh" > "$T/unspawned.sh"
if [ -s "$T/unspawned.sh" ] && grep -q 'claim_issue_release_record' "$T/unspawned.sh"; then
  ok "dispatch-merge: the no-chain release helper is extractable from the shipped script"
  NS="$T/ns"; mkdir -p "$NS/o/state" "$NS/repo"
  git init -q --bare "$NS/origin.git"; git init -q "$NS/repo"
  git -C "$NS/repo" remote add origin "$NS/origin.git"
  cp "$HERE/claims.sh" "$NS/o/claims.sh"
  nsown="$( cd "$NS/repo" || exit 1
             CLAIM_REPO="$NS/repo"; CLAIM_OWNER_HOST=selfbox; export CLAIM_REPO CLAIM_OWNER_HOST
             . "$HERE/claims.sh"
             _claim_commit selfbox "$(( $(date +%s) + 600 ))" )"
  git -C "$NS/repo" push -q origin "$nsown:refs/claims/issue-77"
  printf '%s\n' "$nsown" > "$NS/o/state/issueclaim-77"
  ( O="$NS/o"; REPO="$NS/repo"; CLAIM_REPO="$NS/repo"; export O REPO CLAIM_REPO
    . "$NS/o/claims.sh"; . "$T/unspawned.sh"; release_issue_claim_unspawned 77 ) >/dev/null 2>&1
  ns_left="$(git -C "$NS/repo" ls-remote origin 'refs/claims/*' | wc -l | tr -d ' ')"
  [ "$ns_left" = "0" ] && ok "dispatch-merge: the no-chain path RELEASES the issue claim" \
                       || bad "dispatch-merge: the issue claim survived the no-chain path ($ns_left refs)"
  [ ! -e "$NS/o/state/issueclaim-77" ] && ok "dispatch-merge: the release record is consumed" \
                                       || bad "dispatch-merge: the release record was left behind"
  # An EMPTY record must delete NOTHING: it cannot fence, and an unfenced delete would remove a
  # peer's claim, which is the one thing the fence exists to prevent.
  NS2="$T/ns-empty"; mkdir -p "$NS2/o/state" "$NS2/repo"
  git init -q --bare "$NS2/origin.git"; git init -q "$NS2/repo"
  git -C "$NS2/repo" remote add origin "$NS2/origin.git"
  cp "$HERE/claims.sh" "$NS2/o/claims.sh"
  peer2="$( cd "$NS2/repo" || exit 1
            CLAIM_REPO="$NS2/repo"; CLAIM_OWNER_HOST=peerbox; export CLAIM_REPO CLAIM_OWNER_HOST
            . "$HERE/claims.sh"
            _claim_commit peerbox "$(( $(date +%s) + 600 ))" )"
  git -C "$NS2/repo" push -q origin "$peer2:refs/claims/issue-78"
  : > "$NS2/o/state/issueclaim-78"
  ( O="$NS2/o"; REPO="$NS2/repo"; CLAIM_REPO="$NS2/repo"; export O REPO CLAIM_REPO
    . "$NS2/o/claims.sh"; . "$T/unspawned.sh"; release_issue_claim_unspawned 78 ) >/dev/null 2>&1
  keep="$(git -C "$NS2/repo" ls-remote origin refs/claims/issue-78 | awk '{print $1}')"
  [ "$keep" = "$peer2" ] && ok "dispatch-merge: an EMPTY record cannot delete a peer's claim (no unfenced delete)" \
                         || bad "dispatch-merge: an empty record deleted or changed the claim (${keep:-<gone>} vs $peer2)"
else
  bad "dispatch-merge: could not extract release_issue_claim_unspawned from the shipped script"
fi

# ⛔ THE CHAIN-FAILURE BRANCH MUST NOT RELEASE A LANE THAT IS STILL RUNNING (cycle-2 adversarial
# review). The lane is spawned BEFORE the chain in the same loop body, so "no chain will ever run" is
# true while "nothing is running" is not: releasing there declares an issue this box is ACTIVELY
# implementing free, a peer claims it and duplicates the work, and this box still opens a PR nothing
# will merge. The branch must stop the lane first and release only once it is confirmed gone (if it
# cannot be stopped, KEEP the claim — the lease expiring it is the safe direction). The shipped
# branch is extracted and driven with a stubbed launcher, once for each outcome.
# ⛔ THE ANCHOR AND THE STUBS FOLLOW THE LAUNCHER. The chain is started through wt_spawn() now
# (worker-terminal.sh), so the branch is anchored on that call and the drive stubs the launcher's own
# verbs — the SUBJECT here is the branch's ORDERING (stop the lane, then release), not how a spawn
# reaches the surface, and stubbing the spawn is what lets the same branch be driven with the chain
# failing while the lane lives.
DM="$T/dm-branch.sh"
sed -n '/if wt_spawn "chain-/,/^  fi$/p' "$HERE/dispatch-merge.sh" > "$DM"
if [ -s "$DM" ] && grep -q 'release_issue_claim_unspawned' "$DM"; then
  ok "dispatch-merge: the chain-failure branch is extractable from the shipped script"
  # <lane alive> <kill succeeds> -> how many times the release ran
  run_branch() {
    ( N=42; O="$T/dm/o"; REPO="$T/dm/repo"; OR="owner/repo"; BR="feat/42-x"
      LANE_ALIVE="$1"; KILLABLE="$2"; released=0
      # ⛔ THE SLICE IS THE LOOP BODY, SO THE LOOP'S LOCALS MUST BE SUPPLIED. `refresh-scout.test.sh`
      # runs under `set -u`, and the #2033 merge added a worktree take-back to this branch: `WT` is
      # set two lines above the slice in the real script (`WT="tm-$N"`), but an extracted slice does
      # not carry it, so the subshell DIED on the unbound variable before it could print its count and
      # the assertion read '' — a failure of the harness, not of the code.
      # ⛔ THE TAKE-BACK IS STUBBED AT ITS OWN NAME (#2047). The slice used to call `wt_reap_if_empty`
      # directly; it now calls `reap_unused_worktree`, and an UNDEFINED verb in an extracted slice is
      # exactly the abort this comment exists for — measured: `reap_unused_worktree: command not found`
      # while the check still reported its count. The reap itself is proven by `dispatch-teardown.test.sh`
      # and `wt-lifecycle.test.sh`; this check counts RELEASES.
      WT="tm-$N"
      reap_unused_worktree() { :; }
      chain_gen=""   # the spawner sets this; the extracted branch only USES it
      wt_spawn() { return 1; }                                       # the chain cannot start
      wt_alive() { [ "$LANE_ALIVE" = 1 ]; }
      wt_close() { if [ "$KILLABLE" = 1 ]; then LANE_ALIVE=0; return 0; fi; return 1; }
      release_issue_claim_unspawned() { released=$(( released + 1 )); }
      . "$DM" >/dev/null 2>&1
      printf '%s' "$released" )
  }
  [ "$(run_branch 1 1)" = "1" ] \
    && ok "dispatch-merge: a chain that cannot start releases the claim AFTER stopping its lane" \
    || bad "dispatch-merge: the stopped-lane path did not release exactly once (got '$(run_branch 1 1)')"
  [ "$(run_branch 1 0)" = "0" ] \
    && ok "dispatch-merge: a chain that cannot start KEEPS the claim while its lane is still alive" \
    || bad "dispatch-merge: released the claim while lane-42 was STILL RUNNING — a peer would duplicate the work"
else
  bad "dispatch-merge: could not extract the chain-failure branch (or it no longer releases)"
fi

# ── 12) THE LISTINGS DRAW ON THE REST BUCKET, so a starved GraphQL bucket no longer starves the
#        READ — and a failed REST listing must FAIL, not write a short one (#1962) ────────
# THE MEASURED DEFECT. On all three cloud cells, for hours: `gh issue list` / `gh pr list` (GraphQL)
# answered `GraphQL: API rate limit already exceeded for user ID 81560491.` — one account, four boxes,
# one bucket — so every priority tier FAILED, the pass aborted UNREADABLE, and `candidates.txt` stayed
# at 0 lines. REST is a SEPARATE bucket, so the same box can list while GraphQL is exhausted. (a)
# proves that; (b) proves the other half — when REST fails too, the pass must FAIL rather than hand the
# reaper an empty `.open_iss`/`.pr_brs` or a pool that silently drops a tier.
# ⛔ WHAT IT DOES **NOT** PROVE: the
# per-candidate PRE-FLIGHT (`tools/collision_preflight.py`) still reads `gh issue view` / `gh pr list`
# and is fail-closed, so on a box where GraphQL is refused this change turns "the pool could not be
# READ" into "the pool was read and the pre-flight could not CERTIFY" — a named, later failure, NOT
# dispatch. Restoring dispatch there needs the `gh-rest` adapter on PATH (#1959/#1962), which is not
# deployed on the cells. A heading that said "no longer stops dispatch" would assert, in prose, the
# exact claim the shipped script's own comment (refresh-candidates.sh, the "WHAT THIS DOES NOT FIX"
# block) exists to deny — and no test would go red for it, because prose is not behaviour.
echo; echo "── the listings use the REST bucket: a starved GraphQL bucket no longer starves the READ ──"

# (0) THE HELPER'S OWN REFUSALS AND ITS PAGINATION ARE DRIVEN, NOT ASSUMED. `rest_list` carries five
#     fail-closed guards — an unmodelled flag, a flag with no value, a non-numeric limit, an unknown
#     listing kind, and a page that is SHORT or EMPTY while the LINK header still advertises a next
#     page. Every one is category A (each prevents a WRONG answer being read as a complete one) and
#     NONE is reachable from the five call sites, so a test that only drove the call sites would never
#     execute them. The SHIPPED helper is extracted and called directly; `run_bounded` turns "it
#     hangs" into a failure instead of wedging the suite (the pre-fix form spun for ever on a flag
#     with no value — measured). The last case is the MULTI-PAGE SUCCESS path: ten full pages, whose
#     page files are only concatenated in order if they are zero-padded (`p010` sorts before `p2`
#     otherwise), so the ordering claim is measured rather than asserted.
echo; echo "── the REST helper's own refusals ──"
run_bounded() {  # <seconds> <cmd...> — 124 means it did not finish. Output is the CALLER's business:
                 # it must not be swallowed here, or every assertion that reads a message or a row
                 # count passes vacuously (measured — that is how three of these assertions first
                 # "passed").
  local secs="$1"; shift
  "$@" & local pid=$!
  local i=0 max=$((secs * 10))
  while [ "$i" -lt "$max" ]; do
    kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; return $?; }
    sleep 0.1; i=$((i + 1))
  done
  kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  return 124
}
{ awk '/^rest_fail\(\) \{/{f=1} f{print} f&&/^\}$/{f=0}' "$REFRESH"
  awk '/^rest_list\(\) \{/{f=1} f{print} f&&/^\}$/{f=0}' "$REFRESH"; } > "$T/rest.sh"
# the two shipped functions, extracted verbatim. A missing extraction is a FAILURE, never a skip.
if [ -s "$T/rest.sh" ]; then
  HD="$T/restcase"; mkdir -p "$HD"
  cat > "$HD/gh" <<'SH'
#!/bin/bash
# page 1: a FULL page that advertises a next page. page 2: no rows, but STILL advertises one — the
# vanished-page shape, which must be refused rather than read as the end of the collection.
case "$*" in
  # ANCHORED on `&page=1`, not `page=1`: the URL also carries `per_page=100`, whose `page=1` is a
  # PREFIX of `page=100` — an unanchored pattern answers every page with page 1's full answer and the
  # vanished-page check can then never fire (measured: n=100 on every page).
  *"&page=1"*) printf 'HTTP/2.0 200 OK\r\nLink: <x?page=2>; rel="next"\r\n\r\n'
               jq -n '[range(100)|{number:.}]' ;;
  *) printf 'HTTP/2.0 200 OK\r\nLink: <x?page=3>; rel="next"\r\n\r\n[]\n' ;;
esac
SH
  chmod +x "$HD/gh"
  # ⛔ `set -u` IS PART OF WHAT IS UNDER TEST: the shipped script sets it (refresh-candidates.sh:16),
  # so a `set -u` regression inside `rest_list` (an unguarded expansion) would be invisible to a driver
  # running with default options. Same class the install-probe driver pins for install.sh.
  cat > "$T/rr.sh" <<'RS'
set -u
. "$1"; shift
OR=acme/widget
rest_list "$@"
RS
  drv() { run_bounded 5 bash "$T/rr.sh" "$T/rest.sh" "$@"; }
  # drv_out — the same call WITHOUT the bound. `run_bounded` no longer swallows output, so both
  # preserve it; the unbounded form is used where the stub is deterministic (the risk is a wrong
  # ANSWER, not a hang), and the bounded one where the pre-fix code HUNG (a flag with no value).
  drv_out() { bash "$T/rr.sh" "$T/rest.sh" "$@"; }
  PATH="$HD:$PATH"; export PATH
  drv issues --repo acme/widget --json number > /dev/null 2>"$HD/err"; rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && ok "rest_list refuses an UNMODELLED flag (rc=$rc, no hang) — a dropped filter is a wrong answer" \
                  || bad "rest_list accepted/dropped an unmodelled flag (rc=$rc)"
  drv issues --repo acme/widget --limit > /dev/null 2>"$HD/err"; rc=$?
  # ⛔ THE MESSAGE, NOT THE STATUS. Under this driver's `set -u` the UNGUARDED form also exits non-zero
  # (`$2: unbound variable` — measured), so an rc-only assertion stays green with the guard deleted,
  # while a caller that does NOT run `set -u` spins for ever (measured: still running after 6 s). The
  # guard's own words are the only thing that separates "the helper refused" from "the shell aborted".
  grep -q "listing flag '--limit' needs a value" "$HD/err" 2>/dev/null && noval=1 || noval=0
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$noval" -eq 1 ] \
    && ok "rest_list refuses a flag with NO VALUE AT THE GUARD (rc=$rc, 'needs a value') instead of spinning for ever" \
    || bad "rest_list did not refuse a value-less flag at the guard (rc=$rc; 124 = it hung; message='$(head -1 "$HD/err")')"
  drv issues --repo acme/widget --limit abc > /dev/null 2>"$HD/err"; rc=$?
  # ⛔ THE MESSAGE, NOT JUST THE STATUS: without the guard the helper pages and then dies inside the
  # final `jq --argjson limit abc` (measured rc=2, "invalid JSON text passed to --argjson") — a
  # non-zero rc that has nothing to do with a limit being unbounded.
  grep -q 'is not a number' "$HD/err" 2>/dev/null && lim_msg=1 || lim_msg=0
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && [ "$lim_msg" -eq 1 ] \
    && ok "rest_list refuses a NON-NUMERIC limit AT THE GUARD (rc=$rc, 'is not a number') rather than paging unbounded" \
    || bad "rest_list did not refuse a non-numeric limit at the guard (rc=$rc, message='$(head -1 "$HD/err")')"
  drv widgets > /dev/null 2>"$HD/err"; rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && ok "rest_list refuses an UNKNOWN listing kind (rc=$rc)" \
                  || bad "rest_list accepted an unknown listing kind (rc=$rc)"
  drv_out issues --repo acme/widget --limit 500 --jq '.[].number' > "$HD/out" 2>"$HD/err"; rc=$?
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && ok "rest_list REFUSES a vanished page (LINK still advertises a next page, body has none)" \
                  || bad "rest_list read a vanished page as the end of the collection (rc=$rc) — a truncated listing at rc 0"
  # ⛔ WHICH GUARD FIRED, because two of them cover this shape on a middle page: the short-page guard
  # (`n < 100`) also catches `n == 0`, so an assertion on rc alone stays green if the VANISH half is
  # deleted. The `page == pages` case below is the one only the vanish guard can catch.
  grep -q 'answered with 0 rows' "$HD/err" 2>/dev/null && ok "the refusal is the VANISHED-PAGE one ('answered with 0 rows'), not the short-page one" \
                                                        || bad "the vanished-page case was refused by another guard: '$(head -1 "$HD/err")'"
  # ── the LAST requested page vanishing: the short-page guard is gated out here (`page < pages`), so
  # only the vanish guard stands between the caller and 400 of 500 rows at rc 0 (measured on the
  # pre-fix helper: rc=0, rows=400).
  HDL="$T/restcase-lastvanish"; mkdir -p "$HDL"
  cat > "$HDL/gh" <<'SH'
#!/bin/bash
pg="$(printf '%s' "$*" | sed -n 's/.*&page=\([0-9]*\).*/\1/p')"; [ -n "$pg" ] || pg=1
if [ "$pg" -lt 5 ]; then
  printf 'HTTP/2.0 200 OK\r\nLink: <x?page=%s>; rel="next"\r\n\r\n' "$((pg+1))"
  jq -n --argjson p "$pg" '[range(100)|{number: (($p-1)*100 + .)}]'
else
  # the last page requested (limit 500 -> 5 pages) answers EMPTY while still advertising a next page
  printf 'HTTP/2.0 200 OK\r\nLink: <x?page=6>; rel="next"\r\n\r\n[]\n'
fi
SH
  chmod +x "$HDL/gh"
  PATH="$HDL:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 500 --jq '.[].number' > "$HDL/out" 2>"$HDL/err"; rc=$?
  PATH="${PATH#$HDL:}"; export PATH
  [ "$rc" -ne 0 ] && [ ! -s "$HDL/out" ] \
    && ok "rest_list refuses a VANISHED LAST PAGE instead of returning the 400 rows it had (rc=$rc, 0 rows emitted)" \
    || bad "a vanished last page returned $(wc -l < "$HDL/out") row(s) at rc=$rc — a 500-row listing truncated to 400 ($(head -1 "$HDL/err"))"
  # ⛔ The LAST PAGE case must also be refused BY THE VANISH GUARD, not by a transport error: with the
  # stub's `[]`+next answer a broken stub (measured, while the stub itself was malformed) returned
  # rc=1 with an empty body and the assertion above passed for the wrong reason.
  grep -q 'answered with 0 rows' "$HDL/err" 2>/dev/null && ok "the last-page refusal is the VANISHED-PAGE one, with the 400 rows already read" \
                                                        || bad "the last-page case was refused by another path: '$(head -1 "$HDL/err")'"
  PATH="${PATH#$HD:}"; export PATH
  [ ! -s "$HD/out" ] && ok "rest_list emits NO rows for a refused listing (nothing for a caller to mistake for an answer)" \
                     || bad "rest_list emitted rows while refusing: $(head -2 "$HD/out" | tr '\n' ' ')"

  # ── a SHORT page that still advertises a next page is a stripped page, not the end ─────────────
  # GitHub returns exactly per_page rows on every page but the last, so 40 rows + `rel="next"` is the
  # shape a filtering intermediary produces. Read as a complete listing it returns a SHORT `.pr_brs`
  # at rc 0, which makes `has_pr` false for issues that DO have a PR (#1705) — the same hazard as an
  # empty one, just quieter.
  HD2="$T/restcase-short"; mkdir -p "$HD2"
  cat > "$HD2/gh" <<'SH'
#!/bin/bash
printf 'HTTP/2.0 200 OK\r\nLink: <x?page=2>; rel="next"\r\n\r\n'
jq -n '[range(40)|{number:.}]'
SH
  chmod +x "$HD2/gh"
  PATH="$HD2:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 500 --jq '.[].number' > "$HD2/out" 2>"$HD2/err"; rc=$?
  PATH="${PATH#$HD2:}"; export PATH
  # ⛔ BY MESSAGE, like the vanish cases: a stub that simply FAILS also yields rc≠0, and that false
  # PASS was measured (a broken stub answered nothing and both this and the empty-body case went green).
  grep -q 'a short page is not a complete listing' "$HD2/err" 2>/dev/null && short_msg=1 || short_msg=0
  [ "$rc" -ne 0 ] && [ "$short_msg" -eq 1 ] \
    && ok "rest_list REFUSES a SHORT page that still advertises a next page (rc=$rc, 'not a complete listing')" \
    || bad "rest_list did not refuse a short page at the guard (rc=$rc, message='$(head -1 "$HD2/err")', rows=$(wc -l < "$HD2/out"))"
  [ ! -s "$HD2/out" ] && ok "the short-page refusal emits NO rows either" \
                      || bad "the short-page refusal still emitted $(wc -l < "$HD2/out") row(s)"

  # ── the `--label` is URL-ENCODED: an unencoded `&` INJECTS a query parameter ────────────────────
  # ⛔ PINNED BY NOTHING BEFORE THIS CASE (review, MEASURED): replacing the `jq -Rr @uri` encoding
  # with the raw value left the suite GREEN, while the request became a DIFFERENT question —
  # `--label 'a&b c'` sends `labels=a&b c=` and the tier reads as EMPTY, which is the #8465 priority
  # inversion the guard's own comment names. The assertion reads the WIRE (the argv the stub received),
  # not the flag, so it cannot pass on a label that merely looks encoded.
  HDQ="$T/restcase-label"; mkdir -p "$HDQ"
  cat > "$HDQ/gh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$(dirname "$0")/url"
printf 'HTTP/2.0 200 OK\r\n\r\n[]\n'
SH
  chmod +x "$HDQ/gh"
  PATH="$HDQ:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 10 --label 'a&b c' > /dev/null 2>"$HDQ/err"; rc=$?
  PATH="${PATH#$HDQ:}"; export PATH
  url="$(head -1 "$HDQ/url" 2>/dev/null)"
  case "$url" in
    *'labels=a%26b%20c'*) ok "the --label is URL-ENCODED on the wire (an '&' cannot inject a parameter)" ;;
    *) bad "the label reached the API UNENCODED — a label with '&' changes the query: '$url' (rc=$rc)" ;;
  esac

  # ── an EMPTY body on a 200 is a vanished body, not 'no rows' ────────────────────────────────
  # Real `gh api -i` answers an empty collection with headers + `[]`. Only 204/304 may carry no body,
  # so a 200 with nothing after the headers must be refused: read as 'no rows' it writes an EMPTY
  # `.pr_brs` at rc 0 — the #1705 trigger the reaper's absence-vs-empty rule exists to shut.
  HD3="$T/restcase-empty"; mkdir -p "$HD3"
  printf '#!/bin/bash\nprintf "HTTP/2.0 200 OK\\r\\ncontent-type: application/json\\r\\n\\r\\n"\n' > "$HD3/gh"
  chmod +x "$HD3/gh"
  PATH="$HD3:$PATH"; export PATH
  drv_out pulls --repo acme/widget --limit 10 --jq '.[]|.head.ref' > "$HD3/out" 2>"$HD3/err"; rc=$?
  PATH="${PATH#$HD3:}"; export PATH
  grep -q 'with an EMPTY body' "$HD3/err" 2>/dev/null && empty_msg=1 || empty_msg=0
  [ "$rc" -ne 0 ] && [ "$empty_msg" -eq 1 ] \
    && ok "rest_list REFUSES a 200 with an EMPTY body (rc=$rc, 'EMPTY body') — 'no content' is 204, not an empty 200" \
    || bad "rest_list did not refuse a bodyless 200 at the guard (rc=$rc, message='$(head -1 "$HD3/err")') — that writes an empty .pr_brs"
  # …and the legitimate no-content shape is still a valid empty answer
  HD4="$T/restcase-204"; mkdir -p "$HD4"
  printf '#!/bin/bash\nprintf "HTTP/2.0 204 No Content\\r\\n\\r\\n"\n' > "$HD4/gh"
  chmod +x "$HD4/gh"
  PATH="$HD4:$PATH"; export PATH
  drv_out pulls --repo acme/widget --limit 10 --jq '.[]|.head.ref' > "$HD4/out" 2>"$HD4/err"; rc=$?
  PATH="${PATH#$HD4:}"; export PATH
  [ "$rc" -eq 0 ] && [ ! -s "$HD4/out" ] && ok "rest_list accepts a 204 as a real empty answer (rc=0, no rows)" \
                                      || bad "rest_list did not accept a 204 (rc=$rc, out=$(wc -l < "$HD4/out") rows)"

  # ── A 403 IS NOT NECESSARILY A RATE LIMIT (rest_fail has three branches; the whole-script case
  #    only ever reaches the rate-limit one, because its stub says "rate limit"). Deleting the
  #    permission branch would silently collapse two different diagnoses into the generic message,
  #    and the suite would stay green — measured.
  HD403="$T/restcase-403"; mkdir -p "$HD403"
  printf '#!/bin/bash\necho "gh: Resource not accessible by integration (HTTP 403)" >&2\nexit 1\n' > "$HD403/gh"
  chmod +x "$HD403/gh"
  PATH="$HD403:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 10 > /dev/null 2>"$HD403/err"; rc=$?
  PATH="${PATH#$HD403:}"; export PATH
  grep -q 'HTTP 403 with no rate-limit wording' "$HD403/err" 2>/dev/null && perm_msg=1 || perm_msg=0
  [ "$rc" -ne 0 ] && [ "$perm_msg" -eq 1 ] \
    && ok "rest_fail names a PERMISSION 403 as such, and does not call it a rate limit" \
    || bad "rest_fail mis-diagnosed a permission 403: '$(head -1 "$HD403/err")'"
  # ── A RATE LIMIT IS NOT ALWAYS A 403, AND THE LOG MUST NOT INVENT ONE. GitHub answers secondary
  #    limits with 429; the branch used to print a hardcoded "HTTP 403" and drop the provider's text,
  #    which is the only evidence of the real status. Both halves are asserted: the status comes from
  #    the message, and the message is carried.
  # ⛔ THE BODY IS LONGER THAN THE LOG'S 240-CHAR CUT ON PURPOSE. GitHub's secondary-limit text carries
  # a variable-length request-ID/timestamp tail, so on the real thing the "(HTTP 429)" sits past the
  # truncation — parsing the status out of the truncated copy reads `HTTP ?` and this case is the only
  # one that can see it (a short body passes either way).
  HD429="$T/restcase-429"; mkdir -p "$HD429"
  cat > "$HD429/gh" <<'GH429'
#!/bin/bash
echo "gh: You have exceeded a secondary rate limit. Please wait a few minutes before you try again. For more information on scraping GitHub and how it may affect your use of GitHub's features, please see https://docs.github.com/get-started/using-github/githubs-terms-of-service . request ID 5A1B:2C3D:4E5F:6789:ABCD:EF01 and timestamp 2026-10-17T22:27:11.123Z. (HTTP 429)" >&2
exit 1
GH429
  chmod +x "$HD429/gh"
  PATH="$HD429:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 10 > /dev/null 2>"$HD429/err"; rc=$?
  PATH="${PATH#$HD429:}"; export PATH
  [ "$rc" -ne 0 ] && grep -q 'RATE-LIMITED (HTTP 429' "$HD429/err" 2>/dev/null \
    && ok "rest_fail reads a 429 rate limit AS a 429 (not a hardcoded 403)" \
    || bad "rest_fail mis-stated a 429 rate limit: '$(head -1 "$HD429/err")'"
  grep -q 'HTTP 403' "$HD429/err" 2>/dev/null \
    && bad "rest_fail claimed HTTP 403 for a 429 — the log now names a cause the provider never gave" \
    || ok "rest_fail does not claim HTTP 403 for a 429"
  grep -q 'secondary rate limit' "$HD429/err" 2>/dev/null \
    && ok "rest_fail carries the provider's own words through the rate-limit branch" \
    || bad "rest_fail dropped the provider's message in the rate-limit branch: '$(head -1 "$HD429/err")'"
  HD404="$T/restcase-generic"; mkdir -p "$HD404"
  printf '#!/bin/bash\necho "gh: something else went wrong" >&2\nexit 1\n' > "$HD404/gh"
  chmod +x "$HD404/gh"
  PATH="$HD404:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 10 > /dev/null 2>"$HD404/err"; rc=$?
  PATH="${PATH#$HD404:}"; export PATH
  grep -q 'listing FAILED (page 1)' "$HD404/err" 2>/dev/null && gen_msg=1 || gen_msg=0
  [ "$rc" -ne 0 ] && [ "$gen_msg" -eq 1 ] \
    && ok "rest_fail falls back to the generic PAGE-naming refusal for anything else" \
    || bad "rest_fail did not fall back to the generic refusal: '$(head -1 "$HD404/err")'"

  # ── A SHORT LAST PAGE WITH A NEXT PAGE IS A TRUNCATION, not the end of the collection ────────
  # The shape a PAGE-POSITION exemption misses: `--limit 500` reads 5 pages, pages 1-4 are full, page 5
  # returns 40 rows and STILL advertises page 6. Measured on the position-gated helper: rc=0 with 440
  # rows — a truncated `.pr_brs`, which makes `has_pr` false for issues that DO have a PR (#1705). The
  # exemption must be a FILLED WINDOW, not "we happen to be on the last page".
  HDS="$T/restcase-shortlast"; mkdir -p "$HDS"
  cat > "$HDS/gh" <<'SH'
#!/bin/bash
pg="$(printf '%s' "$*" | sed -n 's/.*&page=\([0-9]*\).*/\1/p')"; [ -n "$pg" ] || pg=1
printf 'HTTP/2.0 200 OK\r\nLink: <x?page=%s>; rel="next"\r\n\r\n' "$((pg+1))"
if [ "$pg" -lt 5 ]; then jq -n --argjson p "$pg" '[range(100)|{number: (($p-1)*100 + .)}]'
else jq -n '[range(40)|{number: (400 + .)}]'; fi
SH
  chmod +x "$HDS/gh"
  PATH="$HDS:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 500 --jq '.[].number' > "$HDS/out" 2>"$HDS/err"; rc=$?
  PATH="${PATH#$HDS:}"; export PATH
  grep -q 'a short page is not a complete listing' "$HDS/err" 2>/dev/null && sl_msg=1 || sl_msg=0
  [ "$rc" -ne 0 ] && [ "$sl_msg" -eq 1 ] \
    && ok "rest_list REFUSES a short LAST page that still advertises a next page (rc=$rc, window not filled)" \
    || bad "a short last page returned $(wc -l < "$HDS/out") row(s) at rc=$rc — a 500-row window truncated to 440"

  # ── …while a FULL last page that advertises a next page is FINE (the window is filled) ───────
  # The other side of the same branch: refusing here would break every multi-page listing whose window
  # ends exactly on a page boundary — the common case, since all five shipped limits are multiples of
  # 100. Without this case, over-tightening the guard to "any next link on the last page" stays green.
  HDF="$T/restcase-fullwindow"; mkdir -p "$HDF"
  cat > "$HDF/gh" <<'SH'
#!/bin/bash
pg="$(printf '%s' "$*" | sed -n 's/.*&page=\([0-9]*\).*/\1/p')"; [ -n "$pg" ] || pg=1
printf 'HTTP/2.0 200 OK\r\nLink: <x?page=%s>; rel="next"\r\n\r\n' "$((pg+1))"
jq -n --argjson p "$pg" '[range(100)|{number: (($p-1)*100 + .)}]'
SH
  chmod +x "$HDF/gh"
  PATH="$HDF:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 500 --jq '.[].number' > "$HDF/out" 2>"$HDF/err"; rc=$?
  PATH="${PATH#$HDF:}"; export PATH
  [ "$rc" -eq 0 ] && [ "$(wc -l < "$HDF/out")" -eq 500 ] \
    && ok "a FULL last page that advertises a next page is ACCEPTED (rc=0, 500 rows — the window is filled)" \
    || bad "a full last page was refused/miscounted: rc=$rc, rows=$(wc -l < "$HDF/out") — $(head -1 "$HDF/err")"

  # ── THE SMALL-LIMIT EXEMPTION: a `--limit 10` caller must not be refused over a next page ────────────────────
  # A one-page caller (`--limit 10`) that gets 40 rows and a `rel="next"` must NOT be refused: the
  # next page is one it never asked for. Without the exemption the short-page guard would refuse every
  # small-limit listing on a busy repo; nothing else in this block exercises that branch (the 40-row
  # case above asks for 500, so it refuses on the short-page rule regardless).
  HD10="$T/restcase-limit10"; mkdir -p "$HD10"
  cat > "$HD10/gh" <<'SH'
#!/bin/bash
printf 'HTTP/2.0 200 OK\r\nLink: <x?page=2>; rel="next"\r\n\r\n'
jq -n '[range(40)|{number:.}]'
SH
  chmod +x "$HD10/gh"
  PATH="$HD10:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 10 --jq '.[].number' > "$HD10/out" 2>"$HD10/err"; rc=$?
  PATH="${PATH#$HD10:}"; export PATH
  [ "$rc" -eq 0 ] && [ "$(wc -l < "$HD10/out")" -eq 10 ] \
    && ok "a --limit 10 caller is NOT refused over a next page it never asked for (rc=0, 10 rows)" \
    || bad "the page<pages exemption is broken: rc=$rc, rows=$(wc -l < "$HD10/out") — $(head -1 "$HD10/err")"

  # ── /issues RETURNS PULL REQUESTS: they must not become DISPATCH CANDIDATES ─────────────────────
  # Both kinds, because the rule is ASYMMETRIC and deleting it stayed green before these cases: the
  # `map(select(has("pull_request") | not))` filter had no assertion of its own (measured: replacing
  # it with `(.)` left the suite GREEN). The hazard is the POOL, not
  # the reaper — a labelled PR passes the tier programs (`no assignee, non-epic title`), is queued as
  # `0 <PR#>`, enters `dispatched.txt`, and a lane is spawned for a PR number. `kind=pulls` must keep
  # every row: `.pr_brs` feeds the #1705 `has_pr` check.
  HDP="$T/restcase-prrows"; mkdir -p "$HDP"
  cat > "$HDP/gh" <<'SH'
#!/bin/bash
printf 'HTTP/2.0 200 OK\r\n\r\n'
case "$*" in
  *"/pulls"*) jq -n '[{"number":900,"pull_request":{"url":"u"},"head":{"ref":"pr-branch"}},{"number":901,"head":{"ref":"pr-branch-2"}}]' ;;
  *)          jq -n '[{"number":41,"title":"a real issue"},{"number":900,"title":"a PR","pull_request":{"url":"u"}}]' ;;
esac
SH
  chmod +x "$HDP/gh"
  PATH="$HDP:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 10 --jq '.[].number' > "$HDP/out" 2>"$HDP/err"; rc=$?
  [ "$rc" -eq 0 ] && [ "$(cat "$HDP/out")" = "41" ] \
    && ok "kind=issues DROPS the pull_request row and keeps the real issue (out=$(tr '\n' ' ' < "$HDP/out"))" \
    || bad "kind=issues did not drop the PR row: rc=$rc, out=$(tr '\n' ' ' < "$HDP/out") — $(head -1 "$HDP/err")"
  drv_out pulls --repo acme/widget --limit 10 --jq '.[]|.head.ref' > "$HDP/out2" 2>"$HDP/err"; rc=$?
  PATH="${PATH#$HDP:}"; export PATH
  [ "$rc" -eq 0 ] && [ "$(wc -l < "$HDP/out2")" -eq 2 ] \
    && ok "kind=pulls KEEPS every row (2 head refs — .pr_brs is deliberately unfiltered)" \
    || bad "kind=pulls dropped a row: rc=$rc, out=$(tr '\n' ' ' < "$HDP/out2") — $(head -1 "$HDP/err")"

  # ── THE MULTI-PAGE SUCCESS PATH, in order ──────────────────────────────────────────────────
  # Ten full pages. The page files are concatenated by a GLOB, so this only comes back in order if
  # they are ZERO-PADDED — plain `p*.json` sorts `p10` BEFORE `p2`, and `.[0:$limit]` would then
  # truncate rows from the wrong pages. The numbers are page-continuous, so a mis-ordered
  # concatenation is visible in the sequence, not just in the count.
  HD5="$T/restcase-pages"; mkdir -p "$HD5"
  cat > "$HD5/gh" <<'SH'
#!/bin/bash
pg="$(printf '%s' "$*" | sed -n 's/.*&page=\([0-9]*\).*/\1/p')"
[ -n "$pg" ] || pg=1
if [ "$pg" -lt 10 ]; then nxt="Link: <x?page=$((pg+1))>; rel=\"next\"\r\n"; else nxt=""; fi
printf "HTTP/2.0 200 OK\r\n$nxt\r\n"
jq -n --argjson p "$pg" '[range(100)|{number: (($p-1)*100 + .)}]'
SH
  chmod +x "$HD5/gh"
  PATH="$HD5:$PATH"; export PATH
  drv_out issues --repo acme/widget --limit 1000 --jq '.[].number' > "$HD5/out" 2>"$HD5/err"; rc=$?
  PATH="${PATH#$HD5:}"; export PATH
  [ "$rc" -eq 0 ] && [ "$(wc -l < "$HD5/out")" -eq 1000 ] && ok "rest_list reads 10 pages and returns all 1000 rows (rc=0)" \
                  || bad "multi-page read: rc=$rc, rows=$(wc -l < "$HD5/out") (want 1000) — $(head -2 "$HD5/err" | tr '\n' ' ')"
  [ "$(head -1 "$HD5/out")" = "0" ] && [ "$(tail -1 "$HD5/out")" = "999" ] && ok "the pages are concatenated IN ORDER (first=0, last=999)" \
                  || bad "page order is wrong: first='$(head -1 "$HD5/out")' last='$(tail -1 "$HD5/out")' (want 0 and 999) — a plain p*.json glob sorts p010 before p2"
  # sorted -n -c: 0 when the file is already numerically ascending; uniq -d catches a duplicate page.
  sort -n -c "$HD5/out" 2>/dev/null; mono=$?
  dup="$(sort -n "$HD5/out" | uniq -d | head -1)"
  [ "$mono" -eq 0 ] && [ -z "$dup" ] && ok "the 1000 rows are strictly monotonic (no page duplicated, dropped or reordered)" \
                                     || bad "rows are not monotonic across pages (sorted-check=$mono, first dup='$dup')"
else
  bad "the REST helper could not be extracted from refresh-candidates.sh — the refusals are untested"
fi

# (a) GraphQL EXHAUSTED, REST healthy -> the backlog is built anyway, and NOT ONE GraphQL call is
#     made. The stub records every gh invocation, so "the transport changed" is asserted structurally
#     rather than by reading a log line the script could print while still calling GraphQL.
mk_case rest-carries-a-starved-graphql
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
  "auth token") exit 0 ;;
  *" rate_limit"*) printf '%s\n' '{"resources":{"core":{"remaining":4321},"graphql":{"remaining":0}}}'; exit 0 ;;
  *"/pulls?"*) printf '[]\n'; exit 0 ;;
  *"labels=P0-blocker"*) printf '[{"number":42,"title":"a pool candidate","assignees":[]}]\n'; exit 0 ;;
  *"/issues?"*) printf '[]\n'; exit 0 ;;
esac
# Every GraphQL VERB FORM (what the pre-fix script used) answers the cells' own refusal.
echo 'GraphQL: API rate limit already exceeded for user ID 81560491.' >&2
exit 1
SH
chmod +x "$D/bin/gh"
# ⛔ ONE SEEDED DISPATCHED ROW, SO THE REAPER'S WINDOWS ARE ACTUALLY ASKED (agent-infra#1984).
# The pass now SKIPS a window whose reader is empty (`.open_iss` is read only by the dispatched reap,
# `.pr_brs` by the reap and the checked classification), so a fixture with no `dispatched.txt` — which
# is what `mk_case` gives — issues ZERO listing requests. That is the bound working, not the transport
# under test; this case grades the TRANSPORT, so it must have a row to reap. The row cannot be
# un-blacklisted here: the stub answers no open window and no PR branches, and its fallthrough refuses
# every GraphQL verb, so the targeted re-check cannot answer either and the row is KEPT (fail-closed).
printf '77\n' > "$D/o/dispatched.txt"
rf "$D" refresh GH_LOG="$D/gh-calls"
[ "$RC" -eq 0 ] && ok "starved-graphql: the pass SUCCEEDS on REST (rc=0) — a starved bucket is not a broken box" \
               || bad "starved-graphql: rc=$RC (want 0) — REST answered and the pass still refused — output: $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "starved-graphql: the candidate list IS built from the REST listing (#42 queued)" ;;
  *) bad "starved-graphql: no candidate was queued — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
case "$OUT" in
  *"transport=REST"*) ok "starved-graphql: the log NAMES the transport it used" ;;
  *) bad "starved-graphql: the log does not say which transport ran — output: $OUT" ;;
esac
case "$OUT" in
  *"GraphQL remaining=0"*) ok "starved-graphql: the log reports the EXHAUSTED GraphQL bucket next to the working one" ;;
  *) bad "starved-graphql: the bucket state is not reported (a reader cannot tell starved from broken) — output: $OUT" ;;
esac
gql_calls="$(grep -cE '^(issue list|pr list)' "$D/gh-calls" 2>/dev/null | tr -d ' ')"
[ "${gql_calls:-1}" = "0" ] && ok "starved-graphql: ZERO GraphQL listings were attempted (the transport really changed)" \
                          || bad "starved-graphql: $gql_calls GraphQL listing call(s) were still made — $(tr '\n' ' ' < "$D/gh-calls" 2>/dev/null)"
grep -qE '^api repos/.*/issues\?.*labels=P0-blocker' "$D/gh-calls" 2>/dev/null \
  && ok "starved-graphql: the tier query is a REST call carrying its --label filter" \
  || bad "starved-graphql: the tier query is not a filtered REST call — $(tr '\n' ' ' < "$D/gh-calls" 2>/dev/null)"
# ⛔ THE `--state` IS PART OF THE QUESTION AND WAS PINNED BY NOTHING (review, MEASURED): deleting
# `--state all` from the `.pr_brs` call left the whole suite GREEN, and `GET /repos/{o}/{r}/pulls`
# DEFAULTS to `state=open` — so a PR closed WITHOUT merging loses its head branch from `.pr_brs`,
# `has_pr` reads false for an issue that always had a PR, and the reaper UN-blacklists it: the
# duplicate-dispatch class (#1705) this listing exists to prevent, at rc 0. The issue listings' own
# `state=open` is pinned for the mirror reason — a wider window is a different pool, not a bigger one.
grep -qE '^api repos/[^ ]*/pulls\?([^ ]*[?&])?state=all(&|$)' "$D/gh-calls" 2>/dev/null \
  && ok "starved-graphql: .pr_brs asks for state=all — a CLOSED PR still carries the branch has_pr needs" \
  || bad "the pulls listing does not ask state=all — .pr_brs would silently lose closed-PR branches (got: $(grep -oE 'pulls\?[^ ]*' "$D/gh-calls" 2>/dev/null | head -1))"
# ⛔ EVERY issue listing, not the FIRST one (review, MEASURED). A pattern on `issues?state=open` alone
# is satisfied by the three tier calls, so widening the reaper's `.open_iss` window to `state=all`
# printed ✅ and shipped green (measured: `PASS=229 FAIL=0` with the wider call site) — the assertion
# then pins a question it does not ask. Both halves matter and neither is a superset: the unlabelled
# `.open_iss` window and the labelled tiers all narrow the pool, so a wider one puts closed issues in
# front of dispatch and the reaper (#1705, #8465). Order-independent, so a harmless reorder of the
# query string does not red it.
# ⛔ AND THE UNIVERSAL NEEDS A WITNESS (review, MEASURED): "every issue listing asks state=open" is
# satisfied by the three TIERS ALONE whenever the unlabelled window is ABSENT — delete the
# `.open_iss` block and the case still printed ✅ while the pass reaped nothing (`[reap] SKIPPED:
# .open_iss not readable`) on every cycle, with this assertion's own text claiming that window was
# pinned.
# ⛔ THE WITNESS MUST BE THE REAPER'S OWN OUTCOME, NOT THE REQUEST (review, MEASURED). Asserting
# that a listing was ASKED FOR pins the call, not the read: redirect its output to `/dev/null` (or
# to `.open_iss.tmp`) and the request is still in `gh-calls` while `.open_iss` never exists — the
# suite stayed green and the pass printed the very `[reap] SKIPPED: .open_iss not readable` line
# this case exists to prevent. `.open_iss` is DELETED by a completed pass, so it cannot be asserted
# afterwards; the pass's OWN log is the durable evidence that the reaper read the listing.
# ⛔ AND ANY SKIP LINE DISARMS IT, NOT JUST A SKIP NAMING `.open_iss` (review, MEASURED). The reaper
# refuses on EITHER listing, and its skip line names the missing file(s) — so a pattern keyed on
# `\.open_iss` scores 0 when the OTHER listing is the unreadable one: redirecting only the pulls
# listing (`--jq '.[]|.head.ref' > /dev/null`) left the suite PASS=229 FAIL=0 while the pass printed
# `[reap] SKIPPED: .pr_brs not readable` — reaping nothing, which is the same symptom through the
# sibling door. The success path has no missing listing, so it prints no skip line at all: ANY skip
# is an un-reaped pass, which makes the prefix the witness and drops the coupling to a filename.
reaper_win="$(grep -E '^api repos/[^ ]*/issues\?' "$D/gh-calls" 2>/dev/null | grep -v 'labels=' | head -1)"
issues_not_open="$(grep -E '^api repos/[^ ]*/issues\?' "$D/gh-calls" 2>/dev/null | grep -v 'state=open' | head -2 | tr '\n' ' ')"
reaper_skipped="$(printf '%s' "$OUT" | grep -cE '\[reap\] SKIPPED:')"
{ [ -n "$reaper_win" ] && [ -z "$issues_not_open" ] && [ "${reaper_skipped:-1}" -eq 0 ]; } \
  && ok "starved-graphql: the reaper RAN over an unlabelled state=open window (no skip line on any listing), and EVERY issue listing asks state=open (the three tiers included)" \
  || bad "the reaper skipped a missing/unreadable listing, or an issue listing does not ask state=open — closed issues would be listed for dispatch (#1705/#8465): reaper_window='$reaper_win' reaper_skipped=$reaper_skipped offenders=$issues_not_open"

# (b) REST ALSO FAILING (HTTP 403, rate limited) -> TRANSIENT, and NOTHING written: no `.open_iss`, no
#     `.pr_brs`, and the seeded backlog untouched. A truncated or empty listing here is the #1705 bug
#     (an empty `.open_iss`/`.pr_brs` un-blacklists issues that DO have a PR) and the #8465 inversion.
mk_case rest-fails-too
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth token") exit 0 ;;
  *" rate_limit"*) printf '%s\n' '{"resources":{"core":{"remaining":0},"graphql":{"remaining":0}}}'; exit 0 ;;
  *"api "*) echo 'gh: API rate limit exceeded for user ID 81560491. (HTTP 403)' >&2; exit 1 ;;
esac
exit 1
SH
chmod +x "$D/bin/gh"
# A sentinel makes "nothing written" DISCRIMINATING: an empty file cannot distinguish "the pass
# refused" from "the backlog was clobbered".
echo 99 > "$D/o/candidates.txt"
# ⛔ ONE SEEDED DISPATCHED ROW, SO THE TWO WINDOWS ARE ACTUALLY ASKED (#1984, fresh review P2). The
# pass now SKIPS a window whose reader is empty, and this fixture seeded only `candidates.txt` — so
# both windows took the skip arm (each of which `rm -f`s its file) and the rows below were green for
# ANY implementation of the failure path, including the regressions they exist to catch (`: >`
# `"$O/.open_iss"` in place of the `rm -f`). That is the same false-PASS shape the three sibling
# fixtures were seeded for; this is the fourth. `checked.txt` stays EMPTY and that is deliberate: the
# checked half must not be what keeps the PR window alive.
printf '77\n' > "$D/o/dispatched.txt"
# ⛔ PACING IS OFF FOR THIS CASE, DELIBERATELY (agent-infra#1736 follow-up, 2026-10-18, reconciled with
# #1729). The fixture serves `core.remaining=0` to model a starved bucket, and the shipped script now
# has a BUDGET gate for exactly that state: a pass that cannot buy one candidate refuses after the
# `dispatched.txt` reaper (spending ONE rows-sized page per window since #1984, instead of the ~40 the
# pool listing would cost). That refusal is a DIFFERENT subject — it is covered by
# `refresh-quota.test.sh` (`unaffordable:` case) — while this case's subject is what the LISTINGS do
# when the bucket refuses them MID-READ: the named 403, no `.open_iss`/`.pr_brs`, and an untouched
# backlog. Leaving pacing on here would let the budget gate answer for the listing gate, and the
# assertions below would pass without exercising it.
rf "$D" refresh COLLISION_PREFLIGHT_CORE_PACING=0
[ "$RC" -eq 1 ] && ok "rest-403: the pass exits TRANSIENT (rc=1) — a starved REST bucket is an outage, not 'no work'" \
               || bad "rest-403: rc=$RC (want 1) — output: $OUT"
[ ! -e "$D/o/.open_iss" ] && ok "rest-403: a FAILED issue listing leaves NO .open_iss (absence, not an empty answer)" \
                          || bad "rest-403: a failed issue listing was written as an empty/partial .open_iss"
[ ! -e "$D/o/.pr_brs" ] && ok "rest-403: a FAILED PR listing leaves NO .pr_brs" \
                         || bad "rest-403: a failed PR listing was written as an empty/partial .pr_brs"
# ⛔ AND THE ABSENCE IS THE READ'S, NOT THE SKIP ARM'S (#1984, fresh review P2). The two `[ ! -e ]`
# rows above CANNOT tell the two apart on their own: the end-of-reap cleanup removes both files on
# every completed pass, so an EMPTY `.open_iss` written by a regressed failure arm is gone by the time
# they run (measured: mutating the failure arm's `rm -f` to `: >` leaves both of them GREEN). The
# discriminating observable is the one the failure arm alone produces — the reap's skip naming BOTH
# listings as NOT READABLE. A listing written as an EMPTY one leaves that file PRESENT, so the skip
# line names only the other one; hence this row greps BOTH names. Reverting that mutation reddens it
# and nothing else in the case does.
case "$OUT" in
  *"[reap] SKIPPED:"*".open_iss"*".pr_brs"*"not readable"*) ok "rest-403: the reap names BOTH listings as unreadable — each absence above is the failed READ's, not the skip arm's and not an empty answer written in its place" ;;
  *) bad "rest-403: the reap does not name both listings as unreadable (got: $(printf '%s' "$OUT" | grep -F '[reap] SKIPPED:' | head -1)) — a failed listing may have been written as an EMPTY one (#1705), or the skip arm answered for the read" ;;
esac
case "$OUT" in
  *"window is NOT requested"*) bad "rest-403: a window was reported as deliberately NOT requested — this fixture seeds a dispatched row, so the read was owed and failed" ;;
  *) ok "rest-403: no deliberate-skip line (the windows were asked and refused)" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "rest-403: candidates were queued from a listing that failed" ;;
  *99*) ok "rest-403: the backlog was NOT touched (seed 99 intact)" ;;
  *) bad "rest-403: the backlog was clobbered — candidates='$(cat "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
case "$OUT" in
  # ⛔ THE LABEL AND THE STATUS MUST BE ADJACENT IN ONE WORDING, because a two-needle glob let this
  # assertion pass on the ECHOED provider text: `*"HTTP 403"*"REST bucket"*` matched across lines off
  # the `… (HTTP 403)` inside the quoted stderr, so forcing the status parse to yield nothing
  # (`HTTP ?`) left it green — a false PASS on exactly the regression it is named for (measured). The
  # old glob was also order-sensitive in the wrong direction: it demanded `HTTP 403` BEFORE
  # `REST bucket`, while the shipped line puts the label first, which is why it only ever passed through
  # this fixture's several refusal lines — the two reaper listings, then the three tier queries — so the
  # glob matched across a line break. One refusal line alone failed it, and a reordered line passed it.
  *"REST bucket refused it as RATE-LIMITED (HTTP 403"*) ok "rest-403: the refusal NAMES the HTTP 403 on the REST bucket (starved vs broken)" ;;
  *) bad "rest-403: the 403 is not named in the log — output: $OUT" ;;
esac
case "$OUT" in
  *"queue=UNREADABLE"*) ok "rest-403: the queue state is UNREADABLE, not EMPTY" ;;
  *) bad "rest-403: a blind pass was not reported as UNREADABLE — output: $OUT" ;;
esac

# mk_gh_tiers <case-dir> <P0 csv> <P1 csv> <P2 csv> — the three REST TIER answers, each a comma list
# of issue numbers ("" = none). The reaper's two listings stay readable-and-empty and the auth /
# rate-limit answers healthy, so nothing but the POOL varies between cases.
mk_gh_tiers() {
  local d="$1" p0="$2" p1="$3" p2="$4" label csv n sep rows
  for label in P0-blocker P1-severe P2-moderate; do
    case "$label" in P0-blocker) csv="$p0" ;; P1-severe) csv="$p1" ;; *) csv="$p2" ;; esac
    rows="["; sep=""
    if [ -n "$csv" ]; then
      for n in $(printf '%s' "$csv" | tr ',' ' '); do
        rows="$rows$sep{\"number\":$n,\"title\":\"a pool candidate\",\"labels\":[{\"name\":\"$label\"}],\"assignees\":[]}"; sep=","
      done
    fi
    printf '%s\n' "$rows]" > "$d/rows.$label"
  done
  cat > "$d/bin/gh.body" <<SH
#!/bin/bash
case "\$1 \$2" in
  "auth token") exit 0 ;;
  *" rate_limit"*) printf '%s\\n' '{"resources":{"core":{"remaining":4321},"graphql":{"remaining":0}}}' ;;
  *"/pulls?"*) printf '[]\\n' ;;
  *"labels=P0-blocker"*) cat "$d/rows.P0-blocker" ;;
  *"labels=P1-severe"*) cat "$d/rows.P1-severe" ;;
  *"labels=P2-moderate"*) cat "$d/rows.P2-moderate" ;;
  *) printf '[]\\n' ;;
esac
SH
  chmod +x "$d/bin/gh.body"
  mk_gh_wrapper "$d"
}
# mk_tool_held <path> — a pre-flight that answers COLLISION for the numbers in $HELD and CLEAN for
# every other candidate, appending every issue it was ASKED about to $RUNLOG. Two things are measured
# from that log rather than inferred: whether a pass walked PAST the held head, and whether the next
# pass re-bought the same verdicts.
mk_tool_held() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<'PY'
#!/usr/bin/env python3
import os, sys
n = sys.argv[1]
if os.environ.get("RUNLOG"):
    with open(os.environ["RUNLOG"], "a") as fh:
        fh.write(n + "\n")
if n in os.environ.get("HELD", "").split():
    print("VERDICT: COLLISION (exit 1) — a peer owns it")
    raise SystemExit(1)
print("VERDICT: CLEAN")
PY
  chmod +x "$1"
}

# ── 1k) A BLOCKED HEAD MUST NOT CONSUME THE PASS (agent-infra#1729) ─────────────────────────────
# THE MEASURED DEFECT. The live controller, four consecutive passes on 2026-10-18:
#     queue=READ(200) … =#8486 =#8488 =#8999 =#7773 =#8083 =#8084 collision … checked 6; backlog now 0
# `$LIMIT` slots were spent on candidates the loop could not MOVE (each collision left UNCHECKED, by
# design, so the next pass re-judged it), and the ~194 candidates behind them were never examined:
# `candidates.txt` stayed at 0 lines while the box idled. The intake was not blind — READ(200) is
# honest — it was starved by a cursor that could never advance, because `.pool` is rebuilt
# `tier, then number` on every pass and nothing rotated it.
# This case reproduces it exactly: the six POOL-HEAD candidates are held, three free ones sit behind
# them — P1 first, then two P2 — so the same case also asserts that skip-ahead advances WITHIN the
# pool and never reorders the tiers, and that the candidate at the TAIL (7001) is not starved.
# Verified non-vacuous: dropped into the pre-fix script this case's first assertion FAILS — the
# pre-fix pass runs the same six (checked 6) and leaves `candidates.txt` empty (measured).
echo; echo "── a blocked head does not consume the pass: the walk continues behind it (agent-infra#1729) ──"
mk_case blocked-head
mk_tool_held "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_tiers "$D" "8486,8488,8999" "7773,8083,8084,8120" "7000,7001"
HELD6="8486 8488 8999 7773 8083 8084"
rf "$D" refresh HELD="$HELD6" RUNLOG="$D/runs1"
[ "$RC" -eq 0 ] && ok "blocked head: the pass still succeeds (rc=0) — collisions are a normal verdict" \
               || bad "blocked head: rc=$RC (want 0) — output: $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  "8120 7000 7001 ") ok "blocked head: the pass judged PAST all six held candidates and queued the three behind them, IN TIER ORDER (P1 8120 before both P2s)" ;;
  *) bad "blocked head: the head still consumed the pass — candidates='$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
# SIX runs of the pre-fix pass, NINE here: the extra allowance is spent on candidates that can MOVE.
[ "$(wc -l < "$D/runs1" | tr -d ' ')" = 9 ] \
  && ok "blocked head: 9 pre-flight runs (6 held + 3 reached) — the allowance buys progress, not a longer stall" \
  || bad "blocked head: $(wc -l < "$D/runs1" | tr -d ' ') pre-flight runs (want 9 — 6 held + 3 behind them)"
# CONTRACT: a COLLISION is DEFERRED, never dropped — it stays out of `checked.txt` and out of the
# backlog, so a later pass re-judges it.
case "$(tr '\n' ' ' < "$D/o/checked.txt" 2>/dev/null)" in
  *8486*) bad "blocked head: #8486 was written to checked.txt — a collision is permanent now" ;;
  *) ok "blocked head: the held candidates are NOT in checked.txt (deferred, not dropped)" ;;
esac
case "$OUT" in
  *"=#8486 collision"*) ok "blocked head: each held candidate is still REPORTED as a collision" ;;
  *) bad "blocked head: the collision verdicts are no longer reported — output: $OUT" ;;
esac
# The record set is exactly the six held candidates: nothing about a CLEAN verdict is recorded.
[ "$(wc -l < "$D/o/state/collided" 2>/dev/null | tr -d ' ')" = 6 ] \
  && ok "blocked head: the collision ledger records the six held candidates" \
  || bad "blocked head: the ledger holds $(wc -l < "$D/o/state/collided" 2>/dev/null | tr -d ' ') record(s), want 6"
# ── the NEXT pass must not re-buy the same verdicts ──────────────────────────────────────────────
# Walking past a blocked head fixes one pass; without a record the next pass starts at the same head
# and spends six network runs re-deriving it (on a rate-limit bucket four boxes share). The
# collision ledger removes those runs — while EXPIRING, so the collision is still re-judged later.
rf "$D" refresh HELD="$HELD6" RUNLOG="$D/runs2"
[ "$RC" -eq 0 ] && ok "blocked head: the second pass succeeds (rc=0)" || bad "blocked head: second pass rc=$RC — output: $OUT"
if [ -s "$D/runs2" ]; then
  case "$(tr '\n' ' ' < "$D/runs2")" in
    *8486*) bad "blocked head: the second pass re-RAN the held head ($(tr '\n' ' ' < "$D/runs2"))" ;;
    *) ok "blocked head: the second pass spends ZERO runs on the held head (ledger: $(tr '\n' ' ' < "$D/runs2"))" ;;
  esac
else ok "blocked head: the second pass spends ZERO pre-flight runs on what it already knows is held"; fi
case "$OUT" in
  *"skipped 6 candidate(s)"*) ok "blocked head: the skips are reported in aggregate (not silently dropped)" ;;
  *) bad "blocked head: the skips are not reported — output: $OUT" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  "8120 7000 7001 ") ok "blocked head: the queued backlog survives the second pass intact" ;;
  *) bad "blocked head: the backlog was rewritten — candidates='$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)'" ;;
esac
# CONTRACT: the record EXPIRES, so the collision is retried — it is deferred, never dropped (#1716).
# The expiry column is aged here rather than waiting `POOL_COLLISION_TTL` seconds: an epoch in the
# past is exactly what the TTL elapsing produces, and it keeps this suite fast and deterministic.
awk 'NF == 2 { print 1, $2 }' "$D/o/state/collided" > "$D/o/state/collided.aged" \
  && mv "$D/o/state/collided.aged" "$D/o/state/collided"
rf "$D" refresh HELD="$HELD6" RUNLOG="$D/runs3"
case "$(tr '\n' ' ' < "$D/runs3" 2>/dev/null)" in
  *8486*) ok "blocked head: once the record expires the held candidates ARE retried (a collision is never a verdict)" ;;
  *) bad "blocked head: an expired record still suppressed #8486 — it was dropped, not deferred" ;;
esac
# CONTRACT: a record this script could never have written (an expiry further out than 2×TTL) is
# CORRUPTION, and the conservative direction is to judge the candidate again — a stale flag must not
# suppress work for ever, and the operator must not have to hand-edit the file to unwedge the fleet.
printf '9999999999 8486\n9999999999 8488\n' > "$D/o/state/collided"
rf "$D" refresh HELD="$HELD6" RUNLOG="$D/runs4"
case "$(tr '\n' ' ' < "$D/runs4" 2>/dev/null)" in
  *8486*) ok "blocked head: an absurd expiry is treated as corrupt, so #8486 is judged again (never suppressed for ever)" ;;
  *) bad "blocked head: a corrupt far-future record suppressed #8486 — the ledger can wedge the fleet" ;;
esac

# ── 1l) THE STOP OUTRANKS THE WALK-PAST (agent-infra#1729 review, finding #6) ────────────────────
# The skip `case` used to sit ABOVE the two `break` tests, so once the window was full every
# remaining COLLIDED candidate still reached the skip arm and printed a `>#N SKIPPED` line until the
# next non-collided candidate happened to break the loop. With a large ledger that is an unbounded
# block of log noise on every pass, emitted after the pass had already decided to stop. The stop
# conditions are now above the skip arm; this case pins the ORDER, not the outcome: both runs below
# end with the same backlog, and only the ORDER decides whether the skip lines exist.
# ⛔ NON-VACUITY IS THE CONTROL BELOW: the SAME fixture with a wider window must produce the skip
# lines. Without it, a fixture whose ledger never matches would pass the first assertion for the
# wrong reason (the trap the reviewer named on this suite: “a green suite that no longer exercises
# the code”).
_led_seed() {  # <case-dir> — three held TAIL candidates, recorded with a REAL expiry (now + 300 s)
  mkdir -p "$1/o/state"
  local exp; exp=$(( $(date +%s) + 300 ))
  printf '%s 5101\n%s 5102\n%s 5103\n' "$exp" "$exp" "$exp" > "$1/o/state/collided"
}
echo; echo "── a full window stops BEFORE the ledger walk-past (agent-infra#1729 review) ──"
mk_case slots-before-skip
mk_tool_held "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_tiers "$D" "5001,5002,5003" "5004,5005,5006" "5101,5102,5103"
_led_seed "$D"
rf "$D" refresh HELD="5101 5102 5103" RUNLOG="$D/runs-a"
[ "$RC" -eq 0 ] && ok "slots-before-skip: the pass succeeds (rc=0)" \
               || bad "slots-before-skip: rc=$RC (want 0) — output: $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  "5001 5002 5003 5004 5005 5006 ") ok "slots-before-skip: the six CLEAN candidates filled the window (in tier order) and the pass STOPPED" ;;
  *) bad "slots-before-skip: candidates='$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)' (want the six CLEAN ones)" ;;
esac
# ⛔ THE ASSERTION IS THE WALK'S OWN MARKER, NOT THE WORD `SKIPPED` (review). The reaper prints
# `[reap] SKIPPED (checked: the live-session list could not be read)` on a box whose session surface
# cannot answer — and on such a box (CI: no `cmux` for the board's live-session store) this fixture
# then counted ONE extra "skip line" that has nothing to do with the walk, reddening both arms below
# while the ORDER they grade was correct. The stop-outranks-walk-past property is about `>#N SKIPPED`
# lines, so that is what is counted.
_slot_skip_lines() { printf '%s\n' "$OUT" | grep -cE '^\[refresh\] >#[0-9]+ SKIPPED'; }
case "$(printf '%s\n' "$OUT" | grep -E '^\[refresh\] >#[0-9]+ SKIPPED')" in
  "") ok "slots-before-skip: NO skip line is printed once the window is full — the stop fires before the ledger arm, so a full pass cannot emit a block of noise about candidates it will never reach" ;;
  *) bad "slots-before-skip: a '>#N SKIPPED' line was printed AFTER the window was full — the stop must outrank the walk-past (that is the unbounded noise #1729 review P1 named): $(_slot_skip_lines) line(s)" ;;
esac
[ "$(wc -l < "$D/runs-a" 2>/dev/null | tr -d ' ')" = 6 ] \
  && ok "slots-before-skip: exactly 6 pre-flight runs — the three recorded-held tail candidates cost nothing" \
  || bad "slots-before-skip: $(wc -l < "$D/runs-a" 2>/dev/null | tr -d ' ') pre-flight run(s) (want 6)"
# THE CONTROL: same fixture, wider window. Now the walk reaches the recorded-held tail, so the skip
# arm MUST fire — proving the assertion above measures the ORDER and not a fixture that never skips.
mk_case slots-skip-control
mk_tool_held "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_tiers "$D" "5001,5002,5003" "5004,5005,5006" "5101,5102,5103"
_led_seed "$D"
RF_LIMIT=9 rf "$D" refresh HELD="5101 5102 5103" RUNLOG="$D/runs-b"
n_skip_lines="$(_slot_skip_lines)"
[ "${n_skip_lines:-0}" -eq 3 ] && ok "slots-skip-control: with a wider window the ledger walk-past IS reached (3 skip lines) — the assertion above is non-vacuous" \
                            || bad "slots-skip-control: $n_skip_lines skip line(s) with a wide window (want 3) — the previous case proves nothing about the ORDER"
case "$OUT" in
  *"skipped 3 candidate(s)"*) ok "slots-skip-control: the walk-past is still reported in aggregate" ;;
  *) bad "slots-skip-control: the aggregate skip line is missing — output: $OUT" ;;
esac

# ── 1z) THE SCOUT MUST BE THE CURRENT GATE (agent-infra#2174) ────────────────────────────────
# THE DEFECT. The scout worktree is created ONCE and never fetched or fast-forwarded afterwards, so
# every pass pre-flights with whatever copy the `chore/dispatch-scout` branch froze at. MEASURED
# 2026-10-19 on the laptop: 191 commits behind `origin/main` (branch tip `430ff7cce`, 2026-10-16);
# RE-MEASURED 2026-10-20 on the cell: 258 commits behind, same frozen tip. That tool's lane-liveness
# reader calls a cmux verb that build no longer has, EVERY candidate came back `INCOMPLETE`, and the
# pass ABORTED `judged 12 / usable 0` behind a log line that read
# `FAILED rc=1 (transient — retried next cycle)`. A fix to the gate could never reach the harness
# that runs it.
#
# ⛔ WHY THIS IS THE FIRST TEST OF THE PROVISIONING BLOCK. Every other case here pre-creates the
# scout as a PLAIN DIRECTORY (`mk_case`) precisely so `git worktree add` is skipped and no real git
# is touched — which is exactly why a worktree that is created once and then ages was never covered.
# These cases drive the shipped block against a REAL repo, a REAL bare origin and a REAL worktree.

# mk_scout_fixture <case-dir> — origin/main carries the CURRENT gate (v2, CLEAN); the stale
# `chore/dispatch-scout` branch still points at the PREVIOUS commit (v1, verdict-less). That is the
# measured shape: the branch keeps the old tool forever, and only a refresh can move it.
# No `pyproject.toml` is written on purpose, so the shipped script takes its documented non-uv path
# (`resolve_python`) and the tool that runs is the one in the SCOUT — which is what is under test.
mk_scout_fixture() {   # <dir> [answering]
  # DEFAULT: v1 is a gate that answers NOTHING (the stale reader's shape) — the case that needs a
  # uniquely-identifiable stale tool uses it. `answering` makes v1 say `VERDICT: CLEAN`, which is the
  # shape that makes an rc pin DISCRIMINATE: with a stale gate that answers, the PRE-FIX script queues
  # a candidate and exits 0, so `rc=1` can only be produced by the refusal this change adds (review
  # cycle 2, P2: an rc assertion that both the old and the new code satisfy pins nothing).
  local d="$1" mode="${2:-silent}"
  git -C "$d/repo" config user.email scout@example.com
  git -C "$d/repo" config user.name  scout
  mkdir -p "$d/repo/tools"
  cat > "$d/repo/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
import os, sys
with open(os.environ.get("TOOL_LOG", os.devnull), "a") as fh:
    fh.write("v1 %s\n" % " ".join(sys.argv[1:]))
sys.exit(0)          # no `VERDICT` line: a gate that answers nothing, like the stale reader
PY
  if [ "$mode" = answering ]; then
    # baked in, so the fixture needs no per-run env plumbing through the script under test
    cat > "$d/repo/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
import os, sys
with open(os.environ.get("TOOL_LOG", os.devnull), "a") as fh:
    fh.write("v1 %s\n" % " ".join(sys.argv[1:]))
print("VERDICT: CLEAN")
PY
  fi
  git -C "$d/repo" add -A
  git -C "$d/repo" commit -qm "gate v1 (what chore/dispatch-scout froze at)"
  git -C "$d/repo" push -q origin HEAD:main
  git -C "$d/repo" branch chore/dispatch-scout
  cat > "$d/repo/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
import os, sys
with open(os.environ.get("TOOL_LOG", os.devnull), "a") as fh:
    fh.write("v2 %s\n" % " ".join(sys.argv[1:]))
print("VERDICT: CLEAN")
PY
  git -C "$d/repo" add -A
  git -C "$d/repo" commit -qm "gate v2 (the fix the harness could not see)"
  git -C "$d/repo" push -q origin HEAD:main
}

mk_case scout-stale
mk_gh_rest "$D" 4242
# mk_case's plain dir stands in for "a scout already exists"; this case needs the REAL worktree
# creation path, so remove it and let the shipped script provision from the stale branch.
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D"
rf "$D" refresh TOOL_LOG="$D/tool.log"
main9="$(git -C "$D/repo" rev-parse --short=9 origin/main)"
[ "$RC" -eq 0 ] && ok "scout-stale: the pass QUEUES with the refreshed gate (rc=0; it was rc=1 'judged nothing')" \
                || bad "scout-stale: rc=$RC (want 0) — the pass still judged nothing: $OUT"
grep -qx 4242 "$D/o/candidates.txt" 2>/dev/null \
  && ok "scout-stale: #4242 reached the backlog — the current gate's CLEAN was usable" \
  || bad "scout-stale: #4242 not queued (candidates='$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)')"
grep -q '^v2 ' "$D/tool.log" 2>/dev/null \
  && ok "scout-stale: the CURRENT tool (v2, from origin/main) judged the pass" \
  || bad "scout-stale: the current tool never ran (tool.log='$(cat "$D/tool.log" 2>/dev/null)')"
grep -q '^v1 ' "$D/tool.log" 2>/dev/null \
  && bad "scout-stale: the STALE tool (v1) still judged — the pass pre-flighted with an aged gate" \
  || ok "scout-stale: the stale tool (v1) never judged"
case "$OUT" in
  *"scout STALE at"*) ok "scout-stale: the staleness is ANNOUNCED in the pass's own log, not inferred" ;;
  *) bad "scout-stale: no 'scout STALE at' line — output: $OUT" ;;
esac
case "$OUT" in
  *"refreshing to origin/main $main9"*) ok "scout-stale: the refresh names the sha it moved TO ($main9)" ;;
  *) bad "scout-stale: the refresh does not name origin/main $main9 — output: $OUT" ;;
esac
case "$OUT" in
  *"[refresh] gate: "*) ok "scout-stale: the pass states WHICH gate judged it (one identity line per pass)" ;;
  *) bad "scout-stale: no gate-identity line — output: $OUT" ;;
esac
[ "$(git -C "$D/repo" rev-parse chore/dispatch-scout 2>/dev/null)" = "$(git -C "$D/repo" rev-parse origin/main 2>/dev/null)" ] \
  && ok "scout-stale: the branch itself moved to origin/main — a re-established checkout (worktree hygiene) is current too" \
  || bad "scout-stale: chore/dispatch-scout was left behind origin/main — the hygiene sweep would re-create a stale scout"
# A SECOND pass over a scout that is already current must not re-announce staleness (idempotent), and
# must not disturb the backlog it already filled.
rf "$D" refresh TOOL_LOG="$D/tool2.log"
case "$OUT" in
  *"scout STALE"*) bad "scout-stale (2nd pass): an up-to-date scout was refreshed again — output: $OUT" ;;
  *) ok "scout-stale (2nd pass): a current scout is left alone (no spurious STALE/refresh)" ;;
esac
[ "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null | tr -d ' ')" = "4242" ] \
  && ok "scout-stale (2nd pass): the backlog is intact (4242, no duplicate)" \
  || bad "scout-stale (2nd pass): backlog changed — '$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)'"

# ── 1z-ii) A scout that CANNOT be refreshed must REFUSE, not judge with an aged gate (#2174 req 3)
# The failure that cost a full day of dispatch was not the stale tool — it was that a stale tool's
# per-candidate `INCOMPLETE` is indistinguishable from a network failure in the log. So an
# unrefreshable scout stops the pass with a NAMED reason, before any verdict is produced.
mk_case scout-unfetchable
mk_gh_rest "$D"              # empty pool: nothing about candidates is in play here
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D" answering
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
# The origin the fetch must reach is gone — an offline/renamed-remote box, which is the transient a
# refusal has to name rather than absorb.
git -C "$D/repo" remote set-url origin "$D/does-not-exist.git"
echo 99 > "$D/o/candidates.txt"
rf "$D" refresh TOOL_LOG="$D/tool.log"
[ "$RC" -eq 1 ] && ok "scout-unfetchable: rc=1 TRANSIENT (the next cycle retries), not a silent 0" \
                || bad "scout-unfetchable: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"scout STALE at"*) ok "scout-unfetchable: the refusal NAMES the sha the scout is stuck at" ;;
  *) bad "scout-unfetchable: no 'scout STALE at' reason — output: $OUT" ;;
esac
case "$OUT" in
  *"cannot prove its gate is the current one — REFUSING TO JUDGE"*) ok "scout-unfetchable: the pass REFUSES to judge rather than emitting INCOMPLETE per candidate" ;;
  *) bad "scout-unfetchable: the refusal is not stated as such — output: $OUT" ;;
esac
case "$OUT" in
  *"TRANSIENT: scout STALE at"*) ok "scout-unfetchable: the refusal carries the TRANSIENT token the loop reads, not bare prose" ;;
  *) bad "scout-unfetchable: no 'TRANSIENT:' marker in the refusal — output: $OUT" ;;
esac
[ -f "$D/tool.log" ] \
  && bad "scout-unfetchable: the pre-flight RAN with an unrefreshed gate (verdicts: $(cat "$D/tool.log" 2>/dev/null))" \
  || ok "scout-unfetchable: the pre-flight never ran — no verdict was produced from an aged gate"
grep -qx 99 "$D/o/candidates.txt" 2>/dev/null \
  && ok "scout-unfetchable: the backlog is untouched (nothing queued, nothing marked checked)" \
  || bad "scout-unfetchable: the backlog was clobbered — '$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)'"

# ── 1z-iii) THE REFUSAL MUST BE FAIL-CLOSED ON THE ARMS THAT CAN HIDE A GATE (review cycle 1) ──
# Four shapes that all used to reach the pre-flight with a tool nobody versioned. Each is a way for
# the SAME silent stop to come back, so each gets its own pin.

# (a) a scout whose worktree record was PRUNED: `.git` is still on disk and the tool file is still
# there, so `resolve_preflight` prefers it while git cannot version it at all. rc=3 (PERMANENT — only
# an operator's `worktree prune` repairs it), and NOTHING may judge.
mk_case scout-broken
mk_gh_rest "$D" 4343
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D" answering
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
rm -rf "$D/repo/.git/worktrees/dispatch-scout"        # the pruned-record shape
rf "$D" refresh TOOL_LOG="$D/tool.log"
[ "$RC" -eq 3 ] && ok "scout-broken: rc=3 PERMANENT (a pruned worktree record cannot heal itself)" \
                || bad "scout-broken: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE: scout BROKEN at"*) ok "scout-broken: the refusal carries the NOT PROVISIONABLE token, so the MERGE-ONLY marker quotes it" ;;
  *) bad "scout-broken: no 'NOT PROVISIONABLE' marker — the loop's marker would have an EMPTY evidence block — output: $OUT" ;;
esac
case "$OUT" in
  *"scout BROKEN at"*) ok "scout-broken: the refusal names the broken .git link and the fix" ;;
  *) bad "scout-broken: no 'scout BROKEN at' reason — output: $OUT" ;;
esac
[ -f "$D/tool.log" ] \
  && bad "scout-broken: the pre-flight RAN with an unversionable gate ('$(cat "$D/tool.log" 2>/dev/null)')" \
  || ok "scout-broken: the pre-flight never ran — the stale tool on disk did NOT judge"
# ⛔ THE PRINTED REMEDY MUST WORK (review cycle 2, P1). `git worktree prune` alone is a MEASURED no-op
# here (it exits 0, leaves the directory, and the worktree still cannot be read) and provisioning only
# re-fires when `$SC` is absent — so a message that named only prune would send the operator round a
# loop whose only outcome is a permanent MERGE-ONLY cell. Execute the message's own instructions.
rm -rf "$D/repo/.worktrees/dispatch-scout"
git -C "$D/repo" worktree prune >/dev/null 2>&1
rf "$D" refresh TOOL_LOG="$D/tool2.log"
[ "$RC" -eq 0 ] && ok "scout-broken: the PRINTED remedy actually repairs the cell (re-provisioned, rc=0)" \
                || bad "scout-broken: the printed remedy did NOT repair it (rc=$RC) — output: $OUT"
grep -q '^v2 ' "$D/tool2.log" 2>/dev/null \
  && ok "scout-broken: the re-provisioned gate is origin/main's (v2) — not the tree that was left behind" \
  || bad "scout-broken: after the remedy the gate was not refreshed (tool.log='$(cat "$D/tool2.log" 2>/dev/null)')"

# (b) a scout carrying UNCOMMITTED changes to TRACKED files: moving it would destroy them, and an
# uncommitted-work destruction is the one thing this harness may never do silently.
mk_case scout-dirty
mk_gh_rest "$D" 4444
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D" answering
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
echo '# an operator edit that must survive' >> "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
rf "$D" refresh TOOL_LOG="$D/tool.log"
[ "$RC" -eq 1 ] && ok "scout-dirty: rc=1 TRANSIENT (the operator commits or discards, then re-runs)" \
                || bad "scout-dirty: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  *"UNCOMMITTED changes to tracked files"*) ok "scout-dirty: the refusal names the uncommitted work instead of discarding it" ;;
  *) bad "scout-dirty: no uncommitted-work refusal — output: $OUT" ;;
esac
grep -q 'an operator edit that must survive' "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" 2>/dev/null \
  && ok "scout-dirty: the operator's edit SURVIVED the pass" \
  || bad "scout-dirty: the pass destroyed an uncommitted edit in the scout"
[ -f "$D/tool.log" ] && bad "scout-dirty: the pre-flight ran ('$(cat "$D/tool.log" 2>/dev/null)')" \
                     || ok "scout-dirty: the pre-flight never ran"

# (c) the SHA is current but the BYTES are not: a hand-dropped, UNTRACKED tool in the scout is what
# `resolve_preflight` prefers, and a checkout leaves it in place. The versioned-at-HEAD comparison is
# the only thing that catches it.
mk_case scout-untracked-tool
mk_gh_rest "$D" 4545
rm -rf "$D/repo/.worktrees/dispatch-scout"
# a repo that vendors NO tool, so anything at $SC/tools/… is untracked by construction
printf 'README\n' > "$D/repo/README.md"
git -C "$D/repo" config user.email scout@example.com
git -C "$D/repo" config user.name  scout
git -C "$D/repo" add -A
git -C "$D/repo" commit -qm base
git -C "$D/repo" push -q origin HEAD:main
git -C "$D/repo" branch chore/dispatch-scout
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
import os, sys
with open(os.environ.get("TOOL_LOG", os.devnull), "a") as fh:
    fh.write("untracked %s\n" % " ".join(sys.argv[1:]))
print("VERDICT: CLEAN")
PY
rf "$D" refresh TOOL_LOG="$D/tool.log"
[ "$RC" -eq 3 ] && ok "scout-untracked-tool: rc=3 PERMANENT (an untracked gate is offline-judgeable and no retry clears it)" \
                || bad "scout-untracked-tool: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"is NOT the versioned one"*) ok "scout-untracked-tool: the refusal names the byte mismatch, not just the sha" ;;
  *) bad "scout-untracked-tool: an untracked tool was not detected — output: $OUT" ;;
esac
[ -f "$D/tool.log" ] && bad "scout-untracked-tool: the UNTRACKED tool judged the pass ('$(cat "$D/tool.log" 2>/dev/null)')" \
                          || ok "scout-untracked-tool: the untracked tool never judged"

# (d) the remote answers and has no `main`: the scout can NEVER reach the trunk, so this is permanent
# (a MERGE-ONLY marker), not a retry-forever transient.
mk_case scout-no-main
mk_gh_rest "$D" 4646
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D" answering
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
git -C "$D/origin.git" update-ref -d refs/heads/main      # the remote keeps only other branches
rf "$D" refresh TOOL_LOG="$D/tool.log"
[ "$RC" -eq 3 ] && ok "scout-no-main: rc=3 PERMANENT (the trunk is named differently — an operator decision)" \
                || bad "scout-no-main: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"origin has no 'main' branch"*) ok "scout-no-main: the refusal names the missing trunk" ;;
  *) bad "scout-no-main: no missing-trunk reason — output: $OUT" ;;
esac
[ -f "$D/tool.log" ] && bad "scout-no-main: the pre-flight ran ('$(cat "$D/tool.log" 2>/dev/null)')" \
                     || ok "scout-no-main: the pre-flight never ran"
# (e) the SHA is stale and the FETCH LOOKS FINE: with `remote.origin.fetch` mis-mapped, `git fetch
# origin main` exits 0 and leaves `refs/remotes/origin/main` frozen — so the old code concluded
# "already current" from the frozen ref, logged `scout at origin/main <frozen sha>`, and judged with
# the aged tool. Only naming the fetch's DESTINATION closes it.
mk_case scout-fetch-nomove
mk_gh_rest "$D" 4747
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D" answering
git -C "$D/repo" update-ref refs/remotes/origin/main "$(git -C "$D/repo" rev-parse chore/dispatch-scout)"
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
git -C "$D/repo" config --replace-all remote.origin.fetch '+refs/heads/other/*:refs/remotes/other/*'
rf "$D" refresh TOOL_LOG="$D/tool.log"
[ "$RC" -eq 0 ] && ok "scout-fetch-nomove: the pass proceeds once it has actually moved the ref (rc=0)" \
                || bad "scout-fetch-nomove: rc=$RC — output: $OUT"
grep -q '^v2 ' "$D/tool.log" 2>/dev/null \
  && ok "scout-fetch-nomove: the CURRENT gate (v2) judged, despite the mis-mapped refspec" \
  || bad "scout-fetch-nomove: the pass judged with the frozen gate (tool.log='$(cat "$D/tool.log" 2>/dev/null)')"
grep -q '^v1 ' "$D/tool.log" 2>/dev/null \
  && bad "scout-fetch-nomove: the STALE gate (v1) judged — a fetch that exits 0 without moving the ref was read as currency" \
  || ok "scout-fetch-nomove: the frozen ref was not treated as currency"


# ── 1z-iv) `--check` MUST REFUSE WHAT THE RUN PATH REFUSES (review cycle 3) ─────────────────────
# The check is what `cloud-cell-supervisor.sh` / `cloud-cell-bringup.sh` read before starting a cell,
# so a CHECK OK on a scout whose every refresh will refuse starts a cell that then MERGE-ONLYs. These
# cases also pin the FAILURE MODE that a green suite hid once: the helper functions used to be DEFINED
# below the `--check` dispatch, so calling one answered `command not found` (rc=127), the `&&` arm
# never fired, and a scout with no `origin` still printed CHECK OK.
mk_case check-scout-broken
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D"
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
rm -rf "$D/repo/.git/worktrees/dispatch-scout"
rf "$D" check
[ "$RC" -eq 3 ] && ok "--check: a scout whose .git record was pruned is REFUSED (rc=3)" \
                || bad "--check: rc=$RC (want 3) — $OUT"
case "$OUT" in
  *"command not found"*) bad "--check: a scout helper is undefined at check time (rc=127 swallowed by an && arm) — $OUT" ;;
  *"NOT PROVISIONABLE: the scout's gate cannot be versioned"*) ok "--check: the refusal carries the NOT PROVISIONABLE token" ;;
  *) bad "--check: no NOT PROVISIONABLE reason for the broken scout — $OUT" ;;
esac

mk_case check-scout-no-origin
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D"
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
git -C "$D/repo"/.worktrees/dispatch-scout remote remove origin
rf "$D" check
[ "$RC" -eq 3 ] && ok "--check: a scout worktree with no 'origin' is REFUSED (rc=3)" \
                || bad "--check: rc=$RC (want 3) — $OUT"
case "$OUT" in
  # #1935: with `resolve_repo` in the shipped script, a checkout with NO readable `origin` is refused
  # one layer EARLIER, by the resolver, and its refusal is the one that names the missing remote. The
  # arm's intent is unchanged (no-origin is refused, and the reason NAMES it) — only the layer that
  # answers is. `git remote remove` in a linked worktree edits the SHARED config, so $D/repo loses its
  # origin too and the resolver cannot prove it against $OR either.
  *"no readable 'origin' remote"*|*"no 'origin' remote"*)
    ok "--check: the refusal names the missing remote" ;;
  *) bad "--check: no missing-origin reason — $OUT" ;;
esac

mk_case check-scout-dirty
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D"
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
echo '# local edit' >> "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
rf "$D" check
# rc=1, NOT 3: the run path classifies this TRANSIENT (`SCOUT_REFUSE_RC=$EXIT_TRANSIENT`), and a
# `--check` that disagreed would latch a MERGE-ONLY marker on something an operator fixes in a minute.
[ "$RC" -eq 1 ] && ok "--check: a scout that would LOSE uncommitted tracked work on the move is REFUSED (rc=1, matching the run path)" \
                || bad "--check: rc=$RC (want 1) — $OUT"
case "$OUT" in
  *"behind origin/main AND carries uncommitted changes"*) ok "--check: the refusal says a MOVE is what would destroy the edit (a current scout with a stray edit is not blocked)" ;;
  *) bad "--check: no move-and-dirty reason — $OUT" ;;
esac
case "$OUT" in
  *"TRANSIENT: scout"*) ok "--check: the move-and-dirty refusal carries the consumers' prefix too" ;;
  *) bad "--check: no 'TRANSIENT: scout' prefix on the dirty refusal — $OUT" ;;
esac

# ⛔ AND THE NEGATIVE: a rc=1 that is NOT about the scout must not carry that prefix, or the consumers
# would send the operator to "clear the scout" for a missing repo (review cycle 8, P2).
mk_case check-repo-missing
rf "$D" check REPO="$D/no-such-repo"
[ "$RC" -ne 0 ] && ok "--check: a missing repo is REFUSED (rc=$RC)" \
                || bad "--check: a missing repo CERTIFIED — $OUT"
case "$OUT" in
  *"TRANSIENT: scout"*) bad "--check: a NON-scout failure carries the scout prefix (the consumer would print the wrong remedy) — $OUT" ;;
  *) ok "--check: a non-scout failure carries no scout prefix, so the consumers keep the generic remedy" ;;
esac

# ⛔ A CURRENT scout whose GATE is EDITED must be refused: the run path's `scout_verify_tool` refuses
# it with rc=3 regardless of the move, so a `--check` that blessed it would start a cell that then
# writes a MERGE-ONLY marker (review cycle 5, P1: a tracked-but-edited gate passed CHECK OK).
mk_case check-scout-gate-edited
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D"
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
git -C "$D/repo"/.worktrees/dispatch-scout checkout --quiet -B chore/dispatch-scout origin/main >/dev/null 2>&1
echo '# a hand-edited gate at a CURRENT scout' >> "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
rf "$D" check
[ "$RC" -eq 3 ] && ok "--check: a CURRENT scout with an EDITED gate is REFUSED (rc=3, as the run path does)" \
                || bad "--check: rc=$RC (want 3) — a false CHECK OK for an edited gate: $OUT"
case "$OUT" in
  *"differs from the version at HEAD"*) ok "--check: the refusal names the edited copy, not just a missing path" ;;
  *) bad "--check: no edited-gate reason — $OUT" ;;
esac

# ⛔ AND THE CONTROL: no false block. An UNTRACKED, non-gate file beside a current gate is harmless —
# the run path judges with it and never touches it, so `--check` must still certify.
mk_case check-scout-stray-untracked
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D"
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
git -C "$D/repo"/.worktrees/dispatch-scout checkout --quiet -B chore/dispatch-scout origin/main >/dev/null 2>&1
echo '# an operator note, not the gate' > "$D/repo/.worktrees/dispatch-scout/NOTES.md"
rf "$D" check
[ "$RC" -eq 0 ] && ok "--check: a current scout with an untracked NON-gate file still certifies (rc=0) — no false block" \
                || bad "--check: rc=$RC (want 0) — $OUT"

# ⛔ COMMITS AHEAD IS A LOCAL QUESTION: the probe must fire without a fetch (review cycle 5, P2).
# ⛔ AND A CONNECTED COUNT IS NOT AN ATTRIBUTION (#2956 review P2 — the other half of #2174's arm).
# This arm plants a REAL local commit in a FULL checkout, and until #2956 it pinned a `--check` FAIL
# reading "PROVEN on this checkout's own graph, so the refresh will refuse to move it". The run path
# fetches FIRST, and on a STALE `refs/remotes/origin/main` those commits are the TRUNK's, not the
# scout's — so the FAIL refused what the refresh itself accepts, and `cloud-cell-bringup.sh` `die`s on
# any non-zero `--check`: a healthy cell could not START. Offline, "N local commits" and "N commits a
# stale ref has not fetched" are the SAME reading (ahead>0, behind=0, connected), so this mode cannot
# attribute them and WARNS. What it still refuses is pinned by the arms below (the stale-ref case that
# made this a P2, and the unrelated history a fetch cannot connect).
mk_case check-scout-ahead
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D" answering
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
echo '# committed in the scout' >> "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
git -C "$D/repo"/.worktrees/dispatch-scout commit -qam "scout: local commit"
rf "$D" check
[ "$RC" -eq 0 ] && ok "--check: a commit in a FULL checkout WARNS instead of FAILing (rc=0) — the run path fetches before it decides" \
                || bad "--check: rc=$RC (want 0) — a count it cannot attribute refused a cell start: $OUT"
case "$OUT" in
  *"check: FAIL the scout"*) bad "--check: it FAILs on a count that reads IDENTICALLY for local work and a stale ref — $OUT" ;;
  *) ok "--check: no 'check: FAIL the scout' line — the false block is gone" ;;
esac
case "$OUT" in
  # The count must still be REPORTED (the reading is downgraded, not dropped) and the verdict must be
  # NAMED, so an operator can see which kind the count may be.
  *"carries 1 commit(s)"*"local-or-unfetched"*) ok "--check: the WARN still carries the COUNT and names the verdict" ;;
  *) bad "--check: the WARN drops the count or the verdict — $OUT" ;;
esac
case "$OUT" in
  *"LOCAL commit(s)"*"STALE tracking ref"*) ok "--check: it names BOTH readings, so the operator is not told one is proven" ;;
  *) bad "--check: the WARN names only one reading — $OUT" ;;
esac

# ── (p0-p1) THE STALE TRACKING REF: a CLEAN scout at the trunk's REAL tip, behind a stale ref ──────
# THE MEASURED SHAPE, and the one the previous arm could not tell from local work: the trunk moved on,
# this checkout has not fetched since, and the scout is a CLEAN copy of the NEW tip. `origin/main..HEAD`
# reads 1 — the same number a local commit produces — while the run path's fetch resolves it to `none`.
# ⛔ THE FIXTURE IS ASSERTED BEFORE THE RUN: every arm here would pass by measuring a tree that never
# had the shape (a fresh ref reads `none`, and proves nothing about the WARN).
mk_stale_ref_case() {   # <name> — sets $D, $SD, $STALE_N
  mk_case "$1"
  rm -rf "$D/repo/.worktrees/dispatch-scout"
  mk_scout_fixture "$D" answering
  git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
  SD="$D/repo/.worktrees/dispatch-scout"
  git -C "$SD" checkout --quiet -B chore/dispatch-scout origin/main >/dev/null 2>&1
  STALE_REF="$(git -C "$D/repo" rev-parse refs/remotes/origin/main)"
  # THE TRUNK MOVES ON: this commit is really pushed to origin/main (the end state is identical whether
  # another box advanced it or this one did), and only the LOCAL tracking ref is then set back — which
  # is exactly what "this checkout has not fetched since" means. The tree stays CLEAN: this is not
  # local work, and that is the whole point.
  echo '# gate v3 (the trunk moved on)' >> "$SD/tools/collision_preflight.py"
  git -C "$SD" -c user.email=t@t -c user.name=t commit -qam "gate v3"
  git -C "$SD" push -q origin HEAD:refs/heads/main
  git -C "$D/repo" update-ref refs/remotes/origin/main "$STALE_REF"
  STALE_N="$(git -C "$SD" rev-list --count refs/remotes/origin/main..HEAD 2>/dev/null)"
}
SD=""; STALE_REF=""; STALE_N=""
mk_stale_ref_case check-scout-stale-ref
ck "(p0) the tracking ref IS stale — origin/main's real tip is not refs/remotes/origin/main" \
    "$([ "$(git -C "$D/repo" ls-remote origin refs/heads/main | cut -f1)" != "$(git -C "$D/repo" rev-parse refs/remotes/origin/main)" ]; echo $?)"
ck "(p0) the checkout is FULL, not shallow" \
    "$([ "$(git -C "$D/repo" rev-parse --is-shallow-repository)" != true ]; echo $?)"
ck "(p0) the histories are CONNECTED (a merge base exists — so this is the 'local' arm's shape)" \
    "$(git -C "$SD" merge-base HEAD refs/remotes/origin/main >/dev/null 2>&1; echo $?)"
ck "(p0) the count the guard reads is ${STALE_N} (want >0)" \
    "$([ "${STALE_N:-0}" -gt 0 ]; echo $?)"
ck "(p0) the scout tree is CLEAN — the state a cell was refused to START on" \
    "$([ -z "$(git -C "$SD" status --porcelain --untracked-files=no)" ]; echo $?)"
rf "$D" check
ck "(p1) --check does NOT fail a stale-tracking-ref FULL checkout (rc=$RC)" "$([ "$RC" -eq 0 ]; echo $?)"
case "$OUT" in
  *"check: FAIL the scout"*) r=1 ;;
  *) r=0 ;;
esac
ck "(p1) no 'check: FAIL the scout' line — the pre-#2956 false block" "$r"
case "$OUT" in
  *"check: WARN the scout"*"STALE tracking ref"*) r=0 ;;
  *) r=1 ;;
esac
ck "(p1) it WARNS and names the stale tracking ref as one of the two readings" "$r"
case "$OUT" in
  *"carries ${STALE_N} commit(s)"*) r=0 ;;
  *) r=1 ;;
esac
ck "(p1) the WARN carries the COUNT (${STALE_N}) — the reading is downgraded, not dropped" "$r"
# ⛔ AND THE RUN PATH AGREES, on the SAME tree: this is the assertion that makes the downgrade right
# rather than merely quieter. The fetch resolves the count to `none` and the pass proceeds.
mk_gh_rest "$D" 5151
rf "$D" refresh
ck "(p1) the RUN PATH proceeds on that same tree (rc=$RC) — so the old FAIL refused what the refresh accepts" \
    "$([ "$RC" -eq 0 ]; echo $?)"
ck "(p1) the run path moved the scout to origin/main's REAL tip (the tracking ref it fetched)" \
    "$(git -C "$SD" diff --quiet origin/main --; echo $?)"
case "$OUT" in
  *"LOCAL commit(s)"*) r=1 ;;
  *) r=0 ;;
esac
ck "(p1) it never claimed these were LOCAL commits (the claim a fetch disproved)" "$r"

# ── (p2) NON-VACUITY: restoring the old `local` verdict turns (p1) RED ───────────────────────────
# A copy of the SHIPPED script with ONE line reverted — the `noconnect` attribution dropped, so the
# verdict is `local` for a stale full checkout, exactly as before #2956. Nothing else differs, so a
# difference in outcome is attributable to the verdict. It ALSO proves the `*)` arm (a verdict this
# check has no reading for) is live rather than dead code.
mk_stale_ref_case check-scout-stale-prefix
MUTP="$T/refresh-noconnect-prefix.sh"
mut "$MUTP" <<'PY5'
import sys
src = open(sys.argv[1]).read()
needle = "      SCOUT_AHEAD_VERDICT=local-or-unfetched\n"
if needle not in src:
    sys.exit("the noconnect verdict is missing — the anchor moved; this control would be vacuous")
out = src.replace(needle, "      SCOUT_AHEAD_VERDICT=local\n")
if out == src:
    sys.exit("the verdict revert was a NO-OP — this control would prove nothing")
open(sys.argv[2], "w").write(out)
PY5
ck "(p2) the pre-#2956 control was actually produced (the noconnect verdict reverted to 'local')" "$([ -s "$MUTP" ]; echo $?)"
if [ -s "$MUTP" ]; then
# ⛔ THE AMBIENT `$OR` IS CLEARED HERE TOO (measured 2026-11-03 on a fleet lane box: this arm alone
# reddened the shard). `rf` clears it, but this arm builds its env BY HAND, and an operator/lane shell
# that exports `$OR` (every cell's keys.env does) makes `resolve_repo` REFUSE this fixture's local-path
# origin — so the mutated `--check` failed for a reason that has nothing to do with the verdict under
# test, and the assertion below saw a NOT PROVISIONABLE line instead of the `check: FAIL the scout`
# one. Same rule as `rf`'s: the shard must be deterministic on any box, and a case that WANTS a
# declared target sets `OR=` on its own invocation.
# ⛔ AND IT USES THE SHARED CLEAR LIST, not a third hand-built copy: this arm is env-by-hand only
# because it runs a MUTATION `$MUTP` rather than `$REFRESH`, and the copy here is exactly how the
# `OR_OPERATOR_DECLARED` leak got back in after `rf` was fixed once (#2953 lane, 2026-11-11).
OUT="$(env "${SCOUT_CLEAR[@]}" \
        HOME="$D/home" PATH="$D/bin:$PATH" REPO="$D/repo" O="$D/o" bash "$MUTP" --check 2>&1)"
RC=$?
ck "(p2) WITHOUT the fix --check FAILS the stale-tracking-ref checkout (rc=$RC)" "$([ "$RC" -ne 0 ]; echo $?)"
case "$OUT" in
  *"check: FAIL the scout"*) r=0 ;;
  *) r=1 ;;
esac
ck "(p2) …and it is a 'check: FAIL the scout' line, so (p1)'s no-FAIL assertion reddens" "$r"
fi

# ── (p3) AN UNRELATED HISTORY STILL FAILS `--check` — the downgrade is not a blanket one ──────────
# A count a fetch CANNOT change is still refused: the trunk resolving to a history that shares no
# ancestor with the scout (an orphan branch / a rewritten trunk) refuses after any fetch, so `--check`
# must refuse it too. This is also where the `TRANSIENT: scout` consumer contract lives now that the
# commits-ahead arm above WARNS: `cloud-cell-supervisor.sh` and `cloud-cell-bringup.sh` match that
# literal to choose their diagnosis, so it must remain pinned by an arm that really prints it.
mk_case check-scout-unrelated
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D" answering
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
SD="$D/repo/.worktrees/dispatch-scout"
git -C "$SD" checkout -q --orphan orphan-work
git -C "$SD" -c user.email=t@t -c user.name=t commit -qm "orphan work"
rf "$D" check
ck "(p3) an orphan (unrelated) history is still REFUSED by --check (rc=$RC)" "$([ "$RC" -ne 0 ]; echo $?)"
case "$OUT" in
  *"shares NO common ancestor"*) r=0 ;;
  *) r=1 ;;
esac
ck "(p3) the refusal says a FETCH cannot connect it — the reason the FAIL survives the downgrade" "$r"
case "$OUT" in
  *"TRANSIENT: scout"*) r=0 ;;
  *) r=1 ;;
esac
ck "(p3) the transient scout refusal carries the prefix the two consumers match on" "$r"

# ⛔ THE UNTRACKED-GATE ARM: it sat ABOVE `resolve_preflight` once, where `PREFLIGHT` is empty, so it
# could never fire and `--check` certified a tree whose every pass returns rc=3 (review cycle 4, P0).
mk_case check-scout-untracked-tool
# A repo that vendors NO tool at HEAD, so anything at `$SC/tools/…` is untracked by construction —
# `git rm --cached` would NOT do: HEAD keeps its blob, so `rev-parse HEAD:<rel>` still resolves.
rm -rf "$D/repo/.worktrees/dispatch-scout"
printf 'README\n' > "$D/repo/README.md"
git -C "$D/repo" config user.email scout@example.com
git -C "$D/repo" config user.name  scout
git -C "$D/repo" add -A
git -C "$D/repo" commit -qm base
git -C "$D/repo" push -q origin HEAD:main
git -C "$D/repo" branch chore/dispatch-scout
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
print("VERDICT: CLEAN")
PY
rf "$D" check
[ "$RC" -eq 3 ] && ok "--check: an UNTRACKED gate at the scout's own path is REFUSED (rc=3 — this arm could never fire before the ordering fix)" \
                || bad "--check: rc=$RC (want 3) — a false CHECK OK for an untracked gate: $OUT"
case "$OUT" in
  *"not tracked at HEAD"*) ok "--check: the refusal names the untracked gate" ;;
  *) bad "--check: no untracked-gate reason — $OUT" ;;
esac

mk_case check-scout-healthy
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D"
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
git -C "$D/repo"/.worktrees/dispatch-scout checkout --quiet -B chore/dispatch-scout origin/main >/dev/null 2>&1
rf "$D" check
[ "$RC" -eq 0 ] && ok "--check: a healthy worktree scout still certifies (rc=0) — the new probes do not false-REFUSE" \
                || bad "--check: rc=$RC (want 0) — a healthy scout was refused: $OUT"
case "$OUT" in
  *"WARN the scout"*) bad "--check: a REAL worktree was reported as 'not a worktree' (the helper answered wrongly) — $OUT" ;;
  *) ok "--check: no spurious 'not a worktree' WARN on a real worktree" ;;
esac
case "$OUT" in
  *"command not found"*) bad "--check: an undefined helper leaked into the check — $OUT" ;;
  *) ok "--check: every helper it calls is defined at dispatch time" ;;
esac

# ── 1z-v) A commit made IN the scout is work that must survive the move (review cycle 4) ────────
# `checkout -B` rewrites the branch ref and abandons whatever HEAD was, so the guard counts commits
# against HEAD (not the branch name: a detached scout would otherwise count 0 while losing them).
mk_case scout-ahead
mk_gh_rest "$D" 4848
rm -rf "$D/repo/.worktrees/dispatch-scout"
mk_scout_fixture "$D" answering
git -C "$D/repo" worktree add "$D/repo/.worktrees/dispatch-scout" chore/dispatch-scout >/dev/null 2>&1
echo '# an operator testing a gate fix, committed so the dirty guard cannot see it' >> "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
git -C "$D/repo"/.worktrees/dispatch-scout commit -qam "scout: an operator's local gate fix"
ahead="$(git -C "$D/repo"/.worktrees/dispatch-scout rev-parse HEAD)"
rf "$D" refresh TOOL_LOG="$D/tool.log"
[ "$RC" -eq 1 ] && ok "scout-ahead: rc=1 TRANSIENT (the operator saves or drops the commit, then re-runs)" \
                || bad "scout-ahead: rc=$RC (want 1) — output: $OUT"
case "$OUT" in
  # #2953: the wording now says WHICH difference it is — `LOCAL commit(s)` (preserve) vs `commit(s) the
  # REMOTE-TRACKING REF HAS NOT FETCHED` (fetch). The arm's intent is unchanged: the refusal must NAME
  # the commits the move would orphan, and for a genuine local commit that is the LOCAL spelling.
  *"LOCAL commit(s) that origin/main does not have"*) ok "scout-ahead: the refusal names the commits the move would orphan" ;;
  *) bad "scout-ahead: no commits-ahead reason — output: $OUT" ;;
esac
[ "$(git -C "$D/repo"/.worktrees/dispatch-scout rev-parse HEAD 2>/dev/null)" = "$ahead" ] \
  && ok "scout-ahead: the commit is STILL the scout's HEAD — the move did not happen" \
  || bad "scout-ahead: the scout's HEAD moved — the commit was orphaned"
[ -f "$D/tool.log" ] && bad "scout-ahead: the pre-flight ran ('$(cat "$D/tool.log" 2>/dev/null)')" \
                     || ok "scout-ahead: the pre-flight never ran"


# ─────────────────────────────────────────────────────────────────────────────────────────────────
# A SUPPRESSION SURVIVES ONLY WHILE A RE-CHECKABLE FACT HOLDS (agent-infra#2183)
# ─────────────────────────────────────────────────────────────────────────────────────────────────
# THE DEFECT THIS SECTION PROVES, END TO END. `checked.txt` short-circuits the walk BEFORE any network
# call, so an entry in it is invisible to every later pass — and nothing revalidated it: the only
# remover walked `dispatched.txt`, a different file. A candidate judged CLEAN but never dispatched was
# therefore suppressed FOR EVER, and the dispatch line reported it as `N blacklisted (checked)` with
# no reason recorded anywhere. Measured on cell-1 (2026-10-20): `195 candidates -> 0 queued …` with a
# large `not reached` bucket and no cause for it.
#
# ⛔ THE HEADLINE CASE ASSERTS THAT THE QUEUE FILLS — `candidates.txt` must contain the candidate at
# the end of a real pass. It is RED on the pre-fix script for the only reason it names (the entry is
# skipped as checked, so the CLEAN arm is never reached), and it reads its evidence from a STATE
# ARTIFACT (`state/checked-release`), never from a log line.
echo; echo "── checked.txt releases only what no re-checkable fact justifies (agent-infra#2183) ──"

mk_case checked-no-keepfact
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D"                    # no live lane for 42
printf '42\n' > "$D/o/checked.txt"
rf "$D" refresh
[ "$RC" -eq 0 ] && ok "release: the pass succeeds (rc=0)" || bad "release: rc=$RC — output: $OUT"
# ⛔ THE NAMED-REFUSAL LINE IS NOT UNCONDITIONAL NOISE (agent-infra#2741). The registry here is the
# sandbox's own `claims.sh`, which ANSWERS (rc=0), so the one-per-pass line the no-registry control
# below pins must be ABSENT — otherwise that control would pass on a shard that prints the sentence
# on every pass and names nothing.
case "$OUT" in
  *"claim read:"*) bad "release: the claim registry NAMED a refusal on a pass whose registry answered — the line is unconditional noise (agent-infra#2741)" ;;
  *) ok "release: no 'claim read:' line when the registry ANSWERS — the refusal line tracks the read, not the pass" ;;
esac
if grep -qx 42 "$D/o/candidates.txt" 2>/dev/null; then
  ok "release: a checked entry with NO keep-fact is RE-JUDGED and the QUEUE FILLS (#42 in candidates.txt)"
else
  bad "release: #42 never reached the queue — checked.txt still suppresses it, which is the defect — output: $OUT"
fi
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *checked_released=1*) ok "release: the funnel records the release (checked_released=1)" ;;
  *) bad "release: the release was not recorded in the funnel — record: $(cat "$D/o/state/refresh-funnel" 2>/dev/null)" ;;
esac
if grep -qx 42 "$D/o/state/checked-release" 2>/dev/null; then
  ok "release: the released number is published in state/checked-release (the artifact, not a log string)"
else
  bad "release: state/checked-release does not name #42 — file: $(cat "$D/o/state/checked-release" 2>/dev/null)"
fi
# ⛔ AND THE PASS IS NOT SUPPRESSED FROM ITS OWN RELEASE: after the release the walk pre-flights 42,
# gets CLEAN and re-appends it to checked.txt — so the end state must ALSO have 42 there. Asserting
# its ABSENCE would be red on the fixed script too (the CLEAN arm writes it back), which is exactly
# the "assertion an implementer silently repairs into something weaker" shape this suite avoids.
grep -qx 42 "$D/o/checked.txt" 2>/dev/null \
  && ok "release: after being re-judged CLEAN, #42 is checked again (the release is not a permanent un-suppression)" \
  || bad "release: #42 is absent from checked.txt after a CLEAN re-judge — the write-back is broken"

# ── Control A — a PR head ref is a keep-fact: no release, no re-pre-flight ─────────────────────
mk_case checked-pr
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42 'fix/42-thing'
mk_tmux "$D"
printf '42\n' > "$D/o/checked.txt"
rf "$D" refresh
case "$(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" in
  *"42 pr "*) ok "pr keep-fact: a checked issue with a PR head ref is kept, and the reason is 'pr'" ;;
  *) bad "pr keep-fact: 42 was not kept as 'pr' — kept: $(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" ;;
esac
grep -qx 42 "$D/o/checked.txt" 2>/dev/null && ok "pr keep-fact: it stays suppressed" \
  || bad "pr keep-fact: 42 was released although it has a PR"
[ ! -s "$D/o/candidates.txt" ] && ok "pr keep-fact: nothing was queued (it was never released)" \
  || bad "pr keep-fact: 42 was queued although its PR exists — candidates: $(tr '\n' ' ' < "$D/o/candidates.txt")"

# ── Control B — still queued is a keep-fact: never re-pre-flighted ─────────────────────────────
mk_case checked-queued
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D"
printf '42\n' > "$D/o/checked.txt"
printf '42\n' > "$D/o/candidates.txt"
TOOL_LOG="$D/tool.log"; export TOOL_LOG
rf "$D" refresh
unset TOOL_LOG
case "$(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" in
  *"42 queued "*) ok "queued keep-fact: a checked issue still in candidates.txt is kept as 'queued'" ;;
  *) bad "queued keep-fact: 42 was not kept as 'queued' — kept: $(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" ;;
esac
if [ -s "$D/tool.log" ]; then
  bad "queued keep-fact: the pre-flight ran on a candidate that is already queued — $(tr '\n' ' ' < "$D/tool.log")"
else
  ok "queued keep-fact: the pre-flight was NOT re-run (the queue is the keep-fact)"
fi
[ "$(grep -cx 42 "$D/o/candidates.txt" 2>/dev/null)" = 1 ] \
  && ok "queued keep-fact: the queue still holds exactly one #42 (no duplicate)" \
  || bad "queued keep-fact: candidates.txt holds $(grep -cx 42 "$D/o/candidates.txt" 2>/dev/null) copies of 42"

# ── Control C — a live lane-N is a keep-fact ───────────────────────────────────────────────────
mk_case checked-lane
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D" 42
printf '42\n' > "$D/o/checked.txt"
rf "$D" refresh
case "$(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" in
  *"42 lane "*) ok "lane keep-fact: a checked issue with a live lane-42 is kept as 'lane'" ;;
  *) bad "lane keep-fact: 42 was not kept as 'lane' — kept: $(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" ;;
esac

# ── Control D — a LIVE cross-box claim is a keep-fact (the one fact that is not local) ─────────
mk_case checked-claim
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D"
printf '42\n' > "$D/o/checked.txt"
mk_issue_claim "$D" 42 3600 || bad "claimed keep-fact: could not seed the peer claim"
rf "$D" refresh
case "$(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" in
  *"42 claim "*) ok "claim keep-fact: an issue a peer holds is kept as 'claim'" ;;
  *) bad "claim keep-fact: 42 was not kept as 'claim' — kept: $(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" ;;
esac
grep -qx 42 "$D/o/checked.txt" 2>/dev/null && ok "claim keep-fact: it stays suppressed" \
  || bad "claim keep-fact: 42 was released although a peer holds it"

# ── Control E — an UNANSWERABLE registry keeps and COUNTS, never releases ──────────────────────
mk_case checked-claim-unknown
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D"
printf '42\n' > "$D/o/checked.txt"
mk_git_fail "$D"
rf "$D" refresh
case "$(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" in
  *"42 claim-unknown "*) ok "unanswerable registry: the entry is kept as 'claim-unknown' (never released on a guess)" ;;
  *) bad "unanswerable registry: 42 was not kept as 'claim-unknown' — kept: $(tr '\t\n' '  ' < "$D/o/state/checked-kept" 2>/dev/null)" ;;
esac
grep -q 'unjustified=1' "$D/o/state/checked-reap" 2>/dev/null \
  && ok "unanswerable registry: the suppression is COUNTED as unjustified=1 (a measured non-zero, not silence)" \
  || bad "unanswerable registry: state/checked-reap does not report unjustified=1 — $(cat "$D/o/state/checked-reap" 2>/dev/null)"

# ── Control F — an unreadable `.pr_brs` releases NOTHING, and a STALE candidate list is inert ──
mk_case checked-no-prlist
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D"
printf '42\n' > "$D/o/checked.txt"
mkdir -p "$D/o/state"
printf '42\n' > "$D/o/state/checked-release-candidates"   # a PREVIOUS pass's candidate list
cat > "$D/bin/gh.body" <<'SH'
#!/bin/bash
case "$*" in
  "auth token"*) exit 0 ;;
  *" rate_limit"*) printf '%s\n' '{"resources":{"core":{"remaining":4321},"graphql":{"remaining":0}}}' ;;
  *"/pulls?"*) echo 'HTTP 500' >&2; exit 1 ;;          # the read FAILED, which is not "no PRs"
  *"labels=P0-blocker"*) printf '[{"number":42,"title":"a pool candidate","assignees":[]}]\n' ;;
  *"/issues?"*) printf '[]\n' ;;
  *) printf '[]\n' ;;
esac
SH
chmod +x "$D/bin/gh.body"; mk_gh_wrapper "$D"
rf "$D" refresh
grep -qx 42 "$D/o/checked.txt" 2>/dev/null \
  && ok "no PR listing: checked.txt is untouched (an unreadable listing releases nothing, #1705 polarity)" \
  || bad "no PR listing: 42 was released although the PR listing could not be read"
grep -q 'SKIPPED' <<<"$OUT" && ok "no PR listing: the pass says it skipped the classification" \
  || bad "no PR listing: the skip is not reported — output: $OUT"
[ ! -s "$D/o/candidates.txt" ] && ok "no PR listing: nothing was queued" \
  || bad "no PR listing: something was queued — $(tr '\n' ' ' < "$D/o/candidates.txt")"

# ── Control G — no registry installed: the release REFUSES, it does not fall back ──────────────
# ⛔ THIS CONTROL USED TO PIN THE OPPOSITE (agent-infra#2466, review P2). It asserted that a box with
# no `$O/claims.sh` "still releases on local facts" and fills the queue — the documented fallthrough.
# That fallback is GONE: missing, unreadable and stale are ONE polarity in this file now (see the
# `--check` arm, the walk's ICR=2 arm and the dispatch arm), and the release arm is where the rule was
# broken last. Keeping the old assertion would have pinned the defect, so it is inverted rather than
# deleted: the same fixture now proves the suppression SURVIVES a box that cannot consult the registry.
mk_case checked-no-registry
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D"
printf '42\n' > "$D/o/checked.txt"
rm -f "$D/o/claims.sh"
rf "$D" refresh
grep -qx 42 "$D/o/checked.txt" 2>/dev/null \
  && ok "no registry: #42 is NOT released — an absent registry is not evidence of freedom (agent-infra#2466)" \
  || bad "no registry: #42 was RELEASED although no registry exists to consult — the fail-open this control now pins against ($(tr '\n' ' ' < "$D/o/checked.txt" 2>/dev/null))"
[ ! -s "$D/o/candidates.txt" ] && ok "no registry: nothing was queued on a release the registry never sanctioned" \
  || bad "no registry: something was queued — output: $OUT"
case "$OUT" in
  *"claim registry"*"NOT INSTALLED"*) ok "no registry: the refusal is LOUD (it names the missing registry and its INCOMPLETE polarity)" ;;
  *) bad "no registry: the refusal does not name the missing registry — output: $OUT" ;;
esac
# ⛔ AND THE RECORD SAYS THE CLAIM READ WAS MISSING (review E, cycle 5). `CHECKED_REFUSED` is published
# into `state/checked-reap` and the funnel re-reads it from there; before that write existed the funnel
# printed `checked_refused=none` on a box with no registry, i.e. a pass that never answered the holder
# question was byte-identical on the operator line to one that did. The slug described a REFUSAL then
# and still does — the arm that used it to license a release is the part that changed.
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *checked_refused=claim-registry-absent*) ok "no registry: the funnel records WHY the release refused (checked_refused=claim-registry-absent)" ;;
  *) bad "no registry: the funnel says checked_refused=$(sed -n 's/.*checked_refused=\([^ ]*\).*/\1/p' "$D/o/state/refresh-funnel" 2>/dev/null) — a pass that could not consult the claim read is then indistinguishable from one that did" ;;
esac

# ── Control G2 — the NAMED refusal is one sentence per PASS, not one per entry (agent-infra#2741) ──
# ⛔ THE HALF CONTROL G COULD NOT PROVE. G has ONE entry, so "the reason is printed" and "the reason is
# printed once" are the same observation there — and a fix that printed the reason inside the per-entry
# loop would pass G while turning every pass on a registry-less box into `checked.txt` lines of the same
# sentence (the noisy-refusal shape an operator learns to skip, which is how a refusal stops being
# read). TWO entries make the two readings differ: KEEP is per entry (both must survive — the
# fail-closed half), NAMING is per pass (exactly one line).
# ⛔ AND THE COUNT IS AN ARTIFACT, NOT A LOG LINE: the funnel's `skipped_checked_claim_unknown` must
# say 2, so the operator line and the state record agree about how many suppressions the box could not
# decide.
mk_case checked-no-registry-two
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42,43
mk_tmux "$D"
printf '42\n43\n' > "$D/o/checked.txt"
rm -f "$D/o/claims.sh"
rf "$D" refresh
_kept=0
for _n in 42 43; do grep -qx "$_n" "$D/o/checked.txt" 2>/dev/null && _kept=$((_kept + 1)); done
[ "$_kept" -eq 2 ] && ok "no registry (2 entries): BOTH suppressions are KEPT — the refusal is per entry" \
  || bad "no registry (2 entries): only $_kept of 2 entries survived (checked.txt: $(tr '\n' ' ' < "$D/o/checked.txt" 2>/dev/null)) — an unanswerable claim read released one"
_named="$(printf '%s\n' "$OUT" | grep -c 'claim read:')"
[ "$_named" = "1" ] && ok "no registry (2 entries): the refusal is NAMED exactly ONCE for the pass (not per entry)" \
  || bad "no registry (2 entries): the refusal was named $_named time(s) — 0 is the silent-main defect, >1 is per-entry noise the operator learns to skip — output: $OUT"
case "$OUT" in
  *"claim read:"*deploy-harness.sh*) ok "no registry (2 entries): the refusal carries the VERIFIED redeploy remedy, not a depth-1 cp" ;;
  *) bad "no registry (2 entries): the refusal names no verified remedy — output: $OUT" ;;
esac
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *skipped_checked_claim_unknown=2*) ok "no registry (2 entries): the funnel COUNTS both undecided suppressions (claim_unknown=2) — the state record agrees with the log" ;;
  *) bad "no registry (2 entries): the funnel says skipped_checked_claim_unknown=$(sed -n 's/.*skipped_checked_claim_unknown=\([^ ]*\).*/\1/p' "$D/o/state/refresh-funnel" 2>/dev/null) — the undecided entries are not counted" ;;
esac

# ── Control H — the release cap defers, and the CURSOR rotates past a permanently-held head ────
# ⛔ TWO FIXTURES, because they prove different things and the first CANNOT prove the second: after a
# deferral pass the released entries have LEFT checked.txt, so the next pass has too few candidates for
# the cap to bind and even a missing cursor passes. The rotation fixture therefore holds the HEAD with
# live claims (a claim is not a local keep-fact, so those entries stay candidates every pass).
mk_case checked-cap
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 8,9,10,11
mk_tmux "$D"
printf '8\n9\n10\n11\n' > "$D/o/checked.txt"
mk_issue_claim "$D" 8 3600 || bad "rotation: could not claim #8"
mk_issue_claim "$D" 9 3600 || bad "rotation: could not claim #9"
CHECKED_RELEASE_MAX=2 rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=0 deferred=2 unjustified=0"*) ok "rotation pass 1: both asks are spent on the held head, so 0 released and 2 deferred" ;;
  *) bad "rotation pass 1: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=0 deferred=2 unjustified=0)" ;;
esac
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *skipped_checked_deferred=2*) ok "rotation pass 1: the WALK derives reason 'deferred' (skipped_checked_deferred=2) — the map is complete" ;;
  *) bad "rotation pass 1: the walk did not derive the deferred reason — record: $(cat "$D/o/state/refresh-funnel" 2>/dev/null)" ;;
esac
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *skipped_checked_claim=2*) ok "rotation pass 1: the walk derives reason 'claim' for the two held heads" ;;
  *) bad "rotation pass 1: the claim reason was not derived — record: $(cat "$D/o/state/refresh-funnel" 2>/dev/null)" ;;
esac
CHECKED_RELEASE_MAX=2 rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=2 "*) ok "rotation pass 2: the cursor moved PAST the permanently-held head and released the tail" ;;
  *) bad "rotation pass 2: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=2 — without the cursor the same two heads are re-asked for ever)" ;;
esac
for n in 10 11; do
  grep -qx "$n" "$D/o/candidates.txt" 2>/dev/null || bad "rotation pass 2: #$n was released but not queued"
done
grep -qx 10 "$D/o/candidates.txt" 2>/dev/null && ok "rotation pass 2: the released tail reached the queue" \
  || bad "rotation pass 2: candidates.txt = '$(tr '\n' ' ' < "$D/o/candidates.txt")'"

# ── Control I — the cursor must WRAP past its own maximum, never freeze on it ──────────────────
# ⛔ THE DEFECT THIS PINS (review P1). Storing the cursor as the numeric MAXIMUM froze the ring the
# moment it reached the largest candidate: every later ask is smaller, so pass 1 always asked
# nothing, pass 2 always re-asked the SAME first MAX entries, and everything beyond them was never
# asked again — a suppression whose release no pass could ever re-check, i.e. #2183's own defect
# re-created by its fix. Control H cannot see it (there the cursor is merely advanced, and the
# entries beyond it are asked in the very next pass), so this fixture SEEDS the frozen state: the
# cursor already sits on the maximum (11) while three held heads and one releasable tail remain.
mk_case checked-cursor-rotate
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 8,9,10,11
mk_tmux "$D"
printf '8\n9\n10\n11\n' > "$D/o/checked.txt"
mkdir -p "$D/o/state"
printf '11\n' > "$D/o/state/checked-release-cursor"   # as if a previous pass had ended on the maximum
mk_issue_claim "$D" 8 3600 || bad "cursor rotation: could not claim #8"
mk_issue_claim "$D" 9 3600 || bad "cursor rotation: could not claim #9"
mk_issue_claim "$D" 10 3600 || bad "cursor rotation: could not claim #10"
CHECKED_RELEASE_MAX=2 rf "$D" refresh
case "$(tr -dc '0-9' < "$D/o/state/checked-release-cursor" 2>/dev/null)" in
  9) ok "cursor rotation pass 1: the cursor WRAPPED (11 -> 9) instead of freezing at the maximum" ;;
  *) bad "cursor rotation pass 1: cursor is '$(cat "$D/o/state/checked-release-cursor" 2>/dev/null)' (want 9 — a frozen 11 means the entries past it are never asked again)" ;;
esac
CHECKED_RELEASE_MAX=2 rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=1 "*) ok "cursor rotation pass 2: the entry BEYOND the old maximum (#11) was finally asked and released" ;;
  *) bad "cursor rotation pass 2: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=1 — a frozen cursor never asks #11 again)" ;;
esac
grep -qx 11 "$D/o/candidates.txt" 2>/dev/null \
  && ok "cursor rotation pass 2: the released entry reached the queue (the queue can fill again)" \
  || bad "cursor rotation pass 2: #11 was released but not queued — candidates.txt = '$(tr '\n' ' ' < "$D/o/candidates.txt")'"

# ── Control I-bis — the ring must keep ROTATING after it reaches the maximum ────────────────────
# ⛔ THE DEFECT THIS PINS, ACROSS PASSES (review P1, #2183 — reported independently by all three
# reviewers). Control I seeds a saturated cursor and needs one pass to escape it; it therefore checks
# that the cursor WRAPS, not that the ring keeps going afterwards. The failure that survives a
# one-pass fixture is the STEADY STATE: once the cursor has walked off the end of the list, the
# forward half is empty on every later pass, so a cursor stored as the numeric maximum re-asks the
# numerically SMALLEST `MAX` entries for ever. Band 2 (asked once, long ago) is then never re-asked —
# and a claim is a LEASE: the holder finishes, the lease lapses, `checked.txt` still suppresses the
# entry, and no pass ever looks again. That is #2183's own defect, one layer down.
# The fixture is the one that can SEE it: two bands of held entries (band 1 = 8,9; band 2 = 10,11)
# plus a releasable tail (12,13), `MAX=2`, five passes. Band 2's claims are DELETED after pass 3, so
# from then on the entries are free and the only pass that can queue them is the one that re-asks
# band 2. A frozen cursor re-asks band 1 for ever and the queue stays empty.
mk_case checked-ring-rotates
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 8,9,10,11,12,13
mk_tmux "$D"
printf '8\n9\n10\n11\n12\n13\n' > "$D/o/checked.txt"
for n in 8 9 10 11; do
  mk_issue_claim "$D" "$n" 3600 || bad "ring rotation: could not claim #$n"
done
CHECKED_RELEASE_MAX=2 rf "$D" refresh   # pass 1 asks band 1 (held)        -> cursor 9
CHECKED_RELEASE_MAX=2 rf "$D" refresh   # pass 2 asks band 2 (held)        -> cursor 11
CHECKED_RELEASE_MAX=2 rf "$D" refresh   # pass 3 asks the tail (free)      -> releases 2, cursor 13
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=2 "*) ok "ring rotation pass 3: the releasable tail was reached and released" ;;
  *) bad "ring rotation pass 3: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=2)" ;;
esac
# the holders of band 2 finish and let go — the entries are free from here on
git -C "$D/repo" push -q origin :refs/claims/issue-10 2>/dev/null || bad "ring rotation: could not drop the claim on #10"
git -C "$D/repo" push -q origin :refs/claims/issue-11 2>/dev/null || bad "ring rotation: could not drop the claim on #11"
CHECKED_RELEASE_MAX=2 rf "$D" refresh   # pass 4 wraps to band 1 (still held) -> cursor 9
CHECKED_RELEASE_MAX=2 rf "$D" refresh   # pass 5 asks band 2 again: the ONLY pass that can free it
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=2 "*) ok "ring rotation pass 5: band 2 was RE-ASKED after the ring wrapped, and its freed entries were released" ;;
  *) bad "ring rotation pass 5: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=2 — a cursor on the numeric maximum re-asks band 1 for ever, so band 2's lapsed claims are never noticed)" ;;
esac
for n in 10 11; do
  grep -qx "$n" "$D/o/candidates.txt" 2>/dev/null \
    && ok "ring rotation pass 5: #$n reached the queue (a released suppression that never queues is not a release)" \
    || bad "ring rotation pass 5: #$n was released but never queued — candidates.txt = '$(tr '\n' ' ' < "$D/o/candidates.txt")'"
done

# ── Control J — an UNCREATABLE decision file is not "nothing was deferred" ───────────
# ⛔ `awk 'NR==FNR{...}'` treats the FIRST record of the SECOND file as first-file input whenever the
# first file is EMPTY, so with no decision lines the whole candidate list was consumed as if it were
# the decision file and nothing was written: the pass published `deferred=0` while both entries had
# never been asked, and the walk then counted them as `unknown`. The sum still closed, so
# `reason_conflict` could not fire — an unasked entry reported as a measured zero.
# ⛔ THE ROUTE IS A FAILED `mktemp`, NOT `CHECKED_RELEASE_MAX=0` (a claim-checked correction): the
# cap coerces `0` to 24 at the top of the block ("a silent disable wearing the shape of a
# measurement"), so a zero cap can never empty the decision file. `mk_mktemp_fail` reaches the state
# the only way it is reachable — the release sort cannot be created, so no ask is made.
# ⛔ AND THE ROWS ARE `unknown`, NOT `deferred`, WITH `sort_failed=1` (review E-P2, cycle 3). A failed
# `mktemp`/`sort` used to land every candidate in `deferred`, which the operator line renders as
# "CHECKED_RELEASE_MAX is too small for this cell" — the one knob that cannot help a release that never
# ran. Both halves are asserted: the record names the sort, and the rows say `unknown`.
mk_case checked-zero-decisions
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42,43
mk_tmux "$D"
mk_mktemp_fail "$D" ck-sorted
printf '42\n43\n' > "$D/o/checked.txt"
rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  # ⛔ `refused=` SITS BETWEEN `unjustified=` AND `sort_failed=` (review): the no-registry fallback's
  # slug is published in this record, and this assertion pins the FIELD SET as well as the values — an
  # exact match here is what keeps a future key from being added to the record without a reader.
  "released=0 deferred=0 unjustified=0 refused=none sort_failed=1"*) ok "failed sort: the record says the RELEASE DID NOT RUN, not that the cap deferred anything" ;;
  *) bad "failed sort: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want sort_failed=1 and no 'deferred' count — 'deferred=2' names the cap as the cause of a release that never ran)" ;;
esac
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *skipped_checked_unknown=2*) ok "failed sort: the walk derives 'unknown' for both (they were never asked, so 'deferred' would promise a release)" ;;
  *) bad "failed sort: the walk did not derive 'unknown' for both — record: $(cat "$D/o/state/refresh-funnel" 2>/dev/null)" ;;
esac
case "$OUT" in
  *"the checked release did NOT run this pass"*) ok "failed sort: the pass SAYS the release did not run" ;;
  *) bad "failed sort: the failure is silent in the log — output: $OUT" ;;
esac
# the empty-decision arm must still not DROP the list when the release did run but asked nothing
# (reachable when every published row is unparseable: `continue` in the ask loop, no decision lines)
mk_case checked-empty-decisions
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42,43
mk_tmux "$D"
printf 'nonsense\nworse\n' > "$D/o/checked.txt"
rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=0 deferred=0 unjustified=0 refused=none sort_failed=0"*) ok "empty decision file: nothing was claimed as deferred or released (an unparseable row cannot be asked)" ;;
  *) bad "empty decision file: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=0 deferred=0 — a non-zero deferred would claim a later pass could ask a row that is not an issue number)" ;;
esac

# ── Control K — an UNDECODABLE listing must not abort every pass ───────────────────────────────
# ⛔ THE DEFECT THIS PINS (review B-P2, cycle 2). `lines()` opened each listing with no error
# handling, so ONE non-UTF-8 byte in `dispatched.txt`/`.pr_brs`/`.open_iss`/`checked.txt` raised out of
# the reap heredoc; `reap_rc` then aborted the pass with EXIT_TRANSIENT on EVERY pass — a permanent
# no-dispatch loop that presents as a RUNNING cell, which is the class #2183 exists to remove. The
# trigger is ordinary data (a git ref name may legally carry bytes >= 0x80, and `.pr_brs` is built from
# gh's `.[]|.head.ref`). The assertion is END TO END: the pass still runs and a candidate still reaches
# the queue, which is the only thing that proves the abandon was contained.
mk_case checked-undecodable
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
mk_tmux "$D"
printf '5150\n\377broken\n' > "$D/o/dispatched.txt"    # invalid UTF-8: 0xff
rf "$D" refresh
case "$RC" in
  0) ok "undecodable listing: the pass still EXITS 0 instead of aborting every cycle" ;;
  *) bad "undecodable listing: the pass exited rc=$RC — one bad byte in dispatched.txt aborts the refresh for ever (output: $OUT)" ;;
esac
case "$OUT" in
  *"dispatched.txt unreadable"*) ok "undecodable listing: the reap NAMES the unreadable listing instead of treating it as empty" ;;
  *) bad "undecodable listing: the reap did not name the unreadable blacklist — output: $OUT" ;;
esac
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=0 deferred=0 unjustified=-"*) ok "undecodable listing: the checked classification REFUSED (unjustified=-) rather than releasing on a file it could not read" ;;
  *) bad "undecodable listing: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want a refusal: an unreadable blacklist is not an empty one)" ;;
esac
# ⛔ AND THE BLACKLIST IS UNTOUCHED. The first cut of this fix substituted an empty row list and let the
# reap run, which REWROTE `dispatched.txt` as empty — silent destruction of the one fact that prevents a
# duplicate lane, hidden behind a refusal that only looked right because the next reader saw a healthy
# empty file. Byte equality is the only assertion that can tell "skipped" from "emptied".
[ "$(wc -c < "$D/o/dispatched.txt" | tr -d ' ')" = "$(printf '5150\n\377broken\n' | wc -c | tr -d ' ')" ] \
  && ok "undecodable listing: the unreadable blacklist was NOT rewritten (still $(wc -c < "$D/o/dispatched.txt" | tr -d ' ') bytes)" \
  || bad "undecodable listing: dispatched.txt is now $(wc -c < "$D/o/dispatched.txt" | tr -d ' ') bytes — the reap emptied a file it could not read, destroying every blacklist entry"
grep -qx 42 "$D/o/candidates.txt" 2>/dev/null \
  && ok "undecodable listing: the pool still reached the queue (the abandon was contained to the reap)" \
  || bad "undecodable listing: nothing was queued although the pool was readable — candidates.txt = '$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)'"

# ── Control L — a POISONED cursor must reset, not stall the ring for ever ───────────────────────
# ⛔ THE DEFECT THIS PINS (review E-P2, cycle 2). The cursor was read with `tr -dc '0-9'`, so a file
# holding TWO stamps produced a 20-digit value for which BOTH ring comparisons error to FALSE: pass 1
# skipped every entry, pass 2 skipped every entry, nothing was asked, and the poisoned value was
# re-persisted unchanged — a permanent stall that reported `unjustified=0`. A cursor this reader cannot
# compare has to be reset to the one value it can defend: the head of the list.
mk_case checked-poisoned-cursor
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 8,9,10
mk_tmux "$D"
printf '8\n9\n10\n' > "$D/o/checked.txt"
mkdir -p "$D/o/state"
# ⛔ THREE stamps, not two (review B-P2, cycle 5): a 20-digit value was still inside an ENUMERATED
# 7..20 clamp, so the fixture could not see the hole ABOVE the list — and one more stamp moves a real
# cursor into it. An issue number this harness can compare is 1..6 digits.
printf '1712345678 1712345678 1712345678\n' > "$D/o/state/checked-release-cursor"
CHECKED_RELEASE_MAX=3 rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=3 "*) ok "poisoned cursor: the rotation restarted at the head and asked every entry" ;;
  *) bad "poisoned cursor: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=3 — an incomparable cursor silently asks NOTHING and re-persists itself)" ;;
esac
case "$(tr -dc '0-9' < "$D/o/state/checked-release-cursor" 2>/dev/null | wc -c | tr -d ' ')" in
  1|2|3) ok "poisoned cursor: the persisted cursor is a comparable issue number again" ;;
  *) bad "poisoned cursor: the file still holds '$(cat "$D/o/state/checked-release-cursor" 2>/dev/null)' — the next pass would stall the same way" ;;
esac

# ── Control M — a cap past intmax must NOT disarm the bound ────────────────────────────────────
# ⛔ THE DEFECT THIS PINS (review B-P3 / E-P3, cycle 2). The validator admitted any all-digit value, but
# `[ "$_ck_asked" -ge 99999999999999999999 ]` errors to FALSE, so the cap never bound and every
# candidate was asked in one pass — the same "an errored test is FALSE, and FALSE opens the gate" shape
# the non-numeric guard had just closed. 26 free candidates with a huge cap must still spend exactly the
# default 24 asks and DEFER the two it did not reach.
mk_case checked-cap-overflow
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" $(seq -s, 8 33)
mk_tmux "$D"
seq 8 33 > "$D/o/checked.txt"
CHECKED_RELEASE_MAX=99999999999999999999 rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=24 deferred=2 "*) ok "cap overflow: the default 24 still binds (24 asked, 2 deferred)" ;;
  *) bad "cap overflow: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=24 deferred=2 — 'released=26 deferred=0' means the cap was disarmed by an out-of-range value)" ;;
esac

# ── Control N — an UNANSWERABLE session list is not "no lanes" ─────────────────────────────────
# ⛔ THE DEFECT THIS PINS (review E-P3, cycle 2). `tmux ls`'s exit status was discarded and every failure
# collapsed into an empty string, which silently REMOVED the `lane` keep fact — moving a live lane toward
# release, the duplicate-dispatch direction. Two readings are benign and named explicitly (no tmux
# binary; tmux's own "no server running"); anything else must refuse the classification, exactly like an
# unreadable `.pr_brs`.
mk_case checked-tmux-unreadable
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
mkdir -p "$D/bin"
cat > "$D/bin/tmux" <<'SH'
#!/bin/bash
echo "error connecting to /private/tmp/tmux-501/default (Permission denied)" >&2
exit 1
SH
chmod +x "$D/bin/tmux"
printf '42\n' > "$D/o/checked.txt"
rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=0 deferred=0 unjustified=-"*) ok "unanswerable tmux: the classification REFUSED rather than freeing entries on a missing lane fact" ;;
  *) bad "unanswerable tmux: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want a refusal — an unreadable session list must not read as 'no lanes')" ;;
esac
case "$OUT" in
  *"live-session list could not be read"*) ok "unanswerable tmux: the refusal names the session list" ;;
  *) bad "unanswerable tmux: the refusal is silent about its cause — output: $OUT" ;;
esac

# ── the UNUSABLE SURFACE: parsed from the producer, never guessed, never 'none' on a failure ───
# ⛔ The point is the P0's own question: on cell-1 the line said `12 unjudged (pre-flight)` and
# nothing said whether that was ONE broken surface or twelve unrelated faults. The producer already
# prints which; the funnel must carry it, and the `ADVISORY SURFACES` block must never be mistaken
# for a failure (that would name a surface that is fine).
mk_case unusable-surface
mk_tool_surface "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" "INCOMPLETE" "issue assignee/holder"
mk_gh_one_issue "$D"
mk_tmux "$D"
rf "$D" refresh
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *"unusable=issue-assignee-holder:1"*) ok "unusable surface: the funnel names the surface the PRODUCER reported" ;;
  *) bad "unusable surface: funnel says unusable=$(sed -n 's/.*unusable=\([^ ]*\).*/\1/p' "$D/o/state/refresh-funnel" 2>/dev/null) (want issue-assignee-holder:1)" ;;
esac
case "$(sed -n 's/.*unusable=\([^ ]*\).*/\1/p' "$D/o/state/refresh-funnel" 2>/dev/null)" in
  "issue-assignee-holder:1")
    ok "unusable surface: an ADVISORY surface is never counted as a failure (the field is EXACTLY the failing surface)" ;;
  *)
    # ⛔ THIS IS AN EXACT-FIELD ASSERTION ON PURPOSE (review P2, #2183). The previous form matched the
    # substring `*open-prs*`, and the slug preserved the producer's casing (`[open PRs]` ->
    # `open-PRs`), so a leak rendered `...,open-PRs:1` and the case still printed `ok`: the property
    # was UNASSERTED. MUTATION THAT PROVES IT NOW FIRES: let the parser start at `ADVISORY SURFACES`
    # too (`/^(INCOMPLETE|ADVISORY) SURFACES/ { ins = 1 }`) -> the field becomes
    # `issue-assignee-holder:1,open-prs:1` and this case reddens.
    bad "unusable surface: the field names more than the failing surface (an ADVISORY block leaked, or the slug is not canonical): $(cat "$D/o/state/refresh-funnel" 2>/dev/null)" ;;
esac
case "$OUT" in
  *"1 of 1 pre-flight run(s) unusable — surface(s): issue-assignee-holder:1"*) ok "unusable surface: ONE aggregate line names it (the per-candidate line alone scrolls away)" ;;
  *) bad "unusable surface: the aggregate line is missing or unnamed — output: $OUT" ;;
esac
mk_case unusable-novblock
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
print("VERDICT: INCOMPLETE")
print("the producer printed no machine-readable surfaces block")
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D"
rf "$D" refresh
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *"unusable=unknown:1"*) ok "unusable surface: a run with NO block is 'unknown', never 'none' (a parse failure is not a clean reading)" ;;
  *) bad "unusable surface: an unparsed block produced unusable=$(sed -n 's/.*unusable=\([^ ]*\).*/\1/p' "$D/o/state/refresh-funnel" 2>/dev/null) (want unknown:1)" ;;
esac
mk_case unusable-verdict
mk_gh_one_issue "$D"
mk_tmux "$D"
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
print("VERDICT: SOMETHING_NEW")
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
rf "$D" refresh
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *"unusable=unrecognised-verdict:1"*) ok "unusable surface: a VERDICT this reader does not know is its OWN cause, not 'no verdict'" ;;
  *) bad "unusable surface: an unrecognised verdict produced unusable=$(sed -n 's/.*unusable=\([^ ]*\).*/\1/p' "$D/o/state/refresh-funnel" 2>/dev/null) (want unrecognised-verdict:1)" ;;
esac

echo
# ── Control O — a row that is NOT a comparable issue number is `unknown`, never `deferred` ─────
# ⛔ THE DEFECT THIS PINS (review B-P3, cycle 3). A 30-digit row passes the digit gate and then makes
# BOTH ring comparisons error to FALSE (`integer expression expected`), so no pass can ever ask it. The
# sweep called it `deferred`, which the operator line renders as "raise CHECKED_RELEASE_MAX" — an
# instruction about a knob that cannot help. It is `unknown`, and the reader must not name the cap.
mk_case checked-unaskable-row
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
mk_tmux "$D"
printf '42\n999999999999999999999999999999\n' > "$D/o/checked.txt"
rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=1 deferred=0"*"sort_failed=0"*) ok "unaskable row: the real candidate was released and nothing was claimed as deferred" ;;
  *) bad "unaskable row: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=1 deferred=0 — 'deferred=1' claims a later pass could ask a number no comparison can read)" ;;
esac
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *checked_deferred=0*) ok "unaskable row: the funnel publishes deferred=0, so the reader cannot name the cap" ;;
  *) bad "unaskable row: the funnel published a deferred residue for a row that can never be asked — record: $(cat "$D/o/state/refresh-funnel" 2>/dev/null)" ;;
esac

# ── Control P — an unwritable state/ is PERMANENT, and says so with the marker ────────────────
# ⛔ THE FIX THIS GRADES WAS ONCE CLAIMED AND ABSENT (review A-P3, cycle 5): rc=3 only populates
# `.refresh-blocked` through `grep 'NOT PROVISIONABLE'` over the log tail, so a rc=3 refusal WITHOUT the
# marker gives the operator a merge-only block whose "Reason and evidence" section is empty and whose
# remedy list names unrelated settings. The other read-only fixture chmods `$O` itself and takes the
# `$O` probe's rc=1 arm, so nothing graded THIS arm.
mk_case readonly-state
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 77
rf "$D" refresh                                    # a healthy first run, so state/ exists
chmod a-w "$D/o/state"                             # $O stays writable: ONLY state/ refuses
rf "$D" refresh
chmod u+w "$D/o/state" 2>/dev/null || true
[ "$RC" -eq 3 ] && ok "read-only state/: rc=3 (NOT PROVISIONABLE — the retry stops)" \
              || bad "read-only state/: rc=$RC (want 3) — output: $OUT"
case "$OUT" in
  *"NOT PROVISIONABLE: "*"is not WRITABLE"*) ok "read-only state/: the refusal carries the marker the loop greps for .refresh-blocked" ;;
  *) bad "read-only state/: no NOT PROVISIONABLE marker — the operator's durable record would be a merge-only block with an empty reason — output: $OUT" ;;
esac

# ── Control Q — a DUPLICATED checked.txt row is asked, spent and counted ONCE ─────────────────
# ⛔ `sort -n` (not `-nu`) asks a repeated row twice, spends two slots of the release cap, and makes
# `checked_released=` report two releases for one entry — the number the operator reads as "how many
# suppressions were cleared". The duplicate is reachable: the walk appends to `checked.txt` with no
# duplicate guard.
mk_case checked-duplicate-row
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
mk_tmux "$D"
printf '42\n42\n' > "$D/o/checked.txt"
rf "$D" refresh
case "$(cat "$D/o/state/checked-reap" 2>/dev/null)" in
  "released=1 "*) ok "duplicate row: one release, one count (a repeated row does not spend two slots)" ;;
  *) bad "duplicate row: state/checked-reap says '$(cat "$D/o/state/checked-reap" 2>/dev/null)' (want released=1 — 'released=2' reports one entry twice and burns release capacity)" ;;
esac

# ── Control R — TWO failing surfaces are BOTH named (the count is not allowed to hide the second) ──
# ⛔ THE FUNNEL VALUE IS ONE WHITESPACE-TOKENISED `key=value` FIELD, so a SPACE-joined summary
# (`surface-a:1 surface-b:1`) is read back as `unusable=surface-a:1` plus a stray `surface-b:1` token
# that matches no key and is DROPPED — the operator then repairs the first surface and the cell keeps
# failing while the record blames the surface that was already fixed. The documented shape is
# `<slug>:<n>,…`, and this fixture is what makes the separator a graded property instead of a comment:
# revert the join to a space and the second surface disappears from the record below.
mk_case unusable-two-surfaces
mkdir -p "$D/repo/.worktrees/dispatch-scout/tools"
cat > "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py" <<'PY'
#!/usr/bin/env python3
import sys
n = sys.argv[1] if len(sys.argv) > 1 else ""
surf = "surface-a" if n == "42" else "surface-b"
print("VERDICT: INCOMPLETE")
print("INCOMPLETE SURFACES")
print("  [%s] the stub could not answer" % surf)
PY
chmod +x "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" "42,43"
mk_tmux "$D"
rf "$D" refresh
case "$(cat "$D/o/state/refresh-funnel" 2>/dev/null)" in
  *"unusable=surface-a:1,surface-b:1"*) ok "two surfaces: BOTH are named in the funnel (the separator is a comma, so the reader keeps the second)" ;;
  *) bad "two surfaces: the funnel says unusable=$(sed -n 's/.*unusable=\([^ ]*\).*/\1/p' "$D/o/state/refresh-funnel" 2>/dev/null) — a space-joined summary is truncated by the key=value reader and the second surface is silently dropped" ;;
esac

# ── Control S — a state record that CANNOT be published is a NAMED abort, not a traceback ────────
# ⛔ `publish()` is the one write in the reaper block that was unguarded: `open()`/`os.replace()`
# raising (ENOSPC mid-pass, EACCES, or a DIRECTORY where a state file belongs) escaped the heredoc,
# made `reap_rc` non-zero and aborted the pass with EXIT_TRANSIENT — on EVERY later pass, i.e. the
# permanent no-dispatch loop that presents as RUNNING, which is the class this change removes
# elsewhere. The directory is the deterministic trigger (no full disk needed) and the assertion is the
# NAMED refusal: revert the guard and this case reddens on the traceback, not on the rc (an uncaught
# exception exits non-zero too, so rc alone would grade nothing).
mk_case publish-unlandable
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_one_issue "$D"
mk_tmux "$D"
printf '42\n' > "$D/o/checked.txt"
mkdir -p "$D/o/state/checked-kept"      # a DIRECTORY: os.replace(file, dir) raises, and that is the point
rf "$D" refresh
case "$OUT" in
  *"cannot publish checked-kept"*) ok "unlandable publish: the failure is a NAMED refusal (not a bare traceback)" ;;
  *) bad "unlandable publish: no named refusal in the log — output: $OUT" ;;
esac
case "$OUT" in
  *Traceback*) bad "unlandable publish: a Python traceback escaped the heredoc — the operator gets a stack trace instead of the cause" ;;
  *) ok "unlandable publish: nothing escaped as a traceback" ;;
esac
[ "$RC" -eq 1 ] && ok "unlandable publish: the pass refuses TRANSIENT (1), the same rc the unguarded write produced" \
                || bad "unlandable publish: rc=$RC (want 1 — the refusal must not change the retry class)"
grep -qx 42 "$D/o/candidates.txt" 2>/dev/null \
  && bad "unlandable publish: #42 was queued although no classification could be recorded" \
  || ok "unlandable publish: nothing was released or queued on a classification that could not be persisted"

# ── (h) HERMETICITY: THE CLEAR LIST IS THE SUITE'S OWN INVARIANT ─────────────────────────────────
# Every fixture in this file builds a bare LOCAL origin (`git init -q --bare "$D/origin.git"`), and
# `resolve_repo` tolerates a local-path origin only while the queue target is UNDECLARED. TWO knobs
# declare it — `$OR`, and the loop's `OR_OPERATOR_DECLARED` marker (`orch-loop.sh:193-195` exports it
# on every cell) — and BOTH are exported into this suite's OWN environment here, so this arm reddens
# the moment either entry drifts out of `SCOUT_CLEAR`. MEASURED before the marker's entry existed
# (2026-11-11, a fleet lane box): the marker ALONE turned 221 of 482 arms red, (p1)/(p2) — the arms
# that pin #2956's fix — among them, every one reading `NOT PROVISIONABLE … cannot prove it is a
# checkout of $OR (daniel-ospina/tortoise)` from a stage ABOVE the behaviour under test. A shard that
# is red for another reason on the box the fleet runs it on cannot discriminate a regression.
# ⛔ IT ASSERTS BOTH DIRECTIONS, so it cannot be satisfied by a pass that simply ignores `$OR`: the
# ambient-exported run must PROCEED, and a DECLARED `$OR` handed to the INVOCATION must still REFUSE
# (rc=3) — the deliberate `resolve_repo` behaviour that made the ambient leak fatal in the first place.
echo; echo "── hermeticity: neither \$OR nor the loop's OR_OPERATOR_DECLARED reaches a case ──"
mk_stale_ref_case hermetic
HERM_OR_SAVE="${OR:-}"; HERM_DECL_SAVE="${OR_OPERATOR_DECLARED:-}"
export OR="daniel-ospina/tortoise" OR_OPERATOR_DECLARED=1
rf "$D" check
ck "(h) an AMBIENT exported \$OR + OR_OPERATOR_DECLARED does not reach the pass (rc=$RC — it must proceed)" "$([ "$RC" -eq 0 ]; echo $?)"
case "$OUT" in
  *"sub-step=resolve-repo"*|*"NOT PROVISIONABLE"*) r=1 ;;
  *) r=0 ;;
esac
ck "(h) …and the pass never refused at resolve_repo (the ambient leak's signature)" "$r"
# the positive control: the SAME value, handed over deliberately, IS refused — so (h) is not a fixture
# that has simply stopped testing the resolver, and the clear list cannot be satisfied by a no-op.
rf "$D" check OR="daniel-ospina/tortoise"
ck "(h) a DECLARED \$OR on the INVOCATION is still REFUSED (rc=$RC — want 3)" "$([ "$RC" -eq 3 ]; echo $?)"
case "$OUT" in
  *"NOT PROVISIONABLE"*"local path"*) r=0 ;;
  *) r=1 ;;
esac
ck "(h) …and it NAMES the local-path origin it could not prove" "$r"
if [ -n "$HERM_OR_SAVE" ]; then export OR="$HERM_OR_SAVE"; else unset OR 2>/dev/null || true; fi
if [ -n "$HERM_DECL_SAVE" ]; then export OR_OPERATOR_DECLARED="$HERM_DECL_SAVE"; else unset OR_OPERATOR_DECLARED 2>/dev/null || true; fi

# ── #4993: owner_question human gate pauses candidates and fails closed when unmeasured ───────
cat > "$T/oq_helper.py" <<'PY'
#!/usr/bin/env python3
import importlib.util, json, sys
spec = importlib.util.spec_from_file_location("qt_4993_refresh", sys.argv[1])
qt = importlib.util.module_from_spec(spec)
spec.loader.exec_module(qt)
action = sys.argv[2]
if action == "open":
    remote, root, rid, repo, pr = sys.argv[3:8]
    store = qt.ReceiptStore(root=root, remote=remote, host="pi-cell-3")
    rec = store.create({"receipt_id": rid, "issue_ref": "%s#%s" % (repo, pr),
                        "repo": repo, "pr_number": int(pr), "origin_host": "pi-cell-3",
                        "origin_thread_id": "mcp:" + rid, "t3_thread_id": "mcp:" + rid,
                        "human_gate": True, "brief_submitted": True,
                        "brief_text": "synthetic owner brief"})
    print(json.dumps({"persisted": rec.get("persisted_remotely")}))
    raise SystemExit(0 if rec.get("persisted_remotely") else 1)
if action == "answer":
    remote, root, rid = sys.argv[3:6]
    store = qt.ReceiptStore(root=root, remote=remote, host="pi-cell-3")
    res = store.transition(rid, "ANSWERED")
    print(json.dumps({"updated": res.get("updated")}))
    raise SystemExit(0 if res.get("updated") else 1)
raise SystemExit(2)
PY
OQ_REAL="$HERE/../../mcp-servers/orchestrator/question_triage.py"

mk_case oq-open
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
printf '42\n99\n' > "$D/o/candidates.txt"
printf '42\n99\n' > "$D/o/checked.txt"
git init -q --bare "$D/oq-remote.git"
OQ_RID="oq-refresh-open-42"
GIT_ALLOW_PROTOCOL=file python3 "$T/oq_helper.py" "$OQ_REAL" open \
    "$D/oq-remote.git" "$D/oq-cache" "$OQ_RID" "daniel-ospina/tortoise" 42 >/dev/null \
    && ok "#4993 fixture: OPEN receipt persisted to isolated bare remote" \
    || bad "#4993 fixture: could not create OPEN receipt"
rf "$D" refresh ORCH_QUESTION_TRIAGE="$OQ_REAL" \
    ORCH_QUESTION_RECEIPT_REMOTE="$D/oq-remote.git" ORCH_QUESTION_RECEIPT_DIR="$D/oq-cache" \
    GIT_ALLOW_PROTOCOL=file
[ "$RC" -eq 0 ] && ok "#4993 OPEN gate: refresh completes (rc=0) without queueing the blocked issue" \
    || bad "#4993 OPEN gate: unexpected rc=$RC — $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "#4993 OPEN gate: blocked issue #42 was queued" ;;
  *) ok "#4993 OPEN gate: blocked issue #42 is NOT in candidates.txt" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *99*) ok "#4993 OPEN gate: sentinel #99 remains in candidates.txt" ;;
  *) bad "#4993 OPEN gate: sentinel #99 was dropped from candidates.txt" ;;
esac
case "$(tr '\n' ' ' < "$D/o/checked.txt" 2>/dev/null)" in
  *42*) bad "#4993 OPEN gate: blocked issue #42 remained in checked.txt" ;;
  *) ok "#4993 OPEN gate: blocked issue #42 is pruned from checked.txt" ;;
esac
case "$(tr '\n' ' ' < "$D/o/checked.txt" 2>/dev/null)" in
  *99*) ok "#4993 OPEN gate: sentinel #99 remains in checked.txt" ;;
  *) bad "#4993 OPEN gate: sentinel #99 was dropped from checked.txt" ;;
esac
case "$(tr '\n' ' ' < "$D/o/.pool" 2>/dev/null)" in
  *42*) bad "#4993 OPEN gate: blocked issue #42 remained in .pool" ;;
  *) ok "#4993 OPEN gate: blocked issue #42 is pruned from .pool" ;;
esac
case "$OUT" in *"$OQ_RID"*) ok "#4993 OPEN gate: log names the blocking receipt_id" ;;
  *) bad "#4993 OPEN gate: receipt_id absent — $OUT" ;;
esac
case "$OUT" in *"pi-cell-3"*) ok "#4993 OPEN gate: log names origin_host" ;;
  *) bad "#4993 OPEN gate: origin_host absent — $OUT" ;;
esac
case "$OUT" in *">#42 SKIPPED — owner gate OPEN"*) ok "#4993 OPEN gate: per-candidate skip reason is explicit" ;;
  *) bad "#4993 OPEN gate: per-candidate skip reason not explicit — $OUT" ;;
esac
GIT_ALLOW_PROTOCOL=file python3 "$T/oq_helper.py" "$OQ_REAL" answer \
    "$D/oq-remote.git" "$D/oq-cache" "$OQ_RID" >/dev/null \
    && ok "#4993 fixture: receipt transitioned OPEN -> ANSWERED" \
    || bad "#4993 fixture: transition failed"
rf "$D" refresh ORCH_QUESTION_TRIAGE="$OQ_REAL" \
    ORCH_QUESTION_RECEIPT_REMOTE="$D/oq-remote.git" ORCH_QUESTION_RECEIPT_DIR="$D/oq-cache" \
    GIT_ALLOW_PROTOCOL=file
[ "$RC" -eq 0 ] && ok "#4993 ANSWERED gate: refresh resumes (rc=0)" \
    || bad "#4993 ANSWERED gate: rc=$RC — $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) ok "#4993 ANSWERED gate: issue #42 is queued again" ;;
  *) bad "#4993 ANSWERED gate: #42 was not queued — $OUT" ;;
esac
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *99*) ok "#4993 ANSWERED gate: sentinel #99 is still queued" ;;
  *) bad "#4993 ANSWERED gate: sentinel #99 was lost" ;;
esac

mk_case oq-unmeasured
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
rf "$D" refresh ORCH_QUESTION_TRIAGE="$OQ_REAL" \
    ORCH_QUESTION_RECEIPT_REMOTE="$D/offline-oq.git" ORCH_QUESTION_RECEIPT_DIR="$D/oq-empty" \
    GIT_ALLOW_PROTOCOL=file
[ "$RC" -ne 0 ] && ok "#4993 UNMEASURED store: refresh fails closed (rc=$RC)" \
    || bad "#4993 UNMEASURED store: refresh proceeded (rc=0) — $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "#4993 UNMEASURED store: #42 was queued" ;;
  *) ok "#4993 UNMEASURED store: #42 is NOT queued" ;;
esac
case "$OUT" in *"UNMEASURED"*) ok "#4993 UNMEASURED store: refusal names UNMEASURED" ;;
  *) bad "#4993 UNMEASURED store: reason not explicit — $OUT" ;;
esac

mk_case oq-missing-helper
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
rf "$D" refresh ORCH_QUESTION_TRIAGE="$D/no-such-question_triage.py"
[ "$RC" -ne 0 ] && ok "#4993 missing helper: refresh fails closed (rc=$RC)" \
    || bad "#4993 missing helper: refresh proceeded (rc=0) — $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "#4993 missing helper: #42 was queued" ;;
  *) ok "#4993 missing helper: #42 is NOT queued" ;;
esac
case "$OUT" in *"helper not found"*) ok "#4993 missing helper: refusal names the missing helper" ;;
  *) bad "#4993 missing helper: reason not explicit — $OUT" ;;
esac

mk_case oq-count-false
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
mk_gh_rest "$D" 42
cat > "$T/oq-count-false.py" <<'PY'
#!/usr/bin/env python3
print('{"exit_code": 0, "authoritative": true, "lookup_status": "canonical", "found": false, "count": false, "receipts": []}')
PY
rf "$D" refresh ORCH_QUESTION_TRIAGE="$T/oq-count-false.py"
[ "$RC" -ne 0 ] && ok "#4993 non-bool count: refresh fails closed (rc=$RC)" \
    || bad "#4993 non-bool count: refresh proceeded (rc=0) — $OUT"
case "$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)" in
  *42*) bad "#4993 non-bool count: #42 was queued" ;;
  *) ok "#4993 non-bool count: #42 is NOT queued" ;;
esac
case "$OUT" in *"UNMEASURED"*) ok "#4993 non-bool count: refusal names UNMEASURED" ;;
  *) bad "#4993 non-bool count: reason not explicit — $OUT" ;;
esac


# ── EPIC EFFECTIVE-PRIORITY INHERITANCE (owner decision 2026-12-31 `1a2ce5a494a-5f646c65d2ff`) ──
# WI-4 (#5126): strict P0 -> P1 -> P2 dispatch ordering with `effective_tier = min(own_tier, direct open
# Epic tiers)` WITHOUT mutating any GitHub label. These cases drive the SHIPPED refresh end-to-end.
echo; echo "── epic priority inheritance: strict P0->P1->P2 with min(own, open Epic tiers) ──"
mk_issue_json() {  # <out> <number> <title> <labels-csv> <body> [extra-json]
  local out="$1" n="$2" t="$3" l="${4:-}" b="${5:-}" x="${6:-}"
  [ -n "$x" ] || x='{}'
  jq -cn --argjson n "$n" --arg t "$t" --arg l "$l" --arg b "$b" --argjson x "$x" \
    '{number:$n,title:$t,body:$b,labels:($l|split(",")|map(select(length>0)|{name:.})),assignees:[]} + $x' > "$out"
}
mk_gh_epic() {  # <dir> <snapshot-json-file> <p0-json-file> <p1-json-file> <p2-json-file> [core] [closed-snapshot-json]
  local d="$1" snap p0 p1 p2 core="${6:-4321}" closed="${7:-}"
  snap="$(cat "$2")"; p0="$(cat "$3")"; p1="$(cat "$4")"; p2="$(cat "$5")"
  if [ -n "$closed" ]; then closed="$(cat "$closed")"; else closed="$snap"; fi
  cat > "$d/bin/gh.body" <<SH
#!/bin/bash
d="\$(cd "\$(dirname "\$0")/.." && pwd)"
[ -f "\$d/gh.argv" ] || : > "\$d/gh.argv"
printf '%s\n' "\$*" >> "\$d/gh.argv"
case "\$1 \$2" in
  "auth token") exit 0 ;;
  *" rate_limit"*) printf '{"resources":{"core":{"remaining":$core},"graphql":{"remaining":0}}}\n' ;;
  *"/pulls?"*) printf '[]\n' ;;
  *"labels=P0-blocker"*) printf '%s\n' '$p0' ;;
  *"labels=P1-severe"*) printf '%s\n' '$p1' ;;
  *"labels=P2-moderate"*) printf '%s\n' '$p2' ;;
  *"labels=harness"*) printf '[]\n' ;;
  *"/issues?"*)
    case "\$*" in
      *"state=open"*) printf '%s\n' '$snap' ;;
      *) printf '%s\n' '$closed' ;;
    esac ;;
  *) printf '[]\n' ;;
esac
SH
  chmod +x "$d/bin/gh.body"; mk_gh_wrapper "$d"
}

# A: tier order + native parent + child Epic field + parent tasklist + prose/quote/comment/foreign
#    immunity. Numbers are chosen so numeric order CANNOT stand in for effective-tier order.
mk_case epic-order
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/10" 10 "epic(core): the P0 parent" "P0-blocker,epic" $'- [ ] #8\n- **Gap 1:** #6\n- [ ] coordinate with #30\n- **Partially done:** #31' \
  '{"parent_issue_url":null}'
mk_issue_json "$F/11" 11 "epic(p1): the P1 parent" "P1-severe,epic" '- **Gap 2:** #7' '{}'
mk_issue_json "$F/5" 5 "fix(child): P2 child of P0 epic by field" "P2-moderate" '**Epic:** #10' '{}'
mk_issue_json "$F/6" 6 "feat(child): unlabeled native child of P0 epic" "" "" \
  '{"parent_issue_url":"https://api.github.com/repos/daniel-ospina/tortoise/issues/10"}'
mk_issue_json "$F/7" 7 "feat(child): unlabeled child of P1 epic by roadmap bullet" "" "" '{}'
mk_issue_json "$F/8" 8 "feat(child): unlabeled child of P0 epic by tasklist" "" "" '{}'
mk_issue_json "$F/20" 20 "fix(prose): stays own tier P2" "P2-moderate" $'> **Epic:** #10\n`**Epic:** #10`\n<!-- **Epic:** #10 -->\nrelated to #10' '{}'
mk_issue_json "$F/21" 21 "fix(foreign): other repo Epic ref ignored" "P2-moderate" '**Epic:** other/repo#10' '{}'
mk_issue_json "$F/22" 22 "fix(link): same-repo markdown Epic link" "P2-moderate" '**Epic:** [the epic](https://github.com/daniel-ospina/tortoise/issues/10)' '{}'
mk_issue_json "$F/23" 23 "fix(foreign-link): foreign markdown Epic link with #10 label ignored" "P2-moderate" '**Epic:** [#10](https://github.com/other/repo/issues/10)' '{}'
mk_issue_json "$F/24" 24 "fix(url-dot): trailing-period Epic URL link" "P2-moderate" '**Epic:** https://github.com/daniel-ospina/tortoise/issues/10.' '{}'
mk_issue_json "$F/25" 25 "fix(md-title): markdown Epic link with title" "P2-moderate" '**Epic:** [epic](https://github.com/daniel-ospina/tortoise/issues/10 "the epic")' '{}'
mk_issue_json "$F/26" 26 "fix(md-angle): angle-bracket markdown Epic destination" "P2-moderate" '**Epic:** [epic](<https://github.com/daniel-ospina/tortoise/issues/10>)' '{}'
mk_issue_json "$F/27" 27 "fix(url-quote): single-quoted bare Epic URL" "P2-moderate" "**Epic:** 'https://github.com/daniel-ospina/tortoise/issues/10'" '{}'
mk_issue_json "$F/28" 28 "fix(url-bold): bold bare Epic URL" "P2-moderate" '**Epic:** **https://github.com/daniel-ospina/tortoise/issues/10**' '{}'
mk_issue_json "$F/29" 29 "fix(word-hash): abc#10 is not a local ref" "P2-moderate" '**Epic:** abc#10' '{}'
mk_issue_json "$F/30" 30 "fix(loose-task): checklist prose ref is not an edge" "P2-moderate" '' '{}'
mk_issue_json "$F/31" 31 "fix(loose-bold): Partially-done label is not an edge" "P2-moderate" '' '{}'
mk_issue_json "$F/33" 33 "fix(refstyle): reference-style link label is not a local ref" "P2-moderate" '**Epic:** [#10][foreign]' '{}'
mk_issue_json "$F/70" 70 "bug(p0): standalone P0" "P0-blocker" '' '{}'
mk_issue_json "$F/80" 80 "bug(p1): standalone P1" "P1-severe" '' '{}'
mk_issue_json "$F/90" 90 "fix(p2): standalone P2" "P2-moderate" '' '{}'
jq -s -c '.' "$F/10" "$F/11" "$F/5" "$F/6" "$F/7" "$F/8" "$F/20" "$F/21" "$F/22" "$F/23" "$F/24" "$F/25" "$F/26" "$F/27" "$F/28" "$F/29" "$F/30" "$F/31" "$F/33" "$F/70" "$F/80" "$F/90" > "$F/snap.json"
jq -s -c '.' "$F/10" "$F/70" > "$F/p0.json"
jq -s -c '.' "$F/11" "$F/80" > "$F/p1.json"
jq -s -c '.' "$F/5" "$F/20" "$F/21" "$F/22" "$F/23" "$F/24" "$F/25" "$F/26" "$F/27" "$F/28" "$F/29" "$F/30" "$F/31" "$F/33" "$F/90" > "$F/p2.json"
mk_gh_epic "$D" "$F/snap.json" "$F/p0.json" "$F/p1.json" "$F/p2.json"
RF_LIMIT=25 rf "$D" refresh
[ "$RC" -eq 0 ] && ok "epic-order: the pass succeeds (rc=0)" || bad "epic-order: rc=$RC — $OUT"
POOL_SEQ="$(tr '\n' ' ' < "$D/o/.pool" 2>/dev/null)"
CAND_SEQ="$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)"
[ "$POOL_SEQ" = "5 6 8 22 24 25 26 27 28 70 7 80 20 21 23 29 30 31 33 90 " ] \
  && ok "epic-order: effective-tier order is P0(5,6,8,22,24,25,26,27,28,70) -> P1(7,80) -> P2(20,21,23,29,30,31,33,90) — inherited children (incl. markdown/angle/quoted/bold/trailing-dot links) rank AHEAD; foreign [#10](other), abc#10, reference-link, loose-checklist and Partially-done refs did not boost" \
  || bad "epic-order: pool order='$POOL_SEQ' (want '5 6 8 22 24 25 26 27 28 70 7 80 20 21 23 29 30 31 33 90 ') — $OUT"
[ "$CAND_SEQ" = "5 6 8 22 24 25 26 27 28 70 7 80 20 21 23 29 30 31 33 90 " ] \
  && ok "epic-order: candidates.txt carries the same strict P0->P1->P2 effective order" \
  || bad "epic-order: candidates.txt='$CAND_SEQ' (want the pool order)"
if grep -qE '(-X|--method) (POST|PATCH|PUT|DELETE)|repos/[^ ]*/labels' "$D/bin/gh.argv" 2>/dev/null; then
  bad "epic-order: a GitHub WRITE/label request was made — inheritance must never mutate labels: $(grep -E '(-X|--method) |/labels' "$D/bin/gh.argv" | head -2)"
else
  ok "epic-order: zero GitHub write/label calls — effective tier lives in the local ranking only"
fi
case "$OUT" in
  *"epic-inheritance:"*) ok "epic-order: the snapshot pass announces itself" ;;
  *) bad "epic-order: no epic-inheritance line in the log — $OUT" ;;
esac

# B: multi-parent takes min tier; a CLOSED Epic (absent from the open snapshot) never boosts.
mk_case epic-multiparent
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/30" 30 "epic(a): P0" "P0-blocker,epic" '' '{}'
mk_issue_json "$F/31" 31 "epic(b): P1" "P1-severe,epic" '' '{}'
mk_issue_json "$F/40" 40 "fix(child): two open parents" "P2-moderate" '**Epic:** #30' \
  '{"parent_issue_url":"https://api.github.com/repos/daniel-ospina/tortoise/issues/31"}'
mk_issue_json "$F/41" 41 "fix(child): P2 child of CLOSED P0 epic" "P2-moderate" '**Epic:** #32' '{}'
mk_issue_json "$F/42" 42 "feat(child): unlabeled child of CLOSED P0 epic" "" '**Epic:** #32' '{}'
mk_issue_json "$F/43" 43 "feat(child): unlabeled native child of P1 epic" "" '' \
  '{"parent_issue_url":"https://api.github.com/repos/daniel-ospina/tortoise/issues/31"}'
mk_issue_json "$F/32" 32 "epic(closed): CLOSED P0 epic" "P0-blocker,epic" '' '{"state":"closed"}'
jq -s -c '.' "$F/30" "$F/31" "$F/40" "$F/41" "$F/42" "$F/43" > "$F/snap.json"
jq -s -c '.' "$F/30" "$F/31" "$F/40" "$F/41" "$F/42" "$F/43" "$F/32" > "$F/closed.json"
jq -s -c '.' "$F/30" > "$F/p0.json"
jq -s -c '.' "$F/31" > "$F/p1.json"
jq -s -c '.' "$F/40" "$F/41" > "$F/p2.json"
mk_gh_epic "$D" "$F/snap.json" "$F/p0.json" "$F/p1.json" "$F/p2.json" 4321 "$F/closed.json"
RF_LIMIT=12 rf "$D" refresh
POOL_SEQ="$(tr '\n' ' ' < "$D/o/.pool" 2>/dev/null)"
[ "$RC" -eq 0 ] && [ "$POOL_SEQ" = "40 43 41 " ] \
  && ok "epic-multiparent: min(P0,P1)=P0 for #40 -> tier0; unlabeled #43 inherits P1 -> tier1; CLOSED P0 Epic (#32, present only in state=all) never boosts: #41 stays P2 and unlabeled #42 stays absent" \
  || bad "epic-multiparent: rc=$RC pool='$POOL_SEQ' (want '40 43 41 ') — $OUT"

# C: exclusions hold on INHERITED candidates; queue-accelerator lifts only the container title; #4993
#    owner gate still prunes an inherited child.
mk_case epic-exclusions
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/50" 50 "epic(c): P0 parent" "P0-blocker,epic" '' '{}'
mk_issue_json "$F/51" 51 "test(record): container child no accelerator" "" '**Epic:** #50' '{}'
mk_issue_json "$F/52" 52 "test(record): container child WITH accelerator" "queue-accelerator" '**Epic:** #50' '{}'
mk_issue_json "$F/53" 53 "fix(child): assigned inherited child" "" '**Epic:** #50' '{"assignees":[{"login":"someone"}]}'
mk_issue_json "$F/54" 54 "fix(child): standing-constraint inherited child" "standing-constraint" '**Epic:** #50' '{}'
mk_issue_json "$F/55" 55 "fix(child): owner-gated inherited child" "" '**Epic:** #50' '{}'
mk_issue_json "$F/56" 56 "fix(child): normal inherited child" "" '**Epic:** #50' '{}'
jq -s -c '.' "$F/50" "$F/51" "$F/52" "$F/53" "$F/54" "$F/55" "$F/56" > "$F/snap.json"
jq -s -c '.' "$F/50" > "$F/p0.json"
jq -s -c '.' "$F/52" > "$F/p2.json"
echo '[]' > "$F/empty.json"
mk_gh_epic "$D" "$F/snap.json" "$F/p0.json" "$F/empty.json" "$F/p2.json"
cat > "$T/epic-oq.py" <<'PY'
#!/usr/bin/env python3
import json, sys
print(json.dumps({"receipts":[{"receipt_id":"oq-epic-55","issue_ref":"#55","origin_host":"test"}]}))
sys.exit(10)
PY
RF_LIMIT=12 rf "$D" refresh ORCH_QUESTION_TRIAGE="$T/epic-oq.py"
POOL_SEQ="$(tr '\n' ' ' < "$D/o/.pool" 2>/dev/null)"
CAND_SEQ="$(tr '\n' ' ' < "$D/o/candidates.txt" 2>/dev/null)"
[ "$RC" -eq 0 ] && [ "$POOL_SEQ" = "52 56 " ] && [ "$CAND_SEQ" = "52 56 " ] \
  && ok "epic-exclusions: unlabeled inherited #52 (queue-accelerator) and #56 only — container #51, assigned #53, standing-constraint #54 and owner-gated #55 stay out" \
  || bad "epic-exclusions: rc=$RC pool='$POOL_SEQ' candidates='$CAND_SEQ' (want '52 56 ' both) — $OUT"
case "$OUT" in
  *"owner gate OPEN"*55*|*">#55 SKIPPED"*) ok "epic-exclusions: the owner gate NAMES the inherited child it skipped (#4993)" ;;
  *) bad "epic-exclusions: owner-gate skip for #55 not reported — $OUT" ;;
esac

# D1: over-cap snapshot (page cap reached with rel=next) REFUSES, never ranks partially.
mk_case epic-overcap
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/10" 10 "epic(x): P0 parent" "P0-blocker,epic" '' '{}'
mk_issue_json "$F/5" 5 "fix(child): inherited" "P2-moderate" '**Epic:** #10' '{}'
jq -s -c '.' "$F/10" "$F/5" > "$F/snap.json"
jq -s -c '.' "$F/10" > "$F/p0.json"
echo '[]' > "$F/empty.json"
mk_gh_epic "$D" "$F/snap.json" "$F/p0.json" "$F/empty.json" "$F/empty.json"
# Snapshot page 1 returns 100 rows AND advertises page 2 -> at a 1-page cap that is OVER CAP.
ROWS100="$(jq -cn '[range(600;700) | {number:.,title:"row \(.)",labels:[],assignees:[]}]')"
cat > "$D/bin/gh.body" <<SH
#!/bin/bash
d="\$(cd "\$(dirname "\$0")/.." && pwd)"
printf '%s\n' "\$*" >> "\$d/gh.argv"
case "\$1 \$2" in
  "auth token") exit 0 ;;
  *" rate_limit"*) printf '{"resources":{"core":{"remaining":4321},"graphql":{"remaining":0}}}\n' ;;
  *"labels=P0-blocker"*) printf '%s\n' '$(cat "$F/p0.json")' ;;
  *"labels=P1-severe"*|*"labels=P2-moderate"*) printf '[]\n' ;;
  *"/pulls?"*) printf '[]\n' ;;
  *"/issues?"*) printf '%s\n' '$ROWS100' ;;
  *) printf '[]\n' ;;
esac
SH
chmod +x "$D/bin/gh.body"
cat > "$D/bin/gh" <<'SH'
#!/bin/bash
d="$(cd "$(dirname "$0")" && pwd)"
if [ "$1" = api ] && [ "$2" = -i ]; then
  shift 2
  out="$("$d/gh.body" api "$@" 2>/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] || exit "$rc"
  printf 'HTTP/2.0 200 OK\r\ncontent-type: application/json\r\n'
  case "$*" in *labels=*) ;; *"/issues?"*) printf 'link: <https://api.github.com/x?page=2>; rel="next"\r\n' ;; esac
  printf '\r\n%s\n' "$out"
  exit 0
fi
exec "$d/gh.body" "$@"
SH
chmod +x "$D/bin/gh"
RF_LIMIT=12 rf "$D" refresh EPIC_SCAN_MAX_PAGES=1
[ "$RC" -eq 1 ] && ok "epic-overcap: pass refuses TRANSIENT (rc=1)" || bad "epic-overcap: rc=$RC — $OUT"
case "$OUT" in
  *"EPIC-INHERITANCE-SNAPSHOT OVER CAP"*) ok "epic-overcap: refusal names the over-cap snapshot" ;;
  *) bad "epic-overcap: over-cap refusal not named — $OUT" ;;
esac
[ ! -s "$D/o/candidates.txt" ] && ok "epic-overcap: no candidate queued from a clipped snapshot" \
  || bad "epic-overcap: candidates.txt='$(tr '\n' ' ' < "$D/o/candidates.txt")' — ranked from a partial snapshot"

# D2: unaffordable snapshot (remaining below reserve + page budget) REFUSES explicitly.
mk_case epic-budget
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/10" 10 "epic(x): P0 parent" "P0-blocker,epic" '' '{}'
mk_issue_json "$F/5" 5 "fix(child): inherited" "P2-moderate" '**Epic:** #10' '{}'
jq -s -c '.' "$F/10" "$F/5" > "$F/snap.json"
jq -s -c '.' "$F/10" > "$F/p0.json"
echo '[]' > "$F/empty.json"
mk_gh_epic "$D" "$F/snap.json" "$F/p0.json" "$F/empty.json" "$F/empty.json" 310
RF_LIMIT=12 rf "$D" refresh
[ "$RC" -eq 1 ] && ok "epic-budget: pass refuses TRANSIENT (rc=1)" || bad "epic-budget: rc=$RC — $OUT"
case "$OUT" in
  *"EPIC-INHERITANCE-SNAPSHOT BUDGET-SKIPPED"*) ok "epic-budget: refusal names the unaffordable snapshot (remaining=310 < reserve 300 + 25 pages)" ;;
  *) bad "epic-budget: budget refusal not named — $OUT" ;;
esac
[ ! -s "$D/o/candidates.txt" ] && ok "epic-budget: nothing queued without the snapshot" \
  || bad "epic-budget: candidates.txt is non-empty after a budget refusal"

# D3: failed snapshot read REFUSES (never ranks from a partial answer).
mk_case epic-snapshot-fail
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/10" 10 "epic(x): P0 parent" "P0-blocker,epic" '' '{}'
mk_issue_json "$F/5" 5 "fix(child): inherited" "P2-moderate" '**Epic:** #10' '{}'
jq -s -c '.' "$F/10" "$F/5" > "$F/snap.json"
jq -s -c '.' "$F/10" > "$F/p0.json"
echo '[]' > "$F/empty.json"
mk_gh_epic "$D" "$F/snap.json" "$F/p0.json" "$F/empty.json" "$F/empty.json"
python3 - "$D/bin/gh.body" <<'PYFIX'
import sys
p=sys.argv[1]
lines=open(p).read().splitlines()
guard='if [[ "$*" == *"/issues?"* && "$*" != *"labels="* ]]; then echo "gh: API rate limit exceeded (HTTP 403)" >&2; exit 1; fi'
out=[lines[0], guard] + lines[1:]
open(p,"w").write("\n".join(out)+"\n")
PYFIX
RF_LIMIT=12 rf "$D" refresh
[ "$RC" -eq 1 ] && ok "epic-snapshot-fail: pass refuses TRANSIENT (rc=1)" || bad "epic-snapshot-fail: rc=$RC — $OUT"
case "$OUT" in
  *"EPIC-INHERITANCE-SNAPSHOT FAILED"*) ok "epic-snapshot-fail: refusal names the failed snapshot" ;;
  *) bad "epic-snapshot-fail: failure not named — $OUT" ;;
esac
[ ! -s "$D/o/candidates.txt" ] && ok "epic-snapshot-fail: nothing queued from a failed snapshot" \
  || bad "epic-snapshot-fail: candidates.txt is non-empty"

# D4: an ordinary pass (no priority Epic, no clipped window) spends ZERO snapshot requests.
mk_case epic-no-scan
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/90" 90 "fix(p2): standalone P2" "P2-moderate" '' '{}'
mk_issue_json "$F/70" 70 "bug(p0): standalone P0" "P0-blocker" '' '{}'
jq -s -c '.' "$F/70" "$F/90" > "$F/snap.json"
jq -s -c '.' "$F/70" > "$F/p0.json"
jq -s -c '.' "$F/90" > "$F/p2.json"
echo '[]' > "$F/empty.json"
mk_gh_epic "$D" "$F/snap.json" "$F/p0.json" "$F/empty.json" "$F/p2.json"
RF_LIMIT=12 rf "$D" refresh
snap_calls="$(grep -E '/issues\?' "$D/bin/gh.argv" 2>/dev/null | grep -vc 'labels=' || true)"
[ "$RC" -eq 0 ] && [ "${snap_calls:-0}" -eq 0 ] \
  && ok "epic-no-scan: no Epic and no clip -> zero open-issue snapshot requests (three cheap tier windows only)" \
  || bad "epic-no-scan: rc=$RC non-label issue calls=$snap_calls — an ordinary pass paid for a snapshot it did not need"

# F: an unlabeled child that inherits P0 is an effective P0 for the product-floor EMERGENCY class too
#    (the label-only P0-blocker listing would report p0=0 and let the floor displace it).
mk_case epic-emergency
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/10" 10 "epic(core): P0 parent" "P0-blocker,epic" '' '{}'
mk_issue_json "$F/5" 5 "fix(child): P2 child before the edge appears" "P2-moderate" '' '{}'
mk_issue_json "$F/9" 9 "fix(product): P2 product row" "P2-moderate" '' '{}'
jq -s -c '.' "$F/10" "$F/5" "$F/9" > "$F/snap1.json"
jq -s -c '.' "$F/10" > "$F/p0.json"
jq -s -c '.' "$F/5" "$F/9" > "$F/p2.json"
echo '[]' > "$F/empty.json"
mk_gh_epic "$D" "$F/snap1.json" "$F/p0.json" "$F/empty.json" "$F/p2.json"
# Passes 1-2 settle checked.txt/candidates/pool-token; pass 3 (unchanged inputs) must actually SKIP.
RF_LIMIT=12 rf "$D" refresh; OUT1="$OUT"; RC1=$RC
RF_LIMIT=12 rf "$D" refresh; OUT2="$OUT"; RC2=$RC
STATE1="$(head -1 "$D/o/state/emergency-class" 2>/dev/null || true)"
RF_LIMIT=12 rf "$D" refresh; OUT3="$OUT"; RC3=$RC
# Pass 4: #5 gains its Epic edge. The queue BYTES and checked.txt are unchanged (5 9), so WITHOUT the
# sidecar in POOL_DIGEST this pass would SKIP and leave state/emergency-class stale at OK p0=0.
mk_issue_json "$F/5" 5 "fix(child): unlabeled effective-P0 child" "P2-moderate" '**Epic:** #10' '{}'
jq -s -c '.' "$F/10" "$F/5" "$F/9" > "$F/snap2.json"
mk_gh_epic "$D" "$F/snap2.json" "$F/p0.json" "$F/empty.json" "$F/p2.json"
RF_LIMIT=12 rf "$D" refresh
EM_P0="$(tr '\n' ' ' < "$D/o/candidates.emergency.txt" 2>/dev/null)"
EM_STATE="$(head -1 "$D/o/state/emergency-class" 2>/dev/null || true)"
case "$OUT3" in
  *"SKIPS the per-candidate pre-flight"*) SKIP3=1 ;;
  *) SKIP3=0 ;;
esac
[ "$RC" -eq 0 ] && [ "$RC1" -eq 0 ] && [ "$RC2" -eq 0 ] && [ "$RC3" -eq 0 ] && [ "$STATE1" = "OK p0=0" ] && [ "$SKIP3" -eq 1 ] && [ "$EM_P0" = "5 " ] && [ "$EM_STATE" = "OK p0=1" ] \
  && ok "epic-emergency: inherited unlabeled effective-P0 #5 reaches candidates.emergency.txt and state/emergency-class flips OK p0=0 -> OK p0=1 when the ONLY input change is the sidecar (pass 3 skipped)" \
  || bad "epic-emergency: rc=$RC/$RC1/$RC2/$RC3 state1='$STATE1' skip3=$SKIP3 emergency='$EM_P0' class='$EM_STATE' (want OK p0=0, skip3=1, '5 ', OK p0=1) — $OUT"
FE_SRC="$T/floor-emergency-src.sh"
awk '/^floor_emergency\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$LOOP" > "$FE_SRC"
if [ -s "$FE_SRC" ]; then
  # shellcheck disable=SC1090
  . "$FE_SRC"
  em_got="$(floor_emergency "$D/o" 1 2>/dev/null)"
  [ "$em_got" = "p0(#5)" ] \
    && ok "epic-emergency: floor_emergency stands the product floor down for the inherited effective-P0 child (p0(#5))" \
    || bad "epic-emergency: floor_emergency='$em_got' (want 'p0(#5)') — a P2 product row could be lifted ahead of an inherited P0"
else
  bad "epic-emergency: could not extract floor_emergency from orch-loop.sh"
fi

# G: a CLIPPED tier window alone triggers the complete open-issue snapshot (no Epic marker in the tier
#    window). Tier rows are 100 ordinary P0-blocker rows + rel=next (no epic marker), snapshot has the
#    epic+child; only the snapshot ranking contains inherited child #5.
mk_case epic-clip-trigger
mk_tool "$D/repo/.worktrees/dispatch-scout/tools/collision_preflight.py"
F="$D/fx"; mkdir -p "$F"
mk_issue_json "$F/10" 10 "epic(core): P0 parent only in snapshot" "P0-blocker,epic" '' '{}'
mk_issue_json "$F/5" 5 "fix(child): inherited from snapshot-only epic" "P2-moderate" '**Epic:** #10' '{}'
mk_issue_json "$F/70" 70 "bug(p0): standalone P0" "P0-blocker" '' '{}'
jq -s -c '.' "$F/10" "$F/5" "$F/70" > "$F/snap.json"
jq -nc '[range(600;700) | {number:.,title:"ordinary p0 work",labels:[{name:"P0-blocker"}],assignees:[]}]' > "$F/p0_tier.json"
echo '[]' > "$F/empty.json"
mk_gh_epic "$D" "$F/snap.json" "$F/p0_tier.json" "$F/empty.json" "$F/empty.json"
cat > "$D/bin/gh" <<'SH'
#!/bin/bash
d="$(cd "$(dirname "$0")" && pwd)"
if [ "$1" = api ] && [ "$2" = -i ]; then
  shift 2
  case " $* " in *" /issues?"*|*"/issues?"*) case "$*" in *labels=*) ;; *) printf '%s\n' "$*" >> "$d/snapcalls" ;; esac ;; esac
  out="$("$d/gh.body" api "$@" 2>/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] || exit "$rc"
  printf 'HTTP/2.0 200 OK\r\ncontent-type: application/json\r\n'
  case "$*" in *labels=P0-blocker*) printf 'link: <https://api.github.com/x?page=2>; rel="next"\r\n' ;; esac
  printf '\r\n%s\n' "$out"
  exit 0
fi
exec "$d/gh.body" "$@"
SH
chmod +x "$D/bin/gh"
: > "$D/bin/snapcalls"
RF_LIMIT=12 rf "$D" refresh
POOL_SEQ="$(tr '\n' ' ' < "$D/o/.pool" 2>/dev/null)"
SNAP_CALLS="$(wc -l < "$D/bin/snapcalls" 2>/dev/null | tr -d ' ' || true)"
[ "$RC" -eq 0 ] && [ "$POOL_SEQ" = "5 70 " ] && [ "${SNAP_CALLS:-0}" -ge 1 ] \
  && ok "epic-clip-trigger: clipped P0 tier window triggered the complete snapshot (calls=$SNAP_CALLS) and inherited #5 ranks in .pool (5 70)" \
  || bad "epic-clip-trigger: rc=$RC pool='$POOL_SEQ' snapshot_calls=$SNAP_CALLS (want '5 70 ' and >=1) — $OUT"

# E: product-floor interaction — floor_order (batch-of-one floor) preserves the inherited child in the
#    backlog and can lead it; an unrelated product row still leads when the floor picks it. This pins
#    that the floor reorders a SEVERITY-ordered queue containing inherited rows without inventing any.
FLOOR_SRC="$T/floor-order-src.sh"
awk '/^floor_order\(\) \{/{f=1} f{print} f&&/^\}/{exit}' "$LOOP" > "$FLOOR_SRC"
if [ -s "$FLOOR_SRC" ]; then
  # shellcheck disable=SC1090
  . "$FLOOR_SRC"
  printf '5\n' > "$T/pf-prod.txt"
  printf '70\n80\n5\n90\n' > "$T/pf-all.txt"
  got_order="$(floor_order 1 "$T/pf-prod.txt" "$T/pf-all.txt" | tr '\n' ' ')"
  [ "$got_order" = "5 70 80 90 " ] \
    && ok "epic-product-floor: floor_order batch-of-one lifts the inherited child #5 to the head while preserving the rest (5 70 80 90)" \
    || bad "epic-product-floor: floor_order= '$got_order' (want '5 70 80 90 ')"
else
  bad "epic-product-floor: could not extract floor_order from orch-loop.sh"
fi

echo "── Summary ───────────────────────────────────────────────────────"
echo "  PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || { echo "  ❌ FAILURES — fix and re-run"; exit 1; }
echo "  ✅ all checks passed"
exit 0
