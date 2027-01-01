module executor

import vjsx

fn test_host_probe_accounts_for_collection_and_releases_override() ! {
	$if vjsx_host_profile ? {
		mut session := vjsx.new_runtime_session()
		defer { session.close() }
		ctx := session.context()
		assert C.vh_install_host_probe(ctx.ref_ptr()) >= 0
		first := ctx.eval('globalThis.beforeHost = __vhttpdHostSample(); beforeHost[5]')!
		assert first.to_string() == '0'
		first.free()
		token := begin_vjsx_http_thread()
		gc_collect()
		middle := ctx.eval('globalThis.midHost = __vhttpdHostSample(); midHost[5]')!
		end_vjsx_http_thread(token)
		assert middle.to_bool() == (token != unsafe { nil })
		middle.free()
		check := ctx.eval('const a = beforeHost, b = midHost, c = __vhttpdHostSample(); b[0] > a[0] && b[1] >= a[1] && b[2] === a[2] && b[3] > a[3] && b[4] > a[4] && c[5] === 0')!
		defer { check.free() }
		assert check.to_bool()
	}
}
