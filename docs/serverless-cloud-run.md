# Serverless Workers on Google Cloud Run Worker Pools

Run versioned Temporal workers on **Google Cloud Run Worker Pools** using ordinary long-lived polling processes (`temporal.worker.cloud_run_config` + `temporal.worker.Worker.from_options_for_worker_pool` + `temporal.worker.RegisteredWorker.run` + `temporal.worker.ShutdownHandle.shutdown`).

> [!IMPORTANT]
> Cloud Run Worker Pools use long-lived pull workers with **no HTTP request-per-task listener** and **no AWS Lambda invocation time budget**.
> Local dev-server tests verify versioned polling, routing convergence, bounded `SIGTERM` draining, and invalid-version rejection. **Production Cloud Run Worker Pool support remains gated on real GCP pool smoke evidence** (scale from zero, completion, and scale down to zero) run under separate cloud authorization.

## Architecture

```mermaid
flowchart LR
    T["Temporal Server (Worker Deployment Version)"] -->|"Poll Workflow/Activity/Nexus Tasks"| W["Cloud Run Worker Pool Instance (PID 1)"]
    E["cloud-run-entrypoint.sh (--run)"] -->|"exec binary as PID 1"| W
    M["GCP Metadata Server (/computeMetadata/v1/instance/id)"] -->|"Metadata-Flavor: Google (1s bounded HTTP)"| W
    F["Bounded Fallback ID (CLOUD_RUN_FALLBACK_ID)"] -.->|"on timeout/error/malformed"| W
    S["Cloud Run Termination (SIGTERM, 10s window)"] -->|"std.sys.Signals watcher"| W
    W -->|"ShutdownHandle.shutdown() -> 5s drain"| D["Graceful Exit (code 0)"]
```

## Compute Configuration Wire Contract

Provision Worker Deployment compute configuration via the `temporal` CLI (no SDK compute-admin API is required for runtime parity).

Pinned upstream schema reference (`temporal/api/compute/v1/config.proto`):

| Message | Field | Number | Purpose |
|---|---|---:|---|
| `ComputeConfig` | `scaling_groups` | `1` | `map<string, ComputeConfigScalingGroup>` keyed by scaling group ID |
| `ComputeConfigScalingGroup` | `task_queue_types` | `1` | Optional task queue types served by this group |
| `ComputeConfigScalingGroup` | `region_ids` | `2` | Optional active namespace region filter |
| `ComputeConfigScalingGroup` | `provider` | `3` | Compute provider details (GCP Cloud Run Worker Pool) |
| `ComputeConfigScalingGroup` | `scaler` | `4` | Scaling rules (min/max/initial instances, utilization target, stabilization) |

## SDK APIs and Recipe Files

| Path | Responsibility |
|---|---|
| `pkg/temporal.worker/cloud_run.blood` | `format_cloud_run_identity` and `cloud_run_config(move config, instance_id)` enforcing non-blank ASCII `[A-Za-z0-9._-]`, raw ID `<= 128` bytes, formatted `cloud-run-<id>` identity `<= 256` bytes, and delegating to `WorkerConfig.for_worker_pool`. Preserves eager activities, tuner, pollers, cache, and `graceful_shutdown_period`. |
| `pkg/temporal.env/cloud_run_config.blood` | `CloudRunMetadata` (`MemoryOk`, `MemoryErr`, bounded non-blocking `Http` with `Metadata-Flavor: Google` check), `build_bounded_fallback_instance_id`, `resolve_cloud_run_instance_identity`, `load_cloud_run_worker_config`, and `wait_for_termination_signal` (stop channel + duplicate signal deduplication). |
| `scripts/serverless/cloud_run_main.blood` | Runnable worker host that opens `std.sys.Signals.open([.Term, .Int])` before `temporal.core.Runtime` threads spawn, configures observable stderr logging (`std.Log`), validates target post-plugin, supervises signals on the main thread, and drains cleanly. |
| `scripts/serverless/cloud-run-entrypoint.sh` | Stages an isolated Blood workspace using the exact consumer grants from `pkg/temporal.integration/package.blood` (adding `.Stdio` only on the staged executable), verifies (`--check`), builds (`--build-only <out>`), and launches via `exec` as PID 1 (`--run`). |
| `pkg/temporal.integration/cloud_run_worker_tests.blood` | Live dev-server subprocess E2E test verifying deployment registration, routing convergence, in-flight `SIGTERM` + duplicate `SIGTERM` graceful drain, shutdown logs, deployment-version history evidence, and invalid-version non-zero exit. |

