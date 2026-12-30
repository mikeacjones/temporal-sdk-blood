#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SAMPLES_DIR="${REPO_ROOT}/samples"
WORKSPACE_FILE="${REPO_ROOT}/workspace.blood"
LINT_CONFIG_FILE="${REPO_ROOT}/blood-lint.json"

MODE=""
SAMPLE_FILTER=""
SERVER_ADDR=""
HISTORIES_DIR="${REPO_ROOT}/.artifacts/samples"
TMP_ROOT=""
HARNESS_BIN=""

cleanup() {
  [ -z "${TMP_ROOT}" ] || rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: scripts/run-samples.sh [--hermetic | --live | --check | --list] [--sample <name>] [--server <addr>] [--histories-dir <dir>] [--help]

Discovers, validates, and runs standalone Blood sample projects under samples/*/.

Modes:
  --hermetic   (default) Run all --check validations, stage an isolated local
               file:// Git mirror of the current SDK checkout, lock each
               standalone hermetic sample against that mirror (staging runnable
               contract samples into a pure-Blood caps: [] package excluding
               main.blood), run `blood check --all-errors` and `blood lint`
               (requiring 0 warnings and 0 advice), and execute
               @tag("sample-hermetic") tests in both VM (--fail-fast) and native
               release (--release --skip-tag property) lanes.
  --live       Run all --check validations, stage an isolated local file:// Git
               mirror of the current SDK checkout, lock each standalone live
               sample against that mirror, run `blood check --all-errors` and
               `blood lint` (requiring 0 lint findings), and execute contract
               samples (`expected.json`) against a live Temporal dev server
               (verifying exact JSON output and normalized event history) or
               legacy @tag("sample-live") tests.
  --check      Hermetically validate workspace.blood, standalone sample manifests
               (toolchain, .Git SDK sources, committed package.lock), naming
               conventions, < 1000 LOC discipline, caps: [] / zero-FFI invariants
               on pure hermetic samples, runnable-project conventions + strict
               expected.json validation on contract samples, and tag presence
               without running Blood compilation or native builds.
  --list       Print discovered sample packages and their detected tier
               (hermetic, live, hermetic+live, or untagged).
  --sample <name>
               Restrict discovery/execution to samples/<name>.
  --server <addr>
               (--live) Connect to an existing Temporal server at <addr> instead
               of starting an ephemeral `temporal server start-dev`.
  --histories-dir <dir>
               (--live) Directory to store per-sample logs, raw/normalized
               histories, and comparison diffs (default: .artifacts/samples).
  --help, -h   Print this help text.
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

resolve_sample_harness_bin() {
  if [ -n "${HARNESS_BIN}" ]; then
    return 0
  fi
  if [ -n "${SAMPLE_HARNESS_BIN:-}" ]; then
    [ -x "${SAMPLE_HARNESS_BIN}" ] || die "SAMPLE_HARNESS_BIN is not executable: ${SAMPLE_HARNESS_BIN}"
    HARNESS_BIN="${SAMPLE_HARNESS_BIN}"
    return 0
  fi

  local bin_path="${REPO_ROOT}/.artifacts/bin/sample_harness_runner"
  local needs_build=0
  if [ ! -x "${bin_path}" ]; then
    needs_build=1
  elif [ -d "${REPO_ROOT}/tests/sample_harness" ]; then
    local newer
    newer="$(find "${REPO_ROOT}/tests/sample_harness" -name '*.blood' -newer "${bin_path}" -print -quit 2>/dev/null || true)"
    if [ -n "${newer}" ]; then
      needs_build=1
    fi
  fi

  if [ "${needs_build}" -eq 1 ]; then
    command -v blood >/dev/null 2>&1 || die "blood is required to build sample_harness.runner (or set SAMPLE_HARNESS_BIN to a prebuilt binary)"
    mkdir -p "$(dirname "${bin_path}")"
    local build_out
    if ! build_out="$(
      cd "${REPO_ROOT}"
      blood build sample_harness.runner.main -o "${bin_path}" 2>&1
    )"; then
      printf '%s\n' "${build_out}" >&2
      die "failed to build native sample_harness.runner binary"
    fi
  fi

  HARNESS_BIN="${bin_path}"
}

usage_die() {
  printf 'error: %s\n' "$*" >&2
  usage >&2
  exit 2
}

strip_line_comments() {
  awk '
    {
      line = $0
      in_str = 0
      escaped = 0
      out = ""
      n = length(line)
      for (i = 1; i <= n; i++) {
        ch = substr(line, i, 1)
        if (in_str) {
          out = out ch
          if (escaped) {
            escaped = 0
          } else if (ch == "\\") {
            escaped = 1
          } else if (ch == "\"") {
            in_str = 0
          }
        } else {
          if (ch == "\"") {
            in_str = 1
            out = out ch
          } else if (ch == "/" && i < n && substr(line, i + 1, 1) == "/") {
            break
          } else {
            out = out ch
          }
        }
      }
      print out
    }
  ' "$1"
}

# Count tests annotated with @tag("sample-hermetic") and @tag("sample-live") in a .blood file.
# Outputs: "<hermetic_count> <live_count>"
count_tagged_tests_in_file() {
  local file="$1"
  strip_line_comments "${file}" | awk '
    BEGIN {
      has_hermetic = 0
      has_live = 0
      hermetic_count = 0
      live_count = 0
    }
    {
      line = $0
      sub(/^[ \t]+/, "", line)
      sub(/[ \t]+$/, "", line)
      if (line == "") {
        next
      }
      if (line ~ /^@/) {
        if (line ~ /@tag[ \t]*\([ \t]*"sample-hermetic"[ \t]*\)/) {
          has_hermetic = 1
        }
        if (line ~ /@tag[ \t]*\([ \t]*"sample-live"[ \t]*\)/) {
          has_live = 1
        }
        next
      }
      if (line ~ /^test[ \t]+"/) {
        if (has_hermetic) {
          hermetic_count += 1
        }
        if (has_live) {
          live_count += 1
        }
      }
      has_hermetic = 0
      has_live = 0
    }
    END {
      printf "%d %d\n", hermetic_count, live_count
    }
  '
}

extract_package_name() {
  local manifest="$1"
  strip_line_comments "${manifest}" \
    | sed -nE 's/.*(^|[[:space:]])name[[:space:]]*:[[:space:]]*"([^"]+)".*/\2/p' \
    | head -n 1
}

