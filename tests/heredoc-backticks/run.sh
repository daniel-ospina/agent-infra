#!/bin/bash
# shard: off runs in a dedicated job in BOTH lanes (ci.yml `heredoc-backticks`, ci-main.yml `heredoc-backticks-guard`) — a shard here would be a second run site (#2439), and it uses the digest-pinned mvdan/shfmt docker image.
# tests/heredoc-backticks/run.sh — #4838: AST guard for live backticks in unquoted heredocs.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
GUARD="$ROOT/scripts/check-heredoc-backticks.sh"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/heredoc-backticks-test.XXXXXX")"
trap 'rm -rf "$TMPD"' EXIT

pass=0
fail=0
ok()  { printf '  ✅ %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  ❌ %s\n' "$1"; fail=$((fail + 1)); }

run_guard() { # run_guard <root> <args...> -> sets LAST_RC, LAST_OUT
  LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$1" bash "$GUARD" "${@:2}" 2>&1)"
  LAST_RC=$?
}

echo "── 1. Positive controls (must exit 1 and report unquoted-heredoc-backtick) ──"
FIX="$TMPD/pos"
mkdir -p "$FIX"

cat > "$FIX/bare.sh" <<'FIXEOF'
cat <<EOF
`id`
EOF
FIXEOF

cat > "$FIX/tab.sh" <<'FIXEOF'
cat <<-EOF
	`id`
	EOF
FIXEOF

cat > "$FIX/comment_line.sh" <<'FIXEOF'
cat <<EOF
# `id` is live even on a hash line
EOF
FIXEOF

cat > "$FIX/even_bs.sh" <<'FIXEOF'
cat <<EOF
\\`id`
EOF
FIXEOF

cat > "$FIX/inside_cmdsubst.sh" <<'FIXEOF'
cat <<EOF
$(echo `id`)
EOF
FIXEOF

cat > "$FIX/nested_unquoted.sh" <<'FIXEOF'
cat <<'OUTER'
safe outer
OUTER
x=$(cat <<INNER
`id`
INNER
)
FIXEOF

cat > "$FIX/nested_in_unquoted.sh" <<'FIXEOF'
cat <<OUTER
$(cat <<INNER
`id`
INNER
)
OUTER
FIXEOF

for f in bare.sh tab.sh comment_line.sh even_bs.sh inside_cmdsubst.sh nested_unquoted.sh nested_in_unquoted.sh; do
  run_guard "$FIX" "$f"
  if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
    ok "positive: $f caught (rc=1)"
  else
    bad "positive: $f expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
  fi
done

# Real-file mutant migrated from selftest.sh nb_ticks_escaped (#4838): unescape `-maxdepth` in merge-one.sh
sed 's/\\`-maxdepth\\`/`-maxdepth`/' "$ROOT/scripts/orchestrator-harness/merge-one.sh" > "$FIX/mut-merge.sh"
if cmp -s "$ROOT/scripts/orchestrator-harness/merge-one.sh" "$FIX/mut-merge.sh"; then
  bad "positive: merge-one.sh -maxdepth mutant anchor did not match"
else
  run_guard "$FIX" "mut-merge.sh"
  if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
    ok "positive: real merge-one.sh unescaped \`-maxdepth\` mutant caught (rc=1)"
  else
    bad "positive: merge-one.sh mutant expected rc=1, got rc=$LAST_RC: $LAST_OUT"
  fi
fi

