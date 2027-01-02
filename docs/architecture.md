# Architecture

This document explains the architectural foundations of `temporal-sdk-blood`: how Temporal's durable execution concepts map natively onto Blood's effect system, ownership rules, error handling, and verification tools, and why the SDK separates a pure Blood core package from an isolated `temporalio/sdk-core` FFI layer.

## 1. Design Principles

`temporal-sdk-blood` aims for feature parity with Temporal's official SDKs ([PARITY.md](../PARITY.md)), but every API is designed to feel native to Blood rather than mechanically translated from Go, Rust, Python, or Zig:

1. **Determinism by construction, not convention.** Use Blood's `needs { ... }` capability rows and `caps: []` package boundaries so the compiler enforces workflow determinism (`needs { temporal.workflow.Workflow }`) and read-only query/validator safety (`needs { temporal.workflow.View }`) statically.
2. **Effects over hidden globals or dynamic dispatch.** Blood has no `dyn Trait` and no global mutable state; extensibility (workflow commands, activity dispatch, payload codecs, interceptors, loggers, core transport) is modeled with Blood `service` declarations, `default` data layers, `bundle`s (`ClientEffects`, `WorkerEffects`, `DataServices`), and composable `layer`s wired with `provide`.
3. **Structured failures in `fails { ... }` rows with Core-SDK routing.** Propagate `temporal.Failure` directly in typed failure rows rather than forcing callers to inspect side-channel handle fields, while strictly routing `temporal.Failure` to fail the Workflow Execution and panics/`PayloadError`/codec/nondeterminism errors to fail only the Workflow Task.
4. **Selective compile-time resource discipline.** Real OS/FFI/background lifecycle owners (`Client`, `Worker`, `RuntimeHandle`, `ClientHandle`, `WorkerHandle`, `EphemeralServerHandle`) use Blood's `linear` types and `defer ...close(move handle)` so leaks fail to compile, while lightweight ID handles (`WorkflowHandle`, `UpdateHandle`) are normal non-linear droppable value handles.
5. **Proof-first state machines.** Leverage Blood's built-in `std.Tape` shrinking property tests, `pkg/verify` finite-state model checking, and a targeted `temporalio/features` conformance gate to verify retry math, payload round-trips, cancellation scopes, and workflow activation schedulers.

## Architecture Decision Records

Six foundational decisions are locked in `docs/adr/`:

| ADR | Decision |
|---|---|
| [0001](adr/0001-activities-and-workflow-invocation.md) | **Option B Activities & Invocation:** `@derive(temporal.Activities)` on a `caps: []` `pub service` generates `{T}.Activities` + `const {T}Activities` + self-stacking `{T}.Dispatch` (plus `@derive(temporal.Activity)` for standalone `fn`s; zero `{T}.Temporal` proxy, zero `.defs()`, zero manual `ActivityRef` boilerplate); ONE canonical API (`execute_activity` / `start_activity`), keeping `str` and manual `ActivityRef` strictly as polyglot escape hatches. |
| [0002](adr/0002-stateful-workflows-and-readonly-views.md) | **Unified Stateful Workflows & Read-Only `temporal.workflow.View`:** One stateful Workflow type (`run` + optional `signal`/`query`/`update`/`update_validator`), single-effect `needs { temporal.workflow.Workflow }` on `run`/mutating handlers, and compile-time read-only `needs { temporal.workflow.View }` on queries & update validators. |
| [0003](adr/0003-parked-carrier-runtime-and-durable-handles.md) | **Parked Sticky Carrier Runtime & Durable Handles:** Dedicated `PoolTasks` carrier thread per cached run (`Channel` activation handoff, auto-clamped below `carrier_limit()`) + single-turn deterministic durable handles (`start_activity`, `start_timer`, `join`, biased `select`, `wait_condition`, `with_detached_cancellation`); replay-from-top via `fail Suspend` is explicitly banned as unsound in Blood `0.0.30`. |
| [0004](adr/0004-handle-linearity-and-effect-bundles.md) | **Selective Handle Linearity, Pure Value Handles & Effect Bundles:** `linear` strictly for real OS/FFI lifecycle owners (`Client`, `Worker`, `RuntimeHandle`, `ClientHandle`, `WorkerHandle`, `EphemeralServerHandle`); `WorkflowHandle` & `UpdateHandle` are pure non-linear droppable value structs (IDs/metadata only, taking `client: Client` on RPC ops); `ClientEffects`/`WorkerEffects` `bundle`s + `default` data layers (`PayloadConverter.Default`, `PayloadCodec.Identity`, `FailureConverter.Default`). |
| [0005](adr/0005-data-conversion-and-failure-routing.md) | **Data Conversion & Failure Routing:** Direct struct/enum passing via standalone `@derive(temporal.Data)` (zero `std.Json` required) or `@derive(temporal.ProtoData)` (`json/protobuf` default while decoding both `json/protobuf` and `binary/protobuf`), 3-layer `DataConverter` (`PayloadConverter` sync -> `PayloadCodec` outside workflow -> `PayloadSizeLimits`), and Core-SDK two-tier failure routing. |
| [0006](adr/0006-patching-and-features-conformance.md) | **Patching, Versioning & Conformance:** `patched(id)` + `deprecate_patch(id)` + Deployment Versioning (`Pinned` / `AutoUpgrade`) + targeted `temporalio/features` cross-SDK conformance gate. |

