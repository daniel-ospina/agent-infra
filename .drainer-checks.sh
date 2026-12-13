#!/usr/bin/env bash
# drainer helper: read the verification surface of a PR's CURRENT head properly.
# Groups by (app.slug, workflow-from-details_url, job name), newest attempt by id.
# Verdict by polarity: RED if any group red; else pending if any in flight; else GREEN.
set -uo pipefail
REPO=daniel-ospina/agent-infra
PR="$1"
SHA=$(gh pr view "$PR" --repo "$REPO" --json headRefOid --jq .headRefOid)
TMP=$(mktemp)
gh api "repos/$REPO/commits/$SHA/check-runs?per_page=100&filter=all" --paginate --jq '.check_runs[]' > "$TMP" 2>/dev/null
echo "PR $PR head ${SHA:0:10}  runs=$(grep -c '"id"' "$TMP")"
python3 - "$TMP" <<'PY'
import json,sys,re,collections
rows=[]
for line in open(sys.argv[1]):
    line=line.strip()
    if not line: continue
    try: rows.append(json.loads(line))
    except Exception: pass
groups=collections.defaultdict(list)
for r in rows:
    app=(r.get('app') or {}).get('slug') or 'unknown'
    du=r.get('details_url') or ''
    m=re.search(r'/actions/runs/(\d+)', du)
    wf=m.group(1) if m else 'no-run'
    groups[(app,wf,r.get('name')) ].append(r)
green={'success','neutral','skipped'}
nonred={'success','neutral','skipped','cancelled','stale'}
red=[];flight=[]
for k,v in groups.items():
    v.sort(key=lambda r: r.get('id') or 0)
    last=v[-1]
    st=last.get('status'); c=last.get('conclusion')
    if st!='completed':
        flight.append((k[2],st))
    elif c not in nonred:
        red.append((k[2],c))
print(f"  groups={len(groups)} RED={len(red)} INFLIGHT={len(flight)}")
for n,c in sorted(red): print(f"  ❌ {n} = {c}")
for n,s in sorted(flight)[:6]: print(f"  … {n} = {s}")
PY
rm -f "$TMP"
