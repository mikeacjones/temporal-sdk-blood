#include "slot_events.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

/* --------------------------------------------------------------------------
 * Internal data structures
 * -------------------------------------------------------------------------- */

typedef enum SlotReserveState {
    SLOT_RESERVE_PENDING = 0,
    SLOT_RESERVE_COMPLETING = 1,
    SLOT_RESERVE_CANCEL_OBSERVED_WHILE_COMPLETING = 2,
    SLOT_RESERVE_AWAITING_CANCEL_CALLBACK = 3,
} SlotReserveState;

typedef enum SlotFinalizedOutcome {
    SLOT_FINALIZED_NONE = 0,
    SLOT_FINALIZED_GRANTED = 1,
    SLOT_FINALIZED_CANCELED = 2,
} SlotFinalizedOutcome;

typedef struct SlotEventNode {
    uint8_t event_kind;
    uint64_t request_id;
    size_t len;
    struct SlotEventNode *next;
    uint8_t data[];
} SlotEventNode;

typedef struct SlotReserveEntry {
    uint64_t request_id;
    uint8_t slot_kind;
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx;
    SlotReserveState state;
    bool refund_signaled;
    struct SlotReserveEntry *next;
} SlotReserveEntry;

typedef struct SlotEarlyCancel {
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx;
    struct SlotEarlyCancel *next;
} SlotEarlyCancel;

typedef struct SlotRecentFinalized {
    uint64_t request_id;
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx;
    SlotFinalizedOutcome outcome;
    bool refund_signaled;
} SlotRecentFinalized;

struct TemporalBloodSlotEventQueue {
    _Atomic uint64_t refs;
    TemporalBloodSlotEventOps ops;
    pthread_mutex_t mu;
    bool shutdown;
    uint64_t next_request_id;
    bool has_waiter;
    uint64_t waiter_box_id;
    SlotEventNode *event_head;
    SlotEventNode *event_tail;
    SlotReserveEntry *active_head;
    SlotEarlyCancel *early_cancel_head;
    SlotRecentFinalized recent[TEMPORAL_BLOOD_SLOT_RECENT_CAP];
    size_t recent_cursor;
    uint64_t alloc_failures;
};

struct TemporalBloodSlotRoute {
    TemporalBloodSlotEventQueue *queue;
    uint8_t slot_kind;
    bool report_available_slots;
    char *supplier_name;
    size_t supplier_name_len;
};

/* --------------------------------------------------------------------------
 * Allocator & checked-math helpers
 * -------------------------------------------------------------------------- */

static void *slot_alloc(const TemporalBloodSlotEventQueue *queue, size_t size) {
    if (size == 0) {
        size = 1;
    }
    if (queue != NULL && queue->ops.alloc != NULL) {
        return queue->ops.alloc(size);
    }
    return malloc(size);
}

static void slot_dealloc(const TemporalBloodSlotEventQueue *queue, void *ptr) {
    if (ptr == NULL) {
        return;
    }
    if (queue != NULL && queue->ops.dealloc != NULL) {
        queue->ops.dealloc(ptr);
        return;
    }
    free(ptr);
}

static void *slot_alloc_zeroed(const TemporalBloodSlotEventQueue *queue, size_t size) {
    void *ptr = slot_alloc(queue, size);
    if (ptr != NULL) {
        memset(ptr, 0, size);
    }
    return ptr;
}

static bool checked_add_size(size_t a, size_t b, size_t *out) {
    if (b > SIZE_MAX - a) {
        return false;
    }
    *out = a + b;
    return true;
}

static bool checked_add_str(size_t base, size_t str_len, size_t *out) {
    if (str_len > (size_t)UINT32_MAX) {
        return false;
    }
    size_t with_prefix = 0;
    if (!checked_add_size(base, 4u, &with_prefix)) {
        return false;
    }
    return checked_add_size(with_prefix, str_len, out);
}

static void write_u32_le(uint8_t *dst, uint32_t value) {
    dst[0] = (uint8_t)(value & 0xFFu);
    dst[1] = (uint8_t)((value >> 8) & 0xFFu);
    dst[2] = (uint8_t)((value >> 16) & 0xFFu);
    dst[3] = (uint8_t)((value >> 24) & 0xFFu);
}

static void write_u64_le(uint8_t *dst, uint64_t value) {
    dst[0] = (uint8_t)(value & 0xFFu);
    dst[1] = (uint8_t)((value >> 8) & 0xFFu);
    dst[2] = (uint8_t)((value >> 16) & 0xFFu);
    dst[3] = (uint8_t)((value >> 24) & 0xFFu);
    dst[4] = (uint8_t)((value >> 32) & 0xFFu);
    dst[5] = (uint8_t)((value >> 40) & 0xFFu);
    dst[6] = (uint8_t)((value >> 48) & 0xFFu);
    dst[7] = (uint8_t)((value >> 56) & 0xFFu);
}

static size_t write_len_bytes(uint8_t *dst, size_t pos, const uint8_t *src, size_t len) {
    write_u32_le(dst + pos, (uint32_t)len);
    pos += 4u;
    if (src != NULL && len > 0) {
        memcpy(dst + pos, src, len);
        pos += len;
    }
    return pos;
}

static size_t safe_ref_len(TemporalCoreByteArrayRef ref) {
    return (ref.data != NULL) ? ref.size : 0u;
}

