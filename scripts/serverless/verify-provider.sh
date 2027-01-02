#!/usr/bin/env bash
# Unified, safe-by-default provider deployment verification and cleanup CLI for
# AWS Lambda and Google Cloud Run Worker Pools (`temporal-sdk-blood`).
#
# Modes:
#   check      Validate Dockerfile, adapter --check script, and env var formats
#   dry-run    Run check + print exact Temporal CLI and provider commands (default)
#   local      Run check + live dev-server provider_lifecycle Blood test
#   cloud      Dual-gated live provider check with journaled idempotent cleanup
#
# Cloud mutations require BOTH `--allow-cloud-writes` AND `TEMPORAL_ALLOW_CLOUD_WRITES=1`.
set -euo pipefail

export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

PROVIDER=""
MODE="dry-run"
ALLOW_CLOUD_WRITES=0
CLEANUP_ONLY=0
EVIDENCE_DIR=""
EVIDENCE_DIR_CREATED=0
TIMEOUT_SEC=120
POLL_INTERVAL_SEC="${VERIFY_PROVIDER_POLL_INTERVAL_SEC:-2}"

FAILURE_CLASS=""
STATUS="pending"
EXIT_CODE=0
INTERRUPTED=0
RESIDUAL_RESOURCES=0
JOURNAL_FILE=""
LOG_FILE=""
WORKFLOW_ID=""
CLEANUP_RAN=0
IN_CLOUD_RUN=0

usage() {
  cat <<'EOF'
Usage: scripts/serverless/verify-provider.sh --provider <lambda|cloud-run> [OPTIONS]

Unified, safe-by-default verification and cleanup CLI for serverless Temporal
workers on AWS Lambda and Google Cloud Run Worker Pools.

Options:
  --provider <lambda|cloud-run>  Target provider adapter (required).
  --mode <check|dry-run|local|cloud>
                                 Verification mode (default: dry-run).
  --allow-cloud-writes           Explicit opt-in flag for cloud mutations
                                 (must ALSO set TEMPORAL_ALLOW_CLOUD_WRITES=1).
  --cleanup-only                 Run idempotent cleanup from an existing
                                 --evidence-dir journal and verify zero residuals.
  --evidence-dir <dir>           Directory for summary.json, journal.tsv, and logs.
  --timeout <sec>                Bounded readiness poll timeout in seconds (default: 120).
  -h, --help                     Show this help message.

Environment variables (cloud mode):
  TEMPORAL_ALLOW_CLOUD_WRITES    Must be set to 1 alongside --allow-cloud-writes.
  TEMPORAL_NAMESPACE             Temporal namespace (default: default).
  TEMPORAL_DEPLOYMENT_NAME       Worker Deployment name.
  TEMPORAL_BUILD_ID              Worker Deployment Build ID.
  TEMPORAL_TASK_QUEUE            Dedicated versioned Task Queue.
  TEMPORAL_VERSIONING_BEHAVIOR   auto_upgrade (default) or pinned.
  TEMPORAL_WORKFLOW_TYPE         Workflow type executed during cloud smoke check.
  AWS_LAMBDA_FUNCTION_ARN        (lambda) Function ARN.
  AWS_LAMBDA_ASSUME_ROLE_ARN     (lambda) IAM role ARN for Temporal server.
  AWS_LAMBDA_ASSUME_ROLE_EXTERNAL_ID
                                 (lambda) ExternalId condition for role assumption.
  AWS_LAMBDA_SKIP_ROLE_AND_EXTERNAL_ID
                                 (lambda) Set to 1 to omit assume-role flags.
  AWS_REGION                     (lambda) AWS region.
  GCP_PROJECT                    (cloud-run) GCP project ID.
  GCP_REGION                     (cloud-run) Cloud Run region.
  GCP_WORKER_POOL                (cloud-run) Cloud Run Worker Pool name.
  GCP_SERVICE_ACCOUNT            (cloud-run) Service account email.
EOF
}

