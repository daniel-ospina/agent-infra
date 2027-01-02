#!/usr/bin/env bash
# surface-policy-controllers.test.sh — integration tests for PR 1 Option A+ bash controllers (#4747).
# Covers: park-human.sh, orch-loop.sh, pr-sickness.sh, auto-rail.sh, merge-one.sh, scripts/admin-merge.sh.
# Pure POSIX / bash 3.2 compatible (macOS /bin/bash + Linux bash 5).
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
SP_PY="$HERE/surface_policy.py"
ORCH="$HERE/orch-loop.sh"
PS_MOD="$HERE/pr-sickness.sh"
AUTO_RAIL="$HERE/auto-rail.sh"
MERGE_ONE="$HERE/merge-one.sh"
ADMIN_MERGE="$REPO_ROOT/scripts/admin-merge.sh"
PARK_HUMAN="$HERE/park-human.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/sp-ctrl-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
ok()  { printf '  ✅ %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf '  ❌ %s\n' "$1"; FAIL=$((FAIL + 1)); }
eq()  { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3 (got '$1', want '$2')"; fi; }
has() { if grep -qF -- "$2" <<<"$1"; then ok "$3"; else bad "$3 (missing '$2')"; fi; }
no()  { if grep -qF -- "$2" <<<"$1"; then bad "$3 (FOUND '$2')"; else ok "$3"; fi; }

SHA1="1111111111111111111111111111111111111111"
BASE_OID="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

mkdir -p "$TMP/bin" "$TMP/home" "$TMP/records" "$TMP/fix" "$TMP/repo" "$TMP/sym" "$TMP/state" "$TMP/empty-ps" "$TMP/logdir"

# ── Fake gh driven by FAKE_SCENARIO (pass | park_baseline | hold_missing | hold_inflight) ────────
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
set -u
SCEN="${FAKE_SCENARIO:-pass}"
SHA="${FAKE_SHA:-1111111111111111111111111111111111111111}"
BASE_OID="${FAKE_BASE_OID:-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}"
if [ -n "${GH_SPY:-}" ]; then
  printf 'GH %s\n' "$*" >> "$GH_SPY"
fi
args=" $* "
case "$1" in
  pr)
    sub="${2:-}"
    case "$sub" in
      view)
        case "$args" in
          *"autoMergeRequest"*)
            if [ -n "${DISARM_FLAG:-}" ] && [ -f "$DISARM_FLAG" ]; then
              printf '{"autoMergeRequest":null}\n'
            else
              printf '{"autoMergeRequest":{"enabledAt":"2026-01-01T00:00:00Z"}}\n'
            fi
            exit 0 ;;
          *"headRefOid,baseRefName,baseRefOid,changedFiles"*)
            printf '{"headRefOid":"%s","baseRefName":"main","baseRefOid":"%s","changedFiles":1}\n' "$SHA" "$BASE_OID"
            exit 0 ;;
          *" --json body "*) printf 'Refs #123\n'; exit 0 ;;
          *"baseRefName"*)
            printf 'main\n'
            exit 0 ;;
          *"headRefOid"*)
            printf '%s\n' "$SHA"
            exit 0 ;;
        esac ;;
      diff)
        if [ "$SCEN" = "park_baseline" ]; then
          cat <<'DIFF'
diff --git a/config/surface-manifest.yml b/config/surface-manifest.yml
index 1111111..2222222 100644
--- a/config/surface-manifest.yml
+++ b/config/surface-manifest.yml
@@ -1 +1 @@
-a: 1
+a: 2
DIFF
        else
          cat <<'DIFF'
diff --git a/tortoise/sdk.py b/tortoise/sdk.py
index 1111111..2222222 100644
--- a/tortoise/sdk.py
+++ b/tortoise/sdk.py
@@ -1 +1 @@
-x = 1
+x = 2
DIFF
        fi
        exit 0 ;;
      merge)
        case "$args" in
          *"--disable-auto"*)
            if [ -n "${DISARM_FLAG:-}" ]; then : > "$DISARM_FLAG"; fi
            exit 0 ;;
        esac
        exit 0 ;;
      comment)
        exit 0 ;;
    esac ;;
  api)
    case "$args" in
      *"/check-runs"*)
        case "$SCEN" in
          pass|park_baseline)
            printf '{"total_count":1,"check_runs":[{"id":101,"name":"surface-guard","status":"completed","conclusion":"success","app":{"slug":"github-actions"},"check_suite":{"id":10}}]}\n'
            exit 0 ;;
          hold_missing)
            printf '{"total_count":0,"check_runs":[]}\n'
            exit 0 ;;
          hold_cancelled)
            printf '{"total_count":1,"check_runs":[{"id":103,"name":"surface-guard","status":"completed","conclusion":"cancelled","app":{"slug":"github-actions"},"check_suite":{"id":10}}]}\n'
            exit 0 ;;
          hold_inflight)
            printf '{"total_count":1,"check_runs":[{"id":102,"name":"surface-guard","status":"in_progress","conclusion":null,"app":{"slug":"github-actions"},"check_suite":{"id":10}}]}\n'
            exit 0 ;;
        esac ;;
      *"/pulls/"*"/files"*)
        if [ "$SCEN" = "park_baseline" ]; then
          printf '[{"filename":"config/surface-manifest.yml","status":"modified"}]\n'
        else
          printf '[{"filename":"tortoise/sdk.py","status":"modified"}]\n'
        fi
        exit 0 ;;
    esac ;;
esac
exit 1
GH
chmod +x "$TMP/bin/gh"

# Use isolated HOME so surface_policy's cache never touches the user's real ~/.cache.
export HOME="$TMP/home"
export XDG_CACHE_HOME="$TMP/home/.cache"
mkdir -p "$HOME/.cache"

