# Samples (`temporal-sdk-blood`)

Each of the **16 canonical directories** under `samples/<name>/` is a **standalone runnable Blood project** with its own `package.blood` (importing `temporal-sdk-blood` via `.Git` tags), `package.lock`, `main.blood`, `workflow.blood`, `workflow_tests.blood`, `expected.json`, and `README.md`. `package.blood` pins `tag: "v0.1.0-alpha.1"`; during local development and CI, `scripts/run-samples.sh` transparently rewrites the `.Git` sources to a local mirror of the current checkout. Once `v0.1.0-alpha.1` is published and sample lockfiles are refreshed against that tag, copying any `samples/<name>/` directory runs `blood test` or `blood run` standalone with zero edits, zero build scripts, and zero Rust toolchain.

See [Sample concept coverage](../docs/sample-parity.md) for the complete catalog of Temporal sample patterns.

Every sample in this directory is auto-discovered and verified in CI against the current checkout via an isolated local `file://` Git mirror (`scripts/run-samples.sh`) in both pure-Blood hermetic mode (`--hermetic`) and live Temporal dev-server contract mode (`--live`).

## Runnable Contract Model

Every sample under `samples/<name>/` satisfies the unified runnable contract model:

- `package.blood`: declares `name: "samples.<name>"`, `entry: "samples.<name>.main"`, `.Git` SDK deps, `allow_ffi: true` scoped strictly to `temporal.core`, exact `allow_callbacks: ["temporal_blood_on_callback"]`, zero sample-local `ffi:` blocks, and zero `std.Unsafe`.
- `package.lock`: committed dependency resolution.
- `main.blood`: standalone worker accepting `--server`, `--namespace`, `--task-queue` (and `--codec-port` for `hello_codec_encryption`).
- `workflow.blood` & `activities.blood`: pure-Blood workflow/activity logic using plain or `@derive(temporal.Data)` DTOs.
- `workflow_tests.blood`: `@tag("sample-hermetic")` deterministic `WorkflowEnvironment` / `Replayer` tests, staged into an isolated pure-Blood `caps: []` package excluding `main.blood` under `--hermetic` (0 lint findings, VM + native release).
- `expected.json`: declarative execution, output, and normalized event-history contract validated strictly against [expected.schema.json](expected.schema.json) and verified under `--live` against a real `temporal server start-dev` with artifact capture under `.artifacts/samples/<name>/`.
- `README.md`: copy-paste server, worker, CLI, and harness commands.

## Running Samples Locally

```sh
# Run any sample's worker directly
cd samples/hello_activity
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue hello-activity

# Validate all 16 sample manifests, locks, and expected.json contracts hermetically
bash scripts/run-samples.sh --check

# Run all 16 samples in pure-Blood hermetic mode (caps: [], 0 lint findings, VM + release)
bash scripts/run-samples.sh --hermetic

# Run all 16 samples live against temporal server start-dev
bash scripts/run-samples.sh --live

# Run a single sample live against an existing server
bash scripts/run-samples.sh --live --sample money_transfer --server 127.0.0.1:7233

# Run the runner harness self-test suite
bash scripts/run-samples-test.sh
```

## Canonical 16-Sample Catalog

