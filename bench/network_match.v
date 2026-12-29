module main

import egress
import netmatch
import time

// Report nanoseconds per lookup. Each sample batches lookups to amortize the clock.
fn main() {
	for n in [10, 100, 1000] {
		mut names := []string{}
		mut rules := []egress.Rule{}
		mut mixed := []egress.Rule{}
		block := egress.compile('IP-CIDR,192.0.2.0/24,lan') or { panic(err) }
		for i in 0 .. n {
			names << 's${i}.example.org'
			if i % 10 == 5 {
				mixed << block[0]
			} else {
				mixed << egress.Rule{ kind: 'DOMAIN', value: names.last(), outbound: 'x' }
			}
			rules << egress.Rule{ kind: 'DOMAIN-SUFFIX', value: names.last(), outbound: 'x' }
		}
		for pos, target in ['S0.EXAMPLE.ORG', 's${n - 1}.example.org', 'miss.example.org'] {
			for mode in ['host', 'suffix', 'mixed'] {
				list := if mode == 'mixed' { mixed } else { rules }
				count := if pos == 0 { 2048 } else { 20000 / n }
				mut samples := []i64{}
				mut hits := 0
				for _ in 0 .. 121 {
					start := time.sys_mono_now()
					for _ in 0 .. count {
						if mode == 'host' {
							if netmatch.matches_any(names, target) { hits++ }
						} else {
							if egress.decide(list, target, 443).number > 0 { hits++ }
						}
					}
					samples << i64(time.sys_mono_now() - start) / count
				}
				assert hits == if pos == 2 { 0 } else { count * samples.len }
				samples.sort()
				println('${mode} ${n} ${pos} ${samples[60]} ${samples[119]}')
			}
		}
	}
}
