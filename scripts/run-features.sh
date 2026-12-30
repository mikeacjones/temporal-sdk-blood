#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

HARNESS_DIR="${REPO_ROOT}/tests/features_harness"
PINNED_SHA_FILE="${HARNESS_DIR}/PINNED_SHA"
SCENARIOS_FILE="${HARNESS_DIR}/scenarios.json"
COVERAGE_PY="${HARNESS_DIR}/coverage.py"
BLOOD_RUNNER_REL="tests/features_harness/blood_runner"
HERMETIC_RUNNER_REL="tests/features_harness/hermetic_runner"
ARTIFACTS_DIR="${REPO_ROOT}/.artifacts/features"

MODE="run"
SERVER_ADDR=""
NAMESPACE="default"
FEATURES_DIR=""
JSON_REPORT=""
DEV_SERVER_PID=""
PATTERNS=()

cleanup() {
  if [ -n "${DEV_SERVER_PID}" ]; then
    kill "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
    wait "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/run-features.sh [OPTIONS] [SCENARIO...]

Runs the pinned upstream `temporalio/features` conformance suite for Blood.
Live mode executes each implemented scenario against a real Temporal dev server
(`temporal server start-dev` or `--server`), exports the exact workflow/run
history JSON, validates scenario-specific history assertions, and replays the
exported history through the Blood `Replayer` (mandatory; cannot be skipped).

Modes:
  (default)               Checkout pinned temporalio/features, validate full
                          upstream accounting, start live Temporal dev server
                          (unless `--server` is supplied), run live + replay
                          scenarios, and write artifacts to `.artifacts/features/`.
  --check                 Offline validation of PINNED_SHA, scenarios.json
                          schema v2, coverage helper, and runner manifests
                          (no network, no server, no Core staticlib required).
  --check-upstream        Validate pinned temporalio/features discovery and
                          Blood live catalog equality (detects upstream drift).
  --hermetic              Run the 12 pure-Blood simulator scenarios without a
                          Temporal server or Core staticlib.
  --dry-run               Print planned checkout and execution steps.
  --help, -h              Print this help text.

Options:
  --server <host:port>    Target an existing Temporal server instead of
                          starting an ephemeral `temporal server start-dev`.
  --namespace <name>      Temporal namespace to use (default: default).
  --features-dir <dir>    Directory to clone/reuse `temporalio/features`
                          (default: /tmp/temporalio-features-pinned).
  --artifacts-dir <dir>   Directory for retained history JSON and logs
                          (default: .artifacts/features).
  --json-report <path>    Write machine-readable JSON summary report.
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
    --check-upstream)
      MODE="check-upstream"
      shift
      ;;
    --hermetic)
      MODE="hermetic"
      shift
      ;;
    --dry-run)
      MODE="dry-run"
      shift
      ;;
    --no-history-check)
      die "--no-history-check has been removed; mandatory history replay is always enforced"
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
    --features-dir)
      [ "$#" -ge 2 ] || die "--features-dir requires a value"
      FEATURES_DIR="$2"
      shift 2
      ;;
    --artifacts-dir)
      [ "$#" -ge 2 ] || die "--artifacts-dir requires a value"
      ARTIFACTS_DIR="$2"
      shift 2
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
    --*)
      die "unknown option: $1"
      ;;
    *)
      PATTERNS+=("$1")
      shift
      ;;
  esac
done

[ -f "${PINNED_SHA_FILE}" ] || die "missing pinned SHA file: ${PINNED_SHA_FILE}"
[ -f "${SCENARIOS_FILE}" ] || die "missing scenarios manifest: ${SCENARIOS_FILE}"
[ -f "${COVERAGE_PY}" ] || die "missing coverage helper: ${COVERAGE_PY}"
[ -f "${REPO_ROOT}/${BLOOD_RUNNER_REL}/package.blood" ] || die "missing Blood live runner manifest"
[ -f "${REPO_ROOT}/${HERMETIC_RUNNER_REL}/package.blood" ] || die "missing Blood hermetic runner manifest"

command -v python3 >/dev/null 2>&1 || die "python3 is required"

