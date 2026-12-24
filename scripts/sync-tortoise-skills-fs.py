#!/usr/bin/env python3
"""OS-level locking, fsync, and atomic rename/exchange adapter for managed skills delivery.

Exposes JSON-emitting subcommands using Python stdlib only on macOS and Linux.
Never falls back to non-atomic replacement when atomic exchange or exclusive
creation is disabled or unsupported by the target filesystem.
"""

import argparse
import ctypes
import errno
import fcntl
import json
import os
import platform
import stat
import sys
import tempfile

# macOS <sys/stdio.h>
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004

# Linux <linux/fs.h>
AT_FDCWD = -100
RENAME_NOREPLACE = 1
RENAME_EXCHANGE = 2

_LINUX_SYS_RENAMEAT2 = {
    "x86_64": 316,
    "amd64": 316,
    "aarch64": 276,
    "arm64": 276,
}

_LIBC = None


def _get_libc():
    global _LIBC
    if _LIBC is not None:
        return _LIBC
    _LIBC = ctypes.CDLL(None, use_errno=True)
    return _LIBC


def _env_flag(name):
    return os.environ.get(name, "") == "1"


def _err_payload(code, message, err_no=None):
    data = {"ok": False, "error": code, "message": message}
    if err_no is not None:
        data["errno"] = err_no
        try:
            data["errnoName"] = errno.errorcode.get(err_no, str(err_no))
        except Exception:
            pass
    return data


def _emit(payload, exit_code=0):
    sys.stdout.write(json.dumps(payload, sort_keys=True) + "\n")
    sys.stdout.flush()
    sys.exit(exit_code)


def _file_type(st_mode):
    if stat.S_ISREG(st_mode):
        return "file"
    if stat.S_ISDIR(st_mode):
        return "dir"
    if stat.S_ISLNK(st_mode):
        return "symlink"
    if stat.S_ISFIFO(st_mode):
        return "fifo"
    if stat.S_ISSOCK(st_mode):
        return "socket"
    if stat.S_ISBLK(st_mode):
        return "block"
    if stat.S_ISCHR(st_mode):
        return "char"
    return "other"


def _stat_info(path):
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return {"exists": False}
    except NotADirectoryError:
        return {"exists": False}
    ftype = _file_type(st.st_mode)
    info = {
        "exists": True,
        "type": ftype,
        "ino": st.st_ino,
        "dev": st.st_dev,
        "nlink": st.st_nlink,
        "mode": stat.S_IMODE(st.st_mode),
        "size": st.st_size,
        "mtimeNs": st.st_mtime_ns,
    }
    if ftype == "symlink":
        info["linkTarget"] = os.readlink(path)
    return info


def _compact_stat(info):
    if not info.get("exists"):
        return info
    return {
        "ino": info["ino"],
        "dev": info["dev"],
        "nlink": info["nlink"],
        "mode": info["mode"],
        "size": info["size"],
        "type": info["type"],
    }


def _fsync_dir(path):
    flags = os.O_RDONLY
    if hasattr(os, "O_DIRECTORY"):
        flags |= os.O_DIRECTORY
    fd = os.open(path, flags)
    try:
        os.fsync(fd)
    except OSError as exc:
        if exc.errno not in (errno.EINVAL, errno.EROFS):
            raise
    finally:
        os.close(fd)


