#!/usr/bin/env bash
# scripts/lib/box.sh — ONE portability shim for the two platforms the harness runs on.
#
#   . scripts/lib/box.sh            # then call box_* functions
#   bash scripts/lib/box.sh --selftest
#
# WHY THIS FILE EXISTS (agent-infra#2271, the "one shim" half). The harness runs on macOS and on
# Linux cells, and the two disagree on exactly four primitives. Each disagreement had already been
# discovered SEPARATELY, in a different script, after it failed there:
#
#   • `sed -i`      — BSD requires a backup suffix ARG (`sed -i '' -e …`); GNU refuses one.
#                     A GNU spelling on macOS silently treats the next argument as the suffix, so
#                     `sed -i 's/a/b/' f` becomes an edit of nothing plus a stray file `f`'s suffix.
#   • `date`        — BSD: `date -r <epoch>` takes epoch SECONDS; GNU: `date -d @<epoch>`. The INVERSE
#                     (ISO-8601 → epoch) disagrees the same way: BSD `date -j -f <fmt> <iso> +%s`,
#                     GNU `date -d <iso> +%s` — `box_iso_to_epoch` is that direction.
#   • CPU count     — macOS: `sysctl -n hw.ncpu`; Linux: `nproc` (or `getconf _NPROCESSORS_ONLN`).
#                     `spawn-gate.sh` already derives `_NCPU` this way at SOURCE time; a script
#                     sourced under the wrong PATH pinned `_NCPU=4` and MAX_LOAD=40 for every cell
#                     (#1702). That is the failure this shim exists to make impossible.
#   • mtime         — BSD: `stat -f %m`; GNU: `stat -c %Y`.
#   • scheduler     — macOS: launchd; Linux cell: systemd user units, or a bare tmux session.
#
# ⛔ WHAT THIS FILE IS NOT. It is not a second `bounded.sh` (that owns BOUNDED EXECUTION and stays
# the only home for "no `timeout` on macOS", #2046) and not a second `fleet-inventory.sh` (that owns
# process reads). It answers only the five questions above, so a caller never re-derives them — the
# re-derivation is the drift (#2216's class).
#
# ⛔ EVERY PRIMITIVE IS PROBED, NEVER ASSUMED FROM `uname`. A wrong `uname` (a Linux container with
# a BSD userland, a macOS box with GNU coreutils first on PATH — Homebrew users routinely have this)
# would make an assumption-based switch edit the wrong files. Each function therefore tries the
# mechanisms in order and reports which one answered, and `box_selftest` prints that provenance so a
# test can assert it rather than trust it.
#
# SEAMS (tests, and an operator pinning a mechanism):
#   BOX_OS=<darwin|linux|other>   force the OS (probe order still decides the primitive)
#   BOX_NCPU_FORCE=<n>            force a CPU count (exercise the clamp without a real box)
set -u

BOX_OS="${BOX_OS:-}"
BOX_NCPU_MECH=""
BOX_MTIME_MECH=""
BOX_UID_MECH=""
BOX_DATE_MECH=""
BOX_SED_MECH=""

box_os() {
  if [ -n "${BOX_OS:-}" ]; then printf '%s\n' "$BOX_OS"; return 0; fi
  case "$(uname -s 2>/dev/null)" in
    Darwin) printf 'darwin\n' ;;
    Linux)  printf 'linux\n' ;;
    *)      printf 'other\n' ;;
  esac
}

# box_ncpu — the CPU count, clamped at 1. Sets BOX_NCPU_MECH so a caller can record WHICH mechanism
# answered (a pass that says "8 CPUs" must be able to say how it knows).
box_ncpu() {
  local n=""
  if [ -n "${BOX_NCPU_FORCE:-}" ]; then
    BOX_NCPU_MECH="forced"; printf '%s\n' "$BOX_NCPU_FORCE"; return 0
  fi
  if command -v sysctl >/dev/null 2>&1; then
    n="$(sysctl -n hw.ncpu 2>/dev/null || true)"
    case "$n" in ''|*[!0-9]*) n="" ;; *) BOX_NCPU_MECH="sysctl" ;; esac
  fi
  if [ -z "$n" ] && command -v nproc >/dev/null 2>&1; then
    n="$(nproc 2>/dev/null || true)"
    case "$n" in ''|*[!0-9]*) n="" ;; *) BOX_NCPU_MECH="nproc" ;; esac
  fi
  if [ -z "$n" ] && command -v getconf >/dev/null 2>&1; then
    n="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
    case "$n" in ''|*[!0-9]*) n="" ;; *) BOX_NCPU_MECH="getconf" ;; esac
  fi
  # ⛔ A CPU READ THAT FAILED IS 1, NOT 0: a 0 propagates into every divisor downstream and turns
  # "unknown" into "the box has no capacity", which reads as a full fleet.
  [ -n "$n" ] && [ "$n" -ge 1 ] 2>/dev/null || { n=1; BOX_NCPU_MECH="fallback"; }
  printf '%s\n' "$n"
}

