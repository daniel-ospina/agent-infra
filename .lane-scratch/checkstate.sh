#!/usr/bin/env bash
# compute newest-attempt-per-check surface for a PR head, polarity-based verdict
set -uo pipefail
repo=daniel-ospina/agent-infra
pr="$1"
sha=$(gh pr view "$pr" --repo "$repo" --json headRefOid --jq .headRefOid)
echo "PR #$pr head=$sha"
gh api "repos/$repo/commits/$sha/check-runs?per_page=100&filter=all" --paginate \
  --jq '.check_runs[] | "\(.name)\t\(.status)\t\(.conclusion // "null")\t\(.id)"' \
  | sort -k1,1 -k4,4nr | awk -F'\t' '!seen[$1]++ {print}' > .lane-scratch/state-$pr.txt
echo "--- newest attempt per name (${PWD}/.lane-scratch/state-$pr.txt) ---"
red=0; flight=0; green=0; nonred=0
while IFS=$'\t' read -r name status concl id; do
  if [ "$status" != "completed" ]; then flight=$((flight+1)); printf 'IN-FLIGHT  %-28s %s\n' "$name" "$status"
  else case "$concl" in
    success|neutral|skipped) green=$((green+1));;
    cancelled|stale) nonred=$((nonred+1)); printf 'NON-RED    %-28s %s\n' "$name" "$concl";;
    *) red=$((red+1)); printf 'RED        %-28s %s\n' "$name" "$concl";;
  esac; fi
done < .lane-scratch/state-$pr.txt
echo "--- green=$green nonred=$nonred inflight=$flight red=$red ---"
if [ $red -gt 0 ]; then echo "VERDICT: RED"; elif [ $flight -gt 0 ]; then echo "VERDICT: NOT-YET-KNOWN"; elif [ $((green+nonred)) -gt 0 ]; then echo "VERDICT: GREEN"; else echo "VERDICT: EMPTY-SURFACE"; fi
