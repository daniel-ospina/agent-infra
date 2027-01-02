#!/usr/bin/env python3
"""Canonical Option A+ surface-policy evaluator, fetchers, cache, and atomic park writer.

Pure stdlib module shared across orchestrator-harness, landing, objective.py, pr-doctor.py,
and scripts/admin-merge.sh (agent-infra#4747).

Contract highlights:
- Never reads os.environ["OBJECTIVE_SURFACE"]; callers may pass legacy_surface_raw explicitly.
- No OBJECTIVE_SURFACE_CODE env knob and no surface_guard_state cache.
- Inactive repos (not in SURFACE_POLICY_REPOS) return ("PASS", "INACTIVE", "INACTIVE") with 0 API calls.
- Malformed env config or empty/malformed caller repo (when active set is non-empty) raises ConfigError.
- OBJECTIVE_SURFACE_BASELINE is strictly additive over SURFACE_BASELINE_ALL_DEFAULT.
- Canonical verdicts (7):
  PASS, HOLD_INFLIGHT, HOLD_MISSING_CHECK, HOLD_UNREADABLE_FILES, HOLD_DEPLOY_SKEW,
  PARK_HUMAN_BASELINE, PARK_HUMAN_SURFACE_GUARD.
"""
from __future__ import annotations

import argparse
import errno
import fcntl
import hashlib
import json
import os
import posixpath
import re
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Callable, Iterable, Optional, Sequence

# ── Canonical Constants ───────────────────────────────────────────────────────────────────────────

SURFACE_POLICY_REPOS_DEFAULT: tuple[str, ...] = ("daniel-ospina/tortoise",)
SURFACE_CODE_PATHS_DEFAULT: tuple[str, ...] = (
    "tortoise/sdk.py",
    "tortoise/tool_registry.py",
)
SURFACE_BASELINE_PATHS_DEFAULT: tuple[str, ...] = (
    "config/surface-manifest.yml",
    "docs/product/canonical-mcp-tools.md",
    "docs/product/mcp-sdk-surface.md",
)
SURFACE_GUARD_INTEGRITY_PATHS_DEFAULT: tuple[str, ...] = (
    ".github/workflows/",
    "tools/surface-guard.py",
    "tools/surface_manifest.py",
    "tools/archive_surface.py",
    "tools/sdk_privatise.py",
    ".github/scripts/pip-wedge.sh",
    ".github/scripts/fix-python-runpath.py",
    ".github/ci-constraints.txt",
)
SURFACE_BASELINE_ALL_DEFAULT: tuple[str, ...] = (
    SURFACE_BASELINE_PATHS_DEFAULT + SURFACE_GUARD_INTEGRITY_PATHS_DEFAULT
)
SURFACE_PATHS_DEFAULT: tuple[str, ...] = (
    SURFACE_CODE_PATHS_DEFAULT + SURFACE_BASELINE_ALL_DEFAULT
)
SURFACE_GUARD_NAME_DEFAULT = "surface-guard"
ORCH_PARITY_FILES: tuple[str, ...] = (
    "surface_policy.py",
    "park-human.sh",
    "orch-loop.sh",
    "auto-rail.sh",
    "merge-one.sh",
    "pr-sickness.sh",
)
CANONICAL_VERDICTS: tuple[str, ...] = (
    "PASS",
    "HOLD_INFLIGHT",
    "HOLD_MISSING_CHECK",
    "HOLD_UNREADABLE_FILES",
    "HOLD_DEPLOY_SKEW",
    "PARK_HUMAN_BASELINE",
    "PARK_HUMAN_SURFACE_GUARD",
)
CACHE_TTL_SECONDS = 120
MAX_DIFF_BYTES = 950_000
MAX_DIFF_LINES = 20_000
MAX_DIFF_FILES = 300
MAX_REST_FILES = 3_000
GRAPHQL_LIST_CAP = 100
CLI_EXIT_NO = 10  # Explicit negative predicate exit code (disjoint from Python rc=1 crash / rc=2 ConfigError)

_REPO_RE = re.compile(r"^[a-z0-9._-]+/[a-z0-9._-]+$")
_HEX40_RE = re.compile(r"^[0-9a-f]{40}$")
_HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@(?: |$)")
_SHARED_TMP_ROOTS = frozenset({"/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp"})

GhTextFn = Callable[[Sequence[str]], str]


class ConfigError(ValueError):
    """Raised on malformed environment config or invalid caller arguments."""


# ── Primitive Validators & Normalizers ────────────────────────────────────────────────────────────


def _valid_pos_int(val: object) -> Optional[int]:
    if isinstance(val, int) and not isinstance(val, bool) and val > 0:
        return val
    return None


def _valid_nonneg_int(val: object) -> Optional[int]:
    if isinstance(val, int) and not isinstance(val, bool) and val >= 0:
        return val
    return None


def _require_non_empty_str(val: object, name: str) -> str:
    if not isinstance(val, str) or not val.strip():
        raise ConfigError(f"{name} must be a non-empty, non-whitespace string")
    return val.strip()


def normalize_repo(raw: str) -> str:
    if not isinstance(raw, str):
        raise ConfigError(f"repo must be a string, got {type(raw).__name__}")
    s = raw.strip().lower()
    if s.endswith(".git"):
        s = s[:-4]
    if not _REPO_RE.fullmatch(s):
        raise ConfigError(f"malformed repo slug: {raw!r}")
    owner, name = s.split("/", 1)
    if owner in (".", "..") or name in (".", ".."):
        raise ConfigError(f"malformed repo slug: {raw!r}")
    return s


def parse_active_repos(raw: Optional[str] = None) -> tuple[str, ...]:
    if raw is None:
        raw = os.environ.get("SURFACE_POLICY_REPOS")
    if raw is None or not str(raw).strip():
        return SURFACE_POLICY_REPOS_DEFAULT
    if not isinstance(raw, str):
        raise ConfigError("SURFACE_POLICY_REPOS must be a string")
    tokens = [t for t in re.split(r"[,\s]+", raw.strip()) if t]
    if not tokens:
        return SURFACE_POLICY_REPOS_DEFAULT
    lower_tokens = [t.lower() for t in tokens]
    if "none" in lower_tokens or "-" in lower_tokens:
        if len(tokens) == 1:
            return ()
        raise ConfigError(
            f"SURFACE_POLICY_REPOS cannot mix 'none'/'-' with repo entries: {raw!r}"
        )
    out: list[str] = []
    seen: set[str] = set()
    for tok in tokens:
        norm = normalize_repo(tok)
        if norm not in seen:
            seen.add(norm)
            out.append(norm)
    return tuple(out)


def is_active_repo(repo: str, *, active_repos: Optional[Sequence[str]] = None) -> bool:
    if active_repos is None:
        active = parse_active_repos()
    else:
        active = tuple(normalize_repo(r) for r in active_repos)
    if not active:
        return False
    norm = normalize_repo(repo)
    return norm in active


def normalize_config_pattern(raw: str) -> str:
    if not isinstance(raw, str):
        raise ConfigError(f"config pattern must be a string, got {type(raw).__name__}")
    if "\x00" in raw or "\n" in raw or "\r" in raw:
        raise ConfigError(f"config pattern contains control character: {raw!r}")
    s = raw.strip().replace("\\", "/")
    if not s:
        raise ConfigError("config pattern must not be empty")
    if s.startswith("/"):
        raise ConfigError(f"config pattern must be repo-relative (no leading '/'): {raw!r}")
    is_dir = s.endswith("/")
    while s.startswith("./"):
        s = s[2:]
    if not s or s.startswith("/"):
        raise ConfigError(f"config pattern must not be empty or absolute: {raw!r}")
    norm = posixpath.normpath(s)
    if norm in ("", ".", "..") or norm.startswith("../") or norm.startswith("/"):
        raise ConfigError(f"config pattern escapes repo root: {raw!r}")
    if is_dir and not norm.endswith("/"):
        norm += "/"
    return norm


