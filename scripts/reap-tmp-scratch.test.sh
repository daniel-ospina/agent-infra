#!/usr/bin/env bash
# Real process references, isolated scratch root. No host cleanup.
set -eu
umask 077
here="$(cd "$(dirname "$0")" && pwd -P)"
base="$(mktemp -d "${TMPDIR:-/tmp}/scratch-test.XXXXXXXX")"
trap 'rm -rf "$base"' EXIT
base="$(cd "$base" && pwd -P)"
python3 -IB - "$here" "$base" <<'PY'
import os, pathlib, subprocess, sys

if sys.platform != "linux":
    sys.exit(0)
here, base = map(pathlib.Path, sys.argv[1:])
leader, worker = base / "leader", base / "worker"
leader.mkdir()
worker.mkdir()
(leader / "alias").symlink_to("/proc/thread-self/cwd")
program = """
import ctypes, os, threading

def hold():
    if ctypes.CDLL(None, use_errno=True).unshare(0x00000200):  # CLONE_FS
        raise OSError(ctypes.get_errno(), "unshare")
    os.chdir(os.environ["WORKER_DIR"])
    print(threading.get_native_id(), flush=True)
    threading.Event().wait()

thread = threading.Thread(target=hold)
thread.start()
thread.join()
"""
held, idle = worker / "uv-held.lock", worker / "uv-idle.lock"
failures = []
for arg in (held.name, "/proc/thread-self/cwd/" + held.name, "alias/" + held.name):
    for file in (held, idle):
        file.touch()
        os.utime(file, (1, 1))
    with subprocess.Popen([sys.executable, "-c", program, arg], cwd=leader,
                          env=dict(os.environ, WORKER_DIR=str(worker)), stdout=subprocess.PIPE) as holder:
        try:
            tid = int(holder.stdout.readline())
            proc = pathlib.Path("/proc") / str(holder.pid)
            task = proc / "task" / str(tid)
            assert os.readlink(proc / "cwd") == str(leader)
            assert os.readlink(task / "cwd") == str(worker)
            result = subprocess.run(["bash", str(here / "reap-tmp-scratch.sh"), "--apply", "--root", str(worker)],
                                    capture_output=True, text=True)
            assert holder.poll() is None and os.readlink(task / "cwd") == str(worker)
            if result.returncode or not held.is_file() or idle.exists():
                failures.append((arg, result.returncode, result.stdout, result.stderr))
            else:
                print("PASS worker cwd", arg)
        finally:
            holder.terminate()
assert not failures, failures
PY

# A second readable process must never mask a missing argv-only holder.
python3 -IB - "$here" "$base" <<'PY'
import itertools, os, pathlib, subprocess, sys

here, base = map(pathlib.Path, sys.argv[1:])
proc = base / "argv" / "proc"
proc.mkdir(parents=True)
(proc / "self").symlink_to("11")
for pid in ("11", "22"):
    folder = proc / pid
    folder.mkdir()
    (folder / "cwd").symlink_to(base)
    (folder / "exe").symlink_to(sys.executable)
    (folder / "stat").write_text(f"{pid} (fixture) S 1 1 1 1 1 0")
    (folder / "cmdline").write_bytes(b"wait\0")
cmdline = proc / "22" / "cmdline"
for tool in ("lsof", "ps"):
    probe = base / tool
    probe.write_text('#!/bin/sh\ncat "$0.data"\n')
    probe.chmod(0o700)
linux = dict(LP_PROC_ROOT=str(proc))
portable = dict(LP_PROC_ROOT=str(base / "no-proc"), LP_LSOF_PROBE=str(base / "lsof"),
                LP_PS_PROBE=str(base / "ps"))

def check(label, env, expected):
    result = subprocess.run(["bash", str(here / "reap-tmp-scratch.sh"), "--apply", "--root", str(root)],
                            env=dict(os.environ, **env), capture_output=True, text=True)
    assert result.returncode == expected, (label, result.returncode, result.stdout, result.stderr)
    if expected == 3:
        assert "census=unreadable candidates=? reaped=? kept=? unmeasurable=? failed=? would_free_mb=?" in result.stdout
    else:
        assert "census=ok candidates=0 reaped=0 kept=2" in result.stdout, (label, result.stdout)
    assert "REMOVED " not in result.stdout and absolute.is_file() and relative.is_file(), label
    print("PASS argv", label)

def lsof_name(directory):
    return os.fsencode(directory).replace(b"\\", b"\\\\").replace(b"\t", b"\\t").replace(b"\n", b"\\n")