## Environment Variables and Identity Precedence

| Variable | Required | Behavior |
|---|---|---|
| `TEMPORAL_ADDRESS`, `TEMPORAL_NAMESPACE`, credentials | Yes (via `load_client_config_from_env`) | Standard Temporal client environment config |
| `TEMPORAL_TASK_QUEUE` | Yes | Non-blank task queue dedicated to this deployment |
| `TEMPORAL_DEPLOYMENT_NAME` | Yes | Non-blank Worker Deployment name |
| `TEMPORAL_BUILD_ID` | Yes | Immutable non-blank build ID per Cloud Run Worker Pool revision |
| `TEMPORAL_VERSIONING_BEHAVIOR` | No | `auto_upgrade` (default) or `pinned`; other values fail fast |
| `CLOUD_RUN_INSTANCE_ID` | No | Explicit override for local testing (strictly validated) |
| `CLOUD_RUN_METADATA_ENDPOINT` | No | Defaults to `http://metadata.google.internal` |
| `CLOUD_RUN_FALLBACK_ID` | No | Generated once per container start by `cloud-run-entrypoint.sh --run` |

Identity precedence:

1. `CLOUD_RUN_INSTANCE_ID` (explicit override; rejects invalid bytes/length immediately)
2. `GET /computeMetadata/v1/instance/id` with `Metadata-Flavor: Google` on both request and response, bounded timeout (`1s`), response size cap (`8 KiB`), and raw ID validation (`<= 128` bytes, `[A-Za-z0-9._-]`)
3. `build_bounded_fallback_instance_id(CLOUD_RUN_FALLBACK_ID)` (sanitized `[A-Za-z0-9._-]`, `<= 128` bytes, never empty)

## Container Recipe

Use the checked-in multi-stage container build at `scripts/serverless/Dockerfile.cloud-run` (`debian:bookworm-slim` with `ca-certificates`, Blood `0.0.30`, and the shipped `v0.1.0-core.1` Core archive from `pkg/temporal.core/package.blood`). It builds via `scripts/serverless/cloud-run-entrypoint.sh --build-only /out/cloud-run-worker` and launches `["/usr/local/bin/cloud-run-entrypoint.sh", "--run", "/usr/local/bin/cloud-run-worker"]` as **PID 1** so `SIGTERM` goes directly to the worker:

```sh
docker build -f scripts/serverless/Dockerfile.cloud-run -t temporal-blood-cloud-run:local .
```

## Graceful Shutdown and Expected Logs

Google Cloud Run sends `SIGTERM` and grants a **10-second** window before `SIGKILL`.
The recipe configures `graceful_shutdown_period = 5s` by default, leaving ~5 seconds for Core finalization and process exit.

1. `std.sys.Signals.open([.Term, .Int])` runs **before** `temporal.core.Runtime` spawns threads so Linux worker threads inherit the blocked signal mask.
2. `wait_for_termination_signal` drains duplicate signal bursts so shutdown triggers once cleanly.
3. `ShutdownHandle.shutdown()` initiates Core graceful shutdown; in-flight activities observe `temporal.activity.wait_for_worker_shutdown()`.
4. Uncooperative activities or Core finalization exceeding the 10-second Cloud Run window will be killed by `SIGKILL` and retried by Temporal Server according to the activity's `start_to_close_timeout` / `heartbeat_timeout` and retry policy.

Expected structured stderr log sequence:

```text
[info] : cloud_run worker starting identity=cloud-run-<id> instance_id=<id> namespace=<ns> task_queue=<tq> deployment=<dep> build_id=<build>
[info] : cloud_run worker polling identity=cloud-run-<id> task_queue=<tq> deployment=<dep> build_id=<build>
[info] : cloud_run activity started; waiting for worker shutdown
[info] : cloud_run worker shutdown requested signal=Signal.Term identity=cloud-run-<id>
[info] : cloud_run activity observed worker shutdown; completing
[info] : cloud_run worker drained identity=cloud-run-<id>
```

## Local Verification & Verification Status

