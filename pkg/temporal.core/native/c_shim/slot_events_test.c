#define _POSIX_C_SOURCE 200809L

#include "slot_events.h"

#include <assert.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* --------------------------------------------------------------------------
 * Minimal fake completion context & binary event decoder
 * -------------------------------------------------------------------------- */

struct TemporalCoreSlotReserveCompletionCtx {
    uint64_t token;
    _Atomic int grant_calls;
    _Atomic int cancel_calls;
    _Atomic bool freed;
};

typedef struct DecodedEvent {
    uint8_t version;
    uint8_t event;
    uint8_t slot_kind;
    uint8_t flags;
    uint64_t request_id;
    uint64_t permit_id;
    char supplier_name[128];
    char str1[128];
    char str2[128];
    char str3[128];
} DecodedEvent;

static uint32_t read_u32_le(const uint8_t *p) {
    return (uint32_t)p[0]
         | ((uint32_t)p[1] << 8)
         | ((uint32_t)p[2] << 16)
         | ((uint32_t)p[3] << 24);
}

static uint64_t read_u64_le(const uint8_t *p) {
    return (uint64_t)p[0]
         | ((uint64_t)p[1] << 8)
         | ((uint64_t)p[2] << 16)
         | ((uint64_t)p[3] << 24)
         | ((uint64_t)p[4] << 32)
         | ((uint64_t)p[5] << 40)
         | ((uint64_t)p[6] << 48)
         | ((uint64_t)p[7] << 56);
}

static bool read_str(const uint8_t *data, size_t len, size_t *pos, char *out, size_t cap) {
    if (len - *pos < 4) {
        return false;
    }
    uint32_t slen = read_u32_le(data + *pos);
    *pos += 4;
    if ((size_t)slen > len - *pos || (size_t)slen + 1 > cap) {
        return false;
    }
    if (slen > 0) {
        memcpy(out, data + *pos, slen);
    }
    out[slen] = '\0';
    *pos += slen;
    return true;
}

static DecodedEvent decode_event(const uint8_t *data, size_t len) {
    DecodedEvent ev;
    memset(&ev, 0, sizeof(ev));
    assert(len >= 24);
    ev.version = data[0];
    ev.event = data[1];
    ev.slot_kind = data[2];
    ev.flags = data[3];
    ev.request_id = read_u64_le(data + 4);
    ev.permit_id = read_u64_le(data + 12);
    size_t pos = 20;
    assert(read_str(data, len, &pos, ev.supplier_name, sizeof(ev.supplier_name)));
    if (ev.event == TEMPORAL_BLOOD_SLOT_EVENT_RESERVE) {
        assert(read_str(data, len, &pos, ev.str1, sizeof(ev.str1))); /* task_queue */
        assert(read_str(data, len, &pos, ev.str2, sizeof(ev.str2))); /* worker_identity */
        assert(read_str(data, len, &pos, ev.str3, sizeof(ev.str3))); /* worker_build_id */
    } else if (ev.event == TEMPORAL_BLOOD_SLOT_EVENT_CANCEL) {
        /* no tail */
    } else if (ev.event == TEMPORAL_BLOOD_SLOT_EVENT_MARK_USED
               || ev.event == TEMPORAL_BLOOD_SLOT_EVENT_RELEASE) {
        if ((ev.flags & TEMPORAL_BLOOD_SLOT_FLAG_HAS_SLOT_INFO) != 0) {
            assert(read_str(data, len, &pos, ev.str1, sizeof(ev.str1)));
            if (ev.slot_kind == TEMPORAL_BLOOD_SLOT_KIND_NEXUS) {
                assert(read_str(data, len, &pos, ev.str2, sizeof(ev.str2)));
            }
        }
    } else {
        assert(false && "unknown event kind");
    }
    assert(pos == len);
    return ev;
}

/* --------------------------------------------------------------------------
 * Global fake harness state (reset between tests)
 * -------------------------------------------------------------------------- */

typedef struct PollRecord {
    bool received;
    uint64_t box_id;
    uint8_t code;
    uint8_t *bytes;
    size_t len;
} PollRecord;

typedef struct Harness {
    pthread_mutex_t mu;
    pthread_cond_t cv;

    TemporalBloodSlotEventQueue *active_queue; /* for lock-free re-entrancy checks */

    /* Allocation tracking & OOM injection */
    _Atomic int64_t live_allocs;
    _Atomic int64_t fail_alloc_at; /* 0 = disabled, >0 = fail on Nth alloc */
    _Atomic int64_t alloc_seq;

    /* Core completion controls */
    _Atomic int total_grant_calls;
    _Atomic int total_cancel_calls;
    bool next_grant_returns;
    bool pause_in_grant;
    bool in_grant_entered;
    bool release_grant;
    bool pause_in_deliver;
    bool in_deliver_entered;
    bool release_deliver;

    /* Poll delivery controls */
    bool reject_next_deliver;
    PollRecord polls[64];
    size_t poll_count;
} Harness;

static Harness g_h;

static void *test_alloc(size_t size) {
    int64_t seq = atomic_fetch_add(&g_h.alloc_seq, 1) + 1;
    int64_t target = atomic_load(&g_h.fail_alloc_at);
    if (target > 0 && seq == target) {
        return NULL;
    }
    void *ptr = malloc(size);
    if (ptr != NULL) {
        atomic_fetch_add(&g_h.live_allocs, 1);
    }
    return ptr;
}

static void test_dealloc(void *ptr) {
    if (ptr != NULL) {
        atomic_fetch_sub(&g_h.live_allocs, 1);
        free(ptr);
    }
}

static void harness_reset(void) {
    for (size_t i = 0; i < 64; i++) {
        free(g_h.polls[i].bytes);
        g_h.polls[i].bytes = NULL;
    }
    memset(g_h.polls, 0, sizeof(g_h.polls));
    g_h.poll_count = 0;
    g_h.active_queue = NULL;
    atomic_store(&g_h.live_allocs, 0);
    atomic_store(&g_h.fail_alloc_at, 0);
    atomic_store(&g_h.alloc_seq, 0);
    atomic_store(&g_h.total_grant_calls, 0);
    atomic_store(&g_h.total_cancel_calls, 0);
    g_h.next_grant_returns = true;
    g_h.pause_in_grant = false;
    g_h.in_grant_entered = false;
    g_h.release_grant = false;
    g_h.pause_in_deliver = false;
    g_h.in_deliver_entered = false;
    g_h.release_deliver = false;
    g_h.reject_next_deliver = false;
}

static void assert_no_lock_held(void) {
    TemporalBloodSlotEventQueue *q = g_h.active_queue;
    if (q != NULL) {
        TemporalBloodSlotQueueStats st;
        temporal_blood_slot_queue_stats(q, &st);
    }
}

