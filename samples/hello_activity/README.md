# Hello Activity (`samples.hello_activity`)

Minimal runnable Temporal Blood application demonstrating:

- Zero-derive plain DTOs (`GreetInput`, `GreetOutput`) with no `@derive(temporal.Data)` boilerplate
- Unified `@derive(temporal.Workflow)` (`say_hello`) and `@derive(temporal.Activity)` (`greet`)
- Direct typed activity invocation (`temporal.workflow.execute_activity(greet.target(), input, ...)`)
- Worker registration with `temporal.WorkerOptions` and `temporal.worker.Worker.from_options`, plus an optional `--client <name>` mode
- Deterministic pure-Blood `WorkflowEnvironment` tests, including interactive pending-activity inspection and manual resolution (`workflow_tests.blood`)
- Declarative live execution & normalized history contract (`expected.json`)

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/hello_activity
blood run
```

3. Run the Blood client in terminal 3:

```sh
cd samples/hello_activity
blood run -- --client Ada
```

Expected client output:

```text
Hello, Ada!
```

Both worker and client modes honor `--server`, `--namespace`, and `--task-queue`.

You can also execute the workflow via the Temporal CLI:

```sh
temporal workflow execute \
  --address 127.0.0.1:7233 \
  --namespace default \
  --workflow-id hello-activity-1 \
  --type say_hello \
  --task-queue hello-activity \
  --input '{"name":"Temporal"}'
```

## Verify with the sample runner

```sh
# Deterministic pure-Blood workflow tests (VM + native release)
bash scripts/run-samples.sh --hermetic --sample hello_activity

# Full live dev-server run verifying exact JSON output and normalized event history
bash scripts/run-samples.sh --live --sample hello_activity
```