# box_mtime <file> — epoch seconds of mtime, or non-zero when it cannot be read.
box_mtime() {
  local f="$1" v=""
  [ -e "$f" ] || return 1
  # BSD form first: on macOS `stat -c` does not exist; on GNU `stat -f` means "filesystem status"
  # and would print the wrong thing, so the -c form is attempted BEFORE -f on a Linux-looking box.
  case "$(box_os)" in
    linux)
      if v="$(stat -c %Y "$f" 2>/dev/null)"; then BOX_MTIME_MECH="stat-c"; fi  # portability-ok: OS-GUARDED — this arm runs only inside `case "$(box_os)" in linux)`; macOS takes the `stat -f` arm below
      ;;
  esac
  if [ -z "$v" ]; then
    if v="$(stat -f %m "$f" 2>/dev/null)"; then BOX_MTIME_MECH="stat-f"; fi
  fi
  if [ -z "$v" ]; then
    if v="$(stat -c %Y "$f" 2>/dev/null)"; then BOX_MTIME_MECH="stat-c"; fi  # portability-ok: LAST-RESORT ARM of the probe chain — it runs only after the `stat -f` arm above declined, and `box_mtime` is the shim the rule points at
  fi
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$v"
}

# box_uid_owner <file> — the numeric uid owning <file>, or non-zero when it cannot be read.
#
# ⛔ WHY THIS EXISTS BESIDE `box_mtime` (agent-infra#4460). `disk-reaper.sh` must tell a CROSS-UID
# lock (a `User=root` cache pass's lock directory that the `User=cmux` hourly pass can never write
# into) apart from ordinary contention, and it read the owner with a bare `stat -c '%u'`. That
# answered on Linux and FAILED on macOS, where the installer ships a launchd unit for the same tool:
# the uid came back empty, the `if [ -n "$_lock_uid" ]` arm was skipped, and the `sudo -n` escalation
# that D3 exists for was SILENTLY Linux-only — an inert enforcer, one state later than the one the
# D3 work removed. `box_mtime`'s probe order and shape are reused deliberately: BSD-first is wrong
# here (GNU `stat -f` means "filesystem status" and its output is not a uid), so the Linux-looking
# box takes `stat -c` FIRST and everything else takes `stat -f`, with `-c` as the last resort.
box_uid_owner() {
  local f="$1" v=""
  [ -e "$f" ] || return 1
  case "$(box_os)" in
    linux)
      if v="$(stat -c %u "$f" 2>/dev/null)"; then BOX_UID_MECH="stat-c"; fi  # portability-ok: OS-GUARDED — this arm runs only inside `case "$(box_os)" in linux)`; macOS takes the `stat -f %u` arm below, so no BSD host can reach it
      ;;
  esac
  if [ -z "$v" ]; then
    if v="$(stat -f %u "$f" 2>/dev/null)"; then BOX_UID_MECH="stat-f"; fi
  fi
  if [ -z "$v" ]; then
    # ⛔ LAST-RESORT ARM, and it is what keeps the macOS case from going inert when a box reports
    # itself as `linux` while carrying a BSD userland (a Linux container with a BSD `stat`): the
    # numeric filter below is what rejects GNU `stat -f`'s filesystem-status text.
    if v="$(stat -c %u "$f" 2>/dev/null)"; then BOX_UID_MECH="stat-c"; fi  # portability-ok: LAST-RESORT ARM of box_uid_owner's probe chain — it runs only after the `stat -f %u` arm above declined, and this function IS the shim the rule points at
  fi
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$v"
}

