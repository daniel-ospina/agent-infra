#!/usr/bin/env bash
# cell-dispatch-recv.sh — the FORCED-COMMAND remote entrypoint for cloud-cell lane dispatch
# (agent-infra#4386). One tracked, uid-owned receiver, invoked over `cmux vm exec` as
#
#     bash <this file> <subcommand> [--flag value]…
#
# with a POSITIONAL ARGV and NO `sh -c` ANYWHERE. That shape is the whole security argument: the host
# client (`tools/fleet/remote_dispatch.py`) never builds a shell string out of caller data, so the
# caller's `name`/`branch`/`provider` can only ever be a VALUE in a slot this file validates — never a
# token the shell re-parses. It is the OpenBSD `sshd(8)` `command="…"` bastion pattern, adapted: one
# fixed remote program, argv-typed parameters, stdin dropped by the transport.
#
# ── WHY A RECEIVER AND NOT "JUST RUN nonblocking-dispatch.sh OVER exec" ─────────────────────────
# Measured on the cells (2026-12-09, `pi-cell-4`): a bare `cmux vm exec … nonblocking-dispatch.sh`
# inherits a BROKEN environment and an unhelpful exit contract.
#   * `cmux vm exec` hands over `HOME=/home/ubuntu`, a directory that does not exist on the image, so
#     `gh`, `git`'s credential helper and `pi`'s own `auth.json` lookup all miss. `cell-home.sh` is the
#     ONE derivation of a cell's home (agent-infra#3453); this file runs it for every subcommand and
#     exports the result BEFORE anything else reads `$HOME`.
#   * A dispatched lane needs credentials, and the only honest source is the box's own
#     `${CELL_HOME}/keys.env`, sourced at TOP LEVEL (`lane-env.sh` explains why a function scope
#     evaporates `declare -x`). The precedence restore below keeps the CALLER's `(provider, model)`
#     over the file's, because a file must not silently re-target what the caller asked for.
#   * The launcher multiplexes EARLY gate refusals and non-gate start failures onto foreground exit
#     `75`. `tortoise`/`agent-infra` `#3161` and `FA5` pin that exit contract, so it is NOT changed
#     here; instead this file records the launcher's real status in a per-dispatch `state.json` and the
#     host disambiguates via the worker's own `.rc` plus `not agent_ran` (`[timeout] agent pid=`).
#
# ── STATE ISOLATION: WHY `$O/state/remote-dispatch/<dispatch_id>/` ────────────────────────────
# `nonblocking-dispatch.sh` owns the FLAT `$O/bg/<name>.{pid,rc,log,cap,end}` namespace and every
# reader in the fleet (`pr-doctor.py`, `lane-artifacts.sh`, `spawn-gate.sh`) assumes exactly one
# producer for it. A second writer there would make "which run wrote this `.rc`?" unanswerable — the
# stale-cross-run spoofing class. So EVERYTHING this receiver writes lives under its own
# `dispatch_id`, and the only flat files touched are the launcher's own, through the launcher.
#
# ── INVARIANTS THIS FILE MUST NOT BREAK ───────────────────────────────────────────────────────
#   1. `exec 3>&1 1>&2` in every JSON subcommand. `repo-target.sh`, `git worktree add`, `keys.env`,
#      `systemd-run` and `tmux` all print to stdout; without the split, ANY of them corrupts the RPC
#      JSON and the host reads an unparseable answer. Only the final object goes to `>&3`.
#   2. `3>&-` on EVERY detached spawn. A freshly started `tmux` server inherits our fds as the daemon's
#      stdio; if it holds fd 3 the host's read never sees EOF and the whole call dies on its timeout
#      (measured live, `#4386` C2). Closing it on the spawn is the fix, and it is not optional.
#   3. Bash 3.2. No `declare -A`, no `${x,,}`, no `mapfile`, no `&>>`, no `wait -n`. No `readlink -f`,
#      no `stat -c`, no `date -d`, no `setsid`, no `/proc/…`, no bare `timeout` — the same file runs on
#      the macOS box and on a Linux cell, and a trap proven only on one of them is not proven.
#   4. No UPPERCASE `NAME=<70..89>` declaration outside the refusal namespace. The codes this file
#      REPORTS are the launcher's/gates'; it declares none of its own, so `spawn-gate.test.sh`'s
#      declarer scan sees nothing here to claim.
#
# Subcommands: probe · stage-chunk · stage · launch · _run · verify
# Optional `--surface headless|t3` routes cloud-cell launches through `t3-lane-dispatch.sh` (#4952)
# without changing the default headless wire protocol (`RECV_PROTOCOL_VERSION` stays 1).
set -u

# ── the wire version. A host that speaks a different number is REFUSED before any mutation, so a
# half-upgraded fleet fails closed (`cell-skew`) instead of running a protocol it does not share.
RECV_PROTOCOL_VERSION=1

# ── the self path, portably, and only when it NAMES A FILE ────────────────────────────────────
# `readlink -f` is absent on macOS's userland by default; `cd && pwd -P` is the portable physical
# resolution the rest of this tree uses. A piped start (`… | bash -s`) has no `BASH_SOURCE`, and
# `dirname ""` is `.` — i.e. the CWD — so a self path that does not exist is treated as ABSENT rather
# than silently trusted (cell-home.sh's header records that shape).
_SELF="${BASH_SOURCE[0]:-}"
[ -f "$_SELF" ] || _SELF=""
_RECV_DIR=""
if [ -n "$_SELF" ]; then
  _RECV_DIR="$(cd "$(dirname "$_SELF")" 2>/dev/null && pwd -P)" || _RECV_DIR=""
fi
SELF_ABS=""
if [ -n "$_RECV_DIR" ] && [ -n "$_SELF" ]; then SELF_ABS="$_RECV_DIR/$(basename "$_SELF")"; fi

# ── stdout isolation helpers ─────────────────────────────────────────────────────────────────
# FD 3 is the ONLY channel a JSON subcommand may answer on. `_j` builds a single JSON object from
# `type:key value` pairs; the typing prefix is how a boolean/number stays a JSON boolean/number
# instead of becoming the strings "1"/"0" (a caller that does `if not resp["agent_started"]` must not
# read `"False"`, which is truthy).
_j() {
  python3 -c '
import json, sys
a = sys.argv[1:]
d = {}
for i in range(0, len(a) - 1, 2):
    k = a[i]
    v = a[i + 1]
    if k.startswith("raw:"):
        d[k[4:]] = json.loads(v) if v != "" else None
    elif k.startswith("int:"):
        d[k[4:]] = int(v) if v != "" else None
    elif k.startswith("bool:"):
        d[k[5:]] = (v == "1")
    elif k.startswith("s:"):
        d[k[2:]] = v
    else:
        d[k] = v
sys.stdout.write(json.dumps(d, sort_keys=True))
' "$@"
}
# `_emit` writes the object to the JSON channel and NOTHING else.
#
# ⛔ IT WIRES FD 3 ITSELF, AND THAT IS THE FIX FOR A CLASS, NOT AN INSTANCE. Three review cycles each
# found another `_emit` reachable BEFORE a per-subcommand `exec 3>&1 1>&2` — the argument parser's
# unexpected-argument arm, the unknown-subcommand tail, the lib-absent refusal — and each one silently
# answered `bash: 3: Bad file descriptor`, i.e. NOTHING, which the host reads as "the cell did not
# answer" and (worse) turns a version skew into a false AMBIGUOUS. Patching the fourth site leaves the
# fifth for the next author. So the guard lives HERE: if fd 3 is not a usable descriptor, open it as the
# original stdout (with stdout itself moved to stderr, exactly like the per-subcommand form), and every
# present and future call site is correct by construction.
_emit() {
  if ! { : >&3 ; } 2>/dev/null; then
    exec 3>&1 1>&2
  fi
  _j "$@" >&3
}
# `_say` is for the human log on stderr (which the host forwards verbatim on a refusal).
_say() { printf '%s\n' "$*" >&2; }

# ── global startup: CELL_HOME/HOME for ALL SIX subcommands ───────────────────────────────────
# ⛔ BEFORE the subcommand is even parsed, because `probe` must report the home it would use and
# `_run` (spawned detached, with a scrubbed environment) must not re-derive a different one.
_RECV_CAND=""
for _c in "${AGENT_INFRA_PATH:-}/scripts/lib/cell-home.sh" \
          "${_RECV_DIR:-}/../lib/cell-home.sh" \
          "${_RECV_DIR:-}/lib/cell-home.sh"; do
  [ -n "$_c" ] || continue
  if [ -f "$_c" ]; then _RECV_CAND="$_c"; break; fi
done
# ⛔ `--o` AND `--o-work` ARE PATH INPUTS THAT BECOME `$O/state/remote-dispatch/…`, so they get the same
# validation as every other path slot. Unvalidated, `verify` (a READ-ONLY subcommand) would `mkdir -p`
# and then READ an arbitrary tree — the split-brain class where the answer describes records this
# dispatch never wrote. The host threads these from its own caller, so "the host checked already" is not
# a defence: this entrypoint is reachable directly.
_recv_validate_opt_paths() {
  case "${OPT_O:-}" in
    '') ;;
    *) _valid_abs_path "$OPT_O" || return 1 ;;
  esac
  case "${OPT_OW:-}" in
    '') ;;
    *) _valid_abs_path "$OPT_OW" || return 1 ;;
  esac
  return 0
}

if [ -z "$_RECV_CAND" ]; then
  # A receiver that cannot find the ONE home derivation must not invent a home (cell-home.sh's rule).
  # ⛔ `exec 3>&1 1>&2` MUST COME FIRST. Without it fd 3 is still closed, `_emit` writes nothing (bash:
  # "3: Bad file descriptor"), and the ONE diagnosis an incomplete farm needs — "the farmed lib is
  # absent" — is replaced at the host by "the cell did not answer", i.e. the wrong remedy.
  exec 3>&1 1>&2
  _emit raw:protocol_version "null" s:outcome "cell-skew" \
        s:detail "cell-home.sh is not reachable beside the receiver (farmed lib absent) — refusing before any mutation"
  exit 78
fi
# shellcheck source=/dev/null
. "$_RECV_CAND" || exit 78
CELL_HOME_UNRESOLVED="${CELL_HOME:-}"
CELL_HOME="$(cell_home_resolve)"
# ⛔ THE OVERRIDE MUST BE CLEARED. `cell_home_resolve` prints step 1 verbatim when CELL_HOME is set, so
# caching it in the variable itself would make the resolve a no-op that always "succeeds".
if [ -n "$CELL_HOME_UNRESOLVED" ]; then CELL_HOME="$CELL_HOME_UNRESOLVED"; fi
export CELL_HOME
export HOME="$CELL_HOME"
unset CELL_HOME_UNRESOLVED

# ── the ONE `O` / `O_WORK` / harness resolver (all phases agree, in this order) ──────────────
# explicit --o/--o-work (threaded by the host through `probe`) · the environment · the box's
# `.harness-path` DIR record · `$O` · `${AGENT_INFRA_PATH}/scripts/orchestrator-harness`.
# ⛔ EVERY consumer reads `_RECV_HARNESS`, never a second spelling — two resolvers is how
# `probe` reports one helper path and `launch` execs another.
_RECV_O_ARG=""
_RECV_OW_ARG=""
_recv_resolve() {
  local pin=""
  O="${_RECV_O_ARG:-${O:-}}"
  O_WORK="${_RECV_OW_ARG:-${O_WORK:-}}"
  _RECV_HARNESS=""
  if [ -n "${RECV_HARNESS_DIR:-}" ] && [ -d "${RECV_HARNESS_DIR:-}" ]; then
    _RECV_HARNESS="$RECV_HARNESS_DIR"
  fi
  if [ -z "$_RECV_HARNESS" ] && [ -f "$HOME/.harness-path" ]; then
    # The DIR record is ONE line (orch-pin-exec.sh's reader): a trailing newline or CR must not become
    # part of a path, and a record with diagnostics appended still resolves.
    pin="$(head -n1 "$HOME/.harness-path" 2>/dev/null | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$pin" in
      /*) if [ -d "$pin" ]; then
            if [ -f "$pin/nonblocking-dispatch.sh" ]; then _RECV_HARNESS="$pin"
            elif [ -f "$pin/scripts/orchestrator-harness/nonblocking-dispatch.sh" ]; then
              _RECV_HARNESS="$pin/scripts/orchestrator-harness"
            fi
          fi ;;
    esac
  fi
  if [ -z "$_RECV_HARNESS" ] && [ -n "${O:-}" ] \
     && [ -f "$O/nonblocking-dispatch.sh" ]; then _RECV_HARNESS="$O"; fi
  if [ -z "$_RECV_HARNESS" ] && [ -n "${AGENT_INFRA_PATH:-}" ] \
     && [ -d "$AGENT_INFRA_PATH/scripts/orchestrator-harness" ]; then
    _RECV_HARNESS="$AGENT_INFRA_PATH/scripts/orchestrator-harness"
  fi
  if [ -z "$_RECV_HARNESS" ] && [ -n "${_RECV_DIR:-}" ] && [ -f "$_RECV_DIR/nonblocking-dispatch.sh" ]; then
    _RECV_HARNESS="$_RECV_DIR"
  fi
  # `O` is the WORKER SURFACE (state, bg/, logs). It is what the launcher writes its flat files into,
  # so it must be the same directory on every phase or `verify` reads a different `.rc` than `_run`
  # wrote.
  if [ -z "${O:-}" ]; then O="$HOME/orchestrator"; fi
  if [ -z "${O_WORK:-}" ]; then O_WORK="$O"; fi
  export O O_WORK
  # ⛔ `_RECV_WORK` is the gh-shim split root (`gh-limit` then `gh-rest`); it is `O_WORK` here because
  # the launcher's own `PATH` construction uses that name.
  _RECV_WORK="$O_WORK"
  if [ -n "$_RECV_HARNESS" ]; then export RECV_HARNESS_DIR="$_RECV_HARNESS"; fi
}

# ── prune orphaned STAGING (a transfer that never reached `stage`) ───────────────────────────
# ⛔ CLEANING `chunks/` INSIDE `stage` IS NOT ENOUGH. The host transfers chunks and THEN calls `stage`;
# if the transport dies, a chunk is refused, or the host is killed between the two, up to
# `64 x 40000` base64 chars (~1.9 MB) are stranded under a `dispatch_id` that is minted fresh on every
# attempt and therefore never reused. The receiver would leak that on the constrained box whose disk
# headroom gates every subsequent lane. So `stage-chunk` prunes OTHER dispatch dirs' stale staging first,
# bounded two ways (age and a hard count) and never touching the current dispatch or a live lock.
_recv_prune_staging() {
  local base now_epoch cutoff victim
  base="$(_state_base)"
  [ -d "$base" ] || return 0
  now_epoch="$(date +%s 2>/dev/null || printf '0')"
  case "$now_epoch" in ''|*[!0-9]*|0) return 0 ;; esac
  cutoff=$((now_epoch - 3600))
  # The candidate list is produced by python3 (one bounded directory listing + mtime), so there is no
  # `stat -c`/`date -d` and no unbounded shell walk.
  for victim in $(python3 - "$base" "$DISPATCH_ID" "$cutoff" <<'PYP'
import os, sys
base, current, cutoff = sys.argv[1], sys.argv[2], int(sys.argv[3])
try:
    names = sorted(os.listdir(base))
except OSError:
    names = []
shown = 0
for name in names:
    if name == current or name.startswith("lock-"):
        continue
    chunks = os.path.join(base, name, "chunks")
    if not os.path.isdir(chunks):
        continue
    try:
        st = os.lstat(chunks)
    except OSError:
        continue
    if st.st_mtime < cutoff:
        sys.stdout.write(chunks + "\n")
        shown += 1
        if shown >= 32:      # hard bound: at most 32 removals per call
            break
PYP
  ); do
    case "$victim" in "$base"/*/chunks) rm -rf "$victim" 2>/dev/null || true ;; esac
  done
  return 0
}

# ── per-dispatch state directory ───────────────────────────────────────────────────────────────
# mode 0700 dir, 0600 files, and a REFUSAL (never a follow) when `$O/state` or the dispatch dir is a
# symlink — the attack is a symlink planted in a shared state root redirecting our 0600 writes.
_state_base() { printf '%s\n' "$O/state/remote-dispatch"; }
_dstate() { printf '%s\n' "$O/state/remote-dispatch/$DISPATCH_ID"; }
_ensure_dispatch_dir() {
  local base
  base="$(_state_base)"
  if [ -L "$O/state" ]; then return 1; fi
  mkdir -p "$base" 2>/dev/null || return 1
  if [ -L "$base" ]; then return 1; fi
  chmod 700 "$base" 2>/dev/null || true
  if [ -e "$(_dstate)" ] && [ -L "$(_dstate)" ]; then return 1; fi
  mkdir -p "$(_dstate)" 2>/dev/null || return 1
  chmod 700 "$(_dstate)" 2>/dev/null || true
  return 0
}

