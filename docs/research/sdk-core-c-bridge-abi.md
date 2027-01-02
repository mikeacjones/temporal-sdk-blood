# `sdk-core-c-bridge` ABI & Linker Reference

This document records the pinned `temporalio/sdk-rust` C ABI surface, memory/lifetime rules, and static linker flags consumed by `pkg/temporal.core` (`core-ffi-bridge`).

## 1. Pinned Upstream & Staticlib Artifact Contract

| Artifact | Value |
|---|---|
| Upstream repository | `https://github.com/temporalio/sdk-rust.git` |
| Git submodule path | `third_party/sdk-rust` |
| Pinned commit SHA | `5aee6c924f036acff448acb07422745c7e348a95` (`fix(core): defer pending inputs during legacy queries (#1934)`) |
| Upstream C header | `third_party/sdk-rust/crates/sdk-core-c-bridge/include/temporal-sdk-core-c-bridge.h` |
| Vendored C header | `pkg/temporal.core/native/include/temporal-sdk-core-c-bridge.h` |
| Header SHA-256 | `11cd4b7aa5aa22ab9c8cb69cafe7bbaea2d4df6845e28d6951b6f03a60c20e70` |
| Cargo wrapper manifest | `pkg/temporal.core/native/Cargo.toml` (`--locked` via `pkg/temporal.core/native/Cargo.lock`) |
| Staged static library | `pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a` |
| Exported `temporal_core_*` symbols | `62` C ABI functions |

### Build & Packaging Notes

1. **Direct staticlib compilation without modifying the submodule:** Upstream `third_party/sdk-rust/crates/sdk-core-c-bridge/Cargo.toml` sets `crate-type = ["cdylib"]` only, so Cargo cannot link it as an `rlib` dependency. `pkg/temporal.core/native/Cargo.toml` sets `crate-type = ["staticlib"]` with `path = "../../../third_party/sdk-rust/crates/sdk-core-c-bridge/src/lib.rs"`, compiling the pinned upstream sources directly into `libtemporalio_sdk_core_c_bridge.a` and preserving all 62 `#[unsafe(no_mangle)] pub extern "C" fn temporal_core_*` exports with zero submodule patches.
2. **No system `protoc` required:** `pkg/temporal.core/native/Cargo.toml` enables the `vendored-protox` feature on `temporalio-protos` (and `temporalio-common`/`temporalio-client`), compiling Temporal's `.proto` descriptors in pure Rust via `protox`.
3. **No system `liblzma` required:** `pkg/temporal.core/native/Cargo.toml` enables `xz2 = { version = "0.1", features = ["static"] }` so ephemeral-server `.tar.xz` extraction links `liblzma` statically.
4. **In-package staging for Blood `0.0.25`:** Blood restricts `Ffi.lib_dirs` to paths inside the FFI package directory. `scripts/build-core.sh` always stages the archive (whether built by Cargo or copied from `TEMPORAL_CORE_LIB_DIR`) into `pkg/temporal.core/native/lib/libtemporalio_sdk_core_c_bridge.a`.

```mermaid
flowchart LR
    SUB["third_party/sdk-rust\n(commit 604a6201)"] --> CARGO["pkg/temporal.core/native/Cargo.toml\n(staticlib + vendored-protox + xz2/static)"]
    CARGO -->|"scripts/build-core.sh"| ARCHIVE["pkg/temporal.core/native/lib/\nlibtemporalio_sdk_core_c_bridge.a"]
    PREBUILT["TEMPORAL_CORE_LIB_DIR\n(prebuilt .a)"] -->|"skip Cargo"| ARCHIVE
    ARCHIVE --> BRIDGE["pkg/temporal.core\n(Blood extern service + Ffi)"]
    HEADER["pkg/temporal.core/native/include/\ntemporal-sdk-core-c-bridge.h"] --> BRIDGE
```

## 2. Native Linker Flags (`--print native-static-libs`)

