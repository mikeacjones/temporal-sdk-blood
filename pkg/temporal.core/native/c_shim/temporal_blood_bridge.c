#include "temporal_blood_bridge.h"
#include "secrets.h"
#include "slot_events.h"
#include "temporal-sdk-core-c-bridge.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/*
 * Non-null aligned sentinel backing empty TemporalCoreByteArrayRef and
 * TemporalCoreByteArrayRefArray views. Rust's std::slice::from_raw_parts
 * forbids NULL even when size == 0.
 */
static const uint8_t kEmptyBytes[1] = {0};
static const TemporalCoreByteArrayRef kEmptyByteArrayRefs[1] = {
    {kEmptyBytes, 0},
};
static const TemporalCoreRuntimeInfo kEmptyRuntimeInfo[1] = {
    {TemporalCoreRuntimeType_Unspecified, {kEmptyBytes, 0}},
};
static const TemporalCorePluginInfo kEmptyPluginInfo[1] = {
    {{kEmptyBytes, 0}, {kEmptyBytes, 0}},
};
static const TemporalBloodByteSlice kEmptyBloodByteSlices[1] = {
    {kEmptyBytes, 0},
};

static inline TemporalCoreByteArrayRef make_byte_ref(const uint8_t *ptr, size_t len) {
    TemporalCoreByteArrayRef ref;
    ref.data = (ptr != NULL && len > 0) ? ptr : kEmptyBytes;
    ref.size = (ptr != NULL) ? len : 0;
    return ref;
}

static inline TemporalCoreByteArrayRef empty_byte_ref(void) {
    TemporalCoreByteArrayRef ref = {kEmptyBytes, 0};
    return ref;
}

static inline TemporalCoreByteArrayRefArray empty_byte_ref_array(void) {
    TemporalCoreByteArrayRefArray arr = {kEmptyByteArrayRefs, 0};
    return arr;
}

static inline TemporalCoreByteArrayRef cstr_byte_ref(const char *s) {
    if (s == NULL || s[0] == '\0') {
        return empty_byte_ref();
    }
    return make_byte_ref((const uint8_t *)s, strlen(s));
}

static inline uint8_t temporal_blood_on_void_result(
    uint64_t id, uint8_t ok, const uint8_t *p, size_t n) {
    return temporal_blood_on_callback(
        id, 0, ok, 0, 0, p, n, NULL, 0
    );
}

static inline uint8_t temporal_blood_on_handle_result(
    uint64_t id, uint8_t ok, uint64_t h,
    const uint8_t *p, size_t n) {
    return temporal_blood_on_callback(
        id, 1, ok, h, 0, p, n, NULL, 0
    );
}

static inline uint8_t temporal_blood_on_rpc_result(
    uint64_t id, uint8_t ok, uint32_t status,
    const uint8_t *p, size_t n,
    const uint8_t *d, size_t m) {
    return temporal_blood_on_callback(
        id, 2, ok, 0, status, p, n, d, m
    );
}

static inline uint8_t temporal_blood_on_poll_result(
    uint64_t id, uint8_t kind,
    const uint8_t *p, size_t n) {
    return temporal_blood_on_callback(
        id, 3, kind, 0, 0, p, n, NULL, 0
    );
}

static inline void deliver_error_str(uint64_t box_id, const char *msg) {
    size_t len = (msg != NULL) ? strlen(msg) : 0;
    (void)temporal_blood_on_void_result(box_id, 0, (const uint8_t *)msg, (uint64_t)len);
}

static inline void deliver_handle_error_str(uint64_t box_id, const char *msg) {
    size_t len = (msg != NULL) ? strlen(msg) : 0;
    (void)temporal_blood_on_handle_result(box_id, 0, 0, (const uint8_t *)msg, (uint64_t)len);
}

static inline void deliver_rpc_error_str(uint64_t box_id, const char *msg) {
    size_t len = (msg != NULL) ? strlen(msg) : 0;
    (void)temporal_blood_on_rpc_result(box_id, 0, 0, (const uint8_t *)msg, (uint64_t)len, NULL, 0);
}

static inline void deliver_poll_error_str(uint64_t box_id, const char *msg) {
    size_t len = (msg != NULL) ? strlen(msg) : 0;
    (void)temporal_blood_on_poll_result(box_id, 0, (const uint8_t *)msg, (uint64_t)len);
}

/* --------------------------------------------------------------------------
 * Binary reader for length-prefixed slices & headers packed by Blood
 * -------------------------------------------------------------------------- */

typedef struct BlobReader {
    const uint8_t *data;
    size_t len;
    size_t pos;
} BlobReader;

static bool read_u8(BlobReader *r, uint8_t *out) {
    if (r->len - r->pos < 1) {
        return false;
    }
    *out = r->data[r->pos];
    r->pos += 1;
    return true;
}

static bool read_u32_le(BlobReader *r, uint32_t *out) {
    if (r->len - r->pos < 4) {
        return false;
    }
    const uint8_t *p = r->data + r->pos;
    *out = (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16)
         | ((uint32_t)p[3] << 24);
    r->pos += 4;
    return true;
}

static bool read_slice(BlobReader *r, TemporalCoreByteArrayRef *out) {
    uint32_t n = 0;
    if (!read_u32_le(r, &n)) {
        return false;
    }
    if ((size_t)n > r->len - r->pos) {
        return false;
    }
    *out = make_byte_ref(r->data + r->pos, (size_t)n);
    r->pos += (size_t)n;
    return true;
}

/*
 * Decode packed headers:
 *   [u32_le count]
 *   count * ([u32_le entry_len][entry_bytes: "<key>\n<value>"])
 *
 * Returns true on success. If count > 0, *out_alloc is heap-allocated and must
 * be freed by the caller after the TemporalCoreMetadataRef is no longer needed.
 */
static bool decode_metadata_refs(
    BlobReader *r,
    TemporalCoreMetadataRef *out_meta,
    TemporalCoreByteArrayRef **out_alloc
) {
    *out_meta = empty_byte_ref_array();
    *out_alloc = NULL;

    if (r->pos == r->len) {
        return true;
    }

    uint32_t count = 0;
    if (!read_u32_le(r, &count)) {
        return false;
    }
    if (count == 0) {
        return true;
    }

    TemporalCoreByteArrayRef *arr = (TemporalCoreByteArrayRef *)calloc(
        (size_t)count, sizeof(TemporalCoreByteArrayRef)
    );
    if (arr == NULL) {
        return false;
    }

    for (uint32_t i = 0; i < count; i++) {
        if (!read_slice(r, &arr[i])) {
            free(arr);
            return false;
        }
    }

    out_meta->data = arr;
    out_meta->size = (size_t)count;
    *out_alloc = arr;
    return true;
}

/*
 * Decode packed TemporalCorePluginInfo entries:
 *   [u32_le count]
 *   count * ([u32_le name_len][name_bytes][u32_le version_len][version_bytes])
 *
 * Always sets out_plugins->data to kEmptyPluginInfo (never NULL) when size == 0.
 */
static bool decode_plugin_infos(
    BlobReader *r,
    TemporalCorePluginInfoArray *out_plugins,
    TemporalCorePluginInfo **out_alloc
) {
    out_plugins->data = kEmptyPluginInfo;
    out_plugins->size = 0;
    *out_alloc = NULL;

    if (r->pos == r->len) {
        return true;
    }

    uint32_t count = 0;
    if (!read_u32_le(r, &count)) {
        return false;
    }
    if (count == 0) {
        return true;
    }

    TemporalCorePluginInfo *arr = (TemporalCorePluginInfo *)calloc(
        (size_t)count, sizeof(TemporalCorePluginInfo)
    );
    if (arr == NULL) {
        return false;
    }

    for (uint32_t i = 0; i < count; i++) {
        if (!read_slice(r, &arr[i].name) || !read_slice(r, &arr[i].version)) {
            free(arr);
            return false;
        }
    }

    out_plugins->data = arr;
    out_plugins->size = (size_t)count;
    *out_alloc = arr;
    return true;
}

/*
 * Decode optional TLS verification policy tail:
 *   [u8 disable_host_verification]
 *   [u8 verification_server_names_set]
 *   [u32_le count]
 *   count * ([u32_le name_len][name_bytes])
 *
 * When r->pos == r->len, leaves out_policy zeroed (backwards-compatible default).
 */
static bool decode_tls_verification_policy(
    BlobReader *r,
    TemporalBloodTlsVerificationPolicy *out_policy,
    TemporalBloodByteSlice **out_alloc
) {
    memset(out_policy, 0, sizeof(*out_policy));
    out_policy->verification_server_names = kEmptyBloodByteSlices;
    out_policy->verification_server_names_len = 0;
    *out_alloc = NULL;

    if (r->pos == r->len) {
        return true;
    }

    uint8_t disable_host_verification = 0;
    uint8_t verification_server_names_set = 0;
    uint32_t count = 0;
    if (!read_u8(r, &disable_host_verification)
        || !read_u8(r, &verification_server_names_set)
        || !read_u32_le(r, &count)) {
        return false;
    }

    out_policy->disable_host_verification = disable_host_verification;
    out_policy->verification_server_names_set = verification_server_names_set;

    if (count == 0) {
        return true;
    }

    TemporalBloodByteSlice *arr = (TemporalBloodByteSlice *)calloc(
        (size_t)count, sizeof(TemporalBloodByteSlice)
    );
    if (arr == NULL) {
        return false;
    }

    for (uint32_t i = 0; i < count; i++) {
        TemporalCoreByteArrayRef slice = empty_byte_ref();
        if (!read_slice(r, &slice)) {
            free(arr);
            return false;
        }
        arr[i].data = slice.data;
        arr[i].size = slice.size;
    }

    out_policy->verification_server_names = arr;
    out_policy->verification_server_names_len = (size_t)count;
    *out_alloc = arr;
    return true;
}

/* --------------------------------------------------------------------------
 * Refcounted C handle wrappers
 *
 * Keeping an atomic refcount on Runtime / Client / Worker / Server / CancelToken
 * guarantees that a cancelled Blood call can release its registry handle
 * immediately while any still-in-flight Tokio callback keeps the underlying
 * Rust pointer alive until the callback completes.
 *
 * When a Tokio callback drops the final reference to TemporalBloodRuntime, the
 * actual temporal_core_runtime_free call is offloaded to a detached pthread so
 * Tokio never panics from dropping a Runtime on one of its own worker threads.
 * -------------------------------------------------------------------------- */

typedef struct TemporalBloodRuntime {
    _Atomic uint64_t refs;
    struct TemporalCoreRuntime *raw;
} TemporalBloodRuntime;

typedef struct TemporalBloodClient {
    _Atomic uint64_t refs;
    TemporalBloodRuntime *rt;
    struct TemporalCoreConnection *raw;
} TemporalBloodClient;

typedef struct TemporalBloodCustomSlotState TemporalBloodCustomSlotState;
typedef struct WorkerOpCtx WorkerOpCtx;

static void custom_slot_state_shutdown_and_release(TemporalBloodCustomSlotState *state);

typedef struct TemporalBloodWorker {
    _Atomic uint64_t refs;
    TemporalBloodRuntime *rt;
    struct TemporalCoreWorker *raw;
    TemporalBloodCustomSlotState *custom_slots[4];
    TemporalBloodSlotEventQueue *slot_queue;
    pthread_mutex_t op_mu;
    uint64_t active_ops;
    bool finalize_requested;
    WorkerOpCtx *pending_finalize_ctx;
} TemporalBloodWorker;

typedef struct TemporalBloodServer {
    _Atomic uint64_t refs;
    TemporalBloodRuntime *rt;
    struct TemporalCoreEphemeralServer *raw;
} TemporalBloodServer;

typedef struct TemporalBloodCancelToken {
    _Atomic uint64_t refs;
    struct TemporalCoreCancellationToken *raw;
} TemporalBloodCancelToken;

static void *runtime_free_thread(void *arg) {
    TemporalBloodRuntime *rt = (TemporalBloodRuntime *)arg;
    if (rt != NULL) {
        if (rt->raw != NULL) {
            temporal_core_runtime_free(rt->raw);
        }
        free(rt);
    }
    return NULL;
}

static inline void rt_retain(TemporalBloodRuntime *rt) {
    atomic_fetch_add_explicit(&rt->refs, 1, memory_order_relaxed);
}

static void rt_release(TemporalBloodRuntime *rt, bool from_callback) {
    if (rt == NULL) {
        return;
    }
    if (atomic_fetch_sub_explicit(&rt->refs, 1, memory_order_acq_rel) == 1) {
        if (from_callback) {
            pthread_t tid;
            pthread_attr_t attr;
            if (pthread_attr_init(&attr) == 0) {
                (void)pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
                int rc = pthread_create(&tid, &attr, runtime_free_thread, rt);
                (void)pthread_attr_destroy(&attr);
                if (rc == 0) {
                    return;
                }
            }
        }
        if (rt->raw != NULL) {
            temporal_core_runtime_free(rt->raw);
        }
        free(rt);
    }
}

static inline void client_retain(TemporalBloodClient *client) {
    atomic_fetch_add_explicit(&client->refs, 1, memory_order_relaxed);
}

static void client_release(TemporalBloodClient *client, bool from_callback) {
    if (client == NULL) {
        return;
    }
    if (atomic_fetch_sub_explicit(&client->refs, 1, memory_order_acq_rel) == 1) {
        TemporalBloodRuntime *rt = client->rt;
        if (client->raw != NULL) {
            temporal_core_client_free(client->raw);
        }
        free(client);
        rt_release(rt, from_callback);
    }
}

static inline void worker_retain(TemporalBloodWorker *worker) {
    atomic_fetch_add_explicit(&worker->refs, 1, memory_order_relaxed);
}

static void worker_release(TemporalBloodWorker *worker, bool from_callback) {
    if (worker == NULL) {
        return;
    }
    if (atomic_fetch_sub_explicit(&worker->refs, 1, memory_order_acq_rel) == 1) {
        TemporalBloodRuntime *rt = worker->rt;
        if (worker->raw != NULL) {
            temporal_core_worker_free(worker->raw);
        }
        /*
         * Pinned sdk-rust 604a6201 holds raw *const CustomSlotSupplierCallbacks
         * and never invokes callbacks.free on Drop. Release owned custom slot
         * states and event queue here after temporal_core_worker_free finishes.
         */
        temporal_blood_slot_queue_shutdown(worker->slot_queue);
        for (size_t i = 0; i < 4; i++) {
            if (worker->custom_slots[i] != NULL) {
                custom_slot_state_shutdown_and_release(worker->custom_slots[i]);
            }
        }
        temporal_blood_slot_queue_release(worker->slot_queue);
        pthread_mutex_destroy(&worker->op_mu);
        free(worker);
        rt_release(rt, from_callback);
    }
}