for sep, inside in itertools.product((" ", "\t", "\n", "-"), (False, True)):
    root = base / ("parent" + sep + ("cwd" if inside else "dir"))
    root.mkdir()
    absolute, relative = root / "uv-abs.lock", root / "uv-rel.lock"
    for file in (absolute, relative):
        file.touch()
        os.utime(file, (1, 1))
    cwd = root if inside else base
    (proc / "22" / "cwd").unlink()
    (proc / "22" / "cwd").symlink_to(cwd)
    args = [str(absolute), str(relative.relative_to(cwd))]
    raw = b"wait\0" + b"\0".join(map(os.fsencode, args)) + b"\0"
    cmdline.write_bytes(raw)
    if sep == " " and not inside:
        cmdline.write_bytes(raw + b"a" * 300 + b"\0")
        check("single component beyond NAME_MAX", linux, 0)
        cmdline.write_bytes(raw)
    check("proc " + repr(root.name), linux, 0)
    if sys.platform == "linux" and sep == "-" and inside:
        # The holder disappears between the argv read and the link walk.
        missing = proc / "99999999"
        cmdline.parent.rename(missing)
        (missing / "cmdline").write_bytes(b"wait\0/proc/self/cwd/uv-rel.lock\0/proc/99999999/cwd/uv-abs.lock\0")
        check("captured holder cwd", linux, 0)
        (missing / "cwd").unlink()
        check("missing holder cwd", linux, 3)
        (missing / "cwd").symlink_to(cwd)
        missing.rename(cmdline.parent)
        private = base / "private"
        private.mkdir(mode=0o700)
        for target in ("/proc/self/cwd", "/proc/thread-self/cwd", str(absolute)):
            alias = private / "alias"
            alias.symlink_to(target)
            arg = alias if target == str(absolute) else alias / absolute.name
            cmdline.write_bytes(b"wait\0" + os.fsencode(arg) + b"\0uv-rel.lock\0")
            check("readable alias " + target, linux, 0)
            if os.geteuid():
                private.chmod(0)
                try:
                    check("unreadable alias " + target, linux, 3)
                finally:
                    private.chmod(0o700)
            alias.unlink()
        cmdline.write_bytes(raw)
    with subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", *args], cwd=cwd) as holder:
        try:
            pids = [os.getpid(), holder.pid]
            lsof = base / "lsof.data"
            rows = [b"p%d\0\nn" % pid + lsof_name(path) + b"\0\n" for pid, path in zip(pids, (os.getcwd(), cwd))]
            lsof.write_bytes(b"".join(rows))
            ps = base / "ps.data"
            first = b"  %d\n" % pids[0]
            second = b"  %d\n" % holder.pid
            ps.write_bytes(first + second)
            check("portable " + repr(root.name), portable, 0)
            if sep == "-" and inside:
                for label, data in (("missing pid", first), ("partial row", first + second[:-1]),
                                    ("unterminated extra pid", first + second + b"  99999999"),
                                    ("malformed row", first + b"?\n"), ("empty ps", b"")):
                    ps.write_bytes(data)
                    check(label, portable, 3)
                ps.write_bytes(first + second)
                lsof.write_bytes(rows[0])
                check("missing lsof pid", portable, 3)
                lsof.write_bytes(b"".join(rows))
                check("missing ps", dict(portable, LP_PS_PROBE=str(base / "absent")), 3)
                (base / "ps").write_text('#!/bin/sh\ncat "$0.data"\nexit 1\n')
                check("failed ps", portable, 3)
            assert holder.poll() is None
        finally:
            holder.terminate()

cmdline.unlink()
check("missing cmdline", linux, 3)
cmdline.write_bytes(raw[:-1])
check("partial cmdline", linux, 3)
cmdline.write_bytes(b"")
check("empty cmdline", linux, 3)
if os.geteuid():
    cmdline.write_bytes(raw)
    cmdline.chmod(0)
    check("unreadable cmdline", linux, 3)
    cmdline.chmod(0o600)

if sys.platform == "linux":
    folder = cmdline.parent
    tasks = folder / "task"
    leader, worker = tasks / "22", tasks / "23"
    for task, directory in ((leader, base), (worker, root)):
        task.mkdir(parents=True)
        (task / "stat").write_text(f"{task.name} (thread) S 1 1 1 1 1 0")
        (task / "cwd").symlink_to(directory)
    (folder / "cwd").unlink()
    (folder / "cwd").symlink_to(base)
    (worker / "root").symlink_to(root)
    cmdline.write_bytes(b"wait\0--file=uv-rel.lock\0/proc/thread-self/root/uv-abs.lock\0")
    check("distinct thread cwd and root", linux, 0)
    (worker / "cwd").unlink()
    check("missing live task cwd", linux, 3)
    (worker / "cwd").symlink_to(root)
    if os.geteuid():
        tasks.chmod(0)
        try:
            check("unreadable task directory", linux, 3)
        finally:
            tasks.chmod(0o700)
    tasks.rename(folder / "saved")
    tasks.symlink_to("absent")
    check("broken task directory", linux, 3)
    tasks.unlink()
    (folder / "saved").rename(tasks)

    for path in (folder, leader):
        (path / "stat").write_text("22 (leader) Z 1 1 1 1 1 0")
        (path / "cwd").unlink()
    (folder / "exe").rename(worker / "exe")
    check("zombie leader with live worker", linux, 0)
    cmdline.rename(worker / "cmdline")
    cmdline.touch()
    check("worker supplies shared argv", linux, 0)
    (worker / "cmdline").write_bytes(b"wait\0partial")
    check("partial live worker cmdline", linux, 3)
