#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CORE_PACKAGE_MANIFEST="${REPO_ROOT}/pkg/temporal.core/package.blood"
DEFAULT_DEST_DIR="${REPO_ROOT}/pkg/temporal.core/native"
DEFAULT_REPO="mikeacjones/temporal-sdk-blood"

BRIDGE_STATIC_NAME="libtemporalio_sdk_core_c_bridge.a"
RELEASE_STATIC_NAME="libtemporal_blood_core.a"

MODE=""
TAG="${TEMPORAL_CORE_TAG:-${SDK_RELEASE_TAG:-}}"
REPO="${TEMPORAL_CORE_REPO:-${DEFAULT_REPO}}"
BASE_URL="${TEMPORAL_CORE_BASE_URL:-}"
OVERRIDE_OS="${TEMPORAL_CORE_OS:-}"
OVERRIDE_ARCH="${TEMPORAL_CORE_ARCH:-}"
DEST_DIR="${TEMPORAL_CORE_DEST:-${DEFAULT_DEST_DIR}}"
SKIP_HEADER_CHECK=0

TMP_DIR=""

cleanup() {
  [ -z "${TMP_DIR}" ] || rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/fetch-core.sh [OPTIONS]

Downloads the prebuilt native pkg/temporal.core archive for the host OS/arch
from GitHub Releases, verifies its SHA-256 digest against SHA256SUMS.txt, and
unpacks libtemporalio_sdk_core_c_bridge.a into pkg/temporal.core/native/ with
zero Rust/Cargo required.

Options:
  --tag <tag>           Release tag (e.g. v0.1.0). Defaults to v<version> read
                        from pkg/temporal.core/package.blood.
  --version <ver>       Alias for --tag (accepts 0.1.0 or v0.1.0).
  --repo <owner/repo>   GitHub repository slug (default: mikeacjones/temporal-sdk-blood).
  --base-url <url>      Override download base URL (default:
                        https://github.com/<repo>/releases/download/<tag>).
  --os <os>             Override target OS (linux, macos, darwin).
  --arch <arch>         Override target architecture (x86_64, amd64, arm64, aarch64).
  --dest <dir>          Destination native directory (default: pkg/temporal.core/native).
  --skip-header-check   Skip comparing the archive's C bridge header against an
                        existing <dest>/include/temporal-sdk-core-c-bridge.h.
  --check               Hermetically validate arguments, OS/arch detection, tag
                        resolution, and required tools without downloading.
  --dry-run             Run --check validations and print the planned download
                        URLs and unpack destination without modifying files.
  --help, -h            Print this help text.

Environment:
  TEMPORAL_CORE_TAG       Default for --tag (fallback: SDK_RELEASE_TAG).
  TEMPORAL_CORE_REPO      Default for --repo.
  TEMPORAL_CORE_BASE_URL  Default for --base-url.
  TEMPORAL_CORE_OS        Default for --os.
  TEMPORAL_CORE_ARCH      Default for --arch.
  TEMPORAL_CORE_DEST      Default for --dest.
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

set_mode() {
  local next="$1"
  if [ -n "${MODE}" ] && [ "${MODE}" != "${next}" ]; then
    usage_die "conflicting mode flags: --${MODE} and --${next}"
  fi
  MODE="${next}"
}

sha256_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print tolower($1)}'
  else
    die "neither sha256sum nor shasum is available on PATH"
  fi
}

read_manifest_version() {
  local manifest="$1"
  [ -s "${manifest}" ] || return 1
  sed -nE 's/^[[:space:]]*version:[[:space:]]*"([^"]+)".*/\1/p' "${manifest}" | head -n 1
}

normalize_os() {
  local raw="$1"
  case "${raw}" in
    Linux|linux) printf 'linux' ;;
    Darwin|darwin|macOS|macos) printf 'macos' ;;
    *) die "unsupported OS '${raw}' (supported: linux, macos/darwin)" ;;
  esac
}