static bool fake_complete_reserve(
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx,
    uintptr_t permit_id
) {
    (void)permit_id;
    assert(completion_ctx != NULL);
    /* Verify queue->mu is NOT held during completion callback. */
    assert_no_lock_held();

    struct TemporalCoreSlotReserveCompletionCtx *mut =
        (struct TemporalCoreSlotReserveCompletionCtx *)completion_ctx;
    assert(!atomic_load(&mut->freed));
    atomic_fetch_add(&mut->grant_calls, 1);
    atomic_fetch_add(&g_h.total_grant_calls, 1);

    pthread_mutex_lock(&g_h.mu);
    if (g_h.pause_in_grant) {
        g_h.in_grant_entered = true;
        pthread_cond_broadcast(&g_h.cv);
        while (!g_h.release_grant) {
            pthread_cond_wait(&g_h.cv, &g_h.mu);
        }
    }
    bool ret = g_h.next_grant_returns;
    pthread_mutex_unlock(&g_h.mu);

    if (ret) {
        atomic_store(&mut->freed, true);
    }
    return ret;
}

static bool fake_complete_cancel_reserve(
    const struct TemporalCoreSlotReserveCompletionCtx *completion_ctx
) {
    assert(completion_ctx != NULL);
    assert_no_lock_held();

    struct TemporalCoreSlotReserveCompletionCtx *mut =
        (struct TemporalCoreSlotReserveCompletionCtx *)completion_ctx;
    assert(!atomic_load(&mut->freed));
    int calls = atomic_fetch_add(&mut->cancel_calls, 1) + 1;
    assert(calls == 1 && "duplicate complete_async_cancel_reserve detected!");
    atomic_fetch_add(&g_h.total_cancel_calls, 1);
    atomic_store(&mut->freed, true);
    return true;
}

static uint8_t fake_deliver_poll(
    uint64_t box_id,
    uint8_t code,
    const uint8_t *data,
    size_t len
) {
    assert_no_lock_held();

    pthread_mutex_lock(&g_h.mu);
    if (g_h.pause_in_deliver) {
        g_h.in_deliver_entered = true;
        pthread_cond_broadcast(&g_h.cv);
        while (!g_h.release_deliver) {
            pthread_cond_wait(&g_h.cv, &g_h.mu);
        }
    }
    if (g_h.reject_next_deliver) {
        g_h.reject_next_deliver = false;
        pthread_mutex_unlock(&g_h.mu);
        return 0u;
    }
    assert(g_h.poll_count < 64);
    PollRecord *rec = &g_h.polls[g_h.poll_count++];
    rec->received = true;
    rec->box_id = box_id;
    rec->code = code;
    rec->len = len;
    if (data != NULL && len > 0) {
        rec->bytes = (uint8_t *)malloc(len);
        assert(rec->bytes != NULL);
        memcpy(rec->bytes, data, len);
    } else {
        rec->bytes = NULL;
    }
    pthread_cond_broadcast(&g_h.cv);
    pthread_mutex_unlock(&g_h.mu);
    return 1u;
}

static TemporalBloodSlotEventOps make_ops(void) {
    TemporalBloodSlotEventOps ops;
    ops.complete_reserve = fake_complete_reserve;
    ops.complete_cancel_reserve = fake_complete_cancel_reserve;
    ops.deliver_poll = fake_deliver_poll;
    ops.alloc = test_alloc;
    ops.dealloc = test_dealloc;
    return ops;
}

static struct TemporalCoreSlotReserveCompletionCtx *make_ctx(uint64_t token) {
    struct TemporalCoreSlotReserveCompletionCtx *ctx =
        (struct TemporalCoreSlotReserveCompletionCtx *)calloc(1, sizeof(*ctx));
    assert(ctx != NULL);
    ctx->token = token;
    atomic_init(&ctx->grant_calls, 0);
    atomic_init(&ctx->cancel_calls, 0);
    atomic_init(&ctx->freed, false);
    return ctx;
}

static TemporalCoreByteArrayRef ref_str(const char *s) {
    TemporalCoreByteArrayRef r;
    r.data = (const uint8_t *)s;
    r.size = strlen(s);
    return r;
}

static PollRecord *pop_last_poll(size_t idx) {
    pthread_mutex_lock(&g_h.mu);
    assert(idx < g_h.poll_count);
    PollRecord *r = &g_h.polls[idx];
    pthread_mutex_unlock(&g_h.mu);
    return r;
}

/* --------------------------------------------------------------------------
 * Test 1: All 4 slot kinds + wire encoding + buffer poisoning
 * -------------------------------------------------------------------------- */

