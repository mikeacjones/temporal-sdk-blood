#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TEMPORAL_PKG_DIR="${REPO_ROOT}/pkg/temporal"

MODE=""
TMP_ROOT=""

cleanup() {
  [ -z "${TMP_ROOT}" ] || rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/release-consumer-smoke.sh [--check | --dry-run] [--help]

Runs a clean-room external Blood consumer smoke test in an ephemeral /tmp
project outside the repository tree, verifying that pkg/temporal can be added,
locked, typechecked, and tested as a downstream package dependency.

Modes:
  (default)    Create an ephemeral /tmp Blood project outside the repository,
               add pkg/temporal (via local git mirror when SDK_RELEASE_LIVE=0
               or via GitHub tag when SDK_RELEASE_LIVE=1), verify package.lock,
               and run `blood check --all-errors` and `blood test --fail-fast`.
  --check      Validate environment variables, repository layout, and required
               tools without creating a project or invoking Blood.
  --dry-run    Run all --check validations and print the planned clean-room
               commands without creating a project or invoking Blood.
  --help, -h   Print this help text.

Environment:
  SDK_RELEASE_LIVE
               0 (default): pre-tag offline gate using a local ephemeral git
               mirror of pkg/temporal.
               1: post-tag live verification fetching
               https://github.com/${SDK_RELEASE_REPO}.git at ${SDK_RELEASE_TAG}.
  SDK_RELEASE_TAG
               Release tag (e.g. v0.1.0). Required when SDK_RELEASE_LIVE=1;
               optional when SDK_RELEASE_LIVE=0 (defaults to v0.0.0-smoke).
  SDK_RELEASE_REPO
               GitHub repository slug (e.g. mikeacjones/temporal-sdk-blood).
               Required when SDK_RELEASE_LIVE=1.
  SMOKE_TMP_BASE
               Optional parent directory for ephemeral temp workspace
               (defaults to /tmp; must reside outside the repository tree).
  SMOKE_CONSUMER_SOURCE
               Optional path to a Blood source file to copy over the default
               consumer module (used for negative compilation-error tests).
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage_die() {
  printf 'error: %s\n' "$*" >&2
  usage >&2
  exit 2
}

set_mode() {
  local next="$1"
  if [ -n "${MODE}" ] && [ "${MODE}" != "${next}" ]; then
    usage_die "conflicting mode flags: --${MODE} and --${next}"
  fi
  MODE="${next}"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      set_mode "check"
      shift
      ;;
    --dry-run)
      set_mode "dry-run"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      usage_die "unknown argument: $1"
      ;;
  esac
done

MODE="${MODE:-run}"
LIVE_MODE="${SDK_RELEASE_LIVE:-0}"

case "${LIVE_MODE}" in
  0|1) ;;
  *)
    die "SDK_RELEASE_LIVE must be '0' or '1' (got '${LIVE_MODE}')"
    ;;
esac

RELEASE_TAG="${SDK_RELEASE_TAG:-}"
RELEASE_REPO="${SDK_RELEASE_REPO:-}"

if [ "${LIVE_MODE}" = "1" ]; then
  [ -n "${RELEASE_TAG}" ] || die "SDK_RELEASE_TAG must be set when SDK_RELEASE_LIVE=1 (e.g. SDK_RELEASE_TAG=v0.1.0)"
  [ -n "${RELEASE_REPO}" ] || die "SDK_RELEASE_REPO must be set when SDK_RELEASE_LIVE=1 (e.g. SDK_RELEASE_REPO=mikeacjones/temporal-sdk-blood)"
  if ! printf '%s' "${RELEASE_REPO}" | grep -qE '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'; then
    die "invalid SDK_RELEASE_REPO '${RELEASE_REPO}' (expected owner/repo)"
  fi
  DEP_URL="https://github.com/${RELEASE_REPO}.git"
  DEP_TAG="${RELEASE_TAG}"