static uint8_t map_slot_kind_type(enum TemporalCoreSlotKindType kind, uint8_t fallback) {
    switch (kind) {
        case TemporalCoreSlotKindType_WorkflowSlotKindType:
            return TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW;
        case TemporalCoreSlotKindType_ActivitySlotKindType:
            return TEMPORAL_BLOOD_SLOT_KIND_ACTIVITY;
        case TemporalCoreSlotKindType_LocalActivitySlotKindType:
            return TEMPORAL_BLOOD_SLOT_KIND_LOCAL_ACTIVITY;
        case TemporalCoreSlotKindType_NexusSlotKindType:
            return TEMPORAL_BLOOD_SLOT_KIND_NEXUS;
        default:
            return fallback;
    }
}

/* --------------------------------------------------------------------------
 * Event encoding (always allocates owned copy before callbacks return)
 * -------------------------------------------------------------------------- */

static SlotEventNode *alloc_event_node(
    const TemporalBloodSlotEventQueue *queue,
    uint8_t event_kind,
    uint8_t slot_kind,
    uint8_t flags,
    uint64_t request_id,
    uint64_t permit_id,
    const uint8_t *supplier_name,
    size_t supplier_name_len,
    size_t tail_len,
    size_t *out_tail_pos
) {
    /* Header: version(1) + event(1) + slot_kind(1) + flags(1) + req_id(8) + permit_id(8) = 20 */
    size_t total = 20u;
    if (!checked_add_str(total, supplier_name_len, &total)) {
        return NULL;
    }
    size_t tail_pos = total;
    if (!checked_add_size(total, tail_len, &total)) {
        return NULL;
    }
    size_t alloc_size = 0;
    if (!checked_add_size(sizeof(SlotEventNode), total, &alloc_size)) {
        return NULL;
    }

    SlotEventNode *node = (SlotEventNode *)slot_alloc(queue, alloc_size);
    if (node == NULL) {
        return NULL;
    }
    node->event_kind = event_kind;
    node->request_id = request_id;
    node->len = total;
    node->next = NULL;

    uint8_t *buf = node->data;
    buf[0] = (uint8_t)TEMPORAL_BLOOD_SLOT_EVENT_VERSION;
    buf[1] = event_kind;
    buf[2] = slot_kind;
    buf[3] = flags;
    write_u64_le(buf + 4, request_id);
    write_u64_le(buf + 12, permit_id);
    (void)write_len_bytes(buf, 20u, supplier_name, supplier_name_len);
    *out_tail_pos = tail_pos;
    return node;
}

static SlotEventNode *encode_reserve_event(
    const TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReserveCtx *ctx
) {
    uint8_t slot_kind = route->slot_kind;
    uint8_t flags = 0u;
    TemporalCoreByteArrayRef task_queue = {NULL, 0};
    TemporalCoreByteArrayRef worker_identity = {NULL, 0};
    TemporalCoreByteArrayRef worker_build_id = {NULL, 0};

    if (ctx != NULL) {
        slot_kind = map_slot_kind_type(ctx->slot_type, route->slot_kind);
        if (ctx->is_sticky) {
            flags |= TEMPORAL_BLOOD_SLOT_FLAG_IS_STICKY;
        }
        task_queue = ctx->task_queue;
        worker_identity = ctx->worker_identity;
        worker_build_id = ctx->worker_build_id;
    }

    size_t tq_len = safe_ref_len(task_queue);
    size_t id_len = safe_ref_len(worker_identity);
    size_t bid_len = safe_ref_len(worker_build_id);

    size_t tail_len = 0;
    if (!checked_add_str(tail_len, tq_len, &tail_len)
        || !checked_add_str(tail_len, id_len, &tail_len)
        || !checked_add_str(tail_len, bid_len, &tail_len)) {
        return NULL;
    }

    size_t pos = 0;
    SlotEventNode *node = alloc_event_node(
        route->queue,
        TEMPORAL_BLOOD_SLOT_EVENT_RESERVE,
        slot_kind,
        flags,
        0u, /* patched under queue->mu with allocated request_id */
        0u,
        (const uint8_t *)route->supplier_name,
        route->supplier_name_len,
        tail_len,
        &pos
    );
    if (node == NULL) {
        return NULL;
    }

    pos = write_len_bytes(node->data, pos, task_queue.data, tq_len);
    pos = write_len_bytes(node->data, pos, worker_identity.data, id_len);
    (void)write_len_bytes(node->data, pos, worker_build_id.data, bid_len);
    return node;
}

static SlotEventNode *encode_cancel_event(
    const TemporalBloodSlotEventQueue *queue,
    uint8_t slot_kind,
    const uint8_t *supplier_name,
    size_t supplier_name_len,
    uint64_t request_id
) {
    size_t pos = 0;
    return alloc_event_node(
        queue,
        TEMPORAL_BLOOD_SLOT_EVENT_CANCEL,
        slot_kind,
        0u,
        request_id,
        0u,
        supplier_name,
        supplier_name_len,
        0u,
        &pos
    );
}