echo "=== T1: park-human.sh symlinked invocation, short-SHA reject, rollback ==="
ln -s "$PARK_HUMAN" "$TMP/sym/park-human.sh"
T1_SD="$TMP/t1-state"
mkdir -p "$T1_SD"
rc=0
PARK_HEAD="$SHA1" PARK_STATE_DIR="$T1_SD" /bin/bash "$TMP/sym/park-human.sh" 10 "owner hold" >/dev/null 2>&1 || rc=$?
eq "$rc" "0" "T1a: symlinked park-human.sh exits 0 on valid 40-hex SHA"
eq "$(cat "$T1_SD/parkreason-10" 2>/dev/null)" "owner hold" "T1a: parkreason-10 written"
eq "$(cat "$T1_SD/parkorigin-10" 2>/dev/null)" "$SHA1 human" "T1a: parkorigin-10 stamped '<sha> human'"
eq "$(cat "$T1_SD/parked-10" 2>/dev/null)" "$SHA1" "T1a: parked-10 written"
rc=0
PARK_HEAD="$SHA1" PARK_STATE_DIR="$T1_SD" /bin/bash "$TMP/sym/park-human.sh" 10 "updated owner hold" >/dev/null 2>&1 || rc=$?
eq "$rc" "0" "T1a-update: re-running park-human.sh at same head exits 0"
eq "$(cat "$T1_SD/parkreason-10" 2>/dev/null)" "updated owner hold" "T1a-update: parkreason-10 updated"
eq "$(cat "$T1_SD/parkorigin-10" 2>/dev/null)" "$SHA1 human" "T1a-update: parkorigin-10 remains '<sha> human'"
eq "$(cat "$T1_SD/parked-10" 2>/dev/null)" "$SHA1" "T1a-update: parked-10 remains '$SHA1'"

rc=0
PARK_HEAD="deadbeef" PARK_STATE_DIR="$T1_SD" /bin/bash "$TMP/sym/park-human.sh" 11 "bad sha" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "T1b: short SHA rejected (rc=$rc)" || bad "T1b: short SHA accepted"
[ ! -e "$T1_SD/parked-11" ] && ok "T1b: no parked-11 created on short SHA" || bad "T1b: parked-11 created"

mkdir -p "$T1_SD/parked-12"
rc=0
PARK_HEAD="$SHA1" PARK_STATE_DIR="$T1_SD" /bin/bash "$TMP/sym/park-human.sh" 12 "rollback test" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "T1c: directory at parked-12 fails non-zero (rc=$rc)" || bad "T1c: directory at parked-12 returned 0"
[ ! -e "$T1_SD/parkreason-12" ] && [ ! -e "$T1_SD/parkorigin-12" ] \
  && ok "T1c: parkreason-12 and parkorigin-12 rolled back cleanly" \
  || bad "T1c: leftover files after failed park write"

echo "=== T2: orch-loop.sh park_ctrl + structural/ordering invariants ==="
sed -n '/^park_ctrl() {/,/^}/p' "$ORCH" > "$TMP/park_ctrl.sh"
if /bin/bash -n "$TMP/park_ctrl.sh" 2>/dev/null && [ "$(tail -n 1 "$TMP/park_ctrl.sh")" = "}" ]; then
  ok "T2a: extracted park_ctrl() parses cleanly and ends in column-0 '}'"
else
  bad "T2a: extracted park_ctrl() syntax or trailing '}' failed"
fi

T2_O="$TMP/t2-O"
mkdir -p "$T2_O/state"
printf 'human freeze\n' > "$T2_O/state/parkreason-20"
printf '%s human\n' "$SHA1" > "$T2_O/state/parkorigin-20"
printf '%s\n' "$SHA1" > "$T2_O/state/parked-20"
rc=0
( O="$T2_O"; . "$TMP/park_ctrl.sh"; park_ctrl 20 "$SHA1" "machine overwrite" ) 2>"$TMP/t2.err" || rc=$?
eq "$rc" "0" "T2b: park_ctrl exits 0 when preserving human park"
eq "$(cat "$T2_O/state/parkreason-20" 2>/dev/null)" "human freeze" "T2b: human parkreason preserved"
eq "$(cat "$T2_O/state/parkorigin-20" 2>/dev/null)" "$SHA1 human" "T2b: human parkorigin preserved"

mkdir -p "$T2_O/state/parked-21"
rc=0
( O="$T2_O"; . "$TMP/park_ctrl.sh"; park_ctrl 21 "$SHA1" "rollback" ) 2>"$TMP/t2r.err" || rc=$?
[ "$rc" -ne 0 ] && ok "T2c: park_ctrl fails non-zero on dir at parked-21 (rc=$rc)" || bad "T2c: park_ctrl returned 0"
[ ! -s "$TMP/t2r.err" ] && ok "T2c: park_ctrl emits 0 bytes on stderr" || bad "T2c: stderr non-empty: $(cat "$TMP/t2r.err")"
[ ! -e "$T2_O/state/parkreason-21" ] && [ ! -e "$T2_O/state/parkorigin-21" ] \
  && ok "T2c: park_ctrl rolled back parkreason-21 and parkorigin-21" \
  || bad "T2c: park_ctrl left partial files"

# Fast-path precedes evaluate in sweep gate
ln_fp="$(grep -nF 'parkorigin-$PR" 2>/dev/null)" = "$HEAD_N human"' "$ORCH" | head -n 1 | cut -d: -f1)"
ln_ev="$(grep -nF 'evaluate --repo "$OR" --pr "$PR"' "$ORCH" | head -n 1 | cut -d: -f1)"
if [ -n "$ln_fp" ] && [ -n "$ln_ev" ] && [ "$ln_fp" -lt "$ln_ev" ]; then
  ok "T2d: orch-loop <head> human fast-path ($ln_fp) precedes evaluate ($ln_ev)"
else
  bad "T2d: fast-path/evaluate order wrong (fp=${ln_fp:-none} ev=${ln_ev:-none})"
fi

