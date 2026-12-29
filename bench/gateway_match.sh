#!/usr/bin/env bash
# Exercise the production compiled route scan, without unrelated worker/tls dependencies.
set -euo pipefail
cd "$(dirname "$0")/.."
base=$(git rev-parse --verify "${1:-2252129b}^{commit}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git archive "$base" src/netmatch src/dispatch src/http_routing_runtime.v | tar -xf - -C "$work"
flags=(-cc clang)
if [[ ${GATEWAY_PAIRED:-0} == 1 ]]; then flags+=(-d gateway_paired); fi
for side in base new; do
  src="$PWD/src"
  if [[ $side == base ]]; then src="$work/src"; fi
  dest="$work/$side"
  mkdir -p "$dest/dispatch"
  cp -R "$src/netmatch" "$dest/"
  cp "$src"/dispatch/{http,http_match,exchange}.v "$dest/dispatch/"
  {
    printf 'module main\nimport dispatch\nimport netmatch\nimport regex\n'
    sed -n '/^pub struct RuntimeRouteRule {/,/^}/p; /^struct HttpRoutingRuntime {/,/^}/p; /^fn (rt HttpRoutingRuntime) match_compiled_http_exchange/,/^fn (rt HttpRoutingRuntime) static_root/{ /^fn (rt HttpRoutingRuntime) static_root/!p; }; /^fn match_path(/,/^fn (r RuntimeRouteRule) rewrite_target/{ /^fn (r RuntimeRouteRule) rewrite_target/!p; }' "$src/http_routing_runtime.v"
  } > "$dest/routes.v"
  cp bench/gateway_match.v "$dest/main.v"
  v -prod "${flags[@]}" -path "$dest|@vlib|@vmodules" -o "$work/run-$side" "$dest"
done
if [[ ${GATEWAY_PAIRED:-0} == 1 ]]; then
  # Keep adjacent observations together to distinguish drift from a code change.
  for group in {1..16}; do
    for side in base new new base; do
      "$work/run-$side" | awk -v side="$side" '{print side,$0}'
    done
  done
  exit 0
fi
for run in {1..7}; do
  order=(base new)
  if (( run % 2 == 0 )); then order=(new base); fi
  for side in "${order[@]}"; do
    "$work/run-$side" | awk -v side="$side" '{print side,$0}'
  done
done > "$work/results"
echo 'build rules position p50_ns p95_ns p99_ns lookups_per_sec (median of seven batched runs)'
for col in 4 5 6 7; do
  LC_ALL=C sort -k1,1 -k2,2n -k3,3n -k"$col","$col"n "$work/results" |
    awk -v col="$col" 'NR%7==4 {print $1,$2,$3,$col}'
done | awk '{key=$1 FS $2 FS $3; p[key]=p[key] FS $4; if (++n[key]==4) print key p[key]}'