## 2. Compile-Time Workflow Determinism

Temporal reconstructs workflow state on replay by re-executing workflow code against recorded event history. Any call to wall-clock time, OS randomness, filesystem, network, or environment variables breaks replay.

In Blood, host access is never ambient:

- `std.sys.Fs`, `std.sys.Net`, `std.sys.Clock`, `std.sys.Random`, `std.sys.Env`, `std.sys.Process`, and `std.os.Libc` must appear explicitly in `needs { ... }`.
- A package manifest with `caps: []` (such as `pkg/temporal/package.blood`) cannot `provide` any host capability and cannot import FFI.

Consequently, `temporal-sdk-blood` expresses the workflow/activity boundary directly in the type system:

```mermaid
flowchart TD
    WF["Workflow Package (caps: [], zero FFI)\nfn my_workflow(input: Order) -> Receipt\nneeds { temporal.workflow.Workflow } fails { temporal.Failure }\nAllowed: workflow.sleep, now, random_u64, execute_activity, children, patches\nBlocked at compile time: std.sys.Fs, Net, Clock, Random, Env, Process, Libc"]
    CORE["temporal.Core Service Boundary\n(Commands, Results, Serializable Payloads)\nIn-memory provide layer in unit tests | pkg/temporal.core FFI in production"]
    ACT["Activity Functions (Arbitrary Host Capabilities)\nfn charge_card(req: Charge) -> Receipt\nneeds { temporal.activity.Activity, std.sys.Net, std.sys.Clock } fails { temporal.Failure }\nAllowed: Full host I/O, heartbeating, cancellation checks, retries"]

    WF -->|"Commands (Payloads)"| CORE
    CORE -->|"Dispatched Activity Tasks"| ACT
    ACT -->|"Results / Failures (Payloads)"| CORE
    CORE -->|"Deterministic Activations"| WF

    classDef workflow fill:#1e1b4b,stroke:#818cf8,color:#f8fafc,stroke-width:2px
    classDef bridge fill:#172554,stroke:#60a5fa,color:#f8fafc,stroke-width:1.5px
    classDef activity fill:#064e3b,stroke:#34d399,color:#ecfdf5,stroke-width:2px

    class WF workflow
    class CORE bridge
    class ACT activity
```

### Idiomatic `Data`, Option B `@derive(temporal.Activities)`, `temporal.workflow.View`, and `ClientEffects`

Rather than multiplying every workflow and client operation into encoding-suffixed variants (`_json`, `_proto`, `_values`, `_raw`, `_ref_json`, `_ref_proto`) or forcing manual `ActivityRef` string constants, `temporal-sdk-blood` unifies contracts, serialization, and targeting cleanly on Blood `0.0.30`:

