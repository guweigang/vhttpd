// This header is linked only into the standalone benchmark executable.
#include <gc/gc.h>
#include <time.h>
#include <sys/resource.h>

static unsigned long long stopped_at, paused_ns, longest_ns, pauses;
static unsigned long long bench_clock_ns(clockid_t id) {
    struct timespec ts;
    if (clock_gettime(id, &ts)) abort();
    return (unsigned long long)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

// Boehm serializes collection callbacks under its allocator lock.
// Do not allocate, log or take another lock here.
static void GC_CALLBACK bench_event(GC_EventType event) {
    if (event == GC_EVENT_POST_STOP_WORLD) {
        stopped_at = bench_clock_ns(CLOCK_MONOTONIC);
    } else if (event == GC_EVENT_PRE_START_WORLD && stopped_at) {
        unsigned long long ns = bench_clock_ns(CLOCK_MONOTONIC) - stopped_at;
        paused_ns += ns;
        if (ns > longest_ns) longest_ns = ns;
        pauses++;
        stopped_at = 0;
    }
}
static void bench_start(void) {
    GC_set_on_collection_event(bench_event);
}
static unsigned long long bench_cpu(void) {
    return bench_clock_ns(CLOCK_PROCESS_CPUTIME_ID);
}
static void bench_finish(void) {
    GC_set_on_collection_event(NULL);
    struct rusage u;
    if (getrusage(RUSAGE_SELF, &u)) abort();
    unsigned long long rss = u.ru_maxrss;
#ifndef __APPLE__
    rss *= 1024;
#endif
    printf("resources %llu %llu %llu %llu\n",rss,pauses,paused_ns,longest_ns);
}
