#!/bin/bash
# check-heredoc-backticks.sh — #4838: AST guard for live backticks in unquoted heredocs.
#
# Replaces the fragile AWK bash-lexer approach with the real mvdan/shfmt parser
# (`--to-json -ln bash`, digest-pinned official image, same zero-new-deps docker
# pattern as scripts/check-bash32-parse.sh and scripts/check-workflow-actionlint.sh).
#
# Architecture (single container invocation, 3 stages):
#   1. Startup canary (fail-closed exit 2): verifies positive unquoted heredoc
#      with backtick triggers hdoc.awk and quoted heredoc with backtick does not.
#   2. Stage A (parse all targets): `shfmt -l -ln bash` parses every target in Go;
#      file:line:col stderr errors become `parse-error` findings (unexpected stderr
#      or non-parse failure exits 2).
#   3. Sound pre-filter + Stage B (N-way POSIX worker pool): only unparsed-error-free
#      files matching `(?<!<)<<(?!<)-?[ \t]*(?!['"]|\$['"]|\\[^\r\n])` followed later
#      by a backtick are inspected (sorted largest-first for LPT scheduling). Workers
#      pipe `shfmt --to-json -ln bash` directly to `grep -Fq '"Backquotes": true'`
#      and then `hdoc.awk` — zero multi-tens-of-MB JSON leaves the container unless
#      the file actually contains a backtick inside an Hdoc AST node.
#   4. Stage C: emits JSON only for Stage B hit files and walks the full AST in
#      Python 3 stdlib to check `Redirect.Word` quoting and collect exact
#      `(file, opener_line, backtick_line, col)` findings.
#   5. Parse-error fallback (fail-closed): files that Stage A reported as
#      `parse-error` are NOT skipped — a conservative line-based unquoted-heredoc
#      scanner still inspects them and emits `unquoted-heredoc-backtick` findings,
#      so a baselined `parse-error` cannot hide a bare backtick added elsewhere
#      in the file (e.g., `fix-one.sh:1253` below its baselined L1035 error).
#
# Opt-out: `# verified: <non-empty reason>` on the heredoc opener line (trailing
# comment) or immediately above the opener line. Bare `# verified:` or comments
# inside the heredoc body do NOT exempt.
#
# Seams:
#   SHFMT_BIN=<path>                     run local shfmt binary (no docker)
#   SHFMT_IMAGE=<ref>                    override digest-pinned image
#   CHECK_HEREDOC_BACKTICKS_ROOT=<dir>   resolve repo-relative paths against <dir>
#   CHECK_HEREDOC_BACKTICKS_BASELINE=<p> override baseline TSV (disabled by default
#                                        when explicit FILE... args are passed)
#
# Exit: 0 = clean (or exact baseline match); 1 = findings / parse-error / baseline
#       drift / malformed baseline; 2 = cannot measure (missing tool, canary failed,
#       empty target list, broken MUST_DERIVE, unreadable explicit arg).
set -uo pipefail

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="${CHECK_HEREDOC_BACKTICKS_ROOT:-$(cd "$SELF_DIR/.." && pwd)}"
IMAGE="${SHFMT_IMAGE:-mvdan/shfmt@sha256:101447230da2975c23fb57e8d047836af6e05b6cb31bd4adf0112aa0a617ea6f}"
MUST_DERIVE=(bin/harness scripts/gh-shim/gh scripts/harness-up scripts/harness-down
             scripts/harness-status scripts/orchestrator-harness/gh-rest/gh
             scripts/orchestrator-harness/gh-limit/gh sync sync-all)

die() { printf '❌ check-heredoc-backticks: %s\n' "$*" >&2; exit 2; }

command -v python3 >/dev/null 2>&1 || die "python3 is required for the AST walker"

# ── Derive suffixless sh/bash tracked entry points (mirrors check-bash32-parse.sh) ──
derive_suffixless() {
  local rel first nb tok base
  while IFS= read -r rel; do
    case "$rel" in
      *.sh|*.bash) continue ;;
      tests/fixtures/*) continue ;;
    esac
    first=""
    IFS= read -r first <"$ROOT/$rel" 2>/dev/null || :
    case "$first" in '#!'*) : ;; *) continue ;; esac
    nb="${first:2}"
    # Word splitting IS the shebang tokeniser (SC2086 intended).
    # shellcheck disable=SC2086
    set -- $nb
    [ "$#" -gt 0 ] || continue
    [ "${1##*/}" = env ] && shift
    tok=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -*) shift ;;
        *) tok="$1"; break ;;
      esac
    done
    base="${tok##*/}"
    case "$base" in
      bash|sh) printf '%s\n' "$rel" ;;
    esac
  done < <(git -C "$ROOT" ls-files 2>/dev/null | LC_ALL=C sort)
}

