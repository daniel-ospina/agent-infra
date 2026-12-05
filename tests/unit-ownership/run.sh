#!/usr/bin/env bash
# tests/unit-ownership/run.sh — every unit template this repo ships has an installer surface that
# renders it (agent-infra#4217).
#
#   bash tests/unit-ownership/run.sh
#   UNIT_OWNERSHIP_ROOT=<dir> bash tests/unit-ownership/run.sh   # audit another tree (the fixtures use this)
#
# Exits 0 when every template in `templates/systemd/` and `templates/launchd/**` resolves to a
# declared owner, 1 otherwise. Self-contained: mutates nothing outside `mktemp -d`.
#
# ── WHY THIS IS A TEST AND NOT A RECOLLECTION ───────────────────────────────────────────────────
# #4217 was filed on an audit that grepped `scripts/install-*` and `pi-bootstrap/*` for each template
# basename. It reported 3 unowned of 47. Re-measured against the real set of installer surfaces, all
# three are owned — and the reason the audit missed them is the reason this is now code:
#
#   * `eldato-ai-drainer`   → `scripts/orchestrator-harness/install-drainer-timer.sh`, one directory
#                             below the glob. The installer always existed; the AUDIT could not see it.
#   * `cell-self-pin`       → `scripts/cell-self-pin.sh --install`. Not named `install-*`, so the glob
#                             could not see it either.
#   * `com.eldato.ai-multi-repo` → `scripts/install-launchd.sh`, which owns its whole template
#                             DIRECTORY and therefore names no individual plist.
#
# So the failure this test prevents is not only "a template lands with no installer". It is also
# "the audit's population silently stops covering the installers" — which is how a written, tested
# capability comes to read as an orphan. Both directions are gated below:
#
#   forward   every shipped template resolves to OWNER / SCOPE / ALLOW, else FAIL
#   gated     a template whose placeholder has NO DEFAULT is installed by NOTHING on a box without
#             the value (`install_job` SKIPS it), so an unqualified `← owner:`/`← scope:` line would
#             read as an install: such a template needs a GATED|<stem>|<ph>|<why> row, and that row is
#             checked against the owning installer's own skip arm in both directions, else FAIL
#   reverse   every installer-shaped file is DECLARED (owner or not-unit, with a reason), else FAIL
#   stale     every declaration names something that still exists, else FAIL
#   dead      an ALLOW entry for a unit that IS owned, else FAIL — the list is for the uninstallable,
#             not for quieting the audit
#
# ⛔ THE ASSERTION IS NEVER WEAKENED TO MAKE THE AUDIT PASS. A unit is owned only by a DECLARED
# installer that references its stem as a whole token, or by a DECLARED directory sweep whose proving
# loop is still in the installer. A comment in a docs file, a test file, or an unrelated script that
# happens to contain the words is not an owner, and is not in the population.
#
# ── DECLARED RESIDUAL (stated so a reader can predict it, rather than finding it later as a silent
#    gap) ─────────────────────────────────────────────────────────────────────────────────────────
# Two different questions live here, and an earlier revision answered the wrong one — measured: a
# single `# TODO: <unit> is not installed yet` line inside a DECLARED OWNER made the audit exit 0 and
# print `<unit>  ←  owner: <installer>` for a template nothing installs.
#
#   1. "is this a COMMENT?" — answerable, and now answered: `#…` is stripped from every line before
#      the match, so a `#` comment can never be the evidence that owns a unit. Stripping can only
#      REMOVE a reference, so its failure direction is a false RED, never a false PASS (#3268).
#      ⛔ THE ABSOLUTE IS NARROWER THAN THAT, and saying it plainly is part of the fix: a STRING
#      LITERAL in a `log`/`ok`/`die` message DOES still credit an owner. MEASURED (was blocking):
#      `eldato-orchestrator.service` was credited to `cell-self-pin.sh:538` and
#      `cloud-cell-bringup.sh:2832`, both message text, while its real installer was invisible — so
#      stubbing that installer out left the audit GREEN. The boundary matcher is fixed (see §3), but
#      message text remains a declared residual: the audit evidences a REFERENCE, and a reference is
#      not an install. What changed is that the real installer is now credited too — so the AUDIT no
#      longer passes over a unit whose real installer was invisible. ⛔ But the closure is CONDITIONAL
#      ON THE OWNER ROW SURVIVING (#4291 review cycle 2, measured): the dead-OWNER arm reds only while an
#      installer is still DECLARED as that unit's owner, so reclassifying the stubbed installer to
#      NOTUNIT (`run.sh` §1's declaration gate names that form after its own red) restores `PASS` with
#      the message strings as the credited owners. The honest statement of this diff is therefore: it credits the real
#      installer and makes a DEAD declared OWNER loud; it does not make "a string literal can be an
#      owner" untrue, and a unit whose only non-message credit is deliberately removed is caught by
#      review, not by this file. Detecting a credited surface that does not install needs execution.
#   2. "is that reference an INSTALL?" — still not answerable from source text, and the attempt to
#      answer it by line shape is worse than the residual: MEASURED, `install-harness-apply-timer.sh`,
#      `install-disk-reaper-timer.sh` and `install-runner-autoscale-timer.sh` derive their launchd
#      label as `LABEL="com.eldato.${UNIT_NAME#eldato-}"` and name the resolved label ONLY in a
#      comment, so comment-stripping with no compensating declaration turned three OWNED templates
#      into NAMED ORPHANS (measured: `orphaned: 3`, exactly those three). Likewise
#      `install-disk-reaper-timer.sh` owns its unit via `UNIT_NAME="eldato-disk-reaper"` (no
#      extension) and `cell-self-pin.sh` renders via `for tpl in cell-self-pin.service
#      cell-self-pin.timer` (no assignment), so any "looks like a render" line-shape rule rejects a
#      real renderer. Those three are therefore declared by SCOPE against the ONE plist each of them
#      actually renders — `<their template dir>/<their derived LABEL>.plist` — with the label
#      DERIVATION as the proving token. ⛔ The glob is the exact FILE, not `<dir>/*.plist`: these
#      installers render the single basename their label derives, so a second plist dropped in that
#      directory is genuinely installed by nothing and must read as an orphan.
#
# So a CODE reference inside a declared installer still counts even when it is a CHECK — measured
# instance: `cell-self-pin.sh` references `eldato-harness-apply.timer` on 8 lines because it RETIRES
# it (`--takeover`), and that unit is in fact owned by `install-harness-apply-timer.sh`. What bounds
# that residual is the OWNER declaration: a reviewed list of files that install units, so a docs file
# or a test can never be credited. Every reference this audit prints is therefore a claim about a
# NAMED installer, re-checkable in one grep — which is the whole difference between this and the
# recollection it replaces.
#
# ── THE FIXTURE ARMS (each mutation-tested; see the PR for the mutation table) ──────────────────
#   A   a template no installer references                          → FAIL, and it is NAMED
#   B   the same template, once an installer references it           → PASS
#   B2  a prefix/suffix neighbour (`orphan.sh`, `orphanXB`) only     → FAIL (whole-token, not substring)
#   C   the same, allow-listed WITH a reason                         → PASS
#   D   an allow-list entry with NO reason                           → FAIL
#   D2  an allow-list entry with a STUB reason (`n/a`)               → FAIL
#   E   a SUBdirectory template under a top-level sweep              → FAIL (sweep is not recursive)
#   F   a DEAD allow-list entry (the unit is owned)                  → FAIL
#   G   an UNDECLARED installer-shaped file                          → FAIL, by name
#   H   a sweep whose INSTALL call is removed (--uninstall/--status
#       left intact)                                                → FAIL (its token is gone)
#   H2  the same break, applied to the shipped declaration          → FAIL (named installer+token)
#   H3  a sweep declared with a NON-UNIQUE token (the loop header,
#       which --install, --uninstall and --status all contain)      → FAIL (token occurs 2×)
#   H4  a sweep with an EMPTIED ITERATION LIST (`for template in ;
#       do`) and the install call still in the body                 → FAIL (the token sits in no
#                                                                    wildcard sweep)
#   H5  the token AFTER a `done;`-terminated wildcard loop          → FAIL (the terminator disarms)
#   J   a SCOPE row over a directory the installer never names      → FAIL (§2c-i: no blank cheques)
#   K   an EXACT-FILE row for a unit the installer never names      → FAIL (§2c-ii: the derivation
#                                                                    must be about a unit it knows)
#   L   the same row once the installer names `eldato-<x>`          → PASS (the shipped shape)
#   M   a token containing `#`, present only as a PREFIX             → FAIL (checked in full, not cut)
#   N   a sweep header inside a HEREDOC (unbalanced at EOF)          → FAIL (the EOF rule, fail-closed)
#   O   one row of a multi-row claim broken                          → FAIL (the rows are a conjunction)
#   P   a ONE-LINE wildcard sweep                                    → PASS (a legal sweep shape)
#   Q   the token in a wildcard loop over ANOTHER directory          → FAIL (§2b binds the loop)
#   R   a template whose label is in templates/launchd/RETIRED       → FAIL (--install skips it)
#   R2  the same, with templates/launchd/RETIRED UNREADABLE (`chmod
#       000`)                                                        → FAIL (fail closed: the set is
#                                                                       undetermined, not empty)
#   S   a token found ONLY in a commented-out call, exact-file row   → FAIL (the count ignores comments)
#   T   two one-line loops on one line, token in the unbound one     → FAIL (loop-wide, not line-wide)
#   J2  an exact-file row whose DIRECTORY the installer never names   → FAIL (§2c-i, isolated)
#   U   a template whose stem collides across platforms              → FAIL (a `com.*` stem on a systemd
#                                                                       unit, or the reverse, is a
#                                                                       collision and not an owner)
#   I   a unit mentioned ONLY in a COMMENT of a declared owner       → FAIL (a mention is not an install)
#   V   a GATED row naming a placeholder the installer's skip arm does
#       not carry (§4b-iv)                                          → FAIL (a skip that never happens)
#   W   a template with a NO-DEFAULT placeholder and NO GATED row     → FAIL (a skip read as an install)
#   X   the same tree WITH the declaration                           → PASS, and the line says ENV-GATED
#   Y   a GATED row for an UNOWNED template                          → FAIL (it annotates, never confers)
#   Z   a NO-DEFAULT placeholder in ANY of its three shapes         → FAIL (never assigned, `PH=""`,
#                                                                       `PH="${PH:-}"` twice; and a
#                                                                       placeholder WITH a default is
#                                                                       NOT demanded)
#   Z2  the same tree WITH the GATED rows                             → PASS, and the lines say ENV-GATED
#   Z3  a placeholder one OWNER defaults, another leaves empty        → PASS (the demand is per
#                                                                       installer, not per name)
#
# ── PERFORMANCE (measured, because it decides whether the suite survives) ──────────────────────
# The first draft fired one `grep` per (template × installer) — 572 process spawns — and took 268 s
# on the fleet box at load 113, where a single spawn costs ~0.4 s. The audit would then have been
# dropped from the sweep as "the slow one", which is how a guard dies. The matching is therefore
# INVERTED: one `awk` pass per installer (13 spawns) emits `stem<TAB>owner`, and the forward audit
# compares against that list in pure bash. Total spawns are in the low tens, so the runtime is bounded
# by the box rather than by the size of the template list.
#
# bash 3.2 (macOS): no associative arrays, no `mapfile`, no `${v,,}`. And ⛔ no `case` as the first
# statement inside `$( … )` — bash 3.2 fails to parse it (`syntax error near unexpected token ';;'`),
# which was measured while writing this file. Helpers therefore write a GLOBAL rather than printing.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${UNIT_OWNERSHIP_ROOT:-$(cd "$HERE/../.." && pwd)}"
ROOT="${ROOT%/}"
DECL_REL="templates/UNIT-OWNERSHIP-DECLARATIONS"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  ❌ $1"; }

TMPR="$(mktemp -d "${TMPDIR:-/tmp}/unit-ownership.XXXXXX")" || exit 1
trap 'rm -rf "$TMPR"' EXIT INT TERM

OWNERS="$TMPR/owners"; : >"$OWNERS"
SCOPES="$TMPR/scopes"; : >"$SCOPES"
# ⛔ ONLY A ROW THAT PASSED §2/§2b/§2c MAY CERTIFY ANYTHING. Without this, an invalidated
# SCOPE row still resolved templates in the forward audit and the log printed `<unit>  ←
# scope: <installer>` next to a FAIL that said the row was rejected — the evidence line and
# the verdict disagreeing, which is how a reader talks themselves out of a red.
SCOPES_OK="$TMPR/scopes_ok"; : >"$SCOPES_OK"
# A row that FAILED, keyed `installer|glob`: ANY failed row for a covered (installer, glob) pair
# withdraws the whole claim, because the rows for one claim are a CONJUNCTION (see FORMAT).
SCOPES_BAD="$TMPR/scopes_bad"; : >"$SCOPES_BAD"
NOTUNITS="$TMPR/notunits"; : >"$NOTUNITS"
ALLOWS="$TMPR/allows"; : >"$ALLOWS"
STEMS="$TMPR/stems"; : >"$STEMS"
REFS="$TMPR/refs"; : >"$REFS"            # `stem<TAB>owner`, one line per (stem, owner) reference
UNITS="$TMPR/units"; : >"$UNITS"
# #4291 P2 — the ENV-GATED half of ownership, so an unset-placeholder SKIP cannot read as an install.
GATEDS="$TMPR/gateds"; : >"$GATEDS"       # `unit|placeholders|reason` from the GATED records
RESOLVED="$TMPR/resolved"; : >"$RESOLVED" # `rel<TAB>how<TAB>who` — what §3 resolved, read back by §4b
OWNERS_HIT="$TMPR/owners_hit"; : >"$OWNERS_HIT"  # every OWNER that credited a unit by name (§3a-bis)
INSTALLER_FILES="$TMPR/installers"; : >"$INSTALLER_FILES"
PH_ARRAYS="$TMPR/ph_arrays"; : >"$PH_ARRAYS"       # `installer<TAB>placeholder` members of PLIST_PLACEHOLDERS
ENVONLY="$TMPR/envonly"; : >"$ENVONLY"             # `installer<TAB>placeholder` with NO DEFAULT (unset ⇒ SKIP)
UNIT_PHS="$TMPR/unit_phs"; : >"$UNIT_PHS"           # `rel<TAB>placeholder` present in that template

# ── small bash-only helpers (no spawns; each writes a global) ──────────────────────────────────
TRIM=""
trim() { # <string> → $TRIM, both ends stripped of spaces/tabs (no subshell: see the header on bash 3.2)
    TRIM="$1"
    while [ "${TRIM# }" != "$TRIM" ]; do TRIM="${TRIM# }"; done
    while [ "${TRIM#	}" != "$TRIM" ]; do TRIM="${TRIM#	}"; done
    while [ "${TRIM% }" != "$TRIM" ]; do TRIM="${TRIM% }"; done
    while [ "${TRIM%	}" != "$TRIM" ]; do TRIM="${TRIM%	}"; done
}

STEM=""
stem_of() { # <path> → $STEM, the unit's identity: `eldato-ai-drainer` for both halves of a pair
    STEM="${1##*/}"
    STEM="${STEM%.service}"; STEM="${STEM%.timer}"; STEM="${STEM%.plist}"
}

# A unit may have SEVERAL declared owners. §3 joins them with `, ` for the log line, and §4b has to ask
# the same question of each of them, so the splitting lives here rather than being re-derived (and
# re-drifted) at the call site. Writes a global: no subshell, no array (bash 3.2).
INSTALLER_LIST=""
split_installers() { # <"a.sh, b.sh"> → $INSTALLER_LIST (space-separated, trimmed)
    local r="$1" first
    INSTALLER_LIST=""
    while [ -n "$r" ]; do
        first="${r%%, *}"
        if [ "$first" = "$r" ]; then r=""; else r="${r#*, }"; fi
        trim "$first"
        [ -n "$TRIM" ] && INSTALLER_LIST="$INSTALLER_LIST $TRIM"
    done
}

# ⛔ A SCOPE CLAIM IS ONLY AS GOOD AS THE LOOP THAT MAKES IT TRUE (the proving token is re-checked in
# §2), and a sweep is NOT recursive where the installer's own loop is not.
SCOPE_HIT=""
scope_covers() { # <unit-path-relative-to-root> → $SCOPE_HIT (installer, or empty)
    local rel="$1" installer glob token dir base
    SCOPE_HIT=""
    while IFS='|' read -r installer glob token; do
        [ -n "${installer:-}" ] || continue
        dir="${glob%/*}"; base="${rel#"$dir"/}"
        [ "$base" != "$rel" ] || continue              # not under this directory at all
        [ "${base#*/}" = "$base" ] || continue         # DEEPER than one level ⇒ a sweep at this depth misses it
        case "$base" in
            ${glob##*/})
                # ⛔ ONE FAILED ROW WITHDRAWS THE WHOLE CLAIM: the rows for one (installer, glob) are a
                # CONJUNCTION, so a pair with any failed row covers nothing. Matched from a pre-built
                # string rather than one grep per (row × template) — see PERFORMANCE.
                case "$SCOPES_BAD_LIST" in
                    *"|${installer}|${glob}|"*) continue ;;
                esac
                SCOPE_HIT="$installer"; return 0 ;;
        esac
    done <"$SCOPES"
    return 1
}

