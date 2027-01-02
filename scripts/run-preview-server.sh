#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CASE=""
CLI_PATH="${TEMPORAL_PREVIEW_CLI_PATH:-}"
TARGET_ADDR="${TEMPORAL_PREVIEW_SERVER_TARGET:-}"
TIME_SKIPPING_KEY="auto"
ARTIFACTS_DIR=""
EVIDENCE_OUT=""
CHECK_ONLY=0
DRY_RUN=0
UNIT_ONLY=0
REQUIRE_CAPABILITIES=()
TMP_DIR=""

usage() {
  cat <<'EOF'
Usage: scripts/run-preview-server.sh [OPTIONS]

Opt-in preview server integration runner for V2 time-skipping and upstream-
dependent Nexus protocol probes. Records exact CLI, Server, UI, and api-go
versions plus dynamic configuration and capability evidence in sanitized JSON.

Options:
  --case, --profile <name>         Case to run:
                                     baseline-v2           (CLI 1.10.1 / Server 1.32.2 / api-go v1.63.5)
                                     baseline-v2-disabled  (CLI 1.10.1 / Server 1.32.2, negative control)
                                     v2                    (CLI 1.11.0 / Server 1.33.0 / api-go v1.64.3)
                                     standalone-nexus      (CLI 1.10.1 / Server 1.32.2, enableStandalone)
  --cli-path, --cli <path>         Path to Temporal CLI binary (or TEMPORAL_PREVIEW_CLI_PATH)
  --target <host:port>             Explicit target override (or TEMPORAL_PREVIEW_SERVER_TARGET)
  --time-skipping-key <key>        auto | frontend.WorkflowTimeSkippingEnabled | system.workflowTimeSkippingEnabled
  --require-capability <cap>       Fail unless capability is true in evidence (repeatable)
  --artifacts-dir <dir>            Artifact directory (default: .artifacts/preview-server/<case>)
  --evidence-out <path>            Explicit sanitized evidence JSON output path
  --check                          Validate CLI binary, versions, and dynamic config key only
  --dry-run                        Validate inputs and print planned execution without running
  --unit-only                      Run offline preview server unit & property tests only
  -h, --help                       Show this help text

Environment:
  TEMPORAL_PREVIEW_CLI_PATH        Default path to Temporal CLI binary
  TEMPORAL_PREVIEW_SERVER_TARGET   Optional explicit target override
  BLOOD_BIN                        Optional path to blood compiler binary

Credentials (TEMPORAL_API_KEY, TLS keys, auth headers) are never printed or
written to evidence artifacts.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

die_usage() {
  printf 'error: %s\n' "$*" >&2
  exit 2
}

cleanup() {
  if [ -n "${TMP_DIR}" ] && [ -d "${TMP_DIR}" ]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT INT TERM

while [ "$#" -gt 0 ]; do
  case "$1" in
    --case|--profile)
      [ "$#" -ge 2 ] || die_usage "$1 requires a value"
      CASE="$2"
      shift 2
      ;;
    --case=*|--profile=*)
      CASE="${1#*=}"
      shift
      ;;
    --cli-path|--cli)
      [ "$#" -ge 2 ] || die_usage "$1 requires a value"
      CLI_PATH="$2"
      shift 2
      ;;
    --cli-path=*|--cli=*)
      CLI_PATH="${1#*=}"
      shift
      ;;
    --target)
      [ "$#" -ge 2 ] || die_usage "$1 requires a value"
      TARGET_ADDR="$2"
      shift 2
      ;;
    --target=*)
      TARGET_ADDR="${1#*=}"
      shift
      ;;
    --time-skipping-key)
      [ "$#" -ge 2 ] || die_usage "$1 requires a value"
      TIME_SKIPPING_KEY="$2"
      shift 2
      ;;
    --time-skipping-key=*)
      TIME_SKIPPING_KEY="${1#*=}"
      shift
      ;;
    --require-capability)
      [ "$#" -ge 2 ] || die_usage "$1 requires a value"
      REQUIRE_CAPABILITIES+=("$2")
      shift 2
      ;;
    --require-capability=*)
      REQUIRE_CAPABILITIES+=("${1#*=}")
      shift
      ;;
    --artifacts-dir)
      [ "$#" -ge 2 ] || die_usage "$1 requires a value"
      ARTIFACTS_DIR="$2"
      shift 2
      ;;
    --artifacts-dir=*)
      ARTIFACTS_DIR="${1#*=}"
      shift
      ;;
    --evidence-out)
      [ "$#" -ge 2 ] || die_usage "$1 requires a value"
      EVIDENCE_OUT="$2"
      shift 2
      ;;
    --evidence-out=*)
      EVIDENCE_OUT="${1#*=}"
      shift
      ;;
    --check)
      CHECK_ONLY=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --unit-only)
      UNIT_ONLY=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die_usage "unknown option: $1 (run with --help for usage)"
      ;;
  esac
