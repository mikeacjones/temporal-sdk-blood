#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_CORE="${REPO_ROOT}/scripts/build-core.sh"
UPDATE_ARCHIVES="${REPO_ROOT}/scripts/update-ffi-archives.sh"
STAGED_LIB="${REPO_ROOT}/pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a"

TMP_ROOT="$(mktemp -d)"
HAD_STAGED_LIB=0
BACKUP_LIB="${TMP_ROOT}/backup_libtemporalio_sdk_core_c_bridge.a"

cleanup() {
  if [ "${HAD_STAGED_LIB}" -eq 1 ]; then
    mkdir -p "$(dirname "${STAGED_LIB}")"
    cp "${BACKUP_LIB}" "${STAGED_LIB}"
  else
    rm -f "${STAGED_LIB}"
    rmdir "$(dirname "${STAGED_LIB}")" 2>/dev/null || true
  fi
  rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

if [ -f "${STAGED_LIB}" ]; then
  HAD_STAGED_LIB=1
  cp "${STAGED_LIB}" "${BACKUP_LIB}"
fi

# Create a poisoned cargo shim to prove hermetic modes and TEMPORAL_CORE_LIB_DIR never invoke Cargo.
POISON_BIN="${TMP_ROOT}/poison-bin"
CARGO_SENTINEL="${TMP_ROOT}/cargo-invoked"
mkdir -p "${POISON_BIN}"
cat >"${POISON_BIN}/cargo" <<EOF
#!/usr/bin/env bash
touch "${CARGO_SENTINEL}"
printf 'ERROR: cargo must not be invoked in hermetic or TEMPORAL_CORE_LIB_DIR mode\n' >&2
exit 99
EOF
chmod +x "${POISON_BIN}/cargo"

PASS_COUNT=0

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass_test() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$*"
}

assert_fails_with() {
  local label="$1"
  local expected_pattern="$2"
  shift 2

  local stderr_file="${TMP_ROOT}/stderr.log"
  if "$@" >/dev/null 2>"${stderr_file}"; then
    fail_test "${label}: expected non-zero exit, got 0"
  fi
  if ! grep -qiE "${expected_pattern}" "${stderr_file}"; then
    printf '--- captured stderr ---\n' >&2
    cat "${stderr_file}" >&2
    printf '-----------------------\n' >&2
    fail_test "${label}: stderr did not match pattern '${expected_pattern}'"
  fi
  pass_test "${label}"
}

# Helper to build an isolated copy of the repo layout for negative fixture tests.
make_fixture_repo() {
  local fixture="$1"
  mkdir -p "${fixture}/scripts" \
    "${fixture}/pkg/temporal.core/native/src" \
    "${fixture}/pkg/temporal.core/native/include" \
    "${fixture}/third_party"

  cp "${BUILD_CORE}" "${fixture}/scripts/build-core.sh"
  chmod +x "${fixture}/scripts/build-core.sh"
  cp "${REPO_ROOT}/.gitmodules" "${fixture}/.gitmodules"
  cp "${REPO_ROOT}/pkg/temporal.core/native/Cargo.toml" "${fixture}/pkg/temporal.core/native/Cargo.toml"
  cp "${REPO_ROOT}/pkg/temporal.core/native/Cargo.lock" "${fixture}/pkg/temporal.core/native/Cargo.lock"
  cp "${REPO_ROOT}/pkg/temporal.core/native/build.rs" "${fixture}/pkg/temporal.core/native/build.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/lib.rs" "${fixture}/pkg/temporal.core/native/src/lib.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/connect.rs" "${fixture}/pkg/temporal.core/native/src/connect.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/secrets.rs" "${fixture}/pkg/temporal.core/native/src/secrets.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/tls_policy.rs" "${fixture}/pkg/temporal.core/native/src/tls_policy.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/tracer.rs" "${fixture}/pkg/temporal.core/native/src/tracer.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h" \
    "${fixture}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h"
}

# 1. --check succeeds hermetically without invoking Cargo.
PATH="${POISON_BIN}:${PATH}" bash "${BUILD_CORE}" --check >/dev/null \
  || fail_test "--check failed"
pass_test "--check validates pin, wrapper files, and header parity hermetically"