def _fsync_file(path):
    flags = os.O_RDONLY
    if hasattr(os, "O_NOFOLLOW"):
        flags |= os.O_NOFOLLOW
    fd = os.open(path, flags)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _raw_rename_flags(src_bytes, dst_bytes, mode):
    """Execute atomic rename with flags. mode is 'excl' or 'exchange'."""
    system = platform.system()
    libc = _get_libc()
    ctypes.set_errno(0)

    if system == "Darwin":
        if not hasattr(libc, "renamex_np"):
            return -1, errno.ENOTSUP
        flag = RENAME_EXCL if mode == "excl" else RENAME_SWAP
        fn = libc.renamex_np
        fn.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        fn.restype = ctypes.c_int
        rc = fn(src_bytes, dst_bytes, ctypes.c_uint(flag))
        return rc, ctypes.get_errno()

    if system == "Linux":
        flag = RENAME_NOREPLACE if mode == "excl" else RENAME_EXCHANGE
        if hasattr(libc, "renameat2"):
            fn = libc.renameat2
            fn.argtypes = [
                ctypes.c_int,
                ctypes.c_char_p,
                ctypes.c_int,
                ctypes.c_char_p,
                ctypes.c_uint,
            ]
            fn.restype = ctypes.c_int
            rc = fn(AT_FDCWD, src_bytes, AT_FDCWD, dst_bytes, ctypes.c_uint(flag))
            return rc, ctypes.get_errno()
        sys_no = _LINUX_SYS_RENAMEAT2.get(platform.machine().lower())
        if sys_no is None or not hasattr(libc, "syscall"):
            return -1, errno.ENOTSUP
        rc = libc.syscall(
            ctypes.c_long(sys_no),
            ctypes.c_int(AT_FDCWD),
            ctypes.c_char_p(src_bytes),
            ctypes.c_int(AT_FDCWD),
            ctypes.c_char_p(dst_bytes),
            ctypes.c_uint(flag),
        )
        return int(rc), ctypes.get_errno()

    return -1, errno.ENOTSUP


def _do_rename_excl(src, dst):
    if _env_flag("TORTOISE_SKILLS_DISABLE_EXCL"):
        return -1, errno.ENOTSUP
    return _raw_rename_flags(os.fsencode(src), os.fsencode(dst), "excl")


def _do_rename_exchange(a, b):
    if _env_flag("TORTOISE_SKILLS_DISABLE_EXCHANGE"):
        return -1, errno.ENOTSUP
    return _raw_rename_flags(os.fsencode(a), os.fsencode(b), "exchange")


def _avail_bytes(dir_path):
    fake = os.environ.get("TORTOISE_SKILLS_FAKE_AVAIL_BYTES")
    if fake is not None and fake != "":
        try:
            return int(fake)
        except ValueError:
            pass
    sv = os.statvfs(dir_path)
    return int(sv.f_bavail) * int(sv.f_frsize)