normalize_arch() {
  local raw="$1"
  case "${raw}" in
    x86_64|amd64) printf 'x86_64' ;;
    arm64|aarch64) printf 'arm64' ;;
    *) die "unsupported architecture '${raw}' (supported: x86_64/amd64, arm64/aarch64)" ;;
  esac
}

download_file() {
  local url="$1"
  local output="$2"
  case "${url}" in
    https://*)
      curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --retry-delay 1 "${url}" -o "${output}" \
        || die "failed to download ${url}"
      ;;
    file://*|http://127.0.0.1:*|http://localhost:*|http://\[::1\]:*)
      curl -fsSL "${url}" -o "${output}" \
        || die "failed to download ${url}"
      ;;
    *)
      die "refusing insecure download URL '${url}' (use https://, or file:// / localhost for local testing)"
      ;;
  esac
}

extract_expected_sha256() {
  local sums_file="$1"
  local filename="$2"
  local matches count digest

  matches="$(awk -v target="${filename}" '
    {
      line = $0
      sub(/\r$/, "", line)
      if (line == "" || line ~ /^#/) next
      # Standard sha256sum / shasum format: "<64-hex>  <filename>" or "<64-hex> *<filename>"
      if (match(line, /^[0-9a-fA-F]{64}[ \t]+[*]?/)) {
        digest = tolower(substr(line, 1, 64))
        rest = substr(line, RLENGTH + 1)
        if (rest == target || rest == "./" target) {
          print digest
        }
      }
    }
  ' "${sums_file}")"

  if [ -z "${matches}" ]; then
    die "SHA256SUMS.txt does not contain an entry for ${filename}"
  fi

  count="$(printf '%s\n' "${matches}" | wc -l | tr -d '[:space:]')"
  if [ "${count}" -ne 1 ]; then
    die "SHA256SUMS.txt contains multiple (${count}) entries for ${filename}"
  fi

  digest="$(printf '%s' "${matches}" | tr -d '[:space:]')"
  printf '%s' "${digest}"
}

validate_tar_paths() {
  local archive="$1"
  local entry
  while IFS= read -r entry; do
    [ -n "${entry}" ] || continue
    case "${entry}" in
      /*|..|../*|*/..|*/../*)
        die "refusing archive containing unsafe path entry: ${entry}"
        ;;
    esac
  done < <(tar -tzf "${archive}")
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tag|--version)
      [ "$#" -ge 2 ] || usage_die "$1 requires a value"
      TAG="$2"
      shift 2
      ;;
    --tag=*|--version=*)
      TAG="${1#*=}"
      shift
      ;;
    --repo)
      [ "$#" -ge 2 ] || usage_die "--repo requires a value"
      REPO="$2"
      shift 2
      ;;
    --repo=*)
      REPO="${1#--repo=}"
      shift
      ;;
    --base-url)
      [ "$#" -ge 2 ] || usage_die "--base-url requires a value"
      BASE_URL="$2"
      shift 2
      ;;
    --base-url=*)
      BASE_URL="${1#--base-url=}"
      shift
      ;;
    --os)
      [ "$#" -ge 2 ] || usage_die "--os requires a value"
      OVERRIDE_OS="$2"
      shift 2
      ;;
    --os=*)
      OVERRIDE_OS="${1#--os=}"
      shift
      ;;
    --arch)
      [ "$#" -ge 2 ] || usage_die "--arch requires a value"
      OVERRIDE_ARCH="$2"
      shift 2
      ;;
    --arch=*)
      OVERRIDE_ARCH="${1#--arch=}"
      shift
      ;;
    --dest)
      [ "$#" -ge 2 ] || usage_die "--dest requires a directory path"
      DEST_DIR="$2"
      shift 2
      ;;
    --dest=*)
      DEST_DIR="${1#--dest=}"
      shift
      ;;
    --skip-header-check)
      SKIP_HEADER_CHECK=1
      shift
      ;;
    --check)
      set_mode "check"
      shift
      ;;
    --dry-run)
      set_mode "dry-run"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      usage_die "unknown argument: $1"
      ;;
  esac
done

MODE="${MODE:-fetch}"

if [ -z "${TAG}" ]; then
  manifest_ver="$(read_manifest_version "${CORE_PACKAGE_MANIFEST}" || true)"
  [ -n "${manifest_ver}" ] \
    || die "could not determine release tag (pass --tag vX.Y.Z or ensure ${CORE_PACKAGE_MANIFEST} defines version)"
  TAG="v${manifest_ver#v}"
else
  TAG="v${TAG#v}"
fi

if ! printf '%s' "${TAG}" | grep -qE '^v[0-9][0-9A-Za-z._+-]*$'; then
  die "invalid release tag '${TAG}' (expected vX.Y.Z)"
fi

if ! printf '%s' "${REPO}" | grep -qE '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'; then
  die "invalid GitHub repository '${REPO}' (expected owner/repo)"
fi

[ -n "${DEST_DIR}" ] || usage_die "--dest must not be empty"

RAW_OS="${OVERRIDE_OS:-$(uname -s)}"
RAW_ARCH="${OVERRIDE_ARCH:-$(uname -m)}"
TARGET_OS="$(normalize_os "${RAW_OS}")"
TARGET_ARCH="$(normalize_arch "${RAW_ARCH}")"

ARCHIVE_NAME="libtemporal_blood_core-${TARGET_OS}-${TARGET_ARCH}.tar.gz"
if [ -n "${BASE_URL}" ]; then
  EFFECTIVE_BASE_URL="${BASE_URL%/}"
else
  EFFECTIVE_BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
fi
ARCHIVE_URL="${EFFECTIVE_BASE_URL}/${ARCHIVE_NAME}"
SUMS_URL="${EFFECTIVE_BASE_URL}/SHA256SUMS.txt"

command -v curl >/dev/null 2>&1 || die "curl is required on PATH"
command -v tar >/dev/null 2>&1 || die "tar is required on PATH"
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  die "neither sha256sum nor shasum is available on PATH"
fi

case "${MODE}" in
  check)
    printf 'fetch-core: check passed (tag=%s, os=%s, arch=%s, archive=%s, dest=%s)\n' \
      "${TAG}" "${TARGET_OS}" "${TARGET_ARCH}" "${ARCHIVE_NAME}" "${DEST_DIR}"
    exit 0
    ;;
  dry-run)
    printf 'fetch-core: dry-run passed (tag=%s, os=%s, arch=%s)\n' \
      "${TAG}" "${TARGET_OS}" "${TARGET_ARCH}"
    printf 'fetch-core: would download archive: %s\n' "${ARCHIVE_URL}"
    printf 'fetch-core: would download checksums: %s\n' "${SUMS_URL}"
    printf 'fetch-core: would verify SHA-256 and unpack into: %s\n' "${DEST_DIR}"
    exit 0
    ;;
esac

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/temporal-fetch-core.XXXXXX")"
ARCHIVE_PATH="${TMP_DIR}/${ARCHIVE_NAME}"
SUMS_PATH="${TMP_DIR}/SHA256SUMS.txt"
EXTRACT_DIR="${TMP_DIR}/extract"

printf 'fetch-core: downloading %s\n' "${SUMS_URL}"
download_file "${SUMS_URL}" "${SUMS_PATH}"
[ -s "${SUMS_PATH}" ] || die "downloaded SHA256SUMS.txt is empty"

EXPECTED_SHA256="$(extract_expected_sha256 "${SUMS_PATH}" "${ARCHIVE_NAME}")"

printf 'fetch-core: downloading %s\n' "${ARCHIVE_URL}"
download_file "${ARCHIVE_URL}" "${ARCHIVE_PATH}"
[ -s "${ARCHIVE_PATH}" ] || die "downloaded archive is empty: ${ARCHIVE_NAME}"

ACTUAL_SHA256="$(sha256_file "${ARCHIVE_PATH}")"
if [ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]; then
  die "SHA-256 mismatch for ${ARCHIVE_NAME}: expected ${EXPECTED_SHA256}, got ${ACTUAL_SHA256}"
fi
printf 'fetch-core: verified SHA-256 (%s)\n' "${ACTUAL_SHA256}"

validate_tar_paths "${ARCHIVE_PATH}"

mkdir -p "${EXTRACT_DIR}"
tar -xzf "${ARCHIVE_PATH}" -C "${EXTRACT_DIR}" \
  || die "failed to extract ${ARCHIVE_NAME}"

EXTRACTED_STATIC="${EXTRACT_DIR}/lib/${RELEASE_STATIC_NAME}"
if [ ! -s "${EXTRACTED_STATIC}" ] && [ -s "${EXTRACT_DIR}/lib/${BRIDGE_STATIC_NAME}" ]; then
  EXTRACTED_STATIC="${EXTRACT_DIR}/lib/${BRIDGE_STATIC_NAME}"
fi
[ -s "${EXTRACTED_STATIC}" ] \
  || die "archive ${ARCHIVE_NAME} missing non-empty static library under lib/"

# Verify C bridge header parity when unpacking into an existing repository native/ dir.
EXISTING_HEADER="${DEST_DIR}/include/temporal-sdk-core-c-bridge.h"
EXTRACTED_HEADER="${EXTRACT_DIR}/include/temporal-sdk-core-c-bridge.h"
if [ "${SKIP_HEADER_CHECK}" -eq 0 ] && [ -f "${EXISTING_HEADER}" ] && [ -f "${EXTRACTED_HEADER}" ]; then
  if ! cmp -s "${EXISTING_HEADER}" "${EXTRACTED_HEADER}"; then
    die "C bridge header in ${ARCHIVE_NAME} differs from ${EXISTING_HEADER} (ABI mismatch; pass --skip-header-check to override)"
  fi
fi

# Atomically stage static library (and optional shared library) into <dest>/lib/.
mkdir -p "${DEST_DIR}/lib"
TMP_STATIC="${DEST_DIR}/lib/.${RELEASE_STATIC_NAME}.tmp.$$"
cp "${EXTRACTED_STATIC}" "${TMP_STATIC}"
chmod 0644 "${TMP_STATIC}"
mv -f "${TMP_STATIC}" "${DEST_DIR}/lib/${RELEASE_STATIC_NAME}"
ln -sfn "${RELEASE_STATIC_NAME}" "${DEST_DIR}/lib/${BRIDGE_STATIC_NAME}"

for ext in so dylib; do
  if [ -s "${EXTRACT_DIR}/lib/libtemporal_blood_core.${ext}" ]; then
    tmp_shared="${DEST_DIR}/lib/.libtemporal_blood_core.${ext}.tmp.$$"
    cp "${EXTRACT_DIR}/lib/libtemporal_blood_core.${ext}" "${tmp_shared}"
    chmod 0755 "${tmp_shared}"
    mv -f "${tmp_shared}" "${DEST_DIR}/lib/libtemporal_blood_core.${ext}"
    ln -sfn "libtemporal_blood_core.${ext}" "${DEST_DIR}/lib/libtemporalio_sdk_core_c_bridge.${ext}"
  fi
done

# Populate include/, VERSION, and LICENSE when unpacking into a standalone destination
# (without dirtying tracked files inside an existing repository checkout).
if [ ! -f "${EXISTING_HEADER}" ]; then
  if [ -d "${EXTRACT_DIR}/include" ]; then
    mkdir -p "${DEST_DIR}/include"
    cp -R "${EXTRACT_DIR}/include/." "${DEST_DIR}/include/"
  fi
  if [ -f "${EXTRACT_DIR}/VERSION" ]; then
    cp "${EXTRACT_DIR}/VERSION" "${DEST_DIR}/VERSION"
  fi
  if [ -f "${EXTRACT_DIR}/LICENSE" ]; then
    cp "${EXTRACT_DIR}/LICENSE" "${DEST_DIR}/LICENSE"
  fi
fi

printf 'fetch-core: installed %s into %s/lib/%s (tag=%s, sha256=%s)\n' \
  "${ARCHIVE_NAME}" "${DEST_DIR}" "${BRIDGE_STATIC_NAME}" "${TAG}" "${ACTUAL_SHA256}"
