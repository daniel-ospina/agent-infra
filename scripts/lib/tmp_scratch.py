"""Bounded by reap-tmp-scratch.sh. Never follow a directory entry when removing it."""

import contextlib
import fcntl
import json
import os
import re
import signal
import stat
import subprocess
import sys
import time

FILE = re.compile(r"(?:pi-bash-[\w.-]+\.log|uv-[\w.-]+\.lock|gh-rest-read\.[\w-]+"
                  r"|pi-reap-git\.[\w-]+\.ct|pi-reap-pr(?:rows|seen|calls|err|dead|h|he|une-start|une-now)?\.[\w-]+)")
TREE = re.compile(r"(?:pi-verify|pi-test|vfy)-[\w.-]+")
MARKER = ".pi-tmp-scratch"
DIRECTORY = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY

# Only this read-only probe needs cross-uid visibility. Run an isolated system
# interpreter without site imports. No paths from the caller are opened as root.
PROC = r"""
import ctypes, json, os, time

# Linux x86-64 syscall table, kcmp(2), KCMP_FILES. Other platforms and
# denied comparisons always scan every descriptor of every thread.
kcmp = None
if os.uname().machine == "x86_64" and ctypes.sizeof(ctypes.c_void_p) == 8:
    kcmp = ctypes.CDLL(None).syscall
    SYS_KCMP, KCMP_FILES = 312, 2

seen = set()
views = set()
mounts = set()

def record_mounts(task):
    # A lane can bind scratch in its own mount namespace. A chroot can
    # further restrict the mount table visible in that same namespace.
    ns = os.stat(task + "/ns/mnt")
    root = os.stat(task + "/root")
    key = (ns.st_dev, ns.st_ino, root.st_dev, root.st_ino)
    if key in views:
        return
    visible = False
    with open(task + "/mountinfo", "rb") as f:
        for row in f:
            parts = row.rstrip(b"\n").split(b" ")
            if (len(parts) < 10 or not row.endswith(b"\n") or parts[-4] != b"-"
                    or not parts[0].isdigit() or not parts[1].isdigit()):
                raise ValueError("invalid task mountinfo")
            # No filesystem options or credentials cross the probe boundary.
            mounts.add(tuple(os.fsdecode(parts[i]) for i in (2, 3, 4, -3)))
            visible = True
    if not visible:
        raise ProcessLookupError("missing task mounts")
    views.add(key)

def record(path):
    info = os.stat(path)
    seen.add((info.st_dev, info.st_ino))

def inspect(base):
    with open(base + "/stat", "rb") as f:
        fields = f.read().rpartition(b") ")[2].split()
    if int(fields[6]) & 0x200000:  # PF_KTHREAD
        return
    tasks = os.listdir(base + "/task")
    if not tasks:
        raise ValueError("missing tasks")
    maps = None
    leader = os.path.basename(base)
    scanned_leader = False
    for tid in sorted(tasks, key=lambda t: t != leader):
        task = base + "/task/" + tid
        try:
            with open(task + "/stat", "rb") as f:
                if f.read().rpartition(b") ")[2].startswith(b"Z "):
                    continue
            # A zombie leader exposes an empty /proc/PID/maps even when
            # other threads still use the shared address space.
            if maps is None:
                maps = task + "/maps"
            for name in ("cwd", "root", "exe"):
                record(task + "/" + name)
            record_mounts(task)
            if scanned_leader and kcmp and kcmp(SYS_KCMP, int(leader), int(tid), KCMP_FILES, 0, 0) == 0:
                continue
            for fd in os.listdir(task + "/fd"):
                path = task + "/fd/" + fd
                try:
                    record(path)
                except FileNotFoundError:
                    # A descriptor may close during enumeration (including listdir's own).
                    # Re-sample a reused number locally. Restarting the entire
                    # process scan can starve forever under descriptor churn.
                    try:
                        record(path)
                    except FileNotFoundError:
                        pass
            if tid == leader:
                scanned_leader = True
        except (FileNotFoundError, ProcessLookupError):
            if tid in os.listdir(base + "/task"):
                raise
    if maps is not None:
        observed = False
        with open(maps, "rb") as f:
            for row in f:
                fields = row.split(None, 5)
                if len(fields) < 5 or not row.endswith(b"\n"):
                    raise ValueError("incomplete maps")
                inode = int(fields[4])
                observed = True
                if inode:
                    major, minor = fields[3].split(b":")
                    seen.add((os.makedev(int(major, 16), int(minor, 16)), inode))
        if not observed:
            raise ProcessLookupError("empty maps for active task")

pids = {p for p in os.listdir("/proc") if p.isdigit()}
if str(os.getpid()) not in pids:
    raise ValueError("missing self")
for pid in pids:
    base = "/proc/" + pid
    for attempt in range(3):
        try:
            inspect(base)
            break
        except (FileNotFoundError, ProcessLookupError):
            if pid not in os.listdir("/proc"):
                break
            if attempt == 2:
                raise
            # An exiting thread can lose its executable before its task
            # disappears. Give the kernel time to finish, then recheck.
            time.sleep((0.02, 0.1)[attempt])
if not seen or not mounts:
    raise ValueError("empty process census")
print(json.dumps([list(seen), list(mounts)]))
"""