# Universal AST-vs-POSIX terminator mismatch checks (#4859): catch all shfmt v3.15.0 early-close bugs
# (<<- odd-backslash tab continuation, backslash-only continuation, ${x}EOF, $(cmd)EOF, $((expr))EOF,
# and backticks inside comments after an early close).
printf 'cat > out.txt <<-EOF\nbody\\\n\tEOF\n`echo LIVE`\n\tEOF\n' > "$FIX/tab_bs_cont.sh"
printf 'cat <<-EOF\n\\\n\tEOF\n`echo LIVE`\n\tEOF\n' > "$FIX/tab_bs_only.sh"
printf 'cat <<EOF\n${x}EOF\n`echo LIVE`\nEOF\n' > "$FIX/exp_brace_delim.sh"
printf 'cat <<EOF\n$(echo hi)EOF\n`echo LIVE`\nEOF\n' > "$FIX/exp_cmdsub_delim.sh"
printf 'cat <<EOF\n$((1+1))EOF\n`echo LIVE`\nEOF\n' > "$FIX/exp_arith_delim.sh"
printf 'cat <<EOF\n${x}EOF\n# `echo LIVE`\nEOF\n' > "$FIX/exp_comment_bt.sh"
for df in tab_bs_cont.sh tab_bs_only.sh exp_brace_delim.sh exp_cmdsub_delim.sh exp_arith_delim.sh exp_comment_bt.sh; do
  run_guard "$FIX" "$df"
  if [ "$LAST_RC" -eq 1 ] && grep -q 'heredoc-parser-desync' <<<"$LAST_OUT"; then
    ok "positive: desync $df caught fail-closed (rc=1)"
  else
    bad "positive: desync $df expected rc=1 + heredoc-parser-desync, got rc=$LAST_RC: $LAST_OUT"
  fi
done

# Single-quoted spans inside unquoted heredoc expansions (bash keeps double-quote context!)
cat > "$FIX/sgl_param_default.sh" <<'FIXEOF'
cat <<EOF
${x:-'`id`'}
EOF
FIXEOF
cat > "$FIX/sgl_param_nested.sh" <<'FIXEOF'
cat <<EOF
${x:-${y:-'`id`'}}
EOF
FIXEOF
cat > "$FIX/sgl_arith.sh" <<'FIXEOF'
cat <<EOF
$((1 + '`id`'))
EOF
FIXEOF
cat > "$FIX/sgl_ansic_raw.sh" <<'FIXEOF'
cat <<EOF
${x:-$'`id`'}
EOF
FIXEOF
cat > "$FIX/sgl_double_bs.sh" <<'FIXEOF'
cat <<EOF
${x:-'\\`id\\`'}
EOF
FIXEOF
cat > "$FIX/sgl_cmdsub_dbl.sh" <<'FIXEOF'
cat <<EOF
$(printf '%s' "${x:-'`id`'}")
EOF
FIXEOF
for sf in sgl_param_default.sh sgl_param_nested.sh sgl_arith.sh sgl_ansic_raw.sh sgl_double_bs.sh sgl_cmdsub_dbl.sh; do
  run_guard "$FIX" "$sf"
  if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
    ok "positive: SglQuoted-in-dquote $sf caught (rc=1)"
  else
    bad "positive: SglQuoted-in-dquote $sf expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
  fi
done

# Arithmetic, index, and slice expansion slots nested inside $(...) inside an unquoted heredoc
cat > "$FIX/sgl_cmdsub_arith.sh" <<'FIXEOF'
cat <<EOF
$(echo $((1 + '`id`')))
EOF
FIXEOF
cat > "$FIX/sgl_cmdsub_bracket_arith.sh" <<'FIXEOF'
cat <<EOF
$(echo $[1 + '`id`'])
EOF
FIXEOF
cat > "$FIX/sgl_cmdsub_arithcmd.sh" <<'FIXEOF'
cat <<EOF
$( ((1 + '`id`')) )
EOF
FIXEOF
cat > "$FIX/sgl_cmdsub_for_arith.sh" <<'FIXEOF'
cat <<EOF
$(for ((i=0; i<'`id`'; i++)); do :; done)
EOF
FIXEOF
cat > "$FIX/sgl_cmdsub_param_idx.sh" <<'FIXEOF'
cat <<EOF
$(a=(0 1); echo ${a['`id`']})
EOF
FIXEOF
cat > "$FIX/sgl_cmdsub_param_slice.sh" <<'FIXEOF'
cat <<EOF
$(x=abc; echo ${x:'`id`':1})
EOF
FIXEOF
cat > "$FIX/sgl_cmdsub_assign_idx.sh" <<'FIXEOF'
cat <<EOF
$(a['`id`']=1)
EOF
FIXEOF
cat > "$FIX/sgl_cmdsub_array_elem_idx.sh" <<'FIXEOF'
cat <<EOF
$(a=(['`id`']=1))
EOF
FIXEOF
for af in sgl_cmdsub_arith.sh sgl_cmdsub_bracket_arith.sh sgl_cmdsub_arithcmd.sh sgl_cmdsub_for_arith.sh sgl_cmdsub_param_idx.sh sgl_cmdsub_param_slice.sh sgl_cmdsub_assign_idx.sh sgl_cmdsub_array_elem_idx.sh; do
  run_guard "$FIX" "$af"
  if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
    ok "positive: SglQuoted-in-expansion $af caught (rc=1)"
  else
    bad "positive: SglQuoted-in-expansion $af expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
  fi
