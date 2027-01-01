#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CHECK_COMPAT="${REPO_ROOT}/scripts/check-compatibility.sh"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/temporal-check-compatibility-test.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# Poisoned blood and cargo shims prove check-compatibility.sh stays strictly hermetic.
POISON_BIN="${TMP_ROOT}/poison-bin"
TOOL_SENTINEL="${TMP_ROOT}/forbidden-tool-invoked"
mkdir -p "${POISON_BIN}"
for forbidden in blood cargo rustc; do
  cat >"${POISON_BIN}/${forbidden}" <<EOF
#!/usr/bin/env bash
touch "${TOOL_SENTINEL}"
printf 'ERROR: %s must not be invoked by check-compatibility.sh\n' "${forbidden}" >&2
exit 99
EOF
  chmod +x "${POISON_BIN}/${forbidden}"
done
export PATH="${POISON_BIN}:${PATH}"

PASS_COUNT=0

fail_test() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

pass_test() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$*"
}

assert_exit_code_and_stderr() {
  local label="$1"
  local expected_code="$2"
  local expected_pattern="$3"
  shift 3

  local stderr_file="${TMP_ROOT}/stderr.log"
  local rc=0
  "$@" >/dev/null 2>"${stderr_file}" || rc=$?
  if { [ "${expected_code}" = "nonzero" ] && [ "${rc}" -eq 0 ]; } \
    || { [ "${expected_code}" != "nonzero" ] && [ "${rc}" -ne "${expected_code}" ]; }; then
    printf '%s\n' '--- captured stderr ---' >&2
    cat "${stderr_file}" >&2
    printf '%s\n' '-----------------------' >&2
    fail_test "${label}: expected exit code ${expected_code}, got ${rc}"
  fi
  if ! grep -qiE -- "${expected_pattern}" "${stderr_file}"; then
    printf '%s\n' '--- captured stderr ---' >&2
    cat "${stderr_file}" >&2
    printf '%s\n' '-----------------------' >&2
    fail_test "${label}: stderr did not match pattern '${expected_pattern}'"
  fi
  pass_test "${label}"
}

assert_fails_with() {
  local label="$1"
  local expected_pattern="$2"
  shift 2
  assert_exit_code_and_stderr "${label}" nonzero "${expected_pattern}" "$@"
}

replace_in_file() {
  local file="$1" needle="$2" replacement="$3"
  local tmp="${file}.tmp.$$"
  [ -n "${needle}" ] || fail_test "replace_in_file: needle must not be empty"
  NEEDLE="${needle}" REPLACEMENT="${replacement}" awk '
    {
      out = ""; rest = $0
      while ((idx = index(rest, ENVIRON["NEEDLE"])) > 0) {
        out = out substr(rest, 1, idx - 1) ENVIRON["REPLACEMENT"]
        rest = substr(rest, idx + length(ENVIRON["NEEDLE"]))
        count += 1
      }
      print out rest
    }
    END { if (count == 0) exit 3 }
  ' "${file}" >"${tmp}" || { rm -f "${tmp}"; fail_test "replace_in_file failed for '${needle}' in ${file}"; }
  mv -f "${tmp}" "${file}"
}

insert_after_main_row() {
  local file="$1" row="$2"
  local tmp="${file}.tmp.$$"
  ROW="${row}" awk '
    {
      print $0
      if ($0 ~ /^##[ \t]+SDK Release Matrix[ \t]*$/) { in_section = 1; next }
      if (in_section && $0 ~ /^##+[ \t]+/) { in_section = 0 }
      if (in_section && $0 ~ /^[ \t]*\|/ && split($0, cols, /\|/) >= 6 && cols[2] ~ /(^|[^A-Za-z0-9_-])main([^A-Za-z0-9_-]|$)/) {
        print ENVIRON["ROW"]
        inserted += 1
      }
    }
    END { if (inserted != 1) exit 3 }
  ' "${file}" >"${tmp}" || { rm -f "${tmp}"; fail_test "insert_after_main_row failed in ${file}"; }
  mv -f "${tmp}" "${file}"
}

bump_semver_patch() {
  printf '%s' "$1" | awk -F. '{ sub(/[-+].*$/, "", $3); printf "%s.%s.%d", $1, $2, ($3 + 1) }'
}

PINNED_SDK_VERSION="$(
  sed 's|//.*||' "${REPO_ROOT}/pkg/temporal/package.blood" \
    | sed -nE 's/^[[:space:]]*version[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' \
    | head -n 1
)"
[ -n "${PINNED_SDK_VERSION}" ] || fail_test "failed to read pinned SDK version from pkg/temporal/package.blood"

PINNED_BLOOD_VERSION="$(
  tr -d '\r' <"${REPO_ROOT}/.github/workflows/ci.yml" \
    | sed -nE 's/#.*//; s/^[[:space:]]*BLOOD_VERSION[[:space:]]*:[[:space:]]*["'\'']?([^"'\''[:space:]]+)["'\'']?[[:space:]]*$/\1/p' \
    | head -n 1
)"
[ -n "${PINNED_BLOOD_VERSION}" ] || fail_test "failed to read pinned BLOOD_VERSION from .github/workflows/ci.yml"

