# Changelog

All notable changes to this project are documented here. Versions follow semantic versioning.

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
