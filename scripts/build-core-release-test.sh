#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_CORE_RELEASE="${REPO_ROOT}/scripts/build-core-release.sh"
BUILD_CORE="${REPO_ROOT}/scripts/build-core.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/temporal-build-core-release-test.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# Poisoned cargo shim proves hermetic/prebuilt modes never invoke Cargo.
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

assert_no_leaked_tmp() {
  local label="$1"
  local dir="$2"
  local leftover
  leftover="$(find "${dir}" -mindepth 1 -maxdepth 1 2>/dev/null || true)"
  if [ -n "${leftover}" ]; then
    fail_test "${label}: temporary directories/files were not cleaned up: ${leftover}"
  fi
  pass_test "${label}"
}

# 1. --help exits 0 cleanly without requiring release env.
env -u SDK_RELEASE_VERSION -u SDK_RELEASE_TAG -u TARGET_TRIPLE -u CARGO_BUILD_TARGET \
  bash "${BUILD_CORE_RELEASE}" --help >/dev/null \
  || fail_test "--help failed"
pass_test "--help exits 0 without release env"

# 2. --check passes hermetically with SDK_RELEASE_VERSION only.
check_ver_out="$(
  env -u SDK_RELEASE_TAG -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR \
    PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" \
    bash "${BUILD_CORE_RELEASE}" --check
)"
printf '%s\n' "${check_ver_out}" | grep -Fq "version=0.1.0, tag=v0.1.0" \
  || fail_test "--check did not derive tag=v0.1.0 from SDK_RELEASE_VERSION"
pass_test "--check validates layout hermetically with SDK_RELEASE_VERSION"

# 3. --check passes hermetically with SDK_RELEASE_TAG only.
check_tag_out="$(
  env -u SDK_RELEASE_VERSION -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR \
    PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_TAG="v0.2.3-rc.1" \
    bash "${BUILD_CORE_RELEASE}" --check
)"
printf '%s\n' "${check_tag_out}" | grep -Fq "version=0.2.3-rc.1, tag=v0.2.3-rc.1" \
  || fail_test "--check did not derive version=0.2.3-rc.1 from SDK_RELEASE_TAG"
pass_test "--check derives version from SDK_RELEASE_TAG"

# 4. --dry-run deterministically names archives for Linux arm64, Linux x86_64, macOS arm64, macOS x86_64.
DRY_OUT_DIR="${TMP_ROOT}/dry-run-dist"
assert_dry_run_name() {
  local label="$1"
  local expected_name="$2"
  shift 2

  local out
  out="$(
    env -u SDK_RELEASE_TAG -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR \
      PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" \
      "$@"
  )"
  printf '%s\n' "${out}" | grep -Fq "would write archive: ${DRY_OUT_DIR}/${expected_name}" \
    || fail_test "${label}: missing expected archive path ${DRY_OUT_DIR}/${expected_name}"
  pass_test "${label}"
}

assert_dry_run_name \
  "--dry-run positional aarch64-unknown-linux-gnu names linux-arm64 archive" \
  "libtemporal_blood_core-linux-arm64.tar.gz" \
  bash "${BUILD_CORE_RELEASE}" --dry-run --output-dir "${DRY_OUT_DIR}" aarch64-unknown-linux-gnu

assert_dry_run_name \
  "--dry-run --target x86_64-unknown-linux-gnu names linux-x86_64 archive" \
  "libtemporal_blood_core-linux-x86_64.tar.gz" \
  bash "${BUILD_CORE_RELEASE}" --dry-run --output-dir="${DRY_OUT_DIR}" --target x86_64-unknown-linux-gnu

assert_dry_run_name \
  "--dry-run --target=aarch64-apple-darwin names macos-arm64 archive" \
  "libtemporal_blood_core-macos-arm64.tar.gz" \
  bash "${BUILD_CORE_RELEASE}" --dry-run --output-dir "${DRY_OUT_DIR}" --target=aarch64-apple-darwin

assert_dry_run_name \
  "--dry-run TARGET_TRIPLE=x86_64-apple-darwin names macos-x86_64 archive" \
  "libtemporal_blood_core-macos-x86_64.tar.gz" \
  env TARGET_TRIPLE="x86_64-apple-darwin" bash "${BUILD_CORE_RELEASE}" --dry-run --output-dir "${DRY_OUT_DIR}"

[ ! -e "${DRY_OUT_DIR}" ] || fail_test "--dry-run must not create output directory"
pass_test "--dry-run creates no output files or directories"

# 5. End-to-end deterministic packaging with prebuilt staticlib via TEMPORAL_CORE_LIB_DIR.
PREBUILT_DIR="${TMP_ROOT}/prebuilt-static"
mkdir -p "${PREBUILT_DIR}"
printf '!<arch>\ndummy-release-staticlib-payload\n' >"${PREBUILT_DIR}/libtemporalio_sdk_core_c_bridge.a"

OUT_DIR_1="${TMP_ROOT}/dist-1"
OUT_DIR_2="${TMP_ROOT}/dist-2"
SUB_TMP_1="${TMP_ROOT}/subtmp-1"
SUB_TMP_2="${TMP_ROOT}/subtmp-2"
mkdir -p "${SUB_TMP_1}" "${SUB_TMP_2}"

EXPECTED_COMMIT="$(git -C "${REPO_ROOT}" rev-parse HEAD)"

(
  umask 0022
  env -u CARGO_BUILD_TARGET \
    PATH="${POISON_BIN}:${PATH}" \
    TMPDIR="${SUB_TMP_1}" \
    SDK_RELEASE_VERSION="0.1.0" \
    SDK_RELEASE_TAG="v0.1.0" \
    TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
    bash "${BUILD_CORE_RELEASE}" --target aarch64-unknown-linux-gnu --output-dir "${OUT_DIR_1}" >/dev/null
) || fail_test "packaging with TEMPORAL_CORE_LIB_DIR failed (run 1)"

ARCHIVE_1="${OUT_DIR_1}/libtemporal_blood_core-linux-arm64.tar.gz"
[ -s "${ARCHIVE_1}" ] || fail_test "expected archive missing or empty: ${ARCHIVE_1}"
assert_no_leaked_tmp "packaging run 1 cleans up temporary directories" "${SUB_TMP_1}"

# Inspect archive listing and extracted contents.
ARCHIVE_LIST="$(tar -tzf "${ARCHIVE_1}")"
for expected_entry in \
  "LICENSE" \
  "VERSION" \
  "include/temporal-sdk-core-c-bridge.h" \
  "include/temporal_blood_bridge.h" \
  "lib/libtemporalio_sdk_core_c_bridge.a"; do
  printf '%s\n' "${ARCHIVE_LIST}" | grep -Fxq "${expected_entry}" \
    || fail_test "archive missing expected entry: ${expected_entry}"