- **Option B Activity Contracts (`@derive(temporal.Activities)`, [ADR 0001](adr/0001-activities-and-workflow-invocation.md)):** Annotate a pure `caps: []` `pub service` (e.g., `pub service Billing`) with `@derive(temporal.Activities)` to generate a typed descriptor constant (`{T}.Activities` + `const {T}Activities`) and a self-stacking Worker dispatch layer (`{T}.Dispatch: ActivityDispatch needs { {T}, ActivityDispatch }`) — or annotate a standalone `pub fn` with `@derive(temporal.Activity)` for `{T}.target()` + `{T}.Dispatch` — with **zero `{T}.Temporal` proxy layer**, **zero `.defs()` calls**, and **zero manual `ActivityRef` boilerplate** for Blood-to-Blood code. Workflows invoke activities through **one canonical API** (`temporal.workflow.execute_activity(BillingActivities.charge, ...)` and `temporal.workflow.start_activity(...)`), keeping `str` and manual `ActivityRef<Req, Resp>` strictly as polyglot/dynamic escape hatches via `ActivityTarget`.
- **Unified Stateful Workflows & Compile-Time Read-Only `temporal.workflow.View` ([ADR 0002](adr/0002-stateful-workflows-and-readonly-views.md)):** Workflows use one unified stateful model (`run` + optional `signal`, `query`, `update`, `update_validator`). User workflow `run` and mutating handlers declare **only** `needs { temporal.workflow.Workflow }` — `DataConverter` runs strictly inside the `Workflow` layer boundary. Queries and update validators take a read-only state borrow and declare at most `needs { temporal.workflow.View }` (`info`, `now`, `is_canceled`, `all_handlers_finished`), making accidental command emission or state mutation a compile error.
- **Direct Struct Passing, 3-Layer `DataConverter` & Failure Routing ([ADR 0005](adr/0005-data-conversion-and-failure-routing.md)):** Built-in `impl temporal.Data` covers `()`, primitives, `str`, `std.json.Value`, `std.bytes.Bytes`, collections (`Vec<T: Data>`, `Option<T: Data>`, `Map<str, T: Data>`), 2-/3-/4-tuples, heterogeneous `Arguments`, `PayloadValue`, and raw `Payload`. Domain structs and enums derive standalone **`@derive(temporal.Data)`** (direct `Schema`-walking JSON derivation with zero `std.Json` required) or `@derive(temporal.ProtoData)` (defaulting to **`json/protobuf`** for Temporal Web UI readability while decoding both `json/protobuf` and `binary/protobuf`; `Json<T>`, `Proto<T>`, and `ProtoJson<T>` remain available for foreign types or explicit wire mode). The 3-layer `DataConverter` runs synchronous deterministic `PayloadConverter` (`binary/null` -> `binary/plain` -> `json/protobuf` -> `binary/protobuf` -> `json/plain`), host-capable `PayloadCodec` strictly outside workflow code, and `PayloadSizeLimits`. Core-SDK two-tier failure routing guarantees that `temporal.Failure` fails the Workflow Execution while panics, `PayloadError`, codec/KMS failures, and nondeterminism fail only the Workflow Task.
- **Selective Linearity, Pure Value Handles, Effect `bundle`s & `default` Data Layers ([ADR 0004](adr/0004-handle-linearity-and-effect-bundles.md)):** Only real OS/FFI lifecycle owners (`Client`, `Worker`, `RuntimeHandle`, `ClientHandle`, `WorkerHandle`, `EphemeralServerHandle`) are `linear`. Because Blood `0.0.30`'s `std.sync.Shared<T>` is `linear` and `view` borrows conflict with `defer Client.close(move client)?` (`LenderKilled`), `WorkflowHandle` and `UpdateHandle` are pure non-linear droppable `@derive(Eq, Show)` value structs holding IDs/namespace/metadata and taking `client: Client` on RPC operations (`handle.result<Resp>(client)?`, `handle.signal(client, ...)?`, `handle.describe(client)?`), enabling zero-boilerplate fire-and-forget `client.start_workflow(...)`. `ClientEffects` and `WorkerEffects` `bundle`s collapse 5–6 infrastructure services into one `needs` item, and `PayloadConverter.Default`, `PayloadCodec.Identity`, and `FailureConverter.Default` act as `default` layers (leaving `Core` explicitly chosen between `temporal.core.Live` and `Core.Memory`).
- **Native `std.time.Duration` and `std.time.Timestamp` (`pkg/temporal/duration.blood`):** High-level Temporal APIs (`temporal.workflow.sleep`, `now`, `ActivityOptions`, `RetryPolicy`, `StartWorkflowOptions`, `RpcOptions`) use Blood's standard duration/timestamp types with nanosecond precision, confining raw `u64` millisecond fields to internal FFI and activation IR boundaries.