static void test_all_slot_kinds_and_poison(void) {
    harness_reset();
    TemporalBloodSlotEventOps ops = make_ops();
    TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
    assert(q != NULL);
    g_h.active_queue = q;

    const char *names[4] = {"wf-sup", "act-sup", "local-sup", "nexus-sup"};
    TemporalBloodSlotRoute *routes[4];
    for (int i = 0; i < 4; i++) {
        char mutable_name[32];
        strcpy(mutable_name, names[i]);
        routes[i] = temporal_blood_slot_route_new(
            q, (uint8_t)i, (const uint8_t *)mutable_name, strlen(mutable_name), i == 0
        );
        assert(routes[i] != NULL);
        /* Poison caller's supplier_name buffer immediately. */
        memset(mutable_name, 0xDD, strlen(names[i]));
    }

    char tq[] = "orders-tq";
    char id[] = "worker-42";
    char bid[] = "build-1.2.3";
    struct TemporalCoreSlotReserveCompletionCtx *ctxs[4];
    for (int i = 0; i < 4; i++) {
        ctxs[i] = make_ctx((uint64_t)(i + 1));
        TemporalCoreSlotReserveCtx rctx;
        rctx.slot_type = (enum TemporalCoreSlotKindType)i;
        rctx.task_queue = ref_str(tq);
        rctx.worker_identity = ref_str(id);
        rctx.worker_build_id = ref_str(bid);
        rctx.is_sticky = (i == 0);
        temporal_blood_slot_events_reserve(routes[i], &rctx, ctxs[i]);
    }
    /* Poison borrowed strings immediately after reserve returns. */
    memset(tq, 0xAA, sizeof(tq) - 1);
    memset(id, 0xBB, sizeof(id) - 1);
    memset(bid, 0xCC, sizeof(bid) - 1);

    /* Verify try_reserve immediately misses and available_slots returns false. */
    TemporalCoreSlotReserveCtx trctx;
    memset(&trctx, 0, sizeof(trctx));
    assert(temporal_blood_slot_events_try_reserve(routes[0], &trctx) == 0u);
    uintptr_t avail = 99;
    assert(!temporal_blood_slot_events_available_slots(routes[0], &avail));

    uint64_t req_ids[4];
    for (int i = 0; i < 4; i++) {
        temporal_blood_slot_events_next(q, (uint64_t)(100 + i));
        PollRecord *p = pop_last_poll((size_t)i);
        assert(p->code == 1u);
        DecodedEvent ev = decode_event(p->bytes, p->len);
        assert(ev.version == 1u);
        assert(ev.event == TEMPORAL_BLOOD_SLOT_EVENT_RESERVE);
        assert(ev.slot_kind == (uint8_t)i);
        assert(ev.flags == ((i == 0) ? TEMPORAL_BLOOD_SLOT_FLAG_IS_STICKY : 0u));
        assert(ev.request_id != 0u);
        assert(ev.permit_id == 0u);
        assert(strcmp(ev.supplier_name, names[i]) == 0);
        assert(strcmp(ev.str1, "orders-tq") == 0);
        assert(strcmp(ev.str2, "worker-42") == 0);
        assert(strcmp(ev.str3, "build-1.2.3") == 0);
        req_ids[i] = ev.request_id;
    }

    /* Grant all 4 */
    for (int i = 0; i < 4; i++) {
        uint8_t rc = temporal_blood_slot_events_reply(q, req_ids[i], (uint64_t)(500 + i));
        assert(rc == TEMPORAL_BLOOD_SLOT_REPLY_ACCEPTED);
        assert(atomic_load(&ctxs[i]->grant_calls) == 1);
        assert(atomic_load(&ctxs[i]->cancel_calls) == 0);
    }

    /* Mark used & release for all 4, poisoning strings after return */
    char wf_type[] = "OrderWorkflow";
    char act_type[] = "ChargeCard";
    char local_type[] = "LocalHash";
    char svc[] = "PaymentsSvc";
    char op[] = "Refund";

    TemporalCoreSlotMarkUsedCtx m;
    memset(&m, 0, sizeof(m));
    m.slot_info.tag = TemporalCoreSlotInfo_WorkflowSlotInfo;
    m.slot_info.workflow_slot_info.workflow_type = ref_str(wf_type);
    m.slot_info.workflow_slot_info.is_sticky = true;
    m.slot_permit = 500;
    temporal_blood_slot_events_mark_used(routes[0], &m);

    m.slot_info.tag = TemporalCoreSlotInfo_ActivitySlotInfo;
    m.slot_info.activity_slot_info.activity_type = ref_str(act_type);
    m.slot_permit = 501;
    temporal_blood_slot_events_mark_used(routes[1], &m);

    m.slot_info.tag = TemporalCoreSlotInfo_LocalActivitySlotInfo;
    m.slot_info.local_activity_slot_info.activity_type = ref_str(local_type);
    m.slot_permit = 502;
    temporal_blood_slot_events_mark_used(routes[2], &m);

    m.slot_info.tag = TemporalCoreSlotInfo_NexusSlotInfo;
    m.slot_info.nexus_slot_info.service = ref_str(svc);
    m.slot_info.nexus_slot_info.operation = ref_str(op);
    m.slot_permit = 503;
    temporal_blood_slot_events_mark_used(routes[3], &m);

    memset(wf_type, 0xEE, sizeof(wf_type) - 1);
    memset(act_type, 0xEE, sizeof(act_type) - 1);
    memset(local_type, 0xEE, sizeof(local_type) - 1);
    memset(svc, 0xEE, sizeof(svc) - 1);
    memset(op, 0xEE, sizeof(op) - 1);

    for (int i = 0; i < 4; i++) {
        temporal_blood_slot_events_next(q, (uint64_t)(200 + i));
        PollRecord *p = pop_last_poll((size_t)(4 + i));
        assert(p->code == 1u);
        DecodedEvent ev = decode_event(p->bytes, p->len);
        assert(ev.event == TEMPORAL_BLOOD_SLOT_EVENT_MARK_USED);
        assert(ev.slot_kind == (uint8_t)i);
        assert((ev.flags & TEMPORAL_BLOOD_SLOT_FLAG_HAS_SLOT_INFO) != 0);
        assert(ev.permit_id == (uint64_t)(500 + i));
        if (i == 0) {
            assert((ev.flags & TEMPORAL_BLOOD_SLOT_FLAG_IS_STICKY) != 0);
            assert(strcmp(ev.str1, "OrderWorkflow") == 0);
        } else if (i == 1) {
            assert(strcmp(ev.str1, "ChargeCard") == 0);
        } else if (i == 2) {
            assert(strcmp(ev.str1, "LocalHash") == 0);
        } else {
            /* Wire order: service, then operation */
            assert(strcmp(ev.str1, "PaymentsSvc") == 0);
            assert(strcmp(ev.str2, "Refund") == 0);
        }
    }

    /* Nullable release (ctx->slot_info == NULL) after successful grant */
    TemporalCoreSlotReleaseCtx rel;
    rel.slot_info = NULL;
    rel.slot_permit = 500;
    temporal_blood_slot_events_release(routes[0], &rel);
    temporal_blood_slot_events_next(q, 300);
    PollRecord *rp = pop_last_poll(8);
    DecodedEvent rev = decode_event(rp->bytes, rp->len);
    assert(rev.event == TEMPORAL_BLOOD_SLOT_EVENT_RELEASE);
    assert(rev.slot_kind == TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW);
    assert((rev.flags & TEMPORAL_BLOOD_SLOT_FLAG_HAS_SLOT_INFO) == 0);
    assert(rev.permit_id == 500);
    assert(strcmp(rev.supplier_name, "wf-sup") == 0);

    for (int i = 0; i < 4; i++) {
        free(ctxs[i]);
        temporal_blood_slot_route_free(routes[i]);
    }
    temporal_blood_slot_queue_release(q);
    assert(atomic_load(&g_h.live_allocs) == 0);
    printf("PASS test_all_slot_kinds_and_poison\n");
}

/* --------------------------------------------------------------------------
 * Test 2: Cancel-before-enqueue, double early cancel, cancel while queued,
 *         cancel after delivery, duplicate cancel, duplicate reply, zero permit
 * -------------------------------------------------------------------------- */

