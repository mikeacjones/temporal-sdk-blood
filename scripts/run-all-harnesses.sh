#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TEMPORAL_CLI_VERSION="${TEMPORAL_CLI_VERSION:-1.10.0}"
TEMPORAL_CLI_LINUX_AMD64_SHA256="${TEMPORAL_CLI_LINUX_AMD64_SHA256:-521f461f3d108902763bb71e85cd0fd382dc9357b59604ae03da6ae734d16890}"

BLOOD_DOCKER_IMAGE="${BLOOD_DOCKER_IMAGE:-blood-linux-runner:latest}"
DEFAULT_TOOLCHAIN_DIR="${HOME}/.blood/toolchains/v0.0.30"
BLOOD_TOOLCHAIN_DIR="${BLOOD_TOOLCHAIN_DIR:-${DEFAULT_TOOLCHAIN_DIR}}"
REPO_CACHE_KEY="$(printf '%s' "${REPO_ROOT}" | cksum | awk '{print $1}')"
BLOOD_PKG_CACHE="${BLOOD_PKG_CACHE:-/tmp/blood-pkg-cache-${REPO_CACHE_KEY}}"
BLOOD_TEMPORAL_CLI_CACHE="${BLOOD_TEMPORAL_CLI_CACHE:-/tmp/blood-temporal-cli-cache}"

RUN_CI=0
RUN_TRYBUILD=0
RUN_PARITY=0
RUN_CORE_FFI=0
RUN_LIVE=0
RUN_SANITIZERS=0
RUN_FORMAL=0
RUN_CROSS_REPLAY=0
RUN_FEATURES=0
RUN_HISTORY_CORPUS=0
RUN_OMES=0
DRY_RUN=0
FORCE_MODE=""
FORWARD_ARGS=()

usage() {
  cat <<'EOF'
Usage: scripts/run-all-harnesses.sh [SUITES...] [OPTIONS]

Unified local runner for all temporal-sdk-blood CI suites and harnesses.
Automatically runs natively on Linux (when `blood` is available) or inside
Docker (`BLOOD_DOCKER_IMAGE`, default `blood-linux-runner:latest`) on macOS.

Suites (select one or more, or use --all):
  --ci               check, lint, samples --check, compatibility, hermetic VM
                     tests, property fuzz (50), release, release+guard, and
                     offline clean-room external consumer smoke
  --trybuild         compile-fail SDK invariant suite (scripts/trybuild.sh)
  --parity           PARITY.md integrity & self-tests (scripts/check-parity*.sh)
  --core-ffi         build/verify sdk-core-c-bridge & offline core-ffi tests
  --live             live Temporal dev-server, mTLS/proxy, time-skipping E2E,
                     and sample-live tests
  --sanitizers       TSan, ASan, UBSan, and guard-underflow suites
  --formal           TLA+ model checking via TLC (scripts/run-formal.sh)
  --cross-replay     bidirectional Rust <-> Blood replay (scripts/cross-replay.sh)
  --features         pinned temporalio/features suite (scripts/run-features.sh)
  --history-corpus   pinned sdk-history-corpus suite (scripts/run-history-corpus.sh)
  --omes             pinned temporalio/omes smoke suite (scripts/run-omes.sh)
  --all              run every suite listed above

Options:
  --docker           force execution inside BLOOD_DOCKER_IMAGE
  --native           force native execution on host
  --dry-run          print planned suites and execution mode without running
  --list             list available suite flags and exit
  -h, --help         show this help text

Environment:
  BLOOD_DOCKER_IMAGE         Docker runner image (default: blood-linux-runner:latest)
  BLOOD_TOOLCHAIN_DIR        Host Linux Blood v0.0.30 dir mounted at /opt/blood
  BLOOD_PKG_CACHE            Host cache dir mounted at /home/runner/.cache/blood
  BLOOD_TEMPORAL_CLI_CACHE   Host cache dir mounted at /home/runner/.temporal-cli
  BLOOD_BIN                  Explicit path to native `blood` binary
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

if [ "$#" -eq 0 ]; then
  usage
  exit 2
fi

while [ "$#" -gt 0 ]; do
  case "$1" in
    --ci)
      RUN_CI=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --trybuild)
      RUN_TRYBUILD=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --parity)
      RUN_PARITY=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --core-ffi)
      RUN_CORE_FFI=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --live)
      RUN_LIVE=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --sanitizers)
      RUN_SANITIZERS=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --formal)
      RUN_FORMAL=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --cross-replay)
      RUN_CROSS_REPLAY=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --features)
      RUN_FEATURES=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --history-corpus)
      RUN_HISTORY_CORPUS=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --omes)
      RUN_OMES=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --all)
      RUN_CI=1
      RUN_TRYBUILD=1
      RUN_PARITY=1
      RUN_CORE_FFI=1
      RUN_LIVE=1
      RUN_SANITIZERS=1
      RUN_FORMAL=1
      RUN_CROSS_REPLAY=1
      RUN_FEATURES=1
      RUN_HISTORY_CORPUS=1
      RUN_OMES=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --docker)
      FORCE_MODE="docker"
      shift
      ;;
    --native)
      FORCE_MODE="native"
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      FORWARD_ARGS+=("$1")
      shift
      ;;
    --list)
      printf '%s\n' \
        --ci \
        --trybuild \
        --parity \
        --core-ffi \
        --live \
        --sanitizers \
        --formal \
        --cross-replay \
        --features \
        --history-corpus \
        --omes \
        --all
      exit 0
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (run with --help for usage)"
      ;;
  esac
