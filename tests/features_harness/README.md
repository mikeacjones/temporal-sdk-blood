# `temporalio/features` Conformance Harness (`tests/features_harness/`)

Pinned upstream [`temporalio/features`](https://github.com/temporalio/features) live conformance harness per [ADR 0006](../../docs/adr/0006-patching-and-features-conformance.md).

## Layout

- [`PINNED_SHA`](PINNED_SHA): Exact upstream `temporalio/features` commit SHA (`9e4400880c517c55ac607f19b61f4ba7e2e2c8f5`).
- [`scenarios.json`](scenarios.json): Schema v2 exhaustive accounting manifest covering all **107** upstream `features/**/feature.*` directories (**108** expanded cases including `runVariants`): **8 implemented** live+replay scenarios and **99 explicitly excluded** entries with concrete reasons.
- [`coverage.py`](coverage.py) & [`coverage_test.py`](coverage_test.py): Standard-library-only upstream discovery, variant expansion, drift detection, and execution-plan helper with fixture-driven unit tests.
- [`blood_runner/`](blood_runner/): Live Blood conformance runner (`features_harness.main`) executing real `temporal.Client` + `temporal.worker.Worker` against `temporal server start-dev` (or `--server`), exporting exact workflow/run history JSON via `temporal workflow show --output json`, asserting scenario-specific history invariants, and enforcing mandatory replay through `temporal.testing.Replayer`.
- [`hermetic_runner/`](hermetic_runner/): Pure-Blood simulator runner (`features_harness_hermetic.main`) retaining the 12 simulator scenarios under `--hermetic` with zero Core FFI, Cargo, or server dependency.
- [`tracing_peer/`](tracing_peer/): Official Temporal Go SDK (`go.temporal.io/sdk`) cross-language participant for `tracing/encoded_headers` (exercising Blood→Blood, Go→Blood, and Blood→Go with the upstream XOR-`0x5a` `binary/encrypted` test codec and W3C `traceparent` verification).
- [`scripts/run-features.sh`](../../scripts/run-features.sh), [`scripts/run-features-test.sh`](../../scripts/run-features-test.sh), [`scripts/run-features-live-test.sh`](../../scripts/run-features-live-test.sh): Orchestration, CLI/drift tests, and real-server smoke + unreachable-server negative control.

## Implemented Live + Mandatory-Replay Scenarios (8 / 107)

| Scenario | Implementation |
|---|---|
| `activity/retry_on_error` | `blood_runner/retry.blood` |
| `deployment_versioning/routing_pinned` | `blood_runner/deployment.blood` |
| `nexus/async_cancellation` | `blood_runner/nexus.blood` |
| `signal/prevent_close` | `blood_runner/signal_close.blood` |
| `tracing/encoded_headers` | `blood_runner/tracing.blood`, `blood_runner/tracing_codec.blood`, `tracing_peer/` |
| `update/validation_replay` | `blood_runner/update_validation.blood` |
| `update/worker_restart` | `blood_runner/update_restart.blood` |
| `workflow_cancellation/reason` | `blood_runner/cancellation.blood` |

## Usage

```sh
# Offline manifest & toolchain check (no network, no server, no Core staticlib)
bash scripts/run-features.sh --check

# Validate full pinned upstream discovery & Blood --list-live catalog (drift gate)
bash scripts/run-features.sh --check-upstream

# Run the 12 pure-Blood simulator scenarios (no server, no Core staticlib)
bash scripts/run-features.sh --hermetic

# Run CLI contract, negative-control, and coverage.py unit tests
bash scripts/run-features-test.sh

# Run live smoke test + independent history check + unreachable-server control
bash scripts/run-features-live-test.sh

# Run all 8 live + mandatory-replay scenarios and emit JSON report + history artifacts
bash scripts/run-features.sh --json-report .artifacts/features/report.json
```

## Updating `PINNED_SHA`

1. Update the 40-hex commit SHA in [`PINNED_SHA`](PINNED_SHA).
2. Run `bash scripts/run-features.sh --check-upstream` to surface any added, removed, renamed, or variant-changed upstream features.
3. Update [`scenarios.json`](scenarios.json) so every eligible `features/**/feature.*` directory is either `implemented` (and wired into `blood_runner/registry.blood`) or `excluded` with a concrete `reason`.
4. Run `bash scripts/run-features-test.sh`, `bash scripts/run-features-live-test.sh`, and `bash scripts/run-features.sh --json-report .artifacts/features/report.json`.
