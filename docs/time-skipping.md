# Time Skipping in `temporal-sdk-blood`

Temporal offers three distinct mechanisms for advancing workflow clocks during
testing. This guide explains when to use each mechanism, how per-execution Time
Skipping V2 behaves on a local Temporal dev server, and which Server `1.32.2`
quirks to account for.

> [!NOTE]
> Time Skipping V2 is an **experimental** per-execution feature. Schedule
> clocks (`ScheduleClient`) are outside the scope of this per-execution API.

## Choosing a Test Clock

| Mode | Entry Point | Clock Scope | Backing Runtime | `supports_time_skipping()` | Best For |
| --- | --- | --- | --- | --- | --- |
| In-memory simulator | `temporal.testing.WorkflowEnvironment` | Single simulated run | Pure Blood `SimClock` (zero FFI) | N/A | Fast deterministic unit & property tests |
| V1 Test Server | `ServerEnvironment.start_time_skipping` | Global server clock (`TestService`) | Java `temporal-test-server` | `true` | Legacy V1 lock/unlock & single-workflow timer tests |
| V2 Dev Server | `ServerEnvironment.start_time_skipping_v2` | Per-execution virtual clock | Real Temporal Server (`WorkflowService`) | `false` | Isolated concurrent workflows, real history & replay |

```mermaid
flowchart LR
    Test["Integration Test"] --> Env["ServerEnvironment.start_time_skipping_v2"]
    Env --> Dev["Local Dev Server (V2 dynamic config)"]
    Dev --> WfA["Workflow A (virtual clock A)"]
    Dev --> WfB["Workflow B (virtual clock B)"]
    Test -->|"fast_forward / enable / disable"| WfA
    WfB -.->|"unaffected (wall time)"| Dev
```

## Starting a V2-Capable Local Dev Server

Use `ServerEnvironment.start_time_skipping_v2` from `pkg/temporal.testing`:

```rust
let env = temporal.testing.ServerEnvironment.start_time_skipping_v2(
    temporal.DevServerConfig {
        existing_path: cli_path,
        port: 0,
        ui: false,
    },
)?
defer temporal.testing.ServerEnvironment.close(move env)?
```

The helper injects both upstream dynamic configuration keys into
`config.extra_args` unless the caller already supplied an override (via either
`--dynamic-config-value key=value` or `--dynamic-config-value=key=value`):

- `system.workflowTimeSkippingEnabled=true` (Temporal Server `1.33+`)
- `frontend.WorkflowTimeSkippingEnabled=true` (Temporal Server `1.32.x`)

`start_time_skipping_v2` intentionally leaves `supports_time_skipping()` as
`false` and never calls V1 `TestService` RPCs (`LockTimeSkipping`,
`UnlockTimeSkipping`, `GetCurrentTime`). Calling `env.now()` or
`env.lock_time_skipping()` fails with `ClientError.InvalidConfig`, preserving
strict isolation between V1 and V2.

On a plain `ServerEnvironment.start_local` server without V2 dynamic config,
`PollWorkflowExecutionTimeSkipping` fails with gRPC status `12`
(`UNIMPLEMENTED`).

## Execution Isolation & Advancement Modes

Each execution owns an independent virtual clock:

- **Concurrent isolation:** Fast-forwarding workflow A by `1h` advances A's
  virtual `now()` by `>= 1h` while sibling workflow B stays near wall time and
  neither workflow's `2h` timer fires.
- **Bounded fast-forward:** Pass a `FastForwardConfig` with a unique ID from
  `temporal.testing.next_fast_forward_id()` to `temporal.testing.fast_forward`
  (or `StartWorkflowOptions.with_time_skipping`). Once virtual time reaches the
  target, the server stops skipping automatically.
- **Unbounded skipping:** Call `temporal.testing.enable_time_skipping` (or
  start with `TimeSkippingConfig { enabled: true, fast_forward_config: .None }`)
  to skip across timers until the execution closes (for example, completing a
  `48h` timer in seconds).
- **Explicit disable:** Call `temporal.testing.disable_time_skipping` to turn
  skipping off on a verified open chain.

```rust
let ff_id = temporal.testing.next_fast_forward_id("order")
let result = temporal.testing.fast_forward(
    client,
    handle,
    temporal.FastForwardConfig {
        id: ff_id.clone(),
        duration: std.time.seconds(3_600),
    },
)?
```