| Verification Layer | Status | Evidence |
|---|---|---|
| Shell fixtures (`verify-provider.sh`, `Dockerfile.cloud-run`, dual-gate, redaction, 5 failure classes, `SIGTERM` trap) | **Locally verified** | `bash scripts/serverless/verify-provider-test.sh` |
| Pure config & host adapter tests (`cloud_run_config`, `CloudRunMetadata`, `wait_for_termination_signal`) | **Locally verified** | `pkg/temporal.worker/cloud_run_tests.blood`, `pkg/temporal.env/cloud_run_config_tests.blood` |
| Hermetic provider failure-class lifecycle tests (`Core.Memory`, duplicate `SIGTERM`) | **Locally verified** | `pkg/temporal.integration/provider_lifecycle_tests.blood` |
| Live Temporal dev-server E2E (`temporal server start-dev`) | **Locally verified** | `pkg/temporal.integration/cloud_run_worker_tests.blood`, `pkg/temporal.integration/provider_lifecycle_tests.blood` (`@tag("live-server", "core-ffi")`) |
| Live GCP Cloud Run Worker Pool deployment & scale-to-zero | **Cloud verification pending** | Requires separate GCP credentials & authorization (`TEMPORAL_ALLOW_CLOUD_WRITES=1`) |

```sh
bash scripts/serverless/cloud-run-entrypoint.sh --check
bash scripts/serverless/verify-provider.sh --provider cloud-run --mode check
bash scripts/serverless/verify-provider.sh --provider cloud-run --mode dry-run
blood test -k cloud_run --fail-fast pkg/temporal.worker pkg/temporal.env
blood test -k CloudRunMetadata --fail-fast pkg/temporal.env
blood test -k wait_for_termination_signal --fail-fast pkg/temporal.env
TEMPORAL_CLI_PATH="$(command -v temporal)" bash scripts/serverless/verify-provider.sh --provider cloud-run --mode local
```

## GCP Cloud Run Worker Pool Smoke & Cleanup Runbook

> [!WARNING]
> Do not execute the commands below without separate cloud credentials and infrastructure authorization.

Use the unified safe-by-default CLI (dual-gated: requires **both** `--allow-cloud-writes` and `TEMPORAL_ALLOW_CLOUD_WRITES=1`):

```sh
TEMPORAL_ALLOW_CLOUD_WRITES=1 bash scripts/serverless/verify-provider.sh \
  --provider cloud-run --mode cloud --allow-cloud-writes \
  --evidence-dir ./evidence/cloud-run --timeout 120
```

`--mode cloud` runs `EXIT`/`INT`/`TERM` traps backed by a journal (`journal.tsv`) for idempotent cleanup and residual-resource verification, redacts secrets, and classifies failures deterministically (`wrong_deployment`, `bad_role`, `quota_denied`, `scaling_timeout`, `interrupted_cleanup`, `preflight_error`).

Manual CLI steps (flags verified against `temporal` CLI `1.10.1` / Server `1.32.2`):

   ```sh
   temporal worker deployment create-version \
       --namespace "${TEMPORAL_NAMESPACE}" \
       --deployment-name "${TEMPORAL_DEPLOYMENT_NAME}" \
       --build-id "${TEMPORAL_BUILD_ID}" \
       --gcp-cloud-run-project "${GCP_PROJECT}" \
       --gcp-cloud-run-region "${GCP_REGION}" \
       --gcp-cloud-run-worker-pool "${GCP_WORKER_POOL}" \
       --gcp-cloud-run-service-account "${GCP_SERVICE_ACCOUNT}" \
       --gcp-cloud-run-min-instances 0 \
       --gcp-cloud-run-max-instances 3 \
       --gcp-cloud-run-initial-instances 1 \
       --gcp-cloud-run-utilization-target 0.75 \
       --gcp-cloud-run-scale-down-stabilization-duration 5m

   temporal worker deployment set-current-version \
       --namespace "${TEMPORAL_NAMESPACE}" \
       --deployment-name "${TEMPORAL_DEPLOYMENT_NAME}" \
       --build-id "${TEMPORAL_BUILD_ID}"
   ```

2. **Record real pool evidence**:
   - Timestamped scale-from-zero event (instance count `0 -> >= 1`).
   - `temporal workflow describe` showing `versioning_info.deployment_version` and `behavior`.
   - `temporal workflow show` confirming `WorkflowTaskCompleted` attributes (`versioning_behavior`, `deployment_version`).
   - Cloud Logging stderr lines showing startup identity, polling, `SIGTERM` shutdown requested, and `drained`.
   - Timestamped scale-down event back to `0` after stabilization duration elapses.

3. **Cleanup**:

   ```sh
   temporal worker deployment delete-version \
       --namespace "${TEMPORAL_NAMESPACE}" \
       --deployment-name "${TEMPORAL_DEPLOYMENT_NAME}" \
       --build-id "${TEMPORAL_BUILD_ID}"

   gcloud beta run worker-pools delete "${GCP_WORKER_POOL}" \
       --project "${GCP_PROJECT}" \
       --region "${GCP_REGION}" \
       --quiet
   ```
