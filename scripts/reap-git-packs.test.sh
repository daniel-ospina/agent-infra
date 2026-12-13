#!/usr/bin/env bash
# reap-git-packs.test.sh — the `git-pack` class (agent-infra#4451) and every arm that makes it safe.
#
# Run: bash scripts/reap-git-packs.test.sh
# Exits 0 when ALL assertions pass, 1 on any failure.
#
# ⛔ EVERY CASE IS MUTATION-CHECKED, on the rule this repo already applies to the reaper classes: a
# test that passes against a broken script proves nothing, so each case runs TWICE — once against the
# real file (must PASS) and once against a MUTANT with that case's own arm neutered (must FAIL). If a
# mutation cannot be applied (the source line moved) the mutation is a FAILURE, not a skip: a stale
# mutation is a case that has silently stopped checking anything.
#
# COVERAGE — one case per guard the class owns:
#   A  A PARTIAL CLONE (`--filter=blob:none`, several `.promisor` packs, `gc.auto=0`) — the measured
#      shape of pi-cell-5's 58 GB / 22,147 packs. Dry run reports the work and exits 5; `--apply`
#      consolidates N `.promisor` packs to ONE and leaves the repo usable with ORIGIN REACHABLE NOWHERE
#      (`git fsck --strict` clean), so the pass provably did not need the network and did not
#      un-partialize the clone. The `.promisor` marker is preserved.
#      Mutant: the threshold predicate -> `over=0` (nothing is ever a repack candidate).
#   B  A FRESH UNREACHABLE OBJECT SURVIVES `--apply`. `--cruft` packs it with an mtime and
#      `--cruft-expiration=2.weeks.ago` protects it; the alternative (`git gc --prune=now`, or a bare
#      `repack -a -d`) deletes work a lane has not committed yet. Same mutant (B shares A's fixture
#      builder but asserts a different property).
#   C  REGISTERED WORKTREES AND A STALE 0-BYTE REF LOCK SURVIVE. `git worktree prune` and
#      `git reflog expire` are never invoked, so a linked worktree stays registered and a stale
#      `refs/heads/*.lock` — the exact 0-byte file that made `git gc` fail `rc=128` on pi-cell-3 — is
#      not this class's business.
#      Mutant: the threshold predicate -> `over=0` (the pass never reaches a repack, so the survival
#      assertions would pass vacuously; the case therefore ALSO asserts repacked=1).
#   D  THE AGE GATE, BOTH DIRECTIONS, AND PHASE A BEFORE THE HEADROOM GATE. An aged `tmp_pack_*` and an
#      aged `tmp_obj_*` are removed while a FRESH `tmp_pack_*` is kept; and when the headroom gate then
#      REFUSES the repack (exit 3) the aged scratch has still gone, because reclaiming scratch is what
#      creates the headroom.
#      Mutant: `-mmin "+N"` -> `-mmin "-N"` (the age gate inverted: only FRESH scratch is a candidate).
#   E  THE CENSUS IS FAIL-CLOSED AND ANCHORED. An active `git index-pack` defers (exit 7) while `gcc`,
#      `gcloud`, `uv cache prune` and `pi-task-session-prune.sh` do NOT — a bare substring test would
#      make this class inert on every box that builds anything. A `ps` that FAILS and a `ps` that
#      answers NOTHING both exit 3 having removed nothing. And the re-probe before the delete is a
#      REAL re-read: a census that is clean at classification and writer-active at removal defers and
#      leaves the scratch alone.
#      Mutants: the empty-output guard -> `if false` (an empty table reads as an idle box), and the
#      writer regexes -> `(gc)` (the anchoring removed).
#   F  THE `--cruft` PROBE accepts BOTH short-help spellings (git ≥ 2.44 groups them as
#      `--[no-]cruft` / `--[no-]cruft-expiration`; 2.37–2.43 print `--cruft` / `--cruft-expiration`),
#      picks the right path for each, and NEVER calls `git repack --help` (which opens the MAN PAGER and
#      would hang an unattended pass).
#      Mutant: the second probe pattern -> one that no help text contains.
#   G  THE HEADROOM GATE REFUSES the repack when free space is below `REAP_GP_MIN_FREE_MB` and leaves no
#      new `tmp_pack_*` behind, because a repack writes a new pack BESIDE the old ones.
#      Mutant: the headroom comparison -> `if false` (the refusal arm removed).
#   H  A HEALTHY REPO EXITS 0 AND GIT IS NEVER INVOKED FOR A REPACK, even while an unrelated
#      `git index-pack` is running on the box — a class that deferred whenever the fleet was busy would
#      never run.
#      Mutant: the under-threshold early return -> `if false` (the deferral stops being conditional).
#   I  THE LOCK, THE DEDUPE AND THE `GIT_*` SCRUB. A held per-repo lock exits 7 and is NOT removed by
#      the losing pass; a main checkout and its LINKED WORKTREE dedupe onto one object store
#      (`repos=1`); and an inherited `GIT_DIR` naming a DIFFERENT repo does not redirect the pass.
#      Mutants: `mkdir` -> `true` (the lock always "succeeds"), the dedupe key -> an unreachable string,
#      and the startup `unset GIT_DIR …` -> `:`.
#   J  THE DIALS ARE BOUNDED, NOT MERELY DIGIT-ONLY. A non-numeric and an out-of-range value both refuse
#      at startup (exit 3) with a SUMMARY, so a value the shell cannot compare can never become an
#      unbounded pass — `now - 2^64` wraps to `now` and would make EVERY file look aged.
#      Mutant: the magnitude bound -> `:`.
#   K  A PASS WITH NO REPO IS A REFUSAL (exit 3), never a measured `candidates=0`.
#      Mutant: the no-repos guard -> removed.
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OWNER="$HERE/reap-git-packs.sh"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ✅ %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  ❌ %s\n' "$1"; }
CASE_FAIL=0
case_check() { # <0|1> <message>
    if [ "$1" = 0 ]; then printf '     · %s\n' "$2"; return 0; fi
    printf '     ✗ %s\n' "$2"; CASE_FAIL=$((CASE_FAIL + 1)); return 1
}
expect_pass() { local l="$1"; shift; if ( CASE_FAIL=0; "$@" ); then ok "$l"; else bad "$l"; fi; }
expect_fail() { local l="$1"; shift
    if ( CASE_FAIL=0; "$@" ); then bad "$l — MUTANT SURVIVED: the arm is not covered by this case"
    else ok "$l"; fi; }

[ -f "$OWNER" ] || { printf 'FATAL: %s missing — this suite tests the git-pack class owner\n' "$OWNER"; exit 1; }

T="$(mktemp -d "${TMPDIR:-/tmp}/rgp-test.XXXXXX")"
T="$(cd "$T" && pwd -P)"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT

# ⛔ THE BOX'S OWN HARNESS ENV MUST NOT LEAK IN: a present-but-wrong `REAP_GP_*` would make a case fail
# for the box's reason rather than the code's. `HOME` is redirected so the state dir is hermetic.
unset REAP_GP_TMP_MIN_AGE_MINUTES REAP_GP_REPACK_TIMEOUT_SECONDS REAP_GP_LOCK_STALE_SECONDS \
      REAP_GP_TIMEOUT_SECONDS REAP_GP_MAX_PACKS REAP_GP_MAX_PACK_MB REAP_GP_MIN_FREE_MB \
      REAP_GP_STATE_DIR REAP_GP_LOG REAP_GP_PS_BIN REAP_GP_DF_BIN REAP_GP_DU_BIN \
      REAP_GP_DRY_RUN GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR \
      GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES 2>/dev/null || true
export HOME="$T/home"; mkdir -p "$HOME"
STATE="$T/state"; mkdir -p "$STATE"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1

