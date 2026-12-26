#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FETCH_CORE="${REPO_ROOT}/scripts/fetch-core.sh"
BUILD_CORE_RELEASE="${REPO_ROOT}/scripts/build-core-release.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/temporal-fetch-core-test.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# Poisoned cargo, rustc, and git shims prove fetch-core.sh requires zero Rust or git.
POISON_BIN="${TMP_ROOT}/poison-bin"
POISON_SENTINEL="${TMP_ROOT}/poison-invoked"
mkdir -p "${POISON_BIN}"
for tool in cargo rustc git; do
  cat >"${POISON_BIN}/${tool}" <<EOF
#!/usr/bin/env bash
printf '%s\n' "${tool}" >>"${POISON_SENTINEL}"
printf 'ERROR: %s must not be invoked by fetch-core.sh\n' "${tool}" >&2
exit 99
EOF
  chmod +x "${POISON_BIN}/${tool}"
done

PASS_COUNT=0

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass_test() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$*"
}

sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print $1}'
  else
    shasum -a 256 "${file}" | awk '{print $1}'
  fi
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

# 1. --help exits 0 cleanly.
PATH="${POISON_BIN}:${PATH}" bash "${FETCH_CORE}" --help >/dev/null \
  || fail_test "--help failed"
pass_test "--help exits 0 cleanly"

# 2. --check derives default tag from pkg/temporal.core/package.blood and detects host OS/arch.
expected_ver="$(sed -nE 's/^[[:space:]]*version:[[:space:]]*"([^"]+)".*/\1/p' "${REPO_ROOT}/pkg/temporal.core/package.blood" | head -n 1)"
check_out="$(
  env -u TEMPORAL_CORE_TAG -u SDK_RELEASE_TAG -u TEMPORAL_CORE_OS -u TEMPORAL_CORE_ARCH -u TEMPORAL_CORE_BASE_URL \
    PATH="${POISON_BIN}:${PATH}" bash "${FETCH_CORE}" --check
)"
printf '%s\n' "${check_out}" | grep -Fq "tag=v${expected_ver}" \
  || fail_test "--check did not derive tag=v${expected_ver} from package.blood: ${check_out}"
pass_test "--check derives default tag from pkg/temporal.core/package.blood"

# 3. --dry-run normalizes OS/arch aliases (darwin->macos, aarch64->arm64, amd64->x86_64) and prints GitHub Release URLs.
dry_darwin_arm64="$(
  PATH="${POISON_BIN}:${PATH}" bash "${FETCH_CORE}" --dry-run --tag 0.1.0 --os darwin --arch aarch64
)"
printf '%s\n' "${dry_darwin_arm64}" | grep -Fq "https://github.com/mikeacjones/temporal-sdk-blood/releases/download/v0.1.0/libtemporal_blood_core-macos-arm64.tar.gz" \
  || fail_test "--dry-run darwin/aarch64 URL mismatch: ${dry_darwin_arm64}"
printf '%s\n' "${dry_darwin_arm64}" | grep -Fq "https://github.com/mikeacjones/temporal-sdk-blood/releases/download/v0.1.0/SHA256SUMS.txt" \
  || fail_test "--dry-run SHA256SUMS.txt URL mismatch: ${dry_darwin_arm64}"
pass_test "--dry-run normalizes darwin/aarch64 to macos-arm64 GitHub Release URL"

dry_linux_amd64="$(
  PATH="${POISON_BIN}:${PATH}" bash "${FETCH_CORE}" --dry-run --tag v0.1.0 --os Linux --arch amd64
)"
printf '%s\n' "${dry_linux_amd64}" | grep -Fq "libtemporal_blood_core-linux-x86_64.tar.gz" \
  || fail_test "--dry-run Linux/amd64 URL mismatch: ${dry_linux_amd64}"
pass_test "--dry-run normalizes Linux/amd64 to linux-x86_64 GitHub Release URL"

