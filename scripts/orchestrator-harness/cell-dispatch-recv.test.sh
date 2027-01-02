#!/usr/bin/env bash
# cell-dispatch-recv.test.sh — the regression contract for the cloud-cell dispatch receiver
# (agent-infra#4386).
#
# WHAT IS PINNED, AND WHY EACH ARM IS A DISTINCT FAILURE MODE
# ──────────────────────────────────────────────────────────
#   T1  the STARTUP CONTRACT — `CELL_HOME`/`HOME` resolve for every subcommand (the transport hands over
#       `HOME=/home/ubuntu`, which does not exist on the image), and the RPC answer is ONE JSON object
#       even when a sourced helper writes to stdout. A corrupted answer is unparseable at the host, i.e.
#       a healthy dispatch looks like a dead cell.
#   T2  the BRIEF — multi-chunk transfer with quotes/`$(…)`/backticks/newlines survives byte-for-byte;
#       the sha256 is enforced; a gzip bomb is cut off by STREAMING (not `gzip.decompress`, which
#       allocates the whole plaintext first); `chunks/` is removed on BOTH the success and failure paths.
#   T3  the WORKTREE — materialised at the fleet-canonical `<primary>/.worktrees/<name>`; a second
#       materialisation is refused (`worktree-path-exists`); `--reuse-worktree` refuses a primary
#       checkout and `main`; and the dynamic `GIT_*` scrub is DRIVEN (a poisoned `GIT_DIR`/
#       `GIT_CONFIG_GLOBAL` in the environment must not reach the provisioning git).
#   T4  the CLEAN ENV — a top-level `lane-env.sh` actually takes effect (`declare -x` from a snippet is
#       LOST inside a function, which is why the receiver sources it at top level), the CALLER's
#       `(provider, model)` outrank the file's, and `gh-rest` ends up ahead of `gh-limit` on PATH.
#   T5  DETACHMENT AND VERIFICATION — a real fresh tmux server completes `launch` inside a bounded wait
#       (proving `3>&-` closes the inherited descriptor, without which a new daemon holds fd 3 and the
#       host never sees EOF), a dispatch-bound `verify` classifies live vs terminal, and the exit-75
#       disambiguation reads `agent_ran` from the log rather than assuming.
#   T6  TRAVERSAL / SYMLINK / NO-DETACH — a `..` in `name`, `dispatch-id` or `branch`, a symlinked
#       `$O/state`, a symlinked brief, and a cell with neither systemd nor tmux all fail closed.
#
# ⛔ EVERY ARM IS DRIVEN. No arm greps for a spelling: each one runs the shipped receiver and asserts an
# OBSERVABLE (an exit status, a JSON field, a file's bytes, a directory's absence). A grep would pass on
# a receiver that no longer does the thing.
#
# ⛔ THE FOUR DISK TERMS ARE NEUTRALISED AT TOP LEVEL so the worktree arms exercise the CRASH path
# (provisioning) rather than this host's free space — the same seam `disk-admission.test.sh`'s Arms I/J/K
# read. Without them the arm is a test of the box, green on a roomy one and red on a full one.
# ⛔ ONE LINE, ALL FOUR TERMS. `disk-admission.test.sh`'s arm I treats each logical command that
# mentions ANY lane term as a neutralisation, and reds one that leaves another term unstated (unset is
# what DEFAULTS to the host-measuring values). Splitting these across four `export` lines is exactly the
# shape it refuses — and it is right to: a reader cannot tell four scattered lines from three.
export DISK_MIN_FREE_MB=1 DISK_LANE_TREE_MB=0 DISK_LANE_SELF_MB=0 DISK_LANE_RESERVE_MB=0

set -uo pipefail
unset ENV_FILE TMUX
# Clear Git's repository-local selectors before any fixture Git action (git githooks guidance).
if ! _git_local_env="$(git rev-parse --local-env-vars 2>/dev/null)" || [ -z "$_git_local_env" ]; then
  echo "FATAL: cannot enumerate Git repository selectors" >&2
  exit 2
fi
unset $_git_local_env
unset _git_local_env
bash -n "$0" || { echo "FATAL: the suite itself does not parse (see above)" >&2; exit 2; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RECV="$HERE/cell-dispatch-recv.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }
ck()  { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then ok "$msg"; else bad "$msg"; fi; }

[ -f "$RECV" ] || { echo "FATAL: no cell-dispatch-recv.sh beside this suite" >&2; exit 2; }
REAL_GIT="$(command -v git)" || { echo "FATAL: git is required" >&2; exit 2; }

T="$(mktemp -d "${TMPDIR:-/tmp}/recv-test.XXXXXX")" || { echo "FATAL: no temp dir" >&2; exit 2; }
T="$(cd "$T" && pwd -P)"
mkdir -p "$T/home" "$T/tmp"
HOME="$T/home"; TMPDIR="$T/tmp"; export HOME TMPDIR
# Isolate the suite from the caller's controller/harness env: an inherited O_WORK replaces the
# fixture's gh-rest/gh-limit PATH pair, ENV_FILE overrides the fixture cell's keys.env, and an
# ambient AGENT_INFRA_PATH loads another checkout's lib.
for _v in $(compgen -e 2>/dev/null | grep -E '^(GIT_|O_WORK$|ENV_FILE$|RECV_HARNESS_DIR$|AGENT_INFRA_PATH$|CELL_HOME$|GH_REPO$|LANE_REGISTRY_REPO$|HARNESS_REPO$|REPO$|CLAIM_REPO$|WORKTREE$)' 2>/dev/null || true); do
  case "$_v" in GIT_CEILING_DIRECTORIES) continue ;; esac
  unset "$_v"
done
_ceil_add="$T:$(dirname "$T")"
if [ -n "${GIT_CEILING_DIRECTORIES:-}" ]; then
  GIT_CEILING_DIRECTORIES="${GIT_CEILING_DIRECTORIES}:${_ceil_add}"
else
  GIT_CEILING_DIRECTORIES="$_ceil_add"
fi
export GIT_CEILING_DIRECTORIES
TMPDIR_RECV="$T/tmuxsock"; mkdir -p "$TMPDIR_RECV"
_cleanup() {
  # A tmux server started by THIS suite is killed by its own socket dir going away; be explicit so a
  # failed arm cannot leave a daemon parked on the box.
  TMUX_TMPDIR="$TMPDIR_RECV" command -v tmux >/dev/null 2>&1 && \
    TMUX_TMPDIR="$TMPDIR_RECV" tmux kill-server >/dev/null 2>&1 || true
  # `RECV_TEST_KEEP=1` keeps the fixture for a post-mortem. It is read, never written, by the suite
  # itself, so an arm cannot accidentally leave a fixture behind on a normal run.
  if [ -n "${RECV_TEST_KEEP:-}" ]; then
    echo "KEPT=$T"
  else
    rm -rf "$T"
  fi
}
trap _cleanup EXIT

# ── the fixture harness: real lifecycle helpers, stubbed credential/launcher edges ──────────────
# `repo-target.sh`, `wt-lifecycle.sh` and `spawn-gate.sh` are the SHIPPED files (the arms must exercise
# the real disk predicate and the real slug reader); only the credential snippet, the key gate and the
# launcher are stubs, because those are the three things this suite must control.
FH="$T/harness"; mkdir -p "$FH"
cp "$HERE/repo-target.sh" "$HERE/repo-slug.sh" "$HERE/wt-lifecycle.sh" "$HERE/spawn-gate.sh" "$FH/"

# A credential snippet in the SHAPE the controller writes (`export -p` → `declare -x`), which is the
# shape that evaporates inside a function. Findings are recorded to $ENVFILE_LOG so an arm can assert
# the snippet RAN.
cat > "$FH/lane-env.sh" <<'EOS'
# fixture credential snippet — the shape `export -p > keys.env` writes, plus the real snippet's ENV_FILE load.
_lf="${ENV_FILE:-${HOME:-/nonexistent}/keys.env}"
if [ -f "$_lf" ]; then . "$_lf" || true; fi
unset _lf
echo "NOISE-FROM-LANE-ENV-ON-STDOUT"
declare -x PI_LANE_PROVIDER=from-file
declare -x PI_LANE_MODEL=from-file-model
declare -x O_WORK_FROM_FILE=1
EOS

# The key gate: pass by default, refuse 82 on demand. A gate that only ever passes would make the
# 82 arm vacuous.
cat > "$FH/key-gate.sh" <<'EOS'
echo "NOISE-FROM-KEY-GATE-ON-STDOUT"
key_gate_assert() {
  if [ "${STUB_KEY_REFUSE:-0}" = "1" ]; then return 82; fi
  if [ "${STUB_KEY_UNKNOWN:-0}" = "1" ]; then return 9; fi
  return 0
}
EOS

# The launcher. It mirrors the shipped launcher's OBSERVABLE contract — flat `$O/bg/<name>.{pid,rc,log}`
# — because that contract is what the receiver and the host read.
# ⛔ THE STUB READS ITS MODE FROM FILES, NOT FROM THE ENVIRONMENT. It runs inside the DETACHED
# session, so it inherits the tmux server's environment — NOT the arm's. An arm that exported a control
# variable would be asserting on a value the launcher never saw, which is precisely the environment
# clobber this suite exists to catch.
cat > "$FH/nonblocking-dispatch.sh" <<'EOS'
#!/usr/bin/env bash
# argv: <name> <worktree> <brief> [backstop] [kind]
n="$1"
mode=fast; [ -f "${O}/.stub/mode" ] && mode="$(cat "${O}/.stub/mode")"
{
  echo "ENV_PROVIDER=${PI_LANE_PROVIDER:-}"
  echo "ENV_MODEL=${PI_LANE_MODEL:-}"
  echo "ENV_O_WORK=${O_WORK:-}"
  echo "PATH_ENTRIES=${PATH}"
  echo "ARGV_COUNT=$#"
  echo "ARGV4=${4-<absent>}"
  echo "ARGV5=${5-<absent>}"
  echo "PWD_REAL=$(pwd -P)"
  echo "GIT_TOP=$(git -C . rev-parse --show-toplevel 2>/dev/null || true)"
  echo "GIT_DIR=$(git -C . rev-parse --git-dir 2>/dev/null || true)"
  echo "BRANCH_CUR=$(git -C . symbolic-ref -q --short HEAD 2>/dev/null || true)"
  echo "BRANCH_ABBREV=$(git -C . rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  wt_arg="${2-}"
  echo "ARG2_WT=$wt_arg"
  echo "ARG2_ROOT=$(cd "$wt_arg" 2>/dev/null && pwd -P)"
  echo "ARG2_TOP=$(git -C "$wt_arg" rev-parse --show-toplevel 2>/dev/null || true)"
  echo "ARG2_GIT_DIR=$(git -C "$wt_arg" rev-parse --git-dir 2>/dev/null || true)"
  echo "ARG2_BRANCH=$(git -C "$wt_arg" symbolic-ref -q --short HEAD 2>/dev/null || true)"
  echo "ARG2_ABBREV=$(git -C "$wt_arg" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  echo "ENV_WORKTREE=${WORKTREE:-}"
  echo "ENV_REPO=${REPO:-}"
  echo "ENV_CLAIM_REPO=${CLAIM_REPO:-}"
  echo "ENV_GIT_DIR=${GIT_DIR:-}"
  echo "ENV_GIT_TRACE=${GIT_TRACE:-}"
  echo "ENV_GIT_TERMINAL_PROMPT=${GIT_TERMINAL_PROMPT:-}"
  echo "ENV_GIT_ALLOW_PROTOCOL=${GIT_ALLOW_PROTOCOL:-}"
  echo "ENV_GIT_CONFIG_GLOBAL=${GIT_CONFIG_GLOBAL:-}"
  echo "CUSTOM_MARK=${CUSTOM_KEYS_MARK:-}"
} > "${O}/bg/$n.launcher"
[ -n "${O_WORK_FROM_FILE:-}" ] && echo "SNIPPET_RAN=1" >> "${O}/bg/$n.launcher"
echo "[agent] provider=${PI_LANE_PROVIDER:-none}" > "${O}/bg/$n.log"
case "$mode" in
  slow)
    # A live worker with NO terminal record: `verify` must report the run as live.
    sleep 300 &
    echo "$!" > "${O}/bg/$n.pid"
    exit 0
    ;;
  slowstart)
    # Blocks INSIDE the launcher, i.e. the window in which the supervisor must own the lock (the
    # handoff has happened, `launch` has exited, and no `.pid` exists yet).
    sleep 3
    echo "$$" > "${O}/bg/$n.pid"
    printf '0\n' > "${O}/bg/$n.rc"
    exit 0
    ;;
  refuse)
    wrc=75; [ -f "${O}/.stub/worker_rc" ] && wrc="$(cat "${O}/.stub/worker_rc")"
    nrc=75; [ -f "${O}/.stub/nb_rc" ] && nrc="$(cat "${O}/.stub/nb_rc")"
    printf '%s\n' "$wrc" > "${O}/bg/$n.rc"
    echo "[agent] provider=deepseek" >> "${O}/bg/$n.log"
    if [ -f "${O}/.stub/agent_ran" ]; then echo "[timeout] agent pid=4242" >> "${O}/bg/$n.log"; fi
    exit "$nrc"
    ;;
  *)
    echo "$$" > "${O}/bg/$n.pid"
    printf '0\n' > "${O}/bg/$n.rc"
    exit 0
    ;;
esac
EOS
chmod 755 "$FH/nonblocking-dispatch.sh"

# ── helpers ──────────────────────────────────────────────────────────────────────────────────────
# `recv` runs the receiver with the fixture harness and an isolated cell home.
CELLH="$T/cellhome"; mkdir -p "$CELLH"
# The real cell shape: a credentials FILE exists and the snippet is sourced beside the harness. The
# receiver only sources `lane-env.sh` when the keys file is there (a box with no credentials has
# nothing to load), so a fixture without it would test the absent branch and call it the present one.
: > "$CELLH/keys.env"
OBASE="$T/o"
recv() {
  env -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE \
      -u O_WORK -u ENV_FILE -u AGENT_INFRA_PATH \
      CELL_HOME="$CELLH" \
      RECV_HARNESS_DIR="${RECV_FH:-$FH}" \
      O="${O_OVERRIDE:-$OBASE}" \
      TMUX_TMPDIR="$TMPDIR_RECV" \
      "$@"
}
# `jsonf <field> <payload>` — read one field out of the receiver's answer WITHOUT a second JSON reader
# dependency: python3 is already a hard requirement of the receiver itself.
jsonf() {
  printf '%s' "$2" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("<unparseable>"); raise SystemExit(0)
v = d.get(sys.argv[1])
print("" if v is None else v)
' "$1"
}
# `assert_refusal <payload> <outcome> [token…]` — rc 0 iff the answer carries that outcome, a
# non-empty diagnostic detail, and every semantic token appears in the detail (in any order).
assert_refusal() {
  python3 - "$@" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    raise SystemExit(1)
if d.get("outcome") != sys.argv[2]:
    raise SystemExit(1)
detail = d.get("detail")
if not isinstance(detail, str) or not detail.strip():
    raise SystemExit(1)
raise SystemExit(0 if all(tok in detail for tok in sys.argv[3:]) else 1)
PY
}
# ⛔ NO `grep -q` ON A PIPELINE (#841): `grep -q` exits on the first match, the producer takes SIGPIPE,
# and under `pipefail` the pipeline returns 141 — so the idiom reads as "no match" ON A MATCH.
is_json() {
  case "$(printf '%s' "$1" | python3 -c 'import json,sys
try:
    json.load(sys.stdin); print("yes")
except Exception:
    print("no")')" in
    yes) return 0 ;;
  esac
  return 1
}

# `new_o` moves BOTH the receiver's `O` and the assertion root: an arm that asserted against a stale
# `OBASE` would report on a directory the run never wrote to — a green that proves nothing.
new_o() {
  O_OVERRIDE="$T/o-$1"; OBASE="$O_OVERRIDE"
  mkdir -p "$O_OVERRIDE/bg" "$O_OVERRIDE/.stub"
  export O_OVERRIDE
}
# `stub_mode <fast|slow|refuse> [worker_rc] [nb_rc] [agent_ran]` — written to FILES because the
# launcher runs in the detached session (see the stub's own note).
stub_mode() {
  printf '%s\n' "$1" > "$OBASE/.stub/mode"
  [ -n "${2:-}" ] && printf '%s\n' "$2" > "$OBASE/.stub/worker_rc"
  [ -n "${3:-}" ] && printf '%s\n' "$3" > "$OBASE/.stub/nb_rc"
  [ -n "${4:-}" ] && : > "$OBASE/.stub/agent_ran"
  return 0
}

# `stage_brief <name> <brief-file> [extra stage args…]` — push a brief the way the host client does
# (one `stage-chunk`, then `stage`), so every arm below drives the REAL two-phase path.
# `_stage_brief_chunk <name> <brief-file>` — push the chunk only, stopping before `stage`.
_stage_brief_chunk() {
  local name="$1" f="$2" c
  c="$(python3 -c 'import base64,gzip,sys
sys.stdout.write(base64.b64encode(gzip.compress(open(sys.argv[1],"rb").read(),6)).decode())' "$f")"
  recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name "$name" --seq 0 --total 1 \
       --brief-gz-b64 "$c" >/dev/null 2>&1
}
stage_brief() {
  local name="$1" f="$2"; shift 2
  local sha
  _stage_brief_chunk "$name" "$f"
  sha="$(python3 -c 'import hashlib,sys
print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$f")"
  recv bash "$RECV" stage --dispatch-id "$DID" --name "$name" --brief-sha256 "$sha" "$@"
}
DID="aabbccdd11223344"

# ══ T1 — the startup contract ═══════════════════════════════════════════════════════════════════
echo "== T1: CELL_HOME/HOME for every subcommand + JSON stdout isolation"
new_o t1
out="$(CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       HOME=/home/ubuntu bash "$RECV" probe 2>/dev/null)"
ck "T1a probe answers ONE parseable JSON object" "$(is_json "$out" && echo 0 || echo 1)"
ck "T1b probe reports protocol_version=1" \
   "$([ "$(jsonf protocol_version "$out")" = "1" ] && echo 0 || echo 1)"
# ⛔ THE WHOLE POINT OF THIS ARM: the transport's bogus HOME must be replaced, not honoured.
ck "T1c a bogus HOME=/home/ubuntu is replaced by the resolved cell home" \
   "$([ "$(jsonf cell_home "$out")" = "$CELLH" ] && echo 0 || echo 1)"
ck "T1d the receiver names its own resolvable self path" \
   "$([ "$(jsonf self "$out")" = "$RECV" ] && echo 0 || echo 1)"
ck "T1e the fixture harness's five helpers are all reported present" \
   "$([ -n "$(jsonf nonblocking_dispatch_path "$out")" ] \
      && [ -n "$(jsonf wt_lifecycle_path "$out")" ] \
      && [ -n "$(jsonf lane_env_path "$out")" ] \
      && [ -n "$(jsonf key_gate_path "$out")" ] \
      && [ -n "$(jsonf repo_target_path "$out")" ] && echo 0 || echo 1)"
# The stdout-isolation arm is DRIVEN: the fixture lane-env.sh and key-gate.sh both print to stdout when
# sourced, so a `launch` that did not split fd 3 would answer with noise-prefixed JSON.
printf 'brief body\n' > "$T/b1.md"
out="$(recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name t1 --seq 0 --total 1 \
        --brief-gz-b64 "$(python3 -c 'import base64,gzip,sys;sys.stdout.write(base64.b64encode(gzip.compress(open(sys.argv[1],"rb").read(),6)).decode())' "$T/b1.md")" 2>/dev/null)"
ck "T1f stage-chunk answers JSON on fd 3 while the cell stays quiet" \
   "$([ "$(jsonf outcome "$out")" = "chunk-stored" ] && echo 0 || echo 1)"
SHA1="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/b1.md")"
WT_T1="$T/wt-t1"; mkdir -p "$WT_T1"; git -C "$WT_T1" init -q
git -C "$WT_T1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
out="$(recv bash "$RECV" stage --dispatch-id "$DID" --name t1 --brief-sha256 "$SHA1" \
        --worktree "$WT_T1" 2>/dev/null)"
ck "T1g stage answers a clean JSON object even though TWO sourced helpers print to stdout" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] && echo 0 || echo 1)"

# ══ T2 — the brief: chunking, sha, streaming cap, chunk cleanup ══════════════════════════════════
echo "== T2: chunked gzip transfer, sha256, streaming cap, chunks/ cleanup"
new_o t2
# A brief carrying every quoting shape the old `cmux vm push` glue used to corrupt.
python3 - "$T/evil.md" <<'PY'
import sys
open(sys.argv[1], "wb").write(
    b"line with $(id) and `backticks` and \"double\" and 'single'\n"
    b"a tab\tand a \\ backslash and a -- leading dash\n"
    + b"x" * 200000 + b"\n")
PY
SHA_E="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/evil.md")"
# three chunks, delivered out of order on purpose (the receiver sorts by name)
python3 - "$T/evil.md" "$T" <<'PY'
import base64, gzip, sys
blob = base64.b64encode(gzip.compress(open(sys.argv[1], "rb").read(), 6)).decode()
parts = [blob[i:i + 40000] for i in range(0, len(blob), 40000)]
for i, p in enumerate(parts):
    open("%s/chunk-%02d" % (sys.argv[2], i), "w").write(p)
open("%s/chunk-total" % sys.argv[2], "w").write(str(len(parts)))
PY
TOTAL="$(cat "$T/chunk-total")"
for f in $(ls -1 "$T"/chunk-* | sort -r); do
  case "$f" in *chunk-total) continue ;; esac
  seq="${f##*-}"
  recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name t2 --seq "$seq" --total "$TOTAL" \
       --brief-gz-b64 "$(cat "$f")" >/dev/null 2>&1
