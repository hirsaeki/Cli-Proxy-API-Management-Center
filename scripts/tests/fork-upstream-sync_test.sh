#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/fork-upstream-sync.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GIT_AUTHOR_NAME=fixture GIT_COMMITTER_NAME=fixture
export GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_EMAIL=fixture@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export SYNC_UPSTREAM_URL="$work/upstream.git"
export GITHUB_OUTPUT="$work/outputs"
unset GITHUB_STEP_SUMMARY
git init -q --bare -b main "$SYNC_UPSTREAM_URL"
git init -q --bare -b main "$work/fork.git"
git init -q -b main "$work/source"
cd "$work/source"
printf 'base\n' > shared
git add shared
git commit -qm base
git push -q "$SYNC_UPSTREAM_URL" main
git push -q "$work/fork.git" main
git checkout -qb fork
printf 'Global, US, EU\n' > fork-feature
git add fork-feature
git commit -qm fork-feature
git push -q "$work/fork.git" HEAD:main
fork_sha="$(git rev-parse HEAD)"

git clone -q --no-tags "$work/fork.git" "$work/runner"
cd "$work/runner"
main_sha() { git ls-remote origin refs/heads/main | cut -f1; }
reset_runner() {
  git fetch -q --no-tags origin refs/heads/main
  git checkout -q --detach FETCH_HEAD
}
plan() {
  reset_runner
  : > "$GITHUB_OUTPUT"
  SYNC_MODE=plan bash "$script" > "$work/sync.log" 2>&1
}
apply() {
  reset_runner
  SYNC_MODE=apply bash "$script" > "$work/sync.log" 2>&1
}
read_plan() {
  # Parse only the expected literal output values; no shell evaluation.
  export EXPECTED_FORK_SHA="$(sed -n 's/^fork_sha=//p' "$GITHUB_OUTPUT")"
  export EXPECTED_UPSTREAM_SHA="$(sed -n 's/^upstream_sha=//p' "$GITHUB_OUTPUT")"
  export EXPECTED_TREE="$(sed -n 's/^tree=//p' "$GITHUB_OUTPUT")"
}
no_extra_refs() {
  [[ "$(git ls-remote --heads origin | wc -l)" -eq 1 ]]
  [[ -z "$(git ls-remote --tags origin)" ]]
}

plan
grep -qx 'changed=false' "$GITHUB_OUTPUT"
grep -qx 'verify=false' "$GITHUB_OUTPUT"
[[ "$(main_sha)" == "$fork_sha" ]]

# Trial validation still requests a check if upstream is already contained.
reset_runner
printf 'no-op PR trial\n' > pr-no-op
git add pr-no-op
git commit -qm trial-no-op
trial_tree="$(git rev-parse HEAD^{tree})"
: > "$GITHUB_OUTPUT"
SYNC_MODE=trial bash "$script" > "$work/sync.log" 2>&1
grep -qx 'changed=false' "$GITHUB_OUTPUT"
grep -qx 'verify=true' "$GITHUB_OUTPUT"
grep -qx "tree=$trial_tree" "$GITHUB_OUTPUT"
[[ "$(main_sha)" == "$fork_sha" ]]
no_extra_refs

cd "$work/source"
git checkout -q main
printf 'upstream change\n' > upstream-feature
git add upstream-feature
git commit -qm upstream-feature
git push -q "$SYNC_UPSTREAM_URL" main
upstream_sha="$(git rev-parse HEAD)"
cd "$work/runner"

plan
read_plan
grep -qx 'verify=true' "$GITHUB_OUTPUT"
[[ "$EXPECTED_FORK_SHA" == "$fork_sha" && "$EXPECTED_UPSTREAM_SHA" == "$upstream_sha" ]]
[[ "$(git rev-parse HEAD^{tree})" == "$EXPECTED_TREE" ]]
[[ "$(git show -s --format=%P HEAD)" == "$fork_sha $upstream_sha" ]]
[[ "$(cat fork-feature)" == 'Global, US, EU' ]]
[[ "$(cat upstream-feature)" == 'upstream change' ]]
[[ "$(main_sha)" == "$fork_sha" ]]
no_extra_refs

