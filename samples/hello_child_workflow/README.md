# Hello Child Workflow (`samples.hello_child_workflow`)

Minimal runnable Temporal Blood application demonstrating:

- Parent workflow initiating a typed child workflow via `temporal.workflow.execute_child_workflow`
- Plain zero-derive parent DTOs (`ParentInput`, `ParentOutput`)
- Unified `@derive(temporal.Workflow)` on both parent (`run_parent`) and child (`greet_child`)
- Full multi-execution causality verification in `expected.json` (`expected_history` + `expected_children`)

## Run locally

1. Start a local Temporal dev server in terminal 1:

```sh
temporal server start-dev
```

2. Start the standalone Blood worker in terminal 2:

```sh
cd samples/hello_child_workflow
blood run -- --server 127.0.0.1:7233 --namespace default --task-queue hello-child-workflow
```

3. Execute the parent workflow via Temporal CLI in terminal 3:

```sh
temporal workflow execute \
  --address 127.0.0.1:7233 \
  --namespace default \
  --workflow-id hello-child-1 \
  --type run_parent \
  --task-queue hello-child-workflow \
  --input '{"name":"Temporal"}'
```

## Verify with the sample runner

```sh
bash scripts/run-samples.sh --hermetic --sample hello_child_workflow
bash scripts/run-samples.sh --live --sample hello_child_workflow
```
