#!/usr/bin/env bash
# Exercise the process boundary, including real Git objects, signatures and the spend ledger.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
gate="$here/red-triage.py"
governor="$here/spend-governor.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp" PI_CODING_AGENT_DIR="$tmp/agent" GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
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
expect() {
  local name=$1 status=$2 token=$3 rc=0 out
  shift 3
  out=$(python3 -I "$gate" "$@" 2>&1) || rc=$?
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
printf '# canonical: true\n' >> comment.py
printf 'ok\n' > $'newline\nname'
head=$(snapshot docs/ordinary.md docs/ONTOLOGY-CHANGELOG.md comment.py $'newline\nname')
ordinary=$head
permission ordinary 0 non-canonical
expect bad-ref 2 error gate "${identity[@]}" --base "$base" --head 0000000000000000000000000000000000000000
expect abbreviated 2 'full commit' gate "${identity[@]}" --base "$base" --head "${head:0:12}"

printf 'revised freely\n' > docs/ONTOLOGY.md
head=$(snapshot docs/ONTOLOGY.md)
canonical=$head
permission ontology 4 owner-approval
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
for path in docs/architecture/STORAGE-ARCHITECTURE.md config/surface-manifest.yml \
  docs/product/canonical-mcp-tools.md docs/product/mcp-sdk-surface.md \
  mcp-servers/orchestrator/server.py mcp-servers/seo-intelligence/server.ts \
  scripts/orchestrator-harness/red-triage.py \
  scripts/skill-visibility-baseline.tsv scripts/frontmatter-fixtures.mjs 'api/a contract.json'; do
  base=$head
  mkdir -p "$(dirname "$path")"
  printf 'new\n' > "$path"
  head=$(snapshot "$path")
  permission "$path" 4 owner-approval
done
base=$head
printf 'contract\tnew\n' > "$manifest"
head=$(snapshot "$manifest")
permission policy-edit 4 owner-approval
expect broken-policy 2 error gate "${identity[@]}" --base "$head" --head "$head"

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
launch=(-- bash -c 'printf "%s\\n" "$TASK_DISPATCH_CLASS" >> "$HOME/launched"')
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
triage protected-pin 3 preserve-test "${same[@]}" --assertion text --test-kind anchor "${launch[@]}"
triage vacuous 3 delete-vacuous-test "${behavior[@]}" --mutant survived --test-kind incidental "${launch[@]}"
triage product-test 3 preserve-test "${behavior[@]}" --mutant survived --test-kind product "${launch[@]}"
triage unknown-protection 3 preserve-test "${behavior[@]}" --mutant survived "${launch[@]}"
head=$canonical
triage canonical 4 owner-approval --rerun-head "$head" --rerun consistent --assertion behavior --mutant survived "${launch[@]}"
triage order 3 delete-change-detector --rerun-head "$head" --rerun consistent --assertion line --test-kind incidental "${launch[@]}"
head=$ordinary
triage dry 0 product-defect "${product[@]}"
test ! -e "$HOME/launched" && test ! -e "$PI_CODING_AGENT_DIR" || exit 1
bash "$governor" settle --pr 16 --class product --dispatch-id other --outcome landed --tokens 50000000 --quiet
triage dispatch 0 product-defect "${product[@]}" "${launch[@]}"
test "$(cat "$HOME/launched")" = remediation
bash "$governor" settle --pr 17 --class remediation --dispatch-id fixture --outcome failed --transcript "$tmp/missing" --quiet
triage held 3 unmeasured-spend "${product[@]}" "${launch[@]}"
test "$(cat "$HOME/launched")" = remediation
printf 'unreadable\n' >> "$PI_CODING_AGENT_DIR/audit/provider-failover.jsonl"
triage denied 4 ledger-unreadable "${product[@]}" "${launch[@]}"
test "$(cat "$HOME/launched")" = remediation
printf 'PASS %s cases (Bash %s)\n' "$count" "$BASH_VERSION"