def cmd_probe(args):
    probe_parent = os.path.abspath(args.dir)
    if not os.path.isdir(probe_parent):
        _emit(_err_payload("missing_dir", f"Probe directory does not exist: {probe_parent}"), 1)

    result = {
        "ok": True,
        "platform": platform.system(),
        "machine": platform.machine(),
        "dir": probe_parent,
        "flock": False,
        "rename_excl": False,
        "rename_exchange": False,
        "rename_exchange_dir": False,
        "availBytes": _avail_bytes(probe_parent),
        "dev": os.lstat(probe_parent).st_dev,
        "errors": {},
    }

    td = tempfile.mkdtemp(prefix=".tortoise-fs-probe-", dir=probe_parent)
    try:
        # 1. flock
        lock_file = os.path.join(td, "lock")
        try:
            fd = os.open(lock_file, os.O_CREAT | os.O_RDWR, 0o600)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                result["flock"] = True
            finally:
                os.close(fd)
        except OSError as exc:
            result["errors"]["flock"] = f"{exc.errno}:{exc.strerror}"

        # 2. rename_excl (must succeed on absent and fail EEXIST on occupied)
        if _env_flag("TORTOISE_SKILLS_DISABLE_EXCL"):
            result["errors"]["rename_excl"] = "disabled-by-env"
        else:
            src = os.path.join(td, "excl-src")
            occ = os.path.join(td, "excl-occ")
            dst = os.path.join(td, "excl-dst")
            with open(src, "wb") as fh:
                fh.write(b"a")
            with open(occ, "wb") as fh:
                fh.write(b"b")
            rc_occ, err_occ = _do_rename_excl(src, occ)
            if rc_occ != 0 and err_occ == errno.EEXIST:
                rc_new, err_new = _do_rename_excl(src, dst)
                if rc_new == 0 and os.path.exists(dst) and not os.path.exists(src):
                    result["rename_excl"] = True
                else:
                    result["errors"]["rename_excl"] = f"absent-rc={rc_new}:errno={err_new}"
            else:
                result["errors"]["rename_excl"] = f"occupied-rc={rc_occ}:errno={err_occ}"

        # 3. rename_exchange (files and directories)
        if _env_flag("TORTOISE_SKILLS_DISABLE_EXCHANGE"):
            result["errors"]["rename_exchange"] = "disabled-by-env"
            result["errors"]["rename_exchange_dir"] = "disabled-by-env"
        else:
            fa = os.path.join(td, "swap-a")
            fb = os.path.join(td, "swap-b")
            with open(fa, "wb") as fh:
                fh.write(b"A")
            with open(fb, "wb") as fh:
                fh.write(b"B")
            rc_f, err_f = _do_rename_exchange(fa, fb)
            if rc_f == 0:
                with open(fa, "rb") as fh_a, open(fb, "rb") as fh_b:
                    if fh_a.read() == b"B" and fh_b.read() == b"A":
                        result["rename_exchange"] = True
                    else:
                        result["errors"]["rename_exchange"] = "content-mismatch-after-swap"
            else:
                result["errors"]["rename_exchange"] = f"rc={rc_f}:errno={err_f}"

            da = os.path.join(td, "swap-dir-a")
            db = os.path.join(td, "swap-dir-b")
            os.mkdir(da)
            os.mkdir(db)
            with open(os.path.join(da, "from-a"), "wb") as fh:
                fh.write(b"1")
            with open(os.path.join(db, "from-b"), "wb") as fh:
                fh.write(b"2")
            rc_d, err_d = _do_rename_exchange(da, db)
            if rc_d == 0:
                if os.path.exists(os.path.join(da, "from-b")) and os.path.exists(os.path.join(db, "from-a")):
                    result["rename_exchange_dir"] = True
                else:
                    result["errors"]["rename_exchange_dir"] = "dir-content-mismatch-after-swap"
            else:
                result["errors"]["rename_exchange_dir"] = f"rc={rc_d}:errno={err_d}"
    finally:
        # Remove only our private probe directory.
        for root, dirs, files in os.walk(td, topdown=False):
            for name in files:
                try:
                    os.unlink(os.path.join(root, name))
                except OSError:
                    pass
            for name in dirs:
                try:
                    os.rmdir(os.path.join(root, name))
                except OSError:
                    pass
        try:
            os.rmdir(td)
        except OSError:
            pass

    _emit(result, 0)


def cmd_exchange(args):
    a = os.path.abspath(args.a)
    b = os.path.abspath(args.b)
    if _env_flag("TORTOISE_SKILLS_DISABLE_EXCHANGE"):
        _emit(_err_payload("unsupported", "Atomic exchange is disabled by TORTOISE_SKILLS_DISABLE_EXCHANGE", errno.ENOTSUP), 2)
    info_a = _stat_info(a)
    info_b = _stat_info(b)
    if not info_a.get("exists") or not info_b.get("exists"):
        _emit(_err_payload("missing_path", f"Both exchange operands must exist: a={a} ({info_a.get('exists')}), b={b} ({info_b.get('exists')})"), 1)
    if info_a["dev"] != info_b["dev"]:
        _emit(_err_payload("cross_device", f"Exchange operands must reside on the same volume: {a} vs {b}", errno.EXDEV), 2)

    rc, err_no = _do_rename_exchange(a, b)
    if rc != 0:
        code = "unsupported" if err_no in (errno.ENOTSUP, errno.EINVAL, errno.ENOSYS) else "exchange_failed"
        _emit(_err_payload(code, f"Atomic exchange failed between {a} and {b}: {os.strerror(err_no)}", err_no), 2 if code == "unsupported" else 1)

    parent_a = os.path.dirname(a)
    parent_b = os.path.dirname(b)
    _fsync_dir(parent_a)
    if parent_b != parent_a:
        _fsync_dir(parent_b)

    after_a = _stat_info(a)
    after_b = _stat_info(b)
    _emit({
        "ok": True,
        "beforeA": _compact_stat(info_a),
        "beforeB": _compact_stat(info_b),
        "afterA": _compact_stat(after_a),
        "afterB": _compact_stat(after_b),
    }, 0)