validate_workspace_manifest() {
  [ -s "${WORKSPACE_FILE}" ] || die "missing or empty workspace manifest: ${WORKSPACE_FILE}"
  if strip_line_comments "${WORKSPACE_FILE}" | grep -qE '"samples/\*"'; then
    die "workspace.blood must NOT include \"samples/*\" in Workspace.members (samples are standalone Blood projects)"
  fi
}

validate_standalone_manifest() {
  local sample_name="$1"
  local sample_dir="$2"
  local manifest="$3"
  local stripped
  stripped="$(strip_line_comments "${manifest}")"

  if ! printf '%s\n' "${stripped}" | grep -qE '(^|[^a-zA-Z0-9_])toolchain[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+"'; then
    die "standalone sample '${sample_name}' must declare toolchain: \"x.y.z\" in samples/${sample_name}/package.blood"
  fi

  if ! printf '%s\n' "${stripped}" | grep -qE 'source[[:space:]]*:[[:space:]]*\.Git[[:space:]]*\{'; then
    die "standalone sample '${sample_name}' must import temporal-sdk-blood via .Git source in samples/${sample_name}/package.blood"
  fi

  # Every Dep { ... } referencing a temporal* package must declare an explicit source: .Git { ... }.
  local dep_err
  if ! dep_err="$("${HARNESS_BIN}" check-standalone-manifest "${manifest}" 2>&1)"; then
    die "standalone sample '${sample_name}' manifest error in samples/${sample_name}/package.blood: ${dep_err}"
  fi

  local lock_file="${sample_dir}/package.lock"
  [ -s "${lock_file}" ] || die "standalone sample '${sample_name}' is missing a committed non-empty samples/${sample_name}/package.lock (run 'blood pkg lock' inside samples/${sample_name})"
}

