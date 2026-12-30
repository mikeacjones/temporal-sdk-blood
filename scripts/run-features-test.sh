#!/usr/bin/env bash
set -euo pipefail

# CLI contract, negative-control, and upstream-accounting drift tests for
# scripts/run-features.sh and tests/features_harness/coverage.py.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1" >&2; exit 1; }

printf '==> Testing scripts/run-features.sh CLI contract & coverage accounting...\n'

# 1. Python coverage unit tests
python3 "${REPO_ROOT}/tests/features_harness/coverage_test.py" -v >/dev/null
pass "coverage_test.py unit tests"

# 2. Offline --check succeeds
bash "${REPO_ROOT}/scripts/run-features.sh" --check >/dev/null
pass "--check succeeds offline"

# 3. --dry-run succeeds
bash "${REPO_ROOT}/scripts/run-features.sh" --dry-run >/dev/null
pass "--dry-run succeeds"

# 4. --no-history-check is explicitly rejected
if bash "${REPO_ROOT}/scripts/run-features.sh" --no-history-check >/dev/null 2>&1; then
  fail "--no-history-check should have been rejected"
fi
pass "--no-history-check rejected nonzero"

# 5. Unknown option is rejected
if bash "${REPO_ROOT}/scripts/run-features.sh" --bogus-flag >/dev/null 2>&1; then
  fail "--bogus-flag should have been rejected"
fi
pass "unknown option rejected nonzero"

# 6. Direct Blood runner rejects --no-history-check and missing --server
BLOOD_BIN="${BLOOD_BIN:-$(command -v blood || echo "${HOME}/.blood/bin/blood")}"
if [ -x "${BLOOD_BIN}" ]; then
  if (cd "${REPO_ROOT}" && "${BLOOD_BIN}" run features_harness.main -- \
    --server 127.0.0.1:7233 --namespace default --task-queue tq \
    --no-history-check workflow_cancellation/reason >/dev/null 2>&1); then
    fail "Blood runner should reject --no-history-check even with valid server args"
  fi
  pass "Blood runner rejects --no-history-check"

  if (cd "${REPO_ROOT}" && "${BLOOD_BIN}" run features_harness.main -- --task-queue tq workflow_cancellation/reason >/dev/null 2>&1); then
    fail "Blood runner should reject missing --server"
  fi
  pass "Blood runner rejects missing --server"
fi

# 7. --check-upstream passes against pinned checkout if Core staticlib is present
CORE_LIB="${REPO_ROOT}/pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a"
if [ -f "${CORE_LIB}" ] && [ -x "${BLOOD_BIN}" ]; then
  bash "${REPO_ROOT}/scripts/run-features.sh" --check-upstream >/dev/null
  pass "--check-upstream passes against pinned temporalio/features"

  # 8. Selection matching 0 implemented scenarios fails nonzero
  if bash "${REPO_ROOT}/scripts/run-features.sh" activity/standalone >/dev/null 2>&1; then
    fail "selecting an excluded scenario should fail nonzero"
  fi
  pass "selecting excluded scenario fails nonzero"
fi

printf 'run-features-test: ALL PASSED\n'
