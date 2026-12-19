#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: bootstrap-github-mirror.sh <repo-name> [options]

Creates a private GitHub disaster-recovery mirror repository, disables GitHub Actions
on it, and prints (or writes) a ready-to-use Gitea workflow.

Options:
  --owner <github-owner>      GitHub owner/org of the mirror (default: authenticated gh user)
  --github-server-url <url>   GitHub Enterprise Server base URL (default: https://github.com)
  --action-repo <owner/name>  Location of this action on github.com
                              (default: GeWuYou/gitea-github-mirror-action)
  --action-sha <40-sha>       Pinned commit SHA of the action (default: latest release tag's commit)
  --branch <name>             Branch to mirror and to trigger on (default: main)
  --branches <list|*>         Mirror several branches (space/comma separated) or '*' for all
  --sync-lfs                  Enable Git LFS mirroring in the generated workflow
  --runner <label>            Gitea Actions runner label (default: ubuntu-latest)
  --no-checkout               Generate a checkout-free workflow (action fetches the source itself)
  --schedule <cron>           Daily safety-net schedule (default: '17 3 * * *')
  --no-schedule               Omit the schedule trigger
  --no-concurrency            Omit top-level concurrency block (e.g. strict governance repos)
  --snippet-only              Do not create the repository or change its settings; only render
  --output <path>             Write the workflow to <path> instead of stdout
  -h, --help                  Show this help message
EOF
}

die_usage() {
  printf 'ERROR: %s\n' "$1" >&2
  usage >&2
  exit 2
}

need_value() {
  if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
    die_usage "option $1 requires a value"
  fi
}

REPO_NAME=""
OWNER=""
GITHUB_SERVER="https://github.com"
ACTION_REPO="GeWuYou/gitea-github-mirror-action"
ACTION_SHA=""
ACTION_COMMENT=""
BRANCH="main"
BRANCHES=""
SYNC_LFS="false"
RUNNER_LABEL="ubuntu-latest"
CHECKOUT="true"
SCHEDULE="17 3 * * *"
INCLUDE_CONCURRENCY="true"
SNIPPET_ONLY="false"
OUTPUT=""

while (( $# > 0 )); do
  case "$1" in
    --owner) need_value "$@"; OWNER="$2"; shift 2 ;;
    --github-server-url) need_value "$@"; GITHUB_SERVER="${2%/}"; shift 2 ;;
    --action-repo) need_value "$@"; ACTION_REPO="$2"; shift 2 ;;
    --action-sha) need_value "$@"; ACTION_SHA="$2"; shift 2 ;;
    --branch) need_value "$@"; BRANCH="$2"; shift 2 ;;
    --branches) need_value "$@"; BRANCHES="$2"; shift 2 ;;
    --sync-lfs) SYNC_LFS="true"; shift ;;
    --runner) need_value "$@"; RUNNER_LABEL="$2"; shift 2 ;;
    --no-checkout) CHECKOUT="false"; shift ;;
    --schedule) need_value "$@"; SCHEDULE="$2"; shift 2 ;;
    --no-schedule) SCHEDULE=""; shift ;;
    --no-concurrency) INCLUDE_CONCURRENCY="false"; shift ;;
    --snippet-only) SNIPPET_ONLY="true"; shift ;;
    --output) need_value "$@"; OUTPUT="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) die_usage "unknown option: $1" ;;
    *)
      if [[ -n "$REPO_NAME" ]]; then
        die_usage "unexpected argument: $1"
      fi
      REPO_NAME="$1"
      shift
      ;;
  esac
done

fail() {
  printf 'ERROR: %s\n' "$1" >&2
  exit 1
}

