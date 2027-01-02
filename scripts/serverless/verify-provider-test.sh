#!/usr/bin/env bash
# Hermetic offline test suite for scripts/serverless/verify-provider.sh.
# Uses fake temporal/aws/gcloud/blood/docker shims in a temporary PATH —
# zero network access, zero cloud credentials, zero mutations.
set -euo pipefail

export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERIFY_SCRIPT="${SCRIPT_DIR}/verify-provider.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/verify-provider-test.XXXXXX")"
SHIM_DIR="${TEST_ROOT}/bin"
mkdir -p "${SHIM_DIR}"

cleanup() {
  rm -rf "${TEST_ROOT}"
}
trap cleanup EXIT

pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1" >&2; exit 1; }

assert_json_field() {
  local file="$1"
  local field="$2"
  local expected="$3"
  local actual
  actual="$(jq -r ".${field}" "${file}")"
  if [ "${actual}" != "${expected}" ]; then
    fail "expected ${file} .${field} == '${expected}', got '${actual}'"
  fi
}

assert_not_contains() {
  local file="$1"
  local needle="$2"
  if grep -Fq "${needle}" "${file}"; then
    fail "file ${file} leaked secret marker '${needle}'"
  fi
}

# Build fake CLI shims driven by FAKE_* env vars.
cat > "${SHIM_DIR}/temporal" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="${FAKE_STATE_DIR:-/tmp}"
printf 'temporal %s\n' "$*" >> "${STATE_DIR}/calls.log"
cmd="${1:-} ${2:-} ${3:-}"

case "${cmd}" in
  "worker deployment create-version")
    if [ "${FAKE_TEMPORAL_CREATE_ERR:-}" != "" ]; then
      printf '%s\n' "${FAKE_TEMPORAL_CREATE_ERR}" >&2
      exit 1
    fi
    touch "${STATE_DIR}/version_exists"
    printf '{"status":"created"}\n'
    ;;
  "worker deployment set-current-version")
    if [ "${FAKE_TEMPORAL_SET_ERR:-}" != "" ]; then
      printf '%s\n' "${FAKE_TEMPORAL_SET_ERR}" >&2
      exit 1
    fi
    printf '{"status":"updated"}\n'
    ;;
  "worker deployment describe-version")
    if [ "${FAKE_TEMPORAL_DESCRIBE_ERR:-}" != "" ]; then
      printf '%s\n' "${FAKE_TEMPORAL_DESCRIBE_ERR}" >&2
      exit 1
    fi
    if [ ! -f "${STATE_DIR}/version_exists" ]; then
      printf 'NotFound: worker deployment version not found\n' >&2
      exit 1
    fi
    if [ "${FAKE_SLEEP_IN_DESCRIBE:-0}" = "1" ] && [ ! -f "${STATE_DIR}/in_describe" ]; then
      touch "${STATE_DIR}/in_describe"
      sleep 1
      exit 0
    fi
    if [ "${FAKE_WRONG_DEPLOYMENT:-0}" = "1" ]; then
      printf '{"deploymentName":"wrong-dep","buildId":"wrong-build","ready":true,"taskQueueInfos":[{"name":"tq"}]}\n'
      exit 0
    fi
    if [ "${FAKE_SCALING_TIMEOUT:-0}" = "1" ]; then
      printf '{"deploymentName":"%s","buildId":"%s","ready":false,"taskQueueInfos":[]}\n' \
        "${TEMPORAL_DEPLOYMENT_NAME:-dep}" "${TEMPORAL_BUILD_ID:-b1}"
      exit 0
    fi
    printf '{"deploymentName":"%s","buildId":"%s","ready":true,"taskQueueInfos":[{"name":"%s"}]}\n' \
      "${TEMPORAL_DEPLOYMENT_NAME:-dep}" "${TEMPORAL_BUILD_ID:-b1}" "${TEMPORAL_TASK_QUEUE:-tq}"
    ;;
  "worker deployment delete-version")
    rm -f "${STATE_DIR}/version_exists"
    printf '{"status":"deleted"}\n'
    ;;
  "workflow execute"*)
    printf '{"workflowId":"smoke-1","result":"ok"}\n'
    ;;
  *)
    printf 'unexpected fake temporal call: %s\n' "$*" >&2
    exit 1
    ;;