# ── Build target list & baseline mode ────────────────────────────────────────────────
EXPLICIT=0
TARGETS=()
if [ "$#" -gt 0 ]; then
  EXPLICIT=1
  for f in "$@"; do
    case "$f" in /*) abs="$f" ;; *) abs="$ROOT/$f" ;; esac
    [ -f "$abs" ] && [ -r "$abs" ] || die "explicit file '$f' does not exist or is not readable"
    TARGETS+=("$abs")
  done
else
  command -v git >/dev/null 2>&1 || die "git is required to enumerate tracked shell files"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    case "$rel" in tests/fixtures/*) continue ;; esac
    TARGETS+=("$ROOT/$rel")
  done < <(git -C "$ROOT" ls-files '*.sh' '*.bash' 2>/dev/null | LC_ALL=C sort)
  [ "${#TARGETS[@]}" -gt 0 ] || die "git ls-files returned no *.sh/*.bash under $ROOT"

  suffixless="$(derive_suffixless)"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    TARGETS+=("$ROOT/$rel")
  done <<< "$suffixless"
  for rel in "${MUST_DERIVE[@]}"; do
    git -C "$ROOT" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1 || continue
    case "
$suffixless
" in *"
$rel
"*) : ;; *) die "derived suffixless-shell population does not cover tracked '$rel' — refusing silent shrink" ;; esac
  done
fi
[ "${#TARGETS[@]}" -gt 0 ] || die "no files to check — an empty population must not read as a pass"

# Baseline applies by default only in full-repo mode; explicit FILE... args opt in via env var.
BASELINE=""
if [ -n "${CHECK_HEREDOC_BACKTICKS_BASELINE+x}" ]; then
  BASELINE="$CHECK_HEREDOC_BACKTICKS_BASELINE"
elif [ "$EXPLICIT" -eq 0 ]; then
  BASELINE="$ROOT/scripts/heredoc-backticks-baseline.tsv"
fi

# ── Select backend: SHFMT_BIN seam or digest-pinned Docker image ────────────────────
USE_DOCKER=1
if [ -n "${SHFMT_BIN:-}" ]; then
  [ -x "$SHFMT_BIN" ] || die "SHFMT_BIN='$SHFMT_BIN' is not executable — refusing fallback"
  USE_DOCKER=0
else
  command -v docker >/dev/null 2>&1 || die "docker is required (runs $IMAGE) — or supply SHFMT_BIN=<path>"
  for f in "${TARGETS[@]}"; do
    case "$f" in "$ROOT"/*) : ;; *) die "'$f' is outside $ROOT and cannot be mounted into docker — point CHECK_HEREDOC_BACKTICKS_ROOT at its tree or set SHFMT_BIN" ;; esac
  done
fi

REL_TARGETS=()
for f in "${TARGETS[@]}"; do
  case "$f" in
    "$ROOT"/*) REL_TARGETS+=("${f#"$ROOT"/}") ;;
    *) REL_TARGETS+=("$f") ;;
  esac
done

# ── Orchestrate canary + Stage A + pre-filter + Stage B + Stage C + baseline ────────
exec python3 - "$ROOT" "$IMAGE" "$USE_DOCKER" "${SHFMT_BIN:-}" "$BASELINE" "${REL_TARGETS[@]}" <<'PY'
import json
import os
import re
import subprocess
import sys
import tempfile

root, image, use_docker_s, shfmt_bin, baseline_path = sys.argv[1:6]
rel_targets = sys.argv[6:]
use_docker = use_docker_s == "1"

UNQUOTED_HDOC_RE = re.compile(rb"(?<!<)<<(?!<)-?[ \t]*(?!['\"]|\$['\"]|\\[^\r\n])")
PARSE_ERR_RE = re.compile(r"^(.+?):([0-9]+):([0-9]+): ")
VERIFIED_INLINE_RE = re.compile(r"(?:^|[ \t])#[ \t]*verified:[ \t]*\S")
VERIFIED_ABOVE_RE = re.compile(r"^[ \t]*#[ \t]*verified:[ \t]*\S")
ISSUE_REF_RE = re.compile(r"#[0-9]+")
VALID_RULES = {"unquoted-heredoc-backtick", "parse-error"}

# Shared POSIX sh pipeline run either inside ONE docker container or locally via SHFMT_BIN.
PIPELINE_SH = r'''
set -u
cd "$1" || exit 2
SHFMT="$2"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/hdoc-bt.XXXXXX")" || exit 2
trap 'rm -rf "$TMPD"' EXIT

cat > "$TMPD/hdoc.awk" <<'AWKEOF'
!in_h && /^\t*"Hdoc": \{$/ { match($0, /^\t*/); ind = substr($0, 1, RLENGTH); in_h = 1; next }
in_h {
  if (index($0, "\"Backquotes\": true") > 0) { found = 1; exit 0 }
  if (substr($0, 1, length(ind) + 1) == ind "}") { in_h = 0 }
}
END { exit (found ? 0 : 1) }
AWKEOF

