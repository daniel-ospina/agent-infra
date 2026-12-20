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

echo "── 2. Negative controls (must exit 0) ──"
NEG="$TMPD/neg"
mkdir -p "$NEG"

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

# Baselined parse-error must NOT blind heredoc scanning (#4859 review finding):
# (a) Real fix-one.sh unmutated with baselined L1035 parse-error passes rc=0.
cp "$ROOT/scripts/orchestrator-harness/fix-one.sh" "$FIX/clean-fix-one.sh"
BASE_FIXONE_CLEAN="$TMPD/base-fixone-clean.tsv"
printf 'clean-fix-one.sh\tparse-error\t1\t#4475 simulated baselined parse error\n' > "$BASE_FIXONE_CLEAN"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_FIXONE_CLEAN" bash "$GUARD" clean-fix-one.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 0 ]; then
  ok "parse-error fallback: unmutated fix-one.sh with baselined parse-error passes (rc=0)"
else
  bad "parse-error fallback: unmutated fix-one.sh expected rc=0, got rc=$LAST_RC: $LAST_OUT"
fi

# (b) Real fix-one.sh mutated to unescape a backtick in L1253 prompt heredoc MUST fail rc=1 even when L1035 parse-error is baselined.
sed 's/\\`\$BR\\`/`$BR`/' "$ROOT/scripts/orchestrator-harness/fix-one.sh" > "$FIX/mut-fix-one.sh"
if cmp -s "$ROOT/scripts/orchestrator-harness/fix-one.sh" "$FIX/mut-fix-one.sh"; then
  bad "parse-error fallback: fix-one.sh prompt mutant anchor did not match"
else
  BASE_FIXONE_MUT="$TMPD/base-fixone-mut.tsv"
  printf 'mut-fix-one.sh\tparse-error\t1\t#4475 simulated baselined parse error\n' > "$BASE_FIXONE_MUT"
  LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_FIXONE_MUT" bash "$GUARD" mut-fix-one.sh 2>&1)"
  LAST_RC=$?
  if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
    ok "parse-error fallback: mutated fix-one.sh prompt heredoc caught despite baselined parse-error (rc=1)"
  else
    bad "parse-error fallback: mutated fix-one.sh expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
  fi
fi

# (c) Synthetic parse-error file with a quoted heredoc containing `cat <<EOF` + backtick must stay clean (no false positive).
cat > "$FIX/pe_quoted.sh" <<'FIXEOF'
echo "oops `foo (bar)`"
cat <<'QEOF'
cat <<EOF
`id`
EOF
QEOF
FIXEOF
BASE_PEQ="$TMPD/base-peq.tsv"
printf 'pe_quoted.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PEQ"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PEQ" bash "$GUARD" pe_quoted.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 0 ]; then
  ok "parse-error fallback: quoted heredoc containing literal <<EOF + backtick stays clean (rc=0)"
else
  bad "parse-error fallback: quoted heredoc expected rc=0, got rc=$LAST_RC: $LAST_OUT"
fi

# (d) Synthetic parse-error file with heredoc inside double-quoted command substitution MUST be caught.
cat > "$FIX/pe_dq_comsub.sh" <<'FIXEOF'
echo "oops `foo (bar)`"
x="$(cat <<INNER
`id`
INNER
)"
FIXEOF
BASE_PEDQ="$TMPD/base-pedq.tsv"
printf 'pe_dq_comsub.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PEDQ"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PEDQ" bash "$GUARD" pe_dq_comsub.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "parse-error fallback: heredoc inside double-quoted \$(...) caught despite baselined parse-error (rc=1)"
else
  bad "parse-error fallback: double-quoted \$(...) expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
fi

# (e) Multiple heredocs on the same line in a parse-error file (`cat <<'A' <<B`): B MUST still be scanned.
cat > "$FIX/pe_two_hdocs.sh" <<'FIXEOF'
echo "oops `foo (bar)`"
cat <<'A' <<B
safe in A
A
`id`
B
FIXEOF
BASE_PET="$TMPD/base-pet.tsv"
printf 'pe_two_hdocs.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PET"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PET" bash "$GUARD" pe_two_hdocs.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "parse-error fallback: second heredoc on same line (cat <<'A' <<B) caught (rc=1)"
else
  bad "parse-error fallback: cat <<'A' <<B expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
fi

# (f) Closing quote of a multi-line string before heredoc opener in a parse-error file MUST stay fail-closed.
cat > "$FIX/pe_ml_quote.sh" <<'FIXEOF'
echo "oops `foo (bar)`"
x="line1
line2"; cat <<B
`id`
B
FIXEOF
BASE_PEML="$TMPD/base-peml.tsv"
printf 'pe_ml_quote.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PEML"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PEML" bash "$GUARD" pe_ml_quote.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "parse-error fallback: heredoc after multi-line closing quote caught (rc=1)"
else
  bad "parse-error fallback: multi-line closing quote expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
fi