def normalize_pr_path(raw: object) -> Optional[str]:
    if not isinstance(raw, str):
        return None
    if "\x00" in raw or "\n" in raw or "\r" in raw:
        return None
    if not raw.strip():
        return None
    s = raw.replace("\\", "/")
    if s.startswith("/") or s.endswith("/"):
        return None
    while s.startswith("./"):
        s = s[2:]
    if not s or s.startswith("/") or s.endswith("/"):
        return None
    norm = posixpath.normpath(s)
    if norm in ("", ".", "..") or norm.startswith("../") or norm.startswith("/"):
        return None
    return norm


def parse_guard_name(raw: Optional[str] = None) -> str:
    if raw is None:
        raw = os.environ.get("SURFACE_GUARD_NAME")
    if raw is None or not str(raw).strip():
        return SURFACE_GUARD_NAME_DEFAULT
    if not isinstance(raw, str):
        raise ConfigError("SURFACE_GUARD_NAME must be a string")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in raw):
        raise ConfigError(f"SURFACE_GUARD_NAME contains control char: {raw!r}")
    s = raw.strip()
    if not s.rsplit("/", 1)[-1].strip():
        raise ConfigError(f"SURFACE_GUARD_NAME has empty final segment: {raw!r}")
    return s


def matches_guard_name(name: object, guard_name: Optional[str] = None) -> bool:
    want = parse_guard_name(guard_name).rsplit("/", 1)[-1].strip().lower()
    if not isinstance(name, str):
        return False
    return name.rsplit("/", 1)[-1].strip().lower() == want


def _dedup_casefold(items: Iterable[str]) -> tuple[str, ...]:
    out: list[str] = []
    seen: set[str] = set()
    for item in items:
        key = item.casefold()
        if key not in seen:
            seen.add(key)
            out.append(item)
    return tuple(out)


def translate_legacy_surface_paths(
    raw_legacy: str,
) -> tuple[tuple[str, ...], tuple[str, ...]]:
    if not isinstance(raw_legacy, str):
        raise ConfigError("legacy_surface_raw must be a string")
    if not raw_legacy.strip():
        return ((), SURFACE_BASELINE_ALL_DEFAULT)
    code_cf = {p.casefold() for p in SURFACE_CODE_PATHS_DEFAULT}
    code_hits: list[str] = []
    extra_base: list[str] = []
    for tok in raw_legacy.split(","):
        norm = normalize_config_pattern(tok)
        if norm.casefold() in code_cf:
            code_hits.append(norm)
        else:
            extra_base.append(norm)
    return (
        _dedup_casefold(code_hits),
        _dedup_casefold(list(SURFACE_BASELINE_ALL_DEFAULT) + extra_base),
    )


def resolve_effective_baseline_paths(
    *,
    baseline_paths: Optional[Sequence[str]] = None,
    legacy_surface_raw: Optional[str] = None,
) -> tuple[str, ...]:
    if baseline_paths is not None:
        return _dedup_casefold(normalize_config_pattern(p) for p in baseline_paths)
    env_raw = os.environ.get("OBJECTIVE_SURFACE_BASELINE")
    if env_raw is not None and env_raw.strip():
        extras = [normalize_config_pattern(tok) for tok in env_raw.split(",")]
        return _dedup_casefold(list(SURFACE_BASELINE_ALL_DEFAULT) + extras)
    if legacy_surface_raw is not None and legacy_surface_raw.strip():
        return translate_legacy_surface_paths(legacy_surface_raw)[1]
    return _dedup_casefold(normalize_config_pattern(p) for p in SURFACE_BASELINE_ALL_DEFAULT)


# ── Path Matching & Classification ────────────────────────────────────────────────────────────────


def path_matches_pattern(pr_path_norm: str, pattern_norm: str) -> bool:
    p_cf = pr_path_norm.casefold()
    pat_cf = pattern_norm.casefold()
    if pat_cf.endswith("/"):
        return p_cf.startswith(pat_cf)
    return p_cf == pat_cf


def classify_file_entries(
    files: Sequence[object],
    *,
    baseline_paths: Sequence[str],
    code_paths: Sequence[str] = SURFACE_CODE_PATHS_DEFAULT,
) -> str:
    if not isinstance(files, (list, tuple)):
        return "UNREADABLE_OR_TRUNCATED"
    norm_base = [normalize_config_pattern(p) for p in baseline_paths]
    norm_code = [normalize_config_pattern(p) for p in code_paths]
    saw_bad = False
    saw_baseline = False
    saw_code = False

    for entry in files:
        if not isinstance(entry, dict):
            saw_bad = True
            continue
        raw_name = entry.get("filename")
        if raw_name is None:
            raw_name = entry.get("path")
        norm_name = normalize_pr_path(raw_name)
        if norm_name is None:
            saw_bad = True
            candidates: list[str] = []
        else:
            candidates = [norm_name]

        status = str(entry.get("status") or entry.get("changeType") or "").strip().lower()
        prev_raw = entry.get("previous_filename")
        if prev_raw is None:
            prev_raw = entry.get("previousFilename")
        if prev_raw is not None:
            norm_prev = normalize_pr_path(prev_raw)
            if norm_prev is None:
                saw_bad = True
            else:
                candidates.append(norm_prev)
        elif status in ("renamed", "copied"):
            saw_bad = True

        for cand in candidates:
            if any(path_matches_pattern(cand, pat) for pat in norm_base):
                saw_baseline = True
            elif any(path_matches_pattern(cand, pat) for pat in norm_code):
                saw_code = True

    if saw_baseline:
        return "TOUCHES_BASELINE"
    if saw_bad:
        return "UNREADABLE_OR_TRUNCATED"
    if saw_code:
        return "TOUCHES_CODE_ONLY"
    return "CLEAN_NON_SURFACE"


# ── Git C-Unquoting & Hunk-Aware Unified Diff Parser ──────────────────────────────────────────────

_C_ESCAPES = {
    "a": 0x07,
    "b": 0x08,
    "f": 0x0C,
    "n": 0x0A,
    "r": 0x0D,
    "t": 0x09,
    "v": 0x0B,
    "\\": 0x5C,
    '"': 0x22,
}


def _scan_c_quoted(s: str, start: int) -> Optional[tuple[str, int]]:
    if start >= len(s) or s[start] != '"':
        return None
    i = start + 1
    buf = bytearray()
    n = len(s)
    while i < n:
        ch = s[i]
        if ch == '"':
            try:
                return (buf.decode("utf-8", errors="strict"), i + 1)
            except UnicodeDecodeError:
                return None
        if ch == "\\":
            i += 1
            if i >= n:
                return None
            esc = s[i]
            if esc in _C_ESCAPES:
                buf.append(_C_ESCAPES[esc])
                i += 1
            elif esc in "01234567":
                if i + 2 >= n:
                    return None
                oct_digits = s[i : i + 3]
                if not all(d in "01234567" for d in oct_digits):
                    return None
                val = int(oct_digits, 8)
                if val > 255:
                    return None
                buf.append(val)
                i += 3
            else:
                return None
        else:
            buf.extend(ch.encode("utf-8"))
            i += 1
    return None


def unquote_git_path(raw: str) -> Optional[str]:
    if not isinstance(raw, str) or not raw:
        return None
    if raw.startswith('"'):
        scanned = _scan_c_quoted(raw, 0)
        if scanned is None:
            return None
        text, end = scanned
        if end != len(raw):
            return None
        return text
    return raw


def _parse_diff_header_path(raw: str, expected_prefix: str) -> Optional[str]:
    val = unquote_git_path(raw)
    if val is None:
        return None
    if val == "/dev/null":
        return "/dev/null"
    if val.startswith(expected_prefix):
        return val[len(expected_prefix) :]
    return None


