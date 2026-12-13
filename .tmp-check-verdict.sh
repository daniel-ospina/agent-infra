#!/usr/bin/env bash
# newest-attempt-per-check verdict for a PR.
# Grouping key per the fleet rule: (app.slug, WORKFLOW NAME, job name), newest attempt by check-run id.
# details_url carries the RUN id -> resolve it to the workflow (name + path), cached per run.
set -uo pipefail
repo="${REPO:-daniel-ospina/agent-infra}"
n="$1"
cache="$(mktemp)"
sha=$(gh pr view "$n" --repo "$repo" --json headRefOid --jq .headRefOid)

rows=$(gh api "repos/$repo/commits/$sha/check-runs?per_page=100&filter=all" --paginate \
  --jq '.check_runs[] | {id, name, status, conclusion, app: .app.slug, run: (.details_url | capture("runs/(?<r>[0-9]+)").r // "none")}')

for r in $(printf '%s' "$rows" | jq -r '.run' | sort -u); do
  if [ "$r" = "none" ]; then printf '%s\t%s\n' "$r" "none"; continue; fi
  wf=$(gh api "repos/$repo/actions/runs/$r" --jq '.name + "|" + .path' 2>/dev/null || echo "UNRESOLVED|")
  printf '%s\t%s\n' "$r" "$wf" >> "$cache"
done

printf '%s' "$rows" | jq -s --rawfile c "$cache" '
  ($c | split("\n") | map(select(length>0) | split("\t") | {(.[0]): .[1]}) | add // {}) as $wfmap
  | map(. + {wf: ($wfmap[.run] // "UNRESOLVED")})
  | group_by([.app, .wf, .name])
  | map(max_by(.id))
  | {total: length,
     in_flight: [ .[] | select(.status != "completed") | .name ],
     red: [ .[] | select(.status == "completed" and ((.conclusion as $x | ["success","neutral","skipped","cancelled","stale"] | index($x)) | not)) | "\(.name)=\(.conclusion)" ]}
  | "SHA \("'$sha'")\n  groups=\(.total)\n  IN-FLIGHT[\(.in_flight|length)]: \(.in_flight | join(", "))\n  RED[\(.red|length)]: \(.red | join(", "))"'
rm -f "$cache"