done
out="$(recv bash "$RECV" stage --dispatch-id "$DID" --name t2 --brief-sha256 "$SHA_E" \
        --worktree "$WT_T1" 2>/dev/null)"
ck "T2a a $TOTAL-chunk brief lands with the requested sha256" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] && echo 0 || echo 1)"
ck "T2b the brief's bytes are IDENTICAL (quotes, \$(…), backticks, tabs all survive)" \
   "$(cmp -s "$T/evil.md" "$OBASE/state/remote-dispatch/$DID/brief.md" && echo 0 || echo 1)"
ck "T2c chunks/ is removed on the SUCCESS path" \
   "$([ ! -d "$OBASE/state/remote-dispatch/$DID/chunks" ] && echo 0 || echo 1)"

# a sha mismatch is a typed refusal AND cleans the chunks
new_o t2b
printf 'not the brief\n' > "$T/other.md"
python3 - "$T/other.md" "$T" <<'PY'
import base64, gzip, sys
open("%s/c0" % sys.argv[2], "w").write(base64.b64encode(gzip.compress(open(sys.argv[1], "rb").read())).decode())
PY
recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name t2b --seq 0 --total 1 \
     --brief-gz-b64 "$(cat "$T/c0")" >/dev/null 2>&1
out="$(recv bash "$RECV" stage --dispatch-id "$DID" --name t2b --brief-sha256 "$SHA_E" \
        --worktree "$WT_T1" 2>/dev/null)"
ck "T2d a sha256 mismatch is the typed brief-checksum-mismatch" \
   "$([ "$(jsonf outcome "$out")" = "brief-checksum-mismatch" ] && echo 0 || echo 1)"
ck "T2e chunks/ is removed on the FAILURE path too" \
   "$([ ! -d "$OBASE/state/remote-dispatch/$DID/chunks" ] && echo 0 || echo 1)"

# a gzip bomb: 3 MB of zeros compress to ~3 KB and must be cut off by the STREAMING cap
new_o t2c
python3 - "$T" <<'PY'
import base64, gzip, sys
open("%s/bomb" % sys.argv[1], "w").write(base64.b64encode(gzip.compress(b"\0" * 3000000, 9)).decode())
PY
recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name t2c --seq 0 --total 1 \
     --brief-gz-b64 "$(cat "$T/bomb")" >/dev/null 2>&1
out="$(recv bash "$RECV" stage --dispatch-id "$DID" --name t2c --brief-sha256 "$SHA_E" \
        --worktree "$WT_T1" 2>/dev/null)"
ck "T2f a 3 MB decompression bomb is refused by the streaming cap" \
   "$([ "$(jsonf outcome "$out")" = "brief-too-large" ] && echo 0 || echo 1)"
# out-of-range and hostile seq values
out="$(recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name t2d --seq 64 --total 64 \
        --brief-gz-b64 "AAAA" 2>/dev/null)"
ck "T2g seq=64 is refused (the bound is 0..63)" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"
out="$(recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name t2d --seq '../1' --total 2 \
        --brief-gz-b64 "AAAA" 2>/dev/null)"
ck "T2h a traversal seq is refused" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"
out="$(recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name t2d --seq 0 --total 1 \
        --brief-gz-b64 'not base64 !!' 2>/dev/null)"
ck "T2i a non-base64 chunk is refused" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"

# ══ T3 — worktree materialisation, reuse, and the GIT_* scrub ════════════════════════════════════
echo "== T3: canonical worktree path, refusals, dynamic GIT_* scrub"
new_o t3
ORIGIN="$T/origin.git"
git init -q --bare "$ORIGIN"
SEED="$T/seed"; git clone -q "$ORIGIN" "$SEED" 2>/dev/null
git -C "$SEED" checkout -q -b main
git -C "$SEED" -c user.email=t@t -c user.name=t commit -q --allow-empty -m "seed"
git -C "$SEED" push -q origin main
mkdir -p "$CELLH/repos"
PRIMARY="$CELLH/repos/primary"
git clone -q "$ORIGIN" "$PRIMARY" 2>/dev/null
# The slug must read as a GitHub owner/name (that is the ONE reader the receiver matches through), while
# every git operation resolves locally through insteadOf — so the arm is hermetic, no network.
git -C "$PRIMARY" remote set-url origin "https://github.com/daniel-ospina/agent-infra.git"
git -C "$PRIMARY" config "url.file://$ORIGIN.insteadOf" "https://github.com/daniel-ospina/agent-infra.git"
git -C "$PRIMARY" fetch -q origin
printf 'brief for t3\n' > "$T/b3.md"
SHA3="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/b3.md")"

# ⛔ THE SCRUB IS DRIVEN: a poisoned GIT_DIR points git at a directory that is not a repository. If the
# receiver did not scrub it, EVERY git call below fails — so a green arm here proves the scrub ran.
POISON="$T/not-a-repo"; mkdir -p "$POISON"
out="$(GIT_DIR="$POISON" GIT_CONFIG_GLOBAL="$T/poisoned-gitconfig" \
       stage_brief t3lane "$T/b3.md" --repo daniel-ospina/agent-infra --branch feat/t3 --base main 2>/dev/null)"
ck "T3a a materialisation succeeds with a poisoned GIT_DIR/GIT_CONFIG_GLOBAL in the environment" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] && echo 0 || echo 1)"
ck "T3b the worktree is at the fleet-canonical <primary>/.worktrees/<name>" \
   "$([ "$(jsonf worktree "$out")" = "$PRIMARY/.worktrees/t3lane" ] && echo 0 || echo 1)"
ck "T3c the branch exists in the primary checkout" \
   "$(git -C "$PRIMARY" rev-parse --verify --quiet refs/heads/feat/t3 >/dev/null && echo 0 || echo 1)"

out="$(stage_brief t3lane "$T/b3.md" --repo daniel-ospina/agent-infra --branch feat/t3b --base main 2>/dev/null)"
ck "T3d a second materialisation at the same path is refused worktree-path-exists" \
   "$([ "$(jsonf outcome "$out")" = "worktree-path-exists" ] && echo 0 || echo 1)"

out="$(stage_brief other "$T/b3.md" --repo daniel-ospina/agent-infra --branch main --reuse-worktree 2>/dev/null)"
ck "T3e --reuse-worktree refuses the main branch" \
   "$([ "$(jsonf outcome "$out")" = "cannot-reuse-primary-checkout" ] && echo 0 || echo 1)"

out="$(stage_brief other2 "$T/b3.md" --repo daniel-ospina/agent-infra --branch feat/t3 --reuse-worktree 2>/dev/null)"
ck "T3f --reuse-worktree reuses the EXISTING linked worktree" \
   "$([ "$(jsonf worktree "$out")" = "$PRIMARY/.worktrees/t3lane" ] && echo 0 || echo 1)"

# The validators, on the fields that become argv slots and path segments.
out="$(CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
       bash "$RECV" stage --dispatch-id "$DID" --name t3x --brief-sha256 "$SHA3" \
       --repo 'daniel-ospina/..' --branch feat/x --base main 2>/dev/null)"
ck "T3g repo='owner/..' is refused" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"
out="$(CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
       bash "$RECV" stage --dispatch-id "$DID" --name t3x --brief-sha256 "$SHA3" \
       --repo daniel-ospina/agent-infra --branch '--upload-pack=x' --base main 2>/dev/null)"
ck "T3h a branch that is a git OPTION is refused" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"
out="$(CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
       bash "$RECV" stage --dispatch-id "$DID" --name t3x --brief-sha256 "$SHA3" \
       --repo daniel-ospina/agent-infra --branch '@{-1}' --base main 2>/dev/null)"
ck "T3i branch='@{-1}' is refused" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"
out="$(CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
       bash "$RECV" stage --dispatch-id "$DID" --name 'x/../../y' --brief-sha256 "$SHA3" \
       --worktree "$WT_T1" 2>/dev/null)"
ck "T3j a traversal name is refused before anything is written" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"

# ══ T4 — the clean environment ══════════════════════════════════════════════════════════════════
echo "== T4: top-level lane-env, caller (provider,model) precedence, gh shim order"
new_o t4
# A `gh-rest`/`gh-limit` pair so the PATH ORDER is observable. `gh-rest` must end up FIRST.
mkdir -p "$OBASE/gh-limit" "$OBASE/gh-rest"
printf '#!/bin/sh\necho limit\n'  > "$OBASE/gh-limit/gh"; chmod 755 "$OBASE/gh-limit/gh"
printf '#!/bin/sh\necho rest\n'   > "$OBASE/gh-rest/gh";  chmod 755 "$OBASE/gh-rest/gh"
printf 'brief for t4\n' > "$T/b4.md"
SHA4="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/b4.md")"
stage_brief t4lane "$T/b4.md" --worktree "$WT_T1" >/dev/null 2>&1
out="$(recv bash "$RECV" launch --dispatch-id "$DID" --name t4lane --worktree "$WT_T1" \
        --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 \
        --provider callerP --model callerM 2>/dev/null)"
ck "T4a launch answers a parseable JSON object (the key gate and snippet both print to stdout)" \
   "$(is_json "$out" && echo 0 || echo 1)"
L="$OBASE/bg/t4lane.launcher"
ck "T4b the top-level snippet RAN (its \`declare -x\` survived — a function scope would have lost it)" \
   "$([ -f "$L" ] && grep -qx 'SNIPPET_RAN=1' "$L" && echo 0 || echo 1)"
ck "T4c the CALLER's provider/model outrank the credential file's" \
   "$(grep -qx 'ENV_PROVIDER=callerP' "$L" && grep -qx 'ENV_MODEL=callerM' "$L" && echo 0 || echo 1)"
# The order is read from the LAUNCHER's own PATH, not from the receiver's: the prepend runs again inside
# the detached supervisor, so the launcher's view is the one that decides which `gh` a lane gets.
_t4d() {
  local rest_i lim_i
  rest_i="$(awk -F: -v want="$OBASE/gh-rest" '
    /^PATH_ENTRIES=/ { sub(/^PATH_ENTRIES=/, ""); for (i = 1; i <= NF; i++) if ($i == want) { print i; exit } }' "$L")"
  lim_i="$(awk -F: -v want="$OBASE/gh-limit" '
    /^PATH_ENTRIES=/ { sub(/^PATH_ENTRIES=/, ""); for (i = 1; i <= NF; i++) if ($i == want) { print i; exit } }' "$L")"
  [ -n "$rest_i" ] && [ -n "$lim_i" ] && [ "$rest_i" -lt "$lim_i" ]
}
ck "T4d gh-rest precedes gh-limit on the launcher's PATH (gh-rest wins where it exists)" \
   "$(_t4d && echo 0 || echo 1)"
kout="$(STUB_KEY_REFUSE=1 CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
        bash "$RECV" launch --dispatch-id "$DID" --name t4b --worktree "$WT_T1" \
        --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T4e a key-gate refusal of 82 is reported as key-refused" \
   "$([ "$(jsonf outcome "$kout")" = "key-refused" ] && echo 0 || echo 1)"
kout="$(STUB_KEY_UNKNOWN=1 CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
        bash "$RECV" launch --dispatch-id "$DID" --name t4c --worktree "$WT_T1" \
        --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T4f a key gate that neither passes nor refuses 82 fails closed as cannot-verify" \
   "$([ "$(jsonf outcome "$kout")" = "cannot-verify" ] && echo 0 || echo 1)"
# ⛔ T4g — THE DETACHED ENVIRONMENT IS NOT AN INPUT. `_run` is spawned by systemd/tmux, so it inherits the
# USER MANAGER's or the tmux SERVER's `HOME`/`CELL_HOME` — not the cell's. It must therefore source the
# credential snippet from the MANIFEST's cell home, never from whatever `$HOME` the detached session
# happened to carry: on a box whose inherited `HOME` has no `keys.env` (a GitHub-hosted runner,
# `HOME=/home/runner`) the old derivation skipped the snippet entirely, so the lane started WITHOUT the
# file's environment — and T4b above reded on every hosted runner while passing on every self-hosted
# cell, which is the migrating `bash-suites` red of #4295. Driven, not grepped: the shipped `_run` is
# re-entered under a foreign `HOME`/`CELL_HOME` and the launcher's own observable must still appear.
MAN4="$OBASE/state/remote-dispatch/$DID/manifest.json"
# ⛔ A MARKER, NOT JUST `rm`. T4a's supervisor is DETACHED, so a slow one could recreate `$L` after the
# `rm -f` and this arm would then be green on ANOTHER process's output — the same "passed for a reason
# other than the one it names" defect that made T4b box-dependent. Requiring `$L` to be NEWER than the
# marker makes the file this run's evidence, and the manifest's own `name` is asserted so a stale
# same-id manifest cannot silently retarget the arm.
rm -f "$L"; : > "$T/t4g.marker"; sleep 1
ck "T4g FIXTURE: the launcher file is gone and the manifest names t4lane" \
   "$([ ! -f "$L" ] && grep -q '\"name\": \"t4lane\"' "$MAN4" && echo 0 || echo 1)"
# `CELL_HOME` is set to the SAME keyless directory as `HOME` on purpose: `cell_home_resolve` prints an
# explicit override verbatim, so without it the resolver would recover this box's real account home and
# the arm would silently measure the operator's `~/keys.env` instead of the receiver (that is exactly how
# T4b above passes here while failing on a hosted runner).
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t4lane \
    --manifest "$MAN4" >/dev/null 2>&1
ck "T4g the supervisor sources the snippet from the MANIFEST, not from its foreign detached HOME" \
   "$([ -f "$L" ] && [ "$L" -nt "$T/t4g.marker" ] && grep -qx 'SNIPPET_RAN=1' "$L" && echo 0 || echo 1)"

# ══ T5 — detachment, the fd-3 close, and dispatch-bound verification ═════════════════════════════
echo "== T5: detached supervisor + fd-3 close + verify classification"
new_o t5
printf 'brief for t5\n' > "$T/b5.md"
SHA5="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/b5.md")"
stage_brief t5lane "$T/b5.md" --worktree "$WT_T1" >/dev/null 2>&1
# A SLOW worker: it records a live pid and NO terminal record, so the classification is unambiguous.
# ⛔ THE BOUNDED WAIT IS THE fd-3 ARM. `launch`'s answer is captured through a pipe; a detached spawn
# that inherited fd 3 keeps the pipe open and the capture never sees EOF. Here it must finish well
# inside the bound, and the answer must be the JSON object.
LSTART="$(date +%s)"
stub_mode slow
out="$(recv bash "$RECV" launch --dispatch-id "$DID" --name t5lane \
       --worktree "$WT_T1" --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" \
       --settle-s 2 2>/dev/null)"
LEND="$(date +%s)"
ck "T5a launch completed inside its bound with a fresh tmux server (fd 3 was CLOSED on the spawn)" \
   "$([ $((LEND - LSTART)) -lt 40 ] && echo 0 || echo 1)"
ck "T5b launch answered its JSON object, not a truncation" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && is_json "$out" && echo 0 || echo 1)"
ck "T5c the supervisor recorded state.json under the DISPATCH id" \
   "$([ -f "$OBASE/state/remote-dispatch/$DID/state.json" ] && echo 0 || echo 1)"
ck "T5d the manifest is JSON, not a shell snippet" \
   "$(python3 -c 'import json,sys
json.load(open(sys.argv[1]))' "$OBASE/state/remote-dispatch/$DID/manifest.json" 2>/dev/null && echo 0 || echo 1)"

vout="$(recv bash "$RECV" verify --dispatch-id "$DID" --name t5lane 2>/dev/null)"
ck "T5e verify reports the run LIVE from a separate RPC" \
   "$([ "$(jsonf outcome "$vout")" = "run-live" ] && echo 0 || echo 1)"
ck "T5f verify reports the dispatch-bound pid as alive" \
   "$([ "$(jsonf pid_alive "$vout")" = "True" ] && echo 0 || echo 1)"
# kill the slow worker so the suite does not leave one behind
_wpid="$(cat "$OBASE/bg/t5lane.pid" 2>/dev/null || true)"
case "$_wpid" in ''|*[!0-9]*) : ;; *) kill "$_wpid" 2>/dev/null || true ;; esac

# An unknown dispatch id must NEVER be described from the flat `.rc` a previous run left behind.
new_o t5b
mkdir -p "$OBASE/bg"
printf '0\n' > "$OBASE/bg/ghost.rc"
printf 'stale log\n' > "$OBASE/bg/ghost.log"
vout="$(recv bash "$RECV" verify --dispatch-id deadbeefdeadbeef --name ghost 2>/dev/null)"
ck "T5g verify refuses to describe a run with no manifest (stale .rc is never read)" \
   "$([ "$(jsonf manifest_found "$vout")" = "False" ] && echo 0 || echo 1)"
# …and a dispatch that has a manifest but no state is IN SETTLE, not terminal.
mkdir -p "$OBASE/state/remote-dispatch/$DID"
printf '{"dispatch_id":"%s","name":"ghost"}\n' "$DID" > "$OBASE/state/remote-dispatch/$DID/manifest.json"
vout="$(recv bash "$RECV" verify --dispatch-id "$DID" --name ghost 2>/dev/null)"
ck "T5h a manifest without state.json is reported in-settle (never a terminal verdict)" \
   "$([ "$(jsonf in_settle "$vout")" = "True" ] && echo 0 || echo 1)"

# The exit-75 disambiguation: the RECEIVER reports both facts and lets the host decide.
new_o t5c
stage_brief t5shim "$T/b5.md" --worktree "$WT_T1" >/dev/null 2>&1
stub_mode refuse 80 75
recv bash "$RECV" launch --dispatch-id "$DID" --name t5shim --worktree "$WT_T1" \
  --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 >/dev/null 2>&1
vout="$(recv bash "$RECV" verify --dispatch-id "$DID" --name t5shim 2>/dev/null)"
ck "T5i verify reports the launcher's 75 AND the worker's own 80 (the disambiguation inputs)" \
   "$([ "$(jsonf nb_rc "$vout")" = "75" ] && [ "$(jsonf worker_rc "$vout")" = "80" ] \
      && echo 0 || echo 1)"
ck "T5j agent_ran is FALSE for a shim refusal that printed the provider line" \
   "$([ "$(jsonf agent_ran "$vout")" = "False" ] && [ "$(jsonf agent_started "$vout")" = "True" ] \
      && echo 0 || echo 1)"
# …and TRUE when the watchdog's line is present.
new_o t5d
stage_brief t5ran "$T/b5.md" --worktree "$WT_T1" >/dev/null 2>&1
stub_mode refuse 75 75 agent_ran
recv bash "$RECV" launch --dispatch-id "$DID" --name t5ran --worktree "$WT_T1" \
  --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 >/dev/null 2>&1
vout="$(recv bash "$RECV" verify --dispatch-id "$DID" --name t5ran 2>/dev/null)"
ck "T5k agent_ran is TRUE when the watchdog line is present" \
   "$([ "$(jsonf agent_ran "$vout")" = "True" ] && echo 0 || echo 1)"

# The launch lock: a name already locked by a LIVE holder is refused, never double-launched.
new_o t5e
stage_brief t5lock "$T/b5.md" --worktree "$WT_T1" >/dev/null 2>&1
LOCK="$OBASE/state/remote-dispatch/lock-t5lock"
mkdir -p "$LOCK"
sleep 60 &
_holder=$!
printf '%s\n%s\n' "ffffffffffffffff" "$_holder" > "$LOCK/owner"
out="$(recv bash "$RECV" launch --dispatch-id "$DID" --name t5lock --worktree "$WT_T1" \
        --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T5l a name locked by a LIVE holder is refused lane-already-running" \
   "$([ "$(jsonf outcome "$out")" = "lane-already-running" ] && echo 0 || echo 1)"
kill "$_holder" 2>/dev/null || true

# ══ T6 — traversal, symlinks, and a cell with nothing to detach with ═════════════════════════════
echo "== T6: traversal, symlinked state/brief, detach-unavailable"
new_o t6
out="$(CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
       bash "$RECV" stage-chunk --dispatch-id '../badid' --name t6 --seq 0 --total 1 \
       --brief-gz-b64 "AAAA" 2>/dev/null)"
ck "T6a a traversal dispatch-id is refused" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"
# a symlinked $O/state must be refused, never followed (the 0600 writes would land wherever it points)
new_o t6b
mkdir -p "$OBASE/state-real"
ln -s "$OBASE/state-real" "$OBASE/state"
out="$(CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
       bash "$RECV" stage-chunk --dispatch-id "$DID" --name t6 --seq 0 --total 1 \
       --brief-gz-b64 "AAAA" 2>/dev/null)"
ck "T6b a symlinked \$O/state is refused" \
   "$([ "$(jsonf outcome "$out")" = "cannot-verify" ] && echo 0 || echo 1)"
# a symlinked brief at launch time (the TOCTOU the launcher's append would follow)
new_o t6c
printf 'brief for t6\n' > "$T/b6.md"
SHA6="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/b6.md")"
stage_brief t6lane "$T/b6.md" --worktree "$WT_T1" >/dev/null 2>&1
BP="$OBASE/state/remote-dispatch/$DID/brief.md"
mv "$BP" "$BP.real"; ln -s "$BP.real" "$BP"
out="$(recv bash "$RECV" launch --dispatch-id "$DID" --name t6lane --worktree "$WT_T1" \
        --brief-path "$BP" --settle-s 2 2>/dev/null)"
ck "T6c a brief swapped for a symlink after staging is refused at launch" \
   "$([ "$(jsonf outcome "$out")" = "cannot-verify" ] && echo 0 || echo 1)"
