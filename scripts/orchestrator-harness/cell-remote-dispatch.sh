#!/usr/bin/env bash
# cell-remote-dispatch.sh — Cloud-cell-first remote worker & issue dispatch over `cmux vm exec` (#4066).
#
# Owner Ruling (2026-12-10, agent-infra#4066): check and dispatch to cmux cloud cells FIRST across
# ALL worker roles (issue lanes, PR reviewers/mergers, PR fixers, sick-PR fixers). The local Mac is
# strictly a last-resort fallback when every cloud cell is full/unavailable, and when both all cloud
# cells and the local Mac are full/unavailable, dispatch refuses fail-closed.
#
# Sourcing contract: bash-3.2 compatible; no top-level side effects when sourced.
# Requires `python3` stdlib (`json`, `base64`, `hashlib`, `os`, `sys`) on both Mac and target cells.

CRD_CELL_REPO_ROOT="${CRD_CELL_REPO_ROOT:-${CAP_CELL_REPO_ROOT:-/home/cmux}}"
CRD_EXEC_TIMEOUT="${CRD_EXEC_TIMEOUT:-30}"
CRD_ALIVE_TIMEOUT="${CRD_ALIVE_TIMEOUT:-15}"
CRD_REAP_TIMEOUT="${CRD_REAP_TIMEOUT:-20}"
# Automated cloud dispatch surface policy (#4994): default `auto` chooses headed T3 when the
# cell's T3 probe is healthy, falling back to headless with an explicit logged reason. Explicit
# `headless` is a no-probe opt-out; explicit `t3` fails closed when the probe is unavailable.
CRD_SURFACE="${CRD_SURFACE:-auto}"
CRD_T3_PROBE_TIMEOUT="${CRD_T3_PROBE_TIMEOUT:-10}"

_crd_warn() {
  printf '[cell-remote-dispatch] %s\n' "$*" >&2
  [ -n "${LOG:-}" ] && printf '[cell-remote-dispatch] %s\n' "$*" >> "$LOG" 2>/dev/null || true
}

_crd_now() {
  if declare -f cap_now >/dev/null 2>&1; then
    cap_now
    return $?
  fi
  date +%s 2>/dev/null || true
}

_crd_py() {
  local pybin="${CAP_PYTHON_BIN:-}"
  if [ -n "$pybin" ]; then
    [ -x "$pybin" ] || return 1
    printf '%s' "$pybin"; return 0
  fi
  command -v python3 2>/dev/null
}

# _crd_is_box_local <basename> -> rc 0 iff filename is strictly box-local (NEVER pre-cleared on remote,
# NEVER pushed Mac->cell, NEVER pulled cell->Mac by Rule A or Rule B).
_crd_is_box_local() {
  case "${1:-}" in
    worker-*|.worker-*|.crd-tmp-*|.crd-pull-*|argv-*|run-*|env-*|wreap-*|mergeclaim-*|.mergeclaim-*|fixcount-*|conflictcount-*|spendcount-*|fixspend-*)
      return 0 ;;
    *)
      return 1 ;;
  esac
}

# _crd_pr_from_tag <worker-name> -> PR number (rc 0) or rc 1 if not a PR worker tag.
_crd_pr_from_tag() {
  local tag="${1:-}" pr=""
  case "$tag" in
    fix-*)    pr="${tag#fix-}" ;;
    merge-*)  pr="${tag#merge-}" ;;
    review-*) pr="${tag#review-}" ;;
    *)        return 1 ;;
  esac
  case "$pr" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$pr"
  return 0
}

_crd_role_from_tag() {
  case "${1:-}" in
    fix-*)    printf 'fix' ;;
    merge-*)  printf 'merge' ;;
    review-*) printf 'review' ;;
    *)        printf 'other' ;;
  esac
}

# crd_cell_repo <slug> [local_repo] -> /home/cmux/<repo_name> (rc 1 if unresolvable/unsafe).
crd_cell_repo() {
  local slug="${1:-}" local_repo="${2:-}" rname="" root
  root="${CRD_CELL_REPO_ROOT:-${CAP_CELL_REPO_ROOT:-/home/cmux}}"
  rname="${slug##*/}"
  case "$rname" in ''|.|..|*[!A-Za-z0-9._-]*) rname="" ;; esac
  if [ -z "$rname" ] && [ -n "$local_repo" ]; then
    rname="$(basename "$local_repo" 2>/dev/null || true)"
    case "$rname" in ''|.|..|*[!A-Za-z0-9._-]*) rname="" ;; esac
  fi
  [ -n "$rname" ] || return 1
  printf '%s/%s' "$root" "$rname"
  return 0
}

# crd_vm_for_boxid <boxid> [vm_map] -> <vm_id> (rc 0) or rc 1 if absent/unmapped.
crd_vm_for_boxid() {
  local want="${1:-}" vm_map="${2:-${CAP_VM_MAP:-}}" lbl ip vid
  [ -n "$want" ] && [ -n "$vm_map" ] || return 1
  while read -r lbl ip vid; do
    [ -n "${ip:-}" ] && [ -n "${vid:-}" ] && [ "$vid" != "-" ] || continue
    if [ "$ip" = "$want" ]; then
      printf '%s' "$vid"
      return 0
    fi
  done <<EOF_VM
$vm_map
EOF_VM
  return 1
}

# crd_label_for_boxid <boxid> [vm_map] -> <label> (rc 0) or fallback to boxid.
crd_label_for_boxid() {
  local want="${1:-}" vm_map="${2:-${CAP_VM_MAP:-}}" lbl ip vid
  [ -n "$want" ] || return 1
  while read -r lbl ip vid; do
    [ -n "${ip:-}" ] || continue
    if [ "$ip" = "$want" ]; then
      printf '%s' "${lbl:-$want}"
      return 0
    fi
  done <<EOF_LBL
$vm_map
EOF_LBL
  printf '%s' "$want"
  return 0
}

# crd_has_eligible_cell -> rc 0 iff cloud-cell-first is active AND at least one ranked eligible cell
# resolves to a runnable vm_id in CAP_VM_MAP.
crd_has_eligible_cell() {
  [ "${CAP_CELL_FIRST:-1}" = "1" ] || return 1
  [ "${CRD_ACTIVE:-0}" = "1" ] || return 1
  [ -n "${CAP_ELIGIBLE_CELLS:-}" ] || return 1
  local bid lpc disk host
  while read -r bid lpc disk host; do
    [ -n "${bid:-}" ] || continue
    if crd_vm_for_boxid "$bid" >/dev/null 2>&1; then
      return 0
    fi
  done <<EOF_EL
$CAP_ELIGIBLE_CELLS
EOF_EL
  return 1
}

# _crd_bounded <timeout_s> <cmd...> — bounded exec via cap_bounded when capacity.sh is loaded,
# else timeout/gtimeout; never runs a remote command unbounded.
_crd_bounded() {
  local to="${1:-30}"
  [ "$#" -gt 0 ] && shift
  if declare -f cap_bounded >/dev/null 2>&1; then
    cap_bounded "$to" "$@"
    return $?
  fi
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 1 "$to" "$@"
    return $?
  fi
  if command -v gtimeout >/dev/null 2>&1; then
    gtimeout -k 1 "$to" "$@"
    return $?
  fi
  echo "[cell-remote-dispatch] cannot bound remote exec: cap_bounded unavailable and neither timeout nor gtimeout is on PATH" >&2
  return 1
}

# _crd_exec_b64 <timeout_s> <vm_id> <script_text> -> stdout of remote bash, rc of bounded exec.
# Encodes the script in base64 so no metacharacter in branch names, paths, or state payloads can ever
# be interpreted by an intermediate shell, and runs with </dev/null so stdin-less RPC execs never hang.
_crd_exec_b64() {
  local to="${1:-30}" vid="${2:-}" script="${3:-}" pybin b64 exec_spec bin rc
  [ -n "$vid" ] || return 1
  pybin="$(_crd_py)" || return 1
  b64="$(printf '%s' "$script" | "$pybin" -c 'import base64,sys; sys.stdout.write(base64.b64encode(sys.stdin.buffer.read()).decode("ascii"))')" || return 1
  # Run the decoded script from a mode-0600 temp file with stdin inherited from the caller's
  # </dev/null. Piping script text into bash made each child inherit bash's script stdin, so a
  # stdin-draining child could consume the rest of the wrapper. Signal handlers let finally clean
  # the temp file on HUP/TERM.
  local rdec="python3 -c 'import base64,os,signal,subprocess,sys,tempfile
for _sig in (signal.SIGHUP, signal.SIGTERM):
    signal.signal(_sig, lambda signum, frame: sys.exit(128 + signum))
fd,path=tempfile.mkstemp(prefix=\"crd-exec-\")
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, \"wb\") as fh:
        fh.write(base64.b64decode(sys.argv[1]))
    sys.exit(subprocess.call([\"bash\", path], stdin=subprocess.DEVNULL))
finally:
    try:
        os.unlink(path)
    except OSError:
        pass' '$b64'"
  exec_spec="${CRD_CMUX_EXEC:-${CAP_CMUX_EXEC:-}}"
  if [ -n "$exec_spec" ]; then
    # shellcheck disable=SC2086
    _crd_bounded "$to" $exec_spec "$vid" -- bash -c "$rdec" </dev/null
    return $?
  fi
  if declare -f cap_cmux_bin >/dev/null 2>&1; then
    bin="$(cap_cmux_bin 2>/dev/null)" || return 1
  else
    bin="$(command -v cmux 2>/dev/null)" || bin="/Applications/cmux.app/Contents/Resources/bin/cmux"
    [ -x "$bin" ] || return 1
  fi
  _crd_bounded "$to" "$bin" vm exec "$vid" -- bash -c "$rdec" </dev/null
  return $?
}

# _crd_valid_surface <auto|headless|t3>
_crd_valid_surface() {
  case "${1:-}" in auto|headless|t3) return 0 ;; *) return 1 ;; esac
}

# crd_cell_t3_probe <vm_id> [cell_root] [cell_o]
# One bounded outbound `cmux vm exec` asking the cell's `t3-lane-dispatch.sh --probe --json`
# whether headed T3 lanes are eligible. Prints `<ready:0|1>\t<reason>`; unreachable/absent/
# unparseable is reported as ready=0 with an explicit reason.
crd_cell_t3_probe() {
  local vid="${1:-}" cell_root="${2:-}" cell_o="${3:-}" rscript out rc pybin ready reason
  local cell_root_def cell_o_def
  cell_root_def="${CRD_CELL_REPO_ROOT:-${CAP_CELL_REPO_ROOT:-/home/cmux}}"
  [ -n "$cell_root" ] || cell_root="$cell_root_def"
  [ -n "$cell_o" ] || cell_o="${CRD_CELL_O:-$cell_root/orchestrator}"
  pybin="$(_crd_py)" || { printf '0\tt3 probe unavailable: no python3\n'; return 0; }
  [ -n "$vid" ] || { printf '0\tt3 probe unavailable: no cell vm id\n'; return 0; }
  IFS='' read -r -d '' rscript <<EOF_T3PROBE || true
CELL_ROOT='$cell_root'
CELL_O='$cell_o'
export HOME="\$CELL_ROOT"
_p=""
for _c in "\$CELL_O/t3-lane-dispatch.sh" "\$CELL_ROOT/agent-infra/scripts/orchestrator-harness/t3-lane-dispatch.sh" "\$CELL_ROOT/.pi/agent/scripts/t3-lane-dispatch.sh"; do
  if [ -f "\$_c" ]; then _p="\$_c"; break; fi
done
if [ -z "\$_p" ]; then
  echo 'CRD_T3_PROBE_ERR=t3-lane-dispatch.sh absent'
  exit 0
fi
_out="\$(bash "\$_p" --probe --json 2>/dev/null)"; _rc=\$?
echo "CRD_T3_PROBE_RC=\$_rc"
echo 'CRD_T3_PROBE_BEGIN'
printf '%s\n' "\$_out"
echo 'CRD_T3_PROBE_END'
exit 0
EOF_T3PROBE
  out="$(_crd_exec_b64 "${CRD_T3_PROBE_TIMEOUT:-10}" "$vid" "$rscript" 2>/dev/null)"; rc=$?
  CRD_T3_PROBE_RAW="$out" "$pybin" - "$rc" <<'PYT3PROBE'
import json, os, sys
raw = os.environ.get("CRD_T3_PROBE_RAW", "")
exec_rc = sys.argv[1]
rc_line = ""
err = ""
in_blk = False
blk = []
for ln in raw.splitlines():
    if ln.startswith("CRD_T3_PROBE_RC="):
        rc_line = ln.split("=", 1)[1].strip()
    elif ln.startswith("CRD_T3_PROBE_ERR="):
        err = ln.split("=", 1)[1].strip()
    elif ln == "CRD_T3_PROBE_BEGIN":
        in_blk = True
    elif ln == "CRD_T3_PROBE_END":
        in_blk = False
    elif in_blk:
        blk.append(ln)
body = "\n".join(blk).strip()
if not body:
    why = err or ("no output (exec_rc=%s)" % exec_rc)
    print("0\tt3 probe unavailable: " + " ".join(why.split()))
    raise SystemExit(0)
idx = body.find("{")
obj = {}
if idx >= 0:
    try:
        parsed, _ = json.JSONDecoder().raw_decode(body, idx)
        if isinstance(parsed, dict):
            obj = parsed
    except ValueError:
        obj = {}
if not obj:
    print("0\tt3 probe returned no JSON object")
    raise SystemExit(0)
eligible = obj.get("eligible") is True and rc_line == "0"
reason = " ".join(str(obj.get("reason") or ("" if eligible else "t3 probe reported ineligible")).split())
if eligible:
    print("1\t")
else:
    print("0\t" + (reason or "t3 probe reported ineligible"))
PYT3PROBE
  return 0
}

# crd_resolve_surface <vm_id> [t3_capable:1|0]
# Prints `<surface>\t<reason>`; rc 0 resolved (auto/headless), rc 1 explicit `t3` unavailable,
# rc 2 usage. `auto` logs an explicit headless fallback reason whenever the cell T3 probe fails or
# is unavailable; explicit `headless` skips the probe entirely.
crd_resolve_surface() {
  local vid="${1:-}" capable="${2:-1}" req probe ready reason
  req="${CRD_SURFACE:-auto}"
  if ! _crd_valid_surface "$req"; then
    _crd_warn "surface=${req} invalid (must be auto, headless, or t3)"
    printf 'invalid\tinvalid-surface:%s\n' "$req"
    return 2
  fi
  if [ "$req" = "headless" ]; then
    printf 'headless\texplicit-headless\n'
    return 0
  fi
  if [ "$capable" = "0" ]; then
    if [ "$req" = "t3" ]; then
      _crd_warn "surface=t3 unavailable: worker-command-not-headed-t3"
      printf 't3-unavailable\tworker-command-not-headed-t3\n'
      return 1
    fi
    _crd_warn "surface=headless reason=worker-command-not-headed-t3"
    printf 'headless\tworker-command-not-headed-t3\n'
    return 0
  fi
  probe="$(crd_cell_t3_probe "$vid")" || probe=""
  IFS="$(printf '\t')" read -r ready reason <<<"$probe"
  case "${ready:-}" in 1) ready=1 ;; *) ready=0 ;; esac
  [ -n "${reason:-}" ] || reason="t3 probe unavailable"
  if [ "$ready" = "1" ]; then
    printf 't3\tprobe-ready\n'
    return 0
  fi
  if [ "$req" = "t3" ]; then
    _crd_warn "surface=t3 unavailable: $reason"
    printf 't3-unavailable\t%s\n' "$reason"
    return 1
  fi
  _crd_warn "surface=headless reason=t3-probe-unavailable: $reason"
  printf 'headless\tt3-probe-unavailable: %s\n' "$reason"
  return 0
}