# 1. Startup canary (fail-closed exit 2)
printf 'cat <<EOF\n`id`\nEOF\n' | "$SHFMT" --to-json -ln bash > "$TMPD/cpos.json" 2>"$TMPD/c.err" || {
  printf 'CANARY_POS_FAILED: %s\n' "$(head -n 1 "$TMPD/c.err")" >&2
  exit 2
}
grep -Fq '"Backquotes": true' "$TMPD/cpos.json" || {
  echo "CANARY_MISSING_BACKQUOTES" >&2
  exit 2
}
awk -f "$TMPD/hdoc.awk" "$TMPD/cpos.json" || {
  echo "CANARY_POS_HDOC_AWK_FAILED" >&2
  exit 2
}
printf "cat <<'EOF'\n\`id\`\nEOF\n" | "$SHFMT" --to-json -ln bash > "$TMPD/cneg.json" 2>"$TMPD/c.err" || {
  printf 'CANARY_NEG_FAILED: %s\n' "$(head -n 1 "$TMPD/c.err")" >&2
  exit 2
}
if awk -f "$TMPD/hdoc.awk" "$TMPD/cneg.json"; then
  echo "CANARY_NEG_HDOC_AWK_FIRED" >&2
  exit 2
fi

# Read target list and pre-filtered candidate list (already size-sorted desc) from stdin.
: > "$TMPD/targets.txt"
: > "$TMPD/cands.txt"
while IFS= read -r line; do
  case "$line" in
    T:*) printf '%s\n' "${line#T:}" >> "$TMPD/targets.txt" ;;
    C:*) printf '%s\n' "${line#C:}" >> "$TMPD/cands.txt" ;;
  esac
done

# 2. Stage A: parse ALL targets via shfmt -l -ln bash
: > "$TMPD/parse_errs.txt"
if [ -s "$TMPD/targets.txt" ]; then
  tr '\n' '\0' < "$TMPD/targets.txt" | xargs -0 "$SHFMT" -l -ln bash >/dev/null 2>"$TMPD/parse_errs.txt"
  xrc=$?
  case "$xrc" in
    0|1|123) : ;;
    *)
      printf 'STAGE_A_XARGS_FAILED rc=%s: %s\n' "$xrc" "$(head -n 1 "$TMPD/parse_errs.txt")" >&2
      exit 2 ;;
  esac
fi

: > "$TMPD/err_files.txt"
while IFS= read -r eline; do
  [ -n "$eline" ] || continue
  printf 'ERR\t%s\n' "$eline"
  ef="${eline%%:*}"
  printf '%s\n' "$ef" >> "$TMPD/err_files.txt"
done < "$TMPD/parse_errs.txt"

# 3. Stage B: parallel POSIX worker pool over pre-filtered candidates minus parse-error files
N="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 4)"
case "$N" in ''|*[!0-9]*) N=4 ;; esac
[ "$N" -gt 1 ] || N=4
i=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  if [ -s "$TMPD/err_files.txt" ] && grep -Fxq "$f" "$TMPD/err_files.txt"; then
    continue
  fi
  w=$((i % N))
  printf '%s\n' "$f" >> "$TMPD/list.$w"
  i=$((i + 1))