# [redfix] requires exact "$HEAD_N harness" — extract and drive the SHIPPED case block from orch-loop.sh
sed -n '/^          RF_WHY="/,/^          esac$/p' "$ORCH" > "$TMP/t2e_redfix.sh"
if [ -s "$TMP/t2e_redfix.sh" ] && /bin/bash -n "$TMP/t2e_redfix.sh" 2>/dev/null; then
  mkdir -p "$TMP/t2e-O/state"
  _t2e_run() {
    local pr="$1" orig_mode="$2" orig_val="$3"
    local log="$TMP/t2e-$pr.log"
    : > "$log"
    printf '%s\n' "$SHA1" > "$TMP/t2e-O/state/parked-$pr"
    printf 'rail refused 3 time(s)\n' > "$TMP/t2e-O/state/parkreason-$pr"
    if [ "$orig_mode" = "set" ]; then
      printf '%s\n' "$orig_val" > "$TMP/t2e-O/state/parkorigin-$pr"
    else
      rm -f "$TMP/t2e-O/state/parkorigin-$pr"
    fi
    ( O="$TMP/t2e-O"; PR="$pr"; HEAD_N="$SHA1"; LOG="$log"; . "$TMP/t2e_redfix.sh" ) >/dev/null 2>&1
  }
  _t2e_run 22 set "$SHA1 harness"
  [ ! -e "$TMP/t2e-O/state/parked-22" ] && [ ! -e "$TMP/t2e-O/state/parkorigin-22" ] && [ ! -e "$TMP/t2e-O/state/parkreason-22" ] \
    && grep -qF "lifted:" "$TMP/t2e-22.log" \
    && ok "T2e: shipped [redfix] lifts '<head> harness' park (clears all 3 files)" \
    || bad "T2e: shipped [redfix] did not lift '<head> harness' park"
  _t2e_run 23 set "$SHA1 human"
  [ -e "$TMP/t2e-O/state/parked-23" ] && [ -e "$TMP/t2e-O/state/parkorigin-23" ] && [ -e "$TMP/t2e-O/state/parkreason-23" ] \
    && grep -qF "NOT lifted:" "$TMP/t2e-23.log" \
    && ok "T2e: shipped [redfix] refuses '<head> human' park (preserves all 3 files)" \
    || bad "T2e: shipped [redfix] lifted '<head> human' park!"
  _t2e_run 24 absent ""
  [ -e "$TMP/t2e-O/state/parked-24" ] && [ -e "$TMP/t2e-O/state/parkreason-24" ] \
    && grep -qF "NOT lifted:" "$TMP/t2e-24.log" \
    && ok "T2e: shipped [redfix] refuses missing parkorigin (preserves parked & parkreason)" \
    || bad "T2e: shipped [redfix] lifted park with missing parkorigin!"
  _t2e_run 25 set "2222222222222222222222222222222222222222 harness"
  [ -e "$TMP/t2e-O/state/parked-25" ] && [ -e "$TMP/t2e-O/state/parkorigin-25" ] && [ -e "$TMP/t2e-O/state/parkreason-25" ] \
    && grep -qF "NOT lifted:" "$TMP/t2e-25.log" \
    && ok "T2e: shipped [redfix] refuses stale-head harness park (preserves all 3 files)" \
    || bad "T2e: shipped [redfix] lifted stale-head harness park!"
else
  bad "T2e: could not extract or parse shipped [redfix] parkorigin block from orch-loop.sh"
fi

# refresh_parked_counts wraps [parked-count:begin..end] with zero `local` vars inside markers,
# and runs post-sweep before cascade_main_probe outside [cascade:begin..end]
sed -n '/^ *# \[parked-count:begin\]/,/^ *# \[parked-count:end\]/p' "$ORCH" > "$TMP/pc.sh"
if grep -qE '^[[:space:]]*local[[:space:]]' "$TMP/pc.sh"; then
  bad "T2f: local variable found inside [parked-count:begin..end]"
else
  ok "T2f: zero local variables inside [parked-count:begin..end]"
fi
ln_rpc_def="$(grep -n '^  refresh_parked_counts() {' "$ORCH" | head -n 1 | cut -d: -f1)"
ln_rpc_call="$(grep -n '^    refresh_parked_counts$' "$ORCH" | head -n 1 | cut -d: -f1)"
ln_cmp="$(grep -n 'cascade_main_probe "\${OR:-}"' "$ORCH" | head -n 1 | cut -d: -f1)"
ln_cas="$(grep -n '# \[cascade:begin\]' "$ORCH" | head -n 1 | cut -d: -f1)"
if [ -n "$ln_rpc_def" ] && [ -n "$ln_rpc_call" ] && [ -n "$ln_cmp" ] && [ -n "$ln_cas" ] \
   && [ "$ln_rpc_call" -gt "$ln_rpc_def" ] && [ "$ln_rpc_call" -lt "$ln_cmp" ] && [ "$ln_cmp" -lt "$ln_cas" ]; then
  ok "T2g: refresh_parked_counts ($ln_rpc_call) runs before cascade_main_probe ($ln_cmp) outside [cascade:begin] ($ln_cas)"
else
  bad "T2g: refresh_parked_counts ordering wrong (def=${ln_rpc_def:-?} call=${ln_rpc_call:-?} cmp=${ln_cmp:-?} cas=${ln_cas:-?})"
fi

# HOLD_* disarm failure does not fall through; PARK_HUMAN_* safe-captures _da_rc and calls park-write --origin human
hold_blk="$(awk '/^        HOLD_\*\)/{f=1} f{print; if (/;;$/) exit}' "$ORCH")"
has "$hold_blk" 'if ! python3 "$_SP_PY" ensure-auto-disabled' "T2h: HOLD_* checks ensure-auto-disabled failure"
has "$hold_blk" 'continue' "T2h: HOLD_* does not fall through on disarm failure"
ph_blk="$(awk '/^        PARK_HUMAN_\*\)/{f=1} f{print; if (/;;$/) exit}' "$ORCH")"
has "$ph_blk" '|| _da_rc=$?' "T2i: PARK_HUMAN_* safe-captures _da_rc"
has "$ph_blk" '--origin human' "T2i: PARK_HUMAN_* writes human park"

# GREEN keeps the surface-policy gate.
green_blk="$(sed -n '/^      GREEN)$/,/^      PENDING:\*)$/p' "$ORCH" | sed '$d')"
has "$green_blk" 'if [ "${SURF_VERDICT:-}" != "PASS" ]; then' "T2j-green: GREEN arm checks SURF_VERDICT != PASS"

# [P2] #1: sweep gate initializes SURF_VERDICT="" and fails closed when _SP_PY is missing
sweep_blk="$(sed -n '/OPTION A+ SURFACE POLICY GATE (#4747)/,/is-active --repo/p' "$ORCH")"
has "$sweep_blk" 'SURF_VERDICT=""' "T2l: sweep gate initializes SURF_VERDICT empty (never PASS)"
has "$sweep_blk" 'SURFACE-POLICY-MISSING' "T2l: sweep gate logs SURFACE-POLICY-MISSING when _SP_PY absent"
has "$sweep_blk" 'continue' "T2l: sweep gate fails closed with continue when _SP_PY absent"

