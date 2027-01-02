#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="${SCRIPT_DIR}/run-preview-server.sh"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '  PASS  %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '  FAIL  %s\n' "$1" >&2
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "${expected}" = "${actual}" ]; then
    pass "${label}"
  else
    fail "${label} (expected '${expected}', got '${actual}')"
  fi
}

assert_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "${haystack}" | grep -qF -- "${needle}"; then
    pass "${label}"
  else
    fail "${label} (missing '${needle}')"
  fi
}

assert_not_contains() {
  local label="$1" haystack="$2" needle="$3"
  if printf '%s' "${haystack}" | grep -qF -- "${needle}"; then
    fail "${label} (unexpectedly contained '${needle}')"
  else
    pass "${label}"
  fi
}

# Create isolated fake tool directories, including one with spaces in the path.
FAKE_DIR="${TMP_ROOT}/bin with spaces"
mkdir -p "${FAKE_DIR}"

cat > "${FAKE_DIR}/temporal" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then
  printf '%s\n' "${FAKE_TEMPORAL_VERSION_LINE:-temporal version 1.10.1 (Server 1.32.2, UI 2.56.4)}"
  exit 0
fi
exit 1
EOF
chmod +x "${FAKE_DIR}/temporal"

cat > "${FAKE_DIR}/go" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "version" ] && [ "${2:-}" = "-m" ]; then
  cat <<MOD
${3}: go1.27.4
	path	github.com/temporalio/cli/cmd/temporal
	dep	github.com/temporalio/ui-server/v2	${FAKE_UI_MOD:-v2.56.4}	h1:fake
	dep	go.temporal.io/api	${FAKE_API_GO_MOD:-v1.63.5}	h1:fake
	dep	go.temporal.io/server	${FAKE_SERVER_MOD:-v1.32.2}	h1:fake
MOD
  exit 0
fi
exit 1
EOF
chmod +x "${FAKE_DIR}/go"

cat > "${FAKE_DIR}/blood" <<'EOF'
#!/usr/bin/env bash
if [ "${FAKE_BLOOD_EXIT:-0}" -ne 0 ]; then
  printf 'simulated blood failure (Authorization: Bearer super-secret-hdr)\n' >&2
  exit "${FAKE_BLOOD_EXIT}"
fi
if [ "${FAKE_BLOOD_ZERO_TESTS:-0}" = "1" ]; then
  printf '0 passed, 0 failed\n'
  exit 0
fi
if [ "${FAKE_BLOOD_SKIP_EVIDENCE:-0}" != "1" ] && [ -n "${TEMPORAL_PREVIEW_EVIDENCE_PATH:-}" ]; then
  python3 - "${TEMPORAL_PREVIEW_EVIDENCE_PATH}" "${TEMPORAL_PREVIEW_CASE:-}" "${TEMPORAL_PREVIEW_EXPECTED_SERVER_VERSION:-}" <<'PY'
import json, os, sys
out, case_name, server_ver = sys.argv[1], sys.argv[2], sys.argv[3]
v2_cap = os.environ.get("FAKE_CAP_V2", "true") == "true"
nexus_cap = os.environ.get("FAKE_CAP_NEXUS", "false") == "true"
doc = {
    "case": case_name,
    "server_version": server_ver,
    "capabilities": {
        "system_nexus": True,
        "standalone_nexus_operation": nexus_cap,
        "standalone_nexus_operation_batch_operations": False,
        "standalone_nexus_operation_nexus_handler_callbacks": None,
        "automatic_activity_rescheduling": None,
        "v2_time_skipping": v2_cap,
    },
    "behavior": {
        "status": "ok",
        "poll_outcome": "FAST_FORWARD_COMPLETED",
        "poll_outcome_code": 2,
        "fast_forward_completed": True,
        "fast_forward_id_matched": True,
        "virtual_elapsed_ms": 3600000,
        "wall_elapsed_ms": 250,
        "detail": os.environ.get("FAKE_DETAIL", "probe ok"),
    },
    "unexpected_secret_field": os.environ.get("TEMPORAL_API_KEY", ""),
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh)
PY
fi
if [ "${FAKE_BLOOD_STALE_EVIDENCE:-0}" = "1" ] && [ -n "${TEMPORAL_PREVIEW_EVIDENCE_PATH:-}" ]; then
  touch -t 202001010000 "${TEMPORAL_PREVIEW_EVIDENCE_PATH}"
fi
printf 'Running 1 tests\n1 passed, 0 failed (Authorization: Bearer %s)\n' "${TEMPORAL_API_KEY:-none}"
EOF
chmod +x "${FAKE_DIR}/blood"