# ⛔ THE REFERENCE RULE, applied identically everywhere: the stem must appear as a WHOLE TOKEN — not
# preceded by an identifier character, and followed by end, a non-identifier character, or the unit's
# own extension. This is why it is not `grep -F`:
#   `eldato-ai-drainer.service`             → REFERENCED
#   `UNIT_SRC_SERVICE="eldato-ai-drainer"`  → REFERENCED
#   `eldato-ai-drainerX`                    → not (longer name)
#   `scripts/cell-self-pin.sh`              → not (a SCRIPT sharing the prefix is not the unit) — which
#                                             matters: that spelling is in eight installer comments.
# ⛔ NO PIPELINE IN THIS PATH. An earlier form was `grep -v … | grep -q …`, which under `set -o
# pipefail` returns 141 whenever the `-q` exits early and SIGPIPEs the filter: measured as 6 spurious
# UNOWNED rows on the LARGEST installers, i.e. a verdict that depended on file size.

# ── DISCOVERY: the universe of shipped templates ───────────────────────────────────────────────
# ⛔ The universe is DECLARED, not globbed from whatever looks like a unit: these two directories are
# the repo's unit templates and nothing else is. A file dropped in either is audited whether or not
# anyone remembered it — and each directory that EXISTS must yield at least one unit, so an arm that
# silently stops discovering a directory reads as a FAILURE rather than as a clean audit. That is the
# cheapest weakening to write by accident (`find` pointed at one dir) and the most expensive to miss.
n_sysd=0
n_launchd=0
if [ -d "$ROOT/templates/systemd" ]; then
    # ⛔ `! -name '.*'`: a macOS `.DS_Store` is not a unit, and auditing it as an orphan would make
    # this test RED on a developer's box for a file Finder wrote. The launchd arm is already safe —
    # its `-name '*.plist'` excludes dotfiles.
    find "$ROOT/templates/systemd" -maxdepth 1 -type f ! -name '.*' 2>/dev/null | LC_ALL=C sort >>"$UNITS"
fi
if [ -d "$ROOT/templates/launchd" ]; then
    find "$ROOT/templates/launchd" -type f -name '*.plist' 2>/dev/null | LC_ALL=C sort >>"$UNITS"
fi
n_units=0
while IFS= read -r u; do
    [ -n "$u" ] || continue
    n_units=$((n_units + 1))
    stem_of "$u"; printf '%s\n' "$STEM" >>"$STEMS"
    case "$u" in
        "$ROOT/templates/systemd/"*) n_sysd=$((n_sysd + 1)) ;;
        "$ROOT/templates/launchd/"*) n_launchd=$((n_launchd + 1)) ;;
    esac
done <"$UNITS"
if [ "$n_units" -eq 0 ]; then
    bad "DISCOVERY FOUND ZERO templates under $ROOT/templates/systemd and $ROOT/templates/launchd — an audit over an empty universe passes everything, so this is a failure and not a vacuous pass"
fi
if [ -d "$ROOT/templates/systemd" ] && [ "$n_sysd" -eq 0 ]; then
    bad "DISCOVERY FOUND ZERO units in $ROOT/templates/systemd, which EXISTS — a directory that is skipped audits as clean, which is the weakening this test exists to refuse"
fi
if [ -d "$ROOT/templates/launchd" ] && [ "$n_launchd" -eq 0 ]; then
    bad "DISCOVERY FOUND ZERO .plist templates in $ROOT/templates/launchd, which EXISTS — a directory that is skipped audits as clean, which is the weakening this test exists to refuse"
fi

# ── 0. the declaration file itself ─────────────────────────────────────────────────────────────
echo "── declarations ($DECL_REL) ──"
if [ ! -f "$ROOT/$DECL_REL" ]; then
    bad "$DECL_REL is MISSING under $ROOT — without it nothing can be declared owner or not-unit, so every template in the universe is unauditable"
    echo
    echo "FAIL: declarations missing"
    exit 1
fi
ok "$DECL_REL present"

# Every record is validated as it is read, so a malformed line is a NAMED failure rather than a
# silently ignored entry — an ignored ALLOW line would read as an orphan and an ignored NOTUNIT line
# as an undeclared installer.
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    # ⛔ A `#` INSIDE A FIELD IS NOT A COMMENT. The whole line used to be cut at the FIRST `#`, so a
    # proving token containing one was silently TRUNCATED: `LABEL="com.eldato.${UNIT_NAME#eldato-}"`
    # was checked as `LABEL="com.eldato.${UNIT_NAME`, and a drifted derivation still verified
    # (MEASURED). A comment now needs a line-leading `#`, or one preceded by whitespace.
    case "$line" in
        '#'*) continue ;;
    esac
    line="${line%%[[:space:]]#*}"
    trim "$line"; line="$TRIM"
    [ -n "$line" ] || continue
    kind="${line%%|*}"
    rest="${line#*|}"
    case "$kind" in
        OWNER)
            trim "$rest"; rest="$TRIM"
            if [ -z "$rest" ]; then bad "line $lineno: OWNER with no path"; continue; fi
            printf '%s\n' "$rest" >>"$OWNERS" ;;
        SCOPE)
            inst="${rest%%|*}"; tail1="${rest#*|}"
            glob="${tail1%%|*}"; token="${tail1#*|}"
            trim "$inst"; inst="$TRIM"
            trim "$glob"; glob="$TRIM"
            trim "$token"; token="$TRIM"
            if [ -z "$inst" ] || [ -z "$glob" ] || [ -z "$token" ]; then
                bad "line $lineno: SCOPE needs <installer>|<glob>|<proving-token>, got '${line}'"
                continue
            fi
            printf '%s|%s|%s\n' "$inst" "$glob" "$token" >>"$SCOPES" ;;
        NOTUNIT)
            path="${rest%%|*}"; reason="${rest#*|}"
            trim "$path"; path="$TRIM"
            if [ "$reason" = "$rest" ] || [ -z "$path" ]; then
                bad "line $lineno: NOTUNIT needs <path>|<reason>, got '${line}'"
                continue
            fi
            trim "$reason"; reason="$TRIM"
            if [ -z "$reason" ]; then
                bad "line $lineno: NOTUNIT '$path' has NO reason — an installer-shaped file excluded without one is indistinguishable from a glob that could not reach it, which is #4217 itself"
                continue
            fi
            printf '%s|%s\n' "$path" "$reason" >>"$NOTUNITS" ;;
        ALLOW)
            unit="${rest%%|*}"; reason="${rest#*|}"
            trim "$unit"; unit="$TRIM"
            if [ "$reason" = "$rest" ] || [ -z "$unit" ]; then
                bad "line $lineno: ALLOW needs <unit-stem>|<reason>, got '${line}'"
                continue
            fi
            trim "$reason"; reason="$TRIM"
            if [ -z "$reason" ]; then
                bad "line $lineno: ALLOW '$unit' has NO reason — a template nobody installs is exactly the state this audit exists to catch, so the exception must say why"
                continue
            fi
            # A reason must SAY something: a stub satisfies "non-empty" without answering, so `-`,
            # `n/a`, `none`, `todo` and friends are refused alongside the empty string.
            stub="$(printf '%s' "$reason" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
            case "$stub" in
                -|na|n/a|none|nil|todo|tbd|why|reason|unknown)
                    bad "line $lineno: ALLOW '$unit' reason '$reason' is a STUB — it must name what makes the unit uninstallable and what would change that"
                    continue ;;
            esac
            printf '%s|%s\n' "$unit" "$reason" >>"$ALLOWS" ;;
        GATED)
            # GATED|<unit-stem>|<ph[,ph…]>|<reason> — ownership that only HOLDS WHEN THE PLACEHOLDERS ARE
            # SET. ⛔ It ANNOTATES an owner; it never substitutes for one (see §4b(ii)), because
            # "installed by a sweep, except on every box that has not set X" is a claim that needs the
            # sweep AND a reason, not a reason alone.
            unit="${rest%%|*}"; tail1="${rest#*|}"
            phs="${tail1%%|*}"; reason="${tail1#*|}"
            trim "$unit"; unit="$TRIM"
            trim "$phs"; phs="$TRIM"
            if [ "$reason" = "$tail1" ] || [ -z "$unit" ] || [ -z "$phs" ]; then
                bad "line $lineno: GATED needs <unit-stem>|<placeholder[,placeholder]>|<reason>, got '${line}'"
                continue
            fi
            trim "$reason"; reason="$TRIM"
            if [ -z "$reason" ]; then
                bad "line $lineno: GATED '$unit' has NO reason — an env-gated unit is a unit that installs by nothing on the boxes that matter, so the exception must say why"
                continue
            fi
            stub="$(printf '%s' "$reason" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
            case "$stub" in
                -|na|n/a|none|nil|todo|tbd|why|reason|unknown)
                    bad "line $lineno: GATED '$unit' reason '$reason' is a STUB — it must name what gates the unit and what sets the placeholder"
                    continue ;;
            esac
            printf '%s|%s|%s\n' "$unit" "$phs" "$reason" >>"$GATEDS" ;;
        *)
            bad "line $lineno: unknown record kind '$kind' (expected OWNER|SCOPE|NOTUNIT|ALLOW|GATED)" ;;
    esac
done <"$ROOT/$DECL_REL"
n_owners=$(wc -l <"$OWNERS" | tr -d ' ')
n_scopes=$(wc -l <"$SCOPES" | tr -d ' ')
n_notunits=$(wc -l <"$NOTUNITS" | tr -d ' ')
n_allows=$(wc -l <"$ALLOWS" | tr -d ' ')
n_gateds=$(wc -l <"$GATEDS" | tr -d ' ')
ok "every declaration line parsed (${n_owners} owner, ${n_scopes} scope, ${n_notunits} not-unit, ${n_allows} allow, ${n_gateds} env-gated)"

# ── 1. REVERSE GATE: an installer cannot land invisible ────────────────────────────────────────
# ⛔ THIS IS THE ARM THAT WOULD HAVE CAUGHT #4217. The forward audit can only be as complete as the
# population it is given, and the population here is the declarations file. So every installer-shaped
# file must appear in it — `install-*.sh` / `install-*.py` anywhere under `scripts/` or
# `pi-bootstrap/`, tests excluded. `cell-self-pin.sh` is not `install-*` and is caught by being
# DECLARED; a new `install-foo.sh` anywhere is caught by NOT being declared.
echo "── reverse gate: every installer-shaped file is declared ──"
undeclared=""
n_inst=0
while IFS= read -r f; do
    [ -n "$f" ] || continue
    n_inst=$((n_inst + 1))
    rel="${f#"$ROOT"/}"
    declared=0
    while IFS= read -r d; do
        [ -n "$d" ] || continue
        if [ "$d" = "$rel" ]; then declared=1; break; fi
    done <"$OWNERS"
    if [ "$declared" -eq 0 ]; then
        while IFS='|' read -r d reason; do
            [ -n "${d:-}" ] || continue
            if [ "$d" = "$rel" ]; then declared=1; break; fi
        done <"$NOTUNITS"
    fi
    if [ "$declared" -eq 0 ]; then undeclared="$undeclared $rel"; fi
done < <(find "$ROOT/scripts" "$ROOT/pi-bootstrap" -type f \( -name 'install-*.sh' -o -name 'install-*.py' \) 2>/dev/null \
         | grep -v -e '\.test\.sh$' -e '\.test\.py$' -e '/test_[^/]*\.py$' | LC_ALL=C sort)
if [ "$n_inst" -eq 0 ]; then
    bad "DISCOVERY FOUND ZERO installer-shaped files under $ROOT/scripts and $ROOT/pi-bootstrap — an empty population certifies nothing, so this is a failure rather than a vacuous pass"
elif [ -n "$undeclared" ]; then
    bad "installer-shaped file(s) NOT DECLARED in $DECL_REL — add each to OWNER (it renders units) or NOTUNIT (with the reason it cannot):$undeclared"
else
    ok "all $n_inst installer-shaped files are declared"
fi

