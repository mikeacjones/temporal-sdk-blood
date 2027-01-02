# Preview Server Compatibility Matrix & Lane Evidence

Opt-in disposable server lane for Time Skipping V2 and upstream-dependent Nexus
protocol tests (issue #43). Default CI and `blood test --tag live-server` remain
isolated on Temporal CLI `1.10.0`.

## Lane Architecture

```mermaid
flowchart LR
    Runner["scripts/run-preview-server.sh"] --> Validate["Validate CLI --version, go version -m, SHA-256"]
    Validate --> Config["Resolve dynamic config key (auto or explicit)"]
    Config --> Blood["blood test pkg/temporal.integration --tag preview-server"]
    Blood --> Server["Disposable loopback dev server (port 0, ui=false)"]
    Server --> Probes["GetSystemInfo, DescribeNamespace, V2 or Nexus probes"]
    Probes --> Sanitize["Allowlist & redact JSON evidence"]
    Sanitize --> Artifact[".artifacts/preview-server/<case>/evidence.json"]
```

## Pinned Server Candidates

| Case | CLI | Server | `api-go` | UI | Dynamic Configuration | Linux amd64 Archive SHA-256 |
| --- | --- | --- | --- | --- | --- | --- |
| `baseline-v2` | `1.10.1` | `1.32.2` | `v1.63.5` | `2.56.4` | `frontend.WorkflowTimeSkippingEnabled=true` | `4c1500e2ce2d4de136e5fe8852d9b7f82eb62f19b6b383b3e0c040519a9d20b1` |
| `baseline-v2-disabled` | `1.10.1` | `1.32.2` | `v1.63.5` | `2.56.4` | _(none — negative control)_ | `4c1500e2ce2d4de136e5fe8852d9b7f82eb62f19b6b383b3e0c040519a9d20b1` |
| `v2` | `1.11.0` | `1.33.0` | `v1.64.3` | `2.57.0` | `system.workflowTimeSkippingEnabled=true` | `aa4f18975ef08c367052549568e06f94038a6c3755c4581fa1556f5eb62fa24f` |
| `standalone-nexus` | `1.10.1` | `1.32.2` | `v1.63.5` | `2.56.4` | `nexusoperation.enableStandalone=true` | `4c1500e2ce2d4de136e5fe8852d9b7f82eb62f19b6b383b3e0c040519a9d20b1` |

Linux amd64 digests were verified directly against `checksums.txt` on the
official `temporalio/cli` GitHub releases (`v1.10.1` and `v1.11.0`).

## Compatibility Matrix

| Capability / Feature | Wire Field / Enum | `1.10.1` / `1.32.2` (`api-go v1.63.5`) | `1.11.0` / `1.33.0` (`api-go v1.64.3`) | `api-go v1.64.6+` (no pinned CLI yet) | Status |
| --- | --- | --- | --- | --- | --- |
| `SystemCapabilities.nexus` | `GetSystemInfoResponse` `2 → 11` | `true` (live verified) | Candidate (not run locally) | Schema present | Supported on baseline |
| `standalone_nexus_operation` | `NamespaceInfo.Capabilities` `1 → 7 → 11` | `true` (live verified via `standalone-nexus`) | Candidate (not run locally) | Schema present | Supported on baseline |
| Time Skipping V2 fast-forward | `StartWorkflowExecution` `29`, `PollWorkflowExecutionTimeSkipping` | **Pass** with `frontend.WorkflowTimeSkippingEnabled=true` (1h in 15ms wall time) | Candidate with `system.workflowTimeSkippingEnabled=true` | Schema present | Verified on `1.32.2` |
| Time Skipping V2 disabled control | `PollWorkflowExecutionTimeSkipping` | **Rejected** (`status=12`: `"The Time-Skipping feature is not enabled for namespace."`) | Expected rejected | — | Verified negative control |
| `FAST_FORWARD_INCOMPLETE` | `FastForwardPollingResult = 4` | Absent in `v1.63.5` (returns code `3` with end reason) | Absent in `v1.64.3` | Schema present | Unsupported |
| Propagated Nexus serialization context | `StartWorkflowExecution` `30`, `ExtendedInfo` `10` | Absent in `v1.63.5` | Schema present in `v1.64.3` | Schema present | Unsupported (no positive live test yet) |
| Standalone Nexus batch operations | `NamespaceInfo.Capabilities` `1 → 7 → 18` | `null` / absent | Absent in `v1.64.3` | Schema present | Unsupported (no positive live test yet) |
| Standalone Nexus handler callbacks | `NamespaceInfo.Capabilities` `1 → 7 → 19` | `null` / absent | Absent in `v1.64.3` | Schema present | Unsupported (no positive live test yet) |
| Automatic activity rescheduling | `NamespaceInfo.Capabilities` `1 → 7 → 20` | `null` / absent | Absent in `v1.64.3` | Schema present | Unsupported (no positive live test yet) |

> [!NOTE]
> Unproven Nexus variants (propagated serialization context, batch operations
> cap 18, handler callbacks cap 19, automatic activity rescheduling cap 20) and
> `FAST_FORWARD_INCOMPLETE` (enum 4) remain marked unsupported until a capable
> CLI build is pinned and positive live behavior tests land.

## Observed Local Live Evidence (`CLI 1.10.1` / `Server 1.32.2` / `api-go v1.63.5`)

Executed on macOS arm64 (`/opt/homebrew/bin/temporal`, SHA-256
`5047d18a2409835977f26ab4a9f4b97e83f0704315bb2621d3df5081f0254b42`):

### `baseline-v2` (positive V2 probe)

- Dynamic config: `frontend.WorkflowTimeSkippingEnabled=true`
- Workflow execution timeout: 24h; durable timer: 2h; requested fast-forward: 1h (`3,600,000 ms`)
- `PollWorkflowExecutionTimeSkipping` (with `workflow_id` only, no `run_id`):
  returned `FAST_FORWARD_COMPLETED` (code `2`)
- Observed elapsed times: `virtual_elapsed_ms: 3600000`, `wall_elapsed_ms: 15`, total case `elapsed_seconds: 3`
- Capabilities observed: `system_nexus: true`, `standalone_nexus_operation: true`, `standalone_nexus_operation_batch_operations: null`, `standalone_nexus_operation_nexus_handler_callbacks: null`, `automatic_activity_rescheduling: null`, `v2_time_skipping: true`
- **Important Server 1.32.2 wire quirk observed:** `DescribeWorkflowExecution`
  returns `workflow_extended_info` (`8`) → `time_skipping_info` (`9`), **but
  `TimeSkippingInfo.fast_forward_info` (`4`) is absent/cleared after completion**
  on Server `1.32.2`. The matching `fast_forward_id`, `fast_forward_duration`
  (`3,600,000 ms`), and `has_completed: true` are returned on
  `PollWorkflowExecutionTimeSkippingResponse.fast_forward_info` (`3`).
- **Timeout interaction observed:** When `workflow_execution_timeout_ms` was 5m
  (shorter than the 1h fast-forward), Server `1.32.2` fast-forwarded past the
  execution timeout in `1,010 ms` and returned
  `FAST_FORWARD_POLLING_RESULT_FAST_FORWARD_FAILED` (code `3`) with reason
  `"the execution ended before the fast-forward completed"`.

### `baseline-v2-disabled` (negative control)

- Dynamic config: _(none)_
- `PollWorkflowExecutionTimeSkipping` rejected with gRPC status `12`
  (`UNIMPLEMENTED`): `"The Time-Skipping feature is not enabled for namespace."`
- Capabilities observed: `system_nexus: true`, `standalone_nexus_operation: true`, `v2_time_skipping: false`

### `standalone-nexus` (existing fixture + capability probe)

- Dynamic config: `nexusoperation.enableStandalone=true`
- Reused `live dev server standalone nexus sync, async token, failure, cancel, describe, and cleanup`
  unmodified: `passed=1`
- Companion capability and concurrent-server isolation probe: `passed=1`
  (`info_a.target != info_b.target`, stale handle rejection verified)
- Total case `elapsed_seconds: 11`
- Capabilities observed: `system_nexus: true`, `standalone_nexus_operation: true`,
  `standalone_nexus_operation_batch_operations: null`,
  `standalone_nexus_operation_nexus_handler_callbacks: null`

## Reproduction Commands

```sh
# Runner hermetic self-test (fake CLI/go/blood shims, redaction, error gates)
bash scripts/run-preview-server-test.sh

# Offline Blood unit + Tape property tests (no live server required)
bash scripts/run-preview-server.sh --unit-only

# Validate CLI metadata and resolved dynamic config key without starting a server
bash scripts/run-preview-server.sh --profile baseline-v2 --cli-path "$(command -v temporal)" --check

# Live baseline V2 probe + negative control + standalone Nexus
bash scripts/run-preview-server.sh --profile baseline-v2 --cli-path /path/to/temporal-1.10.1
bash scripts/run-preview-server.sh --profile baseline-v2-disabled --cli-path /path/to/temporal-1.10.1
bash scripts/run-preview-server.sh --case standalone-nexus --cli-path /path/to/temporal-1.10.1

# Live V2 candidate (Server 1.33.0 / CLI 1.11.0, uses system.workflowTimeSkippingEnabled)
bash scripts/run-preview-server.sh --case v2 --cli-path /path/to/temporal-1.11.0
```

In GitHub Actions, trigger the opt-in `.github/workflows/preview-server.yml`
workflow via `workflow_dispatch` (matrix over all four cases with
`fail-fast: false`, SHA-256 verified CLI installs, and sanitized evidence
artifacts).

## Security & Artifact Hygiene

- `scripts/run-preview-server.sh` filters stdout/stderr and constructs final
  evidence JSON using a strict allowlist of schema keys only.
- `TEMPORAL_API_KEY`, TLS client keys, `Authorization` / `Bearer` / `x-api-key`
  headers, raw RPC bodies, task tokens, and environment dumps are excluded from
  evidence artifacts.
- `scripts/run-preview-server-test.sh` enforces credential redaction, zero-test
  rejection, stale/missing evidence rejection, and `--require-capability` gates.
