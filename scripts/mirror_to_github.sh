#!/usr/bin/env bash
set -euo pipefail

TMPDIR_WORK=""

cleanup() {
  if [[ -n "$TMPDIR_WORK" && -d "$TMPDIR_WORK" ]]; then
    rm -rf "$TMPDIR_WORK"
  fi
}
trap cleanup EXIT

log() {
  printf '[mirror-to-github] %s\n' "$*" >&2
}

die() {
  printf '[mirror-to-github] ERROR: %s\n' "$*" >&2
  exit 1
}

validate_bool() {
  local name="$1"
  local value="$2"
  if [[ "$value" != "true" && "$value" != "false" ]]; then
    die "${name} must be 'true' or 'false' (got '${value}')"
  fi
}

validate_branch() {
  local name="$1"
  local value="$2"
  if [[ -z "$value" ]]; then
    die "${name} must not be empty"
  fi
  if [[ ! "$value" =~ ^[A-Za-z0-9._/-]+$ ]] || [[ "$value" == *".."* ]] || [[ "$value" == /* ]] || [[ "$value" == */ ]] || [[ "$value" == *.lock ]]; then
    die "${name} contains an invalid branch name: ${value}"
  fi
}

extract_http_host() {
  local url="$1"
  local rest=""
  case "$url" in
    https://*) rest="${url#https://}" ;;
    http://*)  rest="${url#http://}" ;;
    *)         printf '%s' ""; return 0 ;;
  esac
  rest="${rest%%/*}"
  rest="${rest##*@}"
  rest="${rest%%:*}"
  printf '%s' "$rest"
}

TARGET_REPO="${MIRROR_TARGET_REPO:-}"
GITHUB_TOKEN="${MIRROR_GITHUB_TOKEN:-}"
SOURCE_BRANCH="${MIRROR_SOURCE_BRANCH:-main}"
TARGET_BRANCH="${MIRROR_TARGET_BRANCH:-main}"
SYNC_TAGS="${MIRROR_SYNC_TAGS:-true}"
SYNC_LFS="${MIRROR_SYNC_LFS:-false}"
SOURCE_TOKEN="${MIRROR_SOURCE_TOKEN:-}"
RETRY_COUNT="${MIRROR_RETRY_COUNT:-3}"
FORCE_PUSH="${MIRROR_FORCE_PUSH:-false}"
TARGET_URL_OVERRIDE="${MIRROR_TARGET_URL_OVERRIDE:-}"

# Mask tokens immediately before any logging or command execution.
if [[ -n "$GITHUB_TOKEN" ]]; then
  printf '::add-mask::%s\n' "$GITHUB_TOKEN"
fi
if [[ -n "$SOURCE_TOKEN" ]]; then
  printf '::add-mask::%s\n' "$SOURCE_TOKEN"
fi

