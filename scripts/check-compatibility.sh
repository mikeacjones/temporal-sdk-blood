#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

SUBMODULE_REL="third_party/sdk-rust"
ERROR_COUNT=0

usage() {
  cat <<'EOF'
Usage: scripts/check-compatibility.sh [--repo-root <dir>] [--help]

Hermetically verifies that COMPATIBILITY.md is linked from README.md, stays
in sync with live repository version pins, THIRD_PARTY_NOTICES.md uses valid
SPDX license identifiers and pinned submodule revisions, and repository
structural invariants hold:
  - Blood toolchain version vs .github/workflows/ci.yml and workspace.blood
  - SDK version vs pkg/temporal/package.blood and pkg/temporal.core/package.blood
  - third_party/sdk-rust commit prefix vs pinned git submodule commit
  - THIRD_PARTY_NOTICES.md SPDX license identifiers & pinned revision alignment
  - scripts/check-repo-invariants.sh when Blood sources are present under pkg/

Options:
  --repo-root <dir>  Check a specific repository directory (default: repo root).
  --help, -h         Print this help text.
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

record_error() {
  printf 'error: %s\n' "$*" >&2
  ERROR_COUNT=$((ERROR_COUNT + 1))
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo-root)
      [ "$#" -ge 2 ] || usage_die "--repo-root requires a directory path"
      REPO_ROOT="$2"
      shift 2
      ;;
    --repo-root=*)
      REPO_ROOT="${1#--repo-root=}"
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

[ -d "${REPO_ROOT}" ] || die "repository root does not exist: ${REPO_ROOT}"
REPO_ROOT="$(cd "${REPO_ROOT}" && pwd)"

COMPAT_FILE="${REPO_ROOT}/COMPATIBILITY.md"
README_FILE="${REPO_ROOT}/README.md"
NOTICES_FILE="${REPO_ROOT}/THIRD_PARTY_NOTICES.md"
CI_FILE="${REPO_ROOT}/.github/workflows/ci.yml"
WORKSPACE_FILE="${REPO_ROOT}/workspace.blood"
TEMPORAL_MANIFEST="${REPO_ROOT}/pkg/temporal/package.blood"
CORE_MANIFEST="${REPO_ROOT}/pkg/temporal.core/package.blood"

[ -s "${COMPAT_FILE}" ] || die "missing or empty COMPATIBILITY.md at ${COMPAT_FILE}"
[ -s "${README_FILE}" ] || die "missing or empty README.md at ${README_FILE}"
[ -s "${NOTICES_FILE}" ] || die "missing or empty THIRD_PARTY_NOTICES.md at ${NOTICES_FILE}"

# 1. Verify README.md links directly to COMPATIBILITY.md.
if ! grep -qE '\]\((\./)?COMPATIBILITY\.md([#?][^)]*)?\)|^[[:space:]]*\[[^]]+\]:[[:space:]]*(\./)?COMPATIBILITY\.md([#?][^[:space:]]*)?[[:space:]]*$' "${README_FILE}"; then
  record_error "README.md does not contain a Markdown link to COMPATIBILITY.md"
fi

# 2. Parse the active `main` row from COMPATIBILITY.md's SDK Release Matrix table.
matrix_row="$(
  awk '
    function trim(s) {
      sub(/^[ \t]+/, "", s)
      sub(/[ \t]+$/, "", s)
      return s
    }
    {
      gsub(/\r$/, "")
      if ($0 ~ /^##[ \t]+SDK Release Matrix[ \t]*$/) {
        in_section = 1
        next
      }
      if (in_section && $0 ~ /^##+[ \t]+/) {
        in_section = 0
      }
      if (!in_section || $0 !~ /^[ \t]*\|/) {
        next
      }
      if (!header_seen) {
        header_seen = 1
        next
      }
      if ($0 ~ /^[ \t]*\|[ \t:-]+\|/) {
        next
      }
      if (split($0, cols, /\|/) >= 6 && cols[2] ~ /(^|[^A-Za-z0-9_-])main([^A-Za-z0-9_-]|$)/) {
        found += 1
        row = trim(cols[2]) "\n" trim(cols[3]) "\n" trim(cols[4]) "\n" trim(cols[5]) "\n" trim(cols[6])
      }
    }
    END {
      if (found == 1) {
        print row
      } else if (found == 0) {
        print "ERR:MISSING"
      } else {
        print "ERR:AMBIGUOUS"
      }
    }
  ' "${COMPAT_FILE}"
)"

case "${matrix_row}" in
  ERR:MISSING)
    die "COMPATIBILITY.md is missing an active 'main' row in the '## SDK Release Matrix' table"
    ;;
  ERR:AMBIGUOUS)
    die "COMPATIBILITY.md contains multiple 'main' rows in the '## SDK Release Matrix' table"
    ;;