# A previously armed PENDING PR must be disarmed before it can be readied.
sed -n '/^      PENDING:\*)$/,/^      FAILED:\*)$/p' "$ORCH" | sed '$d' | sed '$s/ ;;$//' | sed '1d' > "$TMP/t2m_pending.sh"
: > "$TMP/t2m.spy"; : > "$TMP/t2m.log"
(
  PR=1770; OR="daniel-ospina/tortoise"; MERGE_AUTHORITY="gate"; V="PENDING:ci"; HEAD_N="$SHA1"
  SURF_VERDICT=PASS; _sp_active=0
  LOG="$TMP/t2m.log"; O="$TMP/t2-O"
  stg_lvl_start() { :; }
  disp() { :; }
  gh_bounded() {
    printf 'GH %s\n' "$*" >> "$TMP/t2m.spy"
    case " $* " in
      *" --json autoMergeRequest "*)
        if grep -q -- '--disable-auto$' "$TMP/t2m.spy"; then printf 'off\n'; else printf 'on\n'; fi ;;
    esac
    return 0
  }
  . <(sed -n '/^closure_disable_auto() {/,/^}/p' "$ORCH")
  . "$TMP/t2m_pending.sh"
) >/dev/null 2>&1
if grep -Eq -- ' --auto( |$)|enablePullRequestAutoMerge' "$TMP/t2m.spy"; then
  bad "T2m: PENDING armed an unattended merge"
else
  ok "T2m: PENDING never arms an unattended merge"
fi
if awk '/--disable-auto$/ {disabled=NR} /--json autoMergeRequest/ {observed=NR} /pr ready/ {ready=NR}
        END {exit !(disabled && observed > disabled && ready > observed)}' "$TMP/t2m.spy"; then
  ok "T2m: PENDING confirms auto-merge is disabled before readying the PR"
else
  bad "T2m: PENDING did not confirm cancellation before readying the PR"
fi

# [P2]/[P3] #4811 R3: matches-guard crash (rc=1) and 0-byte empty (rc=0, no token) fail closed in CI_RED loop
sed -n '/^        _redifs="\$IFS"; IFS=/,/^        set +f; IFS="\$_redifs"/p' "$ORCH" > "$TMP/t2n_cired.sh"
printf 'def broken(:\n' > "$TMP/broken_sp.py"
: > "$TMP/empty_sp.py"
if [ -s "$TMP/t2n_cired.sh" ] && /bin/bash -n "$TMP/t2n_cired.sh" 2>/dev/null; then
  t2n_out="$(
    _sp_active=1; _SP_PY="$TMP/broken_sp.py"; V="FAILED:docs-lint"; REVIEW_GATE="review-gate"; RERUN_RED="python-ci-gate"; REQ="docs-lint"; CI_RED=""
    name_in_list() { [ "$1" = "$2" ]; }
    . "$TMP/t2n_cired.sh"
    printf '%s' "$CI_RED"
  )"
  eq "$t2n_out" "" "T2n: broken surface_policy.py (rc=1) blocks docs-lint fixer in CI_RED loop"
  t2n_emp="$(
    _sp_active=1; _SP_PY="$TMP/empty_sp.py"; V="FAILED:docs-lint"; REVIEW_GATE="review-gate"; RERUN_RED="python-ci-gate"; REQ="docs-lint"; CI_RED=""
    name_in_list() { [ "$1" = "$2" ]; }
    . "$TMP/t2n_cired.sh"
    printf '%s' "$CI_RED"
  )"
  eq "$t2n_emp" "" "T2n: 0-byte surface_policy.py blocks docs-lint fixer in CI_RED loop"
else
  bad "T2n: could not extract or parse CI_RED matches-guard loop from orch-loop.sh"
fi

# [P3] #4811 R4: GREEN gate-authority arm refuses unpinned merge when HEAD_N is non-40-hex and _sp_active=1
sed -n '/^      GREEN)$/,/^      PENDING:\*)$/p' "$ORCH" | sed '$d' | sed '$s/ ;;$//' | sed '1d' > "$TMP/t2o_green.sh"
if [ -s "$TMP/t2o_green.sh" ] && /bin/bash -n "$TMP/t2o_green.sh" 2>/dev/null; then
  mkdir -p "$TMP/t2o-O/state"
  : > "$TMP/t2o.spy"; : > "$TMP/t2o.log"
  ( PR=1771; OR="daniel-ospina/tortoise"; MERGE_AUTHORITY="gate"; V="GREEN"; HEAD_N="deadbeef"
    _sp_active=1; SURF_VERDICT="PASS"; BASE_BR="main"; LOG="$TMP/t2o.log"; O="$TMP/t2o-O"
    stg_lvl_start() { :; }
    disp() { :; }
    closure_merge_scope() { printf 'nonclosing\n'; }
    gh_bounded() {
      printf 'GH %s\n' "$*" >> "$TMP/t2o.spy"
      case " $* " in
        *"baseRefName"*) printf 'main\n'; return 0 ;;
      esac
      return 0
    }
    . "$TMP/t2o_green.sh" ) >/dev/null 2>&1
  if grep -q 'pr merge' "$TMP/t2o.spy"; then
    bad "T2o: GREEN allowed unpinned gh pr merge for non-40-hex HEAD_N: $(tr '\n' ';' < "$TMP/t2o.spy")"
  else
    ok "T2o: GREEN blocks unpinned gh pr merge for non-40-hex HEAD_N when _sp_active=1"
  fi
  has "$(cat "$TMP/t2o.log")" "GREEN merge blocked: HEAD_N='deadbeef' is not a 40-hex SHA" "T2o: GREEN logs non-40-hex refusal"
else
  bad "T2o: could not extract or parse shipped GREEN arm from orch-loop.sh"
fi

