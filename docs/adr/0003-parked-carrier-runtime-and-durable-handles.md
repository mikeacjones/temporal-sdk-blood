# ADR 0003: Parked Carrier Runtime and Single-Turn Durable Handles

- **Status:** Accepted
- **Date:** 2026-12-16
- **Deciders:** `temporal-sdk-blood` maintainers

## Context

Temporal's `sdk-core` drives each workflow execution through discrete `WorkflowActivation` turns and expects a `WorkflowActivationCompletion` containing the deterministic list of `WorkflowCommand`s emitted during that turn.

Replaying from the top of a workflow on every activation via `fail Suspend` is unsound in Blood because `fail` unwinds `defer` and `errdefer` blocks prematurely. Conversely, exposing raw OS threads or unbounded `PoolTasks` `fork`/`race` inside user workflows breaks replay determinism.

## Decision

1. **Parked Sticky Carrier Thread per Cached Run:**
   - Each cached workflow execution runs on one parked `PoolTasks` carrier thread communicating with the activation driver over bounded `Channel` handoffs.
   - The worker automatically clamps `max_cached_workflows` below `carrier_limit()` to prevent carrier starvation and enforces a per-activation deadlock guard (`[TMPRL1101]`).
2. **Single-Turn Deterministic Durable Handles:**
   - All durable operations return opaque handles with private sequence numbers (no forgeable `pub seq` and no C-style `await_*`/`cancel_*`/`poll_*` public free functions):
     - `TimerHandle.{wait, cancel, is_ready}`
     - `ActivityHandle<T>.{result, cancel, is_ready}`
     - `LocalActivityHandle<T>.{result, cancel, is_ready}`
     - `ChildWorkflowHandle<T>.{execution, result, signal, cancel, is_ready}`
     - `NexusOperationHandle<T>.{operation_token, result, cancel, is_ready}`
   - Combinators and synchronization primitives run deterministically on the single workflow carrier:
     - `join2` / `join_all`
     - Biased top-to-bottom, non-auto-cancelling `select2` / `select_any`
     - `wait_condition` / `wait_condition_timeout`
     - Workflow-local `Lock`, `Semaphore`, `Queue`, `SignalChannel`
     - `with_cancel_scope` / `with_detached_cancellation`
     - Typed `SearchAttributeKey<T>` / `SearchAttributeUpdate` / `MemoUpdate`
3. **Eviction vs. Durable Cancellation Separation:**
   - `RemoveFromCache` evicts a parked carrier without triggering user `Failure.Canceled` handlers or `with_detached_cancellation` cleanup blocks.
   - Durable `CancelWorkflow` delivers `Failure.Canceled` so workflows can run Saga compensation inside `with_detached_cancellation`.

## Consequences

- `defer` and `errdefer` behave strictly according to Blood's lexical semantics; cleanup never misfires on suspension or cache eviction.
- Same-turn activation ordering and `select` tie-breaking are 100% deterministic across VM, native `--release`, and cross-SDK replay.
