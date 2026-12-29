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
LFS_FULL_RESYNC="${MIRROR_LFS_FULL_RESYNC:-false}"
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
validate_bool "lfs-full-resync" "$LFS_FULL_RESYNC"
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

# Inspect current target branch tips (and tags when syncing tags) before LFS work so
# already up-to-date mirrors short-circuit cleanly and LFS only inspects delta commits.
TARGET_HEADS="$(run_with_retry git ls-remote --heads "$TARGET_URL")" \
  || die "failed to list branches on ${TARGET_URL}"

TARGET_TAGS=""
if [[ "$SYNC_TAGS" == "true" ]]; then
  TARGET_TAGS="$(run_with_retry git ls-remote --tags "$TARGET_URL")" \
    || die "failed to list tags on ${TARGET_URL}"
fi

declare -A TARGET_HEAD_MAP=()
EXISTING_TARGET_SHAS=()
while IFS=$'\t' read -r sha ref; do
  [[ -n "${sha:-}" && -n "${ref:-}" ]] || continue
  TARGET_HEAD_MAP["$ref"]="$sha"
  if git cat-file -e "${sha}^{commit}" 2>/dev/null; then
    EXISTING_TARGET_SHAS+=("$sha")
  fi
done <<< "$TARGET_HEADS"

declare -A TARGET_TAG_MAP=()
if [[ "$SYNC_TAGS" == "true" && -n "$TARGET_TAGS" ]]; then
  while IFS=$'\t' read -r sha ref; do
    [[ -n "${sha:-}" && -n "${ref:-}" ]] || continue
    [[ "$ref" == *'^{}' ]] && continue
    TARGET_TAG_MAP["$ref"]="$sha"
  done <<< "$TARGET_TAGS"
fi

BRANCH_PRE_ACTIONS=()
ANY_BRANCH_NEEDS_PUSH=false
NEEDS_FULL_LFS=false
DELTA_RANGES=()
DELTA_BRANCH_SHAS=()

for i in "${!SRC_BRANCHES[@]}"; do
  dst="${DST_BRANCHES[$i]}"
  src_sha="${SRC_SHAS[$i]}"
  target_sha="${TARGET_HEAD_MAP["refs/heads/${dst}"]:-}"

  if [[ -n "$target_sha" && "$target_sha" == "$src_sha" ]]; then
    BRANCH_PRE_ACTIONS+=("up-to-date")
  elif [[ -n "$target_sha" && "$FORCE_PUSH" == "false" ]] \
      && git cat-file -e "${target_sha}^{commit}" 2>/dev/null \
      && git merge-base --is-ancestor "$src_sha" "$target_sha"; then
    BRANCH_PRE_ACTIONS+=("skipped-ahead")
  else
    BRANCH_PRE_ACTIONS+=("")
    ANY_BRANCH_NEEDS_PUSH=true
    if [[ -z "$target_sha" ]]; then
      NEEDS_FULL_LFS=true
    elif git cat-file -e "${target_sha}^{commit}" 2>/dev/null; then
      DELTA_RANGES+=("${target_sha}..${src_sha}")
      DELTA_BRANCH_SHAS+=("$src_sha")
    else
      NEEDS_FULL_LFS=true
    fi
  fi
done

TAG_COUNT=0
ANY_TAG_NEEDS_PUSH=false
MISSING_OR_CHANGED_TAG_REFS=()
if [[ "$SYNC_TAGS" == "true" ]]; then
  mapfile -t LOCAL_TAG_LINES < <(git for-each-ref --format='%(objectname) %(refname)' refs/tags)
  TAG_COUNT="${#LOCAL_TAG_LINES[@]}"
  for line in "${LOCAL_TAG_LINES[@]}"; do
    [[ -n "$line" ]] || continue
    local_tag_sha="${line%% *}"
    local_tag_ref="${line#* }"
    remote_tag_sha="${TARGET_TAG_MAP["$local_tag_ref"]:-}"
    if [[ "$remote_tag_sha" != "$local_tag_sha" ]]; then
      ANY_TAG_NEEDS_PUSH=true
      MISSING_OR_CHANGED_TAG_REFS+=("$local_tag_ref")
    fi
  done
