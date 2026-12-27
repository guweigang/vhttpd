module main

import time

#include "@VMODROOT/bench/regression/metrics.h"

fn C.bench_start()
fn C.bench_cpu() u64
fn C.bench_finish()

// Each scenario runs in its own process. Setup and warm-up are outside the
// timing window. Peak RSS includes the fixture. Printing happens last.
fn measure(n int, operation fn (int) !) ! {
	for i in 0 .. n / 10 {
		operation(i)!
	}
	mut samples := []i64{len: n}
	C.bench_start()
	cpu := C.bench_cpu()
	start := time.sys_mono_now()
	for i in 0 .. n {
		before := time.sys_mono_now()
		operation(i)!
		samples[i] = time.sys_mono_now() - before
	}
	elapsed := time.sys_mono_now() - start
	used := C.bench_cpu() - cpu
	C.bench_finish()
	println('window ${elapsed} ${used}')
	println(samples)
}
