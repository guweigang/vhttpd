module main

import time
import egress
import netmatch

fn main() {
	for n in [10, 100, 1000] {
		for mode in ['domain', 'suffix', 'mixed', 'cidr'] {
			mut rules := []egress.Rule{}
			for i in 0 .. n {
				if mode == 'cidr' || (mode == 'mixed' && i % 10 == 5) {
					rules << egress.Rule{ kind: 'IP-CIDR', cidr: netmatch.compile_cidr('10.${i / 256}.${i % 256}.0/24')!, outbound: 'x' }
				} else {
					rules << egress.Rule{
						kind:     if mode == 'suffix' {
							'DOMAIN-SUFFIX'
						} else {
							'DOMAIN'
						}
						value:    's${i}.example.org'
						outbound: 'x'
					}
				}
			}
			for pos, i in [0, n - 1, n] {
				mut host := 's${i}.example.org'
				if mode == 'suffix' { host = 'x.' + host }
				if mode == 'cidr' { host = '10.${i / 256}.${i % 256}.1' }
				count := if pos == 0 { 512 } else { 4000 / n }
				mut samples := []i64{}
				mut hits := 0
				for _ in 0 .. 101 {
					start := time.sys_mono_now()
					for _ in 0 .. count { hits += egress.decide(rules, host, 443).number }
					samples << i64(time.sys_mono_now() - start) / count
				}
				if hits != [1, n, 0][pos] * count * samples.len { panic('wrong rule') }
				samples.sort()
				println('${mode} ${n} ${pos} ${samples[50]} ${samples[99]}')
				if pos == 1 {
					mut matcher := egress.new_matcher(rules)
					url := 'https://' + host + '/'
					if matcher.resolve(url)!.number != n { panic('cache warmup') }
					mut cached := []i64{}
					mut count_hits := 0
					for _ in 0 .. 101 {
						start := time.sys_mono_now()
						for _ in 0 .. 128 {
							count_hits += matcher.resolve(url)!.number
						}
						cached << i64(time.sys_mono_now() - start) / 128
					}
					if count_hits != n * 128 * cached.len { panic('wrong cached rule') }
					cached.sort()
					println('cache-${mode} ${n} ${pos} ${cached[50]} ${cached[99]}')
				}
			}
		}
	}
}