PY

export REAP_TMP_ROOT="$base/root"
mkdir "$REAP_TMP_ROOT"
python3 -IB - "$here" "$REAP_TMP_ROOT" <<'PY'
import fcntl, mmap, os, pathlib, re, socket, subprocess, sys, time

here, root = (pathlib.Path(x).resolve() for x in sys.argv[1:])
owner = here / "reap-tmp-scratch.sh"
old = time.time() - 172800

def run(code, *args, cwd=None, **settings):
    p = subprocess.run(["bash", str(owner), *args], text=True, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, cwd=cwd, env=dict(os.environ, **settings))
    print(p.stdout, end="")
    assert p.returncode == code, (p.returncode, code)
    assert p.stdout.count("SUMMARY class=tmp-scratch ") == 1
    return p.stdout

def age(path):
    os.utime(path, (old, old), follow_symlinks=False)

base = root.parent / "roots"
outside = base / "outside"
(outside / "child" / "sub").mkdir(parents=True)
(base / "intended").mkdir()
(base / "alias").symlink_to(outside)
(base / "intended" / "alias").symlink_to(outside / "child")
for spelling, target in (("alias", outside), ("alias/.", outside), ("intended/alias/..", outside),
                         ("intended/alias/sub", outside / "child" / "sub"), ("outside/child/..", outside)):
    candidate = target / "uv-outside.lock"
    candidate.touch()
    age(candidate)
    for path in (str(base) + "/" + spelling, spelling):
        output = run(3, "--apply", "--root", path, cwd=base)
        assert "census=unreadable candidates=? reaped=?" in output and candidate.is_file(), path
        assert "REMOVED " not in output
output = run(0, "--apply", "--root", "outside/./child/sub", cwd=base)
assert "reaped=1 " in output and not (outside / "child" / "sub" / "uv-outside.lock").exists()
print("PASS scratch root components")

if sys.platform == "linux":
    (root / "alias").symlink_to("/proc/self/cwd")
    held, idle = root / "uv-held.lock", root / "uv-idle.lock"
    for prefix in ("/proc/self/cwd", "/proc/thread-self/cwd", "alias"):
        for file in (held, idle):
            file.touch()
            age(file)
        arg = prefix + "/" + held.name
        with subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", arg], cwd=root) as holder:
            try:
                output = run(0, "--apply")
                assert holder.poll() is None and held.is_file() and not idle.exists(), arg
                assert "candidates=1 reaped=1 kept=1 " in output, arg
            finally:
                holder.terminate()
        print("PASS holder", arg)
    held.unlink()
    (root / "alias").unlink()

def tree(name):
    d = root / name
    d.mkdir()
    (d / ".pi-tmp-scratch").touch()
    (d / ".venv").mkdir()
    (d / ".venv" / "data").touch()
    return d

producers = set(re.findall(r'/(pi-reap-pr[\w-]*)\.XXXXXX', (here / "pi-reap-worktrees.sh").read_text()))
assert {"pi-reap-pr", "pi-reap-presv", "pi-reap-prrows"} <= producers
drop = {"pi-bash-big.log", "uv-old.lock", "gh-rest-read.foo", "pi-reap-git.ABC.ct"}
drop.update(n + ".sample" for n in producers if n != "pi-reap-presv")
for name in drop | {"pi-reap-presv.sample", "pi-reap-presv.sample.tgz", "unrelated", "uv-open.lock",
                    "pi-bash-map.log", "pi-bash-fresh.log", "pi-bash-lock.log"}:
    (root / name).write_bytes(b"x")

for name in ["pi-verify-old", "pi-test-ok", "vfy-live", "vfy-young", "vfy-git", "vfy-socket",
             "vfy-fifo", "vfy-bare", "ssh-old", "tmux-1", "cmux1", "systemd-private-x",
             ".ICE-unix", ".X11-unix", "cell-home", "pi-test-unmarked"]:
    tree(name)
drop.update(["pi-verify-old", "pi-test-ok"])
(root / "pi-test-unmarked" / ".pi-tmp-scratch").unlink()
(root / "vfy-git" / ".venv" / ".git").touch()
for runtime in (".ICE-unix", ".X11-unix", "systemd-private-id", "ssh-x", "tmux-1", "cmux1"):
    (tree("vfy-runtime-" + runtime) / ".venv" / runtime).mkdir()
for n in ("HEAD", "refs", "objects"):
    (root / "vfy-bare" / n).mkdir()
(root / "pi-bash-link.log").symlink_to(root / "unrelated")
os.mkfifo(root / "vfy-fifo" / "data")
sock = socket.socket(socket.AF_UNIX)
os.chdir(root / "vfy-socket")
sock.bind("sock")
os.chdir(root / "vfy-live" / ".venv")
opened = (root / "uv-open.lock").open()
locked = (root / "pi-bash-lock.log").open()
fcntl.flock(locked, fcntl.LOCK_EX)
# Close the backing descriptor, leaving only a mapping.
import ctypes
libc = ctypes.CDLL(None)
libc.mmap.restype = ctypes.c_void_p
with (root / "pi-bash-map.log").open() as backing:
    mapping = libc.mmap(None, 1, mmap.PROT_READ, mmap.MAP_PRIVATE, backing.fileno(), 0)
    assert mapping != ctypes.c_void_p(-1).value
