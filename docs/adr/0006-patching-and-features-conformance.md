# ADR 0006: Patching, Worker Deployment Versioning, and Conformance

- **Status:** Accepted
- **Date:** 2026-12-16
- **Deciders:** `temporal-sdk-blood` maintainers

## Context

Long-running Temporal workflows must evolve safely while open executions remain in flight, and an unofficial SDK must prove behavioral equivalence against Temporal's cross-SDK feature specification and reference SDKs.

## Decision

1. **Patching API (`patched` / `deprecate_patch`):**
   - Adopt the modern `sdk-core` patching API (`temporal.workflow.patched(id)` and `temporal.workflow.deprecate_patch(id)`) rather than legacy `GetVersion`.
   - Emit `SetPatchMarker` commands (`core_patch` markers and `TemporalChangeVersion` search attributes) matching `temporalio/sdk-core` replay rules.
2. **Worker Deployment Versioning (`DeploymentOptions`):**
   - Configure Worker Deployments via `DeploymentOptions` (`deployment_name`, `build_id`, `default_versioning_behavior: .Pinned | .AutoUpgrade`) on `WorkerConfig`, with per-workflow overrides on `WorkflowRef`, start/child/update `VersioningOverride` (`.Pinned`, `.AutoUpgrade`, `.OneTime`), and `temporal.workflow.current_deployment_version()`.
   - Provide `Client` Worker Deployment management RPCs (`describe_worker_deployment`, `set_worker_deployment_current_version`, `set_worker_deployment_ramping_version`, etc.).
3. **Conformance & Cross-SDK Verification Gates:**
   - Run the `temporalio/features`-aligned live + mandatory-replay conformance suite (`scripts/run-features.sh`) in CI.
   - Verify all standalone contract samples (`samples/`) both hermetically and live against `temporal server start-dev` (`scripts/run-samples.sh`), and validate Blood / Rust / Go history equivalence and raw-history replay compatibility (`scripts/compare-sample-histories.sh`).
   - Model-check core runtime concurrency invariants in TLA+ with TLC 1.7.4 (`formal/tla/`, `scripts/run-formal.sh`) and run `verify.Spec.linearizable` suites under ThreadSanitizer.

## Consequences

- Workflow code evolution uses the same markers and versioning behaviors as Temporal's Core-backed official SDKs (Rust, Python, TypeScript, .NET, Ruby).
- Behavioral regressions and nondeterminism bugs are caught automatically by live conformance, mandatory replay, cross-SDK replay, and formal model checking.
