#!/usr/bin/env bash
# lane-env.sh — the lane's own credentials (agent-infra#3060). ⛔ SOURCE THIS AT TOP LEVEL; it is a snippet,
# not a function-callable library, and that is the whole point (see WHY, below).
#
# Callers set two variables and dot it:
#     LANE_ENV_LOG="$O/logs/lane-$N.log" LANE_ENV_LABEL="lane $N" . "$SELF/lane-env.sh"
#
# WHY THIS EXISTS
# ───────────────
# Measured on a cell, 2026-10-29. A hand-dispatched lane passed every gate — `[repo-target] … check=ok`,
# `[land-backlog] EXEMPT … P0 work`, `[capability-gate] LANE_CAPABILITY=ok answered_ms=6027
# returned_ms=6030`, `[health-check] 31/31 extensions loaded` — started `pi`, and died in SEVEN SECONDS:
#
#     No API key found for deepseek.
#
# The keys were on the box the whole time (`keys.env`), because that is where the CONTROLLER reads them:
# `cloud-cell-supervisor.sh` sources `${ENV_FILE:-$CELL_HOME/keys.env}` and every lane it spawns inherits
# them. A lane started any other way — an operator, a repair script, a re-dispatch after a restart —
# inherits NOTHING. And the capability gate cannot catch it: that gate sources the key file itself to make
# its probe call, so it reports `key=env`/`ok` while the lane it is gating has no key at all.
#
# ⛔ WHY A TOP-LEVEL SNIPPET AND NOT A FUNCTION — three verifier rounds, three defects, one root
# ──────────────────────────────────────────────────────────────────────────────────────────────────
# Wrapping this in a FUNCTION and then trying to make its effect survive the return produced a new defect
# each round, because `. file` inside a function is not `. file`:
#   1. `declare -x NAME=value` — exactly what `export -p > keys.env` writes — is FUNCTION scoped and
#      evaporated on return. A keys file in that shape was emptied while the log said "sourced".
#   2. Fixing that by rewriting the file's lines with sed was QUOTE-BLIND: `LANE_DSN="host=x; OPTS=1"`
#      became `host=x; export OPTS=1` — the value corrupted.
#   3. Fixing THAT by replaying `export -p` with a line-start transform (`declare -x ` → `export `) still
#      rewrote values, because `export -p` prints a MULTI-LINE value as several physical lines: a
#      continuation line that happens to start with `declare -x NAME=` got an `export` spliced into the
#      value.
# The lesson is not "find a cleverer rewrite". It is that **any** rewrite of the shell's own
# serialisation is a source of divergence from the controller, which simply does `. file`. So this does
# exactly what the controller does, at the only scope where it means the same thing: TOP LEVEL. No
# rewriting, no temp file, no quoting to get wrong, no divergence.
#
# PRECEDENCE: the file wins, exactly as on the controller path (it sources the file after inheriting its
# environment). An override belongs in the file, or after the lane has sourced it.
#
# ⛔ EXCEPTION — THE DISPATCH-OWNED SET: `OR` (the target repo), `N` (the issue), `BR` (the branch),
# `LANE_REPO_DIR` and `O` (where the lane records). Those are ARGUMENTS the lane was dispatched with, not
# credentials, and `lane.sh` saves and restores them around this sourcing. A cell's `keys.env` carries the
# CONTROLLER's `export OR=<owner/name>` — written for loops that mean it — and sourced here it silently
# replaced the target the LANE was dispatched for, so the repo assertion compared the worktree against
# the wrong repo and refused a correct dispatch (agent-infra#3174). The precedent is
# `scripts/pr-repair-loop.sh`: "`keys.env` remains authoritative for CREDENTIALS … it may not move WHAT
# this box repairs or WHERE it records that". ⛔ Do NOT "simplify" the save/restore in `lane.sh` away as
# redundant — this paragraph is the only record that the exception is deliberate.
#
# ⛔ AND `LANE_KEY_GATE` IS NOT A MEMBER OF IT EITHER — IT IS ARGV-ONLY (agent-infra#3331, review P1). It
# was a sixth member for one commit, with `lane.sh` saving and restoring it around this sourcing, and that
# could not work: on a cell THIS FILE is sourced by the supervisor under `set -a`, so the box's value
# reaches the lane as ordinary inherited environment and "the value the caller had" is the same string as
# "the value the file had" — measured, a key-less lane ran to `outcome=done` with `export LANE_KEY_GATE=0`
# in `keys.env`. A POLICY switch that can be turned off by a CREDENTIALS file is the ambient-env bypass the
# gate exists to refuse, so the switch moved to the invocation (`lane.sh --key-gate-off`), which no file can
# set. If you are tempted to add a variable here to disable a gate: that is the defect, not the fix.
#
# ⛔ AND `MAX_LOAD` IS NOT A MEMBER OF IT EITHER — IT IS BOUNDED, NOT RESTORED (agent-infra#4505, review
# P3). The file stays authoritative for HOW HIGH the box's capacity ceiling is (`keys.env:9-13`'s owner
# rule), and `lane.sh` keeps that: what it restores is only the CALLER's power to TIGHTEN it — a caller
# that stated `0` keeps `0`, and an unreadable value left here admits nothing (`MAX_LOAD=0`). So this
# file's precedence holds in the direction that protects the box and is narrowed in the one direction
# that defeats a dispatched argument, which is exactly the #3672 bypass the paragraph above already
# forbids ("a POLICY switch that can be turned off by a CREDENTIALS file is the ambient-env bypass the
# gate exists to refuse"). ⛔ Do NOT "simplify" that restore away as redundant: `lane.sh`'s block carries
# the measurements for all four directions, and this paragraph is the record that the exception is
# deliberate — the same obligation the dispatch-owned set above states for itself.

