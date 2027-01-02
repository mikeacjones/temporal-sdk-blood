# Temporal Sample Parity

## Scope and measurement

This catalog tracks **95 deduplicated Temporal teaching concepts** across official Temporal sample repositories separately from SDK feature parity ([PARITY.md](../PARITY.md)) and live conformance:

- **SDK readiness** — whether `temporal-sdk-blood` provides the underlying GA, preview, partial, or missing capability (or documents a deliberate architecture translation).
- **Sample evidence** — whether a canonical runnable project under `samples/` teaches and tests the pattern directly.
- **Live evidence** — whether the behavior is verified against a real `temporal server start-dev` via `scripts/run-samples.sh --live`.

## Coverage summary

| Classification | IDs | Original | Current |
|---|---|---:|---:|
| Existing canonical coverage | C01–C19 | 19 | 19 |
| Newly covered GA concepts (Wave 1) | G02, G03, G04, G08, G10, G16, G23, G24 | 0 | 8 |
| Remaining GA-ready | Remaining G IDs | 58 | 50 |
| Preview, partial or verify | P01–P11 | 11 | 11 |
| Architecture-specific | X01–X07 | 7 | 7 |
| **Total** | | **95** | **95** |

- **16** canonical standalone runnable projects (`samples/*/`).
- **27/95** concepts covered by runnable canonical samples.
- **88** applicable concepts (95 total minus 7 architecture-specific translations).
- **50** additional GA-ready concepts remaining.
- **11** preview, partial, or verification-dependent concepts.
- **7** architecture-specific or out-of-scope concepts.

All 16 workers use `temporal.WorkerOptions` and `temporal.worker.Worker.from_options` to select pollers from their registrations. This migration leaves the teaching concepts and live contracts unchanged.

> Sample manifests pin `v0.1.0-alpha.2` and grant only `.Scheduler` to `temporal.core`. The hermetic and live suites use a local mirror of the checkout. Refresh the standalone lockfiles against the release tag after publication.

