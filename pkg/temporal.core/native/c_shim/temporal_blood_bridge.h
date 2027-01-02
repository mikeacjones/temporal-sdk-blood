#ifndef TEMPORAL_BLOOD_BRIDGE_H
#define TEMPORAL_BLOOD_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Fixed scalar options passed by pointer from Blood into the C shim.
 * Variable-length strings, byte slices, and headers are passed in a separate
 * length-prefixed binary buffer so Blood never constructs C pointer arrays.
 */
typedef struct TemporalBloodRuntimeScalars {
    uint64_t heartbeat_interval_ms;
    uint32_t otel_periodicity_ms;
    uint32_t pad0;
    uint8_t has_telemetry;
    uint8_t metrics_kind; /* 0 = none, 1 = prometheus, 2 = opentelemetry */
    uint8_t attach_service_name;
    uint8_t prom_counters_total_suffix;
    uint8_t prom_unit_suffix;
    uint8_t durations_as_seconds;
    uint8_t otel_protocol;    /* 1 = Grpc, 2 = Http */
    uint8_t otel_temporality; /* 1 = Cumulative, 2 = Delta */
    uint8_t disable_environment_info;
    uint8_t pad1;
    uint8_t pad2;
    uint8_t pad3;
    uint8_t pad4;
    uint8_t pad5;
    uint8_t pad6;
    uint8_t pad7;
} TemporalBloodRuntimeScalars;

typedef struct TemporalBloodClientConnectScalars {
    uint8_t has_tls;
    uint8_t has_retry;
    uint8_t has_keep_alive;
    uint8_t has_proxy;
    uint8_t skip_get_system_info;
    uint8_t has_dns_load_balancing;
    uint8_t grpc_compression;
    uint8_t pad0;
    uint64_t retry_initial_interval_ms;
    double retry_randomization_factor;
    double retry_multiplier;
    uint64_t retry_max_interval_ms;
    uint64_t retry_max_elapsed_time_ms;
    uint64_t retry_max_retries;
    uint64_t keep_alive_interval_ms;
    uint64_t keep_alive_timeout_ms;
    uint64_t dns_resolution_interval_ms;
} TemporalBloodClientConnectScalars;

typedef struct TemporalBloodSlotSupplierScalars {
    uint64_t fixed_slots;
    uint64_t min_slots;
    uint64_t max_slots;
    uint64_t ramp_throttle_ms;
    double target_memory_usage;
    double target_cpu_usage;
    uint64_t custom_max_slots;
    uint64_t custom_reserve_delay_ms;
    uint8_t kind; /* 0 = FixedSize, 1 = ResourceBased, 2 = Custom */
    uint8_t custom_report_available_slots;
    uint8_t custom_use_handler;
    uint8_t pad1;
    uint8_t pad2;
    uint8_t pad3;
    uint8_t pad4;
    uint8_t pad5;
} TemporalBloodSlotSupplierScalars;

typedef struct TemporalBloodWorkerScalars {
    uint64_t max_cached_workflows;
    uint64_t max_outstanding_workflow_tasks;
    uint64_t max_outstanding_activities;
    uint64_t max_outstanding_local_activities;
    uint64_t sticky_queue_schedule_to_start_timeout_ms;
    uint64_t graceful_shutdown_period_ms;
    uint64_t max_heartbeat_throttle_interval_ms;
    uint64_t default_heartbeat_throttle_interval_ms;
    double max_activities_per_second;
    double max_task_queue_activities_per_second;
    double nonsticky_to_sticky_poll_ratio;
    uint64_t wf_poller_min;
    uint64_t wf_poller_max;
    uint64_t wf_poller_initial;
    uint64_t act_poller_min;
    uint64_t act_poller_max;
    uint64_t act_poller_initial;
    uint64_t nexus_poller_min;
    uint64_t nexus_poller_max;
    uint64_t nexus_poller_initial;
    uint32_t max_eager_activity_reservations_per_workflow_task;
    int32_t default_versioning_behavior;
    uint8_t enable_workflows;
    uint8_t enable_local_activities;
    uint8_t enable_remote_activities;
    uint8_t enable_nexus;
    uint8_t wf_poller_is_autoscaling;
    uint8_t act_poller_is_autoscaling;
    uint8_t nexus_poller_is_autoscaling;
    uint8_t has_deployment_options;
    uint8_t use_worker_versioning;
    uint8_t nondeterminism_as_workflow_fail;
    uint8_t disable_payload_error_limit;
    uint8_t pad0;
    uint8_t pad1;
    uint8_t pad2;
    uint8_t pad3;
    uint8_t pad4;
    TemporalBloodSlotSupplierScalars workflow_slot;
    TemporalBloodSlotSupplierScalars activity_slot;
    TemporalBloodSlotSupplierScalars local_activity_slot;
    TemporalBloodSlotSupplierScalars nexus_slot;
} TemporalBloodWorkerScalars;

