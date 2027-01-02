# Eager Workflow Start

Eager Workflow Start lets `temporal.Client.start_workflow` receive the first
Workflow Task directly in `StartWorkflowExecutionResponse` instead of waiting
for a separate `PollWorkflowTaskQueue` round trip.

`temporal-sdk-blood` delegates slot reservation and eager task dispatch to the
shared `temporalio/sdk-core` connection (`Arc<ClientWorkerSet>`). Blood does
**not** duplicate reservation or dispatch logic on top of Core.

## Requirements

- **Temporal Server 1.29+** with dynamic config
  `system.enableEagerWorkflowStart=true`.
- **Same `Client` connection:** The worker created with
  `temporal.worker.Worker.from_options` and the caller invoking
  `Client.start_workflow` must share the same underlying `Client`
  (`client.share()` is safe; two separately connected `Client`s are not).
- **Matching namespace and task queue:** The worker must be registered for the
  same `namespace_name` and `task_queue` with workflow polling enabled
  (`enable_workflows: true`).
- **Available Workflow Task slot:** At least one WFT slot permit must be free
  when the start request is prepared.

## Architecture

```mermaid
flowchart TD
    Caller["Caller: start_workflow(..., with_eager_execution(true))"]
    Client["Client + Worker (shared ClientWorkerSet)"]
    Reserve{"Free WFT slot on matching worker?"}
    Clear["Clear request field 17"]
    Send["Send StartWorkflowExecution RPC"]
    Server{"Server returns field 2 (eager_workflow_task)?"}
    Dispatch["Core calls slot.schedule_wft(task)"]
    Ordinary["Ordinary PollWorkflowTaskQueue delivery"]
    Run["Worker runs InitializeWorkflow (attempt 1)"]

    Caller --> Client --> Reserve
    Reserve -- "No" --> Clear --> Send
    Reserve -- "Yes (holds permit)" --> Send
    Send --> Server
    Server -- "Yes" --> Dispatch --> Run
    Server -- "No (release permit)" --> Ordinary --> Run
```

## Usage

```blood
let worker = temporal.worker.Worker.from_options(
    client,
    temporal.WorkerOptions.new("orders")
        .register_workflow(order_workflow.registration()),
)?

let handle = client.start_workflow(
    order_workflow.target(),
    order_input,
    temporal.StartWorkflowOptions.new("order-123", "orders")
        .with_eager_execution(true)
        .with_task_timeout(std.time.seconds(120)),
)?

let result = handle.result(client)?
```

When the caller and worker run on concurrent tasks, share the existing
connection via `client.share()` (or `std.sync.Mutex` wrapping a shared client
handle) rather than calling `Client.connect` a second time.

## Fallback Semantics

Eager start is a best-effort latency optimization. Any miss or fault falls back
to ordinary `PollWorkflowTaskQueue` delivery without starting the workflow
twice:

| Condition | Wire Request Field 17 | Wire Response Field 2 | Result |
| --- | --- | --- | --- |
| Shared client, matching worker, free slot, server enabled | `true` | Present | Dispatched directly via `slot.schedule_wft` (bypasses ordinary poll) |
| `request_eager_execution: false` | Omitted | Absent | Ordinary poll delivery |
| No worker on task queue | Cleared | Absent | Ordinary poll delivery |
| Distinct client connection | Cleared | Absent | Ordinary poll delivery |
| Wrong task queue | Cleared | Absent | Ordinary poll delivery |
| Wrong namespace (`Client.for_namespace`) | Cleared | Absent | Ordinary poll delivery |
| Workflow polling disabled (activity-only worker) | Cleared | Absent | Ordinary poll delivery |
| Saturated WFT slot (`max_outstanding_workflow_tasks` full) | Cleared | Absent | Ordinary poll delivery; subsequent eager starts recover once permit is released |
| Server disables eager start (`system.enableEagerWorkflowStart=false`) | `true` | Absent | Core releases permit; ordinary poll completes the same run |
| RPC error / cancellation after reservation | `true` | Absent | Core releases permit and propagates error |
| Worker shutdown racing with `schedule_wft` | `true` | Present | Core releases permit and does not start twice; server retries the WFT after `workflow_task_timeout` |

Never issue a second `start_workflow` call when eager dispatch fails or times
out. Temporal Server already created the run and will deliver the initial
Workflow Task through normal polling after `workflow_task_timeout`.

## Version-Routing Caveat

Because eager start dispatches directly to the local worker sharing the
caller's `Client`, it can bypass Current/Ramping Worker Deployment routing
unless matching deployment options are supplied. Leave
`with_eager_execution(false)` (the default) when relying strictly on
server-side Worker Deployment routing across separate builds.

On Temporal Server 1.32.2, `GetSystemInfo.capabilities.eager_workflow_start`
may still report `true` even when `system.enableEagerWorkflowStart=false` is
set via dynamic config; in that configuration the server simply omits response
field 2 and ordinary polling completes the run.

## Verification Coverage

- **Native `sdk-core` live matrix & fallbacks:**
  [`pkg/temporal.core/live/eager_connection_tests.blood`](../pkg/temporal.core/live/eager_connection_tests.blood)
  — verifies shared/distinct/replaced/shutdown clients, no worker, wrong
  namespace, activity-only worker, saturated single-slot recovery, and
  server-disabled fallback while decoding nested `PollWorkflowTaskQueueResponse`
  task token, `WorkflowExecution`, and `attempt == 1`.
- **Hermetic controlled fixture & `std.Tape` property test:**
  [`pkg/temporal.integration/eager_fixture_tests.blood`](../pkg/temporal.integration/eager_fixture_tests.blood)
  — exercises blocking `Channel.recv()` eager delivery with ordinary polls
  held, misses, saturation, omitted response tasks, RPC errors, cancellations,
  and shutdown `schedule_wft` rejection with zero leaked permits and
  `start_counts_by_run == 1`.
- **Public `Worker.from_options` live proof & history replay:**
  [`pkg/temporal.integration/eager_start_tests.blood`](../pkg/temporal.integration/eager_start_tests.blood)
  — places an event-driven Node HTTP/2 gRPC gate proxy between `sdk-core` and
  `temporal server start-dev` to hold `PollWorkflowTaskQueue`, proves eager
  completion while ordinary polls remain held, checks `fetch_history`, and
  replays history with `temporal.testing.Replayer`.
- **Background trace:**
  [`docs/research/eager-start.md`](research/eager-start.md).
