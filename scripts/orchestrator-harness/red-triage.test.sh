#!/usr/bin/env bash
# Exercise the process boundary, including real Git objects, signatures and the spend ledger.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gate="$here/red-triage.py"
governor="$here/spend-governor.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp" PI_CODING_AGENT_DIR="$tmp/agent" GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE TASK_DISPATCH_CLASS
git init -q "$tmp/repo"
cd "$tmp/repo"
git config user.name Fixture
git config user.email fixture@example.invalid
manifest=scripts/orchestrator-harness/canonical-paths.tsv
mkdir -p scripts/orchestrator-harness docs
cp "$here/canonical-paths.tsv" "$manifest"
printf 'contract\tapi/a contract.json\n' >> "$manifest"
printf 'base\n' > docs/ONTOLOGY.md
printf '%s\n' --- 'canonical: true' --- old > 'marked file'
printf 'one\ntwo\nthree\nfour\n' > comment.py
printf 'fixture\n' > "$tmp/message"
snapshot() {
  if [ "$#" -gt 0 ]; then git add -- "$@" || return; fi
  git commit -q -F "$tmp/message" || return
  git rev-parse HEAD
}
base=$(snapshot "$manifest" docs/ONTOLOGY.md 'marked file' comment.py)
count=0
: > "$tmp/expected"
: > "$HOME/launched"
launch=(-- bash -c 'printf "LAUNCH:%s\n" "${TASK_DISPATCH_CLASS:-<unset>}" >> "$HOME/launched"; exit "${1:-0}"' dispatcher)
expect() {
  local name=$1 status=$2 token=$3 rc=0 out
  shift 3
  out=$(python3 -I "$gate" "$@" 2>&1) || rc=$?
  if ! cmp "$tmp/expected" "$HOME/launched"; then
    printf 'FAIL %s unexpected dispatcher calls\n' "$name" >&2
    exit 1
  fi
  if [ "$rc" -ne "$status" ] || [[ "$out" != *"$token"* ]]; then
    printf 'FAIL %s expected %s %s, got %s %s\n' "$name" "$status" "$token" "$rc" "$out" >&2
    exit 1
  fi
  count=$((count + 1))
}
identity=(--repo acme/example --pr 17)
permission() {
  local name=$1 status=$2 token=$3
  shift 3
  expect "$name" "$status" "$token" gate "${identity[@]}" --base "$base" --head "$head" "$@"
}

printf '%s\n' --- 'canonical: false' --- 'canonical: true' > docs/ordinary.md
printf 'canonical: true\n' > docs/ONTOLOGY-CHANGELOG.md
for file in one two; do
  printf '%s\n' "--- a/$file" "+++ b/$file" '@@ -1 +1 @@' '-title: old' '+title: new'
done > ordinary.patch
printf '# canonical: true\n' >> comment.py
printf 'ok\n' > $'newline\nname'
head=$(snapshot docs/ordinary.md docs/ONTOLOGY-CHANGELOG.md ordinary.patch comment.py $'newline\nname')
ordinary=$head
permission ordinary 0 non-canonical
expect bad-ref 2 error gate "${identity[@]}" --base "$base" --head 0000000000000000000000000000000000000000
expect abbreviated 2 'full commit' gate "${identity[@]}" --base "$base" --head "${head:0:12}"

printf 'revised freely\n' > docs/ONTOLOGY.md
head=$(snapshot docs/ONTOLOGY.md)
canonical=$head
permission ontology 4 owner-approval
cd scripts
# Reproduce the empty relative diff, then pass the same setting to the gate's Git children.
git -c diff.relative=true diff --quiet "$base" "$head" --
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=diff.relative GIT_CONFIG_VALUE_0=true permission relative 4 docs/ONTOLOGY.md
cd ..
ssh-keygen -q -t ed25519 -N '' -f "$tmp/key"
printf 'owner %s\n' "$(cat "$tmp/key.pub")" > "$tmp/signers"
printf 'canonical-approval-v1 acme/example 17 %s %s\n' "$base" "$head" > "$tmp/marker"
approval=(--signers "$tmp/signers" --signature "$tmp/marker.sig")
cp "$tmp/marker" "$tmp/marker.sig"
permission unsigned 4 owner-approval "${approval[@]}"
rm "$tmp/marker.sig"
ssh-keygen -q -Y sign -n canonical-paths -f "$tmp/key" "$tmp/marker"
permission approved 0 owner-approved "${approval[@]}"
printf 'other %s\n' "$(cat "$tmp/key.pub")" > "$tmp/other"
permission wrong-owner 4 owner-approval --signers "$tmp/other" --signature "$tmp/marker.sig"
expect wrong-pr 4 owner-approval gate --repo acme/example --pr 18 --base "$base" --head "$head" "${approval[@]}"
expect wrong-repo 4 owner-approval gate --repo acme/else --pr 17 --base "$base" --head "$head" "${approval[@]}"
expect wrong-base 4 owner-approval gate "${identity[@]}" --base "$ordinary" --head "$head" "${approval[@]}"

