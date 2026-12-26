#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BUILD_CORE="${REPO_ROOT}/scripts/build-core.sh"
NATIVE_DIR="${REPO_ROOT}/pkg/temporal.core/native"
SUBMODULE_REL="third_party/sdk-rust"
SUBMODULE_DIR="${REPO_ROOT}/${SUBMODULE_REL}"
LICENSE_FILE="${REPO_ROOT}/LICENSE"
CORE_HEADER="${NATIVE_DIR}/include/temporal-sdk-core-c-bridge.h"
SHIM_HEADER="${NATIVE_DIR}/c_shim/temporal_blood_bridge.h"
STAGED_BRIDGE_LIB="${NATIVE_DIR}/lib/libtemporalio_sdk_core_c_bridge.a"

BRIDGE_STATIC_NAME="libtemporalio_sdk_core_c_bridge.a"
RELEASE_STATIC_NAME="libtemporal_blood_core.a"

MODE=""
TARGET_TRIPLE="${TARGET_TRIPLE:-}"
TARGET_TRIPLE_SET=0
OUTPUT_DIR="${DIST_DIR:-${REPO_ROOT}/dist}"

TMP_DIR=""
TMP_ARCHIVE=""

cleanup() {
  [ -z "${TMP_ARCHIVE}" ] || rm -f "${TMP_ARCHIVE}"
  [ -z "${TMP_DIR}" ] || rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/build-core-release.sh [--check | --dry-run] [--target <triple>] [--output-dir <dir>] [TARGET_TRIPLE]

Builds and packages the native pkg/temporal.core release archive:
  dist/libtemporal_blood_core-<os>-<arch>.tar.gz

Archive contents (symlink-free for Blood `Ffi.archives` compatibility):
  LICENSE
  VERSION
  include/temporal-sdk-core-c-bridge.h
  include/temporal_blood_bridge.h
  lib/libtemporalio_sdk_core_c_bridge.a
  (plus lib/libtemporalio_sdk_core_c_bridge.{so,dylib} if a shared library is produced)

Modes:
  (default)    Validate release metadata & layout, initialize
               third_party/sdk-rust if needed (when TEMPORAL_CORE_LIB_DIR is
               unset), build native library via scripts/build-core.sh (or stage
               from TEMPORAL_CORE_LIB_DIR), and write a deterministic .tar.gz
               archive into dist/.
  --check      Hermetically validate release env, target resolution, headers,
               LICENSE, and scripts/build-core.sh --check without invoking
               Cargo or modifying files.
  --dry-run    Run all --check validations and print the planned archive path,
               build command, and archive manifest without invoking Cargo or
               modifying files.
  --target <triple>
               Target Rust triple (e.g. aarch64-unknown-linux-gnu,
               x86_64-unknown-linux-gnu, aarch64-apple-darwin). May also be
               passed as a single positional argument or via TARGET_TRIPLE /
               CARGO_BUILD_TARGET.
  --output-dir <dir>
               Override output directory (default: dist/, or DIST_DIR).
  --help, -h   Print this help text.

Environment:
  SDK_RELEASE_VERSION
               Release version (e.g. 0.1.0). Required unless SDK_RELEASE_TAG
               is set.
  SDK_RELEASE_TAG
               Release git tag (e.g. v0.1.0). Required unless
               SDK_RELEASE_VERSION is set. If both are set they must match.
  SDK_RELEASE_COMMIT
               Optional commit SHA override (defaults to git rev-parse HEAD).
  TEMPORAL_CORE_LIB_DIR
               Optional directory containing a prebuilt static library
               (libtemporalio_sdk_core_c_bridge.a or libtemporal_blood_core.a).
               When set, Cargo is skipped and the prebuilt library is packaged.
  CARGO_TARGET_DIR
               Optional Cargo target directory override forwarded to
               scripts/build-core.sh.
  CARGO_BUILD_TARGET
               Optional Cargo target triple fallback when no --target or
               TARGET_TRIPLE is provided.
  DIST_DIR
               Optional output directory override (default: <repo>/dist).
  SOURCE_DATE_EPOCH
               Optional Unix timestamp for deterministic tar mtimes (defaults
               to the HEAD commit timestamp).
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage_die() {
  printf 'error: %s\n' "$*" >&2
  usage >&2
  exit 2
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

set_mode() {
  local next="$1"
  if [ -n "${MODE}" ] && [ "${MODE}" != "${next}" ]; then
    usage_die "conflicting mode flags: --${MODE} and --${next}"
  fi
  MODE="${next}"
}

set_target_triple() {
  local value="$1"
  [ -n "${value}" ] || usage_die "target triple must not be empty"
  if [ "${TARGET_TRIPLE_SET}" -eq 1 ]; then
    usage_die "target triple specified more than once: '${TARGET_TRIPLE}' and '${value}'"
  fi
  TARGET_TRIPLE="${value}"
  TARGET_TRIPLE_SET=1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      set_mode "check"
      shift
      ;;
    --dry-run)
      set_mode "dry-run"
      shift
      ;;
    --target)
      [ "$#" -ge 2 ] || usage_die "--target requires a target triple"
      set_target_triple "$2"
      shift 2
      ;;
    --target=*)
      set_target_triple "${1#--target=}"
      shift
      ;;
    --output-dir)
      [ "$#" -ge 2 ] || usage_die "--output-dir requires a directory path"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --output-dir=*)
      OUTPUT_DIR="${1#--output-dir=}"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --)
      shift
      if [ "$#" -gt 0 ]; then
        set_target_triple "$1"
        shift
      fi
      if [ "$#" -gt 0 ]; then
        usage_die "unexpected extra argument: $1"
      fi
      ;;
    -*)
      usage_die "unknown argument: $1"
      ;;
    *)
      set_target_triple "$1"
      shift
      ;;
  esac
