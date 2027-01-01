#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  cat <<'EOF'
Usage: scripts/check-parity.sh [--repo-root <dir>] [--help]

Hermetically verifies that every file, directory, glob, and brace-expanded
repository path referenced in PARITY.md exists on disk, and prints a summary
of feature parity status and live-verified vs hermetic-only test coverage.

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

PARITY_FILE="${REPO_ROOT}/PARITY.md"
[ -s "${PARITY_FILE}" ] || die "missing or empty PARITY.md at ${PARITY_FILE}"

command -v python3 >/dev/null 2>&1 || die "python3 is required on PATH"

python3 - "${REPO_ROOT}" "${PARITY_FILE}" <<'PY'
from __future__ import annotations

import glob
import os
import re
import sys

repo_root = sys.argv[1]
parity_file = sys.argv[2]

REPO_PREFIXES = (
    "pkg/",
    "samples/",
    "docs/",
    "scripts/",
    "tests/",
    "third_party/",
    ".github/",
)

TOP_LEVEL_FILES = {
    "AGENTS.md",
    "CHANGELOG.md",
    "COMPATIBILITY.md",
    "LICENSE",
    "PARITY.md",
    "README.md",
    "blood-lint.json",
    "package.lock",
    "workspace.blood",
}

LIVE_MARKERS = (
    "pkg/temporal.integration/live_server_tests.blood",
    "pkg/temporal.integration/tls_proxy_tests.blood",
    "pkg/temporal.integration/tls_names_tests.blood",
    "pkg/temporal.integration/tls_env_tests.blood",
    "pkg/temporal.integration/deployment_live_tests.blood",
    "pkg/temporal.integration/deployment_routing_tests.blood",
    "pkg/temporal.integration/deployment_override_tests.blood",
    "pkg/temporal.integration/time_skipping_tests.blood",
    "pkg/temporal.integration/tracing_live_tests.blood",
    "pkg/temporal.integration/nexus_delivery_tests.blood",
    "pkg/temporal.integration/nexus_workflow_handler_tests.blood",
    "pkg/temporal.integration/nexus_headers_tests.blood",
    "pkg/temporal.integration/callback_tests.blood",
    "pkg/temporal.integration/schedule_live_tests.blood",
    "samples/hello_activity",
    "samples/hello_timer",
    "samples/hello_signal_query_update",
    "samples/hello_child_workflow",
    "samples/hello_continue_as_new",
    "samples/hello_local_activity",
    "samples/hello_cancellation_saga",
    "samples/hello_patching",
    "samples/hello_nexus",
    "samples/hello_schedule",
    "samples/hello_codec_encryption",
    "samples/money_transfer",
    "tests/cross_replay/sample_matrix.json",
    '@tag("live-server"',
    "@tag('live-server'",
    '@tag("sample-live")',
)


def expand_braces(pattern: str) -> list[str]:
    """Expand shell-style {a,b,c} brace expressions (including empty alternatives)."""
    match = re.search(r"\{([^{}]*)\}", pattern)
    if not match:
        return [pattern]
    prefix = pattern[: match.start()]
    suffix = pattern[match.end() :]
    options = match.group(1).split(",")
    results: list[str] = []
    for option in options:
        results.extend(expand_braces(prefix + option + suffix))
    return results


def is_repo_path_token(token: str) -> bool:
    if not token or " " in token or "\t" in token:
        return False
    if token.startswith(("http://", "https://", "mailto:", "#")):
        return False
    if token in TOP_LEVEL_FILES:
        return True
    if any(token.startswith(prefix) for prefix in REPO_PREFIXES):
        return True
    return False


def normalize_link_target(raw: str) -> str | None:
    target = raw.strip()
    if not target or target.startswith(("http://", "https://", "mailto:", "#")):
        return None
    target = target.split("#", 1)[0].split("?", 1)[0]
    if target.startswith("./"):
        target = target[2:]
    return target or None


def load_locked_external_paths(root: str) -> set[str]:
    """Read external dependency subpath declarations from package.lock (e.g. pkg/verify)."""
    lock_path = os.path.join(root, "package.lock")
    if not os.path.isfile(lock_path):
        return set()
    external_paths: set[str] = set()
    with open(lock_path, "r", encoding="utf-8") as lf:
        for raw in lf:
            m = re.match(r'^\s*path\s*:\s*"([^"]+)"\s*$', raw)
            if m:
                external_paths.add(m.group(1))
    return external_paths


locked_external_paths = load_locked_external_paths(repo_root)


def check_path_exists(rel_path: str) -> tuple[bool, int]:
    """Verify a repo-relative path, directory, or glob exists on disk."""
    if rel_path in locked_external_paths:
        return (True, 1)
    full_pattern = os.path.join(repo_root, rel_path)
    if any(ch in rel_path for ch in ("*", "?", "[")):
        matches = glob.glob(full_pattern)
        return (len(matches) > 0, len(matches))
    return (os.path.exists(full_pattern), 1 if os.path.exists(full_pattern) else 0)


with open(parity_file, "r", encoding="utf-8") as f:
    lines = f.readlines()

errors: list[str] = []
ref_count = 0
expanded_count = 0

in_feature_table = False
current_section = ""
valid_statuses = {"supported", "partial", "missing", "not applicable"}
valid_stages = {"GA", "pre-release"}

section_stats: dict[str, dict[str, int]] = {}
overall_status: dict[str, int] = {s: 0 for s in valid_statuses}
stage_status: dict[str, dict[str, int]] = {
    st: {s: 0 for s in valid_statuses} for st in valid_stages
}
live_counts = {
    "total_implemented": 0,
    "total_live": 0,
    "total_hermetic": 0,
    "ga_implemented": 0,
    "ga_live": 0,
    "ga_hermetic": 0,
    "pre_implemented": 0,
    "pre_live": 0,
    "pre_hermetic": 0,
}

