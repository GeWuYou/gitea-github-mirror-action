# gitea-github-mirror-action

> [!NOTE]
> Designed for **Gitea Actions** (`act_runner`). It runs inside a Gitea workflow and pushes to GitHub;
> it is not intended for GitHub-hosted workflows and is deliberately not listed on GitHub Marketplace.
> Reference it by full URL: `uses: https://github.com/GeWuYou/gitea-github-mirror-action@<sha>`.

Reusable pure-Bash composite action that mirrors a Gitea repository's branches, tags, and optional
Git LFS history to a (private) GitHub disaster-recovery repository.

## Why this action?

- **Non-destructive by design**: Never force-pushes by default, never deletes branches or tags on
  GitHub, and skips stale out-of-order runs instead of rolling the mirror back.
- **Zero runtime setup**: Works on minimal Linux runners with `bash` and `git`; no Python or Node.
- **Strict governance compatible**: Caller workflows keep explicit `runs-on`, 40-char SHA pinning on
  `uses:`, no `permissions:` block, and optional `concurrency:`.
- **Credential isolation**: Tokens are masked (`::add-mask::`), written with `0600` permissions
  inside an ephemeral `0700` directory, handed out by a `GIT_ASKPASS` helper only to the exact
  target/source host (never placed in URLs, CLI arguments, or `.git/config`), and deleted via
  `EXIT` trap.
- **Fail fast on deterministic errors**: Push rejections (diverged branch, moved tag, missing
  workflow permission) are reported with a concrete fix instead of being retried.
- **Optional Git LFS history sync**: Fetches only LFS objects reachable from the mirrored branches
  (plus tags when enabled) and pushes them before pushing Git refs.

### Why not Gitea's built-in push mirror?

Gitea's push mirror uses mirror semantics: it force-updates and prunes refs on the remote. A
mistaken force-push or branch deletion on Gitea is therefore replicated into the backup. This
action only fast-forwards and adds refs, so the GitHub copy keeps serving as a recovery point.
Use the built-in mirror if you want an exact replica instead.

## Usage

```yaml
# .gitea/workflows/mirror-github.yml
name: Mirror to GitHub

on:
  push:
    branches: [main]
    tags: ['*']
  workflow_dispatch:
  schedule:
    # Safety net for missed push events; an up-to-date mirror is skipped cheaply.
    - cron: '17 3 * * *'

concurrency:
  group: mirror-github
  cancel-in-progress: false

jobs:
  mirror:
    name: Sync main and tags to GitHub
    runs-on: ubuntu-latest   # any label served by your act_runner
    timeout-minutes: 10
    steps:
      - name: Checkout repository
        uses: https://github.com/actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4
        with:
          fetch-depth: 0
          fetch-tags: true
          persist-credentials: false
      - name: Mirror to GitHub DR repository
        id: mirror
        uses: https://github.com/GeWuYou/gitea-github-mirror-action@<40-char-commit-sha> # v1.x.y
        with:
          target-repo: GeWuYou/<repo-name>
          sync-tags: 'true'
          sync-lfs: 'false'
          github-token: ${{ secrets.GH_MIRROR_TOKEN }}
```

### Checkout-free mode

The checkout step is optional. Without a checkout (or with `source-url` set) the action fetches
the workflow's own repository (`$GITHUB_SERVER_URL/$GITHUB_REPOSITORY`) into an ephemeral bare
repository using `source-token`, which skips materializing a working tree:

```yaml
    steps:
      - uses: https://github.com/GeWuYou/gitea-github-mirror-action@<sha> # v1.x.y
        with:
          target-repo: GeWuYou/<repo-name>
          github-token: ${{ secrets.GH_MIRROR_TOKEN }}
```

### Several branches

```yaml
        with:
          branches: 'main release/1.x'   # or '*' for every branch on origin
```

Pair it with matching `on.push.branches` triggers (`['**']` for `'*'`). Each branch gets the same
race-safe treatment; one failing branch does not stop the others, but fails the step at the end.

### GitHub Enterprise Server

```yaml
        with:
          github-server-url: https://github.example.com
```