static void test_cancel_orderings_and_validation(void) {
    harness_reset();
    TemporalBloodSlotEventOps ops = make_ops();
    TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
    g_h.active_queue = q;
    TemporalBloodSlotRoute *route =
        temporal_blood_slot_route_new(q, TEMPORAL_BLOOD_SLOT_KIND_ACTIVITY, (const uint8_t *)"a", 1, false);

    /* 2a: Cancel before enqueue (called twice) */
    struct TemporalCoreSlotReserveCompletionCtx *c1 = make_ctx(1);
    temporal_blood_slot_events_cancel_reserve(route, c1);
    temporal_blood_slot_events_cancel_reserve(route, c1);
    assert(atomic_load(&c1->cancel_calls) == 0);
    TemporalCoreSlotReserveCtx rctx;
    memset(&rctx, 0, sizeof(rctx));
    rctx.slot_type = TemporalCoreSlotKindType_ActivitySlotKindType;
    temporal_blood_slot_events_reserve(route, &rctx, c1);
    assert(atomic_load(&c1->cancel_calls) == 1);
    TemporalBloodSlotQueueStats st;
    temporal_blood_slot_queue_stats(q, &st);
    assert(st.queued_events == 0 && st.active_reservations == 0 && st.early_cancels == 0);

    /* Duplicate cancel after early-cancel finalized */
    temporal_blood_slot_events_cancel_reserve(route, c1);
    assert(atomic_load(&c1->cancel_calls) == 1);

    /* 2b: Cancel while still queued (suppresses reserve delivery, no cancel event) */
    struct TemporalCoreSlotReserveCompletionCtx *c2 = make_ctx(2);
    temporal_blood_slot_events_reserve(route, &rctx, c2);
    temporal_blood_slot_events_cancel_reserve(route, c2);
    temporal_blood_slot_events_cancel_reserve(route, c2);
    assert(atomic_load(&c2->cancel_calls) == 1);
    temporal_blood_slot_queue_stats(q, &st);
    assert(st.queued_events == 0 && st.active_reservations == 0);

    /* 2c: Cancel after delivery -> emits cancel event, late reply returns CANCELED once */
    struct TemporalCoreSlotReserveCompletionCtx *c3 = make_ctx(3);
    temporal_blood_slot_events_reserve(route, &rctx, c3);
    temporal_blood_slot_events_next(q, 10);
    DecodedEvent r3 = decode_event(pop_last_poll(0)->bytes, pop_last_poll(0)->len);
    assert(r3.event == TEMPORAL_BLOOD_SLOT_EVENT_RESERVE);

    temporal_blood_slot_events_cancel_reserve(route, c3);
    assert(atomic_load(&c3->cancel_calls) == 1);
    temporal_blood_slot_events_next(q, 11);
    DecodedEvent ce = decode_event(pop_last_poll(1)->bytes, pop_last_poll(1)->len);
    assert(ce.event == TEMPORAL_BLOOD_SLOT_EVENT_CANCEL);
    assert(ce.request_id == r3.request_id);

    /* Zero permit rejected */
    assert(temporal_blood_slot_events_reply(q, r3.request_id, 0u) == TEMPORAL_BLOOD_SLOT_REPLY_INVALID);
    /* First late reply gets CANCELED (caller refunds once); duplicate gets INVALID */
    assert(temporal_blood_slot_events_reply(q, r3.request_id, 77u) == TEMPORAL_BLOOD_SLOT_REPLY_CANCELED);
    assert(temporal_blood_slot_events_reply(q, r3.request_id, 78u) == TEMPORAL_BLOOD_SLOT_REPLY_INVALID);
    /* Unknown / wrong-worker request ID */
    assert(temporal_blood_slot_events_reply(q, 999999u, 77u) == TEMPORAL_BLOOD_SLOT_REPLY_INVALID);

    /* 2d: ABA address reuse of c3 after finalization */
    memset(c3, 0, sizeof(*c3));
    atomic_init(&c3->grant_calls, 0);
    atomic_init(&c3->cancel_calls, 0);
    atomic_init(&c3->freed, false);
    temporal_blood_slot_events_reserve(route, &rctx, c3);
    temporal_blood_slot_events_next(q, 12);
    DecodedEvent r3_reused = decode_event(pop_last_poll(2)->bytes, pop_last_poll(2)->len);
    assert(r3_reused.request_id != r3.request_id);
    assert(temporal_blood_slot_events_reply(q, r3_reused.request_id, 99u) == TEMPORAL_BLOOD_SLOT_REPLY_ACCEPTED);
    assert(atomic_load(&c3->grant_calls) == 1);
    assert(atomic_load(&c3->cancel_calls) == 0);
    /* Duplicate reply after grant accepted returns INVALID */
    assert(temporal_blood_slot_events_reply(q, r3_reused.request_id, 100u) == TEMPORAL_BLOOD_SLOT_REPLY_INVALID);
    /* Duplicate cancel after grant accepted does NOT call cancel */
    temporal_blood_slot_events_cancel_reserve(route, c3);
    assert(atomic_load(&c3->cancel_calls) == 0);

    free(c1);
    free(c2);
    free(c3);
    temporal_blood_slot_route_free(route);
    temporal_blood_slot_queue_release(q);
    assert(atomic_load(&g_h.live_allocs) == 0);
    printf("PASS test_cancel_orderings_and_validation\n");
}

/* --------------------------------------------------------------------------
 * Test 3: Race orderings during grant (false+cancel seen, false-then-cancel,
 *         true+cancel seen)
 * -------------------------------------------------------------------------- */

typedef struct ReplyThreadArg {
    TemporalBloodSlotEventQueue *q;
    uint64_t req_id;
    uint64_t permit_id;
    uint8_t result;
} ReplyThreadArg;

static void *reply_thread_main(void *arg) {
    ReplyThreadArg *a = (ReplyThreadArg *)arg;
    a->result = temporal_blood_slot_events_reply(a->q, a->req_id, a->permit_id);
    return NULL;
}

static void run_grant_race_case(bool grant_returns, bool expect_cancel_ack) {
    harness_reset();
    g_h.next_grant_returns = grant_returns;
    g_h.pause_in_grant = true;

    TemporalBloodSlotEventOps ops = make_ops();
    TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
    g_h.active_queue = q;
    TemporalBloodSlotRoute *route =
        temporal_blood_slot_route_new(q, TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW, (const uint8_t *)"w", 1, false);
    struct TemporalCoreSlotReserveCompletionCtx *ctx = make_ctx(42);
    TemporalCoreSlotReserveCtx rctx;
    memset(&rctx, 0, sizeof(rctx));
    temporal_blood_slot_events_reserve(route, &rctx, ctx);
    temporal_blood_slot_events_next(q, 1);
    DecodedEvent ev = decode_event(pop_last_poll(0)->bytes, pop_last_poll(0)->len);

    ReplyThreadArg arg = {q, ev.request_id, 123u, 0xFFu};
    pthread_t tid;
    assert(pthread_create(&tid, NULL, reply_thread_main, &arg) == 0);

    pthread_mutex_lock(&g_h.mu);
    while (!g_h.in_grant_entered) {
        pthread_cond_wait(&g_h.cv, &g_h.mu);
    }
    pthread_mutex_unlock(&g_h.mu);

    /* Duplicate reply while COMPLETING must return INVALID */
    assert(temporal_blood_slot_events_reply(q, ev.request_id, 124u) == TEMPORAL_BLOOD_SLOT_REPLY_INVALID);

    /* Cancel arrives while grant is in-flight (call twice to test double cancel) */
    temporal_blood_slot_events_cancel_reserve(route, ctx);
    temporal_blood_slot_events_cancel_reserve(route, ctx);
    assert(atomic_load(&ctx->cancel_calls) == 0);

    pthread_mutex_lock(&g_h.mu);
    g_h.release_grant = true;
    pthread_cond_broadcast(&g_h.cv);
    pthread_mutex_unlock(&g_h.mu);

    assert(pthread_join(tid, NULL) == 0);
    if (expect_cancel_ack) {
        assert(arg.result == TEMPORAL_BLOOD_SLOT_REPLY_CANCELED);
        assert(atomic_load(&ctx->cancel_calls) == 1);
    } else {
        assert(arg.result == TEMPORAL_BLOOD_SLOT_REPLY_ACCEPTED);
        assert(atomic_load(&ctx->cancel_calls) == 0);
    }
    /* Duplicate late reply must return INVALID */
    assert(temporal_blood_slot_events_reply(q, ev.request_id, 125u) == TEMPORAL_BLOOD_SLOT_REPLY_INVALID);

    free(ctx);
    temporal_blood_slot_route_free(route);
    temporal_blood_slot_queue_release(q);
    assert(atomic_load(&g_h.live_allocs) == 0);
}

