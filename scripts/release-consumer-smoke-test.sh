#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SMOKE_SCRIPT="${REPO_ROOT}/scripts/release-consumer-smoke.sh"

TMP_ROOT="$(mktemp -d /tmp/temporal-consumer-smoke-test.XXXXXX)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# Poisoned blood shim proves --check and --dry-run stay hermetic and never invoke blood.
POISON_BIN="${TMP_ROOT}/poison-bin"
BLOOD_SENTINEL="${TMP_ROOT}/blood-invoked"
mkdir -p "${POISON_BIN}"
cat >"${POISON_BIN}/blood" <<EOF
#!/usr/bin/env bash
touch "${BLOOD_SENTINEL}"
printf 'ERROR: blood must not be invoked in --check or --dry-run mode\n' >&2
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

assert_dir_empty() {
  local label="$1"
  local dir="$2"
  local leftover
  leftover="$(find "${dir}" -mindepth 1 -maxdepth 1 2>/dev/null || true)"
  if [ -n "${leftover}" ]; then
    fail_test "${label}: leftover temp entries found in ${dir}: ${leftover}"
  fi
  pass_test "${label}"
}

assert_offline_smoke_passes() {
  local failure_prefix="$1"
  local pass_label="$2"
  local cleanup_label="$3"
  shift 3

  local smoke_out
  smoke_out="$(
    env -u SDK_RELEASE_REPO \
      "$@" \
      SDK_RELEASE_LIVE=0 \
      SDK_RELEASE_TAG="v0.1.0-rc.1" \
      SMOKE_TMP_BASE="${SMOKE_BASE}" \
      bash "${SMOKE_SCRIPT}"
  )"
  printf '%s\n' "${smoke_out}" | grep -Fq "release-consumer-smoke: passed (live=0, tag=v0.1.0-rc.1, hash=blake3:" \
    || fail_test "${failure_prefix} output missing expected pass/hash summary: ${smoke_out}"
  printf '%s\n' "${smoke_out}" | grep -qE 'passed=[1-9][0-9]*' \
    || fail_test "${failure_prefix} output missing passing test count: ${smoke_out}"
  pass_test "${pass_label}"
  assert_dir_empty "${cleanup_label}" "${SMOKE_BASE}"
}

# 1. --help exits 0 cleanly without invoking blood.
PATH="${POISON_BIN}:${PATH}" bash "${SMOKE_SCRIPT}" --help >/dev/null \
  || fail_test "--help failed"
pass_test "--help exits 0 cleanly"

# 2. --check and --dry-run pass hermetically in SDK_RELEASE_LIVE=0 mode without invoking blood.
check_local_out="$(
  env -u SDK_RELEASE_TAG -u SDK_RELEASE_REPO PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_LIVE=0 \
    bash "${SMOKE_SCRIPT}" --check
)"
printf '%s\n' "${check_local_out}" | grep -Fq "live=0, tag=v0.0.0-smoke" \
  || fail_test "--check (live=0) missing expected summary"
pass_test "--check passes hermetically for SDK_RELEASE_LIVE=0"

dry_local_out="$(
  env -u SDK_RELEASE_REPO PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_LIVE=0 SDK_RELEASE_TAG="v0.1.0-pre" \
    bash "${SMOKE_SCRIPT}" --dry-run
)"
printf '%s\n' "${dry_local_out}" | grep -Fq "blood pkg add file://<ephemeral-local-mirror> --tag=v0.1.0-pre --path=pkg/temporal" \
  || fail_test "--dry-run (live=0) missing planned blood pkg add command"
pass_test "--dry-run plans offline local mirror flow for SDK_RELEASE_LIVE=0"

# 3. --check and --dry-run validate SDK_RELEASE_LIVE=1 GitHub tag command without network or blood.
dry_live_out="$(
  PATH="${POISON_BIN}:${PATH}" \
    SDK_RELEASE_LIVE=1 \
    SDK_RELEASE_TAG="v0.1.0" \
    SDK_RELEASE_REPO="mikeacjones/temporal-sdk-blood" \
    bash "${SMOKE_SCRIPT}" --dry-run
)"
printf '%s\n' "${dry_live_out}" | grep -Fq \
  "blood pkg add https://github.com/mikeacjones/temporal-sdk-blood.git --tag=v0.1.0 --path=pkg/temporal" \
  || fail_test "--dry-run (live=1) missing expected GitHub blood pkg add command"
printf '%s\n' "${dry_live_out}" | grep -Fq "ref=refs/tags/v0.1.0" \
  || fail_test "--dry-run (live=1) missing package.lock verification step"
pass_test "--dry-run validates SDK_RELEASE_LIVE=1 GitHub tag verification plan"

[ ! -e "${BLOOD_SENTINEL}" ] || fail_test "blood was unexpectedly invoked during --check/--dry-run"
pass_test "blood is never invoked in --help, --check, or --dry-run modes"

# 4. Positive end-to-end offline smoke test in an isolated /tmp directory outside the repo.
SMOKE_BASE="${TMP_ROOT}/smoke-base"
mkdir -p "${SMOKE_BASE}"