# apply_mutation <src> <dest> <sed-expression> — write the mutant; FAIL LOUDLY when nothing changed.
apply_mutation() {
    local src="$1" dest="$2" expr="$3"
    mkdir -p "$(dirname "$dest")"
    ln -sfn "$HERE/lib" "$(dirname "$dest")/lib"
    sed "$expr" "$src" >"$dest" 2>/dev/null || return 1
    cmp -s "$src" "$dest" && return 1              # the expression matched nothing: a STALE mutation
    bash -n "$dest" 2>/dev/null || return 1        # a syntax error is not a mutation of behaviour
    chmod +x "$dest"
    return 0
}
# require_single_anchor <file> <exact-line> <label> — assert a mutation anchor matches EXACTLY once.
# `apply_mutation`'s `cmp -s` refuses a pattern that matched NOTHING; it does NOT refuse one that matched
# the WRONG number of lines, in which case the mutant still "applied" while editing some other site and
# the case goes on reporting the arm as mutant-checked (#4336, silently).
require_single_anchor() { # <file> <exact-line> <label> [expected-count]
    local src="$1" line="$2" label="$3" want="${4:-1}" n
    n="$(grep -c -x -F "$line" "$src" 2>/dev/null)"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    [ "$n" = "$want" ] && return 0
    printf '  ❌ %s: the anchor matches %s line(s) in %s, not %s — the mutant would not bite the arm the case measures\n' \
        "$label" "$n" "$(basename "$src")" "$want"
    return 1
}

# ── fixtures ───────────────────────────────────────────────────────────────────────────────────
# mk_repo <dir> <n-packs> — a normal repo carrying <n-packs> real, distinct packs. Each commit
# contributes unique objects, so each `pack-objects` run mints a distinct pack (a repeated identical
# run would resolve to the SAME content-addressed name and overwrite itself, which is how a fixture
# can look like it made 60 packs and hold 12).
mk_repo() {
    local d="$1" n="$2" i
    rm -rf "$d"
    git init -q "$d" || return 1
    (
        cd "$d" || exit 1
        for i in $(seq 1 "$n"); do
            echo "z$i" >"h$i.txt"
            git add -A >/dev/null 2>&1
            git commit -qm "c$i" >/dev/null 2>&1 || exit 1
        done
        for i in $(seq 1 "$n"); do
            git rev-list --objects "HEAD~$((n - i))..HEAD~$((n - i - 1))" 2>/dev/null \
                | git pack-objects -q .git/objects/pack/pack-uniq >/dev/null 2>&1
        done
        exit 0
    ) || return 1
    [ -d "$d/.git" ]
}
# age_dir_minutes <path> <minutes> — push a path's mtime N minutes into the past, portably: BSD
# `date -v-3M` and GNU `date -d '-3 minutes'` have no common spelling, so both are tried and a host
# with neither makes the case FAIL loudly rather than silently not ageing anything.
age_dir_minutes() {
    local p="$1" m="$2" stamp
    stamp="$(TZ=UTC date -u -v-"${m}"M +%Y%m%d%H%M 2>/dev/null || TZ=UTC date -u -d "-${m} minutes" +%Y%m%d%H%M 2>/dev/null)"
    [ -n "$stamp" ] || return 1
    TZ=UTC touch -t "$stamp" "$p"
}

# missing_count <repo> — how many objects this clone KNOWS it does not have. The whole "it did not
# un-partialize" property rests on this being > 0.
missing_count() {
    local n
    n="$( cd "$1" 2>/dev/null && git rev-list --objects --all --missing=print 2>/dev/null | grep -c '^?' )"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    printf '%s' "$n"
}
pack_count() { find "$1/.git/objects/pack" -maxdepth 1 -type f -name '*.pack' 2>/dev/null | wc -l | tr -d ' '; }
# mk_partial_clone <dir> <n-fetches> — the measured cell shape: `--filter=blob:none --no-local`, one
# `.promisor` pack per fetch, `gc.auto=0`.
mk_partial_clone() {
    local d="$1" n="$2" i
    rm -rf "$d"
    git init -q --bare "$d/origin.git" || return 1
    # ⛔ THE ORIGIN MUST ADVERTISE FILTERING OR THERE IS NO PARTIAL CLONE. `file://` transport obeys
    # `uploadpack.allowFilter`, so WITHOUT this line `git clone --filter=blob:none` prints
    # `warning: filtering not recognized by server, ignoring` and copies every object — the fixture is
    # then a FULL clone with zero missing objects, and case A's "fsck clean with origin unreachable"
    # cannot distinguish "kept its partiality" from "fetched every missing blob". MEASURED (git
    # 2.43.0): without this, `rev-list --objects --all --missing=print | grep -c '^?'` = 0; with it, 2.
    git -C "$d/origin.git" config uploadpack.allowFilter true || return 1
    git clone -q "$d/origin.git" "$d/seed" >/dev/null 2>&1 || return 1
    (
        cd "$d/seed" || exit 1
        echo base >base.txt
        git add -A >/dev/null 2>&1
        git commit -qm base >/dev/null 2>&1 || exit 1
        git push -q origin HEAD:refs/heads/main >/dev/null 2>&1 || exit 1
        exit 0
    ) || return 1
    git clone -q --filter=blob:none --no-local "file://$d/origin.git" "$d/work" >/dev/null 2>&1 || return 1
    (
        cd "$d/work" || exit 1
        git config gc.auto 0
        for i in $(seq 1 "$n"); do
            (
                cd ../seed || exit 1
                echo "s$i" >"s$i.txt"
                echo "content $i" >"big$i.txt"
                echo "v$i" >mutable.txt
                git add -A >/dev/null 2>&1
                git commit -qm "s$i" >/dev/null 2>&1
                git push -q origin HEAD:refs/heads/main >/dev/null 2>&1
            ) >/dev/null 2>&1
            # ⛔ FETCH, NEVER `reset --hard`. Checking the tree out pulls every missing blob through the
            # promisor remote (git batches the requests), which left the fixture with ZERO missing
            # objects — a "partial" clone whose partiality could not be measured, so the fsck assertion
            # below proved nothing. Fetching filtered (`blob:none` is in `remote.origin.partialclonefilter`)
            # downloads commits and trees only, and because the working tree stays at the CLONE point the
            # new blobs are genuinely absent while still reachable from `refs/remotes/origin/main`.
            git fetch -q origin >/dev/null 2>&1
        done
        exit 0
    ) || return 1
    [ -d "$d/work/.git" ]
}

# write_ps <path> <line>... — a `REAP_GP_PS_BIN` stub. The produced rows are what a real `ps -axo
# pid=,args=` prints, so the anchored matcher sees exactly the shape it sees in production.
write_ps() {
    local p="$1"; shift
    {
        printf '#!/bin/sh\ncat <<OUT\n'
        local l
        for l in "$@"; do printf '%s\n' "$l"; done
        printf 'OUT\n'
    } >"$p"
    chmod +x "$p"
}
# ⛔ THE CENSUS IS PINNED TO A HERMETIC STUB FOR THE WHOLE SUITE. Every case that does NOT test the
# census would otherwise read THIS box's process table — and this box runs lanes, so a concurrent
# `git fetch`/`git gc` in another checkout would defer the pass and make a case fail (or pass) for the
# host's reason rather than the code's. Cases E and H override it with stubs of their own.
write_ps "$T/ps-default" '    1 /sbin/init' '  5000 bash ./run-lane.sh' '  5001 node ./controller.js'
export REAP_GP_PS_BIN="$T/ps-default"

