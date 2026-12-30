#!/usr/bin/env python3
"""Upstream temporalio/features discovery, manifest validation, and execution planning.

Standard-library-only helper used by `scripts/run-features.sh` and unit-tested by
`tests/features_harness/coverage_test.py`.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import sys
from pathlib import Path
from typing import Any

VALID_STATUSES = {"implemented", "excluded"}
UNSUPPORTED_IMPLEMENTED_FLAGS = (
    "noWorkflow",
    "expectUnauthedProxyCount",
    "expectAuthedProxyCount",
)


def discover_features(root: Path) -> dict[str, dict[str, Any]]:
    """Recursively discover upstream `features/**/feature.*` directories.

    Returns a sorted dict mapping feature ID (POSIX relative path under `features/`)
    to metadata `{ "files": [...], "config": {...} }`.
    Directories without any `feature.*` regular file (e.g. `timer`,
    `activity/cancel_wait_cancel`, `external_storage`) are excluded.
    """
    features_root = root / "features" if (root / "features").is_dir() else root
    if not features_root.is_dir():
        raise ValueError(f"features directory does not exist: {features_root}")

    discovered: dict[str, list[str]] = {}
    for candidate in sorted(features_root.rglob("feature.*")):
        if not candidate.is_file():
            continue
        rel_dir = candidate.parent.relative_to(features_root).as_posix()
        if rel_dir in ("", "."):
            continue
        discovered.setdefault(rel_dir, []).append(candidate.name)

    result: dict[str, dict[str, Any]] = {}
    for fid in sorted(discovered):
        cfg_path = features_root / fid / "config.json"
        cfg: dict[str, Any] = {}
        if cfg_path.is_file():
            try:
                loaded = json.loads(cfg_path.read_text(encoding="utf-8"))
            except json.JSONDecodeError as exc:
                raise ValueError(f"invalid JSON in {cfg_path}: {exc}") from exc
            if not isinstance(loaded, dict):
                raise ValueError(f"config.json must be a JSON object: {cfg_path}")
            cfg = loaded
        result[fid] = {
            "files": sorted(discovered[fid]),
            "config": cfg,
        }
    return result


def expand_variants(feature_id: str, config: dict[str, Any]) -> list[dict[str, Any]]:
    """Expand a feature's `runVariants` into named execution cases."""
    raw_variants = config.get("runVariants")
    if raw_variants is None:
        return [
            {
                "id": feature_id,
                "variant": None,
                "case_id": feature_id,
                "dynamicConfig": config.get("dynamicConfig") or {},
                "expectNamespaceCapabilities": config.get("expectNamespaceCapabilities") or {},
                "config": config,
            }
        ]

    if not isinstance(raw_variants, list) or len(raw_variants) == 0:
        raise ValueError(f"{feature_id}: runVariants must be a non-empty list")

    seen_names: set[str] = set()
    cases: list[dict[str, Any]] = []
    for idx, entry in enumerate(raw_variants):
        if not isinstance(entry, dict):
            raise ValueError(f"{feature_id}: runVariants[{idx}] must be an object")
        name = entry.get("name")
        if not isinstance(name, str) or not name.strip():
            raise ValueError(f"{feature_id}: runVariants[{idx}] missing non-empty name")
        if name in seen_names:
            raise ValueError(f"{feature_id}: duplicate runVariant name '{name}'")
        seen_names.add(name)
        cases.append(
            {
                "id": feature_id,
                "variant": name,
                "case_id": f"{feature_id}@{name}",
                "dynamicConfig": entry.get("dynamicConfig") or {},
                "expectNamespaceCapabilities": entry.get("expectNamespaceCapabilities") or {},
                "config": config,
            }
        )
    return cases


