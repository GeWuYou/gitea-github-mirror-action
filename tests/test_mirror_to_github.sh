#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
MIRROR_SCRIPT="${REPO_ROOT}/scripts/mirror_to_github.sh"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS [%d]: %s\n' "$PASS_COUNT" "$1"
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local label="$3"
  if [[ "$expected" != "$actual" ]]; then
    fail "${label}: expected '${expected}', got '${actual}'"
  fi
}

make_repo_pair() {
  local name="$1"
  local base="${TEST_ROOT}/${name}"
  mkdir -p "$base"
  git init --bare --initial-branch=main "${base}/origin.git" >/dev/null 2>&1
  git init --bare --initial-branch=main "${base}/target.git" >/dev/null 2>&1
  git clone "${base}/origin.git" "${base}/work" >/dev/null 2>&1
  git -C "${base}/work" config user.name "Mirror Test"
  git -C "${base}/work" config user.email "mirror-test@example.com"
  printf '%s' "$base"
}

# 1. Initial push to empty bare repo (main + 2 tags)
run_test_initial_push() {
  local base
  base="$(make_repo_pair t1)"
  printf 'hello\n' > "${base}/work/README.md"
  git -C "${base}/work" add README.md
  git -C "${base}/work" commit -m "init" >/dev/null
  git -C "${base}/work" tag v0.1.0
  printf 'world\n' >> "${base}/work/README.md"
  git -C "${base}/work" commit -am "second" >/dev/null
  git -C "${base}/work" tag -a v0.2.0 -m "release 0.2.0"
  git -C "${base}/work" push -u origin main --tags >/dev/null 2>&1

  local runner_tmp="${base}/runner-tmp"
  mkdir -p "$runner_tmp"

  (
    cd "${base}/work"
    RUNNER_TEMP="$runner_tmp" \
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_GITHUB_TOKEN="ghp_dummy_secret_value_for_hygiene_test" \
    MIRROR_SOURCE_TOKEN="gitea_dummy_source_token" \
    MIRROR_SYNC_TAGS="true" \
    MIRROR_SYNC_LFS="false" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  )

  local origin_sha target_sha tag_count
  origin_sha="$(git -C "${base}/origin.git" rev-parse refs/heads/main)"
  target_sha="$(git -C "${base}/target.git" rev-parse refs/heads/main)"
  tag_count="$(git -C "${base}/target.git" tag -l | wc -l | tr -d ' ')"
  assert_eq "$origin_sha" "$target_sha" "initial push main SHA"
  assert_eq "2" "$tag_count" "initial push tag count"

  # Security hygiene: zero token residue in .git/config and zero temp dir leftovers
  if grep -q "ghp_dummy_secret_value_for_hygiene_test" "${base}/work/.git/config"; then
    fail "token leaked into .git/config"
  fi
  if [[ -n "$(find "$runner_tmp" -maxdepth 1 -name 'gh-mirror-*')" ]]; then
    fail "temporary askpass directory was not cleaned up"
  fi
  pass "initial push (main + tags) and credential hygiene"
}

# 2. Fast-forward push after new commit
run_test_fast_forward() {
  local base
  base="$(make_repo_pair t2)"
  printf 'v1\n' > "${base}/work/file.txt"
  git -C "${base}/work" add file.txt
  git -C "${base}/work" commit -m "c1" >/dev/null
  git -C "${base}/work" push -u origin main >/dev/null 2>&1

  (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  )

  printf 'v2\n' >> "${base}/work/file.txt"
  git -C "${base}/work" commit -am "c2" >/dev/null
  git -C "${base}/work" push origin main >/dev/null 2>&1

  (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  )

  assert_eq \
    "$(git -C "${base}/origin.git" rev-parse refs/heads/main)" \
    "$(git -C "${base}/target.git" rev-parse refs/heads/main)" \
    "fast-forward main SHA"
  pass "fast-forward push after new commit"
}

# 3. Out-of-order concurrent run: target already strictly ahead
run_test_out_of_order_ahead() {
  local base
  base="$(make_repo_pair t3)"
  printf 'c1\n' > "${base}/work/a.txt"
  git -C "${base}/work" add a.txt
  git -C "${base}/work" commit -m "c1" >/dev/null
  local c1
  c1="$(git -C "${base}/work" rev-parse HEAD)"
  printf 'c2\n' >> "${base}/work/a.txt"
  git -C "${base}/work" commit -am "c2" >/dev/null
  local c2
  c2="$(git -C "${base}/work" rev-parse HEAD)"
  git -C "${base}/work" push -u origin main >/dev/null 2>&1

  # Target already has c2, while origin temporarily points to older c1 (simulating stale runner).
  git -C "${base}/work" push "file://${base}/target.git" "${c2}:refs/heads/main" >/dev/null 2>&1
  git -C "${base}/origin.git" update-ref refs/heads/main "$c1"

  (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  )

  assert_eq "$c2" "$(git -C "${base}/target.git" rev-parse refs/heads/main)" "ahead target preserved"
  pass "out-of-order run skips cleanly without rolling back ahead target"
}

