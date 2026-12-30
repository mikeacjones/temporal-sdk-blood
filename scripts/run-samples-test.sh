#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
RUN_SAMPLES="${REPO_ROOT}/scripts/run-samples.sh"

TMP_ROOT="$(mktemp -d)"
cleanup() {
  rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

# Prebuild the native Blood sample_harness.runner binary once (unless provided) so
# all subsequent --check and fixture tests stay strictly compiler-free under POISON_BIN.
if [ -z "${SAMPLE_HARNESS_BIN:-}" ] || [ ! -x "${SAMPLE_HARNESS_BIN}" ]; then
  SAMPLE_HARNESS_BIN="${TMP_ROOT}/sample_harness_runner"
  (
    cd "${REPO_ROOT}"
    blood build sample_harness.runner.main -o "${SAMPLE_HARNESS_BIN}" >/dev/null
  )
fi
export SAMPLE_HARNESS_BIN

# Poisoned blood shim to prove --check and --list stay strictly hermetic and never invoke blood.
POISON_BIN="${TMP_ROOT}/poison-bin"
BLOOD_SENTINEL="${TMP_ROOT}/blood-invoked"
mkdir -p "${POISON_BIN}"
cat >"${POISON_BIN}/blood" <<EOF
#!/usr/bin/env bash
touch "${BLOOD_SENTINEL}"
printf 'ERROR: blood must not be invoked in --check or --list mode\n' >&2
exit 99
EOF
chmod +x "${POISON_BIN}/blood"

PASS_COUNT=0

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass_test() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$*"
}

assert_exit_code_and_stderr() {
  local label="$1"
  local expected_code="$2"
  local expected_pattern="$3"
  shift 3

  local stderr_file="${TMP_ROOT}/stderr.log"
  local rc=0
  "$@" >/dev/null 2>"${stderr_file}" || rc=$?
  if { [ "${expected_code}" = "nonzero" ] && [ "${rc}" -eq 0 ]; } \
    || { [ "${expected_code}" != "nonzero" ] && [ "${rc}" -ne "${expected_code}" ]; }; then
    printf '%s\n' '--- captured stderr ---' >&2
    cat "${stderr_file}" >&2
    printf '%s\n' '-----------------------' >&2
    fail_test "${label}: expected exit code ${expected_code}, got ${rc}"
  fi
  if ! grep -qiE -- "${expected_pattern}" "${stderr_file}"; then
    printf '%s\n' '--- captured stderr ---' >&2
    cat "${stderr_file}" >&2
    printf '%s\n' '-----------------------' >&2
    fail_test "${label}: stderr did not match pattern '${expected_pattern}'"
  fi
  pass_test "${label}"
}

assert_fails_with() {
  local label="$1"
  local expected_pattern="$2"
  shift 2
  assert_exit_code_and_stderr "${label}" nonzero "${expected_pattern}" "$@"
}

make_fixture_repo() {
  local fixture="$1"
  mkdir -p "${fixture}/scripts" "${fixture}/samples"
  cp "${RUN_SAMPLES}" "${fixture}/scripts/run-samples.sh"
  chmod +x "${fixture}/scripts/run-samples.sh"
  cat >"${fixture}/workspace.blood" <<'EOF'
Workspace {
    toolchain: "0.0.28"
    members: ["pkg/temporal"]
}
EOF
}

replace_literal_in_file() {
  local file="$1"
  local old="$2"
  local new="$3"
  awk -v old="${old}" -v new="${new}" '
    {
      out = ""
      rest = $0
      while ((idx = index(rest, old)) > 0) {
        out = out substr(rest, 1, idx - 1) new
        rest = substr(rest, idx + length(old))
      }
      print out rest
    }
  ' "${file}" >"${file}.tmp"
  mv "${file}.tmp" "${file}"
}