static SlotEventNode *encode_info_event(
    const TemporalBloodSlotRoute *route,
    uint8_t event_kind,
    const struct TemporalCoreSlotInfo *slot_info,
    uint64_t permit_id
) {
    uint8_t slot_kind = route->slot_kind;
    uint8_t flags = 0u;
    size_t tail_len = 0;
    TemporalCoreByteArrayRef first = {NULL, 0};
    TemporalCoreByteArrayRef second = {NULL, 0};
    size_t first_len = 0;
    size_t second_len = 0;
    bool has_second = false;
    bool has_first = false;

    if (slot_info != NULL) {
        switch (slot_info->tag) {
            case TemporalCoreSlotInfo_WorkflowSlotInfo:
                slot_kind = TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW;
                flags |= TEMPORAL_BLOOD_SLOT_FLAG_HAS_SLOT_INFO;
                if (slot_info->workflow_slot_info.is_sticky) {
                    flags |= TEMPORAL_BLOOD_SLOT_FLAG_IS_STICKY;
                }
                first = slot_info->workflow_slot_info.workflow_type;
                first_len = safe_ref_len(first);
                has_first = true;
                break;
            case TemporalCoreSlotInfo_ActivitySlotInfo:
                slot_kind = TEMPORAL_BLOOD_SLOT_KIND_ACTIVITY;
                flags |= TEMPORAL_BLOOD_SLOT_FLAG_HAS_SLOT_INFO;
                first = slot_info->activity_slot_info.activity_type;
                first_len = safe_ref_len(first);
                has_first = true;
                break;
            case TemporalCoreSlotInfo_LocalActivitySlotInfo:
                slot_kind = TEMPORAL_BLOOD_SLOT_KIND_LOCAL_ACTIVITY;
                flags |= TEMPORAL_BLOOD_SLOT_FLAG_HAS_SLOT_INFO;
                first = slot_info->local_activity_slot_info.activity_type;
                first_len = safe_ref_len(first);
                has_first = true;
                break;
            case TemporalCoreSlotInfo_NexusSlotInfo:
                slot_kind = TEMPORAL_BLOOD_SLOT_KIND_NEXUS;
                flags |= TEMPORAL_BLOOD_SLOT_FLAG_HAS_SLOT_INFO;
                /* Wire format order: service, then operation. */
                first = slot_info->nexus_slot_info.service;
                first_len = safe_ref_len(first);
                second = slot_info->nexus_slot_info.operation;
                second_len = safe_ref_len(second);
                has_first = true;
                has_second = true;
                break;
            default:
                /* Unknown tag: omit info rather than reading invalid union member. */
                break;
        }
    }

    if (has_first && !checked_add_str(tail_len, first_len, &tail_len)) {
        return NULL;
    }
    if (has_second && !checked_add_str(tail_len, second_len, &tail_len)) {
        return NULL;
    }

    size_t pos = 0;
    SlotEventNode *node = alloc_event_node(
        route->queue,
        event_kind,
        slot_kind,
        flags,
        0u,
        permit_id,
        (const uint8_t *)route->supplier_name,
        route->supplier_name_len,
        tail_len,
        &pos
    );
    if (node == NULL) {
        return NULL;
    }

    if (has_first) {
        pos = write_len_bytes(node->data, pos, first.data, first_len);
    }
    if (has_second) {
        (void)write_len_bytes(node->data, pos, second.data, second_len);
    }
    return node;
}

/* --------------------------------------------------------------------------
 * Queue & active-reservation list helpers (caller holds queue->mu)
 * -------------------------------------------------------------------------- */

static uint64_t next_nonzero_request_id_locked(TemporalBloodSlotEventQueue *queue) {
    uint64_t id = queue->next_request_id;
    if (id == 0u) {
        id = 1u;
    }
    queue->next_request_id = (id == UINT64_MAX) ? 1u : (id + 1u);
    return id;
}

static void push_event_tail_locked(
    TemporalBloodSlotEventQueue *queue,
    SlotEventNode *node
) {
    node->next = NULL;
    if (queue->event_tail == NULL) {
        queue->event_head = node;
        queue->event_tail = node;
    } else {
        queue->event_tail->next = node;
        queue->event_tail = node;
    }
}

static void push_event_head_locked(
    TemporalBloodSlotEventQueue *queue,
    SlotEventNode *node
) {
    node->next = queue->event_head;
    queue->event_head = node;
    if (queue->event_tail == NULL) {
        queue->event_tail = node;
    }
}

static SlotEventNode *pop_event_head_locked(TemporalBloodSlotEventQueue *queue) {
    SlotEventNode *node = queue->event_head;
    if (node == NULL) {
        return NULL;
    }
    queue->event_head = node->next;
    if (queue->event_head == NULL) {
        queue->event_tail = NULL;
    }
    node->next = NULL;
    return node;
}

static SlotEventNode *unlink_event_locked(
    TemporalBloodSlotEventQueue *queue,
    uint8_t event_kind,
    uint64_t request_id
) {
    SlotEventNode *prev = NULL;
    SlotEventNode *cur = queue->event_head;
    while (cur != NULL) {
        if (cur->event_kind == event_kind && cur->request_id == request_id) {
            if (prev == NULL) {
                queue->event_head = cur->next;
            } else {
                prev->next = cur->next;
            }
            if (queue->event_tail == cur) {
                queue->event_tail = prev;
            }
            cur->next = NULL;
            return cur;
        }
        prev = cur;
        cur = cur->next;
    }
    return NULL;
}

static SlotReserveEntry *find_active_by_ctx_locked(
    TemporalBloodSlotEventQueue *queue,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
    SlotReserveEntry **out_prev
) {
    SlotReserveEntry *prev = NULL;
    SlotReserveEntry *cur = queue->active_head;
    while (cur != NULL) {
        if (cur->completion_ctx == completion_ctx) {
            if (out_prev != NULL) {
                *out_prev = prev;
            }
            return cur;
        }
        prev = cur;
        cur = cur->next;
    }
    return NULL;
}

static SlotReserveEntry *find_active_by_req_locked(
    TemporalBloodSlotEventQueue *queue,
    uint64_t request_id,
    SlotReserveEntry **out_prev
) {
    SlotReserveEntry *prev = NULL;
    SlotReserveEntry *cur = queue->active_head;
    while (cur != NULL) {
        if (cur->request_id == request_id) {
            if (out_prev != NULL) {
                *out_prev = prev;
            }
            return cur;
        }
        prev = cur;
        cur = cur->next;
    }
    return NULL;
}