esac

{
  IFS= read -r col_sdk || true
  IFS= read -r col_blood || true
  IFS= read -r col_core || true
  IFS= read -r col_server || true
  IFS= read -r col_status || true
} <<<"${matrix_row}"

extract_backticked_semver() {
  printf '%s\n' "$1" \
    | grep -oE '`[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?`' \
    | head -n 1 \
    | tr -d '`' \
    || true
}

doc_sdk_version="$(extract_backticked_semver "${col_sdk}")"
doc_blood_version="$(extract_backticked_semver "${col_blood}")"
doc_sdk_rust_commit="$(printf '%s\n' "${col_core}" | grep -oE '`[0-9a-fA-F]{7,40}`' | head -n 1 | tr -d '`' || true)"

[ -n "${doc_sdk_version}" ] || die "failed to parse backticked SDK version from COMPATIBILITY.md main row: ${col_sdk}"
[ -n "${doc_blood_version}" ] || die "failed to parse backticked Blood toolchain version from COMPATIBILITY.md main row: ${col_blood}"
[ -n "${doc_sdk_rust_commit}" ] || die "failed to parse backticked third_party/sdk-rust commit (7-40 hex chars) from COMPATIBILITY.md main row: ${col_core}"

if [ -z "${col_server}" ]; then
  record_error "COMPATIBILITY.md main row is missing Temporal Server / CLI column value"
fi
if [ -z "${col_status}" ]; then
  record_error "COMPATIBILITY.md main row is missing Support Status column value"
fi

extract_manifest_field() {
  local manifest="$1"
  local key="$2"
  [ -s "${manifest}" ] || die "missing or empty manifest at ${manifest}"
  sed 's|//.*||' "${manifest}" \
    | sed -nE "s/^[[:space:]]*${key}[[:space:]]*:[[:space:]]*\"([^\"]+)\".*/\1/p" \
    | head -n 1
}

# 3. Verify Blood toolchain version against .github/workflows/ci.yml and workspace.blood.
[ -s "${CI_FILE}" ] || die "missing or empty CI workflow at ${CI_FILE}"
ci_blood_version="$(
  tr -d '\r' <"${CI_FILE}" \
    | sed -nE 's/#.*//; s/^[[:space:]]*BLOOD_VERSION[[:space:]]*:[[:space:]]*["'\'']?([^"'\''[:space:]]+)["'\'']?[[:space:]]*$/\1/p' \
    | head -n 1
)"
[ -n "${ci_blood_version}" ] || die "failed to parse BLOOD_VERSION from ${CI_FILE}"

if [ "${doc_blood_version}" != "${ci_blood_version}" ]; then
  record_error "Blood toolchain version drift: COMPATIBILITY.md has '${doc_blood_version}', .github/workflows/ci.yml has '${ci_blood_version}'"
fi

workspace_blood_version="$(extract_manifest_field "${WORKSPACE_FILE}" toolchain)"
[ -n "${workspace_blood_version}" ] || die "failed to parse toolchain version from ${WORKSPACE_FILE}"

if [ "${doc_blood_version}" != "${workspace_blood_version}" ]; then
  record_error "Blood toolchain version drift: COMPATIBILITY.md has '${doc_blood_version}', workspace.blood has '${workspace_blood_version}'"
fi

# 4. Verify SDK version against pkg/temporal/package.blood and pkg/temporal.core/package.blood.
temporal_pkg_version="$(extract_manifest_field "${TEMPORAL_MANIFEST}" version)"
[ -n "${temporal_pkg_version}" ] || die "failed to parse version from ${TEMPORAL_MANIFEST}"

if [ "${doc_sdk_version}" != "${temporal_pkg_version}" ]; then
  record_error "SDK version drift: COMPATIBILITY.md has '${doc_sdk_version}', pkg/temporal/package.blood has '${temporal_pkg_version}'"
fi

core_pkg_version="$(extract_manifest_field "${CORE_MANIFEST}" version)"
[ -n "${core_pkg_version}" ] || die "failed to parse version from ${CORE_MANIFEST}"

if [ "${doc_sdk_version}" != "${core_pkg_version}" ]; then
  record_error "SDK version drift: COMPATIBILITY.md has '${doc_sdk_version}', pkg/temporal.core/package.blood has '${core_pkg_version}'"
fi

# 5. Verify third_party/sdk-rust git submodule commit pin without requiring submodule init.
command -v git >/dev/null 2>&1 || die "git is required on PATH to verify ${SUBMODULE_REL} submodule pin"

pinned_sdk_rust_commit="$(
  git -C "${REPO_ROOT}" ls-files --stage -- "${SUBMODULE_REL}" 2>/dev/null \
    | awk '$1 == "160000" { print $2; exit }' \
    || true
)"