cat >"$TMPR/refs.awk" <<'AWK'
# Emits `stem<TAB>owner` for every whole-token reference to a stem on a line of the installer.
# ONE invocation covers every declared installer: the owner is derived from FILENAME (with the audit
# root stripped), because 13 invocations is 13 process spawns and on a loaded fleet box a spawn is
# the expensive thing — the same reasoning that replaced 572 greps with this file.
BEGIN {
    n = 0
    while ((getline s < stemfile) > 0) { if (length(s) > 0) { n++; stems[n] = s } }
    close(stemfile)
}
FNR == 1 { owner = substr(FILENAME, length(root) + 1) }
{
    # ⛔ A COMMENT IS NOT EVIDENCE. Strip `#…` before the match, so the words in prose can never be
    # what owns a unit (measured: one `# TODO: <unit> is not installed yet` line in a declared owner
    # certified a template nothing installs). This can only ever REMOVE a reference, so its failure
    # direction is a false RED rather than a false PASS — and the three installers whose label lives
    # only in a comment are declared by SCOPE with a derivation token, not left to this match.
    # `#` starts a comment at line start or after whitespace, never mid-field — the same rule the
    # declarations parser uses, so a `#`-bearing field cannot be cut in half by the stripper either.
    if ($0 ~ /^[[:space:]]*#/) $0 = ""
    else sub(/[[:space:]]#.*/, "")
    for (i = 1; i <= n; i++) {
        s = stems[i]; L = length(s); from = 1
        while (L > 0) {
            p = index(substr($0, from), s)
            if (p == 0) break
            p = p + from - 1
            before = (p == 1) ? "" : substr($0, p - 1, 1)
            # ⛔ A LEADING `-` IS HOW THE SHELL SPELLS A DEFAULT, NOT AN IDENTIFIER CHARACTER (#4291
            # review, blocking). The shipped `${CONTROLLER_UNIT:-eldato-orchestrator.service}`
            # (`install-controller-service.sh:109`) is that unit's ONLY install reference, and the
            # leading class used to list `-`, so the REAL installer was invisible — while two
            # `log`/`ok` MESSAGE strings reading "… eldato-orchestrator.service is active" were
            # credited in its place. MEASURED on the shipped tree: replacing
            # `scripts/install-controller-service.sh` with a no-op left the audit printing
            # `PASS: 89 assertions, 0 failures` — a false PASS over a controller unit whose only
            # installer installs nothing, the class this file exists to catch.
            # ⛔ BUT A BARE `-` IS NOT A BOUNDARY — `:` IS (#4291 review cycle 2, blocking). The first
            # form of this fix dropped `-` from the leading class outright, and that credited a
            # DIFFERENT, longer, hyphen-prefixed unit: MEASURED, `OTHER_UNIT="team-eldato-fx-orphan.service"`
            # in a declared installer turned an orphan template into `✅ ← owner:` / `PASS: 93`, where
            # the prior head correctly printed `❌ UNOWNED`. So a hyphen is a boundary ONLY as the
            # middle of a shell default — `${X:-stem}` OR `${X-stem}` (POSIX's dash-only form) — and the
            # test is the EXPANSION CONTEXT, not a bare `:` (#4291 review cycle 3, measured): keying on
            # `before2 == ":"` alone rejected `${X-stem}` (a behaviour regression against the prior
            # head, and `${SUDO-sudo -n}` is live 14× in this repo) while still crediting the cycle-1
            # shape one character further out, `team:-stem`. Requiring `${NAME` (with or without the
            # `:`) immediately before the hyphen fixes both ends: every bare `foo-<stem>` and every
            # `…:-<stem>` outside an expansion stays uncredited. `-` STAYS in the trailing class
            # (`eldato-orchestrator-x` is not stem `eldato-orchestrator`; a trailing hyphen is never a
            # default marker either).
            # ⛔ NOTE the trailing `-` in the regex: `substr($0,1,p-1)` INCLUDES the hyphen itself, so
            # the shape to match is `${NAME:-` / `${NAME-` — not `${NAME:` / `${NAME`. (Getting this
            # wrong is silent and fail-CLOSED: it rejected the real installer and the dead-OWNER arm
            # caught it immediately, which is the point of having that arm.)
            if (before == "-") okb = (p > 2 && substr($0, 1, p - 1) ~ /\$\{[A-Za-z_][A-Za-z0-9_]*:?-$/) ? 1 : 0
            else okb = (before == "" || before !~ /[A-Za-z0-9_.]/)
            if (okb) {
                tail = substr($0, p + L)
                if (tail == "") oka = 1
                else if (substr(tail, 1, 1) !~ /[A-Za-z0-9_.-]/) oka = 1
                else if (tail ~ /^\.(service|timer|plist)($|[^A-Za-z0-9_-])/) oka = 1
                else oka = 0
                if (oka && !((s "\t" owner) in seen)) { seen[s "\t" owner] = 1; print s "\t" owner }
            }
            from = p + 1
        }
    }
}
AWK

# ── 2. STALE DECLARATIONS: nothing may name something that is gone ─────────────────────────────
# A forward-only audit is one an operator learns to silence by deleting a stale line, and a stale
# NOTUNIT line is how a real installer stops being checked.
#
# ⛔ A PROVING TOKEN THAT IS MERELY *PRESENT* PROVES A CALL EXISTS, NOT THAT ANYTHING REACHES IT.
# Two measured defects live in that gap, and both are closed here:
#   * the token was the loop HEADER, and `--install`/`--uninstall`/`--status` share it, so it was
#     satisfied by two loops that install nothing (fixed by the exactly-once rule below);
#   * an EMPTIED ITERATION LIST — `for template in ; do` — leaves the install call in place and
#     unreachable, so a line-level token still matches while `--install` places none of the 23 plists.
#     Only block structure can see that, which is why a WILDCARD glob must be proved by a token that
#     sits INSIDE a loop iterating a wildcard (§2b). An EXACT-FILE glob is exempt: its claim is "this
#     installer renders this one file", which the derivation token proves and no sweep is involved.
echo "── stale declarations ──"
stale=""
while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -f "$ROOT/$rel" ] || stale="$stale OWNER:$rel"
done <"$OWNERS"
# §2b — does the token sit inside a loop that iterates a WILDCARD? One awk per wildcard SCOPE row, and
# the answer is a verdict on structure rather than on a line: `for <v> in <something-with-*>; do …`.
cat >"$TMPR/sweep.awk" <<'AWK'
# Prints 1 when `want` occurs INSIDE a `for`/`while` block that iterates a WILDCARD **and** is BOUND to
# the glob's directory `dir` — meaning the header names that directory literally, or names a variable
# whose assignment in this installer contains it. Prints 0 otherwise.
#
# ⛔ WHY BINDING, NOT PRESENCE. "The directory is mentioned SOMEWHERE in the file" was the first rule
# and it was still a blank cheque: MEASURED, a row
#   SCOPE|scripts/install-controller-service.sh|templates/systemd/*.service|[ -f "${t%/}/…" ]
# certified a fabricated `templates/systemd/eldato-fake-orphan.service` — that installer installs ONE
# unit and merely LISTS `templates/systemd` as a candidate path, and the token was a body line of a loop
# over a pin directory. The claim has to be about THIS loop iterating THAT directory.
# ⛔ ONE-LINE SWEEPS COUNT. `for t in "$D"/*.plist; do install_job "$t" || fail=1; done` is the shape a
# future edit produces (`install-launchd.sh` already writes one-line wildcard loops at :2303), and a
# header that both opens and closes on one line must be judged on that line.
# ⛔ FAIL CLOSED AT EOF. `done;`, `done)`, `done 2>/dev/null` are legal terminators; the test accepts
# any non-identifier follower, AND an unbalanced count at EOF reports 0 — so a `done` awk cannot see
# (inside a quoted string or a heredoc) fails CLOSED rather than leaving the block armed forever.
BEGIN { n = 0 }
{ src[++n] = $0 }
END {
    for (i = 1; i <= n; i++) {
        l = src[i]; l = decmt(l)
        if (match(l, /^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=/)) {
            eq = index(l, "=")
            nm = substr(l, 1, eq - 1); sub(/^[[:space:]]*(export[[:space:]]+)?/, "", nm)
            gsub(/[[:space:]]+$/, "", nm)
            if (index(substr(l, eq + 1), dir) > 0) binds[nm] = 1
        }
    }
    depth = 0; inwild = 0; hit = 0
    for (i = 1; i <= n; i++) {
        l = src[i]; l = decmt(l)
        if (depth > 0 && inwild && index(l, want) > 0) hit = 1
        if (l ~ /;[[:space:]]*do[[:space:]]*$/) {
            depth++
            if (depth == 1 && l ~ /(^|[[:space:]])for[[:space:]]/ && index(l, "*") > 0 && bound(l)) inwild = 1
        } else if (l ~ /(^|[[:space:]])for[[:space:]]/ && index(l, "*") > 0 && bound(l) &&
                   match(l, /;[[:space:]]*do([[:space:]]|$)/) > 0 &&
                   match(l, /done([^A-Za-z0-9_]|$)/) > 0) {
            # ⛔ THE TOKEN MUST BE INSIDE *THIS* LOOP, between its `do` and its `done` on the same line.
            # "The line contains a one-line wildcard loop AND the token" was not enough: MEASURED, both
            #   `for t in …; do :; done; install_job "$template" || fail=1`
            #   `for t in /nowhere/*; do install_job "$x" || fail=1; done; for t in …; do :; done`
            # passed while nothing installed the templates.
            dp = match(l, /;[[:space:]]*do([[:space:]]|$)/)
            de = match(l, /done([^A-Za-z0-9_]|$)/)
            if (de > dp) {
                # ⛔ BIND THE *FIRST* LOOP ON THE LINE, not "the line". Two one-line loops can share a
                # line, and MEASURED, `for t in /nowhere/*; do install_job … ; done; for template in
                # "$TEMPLATES_DIR"/*.plist; do :; done` was accepted because the SECOND loop's
                # `$TEMPLATES_DIR` satisfied a binding check that looked at the whole line while the
                # FIRST loop carried the token. The header is the text before the first `; do`; the body
                # is what lies between it and its `done`.
                hdr = substr(l, 1, dp - 1)
                if (index(hdr, "*") > 0 && bound(hdr) && index(substr(l, dp, de - dp), want) > 0) hit = 1
            }
        }
        if (l ~ /^[[:space:]]*done([^A-Za-z0-9_]|$)/) {
            if (depth > 0) { depth--; if (depth == 0) inwild = 0 }
        }
    }
    print (depth == 0 ? hit : 0)
}
# `#` starts a comment at line start or after whitespace, never mid-field — one rule across this file.
function decmt(l) {
    if (l ~ /^[[:space:]]*#/) return ""
    sub(/[[:space:]]#.*/, "", l)
    return l
}
function bound(l,   nm) {
    if (index(l, dir) > 0) return 1
    for (nm in binds) { if (index(l, "$" nm) > 0) return 1 }
    return 0
}
AWK
while IFS='|' read -r inst glob token; do
    [ -n "${inst:-}" ] || continue
    row_stale_before="$stale"
    [ -f "$ROOT/$inst" ] || stale="$stale SCOPE-installer:$inst"
    [ -d "$ROOT/${glob%/*}" ] || stale="$stale SCOPE-dir:${glob%/*}"
    # ⛔ THE PROVING TOKEN. Without it, SCOPE is a claim about an installer nobody re-reads — and the
    # whole reason this file exists is that an ownership claim went stale unnoticed.
    # ⛔ AND IT MUST BE UNIQUE TO THE MECHANISM. A token that occurs more than once cannot distinguish
    # the loop that makes the claim true from one that does not — measured: `for template in
    # "$TEMPLATES_DIR"/*.plist` is the header of THREE loops in install-launchd.sh (`--install`,
    # `--uninstall`, `--status`), so replacing ONLY the `--install` sweep left the audit green while the
    # installer placed none of the 23 plists. `grep -q` cannot see that; a count can.
    if [ -f "$ROOT/$inst" ]; then
        # ⛔ OCCURRENCES, not LINES. `grep -cF` counts matching LINES, so a token written twice on one
        # line reported 1 and passed as unique (measured: `install_job "$template" || fail=1;
        # install_job "$template" || fail=1` → `grep -cF` 1, occurrences 2).
        # ⛔ AND ONLY ON CODE LINES. A token whose only occurrence is a COMMENTED-OUT call satisfied an
        # EXACT-FILE row outright (measured: `# DISABLED (#1234): install_job "$src_plist" || fail=1`
        # → the plist was credited and the audit exited 0), and a doc-comment that repeats the call
        # made a healthy wildcard row NOT-UNIQUE — a false RED. Wildcard rows were saved by §2b, which
        # strips comments; exact-file rows have no such backstop, so the count strips them too.
        tok_n=$(awk -v t="$token" '
            { l = $0
              if (l ~ /^[[:space:]]*#/) l = ""
              else sub(/[[:space:]]#.*/, "", l)
              while ((p = index(l, t)) > 0) { c++; l = substr(l, p + length(t)) } }
            END { print c + 0 }' "$ROOT/$inst" 2>/dev/null)
        case "$tok_n" in ''|*[!0-9]*) tok_n=0 ;; esac
        if [ "$tok_n" -eq 0 ]; then
            stale="$stale SCOPE-token-missing-from:$inst:[$token]"
        elif [ "$tok_n" -gt 1 ]; then
            stale="$stale SCOPE-token-NOT-UNIQUE-in:$inst:[$token] (${tok_n} occurrences — a token shared with a non-installing loop cannot prove the install path, see the SCOPE section of $DECL_REL)"
        else
            case "$glob" in
                *'*'*)
                    # §2b — the wildcard claim needs a wildcard SWEEP around the token, not a line.
                    swept=$(awk -v want="$token" -v dir="${glob%/*}" -f "$TMPR/sweep.awk" "$ROOT/$inst" 2>/dev/null)
                    case "$swept" in
                        1) : ;;
                        *) stale="$stale SCOPE-token-NOT-IN-A-SWEEP-of:$inst:[$token] (the token must sit inside a wildcard loop BOUND to ${glob%/*} — an emptied iteration list such as \`for template in ; do\`, or a loop over some other directory, does not prove this claim)" ;;
                    esac ;;
            esac
        fi

        # ⛔ §2c — THE GLOB MUST BE BOUND TO THE INSTALLER'S OWN MECHANISM, or the declaration is a blank
        # cheque: with only the token rules above, ANY template could be certified by ANY unique string
        # in ANY declared installer, with NO edit to the installer at all. MEASURED:
        #   * a new `templates/systemd/eldato-fake-orphan.service` + one row
        #     `SCOPE|scripts/install-launchd.sh|templates/systemd/eldato-fake-orphan.service|retire_pass || fail=1`
        #     (a line that has nothing to do with templates) → exit 0, `orphaned: 0`, while
        #     install-launchd.sh names neither the unit nor `templates/systemd` at all;
        #   * a new `templates/launchd/newgroup/*.plist` row inheriting the top-level sweep's token →
        #     exit 0, though the sweep is non-recursive and `--status` calls that plist DELEGATED.
        # Two bindings close both, using the SAME comment-stripped whole-token matcher as the forward
        # audit (not a second notion of "references"):
        #   (i)  the glob's DIRECTORY must be referenced by the installer — a claim about a directory an
        #        installer never names is a claim about a directory it does not manage;
        #   (ii) for an EXACT-FILE glob the unit's OWN OTHER SPELLING must be referenced too. These rows
        #        exist for a DERIVED launchd label (`eldato-x` → `com.eldato.x.plist`), so the row must
        #        prove it is about a unit the installer really knows: `com.eldato.x` ⇒ require `eldato-x`.
        #        A basename with no `com.eldato.`/`eldato-` transliteration is NOT bindable this way and is
        #        refused — such a unit belongs in OWNER, where the stem must appear whole.
        # Residual (stated, not hidden): a glob placed under a directory the installer really names, with
        # an exact file whose stem the installer really names in one spelling, is bound but still not
        # proven to be RENDERED — that is the DECLARED RESIDUAL of a source-text audit, and the
        # difference between this and a blank cheque is that the claim now has to be TRUE of a unit the
        # file actually knows.
        if [ -f "$ROOT/$inst" ]; then
            : >"$TMPR/bind.stems"
            printf '%s\n' "${glob%/*}" >>"$TMPR/bind.stems"
            bind_alt=""
            case "$glob" in
                *'*'*) : ;;
                *)
                    stem_of "$glob"
                    case "$STEM" in
                        com.eldato.*) bind_alt="eldato-${STEM#com.eldato.}" ;;
                        eldato-*)     bind_alt="com.eldato.${STEM#eldato-}" ;;
                        *)            bind_alt="" ;;
                    esac
                    if [ -n "$bind_alt" ]; then printf '%s\n' "$bind_alt" >>"$TMPR/bind.stems"; fi ;;
            esac
            awk -v stemfile="$TMPR/bind.stems" -v root="$ROOT/" -f "$TMPR/refs.awk" "$ROOT/$inst" >"$TMPR/bind.refs" 2>/dev/null
            bind_need="${glob%/*}"
            if ! grep -qF -- "$bind_need	" "$TMPR/bind.refs"; then
                stale="$stale SCOPE-glob-dir-NOT-NAMED-by:$inst:[$bind_need] (the row claims every template under a directory this installer never names — a declaration, not an install)"
            fi
            case "$glob" in
                *'*'*) : ;;
                '')
                    ;;
                *)
                    if [ -z "$bind_alt" ]; then
                        stale="$stale SCOPE-exact-file-NO-DERIVED-SPELLING:$inst:[${glob##*/}] (an exact-file row must prove the derived label it exists for; a unit whose stem appears whole belongs in OWNER)"
                    elif ! grep -qF -- "$bind_alt	" "$TMPR/bind.refs"; then
                        stale="$stale SCOPE-exact-file-UNIT-NOT-NAMED-by:$inst:[${glob##*/}] (neither '$bind_alt' nor a derivation of it appears in the installer, so the row certifies a file this installer does not know)"
                    fi ;;
            esac
        fi
    fi
    if [ "$stale" = "$row_stale_before" ]; then
        printf '%s|%s|%s\n' "$inst" "$glob" "$token" >>"$SCOPES_OK"
    else
        printf '%s|%s|%s\n' "$inst" "$glob" "$token" >>"$SCOPES_BAD"
    fi
done <"$SCOPES"
while IFS='|' read -r path reason; do
    [ -n "${path:-}" ] || continue
    [ -f "$ROOT/$path" ] || stale="$stale NOTUNIT:$path"
done <"$NOTUNITS"
# `|installer|glob|` for every pair that has a FAILED row; see scope_covers().
SCOPES_BAD_LIST=""
while IFS='|' read -r bi bg bt; do
    [ -n "${bi:-}" ] || continue
    case "$SCOPES_BAD_LIST" in *"|${bi}|${bg}|"*) : ;; *) SCOPES_BAD_LIST="$SCOPES_BAD_LIST|${bi}|${bg}|" ;; esac
done <"$SCOPES_BAD"
if [ -n "$stale" ]; then
    bad "declaration(s) name something that no longer exists — the list has drifted away from the tree:$stale"
else
    ok "no stale declarations (owners, scopes incl. proving tokens, not-units)"
fi

# ── 2d. RETIRED LABELS ARE INSTALLED BY NOTHING, so no SCOPE may credit one ────────────────────
# `install-launchd.sh --install` SKIPS a retired label (:2598-2606, `is_retired … continue`), and its own
# `--status` calls such a plist DELEGATED. A wildcard sweep therefore does NOT install it, and crediting
# it printed `← scope:` for a template the manifest says is never placed (MEASURED on a fabricated
# `com.eldato.hub-state-check.plist`). Treating RETIRED as exempt also makes the honest declaration
# reachable: without this, `ALLOW|<retired stem>|…` was refused as a DEAD ENTRY because the sweep
# "owned" it — the audit forced a false exception into the one place it forbids.
RETIRED_REL="templates/launchd/RETIRED"
RETIRED_LABELS="$TMPR/retired"; : >"$RETIRED_LABELS"
# ⛔ AN UNREADABLE MANIFEST IS NOT AN EMPTY ONE (#4291 finding 2, and #3268: fail closed, never guess).
# This block used to read the manifest with `done <"$ROOT/templates/launchd/RETIRED"`, and a failing
# redirection is SILENT: the loop body runs ZERO times, RETIRED_LABELS comes out empty, and every
# retired label stops being excluded — so making the file unreadable made the audit MORE permissive,
# the one direction #3268 forbids (MEASURED before this fix: `chmod 000 templates/launchd/RETIRED`
# printed `PASS: 84 assertions, 0 failures`). The audit and the installer would then disagree about
# the same file, because `install-launchd.sh --install/--status` still honour the manifest. The read
# is therefore CHECKED, and a failure is a NAMED red: "could not determine the retired set" and
# "nothing is retired" are different states with different right answers, and guessing the second
# certifies units the manifest says are installed by nothing. The same guard covers a DIRECTORY or a
# dangling symlink in its place (`-e` fails on a broken link, `-L` catches it), and a read that
# errors part-way — `cat` exits non-zero for both, where the redirect does not report it at all.
if [ -e "$ROOT/$RETIRED_REL" ] || [ -L "$ROOT/$RETIRED_REL" ]; then
    if ! cat "$ROOT/$RETIRED_REL" >"$TMPR/retired.raw" 2>/dev/null; then
        bad "$RETIRED_REL exists but CANNOT BE READ — the retired set is a state this audit could not determine, and treating it as empty would credit units \`install-launchd.sh --install\` SKIPS (fail closed, #3268). Fix its permissions and re-run"
    else
        while IFS= read -r l || [ -n "$l" ]; do
            l="${l%%[[:space:]]#*}"
            trim "$l"; l="$TRIM"
            [ -n "$l" ] || continue
            printf '%s\n' "$l" >>"$RETIRED_LABELS"
        done <"$TMPR/retired.raw"
    fi
