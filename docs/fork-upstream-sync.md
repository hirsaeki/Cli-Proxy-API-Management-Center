# Management Center fork upstream sync

The workflow follows `router-for-me/Cli-Proxy-API-Management-Center:main`
every four hours (minute 37 UTC) and supports manual dispatch from this fork's
`main`. It mirrors the CPA fork's PR-less scheduled sync policy.

- Already contained: no changes, commits, PRs or tags are published.
- Clean merge: validate the exact candidate in a read-only job using the
  pinned Bun version and `bun run verify`; recompute the tree and update main
  with a normal, non-force push in a separate write job. Both tips and the
  tree must still match the validated snapshot.
- Conflict or upstream workflow/local action changes: fail closed with the
  exact tips in the run summary. For a conflict, prepare a separate PR
  containing only the minimum fork-specific prevention changes. After its
  review and CI, the next scheduled run imports upstream without a sync PR.
  Review upstream workflow changes separately; never bypass fork policy.
- No incoming scripts run in the write job. Only the checked-out script from
  the expected fork main executes there. Concurrent advances or verification
  failures stop the push.

The built-in `GITHUB_TOKEN` needs contents write only in the final job;
no Actions pull-request creation permission or personal token is required.
Branch protection is respected. A push with this token does not trigger
other workflows, so the candidate verification is performed before the push.
PRs changing the sync logic run isolated fixtures and verify a trial merge
with current upstream (or the PR merge tree if upstream is already contained),
without any push.

No release tags or HTML assets are published by sync. The existing manual
`Publish Management Center fork` workflow remains the clone-free separate
release path, including verification and publication of `management.html`.
