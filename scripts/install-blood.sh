#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/install-blood.sh [--version <ver>] [--help]

Installs the Blood toolchain for Linux x86_64 into ~/.blood with SHA-256
verification against the release's SHA256SUMS.txt.

Environment:
  BLOOD_VERSION   Blood toolchain version to install (overridden by --version).
EOF
}

VERSION="${BLOOD_VERSION:-}"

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

[ -n "${VERSION}" ] || { printf 'error: BLOOD_VERSION or --version must be set\n' >&2; exit 1; }

archive="blood-${VERSION}-linux-x86_64.tar.gz"
base="https://github.com/anomalyco/blood/releases/download/v${VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

curl -fsSL "${base}/${archive}" -o "${tmp}/${archive}"
curl -fsSL "${base}/SHA256SUMS.txt" -o "${tmp}/SHA256SUMS.txt"
(
  cd "${tmp}"
  grep "  ${archive}\$" SHA256SUMS.txt > archive.sha256
  sha256sum -c archive.sha256
)

dest="${HOME}/.blood/toolchains/v${VERSION}"
mkdir -p "${dest}" "${HOME}/.blood/bin"
tar -xzf "${tmp}/${archive}" -C "${dest}"
ln -sfn "toolchains/v${VERSION}" "${HOME}/.blood/default"
ln -sfn "../default/blood" "${HOME}/.blood/bin/blood"
printf 'install-blood: installed Blood v%s to %s\n' "${VERSION}" "${dest}"