done

printf 'cat <<EO\\\nF\n`id`\nEOF\n' > "$FIX/sgl_delim_linecont.sh"
run_guard "$FIX" "sgl_delim_linecont.sh"
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT" && ! grep -q 'heredoc-parser-desync' <<<"$LAST_OUT"; then
  ok "positive: line-continued delimiter sgl_delim_linecont.sh reports backtick without spurious desync (rc=1)"
else
  bad "positive: sgl_delim_linecont.sh expected rc=1 + unquoted-heredoc-backtick (no desync), got rc=$LAST_RC: $LAST_OUT"
fi

echo "── 2. Negative controls (must exit 0) ──"
NEG="$TMPD/neg"
mkdir -p "$NEG"

printf 'cat > out.txt <<-EOF\nbody\\\\\n\tEOF\n`echo LIVE`\n' > "$NEG/tab_even_bs.sh"
run_guard "$NEG" "tab_even_bs.sh"
if [ "$LAST_RC" -eq 0 ]; then
  ok "negative: tab_even_bs.sh accepted (rc=0)"
else
  bad "negative: tab_even_bs.sh expected rc=0, got rc=$LAST_RC: $LAST_OUT"
fi

printf "cat > out.txt <<-'EOF'\nbody\\\\\n\tEOF\n\`echo LIVE\`\n\tEOF\n" > "$NEG/tab_bs_quoted.sh"
run_guard "$NEG" "tab_bs_quoted.sh"
if [ "$LAST_RC" -eq 0 ]; then
  ok "negative: tab_bs_quoted.sh accepted (rc=0)"
else
  bad "negative: tab_bs_quoted.sh expected rc=0, got rc=$LAST_RC: $LAST_OUT"
fi

printf "cat <<'EOF'\n\${x}EOF\n\`echo LIVE\`\nEOF\n" > "$NEG/exp_brace_quoted.sh"
run_guard "$NEG" "exp_brace_quoted.sh"
if [ "$LAST_RC" -eq 0 ]; then
  ok "negative: exp_brace_quoted.sh accepted (rc=0)"
else
  bad "negative: exp_brace_quoted.sh expected rc=0, got rc=$LAST_RC: $LAST_OUT"
fi