validate_runnable_contract_sample() {
  local sample_name="$1"
  local sample_dir="$2"
  local manifest="$3"
  local stripped
  stripped="$(strip_line_comments "${manifest}")"

  local expected_entry="samples.${sample_name}.main"
  if ! printf '%s\n' "${stripped}" | grep -qE "(^|[^a-zA-Z0-9_])entry[[:space:]]*:[[:space:]]*\"${expected_entry}\""; then
    die "runnable contract sample '${sample_name}' must declare entry: \"${expected_entry}\" in samples/${sample_name}/package.blood"
  fi

  if [ ! -f "${sample_dir}/main.blood" ]; then
    die "runnable contract sample '${sample_name}' is missing samples/${sample_name}/main.blood"
  fi

  if printf '%s\n' "${stripped}" | grep -qE '(^|[^a-zA-Z0-9_])ffi[[:space:]]*:'; then
    die "runnable sample '${sample_name}' must not declare a sample-local 'ffi:' block in samples/${sample_name}/package.blood"
  fi

  # Validate top-level Package has no allow_ffi, temporal.core has allow_ffi: true,
  # and allow_callbacks is exactly ["temporal_blood_on_callback"].
  local check_err
  if ! check_err="$("${HARNESS_BIN}" check-runnable-manifest "${manifest}" 2>&1)"; then
    die "runnable sample '${sample_name}' manifest error: ${check_err}"
  fi

  # Forbid std.Unsafe in sample sources.
  local src
  shopt -s nullglob
  for src in "${sample_dir}"/*.blood; do
    if [ "$(basename "${src}")" = "package.blood" ]; then
      continue
    fi
    if strip_line_comments "${src}" | grep -qE '(^|[^a-zA-Z0-9_])std\.Unsafe([^a-zA-Z0-9_]|$)'; then
      die "sample '${sample_name}' must not reference std.Unsafe ($(basename "${src}"))"
    fi
  done
  shopt -u nullglob

  # Strictly validate expected.json using the native Blood sample_harness.runner binary.
  local contract_err
  if ! contract_err="$("${HARNESS_BIN}" validate "${sample_dir}/expected.json" 2>&1)"; then
    die "invalid samples/${sample_name}/expected.json: ${contract_err}"
  fi
}

validate_hermetic_manifest() {
  local sample_name="$1"
  local manifest="$2"
  local stripped
  stripped="$(strip_line_comments "${manifest}")"

  local check_result
  check_result="$(printf '%s\n' "${stripped}" | awk '
    BEGIN {
      depth = 0
      top_buf = ""
    }
    {
      line = $0
      n = length(line)
      for (i = 1; i <= n; i++) {
        ch = substr(line, i, 1)
        if (ch == "{") {
          depth++
          if (depth == 1) {
            continue
          }
        } else if (ch == "}") {
          depth--
          if (depth < 0) depth = 0
          if (depth == 0) {
            continue
          }
        }
        if (depth == 1) {
          top_buf = top_buf ch
        }
      }
      if (depth == 1) {
        top_buf = top_buf "\n"
      }
    }
    END {
      has_empty_caps = (top_buf ~ /(^|[^a-zA-Z0-9_])caps[ \t\n]*:[ \t\n]*\[[ \t\n]*\]/)
      has_nonempty_caps = (top_buf ~ /(^|[^a-zA-Z0-9_])caps[ \t\n]*:[ \t\n]*\[[^]]*[^ \t\n\]][^]]*\]/)
      printf "%d %d\n", has_empty_caps, has_nonempty_caps
    }
  ')"

  local has_empty_caps has_nonempty_caps
  read -r has_empty_caps has_nonempty_caps <<<"${check_result}"

  if [ "${has_empty_caps}" -ne 1 ] || [ "${has_nonempty_caps}" -ne 0 ]; then
    die "hermetic sample '${sample_name}' must declare empty top-level 'caps: []' in samples/${sample_name}/package.blood"
  fi

  local prod_deps_section
  prod_deps_section="$(printf '%s\n' "${stripped}" | awk '
    {
      line = $0
      if (!in_deps && line ~ /(^|[^a-zA-Z0-9_])deps[ \t]*:[ \t]*\[/) {
        in_deps = 1
        sub(/^.*deps[ \t]*:[ \t]*/, "", line)
      }
      if (in_deps) {
        n = length(line)
        for (i = 1; i <= n; i++) {
          ch = substr(line, i, 1)
          printf "%s", ch
          if (ch == "[") bracket++
          else if (ch == "]") {
            bracket--
            if (bracket <= 0) {
              in_deps = 0
              printf "\n"
              break
            }
          }
        }
        if (in_deps) printf "\n"
      }
    }
  ')"
  if printf '%s\n' "${prod_deps_section}" | grep -qE '(^|[^a-zA-Z0-9_])caps[[:space:]]*:[[:space:]]*\[[^]]*[^[:space:]][^]]*\]'; then
    die "hermetic sample '${sample_name}' production 'deps:' must not grant host caps in samples/${sample_name}/package.blood (use 'test_deps:' for temporal.testing)"
  fi

  if printf '%s\n' "${stripped}" | grep -qE '(^|[^a-zA-Z0-9_])allow_ffi[[:space:]]*:[[:space:]]*true([^a-zA-Z0-9_]|$)'; then
    die "hermetic sample '${sample_name}' must not declare 'allow_ffi: true' in samples/${sample_name}/package.blood"
  fi

  if printf '%s\n' "${stripped}" | grep -qE '(^|[^a-zA-Z0-9_])ffi[[:space:]]*:'; then
    die "hermetic sample '${sample_name}' must not declare 'ffi' in samples/${sample_name}/package.blood"
  fi

  if printf '%s\n' "${stripped}" | grep -qE '(^|[^a-zA-Z0-9_])allow_callbacks[[:space:]]*:[[:space:]]*\[[^]]*[^[:space:]][^]]*\]'; then
    die "hermetic sample '${sample_name}' must not declare 'allow_callbacks' in samples/${sample_name}/package.blood"
  fi
}

