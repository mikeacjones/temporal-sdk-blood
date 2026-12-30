#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

OMES_HARNESS_DIR="${REPO_ROOT}/tests/omes"
PINNED_SHA_FILE="${OMES_HARNESS_DIR}/PINNED_SHA"
BLOOD_WORKER_REL="tests/omes/blood_worker"
OMES_REPO="https://github.com/temporalio/omes"

MODE="run"
SCENARIO="workflow_with_many_timers"
ITERATIONS="5"
SERVER_ADDR=""
NAMESPACE="default"
RUN_ID=""
OMES_DIR="/tmp/temporalio-omes-pinned"
SCENARIO_OPTIONS=()
DEV_SERVER_PID=""
WORKER_PID=""
WORKER_CONTAINER_NAME=""
WORKER_LOG=""

cleanup() {
  if [ -n "${WORKER_CONTAINER_NAME}" ] && command -v docker >/dev/null 2>&1; then
    docker rm -f "${WORKER_CONTAINER_NAME}" >/dev/null 2>&1 || true
  fi
  if [ -n "${WORKER_PID}" ]; then
    kill "${WORKER_PID}" >/dev/null 2>&1 || true
    wait "${WORKER_PID}" >/dev/null 2>&1 || true
  fi
  if [ -n "${DEV_SERVER_PID}" ]; then
    kill "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
    wait "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
  fi
  if [ -n "${WORKER_LOG}" ] && [ -f "${WORKER_LOG}" ]; then
    rm -f "${WORKER_LOG}"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/run-omes.sh [OPTIONS]

Checks out upstream `temporalio/omes` at the pinned SHA in
`tests/omes/PINNED_SHA`, builds the `omes` Go CLI, starts an ephemeral live
Temporal dev server (unless `--server` is supplied), launches the Blood
`KitchenSink` worker (`tests/omes/blood_worker`), and runs an `omes` scenario
end-to-end.

Modes:
  (default)                 Checkout pinned omes, build CLI, start dev server +
                            Blood KitchenSink worker, and run the scenario.
  --check                   Validate PINNED_SHA, Blood worker manifest, and
                            local toolchain (Blood/Docker, Go, Temporal CLI)
                            without network or server.
  --dry-run                 Run --check and print planned checkout/build/run
                            commands without executing them.
  --help, -h                Print this help text.

Options:
  --scenario <name>         omes scenario name (default: workflow_with_many_timers).
  --iterations <n>          Number of scenario iterations (default: 5).
  --option <key=value>      Repeatable scenario-specific `--option` passthrough.
                            When omitted for `workflow_with_many_timers`,
                            defaults to fast smoke options:
                            `timer-duration=100ms` and `concurrent-timers=5`.
  --omes-dir <dir>          Directory to clone/reuse `temporalio/omes`
                            (default: /tmp/temporalio-omes-pinned).
  --server <host:port>      Target an existing Temporal server instead of
                            starting an ephemeral `temporal server start-dev`.
  --namespace <name>        Temporal namespace to use (default: default).
  --run-id <id>             omes run ID (task queue becomes `omes-<run-id>`).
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
    --scenario)
      [ "$#" -ge 2 ] || die "--scenario requires a value"
      SCENARIO="$2"
      shift 2
      ;;
    --iterations)
      [ "$#" -ge 2 ] || die "--iterations requires a value"
      ITERATIONS="$2"
      shift 2
      ;;
    --option)
      [ "$#" -ge 2 ] || die "--option requires a value"
      SCENARIO_OPTIONS+=("$2")
      shift 2
      ;;
    --omes-dir)
      [ "$#" -ge 2 ] || die "--omes-dir requires a value"
      OMES_DIR="$2"
      shift 2
      ;;
    --server)
      [ "$#" -ge 2 ] || die "--server requires a value"
      SERVER_ADDR="$2"
      shift 2
      ;;
    --namespace)
      [ "$#" -ge 2 ] || die "--namespace requires a value"
      NAMESPACE="$2"
      shift 2
      ;;
    --run-id)
      [ "$#" -ge 2 ] || die "--run-id requires a value"
      RUN_ID="$2"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1"
      ;;
  esac
done

[ -f "${PINNED_SHA_FILE}" ] || die "missing pinned SHA file: ${PINNED_SHA_FILE}"
[ -f "${REPO_ROOT}/${BLOOD_WORKER_REL}/package.blood" ] || die "missing Blood worker manifest: ${REPO_ROOT}/${BLOOD_WORKER_REL}/package.blood"