for path in root.rglob("*"):
    age(path)
(root / "vfy-young" / ".venv" / "data").touch()
(root / "pi-bash-fresh.log").touch()
initial = set(root.iterdir())
output = run(5, "--dry-run")
assert set(root.iterdir()) == initial and "reaped=0 " in output
assert f"candidates={len(drop)} " in output
run(3, "--apply", LP_CENSUS_UNAVAILABLE="1")
run(3, "--apply", "--min-age", "0")
run(3, "--dry-run", REAP_TMP_ROOT="")
run(3, "--apply", TB_TIMEOUT_BIN="/no/such/timeout")
fd = os.open(root, os.O_RDONLY)
fcntl.flock(fd, fcntl.LOCK_EX)
assert "lock" in run(3, "--apply")
os.close(fd)
assert set(root.iterdir()) == initial
output = run(0, "--apply")
assert f"reaped={len(drop)} " in output
assert set(root.iterdir()) == initial - {root / n for n in drop}
assert "candidates=0 " in run(0, "--dry-run")
print("PASS scratch fixtures")
PY

# Exercise the actual entry point and its state fallback, with no writable primary.
export DISK_REAPER_STATE_DIR="$base/unusable/state" DISK_REAPER_TMPFS_ROOT="$base/shm"
export DISK_REAPER_STATE_DIR_FALLBACKS="$base/shm/fallback" TMP_SCRATCH_REAPER="$here/reap-tmp-scratch.sh"
export REAP_TMP_ROOT="$base/integration"
mkdir "$base/shm" "$REAP_TMP_ROOT"
touch "$base/unusable"
touch -t 200101010000 "$REAP_TMP_ROOT/uv-integration.lock"
bash "$here/disk-reaper.sh" --only tmp-scratch --apply >"$base/out" || { cat "$base/out"; exit 1; }
test ! -e "$REAP_TMP_ROOT/uv-integration.lock"
grep -Fx 'reaped_tmp_scratch=1' "$base/shm/fallback/disk-reaper.status"
# Use the real wrapper, delegate and both watchdog implementations. A
# nested process group would hold the capture pipe open and finish late.
(
    mkdir -p "$base/slow/lib"
    cp "$here/reap-tmp-scratch.sh" "$base/slow/"
    cp "$here/lib/bounded.sh" "$base/slow/lib/"
    cat >"$base/slow/lib/tmp_scratch.py" <<'PY'
import os, pathlib, time
root = pathlib.Path(os.environ["REAP_TMP_ROOT"])
(root / "started").touch()
time.sleep(3)
(root / "finished").touch()
PY
    export TMP_SCRATCH_REAPER="$base/slow/reap-tmp-scratch.sh"
    for limits in 1:8:0 8:1:1; do
        IFS=: read -r DISK_REAPER_CLASS_TIMEOUT REAP_TMP_TIMEOUT_SECONDS TB_TIMEOUT_FORCE_INTERNAL <<<"$limits"
        export DISK_REAPER_CLASS_TIMEOUT REAP_TMP_TIMEOUT_SECONDS TB_TIMEOUT_FORCE_INTERNAL
        rc=0
        bash "$here/disk-reaper.sh" --only tmp-scratch --dry-run >"$base/slow.log" 2>&1 || rc=$?
        test "$rc" = 3 && test -e "$REAP_TMP_ROOT/started" || { cat "$base/slow.log"; exit 1; }
        test ! -e "$REAP_TMP_ROOT/finished"
        rm "$REAP_TMP_ROOT/started"
    done
)
# The older, less restrictive gitless arm cannot reclaim a reserved name.
mkdir -p "$base/legacy/pi-verify-evidence" "$base/legacy/vfy-unknown"
touch -t 200101010000 "$base/legacy/"*
REAP_AW_STATE_DIR="$base/state" REAP_AW_LOG="$base/log" HOME="$base" \
    bash "$here/reap-abandoned-worktrees.sh" --root "$base/legacy" --include-gitless --apply >"$base/legacy.log"
test -d "$base/legacy/pi-verify-evidence"
test -d "$base/legacy/vfy-unknown"
test "$(grep -c 'reason=reserved-scratch-or-runtime' "$base/legacy.log")" = 2

# Inject observations at the probe boundary, never through an apply-time test switch.
python3 -IB - "$here" "$base" <<'PY'
import io, os, pathlib, sys, json
from unittest.mock import patch
here, base = map(pathlib.Path, sys.argv[1:])
sys.path.insert(0, str(here / "lib"))
import tmp_scratch as worker