prepare_local_sdk_mirror() {
  local mirror_dir="$1"
  mkdir -p "${mirror_dir}/pkg"
  cp "${WORKSPACE_FILE}" "${mirror_dir}/workspace.blood"

  local tar_excludes=(
    --exclude='pkg/temporal.core/native/target'
    --exclude='pkg/temporal.core/native/sdk-rust'
  )
  # Exclude prebuilt native/lib unless --live is running against a checkout with
  # empty Ffi.archives (local prebuilt static bridge before archive publication).
  if [ "${MODE}" != "live" ] \
    || ! [ -d "${REPO_ROOT}/pkg/temporal.core/native/lib" ] \
    || ! grep -qE 'archives[[:space:]]*:[[:space:]]*\[[[:space:]]*\]' "${REPO_ROOT}/pkg/temporal.core/package.blood"; then
    tar_excludes+=(--exclude='pkg/temporal.core/native/lib')
  fi

  # Copy all SDK packages, excluding heavy Rust build/submodule/staged dirs.
  (
    cd "${REPO_ROOT}"
    tar -cf - "${tar_excludes[@]}" pkg
  ) | (cd "${mirror_dir}" && tar -xf -)

  git -C "${mirror_dir}" init -q -b main
  git -C "${mirror_dir}" config user.email "samples-ci@temporal-sdk-blood.local"
  git -C "${mirror_dir}" config user.name "Temporal Blood Samples CI"
  git -C "${mirror_dir}" add workspace.blood pkg
  git -C "${mirror_dir}" -c commit.gpgsign=false commit -q -m "local sdk mirror for standalone samples"
  git -C "${mirror_dir}" -c tag.gpgSign=false tag "v0.0.0-local"
}

prepare_isolated_sample() {
  local sample_name="$1"
  local mirror_dir="$2"
  local isolated_dir="$3"
  local pkg_cache_dir="$4"

  rm -rf "${isolated_dir}"
  mkdir -p "$(dirname "${isolated_dir}")"
  cp -R "${SAMPLES_DIR}/${sample_name}" "${isolated_dir}"
  rm -f "${isolated_dir}/package.lock"
  if [ -f "${LINT_CONFIG_FILE}" ]; then
    cp "${LINT_CONFIG_FILE}" "${isolated_dir}/blood-lint.json"
  fi

  # Rewrite only the SDK .Git source URL and tag to point at the local PR mirror.
  local rewrite_err
  if ! rewrite_err="$("${HARNESS_BIN}" rewrite-git-source "${isolated_dir}/package.blood" "file://${mirror_dir}" "v0.0.0-local" 2>&1)"; then
    printf '%s\n' "${rewrite_err}" >&2
    die "failed to rewrite .Git SDK source in ${isolated_dir}/package.blood"
  fi

  local lock_out
  if ! lock_out="$(
    cd "${isolated_dir}"
    unset BLOOD_OFFLINE
    export BLOOD_PKG_ALLOW_LOCAL=1
    if [ -n "${pkg_cache_dir}" ]; then
      export BLOOD_PKG_CACHE="${pkg_cache_dir}"
    fi
    blood pkg lock 2>&1
  )"; then
    printf '%s\n' "${lock_out}" >&2
    die "blood pkg lock failed for isolated standalone sample '${sample_name}'"
  fi
}

