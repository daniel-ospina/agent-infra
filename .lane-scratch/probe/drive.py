#!/usr/bin/env python3
"""Mutation probe driver: for each spec, apply edits to target, run the suite (timeout 200), restore, verify md5."""
import hashlib, json, os, shutil, subprocess, sys

ROOT = "/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1"
os.chdir(ROOT)
SUT = "scripts/orchestrator-harness/auto-rail.sh"
TST = "scripts/orchestrator-harness/auto-rail.accounting.test.sh"
BAKS = {SUT: ".lane-scratch/probe/sut.bak", TST: ".lane-scratch/probe/tst.bak"}
BASE = "6c9d63f04ba8dd72c55cf792cca278b0"
for t, b in BAKS.items():
    if not os.path.exists(b):
        shutil.copy2(t, b)

def md5(p):
    return hashlib.md5(open(p, "rb").read()).hexdigest()

def run(spec):
    target = SUT if spec.get("target", "sut") == "sut" else TST
    bak = BAKS[target]
    base_md5 = md5(bak)
    src = open(bak, encoding="utf-8").read()
    lines = src.splitlines(keepends=True)
    try:
        if "delete_lines" in spec:
            lo, hi = spec["delete_lines"]
            src = "".join(lines[: lo - 1] + lines[hi:])
        for ed in spec["edits"]:
            old, new = ed[0], ed[1]
            want = ed[2] if len(ed) > 2 else 1
            got = src.count(old)
            if got != want:
                return f"!! APPLY-REFUSED id={spec['id']} count={got} want={want} old={old[:60]!r}"
            src = src.replace(old, new, -1 if want == 0 else want)
        open(target, "w", encoding="utf-8").write(src)
        p = subprocess.run(["timeout", "200", "bash", TST], capture_output=True, text=True)
        out = p.stdout + p.stderr
    finally:
        shutil.copy2(bak, target)
    outpath = f".lane-scratch/probe/{spec['id']}.out"
    open(outpath, "w", encoding="utf-8").write(out)
    fails = [l for l in out.splitlines() if l.startswith("FAIL")]
    restored = md5(target)
    ok = "RESTORED-OK" if restored == base_md5 else f"!! RESTORE-MISMATCH {restored}"
    print(f"\n=== {spec['id']} — {spec['what']} ===")
    print(f"rc={p.returncode} fails={len(fails)} {ok} (baseline {base_md5[:8]})")
    for l in fails[:4]:
        print("   " + l[:330])
    if len(fails) > 4:
        print(f"   … {len(fails)-4} more")
    return None

specs = json.load(open(sys.argv[1]))
for s in specs:
    err = run(s)
    if err:
        print(err)