PINNED_SHA="$(grep -v '^[[:space:]]*#' "${PINNED_SHA_FILE}" | grep -v '^[[:space:]]*$' | head -n 1 | tr -d '[:space:]')"
if ! printf '%s' "${PINNED_SHA}" | grep -Eq '^[0-9a-f]{40}$'; then
  die "invalid 40-hex commit SHA in ${PINNED_SHA_FILE}: '${PINNED_SHA}'"
fi

if ! printf '%s' "${ITERATIONS}" | grep -Eq '^[1-9][0-9]*$'; then
  die "--iterations must be a positive integer, got '${ITERATIONS}'"
fi

if [ -z "${RUN_ID}" ]; then
  RUN_ID="blood-smoke-$(date +%s)-$$"
fi
TASK_QUEUE="omes-${RUN_ID}"

if [ "${SCENARIO}" = "workflow_with_many_timers" ] && [ "${#SCENARIO_OPTIONS[@]}" -eq 0 ]; then
  SCENARIO_OPTIONS+=("timer-duration=100ms" "concurrent-timers=5")
fi

# Resolve Blood execution mode: native `blood` on PATH, or Docker `blood-linux-runner:latest`.
BLOOD_EXEC_MODE=""
BLOOD_RESOLVED="${BLOOD_BIN:-}"
BLOOD_DOCKER_IMAGE="${BLOOD_DOCKER_IMAGE:-blood-linux-runner:latest}"
BLOOD_DOCKER_BIN="${BLOOD_DOCKER_BIN:-/opt/blood/v0.0.28/blood}"
BLOOD_TOOLCHAIN_DIR="${BLOOD_TOOLCHAIN_DIR:-${HOME}/.blood/toolchains/v0.0.28}"
BLOOD_DOCKER_MOUNT_TOOLCHAIN=0

if [ -n "${BLOOD_RESOLVED}" ] && [ -x "${BLOOD_RESOLVED}" ]; then
  BLOOD_EXEC_MODE="native"
elif command -v blood >/dev/null 2>&1; then
  BLOOD_RESOLVED="$(command -v blood)"
  BLOOD_EXEC_MODE="native"
elif command -v docker >/dev/null 2>&1 && docker image inspect "${BLOOD_DOCKER_IMAGE}" >/dev/null 2>&1; then
  if docker run --rm "${BLOOD_DOCKER_IMAGE}" test -x "${BLOOD_DOCKER_BIN}" >/dev/null 2>&1; then
    BLOOD_EXEC_MODE="docker"
  elif [ -x "${BLOOD_TOOLCHAIN_DIR}/blood" ]; then
    BLOOD_EXEC_MODE="docker"
    BLOOD_DOCKER_BIN="/opt/blood/blood"
    BLOOD_DOCKER_MOUNT_TOOLCHAIN=1
  fi
fi

