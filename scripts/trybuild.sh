#!/usr/bin/env bash
# Automated compile-fail (`trybuild`) verification suite for temporal-sdk-blood.
#
# Scaffolds an isolated temporary Blood workspace containing a clean copy of
# `pkg/temporal` and `pkg/temporal.worker` (with test-only external deps stripped
# so execution is 100% offline), then checks every fixture under `tests/trybuild/`.
#
# Each fixture declares metadata via leading `// trybuild:` comments:
#   // trybuild: expect=pass|fail
#   // trybuild: caps=[]                       (optional; default: [])
#   // trybuild: deps=temporal,temporal.worker (optional; default: temporal)
#   // trybuild: diagnostic=<substring>        (required for expect=fail; repeatable)
#
# Usage:
#   bash scripts/trybuild.sh [--list] [--keep-tmp] [FILTER...]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FIXTURES_DIR="${REPO_ROOT}/tests/trybuild"
BLOOD="${BLOOD:-blood}"

LIST_ONLY=0
KEEP_TMP=0
VERBOSE=0
FILTERS=()

usage() {
  cat <<'EOF'
Usage: bash scripts/trybuild.sh [OPTIONS] [FILTER...]

Run the compile-fail (`trybuild`) suite under tests/trybuild/.

Options:
  --list       List discovered fixtures and exit without compiling
  --verbose    Print the first diagnostic line for every compile-fail case
  --keep-tmp   Preserve the temporary workspace directory for inspection
  -h, --help   Show this help message

Environment:
  BLOOD        Path to the Blood compiler binary (default: blood)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)
      LIST_ONLY=1
      shift
      ;;
    --verbose)
      VERBOSE=1
      shift
      ;;
    --keep-tmp)
      KEEP_TMP=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
    *)
      FILTERS+=("$1")
      shift
      ;;
  esac
done

if [[ ! -d "${FIXTURES_DIR}" ]]; then
  echo "error: fixtures directory not found: ${FIXTURES_DIR}" >&2
  exit 1
fi

