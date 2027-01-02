#!/usr/bin/env bash
set -euo pipefail

EXPECTED_SUBMODULE_COMMIT="5aee6c924f036acff448acb07422745c7e348a95"
EXPECTED_HEADER_SHA256="11cd4b7aa5aa22ab9c8cb69cafe7bbaea2d4df6845e28d6951b6f03a60c20e70"
LIB_NAME="libtemporalio_sdk_core_c_bridge.a"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SUBMODULE_REL="third_party/sdk-rust"
SUBMODULE_DIR="${REPO_ROOT}/${SUBMODULE_REL}"
SUBMODULE_HEADER="${SUBMODULE_DIR}/crates/sdk-core-c-bridge/include/temporal-sdk-core-c-bridge.h"

NATIVE_DIR="${REPO_ROOT}/pkg/temporal.core/native"
CARGO_TOML="${NATIVE_DIR}/Cargo.toml"
CARGO_LOCK="${NATIVE_DIR}/Cargo.lock"
BUILD_RS="${NATIVE_DIR}/build.rs"
LIB_RS="${NATIVE_DIR}/src/lib.rs"
EXTENSION_SOURCES=(
  "${NATIVE_DIR}/src/connect.rs"
  "${NATIVE_DIR}/src/secrets.rs"
  "${NATIVE_DIR}/src/tls_policy.rs"
  "${NATIVE_DIR}/src/tracer.rs"
)
VENDORED_HEADER="${NATIVE_DIR}/include/temporal-sdk-core-c-bridge.h"
STAGED_LIB_DIR="${NATIVE_DIR}/lib"
STAGED_LIB="${STAGED_LIB_DIR}/${LIB_NAME}"
TARGET_DIR="${CARGO_TARGET_DIR:-${NATIVE_DIR}/target}"
TARGET_SUBDIR="${CARGO_BUILD_TARGET:+/${CARGO_BUILD_TARGET}}"
BUILT_LIB="${TARGET_DIR}${TARGET_SUBDIR}/release/${LIB_NAME}"

MODE="build"

usage() {
  cat <<'EOF'
Usage: scripts/build-core.sh [--check | --dry-run | --help]

Builds and stages Temporal's sdk-core-c-bridge static library into:
  pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a

Modes:
  (default)    Validate pin & header parity, build Cargo staticlib with --locked,
               and stage libtemporalio_sdk_core_c_bridge.a.
  --check      Hermetically validate submodule pin, wrapper files, header SHA-256
               parity, and tool availability without invoking Cargo.
  --dry-run    Run all --check validations and print the planned build/staging
               command without invoking Cargo or modifying files.
  --help, -h   Print this help text.

Environment:
  TEMPORAL_CORE_LIB_DIR
               Path to a directory containing a prebuilt
               libtemporalio_sdk_core_c_bridge.a. When set, skips Cargo and
               stages the prebuilt archive into pkg/temporal.core/native/lib/.
  CARGO_TARGET_DIR
               Optional Cargo target directory override (defaults to
               pkg/temporal.core/native/target).
  CARGO_BUILD_TARGET
               Optional Cargo target triple override; when set, stages from
               <target-dir>/<target-triple>/release/.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    die "neither sha256sum nor shasum is available on PATH"
  fi
}

check_submodule_and_header() {
  command -v git >/dev/null 2>&1 || die "git is required on PATH"

  local gitmodules="${REPO_ROOT}/.gitmodules"
  [ -f "${gitmodules}" ] || die "missing .gitmodules at ${gitmodules}"
  if ! grep -q "path = ${SUBMODULE_REL}" "${gitmodules}"; then
    die ".gitmodules does not declare submodule path ${SUBMODULE_REL}"
  fi

  if [ ! -d "${SUBMODULE_DIR}" ] || [ ! -e "${SUBMODULE_DIR}/.git" ]; then
    die "submodule ${SUBMODULE_REL} is not initialized; run: git submodule update --init ${SUBMODULE_REL}"
  fi

  local actual_commit
  actual_commit="$(git -C "${SUBMODULE_DIR}" rev-parse HEAD 2>/dev/null)" || \
    die "failed to resolve HEAD in submodule ${SUBMODULE_REL}"

  if [ "${actual_commit}" != "${EXPECTED_SUBMODULE_COMMIT}" ]; then
    die "submodule ${SUBMODULE_REL} is at ${actual_commit}, expected pinned commit ${EXPECTED_SUBMODULE_COMMIT}"
  fi

  [ -s "${SUBMODULE_HEADER}" ] || die "missing submodule C header: ${SUBMODULE_HEADER}"

  local submodule_sha vendored_sha
  submodule_sha="$(sha256_file "${SUBMODULE_HEADER}")"
  vendored_sha="$(sha256_file "${VENDORED_HEADER}")"

  if [ "${vendored_sha}" != "${submodule_sha}" ]; then
    die "vendored header SHA-256 mismatch: vendored=${vendored_sha} submodule=${submodule_sha} (${VENDORED_HEADER} vs ${SUBMODULE_HEADER})"
  fi
  if [ "${vendored_sha}" != "${EXPECTED_HEADER_SHA256}" ]; then
    die "header SHA-256 ${vendored_sha} does not match expected pinned digest ${EXPECTED_HEADER_SHA256}"
  fi
}

