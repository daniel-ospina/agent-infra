#!/usr/bin/env bash
# box-status.test.sh — agent-infra#3403: pins box-status.sh's --help / header output contract
# against its live stdout/stderr and exit codes (exit 0 six lines including ref:, exit 2 arms,
# busy role lock grammar, and non-vacuity mutant). Hermetic; Bash 3.2 & macOS/Linux portable.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
BOX="$HERE/box-status.sh"

PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); printf '  [PASS] %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
ck() { if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1"; fi; }

[ -f "$BOX" ] || { printf 'missing %s\n' "$BOX" >&2; exit 2; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/box-status-test.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/home" "$TMP/o/state/roles" "$TMP/harness/scripts/orchestrator-harness" "$TMP/nonharness"

# Stub ps: prepended to PATH so system tools (git, awk, sed, tr, stat, date, kill, ...) remain intact.
cat > "$TMP/bin/ps" <<'EOF'
#!/usr/bin/env bash
mode="${STUB_PS_MODE:-idle}"
case "$mode" in
  empty)
    exit 0
    ;;
  multi)
    if [ "${1:-}" = "-p" ]; then
      case "${2:-}" in
        3999991) printf 'bash /nonexistent/a/orch-loop.sh\n' ;;
        3999992) printf 'bash /nonexistent/b/orch-loop.sh\n' ;;
      esac
    else
      printf '  3999991 bash /nonexistent/a/orch-loop.sh\n'
      printf '  3999992 bash /nonexistent/b/orch-loop.sh\n'
    fi
    ;;
  idle|*)
    if [ "${1:-}" = "-p" ]; then
      printf '\n'
    else
      printf '  1 sleep 1\n'
    fi
    ;;
esac
EOF
chmod 0755 "$TMP/bin/ps"

# Real harness git fixture carrying tracked scripts/orchestrator-harness/box-status.sh.
cp "$BOX" "$TMP/harness/scripts/orchestrator-harness/box-status.sh"
git -C "$TMP/harness" init --quiet -b main
git -C "$TMP/harness" config user.email test@example.invalid
git -C "$TMP/harness" config user.name test
git -C "$TMP/harness" add scripts/orchestrator-harness/box-status.sh
git -C "$TMP/harness" commit --quiet -m "harness fixture"
HEAD_SHA="$(git -C "$TMP/harness" rev-parse HEAD)"
HEAD12="$(printf '%s' "$HEAD_SHA" | cut -c1-12)"
git -C "$TMP/harness" update-ref refs/remotes/origin/main "$HEAD_SHA"

# Non-harness git fixture (checkout without scripts/orchestrator-harness/box-status.sh).
git -C "$TMP/nonharness" init --quiet -b main
git -C "$TMP/nonharness" config user.email test@example.invalid
git -C "$TMP/nonharness" config user.name test
: > "$TMP/nonharness/README"
git -C "$TMP/nonharness" add README
git -C "$TMP/nonharness" commit --quiet -m "non-harness fixture"

printf '%s\n' "$HEAD_SHA" > "$TMP/pin"

run_probe() {
  local script_path="$1" ps_mode="$2" pin_file="$3" err_file="$4"
  shift 4
  env -u REPO -u HARNESS_REPO -u HARNESS_PIN \
      -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
      -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_COMMON_DIR \
      HOME="$TMP/home" \
      HARNESS_PIN="$pin_file" \
      STUB_PS_MODE="$ps_mode" \
      PATH="$TMP/bin:$PATH" \
      bash "$script_path" "$@" 2>"$err_file"
}

prefixes_of_stdout() {
  awk -F: 'NF{print $1 ":"}'
}

emits_prefixes_of_help() {
  awk '
    /^Emits/{in_emits=1; next}
    in_emits && /^$/{exit}
    in_emits && /^  [a-z]+:/{
      sub(/^  /, "", $0)
      split($0, a, ":")
      print a[1] ":"
    }
  '
}

