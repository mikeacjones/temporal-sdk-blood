#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

HARNESS_DIR="${REPO_ROOT}/tests/history_corpus"
PINNED_SHA_FILE="${HARNESS_DIR}/PINNED_SHA"
BLOOD_RUNNER_REL="tests/history_corpus/blood_runner"
CORPUS_REPO="https://github.com/temporalio/sdk-history-corpus"

MODE="run"
CORPUS_DIR=""
CORPUS_LANG="rust"
LIMIT=""
VERBOSE=0
JSON_REPORT=""
MANIFEST_TMP=""

cleanup() {
  if [ -n "${MANIFEST_TMP}" ] && [ -f "${MANIFEST_TMP}" ]; then
    rm -f "${MANIFEST_TMP}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/run-history-corpus.sh [OPTIONS]

Checks out upstream `temporalio/sdk-history-corpus` at the pinned SHA in
`tests/history_corpus/PINNED_SHA`, verifies `rust/SHA256SUMS`, parses and
validates recorded `history.json` fixtures through `temporal.history.parse_history_json`
and `temporal.testing.Replayer`, and reports clean PASS / FAIL / SKIP counts.

Modes:
  (default)               Checkout/reuse pinned sdk-history-corpus, verify
                          SHA256SUMS, run Blood history_corpus runner, and
                          print PASS / FAIL / SKIP summary.
  --check                 Validate PINNED_SHA, Blood runner manifest, and
                          local toolchain without network access.
  --help, -h              Print this help text.

Options:
  --corpus-dir <dir>      Directory to clone/reuse `temporalio/sdk-history-corpus`
                          (default: /tmp/temporalio-sdk-history-corpus-pinned).
  --limit <N>             Validate at most N history.json fixtures.
  --lang <name>           Corpus subdirectory to validate (default: rust).
  --verbose               Print per-fixture PASS/SKIP lines.
  --json-report <path>    Write machine-readable PASS/FAIL/SKIP JSON summary.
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
    --corpus-dir)
      [ "$#" -ge 2 ] || die "--corpus-dir requires a value"
      CORPUS_DIR="$2"
      shift 2
      ;;
    --limit)
      [ "$#" -ge 2 ] || die "--limit requires a value"
      LIMIT="$2"
      shift 2
      ;;
    --lang)
      [ "$#" -ge 2 ] || die "--lang requires a value"
      CORPUS_LANG="$2"
      shift 2
      ;;
    --verbose)
      VERBOSE=1
      shift
      ;;
    --json-report)
      [ "$#" -ge 2 ] || die "--json-report requires a value"
      JSON_REPORT="$2"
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
[ -f "${REPO_ROOT}/${BLOOD_RUNNER_REL}/package.blood" ] || die "missing Blood runner manifest: ${REPO_ROOT}/${BLOOD_RUNNER_REL}/package.blood"

PINNED_SHA="$(grep -v '^[[:space:]]*#' "${PINNED_SHA_FILE}" | grep -v '^[[:space:]]*$' | head -n 1 | tr -d '[:space:]')"
if ! printf '%s' "${PINNED_SHA}" | grep -Eq '^[0-9a-f]{40}$'; then
  die "invalid 40-hex commit SHA in ${PINNED_SHA_FILE}: '${PINNED_SHA}'"
fi

if [ -n "${LIMIT}" ]; then
  if ! printf '%s' "${LIMIT}" | grep -Eq '^[1-9][0-9]*$'; then
    die "--limit must be a positive integer (got '${LIMIT}')"
  fi
fi

CORPUS_DIR="${CORPUS_DIR:-/tmp/temporalio-sdk-history-corpus-pinned}"

# Resolve Blood invocation (native `blood` or optional Docker fallback for macOS dev hosts).
BLOOD_EXEC_MODE=""
BLOOD_RESOLVED="${BLOOD_BIN:-}"
if [ -n "${BLOOD_RESOLVED}" ] && [ -x "${BLOOD_RESOLVED}" ]; then
  BLOOD_EXEC_MODE="native"
elif command -v blood >/dev/null 2>&1; then
  BLOOD_RESOLVED="$(command -v blood)"
  BLOOD_EXEC_MODE="native"
elif command -v docker >/dev/null 2>&1; then
  DEFAULT_TOOLCHAIN_DIR="${HOME}/.blood/toolchains/v0.0.28"
  BLOOD_TOOLCHAIN_DIR="${BLOOD_TOOLCHAIN_DIR:-${DEFAULT_TOOLCHAIN_DIR}}"
  BLOOD_DOCKER_IMAGE="${BLOOD_DOCKER_IMAGE:-blood-linux-runner:latest}"
  if [ -x "${BLOOD_TOOLCHAIN_DIR}/blood" ] && docker image inspect "${BLOOD_DOCKER_IMAGE}" >/dev/null 2>&1; then
    BLOOD_EXEC_MODE="docker"
  fi
fi

SHA256_TOOL=""
if command -v sha256sum >/dev/null 2>&1; then
  SHA256_TOOL="sha256sum"