# 2. --dry-run succeeds hermetically without invoking Cargo (default target dir).
DEFAULT_TARGET_DIR="${REPO_ROOT}/pkg/temporal.core/native/target"
dry_run_out="$(env -u CARGO_TARGET_DIR -u CARGO_BUILD_TARGET PATH="${POISON_BIN}:${PATH}" bash "${BUILD_CORE}" --dry-run)"
printf '%s\n' "${dry_run_out}" | grep -Fq "cargo build --release --manifest-path ${REPO_ROOT}/pkg/temporal.core/native/Cargo.toml --target-dir ${DEFAULT_TARGET_DIR} --locked" \
  || fail_test "--dry-run output missing planned cargo command with default --target-dir"
printf '%s\n' "${dry_run_out}" | grep -Fq "would stage: ${DEFAULT_TARGET_DIR}/release/libtemporalio_sdk_core_c_bridge.a -> ${STAGED_LIB}" \
  || fail_test "--dry-run output missing default staged source path"
pass_test "--dry-run prints default --target-dir and staged source path without invoking Cargo"

# 2b. --dry-run respects CARGO_TARGET_DIR without invoking Cargo.
CUSTOM_TARGET_DIR="${TMP_ROOT}/custom-cargo-target"
dry_run_target_dir_out="$(env -u CARGO_BUILD_TARGET CARGO_TARGET_DIR="${CUSTOM_TARGET_DIR}" PATH="${POISON_BIN}:${PATH}" bash "${BUILD_CORE}" --dry-run)"
printf '%s\n' "${dry_run_target_dir_out}" | grep -Fq -- "--target-dir ${CUSTOM_TARGET_DIR} --locked" \
  || fail_test "--dry-run output did not reflect CARGO_TARGET_DIR in --target-dir"
printf '%s\n' "${dry_run_target_dir_out}" | grep -Fq "would stage: ${CUSTOM_TARGET_DIR}/release/libtemporalio_sdk_core_c_bridge.a -> ${STAGED_LIB}" \
  || fail_test "--dry-run output did not reflect CARGO_TARGET_DIR in staged source path"
pass_test "--dry-run reflects CARGO_TARGET_DIR in --target-dir and staged source path"

# 2c. --dry-run respects CARGO_BUILD_TARGET (alone and combined with CARGO_TARGET_DIR).
CUSTOM_TRIPLE="aarch64-unknown-linux-gnu"
dry_run_triple_out="$(env -u CARGO_TARGET_DIR CARGO_BUILD_TARGET="${CUSTOM_TRIPLE}" PATH="${POISON_BIN}:${PATH}" bash "${BUILD_CORE}" --dry-run)"
printf '%s\n' "${dry_run_triple_out}" | grep -Fq -- "--target-dir ${DEFAULT_TARGET_DIR} --locked" \
  || fail_test "--dry-run with CARGO_BUILD_TARGET lost default --target-dir"
printf '%s\n' "${dry_run_triple_out}" | grep -Fq "would stage: ${DEFAULT_TARGET_DIR}/${CUSTOM_TRIPLE}/release/libtemporalio_sdk_core_c_bridge.a -> ${STAGED_LIB}" \
  || fail_test "--dry-run with CARGO_BUILD_TARGET did not include target triple in staged source path"

dry_run_both_out="$(env CARGO_TARGET_DIR="${CUSTOM_TARGET_DIR}" CARGO_BUILD_TARGET="${CUSTOM_TRIPLE}" PATH="${POISON_BIN}:${PATH}" bash "${BUILD_CORE}" --dry-run)"
printf '%s\n' "${dry_run_both_out}" | grep -Fq -- "--target-dir ${CUSTOM_TARGET_DIR} --locked" \
  || fail_test "--dry-run with CARGO_TARGET_DIR + CARGO_BUILD_TARGET did not reflect --target-dir"
printf '%s\n' "${dry_run_both_out}" | grep -Fq "would stage: ${CUSTOM_TARGET_DIR}/${CUSTOM_TRIPLE}/release/libtemporalio_sdk_core_c_bridge.a -> ${STAGED_LIB}" \
  || fail_test "--dry-run with CARGO_TARGET_DIR + CARGO_BUILD_TARGET did not reflect both in staged source path"
pass_test "--dry-run reflects CARGO_BUILD_TARGET (alone and with CARGO_TARGET_DIR) without invoking Cargo"

