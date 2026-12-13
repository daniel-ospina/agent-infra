#!/bin/bash
set -u
R=/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1
SUT=$R/scripts/orchestrator-harness/auto-rail.sh
BAK=$R/.lane-scratch/probe/sut.bak
cp "$SUT" "$BAK"; trap 'cp "$BAK" "$SUT"' EXIT
run() { # $1 label, $2 stdin-mode
  local out rc
  if [ "${2:-}" = stdin ]; then
    out=$( ( sleep 240 ) | timeout 60 bash "$R/scripts/orchestrator-harness/auto-rail.accounting.test.sh" 2>&1 ); rc=$?
  else
    out=$( timeout 180 bash "$R/scripts/orchestrator-harness/auto-rail.accounting.test.sh" 2>&1 ); rc=$?
  fi
  echo "════ $1 -> rc=$rc  FAILs=$(printf '%s\n' "$out" | grep -c '^FAIL')"
  echo "    arithmetic error? $(printf '%s\n' "$out" | grep -c 'syntax error in expression')"
  printf '%s\n' "$out" | grep -E '^FAIL' | head -3 | cut -c1-150 | sed 's/^/    /'
  printf '%s\n' "$out" | grep -E 'grep produced|old .* grep' | head -1 | cut -c1-170 | sed 's/^/    MSG: /'
  cp "$BAK" "$SUT"
}
# P1 probe: 0 openers, stdin held OPEN. Old code: rc=124 hang.
sed -i '2035s/"\$repo" "\$RED_CAP"/"$repo"/' "$SUT"
run "P1: 0-opener mutant WITH STDIN HELD OPEN (old code hung, rc=124)" stdin
sed -i '2035s/"\$repo" "\$RED_CAP"/"$repo"/' "$SUT"
run "P2: 0-opener mutant, normal stdin" normal
# P2 probe: duplicate opener -> exactly ONE FAIL naming found 2
python3 - "$SUT" <<'PY'
import sys
p=sys.argv[1]; L=open(p).read().split("\n")
i=[n for n,l in enumerate(L) if l.lstrip().startswith('python3 - "$repo" "$RED_CAP"')][0]
L.insert(i+1, L[i]); open(p,"w").write("\n".join(L))
PY
run "P2: duplicate-opener mutant (old: 50 FAILs + arithmetic error)" normal
cd "$R" && echo "════ TREE: $(git status --porcelain scripts/orchestrator-harness/ | grep . || echo clean)"
