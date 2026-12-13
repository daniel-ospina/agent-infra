#!/usr/bin/env python3
"""M9: does the arm's message survive with the escaped backticks (head) vs unescaped (reverted)?"""
import hashlib, shutil, subprocess, sys

ROOT = "/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1"
SUT = ROOT + "/scripts/orchestrator-harness/auto-rail.sh"
TEST = ROOT + "/scripts/orchestrator-harness/auto-rail.accounting.test.sh"
BASE = "6c9d63f04ba8dd72c55cf792cca278b0"
revert_escape = sys.argv[1] == "reverted"


def md5(p):
    return hashlib.md5(open(p, "rb").read()).hexdigest()


shutil.copy(SUT, ROOT + "/.lane-scratch/s.bak")
shutil.copy(TEST, ROOT + "/.lane-scratch/t.bak")
try:
    s = open(SUT).read()
    old = "daniel-ospina/tortoise daniel-ospina/agent-infra daniel-ospina/dmeer}"
    assert s.count(old) == 1
    open(SUT, "w").write(s.replace(
        old, "daniel-ospina/tortoise daniel-ospina/agent-infra daniel-ospina/dmeer daniel-ospina/DMeer}"))
    if revert_escape:
        t = open(TEST).read()
        new = "\\`slug_of\\` lowercases every derived slug"
        assert t.count(new) == 1, t.count(new)
        open(TEST, "w").write(t.replace(new, "`slug_of` lowercases every derived slug"))
    r = subprocess.run(["timeout", "200", "bash", TEST], capture_output=True, text=True, cwd=ROOT)
    out = r.stdout + "\n--- STDERR ---\n" + r.stderr
    open(ROOT + "/.lane-scratch/m9-%s.out" % sys.argv[1], "w").write(out)
    print("rc=%s  variant=%s" % (r.returncode, sys.argv[1]))
    fails = [l for l in r.stdout.splitlines() if l.startswith("FAIL")]
    print("FAILs=%d" % len(fails))
    for l in fails:
        if "lowercase" in l:
            print("  " + l[:420])
    print("stderr head:", r.stderr.strip().splitlines()[:3])
finally:
    shutil.copy(ROOT + "/.lane-scratch/s.bak", SUT)
    shutil.copy(ROOT + "/.lane-scratch/t.bak", TEST)
    print("restored md5:", md5(SUT), md5(TEST))
    assert md5(SUT) == BASE