esac
EOF

cat > "${SHIM_DIR}/aws" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="${FAKE_STATE_DIR:-/tmp}"
printf 'aws %s\n' "$*" >> "${STATE_DIR}/calls.log"
if [ "${FAKE_AWS_ERR:-}" != "" ]; then
  printf '%s\n' "${FAKE_AWS_ERR}" >&2
  exit 1
fi
printf '{"Account":"123456789012","Arn":"arn:aws:iam::123456789012:role/temporal-test"}\n'
EOF

cat > "${SHIM_DIR}/gcloud" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
STATE_DIR="${FAKE_STATE_DIR:-/tmp}"
printf 'gcloud %s\n' "$*" >> "${STATE_DIR}/calls.log"
if [ "${FAKE_GCLOUD_ERR:-}" != "" ]; then
  printf '%s\n' "${FAKE_GCLOUD_ERR}" >&2
  exit 1
fi
printf 'worker-sa@test-proj.iam.gserviceaccount.com\n'
EOF

cat > "${SHIM_DIR}/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'fake-docker %s\n' "$*"
EOF

chmod +x "${SHIM_DIR}/temporal" "${SHIM_DIR}/aws" "${SHIM_DIR}/gcloud" "${SHIM_DIR}/docker"

export PATH="${SHIM_DIR}:${PATH}"

printf '==> Testing scripts/serverless/verify-provider.sh...\n'

# 1. --help and invalid flags
bash "${VERIFY_SCRIPT}" --help >/dev/null
pass "--help exits 0"

if bash "${VERIFY_SCRIPT}" --provider invalid --mode check >/dev/null 2>&1; then
  fail "invalid --provider should fail"
fi
pass "invalid --provider rejected"

if bash "${VERIFY_SCRIPT}" --provider lambda --mode bogus >/dev/null 2>&1; then
  fail "invalid --mode should fail"
fi
pass "invalid --mode rejected"

if bash "${VERIFY_SCRIPT}" --mode dry-run >/dev/null 2>&1; then
  fail "missing --provider should fail"
fi
pass "missing --provider rejected"

if bash "${VERIFY_SCRIPT}" --provider lambda --mode check --bogus >/dev/null 2>&1; then
  fail "unknown flag should fail"
fi
pass "unknown flag rejected"

# 2. Check and dry-run for both providers
for provider in lambda cloud-run; do
  ev="${TEST_ROOT}/ev-${provider}-check"
  bash "${VERIFY_SCRIPT}" --provider "${provider}" --mode check --evidence-dir "${ev}" >/dev/null
  assert_json_field "${ev}/summary.json" "status" "passed"
  assert_json_field "${ev}/summary.json" "provider" "${provider}"
  assert_json_field "${ev}/summary.json" "mode" "check"
  pass "${provider} --mode check"

  ev_dry="${TEST_ROOT}/ev-${provider}-dry"
  dry_out="$(bash "${VERIFY_SCRIPT}" --provider "${provider}" --mode dry-run --evidence-dir "${ev_dry}")"
  printf '%s' "${dry_out}" | grep -q "temporal worker deployment create-version" \
    || fail "${provider} dry-run missing create-version"
  printf '%s' "${dry_out}" | grep -q "temporal worker deployment set-current-version" \
    || fail "${provider} dry-run missing set-current-version"
  printf '%s' "${dry_out}" | grep -q "temporal worker deployment describe-version" \
    || fail "${provider} dry-run missing describe-version"
  printf '%s' "${dry_out}" | grep -q "temporal worker deployment delete-version" \
    || fail "${provider} dry-run missing delete-version"
  assert_json_field "${ev_dry}/summary.json" "status" "passed"
  pass "${provider} --mode dry-run"
done

# 3. Dual-gate refusal for unauthorized --mode cloud
for provider in lambda cloud-run; do
  if env -u TEMPORAL_ALLOW_CLOUD_WRITES bash "${VERIFY_SCRIPT}" --provider "${provider}" --mode cloud >/dev/null 2>&1; then
    fail "${provider} cloud mode must refuse without flag and env"
  fi
  if env TEMPORAL_ALLOW_CLOUD_WRITES=1 bash "${VERIFY_SCRIPT}" --provider "${provider}" --mode cloud >/dev/null 2>&1; then
    fail "${provider} cloud mode must refuse without --allow-cloud-writes"
  fi
  if env -u TEMPORAL_ALLOW_CLOUD_WRITES bash "${VERIFY_SCRIPT}" --provider "${provider}" --mode cloud --allow-cloud-writes >/dev/null 2>&1; then
    fail "${provider} cloud mode must refuse without TEMPORAL_ALLOW_CLOUD_WRITES=1"
  fi
  pass "${provider} dual-gate refuses unauthorized --mode cloud"
