#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/install-temporal-cli.sh [--version <ver>] [--sha256 <hex>] [--help]

Installs the Temporal CLI for Linux amd64 into ~/.temporal-cli/v<ver>/temporal
with dual SHA-256 verification against both the release's checksums.txt and the
pinned expected digest.

Environment:
  TEMPORAL_CLI_VERSION              Temporal CLI version (e.g. 1.10.0).
  TEMPORAL_CLI_LINUX_AMD64_SHA256   Expected SHA-256 hex digest for the archive.
EOF
}

VERSION="${TEMPORAL_CLI_VERSION:-}"
EXPECTED_SHA256="${TEMPORAL_CLI_LINUX_AMD64_SHA256:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      [ "$#" -ge 2 ] || { printf 'error: --version requires a value\n' >&2; exit 2; }
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#--version=}"
      shift
      ;;
    --sha256)
      [ "$#" -ge 2 ] || { printf 'error: --sha256 requires a value\n' >&2; exit 2; }
      EXPECTED_SHA256="$2"
      shift 2
      ;;
    --sha256=*)
      EXPECTED_SHA256="${1#--sha256=}"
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

[ -n "${VERSION}" ] || { printf 'error: TEMPORAL_CLI_VERSION or --version must be set\n' >&2; exit 1; }
[ -n "${EXPECTED_SHA256}" ] || { printf 'error: TEMPORAL_CLI_LINUX_AMD64_SHA256 or --sha256 must be set\n' >&2; exit 1; }

archive="temporal_cli_${VERSION}_linux_amd64.tar.gz"
base="https://github.com/temporalio/cli/releases/download/v${VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

curl -fsSL "${base}/${archive}" -o "${tmp}/${archive}"
curl -fsSL "${base}/checksums.txt" -o "${tmp}/checksums.txt"
(
  cd "${tmp}"
  grep "  ${archive}\$" checksums.txt > archive.sha256
  sha256sum -c archive.sha256
  printf '%s  %s\n' "${EXPECTED_SHA256}" "${archive}" | sha256sum -c -
)

dest="${HOME}/.temporal-cli/v${VERSION}"
mkdir -p "${dest}"
tar -xzf "${tmp}/${archive}" -C "${dest}" temporal
chmod +x "${dest}/temporal"
printf 'install-temporal-cli: installed Temporal CLI v%s to %s/temporal\n' "${VERSION}" "${dest}"
