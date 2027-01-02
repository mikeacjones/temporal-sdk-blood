# Dynamic Nexus Dispatch

Dynamic Nexus operations (`@temporal.NexusOperation(dynamic: true)`) handle unmatched operation names on a `@derive(temporal.NexusService)` service **before** typed `PayloadConverter` decoding runs.

This preserves absent vs. explicit `null` inputs, passes custom non-JSON bytes and metadata through verbatim, and guarantees `ExternalStorageDriver` and `PayloadCodec` run **at most once** per inbound payload.

## Route Precedence

Every `StartOperation` request is classified via `resolve_start_route(service_name, operation_name)` before any storage retrieval, codec decoding, or payload conversion occurs:

```mermaid
flowchart TD
    Start["StartOperation(service, operation, raw_payload)"] --> Resolve["resolve_start_route(service, operation)"]
    Resolve -->|".Notification"| Notif["build_notification_completion(...)"]
    Resolve -->|".NotFound"| NotFound["HandlerError.not_found (0 storage / 0 codec / 0 converter / 0 handler)"]
    Resolve -->|".Exact"| Exact["decode_nexus_start_input -> handle_start"]
    Resolve -->|".Dynamic"| Dyn["decode_dynamic_nexus_input -> handle_dynamic_start"]
```

Precedence is strictly:

1. **Notification** (`.Notification`) — named completion notification hooks (`OnCompleteRequest<Output, Source>`).
2. **Exact** (`.Exact`) — named operations declared on the service.
3. **Dynamic** (`.Dynamic`) — the service's single `@temporal.NexusOperation(dynamic: true)` fallback.
4. **NotFound** (`.NotFound`) — unknown services, disabled services, or restricted workers without a dynamic fallback.

No named `OperationRef` is emitted for a dynamic fallback.

## Handler Signatures

`@temporal.NexusOperation(dynamic: true)` supports three owned-parameter forms:

### Canonical 1-Parameter Raw Handler

Reads the requested operation name from `temporal.nexus.Context.current().operation` and receives `Option<temporal.Payload>` directly:

```rust
@derive(temporal.NexusService)
pub service Gateway {
    fn ping() -> str

    @temporal.NexusOperation(dynamic: true)
    fn fallback(
        input: Option<temporal.Payload>,
    ) -> temporal.Payload fails { temporal.nexus.HandlerError }
}

pub layer GatewayLive: Gateway needs { temporal.nexus.Context } {
    fn ping() -> str { "pong" }

    fn fallback(
        input: Option<temporal.Payload>,
    ) -> temporal.Payload fails { temporal.nexus.HandlerError } {
        let operation = temporal.nexus.Context.current().operation
        match input {
            .None => temporal.Payload.custom("application/x-absent", std.bytes.of_str(operation)),
            .Some(payload) => payload.clone(),
        }
    }
}
```

### Ergonomic 2-Parameter Raw Handler

Receives the requested `operation: str` directly alongside `Option<temporal.Payload>`:

```rust
@derive(temporal.NexusService)
pub service Router {
    @temporal.NexusOperation(dynamic: true)
    fn fallback(
        operation: str,
        input: Option<temporal.Payload>,
    ) -> temporal.nexus.OperationOutcome<temporal.Payload>
        fails { temporal.nexus.HandlerError, temporal.Failure }
}
```

### Legacy 2-Parameter `PayloadValue` Handler

Existing `(operation: str, input: temporal.PayloadValue)` handlers continue to compile and run unchanged. Inside `dispatch_dynamic`, `.None` adapts to `PayloadValue.Null` and `.Some(payload)` adapts to `PayloadValue.Raw { payload }`.

Invalid optional input types (such as `Option<str>`) are rejected at compile time by `@derive(temporal.NexusService)`.

## Absent Input vs. Encoded `null`

| Wire Input | `decode_dynamic_nexus_input` Calls | Value Passed to Raw Handler |
| --- | --- | --- |
| Absent payload (protobuf field 5 unset / empty in sim) | 0 storage, 0 codec, 0 converter | `.None` |
| Explicit `Payload.null()` (`encoding: binary/null`) | 1 storage retrieve, 1 codec decode, 0 converter | `.Some(Payload.null())` |
| Custom non-JSON bytes (`encoding: application/x-opaque`) | 1 storage retrieve, 1 codec decode, 0 converter | `.Some(payload)` verbatim |
| JSON bytes (`encoding: json/plain`) | 1 storage retrieve, 1 codec decode, 0 converter | `.Some(payload)` verbatim |

## Once-Only Codec & External Storage Guarantee

`temporal.decode_dynamic_nexus_input(converter, context, move input)` calls `converter.from_payload<Payload>(context.serialization_context(true), move payload)?`:

- **Inbound:** `ExternalStorageDriver.retrieve` runs once, `PayloadCodec.decode` runs once, and `Data for Payload` returns the decoded `Payload` directly with **zero `PayloadConverter.from_payload` calls**.
- **Outbound:** Returning `temporal.Payload` (or `OperationOutcome.Sync { value: payload }`) produces `DispatchOutcome.Sync { value: .Raw { payload }, links }`. `DataConverter` skips `PayloadConverter.to_payload`, runs `PayloadCodec.encode` once, runs `ExternalStorageDriver.store` once, and enforces `PayloadSizeLimits`.

## Scoped Helpers, Links, Tracing & Cancellation

Dynamic handlers execute inside the same scoped `temporal.nexus.Context` lifecycle (`ScopedNexusHandler` on workers, `SimNexusContext` bridge in `WorkflowEnvironment`) as named operations:

- Full access to `start_workflow_run` / `start_workflow_operation`, `start_activity`, `start_update`, `start_update_with_start`, `signal_workflow`, `signal_with_start_workflow`, and `query_workflow`.
- Recorded backing links are deduplicated and attached to `.Sync` and `.Async` outcomes automatically.
- `TracingNexusDispatchLayer` forwards `resolve_start_route`, `is_notification_route`, and `dispatch_notification`, and emits `.Server` spans named `"StartNexusOperation:${context.service}/${context.operation}"` and `"CancelNexusOperation:${service}/${operation}"` preserving the **actual requested operation name**.
- `CancelOperation` follows the named cancellation path (`dispatch_cancel` and `cancel_backing`) with the actual requested `service` and `operation` and validates the operation token against the dynamic handler's sync vs. async return type.

## Worker Restrictions (`NexusRegistry.Dispatch`)

When multiple workers share an application dispatch stack, `NexusRegistry.Dispatch` authoritatively enforces each worker's own registrations:

- `resolve_start_route` returns `registry.resolve(service_name, operation_name)` directly and never leaks `.NotFound` to the inner stack.
- `dispatch_dynamic` rejects `.Notification` via `reject_notification_as_ordinary_start`, rejects `.NotFound` and `.Exact` with `HandlerError.not_found`, and forwards only `.Dynamic`.
- On a restricted worker without the dynamic service or fallback registered, requests fail immediately with non-retryable `NOT_FOUND` and zero storage, codec, converter, or handler calls.