done

# Helper to run cloud mode with standard valid provider env vars.
run_cloud_case() {
  local provider="$1"
  local case_name="$2"
  shift 2
  local state_dir="${TEST_ROOT}/state-${provider}-${case_name}"
  local ev_dir="${TEST_ROOT}/ev-${provider}-${case_name}"
  mkdir -p "${state_dir}" "${ev_dir}"

  if [ "${provider}" = "lambda" ]; then
    env \
      FAKE_STATE_DIR="${state_dir}" \
      VERIFY_PROVIDER_POLL_INTERVAL_SEC=0 \
      TEMPORAL_ALLOW_CLOUD_WRITES=1 \
      TEMPORAL_NAMESPACE=default \
      TEMPORAL_DEPLOYMENT_NAME=dep-lambda \
      TEMPORAL_BUILD_ID=b1 \
      TEMPORAL_TASK_QUEUE=tq-lambda \
      AWS_REGION=us-east-1 \
      AWS_LAMBDA_FUNCTION_ARN=arn:aws:lambda:us-east-1:123456789012:function:temporal-worker \
      AWS_LAMBDA_ASSUME_ROLE_ARN=arn:aws:iam::123456789012:role/temporal-invoke \
      AWS_LAMBDA_ASSUME_ROLE_EXTERNAL_ID=ext-123 \
      "$@" \
      bash "${VERIFY_SCRIPT}" --provider lambda --mode cloud --allow-cloud-writes --timeout 1 --evidence-dir "${ev_dir}"
  else
    env \
      FAKE_STATE_DIR="${state_dir}" \
      VERIFY_PROVIDER_POLL_INTERVAL_SEC=0 \
      TEMPORAL_ALLOW_CLOUD_WRITES=1 \
      TEMPORAL_NAMESPACE=default \
      TEMPORAL_DEPLOYMENT_NAME=dep-cr \
      TEMPORAL_BUILD_ID=r1 \
      TEMPORAL_TASK_QUEUE=tq-cr \
      GCP_PROJECT=test-proj \
      GCP_REGION=us-central1 \
      GCP_WORKER_POOL=test-pool \
      GCP_SERVICE_ACCOUNT=worker-sa@test-proj.iam.gserviceaccount.com \
      "$@" \
      bash "${VERIFY_SCRIPT}" --provider cloud-run --mode cloud --allow-cloud-writes --timeout 1 --evidence-dir "${ev_dir}"
  fi
}

