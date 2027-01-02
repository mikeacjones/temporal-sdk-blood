#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

RUST_MANIFEST="${REPO_ROOT}/tests/cross_replay/rust_harness/Cargo.toml"
RUST_TARGET_DIR="${CARGO_TARGET_DIR:-${REPO_ROOT}/tests/cross_replay/rust_harness/target}"
RUST_BIN="${RUST_TARGET_DIR}/debug/cross-replay-rust"
BLOOD_HARNESS_REL="tests/cross_replay/blood_harness"
BLOOD_HARNESS_DIR="${REPO_ROOT}/${BLOOD_HARNESS_REL}"

MODE="run"
SERVER_ADDR=""
HISTORIES_DIR=""
KEEP_HISTORIES=0
DEV_SERVER_PID=""
TMP_ROOT=""

cleanup() {
  if [ -n "${DEV_SERVER_PID}" ]; then
    kill "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
    wait "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
  fi
  if [ -n "${TMP_ROOT}" ] && [ "${KEEP_HISTORIES}" -eq 0 ]; then
    rm -rf "${TMP_ROOT}"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/cross-replay.sh [OPTIONS]

Runs bidirectional Rust <-> Blood cross-SDK workflow history replay across 5
scenarios (+ negative non-determinism control):
  1. activity_retries       (ActivityRetryWorkflow)
  2. cancel_with_cleanup    (CancelWithCleanupWorkflow + detached cleanup)
  3. signal_query_update    (SignalQueryUpdateWorkflow)
  4. continue_as_new        (ContinueAsNewWorkflow)
  5. compatible_evolution   (CompatibleEvolutionWorkflow v1 -> v2)

Modes:
  (default)             Record histories from Rust (live Temporal dev server)
                        and Blood (real ADR-0003 Engine), then replay in all 4
                        directions: Rust->Blood, Blood->Rust, Rust->Rust,
                        Blood->Blood.
  --check               Validate harness files, pinned submodule, and toolchain
                        availability without building or executing workflows.
  --dry-run             Run --check and print planned commands without executing.
  --help, -h            Print this help text.

Options:
  --server <host:port>  Connect to an existing Temporal server instead of
                        starting an ephemeral `temporal server start-dev`.
  --histories-dir <dir> Write exported Rust & Blood histories under <dir> and
                        preserve them after the run.

Environment:
  BLOOD_BIN             Path to `blood` executable (default: `blood` on PATH).
  BLOOD_DOCKER_IMAGE    Optional Linux container image (e.g. blood-linux-runner:latest)
                        used when native `blood` is unavailable on host OS.
  BLOOD_TOOLCHAIN_DIR   Host directory containing Linux `blood` toolchain when
                        using BLOOD_DOCKER_IMAGE.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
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
    --server)
      [ "$#" -ge 2 ] || die "--server requires a value"
      SERVER_ADDR="$2"
      shift 2
      ;;
    --histories-dir)
      [ "$#" -ge 2 ] || die "--histories-dir requires a value"
      HISTORIES_DIR="$2"
      KEEP_HISTORIES=1
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

# Resolve Blood invocation (native `blood` or optional Docker fallback for macOS dev hosts).
BLOOD_EXEC_MODE=""
BLOOD_RESOLVED="${BLOOD_BIN:-}"
if [ -n "${BLOOD_RESOLVED}" ] && [ -x "${BLOOD_RESOLVED}" ]; then
  BLOOD_EXEC_MODE="native"
elif command -v blood >/dev/null 2>&1; then
  BLOOD_RESOLVED="$(command -v blood)"
  BLOOD_EXEC_MODE="native"