done
if tar -tvzf "${ARCHIVE_1}" | grep -q '^l'; then
  fail_test "archive must contain zero symlinks for Blood Ffi.archives compatibility"
fi
pass_test "archive contains required library, headers, LICENSE, and VERSION entries (zero symlinks)"

EXTRACT_1="${TMP_ROOT}/extract-1"
mkdir -p "${EXTRACT_1}"
tar -xzf "${ARCHIVE_1}" -C "${EXTRACT_1}"

cmp -s "${REPO_ROOT}/LICENSE" "${EXTRACT_1}/LICENSE" \
  || fail_test "extracted LICENSE differs from repo LICENSE"
cmp -s "${REPO_ROOT}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h" \
  "${EXTRACT_1}/include/temporal-sdk-core-c-bridge.h" \
  || fail_test "extracted temporal-sdk-core-c-bridge.h differs from repo header"
cmp -s "${REPO_ROOT}/pkg/temporal.core/native/c_shim/temporal_blood_bridge.h" \
  "${EXTRACT_1}/include/temporal_blood_bridge.h" \
  || fail_test "extracted temporal_blood_bridge.h differs from repo shim header"
cmp -s "${PREBUILT_DIR}/libtemporalio_sdk_core_c_bridge.a" \
  "${EXTRACT_1}/lib/libtemporalio_sdk_core_c_bridge.a" \
  || fail_test "extracted libtemporalio_sdk_core_c_bridge.a differs from source staticlib"

grep -Fxq "version=0.1.0" "${EXTRACT_1}/VERSION" || fail_test "VERSION missing version=0.1.0"
grep -Fxq "tag=v0.1.0" "${EXTRACT_1}/VERSION" || fail_test "VERSION missing tag=v0.1.0"
grep -Fxq "commit=${EXPECTED_COMMIT}" "${EXTRACT_1}/VERSION" || fail_test "VERSION missing commit SHA"
grep -Fxq "os=linux" "${EXTRACT_1}/VERSION" || fail_test "VERSION missing os=linux"
grep -Fxq "arch=arm64" "${EXTRACT_1}/VERSION" || fail_test "VERSION missing arch=arm64"
grep -Fxq "target=aarch64-unknown-linux-gnu" "${EXTRACT_1}/VERSION" || fail_test "VERSION missing target triple"
pass_test "extracted archive contents and VERSION metadata match source inputs"

# Verify extracted lib/ directory works directly as TEMPORAL_CORE_LIB_DIR with scripts/build-core.sh --check.
PATH="${POISON_BIN}:${PATH}" TEMPORAL_CORE_LIB_DIR="${EXTRACT_1}/lib" bash "${BUILD_CORE}" --check >/dev/null \
  || fail_test "extracted lib/ failed scripts/build-core.sh --check as TEMPORAL_CORE_LIB_DIR"
pass_test "extracted lib/ is directly consumable by scripts/build-core.sh via TEMPORAL_CORE_LIB_DIR"

# 6. Determinism: second build under different TMPDIR and umask produces byte-for-byte identical archive.
(
  umask 0077
  env -u CARGO_BUILD_TARGET \
    PATH="${POISON_BIN}:${PATH}" \
    TMPDIR="${SUB_TMP_2}" \
    SDK_RELEASE_VERSION="0.1.0" \
    SDK_RELEASE_TAG="v0.1.0" \
    TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
    bash "${BUILD_CORE_RELEASE}" --target aarch64-unknown-linux-gnu --output-dir "${OUT_DIR_2}" >/dev/null
) || fail_test "packaging with TEMPORAL_CORE_LIB_DIR failed (run 2)"

ARCHIVE_2="${OUT_DIR_2}/libtemporal_blood_core-linux-arm64.tar.gz"
cmp -s "${ARCHIVE_1}" "${ARCHIVE_2}" \
  || fail_test "release archive is not byte-for-byte deterministic across runs"
assert_no_leaked_tmp "packaging run 2 cleans up temporary directories" "${SUB_TMP_2}"
pass_test "release archive is byte-for-byte deterministic across independent runs"

# 7. Shared library inclusion when a shared library is also produced.
PREBUILT_SHARED_DIR="${TMP_ROOT}/prebuilt-shared"
mkdir -p "${PREBUILT_SHARED_DIR}"
printf '!<arch>\ndummy-staticlib\n' >"${PREBUILT_SHARED_DIR}/libtemporalio_sdk_core_c_bridge.a"
printf '\177ELFdummy-shared-lib\n' >"${PREBUILT_SHARED_DIR}/libtemporalio_sdk_core_c_bridge.so"

OUT_DIR_SHARED="${TMP_ROOT}/dist-shared"
env -u CARGO_BUILD_TARGET \
  PATH="${POISON_BIN}:${PATH}" \
  SDK_RELEASE_VERSION="0.1.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_SHARED_DIR}" \
  bash "${BUILD_CORE_RELEASE}" --target x86_64-unknown-linux-gnu --output-dir "${OUT_DIR_SHARED}" >/dev/null \
  || fail_test "packaging with shared library failed"

SHARED_ARCHIVE="${OUT_DIR_SHARED}/libtemporal_blood_core-linux-x86_64.tar.gz"
tar -tzf "${SHARED_ARCHIVE}" | grep -Fxq "lib/libtemporalio_sdk_core_c_bridge.so" \
  || fail_test "archive missing optional shared library lib/libtemporalio_sdk_core_c_bridge.so"
pass_test "packages optional shared library when present"

# 8. Default dist/ output path inside an isolated fixture repo.
FIXTURE_REPO="${TMP_ROOT}/fixture-repo"
mkdir -p "${FIXTURE_REPO}/scripts" \
  "${FIXTURE_REPO}/pkg/temporal.core/native/src" \
  "${FIXTURE_REPO}/pkg/temporal.core/native/include" \
  "${FIXTURE_REPO}/pkg/temporal.core/native/c_shim" \
  "${FIXTURE_REPO}/third_party"