# box_epoch_to_iso <epoch> — ISO-8601 UTC. BSD `date -r <epoch>`, GNU `date -d @<epoch>`.
box_epoch_to_iso() {
  local e="$1" v=""
  case "$(box_os)" in
    darwin)
      if v="$(date -u -r "$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"; then BOX_DATE_MECH="date-r"; fi
      ;;
  esac
  if [ -z "$v" ]; then
    if v="$(date -u -d "@$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"; then BOX_DATE_MECH="date-d"; fi  # portability-ok: LAST-RESORT ARM of box_epoch_to_iso's probe chain — it runs only after the `date -r` arm declined, and this function IS the shim the rule points at
  fi
  if [ -z "$v" ]; then
    if v="$(date -u -r "$e" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"; then BOX_DATE_MECH="date-r"; fi
  fi
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# box_iso_to_epoch <ISO-8601 UTC> — epoch SECONDS. The INVERSE of `box_epoch_to_iso`, added for
# #4210's staleness guard (a last-success timestamp published by the Actions API has to be aged).
# Same platform disagreement in the other direction, so it is the SAME shim and not a caller's
# private `date` call: BSD parses with `-j -f <fmt>`, GNU with `-d <string>`.
box_iso_to_epoch() {
  local s="${1:-}" v=""
  # GitHub renders `…:SSZ`; a fractional part or a `+00:00` offset is normalised here so a caller
  # never depends on that rendering staying put.
  # ⛔ ORDER IS LOAD-BEARING: normalisation runs BEFORE the shape gate below, because the gate's
  # pattern requires a trailing `Z`, so a `…+00:00` timestamp can never reach the normalisation that
  # turns it into one — the arm becomes unreachable and the ONLY thing left doing the work is the
  # refusal, which reads as `box_iso_to_epoch` not understanding a value it documents support for
  # (measured: `…T04:10:30+00:00` returned rc 1 while `…T04:10:30Z` returned the epoch). Normalising
  # first preserves the gate's guarantee, because neither case below runs `date` or validates
  # anything; it only rewrites the SUFFIX, and a non-ISO value still fails the gate afterwards.
  case "$s" in *+00:00) s="${s%+00:00}Z" ;; esac
  case "$s" in *.*Z) s="${s%%.*}Z" ;; esac
  # ⛔ THE SHAPE IS CHECKED BEFORE ANY `date` RUNS: a value that is not an ISO-8601 UTC instant must
  # be a REFUSAL, because `date -d ""` prints midnight today and `date -j -f` on a partial string
  # prints THIS year's value — both would turn an unreadable timestamp into a confident age.
  # STATED LIMIT: only a ZERO offset is normalised. A non-zero offset (`…-05:00`) is REFUSED rather
  # than shifted — a silent shift is a mis-aged timestamp that no caller can detect, so the
  # fail-closed direction is the refusal, and `box.test.sh` pins it as a limit rather than leaving it
  # an accident of the pattern above.
  case "$s" in ????-??-??T*Z) ;; *) return 1 ;; esac
  case "$(box_os)" in
    linux)
      if v="$(date -u -d "$s" +%s 2>/dev/null)"; then BOX_DATE_MECH="date-d-parse"; fi  # portability-ok: OS-GUARDED — this arm runs only inside `case "$(box_os)" in linux)`; macOS takes the `date -j -f` arm below
      ;;
  esac
  if [ -z "$v" ]; then
    if v="$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$s" +%s 2>/dev/null)"; then BOX_DATE_MECH="date-j-f"; fi
  fi
  if [ -z "$v" ]; then
    if v="$(date -u -d "$s" +%s 2>/dev/null)"; then BOX_DATE_MECH="date-d-parse"; fi  # portability-ok: LAST-RESORT ARM of box_iso_to_epoch's probe chain — it runs only after the `date -j -f` arm above declined, and this function IS the shim the rule points at
  fi
  case "$v" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$v"
}

