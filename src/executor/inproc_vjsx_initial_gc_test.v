module executor

fn test_vjsx_initial_gc_keeps_headroom_and_defaults() {
	mib := uint(1024 * 1024)
	for invalid in ['', '0', '-1', '8foo', '65', '4294967304'] {
		assert vjsx_initial_gc_bytes(invalid, 128) == 4 * mib
	}
	assert vjsx_initial_gc_bytes('32', 48) == 4 * mib
	assert vjsx_initial_gc_bytes('32', 64) == 32 * mib
	assert vjsx_initial_gc_bytes('64', 128) == 64 * mib
}
