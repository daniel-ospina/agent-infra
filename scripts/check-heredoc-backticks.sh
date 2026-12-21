#!/bin/bash
# check-heredoc-backticks.sh — #4838: AST guard for live backticks in unquoted heredocs.
#
# Replaces the fragile AWK bash-lexer approach with the real mvdan/shfmt parser
# (`--to-json -ln bash`, digest-pinned official image, same zero-new-deps docker
# pattern as scripts/check-bash32-parse.sh and scripts/check-workflow-actionlint.sh).
#
# Architecture (single container invocation, 3 stages):
#   1. Startup canary (fail-closed exit 2): verifies shfmt emits `Hdoc` and
#      `Backquotes: true` for an unquoted heredoc with a backtick, and emits
#      `Hdoc` + `SglQuoted` for a single-quoted heredoc delimiter.
#   2. Stage A (parse all targets): `shfmt -l -ln bash` parses every target in Go;
#      file:line:col stderr errors become `parse-error` findings (unexpected stderr
#      or non-parse failure exits 2).
#   3. Sound pre-filter + Stage B (N-way POSIX worker pool): only parse-error-free
#      files matching `(?<!<)<<(?!<)-?[ \t]*(?!['"]|\$['"]|\\[^\r\n])` followed later
#      by a backtick are inspected (sorted largest-first). Workers stream
#      `shfmt --to-json -ln bash` through a fail-closed POSIX awk filter that
#      retains only `"Redirs": [...]` blocks containing `"Hdoc": {` (exiting 2 if
#      `"Hdoc": {` ever appears outside `"Redirs": [` or a block is unclosed, and
#      checking `shfmt`'s exit status explicitly via a status file). This cuts
#      full-repo serialized JSON from ~1.27 GB to ~11.5 MB (~110x) before Stage C.
#   4. Stage C: emits the compact Hdoc-only JSON arrays for Stage B hit files and walks the AST in
#      Python 3 stdlib: universal AST-vs-POSIX heredoc terminator verifier (normalizing
#      line continuations and CRLF on the delimiter; checking `<<-` tab stripping and
#      preceding odd trailing backslashes), `CmdSubst` backquote detection, and
#      `SglQuoted`-under-`in_dquote` unescaped-backtick detection (unquoted heredoc
#      bodies start in double-quote/expansion context, `$(...)` resets it, and
#      `DblQuoted`, `ArithmExp`, `ArithmCmd`, `CStyleLoop`, and `Index`/`Slice`
#      arithmetic slots on `ParamExp`/`Assign`/`ArrayElem` re-enter it). Emits
#      exact `(file, opener_line, backtick_line, col)`.
#   5. Parse-error immutability lock (zero regex fallback): any file that Stage A
#      reports as `parse-error` cannot be AST-scanned. Grandfathered entries in
#      `heredoc-backticks-baseline.tsv` MUST pin `sha256:<64hex>` of the exact
#      file bytes (bare integer counts are rejected). Modifying a locked
#      `parse-error` file fails rc=1 until its parse error is fixed, making it
#      impossible to add an unscanned heredoc backtick behind a baselined error.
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
import hashlib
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
ODD_BS_RE = re.compile(rb"(?<!\\)(?:\\\\)*\\$")
UNESCAPED_BT_RE = re.compile(r"(?<!\\)(?:\\\\)*`")
PARSE_ERR_RE = re.compile(r"^(.+?):([0-9]+):([0-9]+): ")
VERIFIED_INLINE_RE = re.compile(r"(?:^|[ \t])#[ \t]*verified:[ \t]*\S")
VERIFIED_ABOVE_RE = re.compile(r"^[ \t]*#[ \t]*verified:[ \t]*\S")
ISSUE_REF_RE = re.compile(r"#[0-9]+")
SHA256_LOCK_RE = re.compile(r"^sha256:([0-9a-f]{64})$")
VALID_RULES = {"unquoted-heredoc-backtick", "parse-error"}