Observed verbatim on Linux (`x86_64-unknown-linux-gnu`, `rustc 1.95.0`, `cargo 1.95.0`):

```sh
cargo rustc --release --manifest-path pkg/temporal.core/native/Cargo.toml --locked -- --print native-static-libs
```

```text
note: link against the following native artifacts when linking against this static library. The order and any duplication can be significant on some platforms

note: native-static-libs: -lgcc_s -lutil -lrt -lpthread -lm -ldl -lc
```

### Platform Linker Configuration Guidance for `pkg/temporal.core/package.blood`

- **Linux (`glibc`):** Link `temporalio_sdk_core_c_bridge` from `native/lib` alongside `-lgcc_s -lutil -lrt -lpthread -lm -ldl -lc` (a minimal C smoke test links cleanly with `clang ... libtemporalio_sdk_core_c_bridge.a -lpthread -ldl -lm`, and `pkg/temporal.core/package.blood` should include the full `native-static-libs` set needed by the Blood/clang linker driver).
- **macOS (`aarch64-apple-darwin` / `x86_64-apple-darwin`):** Rust staticlibs using `rustls-platform-verifier`, `aws-lc-rs`, `sysinfo`, and Tokio typically require `-liconv`, `-lSystem`, `-lc`, `-lm` plus Apple frameworks `Security`, `CoreFoundation`, `SystemConfiguration`, and `IOKit`. Re-run `cargo rustc --release --manifest-path pkg/temporal.core/native/Cargo.toml --locked -- --print native-static-libs` on a macOS runner before finalizing Darwin `Ffi` flags.

## 3. Core Memory, Buffer & Callback Conventions

### Byte Slice & Owned Buffer Types

| Type | Layout | Ownership & Freeing |
|---|---|---|
| `TemporalCoreByteArrayRef` | `{ const uint8_t *data; size_t size; }` | Borrowed view. Empty slice uses `size = 0` with a **non-null** aligned `data` pointer (e.g., `""` or dangling `1`; `ByteArrayRef::to_slice`/`to_str` pass `data` directly to `std::slice::from_raw_parts` without a `size == 0` guard, so `data = NULL` is Rust UB on empty `RpcCallOptions.req`, `identity`, `build_id`, `filter`, `global_tags`, etc.). Valid only for the duration of the FFI call (or until callback returns for inbound views). |
| `TemporalCoreByteArrayRefArray` | `{ const TemporalCoreByteArrayRef *data; size_t size; }` | Borrowed array of byte slices (likewise use a non-null aligned `data` pointer when `size = 0`, as `ByteArrayRefArray::to_slice` calls `std::slice::from_raw_parts(data, size)` directly). |
| `TemporalCoreMetadataRef` | Alias for `TemporalCoreByteArrayRefArray` | Each entry is `<key>\n<value>`; keys cannot contain `\n`. |
| `TemporalCoreNewlineDelimitedMapRef` | Alias for `TemporalCoreByteArrayRef` | `<key1>\n<value1>\n<key2>\n<value2>`; keys and values cannot contain `\n`. |
| `TemporalCoreByteArray` | `{ const uint8_t *data; size_t size; size_t cap; bool disable_free; }` | Core-owned heap allocation returned across FFI. Must be freed with `temporal_core_byte_array_free(runtime, ptr)` when non-null (`cap` and `disable_free` are internal). `runtime` may be `NULL` for runtime-independent allocations (e.g., `envconfig` results or `catch_panic` failures); `temporal_core_byte_array_free` is a no-op when `bytes == NULL` or `disable_free == true`. |

### Async Callback, Threading & Panic-Safety Contract

