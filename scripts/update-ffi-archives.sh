#!/usr/bin/env bash
set -euo pipefail

# Updates the 4 platform `Ffi.archives` entries in `pkg/temporal.core/package.blood`
# from a published GitHub Release's `SHA256SUMS.txt`.
#
# Usage: scripts/update-ffi-archives.sh <tag> [--repo <owner/repo>] [--manifest <path>] [--sums-file <path>]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
MANIFEST="${REPO_ROOT}/pkg/temporal.core/package.blood"

REPO="${GITHUB_REPOSITORY:-mikeacjones/temporal-sdk-blood}"
TAG=""
SUMS_FILE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo)
      REPO="$2"
      shift 2
      ;;
    --manifest)
      MANIFEST="$2"
      shift 2
      ;;
    --sums-file)
      SUMS_FILE="$2"
      shift 2
      ;;
    --help|-h)
      printf 'Usage: scripts/update-ffi-archives.sh <tag> [--repo <owner/repo>] [--manifest <path>] [--sums-file <path>]\n'
      exit 0
      ;;
    -*)
      printf 'error: unknown flag: %s\n' "$1" >&2
      exit 2
      ;;
    *)
      TAG="$1"
      shift
      ;;
  esac
done

[ -n "${TAG}" ] || { printf 'error: release tag (e.g. v0.1.4) is required\n' >&2; exit 2; }
[ -s "${MANIFEST}" ] || { printf 'error: manifest not found or empty: %s\n' "${MANIFEST}" >&2; exit 1; }

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

if [ -n "${SUMS_FILE}" ]; then
  [ -s "${SUMS_FILE}" ] || { printf 'error: sums file not found or empty: %s\n' "${SUMS_FILE}" >&2; exit 1; }
  RESOLVED_SUMS="${SUMS_FILE}"
else
  SUMS_URL="https://github.com/${REPO}/releases/download/${TAG}/SHA256SUMS.txt"
  curl -fsSL "${SUMS_URL}" -o "${TMP_DIR}/SHA256SUMS.txt"
  RESOLVED_SUMS="${TMP_DIR}/SHA256SUMS.txt"
fi

python3 - "${MANIFEST}" "${RESOLVED_SUMS}" "${REPO}" "${TAG}" <<'PY'
import pathlib, re, sys

manifest_path = pathlib.Path(sys.argv[1])
sums_path = pathlib.Path(sys.argv[2])
repo = sys.argv[3]
tag = sys.argv[4]

digests = {}
for line in sums_path.read_text().splitlines():
    line = line.strip()
    if not line:
        continue
    parts = line.split()
    if len(parts) >= 2:
        digests[parts[1].lstrip("*")] = parts[0]

targets = [
    ("linux-arm64", "libtemporal_blood_core-linux-arm64.tar.gz"),
    ("linux-x64", "libtemporal_blood_core-linux-x86_64.tar.gz"),
    ("macos-arm64", "libtemporal_blood_core-macos-arm64.tar.gz"),
    ("macos-x64", "libtemporal_blood_core-macos-x86_64.tar.gz"),
]

blocks = []
for target, fname in targets:
    sha = digests.get(fname)
    if not sha or not re.fullmatch(r"[0-9a-f]{64}", sha):
        sys.exit(f"error: missing or invalid sha256 for {fname} in SHA256SUMS.txt")
    url = f"https://github.com/{repo}/releases/download/{tag}/{fname}"
    blocks.append(
        f'            Archive {{\n'
        f'                target: "{target}"\n'
        f'                url: "{url}"\n'
        f'                sha256: "{sha}"\n'
        f'            }},'
    )

replacement = "        archives: [\n" + "\n".join(blocks) + "\n        ]"
text = manifest_path.read_text()
updated, count = re.subn(
    r"        archives: \[(?:\s*\]|[\s\S]*?        \])",
    replacement,
    text,
    count=1,
)
if count != 1:
    sys.exit("error: could not locate archives: [...] block in pkg/temporal.core/package.blood")
manifest_path.write_text(updated)
print(f"update-ffi-archives: updated {manifest_path} to {tag} ({len(targets)} targets)")
PY