# ── validators (the same rules the host applies; enforced here too, because the host is not the only
# possible caller of a forced-command entrypoint) ────────────────────────────────────────────────
_valid_name() {
  case "${1:-}" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$1" in [!A-Za-z0-9]*) return 1 ;; esac
  [ "${#1}" -le 96 ] || return 1
  return 0
}
_valid_dispatch_id() {
  case "${1:-}" in ''|*[!a-f0-9]*) return 1 ;; esac
  [ "${#1}" -ge 8 ] && [ "${#1}" -le 32 ]
}
_valid_segment() { # an owner/name repo segment
  case "${1:-}" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$1" in [!A-Za-z0-9]*) return 1 ;; esac
  [ "${#1}" -le 100 ]
}
_valid_repo() {
  local seg rest
  case "${1:-}" in */*/*) return 1 ;; */*) ;; *) return 1 ;; esac
  seg="${1%%/*}"; rest="${1#*/}"
  _valid_segment "$seg" && _valid_segment "$rest"
}
_valid_ref() { # branch / base
  local b="${1:-}"
  case "$b" in ''|*[!A-Za-z0-9._/-]*) return 1 ;; esac
  case "$b" in [!A-Za-z0-9]*) return 1 ;; esac
  [ "${#b}" -le 200 ] || return 1
  case "$b" in *..*|*//*|*/.lock|*.lock|*'@{'*|*/) return 1 ;; esac
  git check-ref-format "refs/heads/$b" >/dev/null 2>&1
}
_valid_abs_path() {
  case "${1:-}" in /*) ;; *) return 1 ;; esac
  case "$1" in *..*) return 1 ;; esac
  case "$1" in *[!A-Za-z0-9._/@+-]*) return 1 ;; esac
  [ -n "$1" ]
}
_valid_provider() {
  case "${1:-}" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  case "$1" in [!A-Za-z0-9]*) return 1 ;; esac
  [ "${#1}" -le 64 ]
}
_valid_model() {
  case "${1:-}" in ''|*[!A-Za-z0-9._:/-]*) return 1 ;; esac
  case "$1" in [!A-Za-z0-9]*) return 1 ;; esac
  [ "${#1}" -le 128 ]
}
_valid_seq() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
_valid_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }

# ── PATH prepend that is IDEMPOTENT and order-preserving ─────────────────────────────────────
# ⛔ BOTH PROPERTIES ARE REQUIRED HERE. `_clean_env_bootstrap` runs in `launch` AND again in `_run`, and
# `_run` inherits the PATH `launch` already exported — a naive prepend therefore duplicates three
# entries per hop (measured: six copies after two hops). And the ORDER is load-bearing: the fleet
# prepends `gh-limit` first and `gh-rest` SECOND so that `gh-rest` ends up ahead of the restricted shim
# and wins where it exists (adopt-fix.sh / chain-merge.sh / orch-loop.sh all spell it this way).
_recv_path_prepend() { # <dir>  (mutates PATH; prints nothing)
  local d="$1" out="" seg
  [ -n "$d" ] || return 0
  while IFS= read -r seg; do
    [ -n "$seg" ] || continue
    [ "$seg" = "$d" ] && continue
    out="${out:+$out:}$seg"
  done <<EOF
$(printf '%s' "${PATH:-}" | tr ':' '\n')
EOF
  PATH="$d${out:+:$out}"
  return 0
}

# ── the dynamic GIT_* scrub ───────────────────────────────────────────────────────────────────
# An inherited `GIT_DIR`/`GIT_CONFIG_GLOBAL`/`GIT_CONFIG_PARAMETERS`/`GIT_ASKPASS` retargets every git
# call — including `worktree add` — so the pre-load scrub is DYNAMIC (compgen over the environment)
# and removes every inherited GIT_* variable. Bash 3.2 has `compgen -e`.
_recv_scrub_git() {
  local _v
  for _v in $(compgen -e GIT_ 2>/dev/null || true); do unset "$_v"; done
}
# After loading defaults, isolate only repository-local Git settings (git rev-parse
# --local-env-vars plus repository configuration) while preserving the loader's transport/tracing
# settings (e.g. GIT_ALLOW_PROTOCOL, GIT_TERMINAL_PROMPT, GIT_TRACE).
_recv_scrub_git_local() {
  local _v
  unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
        GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_IMPLICIT_WORK_TREE GIT_GRAFT_FILE \
        GIT_REPLACE_REF_BASE GIT_SHALLOW_FILE GIT_NO_REPLACE_OBJECTS GIT_PREFIX \
        GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_CONFIG_GLOBAL \
        GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM
  for _v in $(compgen -e GIT_CONFIG_KEY_ 2>/dev/null || true) \
            $(compgen -e GIT_CONFIG_VALUE_ 2>/dev/null || true); do
    unset "$_v"
  done
}

# ── accepted checkout identity (#4152) ───────────────────────────────────────────────────────
# The physical worktree root, its linked Git directory, a resolvable COMMIT and the named branch
# (or legitimate detached state). A nested directory resolves its enclosing repository, and a
# detached HEAD naming a missing object passes `rev-parse --verify HEAD`; neither is a usable
# checkout. `_wt_identity` prints tagged lines so callers parse without external tools.
_wt_git() {
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
      -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
      -u GIT_IMPLICIT_WORK_TREE -u GIT_GRAFT_FILE -u GIT_REPLACE_REF_BASE \
      -u GIT_SHALLOW_FILE -u GIT_NO_REPLACE_OBJECTS -u GIT_PREFIX \
      -u GIT_CONFIG -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT \
      -u GIT_CONFIG_GLOBAL -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_NOSYSTEM git "$@"
}
# Effective fetch destination: the first remote.origin.url with local url.<base>.insteadOf applied.
# Prints none | <64-hex sha256> | unreadable:<reason>; local absence and a failed read/hash differ.
# The address reaches the hash on stdin with no trailing newline and never enters records or logs.
# ⛔ ORIGIN IDENTITY ISOLATES GLOBAL/SYSTEM CONFIG (#4152): `env -u GIT_CONFIG_GLOBAL` alone still lets
# `$HOME/.gitconfig` answer `remote get-url origin`, so pin both to /dev/null and disable the system
# file. Used ONLY by `_wt_origin_identity`; `_wt_git` (the wider selector scrub) stays as it was.
_wt_origin_git() {
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE \
      -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
      -u GIT_IMPLICIT_WORK_TREE -u GIT_GRAFT_FILE -u GIT_REPLACE_REF_BASE \
      -u GIT_SHALLOW_FILE -u GIT_NO_REPLACE_OBJECTS -u GIT_PREFIX \
      -u GIT_CONFIG -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT \
      -u GIT_CONFIG_SYSTEM \
      GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1 git "$@"
}
_wt_exact_root() { # <path> <git_fn> -> sets _WT_ROOT, _WT_ROOT_ERR
  _WT_ROOT=""; _WT_ROOT_ERR=""
  local p="$1" git_fn="$2" root top
  [ -n "$p" ] && [ -d "$p" ] || { _WT_ROOT_ERR="missing"; return 1; }
  root="$(CDPATH= cd -P -- "$p" 2>/dev/null && pwd -P)" || { _WT_ROOT_ERR="path-unresolvable"; return 1; }
  top="$("$git_fn" -C "$p" rev-parse --show-toplevel 2>/dev/null)" || { _WT_ROOT_ERR="not-a-worktree"; return 1; }
  top="$(CDPATH= cd -P -- "$top" 2>/dev/null && pwd -P)" || { _WT_ROOT_ERR="root-unresolvable"; return 1; }
  [ "$top" = "$root" ] || { _WT_ROOT_ERR="nested-worktree-path"; return 1; }
  _WT_ROOT="$root"
  return 0
}
_wt_origin_identity() { # <worktree>
  local _root _raw _u _d _cfg_rc _vcs_rc _gd _ls_u _WT_ROOT _WT_ROOT_ERR
  # ⛔ THE CHECKOUT MUST BE THE EXACT PHYSICAL ROOT, NEVER AN ENCLOSING REPO. A nested linked worktree
  # whose `.git` file vanished lets `rev-parse` walk up to the primary, so `--show-toplevel` must equal
  # the physical root — that fails the walk-up closed instead of admitting the primary's origin.
  _wt_exact_root "$1" _wt_origin_git || { printf 'unreadable:origin-read\n'; return 0; }
  _root="$_WT_ROOT"
  # Gate on the EFFECTIVE final `remote.origin.url` entry BEFORE hashing: `config --get --includes`
  # returns only the last value — a trailing empty `url =` reset reads empty with rc=0 (instead of
  # letting `remote get-url` print the literal `origin`), an unset/URL-less remote is `none`, and a
  # broken config (`.git/config`, `config.worktree`, `[include]`) is a read failure. The
  # `tr -d '[:space:]'` gate then rejects a whitespace-only URL without stripping one real byte from
  # `$_u` before it reaches the sha256 on stdin. `_wt_origin_git` keeps any global/system value out.
  _vcs_rc=0
  _wt_origin_git -C "$1" config --get --includes remote.origin.vcs >/dev/null 2>&1 || _vcs_rc=$?
  [ "$_vcs_rc" -eq 1 ] || { printf 'unreadable:origin-read\n'; return 0; }
  _raw="$(_wt_origin_git -C "$1" config --get --includes remote.origin.url 2>/dev/null)"; _cfg_rc=$?
  if [ "$_cfg_rc" -eq 1 ]; then
    _gd="$(_wt_origin_git -C "$1" rev-parse --git-common-dir 2>/dev/null)" || { printf 'unreadable:origin-read\n'; return 0; }
    [ -n "$_gd" ] || { printf 'unreadable:origin-read\n'; return 0; }
    case "$_gd" in /*) ;; *) _gd="$_root/$_gd" ;; esac
    if [ -e "$_gd/remotes/origin" ] || [ -L "$_gd/remotes/origin" ] \
       || [ -e "$_gd/branches/origin" ] || [ -L "$_gd/branches/origin" ]; then
      printf 'unreadable:origin-read\n'; return 0
    fi
    _ls_u="$(_wt_origin_git -C "$1" ls-remote --get-url origin 2>/dev/null)" || { printf 'unreadable:origin-read\n'; return 0; }
    [ "$_ls_u" = "origin" ] || { printf 'unreadable:origin-read\n'; return 0; }
    printf 'none\n'; return 0
  fi
  if [ "$_cfg_rc" -ne 0 ]; then printf 'unreadable:origin-read\n'; return 0; fi
  if [ -z "$_raw" ]; then printf 'unreadable:empty-origin\n'; return 0; fi
  if _u="$(_wt_origin_git -C "$1" remote get-url origin 2>/dev/null)"; then
    if [ -z "$(printf '%s' "$_u" | LC_ALL=C tr -d '[:space:]' 2>/dev/null)" ]; then printf 'unreadable:empty-origin\n'; return 0; fi
    if _d="$(printf '%s' "$_u" | python3 -c 'import hashlib,sys;sys.stdout.write(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())' 2>/dev/null)" && [ -n "$_d" ]; then
      printf '%s\n' "$_d"
    else
      printf 'unreadable:origin-hash\n'
    fi
    return 0
  fi
  printf 'unreadable:origin-read\n'
  return 0
}
_wt_identity() {
  local p="$1" root gd head sym rc _WT_ROOT _WT_ROOT_ERR
  _wt_exact_root "$p" _wt_git || {
    [ "$_WT_ROOT_ERR" = "missing" ] && printf 'MISSING\n' || printf 'BAD\n%s\n' "$_WT_ROOT_ERR"
    return 0
  }
  root="$_WT_ROOT"
  gd="$(_wt_git -C "$p" rev-parse --absolute-git-dir 2>/dev/null)" || { printf 'BAD\ngit-dir-unreadable\n'; return 0; }
  [ -n "$gd" ] && [ -d "$gd" ] || { printf 'BAD\ngit-dir-unreadable\n'; return 0; }
  gd="$(CDPATH= cd -P -- "$gd" 2>/dev/null && pwd -P)" || { printf 'BAD\ngit-dir-unresolvable\n'; return 0; }
  head="$(_wt_git -C "$p" rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null)" || { printf 'BAD\nunresolvable-head\n'; return 0; }
  [ -n "$head" ] || { printf 'BAD\nunresolvable-head\n'; return 0; }
  sym="$(_wt_git -C "$p" symbolic-ref -q HEAD 2>/dev/null)"; rc=$?
  if [ "$rc" -eq 0 ]; then
    case "$sym" in refs/heads/*) sym="${sym#refs/heads/}" ;; *) sym="" ;; esac
    if [ -n "$sym" ]; then
      printf 'OK\nnamed:%s\n%s\n%s\n%s\n' "$sym" "$root" "$gd" "$head"
      return 0
    fi
    printf 'BAD\nsymbolic-ref-unreadable\n'
    return 0
  fi
  if [ "$rc" -eq 1 ]; then printf 'OK\ndetached\n%s\n%s\n%s\n' "$root" "$gd" "$head"; return 0; fi
  printf 'BAD\nsymbolic-ref-unreadable\n'
  return 0
}
# _wt_identity_use <path> — sets _WT_ID_TAG (OK|MISSING|BAD), _WT_ID_REASON and, on OK, _WT_ID_STATE,
# _WT_ID_ROOT, _WT_ID_GD, _WT_ID_HEAD and _WT_ID_ORIGIN (effective fetch destination identity).
_wt_identity_use() {
  _WT_ID_TAG=""; _WT_ID_REASON=""; _WT_ID_STATE=""; _WT_ID_ROOT=""; _WT_ID_GD=""; _WT_ID_HEAD=""; _WT_ID_ORIGIN=""
  local id
  id="$(_wt_identity "$1")"
  {
    IFS= read -r _WT_ID_TAG || true
    case "$_WT_ID_TAG" in
      OK) IFS= read -r _WT_ID_STATE || true
          IFS= read -r _WT_ID_ROOT || true
          IFS= read -r _WT_ID_GD || true
          IFS= read -r _WT_ID_HEAD || true ;;
      BAD) IFS= read -r _WT_ID_REASON || true ;;
      MISSING) ;;
      *) _WT_ID_TAG="BAD"; _WT_ID_REASON="unparseable-identity" ;;
    esac
  } <<EOF
$id
EOF
  case "$_WT_ID_TAG" in OK|BAD|MISSING) ;; *) _WT_ID_TAG="BAD"; _WT_ID_REASON="unparseable-identity" ;; esac
  if [ "$_WT_ID_TAG" = "OK" ]; then
    _WT_ID_ORIGIN="$(_wt_origin_identity "$_WT_ID_ROOT")"
  fi
  return 0
}
# _stage_json_read <path> — accepted stage identity into _SJ_*; _SJ_STATUS is absent|ok|bad.
# An absent record is a valid direct caller; a present but unreadable, malformed or incomplete
# record must never be mistaken for one, so every read/parse/field failure is explicit.
_stage_json_read() {
  _SJ_STATUS="absent"; _SJ_ERROR=""
  _SJ_WORKTREE=""; _SJ_ROOT=""; _SJ_GITDIR=""; _SJ_STATE=""; _SJ_HEAD=""; _SJ_BRANCH=""; _SJ_REPO=""; _SJ_ORIGIN=""
  [ -e "$1" ] || [ -L "$1" ] || return 0
  if [ -L "$1" ] || [ ! -f "$1" ]; then
    _SJ_STATUS="bad"; _SJ_ERROR="stage identity path is not a regular file"
    return 0
  fi
  local _sj_out _sj_status
  _sj_out="$(python3 - "$1" <<'PY'
import json, re, sys
path = sys.argv[1]
try:
    with open(path, encoding="utf-8") as fh:
        d = json.load(fh)
except Exception as exc:
    sys.stdout.write("BAD\tstage identity unreadable or malformed: %s\n" % type(exc).__name__)
    raise SystemExit(0)
if not isinstance(d, dict):
    sys.stdout.write("BAD\tstage identity is not a JSON object\n")
    raise SystemExit(0)
keys = ("worktree", "root", "gitdir", "state", "head", "branch", "repo")
missing = [k for k in keys if k not in d]
if missing:
    sys.stdout.write("BAD\tstage identity incomplete: missing %s\n" % ",".join(missing))
    raise SystemExit(0)
bad_type = [k for k in keys if not isinstance(d.get(k), str)]
if bad_type:
    sys.stdout.write("BAD\tstage identity incomplete: non-string %s\n" % ",".join(bad_type))
    raise SystemExit(0)
vals = {k: d[k] for k in keys}
origin_legacy = "origin_hash" not in d
origin = d.get("origin_hash", "")
if not isinstance(origin, str):
    sys.stdout.write("BAD\tstage identity incomplete: non-string origin_hash\n")
    raise SystemExit(0)
if "\n" in origin or "\r" in origin:
    sys.stdout.write("BAD\tstage identity contains a newline\n")
    raise SystemExit(0)
if origin_legacy:
    origin = "legacy"
elif origin in ("", "none"):
    origin = "none"
elif not re.match(r"^[0-9a-f]{64}$", origin):
    sys.stdout.write("BAD\tstage identity incomplete: origin_hash is not a digest\n")
    raise SystemExit(0)
if any("\n" in v or "\r" in v for v in vals.values()):
    sys.stdout.write("BAD\tstage identity contains a newline\n")
    raise SystemExit(0)
for k in ("worktree", "root", "gitdir"):
    if not vals[k].startswith("/"):
        sys.stdout.write("BAD\tstage identity incomplete: %s is not absolute\n" % k)
        raise SystemExit(0)
if not re.match(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?$", vals["head"]):
    sys.stdout.write("BAD\tstage identity incomplete: head is not a commit id\n")
    raise SystemExit(0)
state = vals["state"]; branch = vals["branch"]
if state == "detached":
    if branch:
        sys.stdout.write("BAD\tstage identity inconsistent: detached state carries a branch\n")
        raise SystemExit(0)
elif state.startswith("named:") and state[6:]:
    if branch != state[6:]:
        sys.stdout.write("BAD\tstage identity inconsistent: branch does not match state\n")
        raise SystemExit(0)
else:
    sys.stdout.write("BAD\tstage identity incomplete: unrecognised checkout state\n")
    raise SystemExit(0)
sys.stdout.write("OK\n")
for k in keys:
    sys.stdout.write(vals[k] + "\n")
sys.stdout.write(origin + "\n")
PY
)" || { _SJ_STATUS="bad"; _SJ_ERROR="stage identity read helper failed"; return 0; }
  _sj_status=""
  {
    IFS= read -r _sj_status || true
    case "$_sj_status" in
      OK)
        _SJ_STATUS="ok"
        IFS= read -r _SJ_WORKTREE || true
        IFS= read -r _SJ_ROOT || true
        IFS= read -r _SJ_GITDIR || true
        IFS= read -r _SJ_STATE || true
        IFS= read -r _SJ_HEAD || true
        IFS= read -r _SJ_BRANCH || true
        IFS= read -r _SJ_REPO || true
        IFS= read -r _SJ_ORIGIN || true
        ;;
      BAD*)
        _SJ_STATUS="bad"
        _SJ_ERROR="${_sj_status#BAD?}"
        [ -n "$_SJ_ERROR" ] || _SJ_ERROR="stage identity is malformed"
        ;;
      *)
        _SJ_STATUS="bad"; _SJ_ERROR="stage identity reader returned no status"
        ;;
    esac
  } <<EOF
$_sj_out
EOF
  return 0
}

# ── atomic 0600 write helpers ────────────────────────────────────────────────────────────────
# The target must not be a symlink; the write goes to a sibling temp then `mv` so a reader never sees a
# half-written record and a planted symlink is replaced rather than followed.
_put() { # <path> <content>
  local p="$1" t
  [ -L "$p" ] && return 1
  t="$p.tmp.$$"
  ( umask 077; printf '%s' "$2" > "$t" ) 2>/dev/null || { rm -f "$t" 2>/dev/null; return 1; }
  chmod 600 "$t" 2>/dev/null || true
  mv -f "$t" "$p" 2>/dev/null || { rm -f "$t" 2>/dev/null; return 1; }
  return 0
}
_put_json_file() { # <path> <json>
  local p="$1"
  [ -L "$p" ] && return 1
  local t="$p.tmp.$$"
  ( umask 077; printf '%s\n' "$2" > "$t" ) 2>/dev/null || { rm -f "$t" 2>/dev/null; return 1; }
  chmod 600 "$t" 2>/dev/null || true
  mv -f "$t" "$p" 2>/dev/null || { rm -f "$t" 2>/dev/null; return 1; }
  return 0
}
# _replace_file <src> <dst> — actual atomic file replacement. Moving onto an existing directory with
# `mv` would move the source INSIDE it and report success; os.replace fails instead, leaving the
# destination untouched and the caller free to remove the source.
_replace_file() {
  python3 - "$1" "$2" <<'PYS'
import os, sys
try:
    os.replace(sys.argv[1], sys.argv[2])
except OSError:
    raise SystemExit(1)
PYS
}

# ── systemd user-bus environment, for EVERY systemctl/systemd-run call ───────────────────────
_systemd_env() {
  XDG_RUNTIME_DIR="/run/user/$(id -u)"
  DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
  export XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
}
_has_systemd_user() {
  _systemd_env
  local s=""
  s="$(systemctl --user is-system-running 2>/dev/null || true)"
  case "$s" in
    running|degraded) return 0 ;;
  esac
  # A bus that answers show-environment is a usable user manager even when the state word is
  # unfamiliar (an older systemd prints `starting`/`initializing`).
  systemctl --user show-environment >/dev/null 2>&1
}
_has_systemd_linger() {
  local u l
  u="$(id -un 2>/dev/null || printf '%s' "${USER:-}")"
  [ -n "$u" ] || return 1
  [ -f "/var/lib/systemd/linger/$u" ] && return 0
  l="$(loginctl show-user "$u" -p Linger 2>/dev/null || true)"
  [ "$l" = "Linger=yes" ]
}
_has_tmux() { command -v tmux >/dev/null 2>&1; }

# ── find a repo's checkout on this cell, by SLUG, case-insensitively ────────────────────────
# The cell holds several checkouts; `repo_target_slug` is the ONE reader that answers "what GitHub
# repo is this directory", so matching is done through it rather than by directory name (a checkout may
# be named anything). Roots are bounded (`$CELL_HOME` and its `repos/`), never a filesystem walk.
_recv_is_checkout_root() {
  local cand="$1" _WT_ROOT _WT_ROOT_ERR
  [ -d "$cand" ] && [ -e "$cand/.git" ] && _wt_exact_root "$cand" _wt_git
}
_recv_find_repo() {
  local want got r d repo_name cand
  want="$(printf '%s' "${1:-}" | tr 'A-Z' 'a-z')"
  [ -n "$want" ] || return 1
  repo_name="${want##*/}"
  for r in "$CELL_HOME" "$CELL_HOME/repos"; do
    [ -d "$r" ] || continue
    if _recv_is_checkout_root "$r"; then
      got="$(repo_target_slug "$r" 2>/dev/null || true)"
      if [ -n "$got" ] && [ "$(printf '%s' "$got" | tr 'A-Z' 'a-z')" = "$want" ]; then
        printf '%s\n' "$r"; return 0
      fi
    fi
    # Canonical check (#4967): under C.UTF-8, `for d in "$r"/*/` sorts ASCII '-' (45) before '/' (47),
    # letting `tortoise-legacy-20261105/` shadow `tortoise/`. Prefer `<repo>-main` (the lane seed
    # checkout convention, e.g. `agent-infra-main`) and then exact `<repo>` before falling back.
    if [ -n "$repo_name" ] && [ "$repo_name" != "." ] && [ "$repo_name" != ".." ]; then
      case "$repo_name" in
        */*) ;;
        *)
          for cand in "$r/${repo_name}-main" "$r/${repo_name}"; do
            [ -d "$cand" ] || continue
            if _recv_is_checkout_root "$cand"; then
              got="$(repo_target_slug "$cand" 2>/dev/null || true)"
              if [ -n "$got" ] && [ "$(printf '%s' "$got" | tr 'A-Z' 'a-z')" = "$want" ]; then
                printf '%s\n' "$cand"; return 0
              fi
            fi
          done
          ;;
      esac
    fi
    for d in "$r"/*/; do
      [ -d "$d" ] || continue
      if _recv_is_checkout_root "${d%/}"; then
        got="$(repo_target_slug "${d%/}" 2>/dev/null || true)"
        if [ -n "$got" ] && [ "$(printf '%s' "$got" | tr 'A-Z' 'a-z')" = "$want" ]; then
          printf '%s\n' "${d%/}"; return 0
        fi
      fi
    done
  done
  return 1
}