1. **Foreign-thread delivery:** Every async function (`*_connect`, `*_rpc_call`, `*_start_*_server`, `*_shutdown`, `*_validate`, `*_poll_*`, `*_complete_*`, `*_finalize_shutdown`) spawns onto the Runtime's Tokio executor and invokes its C callback from a Tokio worker thread. However, synchronous option-conversion failures invoke the callback **inline on the calling thread** before returning.
2. **Panic safety:** Spawned async operations are wrapped in `catch_panic`, converting Rust panics into a non-null `fail: *const TemporalCoreByteArray` rather than unwinding across the C ABI boundary.
3. **Caller lifetime rules:** `options` and `user_data` passed to async calls must remain valid until the callback is invoked. Callbacks should copy or take ownership of returned pointers, wake the Blood caller via `std.sync.Channel` / `std.sync.WaitFlag`, and return promptly without blocking Tokio worker threads.
4. **Parent-before-child lifetime ordering:** `TemporalCoreRuntime` must outlive every `TemporalCoreConnection`, `TemporalCoreEphemeralServer`, `TemporalCoreWorker`, and `TemporalCoreMetricMeter` created from it.

## 4. Complete C ABI Inventory (62 Functions)

### 4.1 CancellationToken (3 functions)

- **Opaque handle:** `TemporalCoreCancellationToken`
- **Functions:**
  - `TemporalCoreCancellationToken *temporal_core_cancellation_token_new(void)`
  - `void temporal_core_cancellation_token_cancel(TemporalCoreCancellationToken *token)`
  - `void temporal_core_cancellation_token_free(TemporalCoreCancellationToken *token)`

### 4.2 Runtime, ByteArray & Forwarded Logging (7 functions)

- **Opaque handles:** `TemporalCoreRuntime`, `TemporalCoreForwardedLog`
- **Key structs & enums:**
  - `TemporalCoreRuntimeOptions` (`telemetry`, `worker_heartbeat_interval_millis`, `runtime_info`, `disable_environment_info`)
  - `TemporalCoreRuntimeInfo` (`runtime_type: TemporalCoreRuntimeType`, `version`), `TemporalCoreRuntimeInfoArray`
  - `TemporalCoreTelemetryOptions` (`logging`, `metrics`)
  - `TemporalCoreLoggingOptions` (`filter`, `forward_to: TemporalCoreForwardedLogCallback`)
  - `TemporalCoreMetricsOptions` (`opentelemetry`, `prometheus`, `custom_meter` — **exactly one** non-null when `TemporalCoreTelemetryOptions.metrics` is non-null, otherwise `temporal_core_runtime_new` fails; set `TemporalCoreTelemetryOptions.metrics = NULL` to disable metrics; `attach_service_name`, `global_tags`, `metric_prefix`)
  - `TemporalCoreOpenTelemetryOptions`, `TemporalCorePrometheusOptions`
  - `TemporalCoreRuntimeOrFail` (`runtime`, `fail`)
  - Enums: `TemporalCoreRuntimeType`, `TemporalCoreForwardedLogLevel`, `TemporalCoreOpenTelemetryMetricTemporality`, `TemporalCoreOpenTelemetryProtocol`, `TemporalCoreOpenTelemetryHistogramAggregation`
- **Callback:** `TemporalCoreForwardedLogCallback(level, log)` — `log` is only valid during the callback invocation and is freed immediately afterward.
- **Functions:**
  - `TemporalCoreRuntimeOrFail temporal_core_runtime_new(const TemporalCoreRuntimeOptions *options)`
  - `void temporal_core_runtime_free(TemporalCoreRuntime *runtime)`
  - `void temporal_core_byte_array_free(TemporalCoreRuntime *runtime, const TemporalCoreByteArray *bytes)`
  - `TemporalCoreByteArrayRef temporal_core_forwarded_log_target(const TemporalCoreForwardedLog *log)`
  - `TemporalCoreByteArrayRef temporal_core_forwarded_log_message(const TemporalCoreForwardedLog *log)`
  - `uint64_t temporal_core_forwarded_log_timestamp_millis(const TemporalCoreForwardedLog *log)`
  - `TemporalCoreByteArrayRef temporal_core_forwarded_log_fields_json(const TemporalCoreForwardedLog *log)`