mounts = worker.linux_mounts([
    b"1 0 8:1 / / rw - ext4 /dev/root rw\n",
    b"2 1 0:2 / /proc rw - proc proc rw\n",
    b"3 1 8:1 / /tmp/vfy-bind/a\\040b rw - ext4 /dev/root rw\n",
    b"4 1 8:1 /tmp/vfy-source/sub /mnt/fixture rw - ext4 /dev/root rw\n",
    b"5 1 8:2 /volume/tmp /scratch rw - ext4 /dev/extra rw\n",
    b"6 1 8:2 /volume/tmp/pi-test-src/sub /mnt/second rw - ext4 /dev/extra rw\n",
    b"7 1 0:4 net:[123] /tmp/vfy-namespace/net rw - nsfs nsfs rw\n",
])
assert worker.protected("/tmp/vfy-namespace", mounts)
assert worker.protected("/tmp/vfy-bind", mounts)
assert worker.protected("/tmp/vfy-source", mounts) and "/mnt/fixture" in mounts
assert worker.protected("/scratch/pi-test-src", mounts) and "/mnt/second" in mounts
assert not worker.protected("/tmp/pi-test-src", mounts)
assert not worker.protected("/tmp/vfy-bin", mounts)
for invalid in ([], [b"bad\n"], [b"1 0 0:2 / /proc rw - proc proc rw,hidepid=2\n"]):
    try:
        worker.linux_mounts(invalid)
    except ValueError:
        continue
    raise AssertionError("bad mount census accepted")
mac = b"p1\0\nfcwd\0n" + os.fsencode(os.getcwd()) + b"\0\nfrtd\0n/private/tmp/vfy-mac/data\0\n"
assert worker.protected("/private/tmp/vfy-mac", worker.mac_paths(mac))
for field in (b"fNOFD", b"ftxt\0nregion info error: Operation not permitted",
              b"fcwd\0ncwd|rtd info error: Permission denied",
              b"ftwd\0nthread info error: Permission denied", b"f3\0nno more information",
              b"f4\0nvnode: Permission denied", b"f4\0nunknown file type: 20",
              b"f5\0nFILEPORT info error: Permission denied"):
    try:
        worker.mac_paths(mac + b"p2\0\n" + field + b"\0\n")
    except ValueError:
        continue
    raise AssertionError("incomplete lsof accepted")
assert worker.mac_paths(mac + b"f4\0nvnode: FD unavailable\0\n") == worker.mac_paths(mac)
with patch("subprocess.run") as probe:
    probe.return_value.stderr = b"lsof: PID 2 information error: Permission denied\n"
    probe.return_value.stdout = mac
    try:
        worker.privileged(["/usr/sbin/lsof"])
    except ValueError:
        pass
    else:
        raise AssertionError("incomplete lsof with warnings accepted")

assert worker.lsof_path(rb"/a\\t/b\x20c") == "/a\\t/b c"
for ambiguous in (b"/a^A", rb"/a\q", b"/a\\"):
    try:
        worker.lsof_path(ambiguous)
    except ValueError:
        continue
    raise AssertionError("ambiguous lsof path accepted")

# Exercise Darwin framing on either host. Bytes after argc are private.
def darwin_args(data):
    def sysctl(mib, count, buf, size, *unused):
        assert list(mib) == [1, 49, 23] and count == 3
        buf.raw = data
        size._obj.value = len(data)
        return 0
    with patch("ctypes.CDLL") as library, patch("sys.argv", ["probe", "23"]), patch("sys.stdout", io.StringIO()) as output:
        library.return_value.sysctl.side_effect = sysctl
        exec(worker.DARWIN_ARGV, {})
        return json.loads(output.getvalue())["23"]

assert darwin_args((2).to_bytes(4, sys.byteorder) + b"/bin/ls\0\0uv-live.lock\0NOT_AN_ARGUMENT=1\0") == ["", "uv-live.lock"]
prefix = (3).to_bytes(4, sys.byteorder) + b"/bin/tool".ljust(16, b"\0") + b"tool\0"
for sep in (b" ", b"\t", b"\n"):
    path = b"parent" + sep + b"dir/uv-live.lock"
    data = prefix + b"/" + path + b"\0" + path
    assert darwin_args(data + b"\0NOT_AN_ARGUMENT=1\0") == ["tool", os.fsdecode(b"/" + path), os.fsdecode(path)]
    try:
        darwin_args(data)
    except ValueError:
        continue
    raise AssertionError("truncated kernel argument accepted")