_lane_env_log="${LANE_ENV_LOG:-}"
_lane_env_label="${LANE_ENV_LABEL:-lane}"

_lane_env_emit() { # <line>
  # ⛔ A DRY RUN WRITES NOTHING TO STDERR — `lane.sh`'s own contract, stated at its `GP_QUIET` line and
  # asserted by `reviewer-preflight.test.sh` §C. This snippet is dotted in UNCONDITIONALLY, so writing
  # the status line to stderr here broke that contract for every dry run (#3060 reddened the shard with
  # `the dry run writes nothing to stderr`). The line is still RECORDED — it is a credential disclosure
  # an operator needs, so it goes to the lane LOG — only the human-facing stderr copy is suppressed, the
  # same way `gate-policy.sh`'s decision line is suppressed under `GP_QUIET`.
  if [ "${LANE_DRY_RUN:-0}" = "1" ]; then
    [ -n "$_lane_env_log" ] && printf '%s\n' "$1" >> "$_lane_env_log"
    return 0
  fi
  if [ -n "$_lane_env_log" ]; then
    printf '%s\n' "$1" | tee -a "$_lane_env_log" >&2
  else
    printf '%s\n' "$1" >&2
  fi
}

_lane_env_keep_non_empty() { # <pre export -p> <post export -p>
  # ⛔ LAST NON-EMPTY WINS (#5051): a second file that carries a blank placeholder (`KEY=`) must not
  # blank a value the first file defined — `spawn-gate.sh::_sg_extract_provider_key` and
  # `cell-lane-preflight.sh`'s credential loop both skip blank values. `export -p` is bash's own
  # eval-safe quoting, so re-evaluating the pre-source line restores the value byte-for-byte.
  local _line="" _name="" _pval="" _pline="" _prev=""
  while IFS= read -r _line; do
    case "$_line" in declare\ -x\ *=*) ;; *) continue ;; esac
    _name="${_line#declare -x }"; _name="${_name%%=*}"
    case "$_name" in ''|*[!A-Za-z0-9_]*) continue ;; esac
    _pval="${_line#*=}"
    case "$_pval" in '""'|"''"|'') ;; *) continue ;; esac
    while IFS= read -r _pline; do
      case "$_pline" in
        "declare -x ${_name}="*)
          _prev="${_pline#*=}"
          case "$_prev" in '""'|"''"|'') : ;; *) eval "export ${_pline#declare -x }" ;; esac
          break ;;
      esac
    done <<PREEOF
$1
PREEOF
  done <<POSTEOF
$2
POSTEOF
}

_lane_env_explicit="${ENV_FILE:-}"
_lane_env_home="${HOME:-}"
_lane_env_cell="${CELL_HOME:-}"
while [ "${#_lane_env_home}" -gt 1 ] && [ "${_lane_env_home%/}" != "$_lane_env_home" ]; do
  _lane_env_home="${_lane_env_home%/}"
