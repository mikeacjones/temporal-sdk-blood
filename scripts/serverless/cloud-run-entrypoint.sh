#!/usr/bin/env bash
# Stage, verify, build, or launch the Cloud Run Worker Pool entrypoint.
#
# Modes:
#   --check                Validate script + stage temp workspace + run blood check
#   --stage-only <dir>     Stage the runnable workspace into <dir> and exit
#   --build-only <output>  Stage in a temp dir, build release binary to <output>, clean up
#   --run [binary]         Generate bounded fallback ID if unset and exec binary as PID 1
#   -h, --help             Show usage
#
# Consumer grants match pkg/temporal.integration/package.blood verbatim, adding
# .Stdio only on the staged executable so stderr logs are observable.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
MAIN_SOURCE="${SCRIPT_DIR}/cloud_run_main.blood"
BLOOD="${BLOOD:-blood}"

usage() {
  cat <<'EOF'
Usage: bash scripts/serverless/cloud-run-entrypoint.sh [MODE]

Stage, verify, build, or run the Temporal Cloud Run Worker Pool entrypoint.

Modes:
  --check                Validate script syntax, stage a temp workspace, and run blood check
  --stage-only <dir>     Stage the runnable Blood workspace into <dir>
  --build-only <output>  Build the release worker binary into <output> using a temp workspace
  --run [binary]         Set CLOUD_RUN_FALLBACK_ID once (if unset) and exec binary as PID 1
  -h, --help             Show this help message

Environment:
  BLOOD                  Path to Blood compiler binary (default: blood)
  CLOUD_RUN_WORKER_BIN   Default binary path for --run (default: /usr/local/bin/cloud-run-worker)
  CLOUD_RUN_FALLBACK_ID  Optional pre-generated fallback instance ID
EOF
}