## Existing canonical concepts

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| C01 | Typed workflow invoking a remote activity | GA | [hello_activity](../samples/hello_activity/README.md) | [expected.json](../samples/hello_activity/expected.json) | — |
| C02 | Local activities and history markers | GA | [hello_local_activity](../samples/hello_local_activity/README.md) | [expected.json](../samples/hello_local_activity/expected.json) | — |
| C03 | Durable sleep and virtual-time testing | GA | [hello_timer](../samples/hello_timer/README.md) | [expected.json](../samples/hello_timer/expected.json) | — |
| C04 | Stateful initialization, signals, conditions and handler draining | GA | [hello_signal_query_update](../samples/hello_signal_query_update/README.md) | [expected.json](../samples/hello_signal_query_update/expected.json) | Sequential lock-protected contention and draining taught in [safe_message_handlers](../samples/safe_message_handlers/README.md) (G16) |
| C05 | Read-only workflow queries | GA | [hello_signal_query_update](../samples/hello_signal_query_update/README.md) | [expected.json](../samples/hello_signal_query_update/expected.json) | — |
| C06 | Updates, validation, rejection and returned results | GA | [hello_signal_query_update](../samples/hello_signal_query_update/README.md) | [expected.json](../samples/hello_signal_query_update/expected.json) | — |
| C07 | Typed child workflow execution and results | GA | [hello_child_workflow](../samples/hello_child_workflow/README.md) | [expected.json](../samples/hello_child_workflow/expected.json) | — |
| C08 | Continue-As-New with state handoff | GA | [hello_continue_as_new](../samples/hello_continue_as_new/README.md) | [expected.json](../samples/hello_continue_as_new/expected.json) | — |
| C09 | Activity heartbeats and cancellation delivery | GA | [hello_cancellation_saga](../samples/hello_cancellation_saga/README.md) | [expected.json](../samples/hello_cancellation_saga/expected.json) | Heartbeat checkpoint resumption on retry is covered separately in [activity_retry](../samples/activity_retry/README.md) (G24) |
| C10 | Workflow cancellation and detached cleanup | GA | [hello_cancellation_saga](../samples/hello_cancellation_saga/README.md) | [expected.json](../samples/hello_cancellation_saga/expected.json) | — |
| C11 | Patching and patch deprecation | GA | [hello_patching](../samples/hello_patching/README.md) ([tests](../samples/hello_patching/workflow_tests.blood)) | [expected.json](../samples/hello_patching/expected.json) | Patch deprecation verified hermetically in `workflow_tests.blood` |
| C12 | Historical replay and nondeterminism detection | GA | [hello_patching](../samples/hello_patching/README.md) ([tests](../samples/hello_patching/workflow_tests.blood)) | [expected.json](../samples/hello_patching/expected.json) | Nondeterminism replay verified hermetically in `workflow_tests.blood`; server history fetch and bulk replay tracked under G54 |
| C13 | Synchronous Nexus operations and endpoints | GA | [hello_nexus](../samples/hello_nexus/README.md) | [expected.json](../samples/hello_nexus/expected.json) | — |
| C14 | Asynchronous workflow-backed Nexus operations | GA | [hello_nexus](../samples/hello_nexus/README.md) ([tests](../samples/hello_nexus/workflow_tests.blood)) | Hermetic sample coverage only | Live contract currently exercises the synchronous case |
| C15 | Schedule provisioning, triggering and cleanup | GA | [hello_schedule](../samples/hello_schedule/README.md) | [expected.json](../samples/hello_schedule/expected.json) | Programmatic Blood client schedule lifecycle management tracked under G36 |
| C16 | End-to-end payload encryption | GA | [hello_codec_encryption](../samples/hello_codec_encryption/README.md) | [expected.json](../samples/hello_codec_encryption/expected.json) | — |
| C17 | HTTP codec server for UI and CLI | GA | [hello_codec_encryption](../samples/hello_codec_encryption/README.md) | [expected.json](../samples/hello_codec_encryption/expected.json) | — |
| C18 | Multi-step money transfer, idempotency keys and human approval | GA | [money_transfer](../samples/money_transfer/README.md) | [expected.json](../samples/money_transfer/expected.json) | — |
| C19 | Saga compensation on failure and cancellation | GA | [money_transfer](../samples/money_transfer/README.md), [hello_cancellation_saga](../samples/hello_cancellation_saga/README.md) | [expected.json](../samples/money_transfer/expected.json) | — |

## GA-ready concepts

### Workflow control

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G01 | Exclusive and multiple-choice branching | GA | Planned (`workflow_dsl`) | Pending | Add branching example |
| G02 | Parallel fan-out and ordered fan-in | GA | [parallel_activities](../samples/parallel_activities/README.md) ([tests](../samples/parallel_activities/workflow_tests.blood)) | [join case](../samples/parallel_activities/expected.json) (single-item wiring) | Multi-item ordering verified hermetically |
| G03 | Process results in completion order | GA | [parallel_activities](../samples/parallel_activities/README.md) ([tests](../samples/parallel_activities/workflow_tests.blood)) | [order case](../samples/parallel_activities/expected.json) (single-item wiring) | Multi-item ordering verified hermetically |
| G04 | First completion wins, cancel remaining work | GA | [parallel_activities](../samples/parallel_activities/README.md) ([tests](../samples/parallel_activities/workflow_tests.blood)) | [race case](../samples/parallel_activities/expected.json) (queued-cancel race) | Same-turn tie breaking verified hermetically |
| G05 | DSL and data-driven workflow interpreter | GA | Planned (`workflow_dsl`) | Pending | Add DSL interpreter sample |
| G06 | Dynamic workflow, activity and message dispatch | GA | Planned (`workflow_dsl`) | Pending | Add dynamic dispatch sample |
| G07 | Deterministically reading changing configuration | GA | Planned (`workflow_dsl`) | Pending | Add recorded configuration sample |
| G08 | Scoped cancellation of selected work | GA | [parallel_activities](../samples/parallel_activities/README.md) ([tests](../samples/parallel_activities/workflow_tests.blood)) | [race case](../samples/parallel_activities/expected.json) | Multi-loser failure cancellation verified hermetically |

