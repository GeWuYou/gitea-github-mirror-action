#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
MIRROR_SCRIPT="${REPO_ROOT}/scripts/mirror_to_github.sh"
ASKPASS_SCRIPT="${REPO_ROOT}/scripts/git_askpass.sh"

# Isolate from the CI job running these tests.
unset GITHUB_OUTPUT GITHUB_SERVER_URL GITHUB_REPOSITORY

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

# Runs the mirror script inside <dir> with the given VAR=value environment.
mirror_in() {
  local dir="$1"
  shift
  (cd "$dir" && env "$@" bash "$MIRROR_SCRIPT" >/dev/null 2>&1)
}

commit_file() {
  local work="$1" name="$2" content="$3"
  printf '%s\n' "$content" >> "${work}/${name}"
  git -C "$work" add "$name"
  git -C "$work" commit -m "$content" >/dev/null
}

# 8. Shallow checkout (fetch-depth: 1) is unshallowed before the first push
run_test_shallow_checkout() {
  local base
  base="$(make_repo_pair t8)"
  commit_file "${base}/work" a.txt one
  commit_file "${base}/work" a.txt two
  commit_file "${base}/work" a.txt three
  git -C "${base}/work" push -u origin main >/dev/null 2>&1
  git clone --depth 1 "file://${base}/origin.git" "${base}/shallow" >/dev/null 2>&1
  assert_eq "true" "$(git -C "${base}/shallow" rev-parse --is-shallow-repository)" "fixture is shallow"

  mirror_in "${base}/shallow" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_RETRY_COUNT=1

  assert_eq "$(git -C "${base}/origin.git" rev-parse main)" "$(git -C "${base}/target.git" rev-parse main)" "shallow main SHA"
  assert_eq "3" "$(git -C "${base}/target.git" rev-list --count main)" "target has full history"
  pass "shallow checkout is unshallowed and mirrors complete history"
}

# 9. Moved tag fails fast without retries; force-tags overwrites it
run_test_moved_tag() {
  local base
  base="$(make_repo_pair t9)"
  commit_file "${base}/work" a.txt c1
  git -C "${base}/work" tag v1
  git -C "${base}/work" push -u origin main v1 >/dev/null 2>&1
  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git"

  commit_file "${base}/work" a.txt c2
  git -C "${base}/work" tag -f v1 >/dev/null
  git -C "${base}/work" push -f origin main v1 >/dev/null 2>&1
  local c2
  c2="$(git -C "${base}/work" rev-parse HEAD)"

  local start=$SECONDS
  if mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
      MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_RETRY_COUNT=3; then
    fail "moved tag should fail without force-tags"
  fi
  if (( SECONDS - start >= 5 )); then
    fail "tag rejection was retried (took $((SECONDS - start))s)"
  fi
  assert_eq "$c2" "$(git -C "${base}/target.git" rev-parse main)" "branch still mirrored before tag failure"

  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_FORCE_TAGS=true
  assert_eq "$c2" "$(git -C "${base}/target.git" rev-parse 'v1^{commit}')" "force-tags moved v1"
  pass "moved tag fails fast without retries and force-tags overwrites it"
}

# 10. Step outputs are written to GITHUB_OUTPUT
run_test_outputs() {
  local base
  base="$(make_repo_pair t10)"
  commit_file "${base}/work" a.txt c1
  git -C "${base}/work" tag v1
  git -C "${base}/work" push -u origin main v1 >/dev/null 2>&1
  local sha out="${base}/out1"
  sha="$(git -C "${base}/work" rev-parse HEAD)"

  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" GITHUB_OUTPUT="$out"
  assert_eq "branch-action=pushed" "$(grep '^branch-action=' "$out")" "first branch-action"
  assert_eq "source-sha=${sha}" "$(grep '^source-sha=' "$out")" "source-sha"
  assert_eq "previous-target-sha=" "$(grep '^previous-target-sha=' "$out")" "previous-target-sha empty"
  assert_eq "branch-results=main=pushed" "$(grep '^branch-results=' "$out")" "branch-results"
  assert_eq "tag-count=1" "$(grep '^tag-count=' "$out")" "tag-count"

  out="${base}/out2"
  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" GITHUB_OUTPUT="$out" MIRROR_SYNC_TAGS=false
  assert_eq "branch-action=up-to-date" "$(grep '^branch-action=' "$out")" "second branch-action"
  assert_eq "previous-target-sha=${sha}" "$(grep '^previous-target-sha=' "$out")" "previous-target-sha set"
  assert_eq "tag-count=0" "$(grep '^tag-count=' "$out")" "tag-count without sync"
  pass "outputs report branch action, SHAs, results and tag count"
}