# write_ps_seq <path> <countfile> <state1> <state2> — a census that ANSWERS DIFFERENTLY on successive
# calls (state 1 = clean, state 2 = writer active). The ONLY way to tell a re-probe from a frozen table.
write_ps_seq() {
    local p="$1" cf="$2"
    cat >"$p" <<OUT
#!/bin/sh
n=0
[ -f "$cf" ] && n="\$(cat "$cf")"
n=\$((n + 1))
printf '%s' "\$n" >"$cf"
if [ "\$n" -ge 2 ]; then
    printf '%s\n' '    1 /sbin/init' ' 4242 git -C /somewhere index-pack --stdin'
else
    printf '%s\n' '    1 /sbin/init' ' 5000 bash ./run-lane.sh'
fi
OUT
    chmod +x "$p"
}
# write_df <path> <avail_kb> — a `df -Pk` stub. ⛔ THREE prints, not one `printf` format: the generated
# script's own `%s`/`%%`/`\n` would otherwise be consumed by the OUTER printf.
write_df() {
    local p="$1" avail="$2"
    cat >"$p" <<OUT
#!/bin/sh
printf '%s\n' 'Filesystem 1024-blocks Used Available Capacity Mounted on'
printf '%s\n' '/dev/fake 1048576 100 $avail 1% /'
OUT
    chmod +x "$p"
}
# write_git_shim <dir> <logfile> <help-text-file> — a `git` that records every invocation and answers
# `repack -h` with a pinned SHORT help text. Used to pin the two spellings the probe must accept and to
# prove `--help` (the MAN PAGER) is never invoked. Everything else is delegated to the real git.
# ⛔ THE SHIM EXITS 129 AND PRINTS TO STDERR, WHICH IS WHAT REAL GIT DOES (measured: git 2.43.0,
# `git repack -h` → usage on stderr, rc=129, because `-h` is an UNRECOGNISED option to `repack`). A
# shim that answered `exit 0` hid a real defect: the probe required `rc = 0`, so it never matched on
# any shipped git and every repo silently took the pre-2.37 `-A --unpack-unreachable` path (loose
# objects instead of cruft packs). The stub is faithful or the case proves nothing.
write_git_shim() {
    local d="$1" logf="$2" helpf="$3" real
    real="$(command -v git)"
    mkdir -p "$d"
    cat >"$d/git" <<OUT
#!/bin/sh
printf '%s\n' "\$*" >>'$logf'
case "\$*" in
    "repack -h"|*" repack -h") cat '$helpf' >&2; exit 129 ;;
esac
exec '$real' "\$@"
OUT
    chmod +x "$d/git"
}

# run_owner <script> <state> <args...> — run the owner hermetically, capturing rc/stdout/stderr.
OUT=""; ERC=0; ERR=""
run_owner() {
    local script="$1" st="$2"; shift 2
    ERC=0
    OUT="$(REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" bash "$script" "$@" 2>"$T/stderr.txt")" || ERC=$?
    ERR="$(cat "$T/stderr.txt" 2>/dev/null)"
    return 0
}
summ() { printf '%s\n' "$OUT" | grep -F 'SUMMARY class=git-pack' | tail -1; }
summ_field() { summ | tr ' ' '\n' | sed -n "s/^$1=//p" | head -1; }
echo_has() { case "$(printf '%s\n' "$OUT")" in *"$1"*) return 0 ;; esac; return 1; }

