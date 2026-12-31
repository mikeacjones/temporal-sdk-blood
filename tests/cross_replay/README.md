# Cross-SDK Replay & Sample History Comparison (`tests/cross_replay/`)

Verifies wire-level history and replay compatibility across **`temporal-sdk-blood`**, pinned official [`temporalio/sdk-rust`](../../third_party/sdk-rust) (`temporalio-sdk 1.4.0` + `temporalio-sdk-core 0.13.0`), and pinned official [`go.temporal.io/sdk`](go_harness/go.mod) (`v1.34.0`).

## Suite 1: Core Bidirectional Rust ↔ Blood Replay (`scripts/cross-replay.sh`)

Drives 5 core scenarios (+ strict nondeterminism negative control) across Rust `WorkflowReplayer` and Blood `temporal.testing.Replayer`:

| Scenario | Workflow Type | What It Proves |
| --- | --- | --- |
| `activity_retries` | `ActivityRetryWorkflow` | Multi-attempt activity retry (`FlakyActivity` fails attempts 1–2, succeeds attempt 3) |
| `cancel_with_cleanup` | `CancelWithCleanupWorkflow` | Workflow + `WaitCancellationCompleted` activity cancellation with detached cleanup (`CleanupActivity`) |
| `signal_query_update` | `SignalQueryUpdateWorkflow` | Signal (`increment`), read-only query (`get_counter`), validated update (`set_counter`), and `wait_condition` |
| `continue_as_new` | `ContinueAsNewWorkflow` | Run 1 `StepActivity` followed by `ContinueAsNewWorkflowExecution` |
| `compatible_evolution` | `CompatibleEvolutionWorkflow` | Recorded with v1 (`timeout=10s`, `max_attempts=2`), replayed with v2 (`timeout=30s`, `max_attempts=5`, `backoff=3.0`) without nondeterminism |
| `negative_nondeterminism` | `IncompatibleEvolutionWorkflow` | Negative control proving both Rust `WorkflowReplayer` and Blood `Replayer` reject incompatible activity-type changes specifically as nondeterminism |

## Suite 2: Live Cross-SDK Sample History Comparison & Replay Matrix (`scripts/compare-sample-histories.sh`)

Runs equivalent canonical sample workflows in **Blood**, **Rust**, and **Go** against one shared live `temporal server start-dev` on isolated task queues using each sample's declarative `samples/<name>/expected.json` contract (orchestrated by the native Blood `tests/sample_harness/` runner), compares normalized histories pairwise, replays complete raw histories across all enabled SDK directions (**63 positive combinations**, plus individual Continue-As-New runs, child workflow histories, and multi-case variants), and verifies genuine nondeterminism negative controls.

Blood sample replay stages the **actual** `samples/<name>/*.blood` workflow sources with [`blood_harness/sample_replay.blood`](blood_harness/sample_replay.blood) in an isolated pure-Blood package so replayed workflows can never drift from shipped samples.

### Coverage Matrix (`tests/cross_replay/sample_matrix.json`)

| Sample | Blood | Rust | Go | Replay Directions | Notes |
| --- | :---: | :---: | :---: | :---: | --- |
| `hello_activity` | Required | Required | Required | 9 (3×3) | Activity invocation & DTOs |
| `hello_timer` | Required | Required | Required | 6 + 3 excluded | Durable timer (`0.100s`); all 3 SDKs match normalized histories, while raw Go↔Core timer replay is explicitly excluded due to upstream `sdk-core` (`timerId=seq`) vs `go.temporal.io/sdk` (`timerId=eventId`) convention |
| `hello_signal_query_update` | Required | Required | Required | 9 (3×3) | Signal, query, validated update |
| `hello_child_workflow` | Required | Required | Required | 9 (3×3) | Parent + individual child history replay |
| `hello_continue_as_new` | Required | Required | Required | 9 (3×3) | Individual Run 1 & Run 2 replay |
| `money_transfer` | Required | Required | Required | 9 (3×3) | All 4 cases live + normalized match; Go replays `successful_transfer` and `deposit_failure_refund` from Core raw histories (update-then-activity cases gated on Go `langUsedFlags [3,4]` excluded for Core→Go replay) |
| `hello_local_activity` | Required | Required | Deferred | 4 (2×2) | Go uses a different local-activity marker convention than Core (`core_local_activity`) |
| `hello_cancellation_saga` | Required | Required | Deferred | 4 (2×2) | Go cancellation/activity-cancellation parity tracked separately |
| `hello_patching` | Required | Required | Deferred | 4 (2×2) | Go uses `GetVersion` / `Version` markers rather than Core `core_patch` markers |
| `hello_nexus` | Required | Deferred | Deferred | — | Deferred to follow-up |
| `hello_schedule` | Required | Deferred | Deferred | — | Deferred to follow-up |
| `hello_codec_encryption` | Required | Deferred | Deferred | — | Deferred to follow-up |

Total positive replay matrix: **63 active raw-history replay combinations** (`5 × 9 + 6 + 3 × 4`, plus 3 explicitly documented upstream `hello_timer` Go↔Core `timerId` exclusions).

### Semantics & Limitations

- **Always replay complete raw histories:** Normalized histories (`history.normalized.json`) are comparison artifacts; all SDK replayers consume the unmodified Temporal CLI raw histories (`history.raw.json`).
- **Strict negative-control classification:** Replayers distinguish genuine nondeterminism (`NONDETERMINISM:` / exit code `10` in Rust & Go; `ReplayError.NonDeterminism` in Blood) from history parsing errors, unknown workflow types, and registration errors.
- **Explicit Go exclusions:** `hello_local_activity`, `hello_patching`, and `hello_cancellation_saga` are explicitly marked `deferred` for Go in `sample_matrix.json` rather than stripping meaningful markers to force artificial equivalence.

## Usage

```sh
# Suite 1: Existing Rust <-> Blood core replay
bash scripts/cross-replay.sh --check
bash scripts/cross-replay.sh

# Suite 2: Cross-SDK Blood / Rust / Go sample history comparison & replay
bash scripts/compare-sample-histories.sh --check
bash scripts/compare-sample-histories-test.sh
bash scripts/compare-sample-histories.sh --sample hello_activity --sdk rust,go
bash scripts/compare-sample-histories.sh --histories-dir .artifacts/cross-sdk
```
