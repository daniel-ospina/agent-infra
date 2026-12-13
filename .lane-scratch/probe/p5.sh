#!/bin/bash
set -u
R=/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1
SUT=$R/scripts/orchestrator-harness/auto-rail.sh
cp "$SUT" "$R/.lane-scratch/probe/sut3.bak"; trap 'cp "$R/.lane-scratch/probe/sut3.bak" "$SUT"' EXIT
sed -i '66s/daniel-ospina\/tortoise/Daniel-Ospina\/tortoise/' "$SUT"
sed -n '66p' "$SUT" | sed 's/^/    line: /'
out=$( timeout 200 bash "$R/scripts/orchestrator-harness/auto-rail.accounting.test.sh" 2>&1 ); rc=$?
echo "    rc=$rc FAILs=$(printf '%s\n' "$out" | grep -c '^FAIL')"
printf '%s\n' "$out" | grep -E 'must be lowercase' | head -1 | cut -c1-260 | sed 's/^/    MSG: /'
echo "    'command not found' present? $(printf '%s\n' "$out" | grep -c 'command not found')"
echo "    doubled space present?      $(printf '%s\n' "$out" | grep -c "';  lowercases")"