PINNED_SHA="$(grep -v '^[[:space:]]*#' "${PINNED_SHA_FILE}" | grep -v '^[[:space:]]*$' | head -n 1 | tr -d '[:space:]')"
if ! printf '%s' "${PINNED_SHA}" | grep -Eq '^[0-9a-f]{40}$'; then
  die "invalid 40-hex commit SHA in ${PINNED_SHA_FILE}: '${PINNED_SHA}'"
fi

FEATURES_REPO="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["repo"])' "${SCENARIOS_FILE}")"
[ -n "${FEATURES_REPO}" ] || die "missing .repo in ${SCENARIOS_FILE}"

FEATURES_DIR="${FEATURES_DIR:-/tmp/temporalio-features-pinned}"

# Resolve Blood invocation (native `blood` or optional Docker fallback).
BLOOD_EXEC_MODE=""
BLOOD_RESOLVED="${BLOOD_BIN:-}"
if [ -n "${BLOOD_RESOLVED}" ] && [ -x "${BLOOD_RESOLVED}" ]; then
  BLOOD_EXEC_MODE="native"
elif command -v blood >/dev/null 2>&1; then
  BLOOD_RESOLVED="$(command -v blood)"
  BLOOD_EXEC_MODE="native"
elif [ -x "${HOME}/.blood/bin/blood" ]; then
  BLOOD_RESOLVED="${HOME}/.blood/bin/blood"
  BLOOD_EXEC_MODE="native"
fi

run_blood() {
  if [ "${BLOOD_EXEC_MODE}" = "native" ]; then
    (cd "${REPO_ROOT}" && "${BLOOD_RESOLVED}" "$@")
  else
    die "blood 0.0.28 is not available on PATH (set BLOOD_BIN or add ~/.blood/bin to PATH)"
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

ensure_upstream_checkout() {
  command -v git >/dev/null 2>&1 || die "git is required"
  if [ -d "${FEATURES_DIR}/.git" ]; then
    local current_head
    current_head="$(git -C "${FEATURES_DIR}" rev-parse HEAD 2>/dev/null || true)"
    if [ "${current_head}" != "${PINNED_SHA}" ]; then
      git -C "${FEATURES_DIR}" fetch --depth 1 origin "${PINNED_SHA}" >/dev/null 2>&1
      git -C "${FEATURES_DIR}" checkout --detach "${PINNED_SHA}" >/dev/null 2>&1
    fi
  elif [ -d "${FEATURES_DIR}/features" ] && [ "${FEATURES_DIR_ALLOW_UNPINNED:-0}" = "1" ]; then
    return 0
  else
    mkdir -p "${FEATURES_DIR}"
    git -C "${FEATURES_DIR}" init -q
    git -C "${FEATURES_DIR}" remote add origin "${FEATURES_REPO}"
    git -C "${FEATURES_DIR}" fetch --depth 1 origin "${PINNED_SHA}" >/dev/null 2>&1
    git -C "${FEATURES_DIR}" checkout --detach "${PINNED_SHA}" >/dev/null 2>&1
  fi

  local actual_sha
  actual_sha="$(git -C "${FEATURES_DIR}" rev-parse HEAD)"
  [ "${actual_sha}" = "${PINNED_SHA}" ] || die "checked-out SHA ${actual_sha} != pinned ${PINNED_SHA}"
}

query_live_ids() {
  local out_file="$1"
  run_blood run features_harness.main -- --list-live 2>/dev/null > "${out_file}" \
    || die "failed to query implemented live scenarios via features_harness.main --list-live"
}

if [ "${MODE}" = "check" ]; then
  SUMMARY_JSON="$(python3 "${COVERAGE_PY}" check-schema --manifest "${SCENARIOS_FILE}")"
  INV_TOTAL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["inventory_total"])' "${SUMMARY_JSON}")"
  INV_IMPL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["implemented"])' "${SUMMARY_JSON}")"
  INV_EXCL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["excluded"])' "${SUMMARY_JSON}")"
  printf 'run-features: check passed (pinned_sha=%s, inventory=%s, implemented=%s, excluded=%s, blood_mode=%s, temporal=%s)\n' \
    "${PINNED_SHA}" "${INV_TOTAL}" "${INV_IMPL}" "${INV_EXCL}" "${BLOOD_EXEC_MODE:-missing}" "$(command -v temporal 2>/dev/null || echo missing)"
  exit 0