assert_offline_smoke_passes \
  "offline consumer smoke" \
  "SDK_RELEASE_LIVE=0 creates clean-room /tmp project and passes blood check + blood test offline" \
  "SDK_RELEASE_LIVE=0 cleans up temporary workspace on success" \
  -u BLOOD_OFFLINE

# 4b. Regression: SDK_RELEASE_LIVE=0 succeeds even when caller exports BLOOD_OFFLINE=1
# (Blood 0.0.28 rejects local file:// git mirrors under BLOOD_OFFLINE=1 during pkg add).
assert_offline_smoke_passes \
  "BLOOD_OFFLINE=1 consumer smoke" \
  "SDK_RELEASE_LIVE=0 succeeds when caller exports BLOOD_OFFLINE=1" \
  "BLOOD_OFFLINE=1 consumer smoke cleans up temporary workspace on success" \
  BLOOD_OFFLINE=1

# 5. Negative: consumer compilation error fails non-zero with diagnostics and cleans up temp dirs.
BROKEN_COMPILE="${TMP_ROOT}/broken_compile.blood"
cat >"${BROKEN_COMPILE}" <<'EOF'
namespace consumer_smoke

pub fn broken() -> u64 {
    temporal.nonexistent_symbol_that_must_fail_typecheck()
}
EOF
assert_fails_with \
  "consumer compilation error fails non-zero with clear diagnostic" \
  "blood check --all-errors failed" \
  env SDK_RELEASE_LIVE=0 SMOKE_TMP_BASE="${SMOKE_BASE}" SMOKE_CONSUMER_SOURCE="${BROKEN_COMPILE}" \
  bash "${SMOKE_SCRIPT}"
assert_dir_empty "consumer compilation error still cleans up temporary workspace" "${SMOKE_BASE}"

# 6. Negative: failing consumer unit test fails non-zero with diagnostics and cleans up temp dirs.
BROKEN_TEST="${TMP_ROOT}/broken_test.blood"
cat >"${BROKEN_TEST}" <<'EOF'
namespace consumer_smoke

test "deliberately failing consumer assertion" {
    let policy = temporal.RetryPolicy.default()
    assert policy.next_delay(1) == std.time.seconds(999)
}
EOF
assert_fails_with \
  "consumer test failure fails non-zero with clear diagnostic" \
  "blood test --fail-fast failed" \
  env SDK_RELEASE_LIVE=0 SMOKE_TMP_BASE="${SMOKE_BASE}" SMOKE_CONSUMER_SOURCE="${BROKEN_TEST}" \
  bash "${SMOKE_SCRIPT}"
assert_dir_empty "consumer test failure still cleans up temporary workspace" "${SMOKE_BASE}"

# 7. Negative: missing/invalid release env vars, CLI flags, and inside-repo temp base.
assert_fails_with \
  "invalid SDK_RELEASE_LIVE value fails" \
  "SDK_RELEASE_LIVE must be '0' or '1'" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_LIVE=2 \
  bash "${SMOKE_SCRIPT}" --check

assert_fails_with \
  "SDK_RELEASE_LIVE=1 missing SDK_RELEASE_TAG fails" \
  "SDK_RELEASE_TAG must be set" \
  env -u SDK_RELEASE_TAG PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_LIVE=1 SDK_RELEASE_REPO="mikeacjones/temporal-sdk-blood" \
  bash "${SMOKE_SCRIPT}" --check

assert_fails_with \
  "SDK_RELEASE_LIVE=1 missing SDK_RELEASE_REPO fails" \
  "SDK_RELEASE_REPO must be set" \
  env -u SDK_RELEASE_REPO PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_LIVE=1 SDK_RELEASE_TAG="v0.1.0" \
  bash "${SMOKE_SCRIPT}" --check

assert_fails_with \
  "SDK_RELEASE_LIVE=1 invalid SDK_RELEASE_REPO fails" \
  "invalid SDK_RELEASE_REPO" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_LIVE=1 SDK_RELEASE_TAG="v0.1.0" SDK_RELEASE_REPO="not-a-repo-slug" \
  bash "${SMOKE_SCRIPT}" --check

assert_fails_with \
  "SMOKE_TMP_BASE inside repository root is rejected" \
  "must be outside repository root" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_LIVE=0 SMOKE_TMP_BASE="${REPO_ROOT}" \
  bash "${SMOKE_SCRIPT}" --check

assert_fails_with \
  "missing SMOKE_CONSUMER_SOURCE path fails" \
  "SMOKE_CONSUMER_SOURCE does not exist" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_LIVE=0 SMOKE_CONSUMER_SOURCE="${TMP_ROOT}/does-not-exist.blood" \
  bash "${SMOKE_SCRIPT}" --check

assert_exit_code_and_stderr \
  "unknown CLI flag fails with exit code 2" \
  2 \
  "unknown argument" \
  env PATH="${POISON_BIN}:${PATH}" bash "${SMOKE_SCRIPT}" --bogus-flag

assert_exit_code_and_stderr \
  "conflicting --check and --dry-run fails with exit code 2" \
  2 \
  "conflicting mode flags" \
  env PATH="${POISON_BIN}:${PATH}" bash "${SMOKE_SCRIPT}" --check --dry-run

printf '\nAll %d release-consumer-smoke.sh hermetic tests passed.\n' "${PASS_COUNT}"
