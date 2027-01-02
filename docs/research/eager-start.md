# Eager Workflow Start Trace (`temporal-sdk-blood` + `sdk-rust`)

> **Verdict:** Tests and documentation only. Pinned `temporalio/sdk-rust` (`5aee6c924f036acff448acb07422745c7e348a95`) already reserves the Workflow Task (WFT) slot and dispatches `eager_workflow_task` (response field 2) over the shared `CoreConnection` and its `Arc<ClientWorkerSet>`. The Blood SDK **must not** duplicate reservation/dispatch, add a reservation ABI, or expose a public `PollWorkflowTaskQueueResponse`.

## Environment & Provenance

| Component | Value |
|---|---|
| Blood toolchain | `0.0.30` (`#76630ce8`) |
| `temporal-sdk-blood` base commit | `9151781` |
| `third_party/sdk-rust` pin | `5aee6c924f036acff448acb07422745c7e348a95` |
| Native archive | Locally built via `scripts/build-core.sh` (`pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a`) |
| Temporal CLI / Server | `temporal version 1.10.1 (Server 1.32.2, UI 2.56.4)` |
| Server dynamic config flag | `--dynamic-config-value system.enableEagerWorkflowStart=true` |
| Server capability check | `GetSystemInfo.capabilities.eager_workflow_start == true` |

## End-to-End Trace

```mermaid
flowchart TD
    Caller["Caller (StartWorkflowOptions.with_eager_execution(true))"]
    ClientOps["Client.start_workflow / execute_workflow (pkg/temporal/client/workflow_ops.blood)"]
    UwsGuard["validate_update_with_start_options rejects eager (pkg/temporal/client/state.blood)"]
    Encode["encode_start_workflow_execution_request field 17 (pkg/temporal/client_proto/workflow_rpc.blood)"]
    SharedId["Client.share_core_handle -> LiveRegistry ClientEntry.raw (pkg/temporal.core/live/layer.blood)"]
    WorkerNew["Worker creation -> share_core_handle -> Core.create_worker (pkg/temporal.worker/worker.blood)"]
    ShimRpc["temporal_core_client_rpc_call(client->raw) (temporal_blood_bridge.c)"]
    ShimWorker["temporal_core_worker_new(client->raw) / replace_client (temporal_blood_bridge.c)"]
    RustConn["CoreConnection clone shares ClientWorkerSet (client/src/lib.rs)"]
    Interceptor["start_workflow_execution interceptor (client/src/grpc.rs)"]
    Reserve["try_reserve_wft_slot(namespace, task_queue) (client/src/worker.rs)"]
    Miss["Miss: clears request field 17"]
    Hit["Hit: populates field 28 (deployment options) & holds Slot"]
    Server["Temporal Server (StartWorkflowExecution)"]
    Dispatch["Response field 2 -> slot.schedule_wft(task) inside Core"]
    Decode["decode_start_workflow_execution_response skips field 2 (workflow_rpc.blood)"]

    Caller --> ClientOps
    Caller -. "Update-with-Start" .-> UwsGuard
    ClientOps --> Encode --> SharedId --> ShimRpc --> RustConn
    WorkerNew --> SharedId
    WorkerNew --> ShimWorker --> RustConn
    RustConn --> Interceptor --> Reserve
    Reserve -- "No matching workflow worker / slot" --> Miss --> Server
    Reserve -- "Matching worker & free WFT slot" --> Hit --> Server
    Server -- "eager_workflow_task (field 2)" --> Dispatch --> Decode
    Server -- "no field 2" --> Decode
```

### Verified Source Locations