# 4. Build realistic deterministic release archives into a local file:// mirror using build-core-release.sh.
RELEASE_MIRROR="${TMP_ROOT}/release-mirror"
PREBUILT_DIR="${TMP_ROOT}/prebuilt"
mkdir -p "${RELEASE_MIRROR}" "${PREBUILT_DIR}"
printf '!<arch>\nfake-sdk-core-staticlib-payload-for-fetch-test\n' >"${PREBUILT_DIR}/libtemporalio_sdk_core_c_bridge.a"

SDK_RELEASE_TAG="v0.1.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
  bash "${BUILD_CORE_RELEASE}" --target aarch64-apple-darwin --output-dir "${RELEASE_MIRROR}" >/dev/null
SDK_RELEASE_TAG="v0.1.0" \
  TEMPORAL_CORE_LIB_DIR="${PREBUILT_DIR}" \
  bash "${BUILD_CORE_RELEASE}" --target x86_64-unknown-linux-gnu --output-dir "${RELEASE_MIRROR}" >/dev/null

MAC_ARCHIVE="libtemporal_blood_core-macos-arm64.tar.gz"
LIN_ARCHIVE="libtemporal_blood_core-linux-x86_64.tar.gz"
MAC_SHA="$(sha256_file "${RELEASE_MIRROR}/${MAC_ARCHIVE}")"
LIN_SHA="$(sha256_file "${RELEASE_MIRROR}/${LIN_ARCHIVE}")"
cat >"${RELEASE_MIRROR}/SHA256SUMS.txt" <<EOF
${LIN_SHA}  ${LIN_ARCHIVE}
${MAC_SHA}  ${MAC_ARCHIVE}
EOF

# 5. End-to-end fetch into standalone destination (zero Rust/Cargo/git).
STANDALONE_DEST="${TMP_ROOT}/standalone-native"
SUB_TMP_1="${TMP_ROOT}/subtmp-1"
mkdir -p "${SUB_TMP_1}"

PATH="${POISON_BIN}:${PATH}" TMPDIR="${SUB_TMP_1}" \
  bash "${FETCH_CORE}" \
    --tag v0.1.0 \
    --os darwin \
    --arch arm64 \
    --base-url "file://${RELEASE_MIRROR}" \
    --dest "${STANDALONE_DEST}" >/dev/null \
  || fail_test "fetch-core.sh failed for standalone destination"

cmp -s "${PREBUILT_DIR}/libtemporalio_sdk_core_c_bridge.a" "${STANDALONE_DEST}/lib/libtemporal_blood_core.a" \
  || fail_test "unpacked libtemporal_blood_core.a does not match source"
cmp -s "${PREBUILT_DIR}/libtemporalio_sdk_core_c_bridge.a" "${STANDALONE_DEST}/lib/libtemporalio_sdk_core_c_bridge.a" \
  || fail_test "unpacked libtemporalio_sdk_core_c_bridge.a alias does not resolve to staticlib"
[ -L "${STANDALONE_DEST}/lib/libtemporalio_sdk_core_c_bridge.a" ] \
  || fail_test "expected libtemporalio_sdk_core_c_bridge.a to be a symlink"
[ -s "${STANDALONE_DEST}/include/temporal-sdk-core-c-bridge.h" ] \
  || fail_test "standalone unpack missing include/temporal-sdk-core-c-bridge.h"
[ -s "${STANDALONE_DEST}/VERSION" ] \
  || fail_test "standalone unpack missing VERSION"
[ -s "${STANDALONE_DEST}/LICENSE" ] \
  || fail_test "standalone unpack missing LICENSE"
assert_no_leaked_tmp "standalone fetch cleans up temporary directories" "${SUB_TMP_1}"
pass_test "end-to-end fetch verifies SHA-256 and unpacks standalone destination"

# 6. End-to-end fetch into repo-style native/ dir with existing tracked header preserves clean layout.
REPO_STYLE_DEST="${TMP_ROOT}/repo-native"
mkdir -p "${REPO_STYLE_DEST}/include"
cp "${REPO_ROOT}/pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h" \
  "${REPO_STYLE_DEST}/include/temporal-sdk-core-c-bridge.h"

