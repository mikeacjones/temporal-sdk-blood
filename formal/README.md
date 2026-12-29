# Formal Verification & Concurrency Model Suite

This directory holds TLA+ specifications (`formal/tla/*.tla` + `*.cfg`) paired with executable Blood `pkg/verify` finite-state model checks, `verify.Sut` conformance proofs, `verify.breaks` mutation gates, and `@tag("property")` `std.Tape` shrinking tests.

## Architecture & Coverage

```mermaid
flowchart LR
    TLA["TLA+ Specifications\nformal/tla/*.tla"]
    V1["LiveRegistry + C-Shim\npkg/temporal/core_registry_verify_tests.blood\npkg/temporal.core/live/registry_verify_tests.blood"]
    V2["Eviction vs Durable Cancel\npkg/temporal/runtime/eviction_cancel_verify_tests.blood"]
    V3["Worker Shutdown & Cancel Races\npkg/temporal.worker/worker_shutdown_verify_tests.blood"]

    TLA -->|"Refcount & FFI Drop Safety"| V1
    TLA -->|"RemoveFromCache vs Detached Cleanup"| V2
    TLA -->|"Shutdown, Grace Period & Activity Cancel"| V3

    classDef spec fill:#1e1b4b,stroke:#818cf8,color:#f8fafc,stroke-width:2px
    classDef model fill:#064e3b,stroke:#34d399,color:#ecfdf5,stroke-width:2px

    class TLA spec
    class V1,V2,V3 model
```

| Model | TLA+ Spec | Executable Blood `pkg/verify` + `@tag("property")` Tests | Key Invariants Proved |
|---|---|---|---|
| **1. `LiveRegistry` & C-Shim Refcount Conservation** | [LiveRegistryAndCShim.tla](tla/LiveRegistryAndCShim.tla) ([.cfg](tla/LiveRegistryAndCShim.cfg)) | [core_registry_verify_tests.blood](../pkg/temporal/core_registry_verify_tests.blood) (Tier 1 pure Blood), [registry_verify_tests.blood](../pkg/temporal.core/live/registry_verify_tests.blood) (Tier 2 `core-ffi` `verify.Sut` conformance), & [registry_linearizability_tests.blood](../pkg/temporal.core/live/registry_linearizability_tests.blood) (Tier 2 `core-ffi` concurrent `verify.Spec.linearizable` histories + negative controls) | `external_refs`/`internal_refs` conservation; early parent `RuntimeHandle` close while child `ClientHandle`/`WorkerHandle`/`EphemeralServerHandle` or in-flight ops exist; concurrent `replace_client` (commit & rollback) + `finalize_worker_shutdown` linearizability; C-shim atomic refcount, callback channel abandonment drain, zero double-free, zero use-after-free, and detached `pthread` offload for final Tokio runtime drop. |
| **2. Workflow Sticky-Cache Eviction vs Durable Cancellation** | [WorkflowEvictionCancellation.tla](tla/WorkflowEvictionCancellation.tla) ([.cfg](tla/WorkflowEvictionCancellation.cfg)) | [eviction_cancel_verify_tests.blood](../pkg/temporal/runtime/eviction_cancel_verify_tests.blood) (Tier 1 pure Blood, including `verify.Sut` conformance against real `temporal.workflow.Engine`) | `RemoveFromCache` ALWAYS emits 0 commands and NEVER triggers durable `with_detached_cancellation` cleanup; `CancelWorkflow` marks root scope `0` canceled while detached scopes can still schedule & await durable cleanup; no commands after terminal/evicted state; Tarjan SCC liveness for clean carrier termination. |
| **3. Worker Shutdown & Cancellation Races** | [WorkerShutdownRaces.tla](tla/WorkerShutdownRaces.tla) ([.cfg](tla/WorkerShutdownRaces.cfg), [NoGrace.cfg](tla/WorkerShutdownRacesNoGrace.cfg)) | [worker_shutdown_verify_tests.blood](../pkg/temporal.worker/worker_shutdown_verify_tests.blood) (Tier 1 pure Blood + `Core.Memory` concurrency stress) & [worker_shutdown_linearizability_tests.blood](../pkg/temporal.worker/worker_shutdown_linearizability_tests.blood) (concurrent `verify.Spec.linearizable` shutdown/observer/drain histories + negative controls) | `ShutdownHandle.shutdown()` racing with late-arriving `ActivityTask.Start`; `graceful_shutdown_period_ms == 0` (`HasGracePeriod = FALSE`) immediate cancel vs `> 0` (`HasGracePeriod = TRUE`) grace period; server `ActivityTask.Cancel` racing with `GraceExpired` (idempotent cancellation, zero double-completion); `finalize_worker_shutdown` never runs until pollers end AND all active tasks finish; linearizable concurrent `ShutdownHandle` + `Worker.run_with_handler` drain; zero leaked worker/client handles. |

## Running Verification

### Blood `pkg/verify` & `@tag("property")` (runs in CI)

```sh
# Type, ownership, capability, and lexicon checks
blood check --all-errors
blood lint

# Run all 3 formal model-check suites (pure Blood, zero FFI)
blood test pkg/temporal -k "core_registry_verify" --fail-fast
blood test pkg/temporal -k "eviction_cancel" --fail-fast
blood test pkg/temporal.worker -k "worker_shutdown" --fail-fast

# Fuzz all @tag("property") state-machine tests (50 shrinking candidates)
blood test --tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fuzz 50

# Tier 2: direct LiveRegistry verify.Sut conformance & linearizability (requires scripts/build-core.sh)
blood test pkg/temporal.core -k "registry_verify" --fail-fast
blood test pkg/temporal.core --engine native -k "registry_linearizability" --tag core-ffi --fail-fast
blood test pkg/temporal.worker --engine native -k "worker_shutdown_linearizability" --fail-fast
```

### TLA+ Model Checking with TLC (runs in CI via `.github/workflows/formal.yml`)

Run all four deterministic TLC configurations (`LiveRegistryAndCShim`, `WorkflowEvictionCancellation`, `WorkerShutdownRaces` with `HasGracePeriod = TRUE`, and `WorkerShutdownRacesNoGrace` with `HasGracePeriod = FALSE`) using the SHA-256-pinned TLA+ v1.7.4 runner (requires Java 21+):

```sh
bash scripts/run-formal.sh
# Or through the unified harness runner:
bash scripts/run-all-harnesses.sh --formal
```

`scripts/run-formal.sh` downloads `tla2tools.jar` (v1.7.4) into `${HOME}/.cache/tlaplus/v1.7.4`, verifies its SHA-256 digest, runs TLC with `-workers 1 -seed 1 -fp 0` using isolated temporary metadata directories, and leaves the checkout clean.
