#!/usr/bin/env bash
# cmux-nudge-send.sh — shared verified cmux delivery helper for shell nudge senders (#1187).
#
# Extracted from `scripts/cadence-nudge.sh` so both `scripts/cadence-nudge.sh` and
# `scripts/orchestrator-heartbeat.sh` share one capability-probed, timeout-validated,
# `cmux_payload.py verify`-backed delivery path with a sanitized raw-send fallback.
#
# Functions only — zero side effects on source. Pure Bash 3.2, SIGPIPE-safe.
#
# Usage:
#   cmux_nudge_send <ws> <surface> <msg> <timeout_env_name> <max_timeout_s> <default_timeout_s>
#
# Outputs (initialized on every call):
#   CMUX_NUDGE_VERDICT         VERIFIED|SUBMIT_FAILED|PANE_ONLY|UNVERIFIED|NO-VERDICT|NO-USABLE-CHECKER|BAD-VERIFY-TIMEOUT|...
#   CMUX_NUDGE_DELIVERED       yes|NOT-SUBMITTED|UNVERIFIED|"" (empty on NO-VERDICT)
#   CMUX_NUDGE_VDIAG           leading-space diagnostic suffix (` diag=[...] ...`) or ""
#   CMUX_NUDGE_NO_VERDICT      1 when checker returned empty stdout, else 0
#   CMUX_NUDGE_RAW_ATTEMPTED   1 when raw fallback send ran, else 0
#   CMUX_NUDGE_RAW_RC          exit status of raw primary send (or "")
#   CMUX_NUDGE_RAW_ERR         CR/LF-sanitized output of raw primary send
#   CMUX_NUDGE_ENTER_ATTEMPTED 1 when raw recovery bare-Enter ran, else 0
#   CMUX_NUDGE_ENTER_RC        exit status of raw recovery bare-Enter (or "")
#   CMUX_NUDGE_ENTER_ERR       CR/LF-sanitized output of raw recovery bare-Enter