fi
is_retired_unit() { # <stem> → 0 when the RETIRED manifest lists it
    [ -s "$RETIRED_LABELS" ] || return 1
    grep -qxF -- "$1" "$RETIRED_LABELS" 2>/dev/null
}

# ── 2e. IS AN UNSET PLACEHOLDER A SKIP? (the ENV-GATED arm, agent-infra#4291 P2) ────────────────
# `install_job` SKIPS a template when one of its `{{NAME}}` placeholders resolves EMPTY
# (`install-launchd.sh:1523-1529`: `for ph in "${PLIST_PLACEHOLDERS[@]}" … [ -z "${!ph:-}" ]`). On
# a box without those values the unit is installed by NOTHING — while the forward audit printed a bare
# `✅ … ← scope:` for it, which reads as "installed". MEASURED on the shipped tree: on a cell,
# `com.eldato.ai-multi-repo` is skipped for all three `{{AI_MULTI_REPO_*}}`, and
# `templates/launchd/com.eldato.corruption-canary.plist` for `{{SWARM_ROOT}}` — the justification lived
# in a PR body, nowhere a machine or a later reader could check it. So the case is now a DECLARATION
# (GATED) with three mechanical checks (§4b) and a completeness arm in the forward audit (§3).
#
# Two data sets are derived from the INSTALLERS rather than restated here, because a second hand-kept
# list is the drift this file exists to refuse:
#   PH_ARRAYS  every name in any declared installer's `PLIST_PLACEHOLDERS` array — the list the skip
#              arm iterates. A GATED row naming a name outside it describes a skip that never happens.
#   ENVONLY    the subset of those names that the installer assigns EXACTLY ONCE, as `NAME="${NAME:-}"`
#              — i.e. with NO DEFAULT. ⛔ The "exactly once" clause is what stops the rule from
#              swallowing a name that merely starts empty and is then defaulted: `TORTOISE_REPO` is
#              `TORTOISE_REPO="${TORTOISE_REPO:-}"` at `:186` and is then set by the fallback loop at
#              `:190`, so it has a default and is NOT env-only. Without that clause every template
#              naming `{{TORTOISE_REPO}}` would demand a GATED row it does not need.
while IFS= read -r o; do
    [ -n "$o" ] || continue
    [ -f "$ROOT/$o" ] && printf '%s\n' "$ROOT/$o" >>"$INSTALLER_FILES"
done <"$OWNERS"
while IFS='|' read -r inst rest_glob rest_tok; do
    [ -n "${inst:-}" ] || continue
    [ -f "$ROOT/$inst" ] && printf '%s\n' "$ROOT/$inst" >>"$INSTALLER_FILES"
done <"$SCOPES"
sort -u "$INSTALLER_FILES" -o "$INSTALLER_FILES"

cat >"$TMPR/ph_arrays.awk" <<'AWK'
# `installer<TAB>placeholder` for every member of that installer's PLIST_PLACEHOLDERS array.
FNR == 1 { inarr = 0 }
{
    f = substr(FILENAME, length(root) + 1)
    if ($0 ~ /^[ \t]*PLIST_PLACEHOLDERS=\(/) { inarr = 1; next }
    if (inarr) {
        if ($0 ~ /^[ \t]*\)/) { inarr = 0; next }
        l = $0; sub(/[ \t]#.*$/, "", l); gsub(/^[ \t]+|[ \t]+$/, "", l)
        if (l != "") print f "\t" l
    }
}
AWK

cat >"$TMPR/envonly.awk" <<'AWK'
# NO DEFAULT = a member of PLIST_PLACEHOLDERS (so `install_job` really skips on it, `:1521-1533`) that
# the installer never GIVES A VALUE TO. There are three ordinary shapes, and the first audit of this
# arm knew only the third (#4291 finding 1):
#   1. named in the array and assigned NOWHERE in the installer — the value can only come from the
#      operator's environment. MEASURED: `{{NEW_GATE_XYZ}}` added to the array with no assignment line
#      left the audit printing `✅ … ← scope:` / `PASS: 54 assertions, 0 failures` while `install_job`
#      returned 0 with `SKIP … unresolved placeholder(s)` — the audit certified a unit that installs
#      by nothing. (`HOME`/`PATH` are the one exemption; see SHELL_AMBIENT in the caller, which is
#      itself checked so a name that gains an assignment cannot hide in it.)
#   2. assigned ONCE to the literal empty string — `PH=""` supplies no value.
#   3. assigned `NAME="${NAME:-}"` ANY number of times — an empty default is still no default. The
#      old rule demanded EXACTLY ONE such assignment, so `PH="${PH:-}"` twice escaped it.
# ⛔ One assignment that supplies a value is enough to give the name a default, and that is what keeps
# the rule from swallowing `TORTOISE_REPO` (empty default, then set by the fallback loop) or
# `AGENT_INFRA_PATH`/`SWARM_ENV_FILE`/`PYTHON_BIN` (each with a real fallback): those templates must
# NOT be forced to declare a GATED row.
# Output: `<kind>TAB<installer>TAB<name>`; the caller keeps `no-value` and (non-ambient)
# `never-assigned` rows as ENVONLY, and uses the orthogonal `value-assigned` rows to check that the
# ambient exemption is not stale.
FNR == 1 { inarr = 0 }
{
    f = substr(FILENAME, length(root) + 1)
    if ($0 ~ /^[ \t]*PLIST_PLACEHOLDERS=\(/) { inarr = 1; next }
    if (inarr) {
        if ($0 ~ /^[ \t]*\)/) { inarr = 0; next }
        l = $0; sub(/[ \t]#.*$/, "", l); gsub(/^[ \t]+|[ \t]+$/, "", l)
        if (l != "") arr[f, l] = 1
        next
    }
    if (match($0, /^[ \t]*[A-Z_][A-Z0-9_]*=/)) {
        s = substr($0, RSTART, RLENGTH); gsub(/^[ \t]*|=/, "", s)
        k = f SUBSEP s
        cnt[k]++
        rest = substr($0, RSTART + RLENGTH)
        val = supplies_value(rest, s)
        if (val) vseen[k] = -1
        else if (!(k in vseen)) vseen[k] = 1
    }
}

# does this assignment RHS SUPPLY A VALUE? ⛔ The answer must be "no" for every ORDINARY EMPTY
# spelling, and the first draft answered a narrower question — it listed the two spellings it knew
# (`PH=""`, `PH="${PH:-}"`) and treated EVERYTHING ELSE as a value, so `PH=` (bare), `PH=${PH:-}`
# (unquoted), `PH="${PH-}"`, `PH="${PH:=}"` and `PH="$PH"` all escaped it and the audit certified a unit
# `install_job` SKIPS (#4291 review finding 1, measured: four such units → `PASS: 11 assertions`).
# The test is therefore INVERTED: strip the comment, the quotes, the whitespace and every SELF-reference
# token, and ask whether anything is left. Leftover text, another variable (`$OTHER`) or a command
# substitution is a value; nothing left is no value. An unrecognised shape that leaves nothing behind
# therefore FAILS CLOSED (demands the GATED row) instead of passing silently.
function supplies_value(rhs, name,   g, tail) {
    g = rhs
    sub(/[ \t]+#.*$/, "", g)                     # a trailing comment is not part of the value
    gsub(/["']/, "", g); gsub(/[ \t]/, "", g)
    if (g == "") return 0                        # PH=   PH=""   PH=''
    while (match(g, ("[$][{]" name "([:][-=]|[-=])?[}]"))) \
        g = substr(g, 1, RSTART - 1) substr(g, RSTART + RLENGTH)
    while (match(g, ("[$]" name))) {
        tail = substr(g, RSTART + RLENGTH, 1)
        if (tail ~ /[A-Za-z0-9_]/) break          # `$NAMEX` is a DIFFERENT variable
        g = substr(g, 1, RSTART - 1) substr(g, RSTART + RLENGTH)
    }
    return (g != "")
}
END {
    for (k in arr) {
        split(k, a, SUBSEP); kk = a[1] SUBSEP a[2]
        # `value-assigned` is an ORTHOGONAL fact (does ANY assignment supply a value?), so the ambient
        # exemption below is checked against the installer's assignments and not against whichever
        # no-default rule this file happens to run — otherwise a change to the classification would
        # report the exemption as stale and send a reader to the wrong line.
        if (cnt[kk] > 0 && vseen[kk] < 0) print "value-assigned\t" a[1] "\t" a[2]
        if (cnt[kk] == 0) print "never-assigned\t" a[1] "\t" a[2]
        else if (vseen[kk] > 0) print "no-value\t" a[1] "\t" a[2]
    }
}
AWK

cat >"$TMPR/unit_phs.awk" <<'AWK'
# `rel<TAB>placeholder` for every `{{NAME}}` in a template, using the SAME raw test `install_job`
# uses (`grep -q "{{$ph}}" "$template"`): a placeholder inside an XML comment still SKIPS the unit,
# so a narrower scan here would under-report the templates the installer refuses to place.
{
    line = $0
    while (match(line, /\{\{[A-Za-z0-9_]+\}\}/)) {
        print substr(FILENAME, length(root) + 1) "\t" substr(line, RSTART + 2, RLENGTH - 4)
        line = substr(line, RSTART + RLENGTH)
    }
}
AWK

PH_KINDS="$TMPR/ph_kinds"; : >"$PH_KINDS"
if [ -s "$INSTALLER_FILES" ]; then
    # shellcheck disable=SC2046
    awk -v root="$ROOT/" -f "$TMPR/ph_arrays.awk" $(cat "$INSTALLER_FILES") | sort -u >"$PH_ARRAYS"
    # shellcheck disable=SC2046
    awk -v root="$ROOT/" -f "$TMPR/envonly.awk" $(cat "$INSTALLER_FILES") | sort -u >"$PH_KINDS"
fi
# ── the ONE exemption, and it is checked rather than trusted ────────────────────────────────────
# `HOME` and `PATH` are set by every shell that can run an installer, so `[ -z "${!ph:-}" ]` cannot
# fire for them; demanding a GATED row for the ~20 shipped templates that name `{{HOME}}`/`{{PATH}}`
# would be a false red, and a false red is how this arm gets deleted. They are NOT a hand-kept list of
# TREE data (the drift this file refuses) but a fact about shells, and the exemption is therefore
# checked: a name any installer GIVES A VALUE TO cannot be ambient, so it cannot hide here. A fixture
# tree names neither, and its PERSECUTED names are all non-ambient, so the exemption is inert there
# rather than wrong.
SHELL_AMBIENT="HOME PATH"
amb_assigned=""
if [ -s "$PH_KINDS" ]; then
    while IFS='	' read -r kind inst name; do
        [ -n "${name:-}" ] || continue
        case "$kind" in
            no-value)       printf '%s\t%s\n' "$inst" "$name" >>"$ENVONLY" ;;
            value-assigned) amb_assigned="$amb_assigned $name" ;;
            never-assigned)
                case " $SHELL_AMBIENT " in
                    *" $name "*) : ;;
                    *) printf '%s\t%s\n' "$inst" "$name" >>"$ENVONLY" ;;
                esac ;;
            *)              : ;;
        esac
    done <"$PH_KINDS"
fi
amb_stale=""
for amb in $SHELL_AMBIENT; do
    case "$amb_assigned " in *" $amb "*) amb_stale="$amb_stale $amb" ;; esac
done
if [ -n "$amb_stale" ]; then
    bad "SHELL_AMBIENT exemption is STALE for:$amb_stale — an audited installer now GIVES that name a value, so it has a default and the exemption would hide a real \`install_job\` skip. Remove it from SHELL_AMBIENT"
else
    ok "the shell-ambient placeholders ($(printf '%s' "$SHELL_AMBIENT" | tr ' ' ',' | sed 's/,$//')) are exempt from GATED rows, and no installer gives them a value"
fi
# ⛔ AN UNREADABLE TEMPLATE IS NOT A TEMPLATE WITH NO PLACEHOLDERS (#4291 review, blocking).
# This was the read the whole GATED arm depends on, and it failed OPEN: `unit_phs.awk` printed
# `fatal: cannot open file … Permission denied` and exited non-zero, and the line read that failure as
# success — so `$UNIT_PHS` came out SHORT, §3's completeness arm had nothing to demand for the
# template it never read, and the audit printed `PASS` over exactly the unit it failed to read.
# MEASURED before this fix: a new template carrying `{{SWARM_ROOT}}` with no GATED row was
# `❌ … FAIL: 1` while readable, and `✅ … ← scope:` / `PASS: 90 assertions, 0 failures` after
# `chmod 000` on that one file — making the audit MORE permissive, the direction #3268 forbids.
# Its neighbours all fail closed (declarations unreadable → `FAIL: 45`; `scripts/install-launchd.sh`
# unreadable → `FAIL: 27`), which is what makes this read the one asymmetric one. BOTH halves are
# checked: readability of every discovered template up front, AND the scan's own exit status —
# because a file can be readable at discovery and gone by the read (a reaped worktree), and because
# a truncated read is the same lie as no read. "Could not determine" ≠ "there is nothing to demand".
unreadable_units=""
while IFS= read -r u; do
    [ -n "$u" ] || continue
    [ -r "$u" ] || unreadable_units="$unreadable_units ${u#"$ROOT"/}"
done <"$UNITS"
if [ -n "$unreadable_units" ]; then
    bad "unit template(s) UNREADABLE:${unreadable_units} — the placeholders of a template this audit cannot read are a state it could NOT DETERMINE, and a GATED row it cannot demand is a skip it then certifies. Fix the permissions and re-run (fail closed, #3268)"
else
    ok "every discovered unit template is readable, so the placeholder scan sees every template \`find\` DISCOVERS (discovery itself is \`-type f\`, so a SYMLINKED template is outside this population — a declared residual)"
fi
if [ -s "$UNITS" ]; then
    # shellcheck disable=SC2046
    if awk -v root="$ROOT/" -f "$TMPR/unit_phs.awk" $(cat "$UNITS") >"$TMPR/unit_phs.raw" 2>"$TMPR/unit_phs.err"; then
        sort -u "$TMPR/unit_phs.raw" >"$UNIT_PHS"
    else
        # `rc` first: the very next command overwrites `$?`.
        rc=$?
        : >"$TMPR/unit_phs.raw"
        : >"$UNIT_PHS"
        bad "the placeholder scan FAILED (rc=${rc}): $(head -1 "$TMPR/unit_phs.err" 2>/dev/null | cut -c1-200) — reading a failed scan as 'no placeholders' is how an unreadable template certified itself. Treat the GATED arm as undetermined until this passes (fail closed, #3268)"
    fi
fi
# Space-delimited `installer|placeholder` PAIRS, so the completeness arm in §3 matches with `case`
# instead of one grep per (template × placeholder) — the expensive-spawn rule in PERFORMANCE. ⛔ PAIRS,
# not names (#4291 review finding 2): the question is whether the installer that actually places THIS
# template is env-only for that placeholder. Installer A giving `X` a default DOES install the unit
# even when installer B leaves `X` empty, and a name-only match turned that into a false red that only
# got likelier once this lane recognised more no-default shapes. Empty is legal: a fixture tree may
# declare no gated placeholder at all.
ENVONLY_PAIRS=" $(awk -F'\t' '$2 != "" { print $1 "|" $2 }' "$ENVONLY" 2>/dev/null | tr '\n' ' ')"

# ── 3. FORWARD AUDIT: every shipped template resolves to an owner ──────────────────────────────
echo "── forward audit: templates/systemd + templates/launchd/** ──"

# ONE awk pass over every declared installer (`stem<TAB>owner` rows). 572 greps → 1 spawn; see
# PERFORMANCE in this file's header.
owner_args=""
n_owner_files=0
while IFS= read -r o; do
    [ -n "$o" ] || continue
    [ -f "$ROOT/$o" ] || continue
    owner_args="$owner_args $ROOT/$o"
    n_owner_files=$((n_owner_files + 1))