elif command -v shasum >/dev/null 2>&1; then
  SHA256_TOOL="shasum"
fi

run_blood() {
  if [ "${BLOOD_EXEC_MODE}" = "native" ]; then
    (cd "${REPO_ROOT}" && "${BLOOD_RESOLVED}" "$@")
  elif [ "${BLOOD_EXEC_MODE}" = "docker" ]; then
    local pkg_cache="${BLOOD_PKG_CACHE:-/tmp/blood-pkg-cache-history-corpus}"
    mkdir -p "${pkg_cache}"
    docker run --rm \
      -v "${BLOOD_TOOLCHAIN_DIR}:/opt/blood:ro" \
      -v "${pkg_cache}:/home/runner/.cache/blood" \
      -v "${REPO_ROOT}:/work" \
      -w /work \
      "${BLOOD_DOCKER_IMAGE}" \
      /opt/blood/blood "$@"
  else
    die "blood 0.0.25 is not available on PATH (and no Docker fallback found)"
  fi
}

run_blood_with_corpus() {
  local manifest_host="$1"
  shift
  if [ "${BLOOD_EXEC_MODE}" = "native" ]; then
    (cd "${REPO_ROOT}" && "${BLOOD_RESOLVED}" run history_corpus.main -- --root "${CORPUS_DIR}" --manifest "${manifest_host}" "$@")
  elif [ "${BLOOD_EXEC_MODE}" = "docker" ]; then
    local pkg_cache="${BLOOD_PKG_CACHE:-/tmp/blood-pkg-cache-history-corpus}"
    mkdir -p "${pkg_cache}"
    docker run --rm \
      -v "${BLOOD_TOOLCHAIN_DIR}:/opt/blood:ro" \
      -v "${pkg_cache}:/home/runner/.cache/blood" \
      -v "${REPO_ROOT}:/work" \
      -v "${CORPUS_DIR}:/corpus:ro" \
      -v "${manifest_host}:/tmp/corpus-manifest.txt:ro" \
      -w /work \
      "${BLOOD_DOCKER_IMAGE}" \
      /opt/blood/blood run history_corpus.main -- --root /corpus --manifest /tmp/corpus-manifest.txt "$@"
  else
    die "blood 0.0.25 is not available on PATH (and no Docker fallback found)"
  fi
}

verify_sha256sums() {
  local sums_dir="$1"
  local sums_file="${sums_dir}/SHA256SUMS"
  [ -f "${sums_file}" ] || die "missing SHA256SUMS at ${sums_file}"
  if [ "${SHA256_TOOL}" = "sha256sum" ]; then
    (cd "${sums_dir}" && sha256sum -c SHA256SUMS >/dev/null)
  elif [ "${SHA256_TOOL}" = "shasum" ]; then
    (cd "${sums_dir}" && shasum -a 256 -c SHA256SUMS >/dev/null)
  else
    die "neither sha256sum nor shasum is installed"
  fi
}

if [ "${MODE}" = "check" ]; then
  printf 'run-history-corpus: check passed (pinned_sha=%s, lang=%s, blood_mode=%s, sha256=%s)\n' \
    "${PINNED_SHA}" "${CORPUS_LANG}" "${BLOOD_EXEC_MODE:-missing}" "${SHA256_TOOL:-missing}"
  exit 0
fi

command -v git >/dev/null 2>&1 || die "git is required"
[ -n "${BLOOD_EXEC_MODE}" ] || die "blood 0.0.25 is required (native on PATH or Docker fallback)"
[ -n "${SHA256_TOOL}" ] || die "sha256sum or shasum is required"

printf '==> [1/4] Checking out temporalio/sdk-history-corpus @ %s...\n' "${PINNED_SHA}"
if [ -d "${CORPUS_DIR}/.git" ]; then
  CURRENT_HEAD="$(git -C "${CORPUS_DIR}" rev-parse HEAD 2>/dev/null || true)"
  if [ "${CURRENT_HEAD}" != "${PINNED_SHA}" ]; then
    git -c url."https://github.com/".insteadOf="git@github.com:" -C "${CORPUS_DIR}" fetch --depth 1 origin "${PINNED_SHA}" >/dev/null 2>&1
    git -C "${CORPUS_DIR}" checkout --detach "${PINNED_SHA}" >/dev/null 2>&1
  fi
  ACTUAL_SHA="$(git -C "${CORPUS_DIR}" rev-parse HEAD)"
  [ "${ACTUAL_SHA}" = "${PINNED_SHA}" ] || die "checked-out SHA ${ACTUAL_SHA} != pinned ${PINNED_SHA}"
  printf 'Verified temporalio/sdk-history-corpus checkout at %s\n' "${ACTUAL_SHA}"
elif [ -d "${CORPUS_DIR}/rust" ] && [ -f "${CORPUS_DIR}/rust/SHA256SUMS" ]; then
  printf 'Reusing pre-populated corpus directory at %s\n' "${CORPUS_DIR}"
