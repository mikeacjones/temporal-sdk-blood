#ifndef TEMPORAL_BLOOD_SLOT_EVENTS_H
#define TEMPORAL_BLOOD_SLOT_EVENTS_H

#include "temporal-sdk-core-c-bridge.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Versioned little-endian custom slot event protocol (v1):
 *
 *   offset  0: u8  version = 1
 *   offset  1: u8  event     (1=reserve, 2=cancel, 3=mark_used, 4=release)
 *   offset  2: u8  slot_kind (0=workflow, 1=activity, 2=local, 3=nexus)
 *   offset  3: u8  flags     (bit 0=is_sticky, bit 1=has_slot_info)
 *   offset  4: u64 request_id (LE; nonzero for reserve/cancel, 0 otherwise)
 *   offset 12: u64 permit_id  (LE; 0 for reserve/cancel, permit otherwise)
 *   offset 20: str supplier_name (u32 LE length + bytes)
 *   event-specific tail:
 *     reserve:   str task_queue, str worker_identity, str worker_build_id
 *     cancel:    (none)
 *     mark_used / release (when has_slot_info set):
 *       workflow: str workflow_type (flags bit 0 = is_sticky)
 *       activity: str activity_type
 *       local:    str activity_type
 *       nexus:    str service, str operation
 *     release (when has_slot_info clear / slot_info == NULL):
 *       (none; retains slot_kind from route and permit_id)
 */
#define TEMPORAL_BLOOD_SLOT_EVENT_VERSION 1u

#define TEMPORAL_BLOOD_SLOT_EVENT_RESERVE   1u
#define TEMPORAL_BLOOD_SLOT_EVENT_CANCEL    2u
#define TEMPORAL_BLOOD_SLOT_EVENT_MARK_USED 3u
#define TEMPORAL_BLOOD_SLOT_EVENT_RELEASE   4u

#define TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW       0u
#define TEMPORAL_BLOOD_SLOT_KIND_ACTIVITY       1u
#define TEMPORAL_BLOOD_SLOT_KIND_LOCAL_ACTIVITY 2u
#define TEMPORAL_BLOOD_SLOT_KIND_NEXUS          3u

#define TEMPORAL_BLOOD_SLOT_FLAG_IS_STICKY     0x01u
#define TEMPORAL_BLOOD_SLOT_FLAG_HAS_SLOT_INFO 0x02u

/* Reply status codes returned by temporal_blood_slot_reply / slot_events_reply. */
#define TEMPORAL_BLOOD_SLOT_REPLY_INVALID       0u
#define TEMPORAL_BLOOD_SLOT_REPLY_ACCEPTED      1u
#define TEMPORAL_BLOOD_SLOT_REPLY_CANCELED      2u
#define TEMPORAL_BLOOD_SLOT_REPLY_WORKER_CLOSED 3u

/* Fixed capacity of the ABA-safe ring tracking recently finalized reservations. */
#define TEMPORAL_BLOOD_SLOT_RECENT_CAP 1024u

typedef struct TemporalBloodSlotEventQueue TemporalBloodSlotEventQueue;
typedef struct TemporalBloodSlotRoute TemporalBloodSlotRoute;

/*
 * Injectable callbacks for Core completions, poll delivery, and (optionally)
 * allocation. Passing NULL for alloc/dealloc uses libc malloc/free.
 */
typedef struct TemporalBloodSlotEventOps {
    bool (*complete_reserve)(
        const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
        uintptr_t permit_id
    );
    bool (*complete_cancel_reserve)(
        const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
    );
    /*
     * Poll delivery mirroring temporal_blood_on_callback(box_id, 3, code, ...):
     *   code 0 = error text, 1 = event bytes, 2 = clean PollShutdown.
     * Returns 1 if delivered, 0 if receiver disappeared.
     */
    uint8_t (*deliver_poll)(
        uint64_t box_id,
        uint8_t code,
        const uint8_t *data,
        size_t len
    );
    void *(*alloc)(size_t size);
    void (*dealloc)(void *ptr);
} TemporalBloodSlotEventOps;

/* Queue lifecycle (refcounted). */
TemporalBloodSlotEventQueue *temporal_blood_slot_queue_new(
    const TemporalBloodSlotEventOps *ops
);
void temporal_blood_slot_queue_retain(TemporalBloodSlotEventQueue *queue);
void temporal_blood_slot_queue_release(TemporalBloodSlotEventQueue *queue);
void temporal_blood_slot_queue_shutdown(TemporalBloodSlotEventQueue *queue);

/* Per-supplier immutable route (retains a reference to queue). */
TemporalBloodSlotRoute *temporal_blood_slot_route_new(
    TemporalBloodSlotEventQueue *queue,
    uint8_t slot_kind,
    const uint8_t *supplier_name,
    size_t supplier_name_len,
    bool report_available_slots
);
void temporal_blood_slot_route_free(TemporalBloodSlotRoute *route);

/* Core custom slot supplier callback handlers (bound queue mode). */
void temporal_blood_slot_events_reserve(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReserveCtx *ctx,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
);
void temporal_blood_slot_events_cancel_reserve(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
);
uintptr_t temporal_blood_slot_events_try_reserve(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReserveCtx *ctx
);
void temporal_blood_slot_events_mark_used(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotMarkUsedCtx *ctx
);
void temporal_blood_slot_events_release(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReleaseCtx *ctx
);
bool temporal_blood_slot_events_available_slots(
    TemporalBloodSlotRoute *route,
    uintptr_t *available_slots
);

/* Blood-side poll & reply operations (non-blocking, lock-free callbacks). */
void temporal_blood_slot_events_next(
    TemporalBloodSlotEventQueue *queue,
    uint64_t box_id
);
uint8_t temporal_blood_slot_events_reply(
    TemporalBloodSlotEventQueue *queue,
    uint64_t request_id,
    uint64_t permit_id
);

/* Diagnostic counters for standalone tests. */
typedef struct TemporalBloodSlotQueueStats {
    size_t active_reservations;
    size_t queued_events;
    size_t early_cancels;
    uint64_t alloc_failures;
    bool has_waiter;
    bool shutdown;
} TemporalBloodSlotQueueStats;

void temporal_blood_slot_queue_stats(
    TemporalBloodSlotEventQueue *queue,
    TemporalBloodSlotQueueStats *out
);

#ifdef __cplusplus
}
#endif

#endif /* TEMPORAL_BLOOD_SLOT_EVENTS_H */
