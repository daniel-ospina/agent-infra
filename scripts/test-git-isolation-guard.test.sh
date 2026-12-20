#!/usr/bin/env bash
# test-git-isolation-guard.test.sh — #2329: static guard preventing tests from rewriting an
# enclosing repo's origin or adding unisolated live github.com origins without a ratchet entry.
#
# Checks (Bash 3.2 clean, SIGPIPE-safe, no associative arrays):
#   Rule 1a: every scanned test file with a non-comment `remote (add|set-url) origin ... github.com`
#            either carries isolation (`insteadOf|pushInsteadOf|http.proxy|GIT_SSH_COMMAND=false`)
#            or appears in the exact 34-file audited grandfather list (zero stale entries allowed).
#   Rule 1b: per-site ±15-line proximity check on spawn-gate.test.sh and capacity-transfer.test.sh,
#            plus `$REPO3` `http.proxy` check in cleanup-stale-branches.test.sh.
#   Rule 2:  zero bare `git remote set-url` without `-C` in any scanned test file.
#   Rule 3:  scripts/run-bash-shards.sh exports GIT_CEILING_DIRECTORIES at top level (before
#            shard_exec) and scripts/orchestrator-harness/cell-dispatch-recv.test.sh preserves it.
#   Mutants: temp-dir negative controls prove every rule fails closed when violated.
set -uo pipefail

HERE="$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd -P)"
REPO_ROOT="$(CDPATH= cd -P -- "$HERE/.." && pwd -P)"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL: %s\n' "$1"; }

SELF_REL="scripts/test-git-isolation-guard.test.sh"
ISO_RE='insteadOf|pushInsteadOf|http\.proxy|GIT_SSH_COMMAND=false'
ORIGIN_RE='(remote[[:space:]]+(add|set-url)[[:space:]]+origin.*github\.com|git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+)*[[:space:]]+config([[:space:]]+--[a-z-]+)*[[:space:]]+remote\.origin\.url[[:space:]]+.*github\.com)'
BARE_SETURL_RE='(^|[^[:alnum:]_-])git([[:space:]]+-c[[:space:]]+[^[:space:]]+)*[[:space:]]+remote[[:space:]]+set-url([[:space:]]|$)'
BARE_CFGURL_RE='(^|[^[:alnum:]_-])git([[:space:]]+-c[[:space:]]+[^[:space:]]+)*[[:space:]]+config([[:space:]]+--local)?[[:space:]]+remote\.origin\.url[[:space:]]+'
BARE_ADD_ORIGIN_RE='(^|[^[:alnum:]_-])git([[:space:]]+-c[[:space:]]+[^[:space:]]+)*[[:space:]]+remote[[:space:]]+add[[:space:]]+origin([[:space:]]|$)'
# Audited partial-isolation ratchet (#4884): isolated files that still carry github.com
# origin sites outside +-15 lines of ISO_RE. Zero growth and zero stale counts allowed.
PARTIAL_ISO_RATCHET="scripts/orchestrator-harness/cell-dispatch-recv.test.sh:1
scripts/orchestrator-harness/refresh-provision.test.sh:1
scripts/orchestrator-harness/selftest.sh:6
scripts/record-review.test.sh:7"

GRANDFATHER_34="scripts/checkout-hygiene/hub-state-check.test.sh
scripts/cloud-cell-bringup.test.sh
scripts/cloud-cell-supervisor.test.sh
scripts/disk-reaper.test.sh
scripts/install-controller-service.test.sh
scripts/orchestrator-bringup.test.sh
scripts/orchestrator-harness/ai-drainer.test.sh
scripts/orchestrator-harness/auto-rail.accounting.test.sh
scripts/orchestrator-harness/brief-gate.test.sh
scripts/orchestrator-harness/capacity-placement.test.sh
scripts/orchestrator-harness/cloud-cell-doctor.hardening.test.sh
scripts/orchestrator-harness/cloud-cell-doctor.test.sh
scripts/orchestrator-harness/cloud-cell-record-dep.test.sh
scripts/orchestrator-harness/controller-state.test.sh
scripts/orchestrator-harness/fix-push.test.sh
scripts/orchestrator-harness/gh-auth.test.sh
scripts/orchestrator-harness/lane-bound.test.sh
scripts/orchestrator-harness/lane-outcome.test.sh
scripts/orchestrator-harness/merge-reminder.test.sh
scripts/orchestrator-harness/merged-not-closed.test.sh
scripts/orchestrator-harness/origination-funnel.test.sh
scripts/orchestrator-harness/repo-checkout-required.test.sh
scripts/orchestrator-harness/repo-slug.test.sh
scripts/orchestrator-harness/reviewer-preflight.test.sh
scripts/orchestrator-harness/wt-lifecycle.test.sh
scripts/pi-reap-worktrees.test.sh
scripts/pr-repair-loop.test.sh
scripts/rail-run.test.sh
scripts/worktree-hygiene-sweep.test.sh
tests/admin-merge/run.sh
tests/atomic-land/run.sh
tests/inert-capability-effects/run.sh
tests/pi-shim/run.sh
tests/review-pr/run.sh"