[[ -n "$REPO_NAME" ]] || die_usage "missing <repo-name>"
[[ "$REPO_NAME" =~ ^[A-Za-z0-9._-]+$ ]] || fail "invalid repo name: $REPO_NAME"
[[ "$ACTION_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || fail "invalid --action-repo: $ACTION_REPO"
[[ -z "$ACTION_SHA" || "$ACTION_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "--action-sha must be a 40-character commit SHA"
[[ "$BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || fail "invalid --branch: $BRANCH"
[[ "$RUNNER_LABEL" =~ ^[A-Za-z0-9._:-]+$ ]] || fail "invalid --runner: $RUNNER_LABEL"
[[ "$GITHUB_SERVER" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || fail "invalid --github-server-url: $GITHUB_SERVER"
[[ -z "$SCHEDULE" || "$SCHEDULE" =~ ^[0-9*/,\ -]+$ ]] || fail "invalid --schedule: $SCHEDULE"
if [[ -n "$BRANCHES" && "$BRANCHES" != "*" && ! "$BRANCHES" =~ ^[A-Za-z0-9._/,\ -]+$ ]]; then
  fail "invalid --branches: $BRANCHES"
fi

command -v gh >/dev/null 2>&1 || fail "gh CLI is required"

TARGET_GH_HOST="${GITHUB_SERVER#https://}"

if [[ -z "$OWNER" ]]; then
  OWNER="$(GH_HOST="$TARGET_GH_HOST" gh api user --jq .login 2>/dev/null || true)"
  [[ -n "$OWNER" ]] || fail "cannot determine the GitHub owner; pass --owner"
fi
[[ "$OWNER" =~ ^[A-Za-z0-9._-]+$ ]] || fail "invalid owner: $OWNER"

FULL_REPO="${OWNER}/${REPO_NAME}"

if [[ "$SNIPPET_ONLY" == "false" ]]; then
  if GH_HOST="$TARGET_GH_HOST" gh repo view "$FULL_REPO" >/dev/null 2>&1; then
    printf 'GitHub repository %s already exists; ensuring Actions are disabled.\n' "$FULL_REPO" >&2
  else
    printf 'Creating private GitHub DR mirror repository %s...\n' "$FULL_REPO" >&2
    GH_HOST="$TARGET_GH_HOST" gh repo create "$FULL_REPO" --private --description "Disaster-recovery mirror from Gitea" >&2
  fi
  GH_HOST="$TARGET_GH_HOST" gh api -X PUT "repos/${FULL_REPO}/actions/permissions" -F enabled=false >/dev/null
  printf 'Disabled GitHub Actions on %s.\n' "$FULL_REPO" >&2
fi

# Pin the action to the commit of its latest release tag so the SHA and the comment agree.
if [[ -z "$ACTION_SHA" ]]; then
  release_tag="$(GH_HOST=github.com gh api "repos/${ACTION_REPO}/releases/latest" --jq .tag_name 2>/dev/null || true)"
  if [[ -n "$release_tag" ]]; then
    ACTION_SHA="$(GH_HOST=github.com gh api "repos/${ACTION_REPO}/commits/${release_tag}" --jq .sha 2>/dev/null || true)"
    ACTION_COMMENT="$release_tag"
  fi
  if [[ -z "$ACTION_SHA" ]]; then
    ACTION_SHA="$(GH_HOST=github.com gh api "repos/${ACTION_REPO}/commits/main" --jq .sha 2>/dev/null || true)"
    ACTION_COMMENT="main"
  fi
  if [[ -z "$ACTION_SHA" ]]; then
    ACTION_SHA="<PINNED_40_CHAR_SHA>"
    ACTION_COMMENT="replace with a release commit"
    printf 'WARNING: could not resolve %s; fill in the pinned SHA manually.\n' "$ACTION_REPO" >&2
  fi
else
  ACTION_COMMENT="pinned"
fi

TIMEOUT="10"
if [[ "$SYNC_LFS" == "true" ]]; then
  TIMEOUT="15"
fi

if [[ -n "$BRANCHES" ]]; then
  if [[ "$BRANCHES" == "*" ]]; then
    TRIGGER_BRANCHES="['**']"
  else
    TRIGGER_BRANCHES="[$(printf '%s' "$BRANCHES" | tr ',' ' ' | xargs -n1 | sed "s/.*/'&'/" | paste -sd, - | sed 's/,/, /g')]"
  fi
  JOB_NAME="Sync branches and tags to GitHub"
else
  TRIGGER_BRANCHES="[${BRANCH}]"
  JOB_NAME="Sync ${BRANCH} and tags to GitHub"
fi

render() {
  cat <<EOF
# Save as .gitea/workflows/mirror-github.yml
name: Mirror to GitHub

on:
  push:
    branches: ${TRIGGER_BRANCHES}
    tags: ['*']
  workflow_dispatch:
EOF

  if [[ -n "$SCHEDULE" ]]; then
    cat <<EOF
  schedule:
    # Safety net for missed push events; an up-to-date mirror is skipped cheaply.
    - cron: '${SCHEDULE}'
EOF
  fi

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
    name: ${JOB_NAME}
    runs-on: ${RUNNER_LABEL}
    timeout-minutes: ${TIMEOUT}
    steps:
EOF

  if [[ "$CHECKOUT" == "true" ]]; then
    cat <<'EOF'
      - name: Checkout repository
        uses: https://github.com/actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4
        with:
          fetch-depth: 0
          fetch-tags: true
          persist-credentials: false
EOF
  fi

  cat <<EOF
      - name: Mirror to GitHub DR repository
        uses: https://github.com/${ACTION_REPO}@${ACTION_SHA} # ${ACTION_COMMENT}
        with:
          target-repo: ${FULL_REPO}
EOF

  if [[ "$GITHUB_SERVER" != "https://github.com" ]]; then
    printf '          github-server-url: %s\n' "$GITHUB_SERVER"
  fi
  if [[ -n "$BRANCHES" ]]; then
    printf "          branches: '%s'\n" "$BRANCHES"
  elif [[ "$BRANCH" != "main" ]]; then
    printf '          source-branch: %s\n          target-branch: %s\n' "$BRANCH" "$BRANCH"
  fi

  cat <<EOF
          sync-tags: 'true'
          sync-lfs: '${SYNC_LFS}'
          github-token: \${{ secrets.GH_MIRROR_TOKEN }}
EOF
}

if [[ -n "$OUTPUT" ]]; then
  mkdir -p "$(dirname "$OUTPUT")"
  render > "$OUTPUT"
  printf 'Wrote %s\n' "$OUTPUT" >&2
else
  printf '\n'
  render
fi