### Zero-Mock Unit Testing

Because `temporal.workflow.Workflow` is an open Blood `service`, users test workflows deterministically without mocks, servers, or network sockets:

- **Pure workflow unit tests** wire an in-memory `layer` (and `std.tasks.Tasks.Deterministic` for concurrent workflow branches/timers) using `provide { ... }`.
- **Integration & replay tests** wire the live Temporal environment (`EphemeralServer` dev server, time-skipping test server, and `WorkflowReplayer`).

## 3. Core Transport Decision: Layered Service Architecture (`sdk-core` FFI vs. Pure Blood `pkg/grpc`)

Blood's standard repository (`anomalyco/blood`) includes pure-Blood `pkg/proto` and `pkg/grpc` packages as well as a strict, capability-gated C FFI (`extern service`, `@export`, `Ffi { ... }`). We evaluated both options objectively before choosing the architecture:

| Dimension | Option A: `temporalio/sdk-core` via isolated `pkg/temporal.core` FFI | Option B: Pure Blood on `pkg/grpc` + `pkg/proto` |
|---|---|---|
| **Workflow replay & state machines** | Official Temporal Core engine: sticky cache, command↔event matching, local activity markers, patching/versioning, worker versioning, poller autoscaling, resource-based slot tuning, Nexus state machines, eager dispatch. | Must reimplement and maintain ~50k lines of Temporal workflow/worker state machines from scratch. |
| **TLS, mTLS, & networking** | Audited `rustls`/`aws-lc` TLS + mTLS + system trust store + HTTP CONNECT proxy + gRPC keepalive + connection retry/reconnect. | Blood's README and `pkg/grpc` explicitly warn: *"Blood TLS is early pre-alpha and unaudited. Do not use it in production."* `pkg/grpc` also lacks system trust store, reconnect/retry, HTTP CONNECT proxy, keepalive, and background connection multiplexing. |
| **Test infrastructure** | `sdk-core` includes `EphemeralServer` (Temporal CLI dev server + Java time-skipping test server) and matches official Core-backed SDKs (Python, TypeScript, .NET, Ruby). | Requires building and maintaining custom test-server management. |
| **Blood capability & FFI ergonomics** | Requires `ffi: Ffi { ... }` in the bridge package and `allow_ffi: true` in the root binary that wires the live layer; native builds require Rust/`sdk-core` or a prebuilt static library archive. | Pure Blood (`caps: [.Clock, .Fs, .Net, ...]`), zero `allow_ffi`, instant builds, runs in VM. |

### Decision & Implemented Bridge Architecture

We adopt a **Layered Service Architecture** that follows Blood's own package-boundary guideline (*separate packages at capability and FFI boundaries*):

1. **`pkg/temporal` (Pure Blood, `caps: []`, zero FFI):**
   - Defines the entire public SDK contract: `Failure`, `Payload`, `PayloadCodec`, `PayloadConverter`, `FailureConverter`, `DataConverter`, `PayloadSizeLimits`, `RetryPolicy`, `temporal.Core` service & `linear` handles (`RuntimeHandle`, `ClientHandle`, `WorkerHandle`, `EphemeralServerHandle`), `Core.Memory` / `Core.MemoryDefault` in-memory test layers, and `temporal.workflow.Workflow`.
   - Workflow packages in user applications depend **only** on `temporal` — they require zero host capabilities and zero `allow_ffi`.
   - Unit tests, `std.Tape` property tests, and `pkg/verify` model checks run in milliseconds with zero C/Rust build.
