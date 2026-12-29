module config

import crypto.sha256
import os
import netmatch
import runtime_plan

const edge_toml = 'version=2
[listeners.web]
protocol="http"
transport="tcp"
host="127.0.0.1"
port=18080
[listeners.web.client_address]
mode="xff"
trusted_proxies=["10.0.0.0/8"]
[adapters.reply]
kind="fixed-response"
[adapters.reply.options]
status="200"
[[pipelines]]
id="site"
ingress="listener:web"
match.paths=["*"]
match.host_suffixes=["example.com"]
match.source_cidrs=["192.0.2.0/24","2001:db8::/32"]
egress="adapter:reply"
'

fn test_network_toml_strict() ! {
	cfg := decode_v2_config_strict(edge_toml)!
	plan := compile_v2_runtime_plan(cfg, '', false)!
	l := plan.listeners['web']
	assert l.source_enabled
	mut facts := netmatch.Facts{ source: l.trust.resolve('10.0.0.1', ['192.0.2.1']) }
	assert facts.source.ip == '192.0.2.1'
	rule := plan.pipelines[0].match.network
	assert !isnil(rule)
	assert rule.check('www.example.com:80', mut facts) == .matched
	assert rule.check('notexample.com', mut facts) == .host_suffix
	for line in ['match.source_countries=[]', 'match.source_countries=["JP"]',
		'match.source_countries=1', 'match.source_country=["JP"]', 'match.source_countries=[true]'] {
		c := decode_v2_config_strict(edge_toml + line) or { continue }
		compile_v2_runtime_plan(c, '', false) or { continue }
		assert false, line
	}
	for bad in ['0.0.0.0/0', '::/0', '1.2.3.4/33', '2001:db8::/129', '::ffff:0.0.0.0/96'] {
		c := decode_v2_config_strict(edge_toml.replace('10.0.0.0/8', bad))!
		compile_v2_runtime_plan(c, '', false) or { continue }
		assert false, bad
	}
}

fn test_geoip_config_load_is_lazy_and_pinned() ! {
	path := os.getenv('VHTTPD_TEST_MMDB')
	if path == '' { return }
	digest := sha256.hexhash(os.read_file(path)!)
	db := '[network.geoip]\ndatabase="${os.file_name(path)}"\nsha256="${digest}"'
	src := os.join_path(os.dir(path), 'edge.toml')
	bad := db.replace(digest, '0'.repeat(64))
	compile_v2_runtime_plan(decode_v2_config_strict(edge_toml + bad)!, src, false)!
	config_text := edge_toml.replace('192.0.2.0/24', '81.2.69.0/24') + 'match.source_countries=["GB"]\n'
	if _ := compile_v2_runtime_plan(decode_v2_config_strict(config_text + bad)!, src, false) {
		assert false
	}
	plan := compile_v2_runtime_plan(decode_v2_config_strict(config_text + db)!, src, false)!
	projected := runtime_plan_apply_cli_overrides([], VhttpdConfig{}, plan, 'web')
	assert !isnil(projected.cache_geo)
	assert projected.cache_geo.digest == digest
	mut facts := netmatch.Facts{ source: plan.listeners['web'].trust.resolve('10.0.0.1', ['81.2.69.142']) }
	assert plan.pipelines[0].match.network.check('example.com', mut facts) == .matched
}

fn test_source_plan_replacement_diff() ! {
	before := compile_v2_runtime_plan(decode_v2_config_strict(edge_toml)!, '', false)!
	changed := compile_v2_runtime_plan(decode_v2_config_strict(edge_toml.replace('192.0.2.0/24', '192.0.2.0/25'))!, '', false)!
	assert runtime_plan.diff_runtime_plan_replacement(before, changed).changed_pipelines == ['site']
	trust := compile_v2_runtime_plan(decode_v2_config_strict(edge_toml.replace('10.0.0.0/8', '10.0.0.0/16'))!, '', false)!
	assert runtime_plan.diff_runtime_plan_replacement(before, trust).restart_listeners == ['web']
}

fn test_cache_vary_validation_and_plan_replacement() ! {
	base := 'version=2
[listeners.web]
protocol="http"
transport="tcp"
host="127.0.0.1"
port=18181
[adapters.reply]
kind="fixed-response"
options.status="200"
[[pipelines]]
id="site"
ingress="listener:web"
match.paths=["*"]
policies=["policy:cache/page"]
egress="adapter:reply"
[policies.cache.page]
ttl_ms=30000
'
	plain := compile_v2_runtime_plan(decode_v2_config_strict(base)!, '', false)!
	empty := compile_v2_runtime_plan(decode_v2_config_strict(base + 'vary=[]')!, '', false)!
	assert !plain.listeners['web'].source_enabled
	assert runtime_plan.diff_runtime_plan_replacement(plain, empty).changed_pipelines.len == 0
	ip := compile_v2_runtime_plan(decode_v2_config_strict(base + 'vary=["source_ip"]')!, '', false)!
	assert ip.listeners['web'].source_enabled
	assert runtime_plan.diff_runtime_plan_replacement(plain, ip).changed_pipelines == ['site']
	for bad in ['"source_ip"', '[1]', '["country"]', '["source_ip","source_ip"]', '["source_country"]'] {
		c := decode_v2_config_strict(base + 'vary=' + bad) or { continue }
		compile_v2_runtime_plan(c, '', false) or { continue }
		assert false, bad
	}
}