done
while [ "${#_lane_env_cell}" -gt 1 ] && [ "${_lane_env_cell%/}" != "$_lane_env_cell" ]; do
  _lane_env_cell="${_lane_env_cell%/}"
done
_lane_env_any=0
# ⛔ THE PAIR IS NOT MERGED LIKE A CREDENTIAL (#5051). Plain `.` under `set -a` lets a later file's
# `PI_LANE_PROVIDER` ride along with an earlier file's `PI_LANE_MODEL` — `keys.env` model-only plus
# `pi-keys.env` provider-only exported `codex` + `deepseek-reasoner`, i.e. the cross-file half-pin
# `spawn-gate.sh` and `cell-lane-preflight.sh` already clear. The ambient pair is captured before the
# files are sourced so a caller's own explicit model is never dropped by the cleanup below.
_lane_env_amb_p="${PI_LANE_PROVIDER:-}"
_lane_env_amb_m="${PI_LANE_MODEL:-}"
_lane_env_files=""
for _lane_env_slot in env home_keys home_pikeys cell_keys; do
  _lane_env_file=""
  if [ -n "$_lane_env_explicit" ]; then
    [ "$_lane_env_slot" = "env" ] || break
    _lane_env_file="$_lane_env_explicit"
  else
    case "$_lane_env_slot" in
      env) continue ;;
      home_keys)   [ -n "$_lane_env_home" ] && _lane_env_file="${_lane_env_home%/}/keys.env" ;;
      home_pikeys) [ -n "$_lane_env_home" ] && _lane_env_file="${_lane_env_home%/}/pi-keys.env" ;;
      cell_keys)
        if [ -n "$_lane_env_cell" ] && [ "$_lane_env_cell" != "$_lane_env_home" ]; then
          _lane_env_file="${_lane_env_cell%/}/keys.env"
        fi ;;
    esac
  fi
  [ -n "$_lane_env_file" ] && [ -f "$_lane_env_file" ] && [ -r "$_lane_env_file" ] || continue
  _lane_env_any=1
  _lane_env_files="${_lane_env_files}${_lane_env_file}
"
  _lane_env_pairs="$(grep -cE '^[[:space:]]*(export|declare([[:space:]]+-[a-zA-Z]+)*|readonly|typeset([[:space:]]+-[a-zA-Z]+)*)?[[:space:]]*[A-Za-z_][A-Za-z0-9_]*=' "$_lane_env_file" 2>/dev/null || true)"
  # the caller's own allexport state is restored, because turning it OFF is as much a side effect as on
  case "$-" in *a*) _lane_env_had_a=1 ;; *) _lane_env_had_a=0 ;; esac
  _lane_env_pre="$(export -p 2>/dev/null)"
  set -a
  # shellcheck disable=SC1090
  . "$_lane_env_file"
  _lane_env_rc=$?
  [ "$_lane_env_had_a" = "1" ] || set +a
  _lane_env_after="$(export -p 2>/dev/null | grep -c '^[[:space:]]*\(export\|declare -x\)[[:space:]]' || true)"
  _lane_env_keep_non_empty "$_lane_env_pre" "$(export -p 2>/dev/null)"
  if [ "$_lane_env_rc" -ne 0 ]; then
    # ⛔ A FILE THAT DOES NOT PARSE MUST NOT REPORT SUCCESS. `.` returns non-zero on a syntax error, and
    # everything after the failing line is MISSING — a lane that then dies 7 seconds later would send the
    # reader to the provider instead of to the file.
    _lane_env_emit "[$_lane_env_label] env: SOURCED WITH ERRORS from $_lane_env_file (rc=$_lane_env_rc, ${_lane_env_pairs:-0} assignment(s) in the file, ${_lane_env_after:-0} exported now) — everything after the failing line is MISSING; fix the file or the lane runs without those credentials"
  else
    _lane_env_emit "[$_lane_env_label] env: sourced $_lane_env_file (${_lane_env_pairs:-0} assignment(s) in the file, ${_lane_env_after:-0} exported now) — a lane started outside the controller otherwise inherits no credentials"
  fi
