# `samples/hello_schedule`

Canonical standalone Blood Temporal sample demonstrating a real Temporal Schedule:

- Declarative paused schedule created via `temporal schedule create --paused` (`setup.schedules`)
- Explicitly triggered via `temporal schedule trigger` (deterministic, zero wall-clock wait)
- Triggered workflow execution resolved from `temporal schedule describe`, verified for exact `ReportOutput`, normalized history, and `TemporalScheduledById` schedule association
- Automatic `temporal schedule delete` cleanup

## Run locally

Start a local Temporal dev server in one terminal:

```sh
temporal server start-dev
```

```sh
# Terminal 1 (worker)
cd samples/hello_schedule
blood run -- --task-queue hello-schedule
```

```sh
# Terminal 2 (create, trigger, inspect, and clean up schedule)
cd samples/hello_schedule
blood run -- --create-schedule blood-report-demo
temporal schedule trigger --schedule-id blood-report-demo
temporal schedule describe --schedule-id blood-report-demo
temporal schedule delete --schedule-id blood-report-demo
```

## Verify via harness

```sh
scripts/run-samples.sh --hermetic --sample hello_schedule
scripts/run-samples.sh --live --sample hello_schedule
```