elif command -v docker >/dev/null 2>&1; then
  DEFAULT_TOOLCHAIN_DIR="${HOME}/.blood/toolchains/v0.0.30"
  BLOOD_TOOLCHAIN_DIR="${BLOOD_TOOLCHAIN_DIR:-${DEFAULT_TOOLCHAIN_DIR}}"
  BLOOD_DOCKER_IMAGE="${BLOOD_DOCKER_IMAGE:-blood-linux-runner:latest}"
  if [ -x "${BLOOD_TOOLCHAIN_DIR}/blood" ] && docker image inspect "${BLOOD_DOCKER_IMAGE}" >/dev/null 2>&1; then
    BLOOD_EXEC_MODE="docker"
  fi
fi

run_blood() {
  if [ "${BLOOD_EXEC_MODE}" = "native" ]; then
    (cd "${REPO_ROOT}" && "${BLOOD_RESOLVED}" "$@")
  elif [ "${BLOOD_EXEC_MODE}" = "docker" ]; then
    local pkg_cache="${BLOOD_PKG_CACHE:-/tmp/blood-pkg-cache}"
    mkdir -p "${pkg_cache}"
    docker run --rm \
      -v "${BLOOD_TOOLCHAIN_DIR}:/opt/blood:ro" \
      -v "${pkg_cache}:/home/runner/.cache/blood" \
      -v "${REPO_ROOT}:/work" \
      -w /work \
      "${BLOOD_DOCKER_IMAGE}" \
      /opt/blood/blood "$@"
  else
    die "blood 0.0.30 is not available on PATH (and no Docker fallback found)"
  fi
}

pick_free_port() {
  python3 - <<'PY'
import socket
with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
PY
}

wait_for_port() {
  local host="$1"
  local port="$2"
  local attempts=60
  while [ "${attempts}" -gt 0 ]; do
    if python3 -c "import socket; s=socket.create_connection(('${host}', ${port}), 0.2); s.close()" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.25
    attempts=$((attempts - 1))
  done
  return 1
}

[ -f "${RUST_MANIFEST}" ] || die "missing Rust harness manifest: ${RUST_MANIFEST}"
[ -f "${BLOOD_HARNESS_DIR}/package.blood" ] || die "missing Blood harness manifest: ${BLOOD_HARNESS_DIR}/package.blood"
[ -d "${REPO_ROOT}/third_party/sdk-rust/crates/sdk" ] || die "third_party/sdk-rust submodule is not initialized; run: git submodule update --init third_party/sdk-rust"

if [ "${MODE}" = "check" ]; then
  printf 'cross-replay: check passed (rust_manifest=%s, blood_harness=%s, blood_mode=%s, cargo=%s, temporal=%s)\n' \
    "${RUST_MANIFEST}" \
    "${BLOOD_HARNESS_DIR}" \
    "${BLOOD_EXEC_MODE:-missing}" \
    "$(command -v cargo 2>/dev/null || echo missing)" \
    "$(command -v temporal 2>/dev/null || echo missing)"
  exit 0
fi

if [ "${MODE}" = "dry-run" ]; then
  printf 'cross-replay: dry-run (blood_mode=%s)\n' "${BLOOD_EXEC_MODE:-missing}"
  printf '  1. cargo build --manifest-path %s\n' "${RUST_MANIFEST}"
  printf '  2. blood check %s --all-errors\n' "${BLOOD_HARNESS_REL}"
  printf '  3. %s record --server <ephemeral-dev-server> --out-dir <histories>/rust\n' "${RUST_BIN}"
  printf '  4. blood run cross_replay.main -- record <histories>/blood\n'
  printf '  5. Rust -> Blood: blood run cross_replay.main -- replay <histories>/rust\n'
  printf '  6. Blood -> Rust: %s replay --in-dir <histories>/blood\n' "${RUST_BIN}"
  printf '  7. Self-replay:   Rust -> Rust & Blood -> Blood\n'
  exit 0
fi

command -v cargo >/dev/null 2>&1 || die "cargo is required on PATH"
[ -n "${BLOOD_EXEC_MODE}" ] || die "blood 0.0.30 is required (native on PATH or Docker fallback)"

