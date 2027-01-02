# Nexus Operations, Backings, and Scoped Messaging

`temporal-sdk-blood` connects all seven Nexus handler backing and scoped workflow messaging operations through the pure-Blood `temporal.nexus.Context` effect (`caps: []`, zero FFI) across both live Workers (`temporal.worker.NexusContext`) and the virtual-clock simulator (`temporal.testing.WorkflowEnvironment` via `TestServices`).

## Architecture Overview

```mermaid
flowchart LR
    Caller["Caller Workflow (NexusClient)"] --> Server["Temporal Server / Endpoint"]
    Server --> Worker["Handler Worker (NexusContext)"]
    Worker --> Dispatch["Service.NexusDispatch"]
    Dispatch --> Context["temporal.nexus.Context.invoke"]
    Context --> Live["Live Worker (temporal.worker.NexusMessagingState + OperationInvocationState)"]
    Context --> Sim["Simulator (WorkflowEnvironment SimNexusBridge)"]
    Live --> Outcome["attach_outcome_links onto StartOperationResponse field 2"]
    Sim --> Outcome
```

## Seven Backing and Messaging Operations

Every helper runs inside a Nexus handler with `needs { temporal.nexus.Context }` and never exposes a linear `temporal.Client` handle (ADR 0004):

| Operation | `OperationRequest` Variant | Pure-Blood Helper | Async Backing Slot | Signal Slot | Links |
| --- | --- | --- | --- | --- | --- |
| Workflow Run | `.StartWorkflowRun` | `temporal.nexus.start_workflow_operation` / `start_workflow_run` | Claims `.Workflow` (at most 1) | — | `StartWorkflowExecutionResponse.link` (field `4`) or canonical `WorkflowEvent` link |
| Standalone Activity | `.StartActivity` | `temporal.nexus.start_activity_operation` | Claims `.Activity` (at most 1) | — | Server Activity link (or simulated Activity link) |
| Workflow Update | `.StartUpdate` | `temporal.nexus.start_update_operation` | Claims `.Update` (at most 1) | — | Update link on Accepted; `.Sync` when already completed |
| Update-with-Start | `.StartUpdateWithStart` | `temporal.nexus.start_update_with_start_operation` | Claims `.Update` (at most 1) | — | Update link on Accepted; `.Sync` when already completed |
| Signal Workflow | `.SignalWorkflow` | `temporal.nexus.signal` | — | Claims single signal slot | Server signal link recorded in call order |
| Signal-with-Start | `.SignalWithStartWorkflow` | `temporal.nexus.signal_with_start` | — | Claims single signal slot | Server `signal_link` (field `3`) recorded in call order |
| Query Workflow | `.QueryWorkflow` | `temporal.nexus.query` | — | Repeatable (never claims slot) | `QueryLinkPolicy.BestEffort` (or `.RequireLink`) |

## Outcome Link Propagation

`encode_nexus_outcome` attaches the canonical `temporal.api.common.v1.Link.WorkflowEvent` link (`EVENT_TYPE_WORKFLOW_EXECUTION_STARTED` + `EventReference`) for `.WorkflowRun` outcomes when the token decodes and `execution.run_id` is non-empty.

On live Workers (`ScopedNexusHandler.handle_start`) and in `WorkflowEnvironment`, any links recorded during the invocation (`ScopedNexusContext.recorded_links(job_id)` / `SimNexusCallState.recorded_links`) are merged onto `.Sync` and `.Async` outcomes via `temporal.nexus.attach_outcome_links`, preserving call order and deduplicating exact `(link_type, url)` pairs before encoding `StartOperationResponse` field `2`.

```rust
let outcome = temporal.nexus.start_workflow_operation(
    OrderWorkflow.run,
    request,
    temporal.StartWorkflowOptions.new("order-${request.id}", ctx.task_queue),
)?
```

## Single-Signal Rule (Go SDK Parity)

Matching Temporal Go SDK v1.53.0, each Nexus handler invocation allows **at most one successful** `signal` or `signal_with_start` call.

- Pre-send validation failures and RPC/decode errors release the slot so retries can proceed.
- A second call after a successful signal (or while one is in flight) fails with non-retryable `BAD_REQUEST`.
- `query` never claims the signal slot and may repeat arbitrarily before or after a signal.

## Cancellation Routing and `cancel_backing`