cmux_nudge_send() {
  local ws="${1:-}" surface="${2:-}" msg="${3:-}"
  local _tenv="${4:-}" _tmax="${5:-90}" _tdef="${6:-90}"
  local _scripts _verify _checker_broken _help _hrc
  local _vtimeout_raw _vtimeout _vts_echo _vts_int _vts_int_no0 _vts_frac
  local _verr _verdict _resubmit _cause _err _rc _e2 _r2

  CMUX_NUDGE_VERDICT=""
  CMUX_NUDGE_DELIVERED=""
  CMUX_NUDGE_VDIAG=""
  CMUX_NUDGE_NO_VERDICT=0
  CMUX_NUDGE_RAW_ATTEMPTED=0
  CMUX_NUDGE_RAW_RC=""
  CMUX_NUDGE_RAW_ERR=""
  CMUX_NUDGE_ENTER_ATTEMPTED=0
  CMUX_NUDGE_ENTER_RC=""
  CMUX_NUDGE_ENTER_ERR=""

  _scripts="${SCRIPTS:-$HOME/.pi/agent/scripts}"
  _verify="$_scripts/lib/cmux_payload.py"
  _checker_broken=""
  _resubmit=""

  if [ ! -f "$_verify" ]; then
    _checker_broken="not on this box: $_verify"
  elif [ ! -x /usr/bin/python3 ]; then
    _checker_broken="no interpreter: /usr/bin/python3"
  else
    _help="$(/usr/bin/python3 "$_verify" verify --help 2>&1)"
    _hrc=$?
    # Status is consulted BEFORE checking `--surface`: a truncated copy can mention `--surface` in a traceback.
    if [ "$_hrc" -ne 0 ]; then
      _checker_broken="verify --help failed (rc=$_hrc): $(printf '%s' "$_help" | tr '\r\n' ' ' | tail -c 160)"
    else
      case "$_help" in
        *--surface*) ;;
        *) _checker_broken="stale farmed copy ($_verify) predates --surface, so it would refuse the argv before sending" ;;
      esac
    fi
  fi

  if [ -z "$_checker_broken" ]; then
    case "$_tenv" in
      ''|*[!A-Za-z0-9_]*|[0-9]*)
        _checker_broken="invalid timeout env name"
        ;;
      *)
        eval "_vtimeout_raw=\"\${${_tenv}:-${_tdef}}\""
        _vtimeout="$(printf '%s' "$_vtimeout_raw" | tr -d '\r\n')"
        _vts_echo="$(printf '%s' "$_vtimeout" | tr -cd '0-9.' | cut -c1-20)"
        case "$_vtimeout" in
          ''|.|*[!0-9.]*|*.*.*)
            _checker_broken="${_tenv} is not a positive number (digits and one dot only): got '${_vts_echo}'"
            ;;
        esac
        if [ -z "$_checker_broken" ]; then
          if [ "${#_vtimeout}" -gt 9 ]; then
            _checker_broken="${_tenv} must be <= ${_tmax} s (exceeds caller verification ceiling), got '${_vts_echo}'"
          else
            _vts_int="${_vtimeout%%.*}"
            [ -n "$_vts_int" ] || _vts_int=0
            _vts_int_no0="${_vts_int#"${_vts_int%%[!0]*}"}"
            [ -n "$_vts_int_no0" ] || _vts_int_no0=0
            if [ "${#_vts_int_no0}" -gt "${#_tmax}" ] || [ "$_vts_int_no0" -gt "$_tmax" ]; then
              _checker_broken="${_tenv} must be <= ${_tmax} s (exceeds caller verification ceiling), got '${_vts_echo}'"
            elif [ "$_vts_int_no0" -eq "$_tmax" ]; then
              case "$_vtimeout" in
                *.*)
                  _vts_frac="${_vtimeout#*.}"
                  case "$_vts_frac" in
                    ''|*[!0]*)
                      if [ -n "$_vts_frac" ]; then
                        _checker_broken="${_tenv} must be <= ${_tmax} s (exceeds caller verification ceiling), got '${_vts_echo}'"
                      fi
                      ;;
                  esac
                  ;;
              esac
            fi
          fi
        fi
        ;;
    esac
  fi

  if [ -z "$_checker_broken" ]; then
    _verr="$(mktemp "${TMPDIR:-/tmp}/cmux-nudge-verify.XXXXXX")" || _verr=/dev/null
    # MUST pass single `=`-joined `--text="$msg"` (preserves leading-dash payloads and test stub contract).
    _verdict="$(/usr/bin/python3 "$_verify" verify \
                  --workspace "$ws" --surface "$surface" \
                  --timeout "$_vtimeout" --text="$msg" \
                  2>"$_verr")"
    _verdict="$(printf '%s' "${_verdict:-}" | tr -d '\r' | tr '\n' ' ')"
    if [ -z "$_verdict" ]; then
      CMUX_NUDGE_VERDICT="NO-VERDICT"
      CMUX_NUDGE_NO_VERDICT=1
    else
      CMUX_NUDGE_VERDICT="$_verdict"
      case "$_verdict" in
        VERIFIED) CMUX_NUDGE_DELIVERED="yes" ;;
        PANE_ONLY|SUBMIT_FAILED) CMUX_NUDGE_DELIVERED="NOT-SUBMITTED" ;;
        *) CMUX_NUDGE_DELIVERED="UNVERIFIED" ;;
      esac
      # Only SUBMIT_FAILED retries bare Enter (PANE_ONLY already attempted Enter).
      if [ "$_verdict" = "SUBMIT_FAILED" ]; then
        cmux send --workspace "$ws" --surface "$surface" '\n' >/dev/null 2>&1
        _resubmit=" re-submit-attempted=yes rc=$?"
      fi
    fi
    if [ -s "$_verr" ]; then
      CMUX_NUDGE_VDIAG=" diag=[$(tr '\r\n' ' ' <"$_verr" | tail -c 240)]"
    fi
    [ "$_verr" = /dev/null ] || rm -f "$_verr"
    CMUX_NUDGE_VDIAG="${CMUX_NUDGE_VDIAG}${_resubmit}"
    return 0
  fi

  # Raw fallback when the checker is unusable or the timeout env var was rejected.
  CMUX_NUDGE_RAW_ATTEMPTED=1
  _err="$(cmux send --workspace "$ws" --surface "$surface" "$msg\n" 2>&1)"
  _rc=$?
  CMUX_NUDGE_RAW_RC="$_rc"
  CMUX_NUDGE_RAW_ERR="$(printf '%s' "$_err" | tr '\r\n' ' ')"
  if [ "$_rc" -ne 0 ]; then
    CMUX_NUDGE_ENTER_ATTEMPTED=1
    _e2="$(cmux send --workspace "$ws" --surface "$surface" '\n' 2>&1)"
    _r2=$?
    CMUX_NUDGE_ENTER_RC="$_r2"
    CMUX_NUDGE_ENTER_ERR="$(printf '%s' "$_e2" | tr '\r\n' ' ')"
  fi
  case "$_checker_broken" in
    "${_tenv}"*)
      CMUX_NUDGE_VERDICT="BAD-VERIFY-TIMEOUT"
      _cause="${_tenv} rejected: $_checker_broken"
      ;;
    *)
      CMUX_NUDGE_VERDICT="NO-USABLE-CHECKER"
      _cause="payload checker unavailable: $_checker_broken"
      ;;
  esac
  CMUX_NUDGE_DELIVERED="UNVERIFIED"
  if [ "${_rc:-1}" -ne 0 ] && [ -n "$CMUX_NUDGE_RAW_ERR" ]; then
    _cause="$_cause; cmux=[$(printf '%s' "$CMUX_NUDGE_RAW_ERR" | tail -c 200)]"
  fi
  CMUX_NUDGE_VDIAG=" diag=[$_cause] rc=${_rc:-?}"
  return 0
}