git init -q --object-format=sha256 "$tmp/sha256"
cd "$tmp/sha256"
git config user.name Fixture
git config user.email fixture@example.invalid
mkdir -p scripts/orchestrator-harness docs
cp "$here/canonical-paths.tsv" "$manifest"
base256=$(snapshot "$manifest")
printf 'changed\n' > docs/ONTOLOGY.md
head256=$(snapshot docs/ONTOLOGY.md)
signed256() {
  local name=$1 status=$2 token=$3 from=$4 to=$5
  printf 'canonical-approval-v1 acme/example 17 %s %s\n' "$from" "$to" > "$tmp/$name"
  ssh-keygen -q -Y sign -n canonical-paths -f "$tmp/key" "$tmp/$name"
  expect "$name" "$status" "$token" gate "${identity[@]}" --base "$from" --head "$to" \
    --signers "$tmp/signers" --signature "$tmp/$name.sig"
}
signed256 full-sha256 0 owner-approved "$base256" "$head256"
signed256 short-base 2 'full commit' "${base256:0:40}" "$head256"
signed256 short-head 2 'full commit' "$base256" "${head256:0:40}"
cd "$tmp/repo"
git mv docs/ONTOLOGY.md moved.md
head=$(snapshot)
permission stale-rename 4 owner-approval "${approval[@]}"

base=$head
printf 'plain\n' > 'marked file'
head=$(snapshot 'marked file')
permission stripped-marker 4 owner-approval
base=$head
printf '\357\273\277---\r\ncanonical: true  # policy\r\n---\r\n' > note
head=$(snapshot note)
permission marked 4 owner-approval
base=$head
git rm -q note
head=$(snapshot)
permission deleted-marker 4 owner-approval
for style in cr-only commented compact yaml-end; do
  base=$head
  if [ "$style" = cr-only ]; then
    printf '%s\r' --- 'canonical: true' --- body > note
  elif [ "$style" = commented ]; then
    printf '%s\n' '--- # policy' 'canonical: true' '--- # body' body > note
  elif [ "$style" = compact ]; then
    printf '%s\n' '---#canonical: true' --- body > note
  else
    printf '%s\n' --- 'canonical: true' ... body > note
  fi
  head=$(snapshot note)
  permission "$style-add" 4 owner-approval
  expect "$style-triage" 4 owner-approval triage "${identity[@]}" --base "$base" --head "$head" \
    --rerun-head "$head" --rerun consistent --assertion behavior --mutant killed "${launch[@]}"
  base=$head
  printf 'body\n' > note
  head=$(snapshot note)
  permission "$style-strip" 4 owner-approval
done
for path in docs/architecture/STORAGE-ARCHITECTURE.md config/surface-manifest.yml \
  docs/product/canonical-mcp-tools.md docs/product/mcp-sdk-surface.md \
  mcp-servers/orchestrator/server.py mcp-servers/seo-intelligence/server.ts \
  docs/ops/session-lifecycle-contract.md docs/ops/self-healing-contract.md \
  scripts/orchestrator-harness/red-triage.py \
  scripts/skill-visibility-baseline.tsv scripts/frontmatter-fixtures.mjs 'api/a contract.json'; do
  base=$head
  mkdir -p "$(dirname "$path")"
  printf 'new\n' > "$path"
  head=$(snapshot "$path")
  permission "$path" 4 owner-approval