# crd_dispatch_lane <vm_id> <box> <name> <brief> <repo> <branch> [base] [kind]
# Automated brief-bearing cloud lane dispatch (#4994). Defaults to surface=auto: headed T3 when
# the cell probe passes, else headless with an explicit logged fallback reason. Honors
# CRD_SURFACE=auto|headless|t3 and delegates the wire launch to tools/fleet/remote_dispatch.py.
crd_dispatch_lane() {
  local vid="${1:-}" box="${2:-}" name="${3:-}" brief="${4:-}" repo="${5:-}" branch="${6:-}"
  local base="${7:-}" kind="${8:-bg}" pybin driver surf_line surf reason rc out fb
  [ -n "$vid" ] && [ -n "$box" ] && [ -n "$name" ] && [ -n "$brief" ] && [ -n "$repo" ] && [ -n "$branch" ] || return 2
  pybin="$(_crd_py)" || return 2
  driver="${CRD_REMOTE_DISPATCH_PY:-}"
  if [ -z "$driver" ]; then
    local _root _self="${BASH_SOURCE[0]:-$0}"
    _root="$(cd "$(dirname "$_self")/../.." 2>/dev/null && pwd -P)" || _root=""
    for _c in "$_root/tools/fleet/remote_dispatch.py" \
              "${AGENT_INFRA_PATH:-}/tools/fleet/remote_dispatch.py"; do
      if [ -n "$_c" ] && [ -f "$_c" ]; then driver="$_c"; break; fi
    done
  fi
  [ -n "$driver" ] && [ -f "$driver" ] || { _crd_warn "surface dispatch refused: remote_dispatch.py not found"; return 78; }
  surf_line="$(crd_resolve_surface "$vid" 1)"; rc=$?
  IFS="$(printf '\t')" read -r surf reason <<<"$surf_line"
  [ "$rc" -eq 0 ] || { _crd_warn "surface dispatch refused: ${reason:-t3 unavailable}"; return 78; }
  set -- "$pybin" "$driver" dispatch --box "$box" --name "$name" --brief "$brief" \
         --surface "$surf" --repo "$repo" --branch "$branch" --json
  [ -n "$base" ] && set -- "$@" --base "$base"
  [ -n "$kind" ] && set -- "$@" --kind "$kind"
  out="$("$@" 2>&1)"; rc=$?
  printf '%s\n' "$out"
  fb="$(printf '%s' "$out" | "$pybin" -c 'import json,sys
try:
    raw=sys.stdin.read(); i=raw.find("{")
    if i<0: raise ValueError()
    d,_=json.JSONDecoder().raw_decode(raw,i)
    print(str(d.get("t3_fallback_reason") or ""))
except Exception:
    print("")' 2>/dev/null)"
  if [ -n "$fb" ]; then
    _crd_warn "surface=headless reason=$fb"
  fi
  return "$rc"
}

# _crd_translate_cmd <raw_cmd> <local_o> <local_o_work> <local_cwd> <cell_o> <cell_repo> <pr>
# Rewrites Mac harness script & argv paths to the target cell's paths without touching env values.
_crd_translate_cmd() {
  local pybin; pybin="$(_crd_py)" || return 1
  "$pybin" - "$1" "$2" "$3" "$4" "$5" "$6" "$7" <<'PYEOF'
import re, sys

cmd, local_o, local_o_work, local_cwd, cell_o, cell_repo, pr = sys.argv[1:8]
out = cmd

# Rewrite --argv '<any>/argv-<pr>' to cell's argv path when pr is known.
if pr:
    out = re.sub(
        r"--argv\s+(['\"]?)[^\s'\"]*/argv-" + re.escape(pr) + r"\1",
        f"--argv '{cell_o}/state/argv-{pr}'",
        out,
    )

# Rewrite known harness script paths (local_o_work, local_o, or any */fix-one.sh / */merge-one.sh).
for base in [local_o_work, local_o]:
    if base:
        out = out.replace(base.rstrip("/") + "/", cell_o.rstrip("/") + "/")

out = re.sub(
    r"(['\"]?)[^\s'\"]*/(fix-one\.sh|merge-one\.sh)\1",
    lambda m: f"'{cell_o.rstrip('/')}/{m.group(2)}'",
    out,
)

if local_cwd:
    out = out.replace(local_cwd.rstrip("/") + "/", cell_repo.rstrip("/") + "/")

sys.stdout.write(out)
PYEOF
}

# _crd_pack_pr_push <local_dir> <pr> <role> <rev_paid> <manifest_file> -> base64-encoded JSON map
# Implements the push side of the 3-rule PR-scoped manifest-diff sync:
#  - Matches *-$pr, *-$pr-*, *-$pr.* in <local_dir>.
#  - Strictly excludes box-local files (worker-*, argv-*, run-*, env-*, wreap-*, mergeclaim-*,
#    .mergeclaim-*, fixcount-*, conflictcount-*, spendcount-*, fixspend-*).
#  - On role=fix, also excludes needsfix-$pr-*, fixgate-$pr-*, fixbail-$pr-* (so Mac's post-spawn
#    consumption of needsfix and this-run refusal markers stay clean).
#  - On 1st-attempt REV_PAID=1 review-$pr with no local reviewdisp-$pr, seeds remote reviewdisp-$pr
#    with sentinel `_crd_paid 0\n` and records it in the manifest.
_crd_pack_pr_push() {
  local local_dir="$1" pr="$2" role="$3" rev_paid="$4" manifest_file="$5" pybin
  pybin="$(_crd_py)" || return 1
  "$pybin" - "$local_dir" "$pr" "$role" "$rev_paid" "$manifest_file" <<'PYEOF'
import base64, hashlib, json, os, sys

local_dir, pr, role, rev_paid, manifest_file = sys.argv[1:6]

BOX_LOCAL_PREFIXES = (
    "worker-", ".worker-", ".crd-tmp-", ".crd-pull-",
    "argv-", "run-", "env-", "wreap-",
    "mergeclaim-", ".mergeclaim-",
    "fixcount-", "conflictcount-", "spendcount-", "fixspend-",
)

def is_box_local(name):
    return name.startswith(BOX_LOCAL_PREFIXES)

def matches_pr(name, pr_num):
    if not name or "/" in name or name in (".", ".."):
        return False
    return (
        name.endswith(f"-{pr_num}")
        or f"-{pr_num}-" in name
        or f"-{pr_num}." in name
    )

payload = {}
manifest_lines = []

if pr and os.path.isdir(local_dir):
    for name in sorted(os.listdir(local_dir)):
        if not matches_pr(name, pr):
            continue
        if is_box_local(name):
            continue
        if role == "fix" and (
            name.startswith(f"needsfix-{pr}-")
            or name.startswith(f"fixgate-{pr}-")
            or name.startswith(f"fixbail-{pr}-")
        ):
            continue
        # ⛔ DO NOT PUSH MAC'S LOCAL `revbail-{pr}-*` TO A CELL ON `role == "review"` (agent-infra#4416).
        # `revbail-{pr}-{head}` is a one-shot refund signal produced by a bailed reviewer and consumed
        # by Mac's `orch-loop.sh::refund_bailed_reviewer` (Mac is the single writer of `reviewdisp-{pr}`,
        # Rule A). Pushing a pre-existing Mac `revbail` TO a remote cell would copy it onto the cell so
        # the subsequent reap pull could resurrect a marker Mac already consumed — a phantom double
        # refund. Conversely, a `revbail-{pr}-*` written BY the remote cell IS pulled back to Mac on
        # reap (`crd_reap_finished_workers` Rule A) so Mac refunds the paid attempt once.
        if role == "review" and name.startswith(f"revbail-{pr}-"):
            continue
        full = os.path.join(local_dir, name)
        if not os.path.isfile(full) or os.path.islink(full):
            continue
        with open(full, "rb") as fh:
            data = fh.read()
        sha = hashlib.sha256(data).hexdigest()
        payload[name] = base64.b64encode(data).decode("ascii")
        manifest_lines.append(f"{name} {sha}")

if pr and role == "review" and rev_paid == "1":
    rd_name = f"reviewdisp-{pr}"
    if rd_name not in payload:
        sentinel = b"_crd_paid 0\n"
        sha = hashlib.sha256(sentinel).hexdigest()
        payload[rd_name] = base64.b64encode(sentinel).decode("ascii")
        manifest_lines.append(f"{rd_name} {sha}")
        manifest_lines.sort()

with open(manifest_file, "w", encoding="utf-8") as mf:
    if manifest_lines:
        mf.write("\n".join(manifest_lines) + "\n")

encoded = base64.b64encode(json.dumps(payload, separators=(",", ":")).encode("utf-8")).decode("ascii")
sys.stdout.write(encoded)
PYEOF
}