## Inputs

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `target-repo` | Yes | — | Target GitHub repository (`owner/repo`). |
| `github-token` | Yes | — | Token allowed to push to `target-repo` (see [Token](#token)). |
| `github-server-url` | No | `https://github.com` | Target GitHub instance; set for GitHub Enterprise Server. |
| `source-branch` | No | `main` | Branch on `origin` to mirror. Ignored when `branches` is set. |
| `target-branch` | No | `main` | Destination branch on GitHub. Ignored when `branches` is set. |
| `branches` | No | `""` | Whitespace/comma-separated branches mirrored under the same names, or `*` for all. |
| `sync-tags` | No | `"true"` | Sync all `refs/tags/*`. |
| `force-tags` | No | `"false"` | Overwrite tags that exist on GitHub with different objects. |
| `sync-lfs` | No | `"false"` | Fetch and push Git LFS objects introduced by the mirrored delta before pushing Git refs (initial push syncs full reachable LFS history). |
| `lfs-full-resync` | No | `"false"` | Force full `--all` Git LFS fetch and push across all mirrored branches and tags instead of incremental delta sync. |
| `source-token` | No | `${{ github.token }}` | Gitea job token for fetching `origin` refs/LFS when no persisted checkout credentials exist. |
| `source-url` | No | `""` | Fetch from this URL in checkout-free mode instead of the workflow repository. |
| `retry-count` | No | `"3"` | Attempts (`1..10`) with backoff (`5s -> 15s -> 30s`) for network errors. Rejections are not retried. |
| `force-push` | No | `"false"` | Allow `--force-with-lease` branch overwrite for deliberate manual recovery. |

## Outputs

| Output | Description |
| --- | --- |
| `branch-action` | First mirrored branch: `pushed`, `force-pushed`, `up-to-date`, `skipped-ahead` or `failed`. |
| `branch-results` | Comma-separated `<target-branch>=<result>` pairs for every mirrored branch. |
| `source-sha` | Source commit of the first mirrored branch. |
| `previous-target-sha` | Target commit of the first mirrored branch before the run (empty when created). |
| `tag-count` | Number of tags synced (`0` when `sync-tags` is `false`). |

## Behavior and limitations

- Branch and tag **deletions are never propagated**; delete stale refs on GitHub manually if needed.
- A tag **moved or recreated** on Gitea fails the step immediately with a hint. Set
  `force-tags: 'true'` (once, or permanently) to overwrite tags on GitHub.
- A **diverged** target branch fails the step. Investigate, then run once with `force-push: 'true'`.
- Shallow checkouts are unshallowed automatically, but `fetch-depth: 0` avoids the extra fetch.
- Runner requirements: `bash`, `git` (2.15+), and for `sync-lfs` either `git-lfs` or root with
  `apt-get` so it can be installed.
- GitHub Git LFS storage and bandwidth are metered; check your quota before enabling `sync-lfs`.

## Token

Prefer a **fine-grained personal access token** limited to the mirror repositories:

| Permission | Needed for |
| --- | --- |
| Contents: Read and write | Pushing branches, tags and LFS objects |
| Workflows: Read and write | Only when the mirrored history touches `.github/workflows/*` |
| Administration: Read and write | Only for `bootstrap-github-mirror.sh` (create repo, disable Actions) |

A classic PAT with `repo` (and `workflow`) scope also works. Store it once as `GH_MIRROR_TOKEN` at
the Gitea user or organization level (`Settings -> Actions -> Secrets`); rotating it then needs no
per-repository change.

## Onboarding a new Gitea repository

1. Ensure `GH_MIRROR_TOKEN` is configured at the Gitea user or organization level.
2. Create the private GitHub mirror, disable GitHub Actions on it, and generate the workflow:
   ```bash
   bash scripts/bootstrap-github-mirror.sh <repo-name> --output .gitea/workflows/mirror-github.yml
   ```
   Useful options: `--owner <org>`, `--sync-lfs`, `--branch <name>` / `--branches '<list>|*'`,
   `--runner <label>`, `--no-checkout`, `--no-schedule`, `--github-server-url <url>`,
   `--snippet-only` (render without touching GitHub). Run with `--help` for all options. The
   action is pinned to the commit of its latest release.
3. Commit the workflow to the Gitea repository and merge via PR.

## Restore runbook

A backup is only useful if restoring it works. To rebuild a Gitea repository from its GitHub mirror:

**Option A — Gitea migration (recommended).** In Gitea choose `+ -> New Migration -> GitHub`, enter
the mirror URL and a GitHub token with read access, and enable *LFS* when the repository uses it.
Leave *This repository will be a mirror* unchecked so the result is a normal writable repository.

**Option B — command line.**

```bash
git clone --mirror https://github.com/<owner>/<repo>.git restore.git
cd restore.git
git lfs fetch --all          # only for repositories using Git LFS
# Create an empty repository on Gitea first, then:
git push --mirror https://gitea.example.com/<owner>/<repo>.git
git lfs push --all https://gitea.example.com/<owner>/<repo>.git   # LFS only
```

Afterwards re-enable the mirror workflow and point Gitea clients at the restored repository. The
GitHub mirror contains Git data only: issues, pull requests, releases and wiki stay in Gitea.

## Versioning

Releases follow semantic versioning (`v1.2.3`); the major tag (`v1`) moves to the latest
compatible release. Pin `uses:` to a full commit SHA with the version as a comment so tools such
as Renovate can propose updates. See [CHANGELOG.md](CHANGELOG.md).

## Development

```bash
bash tests/test_mirror_to_github.sh   # offline integration tests (git-lfs optional)
bash tests/test_bootstrap.sh          # bootstrap rendering tests with a stub gh
shellcheck scripts/*.sh tests/*.sh
```

Contributor rules live in [AGENTS.md](AGENTS.md).

## License

Released under the [MIT License](LICENSE).