stage_archive() {
  local src="$1"
  [ -f "${src}" ] || die "archive to stage does not exist: ${src}"
  [ -s "${src}" ] || die "archive to stage is empty: ${src}"

  mkdir -p "${STAGED_LIB_DIR}"
  if [ -e "${STAGED_LIB}" ] && [ "${src}" -ef "${STAGED_LIB}" ]; then
    printf 'build-core: archive already staged at %s\n' "${STAGED_LIB}"
    return 0
  fi

  local tmp_dst="${STAGED_LIB}.tmp.$$"
  cp "${src}" "${tmp_dst}"
  mv -f "${tmp_dst}" "${STAGED_LIB}"
  printf 'build-core: staged %s -> %s\n' "${src}" "${STAGED_LIB}"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      MODE="check"
      shift
      ;;
    --dry-run)
      MODE="dry-run"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      printf 'error: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[ -s "${CARGO_TOML}" ] || die "missing or empty wrapper Cargo.toml: ${CARGO_TOML}"
[ -s "${CARGO_LOCK}" ] || die "missing or empty wrapper Cargo.lock: ${CARGO_LOCK}"
[ -s "${BUILD_RS}" ] || die "missing or empty wrapper build.rs: ${BUILD_RS}"
[ -s "${LIB_RS}" ] || die "missing or empty wrapper src/lib.rs: ${LIB_RS}"
for ext_src in "${EXTENSION_SOURCES[@]}"; do
  [ -s "${ext_src}" ] || die "missing or empty wrapper extension source: ${ext_src}"
done
[ -s "${VENDORED_HEADER}" ] || die "missing or empty vendored header: ${VENDORED_HEADER}"

if [ -n "${TEMPORAL_CORE_LIB_DIR:-}" ]; then
  # Validate prebuilt archive first so invalid TEMPORAL_CORE_LIB_DIR fails fast.
  PREBUILT_LIB="${TEMPORAL_CORE_LIB_DIR}/${LIB_NAME}"
  [ -f "${PREBUILT_LIB}" ] || die "TEMPORAL_CORE_LIB_DIR does not contain ${LIB_NAME}: ${PREBUILT_LIB}"
  [ -s "${PREBUILT_LIB}" ] || die "prebuilt archive in TEMPORAL_CORE_LIB_DIR is empty: ${PREBUILT_LIB}"

  # Always verify vendored header digest; verify full submodule parity if initialized or in check/dry-run.
  if [ "${MODE}" != "build" ] || [ -e "${SUBMODULE_DIR}/.git" ]; then
    check_submodule_and_header
  else
    vendored_sha="$(sha256_file "${VENDORED_HEADER}")"
    [ "${vendored_sha}" = "${EXPECTED_HEADER_SHA256}" ] \
      || die "vendored header SHA-256 ${vendored_sha} does not match expected pinned digest ${EXPECTED_HEADER_SHA256}"
  fi
else
  check_submodule_and_header
fi

case "${MODE}" in
  check)
    if [ -n "${TEMPORAL_CORE_LIB_DIR:-}" ]; then
      printf 'build-core: check passed (pin=%s, header_sha256=%s, prebuilt=%s)\n' \
        "${EXPECTED_SUBMODULE_COMMIT}" "${EXPECTED_HEADER_SHA256}" "${PREBUILT_LIB}"
    else
      cargo_path="$(command -v cargo 2>/dev/null || true)"
      rustc_path="$(command -v rustc 2>/dev/null || true)"
      if [ -n "${cargo_path}" ] && [ -n "${rustc_path}" ]; then
        printf 'build-core: check passed (pin=%s, header_sha256=%s, cargo=%s, rustc=%s)\n' \
          "${EXPECTED_SUBMODULE_COMMIT}" "${EXPECTED_HEADER_SHA256}" \
          "${cargo_path}" "${rustc_path}"
      else
        printf 'build-core: check passed (pin=%s, header_sha256=%s; cargo/rustc not on PATH — set TEMPORAL_CORE_LIB_DIR or install Rust to build)\n' \
          "${EXPECTED_SUBMODULE_COMMIT}" "${EXPECTED_HEADER_SHA256}"
      fi
    fi
    ;;
  dry-run)
    printf 'build-core: dry-run passed (pin=%s, header_sha256=%s)\n' \
      "${EXPECTED_SUBMODULE_COMMIT}" "${EXPECTED_HEADER_SHA256}"
    if [ -n "${TEMPORAL_CORE_LIB_DIR:-}" ]; then
      printf 'build-core: would stage %s -> %s (skipping Cargo)\n' "${PREBUILT_LIB}" "${STAGED_LIB}"
    else
      printf 'build-core: would run: cargo build --release --manifest-path %s --target-dir %s --locked\n' \
        "${CARGO_TOML}" "${TARGET_DIR}"
      printf 'build-core: would stage: %s -> %s\n' "${BUILT_LIB}" "${STAGED_LIB}"
    fi
    ;;
  build)
    if [ -n "${TEMPORAL_CORE_LIB_DIR:-}" ]; then
      stage_archive "${PREBUILT_LIB}"
    else
      command -v cargo >/dev/null 2>&1 || die "cargo is required on PATH (or set TEMPORAL_CORE_LIB_DIR)"
      command -v rustc >/dev/null 2>&1 || die "rustc is required on PATH (or set TEMPORAL_CORE_LIB_DIR)"
      cargo build --release --manifest-path "${CARGO_TOML}" --target-dir "${TARGET_DIR}" --locked
      stage_archive "${BUILT_LIB}"
    fi
    ;;
esac