- **Important error cleanup rule:** On `temporal_core_runtime_new` failure, **both** `runtime` and `fail` are non-null (a minimal dummy runtime is allocated so `fail` can be freed). Free `fail` first via `temporal_core_byte_array_free(res.runtime, res.fail)`, then free `res.runtime` via `temporal_core_runtime_free(res.runtime)` without using `res.runtime` for any other call.

### 4.3 Client Connection, Raw gRPC & EnvConfig (13 functions)

- **Opaque handles:** `TemporalCoreConnection`, `TemporalCoreClientGrpcOverrideRequest`
- **Key structs & enums:**
  - `TemporalCoreConnectionOptions` (`target_url`, `client_name`, `client_version`, `metadata`, `binary_metadata`, `api_key`, `identity`, `tls_options`, `retry_options`, `keep_alive_options`, `http_connect_proxy_options`, `grpc_override_callback`, `grpc_override_callback_user_data`, `dns_load_balancing_options`, `grpc_compression`, `payloads_warn_size`, `memo_warn_size`)
  - `TemporalCoreClientTlsOptions`, `TemporalCoreClientRetryOptions`, `TemporalCoreClientKeepAliveOptions`, `TemporalCoreClientHttpConnectProxyOptions`, `TemporalCoreClientDnsLoadBalancingOptions`
  - `TemporalCoreRpcCallOptions` (`service`, `rpc`, `req`, `retry`, `metadata`, `binary_metadata`, `timeout_millis` where `0` = no timeout, `cancellation_token`)
  - `TemporalCoreClientGrpcOverrideResponse` (`status_code`, `headers`, `success_proto`, `fail_message`, `fail_details`)
  - `TemporalCoreClientEnvConfigLoadOptions`, `TemporalCoreClientEnvConfigOrFail`
  - `TemporalCoreClientEnvConfigProfileLoadOptions`, `TemporalCoreClientEnvConfigProfileOrFail`
  - Enums: `TemporalCoreClientGrpcCompression` (`Gzip = 0`, `None = 1`), `TemporalCoreRpcService` (`Workflow = 1`, `Operator = 2`, `Cloud = 3`, `Test = 4`, `Health = 5`)
- **Callbacks:**
  - `TemporalCoreClientConnectCallback(user_data, success, fail)` — free `success` with `temporal_core_client_free` or `fail` with `temporal_core_byte_array_free`.
  - `TemporalCoreClientRpcCallCallback(user_data, success, status_code, failure_message, failure_details)` — free any non-null `TemporalCoreByteArray` via `temporal_core_byte_array_free`. Note: `status_code` may be `0` alongside a non-null `failure_message` (e.g., local option/encode errors). `failure_details` is a protobuf-serialized `google.rpc.Status`.
  - `TemporalCoreClientGrpcOverrideCallback(request, user_data)` — must eventually call `temporal_core_client_grpc_override_request_respond` (which frees `request`).