cp "${BUILD_CORE}" "${FIXTURE_REPO}/scripts/build-core.sh"
cp "${BUILD_CORE_RELEASE}" "${FIXTURE_REPO}/scripts/build-core-release.sh"
chmod +x "${FIXTURE_REPO}/scripts/build-core.sh" "${FIXTURE_REPO}/scripts/build-core-release.sh"
cp "${REPO_ROOT}/.gitmodules" "${FIXTURE_REPO}/.gitmodules"
cp "${REPO_ROOT}/LICENSE" "${FIXTURE_REPO}/LICENSE"
cp "${REPO_ROOT}/pkg/temporal.core/native/Cargo.toml" "${FIXTURE_REPO}/pkg/temporal.core/native/Cargo.toml"
cp "${REPO_ROOT}/pkg/temporal.core/native/Cargo.lock" "${FIXTURE_REPO}/pkg/temporal.core/native/Cargo.lock"
cp "${REPO_ROOT}/pkg/temporal.core/native/build.rs" "${FIXTURE_REPO}/pkg/temporal.core/native/build.rs"
cp "${REPO_ROOT}/pkg/temporal.core/native/src/lib.rs" "${FIXTURE_REPO}/pkg/temporal.core/native/src/lib.rs"
cp "${REPO_ROOT}/pkg/temporal.core/native/src/connect.rs" "${FIXTURE_REPO}/pkg/temporal.core/native/src/connect.rs"
cp "${REPO_ROOT}/pkg/temporal.core/native/src/tls_policy.rs" "${FIXTURE_REPO}/pkg/temporal.core/native/src/tls_policy.rs"
cp "${REPO_ROOT}/pkg/temporal.core/native/src/tracer.rs" "${FIXTURE_REPO}/pkg/temporal.core/native/src/tracer.rs"
cp "${REPO_ROOT}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h" \
  "${FIXTURE_REPO}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h"
cp "${REPO_ROOT}/pkg/temporal.core/native/c_shim/temporal_blood_bridge.h" \
  "${FIXTURE_REPO}/pkg/temporal.core/native/c_shim/temporal_blood_bridge.h"
ln -s "${REPO_ROOT}/third_party/sdk-rust" "${FIXTURE_REPO}/third_party/sdk-rust"

git -C "${FIXTURE_REPO}" init -q
git -C "${FIXTURE_REPO}" config user.email "test@example.com"
git -C "${FIXTURE_REPO}" config user.name "Test"
git -C "${FIXTURE_REPO}" add LICENSE
git -C "${FIXTURE_REPO}" -c commit.gpgsign=false commit -q -m "fixture commit"

env -u DIST_DIR -u CARGO_BUILD_TARGET \
  PATH="${POISON_BIN}:${PATH}" \
  SDK_RELEASE_TAG="v0.3.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
  bash "${FIXTURE_REPO}/scripts/build-core-release.sh" aarch64-apple-darwin >/dev/null \
  || fail_test "default dist/ packaging in fixture repo failed"
[ -s "${FIXTURE_REPO}/dist/libtemporal_blood_core-macos-arm64.tar.gz" ] \
  || fail_test "expected default dist/libtemporal_blood_core-macos-arm64.tar.gz missing"
pass_test "default output writes dist/libtemporal_blood_core-<os>-<arch>.tar.gz"

# 9. Negative tests: missing/conflicting env, invalid args, unsupported targets, invalid prebuilt dir.
assert_fails_with \
  "missing SDK_RELEASE_VERSION and SDK_RELEASE_TAG fails" \
  "SDK_RELEASE_VERSION or SDK_RELEASE_TAG must be set" \
  env -u SDK_RELEASE_VERSION -u SDK_RELEASE_TAG PATH="${POISON_BIN}:${PATH}" \
  bash "${BUILD_CORE_RELEASE}" --check

assert_fails_with \
  "conflicting SDK_RELEASE_VERSION and SDK_RELEASE_TAG fails" \
  "conflicts" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" SDK_RELEASE_TAG="v0.2.0" \
  bash "${BUILD_CORE_RELEASE}" --check

assert_fails_with \
  "invalid SDK_RELEASE_VERSION format fails" \
  "invalid release version" \
  env -u SDK_RELEASE_TAG PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="bad version/1" \
  bash "${BUILD_CORE_RELEASE}" --check

assert_fails_with \
  "unsupported target triple fails" \
  "unsupported" \
  env -u SDK_RELEASE_TAG PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" \
  bash "${BUILD_CORE_RELEASE}" --check --target wasm32-unknown-unknown

assert_exit_code_and_stderr \
  "unknown CLI flag fails with exit code 2" \
  2 \
  "unknown argument" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" \
  bash "${BUILD_CORE_RELEASE}" --not-a-real-flag

assert_exit_code_and_stderr \
  "conflicting --check and --dry-run fails with exit code 2" \
  2 \
  "conflicting mode flags" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" \
  bash "${BUILD_CORE_RELEASE}" --check --dry-run

assert_exit_code_and_stderr \
  "duplicate target triple fails with exit code 2" \
  2 \
  "specified more than once" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" \
  bash "${BUILD_CORE_RELEASE}" --check --target aarch64-unknown-linux-gnu x86_64-unknown-linux-gnu

EMPTY_PREBUILT="${TMP_ROOT}/empty-prebuilt"
mkdir -p "${EMPTY_PREBUILT}"
assert_fails_with \
  "TEMPORAL_CORE_LIB_DIR missing archive fails" \
  "does not contain" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" TEMPORAL_CORE_LIB_DIR="${EMPTY_PREBUILT}" \
  bash "${BUILD_CORE_RELEASE}" --check

ZERO_PREBUILT="${TMP_ROOT}/zero-prebuilt"
mkdir -p "${ZERO_PREBUILT}"
: >"${ZERO_PREBUILT}/libtemporalio_sdk_core_c_bridge.a"
assert_fails_with \
  "TEMPORAL_CORE_LIB_DIR 0-byte archive fails" \
  "empty" \
  env PATH="${POISON_BIN}:${PATH}" SDK_RELEASE_VERSION="0.1.0" TEMPORAL_CORE_LIB_DIR="${ZERO_PREBUILT}" \
  bash "${BUILD_CORE_RELEASE}" --check

# 10. Confirm Cargo was never invoked during any hermetic/prebuilt test above.
[ ! -e "${CARGO_SENTINEL}" ] || fail_test "cargo shim was unexpectedly invoked"
pass_test "cargo was never invoked during hermetic test suite"

# 11. Stub-cargo build-mode tests (host build leaves CARGO_BUILD_TARGET unset; --target sets it).
STUB_RUST_BIN="${TMP_ROOT}/stub-rust-bin"
STUB_CARGO_LOG="${TMP_ROOT}/stub-cargo-env.log"
mkdir -p "${STUB_RUST_BIN}"
cat >"${STUB_RUST_BIN}/rustc" <<'EOF'
#!/usr/bin/env bash
printf 'rustc 1.95.0 (stub)\n'
EOF
cat >"${STUB_RUST_BIN}/cargo" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [ "\${CARGO_BUILD_TARGET+set}" = "set" ]; then
  printf 'CARGO_BUILD_TARGET=set:%s\n' "\${CARGO_BUILD_TARGET}" >"${STUB_CARGO_LOG}"
  if [ -z "\${CARGO_BUILD_TARGET}" ]; then
    printf 'error: target was empty\n' >&2
    exit 101
  fi
