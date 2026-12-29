module main

import dispatch
import time

fn main() {
	for n in [10, 16, 100, 128, 1000] {
		mut rules := []RuntimeRouteRule{}
		for i in 0 .. n {
			rules << RuntimeRouteRule{ match_host: ['app${i}.test'], match_path: ['/v1/*'], status: i + 1 }
		}
		rt := HttpRoutingRuntime{ rules: rules }
		for pos in [0, n - 1, n] {
			ex := dispatch.http_request_exchange(
				method:  'GET'
				path:    '/v1/test'
				headers: {
					'host': 'app${pos}.test'
				}
			)
			batch := if pos == 0 { 1024 } else { 8192 / n }
			mut measured := i64(0)
			mut samples := []i64{}
			for round in 0 .. 2051 {
				start := time.sys_mono_now()
				mut total := 0
				for _ in 0 .. batch {
					if hit := rt.match_compiled_http_exchange(ex) { total += hit.status }
				}
				elapsed := time.sys_mono_now() - start
				assert total == if pos < n { batch * (pos + 1) } else { 0 }
				if round >= 50 {
					measured += elapsed
					samples << elapsed / batch
				}
			}
			samples.sort()
			println('${n} ${pos} ${samples[1000]} ${samples[1900]} ${samples[1980]} ${i64(batch) * samples.len * 1000000000 / measured}')
		}
	}
}
