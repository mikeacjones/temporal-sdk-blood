# Updatable Timer (`samples.updatable_timer`)

Standalone runnable Temporal Blood application implementing a durable timer that
can be rescheduled via either a signal (`reschedule`) or a validated update
(`reset`):

- Stateful `@derive(temporal.Workflow)` service (`UpdatableTimer`) with `@temporal.Init`, `@temporal.Signal`, read-only `@temporal.Query`, and validated `@temporal.Update`
- Monotonic `revision` token so even resetting to the same duration cancels the old timer and starts a fresh one
- `temporal.workflow.wait_condition_timeout` handles timer cancellation on predicate change, workflow cancellation, and deterministic predicate-first evaluation
- Invalid signals leave state untouched; invalid updates (`< 1 ms` or `> 86,400,000 ms`) fail in `validate_reset` with `"delay out of range"`
- Deterministic virtual-time tests covering manual stepping, same-duration reset, invalid inputs, day-long auto-skipping, and cancellation (`workflow_tests.blood`)

## Relative rescheduling and durable cancellation

Each reschedule replaces `delay_ms` relative to the current workflow time when
the loop re-enters `wait_condition_timeout`. When `revision` changes while a
timer is pending, `wait_condition_timeout` emits `CancelTimer` and returns `true`,
so the next loop iteration schedules the replacement timer durably without ever
holding a `State.read` or `State.write` borrow across suspension.

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/updatable_timer
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue updatable-timer
```

3. Start and interact with the timer via the Temporal CLI in terminal 3:

```sh
temporal workflow start \
  --workflow-id timer-1 \
  --type UpdatableTimer \
  --task-queue updatable-timer \
  --input '{"delay_ms":60000}'

temporal workflow query --workflow-id timer-1 --type revision
temporal workflow signal --workflow-id timer-1 --name reschedule --input 5000
temporal workflow update execute --workflow-id timer-1 --name reset --input 100
temporal workflow result --workflow-id timer-1
```

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --check
bash scripts/run-samples.sh --hermetic --sample updatable_timer
bash scripts/run-samples.sh --live --sample updatable_timer
```
