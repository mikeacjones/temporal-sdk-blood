#ifndef TEMPORAL_BLOOD_SECRETS_H
#define TEMPORAL_BLOOD_SECRETS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque handle wrappers owned by temporal_blood_bridge.c. */
struct TemporalBloodRuntime;
struct TemporalBloodCancelToken;

/* Forward declarations for upstream sdk-core-c-bridge types. */
struct TemporalCoreRuntime;
struct TemporalCoreCancellationToken;

/*
 * Private cross-TU helpers implemented in temporal_blood_bridge.c and consumed
 * by secrets.c. Keeps Runtime/CancelToken reference counting and callback
 * delivery inside the existing C shim without exposing new Blood callbacks.
 */
void temporal_blood_internal_runtime_retain(struct TemporalBloodRuntime *rt);
void temporal_blood_internal_runtime_release(struct TemporalBloodRuntime *rt, bool from_callback);
struct TemporalCoreRuntime *temporal_blood_internal_runtime_raw(struct TemporalBloodRuntime *rt);

void temporal_blood_internal_cancel_token_retain(struct TemporalBloodCancelToken *tok);
void temporal_blood_internal_cancel_token_release(struct TemporalBloodCancelToken *tok);
const struct TemporalCoreCancellationToken *temporal_blood_internal_cancel_token_raw(
    struct TemporalBloodCancelToken *tok
);

uint8_t temporal_blood_internal_deliver_bytes(
    uint64_t box_id,
    uint8_t ok,
    const uint8_t *data,
    size_t len
);

/* Rust same-crate extension exported by libtemporalio_sdk_core_c_bridge.a. */
typedef uint8_t (*TemporalBloodSecretCallback)(
    void *user_data,
    uint64_t box_id,
    uint8_t ok,
    const uint8_t *data,
    size_t size
);

void temporal_blood_core_get_secret(
    struct TemporalCoreRuntime *runtime,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    const struct TemporalCoreCancellationToken *cancel,
    uint64_t box_id,
    void *user_data,
    TemporalBloodSecretCallback callback
);

/* Blood-facing C shim entrypoint (matches package.blood symbols: ["temporal_blood_*"]). */
void temporal_blood_get_secret(
    uint64_t runtime,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t cancel_token,
    uint64_t box_id
);

#ifdef __cplusplus
}
#endif

#endif /* TEMPORAL_BLOOD_SECRETS_H */