copy_contract_sample() {
  local fixture="$1"
  local name="$2"
  cp -R "${REPO_ROOT}/samples/hello_activity" "${fixture}/samples/${name}"
  if [ "${name}" != "hello_activity" ]; then
    local f
    shopt -s nullglob
    for f in "${fixture}/samples/${name}"/*.blood; do
      replace_literal_in_file "${f}" "samples.hello_activity" "samples.${name}"
    done
    shopt -u nullglob
  fi
}

# --- Positive tests on the real repository ---

# 1. --help and -h exit 0 with usage text.
help_out="$(bash "${RUN_SAMPLES}" --help)"
printf '%s\n' "${help_out}" | grep -Fq "Usage: scripts/run-samples.sh" \
  || fail_test "--help output missing Usage header"
bash "${RUN_SAMPLES}" -h >/dev/null || fail_test "-h failed"
pass_test "--help and -h print usage and exit 0"

# 2. --list discovers all 16 canonical samples as hermetic+live without invoking blood.
list_out="$(PATH="${POISON_BIN}:${PATH}" bash "${RUN_SAMPLES}" --list)"
list_count="$(printf '%s\n' "${list_out}" | grep -cE 'hermetic\+live$' || true)"
[ "${list_count}" -eq 16 ] \
  || fail_test "--list expected 16 hermetic+live samples, got ${list_count}:\n${list_out}"
pass_test "--list discovers all 16 canonical samples as hermetic+live without invoking blood"

# 3. --check succeeds hermetically on all 16 repository samples without invoking blood.
check_out="$(PATH="${POISON_BIN}:${PATH}" bash "${RUN_SAMPLES}" --check)"
printf '%s\n' "${check_out}" | grep -Fq "check passed (samples=16, hermetic=16, live=16, contracts=16)" \
  || fail_test "--check output unexpected: ${check_out}"
pass_test "--check validates all 16 canonical samples hermetically without invoking blood"

# 4. --hermetic --sample hello_activity executes full pure-Blood staging + lint + VM + release.
hermetic_single_out="$(bash "${RUN_SAMPLES}" --hermetic --sample hello_activity)"
printf '%s\n' "${hermetic_single_out}" | grep -Fq "ok: 0 lint findings" \
  || fail_test "--hermetic --sample hello_activity did not verify 0 lint findings"
printf '%s\n' "${hermetic_single_out}" | grep -Fq "vm samples/hello_activity" \
  || fail_test "--hermetic --sample hello_activity did not run VM tests"
printf '%s\n' "${hermetic_single_out}" | grep -Fq "release samples/hello_activity" \
  || fail_test "--hermetic --sample hello_activity did not run release tests"
pass_test "--hermetic --sample hello_activity passes pure-Blood staging, 0 lint findings, VM, and release"

# --- Negative CLI argument tests ---

assert_exit_code_and_stderr \
  "unknown flag exits 2 with usage error" \
  2 \
  "unknown argument" \
  bash "${RUN_SAMPLES}" --unknown-flag

assert_exit_code_and_stderr \
  "--sample without argument exits 2" \
  2 \
  "--sample requires" \
  bash "${RUN_SAMPLES}" --sample

assert_exit_code_and_stderr \
  "--sample with slash/traversal exits 2" \
  2 \
  "invalid sample name" \
  bash "${RUN_SAMPLES}" --sample "../pkg"

assert_exit_code_and_stderr \
  "conflicting --check and --list exit 2" \
  2 \
  "conflicting mode flags" \
  bash "${RUN_SAMPLES}" --check --list

assert_fails_with \
  "--sample nonexistent fails" \
  "not found" \
  env PATH="${POISON_BIN}:${PATH}" bash "${RUN_SAMPLES}" --check --sample nonexistent

# --- Negative fixture tests (runnable contract invariants) ---

# Legacy hermetic-only sample missing expected.json fails --check.
NO_CONTRACT_FIXTURE="${TMP_ROOT}/fixture-no-contract"
make_fixture_repo "${NO_CONTRACT_FIXTURE}"
copy_contract_sample "${NO_CONTRACT_FIXTURE}" "no_contract"
rm -f "${NO_CONTRACT_FIXTURE}/samples/no_contract/expected.json"
assert_fails_with \
  "sample missing expected.json fails --check" \
  "expected\.json" \
  env PATH="${POISON_BIN}:${PATH}" bash "${NO_CONTRACT_FIXTURE}/scripts/run-samples.sh" --check

# Sample missing main.blood fails --check.
NO_MAIN_FIXTURE="${TMP_ROOT}/fixture-no-main"
make_fixture_repo "${NO_MAIN_FIXTURE}"
copy_contract_sample "${NO_MAIN_FIXTURE}" "no_main"
rm -f "${NO_MAIN_FIXTURE}/samples/no_main/main.blood"
assert_fails_with \
  "sample missing main.blood fails --check" \
  "main\.blood" \
  env PATH="${POISON_BIN}:${PATH}" bash "${NO_MAIN_FIXTURE}/scripts/run-samples.sh" --check

# Sample with zero @tag("sample-hermetic") tests fails --check.
DEAD_SAMPLE_FIXTURE="${TMP_ROOT}/fixture-dead-sample"
make_fixture_repo "${DEAD_SAMPLE_FIXTURE}"
copy_contract_sample "${DEAD_SAMPLE_FIXTURE}" "dead_sample"
cat >"${DEAD_SAMPLE_FIXTURE}/samples/dead_sample/workflow_tests.blood" <<'EOF'
namespace samples.dead_sample

// @tag("sample-hermetic")
test "commented tag must not count" {
    assert true
}
EOF
assert_fails_with \
  "sample with zero @tag(\"sample-hermetic\") tests fails --check" \
  "sample-hermetic" \
  env PATH="${POISON_BIN}:${PATH}" bash "${DEAD_SAMPLE_FIXTURE}/scripts/run-samples.sh" --check

# Package name mismatch fails --check.
BAD_NAME_FIXTURE="${TMP_ROOT}/fixture-bad-name"
make_fixture_repo "${BAD_NAME_FIXTURE}"
copy_contract_sample "${BAD_NAME_FIXTURE}" "renamed"
replace_literal_in_file "${BAD_NAME_FIXTURE}/samples/renamed/package.blood" 'name: "samples.renamed"' 'name: "wrong.package"'
assert_fails_with \
  "mismatched package name fails --check" \
  "samples\.renamed" \
  env PATH="${POISON_BIN}:${PATH}" bash "${BAD_NAME_FIXTURE}/scripts/run-samples.sh" --check

# workspace.blood still containing "samples/*" fails --check.
HAS_GLOB_FIXTURE="${TMP_ROOT}/fixture-has-glob"
make_fixture_repo "${HAS_GLOB_FIXTURE}"
copy_contract_sample "${HAS_GLOB_FIXTURE}" "good"
cat >"${HAS_GLOB_FIXTURE}/workspace.blood" <<'EOF'
Workspace {
    toolchain: "0.0.28"
    members: ["pkg/temporal", "samples/*"]
}
EOF
assert_fails_with \
  "workspace.blood including samples/* glob fails --check" \
  "must NOT include" \
  env PATH="${POISON_BIN}:${PATH}" bash "${HAS_GLOB_FIXTURE}/scripts/run-samples.sh" --check

# Missing package.lock fails --check.
NO_LOCK_FIXTURE="${TMP_ROOT}/fixture-no-lock"
make_fixture_repo "${NO_LOCK_FIXTURE}"
copy_contract_sample "${NO_LOCK_FIXTURE}" "no_lock"
rm -f "${NO_LOCK_FIXTURE}/samples/no_lock/package.lock"
assert_fails_with \
  "standalone sample missing package.lock fails --check" \
  "package\.lock" \
  env PATH="${POISON_BIN}:${PATH}" bash "${NO_LOCK_FIXTURE}/scripts/run-samples.sh" --check

# Legacy 4-callback list fails --check.
LEGACY_CB_FIXTURE="${TMP_ROOT}/fixture-legacy-cb"
make_fixture_repo "${LEGACY_CB_FIXTURE}"
copy_contract_sample "${LEGACY_CB_FIXTURE}" "hello_activity"
replace_literal_in_file \
  "${LEGACY_CB_FIXTURE}/samples/hello_activity/package.blood" \
  '["temporal_blood_on_callback"]' \
  '["temporal_blood_on_handle_result", "temporal_blood_on_poll_result"]'
assert_fails_with \
  "runnable contract sample with legacy callback list fails --check" \
  "temporal_blood_on_callback" \
  env PATH="${POISON_BIN}:${PATH}" bash "${LEGACY_CB_FIXTURE}/scripts/run-samples.sh" --check

# Unknown key in expected.json fails --check.
BAD_CONTRACT_FIXTURE="${TMP_ROOT}/fixture-bad-contract"
make_fixture_repo "${BAD_CONTRACT_FIXTURE}"
copy_contract_sample "${BAD_CONTRACT_FIXTURE}" "hello_activity"
replace_literal_in_file \
  "${BAD_CONTRACT_FIXTURE}/samples/hello_activity/expected.json" \
  '"schema_version": 1,' \
  '"schema_version": 1, "shell_exec": "echo nope",'
assert_fails_with \
  "contract sample with unknown expected.json key fails --check" \
  "unknown key" \
  env PATH="${POISON_BIN}:${PATH}" bash "${BAD_CONTRACT_FIXTURE}/scripts/run-samples.sh" --check

# Verify poisoned blood shim was never invoked during --check or --list tests.
[ ! -e "${BLOOD_SENTINEL}" ] || fail_test "blood shim was unexpectedly invoked in --check/--list mode"
pass_test "blood was never invoked during --check or --list modes"

# Native Blood sample_harness unit tests.
(
  cd "${REPO_ROOT}"
  blood test tests/sample_harness/model tests/sample_harness/runner --skip-tag live-server --fail-fast >/dev/null 2>&1
) || fail_test "sample_harness Blood unit tests failed"
pass_test "sample_harness Blood unit tests pass"

# Live negative tests (native Blood runner: dead worker, missing poller/timeout, CLI override).
if command -v temporal >/dev/null 2>&1; then
  (
    cd "${REPO_ROOT}"
    blood test tests/sample_harness/runner --tag live-server --fail-fast >/dev/null 2>&1
  ) || fail_test "sample_harness Blood live negative tests failed"

  LIVE_NEG_DIR="${TMP_ROOT}/live-neg"
  mkdir -p "${LIVE_NEG_DIR}"
  assert_fails_with \
    "native Blood live CLI reports dead worker exit cleanly" \
    "exited prematurely" \
    "${SAMPLE_HARNESS_BIN}" live \
      --sample-name dead_worker_cli \
      --sample-dir "${LIVE_NEG_DIR}" \
      --contract "${REPO_ROOT}/samples/hello_activity/expected.json" \
      --artifacts-dir "${LIVE_NEG_DIR}/art_cli_dead" \
      --poller-timeout 3 \
      --worker-cmd sh -c "echo cli-dead-worker; exit 1"
  pass_test "live negative tests (dead worker, missing poller/timeout, mutated output/history, corrupted causality) all fail cleanly"
fi

printf '\nAll %d run-samples.sh hermetic and live-harness tests passed.\n' "${PASS_COUNT}"
