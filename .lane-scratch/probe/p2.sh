#!/bin/bash
set -u
REPO=/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1
SUT=$REPO/scripts/orchestrator-harness/auto-rail.sh
BAK=$REPO/.lane-scratch/probe/auto-rail.sh.bak
restore() { cp "$BAK" "$SUT"; }
trap restore EXIT
run() {
  echo "════ $1"
  out=$(timeout 180 bash "$REPO/scripts/orchestrator-harness/auto-rail.accounting.test.sh" 2>&1); rc=$?
  echo "    rc=$rc  FAILs=$(printf '%s\n' "$out" | grep -c '^FAIL')"
  printf '%s\n' "$out" | grep -E 'EXACTLY ONE candidate-search|SHEBANG|no \^PY\$ terminator|carries no SEARCH-FAILED' | head -2 | cut -c1-200 | sed 's/^/    ARM FIRED: /'
  cp "$BAK" "$SUT"
}
# 0 matching openers
sed -i '2035s/"\$repo" "\$RED_CAP"/"$repo"/' "$SUT"; sed -n '2035p' "$SUT" | sed 's/^/    line: /'
run "MUTANT C: anchor no longer matches (0 openers) — my EXACTLY-ONE assertion must fire"
# 2 matching openers
python3 - "$SUT" <<'PY'
import sys
p=sys.argv[1]; L=open(p).read().split("\n")
i=[n for n,l in enumerate(L) if l.lstrip().startswith('python3 - "$repo" "$RED_CAP"')][0]
L.insert(i+1, L[i])   # exact duplicate of the anchored line
open(p,"w").write("\n".join(L))
PY
grep -c '^[[:space:]]*python3 - "\$repo" "\$RED_CAP"[^<]*<<.PY. ' "$SUT" | sed 's/^/    matching openers now: /'
run "MUTANT D: TWO matching openers — my EXACTLY-ONE assertion must fire"
echo "════ TREE AFTER"; cd "$REPO" && (git status --porcelain scripts/orchestrator-harness/auto-rail.sh | grep . || echo "    (clean)")
