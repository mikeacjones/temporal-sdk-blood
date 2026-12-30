# Hello Timer (`samples.hello_timer`)

Minimal runnable Temporal Blood application demonstrating:

- Durable timers via `temporal.workflow.sleep(std.time.millis(...))` using native `std.time.Duration`
- Zero-derive plain DTOs (`TimerInput`, `TimerOutput`) with no `@derive(temporal.Data)` boilerplate
- Unified `@derive(temporal.Workflow)` (`wait_timer`)
- Auto time-skipping in pure-Blood `WorkflowEnvironment` tests (`workflow_tests.blood`)
- Live dev-server execution and normalized event-history verification (`expected.json`)

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/hello_timer
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue hello-timer
```

3. Execute the workflow via Temporal CLI in terminal 3:

```sh
temporal workflow execute \
  --address 127.0.0.1:7233 \
  --namespace default \
  --workflow-id hello-timer-1 \
  --type wait_timer \
  --task-queue hello-timer \
  --input '{"label":"reminder","delay_ms":100}'
```

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --hermetic --sample hello_timer
bash scripts/run-samples.sh --live --sample hello_timer
```