PINNED_COMMIT="$(
  git -C "${REPO_ROOT}" ls-files --stage -- third_party/sdk-rust \
    | awk '$1 == "160000" { print $2; exit }'
)"
[ -n "${PINNED_COMMIT}" ] || fail_test "failed to read pinned third_party/sdk-rust commit from live repo"

DRIFTED_SDK_VERSION="$(bump_semver_patch "${PINNED_SDK_VERSION}")"
DRIFTED_BLOOD_VERSION="$(bump_semver_patch "${PINNED_BLOOD_VERSION}")"
SDK_LOOKALIKE="${PINNED_SDK_VERSION}0"
BLOOD_LOOKALIKE="${PINNED_BLOOD_VERSION}0"
SHORT_INVALID_COMMIT="$(printf '%s' "${PINNED_COMMIT}" | cut -c1-4)"
DRIFTED_COMMIT="deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
DRIFTED_COMMIT_PREFIX="$(printf '%s' "${DRIFTED_COMMIT}" | cut -c1-8)"

# Build an isolated git fixture repository with an uninitialized submodule gitlink
# (matching CI checkouts that omit `submodules: recursive`).
make_fixture_repo() {
  local fixture="$1"
  local gitlink_commit="${2:-${PINNED_COMMIT}}"

  mkdir -p "${fixture}/scripts" \
    "${fixture}/.github/workflows" \
    "${fixture}/pkg/temporal" \
    "${fixture}/pkg/temporal.core"

  cp "${CHECK_COMPAT}" "${fixture}/scripts/check-compatibility.sh"
  chmod +x "${fixture}/scripts/check-compatibility.sh"
  cp "${REPO_ROOT}/COMPATIBILITY.md" "${fixture}/COMPATIBILITY.md"
  cp "${REPO_ROOT}/README.md" "${fixture}/README.md"
  cp "${REPO_ROOT}/THIRD_PARTY_NOTICES.md" "${fixture}/THIRD_PARTY_NOTICES.md"
  cp "${REPO_ROOT}/.github/workflows/ci.yml" "${fixture}/.github/workflows/ci.yml"
  cp "${REPO_ROOT}/workspace.blood" "${fixture}/workspace.blood"
  cp "${REPO_ROOT}/pkg/temporal/package.blood" "${fixture}/pkg/temporal/package.blood"
  cp "${REPO_ROOT}/pkg/temporal.core/package.blood" "${fixture}/pkg/temporal.core/package.blood"

  git -C "${fixture}" init -q
  git -C "${fixture}" config user.email "compat-test@temporal-sdk-blood.local"
  git -C "${fixture}" config user.name "Compatibility Test"
  git -C "${fixture}" add \
    COMPATIBILITY.md \
    README.md \
    THIRD_PARTY_NOTICES.md \
    .github/workflows/ci.yml \
    workspace.blood \
    pkg/temporal/package.blood \
    pkg/temporal.core/package.blood \
    scripts/check-compatibility.sh
  git -C "${fixture}" update-index --add --cacheinfo "160000,${gitlink_commit},third_party/sdk-rust"
  git -C "${fixture}" -c commit.gpgsign=false commit -q -m "fixture snapshot"
}

# 1. --help exits 0 cleanly without invoking blood/cargo/rustc.
bash "${CHECK_COMPAT}" --help >/dev/null \
  || fail_test "--help failed"
pass_test "--help exits 0 cleanly"

# 2. Live repository passes check-compatibility.sh hermetically.
live_out="$(bash "${CHECK_COMPAT}")" \
  || fail_test "check-compatibility.sh failed on live repo"
