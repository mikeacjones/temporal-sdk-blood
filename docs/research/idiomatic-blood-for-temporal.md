# Idiomatic Blood (`0.0.25`) for `temporal-sdk-blood`: Primary-Source Language Research & SDK Design Guide

> **Scope & Primary Sources:** Every language rule, signature, limitation, and compiler diagnostic in this document was verified directly against **Blood `0.0.25` (`#39b35b9a`, store vintage `#e480e909`)** via `blood guide <topic>`, `blood map --sig`, `blood show`, and live `blood check` / `blood run` experiments in the Linux Blood toolchain container, cross-checked against official Blood documentation ([`anomalyco/blood`](https://github.com/anomalyco/blood), [`blood-lang.org`](https://blood-lang.org)) and the existing `temporal-sdk-blood` workspace.
>
> **Purpose:** Establish ground truth on what truly idiomatic Blood looks like, where Blood supercharges Temporal versus where Blood `0.0.25` imposes hard constraints, and present concrete, decision-ready design forks (especially around **workflow suspension/replay**, **activity declaration/invocation**, and **Client/Worker ergonomics**) before locking choices into ADRs and contributor guidelines.

---

## 1. What Truly Idiomatic Blood Looks Like (Primary-Source Ground Truth)

### 1.1 Effect System: `service`, `layer`, `provide`, `bundle`, `needs`, `fails`, and `caps: []`

Blood models side effects, host capabilities, and open polymorphism through **statically resolved `service` declarations** and **`layer` implementations** wired with `provide` (`blood guide effects`, `blood guide packages`, `std/sys/host.blood`).

- **Function signature order:** Return type always precedes `needs` and `fails`:
  ```blood
  pub fn charge_order(id: str) -> Receipt
      needs { std.sys.Net, std.Log }
      fails { BillingError, std.sys.IoError }
  ```
- **Services are open interfaces; layers carry `needs`:**
  - A `service` declares operations **without** `needs` on individual ops. Trying to write `fn op(...) needs { S }` inside a `service` is rejected at load time (`not_built_yet: service operation cannot declare needs: remove it here and write it on the layer`).
  - A `layer` implements a `service` and declares whatever `needs { ... }` it depends on, plus optional `view`/`move` constructor parameters (`mut` parameters are rejected with `layer_captures_borrow`), `let` setup bindings, `fails`, and `defer`/`errdefer` teardown (`blood guide effects`).
- **`shareable service` for concurrency:** Services used across `fork` / `par_map` worker threads must be `shareable` and backed by thread-safe state (`std.sync.Mutex`, `std.sync.Atomic`, `std.sync.Shared`). Examples in stdlib: `pub shareable service std.Log default std.Log.Null` (`std/log.blood`), `pub shareable service std.sys.Clock default std.sys.Clock.Live` (`std/sys.blood`), `pub shareable service std.sys.Random default std.sys.Random.Live` (`std/rand.blood`).
- **Default layers (`service S default L`):**
  - If `main()` declares `needs { S }`, Blood automatically supplies `L` at the binary entry point (`L` must be infallible, parameterless, with no `let`/`defer`).
  - **Important compiler rule (verified live):** A function or `test` that omits `needs { S }` *cannot* call `S` implicitly via its `default` — it gets `service_wiring` unless it either declares `needs { S }` (in `main`) or wraps the call in `provide { L } { ... }` (`blood guide effects`).
- **Wrapping layers stack left-to-right:**
  - A layer `layer S.Wrap: S needs { S }` wraps the underlying provider of `S`. In `provide { S.Base, S.Wrap1, S.Wrap2 } { ... }`, `S.Wrap2` sits closest to the body and delegates to `S.Wrap1`, which delegates to `S.Base` (`blood guide effects`).
- **`provide` binds layer dependencies *lexically*, NOT dynamically (verified live):**
  - If `layer AppWorkflows: Registry needs { Workflow }` is constructed inside `provide { Workflow.A, AppWorkflows }`, then an inner `provide { Workflow.B } { Registry.dispatch(...) }` **still executes `AppWorkflows` against `Workflow.A`**, not `Workflow.B`!
  - *Implication for Temporal Workers:* A Worker cannot dynamically re-scope `Workflow` around an already-provided `Registry` layer via nested `provide`; instead, `Workflow` must either read a shared per-run/per-activation slot (`Shared<Mutex<...>>` / thread-context) provided alongside `Registry`, or be provided at the site where the workflow runs.
- **`bundle` works in BOTH `provide { ... }` AND `needs { ... }` (verified live):**
  - `pub bundle ClientEffects = { Core, PayloadConverter, PayloadCodec, FailureConverter, std.Log }` can appear directly in `fn f() needs { ClientEffects }`, while `pub bundle DataServices = { PayloadConverter.Default, ... }` appears in `provide { DataServices }` (`blood guide effects`).
- **Capability-sealed packages (`caps: []`):**
  - `package.blood` restricts host capabilities to a subset of `[.Fs, .Net, .Process, .Env, .Stdio, .Tty, .Clock, .Random, .Db, .Scheduler]`, or `caps: []` for zero host authority (`blood guide packages`).
  - `caps` bounds what a package may `provide`, what its `main`s may `need`, and what it may grant to dependencies (`Dep { caps: [...] }`). Note: `caps: []` still permits a pure function to locally `provide` pure non-host layers (verified live: a `caps: []` workflow function with `needs { Workflow }` can locally execute `provide { Billing.Temporal(opts) } { Billing.charge(req)? }`).
- **Typed `fails { ... }` rows, `?`, `??`, `try/catch`:**
  - Every `fail E` must be listed in `fails { ... }` (else `unhandled_failure`). `fail .Bad { code: 42 }` infers the unique error type.
  - `?` propagates into `fails { E }` or matching `Result<T, E>`; `??` supplies a default; `try expr` converts a single failure type into `Result<T, E>`; `try { ... } catch { ... }` must be exhaustive or pass remaining errors on with `_ => ?` (`SilentCatch` / `EmptyCatchSwallow` lints flag swallowing).
  - `catch` guards must be pure and read-only (`invalid_pattern_guard`).

### 1.2 Ownership, Zero-RC Buffers, Views, `linear` Types, and `defer` / `errdefer`

Blood enforces compile-time memory safety with **no garbage collector, no hidden reference counting, and no lifetime annotations (`'a`)** (`blood guide ownership`, [`anomalyco/blood`](https://github.com/anomalyco/blood)).

- **Origin-inferred views:** Parameters default to read-only borrows (`x: T`). Mutations (`mut x: T`) and ownership transfers (`move x: T`) are written at **both** declaration and call sites (dot-method receivers infer `mut`). `let` bindings are mutable by default (no `let mut`).
- **Zero-RC layout:** On 64-bit targets, `Vec<T>` (`buf<T>`) and `str` are 24 bytes (`str` stores `<= 23` bytes inline). Explicit atomic refcounting exists only in `std.sync.Shared<T>`, `Channel<T>`/`Sink<T>`, and `std.sys.Waker` (`blood guide ownership`).
- **Three value disciplines:**
  1. `@derive(Copy)` — bitwise copyable (`u64`, `Duration`, `Timestamp`, `RetryPolicy` if all fields `Copy`).
  2. **Affine (default)** — uniquely owned, dropped automatically on scope exit, explicitly copied with `.clone()` (built-in; never `@derive(Clone)`).
  3. **`linear`** — MUST be consumed exactly once along every control-flow path (`linear_not_consumed`), including error unwinding (`std.os.Fd`, `std.tasks.Task<T, E>`, `std.sync.Channel<T>`, `std.sync.Mutex<T>`, `std.sync.Shared<T>`, and `temporal`'s `Client`, `WorkflowRun`, `UpdateHandle`, `RuntimeHandle`, `WorkerHandle`). Generic parameters default to `T: Discard`; accepting linear values requires `T: ?Discard`.
- **`defer` and `errdefer`:**
  - `defer action` runs in LIFO order on fallthrough, `return`, `?`, `fail`, `break`, and `continue` (traps skip defers).
  - `errdefer action` runs **only** on `fail` / `?` propagation and cannot itself fail (`blood guide effects`).
  - `defer close(move h)?` propagates cleanup errors on normal exit while preserving the original error during failure unwinding.
- **Clone ladder (`blood guide ownership`, `blood guide traps`):**
  1. Borrow (`view T`, `get_view`, `keys_view`, `view_of`, `s[a..b]` as `view str`).
  2. `move` into a single-caller sink (`Vec.push`, `Map.insert`, `std.mem.take`/`replace`).
  3. `.to_owned()` / `.to_vec()` to promote a view; `.clone()` only when duplicating an owner.

### 1.3 Concurrency & Time in Blood's Stdlib (`std.tasks`, `std.sync`, `std.time`)

Inspecting `std/tasks.blood`, `std/sync/*.blood`, and `std/time.blood` directly reveals critical behavioral differences between Blood's BIR VM and native compiled targets:

| Primitive / Layer | Exact Signature / Source | BIR VM (`blood test --engine vm`) | Native (`blood build` / `--release`) | WebAssembly (`wasm32`) |
|---|---|---|---|---|
| `std.tasks.Tasks` | `pub service Tasks` (`std/tasks.blood`) | Built-in keyword lowering for `scope`, `fork`, `all`, `race`, `race_ok`, `with_timeout` | Same keyword lowering | Single-threaded (`width() == 1`) |
| `std.tasks.Tasks.Deterministic` | `pub layer Tasks.Deterministic: Tasks` (`std/tasks.blood:5`) | **Cooperative fibers** (`vm_fibers.blood`); `fiber_spawn`/`fiber_yield`/`fiber_sleep` interleave deterministically in virtual time | **Runs inline synchronously!** `fiber_spawn(job)` literally executes `job(); 0u64`; `fiber_yield()` is `{}` (`std/tasks.blood`) | Runs inline |
| `std.tasks.SimClock` | `pub layer SimClock: std.sys.Clock` (`std/tasks.blood:4`) | Virtual clock advances with `fiber_sleep` | Stays at `0` and skips sleeps (`blood guide concurrency`) | `0` |
| `std.tasks.PoolTasks` | `pub layer PoolTasks: Tasks` (`std/tasks.blood:18`) | Falls back to VM fibers when `fibers_active()` | **OS thread work-stealing pool**: `width()` = CPU count (or `BLOOD_THREADS`), **`carrier_limit()` = ~254 (1–16 CPUs) / 510 (32 CPUs) / max 4096**, **8 MiB stack per carrier**; blocking on `Channel`/`Mutex`/`WaitFlag` lends runnable token | Inline, no OS threads |
| `std.tasks.sleep` | `fn sleep(d: Duration) needs { Tasks } fails { Cancelled }` | Virtual-time fiber sleep, wakes on cancel | Cancellable `CancelToken.wait_timeout` (0 FDs, 0 B heap) | Inline |
| `std.sync.Channel<T>` | `pub linear struct Channel<T>` (`T: ?Discard + Portable`) | MPMC FIFO; `recv`/`send` wake on scope cancel | Same; parks carrier & lends runnable token | Cannot wake from later task |
| `std.sync.wait_any` | `fn wait_any(mut s: IoSlot, sources: [WaitSource], deadline_ns: Option<u64>) -> Option<u32> needs { std.sys.Poll } fails { IoError, Cancelled }` | Never cancels a wait; polls claim word every 1 ms virtual time (`std/sync/wait_any.blood:26`) | Parks on claim word (no fd) or OS `Poll` (with fd); wakes on cancel/send/inbox | Returns `.None` at once |
| `std.time.Duration` / `Timestamp` | `@derive(Eq, Ord, Hash, Show, Copy) pub struct { ns: i64 }` (`std/time.blood`) | Nanosecond precision (`std.time.seconds`, `millis`, `nanos`, `add`, `between`, `parse_rfc3339`, `format_rfc3339`) | Same | Same |

> **Critical Primary-Source Constraint (`std/tasks.blood:5-7`):** Custom `Tasks` layers can override `width`, `carrier_limit`, `cancel`, and `is_cancelled`, but **implementing raw `scope`, `fork`, `join`, or `yield_now` requires std/compiler trust or a local FFI layer needing `std.Unsafe`**. A pure `caps: []` package cannot write a custom native fiber scheduler behind `std.tasks.Tasks`.

### 1.4 Type System, Traits, Generics & Metaprogramming: Supported vs Explicitly Forbidden

Every item below was verified against `blood guide language`, `blood guide traps`, `std/meta.blood`, and live `blood check` runs on Blood `0.0.25`:

| Feature | Blood `0.0.25` Status | Primary-Source Evidence / Exact Compiler Rule |
|---|---|---|
| `@derive(...)` & custom `@deriver` | **Supported (powerful)** | `std.meta.DerivePlan.{Emit, Define, Items, Refuse}` works on `struct`, `enum`, `service`, and `fn`. `DerivePlan.Items` emits sibling `Layer`, `Fn`, `Type` (enum), `Struct`, `Impl`, and `Const` definitions (`std/meta.blood`, verified live). |
| Trailing struct labels | **Supported** | `list("ab", offset: 5)` fills a trailing struct param `.{ offset: 5 }` (`blood guide language`). |
| Default args & struct field defaults | **Supported** | `pub fn f(x: u64 = 10)` and `struct Opts { timeout: Duration = ... }` (`blood guide language`). |
| Leading-dot variants | **Supported** | `.Some(v)`, `.None`, `.Ok(v)`, `.Err(e)`, `fail .InvalidConfig { .. }` (`blood guide language`). |
| Multi-parameter traits | **Supported** | `pub trait ActivityTarget<Req, Resp>` (`pkg/temporal/targets.blood`). |
| Refined types & contracts | **Supported** | `type Percent = u64 where self <= 100`; `requires` / `ensures` clauses (`blood guide language`). |
| Inline effect-polymorphic closures | **Supported (verified live)** | An inline closure literal (`{ => S.ping() }`) passed to `fn apply(f: () -> u64)` transparently accesses the caller's ambient `needs { S }` services and can propagate `fails E` when the callee declares `fails E`. |
| **Blanket trait impls** (`impl<T: A> B for T`) | **FORBIDDEN** | `[check] rejected blanket_impl: a blanket impl for every type would overlap every other impl of this trait (Blood allows no overlapping impls)` |
| **Trait associated types** (`type Output`) | **FORBIDDEN** | `[load] rejected syntax_error: expected fn, found type` (`blood guide traps`) |
| **Generic trait methods** (`fn f<U>(...)`) | **FORBIDDEN** | `[load] rejected not_built_yet: trait_call` (`blood guide traps`) |
| **Capability-bearing trait methods** (`needs` on `trait`) | **FORBIDDEN** | `[load] rejected old_syntax: trait method cannot declare needs; traits are strictly pure — use a service and layer for capability-bearing operations` |
| **`dyn Trait` / dynamic dispatch** | **FORBIDDEN** | No `dyn`; use an `enum`, `<T: Trait>`, or a `service` + `layer` (`blood guide traps`). |
| **Stored capturing or effectful closures** | **FORBIDDEN** | Stored `fn(T) -> R` cannot capture (`second_class_closure`) and cannot declare `needs { ... }` or `fails { ... }` (`syntax_error`, verified live). |
| **Stackful coroutines / `suspends` / `yield`** | **RETIRED** | `std/meta.blood` (`OpSig.suspends`): *"Always `false`: the `suspends` modifier is retired."* |
| **Arbitrary `@attr` on `fn`** (e.g. `@workflow`) | **FORBIDDEN** | `[load] rejected not_built_yet: construct: malformed`. Attributes on `fn` require `@derive(Trait)` plus optional trait-scoped `@Trait(...)` / param attrs (`std.meta.ParamSig`). |

### 1.5 Blood Lexicon & Style Philosophy (`blood guide naming`, `blood guide style`, `blood-lint.json`)

With `{"lexicon": true}` enabled in `blood-lint.json`, Blood enforces cohesive naming and style conventions:

- **Ownership & conversion verbs:** `as_*` borrows (zero-copy view or tagged extract), `to_*` borrows and allocates/copies, `into_*` consumes `move self` and reuses storage, `from_*` constructs/validates (never `try_from_*`; validation uses `fails`).
- **Lookup verbs:** `get(k)` fails `NotFound` and clones; `get_view(k)` returns `Option<view V>`; `get_cloned(k)` returns `Option<V>`; `try_*` is reserved strictly for immediate non-blocking/non-growing operations (`try_send`, `try_with`).
- **Nouns & no stutter:** Spell out `Options` (per-call defaults), `Config` (long-lived settings), and `Context` (request-scoped data, never hidden services) — never `Opts`/`Cfg`/`Ctx`. Never stutter package names (`temporal.Payload`, not `temporal.TemporalPayload`; `service Workflow`, not `service WorkflowService`). Never add `_exn`, `io_`, or `_async` suffixes (`needs` and `fails` already express them).
- **Builders & fluent config:** `with_*` borrows a `Copy` receiver and `move`s an owning receiver; prefer struct-update syntax `Config { field: v, ..base }` for single-field overrides. DSL helpers put the builder first, options next, and callback last.
- **State modeling:** Make illegal states unrepresentable with `@derive(Copy) pub enum` rather than boolean flag structs.

### 1.6 Built-In Verification Idioms (`std.Tape`, `@tag("property")`, `pkg/verify`)

Blood ships first-class deterministic verification tooling (`blood guide testing`, `std/tape.blood`):

- **Taped shrinking property tests:** `test "name" (seed: u64, mut tape: std.Tape)` tagged with `@tag("property")` runs in Blood's VM with coverage-guided fuzzing (`blood test --tag property --fuzz 50`), automatic shortlex shrinking (`std.tape.ShrinkCursor`), deterministic VM event tracing (`--trace`), and verbatim failure reproduction (`--replay bt1_...`).
- **Finite-state model checking (`pkg/verify`):**
  - `verify.property(seed:, trials:) { mut t => ... }` and `verify.compare` (differential shrinking).
  - `Model<S, A>` (`init`, `actions`, `step`, `check`) bound via `let sp = verify.spec<M, S, A>(model)` drives:
    - `sp.explore(...)` — exhaustive BFS/DFS state-space exploration asserting `.Proved`.
    - `sp.liveness(...)` — temporal liveness checks.
    - `sp.conform(sut)` — checks a real System Under Test (`Sut<S, A>`) against the abstract model.
    - `sp.linearizable(...)` — concurrent linearizability checking.
    - `verify.breaks(mutant, proof, .{})` — mutation-testing gate proving that injected bugs violate the proof.

---

## 2. Where Blood Supercharges Temporal vs Where Blood Constrains Temporal

### 2.1 Blood Superpowers for Temporal

1. **Compile-Time Workflow Determinism (`caps: []` + `needs { Workflow }`):**
   Every other Temporal SDK enforces determinism via runtime sandboxes (TypeScript V8 isolates, Python import hooks), custom linters (Go `workflowcheck`), or developer discipline (Java, .NET, Rust). In Blood, placing workflows in a `caps: []` package and writing `needs { temporal.workflow.Workflow }` makes accidental calls to `std.sys.Fs`, `std.sys.Net`, `std.sys.Clock`, `std.sys.Random`, `std.sys.Env`, `std.sys.Process`, or `std.os.Libc` a **hard compile error (`service_wiring`)**.
2. **Zero-Mock Unit Testing via `provide`:**
   Because `temporal.workflow.Workflow` (and derived activity `service`s!) are open Blood `service`s, unit tests swap in deterministic in-memory `layer`s via `provide { ... }` — zero mocking frameworks, zero reflection proxies, zero Docker/server startup.
3. **Typed `fails` Rows for Temporal `Failure` vs Infrastructure `ClientError`:**
   Callers see at a glance whether an operation fails with a durable domain `temporal.Failure`, a `PayloadError`, or a transport `ClientError`, and Blood's exhaustive `try/catch` + `SilentCatch` lint prevents silently swallowing cancellation or non-retryable application errors.
4. **Compile-Time Resource Lifecycle via `linear` Handles + `defer`:**
   `Client`, `Worker`, `WorkflowRun`, `UpdateHandle`, and `ActivityHandle` cannot be silently leaked — forgotten `close` or `shutdown` fails to compile (`linear_not_consumed`).
5. **Compile-Time Metaprogramming (`@deriver`) on `service`s + Composable Wrapping `Dispatch` Layers:**
   As proven live in Blood `0.0.25` (Section 2.2.2), a single `@derive(temporal.Activities)` on a `caps: []` `service` emits a TypeScript/Java-style proxy `layer`, Go/Rust-style phantom-typed `ActivityRef` descriptors, **and** a self-stacking Worker `Dispatch` layer — eliminating string drift and `dyn` entirely.
6. **Built-In Model Checking & Shrinking Fuzzing (`pkg/verify` + `std.Tape`):**
   Temporal's hardest bugs live in activation-to-command state machines (`ActivationLedger`), retry/backoff math, cancellation shielding, and update protocol lifecycles. Blood verifies these directly inside `blood test` using `verify.spec` + `sp.explore` + `sp.conform` and `std.Tape` fuzzing.

```mermaid
flowchart LR
    CONTRACT["Pure Contract Package (caps: [])\n@derive(temporal.Activities) pub service Billing\n@derive(std.Json, temporal.Data) pub struct Charge"]
    WF["Workflow Package (caps: [])\nneeds { temporal.workflow.Workflow }\nLocal provide { Billing.Temporal(opts) } OR Billing.refs().charge"]
    ACT["Activity Package (caps: [.Net, .Clock])\npub layer Billing.Live: Billing needs { std.sys.Net }"]
    WRK["Worker Binary (allow_ffi: true)\nprovide { temporal.core.Live, ActivityDispatch.Empty, Billing.Live, Billing.Dispatch }"]

    CONTRACT -->|"compile-time types + proxy + refs"| WF
    CONTRACT -->|"implements service contract"| ACT
    WF -->|"pure Workflow commands"| WRK
    ACT -->|"stacking Billing.Dispatch"| WRK

    classDef contract fill:#1e1b4b,stroke:#818cf8,color:#f8fafc,stroke-width:2px
    classDef wf fill:#172554,stroke:#60a5fa,color:#f8fafc,stroke-width:2px
    classDef act fill:#064e3b,stroke:#34d399,color:#ecfdf5,stroke-width:2px
    classDef wrk fill:#7c2d12,stroke:#fb923c,color:#fff7ed,stroke-width:2px

    class CONTRACT contract
    class WF wf
    class ACT act
    class WRK wrk
```

---

### 2.2 Blood Constraints & Honest Engineering Workarounds

#### Constraint 1: Workflow Suspension, Replay, and Concurrency Without Stackful Coroutines

Because Blood `0.0.25` **retired `suspends`** (`std/meta.blood`), has **no `async`/`await` CPS transform**, and runs `std.tasks.Tasks.Deterministic` **synchronously inline on native targets** (`std/tasks.blood:2-4`), how a workflow suspends across Temporal activations is the single highest-stakes architectural decision in `temporal-sdk-blood`.

Let's examine the four real options honestly:

| Strategy | How Suspension / Replay Works | Straight-Line Blood Code? | `defer` / `errdefer` Safe? | Native Concurrency / Scalability | Fatal Pitfalls / Complexity |
|---|---|---|---|---|---|
| **A. Replay-from-Top via `fail Suspend` Unwinding** | Re-run workflow `fn` from line 1 on every activation; memoized commands return immediately; first unresolved command calls `fail Suspend` to unwind and flush pending commands. | Yes (`sleep()?`, `execute_activity()?`) | **NO — UNSOUND!** In Blood `0.0.25`, `fail` fires **every** `defer` and `errdefer` on every suspension point (`blood guide effects`). Saga compensations and `defer close(...)` trigger prematurely on every timer/activity wait! | Zero parked threads; works in VM, native, and Wasm | Trying to suppress/undo speculative side effects, local mutations, and `defer`s leads directly into a **5,000+ LOC speculative-rollback trap** and breaks Blood's `linear` + `defer` semantics. **Do NOT choose this.** |
| **B. Parked Sticky Carrier Thread per Cached Workflow Run (`PoolTasks` + `Channel` Handoff)** | Exactly like Temporal Java SDK's sticky workflow thread pool: each cached `run_id` runs on one parked `PoolTasks` carrier thread communicating with the activation loop over two `Channel`s (`activation_in` / `completion_out`). When a workflow awaits an unresolved timer/activity, it blocks on `activation_in.recv()`, lending its runnable token (`std.rt.enter_blocking`). | **Yes** — natural straight-line Blood (`sleep()?`, `execute_activity()?`, `loop`, `match`, local state preserved on stack!) | **Yes during normal suspension** (stack stays parked!). On `RemoveFromCache` eviction, thread unwinds cleanly with an eviction guard so durable workflow cleanup (`Workflow.is_cancelled()`) is distinct from cache eviction. | Bounded by `PoolTasks.carrier_limit()` (~254 threads on 1–16 CPUs, 510 on 32 CPUs, 8 MiB stack/thread). Setting default `max_cached_workflows` to e.g. `128` (auto-clamped below `carrier_limit()`) gives fast sticky hits and lets `sdk-core` evict + replay overflow runs transparently. | **Two honest limits:** (1) Max simultaneous cached runs is bounded by OS carrier slots (~128–200 on typical containers), (2) Does not work on single-threaded `wasm32`, and (3) Inside a workflow, raw `PoolTasks` `fork`/`all`/`race` would race OS threads on command sequence numbers! |
| **C. Explicit Durable Handles + Single-Turn `select`/`join` (Paired with B)** | Instead of spawning OS threads inside workflows for concurrency, workflows schedule concurrent commands deterministically on their single parked workflow thread via `start_activity` / `start_timer` / `start_child_workflow` (returning typed `ActivityHandle<T>` / `TimerHandle`), then await them via `temporal.workflow.join` / `await_all` / `select` (which blocks the single workflow thread on `activation_in.recv()` until the activation resolves one/all handles). | **Yes** — straight-line for sequential code; explicit handles + `select`/`join` for concurrency (identical to Go's `workflow.Future` + `workflow.Selector` and Java's `Promise.allOf` / `Promise.anyOf`)! | **Yes** — linear handles enforce awaiting or cancelling every started timer/activity! | **100% deterministic command ordering** in VM, native, AND sticky replay — zero OS thread races, only **1 carrier thread per cached run** regardless of how many concurrent activities/timers that workflow fans out! | Slightly more explicit than Rust `tokio::join!` / TS `Promise.all` (uses handles + `select`/`join` instead of `scope { fork { ... } }`), but 100% sound in Blood `0.0.25`. |
| **D. Pure Explicit State Machine (`fn step(state, event) -> Step`)** | Workflow authors write an explicit state enum and `step` transition function driven directly by `ActivationJob`s without blocking. | **No** — manual CPS / state-machine boilerplate for every workflow | N/A (no stack across turns) | Unlimited cached workflows, 0 carrier threads, works in VM + native + Wasm | Destroys Temporal's core value proposition (writing durable workflows as normal sequential code). Good as an *internal* IR (`ActivationLedger`) or optional low-level escape hatch, **bad** as the primary user API. |

```mermaid
sequenceDiagram
    participant Core as sdk-core Worker (Tokio)
    participant Loop as Blood Activation Loop
    participant WF as Parked Workflow Carrier Thread (1 per cached run)

    Core->>Loop: poll_workflow_activation (InitializeWorkflow)
    Loop->>WF: fork carrier + send Activation #1 on activation_in
    WF->>WF: start_activity(Billing.refs().charge, req) -> seq=1
    WF->>WF: start_timer(30s) -> seq=2
    WF->>Loop: select([act, timer]) sends [ScheduleActivity(1), StartTimer(2)] on completion_out
    WF->>WF: parks on activation_in.recv() (lends PoolTasks token!)
    Loop->>Core: complete_workflow_activation([ScheduleActivity(1), StartTimer(2)])

    Core->>Loop: poll_workflow_activation (ResolveActivity seq=1)
    Loop->>WF: send Activation #2 on activation_in
    WF->>WF: wakes! select returns Activity(receipt); cancels timer seq=2
    WF->>Loop: return receipt -> sends [CancelTimer(2), CompleteWorkflowExecution]
    Loop->>Core: complete_workflow_activation(...)
```

**Recommendation:** **Strategy B + C (Parked Sticky Carrier Thread + Single-Turn Durable Handles & `select`/`join`)**, with three non-negotiable guardrails:
1. **Eviction vs Cancellation Separation:** Never trigger durable Temporal compensation on `RemoveFromCache` eviction. Distinguish `Workflow.is_cancelled()` (durable server cancellation) from cache eviction unwind, and document that `defer` in workflows is for in-memory `linear` handles (like cancelling/releasing unawaited `TimerHandle`s only on normal/cancelled exit — or using explicit `Workflow.on_cancel` / `try/catch Failure.Canceled`), while cache eviction cleanly aborts the parked carrier without emitting commands.
2. **Carrier-Budget Clamping:** Clamp `WorkerConfig.max_cached_workflows` automatically against `std.tasks.Tasks.carrier_limit()` (reserving headroom for activity workers and pollers, e.g., `carrier_limit() / 2` default ~120 on 1–16 CPUs) and log a clear warning if a user requests more cached workflows than available carriers.
3. **Pure In-Memory Deterministic Test Layer (`Workflow.Memory`):** For fast unit tests (VM and native), `provide { Workflow.Memory(...) }` executes workflows synchronously on the calling thread with zero OS threads and zero FFI — while `WorkflowReplayer` and live `Worker` use the exact same `ActivationLedger` + parked-carrier engine.

---

#### Constraint 2 (Deep Dive): Declaring & Invoking Activities — Manual `ActivityRef` vs `@derive(temporal.Activities)` vs Hybrid

Should manual `const COMPOSE_GREETING: ActivityRef<Req, Resp> = ActivityRef { name: "compose_greeting" }` be the primary user experience in `temporal-sdk-blood`? **No.** Manual `ActivityRef` constants duplicate string names across caller and Worker, require boilerplate declarations for every activity, and invite silent name/type drift between workflow call sites and Worker registration — **no official Temporal SDK makes manual `ActivityRef` constants its primary UX**:

- **Go SDK:** `workflow.ExecuteActivity(ctx, (*BillingActivities).Charge, req)` reflects the function/method name automatically and uses a `nil` struct pointer so workflow packages don't construct live activity dependencies.
- **Rust SDK (`temporalio/sdk-rust`):** `#[activities]` + `#[activity]` generates typed activity definitions so workflows invoke `ctx.start_activity(BillingActivities::charge, req, opts)` with compile-time name + type matching to the Worker.
- **TypeScript SDK:** `const billing = proxyActivities<typeof billingActivities>(options)` creates a strongly typed proxy from the activity interface (using `import type` to keep workflow bundles isolated from activity code).
- **Java SDK:** `@ActivityInterface` + `Workflow.newActivityStub(BillingActivities.class, options)` defines a pure interface shared by workflows and Workers.

##### Compiler-Verified Blood `0.0.25` Proof: One `@derive(temporal.Activities)` Generates ALL THREE

We live-compiled and executed a full `@deriver` prototype in Blood `0.0.25` (`std.meta.DerivePlan.Items`) proving that **one pure `caps: []` `service` declaration** can generate **all three surfaces** with zero manual strings, zero `dyn`, and 100% compile-time contract matching:

```blood
// Shared contract package (`caps: []`, zero host dependencies!)
namespace billing.contract

@derive(std.Json, temporal.Data, Eq, Show)
pub struct ChargeRequest { pub order_id: str, pub amount_cents: u64 }

@derive(std.Json, temporal.Data, Eq, Show)
pub struct Receipt { pub tx_id: str }

@derive(temporal.Activities)
pub service Billing {
    fn charge(input: ChargeRequest) -> Receipt fails { temporal.Failure }
    fn refund(tx_id: str) -> () fails { temporal.Failure }
}
```

From that single `@derive(temporal.Activities)` attribute, Blood `0.0.25`'s `std.meta.DerivePlan.Items` generates (verified live with `blood run`!):

1. **Direct Proxy Layer (TS `proxyActivities` / Java `newActivityStub` style):**
   - `outputs: ["layer {T}.Temporal"]` -> `pub layer Billing.Temporal(options: temporal.workflow.ActivityOptions): Billing needs { temporal.workflow.Workflow }`
   - Every op `Billing.charge(input)` encodes `input` via `temporal.Data`, delegates to `temporal.workflow.execute_activity("Billing.charge", input, options)?`, and returns `Receipt`.
   - **Verified live inside a `caps: []` workflow package:** A workflow with ONLY `needs { temporal.workflow.Workflow }` can locally bind `provide { Billing.Temporal(opts) } { Billing.charge(req)? }`, OR declare `needs { temporal.workflow.Workflow, Billing }` and let unit tests provide `Billing.Fake` directly!
2. **Typed Per-Call & Async Descriptors (Go / Rust style):**
   - `outputs: ["struct {T}.Refs", "fn {T}.refs"]` -> generates `pub struct Billing.Refs { pub charge: ActivityRef<ChargeRequest, Receipt>, pub refund: ActivityRef<str, ()> }` and `pub fn Billing.refs() -> Billing.Refs`.
   - *(Note: Blood `0.0.25` accepts dot-qualified `layer {T}.Temporal`, `struct {T}.Refs`, `fn {T}.refs`, and `layer {T}.Dispatch`, but rejects dot-qualified `const {T}.refs` with `derive_attr: invalid output pattern` — verified live! Thus `fn {T}.refs()` or `const {T}_refs` is the compiler-accurate form.)*
   - Workflows use `Billing.refs().charge` directly with `temporal.workflow.execute_activity(...)` (for per-call `ActivityOptions` overrides) or `temporal.workflow.start_activity(...)` (for concurrent handles + `select`/`join`) with **zero duplicate string literals**.
3. **Self-Stacking Worker Dispatch Layer (Zero-Boilerplate Registration):**
   - `outputs: ["layer {T}.Dispatch"]` -> generates a **wrapping** layer `pub layer Billing.Dispatch: temporal.ActivityDispatch needs { Billing, temporal.ActivityDispatch }`!
   - It pattern-matches `"Billing.charge"` / `"Billing.refund"`, decodes `Req` via `temporal.Data`, calls `Billing.charge(req)` / `Billing.refund(tx_id)` (resolved to `Billing.Live`!), encodes `Resp`, and forwards any non-matching activity name to the next `ActivityDispatch` layer in the `provide` stack.
   - Composing multiple activity services in a Worker requires **zero manual routing code** — just Blood's native layer stacking (verified live with both `Billing` and `Shipping` stacking onto `ActivityDispatch.Empty`!).
4. **Standalone Single-Function Activities & Workflows:**
   - **Single-fn `@derive(temporal.Activity)`** (verified live in Blood `0.0.25`): `@derive(temporal.Activity) pub fn greet(req: GreetingInput) -> GreetingOutput fails { temporal.Failure }` emits `const greet_ref: ActivityRef<GreetingInput, GreetingOutput>` (and can emit a wrapping `layer greet_dispatch: ActivityDispatch needs { ActivityDispatch }` for one-off activities that don't need a multi-op `service`).
   - **Workflow contracts (`@derive(temporal.Workflows)` on a `service`, or `@derive(temporal.Workflow)` on a `fn`):** Exactly symmetrical! `@derive(temporal.Workflows)` on `pub service OrderWorkflows` emits `OrderWorkflows.refs()` (`WorkflowRef<Req, Resp>` for `Client.start_workflow` / `execute_workflow`), `OrderWorkflows.Client(client, options)` proxy, and stacking `OrderWorkflows.Dispatch: WorkflowDispatch` for the Worker!

##### Side-by-Side Comparison of Activity Declaration Patterns in Blood `0.0.25`

| Dimension | 1. Manual `ActivityRef<Req, Resp>` | 2. Pure `service` Proxy (`@derive` layer only) | 3. Generated Refs Only (Go/Rust style) | 4. **Hybrid `@derive(temporal.Activities)` (Recommended)** |
|---|---|---|---|---|
| **Zero duplicate strings / Worker contract match** | Poor — string repeated in `const` and Worker registration | **Compile-time guaranteed** | **Compile-time guaranteed** | **Compile-time guaranteed** |
| **Ergonomics for common sequential calls** | Verbose (`execute_activity(REF, req, opts)?` every call) | **Best** (`Billing.charge(req)?` inside `provide { Billing.Temporal(opts) }`) | Verbose (`execute_activity(Billing.refs().charge, req, opts)?`) | **Best** — uses `Billing.charge(req)?` for common calls |
| **Per-call `ActivityOptions` overrides** | Good | Awkward (needs nested `provide` per override) | **Best** | **Best** — drops seamlessly to `execute_activity(Billing.refs().charge, req, custom_opts)?` |
| **Async / concurrent handles (`start_activity`, `select`/`join`)** | Good | **Not possible** via sync `service` proxy alone | **Best** | **Best** — `start_activity(Billing.refs().charge, req, opts)` returns `ActivityHandle<Receipt>` |
| **Workflow-vs-Activity dependency isolation (`caps: []`)** | Good (contract separate from impl) | **Best** (`service` in `caps: []`, `layer Live` in `caps: [.Net]`) | Good (if contract separated; single-fn `@derive` couples if in same pkg) | **Best** — `service` lives in `caps: []` contract package; `Billing.Live` lives in activity package |
| **Zero-mock unit testing** | Requires fake `Workflow` layer matching strings | **Best** (`provide { Billing.Fake }` with typed Blood fns!) | Requires fake `Workflow` layer | **Best** — supports BOTH `provide { Billing.Fake }` AND `Workflow.Memory` |
| **Polyglot / cross-language interop** | Works via `str` / `ActivityRef` | Needs string escape hatch | Works via `str` / `ActivityRef` | **Best** — manual `ActivityRef` & dynamic `str` remain first-class escape hatches via `ActivityTarget` |

> **Verdict on Manual `ActivityRef`:** Keep `ActivityRef<Req, Resp>` and `ActivityTarget` as the **underlying typed primitive and cross-language escape hatch** (e.g. calling a Python/Go/Java activity by string name), **NOT** the primary user-authored pattern for Blood-to-Blood activities. Make `@derive(temporal.Activities)` on a `caps: []` `service` (Hybrid #4) the primary idiomatic Blood pattern, with `@derive(temporal.Activity)` on standalone `fn`s for tiny single-activity scripts/samples.

---

#### Constraint 3: "Just Pass a Struct and It Happens" Without Blanket Impls

Blood forbids `impl<T: std.Json> Data for T` (`blanket_impl`) and forbids generic trait methods (`not_built_yet: trait_call`).

**Idiomatic Blood `0.0.25` Solution (already proven in `pkg/temporal/data.blood`):**
- Built-in `impl Data` for `()`, all numeric/bool/`str` primitives, `std.json.Value`, `std.bytes.Bytes`, `Vec<T: std.Json>`, `Option<T: std.Json>`, `Map<str, T: std.Json>`, 2-/3-/4-tuples (positional multi-arg payloads), `Arguments`, `PayloadValue`, and raw `Payload`.
- **Zero-wrapper domain structs/enums:** `@derive(std.Json, temporal.Data)` (JSON) and `@derive(temporal.ProtoData)` (Protobuf) generate `impl temporal.Data for MyStruct` at compile time via `@deriver`.
- **Third-party / explicit-format escape hatches:** `Json<T>`, `Proto<T>`, and `ProtoJson<T>` handle foreign types you don't own without violating coherence.
- **No wire-format method suffix explosion:** Every API accepts `<Req: temporal.Data, Resp: temporal.Data>` under canonical Temporal names (`execute_activity`, `start_workflow`, `signal`, `query`, `execute_update`).

---

#### Constraint 4: Avoiding `needs` Ergonomic Tax on `Client`, `Workflow`, and `Worker`

Because Blood has no ambient globals and traits cannot declare `needs`, naive SDK designs leak 5+ infrastructure services into every user function signature (e.g. `needs { Core, PayloadConverter, PayloadCodec, FailureConverter, std.Log }` currently visible in `pkg/temporal/client/workflow_ops.blood`).

**Idiomatic Blood `0.0.25` Remedies (all compiler-verified):**
1. **Workflows declare ONLY `needs { temporal.workflow.Workflow }`** (plus any `@derive(temporal.Activities)` contract services they choose to require). `DataConverter` (`PayloadConverter`, `PayloadCodec`, `FailureConverter`, `PayloadSizeLimits`, `std.Log`) runs inside the `Workflow` layer boundary — never leaking into workflow signatures.
2. **Service `bundle`s for `Client` & `Worker` callers:**
   Because Blood `0.0.25` supports `bundle` in **`needs { ... }`** as well as `provide { ... }` (verified live!), export:
   ```blood
   pub bundle ClientEffects = { Core, PayloadConverter, PayloadCodec, FailureConverter, std.Log }
   pub bundle WorkerEffects = { Core, PayloadConverter, PayloadCodec, FailureConverter, std.Log, std.tasks.Tasks }
   ```
   Intermediate application helpers write **one** effect item (`needs { temporal.ClientEffects }`) instead of five, while `main` / tests wire **one** provider bundle (`provide { temporal.core.Live, temporal.DataServices }`) and override any individual layer (like a custom `PayloadCodec`) by appending it to the same `provide`.
3. **Default layers for standard data services:** Add `default` layers to `PayloadConverter` (`PayloadConverter.Default`), `PayloadCodec` (`PayloadCodec.Identity`), and `FailureConverter` (`FailureConverter.Default`) — matching `std.Log default std.Log.Null` — so `pub fn main() needs { temporal.ClientEffects }` auto-wires defaults when no custom codec is needed (note: `Core` intentionally has no default because production uses `temporal.core.Live` and tests use `Core.Memory`).
4. **Worker lexical-`provide` wiring without ergonomic tax:**
   Because `provide` binds layer dependencies lexically (Section 1.1), a `Worker` cannot dynamically re-provide `Workflow` around an outer `WorkflowDispatch` layer. Instead, the `Worker` creates a lightweight `WorkflowContext` slot (`Shared<Mutex<...>>`) and exposes `worker.workflow_layer()` (or a single `provide { temporal.WorkerRuntime(worker), AppWorkflows.Dispatch, Billing.Live, Billing.Dispatch } { worker.run()? }` block), which we verified compiles and dynamically switches active workflow contexts cleanly in Blood `0.0.25`!

---

## 3. Proposed Target Shape for `temporal-sdk-blood` (Side-by-Side Idiomatic Blood + Idiomatic Temporal)

All five sketches below follow exact Blood `0.0.25` syntax (`//` comments, no `;`, dot paths, leading-dot variants, return type before `needs`/`fails`, `mut`/`move` at call sites, `std.time.Duration`/`Timestamp`, Blood Lexicon naming).

### Sketch 1: Simple Workflow + Activity (Definition, Invocation & Typed Error Handling)

```blood
// pkg/orders.contract/contract.blood  (`caps: []`, zero host deps!)
namespace orders.contract

@derive(std.Json, temporal.Data, Eq, Show)
pub struct ChargeRequest {
    pub order_id: str
    pub amount_cents: u64
}

@derive(std.Json, temporal.Data, Eq, Show)
pub struct Receipt {
    pub transaction_id: str
}

// ONE declaration emits:
//   - layer Billing.Temporal(options: ActivityOptions): Billing needs { Workflow }
//   - struct Billing.Refs + fn Billing.refs() -> Billing.Refs
//   - layer Billing.Dispatch: ActivityDispatch needs { Billing, ActivityDispatch }
@derive(temporal.Activities)
pub service Billing {
    fn charge(request: ChargeRequest) -> Receipt fails { temporal.Failure }
    fn refund(transaction_id: str) -> () fails { temporal.Failure }
}
```

```blood
// pkg/orders.workflows/checkout.blood  (`caps: []`, compile-time deterministic!)
namespace orders.workflows

@derive(temporal.Workflow)
pub fn checkout(request: orders.contract.ChargeRequest) -> orders.contract.Receipt
    needs { temporal.workflow.Workflow }
    fails { temporal.Failure, temporal.PayloadError }
{
    let billing_options = temporal.workflow.ActivityOptions {
        start_to_close_timeout: std.time.seconds(30),
        retry_policy: .Some(temporal.RetryPolicy { maximum_attempts: 3 }),
    }

    // TS `proxyActivities` / Java `newActivityStub` ergonomics via native Blood `provide`!
    provide { orders.contract.Billing.Temporal(billing_options) } {
        try {
            orders.contract.Billing.charge(request)?
        } catch {
            temporal.Failure.Application { error_type, .. } if error_type == "InsufficientFunds" => {
                fail temporal.Failure.non_retryable("payment declined", "OrderDeclined")
            }
            _ => ?
        }
    }
}
```

```blood
// pkg/orders.activities/billing_live.blood  (`caps: [.Net, .Clock]`)
namespace orders.activities

pub layer BillingLive: orders.contract.Billing needs { temporal.activity.Activity, std.sys.Net } {
    fn charge(request: orders.contract.ChargeRequest) -> orders.contract.Receipt
        fails { temporal.Failure }
    {
        temporal.activity.heartbeat("charging:${request.order_id}")
        if request.amount_cents == 0 {
            fail temporal.Failure.non_retryable("amount must be positive", "InvalidAmount")
        }
        // Real host HTTP call allowed here — compile-time blocked in `orders.workflows`!
        orders.contract.Receipt { transaction_id: "tx_${request.order_id}" }
    }

    fn refund(transaction_id: str) -> () fails { temporal.Failure } {
        let _ = transaction_id
    }
}
```

### Sketch 2: Realistic Workflow — Timers, Signals, Queries, Updates, Concurrency (`select`/`join`) & Cancellation Cleanup

```blood
namespace orders.workflows

@derive(std.Json, temporal.Data, Eq, Show)
pub enum OrderStatus { PendingApproval, Approved, TimedOut, Cancelled }

@derive(std.Json, temporal.Data, Eq, Show)
pub struct ApprovalDecision { pub approver: str, pub approved: bool }

// Typed message descriptors (generated by `@derive(temporal.Workflows)` or declared beside workflow)
pub const APPROVE_SIGNAL: temporal.SignalRef<ApprovalDecision> = temporal.SignalRef.new("approve")
pub const STATUS_QUERY: temporal.QueryRef<(), OrderStatus> = temporal.QueryRef.new("status")
pub const ADJUST_AMOUNT: temporal.UpdateRef<u64, u64> = temporal.UpdateRef.new("adjust_amount")

pub fn fulfillment(order_id: str, initial_cents: u64) -> OrderStatus
    needs { temporal.workflow.Workflow }
    fails { temporal.Failure, temporal.PayloadError }
{
    let status = OrderStatus.PendingApproval
    let amount_cents = initial_cents

    // Register synchronous read-only query handler + validated update handler on current run
    temporal.workflow.set_query_handler(STATUS_QUERY) { _ => status.clone() }
    temporal.workflow.set_update_handler(
        ADJUST_AMOUNT,
        validate: { new_cents =>
            if new_cents == 0 {
                fail temporal.Failure.non_retryable("amount must be > 0", "InvalidAmount")
            }
        },
        handle: { new_cents =>
            amount_cents = new_cents
            amount_cents
        },
    )

    // Deterministic single-turn concurrency: race an approval signal against a 24h durable timer
    let approval_rx = temporal.workflow.signal_channel(APPROVE_SIGNAL)
    let deadline = temporal.workflow.start_timer(std.time.seconds(86_400))

    let decision = temporal.workflow.select2(move approval_rx, move deadline)?
    match move decision {
        .First(approval) => {
            if !approval.approved {
                status = .Cancelled
                return status
            }
            status = .Approved
        }
        .Second(()) => {
            status = .TimedOut
            return status
        }
    }

    // Fan-out two activities concurrently via generated typed `ActivityRef`s + `join2`
    let opts = temporal.workflow.ActivityOptions {
        start_to_close_timeout: std.time.seconds(30),
    }
    let charge_handle = temporal.workflow.start_activity(
        orders.contract.Billing.refs().charge,
        orders.contract.ChargeRequest { order_id: order_id.clone(), amount_cents },
        opts.clone(),
    )?
    let audit_timer = temporal.workflow.start_timer(std.time.seconds(5))
    let (receipt, _) = temporal.workflow.join2(move charge_handle, move audit_timer)?

    // Cancellation cleanup: run durable compensation in a shielded (non-cancellable) scope
    try {
        temporal.workflow.sleep(std.time.seconds(60))?
        status
    } catch {
        temporal.Failure.Canceled { .. } => {
            temporal.workflow.with_detached_cancellation {
                temporal.workflow.execute_activity(
                    orders.contract.Billing.refs().refund,
                    receipt.transaction_id,
                    opts,
                )?
            }
            status = .Cancelled
            status
        }
        _ => ?
    }
}
```

### Sketch 3: Client Starting, Signaling, Querying, Updating & Awaiting a Workflow

```blood
namespace orders.cli

pub fn run_order_flow(order_id: str) -> orders.workflows.OrderStatus
    needs { temporal.ClientEffects }
    fails { temporal.Failure, temporal.ClientError }
{
    let client = temporal.Client.connect(
        temporal.ClientConfig.from_target("http://127.0.0.1:7233"),
    )?
    defer temporal.Client.close(move client)?

    let run = client.start_workflow(
        orders.workflows.fulfillment_ref,
        (order_id.clone(), 5_000u64),
        temporal.StartWorkflowOptions {
            workflow_id: "order-$order_id",
            task_queue: "orders",
        },
    )?
    defer temporal.WorkflowRun.close(move run)?

    let updated_cents = run.execute_update(orders.workflows.ADJUST_AMOUNT, 7_500u64)?
    assert updated_cents == 7_500u64

    run.signal(
        orders.workflows.APPROVE_SIGNAL,
        orders.workflows.ApprovalDecision { approver: "alice", approved: true },
    )?

    let current = run.query(orders.workflows.STATUS_QUERY, ())?
    let _ = current

    run.result<orders.workflows.OrderStatus>()?
}

pub fn main() -> u8 needs { std.sys.Stdio } {
    provide { temporal.core.Live, temporal.DataServices } {
        try {
            let final_status = run_order_flow("ord_42")?
            std.sys.Stdio.eprintln("order finished: $final_status")
            0
        } catch {
            err => {
                std.sys.Stdio.eprintln("order error: $err")
                1
            }
        }
    }
}
```

### Sketch 4: Worker Registering & Running Workflows + Activities (Zero-Boilerplate Stacking Layers)

```blood
namespace orders.worker

pub fn main() -> u8 needs { std.sys.Stdio, std.sys.Net, std.sys.Clock } {
    provide { std.tasks.PoolTasks, temporal.core.Live, temporal.DataServices } {
        try {
            let client = temporal.Client.connect(
                temporal.ClientConfig.from_target("http://127.0.0.1:7233"),
            )?
            defer temporal.Client.close(move client)?

            let worker = temporal.Worker.new(
                client,
                temporal.WorkerConfig {
                    task_queue: "orders",
                    max_cached_workflows: 128,
                },
            )?
            defer temporal.Worker.close(move worker)?

            // Stacking Dispatch layers: ZERO manual routing tables, ZERO duplicate strings!
            provide {
                temporal.WorkflowDispatch.Empty,
                orders.workflows.checkout_dispatch,
                orders.workflows.fulfillment_dispatch,
                temporal.ActivityDispatch.Empty,
                orders.activities.BillingLive,
                orders.contract.Billing.Dispatch,
            } {
                worker.run()?
            }
            0
        } catch {
            err => {
                std.sys.Stdio.eprintln("worker failed: $err")
                1
            }
        }
    }
}
```

### Sketch 5: Zero-Mock Unit Tests, `WorkflowReplayer` Tests & `pkg/verify` Model Check

```blood
namespace orders.workflows

// 1. Zero-mock pure unit test: provide a fake Billing layer directly — zero server, runs in <1ms!
test "checkout declines insufficient funds as non-retryable" {
    layer FailingBilling: orders.contract.Billing {
        fn charge(_request: orders.contract.ChargeRequest) -> orders.contract.Receipt
            fails { temporal.Failure }
        {
            fail temporal.Failure.application("balance too low", "InsufficientFunds")
        }
        fn refund(_tx_id: str) -> () fails { temporal.Failure } {}
    }

    provide { temporal.workflow.Workflow.MemoryDefault } {
        // Test through Workflow.Memory by wiring an activity stub on the memory layer,
        // OR test workflow logic that takes `needs { Workflow, Billing }` directly with `FailingBilling`.
        let outcome = try orders.workflows.checkout(
            orders.contract.ChargeRequest { order_id: "ord_1", amount_cents: 9_900 },
        )
        assert outcome is .Err(temporal.Failure.Application { error_type, non_retryable, .. })
            && error_type == "OrderDeclined"
            && non_retryable
    }
}

// 2. Deterministic history replay test (zero server, catches non-determinism in CI!)
test "checkout replays production history cleanly" {
    let history_json = r#"{"events":[...]}"#
    provide {
        temporal.DataServices,
        temporal.WorkflowDispatch.Empty,
        orders.workflows.checkout_dispatch,
    } {
        let replayer = temporal.WorkflowReplayer.new()
        replayer.replay_workflow_history_json(history_json)?
    }
}

// 3. Finite-state model check of ActivationLedger via `pkg/verify`
test "ActivationLedger satisfies timer/activity invariants across all reachable states" {
    let spec = verify.spec<LedgerModel, LedgerState, LedgerAction>(LedgerModel {})
    spec.explore(.{ max_states: 10_000 })
}
```

---

## 4. Key Design Forks & Trade-Off Decision Table (For Human Sign-Off Before ADRs)

Before codifying rules into ADRs and contributor guidelines, five explicit architectural forks require human sign-off:

| # | Design Fork | Option 1 (Recommended) | Option 2 (Alternative) | Key Trade-Offs & Blood `0.0.25` Reality |
|---|---|---|---|---|
| **1** | **Workflow Suspension & Replay Engine** | **Parked Sticky Carrier Thread per Cached Run** (`PoolTasks` + `Channel` activation handoff) + **Single-Turn Durable Handles (`select`/`join`)** | **Explicit State Machine (`step(state, event)`)** *(Note: Replay-from-top via `fail Suspend` is ruled out as unsound due to Blood's `defer`/`errdefer` unwinding on `fail`)* | Option 1 delivers natural straight-line Temporal workflows while respecting Blood's `defer`/`linear` semantics and deterministic command ordering; its cap is `max_cached_workflows <= carrier_limit() / 2` (~120–250 cached runs per worker process, with `sdk-core` transparently evicting/replaying overflow). Option 2 scales to unbounded cached runs and `wasm32` at the cost of manual CPS state machines. |
| **2** | **Primary Activity Declaration & Invocation UX** | **Hybrid `@derive(temporal.Activities)` on a `caps: []` `service`** emitting ALL THREE (`{T}.Temporal(opts)` proxy layer, `{T}.refs()` typed `ActivityRef`s, and stacking `{T}.Dispatch` layer), plus `@derive(temporal.Activity)` for single `fn`s and manual `ActivityRef`/`str` for polyglot interop | **Manual `ActivityRef<Req, Resp>` constants** + `execute_activity` everywhere (status quo in Phase 1) | Option 1 eliminates duplicate string names, guarantees Worker↔Workflow type & name matching at compile time, matches TS `proxyActivities` / Java `newActivityStub` for sequential calls AND Go/Rust typed handles for per-call overrides & `select`/`join`, and works natively in Blood `0.0.25` (compiler-verified!). Option 2 requires zero deriver maintenance but pushes manual string constants onto every user. |
| **3** | **Workflow Concurrency API** | **Explicit Durable Handles (`start_activity`, `start_timer`, `start_child_workflow`) + `select2`/`select_any`/`join2`/`join_all`** (Go `Future`/`Selector` & Java `Promise` style) | **Lockstep Custom `Tasks` Scheduler** wrapping `PoolTasks` so workflows use Blood's `all { ... }` / `race { ... }` keywords | Option 1 is 100% pure Blood (`caps: []`), zero `std.Unsafe`, deterministic across VM & native, and uses `linear` handles so unawaited work cannot leak silently. Option 2 requires `std.Unsafe` / FFI (`std/tasks.blood:5-7` forbids pure custom `Tasks` fork/join) and risks subtle OS-thread lockstep bugs. |
| **4** | **Workflow `defer` vs Cache Eviction Semantics** | **Explicit `temporal.workflow.with_detached_cancellation` + `try/catch Failure.Canceled`** for durable workflow cleanup; document that `defer` is only for in-memory handles, and suppress command emission on cache eviction unwind | Require workflows to return `Result` / explicit cancellation checks everywhere with no `Workflow.sleep` failure unwinding | Because Blood `0.0.25` unwinds `defer`/`errdefer` on any `fail`, separating cache eviction (abort carrier, emit no commands) from durable server cancellation (`Failure.Canceled` + `with_detached_cancellation`) prevents accidental saga compensation during sticky cache eviction. |
| **5** | **Reducing `Client` & `Worker` `needs` Ergonomic Tax** | **Service `bundle`s (`ClientEffects`, `WorkerEffects`)** + **`default` layers** on `PayloadConverter`, `PayloadCodec`, `FailureConverter` + **`Worker` slot-backed `Workflow` layer** | Hide `DataConverter` behind a single `temporal.DataConverter` `service` (1 service instead of a 4-service bundle) | Service `bundle`s work natively in `needs { ... }` in Blood `0.0.25` (verified live) and preserve fine-grained per-layer overriding (`provide { DataServices, MyCodec }`) without wrapping `DataConverter` behind an opaque facade. Adding `default` layers also keeps `main() needs { ClientEffects }` clean. |

---

## 5. Primary Source Index

- **Blood `0.0.25` Compiler Guides (`blood 0.0.25 #39b35b9a`):** `blood guide overview`, `std`, `language`, `ownership`, `effects`, `concurrency`, `testing`, `style`, `naming`, `traps`, `packages`, `ffi`.
- **Blood `0.0.25` Standard Library Sources (`blood show` / `blood map --sig`):**
  - `std/tasks.blood` (`Tasks`, `Tasks.Deterministic`, `PoolTasks`, `SimClock`, `sleep`, `scope_token`, `fiber_spawn`, `fiber_yield`, `fiber_sleep`, `carrier_limit`)
  - `std/sync/channel.blood`, `std/sync/mutex.blood`, `std/sync/shared.blood`, `std/sync/atomic.blood`, `std/sync/wait_any.blood`, `std/sync/wait_flag.blood`
  - `std/time.blood` (`Duration`, `Timestamp`, `seconds`, `millis`, `nanos`, `parse_rfc3339`, `format_rfc3339`)
  - `std/meta.blood` & `std/meta/nodes.blood` (`Schema`, `DefShape`, `Item`, `DerivePlan`, `OpSig.suspends`, `Mount`, `ExprNode`, `TyNode`, `MatchArm`)
  - `std/log.blood`, `std/sys.blood`, `std/rand.blood`, `std/sys/host.blood`, `std/tape.blood`, `std/tape/shrink.blood`
- **Official Blood Project & Documentation:** [`https://github.com/anomalyco/blood`](https://github.com/anomalyco/blood), [`https://blood-lang.org`](https://blood-lang.org).
- **Existing `temporal-sdk-blood` Sources Inspected (Read-Only):** `AGENTS.md`, `workspace.blood`, `blood-lint.json`, `docs/architecture.md`, `pkg/temporal/workflow.blood`, `pkg/temporal/data.blood`, `pkg/temporal/data_converter.blood`, `pkg/temporal/targets.blood`, `pkg/temporal/core.blood`, `pkg/temporal/activation.blood`, `pkg/temporal/client/workflow_ops.blood`, `pkg/temporal/client/lifecycle.blood`, `samples/greeting/greeting.blood`.
