#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
INTEROP_DIR="${REPO_ROOT}/tests/stream_interop"
INTEGRATION_FILE="${REPO_ROOT}/pkg/temporal.integration/workflow_streams_tests.blood"

MODE="run"
SERVER_ADDR=""
NAMESPACE="default"
DEV_SERVER_PID=""
GO_BIN=""
TMP_DIR=""
HOST_PID=""
GO_HOST_PID=""

cleanup() {
  if [ -n "${HOST_PID}" ]; then
    kill "${HOST_PID}" >/dev/null 2>&1 || true
    wait "${HOST_PID}" >/dev/null 2>&1 || true
  fi
  if [ -n "${GO_HOST_PID}" ]; then
    kill "${GO_HOST_PID}" >/dev/null 2>&1 || true
    wait "${GO_HOST_PID}" >/dev/null 2>&1 || true
  fi
  if [ -n "${DEV_SERVER_PID}" ]; then
    kill "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
    wait "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
  fi
  if [ -n "${TMP_DIR}" ]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/run-stream-interop.sh [--check] [--server <host:port>] [--namespace <name>] [--help]

Cross-SDK Workflow Streams interop verifier between Blood and pinned Go
`go.temporal.io/sdk/contrib/workflowstreams v0.1.1`.

Modes:
  --check              Validate `tests/stream_interop/{go.mod,go.sum,main.go}`
                       (pinned v0.1.1), compile the Go peer, and verify
                       `pkg/temporal.integration/workflow_streams_tests.blood`
                       without starting a Temporal server.
  (default)            Run `--mode dump-fixtures`, Direction A (Go publisher ->
                       Blood workflow), and Direction B (Blood subscriber ->
                       Go workflow across Continue-As-New and terminal fallback).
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
    --server)
      [ "$#" -ge 2 ] || die "--server requires a host:port value"
      SERVER_ADDR="$2"
      shift 2
      ;;
    --namespace)
      [ "$#" -ge 2 ] || die "--namespace requires a value"
      NAMESPACE="$2"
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

check_prereqs() {
  [ -f "${INTEROP_DIR}/go.mod" ] || die "missing ${INTEROP_DIR}/go.mod"
  [ -f "${INTEROP_DIR}/go.sum" ] || die "missing ${INTEROP_DIR}/go.sum"
  [ -f "${INTEROP_DIR}/main.go" ] || die "missing ${INTEROP_DIR}/main.go"
  [ -f "${INTEGRATION_FILE}" ] || die "missing ${INTEGRATION_FILE}"

  grep -q 'go.temporal.io/sdk/contrib/workflowstreams v0.1.1' "${INTEROP_DIR}/go.mod" \
    || die "tests/stream_interop/go.mod must pin go.temporal.io/sdk/contrib/workflowstreams v0.1.1"
  grep -q 'stream_interop_blood_host' "${INTEGRATION_FILE}" \
    || die "${INTEGRATION_FILE} missing stream_interop_blood_host"
  grep -q 'stream_interop_blood_subscriber' "${INTEGRATION_FILE}" \
    || die "${INTEGRATION_FILE} missing stream_interop_blood_subscriber"
  grep -q '@tag("stream-interop", "core-ffi")' "${INTEGRATION_FILE}" \
    || die "${INTEGRATION_FILE} missing @tag(\"stream-interop\", \"core-ffi\")"

  command -v go >/dev/null 2>&1 || die "go toolchain not found in PATH"
  TMP_DIR="$(mktemp -d)"
  GO_BIN="${TMP_DIR}/stream_interop"
  (cd "${INTEROP_DIR}" && go build -o "${GO_BIN}" .)
}

start_dev_server() {
  local port
  port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"
  SERVER_ADDR="127.0.0.1:${port}"
  temporal server start-dev \
    --ip 127.0.0.1 \
    --port "${port}" \
    --headless \
    --log-level warn \
    >"${TMP_DIR}/temporal.log" 2>&1 &
  DEV_SERVER_PID=$!

  local i=0
  while [ "${i}" -lt 100 ]; do
    if python3 -c "import socket; s = socket.create_connection(('127.0.0.1', ${port}), 0.2); s.close()" >/dev/null 2>&1; then
      return 0
    fi
    i=$((i + 1))
    sleep 0.1
  done
  cat "${TMP_DIR}/temporal.log" >&2 || true
  die "ephemeral temporal dev server failed to listen on ${SERVER_ADDR}"
}

check_prereqs

if [ "${MODE}" = "check" ]; then
  echo "run-stream-interop --check: ok (workflowstreams v0.1.1 pinned, Go peer builds, Blood interop tests present)"
  exit 0
fi

command -v blood >/dev/null 2>&1 || die "blood toolchain not found in PATH"
if [ -z "${SERVER_ADDR}" ]; then
  command -v temporal >/dev/null 2>&1 || die "temporal CLI not found in PATH (pass --server <host:port>)"
  start_dev_server
fi