def _parse_diff_git_pair(rest: str) -> Optional[tuple[str, str]]:
    if not rest:
        return None
    # Case 1: quoted lhs
    if rest.startswith('"'):
        lhs_scan = _scan_c_quoted(rest, 0)
        if lhs_scan is None:
            return None
        lhs, idx = lhs_scan
        if idx >= len(rest) or rest[idx] != " ":
            return None
        rhs_raw = rest[idx + 1 :]
        rhs = unquote_git_path(rhs_raw)
        if rhs is None:
            return None
        if not lhs.startswith("a/") or not rhs.startswith("b/"):
            return None
        return (lhs[2:], rhs[2:])

    # Case 2: unquoted lhs, quoted rhs
    if rest.endswith('"'):
        pos = rest.find(' "')
        while pos != -1:
            lhs = rest[:pos]
            rhs_scan = _scan_c_quoted(rest, pos + 1)
            if rhs_scan is not None and rhs_scan[1] == len(rest):
                rhs = rhs_scan[0]
                if lhs.startswith("a/") and rhs.startswith("b/"):
                    return (lhs[2:], rhs[2:])
            pos = rest.find(' "', pos + 1)
        return None

    # Case 3: both unquoted — require exact midpoint a/<P> b/<P> (unambiguous even with spaces)
    if len(rest) < 7 or (len(rest) - 5) % 2 != 0:
        return None
    mid = (len(rest) - 5) // 2
    if rest[:2] != "a/" or rest[2 + mid : 2 + mid + 3] != " b/":
        return None
    lhs_p = rest[2 : 2 + mid]
    rhs_p = rest[2 + mid + 3 :]
    if lhs_p != rhs_p:
        return None
    return (lhs_p, rhs_p)


def _finalize_diff_entry(cur: dict) -> Optional[dict[str, str]]:
    r_from = cur.get("rename_from")
    r_to = cur.get("rename_to")
    c_from = cur.get("copy_from")
    c_to = cur.get("copy_to")
    old_p = cur.get("old_path")
    new_p = cur.get("new_path")
    pair = cur.get("header_pair")

    if (r_from is None) != (r_to is None):
        return None
    if (c_from is None) != (c_to is None):
        return None
    if r_from is not None and r_to is not None:
        return {"filename": r_to, "previous_filename": r_from, "status": "renamed"}
    if c_from is not None and c_to is not None:
        return {"filename": c_to, "previous_filename": c_from, "status": "copied"}
    if old_p is not None or new_p is not None:
        if old_p == "/dev/null" and new_p not in (None, "/dev/null"):
            return {"filename": new_p, "status": "added"}
        if new_p == "/dev/null" and old_p not in (None, "/dev/null"):
            return {"filename": old_p, "status": "removed"}
        if old_p not in (None, "/dev/null") and new_p not in (None, "/dev/null"):
            if old_p == new_p:
                return {"filename": new_p, "status": "modified"}
            return {"filename": new_p, "previous_filename": old_p, "status": "renamed"}
        return None
    if pair is not None and pair[0] == pair[1]:
        return {"filename": pair[1], "status": "modified"}
    return None


def parse_unified_diff_paths(diff_text: str) -> Optional[list[dict[str, str]]]:
    """Parse a git unified diff into file dicts, tracking @@ hunk line counts strictly.

    Returns None on malformed/truncated/ambiguous diffs (caller falls back to REST).
    """
    if not isinstance(diff_text, str):
        return None
    if not diff_text:
        return []
    lines = diff_text.split("\n")
    entries: list[dict[str, str]] = []
    cur: Optional[dict] = None
    in_header = False
    in_hunk = False
    old_rem = 0
    new_rem = 0

    for idx, line in enumerate(lines):
        if in_hunk:
            if line == r"\ No newline at end of file":
                continue
            if line.startswith(" "):
                old_rem -= 1
                new_rem -= 1
            elif line.startswith("-"):
                old_rem -= 1
            elif line.startswith("+"):
                new_rem -= 1
            elif line == "" and idx == len(lines) - 1:
                break
            else:
                return None
            if old_rem < 0 or new_rem < 0:
                return None
            if old_rem == 0 and new_rem == 0:
                in_hunk = False
            continue

        if line.startswith("diff --git "):
            if cur is not None:
                fin = _finalize_diff_entry(cur)
                if fin is None:
                    return None
                entries.append(fin)
            cur = {"header_pair": _parse_diff_git_pair(line[len("diff --git ") :])}
            in_header = True
            continue

        if cur is None:
            if line == "":
                continue
            return None

        hm = _HUNK_RE.match(line)
        if hm:
            old_rem = int(hm.group(2)) if hm.group(2) is not None else 1
            new_rem = int(hm.group(4)) if hm.group(4) is not None else 1
            in_header = False
            in_hunk = old_rem > 0 or new_rem > 0
            continue

        if in_header:
            if line.startswith("rename from "):
                p = unquote_git_path(line[len("rename from ") :])
                if p is None:
                    return None
                cur["rename_from"] = p
            elif line.startswith("rename to "):
                p = unquote_git_path(line[len("rename to ") :])
                if p is None:
                    return None
                cur["rename_to"] = p
            elif line.startswith("copy from "):
                p = unquote_git_path(line[len("copy from ") :])
                if p is None:
                    return None
                cur["copy_from"] = p
            elif line.startswith("copy to "):
                p = unquote_git_path(line[len("copy to ") :])
                if p is None:
                    return None
                cur["copy_to"] = p
            elif line.startswith("--- "):
                p = _parse_diff_header_path(line[4:], "a/")
                if p is None:
                    return None
                cur["old_path"] = p
            elif line.startswith("+++ "):
                p = _parse_diff_header_path(line[4:], "b/")
                if p is None:
                    return None
                cur["new_path"] = p
            elif line == "GIT binary patch":
                return None
            elif line == "":
                continue
            elif line.startswith(
                (
                    "index ",
                    "old mode ",
                    "new mode ",
                    "deleted file mode ",
                    "new file mode ",
                    "similarity index ",
                    "dissimilarity index ",
                    "Binary files ",
                )
            ):
                continue
            else:
                return None
        else:
            if line == "" or line == r"\ No newline at end of file" or line.startswith("Binary files "):
                continue
            return None

    if in_hunk:
        return None
    if cur is not None:
        fin = _finalize_diff_entry(cur)
        if fin is None:
            return None
        entries.append(fin)
    return entries


# ── GitHub Fetchers (gh_text_fn injectable) ───────────────────────────────────────────────────────