static void unlink_active_locked(
    TemporalBloodSlotEventQueue *queue,
    SlotReserveEntry *prev,
    SlotReserveEntry *entry
) {
    if (prev == NULL) {
        queue->active_head = entry->next;
    } else {
        prev->next = entry->next;
    }
    entry->next = NULL;
}

static SlotEarlyCancel *unlink_early_cancel_locked(
    TemporalBloodSlotEventQueue *queue,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
) {
    SlotEarlyCancel *prev = NULL;
    SlotEarlyCancel *cur = queue->early_cancel_head;
    while (cur != NULL) {
        if (cur->completion_ctx == completion_ctx) {
            if (prev == NULL) {
                queue->early_cancel_head = cur->next;
            } else {
                prev->next = cur->next;
            }
            cur->next = NULL;
            return cur;
        }
        prev = cur;
        cur = cur->next;
    }
    return NULL;
}

static bool has_early_cancel_locked(
    const TemporalBloodSlotEventQueue *queue,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
) {
    const SlotEarlyCancel *cur = queue->early_cancel_head;
    while (cur != NULL) {
        if (cur->completion_ctx == completion_ctx) {
            return true;
        }
        cur = cur->next;
    }
    return false;
}

static void record_finalized_locked(
    TemporalBloodSlotEventQueue *queue,
    uint64_t request_id,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
    SlotFinalizedOutcome outcome,
    bool refund_signaled
) {
    SlotRecentFinalized *slot = &queue->recent[queue->recent_cursor];
    slot->request_id = request_id;
    slot->completion_ctx = completion_ctx;
    slot->outcome = outcome;
    slot->refund_signaled = refund_signaled;
    queue->recent_cursor = (queue->recent_cursor + 1u) % TEMPORAL_BLOOD_SLOT_RECENT_CAP;
}

static SlotRecentFinalized *find_recent_by_req_locked(
    TemporalBloodSlotEventQueue *queue,
    uint64_t request_id
) {
    if (request_id == 0u) {
        return NULL;
    }
    for (size_t i = 0; i < TEMPORAL_BLOOD_SLOT_RECENT_CAP; i++) {
        if (queue->recent[i].outcome != SLOT_FINALIZED_NONE
            && queue->recent[i].request_id == request_id) {
            return &queue->recent[i];
        }
    }
    return NULL;
}

static bool has_recent_ctx_locked(
    const TemporalBloodSlotEventQueue *queue,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
) {
    for (size_t i = 0; i < TEMPORAL_BLOOD_SLOT_RECENT_CAP; i++) {
        if (queue->recent[i].outcome != SLOT_FINALIZED_NONE
            && queue->recent[i].completion_ctx == completion_ctx) {
            return true;
        }
    }
    return false;
}

static void clear_recent_ctx_locked(
    TemporalBloodSlotEventQueue *queue,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
) {
    for (size_t i = 0; i < TEMPORAL_BLOOD_SLOT_RECENT_CAP; i++) {
        if (queue->recent[i].completion_ctx == completion_ctx) {
            /* Keep request_id/outcome intact for ABA-safe late slot_reply classification. */
            queue->recent[i].completion_ctx = NULL;
        }
    }
}

/* --------------------------------------------------------------------------
 * Lock-free delivery helper with re-queue on abandoned receiver
 * -------------------------------------------------------------------------- */

static void deliver_event_node(
    TemporalBloodSlotEventQueue *queue,
    uint64_t box_id,
    SlotEventNode *node
) {
    uint8_t delivered = 0u;
    if (queue->ops.deliver_poll != NULL) {
        delivered = queue->ops.deliver_poll(box_id, 1u, node->data, node->len);
    }
    if (delivered != 0u) {
        slot_dealloc(queue, node);
        return;
    }

    /* Receiver disappeared: re-queue to head unless closed or canceled reserve. */
    SlotEventNode *stale_cancel = NULL;
    bool drop = false;
    pthread_mutex_lock(&queue->mu);
    if (queue->shutdown) {
        drop = true;
    } else if (node->event_kind == TEMPORAL_BLOOD_SLOT_EVENT_RESERVE
               && find_active_by_req_locked(queue, node->request_id, NULL) == NULL) {
        drop = true;
        stale_cancel = unlink_event_locked(
            queue, TEMPORAL_BLOOD_SLOT_EVENT_CANCEL, node->request_id
        );
    } else {
        push_event_head_locked(queue, node);
    }
    pthread_mutex_unlock(&queue->mu);

    if (drop) {
        slot_dealloc(queue, node);
    }
    if (stale_cancel != NULL) {
        slot_dealloc(queue, stale_cancel);
    }
}

static void enqueue_and_maybe_dispatch(
    TemporalBloodSlotEventQueue *queue,
    SlotEventNode *node
) {
    uint64_t wake_box_id = 0u;
    SlotEventNode *to_deliver = NULL;
    bool discard = false;

    pthread_mutex_lock(&queue->mu);
    if (queue->shutdown) {
        discard = true;
    } else {
        push_event_tail_locked(queue, node);
        if (queue->has_waiter) {
            wake_box_id = queue->waiter_box_id;
            queue->has_waiter = false;
            to_deliver = pop_event_head_locked(queue);
        }
    }
    pthread_mutex_unlock(&queue->mu);

    if (discard) {
        slot_dealloc(queue, node);
        return;
    }
    if (to_deliver != NULL) {
        deliver_event_node(queue, wake_box_id, to_deliver);
    }
}

