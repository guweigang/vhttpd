package main

import (
	"fmt"
	R "github.com/metacubex/mihomo/common"
	C "github.com/metacubex/mihomo/constant"
	"net/netip"
	"sort"
	"time"
)

func decide(rules []C.Rule, m *C.Metadata, host string, ip bool) int {
	if ip {
		m.DstIP = netip.MustParseAddr(host)
	}
	for i, r := range rules {
		if ok, _ := r.Match(m, C.RuleMatchHelper{}); ok {
			return i + 1
		}
	}
	return 0
}
func main() {
	for _, n := range []int{10, 100, 1000} {
		for _, mode := range []string{"domain", "suffix", "mixed", "cidr"} {
			var rules []C.Rule
			for i := 0; i < n; i++ {
				s := fmt.Sprintf("s%d.example.org", i)
				switch {
				case mode == "cidr" || mode == "mixed" && i%10 == 5:
					r, e := R.NewIPCIDR(fmt.Sprintf("10.%d.%d.0/24", i/256, i%256), "x", R.WithIPCIDRNoResolve(true))
					if e != nil {
						panic(e)
					}
					rules = append(rules, r)
				case mode == "suffix":
					rules = append(rules, R.NewDomainSuffix(s, "x"))
				default:
					rules = append(rules, R.NewDomain(s, "x"))
				}
			}
			for pos, i := range []int{0, n - 1, n} {
				host := fmt.Sprintf("s%d.example.org", i)
				if mode == "suffix" {
					host = "x." + host
				}
				if mode == "cidr" {
					host = fmt.Sprintf("10.%d.%d.1", i/256, i%256)
				}
				count := 4000 / n
				if pos == 0 {
					count = 512
				}
				var samples []int64
				hits := 0
				m := &C.Metadata{Host: host}
				for j := 0; j < 101; j++ {
					start := time.Now()
					for k := 0; k < count; k++ {
						hits += decide(rules, m, host, mode == "cidr")
					}
					samples = append(samples, time.Since(start).Nanoseconds()/int64(count))
				}
				if hits != []int{1, n, 0}[pos]*count*len(samples) {
					panic("incorrect decision")
				}
				sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
				fmt.Println(mode, n, pos, samples[50], samples[99])
			}
		}
	}
}