echo "=== T3: pr-sickness.sh ps_decide + ps_review_decide + PS_DRY_RUN + HOLD_INFLIGHT + missing ==="
# Drive ps_decide AND ps_review_decide directly with PARK_HUMAN_BASELINE
T3_SD="$TMP/t3-dec"
rm -rf "$T3_SD" "$TMP/t3.spy" "$TMP/t3.dflag" "$TMP/t3.spawn"
mkdir -p "$T3_SD"
: > "$TMP/t3.spy"; : > "$TMP/t3.spawn"
out="$(
  PATH="$TMP/bin:$PATH" FAKE_SCENARIO=park_baseline FAKE_SHA="$SHA1" GH_SPY="$TMP/t3.spy" DISARM_FLAG="$TMP/t3.dflag" \
  PS_STATE_DIR="$T3_SD" PS_DRY_RUN=0 PS_GH="$TMP/bin/gh" PS_FIX="$TMP/fix" \
  PS_RECORD_DIR="$TMP/records" PS_REPO_PATH="$TMP/repo" AGENT_INFRA_PATH="$REPO_ROOT" \
  /bin/bash -c '
    . "$1"
    ps_held() { return 1; }
    ps_verdict() { printf "RED\tdocs-lint\t1\t2\t1\tdocs-lint\n"; }
    ps_spawn_fixer() { printf "SPAWN\n" >> "$2"; return 0; }
    ps_decide "daniel-ospina/tortoise" 77 "$3" "fix/test" 0
  ' _ "$PS_MOD" "$TMP/t3.spawn" "$SHA1" 2>&1
)"; rc=$?
[ "$rc" -ne 0 ] && ok "T3a: ps_decide refuses PARK_HUMAN_BASELINE (rc=$rc)" || bad "T3a: ps_decide allowed PARK_HUMAN_BASELINE"
[ ! -s "$TMP/t3.spawn" ] && ok "T3a: ps_decide spawned no fixer" || bad "T3a: ps_decide spawned fixer"
grep -q -- '--disable-auto' "$TMP/t3.spy" && ok "T3a: ps_decide called --disable-auto" || bad "T3a: no --disable-auto call"
eq "$(cat "$T3_SD/parkorigin-77" 2>/dev/null)" "$SHA1 human" "T3a: ps_decide wrote '<sha> human' park"

# ps_review_decide with PARK_HUMAN_BASELINE
T3_SR="$TMP/t3-rev"
rm -rf "$T3_SR" "$TMP/t3r.spy" "$TMP/t3r.dflag" "$TMP/t3r.spawn"
mkdir -p "$T3_SR"
: > "$TMP/t3r.spy"; : > "$TMP/t3r.spawn"
out="$(
  PATH="$TMP/bin:$PATH" FAKE_SCENARIO=park_baseline FAKE_SHA="$SHA1" GH_SPY="$TMP/t3r.spy" DISARM_FLAG="$TMP/t3r.dflag" \
  PS_STATE_DIR="$T3_SR" PS_DRY_RUN=0 PS_GH="$TMP/bin/gh" PS_FIX="$TMP/fix" \
  PS_RECORD_DIR="$TMP/records" PS_REPO_PATH="$TMP/repo" AGENT_INFRA_PATH="$REPO_ROOT" \
  /bin/bash -c '
    . "$1"
    ps_held() { return 1; }
    ps_record_for() { printf "not-clean\t%s\t2\tcomment:123\tfix\n" "$FAKE_SHA"; }
    ps_spawn_fixer() { printf "SPAWN\n" >> "$2"; return 0; }
    ps_review_decide "daniel-ospina/tortoise" 78 "$3" "fix/rev" 0
  ' _ "$PS_MOD" "$TMP/t3r.spawn" "$SHA1" 2>&1
)"; rc=$?
[ "$rc" -ne 0 ] && ok "T3b: ps_review_decide refuses PARK_HUMAN_BASELINE (rc=$rc)" || bad "T3b: ps_review_decide allowed"
[ ! -s "$TMP/t3r.spawn" ] && ok "T3b: ps_review_decide spawned no fixer" || bad "T3b: ps_review_decide spawned fixer"
grep -q -- '--disable-auto' "$TMP/t3r.spy" && ok "T3b: ps_review_decide called --disable-auto" || bad "T3b: no --disable-auto call"
eq "$(cat "$T3_SR/parkorigin-78" 2>/dev/null)" "$SHA1 human" "T3b: ps_review_decide wrote '<sha> human' park"

# PS_DRY_RUN=1 refuses, writes NO park, calls NO disarm
T3_SDY="$TMP/t3-dry"
rm -rf "$T3_SDY" "$TMP/t3d.spy" "$TMP/t3d.dflag"
mkdir -p "$T3_SDY"; : > "$TMP/t3d.spy"
out="$(
  PATH="$TMP/bin:$PATH" FAKE_SCENARIO=park_baseline FAKE_SHA="$SHA1" GH_SPY="$TMP/t3d.spy" DISARM_FLAG="$TMP/t3d.dflag" \
  PS_STATE_DIR="$T3_SDY" PS_DRY_RUN=1 AGENT_INFRA_PATH="$REPO_ROOT" \
  /bin/bash -c '. "$1"; ps_surface_gate "daniel-ospina/tortoise" 79 "$2" "docs-lint"' _ "$PS_MOD" "$SHA1" 2>&1
)"; rc=$?
[ "$rc" -ne 0 ] && ok "T3c: PS_DRY_RUN=1 refuses PARK_HUMAN_BASELINE" || bad "T3c: PS_DRY_RUN=1 allowed"
[ ! -e "$T3_SDY/parked-79" ] && ok "T3c: PS_DRY_RUN=1 wrote NO parked-79" || bad "T3c: PS_DRY_RUN=1 wrote parked-79"
if grep -q -- '--disable-auto' "$TMP/t3d.spy"; then
  bad "T3c: PS_DRY_RUN=1 wrongly called --disable-auto"
else
  ok "T3c: PS_DRY_RUN=1 called NO disarm"
fi

# HOLD_INFLIGHT blocks surface-guard fixer, allows docs-lint fixer
rc=0
PATH="$TMP/bin:$PATH" FAKE_SCENARIO=hold_inflight FAKE_SHA="$SHA1" PS_STATE_DIR="$T3_SDY" AGENT_INFRA_PATH="$REPO_ROOT" \
  /bin/bash -c '. "$1"; ps_surface_gate "daniel-ospina/tortoise" 80 "$2" "surface-guard"' _ "$PS_MOD" "$SHA1" >/dev/null 2>&1 || rc=$?
[ "$rc" -ne 0 ] && ok "T3d: HOLD_INFLIGHT blocks surface-guard fixer" || bad "T3d: HOLD_INFLIGHT allowed surface-guard fixer"