def validate_manifest_schema(manifest: dict[str, Any], live_ids: set[str] | None = None) -> list[str]:
    """Validate local manifest structure and optional equality with Blood live catalog."""
    errors: list[str] = []
    if not isinstance(manifest, dict):
        return ["manifest root must be a JSON object"]

    if manifest.get("schema_version") != 2:
        errors.append(f"manifest schema_version must be 2, got {manifest.get('schema_version')!r}")

    repo = manifest.get("repo")
    if not isinstance(repo, str) or not repo.strip():
        errors.append("manifest missing non-empty 'repo'")

    scenarios = manifest.get("scenarios")
    if not isinstance(scenarios, list) or len(scenarios) == 0:
        errors.append("manifest 'scenarios' must be a non-empty array")
        return errors

    seen: set[str] = set()
    implemented_ids: set[str] = set()

    for idx, entry in enumerate(scenarios):
        if not isinstance(entry, dict):
            errors.append(f"scenarios[{idx}] must be an object")
            continue
        sid = entry.get("id")
        if not isinstance(sid, str) or not sid.strip():
            errors.append(f"scenarios[{idx}] missing non-empty 'id'")
            continue
        if sid in seen:
            errors.append(f"duplicate scenario id '{sid}' in manifest")
            continue
        seen.add(sid)

        status = entry.get("status")
        if status not in VALID_STATUSES:
            errors.append(f"scenario '{sid}' has invalid status {status!r} (expected implemented|excluded)")
            continue

        if status == "excluded":
            reason = entry.get("reason")
            if not isinstance(reason, str) or not reason.strip():
                errors.append(f"excluded scenario '{sid}' must have a non-empty 'reason'")
        else:
            implemented_ids.add(sid)

        variants = entry.get("variants")
        if variants is not None:
            if not isinstance(variants, list) or not all(isinstance(v, str) and v.strip() for v in variants):
                errors.append(f"scenario '{sid}' has invalid 'variants' list")
            elif len(set(variants)) != len(variants):
                errors.append(f"scenario '{sid}' has duplicate entries in 'variants'")

    if live_ids is not None:
        manifest_only = sorted(implemented_ids - live_ids)
        runner_only = sorted(live_ids - implemented_ids)
        for sid in manifest_only:
            errors.append(
                f"scenario '{sid}' is marked implemented in scenarios.json but missing from Blood live runner"
            )
        for sid in runner_only:
            errors.append(
                f"scenario '{sid}' is implemented in Blood live runner but not marked implemented in scenarios.json"
            )

    return errors


def validate_manifest(
    upstream: dict[str, dict[str, Any]],
    manifest: dict[str, Any],
    live_ids: set[str],
) -> list[str]:
    """Validate manifest against pinned upstream discovery AND Blood live dispatch catalog."""
    errors = validate_manifest_schema(manifest, live_ids=live_ids)
    scenarios = manifest.get("scenarios")
    if not isinstance(scenarios, list):
        return errors

    manifest_by_id: dict[str, dict[str, Any]] = {}
    for entry in scenarios:
        if isinstance(entry, dict) and isinstance(entry.get("id"), str):
            manifest_by_id[entry["id"]] = entry

    upstream_ids = set(upstream.keys())
    manifest_ids = set(manifest_by_id.keys())

    for missing in sorted(upstream_ids - manifest_ids):
        errors.append(f"upstream feature '{missing}' is missing from scenarios.json (accounting drift)")
    for stale in sorted(manifest_ids - upstream_ids):
        errors.append(f"manifest entry '{stale}' does not exist in pinned upstream features/ (stale entry)")

    for fid in sorted(upstream_ids & manifest_ids):
        entry = manifest_by_id[fid]
        cfg = upstream[fid].get("config") or {}
        try:
            cases = expand_variants(fid, cfg)
        except ValueError as exc:
            errors.append(str(exc))
            continue

        discovered_variants = [c["variant"] for c in cases if c["variant"] is not None]
        manifest_variants = entry.get("variants")
        if discovered_variants:
            if manifest_variants != discovered_variants:
                errors.append(
                    f"scenario '{fid}' variant mismatch: manifest={manifest_variants!r} "
                    f"vs upstream={discovered_variants!r}"
                )
        elif manifest_variants:
            errors.append(
                f"scenario '{fid}' declares variants {manifest_variants!r} but upstream has no runVariants"
            )

        if entry.get("status") == "implemented":
            for flag in UNSUPPORTED_IMPLEMENTED_FLAGS:
                if cfg.get(flag):
                    errors.append(
                        f"implemented scenario '{fid}' has unsupported upstream config '{flag}'"
                    )

    return errors


