#include "secrets.h"

#include <stdlib.h>
#include <string.h>

typedef struct SecretCallCtx {
    struct TemporalBloodRuntime *rt;
    struct TemporalBloodCancelToken *tok;
} SecretCallCtx;

static void deliver_secret_error_str(uint64_t box_id, const char *msg) {
    size_t len = (msg != NULL) ? strlen(msg) : 0;
    (void)temporal_blood_internal_deliver_bytes(box_id, 0, (const uint8_t *)msg, len);
}

static uint8_t on_secret_callback(
    void *user_data,
    uint64_t box_id,
    uint8_t ok,
    const uint8_t *data,
    size_t size
) {
    SecretCallCtx *ctx = (SecretCallCtx *)user_data;
    uint8_t delivered = temporal_blood_internal_deliver_bytes(box_id, ok, data, size);
    if (ctx != NULL) {
        struct TemporalBloodRuntime *rt = ctx->rt;
        struct TemporalBloodCancelToken *tok = ctx->tok;
        free(ctx);
        temporal_blood_internal_cancel_token_release(tok);
        temporal_blood_internal_runtime_release(rt, true);
    }
    return delivered;
}

void temporal_blood_get_secret(
    uint64_t runtime_handle,
    const uint8_t *blobs_ptr,
    size_t blobs_len,
    uint64_t cancel_token_handle,
    uint64_t box_id
) {
    SecretCallCtx *ctx = (SecretCallCtx *)calloc(1, sizeof(SecretCallCtx));
    if (ctx == NULL) {
        deliver_secret_error_str(box_id, "secret transport allocation failed");
        return;
    }

    struct TemporalBloodRuntime *rt =
        (struct TemporalBloodRuntime *)(uintptr_t)runtime_handle;
    struct TemporalBloodCancelToken *tok =
        (struct TemporalBloodCancelToken *)(uintptr_t)cancel_token_handle;

    if (rt != NULL) {
        temporal_blood_internal_runtime_retain(rt);
        ctx->rt = rt;
    }
    if (tok != NULL) {
        temporal_blood_internal_cancel_token_retain(tok);
        ctx->tok = tok;
    }

    temporal_blood_core_get_secret(
        temporal_blood_internal_runtime_raw(rt),
        blobs_ptr,
        blobs_len,
        temporal_blood_internal_cancel_token_raw(tok),
        box_id,
        ctx,
        on_secret_callback
    );
}
