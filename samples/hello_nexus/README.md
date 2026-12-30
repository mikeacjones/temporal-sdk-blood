# `samples/hello_nexus`

Canonical standalone Blood Temporal sample demonstrating Temporal Nexus:

- `@derive(temporal.NexusService)` (`Echo` service generating `EchoNexus` and `Echo.NexusDispatch`)
- Declarative Nexus endpoint provisioning (`setup.nexus_endpoints`) and automatic cleanup
- Synchronous `EchoNexus.echo` invoked via `temporal.workflow.create_nexus_client` and verified live against `temporal server start-dev`
- Workflow-backed asynchronous `EchoNexus.echo_async` (`start_workflow_run`) verified in `workflow_tests.blood`

## Run locally

```sh
temporal server start-dev
temporal operator nexus endpoint create \
  --name hello-nexus-endpoint \
  --target-namespace default \
  --target-task-queue hello-nexus
cd samples/hello_nexus
blood run -- --server 127.0.0.1:7233 --task-queue hello-nexus
```

## Verify via harness

```sh
scripts/run-samples.sh --hermetic --sample hello_nexus
scripts/run-samples.sh --live --sample hello_nexus
```
