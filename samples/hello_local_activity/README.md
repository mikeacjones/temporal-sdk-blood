# Hello Local Activity (`samples.hello_local_activity`)

Minimal runnable Temporal Blood application demonstrating:

- Local activity execution via `temporal.workflow.execute_local_activity(compute_quote.target(), ...)`
- Zero-derive plain DTOs (`QuoteInput`, `QuoteOutput`) with no `@derive(temporal.Data)` boilerplate
- Local activity recording via `MarkerRecorded` (`core_local_activity`) with zero remote `ActivityTaskScheduled` events
- Deterministic pure-Blood `WorkflowEnvironment` tests (`workflow_tests.blood`)
- Declarative live execution & normalized history contract (`expected.json`)

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/hello_local_activity
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue hello-local-activity
```

3. Execute the workflow via Temporal CLI in terminal 3:

```sh
temporal workflow execute \
  --address 127.0.0.1:7233 \
  --namespace default \
  --workflow-id hello-local-activity-1 \
  --type price_order \
  --task-queue hello-local-activity \
  --input '{"sku":"WIDGET-1","quantity":3}'
```

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --hermetic --sample hello_local_activity
bash scripts/run-samples.sh --live --sample hello_local_activity
```
