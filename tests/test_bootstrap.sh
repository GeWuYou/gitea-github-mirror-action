#!/usr/bin/env bash
# Offline tests for scripts/bootstrap-github-mirror.sh using a stub `gh`.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BOOTSTRAP="${REPO_ROOT}/scripts/bootstrap-github-mirror.sh"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS_COUNT=0
RELEASE_SHA="1111111111111111111111111111111111111111"
PINNED_SHA="2222222222222222222222222222222222222222"

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS [%d]: %s\n' "$PASS_COUNT" "$1"
}

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

assert_contains() {
  local haystack="$1" needle="$2" label="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf '%s\n' "$haystack" >&2
    fail "${label}: missing '${needle}'"
  fi
}

assert_not_contains() {
  local haystack="$1" needle="$2" label="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf '%s\n' "$haystack" >&2
    fail "${label}: unexpected '${needle}'"
  fi
}

mkdir -p "${TEST_ROOT}/bin"
cat > "${TEST_ROOT}/bin/gh" <<EOF
#!/usr/bin/env bash
printf 'GH_HOST=%s %s\n' "\${GH_HOST:-}" "\$*" >> "\${GH_LOG}"
case "\$*" in
  "api user --jq .login") echo stub-user ;;
  "repo view "*) exit 1 ;;
  "repo create "*) ;;
  "api -X PUT "*) ;;
  "api repos/GeWuYou/gitea-github-mirror-action/releases/latest --jq .tag_name") echo v1.1.0 ;;
  "api repos/GeWuYou/gitea-github-mirror-action/commits/v1.1.0 --jq .sha") echo ${RELEASE_SHA} ;;
  *) exit 1 ;;
esac
EOF
chmod +x "${TEST_ROOT}/bin/gh"
export PATH="${TEST_ROOT}/bin:${PATH}"

validate_yaml() {
  local file="$1"
  if python3 -c 'import yaml' >/dev/null 2>&1; then
    python3 - "$file" <<'PY' || fail "generated workflow is not valid YAML: $file"
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
assert "jobs" in doc and "mirror" in doc["jobs"], "missing jobs.mirror"
PY
  fi
}

# 1. Default run creates the repo, disables Actions and pins the latest release commit
test_default_run() {
  export GH_LOG="${TEST_ROOT}/gh1.log"
  local out
  out="$(bash "$BOOTSTRAP" demo 2>/dev/null)"
  assert_contains "$out" "uses: https://github.com/GeWuYou/gitea-github-mirror-action@${RELEASE_SHA} # v1.1.0" "release pin"
  assert_contains "$out" "target-repo: stub-user/demo" "owner from gh user"
  assert_contains "$out" "runs-on: ubuntu-latest" "default runner"
  assert_contains "$out" "cron: '17 3 * * *'" "default schedule"
  assert_contains "$out" "branches: [main]" "default trigger branch"
  assert_contains "$out" "actions/checkout@" "checkout step"
  assert_not_contains "$out" "source-token" "source-token uses action default"
  local log
  log="$(cat "$GH_LOG")"
  assert_contains "$log" "repo create stub-user/demo --private" "repo created"
  assert_contains "$log" "api -X PUT repos/stub-user/demo/actions/permissions -F enabled=false" "actions disabled"
  printf '%s\n' "$out" > "${TEST_ROOT}/default.yml"
  validate_yaml "${TEST_ROOT}/default.yml"
  pass "default run creates repo, disables Actions and pins the latest release"
}

# 2. Snippet-only rendering with custom action repo, branch, no schedule, no checkout
test_snippet_only_options() {
  export GH_LOG="${TEST_ROOT}/gh2.log"
  : > "$GH_LOG"
  local file="${TEST_ROOT}/out/mirror-github.yml"
  bash "$BOOTSTRAP" demo --snippet-only --owner my-org --action-repo me/fork \
    --action-sha "$PINNED_SHA" --branch develop --no-schedule --no-checkout \
    --runner ci-general --output "$file" 2>/dev/null
  local out
  out="$(cat "$file")"
  assert_contains "$out" "uses: https://github.com/me/fork@${PINNED_SHA} # pinned" "custom action repo"
  assert_contains "$out" "target-repo: my-org/demo" "custom owner"
  assert_contains "$out" "branches: [develop]" "custom trigger branch"
  assert_contains "$out" "source-branch: develop" "source branch"
  assert_contains "$out" "target-branch: develop" "target branch"
  assert_contains "$out" "runs-on: ci-general" "custom runner"
  assert_not_contains "$out" "schedule:" "schedule omitted"
  assert_not_contains "$out" "actions/checkout" "checkout omitted"
  assert_not_contains "$(cat "$GH_LOG")" "repo create" "snippet-only does not create repos"
  validate_yaml "$file"
  pass "snippet-only renders custom action repo, branch, runner and checkout-free workflow"
}

# 3. Multi-branch and GitHub Enterprise Server rendering
test_branches_and_ghes() {
  export GH_LOG="${TEST_ROOT}/gh3.log"
  : > "$GH_LOG"
  local out
  out="$(bash "$BOOTSTRAP" demo --owner org --branches 'main, dev' \
    --github-server-url https://ghe.example.com 2>/dev/null)"
  assert_contains "$out" "branches: ['main', 'dev']" "trigger branch list"
  assert_contains "$out" "branches: 'main, dev'" "branches input"
  assert_contains "$out" "github-server-url: https://ghe.example.com" "GHES input"
  assert_contains "$(cat "$GH_LOG")" "GH_HOST=ghe.example.com repo create org/demo" "repo created on GHES"
  assert_contains "$(cat "$GH_LOG")" "GH_HOST=github.com api repos/GeWuYou/gitea-github-mirror-action/releases/latest" "action resolved on github.com"
  printf '%s\n' "$out" > "${TEST_ROOT}/ghes.yml"
  validate_yaml "${TEST_ROOT}/ghes.yml"

  out="$(bash "$BOOTSTRAP" demo --owner org --snippet-only --branches '*' 2>/dev/null)"
  assert_contains "$out" "branches: ['**']" "all-branch trigger"
  assert_contains "$out" "branches: '*'" "all-branch input"
  pass "multi-branch and GitHub Enterprise Server options render correctly"
}

# 4. Argument validation
test_argument_validation() {
  export GH_LOG="${TEST_ROOT}/gh4.log"
  local rc=0
  bash "$BOOTSTRAP" demo --owner >/dev/null 2>&1 || rc=$?
  [[ "$rc" == "2" ]] || fail "--owner without value should exit 2 (got ${rc})"
  rc=0
  bash "$BOOTSTRAP" demo --action-sha main --snippet-only --owner o >/dev/null 2>&1 || rc=$?
  [[ "$rc" != "0" ]] || fail "non-SHA --action-sha should fail"
  rc=0
  bash "$BOOTSTRAP" 'bad;name' --snippet-only --owner o >/dev/null 2>&1 || rc=$?
  [[ "$rc" != "0" ]] || fail "invalid repo name should fail"
  pass "argument validation rejects missing values, non-SHA pins and bad names"
}

test_default_run
test_snippet_only_options
test_branches_and_ghes
test_argument_validation

printf 'All %d bootstrap tests passed.\n' "$PASS_COUNT"
