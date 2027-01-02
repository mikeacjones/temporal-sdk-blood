# Workflow Streams

Workflow Streams let a workflow host an ordered, append-only log of typed items
that external clients, Activities, and other workflows can publish to and
subscribe from using standard Temporal Signals, Updates, and Queries.

## Architecture & Wire Protocol

Blood matches the cross-SDK wire protocol used by Go
`go.temporal.io/sdk/contrib/workflowstreams v0.1.1` and Python
`temporalio.contrib.workflow_streams` (`1.36.1`).

```mermaid
flowchart LR
    Pub["External StreamPublisher / Activity"]
    Sub["StreamSubscription (global cursor)"]
    WF["Workflow (open_stream)"]
    Sig["Signal: __temporal_workflow_stream_publish"]
    Upd["Update: __temporal_workflow_stream_poll"]
    Qry["Query: __temporal_workflow_stream_offset"]
    TermQry["Terminal Query: __temporal_workflow_stream_poll"]

    Pub -- "PublishInput (Base64 protobuf Payload)" --> Sig --> WF
    Sub -- "PollInput (topics, from_offset)" --> Upd --> WF
    Sub -- "offset check" --> Qry --> WF
    Sub -- "drain closed run" --> TermQry --> WF
```

| Handler | Kind | Request | Response |
| --- | --- | --- | --- |
| `__temporal_workflow_stream_publish` | Signal | `PublishInput { items, publisher_id, sequence }` | — |
| `__temporal_workflow_stream_poll` | Update (live) / Query (terminal) | `PollInput { topics, from_offset }` | `PollResult { items, next_offset, more_ready }` |
| `__temporal_workflow_stream_offset` | Query | `()` | `i64` (global end offset) |

Inner item `data` values carry Standard padded Base64 encodings of
`temporal.api.common.v1.Payload` converted strictly through the synchronous
`PayloadConverter` — never through `PayloadCodec` or `ExternalStorageDriver`.
The outer `PublishInput` / `PollInput` / `PollResult` envelopes pass through
the client's `DataConverter` (including any `PayloadCodec`) exactly once,
avoiding double-encoding.

### Snapshot Schema (`WorkflowStreamState`)

Blood's `WorkflowStreamState` snapshot follows Go `workflowstreams@v0.1.1`:

- `log`: retained items with `offset: 0` (global offset is recomputed as
  `base_offset + index`).
- `base_offset`: global offset of `log[0]`.
- `publisher_sequences`: `Map<str, i64>` of last applied sequence per publisher.
- `publisher_last_seen`: `Map<str, f64>` of Unix epoch seconds (sorted keys on
  encode).

> Python `temporalio.contrib.workflow_streams` uses a different snapshot schema
> (`publishers` object with ISO-8601 timestamps) and is not snapshot-compatible
> with Go/Blood Continue-As-New state transfer, although item payloads, Signals,
> Updates, and Queries share the exact same wire format.

## Usage Guides

### Workflow Host

A workflow opens a stream with `open_stream`, publishes typed items via
`StreamTopic<T>`, optionally truncates retained history, and rolls over
cleanly across Continue-As-New:

```rust
let stream = temporal.workflow.open_stream(input.prior)?
let events = temporal.StreamTopic.new<OrderEvent>("orders")

stream.publish(events, OrderEvent { id: "ord-1", amount: 42 })?
stream.truncate(1)?

// Rollover sequence before Continue-As-New:
stream.detach_pollers()
temporal.workflow.wait_condition { => temporal.workflow.all_handlers_finished() }?
let snap = stream.snapshot()? // default 15m publisher dedup TTL
temporal.workflow.continue_as_new(NextInput { prior: .Some(move snap) })?
```

### Direct Client Publisher (`StreamPublisher`)

```rust
let events = temporal.StreamTopic.new<OrderEvent>("orders")
let publisher = temporal.StreamPublisher.new(handle, "order-pub-1")?
publisher.publish(events, OrderEvent { id: "ord-2", amount: 99 })?
publisher.flush(client)?
```

For deadline enforcement against the `10m` retry window, pass a monotonic clock
timestamp via `flush_at(client, now_ns)` / `flush_with_clock(client)`, or use
`temporal.worker.StreamPublisherRunner` with `StreamClock`.

### Activity Publisher (`StreamPublisher.from_activity`)

```rust
let publisher = temporal.StreamPublisher.from_activity(client, "worker-pub")?
publisher.publish(events, OrderEvent { id: "ord-3", amount: 15 })?
publisher.flush(client)?
```