| Stage | Location | Verified Behavior |
|---|---|---|
| Option | `pkg/temporal/client/options.blood:114,269` | `StartWorkflowOptions.request_eager_execution` defaults to `false`; fluent setter `with_eager_execution` sets it. |
| Request build | `pkg/temporal/client/state.blood:878` | Copies `options.request_eager_execution` into `StartWorkflowExecutionRequest`. |
| Wire encode | `pkg/temporal/client_proto/workflow_rpc.blood:62` | Encodes field `17` as varint `1` only when `true` (`write_true_bool`). |
| Multi-op exclusions | `pkg/temporal/client/state.blood:203` | `validate_update_with_start_options` rejects `request_eager_execution: true` with `ClientError.InvalidConfig` and zero RPCs. |
| `signal_with_start` | `pkg/temporal/client_proto/interaction_rpc.blood:200` | `SignalWithStartWorkflowExecutionRequest` has no eager boolean field (its field `17` is length-delimited `memo`). |
| Start RPC path | `pkg/temporal/client/workflow_ops.blood:29,135` | Both `start_workflow` and `execute_workflow` call `start_workflow_values` -> `invoke_state_rpc` (`pkg/temporal/client/state.blood:489`) -> `acquire_connected_client` -> `Core.rpc_call`. |
| Worker creation | `pkg/temporal.worker/worker.blood:73-85` | Calls `client.share_core_handle()`, passes that handle to `Core.create_worker`, then validates the worker. |
| Shared registry ID | `pkg/temporal.core/live/layer.blood:138,158,279` | `live_share_client` returns the exact same registry ID (referencing the same `ClientEntry.raw`); `live_rpc_call`, `live_create_worker`, and `live_replace_client` all resolve the same `client_raw`. |
| C shim bridge | `pkg/temporal.core/native/c_shim/temporal_blood_bridge.c:1089,1732,2217` | Passes `client->raw` to `temporal_core_client_rpc_call`, `temporal_core_worker_new`, and `temporal_core_worker_replace_client`. |
| Rust bridge | `third_party/sdk-rust/crates/sdk-core-c-bridge/src/client.rs:616,1031,1506` and `worker.rs:644` | Clones `CoreConnection`, invokes `WorkflowService::start_workflow_execution`, and encodes the raw response bytes via `prost::Message::encode_to_vec`. |
| Rust connection & worker set | `third_party/sdk-rust/crates/client/src/lib.rs:332-347,652` and `grpc.rs:261` | `Connection::clone` shares `Arc<ClientWorkerSet>`; `RawClientProducer::get_workers_info` returns `Some(self.workers())`. |
| Reservation & dispatch | `third_party/sdk-rust/crates/client/src/grpc.rs:782-819`, `client/src/worker.rs:123`, `sdk-core/src/worker/slot_provider.rs:46,88` | Reserves by `(namespace, task_queue)`, filters to `enable_workflows`, clears field `17` on miss, populates field `28` (`eager_worker_deployment_options`) if configured, and calls `slot.schedule_wft(task)` when response field `2` is present. |
| Worker lifecycle | `third_party/sdk-rust/crates/sdk-core/src/worker/mod.rs:717,932,1266,1674` | `new_with_pollers` registers the worker; `replace_client` unregisters from the old client and re-registers on the new client; `initiate_shutdown` unregisters the slot provider immediately; `finalize_shutdown` completes unregistration. |
| Response decode | `pkg/temporal/client_proto/workflow_rpc.blood:213-244` | Decodes fields `1` (`run_id`), `3` (`started`), `5` (`status`), and `6` (`first_execution_run_id`), and skips unknown fields including field `2` (`eager_workflow_task`) via `reader.skip_field(wire_type)?`. |

### Upstream Reference

Matches `temporalio/sdk-rust` oracle test `connection_eager_start_dispatches_wft` (`third_party/sdk-rust/crates/client/src/grpc.rs:2475`) and `eager_wf_start` (`third_party/sdk-rust/crates/sdk-core/tests/integ_tests/workflow_tests/eager.rs:27`).

## Observed Live Native Matrix

Test: `pkg/temporal.core/live/eager_connection_tests.blood` (`@tag("live-server", "core-ffi", "core-tokio")`), using `workflow_task_timeout_ms: 120_000` (longer than the test timeout so WFT retries cannot masquerade as eager dispatch).