- **Functions:**
  - `void temporal_core_client_connect(TemporalCoreRuntime *runtime, const TemporalCoreConnectionOptions *options, void *user_data, TemporalCoreClientConnectCallback callback)`
  - `void temporal_core_client_free(TemporalCoreConnection *client)`
  - `void temporal_core_client_update_metadata(TemporalCoreConnection *client, TemporalCoreMetadataRef metadata)`
  - `void temporal_core_client_update_binary_metadata(TemporalCoreConnection *client, TemporalCoreMetadataRef metadata)`
  - `void temporal_core_client_update_api_key(TemporalCoreConnection *client, TemporalCoreByteArrayRef api_key)`
  - `void temporal_core_client_rpc_call(TemporalCoreConnection *client, const TemporalCoreRpcCallOptions *options, void *user_data, TemporalCoreClientRpcCallCallback callback)`
  - `TemporalCoreByteArrayRef temporal_core_client_grpc_override_request_service(const TemporalCoreClientGrpcOverrideRequest *req)`
  - `TemporalCoreByteArrayRef temporal_core_client_grpc_override_request_rpc(const TemporalCoreClientGrpcOverrideRequest *req)`
  - `TemporalCoreMetadataRef temporal_core_client_grpc_override_request_headers(const TemporalCoreClientGrpcOverrideRequest *req)`
  - `TemporalCoreByteArrayRef temporal_core_client_grpc_override_request_proto(const TemporalCoreClientGrpcOverrideRequest *req)`
  - `void temporal_core_client_grpc_override_request_respond(TemporalCoreClientGrpcOverrideRequest *req, TemporalCoreClientGrpcOverrideResponse resp)`
  - `TemporalCoreClientEnvConfigOrFail temporal_core_client_env_config_load(const TemporalCoreClientEnvConfigLoadOptions *options)`
  - `TemporalCoreClientEnvConfigProfileOrFail temporal_core_client_env_config_profile_load(const TemporalCoreClientEnvConfigProfileLoadOptions *options)`

### 4.4 Worker, Workflow Replayer & Custom Slot Suppliers (19 functions)

- **Opaque handles:** `TemporalCoreWorker`, `TemporalCoreWorkerReplayPusher`, `TemporalCoreSlotReserveCompletionCtx`
- **Key structs & enums:**
  - `TemporalCoreWorkerOptions` (`namespace_`, `task_queue`, `versioning_strategy`, `identity_override`, `max_cached_workflows`, `tuner`, `task_types`, `sticky_queue_schedule_to_start_timeout_millis`, `max_heartbeat_throttle_interval_millis`, `default_heartbeat_throttle_interval_millis`, `max_activities_per_second`, `max_task_queue_activities_per_second`, `graceful_shutdown_period_millis`, `workflow_task_poller_behavior`, `nonsticky_to_sticky_poll_ratio`, `activity_task_poller_behavior`, `nexus_task_poller_behavior`, `nondeterminism_as_workflow_fail`, `nondeterminism_as_workflow_fail_for_types`, `plugins`, `storage_drivers`, `disable_payload_error_limit`, `max_eager_activity_reservations_per_workflow_task`)
  - `TemporalCoreWorkerVersioningStrategy` (`None`, `DeploymentBased`, `LegacyBuildIdBased`)
  - `TemporalCoreTunerHolder` & `TemporalCoreSlotSupplier` (`FixedSize`, `ResourceBased`, `Custom`)
  - `TemporalCoreWorkerTaskTypes`, `TemporalCorePollerBehavior` (`simple_maximum` XOR `autoscaling`; both `NULL` uses Core default), `TemporalCorePluginInfo`, `TemporalCorePluginInfoArray`
  - `TemporalCoreWorkerOrFail`, `TemporalCoreWorkerReplayerOrFail`, `TemporalCoreWorkerReplayPushResult`
  - Custom slot supplier types: `TemporalCoreSlotKindType`, `TemporalCoreSlotReserveCtx`, `TemporalCoreSlotInfo`, `TemporalCoreSlotMarkUsedCtx`, `TemporalCoreSlotReleaseCtx`, `TemporalCoreCustomSlotSupplierCallbacks`
- **Callbacks:**
  - `TemporalCoreWorkerCallback(user_data, fail)` — free `fail` if non-null.
  - `TemporalCoreWorkerPollCallback(user_data, success, fail)` — free `success` or `fail` if non-null. **Both `success` and `fail` are `NULL` to signal clean poll shutdown.**
  - Custom slot callbacks: `reserve`, `cancel_reserve`, `try_reserve`, `mark_used`, `release`, `available_slots` (optional/nullable), `free`.