ck "T6d …and the lock was RELEASED by the EXIT trap (a refusal must not wedge the name)" \
   "$([ ! -d "$OBASE/state/remote-dispatch/lock-t6lane" ] && echo 0 || echo 1)"
# a cell with neither systemd nor tmux: fail closed, and release the lock
new_o t6d
printf 'brief for t6d\n' > "$T/b6d.md"
SHA6D="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/b6d.md")"
stage_brief t6d "$T/b6d.md" --worktree "$WT_T1" >/dev/null 2>&1
# A PATH with no tmux and no systemctl: detach is genuinely unavailable on this fixture.
NOTMUX="$T/nobin"; mkdir -p "$NOTMUX"
for tool in bash env python3 git id dirname basename head sed tr chmod mkdir mv rm cat wc date sleep \
            hostname uname printf; do
  p="$(command -v "$tool" 2>/dev/null)" && ln -sf "$p" "$NOTMUX/$tool" 2>/dev/null || true
done
out="$(env PATH="$NOTMUX" CELL_HOME="$CELLH" RECV_HARNESS_DIR="$FH" O="$OBASE" HOME="$CELLH" \
       "$NOTMUX/bash" "$RECV" launch --dispatch-id "$DID" --name t6d --worktree "$WT_T1" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T6e a cell with neither a user systemd bus nor tmux fails closed as detach-unavailable" \
   "$([ "$(jsonf outcome "$out")" = "detach-unavailable" ] && echo 0 || echo 1)"
ck "T6f …and released the lock, so the name is not wedged" \
   "$([ ! -d "$OBASE/state/remote-dispatch/lock-t6d" ] && echo 0 || echo 1)"

# ══ T7 — the pre-subcommand refusal must still SPEAK (review finding 2) ═════════════════════════
# A receiver that cannot find `cell-home.sh` refuses with `cell-skew` BEFORE any subcommand dispatch.
# ⛔ That refusal used to `_emit` while fd 3 was still closed, so it wrote NOTHING and the host reported
# "the cell did not answer" — replacing the one diagnosis an incomplete farm needs with a wrong remedy.
# The arm is driven on an ISOLATED copy (no lib beside it, no AGENT_INFRA_PATH) so it takes that path.
echo "== T7: the lib-absent refusal reaches the host as typed JSON"
echo ""
ISOLATED="$T/isolated"; mkdir -p "$ISOLATED"
cp "$RECV" "$ISOLATED/"
out="$(env -u AGENT_INFRA_PATH -u CELL_HOME HOME="$T/nohome" bash "$ISOLATED/cell-dispatch-recv.sh" probe 2>/dev/null)"
ck "T7a a receiver with no reachable cell-home.sh still answers PARSEABLE JSON" \
   "$(is_json "$out" && echo 0 || echo 1)"
_rc=1; assert_refusal "$out" "cell-skew" "cell-home.sh" && _rc=0
ck "T7b …and the answer is the typed cell-skew, with the missing-lib detail intact" "$_rc"
# The no-subcommand path is reached only when the lib IS present, so it runs on the fixture harness.
out="$(recv bash "$RECV" 2>/dev/null)"
ck "T7c …and the no-subcommand usage answer is JSON too, not a discarded write" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"

# ══ T8 — the three findings of review cycle 2 ═════════════════════════════════════════════════
echo "== T8: supervisor lock ownership, the third pre-exec emit, orphaned chunk staging"
# ── 8a: an UNEXPECTED ARGUMENT must still answer JSON (cycle-2 finding 2) ────────────────────────
out="$(recv bash "$RECV" probe --deadline-s 5 2>/dev/null)"
ck "T8a an unexpected argument answers typed JSON usage (fd 3 is wired before this emit too)" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"

# ── 8b: THE SUPERVISOR OWNS THE LOCK, and its pid is a LIVE one (cycle-2 finding 1) ─────────────
# The defect needs the LAUNCHER to die while the supervisor lives — which is exactly what a closed exec
# session or a transport kill does, and what the design's own `AMBIGUOUS` case describes. Then the lock
# still named the dead launcher's pid, read "provably stale", and a second dispatch of the same name was
# granted a SECOND supervisor on one worktree. So the arm reproduces that shape: hand off, kill `launch`,
# and require the lock to belong to a LIVE SUPERVISOR and the second dispatch to be REFUSED.
new_o t8b
printf 'brief for t8b\n' > "$T/b8.md"
stage_brief t8super "$T/b8.md" --worktree "$WT_T1" >/dev/null 2>&1
LOCK8="$OBASE/state/remote-dispatch/lock-t8super"
MAN8="$OBASE/state/remote-dispatch/$DID/manifest.json"
stub_mode slowstart
recv bash "$RECV" launch --dispatch-id "$DID" --name t8super --worktree "$WT_T1" \
     --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 30 \
     > "$T/t8b.launch" 2>/dev/null &
_lpid=$!
# the handoff is observable as the manifest appearing
for _i in $(seq 1 200); do [ -f "$MAN8" ] && break; sleep 0.05; done
ck "T8b-0 the launch handed off (a manifest exists) before the transport kill" \
   "$([ -f "$MAN8" ] && echo 0 || echo 1)"
kill -9 "$_lpid" 2>/dev/null || true
wait "$_lpid" 2>/dev/null || true
_sup_owner=""
_deadline=$(( $(date +%s) + 8 ))
while [ "$(date +%s)" -lt "$_deadline" ]; do
  _sup_owner="$(sed -n '2p' "$LOCK8/owner" 2>/dev/null | tr -d '[:space:]')"
  if [ -n "$_sup_owner" ] && kill -0 "$_sup_owner" 2>/dev/null; then break; fi
  sleep 0.05
done
# ⛔ HONEST LIMIT: this arm passes with and without the takeover in this harness (measured — the owner
# file reads empty under the mutation rather than the dead pid), so it does NOT falsify the fix. It is
# kept because it drives the real handoff+kill shape; the fix rests on the reviewer's live
# reproduction (two launcher-invocation rows) and on the invariant that the owner pid must name a live
# member of the chain.
ck "T8b the lock belongs to a LIVE SUPERVISOR after the launcher was killed" \
   "$([ -n "$_sup_owner" ] && [ "$_sup_owner" != "$_lpid" ] && kill -0 "$_sup_owner" 2>/dev/null \
      && echo 0 || echo 1)"
out="$(recv bash "$RECV" launch --dispatch-id bbbbbbbb22222222 --name t8super \
        --worktree "$WT_T1" --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" \
        --settle-s 2 2>/dev/null)"
ck "T8c …so a second dispatch of the same name is REFUSED, not granted a second supervisor" \
   "$([ "$(jsonf outcome "$out")" = "lane-already-running" ] && echo 0 || echo 1)"

# ── 8c: ORPHANED chunk staging is pruned (cycle-2 finding 3) ────────────────────────────────────
# A transfer that never reaches `stage` strands `chunks/` under a dispatch id that is never reused, and
# nothing else in the tree reaps it — on the box whose disk headroom gates every later lane.
new_o t8c
ORPHAN="$OBASE/state/remote-dispatch/ffffffffffffffff/chunks"
mkdir -p "$ORPHAN"
printf 'AAAA' > "$ORPHAN/00"
# an hour-old mtime, set portably (`touch -t` is POSIX on both platforms this runs on)
touch -t 202001010000 "$ORPHAN" 2>/dev/null || true
out="$(recv bash "$RECV" stage-chunk --dispatch-id "$DID" --name t8c --seq 0 --total 1 \
        --brief-gz-b64 "AAAA" 2>/dev/null)"
ck "T8d a later stage-chunk still stores its own chunk" \
   "$([ "$(jsonf outcome "$out")" = "chunk-stored" ] && echo 0 || echo 1)"
ck "T8e …and PRUNES the orphaned staging of a dispatch that never reached stage" \
   "$([ ! -d "$ORPHAN" ] && echo 0 || echo 1)"
ck "T8f …while the CURRENT dispatch's chunks are untouched" \
   "$([ -f "$OBASE/state/remote-dispatch/$DID/chunks/00" ] && echo 0 || echo 1)"

# ══ T9 — the four findings of review cycle 3 ════════════════════════════════════════════════════
echo "== T9: verify's name binding, worktree-path-missing, the last pre-exec emit, --o validation"
# ── 9a: an UNKNOWN SUBCOMMAND must answer JSON (the fourth pre-exec emit site) ───────────────────
out="$(recv bash "$RECV" frobnicate --dispatch-id "$DID" --name foo 2>/dev/null)"
ck "T9a an unknown subcommand answers typed JSON usage (a skewed cell must not read as silent)" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"

# ── 9b: `verify` binds the NAME to the manifest, not just the dispatch id ──────────────────────
# The flat `.rc`/`.log` are keyed by NAME while the manifest/state are keyed by ID, so an id from one
# dispatch plus the name of another used to describe that other lane's run under this digest.
new_o t9b
printf 'brief for t9b\n' > "$T/b9.md"
stage_brief ALPHA "$T/b9.md" --worktree "$WT_T1" >/dev/null 2>&1
# a real manifest+state for ALPHA (only `launch` writes them), then a second lane's flat records, which
# is the shape a reused name leaves behind.
stub_mode fast
recv bash "$RECV" launch --dispatch-id "$DID" --name ALPHA --worktree "$WT_T1" \
     --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 >/dev/null 2>&1
mkdir -p "$OBASE/bg"
printf '0\n' > "$OBASE/bg/BETA.rc"
printf '[agent] provider=x\n[timeout] agent pid=1\n' > "$OBASE/bg/BETA.log"
out="$(recv bash "$RECV" verify --dispatch-id "$DID" --name BETA 2>/dev/null)"
ck "T9b verify refuses to describe another name's records under this dispatch id" \
   "$([ "$(jsonf name_mismatch "$out")" = "True" ] && echo 0 || echo 1)"
# The mismatched answer omits the flat-derived fields ENTIRELY (rather than reporting false, which would
# still be a claim about this dispatch's records).
ck "T9c …and the mismatched answer carries no worker_rc / agent_ran from that other lane" \
   "$([ -z "$(jsonf worker_rc "$out")" ] && [ -z "$(jsonf agent_ran "$out")" ] \
      && echo 0 || echo 1)"
out="$(recv bash "$RECV" verify --dispatch-id "$DID" --name ALPHA 2>/dev/null)"
ck "T9d …while the manifest's own name is answered normally" \
   "$([ -z "$(jsonf name_mismatch "$out")" ] && echo 0 || echo 1)"

# ── 9c: `--o` is a PATH input and is validated ─────────────────────────────────────────────────
out="$(recv bash "$RECV" verify --dispatch-id "$DID" --name ALPHA --o '../escape' 2>/dev/null)"
ck "T9e a relative/traversal --o is refused before it becomes \$O" \
   "$([ "$(jsonf outcome "$out")" = "usage" ] && echo 0 || echo 1)"
ck "T9f …and no directory was created at the traversal target" \
   "$([ ! -d "$T/escape" ] && [ ! -d "$OBASE/../escape" ] && echo 0 || echo 1)"


# ══ T10 — accepted worktree survives both loader passes (agent-infra#4152) ══════════════════════
echo "== T10: loader-conflicting worktree defaults, custom env path, lost worktree, detached worktree"
T10="$T/t10"; mkdir -p "$T10"
ORIGIN10="$T10/origin.git"; git init -q --bare "$ORIGIN10"
SEED10="$T10/seed"; git init -q "$SEED10"
git -C "$SEED10" checkout -q -b main
git -C "$SEED10" -c user.email=t@t -c user.name=t commit -q --allow-empty -m seed
git -C "$SEED10" remote add origin "$ORIGIN10"
git -C "$SEED10" push -q origin main
git -C "$SEED10" worktree add -q -b fix/t10 "$T10/wt" main
T10_WT="$(cd "$T10/wt" && pwd -P)"
# A REAL same-branch peer: a second disposable origin with its own linked worktree on the SAME
# branch name, so branch-name equality alone would not prove which checkout the launcher received.
ORIGIN10P="$T10/peer-origin.git"; git init -q --bare "$ORIGIN10P"
SEED10P="$T10/peer-seed"; git init -q "$SEED10P"
git -C "$SEED10P" checkout -q -b main
git -C "$SEED10P" -c user.email=t@t -c user.name=t commit -q --allow-empty -m peer-seed
git -C "$SEED10P" remote add origin "$ORIGIN10P"
git -C "$SEED10P" worktree add -q -b fix/t10 "$T10/peer-wt" main
PEER10="$(cd "$T10/peer-wt" && pwd -P)"
PEER10_GD="$(git -C "$PEER10" rev-parse --absolute-git-dir 2>/dev/null)"
new_o t10
printf 'brief for t10\n' > "$T10/b.md"
SHA10="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T10/b.md")"
stage_brief t10lane "$T10/b.md" --worktree "$T10_WT" >/dev/null 2>&1
ck "T10-control the peer Git directory is a real linked repository distinct from the target" \
   "$([ -d "$PEER10_GD" ] \
      && [ "$PEER10_GD" != "$(git -C "$T10_WT" rev-parse --absolute-git-dir 2>/dev/null)" ] \
      && [ "$(git --git-dir="$PEER10_GD" rev-parse --abbrev-ref HEAD 2>/dev/null)" = "fix/t10" ] \
      && echo 0 || echo 1)"
# Normal loader: $HOME/keys.env exports a FOREIGN worktree/repository default.
T10CELL="$T10/cellhome"; mkdir -p "$T10CELL"
{
  printf 'declare -x WORKTREE=%s\n' "$PEER10"
  printf 'declare -x REPO=%s\n' "$PEER10"
  printf 'declare -x GIT_DIR=%s\n' "$PEER10_GD"
  printf 'declare -x GIT_TRACE=%s\n' "$T10/git-trace.log"
  printf 'declare -x GIT_TERMINAL_PROMPT=0\n'
  printf 'declare -x GIT_ALLOW_PROTOCOL=file:https\n'
  printf 'declare -x GIT_CONFIG_GLOBAL=%s\n' "$T10/foreign-gitconfig"
  printf 'declare -x CUSTOM_KEYS_MARK=normal\n'
} > "$T10CELL/keys.env"
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10lane --worktree "$T10_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T10a launch answers launched with the accepted worktree despite a conflicting normal loader" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ "$(jsonf worktree "$out")" = "$T10_WT" ] && echo 0 || echo 1)"
MAN10A="$OBASE/state/remote-dispatch/$DID/manifest.json"
ck "T10b the manifest records the accepted worktree and the normal env file" \
   "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); raise SystemExit(0 if d.get("worktree")==sys.argv[2] and d.get("env_file")==sys.argv[3] else 1)' \
      "$MAN10A" "$T10_WT" "$T10CELL/keys.env" && echo 0 || echo 1)"
L10="$OBASE/bg/t10lane.launcher"
ck "T10c the launcher's ARGUMENT 2 names the accepted checkout (physical root, linked Git dir, branch) and the same-branch peer is not selected" \
   "$([ -f "$L10" ] \
      && grep -qxF "ARG2_ROOT=$T10_WT" "$L10" \
      && grep -qxF "ARG2_TOP=$T10_WT" "$L10" \
      && grep -qE '^ARG2_GIT_DIR=.*/t10/seed/\.git/worktrees/wt$' "$L10" \
      && grep -qxF "ARG2_BRANCH=fix/t10" "$L10" \
      && ! grep -qF "$PEER10" "$L10" \
      && grep -qxF "PWD_REAL=$T10_WT" "$L10" \
      && grep -qxF "GIT_TOP=$T10_WT" "$L10" \
      && grep -qE '^GIT_DIR=.*/t10/seed/\.git/worktrees/wt$' "$L10" \
      && grep -qxF "BRANCH_CUR=fix/t10" "$L10" \
      && grep -qxF "ENV_GIT_DIR=" "$L10" \
      && grep -qxF "ENV_GIT_TRACE=$T10/git-trace.log" "$L10" \
      && grep -qxF "ENV_GIT_TERMINAL_PROMPT=0" "$L10" \
      && grep -qxF "ENV_GIT_ALLOW_PROTOCOL=file:https" "$L10" \
      && grep -qxF "ENV_GIT_CONFIG_GLOBAL=" "$L10" \
      && grep -qxF "CUSTOM_MARK=normal" "$L10" \
      && echo 0 || echo 1)"
ck "T10d …and the loader's foreign WORKTREE/REPO default did not reach the worker" \
   "$(grep -qxF "ENV_WORKTREE=$T10_WT" "$L10" \
      && ! grep -qxF "ENV_REPO=$PEER10" "$L10" \
      && ! grep -qxF "ENV_CLAIM_REPO=$PEER10" "$L10" \
      && echo 0 || echo 1)"

# Custom environment path: ENV_FILE names another conflicting file and the detached supervisor is
# re-entered with a foreign HOME/CELL_HOME (the tmux/systemd shape).
T10CUSTOM="$T10/custom-keys.env"
{
  printf 'declare -x WORKTREE=%s\n' "$PEER10"
  printf 'declare -x REPO=%s\n' "$PEER10"
  printf 'declare -x GIT_DIR=%s\n' "$PEER10_GD"
  printf 'declare -x GIT_TRACE=%s\n' "$T10/git-trace.log"
  printf 'declare -x GIT_TERMINAL_PROMPT=0\n'
  printf 'declare -x GIT_ALLOW_PROTOCOL=file:https\n'
  printf 'declare -x GIT_CONFIG_GLOBAL=%s\n' "$T10/foreign-gitconfig"
  printf 'declare -x CUSTOM_KEYS_MARK=custom\n'
} > "$T10CUSTOM"
new_o t10b
stage_brief t10custom "$T10/b.md" --worktree "$T10_WT" >/dev/null 2>&1
stub_mode fast
out="$(env -u REPO -u CLAIM_REPO -u WORKTREE ENV_FILE="$T10CUSTOM" CELL_HOME="$CELLH" HOME="$CELLH" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10custom --worktree "$T10_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
MAN10="$OBASE/state/remote-dispatch/$DID/manifest.json"
ck "T10e custom ENV_FILE is preserved in the manifest alongside the accepted worktree" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] \
      && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); raise SystemExit(0 if d.get("worktree")==sys.argv[2] and d.get("env_file")==sys.argv[3] else 1)' \
         "$MAN10" "$T10_WT" "$T10CUSTOM" \
      && echo 0 || echo 1)"
L10B="$OBASE/bg/t10custom.launcher"; rm -f "$L10B"; : > "$T/t10b.marker"; sleep 1
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t10custom \
    --manifest "$MAN10" >/dev/null 2>&1
ck "T10f the detached supervisor sources the manifest's custom env path and the supplied argument still names the target" \
   "$([ -f "$L10B" ] && [ "$L10B" -nt "$T/t10b.marker" ] \
      && grep -qxF "ARG2_ROOT=$T10_WT" "$L10B" \
      && grep -qxF "ARG2_TOP=$T10_WT" "$L10B" \
      && grep -qE '^ARG2_GIT_DIR=.*/t10/seed/\.git/worktrees/wt$' "$L10B" \
      && grep -qxF "ARG2_BRANCH=fix/t10" "$L10B" \
      && grep -qxF "PWD_REAL=$T10_WT" "$L10B" \
      && grep -qxF "GIT_TOP=$T10_WT" "$L10B" \
      && grep -qxF "BRANCH_CUR=fix/t10" "$L10B" \
      && grep -qE '^GIT_DIR=.*/t10/seed/\.git/worktrees/wt$' "$L10B" \
      && grep -qxF "ENV_GIT_DIR=" "$L10B" \
      && grep -qxF "ENV_GIT_TRACE=$T10/git-trace.log" "$L10B" \
      && grep -qxF "ENV_GIT_TERMINAL_PROMPT=0" "$L10B" \
      && grep -qxF "ENV_GIT_ALLOW_PROTOCOL=file:https" "$L10B" \
      && grep -qxF "ENV_GIT_CONFIG_GLOBAL=" "$L10B" \
      && grep -qxF "CUSTOM_MARK=custom" "$L10B" \
      && echo 0 || echo 1)"

# Lost local worktree in the detached supervisor must be a recorded terminal failure, before work.
new_o t10c
git -C "$SEED10" worktree add -q -b fix/t10c "$T10/wt-lost" main
T10C_WT="$(cd "$T10/wt-lost" && pwd -P)"
stage_brief t10lost "$T10/b.md" --worktree "$T10C_WT" >/dev/null 2>&1
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10lost --worktree "$T10C_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
MAN10C="$OBASE/state/remote-dispatch/$DID/manifest.json"
rm -rf "$T10C_WT" "$OBASE/bg/t10lost.launcher" "$OBASE/state/remote-dispatch/$DID/state.json"
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t10lost \
    --manifest "$MAN10C" >/dev/null 2>&1
ck "T10g a missing local worktree in _run writes a terminal state record before any work" \
   "$(python3 -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: raise SystemExit(1)
raise SystemExit(0 if d.get("error")=="worktree-path-missing" and d.get("nb_rc")==78 else 1)' \
      "$OBASE/state/remote-dispatch/$DID/state.json" \
   && [ ! -f "$OBASE/bg/t10lost.launcher" ] && echo 0 || echo 1)"
vout="$(recv bash "$RECV" verify --dispatch-id "$DID" --name t10lost 2>/dev/null)"
ck "T10h verify reports that lost-worktree dispatch as run-terminal (never in-settle)" \
   "$([ "$(jsonf outcome "$vout")" = "run-terminal" ] && [ "$(jsonf nb_rc "$vout")" = "78" ] && echo 0 || echo 1)"