# crd_wt_spawn <name> <cwd> <command...>
# Contract with worker-terminal.sh (`WT_REMOTE_DISPATCH_FN`):
#   rc 0 -> worker spawned on an eligible cloud cell (record + manifest written locally).
#   rc 2 -> no eligible cloud cell or all eligible cells failed (caller must check WT_LOCAL_FALLBACK_OK_FN).
#   rc 1 -> invalid call / hard refusal (do NOT fall back locally).
crd_wt_spawn() {
  local name="${1:-}" cwd="${2:-}" cmd dir pr role rev_paid=0
  local local_o local_o_work cell_root cell_o local_repo="" or_slug="" pr_line="" br_line="" cell_repo=""
  local argv_b64="" push_b64="" rcmd="" rcmd_b64="" tmp_manifest pybin now
  local bid lpc disk host vid label rscript out rc
  local surf_line surf reason surf_rc
  [ "$#" -ge 3 ] || return 1
  shift 2; cmd="$*"
  case "$name" in ''|*[!A-Za-z0-9-]*) return 1 ;; esac
  crd_has_eligible_cell || return 2
  pybin="$(_crd_py)" || return 2

  dir="${WT_DIR:-${O:-$HOME/orchestrator}/state}"
  mkdir -p "$dir" 2>/dev/null || return 1
  local_o="${O:-$HOME/orchestrator}"
  local_o_work="${O_WORK:-$local_o}"
  cell_root="${CRD_CELL_REPO_ROOT:-${CAP_CELL_REPO_ROOT:-/home/cmux}}"
  cell_o="${CRD_CELL_O:-$cell_root/orchestrator}"

  pr="$(_crd_pr_from_tag "$name" 2>/dev/null)" || pr=""
  role="$(_crd_role_from_tag "$name")"
  case "$cmd" in *REV_PAID=1*) rev_paid=1 ;; esac

  # Resolve cell repo path & prepare translated argv-$pr (if present).
  if [ -n "$pr" ] && [ -f "$dir/argv-$pr" ]; then
    {
      IFS= read -r local_repo || true
      IFS= read -r or_slug || true
      IFS= read -r pr_line || true
      IFS= read -r br_line || true
    } < "$dir/argv-$pr"
    cell_repo="$(crd_cell_repo "${or_slug:-${OR:-}}" "${local_repo:-$cwd}")" || return 2
    argv_b64="$(printf '%s\n%s\n%s\n%s\n' "$cell_repo" "$or_slug" "$pr_line" "$br_line" | "$pybin" -c 'import base64,sys; sys.stdout.write(base64.b64encode(sys.stdin.buffer.read()).decode("ascii"))')" || return 2
  else
    cell_repo="$(crd_cell_repo "${OR:-}" "$cwd")" || return 2
  fi

  rcmd="$(_crd_translate_cmd "$cmd" "$local_o" "$local_o_work" "$cwd" "$cell_o" "$cell_repo" "$pr")" || return 2
  rcmd_b64="$(printf '%s' "$rcmd" | "$pybin" -c 'import base64,sys; sys.stdout.write(base64.b64encode(sys.stdin.buffer.read()).decode("ascii"))')" || return 2

  tmp_manifest="$dir/.worker-$name.manifest.tmp.$$"
  : > "$tmp_manifest" 2>/dev/null || return 1
  if [ -n "$pr" ]; then
    push_b64="$(_crd_pack_pr_push "$dir" "$pr" "$role" "$rev_paid" "$tmp_manifest")" || { rm -f "$tmp_manifest" 2>/dev/null; return 2; }
  else
    push_b64="e30=" # "{}"
  fi

  while read -r bid lpc disk host; do
    [ -n "${bid:-}" ] || continue
    vid="$(crd_vm_for_boxid "$bid" 2>/dev/null)" || continue
    label="$(crd_label_for_boxid "$bid" 2>/dev/null)" || label="$bid"
    surf_line="$(crd_resolve_surface "$vid" 0)"; surf_rc=$?
    if [ "$surf_rc" -ne 0 ]; then
      _crd_warn "refusing $name on $label ($vid): explicit surface=t3 unavailable"
      rm -f "$tmp_manifest" 2>/dev/null || true
      return 1
    fi
    IFS="$(printf '\t')" read -r surf reason <<<"$surf_line"

    IFS='' read -r -d '' rscript <<EOF_RS || true
set -u
CELL_ROOT='$cell_root'
CELL_O='$cell_o'
CELL_REPO='$cell_repo'
WNAME='$name'
PR_NUM='$pr'
ARGV_B64='$argv_b64'
PUSH_B64='$push_b64'
RCMD_B64='$rcmd_b64'

[ -d "\$CELL_REPO" ] || { echo 'CRD_ERR=no-cell-repo'; exit 91; }
[ -f "\$CELL_O/worker-terminal.sh" ] || { echo 'CRD_ERR=no-worker-terminal'; exit 92; }
mkdir -p "\$CELL_O/state" "\$CELL_O/logs" 2>/dev/null || { echo 'CRD_ERR=no-state-dir'; exit 93; }

python3 - "\$CELL_O/state" "\$PR_NUM" "\$PUSH_B64" "\$ARGV_B64" <<'PYPUSH' || { echo 'CRD_ERR=state-sync'; exit 94; }
import base64, json, os, sys

state_dir, pr_num, push_b64, argv_b64 = sys.argv[1:5]
BOX_LOCAL_PREFIXES = (
    "worker-", ".worker-", ".crd-tmp-", ".crd-pull-",
    "argv-", "run-", "env-", "wreap-",
    "mergeclaim-", ".mergeclaim-",
    "fixcount-", "conflictcount-", "spendcount-", "fixspend-",
)

def is_box_local(n):
    return n.startswith(BOX_LOCAL_PREFIXES)

def matches_pr(n, p):
    if not n or "/" in n or n in (".", ".."):
        return False
    return n.endswith(f"-{p}") or f"-{p}-" in n or f"-{p}." in n

if pr_num:
    for fn in list(os.listdir(state_dir)):
        if matches_pr(fn, pr_num) and not is_box_local(fn):
            fp = os.path.join(state_dir, fn)
            if os.path.isfile(fp) or os.path.islink(fp):
                try:
                    os.unlink(fp)
                except OSError:
                    pass
    data = json.loads(base64.b64decode(push_b64).decode("utf-8"))
    for fn, b64val in data.items():
        if not matches_pr(fn, pr_num) or is_box_local(fn):
            continue
        tmp = os.path.join(state_dir, f".crd-tmp-{os.getpid()}-{fn}")
        dst = os.path.join(state_dir, fn)
        with open(tmp, "wb") as fh:
            fh.write(base64.b64decode(b64val))
        os.replace(tmp, dst)
    if argv_b64:
        tmp = os.path.join(state_dir, f".crd-tmp-{os.getpid()}-argv-{pr_num}")
        dst = os.path.join(state_dir, f"argv-{pr_num}")
        with open(tmp, "wb") as fh:
            fh.write(base64.b64decode(argv_b64))
        os.replace(tmp, dst)
PYPUSH

RCMD="\$(python3 -c 'import base64,sys; sys.stdout.write(base64.b64decode(sys.argv[1]).decode("utf-8"))' "\$RCMD_B64")"
export HOME="\$CELL_ROOT"
export O="\$CELL_O"
export O_WORK="\$CELL_O"
export WT_DIR="\$CELL_O/state"
export WT_FORCE_TMUX=1
export WT_REMOTE_DISPATCH_FN=""
export WT_LOCAL_FALLBACK_OK_FN=""
# shellcheck source=/dev/null
. "\$CELL_O/worker-terminal.sh" || { echo 'CRD_ERR=source-wt'; exit 95; }
if wt_spawn "\$WNAME" "\$CELL_REPO" "\$RCMD"; then
  echo 'CRD_SPAWN_OK=1'
  exit 0
fi
echo 'CRD_ERR=wt-spawn-failed'
exit 1
EOF_RS
    out="$(_crd_exec_b64 "${CRD_EXEC_TIMEOUT:-30}" "$vid" "$rscript" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ] && grep -qx 'CRD_SPAWN_OK=1' <<<"$out"; then
      now="$(_crd_now)"
      case "$now" in ''|*[!0-9]*) now=0 ;; esac
      {
        printf 'kind=remote-cell\n'
        printf 'vm=%s\n' "$vid"
        printf 'boxid=%s\n' "$bid"
        printf 'label=%s\n' "$label"
        printf 'remote_name=%s\n' "$name"
        printf 'remote_o=%s\n' "$cell_o"
        printf 'pr=%s\n' "$pr"
        printf 'role=%s\n' "$role"
        printf 'rev_paid=%s\n' "$rev_paid"
        printf 'surface=%s\n' "$surf"
        printf 'surface_reason=%s\n' "$reason"
        printf 'created=%s\n' "$now"
      } > "$dir/worker-$name.tmp.$$" && mv "$dir/worker-$name.tmp.$$" "$dir/worker-$name"
      if [ -n "$pr" ]; then
        mv "$tmp_manifest" "$dir/worker-$name.manifest" 2>/dev/null || rm -f "$tmp_manifest" 2>/dev/null || true
      else
        rm -f "$tmp_manifest" 2>/dev/null || true
      fi
      declare -f wt_forget >/dev/null 2>&1 && wt_forget
      _crd_warn "SPAWNED $name remotely on $label ($vid, boxid=$bid, repo=$cell_repo, surface=$surf)"
      return 0
    fi
    _crd_warn "remote spawn of $name on $label ($vid) failed (rc=$rc); trying next eligible cell"
  done <<EOF_CELLS
$CAP_ELIGIBLE_CELLS
EOF_CELLS

  rm -f "$tmp_manifest" 2>/dev/null || true
  return 2
}

# crd_remote_alive_table <vm_id> <worker_names_space_separated>
# Executes ONE bounded remote tmux query for <vm_id> and prints `<name>\talive` or `<name>\tdead`
# for each worker name. Returns non-zero if the VM or tmux server is unreadable (caller MUST treat
# all workers on that VM as `unknown`, fail-closed).
crd_remote_alive_table() {
  local vid="${1:-}" names_str="${2:-}" cell_root rscript out rc live_list="" ln w
  [ -n "$vid" ] || return 1
  cell_root="${CRD_CELL_REPO_ROOT:-${CAP_CELL_REPO_ROOT:-/home/cmux}}"
  IFS='' read -r -d '' rscript <<EOF_AL || true
export HOME='$cell_root'
if ! command -v tmux >/dev/null 2>&1; then
  echo 'CRD_TMUX_ERR=no-tmux'
  exit 2
fi
_out="\$(tmux list-sessions -F '#{session_name}' 2>&1)"; _rc=\$?
if [ "\$_rc" -eq 0 ]; then
  echo 'CRD_TMUX_OK=1'
  printf '%s\n' "\$_out"
  echo 'CRD_TMUX_END=1'
  exit 0
fi
case "\$_out" in
  *'no server running'*|*'no current client'*|*'find session'*|*'error connecting to '*'tmux'*'No such file or directory'*)
    echo 'CRD_TMUX_OK=1'
    echo 'CRD_TMUX_END=1'
    exit 0 ;;
  *)
    echo "CRD_TMUX_ERR=\$_out"
    exit 3 ;;