redact_stream() {
  awk '
    BEGIN {
      in_pem = 0
      n_secrets = 0
      split("TEMPORAL_API_KEY AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_ACCESS_KEY_ID GCP_ACCESS_TOKEN GOOGLE_OAUTH_ACCESS_TOKEN", env_names, " ")
      for (i in env_names) {
        val = ENVIRON[env_names[i]]
        if (length(val) > 0) {
          n_secrets++
          secrets[n_secrets] = val
        }
      }
    }
    function replace_literal(str, needle, repl,    pos, out) {
      if (length(needle) == 0) return str
      out = ""
      while ((pos = index(str, needle)) > 0) {
        out = out substr(str, 1, pos - 1) repl
        str = substr(str, pos + length(needle))
      }
      return out str
    }
    {
      line = $0
      if (in_pem) {
        if (line ~ /-----END[ A-Z0-9_-]*PRIVATE KEY-----/) {
          in_pem = 0
          print "[REDACTED PRIVATE KEY]"
        }
        next
      }
      if (line ~ /-----BEGIN[ A-Z0-9_-]*PRIVATE KEY-----/) {
        if (line ~ /-----END[ A-Z0-9_-]*PRIVATE KEY-----/) {
          gsub(/-----BEGIN[ A-Z0-9_-]*PRIVATE KEY-----.*-----END[ A-Z0-9_-]*PRIVATE KEY-----/, "[REDACTED PRIVATE KEY]", line)
          print line
        } else {
          in_pem = 1
        }
        next
      }
      for (i = 1; i <= n_secrets; i++) {
        line = replace_literal(line, secrets[i], "[REDACTED]")
      }
      # Authorization: Bearer <token>
      gsub(/[Aa]uthorization:[[:space:]]+[Bb]earer[[:space:]]+[^[:space:]"\x27,;]+/, "Authorization: Bearer [REDACTED]", line)
      # Inline KEY=VALUE secrets
      gsub(/TEMPORAL_API_KEY=[^[:space:]"\x27,;]+/, "TEMPORAL_API_KEY=[REDACTED]", line)
      gsub(/AWS_SECRET_ACCESS_KEY=[^[:space:]"\x27,;]+/, "AWS_SECRET_ACCESS_KEY=[REDACTED]", line)
      gsub(/AWS_SESSION_TOKEN=[^[:space:]"\x27,;]+/, "AWS_SESSION_TOKEN=[REDACTED]", line)
      gsub(/AWS_ACCESS_KEY_ID=[^[:space:]"\x27,;]+/, "AWS_ACCESS_KEY_ID=[REDACTED]", line)
      gsub(/GCP_ACCESS_TOKEN=[^[:space:]"\x27,;]+/, "GCP_ACCESS_TOKEN=[REDACTED]", line)
      # JSON key/value secrets
      gsub(/"(api_key|apiKey|aws_secret_access_key|aws_session_token|access_token|secret|password|private_key)"[[:space:]]*:[[:space:]]*"[^"]*"/, "\"\\1\": \"[REDACTED]\"", line)
      print line
    }
  '
}

log_line() {
  local line
  line="$(printf '%s\n' "$*" | redact_stream)"
  printf '%s\n' "${line}"
  if [ -n "${LOG_FILE}" ]; then
    printf '%s\n' "${line}" >> "${LOG_FILE}"
  fi
}

err_line() {
  local line
  line="$(printf '%s\n' "$*" | redact_stream)"
  printf '%s\n' "${line}" >&2
  if [ -n "${LOG_FILE}" ]; then
    printf '%s\n' "${line}" >> "${LOG_FILE}"
  fi
}

json_escape() {
  awk 'BEGIN {
    s = ARGV[1]
    gsub(/\\/, "\\\\", s)
    gsub(/"/, "\\\"", s)
    gsub(/\r/, "\\r", s)
    gsub(/\n/, "\\n", s)
    gsub(/\t/, "\\t", s)
    printf "%s", s
  }' "$1"
}

classify_failure() {
  local text
  text="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "${text}" in
    *"interrupted_cleanup"*|*"received sigint"*|*"received sigterm"*|*"cleanup failed"*|*"residual resource"*)
      printf 'interrupted_cleanup'
      ;;
    *"wrong_deployment"*|*"wrong deployment"*|*"deployment mismatch"*|*"deployment_name mismatch"*|*"build_id mismatch"*|*"unexpected deployment"*|*"unexpected build"*)
      printf 'wrong_deployment'
      ;;
    *"bad_role"*|*"accessdenied"*|*"access denied"*|*"permissiondenied"*|*"permission denied"*|*"assumerole"*|*"assume role"*|*"unauthorized"*|*"forbidden"*|*"invalid identity"*|*"iam"*)
      printf 'bad_role'
      ;;
    *"quota_denied"*|*"quota"*|*"resourceexhausted"*|*"resource_exhausted"*|*"throttl"*|*"limitexceeded"*|*"limit exceeded"*|*"too many requests"*|*"rate limit"*)
      printf 'quota_denied'
      ;;
    *"scaling_timeout"*|*"scaling timeout"*|*"timed out"*|*"deadlineexceeded"*|*"deadline exceeded"*|*"no active pollers"*|*"not ready"*)
      printf 'scaling_timeout'
      ;;
    *)
      printf 'preflight_error'
      ;;
  esac
}

ensure_evidence_dir() {
  if [ -z "${EVIDENCE_DIR}" ]; then
    EVIDENCE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/temporal-verify-provider.XXXXXX")"
    EVIDENCE_DIR_CREATED=1
  else
    mkdir -p "${EVIDENCE_DIR}"
  fi
  JOURNAL_FILE="${EVIDENCE_DIR}/journal.tsv"
  LOG_FILE="${EVIDENCE_DIR}/verify-provider.log"
  : >> "${LOG_FILE}"
}

write_summary() {
  if [ -z "${EVIDENCE_DIR}" ]; then
    return 0
  fi
  mkdir -p "${EVIDENCE_DIR}"
  local ts
  ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  local interrupted_json="false"
  if [ "${INTERRUPTED}" -eq 1 ]; then
    interrupted_json="true"
  fi
  local summary_path="${EVIDENCE_DIR}/summary.json"
  local tmp_summary="${summary_path}.tmp.$$"
  cat > "${tmp_summary}" <<EOF
{
  "schema_version": 1,
  "provider": "$(json_escape "${PROVIDER}")",
  "mode": "$(json_escape "${MODE}")",
  "status": "$(json_escape "${STATUS}")",
  "failure_class": "$(json_escape "${FAILURE_CLASS}")",
  "exit_code": ${EXIT_CODE},
  "interrupted": ${interrupted_json},
  "residual_resources": ${RESIDUAL_RESOURCES},
  "namespace": "$(json_escape "${TEMPORAL_NAMESPACE:-default}")",
  "deployment_name": "$(json_escape "${TEMPORAL_DEPLOYMENT_NAME:-}")",
  "build_id": "$(json_escape "${TEMPORAL_BUILD_ID:-}")",
  "task_queue": "$(json_escape "${TEMPORAL_TASK_QUEUE:-}")",
  "workflow_id": "$(json_escape "${WORKFLOW_ID}")",
  "evidence_dir": "$(json_escape "${EVIDENCE_DIR}")",
  "journal_file": "$(json_escape "${JOURNAL_FILE}")",
  "log_file": "$(json_escape "${LOG_FILE}")",
  "timestamp": "$(json_escape "${ts}")"
}
EOF
  redact_stream < "${tmp_summary}" > "${summary_path}"
  rm -f "${tmp_summary}"
}

fail_with() {
  local class="$1"
  local msg="$2"
  local code="${3:-1}"
  if [ -z "${FAILURE_CLASS}" ]; then
    FAILURE_CLASS="${class}"
  fi
  STATUS="failed"
  EXIT_CODE="${code}"
  err_line "error [${FAILURE_CLASS}]: ${msg}"
  exit "${code}"
}

is_non_blank_safe() {
  local val="$1"
  [ -n "${val}" ] || return 1
  case "${val}" in
    *[[:space:]]*|*[[:cntrl:]]*) return 1 ;;
  esac
  return 0
}

is_positive_int() {
  case "$1" in
    ''|*[!0-9]*|0) return 1 ;;
    *) return 0 ;;
  esac
}

is_nonneg_int() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --provider)
        [ "$#" -ge 2 ] || { printf 'error: --provider requires a value\n' >&2; exit 2; }
        PROVIDER="$2"
        shift 2
        ;;
      --provider=*)
        PROVIDER="${1#--provider=}"
        shift
        ;;
      --mode)
        [ "$#" -ge 2 ] || { printf 'error: --mode requires a value\n' >&2; exit 2; }
        MODE="$2"
        shift 2
        ;;
      --mode=*)
        MODE="${1#--mode=}"
        shift
        ;;
      --allow-cloud-writes)
        ALLOW_CLOUD_WRITES=1
        shift
        ;;
      --cleanup-only)
        CLEANUP_ONLY=1
        shift
        ;;
      --evidence-dir)
        [ "$#" -ge 2 ] || { printf 'error: --evidence-dir requires a path\n' >&2; exit 2; }
        EVIDENCE_DIR="$2"
        shift 2
        ;;
      --evidence-dir=*)
        EVIDENCE_DIR="${1#--evidence-dir=}"
        shift
        ;;
      --timeout)
        [ "$#" -ge 2 ] || { printf 'error: --timeout requires seconds\n' >&2; exit 2; }
        TIMEOUT_SEC="$2"
        shift 2
        ;;
      --timeout=*)
        TIMEOUT_SEC="${1#--timeout=}"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        printf 'error: unknown argument: %s\n' "$1" >&2
        usage >&2
        exit 2
        ;;
    esac
  done

  case "${PROVIDER}" in
    lambda|cloud-run) ;;
    '')
      printf 'error: --provider <lambda|cloud-run> is required\n' >&2
      usage >&2
      exit 2
      ;;
    *)
      printf 'error: invalid --provider: %s (expected lambda or cloud-run)\n' "${PROVIDER}" >&2
      exit 2
      ;;
  esac

  case "${MODE}" in
    check|dry-run|local|cloud) ;;
    *)
      printf 'error: invalid --mode: %s (expected check, dry-run, local, or cloud)\n' "${MODE}" >&2
      exit 2
      ;;
  esac

  if ! is_positive_int "${TIMEOUT_SEC}"; then
    printf 'error: --timeout must be a positive integer (got %s)\n' "${TIMEOUT_SEC}" >&2
    exit 2
  fi

  if ! is_nonneg_int "${POLL_INTERVAL_SEC}"; then
    printf 'error: VERIFY_PROVIDER_POLL_INTERVAL_SEC must be a non-negative integer\n' >&2
    exit 2
  fi
}

