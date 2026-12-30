#!/usr/bin/env bash
set -euo pipefail

# Real-server smoke + independent history verification + unreachable-server
# negative control for the live features conformance runner.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

TMP_DIR="$(mktemp -d)"
DEV_SERVER_PID=""
cleanup() {
  if [ -n "${DEV_SERVER_PID}" ]; then
    kill "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
    wait "${DEV_SERVER_PID}" >/dev/null 2>&1 || true
  fi
  rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

command -v temporal >/dev/null 2>&1 || die "temporal CLI is required"
BLOOD_BIN="${BLOOD_BIN:-$(command -v blood || echo "${HOME}/.blood/bin/blood")}"
[ -x "${BLOOD_BIN}" ] || die "blood compiler is required"

printf '==> [1/3] Negative control: direct Blood runner against unreachable server...\n'
UNREACHABLE_ERR="${TMP_DIR}/unreachable.err"
if (cd "${REPO_ROOT}" && "${BLOOD_BIN}" run features_harness.main -- \
  --server "127.0.0.1:1" \
  --namespace default \
  --task-queue "unreachable-tq" \
  workflow_cancellation/reason >"${TMP_DIR}/unreachable.out" 2>"${UNREACHABLE_ERR}"); then
  die "expected nonzero exit against unreachable server 127.0.0.1:1"
fi
grep -Eqi 'connect|refused|transport|client' "${UNREACHABLE_ERR}" \
  || die "expected connection-related error message, got: $(cat "${UNREACHABLE_ERR}")"
printf '  PASS  unreachable server rejected with connection error\n'

printf '==> [2/3] Live smoke: run workflow_cancellation/reason against real temporal dev server...\n'
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
SERVER_ADDR="127.0.0.1:${PORT}"
temporal server start-dev --headless --ip 127.0.0.1 --port "${PORT}" --namespace default --log-level error >/dev/null 2>&1 &
DEV_SERVER_PID=$!

for _ in $(seq 1 60); do
  if python3 -c "import socket; s=socket.create_connection(('127.0.0.1', ${PORT}), 0.2); s.close()" >/dev/null 2>&1; then
    break
  fi
  sleep 0.25
done

REPORT_PATH="${TMP_DIR}/report.json"
ARTIFACTS_DIR="${TMP_DIR}/artifacts"
bash "${REPO_ROOT}/scripts/run-features.sh" \
  --server "${SERVER_ADDR}" \
  --namespace default \
  --artifacts-dir "${ARTIFACTS_DIR}" \
  --json-report "${REPORT_PATH}" \
  workflow_cancellation/reason

printf '==> [3/3] Independently fetching server history & verifying artifact match...\n'
python3 - "${REPORT_PATH}" "${SERVER_ADDR}" <<'PY'
import json, subprocess, sys

report_path, server = sys.argv[1], sys.argv[2]
report = json.load(open(report_path, encoding="utf-8"))
assert report["fail"] == 0, report
assert report["live_pass"] == 1 and report["replay_pass"] == 1, report
res = report["results"][0]
wf_id = res["workflow_id"]
run_id = res["run_id"]
hist_path = res["history_path"]
assert wf_id and run_id, res
assert res["turns_replayed"] > 0 and res["commands_matched"] > 0, res

saved = json.load(open(hist_path, encoding="utf-8"))
raw = subprocess.check_output(
    [
        "temporal", "workflow", "show",
        "--address", server,
        "--namespace", "default",
        "--workflow-id", wf_id,
        "--run-id", run_id,
        "--output", "json",
    ],
    text=True,
)
fresh = json.loads(raw)

assert saved == fresh, f"saved history artifact differs from fresh server history for {wf_id}/{run_id}"
print(f"  PASS  independent full history verified ({len(fresh['events'])} events, wf={wf_id}, run={run_id})")
PY

printf 'run-features-live-test: ALL PASSED\n'
