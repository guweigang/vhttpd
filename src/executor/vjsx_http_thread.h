#ifndef VHTTPD_VJSX_HTTP_THREAD_H
#define VHTTPD_VJSX_HTTP_THREAD_H
#include <pthread.h>
#include <pthread/qos.h>

// A scoped override never lowers the thread's existing priority. The HTTP
// worker can be reused immediately after dispatch without inheriting it.
static inline void *vhttpd_http_override(void) {
    return pthread_override_qos_class_start_np(pthread_self(), QOS_CLASS_USER_INITIATED, 0);
}
static inline void vhttpd_http_restore(void *token) {
    if (token) pthread_override_qos_class_end_np((pthread_override_t)token);
}
#endif