done
path=docs/ops/session-lifecycle-contract.md
base=$head
rm "$path"
ln -s ../ordinary.md "$path"
head=$(snapshot "$path")
permission regular-to-symlink 4 "$path"
base=$head
rm "$path"
printf 'new\n' > "$path"
head=$(snapshot "$path")
permission symlink-to-regular 4 "$path"
base=$head
printf 'contract\tnew\n' > "$manifest"
head=$(snapshot "$manifest")
permission policy-edit 4 owner-approval
expect broken-policy 2 error gate "${identity[@]}" --base "$head" --head "$head"
for byte in 000 001 034 037 177; do
  cp "$here/canonical-paths.tsv" "$manifest"
  printf 'contract\tbad%b\n' "\\0$byte" >> "$manifest"
  broken=$(snapshot "$manifest")
  expect "control-$byte" 2 'invalid canonical path' gate "${identity[@]}" --base "$broken" --head "$broken"
done

base=$(git rev-list --max-parents=0 HEAD)
git checkout -qb upstream "$base"
git mv comment.py api.py
printf 'contract\tapi.py\n' >> "$manifest"
renamed=$(snapshot "$manifest")
expect upstream-rename 4 owner-approval gate "${identity[@]}" --base "$renamed" --head "$ordinary"
git checkout -qb marked-upstream "$base"
printf '%s\n' --- 'canonical: true' --- one two three four > comment.py
upstream=$(snapshot comment.py)
expect newly-protected 4 owner-approval gate "${identity[@]}" --base "$upstream" --head "$ordinary"
printf 'different change\n' >> comment.py
conflict=$(snapshot comment.py)
expect merge-conflict 2 error gate "${identity[@]}" --base "$conflict" --head "$ordinary"
printf '%s\n' --- 'canonical: true' 'canonical: false' --- > duplicate.md
head=$(snapshot duplicate.md)
permission ambiguous 2 'duplicate canonical'
printf '%s\n' --- 'canonical: maybe' --- > duplicate.md
head=$(snapshot duplicate.md)
permission malformed 2 'must be a boolean'
printf '%s\n' --- 'canonical: true' > duplicate.md
head=$(snapshot duplicate.md)
permission truncated 2 unterminated
printf '%s\n' '--- # policy' 'canonical: true' > duplicate.md
head=$(snapshot duplicate.md)
permission truncated-comment 2 unterminated
printf 'corrected\n' > duplicate.md
fixed=$(snapshot duplicate.md)
expect repair 4 owner-approval gate "${identity[@]}" --base "$head" --head "$fixed"
printf 'canonical-approval-v1 acme/example 17 %s %s\n' "$head" "$fixed" > "$tmp/repair"
ssh-keygen -q -Y sign -n canonical-paths -f "$tmp/key" "$tmp/repair"
expect signed-repair 0 owner-approved gate "${identity[@]}" --base "$head" --head "$fixed" \
  --signers "$tmp/signers" --signature "$tmp/repair.sig"
git rm -q "$manifest"
missing=$(snapshot)
expect missing-manifest 2 error gate "${identity[@]}" --base "$missing" --head "$ordinary"
head=$ordinary
triage() {
  local name=$1 status=$2 token=$3
  shift 3
  expect "$name" "$status" "$token" triage "${identity[@]}" --base "$base" --head "$head" "$@"
}
same=(--rerun-head "$ordinary" --rerun consistent)
behavior=("${same[@]}" --assertion behavior)
product=("${behavior[@]}" --mutant killed)
triage stale 2 error --rerun-head "$canonical" --rerun consistent --assertion behavior --mutant killed "${launch[@]}"
expect triage-rename 4 owner-approval triage "${identity[@]}" --base "$renamed" --head "$ordinary" "${product[@]}" "${launch[@]}"
triage unknown 2 error "${behavior[@]}" --mutant unknown "${launch[@]}"
triage missing 2 error "${behavior[@]}" "${launch[@]}"
triage missing-assertion 2 'missing assertion' "${same[@]}" --mutant killed "${launch[@]}"
triage contradictory 2 repeated "${behavior[@]}" --mutant survived --mutant killed "${launch[@]}"
triage flake 3 quarantine --rerun-head "$head" --rerun inconsistent --assertion shape "${launch[@]}"
for kind in shape text line format prose; do
  triage "$kind" 3 delete-change-detector "${same[@]}" --assertion "$kind" --test-kind incidental "${launch[@]}"