2. **`pkg/temporal.core` (Isolated FFI Package):**
   - Wraps Temporal's `temporalio/sdk-core` (`sdk-core-c-bridge`, built as `libtemporalio_sdk_core_c_bridge.a` via `scripts/build-core.sh`) behind `temporal.Core` and exports `pub bundle Live = { temporal.DataServices, CoreCBridge, CoreLive }`.
   - `CoreLive` owns a `Mutex`-protected `LiveRegistry` tracking separate `external_refs` and `internal_refs` on every runtime, client, worker, and ephemeral server handle, guaranteeing that closing a parent handle early (for example `RuntimeHandle` while a `ClientHandle` or `EphemeralServerHandle` is open) never frees the underlying native resource until all child handles and in-flight operations complete.
   - Async Tokio completions cross back into Blood through a thin C shim (`pkg/temporal.core/native/c_shim/temporal_blood_bridge.c`) with atomic C handle wrappers and `@c_fn` callbacks that unbox a `std.hot` `std.sync.Sink<CallbackResult>` and deliver into a bounded `std.sync.Channel<CallbackResult>`. Scope cancellation cancels the underlying `CancellationToken` (for RPCs), closes the channel, drains any already-delivered handle without leaking it, and lets late Tokio callbacks drop their refcounted C wrapper safely (offloading final Tokio runtime drops off Tokio worker threads onto a detached `pthread`).
3. **`pkg/temporal.integration` (External Consumer Boundary Proof):**
   - Depends on `temporal` and `Dep { name: "temporal.core", allow_ffi: true }` with **no** `ffi:` manifest block, **zero** `std.Unsafe`, and **zero** raw pointers.
   - Proves on every `blood check --all-errors` that downstream applications and test harnesses only need `provide { temporal.core.Live }` to drive live Temporal servers.
4. **Companion Isolated Packages (Zero FFI):**
   - `pkg/temporal.worker` (`caps: [.Scheduler]`): `linear struct Worker`, `WorkerOptions` / `Worker.from_options` registration, polling, deadlock detection, and graceful shutdown.
   - `pkg/temporal.env` (`caps: [.Env, .Fs, .Net, .Process]`): host environment/TOML config loader and secret-resolution adapters.
   - `pkg/temporal.storage` (`caps: [.Net, .Clock, .Scheduler]`): claim-check external payload storage drivers.
   - `pkg/temporal.codec_server` (`caps: [.Net, .Scheduler]`): standalone HTTP/1.1 `CodecServer` and `RemoteCodecTransport.Http`.
   - `pkg/temporal.testing` (`caps: [.Scheduler]`): `Replayer`, `WorkflowEnvironment`, and `ServerEnvironment`.
5. **Future pure-Blood transport option:**
   - Because `pkg/temporal` programs exclusively against the `temporal.Core` service boundary, a future pure-Blood `pkg/temporal.grpc` transport layer can be added once Blood's TLS and `pkg/grpc` mature, without breaking user workflow or activity code.

```mermaid
flowchart TD
    APP["Consumer / pkg/temporal.integration\nallow_ffi: true | zero ffi block | zero std.Unsafe"]
    SEAM["pkg/temporal (caps: [], zero FFI)\ntemporal.Core service + linear handles"]
    MEM["Core.Memory / Core.MemoryDefault\nDeterministic in-memory layer (zero FFI, VM + native)"]
    LIVE["pkg/temporal.core (isolated FFI package)\ntemporal.core.Live + LiveRegistry + std.hot Channel bridge"]
    CSHIM["Thin C Shim (temporal_blood_bridge.c)\nAtomic handle refcounts + @c_fn callback invocation"]
    RUST["libtemporalio_sdk_core_c_bridge.a\nPinned third_party/sdk-rust (Tokio + gRPC + EphemeralServer)"]

    APP -->|"provide { Core.Memory }"| SEAM
    APP -->|"provide { temporal.core.Live }"| SEAM
    SEAM -->|"unit & property tests"| MEM
    SEAM -->|"live execution"| LIVE
    LIVE -->|"extern service CoreCBridge"| CSHIM
    CSHIM -->|"C ABI calls"| RUST
    RUST -.->|"Tokio async callback -> Sink.try_send"| LIVE

    classDef consumer fill:#312e81,stroke:#a5b4fc,color:#f8fafc,stroke-width:2px
    classDef pure fill:#1e1b4b,stroke:#818cf8,color:#f8fafc,stroke-width:2px
    classDef memory fill:#064e3b,stroke:#34d399,color:#ecfdf5,stroke-width:1.5px
    classDef ffi fill:#7c2d12,stroke:#fb923c,color:#fff7ed,stroke-width:2px

    class APP consumer
    class SEAM pure
    class MEM memory
    class LIVE,CSHIM,RUST ffi
```