# 11. Multi-branch list and '*' modes; deletions are never propagated
run_test_multi_branch() {
  local base
  base="$(make_repo_pair t11)"
  commit_file "${base}/work" a.txt c1
  git -C "${base}/work" branch dev
  git -C "${base}/work" branch feature/x
  git -C "${base}/work" push -u origin main dev feature/x >/dev/null 2>&1

  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_BRANCHES="main, dev"
  assert_eq "dev main" "$(git -C "${base}/target.git" for-each-ref --format='%(refname:short)' refs/heads | sort | xargs)" "list mode branches"

  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_BRANCHES="*"
  assert_eq "dev feature/x main" "$(git -C "${base}/target.git" for-each-ref --format='%(refname:short)' refs/heads | sort | xargs)" "all mode branches"

  git -C "${base}/work" push origin --delete dev >/dev/null 2>&1
  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_BRANCHES="*"
  git -C "${base}/target.git" rev-parse --verify -q refs/heads/dev >/dev/null || fail "deleted source branch must survive on target"

  if mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
      MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_BRANCHES="* main"; then
    fail "'*' combined with names should fail"
  fi
  pass "multi-branch list and '*' modes mirror branches without propagating deletions"
}

# 12. Checkout-free mode via source-url and workflow environment
run_test_checkout_free() {
  local base
  base="$(make_repo_pair t12)"
  commit_file "${base}/work" a.txt c1
  git -C "${base}/work" tag v1
  git -C "${base}/work" push -u origin main v1 >/dev/null 2>&1
  local nogit="${base}/nogit" runner_tmp="${base}/runner-tmp"
  mkdir -p "$nogit" "$runner_tmp"

  mirror_in "$nogit" MIRROR_TARGET_REPO=GeWuYou/test-repo RUNNER_TEMP="$runner_tmp" \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_SOURCE_URL="file://${base}/origin.git"
  assert_eq "$(git -C "${base}/origin.git" rev-parse main)" "$(git -C "${base}/target.git" rev-parse main)" "source-url main SHA"
  assert_eq "v1" "$(git -C "${base}/target.git" tag -l)" "source-url tags"
  if [[ -n "$(find "$runner_tmp" -maxdepth 1 -name 'gh-mirror-*')" ]]; then
    fail "ephemeral bare repository was not cleaned up"
  fi

  commit_file "${base}/work" a.txt c2
  git -C "${base}/work" push origin main >/dev/null 2>&1
  mirror_in "$nogit" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" GITHUB_SERVER_URL="file://${base}" GITHUB_REPOSITORY=origin
  assert_eq "$(git -C "${base}/origin.git" rev-parse main)" "$(git -C "${base}/target.git" rev-parse main)" "auto-detected source main SHA"

  if mirror_in "$nogit" MIRROR_TARGET_REPO=GeWuYou/test-repo MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git"; then
    fail "missing checkout and source should fail"
  fi
  if mirror_in "$nogit" MIRROR_TARGET_REPO=GeWuYou/test-repo MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
      MIRROR_SOURCE_URL="https://user:secret@gitea.example.com/o/r.git"; then
    fail "source-url with credentials should fail"
  fi

  if command -v git-lfs >/dev/null 2>&1; then
    git -C "${base}/work" lfs install --local >/dev/null 2>&1
    git -C "${base}/work" lfs track "*.bin" >/dev/null 2>&1
    printf 'bare-lfs-payload\n' > "${base}/work/blob.bin"
    git -C "${base}/work" add .gitattributes blob.bin
    git -C "${base}/work" commit -m lfs >/dev/null
    git -C "${base}/work" push origin main >/dev/null 2>&1
    mirror_in "$nogit" MIRROR_TARGET_REPO=GeWuYou/test-repo MIRROR_RETRY_COUNT=1 MIRROR_SYNC_LFS=true \
      MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_SOURCE_URL="file://${base}/origin.git"
    if [[ -z "$(find "${base}/target.git/lfs/objects" -type f 2>/dev/null)" ]]; then
      fail "checkout-free mode did not transfer LFS objects"
    fi
  fi
  pass "checkout-free mode mirrors from source-url or the workflow repository"
}