printf '%s\n' "${live_out}" | grep -Fq "sdk=${PINNED_SDK_VERSION}, blood=${PINNED_BLOOD_VERSION}, sdk-rust=${PINNED_COMMIT}" \
  || fail_test "unexpected live output: ${live_out}"
pass_test "live repository passes check-compatibility.sh hermetically"

# 3. Unknown CLI flag exits 2 with clear stderr.
assert_exit_code_and_stderr \
  "unknown CLI flag exits 2" \
  2 \
  "unknown argument" \
  bash "${CHECK_COMPAT}" --not-a-real-flag

# 4. Isolated fixture with uninitialized submodule gitlink passes (CI checkout parity).
CLEAN_FIXTURE="${TMP_ROOT}/fixture-clean"
make_fixture_repo "${CLEAN_FIXTURE}"
bash "${CLEAN_FIXTURE}/scripts/check-compatibility.sh" >/dev/null \
  || fail_test "untampered fixture with uninitialized submodule failed"
bash "${CHECK_COMPAT}" --repo-root "${CLEAN_FIXTURE}" >/dev/null \
  || fail_test "--repo-root against untampered fixture failed"
pass_test "fixture with uninitialized submodule gitlink passes (direct and --repo-root)"

# 5. Short commit prefix (8 hex chars) and historical release rows in COMPATIBILITY.md pass.
PREFIX_FIXTURE="${TMP_ROOT}/fixture-prefix"
make_fixture_repo "${PREFIX_FIXTURE}"
SHORT_PREFIX="$(printf '%s' "${PINNED_COMMIT}" | cut -c1-8)"
replace_in_file "${PREFIX_FIXTURE}/COMPATIBILITY.md" "${PINNED_COMMIT}" "${SHORT_PREFIX}"
HISTORICAL_ROW='| `0.0.9` (`v0.0.9`) | `0.0.24` | `temporalio-sdk-core` `0.12.0` (`11111111`) | `1.26.0` | `EOL` |'
insert_after_main_row "${PREFIX_FIXTURE}/COMPATIBILITY.md" "${HISTORICAL_ROW}"
bash "${CHECK_COMPAT}" --repo-root "${PREFIX_FIXTURE}" >/dev/null \
  || fail_test "short commit prefix + historical row fixture failed"
pass_test "short commit prefix (8 hex chars) and historical release rows pass"

# 6. Negative: missing COMPATIBILITY.md fails non-zero.
MISSING_COMPAT="${TMP_ROOT}/fixture-missing-compat"
make_fixture_repo "${MISSING_COMPAT}"
rm -f "${MISSING_COMPAT}/COMPATIBILITY.md"
assert_fails_with \
  "missing COMPATIBILITY.md fails" \
  "missing or empty COMPATIBILITY\.md" \
  bash "${CHECK_COMPAT}" --repo-root "${MISSING_COMPAT}"

# 7. Negative: README.md without Markdown link to COMPATIBILITY.md fails non-zero.
UNLINKED_README="${TMP_ROOT}/fixture-unlinked-readme"
make_fixture_repo "${UNLINKED_README}"
cat >"${UNLINKED_README}/README.md" <<'EOF'
# Temporal Blood SDK

Plain text mention of `COMPATIBILITY.md` without an actual Markdown link must fail.
EOF
assert_fails_with \
  "README.md missing Markdown link to COMPATIBILITY.md fails" \
  "README\.md does not contain a Markdown link to COMPATIBILITY\.md" \
  bash "${CHECK_COMPAT}" --repo-root "${UNLINKED_README}"

# 8. Negative: Blood version drift in .github/workflows/ci.yml fails non-zero.
DRIFT_CI_BLOOD="${TMP_ROOT}/fixture-drift-ci-blood"
make_fixture_repo "${DRIFT_CI_BLOOD}"
replace_in_file "${DRIFT_CI_BLOOD}/.github/workflows/ci.yml" "BLOOD_VERSION: \"${PINNED_BLOOD_VERSION}\"" "BLOOD_VERSION: \"${DRIFTED_BLOOD_VERSION}\""
assert_fails_with \
  "Blood toolchain drift in ci.yml fails" \
  "Blood toolchain version drift.*ci\.yml" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_CI_BLOOD}"