static inline void server_retain(TemporalBloodServer *server) {
    atomic_fetch_add_explicit(&server->refs, 1, memory_order_relaxed);
}

static void server_release(TemporalBloodServer *server, bool from_callback) {
    if (server == NULL) {
        return;
    }
    if (atomic_fetch_sub_explicit(&server->refs, 1, memory_order_acq_rel) == 1) {
        TemporalBloodRuntime *rt = server->rt;
        if (server->raw != NULL) {
            temporal_core_ephemeral_server_free(server->raw);
        }
        free(server);
        rt_release(rt, from_callback);
    }
}

static inline void cancel_token_retain(TemporalBloodCancelToken *tok) {
    if (tok != NULL) {
        atomic_fetch_add_explicit(&tok->refs, 1, memory_order_relaxed);
    }
}

static void cancel_token_release(TemporalBloodCancelToken *tok) {
    if (tok == NULL) {
        return;
    }
    if (atomic_fetch_sub_explicit(&tok->refs, 1, memory_order_acq_rel) == 1) {
        if (tok->raw != NULL) {
            temporal_core_cancellation_token_free(tok->raw);
        }
        free(tok);
    }
}

/* --------------------------------------------------------------------------
 * Internal cross-TU helpers (declared in secrets.h)
 * -------------------------------------------------------------------------- */

void temporal_blood_internal_runtime_retain(TemporalBloodRuntime *rt) {
    if (rt != NULL) {
        rt_retain(rt);
    }
}

void temporal_blood_internal_runtime_release(TemporalBloodRuntime *rt, bool from_callback) {
    rt_release(rt, from_callback);
}

struct TemporalCoreRuntime *temporal_blood_internal_runtime_raw(TemporalBloodRuntime *rt) {
    return (rt != NULL) ? rt->raw : NULL;
}

void temporal_blood_internal_cancel_token_retain(TemporalBloodCancelToken *tok) {
    cancel_token_retain(tok);
}

void temporal_blood_internal_cancel_token_release(TemporalBloodCancelToken *tok) {
    cancel_token_release(tok);
}

const struct TemporalCoreCancellationToken *temporal_blood_internal_cancel_token_raw(
    TemporalBloodCancelToken *tok
) {
    return (tok != NULL) ? tok->raw : NULL;
}

uint8_t temporal_blood_internal_deliver_bytes(
    uint64_t box_id,
    uint8_t ok,
    const uint8_t *data,
    size_t len
) {
    return temporal_blood_on_poll_result(box_id, ok ? 1 : 0, data, len);
}

/* --------------------------------------------------------------------------
 * CancellationToken exports
 * -------------------------------------------------------------------------- */

uint64_t temporal_blood_cancel_token_new(void) {
    struct TemporalCoreCancellationToken *raw = temporal_core_cancellation_token_new();
    if (raw == NULL) {
        return 0;
    }
    TemporalBloodCancelToken *tok =
        (TemporalBloodCancelToken *)calloc(1, sizeof(TemporalBloodCancelToken));
    if (tok == NULL) {
        temporal_core_cancellation_token_free(raw);
        return 0;
    }
    atomic_init(&tok->refs, 1);
    tok->raw = raw;
    return (uint64_t)(uintptr_t)tok;
}

void temporal_blood_cancel_token_cancel(uint64_t token_handle) {
    TemporalBloodCancelToken *tok = (TemporalBloodCancelToken *)(uintptr_t)token_handle;
    if (tok != NULL && tok->raw != NULL) {
        temporal_core_cancellation_token_cancel(tok->raw);
    }
}

void temporal_blood_cancel_token_release(uint64_t token_handle) {
    TemporalBloodCancelToken *tok = (TemporalBloodCancelToken *)(uintptr_t)token_handle;
    cancel_token_release(tok);
}

/* --------------------------------------------------------------------------
 * Runtime exports
 * -------------------------------------------------------------------------- */

void temporal_blood_runtime_new(
    const TemporalBloodRuntimeScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
) {
    if (scalars == NULL) {
        deliver_handle_error_str(box_id, "null runtime scalars");
        return;
    }

    BlobReader r = {blobs_ptr, blobs_len, 0};
    TemporalCoreByteArrayRef log_level = empty_byte_ref();
    TemporalCoreByteArrayRef metric_prefix = empty_byte_ref();
    TemporalCoreByteArrayRef global_tags_nl = empty_byte_ref();
    TemporalCoreByteArrayRef prom_bind_address = empty_byte_ref();
    TemporalCoreByteArrayRef otel_url = empty_byte_ref();
    TemporalCoreByteArrayRef otel_headers_nl = empty_byte_ref();

    if (!read_slice(&r, &log_level)
        || !read_slice(&r, &metric_prefix)
        || !read_slice(&r, &global_tags_nl)
        || !read_slice(&r, &prom_bind_address)
        || !read_slice(&r, &otel_url)
        || !read_slice(&r, &otel_headers_nl)) {
        deliver_handle_error_str(box_id, "malformed runtime telemetry payload");
        return;
    }

    TemporalCoreLoggingOptions logging_opts;
    memset(&logging_opts, 0, sizeof(logging_opts));

    TemporalCorePrometheusOptions prom_opts;
    memset(&prom_opts, 0, sizeof(prom_opts));

    TemporalCoreOpenTelemetryOptions otel_opts;
    memset(&otel_opts, 0, sizeof(otel_opts));

    TemporalCoreMetricsOptions metrics_opts;
    memset(&metrics_opts, 0, sizeof(metrics_opts));

    TemporalCoreTelemetryOptions telemetry_opts;
    memset(&telemetry_opts, 0, sizeof(telemetry_opts));

    TemporalCoreRuntimeInfo native_runtime_info[1];
    native_runtime_info[0].runtime_type = TemporalCoreRuntimeType_Native;
    native_runtime_info[0].version = cstr_byte_ref("0.0.30");

    TemporalCoreRuntimeOptions opts;
    memset(&opts, 0, sizeof(opts));
    opts.worker_heartbeat_interval_millis = scalars->heartbeat_interval_ms;
    opts.disable_environment_info = (scalars->disable_environment_info != 0);
    if (opts.disable_environment_info) {
        opts.runtime_info.data = kEmptyRuntimeInfo;
        opts.runtime_info.size = 0;
    } else {
        opts.runtime_info.data = native_runtime_info;
        opts.runtime_info.size = 1;
    }

    if (log_level.size > 0) {
        logging_opts.filter = log_level;
        telemetry_opts.logging = &logging_opts;
    }

    if (scalars->has_telemetry != 0 && scalars->metrics_kind != 0) {
        metrics_opts.attach_service_name = (scalars->attach_service_name != 0);
        metrics_opts.global_tags = global_tags_nl;
        metrics_opts.metric_prefix = metric_prefix;
        if (scalars->metrics_kind == 1) {
            prom_opts.bind_address = prom_bind_address;
            prom_opts.counters_total_suffix = (scalars->prom_counters_total_suffix != 0);
            prom_opts.unit_suffix = (scalars->prom_unit_suffix != 0);
            prom_opts.durations_as_seconds = (scalars->durations_as_seconds != 0);
            prom_opts.histogram_bucket_overrides = empty_byte_ref();
            metrics_opts.prometheus = &prom_opts;
        } else if (scalars->metrics_kind == 2) {
            otel_opts.url = otel_url;
            otel_opts.headers = otel_headers_nl;
            otel_opts.metric_periodicity_millis = scalars->otel_periodicity_ms;
            otel_opts.metric_temporality = (scalars->otel_temporality == 2)
                ? TemporalCoreOpenTelemetryMetricTemporality_Delta
                : TemporalCoreOpenTelemetryMetricTemporality_Cumulative;
            otel_opts.durations_as_seconds = (scalars->durations_as_seconds != 0);
            otel_opts.protocol = (scalars->otel_protocol == 2)
                ? TemporalCoreOpenTelemetryProtocol_Http
                : TemporalCoreOpenTelemetryProtocol_Grpc;
            otel_opts.histogram_bucket_overrides = empty_byte_ref();
            otel_opts.histogram_aggregation =
                TemporalCoreOpenTelemetryHistogramAggregation_ExplicitBuckets;
            otel_opts.exponential_histogram_name_suffix = empty_byte_ref();
            metrics_opts.opentelemetry = &otel_opts;
        } else {
            deliver_handle_error_str(box_id, "invalid runtime telemetry metrics kind");
            return;
        }
        telemetry_opts.metrics = &metrics_opts;
    }

    if (telemetry_opts.logging != NULL || telemetry_opts.metrics != NULL) {
        opts.telemetry = &telemetry_opts;
    }

    TemporalCoreRuntimeOrFail res = temporal_core_runtime_new(&opts);
    if (res.fail != NULL) {
        (void)temporal_blood_on_handle_result(
            box_id, 0, 0, res.fail->data, (uint64_t)res.fail->size
        );
        /* Per sdk-core-c-bridge contract: free fail using dummy runtime first, then free runtime. */
        temporal_core_byte_array_free(res.runtime, res.fail);
        if (res.runtime != NULL) {
            temporal_core_runtime_free(res.runtime);
        }
        return;
    }

    if (res.runtime == NULL) {
        deliver_handle_error_str(box_id, "temporal_core_runtime_new returned null runtime");
        return;
    }

    TemporalBloodRuntime *rt = (TemporalBloodRuntime *)calloc(1, sizeof(TemporalBloodRuntime));
    if (rt == NULL) {
        temporal_core_runtime_free(res.runtime);
        deliver_handle_error_str(box_id, "out of memory allocating runtime wrapper");
        return;
    }
    atomic_init(&rt->refs, 1);
    rt->raw = res.runtime;

    uint8_t delivered = temporal_blood_on_handle_result(
        box_id, 1, (uint64_t)(uintptr_t)rt, NULL, 0
    );
    if (delivered == 0) {
        rt_release(rt, false);
    }
}

void temporal_blood_runtime_release(uint64_t runtime_handle) {
    TemporalBloodRuntime *rt = (TemporalBloodRuntime *)(uintptr_t)runtime_handle;
    rt_release(rt, false);
}

/* --------------------------------------------------------------------------
 * Client connect, metadata, api_key, and raw RPC exports
 * -------------------------------------------------------------------------- */

typedef struct ClientConnectCtx {
    TemporalBloodRuntime *rt;
    uint64_t box_id;
} ClientConnectCtx;

static void on_client_connect(
    void *user_data,
    struct TemporalCoreConnection *success,
    const struct TemporalCoreByteArray *fail
) {
    ClientConnectCtx *ctx = (ClientConnectCtx *)user_data;
    TemporalBloodRuntime *rt = ctx->rt;
    uint64_t box_id = ctx->box_id;
    free(ctx);

    if (fail != NULL) {
        (void)temporal_blood_on_handle_result(
            box_id, 0, 0, fail->data, (uint64_t)fail->size
        );
        temporal_core_byte_array_free(rt->raw, fail);
        if (success != NULL) {
            temporal_core_client_free(success);
        }
        rt_release(rt, true);
        return;
    }

    if (success == NULL) {
        deliver_handle_error_str(box_id, "client connect returned null connection without error");
        rt_release(rt, true);
        return;
    }

    TemporalBloodClient *client = (TemporalBloodClient *)calloc(1, sizeof(TemporalBloodClient));
    if (client == NULL) {
        temporal_core_client_free(success);
        deliver_handle_error_str(box_id, "out of memory allocating client wrapper");
        rt_release(rt, true);
        return;
    }
    atomic_init(&client->refs, 1);
    /* Transfer the context's retained runtime ref to the new client wrapper. */
    client->rt = rt;
    client->raw = success;

    uint8_t delivered = temporal_blood_on_handle_result(
        box_id, 1, (uint64_t)(uintptr_t)client, NULL, 0
    );
    if (delivered == 0) {
        /* Caller cancelled before connect finished; drop client cleanly without leaking. */
        client_release(client, true);
    }
}