done

MODE="${MODE:-build}"

if [ -z "${TARGET_TRIPLE}" ] && [ -n "${CARGO_BUILD_TARGET:-}" ]; then
  TARGET_TRIPLE="${CARGO_BUILD_TARGET}"
fi

[ -n "${OUTPUT_DIR}" ] || usage_die "output directory must not be empty"

# Resolve and validate release version / tag metadata.
RELEASE_VERSION="${SDK_RELEASE_VERSION:-${SDK_RELEASE_TAG:-}}"
[ -n "${RELEASE_VERSION}" ] \
  || die "SDK_RELEASE_VERSION or SDK_RELEASE_TAG must be set (e.g. SDK_RELEASE_VERSION=0.1.0 or SDK_RELEASE_TAG=v0.1.0)"
RELEASE_VERSION="${RELEASE_VERSION#v}"
RELEASE_TAG="${SDK_RELEASE_TAG:-v${RELEASE_VERSION}}"

if ! printf '%s' "${RELEASE_VERSION}" | grep -qE '^[0-9][0-9A-Za-z._+-]*$'; then
  die "invalid release version '${RELEASE_VERSION}' (expected SemVer-like identifier such as 0.1.0)"
fi

if [ -n "${SDK_RELEASE_VERSION:-}" ] && [ -n "${SDK_RELEASE_TAG:-}" ] && [ "${RELEASE_TAG#v}" != "${RELEASE_VERSION}" ]; then
  die "SDK_RELEASE_VERSION (${SDK_RELEASE_VERSION}) conflicts with SDK_RELEASE_TAG (${RELEASE_TAG})"
fi

# Resolve canonical (os, arch) from TARGET_TRIPLE or host uname.
if [ -n "${TARGET_TRIPLE}" ]; then
  RAW_ARCH="${TARGET_TRIPLE%%-*}"
  case "${TARGET_TRIPLE}" in
    *-linux-*) ARCHIVE_OS="linux" ;;
    *-apple-darwin*|*-darwin*) ARCHIVE_OS="macos" ;;
    *) die "unsupported target triple '${TARGET_TRIPLE}' (expected linux or darwin target)" ;;
  esac
else
  RAW_ARCH="$(uname -m)"
  case "$(uname -s)" in
    Linux) ARCHIVE_OS="linux" ;;
    Darwin) ARCHIVE_OS="macos" ;;
    *) die "unsupported host OS '$(uname -s)' (supported: Linux, Darwin)" ;;
  esac
fi

case "${RAW_ARCH}" in
  aarch64|arm64) ARCHIVE_ARCH="arm64" ;;
  x86_64|amd64) ARCHIVE_ARCH="x86_64" ;;
  *) die "unsupported architecture '${RAW_ARCH}' (supported: arm64/aarch64, x86_64/amd64)" ;;
esac

ARCHIVE_BASENAME="libtemporal_blood_core-${ARCHIVE_OS}-${ARCHIVE_ARCH}.tar.gz"
ARCHIVE_PATH="${OUTPUT_DIR}/${ARCHIVE_BASENAME}"
TARGET_LABEL="${TARGET_TRIPLE:-host}"