else
  [ -d "${TEMPORAL_PKG_DIR}" ] || die "missing pkg/temporal directory: ${TEMPORAL_PKG_DIR}"
  [ -s "${TEMPORAL_PKG_DIR}/package.blood" ] || die "missing or empty pkg/temporal/package.blood"
  DEP_URL="file://<ephemeral-local-mirror>"
  DEP_TAG="${RELEASE_TAG:-v0.0.0-smoke}"
fi

if ! printf '%s' "${DEP_TAG}" | grep -qE '^[0-9A-Za-z._+-]+$'; then
  die "invalid SDK_RELEASE_TAG '${DEP_TAG}'"
fi

if [ -n "${SMOKE_CONSUMER_SOURCE:-}" ] && [ ! -f "${SMOKE_CONSUMER_SOURCE}" ]; then
  die "SMOKE_CONSUMER_SOURCE does not exist: ${SMOKE_CONSUMER_SOURCE}"
fi

# Choose an ephemeral temp base guaranteed to reside outside REPO_ROOT.
TMP_BASE="${SMOKE_TMP_BASE:-/tmp}"
[ -d "${TMP_BASE}" ] || die "temporary base directory does not exist: ${TMP_BASE}"
RESOLVED_TMP_BASE="$(cd "${TMP_BASE}" && pwd -P)"
RESOLVED_REPO_ROOT="$(cd "${REPO_ROOT}" && pwd -P)"
case "${RESOLVED_TMP_BASE}" in
  "${RESOLVED_REPO_ROOT}"|"${RESOLVED_REPO_ROOT}"/*)
    die "temporary base directory must be outside repository root (${RESOLVED_TMP_BASE} is inside ${RESOLVED_REPO_ROOT})"
    ;;
esac

if [ "${MODE}" = "check" ]; then
  printf 'release-consumer-smoke: check passed (live=%s, tag=%s, url=%s, tmp_base=%s)\n' \
    "${LIVE_MODE}" "${DEP_TAG}" "${DEP_URL}" "${RESOLVED_TMP_BASE}"
  exit 0
fi

if [ "${MODE}" = "dry-run" ]; then
  printf 'release-consumer-smoke: dry-run passed (live=%s, tag=%s, tmp_base=%s)\n' \
    "${LIVE_MODE}" "${DEP_TAG}" "${RESOLVED_TMP_BASE}"
  printf 'release-consumer-smoke: would run: blood new <tmp>/consumer --lib --name consumer_smoke\n'
  printf 'release-consumer-smoke: would run: blood pkg add %s --tag=%s --path=pkg/temporal\n' \
    "${DEP_URL}" "${DEP_TAG}"
  printf 'release-consumer-smoke: would verify package.lock records ref=refs/tags/%s and blake3 hash\n' \
    "${DEP_TAG}"
  printf 'release-consumer-smoke: would run: blood check --all-errors && blood test --fail-fast\n'
  exit 0
fi

command -v blood >/dev/null 2>&1 || die "blood is required on PATH"
command -v git >/dev/null 2>&1 || die "git is required on PATH"

TMP_ROOT="$(mktemp -d "${RESOLVED_TMP_BASE}/temporal-blood-consumer-smoke.XXXXXX")"
CONSUMER_DIR="${TMP_ROOT}/consumer"
PKG_CACHE_DIR="${TMP_ROOT}/pkg-cache"
mkdir -m 0700 "${PKG_CACHE_DIR}"

run_consumer_blood() {
  (
    cd "${CONSUMER_DIR}"
    export BLOOD_PKG_CACHE="${PKG_CACHE_DIR}"
    if [ "${LIVE_MODE}" = "0" ]; then
      export BLOOD_OFFLINE=1
    fi
    blood "$@"
  )
}

# Create isolated Blood consumer package outside the repository.
blood new "${CONSUMER_DIR}" --lib --name consumer_smoke >/dev/null \
  || die "blood new failed for ${CONSUMER_DIR}"

# Enforce pure-Blood caps: [] in the consumer manifest to prove zero host-cap leakage.
cat >"${CONSUMER_DIR}/package.blood" <<'EOF'
Package {
    name: "consumer_smoke"
    version: "0.1.0"
    caps: []
}
EOF

# Add pkg/temporal dependency.
if [ "${LIVE_MODE}" = "0" ]; then
  MIRROR_DIR="${TMP_ROOT}/mirror"
  mkdir -p "${MIRROR_DIR}/pkg"
  cp -R "${TEMPORAL_PKG_DIR}" "${MIRROR_DIR}/pkg/temporal"
  rm -rf "${MIRROR_DIR}/pkg/temporal/.blood"

  git -C "${MIRROR_DIR}" init -q
  git -C "${MIRROR_DIR}" config user.email "release-smoke@temporal-sdk-blood.local"
  git -C "${MIRROR_DIR}" config user.name "Temporal Blood Release Smoke"
  git -C "${MIRROR_DIR}" add pkg/temporal
  git -C "${MIRROR_DIR}" -c commit.gpgsign=false commit -q -m "release consumer smoke snapshot"
  git -C "${MIRROR_DIR}" -c tag.gpgSign=false tag "${DEP_TAG}"
  DEP_URL="file://${MIRROR_DIR}"
fi

if [ "${LIVE_MODE}" = "0" ]; then
  # Blood 0.0.28 enforces `BLOOD_OFFLINE=1` even on `file://` git URLs. Allow
  # the local `file://` mirror fetch for `pkg add` (zero network) while keeping
  # `BLOOD_OFFLINE=1` active for subsequent `blood check` and `blood test` runs.
  (
    cd "${CONSUMER_DIR}"
    export BLOOD_PKG_CACHE="${PKG_CACHE_DIR}"
    unset BLOOD_OFFLINE
    blood pkg add "${DEP_URL}" --tag="${DEP_TAG}" --path=pkg/temporal
  ) || die "blood pkg add failed for ${DEP_URL} (${DEP_TAG})"
else
  run_consumer_blood pkg add "${DEP_URL}" --tag="${DEP_TAG}" --path=pkg/temporal \
    || die "blood pkg add failed for ${DEP_URL} (${DEP_TAG})"
fi

# Verify package.lock records the dependency, tag ref, path, and BLAKE3 hash.
LOCK_FILE="${CONSUMER_DIR}/package.lock"
[ -s "${LOCK_FILE}" ] || die "missing or empty package.lock after blood pkg add: ${LOCK_FILE}"
grep -qE 'name:[[:space:]]*"temporal"' "${LOCK_FILE}" \
  || die "package.lock missing locked dependency name \"temporal\""
grep -qF "ref: \"refs/tags/${DEP_TAG}\"" "${LOCK_FILE}" \
  || die "package.lock missing expected tag ref \"refs/tags/${DEP_TAG}\""
grep -qE 'path:[[:space:]]*"pkg/temporal"' "${LOCK_FILE}" \
  || die "package.lock missing expected path \"pkg/temporal\""
grep -qE 'hash:[[:space:]]*"blake3:[0-9a-f]{64}"' "${LOCK_FILE}" \
  || die "package.lock missing expected BLAKE3 content hash"

# Write minimal clean-room consumer code exercising temporal types & Workflow service.
if [ -n "${SMOKE_CONSUMER_SOURCE:-}" ]; then
  cp "${SMOKE_CONSUMER_SOURCE}" "${CONSUMER_DIR}/lib.blood"
else
  cat >"${CONSUMER_DIR}/lib.blood" <<'EOF'
/// Clean-room external consumer smoke module exercising `pkg/temporal` public APIs.
namespace consumer_smoke

@derive(temporal.Data, Eq, Show)
pub struct EchoRequest {
    pub greeting: str
}

@derive(temporal.Data, Eq, Show)
pub struct EchoResponse {
    pub reply: str
}

@derive(temporal.Activities)
pub service Echo {
    fn echo(request: EchoRequest) -> EchoResponse fails { temporal.Failure }
}

priv layer EchoLive: Echo {
    fn echo(request: EchoRequest) -> EchoResponse fails { temporal.Failure } {
        EchoResponse { reply: "ack:${request.greeting}" }
    }
}

pub fn echo_workflow(greeting: str) -> str
    needs { temporal.workflow.Workflow }
    fails { temporal.Failure, temporal.PayloadError }
{
    temporal.workflow.sleep(std.time.millis(250))?
    let options = temporal.workflow.ActivityOptions {
        start_to_close_timeout: std.time.seconds(5),
        retry_policy: .Some(temporal.RetryPolicy.default().with_maximum_attempts(3)),
    }
    let response = temporal.workflow.execute_activity(
        EchoActivities.echo,
        EchoRequest { greeting: greeting.clone() },
        options,
    )?
    response.reply
}

priv layer SmokeWorkflow: temporal.workflow.Workflow needs { temporal.ActivityDispatch } {
    fn info() -> temporal.workflow.Info {
        temporal.workflow.Info {
            workflow_id: "smoke-wf-1",
            run_id: "smoke-run-1",
            workflow_type: "consumer_smoke.echo_workflow",
            task_queue: "smoke-queue",
        }
    }

    fn now() -> std.time.Timestamp {
        temporal.timestamp_from_ms(1_700_000_000_000)
    }

    fn sleep(_duration: std.time.Duration) fails { temporal.Failure } {}

    fn random_u64() -> u64 {
        42
    }

    fn patched(_patch_id: str) -> bool {
        true
    }

    fn execute_activity_values(
        activity_type: str,
        input: Vec<temporal.PayloadValue>,
        _options: temporal.workflow.ActivityOptions,
    ) -> temporal.PayloadValue fails { temporal.Failure, temporal.PayloadError } {
        temporal.ActivityDispatch.dispatch(activity_type, input)?
    }
}

test "external consumer imports temporal workflow, payload, failure, and retry types" {
    let policy = temporal.RetryPolicy.default()
        .with_initial_interval(std.time.millis(500))
        .with_maximum_attempts(3)
    assert policy.next_delay(1) == std.time.millis(500)
    assert policy.next_delay(2) == std.time.seconds(1)
    let failure = temporal.Failure.non_retryable("permanent", "PermanentError")
    assert !policy.should_retry(1, failure)

    provide {
        temporal.ActivityDispatch.Empty,
        EchoLive,
        Echo.Dispatch,
        SmokeWorkflow,
    } {
        let reply = echo_workflow("hello")?
        assert reply == "ack:hello"
        assert temporal.workflow.info().task_queue == "smoke-queue"
    }
}
EOF
fi

check_output=""
if ! check_output="$(run_consumer_blood check --all-errors 2>&1)"; then
  printf '%s\n' "${check_output}" >&2
  die "blood check --all-errors failed in clean-room consumer project"
fi

test_output=""
if ! test_output="$(run_consumer_blood test --fail-fast 2>&1)"; then
  printf '%s\n' "${test_output}" >&2
  die "blood test --fail-fast failed in clean-room consumer project"
fi

summary="$(printf '%s\n' "${test_output}" | grep -E '^ok listed=[0-9]+ picked=[0-9]+' | tail -n 1 || true)"
if ! printf '%s\n' "${summary}" | grep -qE 'picked=[1-9][0-9]*' \
  || ! printf '%s\n' "${summary}" | grep -qE 'passed=[1-9][0-9]*' \
  || ! printf '%s\n' "${summary}" | grep -qE 'failed=0([^0-9]|$)' \
  || ! printf '%s\n' "${summary}" | grep -qE 'refused=0([^0-9]|$)'; then
  printf '%s\n' "${test_output}" >&2
  die "clean-room consumer test summary did not pass >= 1 test (${summary:-missing})"
fi

locked_hash="$(sed -nE 's/.*hash:[[:space:]]*"(blake3:[0-9a-f]{64})".*/\1/p' "${LOCK_FILE}" | head -n 1)"
printf 'release-consumer-smoke: passed (live=%s, tag=%s, hash=%s, %s)\n' \
  "${LIVE_MODE}" "${DEP_TAG}" "${locked_hash}" "${summary}"
