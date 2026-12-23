# ADR 0002: Unified Stateful Workflows and Compile-Time Read-Only Views

- **Status:** Accepted
- **Date:** 2026-12-16
- **Deciders:** `temporal-sdk-blood` maintainers

## Context

Temporal workflows come in two natural shapes:
- Stateless/procedural functions (input -> durable steps -> output).
- Stateful entities holding in-memory state across signals, queries, and validated updates.

In Temporal, queries and update validators must be strictly read-only: they must not mutate workflow state or issue workflow commands (timers, activities, child workflows, cancellation, search attribute upserts). Most SDKs enforce this only at runtime. Blood's effect system (`needs { ... }`) allows us to enforce read-only semantics at **compile time** as well.

## Decision

1. **One Unified `@derive(temporal.Workflow)` Macro:**
   - Supports both standalone `pub fn` workflows and stateful `pub service` workflows (`@temporal.Init`, `run`, `@temporal.Signal`, `@temporal.Query`, `@temporal.Update` with optional `validator`, plus `dynamic: true` handlers and `description` metadata).
2. **Minimal Effect Surface for Mutating Handlers:**
   - `run`, `@Signal`, and `@Update` handlers declare **only** `needs { temporal.workflow.Workflow }`.
   - Host I/O capabilities (`Fs`, `Net`, `Clock`, `Random`, `Env`, `Process`) are excluded from `pkg/temporal` (`caps: []`) and absent from `Workflow`, making accidental non-determinism a compile-time error.
3. **Compile-Time Read-Only `temporal.workflow.View`:**
   - `@Query` handlers and `@Update` validators declare at most `needs { temporal.workflow.View }`, which exposes only pure read-only accessors (`info()`, `now()`, `is_canceled()`, `all_handlers_finished()`).
   - `@derive(temporal.Workflow)` rejects `mut` state parameters and `State<S>` mutable borrows on `@Query` and validator methods at compile time.
   - Runtime `in_read_only_callback` guards in the workflow engine provide defense-in-depth (including rejecting `cancel_scope` and `cancel_nexus_operation` inside read-only callbacks).
4. **Built-In Introspection Queries:**
   - The engine registers non-shadowable `"__stack_trace"`, `"__enhanced_stack_trace"`, and `"__temporal_workflow_metadata"` queries even when `@Query(dynamic: true)` is active.

## Consequences

- Read-only violations in queries and update validators fail during `blood check`, before a workflow is ever deployed.
- Workflow authors write ordinary Blood functions and services without ambient global state or runtime sandbox surprises.