fi

# Early short-circuit when every mirrored branch and tag already matches the target.
if [[ "$ANY_BRANCH_NEEDS_PUSH" == "false" && "$ANY_TAG_NEEDS_PUSH" == "false" && "$LFS_FULL_RESYNC" == "false" ]]; then
  BRANCH_RESULTS=()
  FIRST_ACTION=""
  FIRST_PREV=""
  for i in "${!SRC_BRANCHES[@]}"; do
    dst="${DST_BRANCHES[$i]}"
    action="${BRANCH_PRE_ACTIONS[$i]}"
    target_sha="${TARGET_HEAD_MAP["refs/heads/${dst}"]:-}"
    if [[ "$action" == "up-to-date" ]]; then
      log "Target branch '${dst}' is already up to date at ${SRC_SHAS[$i]}; skipping branch push."
    else
      log "Target branch '${dst}' (${target_sha}) is already strictly ahead of ${SRC_SHAS[$i]}; skipping out-of-order push."
    fi
    BRANCH_RESULTS+=("${dst}=${action}")
    if [[ -z "$FIRST_ACTION" ]]; then
      FIRST_ACTION="$action"
      FIRST_PREV="$target_sha"
    fi
  done

  RESULTS_CSV="$(IFS=,; printf '%s' "${BRANCH_RESULTS[*]}")"
  set_output "branch-action" "$FIRST_ACTION"
  set_output "source-sha" "${SRC_SHAS[0]}"
  set_output "previous-target-sha" "$FIRST_PREV"
  set_output "branch-results" "$RESULTS_CSV"
  set_output "tag-count" "$TAG_COUNT"
  log "Target is already up to date (branches and tags match); skipping LFS and push."
  log "Mirror summary: target=${TARGET_REPO} source_mode=${SOURCE_MODE} branches=${RESULTS_CSV} tags=${TAG_COUNT} force_tags=${FORCE_TAGS} sync_lfs=${SYNC_LFS}"
  log "Mirror complete."
  exit 0
fi

ensure_git_lfs() {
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
}

# Scan a set of commit revision args (e.g. old..new or commit --not base...) for Git LFS v1
# pointer blobs introduced by those commits. Emits unique 64-hex sha256 OIDs on stdout.
extract_delta_lfs_oids() {
  local blob_list="${TMPDIR_WORK}/delta_blobs.txt"
  local small_blobs="${TMPDIR_WORK}/small_blobs.txt"
  git rev-list --objects "$@" \
    | awk 'NF >= 2 { print $1 }' \
    | sort -u > "$blob_list"
  if [[ ! -s "$blob_list" ]]; then
    return 0
  fi
  git cat-file --batch-check='%(objectname) %(objecttype) %(objectsize)' < "$blob_list" \
    | awk '$2 == "blob" && $3 > 0 && $3 <= 1024 { print $1 }' > "$small_blobs"
  if [[ ! -s "$small_blobs" ]]; then
    return 0
  fi
  git cat-file --batch < "$small_blobs" | awk '
    /^[0-9a-f]{40} blob [0-9]+$/ { in_lfs = 0; next }
    $0 == "version https://git-lfs.github.com/spec/v1" { in_lfs = 1; next }
    in_lfs && /^oid sha256:[0-9a-f]{64}$/ {
      sub(/^oid sha256:/, "", $0)
      print $0
      in_lfs = 0
    }
  ' | sort -u
}