/* --------------------------------------------------------------------------
 * Public lifecycle API
 * -------------------------------------------------------------------------- */

TemporalBloodSlotEventQueue *temporal_blood_slot_queue_new(
    const TemporalBloodSlotEventOps *ops
) {
    if (ops == NULL || ops->complete_reserve == NULL
        || ops->complete_cancel_reserve == NULL || ops->deliver_poll == NULL) {
        return NULL;
    }

    size_t size = sizeof(TemporalBloodSlotEventQueue);
    TemporalBloodSlotEventQueue *queue = (TemporalBloodSlotEventQueue *)(
        (ops->alloc != NULL) ? ops->alloc(size) : malloc(size)
    );
    if (queue == NULL) {
        return NULL;
    }
    memset(queue, 0, size);
    queue->ops = *ops;

    if (pthread_mutex_init(&queue->mu, NULL) != 0) {
        slot_dealloc(queue, queue);
        return NULL;
    }
    atomic_init(&queue->refs, 1u);
    queue->next_request_id = 1u;
    return queue;
}

void temporal_blood_slot_queue_retain(TemporalBloodSlotEventQueue *queue) {
    if (queue != NULL) {
        atomic_fetch_add_explicit(&queue->refs, 1u, memory_order_relaxed);
    }
}

void temporal_blood_slot_queue_release(TemporalBloodSlotEventQueue *queue) {
    if (queue == NULL) {
        return;
    }
    if (atomic_fetch_sub_explicit(&queue->refs, 1u, memory_order_acq_rel) == 1u) {
        SlotEventNode *ev = queue->event_head;
        while (ev != NULL) {
            SlotEventNode *next = ev->next;
            slot_dealloc(queue, ev);
            ev = next;
        }
        SlotReserveEntry *entry = queue->active_head;
        while (entry != NULL) {
            SlotReserveEntry *next = entry->next;
            slot_dealloc(queue, entry);
            entry = next;
        }
        SlotEarlyCancel *ec = queue->early_cancel_head;
        while (ec != NULL) {
            SlotEarlyCancel *next = ec->next;
            slot_dealloc(queue, ec);
            ec = next;
        }
        pthread_mutex_destroy(&queue->mu);
        void (*dealloc_fn)(void *) = queue->ops.dealloc;
        if (dealloc_fn != NULL) {
            dealloc_fn(queue);
        } else {
            free(queue);
        }
    }
}

void temporal_blood_slot_queue_shutdown(TemporalBloodSlotEventQueue *queue) {
    if (queue == NULL) {
        return;
    }
    temporal_blood_slot_queue_retain(queue);

    bool wake_waiter = false;
    uint64_t waiter_box_id = 0u;
    pthread_mutex_lock(&queue->mu);
    queue->shutdown = true;
    if (queue->has_waiter) {
        wake_waiter = true;
        waiter_box_id = queue->waiter_box_id;
        queue->has_waiter = false;
    }
    pthread_mutex_unlock(&queue->mu);

    if (wake_waiter && queue->ops.deliver_poll != NULL) {
        (void)queue->ops.deliver_poll(waiter_box_id, 2u, NULL, 0u);
    }

    temporal_blood_slot_queue_release(queue);
}

TemporalBloodSlotRoute *temporal_blood_slot_route_new(
    TemporalBloodSlotEventQueue *queue,
    uint8_t slot_kind,
    const uint8_t *supplier_name,
    size_t supplier_name_len,
    bool report_available_slots
) {
    if (queue == NULL) {
        return NULL;
    }
    if (supplier_name_len > (size_t)UINT32_MAX) {
        return NULL;
    }

    TemporalBloodSlotRoute *route =
        (TemporalBloodSlotRoute *)slot_alloc_zeroed(queue, sizeof(TemporalBloodSlotRoute));
    if (route == NULL) {
        return NULL;
    }

    size_t name_alloc = 0;
    if (!checked_add_size(supplier_name_len, 1u, &name_alloc)) {
        slot_dealloc(queue, route);
        return NULL;
    }
    char *name_copy = (char *)slot_alloc(queue, name_alloc);
    if (name_copy == NULL) {
        slot_dealloc(queue, route);
        return NULL;
    }
    if (supplier_name != NULL && supplier_name_len > 0) {
        memcpy(name_copy, supplier_name, supplier_name_len);
    }
    name_copy[supplier_name_len] = '\0';

    temporal_blood_slot_queue_retain(queue);
    route->queue = queue;
    route->slot_kind = slot_kind;
    route->report_available_slots = report_available_slots;
    route->supplier_name = name_copy;
    route->supplier_name_len = supplier_name_len;
    return route;
}

void temporal_blood_slot_route_free(TemporalBloodSlotRoute *route) {
    if (route == NULL) {
        return;
    }
    TemporalBloodSlotEventQueue *queue = route->queue;
    slot_dealloc(queue, route->supplier_name);
    slot_dealloc(queue, route);
    temporal_blood_slot_queue_release(queue);
}

/* --------------------------------------------------------------------------
 * Core custom slot supplier callbacks (bound queue mode)
 * -------------------------------------------------------------------------- */