typedef struct TemporalBloodDevServerScalars {
    uint16_t port;
    uint16_t ui_port;
    uint8_t ui;
    uint8_t pad0;
    uint8_t pad1;
    uint8_t pad2;
} TemporalBloodDevServerScalars;

typedef struct TemporalBloodTestServerScalars {
    uint64_t download_ttl_seconds;
    uint64_t startup_timeout_ms;
    uint16_t port;
    uint8_t pad0;
    uint8_t pad1;
    uint8_t pad2;
    uint8_t pad3;
    uint8_t pad4;
    uint8_t pad5;
} TemporalBloodTestServerScalars;

/*
 * One Blood callback for all asynchronous and synchronous results.
 *
 * family: 0 void, 1 handle, 2 RPC, 3 poll.
 * code: 0 error, 1 success, 2 poll shutdown.
 * Byte slices are borrowed for the duration of this call.
 * Returns 1 when delivered and 0 when the receiver is gone.
 */
extern uint8_t temporal_blood_on_callback(
    uint64_t box_id,
    uint8_t family,
    uint8_t code,
    uint64_t handle,
    uint32_t status_code,
    const uint8_t *primary,
    size_t primary_len,
    const uint8_t *details,
    size_t details_len
);

/* Refcounted cancellation token wrapper. */
uint64_t temporal_blood_cancel_token_new(void);
void temporal_blood_cancel_token_cancel(uint64_t token);
void temporal_blood_cancel_token_release(uint64_t token);

/* Runtime lifecycle & metrics meter bridge. */
void temporal_blood_runtime_new(
    const TemporalBloodRuntimeScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
);
uint64_t temporal_blood_runtime_register(uint64_t runtime);
void temporal_blood_runtime_unregister(uint64_t runtime_id);
void temporal_blood_runtime_release(uint64_t runtime);

uint64_t temporal_blood_metric_meter_new_for_runtime(uint64_t runtime_id);
void temporal_blood_metric_meter_release(uint64_t meter);
void temporal_blood_metric_record_u64(
    uint64_t meter,
    uint32_t kind,
    uint64_t value,
    const uint8_t *packed_ptr,
    size_t packed_len
);
void temporal_blood_metric_record_f64(
    uint64_t meter,
    uint32_t kind,
    double value,
    const uint8_t *packed_ptr,
    size_t packed_len
);

/* Client lifecycle and raw protobuf RPCs. */

/* Forward declarations for upstream sdk-core-c-bridge types. */
struct TemporalCoreByteArray;
struct TemporalCoreConnection;
struct TemporalCoreConnectionOptions;
struct TemporalCoreRuntime;

typedef void (*TemporalBloodCoreClientConnectCallback)(
    void *user_data,
    struct TemporalCoreConnection *success,
    const struct TemporalCoreByteArray *fail
);

/*
 * Non-owning byte slice matching TemporalCoreByteArrayRef layout for
 * private Rust connect extensions without imposing header include order.
 */
typedef struct TemporalBloodByteSlice {
    const uint8_t *data;
    size_t size;
} TemporalBloodByteSlice;