else
  mkdir -p "${CORPUS_DIR}"
  git -C "${CORPUS_DIR}" init -q
  git -C "${CORPUS_DIR}" remote add origin "${CORPUS_REPO}"
  git -c url."https://github.com/".insteadOf="git@github.com:" -C "${CORPUS_DIR}" fetch --depth 1 origin "${PINNED_SHA}" >/dev/null 2>&1
  git -C "${CORPUS_DIR}" checkout --detach "${PINNED_SHA}" >/dev/null 2>&1
  ACTUAL_SHA="$(git -C "${CORPUS_DIR}" rev-parse HEAD)"
  [ "${ACTUAL_SHA}" = "${PINNED_SHA}" ] || die "checked-out SHA ${ACTUAL_SHA} != pinned ${PINNED_SHA}"
  printf 'Verified temporalio/sdk-history-corpus checkout at %s\n' "${ACTUAL_SHA}"
fi

printf '==> [2/4] Verifying rust/SHA256SUMS...\n'
verify_sha256sums "${CORPUS_DIR}/rust"
printf 'Verified %s entries in rust/SHA256SUMS\n' "$(wc -l < "${CORPUS_DIR}/rust/SHA256SUMS" | tr -d '[:space:]')"

printf '==> [3/4] Checking Blood history_corpus runner...\n'
if [ "${BLOOD_EXEC_MODE}" = "docker" ]; then
  run_blood pkg fetch >/dev/null
fi
run_blood check "${BLOOD_RUNNER_REL}" --all-errors --format=compact

TARGET_DIR="${CORPUS_DIR}/${CORPUS_LANG}"
[ -d "${TARGET_DIR}" ] || die "corpus language directory does not exist: ${TARGET_DIR}"

MANIFEST_TMP="$(mktemp "${TMPDIR:-/tmp}/history-corpus-manifest.XXXXXX")"
(cd "${CORPUS_DIR}" && find "${CORPUS_LANG}" -name 'history.json' | LC_ALL=C sort) > "${MANIFEST_TMP}"

FIXTURE_COUNT="$(wc -l < "${MANIFEST_TMP}" | tr -d '[:space:]')"
[ "${FIXTURE_COUNT}" -gt 0 ] || die "no history.json fixtures found under ${TARGET_DIR}"

RUNNER_ARGS=()
if [ -n "${LIMIT}" ]; then
  RUNNER_ARGS+=(--limit "${LIMIT}")
fi
if [ "${VERBOSE}" -eq 1 ]; then
  RUNNER_ARGS+=(--verbose)
fi

printf '==> [4/4] Validating %s histories (discovered=%s, limit=%s)...\n' \
  "${CORPUS_LANG}" "${FIXTURE_COUNT}" "${LIMIT:-all}"

SUMMARY_OUTPUT=""
RUNNER_STATUS=0
if SUMMARY_OUTPUT="$(run_blood_with_corpus "${MANIFEST_TMP}" ${RUNNER_ARGS[@]+"${RUNNER_ARGS[@]}"} 2>&1)"; then
  RUNNER_STATUS=0
else
  RUNNER_STATUS=$?
fi

printf '%s\n' "${SUMMARY_OUTPUT}"

if [ -n "${JSON_REPORT}" ]; then
  SUMMARY_LINE="$(printf '%s\n' "${SUMMARY_OUTPUT}" | grep -E '^PASS: ' | tail -n 1 || true)"
  PASS_VAL="$(printf '%s' "${SUMMARY_LINE}" | sed -n 's/^PASS: \([0-9]*\).*/\1/p')"
  REPLAYED_VAL="$(printf '%s' "${SUMMARY_LINE}" | sed -n 's/.*replayed: \([0-9]*\).*/\1/p')"
  PARSED_VAL="$(printf '%s' "${SUMMARY_LINE}" | sed -n 's/.*parsed: \([0-9]*\).*/\1/p')"
  FAIL_VAL="$(printf '%s' "${SUMMARY_LINE}" | sed -n 's/.*FAIL: \([0-9]*\).*/\1/p')"
  SKIP_VAL="$(printf '%s' "${SUMMARY_LINE}" | sed -n 's/.*SKIP: \([0-9]*\).*/\1/p')"
  TOTAL_VAL="$(printf '%s' "${SUMMARY_LINE}" | sed -n 's/.*TOTAL: \([0-9]*\).*/\1/p')"
  cat > "${JSON_REPORT}" <<EOF
{
  "pinned_sha": "${PINNED_SHA}",
  "lang": "${CORPUS_LANG}",
  "pass": ${PASS_VAL:-0},
  "replayed": ${REPLAYED_VAL:-0},
  "parsed": ${PARSED_VAL:-0},
  "fail": ${FAIL_VAL:-0},
  "skip": ${SKIP_VAL:-0},
  "total": ${TOTAL_VAL:-0}
}
EOF
  printf 'Wrote JSON report -> %s\n' "${JSON_REPORT}"
fi

exit "${RUNNER_STATUS}"