# ── safe_name: the systemd unit / tmux session spelling ──────────────────────────────────────
# systemd rejects most punctuation in a unit name and tmux treats `:`/`.` as delimiters, so the name is
# folded to `[A-Za-z0-9_-]` and truncated — collisions are then avoided by the dispatch-id suffix.
_safe_name() {
  local s="$1" out="" i ch
  i=0
  while [ "$i" -lt "${#s}" ] && [ "$i" -lt 40 ]; do
    ch="${s:$i:1}"
    case "$ch" in
      [A-Za-z0-9_-]) out="$out$ch" ;;
      *) out="$out-" ;;
    esac
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# ── argument parsing ─────────────────────────────────────────────────────────────────────────
SUB="${1:-}"
[ -n "$SUB" ] || { exec 3>&1 1>&2; _emit s:outcome "usage" s:detail "no subcommand"; exit 2; }
shift 2>/dev/null || true

DISPATCH_ID=""
NAME=""
BRIEF_B64=""
BRIEF_SHA=""
SEQ=""
TOTAL=""
WORKTREE=""
REPO=""
BRANCH=""
BASE=""
CREATE_WT=""
REUSE_WT=""
BACKSTOP_S=""
KIND=""
PROVIDER=""
MODEL=""
SETTLE_S=""
SURFACE=""
MANIFEST=""
BRIEF_PATH=""
OPT_O=""
OPT_OW=""

while [ $# -gt 0 ]; do
  case "$1" in
    --dispatch-id) DISPATCH_ID="${2:-}"; shift 2 ;;
    --name) NAME="${2:-}"; shift 2 ;;
    --brief-gz-b64) BRIEF_B64="${2:-}"; shift 2 ;;
    --brief-sha256) BRIEF_SHA="${2:-}"; shift 2 ;;
    --seq) SEQ="${2:-}"; shift 2 ;;
    --total) TOTAL="${2:-}"; shift 2 ;;
    --worktree) WORKTREE="${2:-}"; shift 2 ;;
    --repo) REPO="${2:-}"; shift 2 ;;
    --branch) BRANCH="${2:-}"; shift 2 ;;
    --base) BASE="${2:-}"; shift 2 ;;
    --create-worktree) CREATE_WT=1; shift ;;
    --reuse-worktree) REUSE_WT=1; shift ;;
    --backstop-s) BACKSTOP_S="${2:-}"; shift 2 ;;
    --kind) KIND="${2:-}"; shift 2 ;;
    --provider) PROVIDER="${2:-}"; shift 2 ;;
    --model) MODEL="${2:-}"; shift 2 ;;
    --settle-s) SETTLE_S="${2:-}"; shift 2 ;;
    --surface) SURFACE="${2:-}"; shift 2 ;;
    --manifest) MANIFEST="${2:-}"; shift 2 ;;
    --brief-path) BRIEF_PATH="${2:-}"; shift 2 ;;
    --o) OPT_O="${2:-}"; shift 2 ;;
    --o-work) OPT_OW="${2:-}"; shift 2 ;;
    # ⛔ fd 3 IS NOT WIRED YET AT THIS POINT (the per-subcommand `exec 3>&1 1>&2` comes later), so an
    # unexpected argument used to be written to a CLOSED descriptor and discarded — the host then read
    # "the cell did not answer" instead of "unexpected argument: …".
    *) exec 3>&1 1>&2; _emit s:outcome "usage" s:detail "unexpected argument: $1"; exit 2 ;;
  esac
done

if ! _recv_validate_opt_paths; then
  exec 3>&1 1>&2
  _emit s:outcome "usage" s:detail "--o/--o-work must be absolute paths with no '..' and no shell metacharacters"
  exit 2
fi
case "${SURFACE:-headless}" in
  headless|t3) ;;
  *)
    exec 3>&1 1>&2
    _emit s:outcome "usage" s:detail "--surface must be headless or t3"
    exit 2 ;;
esac
_RECV_O_ARG="$OPT_O"
_RECV_OW_ARG="$OPT_OW"
_recv_resolve

# ══ probe ═══════════════════════════════════════════════════════════════════════════════════
# Answers the ONE question the host must not guess: does this cell have the receiver's whole
# precondition set? Reported, never partially: a helper that is absent is named, so the host can say
# WHICH piece is missing rather than "the cell is broken".
if [ "$SUB" = "probe" ]; then
  exec 3>&1 1>&2
  _nd=""; _wtl=""; _lenv=""; _kg=""; _rt=""; _t3ld=""
  _t3_ready=0; _t3_reason="t3-lane-dispatch.sh absent from the harness"
  if [ -n "${_RECV_HARNESS:-}" ]; then
    [ -f "$_RECV_HARNESS/nonblocking-dispatch.sh" ] && _nd="$_RECV_HARNESS/nonblocking-dispatch.sh"
    [ -f "$_RECV_HARNESS/wt-lifecycle.sh" ] && _wtl="$_RECV_HARNESS/wt-lifecycle.sh"
    [ -f "$_RECV_HARNESS/lane-env.sh" ] && _lenv="$_RECV_HARNESS/lane-env.sh"
    [ -f "$_RECV_HARNESS/key-gate.sh" ] && _kg="$_RECV_HARNESS/key-gate.sh"
    [ -f "$_RECV_HARNESS/repo-target.sh" ] && _rt="$_RECV_HARNESS/repo-target.sh"
    if [ -f "$_RECV_HARNESS/t3-lane-dispatch.sh" ]; then
      _t3ld="$_RECV_HARNESS/t3-lane-dispatch.sh"
      _t3_probe_out="$(python3 - "$_t3ld" <<'PY'
import json, subprocess, sys
script = sys.argv[1]
try:
    cp = subprocess.run(["bash", script, "--probe", "--json"],
                        capture_output=True, text=True, timeout=15)
    raw = (cp.stdout or "").strip()
    d = json.loads(raw) if raw else {}
    elig = "1" if (cp.returncode == 0 and d.get("eligible") is True) else "0"
    reason = str(d.get("reason") or ("" if elig == "1" else "t3 probe ineligible"))
except Exception as exc:
    elig = "0"
    reason = "t3 probe failed: %s" % type(exc).__name__
sys.stdout.write(elig + "\t" + " ".join(reason.split()))
PY
)" || _t3_probe_out="0	t3 probe helper failed"
      _t3_ready="${_t3_probe_out%%	*}"
      _t3_reason="${_t3_probe_out#*	}"
    fi
  fi
  s_ok=0; _has_systemd_user && s_ok=1
  l_ok=0; _has_systemd_linger && l_ok=1
  t_ok=0; _has_tmux && t_ok=1
  hn="$(hostname 2>/dev/null || printf '')"
  _emit raw:protocol_version "$RECV_PROTOCOL_VERSION" \
        s:cell_home "$CELL_HOME" s:o "$O" s:o_work "$O_WORK" \
        s:harness "$_RECV_HARNESS" \
        s:nonblocking_dispatch_path "$_nd" s:wt_lifecycle_path "$_wtl" \
        s:lane_env_path "$_lenv" s:key_gate_path "$_kg" s:repo_target_path "$_rt" \
        s:t3_lane_dispatch_path "$_t3ld" \
        bool:t3_headed_ready "$_t3_ready" s:t3_headed_reason "$_t3_reason" \
        s:agent_infra_path "${AGENT_INFRA_PATH:-}" \
        bool:has_systemd_user "$s_ok" bool:has_systemd_linger "$l_ok" bool:has_tmux "$t_ok" \
        s:hostname "$hn" s:self "$SELF_ABS"
  exit 0
fi

# Everything past `probe` MUTATES a cell, so every one of them is dispatch-bound.
if ! _valid_dispatch_id "$DISPATCH_ID"; then
  exec 3>&1 1>&2
  _emit s:outcome "usage" s:detail "dispatch-id is required and must be 8..32 lowercase hex"
  exit 2
fi
if ! _valid_name "$NAME"; then
  exec 3>&1 1>&2
  _emit s:outcome "usage" s:detail "name is required and must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$"
  exit 2
fi
# ⛔ `_run` IS EXEMPT: it is spawned DETACHED (a tmux/systemd session whose environment is the server's,
# not ours), so `O` arrives in the MANIFEST. Deriving the state dir from the inherited environment here
# would put the supervisor's records in a directory `launch` and `verify` never look at — the exact
# split-brain the dispatch id exists to prevent. `_run` calls `_ensure_dispatch_dir` itself, after it has
# read the manifest.
if [ "$SUB" != "_run" ]; then
  if ! _ensure_dispatch_dir; then
    exec 3>&1 1>&2
    _emit s:outcome "cannot-verify" s:detail "the per-dispatch state dir is not creatable or is a symlink ($(_dstate))"
    exit 78
  fi
  DSTATE="$(_dstate)"
fi

# ══ stage-chunk ═════════════════════════════════════════════════════════════════════════════
# One base64 gzip chunk of the brief. Bounded in three independent dimensions (count, per-chunk size,
# alphabet) because a single missing bound turns the transfer into a memory/disk DoS on the cell.
if [ "$SUB" = "stage-chunk" ]; then
  exec 3>&1 1>&2
  _valid_seq "$SEQ" || { _emit s:outcome "usage" s:detail "seq must be a non-negative integer"; exit 2; }
  _valid_seq "$TOTAL" || { _emit s:outcome "usage" s:detail "total must be a non-negative integer"; exit 2; }
  [ "$SEQ" -ge 0 ] && [ "$SEQ" -lt 64 ] || { _emit s:outcome "usage" s:detail "seq must be 0..63"; exit 2; }
  [ "$TOTAL" -ge 1 ] && [ "$TOTAL" -le 64 ] || { _emit s:outcome "usage" s:detail "total must be 1..64"; exit 2; }
  [ "$SEQ" -lt "$TOTAL" ] || { _emit s:outcome "usage" s:detail "seq must be below total"; exit 2; }
  [ -n "$BRIEF_B64" ] || { _emit s:outcome "usage" s:detail "chunk data is empty"; exit 2; }
  [ "${#BRIEF_B64}" -le 40000 ] || { _emit s:outcome "usage" s:detail "chunk exceeds 40000 base64 chars"; exit 2; }
  case "$BRIEF_B64" in *[!A-Za-z0-9+/=]*) _emit s:outcome "usage" s:detail "chunk is not base64"; exit 2 ;; esac
  _recv_prune_staging
  mkdir -p "$DSTATE/chunks" 2>/dev/null || { _emit s:outcome "cannot-verify" s:detail "chunks dir not creatable"; exit 78; }
  [ -L "$DSTATE/chunks" ] && { _emit s:outcome "cannot-verify" s:detail "chunks dir is a symlink"; exit 78; }
  _cp="$DSTATE/chunks/$(printf '%02d' "$SEQ")"
  _put "$_cp" "$BRIEF_B64" || { _emit s:outcome "cannot-verify" s:detail "chunk write failed"; exit 78; }
  _emit s:outcome "chunk-stored" int:seq "$SEQ" int:total "$TOTAL"
  exit 0
fi

# ══ stage ═══════════════════════════════════════════════════════════════════════════════════
# Materialise the brief from the staged chunks (or the inline single chunk), verify its SHA-256, and
# materialise/reuse the worktree. Both halves are refusals-first: nothing is created before the brief
# is proven, and nothing is created in a worktree whose repo/branch/headroom cannot be proven.
if [ "$SUB" = "stage" ]; then
  exec 3>&1 1>&2
  [ -n "$BRIEF_SHA" ] || { _emit s:outcome "usage" s:detail "brief-sha256 is required"; exit 2; }
  case "$BRIEF_SHA" in *[!a-f0-9]*) _emit s:outcome "usage" s:detail "brief-sha256 must be lowercase hex"; exit 2 ;; esac
  [ "${#BRIEF_SHA}" -eq 64 ] || { _emit s:outcome "usage" s:detail "brief-sha256 must be 64 hex chars"; exit 2; }
  if [ -n "$WORKTREE" ] && { [ -n "$REUSE_WT" ] || [ -n "$CREATE_WT" ]; }; then
    _emit s:outcome "usage" s:detail "--worktree cannot be combined with --create-worktree/--reuse-worktree"; exit 2
  fi
  if [ -n "$WORKTREE" ] && ! _valid_abs_path "$WORKTREE"; then
    _emit s:outcome "usage" s:detail "worktree must be an absolute path with no '..' and no shell metacharacters"; exit 2
  fi
  if [ -n "$REPO" ] && ! _valid_repo "$REPO"; then
    _emit s:outcome "usage" s:detail "repo must be <owner>/<name>, each segment alphanumeric-led"; exit 2
  fi
  if [ -n "$BRANCH" ] && ! _valid_ref "$BRANCH"; then
    _emit s:outcome "usage" s:detail "branch failed validation (regex + git check-ref-format refs/heads/<branch>)"; exit 2
  fi
  if [ -n "$BASE" ] && ! _valid_ref "$BASE"; then
    _emit s:outcome "usage" s:detail "base failed validation (regex + git check-ref-format refs/heads/<base>)"; exit 2
  fi
  _recv_scrub_git

  # ── 1. the brief ────────────────────────────────────────────────────────────────────────────
  BPATH="$DSTATE/brief.md"
  if [ -e "$BPATH" ] && [ -L "$BPATH" ]; then
    _emit s:outcome "cannot-verify" s:detail "the brief path is a symlink"; exit 78
  fi
  _stage_args=( "$DSTATE" "$BPATH" "$BRIEF_SHA" "${BRIEF_B64:-}" )
  _sres="$(python3 - "${_stage_args[@]}" <<'PY'
import base64, gzip, hashlib, io, os, sys

dstate, target, want, inline = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
CAP = 2_000_000

def fail(msg):
    sys.stdout.write("FAIL\t" + msg)
    raise SystemExit(0)

parts = []
if inline:
    parts.append(inline)
else:
    cdir = os.path.join(dstate, "chunks")
    if not os.path.isdir(cdir):
        fail("no staged chunks and no inline payload")
    names = sorted(n for n in os.listdir(cdir) if n.isdigit())
    if not names:
        fail("no staged chunks")
    for n in names:
        parts.append(open(os.path.join(cdir, n), "rb").read().decode("ascii", "replace"))

blob = b"".join(base64.b64decode(p, validate=False) for p in parts if p)
# ⛔ STREAMING DECOMPRESSION WITH A HARD CAP — `gzip.decompress` allocates the WHOLE plaintext before
# anyone can check its size, so a 10 KB bomb is a cell-wide OOM before the cap is read.
try:
    fh = gzip.GzipFile(fileobj=io.BytesIO(blob))
    out = b""
    while True:
        chunk = fh.read(65536)
        if not chunk:
            break
        out += chunk
        if len(out) > CAP:
            fail("decompressed brief exceeds the 2000000-byte cap")
except (OSError, EOFError, ValueError) as exc:
    fail("gzip decode failed: %s" % (type(exc).__name__,))

digest = hashlib.sha256(out).hexdigest()
if digest != want:
    fail("brief-checksum-mismatch: got %s want %s" % (digest, want))

try:
    if os.path.islink(target):
        fail("brief target is a symlink")
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(out)
    os.chmod(target, 0o600)
except OSError as exc:
    fail("brief write failed: %s" % (type(exc).__name__,))
