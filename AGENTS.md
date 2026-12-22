# Contributor & Coding-Agent Guide (`temporal-sdk-blood`)

Unofficial, idiomatic [Blood](https://blood-lang.org) SDK for [Temporal](https://temporal.io) aiming for feature parity ([PARITY.md](PARITY.md)) using native Blood idioms (typed effects, `fails` rows, selective `linear` handles, zero-RC ownership, `std.Tape` property tests, TLA+ model checking, and `verify` linearizability checks).

Read [docs/architecture.md](docs/architecture.md) and locked ADRs [docs/adr/0001](docs/adr/0001-activities-and-workflow-invocation.md)–[0006](docs/adr/0006-patching-and-features-conformance.md) before structural changes.

## Toolchain & Commands

Blood **`0.0.28`** is pinned in `workspace.blood` with `blood-lint.json` (`{"lexicon": true}`). Use Blood's fast incremental loop:

- **Inner loop:**
  ```sh
  blood check --all-errors --format=compact
  blood test -k <name> --fail-fast
  blood test --failed
  blood lint --fix
  ```
- **Property fuzzing & VM trace/replay:**
  ```sh
  blood test --tag property --fuzz 50
  blood test --trace <TEST>
  blood test --replay <TOKEN>
  ```
- **Finish gate (matches CI):**
  ```sh
  blood check --all-errors
  blood lint
  blood test --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fail-fast
  blood test --tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live --fuzz 50
  blood test --release --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live
  blood test --release --guard --skip-tag property --skip-tag core-ffi --skip-tag live-server --skip-tag sample-live
  ```
- **Compiler navigation & offline docs** (never guess stdlib signatures):
  `blood map --sig 'std.*'`, `blood map pkg/temporal`, `blood show --sig|--callers|--docs <symbol>`, `blood guide [std|effects|ownership|ffi|naming]`.

## Architectural Invariants

1. **`pkg/temporal` MUST stay pure Blood (`caps: []`, zero FFI).** Never add `ffi`, `allow_ffi`, or host capabilities (`Fs`, `Net`, `Clock`, `Random`, `Env`, `Process`) to `pkg/temporal/package.blood`.
2. **All C / `temporalio/sdk-core` FFI belongs strictly inside `pkg/temporal.core`** behind `temporal.Core` (never leak raw pointers or `std.Unsafe`); host env/fs config belongs strictly inside `pkg/temporal.env`, external payload storage drivers inside `pkg/temporal.storage`, and HTTP codec server inside `pkg/temporal.codec_server`.
3. **Standing Pre-Code Temporal + Blood Design Check:** Before writing code for any new feature, check how official Temporal SDKs (`docs/research/official-temporal-sdk-design-decisions.md`, `temporalio/sdk-rust`, `sdk-go`, `sdk-python`, `sdk-dotnet`, `sdk-typescript`, `sdk-ruby`, `temporalio/features`) design it and reconcile with idiomatic Blood `0.0.28` — never drift away from Temporal best practice or introduce un-Temporal boilerplate.
4. **Locked ADRs (`docs/adr/0001`–`0006`):**
   - **ADR 0001 (Activities, Workflows & Typed Invocation):** Define Blood-to-Blood activities with `@derive(temporal.Activities)` on a `caps: []` `pub service` (domain noun, e.g., `pub service Billing`; names ending in `"Activities"` are refused) generating `{T}.Activities`, `const {T}Activities`, and self-stacking `{T}.Dispatch` (`ActivityDispatch`), or `@derive(temporal.Activity)` on standalone `pub fn`s emitting `{T}.target()` + `{T}.Dispatch`. Use ONE canonical invocation API (`temporal.workflow.execute_activity(greet.target(), ...)` / `execute_activity(BillingActivities.charge, ...)` / `start_activity` returning `ActivityHandle<T>` with `.result()`, `.cancel()`, `.is_ready()`); keep `str` and manual `ActivityRef` strictly as polyglot escape hatches via `ActivityTarget`. Register workflows via `temporal.WorkflowRegistry.of([wf.registration()])` or `.register(wf.registration())`.
   - **ADR 0002 (Stateful Workflows & Read-Only `temporal.workflow.View`):** Unified `@derive(temporal.Workflow)` supporting both standalone `pub fn` workflows and stateful `pub service` workflows (`@Init`, `run`, `@Signal`, `@Query`, `@Update` with optional `validator`). User workflow `run`/mutating handlers declare **only** `needs { temporal.workflow.Workflow }`; `@Query` handlers and `@Update` validators declare at most `needs { temporal.workflow.View }` (compile-time read-only: `info`, `now`, `is_canceled`, `all_handlers_finished`), paired with runtime `in_read_only_callback` guards.
   - **ADR 0003 (Parked Carrier Runtime & Durable Handles):** Execute each cached run on one parked `PoolTasks` carrier thread (`Channel` activation handoff, auto-clamped below `carrier_limit()`) + single-turn deterministic durable handles (`TimerHandle`, `ActivityHandle`, `LocalActivityHandle`, `ChildWorkflowHandle`, `NexusOperationHandle`, `CancellationScope`, `join2`/`join_all`, biased top-to-bottom non-auto-cancelling `select2`/`select_any`, `wait_condition`/`wait_condition_timeout`, `with_cancel_scope`/`with_detached_cancellation`, typed `SearchAttributeKey`/`SearchAttributeUpdate`/`MemoUpdate`). **BANNED:** replay-from-top via `fail Suspend`, raw `PoolTasks` `fork`/`race` inside workflows, forgeable `pub seq` on handles, and C-style `await_*`/`cancel_*`/`poll_*` public free functions. Separate `RemoveFromCache` eviction unwind from durable cancellation (`Failure.Canceled` + `with_detached_cancellation`).
   - **ADR 0004 (Selective Linearity, Pure Value Handles & Effect Bundles):** `linear` ONLY for real OS/FFI lifecycle owners (`Client`, `Worker`, `RuntimeHandle`, `ClientHandle`, `WorkerHandle`, `OtelTracer`, `CodecServer`, `EphemeralServerHandle`). `WorkflowHandle`, `TypedWorkflowHandle<Resp>`, `UpdateHandle`, `ScheduleHandle`, `AsyncActivityHandle`, `StandaloneActivityHandle`, and `StandaloneNexusHandle<Resp>` are pure non-linear droppable value structs taking `client: Client` on RPC ops (`handle.result(client)?`, `handle.signal(client, ...)?`, `handle.describe(client)?`). Provide `temporal.core.Runtime` at application boundaries; `Worker.run()` owns default dispatch and per-job `ActivityContext`/`NexusContext` scoping automatically.
   - **ADR 0005 (Data Conversion, Zero-Derive Plain DTOs & Failure Routing):** Canonical Temporal names (`execute_activity`, `start_activity`, `start_workflow`, `execute_workflow`, `result`, `signal`, `signal_with_start`, `query`, `start_update`, `execute_update`, `start_update_with_start`, `execute_update_with_start`, `with_memo`, `terminate`, `to_payload`, `from_payload`, `to_payloads`, `from_payloads`) and native `std.time.Duration`/`Timestamp` — **NEVER** add `_json`, `_proto`, `_values`, `_raw`, `_ref_json`, or `_ref_proto` suffix families on operational APIs. Plain non-recursive Blood structs/enums work across derived workflows, activities, child workflows, and `.target()` `Client` calls with **zero serialization derives**; explicit/dynamic/custom codecs use standalone `@derive(temporal.Data)` (**NEVER require `std.Json`** alongside `temporal.Data`) or `json/protobuf`-default `@derive(temporal.ProtoData)`. Keep the 3-layer `DataConverter` (`PayloadConverter` sync -> `PayloadCodec` outside workflow -> `PayloadSizeLimits` / `ExternalStorageDriver`) and Core-SDK failure routing (`temporal.Failure` fails Workflow Execution; panics/`PayloadError`/codec/nondeterminism fail only the Workflow Task).
   - **ADR 0006 (Patching, Versioning & Conformance):** Use `patched(id)` + `deprecate_patch(id)` (not `GetVersion`), Worker Deployment Versioning (`DeploymentOptions` with `Pinned` / `AutoUpgrade`), and the live + mandatory-replay `temporalio/features` conformance gate (`scripts/run-features.sh`).
5. **Module depth & < 1,000 LOC discipline:** Keep every `.blood` file under **1,000 LOC**; decompose into sibling files in subfolders without adding child `package.blood` manifests, sharing cross-file private helpers as free `priv fn`.
6. **Blood Lexicon (`blood-lint.json`):** Spell out `options`, `config`, `context` (never `opts`, `cfg`, `ctx`); use `as_*`/`to_*`/`into_*`/`from_*`; never stutter (`temporal.Payload`, not `temporal.TemporalPayload`); keep `blood lint` at 0 warnings and 0 new advice.
7. **Honest `PARITY.md` & Mermaid-only diagrams:** Update `PARITY.md` honestly on every feature PR; always use Mermaid diagrams (never ASCII art), quoting node labels containing punctuation/brackets and avoiding HTML tags.

## Blood Language Idioms & Pitfalls

- `//` and `///` comments only (`/* */` is a syntax error); omit `;`; dot paths only (`std.u64.MAX`).
- Return type precedes `needs` and `fails`: `fn f(x: T) -> U needs { S } fails { E }`.
- `let` is mutable; mark `mut` and `move` at both declaration and call site (method receivers infer `mut`).
- Leading-dot variants (`.Some(x)`, `.None`, `.Ok(v)`, `.Err(e)`). Re-propagate in `catch` with `_ => ?` (never swallow).
- Prefer borrows/views (`get_view`, `view_of`, `Box.view()`) over `.clone()` (`lint[needless_clone]`).
- Sibling `*_tests.blood` files; tag `std.Tape` tests with `@tag("property")`; never use fixed sleeps (use deterministic `provide` layers and `Tasks.Deterministic`/`SimClock`); test real failure/boundary paths.
- **Live dev-server E2E & sample CI:** Every user-facing feature PR should include real end-to-end coverage against `temporal server start-dev` (`@tag("live-server", "core-ffi")` in `pkg/temporal.integration/*_tests.blood` and/or a standalone contract sample under `samples/*`), and every new sample under `samples/<name>/` must satisfy `scripts/run-samples.sh --check` so `ci.yml` and `core-ffi-live.yml` auto-discover and run it on every PR.