cat > "$NEG/sgl_cmdsub_safe.sh" <<'FIXEOF'
cat <<EOF
$(printf '%s' '`id`')
EOF
FIXEOF
cat > "$NEG/sgl_param_cmdsub_safe.sh" <<'FIXEOF'
cat <<EOF
${x:-$(printf '%s' '`id`')}
EOF
FIXEOF
cat > "$NEG/sgl_escaped_bt.sh" <<'FIXEOF'
cat <<EOF
${x:-'\`id\`'}
EOF
FIXEOF
cat > "$NEG/sgl_ansic_escaped_bt.sh" <<'FIXEOF'
cat <<EOF
${x:-$'\`id\`'}
EOF
FIXEOF
printf 'cat <<EOF\r\nhello world\r\nEOF\r\n' > "$NEG/hdoc_crlf_clean.sh"
for snf in sgl_cmdsub_safe.sh sgl_param_cmdsub_safe.sh sgl_escaped_bt.sh sgl_ansic_escaped_bt.sh hdoc_crlf_clean.sh; do
  run_guard "$NEG" "$snf"
  if [ "$LAST_RC" -eq 0 ]; then
    ok "negative: $snf accepted (rc=0)"
  else
    bad "negative: $snf expected rc=0, got rc=$LAST_RC: $LAST_OUT"
  fi
done

cat > "$NEG/sgl_cmdsub_param_safe.sh" <<'FIXEOF'
cat <<EOF
$(echo ${x:-'`id`'})
EOF
FIXEOF
cat > "$NEG/sgl_arith_cmdsub_safe.sh" <<'FIXEOF'
cat <<EOF
$((1 + $(printf '%s' '`id`')))
EOF
FIXEOF
cat > "$NEG/sgl_cmdsub_arith_esc.sh" <<'FIXEOF'
cat <<EOF
$(echo $((1 + '\`id\`')))
EOF
FIXEOF
cat > "$NEG/sgl_for_body_safe.sh" <<'FIXEOF'
cat <<EOF
$(for ((i=0; i<1; i++)); do printf '%s' '`id`'; done)
EOF
FIXEOF
for anf in sgl_cmdsub_param_safe.sh sgl_arith_cmdsub_safe.sh sgl_cmdsub_arith_esc.sh sgl_for_body_safe.sh; do
  run_guard "$NEG" "$anf"
  if [ "$LAST_RC" -eq 0 ]; then
    ok "negative: $anf accepted (rc=0)"
  else
    bad "negative: $anf expected rc=0, got rc=$LAST_RC: $LAST_OUT"
  fi
done

cat > "$NEG/quoted_single.sh" <<'FIXEOF'
cat <<'QEOF'
`id`
QEOF
FIXEOF

cat > "$NEG/quoted_double.sh" <<'FIXEOF'
cat <<"DQEOF"
`id`
DQEOF
FIXEOF

cat > "$NEG/quoted_bs.sh" <<'FIXEOF'
cat <<\BEOF
`id`
BEOF
FIXEOF

cat > "$NEG/quoted_tab.sh" <<'FIXEOF'
cat <<-'TEOF'
	`id`
	TEOF
FIXEOF

cat > "$NEG/quoted_partial.sh" <<'FIXEOF'
cat <<E'O'F
`id`
EOF
FIXEOF

cat > "$NEG/quoted_ansic.sh" <<'FIXEOF'
cat <<$'CEOF'
`id`
CEOF
FIXEOF

cat > "$NEG/quoted_locale.sh" <<'FIXEOF'
cat <<$"LEOF"
`id`
LEOF
FIXEOF