esac
EOF_AL
  out="$(_crd_exec_b64 "${CRD_ALIVE_TIMEOUT:-15}" "$vid" "$rscript" 2>/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] || return 1
  grep -qx 'CRD_TMUX_OK=1' <<<"$out" || return 1
  grep -qx 'CRD_TMUX_END=1' <<<"$out" || return 1
  while IFS= read -r ln; do
    case "$ln" in
      CRD_TMUX_OK=1|CRD_TMUX_END=1|'') continue ;;
      *) live_list="${live_list}${ln}
" ;;
    esac
  done <<EOF_OUT
$out
EOF_OUT
  for w in $names_str; do
    [ -n "$w" ] || continue
    if grep -qx -- "$w" <<<"$live_list"; then
      printf '%s\talive\n' "$w"
    else
      printf '%s\tdead\n' "$w"
    fi
  done
  return 0
}

# crd_remote_close <vm_id> <remote_name> -> rc 0 ONLY when remote tmux session is proven dead.
crd_remote_close() {
  local vid="${1:-}" rname="${2:-}" cell_root rscript out rc
  [ -n "$vid" ] && [ -n "$rname" ] || return 1
  case "$rname" in *[!A-Za-z0-9-]*) return 1 ;; esac
  cell_root="${CRD_CELL_REPO_ROOT:-${CAP_CELL_REPO_ROOT:-/home/cmux}}"
  IFS='' read -r -d '' rscript <<EOF_CL || true
export HOME='$cell_root'
command -v tmux >/dev/null 2>&1 || exit 2
_pid="\$(tmux list-panes -t '=$rname' -F '#{pane_pid}' 2>/dev/null | head -1)"
tmux kill-session -t '=$rname' 2>/dev/null || true
if [ -n "\$_pid" ]; then
  kill -TERM "\$_pid" 2>/dev/null || true
  sleep 1
  kill -KILL "\$_pid" 2>/dev/null || true
fi
_chk="\$(tmux has-session -t '=$rname' 2>&1)"; _crc=\$?
if [ "\$_crc" -eq 0 ]; then
  echo 'CRD_CLOSED=0'
  exit 1
fi
case "\$_chk" in
  *'find session'*|*'no server running'*|*'no current client'*|*'session not found'*|*'error connecting to '*'tmux'*'No such file or directory'*)
    echo 'CRD_CLOSED=1'
    exit 0 ;;
  *)
    echo "CRD_CLOSE_UNKNOWN=\$_chk"
    exit 3 ;;
esac
EOF_CL
  out="$(_crd_exec_b64 "${CRD_EXEC_TIMEOUT:-30}" "$vid" "$rscript" 2>/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] && grep -qx 'CRD_CLOSED=1' <<<"$out"
}

# _crd_apply_reap_diff <local_dir> <manifest_file> <pr> <role> <rev_paid> <pull_b64>
# Implements the 3-rule manifest diff on Mac after a remote-cell PR worker finishes:
#   Rule A (created or modified on remote, non-box-local):
#     - fixgate-$PR-$HEAD on fix-*: ONE local refund via Mac spendcount-$PR-$HEAD (preserving
#       conflictcount vs fixcount attribution, mirroring fix-one.sh:159-176) + copy to Mac.
#     - merged-$PR.done: copy to Mac + touch local mtime (mp_recent_land()).
#     - reviewdisp-$PR on REV_PAID=1 review-*: preserve Mac post-spawn count (do not overwrite).
#     - all other non-box-local files: copy to Mac atomically.
#   Rule B (present in manifest, now absent on remote, non-box-local):
#     - delete on Mac EXCEPT additive parked-$PR / parkreason-$PR / parkorigin-$PR.
#   Rule C (present in manifest with identical sha256):
#     - do nothing on Mac.
_crd_apply_reap_diff() {
  local local_dir="$1" manifest_file="$2" pr="$3" role="$4" rev_paid="$5" pull_b64="$6" pybin
  pybin="$(_crd_py)" || return 1
  "$pybin" - "$local_dir" "$manifest_file" "$pr" "$role" "$rev_paid" "$pull_b64" <<'PYEOF'
import base64, json, os, sys, time

local_dir, manifest_file, pr, role, rev_paid, pull_b64 = sys.argv[1:7]

BOX_LOCAL_PREFIXES = (
    "worker-", ".worker-", ".crd-tmp-", ".crd-pull-",
    "argv-", "run-", "env-", "wreap-",
    "mergeclaim-", ".mergeclaim-",
    "fixcount-", "conflictcount-", "spendcount-", "fixspend-",
)
ADDITIVE_PARK_NAMES = {f"parked-{pr}", f"parkreason-{pr}", f"parkorigin-{pr}"}

def is_box_local(n):
    return n.startswith(BOX_LOCAL_PREFIXES)

def matches_pr(n, p):
    if not n or "/" in n or n in (".", ".."):
        return False
    return n.endswith(f"-{p}") or f"-{p}-" in n or f"-{p}." in n

manifest = {}
if manifest_file and os.path.isfile(manifest_file):
    with open(manifest_file, "r", encoding="utf-8") as mf:
        for line in mf:
            line = line.strip()
            if not line:
                continue
            parts = line.split(None, 1)
            if len(parts) == 2:
                manifest[parts[0]] = parts[1]

remote = json.loads(base64.b64decode(pull_b64).decode("utf-8"))

# Rule A & C: iterate remote files
for fn, info in sorted(remote.items()):
    if not matches_pr(fn, pr) or is_box_local(fn):
        continue
    r_sha = info.get("sha", "")
    r_b64 = info.get("b64", "")
    # Rule C: unchanged relative to manifest -> do nothing
    if fn in manifest and manifest[fn] == r_sha:
        continue
    # Rule A: created or modified on remote
    if role == "review" and rev_paid == "1" and fn == f"reviewdisp-{pr}":
        # Mac is single-writer for REV_PAID=1 post-spawn count; preserve Mac's counter.
        continue
    raw_bytes = base64.b64decode(r_b64)
    dst = os.path.join(local_dir, fn)
    tmp = os.path.join(local_dir, f".crd-pull-{os.getpid()}-{fn}")
    with open(tmp, "wb") as fh:
        fh.write(raw_bytes)
    os.replace(tmp, dst)
    if fn == f"merged-{pr}.done":
        now = time.time()
        os.utime(dst, (now, now))
    if role == "fix" and fn.startswith(f"fixgate-{pr}-"):
        head = fn[len(f"fixgate-{pr}-"):]
        budget = "fixcount"
        sc_path = os.path.join(local_dir, f"spendcount-{pr}-{head}") if head else ""
        if sc_path and os.path.isfile(sc_path):
            try:
                with open(sc_path, "r", encoding="utf-8") as sf:
                    val = sf.readline().strip()
                if val in ("fixcount", "conflictcount"):
                    budget = val
            except OSError:
                pass
            try:
                os.unlink(sc_path)
            except OSError:
                pass
        cf_path = os.path.join(local_dir, f"{budget}-{pr}")
        if os.path.isfile(cf_path):
            try:
                with open(cf_path, "r", encoding="utf-8") as cf:
                    cur = cf.read().strip()
                if cur.isdigit() and int(cur) > 0:
                    with open(cf_path, "w", encoding="utf-8") as cf:
                        cf.write(f"{int(cur) - 1}\n")
            except OSError:
                pass

# Rule B: present in manifest, now deleted on remote -> delete on Mac (except additive park files)
for fn in sorted(manifest.keys()):
    if fn in remote:
        continue
    if not matches_pr(fn, pr) or is_box_local(fn):
        continue
    if fn in ADDITIVE_PARK_NAMES:
        continue
    dst = os.path.join(local_dir, fn)
    if os.path.isfile(dst) or os.path.islink(dst):
        try:
            os.unlink(dst)
        except OSError:
            pass
PYEOF
}

# crd_reap_finished_workers — invoked explicitly BEFORE reap_stale_workers in orch-loop.sh.
# Finds confirmed-dead `kind=remote-cell` workers (using one batched query per unique VM via wt_table
# or crd_remote_alive_table), pulls & applies the 3-rule manifest diff for PR workers, and removes
# the dead record + manifest. Requires NO local $O/logs/ files. Fail-closed on unreachable VMs.
crd_reap_finished_workers() {
  local dir f name kind vm rname remote_o pr role rev_paid tbl st rscript out rc pull_b64 cell_root
  dir="${WT_DIR:-${O:-$HOME/orchestrator}/state}"
  [ -d "$dir" ] || return 0

  # Fast check: any remote-cell worker records at all?
  local has_rc=0
  for f in "$dir"/worker-*; do
    [ -f "$f" ] || continue
    case "${f##*/worker-}" in *[!A-Za-z0-9-]*) continue ;; esac
    if grep -qx 'kind=remote-cell' "$f" 2>/dev/null; then has_rc=1; break; fi
  done
  [ "$has_rc" -eq 1 ] || return 0

  if declare -f wt_table >/dev/null 2>&1; then
    declare -f wt_forget >/dev/null 2>&1 && wt_forget
    tbl="$(wt_table 2>/dev/null)" || tbl=""
  else
    tbl=""
  fi
  cell_root="${CRD_CELL_REPO_ROOT:-${CAP_CELL_REPO_ROOT:-/home/cmux}}"

  for f in "$dir"/worker-*; do
    [ -f "$f" ] || continue
    name="${f##*/worker-}"
    case "$name" in ''|*[!A-Za-z0-9-]*) continue ;; esac
    kind="$(sed -n 's/^kind=//p' "$f" 2>/dev/null | head -1)"
    [ "$kind" = "remote-cell" ] || continue
    vm="$(sed -n 's/^vm=//p' "$f" 2>/dev/null | head -1)"
    rname="$(sed -n 's/^remote_name=//p' "$f" 2>/dev/null | head -1)"
    [ -n "$rname" ] || rname="$name"
    remote_o="$(sed -n 's/^remote_o=//p' "$f" 2>/dev/null | head -1)"
    [ -n "$remote_o" ] || remote_o="${CRD_CELL_O:-$cell_root/orchestrator}"
    pr="$(sed -n 's/^pr=//p' "$f" 2>/dev/null | head -1)"
    role="$(sed -n 's/^role=//p' "$f" 2>/dev/null | head -1)"
    rev_paid="$(sed -n 's/^rev_paid=//p' "$f" 2>/dev/null | head -1)"

    st=""
    if [ -n "$tbl" ]; then
      st="$(awk -F'\t' -v n="$name" '$1==n{print $2; exit}' <<<"$tbl")"
    elif [ -n "$vm" ]; then
      st="$(crd_remote_alive_table "$vm" "$rname" 2>/dev/null | awk -F'\t' -v n="$rname" '$1==n{print $2; exit}')" || st="unknown"
    fi
    # Only reap when CONFIRMED dead. `alive`, `unknown`, or empty stay untouched (fail-closed).
    [ "$st" = "dead" ] || continue

    if [ -n "$pr" ]; then
      [ -n "$vm" ] || continue
      IFS='' read -r -d '' rscript <<EOF_PL || true
export HOME='$cell_root'
python3 - '$remote_o/state' '$pr' <<'PYPULL'
import base64, hashlib, json, os, sys

