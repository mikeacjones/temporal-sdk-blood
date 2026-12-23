# ADR 0004: Selective Linearity, Pure Value Handles, and Effect Bundles

- **Status:** Accepted
- **Date:** 2026-12-16
- **Deciders:** `temporal-sdk-blood` maintainers

## Context

Blood supports `linear` types that must be explicitly consumed before scope exit, as well as `service` effect layers composed via `provide { ... }`. Overusing `linear` on lightweight RPC handles creates ergonomic friction (especially when handles are returned across functions or held alongside `defer Client.close(move client)?`), while underusing it on OS/FFI handles risks resource leaks.

## Decision

1. **Selective Linearity:**
   - Mark **only** true OS/FFI lifecycle owners as `linear`:
     - `temporal.Client`
     - `temporal.worker.Worker`
     - `temporal.core.RuntimeHandle`, `ClientHandle`, `WorkerHandle`, `OtelTracer`, `EphemeralServerHandle`
     - `temporal.codec_server.CodecServer`
   - Keep all RPC and reference handles as pure, non-linear, droppable value structs containing IDs, namespace, and metadata only (no borrowed `Shared`/`view` back to `Client`):
     - `WorkflowHandle`, `TypedWorkflowHandle<Resp>`, `UpdateHandle`, `ScheduleHandle`, `AsyncActivityHandle`, `StandaloneActivityHandle`, `StandaloneNexusHandle<Resp>`.
   - RPC methods on value handles take `client: Client` explicitly (`handle.result(client)?`, `handle.signal(client, ...)?`, `handle.describe(client)?`).
2. **Effect Bundles and Default Layers:**
   - `pkg/temporal` provides `DataServices`, `ClientEffects`, and `WorkerEffects` bundles along with default data layers (`PayloadConverter.Default`, `PayloadCodec.Identity`, `FailureConverter.Default`).
   - `temporal.Core` has **no** default layer so host FFI is never silently linked into pure-Blood tests.
   - `pkg/temporal.core` exports `temporal.core.Runtime`, bundling `DataServices`, the C/Rust `sdk-core` bridge, and default scoped activity/Nexus contexts.
   - `Worker.run()` automatically owns default activity/Nexus dispatch fallback and per-job `ActivityContext`/`NexusContext` scoping so user `main()` functions only provide `temporal.core.Runtime` and their own activity/Nexus `.Dispatch` layers.

## Consequences

- OS/FFI resources cannot leak, while workflow/update/schedule handles can be freely stored, cloned, passed around, and dropped without borrow-checker conflicts.
- Pure-Blood tests swap in `temporal.testing.TestServices` without linking native libraries or touching the network.