# The low thresholds make a 4-pack fixture indistinguishable, to the code, from a 22,147-pack cell —
# the class reads the dials, not the host.
LOW="REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999"
run_low() { # <script> <state> <args...>
    local script="$1" st="$2"; shift 2
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" "$@" 2>"$T/stderr.txt")" || ERC=$?
    ERR="$(cat "$T/stderr.txt" 2>/dev/null)"
    return 0
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE A — a partial clone: dry run reports it, `--apply` consolidates it without the network.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_a() { # <script>
    local script="$1" d="$T/a" st="$T/a-state" before after
    mk_partial_clone "$d" 3 || { case_check 1 "fixture: partial clone could not be created"; return 1; }
    before="$(find "$d/work/.git/objects/pack" -maxdepth 1 -type f -name '*.promisor' | wc -l | tr -d ' ')"
    case_check "$([ "$before" -ge 2 ] && echo 0 || echo 1)" "fixture carries $before .promisor packs (needs >= 2 to be a partial-clone shape)"
    case_check "$([ "$(cd "$d/work" && git config --get remote.origin.promisor)" = true ] && echo 0 || echo 1)" \
        "fixture is a PROMISOR clone (remote.origin.promisor=true), the measured cell shape"
    # ⛔ AND IT MUST ACTUALLY BE MISSING OBJECTS, or every assertion below is vacuous (measured: without
    # `uploadpack.allowFilter` on the origin this read 0 and case A still passed).
    local missing_before missing_after
    missing_before="$(missing_count "$d/work")"
    case_check "$([ "$missing_before" -gt 0 ] && echo 0 || echo 1)" \
        "the fixture is REALLY partial: $missing_before object(s) are absent locally (a full clone would make 'fsck clean' prove nothing)"

    run_low "$script" "$st" --repo "$d/work" --dry-run
    case_check "$([ "$ERC" = 5 ] && echo 0 || echo 1)" "dry run with a candidate exits 5 (got rc=$ERC)"
    case_check "$([ "$(summ_field candidates)" = 1 ] && echo 0 || echo 1)" "dry run reports candidates=1 (got '$(summ_field candidates)')"
    case_check "$(echo_has 'WOULD-REPACK' && echo 0 || echo 1)" "dry run prints a WOULD-REPACK row, so the operator sees the work"
    case_check "$([ "$(find "$d/work/.git/objects/pack" -maxdepth 1 -type f -name '*.pack' | wc -l | tr -d ' ')" = "$((before))" ] && echo 0 || echo 1)" \
        "a dry run changed nothing ($before packs before and after)"

    run_low "$script" "$st" --repo "$d/work" --apply
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "--apply exits 0 (got rc=$ERC: $ERR)"
    after="$(find "$d/work/.git/objects/pack" -maxdepth 1 -type f -name '*.pack' | wc -l | tr -d ' ')"
    case_check "$([ "$after" = 1 ] && echo 0 || echo 1)" "$before .promisor packs consolidated to $after pack(s)"
    case_check "$([ "$(summ_field repacked)" = 1 ] && echo 0 || echo 1)" "SUMMARY reports repacked=1 (got '$(summ_field repacked)')"
    case_check "$([ "$(find "$d/work/.git/objects/pack" -maxdepth 1 -type f -name '*.promisor' | wc -l | tr -d ' ')" -ge 1 ] && echo 0 || echo 1)" \
        "the consolidated pack is still a .promisor pack — the clone keeps its blob:none behaviour"

    # ⛔ ORIGIN IS MOVED AWAY BEFORE THE INTEGRITY CHECK, so a pass that needed the network (a refetch,
    # an un-partialize) cannot pass by reaching it. This is the whole "no network" property — and the
    # MISSING COUNT is what makes it measurable: the objects that were absent before must STILL be absent,
    # i.e. the pass consolidated locally instead of fetching them.
    mv "$d/origin.git" "$d/origin.git.gone"
    local fsck_rc=0
    ( cd "$d/work" && git fsck --strict >/dev/null 2>&1 ) || fsck_rc=$?
    missing_after="$(missing_count "$d/work")"
    case_check "$([ "$fsck_rc" = 0 ] && echo 0 || echo 1)" "git fsck --strict is clean with origin UNREACHABLE (rc=$fsck_rc) — no network was used, nothing was un-partialized"
    case_check "$([ "$missing_after" = "$missing_before" ] && echo 0 || echo 1)" \
        "…and the clone is STILL missing $missing_after object(s) (was $missing_before): the pass consolidated locally and never fetched the absent blobs"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE B — a fresh unreachable object is PROTECTED, not pruned.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_b() { # <script>
    local script="$1" d="$T/b" st="$T/b-state" obj
    mk_repo "$d" 4 || { case_check 1 "fixture: repo could not be created"; return 1; }
    obj="$(cd "$d" && echo "a lane's uncommitted staged blob" | git hash-object -w --stdin)" || {
        case_check 1 "fixture: loose object could not be written"; return 1; }
    run_low "$script" "$st" --repo "$d" --apply
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "--apply exits 0 (got rc=$ERC: $ERR)"
    case_check "$([ "$(summ_field repacked)" = 1 ] && echo 0 || echo 1)" "the repack actually ran (repacked=$(summ_field repacked)) — otherwise 'it survived' would be vacuous"
    local t
    t="$(cd "$d" && git cat-file -t "$obj" 2>/dev/null)"
    case_check "$([ "$t" = blob ] && echo 0 || echo 1)" "the FRESH unreachable blob survives --apply (cat-file -t -> '${t:-gone}') — --cruft keeps it, a prune would have destroyed it"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE C — worktrees and a stale ref lock are NOT this class's business.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_c() { # <script>
    local script="$1" d="$T/c" st="$T/c-state" wts
    mk_repo "$d" 4 || { case_check 1 "fixture: repo could not be created"; return 1; }
    rm -rf "$d-wt"
    ( cd "$d" && git worktree add -q --detach "$d-wt" >/dev/null 2>&1 ) || {
        case_check 1 "fixture: linked worktree could not be added"; return 1; }
    # The exact defect measured on pi-cell-3: a 0-byte ref lock left by a killed git, which made
    # `git gc` fail rc=128 for ever. This class must never care about it.
    : >"$d/.git/refs/heads/stale.lock"
    run_low "$script" "$st" --repo "$d" --apply
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "--apply exits 0 (got rc=$ERC: $ERR)"
    case_check "$([ "$(summ_field repacked)" = 1 ] && echo 0 || echo 1)" "the repack actually ran (repacked=$(summ_field repacked)), so the survival assertions below are not vacuous"
    wts="$(cd "$d" && git worktree list 2>/dev/null | wc -l | tr -d ' ')"
    case_check "$([ "$wts" -ge 2 ] && echo 0 || echo 1)" "the linked worktree is STILL REGISTERED ($wts worktree(s)) — git worktree prune was never called"
    case_check "$([ -d "$d-wt" ] && echo 0 || echo 1)" "the linked worktree's directory still exists"
    case_check "$([ -f "$d/.git/refs/heads/stale.lock" ] && echo 0 || echo 1)" "the stale 0-byte ref lock is untouched (git reflog expire / gc were never invoked)"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE D — the age gate both ways, and Phase A runs BEFORE the headroom gate.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_d() { # <script>
    local script="$1" d="$T/d" st="$T/d-state" df
    mk_repo "$d" 4 || { case_check 1 "fixture: repo could not be created"; return 1; }
    : >"$d/.git/objects/pack/tmp_pack_aged"
    : >"$d/.git/objects/tmp_obj_aged"
    : >"$d/.git/objects/pack/tmp_pack_fresh"
    touch -t 202001010000 "$d/.git/objects/pack/tmp_pack_aged" "$d/.git/objects/tmp_obj_aged"

    # dry run first: the aged pair is a candidate, the fresh one is not
    run_low "$script" "$st" --repo "$d" --dry-run
    case_check "$([ "$ERC" = 5 ] && echo 0 || echo 1)" "dry run with aged scratch + a repack candidate exits 5 (got rc=$ERC)"
    case_check "$(echo_has 'WOULD-REMOVE-TMP' && echo 0 || echo 1)" "dry run names the aged scratch with WOULD-REMOVE-TMP"
    case_check "$(echo_has 'tmp_pack_aged' && echo 0 || echo 1)" "the AGED tmp_pack_* is a candidate"
    case_check "$(echo_has 'tmp_pack_fresh' && echo 1 || echo 0)" "the FRESH tmp_pack_* is NOT a candidate — the age gate is the only reason, and it holds"
    case_check "$([ -f "$d/.git/objects/pack/tmp_pack_aged" ] && echo 0 || echo 1)" "a dry run removed nothing"

    # ⛔ PHASE A BEFORE THE HEADROOM GATE: `df` says 10 KiB free, far below REAP_GP_MIN_FREE_MB, so the
    # repack is REFUSED — and the aged scratch is removed anyway, because reclaiming scratch is what
    # creates the headroom the repack needs.
    df="$T/df-low"; write_df "$df" 10
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_DF_BIN="$df" \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>"$T/stderr.txt")" || ERC=$?
    case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "below the headroom floor the repack is REFUSED and the pass exits 3 (got rc=$ERC)"
    case_check "$(echo_has 'REFUSED-HEADROOM' && echo 0 || echo 1)" "the refusal is NAMED (REFUSED-HEADROOM), not implied by an absent repack"
    case_check "$([ "$(summ_field census)" = ok ] && echo 0 || echo 1)" "census=ok — the refusal is a headroom decision, not an unreadable probe"
    case_check "$([ ! -f "$d/.git/objects/pack/tmp_pack_aged" ] && echo 0 || echo 1)" "the AGED tmp_pack_* was removed by Phase A before the headroom gate ran"
    case_check "$([ ! -f "$d/.git/objects/tmp_obj_aged" ] && echo 0 || echo 1)" "the AGED tmp_obj_* (under objects/, depth 2) was removed too"
    case_check "$([ -f "$d/.git/objects/pack/tmp_pack_fresh" ] && echo 0 || echo 1)" "the FRESH tmp_pack_* survived the armed pass"
    case_check "$([ "$(summ_field repacked)" = 0 ] && echo 0 || echo 1)" "no repack happened (repacked=$(summ_field repacked))"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE E — the census: fail-closed, anchored, and re-asked before the delete.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_e() { # <script>
    local script="$1" d="$T/e" st="$T/e-state" ps
    mk_repo "$d" 4 || { case_check 1 "fixture: repo could not be created"; return 1; }

    # (1) an ACTIVE git writer defers — with work present
    ps="$T/ps-git"; write_ps "$ps" '    1 /sbin/init' ' 4242 git -C /somewhere index-pack --stdin'
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_PS_BIN="$ps" \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>"$T/stderr.txt")" || ERC=$?
    case_check "$([ "$ERC" = 7 ] && echo 0 || echo 1)" "a live 'git index-pack' DEFERS the pass (exit 7, got rc=$ERC)"
    case_check "$([ "$(summ_field deferred)" = 1 ] && echo 0 || echo 1)" "SUMMARY reports deferred=1 (got '$(summ_field deferred)')"
    case_check "$([ "$(pack_count "$d")" = 4 ] && echo 0 || echo 1)" "nothing was repacked under a live writer ($(pack_count "$d") packs still)"

    # (2) the dashed and bare-git spellings BOTH match
    for line in ' 4243 git -C /r repack -d --cruft' ' 4244 /usr/lib/git-core/git-receive-pack /r' ' 4245 git --git-dir=/r/.git gc --auto'; do
        ps="$T/ps-spell"; write_ps "$ps" '    1 /sbin/init' "$line"
        ERC=0
        OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_PS_BIN="$ps" \
               REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
               bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
        case_check "$([ "$ERC" = 7 ] && echo 0 || echo 1)" "'$line' is recognised as a git writer (exit 7, got rc=$ERC)"
    done

    # (3) NON-git processes carrying the words `gc` / `prune` must NOT defer — a substring test makes
    # this class inert on every box that builds anything
    ps="$T/ps-nongit"; write_ps "$ps" \
        '    1 /sbin/init' '  101 gcc -c foo.c' '  102 gcloud compute instances list' \
        '  103 uv cache prune' '  104 bash pi-task-session-prune.sh' '  105 bash scripts/disk-reaper.sh --apply'
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_PS_BIN="$ps" \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "gcc / gcloud / 'uv cache prune' / pi-task-session-prune.sh do NOT defer (exit $ERC)"
    case_check "$([ "$(summ_field repacked)" = 1 ] && echo 0 || echo 1)" "…and the pass went on to repack (repacked=$(summ_field repacked))"

    # (4) a `ps` that FAILS, and one that answers NOTHING, are both fail-closed
    local pf="$T/ps-fail" pe="$T/ps-empty"
    printf '#!/bin/sh\nexit 1\n' >"$pf"; chmod +x "$pf"
    printf '#!/bin/sh\n:\n' >"$pe"; chmod +x "$pe"
    mk_repo "$T/e2" 4
    for stub in "$pf" "$pe"; do
        ERC=0
        OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_PS_BIN="$stub" \
               REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
               bash "$script" --repo "$T/e2" --apply 2>/dev/null)" || ERC=$?
        case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "an unreadable census ($(basename "$stub")) exits 3 fail-closed (got rc=$ERC)"
        case_check "$([ "$(summ_field census)" = unreadable ] && echo 0 || echo 1)" "…and says census=unreadable (got '$(summ_field census)')"
        case_check "$([ "$(pack_count "$T/e2")" = 4 ] && echo 0 || echo 1)" "…and repacked nothing ($(pack_count "$T/e2") packs still)"
    done

    # (5) the re-probe before the DELETE is a real re-read
    mk_repo "$T/e3" 4
    : >"$T/e3/.git/objects/pack/tmp_pack_aged"
    touch -t 202001010000 "$T/e3/.git/objects/pack/tmp_pack_aged"
    ps="$T/ps-seq"; rm -f "$T/ps-seq.count"; write_ps_seq "$ps" "$T/ps-seq.count"
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=999999 REAP_GP_MAX_PACK_MB=999999 REAP_GP_PS_BIN="$ps" \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$T/e3" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 7 ] && echo 0 || echo 1)" "a writer that appears AFTER classification defers the removal (exit 7, got rc=$ERC)"
    case_check "$([ -f "$T/e3/.git/objects/pack/tmp_pack_aged" ] && echo 0 || echo 1)" \
        "the aged scratch SURVIVED, so the second census call was a FRESH process table and not the frozen first one"
    case_check "$([ "$(cat "$T/ps-seq.count" 2>/dev/null)" -ge 2 ] && echo 0 || echo 1)" "the census stub was asked at least twice (asked $(cat "$T/ps-seq.count" 2>/dev/null) time(s))"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE F — the `--cruft` probe: both short-help spellings, and NEVER `--help`.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_f() { # <script>
    local script="$1" d="$T/f" st="$T/f-state" shim log help
    log="$T/f.gitlog"; help="$T/f.help"
    mk_repo "$d" 4 || { case_check 1 "fixture: repo could not be created"; return 1; }

    # Git >= 2.44 groups the options: `--[no-]cruft`, `--[no-]cruft-expiration`
    printf '%s\n' 'usage: git repack [<options>]' '' \
        '    --[no-]cruft          same as -a, pack unreachable cruft objects separately' \
        '    --[no-]cruft-expiration <approxidate>' \
        '    -d                    remove redundant packs' >"$help"
    shim="$T/f-shim-modern"; : >"$log"
    write_git_shim "$shim" "$log" "$help"
    ERC=0
    OUT="$(PATH="$shim:$PATH" REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
    # ⛔ rc=0 HERE IS THE PASS COMPLETING, and the shim's `repack -h` exits 129 exactly as real git
    # does — so this arm also proves the probe does NOT depend on the usage exit status.
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "the modern spellings (--[no-]cruft / --[no-]cruft-expiration) are accepted, against a probe that exits 129 like real git (rc=$ERC)"
    case_check "$(grep -q -- 'repack -d --cruft' "$log" && echo 0 || echo 1)" "…and the CRUFT path is the one taken"
    case_check "$(grep -q -- '--cruft-expiration=2.weeks.ago' "$log" && echo 0 || echo 1)" "…with the cruft expiration passed"

    # Git 2.37–2.43 print the single (ungrouped) spellings
    printf '%s\n' 'usage: git repack [<options>]' '' \
        '    --cruft               same as -a, pack unreachable cruft objects separately' \
        '    --cruft-expiration <approxidate>' \
        '    -d                    remove redundant packs' >"$help"
    mk_repo "$T/f2" 4
    shim="$T/f-shim-legacy"; : >"$log"
    write_git_shim "$shim" "$log" "$help"
    ERC=0
    OUT="$(PATH="$shim:$PATH" REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$T/f2" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "the legacy spellings (--cruft / --cruft-expiration) are accepted (rc=$ERC)"
    # ⛔ AND THE SHIM REALLY DID ANSWER 129 — otherwise the two arms above are testing a stub that
    # behaves nothing like the git this class runs against.
    case_check "$("$shim/git" repack -h >/dev/null 2>&1; [ $? = 129 ] && echo 0 || echo 1)" \
        "the git stub exits 129 for 'repack -h', which is what real git does (measured 2.43.0)"
    case_check "$(grep -q -- 'repack -d --cruft' "$log" && echo 0 || echo 1)" "…and the CRUFT path is taken on an ungroupped help text too"

    # A git whose help advertises NEITHER must take the legacy `-A -d --unpack-unreachable` path.
    printf '%s\n' 'usage: git repack [<options>]' '' '    -A      same as -a, and turn unreachable objects loose' >"$help"
    mk_repo "$T/f3" 4
    shim="$T/f-shim-old"; : >"$log"
    write_git_shim "$shim" "$log" "$help"
    ERC=0
    OUT="$(PATH="$shim:$PATH" REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$T/f3" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "a git without --cruft still completes (rc=$ERC)"
    case_check "$(grep -q -- 'repack -A -d --unpack-unreachable=2.weeks.ago' "$log" && echo 0 || echo 1)" "…via the legacy -A / --unpack-unreachable path"

    # ⛔ AND `--help` IS NEVER PASSED: it spawns the MAN PAGER and would hang an unattended pass.
    case_check "$(grep -q -- 'repack --help' "$log" && echo 1 || echo 0)" "git repack --help was NEVER invoked (a MAN PAGER in a scheduled unit is a hang)"
    case_check "$(grep -q -- 'repack -h' "$log" && echo 0 || echo 1)" "the probe used the compiled-in SHORT help (repack -h)"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE G — the headroom gate (and its unmeasurable arm).
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_g() { # <script>
    local script="$1" d="$T/g" st="$T/g-state" df tamper du_broken
    mk_repo "$d" 4 || { case_check 1 "fixture: repo could not be created"; return 1; }
    df="$T/df-low"; write_df "$df" 1024          # 1 MiB free, below the 4096 MiB floor
    local before
    before="$(find "$d/.git/objects/pack" -maxdepth 1 -name 'tmp_pack_*' | wc -l | tr -d ' ')"
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_DF_BIN="$df" \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "free space below REAP_GP_MIN_FREE_MB refuses the repack (exit 3, got rc=$ERC)"
    case_check "$(echo_has 'REFUSED-HEADROOM' && echo 0 || echo 1)" "the refusal is named"
    case_check "$([ "$(pack_count "$d")" = 4 ] && echo 0 || echo 1)" "no pack was rewritten ($(pack_count "$d") packs)"
    case_check "$([ "$(find "$d/.git/objects/pack" -maxdepth 1 -name 'tmp_pack_*' | wc -l | tr -d ' ')" = "$before" ] && echo 0 || echo 1)" \
        "no NEW tmp_pack_* was left behind by a half-started repack"
    # An UNREADABLE `df` must not license the repack either: an unknown headroom is not a satisfied one.
    mk_repo "$T/g2" 4
    tamper="$T/df-broken"; printf '#!/bin/sh\nexit 1\n' >"$tamper"; chmod +x "$tamper"
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_DF_BIN="$tamper" \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$T/g2" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "an UNREADABLE df also refuses the repack (exit 3, got rc=$ERC)"
    case_check "$([ "$(pack_count "$T/g2")" = 4 ] && echo 0 || echo 1)" "…and nothing was rewritten"

    # ⛔ AN UNREADABLE `du` MUST NOT PUBLISH `pack_mb=0` (#4471 review P2). A pack dir that could not be
    # measured used to print `KEEP reason=under-threshold packs=0 pack_mb=0`, exit 0, and read as
    # `verdict_git_pack=ok` in the record, the supervisor and fleet-health — the exact false PASS this
    # class exists to remove. The measurement is now UNKNOWN, so the repo is refused and named.
    mk_repo "$T/g3" 4
    du_broken="$T/du-broken"; printf '#!/bin/sh\nexit 1\n' >"$du_broken"; chmod +x "$du_broken"
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=999999 REAP_GP_MAX_PACK_MB=1 REAP_GP_DU_BIN="$du_broken" \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$T/g3" --dry-run 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "an UNREADABLE du FAILS CLOSED rather than publishing pack_mb=0 (exit 3, got rc=$ERC)"
    case_check "$(echo_has 'FAIL-CLOSED' && echo_has 'UNKNOWN rather than small' && echo 0 || echo 1)" "…and the refusal is NAMED on stdout (FAIL-CLOSED … UNKNOWN rather than small)"
    case_check "$(echo_has 'census=probe-unreadable' && echo 0 || echo 1)" "…and marks census=probe-unreadable so callers publish candidates=?"
    case_check "$(echo_has 'reason=under-threshold' && echo 1 || echo 0)" "…and NO under-threshold KEEP line is printed for a repo that was never measured"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE H — a healthy repo exits 0 without ever invoking git repack, even on a busy box.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_h() { # <script>
    local script="$1" d="$T/h" st="$T/h-state" shim log help ps
    mk_repo "$d" 3 || { case_check 1 "fixture: repo could not be created"; return 1; }
    log="$T/h.gitlog"; help="$T/h.help"; : >"$log"
    printf '%s\n' 'usage: git repack [<options>]' '    --[no-]cruft' '    --[no-]cruft-expiration <d>' >"$help"
    shim="$T/h-shim"; write_git_shim "$shim" "$log" "$help"
    # A foreign git writer is active on the box the whole time.
    ps="$T/ps-h"; write_ps "$ps" '    1 /sbin/init' ' 9001 git -C /other fetch --all'
    ERC=0
    OUT="$(PATH="$shim:$PATH" REAP_GP_PS_BIN="$ps" REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "a healthy repo under both thresholds exits 0 despite a live git writer (got rc=$ERC)"
    case_check "$([ "$(summ_field kept)" = 1 ] && echo 0 || echo 1)" "…and is counted kept=1 (got '$(summ_field kept)')"
    case_check "$([ "$(summ_field deferred)" = 0 ] && echo 0 || echo 1)" "…and NOT deferred ($(summ_field deferred))"
    case_check "$(grep -q -- 'repack' "$log" && echo 1 || echo 0)" "git repack was never invoked on a healthy repo"
    case_check "$([ "$(summ_field census)" = unread ] && echo 0 || echo 1)" "the census is reported UNREAD (not consulted), so nobody reads a healthy repo as a measured census"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE I — the lock, the dedupe, and the GIT_* scrub.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_i() { # <script>
    local script="$1" d="$T/i" st="$T/i-state" key
    mk_repo "$d" 4 || { case_check 1 "fixture: repo could not be created"; return 1; }

    # (1) a HELD per-repo lock defers, and the losing pass must not remove it
    key="$(printf '%s' "$d/.git" | cksum | awk '{print $1}')"
    mkdir -p "$st/reap-git-packs-$key.lock"
    printf 'pid=%s\nstarted=%s\n' "$$" "$(date +%s)" >"$st/reap-git-packs-$key.lock/token"
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 7 ] && echo 0 || echo 1)" "a lock held by a LIVE pid defers (exit 7, got rc=$ERC)"
    case_check "$([ -d "$st/reap-git-packs-$key.lock" ] && echo 0 || echo 1)" "the losing pass did NOT remove the live holder's lock"
    case_check "$([ "$(pack_count "$d")" = 4 ] && echo 0 || echo 1)" "…and repacked nothing"
    rm -rf "$st/reap-git-packs-$key.lock"

    # (1c) an uncreatable lock (missing/unwritable state dir) FAILS CLOSED (exit 3), never deferred (exit 7)
    : >"$T/not-a-state-dir"
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_STATE_DIR="$T/not-a-state-dir" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "an uncreatable lock fails closed (exit 3, got rc=$ERC) instead of falsely deferring (7)"
    case_check "$(echo_has 'lock-uncreatable' && echo 0 || echo 1)" "…naming lock-uncreatable in the ledger"
    case_check "$([ "$(pack_count "$d")" = 4 ] && echo 0 || echo 1)" "…and repacked nothing"

    # (1b) A TOKENLESS LOCK IS HONOURED WHILE YOUNG AND RECLAIMED PAST THE BOUND (review finding, P1).
    # Without the second half, ONE SIGKILL between `mkdir` and the token write (or a state dir that
    # could not take those two lines) blocked that object store FOREVER — and because this owner's 7
    # maps to 6 DEFERRED, every later pass read GREEN while never touching it, on exactly the box whose
    # disk caused the failure. MEASURED before the fix: an empty lock dir with
    # REAP_GP_LOCK_STALE_SECONDS=0 exited 7 and left the dir in place.
    mkdir -p "$st/reap-git-packs-$key.lock"                 # no token at all: the killed-pass shape
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 7 ] && echo 0 || echo 1)" "a YOUNG tokenless lock still defers (exit 7, got rc=$ERC) — its owner may be mid-write"
    case_check "$([ -d "$st/reap-git-packs-$key.lock" ] && echo 0 || echo 1)" "…and is NOT removed while young"
    age_dir_minutes "$st/reap-git-packs-$key.lock" 3 || case_check 1 "fixture: this host can age a directory (neither 'date -v' nor 'date -d' worked)"
    ERC=0
    OUT="$(REAP_GP_LOCK_STALE_SECONDS=0 REAP_GP_MAX_PACKS=2 REAP_GP_MAX_PACK_MB=999999 \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" bash "$script" --repo "$d" --apply 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "a STALE tokenless lock IS reclaimed, so the class self-heals (exit 0, got rc=$ERC: $ERR)"
    case_check "$([ "$(summ_field repacked)" = 1 ] && echo 0 || echo 1)" "…and the work it was blocking actually ran (repacked=$(summ_field repacked))"
    case_check "$(echo_has 'reclaiming a STALE lock' && echo 0 || echo 1)" "…and the reclaim is NAMED in the ledger, not silent"
    rm -rf "$st/reap-git-packs-$key.lock"

    # (2) a main checkout + its linked worktree dedupe onto ONE object store
    rm -rf "$T/i-wt"
    ( cd "$d" && git worktree add -q --detach "$T/i-wt" >/dev/null 2>&1 ) || {
        case_check 1 "fixture: linked worktree could not be added"; return 1; }
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS=999999 REAP_GP_MAX_PACK_MB=999999 REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --repo "$T/i-wt" --dry-run 2>/dev/null)" || ERC=$?
    case_check "$([ "$(summ_field repos)" = 1 ] && echo 0 || echo 1)" "a main checkout + linked worktree dedupe to repos=1 (got '$(summ_field repos)')"
    case_check "$(echo_has 'DEDUPE' && echo 0 || echo 1)" "the dedupe is NAMED in the ledger, not silent"

    # (3) an inherited GIT_DIR MUST NOT redirect the pass
    mk_repo "$T/i-other" 4
    ERC=0
    OUT="$(GIT_DIR="$T/i-other/.git" REAP_GP_MAX_PACKS=999999 REAP_GP_MAX_PACK_MB=999999 \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --dry-run 2>/dev/null)" || ERC=$?
    case_check "$(echo_has "$T/i-other" && echo 1 || echo 0)" \
        "an inherited GIT_DIR naming another repo did not redirect the pass (it never mentions that repo)"
    case_check "$(echo_has "common=$d/.git" && echo 0 || echo 1)" \
        "…the pass resolved the repo it was GIVEN ($d/.git)"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE J — the dials are BOUNDED, not merely digit-only.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_j() { # <script>
    local script="$1" d="$T/j" st="$T/j-state" v
    mk_repo "$d" 4 || { case_check 1 "fixture: repo could not be created"; return 1; }
    for v in 'abc' '1.5' '-1' ' 120' '18446744073709551616'; do
        ERC=0
        OUT="$(REAP_GP_TMP_MIN_AGE_MINUTES="$v" REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
               bash "$script" --repo "$d" --dry-run 2>/dev/null)" || ERC=$?
        case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "REAP_GP_TMP_MIN_AGE_MINUTES='$v' is refused at startup (exit 3, got rc=$ERC)"
        case_check "$(echo_has 'SUMMARY class=git-pack' && echo 0 || echo 1)" "…and still emits a SUMMARY, so a refused pass leaves a ledger"
        case_check "$([ "$(summ_field census)" = dial-invalid ] && echo 0 || echo 1)" "…with census=dial-invalid (got '$(summ_field census)')"
    done
    # A leading-zero value that IS numerically fine is NORMALISED, not refused (the octal trap).
    ERC=0
    OUT="$(REAP_GP_TMP_MIN_AGE_MINUTES=0120 REAP_GP_MAX_PACKS=999999 REAP_GP_MAX_PACK_MB=999999 \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --dry-run 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "a leading-zero dial ('0120') is NORMALISED rather than aborting the arithmetic (rc=$ERC)"
    # ⛔ AN EMPTIED NUMERIC DIAL TAKES THE SHIPPED DEFAULT, and that is the SAFE direction: every dial
    # here bounds a delete or a multi-GB write, so falling back to the shipped value cannot widen the
    # pass. It is asserted rather than left implicit, because "empty means default" and "empty means
    # unbounded" are one character apart and only one of them is acceptable.
    ERC=0
    OUT="$(REAP_GP_MAX_PACKS='' REAP_GP_MAX_PACK_MB='' REAP_GP_MIN_FREE_MB='' \
           REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" \
           bash "$script" --repo "$d" --dry-run 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 0 ] && echo 0 || echo 1)" "an EMPTIED numeric dial takes the shipped default rather than becoming unbounded (rc=$ERC)"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# CASE K — a pass with no repo is a refusal, not a measured zero.