check_no_secrets_in_dockerfile() {
  local dockerfile="$1"
  if grep -En '^[[:space:]]*(ENV|ARG)[[:space:]]+(TEMPORAL_API_KEY|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN|AWS_ACCESS_KEY_ID|GCP_ACCESS_TOKEN|GOOGLE_APPLICATION_CREDENTIALS|PRIVATE_KEY)' "${dockerfile}" >/dev/null 2>&1; then
    fail_with "preflight_error" "Dockerfile ${dockerfile} must not declare secret ENV/ARG keys" 1
  fi
}

validate_env_formats() {
  if [ -n "${TEMPORAL_VERSIONING_BEHAVIOR:-}" ]; then
    case "${TEMPORAL_VERSIONING_BEHAVIOR}" in
      auto_upgrade|pinned) ;;
      *)
        fail_with "preflight_error" "TEMPORAL_VERSIONING_BEHAVIOR must be auto_upgrade or pinned (got ${TEMPORAL_VERSIONING_BEHAVIOR})" 1
        ;;
    esac
  fi

  local var val
  for var in TEMPORAL_NAMESPACE TEMPORAL_DEPLOYMENT_NAME TEMPORAL_BUILD_ID TEMPORAL_TASK_QUEUE; do
    eval "val=\${${var}:-}"
    if [ -n "${val}" ] && ! is_non_blank_safe "${val}"; then
      fail_with "preflight_error" "${var} contains whitespace or control characters" 1
    fi
  done

  if [ "${PROVIDER}" = "lambda" ]; then
    if [ -n "${AWS_LAMBDA_FUNCTION_ARN:-}" ]; then
      case "${AWS_LAMBDA_FUNCTION_ARN}" in
        arn:aws*:lambda:*) ;;
        *)
          fail_with "preflight_error" "AWS_LAMBDA_FUNCTION_ARN must match arn:aws*:lambda:* format" 1
          ;;
      esac
    fi
    if [ -n "${AWS_LAMBDA_ASSUME_ROLE_ARN:-}" ]; then
      case "${AWS_LAMBDA_ASSUME_ROLE_ARN}" in
        arn:aws*:iam::*:role/*) ;;
        *)
          fail_with "preflight_error" "AWS_LAMBDA_ASSUME_ROLE_ARN must match arn:aws*:iam::*:role/* format" 1
          ;;
      esac
    fi
    if [ -n "${AWS_REGION:-}" ] && ! is_non_blank_safe "${AWS_REGION}"; then
      fail_with "preflight_error" "AWS_REGION contains whitespace or control characters" 1
    fi
  else
    for var in GCP_PROJECT GCP_REGION GCP_WORKER_POOL GCP_SERVICE_ACCOUNT; do
      eval "val=\${${var}:-}"
      if [ -n "${val}" ] && ! is_non_blank_safe "${val}"; then
        fail_with "preflight_error" "${var} contains whitespace or control characters" 1
      fi
    done
    if [ -n "${GCP_SERVICE_ACCOUNT:-}" ]; then
      case "${GCP_SERVICE_ACCOUNT}" in
        *@*.iam.gserviceaccount.com) ;;
        *)
          fail_with "preflight_error" "GCP_SERVICE_ACCOUNT must end with .iam.gserviceaccount.com" 1
          ;;
      esac
    fi
  fi
}

run_check() {
  local dockerfile="${SCRIPT_DIR}/Dockerfile.${PROVIDER}"
  [ -f "${dockerfile}" ] || fail_with "preflight_error" "missing ${dockerfile}" 1

  local from_count
  from_count="$(grep -Ec '^[[:space:]]*FROM[[:space:]].+[[:space:]]AS[[:space:]]+' "${dockerfile}" || true)"
  [ "${from_count}" -ge 2 ] || fail_with "preflight_error" "${dockerfile} must be a multi-stage Dockerfile (found ${from_count} named stages)" 1

  check_no_secrets_in_dockerfile "${dockerfile}"
  grep -q '0\.0\.30' "${dockerfile}" || fail_with "preflight_error" "${dockerfile} must pin Blood 0.0.30" 1
  grep -q 'v0\.1\.0-core\.1' "${dockerfile}" || fail_with "preflight_error" "${dockerfile} must pin v0.1.0-core.1 Core archive" 1

  if [ "${PROVIDER}" = "lambda" ]; then
    grep -q 'public\.ecr\.aws/lambda/provided:al2023' "${dockerfile}" \
      || fail_with "preflight_error" "${dockerfile} must target public.ecr.aws/lambda/provided:al2023" 1
    grep -q 'LAMBDA_RUNTIME_DIR' "${dockerfile}" \
      || fail_with "preflight_error" "${dockerfile} must install bootstrap under LAMBDA_RUNTIME_DIR" 1
    grep -q 'chmod.*755' "${dockerfile}" \
      || fail_with "preflight_error" "${dockerfile} must chmod 755 bootstrap" 1

    local adapter_out
    if ! adapter_out="$(bash "${SCRIPT_DIR}/lambda-bootstrap.sh" --check 2>&1)"; then
      fail_with "preflight_error" "lambda-bootstrap.sh --check failed: ${adapter_out}" 1
    fi
    log_line "${adapter_out}"
  else
    grep -q 'debian:bookworm-slim' "${dockerfile}" \
      || fail_with "preflight_error" "${dockerfile} must target debian:bookworm-slim" 1
    grep -q 'ca-certificates' "${dockerfile}" \
      || fail_with "preflight_error" "${dockerfile} must install ca-certificates" 1
    grep -q 'cloud-run-entrypoint\.sh --build-only /out/cloud-run-worker' "${dockerfile}" \
      || fail_with "preflight_error" "${dockerfile} must build via cloud-run-entrypoint.sh --build-only /out/cloud-run-worker" 1
    grep -q 'ENTRYPOINT \["/usr/local/bin/cloud-run-entrypoint\.sh", "--run", "/usr/local/bin/cloud-run-worker"\]' "${dockerfile}" \
      || fail_with "preflight_error" "${dockerfile} must launch cloud-run-entrypoint.sh --run as PID 1" 1

    local adapter_out
    if ! adapter_out="$(bash "${SCRIPT_DIR}/cloud-run-entrypoint.sh" --check 2>&1)"; then
      fail_with "preflight_error" "cloud-run-entrypoint.sh --check failed: ${adapter_out}" 1
    fi
    log_line "${adapter_out}"
  fi

  validate_env_formats
  log_line "ok: verify-provider check passed (provider=${PROVIDER})"
}

run_dry_run() {
  run_check
  local ns="${TEMPORAL_NAMESPACE:-<TEMPORAL_NAMESPACE>}"
  local dep="${TEMPORAL_DEPLOYMENT_NAME:-<TEMPORAL_DEPLOYMENT_NAME>}"
  local build="${TEMPORAL_BUILD_ID:-<TEMPORAL_BUILD_ID>}"
  local tq="${TEMPORAL_TASK_QUEUE:-<TEMPORAL_TASK_QUEUE>}"
  local wf_type="${TEMPORAL_WORKFLOW_TYPE:-<TEMPORAL_WORKFLOW_TYPE>}"

  log_line "dry-run: planned build and verification commands (no mutations executed):"
  if [ "${PROVIDER}" = "lambda" ]; then
    local fn_arn="${AWS_LAMBDA_FUNCTION_ARN:-<AWS_LAMBDA_FUNCTION_ARN>}"
    local role_arn="${AWS_LAMBDA_ASSUME_ROLE_ARN:-<AWS_LAMBDA_ASSUME_ROLE_ARN>}"
    local ext_id="${AWS_LAMBDA_ASSUME_ROLE_EXTERNAL_ID:-<AWS_LAMBDA_ASSUME_ROLE_EXTERNAL_ID>}"
    local region="${AWS_REGION:-<AWS_REGION>}"

    log_line "  docker build -f scripts/serverless/Dockerfile.lambda -t temporal-blood-lambda:${build} ."
    log_line "  aws sts get-caller-identity --region ${region}"
    log_line "  aws lambda get-function --function-name ${fn_arn} --region ${region}"
    if [ "${AWS_LAMBDA_SKIP_ROLE_AND_EXTERNAL_ID:-0}" = "1" ]; then
      log_line "  temporal worker deployment create-version --namespace ${ns} --deployment-name ${dep} --build-id ${build} --aws-lambda-function-arn ${fn_arn} --aws-lambda-skip-role-and-external-id"
    else
      log_line "  temporal worker deployment create-version --namespace ${ns} --deployment-name ${dep} --build-id ${build} --aws-lambda-function-arn ${fn_arn} --aws-lambda-assume-role-arn ${role_arn} --aws-lambda-assume-role-external-id ${ext_id}"
    fi
  else
    local project="${GCP_PROJECT:-<GCP_PROJECT>}"
    local region="${GCP_REGION:-<GCP_REGION>}"
    local pool="${GCP_WORKER_POOL:-<GCP_WORKER_POOL>}"
    local sa="${GCP_SERVICE_ACCOUNT:-<GCP_SERVICE_ACCOUNT>}"

    log_line "  docker build -f scripts/serverless/Dockerfile.cloud-run -t temporal-blood-cloud-run:${build} ."
    log_line "  gcloud auth list --filter=status:ACTIVE --format=value(account)"
    log_line "  gcloud beta run worker-pools describe ${pool} --project ${project} --region ${region}"
    log_line "  temporal worker deployment create-version --namespace ${ns} --deployment-name ${dep} --build-id ${build} --gcp-cloud-run-project ${project} --gcp-cloud-run-region ${region} --gcp-cloud-run-worker-pool ${pool} --gcp-cloud-run-service-account ${sa} --gcp-cloud-run-min-instances 0 --gcp-cloud-run-max-instances 3 --gcp-cloud-run-initial-instances 1 --gcp-cloud-run-utilization-target 0.75 --gcp-cloud-run-scale-down-stabilization-duration 5m"
  fi
  log_line "  temporal worker deployment set-current-version --namespace ${ns} --deployment-name ${dep} --build-id ${build}"
  log_line "  temporal worker deployment describe-version --namespace ${ns} --deployment-name ${dep} --build-id ${build} --output json"
  log_line "  temporal workflow execute --namespace ${ns} --type ${wf_type} --task-queue ${tq} --workflow-id provider-smoke-${PROVIDER}-${build}"
  log_line "  temporal worker deployment delete-version --namespace ${ns} --deployment-name ${dep} --build-id ${build} --skip-drainage"
  if [ "${PROVIDER}" = "cloud-run" ]; then
    log_line "  gcloud beta run worker-pools delete ${GCP_WORKER_POOL:-<GCP_WORKER_POOL>} --project ${GCP_PROJECT:-<GCP_PROJECT>} --region ${GCP_REGION:-<GCP_REGION>} --quiet  # only when created by this run"
  fi
}

run_local() {
  ensure_evidence_dir
  run_check
  local temporal_cli="${TEMPORAL_CLI_PATH:-$(command -v temporal || true)}"
  [ -n "${temporal_cli}" ] || fail_with "preflight_error" "temporal CLI not found on PATH (set TEMPORAL_CLI_PATH)" 1
  command -v blood >/dev/null 2>&1 || fail_with "preflight_error" "blood compiler not found on PATH" 1

  local local_log="${EVIDENCE_DIR}/local-test.log"
  log_line "running local live dev-server verification (TEMPORAL_CLI_PATH=${temporal_cli})"
  set +e
  (
    cd "${REPO_ROOT}"
    TEMPORAL_CLI_PATH="${temporal_cli}" \
      blood test --tag live-server -k provider_lifecycle --fail-fast
  ) 2>&1 | redact_stream | tee "${local_log}"
  local rc="${PIPESTATUS[0]}"
  set -e
  if [ "${rc}" -ne 0 ]; then
    local out
    out="$(cat "${local_log}")"
    fail_with "$(classify_failure "${out}")" "local provider_lifecycle test failed (exit=${rc})" "${rc}"
  fi
  STATUS="passed"
  EXIT_CODE=0
  RESIDUAL_RESOURCES=0
  write_summary
  log_line "ok: local provider verification passed (summary=${EVIDENCE_DIR}/summary.json)"
}

require_cloud_dual_gate() {
  if [ "${ALLOW_CLOUD_WRITES}" -ne 1 ] || [ "${TEMPORAL_ALLOW_CLOUD_WRITES:-0}" != "1" ]; then
    fail_with "preflight_error" "refusing cloud writes: require BOTH --allow-cloud-writes AND TEMPORAL_ALLOW_CLOUD_WRITES=1" 3
  fi
}

require_cloud_env() {
  local var val
  for var in TEMPORAL_DEPLOYMENT_NAME TEMPORAL_BUILD_ID TEMPORAL_TASK_QUEUE; do
    eval "val=\${${var}:-}"
    is_non_blank_safe "${val}" || fail_with "preflight_error" "cloud mode requires valid ${var}" 2
  done
  TEMPORAL_NAMESPACE="${TEMPORAL_NAMESPACE:-default}"
  is_non_blank_safe "${TEMPORAL_NAMESPACE}" || fail_with "preflight_error" "cloud mode requires valid TEMPORAL_NAMESPACE" 2
  TEMPORAL_WORKFLOW_TYPE="${TEMPORAL_WORKFLOW_TYPE:-provider_smoke_workflow}"
  command -v temporal >/dev/null 2>&1 || fail_with "preflight_error" "temporal CLI not found on PATH" 1

  if [ "${PROVIDER}" = "lambda" ]; then
    for var in AWS_LAMBDA_FUNCTION_ARN AWS_REGION; do
      eval "val=\${${var}:-}"
      is_non_blank_safe "${val}" || fail_with "preflight_error" "lambda cloud mode requires ${var}" 2
    done
    if [ "${AWS_LAMBDA_SKIP_ROLE_AND_EXTERNAL_ID:-0}" != "1" ]; then
      for var in AWS_LAMBDA_ASSUME_ROLE_ARN AWS_LAMBDA_ASSUME_ROLE_EXTERNAL_ID; do
        eval "val=\${${var}:-}"
        is_non_blank_safe "${val}" || fail_with "preflight_error" "lambda cloud mode requires ${var} (or AWS_LAMBDA_SKIP_ROLE_AND_EXTERNAL_ID=1)" 2
      done
    fi
    command -v aws >/dev/null 2>&1 || fail_with "preflight_error" "aws CLI not found on PATH" 1
  else
    for var in GCP_PROJECT GCP_REGION GCP_WORKER_POOL GCP_SERVICE_ACCOUNT; do
      eval "val=\${${var}:-}"
      is_non_blank_safe "${val}" || fail_with "preflight_error" "cloud-run cloud mode requires ${var}" 2
    done
    command -v gcloud >/dev/null 2>&1 || fail_with "preflight_error" "gcloud CLI not found on PATH" 1
  fi
}

journal_record() {
  local kind="$1"
  local id="$2"
  local state="$3"
  printf '%s\t%s\t%s\n' "${kind}" "${id}" "${state}" >> "${JOURNAL_FILE}"
}

journal_has_deleted() {
  local kind="$1"
  local id="$2"
  [ -f "${JOURNAL_FILE}" ] || return 1
  awk -F'\t' -v k="${kind}" -v i="${id}" '$1 == k && $2 == i && $3 == "deleted" { found = 1 } END { exit found ? 0 : 1 }' "${JOURNAL_FILE}"
}

cleanup_journal() {
  if [ "${CLEANUP_RAN}" -eq 1 ]; then
    return 0
  fi
  CLEANUP_RAN=1
  RESIDUAL_RESOURCES=0

  if [ ! -f "${JOURNAL_FILE}" ]; then
    return 0
  fi

  local ns dep build kind id state cleanup_err=0
  local created_lines
  created_lines="$(awk -F'\t' '$3 == "created" { print $1 "\t" $2 }' "${JOURNAL_FILE}" | awk '!seen[$0]++')"
  if [ -z "${created_lines}" ]; then
    return 0
  fi

  while IFS=$'\t' read -r kind id; do
    [ -n "${kind}" ] || continue
    if journal_has_deleted "${kind}" "${id}"; then
      continue
    fi
    case "${kind}" in
      temporal_version)
        ns="$(printf '%s' "${id}" | cut -d'|' -f1)"
        dep="$(printf '%s' "${id}" | cut -d'|' -f2)"
        build="$(printf '%s' "${id}" | cut -d'|' -f3)"
        local unset_out del_out
        unset_out="$(temporal worker deployment set-current-version \
          --namespace "${ns}" \
          --deployment-name "${dep}" \
          --unversioned 2>&1 || true)"
        if [ -n "${unset_out}" ]; then
          log_line "cleanup unset-current: ${unset_out}"
        fi
        if del_out="$(temporal worker deployment delete-version \
          --namespace "${ns}" \
          --deployment-name "${dep}" \
          --build-id "${build}" \
          --skip-drainage 2>&1)"; then
          journal_record "${kind}" "${id}" "deleted"
          log_line "cleanup deleted temporal_version=${dep}/${build}"
        else
          err_line "cleanup failed for temporal_version=${dep}/${build}: ${del_out}"
          cleanup_err=1
          RESIDUAL_RESOURCES=$((RESIDUAL_RESOURCES + 1))
        fi
        # Verify zero residual version remains.
        if temporal worker deployment describe-version \
          --namespace "${ns}" \
          --deployment-name "${dep}" \
          --build-id "${build}" \
          --output json >/dev/null 2>&1; then
          err_line "residual resource detected: temporal_version=${dep}/${build} still exists after cleanup"
          cleanup_err=1
          RESIDUAL_RESOURCES=$((RESIDUAL_RESOURCES + 1))
        fi
        ;;
      cloud_run_pool)
        local project region pool del_pool_out
        project="$(printf '%s' "${id}" | cut -d'|' -f1)"
        region="$(printf '%s' "${id}" | cut -d'|' -f2)"
        pool="$(printf '%s' "${id}" | cut -d'|' -f3)"
        if del_pool_out="$(gcloud beta run worker-pools delete "${pool}" \
          --project "${project}" \
          --region "${region}" \
          --quiet 2>&1)"; then
          journal_record "${kind}" "${id}" "deleted"
          log_line "cleanup deleted cloud_run_pool=${pool}"
        else
          err_line "cleanup failed for cloud_run_pool=${pool}: ${del_pool_out}"
          cleanup_err=1
          RESIDUAL_RESOURCES=$((RESIDUAL_RESOURCES + 1))
        fi
        ;;
    esac
  done <<< "${created_lines}"

  if [ "${cleanup_err}" -ne 0 ] && [ -z "${FAILURE_CLASS}" ]; then
    FAILURE_CLASS="interrupted_cleanup"
  fi
}

on_cloud_exit() {
  local rc=$?
  if [ "${IN_CLOUD_RUN}" -eq 1 ]; then
    cleanup_journal
    if [ "${INTERRUPTED}" -eq 1 ]; then
      STATUS="failed"
      FAILURE_CLASS="interrupted_cleanup"
    elif [ "${RESIDUAL_RESOURCES}" -gt 0 ] && [ "${rc}" -eq 0 ]; then
      STATUS="failed"
      FAILURE_CLASS="interrupted_cleanup"
      rc=1
    fi
    EXIT_CODE="${rc}"
    write_summary
  fi
  exit "${rc}"
}

on_cloud_signal() {
  local sig="$1"
  local code="$2"
  INTERRUPTED=1
  FAILURE_CLASS="interrupted_cleanup"
  STATUS="failed"
  EXIT_CODE="${code}"
  err_line "received ${sig}; executing idempotent cleanup"
  cleanup_journal
  write_summary
  exit "${code}"
}

check_describe_version_output() {
  local output="$1"
  local expected_dep="$2"
  local expected_build="$3"
  local lower
  lower="$(printf '%s' "${output}" | tr '[:upper:]' '[:lower:]')"
  if printf '%s' "${lower}" | grep -Eq 'mismatch|wrong.?deployment'; then
    fail_with "wrong_deployment" "describe-version reported deployment mismatch: ${output}" 1
  fi
  local actual_dep actual_build
  if command -v jq >/dev/null 2>&1 && printf '%s' "${output}" | jq -e . >/dev/null 2>&1; then
    actual_dep="$(printf '%s' "${output}" | jq -r '.deploymentName // .deployment_name // .workerDeploymentVersionInfo.deploymentName // .versionInfo.deploymentName // ""')"
    actual_build="$(printf '%s' "${output}" | jq -r '.buildId // .build_id // .deploymentVersion.buildId // .workerDeploymentVersionInfo.deploymentVersion.buildId // .versionInfo.deploymentVersion.buildId // ""')"
    if [ -n "${actual_dep}" ] && [ "${actual_dep}" != "${expected_dep}" ]; then
      fail_with "wrong_deployment" "unexpected deployment_name '${actual_dep}' (expected '${expected_dep}')" 1
    fi
    if [ -n "${actual_build}" ] && [ "${actual_build}" != "${expected_build}" ]; then
      fail_with "wrong_deployment" "unexpected build_id '${actual_build}' (expected '${expected_build}')" 1
    fi
  fi
}

is_version_ready() {
  local output="$1"
  if command -v jq >/dev/null 2>&1 && printf '%s' "${output}" | jq -e . >/dev/null 2>&1; then
    local ready poller_count
    ready="$(printf '%s' "${output}" | jq -r '
      if has("ready") then (.ready | tostring)
      elif ((.taskQueueInfos // .task_queue_infos // .versionInfo.taskQueueInfos // []) | length) > 0 then "true"
      else "false"
      end
    ')"
    if [ "${ready}" = "true" ]; then
      return 0
    fi
    poller_count="$(printf '%s' "${output}" | jq -r '(.activePollers // .active_pollers // 0) | tostring')"
    if [ "${poller_count}" != "0" ] && [ "${poller_count}" != "null" ]; then
      return 0
    fi
    return 1
  fi
  printf '%s' "${output}" | grep -Eq '"ready"[[:space:]]*:[[:space:]]*true|"taskQueueInfos"[[:space:]]*:[[:space:]]*\[\{'
}

run_cloud_cmd() {
  local label="$1"
  shift
  local out rc
  set +e
  out="$("$@" 2>&1)"
  rc=$?
  set -e
  if [ -n "${out}" ]; then
    log_line "${label}: ${out}"
  fi
  if [ "${rc}" -ne 0 ]; then
    fail_with "$(classify_failure "${out}")" "${label} failed (exit=${rc}): ${out}" "${rc}"
  fi
  CLOUD_CMD_OUTPUT="${out}"
}

run_cleanup_only() {
  [ -n "${EVIDENCE_DIR}" ] || fail_with "preflight_error" "--cleanup-only requires --evidence-dir <dir>" 2
  if [ "${MODE}" = "cloud" ]; then
    require_cloud_dual_gate
  fi
  JOURNAL_FILE="${EVIDENCE_DIR}/journal.tsv"
  LOG_FILE="${EVIDENCE_DIR}/verify-provider.log"
  mkdir -p "${EVIDENCE_DIR}"
  : >> "${LOG_FILE}"
  [ -f "${JOURNAL_FILE}" ] || fail_with "preflight_error" "journal not found: ${JOURNAL_FILE}" 1
  cleanup_journal
  if [ "${RESIDUAL_RESOURCES}" -gt 0 ]; then
    FAILURE_CLASS="interrupted_cleanup"
    STATUS="failed"
    EXIT_CODE=1
  else
    STATUS="cleaned"
    EXIT_CODE=0
  fi
  write_summary
  [ "${EXIT_CODE}" -eq 0 ] || exit "${EXIT_CODE}"
  log_line "ok: cleanup-only completed with residual_resources=0"
}

run_cloud() {
  require_cloud_dual_gate
  require_cloud_env
  ensure_evidence_dir
  validate_env_formats

  IN_CLOUD_RUN=1
  trap on_cloud_exit EXIT
  trap 'on_cloud_signal SIGINT 130' INT
  trap 'on_cloud_signal SIGTERM 143' TERM

  local ns="${TEMPORAL_NAMESPACE}"
  local dep="${TEMPORAL_DEPLOYMENT_NAME}"
  local build="${TEMPORAL_BUILD_ID}"
  local tq="${TEMPORAL_TASK_QUEUE}"
  local wf_type="${TEMPORAL_WORKFLOW_TYPE}"
  WORKFLOW_ID="provider-smoke-${PROVIDER}-${build}-$(date -u '+%Y%m%d%H%M%S')"

  log_line "cloud verification started (provider=${PROVIDER} namespace=${ns} deployment=${dep} build_id=${build})"

  # 1. Provider identity check.
  if [ "${PROVIDER}" = "lambda" ]; then
    run_cloud_cmd "aws-identity" aws sts get-caller-identity --region "${AWS_REGION}"
    run_cloud_cmd "aws-lambda-get-function" aws lambda get-function --function-name "${AWS_LAMBDA_FUNCTION_ARN}" --region "${AWS_REGION}"
  else
    run_cloud_cmd "gcp-identity" gcloud auth list --filter=status:ACTIVE --format=value\(account\)
    run_cloud_cmd "gcp-worker-pool-describe" gcloud beta run worker-pools describe "${GCP_WORKER_POOL}" --project "${GCP_PROJECT}" --region "${GCP_REGION}"
  fi

  # 2. Register version in journal before/at creation so interruptions always clean up.
  local version_id="${ns}|${dep}|${build}"
  journal_record "temporal_version" "${version_id}" "created"
  if [ "${PROVIDER}" = "lambda" ]; then
    if [ "${AWS_LAMBDA_SKIP_ROLE_AND_EXTERNAL_ID:-0}" = "1" ]; then
      run_cloud_cmd "temporal-create-version" temporal worker deployment create-version \
        --namespace "${ns}" \
        --deployment-name "${dep}" \
        --build-id "${build}" \
        --aws-lambda-function-arn "${AWS_LAMBDA_FUNCTION_ARN}" \
        --aws-lambda-skip-role-and-external-id
    else
      run_cloud_cmd "temporal-create-version" temporal worker deployment create-version \
        --namespace "${ns}" \
        --deployment-name "${dep}" \
        --build-id "${build}" \
        --aws-lambda-function-arn "${AWS_LAMBDA_FUNCTION_ARN}" \
        --aws-lambda-assume-role-arn "${AWS_LAMBDA_ASSUME_ROLE_ARN}" \
        --aws-lambda-assume-role-external-id "${AWS_LAMBDA_ASSUME_ROLE_EXTERNAL_ID}"
    fi
  else
    run_cloud_cmd "temporal-create-version" temporal worker deployment create-version \
      --namespace "${ns}" \
      --deployment-name "${dep}" \
      --build-id "${build}" \
      --gcp-cloud-run-project "${GCP_PROJECT}" \
      --gcp-cloud-run-region "${GCP_REGION}" \
      --gcp-cloud-run-worker-pool "${GCP_WORKER_POOL}" \
      --gcp-cloud-run-service-account "${GCP_SERVICE_ACCOUNT}" \
      --gcp-cloud-run-min-instances 0 \
      --gcp-cloud-run-max-instances 3 \
      --gcp-cloud-run-initial-instances 1 \
      --gcp-cloud-run-utilization-target 0.75 \
      --gcp-cloud-run-scale-down-stabilization-duration 5m
  fi

  # 3. Route traffic to the new version.
  run_cloud_cmd "temporal-set-current-version" temporal worker deployment set-current-version \
    --namespace "${ns}" \
    --deployment-name "${dep}" \
    --build-id "${build}"

  # 4. Bounded readiness poll.
  local start_epoch now_epoch elapsed desc_out ready=0
  start_epoch="$(date +%s)"
  while true; do
    run_cloud_cmd "temporal-describe-version" temporal worker deployment describe-version \
      --namespace "${ns}" \
      --deployment-name "${dep}" \
      --build-id "${build}" \
      --output json
    desc_out="${CLOUD_CMD_OUTPUT}"
    check_describe_version_output "${desc_out}" "${dep}" "${build}"
    if is_version_ready "${desc_out}"; then
      ready=1
      break
    fi
    now_epoch="$(date +%s)"
    elapsed=$((now_epoch - start_epoch))
    if [ "${elapsed}" -ge "${TIMEOUT_SEC}" ]; then
      break
    fi
    if [ "${POLL_INTERVAL_SEC}" -gt 0 ]; then
      sleep "${POLL_INTERVAL_SEC}"
    fi
  done

  if [ "${ready}" -ne 1 ]; then
    fail_with "scaling_timeout" "deployment version ${dep}/${build} did not report ready within ${TIMEOUT_SEC}s" 1
  fi

  # 5. Execute smoke workflow.
  run_cloud_cmd "temporal-workflow-execute" temporal workflow execute \
    --namespace "${ns}" \
    --type "${wf_type}" \
    --task-queue "${tq}" \
    --workflow-id "${WORKFLOW_ID}" \
    --output json

  # 6. Cleanup and verify zero residuals before completing.
  cleanup_journal
  if [ "${RESIDUAL_RESOURCES}" -gt 0 ]; then
    fail_with "interrupted_cleanup" "cleanup left ${RESIDUAL_RESOURCES} residual resource(s)" 1
  fi

  STATUS="passed"
  EXIT_CODE=0
  FAILURE_CLASS=""
  write_summary
  IN_CLOUD_RUN=0
  log_line "ok: cloud verification passed with residual_resources=0 (summary=${EVIDENCE_DIR}/summary.json)"
}

parse_args "$@"

if [ "${CLEANUP_ONLY}" -eq 1 ]; then
  run_cleanup_only
  exit 0
fi

case "${MODE}" in
  check)
    [ -z "${EVIDENCE_DIR}" ] || ensure_evidence_dir
    run_check
    STATUS="passed"
    EXIT_CODE=0
    write_summary
    ;;
  dry-run)
    [ -z "${EVIDENCE_DIR}" ] || ensure_evidence_dir
    run_dry_run
    STATUS="passed"
    EXIT_CODE=0
    write_summary
    ;;
  local)
    run_local
    ;;
  cloud)
    run_cloud
    ;;
esac