done <"$OWNERS"
if [ "$n_owner_files" -gt 0 ]; then
    # shellcheck disable=SC2086
    awk -v stemfile="$STEMS" -v root="$ROOT/" -f "$TMPR/refs.awk" $owner_args >"$REFS"
fi

orphans=""
n_gated_units=0
while IFS= read -r u; do
    [ -n "$u" ] || continue
    rel="${u#"$ROOT"/}"
    stem_of "$u"; stem="$STEM"
    how=""; who=""

    # (a) every declared installer that references the stem as a whole token. ALL of them are named:
    # the audit asserts that an owner EXISTS, and printing only the first would hide the other
    # references a reader needs to judge it (see DECLARED RESIDUAL in this file's header).
    #
    # ⛔ AND A NAME FROM THE OTHER PLATFORM PROVES NOTHING. A launchd template's identity is a
    # `com.*` label and a systemd unit's is never one, so a stem match across that boundary is a
    # COLLISION, not an install. MEASURED: `templates/launchd/harness-apply/eldato-harness-apply.plist`
    # — which `install-harness-apply-timer.sh` never renders, since it renders
    # `$LAUNCHD_TEMPLATES_DIR/$LABEL.plist` — was credited to THREE owners by inheriting the systemd
    # name `eldato-harness-apply`, and `templates/systemd/com.eldato.worker-supply.service` was
    # credited to `install-worker-supply.sh` whose only `com.eldato.worker-supply` reference is a `die`
    # message naming the LAUNCHD template. Both exits were 0. Same idea as §2c-ii, on the OWNER path.
    name_ok=1
    case "$rel" in
        *.plist) case "$stem" in com.*) : ;; *) name_ok=0 ;; esac ;;
        *)       case "$stem" in com.*) name_ok=0 ;; *) : ;; esac ;;
    esac
    while [ "$name_ok" -eq 1 ] && IFS='	' read -r s o; do
        [ -n "${s:-}" ] || continue
        if [ "$s" = "$stem" ]; then
            if [ -z "$who" ]; then who="$o"; else who="$who, $o"; fi
        fi
    done <"$REFS"
    [ -n "$who" ] && how="owner"

    # (b) a declared directory sweep covers it (only if the sweep verified in §2 — and never for a
    # label the RETIRED manifest retires: `--install` skips those, so a sweep does not install them)
    if [ -z "$how" ]; then
        if ! is_retired_unit "$stem" && scope_covers "$rel" && [ -n "$SCOPE_HIT" ]; then
            how="scope"; who="$SCOPE_HIT"
        fi
    fi

    # (c) an ALLOW entry with a reason
    if [ -z "$how" ]; then
        while IFS='|' read -r unit reason; do
            [ -n "${unit:-}" ] || continue
            if [ "$unit" = "$stem" ]; then how="allow-list"; who="$reason"; break; fi
        done <"$ALLOWS"
    fi

    if [ -z "$how" ]; then
        if is_retired_unit "$stem"; then
            bad "UNOWNED ${rel} — '${stem}' is listed in templates/launchd/RETIRED, which makes it a label NOTHING installs (\`--install\` skips it), and a sweep cannot credit it. Delete the template, or declare it ALLOW|<stem>|<why>."
        else
            bad "UNOWNED ${rel} — no declared installer references '${stem}', no directory sweep covers it, and it is not allow-listed with a reason. Either point an installer at it, or declare it in $DECL_REL"
        fi
        orphans="$orphans $rel"
    else
        printf '%s\t%s\t%s\n' "$rel" "$how" "$who" >>"$RESOLVED"

        # (d) ⛔ AN UNSET-PLACEHOLDER SKIP IS NOT AN INSTALL (§2e, agent-infra#4291 P2). `install_job`
        # SKIPs a template whose placeholder resolves empty, so on such a box the unit below is placed
        # by NOTHING — while the line printed for it said `← scope:` with no qualification, and the
        # reason lived in a PR body. So: a template carrying a NO-DEFAULT placeholder must have a GATED
        # row for it, or the audit refuses to credit the surface silently.
        gated_phs=""
        while IFS='|' read -r gu gphs greason; do
            [ -n "${gu:-}" ] || continue
            if [ "$gu" = "$stem" ]; then gated_phs="$gphs"; break; fi
        done <"$GATEDS"
        if [ "$how" != "allow-list" ]; then
            owners="$(printf '%s' "$who" | tr ',' ' ')"
            while IFS='	' read -r urel uph; do
                [ -n "${uph:-}" ] || continue
                [ "$urel" = "$rel" ] || continue
                # ⛔ EVERY owning installer must leave this placeholder empty. One that GIVES it a value
                # places the unit, so demanding a GATED row for it would be a false red — and an
                # installer that does not carry the name in its `PLIST_PLACEHOLDERS` never skips on it
                # at all (the arm iterates that array), so it installs the unit too.
                envonly_here=1
                for inst in $owners; do
                    case "$ENVONLY_PAIRS " in
                        *" $inst|$uph "*) : ;;
                        *) envonly_here=0 ;;
                    esac
                done
                [ "$envonly_here" -eq 1 ] || continue
                case ",${gated_phs}," in
                    *",${uph},"*) : ;;
                    *) bad "${rel} — '{{${uph}}}' has NO DEFAULT in its installer, so \`install_job\` SKIPS this template whenever it is unset: on that box the unit is installed by NOTHING, and a bare \`← ${how}:\` line reads as an install. Declare GATED|${stem}|${uph}|<why it is env-gated and what sets it> in $DECL_REL" ;;
                esac
            done <"$UNIT_PHS"
        fi

        if [ -n "$gated_phs" ]; then
            n_gated_units=$((n_gated_units + 1))
            ok "${rel}  ←  ${how}: ${who}  ⚠️ ENV-GATED (${gated_phs}): installed ONLY when that placeholder is set — \`install_job\` SKIPs it otherwise, so this line evidences a DECLARED surface, not an installed unit"
        else
            ok "${rel}  ←  ${how}: ${who}"
        fi
    fi
done <"$UNITS"

# ── 3a-bis. A DECLARED OWNER THAT RESOLVES NOTHING IS A SILENT HOLE ─────────────────────────────
# The ALLOW list has a DEAD-ENTRY arm; OWNER had none, so an OWNER row that credits ZERO units sat in
# the declarations looking like coverage. MEASURED (and the reason this arm exists):
# `OWNER|scripts/install-controller-service.sh` resolved nothing at all, because the boundary matcher
# could not read `:-` — the row was a comment in effect, and the gap was invisible because the unit it
# was written for was credited to two message strings instead. A dead OWNER also means the drift gate
# is one-sided: someone can point an OWNER at a script that installs nothing and only a human reads it.
# ⛔ An OWNER that holds a VERIFIED SCOPE row is exempt, and that is not a loophole: for the sweep
# installers (`install-launchd.sh`) the SCOPE row IS the claim — they place a whole directory and name
# no individual template — so demanding a by-name credit of them would be a false RED. The exemption
# is `$SCOPES_OK`, i.e. rows that passed §2's proving-token validation, never raw declaration text.
# ⛔ AND AN OWNER MAY OWN A UNIT OUTSIDE THIS UNIVERSE. The universe is `templates/systemd` +
# `templates/launchd/*.plist`; `scripts/orchestrator-harness/install.sh` renders
# `scripts/orchestrator-harness/launchd.plist.template`, which is in neither. Zero audited hits is the
# CORRECT answer for it, so it is declared here WITH A REASON — and like `SHELL_AMBIENT`, the
# exemption is re-checked: if such an owner ever starts crediting an audited template, the exemption
# is STALE and reds, so it cannot quietly become a place a real gap hides.
OWNERS_OUTSIDE="scripts/orchestrator-harness/install.sh"
# The arm is a claim about the SHIPPED declarations, so it is measured there: a fixture tree's OWNER
# rows describe the fixture (an installer that deliberately credits nothing, an ALLOW case), and
# demanding a hit of them would red fixtures built for other rules. The arm's own falsification is
# fixture-free by construction — see the PR's mutation table (delete the unit reference) — and the
# release valve is that a fixture may set UNIT_OWNERSHIP_ROOT; the shipped tree never does.
if [ -n "${UNIT_OWNERSHIP_ROOT:-}" ]; then
    ok "fixture tree — the dead-OWNER arm is a claim about the SHIPPED declarations and is measured there"
else
    awk -F'\t' '$2 == "owner" { n = split($3, a, ", "); for (i = 1; i <= n; i++) print a[i] }' \
        "$RESOLVED" | sort -u >"$OWNERS_HIT"
    dead_owners=""
    stale_exempt=""
    for o in $OWNERS_OUTSIDE; do
        awk -v s="$o" '$0 == s { f = 1 } END { exit !f }' "$OWNERS_HIT" && stale_exempt="$stale_exempt $o"
    done
    while IFS= read -r o; do
        [ -n "$o" ] || continue
        case " $OWNERS_OUTSIDE " in *" $o "*) continue ;; esac
        # its claim is the sweep, not a by-name reference (§3's SCOPE arm already demands the sweep verify)
        awk -F'|' -v s="$o" '$1 == s { f = 1 } END { exit !f }' "$SCOPES_OK" && continue
        awk -v s="$o" '$0 == s { f = 1 } END { exit !f }' "$OWNERS_HIT" || dead_owners="$dead_owners $o"
    done <"$OWNERS"
    if [ -n "$stale_exempt" ]; then
        bad "OWNERS_OUTSIDE exemption is STALE for:${stale_exempt} — that surface now credits an audited template, so it belongs in the by-name audit, and leaving it exempt would hide the next dead reference"
    else
        ok "the out-of-universe owner exemption (${OWNERS_OUTSIDE}) still credits nothing audited, as declared"
    fi
    if [ -n "$dead_owners" ]; then
        bad "declared OWNER(s) resolve ZERO shipped templates:${dead_owners} — an OWNER row that credits nothing is a comment that reads as coverage, and it hides that the surface's real units are owned by something else (or by nothing). Point it at the unit it installs (a leading \`-\` is a shell default, not an identifier boundary), give it a SCOPE row if it owns a directory, declare it in OWNERS_OUTSIDE if its template lives outside this universe, declare it NOTUNIT if it genuinely cannot own a unit here, or remove the row"
    else
        ok "every declared OWNER credits at least one shipped template, holds a verified SCOPE row, or is a declared out-of-universe owner"
    fi
fi

# ── 3b. THE GATED ROWS THEMSELVES: a declaration that cannot be checked is a comment ──────────
# §3's completeness arm can demand a GATED row; this is what makes the row mean something. Five
# mechanical checks, each of which a wrong row fails:
#   (i)   STALE — the stem must be a shipped template (§3 would otherwise never consult it)
#   (ii)  it must ANNOTATE an owner, never replace one: an unowned or ALLOW-listed unit cannot be
#         "gated", because nothing installs it even when the placeholders ARE set
#   (iii) every named placeholder must really be in the template (`{{NAME}}`)
#   (iv)  every named placeholder must be in the OWNING installer's PLIST_PLACEHOLDERS array — that
#         array is the set the skip arm iterates, so a name outside it describes a skip that never
#         happens (this is the ALLOW/DEAD-ENTRY idea applied to the gated exception)
#   (v)   the skip arm itself must still be there, or the row claims a mechanism that was removed
# Each failure names the row, the installer and the token, so the remedy is one edit rather than a
# re-read of this file.
echo "── env-gated declarations (GATED: owned, but SKIPPED when a placeholder is unset) ──"
n_gated_rows=0
if [ ! -s "$GATEDS" ]; then
    ok "no GATED entries — no audited template carries a no-default placeholder (a template that did, with no row, has already failed in §3)"
else
    while IFS='|' read -r unit phs reason; do
        [ -n "${unit:-}" ] || continue
        n_gated_rows=$((n_gated_rows + 1))

        unit_rel=""; unit_stem=""
        while IFS= read -r u; do
            [ -n "$u" ] || continue
            stem_of "$u"
            if [ "$STEM" = "$unit" ]; then unit_rel="${u#"$ROOT"/}"; unit_stem="$STEM"; break; fi
        done <"$UNITS"
        if [ -z "$unit_rel" ]; then
            bad "GATED '$unit' is STALE — no shipped template has that stem. GATED annotates a template that EXISTS and is owned; it is not a place to declare a unit that is gone (delete the row)."
            continue
        fi

        ghow=""; gwho=""
        while IFS='	' read -r rrel rhow rwho; do
            [ "$rrel" = "$unit_rel" ] || continue
            ghow="$rhow"; gwho="$rwho"; break
        done <"$RESOLVED"
        if [ -z "$ghow" ]; then
            bad "GATED '$unit' annotates a unit the audit did NOT resolve to an owner — GATED never confers ownership, it qualifies it. Point an installer at the template, or declare it ALLOW|<stem>|<why>."
            continue
        fi
        if [ "$ghow" = "allow-list" ]; then
            bad "GATED '$unit' also resolves to the ALLOW list — those are different states: ALLOW says NOTHING installs it, GATED says it installs WHEN the placeholder is set. Keep exactly one."
            continue
        fi

        missing_ph=""
        ph_list="$(printf '%s' "$phs" | tr ',' ' ')"
        for php in $ph_list; do
            grep -qF -- "{{$php}}" "$ROOT/$unit_rel" || missing_ph="$missing_ph $php"
        done
        if [ -n "$missing_ph" ]; then
            bad "GATED '$unit' names placeholder(s)'${missing_ph}' that ${unit_rel} does not contain — a unit cannot be skipped for a placeholder it does not render"
            continue
        fi

        row_bad=""
        split_installers "$gwho"
        for ginst in $INSTALLER_LIST; do
            for php in $ph_list; do
                found_in_array=0
                while IFS='	' read -r arel aph; do
                    [ "$arel" = "$ginst" ] || continue
                    [ "$aph" = "$php" ] || continue
                    found_in_array=1; break
                done <"$PH_ARRAYS"
                if [ "$found_in_array" -eq 0 ]; then
                    row_bad="$row_bad '{{$php}}' is NOT in ${ginst}'s PLIST_PLACEHOLDERS"
                fi
            done
            if ! grep -qF -- 'for ph in "${PLIST_PLACEHOLDERS[@]}"' "$ROOT/$ginst" 2>/dev/null \
               || ! grep -qF -- 'unset_ph="$unset_ph {{$ph}}"' "$ROOT/$ginst" 2>/dev/null; then
                row_bad="$row_bad ${ginst} no longer contains the unset-placeholder SKIP arm"
            fi
        done
        if [ -n "$row_bad" ]; then
            bad "GATED '$unit' describes a skip that does not happen:$row_bad — only a name in the skip arm proves 'unset means not installed'"
        else
            ok "GATED '$unit' verified — ${gwho} SKIPs it when {{${phs}}} is unset; reason recorded"
        fi
    done <"$GATEDS"
fi

# ── 4. ALLOW-LIST HYGIENE: the exception list cannot become the rule ───────────────────────────
# An ALLOW entry is legitimate only while the unit really has no owner. Once an installer references
# it, the entry is a DEAD ENTRY: it silences a unit the audit would have passed, which is precisely
# how an exception list turns into a dumping ground.
echo "── allow-list hygiene ──"
if [ ! -s "$ALLOWS" ]; then
    ok "allow-list is empty — every shipped template resolves to an owner or a verified sweep"
else
    while IFS='|' read -r unit reason; do
        [ -n "${unit:-}" ] || continue
        found=0
        while IFS= read -r u; do
            [ -n "$u" ] || continue
            stem_of "$u"
            if [ "$STEM" = "$unit" ]; then found=1; break; fi
        done <"$UNITS"
        if [ "$found" -eq 0 ]; then
            bad "ALLOW '$unit' is STALE — no shipped template has that stem"
            continue
        fi
        owned_by=""
        while IFS='	' read -r s o; do
            [ -n "${s:-}" ] || continue
            if [ "$s" = "$unit" ]; then owned_by="$o"; break; fi
        done <"$REFS"
        if [ -z "$owned_by" ]; then
            while IFS= read -r u; do
                [ -n "$u" ] || continue
                stem_of "$u"
                if [ "$STEM" = "$unit" ] && ! is_retired_unit "$STEM" && scope_covers "${u#"$ROOT"/}" && [ -n "$SCOPE_HIT" ]; then
                    owned_by="$SCOPE_HIT"; break
                fi
            done <"$UNITS"
        fi
        if [ -n "$owned_by" ]; then
            bad "ALLOW '$unit' is a DEAD ENTRY — '${owned_by}' owns it, so the exception hides an ownership the audit works. Remove the entry"
        else
            ok "ALLOW '$unit' — genuinely unowned, reason recorded"
        fi
    done <"$ALLOWS"
fi