- **Functions:**
  - `TemporalCoreWorkerOrFail temporal_core_worker_new(TemporalCoreConnection *connection, const TemporalCoreWorkerOptions *options)`
  - `void temporal_core_worker_free(TemporalCoreWorker *worker)`
  - `void temporal_core_worker_validate(TemporalCoreWorker *worker, void *user_data, TemporalCoreWorkerCallback callback)`
  - `const TemporalCoreByteArray *temporal_core_worker_replace_client(TemporalCoreWorker *worker, TemporalCoreConnection *new_connection)`
  - `void temporal_core_worker_poll_workflow_activation(TemporalCoreWorker *worker, void *user_data, TemporalCoreWorkerPollCallback callback)`
  - `void temporal_core_worker_poll_activity_task(TemporalCoreWorker *worker, void *user_data, TemporalCoreWorkerPollCallback callback)`
  - `void temporal_core_worker_poll_nexus_task(TemporalCoreWorker *worker, void *user_data, TemporalCoreWorkerPollCallback callback)`
  - `void temporal_core_worker_complete_workflow_activation(TemporalCoreWorker *worker, TemporalCoreByteArrayRef completion, void *user_data, TemporalCoreWorkerCallback callback)`
  - `void temporal_core_worker_complete_activity_task(TemporalCoreWorker *worker, TemporalCoreByteArrayRef completion, void *user_data, TemporalCoreWorkerCallback callback)`
  - `void temporal_core_worker_complete_nexus_task(TemporalCoreWorker *worker, TemporalCoreByteArrayRef completion, void *user_data, TemporalCoreWorkerCallback callback)`
  - `const TemporalCoreByteArray *temporal_core_worker_record_activity_heartbeat(TemporalCoreWorker *worker, TemporalCoreByteArrayRef heartbeat)`
  - `void temporal_core_worker_request_workflow_eviction(TemporalCoreWorker *worker, TemporalCoreByteArrayRef run_id)`
  - `void temporal_core_worker_initiate_shutdown(TemporalCoreWorker *worker)`
  - `void temporal_core_worker_finalize_shutdown(TemporalCoreWorker *worker, void *user_data, TemporalCoreWorkerCallback callback)`
  - `TemporalCoreWorkerReplayerOrFail temporal_core_worker_replayer_new(TemporalCoreRuntime *runtime, const TemporalCoreWorkerOptions *options)`
  - `void temporal_core_worker_replay_pusher_free(TemporalCoreWorkerReplayPusher *worker_replay_pusher)`
  - `TemporalCoreWorkerReplayPushResult temporal_core_worker_replay_push(TemporalCoreWorker *worker, TemporalCoreWorkerReplayPusher *worker_replay_pusher, TemporalCoreByteArrayRef workflow_id, TemporalCoreByteArrayRef history)`
  - `bool temporal_core_complete_async_reserve(const TemporalCoreSlotReserveCompletionCtx *completion_ctx, uintptr_t permit_id)`
  - `bool temporal_core_complete_async_cancel_reserve(const TemporalCoreSlotReserveCompletionCtx *completion_ctx)`
- **Worker shutdown sequence:** Call `temporal_core_worker_initiate_shutdown` → wait until all in-flight pollers receive `(NULL, NULL)` and complete active tasks → call `temporal_core_worker_finalize_shutdown` and await callback → call `temporal_core_worker_free`.

### 4.5 EphemeralServer (4 functions)

- **Opaque handle:** `TemporalCoreEphemeralServer`
- **Options structs:**
  - `TemporalCoreTestServerOptions` (`existing_path`, `sdk_name`, `sdk_version`, `download_version`, `download_dest_dir`, `port`, `extra_args` newline-delimited, `download_ttl_seconds`, `startup_timeout_millis`)
  - `TemporalCoreDevServerOptions` (`test_server` non-null, `namespace_`, `ip`, `database_filename`, `ui`, `ui_port`, `log_format`, `log_level`)
