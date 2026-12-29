#!/bin/bash
set -eu
src=$(cd "$1" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
mkdir "$out/common" "$out/constant"
cp "$src"/rules/common/{domain,domain_suffix,ipcidr}.go "$out/common/"
cp bench/hy2_compare/rules.go "$out/"
echo 'module github.com/metacubex/mihomo
go 1.22' > "$out/go.mod"
echo 'package common
import "errors"
type Base struct{}
var errPayload = errors.New("bad prefix")' > "$out/common/base.go"
echo 'package constant
import "net/netip"
type RuleType int
const ( Domain RuleType=iota; DomainSuffix; IPCIDR; SrcIPCIDR )
type RuleMatchHelper struct{ ResolveIP func() }
type Rule interface{Match(*Metadata,RuleMatchHelper)(bool,string)}
type Metadata struct{Host,SniffHost string; SrcIP,DstIP netip.Addr}' > "$out/constant/metadata.go"
sed -n '/^func (m \*Metadata) RuleHost()/,/^}/p' "$src/constant/metadata.go" >> "$out/constant/metadata.go"
(cd "$out"; go build -o rules-go .)
v -prod -cc clang -gc boehm -path "$PWD/src|@vlib|@vmodules" -o "$out/rules-v" bench/hy2_compare/rules.v
for impl in go v v go go v; do
 "$out/rules-$impl" | sed "s/^/$impl /"
done