link_re = re.compile(r"\[[^\]]+\]\(([^)]+)\)")
code_re = re.compile(r"`([^`]+)`")

for lineno, raw_line in enumerate(lines, start=1):
    line = raw_line.rstrip("\r\n")

    # 1. Check Markdown links on every line.
    for m in link_re.finditer(line):
        target = normalize_link_target(m.group(1))
        if target is None:
            continue
        ref_count += 1
        for expanded in expand_braces(target):
            expanded_count += 1
            ok, _ = check_path_exists(expanded)
            if not ok:
                errors.append(
                    f"PARITY.md:{lineno}: broken Markdown link target '{expanded}' (from '{target}')"
                )

    # 2. Check backticked repository path tokens on every line.
    for m in code_re.finditer(line):
        token = m.group(1).strip()
        if not is_repo_path_token(token):
            continue
        ref_count += 1
        for expanded in expand_braces(token):
            expanded_count += 1
            ok, _ = check_path_exists(expanded)
            if not ok:
                errors.append(
                    f"PARITY.md:{lineno}: referenced path does not exist: '{expanded}' (from `{token}`)"
                )

    # 3. Parse feature table rows for parity & live-vs-hermetic coverage summary.
    if re.match(r"^##\s+Feature table\s*$", line):
        in_feature_table = True
        continue
    if in_feature_table and re.match(r"^##\s+", line):
        in_feature_table = False
        continue
    if not in_feature_table:
        continue

    sec_match = re.match(r"^###\s+(.+?)\s*$", line)
    if sec_match:
        current_section = sec_match.group(1)
        section_stats.setdefault(
            current_section,
            {
                "supported": 0,
                "partial": 0,
                "missing": 0,
                "not applicable": 0,
                "live": 0,
                "hermetic": 0,
            },
        )
        continue

    if not line.lstrip().startswith("|"):
        continue
    if re.match(r"^\s*\|[\s:-]+\|", line):
        continue

    cols = [c.strip() for c in line.strip().strip("|").split("|")]
    if len(cols) < 5:
        continue
    feature, _sdks, stage, status, where = cols[0], cols[1], cols[2], cols[3], cols[4]
    if feature == "Feature" and stage == "Stage":
        continue

    if stage not in valid_stages:
        errors.append(f"PARITY.md:{lineno}: unknown Stage '{stage}' for feature '{feature}'")
        continue
    if status not in valid_statuses:
        errors.append(f"PARITY.md:{lineno}: unknown Blood status '{status}' for feature '{feature}'")
        continue

    overall_status[status] += 1
    stage_status[stage][status] += 1
    sec = section_stats.setdefault(
        current_section or "Uncategorized",
        {
            "supported": 0,
            "partial": 0,
            "missing": 0,
            "not applicable": 0,
            "live": 0,
            "hermetic": 0,
        },
    )
    sec[status] += 1

    if status in ("supported", "partial"):
        is_live = any(marker in where for marker in LIVE_MARKERS)
        live_counts["total_implemented"] += 1
        if is_live:
            live_counts["total_live"] += 1
            sec["live"] += 1
        else:
            live_counts["total_hermetic"] += 1
            sec["hermetic"] += 1

        if stage == "GA":
            live_counts["ga_implemented"] += 1
            if is_live:
                live_counts["ga_live"] += 1
            else:
                live_counts["ga_hermetic"] += 1
        else:
            live_counts["pre_implemented"] += 1
            if is_live:
                live_counts["pre_live"] += 1
            else:
                live_counts["pre_hermetic"] += 1

if errors:
    for err in errors:
        print(f"error: {err}", file=sys.stderr)
    print(
        f"check-parity: failed ({len(errors)} error(s) across {ref_count} path reference(s))",
        file=sys.stderr,
    )
    sys.exit(1)

total_features = sum(overall_status.values())
ga_total = sum(stage_status["GA"].values())
pre_total = sum(stage_status["pre-release"].values())

print(
    f"check-parity: passed (refs={ref_count}, expanded_paths={expanded_count}, features={total_features})"
)
print(
    f"  Overall ({total_features}): supported={overall_status['supported']}, "
    f"partial={overall_status['partial']}, missing={overall_status['missing']}, "
    f"not_applicable={overall_status['not applicable']}"
)
print(
    f"  GA ({ga_total}): supported={stage_status['GA']['supported']}, "
    f"partial={stage_status['GA']['partial']}, missing={stage_status['GA']['missing']}, "
    f"not_applicable={stage_status['GA']['not applicable']}"
)
print(
    f"  Pre-release ({pre_total}): supported={stage_status['pre-release']['supported']}, "
    f"partial={stage_status['pre-release']['partial']}, missing={stage_status['pre-release']['missing']}, "
    f"not_applicable={stage_status['pre-release']['not applicable']}"
)
print(
    f"  Verification coverage (implemented={live_counts['total_implemented']}): "
    f"live-verified={live_counts['total_live']}, hermetic-only={live_counts['total_hermetic']} "
    f"(GA: live-verified={live_counts['ga_live']}, hermetic-only={live_counts['ga_hermetic']}; "
    f"pre-release: live-verified={live_counts['pre_live']}, hermetic-only={live_counts['pre_hermetic']})"
)
for sec_name, st in section_stats.items():
    impl = st["supported"] + st["partial"]
    print(
        f"    - {sec_name}: supported={st['supported']}, partial={st['partial']}, "
        f"missing={st['missing']}, n/a={st['not applicable']} "
        f"[implemented={impl}: live-verified={st['live']}, hermetic-only={st['hermetic']}]"
    )
PY