## 4. Workflow Runtime & Concurrency Model ([ADR 0003](adr/0003-parked-carrier-runtime-and-durable-handles.md))

Blood `0.0.30` retired stackful `suspends`, runs `std.tasks.Tasks.Deterministic` synchronously inline on native targets, and unwinds every `defer`/`errdefer` on any `fail`. Consequently, **replay-from-top via `fail Suspend` unwinding is explicitly banned as unsound** (it would fire `defer`/`errdefer` blocks and saga compensations on every suspension point).

Instead, `temporal-sdk-blood` uses a **parked sticky carrier runtime paired with single-turn durable handles**:

- **Parked sticky carrier per cached run:** Each cached `run_id` runs on one dedicated `std.tasks.PoolTasks` carrier thread communicating with the Worker's activation loop over two `std.sync.Channel`s (`activation_in` and `completion_out`), lending its runnable pool token while parked. `WorkerConfig.max_cached_workflows` is auto-clamped below `std.tasks.Tasks.carrier_limit()` so `sdk-core` transparently evicts and replays overflow runs.
- **Eviction vs. durable cancellation:** `RemoveFromCache` eviction aborts the parked carrier cleanly without emitting Temporal commands and is strictly separated from durable server cancellation (`temporal.Failure.Canceled` / `Workflow.is_canceled()`). Durable workflow cleanup runs inside `temporal.workflow.with_detached_cancellation`.
- **Single-turn deterministic durable handles:** Workflows never spawn raw `PoolTasks` `fork`/`race` threads (which would race on command sequence numbers). Concurrent work is scheduled deterministically on the single parked workflow thread via durable handle constructors (`start_activity`, `start_timer`, `start_child_workflow`) and awaited with `join`, **biased top-to-bottom `select`**, `wait_condition`, and `with_detached_cancellation`.
- **Activity execution:** Activity handlers run concurrently on Blood's `std.tasks.PoolTasks` (OS thread pool) with explicit `CancelToken` propagation from worker shutdown and server activity cancellation.
- **Safe evolution & patching ([ADR 0006](adr/0006-patching-and-features-conformance.md)):** Workflows evolve using `sdk-core`'s `patched(id)` + `deprecate_patch(id)` two-step lifecycle alongside Worker Deployment Versioning (`Pinned` / `AutoUpgrade`).

## 5. Verification Strategy & Workspace Test Tiers

Every layer of `temporal-sdk-blood` has a matching verification tier so fast, hermetic pure-Blood checks stay completely decoupled from Rust/Cargo builds and live server processes:

