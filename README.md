![Temporal Blood SDK (Unofficial)](docs/assets/temporal-blood-sdk-banner.png)

[![Blood 0.0.28](https://img.shields.io/badge/Blood-0.0.28-dc1f3a?style=for-the-badge)](https://blood-lang.org)
[![GA Parity 115/115](https://img.shields.io/badge/GA_Parity-115%2F115-2ea44f?style=for-the-badge)](PARITY.md)
[![CI](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/ci.yml?branch=main&style=for-the-badge&label=CI)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/ci.yml)
[![MIT License](https://img.shields.io/badge/License-MIT-blue?style=for-the-badge)](LICENSE)

> [!WARNING]
> **Unofficial pre-alpha SDK.** This is a community-built SDK and is not maintained, supported, or endorsed by Temporal Technologies. Both this SDK and the [Blood programming language](https://blood-lang.org) are in early pre-alpha and will change without backward compatibility; do not use in production. For supported SDKs, see [Temporal's SDK documentation](https://docs.temporal.io/develop).

[Temporal](https://temporal.io/) is a distributed, scalable, durable, and highly available orchestration engine used to execute asynchronous, long-running business logic in a scalable and resilient way.

**Temporal Blood SDK** (`temporal-sdk-blood`) is an unofficial, idiomatic [Blood](https://blood-lang.org) framework for authoring Temporal workflows, activities, workers, Nexus services, and clients — backed by Temporal's Rust Core SDK (`temporalio/sdk-core`) and designed natively around Blood's typed effects, zero-RC ownership, and built-in verification.

Also see:
- [Standalone Runnable Samples](samples/) — `16` standalone Blood projects verified live against `temporal server start-dev` (with 9 verified pairwise against Rust and 6 against Go).
- [Feature Parity Matrix](PARITY.md) — honest feature-by-feature status (**115/115** applicable GA features supported, plus pre-release tracking).
- [Architecture Overview](docs/architecture.md) & [ADRs (`0001`–`0006`)](docs/adr/) — design invariants and Blood + Temporal idioms.
- [Compatibility Matrix](COMPATIBILITY.md) — pinned Blood compiler, `sdk-core`, Temporal Server/CLI, and prebuilt artifact targets.
- [Temporal Application Development Guide](https://docs.temporal.io/develop) — core Temporal concepts.

In addition to features common across Temporal SDKs, the Blood SDK brings several language-native properties:

**Compile-Time Enforced Determinism & Read-Only Views**

Blood has no ambient I/O: host capabilities (`Fs`, `Net`, `Clock`, `Random`, `Env`, `Process`) must be declared in `needs { ... }`. A workflow's `run`, `@Signal`, and `@Update` handlers declare only `needs { temporal.workflow.Workflow }` inside a `caps: []` package — turning accidental network, disk, wall-clock, or OS-randomness calls into **compile-time errors** rather than replay failures. `@Query` handlers and `@Update` validators declare at most `needs { temporal.workflow.View }` (and `@derive(temporal.Workflow)` refuses `mut` / `State<S>` parameters at compile time), paired with runtime `in_read_only_callback` guards (including `cancel_scope` and `cancel_nexus_operation`) for callbacks dispatched inside a live `Workflow` carrier.

**Zero-Derive Plain DTOs**

Plain non-recursive Blood structs and enums (excluding non-string map keys and unsupported shapes) work directly across derived workflows, activities, child workflows, and `.target()` `Client` calls with **zero serialization derives** (no `@derive(temporal.Data)` or `@derive(std.Json)` required). Generated `SignalRef`/`QueryRef`/`UpdateRef` handles, dynamic `str` names, raw `WorkflowRef`/`ActivityRef`, and custom converters use explicit `@derive(temporal.Data)` or `json/protobuf`-default `@derive(temporal.ProtoData)`.

**Zero-Mock Deterministic Testing & Interactive Time Skipping**

Because `temporal.workflow.Workflow`, `temporal.PayloadConverter`, and `temporal.PayloadCodec` are Blood `service`s, workflows run hermetically under `temporal.testing.WorkflowEnvironment` with automatic or manual virtual-clock time skipping, interactive pending-activity inspection (`hold_activity`, `pending_activity`, `.complete()`, `.fail()`), opt-in virtual-time `RetryPolicy` simulation, and strict `Replayer` history verification — no server or global state required.

**Selective Linearity & Built-In Formal Verification**

Real OS/FFI lifecycle owners (`Client`, `Worker`, `RuntimeHandle`, `OtelTracer`, `EphemeralServerHandle`) are `linear` structs that cannot leak, while `WorkflowHandle`, `TypedWorkflowHandle<Resp>`, `UpdateHandle`, and `StandaloneNexusHandle<Resp>` are pure droppable value structs. Concurrency invariants are checked with TLA+ (TLC 1.7.4 in CI), shrinking `std.Tape` property tests, and `verify.Spec.linearizable` under ThreadSanitizer.

---

**Contents**

- [Quick Start](#quick-start)
  - [Installation](#installation)
  - [Implementing a Workflow and Activity](#implementing-a-workflow-and-activity)
  - [Running a Worker](#running-a-worker)
  - [Executing a Workflow](#executing-a-workflow)
- [Usage](#usage)
  - [Client](#client)
    - [Cloud Client (mTLS & API Key)](#cloud-client-mtls--api-key)
    - [Environment Configuration](#environment-configuration)
    - [Data Conversion & External Storage](#data-conversion--external-storage)
  - [Workers](#workers)
    - [Worker Deployments & Versioning](#worker-deployments--versioning)
  - [Workflows](#workflows)
    - [Standalone & Stateful Workflow Definitions](#standalone--stateful-workflow-definitions)
    - [Activities, Child Workflows, Timers & Conditions](#activities-child-workflows-timers--conditions)
    - [Cancellation, Failure Routing & Patching](#cancellation-failure-routing--patching)
    - [Workflow Testing](#workflow-testing)
    - [Workflow Replay](#workflow-replay)
  - [Activities](#activities)
  - [Nexus](#nexus)
  - [Observability & Interceptors](#observability--interceptors)
- [Samples & Parity](#samples--parity)
- [Development](#development)
  - [Prerequisites](#prerequisites)
  - [Building & Testing](#building--testing)
  - [Repository Layout](#repository-layout)
- [License](#license)

---

## Quick Start

### Installation

Install **Blood `0.0.28`** (see [blood-lang.org](https://blood-lang.org)) and [Temporal CLI](https://docs.temporal.io/cli) for a local dev server:

```sh
curl -fsSL https://blood-lang.org/install.sh | sh
export PATH="$HOME/.blood/bin:$PATH"
blood --version
```

Add `temporal`, `temporal.worker`, `temporal.core`, and `temporal.testing` to your project's `package.blood` (see [samples/hello_activity/package.blood](samples/hello_activity/package.blood)):

```blood
Package {
    name: "my_app"
    version: "0.1.0"
    toolchain: "0.0.28"
    entry: "my_app.main"
    caps: [.Clock, .Env, .Scheduler, .Stdio]
    deps: [
        Dep {
            name: "temporal"
            source: .Git { url: "https://github.com/mikeacjones/temporal-sdk-blood.git", tag: "v0.1.0-alpha.1", path: "pkg/temporal" }
        },
        Dep {
            name: "temporal.worker"
            source: .Git { url: "https://github.com/mikeacjones/temporal-sdk-blood.git", tag: "v0.1.0-alpha.1", path: "pkg/temporal.worker" }
            caps: [.Scheduler]
        },
        Dep {
            name: "temporal.core"
            source: .Git { url: "https://github.com/mikeacjones/temporal-sdk-blood.git", tag: "v0.1.0-alpha.1", path: "pkg/temporal.core" }
            caps: [.Clock, .Scheduler]
            allow_ffi: true
            allow_callbacks: ["temporal_blood_on_callback"]
        },
    ]
    test_deps: [
        Dep {
            name: "temporal.testing"
            source: .Git { url: "https://github.com/mikeacjones/temporal-sdk-blood.git", tag: "v0.1.0-alpha.1", path: "pkg/temporal.testing" }
            caps: [.Scheduler]
        },
    ]
}
```

### Implementing a Workflow and Activity

Plain structs need no serialization derives. Annotate standalone functions with `@derive(temporal.Activity)` and `@derive(temporal.Workflow)`:

```blood
pub struct GreetInput {
    pub name: str
}

pub struct GreetOutput {
    pub greeting: str
}

@derive(temporal.Activity)
pub fn greet(input: GreetInput) -> GreetOutput fails { temporal.Failure } {
    if input.name.is_empty() {
        fail temporal.Failure.non_retryable("name must not be empty", "InvalidGreetingInput")
    }
    GreetOutput { greeting: "Hello, ${input.name}!" }
}

@derive(temporal.Workflow)
pub fn say_hello(input: GreetInput) -> GreetOutput
    needs { temporal.workflow.Workflow }
    fails { temporal.Failure }
{
    temporal.workflow.execute_activity(
        greet.target(),
        input,
        temporal.workflow.ActivityOptions {
            start_to_close_timeout: std.time.seconds(10),
        },
    )?
}
```

### Running a Worker

Provide `temporal.core.Runtime` and your generated activity dispatch layer (`greet.Dispatch`), then connect a client and run the worker:

```blood
provide { temporal.core.Runtime, greet.Dispatch } {
    let client = temporal.Client.connect()?
    defer temporal.Client.close(move client)?

    let worker = temporal.worker.Worker.new(
        client,
        temporal.WorkerConfig { task_queue: "hello-activity" },
        temporal.WorkflowRegistry.of([say_hello.registration()]),
    )?
    worker.run()?
}
```

### Executing a Workflow

Start a local Temporal dev server and run [samples/hello_activity/](samples/hello_activity/) in worker and client modes (or via the Temporal CLI):

```sh
# 1. Start a local Temporal dev server
temporal server start-dev --headless &

# 2. Start the worker
(cd samples/hello_activity && blood run) &

# 3. Execute a workflow using the built-in Blood client or Temporal CLI
(cd samples/hello_activity && blood run -- --client Temporal)
# => Hello, Temporal!

temporal workflow execute \
  --task-queue hello-activity \
  --type say_hello \
  --input '{"name":"Temporal"}'
# => {"greeting":"Hello, Temporal!"}
```

---

## Usage

### Client

`temporal.Client` is a `linear` handle that manages the underlying gRPC connection. Always close it via `defer temporal.Client.close(move client)?`. `WorkflowHandle`, `TypedWorkflowHandle<Resp>`, and `UpdateHandle` are pure droppable value structs that take `client` on RPC calls:

```blood
provide { temporal.core.Runtime } {
    let client = temporal.Client.connect()?
    defer temporal.Client.close(move client)?

    let handle = client.start_workflow(
        OrderWorkflow.run,
        "order-42",
        temporal.StartWorkflowOptions {
            workflow_id: "order-42",
            task_queue: "orders",
        },
    )?

    let status = handle.query(client, OrderWorkflow.status, ())?
    let _held = handle.execute_update(client, OrderWorkflow.set_hold, true)?
    let receipt = handle.result(client)?
}
```

`Client` also supports `signal`, `signal_with_start`, `start_update`, `execute_update`, `start_update_with_start`, `execute_update_with_start`, `cancel`, `terminate`, `describe`, `fetch_history`, `list_workflows`, `count_workflows`, Schedules (with conflict retry), Async & Standalone Activities, Namespaces, Worker Deployments, and Standalone Nexus Operations.

#### Cloud Client (mTLS & API Key)

Configure `temporal.ClientConfig` with `tls` (`temporal.TlsConfig`, including multi-SAN / `disable_host_verification` policies via `rustls-webpki`) and/or `api_key`:

```blood
let client = temporal.Client.connect(temporal.ClientConfig {
    target_url: "https://<namespace>.<account>.tmprl.cloud:7233",
    namespace_name: "<namespace>.<account>",
    api_key: api_key.clone(),
    tls: .Some(temporal.TlsConfig {}),
})?
defer temporal.Client.close(move client)?
```

#### Environment Configuration

`pkg/temporal.env` (`temporal.env.System`) loads Temporal TOML profiles, environment overrides, TLS credentials, and remote codec endpoints cleanly outside the pure `pkg/temporal` package.

#### Data Conversion & External Storage

Data conversion runs through a 3-layer pipeline:

1. **`PayloadConverter`** (synchronous, deterministic): zero-derive structural DTOs, explicit `@derive(temporal.Data)`, and `json/protobuf`-default `@derive(temporal.ProtoData)` (decoding both `json/protobuf` and `binary/protobuf`).
2. **`PayloadCodec`** (runs outside the workflow carrier): encryption, compression, or remote HTTP codecs via `pkg/temporal.codec_server` (`CodecServer` + `RemoteCodecTransport.Http`).
3. **`PayloadSizeLimits` & `ExternalStorageDriver`**: warning/error thresholds and claim-check offloading via `pkg/temporal.storage`.

### Workers

`temporal.worker.Worker` is a `linear` handle that runs workflow, activity, and Nexus pollers with parked sticky workflow carriers, deadlock detection, and graceful shutdown.

On this branch, build a separate `temporal.WorkerOptions` for each task queue. The following example runs the workflow from the quick start and reads an activity flag at the application boundary. The pinned alpha release in the installation example uses the earlier `Worker.new` API.

```blood
provide { std.sys.SystemEnv, temporal.core.Runtime } {
    let client = temporal.Client.connect()?
    defer temporal.Client.close(move client)?

    let run_greetings = (std.sys.Env.var("RUN_GREETINGS") ?? "true") == "true"
    let options = temporal.WorkerOptions.new("hello-activity")
        .register_workflow(say_hello.registration())
        .register_activity(greet.registration(), run_greetings)
    let worker = temporal.worker.Worker.from_options(client, move options)?
    worker.run()?
}
```

When the flag is false, another worker must handle the greeting activity on that queue. An activity-only worker can register just `greet.registration()`. A workflow and an activity must both be registered to enable local activities. Construction fails before Core allocation if no task type remains enabled. Use `WorkerOptions.from_config(config)` to preserve explicit configuration restrictions, including `enable_nexus`, and `.with_plugin(plugin)` for worker plugins.

Standalone functions that use only `temporal.activity.Activity` or have no effects run directly. For activities with additional effects, supply the function's `.Dispatch` layer and its dependencies. For services, provide the implementation and generated layer at the application boundary. Each worker selects which operations from that stack it accepts, including Nexus cancellation requests.

```blood
provide {
    temporal.core.Runtime,
    temporal.worker.ActivityContext,
    temporal.worker.NexusContext,
    BillingLive,
    Billing.Dispatch,
    PaymentsLive,
    Payments.NexusDispatch,
} {
    let client = temporal.Client.connect()?
    defer temporal.Client.close(move client)?
    let options = temporal.WorkerOptions.new("payments")
        .register_activities(Billing.registration())
        .register_nexus_service(Payments.registration())
    let worker = temporal.worker.Worker.from_options(client, move options)?
    worker.run()?
}
```

Both service registration methods also accept an optional boolean. Omit the activity group for a Nexus-only worker. Duplicate enabled Nexus service names fail construction. See [the two-queue integration test](pkg/temporal.integration/worker_options_tests.blood) for concurrent workers sharing one client.

`Worker.from_options` returns a linear `RegisteredWorker<H>` with an inferred handler type. Use `worker.shutdown_handle()` before `worker.run()`, or `worker.close()` to release an unstarted worker. Existing `Worker.new`, `WorkflowRegistry`, and dispatch stacks remain available for applications that wire handlers at run time.

#### Worker Deployments & Versioning

Configure `WorkerDeploymentOptions` on `WorkerConfig` (`deployment_name`, `build_id`, `default_versioning_behavior: .Pinned | .AutoUpgrade`) and override per-workflow behavior on `WorkflowRef`. Inside workflows, call `temporal.workflow.current_deployment_version()` and `temporal.workflow.patched(id)` / `deprecate_patch(id)`.

### Workflows

#### Standalone & Stateful Workflow Definitions

Use `@derive(temporal.Workflow)` on either a standalone `pub fn` or a stateful `pub service` with `@temporal.Init`, `@temporal.Signal`, `@temporal.Query`, and `@temporal.Update` (with optional `validator`):

```blood
@derive(temporal.Workflow)
pub service Order {
    @temporal.Init
    fn init(id: str) -> OrderState

    fn run(state: temporal.workflow.State<OrderState>, id: str) -> str
        fails { temporal.Failure }

    @temporal.Query
    fn status(state: OrderState) -> str

    @temporal.Update(validator: "validate_hold")
    fn set_hold(mut state: OrderState, hold: bool) -> bool
        fails { temporal.Failure }

    fn validate_hold(state: OrderState, hold: bool)
        fails { temporal.Failure }
}
```

#### Activities, Child Workflows, Timers & Conditions

Workflows interact with Temporal through durable single-turn handles (`ActivityHandle<T>`, `LocalActivityHandle<T>`, `TimerHandle`, `ChildWorkflowHandle<T>`, `NexusOperationHandle<T>`):

- `temporal.workflow.execute_activity` / `start_activity` and `execute_local_activity` / `start_local_activity`
- `temporal.workflow.sleep(duration)` / `start_timer(duration)`
- `temporal.workflow.wait_condition` / `wait_condition_timeout`
- `temporal.workflow.join2` / `join_all` and biased non-auto-cancelling `select2` / `select_any`
- `temporal.workflow.start_child_workflow` / `execute_child_workflow`, `signal_external_workflow`, `cancel_external_workflow`, `continue_as_new`, and `signal_with_start`
- `temporal.workflow.with_event_group` for explicit Event Group scopes

#### Cancellation, Failure Routing & Patching

- Use `temporal.workflow.with_cancel_scope` for scoped cancellation and `temporal.workflow.with_detached_cancellation` for cleanup (never executed during cache eviction).
- Only `temporal.Failure` fails a Workflow Execution; panics, `PayloadError`, codec errors, and nondeterminism fail only the Workflow Task (matching Temporal Core SDK semantics).
- Use `temporal.workflow.patched("v2-fix")` and `temporal.workflow.deprecate_patch("v1-fix")` for safe in-flight workflow evolution.

#### Workflow Testing

`temporal.testing.WorkflowEnvironment` executes workflows deterministically in pure Blood with automatic or manual virtual-clock time skipping, activity mocking, interactive pending-activity inspection, and opt-in virtual-time `RetryPolicy` simulation (`TestEnvConfig { simulate_activity_retries: true }`):

```blood
@tag("sample-hermetic")
test "say_hello supports interactive activity completion" {
    provide { temporal.testing.TestServices } {
        let env = temporal.testing.WorkflowEnvironment.new(
            temporal.WorkflowRegistry.of([say_hello.registration()]),
        )
        env.hold_activity(greet.target())

        let run = env.start_workflow(say_hello.target(), GreetInput { name: "Ada" })?

        let pending = env.pending_activity(run, greet.target())?
        assert pending.input.name == "Ada"
        pending.complete(mut env, GreetOutput { greeting: "Welcome, Ada!" })?

        let output = run.result(mut env)?
        assert output.greeting == "Welcome, Ada!"
    }
}
```

#### Workflow Replay

Use `temporal.testing.Replayer` to replay recorded Temporal JSON event histories and detect non-determinism before deploying workflow changes.

### Activities

Define single-function activities with `@derive(temporal.Activity)` or group related activities into a `caps: []` service with `@derive(temporal.Activities)`:

```blood
@derive(temporal.Activities)
pub service Billing {
    fn charge(req: ChargeReq) -> ChargeReceipt fails { temporal.Failure }
    fn refund(req: RefundReq) -> () fails { temporal.Failure }
}
```

Inside activities, use `temporal.activity.info()`, `heartbeat`, `sleep`, `check_canceled`, `cancellation_reason`, and `is_worker_shutdown`. For asynchronous completion from a client (`task_token: Vec<u8>` must be non-empty, `result` must implement `temporal.Data`):

```blood
let handle = client.get_async_activity_handle(move task_token)?
handle.complete(client, result)?
```

### Nexus

Define typed Nexus services with `@derive(temporal.NexusService)` supporting both synchronous handlers and workflow-run operations:

```blood
@derive(temporal.NexusService)
pub service Payments {
    fn authorize(req: ChargeReq) -> ChargeReceipt fails { temporal.nexus.HandlerError }
}
```

- Workflows call Nexus operations via `NexusClient`:
  ```blood
  let nexus = temporal.workflow.create_nexus_client(ECHO_ENDPOINT)
  let response = nexus.execute_operation(EchoNexus.echo, req)?
  ```
  For asynchronous operations:
  ```blood
  let handle = nexus.start_operation(EchoNexus.echo_async, req)?
  let response = handle.result()?
  ```
  Workflows also support workflow-originated `temporal.workflow.signal_with_start`.
- Clients can also start, poll, describe, cancel, terminate, delete, list, and count Standalone Nexus Operations via `Client.start_nexus_operation` / `execute_nexus_operation` (returning a pure droppable `StandaloneNexusHandle<Resp>`).

### Observability & Interceptors

- **Tracing:** `OtelTracer` (`OtlpHttp`, `OtlpGrpc`, `InMemory`) with W3C `traceparent` propagation across client, workflow, activity, and cross-language peers.
- **Metrics:** `Meter` counters, histograms, and gauges.
- **Interceptors & Context Propagation:** `ClientInterceptor`, `WorkflowInbound`, and `ContextPropagator`.

---

## Samples & Parity

- **`16` standalone runnable samples** — see [samples/README.md](samples/README.md) and [docs/sample-parity.md](docs/sample-parity.md) for the authoritative catalog (`hello_activity`, `hello_timer`, `hello_signal_query_update`, `hello_child_workflow`, `hello_continue_as_new`, `hello_local_activity`, `hello_cancellation_saga`, `hello_patching`, `hello_nexus`, `hello_schedule`, `hello_codec_encryption`, `money_transfer`, `activity_retry`, `parallel_activities`, `updatable_timer`, and `safe_message_handlers`). All 16 are verified hermetically and live against `temporal server start-dev`, with 9 verified pairwise against Rust and 6 verified pairwise against Go in the cross-SDK history and replay matrix.
- **GA Parity:** **`115/115`** applicable GA features supported (`0` partial, `0` missing, `4` N/A), plus pre-release tracking in [PARITY.md](PARITY.md).

---

## Development

[![CI](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/ci.yml?branch=main&style=for-the-badge&label=CI)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/ci.yml)
[![Core FFI & Live](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/core-ffi-live.yml?branch=main&style=for-the-badge&label=Core%20FFI%20%26%20Live)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/core-ffi-live.yml)
[![Formal TLC](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/formal.yml?branch=main&style=for-the-badge&label=Formal%20TLC)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/formal.yml)
[![Sanitizers](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/sanitizers.yml?branch=main&style=for-the-badge&label=Sanitizers)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/sanitizers.yml)
[![Cross-SDK Replay](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/cross-replay.yml?branch=main&style=for-the-badge&label=Cross-SDK%20Replay)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/cross-replay.yml)
[![Features Conformance](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/features.yml?branch=main&style=for-the-badge&label=Features)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/features.yml)
[![History Corpus](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/history-corpus.yml?branch=main&style=for-the-badge&label=History%20Corpus)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/history-corpus.yml)
[![Omes Load Harness](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/omes.yml?branch=main&style=for-the-badge&label=Omes)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/omes.yml)

### Prerequisites

- **Blood `0.0.28`** (pinned in `workspace.blood`; see [COMPATIBILITY.md](COMPATIBILITY.md)).
- **Clang 16+** (Xcode Command Line Tools on macOS 15+ arm64; `clang` on Linux x86-64 / arm64).
- **Temporal CLI** (`temporal server start-dev`) for live E2E, sample, and conformance suites.
- **Java 17+ or Docker** for local TLA+ TLC model checking (`scripts/run-formal.sh`).

### Building & Testing

```sh
# Fast inner loop & CI finish gate
blood check --all-errors
blood lint
blood test --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast
blood test --tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fuzz 50
blood test --release --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live
blood test --release --guard --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live

# Formal verification (TLA+ TLC 1.7.4) & linearizability under TSan
bash scripts/run-formal.sh
blood test --tsan -k lineariz

# Standalone samples & cross-SDK Blood / Rust / Go replay comparison
bash scripts/run-samples.sh --check
bash scripts/run-samples.sh --hermetic
bash scripts/run-samples.sh --live
bash scripts/compare-sample-histories.sh --check

# Live + mandatory-replay temporalio/features conformance
bash scripts/run-features.sh --check-upstream
bash scripts/run-features.sh --hermetic
bash scripts/run-features.sh --json-report .artifacts/features/report.json
```

### Repository Layout

| Path | Contents |
|---|---|
| `workspace.blood` | Blood workspace manifest and toolchain pin (`0.0.28`) |
| `blood-lint.json` | Blood linter configuration (`{"lexicon": true}`) |
| `pkg/temporal/` | Pure Blood SDK (`caps: []`, zero FFI): workflows, activities, Nexus contracts, clients, data/failure/header codecs, interceptors/metrics/tracing, retry policy, history translation, and `Core.Memory` |
| `pkg/temporal.worker/` | Live Worker runtime (`caps: [.Scheduler]`, zero FFI): `linear struct Worker`, workflow/activity/Nexus pollers, sticky carriers, deadlock detection, and graceful shutdown |
| `pkg/temporal.codec_server/` | Standalone HTTP/1.1 `CodecServer` & `RemoteCodecTransport.Http` (`caps: [.Net, .Scheduler]`) |
| `pkg/temporal.env/` | Host environment, filesystem, and secret-resolver adapters (`caps: [.Env, .Fs, .Net, .Process]`) |
| `pkg/temporal.storage/` | External payload storage drivers (`caps: [.Fs]`) |
| `pkg/temporal.core/` | Isolated `temporalio/sdk-core` C/Rust FFI bridge (`temporal.core.Runtime`, `rustls-webpki` TLS verifier, `OtelTracer`) |
| `pkg/temporal.testing/` | Pure-Blood deterministic testing harness (`WorkflowEnvironment`, interactive `PendingActivity`, virtual-time retries, `Replayer`, `ServerEnvironment`) |
| `pkg/temporal.integration/` | Live dev-server E2E test suite (`@tag("live-server", "core-ffi")`) |
| `samples/` | `16` standalone runnable Blood sample projects (`scripts/run-samples.sh`) |
| `tests/sample_harness/` | Native Blood `0.0.28` sample & cross-SDK history/replay harness |
| `tests/features_harness/` | Live + mandatory-replay `temporalio/features` conformance harness & Go tracing peer |
| `formal/tla/` | TLA+ specifications verified with TLC 1.7.4 (`scripts/run-formal.sh`) |
| `docs/` | Architecture docs, ADRs (`0001`–`0006`), research notes, and README banner asset |

## License

MIT — see [LICENSE](LICENSE).