# 4. Tag-triggered checkout on non-main commit must NOT overwrite main with detached tag
run_test_tag_trigger_preserves_main() {
  local base
  base="$(make_repo_pair t4)"
  printf 'main1\n' > "${base}/work/a.txt"
  git -C "${base}/work" add a.txt
  git -C "${base}/work" commit -m "main1" >/dev/null
  git -C "${base}/work" push -u origin main >/dev/null 2>&1
  local main_sha
  main_sha="$(git -C "${base}/work" rev-parse HEAD)"

  git -C "${base}/work" checkout -b side >/dev/null 2>&1
  printf 'side1\n' > "${base}/work/side.txt"
  git -C "${base}/work" add side.txt
  git -C "${base}/work" commit -m "side1" >/dev/null
  git -C "${base}/work" tag side-tag-v1
  git -C "${base}/work" push origin side-tag-v1 >/dev/null 2>&1
  git -C "${base}/work" checkout --detach side-tag-v1 >/dev/null 2>&1

  (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  )

  assert_eq "$main_sha" "$(git -C "${base}/target.git" rev-parse refs/heads/main)" "main unaffected by side tag"
  assert_eq "$(git -C "${base}/work" rev-parse side-tag-v1)" "$(git -C "${base}/target.git" rev-parse refs/tags/side-tag-v1)" "side tag pushed"
  pass "tag-triggered checkout pushes origin/main plus tags without overwriting main"
}

# 5. Diverged non-fast-forward target rejected by default, allowed with force-push=true
run_test_diverged_and_force() {
  local base
  base="$(make_repo_pair t5)"
  printf 'base\n' > "${base}/work/a.txt"
  git -C "${base}/work" add a.txt
  git -C "${base}/work" commit -m "base" >/dev/null
  git -C "${base}/work" push -u origin main >/dev/null 2>&1
  git -C "${base}/work" push "file://${base}/target.git" main:main >/dev/null 2>&1

  # Create divergent commit directly in target via temporary clone
  git clone "${base}/target.git" "${base}/target-work" >/dev/null 2>&1
  git -C "${base}/target-work" config user.name "Other"
  git -C "${base}/target-work" config user.email "other@example.com"
  printf 'diverge\n' > "${base}/target-work/other.txt"
  git -C "${base}/target-work" add other.txt
  git -C "${base}/target-work" commit -m "diverge" >/dev/null
  git -C "${base}/target-work" push origin main >/dev/null 2>&1

  # Advance origin on a different branch commit
  printf 'origin2\n' > "${base}/work/origin2.txt"
  git -C "${base}/work" add origin2.txt
  git -C "${base}/work" commit -m "origin2" >/dev/null
  git -C "${base}/work" push origin main >/dev/null 2>&1

  if (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_RETRY_COUNT="1" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  ); then
    fail "diverged non-force push should have failed"
  fi

  (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_RETRY_COUNT="1" \
    MIRROR_FORCE_PUSH="true" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  )

  assert_eq \
    "$(git -C "${base}/origin.git" rev-parse refs/heads/main)" \
    "$(git -C "${base}/target.git" rev-parse refs/heads/main)" \
    "force-push reconciled diverged target"
  pass "diverged push rejected without force-push and succeeds with force-push=true"
}

# 6. Input validation fail-closed & temp cleanup on failure
run_test_validation() {
  local base
  base="$(make_repo_pair t6)"
  printf 'x\n' > "${base}/work/x.txt"
  git -C "${base}/work" add x.txt
  git -C "${base}/work" commit -m "x" >/dev/null
  git -C "${base}/work" push -u origin main >/dev/null 2>&1

  # Missing token for real HTTPS target
  if (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_GITHUB_TOKEN="" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  ); then
    fail "missing github-token should fail closed"
  fi

  # Invalid target-repo format
  if (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/bad;repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  ); then
    fail "invalid target-repo should fail closed"
  fi

  # Invalid boolean
  if (
    cd "${base}/work"
    MIRROR_TARGET_REPO="GeWuYou/test-repo" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_SYNC_LFS="yes" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  ); then
    fail "invalid sync-lfs boolean should fail closed"
  fi

  pass "input validation fails closed on missing token and malformed arguments"
}

# 7. Git LFS path (if git-lfs installed locally)
run_test_lfs_sync() {
  if ! command -v git-lfs >/dev/null 2>&1; then
    printf 'SKIP: git-lfs not installed locally\n'
    return 0
  fi

  local base
  base="$(make_repo_pair t7)"
  git -C "${base}/work" lfs install --local >/dev/null 2>&1
  git -C "${base}/work" lfs track "*.bin" >/dev/null 2>&1
  printf 'binary-lfs-payload-1234567890\n' > "${base}/work/sample.bin"
  git -C "${base}/work" add .gitattributes sample.bin
  git -C "${base}/work" commit -m "add lfs object" >/dev/null
  git -C "${base}/work" push -u origin main >/dev/null 2>&1

  # Fresh shallow-like clone without LFS blobs cached locally
  git clone "${base}/origin.git" "${base}/ci-checkout" >/dev/null 2>&1
  rm -rf "${base}/ci-checkout/.git/lfs/objects"

  (
    cd "${base}/ci-checkout"
    MIRROR_TARGET_REPO="GeWuYou/test-lfs" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_SYNC_TAGS="true" \
    MIRROR_SYNC_LFS="true" \
    MIRROR_RETRY_COUNT="1" \
    bash "$MIRROR_SCRIPT" >/dev/null 2>&1
  )

  assert_eq \
    "$(git -C "${base}/origin.git" rev-parse refs/heads/main)" \
    "$(git -C "${base}/target.git" rev-parse refs/heads/main)" \
    "LFS repo main SHA"

  local target_lfs_count
  target_lfs_count="$(find "${base}/target.git/lfs/objects" -type f 2>/dev/null | wc -l | tr -d ' ')"
  if (( target_lfs_count < 1 )); then
    fail "expected at least 1 LFS object in target bare repo"
  fi
  pass "Git LFS fetch and push transfers binary objects to target repo"
}

run_test_initial_push
run_test_fast_forward
run_test_out_of_order_ahead
run_test_tag_trigger_preserves_main
run_test_diverged_and_force
run_test_validation
run_test_lfs_sync

printf 'All %d offline mirror tests passed.\n' "$PASS_COUNT"