if ! printf '%s' "${pinned_sdk_rust_commit}" | grep -qE '^[0-9a-fA-F]{40}$'; then
  die "failed to resolve pinned gitlink commit for submodule ${SUBMODULE_REL} in ${REPO_ROOT}"
fi

doc_commit_lower="$(printf '%s' "${doc_sdk_rust_commit}" | tr '[:upper:]' '[:lower:]')"
pinned_commit_lower="$(printf '%s' "${pinned_sdk_rust_commit}" | tr '[:upper:]' '[:lower:]')"

case "${pinned_commit_lower}" in
  "${doc_commit_lower}"*) ;;
  *)
    record_error "third_party/sdk-rust commit drift: COMPATIBILITY.md has '${doc_sdk_rust_commit}', pinned submodule commit is '${pinned_sdk_rust_commit}'"
    ;;
esac

# If the submodule working tree is initialized, ensure its checked-out HEAD has not drifted either.
SUBMODULE_DIR="${REPO_ROOT}/${SUBMODULE_REL}"
if [ -e "${SUBMODULE_DIR}/.git" ]; then
  checked_out_commit="$(git -C "${SUBMODULE_DIR}" rev-parse HEAD 2>/dev/null || true)"
  if ! printf '%s' "${checked_out_commit}" | grep -qE '^[0-9a-fA-F]{40}$'; then
    record_error "failed to resolve checked-out HEAD in initialized submodule ${SUBMODULE_REL}"
  else
    checked_out_lower="$(printf '%s' "${checked_out_commit}" | tr '[:upper:]' '[:lower:]')"
    if [ "${checked_out_lower}" != "${pinned_commit_lower}" ]; then
      record_error "third_party/sdk-rust working tree drift: checked-out HEAD is '${checked_out_commit}', pinned gitlink is '${pinned_sdk_rust_commit}'"
    fi
  fi
fi

