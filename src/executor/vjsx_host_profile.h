#ifndef VHTTPD_VJSX_HOST_PROFILE_H
#define VHTTPD_VJSX_HOST_PROFILE_H
#include <pthread.h>
#include <time.h>
#include <stdint.h>
#include <gc/gc.h>
#include "quickjs.h"

static uint64_t vh_stw_start, vh_stw_total, vh_stw_count, vh_thread_counter;
static _Thread_local uint64_t vh_thread_token;
static _Thread_local int vh_http_overrides;
static GC_on_collection_event_proc vh_previous_observer;
static inline uint64_t vh_clock(clockid_t id) {
    struct timespec ts;
    if (clock_gettime(id, &ts) != 0) return 0;
    return (uint64_t)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}
// Called with the allocator lock held. Do not allocate or log.
static void GC_CALLBACK vh_gc_event(GC_EventType event) {
    if (event == GC_EVENT_POST_STOP_WORLD) {
        vh_stw_start = vh_clock(CLOCK_MONOTONIC);
    } else if (event == GC_EVENT_PRE_START_WORLD && vh_stw_start) {
        uint64_t end = vh_clock(CLOCK_MONOTONIC);
        if (end >= vh_stw_start) {
            __atomic_fetch_add(&vh_stw_total, end - vh_stw_start, __ATOMIC_RELAXED);
            __atomic_fetch_add(&vh_stw_count, 1, __ATOMIC_RELAXED);
        }
        vh_stw_start = 0;
    }
    if (vh_previous_observer) vh_previous_observer(event);
}
static void vh_observe_gc(void) {
    vh_previous_observer = GC_get_on_collection_event();
    GC_set_on_collection_event(vh_gc_event);
}
static inline void vh_qos_delta(int delta) { vh_http_overrides += delta; }
static JSValue vh_sample(JSContext *ctx, JSValueConst self, int argc, JSValueConst *argv) {
    if (!vh_thread_token)
        vh_thread_token = __atomic_add_fetch(&vh_thread_counter, 1, __ATOMIC_RELAXED);
    uint64_t sample[] = {
        vh_clock(CLOCK_MONOTONIC), vh_clock(CLOCK_THREAD_CPUTIME_ID), vh_thread_token,
        __atomic_load_n(&vh_stw_total, __ATOMIC_RELAXED),
        __atomic_load_n(&vh_stw_count, __ATOMIC_RELAXED), (uint64_t)vh_http_overrides
    };
    JSValue out = JS_NewArray(ctx);
    if (JS_IsException(out)) return out;
    for (uint32_t i = 0; i < sizeof(sample)/sizeof(sample[0]); ++i) {
        if (JS_DefinePropertyValueUint32(ctx, out, i, JS_NewFloat64(ctx, (double)sample[i]), JS_PROP_C_W_E) < 0) {
            JS_FreeValue(ctx, out);
            return JS_EXCEPTION;
        }
    }
    return out;
}
static int vh_install_host_probe(void *ptr) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, vh_observe_gc);
    JSContext *ctx = ptr;
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue fn = JS_NewCFunction(ctx, vh_sample, "__vhttpdHostSample", 0);
    int rc = JS_IsException(fn) ? -1 :
        JS_DefinePropertyValueStr(ctx, global, "__vhttpdHostSample", fn, JS_PROP_THROW);
    JS_FreeValue(ctx, global);
    return rc;
}
#endif