1. **Static & Lexicon Gates (`blood check --all-errors`, `blood lint`):** Enforces ownership, capability isolation (`caps: []` on `pkg/temporal`, zero `ffi:` on `pkg/temporal.integration`), failure exhaustiveness, and Blood Lexicon naming (`blood-lint.json`) across every workspace member without building Rust.
2. **Hermetic Pure-Blood & Shrinking Property Tests (`--skip-tag core-ffi --skip-tag live-server --skip-tag sample-live`):** Exercises `pkg/temporal` (including `Core.Memory`, payload/failure converters, history translation, and `std.Tape` shrinking property fuzzing via `--tag property --fuzz 50`) in VM, native `--release`, and `--release --guard` modes, plus hermetic script checks (`scripts/build-core-test.sh`).
3. **Offline Core FFI Bridge Tests (`@tag("core-ffi")` excluding `live-server`):** Lives in `pkg/temporal.core/live/*_tests.blood`. Links `libtemporalio_sdk_core_c_bridge.a` (built via `scripts/build-core.sh`) and verifies real Tokio runtime lifecycle, callback cancellation cleanup, refcount conservation, and option/error marshaling with zero Temporal server or network dependency.
4. **Live Dev-Server Integration Tests (`@tag("live-server", "core-ffi")`):** Lives in `pkg/temporal.integration/live_server_tests.blood`. Starts a real local Temporal dev server via `Core.start_dev_server` (honoring `TEMPORAL_CLI_PATH` / `TEMPORAL_CLI_DOWNLOAD_DIR`), connects clients, runs real `WorkflowService` raw protobuf RPCs and gRPC error paths, validates/replaces clients and concurrently polls + shuts down a live worker, and verifies early parent `RuntimeHandle` close safety.
5. **Finite-State Model Checking & `temporalio/features` Conformance ([ADR 0006](adr/0006-patching-and-features-conformance.md)):** Exhaustively explores workflow activation/command state machines with `pkg/verify`, verifies history replay determinism via `temporal.testing.Replayer`, and gates every PR against a targeted `temporalio/features`-aligned cross-SDK conformance suite (`pkg/temporal.testing/conformance*_tests.blood`, `@tag("conformance")`) covering data converter encodings, activity/local-activity cancellation modes, timers & biased `select`, patching evolution & strict NDE detection, stateful signals/queries/updates + validators, cross-SDK JSON history replay, and Worker + Nexus 2-phase lifecycles.

```mermaid
flowchart LR
    T0["Static Gate (Zero Cargo)\nblood check --all-errors\nblood lint"]
    T1["Tier 1: Hermetic Pure-Blood\n--skip-tag core-ffi --skip-tag live-server --skip-tag sample-live\nVM + --tag property --fuzz 50 + --release + --release --guard\nscripts/build-core-test.sh"]
    T2["Tier 2: Offline Core FFI\nscripts/build-core.sh\n--tag core-ffi --skip-tag live-server\nReal Tokio + C shim (zero server)"]
    T3["Tier 3: Live Dev-Server E2E\nscripts/build-core.sh + Temporal CLI\n--tag live-server (pkg/temporal.integration)\nEphemeralServer + RPCs + Worker lifecycle"]

    T0 --> T1
    T0 --> T2
    T2 --> T3

    classDef gate fill:#1e293b,stroke:#94a3b8,color:#f8fafc,stroke-width:1.5px
    classDef hermetic fill:#064e3b,stroke:#34d399,color:#ecfdf5,stroke-width:2px
    classDef native fill:#172554,stroke:#60a5fa,color:#f8fafc,stroke-width:2px
    classDef live fill:#7c2d12,stroke:#fb923c,color:#fff7ed,stroke-width:2px

    class T0 gate
    class T1 hermetic
    class T2 native
    class T3 live
```

## 6. Phased Delivery Roadmap

- **Phase 0 (Complete):** Pure Blood workspace (`pkg/temporal`, `caps: []`), `Failure` & Protobuf3 codec, `Payload` / `PayloadCodec` / `PayloadConverter` / `FailureConverter` / `DataConverter` / `PayloadSizeLimits`, `RetryPolicy`, `temporal.workflow.Workflow` effect service, deterministic `provide` & `std.Tape` tests, and CI.
- **Phase 1 (Complete):**
  - *Core Bridge:* `temporal.Core` service seam and `Core.Memory` test layer (`pkg/temporal/core.blood`, `pkg/temporal/core_memory/`), pinned `third_party/sdk-rust` submodule and `scripts/build-core*.sh` build/release scripts, `pkg/temporal.core` C shim + `temporal.core.Live` (`pub bundle Live = { temporal.DataServices, CoreCBridge, CoreLive }`), and `pkg/temporal.integration` end-to-end live dev-server test suite.
  - *Client, Env Config & Idiomatic API:* Pure-Blood TOML/env config loader (`pkg/temporal/env_config/`) + isolated `pkg/temporal.env` (`caps: [.Env, .Fs]`, widened to `[.Env, .Fs, .Net, .Process]` for AWS Secrets Manager adapters), decomposed `pkg/temporal/client_proto/`, `pkg/temporal/history/`, and `pkg/temporal/client/` with canonical `Data` + `*Target` + `std.time.Duration` APIs, `COMPATIBILITY.md` drift check, clean-room consumer smoke harness, and initial Tier A samples.
