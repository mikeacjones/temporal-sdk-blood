# AGENTS.md

Unofficial, idiomatic [Blood](https://blood-lang.org) SDK for [Temporal](https://temporal.io). Start here for fast orientation; see [`CONTRIBUTING.md`](CONTRIBUTING.md) for workflow, [`docs/development.md`](docs/development.md) for environment setup and runner flags, [`docs/architecture.md`](docs/architecture.md) for design rationale, and [`PARITY.md`](PARITY.md) for feature status. [`workspace.blood`](workspace.blood) is the authoritative toolchain pin (currently Blood `0.0.30`) with [`blood-lint.json`](blood-lint.json) (`{"lexicon": true}`).

## Requirements for Coding Agents

- Navigate the compiler and stdlib with `blood map`, `blood show`, and `blood guide` instead of guessing signatures.
- Iterate with `blood check` / `blood test -k`; run [`scripts/check-repo-invariants.sh`](scripts/check-repo-invariants.sh) and [`scripts/run-all-harnesses.sh`](scripts/run-all-harnesses.sh) before finishing.
- Keep changes tightly scoped to the task; avoid unrelated refactors or one-off helper abstractions.
- Write comments that explain *why*, never *what*; omit obvious comments.
- Tests live in sibling `*_tests.blood` files. Tag `std.Tape` tests `@tag("property")`, synchronize on deterministic `provide` layers or observable events (no fixed sleeps), and cover failure/boundary paths. Intentional panics or errors in negative tests are expected — trust the harness verdict.
- User-facing features require `@tag("live-server", "core-ffi")` tests in `pkg/temporal.integration/` and/or a standalone sample under `samples/` that passes `scripts/run-samples.sh --check`.
- Never edit `third_party/sdk-rust/` in place, and never commit `scripts/use-local-core-archive.sh --force` mutations to `pkg/temporal.core/package.blood`.

## Building and Testing

**Fast inner loop:**

```sh
blood check --all-errors --format=compact
blood test -k <name> --fail-fast
blood test --failed
blood lint --fix
blood test --tag property --fuzz 50
blood test --trace <TEST>     # deterministic VM trace
blood test --replay <TOKEN>   # replay a saved trace token
```

**Standard local preflight** (`--ci --trybuild --parity`; standalone samples run via `scripts/run-samples.sh`):

```sh
bash scripts/check-repo-invariants.sh
bash scripts/run-all-harnesses.sh --ci --trybuild --parity
bash scripts/run-samples.sh --hermetic
```

**Change-to-suite guide** (via `bash scripts/run-all-harnesses.sh <flag>` unless noted):

| Change area | Suite |
|---|---|
| `temporalio/features` conformance | `--features` |
| History replay corpus | `--history-corpus` |
| Cross-SDK replay (Rust, Blood, Go) | `--cross-replay` |
| Live dev-server E2E & `sample-live` | `--live` |
| `pkg/temporal.core` / C shim offline tests | `--core-ffi` |
| TSan / ASan / UBSan / guard underflow | `--sanitizers` |
| TLA+ TLC model checking (`formal/tla/`) | `--formal` |
| Compile-fail SDK invariants | `--trybuild` |
| Omes load smoke | `--omes` |
| Standalone samples (`--check`, `--hermetic`, `--live`) | `bash scripts/run-samples.sh <flag>` |

**Compiler navigation:** `blood map --sig 'std.*'`, `blood map pkg/temporal`, `blood show --sig|--callers|--docs <symbol>`, `blood guide [std|effects|ownership|ffi|naming]`.

## Architectural Invariants & ADRs

Package capability boundaries (never widen without an architectural decision):

- `pkg/temporal`: strictly pure Blood (`caps: []`, zero `ffi`/`allow_ffi`, zero host caps).
- `pkg/temporal.worker`: `caps: [.Scheduler]`, zero FFI; `WorkerOptions` + `Worker.from_options` own registrations and pollers.
- `pkg/temporal.core`: `caps: [.Scheduler]`; owns all C / `temporalio/sdk-core` FFI behind `temporal.Core` with zero leaked raw pointers or `std.Unsafe`.
- `pkg/temporal.env`: `caps: [.Env, .Fs, .Net, .Process]`, zero FFI (env config & secret adapters).
- `pkg/temporal.storage`: `caps: [.Net, .Clock, .Scheduler]`, zero FFI (external payload storage drivers).
- `pkg/temporal.codec_server`: `caps: [.Net, .Scheduler]`, zero FFI (HTTP codec server & remote codec transport).
- `pkg/temporal.testing`: `caps: [.Scheduler]`, zero FFI (`Replayer`, `WorkflowEnvironment`, `ServerEnvironment`).
- `pkg/temporal.integration`: consumer boundary proof (`allow_ffi: true`, zero `ffi:` block, zero `std.Unsafe`).

**Pre-code cross-SDK design check:** Before implementing a new feature, verify official Temporal SDK conventions ([`docs/research/official-temporal-sdk-design-decisions.md`](docs/research/official-temporal-sdk-design-decisions.md), `sdk-rust`, `sdk-go`, `sdk-python`, `sdk-dotnet`, `sdk-typescript`, `sdk-ruby`, `temporalio/features`) and reconcile with idiomatic Blood.

**Locked ADRs (`docs/adr/`) — open the ADR before changing the corresponding area:**

- [0001](docs/adr/0001-activities-and-workflow-invocation.md) (*activities, invocation, registration*): `@derive(temporal.Activities)` on a `caps: []` `pub service` (never ending in `"Activities"`) or `@derive(temporal.Activity)` on standalone `pub fn`; one canonical `execute_activity` / `start_activity` API (`str` / `ActivityRef` only as polyglot escape hatches); no `{T}.Temporal` proxy or `.defs()`/`.refs()`.
- [0002](docs/adr/0002-stateful-workflows-and-readonly-views.md) (*workflows, signals, queries, updates*): unified `@derive(temporal.Workflow)`; `run` and mutating handlers declare only `needs { temporal.workflow.Workflow }`; `@Query` and `@Update` validators declare at most read-only `needs { temporal.workflow.View }`.
- [0003](docs/adr/0003-parked-carrier-runtime-and-durable-handles.md) (*runtime, handles, cancellation, concurrency*): parked `PoolTasks` carrier per cached run + single-turn durable handles (`TimerHandle`, `ActivityHandle`, `LocalActivityHandle`, `ChildWorkflowHandle`, `NexusOperationHandle`, `CancellationScope`, `join*`, biased non-auto-cancelling `select*`, `wait_condition*`). **Banned:** `fail Suspend` replay-from-top, raw `PoolTasks` `fork`/`race` inside workflows, forgeable `pub seq`, and `await_*`/`cancel_*`/`poll_*` free functions.
- [0004](docs/adr/0004-handle-linearity-and-effect-bundles.md) (*handles, linearity, effects, `Client`/`Worker`*): `linear` strictly for real OS/FFI lifecycle owners (`Client`, `Worker`, `RuntimeHandle`, `ClientHandle`, `WorkerHandle`, `OtelTracer`, `CodecServer`, `EphemeralServerHandle`); `WorkflowHandle`, `TypedWorkflowHandle`, `UpdateHandle`, `ScheduleHandle`, `AsyncActivityHandle`, `StandaloneActivityHandle`, and `StandaloneNexusHandle` are droppable value structs taking `client: Client` on RPCs.
- [0005](docs/adr/0005-data-conversion-and-failure-routing.md) (*payloads, codecs, errors, operational API names*): never add `_json`, `_proto`, `_values`, `_raw`, `_ref_json`, or `_ref_proto` suffixes on operational APIs; plain DTOs need zero derives; explicit `@derive(temporal.Data)` requires no `std.Json`; `@derive(temporal.ProtoData)` defaults to `json/protobuf` (decoding both JSON and binary); `temporal.Failure` fails the Workflow Execution, panics/`PayloadError`/codec/nondeterminism fail only the Workflow Task.
- [0006](docs/adr/0006-patching-and-features-conformance.md) (*patching, versioning, conformance*): use `patched(id)` + `deprecate_patch(id)` (not `GetVersion`), Worker Deployment Versioning (`Pinned` / `AutoUpgrade`), and live + replay `temporalio/features` conformance.

**Workflow & replay focus:** Changes affecting command generation, activation handling, or replay determinism must pass `Replayer` tests plus `--features` and `--cross-replay`.

**File size & lexicon:** Keep every `.blood` file under **1,000 LOC** (decompose into sibling files with free `priv fn`, no child `package.blood`). Follow `blood-lint.json`: spell out `options`, `config`, `context` (never `opts`, `cfg`, `ctx`), avoid stuttering (`temporal.Payload`, not `TemporalPayload`), and keep `blood lint` at 0 warnings and 0 new advice.

## Blood Idioms & Pitfalls

- `//` and `///` comments only (`/* */` is a syntax error); omit `;`; dot paths only (`std.u64.MAX`).
- Return type precedes `needs` and `fails`: `fn f(x: T) -> U needs { S } fails { E }`.
- `let` is mutable; mark `mut` and `move` at both declaration and call site (method receivers infer `mut`).
- Leading-dot enum variants (`.Some(x)`, `.None`, `.Ok(v)`, `.Err(e)`). Re-propagate in `catch` with `_ => ?` (never swallow).
- Prefer borrows/views (`get_view`, `view_of`, `Box.view()`) over `.clone()` (`lint[needless_clone]`).
- Use `std.time.Duration` and `std.time.Timestamp` on public APIs; confine raw `u64` ms fields to internal FFI/IR boundaries.

## Pull Request Expectations

- Fill out [`.github/pull_request_template.md`](.github/pull_request_template.md), keep changes scoped, and sign commits (`git commit -S`) using short imperative scoped conventional subjects (`feat(scope): ...`, `fix(scope): ...`, `docs(scope): ...`, `chore(scope): ...`, `test(scope): ...` — always include a scope).
- Update [`PARITY.md`](PARITY.md) honestly when feature parity changes, [`COMPATIBILITY.md`](COMPATIBILITY.md) on toolchain/Core/release bumps, and [`CHANGELOG.md`](CHANGELOG.md) on user-facing changes.
- Markdown style: use ```` ```rust ```` fences for Blood code blocks (never ```` ```blood ````) and Mermaid diagrams only (quote labels with punctuation/brackets, no HTML tags).