done

case "${TIME_SKIPPING_KEY}" in
  auto|frontend.WorkflowTimeSkippingEnabled|system.workflowTimeSkippingEnabled)
    ;;
  *)
    die_usage "invalid --time-skipping-key: ${TIME_SKIPPING_KEY}"
    ;;
esac

resolve_blood() {
  if [ -n "${BLOOD_BIN:-}" ]; then
    [ -x "${BLOOD_BIN}" ] || die "BLOOD_BIN is not executable: ${BLOOD_BIN}"
    printf '%s\n' "${BLOOD_BIN}"
  elif command -v blood >/dev/null 2>&1; then
    command -v blood
  else
    die "blood compiler not found on PATH (set BLOOD_BIN to override)"
  fi
}

if [ "${UNIT_ONLY}" -eq 1 ]; then
  if [ "${DRY_RUN}" -eq 1 ]; then
    printf 'run-preview-server: dry-run unit-only\n'
    exit 0
  fi
  BLOOD_EXE="$(resolve_blood)"
  cd "${REPO_ROOT}"
  BLOOD_NO_VERDICT_CACHE=1 "${BLOOD_EXE}" test pkg/temporal.integration \
    --tag core-ffi --skip-tag live-server --skip-tag preview-server \
    -k preview_server --fail-fast
  BLOOD_NO_VERDICT_CACHE=1 "${BLOOD_EXE}" test pkg/temporal.integration \
    --tag property --skip-tag live-server --skip-tag preview-server \
    -k preview_server --fuzz 50
  exit 0
fi

[ -n "${CASE}" ] || die_usage "--case/--profile is required unless --unit-only is set"

EXPECTED_CLI=""
EXPECTED_SERVER=""
EXPECTED_API_GO=""
EXPECT_V2_DISABLED=0
USES_TIME_SKIPPING_FLAG=0
DYNAMIC_CONFIG_EXTRA=()
TEST_SELECTOR=""

case "${CASE}" in
  baseline-v2)
    EXPECTED_CLI="1.10.1"
    EXPECTED_SERVER="1.32.2"
    EXPECTED_API_GO="v1.63.5"
    USES_TIME_SKIPPING_FLAG=1
    TEST_SELECTOR="live preview server v2 probe"
    ;;
  baseline-v2-disabled)
    EXPECTED_CLI="1.10.1"
    EXPECTED_SERVER="1.32.2"
    EXPECTED_API_GO="v1.63.5"
    EXPECT_V2_DISABLED=1
    USES_TIME_SKIPPING_FLAG=0
    TEST_SELECTOR="live preview server v2 probe"
    ;;
  v2)
    EXPECTED_CLI="1.11.0"
    EXPECTED_SERVER="1.33.0"
    EXPECTED_API_GO="v1.64.3"
    USES_TIME_SKIPPING_FLAG=1
    TEST_SELECTOR="live preview server v2 probe"
    ;;
  standalone-nexus)
    EXPECTED_CLI="1.10.1"
    EXPECTED_SERVER="1.32.2"
    EXPECTED_API_GO="v1.63.5"
    USES_TIME_SKIPPING_FLAG=0
    DYNAMIC_CONFIG_EXTRA=("nexusoperation.enableStandalone=true")
    TEST_SELECTOR="live dev server standalone nexus sync, async token, failure, cancel, describe, and cleanup"
    ;;
  *)
    die_usage "unknown --case: ${CASE} (expected baseline-v2, baseline-v2-disabled, v2, or standalone-nexus)"
    ;;