static void test_grant_races(void) {
    /* Ordering A: complete_reserve -> false after cancel callback observed */
    run_grant_race_case(false, true);
    /* Ordering C: complete_reserve -> true wins over cancel callback */
    run_grant_race_case(true, false);

    /* Ordering B: complete_reserve -> false BEFORE cancel_reserve callback arrives */
    harness_reset();
    g_h.next_grant_returns = false;
    TemporalBloodSlotEventOps ops = make_ops();
    TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
    g_h.active_queue = q;
    TemporalBloodSlotRoute *route =
        temporal_blood_slot_route_new(q, TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW, (const uint8_t *)"w", 1, false);
    struct TemporalCoreSlotReserveCompletionCtx *ctx = make_ctx(99);
    TemporalCoreSlotReserveCtx rctx;
    memset(&rctx, 0, sizeof(rctx));
    temporal_blood_slot_events_reserve(route, &rctx, ctx);
    temporal_blood_slot_events_next(q, 1);
    DecodedEvent ev = decode_event(pop_last_poll(0)->bytes, pop_last_poll(0)->len);

    uint8_t rc = temporal_blood_slot_events_reply(q, ev.request_id, 777u);
    assert(rc == TEMPORAL_BLOOD_SLOT_REPLY_CANCELED);
    /* MUST wait for cancel_reserve callback before acknowledging cancellation! */
    assert(atomic_load(&ctx->cancel_calls) == 0);
    /* Duplicate reply while awaiting cancel callback returns INVALID */
    assert(temporal_blood_slot_events_reply(q, ev.request_id, 778u) == TEMPORAL_BLOOD_SLOT_REPLY_INVALID);
    /* Now Core invokes cancel_reserve -> ack exactly once! */
    temporal_blood_slot_events_cancel_reserve(route, ctx);
    assert(atomic_load(&ctx->cancel_calls) == 1);
    /* Duplicate cancel is ignored */
    temporal_blood_slot_events_cancel_reserve(route, ctx);
    assert(atomic_load(&ctx->cancel_calls) == 1);

    free(ctx);
    temporal_blood_slot_route_free(route);
    temporal_blood_slot_queue_release(q);
    assert(atomic_load(&g_h.live_allocs) == 0);
    printf("PASS test_grant_races\n");
}

/* --------------------------------------------------------------------------
 * Test 4: Abandoned receiver requeue, in-flight deliver + cancel,
 *         competing waiter error, and shutdown with parked waiter
 * -------------------------------------------------------------------------- */

typedef struct NextThreadArg {
    TemporalBloodSlotEventQueue *q;
    uint64_t box_id;
} NextThreadArg;

static void *next_thread_main(void *arg) {
    NextThreadArg *a = (NextThreadArg *)arg;
    temporal_blood_slot_events_next(a->q, a->box_id);
    return NULL;
}