fi

if [ "${MODE}" = "dry-run" ]; then
  SUMMARY_JSON="$(python3 "${COVERAGE_PY}" check-schema --manifest "${SCENARIOS_FILE}")"
  INV_TOTAL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["inventory_total"])' "${SUMMARY_JSON}")"
  INV_IMPL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["implemented"])' "${SUMMARY_JSON}")"
  INV_EXCL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["excluded"])' "${SUMMARY_JSON}")"
  printf 'run-features: dry-run (pinned_sha=%s, repo=%s, dir=%s)\n' \
    "${PINNED_SHA}" "${FEATURES_REPO}" "${FEATURES_DIR}"
  printf '  1. Checkout %s @ %s into %s\n' "${FEATURES_REPO}" "${PINNED_SHA}" "${FEATURES_DIR}"
  printf '  2. Validate exhaustive upstream accounting (%s dirs: %s implemented, %s excluded) + Blood --list-live\n' \
    "${INV_TOTAL}" "${INV_IMPL}" "${INV_EXCL}"
  printf '  3. Start ephemeral `temporal server start-dev --headless` (unless --server passed)\n'
  printf '  4. Run %s live Blood scenarios with mandatory history export + Blood Replayer verification\n' "${INV_IMPL}"
  printf '  5. Retain history JSON artifacts under %s and write summary report\n' "${ARTIFACTS_DIR}"
  exit 0
fi

if [ "${MODE}" = "hermetic" ]; then
  [ -n "${BLOOD_EXEC_MODE}" ] || die "blood 0.0.28 is required for --hermetic"
  printf '==> Running hermetic simulator feature scenarios (no server, no Core FFI)...\n'
  run_blood check "${HERMETIC_RUNNER_REL}" --all-errors --format=compact
  if [ "${#PATTERNS[@]}" -gt 0 ]; then
    run_blood run features_harness_hermetic.main -- "${PATTERNS[@]}"
  else
    run_blood run features_harness_hermetic.main
  fi
  exit 0
fi

[ -n "${BLOOD_EXEC_MODE}" ] || die "blood 0.0.28 is required"

CORE_LIB="${REPO_ROOT}/pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a"
[ -f "${CORE_LIB}" ] || die "missing Core staticlib at ${CORE_LIB} (run bash scripts/build-core.sh first)"

TMP_DIR="$(mktemp -d)"
cleanup_all() {
  cleanup
  rm -rf "${TMP_DIR}"
}
trap cleanup_all EXIT

LIVE_IDS_FILE="${TMP_DIR}/live_ids.txt"
query_live_ids "${LIVE_IDS_FILE}"

if [ "${MODE}" = "check-upstream" ]; then
  ensure_upstream_checkout
  SUMMARY_JSON="$(python3 "${COVERAGE_PY}" check-upstream \
    --features-dir "${FEATURES_DIR}" \
    --manifest "${SCENARIOS_FILE}" \
    --live-ids-file "${LIVE_IDS_FILE}")"
  printf 'run-features: check-upstream passed (pinned_sha=%s, %s)\n' "${PINNED_SHA}" "${SUMMARY_JSON}"
  exit 0
fi

# Default mode: live execution + mandatory history replay
printf '==> [1/4] Checking out temporalio/features @ %s...\n' "${PINNED_SHA}"
ensure_upstream_checkout
printf 'Verified temporalio/features checkout at %s\n' "${PINNED_SHA}"

printf '==> [2/4] Validating exhaustive upstream accounting & Blood live runner...\n'
run_blood check "${BLOOD_RUNNER_REL}" --all-errors --format=compact

PLAN_JSON="$(python3 "${COVERAGE_PY}" plan \
  --features-dir "${FEATURES_DIR}" \
  --manifest "${SCENARIOS_FILE}" \
  --live-ids-file "${LIVE_IDS_FILE}" \
  ${PATTERNS[@]+"${PATTERNS[@]}"})"