# Validate repository layout and required release inputs.
[ -f "${BUILD_CORE}" ] || die "missing core build script: ${BUILD_CORE}"
[ -s "${LICENSE_FILE}" ] || die "missing or empty LICENSE file: ${LICENSE_FILE}"
[ -s "${CORE_HEADER}" ] || die "missing or empty core C bridge header: ${CORE_HEADER}"
[ -s "${SHIM_HEADER}" ] || die "missing or empty Blood C shim header: ${SHIM_HEADER}"

if [ -n "${SDK_RELEASE_COMMIT:-}" ]; then
  COMMIT_SHA="${SDK_RELEASE_COMMIT}"
else
  command -v git >/dev/null 2>&1 || die "git is required on PATH to resolve commit SHA (or set SDK_RELEASE_COMMIT)"
  COMMIT_SHA="$(git -C "${REPO_ROOT}" rev-parse HEAD 2>/dev/null)" \
    || die "failed to resolve git HEAD commit SHA in ${REPO_ROOT}"
fi

if ! printf '%s' "${COMMIT_SHA}" | grep -qE '^[0-9a-fA-F]{7,40}$'; then
  die "invalid commit SHA '${COMMIT_SHA}'"
fi

# Validate prebuilt directory if provided, and run scripts/build-core.sh --check.
STATIC_LIB=""
SHARED_LIB=""
SHARED_LIB_EXT=""

find_shared_lib_in_dir() {
  local dir="$1"
  local candidate
  for candidate in \
    "${dir}/libtemporal_blood_core.so" \
    "${dir}/libtemporalio_sdk_core_c_bridge.so" \
    "${dir}/libtemporal_blood_core.dylib" \
    "${dir}/libtemporalio_sdk_core_c_bridge.dylib"; do
    if [ -f "${candidate}" ] && [ -s "${candidate}" ]; then
      SHARED_LIB="${candidate}"
      SHARED_LIB_EXT="${candidate##*.}"
      return 0
    fi
  done
  return 0
}

ensure_submodule_initialized() {
  if [ -d "${SUBMODULE_DIR}" ] && [ -e "${SUBMODULE_DIR}/.git" ]; then
    return 0
  fi

  command -v git >/dev/null 2>&1 \
    || die "git is required on PATH to initialize submodule ${SUBMODULE_REL}"

  printf 'build-core-release: initializing submodule %s\n' "${SUBMODULE_REL}"
  if ! git -C "${REPO_ROOT}" submodule update --init "${SUBMODULE_REL}"; then
    die "failed to initialize submodule ${SUBMODULE_REL} via 'git -C ${REPO_ROOT} submodule update --init ${SUBMODULE_REL}'"
  fi
}

if [ -n "${TEMPORAL_CORE_LIB_DIR:-}" ]; then
  [ -d "${TEMPORAL_CORE_LIB_DIR}" ] || die "TEMPORAL_CORE_LIB_DIR does not exist: ${TEMPORAL_CORE_LIB_DIR}"
  if [ -e "${TEMPORAL_CORE_LIB_DIR}/${BRIDGE_STATIC_NAME}" ]; then
    STATIC_LIB="${TEMPORAL_CORE_LIB_DIR}/${BRIDGE_STATIC_NAME}"
    TEMPORAL_CORE_LIB_DIR="${TEMPORAL_CORE_LIB_DIR}" bash "${BUILD_CORE}" --check >/dev/null
  elif [ -e "${TEMPORAL_CORE_LIB_DIR}/${RELEASE_STATIC_NAME}" ]; then
    STATIC_LIB="${TEMPORAL_CORE_LIB_DIR}/${RELEASE_STATIC_NAME}"
    [ -s "${STATIC_LIB}" ] \
      || die "prebuilt archive in TEMPORAL_CORE_LIB_DIR is empty: ${STATIC_LIB}"
    env -u TEMPORAL_CORE_LIB_DIR bash "${BUILD_CORE}" --check >/dev/null
  else
    die "TEMPORAL_CORE_LIB_DIR does not contain ${BRIDGE_STATIC_NAME} or ${RELEASE_STATIC_NAME}: ${TEMPORAL_CORE_LIB_DIR}"
  fi
  find_shared_lib_in_dir "${TEMPORAL_CORE_LIB_DIR}"