static void test_delivery_requeue_and_shutdown(void) {
    harness_reset();
    TemporalBloodSlotEventOps ops = make_ops();
    TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
    g_h.active_queue = q;
    TemporalBloodSlotRoute *route =
        temporal_blood_slot_route_new(q, TEMPORAL_BLOOD_SLOT_KIND_NEXUS, (const uint8_t *)"n", 1, false);

    struct TemporalCoreSlotReserveCompletionCtx *c1 = make_ctx(1);
    struct TemporalCoreSlotReserveCompletionCtx *c2 = make_ctx(2);
    TemporalCoreSlotReserveCtx rctx;
    memset(&rctx, 0, sizeof(rctx));
    rctx.slot_type = TemporalCoreSlotKindType_NexusSlotKindType;
    temporal_blood_slot_events_reserve(route, &rctx, c1);
    temporal_blood_slot_events_reserve(route, &rctx, c2);

    /* Abandoned receiver on first event must re-queue it to HEAD (FIFO preserved). */
    g_h.reject_next_deliver = true;
    temporal_blood_slot_events_next(q, 1);
    temporal_blood_slot_events_next(q, 2);
    temporal_blood_slot_events_next(q, 3);
    DecodedEvent e1 = decode_event(pop_last_poll(0)->bytes, pop_last_poll(0)->len);
    DecodedEvent e2 = decode_event(pop_last_poll(1)->bytes, pop_last_poll(1)->len);
    assert(e1.request_id < e2.request_id);

    /* Cancel c1 and c2 cleanly */
    temporal_blood_slot_events_cancel_reserve(route, c1);
    temporal_blood_slot_events_cancel_reserve(route, c2);
    temporal_blood_slot_events_next(q, 4); /* cancel e1 */
    temporal_blood_slot_events_next(q, 5); /* cancel e2 */
    assert(atomic_load(&c1->cancel_calls) == 1);
    assert(atomic_load(&c2->cancel_calls) == 1);

    /* In-flight deliver of reserve canceled before deliver returns 0 -> dropped cleanly */
    struct TemporalCoreSlotReserveCompletionCtx *c3 = make_ctx(3);
    temporal_blood_slot_events_reserve(route, &rctx, c3);
    pthread_mutex_lock(&g_h.mu);
    g_h.pause_in_deliver = true;
    g_h.in_deliver_entered = false;
    g_h.release_deliver = false;
    g_h.reject_next_deliver = true;
    pthread_mutex_unlock(&g_h.mu);

    NextThreadArg narg = {q, 6};
    pthread_t tid;
    assert(pthread_create(&tid, NULL, next_thread_main, &narg) == 0);
    pthread_mutex_lock(&g_h.mu);
    while (!g_h.in_deliver_entered) {
        pthread_cond_wait(&g_h.cv, &g_h.mu);
    }
    pthread_mutex_unlock(&g_h.mu);

    temporal_blood_slot_events_cancel_reserve(route, c3);
    assert(atomic_load(&c3->cancel_calls) == 1);

    pthread_mutex_lock(&g_h.mu);
    g_h.pause_in_deliver = false;
    g_h.release_deliver = true;
    pthread_cond_broadcast(&g_h.cv);
    pthread_mutex_unlock(&g_h.mu);
    assert(pthread_join(tid, NULL) == 0);

    TemporalBloodSlotQueueStats st;
    temporal_blood_slot_queue_stats(q, &st);
    assert(st.queued_events == 0 && st.active_reservations == 0);

    /* Park a waiter, reject competing waiter, then reserve pending ctx & shutdown */
    temporal_blood_slot_events_next(q, 50);
    temporal_blood_slot_queue_stats(q, &st);
    assert(st.has_waiter);

    size_t prev_polls = g_h.poll_count;
    temporal_blood_slot_events_next(q, 51);
    PollRecord *err_rec = pop_last_poll(prev_polls);
    assert(err_rec->box_id == 51 && err_rec->code == 0u);

    temporal_blood_slot_queue_shutdown(q);
    PollRecord *shut_rec = pop_last_poll(prev_polls + 1);
    assert(shut_rec->box_id == 50 && shut_rec->code == 2u);

    /* Subsequent next() immediately returns PollShutdown */
    temporal_blood_slot_events_next(q, 52);
    PollRecord *shut_rec2 = pop_last_poll(prev_polls + 2);
    assert(shut_rec2->box_id == 52 && shut_rec2->code == 2u);

    /* Reserve after shutdown preserves context until Core cancels */
    struct TemporalCoreSlotReserveCompletionCtx *c4 = make_ctx(4);
    temporal_blood_slot_events_reserve(route, &rctx, c4);
    assert(atomic_load(&c4->cancel_calls) == 0);
    temporal_blood_slot_events_cancel_reserve(route, c4);
    assert(atomic_load(&c4->cancel_calls) == 1);

    free(c1);
    free(c2);
    free(c3);
    free(c4);
    temporal_blood_slot_route_free(route);
    temporal_blood_slot_queue_release(q);
    assert(atomic_load(&g_h.live_allocs) == 0);

    /* Separate test for WORKER_CLOSED reply status on pending reservation */
    harness_reset();
    q = temporal_blood_slot_queue_new(&ops);
    g_h.active_queue = q;
    route = temporal_blood_slot_route_new(q, TEMPORAL_BLOOD_SLOT_KIND_ACTIVITY, (const uint8_t *)"x", 1, false);
    struct TemporalCoreSlotReserveCompletionCtx *c5 = make_ctx(5);
    temporal_blood_slot_events_reserve(route, &rctx, c5);
    temporal_blood_slot_events_next(q, 70);
    DecodedEvent e5 = decode_event(pop_last_poll(0)->bytes, pop_last_poll(0)->len);
    temporal_blood_slot_queue_shutdown(q);
    assert(temporal_blood_slot_events_reply(q, e5.request_id, 900u) == TEMPORAL_BLOOD_SLOT_REPLY_WORKER_CLOSED);
    /* Duplicate reply after WORKER_CLOSED returns INVALID (no double refund) */
    assert(temporal_blood_slot_events_reply(q, e5.request_id, 901u) == TEMPORAL_BLOOD_SLOT_REPLY_INVALID);
    assert(atomic_load(&c5->cancel_calls) == 0);
    temporal_blood_slot_events_cancel_reserve(route, c5);
    assert(atomic_load(&c5->cancel_calls) == 1);

    free(c5);
    temporal_blood_slot_route_free(route);
    temporal_blood_slot_queue_release(q);
    assert(atomic_load(&g_h.live_allocs) == 0);
    printf("PASS test_delivery_requeue_and_shutdown\n");
}

/* --------------------------------------------------------------------------
 * Test 4b: Shutdown drains queued MARK_USED/RELEASE/CANCEL and drops RESERVE
 * -------------------------------------------------------------------------- */

static void test_shutdown_drains_non_reserve_events(void) {
    harness_reset();
    TemporalBloodSlotEventOps ops = make_ops();
    TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
    g_h.active_queue = q;
    TemporalBloodSlotRoute *route = temporal_blood_slot_route_new(
        q, TEMPORAL_BLOOD_SLOT_KIND_ACTIVITY, (const uint8_t *)"drain", 5, false
    );

    TemporalCoreSlotReserveCtx rctx;
    memset(&rctx, 0, sizeof(rctx));
    rctx.slot_type = TemporalCoreSlotKindType_ActivitySlotKindType;
    rctx.task_queue = ref_str("tq");

    /* Delivered reserve whose cancel event will be queued before shutdown. */
    struct TemporalCoreSlotReserveCompletionCtx *c_delivered = make_ctx(10);
    temporal_blood_slot_events_reserve(route, &rctx, c_delivered);
    temporal_blood_slot_events_next(q, 1);
    DecodedEvent delivered_ev = decode_event(pop_last_poll(0)->bytes, pop_last_poll(0)->len);
    assert(delivered_ev.event == TEMPORAL_BLOOD_SLOT_EVENT_RESERVE);

    /* Queue: RESERVE(drop), MARK_USED(keep), RESERVE(drop), RELEASE(keep), CANCEL(keep). */
    struct TemporalCoreSlotReserveCompletionCtx *c_drop1 = make_ctx(11);
    temporal_blood_slot_events_reserve(route, &rctx, c_drop1);

    TemporalCoreSlotMarkUsedCtx mu;
    memset(&mu, 0, sizeof(mu));
    mu.slot_info.tag = TemporalCoreSlotInfo_ActivitySlotInfo;
    mu.slot_info.activity_slot_info.activity_type = ref_str("DrainAct");
    mu.slot_permit = 42u;
    temporal_blood_slot_events_mark_used(route, &mu);

    struct TemporalCoreSlotReserveCompletionCtx *c_drop2 = make_ctx(12);
    temporal_blood_slot_events_reserve(route, &rctx, c_drop2);

    TemporalCoreSlotReleaseCtx rel;
    rel.slot_info = NULL;
    rel.slot_permit = 42u;
    temporal_blood_slot_events_release(route, &rel);

    temporal_blood_slot_events_cancel_reserve(route, c_delivered);
    assert(atomic_load(&c_delivered->cancel_calls) == 1);

    /* Shut down while queue holds mixed RESERVE and non-RESERVE events. */
    temporal_blood_slot_queue_shutdown(q);

    size_t base = g_h.poll_count;
    temporal_blood_slot_events_next(q, 2);
    temporal_blood_slot_events_next(q, 3);
    temporal_blood_slot_events_next(q, 4);
    temporal_blood_slot_events_next(q, 5);

    PollRecord *p0 = pop_last_poll(base);
    assert(p0->code == 1u);
    DecodedEvent e0 = decode_event(p0->bytes, p0->len);
    assert(e0.event == TEMPORAL_BLOOD_SLOT_EVENT_MARK_USED);
    assert(e0.permit_id == 42u);

    PollRecord *p1 = pop_last_poll(base + 1);
    assert(p1->code == 1u);
    DecodedEvent e1 = decode_event(p1->bytes, p1->len);
    assert(e1.event == TEMPORAL_BLOOD_SLOT_EVENT_RELEASE);
    assert(e1.permit_id == 42u);

    PollRecord *p2 = pop_last_poll(base + 2);
    assert(p2->code == 1u);
    DecodedEvent e2 = decode_event(p2->bytes, p2->len);
    assert(e2.event == TEMPORAL_BLOOD_SLOT_EVENT_CANCEL);
    assert(e2.request_id == delivered_ev.request_id);

    PollRecord *p3 = pop_last_poll(base + 3);
    assert(p3->code == 2u);

    TemporalBloodSlotQueueStats st;
    temporal_blood_slot_queue_stats(q, &st);
    assert(st.queued_events == 0);

    free(c_delivered);
    free(c_drop1);
    free(c_drop2);
    temporal_blood_slot_route_free(route);
    temporal_blood_slot_queue_release(q);
    assert(atomic_load(&g_h.live_allocs) == 0);
    printf("PASS test_shutdown_drains_non_reserve_events\n");
}