sys.stdout.write("OK\t%d\t%s" % (len(out), digest))
PY
)" || _sres="FAIL	python3 unavailable"
  case "$_sres" in
    OK*) ;;
    *)
      # ⛔ CHUNKS ARE CLEANED ON **BOTH** PATHS. A failure that leaves 64 chunks behind turns every
      # retry into a second 2 MB of residue on a cell that is already the constrained one.
      rm -rf "$DSTATE/chunks" 2>/dev/null || true
      # The python helper answers `FAIL<TAB><reason>`; the reason is the typed refusal, so it travels
      # as the outcome (the reasons it emits are the vocabulary: brief-checksum-mismatch, cap, gzip).
      _sreason="$(printf '%s' "$_sres" | sed -n 's/^FAIL	//p' | cut -c1-300)"
      _soutcome="cannot-verify"
      case "$_sreason" in
        brief-checksum-mismatch*) _soutcome="brief-checksum-mismatch" ;;
        *cap*) _soutcome="brief-too-large" ;;
      esac
      _emit s:outcome "$_soutcome" s:detail "${_sreason:-brief staging refused}"
      if [ "$_soutcome" = "cannot-verify" ]; then exit 78; fi
      exit 5
      ;;
  esac
  rm -rf "$DSTATE/chunks" 2>/dev/null || true
  _sz="${_sres#OK	}"; _sz="${_sz%%	*}"

  # ── 2. the worktree (or headed T3 project pre-check when --surface t3) ──────────────────────
  if [ "${SURFACE:-headless}" = "t3" ]; then
    if [ -n "$WORKTREE" ] || [ -n "$REUSE_WT" ]; then
      _emit s:outcome "usage" s:detail "--surface t3 forbids --worktree/--reuse-worktree (T3 creates the worktree from --base/--branch)"; exit 2
    fi
    if [ -z "$REPO" ] || [ -z "$BRANCH" ]; then
      _emit s:outcome "usage" s:detail "--surface t3 requires --repo and --branch"; exit 2
    fi
    BASE="${BASE:-main}"
    [ -f "$_RECV_HARNESS/repo-target.sh" ] || {
      _emit s:outcome "cannot-verify" s:detail "repo-target.sh absent from the harness"; exit 78; }
    # shellcheck source=/dev/null
    . "$_RECV_HARNESS/repo-target.sh" || { _emit s:outcome "cannot-verify" s:detail "repo-target.sh unreadable"; exit 78; }
    PRIMARY="$(_recv_find_repo "$REPO")"
    if [ -z "$PRIMARY" ]; then
      _emit s:outcome "repo-checkout-not-found" s:repo "$REPO" s:detail "no checkout under $CELL_HOME matches that repo slug"; exit 5
    fi
    if ! repo_target_assert "cell-dispatch $NAME" "$PRIMARY" "$REPO" >/dev/null 2>&1; then
      _emit s:outcome "repo-target-refused" s:repo "$REPO" s:worktree "$PRIMARY" s:detail "the primary checkout's origin is not the requested repo"; exit 72
    fi
    [ -f "$_RECV_HARNESS/wt-lifecycle.sh" ] || {
      _emit s:outcome "cannot-verify" s:detail "wt-lifecycle.sh absent from the harness"; exit 78; }
    # shellcheck source=/dev/null
    . "$_RECV_HARNESS/wt-lifecycle.sh" || { _emit s:outcome "cannot-verify" s:detail "wt-lifecycle.sh unreadable"; exit 78; }
    _local_has=0
    if git -C "$PRIMARY" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null 2>&1; then _local_has=1; fi
    _remote_out="$(git -C "$PRIMARY" ls-remote --heads origin -- "refs/heads/$BRANCH" 2>/dev/null)"
    _remote_rc=$?
    _remote_has=0
    [ -n "$_remote_out" ] && _remote_has=1
    if [ "$_remote_rc" != 0 ]; then
      _emit s:outcome "branch-existence-unmeasured" s:branch "$BRANCH" \
            s:detail "the remote branch probe could not be read, so 'free' cannot be asserted"; exit 5
    fi
    if [ "$_local_has" = 1 ] || [ "$_remote_has" = 1 ]; then
      _emit s:outcome "branch-exists" s:branch "$BRANCH" bool:local "$_local_has" bool:remote "$_remote_has"; exit 5
    fi
    git -C "$PRIMARY" fetch --quiet origin -- "+refs/heads/$BASE:refs/remotes/origin/$BASE" >/dev/null 2>&1 || {
      _emit s:outcome "cannot-verify" s:detail "fetch of base '$BASE' failed"; exit 78; }
    _remote_base="refs/remotes/origin/$BASE"
    if ! git -C "$PRIMARY" rev-parse --verify --quiet "$_remote_base" >/dev/null 2>&1; then
      _emit s:outcome "cannot-verify" s:detail "base '$BASE' does not resolve to a remote-tracking ref"; exit 78
    fi
    if ! wt_disk_admit "$PRIMARY" "$PRIMARY/.worktrees/$NAME"; then
      case "${WT_RESULT:-}" in
        *REFUSED-UNKNOWN*) _emit s:outcome "cannot-verify" s:detail "${WT_RESULT:-disk admission unmeasurable}"; exit 78 ;;
        *) _emit s:outcome "disk-headroom" s:detail "${WT_RESULT:-disk admission refused}"; exit 77 ;;
      esac
    fi
    _wt_identity_use "$PRIMARY"
    if [ "$_WT_ID_TAG" != "OK" ]; then
      _emit s:outcome "cannot-verify" s:worktree "$PRIMARY" s:detail "primary checkout identity unreadable: ${_WT_ID_REASON:-unknown}"; exit 78
    fi
    case "$_WT_ID_ORIGIN" in
      unreadable:*)
        _emit s:outcome "cannot-verify" s:worktree "$PRIMARY" s:detail "checkout repository destination unreadable: ${_WT_ID_ORIGIN#unreadable:}"; exit 78 ;;
    esac
    _j s:surface "t3" s:worktree "$PRIMARY" s:root "$_WT_ID_ROOT" s:gitdir "$_WT_ID_GD" \
       s:state "$_WT_ID_STATE" s:head "$_WT_ID_HEAD" s:base "origin/$BASE" s:branch "$BRANCH" \
       s:repo "$REPO" s:origin_hash "$_WT_ID_ORIGIN" \
       > "$DSTATE/stage.json.new" 2>/dev/null || {
      rm -f "$DSTATE/stage.json.new" 2>/dev/null || true
      _emit s:outcome "cannot-verify" s:detail "could not serialise the t3 stage identity"; exit 78
    }
    chmod 600 "$DSTATE/stage.json.new" 2>/dev/null || true
    if ! _replace_file "$DSTATE/stage.json.new" "$DSTATE/stage.json" 2>/dev/null; then
      rm -f "$DSTATE/stage.json.new" 2>/dev/null || true
      _emit s:outcome "cannot-verify" s:detail "could not install the t3 stage identity record"; exit 78
    fi
    _emit s:outcome "staged" s:surface "t3" s:brief_path "$BPATH" int:brief_bytes "$_sz" \
          s:brief_sha256 "$BRIEF_SHA" s:worktree "$PRIMARY" s:worktree_outcome "t3-project-ready" \
          s:base "origin/$BASE" s:branch "$BRANCH"
    exit 0
  fi

  WT="$WORKTREE"
  WT_OUTCOME="worktree-given"
  if [ -z "$WT" ]; then
    if [ -z "$REPO" ] || [ -z "$BRANCH" ]; then
      _emit s:outcome "usage" s:detail "either --worktree, or --repo with --branch, is required" \
            s:brief_path "$BPATH" int:brief_bytes "$_sz"
      exit 2
    fi
    BASE="${BASE:-main}"
    [ -f "$_RECV_HARNESS/repo-target.sh" ] || {
      _emit s:outcome "cannot-verify" s:detail "repo-target.sh absent from the harness"; exit 78; }
    # shellcheck source=/dev/null
    . "$_RECV_HARNESS/repo-target.sh" || { _emit s:outcome "cannot-verify" s:detail "repo-target.sh unreadable"; exit 78; }
    PRIMARY="$(_recv_find_repo "$REPO")"
    if [ -z "$PRIMARY" ]; then
      _emit s:outcome "repo-checkout-not-found" s:repo "$REPO" s:detail "no checkout under $CELL_HOME matches that repo slug"; exit 5
    fi
    WT="$PRIMARY/.worktrees/$NAME"
    WT_OUTCOME="worktree-created"
    [ -f "$_RECV_HARNESS/wt-lifecycle.sh" ] || {
      _emit s:outcome "cannot-verify" s:detail "wt-lifecycle.sh absent from the harness"; exit 78; }
    # shellcheck source=/dev/null
    . "$_RECV_HARNESS/wt-lifecycle.sh" || { _emit s:outcome "cannot-verify" s:detail "wt-lifecycle.sh unreadable"; exit 78; }

    if [ -n "$REUSE_WT" ]; then
      case "$BRANCH" in main|master)
        _emit s:outcome "cannot-reuse-primary-checkout" s:detail "refusing to reuse a worktree on $BRANCH"; exit 5 ;;
      esac
      _wt_for_branch="$(git -C "$PRIMARY" worktree list --porcelain 2>/dev/null \
        | awk -v b="refs/heads/$BRANCH" '$1=="worktree"{p=$2} $1=="branch" && $2==b {print p; exit}')"
      if [ -n "$_wt_for_branch" ]; then
        _preal="$(cd "$PRIMARY" 2>/dev/null && pwd -P)"
        _wreal="$(cd "$_wt_for_branch" 2>/dev/null && pwd -P)"
        if [ "$_preal" = "$_wreal" ] || [ -d "$_wt_for_branch/.git" ]; then
          _emit s:outcome "cannot-reuse-primary-checkout" s:worktree "$_wt_for_branch" \
                s:detail "that path is a PRIMARY checkout (.git is a directory), not a linked worktree"; exit 5
        fi
        if [ ! -f "$_wt_for_branch/.git" ]; then
          _emit s:outcome "cannot-reuse-primary-checkout" s:worktree "$_wt_for_branch" \
                s:detail "not a linked worktree (no .git file)"; exit 5
        fi
        WT="$_wt_for_branch"
        WT_OUTCOME="worktree-reused"
      else
        # The branch may exist with no worktree yet: materialise one at the canonical path, never
        # `reset --hard`/`clean` (the point of reuse is that the tree is preserved).
        if [ -e "$WT" ]; then
          _emit s:outcome "worktree-path-exists" s:worktree "$WT" s:detail "canonical path already holds something"; exit 5
        fi
        # Track whether the branch had to be materialised from origin. A remote-only branch has no
        # local refs/heads/$BRANCH, and git's DWIM guess follows remote.origin.fetch (a cell's
        # single-branch clone maps only main), so create the local branch from the fetched ref.
        _reuse_from_remote=0
        if ! git -C "$PRIMARY" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null 2>&1; then
          git -C "$PRIMARY" fetch --quiet origin -- "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" >/dev/null 2>&1 || \
            { _emit s:outcome "reuse-branch-not-found" s:branch "$BRANCH" s:detail "branch is neither local nor fetchable"; exit 5; }
          if ! git -C "$PRIMARY" rev-parse --verify --quiet "refs/remotes/origin/$BRANCH" >/dev/null 2>&1; then
            _emit s:outcome "reuse-branch-not-found" s:branch "$BRANCH" s:detail "branch is neither local nor fetchable"; exit 5
          fi
          _reuse_from_remote=1
        fi
        if ! wt_disk_admit "$PRIMARY" "$WT"; then
          case "${WT_RESULT:-}" in
            *REFUSED-UNKNOWN*) _emit s:outcome "cannot-verify" s:detail "${WT_RESULT:-disk admission unmeasurable}"; exit 78 ;;
            *) _emit s:outcome "disk-headroom" s:detail "${WT_RESULT:-disk admission refused}"; exit 77 ;;
          esac
        fi
        if [ "$_reuse_from_remote" = 1 ]; then
          # -b WITHOUT --track: git auto-tracks when the fetch refspec maps the branch (full
          # clone), while --track hard-fails on a single-branch cell clone.
          if ! git -C "$PRIMARY" worktree add -b "$BRANCH" -- "$WT" "refs/remotes/origin/$BRANCH" >/dev/null 2>&1; then
            wt_rollback "$PRIMARY" "$WT" "$BRANCH" 1 "refs/remotes/origin/$BRANCH" >/dev/null 2>&1 || true
            _emit s:outcome "cannot-verify" s:detail "git worktree add failed for reuse"; exit 78
          fi
        else
          if ! git -C "$PRIMARY" worktree add -- "$WT" "$BRANCH" >/dev/null 2>&1; then
            wt_rollback "$PRIMARY" "$WT" "$BRANCH" 0 "$BRANCH" >/dev/null 2>&1 || true
            _emit s:outcome "cannot-verify" s:detail "git worktree add failed for reuse"; exit 78
          fi
        fi
        WT_OUTCOME="worktree-reused-new-linked"
      fi
    else
      # create (explicit --create-worktree, or omitted --worktree with --repo/--branch)
      if [ -e "$WT" ]; then
        _emit s:outcome "worktree-path-exists" s:worktree "$WT" s:detail "the canonical path already exists"; exit 5
      fi
      _local_has=0
      if git -C "$PRIMARY" rev-parse --verify --quiet "refs/heads/$BRANCH" >/dev/null 2>&1; then _local_has=1; fi
      _remote_out="$(git -C "$PRIMARY" ls-remote --heads origin -- "refs/heads/$BRANCH" 2>/dev/null)"
      _remote_rc=$?
      _remote_has=0
      [ -n "$_remote_out" ] && _remote_has=1
      if [ "$_remote_rc" != 0 ]; then
        _emit s:outcome "branch-existence-unmeasured" s:branch "$BRANCH" \
              s:detail "the remote branch probe could not be read, so 'free' cannot be asserted"; exit 5
      fi
      if [ "$_local_has" = 1 ] || [ "$_remote_has" = 1 ]; then
        _emit s:outcome "branch-exists" s:branch "$BRANCH" bool:local "$_local_has" bool:remote "$_remote_has"; exit 5
      fi
      git -C "$PRIMARY" fetch --quiet origin -- "+refs/heads/$BASE:refs/remotes/origin/$BASE" >/dev/null 2>&1 || {
        _emit s:outcome "cannot-verify" s:detail "fetch of base '$BASE' failed"; exit 78; }
      _remote_base="refs/remotes/origin/$BASE"
      if ! git -C "$PRIMARY" rev-parse --verify --quiet "$_remote_base" >/dev/null 2>&1; then
        _emit s:outcome "cannot-verify" s:detail "base '$BASE' does not resolve to a remote-tracking ref"; exit 78
      fi
      if ! wt_disk_admit "$PRIMARY" "$WT"; then
        case "${WT_RESULT:-}" in
          *REFUSED-UNKNOWN*) _emit s:outcome "cannot-verify" s:detail "${WT_RESULT:-disk admission unmeasurable}"; exit 78 ;;
          *) _emit s:outcome "disk-headroom" s:detail "${WT_RESULT:-disk admission refused}"; exit 77 ;;
        esac
      fi
      mkdir -p "$PRIMARY/.worktrees" 2>/dev/null || true
      if ! git -C "$PRIMARY" worktree add -b "$BRANCH" -- "$WT" "$_remote_base" >/dev/null 2>&1; then
        # ⛔ ROLLBACK ON A FAILED ADD. An interrupted add leaves a LOCKED record and a 0-ahead ghost
        # branch; without the rollback the next attempt is refused by our own residue.
        wt_rollback "$PRIMARY" "$WT" "$BRANCH" 1 "$_remote_base" >/dev/null 2>&1 || true
        _emit s:outcome "cannot-verify" s:detail "git worktree add failed (rolled back)"; exit 78
      fi
    fi
    # ⛔ POST-CHECKS: the repo and the branch the worktree is ACTUALLY on, not the ones we asked for.
    if ! repo_target_assert "cell-dispatch $NAME" "$WT" "$REPO" >/dev/null 2>&1; then
      _emit s:outcome "repo-target-refused" s:repo "$REPO" s:worktree "$WT" s:detail "the worktree's origin is not the requested repo"; exit 72
    fi
    if ! repo_target_branch_assert "cell-dispatch $NAME" "$WT" "$BRANCH" "$REPO" >/dev/null 2>&1; then
      _emit s:outcome "repo-target-refused" s:branch "$BRANCH" s:worktree "$WT" s:detail "the worktree is not on the requested branch"; exit 72
    fi
  else
    # An explicit worktree: proven to exist, proven to be a real directory (not a symlink), and — when
    # a repo was named — proven to BE that repo.
    if [ ! -d "$WT" ] || [ -L "$WT" ]; then
      _emit s:outcome "worktree-path-missing" s:worktree "$WT" s:detail "not an existing real directory"; exit 5
    fi
    if [ -n "$REPO" ]; then
      [ -f "$_RECV_HARNESS/repo-target.sh" ] || { _emit s:outcome "cannot-verify" s:detail "repo-target.sh absent"; exit 78; }
      # shellcheck source=/dev/null
      . "$_RECV_HARNESS/repo-target.sh" || { _emit s:outcome "cannot-verify" s:detail "repo-target.sh unreadable"; exit 78; }
      if ! repo_target_assert "cell-dispatch $NAME" "$WT" "$REPO" >/dev/null 2>&1; then
        _emit s:outcome "repo-target-refused" s:repo "$REPO" s:worktree "$WT" s:detail "the worktree's origin is not the requested repo"; exit 72
      fi
    fi
  fi

  # ⛔ THE ACCEPTED CHECKOUT IDENTITY IS RECORDED FOR launch AND _run (#4152). `stage` may be the
  # only call that saw --repo/--branch (remote_dispatch passes them here, not to launch); launch
  # compares the checkout against this record, so an accepted branch cannot silently change between
  # stages. A nested directory, an unreadable commit or a branch mismatch is refused here too.
  _wt_identity_use "$WT"
  if [ "$_WT_ID_TAG" = "MISSING" ]; then
    _emit s:outcome "worktree-path-missing" s:worktree "$WT" s:detail "cannot resolve the worktree"
    exit 5
  fi
  if [ "$_WT_ID_TAG" != "OK" ]; then
    if [ "$_WT_ID_REASON" = "symbolic-ref-unreadable" ]; then
      _emit s:outcome "cannot-verify" s:worktree "$WT" \
            s:detail "checkout identity unreadable: $_WT_ID_REASON"
      exit 78
    fi
    _emit s:outcome "repo-target-refused" s:worktree "$WT" \
          s:detail "${_WT_ID_REASON:-checkout-identity-unreadable}"
    exit 72
  fi
  case "$_WT_ID_ORIGIN" in
    unreadable:*)
      _emit s:outcome "cannot-verify" s:worktree "$WT" \
            s:detail "checkout repository destination unreadable: ${_WT_ID_ORIGIN#unreadable:}"
      exit 78 ;;
  esac
  _STAGE_BRANCH=""
  if [ -n "$BRANCH" ]; then
    case "$_WT_ID_STATE" in
      named:"$BRANCH") _STAGE_BRANCH="$BRANCH" ;;
      *)
        _emit s:outcome "repo-target-refused" s:worktree "$WT" s:branch "$BRANCH" \
              s:detail "accepted branch '$BRANCH' does not match checkout state '$_WT_ID_STATE'"
        exit 72 ;;
    esac
  else
    case "$_WT_ID_STATE" in
      named:*) _STAGE_BRANCH="${_WT_ID_STATE#named:}" ;;
      *) _STAGE_BRANCH="" ;;
    esac
  fi
  _j s:worktree "$WT" s:root "$_WT_ID_ROOT" s:gitdir "$_WT_ID_GD" s:state "$_WT_ID_STATE" \
     s:head "$_WT_ID_HEAD" s:branch "$_STAGE_BRANCH" s:repo "$REPO" \
     s:origin_hash "$_WT_ID_ORIGIN" \
     > "$DSTATE/stage.json.new" 2>/dev/null || {
    rm -f "$DSTATE/stage.json.new" 2>/dev/null || true
    _emit s:outcome "cannot-verify" s:detail "could not serialise the stage identity"
    exit 78
  }
  if ! chmod 600 "$DSTATE/stage.json.new" 2>/dev/null; then
    rm -f "$DSTATE/stage.json.new" 2>/dev/null || true
    _emit s:outcome "cannot-verify" s:detail "could not secure the stage identity record"
    exit 78
  fi
  if ! _replace_file "$DSTATE/stage.json.new" "$DSTATE/stage.json" 2>/dev/null; then
    rm -f "$DSTATE/stage.json.new" 2>/dev/null || true
    _emit s:outcome "cannot-verify" s:detail "could not install the stage identity record"
    exit 78
  fi

  _emit s:outcome "staged" s:brief_path "$BPATH" int:brief_bytes "$_sz" \
        s:brief_sha256 "$BRIEF_SHA" s:worktree "$WT" s:worktree_outcome "$WT_OUTCOME"
  exit 0