# Only root holds the candidate. Isolate the Linux probe with a tiny proc tree.
if sys.platform == "linux":
    proc = base / "proc"
    task = proc / str(os.getpid()) / "task" / str(os.getpid())
    (task / "fd").mkdir(parents=True)
    (task / "ns").mkdir()
    (task / "ns" / "mnt").touch()
    local = b"1 0 8:1 / / rw - ext4 /dev/root rw\n2 1 0:2 / /proc rw - proc proc rw\n"
    (task / "mountinfo").write_bytes(local)
    for p in (task, task.parent.parent):
        (p / "stat").write_text("1 (process) S 1 1 1 1 1 0")
    (task.parent.parent / "maps").touch()
    (task / "maps").write_text("1000-2000 rw-p 00000000 00:00 0\n")
    for n in ("root", "cwd", "exe"):
        (task / n).touch()
    output = io.StringIO()
    with patch("sys.stdout", output):
        exec(worker.PROC.replace("/proc", str(proc)), {})
    assert list(worker.identity((task / "root").stat())) in json.loads(output.getvalue())[0]
    # A second namespace can bind a tree even when the host has no such mount.
    peer = proc / "99999998" / "task" / "99999998"
    (peer / "fd").mkdir(parents=True)
    (peer / "ns").mkdir()
    (peer / "ns" / "mnt").touch()
    for n in ("cwd", "exe", "root", "maps", "stat"):
        os.link(task / n, peer / n)
    os.link(peer / "stat", peer.parent.parent / "stat")
    (peer / "mountinfo").write_bytes(local + b"3 1 8:1 /tmp/vfy-peer/sub /mnt/work rw - ext4 /dev/root rw\n")
    with patch("sys.stdout", io.StringIO()) as output:
        exec(worker.PROC.replace("/proc", str(proc)), {})
    views = json.loads(output.getvalue())[1]
    assert not worker.protected("/tmp/vfy-peer", worker.linux_mounts(io.BytesIO(local)))
    assert worker.protected("/tmp/vfy-peer", worker.linux_mounts(io.BytesIO(local), views))
    (peer / "mountinfo").write_bytes(b"")
    with patch("time.sleep"):
        try:
            exec(worker.PROC.replace("/proc", str(proc)), {})
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("empty peer mountinfo accepted")
    (peer / "stat").unlink()
    (peer / "stat").write_text("3 (peer) Z 1 1 1 1 1 0")
    # The task can still be listed after its exe disappears. A confirmed
    # exit on retry is safe, a persistently unreadable task is not.
    exiting = task.parent / "99999999"
    exiting.mkdir()
    for n in ("root", "cwd"):
        (exiting / n).touch()
    (exiting / "stat").write_text("2 (worker) S 1 1 1 1 1 0")
    with patch("time.sleep") as wait:
        try:
            exec(worker.PROC.replace("/proc", str(proc)), {})
        except FileNotFoundError:
            assert wait.call_count == 2
        else:
            raise AssertionError("persistent missing exe accepted")
    def finish_exit(delay):
        assert delay > 0
        (exiting / "stat").write_text("2 (worker) Z 1 1 1 1 1 0")
    with patch("sys.stdout", io.StringIO()), patch("time.sleep", side_effect=finish_exit) as wait:
        exec(worker.PROC.replace("/proc", str(proc)), {})
        assert wait.call_count == 1
    # A zombie leader has an empty maps file even when its sibling
    # still uses a file without holding a descriptor.
    (task / "stat").write_text("1 (leader) Z 1 1 1 1 1 0")
    (task / "maps").write_bytes(b"")
    (exiting / "stat").write_text("2 (worker) S 1 1 1 1 1 0")
    (exiting / "exe").touch()
    (exiting / "fd").mkdir()
    (exiting / "ns").mkdir()
    (exiting / "ns" / "mnt").touch()
    (exiting / "mountinfo").write_bytes(local)
    (exiting / "maps").write_text("1000-2000 r--p 00000000 08:01 1234 /tmp/uv-held.lock\n")
    with patch("sys.stdout", io.StringIO()) as output:
        exec(worker.PROC.replace("/proc", str(proc)), {})
    assert [os.makedev(8, 1), 1234] in json.loads(output.getvalue())[0]
    (exiting / "maps").write_bytes(b"")
    with patch("time.sleep"):
        try:
            exec(worker.PROC.replace("/proc", str(proc)), {})
        except ProcessLookupError:
            pass
        else:
            raise AssertionError("empty live maps accepted")

for scenario in ("mount", "open", "replace", "young", "foreign", "nested"):
    root = base / scenario
    root.mkdir()
    candidate = root / "pi-bash-old.log"
    candidate.touch()
    os.utime(candidate, (1, 1))
    if scenario == "nested":
        candidate.unlink()
        candidate = root / "vfy-nested"
        candidate.mkdir()
        for name in (worker.MARKER, "evidence", "late"):
            (candidate / name).touch()
            os.utime(candidate / name, (1, 1))
        os.utime(candidate, (1, 1))
    opened = []
    def checks():
        yield set(), set()
        if scenario == "open":
            opened.append(candidate.open())
            yield original()
        elif scenario == "mount":
            yield {str(candidate)}, set()
        else:
            if scenario == "nested":
                (candidate / "late").touch()
            elif scenario == "replace":
                candidate.rename(root / "original")
                candidate.touch()
                os.utime(candidate, (1, 1))
            elif scenario == "young":
                candidate.touch()
            yield set(), set()
    original = worker.census
    observations = checks()
    with patch.object(worker, "shared_paths", return_value=set()), \
         patch.object(worker, "census", side_effect=observations), \
         patch("os.geteuid", return_value=-1 if scenario == "foreign" else os.getuid()), \
         patch("sys.stdout", new_callable=io.StringIO) as output:
        assert worker.sweep(str(root), "apply", "86400") == 0
    print(output.getvalue(), end="")
    if scenario == "foreign":
        assert f"KEPT {candidate} reason=ownership-device-or-age" in output.getvalue().splitlines()
    assert candidate.exists()
    if scenario == "nested":
        assert (candidate / "evidence").is_file()
    for f in opened:
        f.close()

