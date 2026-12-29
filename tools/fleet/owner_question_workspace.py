"""Local, read-only workspace discovery shared by the owner-question hooks."""

from __future__ import annotations

from itertools import islice
import os
from pathlib import Path
import stat
from typing import Optional, Tuple

PROTOCOL_WINDOW_BYTES = 16_384
_POINTER_LIMIT = 8192


def _read(path: Path, limit: int, *, metadata: bool = False) -> bytes:
    # Never wait for a FIFO writer. Git pointers must themselves be regular files.
    flags = os.O_RDONLY | os.O_NONBLOCK
    if metadata:
        flags |= os.O_NOFOLLOW
    with os.fdopen(os.open(path, flags), "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError("not a regular file")
        return stream.read(limit)


def _instructions(path: Path) -> Optional[bytes]:
    try:
        return _read(path, 200_000)
    except FileNotFoundError:
        return None
    except (OSError, ValueError):
        return b""


def _pointer(path: Path, prefix: bytes = b"") -> Path:
    raw = _read(path, _POINTER_LIMIT + 1, metadata=True)
    if len(raw) > _POINTER_LIMIT or not raw.startswith(prefix):
        raise ValueError("invalid Git pointer")
    value = raw[len(prefix):].rstrip(b"\r\n")
    if not value or b"\n" in value or b"\0" in value:
        raise ValueError("invalid Git path")
    return (path.parent / os.fsdecode(value)).resolve(strict=True)


def _synced_primary(primary: Path) -> bool:
    if not stat.S_ISREG((primary / ".agent-infra-version").lstat().st_mode):
        return False
    root = Path(os.environ.get("AGENT_INFRA_REPOS_ROOT") or Path.home() / "Documents/GitHub")
    root = root.resolve(strict=True)
    if primary.parent == root and not primary.name.startswith("."):
        return True
    # sync also accepts a primary exposed under a different name by a directory symlink.
    with os.scandir(root) as entries:
        for entry in islice(entries, 256):
            if entry.is_symlink() and not entry.name.startswith("."):
                try:
                    if primary.samefile(entry.path):
                        return True
                except OSError:
                    continue
    return False


def _managed_link(marker: Path) -> bool:
    # A checkout can point anywhere. Require the primary's own registration to point back.
    admin = _pointer(marker, b"gitdir: ")
    common = _pointer(admin / "commondir")
    if common.name != ".git" or admin.parent != common / "worktrees":
        return False
    if _pointer(admin / "gitdir") != marker:
        return False
    if not (admin / "HEAD").is_file() or not (common / "objects").is_dir():
        return False
    primary = common.parent
    return b"owner_question" in (_instructions(primary / "AGENTS.md") or b"") or _synced_primary(primary)


def agents_status(cwd: str, *, forced: bool = False) -> Tuple[bool, bool, Optional[str]]:
    """Return membership, need for a reminder and the nearest local instructions."""
    if not cwd:
        return forced, False, None
    managed = forced
    nearest = None
    head = b""
    try:
        directory = Path(cwd).resolve(strict=True)
        if not directory.is_dir():
            return forced, False, None
        for _ in range(128):
            path = directory / "AGENTS.md"
            raw = _instructions(path)
            if raw is not None:
                if nearest is None:
                    nearest = str(path)
                    head = raw[:PROTOCOL_WINDOW_BYTES]
                if managed or b"owner_question" in raw:
                    managed = True
                    break

            marker = directory / ".git"
            try:
                mode = marker.lstat().st_mode
            except FileNotFoundError:
                if directory.parent == directory:
                    break
                directory = directory.parent
                continue
            if stat.S_ISREG(mode):
                managed = managed or _managed_link(marker)
            break
    except (OSError, RuntimeError, ValueError):
        # A malformed or inaccessible Git boundary cannot authorize walking above it.
        pass
    visible = b"owner_question" in head and b"submit_brief" in head
    return managed, managed and not visible, nearest