# Optional Git LFS sync BEFORE pushing Git refs.
if [[ "$SYNC_LFS" == "true" ]]; then
  if [[ "$LFS_FULL_RESYNC" == "true" || "$NEEDS_FULL_LFS" == "true" ]]; then
    ensure_git_lfs
    LFS_REFS=("${SRC_SHAS[@]}")
    if [[ "$SYNC_TAGS" == "true" ]]; then
      mapfile -t TAG_REFS < <(git for-each-ref --format='%(refname)' refs/tags)
      if (( ${#TAG_REFS[@]} > 0 )); then
        LFS_REFS+=("${TAG_REFS[@]}")
      fi
    fi
    log "Fetching Git LFS objects reachable from ${#LFS_REFS[@]} ref(s) (full sync)..."
    run_with_retry git lfs fetch --all origin "${LFS_REFS[@]}" || die "failed to fetch Git LFS objects"
    log "Pushing Git LFS objects to ${TARGET_REPO} (full sync)..."
    run_with_retry git lfs push --all "$TARGET_URL" "${LFS_REFS[@]}" || die "failed to push Git LFS objects"
  else
    DELTA_EXTRA_TAG_COMMITS=()
    for tag_ref in "${MISSING_OR_CHANGED_TAG_REFS[@]}"; do
      tag_commit="$(git rev-parse "${tag_ref}^{commit}" 2>/dev/null || true)"
      if [[ -z "$tag_commit" ]]; then
        continue
      fi
      covered=false
      for existing_sha in "${EXISTING_TARGET_SHAS[@]}"; do
        if git merge-base --is-ancestor "$tag_commit" "$existing_sha" 2>/dev/null; then
          covered=true
          break
        fi
      done
      if [[ "$covered" == "false" ]]; then
        for delta_sha in "${DELTA_BRANCH_SHAS[@]}"; do
          if git merge-base --is-ancestor "$tag_commit" "$delta_sha" 2>/dev/null; then
            covered=true
            break
          fi
        done
      fi
      if [[ "$covered" == "false" ]]; then
        DELTA_EXTRA_TAG_COMMITS+=("$tag_commit")
      fi
    done

    NEW_LFS_OIDS=()
    DELTA_COMMIT_ARGS=()
    if (( ${#DELTA_RANGES[@]} > 0 )); then
      DELTA_COMMIT_ARGS+=("${DELTA_RANGES[@]}")
    fi
    if (( ${#DELTA_EXTRA_TAG_COMMITS[@]} > 0 )); then
      DELTA_COMMIT_ARGS+=("${DELTA_EXTRA_TAG_COMMITS[@]}")
      if (( ${#EXISTING_TARGET_SHAS[@]} > 0 )); then
        DELTA_COMMIT_ARGS+=(--not "${EXISTING_TARGET_SHAS[@]}")
      fi
    fi

    if (( ${#DELTA_COMMIT_ARGS[@]} > 0 )); then
      mapfile -t NEW_LFS_OIDS < <(extract_delta_lfs_oids "${DELTA_COMMIT_ARGS[@]}")
    fi

    if (( ${#NEW_LFS_OIDS[@]} == 0 )); then
      log "No Git LFS pointer changes in mirrored delta; skipping git-lfs fetch/push."
    else
      ensure_git_lfs
      mapfile -t DELTA_COMMITS < <(git rev-list "${DELTA_COMMIT_ARGS[@]}")
      log "Fetching Git LFS objects for ${#NEW_LFS_OIDS[@]} new OID(s) across ${#DELTA_COMMITS[@]} delta commit(s)..."
      run_with_retry git lfs fetch origin "${DELTA_COMMITS[@]}" || die "failed to fetch delta Git LFS objects"
      log "Pushing ${#NEW_LFS_OIDS[@]} delta Git LFS object(s) to ${TARGET_REPO}..."
      run_with_retry git lfs push --object-id "$TARGET_URL" "${NEW_LFS_OIDS[@]}" || die "failed to push delta Git LFS objects"
    fi
  fi
fi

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