def _default_gh_text(args: Sequence[str], *, timeout: int = 60) -> str:
    proc = subprocess.run(
        ["gh", *args],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if proc.returncode != 0:
        err = (proc.stderr or "").strip()
        raise RuntimeError(f"gh {' '.join(args[:3])} failed rc={proc.returncode}: {err}")
    return proc.stdout


def _call_gh(args: Sequence[str], gh_text_fn: Optional[GhTextFn]) -> str:
    fn = gh_text_fn if gh_text_fn is not None else _default_gh_text
    return fn(list(args))


def _decode_json_stream(raw: str) -> Optional[list[object]]:
    dec = json.JSONDecoder()
    items: list[object] = []
    idx = 0
    n = len(raw)
    while idx < n:
        while idx < n and raw[idx].isspace():
            idx += 1
        if idx >= n:
            break
        try:
            obj, end = dec.raw_decode(raw, idx)
        except json.JSONDecodeError:
            return None
        items.append(obj)
        idx = end
    return items


def fetch_pr_meta(
    repo: str,
    pr: int,
    *,
    gh_text_fn: Optional[GhTextFn] = None,
) -> Optional[dict]:
    try:
        raw = _call_gh(
            [
                "pr",
                "view",
                str(pr),
                "--repo",
                repo,
                "--json",
                "headRefOid,baseRefName,baseRefOid,changedFiles",
            ],
            gh_text_fn,
        )
        data = json.loads(raw)
    except Exception:
        return None
    if not isinstance(data, dict):
        return None
    return data


def _meta_matches(
    meta: Optional[dict],
    *,
    head_sha: Optional[str],
    expected_base_ref: Optional[str],
) -> bool:
    if not isinstance(meta, dict):
        return False
    live_head = meta.get("headRefOid")
    live_base = meta.get("baseRefName")
    if head_sha is not None:
        if not isinstance(live_head, str) or live_head.strip().lower() != head_sha.strip().lower():
            return False
    if expected_base_ref is not None:
        if not isinstance(live_base, str) or live_base.strip() != expected_base_ref.strip():
            return False
    return True


def _graphql_files_complete(graphql_files: object, expected_count: int) -> Optional[list[dict]]:
    if not isinstance(graphql_files, list):
        return None
    if expected_count >= GRAPHQL_LIST_CAP or len(graphql_files) != expected_count:
        return None
    out: list[dict] = []
    for entry in graphql_files:
        if not isinstance(entry, dict):
            return None
        status = entry.get("changeType")
        if status is None:
            status = entry.get("status")
        if not isinstance(status, str) or not status.strip():
            return None
        path = entry.get("filename")
        if path is None:
            path = entry.get("path")
        if not isinstance(path, str) or not path.strip():
            return None
        prev = entry.get("previous_filename")
        if prev is None:
            prev = entry.get("previousFilename")
        st_l = status.strip().lower()
        if st_l in ("renamed", "copied") and (not isinstance(prev, str) or not prev.strip()):
            return None
        norm_entry: dict[str, str] = {"filename": path, "status": status}
        if prev is not None:
            norm_entry["previous_filename"] = prev
        out.append(norm_entry)
    return out


def fetch_pr_changed_files(
    repo: str,
    pr: int,
    *,
    head_sha: Optional[str] = None,
    expected_base_ref: Optional[str] = None,
    changed_files: Optional[int] = None,
    graphql_files: Optional[object] = None,
    live_head_sha: Optional[str] = None,
    live_base_ref: Optional[str] = None,
    gh_text_fn: Optional[GhTextFn] = None,
) -> tuple[str, Optional[list[dict]]]:
    """Return ('OK', files) | ('TRUNCATED', None) | ('UNREADABLE', None)."""
    norm_repo = normalize_repo(repo)
    pr_num = _valid_pos_int(int(pr)) if str(pr).isdigit() else None
    if pr_num is None:
        return ("UNREADABLE", None)

    need_meta = (
        _valid_nonneg_int(changed_files) is None
        or (head_sha is not None and live_head_sha is None)
        or (expected_base_ref is not None and live_base_ref is None)
    )
    if need_meta:
        meta = fetch_pr_meta(norm_repo, pr_num, gh_text_fn=gh_text_fn)
        if not _meta_matches(meta, head_sha=head_sha, expected_base_ref=expected_base_ref):
            return ("UNREADABLE", None)
        cf_val = _valid_nonneg_int(meta.get("changedFiles") if meta else None)
    else:
        if head_sha is not None and (
            not isinstance(live_head_sha, str)
            or live_head_sha.strip().lower() != head_sha.strip().lower()
        ):
            return ("UNREADABLE", None)
        if expected_base_ref is not None and (
            not isinstance(live_base_ref, str)
            or live_base_ref.strip() != expected_base_ref.strip()
        ):
            return ("UNREADABLE", None)
        cf_val = _valid_nonneg_int(changed_files)

    if cf_val is None:
        return ("UNREADABLE", None)
    if cf_val >= MAX_REST_FILES:
        return ("TRUNCATED", None)

    if graphql_files is not None:
        g_ok = _graphql_files_complete(graphql_files, cf_val)
        if g_ok is not None:
            post_meta = fetch_pr_meta(norm_repo, pr_num, gh_text_fn=gh_text_fn)
            if not _meta_matches(post_meta, head_sha=head_sha, expected_base_ref=expected_base_ref):
                return ("UNREADABLE", None)
            return ("OK", g_ok)

    # Paginated REST fallback
    try:
        raw = _call_gh(
            [
                "api",
                f"repos/{norm_repo}/pulls/{pr_num}/files?per_page=100",
                "--paginate",
            ],
            gh_text_fn,
        )
    except Exception:
        return ("UNREADABLE", None)

    pages = _decode_json_stream(raw)
    if pages is None:
        return ("UNREADABLE", None)
    collected: list[dict] = []
    for page in pages:
        if not isinstance(page, list):
            return ("UNREADABLE", None)
        for item in page:
            if not isinstance(item, dict):
                return ("UNREADABLE", None)
            fname = item.get("filename")
            if not isinstance(fname, str) or not fname.strip():
                return ("UNREADABLE", None)
            st_l = str(item.get("status") or "").strip().lower()
            prev = item.get("previous_filename")
            if st_l in ("renamed", "copied") and (not isinstance(prev, str) or not prev.strip()):
                return ("UNREADABLE", None)
            collected.append(item)

    if len(collected) >= MAX_REST_FILES:
        return ("TRUNCATED", None)
    if len(collected) != cf_val:
        return ("TRUNCATED" if len(collected) < cf_val else "UNREADABLE", None)

    # Post-fetch TOCTOU re-verify
    post_meta = fetch_pr_meta(norm_repo, pr_num, gh_text_fn=gh_text_fn)
    if not _meta_matches(post_meta, head_sha=head_sha, expected_base_ref=expected_base_ref):
        return ("UNREADABLE", None)
    return ("OK", collected)


def classify_pr_files_from_diff_or_rest(
    repo: str,
    pr: int,
    *,
    head_sha: Optional[str] = None,
    expected_base_ref: Optional[str] = None,
    changed_files: Optional[int] = None,
    diff_text: Optional[str] = None,
    baseline_paths: Sequence[str],
    code_paths: Sequence[str] = SURFACE_CODE_PATHS_DEFAULT,
    gh_text_fn: Optional[GhTextFn] = None,
) -> str:
    norm_repo = normalize_repo(repo)
    pr_num = _valid_pos_int(int(pr)) if str(pr).isdigit() else None
    if pr_num is None:
        return "UNREADABLE_OR_TRUNCATED"

    cf_val = _valid_nonneg_int(changed_files)
    raw_diff = diff_text
    if raw_diff is None:
        try:
            raw_diff = _call_gh(["pr", "diff", str(pr_num), "--repo", norm_repo], gh_text_fn)
        except Exception:
            raw_diff = None

    use_rest = False
    parsed_entries: Optional[list[dict[str, str]]] = None
    if raw_diff is None:
        use_rest = True
    elif len(raw_diff.encode("utf-8")) >= MAX_DIFF_BYTES or raw_diff.count("\n") >= MAX_DIFF_LINES:
        use_rest = True
    elif cf_val is None:
        use_rest = True
    else:
        parsed_entries = parse_unified_diff_paths(raw_diff)
        if (
            parsed_entries is None
            or len(parsed_entries) >= MAX_DIFF_FILES
            or len(parsed_entries) < cf_val
        ):
            use_rest = True

    if not use_rest and parsed_entries is not None:
        # Post-fetch live headRefOid + baseRefName verify on primary unified-diff path
        if head_sha is not None or expected_base_ref is not None:
            post_meta = fetch_pr_meta(norm_repo, pr_num, gh_text_fn=gh_text_fn)
            if not _meta_matches(post_meta, head_sha=head_sha, expected_base_ref=expected_base_ref):
                return "UNREADABLE_OR_TRUNCATED"
        return classify_file_entries(
            parsed_entries,
            baseline_paths=baseline_paths,
            code_paths=code_paths,
        )

    status, rest_files = fetch_pr_changed_files(
        norm_repo,
        pr_num,
        head_sha=head_sha,
        expected_base_ref=expected_base_ref,
        changed_files=cf_val,
        gh_text_fn=gh_text_fn,
    )
    if status != "OK" or rest_files is None:
        return "UNREADABLE_OR_TRUNCATED"
    return classify_file_entries(
        rest_files,
        baseline_paths=baseline_paths,
        code_paths=code_paths,
    )


def fetch_rest_check_runs(
    repo: str,
    head_sha: str,
    *,
    gh_text_fn: Optional[GhTextFn] = None,
) -> tuple[list[dict], bool]:
    """Sole paginated REST check-runs fetcher; returns (runs, complete)."""
    norm_repo = normalize_repo(repo)
    sha = _require_non_empty_str(head_sha, "head_sha").lower()
    try:
        raw = _call_gh(
            [
                "api",
                f"repos/{norm_repo}/commits/{sha}/check-runs?per_page=100&filter=all",
                "--paginate",
                "--jq",
                "{total_count: .total_count, check_runs: .check_runs}",
            ],
            gh_text_fn,
        )
    except Exception:
        return ([], False)

    pages = _decode_json_stream(raw)
    if not pages:
        return ([], False)
    collected: list[dict] = []
    max_total = 0
    for page in pages:
        if not isinstance(page, dict):
            return (collected, False)
        tc = _valid_nonneg_int(page.get("total_count"))
        if tc is None:
            return (collected, False)
        if tc > max_total:
            max_total = tc
        runs = page.get("check_runs")
        if not isinstance(runs, list):
            return (collected, False)
        for item in runs:
            if not isinstance(item, dict):
                return (collected, False)
            collected.append(item)

    complete = len(collected) >= max_total
    return (collected, complete)


# ── Check-Run Grouping & Status Classification ────────────────────────────────────────────────────

_CHECK_RANK = {
    "SUCCESS": 1,
    "CANCELLED": 2,
    "IN_FLIGHT": 3,
    "COMPLETED_NON_SUCCESS": 4,
}


def _classify_single_entry(entry: dict) -> str:
    st_raw = entry.get("status")
    co_raw = entry.get("conclusion")
    st = st_raw.strip().lower() if isinstance(st_raw, str) else ""
    co = co_raw.strip().lower() if isinstance(co_raw, str) else ""
    if st != "completed":
        return "IN_FLIGHT"
    if co == "":
        return "IN_FLIGHT"
    if co == "success":
        return "SUCCESS"
    if co == "cancelled":
        return "CANCELLED"
    return "COMPLETED_NON_SUCCESS"


def classify_check_runs(
    entries: Sequence[object],
    *,
    guard_name: Optional[str] = None,
    source: str = "graphql",
) -> tuple[str, bool]:
    """Return (surface_guard_state, needs_rest_fallback)."""
    if not isinstance(entries, (list, tuple)):
        return ("MISSING", True)
    by_name: dict[tuple[str, str], list[dict]] = {}
    needs_fallback = False

    for raw in entries:
        if not isinstance(raw, dict):
            needs_fallback = True
            continue
        typename = raw.get("__typename")
        if typename == "StatusContext":
            continue
        if typename is None and "context" in raw and "name" not in raw:
            continue
        nm = raw.get("name")
        if not isinstance(nm, str) or not matches_guard_name(nm, guard_name=guard_name):
            continue

        if source == "graphql":
            cs = raw.get("checkSuite")
            app = cs.get("app") if isinstance(cs, dict) else None
            slug = app.get("slug") if isinstance(app, dict) else None
            run_id = _valid_pos_int(raw.get("databaseId"))
            suite_id = _valid_pos_int(cs.get("databaseId")) if isinstance(cs, dict) else None
            ts_done = str(raw.get("completedAt") or "")
            ts_start = str(raw.get("startedAt") or "")
        else:
            cs = raw.get("check_suite")
            app = raw.get("app")
            slug = app.get("slug") if isinstance(app, dict) else None
            run_id = _valid_pos_int(raw.get("id"))
            suite_id = _valid_pos_int(cs.get("id")) if isinstance(cs, dict) else None
            ts_done = str(raw.get("completed_at") or "")
            ts_start = str(raw.get("started_at") or "")

        if not isinstance(slug, str) or not slug.strip():
            needs_fallback = True
            continue
        slug_norm = slug.strip().lower()
        if slug_norm != "github-actions":
            continue

        rec = {
            "suite_id": suite_id,
            "run_id": run_id,
            "ts_done": ts_done,
            "ts_start": ts_start,
            "state": _classify_single_entry(raw),
        }
        key = (slug_norm, nm.strip().lower())
        by_name.setdefault(key, []).append(rec)

    if not by_name:
        return ("MISSING", True)

    group_states: list[str] = []
    for _key, recs in by_name.items():
        if len(recs) > 1 and any(r["run_id"] is None or r["suite_id"] is None for r in recs):
            if source == "graphql":
                needs_fallback = True
            worst = max((r["state"] for r in recs), key=lambda s: _CHECK_RANK[s])
            group_states.append(worst)
            continue

        suites: dict[Optional[int], list[dict]] = {}
        for r in recs:
            suites.setdefault(r["suite_id"], []).append(r)
        for _sid, srecs in suites.items():
            winner = max(
                srecs,
                key=lambda r: (r["run_id"] or 0, r["ts_done"], r["ts_start"]),
            )
            group_states.append(winner["state"])

    overall = max(group_states, key=lambda s: _CHECK_RANK[s])
    return (overall, needs_fallback)


def _extract_rollup_nodes(rollup: object) -> tuple[Optional[list], bool]:
    """Return (nodes, potentially_truncated)."""
    if rollup is None:
        return (None, True)
    if isinstance(rollup, list):
        return (rollup, len(rollup) >= GRAPHQL_LIST_CAP)
    if isinstance(rollup, dict):
        nodes = rollup.get("nodes")
        if not isinstance(nodes, list):
            return (None, True)
        truncated = len(nodes) >= GRAPHQL_LIST_CAP
        page_info = rollup.get("pageInfo")
        if isinstance(page_info, dict) and page_info.get("hasNextPage") is True:
            truncated = True
        tc = _valid_nonneg_int(rollup.get("totalCount"))
        if tc is not None and tc > len(nodes):
            truncated = True
        return (nodes, truncated)
    return (None, True)


def fetch_and_classify_surface_guard(
    repo: str,
    head_sha: Optional[str],
    *,
    file_state: str,
    rollup: object = None,
    check_runs: Optional[Sequence[object]] = None,
    check_runs_complete: Optional[bool] = None,
    guard_name: Optional[str] = None,
    gh_text_fn: Optional[GhTextFn] = None,
) -> str:
    # Pre-fetched complete REST check-runs are authoritative (no duplicate REST call).
    if check_runs is not None and check_runs_complete is True:
        state, _ = classify_check_runs(check_runs, guard_name=guard_name, source="rest")
        return state

    need_rest = False
    g_state = "MISSING"
    if rollup is not None:
        nodes, truncated = _extract_rollup_nodes(rollup)
        if nodes is None:
            need_rest = True
        else:
            g_state, g_fallback = classify_check_runs(
                nodes, guard_name=guard_name, source="graphql"
            )
            if truncated or g_fallback or g_state == "MISSING":
                need_rest = True
    else:
        need_rest = True

    if file_state == "TOUCHES_BASELINE":
        if check_runs is not None:
            r_state, _ = classify_check_runs(check_runs, guard_name=guard_name, source="rest")
            return r_state
        return g_state

    if not need_rest:
        return g_state

    if not head_sha or not head_sha.strip():
        return g_state

    r_runs, r_complete = fetch_rest_check_runs(repo, head_sha, gh_text_fn=gh_text_fn)
    if r_runs:
        r_state, _ = classify_check_runs(r_runs, guard_name=guard_name, source="rest")
        if r_complete:
            return r_state
        if r_state == "COMPLETED_NON_SUCCESS" or g_state == "COMPLETED_NON_SUCCESS":
            return "COMPLETED_NON_SUCCESS"
        return "MISSING"
    if g_state == "COMPLETED_NON_SUCCESS":
        return "COMPLETED_NON_SUCCESS"
    return "MISSING"


# ── Verdicts, Parity Interlock & Orchestrator Paths ───────────────────────────────────────────────


def verdict_allows_land(verdict: Optional[str]) -> bool:
    return verdict == "PASS"


def resolve_surface_verdict(file_state: str, surface_guard_state: str) -> str:
    if file_state == "TOUCHES_BASELINE":
        return "PARK_HUMAN_BASELINE"
    if surface_guard_state == "COMPLETED_NON_SUCCESS":
        return "PARK_HUMAN_SURFACE_GUARD"
    if file_state == "UNREADABLE_OR_TRUNCATED":
        return "HOLD_UNREADABLE_FILES"
    if surface_guard_state == "IN_FLIGHT":
        return "HOLD_INFLIGHT"
    if surface_guard_state in ("MISSING", "CANCELLED"):
        return "HOLD_MISSING_CHECK"
    if surface_guard_state == "SUCCESS" and file_state in (
        "TOUCHES_CODE_ONLY",
        "CLEAN_NON_SURFACE",
    ):
        return "PASS"
    return "HOLD_MISSING_CHECK"


def resolve_orch_dir() -> str:
    env_o = os.environ.get("O")
    if env_o and env_o.strip():
        return env_o.strip()
    env_od = os.environ.get("ORCH_DIR")
    if env_od and env_od.strip():
        return env_od.strip()
    default = os.path.expanduser("~/orchestrator")
    if os.path.isdir(default):
        return default
    return ""


def resolve_writable_park_state_dir() -> Optional[str]:
    explicit = os.environ.get("PARK_STATE_DIR")
    if explicit and explicit.strip():
        cand = explicit.strip()
        if os.path.isdir(cand) and os.access(cand, os.W_OK | os.X_OK):
            return cand
        return None
    orch = resolve_orch_dir()
    if not orch:
        return None
    state_dir = os.path.join(orch, "state")
    if os.path.isdir(state_dir) and os.access(state_dir, os.W_OK | os.X_OK):
        return state_dir
    return None


def _probe_harness_dir(d: Path) -> bool:
    """Return True iff d is a directory carrying all ORCH_PARITY_FILES as regular files."""
    try:
        st = os.stat(d)
    except OSError:
        return False
    if not stat.S_ISDIR(st.st_mode):
        return False
    for fname in ORCH_PARITY_FILES:
        try:
            fst = os.stat(d / fname)
        except OSError:
            return False
        if not stat.S_ISREG(fst.st_mode):
            return False
    return True


def _read_harness_pin_dir(pin_file: Path) -> Optional[Path]:
    """Read a HARNESS_PIN_FILE / .harness-path record and return a complete harness dir."""
    try:
        with open(pin_file, "r", encoding="utf-8", errors="replace") as fh:
            raw = fh.readline().rstrip("\r\n").strip()
    except OSError:
        return None
    if not raw or not os.path.isabs(raw):
        return None
    base = Path(raw)
    if _probe_harness_dir(base):
        return base
    nested = base / "scripts" / "orchestrator-harness"
    if _probe_harness_dir(nested):
        return nested
    return None


def _resolve_auto_parity_source_dir(
    self_dir: Path,
    orch_resolved: Path,
) -> tuple[Optional[Path], bool]:
    """Resolve the authoritative harness dir and whether self surface_policy.py must match it.

    Precedence matches cell-dispatch-recv.sh / orch-pin-exec.sh / docs/ops/controller-service.md:
    1. Complete self dir outside $O (repo checkout / worktree / pinned harness dir).
    2. Authoritative pin record (HARNESS_PIN_FILE when non-empty, else $HOME/.harness-path if present).
       A present-but-broken pin fails closed rather than falling back to a stale checkout.
    3. AGENT_INFRA_PATH/scripts/orchestrator-harness ONLY when no pin record exists.
    """
    try:
        self_resolved = self_dir.resolve()
    except OSError:
        return (None, True)
    if self_resolved != orch_resolved and _probe_harness_dir(self_dir):
        return (self_dir, False)

    env_pin = os.environ.get("HARNESS_PIN_FILE", "").strip()
    if env_pin:
        cand = _read_harness_pin_dir(Path(env_pin))
        if cand is not None:
            try:
                if cand.resolve() != orch_resolved:
                    return (cand, True)
            except OSError:
                return (None, True)
        return (None, True)

    default_pin = Path.home() / ".harness-path"
    pin_exists = False
    try:
        os.lstat(default_pin)
        pin_exists = True
    except FileNotFoundError:
        pin_exists = False
    except OSError as exc:
        if exc.errno == errno.ENOTDIR:
            pin_exists = False
        else:
            return (None, True)

    if pin_exists:
        cand = _read_harness_pin_dir(default_pin)
        if cand is not None:
            try:
                if cand.resolve() != orch_resolved:
                    return (cand, True)
            except OSError:
                return (None, True)
        return (None, True)

    ai_root = os.environ.get("AGENT_INFRA_PATH", "").strip()
    if ai_root:
        if not os.path.isabs(ai_root):
            return (None, True)
        cand = Path(ai_root) / "scripts" / "orchestrator-harness"
        if _probe_harness_dir(cand):
            try:
                if cand.resolve() != orch_resolved:
                    return (cand, True)
            except OSError:
                return (None, True)
        return (None, True)

    return (None, True)


def check_orch_harness_parity(repo_harness_dir: Optional[Path] = None) -> bool:
    """Compare all 6 ORCH_PARITY_FILES byte-for-byte between repo/pin and deployed $O."""
    orch = resolve_orch_dir()
    if not orch:
        # Only True when neither O/ORCH_DIR is set AND ~/orchestrator does not exist.
        return True
    orch_path = Path(orch)
    if not orch_path.is_dir():
        return False
    try:
        orch_resolved = orch_path.resolve()
    except OSError:
        return False
    require_self_match = False
    self_file: Optional[Path] = None
    if repo_harness_dir is not None:
        src_dir = Path(repo_harness_dir)
    else:
        # Executing from deployed $O OR from the partial farm (~/.pi/agent/scripts/orchestrator-harness/,
        # which omits HARNESS_DIR_NOT_FARMED files): resolve the authoritative harness dir via
        # HARNESS_PIN_FILE, AGENT_INFRA_PATH, or ~/.harness-path and verify self bytes match (#4747).
        self_file = Path(__file__).resolve()
        resolved_src, require_self_match = _resolve_auto_parity_source_dir(
            self_file.parent, orch_resolved
        )
        if resolved_src is None:
            return False
        src_dir = resolved_src
        try:
            if src_dir.resolve() == orch_resolved:
                return False
        except OSError:
            return False
        if require_self_match:
            try:
                if self_file.read_bytes() != (src_dir / "surface_policy.py").read_bytes():
                    return False
            except OSError:
                return False
    for fname in ORCH_PARITY_FILES:
        src = src_dir / fname
        dst = orch_path / fname
        if not src.is_file() or not dst.is_file():
            return False
        try:
            if src.read_bytes() != dst.read_bytes():
                return False
        except OSError:
            return False
    return True


def apply_orch_parity_gate(
    repo: str,
    verdict: str,
    *,
    repo_harness_dir: Optional[Path] = None,
) -> str:
    if not is_active_repo(repo):
        return verdict
    if verdict == "PASS" and not check_orch_harness_parity(repo_harness_dir=repo_harness_dir):
        return "HOLD_DEPLOY_SKEW"
    return verdict


# ── Private 0700 Atomic file_state-Only Cache ───────────────────────────────────────────────────


def _resolve_cache_dir() -> Optional[Path]:
    """Resolve and validate the private 0700 file_state cache directory.

    Bare shared tmp roots (_SHARED_TMP_ROOTS) are always rejected. Default/derived
    paths also reject subdirectories under _SHARED_TMP_ROOTS. An explicit
    SURFACE_POLICY_CACHE_DIR under /tmp/... (e.g., isolated test fixtures) is
    permitted subject to symlink rejection, current-UID ownership, and 0700 mode.
    """
    explicit = os.environ.get("SURFACE_POLICY_CACHE_DIR")
    if explicit and explicit.strip():
        cand = Path(explicit.strip())
        is_explicit = True
    else:
        orch = resolve_orch_dir()
        if orch:
            cand = Path(orch) / "state" / ".surface-policy-cache"
        else:
            xdg = os.environ.get("XDG_CACHE_HOME")
            base = Path(xdg) if xdg and xdg.strip() else Path.home() / ".cache"
            cand = base / "rail-hub-surface-policy"
        is_explicit = False

    if cand.is_symlink():
        return None
    try:
        real = os.path.realpath(str(cand))
    except OSError:
        return None
    if real in _SHARED_TMP_ROOTS:
        return None
    if not is_explicit and any(real.startswith(root + "/") for root in _SHARED_TMP_ROOTS):
        return None

    try:
        if not cand.exists():
            cand.mkdir(parents=True, mode=0o700)
            os.chmod(str(cand), 0o700)
        st = os.lstat(str(cand))
    except OSError:
        return None
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        return None
    if st.st_uid != os.getuid():
        return None
    if (stat.S_IMODE(st.st_mode) & 0o077) != 0:
        return None
    return cand


def _cache_key(
    repo: str,
    pr: int,
    head_sha: Optional[str],
    base_sha: Optional[str],
    base_ref_name: Optional[str],
    baseline_paths: Sequence[str],
    guard_name: str,
) -> Optional[str]:
    if not isinstance(head_sha, str) or not _HEX40_RE.fullmatch(head_sha.strip().lower()):
        return None
    if not isinstance(base_sha, str) or not _HEX40_RE.fullmatch(base_sha.strip().lower()):
        return None
    if not isinstance(base_ref_name, str) or not base_ref_name.strip():
        return None
    cfg_raw = f"{sorted(baseline_paths)}|{guard_name}"
    cfg_digest = hashlib.sha256(cfg_raw.encode("utf-8")).hexdigest()[:16]
    key_tuple = (
        normalize_repo(repo),
        int(pr),
        head_sha.strip().lower(),
        base_sha.strip().lower(),
        base_ref_name.strip(),
        cfg_digest,
    )
    key_hash = hashlib.sha256(json.dumps(key_tuple).encode("utf-8")).hexdigest()
    return key_hash


_CACHEABLE_FILE_STATES = frozenset({"TOUCHES_BASELINE", "TOUCHES_CODE_ONLY", "CLEAN_NON_SURFACE"})


def _cache_get_file_state(key: Optional[str]) -> Optional[str]:
    if not key:
        return None
    cdir = _resolve_cache_dir()
    if cdir is None:
        return None
    path = cdir / f"{key}.json"
    if path.is_symlink():
        return None
    try:
        st = os.lstat(str(path))
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid():
            return None
        data = json.loads(path.read_text(encoding="utf-8"))
    except Exception:
        return None
    if not isinstance(data, dict):
        return None
    ts = data.get("ts")
    fs = data.get("file_state")
    if not isinstance(ts, (int, float)) or isinstance(ts, bool):
        return None
    if time.time() - ts > CACHE_TTL_SECONDS or ts > time.time() + 5:
        return None
    if fs not in _CACHEABLE_FILE_STATES:
        return None
    return fs


def _cache_put_file_state(key: Optional[str], file_state: str) -> None:
    if not key or file_state not in _CACHEABLE_FILE_STATES:
        return
    cdir = _resolve_cache_dir()
    if cdir is None:
        return
    payload = json.dumps({"ts": time.time(), "file_state": file_state}).encode("utf-8")
    tmp_path: Optional[str] = None
    try:
        fd, tmp_path = tempfile.mkstemp(prefix=".sp-", suffix=".tmp", dir=str(cdir))
        try:
            os.fchmod(fd, 0o600)
            os.write(fd, payload)
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(tmp_path, str(cdir / f"{key}.json"))
        tmp_path = None
    except OSError:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


# ── Primary Evaluator ─────────────────────────────────────────────────────────────────────────────


def evaluate_surface_policy(
    repo: str,
    pr: int,
    *,
    head_sha: Optional[str] = None,
    expected_base_ref: Optional[str] = None,
    live_head_sha: Optional[str] = None,
    live_base_ref: Optional[str] = None,
    base_sha: Optional[str] = None,
    changed_files: Optional[int] = None,
    file_status: Optional[str] = None,
    files: Optional[Sequence[object]] = None,
    diff_text: Optional[str] = None,
    rollup: object = None,
    check_runs: Optional[Sequence[object]] = None,
    check_runs_complete: Optional[bool] = None,
    baseline_paths: Optional[Sequence[str]] = None,
    legacy_surface_raw: Optional[str] = None,
    enforce_orch_parity: bool = False,
    gh_text_fn: Optional[GhTextFn] = None,
) -> tuple[str, str, str]:
    """Evaluate Option A+ surface policy.

    Returns (surface_verdict, surface_guard_state, surface_files_state).
    PR 2 (objective.py / pr-doctor.py) enables enforce_orch_parity=True after the Deploy Gate.
    """
    if head_sha is not None:
        head_sha = _require_non_empty_str(head_sha, "head_sha")
    if expected_base_ref is not None:
        expected_base_ref = _require_non_empty_str(expected_base_ref, "expected_base_ref")
    if live_head_sha is not None:
        live_head_sha = _require_non_empty_str(live_head_sha, "live_head_sha")
    if live_base_ref is not None:
        live_base_ref = _require_non_empty_str(live_base_ref, "live_base_ref")

    if not is_active_repo(repo):
        return ("PASS", "INACTIVE", "INACTIVE")

    norm_repo = normalize_repo(repo)
    pr_num = _valid_pos_int(int(pr)) if str(pr).isdigit() else None
    if pr_num is None:
        raise ConfigError(f"PR number must be positive integer, got {pr!r}")

    eff_baseline = resolve_effective_baseline_paths(
        baseline_paths=baseline_paths,
        legacy_surface_raw=legacy_surface_raw,
    )
    eff_guard = parse_guard_name()

    # Verify live headRefOid & baseRefName BEFORE consulting any cached file_state.
    cur_live_head = live_head_sha
    cur_live_base = live_base_ref
    cur_base_sha = base_sha
    cur_changed_files = changed_files
    if cur_live_head is None or cur_live_base is None:
        meta = fetch_pr_meta(norm_repo, pr_num, gh_text_fn=gh_text_fn)
        if not isinstance(meta, dict):
            file_state = "UNREADABLE_OR_TRUNCATED"
            guard_state = fetch_and_classify_surface_guard(
                norm_repo,
                head_sha,
                file_state=file_state,
                rollup=rollup,
                check_runs=check_runs,
                check_runs_complete=check_runs_complete,
                guard_name=eff_guard,
                gh_text_fn=gh_text_fn,
            )
            verdict = resolve_surface_verdict(file_state, guard_state)
            if enforce_orch_parity:
                verdict = apply_orch_parity_gate(norm_repo, verdict)
            return (verdict, guard_state, file_state)
        if cur_live_head is None and isinstance(meta.get("headRefOid"), str):
            cur_live_head = meta["headRefOid"].strip()
        if cur_live_base is None and isinstance(meta.get("baseRefName"), str):
            cur_live_base = meta["baseRefName"].strip()
        if cur_base_sha is None and isinstance(meta.get("baseRefOid"), str):
            cur_base_sha = meta["baseRefOid"].strip()
        if cur_changed_files is None:
            cur_changed_files = meta.get("changedFiles")

    eff_head = head_sha if head_sha is not None else cur_live_head
    head_ok = cur_live_head is not None and (
        head_sha is None or cur_live_head.lower() == head_sha.lower()
    )
    base_ok = cur_live_base is not None and (
        expected_base_ref is None or cur_live_base == expected_base_ref
    )

    if not head_ok or not base_ok:
        file_state = "UNREADABLE_OR_TRUNCATED"
    else:
        cache_key = _cache_key(
            norm_repo,
            pr_num,
            eff_head,
            cur_base_sha,
            cur_live_base,
            eff_baseline,
            eff_guard,
        )
        file_state: Optional[str] = None
        if file_status is not None:
            if file_status == "OK" and files is not None:
                file_state = classify_file_entries(files, baseline_paths=eff_baseline)
            else:
                file_state = "UNREADABLE_OR_TRUNCATED"
        elif files is not None:
            file_state = classify_file_entries(files, baseline_paths=eff_baseline)
        else:
            file_state = _cache_get_file_state(cache_key)
            if file_state is None:
                file_state = classify_pr_files_from_diff_or_rest(
                    norm_repo,
                    pr_num,
                    head_sha=eff_head,
                    expected_base_ref=cur_live_base,
                    changed_files=cur_changed_files,
                    diff_text=diff_text,
                    baseline_paths=eff_baseline,
                    gh_text_fn=gh_text_fn,
                )
        if file_state in _CACHEABLE_FILE_STATES:
            _cache_put_file_state(cache_key, file_state)

    guard_state = fetch_and_classify_surface_guard(
        norm_repo,
        eff_head,
        file_state=file_state,
        rollup=rollup,
        check_runs=check_runs,
        check_runs_complete=check_runs_complete,
        guard_name=eff_guard,
        gh_text_fn=gh_text_fn,
    )
    verdict = resolve_surface_verdict(file_state, guard_state)
    if enforce_orch_parity:
        verdict = apply_orch_parity_gate(norm_repo, verdict)
    return (verdict, guard_state, file_state)


def row_surface_blocked(row: dict, *, fallback_repo: str = "") -> bool:
    """Return True iff row must be blocked from landing under Option A+."""
    active = parse_active_repos()
    if not active:
        return False
    raw_repo = (row.get("repo") if isinstance(row, dict) else None) or fallback_repo
    try:
        norm = normalize_repo(raw_repo)
    except ConfigError:
        return True
    if norm not in active:
        return False
    verdict = row.get("surface_verdict") if isinstance(row, dict) else None
    return not verdict_allows_land(verdict)


# ── Mutating Controllers Only: ensure-auto-disabled & Atomic park-write ───────────────────────────


def ensure_auto_disabled(
    repo: str,
    pr: int,
    *,
    gh_text_fn: Optional[GhTextFn] = None,
) -> None:
    norm_repo = normalize_repo(repo)
    pr_num = _valid_pos_int(int(pr)) if str(pr).isdigit() else None
    if pr_num is None:
        raise ConfigError(f"PR number must be positive integer, got {pr!r}")

    def _read_amr() -> object:
        raw = _call_gh(
            ["pr", "view", str(pr_num), "--repo", norm_repo, "--json", "autoMergeRequest"],
            gh_text_fn,
        )
        data = json.loads(raw)
        if not isinstance(data, dict) or "autoMergeRequest" not in data:
            raise RuntimeError("autoMergeRequest missing from gh pr view response")
        return data["autoMergeRequest"]

    if _read_amr() is None:
        return
    _call_gh(["pr", "merge", str(pr_num), "--repo", norm_repo, "--disable-auto"], gh_text_fn)
    if _read_amr() is not None:
        raise RuntimeError(f"autoMergeRequest remained non-null on {norm_repo}#{pr_num}")


def _write_exact(path: str, data: bytes) -> None:
    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags, 0o644)
    try:
        view = memoryview(data)
        total = 0
        while total < len(view):
            written = os.write(fd, view[total:])
            if written <= 0:
                raise OSError(f"short write to {path}")
            total += written
    finally:
        os.close(fd)


