#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHECK_SCRIPT="${SCRIPT_DIR}/check-parity.sh"

TMP_ROOT=""
cleanup() {
  [ -z "${TMP_ROOT}" ] || rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

TMP_ROOT="$(mktemp -d)"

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

make_fixture_repo() {
  local dir="$1"
  mkdir -p "${dir}/pkg/temporal/runtime" \
           "${dir}/pkg/temporal.integration" \
           "${dir}/docs/adr" \
           "${dir}/samples/greeting" \
           "${dir}/samples/hello_activity" \
           "${dir}/tests/cross_replay"
  : > "${dir}/pkg/temporal/runtime/a.blood"
  : > "${dir}/pkg/temporal/runtime/b.blood"
  : > "${dir}/pkg/temporal/runtime/engine_tests.blood"
  : > "${dir}/pkg/temporal.integration/live_server_tests.blood"
  : > "${dir}/docs/adr/0001-test.md"
  : > "${dir}/samples/greeting/package.blood"
  : > "${dir}/samples/hello_activity/expected.json"
  : > "${dir}/tests/cross_replay/sample_matrix.json"
  cat > "${dir}/package.lock" <<'EOF'
Lock {
  deps: [
    LockedDep {
      name: "verify"
      path: "pkg/verify"
    }
  ]
}
EOF
  cat > "${dir}/PARITY.md" <<'EOF'
# Parity

## Feature table

### Client

| Feature | SDKs | Stage | Blood | Where |
|---------|------|-------|-------|-------|
| Live feature | all | GA | supported | Implemented in `pkg/temporal/runtime/{a,b}.blood`, verified in `pkg/temporal.integration/live_server_tests.blood`. |
| Contract sample feature | all | GA | supported | Verified live in `samples/hello_activity` and `tests/cross_replay/sample_matrix.json`. |
| Hermetic feature | all | GA | partial | Implemented in `pkg/temporal/runtime/*_tests.blood` and `samples/greeting`, see [ADR 0001](docs/adr/0001-test.md) and `pkg/verify`. |
| Missing feature | all | pre-release | missing | unfiled |
| N/A feature | all | GA | not applicable | Not needed. |
EOF
}

# 1. Real repository passes with 115/115 applicable GA parity.
real_out="$(bash "${CHECK_SCRIPT}")"
assert_contains "${real_out}" "check-parity: passed" "real repo pass"
assert_contains "${real_out}" "GA (119): supported=115, partial=0, missing=0, not_applicable=4" "real repo 115/115 GA parity"
assert_contains "${real_out}" "Verification coverage" "real repo coverage summary"

# 2. --help exits 0; unknown flag exits 2.
help_out="$(bash "${CHECK_SCRIPT}" --help)"
assert_contains "${help_out}" "Usage: scripts/check-parity.sh" "help text"

set +e
bash "${CHECK_SCRIPT}" --bogus-flag >/dev/null 2>&1
rc=$?
set -e
[ "${rc}" -eq 2 ] || fail "unknown flag should exit 2 (got ${rc})"

# 3. Synthetic valid fixture passes with exact live-vs-hermetic counts.
valid_dir="${TMP_ROOT}/valid"
make_fixture_repo "${valid_dir}"
valid_out="$(bash "${CHECK_SCRIPT}" --repo-root "${valid_dir}")"
assert_contains "${valid_out}" "check-parity: passed" "fixture pass"
assert_contains "${valid_out}" "supported=2, partial=1, missing=1, not_applicable=1" "fixture status counts"
assert_contains "${valid_out}" "live-verified=2, hermetic-only=1" "fixture live vs hermetic"

# 4. Broken backticked path fails.
broken_path_dir="${TMP_ROOT}/broken-path"
make_fixture_repo "${broken_path_dir}"
printf '\nSee `pkg/temporal/does_not_exist.blood`.\n' >> "${broken_path_dir}/PARITY.md"
set +e
broken_out="$(bash "${CHECK_SCRIPT}" --repo-root "${broken_path_dir}" 2>&1)"
rc=$?
set -e
[ "${rc}" -ne 0 ] || fail "broken path should fail"
assert_contains "${broken_out}" "pkg/temporal/does_not_exist.blood" "broken path message"

# 5. Broken brace-expanded path fails.
broken_brace_dir="${TMP_ROOT}/broken-brace"
make_fixture_repo "${broken_brace_dir}"
printf '\nSee `pkg/temporal/runtime/{a,missing_file}.blood`.\n' >> "${broken_brace_dir}/PARITY.md"
set +e
brace_out="$(bash "${CHECK_SCRIPT}" --repo-root "${broken_brace_dir}" 2>&1)"
rc=$?
set -e
[ "${rc}" -ne 0 ] || fail "broken brace path should fail"
assert_contains "${brace_out}" "pkg/temporal/runtime/missing_file.blood" "broken brace message"

# 6. Broken glob pattern fails.
broken_glob_dir="${TMP_ROOT}/broken-glob"
make_fixture_repo "${broken_glob_dir}"
printf '\nSee `pkg/temporal/runtime/nope*_tests.blood`.\n' >> "${broken_glob_dir}/PARITY.md"
set +e
glob_out="$(bash "${CHECK_SCRIPT}" --repo-root "${broken_glob_dir}" 2>&1)"
rc=$?
set -e
[ "${rc}" -ne 0 ] || fail "broken glob should fail"
assert_contains "${glob_out}" "pkg/temporal/runtime/nope*_tests.blood" "broken glob message"

# 7. Broken Markdown link fails.
broken_link_dir="${TMP_ROOT}/broken-link"
make_fixture_repo "${broken_link_dir}"
printf '\nSee [Missing Doc](docs/adr/9999-missing.md).\n' >> "${broken_link_dir}/PARITY.md"
set +e
link_out="$(bash "${CHECK_SCRIPT}" --repo-root "${broken_link_dir}" 2>&1)"
rc=$?
set -e
[ "${rc}" -ne 0 ] || fail "broken markdown link should fail"
assert_contains "${link_out}" "docs/adr/9999-missing.md" "broken link message"

# 8. Unknown feature status fails.
bad_status_dir="${TMP_ROOT}/bad-status"
make_fixture_repo "${bad_status_dir}"
printf '| Bad | all | GA | bogus | `pkg/temporal/runtime/a.blood` |\n' >> "${bad_status_dir}/PARITY.md"
set +e
status_out="$(bash "${CHECK_SCRIPT}" --repo-root "${bad_status_dir}" 2>&1)"
rc=$?
set -e
[ "${rc}" -ne 0 ] || fail "unknown status should fail"
assert_contains "${status_out}" "unknown Blood status 'bogus'" "unknown status message"

printf 'check-parity-test: all 8 checks passed\n'
