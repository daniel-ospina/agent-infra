#!/usr/bin/env bash
# t3-lane-dispatch.sh — launch, inspect, and message headed T3 Code lanes on a cell
# (daniel-ospina/agent-infra#4952).
#
# Zero-peer-link design: Mac orchestrators reach cloud cells outbound over `cmux vm exec`
# and invoke this launcher locally on the cell. The cell's own T3 server hosts the thread
# and surfaces it to Daniel's T3 Code desktop/mobile over T3 Connect — with zero access from
# any cloud cell back to the Mac.
#
# Uses ONLY documented T3 CLI commands:
#   t3 status --json · t3 connect status --json · t3 thread list · t3 thread start ·
#   t3 thread show · t3 thread send
#
# Bash 3.2 and macOS/Linux portable. Declares NO refusal constants (reuses spawn-gate.sh).
set -u

_T3LD_TMP=""
_T3LD_CLAIM_HELD=0
_T3LD_CLAIM_KEY=""
_T3LD_CLAIM_OWNER=""
_T3LD_CLAIM_COMMIT=""
_t3ld_cleanup() {
  if [ "${_T3LD_CLAIM_HELD:-0}" = "1" ] && declare -f claim_key_release >/dev/null 2>&1; then
    claim_key_release "${_T3LD_CLAIM_KEY:-}" "${_T3LD_CLAIM_COMMIT:-}" "${_T3LD_CLAIM_OWNER:-}" >/dev/null 2>&1 || true
    _T3LD_CLAIM_HELD=0
  fi
  if [ -n "${_T3LD_TMP:-}" ] && [ -d "$_T3LD_TMP" ]; then
    rm -rf "$_T3LD_TMP" 2>/dev/null || true
  fi
}
trap _t3ld_cleanup EXIT

_t3ld_mktmp() {
  if [ -z "${_T3LD_TMP:-}" ]; then
    _T3LD_TMP="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/t3ld.XXXXXX")" || return 1
  fi
}