def _matches_pattern(feature_id: str, case_id: str, patterns: list[str]) -> bool:
    if not patterns:
        return True
    for pat in patterns:
        if feature_id == pat or case_id == pat:
            return True
        if feature_id.startswith(pat.rstrip("/") + "/"):
            return True
        if fnmatch.fnmatch(feature_id, pat) or fnmatch.fnmatch(case_id, pat):
            return True
    return False


def build_execution_plan(
    upstream: dict[str, dict[str, Any]],
    manifest: dict[str, Any],
    patterns: list[str],
) -> list[dict[str, Any]]:
    """Build the filtered list of runnable (implemented) execution cases."""
    manifest_by_id = {
        entry["id"]: entry
        for entry in manifest.get("scenarios", [])
        if isinstance(entry, dict) and isinstance(entry.get("id"), str)
    }

    plan: list[dict[str, Any]] = []
    for fid in sorted(upstream.keys()):
        entry = manifest_by_id.get(fid)
        if not entry or entry.get("status") != "implemented":
            continue
        cases = expand_variants(fid, upstream[fid].get("config") or {})
        for case in cases:
            if _matches_pattern(fid, case["case_id"], patterns):
                plan.append(case)
    return plan


def summarize_inventory(
    upstream: dict[str, dict[str, Any]] | None,
    manifest: dict[str, Any],
) -> dict[str, int]:
    scenarios = manifest.get("scenarios", [])
    implemented = sum(1 for s in scenarios if s.get("status") == "implemented")
    excluded = sum(1 for s in scenarios if s.get("status") == "excluded")
    expanded_cases = 0
    if upstream is not None:
        for fid, meta in upstream.items():
            expanded_cases += len(expand_variants(fid, meta.get("config") or {}))
    else:
        for s in scenarios:
            variants = s.get("variants")
            expanded_cases += len(variants) if variants else 1
    return {
        "inventory_total": len(scenarios),
        "expanded_cases": expanded_cases,
        "implemented": implemented,
        "excluded": excluded,
    }


def _load_live_ids(args: argparse.Namespace) -> set[str] | None:
    if args.live_ids_file:
        text = Path(args.live_ids_file).read_text(encoding="utf-8")
        return {line.strip() for line in text.splitlines() if line.strip()}
    if args.live_id is not None:
        return set(args.live_id)
    return None


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="temporalio/features coverage & plan helper")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_check = sub.add_parser("check-schema", help="Offline manifest schema + optional live catalog check")
    p_check.add_argument("--manifest", required=True)
    p_check.add_argument("--live-ids-file")
    p_check.add_argument("--live-id", action="append")

    p_up = sub.add_parser("check-upstream", help="Full pinned upstream discovery + drift check")
    p_up.add_argument("--features-dir", required=True)
    p_up.add_argument("--manifest", required=True)
    p_up.add_argument("--live-ids-file")
    p_up.add_argument("--live-id", action="append")

    p_plan = sub.add_parser("plan", help="Validate upstream + manifest and emit JSON execution plan")
    p_plan.add_argument("--features-dir", required=True)
    p_plan.add_argument("--manifest", required=True)
    p_plan.add_argument("--live-ids-file")
    p_plan.add_argument("--live-id", action="append")
    p_plan.add_argument("patterns", nargs="*")

    args = parser.parse_args(argv)
    manifest = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    live_ids = _load_live_ids(args)

    if args.cmd == "check-schema":
        errors = validate_manifest_schema(manifest, live_ids=live_ids)
        if errors:
            for err in errors:
                print(f"error: {err}", file=sys.stderr)
            return 1
        summary = summarize_inventory(None, manifest)
        print(json.dumps(summary))
        return 0

    upstream = discover_features(Path(args.features_dir))
    if live_ids is None:
        print("error: --live-ids-file or --live-id is required", file=sys.stderr)
        return 1

    errors = validate_manifest(upstream, manifest, live_ids)
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    summary = summarize_inventory(upstream, manifest)
    if args.cmd == "check-upstream":
        print(json.dumps(summary))
        return 0

    plan = build_execution_plan(upstream, manifest, args.patterns)
    if args.patterns and not plan:
        print(
            f"error: selection {args.patterns!r} matched 0 implemented runnable scenarios",
            file=sys.stderr,
        )
        return 1

    print(json.dumps({"summary": summary, "plan": plan}))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
