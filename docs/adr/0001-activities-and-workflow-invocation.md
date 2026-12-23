# ADR 0001: Activity Definitions, Workflow Registration, and Typed Invocation

- **Status:** Accepted
- **Date:** 2026-12-16
- **Deciders:** `temporal-sdk-blood` maintainers

## Context

Temporal SDKs must let authors define activities and workflows once, register them on a worker, and invoke them with compile-time type safety for input/output types without requiring manual string names, boilerplate proxy wrappers, or duplicate registration tables.

In Blood `0.0.28`, `@derive(...)` macros can inspect `pub service` and `pub fn` items and generate typed references, dispatch layers, and structural payload codecs directly at compile time.

## Decision

1. **Service-Grouped Activities (`@derive(temporal.Activities)`):**
   - Define cohesive activity groups on a `caps: []` `pub service` named as a domain noun (e.g., `pub service Billing`; names ending in `"Activities"` are rejected at compile time to avoid stuttering).
   - The derive generates:
     - `{T}.Activities` struct holding typed `ActivityRef<Req, Resp>` fields for every method.
     - `pub const {T}Activities: {T}.Activities` for direct call-site access (`BillingActivities.charge`).
     - Self-stacking `{T}.Dispatch` (`ActivityDispatch` layer) that routes matching activity types to the service implementation and forwards unmatched names down the `provide` stack.
2. **Standalone Function Activities (`@derive(temporal.Activity)`):**
   - Annotate a standalone `pub fn greet(input: GreetInput) -> GreetOutput fails { temporal.Failure }` with `@derive(temporal.Activity)`.
   - The derive generates `{T}.target()` (a typed `ActivityTarget` carrying structural encode/decode helpers), `{T}_activity` (`ActivityRef`), and self-stacking `{T}.Dispatch`.
3. **One Canonical Invocation API:**
   - Workflows invoke activities through `temporal.workflow.execute_activity(target, input, options)` and `temporal.workflow.start_activity(target, input, options) -> ActivityHandle<Resp>` (plus `execute_local_activity` / `start_local_activity`).
   - `ActivityTarget` accepts derived `.target()` / `{T}Activities.method` refs as the primary Blood-to-Blood path, while keeping raw `str` and manual `ActivityRef` strictly as polyglot escape hatches.
   - Zero `{T}.Temporal` proxy layers and zero `.defs()`/`.refs()` boilerplate.
4. **Unified Workflow Registration (`WorkflowRegistry`):**
   - `@derive(temporal.Workflow)` on either a standalone `pub fn` or a stateful `pub service` emits `{T}.registration()`, `{T}.target()`, and `{T}.run`.
   - Workers register workflows via `temporal.WorkflowRegistry.of([say_hello.registration(), Order.registration()])` or `.register(wf.registration())`, with `.register_dynamic(...)` for dynamic fallback workflows.

## Consequences

- Defining, registering, and invoking Blood-to-Blood workflows and activities requires zero manual string typing or proxy boilerplate.
- Multiple activity services compose cleanly by stacking `{Service}.Dispatch` layers inside a `provide` block (`provide { Billing.Dispatch, Shipping.Dispatch }`).
- Polyglot cross-language invocation remains first-class through `ActivityTarget` / `WorkflowTarget` escape hatches.
