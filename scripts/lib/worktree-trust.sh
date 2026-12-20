#!/bin/bash
# worktree-trust.sh — shared fail-closed authority-checkout trust helpers (#3567).
#
# Classifies the directory containing an authority script (`admin-merge.sh`, `rail-run.sh`, or any
# delegate they execute) into:
#   main    — primary git worktree (git-dir == git-common-dir after physical canonicalization)
#   flat    — non-git directory with no `.git` file/dir/symlink on any ancestor up to `/`
#             (e.g., `~/.pi/agent/scripts` or an isolated flat temp fixture)
#   linked  — linked git worktree (refused: PR branches must never supply their own rail/graders)
#   unknown — missing, unreadable, corrupt `.git` on any ancestor, or failed git resolution (refused)
#
# Bash 3.2-compatible, SIGPIPE-safe, and deliberately avoids `awk` in trust-critical parsing.

wt_resolve_real_path() {
  local p="${1-}" dir="" base="" link="" hops=0
  [ -n "$p" ] || return 1
  while :; do
    if [ -L "$p" ]; then
      hops=$((hops + 1))
      [ "$hops" -le 40 ] || return 1
      link="$(readlink -- "$p" 2>/dev/null)" || return 1
      [ -n "$link" ] || return 1
      case "$link" in
        /*) p="$link" ;;
        *) p="$(dirname -- "$p")/$link" ;;
      esac
      continue
    fi
    if [ -d "$p" ]; then
      ( CDPATH= cd -P -- "$p" 2>/dev/null && pwd -P )
      return $?
    fi
    if [ -e "$p" ]; then
      dir="$(CDPATH= cd -P -- "$(dirname -- "$p")" 2>/dev/null && pwd -P)" || return 1
      base="$(basename -- "$p")"
      if [ "$dir" = "/" ]; then
        p="/$base"
      else
        p="$dir/$base"
      fi
      [ -L "$p" ] || { printf '%s\n' "$p"; return 0; }
      continue
    fi
    return 1
  done
}

wt_tree_kind() {
  local d="${1-}" gd="" common="" gd_real="" c_real="" anc="" parent=""
  [ -n "$d" ] && [ -d "$d" ] || { printf 'unknown\n'; return 0; }
  d="$(CDPATH= cd -P -- "$d" 2>/dev/null && pwd -P)" || { printf 'unknown\n'; return 0; }
  if env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$d" rev-parse --git-dir >/dev/null 2>&1; then
    gd="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$d" rev-parse --absolute-git-dir 2>/dev/null || true)"
    common="$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$d" rev-parse --git-common-dir 2>/dev/null || true)"
    [ -n "$gd" ] && [ -n "$common" ] || { printf 'unknown\n'; return 0; }
    gd_real="$(CDPATH= cd -P -- "$gd" 2>/dev/null && pwd -P)" || gd_real=""
    c_real="$(CDPATH= cd -P -- "$d" 2>/dev/null && CDPATH= cd -P -- "$common" 2>/dev/null && pwd -P)" || c_real=""
    [ -n "$gd_real" ] && [ -n "$c_real" ] || { printf 'unknown\n'; return 0; }
    if [ "$gd_real" = "$c_real" ]; then
      printf 'main\n'
    else
      printf 'linked\n'
    fi
    return 0
  fi
  anc="$d"
  while :; do
    if [ -e "$anc/.git" ] || [ -L "$anc/.git" ]; then
      printf 'unknown\n'
      return 0
    fi
    [ "$anc" = "/" ] && break
    parent="$(dirname -- "$anc")"
    [ "$parent" != "$anc" ] || break
    anc="$parent"
  done
  printf 'flat\n'
  return 0
}

# ⛔ RESIDUAL, STATED RATHER THAN HIDDEN (paralleling lane-merge.sh:1182-1190): `flat` is accepted
# for operator-installed runtimes (`~/.pi/agent/scripts`) and isolated flat test fixtures, so copying
# candidate scripts into an arbitrary non-git directory is NOT refused by `wt_root_trusted` alone.
# Closing that residual requires pinning rail + grader digests against resolved `origin/main` and
# recording the certifying tree in `admin-merge.sh` evidence (tracked in #4876, Part of #3567).
wt_root_trusted() {
  case "$(wt_tree_kind "${1-}")" in
    main|flat) return 0 ;;
    *) return 1 ;;
  esac
}

wt_resolve_main_worktree() {
  local d="${1-}" _stanza="" _first=""
  [ -n "$d" ] && [ -d "$d" ] || return 1
  while IFS= read -r _stanza; do
    case "$_stanza" in
      "worktree "*) _first="${_stanza#worktree }"; break ;;
    esac
  done < <(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR git -C "$d" worktree list --porcelain 2>/dev/null || true)
  [ -n "$_first" ] && [ -d "$_first" ] || return 1
  ( CDPATH= cd -P -- "$_first" 2>/dev/null && pwd -P )
}