# box_sed_i <expression> <file> — in-place edit, portable across BSD and GNU sed.
# ⛔ THE BACKUP SUFFIX IS ALWAYS PASSED, EMPTY. BSD sed REQUIRES the argument; GNU sed accepts
# `-i''` (no space) as "no suffix". The combined form below is the only spelling both accept, and
# it is why callers must not hand-roll `sed -i` (a GNU spelling on macOS silently consumes the
# script as the suffix and edits NOTHING, reporting success).
box_sed_i() {
  local expr="$1" f="$2"
  [ -f "$f" ] || return 1
  case "$(box_os)" in
    darwin) BOX_SED_MECH="bsd" ;;
    *)      BOX_SED_MECH="gnu" ;;
  esac
  if sed --version >/dev/null 2>&1; then
    # GNU sed: -i and the empty suffix must NOT be separated, or the script becomes the suffix.
    BOX_SED_MECH="gnu"
    sed -i'' -e "$expr" "$f"  # portability-ok: GNU BRANCH of box_sed_i — chosen by probing `sed --version`, so the empty suffix is attached the GNU way on purpose
  else
    BOX_SED_MECH="bsd"
    sed -i '' -e "$expr" "$f"  # portability-ok: BSD BRANCH of box_sed_i — the empty suffix must be a SEPARATE argument here, which is what BSD requires
  fi
}

# box_scheduler — which supervisor mechanism this box uses for long-lived jobs.
# A value a caller can branch on; "none" is a real answer (a plain foreground box), never an error.
box_scheduler() {
  case "$(box_os)" in
    darwin) command -v launchctl >/dev/null 2>&1 && { printf 'launchd\n'; return 0; } ;;
    linux)
      command -v systemctl >/dev/null 2>&1 && { printf 'systemd\n'; return 0; }
      command -v tmux >/dev/null 2>&1 && { printf 'tmux\n'; return 0; } ;;
  esac
  command -v tmux >/dev/null 2>&1 && { printf 'tmux\n'; return 0; }
  printf 'none\n'
}

# box_refuse <rc> <message…> — the ONE refusal shape. Every refusal in the shim's callers goes
# through this so that "refused" is greppable and never mistakable for a partial success.
box_refuse() {
  local rc="$1"; shift
  printf '[box] REFUSED — %s\n' "$*" >&2
  return "$rc"
}

# box_provenance — WHICH mechanism answers on this box, printed for a record. ⛔ The primitives run
# in `$(…)` subshells, so the `BOX_*_MECH` they set do not reach the caller; provenance is therefore
# answered by re-probing here rather than by reading a variable a subshell wrote and lost.
box_provenance() {
  local tmp m
  tmp="$(mktemp "${TMPDIR:-/tmp}/box-prov-XXXXXX" 2>/dev/null)" || { printf 'os=%s provenance=unavailable\n' "$(box_os)"; return 1; }
  printf 'x\n' > "$tmp"; box_ncpu >/dev/null 2>&1 || true
  m="$(box_mtime "$tmp")"; box_mtime "$tmp" >/dev/null 2>&1 || true
  box_uid_owner "$tmp" >/dev/null 2>&1 || true
  box_epoch_to_iso "${m:-0}" >/dev/null 2>&1 || true
  box_sed_i 's/x/x/' "$tmp" >/dev/null 2>&1 || true
  printf 'os=%s ncpu=%s mtime=%s uid=%s sed=%s date=%s\n' "$(box_os)" "$BOX_NCPU_MECH" "$BOX_MTIME_MECH" "$BOX_UID_MECH" "$BOX_SED_MECH" "$BOX_DATE_MECH"
  rm -f "$tmp"
}

