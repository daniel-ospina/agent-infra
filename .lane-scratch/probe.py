#!/usr/bin/env python3
"""Apply one named mutant to the SUT (or to the test file), run the suite, restore, report."""
import hashlib, os, shutil, subprocess, sys

ROOT = "/home/cmux/orchestrator-ai/wt-drainer-ai-drain-011328-491041-1"
SUT = os.path.join(ROOT, "scripts/orchestrator-harness/auto-rail.sh")
TEST = os.path.join(ROOT, "scripts/orchestrator-harness/auto-rail.accounting.test.sh")
BAK = os.path.join(ROOT, ".lane-scratch/auto-rail.sh.bak")
TBAK = os.path.join(ROOT, ".lane-scratch/test.bak")
BASE_MD5 = "6c9d63f04ba8dd72c55cf792cca278b0"


def md5(p):
    return hashlib.md5(open(p, "rb").read()).hexdigest()


def run_suite():
    try:
        r = subprocess.run(["timeout", "200", "bash", TEST], capture_output=True,
                           text=True, cwd=ROOT)
        return r.returncode, r.stdout, r.stderr
    except Exception as e:  # noqa
        return -1, "", str(e)


def main(name, target, edits):
    src = SUT if target == "sut" else TEST
    bak = BAK if target == "sut" else TBAK
    shutil.copy(src, bak)
    text = open(src).read()
    for old, new in edits:
        assert text.count(old) == 1, (name, "match count", text.count(old), old[:60])
        text = text.replace(old, new)
    open(src, "w").write(text)
    try:
        rc, out, err = run_suite()
        open(os.path.join(ROOT, ".lane-scratch", name + ".out"), "w").write(out + "\n--- STDERR ---\n" + err)
        print("=== MUTANT", name, "rc=%s" % rc)
        outl = out.splitlines()
        fails = [l for l in outl if l.startswith("FAIL")]
        print("FAILS(%d):" % len(fails))
        for l in fails:
            print("  " + l[:400])
        tail = [l for l in outl if l.startswith("PASS:")]
        print("PASS-line present:", bool(tail))
        if err.strip():
            print("STDERR:", err.strip()[:500])
    finally:
        shutil.copy(bak, src)
        assert md5(SUT) == BASE_MD5, "SUT NOT RESTORED"
        print("restored: md5(SUT)=%s md5(test)=%s" % (md5(SUT), md5(TEST)))
        print("git status:", subprocess.run(["git", "status", "--porcelain"], cwd=ROOT,
                                            capture_output=True, text=True).stdout.strip())


if __name__ == "__main__":
    name = sys.argv[1]
    target = sys.argv[2]
    import json
    edits = json.loads(sys.argv[3])
    main(name, target, [tuple(e) for e in edits])