FIXTURES=()
while IFS= read -r fixture; do
  [[ -n "${fixture}" ]] || continue
  rel="${fixture#"${FIXTURES_DIR}/"}"
  if [[ ${#FILTERS[@]} -gt 0 ]]; then
    matched=0
    for flt in "${FILTERS[@]}"; do
      if [[ "${rel}" == *"${flt}"* ]]; then
        matched=1
        break
      fi
    done
    [[ ${matched} -eq 1 ]] || continue
  fi
  FIXTURES+=("${fixture}")
done < <(find "${FIXTURES_DIR}" -type f -name '*.blood' | LC_ALL=C sort)

if [[ ${#FIXTURES[@]} -eq 0 ]]; then
  echo "error: no fixtures matched under ${FIXTURES_DIR}" >&2
  exit 1
fi

if [[ ${LIST_ONLY} -eq 1 ]]; then
  for fixture in "${FIXTURES[@]}"; do
    echo "${fixture#"${FIXTURES_DIR}/"}"
  done
  exit 0
fi

if ! command -v "${BLOOD}" >/dev/null 2>&1; then
  echo "error: Blood compiler '${BLOOD}' not found on PATH (set BLOOD=/path/to/blood)" >&2
  exit 1
fi

# Read the pinned toolchain version from workspace.blood.
TOOLCHAIN="$(sed -n 's/^[[:space:]]*toolchain:[[:space:]]*"\([^"]*\)".*/\1/p' "${REPO_ROOT}/workspace.blood" | head -n 1)"
if [[ -z "${TOOLCHAIN}" ]]; then
  echo "error: could not parse toolchain version from ${REPO_ROOT}/workspace.blood" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/temporal-blood-trybuild.XXXXXX")"
cleanup() {
  if [[ ${KEEP_TMP} -eq 1 ]]; then
    echo "note: preserved temp workspace at ${TMP_DIR}" >&2
  else
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

# Stage an isolated offline workspace with clean copies of pkg/temporal and pkg/temporal.worker.
mkdir -p "${TMP_DIR}/pkg" "${TMP_DIR}/trybuild_case"
cp -R "${REPO_ROOT}/pkg/temporal" "${TMP_DIR}/pkg/temporal"
cp -R "${REPO_ROOT}/pkg/temporal.worker" "${TMP_DIR}/pkg/temporal.worker"
find "${TMP_DIR}/pkg" -name '*_tests.blood' -delete
for pkg_manifest in "${TMP_DIR}"/pkg/*/package.blood; do
  grep -v 'test_deps:' "${pkg_manifest}" > "${pkg_manifest}.tmp"
  mv "${pkg_manifest}.tmp" "${pkg_manifest}"
done

cat > "${TMP_DIR}/workspace.blood" <<EOF
Workspace {
    toolchain: "${TOOLCHAIN}"
    members: ["pkg/temporal", "pkg/temporal.worker", "trybuild_case"]
}
EOF

write_case_manifest() {
  local caps="$1"
  local deps_csv="$2"
  local manifest="${TMP_DIR}/trybuild_case/package.blood"

  {
    echo 'Package {'
    echo '    name: "trybuild.case"'
    echo '    version: "0.1.0"'
    echo "    caps: ${caps}"
    echo '    deps: ['
    local IFS=','
    for dep in ${deps_csv}; do
      dep="${dep#"${dep%%[![:space:]]*}"}"
      dep="${dep%"${dep##*[![:space:]]}"}"
      [[ -n "${dep}" ]] || continue
      if [[ "${dep}" == "temporal.worker" ]]; then
        echo '        Dep { name: "temporal.worker", caps: [.Scheduler] },'
      else
        echo "        Dep { name: \"${dep}\" },"
      fi
    done
    echo '    ]'
    echo '}'
  } > "${manifest}"
}

TOTAL=0
PASSED=0
FAILED=0
PASS_BASELINES=0
COMPILE_FAIL_CASES=0

echo "Running temporal-sdk-blood trybuild suite (${#FIXTURES[@]} cases, toolchain ${TOOLCHAIN})..."

for fixture in "${FIXTURES[@]}"; do
  rel="${fixture#"${FIXTURES_DIR}/"}"
  TOTAL=$((TOTAL + 1))

  expect=""
  caps="[]"
  deps="temporal"
  diagnostics=()

  while IFS= read -r line; do
    case "${line}" in
      "// trybuild: expect="*)
        expect="${line#"// trybuild: expect="}"
        ;;
      "// trybuild: caps="*)
        caps="${line#"// trybuild: caps="}"
        ;;
      "// trybuild: deps="*)
        deps="${line#"// trybuild: deps="}"
        ;;
      "// trybuild: diagnostic="*)
        diagnostics+=("${line#"// trybuild: diagnostic="}")
        ;;
    esac
  done < "${fixture}"

  if [[ "${expect}" != "pass" && "${expect}" != "fail" ]]; then
    echo "FAIL  ${rel}: missing or invalid '// trybuild: expect=pass|fail' header"
    FAILED=$((FAILED + 1))
    continue
  fi

  if [[ "${expect}" == "fail" && ${#diagnostics[@]} -eq 0 ]]; then
    echo "FAIL  ${rel}: expect=fail fixture must declare at least one '// trybuild: diagnostic=' expectation"
    FAILED=$((FAILED + 1))
    continue
  fi

  write_case_manifest "${caps}" "${deps}"
  cp "${fixture}" "${TMP_DIR}/trybuild_case/main.blood"

  set +e
  output="$(cd "${TMP_DIR}" && "${BLOOD}" check --all-errors --format=compact trybuild_case 2>&1)"
  status=$?
  set -e

  if [[ "${expect}" == "pass" ]]; then
    PASS_BASELINES=$((PASS_BASELINES + 1))
    if [[ ${status} -eq 0 ]]; then
      echo "PASS  [baseline]     ${rel}"
      PASSED=$((PASSED + 1))
    else
      echo "FAIL  [baseline]     ${rel} (expected exit 0, got ${status})"
      printf '%s\n' "${output}" | sed 's/^/      /'
      FAILED=$((FAILED + 1))
    fi
  else
    COMPILE_FAIL_CASES=$((COMPILE_FAIL_CASES + 1))
    if [[ ${status} -eq 0 ]]; then
      echo "FAIL  [compile-fail] ${rel} (unexpectedly compiled cleanly)"
      FAILED=$((FAILED + 1))
      continue
    fi

    missing=()
    for expected_diag in "${diagnostics[@]}"; do
      if [[ "${output}" != *"${expected_diag}"* ]]; then
        missing+=("${expected_diag}")
      fi
    done

    if [[ ${#missing[@]} -eq 0 ]]; then
      echo "PASS  [compile-fail] ${rel}"
      if [[ ${VERBOSE} -eq 1 ]]; then
        printf '      %s\n' "$(printf '%s\n' "${output}" | head -n 1)"
      fi
      PASSED=$((PASSED + 1))
    else
      echo "FAIL  [compile-fail] ${rel} (missing expected diagnostic(s))"
      for m in "${missing[@]}"; do
        echo "      expected substring: ${m}"
      done
      echo "      actual compiler output:"
      printf '%s\n' "${output}" | sed 's/^/        /'
      FAILED=$((FAILED + 1))
    fi
  fi
done

echo ""
echo "Summary: ${PASSED}/${TOTAL} passed (${PASS_BASELINES} positive baselines, ${COMPILE_FAIL_CASES} compile-fail cases, ${FAILED} failed)"

if [[ ${FAILED} -ne 0 ]]; then
  exit 1
fi
