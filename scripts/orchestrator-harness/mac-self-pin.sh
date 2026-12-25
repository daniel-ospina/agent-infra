#!/usr/bin/env bash
# mac-self-pin.sh — provenance-aware Mac harness self-pin (agent-infra#4865).
#
# Replaces the operator-local, UNTRACKED `~/.pi/agent/state/mac-self-pin.sh` that synced `$O` from
# `origin/main` and wrote `HARNESS-PIN` WITHOUT refreshing `$O/.harness-provenance` — so files whose
# live bytes matched the ref read STALE-RECORD while files matching neither the stale record nor the
# ref read UNCOMMITTED EDIT; it also left the installed launchd job pointing at an old hash-named pin
# tree.
#
# One pass:
#   1. fetch the harness repo and resolve the target commit;
#   2. materialise that commit as a per-commit detached worktree through the shipped materialiser
#      (`cloud-cell-supervisor.sh apply --force --pin-only`) into a SCRATCH pin record, leaving the
#      live `.harness-path` untouched until the deploy verifies (no launchd tick can exec the new pin
#      against old $O);
#   3. sync `$O` from the pin through `deploy-harness.sh` — which copies, verifies, and writes
#      `$O/.harness-provenance` atomically AFTER the whole copy verified (and refreshes an existing
#      legacy `.agent-infra-stamp.json` from the same facts);
#   4. write `.harness-path` and the pin sha record(s) together only after the deploy+provenance verified;
#   5. repair a stale `com.eldato.orchestrator-loop.plist` whose ProgramArguments still names a
#      hash-named pin tree (the pre-#3309 shape) by seeding `$O/orch-pin-exec.sh` and pointing the
#      plist at that stable resolver.
#
# Usage: mac-self-pin.sh [--help]
#
# Env seams (tests + unusual boxes):
#   MAC_SELF_PIN_REPO        agent-infra checkout (explicit override; falls back to
#                            HARNESS_REPO / AI_MAIN, then repo-slug.sh::resolve_repo
#                            which REFUSES by name when unset — there is no path default)
#   HARNESS_REF              ref to sync from (default origin/main)
#   O                        deployed runtime dir (default $HOME/orchestrator)
#   HARNESS_PIN_DIR          per-commit pin root (default $HOME/harness)
#   HARNESS_PIN_FILE         dir record the launchd resolver reads (default $HOME/.harness-path)
#   HARNESS_PIN              sha record file (default $HOME/.pi/agent/state/HARNESS-PIN)
#   MAC_SELF_PIN_PLIST       installed launchd plist to repair (default
#                            $HOME/Library/LaunchAgents/com.eldato.orchestrator-loop.plist)
#   MAC_SELF_PIN_SUPERVISOR  materialiser path (default $REPO/scripts/cloud-cell-supervisor.sh)
#   MAC_SELF_PIN_CELL_HOME   CELL_HOME handed to the materialiser (default $HOME)
#   MAC_SELF_PIN_FETCH       1 (default) fetches origin before resolving; 0 skips the fetch
#   MAC_SELF_PIN_NO_PLIST    1 skips the launchd plist repair
#
# Exit: 0 synced/verified; 1 a step failed (nothing is silently declared current);
#       2 usage or a REPO/configuration resolution refusal (repo-slug.sh::resolve_repo).
set -uo pipefail