state_dir, pr_num = sys.argv[1:3]
BOX_LOCAL_PREFIXES = (
    "worker-", ".worker-", ".crd-tmp-", ".crd-pull-",
    "argv-", "run-", "env-", "wreap-",
    "mergeclaim-", ".mergeclaim-",
    "fixcount-", "conflictcount-", "spendcount-", "fixspend-",
)

def is_box_local(n):
    return n.startswith(BOX_LOCAL_PREFIXES)

def matches_pr(n, p):
    if not n or "/" in n or n in (".", ".."):
        return False
    return n.endswith(f"-{p}") or f"-{p}-" in n or f"-{p}." in n

out = {}
if os.path.isdir(state_dir):
    for fn in sorted(os.listdir(state_dir)):
        if not matches_pr(fn, pr_num) or is_box_local(fn):
            continue
        fp = os.path.join(state_dir, fn)
        if not os.path.isfile(fp) or os.path.islink(fp):
            continue
        with open(fp, "rb") as fh:
            data = fh.read()
        out[fn] = {
            "sha": hashlib.sha256(data).hexdigest(),
            "b64": base64.b64encode(data).decode("ascii"),
        }

enc = base64.b64encode(json.dumps(out, separators=(",", ":")).encode("utf-8")).decode("ascii")
print("CRD_PULL_JSON=" + enc)
PYPULL
EOF_PL
      out="$(_crd_exec_b64 "${CRD_REAP_TIMEOUT:-20}" "$vm" "$rscript" 2>/dev/null)"; rc=$?
      pull_b64=""
      if [ "$rc" -eq 0 ]; then
        pull_b64="$(sed -n 's/^CRD_PULL_JSON=//p' <<<"$out" | head -1)"
      fi
      if [ -z "$pull_b64" ]; then
        _crd_warn "reap deferred for $name on $vm: could not pull remote PR state (rc=$rc); keeping record"
        continue
      fi
      if ! _crd_apply_reap_diff "$dir" "$dir/worker-$name.manifest" "$pr" "$role" "${rev_paid:-0}" "$pull_b64"; then
        _crd_warn "reap deferred for $name on $vm: failed applying PR state diff; keeping record"
        continue
      fi
    fi

    rm -f "$f" "$dir/worker-$name.manifest" "$dir/env-$name.sh" "$dir/run-$name.sh" 2>/dev/null || true
    declare -f wt_forget >/dev/null 2>&1 && wt_forget
    _crd_warn "reaped finished remote worker $name (vm=$vm${pr:+, pr=#$pr})"
  done
  return 0
}

# _crd_drop_local_dispatched_rows <local_o> <issue_ids...>
_crd_drop_local_dispatched_rows() {
  local local_o="${1:-}" df tmp; shift 2>/dev/null || true
  [ -n "$local_o" ] && [ "$#" -gt 0 ] || return 0
  df="$local_o/dispatched.txt"
  [ -f "$df" ] || return 0
  tmp="$df.crd.$$"
  local pybin; pybin="$(_crd_py)" || return 1
  "$pybin" - "$df" "$tmp" "$@" <<'PYEOF' && mv "$tmp" "$df" || rm -f "$tmp" 2>/dev/null
import sys
df, tmp = sys.argv[1], sys.argv[2]
drop = set(sys.argv[3:])
with open(df, "r", encoding="utf-8") as fh:
    lines = fh.readlines()
kept = []
for ln in lines:
    tok = ln.strip().split()[0] if ln.strip() else ""
    if tok in drop:
        continue
    kept.append(ln)
with open(tmp, "w", encoding="utf-8") as out:
    out.writelines(kept)
PYEOF
}

# _crd_release_local_claims <local_o> <local_repo> <issue_ids...>
_crd_release_local_claims() {
  local local_o="${1:-}" local_repo="${2:-}" iss; shift 2 2>/dev/null || true
  for iss in "$@"; do
    case "${iss:-}" in ''|*[!0-9]*) continue ;; esac
    if declare -f claim_issue_release_record >/dev/null 2>&1; then
      claim_issue_release_record "$local_o" "$local_repo" "$iss" >/dev/null 2>&1 || true
    fi
    rm -f "$local_o/state/issueclaim-$iss" 2>/dev/null || true
  done
}

# _crd_t3_issue_hook_b64 <pybin> -> base64 of the cell-side `wt_spawn` hook that makes
# `dispatch-merge.sh` issue lanes headed T3 when the cell probe resolved surface=t3 (#4994).
_crd_t3_issue_hook_b64() {
  local pybin="${1:-}" script b64
  IFS='' read -r -d '' script <<'CRD_T3_HOOK' || true
# T3-headed issue-lane hook for `dispatch-merge.sh` when the cell surface resolved to t3 (#4994).
# `dispatch-merge.sh` provisions the worktree then calls wt_spawn "lane-$N"; we dry-run lane.sh
# in that empty worktree to produce its canonical brief, release the fresh branch/worktree for
# T3 to create from origin/main, launch t3-lane-dispatch.sh, and fall back headless on any failure.
# Provision/restore a worktree; a pre-start disk refusal (rc=4) gets its cause-selected remedy
# instead of reading as a generic add failure (#3395/#2721).
_crd_t3_provision() {
  local crepo="$1" rel="$2" br="$3" log="$4" _wt_rc
  wt_provision "$crepo" "$rel" "$br" "origin/main" >>"$log" 2>&1
  _wt_rc=$?
  if [ "$_wt_rc" = 4 ]; then
    case "${WT_RESULT:-}" in
      *REFUSED-UNKNOWN*)
        echo "[crd-t3] ERROR: worktree provision REFUSED-UNKNOWN (nothing created) — the free-space probe could NOT answer, so this is NOT a full disk: check that df is on PATH and that this cell's \$O carries spawn-gate.sh defining disk_admit. Waiting will NOT clear it." >>"$log" 2>&1 ;;
      *)
        echo "[crd-t3] ERROR: worktree provision REFUSED-DISK (nothing created) — reclaim space on the cell; this will NOT clear by waiting." >>"$log" 2>&1 ;;
    esac
  fi
  return "$_wt_rc"
}
crd_issue_t3_spawn() {
  local name="${1:-}" cwd="${2:-}"
  shift 2 || true
  local cmd="$*"
  local co="${CRD_T3_CELL_O:-$O}"
  local crepo="${CRD_T3_CELL_REPO:-}"
  local slug="${CRD_T3_SLUG:-}"
  case "$name" in
    lane-*)
      local n="${name#lane-}" toks lane_sh br prompt log rel wt_dirty tip main_tip
      local _log_bak _own_bak _out_bak _had_log=0 _had_own=0 _had_out=0 _dry_rc=0
      toks="$(python3 - "$cmd" <<'PYTOK' 2>/dev/null || true
import shlex, sys
try:
    for tok in shlex.split(sys.argv[1]):
        print(tok)
except Exception:
    pass
PYTOK
)"
      lane_sh="$(printf '%s\n' "$toks" | awk '/lane\.sh$/{print; exit}')"
      br="$(printf '%s\n' "$toks" | tail -1)"
      prompt="$co/logs/prompt-$n.txt"
      log="$co/logs/lane-$n.log"
      if [ -z "$lane_sh" ] || [ ! -f "$lane_sh" ] || [ -z "$br" ]; then
        echo "[crd-t3] WARNING: $name could not parse lane.sh/branch; headless fallback" >&2
        _crd_t3_fallback "$name" "$cwd" "$cmd"; return $?
      fi
      mkdir -p "$co/logs" "$co/state" 2>/dev/null || true
      _log_bak="$co/logs/.crd-t3-bak.$$-log"
      _own_bak="$co/logs/.crd-t3-bak.$$-owner"
      _out_bak="$co/logs/.crd-t3-bak.$$-outcome"
      if [ -f "$log" ]; then mv "$log" "$_log_bak" 2>/dev/null && _had_log=1; fi
      if [ -f "$co/logs/lane-$n.owner" ]; then mv "$co/logs/lane-$n.owner" "$_own_bak" 2>/dev/null && _had_own=1; fi
      if [ -f "$co/logs/lane-$n.outcome" ]; then mv "$co/logs/lane-$n.outcome" "$_out_bak" 2>/dev/null && _had_out=1; fi
      ( cd "$cwd" && LANE_DRY_RUN=1 O="$co" O_WORK="$co" WT_DIR="$co/state" \
        bash "$lane_sh" --repo-dir "$crepo" --repo "$slug" "$n" "$br" >>"$log" 2>&1 ) || _dry_rc=$?
      # A dry run must never leave a false per-lane verdict (`outcome=done reason=dry-run`).
      if [ "$_had_log" = "1" ]; then mv "$_log_bak" "$log" 2>/dev/null; else rm -f "$log"; fi
      if [ "$_had_own" = "1" ]; then mv "$_own_bak" "$co/logs/lane-$n.owner" 2>/dev/null; else rm -f "$co/logs/lane-$n.owner"; fi
      if [ "$_had_out" = "1" ]; then mv "$_out_bak" "$co/logs/lane-$n.outcome" 2>/dev/null; else rm -f "$co/logs/lane-$n.outcome"; fi
      rm -f "$_log_bak" "$_own_bak" "$_out_bak" 2>/dev/null || true
      if [ "$_dry_rc" -ne 0 ]; then
        echo "[crd-t3] WARNING: $name brief generation failed; headless fallback" >&2
        _crd_t3_fallback "$name" "$cwd" "$cmd"; return $?
      fi
      if [ ! -s "$prompt" ]; then
        echo "[crd-t3] WARNING: $name brief missing at $prompt; headless fallback" >&2
        _crd_t3_fallback "$name" "$cwd" "$cmd"; return $?
      fi
      rel="${cwd#"$crepo"/}"
      case "$rel" in ''|"$cwd")
        echo "[crd-t3] WARNING: $name worktree $cwd is not under $crepo; headless fallback" >&2
        _crd_t3_fallback "$name" "$cwd" "$cmd"; return $? ;;
      esac
      wt_dirty="$(git -C "$cwd" status --porcelain --untracked-files=all 2>/dev/null)" || wt_dirty="UNREADABLE"
      tip="$(git -C "$crepo" rev-parse --verify --quiet "refs/heads/$br" 2>/dev/null || true)"
      main_tip="$(git -C "$crepo" rev-parse --verify --quiet "refs/remotes/origin/main" 2>/dev/null || true)"
      if [ "$wt_dirty" = "UNREADABLE" ] || [ -n "$wt_dirty" ] || [ -z "$tip" ] || [ "$tip" != "$main_tip" ]; then
        echo "[crd-t3] WARNING: $name provisioned worktree/branch is not an empty origin/main checkout; headless fallback" >&2
        _crd_t3_fallback "$name" "$cwd" "$cmd"; return $?
      fi
      if ! git -C "$crepo" worktree remove "$cwd" >>"$log" 2>&1; then
        echo "[crd-t3] WARNING: $name could not release provisioned worktree; headless fallback" >&2
        _crd_t3_fallback "$name" "$cwd" "$cmd"; return $?
      fi
      if ! git -C "$crepo" branch -D "$br" >>"$log" 2>&1; then
        if ! _crd_t3_provision "$crepo" "$rel" "$br" "$log"; then
          echo "[crd-t3] ERROR: $name could not restore worktree after failed branch release (see $log)" >&2
          return 1
        fi
        echo "[crd-t3] WARNING: $name could not release fresh branch $br; headless fallback" >&2
        _crd_t3_fallback "$name" "$cwd" "$cmd"; return $?
      fi
      if bash "$co/t3-lane-dispatch.sh" --name "$name" --project "$crepo" \
            --brief "$prompt" --base "origin/main" --branch "$br" --kind bg --json \
            >>"$log" 2>&1; then
        echo "[crd-t3] headed $name started on t3 (branch=$br)" >&2
        return 0
      fi
      echo "[crd-t3] WARNING: $name t3 launch failed; restoring worktree and falling back headless" >&2
      if ! _crd_t3_provision "$crepo" "$rel" "$br" "$log"; then
        echo "[crd-t3] ERROR: $name could not restore worktree for headless fallback (see $log)" >&2
        return 1
      fi
      _crd_t3_fallback "$name" "$cwd" "$cmd"; return $?
      ;;
    *)
      _crd_t3_fallback "$name" "$cwd" "$cmd"; return $?
      ;;
  esac
}