INV_TOTAL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["summary"]["inventory_total"])' "${PLAN_JSON}")"
INV_EXPANDED="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["summary"]["expanded_cases"])' "${PLAN_JSON}")"
INV_IMPL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["summary"]["implemented"])' "${PLAN_JSON}")"
INV_EXCL="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["summary"]["excluded"])' "${PLAN_JSON}")"

SELECTED_IDS=()
while IFS= read -r sid; do
  [ -n "${sid}" ] && SELECTED_IDS+=("${sid}")
done < <(python3 -c 'import json,sys; [print(c["id"]) for c in json.loads(sys.argv[1])["plan"]]' "${PLAN_JSON}")

[ "${#SELECTED_IDS[@]}" -gt 0 ] || die "no implemented live scenarios selected"

# Build optional Go tracing peer if tracing/encoded_headers is selected and peer exists.
PEER_BIN=""
for sid in "${SELECTED_IDS[@]}"; do
  if [ "${sid}" = "tracing/encoded_headers" ] && [ -f "${HARNESS_DIR}/tracing_peer/go.mod" ]; then
    command -v go >/dev/null 2>&1 || die "go is required to build tracing/encoded_headers cross-language peer"
    PEER_BIN="${TMP_DIR}/tracing_peer"
    (cd "${HARNESS_DIR}/tracing_peer" && go build -o "${PEER_BIN}" .) \
      || die "failed to build tracing_peer Go binary"
    break
  fi
done

printf '==> [3/4] Starting/connecting to live Temporal dev server...\n'
command -v temporal >/dev/null 2>&1 || die "temporal CLI is required for live execution and history export"
if [ -z "${SERVER_ADDR}" ]; then
  PORT="$(pick_free_port)"
  SERVER_ADDR="127.0.0.1:${PORT}"
  temporal server start-dev --headless --ip 127.0.0.1 --port "${PORT}" --namespace "${NAMESPACE}" --log-level error >/dev/null 2>&1 &
  DEV_SERVER_PID=$!
  wait_for_port 127.0.0.1 "${PORT}" || die "Temporal dev server failed to listen on ${SERVER_ADDR}"
fi

temporal operator namespace describe --address "${SERVER_ADDR}" "${NAMESPACE}" >/dev/null 2>&1 \
  || die "failed to verify live Temporal server namespace '${NAMESPACE}' at ${SERVER_ADDR}"
printf 'Live Temporal dev server verified at %s (namespace=%s)\n' "${SERVER_ADDR}" "${NAMESPACE}"

printf '==> [4/4] Running %d live + mandatory-replay feature scenario(s)...\n' "${#SELECTED_IDS[@]}"
mkdir -p "${ARTIFACTS_DIR}"

RUN_NONCE="$(python3 -c 'import uuid; print(uuid.uuid4().hex[:8])')"
LIVE_PASS=0
REPLAY_PASS=0
FAIL_COUNT=0
RESULTS_NDJSON="${TMP_DIR}/results.ndjson"
: > "${RESULTS_NDJSON}"

for sid in "${SELECTED_IDS[@]}"; do
  sanitized="$(printf '%s' "${sid}" | tr '/' '-')"
  tq="blood-feat-${sanitized}-${RUN_NONCE}"
  wf_id="blood-feat-${sanitized}-${RUN_NONCE}"
  hist_path="${ARTIFACTS_DIR}/${sanitized}.history.json"
  rm -f "${hist_path}"

  runner_args=(
    --server "${SERVER_ADDR}"
    --namespace "${NAMESPACE}"
    --task-queue "${tq}"
    --workflow-id "${wf_id}"
    --history-path "${hist_path}"
  )
  if [ "${sid}" = "tracing/encoded_headers" ] && [ -n "${PEER_BIN}" ]; then
    runner_args+=(--peer-bin "${PEER_BIN}")
  fi
  runner_args+=("${sid}")

  out_file="${TMP_DIR}/${sanitized}.stdout"
  err_file="${TMP_DIR}/${sanitized}.stderr"
  if run_blood run features_harness.main -- "${runner_args[@]}" >"${out_file}" 2>"${err_file}"; then
    pass_line="$(grep '^PASS ' "${out_file}" | tail -n 1 || true)"
    [ -n "${pass_line}" ] || die "runner exited 0 for ${sid} without emitting PASS summary line"
    [ -s "${hist_path}" ] || die "runner exited 0 for ${sid} without writing history artifact ${hist_path}"
    printf '  PASS  %s (%s)\n' "${sid}" "${pass_line#PASS "${sid}" }"
    LIVE_PASS=$((LIVE_PASS + 1))
    REPLAY_PASS=$((REPLAY_PASS + 1))
    python3 - "${sid}" "${pass_line}" "${hist_path}" >> "${RESULTS_NDJSON}" <<'PY'