void temporal_blood_slot_events_reserve(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReserveCtx *ctx,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
) {
    if (route == NULL || route->queue == NULL || completion_ctx == NULL) {
        return;
    }
    TemporalBloodSlotEventQueue *queue = route->queue;
    temporal_blood_slot_queue_retain(queue);

    /* Deep-copy all borrowed bytes before returning from the callback. */
    SlotEventNode *node = encode_reserve_event(route, ctx);
    SlotReserveEntry *entry =
        (SlotReserveEntry *)slot_alloc_zeroed(queue, sizeof(SlotReserveEntry));

    bool complete_early_cancel = false;
    bool discard_node = false;
    bool discard_entry = false;
    uint64_t wake_box_id = 0u;
    SlotEventNode *to_deliver = NULL;

    pthread_mutex_lock(&queue->mu);

    SlotEarlyCancel *early = unlink_early_cancel_locked(queue, completion_ctx);
    if (early != NULL) {
        /*
         * Cancel arrived before reserve acquired the lock: suppress delivery
         * and acknowledge cancellation exactly once outside the lock.
         */
        record_finalized_locked(queue, 0u, completion_ctx, SLOT_FINALIZED_CANCELED, true);
        slot_dealloc(queue, early);
        complete_early_cancel = true;
        discard_node = true;
        discard_entry = true;
    } else if (entry == NULL) {
        /* Never manufacture Core cancellation on allocation failure. */
        queue->alloc_failures += 1u;
        discard_node = true;
    } else {
        /* New reservation may reuse a previously freed completion_ctx address. */
        clear_recent_ctx_locked(queue, completion_ctx);

        uint64_t request_id = next_nonzero_request_id_locked(queue);
        entry->request_id = request_id;
        entry->slot_kind = (ctx != NULL)
            ? map_slot_kind_type(ctx->slot_type, route->slot_kind)
            : route->slot_kind;
        entry->completion_ctx = completion_ctx;
        entry->state = SLOT_RESERVE_PENDING;
        entry->refund_signaled = false;
        entry->next = queue->active_head;
        queue->active_head = entry;

        if (node == NULL) {
            queue->alloc_failures += 1u;
        } else if (queue->shutdown) {
            discard_node = true;
        } else {
            node->request_id = request_id;
            write_u64_le(node->data + 4, request_id);
            push_event_tail_locked(queue, node);
            node = NULL; /* owned by queue */
            if (queue->has_waiter) {
                wake_box_id = queue->waiter_box_id;
                queue->has_waiter = false;
                to_deliver = pop_event_head_locked(queue);
            }
        }
    }

    pthread_mutex_unlock(&queue->mu);

    if (discard_node && node != NULL) {
        slot_dealloc(queue, node);
    }
    if (discard_entry && entry != NULL) {
        slot_dealloc(queue, entry);
    }
    if (complete_early_cancel) {
        (void)queue->ops.complete_cancel_reserve(completion_ctx);
    } else if (to_deliver != NULL) {
        deliver_event_node(queue, wake_box_id, to_deliver);
    }

    temporal_blood_slot_queue_release(queue);
}

void temporal_blood_slot_events_cancel_reserve(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
) {
    if (route == NULL || route->queue == NULL || completion_ctx == NULL) {
        return;
    }
    TemporalBloodSlotEventQueue *queue = route->queue;
    temporal_blood_slot_queue_retain(queue);

    bool complete_cancel = false;
    SlotReserveEntry *freed_entry = NULL;
    SlotEventNode *suppressed_reserve = NULL;
    SlotEventNode *cancel_node = NULL;
    uint64_t emit_cancel_req_id = 0u;
    uint8_t emit_cancel_kind = route->slot_kind;
    bool need_cancel_event = false;

    /* Pre-allocate an early-cancel node only if we end up needing it? Better:
     * allocate outside lock only after inspecting state? No, allocate cancel
     * node on demand while unlocked (after releasing mu) before enqueueing. */
    pthread_mutex_lock(&queue->mu);

    SlotReserveEntry *prev = NULL;
    SlotReserveEntry *entry = find_active_by_ctx_locked(queue, completion_ctx, &prev);
    if (entry != NULL) {
        switch (entry->state) {
            case SLOT_RESERVE_PENDING:
                suppressed_reserve = unlink_event_locked(
                    queue, TEMPORAL_BLOOD_SLOT_EVENT_RESERVE, entry->request_id
                );
                if (suppressed_reserve == NULL && !queue->shutdown) {
                    need_cancel_event = true;
                    emit_cancel_req_id = entry->request_id;
                    emit_cancel_kind = entry->slot_kind;
                }
                unlink_active_locked(queue, prev, entry);
                record_finalized_locked(
                    queue,
                    entry->request_id,
                    completion_ctx,
                    SLOT_FINALIZED_CANCELED,
                    false
                );
                freed_entry = entry;
                complete_cancel = true;
                break;

            case SLOT_RESERVE_COMPLETING:
                /* Granting thread owns terminal reconciliation. */
                entry->state = SLOT_RESERVE_CANCEL_OBSERVED_WHILE_COMPLETING;
                break;

            case SLOT_RESERVE_CANCEL_OBSERVED_WHILE_COMPLETING:
                /* Duplicate cancel while completing: ignore safely. */
                break;

            case SLOT_RESERVE_AWAITING_CANCEL_CALLBACK:
                /* complete_reserve already returned false; finalize now. */
                unlink_active_locked(queue, prev, entry);
                record_finalized_locked(
                    queue,
                    entry->request_id,
                    completion_ctx,
                    SLOT_FINALIZED_CANCELED,
                    entry->refund_signaled
                );
                freed_entry = entry;
                complete_cancel = true;
                break;
        }
    } else if (has_recent_ctx_locked(queue, completion_ctx)
               || has_early_cancel_locked(queue, completion_ctx)) {
        /* Duplicate cancellation for an already-finalized or early-canceled ctx. */
    } else {
        SlotEarlyCancel *early =
            (SlotEarlyCancel *)slot_alloc_zeroed(queue, sizeof(SlotEarlyCancel));
        if (early != NULL) {
            early->completion_ctx = completion_ctx;
            early->next = queue->early_cancel_head;
            queue->early_cancel_head = early;
        } else {
            queue->alloc_failures += 1u;
        }
    }

    pthread_mutex_unlock(&queue->mu);

    if (suppressed_reserve != NULL) {
        slot_dealloc(queue, suppressed_reserve);
    }
    if (need_cancel_event) {
        cancel_node = encode_cancel_event(
            queue,
            emit_cancel_kind,
            (const uint8_t *)route->supplier_name,
            route->supplier_name_len,
            emit_cancel_req_id
        );
        if (cancel_node == NULL) {
            pthread_mutex_lock(&queue->mu);
            queue->alloc_failures += 1u;
            pthread_mutex_unlock(&queue->mu);
        }
    }

    if (complete_cancel) {
        (void)queue->ops.complete_cancel_reserve(completion_ctx);
    }
    if (freed_entry != NULL) {
        slot_dealloc(queue, freed_entry);
    }
    if (cancel_node != NULL) {
        enqueue_and_maybe_dispatch(queue, cancel_node);
    }

    temporal_blood_slot_queue_release(queue);
}