else
  printf 'CARGO_BUILD_TARGET=unset\n' >"${STUB_CARGO_LOG}"
fi
target_dir=""
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --target-dir)
      target_dir="\$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done
[ -n "\${target_dir}" ] || { printf 'error: stub cargo missing --target-dir\n' >&2; exit 2; }
subdir="\${CARGO_BUILD_TARGET:+/\${CARGO_BUILD_TARGET}}"
mkdir -p "\${target_dir}\${subdir}/release"
printf '!<arch>\nstub-release-staticlib-%s\n' "\${CARGO_BUILD_TARGET:-host}" \
  >"\${target_dir}\${subdir}/release/libtemporalio_sdk_core_c_bridge.a"
EOF
chmod +x "${STUB_RUST_BIN}/rustc" "${STUB_RUST_BIN}/cargo"

# Refresh fixture repo copy of build-core-release.sh (already copied above, keep in sync).
cp "${BUILD_CORE_RELEASE}" "${FIXTURE_REPO}/scripts/build-core-release.sh"
chmod +x "${FIXTURE_REPO}/scripts/build-core-release.sh"

case "$(uname -s)" in
  Linux) HOST_ARCHIVE_OS="linux" ;;
  Darwin) HOST_ARCHIVE_OS="macos" ;;
  *) fail_test "unsupported test host OS: $(uname -s)" ;;
esac
case "$(uname -m)" in
  aarch64|arm64) HOST_ARCHIVE_ARCH="arm64" ;;
  x86_64|amd64) HOST_ARCHIVE_ARCH="x86_64" ;;
  *) fail_test "unsupported test host arch: $(uname -m)" ;;
esac

# 11a. Default host build mode (unset TARGET_TRIPLE & CARGO_BUILD_TARGET) leaves CARGO_BUILD_TARGET unset.
HOST_OUT_DIR="${TMP_ROOT}/dist-host-build"
HOST_SUB_TMP="${TMP_ROOT}/subtmp-host-build"
HOST_CARGO_TARGET_DIR="${TMP_ROOT}/cargo-target-host-build"
mkdir -p "${HOST_SUB_TMP}"

host_build_stderr="${TMP_ROOT}/host-build-stderr.log"
host_build_rc=0
env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
  PATH="${STUB_RUST_BIN}:${PATH}" \
  TMPDIR="${HOST_SUB_TMP}" \
  CARGO_TARGET_DIR="${HOST_CARGO_TARGET_DIR}" \
  SDK_RELEASE_VERSION="0.1.0" \
  bash "${FIXTURE_REPO}/scripts/build-core-release.sh" --output-dir "${HOST_OUT_DIR}" \
  >/dev/null 2>"${host_build_stderr}" || host_build_rc=$?

if [ "${host_build_rc}" -ne 0 ]; then
  cat "${host_build_stderr}" >&2
  fail_test "default host build mode without TARGET_TRIPLE failed (exit ${host_build_rc})"
fi
grep -Fxq "CARGO_BUILD_TARGET=unset" "${STUB_CARGO_LOG}" \
  || fail_test "default host build mode did not leave CARGO_BUILD_TARGET unset: $(cat "${STUB_CARGO_LOG}")"
HOST_ARCHIVE="${HOST_OUT_DIR}/libtemporal_blood_core-${HOST_ARCHIVE_OS}-${HOST_ARCHIVE_ARCH}.tar.gz"
[ -s "${HOST_ARCHIVE}" ] || fail_test "default host build mode did not create ${HOST_ARCHIVE}"
assert_no_leaked_tmp "default host build mode cleans up temporary directories" "${HOST_SUB_TMP}"
pass_test "default host build mode leaves CARGO_BUILD_TARGET unset and packages host archive"

# 11b. Ambient empty CARGO_BUILD_TARGET="" is also unset in default host build mode.
HOST_EMPTY_OUT_DIR="${TMP_ROOT}/dist-host-empty-target"
rm -f "${STUB_CARGO_LOG}"
env -u TARGET_TRIPLE -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
  CARGO_BUILD_TARGET="" \
  PATH="${STUB_RUST_BIN}:${PATH}" \
  CARGO_TARGET_DIR="${HOST_CARGO_TARGET_DIR}" \
  SDK_RELEASE_VERSION="0.1.0" \
  bash "${FIXTURE_REPO}/scripts/build-core-release.sh" --output-dir "${HOST_EMPTY_OUT_DIR}" \
  >/dev/null 2>"${host_build_stderr}" \
  || { cat "${host_build_stderr}" >&2; fail_test "host build mode failed when ambient CARGO_BUILD_TARGET was empty"; }
grep -Fxq "CARGO_BUILD_TARGET=unset" "${STUB_CARGO_LOG}" \
  || fail_test "host build mode leaked empty CARGO_BUILD_TARGET: $(cat "${STUB_CARGO_LOG}")"
pass_test "host build mode unsets ambient empty CARGO_BUILD_TARGET"

# 11c. Explicit --target sets CARGO_BUILD_TARGET and packages target archive.
CROSS_OUT_DIR="${TMP_ROOT}/dist-cross-build"
CROSS_CARGO_TARGET_DIR="${TMP_ROOT}/cargo-target-cross-build"
rm -f "${STUB_CARGO_LOG}"
env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
  PATH="${STUB_RUST_BIN}:${PATH}" \
  CARGO_TARGET_DIR="${CROSS_CARGO_TARGET_DIR}" \
  SDK_RELEASE_VERSION="0.1.0" \
  bash "${FIXTURE_REPO}/scripts/build-core-release.sh" \
    --target x86_64-unknown-linux-gnu \
    --output-dir "${CROSS_OUT_DIR}" \
  >/dev/null 2>"${host_build_stderr}" \
  || { cat "${host_build_stderr}" >&2; fail_test "explicit --target build mode failed"; }
grep -Fxq "CARGO_BUILD_TARGET=set:x86_64-unknown-linux-gnu" "${STUB_CARGO_LOG}" \
  || fail_test "explicit --target did not export CARGO_BUILD_TARGET: $(cat "${STUB_CARGO_LOG}")"
CROSS_ARCHIVE="${CROSS_OUT_DIR}/libtemporal_blood_core-linux-x86_64.tar.gz"
[ -s "${CROSS_ARCHIVE}" ] || fail_test "explicit --target build mode did not create ${CROSS_ARCHIVE}"
pass_test "explicit --target sets CARGO_BUILD_TARGET and packages target archive"

