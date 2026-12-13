#!/bin/bash
set -u
REPO=/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1
SUT=$REPO/scripts/orchestrator-harness/auto-rail.sh
BAK=$REPO/.lane-scratch/probe/auto-rail.sh.bak
[ -f "$BAK" ] || cp "$SUT" "$BAK"
restore() { cp "$BAK" "$SUT"; }
trap restore EXIT
run() {
  echo "════ $1"
  out=$(timeout 180 bash "$REPO/scripts/orchestrator-harness/auto-rail.accounting.test.sh" 2>&1); rc=$?
  echo "    rc=$rc   FAILs=$(printf '%s\n' "$out" | grep -c '^FAIL')"
  printf '%s\n' "$out" | grep -E '^(FAIL|PASS)' | head -3 | sed 's/^/    /'
  printf '%s\n' "$out" | grep -iE 'EXACTLY ONE candidate-search|SHEBANG|terminator' | head -2 | sed 's/^/    ARM: /'
  cp "$BAK" "$SUT"
}
# P1: opener quote-style changed -> must FAIL naming the anchor (was: extract the whole script)
sed -i "2035s/<<'PY'/<<\"PY\"/" "$SUT"; sed -n '2035p' "$SUT" | sed 's/^/    line: /'
run "MUTANT A: opener is <<\"PY\" — the old code extracted the whole 2202-line SCRIPT here"
# P2: an earlier <<'PY' block prepended -> must FAIL with 2 openers (was: extract a 1-line snippet)
python3 - "$SUT" <<'PY'
import sys
p=sys.argv[1]; L=open(p).read().split("\n")
L.insert(100,"echo hi <<'PY'")
L.insert(101,"PY")
open(p,"w").write("\n".join(L))
PY
sed -n '101,102p;2037p' "$SUT" | sed 's/^/    probe-lines: /'
run "MUTANT B: a SECOND <<'PY' block earlier in the file — the old code extracted a 1-line snippet"
echo "════ TREE AFTER"; cd "$REPO" && git status --porcelain scripts/orchestrator-harness/auto-rail.sh && echo "    (clean)" || true