# ── 5. FIXTURES — the audit must FAIL on an orphan, or it certifies nothing ────────────────────
# Each arm builds a throwaway tree and runs THIS FILE against it via UNIT_OWNERSHIP_ROOT, so the
# assertion under test is the shipped one and not a re-implementation of it. ⛔ The section is skipped
# when UNIT_OWNERSHIP_ROOT is set: that invocation is a SUBJECT (a fixture tree), not a second runner,
# and re-entering would recurse forever.
echo "── fixtures (the audit fails for a genuinely orphaned unit) ──"
if [ -n "${UNIT_OWNERSHIP_ROOT:-}" ]; then
    ok "fixtures not run — this invocation audits an alternate root ($ROOT) and IS a fixture subject"
    echo
    echo "templates audited: ${n_units}  (systemd ${n_sysd}, launchd ${n_launchd})  orphaned: $(printf '%s' "$orphans" | wc -w | tr -d ' ')  env-gated: ${n_gated_units}"
    if [ "$FAIL" -eq 0 ]; then
        echo "PASS: ${PASS} assertions, 0 failures — this tree's unit templates all have a declared installer surface"
        exit 0
    fi
    echo "FAIL: ${FAIL} failure(s), ${PASS} passed"
    exit 1
fi

SELF="$HERE/run.sh"
FX="$TMPR/fx"

fixture_root() { # <dir> — an installer-shaped file ONLY. ⛔ It creates no template directory:
    # a fixture that fabricated an empty `templates/systemd` tripped the per-directory discovery floor,
    # which then made every fixture arm report the floor instead of what it was built to measure
    # (measured: fixture E failed "for the wrong reason" under the M11 mutation). A fixture declares
    # exactly the directories it uses.
    mkdir -p "$1/scripts"
    printf '#!/usr/bin/env bash\n# a fixture installer that names nothing.\ntrue\n' >"$1/scripts/install-fake.sh"
}

decl_with() { # <dir> <extra-line>
    mkdir -p "$1/templates"
    {
        printf 'OWNER|scripts/install-fake.sh\n'
        if [ -n "$2" ]; then printf '%s\n' "$2"; fi
    } >"$1/templates/UNIT-OWNERSHIP-DECLARATIONS"
}

fx_unit() { # <dir> <path-relative-to-dir> — lay out one minimal template, creating its directory
    mkdir -p "$1/${2%/*}"
    case "$2" in
        *.plist) printf '<plist/>\n' >"$1/$2" ;;
        *)       printf '[Service]\nExecStart=/bin/true\n' >"$1/$2" ;;
    esac
}

run_fixture() { # <dir> — exit code of the audit against <dir>; output in $TMPR/fxout
    UNIT_OWNERSHIP_ROOT="$1" bash "$SELF" >"$TMPR/fxout" 2>&1
}

# Arm A — a template no installer references ⇒ FAIL, and it must be NAMED.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" ""
fx_unit "$FX" templates/systemd/orphan.service
if run_fixture "$FX"; then
    bad "fixture A: an unowned template PASSED the audit — the forward assertion is inert"
elif grep -q 'UNOWNED templates/systemd/orphan.service' "$TMPR/fxout"; then
    ok "fixture A: unowned template FAILS and is named"
else
    bad "fixture A: audit failed but did not NAME orphan.service — a red that does not say WHAT is unowned is a red nobody can act on: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm B — the same template, now referenced by the declared installer ⇒ PASS.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" ""
fx_unit "$FX" templates/systemd/orphan.service
printf '#!/usr/bin/env bash\nUNIT_SRC="orphan.service"\ninstall -m 0644 "$UNIT_SRC" /etc/systemd/system/\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    ok "fixture B: the same template PASSES once an installer references it"
else
    bad "fixture B: an OWNED template FAILED — the reference rule is too strict to ever pass: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm B2 — NEIGHBOURS must NOT satisfy ownership: one that only shares a SUFFIX (`myorphan.service`,
# which a substring match accepts) and two that only share a PREFIX (`orphanXB.service`,
# `scripts/orphan.sh`, which a substring match on the stem also accepts). ⛔ The first spelling is the
# one that matters: an earlier version of this fixture used only the prefix neighbours, and mutating
# the rule to a plain substring match left it GREEN — measured, because those two are rejected by the
# TRAILING boundary alone. Both boundaries need a neighbour that only the LEADING one excludes.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" ""
fx_unit "$FX" templates/systemd/orphan.service
# ⛔ THE NEIGHBOURS GO ON A CODE LINE, NOT IN A COMMENT. `#…` is stripped before the match (§2 of the
# header), so a comment-only spelling of this fixture would fail because it holds NO reference at all
# and would certify nothing about the whole-token rule — the "failed for the wrong reason" trap this
# section already names for fixture E. `echo` is code, and the reference rule still applies to it.
printf '#!/usr/bin/env bash\necho "see templates/systemd/myorphan.service, templates/systemd/orphanXB.service, scripts/orphan.sh"\nbash scripts/orphan.sh\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture B2: a NEIGHBOUR ('myorphan.service', 'orphanXB.service', 'orphan.sh') was accepted as a reference to 'orphan' — the match has degraded to a substring"
else
    ok "fixture B2: prefix- and suffix-sharing neighbours are NOT references (whole-token rule holds)"
fi

# Arm C — the unowned template, ALLOW-LISTED with a reason ⇒ PASS.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "ALLOW|orphan|Its payload is Linux-4.4-only syscall plumbing; systemd refuses it on every supported kernel, so nothing can install it until the payload is rewritten."
fx_unit "$FX" templates/systemd/orphan.service
if run_fixture "$FX"; then
    ok "fixture C: an allow-listed unit WITH a reason PASSES"
else
    bad "fixture C: an allow-listed unit FAILED — the escape hatch does not work, so the first genuine exception gets forced into an unrelated installer or a silent skip: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm D — the same entry with NO reason ⇒ FAIL.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" "ALLOW|orphan|"
fx_unit "$FX" templates/systemd/orphan.service
if run_fixture "$FX"; then
    bad "fixture D: an allow-list entry with NO reason PASSED — the reason is the only thing separating a decision from an oversight"
else
    ok "fixture D: an allow-list entry with no reason FAILS"
fi

# Arm D2 — a STUB reason is not a reason either.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" "ALLOW|orphan|n/a"
fx_unit "$FX" templates/systemd/orphan.service
if run_fixture "$FX"; then
    bad "fixture D2: a STUB reason ('n/a') PASSED — 'non-empty' is not 'answered'"
else
    ok "fixture D2: a stub reason FAILS"
fi

# Arm E — a sweep is NOT recursive: a SUBdirectory template under a declared top-level sweep is an
# orphan. This is the arm that keeps SCOPE from becoming a blanket "launchd is fine" exemption.
rm -rf "$FX"; fixture_root "$FX"
# The token sits on a BODY line, not the header: §2b asks whether it is inside a wildcard sweep, and
# the header line is what opens that sweep — so a header token is (correctly) "not inside" one.
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/launchd/*.plist|install_job \"\$template\" || fail=1"
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nfor template in "$TEMPLATES_DIR"/*.plist; do\n    install_job "$template" || fail=1\ndone\n' >"$FX/scripts/install-fake.sh"
fx_unit "$FX" templates/launchd/com.fx.top.plist
fx_unit "$FX" templates/launchd/nested/com.fx.nested.plist
if run_fixture "$FX"; then
    bad "fixture E: a SUBDIRECTORY template PASSED under a top-level sweep — SCOPE has become a recursive blanket owning units no installer ever sees"
elif ! grep -q 'UNOWNED templates/launchd/nested/com.fx.nested.plist' "$TMPR/fxout"; then
    bad "fixture E: audit failed for the wrong reason (nested plist not named): $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
elif grep -q 'UNOWNED templates/launchd/com.eldato.fx.plist' "$TMPR/fxout"; then
    # ⛔ THE SCOPE ROW MUST STILL BE VALID HERE, or E would be red because §2c invalidated the row
    # rather than because the sweep is non-recursive — the failure-for-the-wrong-reason trap again.
    bad "fixture E: the TOP-LEVEL plist was also orphaned — the sweep row itself was rejected (${_}): $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
else
    ok "fixture E: a subdirectory template is NOT covered by the top-level sweep (fails; nested named, top-level still owned)"
fi

# Arm F — a DEAD ALLOW entry (the unit gains an owner) must FAIL, or the exception list outlives its
# justification.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "ALLOW|orphan|This reason is long enough to parse, but the unit gains an owner below and the entry must be refused as dead."
fx_unit "$FX" templates/systemd/orphan.service
printf '#!/usr/bin/env bash\nUNIT_SRC="orphan.service"\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture F: a DEAD allow-list entry (unit is owned) PASSED — exceptions can then outlive their justification forever"
else
    ok "fixture F: a dead allow-list entry FAILS"
fi

# Arm G — an UNDECLARED installer-shaped file must FAIL, or a new installer lands invisible.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" ""
printf '#!/usr/bin/env bash\nUNIT_SRC="orphan.service"\n' >"$FX/scripts/install-fake.sh"
fx_unit "$FX" templates/systemd/orphan.service
printf '#!/usr/bin/env bash\n# a SECOND installer nobody declared\ntrue\n' >"$FX/scripts/install-second.sh"
if run_fixture "$FX"; then
    bad "fixture G: an UNDECLARED installer-shaped file PASSED — a new installer can land unseen, which is the population defect that produced #4217"
elif grep -q 'NOT DECLARED' "$TMPR/fxout"; then
    ok "fixture G: an undeclared installer-shaped file FAILS, by name"
else
    bad "fixture G: audit failed for an unrelated reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# ── H/H2/H3: THE SCOPING TOKEN MUST BE THE INSTALL PATH, AND IT MUST BE UNIQUE ────────────
# The measured defects behind these three arms, in the order they were found:
#   * the token was the loop HEADER, and `--install`/`--uninstall`/`--status` in install-launchd.sh
#     share it — so a sweep that placed NOTHING still satisfied the declaration and certified 23
#     plists (`grep -q` cannot tell one occurrence from three).
#   * replacing the token then required proving that breaking the INSTALL path actually reds the
#     audit, not just that a different loop still matches.
# H is the positive control the other two are measured against.
LAUNCHD_TOKEN='install_job "$template" || fail=1'
LAUNCHD_FIXTURE='#!/usr/bin/env bash
TEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"
if [ "${1:-}" = "--uninstall" ]; then
    for template in "$TEMPLATES_DIR"/*.plist; do uninstall_job "$template"; done
fi
if [ "${1:-}" = "--status" ]; then
    for template in "$TEMPLATES_DIR"/*.plist; do status_job "$template"; done
fi
for template in "$TEMPLATES_DIR"/*.plist; do
    install_job "$template" || fail=1
done
'

rm -rf "$FX"; fixture_root "$FX"
dcl_with_scope() { decl_with "$1" "SCOPE|scripts/install-fake.sh|templates/launchd/*.plist|$2"; }
dcl_with_scope "$FX" "$LAUNCHD_TOKEN"
fx_unit "$FX" templates/launchd/com.fx.top.plist
printf '%s' "$LAUNCHD_FIXTURE" >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    ok "fixture H: a sweep whose install call is present PASSES (positive control for H2/H3)"
else
    bad "fixture H: the CORRECT scope shape FAILED — the fixing assertion rejects the tree it is meant to accept: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# H2 — BREAK THE INSTALL LOOP. `--uninstall` and `--status` keep their loops; only the install call
# goes. Before the token was made unique to the install path this arm stayed GREEN, which is exactly
# the reported defect.
rm -rf "$FX"; fixture_root "$FX"
dcl_with_scope "$FX" "$LAUNCHD_TOKEN"
fx_unit "$FX" templates/launchd/com.fx.top.plist
printf '%s' "$LAUNCHD_FIXTURE" | sed 's/^    install_job .*$/    : # MUTATED: the install path places nothing/' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture H2: a sweep whose INSTALL call is gone PASSED — the proving token is satisfied by something other than the install path, which is the defect this arm exists for"
elif grep -q 'SCOPE-token-missing-from:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture H2: breaking the install loop FAILS the audit, naming the installer and the token"
else
    bad "fixture H2: audit failed for the wrong reason (token not named): $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# H3 — THE OLD, NON-UNIQUE TOKEN. The loop header occurs three times in this fixture, exactly as it
# does in the shipped installer. `grep -q` accepted it; the uniqueness rule must not.
rm -rf "$FX"; fixture_root "$FX"
dcl_with_scope "$FX" 'for template in "$TEMPLATES_DIR"/*.plist'
fx_unit "$FX" templates/launchd/com.fx.top.plist
printf '%s' "$LAUNCHD_FIXTURE" >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture H3: a NON-UNIQUE proving token (the loop header, shared by --install/--uninstall/--status) PASSED — the token cannot distinguish the installing loop from two loops that install nothing"
elif grep -q 'SCOPE-token-NOT-UNIQUE-in:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture H3: a non-unique proving token FAILS, naming the installer, the token and the count"
else
    bad "fixture H3: audit failed for the wrong reason (non-uniqueness not named): $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# H4 — AN EMPTIED ITERATION LIST. This is the reviewer's own falsification of the previous token,
# applied to this one: `install_job "$template" || fail=1` is still in the file and still matches, but
# the loop it lives in iterates nothing. Only block structure can see it.
rm -rf "$FX"; fixture_root "$FX"
dcl_with_scope "$FX" "$LAUNCHD_TOKEN"
fx_unit "$FX" templates/launchd/com.fx.top.plist
printf '%s' "$LAUNCHD_FIXTURE" | sed 's/^for template in "\$TEMPLATES_DIR"\/\*\.plist; do$/for template in ; do  # MUTATED: emptied iteration list/' >"$FX/scripts/install-fake.sh"
if ! grep -q '^for template in ; do' "$FX/scripts/install-fake.sh"; then
    bad "fixture H4: the mutation did not apply (the fixture installer's header was not rewritten) — the arm below would certify nothing"
elif run_fixture "$FX"; then
    bad "fixture H4: an EMPTIED iteration list PASSED — the install call is unreachable and the token still matched, so the declaration outlived the mechanism it describes"
elif grep -q 'SCOPE-token-NOT-IN-A-SWEEP-of:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture H4: an emptied iteration list FAILS — the token must sit inside a loop over a wildcard"
else
    bad "fixture H4: audit failed for the wrong reason (sweep guard not named): $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# H5 — THE TERMINATOR. `done;` is a legal loop terminator and the first `done`-test accepted only
# `done` followed by space/end, so a wildcard loop closed `done;` left the block tracker armed and a
# token sitting in NO sweep was reported as one (MEASURED: audit exit 0 while `--install` placed
# nothing). ⛔ RE-MEASURED, and this arm does NOT isolate whichever half a reader guesses: revert BOTH
# changes and it goes green; revert EITHER ONE and it stays red (the EOF rule catches a missed `done;`
# as an unbalanced count, and the wider terminator catches it directly). So H5 proves the PAIR, and the
# EOF rule has its own arm (N, a header inside a heredoc) because it is the half that refuses a false
# PASS — while the wider terminator is the half that keeps a LEGAL `done;` from becoming a false RED.
rm -rf "$FX"; fixture_root "$FX"
dcl_with_scope "$FX" "$LAUNCHD_TOKEN"
fx_unit "$FX" templates/launchd/com.fx.top.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nfor template in "$TEMPLATES_DIR"/*.plist; do\n    :\ndone;\ninstall_job "$template" || fail=1\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture H5: a token sitting AFTER a \`done;\`-terminated wildcard loop PASSED — the block tracker never disarmed, so any later occurrence looks like it is inside the sweep"
elif grep -q 'SCOPE-token-NOT-IN-A-SWEEP-of:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture H5: a token OUTSIDE a \`done;\`-terminated wildcard loop FAILS (the terminator disarms, and EOF fails closed)"
else
    bad "fixture H5: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm J — §2c(i): THE GLOB'S DIRECTORY MUST BE BOUND TO THE INSTALLER. Before §2c any template could be
# certified by any UNIQUE string in any declared installer with no installer edit at all — measured: a
# new `templates/systemd/eldato-fake-orphan.service` + one row pointing at `retire_pass || fail=1` gave
# exit 0 / `orphaned: 0`, while install-launchd.sh names neither that unit nor `templates/systemd`.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/systemd/*.service|do_the_thing \"\$svc\""
fx_unit "$FX" templates/systemd/orphan.service
# ⛔ BOTH §2b AND §2c-i REFUSE THIS ROW (measured: the output names `SCOPE-glob-dir-` AND
# `SCOPE-token-`), so this arm proves that the row is refused, not that §2c-i is the deciding check —
# for a WILDCARD glob, §2b's binding already implies the directory is named. The arm that isolates
# §2c-i is J2 below, with an EXACT-FILE glob (where §2b does not apply).
printf '#!/usr/bin/env bash\nfor svc in /somewhere/else/*.service; do\n    do_the_thing "$svc"\ndone\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture J: a SCOPE row over a DIRECTORY the installer never names PASSED — the declaration is a blank cheque, certifying templates the installer does not manage"
elif grep -q 'SCOPE-glob-dir-NOT-NAMED-by:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture J: a SCOPE row whose directory the installer never names FAILS, by name"
else
    bad "fixture J: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm K — §2c(ii): an EXACT-FILE row must bind the derived spelling. These rows exist because a launchd
# label is DERIVED (`eldato-x` → `com.eldato.x.plist`), so the row must prove the installer knows that
# unit. Without this, demo (a)'s attack just moves one directory over: the dir is named, the token is
# unique, and the file is one nobody renders.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/launchd/com.eldato.harness-apply.plist|do_the_thing"
fx_unit "$FX" templates/launchd/com.eldato.harness-apply.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\ndo_the_thing\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture K: an EXACT-FILE row for a unit the installer never names PASSED — the row certifies a file the installer does not know"
elif grep -q 'SCOPE-exact-file-UNIT-NOT-NAMED-by:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture K: an exact-file row whose unit the installer never names FAILS, by name"
else
    bad "fixture K: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm L — and the same row PASSES once the installer really names the unit in its other spelling, which
# is what the three shipped derivation rows do (`UNIT_NAME="eldato-<x>"` inside them).
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/launchd/com.eldato.harness-apply.plist|do_the_thing"
fx_unit "$FX" templates/launchd/com.eldato.harness-apply.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nUNIT_NAME="eldato-harness-apply"\ndo_the_thing\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    ok "fixture L: the same row PASSES once the installer names the unit's other spelling"
else
    bad "fixture L: a CORRECTLY BOUND derivation row FAILED — §2c rejects the shape the three shipped rows use: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm M — A `#` INSIDE A FIELD IS NOT A COMMENT. The declarations parser cut every line at its FIRST
# `#`, so a proving token containing one was silently TRUNCATED: `LABEL="${X#eldato-}"` was checked as
# `LABEL="${X`. MEASURED: a drifted derivation still verified, so an installer that could render no
# plist at all stayed certified.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/launchd/com.eldato.fx.plist|LABEL=\"\${UNIT_NAME#eldato-}\""
fx_unit "$FX" templates/launchd/com.eldato.fx.plist
# The installer carries the token's TRUNCATED PREFIX (`LABEL="${UNIT_NAME`) and nothing more. A parser
# that cuts at `#` therefore matches; one that checks the field in full does not. Measured: without the
# fix this arm passes the audit, so the drift it describes is invisible.
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nLABEL="${UNIT_NAME_DRIFTED}"\nUNIT_NAME="eldato-fx"\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture M: a token containing \`#\` was accepted on its PREFIX — the parser truncated the field at the \`#\`, so the declaration is checked only up to there"
elif grep -q 'SCOPE-token-missing-from:scripts/install-fake.sh' "$TMPR/fxout" \
     && ! grep -q 'SCOPE-exact-file' "$TMPR/fxout"; then
    ok "fixture M: a token containing \`#\` is checked IN FULL (a prefix-only line no longer satisfies it)"
else
    bad "fixture M: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm N — THE EOF RULE. A `for …; do` inside a heredoc arms the sweep and its `done` is never seen. The
# unbalanced count must fail CLOSED; this is the arm that guards that half (see H5's comment).
rm -rf "$FX"; fixture_root "$FX"
dcl_with_scope "$FX" "$LAUNCHD_TOKEN"
fx_unit "$FX" templates/launchd/com.fx.top.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\ncat <<EOF >&2\nfor t in "$TEMPLATES_DIR"/*.plist; do\nEOF\ninstall_job "$template" || fail=1\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture N: a header sitting inside a HEREDOC certified the token — the block count is unbalanced at EOF and must fail closed, not stay armed"
elif grep -q 'SCOPE-token-NOT-IN-A-SWEEP-of:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture N: an unbalanced block FAILS CLOSED at EOF (a heredoc-armed header proves nothing)"
else
    bad "fixture N: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm O — THE ROWS FOR ONE CLAIM ARE A CONJUNCTION. A claim is three rows; if one of them fails, the
# whole claim is withdrawn and the unit reads UNOWNED. Without this, a broken derivation still printed
# `← scope:` because its two siblings were intact — the evidence line disagreeing with the verdict.
rm -rf "$FX"; fixture_root "$FX"
# `com.eldato.fx.plist` ⇔ `eldato-fx` so §2c-ii is satisfied and ONLY the conjunction can refuse it.
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/launchd/com.eldato.fx.plist|do_the_thing"
fx_unit "$FX" templates/launchd/com.eldato.fx.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nUNIT_NAME="eldato-fx"\ndo_the_thing\n' >"$FX/scripts/install-fake.sh"
if ! run_fixture "$FX"; then
    bad "fixture O: a claim whose ONLY row is valid FAILED — the positive control for the conjunction arm is broken: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/launchd/com.eldato.fx.plist|do_the_thing
SCOPE|scripts/install-fake.sh|templates/launchd/com.eldato.fx.plist|missing_derivation_line"
if run_fixture "$FX"; then
    bad "fixture O: a claim with ONE FAILED ROW still certified the unit — the rows are checked independently but must be a conjunction, or a broken derivation hides behind its siblings"
elif grep -q 'UNOWNED templates/launchd/com.eldato.fx.plist' "$TMPR/fxout"; then
    ok "fixture O: one failed row withdraws the whole claim (the unit reads UNOWNED, not 'scope:')"
else
    bad "fixture O: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm P — a ONE-LINE wildcard sweep is a real sweep. `install-launchd.sh` already writes this shape at
# :2303, so rejecting it would turn a future one-line edit into a false RED.
rm -rf "$FX"; fixture_root "$FX"
dcl_with_scope "$FX" "$LAUNCHD_TOKEN"
fx_unit "$FX" templates/launchd/com.fx.top.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nfor template in "$TEMPLATES_DIR"/*.plist; do uninstall_job "$template"; done\nfor template in "$TEMPLATES_DIR"/*.plist; do install_job "$template" || fail=1; done\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    ok "fixture P: a ONE-LINE wildcard sweep satisfies §2b (a header that opens and closes on one line is judged on that line)"
else
    bad "fixture P: a legitimate ONE-LINE sweep was rejected, so a one-line edit becomes a false RED: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm Q — the sweep must be BOUND to the glob's directory. "The directory is mentioned somewhere" was
# still a blank cheque: MEASURED, `install-controller-service.sh` lists `templates/systemd` as a
# candidate path and installs ONE unit, yet a row over `templates/systemd/*.service` certified a
# fabricated template. The token here sits in a wildcard loop over a DIFFERENT directory.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/systemd/*.service|do_the_thing \"\$svc\""
fx_unit "$FX" templates/systemd/orphan.service
printf '#!/usr/bin/env bash\nCANDIDATE="/repo/templates/systemd"\nfor svc in "$PIN_DIR"/*/; do\n    do_the_thing "$svc"\ndone\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture Q: a token in a wildcard loop over an UNRELATED directory certified the claim — §2b must require the loop's own header to name the glob's directory"
elif grep -q 'SCOPE-token-NOT-IN-A-SWEEP-of:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture Q: a loop over a different directory does NOT prove the claim (binding, not presence)"
else
    bad "fixture Q: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm R — A RETIRED LABEL IS INSTALLED BY NOTHING. `--install` skips it (:2598-2606), so a wildcard
