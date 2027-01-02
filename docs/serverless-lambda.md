# Hosting Versioned Workers on AWS Lambda

`temporal-sdk-blood` provides an invocation-scoped AWS Lambda worker runner and custom runtime host adapter matching `temporalio/sdk-rust`'s `contrib/aws-lambda-worker` lifecycle.

- Pure runner orchestration lives in `pkg/temporal.worker/lambda.blood` (`caps: [.Scheduler]`, zero FFI, zero `.Clock`).
- Host environment config, deadline conversion, secret redaction, and the `std.sys.Net` HTTP/1.1 Lambda Runtime API client live in `pkg/temporal.env/lambda_config.blood` (`caps: [.Env, .Fs, .Net, .Process]`, zero FFI).
- Runnable custom runtime entrypoint and offline staging build script live in `scripts/serverless/lambda_main.blood` and `scripts/serverless/lambda-bootstrap.sh`.

The Lambda event payload is **always ignored and discarded**. Temporal tasks are polled directly from Temporal Server over a versioned Task Queue — never pushed through the Lambda invocation body.

## Invocation Budget & Deadline Lifecycle

```mermaid
flowchart TD
    A["GET /2018-06-01/runtime/invocation/next"] --> B["Sample Wall Clock Once & Compute Remaining"]
    B --> C["Preliminary Deadlines (grace = 0)"]
    C --> D["Setup: Fresh Client + Worker.new_for_lambda"]
    D -->|"Setup error or elapsed >= shutdown_at"| E["Close Unstarted Worker/Client + Bounded Cleanup"]
    E --> F["POST /error (Runner Stays Healthy)"]
    D -->|"Setup OK"| G["Recompute Deadlines (Original Start + Post-Plugin Grace)"]
    G --> H["Worker.run Until shutdown_at"]
    H -->|"Finished early"| I["Bounded Cleanup Once + Close Client Once"]
    H -->|"Reached shutdown_at"| J["ShutdownHandle.shutdown -> Core Drain"]
    J -->|"Drained before drain_deadline"| I
    J -->|"Exceeded drain_deadline"| K["Mark Retired Permanently + Concurrent Cleanup Once"]
    K --> L["POST /error FIRST -> Retire Process"]
    I -->|"Run OK"| M["POST /response {} (Runner Stays Warm)"]
    I -->|"Run Failed"| L
```

Default budget breakdown for a **30-second** invocation with the default **5-second** `graceful_shutdown_period`:

| Phase | Offset from `start` | Purpose |
|---|---:|---|
| `shutdown_at` | 21.9 s | Call `ShutdownHandle.shutdown()` so `Worker.run` initiates Core drain |
| `drain_deadline` | 27.9 s | `graceful_shutdown_period` (5 s) + `worker_shutdown_buffer` (1 s) |
| `response_deadline` | 29.9 s | `drain_deadline` + `shutdown_hook_buffer` (2 s) |
| `invocation_deadline` | 30.0 s | Reserved `response_buffer` (0.1 s) for returning `/response` or `/error` |

Setup time is **charged against the original invocation budget**: if setup takes 4 s, the worker polls for 17.9 s before `shutdown_at`. Positive sub-millisecond `graceful_shutdown_period` values are rounded up to whole milliseconds. The strict minimum invocation budget with the default 5 s grace is **> 9.1 s**.

### Warm Reuse & Retirement Semantics

- **Stays healthy (warm reuse allowed):** normal completion, clean shutdown drain before `drain_deadline`, setup failure, setup timeout/budget exhaustion, or concurrent single-flight rejection.
- **Permanently retired (unhealthy):** fatal worker run failure or drain overrun past `drain_deadline` (even if the worker eventually returns `.Ok(())`). On fatal outcomes, the runtime loop POSTs a sanitized `/error` **before** exiting and never polls `/next` again.

## Configuration & Precedence

`temporal.env.load_lambda_config()` resolves client TOML configuration with this precedence:

1. `TEMPORAL_CONFIG_FILE` (explicit path; must exist)
2. `$LAMBDA_TASK_ROOT/temporal.toml` (optional)
3. `./temporal.toml` (optional)
4. Environment variables only when no file exists

Required adapter environment variables:

| Variable | Purpose |
|---|---|
| `AWS_LAMBDA_RUNTIME_API` | Provided by AWS Lambda custom runtime (`host:port`) |
| `TEMPORAL_TASK_QUEUE` | Versioned Task Queue polled by this Lambda worker |
| `TEMPORAL_DEPLOYMENT_NAME` | Worker Deployment name (adapter-specific key) |
| `TEMPORAL_BUILD_ID` | Worker Deployment build ID (adapter-specific key) |

Optional adapter environment variables:

| Variable | Default | Purpose |
|---|---|---|
| `TEMPORAL_VERSIONING_BEHAVIOR` | `auto_upgrade` | `auto_upgrade` or `pinned` |
| `TEMPORAL_NAMESPACE` | `default` | Target namespace when calling `load_lambda_target()` |
| `TEMPORAL_CONFIG_FILE` | unset | Explicit TOML client config path |

Standard `TEMPORAL_ADDRESS`, `TEMPORAL_NAMESPACE`, `TEMPORAL_API_KEY`, `TEMPORAL_TLS_*`, and `TEMPORAL_GRPC_META_*` variables apply as documented by `temporal.load_client_config_from_env()`.

