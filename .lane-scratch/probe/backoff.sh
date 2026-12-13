#!/bin/bash
cd /home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1
for i in 1 2 3 4 5 6; do
  sleep 120
  out=$(gh pr comment 4498 --repo daniel-ospina/agent-infra --body-file .lane-scratch/dedupe.md 2>&1 | tail -1)
  echo "$(date -u +%H:%M:%SZ) try$i: $out"
  case "$out" in *too\ quickly*) continue;; *) echo DONE; break;; esac
done