# ── pin_dirty <repo> <scoped-path> ────────────────────────────────────────────────────────────────
# Is the PINNED harness dir the bytes the commit carries?   0 = CLEAN, 1 = DIRTY (entries printed),
# 2 = CANNOT VERIFY (git status itself failed — never a pass).
#
# ⛔ FOUR predicates read this state — the runtime resolver (scripts/harness-exec.sh), the cell
# supervisor's DRIFT check and its provenance stamp, and the installer's — and for one review round
# they read a WEAKER one here than the resolver did, so `check` certified a pin CLEAN that `exec`
# refused and `apply` would never repair (found by review, round 4). This body is therefore the
# SINGLE implementation; the two deployment mirrors carry it byte-for-byte and a drift arm
# (cloud-cell-supervisor.test.sh §(p3)) compares them — not re-typed, which is how they diverged.
#
# ⛔ `--ignored=matching` MATTERS. A gitignored file cannot be committed, so it is never part of the
# pin, and it is exactly where a local hotfix lives (`tmp/`, `dist/`, `*.log` are all ignored by this
# repo), so `--entry tmp/x.sh` used to pass every check. Plain `--porcelain` reports NOTHING for those.
# ⛔ AND SO DOES THE TOLERANCE. The pin ROOT's guard (cloud-cell-supervisor.sh `assert_pin_dir_safe`)
# already ruled that `.DS_Store`/`._*` REGULAR files must not brick a cell on one Finder visit; that
# ruling is REUSED here one level down rather than reversed by the flag above — a dropping is not an
# execution vector (bash cannot run a `.DS_Store`), and one visit would otherwise refuse the pin.
pin_dirty() {
  local repo="$1" scoped="$2" top out line path keep=""
  # ⛔ THE TOPLEVEL, because porcelain prints paths relative to the REPOSITORY ROOT even when `repo` is a
  # subdirectory — and two of the three callers pass the harness SUBDIR (the production convention). A
  # first version resolved entries against `$repo`, so its tolerance was unreachable there and a
  # `.DS_Store` read DIRTY to the instruments while the runtime read CLEAN: the round-4 divergence again,
  # with the fail direction inverted (found by review, round 5).
  top="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" || return 2
  out="$(git -C "$repo" status --porcelain --ignored=matching -- "$scoped" 2>/dev/null)" || return 2
  [ -n "$out" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    path="${line:3}"
    case "$path" in '"'*'"') path="${path#\"}"; path="${path%\"}" ;; esac
    # ⛔ TOLERATE ONLY **UNTRACKED/IGNORED** DROPPINGS. A TRACKED file named `._x` is part of the pin, so a
    # MODIFICATION to it must read DIRTY — the name is not the property (found by review, round 5: a
    # rewritten tracked `._x` read CLEAN). `!!` = ignored, `??` = untracked.
    case "$line" in
      '!!'*|'??'*) case "${path##*/}" in
        .DS_Store|._*) [ -f "$top/$path" ] && [ ! -L "$top/$path" ] && continue ;;
      esac ;;
    esac
    keep="$keep$line
"
  done <<<"$out"
  [ -n "$keep" ] || return 0
  printf '%s' "$keep"
  return 1
}