def _snapshot_file(path: str) -> tuple[str, bytes, int]:
    try:
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode):
            return ("other", b"", 0o644)
        with open(path, "rb") as fh:
            return ("reg", fh.read(), stat.S_IMODE(st.st_mode))
    except FileNotFoundError:
        return ("missing", b"", 0o644)


def _restore_snapshot(snaps: Sequence[tuple[str, str, bytes, int]]) -> None:
    for path, kind, content, mode in snaps:
        if kind == "reg":
            try:
                _write_exact(path, content)
                os.chmod(path, mode)
            except OSError:
                pass
        elif kind == "missing":
            try:
                os.unlink(path)
            except OSError:
                pass


def park_write(
    state_dir: str,
    pr: int,
    head: str,
    reason: str,
    *,
    origin: str,
    preserve_human: bool = False,
    preserve_existing_reason: bool = False,
) -> None:
    """Atomically write parkreason/parkorigin/parked under per-PR fcntl.flock with rollback."""
    if not isinstance(state_dir, str) or not state_dir.strip():
        raise ConfigError("state_dir must be non-empty")
    pr_str = str(pr).strip()
    if not pr_str.isdigit() or int(pr_str) <= 0:
        raise ConfigError(f"PR number must be positive numeric, got {pr!r}")
    pr_num = int(pr_str)
    if not isinstance(reason, str) or not reason.strip():
        raise ConfigError("reason must be non-empty")
    if origin not in ("human", "harness"):
        raise ConfigError(f"origin must be 'human' or 'harness', got {origin!r}")
    if not isinstance(head, str):
        raise ConfigError("head must be a string")
    if origin == "human":
        if not _HEX40_RE.fullmatch(head):
            raise ConfigError(f"human park head must be exact 40-char lowercase hex, got {head!r}")
    else:
        if not head or any(ch.isspace() for ch in head):
            raise ConfigError(f"harness park head must be non-empty non-whitespace, got {head!r}")

    os.makedirs(state_dir, exist_ok=True)
    lock_path = os.path.join(state_dir, f".park-{pr_num}.lock")
    reason_path = os.path.join(state_dir, f"parkreason-{pr_num}")
    origin_path = os.path.join(state_dir, f"parkorigin-{pr_num}")
    parked_path = os.path.join(state_dir, f"parked-{pr_num}")

    lock_fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        s_reason = _snapshot_file(reason_path)
        s_origin = _snapshot_file(origin_path)
        s_parked = _snapshot_file(parked_path)

        cur_parked = (
            s_parked[1].decode("utf-8", errors="replace").strip()
            if s_parked[0] == "reg"
            else ""
        )
        cur_origin = (
            s_origin[1].decode("utf-8", errors="replace").strip()
            if s_origin[0] == "reg"
            else ""
        )
        origin_parts = cur_origin.split()
        cur_origin_is_harness = len(origin_parts) == 2 and origin_parts[1] == "harness"
        if preserve_human and cur_parked == head and cur_origin == f"{head} human":
            return

        snaps = (
            (reason_path, s_reason[0], s_reason[1], s_reason[2]),
            (origin_path, s_origin[0], s_origin[1], s_origin[2]),
            (parked_path, s_parked[0], s_parked[1], s_parked[2]),
        )
        try:
            if preserve_existing_reason and s_reason[0] == "reg" and len(s_reason[1]) > 0 and not cur_origin_is_harness:
                _write_exact(parked_path, f"{head}\n".encode("utf-8"))
            else:
                _write_exact(reason_path, f"{reason}\n".encode("utf-8"))
                _write_exact(origin_path, f"{head} {origin}\n".encode("utf-8"))
                _write_exact(parked_path, f"{head}\n".encode("utf-8"))
        except BaseException:
            _restore_snapshot(snaps)
            raise
    finally:
        os.close(lock_fd)