done < "$TMPD/cands.txt"

pids=""
w=0
while [ "$w" -lt "$N" ]; do
  if [ -f "$TMPD/list.$w" ]; then
    (
      : > "$TMPD/be.$w"
      while IFS= read -r f; do
        if "$SHFMT" --to-json -ln bash < "$f" 2>>"$TMPD/be.$w" | grep -Fq '"Backquotes": true'; then
          if "$SHFMT" --to-json -ln bash < "$f" 2>>"$TMPD/be.$w" | awk -f "$TMPD/hdoc.awk"; then
            printf '%s\n' "$f" >> "$TMPD/hits.$w"
          fi
        fi
      done < "$TMPD/list.$w"
      if [ -s "$TMPD/be.$w" ]; then
        printf 'STAGE_B_STDERR: %s\n' "$(head -n 1 "$TMPD/be.$w")" >&2
        exit 2
      fi
    ) &
    pids="$pids $!"
  fi
  w=$((w + 1))
done
wrc=0
for pid in $pids; do
  wait "$pid" || wrc=2
done
[ "$wrc" -eq 0 ] || exit "$wrc"

# 4. Stage C: emit JSON ONLY for Stage B hit files
if ls "$TMPD"/hits.* >/dev/null 2>&1; then
  sort -u "$TMPD"/hits.* | while IFS= read -r f; do
    [ -n "$f" ] || continue
    "$SHFMT" --to-json -ln bash < "$f" > "$TMPD/out.json" 2>"$TMPD/out.err" || {
      printf 'STAGE_C_FAILED %s: %s\n' "$f" "$(head -n 1 "$TMPD/out.err")" >&2
      exit 2
    }
    sz=$(wc -c < "$TMPD/out.json" | tr -d ' ')
    printf 'JSON\t%s\t%s\n' "$f" "$sz"
    cat "$TMPD/out.json"
  done || exit 2
