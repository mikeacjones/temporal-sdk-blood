# Hello Signal, Query, and Update (`samples.hello_signal_query_update`)

Minimal runnable Temporal Blood application demonstrating:

- Stateful `@derive(temporal.Workflow)` `pub service` (`Counter`) with `@temporal.Init`, `@temporal.Signal`, `@temporal.Query`, and validated `@temporal.Update`
- Compile-time read-only query helper requiring only `temporal.workflow.View`
- Zero-derive plain input DTO (`CounterInput`) and `Counter.serve_session` registration
- Rejected update validation leaving workflow state unchanged
- Deterministic pure-Blood `WorkflowEnvironment` tests (`workflow_tests.blood`)
- Declarative live interaction steps and normalized history contract (`expected.json`)

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/hello_signal_query_update
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue hello-signal-query-update
```

3. Start and interact with the workflow via Temporal CLI in terminal 3:

```sh
temporal workflow start \
  --address 127.0.0.1:7233 \
  --namespace default \
  --workflow-id counter-1 \
  --type Counter \
  --task-queue hello-signal-query-update \
  --input '{"initial":10}'

temporal workflow query --workflow-id counter-1 --type get_counter
temporal workflow signal --workflow-id counter-1 --name increment --input 5
temporal workflow update execute --workflow-id counter-1 --name set_counter --input 42
temporal workflow signal --workflow-id counter-1 --name complete
```

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --hermetic --sample hello_signal_query_update
bash scripts/run-samples.sh --live --sample hello_signal_query_update
```