# ═════════════════════════════════════════════════════════════════════════════════════════════════
case_k() { # <script>
    local script="$1" st="$T/k-state"
    ERC=0
    OUT="$(REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" bash "$script" --dry-run 2>"$T/k.err")" || ERC=$?
    ERR="$(cat "$T/k.err" 2>/dev/null)"
    case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "no --repo refuses at startup (exit 3, got rc=$ERC)"
    case_check "$([ "$(summ_field census)" = no-repos ] && echo 0 || echo 1)" "…with census=no-repos (got '$(summ_field census)')"
    # ⛔ THE MESSAGE, not only the code: a second guard ("nothing was scanned") sits behind this one and
    # produces the SAME rc, so a mutant that removes the first guard was invisible to a code-only check.
    case_check "$(grep -qF 'no --repo was given' <<<"$ERR" && echo 0 || echo 1)" \
        "…and names the actual problem ('no --repo was given'), not the downstream 'nothing was scanned'"
    # …and a --repo that git cannot use leaves nothing scanned, which is the same refusal.
    ERC=0
    OUT="$(REAP_GP_STATE_DIR="$st" REAP_GP_LOG="$st/log" bash "$script" --repo "$T/definitely-not-a-repo" --dry-run 2>/dev/null)" || ERC=$?
    case_check "$([ "$ERC" = 3 ] && echo 0 || echo 1)" "an unusable --repo leaves nothing scanned and refuses (exit 3, got rc=$ERC)"
    case_check "$(echo_has 'WARN ignoring' && echo 0 || echo 1)" "…naming the repo it could not use"
    return "$CASE_FAIL"
}