fi

# ══ launch / _run ══════════════════════════════════════════════════════════════════════════
# `launch` is the foreground half (lock, validate, key-gate, write the manifest, DETACH the supervisor,
# poll briefly for its state) and `_run` is the detached supervisor (clean env, run the launcher,
# record the real status, hold the process lifetime). They share the clean-env bootstrap below — and it
# is a TOP-LEVEL snippet in both, never inside a returning function (`lane-env.sh`'s whole argument).
# ⛔ THE CLEAN-ENV BOOTSTRAP IS INLINED AT TOP LEVEL IN BOTH `launch` AND `_run`, AND IT IS NOT A
# FUNCTION ON PURPOSE. `lane-env.sh` sources a credentials file whose shape is `export -p`'s — i.e.
# `declare -x NAME=value` — and a `declare` inside a FUNCTION is function-scoped: it evaporates on
# return, so the snippet "runs" and the values are gone. That is the exact three-round defect
# `lane-env.sh` records in its own header, and it is why the same block of code appears twice rather
# than once in a helper. ⛔ Do not "tidy" this into a function; it will silently stop working.

_lock_dir() { printf '%s\n' "$O/state/remote-dispatch/lock-$NAME"; }
_lock_owner() { # prints the dispatch_id recorded in the lock, if any
  local d; d="$(_lock_dir)"
  [ -f "$d/owner" ] || return 0
  head -n1 "$d/owner" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}
_lock_release() {
  local d; d="$(_lock_dir)"
  # ⛔ OWNER-CHECKED. A supervisor that finished must not delete a lock a NEWER dispatch took after its
  # own was reclaimed — that is how two runs end up believing they hold the name.
  if [ "$(_lock_owner)" = "$DISPATCH_ID" ]; then rm -rf "$d" 2>/dev/null || true; fi
}
_lock_acquire() {
  local d rc i age pid
  d="$(_lock_dir)"
  if mkdir "$d" 2>/dev/null; then
    # Line 1 is the owning dispatch id, line 2 the locking pid: the id is what the OWNER CHECK compares
    # and the pid is what proves the lock stale.
    ( umask 077; printf '%s\n%s\n' "$DISPATCH_ID" "$$" > "$d/owner" ) 2>/dev/null || true
    chmod 600 "$d/owner" 2>/dev/null || true
    LOCK_HELD=1
    return 0
  fi
  # Occupied. An EMPTY lock dir is HELD until a 15 s grace has passed: `mkdir` succeeds a moment before
  # the owner file is written, so treating "no owner yet" as stale would hand the lock to a racing peer.
  if [ -d "$d" ] && [ ! -f "$d/owner" ]; then
    age=9999
    # `stat -c` is GNU-only and `date -d` is GNU-only; `find -newermt` is not portable either. Use the
    # directory's own mtime through `ls -dn` (portable: column 6/7/8 is date/time) — but the honest,
    # portable primitive here is python3, which is already a hard dependency of this file.
    age="$(python3 -c '
import os, sys, time
try:
    st = os.stat(sys.argv[1])
except OSError:
    print(9999); raise SystemExit(0)
print(int(time.time() - st.st_mtime))
' "$d" 2>/dev/null || printf '9999')"
    if [ "${age:-9999}" -lt 15 ]; then
      return 1
    fi
  fi
  # Provably stale: the owner pid is DEAD.
  # ⛔ THE OWNER PID MUST BE THE LIVE MEMBER OF THE CHAIN, AND THE SUPERVISOR TAKES IT OVER. `launch`'s
  # process EXITS at the handoff, and `_run` (a different pid, in a different session) owns the lock from
  # then on — so an owner file that still named the launcher's pid read "provably stale" for a dispatch
  # that was merely mid-startup, and a second dispatch of the same name reclaimed it and ran a SECOND
  # supervisor on one worktree. `_run` therefore rewrites this file with its own pid the moment it
  # establishes ownership (and refuses if the id it finds there is not its own).
  pid=""
  [ -f "$d/owner" ] && pid="$(sed -n '2p' "$d/owner" 2>/dev/null | tr -d '[:space:]')"
  case "$pid" in ''|*[!0-9]*) pid="" ;; esac
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then return 1; fi
  rc=0
  mv "$d" "$d.reap.$$" 2>/dev/null || rc=1
  [ "$rc" = 0 ] || return 1
  rm -rf "$d.reap.$$" 2>/dev/null || true
  if mkdir "$d" 2>/dev/null; then
    ( umask 077; printf '%s\n%s\n' "$DISPATCH_ID" "$$" > "$d/owner" ) 2>/dev/null || true
    LOCK_HELD=1
    return 0
  fi
  return 1
}

_detach_alive() { # <unit_or_session> <backend>
  case "${2:-}" in
    systemd)
      _systemd_env
      systemctl --user is-active --quiet "${1:-}" 2>/dev/null
      ;;
    tmux)
      local prev="${TMUX:-}"
      unset TMUX
      tmux has-session -t "=${1:-}" >/dev/null 2>&1
      local rc=$?
      if [ -n "$prev" ]; then TMUX="$prev"; export TMUX; fi
      return "$rc"
      ;;
    *) return 1 ;;
  esac
}