done

NEEDS_BLOOD=$((RUN_CI + RUN_TRYBUILD + RUN_PARITY + RUN_CORE_FFI + RUN_LIVE + RUN_SANITIZERS + RUN_CROSS_REPLAY + RUN_FEATURES + RUN_HISTORY_CORPUS + RUN_OMES))
ANY_SELECTED=$((NEEDS_BLOOD + RUN_FORMAL))
if [ "${ANY_SELECTED}" -eq 0 ]; then
  die "no suites selected (pass one or more suite flags or --all)"
fi

# Determine execution mode: native Linux or Docker runner (default on macOS).
EXEC_MODE=""
if [ "${RUN_ALL_HARNESSES_IN_DOCKER:-0}" = "1" ]; then
  EXEC_MODE="native"
elif [ -n "${FORCE_MODE}" ]; then
  EXEC_MODE="${FORCE_MODE}"
elif [ "${NEEDS_BLOOD}" -eq 0 ] && [ "${RUN_FORMAL}" -eq 1 ]; then
  if command -v java >/dev/null 2>&1 && java -version >/dev/null 2>&1; then
    EXEC_MODE="native"
  elif command -v docker >/dev/null 2>&1; then
    EXEC_MODE="docker"
  else
    EXEC_MODE="native"
  fi
else
  HOST_OS="$(uname -s)"
  if [ "${HOST_OS}" = "Linux" ] && { [ -n "${BLOOD_BIN:-}" ] || command -v blood >/dev/null 2>&1; }; then
    EXEC_MODE="native"
  elif command -v docker >/dev/null 2>&1; then
    EXEC_MODE="docker"
  elif [ -n "${BLOOD_BIN:-}" ] || command -v blood >/dev/null 2>&1; then
    EXEC_MODE="native"
  else
    die "neither native 'blood' nor 'docker' is available"
  fi
fi