# 4. Happy-path simulated --mode cloud + all 4 synchronous failure classes + secret redaction
for provider in lambda cloud-run; do
  ev_ok="${TEST_ROOT}/ev-${provider}-ok"
  run_cloud_case "${provider}" "ok" >/dev/null
  assert_json_field "${ev_ok}/summary.json" "status" "passed"
  assert_json_field "${ev_ok}/summary.json" "failure_class" ""
  assert_json_field "${ev_ok}/summary.json" "residual_resources" "0"
  pass "${provider} happy-path cloud mode (residual_resources=0)"

  ev_wrong="${TEST_ROOT}/ev-${provider}-wrong"
  if run_cloud_case "${provider}" "wrong" FAKE_WRONG_DEPLOYMENT=1 >/dev/null 2>&1; then
    fail "${provider} wrong_deployment should have failed"
  fi
  assert_json_field "${ev_wrong}/summary.json" "failure_class" "wrong_deployment"
  assert_json_field "${ev_wrong}/summary.json" "residual_resources" "0"
  pass "${provider} classifies wrong_deployment"

  ev_role="${TEST_ROOT}/ev-${provider}-role"
  if [ "${provider}" = "lambda" ]; then
    if run_cloud_case "${provider}" "role" FAKE_AWS_ERR="AccessDenied: cannot AssumeRole" >/dev/null 2>&1; then
      fail "${provider} bad_role should have failed"
    fi
  else
    if run_cloud_case "${provider}" "role" FAKE_GCLOUD_ERR="PERMISSION_DENIED: iam role denied" >/dev/null 2>&1; then
      fail "${provider} bad_role should have failed"
    fi
  fi
  assert_json_field "${ev_role}/summary.json" "failure_class" "bad_role"
  assert_json_field "${ev_role}/summary.json" "residual_resources" "0"
  pass "${provider} classifies bad_role"

  ev_quota="${TEST_ROOT}/ev-${provider}-quota"
  if run_cloud_case "${provider}" "quota" FAKE_TEMPORAL_CREATE_ERR="ResourceExhausted: quota exceeded" >/dev/null 2>&1; then
    fail "${provider} quota_denied should have failed"
  fi
  assert_json_field "${ev_quota}/summary.json" "failure_class" "quota_denied"
  assert_json_field "${ev_quota}/summary.json" "residual_resources" "0"
  pass "${provider} classifies quota_denied"

  ev_timeout="${TEST_ROOT}/ev-${provider}-timeout"
  if run_cloud_case "${provider}" "timeout" FAKE_SCALING_TIMEOUT=1 >/dev/null 2>&1; then
    fail "${provider} scaling_timeout should have failed"
  fi
  assert_json_field "${ev_timeout}/summary.json" "failure_class" "scaling_timeout"
  assert_json_field "${ev_timeout}/summary.json" "residual_resources" "0"
  pass "${provider} classifies scaling_timeout"

  # 5. Secret redaction verification (including multiline PEM private key)
  ev_secret="${TEST_ROOT}/ev-${provider}-secret"
  SECRET_API_KEY="tok-temporal-super-secret-xyz"
  SECRET_AWS="aws-secret-key-abc-999"
  SECRET_TOK="aws-session-tok-777"
  SECRET_PEM_BODY="MIIEvgIBADANBgkqhkiG9w0BAQEFAASCBKgw"
  if run_cloud_case "${provider}" "secret" \
    TEMPORAL_API_KEY="${SECRET_API_KEY}" \
    AWS_SECRET_ACCESS_KEY="${SECRET_AWS}" \
    AWS_SESSION_TOKEN="${SECRET_TOK}" \
    FAKE_TEMPORAL_CREATE_ERR="$(printf 'PermissionDenied key=%s secret=%s tok=%s Authorization: Bearer bearer-secret-value-42\n-----BEGIN PRIVATE KEY-----\n%s\n-----END PRIVATE KEY-----\n' "${SECRET_API_KEY}" "${SECRET_AWS}" "${SECRET_TOK}" "${SECRET_PEM_BODY}")" \
    >"${TEST_ROOT}/${provider}-secret.out" 2>&1; then
    fail "${provider} secret redaction case should have failed"
  fi
  for f in "${TEST_ROOT}/${provider}-secret.out" "${ev_secret}/verify-provider.log" "${ev_secret}/summary.json"; do
    assert_not_contains "${f}" "${SECRET_API_KEY}"
    assert_not_contains "${f}" "${SECRET_AWS}"
    assert_not_contains "${f}" "${SECRET_TOK}"
    assert_not_contains "${f}" "bearer-secret-value-42"
    assert_not_contains "${f}" "${SECRET_PEM_BODY}"
  done
  pass "${provider} redacts API keys, AWS secrets, session tokens, Bearer tokens, and private keys"

  # 6. Interrupted cleanup via SIGTERM and SIGINT traps.
  # Launch via python3 so SIGINT is not inherited as SIG_IGN (POSIX disables
  # SIGINT on background commands spawned by non-interactive shells).
  for sig in TERM INT; do
    state_int="${TEST_ROOT}/state-${provider}-interrupt-${sig}"
    ev_int="${TEST_ROOT}/ev-${provider}-interrupt-${sig}"
    mkdir -p "${state_int}" "${ev_int}"
    if [ "${provider}" = "lambda" ]; then
      python3 - "${VERIFY_SCRIPT}" "${ev_int}" "${state_int}" "${sig}" <<'PYEOF'