| Sample | Package | Tier | What It Demonstrates |
|---|---|---|---|
| [hello_activity](hello_activity/README.md) | `samples.hello_activity` | `hermetic+live` | Zero-derive plain DTOs (`GreetInput`/`GreetOutput`), unified `@derive(temporal.Workflow)` + `@derive(temporal.Activity)`, `greet.target()`, `provide { temporal.core.Runtime }`, and live `ActivityTask*` contract |
| [hello_timer](hello_timer/README.md) | `samples.hello_timer` | `hermetic+live` | Durable timers via `temporal.workflow.sleep(std.time.millis(...))`, virtual-clock auto-time-skipping in `WorkflowEnvironment`, and live `TimerStarted`/`TimerFired` history verification |
| [hello_signal_query_update](hello_signal_query_update/README.md) | `samples.hello_signal_query_update` | `hermetic+live` | Stateful `@derive(temporal.Workflow)` (`Counter`), `@temporal.Init`, `@temporal.Signal`, compile-time read-only `temporal.workflow.View` `@temporal.Query`, validated `@temporal.Update` (including rejected update leaving state unchanged), and live interaction `steps` |
| [hello_child_workflow](hello_child_workflow/README.md) | `samples.hello_child_workflow` | `hermetic+live` | Parent workflow (`run_parent`) executing typed child workflow (`greet_child`) via `execute_child_workflow`, with full parent + child history and output causality verification (`expected_children`) |
| [hello_continue_as_new](hello_continue_as_new/README.md) | `samples.hello_continue_as_new` | `hermetic+live` | Multi-run state handoff via `temporal.workflow.continue_as_new`, verified across two linked runs (`expected_runs`) with carried input, final output, and cyclic/extra-run detection |
| [hello_local_activity](hello_local_activity/README.md) | `samples.hello_local_activity` | `hermetic+live` | Local activity execution via `execute_local_activity(compute_quote.target(), ...)`, verified `core_local_activity` `MarkerRecorded` event with zero remote `ActivityTaskScheduled` events |
| [hello_cancellation_saga](hello_cancellation_saga/README.md) | `samples.hello_cancellation_saga` | `hermetic+live` | Heartbeat-enabled `temporal.activity.sleep` activity, `WaitCancellationCompleted`, `Failure.is_canceled()`, detached Saga cleanup via `with_detached_cancellation`, and unhandled cancellation boundary test |
| [hello_patching](hello_patching/README.md) | `samples.hello_patching` | `hermetic+live` | ADR-0006 `patched("greeting-v2")` + `deprecate_patch`, live `core_patch` marker + `TemporalChangeVersion` search attribute verification, committed fixtures under `histories/`, compatible replay, and `ReplayError.NonDeterminism` rejection |
| [hello_nexus](hello_nexus/README.md) | `samples.hello_nexus` | `hermetic+live` | `@derive(temporal.NexusService)` (`Echo`) with declarative `setup.nexus_endpoints` provisioning & cleanup, live sync Nexus operation causality (`NexusOperationScheduled` -> `NexusOperationCompleted`), and workflow-backed async coverage in `workflow_tests.blood` |
| [hello_schedule](hello_schedule/README.md) | `samples.hello_schedule` | `hermetic+live` | Programmatic paused Blood Schedule creation (`--create-schedule`, `create_report_schedule`), declarative harness schedule (`setup.schedules`), deterministic `temporal schedule trigger`, execution resolution, `TemporalScheduledById` history verification, and automatic cleanup |
| [hello_codec_encryption](hello_codec_encryption/README.md) | `samples.hello_codec_encryption` | `hermetic+live` | RFC 8439 `PayloadCodec.ChaCha20Poly1305` + built-in HTTP `temporal.codec_server.CodecServer` (`--codec-port` / `--codec-endpoint`), raw encrypted history verification (`binary/encrypted`, `encryption-key-id`, zero plaintext sentinel), plus wrong-key and tampered-ciphertext tests |
| [money_transfer](money_transfer/README.md) | `samples.money_transfer` | `hermetic+live` | Flagship stateful Money Transfer showcase with multi-case live `expected.json` (`successful_transfer`, `approval_required`, `deposit_failure_refund`, `invalid_approval_rejected`) and `Replayer` cancellation compensation tests |
| [activity_retry](activity_retry/README.md) | `samples.activity_retry` | `hermetic+live` | Activity `RetryPolicy`, timeout scopes, retryable vs. non-retryable and policy-excluded error classification, heartbeat checkpoint recovery across retries, virtual-time retry simulation, and multi-case live `expected.json` (`resume`, `invalid`) |
| [parallel_activities](parallel_activities/README.md) | `samples.parallel_activities` | `hermetic+live` | Fan-out/fan-in with `join_all` (input order), `completion_order` (`select_any` drain), and canceling `pickfirst` (`with_cancel_scope`, explicit cancellation, `Failure.is_canceled()` cause-chain drain), deterministic same-turn bias tests, and multi-case live `expected.json` (`join`, `order`, `race`) |
| [updatable_timer](updatable_timer/README.md) | `samples.updatable_timer` | `hermetic+live` | Stateful durable timer (`UpdatableTimer`) rescheduled via signal (`reschedule`) or validated update (`reset`) using monotonic revision tokens and `wait_condition_timeout`, manual virtual-time stepping tests, and live `TimerCanceled` + replacement `TimerFired` contract |
| [safe_message_handlers](safe_message_handlers/README.md) | `samples.safe_message_handlers` | `hermetic+live` | Stateful credit ledger (`CreditLedger`) with serialized FIFO admission via non-blocking workflow-local `temporal.workflow.Lock` inside `State` borrows, read-only update validation, explicit settlement, `all_handlers_finished()` draining, and live sequential contention contract |

## Legacy Sample Migration Map (19 -> 12)

Every original hermetic-only sample directory has a documented replacement or SDK test destination:

| Original Legacy Directory | Destination |
|---|---|
| `hello_activity` | `samples/hello_activity/` (canonical runnable) |
| `hello_timer` | `samples/hello_timer/` (canonical runnable) |
| `hello_signal_query_update` | `samples/hello_signal_query_update/` (canonical runnable) |
| `hello_child_workflow` | `samples/hello_child_workflow/` (canonical runnable) |
| `hello_continue_as_new` | `samples/hello_continue_as_new/` (canonical runnable) |
| `hello_local_activity` | `samples/hello_local_activity/` (canonical runnable) |
| `activity_heartbeats_and_cancellation` | `samples/hello_cancellation_saga/` |
| `concurrency_and_cancellation` | `samples/hello_cancellation_saga/` + `pkg/temporal/runtime/{concurrency,cancellation}_tests.blood` |
| `workflow_determinism` | `samples/hello_patching/` + `pkg/temporal/runtime/engine_tests.blood` |
| `nexus_operations` | `samples/hello_nexus/` + `pkg/temporal.integration/nexus_*_tests.blood` |
| `schedules_and_async_activities` | `samples/hello_schedule/` + `pkg/temporal/client/schedules_async_tests.blood` |
| `codec_encryption` | `samples/hello_codec_encryption/` + `pkg/temporal/data_converter_tests.blood` |
| `money_transfer` | `samples/money_transfer/` (standalone worker + CLI, multi-case live) |
| `payload_converter` | `pkg/temporal/sample_payload_converter_tests.blood` |
| `payload_size_limits` | `pkg/temporal/sample_payload_limits_tests.blood` |
| `worker_lifecycle` | `pkg/temporal.worker/sample_lifecycle_tests.blood` + `pkg/temporal.testing/sample_metadata_and_lifecycle_tests.blood` |
| `interceptors_metrics_and_codec_server` | `pkg/temporal/sample_observability_tests.blood` + `pkg/temporal.codec_server/codec_server_tests.blood` |
| `workflow_metadata_and_ui_details` | `pkg/temporal/sample_metadata_tests.blood` + `pkg/temporal.testing/sample_metadata_and_lifecycle_tests.blood` |
| `external_payload_storage` | `pkg/temporal/external_storage_tests.blood` + `pkg/temporal/external_storage_engine_tests.blood` |
