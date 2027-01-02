# Changelog

All notable changes to `temporal-sdk-blood` are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

> [!WARNING]
> Both `temporal-sdk-blood` and the Blood programming language (`0.0.30`) are in pre-alpha development. APIs and ABI boundaries may change without backward compatibility prior to `1.0.0`.

## [0.1.0-alpha.2] - 2027-01-01

### Added

- `temporal.WorkerOptions` and `temporal.worker.Worker.from_options` register workflows, standalone activities, activity groups, and Nexus services per task queue. Workers select pollers from the enabled registrations after applying plugins and configuration.

### Changed

- Migrated all 16 standalone samples and the Quick Start to `WorkerOptions`. Standalone activities run directly when they have no effects or need only `temporal.activity.Activity`. Service implementations keep their generated dispatch layers.
- Updated Go harness dependencies and GitHub Actions pins, enabled Dependabot for Git submodules, and added weekly checks for upstream version changes.

### Security

- Removed the unused `.Clock` capability from `temporal.core`. Samples and test harnesses now grant it only `.Scheduler`.
- Switched the TLS handshake test key fixture from PEM to PKCS#8 DER to address a scanner finding.

## [0.1.0-alpha.1] - 2027-01-01

Initial pre-alpha release of `temporal-sdk-blood` on Blood `0.0.28` with **115/115** applicable GA features supported in [PARITY.md](PARITY.md), **8** workspace packages, **16** standalone runnable contract samples, live + mandatory-replay `temporalio/features` conformance, TLA+ TLC formal verification, and Blood / Rust / Go cross-SDK replay verification.

### Added

- **Pure-Blood SDK Core (`pkg/temporal`, `caps: []`, zero FFI):**
  - Core primitives: `Failure`, `FailureKind`, `FailureCategory`, recursive cause chains & Protobuf3 wire codecs, `RetryPolicy`, native `std.time.Duration` / `std.time.Timestamp` helpers, deterministic SplitMix64 PRNG & RFC 9562 UUID v4, and `PatchLedger` (`patched` / `deprecate_patch`).
  - Data conversion & codecs: zero-derive plain DTO structural encoding/decoding for derived workflows, activities, child workflows, and `.target()` `Client` calls; explicit `@derive(temporal.Data)` (no `std.Json` required) and `json/protobuf`-default `@derive(temporal.ProtoData)` (decoding both `json/protobuf` and `binary/protobuf`); `PayloadConverter.Default`, `PayloadCodec` (`Identity`, `Zlib`, `Gzip`, `ChaCha20Poly1305`, `Remote`), `HeaderCodec` (keeping `"_tracer-data"` readable by default), `FailureConverter` (`Default` and `WithEncodedAttributes`), `DataConverter`, `PayloadSizeLimits` (512 KiB warn / 2 MiB error), `ExternalStorageDriver` contract, `DataServices`, and `ClientEffects` / `WorkerEffects` bundles.
  - Activities: `@derive(temporal.Activities)` generating `{T}.Activities` + `const {T}Activities` + self-stacking `{T}.Dispatch`, standalone `@derive(temporal.Activity)` generating `{T}.target()` + `{T}.Dispatch`, `temporal.activity` context/info, typed heartbeats & retry resume, `CancelReason`/`CancelDetails`, worker shutdown notice, `complete_async`, `DynamicActivity.Dispatch`, and pure-Blood `temporal.activity.TestEnvironment`.
  - Workflows & parked sticky carrier runtime: parked `PoolTasks` carrier `Engine` with single-turn durable handles (`start_activity`, `start_local_activity`, `start_timer`, `join2`/`join_all`, biased top-to-bottom `select2`/`select_any`, `wait_condition`, `wait_condition_timeout`, `Lock`/`Semaphore`/`Queue`, `SignalChannel`, `with_cancel_scope`, `with_detached_cancellation`), unified `@derive(temporal.Workflow)` for standalone `pub fn` and stateful `pub service` definitions (`@Init`, `@Signal`, compile-time read-only `temporal.workflow.View` `@Query`, validated `@Update`, dynamic handlers, `all_handlers_finished()`, `[TMPRL1102]` unfinished-handler warnings, built-in `"__stack_trace"`, `"__enhanced_stack_trace"`, and `"__temporal_workflow_metadata"` queries), 2-phase child workflows, external workflow signals/cancellation, workflow-originated `signal_with_start`, explicit `with_event_group` scopes, continue-as-new, local activities with backoff retries, memo & typed `SearchAttributeKey`/`SearchAttributeUpdate`, `Priority`/`fairness_key`, `FailureRoutingPolicy`, and History JSON translator.
  - Client & environment configuration: `linear struct Client` with bare `Client.connect()`, lazy `Client.init()`, `for_namespace`, pure non-linear droppable value handles (`WorkflowHandle`, `TypedWorkflowHandle<Resp>`, `UpdateHandle`, `ScheduleHandle`, `AsyncActivityHandle`, `StandaloneActivityHandle`, `StandaloneNexusHandle<Resp>`), `StartWorkflowOptions.priority` (field `27`), signals/queries/updates, typed `signal_with_start` / `update_with_start`, Schedules (with conflict retry), async & standalone activities, Standalone Nexus Operations, Worker Deployment & Namespace management, workflow `update_options`/`reset`, `OperatorService` Nexus endpoint CRUD, raw gRPC calls, pure-Blood TOML/env config loader (`pkg/temporal/env_config/`), and isolated `pkg/temporal.env` (`caps: [.Env, .Fs, .Net, .Process]`).
  - Observability & Nexus: `temporal.metrics.Meter` (`Null`, `Memory`, `WithGlobalTags`, Prometheus/OTel config), composable `ClientInterceptor`, `WorkflowInbound`, `ActivityDispatch`, and `temporal.nexus.Dispatch` wrapping interceptors, `ContextPropagator`, W3C `"_tracer-data"` OTel `Tracer` (`OtlpHttp`, `OtlpGrpc`, `InMemory`), `@derive(temporal.NexusService)` (`{T}Nexus` + `{T}.NexusDispatch`), sync & workflow-run Nexus handlers, and 2-phase workflow `NexusClient` + `NexusOperationHandle<T>` with all 4 `NexusOperationCancellationType` modes.