check_help_vs_exit0_parity() {
  local script_path="$1" label="$2"
  local help_out h_out live_out help_prefixes live_prefixes live_rc

  help_out="$(bash "$script_path" --help 2>/dev/null)" || return 1
  h_out="$(bash "$script_path" -h 2>/dev/null)" || return 1
  [ "$help_out" = "$h_out" ] || { printf '    %s: -h != --help\n' "$label" >&2; return 1; }

  live_rc=0
  live_out="$(run_probe "$script_path" idle "$TMP/pin" "$TMP/parity.err" --o "$TMP/o" --repo "$TMP/harness")" || live_rc=$?
  [ "$live_rc" -eq 0 ] || { printf '    %s: expected rc=0, got %s\n' "$label" "$live_rc" >&2; return 1; }

  help_prefixes="$(printf '%s\n' "$help_out" | emits_prefixes_of_help | tr '\n' ' ')"
  live_prefixes="$(printf '%s\n' "$live_out" | prefixes_of_stdout | tr '\n' ' ')"
  [ "$help_prefixes" = "$live_prefixes" ] || {
    printf '    %s: Emits prefixes [%s] != live stdout [%s]\n' "$label" "$help_prefixes" "$live_prefixes" >&2
    return 1
  }

  case "$help_out" in
    *"six machine-parsable lines"*) ;;
    *) printf '    %s: missing "six machine-parsable lines"\n' "$label" >&2; return 1 ;;
  esac
  case "$help_out" in
    *"five machine-parsable"*) printf '    %s: still claims five machine-parsable\n' "$label" >&2; return 1 ;;
  esac
  return 0
}

printf '=== Case 1: Exit-0 6-line live output + --help/-h parity ===\n'
out1=""; rc1=0
out1="$(run_probe "$BOX" idle "$TMP/pin" "$TMP/case1.err" --o "$TMP/o" --repo "$TMP/harness")" || rc1=$?
ck "exit 0 on healthy harness fixture" "$([ "$rc1" -eq 0 ] && echo 0 || echo 1)"
n1="$(printf '%s\n' "$out1" | awk 'END{print NR}')"
ck "exit 0 emits exactly 6 lines (got $n1)" "$([ "$n1" -eq 6 ] && echo 0 || echo 1)"
pfx1="$(printf '%s\n' "$out1" | prefixes_of_stdout | tr '\n' ' ')"
ck "ordered exit-0 prefixes match harness/stamp/ref/controller/running/roles" \
   "$([ "$pfx1" = "harness: stamp: ref: controller: running: roles: " ] && echo 0 || echo 1)"
ck "exit 0 emits ref: origin/main=$HEAD12" \
   "$(grep -Fx "ref: origin/main=$HEAD12" <<<"$out1" >/dev/null 2>&1 && echo 0 || echo 1)"
ck "exit 0 emits controller: STOPPED" \
   "$(grep -Fx "controller: STOPPED" <<<"$out1" >/dev/null 2>&1 && echo 0 || echo 1)"
ck "exit 0 emits running: NONE" \
   "$(grep -Fx "running: NONE" <<<"$out1" >/dev/null 2>&1 && echo 0 || echo 1)"
ck "exit 0 emits roles: idle" \
   "$(grep -Fx "roles: idle" <<<"$out1" >/dev/null 2>&1 && echo 0 || echo 1)"

parity_rc=0
check_help_vs_exit0_parity "$BOX" "shipped" || parity_rc=$?
ck "--help / -h Emits block matches live 6-line output and says six lines" "$parity_rc"

help_txt="$(bash "$BOX" --help)"
ck "--help does not advertise controller UNKNOWN" \
   "$(! grep -E 'controller:.*UNKNOWN' <<<"$help_txt" >/dev/null 2>&1 && echo 0 || echo 1)"
