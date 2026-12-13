#!/usr/bin/env python3
"""Mutation probe driver v2: file-redirected (never pipes — a spawned descendant holding the pipe hangs on EOF)."""
import hashlib, json, os, shutil, subprocess, sys

ROOT = "/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1"
os.chdir(ROOT)
SUT = "scripts/orchestrator-harness/auto-rail.sh"
TST = "scripts/orchestrator-harness/auto-rail.accounting.test.sh"
BAKS = {SUT: ".lane-scratch/probe/sut.bak", TST: ".lane-scratch/probe/tst.bak"}
BASE = "6c9d63f04ba8dd72c55cf792cca278b0"

def md5(p):
    return hashlib.md5(open(p, "rb").read()).hexdigest()

def run(spec):
    target = SUT if spec.get("target", "sut") == "sut" else TST
    bak = BAKS[target]
    base = md5(bak)
    src = open(bak, encoding="utf-8").read()
    try:
        if "delete_lines" in spec:
            lo, hi = spec["delete_lines"]
            L = src.splitlines(keepends=True)
            src = "".join(L[: lo - 1] + L[hi:])
        for ed in spec.get("edits", []):
            old, new = ed[0], ed[1]
            want = ed[2] if len(ed) > 2 else 1
            got = src.count(old)
            if got != want:
                print(f"!! APPLY-REFUSED {spec['id']} count={got} want={want} old={old[:70]!r}")
                return
            src = src.replace(old, new, want)
        open(target, "w", encoding="utf-8").write(src)
        outpath = f".lane-scratch/probe/{spec['id']}.out"
        with open(outpath, "w") as f:
            rc = subprocess.run(["timeout", "200", "bash", TST], stdout=f,
                                stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL).returncode
    finally:
        shutil.copy2(bak, target)
    out = open(f".lane-scratch/probe/{spec['id']}.out", encoding="utf-8", errors="replace").read()
    fails = [l for l in out.splitlines() if l.startswith("FAIL")]
    restored = md5(target)
    state = "RESTORED-OK" if restored == base else f"!! RESTORE-MISMATCH {restored}"
    print(f"\n=== {spec['id']} — {spec['what']}")
    print(f"    rc={rc} fails={len(fails)} {state}")
    for l in fails[:4]:
        print("    " + l[:340])
    if len(fails) > 4:
        print(f"    … {len(fails)-4} more")

for s in json.load(open(sys.argv[1])):
    run(s)