rc=0
PATH="$TMP/bin:$PATH" FAKE_SCENARIO=hold_inflight FAKE_SHA="$SHA1" PS_STATE_DIR="$T3_SDY" AGENT_INFRA_PATH="$REPO_ROOT" \
  /bin/bash -c '. "$1"; ps_surface_gate "daniel-ospina/tortoise" 80 "$2" "docs-lint"' _ "$PS_MOD" "$SHA1" >/dev/null 2>&1 || rc=$?
eq "$rc" "0" "T3d: HOLD_INFLIGHT allows unrelated docs-lint fixer"

# Missing surface_policy.py fails closed
cp "$PS_MOD" "$TMP/empty-ps/pr-sickness.sh"
rc=0
out="$(
  O="" AGENT_INFRA_PATH="" PS_STATE_DIR="$T3_SDY" \
  /bin/bash -c '. "$1"; ps_surface_gate "daniel-ospina/tortoise" 81 "$2" "docs-lint"' _ "$TMP/empty-ps/pr-sickness.sh" "$SHA1" 2>&1
)" || rc=$?
[ "$rc" -ne 0 ] && ok "T3e: missing surface_policy.py fails closed (rc=$rc)" || bad "T3e: missing surface_policy.py passed"
has "$out" "surface_policy.py missing" "T3e: refusal names missing surface_policy.py"

# [P3] #4811 R3: matches-guard crash (rc=1) under HOLD_INFLIGHT blocks docs-lint fixer fail-closed
mkdir -p "$TMP/t3f-stub"
cp "$PS_MOD" "$TMP/t3f-stub/pr-sickness.sh"
cat > "$TMP/t3f-stub/surface_policy.py" <<'PY'
import sys
if len(sys.argv) > 1 and sys.argv[1] == "evaluate":
    print("HOLD_INFLIGHT")
    sys.exit(0)
if len(sys.argv) > 1 and sys.argv[1] == "matches-guard":
    raise RuntimeError("simulated matches-guard crash")
sys.exit(1)
PY
rc=0
out="$(
  PS_STATE_DIR="$T3_SDY" \
  /bin/bash -c '. "$1"; ps_surface_gate "daniel-ospina/tortoise" 82 "$2" "docs-lint"' _ "$TMP/t3f-stub/pr-sickness.sh" "$SHA1" 2>&1
)" || rc=$?
[ "$rc" -ne 0 ] && ok "T3f: matches-guard crash (rc=1) blocks docs-lint fixer fail-closed (rc=$rc)" || bad "T3f: matches-guard crash allowed docs-lint fixer"
has "$out" "blocks guard fixer" "T3f: refusal names blocked guard fixer"

echo "=== T4: auto-rail.sh auto_rail_surface_gate ==="
sed -n '/^auto_rail_surface_gate() {/,/^}/p' "$AUTO_RAIL" > "$TMP/ar_gate.sh"
if /bin/bash -n "$TMP/ar_gate.sh" 2>/dev/null && [ "$(tail -n 1 "$TMP/ar_gate.sh")" = "}" ]; then
  ok "T4a: extracted auto_rail_surface_gate parses cleanly"
else
  bad "T4a: extracted auto_rail_surface_gate syntax failed"
fi

run_ar_gate() {
  local repo="$1" pr="$2" scen="$3" sd="$4"
  rm -rf "$sd"; mkdir -p "$sd"
  : > "$TMP/ar.spy"; rm -f "$TMP/ar.dflag"
  PATH="$TMP/bin:$PATH" FAKE_SCENARIO="$scen" FAKE_SHA="$SHA1" GH_SPY="$TMP/ar.spy" DISARM_FLAG="$TMP/ar.dflag" \
  PARK_STATE_DIR="$sd" \
  /bin/bash -c '
    _AR_HERE="$1"
    log_line() { printf "%s\n" "$*"; }
    . "$2"
    auto_rail_surface_gate "$3" "$4" "$5" "main"
  ' _ "$HERE" "$TMP/ar_gate.sh" "$repo" "$pr" "$SHA1"
}

run_ar_gate "daniel-ospina/tortoise" 90 pass "$TMP/t4-pass" >/dev/null 2>&1; rc=$?
eq "$rc" "0" "T4b: PASS -> rc=0"

run_ar_gate "daniel-ospina/tortoise" 91 park_baseline "$TMP/t4-park" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "T4c: PARK_HUMAN_BASELINE -> rc=$rc" || bad "T4c: PARK_HUMAN_BASELINE allowed"
eq "$(cat "$TMP/t4-park/parkorigin-91" 2>/dev/null)" "$SHA1 human" "T4c: PARK_HUMAN_BASELINE wrote '<sha> human' park"

run_ar_gate "daniel-ospina/tortoise" 92 hold_missing "$TMP/t4-hold" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "T4d: HOLD_MISSING_CHECK -> rc=$rc" || bad "T4d: HOLD_MISSING_CHECK allowed"
[ ! -e "$TMP/t4-hold/parked-92" ] && ok "T4d: HOLD_MISSING_CHECK wrote NO parked-92" || bad "T4d: HOLD_MISSING_CHECK wrongly parked-92"

out="$(run_ar_gate "daniel-ospina/tortoise" 95 hold_cancelled "$TMP/t4-cancelled" 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "T4d: cancelled guard blocks merge" || bad "T4d: cancelled guard allowed merge"
has "$out" "verdict=HOLD_MISSING_CHECK" "T4d: cancelled guard waits for a result"
[ ! -e "$TMP/t4-cancelled/parked-95" ] && ok "T4d: cancelled guard wrote no human park" || bad "T4d: cancelled guard wrote a human park"

run_ar_gate "daniel-ospina/agent-infra" 93 hold_missing "$TMP/t4-inact" >/dev/null 2>&1; rc=$?
eq "$rc" "0" "T4e: inactive repo daniel-ospina/agent-infra -> rc=0"