PATH="${POISON_BIN}:${PATH}" \
  bash "${FETCH_CORE}" \
    --tag v0.1.0 \
    --os linux \
    --arch x86_64 \
    --base-url "file://${RELEASE_MIRROR}" \
    --dest "${REPO_STYLE_DEST}" >/dev/null \
  || fail_test "fetch-core.sh failed for repo-style native/ destination"

cmp -s "${PREBUILT_DIR}/libtemporalio_sdk_core_c_bridge.a" "${REPO_STYLE_DEST}/lib/libtemporalio_sdk_core_c_bridge.a" \
  || fail_test "repo-style unpack staticlib mismatch"
[ ! -e "${REPO_STYLE_DEST}/VERSION" ] \
  || fail_test "repo-style unpack should not drop untracked VERSION into tracked native/ dir"
[ ! -e "${REPO_STYLE_DEST}/LICENSE" ] \
  || fail_test "repo-style unpack should not drop untracked LICENSE into tracked native/ dir"
pass_test "repo-style native/ unpack stages lib/ cleanly without dirtying tracked directory"

# 7. Header ABI mismatch fails unless --skip-header-check is passed.
MISMATCH_DEST="${TMP_ROOT}/mismatch-native"
mkdir -p "${MISMATCH_DEST}/include"
printf '/* mismatched header */\n' >"${MISMATCH_DEST}/include/temporal-sdk-core-c-bridge.h"

assert_fails_with \
  "C bridge header mismatch fails by default" \
  "ABI mismatch" \
  env PATH="${POISON_BIN}:${PATH}" \
    bash "${FETCH_CORE}" \
      --tag v0.1.0 \
      --os linux \
      --arch x86_64 \
      --base-url "file://${RELEASE_MIRROR}" \
      --dest "${MISMATCH_DEST}"
[ ! -e "${MISMATCH_DEST}/lib/libtemporalio_sdk_core_c_bridge.a" ] \
  || fail_test "staticlib should not be installed when header check fails"

PATH="${POISON_BIN}:${PATH}" \
  bash "${FETCH_CORE}" \
    --tag v0.1.0 \
    --os linux \
    --arch x86_64 \
    --base-url "file://${RELEASE_MIRROR}" \
    --dest "${MISMATCH_DEST}" \
    --skip-header-check >/dev/null \
  || fail_test "--skip-header-check should allow installation despite header difference"
[ -s "${MISMATCH_DEST}/lib/libtemporalio_sdk_core_c_bridge.a" ] \
  || fail_test "--skip-header-check did not install staticlib"
pass_test "--skip-header-check overrides header parity check when requested"

# 8. SHA-256 mismatch aborts before extraction and installs nothing.
BAD_SUM_MIRROR="${TMP_ROOT}/bad-sum-mirror"
mkdir -p "${BAD_SUM_MIRROR}"
cp "${RELEASE_MIRROR}/${LIN_ARCHIVE}" "${BAD_SUM_MIRROR}/${LIN_ARCHIVE}"
printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "${LIN_ARCHIVE}" \
  >"${BAD_SUM_MIRROR}/SHA256SUMS.txt"

BAD_SUM_DEST="${TMP_ROOT}/bad-sum-dest"
BAD_SUM_TMP="${TMP_ROOT}/subtmp-bad-sum"
mkdir -p "${BAD_SUM_TMP}"
assert_fails_with \
  "SHA-256 mismatch fails before extraction" \
  "SHA-256 mismatch" \
  env PATH="${POISON_BIN}:${PATH}" TMPDIR="${BAD_SUM_TMP}" \
    bash "${FETCH_CORE}" \
      --tag v0.1.0 \
      --os linux \
      --arch x86_64 \
      --base-url "file://${BAD_SUM_MIRROR}" \
      --dest "${BAD_SUM_DEST}"
[ ! -e "${BAD_SUM_DEST}" ] || fail_test "destination created despite SHA-256 mismatch"
assert_no_leaked_tmp "SHA-256 mismatch cleans up temporary directories" "${BAD_SUM_TMP}"

