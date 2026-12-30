#!/usr/bin/env python3
"""Fixture-driven unit tests for tests/features_harness/coverage.py."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import coverage


def _write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


class CoverageTests(unittest.TestCase):
    def _make_fixture_repo(self, root: Path) -> None:
        _write(root / "features/workflow_cancellation/reason/feature.go", "// impl\n")
        _write(root / "features/activity/standalone/feature.go", "// impl\n")
        _write(
            root / "features/activity/standalone/config.json",
            json.dumps({"noWorkflow": True}),
        )
        _write(root / "features/worker_shutdown/poll_complete/feature.go", "// impl\n")
        _write(
            root / "features/worker_shutdown/poll_complete/config.json",
            json.dumps(
                {
                    "runVariants": [
                        {"name": "enabled", "dynamicConfig": {"a": True}},
                        {"name": "disabled", "dynamicConfig": {"a": False}},
                    ]
                }
            ),
        )
        # Directory without any feature.* file must be ignored.
        _write(root / "features/timer/README.md", "# no impl\n")

    def _base_manifest(self) -> dict:
        return {
            "schema_version": 2,
            "repo": "https://github.com/temporalio/features.git",
            "scenarios": [
                {"id": "workflow_cancellation/reason", "status": "implemented"},
                {
                    "id": "activity/standalone",
                    "status": "excluded",
                    "reason": "No workflow history to replay.",
                },
                {
                    "id": "worker_shutdown/poll_complete",
                    "status": "excluded",
                    "reason": "Worker shutdown poll assertions pending.",
                    "variants": ["enabled", "disabled"],
                },
            ],
        }

    def test_discovery_and_valid_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_fixture_repo(root)
            upstream = coverage.discover_features(root)
            self.assertEqual(
                sorted(upstream.keys()),
                [
                    "activity/standalone",
                    "worker_shutdown/poll_complete",
                    "workflow_cancellation/reason",
                ],
            )
            errors = coverage.validate_manifest(
                upstream,
                self._base_manifest(),
                {"workflow_cancellation/reason"},
            )
            self.assertEqual(errors, [])

            summary = coverage.summarize_inventory(upstream, self._base_manifest())
            self.assertEqual(summary["inventory_total"], 3)
            self.assertEqual(summary["expanded_cases"], 4)
            self.assertEqual(summary["implemented"], 1)
            self.assertEqual(summary["excluded"], 2)

    def test_rejects_untracked_upstream_fixture(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_fixture_repo(root)
            _write(root / "features/new_feature/basic/feature.py", "# new\n")
            upstream = coverage.discover_features(root)
            errors = coverage.validate_manifest(
                upstream,
                self._base_manifest(),
                {"workflow_cancellation/reason"},
            )
            self.assertTrue(any("new_feature/basic" in e for e in errors), errors)

    def test_rejects_deleted_or_renamed_fixture(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_fixture_repo(root)
            (root / "features/activity/standalone/feature.go").unlink()
            upstream = coverage.discover_features(root)
            errors = coverage.validate_manifest(
                upstream,
                self._base_manifest(),
                {"workflow_cancellation/reason"},
            )
            self.assertTrue(any("activity/standalone" in e and "stale" in e for e in errors), errors)

    def test_rejects_variant_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_fixture_repo(root)
            _write(
                root / "features/worker_shutdown/poll_complete/config.json",
                json.dumps({"runVariants": [{"name": "enabled"}, {"name": "renamed"}]}),
            )
            upstream = coverage.discover_features(root)
            errors = coverage.validate_manifest(
                upstream,
                self._base_manifest(),
                {"workflow_cancellation/reason"},
            )
            self.assertTrue(any("variant mismatch" in e for e in errors), errors)

    def test_rejects_manifest_only_implemented(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_fixture_repo(root)
            upstream = coverage.discover_features(root)
            errors = coverage.validate_manifest(upstream, self._base_manifest(), set())
            self.assertTrue(any("missing from Blood live runner" in e for e in errors), errors)

    def test_rejects_blank_exclusion_reason(self) -> None:
        manifest = self._base_manifest()
        manifest["scenarios"][1]["reason"] = "   "
        errors = coverage.validate_manifest_schema(manifest, {"workflow_cancellation/reason"})
        self.assertTrue(any("non-empty 'reason'" in e for e in errors), errors)

    def test_rejects_no_workflow_implemented(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_fixture_repo(root)
            upstream = coverage.discover_features(root)
            manifest = self._base_manifest()
            manifest["scenarios"][1] = {"id": "activity/standalone", "status": "implemented"}
            errors = coverage.validate_manifest(
                upstream,
                manifest,
                {"workflow_cancellation/reason", "activity/standalone"},
            )
            self.assertTrue(any("noWorkflow" in e for e in errors), errors)

    def test_build_execution_plan_filtering(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_fixture_repo(root)
            upstream = coverage.discover_features(root)
            manifest = self._base_manifest()
            plan = coverage.build_execution_plan(upstream, manifest, ["workflow_cancellation"])
            self.assertEqual([p["case_id"] for p in plan], ["workflow_cancellation/reason"])
            empty = coverage.build_execution_plan(upstream, manifest, ["activity/standalone"])
            self.assertEqual(empty, [])


if __name__ == "__main__":
    unittest.main()
