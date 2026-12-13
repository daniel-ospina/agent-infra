#!/usr/bin/env python3
"""Read a PR head's TRUE verification surface.

Per AGENTS.md 'Reading verification state': group by (app, workflow, job name),
newest attempt per group ordered by check-run id, verdict by polarity.
"""
import json, subprocess, sys, re

REPO = "daniel-ospina/agent-infra"
GREEN = {"success", "neutral", "skipped"}
NONRED = {"success", "neutral", "skipped", "cancelled", "stale"}
INFLIGHT = {"queued", "in_progress", "waiting", "requested", "pending"}


def gh_json(path):
    out = subprocess.run(["gh", "api", path, "--paginate"], capture_output=True, text=True)
    if out.returncode != 0:
        print(f"gh api failed: {out.stderr[:400]}", file=sys.stderr)
        return []
    rows = []
    # --paginate emits one JSON object per page
    dec = json.JSONDecoder()
    s = out.stdout.strip()
    i = 0
    while i < len(s):
        while i < len(s) and s[i] in " \n\r\t":
            i += 1
        if i >= len(s):
            break
        obj, j = dec.raw_decode(s, i)
        rows.extend(obj.get("check_runs", []))
        i = j
    return rows


def workflow_of(details_url, cache):
    # details_url like https://github.com/o/r/actions/runs/<id>/job/<jid>
    m = re.search(r"/actions/runs/(\d+)/", details_url or "")
    if not m:
        return "no-actions-workflow"
    rid = m.group(1)
    if rid not in cache:
        o = subprocess.run(
            ["gh", "api", f"repos/{REPO}/actions/runs/{rid}", "--jq", ".name"],
            capture_output=True, text=True)
        cache[rid] = o.stdout.strip() if o.returncode == 0 and o.stdout.strip() else f"run-{rid}"
    return cache[rid]


def main(sha):
    runs = gh_json(f"repos/{REPO}/commits/{sha}/check-runs?per_page=100&filter=all")
    groups = {}
    cache = {}
    for r in runs:
        key = (r.get("app", {}).get("slug") if r.get("app") else None,
               workflow_of(r.get("details_url"), cache),
               r.get("name"))
        cur = groups.get(key)
        if cur is None or r["id"] > cur["id"]:
            groups[key] = r
    red, inflight, ok = [], [], []
    for key, r in sorted(groups.items()):
        st = r.get("status")
        cc = r.get("conclusion")
        label = f"{key[0]} | {key[1]} | {key[2]} = {cc or st}"
        if st != "completed":
            inflight.append(label)
        elif cc in NONRED:
            ok.append(label)
        else:
            red.append(label)
    print(f"sha={sha[:12]} groups={len(groups)} ok={len(ok)} in_flight={len(inflight)} red={len(red)}")
    for r in red:
        print("  RED       ", r)
    for r in inflight:
        print("  IN-FLIGHT ", r)
    if red:
        print("VERDICT: RED")
    elif inflight:
        print("VERDICT: NOT YET KNOWN")
    elif groups:
        print("VERDICT: GREEN")
    else:
        print("VERDICT: NOTHING READ (empty surface)")


if __name__ == "__main__":
    main(sys.argv[1])
