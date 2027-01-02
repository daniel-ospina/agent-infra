"""Bounded by reap-tmp-scratch.sh. Never follow a directory entry when removing it."""

import contextlib
import errno
import fcntl
import json
import os
import re
import signal
import stat
import subprocess
import sys
import time
from collections import deque

FILE = re.compile(r"(?:pi-bash-[\w.-]+\.log|uv-[\w.-]+\.lock|gh-rest-read\.[\w-]+"
                  r"|pi-reap-git\.[\w-]+\.ct|pi-reap-pr(?:rows|seen|calls|err|dead|h|he|une-start|une-now)?\.[\w-]+)")
TREE = re.compile(r"(?:pi-verify|pi-test|vfy)-[\w.-]+")
MARKER = ".pi-tmp-scratch"
DOTDOT_FLAGS = (getattr(os, "O_PATH", 0) or getattr(os, "O_SEARCH", 0) or os.O_RDONLY) | os.O_DIRECTORY | os.O_CLOEXEC
DIR_FLAGS = DOTDOT_FLAGS | os.O_NOFOLLOW
DIRECTORY = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY

# Cross-user probes run in an isolated system interpreter without site imports.
# PROC opens only kernel records. RESOLVE_LINKS inspects denied process-table
# paths via directory descriptors, never opening non-directory entries.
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


RESOLVE_LINKS = r"""
import errno, json, os, stat, sys
from collections import deque

DOTDOT_FLAGS = (getattr(os, "O_PATH", 0) or getattr(os, "O_SEARCH", 0) or os.O_RDONLY) | os.O_DIRECTORY | os.O_CLOEXEC
DIR_FLAGS = DOTDOT_FLAGS | os.O_NOFOLLOW

def close_fd(fd):
    if fd is not None and fd != root_fd:
        os.close(fd)

def open_dir_chain(prefix):
    dfd = root_fd
    try:
        for comp in prefix.split("/"):
            if comp:
                next_fd = os.open(comp, DIR_FLAGS, dir_fd=dfd)
                close_fd(dfd)
                dfd = next_fd
    except (FileNotFoundError, NotADirectoryError):
        close_fd(dfd)
        return None
    except BaseException:
        close_fd(dfd)
        raise
    return dfd

data = json.load(sys.stdin)
captured = data["captured"]
walks = data["walks"]
paths = set()
root_fd = os.open("/", DIR_FLAGS)
try:
    while walks:
        process, tasks, prefix, remaining, thread, links = walks.pop()
        parts = deque(remaining)
        cur_fd = open_dir_chain(prefix)
        try:
            while parts:
                part = parts.popleft()
                if part in ("", "."):
                    continue
                if part == "..":
                    prefix = os.path.dirname(prefix)
                    # A denied walk may consist solely of this parent lookup.
                    paths.add(prefix)
                    if cur_fd is not None:
                        next_fd = root_fd if prefix == "/" else os.open("..", DOTDOT_FLAGS, dir_fd=cur_fd)
                        close_fd(cur_fd)
                        cur_fd = next_fd
                    continue
                parent = prefix
                prefix = os.path.join(parent, part)
                paths.add(prefix)
                if sys.platform == "linux" and prefix == "/proc/self":
                    target = process
                elif sys.platform == "linux" and prefix == "/proc/thread-self":
                    if thread is None:
                        if links < 40:
                            for task in tasks:
                                walks.append((process, tasks, "/", [*task.split("/"), *parts], task, links + 1))
                        break
                    target = thread
                elif prefix in captured:
                    target = captured[prefix]
                    if target is None:
                        raise ValueError("missing process link")
                elif cur_fd is None:
                    continue
                else:
                    try:
                        st = os.lstat(part, dir_fd=cur_fd)
                        if stat.S_ISLNK(st.st_mode):
                            target = os.readlink(part, dir_fd=cur_fd)
                        elif stat.S_ISDIR(st.st_mode):
                            if any(p not in ("", ".") for p in parts):
                                next_fd = os.open(part, DIR_FLAGS, dir_fd=cur_fd)
                                close_fd(cur_fd)
                                cur_fd = next_fd
                            continue
                        else:
                            close_fd(cur_fd)
                            cur_fd = None
                            continue
                    except OSError as error:
                        if error.errno not in (errno.ENOENT, errno.ENOTDIR, errno.ENAMETOOLONG):
                            raise
                        close_fd(cur_fd)
                        cur_fd = None
                        continue
                links += 1
                if links > 40:
                    break
                if target.startswith("/"):
                    prefix = "/"
                    close_fd(cur_fd)
                    cur_fd = root_fd
                else:
                    prefix = parent
                parts.extendleft(reversed(target.split("/")))
        finally:
            close_fd(cur_fd)
finally:
    os.close(root_fd)
print(json.dumps(list(paths)))
"""