# 9. Missing entry in SHA256SUMS.txt fails cleanly.
MISSING_ENTRY_MIRROR="${TMP_ROOT}/missing-entry-mirror"
mkdir -p "${MISSING_ENTRY_MIRROR}"
cp "${RELEASE_MIRROR}/${LIN_ARCHIVE}" "${MISSING_ENTRY_MIRROR}/${LIN_ARCHIVE}"
printf '%s  %s\n' "${MAC_SHA}" "${MAC_ARCHIVE}" >"${MISSING_ENTRY_MIRROR}/SHA256SUMS.txt"

assert_fails_with \
  "missing archive entry in SHA256SUMS.txt fails" \
  "does not contain an entry" \
  env PATH="${POISON_BIN}:${PATH}" \
    bash "${FETCH_CORE}" \
      --tag v0.1.0 \
      --os linux \
      --arch x86_64 \
      --base-url "file://${MISSING_ENTRY_MIRROR}" \
      --dest "${TMP_ROOT}/missing-entry-dest"

# 10. Unsafe path traversal entry in tarball is rejected before extraction.
TRAVERSAL_MIRROR="${TMP_ROOT}/traversal-mirror"
TRAVERSAL_STAGE="${TMP_ROOT}/traversal-stage"
mkdir -p "${TRAVERSAL_MIRROR}" "${TRAVERSAL_STAGE}/sub"
printf 'evil\n' >"${TRAVERSAL_STAGE}/escape.txt"
(cd "${TRAVERSAL_STAGE}/sub" && tar -czf "${TRAVERSAL_MIRROR}/${LIN_ARCHIVE}" "../escape.txt")
TRAV_SHA="$(sha256_file "${TRAVERSAL_MIRROR}/${LIN_ARCHIVE}")"
printf '%s  %s\n' "${TRAV_SHA}" "${LIN_ARCHIVE}" >"${TRAVERSAL_MIRROR}/SHA256SUMS.txt"

assert_fails_with \
  "path traversal entry in tarball is rejected" \
  "unsafe path entry" \
  env PATH="${POISON_BIN}:${PATH}" \
    bash "${FETCH_CORE}" \
      --tag v0.1.0 \
      --os linux \
      --arch x86_64 \
      --base-url "file://${TRAVERSAL_MIRROR}" \
      --dest "${TMP_ROOT}/traversal-dest"

# 11. Reject insecure plain http:// non-localhost base URLs and invalid flags/arguments.
assert_fails_with \
  "plain http:// remote base URL is rejected" \
  "refusing insecure download URL" \
  env PATH="${POISON_BIN}:${PATH}" \
    bash "${FETCH_CORE}" \
      --tag v0.1.0 \
      --os linux \
      --arch x86_64 \
      --base-url "http://example.com/releases" \
      --dest "${TMP_ROOT}/http-dest"

assert_fails_with \
  "unsupported OS fails cleanly" \
  "unsupported OS" \
  env PATH="${POISON_BIN}:${PATH}" \
    bash "${FETCH_CORE}" --check --os windows --arch x86_64

assert_fails_with \
  "unsupported arch fails cleanly" \
  "unsupported architecture" \
  env PATH="${POISON_BIN}:${PATH}" \
    bash "${FETCH_CORE}" --check --os linux --arch riscv64

assert_exit_code_and_stderr \
  "unknown CLI flag fails with exit code 2" \
  2 \
  "unknown argument" \
  env PATH="${POISON_BIN}:${PATH}" \
    bash "${FETCH_CORE}" --not-a-flag

assert_exit_code_and_stderr \
  "conflicting --check and --dry-run fails with exit code 2" \
  2 \
  "conflicting mode flags" \
  env PATH="${POISON_BIN}:${PATH}" \
    bash "${FETCH_CORE}" --check --dry-run

# 12. Confirm cargo, rustc, and git were never invoked during any test above.
[ ! -e "${POISON_SENTINEL}" ] \
  || fail_test "poisoned tool unexpectedly invoked: $(cat "${POISON_SENTINEL}")"
pass_test "cargo, rustc, and git were never invoked by fetch-core.sh"

printf '\nAll %d fetch-core.sh hermetic tests passed.\n' "${PASS_COUNT}"