ck "--help documents <none>, UNRESOLVED, omitted ref: on exit 2, and busy <role>" \
   "$(grep -F '<none> [unknown] source=none' <<<"$help_txt" >/dev/null 2>&1 \
      && grep -F 'UNRESOLVED (<reason>)' <<<"$help_txt" >/dev/null 2>&1 \
      && grep -F 'busy <role>(pid=<p>,age=<n|?>s)' <<<"$help_txt" >/dev/null 2>&1 \
      && ! grep -F 'busy:<role>' <<<"$help_txt" >/dev/null 2>&1 \
      && grep -F 'omitted' <<<"$help_txt" >/dev/null 2>&1 \
      && echo 0 || echo 1)"

printf '=== Case 2: Live busy role locks & multi-controller comma pids ===\n'
mkdir -p "$TMP/o/state/roles/.reap.lock" "$TMP/o/state/roles/.merge.lock"
printf '%s|test-reap\n' "$$" > "$TMP/o/state/roles/.reap.lock/own"
printf '%s|test-merge\n' "$$" > "$TMP/o/state/roles/.merge.lock/own"
out2=""; rc2=0
out2="$(run_probe "$BOX" multi "$TMP/pin" "$TMP/case2.err" --o "$TMP/o" --repo "$TMP/harness")" || rc2=$?
rm -rf "$TMP/o/state/roles/.reap.lock" "$TMP/o/state/roles/.merge.lock"
ck "case 2 exits 0" "$([ "$rc2" -eq 0 ] && echo 0 || echo 1)"
ck "busy role locks emit space-separated busy <role>(pid=...,age=...s) without busy:" \
   "$(grep -E '^roles: busy [a-z]+\(pid=[0-9]+,age=([0-9]+|\?)s\)( [a-z]+\(pid=[0-9]+,age=([0-9]+|\?)s\))+$' <<<"$out2" >/dev/null 2>&1 && echo 0 || echo 1)"
ck "multiple controller pids are comma-joined in RUNNING(pid pidA,pidB)" \
   "$(grep -Fx 'controller: RUNNING(pid 3999991,3999992)' <<<"$out2" >/dev/null 2>&1 && echo 0 || echo 1)"

printf '=== Case 3: Exit 2 Arm A — ref: UNRESOLVED (<reason>) (6 lines) ===\n'
out3=""; rc3=0
out3="$(run_probe "$BOX" idle "$TMP/pin" "$TMP/case3.err" --o "$TMP/o" --repo "$TMP/nonharness")" || rc3=$?
ck "non-harness --repo exits 2" "$([ "$rc3" -eq 2 ] && echo 0 || echo 1)"
n3="$(printf '%s\n' "$out3" | awk 'END{print NR}')"
ck "non-harness --repo still emits 6 lines (got $n3)" "$([ "$n3" -eq 6 ] && echo 0 || echo 1)"
pfx3="$(printf '%s\n' "$out3" | prefixes_of_stdout | tr '\n' ' ')"
ck "non-harness --repo keeps ref: between stamp: and controller:" \
   "$([ "$pfx3" = "harness: stamp: ref: controller: running: roles: " ] && echo 0 || echo 1)"
ck "non-harness --repo prints ref: UNRESOLVED (--repo: ...)" \
   "$(grep -E '^ref: UNRESOLVED \(--repo: ' <<<"$out3" >/dev/null 2>&1 && echo 0 || echo 1)"

printf '=== Case 4: Exit 2 Arm B — omitted ref: when --ref unresolved on valid harness repo (5 lines) ===\n'
out4=""; rc4=0
out4="$(run_probe "$BOX" idle "$TMP/pin" "$TMP/case4.err" --o "$TMP/o" --repo "$TMP/harness" --ref refs/heads/does-not-exist)" || rc4=$?
ck "unresolved --ref on valid harness repo exits 2" "$([ "$rc4" -eq 2 ] && echo 0 || echo 1)"
n4="$(printf '%s\n' "$out4" | awk 'END{print NR}')"
ck "unresolved --ref omits ref: and emits 5 lines (got $n4)" "$([ "$n4" -eq 5 ] && echo 0 || echo 1)"
pfx4="$(printf '%s\n' "$out4" | prefixes_of_stdout | tr '\n' ' ')"
ck "5-line exit-2 prefixes omit ref:" \
   "$([ "$pfx4" = "harness: stamp: controller: running: roles: " ] && echo 0 || echo 1)"

