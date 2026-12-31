#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
COMPARE_SCRIPT="${SCRIPT_DIR}/compare-sample-histories.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if ! printf '%s\n' "${haystack}" | grep -qF -- "${needle}"; then
    fail "${label}: expected output to contain '${needle}', got:\n${haystack}"
  fi
}

# 1. Native Blood unit + 7 negative-control category + runner tests.
(
  cd "${REPO_ROOT}"
  blood test tests/sample_harness/model tests/sample_harness/runner --skip-tag live-server --fail-fast
)

# 2. --help exits 0.
help_out="$(bash "${COMPARE_SCRIPT}" --help)"
assert_contains "${help_out}" "Usage: scripts/compare-sample-histories.sh" "help text"

# 3. --check passes on real repository and reports 63 active positive combinations.
check_out="$(bash "${COMPARE_SCRIPT}" --check)"
assert_contains "${check_out}" "compare-sample-histories: check passed" "real repo check"
assert_contains "${check_out}" "positive_replay_combinations=63" "63 active combinations"

# 4. Unknown SDK fails with exit code 2.
set +e
bad_sdk_out="$(bash "${COMPARE_SCRIPT}" --sdk bogus 2>&1)"
rc=$?
set -e
[ "${rc}" -eq 2 ] || fail "unknown --sdk should exit 2 (got ${rc})"
assert_contains "${bad_sdk_out}" "unknown SDK(s)" "unknown sdk error"

# 5. Unknown sample fails cleanly.
set +e
bad_sample_out="$(bash "${COMPARE_SCRIPT}" --sample does_not_exist 2>&1)"
rc=$?
set -e
[ "${rc}" -ne 0 ] || fail "unknown --sample should fail"
assert_contains "${bad_sample_out}" "not found in sample_matrix.json" "unknown sample error"

# 6. Deferred-only sample fails loudly instead of silently skipping (0 comparisons).
set +e
deferred_out="$(bash "${COMPARE_SCRIPT}" --sample hello_nexus 2>&1)"
rc=$?
set -e
[ "${rc}" -ne 0 ] || fail "deferred-only sample should fail loudly"
assert_contains "${deferred_out}" "no enabled peer SDKs" "deferred-only error"

printf 'compare-sample-histories-test: all checks passed\n'