- **Phase 2 (Complete):** Parked-carrier `temporal.workflow.Workflow` activation-to-command engine (`pkg/temporal/runtime/`, [ADR 0003](adr/0003-parked-carrier-runtime-and-durable-handles.md)), deterministic timers/PRNG/`uuid4`/`patched`/`deprecate_patch`, Option B `@derive(temporal.Activities)` (`{T}Activities.<op>` + `{T}.Dispatch`) & standalone `@derive(temporal.Activity)` ([ADR 0001](adr/0001-activities-and-workflow-invocation.md)) with heartbeats, cancellation reasons, worker shutdown notice, async completion, and dynamic activities, `pkg/temporal.worker` (`linear struct Worker`, `WorkerOptions` / `Worker.from_options`, polling, deadlock detection, and graceful shutdown), and `pkg/temporal.testing` (`Replayer`, `WorkflowEnvironment`, `ServerEnvironment`).
- **Phase 3 (Complete):** Single-turn durable handles (`start_activity`, `start_timer`, `join2`/`join_all`, biased `select2`/`select_any`, `wait_condition`, `Lock`/`Semaphore`/`Queue`), unified stateful workflows (`@derive(temporal.Workflow)`, `@derive(temporal.WorkflowFn)`, `@Init`, `@Signal`, compile-time read-only `temporal.workflow.View` `@Query`, validated `@Update`, dynamic handlers, `all_handlers_finished()`, `[TMPRL1102]` unfinished-handler warnings, [ADR 0002](adr/0002-stateful-workflows-and-readonly-views.md)), 2-phase child workflows, external workflow signals/cancellation, continue-as-new, `with_cancel_scope`/`with_detached_cancellation`, local activities with backoff retries, memo & typed search attributes, priority & fairness keys, and `"__stack_trace"` query.
- **Phase 4 (Complete):** Standalone zero-external-dep HTTP/1.1 `pkg/temporal.codec_server` (`linear struct CodecServer` + `RemoteCodecTransport.Http`) & `HeaderCodec`, replay-quiet contextual workflow & activity logging, `temporal.metrics.Meter` (`Prometheus`/OTel/custom + global tags), composable `ClientInterceptor` / `WorkflowInbound` / `ActivityDispatch` / `temporal.nexus.Dispatch` wrapping interceptors, `ContextPropagator` (including Nexus outbound propagation), W3C OTel tracing (`"_tracer-data"`), Worker Deployment Versioning (`Pinned`/`AutoUpgrade`, [ADR 0006](adr/0006-patching-and-features-conformance.md)), and `PollerBehavior.Autoscaling`.
- **Phase 5 (Complete):** Schedules (`ScheduleHandle`), async & standalone activities (`AsyncActivityHandle`, `StandaloneActivityHandle`), Standalone Nexus Operations (`StandaloneNexusHandle`), Worker Deployment & Namespace management, workflow `update_options` & `reset`, `@derive(temporal.NexusService)` sync + workflow-run handlers, 2-phase workflow `NexusClient` & `NexusOperationHandle<T>`, `OperatorService` Nexus endpoint CRUD, live + mandatory-replay `temporalio/features` conformance (`scripts/run-features.sh`), TLA+ TLC model checking (`formal/tla/`), and 16 standalone runnable contract samples verified hermetically and live against `temporal server start-dev` (with 9 verified pairwise against Rust and 6 against Go).