# 13. askpass hands each token only to its exact host
run_test_askpass_hosts() {
  local dir="${TEST_ROOT}/askpass"
  mkdir -p "$dir"
  install -m 700 "$ASKPASS_SCRIPT" "${dir}/askpass.sh"
  printf 'github.com\n' > "${dir}/target_host"
  printf 'GHTOKEN\n' > "${dir}/gh_token"
  printf 'gitea.example.com\n' > "${dir}/origin_host"
  printf 'SRCTOKEN\n' > "${dir}/src_token"
  local ap="${dir}/askpass.sh"

  assert_eq "x-access-token" "$("$ap" "Username for 'https://github.com': ")" "github username"
  assert_eq "GHTOKEN" "$("$ap" "Password for 'https://x-access-token@github.com': ")" "github password"
  assert_eq "GHTOKEN" "$("$ap" 'Password for "https://github.com/o/r.git/info/lfs"')" "github lfs prompt"
  assert_eq "gitea-actions" "$("$ap" "Username for 'https://gitea.example.com': ")" "gitea username"
  assert_eq "SRCTOKEN" "$("$ap" "Password for 'https://gitea-actions@gitea.example.com:3000': ")" "gitea password"
  assert_eq "" "$("$ap" "Password for 'https://github.company.lan': ")" "lookalike host gets nothing"
  assert_eq "" "$("$ap" "Password for 'https://evil.example/github.com': ")" "host in path gets nothing"

  printf 'github.example.com\n' > "${dir}/target_host"
  assert_eq "" "$("$ap" "Password for 'https://github.com': ")" "github.com gets nothing for GHES target"
  assert_eq "GHTOKEN" "$("$ap" "Password for 'https://github.example.com': ")" "GHES host gets token"
  pass "askpass hands tokens only to exact target and source hosts"
}

# 14. github-server-url validation
run_test_server_url_validation() {
  local base
  base="$(make_repo_pair t14)"
  commit_file "${base}/work" a.txt c1
  git -C "${base}/work" push -u origin main >/dev/null 2>&1
  local bad
  for bad in "http://github.com" "https://user:pw@github.example.com" "github.example.com"; do
    if mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo MIRROR_GITHUB_TOKEN=x \
        MIRROR_GITHUB_SERVER_URL="$bad"; then
      fail "github-server-url '${bad}' should be rejected"
    fi
  done
  pass "github-server-url rejects non-https and credential-bearing URLs"
}

# 15. Early up-to-date short-circuit skips git-lfs completely
run_test_up_to_date_shortcircuit_skips_lfs() {
  local base
  base="$(make_repo_pair t15)"
  commit_file "${base}/work" a.txt c1
  git -C "${base}/work" tag -a v0.1.0 -m "v0.1.0"
  git -C "${base}/work" push -u origin main --tags >/dev/null 2>&1
  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_SYNC_TAGS=true

  # Put a failing spy git-lfs on PATH; up-to-date mirror must short-circuit without calling it.
  local spy_bin="${base}/spy-bin"
  local spy_log="${base}/lfs.log"
  mkdir -p "$spy_bin"
  cat > "${spy_bin}/git-lfs" <<SPY
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${spy_log}"
exit 99
SPY
  chmod +x "${spy_bin}/git-lfs"

  local out="${base}/out"
  mirror_in "${base}/work" PATH="${spy_bin}:${PATH}" GITHUB_OUTPUT="$out" \
    MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_SYNC_TAGS=true MIRROR_SYNC_LFS=true MIRROR_RETRY_COUNT=1

  assert_eq "branch-action=up-to-date" "$(grep '^branch-action=' "$out")" "shortcircuit branch-action"
  assert_eq "tag-count=1" "$(grep '^tag-count=' "$out")" "shortcircuit tag-count"
  if [[ -s "$spy_log" ]]; then
    fail "git-lfs should not be invoked when branches and tags are already up to date"
  fi
  pass "up-to-date branches and tags short-circuit without invoking git-lfs"
}