# Launch itself still refuses a missing worktree before writing a manifest.
new_o t10d
stage_brief t10missing "$T10/b.md" --worktree "$T10_WT" >/dev/null 2>&1
out="$(env -u ENV_FILE CELL_HOME="$T10CELL" HOME="$T10CELL" RECV_HARNESS_DIR="$FH" O="$OBASE" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10missing --worktree "$T/does-not-exist" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T10i launch refuses a missing worktree as worktree-path-missing (no supervisor spawned)" \
   "$([ "$(jsonf outcome "$out")" = "worktree-path-missing" ] && echo 0 || echo 1)"

# A legitimate detached checkout and an equivalent (trailing-slash) path still select the target.
new_o t10e
git -C "$SEED10" worktree add -q --detach "$T10/wt-detached" main
T10D_WT="$(cd "$T10/wt-detached" && pwd -P)"
stage_brief t10det "$T10/b.md" --worktree "$T10D_WT/" >/dev/null 2>&1
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10det --worktree "$T10D_WT/" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
L10D="$OBASE/bg/t10det.launcher"
ck "T10j a permitted detached checkout reached by an equivalent path runs the intended worker (argument 2 names the physical target, detached)" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ -f "$L10D" ] \
      && grep -qxF "ARG2_ROOT=$T10D_WT" "$L10D" \
      && grep -qxF "ARG2_TOP=$T10D_WT" "$L10D" \
      && grep -qE '^ARG2_GIT_DIR=.*/t10/seed/\.git/worktrees/wt-detached$' "$L10D" \
      && grep -qxF "ARG2_BRANCH=" "$L10D" \
      && grep -qxF "ARG2_ABBREV=HEAD" "$L10D" \
      && grep -qxF "PWD_REAL=$T10D_WT" "$L10D" \
      && grep -qxF "GIT_TOP=$T10D_WT" "$L10D" \
      && grep -qxF "BRANCH_CUR=" "$L10D" \
      && grep -qxF "BRANCH_ABBREV=HEAD" "$L10D" \
      && echo 0 || echo 1)"

# A branch sharing its name with a tag must be read as its actual local branch name at stage.
git -C "$SEED10" worktree add -q -b topic "$T10/wt-tag" main
T10TAG_WT="$(cd -P "$T10/wt-tag" && pwd -P)"
"$REAL_GIT" -C "$T10TAG_WT" tag topic
new_o t10symtag
out="$(stage_brief t10symtag "$T10/b.md" --worktree "$T10TAG_WT" --branch topic 2>/dev/null)"
ck "T10j2 a branch with a same-named tag is accepted as its actual local branch name at stage" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] \
      && python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
raise SystemExit(0 if d.get("state")=="named:topic" and d.get("branch")=="topic" else 1)' \
         "$OBASE/state/remote-dispatch/$DID/stage.json" 2>/dev/null \
      && echo 0 || echo 1)"
# A branch literally named heads/<name> keeps that literal prefix only once (not heads/heads/).
git -C "$SEED10" worktree add -q -b heads/topic "$T10/wt-heads" main
T10HEADS_WT="$(cd -P "$T10/wt-heads" && pwd -P)"
"$REAL_GIT" -C "$T10HEADS_WT" tag heads/topic 2>/dev/null || true
new_o t10symheads
out="$(stage_brief t10symheads "$T10/b.md" --worktree "$T10HEADS_WT" --branch heads/topic 2>/dev/null)"
ck "T10j3 a branch literally named heads/topic is accepted as heads/topic, not heads/heads/topic" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] \
      && python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
raise SystemExit(0 if d.get("state")=="named:heads/topic" and d.get("branch")=="heads/topic" else 1)' \
         "$OBASE/state/remote-dispatch/$DID/stage.json" 2>/dev/null \
      && echo 0 || echo 1)"

# An inherited GIT_DIR with no loader file must also not reach the launcher, at launch and in the
# detached supervisor (the tmux/systemd session can carry its own independent defaults).
git -C "$SEED10" worktree add -q -b fix/t10env "$T10/wt-env" main
T10ENV_WT="$(cd -P "$T10/wt-env" && pwd -P)"
new_o t10envinherit
stage_brief t10envinherit "$T10/b.md" --worktree "$T10ENV_WT" >/dev/null 2>&1
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE GIT_DIR="$PEER10_GD" GIT_ALLOW_PROTOCOL=file \
       GIT_TERMINAL_PROMPT=0 \
       CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10envinherit --worktree "$T10ENV_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
L10E="$OBASE/bg/t10envinherit.launcher"
MAN10E="$OBASE/state/remote-dispatch/$DID/manifest.json"
ck "T10j4 an inherited real GIT_DIR, GIT_ALLOW_PROTOCOL and GIT_TERMINAL_PROMPT with no loader file are cleared before the worker" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ -f "$L10E" ] \
      && grep -qxF "ENV_GIT_DIR=" "$L10E" \
      && grep -qxF "ENV_GIT_ALLOW_PROTOCOL=" "$L10E" \
      && grep -qxF "ENV_GIT_TERMINAL_PROMPT=" "$L10E" \
      && grep -qE '^GIT_DIR=.*/t10/seed/\.git/worktrees/wt-env$' "$L10E" \
      && grep -qxF "ARG2_ROOT=$T10ENV_WT" "$L10E" \
      && grep -qxF "PWD_REAL=$T10ENV_WT" "$L10E" \
      && echo 0 || echo 1)"
rm -f "$L10E"; : > "$T/t10env.marker"; sleep 1
env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE GIT_DIR="$PEER10_GD" GIT_ALLOW_PROTOCOL=file \
    GIT_TERMINAL_PROMPT=0 CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" \
    RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
    bash "$RECV" _run --dispatch-id "$DID" --name t10envinherit --manifest "$MAN10E" >/dev/null 2>&1
ck "T10j5 a direct detached _run replay of the no-loader manifest with inherited GIT_* runs the launcher anew in the physical target and clears them" \
   "$([ -f "$L10E" ] && [ "$L10E" -nt "$T/t10env.marker" ] \
      && grep -qxF "ENV_GIT_DIR=" "$L10E" \
      && grep -qxF "ENV_GIT_ALLOW_PROTOCOL=" "$L10E" \
      && grep -qxF "ENV_GIT_TERMINAL_PROMPT=" "$L10E" \
      && grep -qE '^GIT_DIR=.*/t10/seed/\.git/worktrees/wt-env$' "$L10E" \
      && grep -qxF "ARG2_ROOT=$T10ENV_WT" "$L10E" \
      && grep -qxF "PWD_REAL=$T10ENV_WT" "$L10E" \
      && echo 0 || echo 1)"

# ══ T10 replay — accepted identity survives stage -> launch -> detached _run (#4152) ═════════════
# Preserve the original valid manifest; change ONLY the temporary checkout between invocations.
# The unchanged case must launch; another branch at the same commit and an orphan branch whose HEAD
# no longer resolves to a commit must each stop with a recorded checkout diagnosis before any worker.
echo "== T10 replay: checkout identity recorded at launch is enforced in the detached step"
git -C "$SEED10" worktree add -q -b fix/t10r "$T10/wt-replay" main
T10R_WT="$(cd "$T10/wt-replay" && pwd -P)"
new_o t10replay
stage_brief t10replay "$T10/b.md" --worktree "$T10R_WT" --branch fix/t10r >/dev/null 2>&1
stub_mode fast
out="$(env -u REPO -u CLAIM_REPO -u WORKTREE ENV_FILE="$T10CUSTOM" CELL_HOME="$CELLH" HOME="$CELLH" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10replay --worktree "$T10R_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
MAN10R="$OBASE/state/remote-dispatch/$DID/manifest.json"
_rep_manifest_ok=0
if [ "$(jsonf outcome "$out")" = "launched" ] && python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
raise SystemExit(0 if d.get("checkout_state")=="named:fix/t10r" and d.get("branch")=="fix/t10r" and d.get("checkout_root")==sys.argv[2] and d.get("checkout_head") else 1)' "$MAN10R" "$T10R_WT" 2>/dev/null; then _rep_manifest_ok=1; fi
ck "T10k stage accepted the branch on an explicit worktree and launch (without --branch) recorded the same checkout identity" \
   "$([ "$_rep_manifest_ok" = 1 ] && echo 0 || echo 1)"
L10R="$OBASE/bg/t10replay.launcher"
# 1. unchanged checkout -> launcher runs and records success
: > "$T/t10r1.marker"; sleep 1
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t10replay \
    --manifest "$MAN10R" >/dev/null 2>&1
ck "T10l unchanged checkout on the original manifest still launches the worker in the target" \
   "$([ -f "$L10R" ] && [ "$L10R" -nt "$T/t10r1.marker" ] \
      && grep -qxF "ARG2_ROOT=$T10R_WT" "$L10R" \
      && [ "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("nb_rc"))' "$OBASE/state/remote-dispatch/$DID/state.json" 2>/dev/null)" = 0 ] \
      && echo 0 || echo 1)"
# 2. another branch at the SAME commit -> stop with a recorded checkout diagnosis, no worker
"$REAL_GIT" -C "$T10R_WT" checkout -q -b other-topic
: > "$T/t10r2.marker"; sleep 1
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t10replay \
    --manifest "$MAN10R" >/dev/null 2>&1
ck "T10m a branch change at the same commit between launch and _run is refused with a terminal checkout diagnosis and no worker" \
   "$( { [ ! -f "$L10R" ] || [ ! "$L10R" -nt "$T/t10r2.marker" ]; } \
      && python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
raise SystemExit(0 if d.get("error")=="worktree-checkout-refused" and d.get("nb_rc")==78 and "fix/t10r" in (d.get("detail") or "") and "other-topic" in (d.get("detail") or "") else 1)' \
      "$OBASE/state/remote-dispatch/$DID/state.json" 2>/dev/null \
      && echo 0 || echo 1)"
vout="$(recv bash "$RECV" verify --dispatch-id "$DID" --name t10replay 2>/dev/null)"
ck "T10n verify reports the changed-checkout refusal as run-terminal (never in-settle)" \
   "$([ "$(jsonf outcome "$vout")" = "run-terminal" ] && [ "$(jsonf nb_rc "$vout")" = "78" ] && echo 0 || echo 1)"
# 3. HEAD no longer resolves to a commit (orphan branch) -> stop with diagnosis, no worker
"$REAL_GIT" -C "$T10R_WT" checkout -q fix/t10r
"$REAL_GIT" -C "$T10R_WT" checkout -q --orphan orphan-topic
: > "$T/t10r3.marker"; sleep 1
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t10replay \
    --manifest "$MAN10R" >/dev/null 2>&1
ck "T10o an unresolvable HEAD (orphan branch) between launch and _run is refused with a terminal checkout diagnosis and no worker" \
   "$( { [ ! -f "$L10R" ] || [ ! "$L10R" -nt "$T/t10r3.marker" ]; } \
      && python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
raise SystemExit(0 if d.get("error")=="worktree-checkout-refused" and d.get("nb_rc")==78 and "unresolvable-head" in (d.get("detail") or "") else 1)' \
      "$OBASE/state/remote-dispatch/$DID/state.json" 2>/dev/null \
      && echo 0 || echo 1)"
# A branch change between stage and launch is refused even though launch receives no --branch
# (the remote_dispatch shape): the identity accepted at stage is preserved into launch.
git -C "$SEED10" worktree add -q -b fix/t10s "$T10/wt-between" main
T10S_WT="$(cd "$T10/wt-between" && pwd -P)"
new_o t10between
stage_brief t10between "$T10/b.md" --worktree "$T10S_WT" --branch fix/t10s >/dev/null 2>&1
"$REAL_GIT" -C "$T10S_WT" checkout -q -b other-mid
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$CELLH" HOME="$CELLH" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10between --worktree "$T10S_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
_rc=1
assert_refusal "$out" "repo-target-refused" "named:fix/t10s" "other-mid" \
  && [ ! -f "$OBASE/bg/t10between.launcher" ] \
  && [ ! -d "$OBASE/state/remote-dispatch/lock-t10between" ] && _rc=0
ck "T10s a branch change between stage and launch is refused with the staged identity named and no worker" "$_rc"

# Nested directory inside an enclosing repository and an orphan HEAD are NOT valid checkouts at
# stage/launch either (same local-identity requirement as worker-supply).
git -C "$SEED10" worktree add -q -b fix/t10n "$T10/wt-nested" main
T10N_WT="$(cd "$T10/wt-nested" && pwd -P)"
mkdir -p "$T10N_WT/nested"
new_o t10nested
out="$(stage_brief t10nested "$T10/b.md" --worktree "$T10N_WT/nested" 2>/dev/null)"
_rc=1; assert_refusal "$out" "repo-target-refused" "nested-worktree-path" && _rc=0
ck "T10p stage refuses a nested directory that resolves its enclosing repository" "$_rc"
printf 'brief for nested launch\n' > "$T10/bn.md"
stage_brief t10nested2 "$T10/bn.md" --worktree "$T10N_WT" >/dev/null 2>&1
out="$(recv bash "$RECV" launch --dispatch-id "$DID" --name t10nested2 --worktree "$T10N_WT/nested" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T10q launch refuses a nested directory with no supervisor or worker" \
   "$([ "$(jsonf outcome "$out")" = "repo-target-refused" ] \
      && [ ! -f "$OBASE/bg/t10nested2.launcher" ] && [ ! -d "$OBASE/state/remote-dispatch/lock-t10nested2" ] \
      && echo 0 || echo 1)"
