# Custom Slot Suppliers

Custom slot suppliers let a Temporal worker govern concurrency for all four slot kinds (`Workflow`, `Activity`, `LocalActivity`, and `Nexus`) using Blood-owned state behind `temporal.SlotSupplierHandler`.

## Modes

`temporal.CustomSlotSupplier` supports two modes:

- **Capacity-only (`use_handler: false`, default):** `pkg/temporal.core` manages an owned permit pool bounded by `max_slots` (with optional `reserve_delay` and `report_available_slots`). Runs on the standard `worker.run()` and `registered.run()` paths with no `SlotSupplierHandler` layer required.
- **Handler-bound (`use_handler: true`, via `.with_handler()`):** delegates `try_reserve`, `mark_used`, `release`, and `available_slots` to your worker-scoped `temporal.SlotSupplierHandler` layer. Because capacity is owned by the handler, `max_slots: 0` is valid.

> Default `worker.run()` and `registered.run()` reject handler-bound suppliers early with `Error.InvalidConfig` and close the worker cleanly. Always start handler-bound workers with `worker.run_with_slot_supplier()` or `registered.run_with_slot_supplier()`.

## Configuring a Worker

```rust
let tuner = temporal.WorkerTuner.composite(
    temporal.SlotSupplier.custom(temporal.CustomSlotSupplier.new("orders-wf", 0).with_handler()),
    temporal.SlotSupplier.custom(temporal.CustomSlotSupplier.new("orders-act", 0).with_handler()),
    temporal.SlotSupplier.custom(temporal.CustomSlotSupplier.new("orders-la", 0).with_handler()),
    temporal.SlotSupplier.custom(temporal.CustomSlotSupplier.new("orders-nx", 0).with_handler()),
)

let options = temporal.WorkerOptions.new("orders-tq")
    .with_tuner(move tuner)
    .register_workflow(OrderWorkflow.registration())
    .register_activities(OrderActivities.registration())
    .register_nexus_service(OrderNexus.registration())

let worker = temporal.worker.Worker.from_options(client, move options)?
provide { MySlotSupplier } {
    worker.run_with_slot_supplier(temporal.worker.SlotServiceOptions {
        prefetch_limit: 0,
        backoff: temporal.SlotReserveBackoff {
            initial: std.time.millis(10),
            maximum: std.time.millis(250),
        },
    })?
}
```

## Runtime Lifecycle and Shutdown Ordering

```mermaid
flowchart LR
    A["Outer scope starts slot_task"] --> B["slot_ready_ch signals reader active"]
    B --> C["Inner scope starts pollers and watcher"]
    C --> D["Shutdown initiated and pollers drain"]
    D --> E["Core.finalize_worker_shutdown"]
    E --> F["C shim drains RELEASE / CANCEL / MARK_USED"]
    F --> G["PollShutdown exits slot_task"]
    G --> H["release_worker_slot_handle frees Core worker"]
```

1. **Startup:** `slot_task` acquires a separate `Core.share_worker_slot_handle(core_worker)` reference (ignored by `finalize_worker_shutdown`'s drain wait, honored by final native teardown) and signals readiness before any task poller starts.
2. **Event loop:** A dedicated reader fork forwards events from `Core.next_slot_request` onto an unbounded channel. The service parks in `Channel.recv` with zero busy-spin when idle, wakes immediately on `Release` / `CancelReserve` / `PollShutdown`, and uses `Channel.recv_timeout` with bounded exponential `SlotReserveBackoff` when pending waiters exist so zero-capacity policies wake on external refill without requiring a `Release` event.
3. **FIFO and permit conservation:** All routes are keyed by `(supplier_name, slot_kind)` and validated through `temporal.SlotPolicyModel`. Zero and duplicate live permits are rejected before replying to Core, and unused permits refunded on `Cancelled`, `PollShutdown`, or fatal reply errors are released with `slot_info: .None`.
4. **Shutdown drain:** After the inner poller scope exits, `Core.finalize_worker_shutdown` runs while `slot_task` is still alive. In `slot_events.c`, once `queue->shutdown` is set, queued `RESERVE` nodes are discarded while all remaining `RELEASE`, `CANCEL`, and `MARK_USED` nodes are delivered before returning `PollShutdown`. Once `slot_task` finishes draining, its `defer release_worker_slot_handle` releases the final worker reference.
5. **Fatal errors:** If a slot reply or poll fails with a fatal `CoreError`, `slot_task` reports it via `report_fatal_poller_error` and triggers worker shutdown immediately before joining the reader fork, preventing deadlocks and surfacing the error from `run_with_slot_supplier()`.

## Testing Notes

- Use `temporal.MemorySlotSupplier.new_routed()` for deterministic unit and `std.Tape` property tests.
- Keep `prefetch_limit` at `0` unless you explicitly want cached per-context permits (all remaining prefetched permits are refunded with `slot_info: .None` on exit).
- Remember that `pkg/temporal.core` holds raw Core handles only until all four registry refcounts (`external_refs`, `internal_refs`, `slot_refs`, and `slot_handle_refs`) reach zero.
