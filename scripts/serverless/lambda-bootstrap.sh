#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SOURCE_MAIN="${SCRIPT_DIR}/lambda_main.blood"
INTEGRATION_MANIFEST="${REPO_ROOT}/pkg/temporal.integration/package.blood"

MODE="build"
OUT_PATH="${REPO_ROOT}/bootstrap"
TMP_STAGE=""

cleanup() {
  if [ -n "${TMP_STAGE}" ] && [ -d "${TMP_STAGE}" ]; then
    rm -rf "${TMP_STAGE}"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/serverless/lambda-bootstrap.sh [--check | --dry-run] [--output <path>] [--help]

Stages scripts/serverless/lambda_main.blood into an ephemeral offline Blood
workspace matching pkg/temporal.integration/package.blood's exact dependency
and capability grants, then builds a release `bootstrap` executable suitable
for AWS Lambda `provided.al2023`.

Options:
  --check           Validate layout, manifest grants, and Blood toolchain only.
  --dry-run         Run --check and print planned staging/build commands.
  --output <path>   Destination path for the built bootstrap binary (default: ./bootstrap).
  --help, -h        Show this help message.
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
    --dry-run)
      MODE="dry-run"
      shift
      ;;
    --output)
      [ "$#" -ge 2 ] || die "--output requires a path argument"
      OUT_PATH="$2"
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

validate_layout() {
  for pkg in temporal temporal.worker temporal.testing temporal.env temporal.core temporal.integration; do
    [ -f "${REPO_ROOT}/pkg/${pkg}/package.blood" ] || die "missing pkg/${pkg}/package.blood"
  done
  [ -f "${SOURCE_MAIN}" ] || die "missing ${SOURCE_MAIN}"
  [ -f "${INTEGRATION_MANIFEST}" ] || die "missing ${INTEGRATION_MANIFEST}"
  command -v blood >/dev/null 2>&1 || die "blood compiler not found on PATH"

  # Ensure exact consumer grant boundary: allow_ffi only on temporal.core.
  local ffi_count
  ffi_count="$(grep -c 'allow_ffi: true' "${INTEGRATION_MANIFEST}" || true)"
  [ "${ffi_count}" = "1" ] || die "expected exactly one allow_ffi: true grant in ${INTEGRATION_MANIFEST} (found ${ffi_count})"
  grep -q 'Dep { name: "temporal.core".*allow_ffi: true' "${INTEGRATION_MANIFEST}" \
    || die "allow_ffi: true must be granted strictly to temporal.core"
  grep -q 'caps: \[.Clock, .Scheduler, .Env, .Net, .Fs, .Process\]' "${INTEGRATION_MANIFEST}" \
    || die "unexpected caps in ${INTEGRATION_MANIFEST}"
}

validate_layout

if [ "${MODE}" = "check" ]; then
  printf 'ok: lambda-bootstrap check passed (grants match pkg/temporal.integration/package.blood)\n'
  exit 0
fi

if [ "${MODE}" = "dry-run" ]; then
  printf 'dry-run: would stage ephemeral workspace with temporal, temporal.worker, temporal.testing, temporal.env, temporal.core, and temporal.integration\n'
  printf 'dry-run: would copy %s -> <stage>/pkg/temporal.integration/main.blood\n' "${SOURCE_MAIN}"
  printf 'dry-run: would run: blood build temporal.integration.main --release -o %s\n' "${OUT_PATH}"
  exit 0
fi

TMP_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/temporal-lambda-bootstrap.XXXXXX")"
mkdir -p "${TMP_STAGE}/pkg/temporal.integration"

for pkg in temporal temporal.worker temporal.testing temporal.env temporal.core; do
  ln -s "${REPO_ROOT}/pkg/${pkg}" "${TMP_STAGE}/pkg/${pkg}"
done

cp "${INTEGRATION_MANIFEST}" "${TMP_STAGE}/pkg/temporal.integration/package.blood"
cp "${SOURCE_MAIN}" "${TMP_STAGE}/pkg/temporal.integration/main.blood"

TOOLCHAIN_VERSION="$(sed -n 's/.*toolchain: "\([^"]*\)".*/\1/p' "${REPO_ROOT}/workspace.blood" | head -n 1)"
cat > "${TMP_STAGE}/workspace.blood" <<EOF
Workspace {
    toolchain: "${TOOLCHAIN_VERSION}"
    members: [
        "pkg/temporal",
        "pkg/temporal.worker",
        "pkg/temporal.testing",
        "pkg/temporal.env",
        "pkg/temporal.core",
        "pkg/temporal.integration",
    ]
}
EOF

(
  cd "${TMP_STAGE}"
  BLOOD_OFFLINE=1 blood build temporal.integration.main --release -o "${OUT_PATH}"
)
chmod 755 "${OUT_PATH}"
printf 'ok: built AWS Lambda bootstrap executable at %s\n' "${OUT_PATH}"