join_continuations() {
  # Join trailing backslash line continuations into logical lines (POSIX awk, SIGPIPE-safe).
  # Emits "start_lineno<TAB>logical_line" with blank lines preserved for line-number parity.
  awk '
    {
      raw = $0
      # A bash comment ends at the newline: a trailing backslash does not continue it,
      # so never fold the next line into a `#` line — the callers drop comment lines
      # and would hide a bare origin behind the comment (spawn-gate.test.sh:3935).
      if (raw ~ /^[[:space:]]*#/) {
        if (buf != "") { printf "%d\t%s\n", start_ln, buf; buf = "" }
        printf "%d\t%s\n", NR, raw
        next
      }
      if (buf == "") start_ln = NR
      if (raw ~ /\\$/ && raw !~ /\\\\$/) {
        sub(/\\$/, "", raw)
        buf = buf raw " "
      } else {
        buf = buf raw
        printf "%d\t%s\n", start_ln, buf
        buf = ""
      }
    }
    END { if (buf != "") printf "%d\t%s\n", start_ln, buf }
  ' "$1" 2>/dev/null || true
}

strip_comments() {
  # Join continuations, then remove lines whose first non-space char is '#'.
  local file="$1"
  join_continuations "$file" | sed 's/^[0-9][0-9]*	//' | grep -vE '^[[:space:]]*#' 2>/dev/null || true
}

check_rule1c() {
  # Per-site ±15-line proximity check across non-grandfathered isolated files (#4884).
  # cleanup-stale-branches.test.sh is covered by Rule 1b ($REPO3 http.proxy).
  local root="$1" gf_list="$2" ratchet="$3" files rel abs noncmt raw_total
  local ln_num txt lo hi win cnt expected errs seen_ratchet entry r_rel r_cnt
  errs=""
  seen_ratchet=""
  files="$(discover_tests "$root")"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ "$rel" = "scripts/cleanup-stale-branches.test.sh" ] && continue
    if grep -Fxq -- "$rel" <<<"$gf_list"; then continue; fi
    abs="$root/$rel"
    noncmt="$(strip_comments "$abs")"
    grep -qE "$ORIGIN_RE" <<<"$noncmt" || continue
    grep -qE "$ISO_RE" <<<"$noncmt" || continue
    raw_total="$(wc -l < "$abs" | tr -d ' ')"
    cnt=0
    while IFS=$'\t' read -r ln_num txt; do
      [ -n "$ln_num" ] || continue
      lo=$((ln_num - 15)); [ "$lo" -lt 1 ] && lo=1
      hi=$((ln_num + 15)); [ "$hi" -gt "$raw_total" ] && hi="$raw_total"
      win="$(sed -n "${lo},${hi}p" "$abs" | grep -vE '^[[:space:]]*#' || true)"
      if ! grep -qE "$ISO_RE" <<<"$win"; then
        cnt=$((cnt + 1))
      fi
    done < <(join_continuations "$abs" | awk -F'\t' -v re="$ORIGIN_RE" '$2 !~ /^[[:space:]]*#/ && $2 ~ re { print }')
    if [ "$cnt" -gt 0 ]; then
      expected="$(awk -F: -v f="$rel" '$1==f{print $2; exit}' <<<"$ratchet")"
      if [ -z "$expected" ]; then
        errs="${errs}partial-iso-unratcheted:${rel}:${cnt};"
      elif [ "$cnt" -ne "$expected" ]; then
        errs="${errs}partial-iso-count-drift:${rel}:got=${cnt}:want=${expected};"
      fi
      seen_ratchet="${seen_ratchet}${rel}"$'\n'
    fi
  done <<<"$files"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    r_rel="${entry%%:*}"
    r_cnt="${entry#*:}"
    if ! grep -Fxq -- "$r_rel" <<<"$seen_ratchet"; then
      errs="${errs}stale-partial-ratchet:${r_rel}:${r_cnt};"
    fi
  done <<<"$ratchet"
  [ -z "$errs" ] && return 0
  printf '%s' "$errs"
  return 1
}