/* --------------------------------------------------------------------------
 * Test 5: Allocation failure injection at every boundary
 * -------------------------------------------------------------------------- */

static void test_oom_injection(void) {
    for (int64_t fail_at = 1; fail_at <= 8; fail_at++) {
        harness_reset();
        atomic_store(&g_h.fail_alloc_at, fail_at);
        TemporalBloodSlotEventOps ops = make_ops();

        TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
        if (q == NULL) {
            assert(atomic_load(&g_h.live_allocs) == 0);
            continue;
        }
        g_h.active_queue = q;
        TemporalBloodSlotRoute *route = temporal_blood_slot_route_new(
            q, TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW, (const uint8_t *)"wf", 2, false
        );
        if (route == NULL) {
            temporal_blood_slot_queue_release(q);
            assert(atomic_load(&g_h.live_allocs) == 0);
            continue;
        }

        struct TemporalCoreSlotReserveCompletionCtx *ctx = make_ctx((uint64_t)fail_at);
        TemporalCoreSlotReserveCtx rctx;
        memset(&rctx, 0, sizeof(rctx));
        rctx.task_queue = ref_str("tq");
        temporal_blood_slot_events_reserve(route, &rctx, ctx);
        /* OOM MUST NEVER manufacture Core cancellation without cancel_reserve! */
        assert(atomic_load(&ctx->cancel_calls) == 0);

        TemporalCoreSlotMarkUsedCtx mu;
        memset(&mu, 0, sizeof(mu));
        mu.slot_info.tag = TemporalCoreSlotInfo_WorkflowSlotInfo;
        mu.slot_info.workflow_slot_info.workflow_type = ref_str("W");
        temporal_blood_slot_events_mark_used(route, &mu);

        TemporalCoreSlotReleaseCtx rel;
        rel.slot_info = NULL;
        rel.slot_permit = 1;
        temporal_blood_slot_events_release(route, &rel);

        free(ctx);
        temporal_blood_slot_route_free(route);
        temporal_blood_slot_queue_release(q);
        assert(atomic_load(&g_h.live_allocs) == 0);
    }
    /* 5b: Partial construction teardown: queue + 1 route released with undelivered events */
    harness_reset();
    TemporalBloodSlotEventOps ops = make_ops();
    TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
    assert(q != NULL);
    TemporalBloodSlotRoute *r1 = temporal_blood_slot_route_new(
        q, TEMPORAL_BLOOD_SLOT_KIND_WORKFLOW, (const uint8_t *)"wf", 2, false
    );
    assert(r1 != NULL);
    struct TemporalCoreSlotReserveCompletionCtx *ctx = make_ctx(999);
    TemporalCoreSlotReserveCtx rctx;
    memset(&rctx, 0, sizeof(rctx));
    temporal_blood_slot_events_reserve(r1, &rctx, ctx);
    /* Simulate partial construction failure: shutdown -> free route -> release queue */
    temporal_blood_slot_queue_shutdown(q);
    temporal_blood_slot_route_free(r1);
    temporal_blood_slot_queue_release(q);
    free(ctx);
    assert(atomic_load(&g_h.live_allocs) == 0);
    printf("PASS test_oom_injection\n");
}

/* --------------------------------------------------------------------------
 * Test 6: Multi-threaded TSan stress test (deterministic barrier start)
 * -------------------------------------------------------------------------- */

typedef struct StressCtx {
    TemporalBloodSlotEventQueue *q;
    TemporalBloodSlotRoute *route;
    _Atomic int ready_count;
    int total_threads;
    int ops_per_thread;
    _Atomic int completed_grants;
    _Atomic int completed_cancels;
    _Atomic int refund_signals;
    _Atomic uint64_t next_req_delivered;
    _Atomic uint64_t pending_reqs[512];
    _Atomic size_t req_write_idx;
    _Atomic size_t req_read_idx;
} StressCtx;

static void stress_sync_start(StressCtx *s) {
    pthread_mutex_lock(&g_h.mu);
    int r = atomic_fetch_add(&s->ready_count, 1) + 1;
    if (r == s->total_threads) {
        pthread_cond_broadcast(&g_h.cv);
    } else {
        while (atomic_load(&s->ready_count) < s->total_threads) {
            pthread_cond_wait(&g_h.cv, &g_h.mu);
        }
    }
    pthread_mutex_unlock(&g_h.mu);
}

static StressCtx *g_stress = NULL;

static bool stress_complete_reserve(
    const struct TemporalCoreSlotReserveCompletionCtx *cctx,
    uintptr_t permit_id
) {
    (void)permit_id;
    struct TemporalCoreSlotReserveCompletionCtx *m =
        (struct TemporalCoreSlotReserveCompletionCtx *)cctx;
    bool win = (m->token % 4u) == 1u;
    atomic_fetch_add(&m->grant_calls, 1);
    if (win) {
        atomic_store(&m->freed, true);
        atomic_fetch_add(&g_stress->completed_grants, 1);
    }
    return win;
}