import json, re, sys
sid, line, hpath = sys.argv[1], sys.argv[2], sys.argv[3]
kv = dict(re.findall(r'(\w+)=([^\s]+)', line))
print(json.dumps({
    "id": sid,
    "status": "pass",
    "workflow_id": kv.get("workflow_id", ""),
    "run_id": kv.get("run_id", ""),
    "turns_replayed": int(kv.get("turns", "0")),
    "commands_matched": int(kv.get("commands", "0")),
    "history_path": hpath,
}))
PY
  else
    printf '  FAIL  %s\n' "${sid}"
    cat "${out_file}" "${err_file}" | sed 's/^/        /' >&2
    FAIL_COUNT=$((FAIL_COUNT + 1))
    python3 - "${sid}" "${hist_path}" >> "${RESULTS_NDJSON}" <<'PY'
import json, sys
print(json.dumps({"id": sys.argv[1], "status": "fail", "history_path": sys.argv[2]}))
PY
  fi
done

printf '\n=== temporalio/features Live + Replay Summary (SHA %s, server %s) ===\n' "${PINNED_SHA:0:12}" "${SERVER_ADDR}"
printf 'INVENTORY: %d dirs (%d expanded cases) | IMPLEMENTED: %d | EXCLUDED: %d\n' \
  "${INV_TOTAL}" "${INV_EXPANDED}" "${INV_IMPL}" "${INV_EXCL}"
printf 'SELECTED: %d | LIVE PASS: %d | REPLAY PASS: %d | FAIL: %d\n' \
  "${#SELECTED_IDS[@]}" "${LIVE_PASS}" "${REPLAY_PASS}" "${FAIL_COUNT}"

if [ -n "${JSON_REPORT}" ]; then
  mkdir -p "$(dirname "${JSON_REPORT}")"
  python3 - "${PINNED_SHA}" "${SERVER_ADDR}" "${NAMESPACE}" \
    "${INV_TOTAL}" "${INV_EXPANDED}" "${INV_IMPL}" "${INV_EXCL}" \
    "${#SELECTED_IDS[@]}" "${LIVE_PASS}" "${REPLAY_PASS}" "${FAIL_COUNT}" \
    "${RESULTS_NDJSON}" "${JSON_REPORT}" <<'PY'
import json, sys
(
    sha, server, ns,
    inv_total, inv_expanded, inv_impl, inv_excl,
    selected, live_pass, replay_pass, fail_count,
    ndjson_path, out_path,
) = sys.argv[1:]
results = []
with open(ndjson_path, encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if line:
            results.append(json.loads(line))
report = {
    "pinned_sha": sha,
    "server": server,
    "namespace": ns,
    "inventory_total": int(inv_total),
    "expanded_cases": int(inv_expanded),
    "implemented": int(inv_impl),
    "excluded": int(inv_excl),
    "selected": int(selected),
    "live_pass": int(live_pass),
    "replay_pass": int(replay_pass),
    "fail": int(fail_count),
    "results": results,
}
with open(out_path, "w", encoding="utf-8") as f:
    json.dump(report, f, indent=2)
    f.write("\n")
PY
  printf 'Wrote JSON report -> %s\n' "${JSON_REPORT}"
fi

[ "${FAIL_COUNT}" -eq 0 ]