# box_selftest — exercise every primitive and print PROVENANCE, so a test asserts behaviour rather
# than trusting this file's comments. macOS-only branches print a SKIP line WITH the reason.
box_selftest() {
  local fails=0 os ncpu tmp m1 u1 iso sched
  os="$(box_os)"
  printf 'box: os=%s scheduler=%s\n' "$os" "$(box_scheduler)"

  box_ncpu >/dev/null; printf 'box: provenance %s\n' "$(box_provenance)"
  ncpu="$(box_ncpu)"
  case "$ncpu" in ''|*[!0-9]*) printf 'FAIL ncpu=%s\n' "$ncpu"; fails=$((fails+1)) ;;
    *) [ "$ncpu" -ge 1 ] && printf 'PASS ncpu=%s via=%s\n' "$ncpu" "$BOX_NCPU_MECH" \
         || { printf 'FAIL ncpu=%s (must be >=1)\n' "$ncpu"; fails=$((fails+1)); } ;;
  esac

  tmp="$(mktemp "${TMPDIR:-/tmp}/box-selftest-XXXXXX")" || { printf 'FAIL mktemp\n'; return 1; }
  printf 'alpha\n' > "$tmp"
  m1="$(box_mtime "$tmp")" || m1=""
  case "$m1" in ''|*[!0-9]*) printf 'FAIL mtime=%s\n' "$m1"; fails=$((fails+1)) ;;
    *) printf 'PASS mtime=%s via=%s\n' "$m1" "$BOX_MTIME_MECH" ;;
  esac
  # The owner uid is a SEPARATE primitive with a separate failure (the D3 arm went silently inert
  # because this one answered nothing on macOS), so it is asserted rather than assumed: the uid of a
  # file this process just created must resolve, and must match `id -u`.
  u1="$(box_uid_owner "$tmp")" || u1=""
  case "$u1" in ''|*[!0-9]*) printf 'FAIL uid_owner=%s (unreadable)\n' "$u1"; fails=$((fails+1)) ;;
    *) if [ "$u1" = "$(id -u 2>/dev/null)" ]; then printf 'PASS uid_owner=%s via=%s\n' "$u1" "$BOX_UID_MECH"
       else printf 'FAIL uid_owner=%s != id -u %s via=%s\n' "$u1" "$(id -u 2>/dev/null)" "$BOX_UID_MECH"; fails=$((fails+1)); fi ;;
  esac
  if iso="$(box_epoch_to_iso "$m1" 2>/dev/null)"; then
    printf 'PASS epoch_to_iso=%s via=%s\n' "$iso" "$BOX_DATE_MECH"
  else
    printf 'FAIL epoch_to_iso could not format %s on %s\n' "$m1" "$os"; fails=$((fails+1))
  fi
  # The INVERSE direction, as a ROUND TRIP: the same instant must come back. A forward-only shim
  # would let a caller's `date -d` parse hard-code one platform's dialect.
  back="$(box_iso_to_epoch "$iso" 2>/dev/null)" || back=""
  case "$back" in
    ''|*[!0-9]*) printf 'FAIL iso_to_epoch=%s (from %s) via=%s\n' "$back" "$iso" "$BOX_DATE_MECH"; fails=$((fails+1)) ;;
    *) if [ "$back" -le "$m1" ] && [ "$((m1 - back))" -le 1 ]; then
         printf 'PASS iso_to_epoch round-trip=%s via=%s\n' "$back" "$BOX_DATE_MECH"
       else
         printf 'FAIL iso_to_epoch round-trip=%s != mtime %s via=%s\n' "$back" "$m1" "$BOX_DATE_MECH"; fails=$((fails+1))
       fi ;;
  esac
  if box_sed_i 's/alpha/beta/' "$tmp" && [ "$(head -1 "$tmp")" = "beta" ]; then
    printf 'PASS sed_i via=%s\n' "$BOX_SED_MECH"
  else
    printf 'FAIL sed_i did not rewrite the file (via=%s)\n' "$BOX_SED_MECH"; fails=$((fails+1))
  fi
  # ⛔ THE SILENT-CONSUMPTION ARM: the GNU spelling `sed -i 's/a/b/' f` on BSD sed treats the SCRIPT
  # as the backup suffix, so it rewrites nothing and exits 0. Run that spelling deliberately and
  # assert the file was NOT changed where the platform is BSD — this is the measured reason the shim
  # exists, and it fails loudly if a future "portable" rewrite reintroduces the spelling.
  printf 'alpha\n' > "$tmp"
  sed -i 's/alpha/beta/' "$tmp" >/dev/null 2>&1 || true  # portability-ok: DELIBERATE PROBE — the GNU spelling is run on purpose to assert it is silent on BSD; this is the measured reason the shim exists
  if [ "$os" = "darwin" ]; then
    if [ "$(head -1 "$tmp")" = "alpha" ]; then
      printf 'PASS sed-i-gnu-spelling-is-silent-on-bsd (file unchanged, exit 0) — the shim is required\n'
    else
      printf 'FAIL sed-i-gnu-spelling REWROTE the file on BSD — the probe above is not measuring BSD sed\n'; fails=$((fails+1))
    fi
  else
    printf 'PASS sed-i-gnu-spelling-is-valid-on-gnu (file=%s) — no shim needed here, same call\n' "$(head -1 "$tmp")"
  fi
  rm -f "$tmp" "$tmp''" 2>/dev/null

  case "$os" in
    darwin) printf 'SKIP launchd-arm: only meaningful on macOS with an installed job (asserted by the caller suite)\n' ;;
    *)      printf 'SKIP launchd-arm: %s has no launchctl — scheduler=%s\n' "$os" "$(box_scheduler)" ;;
  esac

  [ "$fails" -eq 0 ] && { printf 'box: OK (%s)\n' "$os"; return 0; }
  printf 'box: %s FAILURE(S)\n' "$fails"
  return 1
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    --selftest|"") box_selftest; exit $? ;;
    *) printf 'usage: box.sh [--selftest]\n' >&2; exit 64 ;;
  esac
fi