# 9. Negative: Blood version drift in workspace.blood fails non-zero.
DRIFT_WS_BLOOD="${TMP_ROOT}/fixture-drift-ws-blood"
make_fixture_repo "${DRIFT_WS_BLOOD}"
replace_in_file "${DRIFT_WS_BLOOD}/workspace.blood" "toolchain: \"${PINNED_BLOOD_VERSION}\"" "toolchain: \"${DRIFTED_BLOOD_VERSION}\""
assert_fails_with \
  "Blood toolchain drift in workspace.blood fails" \
  "Blood toolchain version drift.*workspace\.blood" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_WS_BLOOD}"

# 10. Negative: Blood version drift in COMPATIBILITY.md (including suffix lookalike) fails non-zero.
DRIFT_DOC_BLOOD="${TMP_ROOT}/fixture-drift-doc-blood"
make_fixture_repo "${DRIFT_DOC_BLOOD}"
replace_in_file "${DRIFT_DOC_BLOOD}/COMPATIBILITY.md" "| \`${PINNED_BLOOD_VERSION}\` |" "| \`${BLOOD_LOOKALIKE}\` |"
assert_fails_with \
  "Blood toolchain drift in COMPATIBILITY.md (suffix lookalike ${BLOOD_LOOKALIKE}) fails" \
  "Blood toolchain version drift" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_DOC_BLOOD}"

# 11. Negative: SDK version drift in pkg/temporal/package.blood fails non-zero.
DRIFT_TEMPORAL_VER="${TMP_ROOT}/fixture-drift-temporal-ver"
make_fixture_repo "${DRIFT_TEMPORAL_VER}"
replace_in_file "${DRIFT_TEMPORAL_VER}/pkg/temporal/package.blood" "version: \"${PINNED_SDK_VERSION}\"" "version: \"${DRIFTED_SDK_VERSION}\""
assert_fails_with \
  "SDK version drift in pkg/temporal/package.blood fails" \
  "SDK version drift.*pkg/temporal/package\.blood" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_TEMPORAL_VER}"

# 12. Negative: SDK version drift in pkg/temporal.core/package.blood fails non-zero.
DRIFT_CORE_VER="${TMP_ROOT}/fixture-drift-core-ver"
make_fixture_repo "${DRIFT_CORE_VER}"
replace_in_file "${DRIFT_CORE_VER}/pkg/temporal.core/package.blood" "version: \"${PINNED_SDK_VERSION}\"" "version: \"${DRIFTED_SDK_VERSION}\""
assert_fails_with \
  "SDK version drift in pkg/temporal.core/package.blood fails" \
  "SDK version drift.*pkg/temporal\.core/package\.blood" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_CORE_VER}"

# 13. Negative: SDK version drift in COMPATIBILITY.md (including suffix lookalike) fails non-zero.
DRIFT_DOC_SDK="${TMP_ROOT}/fixture-drift-doc-sdk"
make_fixture_repo "${DRIFT_DOC_SDK}"
replace_in_file "${DRIFT_DOC_SDK}/COMPATIBILITY.md" "| \`${PINNED_SDK_VERSION}\` (\`main\`) |" "| \`${SDK_LOOKALIKE}\` (\`main\`) |"
assert_fails_with \
  "SDK version drift in COMPATIBILITY.md (suffix lookalike ${SDK_LOOKALIKE}) fails" \
  "SDK version drift" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_DOC_SDK}"

# 14. Negative: third_party/sdk-rust gitlink commit drift fails non-zero.
DRIFT_GITLINK="${TMP_ROOT}/fixture-drift-gitlink"
make_fixture_repo "${DRIFT_GITLINK}" "${DRIFTED_COMMIT}"
assert_fails_with \
  "third_party/sdk-rust gitlink commit drift fails" \
  "third_party/sdk-rust commit drift" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_GITLINK}"

# 15. Negative: third_party/sdk-rust commit drift in COMPATIBILITY.md fails non-zero.
DRIFT_DOC_COMMIT="${TMP_ROOT}/fixture-drift-doc-commit"
make_fixture_repo "${DRIFT_DOC_COMMIT}"
replace_in_file "${DRIFT_DOC_COMMIT}/COMPATIBILITY.md" "${PINNED_COMMIT}" "${DRIFTED_COMMIT_PREFIX}"
assert_fails_with \
  "third_party/sdk-rust commit prefix drift in COMPATIBILITY.md fails" \
  "third_party/sdk-rust commit drift" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_DOC_COMMIT}"