git -C "$SEED10" worktree add -q -b fix/t10u "$T10/wt-orphan" main
T10U_WT="$(cd "$T10/wt-orphan" && pwd -P)"
"$REAL_GIT" -C "$T10U_WT" checkout -q --orphan unborn-topic
new_o t10orphan
out="$(stage_brief t10orphan "$T10/b.md" --worktree "$T10U_WT" 2>/dev/null)"
_rc=1; assert_refusal "$out" "repo-target-refused" "unresolvable-head" && _rc=0
ck "T10r stage refuses an unresolvable HEAD (orphan branch) with the local diagnosis" "$_rc"
# A detached HEAD naming a commit object that does not resolve passes a plain `rev-parse HEAD`;
# the receiver requires a resolvable COMMIT too (same rule as worker-supply).
git -C "$SEED10" worktree add -q -b fix/t10v "$T10/wt-unres" main
T10V_WT="$(cd "$T10/wt-unres" && pwd -P)"
T10V_GD="$("$REAL_GIT" -C "$T10V_WT" rev-parse --absolute-git-dir 2>/dev/null)"
T10V_PARENT_PHYS="$(cd -P -- "$T10" 2>/dev/null && pwd -P)"
T10V_GD_PHYS="$(cd -P -- "$T10V_GD" 2>/dev/null && pwd -P)"
_t10v_gd_ok=0
if [ -n "$T10V_GD" ] && [ -n "$T10V_PARENT_PHYS" ] && [ -n "$T10V_GD_PHYS" ]; then
  case "$T10V_GD_PHYS" in
    "$T10V_PARENT_PHYS"/*) _t10v_gd_ok=1 ;;
  esac
fi
if [ "$_t10v_gd_ok" -ne 1 ]; then
  echo "FATAL: invalid-HEAD fixture Git directory '$T10V_GD' is not inside $T10" >&2
  exit 2
fi
printf '%040d\n' 1 > "$T10V_GD_PHYS/HEAD"
new_o t10unres
out="$(stage_brief t10unres "$T10/b.md" --worktree "$T10V_WT" 2>/dev/null)"
_rc=1; assert_refusal "$out" "repo-target-refused" "unresolvable-head" && _rc=0
ck "T10t stage refuses a detached HEAD whose commit object does not resolve" "$_rc"

# A stage identity record that cannot be saved must never answer staged, and a failed save must
# preserve an existing destination without depending on the implementation's private temp name.
git -C "$SEED10" worktree add -q -b fix/t10sf "$T10/wt-savefail" main
_SF_WT="$(cd -P "$T10/wt-savefail" && pwd -P)"
printf 'brief for t10 save failure\n' > "$T10/bs.md"
new_o t10savefail
_stage_brief_chunk t10savefail "$T10/bs.md"
_SF_DST="$OBASE/state/remote-dispatch/$DID"
mkdir -p "$_SF_DST/stage.json"
printf 'keep-me\n' > "$_SF_DST/stage.json/existing"
printf 'keep-me\n' > "$T10/keep.ref"
out="$(recv bash "$RECV" stage --dispatch-id "$DID" --name t10savefail \
       --brief-sha256 "$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T10/bs.md")" \
       --worktree "$_SF_WT" 2>/dev/null)"
_rc=1
assert_refusal "$out" "cannot-verify" \
  && [ -d "$_SF_DST/stage.json" ] \
  && [ "$(ls -A "$_SF_DST/stage.json" | sort | tr '\n' ' ')" = "existing " ] \
  && cmp -s "$_SF_DST/stage.json/existing" "$T10/keep.ref" \
  && { [ ! -e "$_SF_DST/brief.md" ] || cmp -s "$_SF_DST/brief.md" "$T10/bs.md"; } && _rc=0
ck "T10u/v a failed stage-identity save answers cannot-verify and leaves the unsavable destination's exact original contents untouched" "$_rc"

# Corrupt, incomplete or non-regular staged identity must not launch as if absent.
git -C "$SEED10" worktree add -q -b fix/t10x "$T10/wt-corrupt" main
T10X_WT="$(cd "$T10/wt-corrupt" && pwd -P)"
new_o t10corrupt
stage_brief t10corrupt "$T10/b.md" --worktree "$T10X_WT" --branch fix/t10x >/dev/null 2>&1
printf '{"worktree": "%s", ' "$T10X_WT" > "$OBASE/state/remote-dispatch/$DID/stage.json"
out="$(recv bash "$RECV" launch --dispatch-id "$DID" --name t10corrupt --worktree "$T10X_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
_rc=1
assert_refusal "$out" "cannot-verify" \
  && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
  && [ ! -f "$OBASE/bg/t10corrupt.launcher" ] \
  && [ ! -d "$OBASE/state/remote-dispatch/lock-t10corrupt" ] && _rc=0
ck "T10w a malformed staged identity refuses launch as cannot-verify with no manifest or worker" "$_rc"
new_o t10incomplete
stage_brief t10incomplete "$T10/b.md" --worktree "$T10X_WT" --branch fix/t10x >/dev/null 2>&1
printf '{"worktree":"%s","root":"%s"}\n' "$T10X_WT" "$T10X_WT" > "$OBASE/state/remote-dispatch/$DID/stage.json"
out="$(recv bash "$RECV" launch --dispatch-id "$DID" --name t10incomplete --worktree "$T10X_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
_rc=1
assert_refusal "$out" "cannot-verify" \
  && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
  && [ ! -f "$OBASE/bg/t10incomplete.launcher" ] && _rc=0
ck "T10x an incomplete staged identity refuses launch as cannot-verify with no manifest or worker" "$_rc"
new_o t10unreadable
stage_brief t10unreadable "$T10/b.md" --worktree "$T10X_WT" --branch fix/t10x >/dev/null 2>&1
rm -f "$OBASE/state/remote-dispatch/$DID/stage.json"
mkdir -p "$OBASE/state/remote-dispatch/$DID/stage.json"
out="$(recv bash "$RECV" launch --dispatch-id "$DID" --name t10unreadable --worktree "$T10X_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
_rc=1
assert_refusal "$out" "cannot-verify" \
  && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
  && [ ! -f "$OBASE/bg/t10unreadable.launcher" ] && _rc=0
ck "T10x2 an unreadable staged identity path refuses launch as cannot-verify with no manifest or worker" "$_rc"

# The receiver's own staged brief is a handoff: a vanished accepted identity record leaves the
# checkout unverifiable and must not launch, even when the branch changed meanwhile.
git -C "$SEED10" worktree add -q -b fix/t10z "$T10/wt-lostrec" main
T10Z_WT="$(cd "$T10/wt-lostrec" && pwd -P)"
new_o t10lostrec
stage_brief t10lostrec "$T10/b.md" --worktree "$T10Z_WT" --branch fix/t10z >/dev/null 2>&1
"$REAL_GIT" -C "$T10Z_WT" checkout -q -b other-lost
rm -f "$OBASE/state/remote-dispatch/$DID/stage.json"
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10lostrec --worktree "$T10Z_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
_rc=1
assert_refusal "$out" "cannot-verify" \
  && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
  && [ ! -f "$OBASE/bg/t10lostrec.launcher" ] \
  && [ ! -d "$OBASE/state/remote-dispatch/lock-t10lostrec" ] && _rc=0
ck "T10y a staged brief whose accepted identity record vanished refuses launch as cannot-verify with no manifest or worker" "$_rc"

# A genuine direct caller brings its OWN local brief (never staged) and still launches a branchless
# checkout with no accepted identity record at all.
git -C "$SEED10" worktree add -q --detach "$T10/wt-direct" main
T10Y_WT="$(cd "$T10/wt-direct" && pwd -P)"
printf 'brief for a direct detached caller\n' > "$T10/b-direct.md"
new_o t10direct
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10direct --worktree "$T10Y_WT" \
       --brief-path "$T10/b-direct.md" --settle-s 2 2>/dev/null)"
L10Y="$OBASE/bg/t10direct.launcher"
ck "T10y2 a genuine direct caller with its own local brief and no stage record still launches the detached target" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ -f "$L10Y" ] \
      && grep -qxF "ARG2_ROOT=$T10Y_WT" "$L10Y" \
      && grep -qxF "ARG2_BRANCH=" "$L10Y" \
      && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"

# A direct caller passing a glob branch is a usage error, refused before any lock or manifest; a
# valid literal branch still matches the checkout branch literally and launches.
new_o t10glob
printf 'brief for a direct glob-branch caller\n' > "$T10/b-glob.md"
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10glob --worktree "$T10_WT" \
       --branch '*' --brief-path "$T10/b-glob.md" --settle-s 2 2>/dev/null)"
_rcode=$?
_rc=1
[ "$_rcode" = 2 ] && [ "$(jsonf outcome "$out")" = "usage" ] \
  && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
  && [ ! -f "$OBASE/bg/t10glob.launcher" ] \
  && [ ! -d "$OBASE/state/remote-dispatch/lock-t10glob" ] && _rc=0
ck "T10glob a direct caller passing --branch '*' is refused as usage (exit 2) with no manifest, lock or worker" "$_rc"

new_o t10lit
printf 'brief for a direct literal-branch caller\n' > "$T10/b-lit.md"
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10lit --worktree "$T10_WT" \
       --branch fix/t10 --brief-path "$T10/b-lit.md" --settle-s 2 2>/dev/null)"
_rc=1
[ "$(jsonf outcome "$out")" = "launched" ] \
  && [ -f "$OBASE/bg/t10lit.launcher" ] \
  && python3 -c 'import json,sys;raise SystemExit(0 if json.load(open(sys.argv[1])).get("branch")==sys.argv[2] else 1)' \
       "$OBASE/state/remote-dispatch/$DID/manifest.json" "fix/t10" 2>/dev/null \
  && _rc=0
ck "T10lit a direct caller passing a valid literal --branch matches it literally and launches with that branch recorded" "$_rc"

# ══ T10 detached replay — a changed detached commit is refused at launch and _run ═══════════════
echo "== T10 detached replay: changed detached commit at launch/_run refuses; restored controls succeed"
git -C "$SEED10" worktree add -q --detach "$T10/wt-detrep" main
T10DR_WT="$(cd -P "$T10/wt-detrep" && pwd -P)"
T10DR_C1="$("$REAL_GIT" -C "$T10DR_WT" rev-parse HEAD)"
"$REAL_GIT" -C "$T10DR_WT" -c user.email=t@t -c user.name=t commit -q --allow-empty -m alt-detached
T10DR_C2="$("$REAL_GIT" -C "$T10DR_WT" rev-parse HEAD)"
"$REAL_GIT" -C "$T10DR_WT" checkout -q --detach "$T10DR_C1"
new_o t10detrep
stage_brief t10detrep "$T10/b.md" --worktree "$T10DR_WT" >/dev/null 2>&1
"$REAL_GIT" -C "$T10DR_WT" checkout -q --detach "$T10DR_C2"
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10detrep --worktree "$T10DR_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
_rc=1
assert_refusal "$out" "repo-target-refused" "$T10DR_C1" "$T10DR_C2" \
  && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
  && [ ! -f "$OBASE/bg/t10detrep.launcher" ] \
  && [ ! -d "$OBASE/state/remote-dispatch/lock-t10detrep" ] && _rc=0
ck "T10det-launch a changed detached commit between stage and launch is refused with both commits named and no worker" "$_rc"
"$REAL_GIT" -C "$T10DR_WT" checkout -q --detach "$T10DR_C1"
stub_mode fast
out="$(env -u ENV_FILE -u REPO -u CLAIM_REPO -u WORKTREE CELL_HOME="$T10CELL" HOME="$T10CELL" \
       RECV_HARNESS_DIR="$FH" O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" \
       bash "$RECV" launch --dispatch-id "$DID" --name t10detrep --worktree "$T10DR_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
MAN10DR="$OBASE/state/remote-dispatch/$DID/manifest.json"
ck "T10det-unchanged restoring the staged detached commit lets launch succeed and records the accepted identity" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ -f "$MAN10DR" ] \
      && python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
raise SystemExit(0 if d.get("checkout_state")=="detached" and d.get("checkout_head")==sys.argv[2] and d.get("checkout_root")==sys.argv[3] else 1)' "$MAN10DR" "$T10DR_C1" "$T10DR_WT" 2>/dev/null \
      && echo 0 || echo 1)"
sleep 1
L10DR="$OBASE/bg/t10detrep.launcher"
: > "$T/t10detu.marker"; sleep 1
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t10detrep \
    --manifest "$MAN10DR" >/dev/null 2>&1
ck "T10det-unchanged the unchanged detached commit still launches the worker in the target" \
   "$([ -f "$L10DR" ] && [ "$L10DR" -nt "$T/t10detu.marker" ] \
      && grep -qxF "ARG2_ROOT=$T10DR_WT" "$L10DR" \
      && [ "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("nb_rc"))' "$OBASE/state/remote-dispatch/$DID/state.json" 2>/dev/null)" = 0 ] \
      && echo 0 || echo 1)"
"$REAL_GIT" -C "$T10DR_WT" checkout -q --detach "$T10DR_C2"
rm -f "$L10DR" "$OBASE/state/remote-dispatch/$DID/state.json"
: > "$T/t10detr.marker"; sleep 1
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t10detrep \
    --manifest "$MAN10DR" >/dev/null 2>&1
ck "T10det-run a changed detached commit between launch and _run is refused with a terminal checkout diagnosis and no worker" \
   "$( { [ ! -f "$L10DR" ] || [ ! "$L10DR" -nt "$T/t10detr.marker" ]; } \
      && python3 -c 'import json,sys
d=json.load(open(sys.argv[1]))
detail=d.get("detail") or ""
raise SystemExit(0 if d.get("error")=="worktree-checkout-refused" and d.get("nb_rc")==78 and sys.argv[2] in detail and sys.argv[3] in detail else 1)' \
      "$OBASE/state/remote-dispatch/$DID/state.json" "$T10DR_C1" "$T10DR_C2" 2>/dev/null \
      && echo 0 || echo 1)"
vout="$(recv bash "$RECV" verify --dispatch-id "$DID" --name t10detrep 2>/dev/null)"
ck "T10det-verify verify reports the changed detached commit as run-terminal" \
   "$([ "$(jsonf outcome "$vout")" = "run-terminal" ] && [ "$(jsonf nb_rc "$vout")" = "78" ] && echo 0 || echo 1)"
"$REAL_GIT" -C "$T10DR_WT" checkout -q --detach "$T10DR_C1"
: > "$T/t10detok.marker"; sleep 1
env -u ENV_FILE CELL_HOME="$T/foreign-home" HOME="$T/foreign-home" RECV_HARNESS_DIR="$FH" \
    O="$OBASE" TMUX_TMPDIR="$TMPDIR_RECV" bash "$RECV" _run --dispatch-id "$DID" --name t10detrep \
    --manifest "$MAN10DR" >/dev/null 2>&1
ck "T10det-restored restoring the detached commit lets _run launch the worker in the target" \
   "$([ -f "$L10DR" ] && [ "$L10DR" -nt "$T/t10detok.marker" ] \
      && grep -qxF "ARG2_ROOT=$T10DR_WT" "$L10DR" \
      && [ "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("nb_rc"))' "$OBASE/state/remote-dispatch/$DID/state.json" 2>/dev/null)" = 0 ] \
      && echo 0 || echo 1)"

# ══ T10origin — effective fetch destination through stage, launch, _run and real grading ═══════
# Root, Git directory, branch and commit stay identical while the effective fetch destination changes.
# A changed destination is an identity mismatch, refused before the dispatcher/grader can read the
# wrong repository; restoring it resumes real foreground+worker grading with an inert worker.
echo "== T10origin: effective fetch destination across accepted checkout and both handoffs"
TMUX_TMPDIR="$TMPDIR_RECV" command -v tmux >/dev/null 2>&1 && \
  TMUX_TMPDIR="$TMPDIR_RECV" tmux kill-server >/dev/null 2>&1 || true
ORIGSEC="$T/originsec"; mkdir -p "$ORIGSEC"
O_TARGET="$ORIGSEC/target.git"; O_PEER="$ORIGSEC/peer.git"
git init -q --bare "$O_TARGET"; git init -q --bare "$O_PEER"
git -C "$O_TARGET" symbolic-ref HEAD refs/heads/main 2>/dev/null || true
O_SEED="$ORIGSEC/seed"; git init -q "$O_SEED"
git -C "$O_SEED" checkout -q -b main
git -C "$O_SEED" -c user.email=t@t -c user.name=t commit -q --allow-empty -m origin-seed
git -C "$O_SEED" remote add origin "$O_TARGET"
git -C "$O_SEED" push -q origin main
O_WT="$ORIGSEC/wt"; git -C "$O_SEED" worktree add -q -b fix/origin "$O_WT" main
git -C "$O_WT" remote set-url origin "$O_TARGET"
o_add_ref() { local sha; sha="$(printf '%s\n' "$2" | "$REAL_GIT" -C "$1" hash-object -w --stdin)" || return 1; "$REAL_GIT" -C "$1" update-ref "refs/wip/$2" "$sha"; }
o_del_ref() { "$REAL_GIT" -C "$1" update-ref -d "refs/wip/$2" 2>/dev/null || true; }
O_BRIEF="$ORIGSEC/brief.md"
cat > "$O_BRIEF" <<'EOS'
## RESEARCH FIRST

INTERNAL: read repo issue 4152 and its comments.
EXTERNAL: git manual pages for -C and rev-parse.
RUNG: 3 — web_fetch
CONTRADICTION TEST: no recorded decision reaches this work

## PREVIOUS WORK — do not skip

CLAIM: unclaimed
WIP: issue-4152 -> none (measured: git ls-remote --refs origin refs/wip/* at 2026-12-15T05:00Z)
BRANCH: fix/origin -> none
WORKTREE: none
PRIOR: no previous attempt
EOS
# Real dispatcher + real validator, with an inert run_agent stand-in. The stand-in records the
# worker's directory and effective origin, runs the REAL second brief check, and only then marks a
# model turn. No provider is used.
ORIGIN_FH="$T/harness-origin"; mkdir -p "$ORIGIN_FH"
ln -s "$(cd "$HERE/../lib" && pwd)" "$T/lib" 2>/dev/null || true
cp "$HERE/repo-target.sh" "$HERE/repo-slug.sh" "$HERE/wt-lifecycle.sh" "$ORIGIN_FH/"
cp "$FH/lane-env.sh" "$FH/key-gate.sh" "$ORIGIN_FH/"
cat > "$ORIGIN_FH/nonblocking-dispatch.sh" <<EOS
#!/usr/bin/env bash
exec bash "$HERE/nonblocking-dispatch.sh" "\$@"
EOS
chmod 755 "$ORIGIN_FH/nonblocking-dispatch.sh"
cat > "$ORIGIN_FH/spawn-gate.sh" <<EOS
#!/usr/bin/env bash
. "$HERE/spawn-gate.sh"
run_agent() {
  local t="\${1:-}" log="\${2:-}" prompt="\${3:-}" label="\${4:-agent}"
  {
    echo "WORKER_HELPER=\${BASH_SOURCE[0]}"
    echo "WORKER_PWD=\$(pwd -P)"
    echo "WORKER_TOP=\$(git rev-parse --show-toplevel 2>/dev/null)"
    echo "WORKER_GIT_DIR=\$(git rev-parse --git-dir 2>/dev/null)"
    echo "WORKER_ORIGIN=\$(git remote get-url origin 2>/dev/null)"
  } >> "\$log"
  BRIEF_GATE_SKIP_TELEMETRY=1 brief_gate_run "\$prompt" "\$(brief_gate_role)" "\${BRIEF_ROUND:-}" >> "\$log" 2>&1
  local brc=\$?
  if [ "\$brc" != 0 ]; then echo "WORKER_REJECTED=\$brc" >> "\$log"; return "\$brc"; fi
  echo "MODEL_TURN=1" >> "\$log"
  return 0
}
EOS
chmod 755 "$ORIGIN_FH/spawn-gate.sh"
# Independent observer: every ACTUAL saved-ref lookup records the selected physical checkout and its
# actual file-transport upload-pack destination (from Git Trace2 on synthetic fixtures), plus the
# exit status; resolution-only commands are excluded from read counts.
O_GITBIN="$ORIGSEC/gitbin"; O_GITLOG="$ORIGSEC/git.log"
O_REAL_PY="$(command -v python3)"
mkdir -p "$O_GITBIN"; : > "$O_GITLOG"
cat > "$O_GITBIN/trace_dest.py" <<'PYTRACE'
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
cat > "$O_GITBIN/git" <<EOS
#!/usr/bin/env bash
real_git='$REAL_GIT'
trace_py='$O_GITBIN/trace_dest.py'
selected="\$(pwd -P)"; prev=""; is_ls=0; resolution_only=0
for a in "\$@"; do
  if [ "\$prev" = "-C" ]; then
    case "\$a" in /*) _p="\$a" ;; *) _p="\$selected/\$a" ;; esac
    if [ -d "\$_p" ]; then selected="\$(cd -P -- "\$_p" 2>/dev/null && pwd -P)"; else selected="UNRESOLVED"; fi
  fi
  case "\$a" in
    ls-remote) is_ls=1 ;;
    --get-url|--help) resolution_only=1 ;;
  esac
  prev="\$a"
done
_fail_origin_read=0; _prev_arg=""; _has_config=0; _has_origin_url=0
for _a in "\$@"; do
  [ "\$_prev_arg" = "remote" ] && [ "\$_a" = "get-url" ] && _fail_origin_read=1
  [ "\$_a" = "config" ] && _has_config=1
  [ "\$_a" = "remote.origin.url" ] && _has_origin_url=1
  _prev_arg="\$_a"
done
[ "\$_has_config" = 1 ] && [ "\$_has_origin_url" = 1 ] && _fail_origin_read=1
if [ "\$_fail_origin_read" = 1 ] && [ -n "\${O_ORIGIN_READ_FAIL:-}" ]; then exit 128; fi
if [ "\$is_ls" = 1 ] && [ "\$resolution_only" = 0 ]; then
  _tf="\$(mktemp "\${TMPDIR:-/tmp}/cell-git-trace.XXXXXX")"
  GIT_TRACE2_EVENT="\$_tf" "\$real_git" "\$@"; rc=\$?
  _dest="\$(python3 "\$trace_py" "\$_tf" 2>/dev/null || true)"
  rm -f "\$_tf"
  printf 'GIT_LS_READ\\t%s\\t%s\\t%s\\n' "\$selected" "\$_dest" "\$rc" >> "$O_GITLOG"
  exit "\$rc"
fi
exec "\$real_git" "\$@"
EOS
chmod 755 "$O_GITBIN/git"
cat > "$O_GITBIN/python3" <<EOS
#!/usr/bin/env bash
if [ -n "\${O_ORIGIN_MARKER:-}" ]; then
  for _a in "\$@"; do
    case "\$_a" in *"\$O_ORIGIN_MARKER"*) printf '%s\n' "\$_a" >> "\${O_ORIGIN_LEAK:?}"; exit 97 ;; esac
  done
fi
exec '$O_REAL_PY' "\$@"
EOS
chmod 755 "$O_GITBIN/python3"
mkdir -p "$ORIGSEC/hashguard"
cat > "$ORIGSEC/hashguard/hashlib.py" <<'PYHASHGUARD'
# PYTHONPATH-shadowed stand-in: importing hashlib fails the origin hash exactly (a hash failure must
# be refused, never recorded as `none`). It is only ever on PYTHONPATH for the hash-failure test, so
# earlier python3 calls (brief SHA-256, JSON parsing) still import the real hashlib.
raise SystemExit(1)
PYHASHGUARD
ORIG_ENV="$ORIGSEC/keys.env"
{
  printf 'declare -x PATH="%s:$PATH"\n' "$O_GITBIN"
  printf 'declare -x GIT_TERMINAL_PROMPT=0\n'
  printf 'declare -x GIT_ALLOW_PROTOCOL=file:https\n'
} > "$ORIG_ENV"
recv_o() {
  env -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE \
      -u O_WORK -u REPO -u CLAIM_REPO -u WORKTREE \
      CELL_HOME="$CELLH" HOME="$CELLH" \
      RECV_HARNESS_DIR="$ORIGIN_FH" \
      O="${O_OVERRIDE:-$OBASE}" TMUX_TMPDIR="$TMPDIR_RECV" \
      ENV_FILE="$ORIG_ENV" PATH="$O_GITBIN:$PATH" \
      "$@"
}
o_stage() { # <name> <brief> <wt>
  local name="$1" f="$2" wt="$3" c sha
  c="$(python3 -c 'import base64,gzip,sys
sys.stdout.write(base64.b64encode(gzip.compress(open(sys.argv[1],"rb").read(),6)).decode())' "$f")"
  recv_o bash "$RECV" stage-chunk --dispatch-id "$DID" --name "$name" --seq 0 --total 1 \
    --brief-gz-b64 "$c" >/dev/null 2>&1
  sha="$(python3 -c 'import hashlib,sys
print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$f")"
  recv_o bash "$RECV" stage --dispatch-id "$DID" --name "$name" --brief-sha256 "$sha" \
    --worktree "$wt" --branch fix/origin
}
o_launch() { # <name> <wt>
  local name="$1" wt="$2"
  ln -sf "$ORIGIN_FH/spawn-gate.sh" "$OBASE/spawn-gate.sh"
  recv_o bash "$RECV" launch --dispatch-id "$DID" --name "$name" --worktree "$wt" \
    --brief-path "${O_OVERRIDE:-$OBASE}/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null
}
o_run() { # <name> <manifest>
  ln -sf "$ORIGIN_FH/spawn-gate.sh" "$OBASE/spawn-gate.sh"
  recv_o bash "$RECV" _run --dispatch-id "$DID" --name "$1" --manifest "$2" >/dev/null 2>&1
}
o_reads_ok() { # <count> <expected-physical-wt> <expected-destination> [expect_status=0|fail]
  local want="$1" exp_phys exp_dest expect rows_n bad
  exp_phys="$(cd -P -- "$2" 2>/dev/null && pwd -P)"
  exp_dest="$3"; expect="${4:-0}"
  rows_n="$(awk -F'\t' '$1=="GIT_LS_READ"{n++} END{print n+0}' "$O_GITLOG" 2>/dev/null)" || return 1
  [ "$rows_n" = "$want" ] || return 1
  [ "$want" = 0 ] && return 0
  [ -n "$exp_phys" ] && [ -n "$exp_dest" ] || return 1
  bad="$(awk -F'\t' -v wp="$exp_phys" -v wd="$exp_dest" -v want_status="$expect" '
    $1 != "GIT_LS_READ" { next }
    NF != 4 || $2 == "" || $3 == "" || $4 == "" { print "malformed"; exit }
    $2 != wp { print "repo:" $2; exit }
    $3 != wd { print "dest:" $3; exit }
    want_status == "0" && $4 != "0" { print "status:" $4; exit }
    want_status == "fail" && ($4 !~ /^[0-9]+$/ || $4 == "0") { print "status:" $4; exit }
  ' "$O_GITLOG" 2>/dev/null)" || return 1
  [ -z "$bad" ]
}
o_state_field() { python3 -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: d={}
v=d.get(sys.argv[2])
print("" if v is None else v)' "${OBASE}/state/remote-dispatch/$DID/state.json" "$1" 2>/dev/null; }
o_turns() {
  if [ -f "${OBASE}/bg/$1.log" ]; then
    grep -cF 'MODEL_TURN=1' "${OBASE}/bg/$1.log" 2>/dev/null | tr -d ' ' || true
  else
    printf '0\n'
  fi
}

# 1. Unchanged target, peer-only saved ref, separate state and work roots: real foreground+worker
# grading read the target and admit; the selected helper runs once from --o-work while state lands in --o.
new_o orig1
o_del_ref "$O_TARGET" issue-4152-target; o_del_ref "$O_PEER" issue-4152-peer; o_add_ref "$O_PEER" issue-4152-peer
git -C "$O_WT" remote set-url origin "$O_TARGET"
o_stage orig1 "$O_BRIEF" "$O_WT" >/dev/null
O_WORK_ORIG1="$T/o-orig1-work"; mkdir -p "$O_WORK_ORIG1"
cp "$ORIGIN_FH/spawn-gate.sh" "$O_WORK_ORIG1/spawn-gate.sh"; chmod 755 "$O_WORK_ORIG1/spawn-gate.sh"
: > "$O_GITLOG"
out="$(recv_o bash "$RECV" launch --dispatch-id "$DID" --name orig1 --worktree "$O_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" \
       --o "$OBASE" --o-work "$O_WORK_ORIG1" --settle-s 2 2>/dev/null)"
ck "T10o1 unchanged target with separate --o/--o-work roots and peer-only saved work: launched once via the selected work-root helper with state in --o, and both grading reads on the target destination" \
   "$([ "$(jsonf outcome "$out")" = launched ] && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig1)" = 1 ] \
      && grep -qF "WORKER_HELPER=$(cd -P -- "$O_WORK_ORIG1" && pwd -P)/spawn-gate.sh" "$OBASE/bg/orig1.log" 2>/dev/null \
      && grep -qF "WORKER_PWD=$(cd -P -- "$O_WT" && pwd -P)" "$OBASE/bg/orig1.log" 2>/dev/null \
      && grep -qF "WORKER_ORIGIN=$O_TARGET" "$OBASE/bg/orig1.log" 2>/dev/null \
      && [ ! -e "$O_WORK_ORIG1/state" ] && [ ! -e "$O_WORK_ORIG1/bg" ] \
      && o_reads_ok 2 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"

# 2. Stage->launch destination changed, then restored (peer-only saved work: wrong destination would refuse 80).
new_o orig2
o_stage orig2 "$O_BRIEF" "$O_WT" >/dev/null
git -C "$O_WT" remote set-url origin "$O_PEER"
: > "$O_GITLOG"
out="$(o_launch orig2 "$O_WT")"
ck "T10o2a stage->launch destination change is refused with a repository-destination diagnosis, no read, manifest or worker" \
   "$(assert_refusal "$out" repo-target-refused repository destination \
      && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
      && [ ! -f "$OBASE/bg/orig2.started" ] && [ ! -f "$OBASE/bg/orig2.log" ] \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
git -C "$O_WT" remote set-url origin "$O_TARGET"
: > "$O_GITLOG"
out="$(o_launch orig2 "$O_WT")"
ck "T10o2b restoring the stage destination lets launch run the worker with both grading reads on the target origin" \
   "$([ "$(jsonf outcome "$out")" = launched ] && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig2)" = 1 ] \
      && o_reads_ok 2 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"

# 3. Target-only saved work: switched destination would hide a real contradiction and admit/run the worker.
new_o orig3
o_del_ref "$O_PEER" issue-4152-peer; o_del_ref "$O_TARGET" issue-4152-target; o_add_ref "$O_TARGET" issue-4152-target
git -C "$O_WT" remote set-url origin "$O_TARGET"
o_stage orig3 "$O_BRIEF" "$O_WT" >/dev/null
git -C "$O_WT" remote set-url origin "$O_PEER"
: > "$O_GITLOG"
out="$(o_launch orig3 "$O_WT")"
ck "T10o3a stage->launch destination change with target-only saved work is refused before any wrong read or worker" \
   "$(assert_refusal "$out" repo-target-refused repository destination \
      && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
      && [ ! -f "$OBASE/bg/orig3.started" ] && [ ! -f "$OBASE/bg/orig3.log" ] \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
git -C "$O_WT" remote set-url origin "$O_TARGET"
: > "$O_GITLOG"
out="$(o_launch orig3 "$O_WT")"
ck "T10o3b restored target exposes the genuine contradiction (80, one target read, no worker/model turn)" \
   "$([ "$(jsonf outcome "$out")" = launched ] && [ "$(o_state_field nb_rc)" = 80 ] \
      && [ "$(o_turns orig3)" = 0 ] && [ ! -f "$OBASE/bg/orig3.started" ] \
      && o_reads_ok 1 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"

# 4. Launch->_run destination changed, then restored (peer-only saved work, real inert worker).
new_o orig4
o_del_ref "$O_TARGET" issue-4152-target; o_del_ref "$O_PEER" issue-4152-peer; o_add_ref "$O_PEER" issue-4152-peer
git -C "$O_WT" remote set-url origin "$O_TARGET"
o_stage orig4 "$O_BRIEF" "$O_WT" >/dev/null
: > "$O_GITLOG"
out="$(o_launch orig4 "$O_WT")"
MAN4="$OBASE/state/remote-dispatch/$DID/manifest.json"
ck "T10o4a unchanged launch reaches the worker with both grading reads on the target origin" \
   "$([ "$(jsonf outcome "$out")" = launched ] && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig4)" = 1 ] \
      && o_reads_ok 2 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
rm -f "$OBASE/state/remote-dispatch/$DID/state.json"
git -C "$O_WT" remote set-url origin "$O_PEER"
: > "$O_GITLOG"; : > "$T/orig4-changed.marker"; sleep 1
o_run orig4 "$MAN4"
ck "T10o4b launch->_run destination change is refused with terminal status before any read or worker" \
   "$([ "$(o_state_field error)" = worktree-checkout-refused ] && [ "$(o_state_field nb_rc)" = 78 ] \
      && [ "$(o_state_field detail)" != "" ] && [ "$(o_turns orig4)" = 1 ] \
      && { [ ! -f "$OBASE/bg/orig4.started" ] || [ ! "$OBASE/bg/orig4.started" -nt "$T/orig4-changed.marker" ]; } \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
git -C "$O_WT" remote set-url origin "$O_TARGET"
: > "$O_GITLOG"; : > "$T/orig4-restored.marker"; sleep 1
o_run orig4 "$MAN4"
ck "T10o4c restoring the launch->_run destination resumes one target read pair, worker and terminal success" \
   "$([ -f "$OBASE/bg/orig4.started" ] && [ "$OBASE/bg/orig4.started" -nt "$T/orig4-restored.marker" ] \
      && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig4)" = 1 ] \
      && o_reads_ok 2 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"

# 5. Only local URL rewriting changes the effective fetch destination (raw URL intact), then restored.
# The UNSELECTED raw target is kept empty while the rewritten peer is selected; the UNSELECTED peer
# holds a conflicting saved ref so a wrong-origin read would be caught on the restored control.
new_o orig5
o_del_ref "$O_TARGET" issue-4152-target; o_del_ref "$O_PEER" issue-4152-peer
o_add_ref "$O_PEER" issue-4152-peer
git -C "$O_WT" config --unset-all "url.$O_PEER.insteadOf" 2>/dev/null || true
git -C "$O_WT" remote set-url origin "$O_TARGET"
o_stage orig5 "$O_BRIEF" "$O_WT" >/dev/null
: > "$O_GITLOG"
out="$(o_launch orig5 "$O_WT")"
MAN5="$OBASE/state/remote-dispatch/$DID/manifest.json"
rm -f "$OBASE/state/remote-dispatch/$DID/state.json"
git -C "$O_WT" config "url.$O_PEER.insteadOf" "$O_TARGET"
: > "$O_GITLOG"; : > "$T/orig5-changed.marker"; sleep 1
o_run orig5 "$MAN5"
ck "T10o5a local URL rewrite changing the effective destination at _run is refused before any wrong read or worker" \
   "$([ "$(o_state_field error)" = worktree-checkout-refused ] && [ "$(o_state_field nb_rc)" = 78 ] \
      && [ "$(o_turns orig5)" = 1 ] \
      && { [ ! -f "$OBASE/bg/orig5.started" ] || [ ! "$OBASE/bg/orig5.started" -nt "$T/orig5-changed.marker" ]; } \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
git -C "$O_WT" config --unset-all "url.$O_PEER.insteadOf"
: > "$O_GITLOG"; : > "$T/orig5-restored.marker"; sleep 1
o_run orig5 "$MAN5"
ck "T10o5b removing the rewrite restores the effective destination and runs the worker on the target" \
   "$([ -f "$OBASE/bg/orig5.started" ] && [ "$OBASE/bg/orig5.started" -nt "$T/orig5-restored.marker" ] \
      && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig5)" = 1 ] \
      && o_reads_ok 2 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"

# 6. Legacy records without the new origin digest continue to work (existing stage/manifest shape).
new_o orig6
git -C "$O_WT" remote set-url origin "$O_TARGET"
o_stage orig6 "$O_BRIEF" "$O_WT" >/dev/null
python3 - "$OBASE/state/remote-dispatch/$DID/stage.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.pop("origin_hash", None)
json.dump(d, open(p, "w"))
PY
: > "$O_GITLOG"
out="$(o_launch orig6 "$O_WT")"
MAN6="$OBASE/state/remote-dispatch/$DID/manifest.json"
ck "T10o6a a legacy stage record without an origin digest still launches" \
   "$([ "$(jsonf outcome "$out")" = launched ] && [ "$(o_state_field nb_rc)" = 0 ] && echo 0 || echo 1)"
python3 - "$MAN6" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.pop("checkout_origin_hash", None)
json.dump(d, open(p, "w"))
PY
rm -f "$OBASE/state/remote-dispatch/$DID/state.json"
: > "$O_GITLOG"; : > "$T/orig6.marker"; sleep 1
o_run orig6 "$MAN6"
ck "T10o6b a legacy manifest without the origin digest still reaches the worker" \
   "$([ -f "$OBASE/bg/orig6.started" ] && [ "$OBASE/bg/orig6.started" -nt "$T/orig6.marker" ] \
      && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig6)" = 1 ] && echo 0 || echo 1)"

# 7. An unreachable origin on the intact checkout keeps the approved UNVERIFIED warning and
#    admits; both grading reads fail against that intended destination (not a peer or empty origin).
new_o orig7
O_MISSING="$ORIGSEC/missing origin.git"
git -C "$O_WT" remote set-url origin "$O_MISSING"
o_stage orig7 "$O_BRIEF" "$O_WT" >/dev/null
: > "$O_GITLOG"
out="$(o_launch orig7 "$O_WT")"
ck "T10o7 an unreachable origin admits with the approved UNVERIFIED warning; both grading reads fail at that destination and the inert worker runs" \
   "$([ "$(jsonf outcome "$out")" = launched ] && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig7)" = 1 ] \
      && o_reads_ok 2 "$O_WT" "$O_MISSING" fail \
      && grep -qF 'UNVERIFIED' "$OBASE/bg/orig7.log" 2>/dev/null \
      && echo 0 || echo 1)"
git -C "$O_WT" remote set-url origin "$O_TARGET"

# 8. No configured origin is a stable local state (recorded none). Adding an origin between stage and
#    launch, or between launch and _run, is refused before any read or worker; removing it restores.
o_del_ref "$O_TARGET" issue-4152-target; o_del_ref "$O_PEER" issue-4152-peer; o_add_ref "$O_PEER" issue-4152-peer
new_o orig8
git -C "$O_WT" remote remove origin
: > "$O_GITLOG"
o_stage orig8 "$O_BRIEF" "$O_WT" >/dev/null
_o8_stage="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("origin_hash"))' "$OBASE/state/remote-dispatch/$DID/stage.json" 2>/dev/null)"
ck "T10o8a stage with no configured origin records the absence as none" \
   "$([ "$_o8_stage" = "none" ] && echo 0 || echo 1)"
git -C "$O_WT" remote add origin "$O_TARGET"
: > "$O_GITLOG"
out="$(o_launch orig8 "$O_WT")"
ck "T10o8b adding an origin between stage and launch is refused before any read, manifest or worker" \
   "$(assert_refusal "$out" "repo-target-refused" "repository destination" \
      && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
      && [ ! -f "$OBASE/bg/orig8.started" ] && [ ! -f "$OBASE/bg/orig8.log" ] \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
git -C "$O_WT" remote remove origin
: > "$O_GITLOG"
out="$(o_launch orig8 "$O_WT")"
ck "T10o8c removing the added origin lets the legitimate no-origin launch reach the worker" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig8)" = 1 ] && echo 0 || echo 1)"

new_o orig9
o_stage orig9 "$O_BRIEF" "$O_WT" >/dev/null
: > "$O_GITLOG"
out="$(o_launch orig9 "$O_WT")"
MAN9="$OBASE/state/remote-dispatch/$DID/manifest.json"
ck "T10o9a a no-origin launch succeeds and records the accepted absence in the manifest" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig9)" = 1 ] \
      && python3 -c 'import json,sys;raise SystemExit(0 if json.load(open(sys.argv[1])).get("checkout_origin_hash")=="none" else 1)' "$MAN9" 2>/dev/null \
      && echo 0 || echo 1)"
git -C "$O_WT" remote add origin "$O_TARGET"
rm -f "$OBASE/state/remote-dispatch/$DID/state.json"
: > "$O_GITLOG"; : > "$T/orig9-changed.marker"; sleep 1
o_run orig9 "$MAN9"
ck "T10o9b adding an origin between launch and _run is refused with a terminal checkout diagnosis before any read or worker" \
   "$([ "$(o_state_field error)" = worktree-checkout-refused ] && [ "$(o_state_field nb_rc)" = 78 ] \
      && [ "$(o_state_field detail)" != "" ] && [ "$(o_turns orig9)" = 1 ] \
      && { [ ! -f "$OBASE/bg/orig9.started" ] || [ ! "$OBASE/bg/orig9.started" -nt "$T/orig9-changed.marker" ]; } \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
git -C "$O_WT" remote remove origin
: > "$O_GITLOG"; : > "$T/orig9-restored.marker"; sleep 1
o_run orig9 "$MAN9"
ck "T10o9c removing the added origin restores the launch->_run worker on the no-origin checkout" \
   "$([ -f "$OBASE/bg/orig9.started" ] && [ "$OBASE/bg/orig9.started" -nt "$T/orig9-restored.marker" ] \
      && [ "$(o_state_field nb_rc)" = 0 ] && [ "$(o_turns orig9)" = 1 ] && echo 0 || echo 1)"

# 9. Local origin read and hash failures are explicit refusals, never recorded absence.
git -C "$O_WT" remote add origin "$O_TARGET"
new_o orig10
o_stage orig10 "$O_BRIEF" "$O_WT" >/dev/null
: > "$O_GITLOG"
out="$(recv_o env O_ORIGIN_READ_FAIL=1 bash "$RECV" launch --dispatch-id "$DID" --name orig10 --worktree "$O_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T10o10a a local origin read failure at launch is cannot-verify with no manifest or worker" \
   "$(assert_refusal "$out" "cannot-verify" "repository destination unreadable" \
      && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
      && [ ! -f "$OBASE/bg/orig10.started" ] && [ ! -f "$OBASE/bg/orig10.launcher" ] \
      && [ ! -d "$OBASE/state/remote-dispatch/lock-orig10" ] \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
: > "$O_GITLOG"
out="$(recv_o env PYTHONPATH="$ORIGSEC/hashguard" bash "$RECV" launch --dispatch-id "$DID" --name orig10 --worktree "$O_WT" \
       --brief-path "$OBASE/state/remote-dispatch/$DID/brief.md" --settle-s 2 2>/dev/null)"
ck "T10o10b a local origin hash failure at launch is cannot-verify with no manifest or worker" \
   "$(assert_refusal "$out" "cannot-verify" "repository destination unreadable" \
      && [ ! -f "$OBASE/state/remote-dispatch/$DID/manifest.json" ] \
      && [ ! -f "$OBASE/bg/orig10.started" ] && [ ! -f "$OBASE/bg/orig10.launcher" ] \
      && [ ! -d "$OBASE/state/remote-dispatch/lock-orig10" ] \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
new_o orig11
_o11_c="$(python3 -c 'import base64,gzip,sys
sys.stdout.write(base64.b64encode(gzip.compress(open(sys.argv[1],"rb").read(),6)).decode())' "$O_BRIEF")"
recv_o bash "$RECV" stage-chunk --dispatch-id "$DID" --name orig11 --seq 0 --total 1 --brief-gz-b64 "$_o11_c" >/dev/null 2>&1
_o11_sha="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$O_BRIEF")"
out="$(recv_o env O_ORIGIN_READ_FAIL=1 bash "$RECV" stage --dispatch-id "$DID" --name orig11 --brief-sha256 "$_o11_sha" \
       --worktree "$O_WT" --branch fix/origin 2>/dev/null)"
ck "T10o11 a local origin read failure at stage is cannot-verify and writes no stage record" \
   "$(assert_refusal "$out" "cannot-verify" "repository destination unreadable" \
      && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"

# A delayed _run read failure (an unreadable origin read after launch) refuses the detached handoff
# before any read or worker, and a `none`-recorded manifest must not be mistaken for the read failure.
new_o orig13
git -C "$O_WT" remote remove origin 2>/dev/null || true
o_stage orig13 "$O_BRIEF" "$O_WT" >/dev/null
: > "$O_GITLOG"
out="$(o_launch orig13 "$O_WT")"
MAN13="$OBASE/state/remote-dispatch/$DID/manifest.json"
ck "T10o13a a no-origin launch records none and reaches the worker (the delayed-readfail control)" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ "$(o_state_field nb_rc)" = 0 ] \
      && [ "$(o_turns orig13)" = 1 ] \
      && python3 -c 'import json,sys;raise SystemExit(0 if json.load(open(sys.argv[1])).get("checkout_origin_hash")=="none" else 1)' "$MAN13" 2>/dev/null \
      && echo 0 || echo 1)"
rm -f "$OBASE/state/remote-dispatch/$DID/state.json"
: > "$O_GITLOG"; : > "$T/orig13.marker"; sleep 1
recv_o env O_ORIGIN_READ_FAIL=1 bash "$RECV" _run --dispatch-id "$DID" --name orig13 --manifest "$MAN13" >/dev/null 2>&1
ck "T10o13b a delayed _run origin read failure on a none-recorded manifest refuses with a terminal checkout diagnosis before any read or worker" \
   "$([ "$(o_state_field error)" = worktree-checkout-refused ] && [ "$(o_state_field nb_rc)" = 78 ] \
      && [ "$(o_state_field detail)" != "" ] && [ "$(o_turns orig13)" = 1 ] \
      && { [ ! -f "$OBASE/bg/orig13.started" ] || [ ! "$OBASE/bg/orig13.started" -nt "$T/orig13.marker" ]; } \
      && o_reads_ok 0 "$O_WT" "$O_TARGET" && echo 0 || echo 1)"
git -C "$O_WT" remote add origin "$O_TARGET" 2>/dev/null || true

# The quoted branch pattern is literal: a tampered manifest carrying a glob branch must not glob-match
# the checkout's real branch in the detached re-check.
new_o orig14
o_stage orig14 "$O_BRIEF" "$O_WT" >/dev/null
: > "$O_GITLOG"
out="$(o_launch orig14 "$O_WT")"
MAN14="$OBASE/state/remote-dispatch/$DID/manifest.json"
python3 - "$MAN14" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["branch"] = "*"
json.dump(d, open(p, "w"))
PY
rm -f "$OBASE/state/remote-dispatch/$DID/state.json"
: > "$O_GITLOG"; : > "$T/orig14.marker"; sleep 1
o_run orig14 "$MAN14"
ck "T10o14 a tampered manifest carrying a glob branch is matched literally at _run and refused with a terminal checkout diagnosis" \
   "$([ "$(o_state_field error)" = worktree-checkout-refused ] && [ "$(o_state_field nb_rc)" = 78 ] \
      && [ "$(o_state_field detail)" != "" ] && [ "$(o_turns orig14)" = 1 ] \
      && { [ ! -f "$OBASE/bg/orig14.started" ] || [ ! "$OBASE/bg/orig14.started" -nt "$T/orig14.marker" ]; } \
      && echo 0 || echo 1)"

# 10. Exact origin address with spaces and non-ASCII hashes on stdin, matches stage and manifest, and
#     never reaches the hash helper as an argv value.
ODD_ORIGIN="$ORIGSEC/target with space-ñ.git"; ln -sfn "$O_TARGET" "$ODD_ORIGIN"
git -C "$O_WT" remote set-url origin "$ODD_ORIGIN"
new_o orig12
: > "$ORIGSEC/py-args.log"
export O_ORIGIN_MARKER="$ODD_ORIGIN" O_ORIGIN_LEAK="$ORIGSEC/py-args.log"
: > "$O_GITLOG"
o_stage orig12 "$O_BRIEF" "$O_WT" >/dev/null
out="$(o_launch orig12 "$O_WT")"
MAN12="$OBASE/state/remote-dispatch/$DID/manifest.json"
unset O_ORIGIN_MARKER O_ORIGIN_LEAK
_o12_want="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest())' "$ODD_ORIGIN")"
_o12_stage="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("origin_hash"))' "$OBASE/state/remote-dispatch/$DID/stage.json" 2>/dev/null)"
_o12_man="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("checkout_origin_hash"))' "$MAN12" 2>/dev/null)"
ck "T10o12 an origin with spaces and non-ASCII hashes its exact address on stdin for stage and manifest without an argv address" \
   "$([ "$(jsonf outcome "$out")" = "launched" ] && [ "$_o12_stage" = "$_o12_want" ] && [ "$_o12_man" = "$_o12_want" ] \
      && [ ! -s "$ORIGSEC/py-args.log" ] && [ "$(o_turns orig12)" = 1 ] \
      && o_reads_ok 2 "$O_WT" "$ODD_ORIGIN" && echo 0 || echo 1)"
git -C "$O_WT" remote set-url origin "$O_TARGET"

# 11. A global $HOME/.gitconfig origin never overrides the local origin nor fabricates one for a
# none checkout at stage; an empty `url =` refuses as empty-origin (never hashed).
new_o orig15
printf '[remote "origin"]\n\turl = %s\n' "$O_PEER" > "$CELLH/.gitconfig"
git -C "$O_WT" remote set-url origin "$O_TARGET"
o_stage orig15 "$O_BRIEF" "$O_WT" >/dev/null
_o15_stage="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("origin_hash"))' "$OBASE/state/remote-dispatch/$DID/stage.json" 2>/dev/null)"
_o15_want="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest())' "$O_TARGET")"
ck "T10o15a a global \$HOME/.gitconfig origin does not override the checkout's local origin at stage" \
   "$([ "$_o15_stage" = "$_o15_want" ] && echo 0 || echo 1)"
git -C "$O_WT" remote remove origin
new_o orig15b
o_stage orig15b "$O_BRIEF" "$O_WT" >/dev/null
_o15b_stage="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("origin_hash"))' "$OBASE/state/remote-dispatch/$DID/stage.json" 2>/dev/null)"
ck "T10o15b a global \$HOME/.gitconfig does not fabricate an origin for a none checkout at stage" \
   "$([ "$_o15b_stage" = "none" ] && echo 0 || echo 1)"
rm -f "$CELLH/.gitconfig"
git -C "$O_WT" remote add origin "$O_TARGET"
new_o orig16
git -C "$O_WT" config remote.origin.url ''
_o16_c="$(python3 -c 'import base64,gzip,sys
sys.stdout.write(base64.b64encode(gzip.compress(open(sys.argv[1],"rb").read(),6)).decode())' "$O_BRIEF")"
recv_o bash "$RECV" stage-chunk --dispatch-id "$DID" --name orig16 --seq 0 --total 1 --brief-gz-b64 "$_o16_c" >/dev/null 2>&1
_o16_sha="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$O_BRIEF")"
out="$(recv_o bash "$RECV" stage --dispatch-id "$DID" --name orig16 --brief-sha256 "$_o16_sha" \
       --worktree "$O_WT" --branch fix/origin 2>/dev/null)"
ck "T10o16 an empty remote.origin.url is refused at stage as cannot-verify (empty-origin), never hashed" \
   "$(assert_refusal "$out" "cannot-verify" "repository destination unreadable" "empty-origin" \
      && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"
git -C "$O_WT" remote set-url origin "$O_TARGET"

# T10o16 extension: a trailing empty `url =` reset and a whitespace-only `url = "   "` also refuse
# at stage as cannot-verify (empty-origin), never hashed.
new_o orig16b
git -C "$O_WT" config --add remote.origin.url ''
out="$(o_stage orig16b "$O_BRIEF" "$O_WT" 2>/dev/null)"
ck "T10o16b a trailing empty url = reset after the target is refused at stage as cannot-verify (empty-origin), never hashing the earlier URL" \
   "$(assert_refusal "$out" "cannot-verify" "repository destination unreadable" "empty-origin" \
      && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"
git -C "$O_WT" config --replace-all remote.origin.url "$O_TARGET"
new_o orig16c
git -C "$O_WT" config remote.origin.url '   '
out="$(o_stage orig16c "$O_BRIEF" "$O_WT" 2>/dev/null)"
ck "T10o16c a whitespace-only remote.origin.url is refused at stage as cannot-verify (empty-origin), never hashed" \
   "$(assert_refusal "$out" "cannot-verify" "repository destination unreadable" "empty-origin" \
      && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"
git -C "$O_WT" remote set-url origin "$O_TARGET"

# T10o17 (#4152): valid [include]/config.worktree resolve the exact origin_hash at stage; broken ones
# and a vanished nested worktree `.git` refuse (no stage.json), never recorded as `none`.
_o_target_hash="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest())' "$O_TARGET")"

# (i) valid [include]
new_o orig17a
git -C "$O_WT" remote remove origin
printf '[remote "origin"]\n\turl = %s\n' "$O_TARGET" > "$ORIGSEC/valid-include.cfg"
git -C "$O_WT" config --add include.path "$ORIGSEC/valid-include.cfg"
out="$(o_stage orig17a "$O_BRIEF" "$O_WT" 2>/dev/null)"
_o17a_hash="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("origin_hash"))' "$OBASE/state/remote-dispatch/$DID/stage.json" 2>/dev/null)"
ck "T10o17a a valid [include] supplying the origin resolves the exact origin_hash at stage" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] && [ "$_o17a_hash" = "$_o_target_hash" ] && echo 0 || echo 1)"
git -C "$O_WT" config --unset-all include.path 2>/dev/null || true
git -C "$O_WT" remote add origin "$O_TARGET"

# valid config.worktree
new_o orig17b
git -C "$O_WT" remote remove origin
git -C "$O_WT" config extensions.worktreeConfig true
git -C "$O_WT" config --worktree remote.origin.url "$O_TARGET"
out="$(o_stage orig17b "$O_BRIEF" "$O_WT" 2>/dev/null)"
_o17b_hash="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("origin_hash"))' "$OBASE/state/remote-dispatch/$DID/stage.json" 2>/dev/null)"
ck "T10o17b a valid config.worktree supplying the origin resolves the exact origin_hash at stage" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] && [ "$_o17b_hash" = "$_o_target_hash" ] && echo 0 || echo 1)"
git -C "$O_WT" config --worktree --unset remote.origin.url 2>/dev/null || true
git -C "$O_WT" config --unset extensions.worktreeConfig 2>/dev/null || true
git -C "$O_WT" remote add origin "$O_TARGET"

# (ii) broken [include]
new_o orig17c
printf 'not valid [[[\n' > "$ORIGSEC/broken-include.cfg"
git -C "$O_WT" config --add include.path "$ORIGSEC/broken-include.cfg"
out="$(o_stage orig17c "$O_BRIEF" "$O_WT" 2>/dev/null)"
ck "T10o17c a broken [include] is refused at stage with no stage record, never none" \
   "$( ( assert_refusal "$out" "repo-target-refused" || assert_refusal "$out" "cannot-verify" ) \
      && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"
: > "$ORIGSEC/broken-include.cfg"
git -C "$O_WT" config --unset-all include.path 2>/dev/null || true
rm -f "$ORIGSEC/broken-include.cfg"

# broken config.worktree
new_o orig17d
git -C "$O_WT" config extensions.worktreeConfig true
_o_wt_gd="$(git -C "$O_WT" rev-parse --absolute-git-dir 2>/dev/null)"
[ -n "$_o_wt_gd" ] && [ -d "$_o_wt_gd" ] && printf 'not valid [[[\n' > "$_o_wt_gd/config.worktree"
out="$(o_stage orig17d "$O_BRIEF" "$O_WT" 2>/dev/null)"
ck "T10o17d a broken config.worktree is refused at stage with no stage record, never none" \
   "$( [ -n "$_o_wt_gd" ] && [ -d "$_o_wt_gd" ] && [ -f "$_o_wt_gd/config.worktree" ] \
      && ( assert_refusal "$out" "repo-target-refused" || assert_refusal "$out" "cannot-verify" ) \
      && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1 )"
[ -n "$_o_wt_gd" ] && rm -f "$_o_wt_gd/config.worktree"
git -C "$O_WT" config --unset extensions.worktreeConfig 2>/dev/null || true

# (iii) a nested linked worktree whose .git vanished under an enclosing primary with $O_TARGET refuses
# (no stage.json), never walking up to the primary's origin.
new_o orig17e
_o_primary="$ORIGSEC/primary"; rm -rf "$_o_primary"
git init -q "$_o_primary"
git -C "$_o_primary" checkout -q -b main 2>/dev/null || true
git -C "$_o_primary" -c user.email=t@t -c user.name=t commit -q --allow-empty -m primary 2>/dev/null
git -C "$_o_primary" remote add origin "$O_TARGET"
_o_nested="$_o_primary/.worktrees/nested-wt"
git -C "$_o_primary" worktree add -q -b fix/other "$_o_nested" main
rm -f "$_o_nested/.git"
git -C "$_o_primary" checkout -q -b fix/origin
out="$(o_stage orig17e "$O_BRIEF" "$_o_nested" 2>/dev/null)"
ck "T10o17e a nested linked worktree whose .git vanished is refused at stage with no stage record, never walking up to the primary" \
   "$(assert_refusal "$out" "repo-target-refused" \
      && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"

# T10o17f: legacy remotes/origin, branches/origin, url.<base>.insteadOf = origin, and remote.origin.vcs must never pass as `none`
git -C "$O_WT" remote remove origin
_o_cgd="$(git -C "$O_WT" rev-parse --git-common-dir 2>/dev/null)"
case "$_o_cgd" in /*) ;; *) _o_cgd="$O_WT/$_o_cgd" ;; esac
mkdir -p "$_o_cgd/remotes" "$_o_cgd/branches"
new_o orig17f
: > "$_o_cgd/remotes/origin"
out="$(o_stage orig17f "$O_BRIEF" "$O_WT" 2>/dev/null)"
_t10o17f_rem="$(assert_refusal "$out" "cannot-verify" "origin-read" \
   && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"
rm -f "$_o_cgd/remotes/origin"
new_o orig17f2
ln -s "$ORIGSEC/no-such-branch-remote" "$_o_cgd/branches/origin"
out="$(o_stage orig17f2 "$O_BRIEF" "$O_WT" 2>/dev/null)"
_t10o17f_br="$(assert_refusal "$out" "cannot-verify" "origin-read" \
   && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"
rm -f "$_o_cgd/branches/origin"
new_o orig17f3
git -C "$O_WT" config "url.${O_PEER}.insteadOf" origin
out="$(o_stage orig17f3 "$O_BRIEF" "$O_WT" 2>/dev/null)"
_t10o17f_io="$(assert_refusal "$out" "cannot-verify" "origin-read" \
   && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"
git -C "$O_WT" config --unset-all "url.${O_PEER}.insteadOf" 2>/dev/null || true
new_o orig17f4
git -C "$O_WT" config remote.origin.vcs helper
out="$(o_stage orig17f4 "$O_BRIEF" "$O_WT" 2>/dev/null)"
_t10o17f_vcs="$(assert_refusal "$out" "cannot-verify" "origin-read" \
   && [ ! -e "$OBASE/state/remote-dispatch/$DID/stage.json" ] && echo 0 || echo 1)"
git -C "$O_WT" config --unset-all remote.origin.vcs 2>/dev/null || true
git -C "$O_WT" remote add origin "$O_TARGET"
ck "T10o17f legacy remotes/origin, branches/origin, insteadOf=origin, and remote.origin.vcs refuse at stage with no stage record, never none" \
   "$([ "$_t10o17f_rem" -eq 0 ] && [ "$_t10o17f_br" -eq 0 ] && [ "$_t10o17f_io" -eq 0 ] && [ "$_t10o17f_vcs" -eq 0 ] && echo 0 || echo 1)"

# ══ T4703 — --reuse-worktree materialises a remote-only branch (#4703) ══════════════════════
# The branch exists only on origin: no local refs/heads/$BRANCH. The old `worktree add -- "$WT"
# "$BRANCH"` relied on git's DWIM remote guess, which follows remote.origin.fetch — a cell's
# single-branch clone maps only main, so the fetched remote-only branch does not resolve. The fix
# names refs/remotes/origin/$BRANCH explicitly with -b (not --track, which fails on that clone
# shape). A local branch with unpushed commits must still be checked out as-is (never reset to
# origin); an absent branch fails closed exit 5; a failed add rolls back the created branch.
echo "== T4703: --reuse-worktree remote-only branch, local preservation, fail-closed, rollback"
T47="$T/t4703"; mkdir -p "$T47"
ORIG47="$T47/origin.git"; git init -q --bare "$ORIG47"
git -C "$ORIG47" symbolic-ref HEAD refs/heads/main
SEED47="$T47/seed"; git init -q "$SEED47"
git -C "$SEED47" checkout -q -b main
git -C "$SEED47" -c user.email=t@t -c user.name=t commit -q --allow-empty -m seed47
git -C "$SEED47" remote add origin "$ORIG47"
git -C "$SEED47" push -q origin main
git -C "$SEED47" checkout -q -b fix/remote-only-4703 main
git -C "$SEED47" -c user.email=t@t -c user.name=t commit -q --allow-empty -m remote-one
REMOTE47_SHA="$(git -C "$SEED47" rev-parse HEAD)"
git -C "$SEED47" push -q origin fix/remote-only-4703
git -C "$SEED47" checkout -q -b fix/local-ahead-4703 main
git -C "$SEED47" -c user.email=t@t -c user.name=t commit -q --allow-empty -m origin-part
git -C "$SEED47" push -q origin fix/local-ahead-4703
git -C "$SEED47" checkout -q -b fix/rollback-4703 main
git -C "$SEED47" -c user.email=t@t -c user.name=t commit -q --allow-empty -m rollback-base
git -C "$SEED47" push -q origin fix/rollback-4703
git -C "$SEED47" checkout -q -b fix/mut-4703 main
git -C "$SEED47" -c user.email=t@t -c user.name=t commit -q --allow-empty -m mut-base
git -C "$SEED47" push -q origin fix/mut-4703
git -C "$SEED47" checkout -q main
mkdir -p "$CELLH/repos"
P47="$CELLH/repos/primary-4703"
# --single-branch is THE cell's clone shape (remote.origin.fetch maps only main), the fixture the
# pre-fix command failed on.
git clone -q --single-branch --branch main "$ORIG47" "$P47" 2>/dev/null
git -C "$P47" remote set-url origin "https://github.com/daniel-ospina/agent-infra-4703.git"
git -C "$P47" config "url.file://$ORIG47.insteadOf" "https://github.com/daniel-ospina/agent-infra-4703.git"
git -C "$P47" fetch -q origin
REPO47="daniel-ospina/agent-infra-4703"
printf 'brief for 4703\n' > "$T47/b47.md"

# 1. remote-only branch, lane name != branch name: materialise from origin without a local branch.
new_o t4703a
out="$(stage_brief lane-different "$T47/b47.md" --repo "$REPO47" --branch fix/remote-only-4703 --base main --reuse-worktree 2>/dev/null)"
WT47A="$P47/.worktrees/lane-different"
ck "T4703a --reuse-worktree stages a remote-only branch when the lane name differs from the branch (single-branch clone)" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] \
      && [ "$(jsonf worktree_outcome "$out")" = "worktree-reused-new-linked" ] \
      && [ "$(jsonf worktree "$out")" = "$WT47A" ] && echo 0 || echo 1)"
ck "T4703b the linked worktree is on refs/heads/fix/remote-only-4703 at the exact remote SHA (preserving the remote commit)" \
   "$([ "$(git -C "$WT47A" symbolic-ref -q HEAD 2>/dev/null)" = "refs/heads/fix/remote-only-4703" ] \
      && [ "$(git -C "$WT47A" rev-parse HEAD 2>/dev/null)" = "$REMOTE47_SHA" ] \
      && [ "$(git -C "$WT47A" log -1 --format=%s 2>/dev/null)" = "remote-one" ] \
      && echo 0 || echo 1)"

# 2. local branch ahead of origin: an existing local ref is reused untouched, never reset to origin.
new_o t4703b
git -C "$P47" fetch -q origin -- +refs/heads/fix/local-ahead-4703:refs/remotes/origin/fix/local-ahead-4703
_local47_base="$(git -C "$P47" rev-parse refs/remotes/origin/fix/local-ahead-4703)"
_local47_tree="$(git -C "$P47" rev-parse "$_local47_base^{tree}")"
_local47_new="$(printf 'local unpushed\n' | git -C "$P47" -c user.email=t@t -c user.name=t commit-tree "$_local47_tree" -p "$_local47_base")"
git -C "$P47" update-ref refs/heads/fix/local-ahead-4703 "$_local47_new"
out="$(stage_brief lane-local "$T47/b47.md" --repo "$REPO47" --branch fix/local-ahead-4703 --base main --reuse-worktree 2>/dev/null)"
WT47B="$P47/.worktrees/lane-local"
ck "T4703c --reuse-worktree preserves an existing local branch's unpushed commits (never resets to origin)" \
   "$([ "$(jsonf outcome "$out")" = "staged" ] \
      && [ "$(git -C "$WT47B" symbolic-ref -q HEAD 2>/dev/null)" = "refs/heads/fix/local-ahead-4703" ] \
      && [ "$(git -C "$WT47B" rev-parse HEAD 2>/dev/null)" = "$_local47_new" ] \
      && [ "$(git -C "$WT47B" log -1 --format=%s 2>/dev/null)" = "local unpushed" ] \
      && [ "$(git -C "$P47" rev-list --count refs/remotes/origin/fix/local-ahead-4703..refs/heads/fix/local-ahead-4703 2>/dev/null)" = "1" ] \
      && echo 0 || echo 1)"

# 3. absent locally and remotely: fail closed with exit 5.
new_o t4703c
out="$(stage_brief lane-absent "$T47/b47.md" --repo "$REPO47" --branch fix/absent-4703 --base main --reuse-worktree 2>/dev/null)"
_rc47=$?
ck "T4703d a branch absent locally and remotely fails closed with reuse-branch-not-found (exit 5)" \
   "$([ "$_rc47" -eq 5 ] && [ "$(jsonf outcome "$out")" = "reuse-branch-not-found" ] \
      && [ ! -e "$P47/.worktrees/lane-absent" ] \
      && ! git -C "$P47" rev-parse --verify --quiet refs/heads/fix/absent-4703 >/dev/null 2>&1 \
      && echo 0 || echo 1)"

# 4. failed worktree add on a remote-only branch: rollback with created_branch=1 removes the local branch
# and any worktree residue. The git shim simulates an interrupted add: it creates the branch ref (as git
# does before checkout) then exits 1, and delegates every other git call to the real binary.
export REAL_GIT
GITSHIM="$T47/gitshim"; mkdir -p "$GITSHIM"
cat > "$GITSHIM/git" <<'EOS'
#!/usr/bin/env bash
args=( "$@" )
is_add=0; i=0; repo=""; br=""
while [ "$i" -lt "${#args[@]}" ]; do
  a="${args[$i]}"
  if [ "$a" = "-C" ]; then i=$((i + 1)); repo="${args[$i]:-}"; fi
  if [ "$a" = "worktree" ] && [ "${args[$((i + 1))]:-}" = "add" ]; then is_add=1; fi
  i=$((i + 1))
done
if [ "$is_add" = 1 ]; then
  i=0
  while [ "$i" -lt "${#args[@]}" ]; do
    a="${args[$i]}"
    if [ "$a" = "-b" ]; then i=$((i + 1)); br="${args[$i]:-}"; fi
    i=$((i + 1))
  done
  start="${args[$(( ${#args[@]} - 1 ))]}"
  if [ -n "$repo" ] && [ -n "$br" ] && [ -n "$start" ]; then
    oid="$("${REAL_GIT:?}" -C "$repo" rev-parse --verify "$start" 2>/dev/null)" || oid=""
    if [ -n "$oid" ]; then "${REAL_GIT:?}" -C "$repo" update-ref "refs/heads/$br" "$oid" 2>/dev/null || true; fi
  fi
  exit 1
fi
exec "${REAL_GIT:?}" "$@"
EOS
chmod 755 "$GITSHIM/git"
new_o t4703d
out="$(PATH="$GITSHIM:$PATH" stage_brief lane-rollback "$T47/b47.md" --repo "$REPO47" --branch fix/rollback-4703 --base main --reuse-worktree 2>/dev/null)"
_rc47=$?
ck "T4703e a failed worktree add on a remote-only branch rolls back (created_branch=1): no stray branch, path or worktree record" \
   "$([ "$_rc47" -eq 78 ] && [ "$(jsonf outcome "$out")" = "cannot-verify" ] \
      && [ ! -e "$P47/.worktrees/lane-rollback" ] \
      && ! git -C "$P47" rev-parse --verify --quiet refs/heads/fix/rollback-4703 >/dev/null 2>&1 \
      && [ -n "$(git -C "$P47" rev-parse --verify --quiet refs/remotes/origin/fix/rollback-4703 2>/dev/null)" ] \
      && ! git -C "$P47" worktree list --porcelain 2>/dev/null | grep -F "$P47/.worktrees/lane-rollback" >/dev/null 2>&1 \
      && echo 0 || echo 1)"

# 5. mutation attribution: on a copy with the -b arm reverted to the pre-fix command, the
# remote-only lane must fail; the shipped receiver stages it on the same fixture.
MUTROOT47="$T47/mut"; mkdir -p "$MUTROOT47/scripts/orchestrator-harness"
ln -s "$(cd "$HERE/.." && pwd -P)/lib" "$MUTROOT47/scripts/lib"
MUTRECV47="$MUTROOT47/scripts/orchestrator-harness/cell-dispatch-recv.sh"
cp "$RECV" "$MUTRECV47"
python3 - "$MUTRECV47" <<'PY' || bad "T4703f mutation could not be applied"
import sys
p = sys.argv[1]
s = open(p).read()
old = 'git -C "$PRIMARY" worktree add -b "$BRANCH" -- "$WT" "refs/remotes/origin/$BRANCH" >/dev/null 2>&1'
new = 'git -C "$PRIMARY" worktree add -- "$WT" "$BRANCH" >/dev/null 2>&1'
if s.count(old) != 1:
    sys.stderr.write("mutation site not found exactly once (%d)\n" % s.count(old))
    raise SystemExit(1)
open(p, "w").write(s.replace(old, new))
PY
_b47="$(python3 -c 'import base64,gzip,sys;sys.stdout.write(base64.b64encode(gzip.compress(open(sys.argv[1],"rb").read(),6)).decode())' "$T47/b47.md")"
_sha47="$(python3 -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$T47/b47.md")"
new_o t4703mut
DID47M1="aabbccdd11223355"
recv bash "$MUTRECV47" stage-chunk --dispatch-id "$DID47M1" --name mutation-lane --seq 0 --total 1 \
     --brief-gz-b64 "$_b47" >/dev/null 2>&1
mout="$(recv bash "$MUTRECV47" stage --dispatch-id "$DID47M1" --name mutation-lane --brief-sha256 "$_sha47" \
        --repo "$REPO47" --branch fix/mut-4703 --base main --reuse-worktree 2>/dev/null)"
mrc=$?
_mut47_left=0
git -C "$P47" rev-parse --verify --quiet refs/heads/fix/mut-4703 >/dev/null 2>&1 && _mut47_left=1
new_o t4703mut2
DID47M2="aabbccdd11223366"
recv bash "$RECV" stage-chunk --dispatch-id "$DID47M2" --name mutation-lane --seq 0 --total 1 \
     --brief-gz-b64 "$_b47" >/dev/null 2>&1
cout="$(recv bash "$RECV" stage --dispatch-id "$DID47M2" --name mutation-lane --brief-sha256 "$_sha47" \
        --repo "$REPO47" --branch fix/mut-4703 --base main --reuse-worktree 2>/dev/null)"
crc=$?
ck "T4703f mutation attribution: reverting the -b arm reddens the remote-only case while the shipped receiver stages it" \
   "$([ "$crc" -eq 0 ] && [ "$(jsonf outcome "$cout")" = "staged" ] \
      && [ "$mrc" -eq 78 ] && [ "$(jsonf outcome "$mout")" = "cannot-verify" ] \
      && [ "$(jsonf detail "$mout")" = "git worktree add failed for reuse" ] \
      && [ "$_mut47_left" -eq 0 ] && echo 0 || echo 1)"

# ── #2329: _recv_find_repo refuses an enclosing outer checkout even without GIT_CEILING_DIRECTORIES ──
OUTER2329="$T/outer-2329"
mkdir -p "$OUTER2329/cell/repos/plain" "$OUTER2329/o"
: > "$OUTER2329/cell/keys.env"
git -C "$OUTER2329" init -q -b main
git -C "$OUTER2329" remote add origin https://github.com/daniel-ospina/outer-2329.git
printf 'outer checkout test\n' > "$OUTER2329/b2329.md"
_b2329="$(gzip -c "$OUTER2329/b2329.md" | base64 | tr -d '\n')"
_sha2329="$(shasum -a 256 "$OUTER2329/b2329.md" 2>/dev/null | awk '{print $1}')"
[ -n "$_sha2329" ] || _sha2329="$(sha256sum "$OUTER2329/b2329.md" | awk '{print $1}')"
_did2329="2329000011112222"
env -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE -u GIT_CEILING_DIRECTORIES \
    -u O_WORK -u ENV_FILE -u AGENT_INFRA_PATH \
    CELL_HOME="$OUTER2329/cell" RECV_HARNESS_DIR="$FH" O="$OUTER2329/o" TMUX_TMPDIR="$TMPDIR_RECV" \
    bash "$RECV" stage-chunk --dispatch-id "$_did2329" --name outer-lane --seq 0 --total 1 \
    --brief-gz-b64 "$_b2329" >/dev/null 2>&1
_out2329="$(env -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE -u GIT_CEILING_DIRECTORIES \
    -u O_WORK -u ENV_FILE -u AGENT_INFRA_PATH \
    CELL_HOME="$OUTER2329/cell" RECV_HARNESS_DIR="$FH" O="$OUTER2329/o" TMUX_TMPDIR="$TMPDIR_RECV" \
    bash "$RECV" stage --dispatch-id "$_did2329" --name outer-lane --brief-sha256 "$_sha2329" \
    --repo daniel-ospina/outer-2329 --branch fix/x --base main 2>/dev/null)"
_rc2329=$?
ck "T2329 _recv_find_repo refuses enclosing outer repo even when GIT_CEILING_DIRECTORIES is unset (rc=$_rc2329 outcome=$(jsonf outcome "$_out2329"))" \
   "$([ "$_rc2329" -eq 5 ] && [ "$(jsonf outcome "$_out2329")" = "repo-checkout-not-found" ] && echo 0 || echo 1)"

# T2329b: nested candidate WITH a `.git` file pointing at the enclosing outer repo (core.worktree=$OUTER2329b)
# so `[ -e "$cand/.git" ]` is true and only `[ "$top" = "$root" ]` inside `_wt_exact_root` stops admission.
OUTER2329B="$T/outer-2329b"
mkdir -p "$OUTER2329B/cell/repos/spoof" "$OUTER2329B/o"
: > "$OUTER2329B/cell/keys.env"
git -C "$OUTER2329B" init -q -b main
git -C "$OUTER2329B" remote add origin https://github.com/daniel-ospina/outer-2329b.git
git -C "$OUTER2329B" config http.proxy "http://127.0.0.1:9"
OUTER2329B_PHYS="$(cd "$OUTER2329B" && pwd -P)"
git -C "$OUTER2329B" config core.worktree "$OUTER2329B_PHYS"
printf 'gitdir: %s/.git\n' "$OUTER2329B_PHYS" > "$OUTER2329B/cell/repos/spoof/.git"
printf 'outer spoof checkout test\n' > "$OUTER2329B/b2329b.md"
_b2329b="$(gzip -c "$OUTER2329B/b2329b.md" | base64 | tr -d '\n')"
_sha2329b="$(shasum -a 256 "$OUTER2329B/b2329b.md" 2>/dev/null | awk '{print $1}')"
[ -n "$_sha2329b" ] || _sha2329b="$(sha256sum "$OUTER2329B/b2329b.md" | awk '{print $1}')"
_did2329b="2329000011113333"
env -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE -u GIT_CEILING_DIRECTORIES \
    -u O_WORK -u ENV_FILE -u AGENT_INFRA_PATH \
    CELL_HOME="$OUTER2329B/cell" RECV_HARNESS_DIR="$FH" O="$OUTER2329B/o" TMUX_TMPDIR="$TMPDIR_RECV" \
    bash "$RECV" stage-chunk --dispatch-id "$_did2329b" --name spoof-lane --seq 0 --total 1 \
    --brief-gz-b64 "$_b2329b" >/dev/null 2>&1
_out2329b="$(env -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE -u GIT_CEILING_DIRECTORIES \
    -u O_WORK -u ENV_FILE -u AGENT_INFRA_PATH \
    CELL_HOME="$OUTER2329B/cell" RECV_HARNESS_DIR="$FH" O="$OUTER2329B/o" TMUX_TMPDIR="$TMPDIR_RECV" \
    bash "$RECV" stage --dispatch-id "$_did2329b" --name spoof-lane --brief-sha256 "$_sha2329b" \
    --repo daniel-ospina/outer-2329b --branch fix/x --base main 2>/dev/null)"
_rc2329b=$?
ck "T2329b _recv_find_repo refuses nested spoof dir carrying .git pointing to enclosing outer repo (rc=$_rc2329b outcome=$(jsonf outcome "$_out2329b"))" \
   "$([ -e "$OUTER2329B/cell/repos/spoof/.git" ] && [ "$_rc2329b" -eq 5 ] && [ "$(jsonf outcome "$_out2329b")" = "repo-checkout-not-found" ] && echo 0 || echo 1)"

# Mutation attribution: removing `[ "$top" = "$root" ]` from `_wt_exact_root` admits spoof!
MUT2329_DIR="$T/mut-2329/scripts/orchestrator-harness"
mkdir -p "$MUT2329_DIR"
ln -s "$(cd "$HERE/.." && pwd -P)/lib" "$T/mut-2329/scripts/lib"
MUT2329_RECV="$MUT2329_DIR/cell-dispatch-recv.sh"
sed 's/\[ "\$top" = "\$root" \] || { _WT_ROOT_ERR="nested-worktree-path"; return 1; }/: # mutated/' "$RECV" > "$MUT2329_RECV"
_out2329m="$(env -u GIT_DIR -u GIT_CONFIG_GLOBAL -u GIT_WORK_TREE -u GIT_CEILING_DIRECTORIES \
    -u O_WORK -u ENV_FILE -u AGENT_INFRA_PATH \
    CELL_HOME="$OUTER2329B/cell" RECV_HARNESS_DIR="$FH" O="$OUTER2329B/o" TMUX_TMPDIR="$TMPDIR_RECV" \
    bash "$MUT2329_RECV" stage --dispatch-id "$_did2329b" --name spoof-lane --brief-sha256 "$_sha2329b" \
    --repo daniel-ospina/outer-2329b --branch fix/x --base main 2>/dev/null)"
_rc2329m=$?
ck "T2329c MUT: deleting [ \"\$top\" = \"\$root\" ] lets spoof pass _recv_find_repo (rc=$_rc2329m outcome=$(jsonf outcome "$_out2329m"))" \
   "$([ "$(jsonf outcome "$_out2329m")" != "repo-checkout-not-found" ] && echo 0 || echo 1)"

# ── T4952: additive --surface t3 probe/stage/launch/verify (#4952) ──────────────────────────
T3R="$T/t4952"
mkdir -p "$T3R/cell/repos/demo" "$T3R/o/bg" "$T3R/o/state" "$T3R/h"
: > "$T3R/cell/keys.env"
git -C "$T3R/cell/repos/demo" init -q -b main
git -C "$T3R/cell/repos/demo" remote add origin https://github.com/daniel-ospina/demo.git
git -C "$T3R/cell/repos/demo" config user.email t@example.com
git -C "$T3R/cell/repos/demo" config user.name t
printf 'hi\n' > "$T3R/cell/repos/demo/README.md"
git -C "$T3R/cell/repos/demo" add README.md
git -C "$T3R/cell/repos/demo" commit -q -m init
git -C "$T3R/cell/repos/demo" update-ref refs/remotes/origin/main HEAD
git init -q --bare "$T3R/remote.git"
git -C "$T3R/cell/repos/demo" push -q "$T3R/remote.git" main
git -C "$T3R/cell/repos/demo" remote set-url origin "https://github.com/daniel-ospina/demo.git"
git -C "$T3R/cell/repos/demo" config "url.file://$T3R/remote.git.insteadOf" "https://github.com/daniel-ospina/demo.git"
git -C "$T3R/cell/repos/demo" fetch -q origin

# Minimal harness directory symlinking real helpers + stub t3-lane-dispatch.sh
for f in nonblocking-dispatch.sh wt-lifecycle.sh lane-env.sh key-gate.sh repo-target.sh repo-slug.sh disk-floor.sh spawn-gate.sh; do
  if [ -f "$FH/$f" ]; then
    ln -s "$FH/$f" "$T3R/h/$f"
  elif [ -f "$HERE/$f" ]; then
    ln -s "$HERE/$f" "$T3R/h/$f"
  fi
done
cat > "$T3R/h/t3-lane-dispatch.sh" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --probe)
    printf '{"eligible":true,"reason":"","t3_version":"t3 v0.1.16","environment_id":"env-4952","connect_reachable":true,"lan_enabled":false,"provider":"pi","provider_enabled":true}\n'
    exit 0 ;;
  --status)
    if [ "${T3_STUB_TERMINAL:-0}" = "1" ]; then
      printf '{"threadId":"mcp:4952","status":"completed","waitingForInput":false,"reconciliationGap":"Conditional T3 action unavailable"}\n'
      exit 0
    fi
    printf '{"surface":"t3","name":"%s","threadId":"%s","runId":"run:4952","link":"https://app.t3.codes/t/4952","worktreePath":"/tmp/wt-4952","waitingForInput":true,"status":"needs_input"}\n' "${2:-}" "${T3_STUB_TID:-mcp:4952}"
    exit 0 ;;
  *)
    if [ "${T3_STUB_EMPTY_TID:-0}" = "1" ]; then
      printf '{}\n'
      exit 0
    fi
    printf '{"surface":"t3","name":"headed-1","threadId":"mcp:4952","runId":"run:4952","link":"https://app.t3.codes/t/4952"}\n'
    exit 0 ;;
esac
SH
chmod +x "$T3R/h/t3-lane-dispatch.sh"

_t3_probe="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" bash "$RECV" probe 2>/dev/null)"
ck "T4952a probe reports t3_headed_ready=true while keeping protocol_version=1" \
  "$([ "$(jsonf protocol_version "$_t3_probe")" = "1" ] && [ "$(jsonf t3_headed_ready "$_t3_probe")" = "True" ] && echo 0 || echo 1)"

_t3_bad_surf="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" bash "$RECV" probe --surface bogus 2>/dev/null)"; _t3_bs_rc=$?
ck "T4952b invalid --surface rejected rc=2" \
  "$([ "$_t3_bs_rc" -eq 2 ] && [ "$(jsonf outcome "$_t3_bad_surf")" = "usage" ] && echo 0 || echo 1)"

_t3_did="4952000011112222"
printf 'brief content\n' > "$T3R/b.md"
_t3_b64="$(gzip -c "$T3R/b.md" | base64 | tr -d '\n')"
_t3_sha="$(shasum -a 256 "$T3R/b.md" 2>/dev/null | awk '{print $1}')"
[ -n "$_t3_sha" ] || _t3_sha="$(sha256sum "$T3R/b.md" | awk '{print $1}')"

_t3_stg="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" \
  bash "$RECV" stage --surface t3 --dispatch-id "$_t3_did" --name headed-1 \
  --brief-sha256 "$_t3_sha" --brief-gz-b64 "$_t3_b64" \
  --repo daniel-ospina/demo --branch feat/4952-t3 --base main 2>/dev/null)"; _t3_stg_rc=$?
_t3_bp="$(jsonf brief_path "$_t3_stg")"
_t3_wt="$(jsonf worktree "$_t3_stg")"
ck "T4952c surface=t3 stage validates repo/branch/base without creating a competing worktree (rc=$_t3_stg_rc)" \
  "$([ "$_t3_stg_rc" -eq 0 ] && [ "$(jsonf outcome "$_t3_stg")" = "staged" ] && \
     [ "$(jsonf surface "$_t3_stg")" = "t3" ] && [ "$(jsonf worktree_outcome "$_t3_stg")" = "t3-project-ready" ] && \
     [ ! -e "$T3R/cell/repos/demo/.worktrees/headed-1" ] && echo 0 || echo 1)"

_t3_lch="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" \
  bash "$RECV" launch --surface t3 --dispatch-id "$_t3_did" --name headed-1 \
  --worktree "$_t3_wt" --brief-path "$_t3_bp" --branch feat/4952-t3 2>/dev/null)"; _t3_lch_rc=$?
ck "T4952d surface=t3 launch emits thread_id and thread_link (rc=$_t3_lch_rc)" \
  "$([ "$_t3_lch_rc" -eq 0 ] && [ "$(jsonf outcome "$_t3_lch")" = "launched" ] && \
     [ "$(jsonf thread_id "$_t3_lch")" = "mcp:4952" ] && echo 0 || echo 1)"

_t3_ver="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" \
  bash "$RECV" verify --dispatch-id "$_t3_did" --name headed-1 2>/dev/null)"; _t3_ver_rc=$?
ck "T4952e surface=t3 verify reports run-live with waiting_for_input=true (rc=$_t3_ver_rc)" \
  "$([ "$_t3_ver_rc" -eq 0 ] && [ "$(jsonf outcome "$_t3_ver")" = "run-live" ] && \
     [ "$(jsonf t3_status "$_t3_ver")" = "needs_input" ] && [ "$(jsonf waiting_for_input "$_t3_ver")" = "True" ] && echo 0 || echo 1)"

_t3_terminal="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" T3_STUB_TERMINAL=1 \
  bash "$RECV" verify --dispatch-id "$_t3_did" --name headed-1 2>/dev/null)"; _t3_terminal_rc=$?
ck "T5085 terminal handoff reports the conditional action gap" \
  "$([ "$_t3_terminal_rc" -eq 0 ] && [ "$(jsonf outcome "$_t3_terminal")" = "run-terminal" ] && \
     [ "$(jsonf reconciliation_gap "$_t3_terminal")" = "Conditional T3 action unavailable" ] && echo 0 || echo 1)"

_t3_didf="4952000011113333"
_t3_stgf="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" \
  bash "$RECV" stage --surface t3 --dispatch-id "$_t3_didf" --name headed-f \
  --brief-sha256 "$_t3_sha" --brief-gz-b64 "$_t3_b64" \
  --repo daniel-ospina/demo --branch feat/4952-t3f --base main 2>/dev/null)"; _t3_stgf_rc=$?
_t3_bpf="$(jsonf brief_path "$_t3_stgf")"
_t3_wtf="$(jsonf worktree "$_t3_stgf")"
git -C "$T3R/cell/repos/demo" config http.proxy "http://127.0.0.1:9"
git -C "$T3R/cell/repos/demo" remote set-url origin "https://github.com/daniel-ospina/other.git"
_t3_lchf="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" \
  bash "$RECV" launch --surface t3 --dispatch-id "$_t3_didf" --name headed-f \
  --worktree "$_t3_wtf" --brief-path "$_t3_bpf" --branch feat/4952-t3f 2>/dev/null)"; _t3_lchf_rc=$?
git -C "$T3R/cell/repos/demo" remote set-url origin "https://github.com/daniel-ospina/demo.git"
ck "T4952f surface=t3 launch refuses changed origin between stage and launch with no manifest (rc=$_t3_lchf_rc stg_rc=$_t3_stgf_rc)" \
  "$([ "$_t3_stgf_rc" -eq 0 ] && [ "$_t3_lchf_rc" -eq 72 ] && [ "$(jsonf outcome "$_t3_lchf")" = "repo-target-refused" ] && \
     [ ! -f "$T3R/o/state/remote-dispatch/$_t3_didf/manifest.json" ] && echo 0 || echo 1)"

_t3_verg="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" T3_STUB_TID="mcp:other" \
  bash "$RECV" verify --dispatch-id "$_t3_did" --name headed-1 2>/dev/null)"; _t3_verg_rc=$?
ck "T4952g surface=t3 verify refuses cross-run flat-file threadId mismatch (rc=$_t3_verg_rc)" \
  "$([ "$_t3_verg_rc" -eq 0 ] && [ "$(jsonf outcome "$_t3_verg")" = "inconclusive" ] && \
     [ "$(jsonf thread_id_mismatch "$_t3_verg")" = "True" ] && echo 0 || echo 1)"

_t3_didh="4952000011114444"
_t3_stgh="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" \
  bash "$RECV" stage --surface t3 --dispatch-id "$_t3_didh" --name headed-h \
  --brief-sha256 "$_t3_sha" --brief-gz-b64 "$_t3_b64" \
  --repo daniel-ospina/demo --branch feat/4952-t3h --base main 2>/dev/null)"
_t3_bph="$(jsonf brief_path "$_t3_stgh")"
_t3_wth="$(jsonf worktree "$_t3_stgh")"
_t3_lchh="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" T3_STUB_EMPTY_TID=1 \
  bash "$RECV" launch --surface t3 --dispatch-id "$_t3_didh" --name headed-h \
  --worktree "$_t3_wth" --brief-path "$_t3_bph" --branch feat/4952-t3h 2>/dev/null)"; _t3_lchh_rc=$?
ck "T4952h surface=t3 launch with rc=0 and no threadId fails closed rc=78 cannot-verify (rc=$_t3_lchh_rc)" \
  "$([ "$_t3_lchh_rc" -eq 78 ] && [ "$(jsonf outcome "$_t3_lchh")" = "cannot-verify" ] && \
     [ "$(jsonf gate_rc "$_t3_lchh")" = "78" ] && echo 0 || echo 1)"

_t3_didi="4952000011115555"
_t3_stgi="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" \
  bash "$RECV" stage --surface t3 --dispatch-id "$_t3_didi" --name headed-i \
  --brief-sha256 "$_t3_sha" --brief-gz-b64 "$_t3_b64" \
  --repo daniel-ospina/demo --branch feat/4952-t3i --base main 2>/dev/null)"
_t3_bpi="$(jsonf brief_path "$_t3_stgi")"
_t3_wti="$(jsonf worktree "$_t3_stgi")"
ln -s "$T3R/b.md" "$T3R/o/bg/headed-i.t3.json"
_t3_lchi="$(CELL_HOME="$T3R/cell" RECV_HARNESS_DIR="$T3R/h" O="$T3R/o" \
  bash "$RECV" launch --surface t3 --dispatch-id "$_t3_didi" --name headed-i \
  --worktree "$_t3_wti" --brief-path "$_t3_bpi" --branch feat/4952-t3i 2>/dev/null)"; _t3_lchi_rc=$?
rm -f "$T3R/o/bg/headed-i.t3.json"
ck "T4952i surface=t3 launch refuses symlinked flat t3 state record (rc=$_t3_lchi_rc)" \
  "$([ "$_t3_lchi_rc" -eq 78 ] && [ "$(jsonf outcome "$_t3_lchi")" = "cannot-verify" ] && echo 0 || echo 1)"

# ── T4967: _recv_find_repo prefers <repo>-main and <repo> over suffixed legacy clones (#4967) ──
T4967="$T/t4967"
mkdir -p "$T4967/cell" "$T4967/o/bg" "$T4967/o/state"
: > "$T4967/cell/keys.env"
_mk4967_repo() { # <dir> <slug>
  local d="$1" slug="$2" bare="$T4967/remote-${2##*/}.git"
  mkdir -p "$d"
  git -C "$d" init -q -b main
  git -C "$d" config user.email t@example.com
  git -C "$d" config user.name t
  printf 'hi\n' > "$d/README.md"
  git -C "$d" add README.md
  git -C "$d" commit -q -m init
  if [ ! -d "$bare" ]; then
    git init -q --bare "$bare"
    git -C "$d" remote add origin "$bare"
    git -C "$d" push -q origin main
  fi
  git -C "$d" remote set-url origin "https://github.com/$slug.git" 2>/dev/null \
    || git -C "$d" remote add origin "https://github.com/$slug.git"
  git -C "$d" config "url.file://$bare.insteadOf" "https://github.com/$slug.git"
  git -C "$d" fetch -q origin
}
_mk4967_repo "$T4967/cell/tortoise-legacy-20261105" "daniel-ospina/tortoise"
_mk4967_repo "$T4967/cell/tortoise" "daniel-ospina/tortoise"
_mk4967_repo "$T4967/cell/agent-infra" "daniel-ospina/agent-infra"
_mk4967_repo "$T4967/cell/agent-infra-main" "daniel-ospina/agent-infra"