# sweep must not credit it; and once it stops being credited, the honest ALLOW declaration becomes
# reachable instead of being refused as a DEAD ENTRY.
rm -rf "$FX"; fixture_root "$FX"
mkdir -p "$FX/templates/launchd"
# ⛔ The token is written UNESCAPED: a single-quoted printf is literal, so `\"\$template\"` would land
# backslashes in the declaration and the row would be rejected — the arm would then pass because the
# sweep row was invalid, not because RETIRED was honoured (MEASURED while mutation-testing this arm).
{
    printf 'OWNER|scripts/install-fake.sh\n'
    printf 'SCOPE|scripts/install-fake.sh|templates/launchd/*.plist|install_job "$template" || fail=1\n'
} >"$FX/templates/UNIT-OWNERSHIP-DECLARATIONS"
printf '# a retired label\ncom.fx.retired\n' >"$FX/templates/launchd/RETIRED"
fx_unit "$FX" templates/launchd/com.fx.retired.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nfor template in "$TEMPLATES_DIR"/*.plist; do\n    install_job "$template" || fail=1\ndone\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture R: a template whose label is in templates/launchd/RETIRED was credited by the sweep — \`--install\` never places it, so the audit certified a unit nothing installs"
elif grep -q 'listed in templates/launchd/RETIRED' "$TMPR/fxout" \
     && ! grep -q 'SCOPE-' "$TMPR/fxout"; then
    ok "fixture R: a RETIRED label's template is NOT credited by the sweep, and the message says why"
else
    bad "fixture R: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# ── Arm R2 — AN UNREADABLE RETIRED MANIFEST MUST FAIL CLOSED (#4291 finding 2). Arm R proves a
# READABLE manifest is honoured. This is the other half, and it is the more serious one: the retired
# set is the only input whose LOSS makes this audit more permissive, because every unit the manifest
# retires starts being credited by the sweep again. A silent redirect (`done <"$file"`) turns
# `chmod 000` into exactly that — the loop body never runs and nothing reports it — so the manifest's
# state becomes undetermined and the audit must say so instead of assuming "nothing is retired".
rm -rf "$FX"; fixture_root "$FX"
mkdir -p "$FX/templates/launchd"
{
    printf 'OWNER|scripts/install-fake.sh\n'
    printf 'SCOPE|scripts/install-fake.sh|templates/launchd/*.plist|install_job "$template" || fail=1\n'
} >"$FX/templates/UNIT-OWNERSHIP-DECLARATIONS"
printf '# a retired label\ncom.fx.retired\n' >"$FX/templates/launchd/RETIRED"
fx_unit "$FX" templates/launchd/com.fx.retired.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nfor template in "$TEMPLATES_DIR"/*.plist; do\n    install_job "$template" || fail=1\ndone\n' >"$FX/scripts/install-fake.sh"
chmod 000 "$FX/templates/launchd/RETIRED"
if [ -r "$FX/templates/launchd/RETIRED" ]; then
    bad "fixture R2: could not make the fixture manifest unreadable (running as root?) — the arm cannot measure what it exists for"
elif run_fixture "$FX"; then
    bad "fixture R2: an UNREADABLE templates/launchd/RETIRED passed the audit — the retired set degrades to 'nothing is retired', which makes unreadable state MORE permissive than readable state (#3268: fail closed)"
elif grep -q 'exists but CANNOT BE READ' "$TMPR/fxout"; then
    ok "fixture R2: an UNREADABLE templates/launchd/RETIRED FAILS CLOSED, and says the set could not be determined"
else
    bad "fixture R2: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi
chmod 644 "$FX/templates/launchd/RETIRED" 2>/dev/null || true

# Arm S — A COMMENTED-OUT CALL IS NOT AN INSTALL — on an EXACT-FILE row too. Wildcard rows are saved by
# §2b (which strips comments); an exact-file row had no such backstop, so the token found only in
# `# DISABLED: install_job …` certified the row. MEASURED: credited, `orphaned: 0`, exit 0.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/launchd/com.eldato.fx.plist|install_job \"\$src_plist\" || fail=1"
fx_unit "$FX" templates/launchd/com.eldato.fx.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nUNIT_NAME="eldato-fx"\nLABEL="com.eldato.${UNIT_NAME#eldato-}"\n# DISABLED (#1234): install_job "$src_plist" || fail=1\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture S: a token that exists ONLY in a COMMENT certified an exact-file row — a disabled call is being credited as an install"
elif grep -q 'SCOPE-token-missing-from:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture S: a commented-out call does NOT satisfy an exact-file row (the count ignores comments)"
else
    bad "fixture S: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm T — TWO ONE-LINE LOOPS ON ONE LINE. The binding check must be about the loop that carries the
# token, not about "the line": MEASURED, `for t in /nowhere/*; do install_job … ; done; for template in
# "$TEMPLATES_DIR"/*.plist; do :; done` was accepted because the SECOND loop bound the FIRST loop's token.
rm -rf "$FX"; fixture_root "$FX"
dcl_with_scope "$FX" "$LAUNCHD_TOKEN"
fx_unit "$FX" templates/launchd/com.fx.top.plist
printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/launchd}"\nfor t in /nowhere/*; do install_job "$template" || fail=1; done; for template in "$TEMPLATES_DIR"/*.plist; do :; done\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture T: a token inside a one-line loop over an UNRELATED directory was bound by a SECOND loop on the same line — the check is line-wide, not loop-wide"
elif grep -q 'SCOPE-token-NOT-IN-A-SWEEP-of:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture T: the FIRST one-line loop on the line is the one that must bind (loop-wide, not line-wide)"
else
    bad "fixture T: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm J2 — §2c-i ISOLATED. For a WILDCARD glob §2b's binding already implies the directory is named, so
# arm J cannot isolate §2c-i; an EXACT-FILE glob can: the unit's own spelling is present (§2c-ii is
# satisfied), the token is present, and only the DIRECTORY is unnamed.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "SCOPE|scripts/install-fake.sh|templates/launchd/com.fx.group.plist|do_the_thing"
fx_unit "$FX" templates/launchd/com.fx.group.plist
printf '#!/usr/bin/env bash\nUNIT_NAME="eldato-fx"\nELSEWHERE="/somewhere/else"\ndo_the_thing\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture J2: an EXACT-FILE row whose glob DIRECTORY the installer never names PASSED — §2c-i is not doing any work"
elif grep -q 'SCOPE-glob-dir-NOT-NAMED-by:scripts/install-fake.sh' "$TMPR/fxout"; then
    ok "fixture J2: §2c-i refuses an exact-file row whose directory the installer never names (isolated)"
else
    bad "fixture J2: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm U — A STEM FROM THE OTHER PLATFORM IS A COLLISION, NOT AN OWNER. A launchd template's identity is a
# `com.*` label and a systemd unit's never is. MEASURED before the rule: `templates/launchd/harness-
# apply/eldato-harness-apply.plist` — which its installer never renders — inherited THREE owners from
# the systemd name `eldato-harness-apply`, and a fabricated `templates/systemd/com.eldato.worker-
# supply.service` was credited to an installer whose only reference is a `die` message naming the
# LAUNCHD template. Both exited 0.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" ""
fx_unit "$FX" templates/launchd/eldato-fx.plist
fx_unit "$FX" templates/systemd/com.fx.thing.service
printf '#!/usr/bin/env bash\nUNIT_NAME="eldato-fx"\ndie() { echo "see templates/launchd/com.fx.thing.plist" >&2; }\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture U: a cross-platform STEM COLLISION was accepted as ownership — a plist named like a systemd unit (or the reverse) is a spelling nobody renders"
elif grep -q 'UNOWNED templates/launchd/eldato-fx.plist' "$TMPR/fxout" \
     && grep -q 'UNOWNED templates/systemd/com.fx.thing.service' "$TMPR/fxout"; then
    ok "fixture U: a cross-platform stem collision does NOT own a unit (both directions, both named)"
else
    bad "fixture U: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# Arm I — A MENTION IS NOT AN INSTALL. A template nothing installs, plus ONE comment line inside a
# DECLARED owner. MEASURED before the match stripped comments: exit 0 and
# `<unit>  ←  owner: scripts/cell-self-pin.sh`, which falsified this file's own NOTUNIT reason for
# `pi-bootstrap/setup.sh` ("counting it as an owner would credit a comment with an install").
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" ""
fx_unit "$FX" templates/systemd/orphan.service
printf '#!/usr/bin/env bash\n# TODO: orphan.service is not installed yet\ntrue\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture I: a template mentioned ONLY in a COMMENT of a declared owner PASSED — a mention is being credited as an install"
elif grep -q 'UNOWNED templates/systemd/orphan.service' "$TMPR/fxout"; then
    ok "fixture I: a comment-only mention does NOT own a unit (the audit fails, and names it)"
else
    bad "fixture I: audit failed for the wrong reason (orphan not named): $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# ── Arm V — A GATED ROW MUST NAME A PLACEHOLDER THE INSTALLER ACTUALLY SKIPS ON (§4b(iv)). A row
# that names any other placeholder describes a skip that never happens, which is the same false-PASS
# shape as a SCOPE token sitting in the wrong loop — and it is the shape that made an unqualified
# `← scope:` line for `com.eldato.ai-multi-repo` possible in the first place (#4291 P2-1).
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "GATED|gatedthing|FX_PH|FX_PH has no default here, so this unit is skipped until an operator sets it."
mkdir -p "$FX/templates/systemd"
printf 'x={{FX_PH}}\n' >"$FX/templates/systemd/gatedthing.service"
printf '#!/usr/bin/env bash\nUNIT_SRC="gatedthing.service"\nFX_PH="${FX_PH:-}"\nFX_OTHER="${FX_OTHER:-}"\nPLIST_PLACEHOLDERS=(\n    FX_OTHER\n)\ninstall_job() {\n    local ph unset_ph=""\n    for ph in "${PLIST_PLACEHOLDERS[@]}"; do\n        if grep -q "{{$ph}}" "$1" && [ -z "${!ph:-}" ]; then unset_ph="$unset_ph {{$ph}}"; fi\n    done\n}\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture V: a GATED row naming a placeholder that is NOT in the owning installer's PLIST_PLACEHOLDERS PASSED — the row asserts a skip the installer never performs, so the declaration is unchecked prose"
elif grep -q "NOT in scripts/install-fake.sh's PLIST_PLACEHOLDERS" "$TMPR/fxout"; then
    ok "fixture V: a GATED row naming a placeholder outside the installer's skip arm FAILS, and names it"
else
    bad "fixture V: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# ── Arm W — A NO-DEFAULT PLACEHOLDER WITH NO GATED ROW IS A FAILURE (§3 step d). This is the arm that
# closes the measured hole: the template IS owned by a declared installer, so before it the audit
# printed `✅ ← owner:` for a unit that installer SKIPs on every box without the value.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" ""
mkdir -p "$FX/templates/systemd"
printf 'x={{FX_PH}}\n' >"$FX/templates/systemd/gatedthing.service"
printf '#!/usr/bin/env bash\nUNIT_SRC="gatedthing.service"\nFX_PH="${FX_PH:-}"\nPLIST_PLACEHOLDERS=(\n    FX_PH\n)\ninstall_job() {\n    local ph unset_ph=""\n    for ph in "${PLIST_PLACEHOLDERS[@]}"; do\n        if grep -q "{{$ph}}" "$1" && [ -z "${!ph:-}" ]; then unset_ph="$unset_ph {{$ph}}"; fi\n    done\n}\n' >"$FX/scripts/install-fake.sh"
if run_fixture "$FX"; then
    bad "fixture W: a template whose only placeholder has NO DEFAULT passed as plain OWNED — the skip is still being read as an install, which is the defect this arm exists for"
elif grep -q "'{{FX_PH}}' has NO DEFAULT" "$TMPR/fxout"; then
    ok "fixture W: a no-default placeholder with NO GATED row FAILS, and names the missing declaration"
else
    bad "fixture W: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
fi

# ── Arm X — the same tree WITH the declaration: it passes, and the ownership line CARRIES the gated
# state. Both halves matter: a red that cannot be cleared is a guard that gets deleted, and a green
# that says nothing would leave the original ambiguity in place.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "GATED|gatedthing|FX_PH|FX_PH has no default here, so this unit is skipped until an operator sets it."
mkdir -p "$FX/templates/systemd"
printf 'x={{FX_PH}}\n' >"$FX/templates/systemd/gatedthing.service"
printf '#!/usr/bin/env bash\nUNIT_SRC="gatedthing.service"\nFX_PH="${FX_PH:-}"\nPLIST_PLACEHOLDERS=(\n    FX_PH\n)\ninstall_job() {\n    local ph unset_ph=""\n    for ph in "${PLIST_PLACEHOLDERS[@]}"; do\n        if grep -q "{{$ph}}" "$1" && [ -z "${!ph:-}" ]; then unset_ph="$unset_ph {{$ph}}"; fi\n    done\n}\n' >"$FX/scripts/install-fake.sh"
if ! run_fixture "$FX"; then
    bad "fixture X: the declared GATED tree FAILED — a declaration that cannot clear its own red gets deleted in favour of a weaker rule: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
elif ! grep -q 'ENV-GATED (FX_PH)' "$TMPR/fxout"; then
    bad "fixture X: the GATED tree passed but the ownership line did NOT say ENV-GATED — the pass is still indistinguishable from 'installed', which is the reporting defect this closes"
else
    ok "fixture X: a declared GATED unit PASSES, and its line says ENV-GATED instead of implying an install"
fi

# ── Arm Y — GATED IS AN ANNOTATION, NEVER AN OWNER (each of the two ways it could be abused).
# (a) the unit is owned by nothing: a GATED row must not launder it into a pass, because nothing would
# install it even with the value set — the honest record is ALLOW. (b) the unit is already ALLOW'd,
# which contradicts the row: "nothing installs it" and "it installs when set" cannot both be true.
rm -rf "$FX"; fixture_root "$FX"
decl_with "$FX" "GATED|unownedthing|FX_PH|This unit is skipped without FX_PH, which an operator sets per box."
mkdir -p "$FX/templates/systemd"
printf 'x={{FX_PH}}\n' >"$FX/templates/systemd/unownedthing.service"
if run_fixture "$FX"; then
    bad "fixture Y: a GATED row for an UNOWNED template PASSED — GATED has become a second ALLOW list with no reason to exist"
elif ! grep -q 'GATED .unownedthing. annotates a unit the audit did NOT resolve to an owner' "$TMPR/fxout"; then
    bad "fixture Y: audit failed for the wrong reason: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
else
    ok "fixture Y: a GATED row for an unowned template FAILS (it annotates ownership, it cannot confer it)"
fi

zshape() { # <dir> — the five-template shape Arm Z/Z2 measure: THREE no-default placeholders (each a
    # different way `install_job` ends up SKIPPING the unit) and TWO with a real default (which must NOT
    # be demanded, or the widened rule is a false red). Lays out the tree only; the caller writes the
    # declarations, because that is the one thing the two arms differ in.
    mkdir -p "$1/templates/systemd"
    for pair in neverassigned:FX_NEVER emptylit:FX_EMPTY bare:FX_BARE unquoted:FX_UNQUOTED dash:FX_DASH selfref:FX_SELF twice:FX_TWICE defaulted:FX_DEFAULTED latebound:FX_LATE; do
        printf 'x={{%s}}\n' "${pair#*:}" >"$1/templates/systemd/${pair%%:*}.service"
    done
    # FX_NEVER: named in the array, assigned NOWHERE → operator-only. FX_EMPTY: literal empty. FX_TWICE:
    # the empty default, twice (the old rule's "exactly once" clause let this through).
    # FX_DEFAULTED: `${NAME:-fallback}` → a default. FX_LATE: empty default, then SET — the
    # `TORTOISE_REPO` shape that must not be classified as env-only.
    printf '#!/usr/bin/env bash\nTEMPLATES_DIR="${TEMPLATES_DIR:-/repo/templates/systemd}"\nFX_EMPTY=""\nFX_BARE=\nFX_UNQUOTED=${FX_UNQUOTED:-}\nFX_DASH="${FX_DASH-}"\nFX_SELF="$FX_SELF"\nFX_TWICE="${FX_TWICE:-}"\nFX_TWICE="${FX_TWICE:-}"\nFX_DEFAULTED="${FX_DEFAULTED:-pkg/thing}"\nFX_LATE="${FX_LATE:-}"\nFX_LATE="$TEMPLATES_DIR/latebound"\nPLIST_PLACEHOLDERS=(\n    FX_NEVER\n    FX_EMPTY\n    FX_BARE\n    FX_UNQUOTED\n    FX_DASH\n    FX_SELF\n    FX_TWICE\n    FX_DEFAULTED\n    FX_LATE\n)\ninstall_job() {\n    local ph unset_ph=""\n    for ph in "${PLIST_PLACEHOLDERS[@]}"; do\n        if grep -q "{{$ph}}" "$1" && [ -z "${!ph:-}" ]; then unset_ph="$unset_ph {{$ph}}"; fi\n    done\n}\nfor template in "$TEMPLATES_DIR"/*.service; do\n    install_job "$template" || fail=1\ndone\n' >"$1/scripts/install-fake.sh"
}

# ── Arm Z — EVERY SHAPE WHERE `install_job` SKIPS IS A SKIP, NOT AN INSTALL (#4291 finding 1). The
# completeness arm recognised ONLY `NAME="${NAME:-}"` assigned EXACTLY ONCE, so the ordinary
# no-default shapes walked straight through it: a placeholder named in `PLIST_PLACEHOLDERS` and
# assigned NOWHERE (its value can only come from the operator's environment), one assigned to the
# literal empty string in any spelling, one assigned `"$NAME"` to itself, and the same empty default
# assigned TWICE — which the "exactly once" clause excluded even though a repeat supplies no default
# either. MEASURED before this fix: `{{NEW_GATE_XYZ}}` added to `PLIST_PLACEHOLDERS` with no assignment
# line printed `✅ … ← scope:` and `PASS: …`, while `install_job` returned 0 with
# `SKIP … unresolved placeholder(s)` — the audit certified a unit that installs by nothing.
# ⛔ THE SPELLINGS ARE THE POINT (a review measured the first fix reading only `PH=""`): `FX_BARE` is
# bare `PH=`, `FX_UNQUOTED` is unquoted `${PH:-}`, `FX_DASH` is `${PH-}`, `FX_SELF` is `"$PH"`. A shape
# the rule does not recognise must FAIL CLOSED (demand the row), never pass as a value.
# ⛔ THE OTHER DIRECTION IS ASSERTED IN THE SAME ARM. `FX_DEFAULTED` has a real fallback and `FX_LATE`
# is empty-defaulted and THEN set (the shipped `TORTOISE_REPO` shape); demanding a GATED row for those
# would be a false red on templates that install fine — which is why widening the pattern to "any
# `NAME=` line" is not the fix.
rm -rf "$FX"; fixture_root "$FX"; zshape "$FX"
{
    printf 'OWNER|scripts/install-fake.sh\n'
    printf 'SCOPE|scripts/install-fake.sh|templates/systemd/*.service|install_job "$template" || fail=1\n'
} >"$FX/templates/UNIT-OWNERSHIP-DECLARATIONS"
if run_fixture "$FX"; then
    bad "fixture Z: a template carrying a NO-DEFAULT placeholder passed as plainly OWNED — the skip is still being read as an install, which is the defect this arm exists for"
else
    z_missing=""; z_over=""
    for n in FX_NEVER FX_EMPTY FX_BARE FX_UNQUOTED FX_DASH FX_SELF FX_TWICE; do
        grep -qF "'{{$n}}' has NO DEFAULT" "$TMPR/fxout" || z_missing="$z_missing $n"
    done
    for n in FX_DEFAULTED FX_LATE; do
        grep -qF "'{{$n}}' has NO DEFAULT" "$TMPR/fxout" && z_over="$z_over $n"
    done
    if [ -n "$z_missing" ]; then
        bad "fixture Z: no-default placeholder(s) NOT demanded:${z_missing} — a skip read as an install (never-assigned, literal-empty and empty-default-twice are all no-default shapes)"
    elif [ -n "$z_over" ]; then
        bad "fixture Z: placeholder(s) WITH a default WERE demanded:${z_over} — the rule has been widened past no-default, which turns a working template into a false red"
    else
        ok "fixture Z: every no-default shape FAILS (never assigned, \`PH=\"\"\`, bare \`PH=\`, unquoted \`PH=\${PH:-}\`, \`\${PH-}\`, \`\"\$PH\"\`, \`\${PH:-}\` twice), and a placeholder WITH a default is NOT demanded"
    fi
fi

# ── Arm Z2 — and the red is CLEARABLE by the honest remedy: the same tree with three GATED rows
# passes, and each of the three lines says ENV-GATED instead of implying an install.
rm -rf "$FX"; fixture_root "$FX"; zshape "$FX"
{
    printf 'OWNER|scripts/install-fake.sh\n'
    printf 'SCOPE|scripts/install-fake.sh|templates/systemd/*.service|install_job "$template" || fail=1\n'
    printf 'GATED|neverassigned|FX_NEVER|FX_NEVER is exported by the operator per box and never defaulted.\n'
    printf 'GATED|emptylit|FX_EMPTY|FX_EMPTY is set by the operator per box; the installer supplies none.\n'
    printf 'GATED|bare|FX_BARE|FX_BARE is set by the operator per box; the bare assignment supplies none.\n'
    printf 'GATED|unquoted|FX_UNQUOTED|FX_UNQUOTED is exported by the operator; the default is empty.\n'
    printf 'GATED|dash|FX_DASH|FX_DASH is exported by the operator; the dash default is empty.\n'
    printf 'GATED|selfref|FX_SELF|FX_SELF is exported by the operator; the self-assignment supplies none.\n'
    printf 'GATED|twice|FX_TWICE|FX_TWICE is exported by the operator; both assignments are empty defaults.\n'
} >"$FX/templates/UNIT-OWNERSHIP-DECLARATIONS"
if ! run_fixture "$FX"; then
    bad "fixture Z2: the declared tree FAILED — a declaration that cannot clear its own red gets deleted in favour of a weaker rule: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
elif ! grep -q 'ENV-GATED (FX_NEVER)' "$TMPR/fxout" || ! grep -q 'ENV-GATED (FX_TWICE)' "$TMPR/fxout" || ! grep -q 'ENV-GATED (FX_BARE)' "$TMPR/fxout"; then
    bad "fixture Z2: the declared tree passed but its ownership lines do not say ENV-GATED — the pass is still indistinguishable from 'installed'"
else
    ok "fixture Z2: GATED rows for every no-default shape PASS, and their lines say ENV-GATED"
fi

# ── Arm Z3 — A GATED DEMAND IS ABOUT THE INSTALLER THAT ACTUALLY PLACES THE UNIT (#4291 review
# finding 2). The completeness arm matched the placeholder NAME against a flattened set, so installer B
# leaving `X` empty demanded a GATED row on a template that installer A installs with `X` DEFAULTED —
# a false red, and a false red is how the arm gets deleted. Widening the no-default rule made that
# collision likelier, so the match is now on (installer, placeholder) and every owner must be env-only
# before a row is demanded.
rm -rf "$FX"; fixture_root "$FX"; decl_with "$FX" ""
fx_unit "$FX" templates/systemd/shared.service
printf 'x={{FX_SHARED}}\n' >"$FX/templates/systemd/shared.service"
mkdir -p "$FX/scripts"
# A: gives FX_SHARED a real default, and names the unit — so it INSTALLS it.
printf '#!/usr/bin/env bash\nFX_SHARED="${FX_SHARED:-pkg/default}"\nUNIT_SRC="shared.service"\ninstall -m 0644 "$UNIT_SRC" /etc/systemd/system/\n' >"$FX/scripts/install-a.sh"
# B: carries FX_SHARED in its skip arm with NO default — but it is not what places this template.
printf '#!/usr/bin/env bash\nFX_SHARED=""\nPLIST_PLACEHOLDERS=(\n    FX_SHARED\n)\ninstall_job() {\n    local ph unset_ph=""\n    for ph in "${PLIST_PLACEHOLDERS[@]}"; do\n        if grep -q "{{$ph}}" "$1" && [ -z "${!ph:-}" ]; then unset_ph="$unset_ph {{$ph}}"; fi\n    done\n}\n' >"$FX/scripts/install-b.sh"
printf 'OWNER|scripts/install-a.sh\nOWNER|scripts/install-b.sh\nOWNER|scripts/install-fake.sh\n' >"$FX/templates/UNIT-OWNERSHIP-DECLARATIONS"
if ! run_fixture "$FX"; then
    bad "fixture Z3: a template whose OWN installer gives the placeholder a default was red'd because ANOTHER installer leaves it empty — a false red on a unit that installs: $(grep '❌' "$TMPR/fxout" | tr '\n' ' ')"
elif grep -q 'FX_SHARED. has NO DEFAULT' "$TMPR/fxout"; then
    bad "fixture Z3: the audit asked for a GATED row by placeholder NAME alone, ignoring which installer places the unit"
else
    ok "fixture Z3: a placeholder defaulted by the installing owner is NOT demanded, even when another owner leaves it empty"
fi

# ── summary ────────────────────────────────────────────────────────────────────────────────────
echo
echo "templates audited: ${n_units}  (systemd ${n_sysd}, launchd ${n_launchd})  orphaned: $(printf '%s' "$orphans" | wc -w | tr -d ' ')  env-gated: ${n_gated_units}"
if [ "$n_gated_units" -gt 0 ]; then
    # A count nobody explains is the next reader's problem, and "0 installed" is exactly what this arm
    # exists to make visible rather than silent.
    echo "env-gated: ${n_gated_units} of ${n_units} templates install ONLY when their declared placeholder is set — \`install_job\` SKIPs them otherwise ($DECL_REL, GATED)"
fi
if [ "$FAIL" -eq 0 ]; then
    echo "PASS: ${PASS} assertions, 0 failures — every shipped unit template has a declared installer surface"
    exit 0
fi
echo "FAIL: ${FAIL} failure(s), ${PASS} passed"
exit 1