`from_activity` targets the parent workflow with `run_id: ""` (following
Continue-As-New) and scopes `publisher_id` with `:attempt-<attempt>` so a
retried Activity attempt cannot collide with sequences from an earlier attempt.
To preserve identity and sequence across retries, persist and restore a
`StreamPublisherCheckpoint` via `StreamPublisher.from_activity_checkpoint`.

### Background Batching (`StreamPublisherRunner`)

`temporal.worker.StreamPublisherRunner` wraps a `StreamPublisher` behind a
bounded FIFO channel and `Semaphore` without holding a `linear` `Client`:

```rust
let (runner, producer) = temporal.worker.StreamPublisherRunner.new(
    move publisher,
    temporal.worker.StreamBatcherOptions { queue_capacity: 1_024 },
)?
// Producers call producer.publish(events, item)? or try_publish(...)
// Host loop calls runner.run(client)? under temporal.StreamClock
```

### Client Subscriber (`StreamSubscription` & `stream_offset`)

```rust
let events = temporal.StreamTopic.new<OrderEvent>("orders")
let latest = handle.stream_offset(client)?
let sub = temporal.StreamSubscription.new<OrderEvent>(handle, events, 0)

while let .Some(item) = sub.next(client)? {
    // item.offset is the global offset across Continue-As-New runs.
}
```

`StreamSubscription` tracks `delivered_offset` and `server_cursor` separately
so partial consumption or decode failures never skip or duplicate items.

## Batching Tradeoffs

| Setting | Default | Tradeoff |
| --- | --- | --- |
| `batch_interval` | `2s` | Lower values reduce delivery latency at higher Signal rate/history growth. |
| `max_batch_bytes` | `1_572_864` (1.5 MiB) | Keeps Signal payloads comfortably below Temporal's 2 MiB payload limit. |
| `max_batch_items` | `1_000` | Caps items per Signal batch when entries are small. |
| `max_retry_duration` | `10m` | Must remain strictly shorter than the workflow's `15m` publisher dedup TTL. |
| Page byte budget (`STREAM_DEFAULT_MAX_PAGE_BYTES`) | `1_000_000` | Bounds `PollResult` size with guaranteed first-item progress (`more_ready: true`). |

## Limits & Edge Cases

- **Truncation:** `truncate(up_to_offset)` drops retained entries strictly
  before `up_to_offset` without changing the global end offset or publisher dedup
  maps. A nonzero subscriber cursor below `base_offset` fails with
  `TruncatedOffset` (`ClientError.StreamTruncated` in Blood on live Updates;
  against Temporal Server `1.32.2`, terminal Queries on closed runs return
  `QueryFailed` with `failure: None` and the `"truncated before base offset N"`
  message string). Passing `from_offset == 0` rebases cleanly to the current
  `base_offset`.
- **Retry Window vs Dedup TTL:** The default publisher retry window (`10m`) is
  intentionally shorter than the default snapshot dedup TTL (`15m`). If a
  publisher retries past the TTL boundary after eviction, duplicate suppression
  can no longer recognize the retired sequence.
- **Closure Races & Draining:** After `detach_pollers()`, live poll Updates are
  rejected with `StreamDraining`, accepted publish Signals continue appending,
  and read-only Queries remain served from retained state. Always wait for
  `all_handlers_finished()` before calling `snapshot()` and `continue_as_new`.
- **Terminal Reads Across SDKs:**

| SDK | Live Poll | Closed Workflow Terminal Read |
| --- | --- | --- |
| **Blood** | Update `__temporal_workflow_stream_poll` | Query `__temporal_workflow_stream_poll` (same name); falls back to `__temporal_workflow_stream_offset` when talking to Go `v0.1.1`. |
| **Python** (`temporalio.contrib.workflow_streams` 1.36.1) | Update `__temporal_workflow_stream_poll` | Query `__temporal_workflow_stream_poll` returning `PollResult` (supports multi-page `more_ready: true` drain). |
| **Go** (`contrib/workflowstreams@v0.1.1`) | Update `__temporal_workflow_stream_poll` | Does **not** register a terminal poll Query. Blood handles this by calling `__temporal_workflow_stream_offset`: returning `.None` when `final_offset <= server_cursor`, or preserving `QueryFailed` if unread tail items remain. |

## Verification

- **Replay & Property Tests:** `pkg/temporal.testing/replayer_streams_tests.blood`
- **Cross-SDK Wire Conformance:** `pkg/temporal.testing/conformance_streams_tests.blood`
- **Live E2E & Go Interop Peers:** `pkg/temporal.integration/workflow_streams_tests.blood`
- **Go Interop Harness:** `tests/stream_interop/` via `scripts/run-stream-interop.sh`