echo "==> Step 1/3: Verify Go workflowstreams@v0.1.1 golden wire fixtures"
FIXTURES_JSON="$("${GO_BIN}" --mode dump-fixtures)"
printf '%s\n' "${FIXTURES_JSON}" | python3 -c '
import json, sys
data = json.load(sys.stdin)
assert data["publish_signal"] == "__temporal_workflow_stream_publish"
assert data["poll_update"] == "__temporal_workflow_stream_poll"
assert data["offset_query"] == "__temporal_workflow_stream_offset"
assert data["item_json_hi"] == "ChYKCGVuY29kaW5nEgpqc29uL3BsYWluEgQiaGki"
assert data["item_bytes_0001ff"] == "ChgKCGVuY29kaW5nEgxiaW5hcnkvcGxhaW4SAwAB/w=="
assert data["item_binary_null"] == "ChcKCGVuY29kaW5nEgtiaW5hcnkvbnVsbA=="
assert data["snapshot"]["base_offset"] == 10
assert data["snapshot"]["publisher_sequences"] == {"pub-a": 5, "pub-b": 2}
print("dump-fixtures ok")
'

SUFFIX="$(date +%s)-$$"
BLOOD_WF_ID="stream-interop-blood-${SUFFIX}"
BLOOD_TQ="stream-interop-blood-tq-${SUFFIX}"
GO_WF_ID="stream-interop-go-${SUFFIX}"
GO_TQ="stream-interop-go-tq-${SUFFIX}"

echo "==> Step 2/3: Direction A (Go publisher/subscriber -> Blood workflow)"
(
  cd "${REPO_ROOT}"
  TEMPORAL_STREAM_INTEROP_ADDR="${SERVER_ADDR}" \
  TEMPORAL_STREAM_INTEROP_NS="${NAMESPACE}" \
  TEMPORAL_STREAM_INTEROP_TQ="${BLOOD_TQ}" \
  TEMPORAL_STREAM_INTEROP_WF_ID="${BLOOD_WF_ID}" \
    blood test --tag stream-interop -k stream_interop_blood_host --fail-fast
) >"${TMP_DIR}/blood_host.log" 2>&1 &
HOST_PID=$!

"${GO_BIN}" --mode publish-to-blood \
  --server "${SERVER_ADDR}" \
  --namespace "${NAMESPACE}" \
  --workflow-id "${BLOOD_WF_ID}" \
  --topic events

if ! wait "${HOST_PID}"; then
  cat "${TMP_DIR}/blood_host.log" >&2 || true
  die "Direction A failed: Blood host test exited non-zero"
fi
HOST_PID=""
echo "direction A ok"

echo "==> Step 3/3: Direction B (Blood subscriber -> Go workflow across Continue-As-New)"
"${GO_BIN}" --mode host-go-workflow \
  --server "${SERVER_ADDR}" \
  --namespace "${NAMESPACE}" \
  --task-queue "${GO_TQ}" \
  --workflow-id "${GO_WF_ID}" \
  >"${TMP_DIR}/go_host.log" 2>&1 &
GO_HOST_PID=$!

# Wait briefly for Go workflow execution to be started before launching Blood subscriber.
i=0
while [ "${i}" -lt 100 ]; do
  if grep -q "started go workflow" "${TMP_DIR}/go_host.log" 2>/dev/null; then
    break
  fi
  i=$((i + 1))
  sleep 0.1
done
grep -q "started go workflow" "${TMP_DIR}/go_host.log" || {
  cat "${TMP_DIR}/go_host.log" >&2 || true
  die "Go host workflow failed to start"
}

if ! (
  cd "${REPO_ROOT}"
  TEMPORAL_STREAM_INTEROP_ADDR="${SERVER_ADDR}" \
  TEMPORAL_STREAM_INTEROP_NS="${NAMESPACE}" \
  TEMPORAL_STREAM_INTEROP_WF_ID="${GO_WF_ID}" \
    blood test --tag stream-interop -k stream_interop_blood_subscriber --fail-fast
); then
  cat "${TMP_DIR}/go_host.log" >&2 || true
  die "Direction B failed: Blood subscriber test exited non-zero"
fi

# Wait briefly for Go host to confirm workflow completion, then stop worker cleanly.
i=0
while [ "${i}" -lt 100 ]; do
  if grep -q "host-go-workflow ok:" "${TMP_DIR}/go_host.log" 2>/dev/null; then
    break
  fi
  i=$((i + 1))
  sleep 0.1
done
grep -q "host-go-workflow ok:" "${TMP_DIR}/go_host.log" || {
  cat "${TMP_DIR}/go_host.log" >&2 || true
  die "Direction B failed: Go host workflow did not complete cleanly"
}
kill -TERM "${GO_HOST_PID}" >/dev/null 2>&1 || true
if ! wait "${GO_HOST_PID}"; then
  cat "${TMP_DIR}/go_host.log" >&2 || true
  die "Direction B failed: Go host exited non-zero"
fi
GO_HOST_PID=""
cat "${TMP_DIR}/go_host.log"
echo "direction B ok"
echo "run-stream-interop: ALL PASSED"