# Stage a runnable contract sample's workflow, activities, and test sources into a
# pure-Blood (caps: [], zero FFI) package excluding main.blood for hermetic verification.
prepare_pure_hermetic_stage() {
  local sample_name="$1"
  local mirror_dir="$2"
  local staged_dir="$3"
  local pkg_cache_dir="$4"

  rm -rf "${staged_dir}"
  mkdir -p "${staged_dir}"

  local src
  shopt -s nullglob
  for src in "${SAMPLES_DIR}/${sample_name}"/*.blood; do
    local base
    base="$(basename "${src}")"
    if [ "${base}" = "package.blood" ] || [ "${base}" = "main.blood" ]; then
      continue
    fi
    cp "${src}" "${staged_dir}/${base}"
  done
  shopt -u nullglob

  if [ -f "${LINT_CONFIG_FILE}" ]; then
    cp "${LINT_CONFIG_FILE}" "${staged_dir}/blood-lint.json"
  fi

  cat >"${staged_dir}/package.blood" <<EOF
Package {
    name: "samples.${sample_name}"
    version: "0.1.0"
    toolchain: "0.0.28"
    caps: []
    test_caps: [.Scheduler]
    deps: [
        Dep { name: "temporal", source: .Git { url: "file://${mirror_dir}", tag: "v0.0.0-local", path: "pkg/temporal" } },
    ]
    test_deps: [
        Dep { name: "temporal.worker", source: .Git { url: "file://${mirror_dir}", tag: "v0.0.0-local", path: "pkg/temporal.worker" }, caps: [.Scheduler] },
        Dep { name: "temporal.testing", source: .Git { url: "file://${mirror_dir}", tag: "v0.0.0-local", path: "pkg/temporal.testing" }, caps: [.Scheduler] },
    ]
}
EOF

  local lock_out
  if ! lock_out="$(
    cd "${staged_dir}"
    unset BLOOD_OFFLINE
    export BLOOD_PKG_ALLOW_LOCAL=1
    if [ -n "${pkg_cache_dir}" ]; then
      export BLOOD_PKG_CACHE="${pkg_cache_dir}"
    fi
    blood pkg lock 2>&1
  )"; then
    printf '%s\n' "${lock_out}" >&2
    die "blood pkg lock failed for pure-Blood hermetic stage of '${sample_name}'"
  fi
}

run_isolated_sample_test_lane() {
  local lane="$1"
  local sample_name="$2"
  local isolated_dir="$3"
  local pkg_cache_dir="$4"
  shift 4

  local output
  if ! output="$(
    cd "${isolated_dir}"
    export BLOOD_PKG_ALLOW_LOCAL=1
    if [ -n "${pkg_cache_dir}" ]; then
      export BLOOD_PKG_CACHE="${pkg_cache_dir}"
    fi
    blood test "$@" 2>&1
  )"; then
    printf '%s\n' "${output}" >&2
    die "${lane} tests failed for samples/${sample_name}"
  fi

  local summary
  summary="$(printf '%s\n' "${output}" | grep -E '^ok listed=[0-9]+ picked=[0-9]+' | tail -n 1 || true)"
  if [ -z "${summary}" ]; then
    printf '%s\n' "${output}" >&2
    die "${lane} tests for samples/${sample_name} did not produce a valid test summary"
  fi

  local picked executed passed failed refused cached
  picked="$(printf '%s\n' "${summary}" | sed -n 's/.*picked=\([0-9][0-9]*\).*/\1/p')"
  executed="$(printf '%s\n' "${summary}" | sed -n 's/.*executed=\([0-9][0-9]*\).*/\1/p')"
  passed="$(printf '%s\n' "${summary}" | sed -n 's/.*passed=\([0-9][0-9]*\).*/\1/p')"
  failed="$(printf '%s\n' "${summary}" | sed -n 's/.*failed=\([0-9][0-9]*\).*/\1/p')"
  refused="$(printf '%s\n' "${summary}" | sed -n 's/.*refused=\([0-9][0-9]*\).*/\1/p')"
  cached="$(printf '%s\n' "${summary}" | sed -n 's/.*cached=\([0-9][0-9]*\).*/\1/p')"
  cached="${cached:-0}"

  if [ "${picked:-0}" -lt 1 ] \
    || [ "${passed:-0}" -lt 1 ] \
    || [ "${failed:-0}" -ne 0 ] \
    || [ "${refused:-0}" -ne 0 ] \
    || [ $(( ${executed:-0} + cached )) -lt 1 ]; then
    printf '%s\n' "${output}" >&2
    die "${lane} tests for samples/${sample_name} did not execute/pass >= 1 test (${summary})"
  fi

  printf 'run-samples: %s samples/%s (%s)\n' "${lane}" "${sample_name}" "${summary}"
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
    --hermetic)
      set_mode "hermetic"
      shift
      ;;
    --live)
      set_mode "live"
      shift
      ;;
    --check)
      set_mode "check"
      shift
      ;;
    --list)
      set_mode "list"
      shift
      ;;
    --sample|--sample=*)
      if [ "$1" = "--sample" ]; then
        [ "$#" -ge 2 ] || usage_die "--sample requires a sample name"
        SAMPLE_FILTER="$2"
        shift 2
      else
        SAMPLE_FILTER="${1#--sample=}"
        shift
      fi
      case "${SAMPLE_FILTER}" in
        ""|-*|*/*|..|.)
          usage_die "invalid sample name: ${SAMPLE_FILTER}"
          ;;
      esac
      ;;
    --server|--server=*)
      if [ "$1" = "--server" ]; then
        [ "$#" -ge 2 ] || usage_die "--server requires an address"
        SERVER_ADDR="$2"
        shift 2
      else
        SERVER_ADDR="${1#--server=}"
        shift
      fi
      [ -n "${SERVER_ADDR}" ] || usage_die "--server address must not be empty"
      ;;
    --histories-dir|--histories-dir=*)
      if [ "$1" = "--histories-dir" ]; then
        [ "$#" -ge 2 ] || usage_die "--histories-dir requires a directory path"
        HISTORIES_DIR="$2"
        shift 2
      else
        HISTORIES_DIR="${1#--histories-dir=}"
        shift
      fi
      [ -n "${HISTORIES_DIR}" ] || usage_die "--histories-dir must not be empty"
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

MODE="${MODE:-hermetic}"

[ -d "${SAMPLES_DIR}" ] || die "samples directory does not exist: ${SAMPLES_DIR}"

MANIFESTS=()
if [ -n "${SAMPLE_FILTER}" ]; then
  TARGET_MANIFEST="${SAMPLES_DIR}/${SAMPLE_FILTER}/package.blood"
  [ -f "${TARGET_MANIFEST}" ] || die "sample '${SAMPLE_FILTER}' not found (missing samples/${SAMPLE_FILTER}/package.blood)"
  MANIFESTS=("${TARGET_MANIFEST}")
else
  shopt -s nullglob
  for manifest in "${SAMPLES_DIR}"/*/package.blood; do
    MANIFESTS+=("${manifest}")
  done
  shopt -u nullglob