fi
'''


def die_py(msg: str, code: int = 2) -> None:
    print(f"❌ check-heredoc-backticks: {msg}", file=sys.stderr)
    sys.exit(code)


def prefilter_candidates(rels):
    cands = []
    for rel in rels:
        path = rel if os.path.isabs(rel) else os.path.join(root, rel)
        try:
            with open(path, "rb") as fh:
                data = fh.read()
        except OSError as exc:
            die_py(f"cannot read '{rel}': {exc}", 2)
        m = UNQUOTED_HDOC_RE.search(data)
        if m and b"`" in data[m.end():]:
            cands.append((len(data), rel))
    # Largest files first so workers do not tail-wait on a single huge script.
    cands.sort(key=lambda item: (-item[0], item[1]))
    return [rel for _, rel in cands]


def is_quoted_hdoc_word(word):
    for pt in word.get("Parts") or []:
        t = pt.get("Type")
        if t in ("SglQuoted", "DblQuoted"):
            return True
        if t == "Lit" and "\\" in (pt.get("Value") or ""):
            return True
    return False


def walk_ast(node, rel, hits, hdoc_line=None):
    if isinstance(node, dict):
        if node.get("Hdoc") is not None and node.get("Word") is not None:
            if not is_quoted_hdoc_word(node["Word"]):
                op_line = node.get("OpPos", {}).get("Line", 0)
                walk_ast(node["Hdoc"], rel, hits, op_line)
            for k, v in node.items():
                if k != "Hdoc":
                    walk_ast(v, rel, hits, hdoc_line)
            return
        if node.get("Type") == "CmdSubst" and node.get("Backquotes") is True and hdoc_line is not None:
            pos = node.get("Pos", {})
            hits.append((rel, hdoc_line, pos.get("Line", 0), pos.get("Col", 0)))
        for v in node.values():
            walk_ast(v, rel, hits, hdoc_line)
    elif isinstance(node, list):
        for item in node:
            walk_ast(item, rel, hits, hdoc_line)


HEREDOC_OP_RE = re.compile(r"(?<!<)<<(?!<)(-?)[ \t]*([^\s|&;<>#()]+)")


def _inside_matched_quotes_or_comment(line: str, pos: int) -> bool:
    """Return True iff `pos` sits inside a comment or a SAME-LINE matched quote pair (outside $(...)).

    A quote that opened on an earlier line (closing quote of a multi-line string) must NOT
    hide a heredoc opener later on the line, so unmatched leading quotes stay fail-closed.
    """
    n = len(line)
    # Find matched single/double-quoted spans on this line; ignore $(...) inside double quotes.
    # Also stop at an unquoted `#` comment introducer.
    i = 0
    matched_spans = []
    while i < n:
        ch = line[i]
        if ch == "#" and (i == 0 or line[i - 1] in " \t;|&()"):
            return pos >= i
        if ch == "\\":
            i += 2
            continue
        if ch == "'":
            end = line.find("'", i + 1)
            if end < 0:
                # Unmatched quote on this line (could be closing a multi-line literal): fail-closed, keep scanning.
                i += 1
                continue
            matched_spans.append((i, end))
            i = end + 1
            continue
        if ch == '"':
            j = i + 1
            end = -1
            comsub_ranges = []
            while j < n:
                c = line[j]
                if c == "\\":
                    j += 2
                    continue
                if c == "$" and j + 1 < n and line[j + 1] == "(":
                    # Track nested $(...) inside double quotes as live command context.
                    depth = 1
                    k = j + 2
                    while k < n and depth > 0:
                        if line[k] == "\\":
                            k += 2
                            continue
                        if line[k] == "$" and k + 1 < n and line[k + 1] == "(":
                            depth += 1
                            k += 2
                            continue
                        if line[k] == "(":
                            depth += 1
                        elif line[k] == ")":
                            depth -= 1
                        k += 1
                    comsub_ranges.append((j + 2, k - 1 if depth == 0 else k))
                    j = k
                    continue
                if c == '"':
                    end = j
                    break
                j += 1
            if end < 0:
                i += 1
                continue
            # Only treat the quote span as inert outside its $(...) command substitutions.
            cur = i
            for cs, ce in comsub_ranges:
                if cur < cs:
                    matched_spans.append((cur, cs))
                cur = ce
            if cur < end:
                matched_spans.append((cur, end))
            i = end + 1
            continue
        i += 1
    return any(s <= pos < e for s, e in matched_spans)


def _unescaped_backtick_spans(line: str):
    """Return starting 1-based column of each unescaped backtick pair (or lone unclosed backtick)."""
    cols = []
    i = 0
    n = len(line)
    while i < n:
        if line[i] == "`":
            bs = 0
            j = i - 1
            while j >= 0 and line[j] == "\\":
                bs += 1
                j -= 1
            if bs % 2 == 0:
                cols.append(i + 1)
        i += 1
    return [cols[k] for k in range(0, len(cols), 2)]


def _strip_hdoc_delim_quotes(tok: str):
    """Return (delim_text, is_quoted) matching shell word quote stripping for heredoc delimiters."""
    out = []
    quoted = False
    i = 0
    n = len(tok)
    while i < n:
        ch = tok[i]
        if ch == "\\" and i + 1 < n:
            quoted = True
            out.append(tok[i + 1])
            i += 2
        elif ch == "$" and i + 1 < n and tok[i + 1] in ("'", '"'):
            quoted = True
            q = tok[i + 1]
            i += 2
            while i < n and tok[i] != q:
                if q == "'" and tok[i] == "\\" and i + 1 < n:
                    out.append(tok[i + 1])
                    i += 2
                else:
                    out.append(tok[i])
                    i += 1
            i += 1
        elif ch in ("'", '"'):
            quoted = True
            q = ch
            i += 1
            while i < n and tok[i] != q:
                if q == '"' and tok[i] == "\\" and i + 1 < n and tok[i + 1] in ('"', "\\", "$", "`"):
                    out.append(tok[i + 1])
                    i += 2
                else:
                    out.append(tok[i])
                    i += 1
            i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out), quoted


def _odd_trailing_backslashes(s: str) -> bool:
    """True iff `s` ends in an odd run of backslashes (a bash backslash-newline continuation)."""
    n = 0
    k = len(s) - 1
    while k >= 0 and s[k] == "\\":
        n += 1
        k -= 1
    return n % 2 == 1


def scan_parse_error_fallback(rel: str):
    """Conservative heredoc scanner for files Stage A could not parse via shfmt."""
    path = rel if os.path.isabs(rel) else os.path.join(root, rel)
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            lines = fh.read().splitlines()
    except OSError as exc:
        die_py(f"cannot read parse-error file '{rel}': {exc}", 2)
    hits = []
    i = 0
    while i < len(lines):
        ln = lines[i]
        # Queue ALL heredocs opened on this line in FIFO order (e.g. `cat <<'A' <<B`).
        queue = []
        for m in HEREDOC_OP_RE.finditer(ln):
            if _inside_matched_quotes_or_comment(ln, m.start()):
                continue
            dash, raw_tok = m.group(1), m.group(2)
            delim, is_quoted = _strip_hdoc_delim_quotes(raw_tok)
            if delim:
                queue.append((i + 1, dash, delim, is_quoted))
        if queue:
            j = i + 1
            for opener_line, dash, delim, is_quoted in queue:
                while j < len(lines):
                    body = lines[j]
                    if is_quoted:
                        # Quoted delimiter: the body is literal, so backticks never execute
                        # and there is no backslash-newline continuation.
                        if (body.lstrip("\t") if dash else body) == delim:
                            j += 1
                            break
                        j += 1
                        continue
                    # Unquoted delimiter: bash removes backslash-newline inside the body, so
                    # logical lines join across trailing-backslash continuations BEFORE the
                    # terminator is compared — `body\` + `EOF` is `bodyEOF`, not the end.
                    start_j = j
                    logical = body.lstrip("\t") if dash else body
                    while _odd_trailing_backslashes(logical) and j + 1 < len(lines):
                        j += 1
                        nxt = lines[j].lstrip("\t") if dash else lines[j]
                        logical = logical[:-1] + nxt
                    if logical == delim:
                        j += 1
                        break
                    for k in range(start_j, j + 1):
                        for col in _unescaped_backtick_spans(lines[k]):
                            hits.append((rel, opener_line, k + 1, col))
                    j += 1
            i = j
            continue
        i += 1
    return hits


def is_verified_exempt(rel, opener_line):
    if opener_line < 1:
        return False
    path = rel if os.path.isabs(rel) else os.path.join(root, rel)
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            lines = fh.read().splitlines()
    except OSError:
        return False
    if opener_line <= len(lines) and VERIFIED_INLINE_RE.search(lines[opener_line - 1]):
        return True
    if opener_line >= 2 and VERIFIED_ABOVE_RE.search(lines[opener_line - 2]):
        return True
    return False


def load_baseline(path):
    if not path:
        return {}, []
    if not os.path.isfile(path):
        die_py(f"baseline file not found: {path}", 2)
    base = {}
    errors = []
    with open(path, "r", encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\n")
            if not line or line.lstrip().startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) != 4:
                errors.append(f"{path}:{lineno}: expected 4 tab-separated columns (file, rule, count, reason), got {len(parts)}")
                continue
            bf, rule, count_s, reason = parts
            if not bf or rule not in VALID_RULES:
                errors.append(f"{path}:{lineno}: invalid file or rule '{rule}'")
                continue
            if not count_s.isdigit() or int(count_s) < 1:
                errors.append(f"{path}:{lineno}: count must be a positive integer, got '{count_s}'")
                continue
            if not reason.strip() or not ISSUE_REF_RE.search(reason):
                errors.append(f"{path}:{lineno}: reason must be non-empty and cite a tracking issue (#<num>)")
                continue
            key = (bf, rule)
            if key in base:
                errors.append(f"{path}:{lineno}: duplicate baseline entry for {bf} ({rule})")
                continue
            base[key] = (int(count_s), reason)
    return base, errors


cands = prefilter_candidates(rel_targets)
stdin_payload = "".join(f"T:{r}\n" for r in rel_targets) + "".join(f"C:{r}\n" for r in cands)

if use_docker:
    cmd = [
        "docker", "run", "--rm", "-i",
        "-v", f"{root}:/repo:ro",
        "--entrypoint", "sh",
        image, "-c", PIPELINE_SH, "_", "/repo", "shfmt",
    ]
else:
    cmd = ["/bin/sh", "-c", PIPELINE_SH, "_", root, shfmt_bin]

proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
assert proc.stdin is not None and proc.stdout is not None and proc.stderr is not None
proc.stdin.write(stdin_payload.encode("utf-8"))
proc.stdin.close()

parse_errors = []
unexpected_stderr = []
raw_hits = []
json_files = 0

while True:
    hdr = proc.stdout.readline()
    if not hdr:
        break
    line = hdr.decode("utf-8", errors="replace").rstrip("\n")
    if line.startswith("ERR\t"):
        eline = line[4:]
        m = PARSE_ERR_RE.match(eline)
        if not m:
            unexpected_stderr.append(eline)
        else:
            parse_errors.append((m.group(1), int(m.group(2)), eline))
    elif line.startswith("JSON\t"):
        parts = line.split("\t", 2)
        if len(parts) != 3 or not parts[2].isdigit():
            unexpected_stderr.append(f"malformed JSON header: {line}")
            break
        _, rel, sz_s = parts
        blob = proc.stdout.read(int(sz_s))
        if len(blob) != int(sz_s):
            die_py(f"truncated JSON stream for {rel}", 2)
        json_files += 1
        obj = json.loads(blob)
        walk_ast(obj, rel, raw_hits, None)
    else:
        unexpected_stderr.append(f"unexpected pipeline output: {line}")

stderr_text = proc.stderr.read().decode("utf-8", errors="replace").strip()
rc = proc.wait()
if rc != 0:
    die_py(f"shfmt pipeline failed (rc={rc}): {stderr_text or '<no stderr>'}", 2)
if unexpected_stderr:
    die_py("unexpected shfmt output: " + "; ".join(unexpected_stderr[:3]), 2)

for rel in sorted({r for r, _, _ in parse_errors}):
    raw_hits.extend(scan_parse_error_fallback(rel))

# Deduplicate (rel, opener_line, bt_line, col) and apply `# verified: <reason>` opt-out.
findings = []
exempt_count = 0
seen_hits = set()
for rel, opener_line, bt_line, col in sorted(raw_hits):
    key = (rel, opener_line, bt_line, col)
    if key in seen_hits:
        continue
    seen_hits.add(key)
    if is_verified_exempt(rel, opener_line):
        exempt_count += 1
    else:
        findings.append((rel, "unquoted-heredoc-backtick", opener_line, f"L{opener_line} unquoted heredoc executes backtick at L{bt_line}:{col}"))

for rel, lineno, eline in sorted(parse_errors):
    findings.append((rel, "parse-error", lineno, eline))

# Aggregate actual counts per (file, rule)
actual_counts = {}
details = {}
for rel, rule, lineno, msg in findings:
    key = (rel, rule)
    actual_counts[key] = actual_counts.get(key, 0) + 1
    details.setdefault(key, []).append(msg)

baseline, base_errs = load_baseline(baseline_path)
if base_errs:
    for e in base_errs:
        print(f"❌ baseline: {e}", file=sys.stderr)
    sys.exit(1)

if not baseline_path:
    if findings:
        for rel, rule, _, msg in findings:
            print(f"❌ {rule}: {msg}", file=sys.stderr)
        print(f"❌ heredoc-backticks: {len(findings)} finding(s) across {len(rel_targets)} file(s)", file=sys.stderr)
        sys.exit(1)
    print(f"✅ heredoc-backticks: {len(rel_targets)} file(s) clean (cands={len(cands)}, json={json_files}, exempt={exempt_count})")
    sys.exit(0)

regressions = []
stale = []
baselined_ok = 0
for key in sorted(set(actual_counts) | set(baseline)):
    act = actual_counts.get(key, 0)
    exp, reason = baseline.get(key, (0, ""))
    if act > exp:
        regressions.append((key, act, exp, details.get(key, [])))
    elif act < exp:
        stale.append((key, act, exp, reason))
    else:
        baselined_ok += act

if regressions or stale:
    for (rel, rule), act, exp, msgs in regressions:
        print(f"❌ {rule}: {rel} has {act} finding(s) (baseline={exp})", file=sys.stderr)
        for m in msgs:
            print(f"     {m}", file=sys.stderr)
    for (rel, rule), act, exp, reason in stale:
        print(f"❌ stale baseline: {rel} ({rule}) has {act} finding(s), baseline expects {exp} — shrink/remove entry ({reason})", file=sys.stderr)
    print(f"❌ heredoc-backticks: {len(regressions)} regression(s), {len(stale)} stale baseline entr(y/ies) across {len(rel_targets)} file(s)", file=sys.stderr)
    sys.exit(1)

print(
    f"✅ heredoc-backticks: {len(rel_targets)} file(s) checked "
    f"(cands={len(cands)}, json={json_files}, baselined={baselined_ok}, exempt={exempt_count})"
)
PY