void temporal_blood_client_connect(
    uint64_t runtime_handle,
    const TemporalBloodClientConnectScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
) {
    TemporalBloodRuntime *rt = (TemporalBloodRuntime *)(uintptr_t)runtime_handle;
    if (rt == NULL || rt->raw == NULL || scalars == NULL) {
        deliver_handle_error_str(box_id, "invalid runtime or client connect options");
        return;
    }

    /*
     * Note: TemporalCoreConnectionOptions in the pinned sdk-core-c-bridge header
     * does not expose skip_get_system_info yet; keep the parameter in the shim
     * contract so future upstream updates wire through without ABI churn.
     */
    (void)scalars->skip_get_system_info;

    BlobReader reader = {blobs_ptr, (blobs_ptr != NULL) ? blobs_len : 0, 0};
    TemporalCoreByteArrayRef target_url;
    TemporalCoreByteArrayRef client_name;
    TemporalCoreByteArrayRef client_version;
    TemporalCoreByteArrayRef identity;
    TemporalCoreByteArrayRef api_key;
    TemporalCoreByteArrayRef tls_root_ca;
    TemporalCoreByteArrayRef tls_domain;
    TemporalCoreByteArrayRef tls_client_cert;
    TemporalCoreByteArrayRef tls_client_key;
    TemporalCoreByteArrayRef proxy_target_host;
    TemporalCoreByteArrayRef proxy_user;
    TemporalCoreByteArrayRef proxy_pass;
    TemporalCoreMetadataRef metadata;
    TemporalCoreByteArrayRef *metadata_alloc = NULL;
    TemporalCoreMetadataRef binary_metadata;
    TemporalCoreByteArrayRef *binary_metadata_alloc = NULL;
    TemporalBloodTlsVerificationPolicy tls_policy;
    TemporalBloodByteSlice *tls_names_alloc = NULL;

    if (!read_slice(&reader, &target_url)
        || !read_slice(&reader, &client_name)
        || !read_slice(&reader, &client_version)
        || !read_slice(&reader, &identity)
        || !read_slice(&reader, &api_key)
        || !read_slice(&reader, &tls_root_ca)
        || !read_slice(&reader, &tls_domain)
        || !read_slice(&reader, &tls_client_cert)
        || !read_slice(&reader, &tls_client_key)
        || !read_slice(&reader, &proxy_target_host)
        || !read_slice(&reader, &proxy_user)
        || !read_slice(&reader, &proxy_pass)
        || !decode_metadata_refs(&reader, &metadata, &metadata_alloc)
        || !decode_metadata_refs(&reader, &binary_metadata, &binary_metadata_alloc)
        || !decode_tls_verification_policy(&reader, &tls_policy, &tls_names_alloc)) {
        free(tls_names_alloc);
        free(binary_metadata_alloc);
        free(metadata_alloc);
        deliver_handle_error_str(box_id, "malformed client connect options buffer");
        return;
    }

    TemporalCoreClientTlsOptions tls_opts;
    memset(&tls_opts, 0, sizeof(tls_opts));
    tls_opts.server_root_ca_cert = tls_root_ca;
    tls_opts.domain = tls_domain;
    tls_opts.client_cert = tls_client_cert;
    tls_opts.client_private_key = tls_client_key;

    TemporalCoreClientRetryOptions retry_opts;
    memset(&retry_opts, 0, sizeof(retry_opts));
    retry_opts.initial_interval_millis = scalars->retry_initial_interval_ms;
    retry_opts.randomization_factor = scalars->retry_randomization_factor;
    retry_opts.multiplier = scalars->retry_multiplier;
    retry_opts.max_interval_millis = scalars->retry_max_interval_ms;
    retry_opts.max_elapsed_time_millis = scalars->retry_max_elapsed_time_ms;
    retry_opts.max_retries = (uintptr_t)scalars->retry_max_retries;

    TemporalCoreClientKeepAliveOptions keep_alive_opts;
    memset(&keep_alive_opts, 0, sizeof(keep_alive_opts));
    keep_alive_opts.interval_millis = scalars->keep_alive_interval_ms;
    keep_alive_opts.timeout_millis = scalars->keep_alive_timeout_ms;

    TemporalCoreClientHttpConnectProxyOptions proxy_opts;
    memset(&proxy_opts, 0, sizeof(proxy_opts));
    proxy_opts.target_host = proxy_target_host;
    proxy_opts.username = proxy_user;
    proxy_opts.password = proxy_pass;

    TemporalCoreClientDnsLoadBalancingOptions dns_opts;
    memset(&dns_opts, 0, sizeof(dns_opts));
    dns_opts.resolution_interval_millis = scalars->dns_resolution_interval_ms;

    TemporalCoreConnectionOptions conn_opts;
    memset(&conn_opts, 0, sizeof(conn_opts));
    conn_opts.target_url = target_url;
    conn_opts.client_name = client_name;
    conn_opts.client_version = client_version;
    conn_opts.metadata = metadata;
    conn_opts.binary_metadata = binary_metadata;
    conn_opts.api_key = api_key;
    conn_opts.identity = identity;
    conn_opts.tls_options = scalars->has_tls ? &tls_opts : NULL;
    conn_opts.retry_options = scalars->has_retry ? &retry_opts : NULL;
    conn_opts.keep_alive_options = scalars->has_keep_alive ? &keep_alive_opts : NULL;
    conn_opts.http_connect_proxy_options = scalars->has_proxy ? &proxy_opts : NULL;
    conn_opts.dns_load_balancing_options = scalars->has_dns_load_balancing ? &dns_opts : NULL;
    conn_opts.grpc_compression = (scalars->grpc_compression == 1)
        ? TemporalCoreClientGrpcCompression_None
        : TemporalCoreClientGrpcCompression_Gzip;

    ClientConnectCtx *ctx = (ClientConnectCtx *)calloc(1, sizeof(ClientConnectCtx));
    if (ctx == NULL) {
        free(tls_names_alloc);
        free(binary_metadata_alloc);
        free(metadata_alloc);
        deliver_handle_error_str(box_id, "out of memory allocating client connect context");
        return;
    }
    rt_retain(rt);
    ctx->rt = rt;
    ctx->box_id = box_id;

    const TemporalBloodTlsVerificationPolicy *tls_policy_ptr =
        scalars->has_tls ? &tls_policy : NULL;
    temporal_blood_core_client_connect_ex(
        rt->raw,
        &conn_opts,
        tls_policy_ptr,
        ctx,
        on_client_connect
    );
    /* temporal_blood_core_client_connect_ex converts options synchronously before spawning Tokio. */
    free(tls_names_alloc);
    free(binary_metadata_alloc);
    free(metadata_alloc);
}

void temporal_blood_client_release(uint64_t client_handle) {
    TemporalBloodClient *client = (TemporalBloodClient *)(uintptr_t)client_handle;
    client_release(client, false);
}

static void update_client_metadata_packed(
    uint64_t client_handle,
    const uint8_t *packed_ptr,
    size_t packed_len,
    bool is_binary
) {
    TemporalBloodClient *client = (TemporalBloodClient *)(uintptr_t)client_handle;
    if (client == NULL || client->raw == NULL) {
        return;
    }
    BlobReader reader = {packed_ptr, (packed_ptr != NULL) ? packed_len : 0, 0};
    TemporalCoreMetadataRef metadata;
    TemporalCoreByteArrayRef *metadata_alloc = NULL;
    if (decode_metadata_refs(&reader, &metadata, &metadata_alloc)) {
        if (is_binary) {
            temporal_core_client_update_binary_metadata(client->raw, metadata);
        } else {
            temporal_core_client_update_metadata(client->raw, metadata);
        }
    }
    free(metadata_alloc);
}

void temporal_blood_client_update_headers(
    uint64_t client_handle,
    const uint8_t *headers_packed_ptr,
    size_t headers_packed_len
) {
    update_client_metadata_packed(client_handle, headers_packed_ptr, headers_packed_len, false);
}

void temporal_blood_client_update_binary_headers(
    uint64_t client_handle,
    const uint8_t *binary_headers_packed_ptr,
    size_t binary_headers_packed_len
) {
    update_client_metadata_packed(
        client_handle, binary_headers_packed_ptr, binary_headers_packed_len, true
    );
}

void temporal_blood_client_update_api_key(
    uint64_t client_handle,
    const uint8_t *api_key_ptr,
    size_t api_key_len
) {
    TemporalBloodClient *client = (TemporalBloodClient *)(uintptr_t)client_handle;
    if (client == NULL || client->raw == NULL) {
        return;
    }
    temporal_core_client_update_api_key(client->raw, make_byte_ref(api_key_ptr, api_key_len));
}

/*
 * temporal_core_client_rpc_call borrows `options` across the spawned Tokio task,
 * so RpcCallCtx owns deep copies of rpc, req, headers, metadata array, and the
 * refcounted client & cancel token until the callback fires.
 */
typedef struct RpcCallCtx {
    TemporalBloodClient *client;
    TemporalBloodCancelToken *cancel_token;
    uint64_t box_id;
    uint8_t *rpc_buf;
    uint8_t *req_buf;
    uint8_t *headers_buf;
    TemporalCoreByteArrayRef *metadata_alloc;
    uint8_t *binary_headers_buf;
    TemporalCoreByteArrayRef *binary_metadata_alloc;
    TemporalCoreRpcCallOptions opts;
} RpcCallCtx;

static void rpc_ctx_free(RpcCallCtx *ctx, bool from_callback) {
    if (ctx == NULL) {
        return;
    }
    TemporalBloodClient *client = ctx->client;
    TemporalBloodCancelToken *tok = ctx->cancel_token;
    free(ctx->binary_metadata_alloc);
    free(ctx->binary_headers_buf);
    free(ctx->metadata_alloc);
    free(ctx->headers_buf);
    free(ctx->req_buf);
    free(ctx->rpc_buf);
    free(ctx);
    cancel_token_release(tok);
    client_release(client, from_callback);
}

static void on_rpc_call(
    void *user_data,
    const struct TemporalCoreByteArray *success,
    uint32_t status_code,
    const struct TemporalCoreByteArray *failure_message,
    const struct TemporalCoreByteArray *failure_details
) {
    RpcCallCtx *ctx = (RpcCallCtx *)user_data;
    struct TemporalCoreRuntime *raw_rt = ctx->client->rt->raw;
    uint64_t box_id = ctx->box_id;

    if (success != NULL) {
        (void)temporal_blood_on_rpc_result(
            box_id, 1, 0, success->data, (uint64_t)success->size, NULL, 0
        );
    } else {
        const uint8_t *msg_ptr = (failure_message != NULL) ? failure_message->data : NULL;
        uint64_t msg_len = (failure_message != NULL) ? (uint64_t)failure_message->size : 0;
        const uint8_t *det_ptr = (failure_details != NULL) ? failure_details->data : NULL;
        uint64_t det_len = (failure_details != NULL) ? (uint64_t)failure_details->size : 0;
        (void)temporal_blood_on_rpc_result(
            box_id, 0, status_code, msg_ptr, msg_len, det_ptr, det_len
        );
    }

    if (success != NULL) {
        temporal_core_byte_array_free(raw_rt, success);
    }
    if (failure_message != NULL) {
        temporal_core_byte_array_free(raw_rt, failure_message);
    }
    if (failure_details != NULL) {
        temporal_core_byte_array_free(raw_rt, failure_details);
    }

    rpc_ctx_free(ctx, true);
}

void temporal_blood_client_rpc_call(
    uint64_t client_handle,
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
    uint64_t cancel_token_handle,
    uint64_t box_id
) {
    TemporalBloodClient *client = (TemporalBloodClient *)(uintptr_t)client_handle;
    if (client == NULL || client->raw == NULL) {
        deliver_rpc_error_str(box_id, "invalid client handle");
        return;
    }

    RpcCallCtx *ctx = (RpcCallCtx *)calloc(1, sizeof(RpcCallCtx));
    if (ctx == NULL) {
        deliver_rpc_error_str(box_id, "out of memory allocating rpc context");
        return;
    }

    client_retain(client);
    ctx->client = client;
    ctx->box_id = box_id;

    TemporalBloodCancelToken *tok = (TemporalBloodCancelToken *)(uintptr_t)cancel_token_handle;
    if (tok != NULL) {
        cancel_token_retain(tok);
        ctx->cancel_token = tok;
    }

    if (rpc_ptr != NULL && rpc_len > 0) {
        ctx->rpc_buf = (uint8_t *)malloc(rpc_len);
        if (ctx->rpc_buf == NULL) {
            rpc_ctx_free(ctx, false);
            deliver_rpc_error_str(box_id, "out of memory copying rpc name");
            return;
        }
        memcpy(ctx->rpc_buf, rpc_ptr, rpc_len);
    }

    if (req_ptr != NULL && req_len > 0) {
        ctx->req_buf = (uint8_t *)malloc(req_len);
        if (ctx->req_buf == NULL) {
            rpc_ctx_free(ctx, false);
            deliver_rpc_error_str(box_id, "out of memory copying rpc request");
            return;
        }
        memcpy(ctx->req_buf, req_ptr, req_len);
    }

    TemporalCoreMetadataRef metadata = empty_byte_ref_array();
    if (headers_packed_ptr != NULL && headers_packed_len > 0) {
        ctx->headers_buf = (uint8_t *)malloc(headers_packed_len);
        if (ctx->headers_buf == NULL) {
            rpc_ctx_free(ctx, false);
            deliver_rpc_error_str(box_id, "out of memory copying rpc headers");
            return;
        }
        memcpy(ctx->headers_buf, headers_packed_ptr, headers_packed_len);
        BlobReader reader = {ctx->headers_buf, headers_packed_len, 0};
        if (!decode_metadata_refs(&reader, &metadata, &ctx->metadata_alloc)) {
            rpc_ctx_free(ctx, false);
            deliver_rpc_error_str(box_id, "malformed rpc headers buffer");
            return;
        }
    }

    TemporalCoreMetadataRef binary_metadata = empty_byte_ref_array();
    if (binary_headers_packed_ptr != NULL && binary_headers_packed_len > 0) {
        ctx->binary_headers_buf = (uint8_t *)malloc(binary_headers_packed_len);
        if (ctx->binary_headers_buf == NULL) {
            rpc_ctx_free(ctx, false);
            deliver_rpc_error_str(box_id, "out of memory copying rpc binary headers");
            return;
        }
        memcpy(ctx->binary_headers_buf, binary_headers_packed_ptr, binary_headers_packed_len);
        BlobReader reader = {ctx->binary_headers_buf, binary_headers_packed_len, 0};
        if (!decode_metadata_refs(&reader, &binary_metadata, &ctx->binary_metadata_alloc)) {
            rpc_ctx_free(ctx, false);
            deliver_rpc_error_str(box_id, "malformed rpc binary headers buffer");
            return;
        }
    }

    ctx->opts.service = (TemporalCoreRpcService)service;
    ctx->opts.rpc = make_byte_ref(ctx->rpc_buf, rpc_len);
    ctx->opts.req = make_byte_ref(ctx->req_buf, req_len);
    ctx->opts.retry = (retry != 0);
    ctx->opts.metadata = metadata;
    ctx->opts.binary_metadata = binary_metadata;
    ctx->opts.timeout_millis = timeout_ms;
    ctx->opts.cancellation_token = (ctx->cancel_token != NULL) ? ctx->cancel_token->raw : NULL;

    temporal_core_client_rpc_call(client->raw, &ctx->opts, ctx, on_rpc_call);
}

/* --------------------------------------------------------------------------
 * Worker exports
 * -------------------------------------------------------------------------- */

/* --------------------------------------------------------------------------
 * Custom slot supplier callback state (owned/refcounted by TemporalBloodWorker)
 * -------------------------------------------------------------------------- */

typedef struct PendingSlotReserve {
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx;
    struct timespec ready_at;
    bool has_ready_at;
    struct PendingSlotReserve *next;
} PendingSlotReserve;

struct TemporalBloodCustomSlotState {
    _Atomic uint64_t refs;
    uint64_t max_slots;
    uint64_t reserve_delay_ms;
    bool report_available_slots;
    uint64_t active_slots;
    uint64_t next_permit_id;
    TemporalBloodSlotRoute *route; /* non-NULL in handler-bound event queue mode */
    TemporalCoreCustomSlotSupplierCallbacks callbacks;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    bool shutdown;
    bool thread_started;
    pthread_t waiter_thread;
    PendingSlotReserve *pending_head;
    PendingSlotReserve *pending_tail;
};

static uint8_t slot_deliver_poll_cb(
    uint64_t box_id,
    uint8_t code,
    const uint8_t *data,
    size_t len
) {
    return temporal_blood_on_poll_result(box_id, code, data, len);
}

static inline void custom_slot_state_retain(TemporalBloodCustomSlotState *state) {
    atomic_fetch_add_explicit(&state->refs, 1, memory_order_relaxed);
}