# 12. Determinism across different ambient TZ values (including BSD tar TZ=UTC touch path).
OUT_DIR_TZ_1="${TMP_ROOT}/dist-tz-1"
OUT_DIR_TZ_2="${TMP_ROOT}/dist-tz-2"
TZ="UTC" env -u CARGO_BUILD_TARGET \
  PATH="${POISON_BIN}:${PATH}" \
  SDK_RELEASE_VERSION="0.1.0" \
  SDK_RELEASE_TAG="v0.1.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
  bash "${BUILD_CORE_RELEASE}" --target aarch64-unknown-linux-gnu --output-dir "${OUT_DIR_TZ_1}" >/dev/null \
  || fail_test "packaging under TZ=UTC failed"
TZ="America/Los_Angeles" env -u CARGO_BUILD_TARGET \
  PATH="${POISON_BIN}:${PATH}" \
  SDK_RELEASE_VERSION="0.1.0" \
  SDK_RELEASE_TAG="v0.1.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
  bash "${BUILD_CORE_RELEASE}" --target aarch64-unknown-linux-gnu --output-dir "${OUT_DIR_TZ_2}" >/dev/null \
  || fail_test "packaging under TZ=America/Los_Angeles failed"
cmp -s \
  "${OUT_DIR_TZ_1}/libtemporal_blood_core-linux-arm64.tar.gz" \
  "${OUT_DIR_TZ_2}/libtemporal_blood_core-linux-arm64.tar.gz" \
  || fail_test "release archive differs across ambient TZ values"
pass_test "release archive is deterministic across ambient TZ values"

# 13. Verify BSD tar fallback invokes touch with TZ=UTC regardless of ambient TZ.
BSD_SHIM_BIN="${TMP_ROOT}/bsd-shim-bin"
TOUCH_TZ_LOG="${TMP_ROOT}/touch-tz.log"
REAL_TOUCH="$(command -v touch)"
REAL_TAR="$(command -v tar)"
mkdir -p "${BSD_SHIM_BIN}"
cat >"${BSD_SHIM_BIN}/touch" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\${TZ:-unset}" >>"${TOUCH_TZ_LOG}"
exec "${REAL_TOUCH}" "\$@"
EOF
chmod +x "${BSD_SHIM_BIN}/touch"
if "${REAL_TAR}" --version 2>/dev/null | grep -qi 'gnu tar'; then
  cat >"${BSD_SHIM_BIN}/tar" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [ "\${1:-}" = "--version" ]; then
  printf 'bsdtar 3.5.3 (shim)\n'
  exit 0
fi
args=()
while [ "\$#" -gt 0 ]; do
  case "\$1" in
    --format)
      args+=("--format=\$2")
      shift 2
      ;;
    --uid|--gid|--uname|--gname)
      shift 2
      ;;
    *)
      args+=("\$1")
      shift
      ;;
  esac
done
exec "${REAL_TAR}" --owner=0 --group=0 --numeric-owner "\${args[@]}"
EOF
  chmod +x "${BSD_SHIM_BIN}/tar"
fi

OUT_DIR_BSD_1="${TMP_ROOT}/dist-bsd-1"
OUT_DIR_BSD_2="${TMP_ROOT}/dist-bsd-2"
TZ="UTC" env -u CARGO_BUILD_TARGET \
  PATH="${BSD_SHIM_BIN}:${POISON_BIN}:${PATH}" \
  SDK_RELEASE_VERSION="0.1.0" \
  SDK_RELEASE_TAG="v0.1.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
  bash "${BUILD_CORE_RELEASE}" --target aarch64-unknown-linux-gnu --output-dir "${OUT_DIR_BSD_1}" >/dev/null \
  || fail_test "BSD tar path packaging under TZ=UTC failed"
TZ="America/Los_Angeles" env -u CARGO_BUILD_TARGET \
  PATH="${BSD_SHIM_BIN}:${POISON_BIN}:${PATH}" \
  SDK_RELEASE_VERSION="0.1.0" \
  SDK_RELEASE_TAG="v0.1.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
  bash "${BUILD_CORE_RELEASE}" --target aarch64-unknown-linux-gnu --output-dir "${OUT_DIR_BSD_2}" >/dev/null \
  || fail_test "BSD tar path packaging under TZ=America/Los_Angeles failed"
[ -s "${TOUCH_TZ_LOG}" ] || fail_test "BSD tar path did not invoke touch"
if grep -vxq "UTC" "${TOUCH_TZ_LOG}"; then
  fail_test "BSD tar path invoked touch without TZ=UTC: $(cat "${TOUCH_TZ_LOG}")"
fi
cmp -s \
  "${OUT_DIR_BSD_1}/libtemporal_blood_core-linux-arm64.tar.gz" \
  "${OUT_DIR_BSD_2}/libtemporal_blood_core-linux-arm64.tar.gz" \
  || fail_test "BSD tar path archive differs across ambient TZ values"
pass_test "BSD tar fallback normalizes mtimes with TZ=UTC deterministically across timezones"

# 14. Submodule initialization behavior in build mode vs hermetic --check/--dry-run/prebuilt modes.
REAL_GIT="$(command -v git)"
GIT_SHIM_BIN="${TMP_ROOT}/git-shim-bin"
GIT_SUBMODULE_LOG="${TMP_ROOT}/git-submodule.log"
mkdir -p "${GIT_SHIM_BIN}"
cat >"${GIT_SHIM_BIN}/git" <<EOF
#!/usr/bin/env bash
set -euo pipefail

repo_dir=""
args=("\$@")
i=0
while [ "\${i}" -lt "\${#args[@]}" ]; do
  if [ "\${args[\${i}]}" = "-C" ] && [ "\$((i + 1))" -lt "\${#args[@]}" ]; then
    repo_dir="\${args[\$((i + 1))]}"
    i=\$((i + 2))
    continue
  fi
  break
done

if [ "\${i}" -lt "\${#args[@]}" ] && [ "\${args[\${i}]}" = "submodule" ]; then
  printf '%s\n' "\$*" >>"${GIT_SUBMODULE_LOG}"
  if [ "\${TEST_GIT_SUBMODULE_FAIL:-0}" = "1" ]; then
    printf 'fatal: simulated submodule update failure\n' >&2
    exit 128
  fi
  if [ "\${args[\$((i + 1))]:-}" != "update" ] \
    || [ "\${args[\$((i + 2))]:-}" != "--init" ] \
    || [ "\${args[\$((i + 3))]:-}" != "third_party/sdk-rust" ] \
    || [ "\$((i + 4))" -ne "\${#args[@]}" ] \
    || [ -z "\${repo_dir}" ]; then
    printf 'ERROR: unexpected git submodule invocation: %s\n' "\$*" >&2
    exit 97
  fi
  rm -rf "\${repo_dir}/third_party/sdk-rust"
  mkdir -p "\${repo_dir}/third_party"
  ln -s "${REPO_ROOT}/third_party/sdk-rust" "\${repo_dir}/third_party/sdk-rust"
  exit 0
fi

