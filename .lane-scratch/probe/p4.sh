#!/bin/bash
set -u
R=/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1
SUT=$R/scripts/orchestrator-harness/auto-rail.sh
BAK=$R/.lane-scratch/probe/sut2.bak
cp "$SUT" "$BAK"; trap 'cp "$BAK" "$SUT"' EXIT
md5 orig: 2>/dev/null; echo "orig md5=$(md5sum "$SUT" | cut -d' ' -f1)"
run() {
  local out rc
  out=$( timeout 200 bash "$R/scripts/orchestrator-harness/auto-rail.accounting.test.sh" 2>&1 ); rc=$?
  echo "════ $1 -> rc=$rc FAILs=$(printf '%s\n' "$out" | grep -c '^FAIL')"
  printf '%s\n' "$out" | grep -E '^FAIL' | head -3 | cut -c1-140 | sed 's/^/    /'
  printf '%s\n' "$out" | grep -E 'command not found' | head -1 | sed 's/^/    STDERR: /'
  cp "$BAK" "$SUT"
}
# FIX 1: reordered redirect pair must now PASS (was FAIL w/ false "unredirected")
python3 - "$SUT" <<'PY'
import sys;p=sys.argv[1];s=open(p).read()
old="""<<'PY' 2>> "$LOG" > "$_cand\""""
new="""<<'PY' > "$_cand" 2>> "$LOG\""""
assert s.count(old)==1, s.count(old); open(p,"w").write(s.replace(old,new))
PY
sed -n '2035p' "$SUT" | sed 's/^/    line: /'
run "FIX1: redirects REORDERED (fd1 then fd2) -> expect PASS"
# FIX 2: delete the ^PY$ terminator -> expect 2 FAILs, not 32
sed -i '2203{/^PY$/d}' "$SUT"; echo "    terminator removed: $(sed -n '2203p' "$SUT" | cut -c1-40)"
run "FIX2: NO ^PY\$ terminator -> expect small FAIL count (was 32)"
# FIX 3: capitalised default -> message must have no doubled space / no 'command not found'
python3 - "$SUT" <<'PY'
import sys,re;p=sys.argv[1];s=open(p).read()
m=re.search(r'REPOS="?([a-z0-9,\-/]+)"?', s)
print("    REPOS default matched:", m.group(1)[:60] if m else None)
s2=s.replace(m.group(1), m.group(1).replace('agent-infra','Agent-Infra',1),1)
open(p,"w").write(s2)
PY
run "FIX3: capitalised REPOS -> message integrity (no 'command not found', no doubled space)"
echo "════ TREE: $(cd "$R" && git status --porcelain scripts/orchestrator-harness/auto-rail.sh | grep . || echo 'auto-rail.sh CLEAN')"