# Resume denied walks against real links while controlling both permission boundaries.
import contextlib, errno, subprocess
root = base / "foreign-args"
root.mkdir()
held, idle = root / "uv-held.lock", root / "uv-idle.lock"
private = base / "foreign-private"
private.mkdir()
alias = private / "alias"
config = private / "config.json"
config.touch()
lstat = os.lstat
readlink = os.readlink
open_fd = os.open
shared = worker.shared_paths

def unprivileged_paths(path):
    with patch("os.geteuid", return_value=1000):
        return shared(path)

def age_controls():
    for file in (held, idle):
        file.touch()
        os.utime(file, (1, 1))

def check_foreign(case, alias):
    private = alias.parent

    def denied(path, *args, **kwargs):
        fd = kwargs.get("dir_fd")
        if case in ("open", "parent", "parent-only"):
            name, directory = (private.name, private.parent) if case == "open" else ("..", private)
            if fd is not None and path == name and os.path.samestat(os.fstat(fd), directory.stat()):
                raise PermissionError(errno.EACCES, "permission denied", path)
            return open_fd(path, *args, **kwargs)
        if fd is not None and os.path.samestat(os.fstat(fd), private.stat()):
            raise PermissionError(errno.EACCES, "permission denied", path)
        return (readlink if case == "readlink" else lstat)(path, **kwargs)

    def resolve(argv, data=None):
        assert argv == ["/usr/bin/python3", "-ISB", "-c", worker.RESOLVE_LINKS]
        walks = json.loads(data)["walks"]
        assert len(walks) == 1
        if case in ("deep", "open"):
            assert len(os.fsencode(walks[0][2])) > 4466 and walks[0][3] == ["settings"], walks
        probe = denied if case == "unresolved" else lstat
        with patch("os.lstat", probe), patch("os.readlink", readlink), patch("os.open", open_fd), \
             patch("sys.stdin", io.BytesIO(data)), \
             patch("sys.stdout", io.StringIO()) as result:
            exec(worker.RESOLVE_LINKS, {})
        return result.getvalue().encode()

    age_controls()
    if alias.is_symlink():
        alias.unlink()
    arg = alias
    cwd = str(base)
    if case in ("direct", "readlink", "unresolved", "deep", "open"):
        alias.symlink_to(held)
    elif case in ("parent", "parent-only"):
        arg = private / ".."
        if case == "parent":
            arg = arg / root.name / held.name
    elif case == "config":
        arg = config
    else:
        alias.symlink_to("/proc/" + case + "/cwd")
        arg = alias / held.name
        if case == "self":
            cwd = str(root)
    tasks = [("22", cwd, "/"), ("23", str(root), "/")]
    record = ("22", cwd, None, "/", tasks, [str(arg), str(arg)])
    operation = "os.open" if case in ("open", "parent", "parent-only") else "os.lstat"
    if case == "readlink":
        operation = "os.readlink"
    with patch.object(worker, "process_args", return_value=[record]), \
         patch.object(worker, "census", return_value=(set(), set())), \
         patch.object(worker, "shared_paths", side_effect=unprivileged_paths), \
         patch.object(worker, "privileged", side_effect=resolve) as probe, \
         patch(operation, denied), patch("sys.platform", "linux"), \
         patch.dict(os.environ, LP_PROC_ROOT=""), patch("signal.alarm"), patch("signal.signal"), \
         patch("sys.argv", ["worker", str(root), "apply", "86400", "60"]), \
         patch("sys.stdout", io.StringIO()) as output, patch("sys.stderr", io.StringIO()) as errors:
        rc = worker.main()
    assert rc == (3 if case == "unresolved" else 0), (case, rc, errors.getvalue())
    assert held.is_file() == (case not in ("config", "parent-only")), (case, output.getvalue())
    assert idle.is_file() == (case == "unresolved"), (case, output.getvalue())
    assert probe.called, case
    if case == "unresolved":
        assert "PermissionError" in errors.getvalue() and "REMOVED " not in output.getvalue()
    print("PASS foreign arguments", case)

def check_live(arg, label, *extra):
    with subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", str(arg), *extra]) as holder:
        try:
            result = subprocess.run(["bash", str(here / "reap-tmp-scratch.sh"), "--apply", "--root", str(root)],
                                    capture_output=True, text=True)
            assert holder.poll() is None and result.returncode == 0, (label, result.stdout, result.stderr)
            assert held.is_file() and not idle.exists(), (label, result.stdout)
            assert "census=ok candidates=1 reaped=1 kept=1 " in result.stdout, result.stdout
            print("PASS live host census", label)
        finally:
            holder.terminate()

