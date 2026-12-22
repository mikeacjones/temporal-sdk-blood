# Official Temporal SDK Design Decisions: Primary-Source Cross-SDK Reference

> **Purpose:** Primary-source architectural analysis of all **8 official Temporal SDKs** (Go, TypeScript, Python, Java, .NET, PHP, Ruby, and Rust), `temporalio/features`, `temporalio/proposals`, and `docs.temporal.io`. Designed to establish what is **invariant across Temporal** versus what is **intentionally adapted to each host language**, and to frame the highest-leverage open design decisions before further `temporal-sdk-blood` implementation.
>
> **Methodology:** Every API signature, behavioral rule, and rationale below is verified directly against upstream Temporal repositories (`temporalio/sdk-go`, `temporalio/sdk-typescript`, `temporalio/sdk-python`, `temporalio/sdk-java`, `temporalio/sdk-dotnet`, `temporalio/sdk-php`, `temporalio/sdk-ruby`, `temporalio/sdk-rust`, `temporalio/features`, `temporalio/proposals`) and `docs.temporal.io`.

---

## Executive Summary

1. **Two architectural generations exist across Temporal's 8 official SDKs:**
   - **Native-core SDKs (Go, Java) + RoadRunner-backed SDK (PHP):** Implement workflow state machines, polling, and replay directly in Go/Java (PHP delegates polling/gRPC/state machines to RoadRunner's Go Temporal plugin over IPC).
   - **Rust `sdk-core`-backed SDKs (TypeScript, Python, .NET, Ruby, Rust):** Share `temporalio/sdk-core` (`temporalio/sdk-rust`) for gRPC, sticky caching, history replay state machines, patching, autoscaling, Nexus, and ephemeral servers, leaving each language SDK thin and focused on idiomatic authoring and concurrency (`temporalio/proposals/core/README.md`).
2. **NO official Temporal SDK uses manual `ActivityRef<Req, Resp>` constants as its primary developer UX.** Every single one of the 8 SDKs derives activity names and/or signatures directly from the activity declaration (function, class, interface, or macro-annotated impl block), keeping string-name / untyped invocation (`UntypedActivity`, `newUntypedActivityStub`, `"activity_name"`) strictly as a cross-language or dynamic escape hatch. Even `.NET` initially proposed `Activities.Ref.Method` in Phase 1–2 (`temporalio/proposals/dotnet/sdk-phase-2.md`) and **abandoned it before shipping** in favor of C# Expression Trees (`Expression<Func<TActivity, Task<TResult>>>`) so users call activities without manual descriptor boilerplate.
3. **Every SDK enforces a strict two-tier failure routing invariant:** `ApplicationFailure` (and SDK-wrapped `TemporalFailure` subclasses) fail the **Workflow Execution**; unexpected language errors, panics, and nondeterminism exceptions fail only the **Workflow Task** (retried indefinitely until a code fix deploys), unless explicitly opted in via `FailureExceptionTypes` / `workflow_failure_errors`.
4. **Serialization is layered identically across SDKs (`PayloadConverter` → `PayloadCodec` → optional `ExternalStorage`), with an invariant default encoding priority (`binary/null`, `binary/plain`, `json/protobuf`, `binary/protobuf`, `json/plain`)** — with deliberate adaptations only where host-language constraints force them (TypeScript omits Protobuf by default to shrink V8 bundles; Rust uses blanket `serde` traits plus `ProstSerializable<T>` / `MultiArgN` wrappers because Rust lacks runtime reflection).
5. **Determinism enforcement spans a spectrum from static analysis to runtime sandboxing — and Blood is uniquely positioned to move this to the type/effect system.** Where TypeScript pays V8 isolate overhead, Python pays import-rewriting sandbox friction, and Ruby dropped Ractors because `google-protobuf` is not Ractor-safe, Blood's `caps: []` + `needs { Workflow }` enforces the strongest compile-time guarantee of any Temporal SDK — provided the SDK preserves ergonomic authoring around workflow state, concurrency, activity contracts, and replay.

```mermaid
flowchart TD
    SERVER["Temporal Server (gRPC WorkflowService / OperatorService)"]

    subgraph NATIVE["Generation 1: Language-Native & RoadRunner SDKs"]
        GO["Go SDK\n(Native Go state machines + goroutines)"]
        JAVA["Java SDK\n(Native Java state machines + WorkflowThreads)"]
        PHP["PHP SDK\n(RoadRunner Go plugin over IPC + PHP Generators)"]
    end

    subgraph CORE_BASED["Generation 2: Shared Rust sdk-core SDKs"]
        CORE["temporalio/sdk-core (Rust)\nState machines, sticky cache, gRPC, TLS/mTLS,\npoller autoscaling, Nexus, EphemeralServer"]
        TS["TypeScript SDK\n(Neon / Node-API -> V8 VM)"]
        PY["Python SDK\n(PyO3 -> asyncio + sandbox)"]
        CS[".NET SDK\n(C Bridge P/Invoke -> TaskScheduler)"]
        RB["Ruby SDK\n(Magnus/C ext -> Fiber Scheduler)"]
        RS["Rust SDK\n(Direct crate -> WfContext / WASM)"]
        BLOOD["Blood SDK (target)\n(sdk-core-c-bridge FFI -> caps:[] Workflow)"]
    end

    SERVER <--> GO
    SERVER <--> JAVA
    SERVER <--> PHP
    SERVER <--> CORE
    CORE <--> TS
    CORE <--> PY
    CORE <--> CS
    CORE <--> RB
    CORE <--> RS
    CORE <--> BLOOD
```

---

## 1. Cross-SDK Comparison Matrix (All 8 Official SDKs)

### 1.1 Workflow Declaration & Registration

| SDK | Declaration Pattern | Workflow Type Name Default | Stateful Instance? | Worker Registration | Primary Source |
|---|---|---|---|---|---|
| **Go** | Plain function `func(ctx workflow.Context, ...) (R, error)` | Function name (`runtime.FuncForPC`) | Closure / local vars on stack | `w.RegisterWorkflow(MyWorkflow)` | [`sdk-go/workflow/workflow.go`](https://github.com/temporalio/sdk-go/blob/main/workflow/workflow.go), [`sdk-go/worker/worker.go`](https://github.com/temporalio/sdk-go/blob/main/worker/worker.go) |
| **TypeScript** | Exported `async function myWorkflow(...)` in a dedicated workflows module | Exported function name | Closure / local vars inside isolated V8 VM | `Worker.create({ workflowsPath: require.resolve('./workflows') })` or prebuilt `workflowBundle` | [`sdk-typescript/packages/workflow/src/workflow.ts`](https://github.com/temporalio/sdk-typescript/blob/main/packages/workflow/src/workflow.ts), [`packages/worker/src/worker.ts`](https://github.com/temporalio/sdk-typescript/blob/main/packages/worker/src/worker.ts) |
| **Python** | `@workflow.defn` class with `@workflow.run async def run(self, ...)` (optional `@workflow.init`) | Class name | Yes (`self` instance per run) | `Worker(client, task_queue=..., workflows=[MyWorkflow])` | [`sdk-python/README.md`](https://github.com/temporalio/sdk-python/blob/main/README.md), [`temporalio/workflow/_definition.py`](https://github.com/temporalio/sdk-python/blob/main/temporalio/workflow/_definition.py) |
| **Java** | `@WorkflowInterface` interface + `@WorkflowMethod` + impl class (optional `@WorkflowInit` constructor) | Simple interface name (or method name) | Yes (new impl instance per run) | `worker.registerWorkflowImplementationTypes(MyWorkflowImpl.class)` or factory | [`sdk-java/temporal-sdk/src/main/java/io/temporal/workflow/WorkflowInterface.java`](https://github.com/temporalio/sdk-java/blob/main/temporal-sdk/src/main/java/io/temporal/workflow/WorkflowInterface.java) |
| **.NET** | `[Workflow]` class (or interface) with `[WorkflowRun]` method + optional `[WorkflowInit]` ctor | Class name (strips leading `I` on interface) | Yes (instance per run) | `new TemporalWorkerOptions("q").AddWorkflow<MyWorkflow>()` | [`sdk-dotnet/src/Temporalio/Workflows/WorkflowAttribute.cs`](https://github.com/temporalio/sdk-dotnet/blob/main/src/Temporalio/Workflows/WorkflowAttribute.cs) |
| **PHP** | `#[WorkflowInterface]` interface/class + `#[WorkflowMethod]` returning `\Generator` | Unqualified class/method name or `name:` attr | Yes (instance per run) | `$worker->registerWorkflowTypes(MyWorkflow::class)` | [`sdk-php/src/Workflow/WorkflowInterface.php`](https://github.com/temporalio/sdk-php/blob/main/src/Workflow/WorkflowInterface.php), [`src/Worker/Worker.php`](https://github.com/temporalio/sdk-php/blob/main/src/Worker/Worker.php) |
| **Ruby** | Subclass of `Temporalio::Workflow::Definition` implementing `def execute(...)` | Unqualified class name (or `workflow_name`) | Yes (instance per run) | `Temporalio::Worker.new(client:, task_queue:, workflows: [MyWorkflow])` | [`sdk-ruby/temporalio/lib/temporalio/workflow/definition.rb`](https://github.com/temporalio/sdk-ruby/blob/main/temporalio/lib/temporalio/workflow/definition.rb) |
| **Rust** | `#[workflow]` struct + `#[workflow_methods]` impl with `#[run]` (optional `#[init]` or `Default`) | Struct name (overridable via `#[run(name = "...")]`) | Yes (`Self` behind `ctx.state(...)` / `&mut self` in sync handlers) | `WorkerOptions::new("q").register_workflow::<MyWorkflow>()?` | [`sdk-rust/crates/macros/src/lib.rs`](https://github.com/temporalio/sdk-rust/blob/main/crates/macros/src/lib.rs), [`crates/sdk/examples/hello_world/workflows.rs`](https://github.com/temporalio/sdk-rust/blob/main/crates/sdk/examples/hello_world/workflows.rs) |

**Why the split between functions (Go, TS) and classes/structs (Java, PHP, Python, .NET, Ruby, Rust)?**
- **Go & TypeScript** use functions because workflows register signal/query/update handlers dynamically against closure-captured local variables (`workflow.SetQueryHandler`, `setHandler(mySignal, ...)`). TypeScript explicitly rejected factory objects in its 3rd API revision (`temporalio/proposals/typescript/workflow-api.md`) to avoid verbose wrapper types and enable reusable functional components.
- **Python, Java, .NET, PHP, Ruby, and Rust** use a class/struct per workflow because co-locating `run`, `signal`, `query`, and `update` methods on a stateful object gives: (1) static handler discovery at worker registration time, (2) typed client handles (`handle.query(MyWorkflow.get_counter)` / `WorkflowHandle<MyWorkflow>`), and (3) in Rust, compile-time enforcement of read-only queries (`&self, &WorkflowContextView`) vs mutating handlers (`&mut self, &mut SyncWorkflowContext<Self>`) (`sdk-rust/crates/workflow/src/workflows.rs`).

#### Concrete Workflow Declaration Snippets (All 8 Official SDKs)

```go
// Go (temporalio/sdk-go)
func GreetingWorkflow(ctx workflow.Context, name string) (string, error) {
    ctx = workflow.WithActivityOptions(ctx, workflow.ActivityOptions{
        StartToCloseTimeout: 10 * time.Second,
    })
    var result string
    err := workflow.ExecuteActivity(ctx, Greet, name).Get(ctx, &result)
    return result, err
}
```

```ts
// TypeScript (temporalio/sdk-typescript)
import { proxyActivities } from '@temporalio/workflow';
import type * as activities from './activities';

const { greet } = proxyActivities<typeof activities>({
  startToCloseTimeout: '10 seconds',
});

export async function greetingWorkflow(name: string): Promise<string> {
  return await greet(name);
}
```

```python
# Python (temporalio/sdk-python)
from datetime import timedelta
from temporalio import workflow

with workflow.unsafe.imports_passed_through():
    from .activities import greet

@workflow.defn
class GreetingWorkflow:
    @workflow.run
    async def run(self, name: str) -> str:
        return await workflow.execute_activity(
            greet, name, start_to_close_timeout=timedelta(seconds=10)
        )
```

```java
// Java (temporalio/sdk-java)
@WorkflowInterface
public interface GreetingWorkflow {
  @WorkflowMethod
  String getGreeting(String name);
}

public class GreetingWorkflowImpl implements GreetingWorkflow {
  private final GreetingActivities activities = Workflow.newActivityStub(
      GreetingActivities.class,
      ActivityOptions.newBuilder().setStartToCloseTimeout(Duration.ofSeconds(10)).build());

  @Override
  public String getGreeting(String name) {
    return activities.composeGreeting(name);
  }
}
```

```csharp
// .NET (temporalio/sdk-dotnet)
[Workflow]
public class GreetingWorkflow
{
    [WorkflowRun]
    public async Task<string> RunAsync(string name) =>
        await Workflow.ExecuteActivityAsync(
            (GreetingActivities act) => act.ComposeGreeting(name),
            new() { StartToCloseTimeout = TimeSpan.FromSeconds(10) });
}
```

```php
// PHP (temporalio/sdk-php)
#[WorkflowInterface]
class GreetingWorkflow
{
    private $activities;

    public function __construct()
    {
        $this->activities = Workflow::newActivityStub(
            GreetingActivitiesInterface::class,
            ActivityOptions::new()->withStartToCloseTimeout(CarbonInterval::seconds(10))
        );
    }

    #[WorkflowMethod]
    public function greet(string $name): \Generator
    {
        return yield $this->activities->composeGreeting($name);
    }
}
```

```ruby
# Ruby (temporalio/sdk-ruby)
class GreetingWorkflow < Temporalio::Workflow::Definition
  def execute(name)
    Temporalio::Workflow.execute_activity(
      SayHelloActivity,
      name,
      start_to_close_timeout: 10
    )
  end
end
```

```rust
// Rust (temporalio/sdk-rust — crates/sdk/examples/hello_world/workflows.rs)
#[workflow]
#[derive(Default)]
pub struct HelloWorldWorkflow;

#[workflow_methods]
impl HelloWorldWorkflow {
    #[run]
    pub async fn run(ctx: &mut WorkflowContext<Self>, name: String) -> WorkflowResult<String> {
        let greeting = ctx
            .execute_activity(
                GreetingActivities::greet,
                name,
                ActivityOptions::start_to_close_timeout(Duration::from_secs(10)),
            )
            .await?;
        Ok(greeting)
    }
}
```

---

### 1.2 Deep Dive: Activity Declaration & Invocation (Evaluating Manual `ActivityRef<Req, Resp>`)

> **Core finding:** **Zero of Temporal's 8 official SDKs use hand-written `ActivityRef<Req, Resp>` constants with manual string names as their primary developer experience.** Every SDK treats manual string-keyed descriptors (`UntypedActivity::new("name")`, `Workflow.newUntypedActivityStub`, `execute_activity("name", ...)`) strictly as a **secondary escape hatch** for polyglot / cross-language or dynamically named activities.

Every Temporal SDK must balance **four inherent tensions** in activity invocation:
1. **Contract coupling without duplicate strings:** The workflow caller and the worker registering the activity must agree on activity name, input type(s), and return type — ideally enforced by the compiler.
2. **Per-call `ActivityOptions` overrides:** Workflows routinely need different `StartToCloseTimeout`, `RetryPolicy`, `TaskQueue`, `HeartbeatTimeout`, `CancellationType`, or `Summary` per call site.
3. **Async / concurrent execution handles:** Workflows must be able to kick off $N$ activities in parallel (`select` / `join` / `Promise.all` / fan-out) and optionally cancel individual handles.
4. **Workflow-vs-activity dependency isolation:** Workflow modules/crates/bundles must NOT pull heavy or non-deterministic activity dependencies (DB drivers, HTTP clients, native SDKs, host I/O) into the workflow's sandbox, bundle, or capability set.

#### How All 8 Official SDKs Solve the 4 Activity Tensions

| SDK | Declaration Pattern | Primary Invocation Pattern | (1) Zero Duplicate Strings / Contract Match | (2) Per-Call `ActivityOptions` | (3) Async / Concurrent Handles | (4) Workflow ↔ Activity Isolation |
|---|---|---|---|---|---|---|
| **Go** | Standalone `func(ctx, ...) (R, error)` or struct method `func (a *Acts) Foo(ctx, ...) (R, error)` | `workflow.ExecuteActivity(ctx, fn, args...)` (returns `workflow.Future`) | **Runtime reflection** on function pointer (`runtime.FuncForPC`) — no duplicate strings, though arg/return types are `any` (checked dynamically via `Get(ctx, &out)`). | Attached to `ctx` via `workflow.WithActivityOptions(ctx, ao)` or `workflow.WithTaskQueue(ctx, q)` before each call (`sdk-go/workflow/workflow.go#L255-L270`). | **Always handle-first:** `ExecuteActivity` immediately returns a `workflow.Future`; block via `.Get(ctx, &out)` or multiplex via `workflow.NewSelector(ctx)`. | **Nil struct pointer trick** (`var a *Activities; workflow.ExecuteActivity(ctx, a.Activity1)`) avoids constructing the struct or injecting DB/HTTP deps, though Go still imports the Go package (`sdk-go/workflow/workflow.go#L279-L290`). Cross-package isolation uses a thin stub package or string names. |
| **Rust** | `#[activities] impl MyActs { #[activity] async fn foo(ctx: ActivityContext, x: T) -> Result<R, ActivityError> }` | `ctx.execute_activity(MyActs::foo, x, opts).await?` | **Zero-sized marker item** generated by `#[activities]` implementing `ActivityDefinition<Input = T, Output = R>` (`crates/common-wasm/src/activity_definition.rs`). Worker registers `register_activities(MyActs)`. Compile-time checked! | Explicit 3rd argument `ActivityOptions` on every call (`ActivityOptions::start_to_close_timeout(...)`). | **Future IS the handle:** `ctx.execute_activity(...)` is NOT `async fn`; it synchronously schedules and returns `impl CancellableFuture<Output = Result<AD::Output, ActivityExecutionError>>` (`crates/workflow/src/workflow_context.rs#L2075-L2092`). `start_activity` was explicitly **deprecated** in favor of `execute_activity`! Combine via `join!`, `join_all`, `select!`. | **`#[activity_definitions]` macro** (`crates/macros/src/lib.rs#L58-L66`) declares signature-only `unimplemented!()` stubs in a pure WASM-compatible workflow/contracts crate, while the worker crate implements them with `#[activities]` + Tokio/IO. `UntypedActivity::new("name")` exists for polyglot calls. |
| **TypeScript** | Exported plain async functions in `activities.ts` (registered as object map `{ ...activities }`) | `const { greet } = proxyActivities<typeof activities>(opts); await greet(name);` | **TypeScript `typeof` + JS `Proxy`** (`packages/workflow/src/workflow.ts#L741-L775`). Property name on proxy = activity name; compile-time types inferred directly from activity exports (or shared TS `interface`). | Originally required creating a second proxy; **TS SDK explicitly added `.executeWithOptions(overrideOpts, [args])`** directly onto every proxied activity function (`workflow.ts#L765-L774`)! | **Native `Promise<T>`:** Calling `greet(name)` immediately schedules and returns a `Promise<string>`; `await` directly or fan out with `Promise.all([...])` / `Promise.race([...])`. | **`import type * as activities from './activities'`** — TypeScript erases `import type` at compile time, so the Webpack workflow bundler **never pulls activity code or Node.js modules into the V8 isolate**. |
| **Java** | `@ActivityInterface` interface (methods = activities) + concrete impl class registered on `Worker` | `MyActs acts = Workflow.newActivityStub(MyActs.class, opts); acts.greet(name);` | **Shared Java interface + JDK dynamic proxy** (`ActivityInterface.java`, `Workflow.java#L64-L99`). Both workflow stub and worker impl implement the exact same interface — compile-time contract match, zero strings. | Stub-level default `ActivityOptions` PLUS optional `Map<String, ActivityOptions>` per-method overrides (`Workflow.newActivityStub(cls, defaultOpts, perMethodMap)`), or create a second stub with different options. | **Sync proxy + `Async.function` wrapper:** Direct calls block the cooperative `WorkflowThread`; concurrent calls wrap method references with `Promise<R> p = Async.function(acts::greet, name)` (`Async.java#L24-L40`), combined via `Promise.allOf` / `Promise.anyOf`. | **Interface vs Impl separation:** Put `@ActivityInterface` in a pure contracts module; workflow depends only on the interface, worker depends on the impl (with Spring/JDBC/HTTP). |
| **.NET** | `[Activity]` attribute on static or instance methods (class or interface) | `await Workflow.ExecuteActivityAsync((MyActs a) => a.Greet(name), opts)` | **C# Expression Trees** (`Expression<Func<TActivity, Task<TResult>>>`, `Workflow.cs#L486-L560`). `ExpressionUtil.ExtractCall` parses the lambda AST to extract method name + args at runtime with **full compile-time type checking** and zero `Ref` constants! | Explicit 2nd argument `ActivityOptions` (`new() { StartToCloseTimeout = ... }`) on every call. | **Native `Task<T>`:** `ExecuteActivityAsync` returns `Task<TResult>` immediately; `await` directly or combine with `Workflow.WhenAllAsync` / `Workflow.WhenAnyAsync`. | **Interface expression lambdas** (`(IMyActs a) => a.Greet(name)`) decouple workflows from concrete activity implementations (and static methods work directly without instantiation). |
| **Python** | `@activity.defn` on free functions or class methods | `await workflow.execute_activity(greet, arg, start_to_close_timeout=...)` (or `execute_activity_method`) | **Direct function/method reference** carrying decorator metadata (`@activity.defn`). Mypy/Pyright overloads check single-arg input/output types (`temporalio/workflow/_activities.py`). | Keyword arguments on every call (`start_to_close_timeout=...`, `retry_policy=...`, `task_queue=...`). | **Split `start_activity` vs `execute_activity`:** `start_activity(...)` returns `ActivityHandle` (a subclass of `asyncio.Task`) for `asyncio.gather` / `asyncio.wait` / `.cancel()`; `execute_activity(...)` awaits it immediately. | **`with workflow.unsafe.imports_passed_through():`** tells the Python sandbox not to re-execute activity module imports inside the sandbox, OR define a `Protocol`/ABC stub. |
| **PHP** | `#[ActivityInterface]` interface + `#[ActivityMethod]` + concrete impl registered on `Worker` | `$acts = Workflow::newActivityStub(MyActs::class, $opts); yield $acts->greet($name);` | **Shared PHP interface + proxy stub** (`Workflow.php#L1000-L1028`, `ActivityInterface.php`). Compile-time / Psalm checked against the interface. | Stub-level `ActivityOptions` (or `newUntypedActivityStub` / separate stub instance per options profile). | **Always Promise-returning:** Stub methods return ReactPHP `PromiseInterface`; `yield $p` awaits, or collect promises into `yield Promise::all([...])` / `Promise::race([...])`. | **Interface vs Impl separation** (same as Java: workflow depends only on the `#[ActivityInterface]` PHP interface, worker registers the implementation class). |
| **Ruby** | Subclass of `Temporalio::Activity::Definition` implementing `def execute(...)` | `Workflow.execute_activity(SayHelloActivity, arg, start_to_close_timeout: 10)` | **Class object reference** (`SayHelloActivity`), registered as `Worker.new(..., activities: [SayHelloActivity])` (`sdk-ruby/README.md#L628`). | Keyword arguments on every `execute_activity` call (`start_to_close_timeout:`, `retry_policy:`, etc.). | **Blocking call + `Workflow::Future.new`:** `execute_activity` blocks the current fiber; wrap in `Workflow::Future.new { Workflow.execute_activity(...) }` and join via `Future.all_of` / `Future.any_of` (`sdk-ruby/README.md#L770-L790`). | Ruby has no static separation enforcement; users can pass a lightweight stub class or string/symbol name (`Workflow.execute_activity(:say_hello, ...)`). |

#### Why `.NET` Abandoned Manual `Ref` Constants (A Direct Cautionary Precedent for Blood)

In `temporalio/proposals/dotnet/sdk-phase-1.md` (lines 970–1030) and `sdk-phase-2.md` (lines 84–116), the .NET SDK team initially proposed generating/creating static `Ref` fields on activity and workflow classes:

```csharp
// What .NET ORIGINALLY proposed (and REJECTED before GA):
public class Activities {
    public static readonly Activities Ref = ActivityRefs.Create<Activities>();
    [Activity] public string CreateGreeting(GreetingInfo info) => ...;
}
// Caller:
await Workflow.ExecuteActivityAsync(Activities.Ref.CreateGreeting, arg, opts);
```

Before shipping, `.NET` replaced `Activities.Ref` with C# Expression Trees (`Workflow.ExecuteActivityAsync((Activities act) => act.CreateGreeting(arg), opts)` in `src/Temporalio/Workflows/Workflow.cs#L542-L550`) because:
1. Requiring users to declare a separate `Ref` artifact alongside every activity/workflow definition adds pure boilerplate that drifts or feels unidiomatic.
2. Method references alone struggled with multi-arg signatures and workflow-scoped type safety (e.g., preventing sending Workflow A's signal to Workflow B's handle).

#### How Rust's `#[activities]` + `#[activity_definitions]` Solves All 4 Tensions in a Compiled Systems Language

Rust faces almost the exact same constraints as Blood: static compilation, no runtime reflection, strict isolation goals (WASM workflow crates cannot depend on Tokio/database crates), and explicit per-call `ActivityOptions` + concurrency. Look at how `temporalio/sdk-rust` actually solved it:

```rust
// Shared pure contracts crate (WASM-safe, zero Tokio/IO deps):
// crates/macros/src/lib.rs#L58-L66
pub struct BillingActivities;

#[activity_definitions]
impl BillingActivities {
    #[activity]
    pub async fn charge_card(req: ChargeRequest) -> Result<Receipt, ActivityError> {
        unimplemented!() // marker struct BillingActivities::charge_card generated!
    }
}

// Workflow crate: direct typed call with per-call options AND handle-first Future:
let f1 = ctx.execute_activity(BillingActivities::charge_card, req1, opts1);
let f2 = ctx.execute_activity(BillingActivities::charge_card, req2, opts2);
let (r1, r2) = temporalio_sdk::workflows::join!(f1, f2);
```

Meanwhile, **TypeScript** (`proxyActivities` + `.executeWithOptions`) and **Java** (`@ActivityInterface` + `newActivityStub` + `Async.function`) show the **service-proxy pattern**:
- **Pros of service proxy:** Call sites read like ordinary method calls (`activities.charge_card(req)?`), zero string names, natural fit for interface/service-oriented languages (Java, PHP, TypeScript, and Blood `service`s!).
- **Cons of pure service proxy alone:** Per-call `ActivityOptions` overrides and concurrent handles (`start_activity` -> handle -> `select`/`join`) become awkward unless the SDK ALSO provides a per-call override mechanism (like TypeScript's `.executeWithOptions` or Java's `Async.function` + per-method options map) OR generates both a direct proxy layer and typed descriptor/handle methods from a single declaration.

---

### 1.3 Determinism Enforcement Mechanism

| SDK | Execution Engine | Determinism Enforcement Mechanism | Strengths | Known Trade-offs / Failure Modes | Primary Source |
|---|---|---|---|---|---|
| **Go** | Native Go replay + cooperative `workflow.Go` goroutines (one goroutine runs at a time per workflow task) | Replay history matching + optional **`workflowcheck`** static analyzer (detects `time.Now`, `rand`, map iteration, raw `go` statements, channels) | Zero runtime overhead; full native Go performance | Static analyzer is opt-in; easy to accidentally iterate a Go `map` or spawn a raw goroutine | [`sdk-go/internal/internal_workflow.go`](https://github.com/temporalio/sdk-go/blob/main/internal/internal_workflow.go), `docs.temporal.io/develop/go/core-application#workflow-logic-requirements` |
| **TypeScript** | `sdk-core` activations + Node `vm` V8 context (`ReusableVMWorkflowCreator`) | **Full V8 Isolate Sandbox:** Webpack bundles workflow code; globals (`Date`, `Math.random`, `setTimeout`, `WeakRef`) are replaced or removed; `globalThis` swapped per run via property descriptor bags | Strongest runtime isolation among dynamic languages; catches most accidental I/O at bundle or run time | Webpack build step; bundle size pressure (why Protobuf isn't in default converter); Bun/Node VM quirks (`reusable-vm.ts#L60-L95`) | [`sdk-typescript/packages/worker/src/workflow/reusable-vm.ts`](https://github.com/temporalio/sdk-typescript/blob/main/packages/worker/src/workflow/reusable-vm.ts), [`proposals/typescript/sources-of-non-determinism.md`](https://github.com/temporalio/proposals/blob/main/typescript/sources-of-non-determinism.md) |
| **Python** | `sdk-core` activations + custom deterministic `asyncio` event loop | **Python Workflow Sandbox:** Custom importer (`_importer.py`) `exec`s workflow modules per run + restriction proxy objects (`_restrictions.py`) intercept restricted stdlib calls (`open`, `os.environ`, `datetime.now`, `random`) | Catches accidental global state mutation and stdlib I/O without requiring a separate bundler | Confusing "passthrough module" rules (`imports_passed_through`); C extensions & Pydantic/ORM imports break or slow down replay unless passed through; explicitly documented as "best-effort, not foolproof" (`sdk-python/README.md#L1113`) | [`sdk-python/temporalio/worker/workflow_sandbox/_importer.py`](https://github.com/temporalio/sdk-python/blob/main/temporalio/worker/workflow_sandbox/_importer.py), [`README.md#L1107-L1145`](https://github.com/temporalio/sdk-python/blob/main/README.md) |
| **Java** | Native Java `DeterministicRunnerImpl` + cooperative `WorkflowThread` pool (single active thread at a time) | Cooperative scheduler + thread-local `WorkflowThreadMarker` checks + deadlock detector; **no classloader sandbox**; static checks via IDE/plugins | Natural synchronous Java code style; full JVM ecosystem | Shared static mutable state and direct `System.currentTimeMillis()` / `Thread.sleep` are not blocked at compile time | [`sdk-java/.../internal/sync/DeterministicRunnerImpl.java`](https://github.com/temporalio/sdk-java/blob/main/temporal-sdk/src/main/java/io/temporal/internal/sync/DeterministicRunnerImpl.java) |
| **.NET** | `sdk-core` activations + `WorkflowInstance` implementing a custom single-threaded `TaskScheduler` | **Custom `TaskScheduler` + `EventListener` + Roslyn Analyzer (`Temporalio.Analyzers`):** Runtime verifies all workflow tasks execute on the workflow `TaskScheduler` (rejecting thread-pool escapes); Roslyn analyzer warns at compile time on `DateTime.Now`, `Task.Delay`, `Guid.NewGuid`, `Random` | Native `async`/`await` + `Task` + `System.Threading.Tasks.Dataflow`; zero sandbox serialization tax; strong IDE diagnostics | No .NET Core `AppDomain` sandbox (`dotnet/sdk-phase-2.md#L196`); static mutable fields remain possible | [`sdk-dotnet/src/Temporalio/Worker/WorkflowInstance.cs`](https://github.com/temporalio/sdk-dotnet/blob/main/src/Temporalio/Worker/WorkflowInstance.cs), [`proposals/dotnet/sdk-phase-2.md#L184-L200`](https://github.com/temporalio/proposals/blob/main/dotnet/sdk-phase-2.md) |
| **PHP** | RoadRunner Go worker + PHP worker pool + `Generator` cooperative coroutine scheduler (`Process.php`) | Cooperative `yield` scheduler + deterministic `Workflow::now()` / `sideEffect()`; **no PHP sandbox** | Fits PHP's request/worker process model cleanly via RoadRunner | No static or runtime sandbox preventing `time()`, `rand()`, or direct cURL inside a workflow | [`sdk-php/src/Internal/Workflow/Process/Process.php`](https://github.com/temporalio/sdk-php/blob/main/src/Internal/Workflow/Process/Process.php), [`proposals/php/php-rr-sdk.md`](https://github.com/temporalio/proposals/blob/main/php/php-rr-sdk.md) |
| **Ruby** | `sdk-core` activations + `WorkflowExecutor::ThreadPool` + custom `Fiber::Scheduler` | **Per-thread `TracePoint` illegal-call tracer** (intercepts disallowed `:call` events like `Time.now`, `IO`, `Random` while a workflow activation runs on that thread). *Note: Ractor isolation was planned in `proposals/ruby/sdk-phase-2.md` but could not ship because `google-protobuf` is not Ractor-safe (`sdk-ruby/README.md#L1488-L1493`).* | Thread-scoped tracing has zero impact outside workflow threads; natural blocking Ruby syntax via Fibers | Cannot isolate shared Ruby constants/globals without Ractors; `TracePoint` has runtime check overhead | [`sdk-ruby/temporalio/lib/temporalio/worker/workflow_executor/thread_pool.rb`](https://github.com/temporalio/sdk-ruby/blob/main/temporalio/lib/temporalio/worker/workflow_executor/thread_pool.rb), [`sdk-ruby/README.md#L1488-L1493`](https://github.com/temporalio/sdk-ruby/blob/main/README.md) |
| **Rust** | `sdk-core` activations + single-threaded custom Future executor (`workflow_future.rs`) | **Capability-typed contexts** (`WorkflowContext`, `SyncWorkflowContext`, `WorkflowContextView`) + deterministic `select!` (`select_biased!`) & `join!` + **experimental WASM sandbox** (`WasmWorkflowComponent` via Wasmtime Component Model, `workflow_wasm.rs`) | Zero-cost native execution; `WorkflowContextView` proves query/validator immutability at compile time; WASM sandbox gives hermetic isolation when enabled | Native Rust still permits `std::time::SystemTime::now()` or `std::fs` unless compiled to the WASM component target | [`sdk-rust/crates/workflow/src/workflows.rs`](https://github.com/temporalio/sdk-rust/blob/main/crates/workflow/src/workflows.rs), [`crates/sdk/src/workflow_wasm.rs`](https://github.com/temporalio/sdk-rust/blob/main/crates/sdk/src/workflow_wasm.rs) |

---

### 1.4 Data Serialization (`DataConverter`, `PayloadConverter`, `PayloadCodec`, `FailureConverter`)

Across every Temporal SDK, users **"just pass a struct/value and it happens"** because operational APIs (`execute_activity`, `start_workflow`, `signal`, `query`, `update`) accept native language values and delegate transparently to a **3-layer `DataConverter` pipeline** (plus optional experimental `ExternalStorage` for large-payload claim-check offloading):

```mermaid
flowchart LR
    APP["User Value / Struct\n(or TransferType)"]
    PC["1. PayloadConverter (Sync, IN Sandbox)\nObject <-> Payload\nComposite chain by encoding metadata"]
    CODEC["2. PayloadCodec (Async, OUTSIDE Sandbox)\nPayload[] <-> Payload[]\nEncryption / KMS / Compression"]
    EXT["3. ExternalStorage (Optional, Async)\nLarge Payload <-> Reference Claim"]
    WIRE["Temporal Server / History\n(protobuf common.v1.Payloads)"]

    APP -->|"to_payload"| PC
    PC -->|"encode"| CODEC
    CODEC -->|"store if >= threshold"| EXT
    EXT --> WIRE

    WIRE -->|"retrieve"| EXT
    EXT -->|"decode"| CODEC
    CODEC -->|"from_payload"| PC
    PC --> APP
```

#### Why the Boundary Between `PayloadConverter` and `PayloadCodec` Is Architectural

- **`PayloadConverter` runs synchronously inside the workflow sandbox/context** (`sdk-typescript/packages/common/src/converter/payload-converter.ts#L10-L13`). It MUST be deterministic, pure, and fast — mapping native values to `common.v1.Payload { metadata: {"encoding": ...}, data: bytes }`.
- **`PayloadCodec` runs asynchronously OUTSIDE the workflow sandbox** (at the worker/client boundary before activations enter workflow code and after commands leave). This allows codecs to make network calls (AWS KMS, HashiCorp Vault, key rotation) without violating workflow determinism.
- **`FailureConverter`** converts between native errors/exceptions and `failure.v1.Failure`. By default, `message` and `stack_trace` remain plaintext for Web UI debugging while `details` pass through `PayloadConverter`; setting `encode_common_attributes = true` moves `message` and `stack_trace` into `encoded_attributes` so the `PayloadCodec` encrypts them too.
- **`SerializationContext`** (`WorkflowSerializationContext { namespace, workflow_id }`, `ActivitySerializationContext { namespace, workflow_id, activity_type, ... }`) lets custom converters/codecs pick per-workflow or per-namespace encryption keys without leaking context through user APIs.

#### Default `PayloadConverter` Chain Across All 8 Official SDKs

The encoding order is an explicit cross-SDK invariant verified by `temporalio/features/features/data_converter/*` (`binary`, `binary_protobuf`, `codec`, `empty`, `failure`, `json`, `json_protobuf`, `transfer_types`):

| Priority | Metadata `encoding` | Go | Java | .NET | Python | PHP | Ruby | TypeScript | Rust |
|---|---|---|---|---|---|---|---|---|---|
| 1 | `binary/null` | `NilPayloadConverter` | `NullPayloadConverter` | `BinaryNullConverter` | `BinaryNullPayloadConverter` | `NullConverter` | `BinaryNull` | `UndefinedPayloadConverter` | `()` via Serde/Null (or `UseWrappers`) |
| 2 | `binary/plain` | `ByteSlicePayloadConverter` | `ByteArrayPayloadConverter` | `BinaryPlainConverter` | `BinaryPlainPayloadConverter` | `BinaryConverter` | `BinaryPlain` | `BinaryPayloadConverter` (`Uint8Array`) | Wrapper / custom `PayloadConverter` |
| 3 | `json/protobuf` | `ProtoJSONPayloadConverter` | `ProtobufJsonPayloadConverter` | `JsonProtoConverter` | `JSONProtoPayloadConverter` | `ProtoJsonConverter` | `JSONProtobuf` | *Opt-in* (`DefaultPayloadConverterWithProtobufs`) | *Planned* (`TODO` in `data_converters.rs#L305`) |
| 4 | `binary/protobuf` | `ProtoPayloadConverter` | `ProtobufPayloadConverter` | `BinaryProtoConverter` | `BinaryProtoPayloadConverter` | `ProtoConverter` | `BinaryProtobuf` | *Opt-in* (`DefaultPayloadConverterWithProtobufs`) | `ProstSerializable<T>` (`UseWrappers`) |
| 5 | `json/plain` | `JSONPayloadConverter` | `JacksonJsonPayloadConverter` | `JsonPlainConverter` (`System.Text.Json`) | `JSONPlainPayloadConverter` | `JsonConverter` | `JSONPlain` | `JsonPayloadConverter` | `SerdeJsonPayloadConverter` (blanket `serde::Serialize`/`DeserializeOwned`) |

> **Why `json/protobuf` precedes `binary/protobuf`:** As explicitly documented in `sdk-go/converter/default_data_converter.go#L11-L15` and `sdk-dotnet/src/Temporalio/Converters/DefaultPayloadConverter.cs#L42-L47`, both match protobuf messages on serialization, so putting `json/protobuf` first makes protobuf payloads human-readable in the Temporal Web UI by default while still allowing `binary/protobuf` payloads sent by other SDKs/services to deserialize cleanly via their `encoding` metadata key!
>
> **How static languages without runtime reflection achieve "just pass a struct" (Rust's lessons for Blood):**
> - In `sdk-rust/crates/common-wasm/src/data_converters.rs`:
>   1. `TemporalSerializable` / `TemporalDeserializable` traits have a blanket impl for all `serde::Serialize` / `serde::de::DeserializeOwned` types via `erased_serde` (`L831-L855`).
>   2. `PayloadConverter::default()` is `Composite([UseWrappers, serde_json()])` (`L308-L314`), so wrapper types like `ProstSerializable<T>` (`L924`) or `RawValue` (`L552`) short-circuit before JSON.
>   3. Multi-argument interoperability with multi-arg SDKs (Go/Java/TS/Python) uses generated tuple-like wrappers `MultiArg2<A, B>` … (`impl_multi_args!`, `L998-L1006`) overriding `to_payloads` / `from_payloads`.
>   4. Non-Serde domain types use `#[derive(TemporalTransfer)]` (`crates/macros/src/lib.rs#L179-L234`) matching the cross-SDK `features/data_converter/transfer_types` pattern (also implemented in Go, Java, Python, TypeScript).

---

### 1.5 Client & `WorkflowHandle`

| SDK | Client Creation & EnvConfig | Start vs Execute Workflow | Typed Handle Retrieval | Update-with-Start | Primary Source |
|---|---|---|---|---|---|
| **Go** | `client.Dial(client.Options{...})` (`envconfig.LoadDefaultClientOptions()`) | `c.ExecuteWorkflow(ctx, opts, MyWf, args...)` -> `WorkflowRun` (call `.Get(ctx, &res)`) | `c.GetWorkflow(ctx, wfID, runID)` -> `WorkflowRun` | `c.UpdateWithStartWorkflow(ctx, opts)` | [`sdk-go/client/client.go`](https://github.com/temporalio/sdk-go/blob/main/client/client.go) |
| **TypeScript** | `await Connection.connect(...)` + `new Client({ connection })` | `client.workflow.start(myWf, opts)` -> `WorkflowHandleWithFirstExecutionRunId`; `client.workflow.execute(...)` -> `Promise<R>` | `client.workflow.getHandle<typeof myWf>(wfID)` | `client.workflow.executeUpdateWithStart(...)` / `startUpdateWithStart(...)` | [`sdk-typescript/packages/client/src/workflow-client.ts`](https://github.com/temporalio/sdk-typescript/blob/main/packages/client/src/workflow-client.ts) |
| **Python** | `await Client.connect("localhost:7233")` (`ClientConfig.load_client_connect_config()`) | `await client.start_workflow(MyWf.run, arg, id=..., task_queue=...)` -> `WorkflowHandle`; `await client.execute_workflow(...)` -> `R` | `client.get_workflow_handle_for(MyWf.run, wf_id)` | `client.execute_update_with_start_workflow(...)` | [`sdk-python/temporalio/client/_client.py`](https://github.com/temporalio/sdk-python/blob/main/temporalio/client/_client.py) |
| **Java** | `WorkflowServiceStubs.newServiceStubs(...)` + `WorkflowClient.newInstance(service, opts)` | `MyWf stub = client.newWorkflowStub(MyWf.class, opts); stub.run(arg)` (blocking) or `WorkflowClient.start(stub::run, arg)` | `client.newWorkflowStub(MyWf.class, wfID)` (or `newUntypedWorkflowStub`) | `WorkflowClient.executeUpdateWithStart(...)` | [`sdk-java/.../client/WorkflowClient.java`](https://github.com/temporalio/sdk-java/blob/main/temporal-sdk/src/main/java/io/temporal/client/WorkflowClient.java) |
| **.NET** | `await TemporalClient.ConnectAsync(new("localhost:7233"))` (`ClientEnvConfig.LoadClientConnectOptions()`) | `await client.StartWorkflowAsync((MyWf wf) => wf.RunAsync(arg), opts)` -> `WorkflowHandle<MyWf, R>`; `ExecuteWorkflowAsync(...)` | `client.GetWorkflowHandle<MyWf, R>(wfID)` | `client.ExecuteUpdateWithStartWorkflowAsync(...)` | [`sdk-dotnet/src/Temporalio/Client/TemporalClient.cs`](https://github.com/temporalio/sdk-dotnet/blob/main/src/Temporalio/Client/TemporalClient.cs) |
| **PHP** | `WorkflowClient::create(ServiceClient::create('localhost:7233'))` | `$wf = $client->newWorkflowStub(MyWf::class, opts); $run = $client->start($wf, $arg);` | `$client->newRunningWorkflowStub(MyWf::class, $wfID)` | `$client->updateWithStart(...)` | [`sdk-php/src/Client/WorkflowClient.php`](https://github.com/temporalio/sdk-php/blob/main/src/Client/WorkflowClient.php) |
| **Ruby** | `Temporalio::Client.connect('localhost:7233', 'default')` (`EnvConfig::ClientConfig.load_client_connect_options`) | `client.start_workflow(MyWf, arg, id:, task_queue:)` -> `WorkflowHandle`; `client.execute_workflow(...)` | `client.workflow_handle(wf_id)` | `client.execute_update_with_start_workflow(...)` | [`sdk-ruby/temporalio/lib/temporalio/client.rb`](https://github.com/temporalio/sdk-ruby/blob/main/temporalio/lib/temporalio/client.rb) |
| **Rust** | `Connection::connect(conn_opts).await?` + `Client::new(conn, client_opts)?` (`ClientOptions::load_from_config(...)`) | `client.start_workflow(MyWf::run, arg, opts).await?` -> `WorkflowHandle<MyWf>` -> `handle.get_result(...).await?` | `client.get_workflow_handle::<MyWf>(wf_id)` | `start_update_with_start` / `execute_update_with_start` | [`sdk-rust/crates/sdk/examples/hello_world/starter.rs`](https://github.com/temporalio/sdk-rust/blob/main/crates/sdk/examples/hello_world/starter.rs), [`crates/client/src/workflow_handle.rs`](https://github.com/temporalio/sdk-rust/blob/main/crates/client/src/workflow_handle.rs) |

> **Cross-SDK Standard:** All modern SDKs implement Temporal's shared `all-sdk/external-client-configuration.md` (`TEMPORAL_ADDRESS`, `TEMPORAL_NAMESPACE`, `TEMPORAL_API_KEY`, `TEMPORAL_TLS_*`, `TEMPORAL_PROFILE`, TOML config files) and separate `start_workflow` (returns handle immediately) from `execute_workflow` (starts and awaits result).

---

### 1.6 Signals, Queries, Updates & Read-Only Validators

| SDK | Signal Definition & Handling | Query Definition & Handling | Update Definition & Handling | Update Validator (Read-Only Enforcement) | Primary Source |
|---|---|---|---|---|---|
| **Go** | `ch := workflow.GetSignalChannel(ctx, "name")` (channel-based; must drain before completion!) | `workflow.SetQueryHandler(ctx, "q", func(...) (R, error) {...})` | `workflow.SetUpdateHandlerWithOptions(ctx, "u", handler, UpdateHandlerOptions{Validator: fn})` | Runtime check: validator runs in read-only mode (cannot emit commands/block); mutating Go vars is not compiler-blocked | [`sdk-go/workflow/workflow.go#L460-L770`](https://github.com/temporalio/sdk-go/blob/main/workflow/workflow.go) |
| **TypeScript** | `const sig = defineSignal<[A]>('name'); setHandler(sig, (a) => {...})` | `const q = defineQuery<R, [A]>('q'); setHandler(q, (a) => ...)` | `const upd = defineUpdate<R, [A]>('u'); setHandler(upd, handler, { validator })` | Runtime check: validator throws to reject before history write; commands/blocking disallowed | [`sdk-typescript/packages/workflow/src/workflow.ts#L1431-L1585`](https://github.com/temporalio/sdk-typescript/blob/main/packages/workflow/src/workflow.ts) |
| **Python** | `@workflow.signal def/async def my_sig(self, arg)` | `@workflow.query def my_query(self, arg) -> R` (must be sync) | `@workflow.update def/async def my_upd(self, arg) -> R` | `@my_upd.validator def validate(self, arg)` (must be sync; runtime read-only guard prevents commands) | [`sdk-python/temporalio/workflow/_handlers.py`](https://github.com/temporalio/sdk-python/blob/main/temporalio/workflow/_handlers.py) |
| **Java** | `@SignalMethod void mySig(A arg)` on `@WorkflowInterface` | `@QueryMethod R myQuery(A arg)` | `@UpdateMethod R myUpdate(A arg)` | `@UpdateValidatorMethod(updateName = "myUpdate") void validate(A arg)` (runtime read-only check; throws exception to reject) | [`sdk-java/.../workflow/UpdateValidatorMethod.java`](https://github.com/temporalio/sdk-java/blob/main/temporal-sdk/src/main/java/io/temporal/workflow/UpdateValidatorMethod.java) |
| **.NET** | `[WorkflowSignal] Task MySigAsync(A arg)` | `[WorkflowQuery] R MyQuery(A arg)` (non-`Task`) | `[WorkflowUpdate] Task<R> MyUpdAsync(A arg)` | `[WorkflowUpdateValidator(nameof(MyUpdAsync))] void Validate(A arg)` (runtime read-only check) | [`sdk-dotnet/src/Temporalio/Workflows/`](https://github.com/temporalio/sdk-dotnet/tree/main/src/Temporalio/Workflows) |
| **PHP** | `#[SignalMethod] public function mySig(A $arg)` | `#[QueryMethod] public function myQuery(A $arg): R` | `#[UpdateMethod] public function myUpd(A $arg)` | `#[UpdateValidatorMethod(forUpdate: 'myUpd')] public function validate(A $arg): void` | [`sdk-php/src/Workflow/UpdateValidatorMethod.php`](https://github.com/temporalio/sdk-php/blob/main/src/Workflow/UpdateValidatorMethod.php) |
| **Ruby** | `workflow_signal def my_sig(arg)` | `workflow_query def my_query(arg)` | `workflow_update def my_upd(arg)` | `workflow_update_validator(:my_upd) def validate(arg)` (runtime read-only check) | [`sdk-ruby/temporalio/lib/temporalio/workflow/definition.rb`](https://github.com/temporalio/sdk-ruby/blob/main/temporalio/lib/temporalio/workflow/definition.rb) |
| **Rust** | `#[signal]` (sync `&mut self, &mut SyncWorkflowContext<Self>` or async `&mut WorkflowContext<Self>`) | `#[query] fn q(&self, ctx: &WorkflowContextView) -> R` (**compile-time read-only!**) | `#[update]` (sync or async) | `#[update_validator(my_upd)] fn val(&self, ctx: &WorkflowContextView, v: &T) -> Result<(), ...>` (**compile-time read-only!**) | [`sdk-rust/crates/sdk/examples/message_passing/workflows.rs`](https://github.com/temporalio/sdk-rust/blob/main/crates/sdk/examples/message_passing/workflows.rs) |

> **Architectural gem from Rust (`sdk-rust`):** Rust is the first official SDK to enforce query and update-validator read-only semantics **at compile time** via two distinct types: `&self` (immutable workflow state) + `&WorkflowContextView` (exposes only read-only metadata like `workflow_info()` and `headers()`, with zero command-emitting methods). Blood can match or surpass this using a read-only `WorkflowView` service or `&self` + `needs {}`!

---

### 1.7 Timers, Cancellation Scopes / Shielding, Concurrency & Patching

| SDK | Timers (`sleep` / `timer`) | Cancellation & Shielding (Cleanup) | Concurrency (`select` / `join` / `wait_condition`) | Patching / Safe Evolution |
|---|---|---|---|---|
| **Go** | `workflow.Sleep(ctx, d)` / `workflow.NewTimer(ctx, d)` | `ctx, cancel := workflow.WithCancel(ctx)`; cleanup via `disconnCtx, _ := workflow.NewDisconnectedContext(ctx)` | `workflow.Go(ctx, fn)`, `workflow.NewSelector(ctx)` (`AddFuture`/`AddReceive`/`Select`), `workflow.Await(ctx, pred)` / `AwaitWithTimeout` | `workflow.GetVersion(ctx, changeID, minVer, maxVer)` (integer version ranges) |
| **TypeScript** | `await sleep('10s')` | `CancellationScope.cancellable(fn)`, `CancellationScope.withTimeout(d, fn)`, cleanup via `await CancellationScope.nonCancellable(async () => ...)` | `Promise.all`, `Promise.race`, `await condition(() => pred, timeout?)` | `patched('id')` (bool) + `deprecatePatch('id')` |
| **Python** | `await asyncio.sleep(10)` (patched in sandbox) or `await workflow.sleep(10)` | `asyncio.Task.cancel()`; cleanup via `try: ... except CancelledError: await asyncio.shield(...)` or catching & running new activities outside canceled task | `asyncio.gather`, `asyncio.wait(FIRST_COMPLETED)`, `await workflow.wait_condition(lambda: pred, timeout=...)` | `workflow.patched("id")` + `workflow.deprecate_patch("id")` |
| **Java** | `Workflow.sleep(Duration)` / `Workflow.newTimer(Duration)` | `CancellationScope scope = Workflow.newCancellationScope(r); scope.cancel();`; cleanup via `Workflow.newDetachedCancellationScope(() -> ...).run()` | `Async.function` / `Async.procedure`, `Promise.allOf`, `Promise.anyOf`, `Workflow.await(timeout?, () -> pred)` | `Workflow.getVersion(changeId, minSupported, maxSupported)` |
| **.NET** | `await Workflow.DelayAsync(TimeSpan)` | `CancellationTokenSource.CreateLinkedTokenSource(Workflow.CancellationToken)`; cleanup via passing `CancellationToken.None` to cleanup activity options! | `Workflow.WhenAllAsync`, `Workflow.WhenAnyAsync`, `await Workflow.WaitConditionAsync(() => pred, timeout?)` | `Workflow.Patched("id")` + `Workflow.DeprecatePatch("id")` |
| **PHP** | `yield Workflow::timer(CarbonInterval)` | `Workflow::async(fn)` returns `CancellationScopeInterface` (`$scope->cancel()`); cleanup via `Workflow::asyncDetached(fn)` | `Promise::all`, `Promise::race`, `yield Workflow::await(fn, ...)` / `awaitWithTimeout` | `yield Workflow::getVersion($changeId, $min, $max)` |
| **Ruby** | `Temporalio::Workflow.sleep(10)` / `Workflow.timeout(10) { ... }` | `Temporalio::Cancellation.new`; cleanup via passing `cancellation: Temporalio::Cancellation.new` (disconnected token) to `execute_activity` | `Workflow::Future.new { ... }`, `Future.all_of`, `Future.any_of`, `try_all_of`, `try_any_of`, `Workflow.wait_condition { pred }` | `Workflow.patched('id')` + `Workflow.deprecate_patch('id')` |
| **Rust** | `ctx.timer(Duration)` (returns `CancellableFuture`) | `ctx.cancellation_token()` + `WorkflowCancellationToken::new()` passed into `ActivityOptions::cancellation_token(...)` for disconnected cleanup (`examples/cancellation/workflows.rs#L60-L67`) | `temporalio_sdk::workflows::select!` (`select_biased!` top-to-bottom deterministic), `join!`, `join_all`, `ctx.wait_condition(\|s\| ...)` | `ctx.patched("id")` + `ctx.deprecate_patch("id")` |

> **Subtle Cross-SDK Concurrency & Patching Notes:**
> 1. **`GetVersion` vs `patched`/`deprecatePatch`:** Generation-1 SDKs (Go, Java, PHP) expose integer `GetVersion(id, min, max)`. All `sdk-core`-backed SDKs (TypeScript, Python, .NET, Ruby, Rust) expose the simpler boolean `patched(id)` + `deprecatePatch(id)` two-step lifecycle (which maps directly to `sdk-core`'s `SetPatchMarker` command).
> 2. **Cancellation during `select`/`join`:** As documented in `temporalio/proposals/ruby/sdk-phase-2.md#L448-L461`, **Go, Java, TypeScript, .NET, Ruby, and Rust do NOT automatically abort a `wait`/`select` on workflow cancellation** — instead, the underlying pending operations (timers/activities) cancel themselves (or users include a cancellation branch/future in `select`). Only Python's `asyncio` raises `CancelledError` immediately on any `await`.
> 3. **Deterministic `select` ordering:** Rust's `select!` wraps `futures_util::select_biased!` (polling branches strictly top-to-bottom, NEVER pseudo-randomly like `tokio::select!`) so replay order is 100% deterministic (`sdk-rust/crates/workflow/src/workflows.rs#L48-L55`).

---

### 1.8 Failure / Error Taxonomy & Failure Routing

Temporal defines a canonical protobuf `temporal.api.failure.v1.Failure` tree with typed `failure_info` oneof variants and recursive `cause` chains. Every SDK projects this into native error/exception types — **AND enforces one universal failure-routing rule:**

```mermaid
flowchart TD
    ERR["Error / Exception Raised in Workflow Execution"]
    CHECK{"Is it a TemporalFailure\n(ApplicationFailure, ActivityFailure,\nChildWorkflowFailure, CanceledFailure,\nTimeoutFailure, etc.)\nOR listed in FailureExceptionTypes?"}
    WF_FAIL["Fail WORKFLOW EXECUTION\n(WorkflowExecutionFailed event;\nExecution terminates; Client receives WorkflowFailedError)"]
    WFT_FAIL["Fail WORKFLOW TASK ONLY\n(WorkflowTaskFailed event;\nWorkflow stays Running; Server retries task\nindefinitely with backoff until bug/worker fixed)"]

    ERR --> CHECK
    CHECK -->|"Yes"| WF_FAIL
    CHECK -->|"No (e.g., NilPointer, panic,\nNonDeterminism, KeyError, OOM)"| WFT_FAIL
```

| Failure Concept | Go (`temporal/`) | TypeScript (`@temporalio/common`) | Python (`temporalio.exceptions`) | Java (`io.temporal.failure`) | .NET (`Temporalio.Exceptions`) | PHP (`Temporal\Exception\Failure`) | Ruby (`Temporalio::Error`) | Rust (`temporalio_common::error`) |
|---|---|---|---|---|---|---|---|---|
| **Base Temporal Failure** | Go `error` interface | `TemporalFailure` | `FailureError` | `TemporalFailure` | `FailureException` | `TemporalFailure` | `Temporalio::Error::Failure` | `IncomingError` / `OutgoingError` |
| **Application Failure** | `*temporal.ApplicationError` (`NewApplicationError`, `NewNonRetryableApplicationError`, `ApplicationErrorCategory`) | `ApplicationFailure` (`.create`, `.nonRetryable`, `.retryable`, `category`) | `ApplicationError` (`non_retryable=`, `next_retry_delay=`, `category=`) | `ApplicationFailure` (`.newFailure`, `.newNonRetryableFailure`, `ApplicationErrorCategory`) | `ApplicationFailureException` (`nonRetryable:`, `category:`) | `ApplicationFailure` (`nonRetryable:`, `ApplicationErrorCategory`) | `ApplicationError` (`non_retryable:`, `category:`) | `ApplicationFailure` (`non_retryable`, `category`, `next_retry_delay`) |
| **Activity Failure** | `*temporal.ActivityError` | `ActivityFailure` | `ActivityError` | `ActivityFailure` | `ActivityFailureException` | `ActivityFailure` | `ActivityError` | `ActivityFailureError` / `ActivityExecutionError` |
| **Child Workflow Failure** | `*temporal.ChildWorkflowExecutionError` | `ChildWorkflowFailure` | `ChildWorkflowError` | `ChildWorkflowFailure` | `ChildWorkflowFailureException` | `ChildWorkflowFailure` | `ChildWorkflowError` | `ChildWorkflowFailureError` |
| **Canceled Failure** | `*temporal.CanceledError` | `CancelledFailure` | `CancelledError` | `CanceledFailure` | `CanceledFailureException` (plus `OperationCanceledException` helper `IsCanceledException`) | `CanceledFailure` | `CanceledError` (`Temporalio::Error.canceled?(e)`) | `CancelledError` |
| **Timeout Failure** | `*temporal.TimeoutError` | `TimeoutFailure` | `TimeoutError` | `TimeoutFailure` | `TimeoutFailureException` | `TimeoutFailure` | `TimeoutError` | `TimeoutError` (`TimeoutType`) |
| **Terminated / Server** | `*TerminatedError`, `*ServerError` | `TerminatedFailure`, `ServerFailure` | `TerminatedError`, `ServerError` | `TerminatedFailure`, `ServerFailure` | `TerminatedFailureException`, `ServerFailureException` | `TerminatedFailure`, `ServerFailure` | `TerminatedError`, `ServerError` | `TerminatedError`, `ServerError` |
| **Nexus Operation Failure** | `*temporal.NexusOperationError` | `NexusOperationFailure` | `NexusOperationError` | `NexusOperationFailure` | `NexusOperationFailureException` | `NexusOperationFailure` | `NexusOperationError` | `NexusOperationFailureError` |
| **Activity arbitrary error behavior** | Converted to retryable `ApplicationError` | Converted to retryable `ApplicationFailure` | Converted to retryable `ApplicationError` | Converted to retryable `ApplicationFailure` | Converted to retryable `ApplicationFailureException` | Converted to retryable `ApplicationFailure` | Converted to retryable `ApplicationError` | `From<E: Into<anyhow::Error>>` wraps as retryable `ActivityError::Application(...)` |
| **Workflow arbitrary error behavior** | **Note:** In Go, returning *any* non-nil `error` from a workflow fails the workflow execution; `panic` fails the workflow task (`WorkflowPanicPolicy`)! | Arbitrary `Error` fails **Workflow Task** (retried); only `TemporalFailure` fails workflow | Arbitrary `Exception` fails **Workflow Task**; `failure_exception_types` opts types into workflow failure | Arbitrary `RuntimeException` fails **Workflow Task**; `TemporalFailure` (or configured types) fails workflow | Arbitrary `Exception` fails **Workflow Task**; `FailureExceptionTypes` opts types into workflow failure | Arbitrary `Throwable` fails **Workflow Task**; `TemporalFailure` fails workflow | Arbitrary `StandardError` fails **Workflow Task**; `workflow_failure_exception_types` opts in | `WorkflowResult<T>` returns `Err(WorkflowError)` (which explicitly distinguishes `WorkflowError::Application` vs task failure / `workflow_failure_errors`) |

> **Important Nuance on Go vs Core-backed SDKs & Blood:** Notice how Go differs from the other 7 SDKs: in Go, returning a normal `error` fails the workflow while `panic` fails the workflow task, because Go has no exception hierarchy distinction between checked/unchecked errors. In Rust (`sdk-rust`), `WorkflowResult<T>` explicitly encodes the distinction in the return type (`WorkflowError` + `workflow_failure_errors`), and panics fail the workflow task. Also note Temporal's cross-SDK **Error Curation** standard (`temporalio/proposals/error-curation.md`): standardized `[TMPRL1XXX]` diagnostic prefixes (e.g., `[TMPRL1105]` for unconfigured external storage, verified in both PHP `DataConverter.php#L84` and Rust `data_converters.rs#L353`).

---

### 1.9 Worker Lifecycle & Graceful Shutdown

| SDK | Worker Construction & Lifecycle | Graceful Shutdown Semantics | Concurrency & Slot Tuning |
|---|---|---|---|
| **Go** | `w := worker.New(c, "tq", opts)` -> `w.Run(worker.InterruptCh())` or `w.Start()` / `w.Stop()` | Stops polling immediately; waits up to `WorkerStopTimeout` for in-flight activities (canceling their `ctx` after grace period); flushes sticky cache | `MaxConcurrentActivityExecutionSize`, `MaxConcurrentWorkflowTaskExecutionSize`, custom `WorkerTuner` (resource-based autotuning) |
| **TypeScript** | `const w = await Worker.create({ connection, taskQueue, workflowsPath, activities })` -> `await w.run()` | `w.shutdown()` transitions `RUNNING -> STOPPING -> DRAINING -> DRAINED -> STOPPED`; honors `shutdownGraceTime` & `shutdownForceTime` | `sdk-core` `TunerHolder` (fixed / resource-based slot suppliers) + poller autoscaling |
| **Python** | `async with Worker(client, task_queue=..., workflows=[...], activities=[...]): ...` or `await worker.run()` | Context manager / `worker.shutdown()` initiates Core shutdown, awaits in-flight activities up to `graceful_shutdown_timeout`, cancels remaining | `sdk-core` `WorkerTuner` (`ResourceBasedTuner`, `FixedSizeSlotSupplier`) + `ThreadPoolExecutor` / `ProcessPoolExecutor` for sync activities |
| **Java** | `WorkerFactory factory = WorkerFactory.newInstance(client); Worker w = factory.newWorker("tq"); factory.start();` | `factory.shutdown()` + `factory.awaitTermination(timeout)` (graceful) or `shutdownNow()` | `WorkerOptions` max concurrent slots + `WorkerTuner` (`ResourceBasedTuner`) |
| **.NET** | `using var worker = new TemporalWorker(client, opts); await worker.ExecuteAsync(stoppingToken);` (matches `BackgroundService.ExecuteAsync`!) | Canceling `stoppingToken` triggers Core graceful shutdown + waits `GracefulShutdownTimeout` before canceling activity tokens | `sdk-core` `WorkerTuner` + `TaskScheduler` workflow pool |
| **PHP** | `$factory = WorkerFactory::create(); $worker = $factory->newWorker('tq'); $factory->run();` | Managed by RoadRunner supervisor (`SIGTERM` -> graceful drain of PHP worker processes) | RoadRunner YAML (`num_workers`, `max_concurrent_activity_execution_size`, etc.) |
| **Ruby** | `worker = Temporalio::Worker.new(client:, task_queue:, workflows: [...], activities: [...]); worker.run` (accepts block for scoped run!) | Block exit or `Cancellation` triggers graceful Core shutdown; drains activities up to `graceful_shutdown_timeout` | `sdk-core` `Tuner` + `ActivityExecutor::ThreadPool` + `WorkflowExecutor::ThreadPool` |
| **Rust** | `let mut w = Worker::new(&runtime, client, worker_options)?; w.run().await?;` | `shutdown_handle()` triggers Core `initiate_shutdown()`, drains pending activities/workflows, calls `finalize_shutdown()` | `sdk-core` `TunerBuilder` (resource-based / fixed / custom slot suppliers) + Tokio runtime |

---

### 1.10 Testing (`WorkflowEnvironment` + `WorkflowReplayer`)

Temporal SDKs converge on **three distinct testing tiers** across all 8 languages:

| Tier | Purpose | Go | TypeScript | Python | Java | .NET | PHP | Ruby | Rust |
|---|---|---|---|---|---|---|---|---|---|
| **Tier 1: Fast Unit / Mocked Execution** | Sub-second workflow logic & activity mocking without server | `testsuite.WorkflowTestSuite` -> `NewTestWorkflowEnvironment()` (in-process simulator with auto time-skip + activity mocking) | Mocked activities in `TestWorkflowEnvironment` + `MockActivityEnvironment` | `ActivityEnvironment` + mocked activities on `Worker` | `TestWorkflowEnvironment.newInstance()` (in-process Java time-skipping test server!) | `ActivityEnvironment` + mocked activities on `TemporalWorker` | `Temporal\Testing\ActivityMocker` + `WorkflowTestCase` | `Temporalio::Testing::ActivityEnvironment` | `TestActivityEnvironment` (`crates/sdk/src/testing.rs`) |
| **Tier 2: Ephemeral Local & Time-Skipping Server** | Real end-to-end Worker + Client tests; fast-forward `sleep(days(30))` in milliseconds | `testsuite.StartDevServer(...)` (CLI dev server); time-skipping built into `TestWorkflowEnvironment` | `TestWorkflowEnvironment.createLocal()` / `createTimeSkipping()` | `WorkflowEnvironment.start_local()` / `start_time_skipping()` | `TestWorkflowEnvironment.startLocal()` / `newInstance()` (time-skipping) | `WorkflowEnvironment.StartLocalAsync()` / `StartTimeSkippingAsync()` | `Temporal\Testing\Environment` + `TimeSkippingWorkflowTestCase` | `WorkflowEnvironment.start_local` / `start_time_skipping` | `WorkflowEnvironment::start_local(...)` / `start_time_skipping(...)` |
| **Tier 3: Determinism Replay Testing** | Replay production JSON event histories against current workflow code in CI | `worker.NewWorkflowReplayer()` -> `ReplayWorkflowHistoryFromJSONFile` | `Worker.runReplayHistory(opts, history)` / `runReplayHistories` | `Replayer(workflows=[...]).replay_workflow(history)` | `WorkflowReplayer.replayWorkflowExecution(json, MyWf.class)` | `new WorkflowReplayer(opts).ReplayWorkflowAsync(history)` | `Temporal\Testing\Replay\WorkflowReplayer` | `Temporalio::Worker::WorkflowReplayer.new(workflows: [...]).replay_workflow(history)` | `WorkflowReplayer::new(WorkflowReplayerOptions::builder()...)` (`crates/sdk/src/workflow_replayer.rs`) |

> **Cross-SDK Compliance Harness (`temporalio/features`):** Temporal enforces cross-SDK compatibility using [`temporalio/features`](https://github.com/temporalio/features/blob/main/README.md) across all 8 SDKs (`go`, `java`, `ts`, `php`, `py`, `cs`, `rb`, `rs`), performing **three automated history checks** on every feature: (1) replay the freshly executed history with the SDK's own replayer, (2) replay all historical checked-in `history.<lang>.<version>.json` files for backward compatibility, and (3) scrub execution-specific IDs/timestamps and diff the exact event sequence. It also runs **cross-language suites** (`run-cross-language`) pairing e.g. a `.NET` client with a `TypeScript` worker to verify wire interoperability!

---

## 2. Temporal Idiomatic vs Language Idiomatic — Where Each Line Is Drawn

Every official Temporal SDK proposal (`proposals/python/`, `proposals/dotnet/`, `proposals/ruby/`, `proposals/rust/`) explicitly balances two competing goals: **cross-SDK conceptual consistency** ("a Temporal developer moving from Go to Python to Rust immediately recognizes the domain model") and **native language ergonomics** ("a Rust or Blood developer does not feel like they are writing Java in disguise").

```mermaid
flowchart LR
    subgraph INV["TEMPORAL INVARIANTS (Never Compromise)"]
        I1["Event-Sourced Replay & Determinism Semantics"]
        I2["Canonical Domain Concepts & Operation Verbs\n(Workflow, Activity, LocalActivity, ChildWorkflow,\nTimer, Signal, Query, Update+Validator, Patch, ContinueAsNew)"]
        I3["3-Layer DataConverter Pipeline &\nDefault Encoding Order + Wire Metadata"]
        I4["Failure Routing Rule:\nTemporalFailure -> Fail Workflow\nUnexpected/Panic -> Fail Workflow Task"]
        I5["Activity/Child Cancellation Types\n(TRY_CANCEL, WAIT_CANCELLATION_COMPLETED, ABANDON)"]
        I6["Safety-First Option Defaults\n(Require StartToClose or ScheduleToClose;\nRetry infinitely by default; Sticky cache on)"]
        I7["Cross-Language Wire & History Interop\n(temporalio/features compliance)"]
    end

    subgraph IDIOM["LANGUAGE IDIOMS (Always Adapt)"]
        L1["Concurrency & Suspension Primitives\n(goroutines, async/await, Fibers, Generators, Tasks, Effects)"]
        L2["Declaration & Dispatch Mechanism\n(funcs, classes, interfaces, macros, Expression Trees, Services)"]
        L3["Type & Serialization Binding\n(reflection, serde/traits, decorators, @derive)"]
        L4["Error Propagation Style\n(error returns, exceptions, Result, fails rows)"]
        L5["Resource Lifecycle & Scoping\n(defer, using, with, Drop, linear handles)"]
        L6["Naming Casing & Module Layout\n(camelCase vs snake_case, *Async suffix, Builder vs kwargs)"]
    end

    INV ---|"Clean Architectural Boundary"| IDIOM
```

### 2.1 Temporal Invariants (What MUST Stay Consistent Across Every SDK)

1. **Canonical Domain Vocabulary & Operation Semantics:**
   - Core entities MUST keep Temporal's canonical names: `Workflow`, `Activity`, `LocalActivity`, `ChildWorkflow`, `Worker`, `Client`, `WorkflowHandle` (or `WorkflowRun`), `Signal`, `Query`, `Update`, `UpdateValidator`, `Timer`, `ContinueAsNew`, `SearchAttributes`, `Memo`, `RetryPolicy`, `DataConverter`, `PayloadConverter`, `PayloadCodec`, `FailureConverter`, `WorkflowReplayer`, `WorkflowEnvironment`, `Nexus`.
   - Operational verbs stay recognizable across all 8 SDKs: `start_workflow` vs `execute_workflow`, `execute_activity` (and `start_activity` when immediate-await and handle-return differ), `execute_local_activity`, `start_child_workflow` / `execute_child_workflow`, `sleep` / `timer`, `wait_condition` / `await`, `patched` / `deprecate_patch`, `signal`, `query`, `start_update` / `execute_update`, `cancel`, `terminate`, `describe`, `list_workflows`.
2. **Failure Routing Invariant:**
   - Inside an **Activity**: any unhandled user error becomes a **retryable `ApplicationFailure`** unless explicitly marked `non_retryable = true` (or matched by `RetryPolicy.non_retryable_error_types`).
   - Inside a **Workflow**: only `TemporalFailure` (typically `ApplicationFailure`, unrecovered `ActivityFailure` / `ChildWorkflowFailure` / `TimeoutFailure` / `CanceledFailure`) fails the Workflow Execution; unexpected bugs, panics, codec errors, and nondeterminism MUST fail the **Workflow Task** so the workflow stalls safely rather than corrupting or terminating long-running business state (`docs.temporal.io`, `sdk-python/README.md`, `sdk-dotnet/WorkflowInstance.cs#L1287`).
3. **Cancellation Semantics & `ActivityCancellationType`:**
   - Every SDK exposes the exact same 3 activity cancellation modes (`TRY_CANCEL` [default], `WAIT_CANCELLATION_COMPLETED`, `ABANDON`) and 3 child workflow cancellation modes (`ABANDON`, `TRY_CANCEL`, `WAIT_CANCELLATION_REQUESTED`, `WAIT_CANCELLATION_COMPLETED` [default]) plus a **shielded/disconnected cleanup mechanism** so canceled workflows can run compensating activities (Saga pattern).
4. **Required Safety Defaults:**
   - Every Activity invocation MUST require at least one of `StartToCloseTimeout` or `ScheduleToCloseTimeout` (validated client/workflow-side before issuing a command; never silently defaulting to infinite!).
   - Default `RetryPolicy` retries activities infinitely with exponential backoff (`initial_interval = 1s`, `backoff_coefficient = 2.0`, `maximum_interval = 100 * initial_interval`, `maximum_attempts = 0`); workflows do **not** retry by default.
   - `DataConverter` MUST keep `PayloadConverter` synchronous/deterministic and `PayloadCodec` asynchronous/outside-sandbox, preserving standard `metadata["encoding"]` keys (`binary/null`, `binary/plain`, `json/protobuf`, `binary/protobuf`, `json/plain`) for cross-language interop.
5. **Cross-Language Interoperability & Replay Determinism:**
   - A workflow in SDK A MUST be able to invoke activities, child workflows, signals, queries, and updates hosted on SDK B via standard `Payloads` and string names (`Untyped*` / dynamic fallbacks), and `WorkflowReplayer` MUST deterministically replay recorded JSON histories from Temporal Server/CLI.

### 2.2 Language Idioms — Concrete Good Translations vs Anti-Patterns

| Dimension | Good Idiomatic Translation (Official SDK Examples) | Anti-Pattern to Avoid |
|---|---|---|
| **Activity & Workflow Invocation** | **TypeScript:** `proxyActivities<typeof activities>(opts)` + `import type` + `.executeWithOptions`. **Rust:** `#[activities]` / `#[activity_definitions]` generating zero-sized `ActivityDefinition` markers passed to `ctx.execute_activity(...) -> impl CancellableFuture`. **.NET:** Expression Trees `(MyActs a) => a.Foo(x)`. **Java/PHP:** `@ActivityInterface` + `newActivityStub`. | **Anti-pattern:** Forcing every user to hand-maintain parallel `const MY_ACT = ActivityRef<Req, Resp> { name: "my_act" }` constants separate from the activity declaration AND separate from Worker registration — duplicating names/types across 3 places (why `.NET` explicitly abandoned `Activities.Ref` before GA!). |
| **Data Serialization UX** | **All 8 SDKs:** Call sites pass plain domain values (`order`, `GreetingInput { name }`), never `to_json_payload(order)` or `execute_activity_json` vs `execute_activity_proto`. **Rust** uses blanket `serde` traits + `UseWrappers` (`ProstSerializable<T>`) + `#[derive(TemporalTransfer)]`. | **Anti-pattern:** Encoding-suffixed operational APIs (`execute_activity_json`, `execute_activity_proto`, `signal_raw`) or exposing raw protobuf `Payload` bytes in normal business workflow code. |
| **Concurrency & Waiting** | **Go:** `workflow.Go` + `Selector` + `Future`. **TS/Python/.NET/Rust:** Native `Promise` / `asyncio` / `Task` / `Future` with deterministic combinators (`select_biased!` in Rust, `WhenAnyAsync` in .NET). **Ruby:** Custom `Fiber::Scheduler` + minimal `Workflow::Future` (explicitly rejecting third-party `async` gem wrappers after Python/.NET learnings — `proposals/ruby/sdk-phase-2.md#L387-L393`). | **Anti-pattern:** Exposing raw `tokio::select!` (pseudo-random polling breaks replay!) or exposing half-working third-party async libraries whose internal implementation changes silently break determinism on upgrade. |
| **Determinism & Immutability** | **Rust:** Splits `WorkflowContext<W>` (async commands), `SyncWorkflowContext<W>` (sync signals/updates), and `WorkflowContextView` (read-only queries & update validators) so illegal mutations/commands fail at **compile time**. **.NET:** Ships Roslyn `Temporalio.Analyzers`. | **Anti-pattern:** Passing a single god-context into queries and update validators and hoping users notice a runtime panic in production, or building a fragile import-rewriting sandbox when the language's type/capability system can prove determinism statically. |
| **Resource Lifecycle** | **Python:** `async with Worker(...)`. **.NET:** `IAsyncDisposable` + `ExecuteAsync(CancellationToken)` matching `BackgroundService`. **Ruby:** `worker.run { ... }` block scoping. **Go:** `defer client.Close()` / `InterruptCh()`. | **Anti-pattern:** Copying Go's global `InterruptCh()` or Java's mutable `WorkerFactory` lifecycle into a language with deterministic RAII/`Drop`/`linear` handles or structured concurrency. |
| **Error Handling** | **Rust:** Typed `ActivityError` / `ActivityExecutionError` / `WorkflowResult<T>` enums with `Result` & `?`. **Go:** `errors.As(err, &appErr)`. **Java/.NET/Python/TS/Ruby:** Native exception subclasses with `cause` chaining and `IsCanceledException` / `Error.canceled?` helpers. | **Anti-pattern:** Hiding failures inside mutable out-parameters on a handle instead of the language's native error channel, OR conflating workflow-execution `ApplicationFailure` with workflow-task panics/nondeterminism so a bug permanently fails production workflows instead of retrying the task! |
| **Options & Configuration** | **Python/Ruby:** Keyword arguments (`start_to_close_timeout=timedelta(seconds=10)`). **.NET:** Object initializers (`new() { StartToCloseTimeout = ... }`). **Rust:** Type-safe `bon::Builder` (`ActivityOptions::start_to_close_timeout(...)`). **Java/PHP:** Fluent immutable builders (`ActivityOptions.newBuilder()...build()`). | **Anti-pattern:** Positional 12-argument constructors or forcing raw integer milliseconds (`u64`) instead of native duration types (`Duration` / `TimeSpan` / `timedelta`). |

---

## 3. Key Open Design Decisions to Align On for a New Language SDK (`temporal-sdk-blood`)

Before writing Phase 2+ code (live Workflow activation runtime, `Worker`, `WorkflowReplayer`, activity registration, signals/queries/updates, concurrency), the human + team should explicitly align on these **9 highest-leverage architectural decisions**:

### Decision 1: Primary Activity Declaration & Invocation UX (Manual `ActivityRef` vs `@derive(temporal.Activities)` Service Proxy vs Hybrid)
- **Context:** Currently `temporal-sdk-blood` v0.1.0 uses manual `const GREET: ActivityRef<Req, Resp> = ActivityRef { name: "greet" }` constants (`README.md#L33-L48`). Zero official SDKs use manual `ActivityRef` constants as their primary UX — all 8 derive names and contracts from the declaration (Rust `#[activities]`/`#[activity_definitions]`, TS `proxyActivities` + `.executeWithOptions`, Java `@ActivityInterface` + `newActivityStub`, .NET Expression Trees, Go function reflection).
- **Options:**
  - **A. Pure Manual `ActivityRef<Req, Resp>`:** Simple today, zero macro complexity, but duplicates names/types across ref constant, activity impl, and worker registration (highest drift risk, unidiomatic compared to all 8 official SDKs).
  - **B. Service-First Proxy (`@derive(temporal.Activities)` on a `caps: []` `pub service`):** Closest to Java `@ActivityInterface` + TS `proxyActivities`. Generates a `layer MyActivities.Temporal(opts)` so workflows simply call `MyActivities.greet(req)?` with zero strings and strict `caps: []` isolation.
  - **C. Hybrid (`@derive(temporal.Activities)` generating BOTH proxy layer AND typed per-call/async descriptors + Worker registration helper):** One `pub service GreetingActivities` in a pure `caps: []` contract package generates: (1) direct proxy layer for the 90% case, (2) typed per-call/async descriptors (`execute_activity` / `start_activity` with `ActivityOptions` overrides and concurrent handles), and (3) a type-checked Worker registration adapter binding `layer GreetingActivities.Live` (which CAN declare `needs { std.sys.Net, ... }`) — keeping `ActivityRef` / `str` strictly for polyglot/dynamic calls.
- **Decision needed:** Should **Option C (Hybrid `@derive(temporal.Activities)` on `pub service`)** become the primary Blood UX, demoting manual `ActivityRef` to the cross-language/dynamic escape hatch?

### Decision 2: Workflow Declaration & State Model (Free Function vs Struct + Handlers vs `@derive(temporal.Workflow)` Service)
- **Context:** Go and TypeScript use free functions + dynamic handler registration; Python, Java, .NET, PHP, Ruby, and Rust use a stateful class/struct with co-located `run`, `signal`, `query`, `update`, and `update_validator` methods so Clients get compile-time typed handles (`WorkflowHandle<MyWorkflow>`) and Workers discover all handlers statically.
- **Options:**
  - **A. Free functions + dynamic `set_signal_handler` / `set_query_handler` (Go/TS style):** Simple for trivial workflows, but loses compile-time workflow-to-signal/query/update binding on `Client`/`WorkflowRun` and makes read-only query/validator enforcement harder in Blood (where closures cannot easily share mutable workflow state cleanly without explicit state cells).
  - **B. Stateful struct + `@derive(temporal.Workflow)` or `service` contract (Rust/Java/.NET style):** Co-locates state, `run`, `signal`, `query`, `update`, and read-only `update_validator` (passing `&self` + read-only `WorkflowView` so queries and validators are **compile-time read-only**, matching Rust's strongest innovation!).
- **Decision needed:** Confirm whether Blood workflows should be **function-first** (Go/TS), **struct/contract-first** (Rust/Java), or support **both** (simple single-fn workflows for basic cases + stateful workflow contracts when signals/queries/updates are needed).

### Decision 3: Workflow Suspension, Concurrency & Replay Execution Model Without Stackful Coroutines
- **Context:** Every `sdk-core`-backed SDK must drive `WFActivation` jobs from `sdk-core` (`PollWorkflowActivation` -> run user workflow until all runnable tasks block on unresolved commands -> `CompleteWorkflowActivation` with generated commands) while preserving determinism and sticky caching. TypeScript uses V8 Promises, Python uses `asyncio`, .NET uses a custom `TaskScheduler`, Ruby uses `Fiber::Scheduler`, and Rust uses `Future` state machines.
- **Options:**
  - **A. Blood `std.tasks` cooperative deterministic task runtime** driving a single-threaded activation step loop per cached workflow run (closest to .NET `TaskScheduler` / Rust `Future` executor / Ruby `Fiber::Scheduler`).
  - **B. Replay-from-top / explicit state-machine workflows** (simpler runtime, zero coroutine suspension complexity, but leaks replay mechanics into user code or restricts natural sequential workflow authoring).
  - **C. Command-yielding Blood effect handler** suspending via Blood's task/channel primitives per activation turn.
- **Decision needed:** Agree upfront on the exact activation-to-Blood suspension mechanism (and explicitly ban brittle speculative-rollback complexity) so `Workflow`, `select`/`join`, `wait_condition`, signals, and updates all build on one clean, provable runtime primitive.

### Decision 4: Concurrency Primitives & Cancellation-on-Wait Semantics Inside Workflows
- **Context:** Official SDKs expose a minimal deterministic concurrency surface: `sleep`/`timer`, `wait_condition`, `join`/`all`, `select`/`any`, and explicit cancellation shielding (`NewDisconnectedContext` / `CancellationScope.nonCancellable` / `WorkflowCancellationToken::new()`). As Ruby Phase 2 documented (`proposals/ruby/sdk-phase-2.md#L448-L461`), **6 of 7 non-Python SDKs do NOT auto-cancel `select`/`wait` calls** on workflow cancellation (cancellation propagates to child operations instead), and Rust enforces **biased top-to-bottom deterministic `select!`** (never randomized).
- **Options:**
  - **A. Minimal Temporal-native workflow primitives** (`workflow.join`, deterministic biased `workflow.select`, `workflow.wait_condition`, `workflow.with_cancellation` / `workflow.shielded` or explicit `CancellationToken`) rather than exposing arbitrary host `std.tasks` combinators whose scheduling order might shift across Blood versions.
  - **B. Re-exporting Blood `std.tasks` directly** inside workflows (risks the exact third-party/stdlib determinism drift that Python, .NET, and Ruby explicitly warned against in `proposals/ruby/sdk-phase-2.md#L387-L393` and `proposals/rust/RustSDK-phase-1.md#L79-L83`).
- **Decision needed:** Lock down the exact workflow concurrency & cancellation-shielding surface and confirm biased deterministic `select` ordering + non-auto-cancelling multi-wait semantics.

### Decision 5: Failure Routing Boundary — Workflow Execution Failure vs Workflow Task Failure
- **Context:** Temporal's core reliability guarantee depends on distinguishing **business/domain failures** (fail the Workflow Execution) from **unexpected bugs/panics/codec/nondeterminism errors** (fail only the Workflow Task so the workflow retries safely after a hotfix). Go is the sole outlier (any returned `error` fails the workflow; only `panic` fails the task), whereas all 5 Core-backed SDKs (TS, Python, .NET, Ruby, Rust) fail the workflow **only** on `TemporalFailure` (or configured `failure_exception_types`).
- **Options:**
  - **A. Strict Core-SDK semantics in `fails { temporal.Failure }`:** Returning `temporal.Failure` (e.g., `ApplicationFailure`, unrecovered `ActivityFailure`, `CanceledFailure`) fails the Workflow Execution; panics, payload codec errors, and nondeterminism fail the Workflow Task (retried indefinitely). Also support `WorkerOptions.workflow_failure_errors` / `ApplicationErrorCategory.Benign`.
  - **B. Distinguish `WorkflowFailure` vs `WorkflowTaskFailure` explicitly in the workflow's `fails` row** (making the routing rule visible in the Blood type signature!).
- **Decision needed:** Decide how Blood's `fails { ... }` row separates Workflow Execution Failures from Workflow Task Failures (and ensure `PayloadError` / codec failures NEVER accidentally terminate a workflow execution during a transient KMS outage!).

### Decision 6: Data Serialization Ergonomics Without Blanket Trait Impls (`temporal.Data` + Multi-Arg + Protobuf + `TransferType`)
- **Context:** Official SDKs achieve "just pass a struct" via runtime reflection (Go/Java/.NET/Python/Ruby/PHP/TS) or blanket `impl<T: serde::Serialize> TemporalSerializable for T` (Rust). Blood `0.0.25` forbids blanket impls, so `temporal-sdk-blood` currently uses `@derive(std.Json, temporal.Data)` and `@derive(temporal.ProtoData)` plus built-in impls for primitives/collections/tuples.
- **Key Open Questions to Decide:**
  1. **Default Protobuf wire encoding:** Official SDKs (Go, Java, .NET, Python, PHP, Ruby) serialize Protobuf as `json/protobuf` by default (for Web UI readability) while deserializing both `json/protobuf` and `binary/protobuf`. Rust currently uses `binary/protobuf` (`ProstSerializable<T>`). Which should `@derive(temporal.ProtoData)` emit by default?
  2. **Multi-argument interop:** Should Blood follow Rust's single-input-struct default + explicit `Arguments` / tuple wrappers (`(A, B)`) for multi-arg cross-language interop, or also support multi-parameter workflow/activity functions directly?
  3. **`TransferType` support:** Adopt the cross-SDK `features/data_converter/transfer_types` pattern (like Rust's `#[derive(TemporalTransfer)]`) for non-JSON/non-Proto domain types?
- **Decision needed:** Lock the default Protobuf encoding (`json/protobuf` vs `binary/protobuf`), multi-arg convention, and `PayloadConverter`/`PayloadCodec` sandbox boundary contract.

### Decision 7: Read-Only Guarantee for Queries & Update Validators
- **Context:** Temporal requires Queries and Update Validators to be **strictly read-only** (no state mutation, no timers/activities/commands, no suspension). Seven official SDKs enforce this only at runtime; Rust (`sdk-rust`) enforces it at **compile time** via `&self` + `&WorkflowContextView`.
- **Options:**
  - **A. Compile-time read-only via separate `temporal.workflow.WorkflowView` service** (or zero `needs { Workflow }` + `&WorkflowInfo` parameter): Queries and Update Validators literally cannot call `sleep`, `execute_activity`, or `signal` because they do not declare `needs { Workflow }`!
  - **B. Runtime guard inside `Workflow`:** Simpler signature, but throws away one of Blood's signature superpowers.
- **Decision needed:** Confirm compile-time separation (`WorkflowView` / `needs {}` for queries & update validators vs `needs { Workflow }` for run/signal/update).

### Decision 8: `Client`, `Worker`, and `DataServices` Ergonomics vs `needs` / `linear` Tax
- **Context:** `temporal-sdk-blood` v0.1.0 uses `linear` handles (`Client`, `Worker`, `WorkflowRun`, `UpdateHandle`) and `provide { temporal.core.Live, temporal.DataServices }`. While `linear` handles prevent leaks, every official SDK (`Go`, `TS`, `Python`, `.NET`, `Ruby`, `Rust`) lets callers freely clone/share `Client` across tasks, ignore `WorkflowHandle` if fire-and-forget, and configure `DataConverter` once on `ClientOptions` / `WorkerOptions` rather than threading converter layers at every call site.
- **Options:**
  - **A. Keep `Client` & `Worker` `linear` (must close/shutdown), make `WorkflowHandle` / `UpdateHandle` non-linear (copyable/droppable value handles)** — matches all 8 official SDKs where starting a workflow and ignoring the handle ("fire and forget") is completely normal and valid!
  - **B. Keep `Client` + `Worker` owning their `DataConverter` config** (or default `provide` bundle) so callers do not pay `needs { PayloadConverter, PayloadCodec, ... }` noise on application functions calling `client.start_workflow(...)`.
- **Decision needed:** Explicitly decide which handles MUST be `linear` (`Runtime`, `Client`, `Worker`, `EphemeralServer`) versus non-linear value handles (`WorkflowHandle`, `UpdateHandle`, `ActivityHandle`), and how `DataConverter` is bound to `Client`/`Worker` without leaking effect rows into user application code.

### Decision 9: Patching & Versioning API (`patched`/`deprecate_patch` vs `get_version`) + `temporalio/features` Conformance Target
- **Context:** Generation-1 SDKs (Go, Java, PHP) use integer `GetVersion(id, min, max)`, while **all 5 `sdk-core`-backed SDKs** (TypeScript, Python, .NET, Ruby, Rust) standardize on boolean `patched(id)` + `deprecate_patch(id)` PLUS Worker Deployment Versioning (`VersioningBehavior::Pinned` / `AutoUpgrade`). Furthermore, `temporalio/features` provides the gold-standard cross-SDK compatibility & history-replay test suite.
- **Options:**
  - **A. Standardize on `sdk-core`'s `patched(id)` + `deprecate_patch(id)` + Deployment Versioning** (matching TS, Python, .NET, Ruby, Rust 1:1 and mapping directly onto `sdk-core`'s `SetPatchMarker` command).
  - **B. Also include a `temporalio/features`-aligned conformance suite** (data converter encodings, activity cancellation modes, update validation/replay, timers, patching, cross-language history replay) as the Phase 2/3 acceptance bar.
- **Decision needed:** Confirm `patched` / `deprecate_patch` (not `GetVersion`) as the Blood patching API, and adopt a targeted subset of `temporalio/features` scenarios as the SDK's cross-SDK compatibility gate.

---

## Primary Source Index

| Source | Repository / URL | Key Files Verified |
|---|---|---|
| **Temporal Proposals** | `https://github.com/temporalio/proposals` | `core/README.md`, `rust/RustSDK-phase-1.md`, `dotnet/sdk-phase-1.md`, `dotnet/sdk-phase-2.md`, `python/phase-1.md`, `python/phase-2.md`, `ruby/sdk-phase-1.md`, `ruby/sdk-phase-2.md`, `typescript/workflow-api.md`, `typescript/sources-of-non-determinism.md`, `typescript/cancellation-v2.md`, `php/php-rr-sdk.md`, `error-curation.md` |
| **Temporal Features** | `https://github.com/temporalio/features` | `README.md`, `features/data_converter/*`, `features/activity/*`, `features/update/*` |
| **Go SDK** | `https://github.com/temporalio/sdk-go` | `workflow/workflow.go`, `converter/default_data_converter.go`, `converter/codec.go`, `temporal/error.go`, `client/client.go`, `worker/worker.go`, `testsuite/testsuite.go` |
| **TypeScript SDK** | `https://github.com/temporalio/sdk-typescript` | `packages/workflow/src/workflow.ts`, `packages/workflow/src/cancellation-scope.ts`, `packages/common/src/converter/payload-converter.ts`, `packages/common/src/converter/data-converter.ts`, `packages/worker/src/workflow/reusable-vm.ts`, `packages/worker/src/worker.ts`, `packages/testing/src/testing-workflow-environment.ts` |
| **Python SDK** | `https://github.com/temporalio/sdk-python` | `README.md`, `temporalio/workflow/_activities.py`, `temporalio/workflow/_workflow_ops.py`, `temporalio/converter/_data_converter.py`, `temporalio/converter/_payload_converter.py`, `temporalio/worker/workflow_sandbox/_importer.py`, `temporalio/exceptions.py`, `temporalio/worker/_replayer.py` |
| **Java SDK** | `https://github.com/temporalio/sdk-java` | `io/temporal/workflow/Workflow.java`, `io/temporal/workflow/Async.java`, `io/temporal/activity/ActivityInterface.java`, `io/temporal/common/converter/DefaultDataConverter.java`, `io/temporal/internal/sync/DeterministicRunnerImpl.java`, `io/temporal/failure/ApplicationFailure.java`, `io/temporal/testing/TestWorkflowEnvironment.java`, `io/temporal/testing/WorkflowReplayer.java` |
| **.NET SDK** | `https://github.com/temporalio/sdk-dotnet` | `src/Temporalio/Workflows/Workflow.cs`, `src/Temporalio/Converters/DefaultPayloadConverter.cs`, `src/Temporalio/Converters/DataConverter.cs`, `src/Temporalio/Worker/WorkflowInstance.cs`, `src/Temporalio/Exceptions/ApplicationFailureException.cs`, `src/Temporalio/Testing/WorkflowEnvironment.cs`, `src/Temporalio/Worker/WorkflowReplayer.cs` |
| **PHP SDK** | `https://github.com/temporalio/sdk-php` | `README.md`, `src/Workflow.php`, `src/Activity/ActivityInterface.php`, `src/DataConverter/DataConverter.php`, `src/Internal/Workflow/Process/Process.php`, `src/Client/WorkflowClient.php`, `src/Worker/Worker.php`, `src/Exception/Failure/ApplicationFailure.php` |
| **Ruby SDK** | `https://github.com/temporalio/sdk-ruby` | `README.md`, `temporalio/lib/temporalio/workflow.rb`, `temporalio/lib/temporalio/converters/payload_converter.rb`, `temporalio/lib/temporalio/converters/data_converter.rb`, `temporalio/lib/temporalio/worker/workflow_executor/thread_pool.rb`, `temporalio/lib/temporalio/error.rb`, `temporalio/lib/temporalio/worker/workflow_replayer.rb` |
| **Rust SDK** | `https://github.com/temporalio/sdk-rust` | `crates/macros/src/lib.rs`, `crates/workflow/src/workflow_context.rs`, `crates/workflow/src/workflows.rs`, `crates/common-wasm/src/activity_definition.rs`, `crates/common-wasm/src/workflow_definition.rs`, `crates/common-wasm/src/data_converters.rs`, `crates/common-wasm/src/error.rs`, `crates/sdk/src/workflow_wasm.rs`, `crates/sdk/src/testing.rs`, `crates/sdk/src/workflow_replayer.rs`, `crates/sdk/examples/{hello_world,message_passing,cancellation}/` |
| **Temporal Docs** | `https://docs.temporal.io` | Determinism, Data Converter / Payload Codec / Failure Converter, Workflow Updates & Validators, Cancellation Scopes, Patching, Replay Testing |