## Where Things Are

- `workspace.blood`, `blood-lint.json`: workspace members, Blood toolchain pin, and lint config.
- `pkg/temporal/`: pure-Blood core SDK (`caps: []`, runtime, client, workflows, activities, Nexus, data conversion, `WorkerOptions`).
- `pkg/temporal.worker/`: `Worker`, `Worker.from_options`, pollers, deadlock detection, graceful shutdown.
- `pkg/temporal.testing/`: `Replayer`, `WorkflowEnvironment`, `ServerEnvironment`, conformance tests.
- `pkg/temporal.env/`: host env/TOML config loader and secret-resolution adapters.
- `pkg/temporal.storage/`: claim-check external payload storage drivers.
- `pkg/temporal.codec_server/`: HTTP/1.1 `CodecServer` and `RemoteCodecTransport.Http`.
- `pkg/temporal.core/`: isolated `sdk-core` C/Rust FFI bridge (`native/c_shim/`, `native/include/`, `native/src/`).
- `pkg/temporal.integration/`: live dev-server E2E tests and external consumer boundary proof.
- `samples/`: 16 standalone runnable contract samples (`scripts/run-samples.sh --check` enforced).
- `tests/`: `cross_replay/`, `features_harness/`, `history_corpus/`, `omes/`, `sample_harness/`, `trybuild/`.
- `formal/tla/`: TLA+ specifications verified by TLC (`scripts/run-formal.sh`).
- `scripts/`: invariant, compatibility, parity, sample, core build/fetch, and unified harness scripts.
- `docs/`: `architecture.md`, `development.md`, `prebuilt-binaries.md`, `adr/`, `research/`, feature guides.
- `third_party/sdk-rust/`: read-only pinned `temporalio/sdk-rust` git submodule.
- Ignored/generated outputs: `.artifacts/`, `.worktrees/`, `.blood/`, `target/`, `pkg/temporal.core/native/lib/*.a`, `pkg/temporal.core/native/target/`.

## Notes

- **Native Core bridge:** Pure-Blood development requires no Rust build. `pkg/temporal.core/package.blood` pins prebuilt SHA-256-verified `Ffi.archives` (manual/offline staging: [`docs/prebuilt-binaries.md`](docs/prebuilt-binaries.md)). Only `pkg/temporal.core/native` or custom `sdk-rust` work needs source builds:
  ```sh
  git submodule update --init third_party/sdk-rust
  bash scripts/build-core.sh --check
  bash scripts/build-core.sh
  ```
  `scripts/use-local-core-archive.sh --force` mutates tracked `pkg/temporal.core/package.blood` — revert before committing. `scripts/run-all-harnesses.sh` only runs `build-core.sh --check` when a staged `.a` already exists; it does not auto-rebuild stale local libs.
- **macOS runner:** `scripts/run-all-harnesses.sh` defaults to Docker (`blood-linux-runner:latest`) on macOS and native on Linux when `blood` is on `PATH`. Override with `--native` or `--docker`; see [`docs/development.md`](docs/development.md) for `BLOOD_*` and `TEMPORAL_CLI_*` env overrides.