static void custom_slot_state_release(TemporalBloodCustomSlotState *state) {
    if (state == NULL) {
        return;
    }
    if (atomic_fetch_sub_explicit(&state->refs, 1, memory_order_acq_rel) == 1) {
        PendingSlotReserve *cur = state->pending_head;
        while (cur != NULL) {
            PendingSlotReserve *next = cur->next;
            free(cur);
            cur = next;
        }
        temporal_blood_slot_route_free(state->route);
        pthread_cond_destroy(&state->cv);
        pthread_mutex_destroy(&state->mu);
        free(state);
    }
}

static void custom_slot_state_shutdown_and_release(TemporalBloodCustomSlotState *state) {
    if (state == NULL) {
        return;
    }
    bool join_thread = false;
    pthread_t tid;
    pthread_mutex_lock(&state->mu);
    state->shutdown = true;
    if (state->thread_started) {
        join_thread = true;
        tid = state->waiter_thread;
        state->thread_started = false;
    }
    pthread_cond_broadcast(&state->cv);
    pthread_mutex_unlock(&state->mu);
    if (join_thread) {
        (void)pthread_join(tid, NULL);
    }
    custom_slot_state_release(state);
}

static bool timespec_is_reached(const struct timespec *now, const struct timespec *target) {
    if (now->tv_sec != target->tv_sec) {
        return now->tv_sec > target->tv_sec;
    }
    return now->tv_nsec >= target->tv_nsec;
}

static struct timespec timespec_add_ms(struct timespec base, uint64_t ms) {
    base.tv_sec += (time_t)(ms / 1000);
    base.tv_nsec += (long)((ms % 1000) * 1000000ULL);
    if (base.tv_nsec >= 1000000000L) {
        base.tv_sec += 1;
        base.tv_nsec -= 1000000000L;
    }
    return base;
}

static uintptr_t alloc_non_zero_permit_locked(TemporalBloodCustomSlotState *state) {
    if (state->active_slots >= state->max_slots) {
        return 0;
    }
    uint64_t permit = state->next_permit_id;
    if (permit == 0) {
        permit = 1;
    }
    state->next_permit_id = (permit == UINT64_MAX) ? 1 : (permit + 1);
    /* Ensure cast to uintptr_t is also non-zero on 32-bit platforms. */
    uintptr_t out = (uintptr_t)permit;
    if (out == 0) {
        out = 1;
        state->next_permit_id = 2;
    }
    state->active_slots += 1;
    return out;
}

static void rollback_permit_locked(TemporalBloodCustomSlotState *state) {
    if (state->active_slots > 0) {
        state->active_slots -= 1;
    }
    pthread_cond_broadcast(&state->cv);
}

/*
 * Complete an async slot reservation with a non-zero permit_id while state->mu
 * is unlocked. If Core already cancelled this reservation, roll back the permit
 * and finalize cancellation via temporal_core_complete_async_cancel_reserve.
 */
static void complete_or_rollback_async_reserve(
    TemporalBloodCustomSlotState *state,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
    uintptr_t permit
) {
    bool completed = temporal_core_complete_async_reserve(completion_ctx, permit);
    if (!completed) {
        pthread_mutex_lock(&state->mu);
        rollback_permit_locked(state);
        pthread_mutex_unlock(&state->mu);
        (void)temporal_core_complete_async_cancel_reserve(completion_ctx);
    }
}

static void unlink_pending_node_locked(
    TemporalBloodCustomSlotState *state,
    PendingSlotReserve *target
) {
    PendingSlotReserve *prev = NULL;
    PendingSlotReserve *cur = state->pending_head;
    while (cur != NULL) {
        if (cur == target) {
            if (prev == NULL) {
                state->pending_head = cur->next;
            } else {
                prev->next = cur->next;
            }
            if (state->pending_tail == cur) {
                state->pending_tail = prev;
            }
            cur->next = NULL;
            return;
        }
        prev = cur;
        cur = cur->next;
    }
}

static void *custom_slot_waiter_main(void *arg) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)arg;
    pthread_mutex_lock(&state->mu);
    for (;;) {
        if (state->shutdown) {
            break;
        }
        if (state->pending_head == NULL) {
            (void)pthread_cond_wait(&state->cv, &state->mu);
            continue;
        }

        struct timespec now;
        bool have_now = (timespec_get(&now, TIME_UTC) == TIME_UTC);
        bool has_earliest = false;
        struct timespec earliest = now;
        PendingSlotReserve *ready_node = NULL;

        PendingSlotReserve *cur = state->pending_head;
        while (cur != NULL) {
            if (state->active_slots < state->max_slots) {
                if (!cur->has_ready_at || !have_now || timespec_is_reached(&now, &cur->ready_at)) {
                    ready_node = cur;
                    break;
                }
                if (!has_earliest || timespec_is_reached(&earliest, &cur->ready_at)) {
                    earliest = cur->ready_at;
                    has_earliest = true;
                }
            }
            cur = cur->next;
        }

        if (ready_node != NULL) {
            uintptr_t permit = alloc_non_zero_permit_locked(state);
            if (permit != 0) {
                unlink_pending_node_locked(state, ready_node);
                const struct TemporalCoreSlotReserveCompletionCtx *cctx =
                    ready_node->completion_ctx;
                free(ready_node);
                pthread_mutex_unlock(&state->mu);

                complete_or_rollback_async_reserve(state, cctx, permit);

                pthread_mutex_lock(&state->mu);
                continue;
            }
        }

        if (has_earliest) {
            (void)pthread_cond_timedwait(&state->cv, &state->mu, &earliest);
        } else {
            (void)pthread_cond_wait(&state->cv, &state->mu);
        }
    }
    pthread_mutex_unlock(&state->mu);
    custom_slot_state_release(state);
    return NULL;
}

static void custom_slot_reserve_cb(
    const struct TemporalCoreSlotReserveCtx *ctx,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
    void *user_data
) {
    (void)ctx;
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state == NULL || completion_ctx == NULL) {
        return;
    }

    pthread_mutex_lock(&state->mu);
    if (state->reserve_delay_ms == 0 && state->pending_head == NULL) {
        uintptr_t permit = alloc_non_zero_permit_locked(state);
        if (permit != 0) {
            pthread_mutex_unlock(&state->mu);
            complete_or_rollback_async_reserve(state, completion_ctx, permit);
            return;
        }
    }

    PendingSlotReserve *node = (PendingSlotReserve *)calloc(1, sizeof(PendingSlotReserve));
    if (node == NULL) {
        pthread_mutex_unlock(&state->mu);
        (void)temporal_core_complete_async_cancel_reserve(completion_ctx);
        return;
    }
    node->completion_ctx = completion_ctx;
    if (state->reserve_delay_ms > 0) {
        struct timespec now;
        if (timespec_get(&now, TIME_UTC) == TIME_UTC) {
            node->ready_at = timespec_add_ms(now, state->reserve_delay_ms);
            node->has_ready_at = true;
        }
    }
    if (state->shutdown) {
        pthread_mutex_unlock(&state->mu);
        free(node);
        (void)temporal_core_complete_async_cancel_reserve(completion_ctx);
        return;
    }
    if (!state->thread_started) {
        custom_slot_state_retain(state);
        if (pthread_create(&state->waiter_thread, NULL, custom_slot_waiter_main, state) == 0) {
            state->thread_started = true;
        } else {
            custom_slot_state_release(state);
            pthread_mutex_unlock(&state->mu);
            free(node);
            (void)temporal_core_complete_async_cancel_reserve(completion_ctx);
            return;
        }
    }
    if (state->pending_tail == NULL) {
        state->pending_head = node;
        state->pending_tail = node;
    } else {
        state->pending_tail->next = node;
        state->pending_tail = node;
    }
    pthread_cond_broadcast(&state->cv);
    pthread_mutex_unlock(&state->mu);
}

static void custom_slot_cancel_reserve_cb(
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
    void *user_data
) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state == NULL || completion_ctx == NULL) {
        return;
    }

    PendingSlotReserve *victim = NULL;
    pthread_mutex_lock(&state->mu);
    PendingSlotReserve *cur = state->pending_head;
    while (cur != NULL) {
        if (cur->completion_ctx == completion_ctx) {
            unlink_pending_node_locked(state, cur);
            victim = cur;
            break;
        }
        cur = cur->next;
    }
    pthread_mutex_unlock(&state->mu);

    if (victim != NULL) {
        (void)temporal_core_complete_async_cancel_reserve(victim->completion_ctx);
        free(victim);
    }
}

static uintptr_t custom_slot_try_reserve_cb(
    const struct TemporalCoreSlotReserveCtx *ctx,
    void *user_data
) {
    (void)ctx;
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state == NULL) {
        return 0;
    }
    pthread_mutex_lock(&state->mu);
    uintptr_t permit = alloc_non_zero_permit_locked(state);
    pthread_mutex_unlock(&state->mu);
    return permit;
}

static void custom_slot_mark_used_cb(
    const struct TemporalCoreSlotMarkUsedCtx *ctx,
    void *user_data
) {
    (void)ctx;
    (void)user_data;
}

static void custom_slot_release_cb(
    const struct TemporalCoreSlotReleaseCtx *ctx,
    void *user_data
) {
    (void)ctx;
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state == NULL) {
        return;
    }
    pthread_mutex_lock(&state->mu);
    rollback_permit_locked(state);
    pthread_mutex_unlock(&state->mu);
}

static bool custom_slot_available_slots_cb(uintptr_t *available_slots, void *user_data) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state == NULL || !state->report_available_slots) {
        return false;
    }
    pthread_mutex_lock(&state->mu);
    uint64_t avail = (state->max_slots > state->active_slots)
        ? (state->max_slots - state->active_slots)
        : 0;
    pthread_mutex_unlock(&state->mu);
    if (available_slots != NULL) {
        *available_slots = (uintptr_t)avail;
    }
    return true;
}

/*
 * Safe no-op free callback: TemporalBloodWorker owns and releases
 * TemporalBloodCustomSlotState after temporal_core_worker_free() completes
 * (pinned sdk-rust 604a6201 does not invoke callbacks.free).
 */
static void custom_slot_free_noop(const struct TemporalCoreCustomSlotSupplierCallbacks *cb) {
    (void)cb;
}

static void bound_slot_reserve_cb(
    const struct TemporalCoreSlotReserveCtx *ctx,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
    void *user_data
) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state != NULL && state->route != NULL) {
        temporal_blood_slot_events_reserve(state->route, ctx, completion_ctx);
    }
}

static void bound_slot_cancel_reserve_cb(
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
    void *user_data
) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state != NULL && state->route != NULL) {
        temporal_blood_slot_events_cancel_reserve(state->route, completion_ctx);
    }
}

static uintptr_t bound_slot_try_reserve_cb(
    const struct TemporalCoreSlotReserveCtx *ctx,
    void *user_data
) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state == NULL || state->route == NULL) {
        return 0;
    }
    return temporal_blood_slot_events_try_reserve(state->route, ctx);
}

static void bound_slot_mark_used_cb(
    const struct TemporalCoreSlotMarkUsedCtx *ctx,
    void *user_data
) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state != NULL && state->route != NULL) {
        temporal_blood_slot_events_mark_used(state->route, ctx);
    }
}

static void bound_slot_release_cb(
    const struct TemporalCoreSlotReleaseCtx *ctx,
    void *user_data
) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state != NULL && state->route != NULL) {
        temporal_blood_slot_events_release(state->route, ctx);
    }
}

static bool bound_slot_available_slots_cb(uintptr_t *available_slots, void *user_data) {
    TemporalBloodCustomSlotState *state = (TemporalBloodCustomSlotState *)user_data;
    if (state == NULL || state->route == NULL) {
        return false;
    }
    return temporal_blood_slot_events_available_slots(state->route, available_slots);
}

static TemporalBloodCustomSlotState *custom_slot_state_new(
    const TemporalBloodSlotSupplierScalars *spec,
    TemporalBloodSlotRoute *route
) {
    TemporalBloodCustomSlotState *state =
        (TemporalBloodCustomSlotState *)calloc(1, sizeof(TemporalBloodCustomSlotState));
    if (state == NULL) {
        return NULL;
    }
    if (pthread_mutex_init(&state->mu, NULL) != 0) {
        free(state);
        return NULL;
    }
    if (pthread_cond_init(&state->cv, NULL) != 0) {
        pthread_mutex_destroy(&state->mu);
        free(state);
        return NULL;
    }
    atomic_init(&state->refs, 1);
    state->route = route;
    state->max_slots = (route != NULL)
        ? spec->custom_max_slots
        : ((spec->custom_max_slots > 0) ? spec->custom_max_slots : 100);
    state->reserve_delay_ms = spec->custom_reserve_delay_ms;
    state->report_available_slots = (spec->custom_report_available_slots != 0);
    state->active_slots = 0;
    state->next_permit_id = 1;
    if (route != NULL) {
        state->callbacks.reserve = bound_slot_reserve_cb;
        state->callbacks.cancel_reserve = bound_slot_cancel_reserve_cb;
        state->callbacks.try_reserve = bound_slot_try_reserve_cb;
        state->callbacks.mark_used = bound_slot_mark_used_cb;
        state->callbacks.release = bound_slot_release_cb;
        state->callbacks.available_slots = state->report_available_slots
            ? bound_slot_available_slots_cb
            : NULL;
    } else {
        state->callbacks.reserve = custom_slot_reserve_cb;
        state->callbacks.cancel_reserve = custom_slot_cancel_reserve_cb;
        state->callbacks.try_reserve = custom_slot_try_reserve_cb;
        state->callbacks.mark_used = custom_slot_mark_used_cb;
        state->callbacks.release = custom_slot_release_cb;
        state->callbacks.available_slots = state->report_available_slots
            ? custom_slot_available_slots_cb
            : NULL;
    }
    state->callbacks.free = custom_slot_free_noop;
    state->callbacks.user_data = state;
    return state;
}

static TemporalCoreSlotSupplier fixed_slot_supplier(uint64_t slots) {
    TemporalCoreSlotSupplier ss;
    memset(&ss, 0, sizeof(ss));
    ss.tag = TemporalCoreSlotSupplier_FixedSize;
    ss.fixed_size.num_slots = (uintptr_t)(slots > 0 ? slots : 100);
    return ss;
}

static bool read_optional_supplier_names(
    BlobReader *reader,
    TemporalCoreByteArrayRef out_names[4]
) {
    for (size_t i = 0; i < 4; i++) {
        out_names[i] = empty_byte_ref();
    }
    if (reader->pos == reader->len) {
        return true;
    }
    for (size_t i = 0; i < 4; i++) {
        if (!read_slice(reader, &out_names[i])) {
            return false;
        }
    }
    return true;
}

