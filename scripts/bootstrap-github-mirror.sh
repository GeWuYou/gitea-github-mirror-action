#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bootstrap-github-mirror.sh <repo-name> [options]

Creates a private GitHub disaster-recovery mirror repository, disables GitHub Actions
on it, and prints a ready-to-paste Gitea workflow snippet.

Options:
  --owner <github-owner>     GitHub owner/org (default: GeWuYou)
  --sync-lfs                 Enable Git LFS mirroring in the generated workflow
  --action-sha <40-sha>      Pinned commit SHA for gitea-github-mirror-action
  --runner <label>           Gitea Actions runner label (default: ci-general)
  --no-concurrency           Omit top-level concurrency block (e.g. strict governance repos)
  -h, --help                 Show this help message
EOF
}

if (( $# < 1 )); then
  usage >&2
  exit 2
fi

REPO_NAME=""
OWNER="GeWuYou"
SYNC_LFS="false"
ACTION_SHA=""
RUNNER_LABEL="ci-general"
INCLUDE_CONCURRENCY="true"

while (( $# > 0 )); do
  case "$1" in
    --owner)
      OWNER="${2:-}"
      shift 2
      ;;
    --sync-lfs)
      SYNC_LFS="true"
      shift
      ;;
    --action-sha)
      ACTION_SHA="${2:-}"
      shift 2
      ;;
    --runner)
      RUNNER_LABEL="${2:-}"
      shift 2
      ;;
    --no-concurrency)
      INCLUDE_CONCURRENCY="false"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      printf 'Unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -z "$REPO_NAME" ]]; then
        REPO_NAME="$1"
      else
        printf 'Unexpected argument: %s\n' "$1" >&2
        usage >&2
        exit 2
      fi
      shift
      ;;
  esac
done

if [[ -z "$REPO_NAME" ]] || [[ ! "$REPO_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'ERROR: invalid repo name: %s\n' "$REPO_NAME" >&2
  exit 1
fi
if [[ ! "$OWNER" =~ ^[A-Za-z0-9._-]+$ ]]; then
  printf 'ERROR: invalid owner: %s\n' "$OWNER" >&2
  exit 1
fi

command -v gh >/dev/null 2>&1 || { printf 'ERROR: gh CLI is required\n' >&2; exit 1; }

FULL_REPO="${OWNER}/${REPO_NAME}"

if gh repo view "$FULL_REPO" >/dev/null 2>&1; then
  printf 'GitHub repository %s already exists; ensuring Actions are disabled.\n' "$FULL_REPO" >&2
else
  printf 'Creating private GitHub DR mirror repository %s...\n' "$FULL_REPO" >&2
  gh repo create "$FULL_REPO" --private --description "Disaster-recovery mirror from Gitea" >&2
fi

gh api -X PUT "repos/${FULL_REPO}/actions/permissions" -f enabled=false >/dev/null
printf 'Disabled GitHub Actions on %s.\n' "$FULL_REPO" >&2

if [[ -z "$ACTION_SHA" ]]; then
  ACTION_SHA="$(gh api "repos/${OWNER}/gitea-github-mirror-action/commits/main" --jq .sha 2>/dev/null || printf '<PINNED_40_CHAR_SHA>')"
fi

TIMEOUT="10"
if [[ "$SYNC_LFS" == "true" ]]; then
  TIMEOUT="15"
fi

cat <<EOF

# Save as .gitea/workflows/mirror-github.yml
name: Mirror to GitHub

on:
  push:
    branches: [main]
    tags: ['*']
  workflow_dispatch:
EOF

if [[ "$INCLUDE_CONCURRENCY" == "true" ]]; then
  cat <<'EOF'

concurrency:
  group: mirror-github
  cancel-in-progress: false
EOF
fi

cat <<EOF

jobs:
  mirror:
    name: Sync main and tags to GitHub
    runs-on: ${RUNNER_LABEL}
    timeout-minutes: ${TIMEOUT}
    steps:
      - name: Checkout repository
        uses: https://github.com/actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4
        with:
          fetch-depth: 0
          fetch-tags: true
          persist-credentials: false
      - name: Mirror to GitHub DR repository
        uses: https://github.com/${OWNER}/gitea-github-mirror-action@${ACTION_SHA} # v1
        with:
          target-repo: ${FULL_REPO}
          sync-tags: 'true'
          sync-lfs: '${SYNC_LFS}'
          source-token: \${{ github.token }}
          github-token: \${{ secrets.GH_MIRROR_TOKEN }}
EOF