exec "${REAL_GIT}" "\$@"
EOF
chmod +x "${GIT_SHIM_BIN}/git"

make_release_fixture_repo() {
  local fixture="$1"
  local submodule_state="$2"

  mkdir -p "${fixture}/scripts" \
    "${fixture}/pkg/temporal.core/native/src" \
    "${fixture}/pkg/temporal.core/native/include" \
    "${fixture}/pkg/temporal.core/native/c_shim" \
    "${fixture}/third_party"

  cp "${BUILD_CORE}" "${fixture}/scripts/build-core.sh"
  cp "${BUILD_CORE_RELEASE}" "${fixture}/scripts/build-core-release.sh"
  chmod +x "${fixture}/scripts/build-core.sh" "${fixture}/scripts/build-core-release.sh"
  cp "${REPO_ROOT}/.gitmodules" "${fixture}/.gitmodules"
  cp "${REPO_ROOT}/LICENSE" "${fixture}/LICENSE"
  cp "${REPO_ROOT}/pkg/temporal.core/native/Cargo.toml" "${fixture}/pkg/temporal.core/native/Cargo.toml"
  cp "${REPO_ROOT}/pkg/temporal.core/native/Cargo.lock" "${fixture}/pkg/temporal.core/native/Cargo.lock"
  cp "${REPO_ROOT}/pkg/temporal.core/native/build.rs" "${fixture}/pkg/temporal.core/native/build.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/lib.rs" "${fixture}/pkg/temporal.core/native/src/lib.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/connect.rs" "${fixture}/pkg/temporal.core/native/src/connect.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/tls_policy.rs" "${fixture}/pkg/temporal.core/native/src/tls_policy.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/src/tracer.rs" "${fixture}/pkg/temporal.core/native/src/tracer.rs"
  cp "${REPO_ROOT}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h" \
    "${fixture}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h"
  cp "${REPO_ROOT}/pkg/temporal.core/native/c_shim/temporal_blood_bridge.h" \
    "${fixture}/pkg/temporal.core/native/c_shim/temporal_blood_bridge.h"

  case "${submodule_state}" in
    empty-dir)
      mkdir -p "${fixture}/third_party/sdk-rust"
      ;;
    missing-dir)
      rm -rf "${fixture}/third_party/sdk-rust"
      ;;
    symlink)
      ln -s "${REPO_ROOT}/third_party/sdk-rust" "${fixture}/third_party/sdk-rust"
      ;;
    gitdir-file)
      local real_sub_gitdir
      real_sub_gitdir="$("${REAL_GIT}" -C "${REPO_ROOT}/third_party/sdk-rust" rev-parse --absolute-git-dir)"
      mkdir -p "${fixture}/third_party/sdk-rust/crates/sdk-core-c-bridge/include"
      printf 'gitdir: %s\n' "${real_sub_gitdir}" >"${fixture}/third_party/sdk-rust/.git"
      cp "${REPO_ROOT}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h" \
        "${fixture}/third_party/sdk-rust/crates/sdk-core-c-bridge/include/temporal-sdk-core-c-bridge.h"
      ;;
    *)
      fail_test "unknown fixture submodule state: ${submodule_state}"
      ;;
  esac

  "${REAL_GIT}" -C "${fixture}" init -q
  "${REAL_GIT}" -C "${fixture}" config user.email "test@example.com"
  "${REAL_GIT}" -C "${fixture}" config user.name "Test"
  "${REAL_GIT}" -C "${fixture}" add LICENSE
  "${REAL_GIT}" -C "${fixture}" -c commit.gpgsign=false commit -q -m "fixture commit"
}

# 14a. Uninitialized checkout in --check and --dry-run fails without invoking git submodule update or cargo.
UNINIT_CHECK_FIXTURE="${TMP_ROOT}/fixture-uninit-check"
make_release_fixture_repo "${UNINIT_CHECK_FIXTURE}" "empty-dir"

rm -f "${GIT_SUBMODULE_LOG}" "${CARGO_SENTINEL}"
assert_fails_with \
  "uninitialized --check fails with submodule-not-initialized guidance" \
  "submodule third_party/sdk-rust is not initialized; run: git submodule update --init third_party/sdk-rust" \
  env -u SDK_RELEASE_TAG -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR \
    PATH="${GIT_SHIM_BIN}:${POISON_BIN}:${PATH}" \
    SDK_RELEASE_VERSION="0.1.0" \
    bash "${UNINIT_CHECK_FIXTURE}/scripts/build-core-release.sh" --check
[ ! -e "${GIT_SUBMODULE_LOG}" ] || fail_test "uninitialized --check unexpectedly invoked git submodule update"
[ ! -e "${CARGO_SENTINEL}" ] || fail_test "uninitialized --check unexpectedly invoked cargo"
pass_test "uninitialized --check never invokes git submodule update or cargo"

rm -f "${GIT_SUBMODULE_LOG}" "${CARGO_SENTINEL}"
assert_fails_with \
  "uninitialized --dry-run fails with submodule-not-initialized guidance" \
  "submodule third_party/sdk-rust is not initialized; run: git submodule update --init third_party/sdk-rust" \
  env -u SDK_RELEASE_TAG -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR \
    PATH="${GIT_SHIM_BIN}:${POISON_BIN}:${PATH}" \
    SDK_RELEASE_VERSION="0.1.0" \
    bash "${UNINIT_CHECK_FIXTURE}/scripts/build-core-release.sh" --dry-run
[ ! -e "${GIT_SUBMODULE_LOG}" ] || fail_test "uninitialized --dry-run unexpectedly invoked git submodule update"
[ ! -e "${CARGO_SENTINEL}" ] || fail_test "uninitialized --dry-run unexpectedly invoked cargo"
pass_test "uninitialized --dry-run never invokes git submodule update or cargo"

# 14b. Uninitialized checkout (empty third_party/sdk-rust dir) in build mode initializes submodule and packages archive.
UNINIT_BUILD_FIXTURE="${TMP_ROOT}/fixture-uninit-build"
make_release_fixture_repo "${UNINIT_BUILD_FIXTURE}" "empty-dir"
UNINIT_BUILD_OUT="${TMP_ROOT}/dist-uninit-build"
UNINIT_BUILD_TMP="${TMP_ROOT}/subtmp-uninit-build"
UNINIT_BUILD_CARGO_TARGET="${TMP_ROOT}/cargo-target-uninit-build"
mkdir -p "${UNINIT_BUILD_TMP}"
rm -f "${GIT_SUBMODULE_LOG}" "${STUB_CARGO_LOG}"

