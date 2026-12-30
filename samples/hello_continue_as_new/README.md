# Hello Continue-As-New (`samples.hello_continue_as_new`)

Minimal runnable Temporal Blood application demonstrating:

- Multi-run state handoff via `temporal.workflow.continue_as_new`
- Unified `@derive(temporal.Workflow)` (`run_paginated`) with `fails { temporal.Failure }`
- Explicit multi-run chain verification in `expected.json` (`expected_runs` with carried input and final output)
- Deterministic pure-Blood `WorkflowEnvironment` tests (`workflow_tests.blood`)

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/hello_continue_as_new
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue hello-continue-as-new
```

3. Execute the workflow via Temporal CLI in terminal 3:

```sh
temporal workflow execute \
  --address 127.0.0.1:7233 \
  --namespace default \
  --workflow-id hello-continue-as-new-1 \
  --type run_paginated \
  --task-queue hello-continue-as-new \
  --input '["step-1"]'
```

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --hermetic --sample hello_continue_as_new
bash scripts/run-samples.sh --live --sample hello_continue_as_new
```