run_blood() {
  if [ "${BLOOD_EXEC_MODE}" = "native" ]; then
    (cd "${REPO_ROOT}" && "${BLOOD_RESOLVED}" "$@")
  elif [ "${BLOOD_EXEC_MODE}" = "docker" ]; then
    local pkg_cache="${BLOOD_PKG_CACHE:-/tmp/blood-pkg-cache}"
    mkdir -p "${pkg_cache}"
    local docker_args=(
      --rm
      -v "${pkg_cache}:/home/runner/.cache/blood"
      -v "${REPO_ROOT}:/work"
      -w /work
    )
    if [ "${BLOOD_DOCKER_MOUNT_TOOLCHAIN}" -eq 1 ]; then
      docker_args+=(-v "${BLOOD_TOOLCHAIN_DIR}:/opt/blood:ro")
    fi
    docker run "${docker_args[@]}" "${BLOOD_DOCKER_IMAGE}" "${BLOOD_DOCKER_BIN}" "$@"
  else
    die "blood 0.0.28 is not available on PATH (and no Docker fallback found)"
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

wait_for_worker_ready() {
  local log_file="$1"
  # `blood run --release omes_worker.main` compiles and links against sdk-core-c-bridge
  # before the binary starts and prints `READY ...`. Allow up to 180s (720 * 0.25s)
  # for cold-cache -O3 builds on 2-core CI runners; real compile/runtime crashes still
  # fail immediately via the `kill -0` check below.
  local attempts=720
  while [ "${attempts}" -gt 0 ]; do
    if grep -q "^READY " "${log_file}" 2>/dev/null; then
      return 0
    fi
    if [ -n "${WORKER_PID}" ] && ! kill -0 "${WORKER_PID}" >/dev/null 2>&1; then
      return 1
    fi
    sleep 0.25
    attempts=$((attempts - 1))
  done
  return 1
}

if [ "${MODE}" = "check" ]; then
  printf 'run-omes: check passed (pinned_sha=%s, scenario=%s, iterations=%s, blood_mode=%s, go=%s, temporal=%s)\n' \
    "${PINNED_SHA}" \
    "${SCENARIO}" \
    "${ITERATIONS}" \
    "${BLOOD_EXEC_MODE:-missing}" \
    "$(command -v go 2>/dev/null || echo missing)" \
    "$(command -v temporal 2>/dev/null || echo missing)"
  exit 0
fi

if [ "${MODE}" = "dry-run" ]; then
  printf 'run-omes: dry-run (pinned_sha=%s, repo=%s, omes_dir=%s)\n' \
    "${PINNED_SHA}" "${OMES_REPO}" "${OMES_DIR}"
  printf '  1. Checkout %s @ %s into %s\n' "${OMES_REPO}" "${PINNED_SHA}" "${OMES_DIR}"
  printf '  2. Build omes Go binary (`go build -o %s/omes ./cmd/omes`)\n' "${OMES_DIR}"
  printf '  3. Build Blood KitchenSink worker (`%s`)\n' "${BLOOD_WORKER_REL}"
  printf '  4. Start ephemeral `temporal server start-dev` (unless --server passed)\n'
  printf '  5. Start Blood KitchenSink worker on task queue `%s`\n' "${TASK_QUEUE}"
  printf '  6. Run `omes run-scenario --scenario %s --run-id %s --iterations %s`\n' \
    "${SCENARIO}" "${RUN_ID}" "${ITERATIONS}"
  exit 0
fi

command -v git >/dev/null 2>&1 || die "git is required"
command -v go >/dev/null 2>&1 || die "go is required to build temporalio/omes"
[ -n "${BLOOD_EXEC_MODE}" ] || die "blood 0.0.28 is required (native on PATH or Docker fallback)"

CORE_LIB="${REPO_ROOT}/pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a"
[ -f "${CORE_LIB}" ] || die "missing ${CORE_LIB}; build it first via scripts/build-core.sh (or inside ${BLOOD_DOCKER_IMAGE})"

printf '==> [1/5] Checking out temporalio/omes @ %s...\n' "${PINNED_SHA}"
if [ -d "${OMES_DIR}/.git" ]; then
  CURRENT_HEAD="$(git -C "${OMES_DIR}" rev-parse HEAD 2>/dev/null || true)"
  if [ "${CURRENT_HEAD}" != "${PINNED_SHA}" ]; then
    git -C "${OMES_DIR}" fetch --depth 1 origin "${PINNED_SHA}" >/dev/null 2>&1
    git -C "${OMES_DIR}" checkout --detach "${PINNED_SHA}" >/dev/null 2>&1
  fi
else
  mkdir -p "${OMES_DIR}"
  git -C "${OMES_DIR}" init -q
  git -C "${OMES_DIR}" remote add origin "${OMES_REPO}"
  git -C "${OMES_DIR}" fetch --depth 1 origin "${PINNED_SHA}" >/dev/null 2>&1
  git -C "${OMES_DIR}" checkout --detach "${PINNED_SHA}" >/dev/null 2>&1
fi

ACTUAL_SHA="$(git -C "${OMES_DIR}" rev-parse HEAD)"
[ "${ACTUAL_SHA}" = "${PINNED_SHA}" ] || die "checked-out SHA ${ACTUAL_SHA} != pinned ${PINNED_SHA}"
printf 'Verified temporalio/omes checkout at %s\n' "${ACTUAL_SHA}"

printf '==> [2/5] Building temporalio/omes Go CLI and checking Blood worker...\n'
OMES_BIN="${OMES_DIR}/omes-bin"
(cd "${OMES_DIR}" && go build -o "${OMES_BIN}" ./cmd/omes)
run_blood check "${BLOOD_WORKER_REL}" --all-errors --format=compact

printf '==> [3/5] Starting/connecting to live Temporal dev server...\n'
if [ -z "${SERVER_ADDR}" ]; then
  command -v temporal >/dev/null 2>&1 || die "temporal CLI is required (or pass --server)"
  PORT="$(pick_free_port)"
  SERVER_ADDR="127.0.0.1:${PORT}"
  temporal server start-dev --headless --ip 127.0.0.1 --port "${PORT}" --namespace "${NAMESPACE}" --log-level error >/dev/null 2>&1 &
  DEV_SERVER_PID=$!
  wait_for_port 127.0.0.1 "${PORT}" || die "Temporal dev server failed to listen on ${SERVER_ADDR}"
fi

if command -v temporal >/dev/null 2>&1; then
  temporal operator namespace describe --address "${SERVER_ADDR}" "${NAMESPACE}" >/dev/null 2>&1 \
    || die "failed to verify live Temporal server namespace '${NAMESPACE}' at ${SERVER_ADDR}"
  printf 'Live Temporal dev server verified at %s (namespace=%s)\n' "${SERVER_ADDR}" "${NAMESPACE}"
fi

WORKER_SERVER_ADDR="${SERVER_ADDR}"

printf '==> [4/5] Starting Blood KitchenSink worker (task_queue=%s, server=%s)...\n' \
  "${TASK_QUEUE}" "${WORKER_SERVER_ADDR}"
WORKER_LOG="$(mktemp /tmp/omes-blood-worker.XXXXXX)"

if [ "${BLOOD_EXEC_MODE}" = "native" ]; then
  (
    cd "${REPO_ROOT}" && \
    "${BLOOD_RESOLVED}" run --release omes_worker.main -- \
      --server "http://${WORKER_SERVER_ADDR}" \
      --namespace "${NAMESPACE}" \
      --task-queue "${TASK_QUEUE}"
  ) >"${WORKER_LOG}" 2>&1 &
  WORKER_PID=$!
else
  pkg_cache="${BLOOD_PKG_CACHE:-/tmp/blood-pkg-cache}"
  mkdir -p "${pkg_cache}"
  WORKER_CONTAINER_NAME="omes-blood-worker-$$"
  docker_args=(
    --rm
    --network host
    --name "${WORKER_CONTAINER_NAME}"
    -v "${pkg_cache}:/home/runner/.cache/blood"
    -v "${REPO_ROOT}:/work"
    -w /work
  )
  if [ "${BLOOD_DOCKER_MOUNT_TOOLCHAIN}" -eq 1 ]; then
    docker_args+=(-v "${BLOOD_TOOLCHAIN_DIR}:/opt/blood:ro")
  fi
  docker run "${docker_args[@]}" "${BLOOD_DOCKER_IMAGE}" "${BLOOD_DOCKER_BIN}" \
    run --release omes_worker.main -- \
    --server "http://${WORKER_SERVER_ADDR}" \
    --namespace "${NAMESPACE}" \
    --task-queue "${TASK_QUEUE}" \
    >"${WORKER_LOG}" 2>&1 &
  WORKER_PID=$!
fi

if ! wait_for_worker_ready "${WORKER_LOG}"; then
  printf 'Blood worker failed to become ready. Log output:\n' >&2
  cat "${WORKER_LOG}" >&2 || true
  exit 1
fi
printf 'Blood worker ready: %s\n' "$(grep -m 1 "^READY " "${WORKER_LOG}")"

printf '==> [5/5] Running omes scenario=%s iterations=%s run_id=%s...\n' \
  "${SCENARIO}" "${ITERATIONS}" "${RUN_ID}"
OMES_ARGS=(
  run-scenario
  --scenario "${SCENARIO}"
  --run-id "${RUN_ID}"
  --iterations "${ITERATIONS}"
  --server-address "${SERVER_ADDR}"
  --namespace "${NAMESPACE}"
)
if [ "${#SCENARIO_OPTIONS[@]}" -gt 0 ]; then
  for opt in "${SCENARIO_OPTIONS[@]}"; do
    OMES_ARGS+=(--option "${opt}")
  done
fi

"${OMES_BIN}" "${OMES_ARGS[@]}"
printf '\n=== temporalio/omes Smoke Passed (scenario=%s, iterations=%s, sha=%s) ===\n' \
  "${SCENARIO}" "${ITERATIONS}" "${PINNED_SHA:0:12}"