# ═════════════════════════════════════════════════════════════════════════════════════════════════
# mutants
# ═════════════════════════════════════════════════════════════════════════════════════════════════
MUT_A="$T/mut-a.sh"      # threshold predicate -> over=0
MUT_B="$T/mut-b.sh"      # (shares A)
MUT_C="$T/mut-c.sh"      # (shares A)
MUT_D="$T/mut-d.sh"      # age gate inverted
MUT_E="$T/mut-e.sh"      # empty ps treated as an idle box
MUT_F="$T/mut-f.sh"      # writer regexes un-anchored
MUT_G="$T/mut-g.sh"      # headroom refusal removed
MUT_H="$T/mut-h.sh"      # under-threshold return removed
MUT_I="$T/mut-i.sh"      # lock mkdir -> true
MUT_J="$T/mut-j.sh"      # dedupe key unreachable
MUT_K="$T/mut-k.sh"      # GIT_* scrub removed
MUT_L="$T/mut-l.sh"      # magnitude bound removed
MUT_M="$T/mut-m.sh"      # no-repos guard removed
MUT_N="$T/mut-n.sh"      # cruft-expiration probe pattern neutered
MUT_O="$T/mut-o.sh"      # the lock-dir age probe can never report "aged"
MUT_P="$T/mut-p.sh"      # lock-uncreatable branch disabled (falls through to defer rc 7)
MUT_Q="$T/mut-q.sh"      # the probe-unreadable fail-closed arm disabled (pack_mb=0 reads as healthy)

