# Official `temporalio/sdk-history-corpus` Replay & Validation Harness

This directory pins upstream [`temporalio/sdk-history-corpus`](https://github.com/temporalio/sdk-history-corpus) at a verified commit SHA (`PINNED_SHA`) and provides a pure-Blood runner (`blood_runner/`) that validates real recorded Temporal workflow histories through:

1. **`temporal.history.parse_history_json`** — parses every recorded `history.json` fixture (both canonical Proto3-JSON and Core/Rust prost-serde event attributes) into `WorkflowActivation` turns and expected `WorkflowCommand` sequences, verifying structural invariants.
2. **`temporal.testing.Replayer`** — executes full deterministic ADR-0003 replay for registered Core-compatible workflow types (`EmptyWorkflow`, `ImmediatelyCompletingWf`, `ParallelWorkflowsWf`, `OneActivityWorkflow`, `SayHelloWorkflow`).

## Running

```sh
# Offline check of PINNED_SHA, Blood runner manifest, and local toolchain
bash scripts/run-history-corpus.sh --check

# Full validation against all pinned rust/ histories (verifies rust/SHA256SUMS)
bash scripts/run-history-corpus.sh

# Bounded run with per-fixture output
bash scripts/run-history-corpus.sh --limit 25 --verbose

# Reuse an existing checkout
bash scripts/run-history-corpus.sh --corpus-dir /path/to/sdk-history-corpus
```
