# AGENTS.md

Rules for contributors and coding agents working on this repository.

## Purpose and audience

This is a composite action for **Gitea Actions** (`act_runner`) that mirrors a Gitea repository to
GitHub as a disaster-recovery copy. It is consumed by full URL from Gitea workflows and is
intentionally **not** published on GitHub Marketplace. Do not add GitHub-Actions-only features or a
reverse (GitHub -> Gitea) mode; restoration is documented in the README's *Restore runbook*, and
Gitea's built-in pull mirror/migration covers the reverse direction.

## Safety invariants (do not weaken)

These define the action's value as a backup. Each one is covered by `tests/`:

- No destructive writes by default: branch pushes are fast-forward only; `force-push` and
  `force-tags` are explicit opt-ins. Branch and tag deletions are never propagated.
- Race safety: a target branch already equal to or ahead of the source is skipped, never rolled back.
- Git LFS objects are pushed before the refs that reference them.
- Credentials: tokens are masked first, live only in the ephemeral `0700` directory, and are served
  by `scripts/git_askpass.sh` to the exact target/source host. Never put a token in a URL, argv,
  `.git/config` or logs.
- Deterministic push rejections are not retried and must print an actionable hint.

## Compatibility

- Within a major version, inputs and outputs stay backward compatible: new inputs default to the
  previous behavior, and existing names/semantics do not change.
- Keep runtime dependencies to `bash`, `git` (2.15+) and optional `git-lfs`. No Node/Python steps.

## Layout

| Path | Role |
| --- | --- |
| `action.yml` | Inputs/outputs; maps inputs to `MIRROR_*` environment variables |
| `scripts/mirror_to_github.sh` | Mirror implementation (validation, fetch, LFS, push, outputs) |
| `scripts/git_askpass.sh` | Host-scoped credential helper copied into the ephemeral directory |
| `scripts/bootstrap-github-mirror.sh` | Creates the GitHub mirror repo and renders the Gitea workflow |
| `tests/` | Offline tests using local bare repositories and a stub `gh` |

## Validation

```bash
bash tests/test_mirror_to_github.sh
bash tests/test_bootstrap.sh
shellcheck scripts/*.sh tests/*.sh
```

The GitHub `Test` workflow runs the same commands plus an `action.yml` structure check and is the
authoritative gate. Add or update an offline test for every behavior change; tests must not need
network access or real tokens (use `MIRROR_TARGET_URL_OVERRIDE` / `source-url` with `file://`).

## Documentation

Update `README.md` (inputs, outputs, behavior) and `CHANGELOG.md` in the same change as the code.

## Releases

Releases require explicit maintainer authorization. Use semantic version tags (`vX.Y.Z`) on `main`,
move the major tag (`vX`) to the same commit, and create a GitHub Release from the changelog entry
without publishing to Marketplace. Branch delivery uses pull requests with merge commits.