else
  if [ "${MODE}" = "build" ]; then
    ensure_submodule_initialized
  fi
  env -u TEMPORAL_CORE_LIB_DIR bash "${BUILD_CORE}" --check >/dev/null
fi

command -v tar >/dev/null 2>&1 || die "tar is required on PATH"
command -v gzip >/dev/null 2>&1 || die "gzip is required on PATH"

case "${MODE}" in
  check)
    printf 'build-core-release: check passed (version=%s, tag=%s, commit=%s, os=%s, arch=%s, target=%s, archive=%s)\n' \
      "${RELEASE_VERSION}" "${RELEASE_TAG}" "${COMMIT_SHA}" "${ARCHIVE_OS}" "${ARCHIVE_ARCH}" "${TARGET_LABEL}" "${ARCHIVE_PATH}"
    exit 0
    ;;
  dry-run)
    printf 'build-core-release: dry-run passed (version=%s, tag=%s, commit=%s, os=%s, arch=%s, target=%s)\n' \
      "${RELEASE_VERSION}" "${RELEASE_TAG}" "${COMMIT_SHA}" "${ARCHIVE_OS}" "${ARCHIVE_ARCH}" "${TARGET_LABEL}"
    if [ -n "${STATIC_LIB}" ]; then
      printf 'build-core-release: would package prebuilt staticlib: %s\n' "${STATIC_LIB}"
    else
      if [ -n "${TARGET_TRIPLE}" ]; then
        printf 'build-core-release: would run: CARGO_BUILD_TARGET=%s %s\n' "${TARGET_TRIPLE}" "${BUILD_CORE}"
      else
        printf 'build-core-release: would run: %s\n' "${BUILD_CORE}"
      fi
    fi
    printf 'build-core-release: would write archive: %s\n' "${ARCHIVE_PATH}"
    printf 'build-core-release: archive entries:\n'
    printf '  LICENSE\n'
    printf '  VERSION\n'
    printf '  include/temporal-sdk-core-c-bridge.h\n'
    printf '  include/temporal_blood_bridge.h\n'
    printf '  lib/%s\n' "${BRIDGE_STATIC_NAME}"
    if [ -n "${SHARED_LIB}" ]; then
      printf '  lib/libtemporalio_sdk_core_c_bridge.%s\n' "${SHARED_LIB_EXT}"
    fi
    exit 0
    ;;
esac

# Build mode: build staticlib if TEMPORAL_CORE_LIB_DIR was not supplied.
if [ -z "${STATIC_LIB}" ]; then
  if [ -n "${TARGET_TRIPLE}" ]; then
    CARGO_BUILD_TARGET="${TARGET_TRIPLE}" bash "${BUILD_CORE}"
  else
    env -u CARGO_BUILD_TARGET bash "${BUILD_CORE}"
  fi
  [ -s "${STAGED_BRIDGE_LIB}" ] || die "expected staged static library missing after build: ${STAGED_BRIDGE_LIB}"
  STATIC_LIB="${STAGED_BRIDGE_LIB}"

  CARGO_TARGET_BASE="${CARGO_TARGET_DIR:-${NATIVE_DIR}/target}"
  CARGO_RELEASE_DIR="${CARGO_TARGET_BASE}${TARGET_TRIPLE:+/${TARGET_TRIPLE}}/release"
  if [ -d "${CARGO_RELEASE_DIR}" ]; then
    find_shared_lib_in_dir "${CARGO_RELEASE_DIR}"
  fi
fi

# Stage deterministic archive tree in an ephemeral temp directory.
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/temporal-core-release.XXXXXX")"
STAGE_DIR="${TMP_DIR}/stage"
mkdir -p "${STAGE_DIR}/lib" "${STAGE_DIR}/include"

cp "${STATIC_LIB}" "${STAGE_DIR}/lib/${BRIDGE_STATIC_NAME}"
chmod 0644 "${STAGE_DIR}/lib/${BRIDGE_STATIC_NAME}"

if [ -n "${SHARED_LIB}" ]; then
  cp "${SHARED_LIB}" "${STAGE_DIR}/lib/libtemporalio_sdk_core_c_bridge.${SHARED_LIB_EXT}"
  chmod 0755 "${STAGE_DIR}/lib/libtemporalio_sdk_core_c_bridge.${SHARED_LIB_EXT}"
fi