esac

if [ -z "${CLI_PATH}" ]; then
  if command -v temporal >/dev/null 2>&1; then
    CLI_PATH="$(command -v temporal)"
  else
    die "Temporal CLI binary not specified (pass --cli-path or set TEMPORAL_PREVIEW_CLI_PATH)"
  fi
fi

[ -f "${CLI_PATH}" ] || die "Temporal CLI binary not found: ${CLI_PATH}"
[ -x "${CLI_PATH}" ] || die "Temporal CLI binary is not executable: ${CLI_PATH}"

CLI_ABS="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "${CLI_PATH}")"

compute_sha256() {
  local target="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${target}" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${target}" | awk '{print $1}'
  else
    die "neither sha256sum nor shasum is available"
  fi
}

CLI_SHA256="$(compute_sha256 "${CLI_ABS}")"

VERSION_RAW="$("${CLI_ABS}" --version 2>&1)" || die "failed to invoke '${CLI_ABS} --version'"

PARSED_VERSION="$(python3 - "${VERSION_RAW}" <<'PY'
import re, sys
text = sys.argv[1]
m = re.search(
    r"temporal\s+version\s+([0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?)"
    r"\s*\(\s*Server\s+([0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?)"
    r"(?:\s*,\s*UI\s+([0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?))?\s*\)",
    text,
)
if not m:
    sys.stderr.write("error: malformed temporal --version output\n")
    sys.exit(1)
cli_ver = m.group(1)
server_ver = m.group(2)
ui_ver = m.group(3) or ""
print(f"{cli_ver}\t{server_ver}\t{ui_ver}")
PY
)" || exit 1

IFS=$'\t' read -r CLI_VERSION SERVER_VERSION UI_VERSION <<< "${PARSED_VERSION}"

command -v go >/dev/null 2>&1 || die "'go' command is required for module metadata verification"
GO_MOD_RAW="$(go version -m "${CLI_ABS}" 2>&1)" || die "failed to inspect '${CLI_ABS}' with 'go version -m'"

PARSED_GO_MOD="$(python3 - "${GO_MOD_RAW}" "${SERVER_VERSION}" <<'PY'
import re, sys
text = sys.argv[1]
expected_server = sys.argv[2]

def find_dep(mod_name):
    m = re.search(rf"^\s*dep\s+{re.escape(mod_name)}\s+(\S+)", text, re.MULTILINE)
    return m.group(1) if m else ""

server_mod = find_dep("go.temporal.io/server")
api_go_mod = find_dep("go.temporal.io/api")
ui_mod = find_dep("github.com/temporalio/ui-server/v2")

if not server_mod:
    sys.stderr.write("error: go version -m output missing go.temporal.io/server dependency\n")
    sys.exit(1)
if not api_go_mod:
    sys.stderr.write("error: go version -m output missing go.temporal.io/api dependency\n")
    sys.exit(1)

norm_server_mod = server_mod[1:] if server_mod.startswith("v") else server_mod
if norm_server_mod != expected_server:
    sys.stderr.write(
        f"error: conflicting server version: --version reports {expected_server}, go version -m reports {server_mod}\n"
    )
    sys.exit(1)

print(f"{server_mod}\t{api_go_mod}\t{ui_mod}")
PY
)" || exit 1

IFS=$'\t' read -r SERVER_MOD API_GO_VERSION UI_MOD <<< "${PARSED_GO_MOD}"

if [ "${CLI_VERSION}" != "${EXPECTED_CLI}" ]; then
  die "case '${CASE}' requires CLI ${EXPECTED_CLI}, got ${CLI_VERSION}"