# 16. Incremental LFS skips non-LFS commits, pushes only new OIDs on LFS commits, and honors lfs-full-resync
run_test_incremental_lfs_delta() {
  local base
  base="$(make_repo_pair t16)"
  local old_oid="1111111111111111111111111111111111111111111111111111111111111111"
  local new_oid="2222222222222222222222222222222222222222222222222222222222222222"

  # Commit 1 with historical LFS pointer blob + tag v0.1.0 mirrored to target
  printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize 1234\n' "$old_oid" > "${base}/work/old.mp4"
  git -C "${base}/work" add old.mp4
  git -C "${base}/work" commit -m "historical lfs" >/dev/null
  git -C "${base}/work" tag v0.1.0
  git -C "${base}/work" push -u origin main --tags >/dev/null 2>&1
  mirror_in "${base}/work" MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" MIRROR_SYNC_TAGS=true MIRROR_SYNC_LFS=false

  local spy_bin="${base}/spy-bin"
  local spy_log="${base}/lfs.log"
  mkdir -p "$spy_bin"
  cat > "${spy_bin}/git-lfs" <<SPY
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${spy_log}"
exit 0
SPY
  chmod +x "${spy_bin}/git-lfs"

  # Commit 2: normal code commit (no LFS pointer changes) + new tag v0.2.0
  commit_file "${base}/work" code.txt "regular change"
  git -C "${base}/work" tag v0.2.0
  git -C "${base}/work" push origin main --tags >/dev/null 2>&1

  mirror_in "${base}/work" PATH="${spy_bin}:${PATH}" \
    MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_SYNC_TAGS=true MIRROR_SYNC_LFS=true MIRROR_RETRY_COUNT=1

  assert_eq "$(git -C "${base}/origin.git" rev-parse main)" "$(git -C "${base}/target.git" rev-parse main)" "non-LFS delta main SHA"
  assert_eq "$(git -C "${base}/origin.git" rev-parse v0.2.0)" "$(git -C "${base}/target.git" rev-parse v0.2.0)" "non-LFS delta tag"
  if [[ -s "$spy_log" ]]; then
    fail "git-lfs should not run on non-LFS delta commits (log: $(cat "$spy_log"))"
  fi

  # Commit 3: adds a new LFS pointer blob -> must invoke push --object-id ONLY for new_oid (no --all)
  printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize 5678\n' "$new_oid" > "${base}/work/new.mp4"
  git -C "${base}/work" add new.mp4
  git -C "${base}/work" commit -m "new lfs asset" >/dev/null
  local c3_sha
  c3_sha="$(git -C "${base}/work" rev-parse HEAD)"
  git -C "${base}/work" push origin main >/dev/null 2>&1

  mirror_in "${base}/work" PATH="${spy_bin}:${PATH}" \
    MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_SYNC_TAGS=true MIRROR_SYNC_LFS=true MIRROR_RETRY_COUNT=1

  grep -q "^fetch origin ${c3_sha}$" "$spy_log" || fail "expected delta lfs fetch for ${c3_sha}, got: $(cat "$spy_log")"
  grep -q "^push --object-id file://${base}/target.git ${new_oid}$" "$spy_log" || fail "expected delta lfs push --object-id ${new_oid}, got: $(cat "$spy_log")"
  if grep -q -- "--all" "$spy_log" || grep -q "$old_oid" "$spy_log"; then
    fail "incremental LFS must not pass --all or historical OID (got: $(cat "$spy_log"))"
  fi

  # Explicit lfs-full-resync=true forces --all even when branch/tags are up to date
  : > "$spy_log"
  mirror_in "${base}/work" PATH="${spy_bin}:${PATH}" \
    MIRROR_TARGET_REPO=GeWuYou/test-repo \
    MIRROR_TARGET_URL_OVERRIDE="file://${base}/target.git" \
    MIRROR_SYNC_TAGS=true MIRROR_SYNC_LFS=true MIRROR_LFS_FULL_RESYNC=true MIRROR_RETRY_COUNT=1

  grep -q "^fetch --all origin " "$spy_log" || fail "lfs-full-resync must call git lfs fetch --all"
  grep -q "^push --all file://${base}/target.git " "$spy_log" || fail "lfs-full-resync must call git lfs push --all"
  pass "incremental LFS skips non-LFS deltas, pushes only new OIDs, and supports lfs-full-resync"
}

run_test_initial_push
run_test_fast_forward
run_test_out_of_order_ahead
run_test_tag_trigger_preserves_main
run_test_diverged_and_force
run_test_validation
run_test_lfs_sync
run_test_shallow_checkout
run_test_moved_tag
run_test_outputs
run_test_multi_branch
run_test_checkout_free
run_test_askpass_hosts
run_test_server_url_validation
run_test_up_to_date_shortcircuit_skips_lfs
run_test_incremental_lfs_delta

printf 'All %d offline mirror tests passed.\n' "$PASS_COUNT"