uintptr_t temporal_blood_slot_events_try_reserve(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReserveCtx *ctx
) {
    (void)route;
    (void)ctx;
    /* Bound suppliers never block Tokio or allocate permits without a policy cache. */
    return 0u;
}

void temporal_blood_slot_events_mark_used(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotMarkUsedCtx *ctx
) {
    if (route == NULL || route->queue == NULL || ctx == NULL) {
        return;
    }
    TemporalBloodSlotEventQueue *queue = route->queue;
    temporal_blood_slot_queue_retain(queue);

    SlotEventNode *node = encode_info_event(
        route,
        TEMPORAL_BLOOD_SLOT_EVENT_MARK_USED,
        &ctx->slot_info,
        (uint64_t)ctx->slot_permit
    );
    if (node != NULL) {
        enqueue_and_maybe_dispatch(queue, node);
    } else {
        pthread_mutex_lock(&queue->mu);
        queue->alloc_failures += 1u;
        pthread_mutex_unlock(&queue->mu);
    }

    temporal_blood_slot_queue_release(queue);
}

void temporal_blood_slot_events_release(
    TemporalBloodSlotRoute *route,
    const struct TemporalCoreSlotReleaseCtx *ctx
) {
    if (route == NULL || route->queue == NULL || ctx == NULL) {
        return;
    }
    TemporalBloodSlotEventQueue *queue = route->queue;
    temporal_blood_slot_queue_retain(queue);

    /* ctx->slot_info is nullable when Core drops a granted reservation future. */
    SlotEventNode *node = encode_info_event(
        route,
        TEMPORAL_BLOOD_SLOT_EVENT_RELEASE,
        ctx->slot_info,
        (uint64_t)ctx->slot_permit
    );
    if (node != NULL) {
        enqueue_and_maybe_dispatch(queue, node);
    } else {
        pthread_mutex_lock(&queue->mu);
        queue->alloc_failures += 1u;
        pthread_mutex_unlock(&queue->mu);
    }

    temporal_blood_slot_queue_release(queue);
}

bool temporal_blood_slot_events_available_slots(
    TemporalBloodSlotRoute *route,
    uintptr_t *available_slots
) {
    (void)available_slots;
    if (route == NULL || !route->report_available_slots) {
        return false;
    }
    /* No cached policy snapshot exists until dispatcher integration lands. */
    return false;
}

/* --------------------------------------------------------------------------
 * Blood-side poll and reply API
 * -------------------------------------------------------------------------- */

void temporal_blood_slot_events_next(
    TemporalBloodSlotEventQueue *queue,
    uint64_t box_id
) {
    if (queue == NULL) {
        return;
    }
    temporal_blood_slot_queue_retain(queue);

    bool send_shutdown = false;
    bool send_competing_err = false;
    SlotEventNode *to_deliver = NULL;
    SlotEventNode *discard_head = NULL;
    SlotEventNode *discard_tail = NULL;

    pthread_mutex_lock(&queue->mu);
    if (queue->shutdown) {
        /* Drain remaining RELEASE/CANCEL/MARK_USED nodes; discard queued RESERVE nodes. */
        while (queue->event_head != NULL) {
            SlotEventNode *candidate = pop_event_head_locked(queue);
            if (candidate->event_kind != TEMPORAL_BLOOD_SLOT_EVENT_RESERVE) {
                to_deliver = candidate;
                break;
            }
            if (discard_head == NULL) {
                discard_head = candidate;
            } else {
                discard_tail->next = candidate;
            }
            discard_tail = candidate;
        }
        if (to_deliver == NULL) {
            send_shutdown = true;
        }
    } else if (queue->event_head != NULL) {
        to_deliver = pop_event_head_locked(queue);
    } else if (queue->has_waiter) {
        send_competing_err = true;
    } else {
        queue->has_waiter = true;
        queue->waiter_box_id = box_id;
    }
    pthread_mutex_unlock(&queue->mu);

    while (discard_head != NULL) {
        SlotEventNode *next = discard_head->next;
        slot_dealloc(queue, discard_head);
        discard_head = next;
    }

    if (send_shutdown) {
        (void)queue->ops.deliver_poll(box_id, 2u, NULL, 0u);
    } else if (send_competing_err) {
        static const char kErr[] = "slot_next waiter already registered";
        (void)queue->ops.deliver_poll(box_id, 0u, (const uint8_t *)kErr, sizeof(kErr) - 1u);
    } else if (to_deliver != NULL) {
        deliver_event_node(queue, box_id, to_deliver);
    }

    temporal_blood_slot_queue_release(queue);
}