static bool stress_complete_cancel(
    const struct TemporalCoreSlotReserveCompletionCtx *cctx
) {
    struct TemporalCoreSlotReserveCompletionCtx *m =
        (struct TemporalCoreSlotReserveCompletionCtx *)cctx;
    int c = atomic_fetch_add(&m->cancel_calls, 1) + 1;
    assert(c == 1);
    atomic_store(&m->freed, true);
    atomic_fetch_add(&g_stress->completed_cancels, 1);
    return true;
}

static uint8_t stress_deliver_poll(
    uint64_t box_id,
    uint8_t code,
    const uint8_t *data,
    size_t len
) {
    (void)box_id;
    if (code == 1u && data != NULL && len >= 20 && data[1] == TEMPORAL_BLOOD_SLOT_EVENT_RESERVE) {
        uint64_t req_id = read_u64_le(data + 4);
        size_t slot = atomic_fetch_add(&g_stress->req_write_idx, 1) % 512;
        atomic_store(&g_stress->pending_reqs[slot], req_id);
    }
    return 1u;
}

static void *stress_producer(void *arg) {
    StressCtx *s = (StressCtx *)arg;
    stress_sync_start(s);
    TemporalCoreSlotReserveCtx rctx;
    memset(&rctx, 0, sizeof(rctx));
    rctx.task_queue = ref_str("stress");

    struct TemporalCoreSlotReserveCompletionCtx *ctxs[100];
    for (int i = 0; i < s->ops_per_thread; i++) {
        ctxs[i] = make_ctx((uint64_t)i);
        temporal_blood_slot_events_reserve(s->route, &rctx, ctxs[i]);
        /* Immediately cancel half; let the other half race with consumer replies. */
        if ((i % 2) == 0) {
            temporal_blood_slot_events_cancel_reserve(s->route, ctxs[i]);
        }
    }
    for (int i = 0; i < s->ops_per_thread; i++) {
        if ((i % 2) != 0) {
            temporal_blood_slot_events_cancel_reserve(s->route, ctxs[i]);
        }
    }
    /* Wait until every ctx has hit its single terminal transition before freeing. */
    for (int i = 0; i < s->ops_per_thread; i++) {
        while (!atomic_load(&ctxs[i]->freed)) {
            sched_yield();
        }
        assert(atomic_load(&ctxs[i]->grant_calls) <= 1);
        assert(atomic_load(&ctxs[i]->cancel_calls) <= 1);
        /* Either granted (cancel==0) or canceled (cancel==1). */
        if (atomic_load(&ctxs[i]->cancel_calls) == 0) {
            assert(atomic_load(&ctxs[i]->grant_calls) == 1);
        }
        free(ctxs[i]);
    }
    return NULL;
}

static void *stress_consumer(void *arg) {
    StressCtx *s = (StressCtx *)arg;
    stress_sync_start(s);
    int total = (s->total_threads - 1) * s->ops_per_thread;
    int seen_terminal = 0;
    while (seen_terminal < total) {
        temporal_blood_slot_events_next(s->q, 1u);
        size_t r = atomic_load(&s->req_read_idx);
        size_t w = atomic_load(&s->req_write_idx);
        if (r < w) {
            uint64_t req_id = atomic_exchange(&s->pending_reqs[r % 512], 0u);
            if (req_id != 0u) {
                atomic_fetch_add(&s->req_read_idx, 1);
                uint8_t rc = temporal_blood_slot_events_reply(s->q, req_id, req_id + 1000u);
                if (rc == TEMPORAL_BLOOD_SLOT_REPLY_CANCELED
                    || rc == TEMPORAL_BLOOD_SLOT_REPLY_WORKER_CLOSED) {
                    atomic_fetch_add(&s->refund_signals, 1);
                }
            }
        }
        seen_terminal = atomic_load(&s->completed_grants) + atomic_load(&s->completed_cancels);
        sched_yield();
    }
    return NULL;
}

static void test_tsan_stress(void) {
    harness_reset();
    TemporalBloodSlotEventOps ops;
    ops.complete_reserve = stress_complete_reserve;
    ops.complete_cancel_reserve = stress_complete_cancel;
    ops.deliver_poll = stress_deliver_poll;
    ops.alloc = test_alloc;
    ops.dealloc = test_dealloc;

    TemporalBloodSlotEventQueue *q = temporal_blood_slot_queue_new(&ops);
    TemporalBloodSlotRoute *route =
        temporal_blood_slot_route_new(q, TEMPORAL_BLOOD_SLOT_KIND_ACTIVITY, (const uint8_t *)"s", 1, false);

    StressCtx s;
    memset(&s, 0, sizeof(s));
    s.q = q;
    s.route = route;
    atomic_init(&s.ready_count, 0);
    s.total_threads = 5; /* 4 producers + 1 racing consumer */
    s.ops_per_thread = 100;
    atomic_init(&s.completed_grants, 0);
    atomic_init(&s.completed_cancels, 0);
    atomic_init(&s.refund_signals, 0);
    atomic_init(&s.req_write_idx, 0);
    atomic_init(&s.req_read_idx, 0);
    g_stress = &s;

    pthread_t producers[4];
    pthread_t consumer;
    assert(pthread_create(&consumer, NULL, stress_consumer, &s) == 0);
    for (int i = 0; i < 4; i++) {
        assert(pthread_create(&producers[i], NULL, stress_producer, &s) == 0);
    }
    for (int i = 0; i < 4; i++) {
        assert(pthread_join(producers[i], NULL) == 0);
    }
    assert(pthread_join(consumer, NULL) == 0);
    assert(atomic_load(&s.completed_grants) + atomic_load(&s.completed_cancels) == 400);
    assert(atomic_load(&s.completed_cancels) > 0);

    temporal_blood_slot_queue_shutdown(q);
    temporal_blood_slot_route_free(route);
    temporal_blood_slot_queue_release(q);
    g_stress = NULL;
    assert(atomic_load(&g_h.live_allocs) == 0);
    printf("PASS test_tsan_stress (grants=%d cancels=%d refunds=%d)\n",
           atomic_load(&s.completed_grants),
           atomic_load(&s.completed_cancels),
           atomic_load(&s.refund_signals));
}

int main(void) {
    assert(pthread_mutex_init(&g_h.mu, NULL) == 0);
    assert(pthread_cond_init(&g_h.cv, NULL) == 0);

    test_all_slot_kinds_and_poison();
    test_cancel_orderings_and_validation();
    test_grant_races();
    test_delivery_requeue_and_shutdown();
    test_shutdown_drains_non_reserve_events();
    test_oom_injection();
    test_tsan_stress();

    pthread_cond_destroy(&g_h.cv);
    pthread_mutex_destroy(&g_h.mu);
    printf("ALL slot_events_test CHECKS PASSED\n");
    return 0;
}
