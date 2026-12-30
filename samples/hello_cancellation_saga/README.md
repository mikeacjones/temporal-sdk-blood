# `samples/hello_cancellation_saga`

Canonical standalone Blood Temporal sample demonstrating heartbeat-delivered activity cancellation and detached Saga compensation:

- Heartbeat-enabled `SagaWork.long_running_work` activity using `temporal.activity.heartbeat` and cancellation-aware `temporal.activity.sleep`
- `WaitCancellationCompleted` activity cancellation delivery
- `Failure.is_canceled()` detection across the `ActivityFailure -> CanceledFailure` cause chain
- Detached cleanup (`SagaWork.compensate_work`) inside `temporal.workflow.with_detached_cancellation` returning a deterministic `SagaReceipt`
- Unhandled cancellation boundary test in `workflow_tests.blood`

## Run locally

```sh
# 1. Start a local Temporal dev server
temporal server start-dev

# 2. Run the Blood worker from this directory
cd samples/hello_cancellation_saga
blood run -- --server 127.0.0.1:7233 --task-queue hello-cancellation-saga

# 3. Start and cancel the workflow
temporal workflow start \
  --workflow-id hello-cancellation-saga-demo \
  --type run_cancellation_saga \
  --task-queue hello-cancellation-saga \
  --input '{"order_id":"ord-1001","max_ticks":150}'
temporal workflow cancel --workflow-id hello-cancellation-saga-demo
temporal workflow result --workflow-id hello-cancellation-saga-demo
```

## Verify via harness

```sh
scripts/run-samples.sh --hermetic --sample hello_cancellation_saga
scripts/run-samples.sh --live --sample hello_cancellation_saga
```