# 3. --help exits 0 cleanly.
bash "${BUILD_CORE}" --help >/dev/null || fail_test "--help failed"
pass_test "--help succeeds"

# 4. TEMPORAL_CORE_LIB_DIR stages a dummy archive cleanly without invoking Cargo.
DUMMY_DIR="${TMP_ROOT}/prebuilt"
mkdir -p "${DUMMY_DIR}"
printf '!<arch>\ndummy-staticlib-payload\n' >"${DUMMY_DIR}/libtemporalio_sdk_core_c_bridge.a"

PATH="${POISON_BIN}:${PATH}" TEMPORAL_CORE_LIB_DIR="${DUMMY_DIR}" bash "${BUILD_CORE}" >/dev/null \
  || fail_test "TEMPORAL_CORE_LIB_DIR staging failed"
[ -s "${STAGED_LIB}" ] || fail_test "staged archive missing or empty"
cmp -s "${DUMMY_DIR}/libtemporalio_sdk_core_c_bridge.a" "${STAGED_LIB}" \
  || fail_test "staged archive contents differ from TEMPORAL_CORE_LIB_DIR source"
pass_test "TEMPORAL_CORE_LIB_DIR stages archive cleanly and skips Cargo"

# 5. Re-staging when TEMPORAL_CORE_LIB_DIR already points to staged dir is idempotent.
PATH="${POISON_BIN}:${PATH}" TEMPORAL_CORE_LIB_DIR="$(dirname "${STAGED_LIB}")" bash "${BUILD_CORE}" >/dev/null \
  || fail_test "idempotent TEMPORAL_CORE_LIB_DIR self-staging failed"
cmp -s "${DUMMY_DIR}/libtemporalio_sdk_core_c_bridge.a" "${STAGED_LIB}" \
  || fail_test "idempotent self-staging corrupted archive"
pass_test "TEMPORAL_CORE_LIB_DIR self-staging is idempotent"

# 6. Negative: unknown CLI flag fails non-zero with clear stderr.
assert_fails_with \
  "unknown CLI flag fails" \
  "unknown argument" \
  bash "${BUILD_CORE}" --not-a-real-flag

# 7. Negative: TEMPORAL_CORE_LIB_DIR missing archive fails non-zero.
EMPTY_DIR="${TMP_ROOT}/empty-prebuilt"
mkdir -p "${EMPTY_DIR}"
assert_fails_with \
  "TEMPORAL_CORE_LIB_DIR missing archive fails" \
  "libtemporalio_sdk_core_c_bridge\.a" \
  env PATH="${POISON_BIN}:${PATH}" TEMPORAL_CORE_LIB_DIR="${EMPTY_DIR}" bash "${BUILD_CORE}"

# 8. Negative: TEMPORAL_CORE_LIB_DIR with 0-byte archive fails non-zero.
ZERO_DIR="${TMP_ROOT}/zero-prebuilt"
mkdir -p "${ZERO_DIR}"
: >"${ZERO_DIR}/libtemporalio_sdk_core_c_bridge.a"
assert_fails_with \
  "TEMPORAL_CORE_LIB_DIR empty archive fails" \
  "empty" \
  env PATH="${POISON_BIN}:${PATH}" TEMPORAL_CORE_LIB_DIR="${ZERO_DIR}" bash "${BUILD_CORE}"

# 9. Negative: vendored header drift from submodule header fails non-zero.
DRIFT_FIXTURE="${TMP_ROOT}/fixture-drift"
make_fixture_repo "${DRIFT_FIXTURE}"
ln -s "${REPO_ROOT}/third_party/sdk-rust" "${DRIFT_FIXTURE}/third_party/sdk-rust"
# Sanity check: untampered fixture passes first.
PATH="${POISON_BIN}:${PATH}" bash "${DRIFT_FIXTURE}/scripts/build-core.sh" --check >/dev/null \
  || fail_test "untampered fixture failed --check"
printf '\n/* intentional drift */\n' >>"${DRIFT_FIXTURE}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h"
assert_fails_with \
  "tampered vendored header fails --check" \
  "SHA-256 mismatch" \
  env PATH="${POISON_BIN}:${PATH}" bash "${DRIFT_FIXTURE}/scripts/build-core.sh" --check