_crd_t3_fallback() {
  local _name="${1:-}" _cwd="${2:-}" _cmd="${3:-}"
  local _hook="${WT_REMOTE_DISPATCH_FN:-}"
  WT_REMOTE_DISPATCH_FN=""
  wt_spawn "$_name" "$_cwd" "$_cmd"
  local _rc=$?
  WT_REMOTE_DISPATCH_FN="$_hook"
  return "$_rc"
}
CRD_T3_HOOK
  printf '%s' "$script" | "$pybin" -c 'import base64,sys; sys.stdout.write(base64.b64encode(sys.stdin.buffer.read()).decode("ascii"))'
}

# _crd_parse_dispatch_result <attempt> <repo> <batch_str> <b64>
# Validate a remote attempt receipt and expose CRD_R_STAGE / CRD_R_RAN / CRD_R_EXIT /
# CRD_R_STARTED / CRD_R_DROPPED. Any inconsistent or malformed record fails closed (rc 1).
_crd_parse_dispatch_result() {
  local attempt="$1" repo="$2" batch="${3:-}" b64="${4:-}" pybin out rc
  CRD_R_ERR=""; CRD_R_STAGE=""; CRD_R_RAN=""; CRD_R_EXIT=""; CRD_R_STARTED=""; CRD_R_DROPPED=""
  pybin="$(_crd_py)" || { CRD_R_ERR="no-python"; return 1; }
  out="$("$pybin" - "$attempt" "$repo" "$batch" "$b64" <<'PYVAL'
import base64, json, re, sys
attempt, repo, batch_s, b64 = sys.argv[1:5]
expected = batch_s.split()
def fail(msg):
    print("err=" + msg)
    sys.exit(1)
try:
    raw = base64.b64decode(b64.encode("ascii"), validate=True)
    obj = json.loads(raw.decode("utf-8"))
except Exception:
    fail("bad-base64-or-json")
if not isinstance(obj, dict):
    fail("not-object")
if obj.get("version") != 1:
    fail("bad-version")
a = obj.get("attempt")
if (not isinstance(a, str) or a != attempt or not re.fullmatch(r"[A-Za-z0-9._-]+", a)
        or ".." in a):
    fail("bad-attempt")
if obj.get("repo") != repo:
    fail("bad-repo")
batch = obj.get("batch")
if not isinstance(batch, list) or any(not isinstance(v, str) for v in batch) or batch != expected:
    fail("bad-batch")
stage = obj.get("stage")
if stage not in ("pre-exec", "running", "final"):
    fail("bad-stage")
ran = obj.get("dm_ran")
if type(ran) is not int or ran not in (0, 1):
    fail("bad-dm-ran")
if obj.get("writer") not in ("wrapper", "dispatch-merge"):
    fail("bad-writer")
idx = {v: i for i, v in enumerate(batch)}
def id_list(name):
    v = obj.get(name, [])
    if (not isinstance(v, list) or any(not isinstance(x, str) for x in v)
            or len(v) != len(set(v)) or any(x not in idx for x in v)):
        fail("bad-" + name)
    if [idx[x] for x in v] != sorted(idx[x] for x in v):
        fail("unordered-" + name)
    return v
started = id_list("started")
dropped = id_list("dropped")
if set(started) & set(dropped):
    fail("overlap-started-dropped")
if stage == "pre-exec":
    if ran != 0 or started or dropped or "dm_exit" in obj:
        fail("bad-pre-exec")
elif stage == "running":
    if ran != 1 or dropped or "dm_exit" in obj:
        fail("bad-running")
else:
    ex = obj.get("dm_exit")
    if type(ex) is not int or ex < 0 or ex > 255:
        fail("bad-dm-exit")
    if ran == 0:
        if ex != 97 or started or dropped:
            fail("bad-preexec-final")
    else:
        if ex in (3, 72, 78) and started:
            fail("terminal-with-started")
print("stage=" + stage)
print("dm_ran=" + str(ran))
print("dm_exit=" + (str(obj["dm_exit"]) if "dm_exit" in obj else ""))
print("started=" + " ".join(started))
print("dropped=" + " ".join(dropped))
PYVAL
  )"; rc=$?
  if [ "$rc" -ne 0 ]; then
    CRD_R_ERR="$(printf '%s\n' "$out" | sed -n 's/^err=//p' | tail -1)"
    [ -n "$CRD_R_ERR" ] || CRD_R_ERR="validator-failed"
    return 1
  fi
  CRD_R_STAGE="$(printf '%s\n' "$out" | sed -n 's/^stage=//p' | tail -1)"
  CRD_R_RAN="$(printf '%s\n' "$out" | sed -n 's/^dm_ran=//p' | tail -1)"
  CRD_R_EXIT="$(printf '%s\n' "$out" | sed -n 's/^dm_exit=//p' | tail -1)"
  CRD_R_STARTED="$(printf '%s\n' "$out" | sed -n 's/^started=//p' | tail -1)"
  CRD_R_DROPPED="$(printf '%s\n' "$out" | sed -n 's/^dropped=//p' | tail -1)"
  return 0
}

_crd_publish_local_dispatched_ids() { # <local_o> <ids_str>
  local local_o="$1" ids="${2:-}" tmp
  mkdir -p "$local_o" 2>/dev/null || return 1
  tmp="$local_o/.dispatched-ids.tmp.$$"
  if [ -n "$ids" ]; then
    # shellcheck disable=SC2086
    printf '%s\n' $ids > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  else
    : > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  fi
  mv -f "$tmp" "$local_o/.dispatched-ids" 2>/dev/null || { rm -f "$tmp"; return 1; }
  return 0
}

_crd_reconcile_dispatch_final() { # <local_o> <local_repo> <ids...> — valid final dm_ran=1
  local local_o="$1" local_repo="$2" iss; shift 2
  case "$CRD_R_EXIT" in
    3|72|78)
      _crd_release_local_claims "$local_o" "$local_repo" "$@"
      _crd_drop_local_dispatched_rows "$local_o" "$@"
      rm -f "$local_o/.dispatched-ids" 2>/dev/null || true
      return "$CRD_R_EXIT" ;;
    0|1)
      _crd_publish_local_dispatched_ids "$local_o" "$CRD_R_STARTED" || true
      if [ -n "$CRD_R_DROPPED" ]; then
        # shellcheck disable=SC2086
        _crd_drop_local_dispatched_rows "$local_o" $CRD_R_DROPPED
        for iss in $CRD_R_DROPPED; do
          rm -f "$local_o/state/issueclaim-$iss" 2>/dev/null || true
        done
      fi
      return "$CRD_R_EXIT" ;;
    *)
      if [ -n "$CRD_R_STARTED" ]; then
        _crd_publish_local_dispatched_ids "$local_o" "$CRD_R_STARTED" || true
      fi
      case "$CRD_R_EXIT" in ''|*[!0-9]*) return 1 ;; esac
      [ "$CRD_R_EXIT" -ne 0 ] && return "$CRD_R_EXIT"
      return 1 ;;
  esac
}

_crd_receipt_query_script() { # <cell_o> <attempt>
  local cell_o="$1" attempt="$2"
  cat <<EOF_RQ
CELL_O='$cell_o'
ATTEMPT='$attempt'
python3 - "\$CELL_O/state/crd-dispatch-receipts/\$ATTEMPT.json" <<'PYRQ'
import base64, os, stat, sys
p = sys.argv[1]
try:
    fd = os.open(p, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_size > 262144:
        os.close(fd)
        print("CRD_RECEIPT_BAD=size-or-type")
        sys.exit(0)
    with os.fdopen(fd, "rb") as fh:
        data = fh.read()
except FileNotFoundError:
    print("CRD_RECEIPT_ABSENT=1")
    sys.exit(0)
except OSError:
    print("CRD_RECEIPT_BAD=read")
    sys.exit(0)
print("CRD_RECEIPT_B64=" + base64.b64encode(data).decode("ascii"))
PYRQ
exit 0
EOF_RQ
}

# _crd_recover_attempt_receipt <vid> <cell_o> <attempt> <slug> <batch_str>
# 0 = validated final globals set; 2 = timeout with latest valid non-final globals set;
# 1 = no valid receipt. Bounded by CRD_RECEIPT_TIMEOUT/CRD_RECEIPT_POLL/CRD_RECEIPT_CMD_TIMEOUT.
_crd_recover_attempt_receipt() {
  local vid="$1" cell_o="$2" attempt="$3" slug="$4" batch="$5"
  local timeout="${CRD_RECEIPT_TIMEOUT:-45}" poll="${CRD_RECEIPT_POLL:-2}" read_to="${CRD_RECEIPT_CMD_TIMEOUT:-10}"
  local now deadline last_stage="" last_ran="" last_exit="" last_started="" last_dropped="" found=0 rq out b64 sleep_for rem
  case "$timeout" in ''|*[!0-9]*) timeout=45 ;; *) if [ "${#timeout}" -le 9 ]; then timeout=$(( 10#$timeout )); else timeout=45; fi ;; esac
  case "$poll" in ''|*[!0-9]*) poll=2 ;; *) if [ "${#poll}" -le 9 ]; then poll=$(( 10#$poll )); else poll=2; fi ;; esac
  case "$read_to" in ''|*[!0-9]*) read_to=10 ;; *) if [ "${#read_to}" -le 9 ]; then read_to=$(( 10#$read_to )); else read_to=10; fi ;; esac
  [ "$read_to" -ge 1 ] || read_to=1
  rq="$(_crd_receipt_query_script "$cell_o" "$attempt")"
  now="$(_crd_now 2>/dev/null || date +%s)"
  case "$now" in ''|*[!0-9]*) now="$(date +%s)" ;; esac
  deadline=$(( now + timeout ))
  while :; do
    out="$(_crd_exec_b64 "$read_to" "$vid" "$rq" 2>/dev/null || true)"
    b64="$(printf '%s\n' "$out" | sed -n 's/^CRD_RECEIPT_B64=//p' | tail -1)"
    if [ -n "$b64" ] && _crd_parse_dispatch_result "$attempt" "$slug" "$batch" "$b64"; then
      if [ "$CRD_R_STAGE" = "final" ]; then
        return 0
      fi
      found=1; last_stage="$CRD_R_STAGE"; last_ran="$CRD_R_RAN"
      last_exit="$CRD_R_EXIT"; last_started="$CRD_R_STARTED"; last_dropped="$CRD_R_DROPPED"
    fi
    [ "$timeout" -le 0 ] && break
    now="$(_crd_now 2>/dev/null || date +%s)"
    case "$now" in ''|*[!0-9]*) now="$(date +%s)" ;; esac
    [ "$now" -ge "$deadline" ] && break
    [ "$poll" -le 0 ] && break
    sleep_for="$poll"; rem=$(( deadline - now ))
    [ "$sleep_for" -gt "$rem" ] && sleep_for="$rem"
    [ "$sleep_for" -gt 0 ] && sleep "$sleep_for" || break
  done
  if [ "$found" -eq 1 ]; then
    CRD_R_STAGE="$last_stage"; CRD_R_RAN="$last_ran"; CRD_R_EXIT="$last_exit"
    CRD_R_STARTED="$last_started"; CRD_R_DROPPED="$last_dropped"
    return 2
  fi
  return 1
}

