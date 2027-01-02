# Event Groups (Experimental)

Event groups attach ordered `temporal.api.sdk.v1.EventGroupMarker` metadata
to workflow commands so UIs and tooling can correlate commands back to either
an explicit lexical scope or the inbound signal/update handler that emitted
them. Markers are **observability annotations only**: they never introduce a
new workflow command, never issue a new RPC, and never alter deterministic
command ordering during replay.

## Scoping Model

```mermaid
flowchart TD
    Main["Main workflow body"]
    Explicit["with_event_group(EventGroup { id, label })"]
    Chan["SignalChannel.receive() / try_receive()"]
    SigHandler["Dispatched @temporal.Signal handler"]
    UpdVal["@temporal.Update validator (read-only)"]
    UpdHandler["Accepted @temporal.Update handler body"]
    Wire["Command.event_group_markers (field 101 -> 302 -> 304)"]

    Main --> Explicit --> Wire
    Main --> Chan
    Chan -. "No implicit origin" .-> Wire
    SigHandler -- "InboundEvent(originating_event_id)" --> Wire
    UpdVal -. "Zero markers on Accepted / Rejected" .-> Wire
    UpdHandler -- "InboundUpdate(update_id)" --> Wire
```

| Source | Implicit Origin Marker | Explicit Labels | Notes |
| --- | --- | --- | --- |
| `with_event_group(group) { => ... }` | None (inherits active handler origin if inside one) | `Label { id, label }` | Rejects empty `id` before running body; restores outer stack on exit or error. |
| Dispatched `@temporal.Signal` handler (static or dynamic) | `InboundEvent { inbound_event_id }` when `originating_event_id != 0` | Handler-local stack only (isolated from main flow) | Persists across parks (timers/activities) and clears on handler exit. |
| `SignalChannel.receive()` / `try_receive()` | **None** | Active main-flow stack only | Reading an unmatched signal from a channel does **not** attach `InboundEvent`. |
| `@temporal.Update` validator | **None** | Read-only (cannot open `with_event_group`) | `UpdateResponse.Rejected` and `UpdateResponse.Accepted` always carry empty markers. |
| Accepted `@temporal.Update` handler body (static or dynamic) | `InboundUpdate { inbound_update_id }` when `id != ""` | Handler-local stack only (isolated from main flow) | Uses `IncomingUpdate.id` (never `protocol_instance_id`); `UpdateResponse.Completed` carries empty markers. |
| `@temporal.Query` handler | **None** | Read-only | `RespondToQuery` always carries empty markers. |

Explicit labels are encoded outside workflow code through `DataConverter`
(`PayloadConverter` + `PayloadCodec`). Implicit origins (`InboundEvent` and
`InboundUpdate`) are never passed through `PayloadCodec`.

```rust
temporal.workflow.with_event_group(
    temporal.workflow.EventGroup { id: "sig-live", label: .Some("SigLive") },
) { =>
    let ping = temporal.workflow.execute_activity(
        eg_live_ping.target(),
        payload,
        temporal.workflow.ActivityOptions {
            start_to_close_timeout: std.time.seconds(10),
        },
    )?
    // Still carries [InboundEvent(id), Label("sig-live")] after resuming from park.
    temporal.workflow.sleep(std.time.millis(1))?
}?
```

When a handler exits (normally, via cancellation, via failure, or on
`ContinueAsNewWorkflowExecution`), the runtime restores the outer event-group
context so neither implicit origins nor handler-local labels leak to later
main-flow commands.

## Wire Fields

| Layer | Message & Field | Number |
| --- | --- | --- |
| Core completion | `coresdk.workflow_commands.WorkflowCommand.event_group_markers` | `101` (repeated) |
| Server command | `temporal.api.command.v1.Command.event_group_markers` | `302` (repeated) |
| History event | `temporal.api.history.v1.HistoryEvent.event_group_markers` | `304` (repeated) |

Markers travel inline on each `WorkflowCommand` inside
`WorkflowActivationCompletion.Successful`. Ungrouped commands emit zero
field-`101` entries and stay byte-for-byte identical to pre-event-group
completions.

## Replay Compatibility & Eviction

- **Old histories (no IDs):** `originating_event_id == 0`, `DoUpdate.id == ""`,
  and missing `eventGroupMarkers` JSON replay with identical command order and
  zero implicit origin markers.
- **Current histories:** `temporal.history.parse_history_json` extracts real
  `originating_event_id` values, preserves distinct `meta.updateId` vs
  `protocolInstanceId` fields, sets `run_validator: false` for accepted updates,
  and ignores `eventGroupMarkers` JSON annotations while validating command
  sequence determinism.
- **Sticky-cache eviction (`max_cached_workflows: 1`):** `drive_sticky_run`
  replays prior committed turns with `is_replaying: true` onto a fresh `Engine`
  without resubmitting replayed completions, preserving command order and
  resumed handler origins after eviction.
- **Single-carrier handler scheduling note:** In `@derive(temporal.Workflow)`
  stateful services, generated `{T}.Handlers` dispatches one handler at a time
  on the parked carrier thread. While a signal or update handler is parked
  awaiting a timer or activity, `Workflow.Live` resumes that handler directly
  without re-entering `MessageHandlers.drain_messages()`; subsequent signals or
  updates should be processed after the parked handler finishes.

## Observed Server Retention (CLI 1.10.1 / Server 1.32.2)

Verified locally against `temporal version 1.10.1 (Server 1.32.2, UI 2.56.4)`
via [`pkg/temporal.integration/event_groups_tests.blood`](../pkg/temporal.integration/event_groups_tests.blood),
which taps `complete_workflow_activation` wire bytes before entering `sdk-core`
and scans every `BinaryHistoryEvent.raw_bytes` entry for protobuf field `304`:

- **Events scanned:** `43`
- **Events retaining field `304`:** `4` (`8` total markers, `2` per event):
  - Event `11` (`ActivityTaskScheduled` in `sig_live` before park): `InboundEvent` + `Label("sig-live")`
  - Event `17` (`TimerStarted` in `sig_live` after park): `InboundEvent` + `Label("sig-live")`
  - Event `27` (`TimerStarted` in `upd_live` before park): `InboundUpdate` + `Label("upd-live")`
  - Event `32` (`TimerStarted` in `upd_live` after park): `InboundUpdate` + `Label("upd-live")`
- **Zero markers** were emitted on the `SignalChannel` timer,
  `UpdateResponse.{Accepted, Rejected, Completed}`, the post-handler ungrouped
  main-flow timer, and `WorkflowExecutionCompleted`.
- Exporting the live history JSON with `temporal workflow show --output json`
  and replaying it through `temporal.testing.Replayer.replay_history_json`
  succeeded with zero determinism errors.

## Verification Coverage

- **Worker boundary & capacity-1 eviction replay:**
  [`pkg/temporal.worker/worker_event_groups_tests.blood`](../pkg/temporal.worker/worker_event_groups_tests.blood)
- **Old/current history replay, negative control & `std.Tape` property test:**
  [`pkg/temporal.testing/replayer_event_groups_tests.blood`](../pkg/temporal.testing/replayer_event_groups_tests.blood)
- **Live dev-server capture, field-`304` scan & history replay:**
  [`pkg/temporal.integration/event_groups_tests.blood`](../pkg/temporal.integration/event_groups_tests.blood)
