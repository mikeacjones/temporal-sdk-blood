#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
TLA_DIR="${REPO_ROOT}/formal/tla"

TLC_VERSION="${TLC_VERSION:-1.7.4}"
TLC_URL="${TLC_URL:-https://github.com/tlaplus/tlaplus/releases/download/v${TLC_VERSION}/tla2tools.jar}"
TLC_SHA256="${TLC_SHA256:-936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88}"
TLC_CACHE_DIR="${TLC_CACHE_DIR:-${HOME}/.cache/tlaplus/v${TLC_VERSION}}"
TLC_JAR="${TLC_JAR:-${TLC_CACHE_DIR}/tla2tools.jar}"

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

sha256_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${path}" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${path}" | awk '{print $1}'
  else
    die "neither sha256sum nor shasum is available to verify tla2tools.jar"
  fi
}

verify_jar_checksum() {
  local path="$1"
  local actual
  actual="$(sha256_file "${path}")"
  if [ "${actual}" != "${TLC_SHA256}" ]; then
    die "SHA-256 mismatch for ${path}: expected ${TLC_SHA256}, got ${actual}"
  fi
}

ensure_tla2tools_jar() {
  if [ -f "${TLC_JAR}" ]; then
    verify_jar_checksum "${TLC_JAR}"
    return 0
  fi

  command -v curl >/dev/null 2>&1 || die "curl is required to download tla2tools.jar"
  mkdir -p "$(dirname "${TLC_JAR}")"

  local tmp_jar="${TLC_JAR}.tmp.$$"
  trap 'rm -f "${tmp_jar}"' RETURN
  printf '==> Downloading TLA+ v%s (%s)\n' "${TLC_VERSION}" "${TLC_URL}"
  curl -fsSL --retry 3 --retry-delay 2 -o "${tmp_jar}" "${TLC_URL}"
  verify_jar_checksum "${tmp_jar}"
  mv "${tmp_jar}" "${TLC_JAR}"
  trap - RETURN
}

command -v java >/dev/null 2>&1 || die "java (JDK 21+) is required to run TLC"
java -version >/dev/null 2>&1 || die "java is on PATH but no Java Runtime is installed"

ensure_tla2tools_jar

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/temporal-sdk-blood-tlc.XXXXXX")"
cleanup() {
  rm -rf "${WORK_TMP}"
}
trap cleanup EXIT

run_tlc() {
  local module="$1"
  local config="$2"
  local label="${module} (${config})"
  local state_dir="${WORK_TMP}/${module}__${config%.cfg}"
  mkdir -p "${state_dir}"

  printf '\n==> TLC: %s\n' "${label}"
  java -XX:+UseParallelGC -cp "${TLC_JAR}" tlc2.TLC \
    -workers 1 -seed 1 -fp 0 \
    -metadir "${state_dir}" \
    -config "${TLA_DIR}/${config}" \
    "${TLA_DIR}/${module}.tla"
}

run_tlc "LiveRegistryAndCShim" "LiveRegistryAndCShim.cfg"
run_tlc "WorkflowEvictionCancellation" "WorkflowEvictionCancellation.cfg"
run_tlc "WorkerShutdownRaces" "WorkerShutdownRaces.cfg"
run_tlc "WorkerShutdownRaces" "WorkerShutdownRacesNoGrace.cfg"

printf '\n==> All 4 TLC model checks passed with 0 violations.\n'
