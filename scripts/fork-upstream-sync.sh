#!/usr/bin/env bash
set -euo pipefail

: "${SYNC_UPSTREAM_URL:?missing upstream URL}" "${SYNC_MODE:?missing sync mode}"
base=main

report() {
  printf '%s\n' "$1"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '%s\n\n' "$1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

output() {
  printf '%s=%s\n' "$1" "$2" >> "${GITHUB_OUTPUT:?missing workflow output}"
}

case "$SYNC_MODE" in
  plan|trial|apply) ;;
  *) echo 'Invalid sync mode' >&2; exit 1 ;;
esac

# Fetch entries, not tags. The checked-out script must belong to current main.
git fetch --no-tags origin "refs/heads/$base"
fork_sha="$(git rev-parse FETCH_HEAD)"
git fetch --no-tags "$SYNC_UPSTREAM_URL" "refs/heads/$base"
upstream_sha="$(git rev-parse FETCH_HEAD)"
if [[ "$SYNC_MODE" == trial ]]; then
  # A PR trial runs with read-only credentials. Validate the checked-out PR
  # merge commit against the current upstream, without publishing anything.
  if ! git merge-base --is-ancestor "$fork_sha" HEAD; then
    report "The PR trial does not contain current fork main; refresh the PR."
    exit 1
  fi
  fork_sha="$(git rev-parse HEAD)"
elif [[ "$(git rev-parse HEAD)" != "$fork_sha" ]]; then
  report "Main advanced since checkout. Retry on the next run."
  exit 1
fi

if [[ "$SYNC_MODE" == apply ]]; then
  : "${EXPECTED_FORK_SHA:?}" "${EXPECTED_UPSTREAM_SHA:?}" "${EXPECTED_TREE:?}"
  if [[ "$fork_sha" != "$EXPECTED_FORK_SHA" || "$upstream_sha" != "$EXPECTED_UPSTREAM_SHA" ]]; then
    report "Main or upstream advanced after validation. Nothing pushed; retry on the next run."
    exit 1
  fi
fi

if git merge-base --is-ancestor "$upstream_sha" "$fork_sha"; then
  report "Main already contains the upstream tip."
  if [[ "$SYNC_MODE" == trial ]]; then
    # A no-op trial still verifies the checked-out PR merge tree.
    output changed false
    output verify true
    output tree "$(git rev-parse HEAD^{tree})"
  elif [[ "$SYNC_MODE" == plan ]]; then
    output changed false
    output verify false
  fi
  exit 0
fi

# Only trusted code executes in apply. Never check out incoming files there.
if ! merged_tree="$(git merge-tree --write-tree --no-messages "$fork_sha" "$upstream_sha" 2>&1)"; then
  report "Automatic Git merge failed for fork $fork_sha and upstream $upstream_sha. Prepare a fork-only conflict prevention PR; nothing pushed."
  exit 1
fi
if ! git diff --quiet "$fork_sha" "$merged_tree" -- .github/workflows/ .github/actions/; then
  report "Upstream would change workflow or local action files. Review separately; nothing pushed."
  exit 1
fi

if git merge-base --is-ancestor "$fork_sha" "$upstream_sha"; then
  candidate="$upstream_sha"
else
  candidate="$(printf 'chore(sync): merge Management Center upstream\n' |
    git -c user.name='github-actions[bot]' \
        -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
        commit-tree "$merged_tree" -p "$fork_sha" -p "$upstream_sha")"
fi

if [[ "$SYNC_MODE" != apply ]]; then
  output changed true
  output verify true
  output fork_sha "$fork_sha"
  output upstream_sha "$upstream_sha"
  output tree "$merged_tree"
  # The read-only job verifies exactly this tree.
  git checkout --detach "$candidate"
  report "Prepared local merge for $fork_sha and $upstream_sha (tree $merged_tree)."
  exit 0
fi

if [[ "$merged_tree" != "$EXPECTED_TREE" ]]; then
  report "Merge tree differs from the validated tree. Nothing pushed."
  exit 1
fi

current_main="$(git ls-remote --heads origin "refs/heads/$base")"
if [[ "${current_main%%$'\t'*}" != "$fork_sha" ]]; then
  report "Main advanced during synchronization. Nothing pushed; retry on the next run."
  exit 1
fi

# Non-force update: concurrent non-ancestor changes reject the push.
git push origin "$candidate:refs/heads/$base"
report "Synchronized main to $candidate (upstream $upstream_sha, validated tree $merged_tree). No PR or tag created."