# [P2] #4811 R3: corrupted (rc=1) and 0-byte empty (rc=0, no token) surface_policy.py fail closed for active & inactive repos
mkdir -p "$TMP/t4-broken" "$TMP/t4-empty"
printf 'def broken(:\n' > "$TMP/t4-broken/surface_policy.py"
: > "$TMP/t4-empty/surface_policy.py"
for _t4_dir in "$TMP/t4-broken" "$TMP/t4-empty"; do
  _t4_lbl="$(basename "$_t4_dir")"
  for _t4_repo in "daniel-ospina/tortoise" "daniel-ospina/agent-infra"; do
    rc=0
    /bin/bash -c '
      _AR_HERE="$1"
      log_line() { printf "%s\n" "$*"; }
      . "$2"
      auto_rail_surface_gate "$3" 94 "$4" "main"
    ' _ "$_t4_dir" "$TMP/ar_gate.sh" "$_t4_repo" "$SHA1" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] && ok "T4f ($_t4_lbl, $_t4_repo): fails closed (rc=$rc)" || bad "T4f ($_t4_lbl, $_t4_repo): failed open (rc=0)"
  done
done

echo "=== T5: merge-one.sh park() (both delegated & inline fallback) + direct merge block ==="
sed -n '/^park() {/,/^}/p' "$MERGE_ONE" > "$TMP/m1_park.sh"
if /bin/bash -n "$TMP/m1_park.sh" 2>/dev/null && [ "$(tail -n 1 "$TMP/m1_park.sh")" = "}" ]; then
  ok "T5a: extracted merge-one.sh::park() parses cleanly"
else
  bad "T5a: extracted merge-one.sh::park() syntax failed"
fi

# Delegated mode (surface_policy.py found via O)
T5_O1="$TMP/t5-del"
mkdir -p "$T5_O1/state"
cp "$SP_PY" "$T5_O1/surface_policy.py"
printf 'human freeze\n' > "$T5_O1/state/parkreason-50"
printf '%s human\n' "$SHA1" > "$T5_O1/state/parkorigin-50"
printf '%s\n' "$SHA1" > "$T5_O1/state/parked-50"
( O="$T5_O1"; _M1_MOD="$T5_O1"; PR=50; HEAD="$SHA1"; L="$T5_O1/log"; . "$TMP/m1_park.sh"; park "machine msg" )
eq "$(cat "$T5_O1/state/parkreason-50")" "human freeze" "T5b: delegated park() preserves human reason"
eq "$(cat "$T5_O1/state/parkorigin-50")" "$SHA1 human" "T5b: delegated park() preserves human origin"

# Inline fallback mode (no surface_policy.py anywhere)
mkdir -p "$TMP/t5-fb-dir/state" "$TMP/t5-empty"
cp "$TMP/m1_park.sh" "$TMP/t5-empty/park.sh"
printf 'human freeze fb\n' > "$TMP/t5-fb-dir/state/parkreason-51"
printf '%s human\n' "$SHA1" > "$TMP/t5-fb-dir/state/parkorigin-51"
printf '%s\n' "$SHA1" > "$TMP/t5-fb-dir/state/parked-51"
( O="$TMP/t5-fb-dir"; _M1_MOD="$TMP/t5-empty"; PR=51; HEAD="$SHA1"; L="$TMP/t5-fb-dir/log"; . "$TMP/t5-empty/park.sh"; park "machine fb" )
eq "$(cat "$TMP/t5-fb-dir/state/parkreason-51")" "human freeze fb" "T5c: inline fallback park() preserves human reason"
eq "$(cat "$TMP/t5-fb-dir/state/parkorigin-51")" "$SHA1 human" "T5c: inline fallback park() preserves human origin"

# Direct merge block structural invariants
m1_blk="$(sed -n '/_m1_sp=""/,/match-head-commit/p' "$MERGE_ONE")"
has "$m1_blk" 'evaluate --require-pass --repo "$OR" --pr "$PR" --head-sha "$HEAD" --expected-base-ref "$_m1_base_br"' "T5d: direct merge calls evaluate --require-pass with head & base"
has "$m1_blk" 'if [ -z "${_m1_lb:-}" ] || [ "$_m1_lb" != "$_m1_base_br" ]; then' "T5d: direct merge re-verifies live baseRefName"
has "$m1_blk" '--match-head-commit "$HEAD"' "T5d: direct merge pins --match-head-commit"
has "$m1_blk" 'PARK_HUMAN_*)' "T5d: direct merge only calls park-write --origin human inside PARK_HUMAN_* arm"
no "$(awk '/PARK_HUMAN_\*\)/{skip=1} /;;/{if(skip){skip=0; next}} !skip{print}' <<<"$m1_blk")" '--origin human' "T5d: no park-write --origin human outside PARK_HUMAN_* arm"

# [P2] #4811 R3: corrupted (rc=1) and 0-byte empty (rc=0) surface_policy.py abort direct merge with exit 4 (zero gh pr merge)
sed -n '/^    if \[ "\$gate_verdict" != "PR_MERGED" \]; then$/,/^    if \[ "\$gate_verdict" = "PR_MERGED" \]; then$/p' "$MERGE_ONE" | sed '$d' > "$TMP/t5e_guard.sh"
cat >> "$TMP/t5e_guard.sh" <<'TAIL'
    gh pr merge "$PR" --repo "$OR" --squash --match-head-commit "$HEAD"
TAIL
if [ -s "$TMP/t5e_guard.sh" ] && /bin/bash -n "$TMP/t5e_guard.sh" 2>/dev/null; then
  for _t5_dir in "$TMP/t4-broken" "$TMP/t4-empty"; do
    _t5_lbl="$(basename "$_t5_dir")"
    : > "$TMP/t5e.spy"; : > "$TMP/t5e.log"
    rc=0
    ( gate_verdict="SUCCESS"; O="$_t5_dir"; _M1_MOD="$_t5_dir"; OR="daniel-ospina/agent-infra"; PR=52; HEAD="$SHA1"; L="$TMP/t5e"
      gh() { printf 'GH %s\n' "$*" >> "$TMP/t5e.spy"; return 0; }
      . "$TMP/t5e_guard.sh" ) >/dev/null 2>&1 || rc=$?
    eq "$rc" "4" "T5e ($_t5_lbl, inactive repo): direct merge aborts with exit 4"
    if grep -q 'pr merge' "$TMP/t5e.spy"; then
      bad "T5e ($_t5_lbl): called gh pr merge despite broken surface_policy.py"
    else
      ok "T5e ($_t5_lbl): ZERO gh pr merge calls"
    fi
  done
else
  bad "T5e: could not extract or parse merge-one.sh direct merge guard"
fi