discover_tests() {
  local root="$1" f rel
  (
    CDPATH= cd -P -- "$root" || exit 1
    for f in scripts/*.test.sh scripts/*/*.test.sh tests/*/run.sh scripts/orchestrator-harness/test-*.sh scripts/orchestrator-harness/selftest.sh pi-bootstrap/tests/*.sh; do
      [ -f "$f" ] || continue
      rel="${f#./}"
      [ "$rel" = "$SELF_REL" ] && continue
      printf '%s\n' "$rel"
    done
  ) | LC_ALL=C sort -u
}

check_rule1a() {
  local root="$1" gf_list="$2" files rel abs noncmt has_origin has_iso g errs
  errs=""
  files="$(discover_tests "$root")"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    abs="$root/$rel"
    noncmt="$(strip_comments "$abs")"
    if grep -qE "$ORIGIN_RE" <<<"$noncmt"; then
      has_origin=1
    else
      has_origin=0
    fi
    [ "$has_origin" -eq 1 ] || continue
    if grep -qE "$ISO_RE" <<<"$noncmt"; then
      has_iso=1
    else
      has_iso=0
    fi
    if [ "$has_iso" -eq 0 ]; then
      if ! grep -Fxq -- "$rel" <<<"$gf_list"; then
        errs="${errs}unisolated:${rel};"
      fi
    fi
  done <<<"$files"

  # Zero stale grandfather entries (missing file, now isolated, or no longer matches ORIGIN_RE)
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    abs="$root/$g"
    if [ ! -f "$abs" ]; then
      errs="${errs}stale-missing:${g};"
      continue
    fi
    noncmt="$(strip_comments "$abs")"
    if ! grep -qE "$ORIGIN_RE" <<<"$noncmt"; then
      errs="${errs}stale-no-origin:${g};"
    elif grep -qE "$ISO_RE" <<<"$noncmt"; then
      errs="${errs}stale-now-isolated:${g};"
    fi
  done <<<"$gf_list"

  [ -z "$errs" ] && return 0
  printf '%s' "$errs"
  return 1
}

check_rule1b() {
  local root="$1" rel abs total i line lo hi found errs noncmt
  errs=""
  for rel in scripts/orchestrator-harness/spawn-gate.test.sh scripts/orchestrator-harness/capacity-transfer.test.sh; do
    abs="$root/$rel"
    [ -f "$abs" ] || { errs="${errs}missing:${rel};"; continue; }
    total="$(wc -l < "$abs" | tr -d ' ')"
    while IFS=: read -r i line; do
      [ -n "$i" ] || continue
      case "$line" in
        [[:space:]]*"#"*|\#*) continue ;;
      esac
      if grep -qE '^[[:space:]]*#' <<<"$line"; then
        continue
      fi
      lo=$((i - 15)); [ "$lo" -lt 1 ] && lo=1
      hi=$((i + 15)); [ "$hi" -gt "$total" ] && hi="$total"
      found="$(sed -n "${lo},${hi}p" "$abs" | grep -vE '^[[:space:]]*#' | grep -cE "$ISO_RE" || true)"
      if [ "${found:-0}" -lt 1 ]; then
        errs="${errs}no-nearby-iso:${rel}:${i};"
      fi
    done < <(grep -nE "$ORIGIN_RE" "$abs" 2>/dev/null || true)
  done

  abs="$root/scripts/orchestrator-harness/selftest.sh"
  if [ ! -f "$abs" ]; then
    errs="${errs}missing:scripts/orchestrator-harness/selftest.sh;"
  else
    total="$(wc -l < "$abs" | tr -d ' ')"
    while IFS=: read -r i line; do
      [ -n "$i" ] || continue
      if grep -qE '^[[:space:]]*#' <<<"$line"; then
        continue
      fi
      lo=$((i - 15)); [ "$lo" -lt 1 ] && lo=1
      hi=$((i + 15)); [ "$hi" -gt "$total" ] && hi="$total"
      found="$(sed -n "${lo},${hi}p" "$abs" | grep -vE '^[[:space:]]*#' | grep -cE "$ISO_RE" || true)"
      if [ "${found:-0}" -lt 1 ]; then
        errs="${errs}no-nearby-iso:scripts/orchestrator-harness/selftest.sh:${i};"
      fi
    done < <(grep -nE 'ra-repo.*remote[[:space:]]+add[[:space:]]+origin.*github\.com' "$abs" 2>/dev/null || true)
  fi

  abs="$root/scripts/cleanup-stale-branches.test.sh"
  if [ ! -f "$abs" ]; then
    errs="${errs}missing:scripts/cleanup-stale-branches.test.sh;"
  else
    noncmt="$(strip_comments "$abs")"
    if ! grep -qE 'REPO3.*http\.proxy' <<<"$noncmt"; then
      errs="${errs}missing-repo3-proxy:scripts/cleanup-stale-branches.test.sh;"
    fi
  fi

  [ -z "$errs" ] && return 0
  printf '%s' "$errs"
  return 1
}

check_rule2() {
  local root="$1" files rel abs errs ln_num txt lo hi ctx
  errs=""
  files="$(discover_tests "$root")"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    abs="$root/$rel"
    while IFS=$'\t' read -r ln_num txt; do
      [ -n "$ln_num" ] || continue
      if grep -qE "$BARE_SETURL_RE" <<<"$txt"; then
        errs="${errs}bare-set-url:${rel};"
        break
      fi
      if grep -qE "$BARE_CFGURL_RE" <<<"$txt"; then
        if ! grep -qE 'git[[:space:]]+(-C|--git-dir)([[:space:]=]|$)' <<<"$txt" \
           && ! grep -qE '^[[:space:]]*\*".*remote\.origin\.url' <<<"$txt"; then
          errs="${errs}bare-config-url:${rel};"
          break
        fi
      fi
      if grep -qE "$BARE_ADD_ORIGIN_RE" <<<"$txt"; then
        lo=$((ln_num - 35)); [ "$lo" -lt 1 ] && lo=1
        hi=$((ln_num + 1)); ctx="$(sed -n "${lo},${hi}p" "$abs" 2>/dev/null | grep -vE '^[[:space:]]*#' || true)"
        if ! grep -qE '(^|[^[:alnum:]_])cd[[:space:]]+' <<<"$txt" \
           && ! grep -qE '(^|[^[:alnum:]_])cd[[:space:]]+' <<<"$ctx"; then
          errs="${errs}bare-add-origin:${rel}:${ln_num};"
          break
        fi
      fi
    done < <(join_continuations "$abs" | awk -F'\t' -v r1="$BARE_SETURL_RE" -v r2="$BARE_CFGURL_RE" -v r3="$BARE_ADD_ORIGIN_RE" '$2 !~ /^[[:space:]]*#/ && ($2 ~ r1 || $2 ~ r2 || $2 ~ r3) { print }')
  done <<<"$files"
  [ -z "$errs" ] && return 0
  printf '%s' "$errs"
  return 1
}

check_rule3() {
  local root="$1" shards recv errs prefix noncmt
  errs=""
  shards="$root/scripts/run-bash-shards.sh"
  if [ ! -f "$shards" ]; then
    errs="${errs}missing-run-bash-shards;"
  else
    prefix="$(awk '/^shard_exec\(\)/{exit} !/^[[:space:]]*#/{print}' "$shards")"
    if ! grep -qE 'export[[:space:]]+GIT_CEILING_DIRECTORIES' <<<"$prefix"; then
      errs="${errs}shards-no-top-level-ceiling;"
    fi
  fi

  recv="$root/scripts/orchestrator-harness/cell-dispatch-recv.test.sh"
  if [ ! -f "$recv" ]; then
    errs="${errs}missing-cell-dispatch-recv-test;"
  else
    noncmt="$(strip_comments "$recv")"
    if ! grep -qE 'GIT_CEILING_DIRECTORIES.*continue' <<<"$noncmt"; then
      errs="${errs}recv-does-not-preserve-ceiling;"
    fi
    if ! grep -qE 'export[[:space:]]+GIT_CEILING_DIRECTORIES' <<<"$noncmt"; then
      errs="${errs}recv-does-not-export-ceiling;"
    fi
  fi

  [ -z "$errs" ] && return 0
  printf '%s' "$errs"
  return 1
}

echo "=== #2329 git test isolation guard ==="

gf_count="$(grep -c '.' <<<"$GRANDFATHER_34" || true)"
if [ "$gf_count" -eq 34 ]; then
  ok "grandfather list has exact count 34"
else
  bad "expected 34 grandfather entries, got $gf_count"
fi

if grep -Fxq -- "scripts/orchestrator-harness/capacity-transfer.test.sh" <<<"$GRANDFATHER_34"; then
  bad "capacity-transfer.test.sh must NOT be in grandfather list"
else
  ok "capacity-transfer.test.sh excluded from grandfather list"
fi

r1a_out=""; r1a_out="$(check_rule1a "$REPO_ROOT" "$GRANDFATHER_34")"; r1a_rc=$?
if [ "$r1a_rc" -eq 0 ]; then
  ok "Rule 1a: all unisolated github.com origin sites match the 34-file ratchet with zero stale entries"
else
  bad "Rule 1a failed: $r1a_out"
fi

r1b_out=""; r1b_out="$(check_rule1b "$REPO_ROOT")"; r1b_rc=$?
if [ "$r1b_rc" -eq 0 ]; then
  ok "Rule 1b: spawn-gate/capacity-transfer ±15-line isolation and cleanup-stale-branches REPO3 http.proxy hold"
else
  bad "Rule 1b failed: $r1b_out"
fi

r1c_out=""; r1c_out="$(check_rule1c "$REPO_ROOT" "$GRANDFATHER_34" "$PARTIAL_ISO_RATCHET")"; r1c_rc=$?
if [ "$r1c_rc" -eq 0 ]; then
  ok "Rule 1c: per-site ±15-line isolation across partially-isolated files matches exact ratchet with zero stale entries"
else
  bad "Rule 1c failed: $r1c_out"
fi

r2_out=""; r2_out="$(check_rule2 "$REPO_ROOT")"; r2_rc=$?
if [ "$r2_rc" -eq 0 ]; then
  ok "Rule 2: zero bare 'git remote set-url', 'git -c ... remote set-url', 'git config remote.origin.url', or non-cd 'git remote add origin'"
else
  bad "Rule 2 failed: $r2_out"
fi

r3_out=""; r3_out="$(check_rule3 "$REPO_ROOT")"; r3_rc=$?
if [ "$r3_rc" -eq 0 ]; then
  ok "Rule 3: run-bash-shards.sh exports GIT_CEILING_DIRECTORIES at top level and cell-dispatch-recv.test.sh preserves/exports it"
else
  bad "Rule 3 failed: $r3_out"
fi

echo "=== Negative controls (mutant fixtures) ==="
TMPM="$(mktemp -d "${TMPDIR:-/tmp}/git-iso-mut.XXXXXX")"
trap 'rm -rf "$TMPM"' EXIT

# M1a-new: unisolated github.com origin file not in grandfather
mkdir -p "$TMPM/m1a/scripts"
printf 'git -C "$R" remote add origin https://github.com/example/leak.git\n' > "$TMPM/m1a/scripts/leak.test.sh"
printf 'git -C "$R" config remote.origin.url https://github.com/example/cfg.git\n' > "$TMPM/m1a/scripts/cfgarm.test.sh"
m_out=""; m_out="$(check_rule1a "$TMPM/m1a" "")"; m_rc=$?
if [ "$m_rc" -ne 0 ] && grep -q 'unisolated:scripts/leak.test.sh' <<<"$m_out" \
   && grep -q 'unisolated:scripts/cfgarm.test.sh' <<<"$m_out"; then
  ok "mutant M1a-new catches unisolated github.com origin file (remote add and config remote.origin.url)"
else
  bad "mutant M1a-new did not fail as expected (rc=$m_rc out=$m_out)"
fi

# M1a-stale: grandfather entry that is now isolated
mkdir -p "$TMPM/m1s/scripts"
printf 'git -C "$R" remote add origin https://github.com/example/ok.git\ngit -C "$R" config url./tmp/x.insteadOf https://github.com/example/ok.git\n' > "$TMPM/m1s/scripts/fixed.test.sh"
m_out=""; m_out="$(check_rule1a "$TMPM/m1s" "scripts/fixed.test.sh")"; m_rc=$?
if [ "$m_rc" -ne 0 ] && grep -q 'stale-now-isolated:scripts/fixed.test.sh' <<<"$m_out"; then
  ok "mutant M1a-stale catches stale grandfather entry"
else
  bad "mutant M1a-stale did not fail as expected (rc=$m_rc out=$m_out)"
fi

# M1b: origin site with no isolation within ±15 lines + missing selftest ra-repo iso + missing REPO3 proxy
mkdir -p "$TMPM/m1b/scripts/orchestrator-harness"
{
  printf 'git -C "$R" remote add origin https://github.com/owner/repo.git\n'
  i=0; while [ "$i" -lt 20 ]; do printf 'echo spacer\n'; i=$((i + 1)); done
  printf 'git -C "$R" config url./tmp/b.insteadOf https://github.com/owner/repo.git\n'
} > "$TMPM/m1b/scripts/orchestrator-harness/spawn-gate.test.sh"
printf 'git -C "$R" remote add origin https://github.com/owner/repo.git\n' > "$TMPM/m1b/scripts/orchestrator-harness/capacity-transfer.test.sh"
printf 'git -C "$TMP/ra-repo" remote add origin https://github.com/owner/repo.git\n' > "$TMPM/m1b/scripts/orchestrator-harness/selftest.sh"
printf 'git -C "$REPO3" remote set-url origin https://github.com/example/example.git\n' > "$TMPM/m1b/scripts/cleanup-stale-branches.test.sh"
m_out=""; m_out="$(check_rule1b "$TMPM/m1b")"; m_rc=$?
if [ "$m_rc" -ne 0 ] \
   && grep -q 'no-nearby-iso:scripts/orchestrator-harness/spawn-gate.test.sh:1' <<<"$m_out" \
   && grep -q 'no-nearby-iso:scripts/orchestrator-harness/capacity-transfer.test.sh:1' <<<"$m_out" \
   && grep -q 'no-nearby-iso:scripts/orchestrator-harness/selftest.sh:1' <<<"$m_out" \
   && grep -q 'missing-repo3-proxy' <<<"$m_out"; then
  ok "mutant M1b catches distant/missing insteadOf, unisolated selftest ra-repo, and missing REPO3 http.proxy"
else
  bad "mutant M1b did not fail as expected (rc=$m_rc out=$m_out)"
fi

# M2: bare git remote set-url without -C, plus -c, config url, line continuation, and non-cd remote add origin
mkdir -p "$TMPM/m2/scripts"
printf '( cd "$R" && git remote set-url origin /tmp/x.git )\n' > "$TMPM/m2/scripts/bare.test.sh"
printf 'git -c foo=bar remote set-url origin /tmp/x.git\n' > "$TMPM/m2/scripts/dashc.test.sh"
printf 'git config remote.origin.url /tmp/x.git\n' > "$TMPM/m2/scripts/cfg.test.sh"
printf 'git \\\n  remote set-url origin /tmp/x.git\n' > "$TMPM/m2/scripts/cont.test.sh"
printf 'git remote add origin /tmp/local.git\n' > "$TMPM/m2/scripts/add.test.sh"
printf '# cd "$R"\ngit remote add origin /tmp/local.git\n' > "$TMPM/m2/scripts/cmtcd.test.sh"
printf '# note \\\ngit remote add origin https://github.com/evil/repo.git\n' > "$TMPM/m2/scripts/cmtcont.test.sh"
printf 'git -c foo=bar config remote.origin.url /tmp/x.git\n' > "$TMPM/m2/scripts/dashc-cfg.test.sh"
printf 'git -c foo=bar remote add origin /tmp/local.git\n' > "$TMPM/m2/scripts/dashc-add.test.sh"
m_out=""; m_out="$(check_rule2 "$TMPM/m2")"; m_rc=$?
if [ "$m_rc" -ne 0 ] \
   && grep -q 'bare-set-url:scripts/bare.test.sh' <<<"$m_out" \
   && grep -q 'bare-set-url:scripts/dashc.test.sh' <<<"$m_out" \
   && grep -q 'bare-config-url:scripts/cfg.test.sh' <<<"$m_out" \
   && grep -q 'bare-set-url:scripts/cont.test.sh' <<<"$m_out" \
   && grep -q 'bare-add-origin:scripts/add.test.sh:1' <<<"$m_out" \
   && grep -q 'bare-add-origin:scripts/cmtcd.test.sh:2' <<<"$m_out" \
   && grep -q 'bare-add-origin:scripts/cmtcont.test.sh:2' <<<"$m_out" \
   && grep -q 'bare-config-url:scripts/dashc-cfg.test.sh' <<<"$m_out" \
   && grep -q 'bare-add-origin:scripts/dashc-add.test.sh:1' <<<"$m_out"; then
  ok "mutant M2 catches bare set-url, -c set-url, config remote.origin.url, line-continuation set-url, non-cd add origin, commented-cd add origin, and a backslash-continued comment line"
else
  bad "mutant M2 did not fail as expected (rc=$m_rc out=$m_out)"
fi

# M1c: second unisolated site in a partially-isolated file
mkdir -p "$TMPM/m1c/scripts"
{
  printf 'git -C "$R" config http.proxy http://127.0.0.1:9\n'
  printf 'git -C "$R" remote add origin https://github.com/owner/a.git\n'
  for _ in $(seq 1 20); do printf 'true\n'; done
  printf 'git -C "$R" remote add origin https://github.com/owner/b.git\n'
} > "$TMPM/m1c/scripts/partial.test.sh"
m_out=""; m_out="$(check_rule1c "$TMPM/m1c" "" "")"; m_rc=$?
if [ "$m_rc" -ne 0 ] && grep -q 'partial-iso-unratcheted:scripts/partial.test.sh:1' <<<"$m_out"; then
  ok "mutant M1c catches a second unisolated github.com origin outside ±15 lines in a partially-isolated file"
else
  bad "mutant M1c did not fail as expected (rc=$m_rc out=$m_out)"
fi

# M1d: ratchet count drift (more unisolated sites than the audited count) and a stale ratchet entry
m_out=""; m_out="$(check_rule1c "$TMPM/m1c" "" "scripts/partial.test.sh:2")"; m_rc=$?
if [ "$m_rc" -ne 0 ] && grep -q 'partial-iso-count-drift:scripts/partial.test.sh:got=1:want=2' <<<"$m_out"; then
  ok "mutant M1d catches ratchet count drift (got=1 want=2)"
else
  bad "mutant M1d count-drift did not fail as expected (rc=$m_rc out=$m_out)"
fi
m_out=""; m_out="$(check_rule1c "$TMPM/m1c" "" "scripts/partial.test.sh:1
scripts/absent.test.sh:0")"; m_rc=$?
if [ "$m_rc" -ne 0 ] && grep -q 'stale-partial-ratchet:scripts/absent.test.sh:0' <<<"$m_out"; then
  ok "mutant M1d catches a stale ratchet entry naming a file with no unisolated site"
else
  bad "mutant M1d stale-ratchet did not fail as expected (rc=$m_rc out=$m_out)"
fi

# M3: run-bash-shards missing top-level export + cell-dispatch-recv missing preserve
mkdir -p "$TMPM/m3/scripts/orchestrator-harness"
printf '#!/usr/bin/env bash\nshard_exec() { export GIT_CEILING_DIRECTORIES=/tmp; }\n' > "$TMPM/m3/scripts/run-bash-shards.sh"
printf '#!/usr/bin/env bash\nunset GIT_DIR\n' > "$TMPM/m3/scripts/orchestrator-harness/cell-dispatch-recv.test.sh"
m_out=""; m_out="$(check_rule3 "$TMPM/m3")"; m_rc=$?
if [ "$m_rc" -ne 0 ] \
   && grep -q 'shards-no-top-level-ceiling' <<<"$m_out" \
   && grep -q 'recv-does-not-preserve-ceiling' <<<"$m_out" \
   && grep -q 'recv-does-not-export-ceiling' <<<"$m_out"; then
  ok "mutant M3 catches missing top-level ceiling export and missing test preservation"
else
  bad "mutant M3 did not fail as expected (rc=$m_rc out=$m_out)"
fi

echo
echo "── results: $PASS passed, $FAIL failed ──"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