# crd_dispatch_issues <local_repo> <slug> <issue_ids...>
# Dispatches an issue batch to the highest-ranked eligible cloud cell via `dispatch-merge.sh`.
# Decisions use a validated per-attempt receipt, not raw sentinel lines:
#   1. Validated final receipt with `dm_ran=0`, `dm_exit=97`, empty `started`/`dropped` (or an explicit
#      pre-exec error reply with no `CRD_DM_RAN=1`): positive pre-start refusal -> try next eligible
#      cell; if all refuse, fall back to local dispatch-merge.sh ONLY when the fallback predicate
#      returns 0, else release claims + drop Mac dispatched.txt rows + rc 1.
#   2. Validated final receipt with `dm_ran=1` and exit in {3, 72, 78}: STOP, run idempotent fenced
#      claim_issue_release_record on Mac for every batch ID, drop batch rows, return exact 3/72/78.
#   3. Validated final receipt with `dm_ran=1` and exit in {0, 1}: STOP, publish validated `started`
#      into .dispatched-ids (including a proven empty final), mirror ONLY validated `dropped` rows and
#      clean their Mac issueclaim-$ISS, return exact 0/1.
#   4. Missing/partial/corrupt reply: query the same cell by attempt ID within a bounded deadline.
#      Non-final progress with proven starts publishes those IDs only; ambiguity, unknown exits and
#      non-final empty states keep claims and dispatched.txt rows and never fail over (safe direction:
#      never duplicate a potentially live remote lane).
crd_dispatch_issues() {
  local local_repo="${1:-}" slug="${2:-}"; shift 2 2>/dev/null || return 1
  [ "$#" -gt 0 ] || return 0
  local local_o="${O:-$HOME/orchestrator}"
  local cell_root="${CRD_CELL_REPO_ROOT:-${CAP_CELL_REPO_ROOT:-/home/cmux}}"
  local cell_o="${CRD_CELL_O:-$cell_root/orchestrator}"
  local cell_repo pybin claims_b64 t3hook_b64 to_s ids_str="" iss _crd_surf_line _crd_surf_rc _crd_surf _crd_surf_reason
  local attempt reply_final done_ok prev b64 rec_rc preexec_explicit
  local bid lpc disk host vid label rscript out exec_rc
  local fb_fn="${CRD_ISSUE_LOCAL_FALLBACK_OK_FN:-${WT_LOCAL_FALLBACK_OK_FN:-}}"

  for iss in "$@"; do
    case "$iss" in ''|*[!0-9]*) continue ;; esac
    ids_str="${ids_str}${ids_str:+ }$iss"
  done
  [ -n "$ids_str" ] || return 0

  pybin="$(_crd_py)" || return 1
  attempt="$("$pybin" -c 'import uuid; print(uuid.uuid4().hex)' 2>/dev/null || true)"
  case "$attempt" in ''|*[!A-Za-z0-9._-]*|*..*) attempt="$(date +%s)-$$-${RANDOM:-0}" ;; esac
  t3hook_b64="$(_crd_t3_issue_hook_b64 "$pybin")" || t3hook_b64=""
  cell_repo="$(crd_cell_repo "$slug" "$local_repo")" || cell_repo=""
  to_s="${CRD_DISPATCH_TIMEOUT:-$(( 60 * $# + 60 ))}"

  # Pack Mac issueclaim-<ISS> files (forwarding CLAIM_COMMIT) for the batch.
  claims_b64="$("$pybin" - "$local_o/state" "$@" <<'PYCL'
import base64, json, os, sys
sdir = sys.argv[1]
out = {}
for iss in sys.argv[2:]:
    p = os.path.join(sdir, f"issueclaim-{iss}")
    if os.path.isfile(p):
        with open(p, "rb") as fh:
            out[iss] = base64.b64encode(fh.read()).decode("ascii")
sys.stdout.write(base64.b64encode(json.dumps(out, separators=(",", ":")).encode("utf-8")).decode("ascii"))
PYCL
)" || claims_b64="e30="

  if [ -n "$cell_repo" ] && crd_has_eligible_cell; then
    while read -r bid lpc disk host; do
      [ -n "${bid:-}" ] || continue
      vid="$(crd_vm_for_boxid "$bid" 2>/dev/null)" || continue
      label="$(crd_label_for_boxid "$bid" 2>/dev/null)" || label="$bid"
      _crd_surf_line="$(crd_resolve_surface "$vid" 1)"; _crd_surf_rc=$?
      if [ "$_crd_surf_rc" -ne 0 ]; then
        _crd_warn "issue batch surface=t3 unavailable on $label ($vid): trying next eligible cell"
        continue
      fi
      IFS="$(printf '\t')" read -r _crd_surf _crd_surf_reason <<<"$_crd_surf_line"

      IFS='' read -r -d '' rscript <<EOF_DM || true
CELL_ROOT='$cell_root'
CELL_O='$cell_o'
CELL_REPO='$cell_repo'
SLUG='$slug'
SURFACE='$_crd_surf'
T3HOOK_B64='$t3hook_b64'
CLAIMS_B64='$claims_b64'
IDS='$ids_str'
ATTEMPT='$attempt'

RECEIPT_DIR="\$CELL_O/state/crd-dispatch-receipts"
RECEIPT_FILE="\$RECEIPT_DIR/\$ATTEMPT.json"
DISPATCH_LOG="\$CELL_O/logs/dispatch-\$ATTEMPT.log"

mkdir -p "\$RECEIPT_DIR" 2>/dev/null && chmod 700 "\$RECEIPT_DIR" 2>/dev/null || { echo 'CRD_PREEXEC_ERR=no-receipt-dir'; exit 97; }
crd_receipt_write_simple() {
  local _stage="\${1:-pre-exec}" _ran="\${2:-0}" _ex="\${3:-}" _err="\${4:-}"
  python3 - "\$RECEIPT_FILE" "\$ATTEMPT" "\$SLUG" "\$IDS" "\$_stage" "\$_ran" "\$_ex" "\$_err" <<'PYW'
import json, os, sys, tempfile, time
path, attempt, repo, batch_s, stage, ran_s, exit_s, err = sys.argv[1:9]
d = {
    "version": 1, "attempt": attempt, "repo": repo, "batch": batch_s.split(),
    "stage": stage, "dm_ran": int(ran_s), "started": [], "dropped": [],
    "writer": "wrapper", "updated_at": int(time.time()),
}
if exit_s != "":
    d["dm_exit"] = int(exit_s)
if err != "":
    d["error"] = err
pod = os.path.dirname(path) or "."
try:
    if os.path.islink(path) or os.path.isdir(path):
        raise OSError("receipt path is symlink or directory")
    fd, tmp = tempfile.mkstemp(dir=pod, prefix=".receipt.", suffix=".tmp")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(d, fh, sort_keys=True)
            fh.write("\n")
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass
except OSError:
    sys.exit(1)
PYW
}
crd_receipt_pre_exec_refuse() {
  local _tok="\${1:-preexec-refused}"
  crd_receipt_write_simple final 0 97 "\$_tok" >/dev/null 2>&1 || true
  echo "CRD_PREEXEC_ERR=\$_tok"
  exit 97
}
crd_receipt_write_simple pre-exec 0 "" "" >/dev/null 2>&1 || { echo 'CRD_PREEXEC_ERR=receipt-init'; exit 97; }

[ -d "\$CELL_REPO" ] || crd_receipt_pre_exec_refuse no-cell-repo
[ -f "\$CELL_O/dispatch-merge.sh" ] || crd_receipt_pre_exec_refuse no-dispatch-merge
mkdir -p "\$CELL_O/state" "\$CELL_O/logs" 2>/dev/null || crd_receipt_pre_exec_refuse no-state-dir

python3 - "\$CELL_O" "\$CLAIMS_B64" \$IDS <<'PYSEED' || crd_receipt_pre_exec_refuse seed-failed
import base64, json, os, sys
cell_o, claims_b64 = sys.argv[1], sys.argv[2]
ids = sys.argv[3:]
sdir = os.path.join(cell_o, "state")
claims = json.loads(base64.b64decode(claims_b64).decode("utf-8"))
for iss, b64val in claims.items():
    p = os.path.join(sdir, f"issueclaim-{iss}")
    with open(p, "wb") as fh:
        fh.write(base64.b64decode(b64val))
df = os.path.join(cell_o, "dispatched.txt")
existing = set()
if os.path.isfile(df):
    with open(df, "r", encoding="utf-8") as fh:
        for ln in fh:
            tok = ln.strip().split()[0] if ln.strip() else ""
            if tok:
                existing.add(tok)
with open(df, "a", encoding="utf-8") as fh:
    for iss in ids:
        if iss not in existing:
            fh.write(f"{iss}\n")
PYSEED

rm -f "\$CELL_O/.dispatched-ids" 2>/dev/null || true
export HOME="\$CELL_ROOT"
export O="\$CELL_O"
export O_WORK="\$CELL_O"
export WT_DIR="\$CELL_O/state"
export WT_FORCE_TMUX=1
export WT_LOCAL_FALLBACK_OK_FN=""
if [ "\$SURFACE" = "t3" ]; then
  [ -n "\$T3HOOK_B64" ] || crd_receipt_pre_exec_refuse t3-hook-missing
  python3 - "\$CELL_O/state/.crd-t3-hook.sh" "\$T3HOOK_B64" <<'PYHOOK' || crd_receipt_pre_exec_refuse t3-hook
import base64, os, sys
path, b64 = sys.argv[1], sys.argv[2]
tmp = path + ".tmp.%d" % os.getpid()
with open(tmp, "wb") as fh:
    fh.write(base64.b64decode(b64))
os.replace(tmp, path)
PYHOOK
  . "\$CELL_O/state/.crd-t3-hook.sh" || crd_receipt_pre_exec_refuse t3-hook-source
  export -f crd_issue_t3_spawn _crd_t3_fallback _crd_t3_provision
  export WT_REMOTE_DISPATCH_FN="crd_issue_t3_spawn"
  export CRD_T3_CELL_O="\$CELL_O" CRD_T3_CELL_REPO="\$CELL_REPO" CRD_T3_SLUG="\$SLUG"
else
  export WT_REMOTE_DISPATCH_FN=""
fi

crd_receipt_write_simple running 1 "" "" >/dev/null 2>&1 || crd_receipt_pre_exec_refuse receipt-running
echo 'CRD_DM_RAN=1'
export DM_RECEIPT_FILE="\$RECEIPT_FILE" DM_RECEIPT_ATTEMPT="\$ATTEMPT" DM_RECEIPT_BATCH="\$IDS"
_dm_rc=0
# shellcheck disable=SC2086
bash "\$CELL_O/dispatch-merge.sh" "\$CELL_REPO" "\$SLUG" \$IDS </dev/null >> "\$DISPATCH_LOG" 2>&1 || _dm_rc=\$?
cat "\$DISPATCH_LOG" 2>/dev/null || true
echo "CRD_DM_EXIT=\$_dm_rc"

if [ -f "\$CELL_O/.dispatched-ids" ]; then
  echo 'CRD_DM_IDS_PRESENT=1'
  _ib64="\$(python3 -c 'import base64,sys; sys.stdout.write(base64.b64encode(open(sys.argv[1],"rb").read()).decode("ascii"))' "\$CELL_O/.dispatched-ids" 2>/dev/null || true)"
  echo "CRD_DM_IDS_B64=\$_ib64"
fi

_dropped="\$(python3 - "\$CELL_O/dispatched.txt" \$IDS <<'PYDR'
import os, sys
df = sys.argv[1]
ids = sys.argv[2:]
present = set()
if os.path.isfile(df):
    with open(df, "r", encoding="utf-8") as fh:
        for ln in fh:
            tok = ln.strip().split()[0] if ln.strip() else ""
            if tok:
                present.add(tok)
