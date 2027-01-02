![Temporal Blood SDK (Unofficial)](docs/assets/temporal-blood-sdk-banner.png)

[![Blood 0.0.30](https://img.shields.io/badge/Blood-0.0.30-dc1f3a?style=for-the-badge)](https://blood-lang.org)
[![SDK v0.1.0-alpha.3](https://img.shields.io/badge/SDK-v0.1.0--alpha.3-blue?style=for-the-badge)](https://github.com/mikeacjones/temporal-sdk-blood/tree/v0.1.0-alpha.3)
[![GA Parity 115/115](https://img.shields.io/badge/GA_Parity-115%2F115-2ea44f?style=for-the-badge)](PARITY.md)
[![CI](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/ci.yml?branch=main&style=for-the-badge&label=CI)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/ci.yml)
[![MIT License](https://img.shields.io/badge/License-MIT-blue?style=for-the-badge)](LICENSE)

> [!WARNING]
> **Unofficial pre-alpha SDK.** This is a community-built SDK and is not maintained, supported, or endorsed by Temporal Technologies. Both this SDK and the [Blood programming language](https://blood-lang.org) are in early pre-alpha and will change without backward compatibility; do not use in production. For supported SDKs, see [Temporal's SDK documentation](https://docs.temporal.io/develop).

[Temporal](https://temporal.io/) runs long-lived workflows and recovers their progress after failures.

**Temporal Blood SDK** (`temporal-sdk-blood`) is an unofficial [Blood](https://blood-lang.org) framework for writing Temporal workflows, activities, workers, Nexus services, and clients. It combines Blood's typed effects and ownership rules with Temporal's Rust Core SDK (`temporalio-sdk-core`, pinned in [the native bridge](pkg/temporal.core/native/Cargo.toml)).

The Quick Start uses the same **`v0.1.0-alpha.3`** tag as the samples. The rest of this guide describes `main`, including changes since that tag.

- [Standalone Runnable Samples](samples/) — 16 projects with hermetic tests and live contracts.
- [Feature Parity Matrix](PARITY.md) — **115/115** applicable GA features supported, with pre-release features tracked separately.
- [Architecture Overview](docs/architecture.md) and [ADRs (`0001`–`0006`)](docs/adr/) — design decisions and Blood idioms.
- [Compatibility Matrix](COMPATIBILITY.md) — platform and toolchain background. For current pins, see [the workspace](workspace.blood), [sample manifest](samples/hello_activity/package.blood), and [Core archives](pkg/temporal.core/package.blood).
- [Temporal Application Development Guide](https://docs.temporal.io/develop) — core Temporal concepts.

**Compile-Time Enforced Determinism & Read-Only Views**

In a `caps: []` package, workflows cannot provide host capabilities such as `Fs`, `Net`, `Clock`, `Random`, `Env`, or `Process`. Workflow code uses `temporal.workflow.Workflow` for durable operations. Use `temporal.workflow.View` for read-only helpers in queries and update validators. The workflow derive rejects mutable state and `State<S>` parameters in those callbacks, and the runtime guards against commands during read-only dispatch.

**Zero-Derive Plain DTOs**

Derived workflows, activities, child workflows, and client calls using `.target()` can pass plain non-recursive structs and enums without serialization derives. Structural encoding requires supported field types and string map keys. For explicit `WorkflowRef`, `ActivityRef`, `SignalRef`, `QueryRef`, `UpdateRef`, or dynamic names, use types implementing `temporal.Data`. Custom DTOs can derive `temporal.Data` or `temporal.ProtoData`.

**Zero-Mock Deterministic Testing & Interactive Time Skipping**

[`temporal.testing.WorkflowEnvironment`](pkg/temporal.testing/workflow_env.blood) runs workflows without a server. Advance virtual time automatically or manually, run real activity handlers, or hold an activity and inspect it before calling `.complete()` or `.fail()`. Use `Replayer` separately to check recorded histories.

**Selective Linearity & Built-In Formal Verification**

Blood checks that linear resources such as `Client`, `Worker`, `RegisteredWorker<H>`, `RuntimeHandle`, `OtelTracer`, and `EphemeralServerHandle` are consumed. `WorkflowHandle`, `TypedWorkflowHandle<Resp>`, `UpdateHandle`, and `StandaloneNexusHandle<Resp>` are droppable values. CI checks concurrency with TLA+ models, shrinking `std.Tape` property tests, and [linearizability tests](pkg/temporal.worker/worker_shutdown_linearizability_tests.blood) under ThreadSanitizer.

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

Install [Blood **0.0.30**](https://blood-lang.org), Clang, and the [Temporal CLI](https://docs.temporal.io/cli). On Linux x86-64, you can install the pinned compiler by running the [CI installer](scripts/install-blood.sh) from the repository root.

```sh
bash scripts/install-blood.sh --version 0.0.30
export PATH="$HOME/.blood/bin:$PATH"
blood --version
temporal --version
```

For a new project, use this `package.blood`, adapted from [Hello Activity](samples/hello_activity/package.blood). The SDK packages declare version `0.1.0`. The Git tag selects the release. Only `temporal.core` needs FFI and the callback grant. Its [manifest](pkg/temporal.core/package.blood) pins SHA-256 digests for `v0.1.0-core.1` archives on Linux and macOS (arm64 and x64). `temporal.testing` is a test dependency.

```rust
Package {
    name: "my_app"
    version: "0.1.0"
    toolchain: "0.0.30"
    entry: "my_app.main"
    caps: [.Clock, .Env, .Scheduler, .Stdio]
    deps: [
        Dep {
            name: "temporal"
            source: .Git { url: "https://github.com/mikeacjones/temporal-sdk-blood.git", tag: "v0.1.0-alpha.3", path: "pkg/temporal" }
        },
        Dep {
            name: "temporal.worker"
            source: .Git { url: "https://github.com/mikeacjones/temporal-sdk-blood.git", tag: "v0.1.0-alpha.3", path: "pkg/temporal.worker" }
            caps: [.Scheduler]
        },
        Dep {
            name: "temporal.core"
            source: .Git { url: "https://github.com/mikeacjones/temporal-sdk-blood.git", tag: "v0.1.0-alpha.3", path: "pkg/temporal.core" }
            caps: [.Scheduler]
            allow_ffi: true
            allow_callbacks: ["temporal_blood_on_callback"]
        },
    ]
    test_deps: [
        Dep {
            name: "temporal.testing"
            source: .Git { url: "https://github.com/mikeacjones/temporal-sdk-blood.git", tag: "v0.1.0-alpha.3", path: "pkg/temporal.testing" }
            caps: [.Scheduler]
        },
    ]
}
```

### Implementing a Workflow and Activity

Save the following as `main.blood`. The [workflow](samples/hello_activity/workflow.blood) and [activity](samples/hello_activity/activities.blood) share plain DTOs. The sample derives `Eq` and `Show` for testing.

```rust
namespace my_app

@derive(Eq, Show)
pub struct GreetInput {
    pub name: str
}

@derive(Eq, Show)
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

Append this entry point to `main.blood`. It connects to `http://127.0.0.1:7233` in the `default` namespace and registers both task types on `hello-activity`. See the [full entry point](samples/hello_activity/main.blood) for client mode and command-line flags.

```rust
pub fn main() fails { temporal.ClientError, temporal.worker.Error } {
    provide { temporal.core.Runtime } {
        let client = temporal.Client.connect()?
        defer temporal.Client.close(move client)?

        let options = temporal.WorkerOptions.new("hello-activity")
            .register_workflow(say_hello.registration())
            .register_activity(greet.registration())
        let worker = temporal.worker.Worker.from_options(client, move options)?
        worker.run()?
    }
}
```

Run `blood pkg lock` in the new project to resolve the dependencies. The checked-in sample already has a [lockfile](samples/hello_activity/package.lock).

### Executing a Workflow

Run these commands in separate terminals. Wait for the server to start and the worker to poll before executing the workflow.

```sh
# Terminal 1
temporal server start-dev

# Terminal 2, from the repository root
cd samples/hello_activity
blood run

# Terminal 3, from the repository root
cd samples/hello_activity
blood run -- --client Temporal
# Hello, Temporal!
```

To use your own project, run `blood run` in its directory in terminal 2. The CLI can call either worker and returns the [expected greeting](samples/hello_activity/expected.json).

```sh
temporal workflow execute \
  --workflow-id hello-activity-1 \
  --task-queue hello-activity \
  --type say_hello \
  --input '{"name":"Temporal"}'
# Result payload: {"greeting":"Hello, Temporal!"}
```

---

## Usage

### Client

`temporal.Client` is a linear connection handle. Close it with `defer temporal.Client.close(move client)?`. Workflow and update handles are droppable values. Pass the client to their RPC methods.

This example uses the [Counter workflow](samples/hello_signal_query_update/workflow.blood) and its [worker](samples/hello_signal_query_update/main.blood). The workflow waits for the `complete` signal before returning the final value.

```rust
provide { temporal.core.Runtime } {
    let client = temporal.Client.connect()?
    defer temporal.Client.close(move client)?

    let handle = client.start_workflow(
        Counter.target(),
        CounterInput { initial: 10 },
        temporal.StartWorkflowOptions.new("counter-1", "hello-signal-query-update"),
    )?
    let _initial = handle.query(client, CounterWorkflow.get_counter, ())?
    let _updated = handle.execute_update(client, CounterWorkflow.set_counter, 42i64)?
    handle.signal(client, CounterWorkflow.complete, ())?
    let result = handle.result(client)?
}
```

- Use `client.execute_workflow` to start and wait in one call. The client also provides `signal_with_start`, `start_update_with_start`, `execute_update_with_start`, `list_workflows`, and `count_workflows`.
- Use workflow handles for `signal`, `query`, `start_update`, `execute_update`, `cancel`, `terminate`, `describe`, and `fetch_history`.
- [Client APIs](pkg/temporal/client/) also cover schedules, asynchronous activity completion, standalone activities and Nexus operations, namespaces, and worker deployments.
- [Eager Workflow Start](docs/eager-start.md) is opt-in via `.with_eager_execution(true)`. Direct delivery requires a server that enables it and a matching worker with a free slot on the same client connection. Ordinary polling handles a miss.
- On `main`, [Workflow Streams](pkg/temporal/client/stream_subscription.blood) provides `StreamTopic<T>` and `StreamSubscription<T>` for reading across runs. [Retention and deterministic paging](pkg/temporal/streams/log.blood) are internal.

#### Cloud Client (mTLS & API Key)

Supply the namespace, HTTPS endpoint, and API key as strings inside `provide { temporal.core.Runtime }`. For mTLS, set `client_cert` and `client_private_key` on [`temporal.TlsConfig`](pkg/temporal/core.blood) to the certificate and key bytes.

```rust
let client = temporal.Client.connect(temporal.ClientConfig {
    target_url: endpoint.clone(),
    namespace_name: namespace_name.clone(),
    api_key: api_key.clone(),
    tls: .Some(temporal.TlsConfig {}),
})?
defer temporal.Client.close(move client)?
```

#### Environment Configuration

[`temporal.env.System`](pkg/temporal.env/env_host.blood) reads environment variables and files for Temporal TOML profiles, TLS credentials, and remote codec settings. Use `temporal.Client.connect_from_env()` for an eager connection or `temporal.Client.init_from_env()` for a lazy one.

On `main`, [AWS Secrets Manager](docs/aws-secrets.md) profiles can resolve API keys and TLS material through `temporal.env.AwsSecretsManagerDirect` and `temporal.env.AwsSignedTransport`. Both constructors resolve secrets before connecting.

#### Data Conversion & External Storage

The data converter has three stages.

1. **`PayloadConverter`** handles deterministic conversion. `@derive(temporal.ProtoData)` defaults to `json/protobuf` and reads both `json/protobuf` and `binary/protobuf`.
2. **`PayloadCodec`** runs outside the workflow carrier. Options include compression, [encryption](samples/hello_codec_encryption/), and remote codecs using [`RemoteCodecTransport.Http`](pkg/temporal.codec_server/http_transport.blood).
3. **`PayloadSizeLimits` and `ExternalStorageDriver`** apply size thresholds and offload large payloads. The experimental [S3](pkg/temporal.storage/s3.blood) and [GCS](pkg/temporal.storage/gcs.blood) drivers accept HTTP endpoints. Use a TLS proxy or sidecar for HTTPS upstreams.

### Workers

Build one [`temporal.WorkerOptions`](pkg/temporal/worker_options.blood) per task queue. [`temporal.worker.Worker.from_options`](pkg/temporal.worker/worker_options.blood) selects pollers from enabled registrations and returns a linear `RegisteredWorker<H>`. Blood infers `H` from the activity handlers. The worker manages cached workflow carriers, deadlock detection, and graceful shutdown.

| Registration on `WorkerOptions` | Worker-local registry |
|---|---|
| `.register_workflow(say_hello.registration())` | [`WorkflowRegistry`](pkg/temporal/workflows_registry.blood) stores workflow runners and versioning behavior. |
| `.register_activity(greet.registration())` or `.register_activities(Account.registration())` | [`ActivityRegistry<H>`](pkg/temporal/activities_registry.blood) chains typed handlers. Later enabled registrations take precedence. |
| `.register_nexus_service(Echo.registration())` | [`NexusRegistry`](pkg/temporal/nexus_registry.blood) selects services and operations for start and cancel requests. Duplicate enabled service names fail construction. |

`WorkerOptions` builds these registries for you. You can also construct them directly with `temporal.ActivityRegistry.new().register(greet.registration())` and `temporal.WorkflowRegistry.of([say_hello.registration()])`.

The activity and Nexus registration methods accept an optional `enabled` argument, which defaults to `true`. This variant of the Quick Start uses `RUN_GREETINGS` to select whether the worker handles greeting activities.

```rust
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

When `RUN_GREETINGS=false`, another worker must handle `greet` on that queue. An activity-only worker can register just `greet.registration()`. Local activities require both workflow and activity registrations. Construction fails before Core allocation if no task type remains enabled. See the [two-queue integration test](pkg/temporal.integration/worker_options_tests.blood) for workers sharing a client.

Standalone activities with no effects or only `temporal.activity.Activity` run directly. For additional effects, provide the function's `.Dispatch` layer and its dependencies. For an activity service, provide its implementation and generated dispatch layer, as in [Money Transfer](samples/money_transfer/main.blood).

```rust
provide { temporal.core.Runtime, AccountLive, Account.Dispatch } {
    let client = temporal.Client.connect()?
    defer temporal.Client.close(move client)?

    let options = temporal.WorkerOptions.new("money-transfer")
        .register_workflow(money_transfer_registration())
        .register_activities(Account.registration())
    let worker = temporal.worker.Worker.from_options(client, move options)?
    worker.run()?
}
```

For graceful shutdown, obtain `worker.shutdown_handle()` before `worker.run()` and release the linear handle with `temporal.worker.ShutdownHandle.release(move handle)` when done. Use `worker.close()` to release an unstarted worker. [`Worker.new`](pkg/temporal.worker/worker.blood) also accepts a `WorkflowRegistry` for applications that supply dispatch layers at run time.

#### Worker Deployments & Versioning

Use `temporal.WorkerOptions.from_config(move config)` for explicit poller restrictions, tuning, and deployment settings. Enable `WorkerConfig.enable_nexus` for a Nexus worker built this way. Add worker plugins with `.with_plugin(plugin)`. `WorkerTuner` supports fixed, resource-based, and composite tuning. The [slot policy model](pkg/temporal/slot_policy.blood) and [native event bridge](pkg/temporal.core/native/c_shim/slot_events.h) cover custom slot reservation, cancellation, use, and release.

Set [`WorkerConfig.deployment_options`](pkg/temporal/worker_config.blood) to `.Some(options)` where `options` is a `temporal.DeploymentOptions`. Its `version` is a `temporal.WorkerDeploymentVersion` with `deployment_name` and `build_id`. With versioning enabled, set `default_versioning_behavior` to `.Pinned` or `.AutoUpgrade`. See [per-workflow overrides](pkg/temporal.integration/deployment_routing_tests.blood) and `temporal.workflow.current_deployment_version()`.

On `main`, the [AWS Lambda runner](docs/serverless-lambda.md) polls a versioned task queue within each invocation's deadline. Integration tests use a local Runtime API with a live Temporal dev server. Deployment on AWS remains unverified.

### Workflows

#### Standalone & Stateful Workflow Definitions

Use `@derive(temporal.Workflow)` on a standalone `pub fn` such as `say_hello` or a stateful `pub service`. This is the contract for the [Counter sample](samples/hello_signal_query_update/workflow.blood) used in the client example. The sample defines `CounterInput`, `CounterState`, and the `CounterLive` implementation. Its `counter_registration()` helper returns `Counter.registration(serve_counter)`.

```rust
@derive(temporal.Workflow)
pub service Counter {
    @temporal.Init
    fn init(input: CounterInput) -> CounterState

    fn run(state: temporal.workflow.State<CounterState>, _input: CounterInput) -> i64
        fails { temporal.Failure }

    @temporal.Signal
    fn increment(mut state: CounterState, delta: i64)

    @temporal.Signal
    fn complete(mut state: CounterState)

    @temporal.Query
    fn get_counter(state: CounterState) -> i64

    fn validate_set_counter(state: CounterState, next_value: i64)
        fails { temporal.Failure }

    @temporal.Update(validator: "validate_set_counter")
    fn set_counter(mut state: CounterState, next_value: i64) -> i64
        fails { temporal.Failure }
}
```

#### Activities, Child Workflows, Timers & Conditions

Workflows can wait on `ActivityHandle<T>`, `LocalActivityHandle<T>`, `TimerHandle`, `ChildWorkflowHandle<T>`, and `NexusOperationHandle<T>`. The following functions live in `temporal.workflow`.

- `temporal.workflow.execute_activity` / `start_activity` and `execute_local_activity` / `start_local_activity`
- `temporal.workflow.sleep(duration)` / `start_timer(duration)`
- `temporal.workflow.wait_condition` / `wait_condition_timeout`
- `temporal.workflow.join2` / `join_all` and biased non-auto-cancelling `select2` / `select_any`
- `temporal.workflow.start_child_workflow` / `execute_child_workflow` and `continue_as_new`
- [`get_external_workflow_handle(workflow_id)`](pkg/temporal/runtime/child_workflow.blood) followed by `.signal(signal, input)?` or `.cancel()?`, and [`signal_with_start`](pkg/temporal/workflow/signal_with_start.blood)
- `temporal.workflow.with_event_group` for explicit scopes. On `main`, [derived signal and accepted update handlers](pkg/temporal/workflows_derive_groups.blood) also carry implicit event groups from the signal event ID or update ID.

#### Cancellation, Failure Routing & Patching

- Use `temporal.workflow.with_cancel_scope` for scoped cancellation and `temporal.workflow.with_detached_cancellation` for cleanup (never executed during cache eviction).
- By default, an uncaught `temporal.Failure` fails the Workflow Execution. A cancellation failure after a cancellation request cancels it. Panics, payload and codec errors, and nondeterminism fail the Workflow Task. [`FailureRoutingPolicy`](pkg/temporal/determinism.blood) can route selected application error types to task failure.
- Use `temporal.workflow.patched("greeting-v2")` to gate a change and later `temporal.workflow.deprecate_patch("greeting-v2")` to retire the same patch. See [Hello Patching](samples/hello_patching/).

#### Workflow Testing

`temporal.testing.WorkflowEnvironment` runs workflows without a server. It supports automatic or manual virtual time, activity mocks, pending-activity inspection, and opt-in retries with `temporal.testing.TestEnvConfig { simulate_activity_retries: true }`.

Build a registry with `temporal.WorkflowRegistry.of([say_hello.registration()])` or `temporal.WorkflowRegistry.new().register(say_hello.registration())`. This [Hello Activity test](samples/hello_activity/workflow_tests.blood) completes a held activity manually.

```rust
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
        assert pending.attempt == 1

        pending.complete(mut env, GreetOutput { greeting: "Welcome, Ada!" })?
        assert !env.has_pending_activity(run, greet.target())?

        let output = run.result(mut env)?
        assert output.greeting == "Welcome, Ada!"
    }
}
```

For server-backed tests on `main`, pass a `temporal.TimeSkippingConfig` to `StartWorkflowOptions.with_time_skipping`. To change it on a running workflow, use [`handle.set_time_skipping(client, .Some(config))?`](pkg/temporal/client/time_skipping.blood) or pass `.None` to clear it. See the [preview server matrix](docs/research/preview-server-matrix.md) for server flags and limitations.

#### Workflow Replay

Use `temporal.testing.Replayer` with `replay_history_json` or `replay_histories_json` to detect nondeterminism before deploying workflow changes. The [patching tests](samples/hello_patching/workflow_tests.blood) replay histories from before and after a patch.

### Activities

Define a standalone activity with `@derive(temporal.Activity)` or group operations with `@derive(temporal.Activities)`. [Money Transfer](samples/money_transfer/activities.blood) defines `AccountOp` and the following service. The derive generates typed targets such as `AccountActivities.withdraw`.

```rust
@derive(temporal.Activities)
pub service Account {
    fn withdraw(op: AccountOp) -> str fails { temporal.Failure }
    fn deposit(op: AccountOp) -> str fails { temporal.Failure }
    fn refund(op: AccountOp) -> str fails { temporal.Failure }
}
```

Activities that need `temporal.activity.Activity` can call `temporal.activity.info()`, `heartbeat`, `sleep`, `check_canceled`, `cancellation_reason`, and `is_worker_shutdown`. For [asynchronous completion](pkg/temporal/client/async_activity.blood), pass a non-empty `task_token: Vec<u8>` and a result that implements `temporal.Data`.

```rust
let handle = client.get_async_activity_handle(move task_token)?
handle.complete(client, result)?
```

### Nexus

[Hello Nexus](samples/hello_nexus/workflow.blood) defines the `EchoRequest` and `EchoResponse` payloads, the `ECHO_ENDPOINT` constant, and a service with synchronous and workflow-backed operations.

```rust
@derive(temporal.NexusService)
pub service Echo {
    fn echo(req: EchoRequest) -> EchoResponse
        fails { temporal.nexus.HandlerError, temporal.Failure }

    fn echo_async(req: EchoRequest) -> temporal.nexus.OperationOutcome<EchoResponse>
        fails { temporal.nexus.HandlerError, temporal.Failure }
}
```

The [worker](samples/hello_nexus/main.blood) provides `temporal.worker.NexusContext`, `EchoLive`, and `Echo.NexusDispatch` alongside `temporal.core.Runtime`. It registers `Echo.registration()` with `.register_nexus_service` and registers the caller and backing workflows separately.

Inside a workflow, call the synchronous operation with `req: EchoRequest`.

```rust
let client = temporal.workflow.create_nexus_client(ECHO_ENDPOINT)
let response = client.execute_operation(EchoNexus.echo, req)?
```

For a workflow-backed operation, start it and await the handle's result.

```rust
let client = temporal.workflow.create_nexus_client(ECHO_ENDPOINT)
let handle = client.start_operation(
    EchoNexus.echo_async,
    req,
    temporal.workflow.NexusOperationOptions {
        schedule_to_close_timeout: std.time.seconds(30),
    },
)?
let response = handle.result()?
```

For [standalone Nexus operations](pkg/temporal/client/standalone_nexus.blood), `Client.start_nexus_operation` returns a droppable `StandaloneNexusHandle<Resp>`. `Client.execute_nexus_operation` waits and returns `Resp`. The handle supports `result`, `describe`, `cancel`, `terminate`, and `delete`. Clients can list and count operations.

### Observability & Interceptors

- [`temporal.core.OtelTracer`](pkg/temporal.core/live/tracer.blood) supports OTLP over HTTP or gRPC and an in-memory exporter. [Tracing tests](pkg/temporal.integration/tracing_live_tests.blood) cover W3C `traceparent` propagation.
- [`temporal.metrics.Meter`](pkg/temporal/metrics.blood) records counters, histograms, and gauges.
- [`temporal.ClientInterceptor` and `temporal.WorkflowInbound`](pkg/temporal/interceptors.blood) intercept calls. [`temporal.propagation.ContextPropagator`](pkg/temporal/propagation.blood) carries context across boundaries.

---

## Samples & Parity

All **16 [standalone samples](samples/README.md)** use `WorkerOptions` and `Worker.from_options`. Their manifests and lockfiles pin `v0.1.0-alpha.3`. The [sample runner](scripts/run-samples.sh) tests the current checkout using an isolated Git mirror for both hermetic and live runs.

| Topic | Samples |
|---|---|
| Activities and timers | [hello_activity](samples/hello_activity/), [hello_local_activity](samples/hello_local_activity/), [hello_timer](samples/hello_timer/), [activity_retry](samples/activity_retry/), [parallel_activities](samples/parallel_activities/) |
| Messages and state | [hello_signal_query_update](samples/hello_signal_query_update/), [safe_message_handlers](samples/safe_message_handlers/), [updatable_timer](samples/updatable_timer/) |
| Workflow lifecycle | [hello_child_workflow](samples/hello_child_workflow/), [hello_continue_as_new](samples/hello_continue_as_new/), [hello_cancellation_saga](samples/hello_cancellation_saga/), [hello_patching](samples/hello_patching/) |
| Integrations and applications | [hello_nexus](samples/hello_nexus/), [hello_schedule](samples/hello_schedule/), [hello_codec_encryption](samples/hello_codec_encryption/), [money_transfer](samples/money_transfer/) |

- The [sample catalog](docs/sample-parity.md) maps these projects to **27 of 95** teaching concepts.
- The [cross-SDK matrix](tests/cross_replay/sample_matrix.json) compares normalized histories with Rust for **9** samples and Go for **6** of those. It documents raw replay exclusions for `hello_timer` and individual `money_transfer` cases.
- [`PARITY.md`](PARITY.md) lists **115/115** applicable GA features as supported, with 4 more marked inapplicable. Its pre-release rows track a separate set of features.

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
[![Preview Server (Opt-In)](https://img.shields.io/github/actions/workflow/status/mikeacjones/temporal-sdk-blood/preview-server.yml?branch=main&style=for-the-badge&label=Preview%20Server)](https://github.com/mikeacjones/temporal-sdk-blood/actions/workflows/preview-server.yml)

### Prerequisites

- **Blood `0.0.30`** and **Clang** for the [workspace](workspace.blood) and native tests.
- **Temporal CLI** for live tests, samples, and conformance. [Live CI](.github/workflows/core-ffi-live.yml) pins `1.10.0`. The [opt-in preview workflow](.github/workflows/preview-server.yml) uses separate server versions.
- **JDK 21+** for [TLA+ model checking](scripts/run-formal.sh) with TLC `1.7.4`.
- **Rust and Cargo** with the `third_party/sdk-rust` submodule for [building Core locally](scripts/build-core.sh) and the Rust replay harness. The bridge pins `temporalio-sdk-core` `0.13.0`. The [Go replay harness](tests/cross_replay/go_harness/go.mod) and [tracing peer](tests/features_harness/tracing_peer/go.mod) specify Go `1.26.0`.

### Building & Testing

```sh
# Workspace checks and tests from CI
blood pkg fetch
bash scripts/check-repo-invariants.sh
blood check --all-errors
blood lint
blood test --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast
blood test --tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fuzz 50
blood test --release --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live
blood test --release --guard --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live

# Formal verification (TLA+ TLC 1.7.4) & linearizability under TSan
bash scripts/run-formal.sh
blood test pkg/temporal.worker --tsan --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast

# Standalone samples & cross-SDK Blood / Rust / Go replay comparison
bash scripts/run-samples.sh --check
bash scripts/run-samples.sh --hermetic
bash scripts/run-samples.sh --live
bash scripts/compare-sample-histories.sh --check
bash scripts/compare-sample-histories.sh --histories-dir .artifacts/cross-sdk

# Live + mandatory-replay temporalio/features conformance
bash scripts/run-features.sh --check
bash scripts/run-features.sh --check-upstream
bash scripts/run-features.sh --hermetic
bash scripts/run-features.sh --json-report .artifacts/features/report.json
```

### Repository Layout

| Path | Contents |
|---|---|
| `workspace.blood` | Blood workspace manifest and toolchain pin (`0.0.30`) |
| `blood-lint.json` | Blood linter configuration (`{"lexicon": true}`) |
| [`pkg/temporal/`](pkg/temporal/package.blood) | Pure Blood SDK (`caps: []`, zero FFI) with workflows, activities, Nexus, clients, `WorkerOptions`, registries, conversion, observability, and `Core.Memory` |
| [`pkg/temporal.worker/`](pkg/temporal.worker/package.blood) | `Worker`, `RegisteredWorker<H>`, workflow/activity/Nexus pollers, sticky carriers, shutdown, and the Lambda runner (`caps: [.Scheduler]`) |
| [`pkg/temporal.codec_server/`](pkg/temporal.codec_server/package.blood) | HTTP/1.1 `CodecServer` and `RemoteCodecTransport.Http` (`caps: [.Net, .Scheduler]`) |
| [`pkg/temporal.env/`](pkg/temporal.env/package.blood) | Environment and filesystem access, secret resolvers, and the Lambda Runtime API adapter (`caps: [.Env, .Fs, .Net, .Process]`) |
| [`pkg/temporal.storage/`](pkg/temporal.storage/package.blood) | S3 and GCS external payload storage drivers (`caps: [.Net, .Clock, .Scheduler]`) |
| [`pkg/temporal.core/`](pkg/temporal.core/package.blood) | C/Rust FFI bridge, `temporal.core.Runtime`, TLS, signed Secrets Manager transport, and `OtelTracer` (`caps: [.Scheduler]`) |
| [`pkg/temporal.testing/`](pkg/temporal.testing/package.blood) | Hermetic `WorkflowEnvironment`, `PendingActivity`, `Replayer`, and server-backed `ServerEnvironment` (`caps: [.Scheduler]`) |
| [`pkg/temporal.integration/`](pkg/temporal.integration/package.blood) | Live and opt-in preview server tests (`caps: [.Clock, .Scheduler, .Env, .Net, .Fs, .Process]`) |
| [`samples/`](samples/) | 16 standalone Blood projects with hermetic tests and live contracts |
| [`tests/sample_harness/`](tests/sample_harness/) | Sample contract validation, execution, and history comparison |
| [`tests/cross_replay/`](tests/cross_replay/) | Blood, Rust, and Go replay harnesses and sample matrix |
| [`tests/features_harness/`](tests/features_harness/) | `temporalio/features` conformance, mandatory replay, and Go tracing peer |
| [`tests/history_corpus/`](tests/history_corpus/) and [`tests/omes/`](tests/omes/) | History replay and load testing |
| [`formal/tla/`](formal/tla/) | TLA+ specifications checked with TLC |
| [`docs/`](docs/) | Architecture, ADRs `0001`–`0006`, feature guides, research notes, and banner asset |

## License

MIT — see [LICENSE](LICENSE).