static bool build_slot_supplier(
    const TemporalBloodSlotSupplierScalars *spec,
    uint8_t slot_kind,
    TemporalCoreByteArrayRef supplier_name,
    TemporalBloodSlotEventQueue **worker_slot_queue,
    uint64_t fallback_fixed_slots,
    TemporalBloodCustomSlotState **out_custom_state,
    TemporalCoreSlotSupplier *out_supplier
) {
    *out_custom_state = NULL;
    memset(out_supplier, 0, sizeof(*out_supplier));
    if (spec->kind == 1) {
        out_supplier->tag = TemporalCoreSlotSupplier_ResourceBased;
        out_supplier->resource_based.minimum_slots =
            (uintptr_t)(spec->min_slots > 0 ? spec->min_slots : 1);
        out_supplier->resource_based.maximum_slots =
            (uintptr_t)(spec->max_slots > 0 ? spec->max_slots : 500);
        out_supplier->resource_based.ramp_throttle_ms = spec->ramp_throttle_ms;
        out_supplier->resource_based.tuner_options.target_memory_usage =
            spec->target_memory_usage;
        out_supplier->resource_based.tuner_options.target_cpu_usage =
            spec->target_cpu_usage;
        return true;
    }
    if (spec->kind == 2) {
        TemporalBloodSlotRoute *route = NULL;
        if (spec->custom_use_handler != 0) {
            if (*worker_slot_queue == NULL) {
                TemporalBloodSlotEventOps ops;
                memset(&ops, 0, sizeof(ops));
                ops.complete_reserve = temporal_core_complete_async_reserve;
                ops.complete_cancel_reserve = temporal_core_complete_async_cancel_reserve;
                ops.deliver_poll = slot_deliver_poll_cb;
                *worker_slot_queue = temporal_blood_slot_queue_new(&ops);
                if (*worker_slot_queue == NULL) {
                    return false;
                }
            }
            route = temporal_blood_slot_route_new(
                *worker_slot_queue,
                slot_kind,
                supplier_name.data,
                supplier_name.size,
                spec->custom_report_available_slots != 0
            );
            if (route == NULL) {
                return false;
            }
        }
        TemporalBloodCustomSlotState *state = custom_slot_state_new(spec, route);
        if (state == NULL) {
            temporal_blood_slot_route_free(route);
            return false;
        }
        *out_custom_state = state;
        out_supplier->tag = TemporalCoreSlotSupplier_Custom;
        out_supplier->custom._0 = &state->callbacks;
        return true;
    }
    uint64_t slots = spec->fixed_slots > 0 ? spec->fixed_slots : fallback_fixed_slots;
    *out_supplier = fixed_slot_supplier(slots);
    return true;
}

static void cleanup_custom_slots(TemporalBloodCustomSlotState *custom_slots[4]) {
    for (size_t i = 0; i < 4; i++) {
        if (custom_slots[i] != NULL) {
            custom_slot_state_shutdown_and_release(custom_slots[i]);
            custom_slots[i] = NULL;
        }
    }
}

static TemporalCorePollerBehavior build_poller_behavior(
    uint8_t is_autoscaling,
    uint64_t min_pollers,
    uint64_t max_pollers,
    uint64_t initial_pollers,
    TemporalCorePollerBehaviorSimpleMaximum *simple_storage,
    TemporalCorePollerBehaviorAutoscaling *auto_storage
) {
    TemporalCorePollerBehavior out;
    memset(&out, 0, sizeof(out));
    if (is_autoscaling != 0) {
        auto_storage->minimum = (uintptr_t)(min_pollers > 0 ? min_pollers : 1);
        auto_storage->maximum = (uintptr_t)(max_pollers > 0 ? max_pollers : 100);
        auto_storage->initial = (uintptr_t)(initial_pollers > 0 ? initial_pollers : 5);
        out.autoscaling = auto_storage;
    } else {
        simple_storage->simple_maximum = (uintptr_t)(max_pollers > 0 ? max_pollers : 5);
        out.simple_maximum = simple_storage;
    }
    return out;
}

void temporal_blood_worker_new(
    uint64_t client_handle,
    const TemporalBloodWorkerScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
) {
    TemporalBloodCustomSlotState *custom_slots[4] = {NULL, NULL, NULL, NULL};
    TemporalBloodSlotEventQueue *slot_queue = NULL;
    TemporalBloodClient *client = (TemporalBloodClient *)(uintptr_t)client_handle;
    if (client == NULL || client->raw == NULL || scalars == NULL) {
        deliver_handle_error_str(box_id, "invalid client or worker options");
        return;
    }

    BlobReader reader = {blobs_ptr, (blobs_ptr != NULL) ? blobs_len : 0, 0};
    TemporalCoreByteArrayRef namespace_ref;
    TemporalCoreByteArrayRef task_queue_ref;
    TemporalCoreByteArrayRef build_id_ref;
    TemporalCoreByteArrayRef identity_override_ref;
    TemporalCoreByteArrayRef deployment_name_ref;
    TemporalCoreByteArrayRef deployment_build_id_ref;
    TemporalCoreByteArrayRefArray nd_fail_types;
    TemporalCoreByteArrayRef *nd_fail_types_alloc = NULL;
    TemporalCorePluginInfoArray plugins;
    TemporalCorePluginInfo *plugins_alloc = NULL;
    TemporalCoreByteArrayRefArray storage_drivers;
    TemporalCoreByteArrayRef *storage_drivers_alloc = NULL;
    TemporalCoreByteArrayRef supplier_names[4];

    if (!read_slice(&reader, &namespace_ref)
        || !read_slice(&reader, &task_queue_ref)
        || !read_slice(&reader, &build_id_ref)
        || !read_slice(&reader, &identity_override_ref)
        || !read_slice(&reader, &deployment_name_ref)
        || !read_slice(&reader, &deployment_build_id_ref)
        || !decode_metadata_refs(&reader, &nd_fail_types, &nd_fail_types_alloc)
        || !decode_plugin_infos(&reader, &plugins, &plugins_alloc)
        || !decode_metadata_refs(&reader, &storage_drivers, &storage_drivers_alloc)
        || !read_optional_supplier_names(&reader, supplier_names)) {
        free(storage_drivers_alloc);
        free(plugins_alloc);
        free(nd_fail_types_alloc);
        deliver_handle_error_str(box_id, "malformed worker options buffer");
        return;
    }

    TemporalCorePollerBehaviorSimpleMaximum wf_simple = {0};
    TemporalCorePollerBehaviorAutoscaling wf_auto = {0};
    TemporalCorePollerBehaviorSimpleMaximum act_simple = {0};
    TemporalCorePollerBehaviorAutoscaling act_auto = {0};
    TemporalCorePollerBehaviorSimpleMaximum nexus_simple = {0};
    TemporalCorePollerBehaviorAutoscaling nexus_auto = {0};

    TemporalCoreWorkerOptions opts;
    memset(&opts, 0, sizeof(opts));
    opts.namespace_ = namespace_ref;
    opts.task_queue = task_queue_ref;
    if (scalars->has_deployment_options != 0) {
        opts.versioning_strategy.tag = TemporalCoreWorkerVersioningStrategy_DeploymentBased;
        opts.versioning_strategy.deployment_based.version.deployment_name = deployment_name_ref;
        opts.versioning_strategy.deployment_based.version.build_id = deployment_build_id_ref;
        opts.versioning_strategy.deployment_based.use_worker_versioning =
            (scalars->use_worker_versioning != 0);
        opts.versioning_strategy.deployment_based.default_versioning_behavior =
            scalars->default_versioning_behavior;
    } else {
        opts.versioning_strategy.tag = TemporalCoreWorkerVersioningStrategy_None;
        opts.versioning_strategy.none.build_id = build_id_ref;
    }
    opts.identity_override = identity_override_ref;
    opts.max_cached_workflows = (uint32_t)scalars->max_cached_workflows;

    if (!build_slot_supplier(
            &scalars->workflow_slot,
            TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW,
            supplier_names[0],
            &slot_queue,
            scalars->max_outstanding_workflow_tasks,
            &custom_slots[0],
            &opts.tuner.workflow_slot_supplier
        )
        || !build_slot_supplier(
            &scalars->activity_slot,
            TEMPORAL_BLOOD_SLOT_KIND_ACTIVITY,
            supplier_names[1],
            &slot_queue,
            scalars->max_outstanding_activities,
            &custom_slots[1],
            &opts.tuner.activity_slot_supplier
        )
        || !build_slot_supplier(
            &scalars->local_activity_slot,
            TEMPORAL_BLOOD_SLOT_KIND_LOCAL_ACTIVITY,
            supplier_names[2],
            &slot_queue,
            scalars->max_outstanding_local_activities,
            &custom_slots[2],
            &opts.tuner.local_activity_slot_supplier
        )
        || !build_slot_supplier(
            &scalars->nexus_slot,
            TEMPORAL_BLOOD_SLOT_KIND_NEXUS,
            supplier_names[3],
            &slot_queue,
            100,
            &custom_slots[3],
            &opts.tuner.nexus_task_slot_supplier
        )) {
        free(storage_drivers_alloc);
        free(plugins_alloc);
        free(nd_fail_types_alloc);
        temporal_blood_slot_queue_shutdown(slot_queue);
        cleanup_custom_slots(custom_slots);
        temporal_blood_slot_queue_release(slot_queue);
        deliver_handle_error_str(box_id, "out of memory allocating custom slot supplier");
        return;
    }

    opts.task_types.enable_workflows = (scalars->enable_workflows != 0);
    opts.task_types.enable_local_activities = (scalars->enable_local_activities != 0);
    opts.task_types.enable_remote_activities = (scalars->enable_remote_activities != 0);
    opts.task_types.enable_nexus = (scalars->enable_nexus != 0);
    opts.sticky_queue_schedule_to_start_timeout_millis =
        scalars->sticky_queue_schedule_to_start_timeout_ms;
    opts.max_heartbeat_throttle_interval_millis =
        scalars->max_heartbeat_throttle_interval_ms > 0
            ? scalars->max_heartbeat_throttle_interval_ms
            : 60000;
    opts.default_heartbeat_throttle_interval_millis =
        scalars->default_heartbeat_throttle_interval_ms > 0
            ? scalars->default_heartbeat_throttle_interval_ms
            : 30000;
    opts.max_activities_per_second = scalars->max_activities_per_second;
    opts.max_task_queue_activities_per_second = scalars->max_task_queue_activities_per_second;
    opts.graceful_shutdown_period_millis = scalars->graceful_shutdown_period_ms;
    opts.workflow_task_poller_behavior = build_poller_behavior(
        scalars->wf_poller_is_autoscaling,
        scalars->wf_poller_min,
        scalars->wf_poller_max,
        scalars->wf_poller_initial,
        &wf_simple,
        &wf_auto
    );
    opts.nonsticky_to_sticky_poll_ratio =
        scalars->nonsticky_to_sticky_poll_ratio > 0.0
            ? (float)scalars->nonsticky_to_sticky_poll_ratio
            : 0.2f;
    opts.activity_task_poller_behavior = build_poller_behavior(
        scalars->act_poller_is_autoscaling,
        scalars->act_poller_min,
        scalars->act_poller_max,
        scalars->act_poller_initial,
        &act_simple,
        &act_auto
    );
    opts.nexus_task_poller_behavior = build_poller_behavior(
        scalars->nexus_poller_is_autoscaling,
        scalars->nexus_poller_min,
        scalars->nexus_poller_max,
        scalars->nexus_poller_initial,
        &nexus_simple,
        &nexus_auto
    );
    opts.nondeterminism_as_workflow_fail = (scalars->nondeterminism_as_workflow_fail != 0);
    opts.nondeterminism_as_workflow_fail_for_types = nd_fail_types;
    opts.plugins = plugins;
    opts.storage_drivers = storage_drivers;
    opts.disable_payload_error_limit = (scalars->disable_payload_error_limit != 0);
    opts.max_eager_activity_reservations_per_workflow_task =
        scalars->max_eager_activity_reservations_per_workflow_task;

    TemporalCoreWorkerOrFail res = temporal_core_worker_new(client->raw, &opts);
    free(storage_drivers_alloc);
    free(plugins_alloc);
    free(nd_fail_types_alloc);
    if (res.fail != NULL) {
        (void)temporal_blood_on_handle_result(
            box_id, 0, 0, res.fail->data, (uint64_t)res.fail->size
        );
        temporal_core_byte_array_free(client->rt->raw, res.fail);
        if (res.worker != NULL) {
            temporal_core_worker_free(res.worker);
        }
        temporal_blood_slot_queue_shutdown(slot_queue);
        cleanup_custom_slots(custom_slots);
        temporal_blood_slot_queue_release(slot_queue);
        return;
    }

    if (res.worker == NULL) {
        temporal_blood_slot_queue_shutdown(slot_queue);
        cleanup_custom_slots(custom_slots);
        temporal_blood_slot_queue_release(slot_queue);
        deliver_handle_error_str(box_id, "temporal_core_worker_new returned null worker");
        return;
    }

    TemporalBloodWorker *worker = (TemporalBloodWorker *)calloc(1, sizeof(TemporalBloodWorker));
    if (worker == NULL) {
        temporal_core_worker_free(res.worker);
        temporal_blood_slot_queue_shutdown(slot_queue);
        cleanup_custom_slots(custom_slots);
        temporal_blood_slot_queue_release(slot_queue);
        deliver_handle_error_str(box_id, "out of memory allocating worker wrapper");
        return;
    }
    if (pthread_mutex_init(&worker->op_mu, NULL) != 0) {
        free(worker);
        temporal_core_worker_free(res.worker);
        temporal_blood_slot_queue_shutdown(slot_queue);
        cleanup_custom_slots(custom_slots);
        temporal_blood_slot_queue_release(slot_queue);
        deliver_handle_error_str(box_id, "failed to initialize worker op mutex");
        return;
    }
    atomic_init(&worker->refs, 1);
    rt_retain(client->rt);
    worker->rt = client->rt;
    worker->raw = res.worker;
    worker->slot_queue = slot_queue;
    for (size_t i = 0; i < 4; i++) {
        worker->custom_slots[i] = custom_slots[i];
    }

    uint8_t delivered = temporal_blood_on_handle_result(
        box_id, 1, (uint64_t)(uintptr_t)worker, NULL, 0
    );
    if (delivered == 0) {
        worker_release(worker, false);
    }
}

void temporal_blood_worker_release(uint64_t worker_handle) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    worker_release(worker, false);
}

struct WorkerOpCtx {
    TemporalBloodWorker *worker;
    uint64_t box_id;
    uint8_t *payload_buf;
    bool counts_as_active_op;
    bool is_finalize;
};