print(" ".join(i for i in ids if i not in present))
PYDR
)"
echo "CRD_DM_DROPPED=\$_dropped"
_frc=0
python3 - "\$RECEIPT_FILE" "\$ATTEMPT" "\$SLUG" "\$IDS" "\$_dm_rc" "\$CELL_O/.dispatched-ids" "\$_dropped" <<'PYFINAL' || _frc=\$?
import json, os, sys, tempfile, time
path, attempt, repo, batch_s, rc_s, ids_file, dropped_s = sys.argv[1:8]
batch = batch_s.split()
idx = {v: i for i, v in enumerate(batch)}
def clean(seq):
    out = []
    for v in seq:
        if isinstance(v, str) and v in idx and v not in out:
            out.append(v)
    out.sort(key=lambda v: idx[v])
    return out
existing = None
try:
    with open(path, "r", encoding="utf-8") as fh:
        existing = json.load(fh)
except Exception:
    existing = None
started = []
if (isinstance(existing, dict) and existing.get("attempt") == attempt and
        existing.get("repo") == repo and existing.get("batch") == batch and
        existing.get("writer") == "dispatch-merge"):
    raw_started = existing.get("started", [])
    if isinstance(raw_started, list):
        started = clean(raw_started)
else:
    try:
        with open(ids_file, "r", encoding="utf-8", errors="replace") as fh:
            started = clean(fh.read().split())
    except OSError:
        started = []
dropped = clean(dropped_s.split())
d = {
    "version": 1, "attempt": attempt, "repo": repo, "batch": batch,
    "stage": "final", "dm_ran": 1, "dm_exit": int(rc_s),
    "started": started, "dropped": dropped, "writer": "wrapper",
    "updated_at": int(time.time()),
}
pod = os.path.dirname(path) or "."
try:
    if os.path.islink(path) or os.path.isdir(path):
        raise OSError("receipt path is symlink or directory")
    fd, tmp = tempfile.mkstemp(dir=pod, prefix=".receipt.", suffix=".tmp")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(d, fh, sort_keys=True)
            fh.write("\n")
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass
except OSError:
    sys.exit(1)
PYFINAL
if [ "\$_frc" -eq 0 ] && [ -f "\$RECEIPT_FILE" ]; then
  _rb64="\$(python3 -c 'import base64,sys; sys.stdout.write(base64.b64encode(open(sys.argv[1],"rb").read()).decode("ascii"))' "\$RECEIPT_FILE" 2>/dev/null || true)"
  if [ -n "\$_rb64" ]; then
    echo "CRD_DM_RESULT_B64=\$_rb64"
    echo 'CRD_DM_DONE=1'
  fi
fi
exit 0
EOF_DM
      out="$(_crd_exec_b64 "$to_s" "$vid" "$rscript" 2>&1)"; exec_rc=$?
      # Relay non-sentinel diagnostic lines for the controller log.
      printf '%s\n' "$out" | grep -vE '^(CRD_DM_RAN=|CRD_DM_EXIT=|CRD_DM_IDS_PRESENT=|CRD_DM_IDS_B64=|CRD_DM_DROPPED=|CRD_DM_RESULT_B64=|CRD_DM_DONE=|CRD_RECEIPT_)' || true

      preexec_explicit=0
      if ! grep -qx 'CRD_DM_RAN=1' <<<"$out" \
         && grep -q '^CRD_PREEXEC_ERR=' <<<"$out"; then
        preexec_explicit=1
      fi

      # A complete reply must end in the confirmation marker preceded by its base64 result.
      reply_final=0
      done_ok=0
      b64=""
      if [ "$(printf '%s\n' "$out" | sed '/^$/d' | tail -1)" = "CRD_DM_DONE=1" ]; then
        done_ok=1
        prev="$(printf '%s\n' "$out" | sed '/^$/d' | tail -2 | head -1)"
        case "$prev" in CRD_DM_RESULT_B64=*) b64="${prev#CRD_DM_RESULT_B64=}" ;; esac
      fi
      if [ "$done_ok" -eq 1 ] && [ -n "$b64" ] \
         && _crd_parse_dispatch_result "$attempt" "$slug" "$ids_str" "$b64" \
         && [ "$CRD_R_STAGE" = "final" ]; then
        reply_final=1
      fi
      if [ "$reply_final" -eq 1 ]; then
        if [ "$CRD_R_RAN" = "0" ]; then
          _crd_warn "remote issue dispatch on $label ($vid) positively refused before dispatch-merge started (error receipt); trying next eligible cell"
          continue
        fi
        _crd_reconcile_dispatch_final "$local_o" "$local_repo" "$@"
        return $?
      fi

      # Missing/partial/corrupt reply: query only this attempt on the same cell, bounded.
      rec_rc=0
      _crd_recover_attempt_receipt "$vid" "$cell_o" "$attempt" "$slug" "$ids_str" || rec_rc=$?
      if [ "$rec_rc" -eq 0 ]; then
        if [ "$CRD_R_RAN" = "0" ]; then
          _crd_warn "remote issue dispatch on $label ($vid) positively refused before dispatch-merge started (recovered receipt); trying next eligible cell"
          continue
        fi
        _crd_reconcile_dispatch_final "$local_o" "$local_repo" "$@"
        return $?
      fi
      if [ "$rec_rc" -eq 2 ]; then
        if [ "$CRD_R_STAGE" = "pre-exec" ] && [ "$preexec_explicit" -eq 1 ]; then
          _crd_warn "remote issue dispatch pre-exec refused on $label ($vid, rc=$exec_rc): $(printf '%s\n' "$out" | sed -n 's/^CRD_PREEXEC_ERR=//p' | tail -1) — trying next eligible cell"
          continue
        fi
        if [ "$CRD_R_STAGE" = "running" ] && [ -n "$CRD_R_STARTED" ]; then
          _crd_publish_local_dispatched_ids "$local_o" "$CRD_R_STARTED" || true
          _crd_warn "remote issue dispatch on $label ($vid) has only a non-final receipt (stage=$CRD_R_STAGE, started=$CRD_R_STARTED, exec_rc=$exec_rc) — recorded proven starts and keeping claims/dispatched.txt rows; no retry"
        else
          _crd_warn "remote issue dispatch on $label ($vid) has only a non-final receipt (stage=$CRD_R_STAGE, exec_rc=$exec_rc) — keeping claims and dispatched.txt rows to prevent duplicate lanes; no retry"
        fi
        [ "$exec_rc" -ne 0 ] && return "$exec_rc"
        return 1
      fi
      if [ "$preexec_explicit" -eq 1 ]; then
        _crd_warn "remote issue dispatch pre-exec refused on $label ($vid, rc=$exec_rc): $(printf '%s\n' "$out" | sed -n 's/^CRD_PREEXEC_ERR=//p' | tail -1) — trying next eligible cell"
        continue
      fi
      _crd_warn "remote issue dispatch on $label ($vid) has no validated receipt (exec_rc=$exec_rc) — keeping claims and dispatched.txt rows to prevent duplicate lanes; no failover"
      [ "$exec_rc" -ne 0 ] && return "$exec_rc"
      return 1
    done <<EOF_DMCELLS
$CAP_ELIGIBLE_CELLS
EOF_DMCELLS
  fi

  # Every eligible cell failed BEFORE starting dispatch-merge.sh (Outcome 1 exhausted).
  # Allow local fallback ONLY when the explicit local fallback predicate succeeds.
  if [ -n "$fb_fn" ] && declare -f "$fb_fn" >/dev/null 2>&1 && "$fb_fn"; then
    _crd_warn "all cloud cells unavailable before issue dispatch; falling back to local dispatch-merge.sh"
    bash "${O_WORK:-$local_o}/dispatch-merge.sh" "$local_repo" "$slug" "$@"
    return $?
  fi

  # Fail-closed: both all cloud cells and local Mac are unavailable — release claims & drop Mac rows.
  _crd_warn "REFUSED issue batch ($ids_str): all cloud cells failed pre-exec and local Mac fallback is ineligible — releasing claims and dropping dispatched rows"
  _crd_release_local_claims "$local_o" "$local_repo" "$@"
  _crd_drop_local_dispatched_rows "$local_o" "$@"
  rm -f "$local_o/.dispatched-ids" 2>/dev/null || true
  return 1
}

_crd_cli_usage() {
  cat <<'EOF'
usage:
  cell-remote-dispatch.sh [--surface auto|headless|t3] resolve-surface --vm <vm_id> [--t3-capable 0|1] [--json]
  cell-remote-dispatch.sh [--surface auto|headless|t3] dispatch-lane --vm <vm_id> --box <box> --name <name>
                          --brief <path> --repo <owner/repo> --branch <br> [--base <ref>] [--kind bg|prfix] [--json]

Default surface is auto: headed T3 when the cell's t3-lane-dispatch.sh --probe --json is eligible,
else headless with an explicit logged reason. `headless` skips the probe; `t3` fails closed when
unavailable. Sourcing this file has no side effects (library functions only).
EOF
}

_crd_cli_main() {
  local cmd="" vm="" box="" name="" brief="" repo="" branch="" base="" kind="bg"
  local t3_capable=1 as_json=0 line out rc
  if ! declare -f cap_bounded >/dev/null 2>&1; then
    local _crd_cap
    _crd_cap="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)/capacity.sh"
    if [ -f "$_crd_cap" ]; then
      # shellcheck source=/dev/null
      . "$_crd_cap" 2>/dev/null || true
    fi
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --surface)
        [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }
        CRD_SURFACE="$2"; shift 2 ;;
      --json) as_json=1; shift ;;
      -h|--help) _crd_cli_usage; return 0 ;;
      resolve-surface|dispatch-lane)
        [ -z "$cmd" ] || { _crd_cli_usage >&2; return 2; }
        cmd="$1"; shift ;;
      --vm) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; vm="$2"; shift 2 ;;
      --box) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; box="$2"; shift 2 ;;
      --name) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; name="$2"; shift 2 ;;
      --brief) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; brief="$2"; shift 2 ;;
      --repo) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; repo="$2"; shift 2 ;;
      --branch) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; branch="$2"; shift 2 ;;
      --base) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; base="$2"; shift 2 ;;
      --kind) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; kind="$2"; shift 2 ;;
      --t3-capable) [ $# -ge 2 ] || { _crd_cli_usage >&2; return 2; }; t3_capable="$2"; shift 2 ;;
      *) printf 'cell-remote-dispatch: unknown argument: %s\n' "$1" >&2; _crd_cli_usage >&2; return 2 ;;
    esac
  done
  _crd_valid_surface "$CRD_SURFACE" || { _crd_warn "surface=$CRD_SURFACE invalid (auto|headless|t3)"; return 2; }
  case "$cmd" in
    resolve-surface)
      [ -n "$vm" ] || { _crd_cli_usage >&2; return 2; }
      line="$(crd_resolve_surface "$vm" "$t3_capable")"; rc=$?
      if [ "$as_json" = "1" ]; then
        local _surf="${line%%	*}" _reas="${line#*	}"
        "$(_crd_py)" -c 'import json,sys; print(json.dumps({"surface":sys.argv[1],"reason":sys.argv[2]},sort_keys=True))' "$_surf" "$_reas"
      else
        printf 'surface=%s reason=%s\n' "${line%%	*}" "${line#*	}"
      fi
      return "$rc" ;;
    dispatch-lane)
      [ -n "$vm" ] || { _crd_cli_usage >&2; return 2; }
      crd_dispatch_lane "$vm" "$box" "$name" "$brief" "$repo" "$branch" "$base" "$kind"
      return $? ;;
    *)
      _crd_cli_usage >&2; return 2 ;;
  esac
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  _crd_cli_main "$@"
  exit $?
fi
