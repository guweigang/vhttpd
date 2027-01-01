// Link against the staged QuickJS sources, without VJSX or a server.
#include <assert.h>
#include <string.h>
#include "quickjs.h"

static double eval(JSContext *ctx, const char *s) {
    JSValue value = JS_Eval(ctx, s, strlen(s), "gc-test", JS_EVAL_TYPE_GLOBAL);
    double result = -1;
    assert(!JS_IsException(value));
    assert(JS_ToFloat64(ctx, &result, value) == 0);
    JS_FreeValue(ctx, value);
    return result;
}

int main(void) {
    JSRuntime *rt = JS_NewRuntime();
    JSContext *ctx = JS_NewContext(rt);
    assert(ctx);
    JS_SetGCThreshold(rt, (size_t)-1);
    double before = eval(ctx, "__vhttpdAutoGC(1)");
    double ns = eval(ctx, "__vhttpdAutoGC()");
    JS_RunGC(rt);
    assert(eval(ctx, "__vhttpdAutoGC(1)") == before);
    assert(eval(ctx, "__vhttpdAutoGC()") == ns);
    JS_SetGCThreshold(rt, 0);
    eval(ctx, "globalThis.testCycle = {}; testCycle.self = testCycle; 0");
    assert(eval(ctx, "__vhttpdAutoGC(1)") > before);
    assert(eval(ctx, "__vhttpdAutoGC()") > ns);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
    return 0;
}
