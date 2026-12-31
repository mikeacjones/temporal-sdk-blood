#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
HARNESS_BIN=""

usage() {
  cat <<'EOF'
Usage: scripts/compare-sample-histories.sh [OPTIONS]

Runs live cross-SDK (Blood / Rust / Go) sample workflow execution, pairwise
normalized history comparison, complete raw-history cross-SDK replay, and
genuine nondeterminism negative controls against one shared Temporal dev server.

Modes & Options:
  --check                  Validate sample_matrix.json, all sample contracts,
                           harness manifests/lockfiles, and required tools
                           without launching workers or a server.
  --sample <name>          Restrict execution to a single matrix sample.
  --sdk <csv>              Comma-separated peer SDK filter (e.g. rust,go or rust).
                           Blood is always included as the primary SDK.
  --histories-dir <dir>    Directory for captured raw/normalized histories,
                           diffs, and worker logs (default: .artifacts/cross-sdk).
  --server <host:port>     Connect to an existing Temporal server instead of
                           starting an ephemeral `temporal server start-dev`.
  --help, -h               Print this help text.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

resolve_sample_harness_bin() {
  if [ -n "${HARNESS_BIN}" ]; then
    return 0
  fi
  if [ -n "${SAMPLE_HARNESS_BIN:-}" ]; then
    [ -x "${SAMPLE_HARNESS_BIN}" ] || die "SAMPLE_HARNESS_BIN is not executable: ${SAMPLE_HARNESS_BIN}"
    HARNESS_BIN="${SAMPLE_HARNESS_BIN}"
    return 0
  fi

  local bin_path="${REPO_ROOT}/.artifacts/bin/sample_harness_runner"
  local needs_build=0
  if [ ! -x "${bin_path}" ]; then
    needs_build=1
  elif [ -d "${REPO_ROOT}/tests/sample_harness" ]; then
    local newer
    newer="$(find "${REPO_ROOT}/tests/sample_harness" -name '*.blood' -newer "${bin_path}" -print -quit 2>/dev/null || true)"
    if [ -n "${newer}" ]; then
      needs_build=1
    fi
  fi

  if [ "${needs_build}" -eq 1 ]; then
    command -v blood >/dev/null 2>&1 || die "blood is required to build sample_harness.runner (or set SAMPLE_HARNESS_BIN to a prebuilt binary)"
    mkdir -p "$(dirname "${bin_path}")"
    local build_out
    if ! build_out="$(
      cd "${REPO_ROOT}"
      blood build sample_harness.runner.main -o "${bin_path}" 2>&1
    )"; then
      printf '%s\n' "${build_out}" >&2
      die "failed to build native sample_harness.runner binary"
    fi
  fi

  HARNESS_BIN="${bin_path}"
}

for arg in "$@"; do
  case "${arg}" in
    --help|-h)
      usage
      exit 0
      ;;
  esac
done

resolve_sample_harness_bin
exec "${HARNESS_BIN}" compare --repo-root "${REPO_ROOT}" "$@"
