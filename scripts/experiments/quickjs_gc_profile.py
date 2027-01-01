"""Stage an instrumented QuickJS-NG for a disposable POSIX VJSX benchmark."""
from pathlib import Path
import shutil
import sys


def instrument(source):
    def replace(old, new):
        nonlocal source
        if source.count(old) != 1:
            raise ValueError(f"unsupported QuickJS source near {old!r}")
        source = source.replace(old, new)

    field = '    size_t malloc_gc_threshold;'
    replace(field, field + """
    uint64_t auto_gc_ns, auto_gc_count;
""")
    trigger = 'static void js_trigger_gc(JSRuntime *rt, size_t size)'
    replace(trigger, """
static uint64_t profile_mono_ns(void)
{
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) != 0)
        abort();
    return (uint64_t)now.tv_sec * 1000000000ULL + now.tv_nsec;
}

""" + trigger)
    tail = '        rt->malloc_gc_threshold = rt->malloc_state.malloc_size +'
    replace('        JS_RunGC(rt);\n' + tail, """        uint64_t start_ns = profile_mono_ns();
        JS_RunGC(rt);
        rt->auto_gc_ns += profile_mono_ns() - start_ns;
        rt->auto_gc_count++;
""" + tail)
    # Return a number without allocating an object or logging inside the hook.
    new_context = 'JSContext *JS_NewContext(JSRuntime *rt)'
    replace(new_context, """
static JSValue profile_auto_gc(JSContext *ctx, JSValueConst self,
                               int argc, JSValueConst *argv)
{
    JSRuntime *rt = JS_GetRuntime(ctx);
    return JS_NewFloat64(ctx, (double)(argc ? rt->auto_gc_count : rt->auto_gc_ns));
}

static int install_auto_gc_profile(JSContext *ctx)
{
    JSValue global = JS_GetGlobalObject(ctx);
    JSValue fn = JS_NewCFunction(ctx, profile_auto_gc, "__vhttpdAutoGC", 0);
    int rc = JS_IsException(fn) ? -1 :
        JS_DefinePropertyValueStr(ctx, global, "__vhttpdAutoGC", fn, JS_PROP_THROW);
    JS_FreeValue(ctx, global);
    return rc < 0 ? -1 : 0;
}

""" + new_context)
    replace('        JS_AddPerformance(ctx)) {', '''        JS_AddPerformance(ctx) ||
        install_auto_gc_profile(ctx)) {''')
    return source


if __name__ == "__main__":
    src, dst = map(Path, sys.argv[1:])
    code = instrument((src / "quickjs.c").read_text())
    dst.mkdir()
    for path in src.iterdir():
        if path.suffix in {".c", ".h"} and path.name != "quickjs.c":
            shutil.copyfile(path, dst / path.name)
    (dst / "quickjs.c").write_text(code)