usage() { awk 'NR>1 && /^set -uo pipefail$/{exit} NR>1{sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}"; }
log()   { printf '%s mac-self-pin: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
err()   { printf '%s mac-self-pin: %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
fatal() { err "$*"; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    *) err "unknown argument: $1 (usage: mac-self-pin.sh [--help])"; exit 2 ;;
  esac
done

_HOME="${HOME:-}"
if [ -z "$_HOME" ]; then
  _need_plist=0; [ "${MAC_SELF_PIN_NO_PLIST:-0}" = "1" ] || _need_plist=1
  if [ -z "${O:-}" ] || [ -z "${HARNESS_PIN_DIR:-}" ] || [ -z "${HARNESS_PIN_FILE:-}" ] || [ -z "${HARNESS_PIN:-}" ] || [ -z "${MAC_SELF_PIN_CELL_HOME:-}" ] || { [ "$_need_plist" = 1 ] && [ -z "${MAC_SELF_PIN_PLIST:-}" ]; }; then
    fatal "HOME is unset and not every path seam is set (O, HARNESS_PIN_DIR, HARNESS_PIN_FILE, HARNESS_PIN, MAC_SELF_PIN_CELL_HOME, MAC_SELF_PIN_PLIST unless MAC_SELF_PIN_NO_PLIST=1) — set HOME or pass all of them"
  fi
fi
REF="${HARNESS_REF:-origin/main}"
O="${O:-$_HOME/orchestrator}"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_REPO_LIB="$SELF_DIR/repo-slug.sh"
[ -f "$_REPO_LIB" ] || fatal "repo-slug.sh not found beside this script ($_REPO_LIB) — REPO cannot be resolved, and this script will not guess one"
# shellcheck source=repo-slug.sh
. "$_REPO_LIB"
command -v resolve_repo >/dev/null 2>&1 || fatal "$_REPO_LIB is stale (no resolve_repo) — re-seed the harness"
_PLIST_HELPER="$SELF_DIR/plist-program.sh"
[ -f "$_PLIST_HELPER" ] || fatal "plist-program.sh not found beside this script ($_PLIST_HELPER) — installed plist repair cannot parse the job program"
# shellcheck source=plist-program.sh
. "$_PLIST_HELPER"
_SELF_PIN_REPO="${MAC_SELF_PIN_REPO:-${HARNESS_REPO:-${AI_MAIN:-}}}"
if [ -n "$_SELF_PIN_REPO" ]; then REPO="$_SELF_PIN_REPO"; fi
REPO="$(resolve_repo)" || exit $?
HARNESS_PIN_DIR="${HARNESS_PIN_DIR:-$_HOME/harness}"
while [ "${#HARNESS_PIN_DIR}" -gt 1 ] && [ "${HARNESS_PIN_DIR%/}" != "$HARNESS_PIN_DIR" ]; do HARNESS_PIN_DIR="${HARNESS_PIN_DIR%/}"; done
HARNESS_PIN_FILE="${HARNESS_PIN_FILE:-$_HOME/.harness-path}"
HARNESS_PIN="${HARNESS_PIN:-$_HOME/.pi/agent/state/HARNESS-PIN}"
PLIST="${MAC_SELF_PIN_PLIST:-$_HOME/Library/LaunchAgents/com.eldato.orchestrator-loop.plist}"
SUPERVISOR="${MAC_SELF_PIN_SUPERVISOR:-$REPO/scripts/cloud-cell-supervisor.sh}"
FETCH="${MAC_SELF_PIN_FETCH:-1}"
case "$FETCH" in 0|1) ;; *) fatal "MAC_SELF_PIN_FETCH must be 0 or 1 (got '$FETCH')" ;; esac
NO_PLIST="${MAC_SELF_PIN_NO_PLIST:-0}"

git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || fatal "$REPO is not a git checkout"
[ -f "$SUPERVISOR" ] || fatal "pin materialiser not found at $SUPERVISOR (set MAC_SELF_PIN_SUPERVISOR)"
mkdir -p "$O" 2>/dev/null || fatal "cannot create runtime dir $O"

# ── 1. resolve the target commit ────────────────────────────────────────────────────────────────
_fetch_spec=""; SYNC_REF="$REF"; _bare_tag=""
case "$REF" in
  refs/remotes/origin/*)
    _fb="${REF#refs/remotes/origin/}"; _fdest="refs/remotes/origin/$_fb"
    _fetch_spec="+refs/heads/$_fb:$_fdest"; SYNC_REF="origin/$_fb" ;;
  refs/remotes/*/*)
    fatal "HARNESS_REF=$REF names another remote's tracking ref — every fetch here uses 'origin' (use origin/<branch> or refs/remotes/origin/<branch>)" ;;
  refs/heads/*)
    _fb="${REF#refs/heads/}"; _fdest="refs/remotes/origin/$_fb"
    _fetch_spec="+refs/heads/$_fb:$_fdest"; SYNC_REF="origin/$_fb" ;;
  origin/*)
    _fb="${REF#origin/}"; _fdest="refs/remotes/origin/$_fb"
    _fetch_spec="+refs/heads/$_fb:$_fdest"; SYNC_REF="origin/$_fb" ;;
  refs/*)
    _fetch_spec="$REF:$REF"; SYNC_REF="$REF" ;;
  *)
    if [ "${#REF}" -ge 7 ] && [ "${#REF}" -le 40 ] && [ -z "$(printf '%s' "$REF" | tr -d '0-9a-f')" ]; then
      _fetch_spec=""; SYNC_REF="$REF"
    else
      _fb="$REF"; _fdest="refs/remotes/origin/$_fb"
      _fetch_spec="+refs/heads/$_fb:$_fdest"; SYNC_REF="origin/$_fb"; _bare_tag="$REF"
    fi ;;
esac
TARGET=""
if [ "$FETCH" = "1" ]; then
  if [ -n "$_fetch_spec" ]; then
    if _fo="$(git -C "$REPO" fetch --quiet origin "$_fetch_spec" 2>&1)"; then
      TARGET="$(git -C "$REPO" rev-parse --verify --quiet "${SYNC_REF}^{commit}" 2>/dev/null)" || TARGET=""
    elif [ -n "$_bare_tag" ] && _fo2="$(git -C "$REPO" fetch --quiet origin "+refs/tags/$_bare_tag:refs/tags/$_bare_tag" 2>&1)"; then
      SYNC_REF="$_bare_tag"
      TARGET="$(git -C "$REPO" rev-parse --verify --quiet "refs/tags/$_bare_tag^{commit}" 2>/dev/null)" || TARGET=""
    else
      fatal "git fetch origin $REF failed in $REPO: ${_fo:-<git wrote nothing>} — refusing to sync a possibly stale local ref"
    fi
  else
    TARGET="$(git -C "$REPO" rev-parse --verify --quiet "${REF}^{commit}" 2>/dev/null)" || TARGET=""
  fi
else
  SYNC_REF="$REF"
  TARGET="$(git -C "$REPO" rev-parse --verify --quiet "${REF}^{commit}" 2>/dev/null)" || TARGET=""
fi
[ -n "$TARGET" ] || fatal "cannot resolve $REF to a commit in $REPO"
TARGET_SHORT="$(printf '%s' "$TARGET" | cut -c1-12)"
# ── 2. materialise the per-commit pin through the shipped materialiser ──────────────────────────
# Name the per-commit tree explicitly: without it the materialiser resolves HARNESS from the pin
# record or its own sibling checkout, and on a box whose checkout is already at the target it
# reports `unchanged` WITHOUT writing a missing HARNESS_PIN_FILE (the #3133 shape). With HARNESS
# named, a missing pin tree is created and an existing clean one is reused, then the record is
# verified/mended below.
WANT_PIN_HARNESS="$HARNESS_PIN_DIR/$(printf '%s' "$TARGET" | cut -c1-12)/scripts/orchestrator-harness"

# Stage a record write beside its target: create+write+chmod the temp WITHOUT touching the target.
# Leaves the temp path in STAGE_TMP; staging every temp first means a full-disk/permission
# failure lands while all three records still agree.
STAGE_TMP=""
stage_record() { # stage_record <path> <content>
  local p="$1" c="$2" d tmp
  STAGE_TMP=""
  d="$(dirname "$p")"
  mkdir -p "$d" 2>/dev/null || { err "cannot create $(dirname "$p")"; return 1; }
  if [ -L "$p" ] || { [ -e "$p" ] && [ ! -f "$p" ]; }; then
    err "refusing to write pin record $p — it is not a regular file"
    return 1
  fi
  tmp="$(mktemp "$d/.$(basename "$p").tmp.XXXXXX" 2>/dev/null)" || { err "cannot create temp beside $p"; return 1; }
  if ! printf '%s\n' "$c" > "$tmp"; then rm -f "$tmp"; err "cannot write $tmp"; return 1; fi
  chmod 0644 "$tmp" 2>/dev/null || true
  STAGE_TMP="$tmp"
}

write_record() { # write_record <path> <content>
  stage_record "$1" "$2" || return 1
  if ! mv -f "$STAGE_TMP" "$1"; then rm -f "$STAGE_TMP"; err "cannot install $1"; return 1; fi
}

# Advance all three pin records as ONE unit: stage every temp before installing any, and if an
# install fails, restore the targets already replaced. A partial install would leave
# .harness-path (which launchd executes) naming the new pin while the sha records name the old one.
write_records_target() {
  local -a p c s v t
  local i j
  p=("$HARNESS_PIN_FILE" "$HARNESS_PIN" "$O/HARNESS-PIN")
  c=("$PIN_HARNESS" "$TARGET" "$TARGET")
  i=0
  while [ "$i" -lt 3 ]; do
    if [ -L "${p[$i]}" ] || { [ -e "${p[$i]}" ] && [ ! -f "${p[$i]}" ]; }; then
      err "refusing to write pin record ${p[$i]} — it is not a regular file"
      return 1
    fi
    if [ -f "${p[$i]}" ]; then
      s[$i]="regular"; v[$i]="$(cat "${p[$i]}" 2>/dev/null || true)"
    else
      s[$i]="absent"; v[$i]=""
    fi
    i=$((i + 1))
  done
  t=()
  i=0
  while [ "$i" -lt 3 ]; do
    if ! stage_record "${p[$i]}" "${c[$i]}"; then
      if [ "${#t[@]}" -gt 0 ]; then for j in "${t[@]}"; do rm -f "$j"; done; fi
      if [ -n "$STAGE_TMP" ]; then rm -f "$STAGE_TMP"; fi
      return 1
    fi
    t[$i]="$STAGE_TMP"
    i=$((i + 1))
  done
  i=0
  while [ "$i" -lt 3 ]; do
    if ! mv -f "${t[$i]}" "${p[$i]}"; then
      err "cannot install ${p[$i]}"
      j=$i
      while [ "$j" -lt 3 ]; do rm -f "${t[$j]}"; j=$((j + 1)); done
      j=0
      while [ "$j" -lt "$i" ]; do
        if [ "${s[$j]}" = "regular" ]; then
          write_record "${p[$j]}" "${v[$j]}" || err "could not restore ${p[$j]}"
        else
          rm -f "${p[$j]}" 2>/dev/null || err "could not restore the absent ${p[$j]}"
        fi
        j=$((j + 1))
      done
      return 1
    fi
    i=$((i + 1))
  done
}
# Live pin records are snapshotted for race checks and rollback; the materialiser writes a SCRATCH
# record so the live .harness-path is never advanced before the deploy+provenance verify.
if [ -L "$HARNESS_PIN_FILE" ] || { [ -e "$HARNESS_PIN_FILE" ] && [ ! -f "$HARNESS_PIN_FILE" ]; }; then
  fatal "refusing HARNESS_PIN_FILE $HARNESS_PIN_FILE — it is NOT A REGULAR FILE (a FIFO/device/symlink blocks or cannot be replaced safely)"
fi
if [ -f "$HARNESS_PIN_FILE" ] && [ ! -r "$HARNESS_PIN_FILE" ]; then
  fatal "HARNESS_PIN_FILE $HARNESS_PIN_FILE is UNREADABLE — cannot snapshot the pin record before advancing it"
fi
PREV_PIN_RECORD_STATE="absent"; PREV_PIN_RECORD=""; PIN_RECORD_TOUCHED=0
PREV_PIN_SHA=""; PREV_PIN_SHA_PRESENT=0
if [ -f "$HARNESS_PIN" ] && [ ! -L "$HARNESS_PIN" ] && [ -r "$HARNESS_PIN" ]; then
  PREV_PIN_SHA="$(head -n1 "$HARNESS_PIN" 2>/dev/null | tr -d '\r')"; PREV_PIN_SHA_PRESENT=1
fi
PREV_O_PIN_SHA=""; PREV_O_PIN_SHA_PRESENT=0
if [ -f "$O/HARNESS-PIN" ] && [ ! -L "$O/HARNESS-PIN" ] && [ -r "$O/HARNESS-PIN" ]; then
  PREV_O_PIN_SHA="$(head -n1 "$O/HARNESS-PIN" 2>/dev/null | tr -d '\r')"; PREV_O_PIN_SHA_PRESENT=1
fi
if [ -L "$HARNESS_PIN_FILE" ] || { [ -e "$HARNESS_PIN_FILE" ] && [ ! -f "$HARNESS_PIN_FILE" ]; }; then
  PREV_PIN_RECORD_STATE="nonregular"
elif [ -f "$HARNESS_PIN_FILE" ]; then
  if [ -r "$HARNESS_PIN_FILE" ]; then
    PREV_PIN_RECORD_STATE="regular"
    PREV_PIN_RECORD="$(cat "$HARNESS_PIN_FILE" 2>/dev/null || true)"
  else
    PREV_PIN_RECORD_STATE="unreadable"
  fi
fi
preflight_record_target() { # preflight_record_target <path>
  local p="$1" d
  if [ -L "$p" ] || { [ -e "$p" ] && [ ! -f "$p" ]; }; then
    fatal "refusing to write pin record $p — it is not a regular file"
  fi
  if [ -f "$p" ] && [ ! -r "$p" ]; then
    fatal "pin record $p is UNREADABLE — cannot snapshot it before writing; fix permissions first"
  fi
  d="$(dirname "$p")"
  mkdir -p "$d" 2>/dev/null || fatal "cannot create $d for pin record $p"
  [ -w "$d" ] || fatal "cannot write in $d for pin record $p"
}
SCRATCH_PIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mac-self-pin.scratch.XXXXXX" 2>/dev/null)" || fatal "cannot create a scratch dir for the materialised pin record"
SCRATCH_PIN_FILE="$SCRATCH_PIN_DIR/.harness-path"
rollback_records_pre() { # 0 only when every pre-run record was restored
  local ok=0
  case "$PREV_PIN_RECORD_STATE" in
    regular) write_record "$HARNESS_PIN_FILE" "$PREV_PIN_RECORD" || { err "rollback failed for $HARNESS_PIN_FILE"; ok=1; } ;;
    absent) rm -f "$HARNESS_PIN_FILE" 2>/dev/null || { ok=1; } ;;
    *) : ;;
  esac
  if [ "${PREV_PIN_SHA_PRESENT:-0}" = 1 ]; then
    write_record "$HARNESS_PIN" "$PREV_PIN_SHA" || { err "rollback failed for $HARNESS_PIN"; ok=1; }
  else
    rm -f "$HARNESS_PIN" 2>/dev/null || { ok=1; }
  fi
  if [ "${PREV_O_PIN_SHA_PRESENT:-0}" = 1 ]; then
    write_record "$O/HARNESS-PIN" "$PREV_O_PIN_SHA" || { err "rollback failed for $O/HARNESS-PIN"; ok=1; }
  else
    rm -f "$O/HARNESS-PIN" 2>/dev/null || { ok=1; }
  fi
  return "$ok"
}
cleanup_on_exit() {
  local rc=$?
  trap - EXIT
  [ -n "$SCRATCH_PIN_DIR" ] && rm -rf "$SCRATCH_PIN_DIR" 2>/dev/null || true
  if [ "$rc" -ne 0 ] && [ "$PIN_RECORD_TOUCHED" = 1 ]; then rollback_records_pre; fi
  exit "$rc"
}
trap cleanup_on_exit EXIT

preflight_record_target "$HARNESS_PIN_FILE"
preflight_record_target "$HARNESS_PIN"
preflight_record_target "$O/HARNESS-PIN"
CELL_HOME_FOR_PIN="${MAC_SELF_PIN_CELL_HOME:-$_HOME}"
[ -n "$CELL_HOME_FOR_PIN" ] || fatal "MAC_SELF_PIN_CELL_HOME/HOME is unset — the materialiser needs a CELL_HOME"
# ENV_FILE=/dev/null: this script resolved HARNESS_* from its own environment/defaults; letting the
# materialiser source keys.env would overwrite those with different values and split the pin records.
# HARNESS_REF="$TARGET": the materialiser re-resolves HARNESS_REF locally, so handing it the original
# spelling (e.g. `main`) would pin the STALE local branch after this run fetched the remote tip.
if ! _mout="$(ENV_FILE=/dev/null HOME="${HOME:-$CELL_HOME_FOR_PIN}" CELL_HOME="$CELL_HOME_FOR_PIN" HARNESS_REPO="$REPO" HARNESS_REF="$TARGET" \
      HARNESS="$WANT_PIN_HARNESS" HARNESS_PIN_DIR="$HARNESS_PIN_DIR" HARNESS_PIN_FILE="$SCRATCH_PIN_FILE" \
      O="$O" HARNESS_FETCH=0 bash "$SUPERVISOR" apply --force --pin-only 2>&1)"; then
  err "materialiser failed:"
  printf '%s\n' "$_mout" >&2
  fatal "pin NOT advanced and \$O NOT synced"
fi
printf '%s\n' "$_mout" | sed 's/^/  /'
PIN_HARNESS="$(head -n1 "$SCRATCH_PIN_FILE" 2>/dev/null | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
if [ "$PIN_HARNESS" != "$WANT_PIN_HARNESS" ] || [ ! -d "$PIN_HARNESS" ]; then
  # The materialiser may have taken its `unchanged` path over an existing tree at the target without
  # writing a MISSING record, or without correcting a record that still names an older pin. Mend it
  # only from a tree that REALLY is at the target commit.
  if [ -d "$WANT_PIN_HARNESS" ] && [ "$(git -C "$WANT_PIN_HARNESS" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" = "$TARGET" ]; then
    write_record "$SCRATCH_PIN_FILE" "$WANT_PIN_HARNESS" || fatal "could not record the materialised pin in the scratch record"
    PIN_HARNESS="$WANT_PIN_HARNESS"
    log "mended the scratch pin dir record -> $PIN_HARNESS"
  else
    fatal "the materialiser did not record a readable harness dir in the scratch pin record $SCRATCH_PIN_FILE (live $HARNESS_PIN_FILE untouched; and no tree at $WANT_PIN_HARNESS is at $TARGET_SHORT)"
  fi
fi
[ -f "$PIN_HARNESS/orch-loop.sh" ] || fatal "the recorded harness dir $PIN_HARNESS carries no orch-loop.sh"
PIN_HEAD="$(git -C "$PIN_HARNESS" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || PIN_HEAD=""
[ "$PIN_HEAD" = "$TARGET" ] || fatal "the recorded pin $PIN_HARNESS is at ${PIN_HEAD:-<unresolvable>}, not $REF's $TARGET_SHORT — refusing to sync a tree the pin does not name"

_pre_trim="$(printf '%s\n' "$PREV_PIN_RECORD" | head -n1 | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
if [ "$PREV_PIN_RECORD_STATE" = "regular" ]; then
  _cur_pin_before_deploy="$(head -n1 "$HARNESS_PIN_FILE" 2>/dev/null | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [ "$_cur_pin_before_deploy" = "$_pre_trim" ] || fatal "the pin dir record $HARNESS_PIN_FILE changed during this sync — refusing to sync \$O from a pin another actor replaced"
else
  if [ -e "$HARNESS_PIN_FILE" ] || [ -L "$HARNESS_PIN_FILE" ]; then
    fatal "the pin dir record $HARNESS_PIN_FILE appeared during this sync — refusing to overwrite another actor's record"
  fi
fi

# ── 3. sync $O from the pin; the deploy writes .harness-provenance AFTER full verification ───────
DEPLOY="$PIN_HARNESS/deploy-harness.sh"
[ -f "$DEPLOY" ] || fatal "the pinned harness $PIN_HARNESS ships no deploy-harness.sh — cannot write a truthful provenance record"
# If the previous (untracked) syncer advanced $O without refreshing provenance, reconcile that known
# pin state BEFORE the deploy gate runs. The writer refuses unless $O truly matches the old pin
# byte-for-byte, so this can never relabel a hand edit as provenance.
OLD_PIN_CANDIDATES=()
if [ "$PREV_PIN_RECORD_STATE" = "regular" ] && [ -n "$PREV_PIN_RECORD" ]; then
  _old="$(printf '%s\n' "$PREV_PIN_RECORD" | head -n1 | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  if [ -d "$_old/scripts/orchestrator-harness" ]; then OLD_PIN_CANDIDATES+=("$_old/scripts/orchestrator-harness")
  elif [ -d "$_old" ]; then OLD_PIN_CANDIDATES+=("$_old")
  fi
fi
for _sha in "$PREV_PIN_SHA" "$PREV_O_PIN_SHA"; do
  [ -n "$_sha" ] || continue
  [ "$_sha" = "$TARGET" ] && continue
  _pincand="$HARNESS_PIN_DIR/$(printf '%s' "$_sha" | cut -c1-12)/scripts/orchestrator-harness"
  [ -d "$_pincand" ] && OLD_PIN_CANDIDATES+=("$_pincand")
done
_origin_recon="$REPO/scripts/orchestrator-harness"
[ -d "$_origin_recon" ] || _origin_recon="$PIN_HARNESS"
_cur_prov_commit="$(sed -n 's/^commit=//p' "$O/.harness-provenance" 2>/dev/null | head -1)"
if [ "${#OLD_PIN_CANDIDATES[@]}" -gt 0 ] && [ -f "$PIN_HARNESS/harness-provenance.sh" ]; then
  for _cand in "${OLD_PIN_CANDIDATES[@]}"; do
    [ "$_cand" = "$PIN_HARNESS" ] && continue
    _cand_head="$(git -C "$_cand" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || _cand_head=""
    [ -n "$_cand_head" ] || continue
    if [ -n "$_cur_prov_commit" ] && [ "$_cur_prov_commit" = "$_cand_head" ]; then continue; fi
    if _recon_out="$(HOME="${HOME:-$CELL_HOME_FOR_PIN}" bash "$PIN_HARNESS/harness-provenance.sh" write --o "$O" --src "$_cand" --commit "$_cand_head" --origin "$_origin_recon" 2>&1)"; then
      log "reconciled an unrecorded prior pin sync: provenance recorded for previous pin $_cand before syncing $TARGET_SHORT"
      _reconciled=1; break
    fi
  done
fi
if [ -z "${_reconciled:-}" ]; then
  for _sha in "$PREV_PIN_SHA" "$PREV_O_PIN_SHA"; do
    [ -n "$_sha" ] || continue
    [ "$_sha" = "$TARGET" ] && continue
    git -C "$REPO" cat-file -e "${_sha}^{commit}" 2>/dev/null || continue
    [ -n "$_cur_prov_commit" ] && [ "$_cur_prov_commit" = "$_sha" ] && continue
    _rtmp="$(mktemp -d "${TMPDIR:-/tmp}/mac-self-pin.recon.XXXXXX" 2>/dev/null)" || _rtmp=""
    if [ -n "$_rtmp" ] && ( cd "$REPO" && git archive "$_sha" scripts/orchestrator-harness ) | tar -x -C "$_rtmp" 2>/dev/null; then
      if _recon_out="$(HOME="${HOME:-$CELL_HOME_FOR_PIN}" bash "$PIN_HARNESS/harness-provenance.sh" write --o "$O" --src "$_rtmp/scripts/orchestrator-harness" --commit "$_sha" --source-dirty false --origin "$_origin_recon" 2>&1)"; then
        log "reconciled an unrecorded prior pin sync: provenance recorded from commit $_sha before syncing $TARGET_SHORT"
        _reconciled=1
      fi
    fi
    [ -n "$_rtmp" ] && rm -rf "$_rtmp"
    [ -n "${_reconciled:-}" ] && break
  done
fi
if [ ! -f "$PIN_HARNESS/harness-provenance.sh" ]; then
  fatal "the pinned harness $PIN_HARNESS ships no harness-provenance.sh — refusing to sync without a truthful provenance record"
fi
if ! _dout="$(HOME="${HOME:-$CELL_HOME_FOR_PIN}" HARNESS_PROV_ORIGIN="$_origin_recon" HARNESS_REF="$SYNC_REF" bash "$DEPLOY" --src "$PIN_HARNESS" --o "$O" --no-notify 2>&1)"; then
  err "deploy-harness failed:"
  printf '%s\n' "$_dout" >&2
  fatal "\$O was NOT verified against $TARGET_SHORT; pin sha record not written"
fi
printf '%s\n' "$_dout" | sed 's/^/  /'
# The deploy has returned 0: $O is at TARGET while `.harness-path` is still at its pre-run value
# (the materialiser wrote a scratch record). The dir and sha records are advanced together only
# after the race and provenance checks below; a failed write rolls all three back to pre-run values.
PIN_RECORD_TOUCHED=0
# Race checks run BEFORE any record write: the dir record must still be the pre-run value we left
# (or absent), and HARNESS_PIN must not have been advanced to a different commit by another actor.
if [ "$PREV_PIN_RECORD_STATE" = "regular" ]; then
  _cur_pin_after_deploy="$(head -n1 "$HARNESS_PIN_FILE" 2>/dev/null | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [ "$_cur_pin_after_deploy" = "$_pre_trim" ] || fatal "the pin dir record $HARNESS_PIN_FILE changed to '${_cur_pin_after_deploy:-<empty>}' during this sync — refusing to write records over a moved pin"
else
  if [ -e "$HARNESS_PIN_FILE" ] || [ -L "$HARNESS_PIN_FILE" ]; then
    fatal "the pin dir record $HARNESS_PIN_FILE appeared during this sync — refusing to clobber another actor's record"
  fi
fi
_cur_sha=""
if [ -f "$HARNESS_PIN" ] && [ ! -L "$HARNESS_PIN" ] && [ -r "$HARNESS_PIN" ]; then
  _cur_sha="$(head -n1 "$HARNESS_PIN" 2>/dev/null | tr -d '\r')"
fi
if [ -n "$_cur_sha" ] && [ "$_cur_sha" != "$PREV_PIN_SHA" ] && [ "$_cur_sha" != "$TARGET" ]; then
  fatal "another actor advanced $HARNESS_PIN to $_cur_sha during this sync — refusing to overwrite it with $TARGET_SHORT"
fi
PROV_COMMIT_VAL=""
[ -f "$O/.harness-provenance" ] && PROV_COMMIT_VAL="$(sed -n 's/^commit=//p' "$O/.harness-provenance" 2>/dev/null | head -1)"
if [ "$PROV_COMMIT_VAL" != "$TARGET" ]; then
  fatal "the deploy verified but $O/.harness-provenance names ${PROV_COMMIT_VAL:-<absent>}, not $TARGET_SHORT — refusing to advance live pin records (left at their pre-run values)"
fi

# ── 4. stage the three pin records, then install them with compensating rollback (rollback failure is reported INCOMPLETE), only after the sync verified ──
PIN_RECORD_TOUCHED=1
if ! write_records_target; then
  if rollback_records_pre; then _rb="prior records restored"; else _rb="rollback was INCOMPLETE — restore the pin records manually"; fi
  PIN_RECORD_TOUCHED=0
  fatal "could not write the pin records at $TARGET_SHORT — $_rb"
fi
PIN_RECORD_TOUCHED=0

# ── 5. repair a stale launchd plist that still names a hash-named pin tree ──────────────────────
# The shipped template (#3309) renders `$O/orch-pin-exec.sh` (a stable resolver). An INSTALLED plist
# from before that can still name `<pin root>/<sha12>/scripts/orchestrator-harness/...`; launchd reads
# ProgramArguments once at bootstrap, so pointing it at a moving pin dies when the pin is GCed.
xml_esc() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

repair_plist() {
  local old_prog="" new_prog="$O/orch-pin-exec.sh" old_tag new_tag d tmp mode_src
  if [ ! -e "$PLIST" ] && [ ! -L "$PLIST" ]; then
    log "no installed launchd plist at $PLIST — nothing to repair"; return 0
  fi
  [ -L "$PLIST" ] && fatal "installed launchd plist $PLIST is a SYMLINK — refusing to rewrite through it"
  { [ -e "$PLIST" ] && [ ! -f "$PLIST" ]; } && fatal "installed launchd plist $PLIST is NOT A REGULAR FILE — refusing to rewrite it"
  [ -r "$PLIST" ] || fatal "installed launchd plist $PLIST is UNREADABLE — cannot check its program"
  old_prog="$(plist_program "$PLIST")"
  [ -n "$old_prog" ] || fatal "cannot parse the program from installed launchd plist $PLIST — refusing to call it healthy"
  case "$old_prog" in
    "$HARNESS_PIN_DIR"/*) : ;;
    *) if grep -Eq '/(harness|worktrees)/[0-9a-f]{7,40}/' <<<"$old_prog" 2>/dev/null; then :; else
         log "launchd plist program is not a hash-named pin path — no repair needed"
         return 0
       fi ;;
  esac
  if [ "$old_prog" = "$new_prog" ]; then return 0; fi
  # Refuse a symlink/non-regular destination before any write/chmod: chmod follows a symlink outside $O
  # and mv -f into a directory can land the file inside it.
  if [ -L "$new_prog" ] || { [ -e "$new_prog" ] && [ ! -f "$new_prog" ]; }; then
    fatal "refusing $new_prog — it is a SYMLINK or NOT A REGULAR FILE (cannot repair the plist to it safely)"
  fi
  if [ -f "$PIN_HARNESS/orch-pin-exec.sh" ]; then
    tmp="$(mktemp "$O/.orch-pin-exec.XXXXXX" 2>/dev/null)" || fatal "cannot stage $new_prog"
    cp "$PIN_HARNESS/orch-pin-exec.sh" "$tmp" || { rm -f "$tmp"; fatal "cannot stage $new_prog"; }
    chmod +x "$tmp" || { rm -f "$tmp"; fatal "cannot make $new_prog executable"; }
    mv -f "$tmp" "$new_prog" || { rm -f "$tmp"; fatal "cannot install $new_prog"; }
  elif [ ! -f "$new_prog" ]; then
    fatal "installed plist names $old_prog but neither \$O nor the pin carries orch-pin-exec.sh — cannot repair to a stable resolver"
  fi
  # orch-pin-exec.sh is argv[0] of the installed plist (#4966), so it must be executable in $O;
  # this also repairs a stale 0644 copy from before the direct-exec form. Matches install.sh.
  [ -f "$new_prog" ] || fatal "$new_prog is missing — cannot repair the plist to a stable resolver"
  chmod +x "$new_prog" 2>/dev/null || true
  [ -x "$new_prog" ] || fatal "$new_prog exists but is NOT EXECUTABLE — launchd would fail to spawn it"
  _plist_hpf="$(plist_env_value "$PLIST" HARNESS_PIN_FILE)"
  if [ -z "$_plist_hpf" ]; then
    _plist_home="$(plist_env_value "$PLIST" HOME)"
    [ -n "$_plist_home" ] || _plist_home="${HOME:-}"
    [ -n "$_plist_home" ] || fatal "the installed plist names no HARNESS_PIN_FILE or HOME — cannot determine the pin record its resolver will read"
    _plist_hpf="$_plist_home/.harness-path"
  fi
  [ "$_plist_hpf" = "$HARNESS_PIN_FILE" ] || fatal "the installed plist's resolver would read pin record $_plist_hpf, but this run wrote $HARNESS_PIN_FILE — refusing to certify a resolver pointed at a different record"
  _plist_entry="$(plist_env_value "$PLIST" ORCH_ENTRY)"
  if [ -n "$_plist_entry" ]; then
    _exp_entry="$PIN_HARNESS/$_plist_entry"
    _got_entry="$(env -u ORCH_ENTRY ORCH_ENTRY="$_plist_entry" HARNESS_PIN_FILE="$_plist_hpf" /bin/bash "$new_prog" --resolve-only 2>/dev/null)" || _got_entry=""
  else
    _exp_entry="$PIN_HARNESS/launchd-controller.sh"
    [ -f "$_exp_entry" ] || _exp_entry="$PIN_HARNESS/orch-loop.sh"
    _got_entry="$(env -u ORCH_ENTRY HARNESS_PIN_FILE="$_plist_hpf" /bin/bash "$new_prog" --resolve-only 2>/dev/null)" || _got_entry=""
  fi
  [ -f "$_exp_entry" ] || fatal "the plist's program entry $_exp_entry does not exist in $PIN_HARNESS"
  [ "$_got_entry" = "$_exp_entry" ] || fatal "$new_prog resolves to '${_got_entry:-<none>}', expected '$_exp_entry' — refusing to rewrite the plist to an unverified resolver"
  old_tag="<string>$old_prog</string>"
  new_tag="<string>$(xml_esc "$new_prog")</string>"
  d="$(dirname "$PLIST")"
  tmp="$(mktemp "$d/.$(basename "$PLIST").tmp.XXXXXX" 2>/dev/null)" || fatal "cannot create temp beside $PLIST"
  if ! awk -v old="$old_tag" -v new="$new_tag" '
      {
        line=$0; out=""
        while ((p=index(line, old)) > 0) {
          out = out substr(line, 1, p-1) new
          line = substr(line, p+length(old))
        }
        print out line
      }' "$PLIST" > "$tmp"; then
    rm -f "$tmp"; fatal "could not rewrite $PLIST"
  fi
  if grep -qF -- "$old_tag" "$tmp"; then
    rm -f "$tmp"; fatal "the stale program $old_prog survived the rewrite of $PLIST"
  fi
  grep -qF -- "$new_tag" "$tmp" || { rm -f "$tmp"; fatal "the stable resolver did not land in $PLIST"; }
  if command -v plutil >/dev/null 2>&1; then
    if ! plutil -lint "$tmp" >/dev/null 2>&1; then
      rm -f "$tmp"; fatal "the rewritten plist $PLIST does not lint — leaving the previous plist untouched"
    fi
  fi
  chmod 0644 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$PLIST" || { rm -f "$tmp"; fatal "could not install the rewritten plist $PLIST"; }
  log "REPAIRED stale launchd program: ${old_prog} -> ${new_prog}"
  log "  note: launchd reads ProgramArguments at bootstrap — the running job keeps its old program until the next bootstrap/restart"
}

if [ "$NO_PLIST" != "1" ]; then repair_plist; fi

log "synced $O to $TARGET_SHORT ($REF); provenance recorded; pin=$TARGET_SHORT"
exit 0