fi
if [ "${SERVER_VERSION}" != "${EXPECTED_SERVER}" ]; then
  die "case '${CASE}' requires Server ${EXPECTED_SERVER}, got ${SERVER_VERSION}"
fi
if [ "${API_GO_VERSION}" != "${EXPECTED_API_GO}" ]; then
  die "case '${CASE}' requires api-go ${EXPECTED_API_GO}, got ${API_GO_VERSION}"
fi

RESOLVED_TS_KEY=""
if [ "${USES_TIME_SKIPPING_FLAG}" -eq 1 ]; then
  if [ "${TIME_SKIPPING_KEY}" = "auto" ]; then
    RESOLVED_TS_KEY="$(python3 - "${SERVER_VERSION}" <<'PY'
import re, sys
ver = sys.argv[1]
m = re.match(r"^(\d+)\.(\d+)\.(\d+)", ver)
if not m:
    sys.exit(1)
major, minor, patch = int(m.group(1)), int(m.group(2)), int(m.group(3))
if (major, minor) >= (1, 33):
    print("system.workflowTimeSkippingEnabled")
else:
    print("frontend.WorkflowTimeSkippingEnabled")
PY
)" || die "could not determine time-skipping dynamic config key for server ${SERVER_VERSION}"
  else
    RESOLVED_TS_KEY="${TIME_SKIPPING_KEY}"
  fi
fi

DYNAMIC_CONFIG_PAIRS=()
if [ -n "${RESOLVED_TS_KEY}" ]; then
  DYNAMIC_CONFIG_PAIRS+=("${RESOLVED_TS_KEY}=true")
fi
for entry in ${DYNAMIC_CONFIG_EXTRA[@]+"${DYNAMIC_CONFIG_EXTRA[@]}"}; do
  DYNAMIC_CONFIG_PAIRS+=("${entry}")
done
DYNAMIC_CONFIG_CSV=""
if [ "${#DYNAMIC_CONFIG_PAIRS[@]}" -gt 0 ]; then
  DYNAMIC_CONFIG_CSV="$(IFS=,; printf '%s' "${DYNAMIC_CONFIG_PAIRS[*]}")"
fi

if [ -z "${ARTIFACTS_DIR}" ]; then
  ARTIFACTS_DIR="${REPO_ROOT}/.artifacts/preview-server/${CASE}"
fi
if [ -z "${EVIDENCE_OUT}" ]; then
  EVIDENCE_OUT="${ARTIFACTS_DIR}/evidence.json"
fi

if [ "${CHECK_ONLY}" -eq 1 ]; then
  printf 'run-preview-server: check ok case=%s cli=%s server=%s api_go=%s ui=%s ts_key=%s sha256=%s\n' \
    "${CASE}" "${CLI_VERSION}" "${SERVER_VERSION}" "${API_GO_VERSION}" "${UI_VERSION:-unknown}" \
    "${RESOLVED_TS_KEY:-none}" "${CLI_SHA256}"
  exit 0
fi

if [ "${DRY_RUN}" -eq 1 ]; then
  printf 'run-preview-server: dry-run case=%s cli=%s server=%s api_go=%s dynamic_config=%s test=%s evidence=%s\n' \
    "${CASE}" "${CLI_VERSION}" "${SERVER_VERSION}" "${API_GO_VERSION}" \
    "${DYNAMIC_CONFIG_CSV:-none}" "${TEST_SELECTOR}" "${EVIDENCE_OUT}"
  exit 0
fi

BLOOD_EXE="$(resolve_blood)"
mkdir -p "$(dirname "${EVIDENCE_OUT}")"
TMP_DIR="$(mktemp -d)"
RAW_EVIDENCE="${TMP_DIR}/probe-evidence.json"
BLOOD_LOG="${TMP_DIR}/blood-test.log"
CAP_EVIDENCE="${TMP_DIR}/cap-evidence.json"
CAP_LOG="${TMP_DIR}/cap-test.log"

START_EPOCH="$(date +%s)"