static void on_worker_void(void *user_data, const struct TemporalCoreByteArray *fail);

static bool worker_begin_op(TemporalBloodWorker *worker) {
    pthread_mutex_lock(&worker->op_mu);
    if (worker->finalize_requested) {
        pthread_mutex_unlock(&worker->op_mu);
        return false;
    }
    worker->active_ops += 1;
    pthread_mutex_unlock(&worker->op_mu);
    return true;
}

static void worker_end_op(TemporalBloodWorker *worker) {
    WorkerOpCtx *finalize_ctx = NULL;
    pthread_mutex_lock(&worker->op_mu);
    if (worker->active_ops > 0) {
        worker->active_ops -= 1;
    }
    if (worker->finalize_requested
        && worker->active_ops == 0
        && worker->pending_finalize_ctx != NULL) {
        finalize_ctx = worker->pending_finalize_ctx;
        worker->pending_finalize_ctx = NULL;
    }
    pthread_mutex_unlock(&worker->op_mu);

    if (finalize_ctx != NULL) {
        temporal_core_worker_finalize_shutdown(worker->raw, finalize_ctx, on_worker_void);
    }
}

static void worker_op_ctx_free(WorkerOpCtx *ctx, bool from_callback) {
    if (ctx == NULL) {
        return;
    }
    TemporalBloodWorker *worker = ctx->worker;
    bool counts = ctx->counts_as_active_op;
    free(ctx->payload_buf);
    free(ctx);
    if (counts) {
        worker_end_op(worker);
    }
    worker_release(worker, from_callback);
}

static void on_worker_void(void *user_data, const struct TemporalCoreByteArray *fail) {
    WorkerOpCtx *ctx = (WorkerOpCtx *)user_data;
    struct TemporalCoreRuntime *raw_rt = ctx->worker->rt->raw;
    uint64_t box_id = ctx->box_id;

    if (ctx->is_finalize) {
        temporal_blood_slot_queue_shutdown(ctx->worker->slot_queue);
    }

    if (fail != NULL) {
        (void)temporal_blood_on_void_result(
            box_id, 0, fail->data, (uint64_t)fail->size
        );
        temporal_core_byte_array_free(raw_rt, fail);
    } else {
        (void)temporal_blood_on_void_result(box_id, 1, NULL, 0);
    }

    worker_op_ctx_free(ctx, true);
}

static void on_worker_poll(
    void *user_data,
    const struct TemporalCoreByteArray *success,
    const struct TemporalCoreByteArray *fail
) {
    WorkerOpCtx *ctx = (WorkerOpCtx *)user_data;
    struct TemporalCoreRuntime *raw_rt = ctx->worker->rt->raw;
    uint64_t box_id = ctx->box_id;

    if (fail != NULL) {
        (void)temporal_blood_on_poll_result(
            box_id, 0, fail->data, (uint64_t)fail->size
        );
        temporal_core_byte_array_free(raw_rt, fail);
        if (success != NULL) {
            temporal_core_byte_array_free(raw_rt, success);
        }
    } else if (success != NULL) {
        (void)temporal_blood_on_poll_result(
            box_id, 1, success->data, (uint64_t)success->size
        );
        temporal_core_byte_array_free(raw_rt, success);
    } else {
        /* Both success and fail NULL signals clean poll shutdown. */
        (void)temporal_blood_on_poll_result(box_id, 2, NULL, 0);
    }

    worker_op_ctx_free(ctx, true);
}

static WorkerOpCtx *alloc_worker_ctx(
    TemporalBloodWorker *worker,
    uint64_t box_id,
    bool counts_as_active_op,
    bool *rejected_finalizing
) {
    if (rejected_finalizing != NULL) {
        *rejected_finalizing = false;
    }
    if (counts_as_active_op && !worker_begin_op(worker)) {
        if (rejected_finalizing != NULL) {
            *rejected_finalizing = true;
        }
        return NULL;
    }
    WorkerOpCtx *ctx = (WorkerOpCtx *)calloc(1, sizeof(WorkerOpCtx));
    if (ctx == NULL) {
        if (counts_as_active_op) {
            worker_end_op(worker);
        }
        return NULL;
    }
    worker_retain(worker);
    ctx->worker = worker;
    ctx->box_id = box_id;
    ctx->counts_as_active_op = counts_as_active_op;
    return ctx;
}

static WorkerOpCtx *alloc_worker_ctx_with_payload(
    TemporalBloodWorker *worker,
    const uint8_t *payload_ptr,
    size_t payload_len,
    uint64_t box_id,
    bool *rejected_finalizing
) {
    WorkerOpCtx *ctx = alloc_worker_ctx(worker, box_id, true, rejected_finalizing);
    if (ctx == NULL) {
        return NULL;
    }
    if (payload_ptr != NULL && payload_len > 0) {
        ctx->payload_buf = (uint8_t *)malloc(payload_len);
        if (ctx->payload_buf == NULL) {
            worker_op_ctx_free(ctx, false);
            return NULL;
        }
        memcpy(ctx->payload_buf, payload_ptr, payload_len);
    }
    return ctx;
}

void temporal_blood_worker_validate(uint64_t worker_handle, uint64_t box_id) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_error_str(box_id, "invalid worker handle");
        return;
    }
    bool finalizing = false;
    WorkerOpCtx *ctx = alloc_worker_ctx(worker, box_id, true, &finalizing);
    if (ctx == NULL) {
        deliver_error_str(
            box_id,
            finalizing ? "worker is finalizing shutdown"
                       : "out of memory allocating worker validate context"
        );
        return;
    }
    temporal_core_worker_validate(worker->raw, ctx, on_worker_void);
}

void temporal_blood_worker_poll_workflow_activation(uint64_t worker_handle, uint64_t box_id) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_poll_error_str(box_id, "invalid worker handle");
        return;
    }
    bool finalizing = false;
    WorkerOpCtx *ctx = alloc_worker_ctx(worker, box_id, true, &finalizing);
    if (ctx == NULL) {
        deliver_poll_error_str(
            box_id,
            finalizing ? "worker is finalizing shutdown"
                       : "out of memory allocating poll context"
        );
        return;
    }
    temporal_core_worker_poll_workflow_activation(worker->raw, ctx, on_worker_poll);
}

void temporal_blood_worker_complete_workflow_activation(
    uint64_t worker_handle,
    const uint8_t *completion_ptr,
    size_t completion_len,
    uint64_t box_id
) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_error_str(box_id, "invalid worker handle");
        return;
    }
    bool finalizing = false;
    WorkerOpCtx *ctx = alloc_worker_ctx_with_payload(
        worker, completion_ptr, completion_len, box_id, &finalizing
    );
    if (ctx == NULL) {
        deliver_error_str(
            box_id,
            finalizing ? "worker is finalizing shutdown"
                       : "out of memory allocating workflow completion context"
        );
        return;
    }
    temporal_core_worker_complete_workflow_activation(
        worker->raw, make_byte_ref(ctx->payload_buf, completion_len), ctx, on_worker_void
    );
}

void temporal_blood_worker_poll_activity_task(uint64_t worker_handle, uint64_t box_id) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_poll_error_str(box_id, "invalid worker handle");
        return;
    }
    bool finalizing = false;
    WorkerOpCtx *ctx = alloc_worker_ctx(worker, box_id, true, &finalizing);
    if (ctx == NULL) {
        deliver_poll_error_str(
            box_id,
            finalizing ? "worker is finalizing shutdown"
                       : "out of memory allocating poll context"
        );
        return;
    }
    temporal_core_worker_poll_activity_task(worker->raw, ctx, on_worker_poll);
}

void temporal_blood_worker_complete_activity_task(
    uint64_t worker_handle,
    const uint8_t *completion_ptr,
    size_t completion_len,
    uint64_t box_id
) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_error_str(box_id, "invalid worker handle");
        return;
    }
    bool finalizing = false;
    WorkerOpCtx *ctx = alloc_worker_ctx_with_payload(
        worker, completion_ptr, completion_len, box_id, &finalizing
    );
    if (ctx == NULL) {
        deliver_error_str(
            box_id,
            finalizing ? "worker is finalizing shutdown"
                       : "out of memory allocating activity completion context"
        );
        return;
    }
    temporal_core_worker_complete_activity_task(
        worker->raw, make_byte_ref(ctx->payload_buf, completion_len), ctx, on_worker_void
    );
}

void temporal_blood_worker_record_activity_heartbeat(
    uint64_t worker_handle,
    const uint8_t *heartbeat_ptr,
    size_t heartbeat_len,
    uint64_t box_id
) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_error_str(box_id, "invalid worker handle");
        return;
    }
    if (!worker_begin_op(worker)) {
        deliver_error_str(box_id, "worker is finalizing shutdown");
        return;
    }
    const struct TemporalCoreByteArray *fail = temporal_core_worker_record_activity_heartbeat(
        worker->raw, make_byte_ref(heartbeat_ptr, heartbeat_len)
    );
    if (fail != NULL) {
        (void)temporal_blood_on_void_result(box_id, 0, fail->data, (uint64_t)fail->size);
        temporal_core_byte_array_free(worker->rt->raw, fail);
    } else {
        (void)temporal_blood_on_void_result(box_id, 1, NULL, 0);
    }
    worker_end_op(worker);
}

void temporal_blood_worker_request_workflow_eviction(
    uint64_t worker_handle,
    const uint8_t *run_id_ptr,
    size_t run_id_len
) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker != NULL && worker->raw != NULL) {
        if (!worker_begin_op(worker)) {
            return;
        }
        temporal_core_worker_request_workflow_eviction(
            worker->raw, make_byte_ref(run_id_ptr, run_id_len)
        );
        worker_end_op(worker);
    }
}

void temporal_blood_worker_poll_nexus_task(uint64_t worker_handle, uint64_t box_id) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_poll_error_str(box_id, "invalid worker handle");
        return;
    }
    bool finalizing = false;
    WorkerOpCtx *ctx = alloc_worker_ctx(worker, box_id, true, &finalizing);
    if (ctx == NULL) {
        deliver_poll_error_str(
            box_id,
            finalizing ? "worker is finalizing shutdown"
                       : "out of memory allocating nexus poll context"
        );
        return;
    }
    temporal_core_worker_poll_nexus_task(worker->raw, ctx, on_worker_poll);
}

void temporal_blood_worker_complete_nexus_task(
    uint64_t worker_handle,
    const uint8_t *completion_ptr,
    size_t completion_len,
    uint64_t box_id
) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_error_str(box_id, "invalid worker handle");
        return;
    }
    bool finalizing = false;
    WorkerOpCtx *ctx = alloc_worker_ctx_with_payload(
        worker, completion_ptr, completion_len, box_id, &finalizing
    );
    if (ctx == NULL) {
        deliver_error_str(
            box_id,
            finalizing ? "worker is finalizing shutdown"
                       : "out of memory allocating nexus completion context"
        );
        return;
    }
    temporal_core_worker_complete_nexus_task(
        worker->raw, make_byte_ref(ctx->payload_buf, completion_len), ctx, on_worker_void
    );
}

void temporal_blood_worker_initiate_shutdown(uint64_t worker_handle) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker != NULL && worker->raw != NULL) {
        if (!worker_begin_op(worker)) {
            return;
        }
        temporal_core_worker_initiate_shutdown(worker->raw);
        worker_end_op(worker);
    }
}

void temporal_blood_worker_finalize_shutdown(uint64_t worker_handle, uint64_t box_id) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_error_str(box_id, "invalid worker handle");
        return;
    }
    WorkerOpCtx *ctx = alloc_worker_ctx(worker, box_id, false, NULL);
    if (ctx == NULL) {
        deliver_error_str(box_id, "out of memory allocating finalize shutdown context");
        return;
    }
    ctx->is_finalize = true;

    bool dispatch_now = false;
    bool already_finalizing = false;
    pthread_mutex_lock(&worker->op_mu);
    if (worker->finalize_requested) {
        already_finalizing = true;
    } else {
        worker->finalize_requested = true;
        if (worker->active_ops == 0) {
            dispatch_now = true;
        } else {
            /*
             * Keep one temporary active_op while nudging initiate_shutdown so
             * finalize cannot race with initiate_shutdown, and any abandoned
             * native poll drains promptly before finalize runs.
             */
            worker->active_ops += 1;
            worker->pending_finalize_ctx = ctx;
        }
    }
    pthread_mutex_unlock(&worker->op_mu);

    if (already_finalizing) {
        worker_op_ctx_free(ctx, false);
        deliver_error_str(box_id, "worker finalize shutdown already requested");
        return;
    }
    if (dispatch_now) {
        temporal_core_worker_finalize_shutdown(worker->raw, ctx, on_worker_void);
    } else {
        temporal_core_worker_initiate_shutdown(worker->raw);
        worker_end_op(worker);
    }
}

void temporal_blood_worker_replace_client(
    uint64_t worker_handle,
    uint64_t new_client_handle,
    uint64_t box_id
) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    TemporalBloodClient *client = (TemporalBloodClient *)(uintptr_t)new_client_handle;
    if (worker == NULL || worker->raw == NULL || client == NULL || client->raw == NULL) {
        deliver_error_str(box_id, "invalid worker or client handle");
        return;
    }
    if (!worker_begin_op(worker)) {
        deliver_error_str(box_id, "worker is finalizing shutdown");
        return;
    }
    const struct TemporalCoreByteArray *fail =
        temporal_core_worker_replace_client(worker->raw, client->raw);
    if (fail != NULL) {
        (void)temporal_blood_on_void_result(box_id, 0, fail->data, (uint64_t)fail->size);
        temporal_core_byte_array_free(worker->rt->raw, fail);
    } else {
        (void)temporal_blood_on_void_result(box_id, 1, NULL, 0);
    }
    worker_end_op(worker);
}

void temporal_blood_slot_next(uint64_t worker_handle, uint64_t box_id) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        deliver_poll_error_str(box_id, "invalid worker handle");
        return;
    }
    TemporalBloodSlotEventQueue *queue = worker->slot_queue;
    if (queue == NULL) {
        deliver_poll_error_str(box_id, "worker has no bound custom slot suppliers");
        return;
    }
    /* Never hold worker->active_ops while waiting for slot events. */
    temporal_blood_slot_queue_retain(queue);
    temporal_blood_slot_events_next(queue, box_id);
    temporal_blood_slot_queue_release(queue);
}