selected_names=()
[ "${RUN_CI}" -eq 1 ] && selected_names+=("ci")
[ "${RUN_TRYBUILD}" -eq 1 ] && selected_names+=("trybuild")
[ "${RUN_PARITY}" -eq 1 ] && selected_names+=("parity")
[ "${RUN_CORE_FFI}" -eq 1 ] && selected_names+=("core-ffi")
[ "${RUN_LIVE}" -eq 1 ] && selected_names+=("live")
[ "${RUN_SANITIZERS}" -eq 1 ] && selected_names+=("sanitizers")
[ "${RUN_FORMAL}" -eq 1 ] && selected_names+=("formal")
[ "${RUN_CROSS_REPLAY}" -eq 1 ] && selected_names+=("cross-replay")
[ "${RUN_FEATURES}" -eq 1 ] && selected_names+=("features")
[ "${RUN_HISTORY_CORPUS}" -eq 1 ] && selected_names+=("history-corpus")
[ "${RUN_OMES}" -eq 1 ] && selected_names+=("omes")

if [ "${DRY_RUN}" -eq 1 ]; then
  printf 'run-all-harnesses: dry-run (mode=%s, image=%s)\n' "${EXEC_MODE}" "${BLOOD_DOCKER_IMAGE}"
  printf '  suites: %s\n' "${selected_names[*]}"
  exit 0
fi

# Re-exec inside the Linux runner container once so all selected suites share
# a single container session with `blood` directly on PATH.
if [ "${EXEC_MODE}" = "docker" ]; then
  command -v docker >/dev/null 2>&1 || die "docker is required for --docker mode"
  docker image inspect "${BLOOD_DOCKER_IMAGE}" >/dev/null 2>&1 \
    || die "Docker image '${BLOOD_DOCKER_IMAGE}' not found (set BLOOD_DOCKER_IMAGE to override)"
  [ -x "${BLOOD_TOOLCHAIN_DIR}/blood" ] \
    || die "Linux Blood toolchain not found at '${BLOOD_TOOLCHAIN_DIR}/blood' (set BLOOD_TOOLCHAIN_DIR)"

  DOCKER_EXTRA_ARGS=()
  if [ -f "${REPO_ROOT}/.git" ] && command -v git >/dev/null 2>&1; then
    GIT_COMMON_DIR="$(git -C "${REPO_ROOT}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
    if [ -n "${GIT_COMMON_DIR}" ] && [ -d "${GIT_COMMON_DIR}" ]; then
      DOCKER_EXTRA_ARGS+=(-v "${GIT_COMMON_DIR}:${GIT_COMMON_DIR}:ro")
    fi
  fi

  mkdir -p "${BLOOD_PKG_CACHE}" "${BLOOD_TEMPORAL_CLI_CACHE}"
  printf '==> Launching local Linux runner (%s) for suites: %s\n' \
    "${BLOOD_DOCKER_IMAGE}" "${selected_names[*]}"

  exec docker run --rm \
    -v "${BLOOD_TOOLCHAIN_DIR}:/opt/blood:ro" \
    -v "${BLOOD_PKG_CACHE}:/home/runner/.cache/blood" \
    -v "${BLOOD_TEMPORAL_CLI_CACHE}:/home/runner/.temporal-cli" \
    -v "${REPO_ROOT}:/work" \
    ${DOCKER_EXTRA_ARGS[@]+"${DOCKER_EXTRA_ARGS[@]}"} \
    -w /work \
    -e "RUN_ALL_HARNESSES_IN_DOCKER=1" \
    -e "TEMPORAL_CLI_VERSION=${TEMPORAL_CLI_VERSION}" \
    -e "TEMPORAL_CLI_LINUX_AMD64_SHA256=${TEMPORAL_CLI_LINUX_AMD64_SHA256}" \
    -e "PATH=/opt/blood:/home/runner/.temporal-cli/v${TEMPORAL_CLI_VERSION}:/home/runner/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    "${BLOOD_DOCKER_IMAGE}" \
    bash /work/scripts/run-all-harnesses.sh --native "${FORWARD_ARGS[@]}"
fi

# --- Native execution (Linux host or inside BLOOD_DOCKER_IMAGE) ---
cd "${REPO_ROOT}"

