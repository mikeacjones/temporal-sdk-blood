# Parallel Activities (`samples.parallel_activities`)

Standalone runnable Temporal Blood application demonstrating three deterministic
strategies for consuming concurrent remote activity handles:

- **`join_all`**: Wait for every activity and return values in input index order regardless of completion order.
- **`completion_order`**: Drain handles with `temporal.workflow.select_any` and append each value in exact completion order.
- **`pickfirst`**: Launch branches inside `temporal.workflow.with_cancel_scope`, take the first winner via `select_any`, explicitly cancel the scope, and drain all losing handles before completing.

## Selector bias and cancellation ownership

`temporal.workflow.select_any` always scans handles strictly from index `0` to
`len - 1` on each activation turn. When multiple activities resolve in the same
activation, the lowest index always wins deterministically. Selecting a winner
never auto-cancels the other branches; callers own cancellation via
`CancellationScope.cancel()` and draining with `.WaitCancellationCompleted`.

## Deterministic live race demonstration

When `park_first: true` (allowed only for `pickfirst` with at least two items),
the first branch is routed to an intentionally unpolled queue
(`unpolled-${run_id}`) with `do_not_eagerly_execute: true`. The second branch
completes immediately on the worker's queue, making winner selection and queued
activity cancellation fully deterministic with zero sleeps.

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/parallel_activities
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue parallel-activities
```

3. Run any of the three modes via the Temporal CLI in terminal 3:

```sh
# Input-order fan-in
temporal workflow execute --workflow-id par-join --type run_parallel \
  --task-queue parallel-activities \
  --input '{"mode":"join_all","items":[10,20,30],"park_first":false}'

# Completion-order draining
temporal workflow execute --workflow-id par-order --type run_parallel \
  --task-queue parallel-activities \
  --input '{"mode":"completion_order","items":[10,20,30],"park_first":false}'

# Deterministic pick-first race with losing-branch cancellation
temporal workflow execute --workflow-id par-race --type run_parallel \
  --task-queue parallel-activities \
  --input '{"mode":"pickfirst","items":[3,9],"park_first":true}'
```

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --check
bash scripts/run-samples.sh --hermetic --sample parallel_activities
bash scripts/run-samples.sh --live --sample parallel_activities
```