uint8_t temporal_blood_slot_reply(
    uint64_t worker_handle,
    uint64_t request_id,
    uint64_t permit_id
) {
    TemporalBloodWorker *worker = (TemporalBloodWorker *)(uintptr_t)worker_handle;
    if (worker == NULL || worker->raw == NULL) {
        return TEMPORAL_BLOOD_SLOT_REPLY_INVALID;
    }
    TemporalBloodSlotEventQueue *queue = worker->slot_queue;
    if (queue == NULL) {
        return TEMPORAL_BLOOD_SLOT_REPLY_INVALID;
    }
    temporal_blood_slot_queue_retain(queue);
    uint8_t status = temporal_blood_slot_events_reply(queue, request_id, permit_id);
    temporal_blood_slot_queue_release(queue);
    return status;
}

/* --------------------------------------------------------------------------
 * EphemeralServer exports
 * -------------------------------------------------------------------------- */

/*
 * Per sdk-core-c-bridge.h ("Options and user data must live through callback"),
 * ServerStartCtx owns a heap copy of the packed option blobs alongside the
 * TemporalCoreTestServerOptions and TemporalCoreDevServerOptions structs until
 * on_ephemeral_server_start fires.
 */
typedef struct ServerStartCtx {
    TemporalBloodRuntime *rt;
    uint64_t box_id;
    uint8_t *blobs_buf;
    TemporalCoreTestServerOptions test_opts;
    TemporalCoreDevServerOptions dev_opts;
} ServerStartCtx;

static void on_ephemeral_server_start(
    void *user_data,
    struct TemporalCoreEphemeralServer *success,
    const struct TemporalCoreByteArray *success_target,
    const struct TemporalCoreByteArray *fail
) {
    ServerStartCtx *ctx = (ServerStartCtx *)user_data;
    TemporalBloodRuntime *rt = ctx->rt;
    uint64_t box_id = ctx->box_id;
    free(ctx->blobs_buf);
    free(ctx);

    if (fail != NULL) {
        (void)temporal_blood_on_handle_result(
            box_id, 0, 0, fail->data, (uint64_t)fail->size
        );
        temporal_core_byte_array_free(rt->raw, fail);
        if (success_target != NULL) {
            temporal_core_byte_array_free(rt->raw, success_target);
        }
        if (success != NULL) {
            temporal_core_ephemeral_server_free(success);
        }
        rt_release(rt, true);
        return;
    }

    if (success == NULL) {
        if (success_target != NULL) {
            temporal_core_byte_array_free(rt->raw, success_target);
        }
        deliver_handle_error_str(box_id, "ephemeral server start returned null server without error");
        rt_release(rt, true);
        return;
    }

    TemporalBloodServer *server = (TemporalBloodServer *)calloc(1, sizeof(TemporalBloodServer));
    if (server == NULL) {
        if (success_target != NULL) {
            temporal_core_byte_array_free(rt->raw, success_target);
        }
        temporal_core_ephemeral_server_free(success);
        deliver_handle_error_str(box_id, "out of memory allocating ephemeral server wrapper");
        rt_release(rt, true);
        return;
    }
    atomic_init(&server->refs, 1);
    /*
     * Give the server wrapper its own retained runtime ref; keep the callback's
     * ref alive until success_target cleanup and optional abandonment complete.
     */
    rt_retain(rt);
    server->rt = rt;
    server->raw = success;

    const uint8_t *target_ptr = (success_target != NULL) ? success_target->data : NULL;
    uint64_t target_len = (success_target != NULL) ? (uint64_t)success_target->size : 0;
    uint8_t delivered = temporal_blood_on_handle_result(
        box_id, 1, (uint64_t)(uintptr_t)server, target_ptr, target_len
    );
    if (success_target != NULL) {
        temporal_core_byte_array_free(rt->raw, success_target);
    }
    if (delivered == 0) {
        server_release(server, true);
    }
    rt_release(rt, true);
}

static ServerStartCtx *alloc_server_start_ctx(
    TemporalBloodRuntime *rt,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
) {
    ServerStartCtx *ctx = (ServerStartCtx *)calloc(1, sizeof(ServerStartCtx));
    if (ctx == NULL) {
        return NULL;
    }
    if (blobs_ptr != NULL && blobs_len > 0) {
        ctx->blobs_buf = (uint8_t *)malloc(blobs_len);
        if (ctx->blobs_buf == NULL) {
            free(ctx);
            return NULL;
        }
        memcpy(ctx->blobs_buf, blobs_ptr, blobs_len);
    }
    rt_retain(rt);
    ctx->rt = rt;
    ctx->box_id = box_id;
    return ctx;
}

static void server_start_ctx_abort(ServerStartCtx *ctx) {
    if (ctx == NULL) {
        return;
    }
    TemporalBloodRuntime *rt = ctx->rt;
    free(ctx->blobs_buf);
    free(ctx);
    rt_release(rt, false);
}

void temporal_blood_ephemeral_server_start_dev_server(
    uint64_t runtime_handle,
    const TemporalBloodDevServerScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
) {
    TemporalBloodRuntime *rt = (TemporalBloodRuntime *)(uintptr_t)runtime_handle;
    if (rt == NULL || rt->raw == NULL || scalars == NULL) {
        deliver_handle_error_str(box_id, "invalid runtime or dev server options");
        return;
    }

    ServerStartCtx *ctx = alloc_server_start_ctx(rt, blobs_ptr, blobs_len, box_id);
    if (ctx == NULL) {
        deliver_handle_error_str(box_id, "out of memory allocating dev server context");
        return;
    }

    BlobReader reader = {ctx->blobs_buf, (ctx->blobs_buf != NULL) ? blobs_len : 0, 0};
    TemporalCoreByteArrayRef existing_path;
    TemporalCoreByteArrayRef download_version;
    TemporalCoreByteArrayRef download_dir;
    TemporalCoreByteArrayRef ip;
    TemporalCoreByteArrayRef namespace_name;
    TemporalCoreByteArrayRef database_filename;
    TemporalCoreByteArrayRef log_format;
    TemporalCoreByteArrayRef log_level;
    TemporalCoreByteArrayRef extra_args;

    if (!read_slice(&reader, &existing_path)
        || !read_slice(&reader, &download_version)
        || !read_slice(&reader, &download_dir)
        || !read_slice(&reader, &ip)
        || !read_slice(&reader, &namespace_name)
        || !read_slice(&reader, &database_filename)
        || !read_slice(&reader, &log_format)
        || !read_slice(&reader, &log_level)
        || !read_slice(&reader, &extra_args)) {
        server_start_ctx_abort(ctx);
        deliver_handle_error_str(box_id, "malformed dev server options buffer");
        return;
    }

    ctx->test_opts.existing_path = existing_path;
    ctx->test_opts.sdk_name = cstr_byte_ref("temporal-blood");
    ctx->test_opts.sdk_version = cstr_byte_ref("0.1.0");
    ctx->test_opts.download_version =
        (download_version.size > 0) ? download_version : cstr_byte_ref("default");
    ctx->test_opts.download_dest_dir = download_dir;
    ctx->test_opts.port = scalars->port;
    ctx->test_opts.extra_args = extra_args;

    ctx->dev_opts.test_server = &ctx->test_opts;
    ctx->dev_opts.namespace_ =
        (namespace_name.size > 0) ? namespace_name : cstr_byte_ref("default");
    ctx->dev_opts.ip = (ip.size > 0) ? ip : cstr_byte_ref("127.0.0.1");
    ctx->dev_opts.database_filename = database_filename;
    ctx->dev_opts.ui = (scalars->ui != 0);
    ctx->dev_opts.ui_port = scalars->ui_port;
    ctx->dev_opts.log_format = (log_format.size > 0) ? log_format : cstr_byte_ref("pretty");
    ctx->dev_opts.log_level = (log_level.size > 0) ? log_level : cstr_byte_ref("warn");

    temporal_core_ephemeral_server_start_dev_server(
        rt->raw, &ctx->dev_opts, ctx, on_ephemeral_server_start
    );
}

void temporal_blood_ephemeral_server_start_test_server(
    uint64_t runtime_handle,
    const TemporalBloodTestServerScalars *scalars,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
) {
    TemporalBloodRuntime *rt = (TemporalBloodRuntime *)(uintptr_t)runtime_handle;
    if (rt == NULL || rt->raw == NULL || scalars == NULL) {
        deliver_handle_error_str(box_id, "invalid runtime or test server options");
        return;
    }

    ServerStartCtx *ctx = alloc_server_start_ctx(rt, blobs_ptr, blobs_len, box_id);
    if (ctx == NULL) {
        deliver_handle_error_str(box_id, "out of memory allocating test server context");
        return;
    }

    BlobReader reader = {ctx->blobs_buf, (ctx->blobs_buf != NULL) ? blobs_len : 0, 0};
    TemporalCoreByteArrayRef existing_path;
    TemporalCoreByteArrayRef sdk_name;
    TemporalCoreByteArrayRef sdk_version;
    TemporalCoreByteArrayRef download_version;
    TemporalCoreByteArrayRef download_dest_dir;
    TemporalCoreByteArrayRef extra_args;

    if (!read_slice(&reader, &existing_path)
        || !read_slice(&reader, &sdk_name)
        || !read_slice(&reader, &sdk_version)
        || !read_slice(&reader, &download_version)
        || !read_slice(&reader, &download_dest_dir)
        || !read_slice(&reader, &extra_args)) {
        server_start_ctx_abort(ctx);
        deliver_handle_error_str(box_id, "malformed test server options buffer");
        return;
    }

    ctx->test_opts.existing_path = existing_path;
    ctx->test_opts.sdk_name = (sdk_name.size > 0) ? sdk_name : cstr_byte_ref("temporal-blood");
    ctx->test_opts.sdk_version = (sdk_version.size > 0) ? sdk_version : cstr_byte_ref("0.1.0");
    ctx->test_opts.download_version =
        (download_version.size > 0) ? download_version : cstr_byte_ref("default");
    ctx->test_opts.download_dest_dir = download_dest_dir;
    ctx->test_opts.port = scalars->port;
    ctx->test_opts.extra_args = extra_args;
    ctx->test_opts.download_ttl_seconds = scalars->download_ttl_seconds;
    ctx->test_opts.startup_timeout_millis = scalars->startup_timeout_ms;

    temporal_core_ephemeral_server_start_test_server(
        rt->raw, &ctx->test_opts, ctx, on_ephemeral_server_start
    );
}

typedef struct ServerShutdownCtx {
    TemporalBloodServer *server;
    uint64_t box_id;
} ServerShutdownCtx;

static void on_ephemeral_server_shutdown(
    void *user_data,
    const struct TemporalCoreByteArray *fail
) {
    ServerShutdownCtx *ctx = (ServerShutdownCtx *)user_data;
    TemporalBloodServer *server = ctx->server;
    uint64_t box_id = ctx->box_id;
    free(ctx);

    if (fail != NULL) {
        (void)temporal_blood_on_void_result(box_id, 0, fail->data, (uint64_t)fail->size);
        temporal_core_byte_array_free(server->rt->raw, fail);
    } else {
        (void)temporal_blood_on_void_result(box_id, 1, NULL, 0);
    }

    server_release(server, true);
}

void temporal_blood_ephemeral_server_shutdown(uint64_t server_handle, uint64_t box_id) {
    TemporalBloodServer *server = (TemporalBloodServer *)(uintptr_t)server_handle;
    if (server == NULL || server->raw == NULL) {
        deliver_error_str(box_id, "invalid ephemeral server handle");
        return;
    }
    ServerShutdownCtx *ctx = (ServerShutdownCtx *)calloc(1, sizeof(ServerShutdownCtx));
    if (ctx == NULL) {
        deliver_error_str(box_id, "out of memory allocating server shutdown context");
        return;
    }
    server_retain(server);
    ctx->server = server;
    ctx->box_id = box_id;

    temporal_core_ephemeral_server_shutdown(server->raw, ctx, on_ephemeral_server_shutdown);
}

void temporal_blood_ephemeral_server_release(uint64_t server_handle) {
    TemporalBloodServer *server = (TemporalBloodServer *)(uintptr_t)server_handle;
    server_release(server, false);
}

/* --------------------------------------------------------------------------
 * Runtime ID registry & CoreMeter bridge
 * -------------------------------------------------------------------------- */

typedef struct RuntimeSlot {
    uint64_t id;
    TemporalBloodRuntime *rt;
    struct RuntimeSlot *next;
} RuntimeSlot;

static pthread_mutex_t g_runtime_table_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t g_next_runtime_id = 1;
static RuntimeSlot *g_runtime_slots = NULL;

uint64_t temporal_blood_runtime_register(uint64_t runtime_handle) {
    TemporalBloodRuntime *rt = (TemporalBloodRuntime *)(uintptr_t)runtime_handle;
    if (rt == NULL) {
        return 0;
    }
    RuntimeSlot *slot = (RuntimeSlot *)calloc(1, sizeof(RuntimeSlot));
    if (slot == NULL) {
        return 0;
    }
    uint64_t id = atomic_fetch_add_explicit(&g_next_runtime_id, 1, memory_order_relaxed);
    rt_retain(rt);
    slot->id = id;
    slot->rt = rt;
    pthread_mutex_lock(&g_runtime_table_mu);
    slot->next = g_runtime_slots;
    g_runtime_slots = slot;
    pthread_mutex_unlock(&g_runtime_table_mu);
    return id;
}

void temporal_blood_runtime_unregister(uint64_t runtime_id) {
    TemporalBloodRuntime *to_release = NULL;
    pthread_mutex_lock(&g_runtime_table_mu);
    RuntimeSlot **cur = &g_runtime_slots;
    while (*cur != NULL) {
        if ((*cur)->id == runtime_id) {
            RuntimeSlot *victim = *cur;
            *cur = victim->next;
            to_release = victim->rt;
            free(victim);
            break;
        }
        cur = &(*cur)->next;
    }
    pthread_mutex_unlock(&g_runtime_table_mu);
    if (to_release != NULL) {
        rt_release(to_release, false);
    }
}

static TemporalBloodRuntime *lookup_and_retain_runtime(uint64_t runtime_id) {
    TemporalBloodRuntime *found = NULL;
    pthread_mutex_lock(&g_runtime_table_mu);
    RuntimeSlot *cur = g_runtime_slots;
    while (cur != NULL) {
        if (cur->id == runtime_id) {
            found = cur->rt;
            rt_retain(found);
            break;
        }
        cur = cur->next;
    }
    pthread_mutex_unlock(&g_runtime_table_mu);
    return found;
}

typedef struct MetricCacheEntry {
    enum TemporalCoreMetricKind kind;
    uint8_t *name;
    size_t name_len;
    uint8_t *description;
    size_t description_len;
    uint8_t *unit;
    size_t unit_len;
    struct TemporalCoreMetric *metric;
    struct MetricCacheEntry *next;
} MetricCacheEntry;