```mermaid
flowchart TD
    Req["CancelOperation(token)"] --> Decode["OperationToken.decode + namespace check"]
    Decode --> Cb{"is_callback_only()?"}
    Cb -->|Yes| RejectCb["BAD_REQUEST (0 RPCs, 0 overrides)"]
    Cb -->|No| Kind{"Token kind"}
    Kind -->|".Update (run_id != '')"| HookUpd["Dispatch.cancel_backing"]
    HookUpd -->|".Handled"| Done["CancelOperation OK (0 RPCs)"]
    HookUpd -->|".UseDefault"| RejectUpd["BAD_REQUEST (0 RPCs; never cancels workflow)"]
    Kind -->|".Workflow / .Activity"| DispatchCancel["Dispatch.dispatch_cancel (route + async check)"]
    DispatchCancel --> HookWA["Dispatch.cancel_backing"]
    HookWA -->|".Handled"| Done
    HookWA -->|".UseDefault"| Legacy["cancel_workflow / cancel_activity -> default RPC"]
```

Override `cancel_backing` on your `Dispatch` layer to handle cancellation per token kind without touching `Worker.run` or `RegisteredWorker.run` `needs`:

```rust
pub layer CustomCancelOverride: temporal.nexus.Dispatch
    needs { temporal.nexus.Dispatch }
{
    fn cancel_backing(
        service_name: str,
        operation_name: str,
        token: temporal.nexus.OperationToken,
    ) -> temporal.nexus.CancelDisposition
        fails { temporal.nexus.HandlerError, temporal.Failure }
    {
        match token {
            .Update { workflow_id, update_id, .. } => {
                // Handle Update cancellation explicitly without canceling the workflow.
                .Handled
            },
            _ => .UseDefault,
        }
    }
}
```

Why default Update cancellation never cancels the backing workflow: a workflow Update is a single operation targeting a long-lived entity workflow. Canceling the Nexus operation must never implicitly tear down the entire workflow execution.

## Server `1.32.2` vs Newer Server Capability Matrix

| Feature | Temporal Server `1.32.2` (CLI `1.10.1`) | Newer Servers (with feature flags) |
| --- | --- | --- |
| Workflow-backed ops & `StartWorkflowExecution` callback | Supported by default | Supported by default |
| `StartWorkflowExecutionResponse.link` (field `4`) | Optional; falls back to canonical `WorkflowEvent` link if absent | Preserved verbatim when returned |
| Standalone Activity-backed ops | Supported with `activity.enableStandalone=true` and `activity.enableCallbacks=true` | Supported with flag / GA |
| Async Update-backed ops (`wait_for_stage: .Accepted`) | Already-completed Updates & Update-with-Start pass live with `frontend.enableUpdateWorkflowExecutionAsyncAccepted=true`; Server `1.32.2` accepts async Update links but does not deliver completion callbacks on `UpdateRequest.callbacks` (verified hermetically in `WorkflowEnvironment`) | Supported with flag / GA |
| Standalone Nexus ops (`nexusoperation.enableStandalone=true`) | Supported with dynamic config | Supported with flag / GA |
| `QueryWorkflowResponse.link` backlinks | Often absent; use `QueryLinkPolicy.BestEffort` (live workers default to `BestEffort`) | Returned when server emits query links; enforce with `QueryLinkPolicy.RequireLink` |
| `propagated_nexus_serialization_context` (field `30`) | Accepted on write; echoing field `44`/`5` optional | Echoed on history responses |

## Testing Strategy

- **Hermetic (`< 1 ms` per test):** `pkg/temporal.testing/operation_backing_tests.blood` exercises all 7 `OperationRequest` variants, link inspection via `env.nexus_operation_links(handle, seq)`, callback-before-start buffering, retry deduplication, single-signal enforcement, repeatable queries with `simulate_query_links` on and off, and per-kind `cancel_backing` overrides (including `std.Tape` property tests tagged `@tag("property")`).
- **Live Dev Server (`@tag("live-server", "core-ffi")`):** `pkg/temporal.integration/nexus_backing_tests.blood` runs a single disposable `temporal server start-dev` instance with `activity.enableStandalone=true`, `activity.enableCallbacks=true`, `frontend.enableUpdateWorkflowExecutionAsyncAccepted=true`, and `nexusoperation.enableStandalone=true`, validating real callbacks, links, failures, cancellation, and `Replayer.replay_history_json`.