TEST_PATH="${FAKE_DIR}:/usr/bin:/bin:/usr/sbin:/sbin"

# 1. --help
set +e
out="$(PATH="${TEST_PATH}" bash "${RUNNER}" --help 2>&1)"
rc=$?
set -e
assert_eq "help exits 0" "0" "${rc}"
assert_contains "help shows usage" "${out}" "Usage: scripts/run-preview-server.sh"

# 2. Unknown flag & unknown case
set +e
PATH="${TEST_PATH}" bash "${RUNNER}" --no-such-flag >/dev/null 2>&1
rc=$?
set -e
assert_eq "unknown flag exits 2" "2" "${rc}"

set +e
PATH="${TEST_PATH}" bash "${RUNNER}" --case bogus >/dev/null 2>&1
rc=$?
set -e
assert_eq "unknown case exits 2" "2" "${rc}"

# 3. Missing CLI binary
set +e
PATH="${TEST_PATH}" bash "${RUNNER}" --case baseline-v2 --cli-path "${TMP_ROOT}/does-not-exist" >/dev/null 2>&1
rc=$?
set -e
assert_eq "missing cli binary fails" "1" "${rc}"

# 4. baseline-v2 --check resolves frontend.WorkflowTimeSkippingEnabled (with spaces in path)
set +e
out="$(PATH="${TEST_PATH}" bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" --check 2>&1)"
rc=$?
set -e
assert_eq "baseline-v2 check exits 0" "0" "${rc}"
assert_contains "baseline-v2 resolves frontend key" "${out}" "ts_key=frontend.WorkflowTimeSkippingEnabled"
assert_contains "baseline-v2 reports api-go v1.63.5" "${out}" "api_go=v1.63.5"

# 5. v2 --check resolves system.workflowTimeSkippingEnabled
set +e
out="$(PATH="${TEST_PATH}" \
  FAKE_TEMPORAL_VERSION_LINE="temporal version 1.11.0 (Server 1.33.0, UI 2.57.0)" \
  FAKE_SERVER_MOD="v1.33.0" \
  FAKE_API_GO_MOD="v1.64.3" \
  FAKE_UI_MOD="v2.57.0" \
  bash "${RUNNER}" --case v2 --cli-path "${FAKE_DIR}/temporal" --check 2>&1)"
rc=$?
set -e
assert_eq "v2 check exits 0" "0" "${rc}"
assert_contains "v2 resolves system key" "${out}" "ts_key=system.workflowTimeSkippingEnabled"
assert_contains "v2 reports api-go v1.64.3" "${out}" "api_go=v1.64.3"

# 6. Explicit --time-skipping-key override & invalid value
set +e
out="$(PATH="${TEST_PATH}" bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" --time-skipping-key system.workflowTimeSkippingEnabled --check 2>&1)"
rc=$?
set -e
assert_eq "explicit time-skipping-key override exits 0" "0" "${rc}"
assert_contains "override applies requested key" "${out}" "ts_key=system.workflowTimeSkippingEnabled"

set +e
PATH="${TEST_PATH}" bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" --time-skipping-key bad.key --check >/dev/null 2>&1
rc=$?
set -e
assert_eq "invalid time-skipping-key exits 2" "2" "${rc}"

# 7. Malformed --version output rejected
set +e
out="$(PATH="${TEST_PATH}" FAKE_TEMPORAL_VERSION_LINE="not a valid version" \
  bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" --check 2>&1)"
rc=$?
set -e
assert_eq "malformed version rejected" "1" "${rc}"
assert_contains "malformed version error message" "${out}" "malformed temporal --version output"

# 8. Conflicting Server version between --version and go version -m rejected
set +e
out="$(PATH="${TEST_PATH}" FAKE_SERVER_MOD="v1.99.0" \
  bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" --check 2>&1)"
rc=$?
set -e
assert_eq "conflicting server metadata rejected" "1" "${rc}"
assert_contains "conflicting server metadata message" "${out}" "conflicting server version"

# 9. Version mismatch against pinned case rejected
set +e
out="$(PATH="${TEST_PATH}" \
  FAKE_TEMPORAL_VERSION_LINE="temporal version 1.11.0 (Server 1.33.0, UI 2.57.0)" \
  FAKE_SERVER_MOD="v1.33.0" \
  FAKE_API_GO_MOD="v1.64.3" \
  bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" --check 2>&1)"
rc=$?
set -e
assert_eq "case version mismatch rejected" "1" "${rc}"
assert_contains "case version mismatch message" "${out}" "requires CLI 1.10.1"