/*
 * Extended TLS server-certificate verification policy passed to
 * temporal_blood_core_client_connect_ex.
 *
 * - verification_server_names_set == 0: no explicit verification name list.
 * - verification_server_names_set != 0: validate the server certificate against
 *   any name in verification_server_names[0..verification_server_names_len]
 *   (an empty list when set is rejected).
 * - disable_host_verification != 0: skip hostname verification while still
 *   verifying the certificate chain, validity window, and signatures.
 *
 * Combining verification_server_names_set != 0 with
 * disable_host_verification != 0 is rejected as a conflicting mode.
 */
typedef struct TemporalBloodTlsVerificationPolicy {
    const TemporalBloodByteSlice *verification_server_names;
    size_t verification_server_names_len;
    uint8_t verification_server_names_set;
    uint8_t disable_host_verification;
    uint8_t pad0;
    uint8_t pad1;
    uint8_t pad2;
    uint8_t pad3;
    uint8_t pad4;
    uint8_t pad5;
} TemporalBloodTlsVerificationPolicy;

/*
 * Private Rust same-crate connect extension exported by
 * libtemporalio_sdk_core_c_bridge.a.
 *
 * Preserves identical runtime ownership, callback invocation, and
 * TemporalCoreConnection / TemporalCoreByteArray freeing semantics as
 * temporal_core_client_connect.
 *
 * When tls_policy is NULL (or neither verification_server_names_set nor
 * disable_host_verification is set), delegates directly to
 * temporal_core_client_connect.
 */
void temporal_blood_core_client_connect_ex(
    struct TemporalCoreRuntime *runtime,
    const struct TemporalCoreConnectionOptions *options,
    const TemporalBloodTlsVerificationPolicy *tls_policy,
    void *user_data,
    TemporalBloodCoreClientConnectCallback callback
);

void temporal_blood_client_connect(
    uint64_t runtime,
    const TemporalBloodClientConnectScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
);
void temporal_blood_client_release(uint64_t client);
void temporal_blood_client_update_headers(
    uint64_t client,
    const uint8_t *headers_packed_ptr,
    size_t headers_packed_len
);
void temporal_blood_client_update_binary_headers(
    uint64_t client,
    const uint8_t *binary_headers_packed_ptr,
    size_t binary_headers_packed_len
);
void temporal_blood_client_update_api_key(
    uint64_t client,
    const uint8_t *api_key_ptr,
    size_t api_key_len
);
void temporal_blood_client_rpc_call(
    uint64_t client,
    uint32_t service,
    const uint8_t *rpc_ptr,
    size_t rpc_len,
    const uint8_t *req_ptr,
    size_t req_len,
    const uint8_t *headers_packed_ptr,
    size_t headers_packed_len,
    const uint8_t *binary_headers_packed_ptr,
    size_t binary_headers_packed_len,
    uint8_t retry,
    uint32_t timeout_ms,
    uint64_t cancel_token,
    uint64_t box_id
);

/* Worker lifecycle, polling, completions, heartbeats, eviction, and shutdown. */
void temporal_blood_worker_new(
    uint64_t client,
    const TemporalBloodWorkerScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
);
void temporal_blood_worker_release(uint64_t worker);
void temporal_blood_worker_validate(uint64_t worker, uint64_t box_id);
void temporal_blood_worker_poll_workflow_activation(uint64_t worker, uint64_t box_id);
void temporal_blood_worker_complete_workflow_activation(
    uint64_t worker,
    const uint8_t *completion_ptr,
    size_t completion_len,
    uint64_t box_id
);
void temporal_blood_worker_poll_activity_task(uint64_t worker, uint64_t box_id);
void temporal_blood_worker_complete_activity_task(
    uint64_t worker,
    const uint8_t *completion_ptr,
    size_t completion_len,
    uint64_t box_id
);
void temporal_blood_worker_record_activity_heartbeat(
    uint64_t worker,
    const uint8_t *heartbeat_ptr,
    size_t heartbeat_len,
    uint64_t box_id
);
void temporal_blood_worker_request_workflow_eviction(
    uint64_t worker,
    const uint8_t *run_id_ptr,
    size_t run_id_len
);
void temporal_blood_worker_poll_nexus_task(uint64_t worker, uint64_t box_id);
void temporal_blood_worker_complete_nexus_task(
    uint64_t worker,
    const uint8_t *completion_ptr,
    size_t completion_len,
    uint64_t box_id
);
void temporal_blood_worker_initiate_shutdown(uint64_t worker);
void temporal_blood_worker_finalize_shutdown(uint64_t worker, uint64_t box_id);
void temporal_blood_worker_replace_client(
    uint64_t worker,
    uint64_t new_client,
    uint64_t box_id
);
void temporal_blood_slot_next(uint64_t worker, uint64_t box_id);
uint8_t temporal_blood_slot_reply(
    uint64_t worker,
    uint64_t request_id,
    uint64_t permit_id
);