| # | Worker Registration | Start Client | Task Queue | Eager Flag | Expected Field 2 | Observed |
|---:|---|---|---|---:|---|---|
| 1 | Client A | Client A | `blood-eager-matrix-tq` | `false` | Absent | Absent |
| 2 | Client A | Client A | `blood-eager-matrix-tq` | `true` | Present + immediate WFT | Present; `InitializeWorkflow` attempt 1 completed with `"Hello World"` |
| 3 | Client A | Client B (distinct) | `blood-eager-matrix-tq` | `true` | Absent | Absent |
| 4 | Client A | Client A | `blood-eager-other-tq` | `true` | Absent | Absent |
| 5 | Replaced A → B | Client A | `blood-eager-matrix-tq` | `true` | Absent | Absent |
| 6 | Replaced A → B | Client B | `blood-eager-matrix-tq` | `true` | Present + immediate WFT | Present; `InitializeWorkflow` attempt 1 completed with `"Hello World"` |
| 7 | Shutdown initiated | Client B | `blood-eager-matrix-tq` | `true` | Absent | Absent |
| 8 | Shutdown finalized | Client B | `blood-eager-matrix-tq` | `true` | Absent | Absent |

### Additional Proof Tests

- `pkg/temporal/client/activity_admin_tests.blood`:
  - `StartWorkflowOptions.request_eager_execution` defaults `false`, forwards field `17` when `true`, clears it when toggled back to `false` (checked directly with `ProtoReader`), decodes responses containing opaque field `2`, and preserves `first_execution_run_id` fallback when field `6` is empty.
  - `execute_workflow` forwards field `17` and tolerates field `2` in the start response.
  - `signal_with_start` never emits a boolean eager flag on field `17`.
  - `start_update_with_start` and `execute_update_with_start` reject `request_eager_execution: true` client-side with `ClientError.InvalidConfig` and zero recorded RPCs.
- `pkg/temporal/client_proto/eager_tests.blood`:
  - Deterministic tests for field `17` encoding/decoding and skipping field `2` across empty, 127/128-byte length boundaries, repeated occurrences, and malformed nested bytes inside valid outer framing.
  - Negative tests rejecting malformed outer field `2` framing (truncated length, truncated payload, invalid wire type `6`, deprecated group wire type `3`) with `PayloadError.InvalidProtobuf`.
  - `@tag("property")` `std.Tape` test injecting arbitrary opaque field `2` bytes before, between, and after fields `1`, `3`, `5`, and `6`.
- `pkg/temporal.core/live/eager_connection_tests.blood`:
  - Offline `@tag("core-ffi")` `LiveRegistry` proof confirming `live_share_client` shares identical `ClientEntry.raw`, distinct clients have distinct `raw`, and `replace_client` transfers `WorkerEntry.client_id` and `internal_refs`.

## Why Blood Must Not Duplicate Dispatch

1. **Double execution risk:** `temporalio-client`'s gRPC interceptor (`client/src/grpc.rs:810-817`) already calls `slot.schedule_wft(task)` before the C bridge returns the serialized `StartWorkflowExecutionResponse` bytes to Blood. Re-injecting field `2` from Blood would dispatch the same WFT twice.
2. **No extra ABI needed:** Existing `temporal_core_client_rpc_call`, `temporal_core_worker_new`, and `temporal_core_worker_replace_client` already share the exact `CoreConnection` pointer (`client->raw`) and `Arc<ClientWorkerSet>`.
3. **Clean wire surface:** Because Core handles dispatch transparently inside the bridge, `temporal.proto.StartWorkflowExecutionResponse` intentionally omits field `2` and avoids exposing a public `PollWorkflowTaskQueueResponse`.

## Scope & Deferred Notes

- **Three distinct observations:** Serializing request field `17`, observing response field `2`, and verifying immediate WFT activation/completion are distinct checks and are tested separately.
- **Connection identity:** Sharing a `RuntimeHandle` or server endpoint alone does not share a worker registry; eager dispatch requires sharing the same `Client` (`ClientEntry.raw` / `Arc<ClientWorkerSet>`).
- **Package boundary:** `temporal.core` cannot import `temporal.worker`, so the live native test drives the underlying `temporal.Core` worker contract directly (`create_worker`, `validate_worker`, `replace_client`, `poll_workflow_activation`, `complete_workflow_activation`, `initiate_worker_shutdown`, `finalize_worker_shutdown`).
- **Note on `PARITY.md`:** `PARITY.md` was intentionally not edited in this PR to avoid merge conflicts across parallel PRs.
