# Changelog

All notable changes to this project are documented here. Versions follow semantic versioning.

## v1.2.0

### Added

- `lfs-full-resync` input: explicit opt-in to force full `--all` Git LFS fetch and push across all
  mirrored branches and tags when performing manual DR audits.

### Changed

- Inspect target branches and tags (`git ls-remote`) before Git LFS sync and short-circuit
  immediately when all mirrored branches and tags are already up to date.
- When `sync-lfs` is enabled on an existing mirror, scan only the mirrored commit delta for new or
  updated Git LFS pointer OIDs and fetch/push solely those delta OIDs via `git lfs push --object-id`,
  avoiding `O(tags * lfs)` full-history rescans on every push. Initial mirrors and
  `lfs-full-resync: 'true'` continue to sync full reachable LFS history.

## v1.1.0

### Added

- `branches` input: mirror a list of branches under the same names, or `*` for every branch.
- `force-tags` input: overwrite tags that were moved or recreated on Gitea.
- `github-server-url` input: GitHub Enterprise Server targets.
- `source-url` input and checkout-free mode: the checkout step is now optional.
- Outputs: `branch-action`, `branch-results`, `source-sha`, `previous-target-sha`, `tag-count`.
- Bootstrap: `--action-repo`, `--branch`, `--branches`, `--no-checkout`, `--schedule` /
  `--no-schedule` (daily safety-net trigger by default), `--github-server-url`, `--snippet-only`,
  `--output`; owner defaults to the authenticated `gh` user.
- README: Gitea-only notice, built-in push mirror comparison, limitations, fine-grained token guide
  and restore runbook. `AGENTS.md` contributor rules.

### Changed

- `source-token` defaults to `${{ github.token }}`.
- Push rejections (moved tag, diverged branch, missing workflow permission) fail fast with a hint
  instead of being retried.
- Shallow checkouts are unshallowed automatically.
- The askpass helper only answers for the exact target/source host (was a `github.com` substring match).
- With several branches, a failing branch no longer stops the others; the step fails at the end.
- Bootstrap pins the action to the latest release commit (comment shows the tag) and defaults the
  runner label to `ubuntu-latest`.

## v1.0.0

- Initial release: Gitea-to-GitHub mirror of one branch, tags and optional Git LFS objects.