### Security & Secret Redaction

`sanitize_lambda_error_message()` strips control characters, bounds length to 256 bytes, and redacts messages containing secret markers (`api_key`, `authorization`, `bearer `, `secret`, `token`, `password`, `private_key`, `-----begin`, `aws_access_key`, `x-api-key`) before logging or POSTing to `/error` or `/init/error`. Invocation payloads are never logged.

## Packaging (`provided.al2023`)

Blood's standalone script mode only supports stdlib imports, so `scripts/serverless/lambda-bootstrap.sh` stages `scripts/serverless/lambda_main.blood` into an ephemeral offline workspace carrying the exact grants of `pkg/temporal.integration/package.blood` (`allow_ffi: true` strictly on `temporal.core`).

```sh
# Validate workspace layout, grants, and Blood toolchain:
bash scripts/serverless/lambda-bootstrap.sh --check

# Build release bootstrap binary on matching Linux x64 or arm64 host:
bash scripts/serverless/lambda-bootstrap.sh --output ./bootstrap

# Package bootstrap at the root of function.zip:
zip -j function.zip ./bootstrap
```

A checked-in multi-stage container build targeting `public.ecr.aws/lambda/provided:al2023` (`linux/amd64` default, zero secrets baked in) is available at `scripts/serverless/Dockerfile.lambda`. It builds against Blood `0.0.30` and the shipped `v0.1.0-core.1` Core archive (`pkg/temporal.core/package.blood`) and installs `bootstrap` at `${LAMBDA_RUNTIME_DIR}/bootstrap` (`chmod 755`):

```sh
docker build -f scripts/serverless/Dockerfile.lambda -t temporal-blood-lambda:local .
```

Deploy to AWS Lambda using runtime `provided.al2023` and handler `bootstrap` on the matching CPU architecture (`x86_64` or `arm64`).

## Provisioning & Verification (`verify-provider.sh`)

Serverless workers require Worker Deployment Versioning enabled with matching `deployment_name`, `build_id`, and `task_queue`. Use the unified safe-by-default CLI `scripts/serverless/verify-provider.sh` (defaults to `--mode dry-run`):

```sh
# Validate Dockerfile.lambda, lambda-bootstrap.sh --check, and env formats:
bash scripts/serverless/verify-provider.sh --provider lambda --mode check

# Print exact Temporal CLI and AWS commands without mutating anything:
bash scripts/serverless/verify-provider.sh --provider lambda --mode dry-run

# Run the live dev-server provider_lifecycle E2E test:
bash scripts/serverless/verify-provider.sh --provider lambda --mode local

# Opt-in live AWS verification (dual-gated: BOTH flag AND env var required):
TEMPORAL_ALLOW_CLOUD_WRITES=1 bash scripts/serverless/verify-provider.sh \
  --provider lambda --mode cloud --allow-cloud-writes \
  --evidence-dir ./evidence/lambda --timeout 120
```

`--mode cloud` installs `EXIT`/`INT`/`TERM` traps backed by a journal (`journal.tsv`) for idempotent cleanup and residual-resource verification, redacts secrets (`TEMPORAL_API_KEY`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `Authorization: Bearer ...`, PEM keys), and classifies failures deterministically (`wrong_deployment`, `bad_role`, `quota_denied`, `scaling_timeout`, `interrupted_cleanup`, `preflight_error`).

## Verification Status & Live AWS Lambda Smoke Runbook

| Verification Layer | Status | Evidence |
|---|---|---|
| Shell fixtures (`verify-provider.sh`, `Dockerfile.lambda`, dual-gate, redaction, 5 failure classes, `SIGTERM` trap) | **Locally verified** | `bash scripts/serverless/verify-provider-test.sh` |
| Hermetic virtual-clock runner tests | **Locally verified** | `pkg/temporal.worker/lambda_tests.blood` |
| Host adapter & loopback Runtime API tests | **Locally verified** | `pkg/temporal.env/lambda_config_tests.blood` |
| Hermetic provider failure-class lifecycle tests (`Core.Memory`) | **Locally verified** | `pkg/temporal.integration/provider_lifecycle_tests.blood` |
| Live Temporal dev-server E2E (`temporal server start-dev`) | **Locally verified** | `pkg/temporal.integration/lambda_worker_tests.blood`, `pkg/temporal.integration/provider_lifecycle_tests.blood` (`@tag("live-server", "core-ffi")`) |
| Live AWS Lambda deployment & compute trigger | **Cloud verification pending** | Requires separate AWS credentials & authorization (`TEMPORAL_ALLOW_CLOUD_WRITES=1`) |

To complete cloud verification against a real AWS account, run `verify-provider.sh --provider lambda --mode cloud --allow-cloud-writes` with `TEMPORAL_ALLOW_CLOUD_WRITES=1` and record:

1. Cold trigger starting the `bootstrap` process and registering the deployment version.
2. Completion of queued workflows on the versioned task queue.
3. A second warm invocation reusing the healthy process with a fresh client/worker pair.
4. Clean shutdown drain before `drain_deadline`, HTTP 202 acknowledgement on `/response`, and `residual_resources: 0` in `summary.json`.
