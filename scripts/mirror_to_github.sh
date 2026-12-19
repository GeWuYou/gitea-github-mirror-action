#!/usr/bin/env bash
# Mirror a Gitea repository (branches, tags, optional Git LFS objects) to GitHub.
# Designed to run inside a Gitea Actions job; see README.md for inputs and semantics.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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

is_valid_branch() {
  local value="$1"
  [[ -n "$value" ]] \
    && [[ "$value" =~ ^[A-Za-z0-9._/-]+$ ]] \
    && [[ "$value" != *".."* ]] \
    && [[ "$value" != /* ]] \
    && [[ "$value" != */ ]] \
    && [[ "$value" != *.lock ]] \
    && [[ "$value" != "HEAD" ]]
}

validate_branch() {
  local name="$1"
  local value="$2"
  if [[ -z "$value" ]]; then
    die "${name} must not be empty"
  fi
  if ! is_valid_branch "$value"; then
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

has_url_userinfo() {
  local url="$1"
  local authority=""
  case "$url" in
    https://*|http://*)
      authority="${url#*://}"
      authority="${authority%%/*}"
      [[ "$authority" == *@* ]]
      ;;
    *) return 1 ;;
  esac
}

set_output() {
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$1" "$2" >> "$GITHUB_OUTPUT"
  fi
}

TARGET_REPO="${MIRROR_TARGET_REPO:-}"
GITHUB_TOKEN="${MIRROR_GITHUB_TOKEN:-}"
GITHUB_SERVER="${MIRROR_GITHUB_SERVER_URL:-https://github.com}"
SOURCE_BRANCH="${MIRROR_SOURCE_BRANCH:-main}"
TARGET_BRANCH="${MIRROR_TARGET_BRANCH:-main}"
BRANCHES_INPUT="${MIRROR_BRANCHES:-}"
SYNC_TAGS="${MIRROR_SYNC_TAGS:-true}"
FORCE_TAGS="${MIRROR_FORCE_TAGS:-false}"
SYNC_LFS="${MIRROR_SYNC_LFS:-false}"
SOURCE_TOKEN="${MIRROR_SOURCE_TOKEN:-}"
SOURCE_URL="${MIRROR_SOURCE_URL:-}"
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

validate_bool "sync-tags" "$SYNC_TAGS"
validate_bool "force-tags" "$FORCE_TAGS"
validate_bool "sync-lfs" "$SYNC_LFS"
validate_bool "force-push" "$FORCE_PUSH"

if [[ ! "$RETRY_COUNT" =~ ^[0-9]+$ ]] || (( RETRY_COUNT < 1 || RETRY_COUNT > 10 )); then
  die "retry-count must be an integer between 1 and 10 (got '${RETRY_COUNT}')"
fi

GITHUB_SERVER="${GITHUB_SERVER%/}"
if [[ ! "$GITHUB_SERVER" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~-]+)*$ ]]; then
  die "github-server-url must be an https:// URL without credentials (got '${GITHUB_SERVER}')"
fi