import os, signal, subprocess, sys, time
script, ev_dir, state_dir, sig_name = sys.argv[1:5]
env = dict(os.environ)
env.update({
    "FAKE_STATE_DIR": state_dir,
    "FAKE_SLEEP_IN_DESCRIBE": "1",
    "VERIFY_PROVIDER_POLL_INTERVAL_SEC": "0",
    "TEMPORAL_ALLOW_CLOUD_WRITES": "1",
    "TEMPORAL_NAMESPACE": "default",
    "TEMPORAL_DEPLOYMENT_NAME": "dep-lambda",
    "TEMPORAL_BUILD_ID": "b1",
    "TEMPORAL_TASK_QUEUE": "tq-lambda",
    "AWS_REGION": "us-east-1",
    "AWS_LAMBDA_FUNCTION_ARN": "arn:aws:lambda:us-east-1:123456789012:function:temporal-worker",
    "AWS_LAMBDA_ASSUME_ROLE_ARN": "arn:aws:iam::123456789012:role/temporal-invoke",
    "AWS_LAMBDA_ASSUME_ROLE_EXTERNAL_ID": "ext-123",
})
proc = subprocess.Popen(
    ["bash", script, "--provider", "lambda", "--mode", "cloud", "--allow-cloud-writes", "--timeout", "10", "--evidence-dir", ev_dir],
    env=env,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)
sentinel = os.path.join(state_dir, "in_describe")
for _ in range(100):
    if os.path.exists(sentinel):
        break
    time.sleep(0.02)
sig = signal.SIGTERM if sig_name == "TERM" else signal.SIGINT
proc.send_signal(sig)
rc = proc.wait(timeout=10)
sys.exit(0 if rc != 0 else 1)
PYEOF
    else
      python3 - "${VERIFY_SCRIPT}" "${ev_int}" "${state_int}" "${sig}" <<'PYEOF'
import os, signal, subprocess, sys, time
script, ev_dir, state_dir, sig_name = sys.argv[1:5]
env = dict(os.environ)
env.update({
    "FAKE_STATE_DIR": state_dir,
    "FAKE_SLEEP_IN_DESCRIBE": "1",
    "VERIFY_PROVIDER_POLL_INTERVAL_SEC": "0",
    "TEMPORAL_ALLOW_CLOUD_WRITES": "1",
    "TEMPORAL_NAMESPACE": "default",
    "TEMPORAL_DEPLOYMENT_NAME": "dep-cr",
    "TEMPORAL_BUILD_ID": "r1",
    "TEMPORAL_TASK_QUEUE": "tq-cr",
    "GCP_PROJECT": "test-proj",
    "GCP_REGION": "us-central1",
    "GCP_WORKER_POOL": "test-pool",
    "GCP_SERVICE_ACCOUNT": "worker-sa@test-proj.iam.gserviceaccount.com",
})
proc = subprocess.Popen(
    ["bash", script, "--provider", "cloud-run", "--mode", "cloud", "--allow-cloud-writes", "--timeout", "10", "--evidence-dir", ev_dir],
    env=env,
    stdout=subprocess.DEVNULL,
    stderr=subprocess.DEVNULL,
)
sentinel = os.path.join(state_dir, "in_describe")
for _ in range(100):
    if os.path.exists(sentinel):
        break
    time.sleep(0.02)
sig = signal.SIGTERM if sig_name == "TERM" else signal.SIGINT
proc.send_signal(sig)
rc = proc.wait(timeout=10)
sys.exit(0 if rc != 0 else 1)
PYEOF
    fi
    assert_json_field "${ev_int}/summary.json" "failure_class" "interrupted_cleanup"
    assert_json_field "${ev_int}/summary.json" "interrupted" "true"
    assert_json_field "${ev_int}/summary.json" "residual_resources" "0"
    pass "${provider} handles SIG${sig} with idempotent cleanup (interrupted_cleanup)"
  done

  # 7. Cleanup-only idempotency check
  ev_clean="${TEST_ROOT}/ev-${provider}-interrupt-TERM"
  bash "${VERIFY_SCRIPT}" --provider "${provider}" --cleanup-only --evidence-dir "${ev_clean}" >/dev/null
  assert_json_field "${ev_clean}/summary.json" "status" "cleaned"
  assert_json_field "${ev_clean}/summary.json" "residual_resources" "0"
  pass "${provider} --cleanup-only is idempotent"
done

printf 'verify-provider-test: ALL PASSED\n'