if [ "${NEEDS_BLOOD}" -gt 0 ]; then
  if [ -n "${BLOOD_BIN:-}" ] && [ -x "${BLOOD_BIN}" ]; then
    export PATH="$(dirname "${BLOOD_BIN}"):${PATH}"
  fi
  command -v blood >/dev/null 2>&1 || die "blood compiler not found on PATH"

  if [ -f "${REPO_ROOT}/package.lock" ]; then
    blood pkg fetch >/dev/null
  fi
fi

ensure_core_staticlib() {
  local lib="${REPO_ROOT}/pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a"
  if [ -f "${lib}" ]; then
    bash scripts/build-core.sh --check
  else
    bash scripts/build-core.sh
  fi
}

ensure_temporal_cli() {
  if command -v temporal >/dev/null 2>&1; then
    export TEMPORAL_CLI_PATH="${TEMPORAL_CLI_PATH:-$(command -v temporal)}"
    return 0
  fi
  local cli_bin="${HOME}/.temporal-cli/v${TEMPORAL_CLI_VERSION}/temporal"
  if [ ! -x "${cli_bin}" ]; then
    TEMPORAL_CLI_VERSION="${TEMPORAL_CLI_VERSION}" \
      TEMPORAL_CLI_LINUX_AMD64_SHA256="${TEMPORAL_CLI_LINUX_AMD64_SHA256}" \
      bash scripts/install-temporal-cli.sh
  fi
  export PATH="$(dirname "${cli_bin}"):${PATH}"
  export TEMPORAL_CLI_PATH="${cli_bin}"
}

PASS_SUITES=()
FAIL_SUITES=()

run_suite() {
  local name="$1"
  shift
  local start_ts
  start_ts="$(date +%s)"
  printf '\n========================================================================\n'
  printf '==> Suite: %s\n' "${name}"
  printf '========================================================================\n'
  set +e
  (set -euo pipefail; "$@")
  local rc=$?
  set -e
  if [ "${rc}" -eq 0 ]; then
    local elapsed=$(( $(date +%s) - start_ts ))
    printf '==> [PASS] %s (%ss)\n' "${name}" "${elapsed}"
    PASS_SUITES+=("${name} (${elapsed}s)")
  else
    local elapsed=$(( $(date +%s) - start_ts ))
    printf '==> [FAIL] %s (%ss)\n' "${name}" "${elapsed}" >&2
    FAIL_SUITES+=("${name} (${elapsed}s)")
  fi
}

suite_ci() {
  bash scripts/run-samples.sh --check
  bash scripts/check-compatibility.sh
  blood check --all-errors
  blood lint
  blood test --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast
  blood test --tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fuzz 50
  blood test --release --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live
  blood test --release --guard --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live
  SDK_RELEASE_LIVE=0 bash scripts/release-consumer-smoke.sh
}

suite_trybuild() {
  bash scripts/trybuild.sh
}

suite_parity() {
  bash scripts/check-parity.sh
  bash scripts/check-parity-test.sh
}

suite_core_ffi() {
  ensure_core_staticlib
  blood test --tag core-ffi --skip-tag live-server --skip-tag preview-server --fail-fast
  blood test --release --tag core-ffi --skip-tag live-server --skip-tag preview-server --fail-fast
}

suite_live() {
  ensure_core_staticlib
  ensure_temporal_cli
  blood test --tag live-server --fail-fast
  bash scripts/run-samples.sh --live --histories-dir .artifacts/samples
}