cp "${CORE_HEADER}" "${STAGE_DIR}/include/temporal-sdk-core-c-bridge.h"
chmod 0644 "${STAGE_DIR}/include/temporal-sdk-core-c-bridge.h"
cp "${SHIM_HEADER}" "${STAGE_DIR}/include/temporal_blood_bridge.h"
chmod 0644 "${STAGE_DIR}/include/temporal_blood_bridge.h"

cp "${LICENSE_FILE}" "${STAGE_DIR}/LICENSE"
chmod 0644 "${STAGE_DIR}/LICENSE"

cat >"${STAGE_DIR}/VERSION" <<EOF
version=${RELEASE_VERSION}
tag=${RELEASE_TAG}
commit=${COMMIT_SHA}
os=${ARCHIVE_OS}
arch=${ARCHIVE_ARCH}
target=${TARGET_LABEL}
EOF
chmod 0644 "${STAGE_DIR}/VERSION"

# Determine reproducible timestamp for tar headers.
if [ -n "${SOURCE_DATE_EPOCH:-}" ]; then
  MTIME_EPOCH="${SOURCE_DATE_EPOCH}"
else
  MTIME_EPOCH="$(git -C "${REPO_ROOT}" show -s --format=%ct "${COMMIT_SHA}" 2>/dev/null || printf '0')"
fi
if ! printf '%s' "${MTIME_EPOCH}" | grep -qE '^[0-9]+$'; then
  die "invalid SOURCE_DATE_EPOCH timestamp '${MTIME_EPOCH}'"
fi

ARCHIVE_ENTRIES=(
  "LICENSE"
  "VERSION"
  "include/temporal-sdk-core-c-bridge.h"
  "include/temporal_blood_bridge.h"
  "lib/${BRIDGE_STATIC_NAME}"
)
if [ -n "${SHARED_LIB}" ]; then
  ARCHIVE_ENTRIES+=(
    "lib/libtemporalio_sdk_core_c_bridge.${SHARED_LIB_EXT}"
  )
fi

IFS=$'\n' ARCHIVE_ENTRIES=($(printf '%s\n' "${ARCHIVE_ENTRIES[@]}" | LC_ALL=C sort))
unset IFS

mkdir -p "${OUTPUT_DIR}"
TMP_ARCHIVE="${ARCHIVE_PATH}.tmp.$$"

if tar --version 2>/dev/null | grep -qi 'gnu tar'; then
  tar --format=ustar \
    --sort=name \
    --mtime="@${MTIME_EPOCH}" \
    --owner=0 \
    --group=0 \
    --numeric-owner \
    -C "${STAGE_DIR}" \
    -cf - \
    "${ARCHIVE_ENTRIES[@]}" \
    | gzip -n -9 >"${TMP_ARCHIVE}"
else
  # BSD tar (macOS): normalize mtimes and ownership deterministically.
  touch_stamp="$(date -u -r "${MTIME_EPOCH}" '+%Y%m%d%H%M.%S' 2>/dev/null \
    || date -u -d "@${MTIME_EPOCH}" '+%Y%m%d%H%M.%S' 2>/dev/null \
    || printf '197001010000.00')"
  for entry in "${ARCHIVE_ENTRIES[@]}"; do
    TZ=UTC touch -h -t "${touch_stamp}" "${STAGE_DIR}/${entry}" 2>/dev/null \
      || TZ=UTC touch -t "${touch_stamp}" "${STAGE_DIR}/${entry}"
  done
  COPYFILE_DISABLE=1 tar --format ustar \
    --uid 0 \
    --gid 0 \
    --uname "" \
    --gname "" \
    -C "${STAGE_DIR}" \
    -cf - \
    "${ARCHIVE_ENTRIES[@]}" \
    | gzip -n -9 >"${TMP_ARCHIVE}"
fi

[ -s "${TMP_ARCHIVE}" ] || die "generated release archive is empty: ${TMP_ARCHIVE}"
tar -tzf "${TMP_ARCHIVE}" >/dev/null || die "generated release archive failed tar verification"

mv -f "${TMP_ARCHIVE}" "${ARCHIVE_PATH}"
TMP_ARCHIVE=""

ARCHIVE_SHA256="$(sha256_file "${ARCHIVE_PATH}")"
printf 'build-core-release: packaged %s (sha256=%s, version=%s, commit=%s)\n' \
  "${ARCHIVE_PATH}" "${ARCHIVE_SHA256}" "${RELEASE_VERSION}" "${COMMIT_SHA}"