def cmd_publish_excl(args):
    src = os.path.abspath(args.src)
    dst = os.path.abspath(args.dst)
    if _env_flag("TORTOISE_SKILLS_DISABLE_EXCL"):
        _emit(_err_payload("unsupported", "Exclusive rename is disabled by TORTOISE_SKILLS_DISABLE_EXCL", errno.ENOTSUP), 2)
    info_src = _stat_info(src)
    if not info_src.get("exists"):
        _emit(_err_payload("missing_path", f"Source does not exist: {src}"), 1)
    parent_dst = os.path.dirname(dst)
    info_parent = _stat_info(parent_dst)
    if not info_parent.get("exists") or info_parent.get("type") != "dir":
        _emit(_err_payload("missing_parent", f"Destination parent directory does not exist: {parent_dst}"), 1)
    if info_src["dev"] != info_parent["dev"]:
        _emit(_err_payload("cross_device", f"Source and destination must reside on the same volume: {src} vs {dst}", errno.EXDEV), 2)

    rc, err_no = _do_rename_excl(src, dst)
    if rc != 0:
        if err_no == errno.EEXIST:
            _emit(_err_payload("exists", f"Destination already exists (refused overwrite): {dst}", err_no), 3)
        code = "unsupported" if err_no in (errno.ENOTSUP, errno.EINVAL, errno.ENOSYS) else "publish_excl_failed"
        _emit(_err_payload(code, f"Exclusive publish failed {src} -> {dst}: {os.strerror(err_no)}", err_no), 2 if code == "unsupported" else 1)

    parent_src = os.path.dirname(src)
    _fsync_dir(parent_dst)
    if parent_src != parent_dst:
        _fsync_dir(parent_src)

    _emit({
        "ok": True,
        "beforeSrc": _compact_stat(info_src),
        "afterDst": _compact_stat(_stat_info(dst)),
    }, 0)


def cmd_capture_to_absent(args):
    target = os.path.abspath(args.target)
    capture = os.path.abspath(args.capture)
    if _env_flag("TORTOISE_SKILLS_DISABLE_EXCL"):
        _emit(_err_payload("unsupported", "Exclusive rename is disabled by TORTOISE_SKILLS_DISABLE_EXCL", errno.ENOTSUP), 2)
    info_target = _stat_info(target)
    if not info_target.get("exists"):
        _emit(_err_payload("missing_path", f"Target does not exist: {target}"), 1)
    parent_cap = os.path.dirname(capture)
    info_parent = _stat_info(parent_cap)
    if not info_parent.get("exists") or info_parent.get("type") != "dir":
        _emit(_err_payload("missing_parent", f"Capture parent directory does not exist: {parent_cap}"), 1)
    if info_target["dev"] != info_parent["dev"]:
        _emit(_err_payload("cross_device", f"Target and capture must reside on the same volume: {target} vs {capture}", errno.EXDEV), 2)

    rc, err_no = _do_rename_excl(target, capture)
    if rc != 0:
        if err_no == errno.EEXIST:
            _emit(_err_payload("exists", f"Capture destination already exists: {capture}", err_no), 3)
        code = "unsupported" if err_no in (errno.ENOTSUP, errno.EINVAL, errno.ENOSYS) else "capture_failed"
        _emit(_err_payload(code, f"Capture-to-absent failed {target} -> {capture}: {os.strerror(err_no)}", err_no), 2 if code == "unsupported" else 1)

    parent_target = os.path.dirname(target)
    _fsync_dir(parent_cap)
    if parent_target != parent_cap:
        _fsync_dir(parent_target)

    _emit({
        "ok": True,
        "beforeTarget": _compact_stat(info_target),
        "afterCapture": _compact_stat(_stat_info(capture)),
    }, 0)