suite_sanitizers() {
  blood test pkg/temporal.worker --tsan --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast
  ASAN_OPTIONS="halt_on_error=1:abort_on_error=1" \
    blood test pkg/temporal.worker --asan --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast
  blood test pkg/temporal --tsan --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast
  blood test pkg/temporal.worker --release --guard=underflow --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast

  ensure_core_staticlib
  ASAN_OPTIONS="detect_leaks=0:halt_on_error=1:abort_on_error=1" \
    blood test pkg/temporal.core --asan --tag core-ffi --skip-tag live-server --fail-fast
  UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1" \
    blood test pkg/temporal.core --ubsan --tag core-ffi --skip-tag live-server --fail-fast
  # libtemporalio_sdk_core_c_bridge.a is statically linked without
  # -Z sanitizer=thread, so ASan/UBSan/Guard cover all core-ffi tests
  # (including core-tokio), while TSan covers the non-Tokio Blood/C
  # registry concurrency, conformance, and linearizability tests with
  # zero suppressions and zero flakiness.
  blood test pkg/temporal.core --tsan --tag core-ffi --skip-tag core-tokio --skip-tag live-server --fail-fast
  blood test pkg/temporal.core --release --guard --tag core-ffi --skip-tag live-server --fail-fast
}

suite_formal() {
  bash scripts/run-formal.sh
}

suite_cross_replay() {
  ensure_core_staticlib
  ensure_temporal_cli
  bash scripts/cross-replay.sh
  bash scripts/compare-sample-histories.sh --check
  bash scripts/compare-sample-histories-test.sh
  bash scripts/compare-sample-histories.sh --histories-dir .artifacts/cross-sdk
}

suite_features() {
  ensure_core_staticlib
  ensure_temporal_cli
  bash scripts/run-features.sh --check
  bash scripts/run-features.sh --hermetic
  bash scripts/run-features-test.sh
  bash scripts/run-features-live-test.sh
  bash scripts/run-features.sh --json-report .artifacts/features/report.json
}

suite_history_corpus() {
  [ -f "${REPO_ROOT}/scripts/run-history-corpus.sh" ] \
    || die "scripts/run-history-corpus.sh not found in this checkout"
  bash scripts/run-history-corpus.sh
}

suite_omes() {
  [ -f "${REPO_ROOT}/scripts/run-omes.sh" ] \
    || die "scripts/run-omes.sh not found in this checkout"
  ensure_core_staticlib
  ensure_temporal_cli
  bash scripts/run-omes.sh
}

[ "${RUN_CI}" -eq 1 ] && run_suite "ci" suite_ci
[ "${RUN_TRYBUILD}" -eq 1 ] && run_suite "trybuild" suite_trybuild
[ "${RUN_PARITY}" -eq 1 ] && run_suite "parity" suite_parity
[ "${RUN_CORE_FFI}" -eq 1 ] && run_suite "core-ffi" suite_core_ffi
[ "${RUN_LIVE}" -eq 1 ] && run_suite "live" suite_live
[ "${RUN_SANITIZERS}" -eq 1 ] && run_suite "sanitizers" suite_sanitizers
[ "${RUN_FORMAL}" -eq 1 ] && run_suite "formal" suite_formal
[ "${RUN_CROSS_REPLAY}" -eq 1 ] && run_suite "cross-replay" suite_cross_replay
[ "${RUN_FEATURES}" -eq 1 ] && run_suite "features" suite_features
[ "${RUN_HISTORY_CORPUS}" -eq 1 ] && run_suite "history-corpus" suite_history_corpus
[ "${RUN_OMES}" -eq 1 ] && run_suite "omes" suite_omes

printf '\n========================================================================\n'
printf 'Run-All-Harnesses Summary: %d passed, %d failed\n' "${#PASS_SUITES[@]}" "${#FAIL_SUITES[@]}"
for s in ${PASS_SUITES[@]+"${PASS_SUITES[@]}"}; do
  printf '  PASS  %s\n' "${s}"
done
for s in ${FAIL_SUITES[@]+"${FAIL_SUITES[@]}"}; do
  printf '  FAIL  %s\n' "${s}"
done
printf '========================================================================\n'

[ "${#FAIL_SUITES[@]}" -eq 0 ]