if [ "$SUB" = "launch" ]; then
  exec 3>&1 1>&2
  [ -n "$BRIEF_PATH" ] || { _emit s:outcome "usage" s:detail "brief-path is required"; exit 2; }
  _valid_abs_path "$BRIEF_PATH" || { _emit s:outcome "usage" s:detail "brief-path must be absolute with no '..'"; exit 2; }
  if [ -n "$BACKSTOP_S" ]; then
    _valid_uint "$BACKSTOP_S" || { _emit s:outcome "usage" s:detail "backstop-s must be a non-negative integer"; exit 2; }
    [ "$BACKSTOP_S" -ge 1 ] || { _emit s:outcome "usage" s:detail "backstop-s must be >= 1"; exit 2; }
  fi
  case "${KIND:-bg}" in bg|prfix) ;; *) _emit s:outcome "usage" s:detail "kind must be bg or prfix"; exit 2 ;; esac
  KIND="${KIND:-bg}"
  SETTLE_S="${SETTLE_S:-5}"
  _valid_uint "$SETTLE_S" || { _emit s:outcome "usage" s:detail "settle-s must be an integer"; exit 2; }
  [ "$SETTLE_S" -ge 2 ] && [ "$SETTLE_S" -le 30 ] || { _emit s:outcome "usage" s:detail "settle-s must be 2..30"; exit 2; }
  if { [ -n "$PROVIDER" ] && [ -z "$MODEL" ]; } || { [ -z "$PROVIDER" ] && [ -n "$MODEL" ]; }; then
    _emit s:outcome "usage" s:detail "provider and model must be given together"; exit 2
  fi
  if [ -n "$PROVIDER" ] && ! _valid_provider "$PROVIDER"; then
    _emit s:outcome "usage" s:detail "provider failed validation"; exit 2
  fi
  if [ -n "$MODEL" ] && ! _valid_model "$MODEL"; then
    _emit s:outcome "usage" s:detail "model failed validation"; exit 2
  fi
  if [ -n "$BRANCH" ] && ! _valid_ref "$BRANCH"; then
    _emit s:outcome "usage" s:detail "branch failed validation (regex + git check-ref-format refs/heads/<branch>)"; exit 2
  fi

  # ⛔ LOCK FIRST, `.pid` SECOND. The launcher writes its `.pid` only after its own gates have run, so a
  # concurrent `launch` in that window would see no `.pid` and start a SECOND lane on the same name.
  LOCK_HELD=0
  if ! _lock_acquire; then
    _emit s:outcome "lane-already-running" s:name "$NAME" s:lock "$(_lock_dir)" \
          s:detail "another dispatch holds this name's launch lock"; exit 5
  fi
  # EVERY pre-spawn refusal below must release the lock: a trap, disarmed on the handoff to `_run`.
  _launch_cleanup() {
    if [ "${LOCK_HELD:-0}" = "1" ]; then _lock_release; fi
  }
  trap _launch_cleanup EXIT

  # The brief must still be the regular file we staged (a symlink swapped in after `stage` is the TOCTOU
  # the launcher's own append would follow).
  if [ -L "$BRIEF_PATH" ] || [ ! -f "$BRIEF_PATH" ]; then
    _emit s:outcome "cannot-verify" s:detail "the brief is not a regular file (or is a symlink) at launch time"; exit 78
  fi

  # Existing flat state belongs to the launcher; a live pid with no `.rc` is a REAL running lane.
  _old_pid="$(cat "$O/bg/$NAME.pid" 2>/dev/null | tr -d '[:space:]' || true)"
  _old_rc="$(cat "$O/bg/$NAME.rc" 2>/dev/null | tr -d '[:space:]' || true)"
  case "$_old_pid" in ''|*[!0-9]*) _old_pid="" ;; esac
  if [ -n "$_old_pid" ] && [ -z "$_old_rc" ] && kill -0 "$_old_pid" 2>/dev/null; then
    _emit s:outcome "lane-already-running" s:name "$NAME" int:pid "$_old_pid" \
          s:detail "that name already has a live worker with no terminal record"; exit 5
  fi

  # ⛔ THE CALLER'S CHOICE IS SEEDED BEFORE THE BOOTSTRAP. `_clean_env_bootstrap` decides what to RESTORE
  # from what `PI_LANE_PROVIDER`/`PI_LANE_MODEL` held when it started — so a `--provider` that only lived
  # in a local variable was never the caller's choice at all, and the manifest (and therefore `_run`)
  # silently carried whatever the ambient environment happened to hold.
  if [ -n "$PROVIDER" ]; then
    PI_LANE_PROVIDER="$PROVIDER"; PI_LANE_MODEL="$MODEL"
    export PI_LANE_PROVIDER PI_LANE_MODEL
  fi
  if [ "${SURFACE:-headless}" = "t3" ]; then
    if [ ! -f "$DSTATE/stage.json" ] || [ -L "$DSTATE/stage.json" ]; then
      _emit s:outcome "cannot-verify" s:detail "surface=t3 launch requires a staged identity record"; exit 78
    fi
    exec 4< <(python3 - "$DSTATE/stage.json" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
for k in ("surface", "worktree", "base", "branch", "repo", "origin_hash", "root", "gitdir"):
    v = d.get(k)
    sys.stdout.buffer.write(("" if v is None else str(v)).encode("utf-8") + b"\0")
PY
)
    IFS= read -r -d '' T3S_SURF <&4 || true
    IFS= read -r -d '' T3S_WT <&4 || true
    IFS= read -r -d '' T3S_BASE <&4 || true
    IFS= read -r -d '' T3S_BRANCH <&4 || true
    IFS= read -r -d '' T3S_REPO <&4 || true
    IFS= read -r -d '' T3S_ORIGIN <&4 || true
    IFS= read -r -d '' T3S_ROOT <&4 || true
    IFS= read -r -d '' T3S_GD <&4 || true
    exec 4<&-
    if [ "$T3S_SURF" != "t3" ] || [ -z "$T3S_WT" ] || [ -z "$T3S_BRANCH" ] || [ -z "$T3S_BASE" ]; then
      _emit s:outcome "cannot-verify" s:detail "stage.json is not a valid surface=t3 record"; exit 78
    fi
    if [ -z "$T3S_ROOT" ] || [ -z "$T3S_GD" ]; then
      _emit s:outcome "cannot-verify" s:detail "stage.json is missing root or gitdir identity"; exit 78
    fi
    if [ -n "$BRANCH" ] && [ "$BRANCH" != "$T3S_BRANCH" ]; then
      _emit s:outcome "repo-target-refused" s:branch "$BRANCH" s:detail "staged branch '$T3S_BRANCH' differs from launch branch '$BRANCH'"; exit 72
    fi
    if [ -n "$WORKTREE" ]; then
      _w_real="$(CDPATH= cd -P -- "$WORKTREE" 2>/dev/null && pwd -P)" || _w_real=""
      if [ "$_w_real" != "$T3S_ROOT" ]; then
        _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" \
              s:detail "launch worktree '$WORKTREE' does not match staged root '$T3S_ROOT'"; exit 72
      fi
    fi
    _wt_identity_use "$T3S_WT"
    if [ "$_WT_ID_TAG" = "MISSING" ]; then
      _emit s:outcome "worktree-path-missing" s:worktree "$T3S_WT" s:detail "staged primary checkout no longer exists"; exit 5
    fi
    if [ "$_WT_ID_TAG" != "OK" ]; then
      _emit s:outcome "cannot-verify" s:worktree "$T3S_WT" s:detail "primary checkout identity unreadable: ${_WT_ID_REASON:-unknown}"; exit 78
    fi
    case "$_WT_ID_ORIGIN" in
      unreadable:*)
        _emit s:outcome "cannot-verify" s:worktree "$T3S_WT" s:detail "checkout repository destination unreadable: ${_WT_ID_ORIGIN#unreadable:}"; exit 78 ;;
    esac
    if [ "$_WT_ID_ROOT" != "$T3S_ROOT" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$T3S_WT" \
            s:detail "staged checkout root '$T3S_ROOT' differs from current root '$_WT_ID_ROOT'"; exit 72
    fi
    if [ "$_WT_ID_GD" != "$T3S_GD" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$T3S_WT" \
            s:detail "staged Git directory '$T3S_GD' differs from current '$_WT_ID_GD'"; exit 72
    fi
    if [ -n "$T3S_ORIGIN" ] && [ "$T3S_ORIGIN" != "legacy" ] && [ "$_WT_ID_ORIGIN" != "$T3S_ORIGIN" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$T3S_WT" \
            s:detail "accepted checkout repository destination '$T3S_ORIGIN' differs from current '$_WT_ID_ORIGIN'"; exit 72
    fi
    T3LD_SH="${_RECV_HARNESS:-}/t3-lane-dispatch.sh"
    if [ ! -f "$T3LD_SH" ]; then
      _emit s:outcome "cannot-verify" s:detail "t3-lane-dispatch.sh absent from the harness"; exit 78
    fi
    if [ -L "$O/bg/$NAME.t3.json" ]; then
      _emit s:outcome "cannot-verify" s:surface "t3" s:name "$NAME" \
            s:detail "refusing symlinked t3 state record $O/bg/$NAME.t3.json"; exit 78
    fi
    if [ -f "$O/bg/$NAME.t3.json" ]; then
      _t3_cur="$(O="$O" bash "$T3LD_SH" --status "$NAME" --o "$O" --json 2>/dev/null || printf '')"
      _t3_cur_st="$(python3 - "$_t3_cur" <<'PY'
import json, sys
try:
    raw = (sys.argv[1] or "").strip()
    d = json.loads(raw[raw.find("{"):]) if "{" in raw else {}
    print(str(d.get("status") or "") if isinstance(d, dict) else "")
except Exception:
    print("")
PY
)"
      case "$_t3_cur_st" in
        running|needs_input)
          _emit s:outcome "lane-already-running" s:surface "t3" s:name "$NAME" s:t3_status "$_t3_cur_st" \
                s:detail "that name already has a live T3 thread ($_t3_cur_st)"; exit 5 ;;
      esac
    fi
    MANIFEST_OUT="$DSTATE/manifest.json"
    _j s:surface "t3" s:dispatch_id "$DISPATCH_ID" s:name "$NAME" s:worktree "$T3S_WT" \
       s:brief "$BRIEF_PATH" s:base "$T3S_BASE" s:branch "$T3S_BRANCH" s:repo "$T3S_REPO" \
       s:provider "${PI_LANE_PROVIDER:-}" s:model "${PI_LANE_MODEL:-}" s:kind "$KIND" \
       s:o "$O" s:o_work "$O_WORK" s:harness "${_RECV_HARNESS:-}" s:cell_home "${CELL_HOME:-}" \
       s:checkout_origin_hash "$T3S_ORIGIN" \
       > "$MANIFEST_OUT.new" 2>/dev/null || { _emit s:outcome "cannot-verify" s:detail "could not serialise the t3 manifest"; exit 78; }
    chmod 600 "$MANIFEST_OUT.new" 2>/dev/null || true
    mv -f "$MANIFEST_OUT.new" "$MANIFEST_OUT" 2>/dev/null || { _emit s:outcome "cannot-verify" s:detail "could not install the t3 manifest"; exit 78; }

    _recv_scrub_git
    unset GH_REPO TMUX ENV_FILE LANE_PREFLIGHT LANE_REGISTRY WIP_RESCUE_DISABLE
    unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT ANTHROPIC_API_KEY OPENAI_API_KEY
    t3_argv=(--name "$NAME" --project "$T3S_WT" --brief "$BRIEF_PATH"
             --base "$T3S_BASE" --branch "$T3S_BRANCH" --kind "$KIND" --o "$O" --json)
    if [ -n "${PI_LANE_PROVIDER:-}" ] && [ -n "${PI_LANE_MODEL:-}" ]; then
      t3_argv+=(--provider "$PI_LANE_PROVIDER" --model "$PI_LANE_MODEL")
    fi
    O="$O" O_WORK="$O_WORK" bash "$T3LD_SH" "${t3_argv[@]}" >"$DSTATE/dispatch.out" 2>"$DSTATE/dispatch.err"
    _t3_rc=$?
    _t3_now="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')"
    exec 4< <(python3 - "$DSTATE/dispatch.out" <<'PY'
import json, sys
d = {}
try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
        raw = fh.read().strip()
    idx = raw.find("{")
    if idx >= 0:
        obj, _ = json.JSONDecoder().raw_decode(raw, idx)
        if isinstance(obj, dict):
            d = obj
except Exception:
    d = {}
for k in ("threadId", "runId", "link", "refused", "detail"):
    v = d.get(k)
    sys.stdout.buffer.write(("" if v is None else str(v)).encode("utf-8") + b"\0")
PY
)
    IFS= read -r -d '' T3_TID <&4 || true
    IFS= read -r -d '' T3_RID <&4 || true
    IFS= read -r -d '' T3_LINK <&4 || true
    IFS= read -r -d '' T3_REF <&4 || true
    IFS= read -r -d '' T3_DET <&4 || true
    exec 4<&-
    if [ "$_t3_rc" -eq 0 ] && [ -n "$T3_TID" ]; then
      _j s:surface "t3" s:dispatch_id "$DISPATCH_ID" int:nb_rc 0 \
         s:thread_id "$T3_TID" s:run_id "$T3_RID" s:thread_link "$T3_LINK" \
         s:worktree "$T3S_WT" s:branch "$T3S_BRANCH" s:detach_backend "t3" \
         s:started_at "$_t3_now" > "$DSTATE/state.json.new" 2>/dev/null || true
      chmod 600 "$DSTATE/state.json.new" 2>/dev/null || true
      mv -f "$DSTATE/state.json.new" "$DSTATE/state.json" 2>/dev/null || true
      _lock_release; trap - EXIT
      _emit s:outcome "launched" s:surface "t3" s:dispatch_id "$DISPATCH_ID" \
            s:worktree "$T3S_WT" s:brief "$BRIEF_PATH" s:detach_backend "t3" \
            s:thread_id "$T3_TID" s:run_id "$T3_RID" s:thread_link "$T3_LINK" \
            bool:state_recorded 1
      exit 0
    fi
    _fail_rc="$_t3_rc"
    if [ "$_fail_rc" -eq 0 ]; then
      _fail_rc=78
      [ -n "$T3_DET" ] || T3_DET="t3-lane-dispatch exited 0 without returning a threadId"
    fi
    _ref_out="${T3_REF:-}"
    if [ -z "$_ref_out" ]; then
      case "$_fail_rc" in
        2) _ref_out="usage" ;;
        *) _ref_out="cannot-verify" ;;
      esac
    fi
    _j s:surface "t3" s:dispatch_id "$DISPATCH_ID" int:nb_rc "$_fail_rc" \
       s:error "$_ref_out" s:detail "${T3_DET:-t3-lane-dispatch exited $_fail_rc}" \
       s:worktree "$T3S_WT" s:started_at "$_t3_now" > "$DSTATE/state.json.new" 2>/dev/null || true
    chmod 600 "$DSTATE/state.json.new" 2>/dev/null || true
    mv -f "$DSTATE/state.json.new" "$DSTATE/state.json" 2>/dev/null || true
    _lock_release; trap - EXIT
    _emit s:outcome "$_ref_out" s:surface "t3" s:dispatch_id "$DISPATCH_ID" \
          int:gate_rc "$_fail_rc" s:detail "${T3_DET:-t3-lane-dispatch exited $_fail_rc}"
    exit "$_fail_rc"
  fi

  # ── CLEAN-ENV BOOTSTRAP (TOP LEVEL — see the note where the function would have been) ──────
  # 1. SAVE what the caller owns. `:-` EVERYWHERE: under `set -u` a bare `$OR` is an exit.
  _S_HOME="${HOME:-}"; _S_CELL="${CELL_HOME:-}"; _S_O="${O:-}"; _S_OW="${O_WORK:-}"
  _S_OR="${OR:-}"; _S_PROV="${PI_LANE_PROVIDER:-}"; _S_MODEL="${PI_LANE_MODEL:-}"
  _S_AIP="${AGENT_INFRA_PATH:-}"; _S_REG="${LANE_REGISTRY_REPO:-}"
  _S_WT="${WORKTREE:-}"; _S_REPO="${REPO:-}"; _S_NAME="${NAME:-}"; _S_BRANCH="${BRANCH:-}"
  ENV_FILE="${ENV_FILE:-$HOME/keys.env}"
  _S_ENVF="$ENV_FILE"
  # Clear inherited repository-selection/config before loading the defaults (existing pre-loader
  # cleanup); then isolate only repository-local settings the loader supplied while keeping its
  # transport/tracing settings.
  _recv_scrub_git
  # 2. SOURCE AT TOP LEVEL — `declare -x` from the file must survive, which it cannot inside a function.
  if [ -f "$ENV_FILE" ] && [ -f "${_RECV_HARNESS:-}/lane-env.sh" ]; then
    # shellcheck source=/dev/null
    . "$_RECV_HARNESS/lane-env.sh" || true
  fi
  _recv_scrub_git_local
  # 3. RESTORE. HOME/CELL_HOME/O always; the dispatch-owned and split-root values only when the caller
  #    actually had one (a `keys.env` that names a different O_WORK/AGENT_INFRA_PATH must not be
  #    silently overruled BY the restore when the caller never set it).
  HOME="$_S_HOME"; CELL_HOME="$_S_CELL"; export HOME CELL_HOME
  if [ -n "$_S_O" ]; then O="$_S_O"; fi
  if [ -n "$_S_OW" ]; then O_WORK="$_S_OW"; fi
  if [ -n "$_S_OR" ]; then OR="$_S_OR"; export OR; fi
  if [ -n "$_S_AIP" ]; then AGENT_INFRA_PATH="$_S_AIP"; export AGENT_INFRA_PATH; fi
  if [ -n "$_S_REG" ]; then LANE_REGISTRY_REPO="$_S_REG"; export LANE_REGISTRY_REPO; fi
  #    The CALLER's (provider, model) outrank the file's: a credentials file may not re-target the lane.
  if [ -n "$_S_PROV" ]; then PI_LANE_PROVIDER="$_S_PROV"; export PI_LANE_PROVIDER; fi
  if [ -n "$_S_MODEL" ]; then PI_LANE_MODEL="$_S_MODEL"; export PI_LANE_MODEL; fi
  if [ -n "${AGENT_INFRA_PATH:-}" ] && [ -z "${LANE_REGISTRY_REPO:-}" ]; then
    LANE_REGISTRY_REPO="$AGENT_INFRA_PATH"; export LANE_REGISTRY_REPO
  fi
  # ⛔ THE ACCEPTED DISPATCH ARGUMENTS OUTRANK THE LOADER (#4152). `keys.env` is the controller's
  # environment and may carry its own WORKTREE/REPO/NAME/BRANCH/ENV_FILE; the work order's worktree is
  # an argument, not a box default, so it is restored before anything reads it or writes the manifest.
  WORKTREE="$_S_WT"; REPO="$_S_REPO"; NAME="$_S_NAME"; BRANCH="$_S_BRANCH"; ENV_FILE="$_S_ENVF"
  export O O_WORK
  # 4. PATH: `gh-limit` first then `gh-rest` (so `gh-rest` ends ahead of the restricted shim), then the
  #    agent bin. Each prepend is idempotent, because this block runs again in `_run`.
  if [ -d "${_RECV_WORK:-$O}/gh-limit" ]; then _recv_path_prepend "${_RECV_WORK:-$O}/gh-limit" >/dev/null; fi
  if [ -d "${_RECV_WORK:-$O}/gh-rest" ]; then _recv_path_prepend "${_RECV_WORK:-$O}/gh-rest" >/dev/null; fi
  _recv_path_prepend "$HOME/.pi/agent/bin" >/dev/null
  export PATH
  # ⛔ `GH_REPO` MUST GO: an inherited value retargets every `gh` call in the lane.
  unset GH_REPO

  if [ -z "$_RECV_HARNESS" ] || [ ! -f "$_RECV_HARNESS/key-gate.sh" ]; then
    _emit s:outcome "cannot-verify" s:detail "key-gate.sh absent from the harness"; exit 78
  fi
  # shellcheck source=/dev/null
  . "$_RECV_HARNESS/key-gate.sh" || { _emit s:outcome "cannot-verify" s:detail "key-gate.sh unreadable"; exit 78; }

  # ⛔ THE ACCEPTED IDENTITY, preserved from stage and bound for _run (#4152). The worktree argument
  # has no branch at launch for a remote_dispatch caller, so the staged record supplies it.
  _stage_json_read "$DSTATE/stage.json"
  if [ "$_SJ_STATUS" = "bad" ]; then
    _emit s:outcome "cannot-verify" s:worktree "$WORKTREE" \
          s:detail "staged checkout identity unusable: ${_SJ_ERROR:-unreadable}"
    exit 78
  fi
  # A brief at the receiver's own staged path is a handoff from `stage`: its accepted checkout
  # identity is required even when the record vanished. A direct caller passes its own brief
  # elsewhere and has no stage record to require.
  _bp_dir="$(cd "${BRIEF_PATH%/*}" 2>/dev/null && pwd -P)" || _bp_dir=""
  _ds_dir="$(cd "$DSTATE" 2>/dev/null && pwd -P)" || _ds_dir=""
  if [ -n "$_bp_dir" ] && [ -n "$_ds_dir" ] \
     && [ "$_bp_dir/${BRIEF_PATH##*/}" = "$_ds_dir/brief.md" ] \
     && [ "$_SJ_STATUS" = "absent" ]; then
    _emit s:outcome "cannot-verify" s:worktree "$WORKTREE" \
          s:detail "the staged brief has no accepted checkout identity record; cannot verify the checkout"
    exit 78
  fi
  _wt_identity_use "$WORKTREE"
  if [ "$_WT_ID_TAG" = "MISSING" ]; then
    _emit s:outcome "worktree-path-missing" s:worktree "$WORKTREE" s:detail "cannot resolve the worktree"
    exit 5
  fi
  if [ "$_WT_ID_TAG" != "OK" ]; then
    if [ "$_WT_ID_REASON" = "symbolic-ref-unreadable" ]; then
      _emit s:outcome "cannot-verify" s:worktree "$WORKTREE" \
            s:detail "checkout identity unreadable: $_WT_ID_REASON"
      exit 78
    fi
    _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" \
          s:detail "${_WT_ID_REASON:-checkout-identity-unreadable}"
    exit 72
  fi
  case "$_WT_ID_ORIGIN" in
    unreadable:*)
      _emit s:outcome "cannot-verify" s:worktree "$WORKTREE" \
            s:detail "checkout repository destination unreadable: ${_WT_ID_ORIGIN#unreadable:}"
      exit 78 ;;
  esac
  if [ "$_SJ_STATUS" = "ok" ]; then
    if [ "$_SJ_ROOT" != "$_WT_ID_ROOT" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" \
            s:detail "staged checkout root '$_SJ_ROOT' differs from current root '$_WT_ID_ROOT'"
      exit 72
    fi
    if [ "$_SJ_GITDIR" != "$_WT_ID_GD" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" \
            s:detail "staged Git directory '$_SJ_GITDIR' differs from current '$_WT_ID_GD'"
      exit 72
    fi
    if [ "$_SJ_STATE" != "$_WT_ID_STATE" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" \
            s:detail "accepted checkout state '$_SJ_STATE' but current state is '$_WT_ID_STATE'"
      exit 72
    fi
    if [ "$_SJ_HEAD" != "$_WT_ID_HEAD" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" \
            s:detail "accepted checkout commit '$_SJ_HEAD' but current HEAD is '$_WT_ID_HEAD'"
      exit 72
    fi
    if [ -n "$_SJ_ORIGIN" ] && [ "$_SJ_ORIGIN" != "legacy" ] && [ "$_SJ_ORIGIN" != "$_WT_ID_ORIGIN" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" \
            s:detail "accepted checkout repository destination '$_SJ_ORIGIN' differs from current '$_WT_ID_ORIGIN'"
      exit 72
    fi
  fi
  _ACC_BRANCH="$_SJ_BRANCH"
  if [ -n "$BRANCH" ]; then
    if [ -n "$_ACC_BRANCH" ] && [ "$_ACC_BRANCH" != "$BRANCH" ]; then
      _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" s:branch "$BRANCH" \
            s:detail "staged branch '$_ACC_BRANCH' differs from launch branch '$BRANCH'"
      exit 72
    fi
    _ACC_BRANCH="$BRANCH"
  fi
  if [ -n "$_ACC_BRANCH" ]; then
    case "$_WT_ID_STATE" in
      named:"$_ACC_BRANCH") ;;
      *)
        _emit s:outcome "repo-target-refused" s:worktree "$WORKTREE" s:branch "$_ACC_BRANCH" \
              s:detail "accepted branch '$_ACC_BRANCH' but checkout state is '$_WT_ID_STATE'"
        exit 72 ;;
    esac
  fi
  _CHK_STATE="$_WT_ID_STATE"; _CHK_ROOT="$_WT_ID_ROOT"; _CHK_GD="$_WT_ID_GD"; _CHK_HEAD="$_WT_ID_HEAD"
  _CHK_ORIGIN="$_WT_ID_ORIGIN"
  _REC_BRANCH="$_ACC_BRANCH"
  if [ -z "$_REC_BRANCH" ]; then
    case "$_CHK_STATE" in named:*) _REC_BRANCH="${_CHK_STATE#named:}" ;; *) _REC_BRANCH="" ;; esac
  fi
  _REC_REPO="$REPO"; [ -n "$_REC_REPO" ] || _REC_REPO="$_SJ_REPO"
  cd "$_CHK_ROOT" 2>/dev/null || { _emit s:outcome "worktree-path-missing" s:worktree "$WORKTREE" s:detail "cannot cd into the worktree"; exit 5; }

  # `$KEY_GATE_OUT` must be WRITABLE and not a symlink: the probe's own line is the only evidence a
  # refusal 82 carries, so a read-only or redirected file turns a key failure into a mystery.
  KEY_GATE_OUT="$DSTATE/key-gate.line"
  if [ -L "$KEY_GATE_OUT" ]; then
    _emit s:outcome "cannot-verify" s:detail "the key-gate output path is a symlink"; exit 78
  fi
  if ! ( umask 077; : > "$KEY_GATE_OUT" ) 2>/dev/null; then
    _emit s:outcome "cannot-verify" s:detail "the key-gate output path is not writable"; exit 78
  fi
  chmod 600 "$KEY_GATE_OUT" 2>/dev/null || true
  # ⛔ REDIRECTED, NEVER CAPTURED WITH `$(…)`: a command substitution runs the gate in a subshell, so
  # the `declare -x` names it resolves would evaporate exactly as `lane-env.sh` documents.
  key_gate_assert "remote-dispatch $NAME" "$HOME" "${PI_LANE_PROVIDER:-deepseek}" "${PI_LANE_MODEL:-deepseek-flash}" > "$KEY_GATE_OUT" 2>&1
  _kg_rc=$?
  if [ "$_kg_rc" = 82 ]; then
    _emit s:outcome "key-refused" int:gate_rc "$_kg_rc" s:key_gate_out "$KEY_GATE_OUT" \
          s:detail "the key gate refused this cell's credentials for the requested provider/model"; exit 82
  fi
  if [ "$_kg_rc" != 0 ]; then
    # Anything other than a clean pass or a typed 82 is UNKNOWN, and unknown must not spawn.
    _emit s:outcome "cannot-verify" int:gate_rc "$_kg_rc" s:key_gate_out "$KEY_GATE_OUT" \
          s:detail "the key gate neither passed nor produced its declared refusal"; exit 78
  fi

  _sn="$(_safe_name "$NAME")"
  _sid="$(printf '%s' "$DISPATCH_ID" | cut -c1-8)"
  _USVC="lane-${_sn}-${_sid}.service"
  _TSESS="lane-${_sn}-${_sid}"

  # The manifest is JSON — parsed by `_run` with python3 reading NUL-delimited fields, NEVER `. file`
  # or `eval` (a name with a newline would otherwise become code).
  MANIFEST_OUT="$DSTATE/manifest.json"
  _j s:dispatch_id "$DISPATCH_ID" s:name "$NAME" s:worktree "$WORKTREE" s:brief "$BRIEF_PATH" \
     s:backstop_s "${BACKSTOP_S:-}" s:kind "$KIND" s:provider "${PI_LANE_PROVIDER:-}" \
     s:model "${PI_LANE_MODEL:-}" s:settle_s "$SETTLE_S" s:o "$O" s:o_work "$O_WORK" \
     s:harness "${_RECV_HARNESS:-}" s:unit "$_USVC" s:session "$_TSESS" \
     s:cell_home "${CELL_HOME:-}" s:env_file "${ENV_FILE:-}" \
     s:checkout_root "$_CHK_ROOT" s:checkout_gitdir "$_CHK_GD" s:checkout_state "$_CHK_STATE" \
     s:checkout_head "$_CHK_HEAD" s:branch "$_REC_BRANCH" s:repo "$_REC_REPO" \
     s:checkout_origin_hash "$_CHK_ORIGIN" \
     > "$MANIFEST_OUT.new" 2>/dev/null \
     || { _emit s:outcome "cannot-verify" s:detail "could not serialise the manifest"; exit 78; }
  if [ -L "$MANIFEST_OUT" ]; then
    _emit s:outcome "cannot-verify" s:detail "the manifest path is a symlink"; exit 78
  fi
  chmod 600 "$MANIFEST_OUT.new" 2>/dev/null || true
  mv -f "$MANIFEST_OUT.new" "$MANIFEST_OUT" 2>/dev/null || {
    _emit s:outcome "cannot-verify" s:detail "could not install the manifest"; exit 78; }

  BACKEND=""
  if _has_systemd_user && _has_systemd_linger; then
    _systemd_env
    # `3>&-` IS THE FIX for the fd-3 leak: without it the transient unit inherits our stdout and the
    # host never sees EOF (measured live, #4386 C2).
    if systemd-run --user --unit="$_USVC" --collect --no-block --working-directory="$WORKTREE" \
         -- /usr/bin/env bash "$SELF_ABS" _run --dispatch-id "$DISPATCH_ID" --name "$NAME" \
            --manifest "$MANIFEST_OUT" 3>&- >/dev/null 2>&1; then
      BACKEND="systemd"
    fi
  fi
  if [ -z "$BACKEND" ] && _has_tmux; then
    unset TMUX
    if tmux new-session -d -s "$_TSESS" -c "$WORKTREE" -- bash "$SELF_ABS" _run \
         --dispatch-id "$DISPATCH_ID" --name "$NAME" --manifest "$MANIFEST_OUT" 3>&- >/dev/null 2>&1; then
      BACKEND="tmux"
    fi
  fi
  if [ -z "$BACKEND" ]; then
    _emit s:outcome "detach-unavailable" s:detail "neither an active systemd user bus with linger, nor tmux, could detach the supervisor"; exit 5
  fi
  if [ "$BACKEND" = "systemd" ]; then UNIT_OR_SESSION="$_USVC"; else UNIT_OR_SESSION="$_TSESS"; fi

  # Record the backend for `verify` (a separate RPC cannot infer it: the lock is gone by then).
  _j s:dispatch_id "$DISPATCH_ID" s:detach_backend "$BACKEND" s:unit_or_session "$UNIT_OR_SESSION" \
     s:state "spawned" > "$DSTATE/spawn.json.new" 2>/dev/null || true
  mv -f "$DSTATE/spawn.json.new" "$DSTATE/spawn.json" 2>/dev/null || true
  chmod 600 "$DSTATE/spawn.json" 2>/dev/null || true

  # The handoff succeeded: `_run` now owns the lock's lifetime (it releases it when it records state).
  LOCK_HELD=0
  trap - EXIT

  # Bounded wait for the supervisor's state. The bound covers the launcher's own start work
  # (its remote probe + reviewer preflight + `NB_START_SETTLE`), and it is strictly inside the host's
  # `settle_s + 80` transport budget so the host never sees a transport timeout for a healthy start.
  _deadline=$(( $(date +%s) + SETTLE_S + 45 ))
  while [ "$(date +%s)" -lt "$_deadline" ]; do
    if [ -f "$DSTATE/state.json" ]; then
      _emit s:outcome "launched" s:dispatch_id "$DISPATCH_ID" s:worktree "$WORKTREE" \
            s:brief "$BRIEF_PATH" s:detach_backend "$BACKEND" s:unit_or_session "$UNIT_OR_SESSION" \
            s:log "$O/bg/$NAME.log" s:pid_file "$O/bg/$NAME.pid" bool:state_recorded 1
      exit 0
    fi
    sleep 0.5 2>/dev/null || sleep 1
  done
  _alive=0; _detach_alive "$UNIT_OR_SESSION" "$BACKEND" && _alive=1
  _emit s:outcome "dispatch_poll_timeout" bool:dispatch_poll_timeout 1 bool:detach_alive "$_alive" \
        s:dispatch_id "$DISPATCH_ID" s:detach_backend "$BACKEND" s:unit_or_session "$UNIT_OR_SESSION" \
        s:detail "the supervisor had not recorded its state within the launch window; a separate verify is required"
  exit 0
fi

# ══ _run (the detached supervisor) ═══════════════════════════════════════════════════════════
if [ "$SUB" = "_run" ]; then
  exec 3>&1 1>&2
  [ -n "$MANIFEST" ] || { _emit s:outcome "usage" s:detail "manifest is required"; exit 2; }
  [ -f "$MANIFEST" ] || { _emit s:outcome "cannot-verify" s:detail "manifest does not exist"; exit 78; }

  # ⛔ THE CRASH SENTINEL. If anything before the state write dies, the record must still say so —
  # otherwise `launch`'s poll spins to its bound and the host reads a live-but-silent dispatch as
  # AMBIGUOUS for a failure that was perfectly observable. It is installed AFTER the manifest is read,
  # because it writes through `$DSTATE`.
  _run_write_sentinel() {
    local st="$DSTATE/state.json"
    [ -f "$st" ] && return 0
    _j s:dispatch_id "$DISPATCH_ID" int:nb_rc 78 s:error "supervisor-crashed" \
       s:started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')" > "$st.new" 2>/dev/null || true
    mv -f "$st.new" "$st" 2>/dev/null || true
    chmod 600 "$st" 2>/dev/null || true
    _lock_release
  }

  # ── parse the manifest through python3, NUL-delimited. ──────────────────────────────────────
  exec 4< <(python3 - "$MANIFEST" <<'PY'
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    d = {}
for k in ("dispatch_id", "name", "worktree", "brief", "backstop_s", "kind", "provider", "model",
          "settle_s", "o", "o_work", "harness", "unit", "session", "cell_home", "env_file",
          "checkout_root", "checkout_gitdir", "checkout_state", "checkout_head", "branch", "repo",
          "checkout_origin_hash"):
    if k == "checkout_origin_hash" and k not in d:
        v = "legacy"
    else:
        v = d.get(k)
        v = "" if v is None else str(v)
        if k == "checkout_origin_hash" and v == "":
            v = "none"
    sys.stdout.buffer.write(v.encode() + b"\0")
PY
)
  IFS= read -r -d '' M_ID <&4 || true
  IFS= read -r -d '' M_NAME <&4 || true
  IFS= read -r -d '' M_WT <&4 || true
  IFS= read -r -d '' M_BRIEF <&4 || true
  IFS= read -r -d '' M_BACKSTOP <&4 || true
  IFS= read -r -d '' M_KIND <&4 || true
  IFS= read -r -d '' M_PROV <&4 || true
  IFS= read -r -d '' M_MODEL <&4 || true
  IFS= read -r -d '' M_SETTLE <&4 || true
  IFS= read -r -d '' M_O <&4 || true
  IFS= read -r -d '' M_OW <&4 || true
  IFS= read -r -d '' M_HARNESS <&4 || true
  IFS= read -r -d '' M_UNIT <&4 || true
  IFS= read -r -d '' M_SESSION <&4 || true
  IFS= read -r -d '' M_CELL <&4 || true
  IFS= read -r -d '' M_ENVFILE <&4 || true
  IFS= read -r -d '' M_CHK_ROOT <&4 || true
  IFS= read -r -d '' M_CHK_GD <&4 || true
  IFS= read -r -d '' M_CHK_STATE <&4 || true
  IFS= read -r -d '' M_CHK_HEAD <&4 || true
  IFS= read -r -d '' M_BRANCH <&4 || true
  IFS= read -r -d '' M_REPO <&4 || true
  IFS= read -r -d '' M_CHK_ORIGIN <&4 || true
  exec 4<&-

  # The manifest is the ONLY authority for this run: a `_run` whose id disagrees with the caller is a
  # mis-spawned supervisor and must not touch another dispatch's state.
  if [ "$M_ID" != "$DISPATCH_ID" ]; then
    _emit s:outcome "usage" s:detail "manifest dispatch-id does not match the argument"; exit 2
  fi
  NAME="$M_NAME"; WORKTREE="$M_WT"; BRIEF_PATH="$M_BRIEF"
  BACKSTOP_S="$M_BACKSTOP"; KIND="${M_KIND:-bg}"; SETTLE_S="${M_SETTLE:-5}"
  PI_LANE_PROVIDER="$M_PROV"; PI_LANE_MODEL="$M_MODEL"
  # ⛔ THE MANIFEST IS THE AUTHORITY FOR WHERE THIS RUN RECORDS. The detached session's environment is
  # the tmux/server one — a DIFFERENT lane's if this server is shared — so nothing about the state
  # location may be inherited.
  if [ -n "$M_O" ]; then O="$M_O"; fi
  if [ -n "$M_OW" ]; then O_WORK="$M_OW"; fi
  if [ -n "$M_HARNESS" ]; then _RECV_HARNESS="$M_HARNESS"; fi
  # ⛔ THE CELL HOME AND THE CREDENTIALS PATH ARE THE MANIFEST'S TOO, for the same reason as `O`: this
  # process was spawned DETACHED, so its `HOME`/`CELL_HOME` are the tmux server's or the systemd user
  # manager's — a stale or foreign value that the box's own `$HOME/keys.env` may or may not match. When
  # `_run` re-derived them, the credential snippet was sourced only on a box that HAPPENED to carry a
  # `keys.env` under that inherited `HOME`: on a GitHub-hosted runner (`HOME=/home/runner`) it silently
  # did not run, so the lane started WITHOUT the file's environment, and `cell-dispatch-recv.test.sh`'s
  # T4b reded every PR while passing on every self-hosted cell (#4295). An empty field is an older
  # `launch` — fall back to the previous derivation rather than refusing the dispatch.
  if [ -n "$M_CELL" ] && [ -d "$M_CELL" ]; then CELL_HOME="$M_CELL"; HOME="$M_CELL"; export CELL_HOME HOME; fi
  export O O_WORK
  _RECV_WORK="$O_WORK"
  DSTATE="$(_dstate)"
  if ! _ensure_dispatch_dir; then
    _emit s:outcome "cannot-verify" s:detail "the per-dispatch state dir is not creatable under $O"
    exit 78
  fi
  # ⛔ THE SUPERVISOR OWNS THE LOCK FROM HERE, AND SAYS SO. `launch` is about to exit; if the lock kept
  # naming the launcher's pid it would read "provably stale" the moment that pid died, and a second
  # dispatch of the same name would reclaim it while THIS supervisor was still starting its launcher —
  # two supervisors, one worktree, one branch, one flat `$O/bg/<name>.*` (the duplicate-launch class).
  # The id check is the other half: a lock that names a DIFFERENT dispatch means ours was reclaimed, and
  # this run must not write another run's state.
  _lock_owner_id="$(_lock_owner)"
  if [ -n "$_lock_owner_id" ] && [ "$_lock_owner_id" != "$DISPATCH_ID" ]; then
    _emit s:outcome "lane-already-running" s:detail "the launch lock now belongs to another dispatch"
    exit 5
  fi
  if [ -d "$(_lock_dir)" ]; then
    ( umask 077; printf '%s\n%s\n' "$DISPATCH_ID" "$$" > "$(_lock_dir)/owner" ) 2>/dev/null || true
    LOCK_OWNER_PID="$$"
  fi
  trap '_run_write_sentinel' EXIT

  # ⛔ SCRUB THE INHERITED GLOBAL ENVIRONMENT. A tmux server's global environment is shared between
  # every session it hosts, so `ENV_FILE`, `LANE_PREFLIGHT`, `LANE_REGISTRY`, `WIP_RESCUE_DISABLE` and
  # `GIT_*` can arrive from a COMPLETELY DIFFERENT lane's launcher.
  unset GH_REPO TMUX ENV_FILE LANE_PREFLIGHT LANE_REGISTRY WIP_RESCUE_DISABLE
  unset PI_LANE_PROVIDER PI_LANE_MODEL
  _recv_scrub_git
  # Re-apply the manifest's own (provider, model) AFTER the scrub: the scrub exists to drop INHERITED
  # values, not the ones this dispatch was asked for.
  [ -n "$M_PROV" ] && PI_LANE_PROVIDER="$M_PROV"
  [ -n "$M_MODEL" ] && PI_LANE_MODEL="$M_MODEL"

  if [ -L "$BRIEF_PATH" ] || [ ! -f "$BRIEF_PATH" ]; then
    _j s:dispatch_id "$DISPATCH_ID" int:nb_rc 78 s:error "brief-not-a-regular-file" \
       s:started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')" > "$DSTATE/state.json.new" 2>/dev/null || true
    mv -f "$DSTATE/state.json.new" "$DSTATE/state.json" 2>/dev/null || true
    chmod 600 "$DSTATE/state.json" 2>/dev/null || true
    _lock_release
    trap - EXIT
    _emit s:outcome "cannot-verify" s:detail "the brief is not a regular file"; exit 78
  fi

  # ── CLEAN-ENV BOOTSTRAP (TOP LEVEL — see the note where the function would have been) ──────
  # 1. SAVE what the caller owns. `:-` EVERYWHERE: under `set -u` a bare `$OR` is an exit.
  _S_HOME="${HOME:-}"; _S_CELL="${CELL_HOME:-}"; _S_O="${O:-}"; _S_OW="${O_WORK:-}"
  _S_OR="${OR:-}"; _S_PROV="${PI_LANE_PROVIDER:-}"; _S_MODEL="${PI_LANE_MODEL:-}"
  _S_AIP="${AGENT_INFRA_PATH:-}"; _S_REG="${LANE_REGISTRY_REPO:-}"
  _S_WT="${WORKTREE:-}"; _S_REPO="${REPO:-}"; _S_NAME="${NAME:-}"; _S_BRANCH="${BRANCH:-}"
  # ⛔ THE MIDDLE TERM IS GONE ON PURPOSE: `ENV_FILE` was UNSET by the scrub above, so re-reading it here
  # would only ever re-read the foreign value the scrub just dropped. The caller's choice does not need
  # the environment — `launch` recorded the file it actually resolved in the manifest (`M_ENVFILE`).
  # An older manifest has no such field, and then `$HOME/keys.env` (HOME now restored from the manifest's
  # cell home, or inherited when there was none) is the previous derivation.
  ENV_FILE="${M_ENVFILE:-$HOME/keys.env}"
  _S_ENVF="$ENV_FILE"
  # 2. SOURCE AT TOP LEVEL — `declare -x` from the file must survive, which it cannot inside a function.
  if [ -f "$ENV_FILE" ] && [ -f "${_RECV_HARNESS:-}/lane-env.sh" ]; then
    # shellcheck source=/dev/null
    . "$_RECV_HARNESS/lane-env.sh" || true
  fi
  _recv_scrub_git_local
  # 3. RESTORE. HOME/CELL_HOME/O always; the dispatch-owned and split-root values only when the caller
  #    actually had one (a `keys.env` that names a different O_WORK/AGENT_INFRA_PATH must not be
  #    silently overruled BY the restore when the caller never set it).
  HOME="$_S_HOME"; CELL_HOME="$_S_CELL"; export HOME CELL_HOME
  if [ -n "$_S_O" ]; then O="$_S_O"; fi
  if [ -n "$_S_OW" ]; then O_WORK="$_S_OW"; fi
  if [ -n "$_S_OR" ]; then OR="$_S_OR"; export OR; fi
  if [ -n "$_S_AIP" ]; then AGENT_INFRA_PATH="$_S_AIP"; export AGENT_INFRA_PATH; fi
  if [ -n "$_S_REG" ]; then LANE_REGISTRY_REPO="$_S_REG"; export LANE_REGISTRY_REPO; fi
  #    The CALLER's (provider, model) outrank the file's: a credentials file may not re-target the lane.
  if [ -n "$_S_PROV" ]; then PI_LANE_PROVIDER="$_S_PROV"; export PI_LANE_PROVIDER; fi
  if [ -n "$_S_MODEL" ]; then PI_LANE_MODEL="$_S_MODEL"; export PI_LANE_MODEL; fi
  if [ -n "${AGENT_INFRA_PATH:-}" ] && [ -z "${LANE_REGISTRY_REPO:-}" ]; then
    LANE_REGISTRY_REPO="$AGENT_INFRA_PATH"; export LANE_REGISTRY_REPO
  fi
  # ⛔ THE MANIFEST'S ACCEPTED WORKTREE OUTRANKS THE SECOND LOADER TOO (#4152). `keys.env` is sourced
  # again in the detached session; a controller default there must not redirect this dispatch before
  # its launcher or its terminal record.
  WORKTREE="$_S_WT"; REPO="$_S_REPO"; NAME="$_S_NAME"; BRANCH="$_S_BRANCH"; ENV_FILE="$_S_ENVF"
  export O O_WORK
  # 4. PATH: `gh-limit` first then `gh-rest` (so `gh-rest` ends ahead of the restricted shim), then the
  #    agent bin. Each prepend is idempotent, because this block runs again in `_run`.
  if [ -d "${_RECV_WORK:-$O}/gh-limit" ]; then _recv_path_prepend "${_RECV_WORK:-$O}/gh-limit" >/dev/null; fi
  if [ -d "${_RECV_WORK:-$O}/gh-rest" ]; then _recv_path_prepend "${_RECV_WORK:-$O}/gh-rest" >/dev/null; fi
  _recv_path_prepend "$HOME/.pi/agent/bin" >/dev/null
  export PATH
  # ⛔ `GH_REPO` MUST GO: an inherited value retargets every `gh` call in the lane.
  unset GH_REPO
  _run_checkout_fail() { # <error> <detail>
    _j s:dispatch_id "$DISPATCH_ID" int:nb_rc 78 s:error "$1" s:worktree "$M_WT" s:detail "$2" \
       s:started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')" > "$DSTATE/state.json.new" 2>/dev/null || true
    mv -f "$DSTATE/state.json.new" "$DSTATE/state.json" 2>/dev/null || true
    chmod 600 "$DSTATE/state.json" 2>/dev/null || true
    _lock_release
    trap - EXIT
    if [ "$1" = "worktree-path-missing" ]; then
      _emit s:outcome "worktree-path-missing" s:worktree "$M_WT" s:detail "$2"
    else
      _emit s:outcome "repo-target-refused" s:worktree "$M_WT" s:detail "$2"
    fi
    exit 5
  }
  # ⛔ THE ACCEPTED CHECKOUT IDENTITY IS CHECKED AGAIN IN THE DETACHED STEP (#4152). A directory that
  # still exists is not the accepted checkout: the branch or commit can change between launch and
  # _run. Refuse with a recorded terminal diagnosis before any launcher call.
  _wt_identity_use "$M_WT"
  if [ "$_WT_ID_TAG" = "MISSING" ]; then
    _run_checkout_fail "worktree-path-missing" "cannot resolve the worktree"
  fi
  if [ "$_WT_ID_TAG" != "OK" ]; then
    _run_checkout_fail "worktree-checkout-refused" "checkout identity unreadable: ${_WT_ID_REASON:-unknown}"
  fi
  if [ -n "$M_CHK_ROOT" ] && [ "$_WT_ID_ROOT" != "$M_CHK_ROOT" ]; then
    _run_checkout_fail "worktree-checkout-refused" "accepted checkout root '$M_CHK_ROOT' but current root is '$_WT_ID_ROOT'"
  fi
  if [ -n "$M_CHK_GD" ] && [ "$_WT_ID_GD" != "$M_CHK_GD" ]; then
    _run_checkout_fail "worktree-checkout-refused" "accepted Git directory '$M_CHK_GD' but current is '$_WT_ID_GD'"
  fi
  if [ -n "$M_CHK_STATE" ] && [ "$_WT_ID_STATE" != "$M_CHK_STATE" ]; then
    _run_checkout_fail "worktree-checkout-refused" "accepted checkout state '$M_CHK_STATE' but current state is '$_WT_ID_STATE'"
  fi
  if [ -n "$M_CHK_HEAD" ] && [ "$_WT_ID_HEAD" != "$M_CHK_HEAD" ]; then
    _run_checkout_fail "worktree-checkout-refused" "accepted checkout commit '$M_CHK_HEAD' but current HEAD is '$_WT_ID_HEAD'"
  fi
  case "$_WT_ID_ORIGIN" in
    unreadable:*)
      _run_checkout_fail "worktree-checkout-refused" "checkout repository destination unreadable: ${_WT_ID_ORIGIN#unreadable:}" ;;
  esac
  if [ -n "$M_CHK_ORIGIN" ] && [ "$M_CHK_ORIGIN" != "legacy" ] && [ "$_WT_ID_ORIGIN" != "$M_CHK_ORIGIN" ]; then
    _run_checkout_fail "worktree-checkout-refused" "accepted checkout repository destination '$M_CHK_ORIGIN' differs from current '$_WT_ID_ORIGIN'"
  fi
  if [ -n "$M_BRANCH" ]; then
    case "$_WT_ID_STATE" in
      named:"$M_BRANCH") ;;
      *)
        _run_checkout_fail "worktree-checkout-refused" "accepted branch '$M_BRANCH' but checkout state is '$_WT_ID_STATE'" ;;
    esac
  fi
  if ! cd "$_WT_ID_ROOT" 2>/dev/null; then
    _run_checkout_fail "worktree-path-missing" "cannot enter the worktree"
  fi
  WORKTREE="$_WT_ID_ROOT"

  # Hand the process to the launcher with its argv EXACTLY as it documents, capturing the real status.
  NB_DISPATCH="$_RECV_HARNESS/nonblocking-dispatch.sh"
  if [ ! -f "$NB_DISPATCH" ]; then
    _j s:dispatch_id "$DISPATCH_ID" int:nb_rc 78 s:error "launcher-absent" \
       s:started_at "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')" > "$DSTATE/state.json.new" 2>/dev/null || true
    mv -f "$DSTATE/state.json.new" "$DSTATE/state.json" 2>/dev/null || true
    chmod 600 "$DSTATE/state.json" 2>/dev/null || true
    _lock_release; trap - EXIT
    _emit s:outcome "cannot-verify" s:detail "the launcher is not present in the resolved harness"; exit 78
  fi
  if [ -n "$BACKSTOP_S" ]; then
    NB_START_SETTLE="$SETTLE_S" bash "$NB_DISPATCH" "$NAME" "$WORKTREE" "$BRIEF_PATH" "$BACKSTOP_S" "$KIND" \
      >"$DSTATE/dispatch.out" 2>"$DSTATE/dispatch.err"
  else
    # ⛔ WHEN `kind` IS GIVEN WITHOUT A BACKSTOP, THE 4TH POSITIONAL MUST STILL BE OCCUPIED — the
    # launcher's argv is positional, so omitting it would put `prfix` in the backstop slot.
    NB_START_SETTLE="$SETTLE_S" bash "$NB_DISPATCH" "$NAME" "$WORKTREE" "$BRIEF_PATH" "" "$KIND" \
      >"$DSTATE/dispatch.out" 2>"$DSTATE/dispatch.err"
  fi
  nb_rc=$?

  PID=""
  if [ "$nb_rc" = 0 ]; then
    PID="$(cat "$O/bg/$NAME.pid" 2>/dev/null | tr -d '[:space:]' || true)"
    case "$PID" in ''|*[!0-9]*) PID="" ;; esac
  fi
  # `detach_backend`/`unit_or_session` come from the spawn record `launch` wrote (this process cannot
  # know which branch spawned it, and guessing would let `verify` look for the wrong object).
  dev_backend=""
  dev_unit=""
  if [ -f "$DSTATE/spawn.json" ]; then
    dev_backend="$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("detach_backend") or "")