# 10. Full run with spaces in output path + credential redaction + allowlisted JSON
EVIDENCE_SPACES="${TMP_ROOT}/evidence dir with spaces/result.json"
SECRET_API="tok-secret-api-key-98765"
SECRET_TLS="-----BEGIN-FAKE-TLS-KEY-43210-----"
set +e
out="$(PATH="${TEST_PATH}" \
  BLOOD_BIN="${FAKE_DIR}/blood" \
  TEMPORAL_API_KEY="${SECRET_API}" \
  TEMPORAL_TLS_CLIENT_KEY="${SECRET_TLS}" \
  FAKE_DETAIL="ok ${SECRET_API}" \
  bash "${RUNNER}" --profile baseline-v2 --cli-path "${FAKE_DIR}/temporal" \
    --evidence-out "${EVIDENCE_SPACES}" --require-capability v2_time_skipping 2>&1)"
rc=$?
set -e
assert_eq "full fake run exits 0" "0" "${rc}"
assert_not_contains "stdout redacts API key" "${out}" "${SECRET_API}"
assert_not_contains "stdout redacts TLS key" "${out}" "${SECRET_TLS}"
if [ -f "${EVIDENCE_SPACES}" ]; then
  ev_body="$(cat "${EVIDENCE_SPACES}")"
  assert_not_contains "evidence JSON redacts API key" "${ev_body}" "${SECRET_API}"
  assert_not_contains "evidence JSON redacts TLS key" "${ev_body}" "${SECRET_TLS}"
  assert_not_contains "evidence JSON drops unexpected fields" "${ev_body}" "unexpected_secret_field"
  assert_contains "evidence JSON records case" "${ev_body}" '"case": "baseline-v2"'
else
  fail "evidence JSON was not created"
fi

# 11. Zero-test run fails
set +e
out="$(PATH="${TEST_PATH}" BLOOD_BIN="${FAKE_DIR}/blood" FAKE_BLOOD_ZERO_TESTS=1 \
  bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" \
    --evidence-out "${TMP_ROOT}/zero.json" 2>&1)"
rc=$?
set -e
assert_eq "zero-test run fails" "1" "${rc}"
assert_contains "zero-test error message" "${out}" "ran 0 tests"

# 12. Missing evidence JSON fails
set +e
out="$(PATH="${TEST_PATH}" BLOOD_BIN="${FAKE_DIR}/blood" FAKE_BLOOD_SKIP_EVIDENCE=1 \
  bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" \
    --evidence-out "${TMP_ROOT}/missing.json" 2>&1)"
rc=$?
set -e
assert_eq "missing evidence fails" "1" "${rc}"
assert_contains "missing evidence error message" "${out}" "missing fresh probe evidence"

# 13. Stale evidence JSON fails
set +e
out="$(PATH="${TEST_PATH}" BLOOD_BIN="${FAKE_DIR}/blood" FAKE_BLOOD_STALE_EVIDENCE=1 \
  bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" \
    --evidence-out "${TMP_ROOT}/stale.json" 2>&1)"
rc=$?
set -e
assert_eq "stale evidence fails" "1" "${rc}"
assert_contains "stale evidence error message" "${out}" "stale evidence file"

# 14. Required capability gate fails when capability is false/null
set +e
out="$(PATH="${TEST_PATH}" BLOOD_BIN="${FAKE_DIR}/blood" FAKE_CAP_NEXUS=false \
  bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" \
    --evidence-out "${TMP_ROOT}/capfail.json" \
    --require-capability standalone_nexus_operation_nexus_handler_callbacks 2>&1)"
rc=$?
set -e
assert_eq "unsatisfied capability gate fails" "1" "${rc}"
assert_contains "unsatisfied capability message" "${out}" "required capability gate(s) not satisfied"

# 15. Blood failure propagates non-zero exit
set +e
out="$(PATH="${TEST_PATH}" BLOOD_BIN="${FAKE_DIR}/blood" FAKE_BLOOD_EXIT=7 \
  bash "${RUNNER}" --case baseline-v2 --cli-path "${FAKE_DIR}/temporal" \
    --evidence-out "${TMP_ROOT}/fail.json" 2>&1)"
rc=$?
set -e
assert_eq "blood failure exits non-zero" "1" "${rc}"
assert_not_contains "blood failure output redacted" "${out}" "super-secret-hdr"

# 16. --unit-only succeeds without CLI binary
set +e
out="$(PATH="${TEST_PATH}" BLOOD_BIN="${FAKE_DIR}/blood" \
  bash "${RUNNER}" --unit-only 2>&1)"
rc=$?
set -e
assert_eq "unit-only exits 0" "0" "${rc}"

printf '\nrun-preview-server-test: %d passed, %d failed\n' "${PASS_COUNT}" "${FAIL_COUNT}"
[ "${FAIL_COUNT}" -eq 0 ]