typedef struct TemporalBloodMetricMeter {
    TemporalBloodRuntime *rt;
    struct TemporalCoreMetricMeter *raw;
    struct TemporalCoreMetricAttributes *empty_attrs;
    pthread_mutex_t mu;
    MetricCacheEntry *cache;
} TemporalBloodMetricMeter;

static bool bytes_eq_slice(const uint8_t *a, size_t a_len, TemporalCoreByteArrayRef b) {
    if (a_len != b.size) {
        return false;
    }
    if (a_len == 0) {
        return true;
    }
    return memcmp(a, b.data, a_len) == 0;
}

static uint8_t *dup_slice_bytes(TemporalCoreByteArrayRef s) {
    if (s.size == 0) {
        return NULL;
    }
    uint8_t *copy = (uint8_t *)malloc(s.size);
    if (copy != NULL) {
        memcpy(copy, s.data, s.size);
    }
    return copy;
}

static struct TemporalCoreMetric *meter_get_or_create_metric_locked(
    TemporalBloodMetricMeter *meter,
    enum TemporalCoreMetricKind kind,
    TemporalCoreByteArrayRef name,
    TemporalCoreByteArrayRef description,
    TemporalCoreByteArrayRef unit
) {
    MetricCacheEntry *cur = meter->cache;
    while (cur != NULL) {
        if (cur->kind == kind
            && bytes_eq_slice(cur->name, cur->name_len, name)
            && bytes_eq_slice(cur->description, cur->description_len, description)
            && bytes_eq_slice(cur->unit, cur->unit_len, unit)) {
            return cur->metric;
        }
        cur = cur->next;
    }

    TemporalCoreMetricOptions opts;
    memset(&opts, 0, sizeof(opts));
    opts.name = name;
    opts.description = description;
    opts.unit = unit;
    opts.kind = kind;

    struct TemporalCoreMetric *metric = temporal_core_metric_new(meter->raw, &opts);
    if (metric == NULL) {
        return NULL;
    }

    MetricCacheEntry *entry = (MetricCacheEntry *)calloc(1, sizeof(MetricCacheEntry));
    if (entry == NULL) {
        temporal_core_metric_free(metric);
        return NULL;
    }
    entry->kind = kind;
    entry->name = dup_slice_bytes(name);
    entry->name_len = name.size;
    entry->description = dup_slice_bytes(description);
    entry->description_len = description.size;
    entry->unit = dup_slice_bytes(unit);
    entry->unit_len = unit.size;
    if ((name.size > 0 && entry->name == NULL)
        || (description.size > 0 && entry->description == NULL)
        || (unit.size > 0 && entry->unit == NULL)) {
        free(entry->name);
        free(entry->description);
        free(entry->unit);
        free(entry);
        temporal_core_metric_free(metric);
        return NULL;
    }
    entry->metric = metric;
    entry->next = meter->cache;
    meter->cache = entry;
    return metric;
}

static struct TemporalCoreMetricAttributes *meter_decode_attrs(
    TemporalBloodMetricMeter *meter,
    BlobReader *r,
    bool *out_needs_free
) {
    *out_needs_free = false;
    uint32_t count = 0;
    if (!read_u32_le(r, &count) || count == 0) {
        return meter->empty_attrs;
    }

    TemporalCoreMetricAttribute stack_attrs[16];
    TemporalCoreMetricAttribute *attrs = stack_attrs;
    bool heap_attrs = false;
    if (count > 16) {
        attrs = (TemporalCoreMetricAttribute *)calloc(
            (size_t)count, sizeof(TemporalCoreMetricAttribute)
        );
        if (attrs == NULL) {
            return meter->empty_attrs;
        }
        heap_attrs = true;
    } else {
        memset(stack_attrs, 0, sizeof(stack_attrs));
    }

    for (uint32_t i = 0; i < count; i++) {
        TemporalCoreByteArrayRef key = empty_byte_ref();
        TemporalCoreByteArrayRef val = empty_byte_ref();
        if (!read_slice(r, &key) || !read_slice(r, &val)) {
            if (heap_attrs) {
                free(attrs);
            }
            return meter->empty_attrs;
        }
        attrs[i].key = key;
        attrs[i].value.string_value = val;
        attrs[i].value_type = TemporalCoreMetricAttributeValueType_String;
    }

    struct TemporalCoreMetricAttributes *built =
        temporal_core_metric_attributes_new(meter->raw, attrs, (size_t)count);
    if (heap_attrs) {
        free(attrs);
    }
    if (built == NULL) {
        return meter->empty_attrs;
    }
    *out_needs_free = true;
    return built;
}

uint64_t temporal_blood_metric_meter_new_for_runtime(uint64_t runtime_id) {
    TemporalBloodRuntime *rt = lookup_and_retain_runtime(runtime_id);
    if (rt == NULL) {
        return 0;
    }
    struct TemporalCoreMetricMeter *raw = temporal_core_metric_meter_new(rt->raw);
    if (raw == NULL) {
        rt_release(rt, false);
        return 0;
    }
    TemporalCoreMetricAttribute sentinel;
    memset(&sentinel, 0, sizeof(sentinel));
    sentinel.key = empty_byte_ref();
    sentinel.value.string_value = empty_byte_ref();
    sentinel.value_type = TemporalCoreMetricAttributeValueType_String;
    struct TemporalCoreMetricAttributes *empty_attrs =
        temporal_core_metric_attributes_new(raw, &sentinel, 0);
    if (empty_attrs == NULL) {
        temporal_core_metric_meter_free(raw);
        rt_release(rt, false);
        return 0;
    }

    TemporalBloodMetricMeter *meter =
        (TemporalBloodMetricMeter *)calloc(1, sizeof(TemporalBloodMetricMeter));
    if (meter == NULL) {
        temporal_core_metric_attributes_free(empty_attrs);
        temporal_core_metric_meter_free(raw);
        rt_release(rt, false);
        return 0;
    }
    if (pthread_mutex_init(&meter->mu, NULL) != 0) {
        free(meter);
        temporal_core_metric_attributes_free(empty_attrs);
        temporal_core_metric_meter_free(raw);
        rt_release(rt, false);
        return 0;
    }
    meter->rt = rt;
    meter->raw = raw;
    meter->empty_attrs = empty_attrs;
    meter->cache = NULL;
    return (uint64_t)(uintptr_t)meter;
}

void temporal_blood_metric_meter_release(uint64_t meter_handle) {
    TemporalBloodMetricMeter *meter = (TemporalBloodMetricMeter *)(uintptr_t)meter_handle;
    if (meter == NULL) {
        return;
    }
    pthread_mutex_lock(&meter->mu);
    MetricCacheEntry *cur = meter->cache;
    meter->cache = NULL;
    pthread_mutex_unlock(&meter->mu);

    while (cur != NULL) {
        MetricCacheEntry *next = cur->next;
        if (cur->metric != NULL) {
            temporal_core_metric_free(cur->metric);
        }
        free(cur->name);
        free(cur->description);
        free(cur->unit);
        free(cur);
        cur = next;
    }
    if (meter->empty_attrs != NULL) {
        temporal_core_metric_attributes_free(meter->empty_attrs);
    }
    if (meter->raw != NULL) {
        temporal_core_metric_meter_free(meter->raw);
    }
    pthread_mutex_destroy(&meter->mu);
    TemporalBloodRuntime *rt = meter->rt;
    free(meter);
    rt_release(rt, false);
}

static bool decode_metric_header(
    BlobReader *r,
    TemporalCoreByteArrayRef *name,
    TemporalCoreByteArrayRef *description,
    TemporalCoreByteArrayRef *unit
) {
    return read_slice(r, name) && read_slice(r, description) && read_slice(r, unit)
        && name->size > 0;
}

void temporal_blood_metric_record_u64(
    uint64_t meter_handle,
    uint32_t kind,
    uint64_t value,
    const uint8_t *packed_ptr,
    size_t packed_len
) {
    TemporalBloodMetricMeter *meter = (TemporalBloodMetricMeter *)(uintptr_t)meter_handle;
    if (meter == NULL || packed_ptr == NULL || packed_len == 0) {
        return;
    }
    enum TemporalCoreMetricKind core_kind;
    if (kind == 1) {
        core_kind = TemporalCoreMetricKind_CounterInteger;
    } else if (kind == 2) {
        core_kind = TemporalCoreMetricKind_HistogramInteger;
    } else if (kind == 4) {
        core_kind = TemporalCoreMetricKind_HistogramDuration;
    } else {
        return;
    }

    BlobReader r = {packed_ptr, packed_len, 0};
    TemporalCoreByteArrayRef name = empty_byte_ref();
    TemporalCoreByteArrayRef description = empty_byte_ref();
    TemporalCoreByteArrayRef unit = empty_byte_ref();
    if (!decode_metric_header(&r, &name, &description, &unit)) {
        return;
    }

    bool free_attrs = false;
    struct TemporalCoreMetricAttributes *attrs = meter_decode_attrs(meter, &r, &free_attrs);

    pthread_mutex_lock(&meter->mu);
    struct TemporalCoreMetric *metric =
        meter_get_or_create_metric_locked(meter, core_kind, name, description, unit);
    if (metric != NULL && attrs != NULL) {
        if (core_kind == TemporalCoreMetricKind_HistogramDuration) {
            temporal_core_metric_record_duration(metric, value, attrs);
        } else {
            temporal_core_metric_record_integer(metric, value, attrs);
        }
    }
    pthread_mutex_unlock(&meter->mu);

    if (free_attrs && attrs != NULL) {
        temporal_core_metric_attributes_free(attrs);
    }
}

void temporal_blood_metric_record_f64(
    uint64_t meter_handle,
    uint32_t kind,
    double value,
    const uint8_t *packed_ptr,
    size_t packed_len
) {
    TemporalBloodMetricMeter *meter = (TemporalBloodMetricMeter *)(uintptr_t)meter_handle;
    if (meter == NULL || packed_ptr == NULL || packed_len == 0) {
        return;
    }
    enum TemporalCoreMetricKind core_kind;
    if (kind == 3) {
        core_kind = TemporalCoreMetricKind_HistogramFloat;
    } else if (kind == 6) {
        core_kind = TemporalCoreMetricKind_GaugeFloat;
    } else {
        return;
    }

    BlobReader r = {packed_ptr, packed_len, 0};
    TemporalCoreByteArrayRef name = empty_byte_ref();
    TemporalCoreByteArrayRef description = empty_byte_ref();
    TemporalCoreByteArrayRef unit = empty_byte_ref();
    if (!decode_metric_header(&r, &name, &description, &unit)) {
        return;
    }

    bool free_attrs = false;
    struct TemporalCoreMetricAttributes *attrs = meter_decode_attrs(meter, &r, &free_attrs);

    pthread_mutex_lock(&meter->mu);
    struct TemporalCoreMetric *metric =
        meter_get_or_create_metric_locked(meter, core_kind, name, description, unit);
    if (metric != NULL && attrs != NULL) {
        temporal_core_metric_record_float(metric, value, attrs);
    }
    pthread_mutex_unlock(&meter->mu);

    if (free_attrs && attrs != NULL) {
        temporal_core_metric_attributes_free(attrs);
    }
}

/* --------------------------------------------------------------------------
 * OpenTelemetry tracing provider bridge
 * -------------------------------------------------------------------------- */

static void otel_tracer_handle_cb(
    void *user_data,
    uint8_t ok,
    uint64_t handle,
    const uint8_t *err_ptr,
    size_t err_len
) {
    uint64_t box_id = *(const uint64_t *)user_data;
    uint8_t delivered = temporal_blood_on_handle_result(box_id, ok, handle, err_ptr, err_len);
    if (ok != 0 && handle != 0 && delivered == 0) {
        temporal_blood_core_otel_tracer_release(handle);
    }
}

static void otel_tracer_void_cb(
    void *user_data,
    uint8_t ok,
    const uint8_t *err_ptr,
    size_t err_len
) {
    uint64_t box_id = *(const uint64_t *)user_data;
    (void)temporal_blood_on_void_result(box_id, ok, err_ptr, err_len);
}

static void otel_tracer_bytes_cb(
    void *user_data,
    uint8_t ok,
    const uint8_t *data_ptr,
    size_t data_len
) {
    uint64_t box_id = *(const uint64_t *)user_data;
    (void)temporal_blood_on_poll_result(box_id, ok, data_ptr, data_len);
}

void temporal_blood_otel_tracer_new(
    uint8_t protocol,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
) {
    uint64_t id = box_id;
    temporal_blood_core_otel_tracer_new(
        protocol,
        blobs_ptr,
        blobs_len,
        &id,
        otel_tracer_handle_cb
    );
}

void temporal_blood_otel_tracer_start_span(
    uint64_t tracer,
    uint8_t kind,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t box_id
) {
    uint64_t id = box_id;
    temporal_blood_core_otel_tracer_start_span(
        tracer,
        kind,
        blobs_ptr,
        blobs_len,
        &id,
        otel_tracer_bytes_cb
    );
}

void temporal_blood_otel_tracer_end_span(
    uint64_t tracer,
    uint8_t status_code,
    const uint8_t *blobs_ptr,
    size_t blobs_len
) {
    temporal_blood_core_otel_tracer_end_span(tracer, status_code, blobs_ptr, blobs_len);
}

void temporal_blood_otel_tracer_current_context(
    uint64_t tracer,
    uint64_t box_id
) {
    uint64_t id = box_id;
    temporal_blood_core_otel_tracer_current_context(tracer, &id, otel_tracer_bytes_cb);
}

void temporal_blood_otel_tracer_flush(
    uint64_t tracer,
    uint64_t box_id
) {
    uint64_t id = box_id;
    temporal_blood_core_otel_tracer_flush(tracer, &id, otel_tracer_void_cb);
}

void temporal_blood_otel_tracer_close(
    uint64_t tracer,
    uint64_t box_id
) {
    uint64_t id = box_id;
    temporal_blood_core_otel_tracer_close(tracer, &id, otel_tracer_void_cb);
}

void temporal_blood_otel_tracer_release(uint64_t tracer) {
    temporal_blood_core_otel_tracer_release(tracer);
}

void temporal_blood_otel_tracer_in_memory_spans(
    uint64_t tracer,
    uint64_t box_id
) {
    uint64_t id = box_id;
    temporal_blood_core_otel_tracer_in_memory_spans(tracer, &id, otel_tracer_bytes_cb);
}

void temporal_blood_otel_tracer_clear_in_memory_spans(uint64_t tracer) {
    temporal_blood_core_otel_tracer_clear_in_memory_spans(tracer);
}