apply_mutation "$OWNER" "$MUT_A" 's/^    if \[ "\$pack_count" -ge "\$max_packs" \] || \[ "\$pack_mb" -ge "\$max_pack_mb" \]; then over=1; fi$/    over=0/' \
    && ok "mutation A applied (threshold predicate neutered)" || bad "mutation A could not be applied — the suite is no longer checking that arm"
cp "$MUT_A" "$MUT_B" 2>/dev/null; cp "$MUT_A" "$MUT_C" 2>/dev/null
case_check "$([ -f "$MUT_B" ] && [ -f "$MUT_C" ] && echo 0 || echo 1)" "mutants B/C reuse A's mutation (both assert the repack arm)"

# ⛔ TWO anchors, on purpose: the age gate is asserted at BOTH `find` sites (the pack scratch and the
# `objects/` scratch), and the mutant must invert both or the case would only half-cover the gate.
require_single_anchor "$OWNER" '            -mmin "+$tmp_age_min" 2>/dev/null' 'mutation D' 2 \
    || bad "mutation D anchor count changed"
apply_mutation "$OWNER" "$MUT_D" 's/-mmin "+\$tmp_age_min"/-mmin "-\$tmp_age_min"/' \
    && ok "mutation D applied (the age gate inverted: only FRESH scratch is a candidate)" || bad "mutation D could not be applied"