def cmd_fsync_tree(args):
    target = os.path.abspath(args.path)
    info = _stat_info(target)
    if not info.get("exists"):
        _emit(_err_payload("missing_path", f"Path does not exist: {target}"), 1)
    count = 0
    if info["type"] == "file":
        _fsync_file(target)
        count = 1
    elif info["type"] == "dir":
        for root, dirs, files in os.walk(target, topdown=False, followlinks=False):
            for name in files:
                fp = os.path.join(root, name)
                st = os.lstat(fp)
                if stat.S_ISREG(st.st_mode):
                    _fsync_file(fp)
                    count += 1
            _fsync_dir(root)
    parent = os.path.dirname(target)
    if os.path.isdir(parent):
        _fsync_dir(parent)
    _emit({"ok": True, "path": target, "filesFsynced": count}, 0)


def cmd_stat_path(args):
    target = os.path.abspath(args.path)
    info = _stat_info(target)
    info["ok"] = True
    info["path"] = target
    _emit(info, 0)


def cmd_hold_lock(args):
    paths = [os.path.abspath(args.lock)]
    if args.lock2:
        paths.append(os.path.abspath(args.lock2))
    fds = []
    try:
        for lp in paths:
            os.makedirs(os.path.dirname(lp), exist_ok=True)
            fd = os.open(lp, os.O_CREAT | os.O_RDWR, 0o600)
            fds.append(fd)
            fcntl.flock(fd, fcntl.LOCK_EX)
        sys.stdout.write(json.dumps({"ok": True, "locked": True, "paths": paths}) + "\n")
        sys.stdout.flush()
        # Exit immediately when the parent closes stdin (including on SIGKILL), releasing kernel flocks.
        sys.stdin.read()
    except OSError as exc:
        _emit(_err_payload("lock_failed", f"Failed to acquire lock: {exc}", exc.errno), 1)
    finally:
        for fd in reversed(fds):
            try:
                os.close(fd)
            except OSError:
                pass


def main():
    parser = argparse.ArgumentParser(description="OS filesystem primitives for sync-tortoise-skills")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_probe = sub.add_parser("probe")
    p_probe.add_argument("--dir", required=True)
    p_probe.set_defaults(func=cmd_probe)

    p_ex = sub.add_parser("exchange")
    p_ex.add_argument("--a", required=True)
    p_ex.add_argument("--b", required=True)
    p_ex.set_defaults(func=cmd_exchange)

    p_pub = sub.add_parser("publish-excl")
    p_pub.add_argument("--src", required=True)
    p_pub.add_argument("--dst", required=True)
    p_pub.set_defaults(func=cmd_publish_excl)

    p_cap = sub.add_parser("capture-to-absent")
    p_cap.add_argument("--target", required=True)
    p_cap.add_argument("--capture", required=True)
    p_cap.set_defaults(func=cmd_capture_to_absent)

    p_fs = sub.add_parser("fsync-tree")
    p_fs.add_argument("--path", required=True)
    p_fs.set_defaults(func=cmd_fsync_tree)

    p_st = sub.add_parser("stat-path")
    p_st.add_argument("--path", required=True)
    p_st.set_defaults(func=cmd_stat_path)

    p_lk = sub.add_parser("hold-lock")
    p_lk.add_argument("--lock", required=True)
    p_lk.add_argument("--lock2")
    p_lk.set_defaults(func=cmd_hold_lock)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