if [[ ! "$TARGET_REPO" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
  die "target-repo must match owner/repo (got '${TARGET_REPO}')"
fi

validate_branch "source-branch" "$SOURCE_BRANCH"
validate_branch "target-branch" "$TARGET_BRANCH"
validate_bool "sync-tags" "$SYNC_TAGS"
validate_bool "sync-lfs" "$SYNC_LFS"
validate_bool "force-push" "$FORCE_PUSH"

if [[ ! "$RETRY_COUNT" =~ ^[0-9]+$ ]] || (( RETRY_COUNT < 1 || RETRY_COUNT > 10 )); then
  die "retry-count must be an integer between 1 and 10 (got '${RETRY_COUNT}')"
fi

if [[ -n "$TARGET_URL_OVERRIDE" ]]; then
  TARGET_URL="$TARGET_URL_OVERRIDE"
else
  TARGET_URL="https://github.com/${TARGET_REPO}.git"
fi

IS_LOCAL_TARGET=false
if [[ "$TARGET_URL" == file://* || "$TARGET_URL" == /* ]]; then
  IS_LOCAL_TARGET=true
fi

if [[ "$IS_LOCAL_TARGET" == "false" && -z "$GITHUB_TOKEN" ]]; then
  die "github-token is required for non-local target ${TARGET_URL}"
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  die "current working directory is not inside a Git repository"
fi

ORIGIN_URL="$(git remote get-url origin 2>/dev/null || true)"
if [[ -z "$ORIGIN_URL" ]]; then
  die "git remote 'origin' is not configured"
fi
ORIGIN_HOST="$(extract_http_host "$ORIGIN_URL")"

# Prepare ephemeral 0700 askpass helper so tokens never enter .git/config, argv, or URLs.
BASE_TMP="${RUNNER_TEMP:-/tmp}"
mkdir -p "$BASE_TMP"
TMPDIR_WORK="$(mktemp -d "${BASE_TMP%/}/gh-mirror-XXXXXX")"
chmod 700 "$TMPDIR_WORK"

(
  umask 077
  if [[ -n "$GITHUB_TOKEN" ]]; then
    printf '%s\n' "$GITHUB_TOKEN" > "${TMPDIR_WORK}/gh_token"
    chmod 600 "${TMPDIR_WORK}/gh_token"
  fi
  if [[ -n "$SOURCE_TOKEN" ]]; then
    printf '%s\n' "$SOURCE_TOKEN" > "${TMPDIR_WORK}/src_token"
    chmod 600 "${TMPDIR_WORK}/src_token"
  fi
  printf '%s\n' "$ORIGIN_HOST" > "${TMPDIR_WORK}/origin_host"
  chmod 600 "${TMPDIR_WORK}/origin_host"
)

cat > "${TMPDIR_WORK}/askpass.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
prompt="${1:-}"
prompt_lc="${prompt,,}"
cred_dir="$(dirname "$0")"
origin_host=""
if [[ -f "${cred_dir}/origin_host" ]]; then
  origin_host="$(cat "${cred_dir}/origin_host")"
fi
origin_host_lc="${origin_host,,}"

if [[ "$prompt_lc" == *"github.com"* ]]; then
  if [[ "$prompt_lc" == username* ]]; then
    printf '%s\n' "x-access-token"
  elif [[ -f "${cred_dir}/gh_token" ]]; then
    cat "${cred_dir}/gh_token"
  fi
  exit 0
fi

if [[ -n "$origin_host_lc" && "$prompt_lc" == *"$origin_host_lc"* && -f "${cred_dir}/src_token" ]]; then
  if [[ "$prompt_lc" == username* ]]; then
    printf '%s\n' "gitea-actions"
  else
    cat "${cred_dir}/src_token"
  fi
  exit 0
fi

exit 0
EOF
chmod 700 "${TMPDIR_WORK}/askpass.sh"

export GIT_ASKPASS="${TMPDIR_WORK}/askpass.sh"
export GIT_TERMINAL_PROMPT=0
export GCM_INTERACTIVE=never

run_with_retry() {
  local attempt=1
  local delay=5
  local rc=0
  while true; do
    if "$@"; then
      return 0
    else
      rc=$?
    fi
    if (( attempt >= RETRY_COUNT )); then
      log "Command failed after ${attempt}/${RETRY_COUNT} attempt(s) (exit ${rc}): $1"
      return "$rc"
    fi
    log "Attempt ${attempt}/${RETRY_COUNT} failed (exit ${rc}); retrying in ${delay}s..."
    sleep "$delay"
    attempt=$((attempt + 1))
    if (( delay == 5 )); then
      delay=15
    else
      delay=30
    fi
  done
}

# Refresh source branch and tags from origin so tag/manual triggers never push a stale or wrong HEAD.
log "Fetching origin branch '${SOURCE_BRANCH}'..."
run_with_retry git fetch --no-tags origin "+refs/heads/${SOURCE_BRANCH}:refs/remotes/origin/${SOURCE_BRANCH}"

if [[ "$SYNC_TAGS" == "true" ]]; then
  log "Fetching origin tags..."
  run_with_retry git fetch origin --tags --force
fi

SOURCE_SHA="$(git rev-parse "refs/remotes/origin/${SOURCE_BRANCH}")"
log "Resolved source ref refs/remotes/origin/${SOURCE_BRANCH} -> ${SOURCE_SHA}"

# Inspect current target branch tip for race-safe fast-forward check.
LS_OUT="$(run_with_retry git ls-remote "$TARGET_URL" "refs/heads/${TARGET_BRANCH}")"
TARGET_SHA="$(printf '%s\n' "$LS_OUT" | awk 'NR==1{print $1}')"
if [[ -n "$TARGET_SHA" ]]; then
  log "Current target refs/heads/${TARGET_BRANCH} -> ${TARGET_SHA}"
else
  log "Target refs/heads/${TARGET_BRANCH} does not exist yet (initial push)"
fi

# Optional Git LFS sync BEFORE pushing Git refs.
if [[ "$SYNC_LFS" == "true" ]]; then
  if ! command -v git-lfs >/dev/null 2>&1; then
    if [[ "$(id -u)" -eq 0 ]] && command -v apt-get >/dev/null 2>&1; then
      log "git-lfs not found; installing via apt-get..."
      DEBIAN_FRONTEND=noninteractive apt-get update >&2
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git-lfs >&2
    else
      die "sync-lfs is 'true' but git-lfs is not installed and cannot be installed automatically"
    fi
  fi

  git lfs install --local --skip-smudge >&2

  LFS_REFS=("$SOURCE_SHA")
  if [[ "$SYNC_TAGS" == "true" ]]; then
    mapfile -t TAG_REFS < <(git for-each-ref --format='%(refname)' refs/tags)
    if (( ${#TAG_REFS[@]} > 0 )); then
      LFS_REFS+=("${TAG_REFS[@]}")
    fi
  fi

  log "Fetching Git LFS objects reachable from ${#LFS_REFS[@]} ref(s)..."
  run_with_retry git lfs fetch --all origin "${LFS_REFS[@]}"

  log "Pushing Git LFS objects to ${TARGET_REPO}..."
  run_with_retry git lfs push --all "$TARGET_URL" "${LFS_REFS[@]}"
fi

# Race-safe branch push decision.
BRANCH_ACTION="pushed"
if [[ -n "$TARGET_SHA" && "$TARGET_SHA" == "$SOURCE_SHA" ]]; then
  log "Target branch '${TARGET_BRANCH}' is already up to date at ${SOURCE_SHA}; skipping branch push."
  BRANCH_ACTION="up-to-date"
elif [[ -n "$TARGET_SHA" ]] && git cat-file -e "${TARGET_SHA}^{commit}" 2>/dev/null && git merge-base --is-ancestor "$SOURCE_SHA" "$TARGET_SHA"; then
  log "Target branch '${TARGET_BRANCH}' (${TARGET_SHA}) is already strictly ahead of ${SOURCE_SHA}; skipping out-of-order push."
  BRANCH_ACTION="skipped-ahead"
else
  log "Pushing refs/remotes/origin/${SOURCE_BRANCH} -> refs/heads/${TARGET_BRANCH} on ${TARGET_REPO}..."
  if [[ "$FORCE_PUSH" == "true" && -n "$TARGET_SHA" ]]; then
    GIT_LFS_SKIP_PUSH=1 run_with_retry git push --force-with-lease="refs/heads/${TARGET_BRANCH}:${TARGET_SHA}" "$TARGET_URL" "refs/remotes/origin/${SOURCE_BRANCH}:refs/heads/${TARGET_BRANCH}"
    BRANCH_ACTION="force-pushed"
  else
    GIT_LFS_SKIP_PUSH=1 run_with_retry git push "$TARGET_URL" "refs/remotes/origin/${SOURCE_BRANCH}:refs/heads/${TARGET_BRANCH}"
    BRANCH_ACTION="pushed"
  fi
fi

# Tag sync.
TAG_COUNT="$(git for-each-ref --format='%(refname)' refs/tags | wc -l | tr -d ' ')"
if [[ "$SYNC_TAGS" == "true" ]]; then
  if (( TAG_COUNT > 0 )); then
    log "Syncing ${TAG_COUNT} tag(s) to ${TARGET_REPO}..."
    GIT_LFS_SKIP_PUSH=1 run_with_retry git push "$TARGET_URL" --tags
  else
    log "No local tags to sync."
  fi
fi

log "Mirror complete: target=${TARGET_REPO} branch=${TARGET_BRANCH} action=${BRANCH_ACTION} source_sha=${SOURCE_SHA} prev_target_sha=${TARGET_SHA:-none} tags=${TAG_COUNT} sync_lfs=${SYNC_LFS}"