# 16. Negative: too-short (<7 hex chars) commit prefix in COMPATIBILITY.md fails non-zero.
SHORT_DOC_COMMIT="${TMP_ROOT}/fixture-short-doc-commit"
make_fixture_repo "${SHORT_DOC_COMMIT}"
replace_in_file "${SHORT_DOC_COMMIT}/COMPATIBILITY.md" "${PINNED_COMMIT}" "${SHORT_INVALID_COMMIT}"
assert_fails_with \
  "too-short commit prefix in COMPATIBILITY.md fails" \
  "failed to parse backticked third_party/sdk-rust commit" \
  bash "${CHECK_COMPAT}" --repo-root "${SHORT_DOC_COMMIT}"

# 17. Negative: malformed 4-segment dotted or invalid-suffix SemVer in COMPATIBILITY.md fails non-zero.
MALFORMED_SEMVER_DOC="${TMP_ROOT}/fixture-malformed-semver-doc"
make_fixture_repo "${MALFORMED_SEMVER_DOC}"
replace_in_file "${MALFORMED_SEMVER_DOC}/COMPATIBILITY.md" "| \`${PINNED_SDK_VERSION}\` (\`main\`) |" "| \`${PINNED_SDK_VERSION}.4\` (\`main\`) |"
assert_fails_with \
  "4-segment non-SemVer (${PINNED_SDK_VERSION}.4) in COMPATIBILITY.md fails" \
  "failed to parse backticked SDK version" \
  bash "${CHECK_COMPAT}" --repo-root "${MALFORMED_SEMVER_DOC}"

MALFORMED_SUFFIX_DOC="${TMP_ROOT}/fixture-malformed-suffix-doc"
make_fixture_repo "${MALFORMED_SUFFIX_DOC}"
replace_in_file "${MALFORMED_SUFFIX_DOC}/COMPATIBILITY.md" "| \`${PINNED_BLOOD_VERSION}\` |" "| \`${PINNED_BLOOD_VERSION}-alpha.!!!\` |"
assert_fails_with \
  "malformed SemVer pre-release suffix (${PINNED_BLOOD_VERSION}-alpha.!!!) in COMPATIBILITY.md fails" \
  "failed to parse backticked Blood toolchain version" \
  bash "${CHECK_COMPAT}" --repo-root "${MALFORMED_SUFFIX_DOC}"

# 18. Negative: initialized third_party/sdk-rust submodule checked out at a drifted commit fails non-zero.
DRIFT_SUB_HEAD="${TMP_ROOT}/fixture-drift-sub-head"
make_fixture_repo "${DRIFT_SUB_HEAD}"
mkdir -p "${DRIFT_SUB_HEAD}/third_party/sdk-rust"
git -C "${DRIFT_SUB_HEAD}/third_party/sdk-rust" init -q
git -C "${DRIFT_SUB_HEAD}/third_party/sdk-rust" config user.email "compat-test@temporal-sdk-blood.local"
git -C "${DRIFT_SUB_HEAD}/third_party/sdk-rust" config user.name "Compatibility Test"
printf 'drifted\n' >"${DRIFT_SUB_HEAD}/third_party/sdk-rust/README.md"
git -C "${DRIFT_SUB_HEAD}/third_party/sdk-rust" add README.md
git -C "${DRIFT_SUB_HEAD}/third_party/sdk-rust" -c commit.gpgsign=false commit -q -m "drifted submodule commit"
assert_fails_with \
  "initialized third_party/sdk-rust working tree HEAD drift fails" \
  "working tree drift" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_SUB_HEAD}"