fi

[ "${#MANIFESTS[@]}" -gt 0 ] || die "no sample packages found under ${SAMPLES_DIR}"

IFS=$'\n' MANIFESTS=($(printf '%s\n' "${MANIFESTS[@]}" | LC_ALL=C sort))
unset IFS

DISCOVERED_NAMES=()
DISCOVERED_PACKAGES=()
DISCOVERED_TIERS=()
HERMETIC_SAMPLES=()
LIVE_SAMPLES=()
CONTRACT_SAMPLES=()

if [ "${MODE}" != "list" ]; then
  resolve_sample_harness_bin
fi

for manifest in "${MANIFESTS[@]}"; do
  sample_dir="$(dirname "${manifest}")"
  sample_name="$(basename "${sample_dir}")"

  [ -s "${manifest}" ] || die "empty package manifest: samples/${sample_name}/package.blood"
  pkg_name="$(extract_package_name "${manifest}")"

  hermetic_tests=0
  live_tests=0
  has_contract=0
  if [ -f "${sample_dir}/expected.json" ]; then
    has_contract=1
  fi
  source_count=0
  bad_ns_file=""
  overlong_file=""

  shopt -s nullglob
  for src in "${sample_dir}"/*.blood; do
    src_base="$(basename "${src}")"
    if [ "${src_base}" = "package.blood" ]; then
      continue
    fi
    source_count=$((source_count + 1))
    line_count="$(wc -l < "${src}" | tr -d ' ')"
    if [ "${line_count}" -ge 1000 ] && [ -z "${overlong_file}" ]; then
      overlong_file="${src_base} (${line_count} lines)"
    fi
    if [ "${MODE}" != "list" ] && [ -z "${bad_ns_file}" ] \
      && ! strip_line_comments "${src}" | grep -E "^[[:space:]]*namespace[[:space:]]+samples\.${sample_name}([[:space:].]|$)" >/dev/null; then
      bad_ns_file="${src_base}"
    fi
    read -r file_hermetic file_live < <(count_tagged_tests_in_file "${src}")
    hermetic_tests=$((hermetic_tests + file_hermetic))
    live_tests=$((live_tests + file_live))
  done
  shopt -u nullglob

  is_live=0
  if [ "${live_tests}" -gt 0 ] || [ "${has_contract}" -eq 1 ]; then
    is_live=1
  fi

  if [ "${hermetic_tests}" -gt 0 ] && [ "${is_live}" -eq 1 ]; then
    tier="hermetic+live"
  elif [ "${hermetic_tests}" -gt 0 ]; then
    tier="hermetic"
  elif [ "${is_live}" -eq 1 ]; then
    tier="live"
  else
    tier="untagged"
  fi

  DISCOVERED_NAMES+=("${sample_name}")
  DISCOVERED_PACKAGES+=("${pkg_name:-<missing>}")
  DISCOVERED_TIERS+=("${tier}")

  if [ "${MODE}" = "list" ]; then
    continue
  fi

  expected_pkg="samples.${sample_name}"
  if [ "${pkg_name}" != "${expected_pkg}" ]; then
    die "sample '${sample_name}' package.blood must declare name: \"${expected_pkg}\" (found '${pkg_name:-<missing>}')"
  fi

  if [ "${source_count}" -eq 0 ]; then
    die "sample '${sample_name}' has no .blood source files besides package.blood"
  fi

  if [ -n "${overlong_file}" ]; then
    die "sample '${sample_name}' file ${overlong_file} exceeds the 1,000 LOC limit"
  fi

  if [ -n "${bad_ns_file}" ]; then
    die "file samples/${sample_name}/${bad_ns_file} must declare 'namespace samples.${sample_name}'"
  fi

  if [ "${hermetic_tests}" -eq 0 ]; then
    die "sample '${sample_name}' contains zero @tag(\"sample-hermetic\") tests (hermetic workflow tests are required)"
  fi

  if [ "${has_contract}" -ne 1 ]; then
    die "sample '${sample_name}' is missing samples/${sample_name}/expected.json (all samples must satisfy the runnable contract model)"
  fi

  validate_standalone_manifest "${sample_name}" "${sample_dir}" "${manifest}"
  validate_runnable_contract_sample "${sample_name}" "${sample_dir}" "${manifest}"
  CONTRACT_SAMPLES+=("${sample_name}")
  HERMETIC_SAMPLES+=("${sample_name}")
  LIVE_SAMPLES+=("${sample_name}")
done

if [ "${MODE}" = "list" ]; then
  for i in "${!DISCOVERED_NAMES[@]}"; do
    printf '%-20s %-28s %s\n' \
      "${DISCOVERED_NAMES[$i]}" \
      "${DISCOVERED_PACKAGES[$i]}" \
      "${DISCOVERED_TIERS[$i]}"
  done
  exit 0
fi

validate_workspace_manifest

if [ "${MODE}" = "check" ]; then
  printf 'run-samples: check passed (samples=%d, hermetic=%d, live=%d, contracts=%d)\n' \
    "${#DISCOVERED_NAMES[@]}" "${#HERMETIC_SAMPLES[@]}" "${#LIVE_SAMPLES[@]}" "${#CONTRACT_SAMPLES[@]}"
  exit 0
fi

command -v blood >/dev/null 2>&1 || die "blood is required on PATH for --${MODE} mode"
command -v git >/dev/null 2>&1 || die "git is required on PATH for --${MODE} mode"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/temporal-blood-samples.XXXXXX")"
MIRROR_DIR="${TMP_ROOT}/sdk-mirror"
WORK_DIR="${TMP_ROOT}/work"

if [ "${MODE}" = "hermetic" ]; then
  if [ "${#HERMETIC_SAMPLES[@]}" -eq 0 ]; then
    if [ -n "${SAMPLE_FILTER}" ]; then
      die "sample '${SAMPLE_FILTER}' has zero @tag(\"sample-hermetic\") tests"
    fi
    die "no hermetic (@tag(\"sample-hermetic\")) samples found under ${SAMPLES_DIR}"
  fi

  PKG_CACHE_DIR="${TMP_ROOT}/pkg-cache"
  mkdir -p "${PKG_CACHE_DIR}"
  prepare_local_sdk_mirror "${MIRROR_DIR}"

  for sample_name in "${HERMETIC_SAMPLES[@]}"; do
    isolated_dir="${WORK_DIR}/${sample_name}"
    prepare_pure_hermetic_stage "${sample_name}" "${MIRROR_DIR}" "${isolated_dir}" "${PKG_CACHE_DIR}"

    if ! check_out="$(
      cd "${isolated_dir}"
      export BLOOD_PKG_ALLOW_LOCAL=1
      export BLOOD_PKG_CACHE="${PKG_CACHE_DIR}"
      blood check --all-errors 2>&1
    )"; then
      printf '%s\n' "${check_out}" >&2
      die "blood check failed for standalone sample '${sample_name}'"
    fi

    if ! lint_out="$(
      cd "${isolated_dir}"
      export BLOOD_PKG_ALLOW_LOCAL=1
      export BLOOD_PKG_CACHE="${PKG_CACHE_DIR}"
      blood lint 2>&1
    )"; then
      printf '%s\n' "${lint_out}" >&2
      die "blood lint failed for standalone sample '${sample_name}'"
    fi
    if ! printf '%s\n' "${lint_out}" | grep -Fq "ok: 0 lint findings"; then
      printf '%s\n' "${lint_out}" >&2
      die "blood lint reported warnings or advice on standalone sample '${sample_name}' (expected 'ok: 0 lint findings')"
    fi
    printf 'run-samples: lint passed samples/%s (%s)\n' "${sample_name}" "${lint_out}"

    run_isolated_sample_test_lane "vm" "${sample_name}" "${isolated_dir}" "${PKG_CACHE_DIR}" --tag sample-hermetic --fail-fast
    run_isolated_sample_test_lane "release" "${sample_name}" "${isolated_dir}" "${PKG_CACHE_DIR}" --release --tag sample-hermetic --skip-tag property
  done

  printf 'run-samples: hermetic suite passed (samples=%d)\n' "${#HERMETIC_SAMPLES[@]}"
  exit 0
fi

# --live mode
if [ "${#LIVE_SAMPLES[@]}" -eq 0 ]; then
  if [ -n "${SAMPLE_FILTER}" ]; then
    die "sample '${SAMPLE_FILTER}' has neither expected.json nor @tag(\"sample-live\") tests"
  fi
  die "no live samples found under ${SAMPLES_DIR}"
fi

prepare_local_sdk_mirror "${MIRROR_DIR}"

for sample_name in "${LIVE_SAMPLES[@]}"; do
  isolated_dir="${WORK_DIR}/${sample_name}"
  # Leave pkg_cache_dir empty so temporal.core reuses/fetches its verified Ffi.archives tarball.
  prepare_isolated_sample "${sample_name}" "${MIRROR_DIR}" "${isolated_dir}" ""

  if ! check_out="$(
    cd "${isolated_dir}"
    export BLOOD_PKG_ALLOW_LOCAL=1
    blood check --all-errors 2>&1
  )"; then
    printf '%s\n' "${check_out}" >&2
    die "blood check failed for standalone live sample '${sample_name}'"
  fi

  if ! lint_out="$(
    cd "${isolated_dir}"
    export BLOOD_PKG_ALLOW_LOCAL=1
    blood lint 2>&1
  )"; then
    printf '%s\n' "${lint_out}" >&2
    die "blood lint failed for standalone live sample '${sample_name}'"
  fi
  if ! printf '%s\n' "${lint_out}" | grep -Fq "ok: 0 lint findings"; then
    printf '%s\n' "${lint_out}" >&2
    die "blood lint reported warnings or advice on standalone live sample '${sample_name}' (expected 'ok: 0 lint findings')"
  fi
  printf 'run-samples: lint passed samples/%s (%s)\n' "${sample_name}" "${lint_out}"

  command -v temporal >/dev/null 2>&1 || die "temporal CLI is required on PATH for live contract execution"
  sample_artifacts="${HISTORIES_DIR}/${sample_name}"
  live_args=(
    --sample-name "${sample_name}"
    --sample-dir "${isolated_dir}"
    --contract "${SAMPLES_DIR}/${sample_name}/expected.json"
    --artifacts-dir "${sample_artifacts}"
  )
  if [ -n "${SERVER_ADDR}" ]; then
    live_args+=(--server "${SERVER_ADDR}")
  fi
  "${HARNESS_BIN}" live "${live_args[@]}" \
    || die "live contract verification failed for samples/${sample_name} (artifacts: ${sample_artifacts})"
  printf 'run-samples: live contract passed samples/%s (artifacts=%s)\n' "${sample_name}" "${sample_artifacts}"
done

printf 'run-samples: live suite passed (samples=%d)\n' "${#LIVE_SAMPLES[@]}"