- **Callbacks:**
  - `TemporalCoreEphemeralServerStartCallback(user_data, success, success_target, fail)` — free `success` via `temporal_core_ephemeral_server_free`, and `success_target` / `fail` via `temporal_core_byte_array_free`.
  - `TemporalCoreEphemeralServerShutdownCallback(user_data, fail)` — free `fail` via `temporal_core_byte_array_free`.
- **Functions:**
  - `void temporal_core_ephemeral_server_start_dev_server(TemporalCoreRuntime *runtime, const TemporalCoreDevServerOptions *options, void *user_data, TemporalCoreEphemeralServerStartCallback callback)`
  - `void temporal_core_ephemeral_server_start_test_server(TemporalCoreRuntime *runtime, const TemporalCoreTestServerOptions *options, void *user_data, TemporalCoreEphemeralServerStartCallback callback)`
  - `void temporal_core_ephemeral_server_shutdown(TemporalCoreEphemeralServer *server, void *user_data, TemporalCoreEphemeralServerShutdownCallback callback)`
  - `void temporal_core_ephemeral_server_free(TemporalCoreEphemeralServer *server)`

### 4.6 Metrics (11 functions)

- **Opaque handles:** `TemporalCoreMetricMeter`, `TemporalCoreMetricAttributes`, `TemporalCoreMetric`
- **Key structs & enums:** `TemporalCoreMetricAttribute`, `TemporalCoreMetricAttributeValue`, `TemporalCoreMetricAttributeValueType`, `TemporalCoreMetricOptions`, `TemporalCoreMetricKind`, `TemporalCoreCustomMetricMeter` (with 8 callback function pointers including `meter_free`)
- **Functions:**
  - `TemporalCoreMetricMeter *temporal_core_metric_meter_new(TemporalCoreRuntime *runtime)` (returns `NULL` if metrics were not configured on `runtime`)
  - `void temporal_core_metric_meter_free(TemporalCoreMetricMeter *meter)`
  - `TemporalCoreMetricAttributes *temporal_core_metric_attributes_new(const TemporalCoreMetricMeter *meter, const TemporalCoreMetricAttribute *attrs, size_t size)`
  - `TemporalCoreMetricAttributes *temporal_core_metric_attributes_new_append(const TemporalCoreMetricMeter *meter, const TemporalCoreMetricAttributes *orig, const TemporalCoreMetricAttribute *attrs, size_t size)`
  - `void temporal_core_metric_attributes_free(TemporalCoreMetricAttributes *attrs)`
  - `TemporalCoreMetric *temporal_core_metric_new(const TemporalCoreMetricMeter *meter, const TemporalCoreMetricOptions *options)`
  - `void temporal_core_metric_free(TemporalCoreMetric *metric)`
  - `void temporal_core_metric_record_integer(const TemporalCoreMetric *metric, uint64_t value, const TemporalCoreMetricAttributes *attrs)`
  - `void temporal_core_metric_record_float(const TemporalCoreMetric *metric, double value, const TemporalCoreMetricAttributes *attrs)`
  - `void temporal_core_metric_record_integer_signed(const TemporalCoreMetric *metric, int64_t value, const TemporalCoreMetricAttributes *attrs)`
  - `void temporal_core_metric_record_duration(const TemporalCoreMetric *metric, uint64_t value_ms, const TemporalCoreMetricAttributes *attrs)`

### 4.7 Deterministic Random (`Pcg64Mcg`, 5 functions)

- **Opaque handle:** `TemporalCoreRandom`
- **Functions:**
  - `TemporalCoreRandom *temporal_core_random_new(uint64_t seed)`
  - `void temporal_core_random_free(TemporalCoreRandom *random)`
  - `int32_t temporal_core_random_int32_range(TemporalCoreRandom *random, int32_t min, int32_t max, bool max_inclusive)`
  - `double temporal_core_random_double_range(TemporalCoreRandom *random, double min, double max, bool max_inclusive)`
  - `void temporal_core_random_fill_bytes(TemporalCoreRandom *random, TemporalCoreByteArrayRef bytes)`