def privileged(argv):
    if os.geteuid():
        argv = ["/usr/bin/sudo", "-n"] + argv
    result = subprocess.run(argv, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.stderr:
        raise ValueError("process inspection reported a warning")
    return result.stdout


def linux_mounts(rows, peer_views=()):
    mounts = set()
    by_device = {}

    def decode(field):
        path = re.sub(rb"\\([0-7]{3})", lambda m: bytes([int(m[1], 8)]), field)
        return os.fsdecode(path)

    def include(device, source, target, kind):
        if not re.fullmatch(rb"[0-9]+:[0-9]+", device) or not target.startswith(b"/"):
            raise ValueError("invalid mount device or target")
        path = decode(target)
        mounts.add(path)
        # Namespace handles such as net:[123] have no filesystem source path.
        if kind == b"nsfs":
            return
        if not source.startswith(b"/"):
            raise ValueError("malformed mount root")
        by_device.setdefault(device, set()).add((decode(source), path))

    for row in rows:
        parts = row.rstrip(b"\n").split(b" ")
        if (not row.endswith(b"\n") or len(parts) < 10 or parts[-4] != b"-"
                or not parts[0].isdigit() or not parts[1].isdigit()):
            raise ValueError("malformed mountinfo")
        path = decode(parts[4])
        if path == "/proc" and any(opt.startswith(b"hidepid=") and opt != b"hidepid=0"
                                   for opt in parts[5].split(b",") + parts[-1].split(b",")):
            raise ValueError("restricted proc")
        include(parts[2], parts[3], parts[4], parts[-3])
    if not {"/", "/proc"} <= mounts:
        raise ValueError("incomplete mountinfo")
    for view in peer_views:
        include(*map(os.fsencode, view))
    # A bind mount can expose a subdirectory through a different parent.
    # Translate filesystem roots into every enclosing view of the device.
    for views in by_device.values():
        for parent, point in views:
            prefix = parent.rstrip("/") + "/"
            for source, _ in views:
                if source.startswith(prefix):
                    mounts.add(os.path.join(point, source[len(prefix):]).rstrip("/") or "/")
    return mounts


def mac_paths(output):
    paths = set()
    for field in output.split(b"\0"):
        field = field.lstrip(b"\n")
        if field.startswith((b"fNOFD", b"ferr")):
            raise ValueError("incomplete lsof")
        if field.startswith(b"n/"):
            paths.add(os.fsdecode(field[1:]))
        elif field.startswith(b"n"):
            # Darwin lsof also puts inspection failures in NAME on an
            # otherwise ordinary txt, cwd or numbered fd record.
            name = field[1:].lower()
            if name in (b"vnode: fd unavailable", b"vnode: process unavailable"):
                continue
            if (b"info error:" in name or name.startswith(
                    (b"no more information", b"vnode:", b"unknown file type:"))):
                raise ValueError("incomplete lsof name")
        elif field.startswith(b"f") and b"unkn" in field.lower():
            raise ValueError("incomplete lsof")
    if not output.endswith(b"\0\n") or os.getcwd() not in paths:
        raise ValueError("lsof missing own cwd")
    return paths


def census():
    if sys.platform == "linux":
        data = privileged(["/usr/bin/python3", "-ISB", "-c", PROC])
        holders, views = json.loads(data)
        if not views:
            raise ValueError("missing live mount views")
        with open("/proc/self/mountinfo", "rb") as f:
            paths = linux_mounts(f, views)
        ids = {tuple(pair) for pair in holders}
        if identity(os.stat(".")) not in ids:
            raise ValueError("missing own cwd")
        return paths, ids
    if sys.platform != "darwin":
        raise ValueError("unsupported platform")
    paths = mac_paths(privileged(["/usr/sbin/lsof", "-nP", "-F0pfn"]))
    mounts = subprocess.check_output(["/sbin/mount"]).splitlines()
    if not any(b" on / (" in m for m in mounts):
        raise ValueError("incomplete mount list")
    for row in mounts:
        match = re.fullmatch(rb".+? on (/.*?) \(.+\)", row)
        if not match:
            raise ValueError("unreadable mount")
        paths.add(os.fsdecode(match[1]))
    return paths, set()


def shared_paths(root):
    SCRIPT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    library = os.path.join(SCRIPT_DIR, "lib", "live-paths.sh")
    rows = subprocess.check_output(["bash", "-o", "pipefail", "-c",
                                    '. "$1" && lp_census_rows --full-argv', "census", library])
    paths, cwd, relative = set(), {}, []

    def remember(value):
        # Naming a link uses both the link itself and the target. On macOS
        # keep the spelling inside the physical /private/tmp tree as well.
        if not value.startswith("/"):
            return
        # Preserve each named component, including an alias followed by
        # another symlink that would resolve outside a disposable tree.
        prefix = "/"
        parts = value.split("/")[::-1]
        links = 0
        while parts:
            part = parts.pop()
            if part in ("", "."):
                continue
            if part == "..":
                prefix = os.path.dirname(prefix)
                continue
            prefix = os.path.join(prefix, part)
            paths.add(prefix)
            if os.path.islink(prefix):
                links += 1
                if links > 40:
                    break
                target = os.readlink(prefix)
                prefix = "/" if target.startswith("/") else os.path.dirname(prefix)
                parts.extend(target.split("/")[::-1])

    for row in os.fsdecode(rows).split("\n"):
        fields = row.rstrip("\n").split("\t", 2)
        if len(fields) != 3:
            continue
        kind, pid, value = fields
        if kind == "cwd":
            cwd[pid] = value
        if kind in ("arg", "cwd", "exe"):
            remember(value)
        elif kind in ("relarg", "relbare"):
            relative.append((pid, value))
    for pid, value in relative:
        if pid in cwd:
            remember(os.path.join(cwd[pid], value))
        else:
            # An inaccessible cwd cannot disprove a relative argv reference.
            for component in value.split("/"):
                if TREE.fullmatch(component) or FILE.fullmatch(component):
                    paths.add(os.path.join(root, component))
    if not cwd or not paths:
        raise ValueError("empty shared census")
    return paths


def identity(info):
    return info.st_dev, info.st_ino


def protected(path, paths):
    return any(p == path or p.startswith(path + "/") for p in paths)


class Keep(Exception):
    pass


@contextlib.contextmanager
def directory(parent, name, info):
    fd = os.open(name, DIRECTORY, dir_fd=parent)
    try:
        if not os.path.samestat(info, os.fstat(fd)):
            raise Keep("changed")
        yield fd
    finally:
        os.close(fd)


def snapshot(parent, name, cutoff, dev, tree, top=True):
    info = os.stat(name, dir_fd=parent, follow_symlinks=False)
    if info.st_uid != os.geteuid() or info.st_dev != dev or info.st_mtime_ns > cutoff:
        raise Keep("ownership-device-or-age")
    children = {}
    if stat.S_ISDIR(info.st_mode):
        if name in (".X11-unix", ".ICE-unix", ".XIM-unix", ".font-unix") or name.startswith(
                ("systemd-private-", "ssh-", "tmux-", "cmux", "gpg-agent-", "dbus-")):
            raise Keep("runtime")
        if not tree or info.st_mode & 0o022:
            raise Keep("not-private")
        with directory(parent, name, info) as fd:
            names = set(os.listdir(fd))
            if names & {".git", ".runner", "_work", "Runner.Listener", ".worktrees"} or {"HEAD", "objects", "refs"} <= names:
                raise Keep("repository-or-runner")
            if top and (MARKER not in names or
                        not stat.S_ISREG(os.stat(MARKER, dir_fd=fd, follow_symlinks=False).st_mode)):
                raise Keep("unmarked")
            for child in names:
                children[child] = snapshot(fd, child, cutoff, dev, tree, False)
    elif stat.S_ISREG(info.st_mode):
        if (top and tree) or info.st_nlink != 1:
            raise Keep("wrong-type-or-hardlink")
    elif top or not stat.S_ISLNK(info.st_mode):
        raise Keep("special-or-link")
    return info, children


def allocated(node):
    info, children = node
    return info.st_blocks + sum(allocated(child) for child in children.values())


def live(node, ids):
    info, children = node
    return identity(info) in ids or any(live(child, ids) for child in children.values())


def same(parent, name, info):
    current = os.stat(name, dir_fd=parent, follow_symlinks=False)
    if (not os.path.samestat(current, info) or current.st_ctime_ns != info.st_ctime_ns
            or current.st_mtime_ns != info.st_mtime_ns or current.st_size != info.st_size
            or current.st_mode != info.st_mode or current.st_uid != info.st_uid
            or current.st_nlink != info.st_nlink):
        raise Keep("changed")


def walk_checked(parent, name, node, delete):
    info, children = node
    same(parent, name, info)
    if stat.S_ISDIR(info.st_mode):
        with directory(parent, name, info) as fd:
            if set(os.listdir(fd)) != set(children):
                raise Keep("changed")
            for child, child_node in children.items():
                walk_checked(fd, child, child_node, delete)
            if not os.path.samestat(os.stat(name, dir_fd=parent, follow_symlinks=False), info):
                raise Keep("changed")
            if delete:
                os.rmdir(name, dir_fd=parent)
    elif delete:
        os.unlink(name, dir_fd=parent)


def sweep(root, mode, seconds):
    if mode not in ("dry-run", "apply") or int(seconds) <= 0:
        raise ValueError("invalid mode or age")
    if not os.path.isabs(root) or (os.path.islink(root.rstrip("/")) and
                                   not (sys.platform == "darwin" and root == "/tmp")):
        raise ValueError("unsafe root")
    if root == "/tmp" and sys.platform == "darwin" and os.path.realpath(root) != "/private/tmp":
        raise ValueError("unexpected tmp alias")
    root = os.path.realpath(root)
    if root == "/":
        raise ValueError("unsafe root")
    fd = os.open(root, DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError as e:
        raise ValueError("lock-unavailable") from e
    dev = os.fstat(fd).st_dev
    cutoff = time.time_ns() - int(seconds) * 10**9
    paths, ids = census()
    paths.update(shared_paths(root))
    for key in ("HOME", "CELL_HOME", "XDG_RUNTIME_DIR", "RUNNER_ROOT", "RUNNER_TEMP",
                "RUNNER_WORKSPACE", "GITHUB_WORKSPACE", "DISK_REAPER_STATE_DIR"):
        if os.environ.get(key):
            paths.add(os.path.realpath(os.environ[key]))
    kept = reaped = candidates = failed = blocks = 0
    # Reclaim potentially large closed logs before spending the budget on small lock files.
    for name in sorted(os.listdir(fd), key=lambda n: (not n.startswith("pi-bash-"), n)):
        tree = bool(TREE.fullmatch(name))
        if not tree and not FILE.fullmatch(name):
            continue
        path = os.path.join(root, name)
        try:
            if protected(path, paths):
                raise Keep("live-or-mounted")
            node = snapshot(fd, name, cutoff, dev, tree)
            if live(node, ids):
                raise Keep("live")
            if protected(path, shared_paths(root)):
                raise Keep("named")
            final_paths, final_ids = census()
            if protected(path, final_paths) or live(node, final_ids):
                raise Keep("late-holder")
            if not os.path.samestat(os.stat(root), os.fstat(fd)):
                raise ValueError("root changed")
            walk_checked(fd, name, node, False)
        except Keep as e:
            kept += 1
            print(f"KEPT {path} reason={e}")
            continue
        candidates += 1
        if mode == "dry-run":
            blocks += allocated(node)
            print("WOULD-REMOVE", path)
            continue
        try:
            walk_checked(fd, name, node, True)
            reaped += 1
            print("REMOVED", path, flush=True)
        except (OSError, Keep) as e:
            failed += 1
            print(f"FAILED {path} reason={e}", flush=True)
    print(f"reap-tmp-scratch: SUMMARY class=tmp-scratch mode={mode} census=ok candidates={candidates}"
          f" reaped={reaped} kept={kept} unmeasurable=0 failed={failed} would_free_mb={(blocks + 2047) // 2048}")
    return 4 if failed else 5 if mode == "dry-run" and candidates else 0


if __name__ == "__main__":
    try:
        limit = int(sys.argv[4])
        if limit <= 0:
            raise ValueError("invalid watchdog")
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.alarm(limit)
        sys.exit(sweep(*sys.argv[1:4]))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print("reap-tmp-scratch: refusing:", type(error).__name__, str(error)[:140], file=sys.stderr)
        sys.exit(3)