def privileged(argv, data=None):
    if os.geteuid():
        argv = ["/usr/bin/sudo", "-n"] + argv
    result = subprocess.run(argv, input=data, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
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


def lsof_path(name):
    # Darwin lsof safestrprt escapes NAME even with -F0. Caret notation
    # cannot distinguish a control byte from two printable characters.
    if re.search(rb"\^[@-_?]", name):
        raise ValueError("ambiguous lsof name")
    escapes = {b"\\": b"\\", b"t": b"\t", b"n": b"\n", b"r": b"\r", b"b": b"\b", b"f": b"\f"}

    def decode(match):
        code = match[1]
        if len(code) == 3:
            return bytes([int(code[1:], 16)])
        if code not in escapes:
            raise ValueError("unknown lsof escape")
        return escapes[code]

    return os.fsdecode(re.sub(rb"\\(x[0-9a-fA-F]{2}|.|$)", decode, name))


def mac_paths(output):
    paths = set()
    for field in output.split(b"\0"):
        field = field.lstrip(b"\n")
        if field.startswith((b"fNOFD", b"ferr")):
            raise ValueError("incomplete lsof")
        if field.startswith(b"n/"):
            paths.add(lsof_path(field[1:]))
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


# ps flattens arguments. Cross-check its PID list with lsof, then read
# exactly argc strings from the kernel, excluding the environment.
DARWIN_ARGV = r"""
import ctypes, json, os, sys
libc = ctypes.CDLL(None, use_errno=True)
buf = ctypes.create_string_buffer(os.sysconf("SC_ARG_MAX"))
result = {}
for pid in sys.argv[1:]:
    mib = (ctypes.c_int * 3)(1, 49, int(pid))  # CTL_KERN, KERN_PROCARGS2
    size = ctypes.c_size_t(len(buf))
    if libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0):
        try:
            os.kill(int(pid), 0)
        except ProcessLookupError:
            result[pid] = None
            continue
        raise OSError(ctypes.get_errno(), "cannot read process arguments")
    data = buf.raw[:size.value]
    count = int.from_bytes(data[:4], sys.byteorder, signed=True)
    # XNU exec_extract_strings pads the executable to an 8-byte boundary
    # on 64-bit macOS. Further NULs belong to argv, even an empty argv[0].
    strings = data[4:]
    end = strings.index(b"\0") + 1
    start = (end + 7) & ~7
    if count <= 0 or end == 1 or any(strings[end:start]) or size.value >= len(buf):
        raise ValueError("invalid kernel argv layout")
    args = strings[start:].split(b"\0", count)
    if len(args) != count + 1:
        raise ValueError("incomplete kernel argv")
    result[pid] = [os.fsdecode(a) for a in args[:count]]
print(json.dumps(result))
"""


def portable_processes(data):
    fields, separator, table = data.partition(b"\0\0")
    if not separator or not fields.endswith(b"\0\n") or not table.endswith(b"\n"):
        raise ValueError("incomplete process table")
    cwd = {}
    pid = None
    for field in fields[:-2].split(b"\0\n"):
        if field.startswith(b"p") and field[1:].isdigit() and pid is None:
            pid = field[1:].decode("ascii")
        elif field.startswith(b"n/") and pid is not None and pid not in cwd:
            cwd[pid] = lsof_path(field[1:])
            pid = None
        else:
            raise ValueError("invalid cwd record")
    if pid is not None or not cwd:
        raise ValueError("missing cwd record")
    population = set()
    for row in table[:-1].decode("ascii").split("\n"):
        pid = row.strip(" \t")
        if not pid.isdigit() or pid in population:
            raise ValueError("invalid ps record")
        population.add(pid)
    population.discard("0")  # kernel_task
    cwd.pop("0", None)
    for pid in population ^ cwd.keys():
        try:
            os.kill(int(pid), 0)
        except ProcessLookupError:
            continue
        raise ValueError("unreconciled process table")
    return {pid: (cwd[pid], None, "/", [(pid, cwd[pid], "/")]) for pid in population & cwd.keys()}


def read_cmdline(base):
    with open(base + "/cmdline", "rb") as f:
        data = f.read()
    if not data.endswith(b"\0"):
        raise ValueError("incomplete cmdline")
    return os.fsdecode(data[:-1]).split("\0")


def zombie(path):
    with open(path + "/stat", "rb") as f:
        return f.read().rpartition(b") ")[2].startswith(b"Z ")


def process_args():
    SCRIPT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    library = os.path.join(SCRIPT_DIR, "lib", "live-paths.sh")
    probe = subprocess.run(["bash", "-o", "pipefail", "-c",
                            '. "$1" && lp_census_rows --full-argv', "census", library],
                           check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if probe.stderr:
        raise ValueError("incomplete live-paths probe")
    rows = probe.stdout
    if rows.startswith(b"portable\0"):
        population = portable_processes(rows[len(b"portable\0"):])
        if sys.platform == "darwin":
            argv = json.loads(privileged(["/usr/bin/python3", "-ISB", "-c", DARWIN_ARGV, *population]))
            if argv.keys() != population.keys():
                raise ValueError("incomplete kernel argv census")
            for pid, args in argv.items():
                if args is not None:
                    yield pid, *population[pid], args
            return
        proc = "/proc"
    else:
        population = json.loads(rows)
        proc = os.environ.get("LP_PROC_ROOT") or "/proc"
    for pid, record in population.items():
        base = os.path.join(proc, pid)
        for delay in (0, 0.02, 0.1, 0.25):
            if delay:
                time.sleep(delay)
            try:
                try:
                    args = read_cmdline(base)
                except (FileNotFoundError, ProcessLookupError, ValueError):
                    # A zombie leader loses its cmdline before its siblings.
                    if not zombie(base):
                        raise
                    tasks = base + "/task/"
                    tids = os.listdir(tasks)
                    if pid not in tids:
                        raise ProcessLookupError("missing leader")
                    live = [tid for tid in tids if not zombie(tasks + tid)]
                    if not live:
                        break
                    args = read_cmdline(tasks + live[0])
            except (FileNotFoundError, ProcessLookupError, ValueError):
                if pid not in os.listdir(proc):
                    break
                continue
            yield pid, *record, args
            break
        else:
            raise ValueError("unresolved process arguments")


def shared_paths(root):
    paths = set()
    blocked = set()

    captured = {}
    processes = []

    def capture(directory, cwd, exe, fs_root):
        if not cwd.startswith("/") or not fs_root.startswith("/") or (exe is not None and not exe.startswith("/")):
            raise ValueError("invalid process link")
        if sys.platform == "linux":
            captured[directory + "/cwd"] = cwd
            captured[directory + "/root"] = fs_root
            captured[directory + "/exe"] = exe

    # An argument can name another PID explicitly. Collect its privileged
    # links before walking any argument, regardless of enumeration order.
    for pid, cwd, exe, fs_root, threads, argv in process_args():
        if not threads or not argv:
            raise ValueError("incomplete process record")
        process = f"/proc/{pid}"
        capture(process, cwd, exe, fs_root)
        directories = {cwd}
        tasks = []
        for tid, directory, task_root in threads:
            task = f"{process}/task/{tid}"
            capture(task, directory, exe, task_root)
            directories.add(directory)
            tasks.append(task)
        processes.append((process, tuple(tasks), directories, exe, argv))

    def close_fd(fd):
        if fd is not None and fd != root_fd:
            os.close(fd)

    def local_only(error, dir_path):
        return (error.errno != errno.EACCES or os.environ.get("LP_PROC_ROOT") or os.geteuid() == 0
                or dir_path == root or dir_path.startswith(root + "/"))

    def remember(value, thread=None, links=0):
        # Preserve every component, including an alias followed by another
        # symlink that would resolve outside a disposable tree.
        prefix = "/"
        parts = deque(value.split("/"))
        # The expanded spelling can exceed PATH_MAX. Only pass one name
        # to the kernel, keeping the spelling for matches and proc links.
        cur_fd = root_fd
        try:
            while parts:
                part = parts.popleft()
                if part in ("", "."):
                    continue
                if part == "..":
                    child = prefix
                    prefix = os.path.dirname(prefix)
                    if cur_fd is not None:
                        try:
                            next_fd = root_fd if prefix == "/" else os.open("..", DOTDOT_FLAGS, dir_fd=cur_fd)
                        except PermissionError as error:
                            if local_only(error, child):
                                raise
                            blocked.add((process, tasks, child, (part, *parts), thread, links))
                            return
                        close_fd(cur_fd)
                        cur_fd = next_fd
                    continue
                parent = prefix
                prefix = os.path.join(parent, part)
                paths.add(prefix)
                if sys.platform == "linux" and prefix == "/proc/self":
                    target = process
                elif sys.platform == "linux" and prefix == "/proc/thread-self":
                    if thread is None:
                        close_fd(cur_fd)
                        cur_fd = None
                        if links < 40:
                            suffix = "/".join(parts)
                            for task in tasks:
                                remember(task + "/" + suffix, task, links + 1)
                        return
                    target = thread
                elif prefix in captured:
                    target = captured[prefix]
                    if target is None:
                        raise ValueError("missing process link")
                elif cur_fd is None:
                    continue
                else:
                    dir_path = parent
                    try:
                        st = os.lstat(part, dir_fd=cur_fd)
                        if stat.S_ISLNK(st.st_mode):
                            target = os.readlink(part, dir_fd=cur_fd)
                        elif stat.S_ISDIR(st.st_mode):
                            if any(p not in ("", ".") for p in parts):
                                dir_path = prefix
                                next_fd = os.open(part, DIR_FLAGS, dir_fd=cur_fd)
                                close_fd(cur_fd)
                                cur_fd = next_fd
                            continue
                        else:
                            close_fd(cur_fd)
                            cur_fd = None
                            continue
                    except PermissionError as error:
                        if local_only(error, dir_path):
                            raise
                        # O_SEARCH may deny the directory before the first lookup inside it.
                        remaining = tuple(parts) if dir_path == prefix else (part, *parts)
                        blocked.add((process, tasks, dir_path, remaining, thread, links))
                        return
                    except OSError as error:
                        if error.errno not in (errno.ENOENT, errno.ENOTDIR, errno.ENAMETOOLONG):
                            raise
                        close_fd(cur_fd)
                        cur_fd = None
                        continue
                links += 1
                if links > 40:
                    break
                if target.startswith("/"):
                    prefix = "/"
                    close_fd(cur_fd)
                    cur_fd = root_fd
                else:
                    prefix = parent
                parts.extendleft(reversed(target.split("/")))
        finally:
            close_fd(cur_fd)

    root_fd = os.open("/", DIR_FLAGS)
    try:
        for process, tasks, directories, exe, argv in processes:
            for directory in directories:
                remember(directory)
            if exe:
                remember(exe)
            for token in argv:
                # The first "=" can introduce a value or be part of a path.
                _, separator, value = token.partition("=")
                for spelling in (token, value) if separator else (token,):
                    if spelling.startswith("/"):
                        remember(spelling)
                    else:
                        for directory in directories:
                            remember(os.path.join(directory, spelling))
    finally:
        os.close(root_fd)
    if blocked:
        data = json.dumps({"captured": captured, "walks": list(blocked)}).encode()
        resolved = json.loads(privileged(["/usr/bin/python3", "-ISB", "-c", RESOLVE_LINKS], data=data))
        if not isinstance(resolved, list) or not resolved or not all(
                isinstance(path, str) and path.startswith("/") for path in resolved):
            raise ValueError("invalid resolved paths")
        paths.update(resolved)
    if not paths:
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


@contextlib.contextmanager
def open_root(root):
    if not root or ".." in root.split("/"):
        raise ValueError("unsafe root")
    absolute = os.path.isabs(root)
    fd = os.open("/" if absolute else ".", DIRECTORY)
    try:
        path = "/" if absolute else os.getcwd()
        if sys.platform == "darwin" and root == "/tmp":
            if os.readlink("tmp", dir_fd=fd) != "private/tmp":
                raise ValueError("unexpected tmp alias")
            root = "/private/tmp"
        # O_NOFOLLOW protects only the last component of each open.
        for part in root.split("/"):
            if part in ("", "."):
                continue
            child = os.open(part, DIRECTORY, dir_fd=fd)
            os.close(fd)
            fd = child
            path = os.path.join(path, part)
        if path == "/":
            raise ValueError("unsafe root")
        yield path, fd
    finally:
        os.close(fd)


def sweep(root, mode, seconds):
    if mode not in ("dry-run", "apply") or int(seconds) <= 0:
        raise ValueError("invalid mode or age")
    with open_root(root) as (path, fd):
        return sweep_directory(path, fd, mode, seconds)


def sweep_directory(root, fd, mode, seconds):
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
            with open_root(root) as (_, current):
                if not os.path.samestat(os.fstat(current), os.fstat(fd)):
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


def main():
    try:
        limit = int(sys.argv[4])
        if limit <= 0:
            raise ValueError("invalid watchdog")
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.alarm(limit)
        return sweep(*sys.argv[1:4])
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print("reap-tmp-scratch: refusing:", type(error).__name__, str(error)[:140], file=sys.stderr)
        return 3


if __name__ == "__main__":
    sys.exit(main())