# Shared POSIX sh pipeline run either inside ONE docker container or locally via SHFMT_BIN.
PIPELINE_SH = r'''
set -u
cd "$1" || exit 2
SHFMT="$2"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/hdoc-bt.XXXXXX")" || exit 2
trap 'rm -rf "$TMPD"' EXIT

# Streaming extractor: keep only tab-indented "Redirs": [...] blocks that contain
# an "Hdoc": { node (#4898). Fails closed (exit 3 -> 2) if "Hdoc": { ever appears
# outside "Redirs": [ or if a "Redirs": [ block is unclosed.
cat > "$TMPD/hdoc.awk" <<'AWKEOF'
BEGIN { FS = "\001"; in_r = 0; has_h = 0; n = 0; emitted = 0 }
!in_r {
  if (/^\t+"Redirs": \[$/) {
    ind = substr($0, 1, index($0, "\"") - 1)
    end1 = ind "]"; end2 = ind "],"
    in_r = 1; has_h = 0; n = 1; lines[1] = "["
    next
  }
  if (/^\t+"Hdoc": \{$/) {
    print "HDOC_OUTSIDE_REDIRS" > "/dev/stderr"
    exit 3
  }
  next
}
{
  if (!has_h && /^\t+"Hdoc": \{$/) has_h = 1
  if ($0 == end1 || $0 == end2) {
    lines[++n] = "]"
    if (has_h) {
      if (emitted) printf ",\n"
      else printf "[\n"
      for (k = 1; k <= n; k++) print lines[k]
      emitted = 1
    }
    in_r = 0; has_h = 0; n = 0
    next
  }
  lines[++n] = $0
}
END {
  if (in_r) {
    print "UNCLOSED_REDIRS_BLOCK" > "/dev/stderr"
    exit 3
  }
  if (emitted) print "]"
}
AWKEOF

# 1. Startup canary (fail-closed exit 2 — verifies both shfmt JSON and hdoc.awk extractor)
printf 'cat <<EOF\n`id`\nEOF\n' | "$SHFMT" --to-json -ln bash > "$TMPD/cpos.raw" 2>"$TMPD/c.err" || {
  printf 'CANARY_POS_FAILED: %s\n' "$(head -n 1 "$TMPD/c.err")" >&2
  exit 2
}
LC_ALL=C awk -f "$TMPD/hdoc.awk" "$TMPD/cpos.raw" > "$TMPD/cpos.json" 2>>"$TMPD/c.err" || {
  printf 'CANARY_POS_AWK_FAILED: %s\n' "$(head -n 1 "$TMPD/c.err")" >&2
  exit 2
}
grep -Fq '"Backquotes": true' "$TMPD/cpos.json" || {
  echo "CANARY_MISSING_BACKQUOTES" >&2
  exit 2
}
grep -Fq '"Hdoc": {' "$TMPD/cpos.json" || {
  echo "CANARY_MISSING_HDOC" >&2
  exit 2
}
printf "cat <<'EOF'\n\`id\`\nEOF\n" | "$SHFMT" --to-json -ln bash > "$TMPD/cneg.raw" 2>"$TMPD/c.err" || {
  printf 'CANARY_NEG_FAILED: %s\n' "$(head -n 1 "$TMPD/c.err")" >&2
  exit 2
}
LC_ALL=C awk -f "$TMPD/hdoc.awk" "$TMPD/cneg.raw" > "$TMPD/cneg.json" 2>>"$TMPD/c.err" || {
  printf 'CANARY_NEG_AWK_FAILED: %s\n' "$(head -n 1 "$TMPD/c.err")" >&2
  exit 2
}
grep -Fq '"Hdoc": {' "$TMPD/cneg.json" && grep -Fq '"SglQuoted"' "$TMPD/cneg.json" || {
  echo "CANARY_NEG_MISSING_FIELDS" >&2
  exit 2
}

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
      idx=0
      while IFS= read -r f; do
        idx=$((idx + 1))
        outf="$TMPD/j.$w.$idx.json"
        : > "$TMPD/rc.$w"
        (
          "$SHFMT" --to-json -ln bash < "$f" 2>>"$TMPD/be.$w"
          printf '%s\n' "$?" > "$TMPD/rc.$w"
        ) | LC_ALL=C awk -f "$TMPD/hdoc.awk" > "$outf" 2>>"$TMPD/be.$w"
        arc=$?
        src="$(cat "$TMPD/rc.$w")"
        if [ "$src" != "0" ]; then
          printf 'STAGE_B_SHFMT_FAILED %s (rc=%s)\n' "$f" "${src:-missing}" >&2
          exit 2
        fi
        if [ "$arc" -ne 0 ]; then
          printf 'STAGE_B_AWK_FAILED %s (rc=%s): %s\n' "$f" "$arc" "$(head -n 1 "$TMPD/be.$w")" >&2
          exit 2
        fi
        if [ -s "$outf" ]; then
          printf '%s\t%s\n' "$f" "$outf" >> "$TMPD/hits.$w"
        else
          rm -f "$outf"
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

# 4. Stage C: emit ALREADY-parsed JSON files containing Hdoc nodes (single shfmt pass per candidate)
if ls "$TMPD"/hits.* >/dev/null 2>&1; then
  sort -u "$TMPD"/hits.* | while IFS="$(printf '\t')" read -r f outf; do
    [ -n "$f" ] || continue
    sz=$(wc -c < "$outf" | tr -d ' ')
    printf 'JSON\t%s\t%s\n' "$f" "$sz"
    cat "$outf"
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


def walk_ast(node, rel, raw_data, raw_lines, hits, desyncs, hdoc_line=None, in_dquote=False):
    if isinstance(node, dict):
        if node.get("Hdoc") is not None and node.get("Word") is not None:
            if not is_quoted_hdoc_word(node["Word"]):
                op = node.get("Op")
                op_line = node.get("OpPos", {}).get("Line", 0)
                w_end_line = node["Word"].get("End", {}).get("Line", op_line)
                end_line = node["Hdoc"].get("End", {}).get("Line", 0)
                w_pos = node["Word"].get("Pos", {}).get("Offset", -1)
                w_end = node["Word"].get("End", {}).get("Offset", -1)
                if op not in ("<<", "<<-") or not (0 <= w_pos < w_end <= len(raw_data)) or not (1 <= end_line <= len(raw_lines)):
                    desyncs.append((rel, op_line, end_line, f"L{op_line} unverifiable heredoc AST bounds (op={op!r}, end_line={end_line})"))
                else:
                    delim = raw_data[w_pos:w_end].replace(b"\\\r\n", b"").replace(b"\\\n", b"").rstrip(b"\r")
                    raw_end = raw_lines[end_line - 1]
                    is_tab = op == "<<-"
                    matched = (raw_end.lstrip(b"\t") == delim) if is_tab else (raw_end == delim)
                    prev_odd = (end_line - 1 > w_end_line) and bool(ODD_BS_RE.search(raw_lines[end_line - 2]))
                    if not matched or prev_odd:
                        desyncs.append((rel, op_line, end_line, f"L{op_line} unquoted {op} heredoc closed by shfmt at L{end_line} where bash keeps it open"))
                walk_ast(node["Hdoc"], rel, raw_data, raw_lines, hits, desyncs, op_line, True)
            for k, v in node.items():
                if k != "Hdoc":
                    walk_ast(v, rel, raw_data, raw_lines, hits, desyncs, hdoc_line, in_dquote)
            return
        ntype = node.get("Type")
        if ntype == "CmdSubst":
            if node.get("Backquotes") is True and hdoc_line is not None:
                pos = node.get("Pos", {})
                hits.append((rel, hdoc_line, pos.get("Line", 0), pos.get("Col", 0)))
            for v in node.values():
                walk_ast(v, rel, raw_data, raw_lines, hits, desyncs, hdoc_line, False)
            return
        if ntype in ("DblQuoted", "ArithmExp", "ArithmCmd", "CStyleLoop"):
            for v in node.values():
                walk_ast(v, rel, raw_data, raw_lines, hits, desyncs, hdoc_line, True)
            return
        if ntype == "SglQuoted":
            if hdoc_line is not None and in_dquote:
                val = node.get("Value") or ""
                m = UNESCAPED_BT_RE.search(val)
                if m:
                    pos = node.get("Pos", {})
                    prefix = val[:m.end() - 1]
                    nl_count = prefix.count("\n")
                    bt_line = pos.get("Line", 0) + nl_count
                    if nl_count == 0:
                        lead = 2 if node.get("Dollar") else 1
                        bt_col = pos.get("Col", 0) + lead + len(prefix)
                    else:
                        bt_col = len(prefix.rsplit("\n", 1)[1]) + 1
                    hits.append((rel, hdoc_line, bt_line, bt_col))
            return
        for k, v in node.items():
            walk_ast(v, rel, raw_data, raw_lines, hits, desyncs, hdoc_line, True if k in ("Index", "Slice") else in_dquote)
    elif isinstance(node, list):
        for item in node:
            walk_ast(item, rel, raw_data, raw_lines, hits, desyncs, hdoc_line, in_dquote)


def file_sha256(rel: str) -> str:
    path = rel if os.path.isabs(rel) else os.path.join(root, rel)
    try:
        with open(path, "rb") as fh:
            return hashlib.sha256(fh.read()).hexdigest()
    except OSError as exc:
        die_py(f"cannot hash '{rel}': {exc}", 2)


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
                errors.append(f"{path}:{lineno}: expected 4 tab-separated columns (file, rule, count_or_sha256, reason), got {len(parts)}")
                continue
            bf, rule, val_s, reason = parts
            if not bf or rule not in VALID_RULES:
                errors.append(f"{path}:{lineno}: invalid file or rule '{rule}'")
                continue
            if rule == "parse-error":
                m_sha = SHA256_LOCK_RE.match(val_s)
                if not m_sha:
                    errors.append(
                        f"{path}:{lineno}: parse-error baseline must use sha256:<64hex> immutability lock "
                        f"(bare counts rejected), got '{val_s}'"
                    )
                    continue
                entry = ("sha256", m_sha.group(1), reason)
            else:
                if not val_s.isdigit() or int(val_s) < 1:
                    errors.append(f"{path}:{lineno}: count must be a positive integer, got '{val_s}'")
                    continue
                entry = ("count", int(val_s), reason)
            if not reason.strip() or not ISSUE_REF_RE.search(reason):
                errors.append(f"{path}:{lineno}: reason must be non-empty and cite a tracking issue (#<num>)")
                continue
            key = (bf, rule)
            if key in base:
                errors.append(f"{path}:{lineno}: duplicate baseline entry for {bf} ({rule})")
                continue
            base[key] = entry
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
try:
    proc.stdin.write(stdin_payload.encode("utf-8"))
except BrokenPipeError:
    pass
try:
    proc.stdin.close()
except BrokenPipeError:
    pass

parse_errors = []
unexpected_stderr = []
raw_hits = []
raw_desyncs = []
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
        raw_path = rel if os.path.isabs(rel) else os.path.join(root, rel)
        try:
            with open(raw_path, "rb") as fh:
                raw_data = fh.read()
        except OSError as exc:
            die_py(f"cannot read '{rel}': {exc}", 2)
        raw_lines = [ln[:-1] if ln.endswith(b"\r") else ln for ln in raw_data.split(b"\n")]
        json_files += 1
        obj = json.loads(blob)
        walk_ast(obj, rel, raw_data, raw_lines, raw_hits, raw_desyncs, None)
    else:
        unexpected_stderr.append(f"unexpected pipeline output: {line}")

stderr_text = proc.stderr.read().decode("utf-8", errors="replace").strip()
rc = proc.wait()
if rc != 0:
    die_py(f"shfmt pipeline failed (rc={rc}): {stderr_text or '<no stderr>'}", 2)
if unexpected_stderr:
    die_py("unexpected shfmt output: " + "; ".join(unexpected_stderr[:3]), 2)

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

# Universal AST-vs-POSIX terminator mismatch check (intentionally outside VALID_RULES and
# not `# verified:` exempt — catches shfmt v3.15.0 early-close bugs such as <<- odd-backslash
# tab continuations, ${x}EOF, $(cmd)EOF, $((expr))EOF, and comment backticks after early close).
seen_desyncs = set()
for rel, op_line, end_line, msg in sorted(raw_desyncs):
    dkey = (rel, op_line, end_line, msg)
    if dkey in seen_desyncs:
        continue
    seen_desyncs.add(dkey)
    findings.append((rel, "heredoc-parser-desync", op_line, msg))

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
    rel, rule = key
    act = actual_counts.get(key, 0)
    if rule == "parse-error":
        if key not in baseline:
            regressions.append((key, act, "unbaselined", details.get(key, [])))
        elif act == 0:
            _, exp_hex, reason = baseline[key]
            stale.append((key, 0, f"sha256:{exp_hex[:12]}…", reason))
        else:
            _, exp_hex, reason = baseline[key]
            actual_hex = file_sha256(rel)
            if actual_hex != exp_hex:
                regressions.append((
                    key,
                    act,
                    f"sha256:{exp_hex[:12]}…",
                    [
                        f"{rel} was modified while carrying a baselined shfmt parse-error "
                        f"(expected sha256:{exp_hex[:12]}…, got sha256:{actual_hex[:12]}…); "
                        f"its heredocs cannot be AST-scanned — fix the parse error ({reason}) "
                        f"instead of editing an unscannable file"
                    ] + details.get(key, []),
                ))
            else:
                baselined_ok += 1
        continue
    if key in baseline:
        _, exp, reason = baseline[key]
    else:
        exp, reason = 0, ""
    if act > exp:
        regressions.append((key, act, str(exp), details.get(key, [])))
    elif act < exp:
        stale.append((key, act, str(exp), reason))
    else:
        baselined_ok += act

if regressions or stale:
    for (rel, rule), act, exp_label, msgs in regressions:
        print(f"❌ {rule}: {rel} has {act} finding(s) (baseline={exp_label})", file=sys.stderr)
        for m in msgs:
            print(f"     {m}", file=sys.stderr)
    for (rel, rule), act, exp_label, reason in stale:
        print(f"❌ stale baseline: {rel} ({rule}) has {act} finding(s), baseline expects {exp_label} — shrink/remove entry ({reason})", file=sys.stderr)
    print(f"❌ heredoc-backticks: {len(regressions)} regression(s), {len(stale)} stale baseline entr(y/ies) across {len(rel_targets)} file(s)", file=sys.stderr)
    sys.exit(1)

print(
    f"✅ heredoc-backticks: {len(rel_targets)} file(s) checked "
    f"(cands={len(cands)}, json={json_files}, baselined={baselined_ok}, exempt={exempt_count})"
)
PY