# 10. Negative: submodule commit SHA mismatch fails non-zero.
WRONG_PIN_FIXTURE="${TMP_ROOT}/fixture-wrong-pin"
make_fixture_repo "${WRONG_PIN_FIXTURE}"
mkdir -p "${WRONG_PIN_FIXTURE}/third_party/sdk-rust"
git -C "${WRONG_PIN_FIXTURE}/third_party/sdk-rust" init -q
git -C "${WRONG_PIN_FIXTURE}/third_party/sdk-rust" config user.email "test@example.com"
git -C "${WRONG_PIN_FIXTURE}/third_party/sdk-rust" config user.name "Test"
printf 'dummy\n' >"${WRONG_PIN_FIXTURE}/third_party/sdk-rust/README.md"
git -C "${WRONG_PIN_FIXTURE}/third_party/sdk-rust" add README.md
git -C "${WRONG_PIN_FIXTURE}/third_party/sdk-rust" commit -q -m "dummy"
assert_fails_with \
  "submodule commit mismatch fails --check" \
  "expected pinned commit" \
  env PATH="${POISON_BIN}:${PATH}" bash "${WRONG_PIN_FIXTURE}/scripts/build-core.sh" --check

# 11. Negative: uninitialized submodule fails non-zero with init instructions.
UNINIT_FIXTURE="${TMP_ROOT}/fixture-uninit"
make_fixture_repo "${UNINIT_FIXTURE}"
mkdir -p "${UNINIT_FIXTURE}/third_party/sdk-rust"
assert_fails_with \
  "uninitialized submodule fails --check" \
  "git submodule update --init" \
  env PATH="${POISON_BIN}:${PATH}" bash "${UNINIT_FIXTURE}/scripts/build-core.sh" --check

# 11b. Negative: missing build.rs fails --check with clear error.
MISSING_BUILD_RS_FIXTURE="${TMP_ROOT}/fixture-missing-build-rs"
make_fixture_repo "${MISSING_BUILD_RS_FIXTURE}"
ln -s "${REPO_ROOT}/third_party/sdk-rust" "${MISSING_BUILD_RS_FIXTURE}/third_party/sdk-rust"
rm -f "${MISSING_BUILD_RS_FIXTURE}/pkg/temporal.core/native/build.rs"
assert_fails_with \
  "missing build.rs fails --check" \
  "missing or empty wrapper build\.rs" \
  env PATH="${POISON_BIN}:${PATH}" bash "${MISSING_BUILD_RS_FIXTURE}/scripts/build-core.sh" --check

# 11c. Negative: missing native extension source (connect.rs / secrets.rs / tls_policy.rs / tracer.rs) fails --check.
for ext_file in connect.rs secrets.rs tls_policy.rs tracer.rs; do
  MISSING_EXT_FIXTURE="${TMP_ROOT}/fixture-missing-${ext_file%.rs}"
  make_fixture_repo "${MISSING_EXT_FIXTURE}"
  ln -s "${REPO_ROOT}/third_party/sdk-rust" "${MISSING_EXT_FIXTURE}/third_party/sdk-rust"
  rm -f "${MISSING_EXT_FIXTURE}/pkg/temporal.core/native/src/${ext_file}"
  assert_fails_with \
    "missing src/${ext_file} fails --check" \
    "missing or empty wrapper extension source" \
    env PATH="${POISON_BIN}:${PATH}" bash "${MISSING_EXT_FIXTURE}/scripts/build-core.sh" --check
done

# 12. update-ffi-archives.sh populates an empty `archives: []` block and updates an existing populated block.
ARCHIVE_TEST_MANIFEST="${TMP_ROOT}/package.blood"
# Normalize the isolated fixture copy to an empty archives list before exercising initial population.
awk '
  BEGIN { skip = 0 }
  /^        archives: \[/ {
    print "        archives: []"
    if ($0 !~ /\]/) skip = 1
    next
  }
  skip {
    if ($0 ~ /^        \]/) skip = 0
    next
  }
  { print }
' "${REPO_ROOT}/pkg/temporal.core/package.blood" >"${ARCHIVE_TEST_MANIFEST}"
grep -Fq '        archives: []' "${ARCHIVE_TEST_MANIFEST}" \
  || fail_test "failed to normalize isolated package.blood fixture to archives: []"