sanitize_output_stream() {
  python3 -c '
import os, re, sys
secrets = []
for key in ("TEMPORAL_API_KEY", "TEMPORAL_TLS_CLIENT_KEY", "TEMPORAL_TLS_KEY", "TEMPORAL_AUTH_TOKEN", "API_KEY"):
    val = os.environ.get(key, "")
    if val:
        secrets.append(val)
for line in sys.stdin:
    for s in secrets:
        line = line.replace(s, "[REDACTED]")
    line = re.sub(r"(?i)(authorization\s*[:=]\s*(?:bearer|basic)\s+)\S+", r"\1[REDACTED]", line)
    line = re.sub(r"(?i)(authorization|x-api-key)\s*[:=]\s*\S+", r"\1: [REDACTED]", line)
    line = re.sub(r"(?i)\b(bearer)\s+\S+", r"\1 [REDACTED]", line)
    sys.stdout.write(line)
'
}

verify_nonzero_tests() {
  local log_file="$1"
  local label="$2"
  python3 - "${log_file}" "${label}" <<'PY'
import re, sys
path, label = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8", errors="replace") as fh:
    text = fh.read()

# Match Blood test summary formats, e.g. "ok ... passed=1 ..." or "1 passed, 0 failed".
m_passed_eq = re.search(r"\bpassed=(\d+)\b", text)
m_passed = re.search(r"\b(\d+)\s+passed\b", text)
m_total = re.search(r"\b(\d+)\s+tests?\s+run\b", text)
m_running = re.search(r"\bRunning\s+(\d+)\s+tests?\b", text)

count = None
if m_passed_eq:
    count = int(m_passed_eq.group(1))
elif m_passed:
    count = int(m_passed.group(1))
elif m_total:
    count = int(m_total.group(1))
elif m_running:
    count = int(m_running.group(1))

if count is None or count == 0:
    sys.stderr.write(f"error: {label} ran 0 tests (or produced no test count summary)\n")
    sys.exit(1)
PY
}

cd "${REPO_ROOT}"

export BLOOD_NO_VERDICT_CACHE=1
export TEMPORAL_CLI_PATH="${CLI_ABS}"
export TEMPORAL_PREVIEW_CLI_PATH="${CLI_ABS}"
export TEMPORAL_PREVIEW_CASE="${CASE}"
export TEMPORAL_PREVIEW_EXPECTED_SERVER_VERSION="${EXPECTED_SERVER}"
export TEMPORAL_PREVIEW_TIME_SKIPPING_KEY="${RESOLVED_TS_KEY}"
export TEMPORAL_PREVIEW_DYNAMIC_CONFIG="${DYNAMIC_CONFIG_CSV}"
export TEMPORAL_PREVIEW_EXPECT_V2_DISABLED="${EXPECT_V2_DISABLED}"
export TEMPORAL_PREVIEW_EVIDENCE_PATH="${RAW_EVIDENCE}"
if [ -n "${TARGET_ADDR}" ]; then
  export TEMPORAL_PREVIEW_SERVER_TARGET="${TARGET_ADDR}"
else
  unset TEMPORAL_PREVIEW_SERVER_TARGET || true
fi

if [ "${CASE}" = "standalone-nexus" ]; then
  # 1. Run the existing standalone Nexus fixture unmodified.
  set +e
  "${BLOOD_EXE}" test pkg/temporal.integration \
    --tag live-server \
    -k "${TEST_SELECTOR}" \
    --fail-fast > "${BLOOD_LOG}" 2>&1
  BLOOD_RC=$?
  set -e
  sanitize_output_stream < "${BLOOD_LOG}"
  [ "${BLOOD_RC}" -eq 0 ] || die "standalone-nexus test failed with exit code ${BLOOD_RC}"
  verify_nonzero_tests "${BLOOD_LOG}" "standalone-nexus"

  # 2. Capture observed capabilities/metadata from the same pinned build.
  export TEMPORAL_PREVIEW_EVIDENCE_PATH="${CAP_EVIDENCE}"
  set +e
  "${BLOOD_EXE}" test pkg/temporal.integration \
    --tag preview-server \
    -k "live preview server capability and isolation probe" \
    --fail-fast > "${CAP_LOG}" 2>&1
  CAP_RC=$?
  set -e
  sanitize_output_stream < "${CAP_LOG}"
  [ "${CAP_RC}" -eq 0 ] || die "capability probe failed with exit code ${CAP_RC}"
  verify_nonzero_tests "${CAP_LOG}" "capability-probe"
  RAW_EVIDENCE="${CAP_EVIDENCE}"