# A PR trial can verify a local candidate diverged from fork main, but
# never publishes it or changes a remote ref.
reset_runner
printf 'PR-only trial\n' > pr-only
git add pr-only
git commit -qm trial-only
trial_sha="$(git rev-parse HEAD)"
: > "$GITHUB_OUTPUT"
SYNC_MODE=trial bash "$script" > "$work/sync.log" 2>&1
[[ "$(git show -s --format=%P HEAD)" == "$trial_sha $upstream_sha" ]]
[[ "$(cat pr-only)" == 'PR-only trial' && "$(cat fork-feature)" == 'Global, US, EU' ]]
[[ "$(main_sha)" == "$fork_sha" ]]
no_extra_refs

valid_tree="$EXPECTED_TREE"
export EXPECTED_TREE=0000000000000000000000000000000000000000
if apply; then echo 'Expected tree mismatch rejection'; exit 1; fi
grep -q 'differs from the validated tree' "$work/sync.log"
[[ "$(main_sha)" == "$fork_sha" ]]
export EXPECTED_TREE="$valid_tree"

cd "$work/source"
printf 'new change\n' > newer
git add newer
git commit -qm newer
git push -q "$SYNC_UPSTREAM_URL" main
cd "$work/runner"
if apply; then echo 'Expected stale upstream rejection'; exit 1; fi
grep -q 'advanced after validation' "$work/sync.log"
[[ "$(main_sha)" == "$fork_sha" ]]

# A clean fresh plan and apply preserves both parents and content.
plan
read_plan
apply
reset_runner
[[ "$(git show -s --format=%P HEAD)" == "$fork_sha $EXPECTED_UPSTREAM_SHA" ]]
[[ "$(git rev-parse HEAD^{tree})" == "$EXPECTED_TREE" ]]
[[ "$(cat fork-feature)" == 'Global, US, EU' && "$(cat newer)" == 'new change' ]]
merged="$(main_sha)"
no_extra_refs
plan
grep -qx 'changed=false' "$GITHUB_OUTPUT"

# Stale fork base cannot be applied.
cd "$work/source"
printf 'next upstream\n' > next
git add next
git commit -qm next
git push -q "$SYNC_UPSTREAM_URL" main
cd "$work/runner"
plan
read_plan
reset_runner
printf 'fork only\n' > local-change
git add local-change
git commit -qm local-change
new_fork="$(git rev-parse HEAD)"
git push -q origin HEAD:main
if apply; then echo 'Expected stale fork rejection'; exit 1; fi
grep -q 'advanced after validation' "$work/sync.log"
[[ "$(main_sha)" == "$new_fork" ]]
no_extra_refs

# Refuse upstream workflow changes.
cd "$work/source"
mkdir -p .github/workflows
printf 'name: test\n' > .github/workflows/new.yml
git add .github/workflows/new.yml
git commit -qm workflow
git push -q "$SYNC_UPSTREAM_URL" main
cd "$work/runner"
if plan; then echo 'Expected workflow change rejection'; exit 1; fi
grep -q 'would change workflow or local action files' "$work/sync.log"
[[ "$(main_sha)" == "$new_fork" ]]
no_extra_refs

# Actual non-workflow conflict is reported without a push.
reset_runner
printf 'fork conflict\n' > shared
git commit -qam fork-conflict
conflict_tip="$(git rev-parse HEAD)"
git push -q origin HEAD:main
cd "$work/source"
printf 'upstream conflict\n' > shared
git commit -qam upstream-conflict
git push -q "$SYNC_UPSTREAM_URL" main
cd "$work/runner"
if plan; then echo 'Expected conflict rejection'; exit 1; fi
grep -q 'Automatic Git merge failed' "$work/sync.log"
[[ "$(main_sha)" == "$conflict_tip" ]]
no_extra_refs

# Independent fast-forward fixture.
git init -q --bare -b main "$work/ff-fork.git"
git init -q --bare -b main "$work/ff-upstream.git"
git init -q -b main "$work/ff-source"
cd "$work/ff-source"
printf 'base\n' > file
git add file
git commit -qm base
git push -q "$work/ff-fork.git" main
printf 'new\n' >> file
git commit -qam change
ff_tip="$(git rev-parse HEAD)"
git push -q "$work/ff-upstream.git" main
export SYNC_UPSTREAM_URL="$work/ff-upstream.git"
git clone -q --no-tags "$work/ff-fork.git" "$work/ff-runner"
cd "$work/ff-runner"
plan
read_plan
apply
[[ "$(main_sha)" == "$ff_tip" ]]
no_extra_refs
echo 'upstream sync fixtures passed'