SUMS_V1="${TMP_ROOT}/SHA256SUMS-v1.txt"
cat >"${SUMS_V1}" <<'EOF'
1111111111111111111111111111111111111111111111111111111111111111  libtemporal_blood_core-linux-arm64.tar.gz
2222222222222222222222222222222222222222222222222222222222222222  libtemporal_blood_core-linux-x86_64.tar.gz
3333333333333333333333333333333333333333333333333333333333333333  libtemporal_blood_core-macos-arm64.tar.gz
4444444444444444444444444444444444444444444444444444444444444444  libtemporal_blood_core-macos-x86_64.tar.gz
EOF

bash "${UPDATE_ARCHIVES}" v0.2.0 --repo example/temporal-sdk-blood --manifest "${ARCHIVE_TEST_MANIFEST}" --sums-file "${SUMS_V1}" >/dev/null \
  || fail_test "update-ffi-archives.sh failed on empty archives: []"
for expected_target in linux-arm64 linux-x64 macos-arm64 macos-x64; do
  grep -Fq "target: \"${expected_target}\"" "${ARCHIVE_TEST_MANIFEST}" \
    || fail_test "updated manifest missing target ${expected_target}"
done
grep -Fq 'url: "https://github.com/example/temporal-sdk-blood/releases/download/v0.2.0/libtemporal_blood_core-macos-arm64.tar.gz"' "${ARCHIVE_TEST_MANIFEST}" \
  || fail_test "updated manifest missing expected v0.2.0 macos-arm64 URL"
grep -Fq 'sha256: "3333333333333333333333333333333333333333333333333333333333333333"' "${ARCHIVE_TEST_MANIFEST}" \
  || fail_test "updated manifest missing expected v0.2.0 macos-arm64 sha256"
pass_test "update-ffi-archives.sh populates empty archives: [] block cleanly"

SUMS_V2="${TMP_ROOT}/SHA256SUMS-v2.txt"
cat >"${SUMS_V2}" <<'EOF'
aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  libtemporal_blood_core-linux-arm64.tar.gz
bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb  libtemporal_blood_core-linux-x86_64.tar.gz
cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc  libtemporal_blood_core-macos-arm64.tar.gz
dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd  libtemporal_blood_core-macos-x86_64.tar.gz
EOF

bash "${UPDATE_ARCHIVES}" v0.2.1 --repo example/temporal-sdk-blood --manifest "${ARCHIVE_TEST_MANIFEST}" --sums-file "${SUMS_V2}" >/dev/null \
  || fail_test "update-ffi-archives.sh failed updating populated archives block"
grep -Fq 'url: "https://github.com/example/temporal-sdk-blood/releases/download/v0.2.1/libtemporal_blood_core-linux-x86_64.tar.gz"' "${ARCHIVE_TEST_MANIFEST}" \
  || fail_test "updated manifest missing expected v0.2.1 linux-x86_64 URL"
! grep -Fq 'v0.2.0' "${ARCHIVE_TEST_MANIFEST}" \
  || fail_test "updated manifest retained stale v0.2.0 reference"
pass_test "update-ffi-archives.sh updates existing populated archives block cleanly"

SUMS_INCOMPLETE="${TMP_ROOT}/SHA256SUMS-incomplete.txt"
cat >"${SUMS_INCOMPLETE}" <<'EOF'
aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  libtemporal_blood_core-linux-arm64.tar.gz
EOF
assert_fails_with \
  "update-ffi-archives.sh rejects incomplete SHA256SUMS.txt" \
  "missing or invalid sha256" \
  bash "${UPDATE_ARCHIVES}" v0.2.2 --manifest "${ARCHIVE_TEST_MANIFEST}" --sums-file "${SUMS_INCOMPLETE}"

# 13. Verify Cargo was never invoked by any hermetic or TEMPORAL_CORE_LIB_DIR test.
[ ! -e "${CARGO_SENTINEL}" ] || fail_test "cargo shim was unexpectedly invoked"
pass_test "cargo was never invoked in hermetic or TEMPORAL_CORE_LIB_DIR modes"

printf '\nAll %d build-core.sh hermetic tests passed.\n' "${PASS_COUNT}"