apply_mutation "$OWNER" "$MUT_E" 's/^    if \[ -z "\$out" \]; then$/    if false; then/' \
    && ok "mutation E applied (an empty census table reads as an idle box)" || bad "mutation E could not be applied"

apply_mutation "$OWNER" "$MUT_F" 's@^GP_WRITER_RE1=.*$@GP_WRITER_RE1="(gc)"@; s@^GP_WRITER_RE2=.*$@GP_WRITER_RE2="(gc)"@' \
    && ok "mutation F applied (the writer match un-anchored to a bare 'gc' substring)" || bad "mutation F could not be applied"

apply_mutation "$OWNER" "$MUT_G" 's@^            if \[ "\$(( before_kb / 1024 ))" -lt "\$min_free_mb" \]; then$@            if false; then@' \
    && ok "mutation G applied (the headroom refusal removed)" || bad "mutation G could not be applied"

require_single_anchor "$OWNER" '    if [ -n "$probe_unreadable" ]; then' 'mutation Q' \
    || bad "mutation Q anchor is not unique"
apply_mutation "$OWNER" "$MUT_Q" 's/^    if \[ -n "\$probe_unreadable" \]; then$/    if false; then/' \
    && ok "mutation Q applied (an unmeasured pack dir falls through to under-threshold KEEP)" || bad "mutation Q could not be applied"

apply_mutation "$OWNER" "$MUT_H" 's/^    if \[ "\$n_aged" -eq 0 \] && \[ "\$over" = 0 \]; then$/    if false; then/' \
    && ok "mutation H applied (the deferral stops being conditional on there being work)" || bad "mutation H could not be applied"

apply_mutation "$OWNER" "$MUT_I" 's@^    if mkdir "\$LOCK_DIR" 2>/dev/null; then$@    if true; then@' \
    && ok "mutation I applied (the lock always 'succeeds')" || bad "mutation I could not be applied"

apply_mutation "$OWNER" "$MUT_J" 's@^        \*" \$_canon "\*)$@        *" NEVER-MATCH "*)@' \
    && ok "mutation J applied (the dedupe key is unreachable)" || bad "mutation J could not be applied"

apply_mutation "$OWNER" "$MUT_K" 's@^unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES$@:@' \
    && ok "mutation K applied (the GIT_* scrub removed)" || bad "mutation K could not be applied"

apply_mutation "$OWNER" "$MUT_L" 's@^    \[ "\${#_n}" -le 9 \] || return 2$@    :@' \
    && ok "mutation L applied (the dial magnitude bound removed)" || bad "mutation L could not be applied"

apply_mutation "$OWNER" "$MUT_M" 's@^if \[ -z "\$REPOS_ARG" \]; then$@if false; then@' \
    && ok "mutation M applied (the no-repos guard removed)" || bad "mutation M could not be applied"

# ⛔ This one targets the SECOND probe (the `--cruft-expiration` half) by a substring that
# carries no regex metacharacter a shell-quoted sed has to fight: `?cruft-expiration' <<<`
# occurs exactly once in the owner.
require_single_anchor "$OWNER" "    grep -E -q -- '--(\\[no-\\])?cruft-expiration' <<<\"\$help\" || return 1" 'mutation N' \
    || bad "mutation N anchor is not unique"
apply_mutation "$OWNER" "$MUT_N" "s@?cruft-expiration' <<<@?cruft-EXPIRATION-NEVER' <<<@" \
    && ok "mutation N applied (the cruft-expiration probe can never match)" || bad "mutation N could not be applied"

# ⛔ THE AGE PROBE THAT MAKES A TOKENLESS LOCK RECLAIMABLE. Neutered, `lock_dir_aged` never reports
# "aged", so a stale unattributable lock is honoured forever — the P1 this case exists to catch.
require_single_anchor "$OWNER" '    out="$(tb_timeout "$PROBE_TIMEOUT" find "$LOCK_DIR" -maxdepth 0 -mmin "+$mins" 2>/dev/null)"' 'mutation O' \
    || bad "mutation O anchor is not unique"
apply_mutation "$OWNER" "$MUT_O" 's@-mmin "+\$mins" 2>/dev/null)"@-mmin "+999999" 2>/dev/null)"@' \
    && ok "mutation O applied (a tokenless lock can never age out)" || bad "mutation O could not be applied"

require_single_anchor "$OWNER" '    if [ "$_lrc" -eq 2 ]; then' 'mutation P' \
    || bad "mutation P anchor is not unique"
apply_mutation "$OWNER" "$MUT_P" 's/^    if \[ "\$_lrc" -eq 2 \]; then$/    if false; then/' \
    && ok "mutation P applied (lock-uncreatable falls through to soft deferral rc 7)" || bad "mutation P could not be applied"

# ═════════════════════════════════════════════════════════════════════════════════════════════════
printf '\n── real file ───────────────────────────────────────────────────────────────────\n'
expect_pass "A  a partial clone: dry run reports, --apply consolidates (origin offline, fsck clean)" case_a "$OWNER"
expect_pass "B  a fresh unreachable object survives --apply"                                          case_b "$OWNER"
expect_pass "C  worktrees + a stale ref lock survive untouched"                                      case_c "$OWNER"
expect_pass "D  the age gate both ways; Phase A runs before the headroom gate"                       case_d "$OWNER"
expect_pass "E  census: anchored, fail-closed, re-asked before the delete"                           case_e "$OWNER"
expect_pass "F  the --cruft probe accepts both spellings and never calls --help"                     case_f "$OWNER"
expect_pass "G  the headroom gate refuses a repack (and its unmeasurable arm)"                       case_g "$OWNER"
expect_pass "H  a healthy repo exits 0 and never invokes git repack"                                 case_h "$OWNER"
expect_pass "I  the lock, the dedupe, and the GIT_* scrub"                                           case_i "$OWNER"
expect_pass "J  the dials are bounded, not merely digit-only"                                        case_j "$OWNER"
expect_pass "K  a pass with no repo is a refusal"                                                    case_k "$OWNER"

printf '\n── mutants (each MUST fail the case it belongs to) ────────────────────────────\n'
expect_fail "A  survives a neutered threshold predicate"                       case_a "$MUT_A"
expect_fail "B  survives a neutered threshold predicate"                       case_b "$MUT_B"
expect_fail "C  survives a neutered threshold predicate"                       case_c "$MUT_C"
expect_fail "D  survives an inverted age gate"                                 case_d "$MUT_D"
expect_fail "E  survives an empty census read as idle"                         case_e "$MUT_E"
expect_fail "E  survives un-anchored writer regexes"                           case_e "$MUT_F"
expect_fail "F  survives a cruft-expiration probe that can never match"        case_f "$MUT_N"
expect_fail "G  survives a removed headroom refusal"                           case_g "$MUT_G"
expect_fail "G  survives an unmeasured pack dir read as under-threshold"        case_g "$MUT_Q"
expect_fail "H  survives an unconditional census deferral"                     case_h "$MUT_H"
expect_fail "I  survives a lock that is never taken"                           case_i "$MUT_I"
expect_fail "I  survives a dedupe that never matches"                          case_i "$MUT_J"
expect_fail "I  survives a removed GIT_* scrub"                                case_i "$MUT_K"
expect_fail "I  survives a tokenless lock that can never age out"              case_i "$MUT_O"
expect_fail "I  survives an uncreatable lock treated as a soft deferral"       case_i "$MUT_P"
expect_fail "J  survives a removed dial magnitude bound"                       case_j "$MUT_L"
expect_fail "K  survives a removed no-repos guard"                             case_k "$MUT_M"

printf '\n────────────────────────────────────────────────────────────────────────────────\n'
printf 'passed: %s   failed: %s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
exit 0