read_toolchain() {
  local toolchain
  toolchain="$(sed -n 's/^[[:space:]]*toolchain:[[:space:]]*"\([^"]*\)".*/\1/p' "${REPO_ROOT}/workspace.blood" | head -n 1)"
  if [[ -z "${toolchain}" ]]; then
    echo "error: could not parse toolchain version from ${REPO_ROOT}/workspace.blood" >&2
    exit 1
  fi
  printf '%s' "${toolchain}"
}

generate_fallback_id() {
  local raw=""
  if [[ -r /proc/sys/kernel/random/uuid ]]; then
    raw="$(tr -d '\r\n' < /proc/sys/kernel/random/uuid)"
  elif command -v uuidgen >/dev/null 2>&1; then
    raw="$(uuidgen | tr '[:upper:]' '[:lower:]' | tr -d '\r\n')"
  else
    raw="$(hostname 2>/dev/null || echo 'cloud-run')-$$-$(date +%s 2>/dev/null || echo 0)"
  fi
  printf '%s' "${raw}" | tr -c 'A-Za-z0-9._-' '-' | sed 's/^-*//; s/-*$//' | cut -c1-128
}

stage_workspace() {
  local dest="$1"
  local toolchain
  toolchain="$(read_toolchain)"

  if [[ ! -f "${MAIN_SOURCE}" ]]; then
    echo "error: missing entrypoint source: ${MAIN_SOURCE}" >&2
    exit 1
  fi

  mkdir -p "${dest}/pkg" "${dest}/app"
  for pkg_dir in \
    temporal \
    temporal.worker \
    temporal.testing \
    temporal.env \
    temporal.core; do
    if [[ ! -d "${REPO_ROOT}/pkg/${pkg_dir}" ]]; then
      echo "error: missing SDK package: ${REPO_ROOT}/pkg/${pkg_dir}" >&2
      exit 1
    fi
    cp -R "${REPO_ROOT}/pkg/${pkg_dir}" "${dest}/pkg/${pkg_dir}"
  done

  # Exclude unit/integration test files and test_deps from the staged runtime workspace.
  find "${dest}/pkg" -name '*_tests.blood' -delete
  for manifest in "${dest}"/pkg/*/package.blood; do
    grep -v 'test_deps:' "${manifest}" > "${manifest}.tmp"
    mv "${manifest}.tmp" "${manifest}"
  done

  cat > "${dest}/workspace.blood" <<EOF
Workspace {
    toolchain: "${toolchain}"
    members: [
        "pkg/temporal",
        "pkg/temporal.worker",
        "pkg/temporal.testing",
        "pkg/temporal.env",
        "pkg/temporal.core",
        "app"
    ]
}
EOF

  # Consumer grants mirror pkg/temporal.integration/package.blood, adding .Stdio
  # strictly on the staged executable for observable stderr logging.
  cat > "${dest}/app/package.blood" <<'EOF'
Package {
    name: "serverless.cloud_run"
    version: "0.1.0"
    entry: "serverless.cloud_run.main"
    caps: [.Clock, .Scheduler, .Env, .Net, .Fs, .Process, .Stdio]
    deps: [
        Dep { name: "temporal" }
        Dep { name: "temporal.worker", caps: [.Scheduler] }
        Dep { name: "temporal.testing", caps: [.Scheduler] }
        Dep { name: "temporal.env", caps: [.Env, .Fs, .Net, .Process] }
        Dep { name: "temporal.core", caps: [.Scheduler], allow_ffi: true }
    ]
}
EOF

  cp "${MAIN_SOURCE}" "${dest}/app/main.blood"
}

run_check() {
  bash -n "$0"
  if ! command -v "${BLOOD}" >/dev/null 2>&1; then
    echo "error: Blood compiler '${BLOOD}' not found on PATH" >&2
    exit 1
  fi
  local tmp_dir
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/temporal-cloud-run-check.XXXXXX")"
  trap "rm -rf '${tmp_dir}'" EXIT
  stage_workspace "${tmp_dir}"
  (cd "${tmp_dir}" && "${BLOOD}" check --all-errors --format=compact app)
  echo "ok: cloud-run-entrypoint check passed"
}

run_build_only() {
  local output_path="$1"
  local build_mode="${2:-}"
  if [[ -z "${output_path}" ]]; then
    echo "error: --build-only requires an output binary path" >&2
    exit 2
  fi
  if ! command -v "${BLOOD}" >/dev/null 2>&1; then
    echo "error: Blood compiler '${BLOOD}' not found on PATH" >&2
    exit 1
  fi
  local abs_out
  abs_out="$(cd "$(dirname "${output_path}")" && pwd)/$(basename "${output_path}")"
  local tmp_dir
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/temporal-cloud-run-build.XXXXXX")"
  trap "rm -rf '${tmp_dir}'" EXIT
  stage_workspace "${tmp_dir}"
  if [[ "${build_mode}" == "--debug" || "${CLOUD_RUN_BUILD_DEBUG:-0}" == "1" ]]; then
    (cd "${tmp_dir}" && "${BLOOD}" build app -o "${abs_out}")
  else
    (cd "${tmp_dir}" && "${BLOOD}" build --release app -o "${abs_out}")
  fi
  echo "ok: built ${abs_out}"
}

run_exec() {
  local bin="${1:-${CLOUD_RUN_WORKER_BIN:-/usr/local/bin/cloud-run-worker}}"
  if [[ ! -x "${bin}" ]]; then
    echo "error: worker binary is not executable: ${bin}" >&2
    exit 1
  fi
  if [[ -z "${CLOUD_RUN_FALLBACK_ID:-}" ]]; then
    export CLOUD_RUN_FALLBACK_ID
    CLOUD_RUN_FALLBACK_ID="$(generate_fallback_id)"
  fi
  exec "${bin}"
}

case "${1:---run}" in
  -h|--help)
    usage
    ;;
  --check)
    run_check
    ;;
  --stage-only)
    if [[ $# -lt 2 || -z "${2}" ]]; then
      echo "error: --stage-only requires a destination directory" >&2
      usage >&2
      exit 2
    fi
    stage_workspace "$2"
    echo "ok: staged Cloud Run Worker Pool workspace at $2"
    ;;
  --build-only)
    if [[ $# -lt 2 || -z "${2}" ]]; then
      echo "error: --build-only requires an output path" >&2
      usage >&2
      exit 2
    fi
    run_build_only "$2" "${3:-}"
    ;;
  --run)
    shift || true
    run_exec "${1:-}"
    ;;
  *)
    echo "error: unknown option '$1'" >&2
    usage >&2
    exit 2
    ;;
esac
