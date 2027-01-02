# Nexus Serialization Context

`temporal-sdk-blood` binds every Nexus payload, failure, and external storage reference to an explicit `temporal.SerializationContext` so that codecs, converters, and storage drivers never lose endpoint, service, operation, or direction (`is_input`) metadata across worker boundaries or replay.

## Direct vs. Propagated Scope

Two distinct contexts govern a Nexus operation backed by a Temporal Workflow:

```mermaid
flowchart LR
    Caller["Caller Workflow (caller_tq)"] -->|"Nexus { endpoint, service, operation, is_input: true }"| Handler["Nexus Handler (handler_tq)"]
    Handler -->|"StartWorkflowExecution field 30 (PropagatedNexusSerializationContext)"| Server["Temporal Server"]
    Handler -->|"input / memo / user_metadata encoded under Workflow context"| Server
    Server -->|"InitializeWorkflow field 27"| Backing["Backing Workflow (handler_tq)"]
    Backing -->|"Result / Failure encoded under Nexus { ..., is_input: false }"| Server
    Server -->|"Raw passthrough resolution"| Caller
```

- **Direct Nexus context (`SerializationContext.Nexus`):**
  - Request input from caller to handler uses `is_input: true`.
  - Synchronous handler return values, synchronous operation failures, and caller-side Nexus operation resolution decoding use `is_input: false`.
- **Backing Workflow execution context (`SerializationContext.Workflow`):**
  - The backing workflow's `input`, `memo`, and `user_metadata` remain encoded under `SerializationContext.Workflow`.
- **Propagated Nexus context (`PropagatedNexusSerializationContext`):**
  - Carried on `StartWorkflowExecutionRequest` field `30` when starting a workflow from `LiveNexusContext` or `ScopedNexusContext` (and omitted when `endpoint`, `service`, and `operation` are all empty).
  - Delivered to the backing workflow via `InitializeWorkflow` field `27` (and inherited across `ContinueAsNew`).
  - Used by the backing workflow when encoding its completion result and failure (`is_input: false`), which the Server (and `WorkflowEnvironment` simulator) pass through raw to the caller.
  - On client-side reads, `GetWorkflowExecutionHistoryResponse` field `5` selects the propagated Nexus result context (`is_input: false`) when present, falling back to `SerializationContext.Workflow` for legacy histories.

```rust
// Pure Blood client builder forwards field 30 when started from a Nexus context
let req = temporal.proto.StartWorkflowExecutionRequest {
    propagated_nexus_serialization_context: .Some(
        temporal.PropagatedNexusSerializationContext {
            endpoint: context.endpoint,
            service: context.service,
            operation: context.operation,
        },
    ),
    ..base_request
}
```

## Support Matrix

| Surface | `StartWorkflowExecution` field `30` | `InitializeWorkflow` field `27` / History field `44` / Response field `5` | Notes |
| --- | --- | --- | --- |
| **Hermetic SDK (`Core.Memory` + `WorkflowEnvironment` + `Replayer`)** | Sent and verified | Propagated, inherited across Continue-As-New, and replayed under strict codec | Verified in `pkg/temporal.integration/nexus_context_tests.blood` across success, structured failure, external storage hydration, retry, cancel, legacy absence, and `std.Tape` property parity |
| **Baseline Server `1.32.2` / CLI `1.10.0–1.10.1` / `api-go v1.63.5`** | Sent on wire and accepted without error | Not echoed by baseline Server `1.32.2` | Live test in `pkg/temporal.integration/nexus_context_live_tests.blood` asserts field `30` transmission, probes fields `44`/`5` compatibly, and verifies strict-codec direct sync success/failure and sentinel absence |
| **Capable Server (with server-side propagation)** | Sent and persisted | Echoed on history events and responses | `probe_started_event_field_44` and `GetWorkflowExecutionHistoryResponse.propagated_nexus_serialization_context` assert exact equality automatically when present |

> [!NOTE]
> Activity and Update producer end-to-end tests are pending in PR-29. No claim in this document or test suite relies solely on an outbound header test.

## Verification

Run the hermetic, property, and live verification suites:

```sh
blood test -k nexus_context --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast
blood test --tag property -k nexus_context --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fuzz 50
TEMPORAL_CLI_PATH="$(command -v temporal)" blood test --tag live-server -k nexus_context --fail-fast
TEMPORAL_CLI_PATH="$(command -v temporal)" blood test --tag live-server -k nexus_delivery --fail-fast
```