# 19. Positive regression: a Markdown table mentioning `main` in column 1 under a `###` subsection
#     below `## SDK Release Matrix` must not trigger ERR:AMBIGUOUS.
SUBSECTION_TABLE_FIXTURE="${TMP_ROOT}/fixture-subsection-table"
make_fixture_repo "${SUBSECTION_TABLE_FIXTURE}"
awk '
  {
    print $0
    if ($0 ~ /^##[ \t]+SDK Release Matrix[ \t]*$/) { in_matrix = 1; next }
    if (in_matrix && $0 ~ /^##[ \t]+/) { in_matrix = 0 }
    if (in_matrix && !inserted && $0 ~ /^###[ \t]+/) {
      print "\n| Branch | Notes | Core | Server | Status |"
      print "|---|---|---|---|---|"
      print "| `main` | Subsection reference table | `11111111` | `n/a` | `note` |"
      inserted += 1
    }
  }
  END { if (inserted != 1) exit 3 }
' "${SUBSECTION_TABLE_FIXTURE}/COMPATIBILITY.md" >"${SUBSECTION_TABLE_FIXTURE}/COMPATIBILITY.md.new" \
  || fail_test "failed to insert ### subsection table in Test #19"
mv -f "${SUBSECTION_TABLE_FIXTURE}/COMPATIBILITY.md.new" "${SUBSECTION_TABLE_FIXTURE}/COMPATIBILITY.md"
subsection_out="$(bash "${CHECK_COMPAT}" --repo-root "${SUBSECTION_TABLE_FIXTURE}")" \
  || fail_test "### subsection table mentioning main in col 1 unexpectedly failed"
printf '%s\n' "${subsection_out}" | grep -Fq "sdk=${PINNED_SDK_VERSION}, blood=${PINNED_BLOOD_VERSION}, sdk-rust=${PINNED_COMMIT}" \
  || fail_test "unexpected output for ### subsection table fixture: ${subsection_out}"
pass_test "### subsection table mentioning main in column 1 does not trigger ERR:AMBIGUOUS"

# 20. Positive regression: a `0.2.0-main` prerelease row in `## SDK Release Matrix` must not trigger ERR:AMBIGUOUS.
PRERELEASE_MAIN_FIXTURE="${TMP_ROOT}/fixture-prerelease-main"
make_fixture_repo "${PRERELEASE_MAIN_FIXTURE}"
PRERELEASE_ROW='| `0.2.0-main` | `0.0.24` | `temporalio-sdk-core` `0.12.0` (`11111111`) | `1.26.0` | `pre-alpha` |'
insert_after_main_row "${PRERELEASE_MAIN_FIXTURE}/COMPATIBILITY.md" "${PRERELEASE_ROW}"
prerelease_out="$(bash "${CHECK_COMPAT}" --repo-root "${PRERELEASE_MAIN_FIXTURE}")" \
  || fail_test "0.2.0-main prerelease row in SDK Release Matrix unexpectedly failed"
printf '%s\n' "${prerelease_out}" | grep -Fq "sdk=${PINNED_SDK_VERSION}, blood=${PINNED_BLOOD_VERSION}, sdk-rust=${PINNED_COMMIT}" \
  || fail_test "unexpected output for 0.2.0-main prerelease fixture: ${prerelease_out}"
pass_test "0.2.0-main prerelease row in SDK Release Matrix does not trigger ERR:AMBIGUOUS"

# 21. Negative: missing THIRD_PARTY_NOTICES.md fails non-zero.
MISSING_NOTICES="${TMP_ROOT}/fixture-missing-notices"
make_fixture_repo "${MISSING_NOTICES}"
rm -f "${MISSING_NOTICES}/THIRD_PARTY_NOTICES.md"
assert_fails_with \
  "missing THIRD_PARTY_NOTICES.md fails" \
  "missing or empty THIRD_PARTY_NOTICES\.md" \
  bash "${CHECK_COMPAT}" --repo-root "${MISSING_NOTICES}"

# 22. Negative: prose license string (`MIT License`) in THIRD_PARTY_NOTICES.md fails non-zero.
PROSE_MIT_NOTICES="${TMP_ROOT}/fixture-prose-mit-notices"
make_fixture_repo "${PROSE_MIT_NOTICES}"
replace_in_file "${PROSE_MIT_NOTICES}/THIRD_PARTY_NOTICES.md" "- **License:** MIT" "- **License:** MIT License"
assert_fails_with \
  "non-SPDX prose 'MIT License' in THIRD_PARTY_NOTICES.md fails" \
  "invalid SPDX license expression" \
  bash "${CHECK_COMPAT}" --repo-root "${PROSE_MIT_NOTICES}"

# 23. Negative: free-text license sentence in THIRD_PARTY_NOTICES.md fails non-zero.
FREE_TEXT_NOTICES="${TMP_ROOT}/fixture-free-text-notices"
make_fixture_repo "${FREE_TEXT_NOTICES}"
replace_in_file "${FREE_TEXT_NOTICES}/THIRD_PARTY_NOTICES.md" "- **License:** MIT" "- **License:** See upstream repository license terms."
assert_fails_with \
  "free-text license prose in THIRD_PARTY_NOTICES.md fails" \
  "invalid SPDX license expression" \
  bash "${CHECK_COMPAT}" --repo-root "${FREE_TEXT_NOTICES}"

# 24. Positive: compound SPDX expression (`(MIT OR Apache-2.0) AND BSD-3-Clause`) passes.
COMPOUND_SPDX_NOTICES="${TMP_ROOT}/fixture-compound-spdx-notices"
make_fixture_repo "${COMPOUND_SPDX_NOTICES}"
replace_in_file "${COMPOUND_SPDX_NOTICES}/THIRD_PARTY_NOTICES.md" "- **License:** MIT" "- **License:** (MIT OR Apache-2.0) AND BSD-3-Clause"
bash "${CHECK_COMPAT}" --repo-root "${COMPOUND_SPDX_NOTICES}" >/dev/null \
  || fail_test "compound SPDX license expression in THIRD_PARTY_NOTICES.md unexpectedly failed"
pass_test "compound SPDX license expression in THIRD_PARTY_NOTICES.md passes"

# 24b. Positive: valid SPDX WITH expressions (`Apache-2.0 WITH LLVM-exception` and `(Apache-2.0 WITH LLVM-exception) AND MIT`) pass.
VALID_SPDX_WITH="${TMP_ROOT}/fixture-valid-spdx-with"
make_fixture_repo "${VALID_SPDX_WITH}"
replace_in_file "${VALID_SPDX_WITH}/THIRD_PARTY_NOTICES.md" "- **License:** MIT" "- **License:** Apache-2.0 WITH LLVM-exception"
bash "${CHECK_COMPAT}" --repo-root "${VALID_SPDX_WITH}" >/dev/null \
  || fail_test "valid SPDX 'Apache-2.0 WITH LLVM-exception' unexpectedly failed"
replace_in_file "${VALID_SPDX_WITH}/THIRD_PARTY_NOTICES.md" "- **License:** Apache-2.0 WITH LLVM-exception" "- **License:** (Apache-2.0 WITH LLVM-exception) AND MIT"
bash "${CHECK_COMPAT}" --repo-root "${VALID_SPDX_WITH}" >/dev/null \
  || fail_test "valid SPDX '(Apache-2.0 WITH LLVM-exception) AND MIT' unexpectedly failed"
replace_in_file "${VALID_SPDX_WITH}/THIRD_PARTY_NOTICES.md" "- **License:** (Apache-2.0 WITH LLVM-exception) AND MIT" "- **License:** DocumentRef-upstream-1.0:LicenseRef-Custom-Permissive AND MIT"
bash "${CHECK_COMPAT}" --repo-root "${VALID_SPDX_WITH}" >/dev/null \
  || fail_test "valid SPDX DocumentRef/LicenseRef expression unexpectedly failed"
pass_test "valid SPDX WITH and DocumentRef/LicenseRef expressions pass"

# 25. Negative: drifted Pinned Revision in THIRD_PARTY_NOTICES.md fails non-zero.
DRIFT_NOTICES_REV="${TMP_ROOT}/fixture-drift-notices-rev"
make_fixture_repo "${DRIFT_NOTICES_REV}"
replace_in_file "${DRIFT_NOTICES_REV}/THIRD_PARTY_NOTICES.md" "${PINNED_COMMIT}" "${DRIFTED_COMMIT}"
assert_fails_with \
  "drifted Pinned Revision in THIRD_PARTY_NOTICES.md fails" \
  "Pinned Revision.*does not match third_party/sdk-rust gitlink" \
  bash "${CHECK_COMPAT}" --repo-root "${DRIFT_NOTICES_REV}"

# 26. Negative: missing Pinned Revision line in THIRD_PARTY_NOTICES.md fails non-zero.
MISSING_NOTICES_REV="${TMP_ROOT}/fixture-missing-notices-rev"
make_fixture_repo "${MISSING_NOTICES_REV}"
grep -v 'Pinned Revision:' "${MISSING_NOTICES_REV}/THIRD_PARTY_NOTICES.md" >"${MISSING_NOTICES_REV}/THIRD_PARTY_NOTICES.md.new"
mv -f "${MISSING_NOTICES_REV}/THIRD_PARTY_NOTICES.md.new" "${MISSING_NOTICES_REV}/THIRD_PARTY_NOTICES.md"
assert_fails_with \
  "missing Pinned Revision entry in THIRD_PARTY_NOTICES.md fails" \
  "contains no.*Pinned Revision" \
  bash "${CHECK_COMPAT}" --repo-root "${MISSING_NOTICES_REV}"

# 26b. Negative: invalid SPDX WITH applied to parenthesized compound expression fails non-zero.
BAD_SPDX_PAREN_WITH="${TMP_ROOT}/fixture-bad-spdx-paren-with"
make_fixture_repo "${BAD_SPDX_PAREN_WITH}"
replace_in_file "${BAD_SPDX_PAREN_WITH}/THIRD_PARTY_NOTICES.md" "- **License:** MIT" "- **License:** (MIT OR Apache-2.0) WITH LLVM-exception"
assert_fails_with \
  "invalid SPDX '(MIT OR Apache-2.0) WITH LLVM-exception' fails" \
  "invalid SPDX license expression" \
  bash "${CHECK_COMPAT}" --repo-root "${BAD_SPDX_PAREN_WITH}"

# 26c. Negative: invalid chained SPDX WITH exceptions fails non-zero.
BAD_SPDX_DOUBLE_WITH="${TMP_ROOT}/fixture-bad-spdx-double-with"
make_fixture_repo "${BAD_SPDX_DOUBLE_WITH}"
replace_in_file "${BAD_SPDX_DOUBLE_WITH}/THIRD_PARTY_NOTICES.md" "- **License:** MIT" "- **License:** MIT WITH LLVM-exception WITH GCC-exception-3.1"
assert_fails_with \
  "invalid chained SPDX 'MIT WITH LLVM-exception WITH GCC-exception-3.1' fails" \
  "invalid SPDX license expression" \
  bash "${CHECK_COMPAT}" --repo-root "${BAD_SPDX_DOUBLE_WITH}"

# 26d. Negative: invalid SPDX '(MIT) WITH LLVM-exception' fails non-zero.
BAD_SPDX_WRAPPED_SIMPLE_WITH="${TMP_ROOT}/fixture-bad-spdx-wrapped-simple-with"
make_fixture_repo "${BAD_SPDX_WRAPPED_SIMPLE_WITH}"
replace_in_file "${BAD_SPDX_WRAPPED_SIMPLE_WITH}/THIRD_PARTY_NOTICES.md" "- **License:** MIT" "- **License:** (MIT) WITH LLVM-exception"
assert_fails_with \
  "invalid SPDX '(MIT) WITH LLVM-exception' fails" \
  "invalid SPDX license expression" \
  bash "${CHECK_COMPAT}" --repo-root "${BAD_SPDX_WRAPPED_SIMPLE_WITH}"

# 26e. Negative: invalid SPDX 'MIT WITH (LLVM-exception)' fails non-zero.
BAD_SPDX_PAREN_EXC="${TMP_ROOT}/fixture-bad-spdx-paren-exc"
make_fixture_repo "${BAD_SPDX_PAREN_EXC}"
replace_in_file "${BAD_SPDX_PAREN_EXC}/THIRD_PARTY_NOTICES.md" "- **License:** MIT" "- **License:** MIT WITH (LLVM-exception)"
assert_fails_with \
  "invalid SPDX 'MIT WITH (LLVM-exception)' fails" \
  "invalid SPDX license expression" \
  bash "${CHECK_COMPAT}" --repo-root "${BAD_SPDX_PAREN_EXC}"

# 26f. Negative: trailing prose on '- **Pinned Revision:**' line fails strict backticked hex check.
BAD_PINNED_REV_FORMAT="${TMP_ROOT}/fixture-bad-pinned-rev-format"
make_fixture_repo "${BAD_PINNED_REV_FORMAT}"
replace_in_file "${BAD_PINNED_REV_FORMAT}/THIRD_PARTY_NOTICES.md" "- **Pinned Revision:** \`${PINNED_COMMIT}\`" "- **Pinned Revision:** \`${PINNED_COMMIT}\` (drifted fork \`${DRIFTED_COMMIT_PREFIX}\`)"
assert_fails_with \
  "Pinned Revision with trailing prose fails strict hex format check" \
  "failed to parse backticked Pinned Revision hex commit" \
  bash "${CHECK_COMPAT}" --repo-root "${BAD_PINNED_REV_FORMAT}"

# 27. Verify blood, cargo, and rustc were never invoked by any test.
[ ! -e "${TOOL_SENTINEL}" ] || fail_test "forbidden toolchain binary was unexpectedly invoked"
pass_test "blood, cargo, and rustc were never invoked"

printf '\nAll %d check-compatibility.sh hermetic tests passed.\n' "${PASS_COUNT}"