## Activity Blocking & Cancellation

Virtual time advances only when the execution has **no in-flight work**. While
an activity task is executing, fast-forwarding holds until the activity
completes, then resumes to the requested target time.

Cooperative workflow cancellation (`handle.cancel(client)`) terminates only the
target execution with `Failure.Canceled`; sibling executions keep their own
virtual clocks and remain unaffected.

## Continue-as-New Chains & Propagation Control

`temporal.testing.{fast_forward, poll_fast_forward, enable_time_skipping, disable_time_skipping}`
require a pinned `WorkflowHandle` (non-empty `run_id`), verify `first_run_id`
across `DescribeWorkflowExecution` and close-event history links, and reject
cycles or reused workflow IDs before mutating any run.

- **Continue-as-new continuity:** Passing the pinned run-1 handle resolves to
  the latest open run in the same chain. Virtual time carries seamlessly across
  continue-as-new boundaries.
- **`disable_propagation: true`:** Child workflows still inherit the parent's
  current virtual time as their start time, but do **not** inherit automatic
  `enabled: true` time skipping.

```mermaid
flowchart LR
    Run1["Run 1 (pinned handle)"] -->|"ContinuedAsNew (inherits virtual time)"| Run2["Run 2 (open target)"]
    Parent["Parent (disable_propagation: true)"] -.->|"inherits start time only"| Child["Child (skipping disabled)"]
```

## History Parsing & Replay Determinism

`pkg/temporal/history` validates V2 metadata without emitting synthetic timers
or activation jobs:

- `WorkflowExecutionStarted` fields `41` (`timeSkippingConfig`) and `43`
  (`timeSkippingStatePropagation`)
- `WorkflowExecutionOptionsUpdated` (event type `55`, attributes `60`:
  `timeSkippingConfig` field `7`, `timeSkippingConfigUpdated` field `9`)
- `WorkflowExecutionTimeSkippingTransitioned` (event type `60`, attributes `65`:
  `targetTime` field `1`, `disabledAfterFastForward` field `2`, optional
  `wallClockTime` field `3`)

Both camelCase and snake_case JSON keys and string or numeric event codes are
accepted. Events marked `workerMayIgnore: true` safely skip incompatible future
payloads; when `workerMayIgnore` is `false`, malformed attributes or timestamps
fail with `TaskFailure`. Replaying captured V2 histories through
`temporal.testing.Replayer.new(registry).replay_history_json(history_json)`
matches the exact workflow commands produced during live execution.

## Observed Server `1.32.2` Quirks

Live verification against Temporal CLI `1.10.1` / Server `1.32.2` (`api-go v1.63.5`)
documented in [preview-server-matrix.md](research/preview-server-matrix.md)
observed two behaviors to handle in callers and tests:

1. **`DescribeWorkflowExecution` clears `fast_forward_info` after completion:**
   Read the completed `id`, `duration`, and `has_completed` fields from
   `PollWorkflowExecutionTimeSkippingResponse` (`result.fast_forward_info`).
2. **Early closure reports `.Failed` instead of `.Incomplete`:** `api-go v1.63.5`
   does not include `FAST_FORWARD_INCOMPLETE` (enum `4`). If an execution closes
   before reaching `target_time` (for instance, because its execution timeout is
   shorter than the fast-forward), the server returns `.Failed` with a non-empty
   `failed_reason`.

## Running the Tests

```sh
# Pure-Blood history parser & Tape property tests
blood test pkg/temporal/history -k time_skipping --fail-fast

# Hermetic ServerEnvironment tests over Core.Memory
blood test pkg/temporal.testing -k start_time_skipping_v2 --fail-fast

# Live V2 suite (requires a V2-capable Temporal CLI)
TEMPORAL_CLI_PATH="$(command -v temporal)" \
  blood test --tag preview-server -k time_skipping_v2 --fail-fast

# Pinned preview-server lane runner
bash scripts/run-preview-server.sh --profile baseline-v2 --cli-path "$(command -v temporal)"
bash scripts/run-preview-server.sh --profile baseline-v2-disabled --cli-path "$(command -v temporal)"
```