cat > "$NEG/escaped_bt.sh" <<'FIXEOF'
cat <<EOF
\`id\`
EOF
FIXEOF

cat > "$NEG/odd_bs.sh" <<'FIXEOF'
cat <<EOF
\\\`id\`
EOF
FIXEOF

cat > "$NEG/plain_cmdsubst.sh" <<'FIXEOF'
cat <<EOF
$(date +%H%M)
EOF
FIXEOF

cat > "$NEG/outside_code.sh" <<'FIXEOF'
x=`date +%H%M`
# `comment outside heredoc`
echo "$x"
FIXEOF

cat > "$NEG/herestring.sh" <<'FIXEOF'
grep -q foo <<< "bar"
echo `date`
FIXEOF

cat > "$NEG/arith_shift.sh" <<'FIXEOF'
echo $((1 << 2))
echo `date`
FIXEOF

cat > "$NEG/arith_shift_tight.sh" <<'FIXEOF'
echo $((1<<15))
echo `date`
FIXEOF

cat > "$NEG/awk_literal_hdoc.sh" <<'FIXEOF'
awk '/<<EOF/' /dev/null
echo `date`
FIXEOF

for f in quoted_single.sh quoted_double.sh quoted_bs.sh quoted_tab.sh quoted_partial.sh quoted_ansic.sh quoted_locale.sh escaped_bt.sh odd_bs.sh plain_cmdsubst.sh outside_code.sh herestring.sh arith_shift.sh arith_shift_tight.sh awk_literal_hdoc.sh; do
  run_guard "$NEG" "$f"
  if [ "$LAST_RC" -eq 0 ]; then
    ok "negative: $f accepted (rc=0)"
  else
    bad "negative: $f expected rc=0, got rc=$LAST_RC: $LAST_OUT"
  fi
done

echo "── 3. # verified: <reason> opt-out contract ──"
OPT="$TMPD/opt"
mkdir -p "$OPT"

cat > "$OPT/opener.sh" <<'FIXEOF'
cat <<EOF # verified: #4838 deliberate test fixture
`id`
EOF
FIXEOF

cat > "$OPT/above.sh" <<'FIXEOF'
# verified: #4838 deliberate test fixture
cat <<EOF
`id`
EOF
FIXEOF

cat > "$OPT/bare.sh" <<'FIXEOF'
# verified:
cat <<EOF
`id`
EOF
FIXEOF

cat > "$OPT/body.sh" <<'FIXEOF'
cat <<EOF
# verified: #4838 inside body must not exempt
`id`
EOF
FIXEOF

for f in opener.sh above.sh; do
  run_guard "$OPT" "$f"
  if [ "$LAST_RC" -eq 0 ]; then
    ok "opt-out: $f exempted (rc=0)"
  else
    bad "opt-out: $f expected rc=0, got rc=$LAST_RC: $LAST_OUT"
  fi
done

for f in bare.sh body.sh; do
  run_guard "$OPT" "$f"
  if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
    ok "opt-out: $f still rejected (rc=1)"
  else
    bad "opt-out: $f expected rc=1, got rc=$LAST_RC: $LAST_OUT"
  fi
done

echo "── 4. parse-error detection & baseline handling ──"
cat > "$FIX/parse_err.sh" <<'FIXEOF'
echo "oops `foo (bar)`"
FIXEOF
run_guard "$FIX" "parse_err.sh"
if [ "$LAST_RC" -eq 1 ] && grep -q 'parse-error' <<<"$LAST_OUT"; then
  ok "parse-error: broken syntax fails rc=1"
else
  bad "parse-error: expected rc=1 + parse-error, got rc=$LAST_RC: $LAST_OUT"
fi

# Baselined parse-error uses a SHA-256 immutability lock (zero regex fallback, #4859):
# (a) Unmutated fix-one.sh matching its exact sha256:<64hex> lock passes rc=0.
# Temp fixture names avoid `fix-one.sh` so disk-admission.test.sh §J (D2) does not mistake `bash "$GUARD" ...` for calling fix-one.sh.
cp "$ROOT/scripts/orchestrator-harness/fix-one.sh" "$FIX/clean-locked-fixture.sh"
FIXONE_SHA="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$FIX/clean-locked-fixture.sh")"
BASE_FIXONE_CLEAN="$TMPD/base-fixone-clean.tsv"
printf 'clean-locked-fixture.sh\tparse-error\tsha256:%s\t#4475 simulated sha256 lock\n' "$FIXONE_SHA" > "$BASE_FIXONE_CLEAN"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_FIXONE_CLEAN" bash "$GUARD" clean-locked-fixture.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 0 ]; then
  ok "parse-error sha256 lock: unmutated fix-one.sh matching lock passes (rc=0)"
else
  bad "parse-error sha256 lock: unmutated fix-one.sh expected rc=0, got rc=$LAST_RC: $LAST_OUT"
fi

# (b) Mutating fix-one.sh (unescaping a backtick in L1253 prompt heredoc) MUST fail rc=1 against the lock.
sed 's/\\`\$BR\\`/`$BR`/' "$ROOT/scripts/orchestrator-harness/fix-one.sh" > "$FIX/mut-locked-fixture.sh"
if cmp -s "$ROOT/scripts/orchestrator-harness/fix-one.sh" "$FIX/mut-locked-fixture.sh"; then
  bad "parse-error sha256 lock: fix-one.sh prompt mutant anchor did not match"
else
  BASE_FIXONE_MUT="$TMPD/base-fixone-mut.tsv"
  printf 'mut-locked-fixture.sh\tparse-error\tsha256:%s\t#4475 simulated sha256 lock\n' "$FIXONE_SHA" > "$BASE_FIXONE_MUT"
  LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_FIXONE_MUT" bash "$GUARD" mut-locked-fixture.sh 2>&1)"
  LAST_RC=$?
  if [ "$LAST_RC" -eq 1 ] && grep -q 'modified while carrying a baselined shfmt parse-error' <<<"$LAST_OUT"; then
    ok "parse-error sha256 lock: mutated fix-one.sh rejected rc=1"
  else
    bad "parse-error sha256 lock: mutated fix-one.sh expected rc=1 + modified notice, got rc=$LAST_RC: $LAST_OUT"
  fi
fi

# (c) A clean file carrying a parse-error sha256 lock fails rc=1 as stale baseline.
BASE_PE_STALE="$TMPD/base-pe-stale.tsv"
printf 'bare.sh\tparse-error\tsha256:%s\t#4859 stale parse-error lock\n' "$FIXONE_SHA" > "$BASE_PE_STALE"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PE_STALE" bash "$GUARD" bare.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'stale baseline' <<<"$LAST_OUT"; then
  ok "parse-error sha256 lock: clean file with parse-error lock fails rc=1 (stale baseline)"
else
  bad "parse-error sha256 lock: stale parse-error lock expected rc=1, got rc=$LAST_RC: $LAST_OUT"
fi

# (d) Bare integer count for a parse-error row is rejected rc=1 (immutability lock required).
BASE_PE_INT="$TMPD/base-pe-int.tsv"
printf 'clean-locked-fixture.sh\tparse-error\t1\t#4475 bare count must be rejected\n' > "$BASE_PE_INT"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PE_INT" bash "$GUARD" clean-locked-fixture.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'bare counts rejected' <<<"$LAST_OUT"; then
  ok "parse-error sha256 lock: bare integer count rejected rc=1"
else
  bad "parse-error sha256 lock: bare integer count expected rc=1, got rc=$LAST_RC: $LAST_OUT"
fi

BASE_OK="$TMPD/base-ok.tsv"
printf 'bare.sh\tunquoted-heredoc-backtick\t1\t#4838 exact baseline fixture\n' > "$BASE_OK"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_OK" bash "$GUARD" bare.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 0 ]; then
  ok "baseline: exact match exits 0"
else
  bad "baseline: exact match expected rc=0, got rc=$LAST_RC: $LAST_OUT"
fi

# Count+1 regression
cat > "$FIX/bare2.sh" <<'FIXEOF'
cat <<EOF
`id`
`uname`
EOF
FIXEOF
BASE_LOW="$TMPD/base-low.tsv"
printf 'bare2.sh\tunquoted-heredoc-backtick\t1\t#4838 lower than actual\n' > "$BASE_LOW"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_LOW" bash "$GUARD" bare2.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'regression' <<<"$LAST_OUT"; then
  ok "baseline: count+1 regression fails rc=1"
else
  bad "baseline: regression expected rc=1, got rc=$LAST_RC: $LAST_OUT"
fi

# Stale baseline (expected 2, actual 1)
BASE_STALE="$TMPD/base-stale.tsv"
printf 'bare.sh\tunquoted-heredoc-backtick\t2\t#4838 stale entry\n' > "$BASE_STALE"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_STALE" bash "$GUARD" bare.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'stale baseline' <<<"$LAST_OUT"; then
  ok "baseline: stale entry fails rc=1"
else
  bad "baseline: stale expected rc=1, got rc=$LAST_RC: $LAST_OUT"
fi

# Malformed baseline (missing #<issue>)
BASE_BAD="$TMPD/base-bad.tsv"
printf 'bare.sh\tunquoted-heredoc-backtick\t1\tno issue reference here\n' > "$BASE_BAD"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_BAD" bash "$GUARD" bare.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'tracking issue' <<<"$LAST_OUT"; then
  ok "baseline: missing #<issue> fails rc=1"
else
  bad "baseline: missing #<issue> expected rc=1, got rc=$LAST_RC: $LAST_OUT"
fi

echo "── 5. Fail-closed exit-2 arms ──"
LAST_OUT="$(SHFMT_BIN="$TMPD/no-such-shfmt" bash "$GUARD" "$FIX/bare.sh" 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 2 ]; then
  ok "fail-closed: missing SHFMT_BIN exits 2"
else
  bad "fail-closed: missing SHFMT_BIN expected rc=2, got rc=$LAST_RC: $LAST_OUT"
fi

cat > "$TMPD/fake-shfmt" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$TMPD/fake-shfmt"
LAST_OUT="$(SHFMT_BIN="$TMPD/fake-shfmt" bash "$GUARD" "$FIX/bare.sh" 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 2 ] && grep -q 'CANARY' <<<"$LAST_OUT"; then
  ok "fail-closed: fake SHFMT_BIN failing canary exits 2"
else
  bad "fail-closed: fake SHFMT_BIN expected rc=2 + CANARY, got rc=$LAST_RC: $LAST_OUT"
fi

LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" bash "$GUARD" "does-not-exist.sh" 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 2 ]; then
  ok "fail-closed: missing explicit file exits 2"
else
  bad "fail-closed: missing explicit file expected rc=2, got rc=$LAST_RC: $LAST_OUT"
fi

# Broken MUST_DERIVE in temp git repo
MD="$TMPD/must-derive"
mkdir -p "$MD/bin"
git -C "$MD" init -q
printf 'echo ok\n' > "$MD/a.sh"
printf '#!/usr/bin/env python3\nprint("not bash")\n' > "$MD/bin/harness"
git -C "$MD" add a.sh bin/harness
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$MD" bash "$GUARD" 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 2 ] && grep -q 'bin/harness' <<<"$LAST_OUT"; then
  ok "fail-closed: broken MUST_DERIVE exits 2"
else
  bad "fail-closed: broken MUST_DERIVE expected rc=2 + bin/harness, got rc=$LAST_RC: $LAST_OUT"
fi

# Fail-closed extractor: Hdoc emitted outside "Redirs": [ must exit 2 (#4898)
cat > "$TMPD/bad-hdoc-shfmt" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-l" ]; then
  exit 0
fi
cat >/dev/null
printf '{\n\t"Hdoc": {\n\t\t"Backquotes": true,\n\t\t"SglQuoted": true\n\t}\n}\n'
EOF
chmod +x "$TMPD/bad-hdoc-shfmt"
LAST_OUT="$(SHFMT_BIN="$TMPD/bad-hdoc-shfmt" bash "$GUARD" "$FIX/bare.sh" 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 2 ] && grep -q 'HDOC_OUTSIDE_REDIRS' <<<"$LAST_OUT"; then
  ok "fail-closed: Hdoc outside Redirs exits 2 (HDOC_OUTSIDE_REDIRS)"
else
  bad "fail-closed: Hdoc outside Redirs expected rc=2 + HDOC_OUTSIDE_REDIRS, got rc=$LAST_RC: $LAST_OUT"
fi

# Fail-closed Stage B worker branches: pass Stage 1 canary + Stage A, then trip Stage B awk/shfmt (#4898)
cat > "$TMPD/stageb-shfmt" <<'EOF'
#!/bin/sh
if [ "${1:-}" = "-l" ]; then
  exit 0
fi
body="$(cat)"
case "$body" in
  *"cat <<EOF"*|*"cat <<'EOF'"*)
    if [ "${STAGEB_COUNT_FILE:-}" != "" ] && [ -f "$STAGEB_COUNT_FILE" ]; then
      cnt="$(cat "$STAGEB_COUNT_FILE")"
      if [ "$cnt" -ge 2 ]; then
        if [ "${STAGEB_MODE:-awk}" = "shfmt" ]; then
          exit 9
        fi
        printf '{\n\t"Hdoc": {\n\t}\n}\n'
        exit 0
      fi
      printf '%s\n' $((cnt + 1)) > "$STAGEB_COUNT_FILE"
    fi
    printf '{\n\t"Stmts": [\n\t\t{\n\t\t\t"Redirs": [\n\t\t\t\t{\n\t\t\t\t\t"Hdoc": {\n\t\t\t\t\t\t"Backquotes": true,\n\t\t\t\t\t\t"SglQuoted": true\n\t\t\t\t\t}\n\t\t\t\t}\n\t\t\t]\n\t\t}\n\t]\n}\n'
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$TMPD/stageb-shfmt"
printf '0\n' > "$TMPD/sb-cnt-awk"
LAST_OUT="$(STAGEB_COUNT_FILE="$TMPD/sb-cnt-awk" STAGEB_MODE=awk SHFMT_BIN="$TMPD/stageb-shfmt" bash "$GUARD" "$FIX/bare.sh" 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 2 ] && grep -q 'STAGE_B_AWK_FAILED' <<<"$LAST_OUT"; then
  ok "fail-closed: Stage B worker awk error exits 2 (STAGE_B_AWK_FAILED)"
else
  bad "fail-closed: Stage B worker awk error expected rc=2 + STAGE_B_AWK_FAILED, got rc=$LAST_RC: $LAST_OUT"
fi

printf '0\n' > "$TMPD/sb-cnt-shfmt"
LAST_OUT="$(STAGEB_COUNT_FILE="$TMPD/sb-cnt-shfmt" STAGEB_MODE=shfmt SHFMT_BIN="$TMPD/stageb-shfmt" bash "$GUARD" "$FIX/bare.sh" 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 2 ] && grep -q 'STAGE_B_SHFMT_FAILED' <<<"$LAST_OUT"; then
  ok "fail-closed: Stage B worker shfmt non-zero exit is caught (STAGE_B_SHFMT_FAILED)"
else
  bad "fail-closed: Stage B worker shfmt failure expected rc=2 + STAGE_B_SHFMT_FAILED, got rc=$LAST_RC: $LAST_OUT"
fi

# Mixed redirects + multiple quoted/unquoted heredocs in one file (#4898)
cat > "$FIX/mixed_redirs.sh" <<'FIXEOF'
echo hi >/dev/null 2>&1
cat <<'SAFE'
`not_live`
SAFE
echo mid >/dev/null
cat <<LIVE
`id`
LIVE
echo tail 2>&1
FIXEOF
run_guard "$FIX" "mixed_redirs.sh"
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "positive: mixed_redirs.sh preserves unquoted heredoc across non-Hdoc/quoted Redirs (rc=1)"
else
  bad "positive: mixed_redirs.sh expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
fi

echo "── 6. Live repository sweep ──"
LIVE_OUT="$(bash "$GUARD" 2>&1)"
LIVE_RC=$?
if [ "$LIVE_RC" -eq 0 ]; then
  ok "live repo sweep exits 0: $LIVE_OUT"
else
  bad "live repo sweep expected rc=0, got rc=$LIVE_RC: $LIVE_OUT"
fi

echo "================ RESULT: $pass passed, $fail failed ================"
[ "$fail" -eq 0 ]