except Exception: print("")' "$DSTATE/spawn.json" 2>/dev/null || printf '')"
    dev_unit="$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("unit_or_session") or "")
except Exception: print("")' "$DSTATE/spawn.json" 2>/dev/null || printf '')"
  fi
  _now="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')"
  _j s:dispatch_id "$DISPATCH_ID" int:nb_rc "$nb_rc" s:pid "${PID:-}" \
     s:worktree "$WORKTREE" s:brief "$BRIEF_PATH" s:kind "$KIND" s:provider "${PI_LANE_PROVIDER:-}" \
     s:model "${PI_LANE_MODEL:-}" s:detach_backend "$dev_backend" s:unit_or_session "$dev_unit" \
     s:started_at "$_now" > "$DSTATE/state.json.new" 2>/dev/null || true
  mv -f "$DSTATE/state.json.new" "$DSTATE/state.json" 2>/dev/null || true
  chmod 600 "$DSTATE/state.json" 2>/dev/null || true
  _lock_release
  trap - EXIT

  # ⛔ SUPERVISOR LIFETIME HOLD. `systemd-run --collect` and `tmux` both tear down when their main
  # process exits; holding here is what keeps the detached session alive for as long as the WORKER is
  # (the exec-close reaper's target is a session that has already returned).
  if [ "$nb_rc" = 0 ] && [ -n "$PID" ]; then
    while [ ! -f "$O/bg/$NAME.rc" ] && kill -0 "$PID" 2>/dev/null; do sleep 5; done
  fi
  _emit s:outcome "supervised" s:dispatch_id "$DISPATCH_ID" int:nb_rc "$nb_rc"
  exit 0
