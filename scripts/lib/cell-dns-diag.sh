#!/usr/bin/env bash
# cell-dns-diag.sh — shared read-only cell DNS/resolver diagnostic helper (#4414, Track 4 of #2833).
#
# Invoked by:
#   - scripts/cloud-cell-bringup.sh (advisory, after curl succeeds)
#   - scripts/orchestrator-harness/cloud-cell-doctor.sh (run_hygiene step 7c, automated WARN trip)
#
# Read-only by construction: NEVER mutates /etc/resolv.conf, /etc/hosts, or systemd-resolved.
# Graceful on macOS and stubbed-PATH test environments (reports skipped/UNMEASURED rather than
# fabricating a failure).
#
# Exit codes:
#   0  OK, skipped, or UNMEASURED (no proven resolver anomaly)
#   1  ANOMALY MEASURED (e.g., 0 nameservers in /etc/resolv.conf or configured host failed resolution)

set -u

CELL_DNS_DIAG_RESOLV_CONF="${CELL_DNS_DIAG_RESOLV_CONF:-/etc/resolv.conf}"
CELL_DNS_DIAG_HOSTS="${CELL_DNS_DIAG_HOSTS-api.deepseek.com github.com}"

cell_dns_diag_run() {
  local mode="${DOCTOR_DNS_DIAG:-on}"
  case "$mode" in
    0|off|no|false|none)
      echo "[dns-diag] skipped (DOCTOR_DNS_DIAG=$mode)"
      return 0
      ;;
  esac

  local anomaly=0 ns_list="" ns_count=0 line tok val
  if [ -r "$CELL_DNS_DIAG_RESOLV_CONF" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%%#*}"
      line="${line%%;*}"
      line="${line%$'\r'}"
      tok=""; val=""
      IFS=$' \t' read -r tok val _ <<<"$line"
      if [ "$tok" = "nameserver" ] && [ -n "$val" ]; then
        ns_list="${ns_list}${ns_list:+,}${val}"
        ns_count=$((ns_count + 1))
      fi
    done < "$CELL_DNS_DIAG_RESOLV_CONF"
    if [ "$ns_count" -eq 0 ]; then
      echo "[dns-diag] WARN resolv.conf=$CELL_DNS_DIAG_RESOLV_CONF nameservers=0 (no upstream nameserver configured)"
      anomaly=1
    else
      echo "[dns-diag] resolv.conf=$CELL_DNS_DIAG_RESOLV_CONF nameservers=$ns_count ($ns_list)"
    fi
  else
    echo "[dns-diag] UNMEASURED resolv.conf=$CELL_DNS_DIAG_RESOLV_CONF unreadable"
  fi

  if command -v resolvectl >/dev/null 2>&1; then
    local rs_out=""
    rs_out="$(resolvectl status 2>/dev/null | awk '
      /Current DNS Server:|DNS Servers:/ {
        gsub(/^[[:space:]]+/, ""); printf "%s; ", $0
      }' | sed 's/; $//')"
    if [ -n "$rs_out" ]; then
      echo "[dns-diag] resolvectl: $rs_out"
    else
      echo "[dns-diag] resolvectl: present (status empty/unmeasured)"
    fi
  else
    echo "[dns-diag] resolvectl: skipped (not installed)"
  fi

  if [ "${CELL_DNS_DIAG_HOSTS:-}" = "none" ] || [ -z "${CELL_DNS_DIAG_HOSTS:-}" ]; then
    echo "[dns-diag] hosts: skipped (CELL_DNS_DIAG_HOSTS=${CELL_DNS_DIAG_HOSTS:-empty})"
    return "$anomaly"
  fi

  local probe_tool=""
  if command -v getent >/dev/null 2>&1; then
    probe_tool="getent"
  elif command -v python3 >/dev/null 2>&1; then
    probe_tool="python3"
  fi

  if [ -z "$probe_tool" ]; then
    echo "[dns-diag] hosts: UNMEASURED (neither getent nor python3 on PATH)"
    return "$anomaly"
  fi

  local h ips
  while IFS= read -r h; do
    [ -n "$h" ] || continue
    ips=""
    if [ "$probe_tool" = "getent" ]; then
      ips="$(getent ahosts "$h" 2>/dev/null | awk '{print $1}' | sort -u | tr '\n' ',' | sed 's/,$//')"
    else
      ips="$(python3 -c 'import socket,sys
try:
    res=sorted({r[4][0] for r in socket.getaddrinfo(sys.argv[1], 443, type=socket.SOCK_STREAM)})
    print(",".join(res))
except Exception:
    sys.exit(1)
' "$h" 2>/dev/null)"
    fi
    if [ -n "$ips" ]; then
      echo "[dns-diag] resolve host=$h ok via=$probe_tool ips=$ips"
    else
      echo "[dns-diag] WARN resolve host=$h FAILED via=$probe_tool"
      anomaly=1
    fi
  done < <(printf '%s\n' "$CELL_DNS_DIAG_HOSTS" | tr ' \t\r' '\n\n\n')

  return "$anomaly"
}

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
  cell_dns_diag_run "$@"
fi