_t3ld_realpath_dir() { # <path> -> physical absolute path without `cd -` trap
  local _p="${1:-}"
  [ -n "$_p" ] || return 1
  case "$_p" in
    /*) ;;
    *)  _p="./$_p" ;;
  esac
  CDPATH= cd -P -- "$_p" 2>/dev/null && pwd -P
}

_T3LD_SELF="${BASH_SOURCE[0]:-$0}"
_T3LD_SELF_DIR="$(dirname -- "$_T3LD_SELF" 2>/dev/null)" || _T3LD_SELF_DIR=""
_T3LD_HARNESS="$(_t3ld_realpath_dir "$_T3LD_SELF_DIR")" || _T3LD_HARNESS=""

# The addressable cell identity an owner-question receipt should carry as origin_host (#4994).
# Prefers the operator override (ORCH_QUESTION_RECEIPT_HOST / ORCH_HOST_NAME) then hostname -s;
# generic shared hostnames are NOT addressable from the Mac and return empty.
_t3ld_owner_question_host() {
  local _h="${ORCH_QUESTION_RECEIPT_HOST:-${ORCH_HOST_NAME:-}}"
  if [ -z "$_h" ]; then
    _h="$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf '')"
  fi
  case "$_h" in ''|cmux|localhost|localhost.*|unknown|host|box) _h="" ;; esac
  printf '%s' "$_h"
}

_t3ld_env() {
  local _os _uid
  _os="$(uname -s 2>/dev/null || printf '')"
  if [ "$_os" = "Linux" ]; then
    _uid="$(id -u 2>/dev/null || printf '')"
    if [ -n "$_uid" ] && [ -d "/run/user/$_uid" ]; then
      if [ -z "${XDG_RUNTIME_DIR:-}" ]; then
        XDG_RUNTIME_DIR="/run/user/$_uid"
        export XDG_RUNTIME_DIR
      fi
      if [ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ] && [ -S "/run/user/$_uid/bus" ]; then
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$_uid/bus"
        export DBUS_SESSION_BUS_ADDRESS
      fi
    fi
  fi
}

_t3ld_find_t3() {
  local _bin=""
  _bin="$(command -v t3 2>/dev/null || true)"
  if [ -n "$_bin" ] && [ -f "$_bin" ] && [ -x "$_bin" ]; then
    printf '%s\n' "$_bin"
    return 0
  fi
  for _bin in "${HOME:-}/.local/bin/t3" "/opt/homebrew/bin/t3" "/usr/local/bin/t3"; do
    if [ -n "$_bin" ] && [ -f "$_bin" ] && [ -x "$_bin" ]; then
      printf '%s\n' "$_bin"
      return 0
    fi
  done
  return 1
}

_t3ld_find_tailscale() {
  local _bin=""
  _bin="$(command -v tailscale 2>/dev/null || true)"
  if [ -n "$_bin" ] && [ -f "$_bin" ] && [ -x "$_bin" ]; then
    printf '%s\n' "$_bin"
    return 0
  fi
  for _bin in "/usr/bin/tailscale" "/usr/local/bin/tailscale" "/opt/homebrew/bin/tailscale" "/Applications/Tailscale.app/Contents/MacOS/Tailscale"; do
    if [ -n "$_bin" ] && [ -f "$_bin" ] && [ -x "$_bin" ]; then
      printf '%s\n' "$_bin"
      return 0
    fi
  done
  return 1
}

_t3ld_find_codex() {
  local _bin=""
  if [ -n "${T3_LANE_CODEX_BIN+x}" ]; then
    if [ -n "$T3_LANE_CODEX_BIN" ] && [ -f "$T3_LANE_CODEX_BIN" ] && [ -x "$T3_LANE_CODEX_BIN" ]; then
      printf '%s\n' "$T3_LANE_CODEX_BIN"
      return 0
    fi
    return 1
  fi
  _bin="$(command -v codex 2>/dev/null || true)"
  if [ -n "$_bin" ] && [ -f "$_bin" ] && [ -x "$_bin" ]; then
    printf '%s\n' "$_bin"
    return 0
  fi
  for _bin in "${HOME:-}/.local/bin/codex" "/usr/local/bin/codex" "/opt/homebrew/bin/codex"; do
    if [ -n "$_bin" ] && [ -f "$_bin" ] && [ -x "$_bin" ]; then
      printf '%s\n' "$_bin"
      return 0
    fi
  done
  return 1
}

_t3ld_canon_provider() {
  case "${1:-}" in
    deepseek) printf 'pi\n' ;;
    *) printf '%s\n' "${1:-}" ;;
  esac
}

_t3ld_default_model() { # <explicit_provider> <resolved_provider> -> stdout model
  local _ep="$1" _rp="$2" _own="${T3_LANE_PROVIDER:-}" _target=""
  if [ -n "${MODEL:-}" ]; then
    printf '%s\n' "$MODEL"
    return 0
  fi
  if [ -n "${T3_LANE_MODEL:-}" ]; then
    if [ -z "$_own" ]; then
      printf '%s\n' "$T3_LANE_MODEL"
      return 0
    fi
    _target="${_ep:-$_rp}"
    if [ "$(_t3ld_canon_provider "$_target")" = "$(_t3ld_canon_provider "$_own")" ]; then
      printf '%s\n' "$T3_LANE_MODEL"
      return 0
    fi
  fi
  if [ "$_rp" = "codex" ]; then
    printf '%s\n' "gpt-6.2-sol"
  else
    printf '%s\n' "${PI_LANE_MODEL:-deepseek/deepseek-flash}"
  fi
}

_t3ld_resolve_file() { # <basename> <o>
  local _name="$1" _o="$2" _cand
  for _cand in "$_o/$_name" "$_T3LD_HARNESS/$_name" \
               "${AGENT_INFRA_PATH:-}/scripts/orchestrator-harness/$_name" \
               "${HOME:-}/.pi/agent/scripts/$_name"; do
    if [ -n "$_cand" ] && [ -f "$_cand" ]; then
      printf '%s\n' "$_cand"
      return 0
    fi
  done
  return 1
}

_t3ld_valid_name() {
  local _v="${1:-}"
  case "$_v" in ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 1 ;; esac
  case "$_v" in [!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789]*) return 1 ;; esac
  [ "${#_v}" -le 96 ]
}

_t3ld_valid_kind() {
  case "${1:-}" in bg|prfix) return 0 ;; *) return 1 ;; esac
}

_t3ld_valid_provider() {
  local _v="${1:-}"
  case "$_v" in ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]*) return 1 ;; esac
  case "$_v" in [!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789]*) return 1 ;; esac
  [ "${#_v}" -le 64 ]
}

_t3ld_valid_model() {
  local _v="${1:-}"
  case "$_v" in ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:/-]*) return 1 ;; esac
  case "$_v" in [!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789]*) return 1 ;; esac
  [ "${#_v}" -le 128 ]
}

_t3ld_valid_thread_id() {
  local _v="${1:-}"
  case "$_v" in ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-]*) return 1 ;; esac
  case "$_v" in [!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789]*) return 1 ;; esac
  [ "${#_v}" -le 200 ]
}

_t3ld_valid_claim_key() {
  local _v="${1:-}" _rest=""
  case "$_v" in
    issue-*|pr-*)
      _rest="${_v#*-}"
      case "$_rest" in ''|*[!0123456789]*|0?*) return 1 ;; esac
      [ "${#_rest}" -le 12 ] ;;
    *) return 1 ;;
  esac
}

_t3ld_valid_ref() {
  local _b="${1:-}" _check=""
  case "$_b" in ''|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-]*) return 1 ;; esac
  case "$_b" in [!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789]*) return 1 ;; esac
  [ "${#_b}" -le 200 ] || return 1
  case "$_b" in *..*|*//*|*/.lock|*.lock|*'@{'*|*/) return 1 ;; esac
  case "$_b" in
    origin/*)
      _check="${_b#origin/}"
      [ -n "$_check" ] || return 1
      git check-ref-format "refs/remotes/$_b" >/dev/null 2>&1
      ;;
    *)
      git check-ref-format "refs/heads/$_b" >/dev/null 2>&1
      ;;
  esac
}

_t3ld_valid_branch() {
  local _b="${1:-}"
  case "$_b" in origin/*) return 1 ;; esac
  _t3ld_valid_ref "$_b"
}

_t3ld_normalize_model() { # sets T3_PROVIDER T3_MODEL from <provider> <model>
  local _p="$1" _m="$2"
  case "$_p" in
    deepseek)
      T3_PROVIDER="pi"
      case "$_m" in
        */*) T3_MODEL="$_m" ;;
        *)   T3_MODEL="deepseek/$_m" ;;
      esac
      ;;
    pi)
      T3_PROVIDER="pi"
      case "$_m" in
        */*) T3_MODEL="$_m" ;;
        *)   T3_MODEL="deepseek/$_m" ;;
      esac
      ;;
    *)
      T3_PROVIDER="$_p"
      T3_MODEL="$_m"
      ;;
  esac
}

_t3ld_run_probe() { # <provider> -> prints JSON object; sets rc 0 (eligible) or 78 (ineligible)
  local _prov="${1:-pi}" _t3_bin="" _t3_home _t3_ver="" _allow_unconn="${T3_LANE_ALLOW_UNCONNECTED:-0}"
  local _status_file="" _connect_file="" _ts_bin="" _ts_status_file="" _ts_serve_file="" _out="" _rc=0 _codex_bin=""
  _t3ld_env
  _t3_home="${T3CODE_HOME:-${HOME:-}/.t3}"
  if ! _t3_bin="$(_t3ld_find_t3)"; then
    python3 - "$_prov" <<'PY'
import json, sys
print(json.dumps({
    "eligible": False,
    "reason": "t3 CLI binary not found on PATH or in ~/.local/bin",
    "provider_quota_ok": None, "codex_used_pct": None, "codex_plan_type": None, "codex_resets_at": None,
    "t3_version": "",
    "environment_id": "",
    "connect_reachable": False,
    "tailscale_serve_reachable": False,
    "tailscale_serve_url": "",
    "lan_enabled": False,
    "provider": sys.argv[1],
    "provider_enabled": False,
    "provider_auth_ok": False,
}, sort_keys=True))
PY
    return 78
  fi

  local _ptmp=""
  _ptmp="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/t3ld.XXXXXX")" || {
    python3 - "$_prov" <<'PY'
import json, sys
print(json.dumps({
    "eligible": False,
    "reason": "failed to create temp directory for probe",
    "provider_quota_ok": None, "codex_used_pct": None, "codex_plan_type": None, "codex_resets_at": None,
    "t3_version": "",
    "environment_id": "",
    "connect_reachable": False,
    "tailscale_serve_reachable": False,
    "tailscale_serve_url": "",
    "lan_enabled": False,
    "provider": sys.argv[1],
    "provider_enabled": False,
    "provider_auth_ok": False,
}, sort_keys=True))
PY
    return 78
  }
  _status_file="$_ptmp/status.json"
  _connect_file="$_ptmp/connect.json"
  _ts_status_file="$_ptmp/ts-status.json"
  _ts_serve_file="$_ptmp/ts-serve.json"

  _t3_ver="$("$_t3_bin" --version 2>/dev/null || printf '')"
  "$_t3_bin" status --json > "$_status_file" 2>/dev/null || : > "$_status_file"
  "$_t3_bin" connect status --json > "$_connect_file" 2>/dev/null || : > "$_connect_file"
  if _ts_bin="$(_t3ld_find_tailscale)"; then
    "$_ts_bin" status --json > "$_ts_status_file" 2>/dev/null || : > "$_ts_status_file"
    "$_ts_bin" serve status --json > "$_ts_serve_file" 2>/dev/null || : > "$_ts_serve_file"
  else
    : > "$_ts_status_file"
    : > "$_ts_serve_file"
  fi

  _codex_bin=""
  if [ "$_prov" = "codex" ]; then
    _codex_bin="$(_t3ld_find_codex 2>/dev/null || printf '')"
  fi

  local _quota_home _quota_helper="$_T3LD_HARNESS/../../tools/fleet/codex_rate_limit.py"
  for _quota_home in "${CELL_HOME:-}" "${HOME:-}"; do
    [ -f "$_quota_helper" ] && break
    [ -n "$_quota_home" ] && _quota_helper="$_quota_home/.pi/agent/scripts/fleet/codex_rate_limit.py"
  done
  _out="$(python3 - "$_prov" "$_t3_home" "$_t3_ver" "$_allow_unconn" "$_status_file" "$_connect_file" "$_ts_status_file" "$_ts_serve_file" "$_codex_bin" "$_quota_helper" <<'PY'
import json, os, subprocess, sys, urllib.parse

prov, t3_home, t3_ver, allow_unconn, status_path, connect_path, ts_status_path, ts_serve_path, codex_bin = sys.argv[1:10]

def parse_obj_file(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            raw = fh.read().strip()
    except OSError:
        return None
    if not raw:
        return None
    idx = raw.find("{")
    if idx < 0:
        return None
    try:
        obj, _ = json.JSONDecoder().raw_decode(raw, idx)
        return obj if isinstance(obj, dict) else None
    except ValueError:
        return None

status = parse_obj_file(status_path)
connect = parse_obj_file(connect_path)
ts_status = parse_obj_file(ts_status_path)
ts_serve = parse_obj_file(ts_serve_path)

env_id = ""
env_id_path = os.path.join(t3_home, "userdata", "environment-id")
try:
    with open(env_id_path, "r", encoding="utf-8") as fh:
        env_id = fh.read().strip()
except OSError:
    env_id = ""

runtime = parse_obj_file(os.path.join(t3_home, "userdata", "server-runtime.json"))
raw_port = runtime.get("port") if isinstance(runtime, dict) else None
if isinstance(raw_port, int) and not isinstance(raw_port, bool) and 1 <= raw_port <= 65535:
    t3_port = raw_port
else:
    t3_port = None

svc_obj = status.get("service") if isinstance(status, dict) else None
lan_obj = status.get("lan") if isinstance(status, dict) else None
reach_obj = connect.get("reachability") if isinstance(connect, dict) else None

service_installed = bool(isinstance(svc_obj, dict) and svc_obj.get("installed"))
lan_enabled = bool(isinstance(lan_obj, dict) and lan_obj.get("enabled"))
connect_reachable = bool(isinstance(reach_obj, dict) and reach_obj.get("status") == "reachable")

ts_self = ts_status.get("Self") if isinstance(ts_status, dict) else None
ts_online = bool(
    isinstance(ts_status, dict)
    and ts_status.get("BackendState") == "Running"
    and isinstance(ts_self, dict)
    and ts_self.get("Online") is True
)
tailscale_serve_reachable = False
tailscale_serve_url = ""
if ts_online and t3_port is not None and isinstance(ts_serve, dict):
    tcp_map = ts_serve.get("TCP")
    web_map = ts_serve.get("Web")
    if isinstance(tcp_map, dict) and isinstance(web_map, dict):
        for host_port in sorted(web_map.keys()):
            if not isinstance(host_port, str) or ":" not in host_port:
                continue
            entry = web_map.get(host_port)
            if not isinstance(entry, dict):
                continue
            host, port_str = host_port.rsplit(":", 1)
            if not host or not port_str.isdigit():
                continue
            tcp_entry = tcp_map.get(port_str)
            if not isinstance(tcp_entry, dict) or tcp_entry.get("HTTPS") is not True:
                continue
            handlers = entry.get("Handlers")
            root_h = handlers.get("/") if isinstance(handlers, dict) else None
            proxy = root_h.get("Proxy") if isinstance(root_h, dict) else None
            if not isinstance(proxy, str):
                continue
            u = urllib.parse.urlparse(proxy)
            try:
                proxy_port = u.port
            except ValueError:
                continue
            if (
                u.scheme in ("http", "https")
                and (u.hostname or "").lower() in ("127.0.0.1", "localhost", "::1")
                and proxy_port == t3_port
            ):
                tailscale_serve_reachable = True
                tailscale_serve_url = (
                    ("https://%s" % host) if port_str == "443" else ("https://%s:%s" % (host, port_str))
                )
                break

settings_path = os.path.join(t3_home, "userdata", "settings.json")
settings = None
try:
    with open(settings_path, "r", encoding="utf-8") as fh:
        parsed = json.load(fh)
        if isinstance(parsed, dict):
            settings = parsed
except (OSError, ValueError):
    settings = None

inst_map = (settings or {}).get("providerInstances")
inst_cfg = inst_map.get(prov) if isinstance(inst_map, dict) else None
if prov == "pi":
    provider_enabled = bool(isinstance(inst_cfg, dict) and inst_cfg.get("enabled") is True)
elif isinstance(inst_cfg, dict) and "enabled" in inst_cfg:
    provider_enabled = bool(inst_cfg.get("enabled") is True)
else:
    provider_enabled = True

reasons = []
if not t3_ver:
    reasons.append("t3 --version returned empty output")
if allow_unconn != "1":
    if status is None:
        reasons.append("t3 status --json unavailable")
    elif not service_installed:
        reasons.append("t3 background service is not installed")
    if not connect_reachable and not lan_enabled and not tailscale_serve_reachable:
        reasons.append("T3 Connect is not reachable, Tailscale Serve is not active, and LAN access is disabled")
if not provider_enabled:
    reasons.append("provider '%s' is not enabled in %s" % (prov, settings_path))

quota = {}
provider_auth_ok = True
if prov == "codex":
    if not codex_bin:
        provider_auth_ok = False
        reasons.append("codex CLI binary not found on PATH or in ~/.local/bin")
    elif os.environ.get("CODEX_API_KEY", "").strip():
        provider_auth_ok = True
    else:
        try:
            proc = subprocess.run(
                [codex_bin, "login", "status"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=5,
            )
            if proc.returncode != 0:
                provider_auth_ok = False
                reasons.append("codex CLI is not logged in (run: codex login --device-auth)")
        except (OSError, subprocess.TimeoutExpired):
            provider_auth_ok = False
            reasons.append("codex login status failed or timed out")
        helper = sys.argv[10]
        key_prefixes = (b"API key configured", b"Logged in using an API key",
                        b"Logged in using API key", b"Logged in using Amazon Bedrock")
        stored_key = provider_auth_ok and any(
            line.startswith(key_prefixes) for line in (proc.stdout + b"\n" + proc.stderr).splitlines())
        if provider_auth_ok and not stored_key and os.path.isfile(helper):
            try:
                output = subprocess.check_output(
                    [sys.executable, helper, "sync"], env=dict(os.environ, CODEX_BIN=codex_bin),
                    stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=4)
                reading = json.loads(output)
                if isinstance(reading, dict):
                    quota = reading
            except (OSError, subprocess.SubprocessError, ValueError):
                pass  # Older clients can authenticate without reporting quota.
            if quota.get("blocked") is True:
                reasons.append("codex-rate-limited (manual hold)" if quota.get("source") == "manual"
                               else "codex-rate-limited")

eligible = (len(reasons) == 0)
payload = {
    "eligible": eligible,
    "reason": "" if eligible else "; ".join(reasons),
    "t3_version": t3_ver.strip(),
    "environment_id": env_id,
    "connect_reachable": connect_reachable,
    "tailscale_serve_reachable": tailscale_serve_reachable,
    "tailscale_serve_url": tailscale_serve_url,
    "lan_enabled": lan_enabled,
    "provider": prov,
    "provider_enabled": provider_enabled,
    "provider_auth_ok": provider_auth_ok,
    "provider_quota_ok": quota.get("quota_ok"),
    "codex_used_pct": quota.get("used_pct"),
    "codex_plan_type": quota.get("plan_type"),
    "codex_resets_at": quota.get("resets_at"),
}
print(json.dumps(payload, sort_keys=True))
raise SystemExit(0 if eligible else 78)
PY
)"
  _rc=$?
  rm -rf "$_ptmp" 2>/dev/null || true
  printf '%s\n' "$_out"
  return "$_rc"
}

_t3ld_probe_field() { # <json> <key>
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
    v = d.get(sys.argv[2], "")
    if isinstance(v, bool):
        sys.stdout.write("1" if v else "0")
    elif v is None:
        sys.stdout.write("")
    else:
        sys.stdout.write(str(v))
except Exception:
    sys.stdout.write("")
PY
}

_t3ld_usage() {
  cat >&2 <<'EOF'
usage:
  t3-lane-dispatch.sh --probe [--provider <p>] [--json]
  t3-lane-dispatch.sh --name <n> --project <path> --brief <file> [--base <ref>] [--branch <br> | --no-worktree]
                      [--title <t>] [--provider <p>] [--model <m>] [--kind <bg|prfix>]
                      [--claim-key <issue-N|pr-N>] [--visible] [--fallback-headless <wt>] [--wait] [--json] [--o <dir>]
  t3-lane-dispatch.sh --status <name> [--o <dir>] [--json]
  t3-lane-dispatch.sh --send <name> <message-file-or--> [--o <dir>] [--wait] [--json]
  t3-lane-dispatch.sh --list [--o <dir>] [--json]
EOF
}

_t3ld_refuse() { # <rc> <as_json> <outcome> <detail>
  local _rc="$1" _as_json="$2" _outcome="$3" _detail="$4"
  if [ "$_as_json" = "1" ]; then
    python3 - "$_outcome" "$_detail" <<'PY'
import json, sys
print(json.dumps({"eligible": False, "outcome": sys.argv[1], "refused": sys.argv[1],
                  "detail": sys.argv[2]}, sort_keys=True))
PY
  else
    printf '[t3-lane-dispatch] REFUSED (%s): %s\n' "$_outcome" "$_detail" >&2
  fi
  exit "$_rc"
}

_t3ld_check_state_dirs() {
  if [ -L "$O" ]; then
    _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "state root $O is a symlink"
  fi
  if [ -L "$BG_DIR" ]; then
    _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "state dir $BG_DIR is a symlink"
  fi
}

_t3ld_read_thread_id() { # <rec_path> -> stdout threadId (O_NOFOLLOW)
  python3 - "$1" <<'PY'
import errno, json, os, sys
p = sys.argv[1]
flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
try:
    fd = os.open(p, flags)
except OSError as exc:
    if exc.errno == errno.ELOOP:
        raise SystemExit(3)
    raise SystemExit(1)
with os.fdopen(fd, "r", encoding="utf-8") as fh:
    d = json.load(fh)
print((d.get("threadId") or "") if isinstance(d, dict) else "")
PY
}

MODE="launch"
AS_JSON=0
DO_WAIT=0
NO_WORKTREE=0
OPT_O=""
NAME=""
PROJECT=""
BRIEF=""
BASE="origin/main"
BASE_GIVEN=0
BRANCH=""
TITLE=""
PROVIDER=""
MODEL=""
KIND="bg"
QUIET_MODE="${T3_LANE_QUIET_MODE:-1}"
FALLBACK_WT=""
MSG_SRC=""
CLAIM_KEY=""

while [ $# -gt 0 ]; do
  case "$1" in
    --probe) MODE="probe"; shift ;;
    --status)
      MODE="status"
      [ $# -ge 2 ] || { _t3ld_usage; exit 2; }
      NAME="${2:-}"; shift 2
      ;;
    --send)
      MODE="send"
      [ $# -ge 3 ] || { _t3ld_usage; exit 2; }
      NAME="${2:-}"; MSG_SRC="${3:-}"; shift 3
      ;;
    --list) MODE="list"; shift ;;
    --name) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; NAME="${2:-}"; shift 2 ;;
    --project) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; PROJECT="${2:-}"; shift 2 ;;
    --brief) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; BRIEF="${2:-}"; shift 2 ;;
    --base) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; BASE="${2:-}"; BASE_GIVEN=1; shift 2 ;;
    --branch) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; BRANCH="${2:-}"; shift 2 ;;
    --no-worktree) NO_WORKTREE=1; shift ;;
    --title) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; TITLE="${2:-}"; shift 2 ;;
    --provider) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; PROVIDER="${2:-}"; shift 2 ;;
    --model) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; MODEL="${2:-}"; shift 2 ;;
    --kind) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; KIND="${2:-}"; shift 2 ;;
    --claim-key) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; CLAIM_KEY="${2:-}"; shift 2 ;;
    --visible) QUIET_MODE=0; shift ;;
    --fallback-headless) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; FALLBACK_WT="${2:-}"; shift 2 ;;
    --wait) DO_WAIT=1; shift ;;
    --json) AS_JSON=1; shift ;;
    --o) [ $# -ge 2 ] || { _t3ld_usage; exit 2; }; OPT_O="${2:-}"; shift 2 ;;
    -h|--help) _t3ld_usage; exit 0 ;;
    *) printf '[t3-lane-dispatch] unknown argument: %s\n' "$1" >&2; _t3ld_usage; exit 2 ;;
  esac
done

_t3ld_emit_env_file() { # <env-file> -> prints KEY=VAL for allowed unset defaults
  local _ef="$1" _k="" _v=""
  (
    set -a
    # shellcheck source=/dev/null
    . "$_ef" >/dev/null 2>&1 || exit 0
    for _k in T3_LANE_PROVIDER T3_LANE_MODEL PI_LANE_PROVIDER PI_LANE_MODEL; do
      eval '_v="${'"$_k"':-}"'
      case "$_v" in
        *$'\n'*|*$'\r'*) continue ;;
      esac
      [ -n "$_v" ] && printf '%s=%s\n' "$_k" "$_v"
    done
  )
}

_t3ld_load_env_defaults() {
  local _ef="${T3_LANE_ENV_FILE:-${HOME:-}/keys.env}" _out="" _line=""
  [ -n "$_ef" ] && [ ! -L "$_ef" ] && [ -f "$_ef" ] && [ -r "$_ef" ] || return 0
  _out="$(_t3ld_emit_env_file "$_ef")" || return 0
  [ -n "$_out" ] || return 0
  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in
      T3_LANE_PROVIDER=*) [ -z "${T3_LANE_PROVIDER+x}" ] && { T3_LANE_PROVIDER="${_line#T3_LANE_PROVIDER=}"; export T3_LANE_PROVIDER; } ;;
      T3_LANE_MODEL=*)    [ -z "${T3_LANE_MODEL+x}" ]    && { T3_LANE_MODEL="${_line#T3_LANE_MODEL=}"; export T3_LANE_MODEL; } ;;
      PI_LANE_PROVIDER=*) [ -z "${PI_LANE_PROVIDER+x}" ] && { PI_LANE_PROVIDER="${_line#PI_LANE_PROVIDER=}"; export PI_LANE_PROVIDER; } ;;
      PI_LANE_MODEL=*)    [ -z "${PI_LANE_MODEL+x}" ]    && { PI_LANE_MODEL="${_line#PI_LANE_MODEL=}"; export PI_LANE_MODEL; } ;;
    esac
  done <<EOF_T3LD_ENV
$_out
EOF_T3LD_ENV
}

O="${OPT_O:-${O:-${HOME:-}/orchestrator}}"
export O
BG_DIR="$O/bg"
_t3ld_load_env_defaults

# ── --probe ─────────────────────────────────────────────────────────────────────────────────
if [ "$MODE" = "probe" ]; then
  _p_raw="${PROVIDER:-${T3_LANE_PROVIDER:-${PI_LANE_PROVIDER:-pi}}}"
  _m_raw="$(_t3ld_default_model "$PROVIDER" "$_p_raw")"
  _t3ld_normalize_model "$_p_raw" "$_m_raw"
  _t3ld_valid_provider "$T3_PROVIDER" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid provider '$T3_PROVIDER'"
  _pjson="$(_t3ld_run_probe "$T3_PROVIDER")"
  _prc=$?
  if [ "$AS_JSON" = "1" ]; then
    printf '%s\n' "$_pjson"
  else
    _elig="$(_t3ld_probe_field "$_pjson" eligible)"
    _reas="$(_t3ld_probe_field "$_pjson" reason)"
    _ver="$(_t3ld_probe_field "$_pjson" t3_version)"
    _eid="$(_t3ld_probe_field "$_pjson" environment_id)"
    if [ "$_elig" = "1" ]; then
      printf 'eligible=true t3_version=%s environment_id=%s provider=%s\n' "$_ver" "$_eid" "$T3_PROVIDER"
    else
      printf 'eligible=false reason=%s\n' "$_reas"
    fi
  fi
  exit "$_prc"
fi

_t3ld_check_state_dirs

# ── --list ──────────────────────────────────────────────────────────────────────────────────
if [ "$MODE" = "list" ]; then
  python3 - "$BG_DIR" "$AS_JSON" <<'PY'
import glob, json, os, sys
bg_dir, as_json = sys.argv[1], (sys.argv[2] == "1")
flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
rows = []
if os.path.isdir(bg_dir) and not os.path.islink(bg_dir):
    for path in sorted(glob.glob(os.path.join(bg_dir, "*.t3.json"))):
        if os.path.islink(path):
            continue
        try:
            fd = os.open(path, flags)
            with os.fdopen(fd, "r", encoding="utf-8") as fh:
                d = json.load(fh)
            if isinstance(d, dict):
                rows.append(d)
        except (OSError, ValueError):
            continue
if as_json:
    print(json.dumps(rows, sort_keys=True))
else:
    for r in rows:
        print("%s\t%s\t%s\t%s" % (r.get("name", ""), r.get("threadId", ""),
                                  r.get("branch", ""), r.get("link", "")))
PY
  exit $?
fi

# ── --status ────────────────────────────────────────────────────────────────────────────────
_T3LD_CHECK="$_T3LD_HARNESS/../t3_completion.py"
[ -f "$_T3LD_CHECK" ] || _T3LD_CHECK="${AGENT_INFRA_PATH:-}/scripts/t3_completion.py"

if [ "$MODE" = "status" ]; then
  _t3ld_valid_name "$NAME" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid lane name '$NAME'"
  REC="$BG_DIR/$NAME.t3.json"
  if [ -L "$REC" ]; then
    _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "record $REC is a symlink"
  fi
  if [ ! -f "$REC" ]; then
    if [ "$AS_JSON" = "1" ]; then
      python3 - "$NAME" <<'PY'
import json, sys
print(json.dumps({"surface": "t3", "name": sys.argv[1], "status": "not_found"}, sort_keys=True))
PY
    else
      printf '%s not_found (no %s)\n' "$NAME" "$REC"
    fi
    exit 1
  fi
  _t3ld_env
  T3_BIN="$(_t3ld_find_t3)" || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "t3 CLI binary not found"
  THREAD_ID="$(_t3ld_read_thread_id "$REC" 2>/dev/null || printf '')"
  [ -n "$THREAD_ID" ] || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "record $REC has no threadId"
  _t3ld_valid_thread_id "$THREAD_ID" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid threadId in $REC"
  _t3ld_mktmp || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to create temp directory"
  SHOW_FILE="$_T3LD_TMP/show.json"
  "$T3_BIN" thread show "$THREAD_ID" --json > "$SHOW_FILE" 2>/dev/null || : > "$SHOW_FILE"
  python3 - "$REC" "$SHOW_FILE" "$AS_JSON" "$_T3LD_CHECK" <<'PY'
import json, os, subprocess, sys

rec_path, show_path, as_json = sys.argv[1], sys.argv[2], (sys.argv[3] == "1")
fd = os.open(rec_path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
with os.fdopen(fd, "r", encoding="utf-8") as fh:
    rec = json.load(fh)

show = None
try:
    with open(show_path, "r", encoding="utf-8", errors="replace") as fh:
        show_raw = fh.read().strip()
except OSError:
    show_raw = ""
if show_raw:
    idx = show_raw.find("{")
    if idx >= 0:
        try:
            parsed, _ = json.JSONDecoder().raw_decode(show_raw, idx)
            if isinstance(parsed, dict):
                show = parsed
        except ValueError:
            show = None

thread = (show or {}).get("thread") if isinstance((show or {}).get("thread"), dict) else (show or {})
if not isinstance(thread, dict):
    thread = {}
raw_status = str(thread.get("status") or "").lower()
try:
    pending_count = int(thread.get("pendingRequestCount") or 0)
except (TypeError, ValueError):
    pending_count = 0
waiting = bool(thread.get("waitingForInput") is True or pending_count > 0)

if not show or show.get("error") or thread.get("threadId") != rec.get("threadId"):
    norm = "unknown"
elif waiting:
    norm = "needs_input"
elif raw_status in ("running", "queued", "pending", "starting", "active", "in_progress", "busy"):
    norm = "running"
elif raw_status in ("completed", "done", "succeeded", "idle"):
    norm = "completed"
elif raw_status in ("failed", "error", "cancelled", "canceled"):
    norm = "failed"
else:
    norm = "unknown"

out = {
    "surface": "t3",
    "name": rec.get("name", ""),
    "threadId": rec.get("threadId", ""),
    "runId": thread.get("latestRunId") or rec.get("runId") or "",
    "link": thread.get("link") or rec.get("link") or "",
    "environmentId": rec.get("environmentId", ""),
    "project": rec.get("project", ""),
    "base": rec.get("base", ""),
    "branch": thread.get("branch") or rec.get("branch") or "",
    "worktreePath": thread.get("worktreePath") or "",
    "waitingForInput": waiting,
    "status": norm,
    "objectiveStatus": "unverified",
    "reconciliationGap": ("Conditional T3 action unavailable" if norm in ("completed", "failed")
                          else "T3 thread status unavailable" if norm == "unknown" else None),
    "rawStatus": raw_status,
    "error": (show or {}).get("error"),
}
# A status probe can consume current proof without creating a review or a new turn.
# T3 0.1.16 omits pinned when the thread has no pin.
if norm == "completed" and rec.get("threadCreatedAt") and thread.get("pinned", False) is False:
    try:
        check = subprocess.run([sys.executable, sys.argv[4], "status"], text=True,
                               input=json.dumps([rec, show]), stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=10, check=False)
        if check.returncode == 0 and check.stdout.strip() == "verified":
            out["objectiveStatus"] = "verified"
    except (OSError, subprocess.SubprocessError):
        pass
if as_json:
    print(json.dumps(out, sort_keys=True))
else:
    print("%s turn=%s objective=%s threadId=%s branch=%s waiting=%s link=%s" % (
        out["name"], out["status"], out["objectiveStatus"], out["threadId"], out["branch"],
        str(out["waitingForInput"]).lower(), out["link"]))
PY
  exit $?
fi

# A completed run is transport state. Only the worker can request a review,
# and only a matching receipt may release its success reply to a waiting caller.
_t3ld_wait_reply() {
  [ -f "$_T3LD_CHECK" ] || _t3ld_refuse 78 "$AS_JSON" "unverified" "objective verifier unavailable"
  T3_COMPLETION_WAIT_THREAD="$THREAD_ID" python3 "$_T3LD_CHECK" wait < "$1"
}

# ── --send ──────────────────────────────────────────────────────────────────────────────────
if [ "$MODE" = "send" ]; then
  _t3ld_valid_name "$NAME" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid lane name '$NAME'"
  REC="$BG_DIR/$NAME.t3.json"
  if [ -L "$REC" ]; then
    _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "record $REC is a symlink"
  fi
  if [ ! -f "$REC" ]; then
    _t3ld_refuse 1 "$AS_JSON" "not-found" "no record for lane '$NAME' at $REC"
  fi
  if [ "$MSG_SRC" != "-" ]; then
    if [ -L "$MSG_SRC" ] || [ ! -f "$MSG_SRC" ]; then
      _t3ld_refuse 2 "$AS_JSON" "usage" "message file '$MSG_SRC' must be a regular non-symlink file or '-'"
    fi
    _msg_dir_in="$(dirname -- "$MSG_SRC" 2>/dev/null)" || _t3ld_refuse 2 "$AS_JSON" "usage" "cannot resolve message dir for '$MSG_SRC'"
    _msg_dir="$(_t3ld_realpath_dir "$_msg_dir_in")" || _t3ld_refuse 2 "$AS_JSON" "usage" "cannot resolve message dir for '$MSG_SRC'"
    _msg_base="$(basename -- "$MSG_SRC" 2>/dev/null)" || _t3ld_refuse 2 "$AS_JSON" "usage" "cannot resolve message basename for '$MSG_SRC'"
    MSG_SRC="$_msg_dir/$_msg_base"
    if [ -L "$MSG_SRC" ] || [ ! -f "$MSG_SRC" ]; then
      _t3ld_refuse 2 "$AS_JSON" "usage" "message file '$MSG_SRC' must be a regular non-symlink file"
    fi
  fi
  _t3ld_env
  T3_BIN="$(_t3ld_find_t3)" || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "t3 CLI binary not found"
  THREAD_ID="$(_t3ld_read_thread_id "$REC" 2>/dev/null || printf '')"
  [ -n "$THREAD_ID" ] || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "record $REC has no threadId"
  _t3ld_valid_thread_id "$THREAD_ID" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid threadId in $REC"
  send_args=(thread send "$THREAD_ID")
  if [ "$DO_WAIT" = "1" ]; then
    _t3ld_mktmp || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "cannot capture wait reply"
    WAIT_FILE="$_T3LD_TMP/wait.json"
    if [ "$MSG_SRC" = "-" ]; then
      "$T3_BIN" "${send_args[@]}" --wait --json - > "$WAIT_FILE"
    else
      "$T3_BIN" "${send_args[@]}" --wait --json - < "$MSG_SRC" > "$WAIT_FILE"
    fi
    WAIT_RC=$?
    if [ "$WAIT_RC" != "0" ]; then
      cat "$WAIT_FILE"
      exit "$WAIT_RC"
    fi
    _t3ld_wait_reply "$WAIT_FILE"
    exit $?
  fi
  [ "$AS_JSON" = "1" ] && send_args+=(--json)
  send_args+=(-)
  _t3ld_cleanup
  trap - EXIT
  if [ "$MSG_SRC" = "-" ]; then
    exec "$T3_BIN" "${send_args[@]}"
  else
    exec "$T3_BIN" "${send_args[@]}" < "$MSG_SRC"
  fi
fi

# ── launch ──────────────────────────────────────────────────────────────────────────────────
[ -n "$NAME" ] || _t3ld_refuse 2 "$AS_JSON" "usage" "--name is required"
[ -n "$PROJECT" ] || _t3ld_refuse 2 "$AS_JSON" "usage" "--project is required"
[ -n "$BRIEF" ] || _t3ld_refuse 2 "$AS_JSON" "usage" "--brief is required"

_t3ld_valid_name "$NAME" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid lane name '$NAME'"
_t3ld_valid_kind "$KIND" || _t3ld_refuse 2 "$AS_JSON" "usage" "kind must be bg or prfix"
if [ -n "$CLAIM_KEY" ]; then
  _t3ld_valid_claim_key "$CLAIM_KEY" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid --claim-key '$CLAIM_KEY' (expected issue-N or pr-N)"
fi
if [ -n "$CLAIM_KEY" ] && [ -n "$FALLBACK_WT" ]; then
  _t3ld_refuse 2 "$AS_JSON" "usage" "--claim-key cannot be combined with --fallback-headless (the headless path has no T3 claim protocol)"
fi
case "$QUIET_MODE" in
  0|1) ;;
  *) _t3ld_refuse 2 "$AS_JSON" "usage" "T3_LANE_QUIET_MODE must be 0 or 1" ;;
esac

if [ ! -d "$PROJECT" ] || [ -L "$PROJECT" ]; then
  _t3ld_refuse 2 "$AS_JSON" "usage" "project path '$PROJECT' must be an existing non-symlink directory"
fi
if [ ! -f "$BRIEF" ] || [ -L "$BRIEF" ]; then
  _t3ld_refuse 2 "$AS_JSON" "usage" "brief path '$BRIEF' must be an existing regular non-symlink file"
fi
PROJECT_REAL="$(_t3ld_realpath_dir "$PROJECT")" || _t3ld_refuse 2 "$AS_JSON" "usage" "cannot resolve project '$PROJECT'"
_brief_dir_in="$(dirname -- "$BRIEF" 2>/dev/null)" || _t3ld_refuse 2 "$AS_JSON" "usage" "cannot resolve brief dir for '$BRIEF'"
BRIEF_DIR="$(_t3ld_realpath_dir "$_brief_dir_in")" || _t3ld_refuse 2 "$AS_JSON" "usage" "cannot resolve brief dir for '$BRIEF'"
_brief_base="$(basename -- "$BRIEF" 2>/dev/null)" || _t3ld_refuse 2 "$AS_JSON" "usage" "cannot resolve brief basename for '$BRIEF'"
BRIEF_REAL="$BRIEF_DIR/$_brief_base"
[ -f "$BRIEF_REAL" ] && [ ! -L "$BRIEF_REAL" ] || _t3ld_refuse 2 "$AS_JSON" "usage" "brief '$BRIEF' is not a regular file"

if [ "$NO_WORKTREE" != "1" ]; then
  [ -n "$BRANCH" ] || _t3ld_refuse 2 "$AS_JSON" "usage" "--branch is required unless --no-worktree is given"
  _t3ld_valid_branch "$BRANCH" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid branch '$BRANCH'"
  _t3ld_valid_ref "$BASE" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid base ref '$BASE'"
elif [ "$BASE_GIVEN" != "1" ]; then
  BASE=""
fi

_prov_in="${PROVIDER:-${T3_LANE_PROVIDER:-${PI_LANE_PROVIDER:-pi}}}"
_model_in="$(_t3ld_default_model "$PROVIDER" "$_prov_in")"
_t3ld_normalize_model "$_prov_in" "$_model_in"
_t3ld_valid_provider "$T3_PROVIDER" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid provider '$T3_PROVIDER'"
_t3ld_valid_model "$T3_MODEL" || _t3ld_refuse 2 "$AS_JSON" "usage" "invalid model '$T3_MODEL'"

if [ -n "$FALLBACK_WT" ]; then
  if [ ! -d "$FALLBACK_WT" ] || [ -L "$FALLBACK_WT" ]; then
    _t3ld_refuse 2 "$AS_JSON" "usage" "--fallback-headless '$FALLBACK_WT' must be an existing non-symlink directory"
  fi
  FALLBACK_WT="$(_t3ld_realpath_dir "$FALLBACK_WT")" || _t3ld_refuse 2 "$AS_JSON" "usage" "cannot resolve --fallback-headless"
fi

[ -n "$TITLE" ] || TITLE="$NAME"

# 1. Foreground brief gate (fail closed: preserve gate exit code; 78 missing/error, 80 deficient brief).
BG_LIB="$(_t3ld_resolve_file "brief-gate.sh" "$O" || printf '')"
if [ -z "$BG_LIB" ]; then
  _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "brief-gate.sh not found — refusing to launch an unvalidated brief"
fi
brief_out="$(BRIEF_GATE_CALLER=t3-lane-dispatch bash "$BG_LIB" --check "$BRIEF_REAL" worker 0 "$PROJECT_REAL" 2>&1)"
_bg_rc=$?
if [ "$_bg_rc" -ne 0 ]; then
  printf '%s\n' "$brief_out" >&2
  if [ "$_bg_rc" -eq 78 ]; then
    _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "brief-gate=$BG_LIB could not verify $BRIEF_REAL"
  fi
  _t3ld_refuse "$_bg_rc" "$AS_JSON" "brief-refused" "brief-gate=$BG_LIB refused $BRIEF_REAL"
fi
[ -n "$brief_out" ] && printf '%s\n' "$brief_out" >&2

# Owner-question origin metadata (#4994): record this cell's addressable identity, and warn
# loudly when the host identity is generic/unaddressable (a Mac watcher cannot route a reply to it).
OQ_HOST="$(_t3ld_owner_question_host)"
if [ -z "$OQ_HOST" ]; then
  printf '[t3-lane-dispatch] WARNING: cell host identity is generic/unaddressable (%s) — owner_question receipts need ORCH_QUESTION_RECEIPT_HOST=<cell label or VM name> in the cell keys.env / T3 service env so the Mac watcher can route replies\n' "${ORCH_QUESTION_RECEIPT_HOST:-${ORCH_HOST_NAME:-$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf 'unknown')}}" >&2
fi

# 2. Readiness probe (explicit fallback to nonblocking-dispatch.sh when requested).
_t3ld_env
PROBE_JSON="$(_t3ld_run_probe "$T3_PROVIDER")"
PROBE_RC=$?
if [ "$PROBE_RC" -ne 0 ]; then
  PROBE_REASON="$(_t3ld_probe_field "$PROBE_JSON" reason)"
  if [ -n "$FALLBACK_WT" ]; then
    printf '[t3-lane-dispatch] fallback=headless name=%s reason=%s\n' "$NAME" "$PROBE_REASON" >&2
    NB_SH="$(_t3ld_resolve_file "nonblocking-dispatch.sh" "$O" || printf '')"
    if [ -z "$NB_SH" ]; then
      _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "t3 ineligible ($PROBE_REASON) and nonblocking-dispatch.sh not found"
    fi
    if [ "$AS_JSON" = "1" ]; then
      bash "$NB_SH" "$NAME" "$FALLBACK_WT" "$BRIEF_REAL" "" "$KIND" >&2
      _fb_rc=$?
      python3 - "$NAME" "$_fb_rc" "$PROBE_REASON" <<'PY'
import json, sys
name, rc, reason = sys.argv[1], int(sys.argv[2]), sys.argv[3]
print(json.dumps({"surface": "headless", "fallback": True, "name": name,
                  "rc": rc, "reason": reason}, sort_keys=True))
PY
      exit "$_fb_rc"
    fi
    _t3ld_cleanup
    trap - EXIT
    exec bash "$NB_SH" "$NAME" "$FALLBACK_WT" "$BRIEF_REAL" "" "$KIND"
  fi
  _t3ld_refuse 78 "$AS_JSON" "t3-unavailable" "t3 not eligible on this host: $PROBE_REASON"
fi

# 3. Resource gates reused from spawn-gate.sh (never re-declare refusal codes here).
SG_LIB="$(_t3ld_resolve_file "spawn-gate.sh" "$O" || printf '')"
if [ -z "$SG_LIB" ]; then
  _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "spawn-gate.sh not found — refusing to launch without resource gates"
fi
# shellcheck source=/dev/null
. "$SG_LIB" || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to source spawn-gate.sh"
if [ -z "${AGENT_MEM_REFUSED:-}" ] || [ -z "${AGENT_LOAD_REFUSED:-}" ] || [ -z "${AGENT_DISK_REFUSED:-}" ]; then
  _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "spawn-gate.sh did not define AGENT_MEM_REFUSED/AGENT_LOAD_REFUSED/AGENT_DISK_REFUSED"
fi

_mav="$(mem_avail_mb)"
_mem_line="$(mem_gate_verdict "$_mav")"
_mem_rc=$?
if [ "$_mem_rc" -ne 0 ]; then
  _t3ld_refuse "$AGENT_MEM_REFUSED" "$AS_JSON" "memory-refused" "$_mem_line"
fi

_ld="$(load1)"
if ! can_spawn "$_ld"; then
  _t3ld_refuse "$AGENT_LOAD_REFUSED" "$AS_JSON" "load-ceiling" "load=$_ld >= max_load=${MAX_LOAD:-unknown}"
fi

if ! disk_admit "$PROJECT_REAL" "t3-lane $NAME" >/dev/null 2>&1; then
  _t3ld_refuse "$AGENT_DISK_REFUSED" "$AS_JSON" "disk-headroom" "${DISK_ADMIT_LINE:-insufficient disk headroom}"
fi

# 4. Verify project is registered in the running T3 server.
T3_BIN="$(_t3ld_find_t3)" || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "t3 CLI binary not found"
_proj_base="$(basename -- "$PROJECT_REAL")"
_proj_err="$("$T3_BIN" thread list --project "$PROJECT_REAL" --json >/dev/null 2>&1 || printf 'FAIL')"
if [ "$_proj_err" = "FAIL" ]; then
  _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "project $PROJECT_REAL is not registered in T3 Code — run: t3 project add --title $_proj_base $PROJECT_REAL"
fi

# 4b. Optional cross-box claim on a T3 non-PID owner. Acquired BEFORE the thread starts so a
# contended issue/PR never launches a duplicate; the EXIT trap releases it fenced if launch aborts.
CLAIM_OWNER_ID="lane-$NAME"
if [ -n "$CLAIM_KEY" ]; then
  CLAIM_SH="$(_t3ld_resolve_file "claims.sh" "$O" || printf '')"
  if [ -z "$CLAIM_SH" ]; then
    _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "claims.sh not found — refusing to launch with --claim-key"
  fi
  # shellcheck source=/dev/null
  . "$CLAIM_SH" || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to source claims.sh"
  CLAIM_REPO="$PROJECT_REAL"
  _t3_owner="$(claim_t3_owner "$CLAIM_OWNER_ID")" || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to build T3 claim owner"
  claim_key_acquire "$CLAIM_KEY" "" "$_t3_owner" >/dev/null
  _claim_rc=$?
  if [ "$_claim_rc" -ne 0 ]; then
    _claim_detail="${CLAIM_RESULT:-claim acquire failed}"
    if [ "$_claim_rc" -eq 1 ]; then
      _t3ld_refuse 1 "$AS_JSON" "claim-contention" "$_claim_detail"
    fi
    _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "$_claim_detail"
  fi
  _T3LD_CLAIM_KEY="$CLAIM_KEY"
  _T3LD_CLAIM_OWNER="${CLAIM_OWNER:-$_t3_owner}"
  _T3LD_CLAIM_COMMIT="${CLAIM_COMMIT:-}"
  _T3LD_CLAIM_HELD=1
fi

# 5. Launch via documented T3 CLI (stdin '-' keeps arbitrary brief content out of argv;
#    stdout captured to a 0600 temp file to avoid Linux MAX_ARG_STRLEN E2BIG).
ENV_ID="$(_t3ld_probe_field "$PROBE_JSON" environment_id)"
start_args=(thread start --provider "$T3_PROVIDER" --model "$T3_MODEL" --title "$TITLE")
if [ "$NO_WORKTREE" != "1" ]; then
  start_args+=(--worktree "$BASE" --branch "$BRANCH")
fi
if [ "$DO_WAIT" = "1" ]; then
  start_args+=(--wait)
fi
start_args+=(--json "$PROJECT_REAL" -)

_t3ld_mktmp || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to create temp directory"
{
  PROMPT_SRC="$_T3LD_TMP/prompt.md"
  ( umask 077; : > "$PROMPT_SRC" ) || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to prepare prompt file"
  if [ "$QUIET_MODE" = "1" ]; then
  SNOOZE_UNTIL="$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=24)).strftime("%Y-%m-%dT%H:%M:%SZ"))')" \
    || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to compute snoozedUntil timestamp"
  (
    umask 077
    python3 - "$SNOOZE_UNTIL" > "$PROMPT_SRC" <<'PY'
import sys
until = sys.argv[1]
sys.stdout.write(f"""<!-- t3-cloud-lane: quiet-until-question -->
## Cloud Background Lane Lifecycle (Option A — Quiet Until Question)
1. **Hide immediately on start:** call `t3_thread_organize(action="snooze", snoozedUntil="{until}")` (`mcp__t3-code__t3_thread_organize`) as your first tool call so this background lane stays out of Daniel's active T3 sidebar while working. **NEVER call `action="archive"` mid-turn** — T3 0.1.16 aborts active provider streams on `archive` (`Error: Thread archived.`).
2. **Keep helpers internal:** run subagents/reviewers via `task`/`subagent` — never spawn child T3 threads.
3. **Pop up ONLY for a genuine, researched owner question (never routine bugs, bare Tortoise events, or lossy reminders):** automatically assign routine bugs, filing, cleanup, and engineering test/review strategy to the owning lane with deduplication — never ask Daniel whether to file or fix. Before asking Daniel anything (or opening a pending Tortoise decision Event), complete an actual non-prospective prior-decision/contradiction check plus proportionate **completed, decision-relevant** research with a checkable source/measurement/finding (a future `validation_plan` stays allowed on `criteria_check` alongside completed research, never instead of it), concrete option implications, recommendation + reason, and `why_human` explaining why human judgment remains needed (never leave placeholder text like `"checked"` or `"Research done."`, pair unrelated evidence, or ask Daniel to do the research). Load `orchestrator` (`mcp_load` with `{{"server":"orchestrator"}}` if lazy), run `owner_question(action="triage")` then `owner_question(action="submit_brief")` (passing `tortoise_decision_id` whenever a Tortoise decision exists — never park an unbriefed Tortoise Event without `submit_brief`). For UI/UX choices, run `html_preview` at phone width (~390px) then `html_render` directly in this thread **before** notifying, then pass `prototype_shown=true` (omitting it refuses without pinning and returns a clean draft; never rely on a local/desktop file link or placeholder; preview interactions cannot count as approval; keep raw tool names like `html_preview`/`html_render`/`t3_thread_organize` out of visible user-facing messages). If `submit_brief` or `status` returns `T3_NATIVE_ORGANIZER_REQUIRED` (even with MCP `isError=true`, `refused=false` means the brief IS saved — do not re-submit), execute the listed native `t3_thread_organize` calls (`unsnooze`, `pin`, best-effort `mark_unread` on run >= 2; run 1 rejects it with `"no completed run to mark unread"`) and confirm readback via `t3_thread_list`. Post a single phone-sized self-contained brief preserving context, verified evidence/findings, tradeoffs, recommendation + reason, and `criteria_check` criteria/validation plan, then stop to wait for Daniel's reply.
4. **Scheduled wakes, background updates, and follow-ups:** keep technical progress (e.g. test counts, deploys) separate and quiet when nothing new needs Daniel — omit pending asks from ordinary updates. When reminding on an OPEN gate, call `owner_question(action="remind", receipt_id=...)` and send the returned self-contained message (`Context:` + `Evidence:` + decision, named options + consequences, recommendation + reason, `Why your call:` when set, exact replies; never bare `Option 1`/`Option 2` or unexplained issue IDs). After Daniel answers, mark the receipt `ANSWERED` via `owner_question(action="status", ...)`, call `t3_thread_organize` with `unpin` and `snooze` (using a fresh UTC `+24h` `snoozedUntil`), and continue silently.
5. **Finish cleanly & never prematurely settle:** if you finish with no open question, stay snoozed (or for a single-task worker thread whose entire job is done, `settle` at turn end). NEVER call `t3_thread_organize(action="settle")` after an intermediate PR or checkpoint on an orchestrator or goal-bearing lane — only settle when the thread's full stated end-to-end outcome is complete — and NEVER call `action="archive"` mid-turn.

---

""")
PY
  ) || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to assemble quiet-mode prompt"
  fi
  if [ -n "$CLAIM_KEY" ]; then
    (
      umask 077
      printf '## T3 claim protocol (auto)\n'
      printf 'You hold `refs/claims/%s` with owner `%s` and claim commit `%s`.\n' "$CLAIM_KEY" "$_T3LD_CLAIM_OWNER" "$_T3LD_CLAIM_COMMIT"
      printf 'Before finishing (or on abort), release it with MCP tool `claim.release` passing repo="%s", key="%s", commit, owner_id="%s" (use the latest commit from a renewal).\n' "$PROJECT_REAL" "$CLAIM_KEY" "$CLAIM_OWNER_ID"
      printf 'If work runs long, renew BEFORE the TTL with `claim.renew` (same fields plus optional ttl); the lease is fenced on owner+commit.\n\n---\n\n'
    ) >> "$PROMPT_SRC"
  fi
  cat >> "$PROMPT_SRC" <<'COMPLETION'
Before claiming success or settling, run python3 "$AGENT_INFRA_PATH/scripts/t3_completion.py" check
from the lane checkout. It independently checks the original request and accepted changes.
When available, include --goal-id ID for Tortoise provenance and --workflow-run ID
for a specific GitHub Actions run on this commit. Neither proves a broader goal.
Only relay its verified message once, verbatim. Otherwise treat progress as a checkpoint,
continue only authorized work on the named gaps and recheck only after evidence changes.
Never infer approval, reopen decisions or repeat a message. Keep quiet lanes snoozed.

COMPLETION
  cat "$BRIEF_REAL" >> "$PROMPT_SRC"
}
START_FILE="$_T3LD_TMP/start.json"
"$T3_BIN" "${start_args[@]}" < "$PROMPT_SRC" > "$START_FILE"
START_RC=$?

mkdir -p "$BG_DIR" 2>/dev/null || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "cannot create $BG_DIR"
_t3ld_check_state_dirs

exec 4< <(python3 - "$START_FILE" <<'PY'
import json, sys
d = {}
try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
        raw = fh.read().strip()
except OSError:
    raw = ""
if raw:
    idx = raw.find("{")
    if idx >= 0:
        try:
            obj, _ = json.JSONDecoder().raw_decode(raw, idx)
            if isinstance(obj, dict):
                d = obj
        except ValueError:
            d = {}
for k in ("threadId", "runId"):
    v = d.get(k)
    sys.stdout.buffer.write(("" if v is None else str(v)).encode("utf-8") + b"\0")
PY
)
IFS= read -r -d '' THREAD_ID <&4 || true
IFS= read -r -d '' RUN_ID <&4 || true
exec 4<&-

if [ -z "$THREAD_ID" ]; then
  [ "$START_RC" -ne 0 ] || START_RC=1
  _t3ld_refuse "$START_RC" "$AS_JSON" "t3-launch-failed" "t3 thread start returned no threadId (rc=$START_RC)"
fi
_t3ld_valid_thread_id "$THREAD_ID" || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "t3 thread start returned an invalid threadId"
# A real thread now owns the lease (the prompt tells it how to renew/release); stop the abort-release trap.
_T3LD_CLAIM_HELD=0

SHOW_FILE="$_T3LD_TMP/show.json"
"$T3_BIN" thread show "$THREAD_ID" --json > "$SHOW_FILE" 2>/dev/null || : > "$SHOW_FILE"

if [ "$DO_WAIT" = "1" ] && [ "$START_RC" = "0" ]; then
  _t3ld_wait_reply "$START_FILE" > "$_T3LD_TMP/checked.json"
  START_RC=$?
  START_FILE="$_T3LD_TMP/checked.json"
fi

STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || printf '')"
EPOCH_NOW="$(date +%s 2>/dev/null || printf '0')"
HMS_NOW="$(date +%H:%M:%S 2>/dev/null || printf '')"

REC_PATH="$BG_DIR/$NAME.t3.json"
if [ -L "$REC_PATH" ]; then
  _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "record path $REC_PATH is a symlink"
fi

LINK="$(T3LD_ORIGIN_HOST="$OQ_HOST" python3 - "$BG_DIR" "$NAME" "$REC_PATH" "$THREAD_ID" "$RUN_ID" "$ENV_ID" \
  "$PROJECT_REAL" "$BASE" "$BRANCH" "$T3_PROVIDER" "$T3_MODEL" "$KIND" "$STARTED_AT" \
  "$START_FILE" "$SHOW_FILE" "$EPOCH_NOW" "$HMS_NOW" "$QUIET_MODE" <<'PY'
import json, os, sys, tempfile

(bg_dir, name, rec_path, tid, rid, env_id, proj, base, branch, prov, model,
 kind, started_at, start_path, show_path, epoch_now, hms_now, quiet_mode) = sys.argv[1:19]

def load_first_obj(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            raw = fh.read().strip()
    except OSError:
        return None
    if not raw:
        return None
    idx = raw.find("{")
    if idx < 0:
        return None
    try:
        obj, _ = json.JSONDecoder().raw_decode(raw, idx)
        return obj if isinstance(obj, dict) else None
    except ValueError:
        return None

show_obj = load_first_obj(show_path) or {}
th = show_obj.get("thread") if isinstance(show_obj.get("thread"), dict) else show_obj
link = str(th.get("link") or "") if isinstance(th, dict) else ""
wt_path = str(th.get("worktreePath") or "") if isinstance(th, dict) else ""

d = {
    "surface": "t3",
    "name": name,
    "threadId": tid,
    "runId": rid,
    "link": link,
    "environmentId": env_id,
    "project": proj,
    "projectId": th.get("projectId") if th.get("threadId") == tid else None,
    "threadCreatedAt": th.get("createdAt") if th.get("threadId") == tid else None,
    "base": base,
    "branch": branch,
    "worktreePath": wt_path,
    "provider": prov,
    "model": model,
    "kind": kind,
    "quietMode": (quiet_mode == "1"),
    "originHost": os.environ.get("T3LD_ORIGIN_HOST", ""),
    "startedAt": started_at,
}
start_obj = load_first_obj(start_path)
if isinstance(start_obj, dict):
    w_status = start_obj.get("status")
    w_error = start_obj.get("error")
    if w_status not in (None, ""):
        d["status"] = str(w_status)
    if w_error not in (None, ""):
        d["error"] = str(w_error)
    for key in ("objectiveStatus", "missing"):
        if key in start_obj:
            d[key] = start_obj[key]
    if "reply" in start_obj:
        d["reply"] = start_obj["reply"]

if os.path.islink(bg_dir) or not os.path.isdir(bg_dir):
    raise SystemExit("bg dir is invalid or symlink")
if os.path.islink(rec_path) or os.path.isdir(rec_path):
    raise SystemExit("record path is symlink or directory")

payload = json.dumps(d, sort_keys=True)
tmp_path = None
try:
    with tempfile.NamedTemporaryFile(
        mode="w", encoding="utf-8", dir=bg_dir,
        prefix=".%s.t3.json.tmp." % name, delete=False
    ) as tf:
        tmp_path = tf.name
        tf.write(payload + "\n")
    os.chmod(tmp_path, 0o600)
    if os.path.islink(rec_path) or os.path.isdir(rec_path):
        raise OSError("record path replaced with symlink or directory")
    os.replace(tmp_path, rec_path)
    tmp_path = None
finally:
    if tmp_path and os.path.exists(tmp_path):
        try:
            os.unlink(tmp_path)
        except OSError:
            pass

log_path = os.path.join(bg_dir, "dispatch-log.tsv")
try:
    fd = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0), 0o600)
    with os.fdopen(fd, "a", encoding="utf-8") as lf:
        lf.write("%s\t%s\t%s\tt3:%s\t%s\n" % (epoch_now, name, branch, tid, hms_now))
except OSError:
    pass

sys.stdout.write(link)
PY
)" || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "failed to write state record $REC_PATH"
[ -f "$REC_PATH" ] && [ -s "$REC_PATH" ] || _t3ld_refuse 78 "$AS_JSON" "cannot-verify" "empty state record produced for $REC_PATH"

if [ "$AS_JSON" = "1" ]; then
  cat "$REC_PATH"
else
  if [ "$DO_WAIT" = "1" ]; then
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("reply") or d.get("missing") or "Objective unverified")' "$REC_PATH"
  fi
  printf 'launched %s surface=t3 threadId=%s branch=%s\n' "$NAME" "$THREAD_ID" "$BRANCH"
  [ -n "$LINK" ] && printf '  link:    %s\n' "$LINK"
  printf '  record:  %s\n' "$REC_PATH"
  if [ -n "$OPT_O" ]; then
    printf '  status:  bash %s --status %s --o %s\n' "$0" "$NAME" "$O"
  else
    printf '  status:  bash %s --status %s\n' "$0" "$NAME"
  fi
fi
exit "$START_RC"