# 6. Verify THIRD_PARTY_NOTICES.md uses valid SPDX license identifiers and matching pinned revision.
notices_errors="$(
  awk -v pinned="${pinned_commit_lower}" '
    BEGIN {
      valid_csv = "MIT,MIT-0,Apache-2.0,BSD-2-Clause,BSD-3-Clause,BSD-2-Clause-Patent,BSL-1.0,ISC,Zlib,MPL-2.0,CC0-1.0,CC-BY-4.0,Unlicense,0BSD,PostgreSQL,OpenSSL,NCSA,EPL-2.0,Unicode-3.0,Unicode-DFS-2016,CDLA-Permissive-2.0,LGPL-2.1-only,LGPL-2.1-or-later,LGPL-3.0-only,LGPL-3.0-or-later,GPL-2.0-only,GPL-2.0-or-later,GPL-3.0-only,GPL-3.0-or-later,AGPL-3.0-only,AGPL-3.0-or-later"
      n_valid = split(valid_csv, arr, ",")
      for (i = 1; i <= n_valid; i++) {
        spdx_id[arr[i]] = 1
      }
      exc_csv = "LLVM-exception,Classpath-exception-2.0,GCC-exception-3.1,Autoconf-exception-3.0"
      n_exc = split(exc_csv, earr, ",")
      for (i = 1; i <= n_exc; i++) {
        spdx_exc[earr[i]] = 1
      }
      license_count = 0
      pinned_count = 0
    }
    function trim(s) {
      sub(/^[ \t\r\n]+/, "", s)
      sub(/[ \t\r\n]+$/, "", s)
      return s
    }
    function is_spdx_id(tok) {
      if (tok in spdx_id) return 1
      if (tok ~ /^(DocumentRef-[A-Za-z0-9.-]+:)?LicenseRef-[A-Za-z0-9.-]+$/) return 1
      return 0
    }
    # SPDX Annex D ABNF 4-state finite automaton:
    #   EXPECT_OPERAND -> "(" (depth++) | <simple-id> -> AFTER_SIMPLE
    #   AFTER_SIMPLE   -> "WITH" -> EXPECT_EXCEPTION | ("AND"|"OR") -> EXPECT_OPERAND | ")" (depth--) -> AFTER_COMPOUND
    #   EXPECT_EXCEPTION -> <exception-id> -> AFTER_COMPOUND
    #   AFTER_COMPOUND -> ("AND"|"OR") -> EXPECT_OPERAND | ")" (depth--) -> AFTER_COMPOUND
    function validate_spdx_expr(raw,    expr, n, i, tok, state, depth, ch, spaced, toks) {
      expr = trim(raw)
      if (expr ~ /^`[^`]+`$/) {
        expr = substr(expr, 2, length(expr) - 2)
      }
      expr = trim(expr)
      if (expr == "") return 0
      # Pad parentheses with spaces for tokenization
      spaced = ""
      for (i = 1; i <= length(expr); i++) {
        ch = substr(expr, i, 1)
        if (ch == "(" || ch == ")") {
          spaced = spaced " " ch " "
        } else {
          spaced = spaced ch
        }
      }
      n = split(trim(spaced), toks, /[ \t]+/)
      if (n == 0) return 0
      state = "EXPECT_OPERAND"
      depth = 0
      for (i = 1; i <= n; i++) {
        tok = toks[i]
        if (state == "EXPECT_OPERAND") {
          if (tok == "(") {
            depth++
          } else if (is_spdx_id(tok)) {
            state = "AFTER_SIMPLE"
          } else {
            return 0
          }
        } else if (state == "AFTER_SIMPLE") {
          if (tok == "WITH") {
            state = "EXPECT_EXCEPTION"
          } else if (tok == "AND" || tok == "OR") {
            state = "EXPECT_OPERAND"
          } else if (tok == ")" && depth > 0) {
            depth--
            state = "AFTER_COMPOUND"
          } else {
            return 0
          }
        } else if (state == "EXPECT_EXCEPTION") {
          if (tok in spdx_exc) {
            state = "AFTER_COMPOUND"
          } else {
            return 0
          }
        } else if (state == "AFTER_COMPOUND") {
          if (tok == "AND" || tok == "OR") {
            state = "EXPECT_OPERAND"
          } else if (tok == ")" && depth > 0) {
            depth--
            state = "AFTER_COMPOUND"
          } else {
            return 0
          }
        } else {
          return 0
        }
      }
      return (depth == 0 && (state == "AFTER_SIMPLE" || state == "AFTER_COMPOUND"))
    }
    {
      gsub(/\r$/, "")
      if ($0 ~ /^[ \t]*-[ \t]*\*\*License:\*\*/) {
        license_count++
        val = $0
        sub(/^[ \t]*-[ \t]*\*\*License:\*\*[ \t]*/, "", val)
        val = trim(val)
        if (!validate_spdx_expr(val)) {
          printf "THIRD_PARTY_NOTICES.md:%d: invalid SPDX license expression '\''%s'\'' (use canonical SPDX IDs such as MIT or Apache-2.0)\n", NR, val
        }
      }
      if ($0 ~ /^[ \t]*-[ \t]*\*\*Pinned Revision:\*\*/) {
        pinned_count++
        raw_rev = $0
        sub(/^[ \t]*-[ \t]*\*\*Pinned Revision:\*\*[ \t]*/, "", raw_rev)
        raw_rev = trim(raw_rev)
        if (raw_rev !~ /^`[0-9a-fA-F]+`$/ || length(raw_rev) < 9 || length(raw_rev) > 42) {
          printf "THIRD_PARTY_NOTICES.md:%d: failed to parse backticked Pinned Revision hex commit\n", NR
        } else {
          rev = tolower(substr(raw_rev, 2, length(raw_rev) - 2))
          if (index(pinned, rev) != 1) {
            printf "THIRD_PARTY_NOTICES.md:%d: Pinned Revision '\''%s'\'' does not match third_party/sdk-rust gitlink '\''%s'\''\n", NR, rev, pinned
          }
        }
      }
    }
    END {
      if (license_count == 0) {
        printf "THIRD_PARTY_NOTICES.md contains no '\''- **License:**'\'' entries\n"
      }
      if (pinned_count == 0) {
        printf "THIRD_PARTY_NOTICES.md contains no '\''- **Pinned Revision:**'\'' entries\n"
      }
    }
  ' "${NOTICES_FILE}"
)"

if [ -n "${notices_errors}" ]; then
  while IFS= read -r line; do
    [ -n "${line}" ] && record_error "${line}"
  done <<<"${notices_errors}"
fi

# 7. Run repository structural invariants when Blood source packages are present.
INVARIANTS_SCRIPT="${SCRIPT_DIR}/check-repo-invariants.sh"
if [ -f "${INVARIANTS_SCRIPT}" ] && [ -f "${REPO_ROOT}/pkg/temporal/activation.blood" ]; then
  if ! bash "${INVARIANTS_SCRIPT}" --repo-root "${REPO_ROOT}" >/dev/null; then
    record_error "repository structural invariants failed (see scripts/check-repo-invariants.sh output above)"
  fi
fi

if [ "${ERROR_COUNT}" -gt 0 ]; then
  exit 1
fi

printf 'check-compatibility: passed (sdk=%s, blood=%s, sdk-rust=%s)\n' \
  "${doc_sdk_version}" "${doc_blood_version}" "${pinned_sdk_rust_commit}"