fi

# ══ verify ══════════════════════════════════════════════════════════════════════════════════
# The ONLY read allowed to describe a dispatch, and it is STRICTLY bound to this dispatch's own records.
# ⛔ IT NEVER READS `$O/bg/<name>.{pid,rc}` FOR A RUN WITH NO MANIFEST. That read is the stale-cross-run
# spoofing class: a previous dispatch of the same name left `.rc=0`, and a `verify` that trusted it
# would report a run that never happened as FINISHED-EARLY.
if [ "$SUB" = "verify" ]; then
  exec 3>&1 1>&2
  _man="$DSTATE/manifest.json"
  _st="$DSTATE/state.json"
  if [ ! -f "$_man" ] || [ -L "$_man" ]; then
    # No manifest at all: this dispatch never got past `launch`. The dispatch-bound answer is
    # `manifest_found: false` — NOT "not running", and never a read of the flat `.rc`.
    _emit s:outcome "inconclusive" bool:manifest_found 0 s:dispatch_id "$DISPATCH_ID" s:name "$NAME" \
          s:detail "no manifest for this dispatch id, so this dispatch never reached launch"
    exec 3>&-; exit 0
  fi
  if [ ! -f "$_st" ] || [ -L "$_st" ]; then
    _emit s:outcome "inconclusive" bool:manifest_found 1 bool:in_settle 1 s:dispatch_id "$DISPATCH_ID" \
          s:name "$NAME" s:detail "the manifest exists but the supervisor has not recorded its state yet"
    exec 3>&-; exit 0
  fi
  # Parse manifest.json + state.json + spawn.json through python3 (never `. file`).
  # ⛔ THE MANIFEST IS READ HERE TOO, BECAUSE THE DISPATCH ID ALONE DOES NOT BIND THE FLAT FILES. The
  # manifest and `state.json` are keyed by `--dispatch-id`, but `$O/bg/<name>.{rc,log,cap,end}` is keyed
  # by NAME — so a `verify` invoked with the id of one dispatch and the name of ANOTHER answered that
  # other lane's exit record and log-derived `agent_ran`, under a payload the host stamped
  # `dispatch_bound: true`. A renamed lane, or a re-run `next_action` after the name was reused, is
  # enough. The name now has to AGREE with the manifest, and the flat reads use the manifest's spelling.
  exec 4< <(python3 - "$_st" "$DSTATE/spawn.json" "$_man" <<'PY'
import json, sys
def load(path):
    try:
        return json.load(open(path))
    except Exception:
        return {}
st = load(sys.argv[1])
sp = load(sys.argv[2])
mf = load(sys.argv[3])
unit = st.get("unit_or_session") or sp.get("unit_or_session") or ""
backend = st.get("detach_backend") or sp.get("detach_backend") or ""
for v in (st.get("nb_rc"), st.get("pid"), st.get("worktree"), st.get("started_at"), unit, backend,
          mf.get("dispatch_id"), mf.get("name"), st.get("surface") or mf.get("surface") or "headless",
          st.get("thread_id") or "", st.get("thread_link") or ""):
    sys.stdout.buffer.write(("" if v is None else str(v)).encode() + b"\0")
PY
)
  IFS= read -r -d '' V_NBRC <&4 || true
  IFS= read -r -d '' V_PID <&4 || true
  IFS= read -r -d '' V_WT <&4 || true
  IFS= read -r -d '' V_STARTED <&4 || true
  IFS= read -r -d '' V_UNIT <&4 || true
  IFS= read -r -d '' V_BACKEND <&4 || true
  IFS= read -r -d '' V_MAN_ID <&4 || true
  IFS= read -r -d '' V_MAN_NAME <&4 || true
  IFS= read -r -d '' V_SURFACE <&4 || true
  IFS= read -r -d '' V_TID <&4 || true
  IFS= read -r -d '' V_TLINK <&4 || true
  exec 4<&-

  # ⛔ BOTH BINDINGS OR NONE. A dispatch id that does not match its own manifest, or a `--name` that
  # disagrees with the manifest's, is a request about a DIFFERENT run: answer `inconclusive` and read
  # NOTHING from the flat namespace rather than describing another lane's records under this digest.
  if [ -n "$V_MAN_ID" ] && [ "$V_MAN_ID" != "$DISPATCH_ID" ]; then
    _emit s:outcome "inconclusive" bool:manifest_found 1 bool:dispatch_id_mismatch 1 \
          s:dispatch_id "$DISPATCH_ID" s:name "$NAME" s:manifest_dispatch_id "$V_MAN_ID" \
          s:detail "the manifest in this dispatch directory belongs to a different dispatch id"
    exec 3>&-; exit 0
  fi
  if [ -n "$V_MAN_NAME" ] && [ "$V_MAN_NAME" != "$NAME" ]; then
    _emit s:outcome "inconclusive" bool:manifest_found 1 bool:name_mismatch 1 \
          s:dispatch_id "$DISPATCH_ID" s:name "$NAME" s:manifest_name "$V_MAN_NAME" \
          s:detail "that dispatch id was launched as '$V_MAN_NAME', not '$NAME' — the flat .rc/.log \
are keyed by name, so describing them here would report another lane's run"
    exec 3>&-; exit 0
  fi
  # From here on the flat reads use the MANIFEST's spelling, which is now proven equal to the argument.
  if [ -n "$V_MAN_NAME" ]; then NAME="$V_MAN_NAME"; fi

  if [ "${V_SURFACE:-headless}" = "t3" ]; then
    case "$V_NBRC" in
      ''|*[!0-9-]*) _v_nbrc_out="null" ;;
      *) _v_nbrc_out="$V_NBRC" ;;
    esac
    if [ -z "$V_TID" ] && [ -z "$V_NBRC" ]; then
      _emit s:outcome "inconclusive" s:surface "t3" bool:manifest_found 1 \
            s:dispatch_id "$DISPATCH_ID" s:name "$NAME" \
            s:detail "t3 launch state record has neither thread_id nor nb_rc yet"
      exec 3>&-; exit 0
    fi
    if [ -z "$V_TID" ] || { [ -n "$V_NBRC" ] && [ "$V_NBRC" != "0" ]; }; then
      _emit s:outcome "run-terminal" s:surface "t3" s:dispatch_id "$DISPATCH_ID" s:name "$NAME" \
            s:worktree "$V_WT" raw:nb_rc "$_v_nbrc_out" s:detach_backend "t3" \
            bool:pid_alive 0 bool:detach_alive 0 bool:agent_started 0 bool:agent_ran 0 \
            bool:manifest_found 1 s:started_at "$V_STARTED"
      exec 3>&-; exit 0
    fi
    T3LD_SH="${_RECV_HARNESS:-}/t3-lane-dispatch.sh"
    if [ ! -f "$T3LD_SH" ]; then
      _emit s:outcome "inconclusive" s:surface "t3" bool:manifest_found 1 \
            s:dispatch_id "$DISPATCH_ID" s:name "$NAME" s:thread_id "$V_TID" s:thread_link "$V_TLINK" \
            s:detail "t3-lane-dispatch.sh absent from the harness"
      exec 3>&-; exit 0
    fi
    _t3_st="$(O="$O" bash "$T3LD_SH" --status "$NAME" --o "$O" --json 2>/dev/null || printf '')"
    exec 4< <(python3 - "$_t3_st" <<'PY'
import json, sys
try:
    raw = (sys.argv[1] or "").strip()
    d = json.loads(raw[raw.find("{"):]) if "{" in raw else {}
    if not isinstance(d, dict):
        d = {}
except Exception:
    d = {}
for k in ("status", "threadId", "link", "worktreePath", "waitingForInput", "reconciliationGap"):
    v = d.get(k)
    if isinstance(v, bool):
        sys.stdout.buffer.write((b"1" if v else b"0") + b"\0")
    else:
        sys.stdout.buffer.write(("" if v is None else str(v)).encode("utf-8") + b"\0")
PY
)
    IFS= read -r -d '' T3V_ST <&4 || true
    IFS= read -r -d '' T3V_TID <&4 || true
    IFS= read -r -d '' T3V_LINK <&4 || true
    IFS= read -r -d '' T3V_WT <&4 || true
    IFS= read -r -d '' T3V_WAIT <&4 || true
    IFS= read -r -d '' T3V_GAP <&4 || true
    exec 4<&-
    if [ -n "$T3V_TID" ] && [ "$T3V_TID" != "$V_TID" ]; then
      _emit s:outcome "inconclusive" s:surface "t3" bool:thread_id_mismatch 1 \
            s:dispatch_id "$DISPATCH_ID" s:name "$NAME" s:thread_id "$V_TID" \
            s:observed_thread_id "$T3V_TID" raw:nb_rc "$_v_nbrc_out" \
            bool:manifest_found 1 s:started_at "$V_STARTED" \
            s:detail "flat t3 record belongs to a different thread id"
      exec 3>&-; exit 0
    fi
    if [ -z "$T3V_TID" ]; then
      T3V_TID="$V_TID"
      T3V_GAP=""
    fi
    [ -n "$T3V_LINK" ] || T3V_LINK="$V_TLINK"
    [ -n "$T3V_WT" ] || T3V_WT="$V_WT"
    [ -n "$T3V_WAIT" ] || T3V_WAIT="0"
    case "${T3V_ST:-unknown}" in
      running|needs_input)
        _emit s:outcome "run-live" s:surface "t3" s:dispatch_id "$DISPATCH_ID" s:name "$NAME" \
              s:worktree "$T3V_WT" raw:nb_rc "$_v_nbrc_out" s:detach_backend "t3" \
              s:thread_id "$T3V_TID" s:thread_link "$T3V_LINK" \
              bool:waiting_for_input "$T3V_WAIT" s:t3_status "$T3V_ST" \
              bool:agent_started 1 bool:agent_ran 1 bool:manifest_found 1 s:started_at "$V_STARTED"
        ;;
      completed)
        _emit s:outcome "run-terminal" s:surface "t3" s:dispatch_id "$DISPATCH_ID" s:name "$NAME" \
              s:worktree "$T3V_WT" raw:nb_rc "$_v_nbrc_out" s:worker_rc "0" s:detach_backend "t3" \
              s:thread_id "$T3V_TID" s:thread_link "$T3V_LINK" \
              bool:waiting_for_input "$T3V_WAIT" s:t3_status "$T3V_ST" s:reconciliation_gap "$T3V_GAP" \
              bool:pid_alive 0 bool:detach_alive 0 bool:agent_started 1 bool:agent_ran 1 \
              bool:manifest_found 1 s:started_at "$V_STARTED"
        ;;
      failed)
        _emit s:outcome "run-terminal" s:surface "t3" s:dispatch_id "$DISPATCH_ID" s:name "$NAME" \
              s:worktree "$T3V_WT" raw:nb_rc "$_v_nbrc_out" s:worker_rc "1" s:detach_backend "t3" \
              s:thread_id "$T3V_TID" s:thread_link "$T3V_LINK" \
              bool:waiting_for_input "$T3V_WAIT" s:t3_status "$T3V_ST" s:reconciliation_gap "$T3V_GAP" \
              bool:pid_alive 0 bool:detach_alive 0 bool:agent_started 1 bool:agent_ran 1 \
              bool:manifest_found 1 s:started_at "$V_STARTED"
        ;;
      *)
        _emit s:outcome "inconclusive" s:surface "t3" s:dispatch_id "$DISPATCH_ID" s:name "$NAME" \
              s:worktree "$T3V_WT" raw:nb_rc "$_v_nbrc_out" s:detach_backend "t3" \
              s:thread_id "$T3V_TID" s:thread_link "$T3V_LINK" \
              bool:waiting_for_input "$T3V_WAIT" s:t3_status "${T3V_ST:-unknown}" \
              s:reconciliation_gap "${T3V_GAP:-T3 thread status unavailable}" \
              bool:manifest_found 1 s:started_at "$V_STARTED"
        ;;
    esac
    exec 3>&-; exit 0
  fi

  # ⛔ AN UNREADABLE STATUS IS *UNKNOWN*, NOT A NUMBER. Substituting a refusal code here would let this
  # file DECLARE an exit code it does not own — `spawn-gate.test.sh`'s namespace scan rightly refuses a
  # 70..89 literal in a foreign file, and the honest answer is cheaper: report null and let the host
  # classify it as AMBIGUOUS.
  V_NBRC_UNKNOWN=0
  case "$V_NBRC" in
    ''|*[!0-9-]*) V_NBRC_UNKNOWN=1; V_NBRC="" ;;
  esac
  case "$V_PID" in ''|*[!0-9]*) V_PID="" ;; esac

  detach_alive=0
  if [ -n "$V_UNIT" ]; then _detach_alive "$V_UNIT" "$V_BACKEND" && detach_alive=1; fi
  pid_alive=0
  if [ -n "$V_PID" ] && kill -0 "$V_PID" 2>/dev/null; then pid_alive=1; fi

  # ⛔ THE FLAT `.rc` IS READ ONLY WHEN THE LAUNCHER COULD HAVE WRITTEN IT (`nb_rc` 0 or 75). On any
  # other status the `.rc` belongs to whoever ran last, and quoting it would be a fabrication.
  worker_rc=""
  case "$V_NBRC" in
    0|75) worker_rc="$(cat "$O/bg/$NAME.rc" 2>/dev/null | tr -d '[:space:]' || true)" ;;
  esac
  case "$worker_rc" in ''|*[!0-9]*) worker_rc="" ;; esac

  log_path="$O/bg/$NAME.log"
  log_bytes=0
  if [ -f "$log_path" ]; then
    log_bytes="$(wc -c < "$log_path" 2>/dev/null | tr -d '[:space:]' || printf '0')"
  fi
  case "$log_bytes" in ''|*[!0-9]*) log_bytes=0 ;; esac
  # ⛔ TWO DIFFERENT FACTS, FROM TWO DIFFERENT LINES.
  #   `agent_started` = spawn-gate printed `[agent] provider=` — the launch got as far as the model.
  #   `agent_ran`     = `[timeout] agent pid=` — the WATCHDOG saw a live agent, i.e. work actually ran.
  # The exit-75 disambiguation depends on the SECOND one (a shim refusal prints provider= before it
  # refuses; only a real agent turn produces the watchdog line).
  agent_started=0
  agent_ran=0
  if [ -f "$log_path" ]; then
    if grep -qF '[agent] provider=' "$log_path" 2>/dev/null; then agent_started=1; fi
    if grep -qF '[timeout] agent pid=' "$log_path" 2>/dev/null; then agent_ran=1; fi
  fi
  cap_present=0; [ -f "$O/bg/$NAME.cap" ] && cap_present=1
  end_present=0; [ -f "$O/bg/$NAME.end" ] && end_present=1

  if [ "$detach_alive" = 1 ] || [ "$pid_alive" = 1 ]; then
    _emit s:outcome "run-live" s:dispatch_id "$DISPATCH_ID" s:name "$NAME" s:worktree "$V_WT" \
          raw:nb_rc "$([ "$V_NBRC_UNKNOWN" = 1 ] && printf 'null' || printf '%s' "$V_NBRC")" \
          s:pid "${V_PID:-}" s:log "$log_path" int:log_bytes "$log_bytes" \
          bool:pid_alive "$pid_alive" bool:detach_alive "$detach_alive" \
          bool:agent_started "$agent_started" bool:agent_ran "$agent_ran" \
          s:detach_backend "$V_BACKEND" s:unit_or_session "$V_UNIT" s:started_at "$V_STARTED"
  else
    _emit s:outcome "run-terminal" s:dispatch_id "$DISPATCH_ID" s:name "$NAME" s:worktree "$V_WT" \
          raw:nb_rc "$([ "$V_NBRC_UNKNOWN" = 1 ] && printf 'null' || printf '%s' "$V_NBRC")" \
          s:pid "${V_PID:-}" s:log "$log_path" int:log_bytes "$log_bytes" \
          s:worker_rc "$worker_rc" bool:pid_alive "$pid_alive" bool:detach_alive "$detach_alive" \
          bool:agent_started "$agent_started" bool:agent_ran "$agent_ran" \
          bool:cap_present "$cap_present" bool:end_present "$end_present" \
          s:detach_backend "$V_BACKEND" s:unit_or_session "$V_UNIT" s:started_at "$V_STARTED"
  fi
  exec 3>&-
  exit 0
fi

# ⛔ THE FOURTH PRE-`exec` SITE, and the one that matters most for skew: a receiver that predates a
# subcommand answers `usage: unknown subcommand: …` — but only if fd 3 is wired. Without it bash prints
# `3: Bad file descriptor` and the host reads "the cell did not answer", turning a version skew into a
# false AMBIGUOUS (which tells the caller NOT to retry a one-line fix).
exec 3>&1 1>&2
_emit s:outcome "usage" s:detail "unknown subcommand: $SUB"
exit 2
