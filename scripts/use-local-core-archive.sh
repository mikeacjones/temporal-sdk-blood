#!/usr/bin/env bash
# Force Blood to link the locally staged pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a
# instead of downloading/preferring a previously published Ffi.archives tarball in CI.
set -euo pipefail

if [[ "${CI:-}" != "true" && "${1:-}" != "--force" ]]; then
  echo "Refusing to modify pkg/temporal.core/package.blood outside CI without --force" >&2
  exit 2
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="${REPO_ROOT}/pkg/temporal.core/package.blood"

python3 - "${MANIFEST}" <<'PY'
import re
import sys
from pathlib import Path

manifest = Path(sys.argv[1])
text = manifest.read_text(encoding="utf-8")
updated, count = re.subn(
    r"(\n        archives:\s*)\[[\s\S]*?\n        \]",
    r"\1[]",
    text,
    count=1,
)
if count == 0:
    if "archives: []" in text:
        sys.exit(0)
    print(f"ERROR: could not find archives block in {manifest}", file=sys.stderr)
    sys.exit(1)
manifest.write_text(updated, encoding="utf-8")
print(f"use-local-core-archive: cleared Ffi.archives in {manifest} to link locally built staticlib")
PY