uninit_build_stderr="${TMP_ROOT}/uninit-build-stderr.log"
uninit_build_rc=0
env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
  PATH="${GIT_SHIM_BIN}:${STUB_RUST_BIN}:${PATH}" \
  TMPDIR="${UNINIT_BUILD_TMP}" \
  CARGO_TARGET_DIR="${UNINIT_BUILD_CARGO_TARGET}" \
  SDK_RELEASE_VERSION="0.1.0" \
  bash "${UNINIT_BUILD_FIXTURE}/scripts/build-core-release.sh" --output-dir "${UNINIT_BUILD_OUT}" \
  >/dev/null 2>"${uninit_build_stderr}" || uninit_build_rc=$?

if [ "${uninit_build_rc}" -ne 0 ]; then
  cat "${uninit_build_stderr}" >&2
  fail_test "build mode on uninitialized checkout failed (exit ${uninit_build_rc})"
fi
[ -s "${GIT_SUBMODULE_LOG}" ] || fail_test "build mode on uninitialized checkout did not invoke git submodule update"
[ "$(wc -l <"${GIT_SUBMODULE_LOG}" | tr -d '[:space:]')" -eq 1 ] \
  || fail_test "expected exactly 1 git submodule update call, got: $(cat "${GIT_SUBMODULE_LOG}")"
UNINIT_ARCHIVE="${UNINIT_BUILD_OUT}/libtemporal_blood_core-${HOST_ARCHIVE_OS}-${HOST_ARCHIVE_ARCH}.tar.gz"
[ -s "${UNINIT_ARCHIVE}" ] || fail_test "build mode on uninitialized checkout did not produce ${UNINIT_ARCHIVE}"
tar -tzf "${UNINIT_ARCHIVE}" | grep -Fxq "lib/libtemporalio_sdk_core_c_bridge.a" \
  || fail_test "uninitialized build archive missing lib/libtemporalio_sdk_core_c_bridge.a"
assert_no_leaked_tmp "uninitialized build mode cleans up temporary directories" "${UNINIT_BUILD_TMP}"
pass_test "build mode initializes empty third_party/sdk-rust dir and packages archive cleanly"

# 14c. Missing third_party/sdk-rust directory in build mode initializes submodule and packages archive.
MISSING_BUILD_FIXTURE="${TMP_ROOT}/fixture-missing-build"
make_release_fixture_repo "${MISSING_BUILD_FIXTURE}" "missing-dir"
MISSING_BUILD_OUT="${TMP_ROOT}/dist-missing-build"
MISSING_BUILD_TMP="${TMP_ROOT}/subtmp-missing-build"
MISSING_BUILD_CARGO_TARGET="${TMP_ROOT}/cargo-target-missing-build"
mkdir -p "${MISSING_BUILD_TMP}"
rm -f "${GIT_SUBMODULE_LOG}" "${STUB_CARGO_LOG}"

env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
  PATH="${GIT_SHIM_BIN}:${STUB_RUST_BIN}:${PATH}" \
  TMPDIR="${MISSING_BUILD_TMP}" \
  CARGO_TARGET_DIR="${MISSING_BUILD_CARGO_TARGET}" \
  SDK_RELEASE_VERSION="0.1.0" \
  bash "${MISSING_BUILD_FIXTURE}/scripts/build-core-release.sh" --output-dir "${MISSING_BUILD_OUT}" \
  >/dev/null 2>"${uninit_build_stderr}" \
  || { cat "${uninit_build_stderr}" >&2; fail_test "build mode with missing third_party/sdk-rust failed"; }
[ "$(wc -l <"${GIT_SUBMODULE_LOG}" | tr -d '[:space:]')" -eq 1 ] \
  || fail_test "expected 1 git submodule update call for missing dir, got: $(cat "${GIT_SUBMODULE_LOG}")"
[ -s "${MISSING_BUILD_OUT}/libtemporal_blood_core-${HOST_ARCHIVE_OS}-${HOST_ARCHIVE_ARCH}.tar.gz" ] \
  || fail_test "missing-dir build mode did not produce archive"
assert_no_leaked_tmp "missing-dir build mode cleans up temporary directories" "${MISSING_BUILD_TMP}"
pass_test "build mode initializes missing third_party/sdk-rust dir and packages archive cleanly"

# 14d. Submodule initialization failure fails cleanly without invoking cargo or leaving partial archives/temp dirs.
FAIL_INIT_FIXTURE="${TMP_ROOT}/fixture-fail-init"
make_release_fixture_repo "${FAIL_INIT_FIXTURE}" "empty-dir"
FAIL_INIT_OUT="${TMP_ROOT}/dist-fail-init"
FAIL_INIT_TMP="${TMP_ROOT}/subtmp-fail-init"
mkdir -p "${FAIL_INIT_TMP}"
rm -f "${GIT_SUBMODULE_LOG}" "${CARGO_SENTINEL}"

assert_fails_with \
  "build mode fails cleanly when git submodule update fails" \
  "failed to initialize submodule third_party/sdk-rust" \
  env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
    TEST_GIT_SUBMODULE_FAIL="1" \
    PATH="${GIT_SHIM_BIN}:${POISON_BIN}:${PATH}" \
    TMPDIR="${FAIL_INIT_TMP}" \
    SDK_RELEASE_VERSION="0.1.0" \
    bash "${FAIL_INIT_FIXTURE}/scripts/build-core-release.sh" --output-dir "${FAIL_INIT_OUT}"
[ -s "${GIT_SUBMODULE_LOG}" ] || fail_test "expected git submodule update to be attempted"
[ ! -e "${CARGO_SENTINEL}" ] || fail_test "cargo was invoked after git submodule update failed"
[ ! -e "${FAIL_INIT_OUT}" ] || fail_test "partial output directory created after git submodule update failed"
assert_no_leaked_tmp "submodule init failure leaves no temporary directories" "${FAIL_INIT_TMP}"
pass_test "submodule init failure aborts cleanly before build-core.sh with no partial outputs"

# 14e. Initialized checkout (symlink and gitdir file) skips git submodule update in build mode.
INIT_SYMLINK_FIXTURE="${TMP_ROOT}/fixture-init-symlink"
make_release_fixture_repo "${INIT_SYMLINK_FIXTURE}" "symlink"
INIT_SYMLINK_OUT="${TMP_ROOT}/dist-init-symlink"
INIT_SYMLINK_CARGO_TARGET="${TMP_ROOT}/cargo-target-init-symlink"
rm -f "${GIT_SUBMODULE_LOG}"

env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
  PATH="${GIT_SHIM_BIN}:${STUB_RUST_BIN}:${PATH}" \
  CARGO_TARGET_DIR="${INIT_SYMLINK_CARGO_TARGET}" \
  SDK_RELEASE_VERSION="0.1.0" \
  bash "${INIT_SYMLINK_FIXTURE}/scripts/build-core-release.sh" --output-dir "${INIT_SYMLINK_OUT}" \
  >/dev/null 2>"${uninit_build_stderr}" \
  || { cat "${uninit_build_stderr}" >&2; fail_test "initialized symlink checkout build mode failed"; }