### Timers, children and batching

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G09 | Race work against a deadline or notification timer | GA | Planned | Pending | Add dedicated deadline/notification timer race example (not claimed from `updatable_timer`) |
| G10 | Update or cancel a sleeping timer | GA | [updatable_timer](../samples/updatable_timer/README.md) ([tests](../samples/updatable_timer/workflow_tests.blood)) | [expected.json](../samples/updatable_timer/expected.json) (signal rescheduling and rejected update) | Successful update rescheduling verified hermetically |
| G11 | Periodic subscriptions, trials and long-lived renewal loops | GA | Planned | Pending | Add periodic renewal/subscription loop example (not claimed from `updatable_timer`) |
| G12 | Asynchronous children, parent-close policies and named children | GA | Planned (`batch_sliding_window`) | Pending | Add async child lifecycle sample |
| G13 | Child workflow continuing as new transparently to its parent | GA | Planned (`batch_sliding_window`) | Pending | Add child continue-as-new sample |
| G14 | Sliding-window batch processing and iteration checkpoints | GA | Planned (`batch_sliding_window`) | Pending | Add bounded sliding-window batch sample |

### Messaging and coordination

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G15 | Out-of-order signals, deadlines, debounce and batch aggregation | GA | Planned | Pending | Add debounce/deadline signal aggregation example (not claimed from `safe_message_handlers`) |
| G16 | Safe message handlers, serialized mutation and draining | GA | [safe_message_handlers](../samples/safe_message_handlers/README.md) ([tests](../samples/safe_message_handlers/workflow_tests.blood)) | [expected.json](../samples/safe_message_handlers/expected.json) (sequential contention with outstanding work) | Simultaneous client RPC scheduling remains outside the sequential live contract |
| G17 | Client Signal-With-Start | GA | Planned (`message_with_start`) | Pending | Requires harness support for atomic start actions |
| G18 | Update-With-Start and lazy initialization | GA | Planned (`message_with_start`) | Pending | Requires harness support for atomic update-and-start |
| G19 | Early return while processing continues | GA | Planned (`message_with_start`) | Pending | Requires harness support for update-with-start |
| G20 | Signal requests with query polling or callback activities | GA | Planned (`message_with_start`) | Pending | Add request/response pattern sample |
| G21 | Workflow-to-workflow request and reply | GA | Planned (`resource_pool`) | Pending | Add workflow-to-workflow reply sample |
| G22 | Distributed mutex and shared resource allocation | GA | Planned (`resource_pool`) | Pending | Workflow-local `Lock` in `safe_message_handlers` is not a distributed resource mutex |

### Activity patterns

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G23 | Retry policies, per-activity timeouts and failure classification | GA | [activity_retry](../samples/activity_retry/README.md) ([tests](../samples/activity_retry/workflow_tests.blood)) | [resume and invalid cases](../samples/activity_retry/expected.json) | Policy exclusion and `schedule_to_close` cutoff verified hermetically |
| G24 | Resume from heartbeat progress following retries | GA | [activity_retry](../samples/activity_retry/README.md) ([tests](../samples/activity_retry/workflow_tests.blood)) | [resume case](../samples/activity_retry/expected.json) (attempt 2 resumed from checkpoint 2) | — |
| G25 | Frequent polling and infrequent retry-based polling | GA | Planned | Pending | Add dedicated polling sample (not claimed from `activity_retry`) |
| G26 | External asynchronous activity completion | GA | Planned (`async_activity_completion`) | Pending | Requires harness external completion driver |
| G27 | Injected activity dependencies and interchangeable implementations | GA | Planned (`worker_routing`) | Pending | Add service-layer activity DI sample |
| G28 | Standalone activity execution directly from a client | GA | Planned (`standalone_activity`) | Pending | Requires direct-activity harness contract |
| G29 | Operator-triggered retries via signals | GA | Planned | Pending | Add manual retry-on-signal example |