_st4967a="$(LC_ALL=C CELL_HOME="$T4967/cell" RECV_HARNESS_DIR="$T3R/h" O="$T4967/o" \
  bash "$RECV" stage --surface t3 --dispatch-id 4967000011110001 --name t4967a \
  --brief-sha256 "$_t3_sha" --brief-gz-b64 "$_t3_b64" \
  --repo daniel-ospina/tortoise --branch feat/4967-a --base main 2>/dev/null)"; _rc4967a=$?
_wt4967a="$(jsonf worktree "$_st4967a")"
ck "T4967a _recv_find_repo picks exact tortoise over tortoise-legacy-20261105 (rc=$_rc4967a wt=$_wt4967a)" \
  "$([ "$_rc4967a" -eq 0 ] && [ "$_wt4967a" = "$T4967/cell/tortoise" ] && echo 0 || echo 1)"

_st4967b="$(LC_ALL=C CELL_HOME="$T4967/cell" RECV_HARNESS_DIR="$T3R/h" O="$T4967/o" \
  bash "$RECV" stage --surface t3 --dispatch-id 4967000011110002 --name t4967b \
  --brief-sha256 "$_t3_sha" --brief-gz-b64 "$_t3_b64" \
  --repo daniel-ospina/agent-infra --branch feat/4967-b --base main 2>/dev/null)"; _rc4967b=$?
_wt4967b="$(jsonf worktree "$_st4967b")"
ck "T4967b _recv_find_repo prefers agent-infra-main over agent-infra (rc=$_rc4967b wt=$_wt4967b)" \
  "$([ "$_rc4967b" -eq 0 ] && [ "$_wt4967b" = "$T4967/cell/agent-infra-main" ] && echo 0 || echo 1)"

echo
echo "── results: $PASS passed, $FAIL failed ──"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