[ ! -e "${GIT_SUBMODULE_LOG}" ] \
  || fail_test "initialized symlink checkout unexpectedly invoked git submodule update: $(cat "${GIT_SUBMODULE_LOG}")"
[ -s "${INIT_SYMLINK_OUT}/libtemporal_blood_core-${HOST_ARCHIVE_OS}-${HOST_ARCHIVE_ARCH}.tar.gz" ] \
  || fail_test "initialized symlink checkout did not produce archive"
pass_test "initialized symlink checkout skips git submodule update in build mode"

INIT_GITDIR_FIXTURE="${TMP_ROOT}/fixture-init-gitdir"
make_release_fixture_repo "${INIT_GITDIR_FIXTURE}" "gitdir-file"
INIT_GITDIR_OUT="${TMP_ROOT}/dist-init-gitdir"
INIT_GITDIR_CARGO_TARGET="${TMP_ROOT}/cargo-target-init-gitdir"
rm -f "${GIT_SUBMODULE_LOG}"

env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
  PATH="${GIT_SHIM_BIN}:${STUB_RUST_BIN}:${PATH}" \
  CARGO_TARGET_DIR="${INIT_GITDIR_CARGO_TARGET}" \
  SDK_RELEASE_VERSION="0.1.0" \
  bash "${INIT_GITDIR_FIXTURE}/scripts/build-core-release.sh" --output-dir "${INIT_GITDIR_OUT}" \
  >/dev/null 2>"${uninit_build_stderr}" \
  || { cat "${uninit_build_stderr}" >&2; fail_test "initialized gitdir-file checkout build mode failed"; }
[ ! -e "${GIT_SUBMODULE_LOG}" ] \
  || fail_test "initialized gitdir-file checkout unexpectedly invoked git submodule update: $(cat "${GIT_SUBMODULE_LOG}")"
[ -s "${INIT_GITDIR_OUT}/libtemporal_blood_core-${HOST_ARCHIVE_OS}-${HOST_ARCHIVE_ARCH}.tar.gz" ] \
  || fail_test "initialized gitdir-file checkout did not produce archive"
pass_test "initialized .git gitdir-file checkout skips git submodule update in build mode"

# 14f. Build mode with SDK_RELEASE_COMMIT set still checks git on PATH and fails cleanly when git is absent.
NO_GIT_BIN="${TMP_ROOT}/no-git-bin"
mkdir -p "${NO_GIT_BIN}"
for tool in bash env dirname uname grep mkdir rm cat tar gzip awk sed tr mktemp cp chmod ln sort mv date touch sha256sum shasum; do
  tool_path="$(command -v "${tool}" 2>/dev/null || true)"
  if [ -n "${tool_path}" ]; then
    ln -sf "${tool_path}" "${NO_GIT_BIN}/${tool}"
  fi
done

NO_GIT_OUT="${TMP_ROOT}/dist-no-git"
NO_GIT_TMP="${TMP_ROOT}/subtmp-no-git"
mkdir -p "${NO_GIT_TMP}"
assert_fails_with \
  "build mode with SDK_RELEASE_COMMIT set fails cleanly when git is absent" \
  "git is required on PATH to initialize submodule third_party/sdk-rust" \
  env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u TEMPORAL_CORE_LIB_DIR -u SDK_RELEASE_TAG -u DIST_DIR \
    PATH="${NO_GIT_BIN}" \
    TMPDIR="${NO_GIT_TMP}" \
    SDK_RELEASE_VERSION="0.1.0" \
    SDK_RELEASE_COMMIT="f601925c36e7" \
    bash "${FAIL_INIT_FIXTURE}/scripts/build-core-release.sh" --output-dir "${NO_GIT_OUT}"
[ ! -e "${NO_GIT_OUT}" ] || fail_test "output directory created when git was absent"
assert_no_leaked_tmp "missing-git submodule init failure leaves no temporary directories" "${NO_GIT_TMP}"

# 14g. TEMPORAL_CORE_LIB_DIR with libtemporalio_sdk_core_c_bridge.a never invokes git submodule update.
PREBUILT_NO_SUB_OUT="${TMP_ROOT}/dist-prebuilt-no-sub"
rm -f "${GIT_SUBMODULE_LOG}" "${CARGO_SENTINEL}"
env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u SDK_RELEASE_TAG -u DIST_DIR \
  PATH="${GIT_SHIM_BIN}:${POISON_BIN}:${PATH}" \
  SDK_RELEASE_VERSION="0.1.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
  bash "${INIT_SYMLINK_FIXTURE}/scripts/build-core-release.sh" --output-dir "${PREBUILT_NO_SUB_OUT}" \
  >/dev/null \
  || fail_test "TEMPORAL_CORE_LIB_DIR packaging failed with git shim"
[ ! -e "${GIT_SUBMODULE_LOG}" ] \
  || fail_test "TEMPORAL_CORE_LIB_DIR mode unexpectedly invoked git submodule update"
[ ! -e "${CARGO_SENTINEL}" ] \
  || fail_test "TEMPORAL_CORE_LIB_DIR mode unexpectedly invoked cargo"
pass_test "TEMPORAL_CORE_LIB_DIR packaging never invokes git submodule update or cargo"

rm -f "${GIT_SUBMODULE_LOG}" "${CARGO_SENTINEL}"
assert_fails_with \
  "TEMPORAL_CORE_LIB_DIR on uninitialized checkout fails in build-core.sh --check without git submodule update" \
  "submodule third_party/sdk-rust is not initialized" \
  env -u TARGET_TRIPLE -u CARGO_BUILD_TARGET -u SDK_RELEASE_TAG -u DIST_DIR \
    PATH="${GIT_SHIM_BIN}:${POISON_BIN}:${PATH}" \
    SDK_RELEASE_VERSION="0.1.0" \
    TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
    bash "${UNINIT_CHECK_FIXTURE}/scripts/build-core-release.sh" --output-dir "${TMP_ROOT}/dist-prebuilt-uninit"
[ ! -e "${GIT_SUBMODULE_LOG}" ] \
  || fail_test "TEMPORAL_CORE_LIB_DIR on uninitialized checkout unexpectedly invoked git submodule update"
[ ! -e "${CARGO_SENTINEL}" ] \
  || fail_test "TEMPORAL_CORE_LIB_DIR on uninitialized checkout unexpectedly invoked cargo"
pass_test "TEMPORAL_CORE_LIB_DIR never invokes git submodule update even when submodule is uninitialized"

printf '\nAll %d build-core-release.sh hermetic tests passed.\n' "${PASS_COUNT}"