# Branch plan: either one source->target mapping, an explicit list mirrored under the
# same names, or every branch on origin ('*').
BRANCH_MODE="single"
SRC_BRANCHES=()
DST_BRANCHES=()
read -r -a BRANCH_WORDS <<< "$(printf '%s' "$BRANCHES_INPUT" | tr ',\n\r\t' '    ')"
if (( ${#BRANCH_WORDS[@]} > 0 )); then
  if [[ " ${BRANCH_WORDS[*]} " == *" * "* ]]; then
    if (( ${#BRANCH_WORDS[@]} != 1 )); then
      die "branches: '*' (all branches) cannot be combined with explicit branch names"
    fi
    BRANCH_MODE="all"
  else
    BRANCH_MODE="list"
    for b in "${BRANCH_WORDS[@]}"; do
      validate_branch "branches" "$b"
      SRC_BRANCHES+=("$b")
      DST_BRANCHES+=("$b")
    done
  fi
else
  validate_branch "source-branch" "$SOURCE_BRANCH"
  validate_branch "target-branch" "$TARGET_BRANCH"
  SRC_BRANCHES=("$SOURCE_BRANCH")
  DST_BRANCHES=("$TARGET_BRANCH")
fi

if [[ -n "$TARGET_URL_OVERRIDE" ]]; then
  TARGET_URL="$TARGET_URL_OVERRIDE"
else
  TARGET_URL="${GITHUB_SERVER}/${TARGET_REPO}.git"
fi
TARGET_HOST="$(extract_http_host "$TARGET_URL")"

IS_LOCAL_TARGET=false
if [[ "$TARGET_URL" == file://* || "$TARGET_URL" == /* ]]; then
  IS_LOCAL_TARGET=true
fi

if [[ "$IS_LOCAL_TARGET" == "false" && -z "$GITHUB_TOKEN" ]]; then
  die "github-token is required for non-local target ${TARGET_URL}"
fi

# Prepare an ephemeral 0700 directory for credentials (and the bare source repository
# in checkout-free mode) so tokens never enter .git/config, argv, or URLs.
BASE_TMP="${RUNNER_TEMP:-/tmp}"
mkdir -p "$BASE_TMP"
TMPDIR_WORK="$(mktemp -d "${BASE_TMP%/}/gh-mirror-XXXXXX")"
chmod 700 "$TMPDIR_WORK"

# Source repository: an explicit source-url, the checked-out repository, or the
# workflow's own repository fetched without a checkout.
SOURCE_MODE="checkout"
if [[ -z "$SOURCE_URL" ]]; then
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1 && git remote get-url origin >/dev/null 2>&1; then
    SOURCE_MODE="checkout"
  elif [[ -n "${GITHUB_SERVER_URL:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
    SOURCE_URL="${GITHUB_SERVER_URL%/}/${GITHUB_REPOSITORY}.git"
    SOURCE_MODE="bare"
  else
    die "no Git checkout with an 'origin' remote found and source-url is empty; add actions/checkout or set source-url"
  fi
else
  SOURCE_MODE="bare"
fi

if [[ "$SOURCE_MODE" == "bare" ]]; then
  if has_url_userinfo "$SOURCE_URL"; then
    die "source-url must not embed credentials; use source-token instead"
  fi
  case "$SOURCE_URL" in
    https://*|http://*|file://*|/*) ;;
    *) die "source-url must be an http(s)://, file:// or absolute path URL (got '${SOURCE_URL}')" ;;
  esac
  log "Using checkout-free mode with source ${SOURCE_URL}"
  git init -q --bare "${TMPDIR_WORK}/source.git"
  cd "${TMPDIR_WORK}/source.git"
  git remote add origin "$SOURCE_URL"
fi

ORIGIN_URL="$(git remote get-url origin)"
ORIGIN_HOST="$(extract_http_host "$ORIGIN_URL")"

(
  umask 077
  if [[ -n "$GITHUB_TOKEN" ]]; then
    printf '%s\n' "$GITHUB_TOKEN" > "${TMPDIR_WORK}/gh_token"
  fi
  if [[ -n "$SOURCE_TOKEN" ]]; then
    printf '%s\n' "$SOURCE_TOKEN" > "${TMPDIR_WORK}/src_token"
  fi
  printf '%s\n' "$ORIGIN_HOST" > "${TMPDIR_WORK}/origin_host"
  printf '%s\n' "$TARGET_HOST" > "${TMPDIR_WORK}/target_host"
)
install -m 700 "${SCRIPT_DIR}/git_askpass.sh" "${TMPDIR_WORK}/askpass.sh"

export GIT_ASKPASS="${TMPDIR_WORK}/askpass.sh"
export GIT_TERMINAL_PROMPT=0
export GCM_INTERACTIVE=never

LAST_REJECTED=false
LAST_STDERR=""

# Runs a network-sensitive command with exponential backoff. Deterministic push
# rejections ("[rejected]" / "[remote rejected]") are not retried.
run_with_retry() {
  local attempt=1
  local delay=5
  local rc=0
  local errfile="${TMPDIR_WORK}/stderr.log"
  LAST_REJECTED=false
  LAST_STDERR=""
  while true; do
    if "$@" 2>"$errfile"; then
      cat "$errfile" >&2
      return 0
    else
      rc=$?
    fi
    cat "$errfile" >&2
    if grep -qE '\[(remote )?rejected\]' "$errfile"; then
      LAST_REJECTED=true
      LAST_STDERR="$(cat "$errfile")"
      log "Rejected by the target (exit ${rc}); not retrying: $1 ${2:-}"
      return "$rc"
    fi
    if (( attempt >= RETRY_COUNT )); then
      log "Command failed after ${attempt}/${RETRY_COUNT} attempt(s) (exit ${rc}): $1 ${2:-}"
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

# Refresh source branches (and tags) from origin so tag/manual triggers never push a
# stale or wrong HEAD.
FETCH_ARGS=(fetch --no-tags)
if [[ "$SOURCE_MODE" == "checkout" && "$(git rev-parse --is-shallow-repository)" == "true" ]]; then
  log "Shallow checkout detected; fetching complete history."
  FETCH_ARGS+=(--unshallow)
fi

if [[ "$BRANCH_MODE" == "all" ]]; then
  log "Fetching all origin branches..."
  run_with_retry git "${FETCH_ARGS[@]}" --prune origin "+refs/heads/*:refs/remotes/origin/*" \
    || die "failed to fetch branches from origin"
  mapfile -t ALL_BRANCHES < <(git for-each-ref --format='%(refname:lstrip=3)' refs/remotes/origin/)
  for b in "${ALL_BRANCHES[@]}"; do
    if [[ "$b" == "HEAD" ]]; then
      continue
    fi
    if ! is_valid_branch "$b"; then
      log "WARNING: skipping branch with unsupported name: ${b}"
      continue
    fi
    SRC_BRANCHES+=("$b")
    DST_BRANCHES+=("$b")
  done
  if (( ${#SRC_BRANCHES[@]} == 0 )); then
    die "origin has no branches to mirror"
  fi
else
  REFSPECS=()
  for b in "${SRC_BRANCHES[@]}"; do
    REFSPECS+=("+refs/heads/${b}:refs/remotes/origin/${b}")
  done
  log "Fetching origin branch(es): ${SRC_BRANCHES[*]}"
  run_with_retry git "${FETCH_ARGS[@]}" origin "${REFSPECS[@]}" \
    || die "failed to fetch branch(es) from origin: ${SRC_BRANCHES[*]}"
fi

if [[ "$SYNC_TAGS" == "true" ]]; then
  log "Fetching origin tags..."
  run_with_retry git fetch --force origin "+refs/tags/*:refs/tags/*" \
    || die "failed to fetch tags from origin"
fi

SRC_SHAS=()
for b in "${SRC_BRANCHES[@]}"; do
  sha="$(git rev-parse "refs/remotes/origin/${b}")"
  SRC_SHAS+=("$sha")
  log "Resolved source ref refs/remotes/origin/${b} -> ${sha}"
done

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

  LFS_REFS=("${SRC_SHAS[@]}")
  if [[ "$SYNC_TAGS" == "true" ]]; then
    mapfile -t TAG_REFS < <(git for-each-ref --format='%(refname)' refs/tags)
    if (( ${#TAG_REFS[@]} > 0 )); then
      LFS_REFS+=("${TAG_REFS[@]}")
    fi
  fi

  log "Fetching Git LFS objects reachable from ${#LFS_REFS[@]} ref(s)..."
  run_with_retry git lfs fetch --all origin "${LFS_REFS[@]}" || die "failed to fetch Git LFS objects"

  log "Pushing Git LFS objects to ${TARGET_REPO}..."
  run_with_retry git lfs push --all "$TARGET_URL" "${LFS_REFS[@]}" || die "failed to push Git LFS objects"
fi

# Inspect current target branch tips for race-safe fast-forward checks.
TARGET_HEADS="$(run_with_retry git ls-remote --heads "$TARGET_URL")" \
  || die "failed to list branches on ${TARGET_URL}"

rejection_hint() {
  if [[ "$LAST_STDERR" == *"workflow"* ]]; then
    printf '%s' "the token lacks permission to update .github/workflows files; grant the 'workflow' scope (classic PAT) or 'Workflows: Read and write' (fine-grained PAT)"
  elif [[ "$1" == "tags" ]]; then
    printf '%s' "one or more tags already exist on the target with different objects (moved or recreated on the source); set force-tags: 'true' to overwrite them, or delete the stale tags on the target"
  else
    printf '%s' "the target branch has diverged from the source; investigate the target, then rerun with force-push: 'true' only for deliberate recovery"
  fi
}

BRANCH_RESULTS=()
FAILED_BRANCHES=()
FIRST_ACTION=""
FIRST_PREV=""

mirror_branch() {
  local src="$1"
  local dst="$2"
  local src_sha="$3"
  local target_sha=""
  local action=""

  target_sha="$(printf '%s\n' "$TARGET_HEADS" | awk -v ref="refs/heads/${dst}" '$2 == ref { print $1; exit }')"
  if [[ -n "$target_sha" ]]; then
    log "Current target refs/heads/${dst} -> ${target_sha}"
  else
    log "Target refs/heads/${dst} does not exist yet (initial push)"
  fi

  if [[ -n "$target_sha" && "$target_sha" == "$src_sha" ]]; then
    log "Target branch '${dst}' is already up to date at ${src_sha}; skipping branch push."
    action="up-to-date"
  elif [[ -n "$target_sha" ]] && git cat-file -e "${target_sha}^{commit}" 2>/dev/null && git merge-base --is-ancestor "$src_sha" "$target_sha"; then
    log "Target branch '${dst}' (${target_sha}) is already strictly ahead of ${src_sha}; skipping out-of-order push."
    action="skipped-ahead"
  else
    log "Pushing refs/remotes/origin/${src} -> refs/heads/${dst} on ${TARGET_REPO}..."
    if [[ "$FORCE_PUSH" == "true" && -n "$target_sha" ]]; then
      if GIT_LFS_SKIP_PUSH=1 run_with_retry git push --force-with-lease="refs/heads/${dst}:${target_sha}" "$TARGET_URL" "refs/remotes/origin/${src}:refs/heads/${dst}"; then
        action="force-pushed"
      fi
    else
      if GIT_LFS_SKIP_PUSH=1 run_with_retry git push "$TARGET_URL" "refs/remotes/origin/${src}:refs/heads/${dst}"; then
        action="pushed"
      fi
    fi
    if [[ -z "$action" ]]; then
      action="failed"
      if [[ "$LAST_REJECTED" == "true" ]]; then
        log "ERROR: push of '${dst}' was rejected: $(rejection_hint branch)"
      else
        log "ERROR: push of '${dst}' failed"
      fi
    fi
  fi

  BRANCH_RESULTS+=("${dst}=${action}")
  if [[ -z "$FIRST_ACTION" ]]; then
    FIRST_ACTION="$action"
    FIRST_PREV="$target_sha"
  fi
  if [[ "$action" == "failed" ]]; then
    FAILED_BRANCHES+=("$dst")
  fi
}

for i in "${!SRC_BRANCHES[@]}"; do
  mirror_branch "${SRC_BRANCHES[$i]}" "${DST_BRANCHES[$i]}" "${SRC_SHAS[$i]}"
done

# Tag sync (never deletes tags on the target).
TAG_COUNT=0
TAG_FAILED=false
if [[ "$SYNC_TAGS" == "true" ]]; then
  TAG_COUNT="$(git for-each-ref --format='%(refname)' refs/tags | wc -l | tr -d ' ')"
  if (( TAG_COUNT > 0 )); then
    TAG_PUSH_ARGS=(push)
    if [[ "$FORCE_TAGS" == "true" ]]; then
      TAG_PUSH_ARGS+=(--force)
      log "Syncing ${TAG_COUNT} tag(s) to ${TARGET_REPO} (force-tags enabled)..."
    else
      log "Syncing ${TAG_COUNT} tag(s) to ${TARGET_REPO}..."
    fi
    if ! GIT_LFS_SKIP_PUSH=1 run_with_retry git "${TAG_PUSH_ARGS[@]}" "$TARGET_URL" "refs/tags/*:refs/tags/*"; then
      TAG_FAILED=true
      if [[ "$LAST_REJECTED" == "true" ]]; then
        log "ERROR: tag push was rejected: $(rejection_hint tags)"
      else
        log "ERROR: tag push failed"
      fi
    fi
  else
    log "No tags to sync."
  fi
fi

RESULTS_CSV="$(IFS=,; printf '%s' "${BRANCH_RESULTS[*]}")"
set_output "branch-action" "$FIRST_ACTION"
set_output "source-sha" "${SRC_SHAS[0]}"
set_output "previous-target-sha" "$FIRST_PREV"
set_output "branch-results" "$RESULTS_CSV"
set_output "tag-count" "$TAG_COUNT"

log "Mirror summary: target=${TARGET_REPO} source_mode=${SOURCE_MODE} branches=${RESULTS_CSV} tags=${TAG_COUNT} force_tags=${FORCE_TAGS} sync_lfs=${SYNC_LFS}"

if (( ${#FAILED_BRANCHES[@]} > 0 )) || [[ "$TAG_FAILED" == "true" ]]; then
  die "mirror incomplete: failed branches=[${FAILED_BRANCHES[*]}] tag_push_failed=${TAG_FAILED}"
fi

log "Mirror complete."