else
  set +e
  "${BLOOD_EXE}" test pkg/temporal.integration \
    --tag preview-server \
    -k "${TEST_SELECTOR}" \
    --fail-fast > "${BLOOD_LOG}" 2>&1
  BLOOD_RC=$?
  set -e
  sanitize_output_stream < "${BLOOD_LOG}"
  [ "${BLOOD_RC}" -eq 0 ] || die "preview server test failed with exit code ${BLOOD_RC}"
  verify_nonzero_tests "${BLOOD_LOG}" "${CASE}"

  if [ "${CASE}" = "baseline-v2" ] || [ "${CASE}" = "v2" ]; then
    set +e
    "${BLOOD_EXE}" test pkg/temporal.integration \
      --tag preview-server \
      -k "time_skipping_v2 isolation" \
      --fail-fast > "${CAP_LOG}" 2>&1
    TS_RC=$?
    set -e
    sanitize_output_stream < "${CAP_LOG}"
    [ "${TS_RC}" -eq 0 ] || die "time_skipping_v2 enabled suite failed with exit code ${TS_RC}"
    verify_nonzero_tests "${CAP_LOG}" "${CASE}-time-skipping-v2"
  elif [ "${CASE}" = "baseline-v2-disabled" ]; then
    set +e
    "${BLOOD_EXE}" test pkg/temporal.integration \
      --tag preview-server \
      -k "time_skipping_v2 disabled" \
      --fail-fast > "${CAP_LOG}" 2>&1
    TS_RC=$?
    set -e
    sanitize_output_stream < "${CAP_LOG}"
    [ "${TS_RC}" -eq 0 ] || die "time_skipping_v2 disabled control failed with exit code ${TS_RC}"
    verify_nonzero_tests "${CAP_LOG}" "${CASE}-time-skipping-v2-disabled"
  fi
fi

END_EPOCH="$(date +%s)"
ELAPSED_SEC=$((END_EPOCH - START_EPOCH))

[ -f "${RAW_EVIDENCE}" ] || die "missing fresh probe evidence JSON at ${RAW_EVIDENCE}"

REQ_CAPS_CSV=""
if [ "${#REQUIRE_CAPABILITIES[@]}" -gt 0 ]; then
  REQ_CAPS_CSV="$(IFS=,; printf '%s' "${REQUIRE_CAPABILITIES[*]}")"
fi

python3 - "${RAW_EVIDENCE}" "${EVIDENCE_OUT}" "${CASE}" "${CLI_VERSION}" "${SERVER_VERSION}" \
  "${API_GO_VERSION}" "${UI_VERSION}" "${UI_MOD}" "${CLI_SHA256}" "${RESOLVED_TS_KEY}" \
  "${DYNAMIC_CONFIG_CSV}" "${ELAPSED_SEC}" "${START_EPOCH}" "${REQ_CAPS_CSV}" "${TEST_SELECTOR}" <<'PY'
import json, os, sys

(
    raw_path,
    out_path,
    case_name,
    cli_version,
    server_version,
    api_go_version,
    ui_version,
    ui_mod,
    cli_sha256,
    ts_key,
    dynamic_config_csv,
    elapsed_sec_str,
    start_epoch_str,
    req_caps_csv,
    test_selector,
) = sys.argv[1:]

start_epoch = int(start_epoch_str)
mtime = os.path.getmtime(raw_path)
if mtime + 2 < start_epoch:
    sys.stderr.write(f"error: stale evidence file {raw_path}\n")
    sys.exit(1)