### Client, authentication and lifecycle

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G30 | Environment configuration, TOML profiles and overrides | GA | Companion guide (`client_configuration`) | SDK integration tests | Author companion guide |
| G31 | TLS and mutual TLS | GA | Companion guide (`client_configuration`) | SDK integration tests | Author companion guide |
| G32 | API keys, bearer metadata and credential updates | GA | Companion guide (`client_configuration`) | SDK integration tests | Author companion guide |
| G33 | Raw gRPC service calls and per-call metadata | GA | Companion guide (`client_configuration`) | SDK integration tests | Author companion guide |
| G34 | Delayed workflow starts | GA | Companion guide (`scheduling`) | Pending | Author companion guide |
| G35 | Cron recurrence and previous completion results | GA | Companion guide (`scheduling`) | Pending | Author companion guide |
| G36 | Programmatic Schedule management | GA | Companion guide (`scheduling`) | Pending | Author companion guide (declarative provisioning covered in C15) |
| G37 | Asynchronous workflow start and later result retrieval | GA | Companion guide (`workflow_lifecycle`) | Pending | Author companion guide |
| G38 | Explicit termination versus cooperative cancellation | GA | Companion guide (`workflow_lifecycle`) | Pending | Author companion guide |
| G39 | Memo creation, reading and upserting | GA | Planned (`workflow_visibility`) | Pending | Add visibility sample |
| G40 | Typed Search Attributes, visibility, listing and counting | GA | Planned (`workflow_visibility`) | Pending | Requires visibility assertions in harness |
| G41 | Workflow recovery using histories, reset or signal reapplication | GA | Companion guide (`workflow_lifecycle`) | Pending | Author companion guide |

### Data conversion and codecs

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G42 | Custom payload converters and domain serialization | GA | Planned (`payload_conversion`) | Pending | Add payload conversion sample |
| G43 | Protobuf interoperability | GA | Planned (`payload_conversion`) | Pending | Add Protobuf interop sample |
| G44 | Compression and codec composition | GA | Planned (`payload_conversion`) | Pending | Add Gzip/Zlib compression + codec composition sample |
| G45 | Encoding failure messages and stack traces | GA | Planned (`payload_conversion`) | Pending | Add failure encoding sample |

### Observability and interceptors

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G46 | Context propagation through workflow and activity headers | GA | Planned (`telemetry`) | Pending | Add telemetry sample |
| G47 | Replay-aware logging and contextual filtering | GA | Planned (`telemetry`) | Pending | Add replay-aware logging sample |
| G48 | Counting, filtering and policy-enforcing interceptors | GA | Planned (`telemetry`) | Pending | Add interceptor sample |
| G49 | Custom metrics, runtime metrics and Prometheus | GA | Planned (`telemetry`) | Pending | Add metrics sample |
| G50 | OpenTelemetry tracing across client, workflow and activity | GA | Planned (`telemetry`) | SDK integration tests | Add tracing sample |

### Worker patterns, versioning and replay

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G51 | Dedicated activity workers and polyglot execution | GA | Planned (`worker_routing`) | Pending | Requires multi-worker harness support |
| G52 | Worker-specific queues, file locality and host recovery | GA | Planned (`worker_routing`) | Pending | Requires multi-queue harness support |
| G53 | Worker Deployment Versioning and controlled rollout | GA | Planned (`worker_versioning`) | SDK integration tests | Requires multi-version worker harness support |
| G54 | Fetching and bulk-replaying historical executions | GA | Companion guide (`bulk_replay`) | Pending | Author companion guide |

### Nexus patterns

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| G55 | Concurrent Nexus calls and cancellation | GA | Planned (`nexus_messaging`) | Pending | Add Nexus concurrency sample |
| G56 | Nexus context and header propagation | GA | Planned (`nexus_messaging`) | SDK integration tests | Add Nexus propagation sample |
| G57 | Mapping a Nexus request to multiple workflow arguments | GA | Planned (`nexus_messaging`) | Pending | Add Nexus multi-arg sample |
| G58 | Signaling, querying and updating workflows through ordinary Nexus handlers | GA | Planned (`nexus_messaging`) | Pending | Add Nexus messaging sample |

