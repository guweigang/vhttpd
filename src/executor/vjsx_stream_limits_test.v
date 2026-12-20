module executor

fn test_vjsx_plugin_stream_bounds_next_and_return() ! {
	for cancel in [false, true] {
		mut session := InProcVjsxRuntimeSessionFactory.new(VjsxRuntimeFacadeConfig{})!
		defer { session.close() }
		host := VjsxLaneHost{ session: session, promise_timeout_ms: 60 }
		value := host.context().eval('({[Symbol.asyncIterator]() { return this; },
			n: 0, next() { return this.n++ ? new Promise(()=>{}) : {value: {n: 1}}; },
			return() { return new Promise(()=>{}); }})')!
		defer { value.free() }
		stream := host.open_plugin_stream(value)!
		defer { stream.free() }
		mut failure := ''
		host.consume_plugin_stream(stream, fn [cancel] (frame string) !bool {
			assert frame == '{"n":1}'
			return !cancel
		}) or { failure = err.msg() }
		assert failure == 'inproc_vjsx_executor_promise_timeout', failure
		assert session.is_interrupted()
	}
}

fn test_vjsx_plugin_stream_completes_or_cancels_without_poisoning_lane() ! {
	mut session := InProcVjsxRuntimeSessionFactory.new(VjsxRuntimeFacadeConfig{})!
	defer { session.close() }
	host := VjsxLaneHost{ session: session }
	assert session.engine_limits().memory_limit_bytes == 128 * 1024 * 1024
	assert session.engine_limits().default_turn_timeout_ms == 5000
	for more in [true, false] {
		value := host.context().eval('(async function* () {
			try { yield await Promise.resolve("first"); }
			finally { globalThis.iteratorClosed = true; }
		})()')!
		defer { value.free() }
		stream := host.open_plugin_stream(value)!
		defer { stream.free() }
		done := host.consume_plugin_stream(stream, fn [more] (frame string) !bool {
			assert frame == '"first"'
			return more
		})!
		assert done == more
		closed := host.context().eval('(() => { const closed = globalThis.iteratorClosed; globalThis.iteratorClosed = false; return closed; })()')!
		defer { closed.free() }
		assert closed.to_bool()
		assert !session.is_interrupted()
	}
}