done
# ⛔ THE PAIR, RESOLVED LIKE `spawn-gate.sh::_sg_resolve_lane_env_pair`: last non-empty wins, and a
# provider switch across files clears a model written for the earlier provider. Empty assignments are
# ignored, so a later `PI_LANE_MODEL=` cannot clobber an earlier non-empty one.
if [ -n "$_lane_env_files" ]; then
  _lane_env_fp=""; _lane_env_fm=""
  while IFS= read -r _lane_env_pf; do
    [ -n "$_lane_env_pf" ] || continue
    _lane_env_pair="$( (
      unset PI_LANE_PROVIDER PI_LANE_MODEL
      set -a
      # shellcheck disable=SC1090
      . "$_lane_env_pf" >/dev/null 2>&1 || true
      printf 'P=%s\nM=%s\n' "${PI_LANE_PROVIDER:-}" "${PI_LANE_MODEL:-}"
    ) 2>/dev/null || true )"
    _lane_env_pv="$(printf '%s\n' "$_lane_env_pair" | sed -n '1s/^P=//p' | tr -d '\r')"
    _lane_env_mv="$(printf '%s\n' "$_lane_env_pair" | sed -n '2s/^M=//p' | tr -d '\r')"
    case "$_lane_env_pv" in ''|*[[:space:]]*) _lane_env_pv="" ;; esac
    case "$_lane_env_mv" in ''|*[[:space:]]*) _lane_env_mv="" ;; esac
    if [ -n "$_lane_env_pv" ]; then
      if [ "$_lane_env_pv" != "$_lane_env_fp" ]; then _lane_env_fm=""; fi
      _lane_env_fp="$_lane_env_pv"
    fi
    if [ -n "$_lane_env_mv" ]; then _lane_env_fm="$_lane_env_mv"; fi
  done <<EOF
$_lane_env_files
EOF
  # ⛔ AMBIENT PAIR WINS, the same rule `spawn-gate.sh::run_agent` and `cell-lane-preflight.sh` apply:
  # a caller's own `PI_LANE_MODEL` is never re-paired with a provider the files chose, and an ambient
  # provider is not replaced by a file provider. Without this, ambient model + file provider exported
  # a half-pin (`codex` + `deepseek-reasoner`) that run_agent/preflight would have kept at
  # `deepseek/deepseek-reasoner`.
  if [ -n "$_lane_env_amb_m" ]; then
    _lane_env_eff_p="$_lane_env_amb_p"
    _lane_env_eff_m="$_lane_env_amb_m"
  else
    _lane_env_eff_p="${_lane_env_amb_p:-$_lane_env_fp}"
    _lane_env_fp_eff="${_lane_env_fp:-deepseek}"
    _lane_env_eff_m=""
    if [ -n "$_lane_env_fm" ] && [ "$_lane_env_fp_eff" = "${_lane_env_eff_p:-deepseek}" ]; then
      _lane_env_eff_m="$_lane_env_fm"
    fi
  fi
  if [ -n "$_lane_env_eff_p" ]; then export PI_LANE_PROVIDER="$_lane_env_eff_p"; else unset PI_LANE_PROVIDER; fi
  if [ -n "$_lane_env_eff_m" ]; then export PI_LANE_MODEL="$_lane_env_eff_m"; else unset PI_LANE_MODEL; fi
fi
if [ "$_lane_env_any" = "0" ]; then
  # Not fatal: a box whose credentials arrive from the ambient environment is legitimate (that is how a
  # controller-spawned lane works). Named, so the 7-second death above is a grep and not an investigation.
  _lane_env_missing="${_lane_env_explicit:-${_lane_env_home:+${_lane_env_home%/}/keys.env}}"
  [ -n "$_lane_env_missing" ] || _lane_env_missing="${_lane_env_cell:+${_lane_env_cell%/}/keys.env}"
  [ -n "$_lane_env_missing" ] || _lane_env_missing="/nonexistent/keys.env"
  _lane_env_emit "[$_lane_env_label] env: no readable $_lane_env_missing — relying on the inherited environment for credentials"
fi
unset _lane_env_explicit _lane_env_file _lane_env_log _lane_env_label _lane_env_pairs _lane_env_after _lane_env_rc _lane_env_had_a _lane_env_home _lane_env_cell _lane_env_any _lane_env_slot _lane_env_missing _lane_env_amb_p _lane_env_amb_m _lane_env_files _lane_env_fp _lane_env_fm _lane_env_pf _lane_env_pair _lane_env_pv _lane_env_mv _lane_env_eff_p _lane_env_eff_m _lane_env_fp_eff _lane_env_pre