printf '=== Case 5: Exit 2 Arm C — empty identity (<none>) WITH resolved ref: (6 lines) ===\n'
out5=""; rc5=0
out5="$(run_probe "$BOX" idle "$TMP/missing-pin" "$TMP/case5.err" --o "$TMP/o" --repo "$TMP/harness")" || rc5=$?
ck "empty harness identity exits 2" "$([ "$rc5" -eq 2 ] && echo 0 || echo 1)"
n5="$(printf '%s\n' "$out5" | awk 'END{print NR}')"
ck "empty identity with resolved ref emits 6 lines (got $n5)" "$([ "$n5" -eq 6 ] && echo 0 || echo 1)"
ck "empty identity prints harness: <none> [unknown] source=none and ref: origin/main=$HEAD12" \
   "$(grep -Fx 'harness: <none> [unknown] source=none' <<<"$out5" >/dev/null 2>&1 \
      && grep -Fx "ref: origin/main=$HEAD12" <<<"$out5" >/dev/null 2>&1 \
      && echo 0 || echo 1)"

printf '=== Case 6: Exit 2 Arm D — unreadable ps (0 stdout lines + stderr CANNOT VERIFY) ===\n'
out6=""; rc6=0
out6="$(run_probe "$BOX" empty "$TMP/pin" "$TMP/case6.err" --o "$TMP/o" --repo "$TMP/harness")" || rc6=$?
err6="$(cat "$TMP/case6.err" 2>/dev/null || true)"
ck "empty ps exits 2" "$([ "$rc6" -eq 2 ] && echo 0 || echo 1)"
ck "empty ps emits 0 stdout bytes and no UNKNOWN" \
   "$([ -z "$out6" ] && ! grep -F 'UNKNOWN' <<<"$out6" >/dev/null 2>&1 && echo 0 || echo 1)"
ck "empty ps explains CANNOT VERIFY on stderr" \
   "$(grep -F 'CANNOT VERIFY' <<<"$err6" >/dev/null 2>&1 && echo 0 || echo 1)"

printf '=== Case 7: Non-vacuity mutant — reverting to pre-#3403 5-line header fails parity check ===\n'
awk '
  /^# Emits/ {
    print "# role-pass state, in five machine-parsable lines."
    print "# Emits:"
    print "#   harness: <sha12> [current|behind|ahead|diverged|unknown] source=<pin|stamp|none>"
    print "#   stamp: <sha12|UNRECORDED>    pin: <sha12|EMPTY>"
    print "#   controller: RUNNING(pid <p>) | STOPPED | UNKNOWN"
    print "#   running: <sha12> | NONE | UNREADABLE | MIXED"
    print "#   roles: idle | busy:<role>(pid=<p>,age=<s>) …"
    print "#"
    skip=1; next
  }
  skip && /^# Exit:/ { skip=0 }
  skip { next }
  { gsub(/in six machine-parsable lines \(on exit 0\)\./, "in five machine-parsable lines."); print }
' "$BOX" > "$TMP/mutant-box-status.sh"
mut_rc=0
check_help_vs_exit0_parity "$TMP/mutant-box-status.sh" "mutant" >/dev/null 2>&1 || mut_rc=$?
ck "mutant reverting header to pre-#3403 5-line Emits fails parity helper (non-vacuous)" \
   "$([ "$mut_rc" -ne 0 ] && echo 0 || echo 1)"

printf '\nRESULT: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
