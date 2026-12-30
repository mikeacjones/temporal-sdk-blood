# Activity Retry (`samples.activity_retry`)

Standalone runnable Temporal Blood application demonstrating Temporal-managed
activity retries, timeout scopes, failure classification, and heartbeat checkpoint
recovery across attempts:

- Single remote `process_batch` activity scheduled with `RetryPolicy` (`initial_interval: 100ms`, `backoff_coefficient: 2.0`, `maximum_interval: 200ms`, `maximum_attempts: 3`, `non_retryable_error_types: ["BatchTooLarge"]`)
- Explicit `start_to_close_timeout` (10 s), `schedule_to_close_timeout` (35 s), and `heartbeat_timeout` (3 s)
- Retryable (`TransientBatch`) vs. non-retryable (`InvalidBatch` and policy-excluded `BatchTooLarge`) error classification
- Progress checkpointing via `temporal.activity.heartbeat(2u64)` and recovery via `temporal.activity.heartbeat_details<u64>()`
- Deterministic pure-Blood `WorkflowEnvironment` retry simulation and `temporal.activity.TestEnvironment` checkpoint tests (`workflow_tests.blood`)
- Multi-case live execution and normalized history contract (`expected.json`)

## Timeout scopes

| Scope | Value | What it bounds |
|---|---|---|
| `start_to_close_timeout` | `10s` | Each individual attempt once picked up by a worker |
| `schedule_to_close_timeout` | `35s` | Total elapsed time across scheduling, all retry backoffs, and attempts |
| `heartbeat_timeout` | `3s` | Maximum silence between heartbeats during a running attempt |

## Retryable vs. non-retryable failures

- `InvalidBatch` (`total == 0`) uses `temporal.Failure.non_retryable(...)`, so Temporal stops retrying immediately regardless of policy.
- `BatchTooLarge` (`total > 100`) uses `temporal.Failure.application(...)` and is listed in `non_retryable_error_types`, so the retry policy suppresses backoff and fails immediately.
- `TransientBatch` is retryable and backs off exponentially (`100ms`, then capped at `200ms`) up to `maximum_attempts: 3`.

## Heartbeat throttling and checkpoint recovery

Temporal SDKs throttle heartbeat RPCs between the worker and the server (and flush
the latest recorded checkpoint when an activity attempt fails). Because a retry may
execute on a different worker, checkpoint state must always be read from
`temporal.activity.heartbeat_details<u64>()` rather than inferred from `attempt`.
External side effects performed per item should be idempotent because a worker crash
between executing item `k` and flushing heartbeat `k` may cause item `k` to run again.

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/activity_retry
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue activity-retry
```

3. Execute the workflow via the Temporal CLI in terminal 3:

```sh
temporal workflow execute \
  --address 127.0.0.1:7233 \
  --namespace default \
  --workflow-id activity-retry-1 \
  --type retry_batch \
  --task-queue activity-retry \
  --input '{"total":5}'
```

Expected output:

```json
{"attempt":2,"resumed_from":2,"processed":3}
```

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --check
bash scripts/run-samples.sh --hermetic --sample activity_retry
bash scripts/run-samples.sh --live --sample activity_retry
```