if [ -z "${HISTORIES_DIR}" ]; then
  # Put histories under repo-local .tmp when using Docker so container mount sees them cleanly.
  TMP_ROOT="${REPO_ROOT}/tests/cross_replay/.tmp-histories-$$"
  HISTORIES_DIR="${TMP_ROOT}"
fi

# Convert HISTORIES_DIR to a repo-relative path for Docker compatibility.
mkdir -p "${HISTORIES_DIR}/rust" "${HISTORIES_DIR}/blood"
ABS_HISTORIES_DIR="$(cd "${HISTORIES_DIR}" && pwd)"
case "${ABS_HISTORIES_DIR}" in
  "${REPO_ROOT}"/*)
    REL_HISTORIES_DIR="${ABS_HISTORIES_DIR#"${REPO_ROOT}"/}"
    ;;
  *)
    if [ "${BLOOD_EXEC_MODE}" = "docker" ]; then
      die "--histories-dir must be inside ${REPO_ROOT} when running blood via Docker"
    fi
    REL_HISTORIES_DIR="${ABS_HISTORIES_DIR}"
    ;;
esac

printf '==> [1/6] Building Rust cross-replay harness...\n'
CARGO_TARGET_DIR="${RUST_TARGET_DIR}" cargo build --manifest-path "${RUST_MANIFEST}"

printf '==> [2/6] Checking Blood cross-replay harness...\n'
if [ "${BLOOD_EXEC_MODE}" = "docker" ]; then
  run_blood pkg fetch >/dev/null
fi
run_blood check "${BLOOD_HARNESS_REL}" --all-errors --format=compact

if [ -z "${SERVER_ADDR}" ]; then
  command -v temporal >/dev/null 2>&1 || die "temporal CLI is required to start ephemeral dev server (or pass --server)"
  PORT="$(pick_free_port)"
  SERVER_ADDR="127.0.0.1:${PORT}"
  printf '==> Starting ephemeral Temporal dev server on %s...\n' "${SERVER_ADDR}"
  temporal server start-dev --headless --ip 127.0.0.1 --port "${PORT}" --log-level error >/dev/null 2>&1 &
  DEV_SERVER_PID=$!
  wait_for_port 127.0.0.1 "${PORT}" || die "Temporal dev server failed to listen on ${SERVER_ADDR}"
fi

printf '==> [3/6] Recording Rust histories against live Temporal server (%s)...\n' "${SERVER_ADDR}"
"${RUST_BIN}" record --server "${SERVER_ADDR}" --namespace default --out-dir "${ABS_HISTORIES_DIR}/rust"

printf '==> [4/6] Recording Blood histories via real ADR-0003 Engine...\n'
run_blood run cross_replay.main -- record "${REL_HISTORIES_DIR}/blood"

printf '==> [5/6] Bidirectional Replay: Rust -> Blood & Blood -> Blood...\n'
printf -- '--- Rust -> Blood ---\n'
run_blood run cross_replay.main -- replay "${REL_HISTORIES_DIR}/rust"
printf -- '--- Blood -> Blood ---\n'
run_blood run cross_replay.main -- replay "${REL_HISTORIES_DIR}/blood"

printf '==> [6/6] Bidirectional Replay: Blood -> Rust & Rust -> Rust...\n'
printf -- '--- Blood -> Rust ---\n'
"${RUST_BIN}" replay --in-dir "${ABS_HISTORIES_DIR}/blood"
printf -- '--- Rust -> Rust ---\n'
"${RUST_BIN}" replay --in-dir "${ABS_HISTORIES_DIR}/rust"

printf '\n=== Cross-SDK Replay Summary ===\n'
printf 'Rust -> Blood : PASS (5 scenarios + negative non-determinism)\n'
printf 'Blood -> Rust : PASS (5 scenarios + negative non-determinism)\n'
printf 'Rust -> Rust  : PASS (5 scenarios + negative non-determinism)\n'
printf 'Blood -> Blood: PASS (5 scenarios + negative non-determinism)\n'
