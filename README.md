# gitea-github-mirror-action

Reusable pure-Bash Composite Action for mirroring a Gitea repository's default branch, tags, and optional Git LFS history to a private GitHub disaster-recovery repository.

## Why Composite Action (Pure Bash)?

- **Zero runtime setup**: Works directly on minimal Linux containers (`ubuntu-24.04`) without Python or Node setup steps.
- **Strict governance compatible**: Caller workflows keep explicit `runs-on`, 40-char SHA pinning on `uses:`, no `permissions:` block, and optional `concurrency:`.
- **Credential isolation**: Tokens are masked (`::add-mask::`), written with `0600` permissions inside an ephemeral `0700` directory, served exclusively through a host-scoped `GIT_ASKPASS` helper (never placed in URLs, CLI arguments, or `.git/config`), and deleted via `EXIT` trap.
- **Race-safe non-force push**: Checks the remote target SHA before pushing. If a newer merge already finished syncing, stale out-of-order runs skip cleanly without rolling back or failing.
- **Optional Git LFS history sync**: Fetches only LFS objects reachable from `source-branch` (plus tags when enabled) and pushes them before pushing Git refs.

## Usage

```yaml
name: Mirror to GitHub

on:
  push:
    branches: [main]
    tags: ['*']
  workflow_dispatch:

concurrency:
  group: mirror-github
  cancel-in-progress: false

jobs:
  mirror:
    name: Sync main and tags to GitHub
    runs-on: ci-general
    timeout-minutes: 10
    steps:
      - name: Checkout repository
        uses: https://github.com/actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4
        with:
          fetch-depth: 0
          fetch-tags: true
          persist-credentials: false
      - name: Mirror to GitHub DR repository
        uses: https://github.com/GeWuYou/gitea-github-mirror-action@<40-char-commit-sha> # v1
        with:
          target-repo: GeWuYou/<repo-name>
          sync-tags: 'true'
          sync-lfs: 'false'
          source-token: ${{ github.token }}
          github-token: ${{ secrets.GH_MIRROR_TOKEN }}
```

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `target-repo` | Yes | — | Target GitHub repository (`owner/repo`). |
| `github-token` | Yes | — | GitHub PAT (`repo` scope; add `workflow` scope if mirroring `.github/workflows/*`). |
| `source-branch` | No | `main` | Branch on `origin` to mirror. |
| `target-branch` | No | `main` | Destination branch on GitHub. |
| `sync-tags` | No | `"true"` | Sync all `refs/tags/*`. |
| `sync-lfs` | No | `"false"` | Fetch and push reachable Git LFS objects before pushing Git refs. |
| `source-token` | No | `""` | Optional Gitea job token (`${{ gitea.token }}` / `${{ github.token }}`) for fetching `origin` refs and LFS when `persist-credentials: false`. |
| `retry-count` | No | `"3"` | Retry count (`1..10`) with exponential backoff (`5s -> 15s -> 30s`). |
| `force-push` | No | `"false"` | Allow `--force-with-lease` overwrite for deliberate manual recovery. |

## Onboarding a New Gitea Repository

1. Ensure `GH_MIRROR_TOKEN` is configured once at the Gitea User (`Settings -> Actions -> Secrets`) or Organization level.
2. Run the helper script to create the private GitHub mirror repository, disable GitHub Actions on it, and print the workflow snippet:
   ```bash
   bash scripts/bootstrap-github-mirror.sh <repo-name>
   ```
   Pass `--sync-lfs` for repositories using Git LFS.
3. Add the generated `.gitea/workflows/mirror-github.yml` to the Gitea repository and merge via PR.

## Token Rotation

Update `GH_MIRROR_TOKEN` in Gitea User/Organization Actions Secrets — no per-repository changes are required.