done
triage vacuous 3 delete-vacuous-test "${behavior[@]}" --mutant survived --test-kind incidental "${launch[@]}"
preserve() {
  local name=$1
  shift
  triage "$name-shape" 3 preserve-test "${same[@]}" --assertion shape "$@" "${launch[@]}"
  triage "$name-text" 3 preserve-test "${same[@]}" --assertion text "$@" "${launch[@]}"
  triage "$name-survived" 3 preserve-test "${behavior[@]}" --mutant survived "$@" "${launch[@]}"
}
preserve product --test-kind product
preserve anchor --test-kind anchor
preserve unclassified
head=$canonical
triage canonical 4 owner-approval --rerun-head "$head" --rerun consistent --assertion behavior --mutant survived "${launch[@]}"
triage order 3 delete-change-detector --rerun-head "$head" --rerun consistent --assertion line --test-kind incidental "${launch[@]}"
head=$ordinary
triage dry 0 product-defect "${product[@]}"
test ! -e "$PI_CODING_AGENT_DIR"

bad_governor() {
  local gate="$tmp/red-triage.py" allowance
  cp "$here/red-triage.py" "$gate"
  : > "$tmp/spend-governor.sh"
  triage silent 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  allowance=$(PI_CODING_AGENT_DIR="$tmp/sample" bash "$governor" decide --class remediation --pr 17)
  printf '%s\n' 'cat "$HOME/decision"' > "$tmp/spend-governor.sh"
  printf '%s\n' 'allowed pr=17 class=remediation' > "$tmp/decision"
  triage incomplete 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  printf '%s\n' "${allowance/pr=17/pr=18}" > "$tmp/decision"
  triage misattributed 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  printf '%s\n' "${allowance/class=remediation/class=product}" > "$tmp/decision"
  triage wrong-class 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  printf '%s\n' "${allowance/allowed/denied}" > "$tmp/decision"
  triage false-success 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  printf '%s\n' "${allowance/attempts=0/attempts=1}" > "$tmp/decision"
  triage empty-attempts 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  printf '%s\n' "${allowance/no-spend-yet/under-budget}" > "$tmp/decision"
  triage inconsistent-budget 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  printf '%s\n' "$allowance" "$allowance" > "$tmp/decision"
  triage multiple 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  PI_CODING_AGENT_DIR="$tmp/sample" bash "$governor" settle --pr 16 --class product \
    --dispatch-id funded --outcome landed --tokens 50000000 --quiet
  allowance=$(PI_CODING_AGENT_DIR="$tmp/sample" bash "$governor" decide --class remediation --pr 17)
  printf '%s\n' "${allowance/attempts=1/attempts=3}" > "$tmp/decision"
  triage exhausted 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  printf '%s\n' "${allowance/remaining=10000000/remaining=9000000}" > "$tmp/decision"
  triage wrong-balance 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  printf '%s\n' "${allowance/product=50000000/product=10000000}" > "$tmp/decision"
  triage wrong-ceiling 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
  allowance=${allowance/remaining=10000000/remaining=2000000}
  printf '%s\n' "${allowance/remediation=0/remediation=8000000}" > "$tmp/decision"
  triage below-estimate 2 'invalid governor allowance' "${product[@]}" "${launch[@]}"
}
bad_governor

ledger="$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
printf 'LAUNCH:remediation\n' >> "$tmp/expected"
triage dispatch 0 no-spend-yet "${product[@]}" "${launch[@]}"
jq -se 'length == 1 and (.[0] | .event == "spend-governor" and .pr == "17" and
        .class == "remediation" and .verdict == "allowed")' "$ledger" >/dev/null
bash "$governor" settle --pr 16 --class product --dispatch-id other --outcome landed --tokens 50000000 --quiet
printf 'LAUNCH:remediation\n' >> "$tmp/expected"
triage dispatcher-failure 37 under-budget "${product[@]}" "${launch[@]}" 37
printf 'LAUNCH:remediation\n' >> "$tmp/expected"
triage third 0 under-budget "${product[@]}" "${launch[@]}"
triage capped 4 pr-attempt-cap "${product[@]}" "${launch[@]}"
identity=(--repo acme/example --pr 18)
bash "$governor" settle --pr 17 --class remediation --dispatch-id fixture --outcome failed --transcript "$tmp/missing" --quiet
triage held 3 unmeasured-spend "${product[@]}" "${launch[@]}"
printf 'unreadable\n' >> "$ledger"
triage denied 4 ledger-unreadable "${product[@]}" "${launch[@]}"
printf 'PASS %s cases (Bash %s)\n' "$count" "$BASH_VERSION"