# (g) A trailing backslash joins body lines in an unquoted heredoc (bash removes backslash-newline),
#     so a raw `EOF` right after `body\` is NOT the terminator — the live backtick below MUST be caught.
cat > "$FIX/pe_cont.sh" <<'FIXEOF'
echo "oops `foo (bar)`"
cat <<EOF
body\
EOF
`id`
EOF
FIXEOF
BASE_PEC="$TMPD/base-pec.tsv"
printf 'pe_cont.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PEC"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PEC" bash "$GUARD" pe_cont.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "parse-error fallback: backslash-continued heredoc body (body\\ then EOF) catches backtick (rc=1)"
else
  bad "parse-error fallback: backslash-continued heredoc body expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
fi

# (h) Prior-line closing quote straddling a later quoted arg (`b"; cat <<EOF > "$out"`) MUST be caught.
cat > "$FIX/pe_ml_straddle.sh" <<'FIXEOF'
echo "oops `foo (bar)`"
x="a
b"; cat <<EOF > "$out"
`echo LIVE-3`
EOF
FIXEOF
BASE_PESTR="$TMPD/base-pestr.tsv"
printf 'pe_ml_straddle.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PESTR"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PESTR" bash "$GUARD" pe_ml_straddle.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "parse-error fallback: straddling quotes (b\"; cat <<EOF > \"\$out\") caught (rc=1)"
else
  bad "parse-error fallback: straddling quotes expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
fi

# (i) Single-line arithmetic shift `$((1<<2))` in a parse-error file must NOT open a phantom heredoc.
cat > "$FIX/pe_arith_shift.sh" <<'FIXEOF'
oops="foo `bar (baz)`"
echo $((1<<2))
# use `date`
FIXEOF
BASE_PEAR="$TMPD/base-pear.tsv"
printf 'pe_arith_shift.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PEAR"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PEAR" bash "$GUARD" pe_arith_shift.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 0 ]; then
  ok "parse-error fallback: \$((1<<2)) does not open a phantom heredoc (rc=0)"
else
  bad "parse-error fallback: \$((1<<2)) expected rc=0, got rc=$LAST_RC: $LAST_OUT"
fi

# (j) Literal `<<EOF` inside quotes (`grep -q '<<EOF' x`) must NOT swallow a following unquoted heredoc.
cat > "$FIX/pe_grep_literal.sh" <<'FIXEOF'
oops="foo `bar (baz)`"
grep -q '<<EOF' x
awk '/<<EOF/' /dev/null
cat <<END
`id`
END
FIXEOF
BASE_PEGL="$TMPD/base-pegl.tsv"
printf 'pe_grep_literal.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PEGL"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PEGL" bash "$GUARD" pe_grep_literal.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "parse-error fallback: literal '<<EOF' in grep/awk does not hide later heredoc (rc=1)"
else
  bad "parse-error fallback: literal '<<EOF' expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
fi

# (k) Quoted delimiter containing whitespace (`cat <<'EOF x'`) terminates on `EOF x`, never swallowing later heredoc.
cat > "$FIX/pe_quoted_ws.sh" <<'FIXEOF'
oops="foo `bar (baz)`"
cat <<'EOF x'
`safe`
EOF x
cat <<END
`id`
END
FIXEOF
BASE_PEQWS="$TMPD/base-peqws.tsv"
printf 'pe_quoted_ws.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PEQWS"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PEQWS" bash "$GUARD" pe_quoted_ws.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "parse-error fallback: quoted delimiter with space terminates cleanly and catches later heredoc (rc=1)"
else
  bad "parse-error fallback: quoted delimiter with space expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
fi

# (l) `<<-` strips leading tabs only at the logical line start, never on a continuation line:
#     `EO\` + `\tF` joins to `EO\tF` (not `EOF`), so the heredoc stays open and the backtick executes.
{
  printf 'echo "oops `foo (bar)`"\n'
  printf 'cat > out.txt <<-EOF\n'
  printf 'EO\\\n'
  printf '\tF\n'
  printf '`echo LIVE`\n'
  printf '\tEOF\n'
} > "$FIX/pe_cont_dash.sh"
BASE_PECD="$TMPD/base-pecd.tsv"
printf 'pe_cont_dash.sh\tparse-error\t1\t#4859 synthetic baselined parse error\n' > "$BASE_PECD"
LAST_OUT="$(CHECK_HEREDOC_BACKTICKS_ROOT="$FIX" CHECK_HEREDOC_BACKTICKS_BASELINE="$BASE_PECD" bash "$GUARD" pe_cont_dash.sh 2>&1)"
LAST_RC=$?
if [ "$LAST_RC" -eq 1 ] && grep -q 'unquoted-heredoc-backtick' <<<"$LAST_OUT"; then
  ok "parse-error fallback: <<- continuation keeps the continuation line's tab (EO\\ + tab-F is not EOF) catches backtick (rc=1)"
else
  bad "parse-error fallback: <<- continuation tab case expected rc=1 + unquoted-heredoc-backtick, got rc=$LAST_RC: $LAST_OUT"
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