# ── CLI Entry Point ───────────────────────────────────────────────────────────────────────────────


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(prog="surface_policy.py")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_act = sub.add_parser("is-active")
    p_act.add_argument("--repo", required=True)

    p_eval = sub.add_parser("evaluate")
    p_eval.add_argument("--require-pass", action="store_true")
    p_eval.add_argument("--repo", required=True)
    p_eval.add_argument("--pr", required=True, type=int)
    p_eval.add_argument("--head-sha", default=None)
    p_eval.add_argument("--expected-base-ref", default=None)
    p_eval.add_argument("--enforce-orch-parity", action="store_true")

    p_mg = sub.add_parser("matches-guard")
    p_mg.add_argument("--name", required=True)

    sub.add_parser("resolve-park-state-dir")

    p_dis = sub.add_parser("ensure-auto-disabled")
    p_dis.add_argument("--repo", required=True)
    p_dis.add_argument("--pr", required=True, type=int)

    p_pw = sub.add_parser("park-write")
    p_pw.add_argument("--state-dir", required=True)
    p_pw.add_argument("--pr", required=True)
    p_pw.add_argument("--head", required=True)
    p_pw.add_argument("--reason", required=True)
    p_pw.add_argument("--origin", required=True, choices=("human", "harness"))
    p_pw.add_argument("--preserve-human", action="store_true")
    p_pw.add_argument("--preserve-existing-reason", action="store_true")

    args = parser.parse_args(argv)

    try:
        if args.cmd == "is-active":
            if is_active_repo(args.repo):
                print("ACTIVE")
                return 0
            print("INACTIVE")
            return CLI_EXIT_NO

        if args.cmd == "evaluate":
            verdict, _g, _f = evaluate_surface_policy(
                args.repo,
                args.pr,
                head_sha=args.head_sha,
                expected_base_ref=args.expected_base_ref,
                enforce_orch_parity=args.enforce_orch_parity,
            )
            print(verdict)
            if args.require_pass:
                return 0 if verdict_allows_land(verdict) else 1
            return 0

        if args.cmd == "matches-guard":
            if matches_guard_name(args.name):
                print("MATCH")
                return 0
            print("NOMATCH")
            return CLI_EXIT_NO

        if args.cmd == "resolve-park-state-dir":
            d = resolve_writable_park_state_dir()
            if not d:
                return 1
            print(d)
            return 0

        if args.cmd == "ensure-auto-disabled":
            ensure_auto_disabled(args.repo, args.pr)
            return 0

        if args.cmd == "park-write":
            park_write(
                args.state_dir,
                args.pr,
                args.head,
                args.reason,
                origin=args.origin,
                preserve_human=args.preserve_human,
                preserve_existing_reason=args.preserve_existing_reason,
            )
            return 0

    except ConfigError as exc:
        print(f"surface_policy: CONFIG ERROR: {exc}", file=sys.stderr)
        return 2
    except Exception as exc:
        print(f"surface_policy: ERROR: {exc}", file=sys.stderr)
        return 1

    return 2


if __name__ == "__main__":
    sys.exit(main())