def check_root_owned(private, name):
    age_controls()
    alias = private / name
    sudo = ["/usr/bin/sudo", "-n"]
    subprocess.run([*sudo, "mkdir", "-m", "0700", str(private)], check=True)
    try:
        subprocess.run([*sudo, "ln", "-s", str(held), str(alias)], check=True)
        assert private.stat().st_uid == 0 and private.stat().st_mode & 0o777 == 0o700
        assert not os.access(private, os.X_OK)
        check_live(alias, "root-owned " + name)
    finally:
        subprocess.run([*sudo, "rm", "-f", "--", str(alias)], check=True)
        subprocess.run([*sudo, "rmdir", "--", str(private)], check=True)

if sys.platform == "linux":
    age_controls()
    check_live(held, "single component beyond NAME_MAX", "a" * 300)
    can_sudo = os.geteuid() and pathlib.Path("/usr/bin/sudo").exists() and \
        subprocess.run(["/usr/bin/sudo", "-n", "true"], capture_output=True).returncode == 0
    if can_sudo:
        check_root_owned(base / "root-private", "alias")

    # Each link fits in the kernel's buffer. Their combined expansion does not.
    with contextlib.ExitStack() as cleanup:
        anchor = base / "expanded-arguments"
        anchor.mkdir()
        fd = os.open(anchor, os.O_RDONLY | os.O_DIRECTORY)
        cleanup.callback(os.close, fd)
        for name in ("first", "next"):
            component = name[0] * 200
            os.symlink("/".join([component] * 11), name, dir_fd=fd)
            cleanup.callback(os.unlink, name, dir_fd=fd)
            for _ in range(11):
                os.mkdir(component, dir_fd=fd)
                cleanup.callback(os.rmdir, component, dir_fd=fd)
                fd = os.open(component, os.O_RDONLY | os.O_DIRECTORY, dir_fd=fd)
                cleanup.callback(os.close, fd)
        deep = anchor / "first" / "next"
        os.symlink(held, "settings", dir_fd=fd)
        cleanup.callback(os.unlink, "settings", dir_fd=fd)
        age_controls()
        assert os.path.samefile(deep / "settings", held)
        check_live(deep / "settings", "expanded alias beyond PATH_MAX")
        private = deep / "private"
        os.mkdir("private", 0o700, dir_fd=fd)
        cleanup.callback(os.rmdir, "private", dir_fd=fd)
        for case in ("deep", "open"):
            try:
                check_foreign(case, private / "settings")
            finally:
                (private / "settings").unlink(missing_ok=True)
        if can_sudo:
            check_root_owned(deep / "root-private", "settings")

for case in ("direct", "readlink", "self", "thread-self", "config", "unresolved", "parent", "parent-only"):
    check_foreign(case, alias)

# A controller can name a path without opening it. Resolving a link must
# not erase the original path to the link itself.
for spelling in ("absolute", "relative", "alias", "long", "equals"):
    root = base / spelling
    root.mkdir()
    named = root / "vfy-link"
    named.mkdir()
    link = named / ("dir=" if spelling == "equals" else "entry")
    link.symlink_to(base / "outside")
    arg = str(link) if spelling == "absolute" else "vfy-link/entry"
    if spelling == "equals":
        arg = "vfy-link/dir=/data"
    if spelling == "alias":
        (root / "alias").symlink_to(named)
        arg = str(root / "alias" / "entry")
    if spelling == "long":
        arg = "./" * 530 + arg
        if sys.platform != "linux":
            continue  # The long-token filter is specific to the /proc arm.
    with subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", arg], cwd=root) as proc:
        try:
            paths = worker.shared_paths(str(root))
            assert worker.protected(str(named), paths) and str(base / "outside") in paths
        finally:
            proc.terminate()

# A regular file cannot hold this census. A pipe can.
import resource, signal
pid = os.fork()
if pid == 0:
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (1, 1))
    try:
        paths = worker.shared_paths(str(root))
        os._exit(0 if os.getcwd() in paths else 1)
    except Exception:
        os._exit(1)
assert os.waitpid(pid, 0)[1] == 0

root = base / "late-argv"
root.mkdir()
candidate = root / "uv-late.lock"
candidate.touch()
os.utime(candidate, (1, 1))
holder = []
def read_paths(parent):
    if not holder:
        first = original_paths(parent)
        holder.append(subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", str(candidate)]))
        return first
    return original_paths(parent)

original_paths = worker.shared_paths
try:
    with patch.object(worker, "shared_paths", side_effect=read_paths):
        assert worker.sweep(str(root), "apply", "86400") == 0
    assert holder and holder[0].poll() is None and candidate.is_file()
finally:
    for proc in holder:
        proc.terminate()
        proc.wait()
print("PASS mount, holder, ownership and replacement controls")
PY

echo "PASS scratch reaper"