uint8_t temporal_blood_slot_events_reply(
    TemporalBloodSlotEventQueue *queue,
    uint64_t request_id,
    uint64_t permit_id
) {
    if (queue == NULL || request_id == 0u || permit_id == 0u) {
        return TEMPORAL_BLOOD_SLOT_REPLY_INVALID;
    }
    temporal_blood_slot_queue_retain(queue);

    const struct TemporalCoreSlotReserveCompletionCtx *cctx = NULL;
    uint8_t immediate_status = TEMPORAL_BLOOD_SLOT_REPLY_INVALID;
    bool run_complete = false;

    pthread_mutex_lock(&queue->mu);
    SlotReserveEntry *entry = find_active_by_req_locked(queue, request_id, NULL);
    if (entry == NULL) {
        SlotRecentFinalized *recent = find_recent_by_req_locked(queue, request_id);
        if (recent != NULL && recent->outcome == SLOT_FINALIZED_CANCELED
            && !recent->refund_signaled) {
            recent->refund_signaled = true;
            immediate_status = TEMPORAL_BLOOD_SLOT_REPLY_CANCELED;
        } else {
            immediate_status = TEMPORAL_BLOOD_SLOT_REPLY_INVALID;
        }
    } else if (entry->state != SLOT_RESERVE_PENDING) {
        immediate_status = TEMPORAL_BLOOD_SLOT_REPLY_INVALID;
    } else if (queue->shutdown) {
        if (!entry->refund_signaled) {
            entry->refund_signaled = true;
            immediate_status = TEMPORAL_BLOOD_SLOT_REPLY_WORKER_CLOSED;
        } else {
            immediate_status = TEMPORAL_BLOOD_SLOT_REPLY_INVALID;
        }
    } else {
        entry->state = SLOT_RESERVE_COMPLETING;
        cctx = entry->completion_ctx;
        run_complete = true;
    }
    pthread_mutex_unlock(&queue->mu);

    if (!run_complete) {
        temporal_blood_slot_queue_release(queue);
        return immediate_status;
    }

    /* Call Core completion outside queue->mu. */
    bool completed = queue->ops.complete_reserve(cctx, (uintptr_t)permit_id);

    bool call_cancel_ack = false;
    SlotReserveEntry *freed_entry = NULL;
    uint8_t result = TEMPORAL_BLOOD_SLOT_REPLY_INVALID;

    pthread_mutex_lock(&queue->mu);
    SlotReserveEntry *prev = NULL;
    entry = find_active_by_req_locked(queue, request_id, &prev);
    if (entry == NULL || entry->completion_ctx != cctx) {
        /* Should never happen: COMPLETING entries are owned by this thread. */
        pthread_mutex_unlock(&queue->mu);
        temporal_blood_slot_queue_release(queue);
        return TEMPORAL_BLOOD_SLOT_REPLY_INVALID;
    }

    if (completed) {
        /* Core accepted the grant and owns freeing completion_ctx. */
        unlink_active_locked(queue, prev, entry);
        record_finalized_locked(queue, request_id, cctx, SLOT_FINALIZED_GRANTED, false);
        freed_entry = entry;
        result = TEMPORAL_BLOOD_SLOT_REPLY_ACCEPTED;
    } else if (entry->state == SLOT_RESERVE_CANCEL_OBSERVED_WHILE_COMPLETING) {
        /* Both false completion and cancel_reserve callback were observed. */
        unlink_active_locked(queue, prev, entry);
        record_finalized_locked(queue, request_id, cctx, SLOT_FINALIZED_CANCELED, true);
        freed_entry = entry;
        call_cancel_ack = true;
        result = TEMPORAL_BLOOD_SLOT_REPLY_CANCELED;
    } else {
        /* Wait for cancel_reserve callback before acknowledging cancellation. */
        entry->state = SLOT_RESERVE_AWAITING_CANCEL_CALLBACK;
        entry->refund_signaled = true;
        result = TEMPORAL_BLOOD_SLOT_REPLY_CANCELED;
    }
    pthread_mutex_unlock(&queue->mu);

    if (call_cancel_ack) {
        (void)queue->ops.complete_cancel_reserve(cctx);
    }
    if (freed_entry != NULL) {
        slot_dealloc(queue, freed_entry);
    }

    temporal_blood_slot_queue_release(queue);
    return result;
}

void temporal_blood_slot_queue_stats(
    TemporalBloodSlotEventQueue *queue,
    TemporalBloodSlotQueueStats *out
) {
    if (out == NULL) {
        return;
    }
    memset(out, 0, sizeof(*out));
    if (queue == NULL) {
        return;
    }
    pthread_mutex_lock(&queue->mu);
    for (const SlotReserveEntry *e = queue->active_head; e != NULL; e = e->next) {
        out->active_reservations += 1u;
    }
    for (const SlotEventNode *n = queue->event_head; n != NULL; n = n->next) {
        out->queued_events += 1u;
    }
    for (const SlotEarlyCancel *ec = queue->early_cancel_head; ec != NULL; ec = ec->next) {
        out->early_cancels += 1u;
    }
    out->alloc_failures = queue->alloc_failures;
    out->has_waiter = queue->has_waiter;
    out->shutdown = queue->shutdown;
    pthread_mutex_unlock(&queue->mu);
}