echo "=== T6: scripts/admin-merge.sh Option A+ gate via symlinked path ==="
ln -s "$ADMIN_MERGE" "$TMP/sym/admin-merge.sh"
awk '/# ── OPTION A\+ SURFACE POLICY GATE \(#4747\)/{f=1} f{print; if (/^  # shellcheck disable=SC2086$/ && NR>1) exit}' "$ADMIN_MERGE" > "$TMP/am_gate_raw.sh"
sed -e 's/^  local /  /' -e '$d' "$TMP/am_gate_raw.sh" > "$TMP/am_gate.sh"
# Include the real comment + merge line markers right after the gate so we verify spy sees ZERO pr comment / pr merge
cat >> "$TMP/am_gate.sh" <<'TAIL'
  $GH pr comment "$PR" --repo "$RAIL_REPO" --body-file "$TMP_EV" >/dev/null || exit 1
  $GH pr merge "$PR" --admin --match-head-commit "$head" --repo "$RAIL_REPO" >/dev/null || exit 1
TAIL
echo "evidence" > "$TMP/ev.md"

# Pass $0 = symlink path via `bash -c 'body' "$symlink"` so realpath($0) is tested end-to-end.
run_am_gate_sym() {
  local pr="$1" scen="$2" sd="$3"
  rm -rf "$sd"; mkdir -p "$sd"
  : > "$TMP/am.spy"; rm -f "$TMP/am.dflag"
  PATH="$TMP/bin:$PATH" FAKE_SCENARIO="$scen" FAKE_SHA="$SHA1" GH_SPY="$TMP/am.spy" DISARM_FLAG="$TMP/am.dflag" \
  PARK_STATE_DIR="$sd" \
  /bin/bash -c '
    GH="$1"; PYTHON_BIN=python3; RAIL_REPO="daniel-ospina/tortoise"; PR="$2"; head="$3"; base_ref="main"; TMP_EV="$4"
    say_err() { printf "%s\n" "$*" >&2; }
    . "$5"
  ' "$TMP/sym/admin-merge.sh" "$TMP/bin/gh" "$pr" "$SHA1" "$TMP/ev.md" "$TMP/am_gate.sh"
}

run_am_gate_sym 60 park_baseline "$TMP/t6-park" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "T6a: admin-merge (symlinked) refuses PARK_HUMAN_BASELINE (rc=$rc)" || bad "T6a: admin-merge allowed PARK_HUMAN_BASELINE"
if grep -qE 'pr (comment|merge) 60 --admin|pr comment 60' "$TMP/am.spy"; then
  bad "T6a: admin-merge called pr comment or pr merge on PARK_HUMAN_BASELINE: $(tr '\n' ';' < "$TMP/am.spy")"
else
  ok "T6a: ZERO pr comment and ZERO pr merge calls on PARK_HUMAN_BASELINE"
fi
eq "$(cat "$TMP/t6-park/parkorigin-60" 2>/dev/null)" "$SHA1 human" "T6a: PARK_STATE_DIR wrote '<sha> human' park"

run_am_gate_sym 61 hold_missing "$TMP/t6-hold" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "T6b: admin-merge (symlinked) refuses HOLD_MISSING_CHECK (rc=$rc)" || bad "T6b: admin-merge allowed HOLD_MISSING_CHECK"
if grep -qE 'pr (comment|merge) 61 --admin|pr comment 61' "$TMP/am.spy"; then
  bad "T6b: admin-merge called pr comment or pr merge on HOLD_MISSING_CHECK"
else
  ok "T6b: ZERO pr comment and ZERO pr merge calls on HOLD_MISSING_CHECK"
fi
[ ! -e "$TMP/t6-hold/parked-61" ] && ok "T6b: HOLD_MISSING_CHECK wrote NO parked-61" || bad "T6b: HOLD_MISSING_CHECK wrongly parked-61"

run_am_gate_sym 62 pass "$TMP/t6-pass" >/dev/null 2>&1; rc=$?
eq "$rc" "0" "T6c: admin-merge (symlinked) passes gate on PASS (positive control)"
grep -q 'pr comment 62' "$TMP/am.spy" && grep -q 'pr merge 62 --admin' "$TMP/am.spy" \
  && ok "T6c: PASS reaches pr comment and pr merge" \
  || bad "T6c: PASS did not reach pr comment and pr merge: $(tr '\n' ';' < "$TMP/am.spy")"

# [P2] #4811 R3: corrupted (rc=1) and 0-byte empty (rc=0) surface_policy.py refuse fail-closed in admin-merge.sh
for _t6_kind in broken empty; do
  mkdir -p "$TMP/t6-$_t6_kind/orchestrator-harness"
  if [ "$_t6_kind" = "broken" ]; then
    printf 'def broken(:\n' > "$TMP/t6-$_t6_kind/orchestrator-harness/surface_policy.py"
  else
    : > "$TMP/t6-$_t6_kind/orchestrator-harness/surface_policy.py"
  fi
  : > "$TMP/t6-$_t6_kind/fake-admin-merge.sh"
  for _t6_repo in "daniel-ospina/tortoise" "daniel-ospina/agent-infra"; do
    : > "$TMP/am_d.spy"
    rc=0
    PATH="$TMP/bin:$PATH" FAKE_SCENARIO=pass FAKE_SHA="$SHA1" GH_SPY="$TMP/am_d.spy" \
      /bin/bash -c '
        GH="$1"; RAIL_REPO="$2"; PR=63; head="$3"; base_ref="main"; TMP_EV="$4"
        say_err() { printf "%s\n" "$*" >&2; }
        . "$5"
      ' "$TMP/t6-$_t6_kind/fake-admin-merge.sh" "$TMP/bin/gh" "$_t6_repo" "$SHA1" "$TMP/ev.md" "$TMP/am_gate.sh" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] && ok "T6d ($_t6_kind, $_t6_repo): admin-merge fails closed (rc=$rc)" || bad "T6d ($_t6_kind, $_t6_repo): admin-merge failed open"
    if grep -qE 'pr (comment|merge)' "$TMP/am_d.spy"; then
      bad "T6d ($_t6_kind, $_t6_repo): called pr comment or pr merge"
    else
      ok "T6d ($_t6_kind, $_t6_repo): ZERO pr comment and ZERO pr merge calls"
    fi
  done
done

printf '\n================ RESULT: %d passed, %d failed ================\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