- **Live Worker, Codec Server, External Storage & `sdk-core` FFI Bridge:**
  - `pkg/temporal.worker` (`caps: [.Scheduler]`, zero FFI): `linear struct Worker` owning default dispatch and per-job `ActivityContext`/`NexusContext` scoping, workflow/activity/Nexus pollers, `carrier_limit()` cache clamping, `[TMPRL1101]` deadlock detection, contextual `Activity.Live` `std.Log` flushing, `Worker.replace_client`, `ShutdownHandle`, `DeploymentOptions`, `PollerBehavior.Autoscaling`, and graceful shutdown protocol.
  - `pkg/temporal.codec_server` (`caps: [.Net, .Scheduler]`): standalone HTTP/1.1 `linear struct CodecServer` (`POST /encode`, `POST /decode`, CORS, `X-Namespace`, Bearer auth, shutdown-aware idle connection draining) and `RemoteCodecTransport.Http`.
  - `pkg/temporal.storage` (`caps: [.Fs]`): claim-check external payload storage drivers.
  - `pkg/temporal.core` & `pkg/temporal.integration`: isolated `temporalio/sdk-core` (`0.13.0`) C-bridge FFI package (`temporal.core.Runtime`), `rustls-webpki` multi-SAN TLS verifier, native `OtelTracer`, deterministic zero-symlink core release packaging (`scripts/build-core-release.sh`), and live dev-server integration suite (`zero std.Unsafe`).
- **Testing, Formal Verification, Conformance & Samples:**
  - `pkg/temporal.testing` (`caps: [.Scheduler]`, zero FFI): strict `Replayer`, auto-time-skipping & manual virtual-clock `WorkflowEnvironment` (interactive `hold_activity` / `pending_activity`, opt-in virtual-time `RetryPolicy` simulation, activity/child/Nexus doubles, `NexusHost`), and `ServerEnvironment` (`start_local`, `start_time_skipping`, `from_client`).
  - `formal/tla/`: TLA+ specifications verified with TLC 1.7.4 (`scripts/run-formal.sh`) alongside `verify.Spec.linearizable` tests under ThreadSanitizer.
  - `tests/features_harness/`: live + mandatory-replay `temporalio/features` conformance harness & Go cross-language tracing peer (`scripts/run-features.sh`).
  - `16` standalone runnable contract samples under `samples/` (verified hermetically and live against `temporal server start-dev` via the native Blood harness `tests/sample_harness/`, with Blood / Rust / Go cross-SDK history & replay verification in `tests/cross_replay/`).
- **Architecture & Research Docs:**
  - Locked ADRs `0001`–`0006` (`docs/adr/`), `docs/architecture.md`, `docs/prebuilt-binaries.md`, `docs/sample-parity.md`, `COMPATIBILITY.md`, `PARITY.md`, `THIRD_PARTY_NOTICES.md`, and cross-SDK & Blood research notes (`docs/research/`).

[0.1.0-alpha.2]: https://github.com/mikeacjones/temporal-sdk-blood/releases/tag/v0.1.0-alpha.2
[0.1.0-alpha.1]: https://github.com/mikeacjones/temporal-sdk-blood/releases/tag/v0.1.0-alpha.1