with open(raw_path, "r", encoding="utf-8") as fh:
    try:
        raw = json.load(fh)
    except json.JSONDecodeError as exc:
        sys.stderr.write(f"error: malformed probe evidence JSON: {exc}\n")
        sys.exit(1)

if not isinstance(raw, dict):
    sys.stderr.write("error: probe evidence JSON must be an object\n")
    sys.exit(1)

if raw.get("case") and raw.get("case") != case_name:
    sys.stderr.write(f"error: evidence case mismatch: expected {case_name}, got {raw.get('case')}\n")
    sys.exit(1)

obs_server = raw.get("server_version", "")
if obs_server and obs_server != server_version:
    sys.stderr.write(
        f"error: evidence server_version mismatch: expected {server_version}, got {obs_server}\n"
    )
    sys.exit(1)

# Collect strictly allowlisted fields only (never pass through arbitrary keys/secrets).
raw_caps = raw.get("capabilities") if isinstance(raw.get("capabilities"), dict) else {}
allowed_caps = {}
for key in (
    "system_nexus",
    "standalone_nexus_operation",
    "standalone_nexus_operation_batch_operations",
    "standalone_nexus_operation_nexus_handler_callbacks",
    "automatic_activity_rescheduling",
    "v2_time_skipping",
):
    val = raw_caps.get(key)
    if isinstance(val, bool) or val is None:
        allowed_caps[key] = val

# Ensure standalone-nexus records positive test status separately from capability flag.
behavior_keys = (
    "status",
    "poll_outcome",
    "poll_outcome_code",
    "fast_forward_completed",
    "fast_forward_id_matched",
    "virtual_elapsed_ms",
    "wall_elapsed_ms",
    "error_status_code",
    "error_summary",
    "detail",
)
raw_behavior = raw.get("behavior") if isinstance(raw.get("behavior"), dict) else {}
allowed_behavior = {}
for key in behavior_keys:
    if key in raw_behavior:
        val = raw_behavior[key]
        if isinstance(val, (str, int, float, bool)) or val is None:
            allowed_behavior[key] = val

# Redact any accidental secret value from error_summary / detail.
secrets = [
    os.environ.get(k, "")
    for k in ("TEMPORAL_API_KEY", "TEMPORAL_TLS_CLIENT_KEY", "TEMPORAL_TLS_KEY", "TEMPORAL_AUTH_TOKEN", "API_KEY")
]
secrets = [s for s in secrets if s]
for field in ("error_summary", "detail"):
    if isinstance(allowed_behavior.get(field), str):
        text = allowed_behavior[field]
        for s in secrets:
            text = text.replace(s, "[REDACTED]")
        allowed_behavior[field] = text

dynamic_config = [entry for entry in dynamic_config_csv.split(",") if entry]

doc = {
    "schema_version": 1,
    "case": case_name,
    "test_selector": test_selector,
    "cli_version": cli_version,
    "server_version": server_version,
    "api_go_version": api_go_version,
    "ui_version": ui_version or ui_mod,
    "cli_sha256": cli_sha256,
    "time_skipping_key": ts_key,
    "dynamic_config": dynamic_config,
    "capabilities": allowed_caps,
    "behavior": allowed_behavior,
    "elapsed_seconds": int(elapsed_sec_str),
}

# Check required capability gates.
required = [c for c in req_caps_csv.split(",") if c]
missing = [c for c in required if allowed_caps.get(c) is not True]
if missing:
    sys.stderr.write(f"error: required capability gate(s) not satisfied: {', '.join(missing)}\n")
    sys.exit(1)

with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")

# Final sanity check: no secret values present anywhere in serialized evidence.
serialized = json.dumps(doc)
for s in secrets:
    if s in serialized:
        sys.stderr.write("error: secret value detected in evidence output; refusing to emit\n")
        os.remove(out_path)
        sys.exit(1)

print(f"run-preview-server: wrote sanitized evidence to {out_path}")
PY