/* Ephemeral local dev and time-skipping test server lifecycle. */
void temporal_blood_ephemeral_server_start_dev_server(
    uint64_t runtime,
    const TemporalBloodDevServerScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
);
void temporal_blood_ephemeral_server_start_test_server(
    uint64_t runtime,
    const TemporalBloodTestServerScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
);
void temporal_blood_ephemeral_server_shutdown(uint64_t server, uint64_t box_id);
void temporal_blood_ephemeral_server_release(uint64_t server);

/* OpenTelemetry tracing provider adapter (Rust backend + C shim entry points). */
typedef void (*TemporalBloodOtelHandleCallback)(
    void *user_data,
    uint8_t ok,
    uint64_t handle,
    const uint8_t *err_ptr,
    size_t err_len
);
typedef void (*TemporalBloodOtelVoidCallback)(
    void *user_data,
    uint8_t ok,
    const uint8_t *err_ptr,
    size_t err_len
);
typedef void (*TemporalBloodOtelBytesCallback)(
    void *user_data,
    uint8_t ok,
    const uint8_t *data_ptr,
    size_t data_len
);

void temporal_blood_core_otel_tracer_new(
    uint8_t protocol,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    void *user_data,
    TemporalBloodOtelHandleCallback callback
);
void temporal_blood_core_otel_tracer_start_span(
    uint64_t tracer_handle,
    uint8_t kind,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    void *user_data,
    TemporalBloodOtelBytesCallback callback
);
void temporal_blood_core_otel_tracer_end_span(
    uint64_t tracer_handle,
    uint8_t status_code,
    const uint8_t *blobs_ptr,
    size_t blobs_len
);
void temporal_blood_core_otel_tracer_current_context(
    uint64_t tracer_handle,
    void *user_data,
    TemporalBloodOtelBytesCallback callback
);
void temporal_blood_core_otel_tracer_flush(
    uint64_t tracer_handle,
    void *user_data,
    TemporalBloodOtelVoidCallback callback
);
void temporal_blood_core_otel_tracer_close(
    uint64_t tracer_handle,
    void *user_data,
    TemporalBloodOtelVoidCallback callback
);
void temporal_blood_core_otel_tracer_release(uint64_t tracer_handle);
void temporal_blood_core_otel_tracer_in_memory_spans(
    uint64_t tracer_handle,
    void *user_data,
    TemporalBloodOtelBytesCallback callback
);
void temporal_blood_core_otel_tracer_clear_in_memory_spans(uint64_t tracer_handle);

void temporal_blood_otel_tracer_new(
    uint8_t protocol,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
);
void temporal_blood_otel_tracer_start_span(
    uint64_t tracer,
    uint8_t kind,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
);
void temporal_blood_otel_tracer_end_span(
    uint64_t tracer,
    uint8_t status_code,
    const uint8_t *blobs_ptr,
    size_t blobs_len
);
void temporal_blood_otel_tracer_current_context(
    uint64_t tracer,
    uint64_t box_id
);
void temporal_blood_otel_tracer_flush(
    uint64_t tracer,
    uint64_t box_id
);
void temporal_blood_otel_tracer_close(
    uint64_t tracer,
    uint64_t box_id
);
void temporal_blood_otel_tracer_release(uint64_t tracer);
void temporal_blood_otel_tracer_in_memory_spans(
    uint64_t tracer,
    uint64_t box_id
);
void temporal_blood_otel_tracer_clear_in_memory_spans(uint64_t tracer);

#ifdef __cplusplus
}
#endif

#endif /* TEMPORAL_BLOOD_BRIDGE_H */