## Preview, partial and unverified concepts

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| P01 | External payload storage | Preview supported | Planned (`external_storage`) | Pending | Build sample with memory driver and external references |
| P02 | Standalone Nexus operations from clients | Preview supported | Planned (`standalone_nexus`) | SDK integration tests | Requires feature-enabled harness support |
| P03 | Custom workflow spans and plugin-based instrumentation | Experimental supported | Planned (`telemetry` variant) | Pending | Add optional telemetry variant |
| P04 | Eager workflow start | Partial | — | — | Finish worker slot reservation and direct dispatch |
| P05 | Nexus serialization context | Partial | — | — | Reconcile worker/simulator context handling and verify round trip |
| P06 | Nexus completion callbacks | Partial | — | — | Complete delivery and worker notification hooks |
| P07 | Temporal Operation handlers | Missing | — | — | Implement dedicated handler abstraction |
| P08 | Standalone-activity-backed Nexus operations | Partial / gap | — | — | Verify and implement native backing-operation lifecycle |
| P09 | Workflow Streams | Missing | — | — | Implement experimental stream abstraction |
| P10 | Dynamic mTLS certificate refresh | Verify | — | — | Prove uninterrupted rotation across client/worker lifecycle |
| P11 | Automatic background activity heartbeating | Verify | — | — | Demonstrate reusable automatic heartbeat facility |

## Architecture-specific and excluded concepts

| ID | Concept | SDK readiness | Sample evidence | Live evidence | Remaining gap |
|---|---|---|---|---|---|
| X01 | Numeric `GetVersion` and custom version markers | Architecture translation | [hello_patching](../samples/hello_patching/README.md) | — | Blood uses `patched` and `deprecate_patch` per [ADR 0006](adr/0006-patching-and-features-conformance.md) |
| X02 | `SideEffect` and `MutableSideEffect` | Architecture translation | [hello_local_activity](../samples/hello_local_activity/README.md) | — | Blood uses Local Activities per [ADR 0006](adr/0006-patching-and-features-conformance.md) |
| X03 | Go Session APIs and session-failure semantics | Architecture translation | Planned (`worker_routing`) | — | Use worker-specific queues for locality with explicit recovery |
| X04 | Running JWT issuers, JWK endpoints and server authorization infrastructure | Out of scope | Companion guide (`client_configuration`) | — | Demonstrate authenticated client metadata only |
| X05 | Transparent gRPC payload-transforming proxy | Architecture translation | [hello_codec_encryption](../samples/hello_codec_encryption/README.md) | — | Use remote codecs and codec servers |
| X06 | Redis Streams and Immer-backed push subscriptions to query state | Architecture translation | [hello_signal_query_update](../samples/hello_signal_query_update/README.md) | — | Use query-based observation or a separate subscription service |
| X07 | TypeScript's arbitrary workflow-to-host Sinks mechanism | Architecture translation | Planned (`telemetry`) | — | Use replay-aware logging, metrics, tracing, and explicit activities |

## Remaining implementation roadmap

- **Wave 1 (complete):** `activity_retry`, `parallel_activities`, `updatable_timer`, `safe_message_handlers` (12 → 16 canonical projects, 19 → 27 concepts covered).
- **Wave 2 (advanced orchestration):** `batch_sliding_window`, `resource_pool`, `workflow_dsl`, `workflow_visibility` (16 → 20 projects).
- **Wave 3 (client-driven execution):** `message_with_start`, `async_activity_completion`, `standalone_activity` (20 → 23 projects; requires incremental `scripts/run-samples.sh` contract extensions).
- **Wave 4 (production integration patterns):** `telemetry`, `payload_conversion`, `nexus_messaging`, `worker_routing`, `worker_versioning` (23 → 28 projects).
- **Companion guides:** `client_configuration`, `scheduling`, `workflow_lifecycle`, `bulk_replay`.
- **Optional preview additions:** `external_storage`, `standalone_nexus` (28 → 30 projects).
