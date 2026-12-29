#!/usr/bin/env bash
# Compare the previous matcher and this checkout with the same V and C compiler.
set -euo pipefail
cd "$(dirname "$0")/.."
base=$(git rev-parse --verify "${1:-0d3a7d41}^{commit}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git archive "$base" src/egress src/http_routing_runtime.v | tar -xf - -C "$work"
# Lift the old private HTTP helper into an isolated module without linking the server.
mkdir "$work/src/netmatch"
{
  echo 'module netmatch'
  sed -n '/^fn route_match_string_list(/,/^}/p' "$work/src/http_routing_runtime.v"
  echo 'pub fn matches_any(patterns []string, value string) bool { return route_match_string_list(patterns, value, true) }'
} > "$work/src/netmatch/base.v"
v -prod -cc clang -path "$work/src|@vlib|@vmodules" -o "$work/base" bench/network_match.v
v -prod -cc clang -path "$PWD/src|@vlib|@vmodules" -o "$work/new" bench/network_match.v
for i in {1..7}; do
  order=(base new)
  if (( i % 2 == 0 )); then order=(new base); fi
  for side in "${order[@]}"; do
    "$work/$side" | awk -v side="$side" '{print side, $0}'
  done
done > "$work/results"
# Median across runs for each percentile, not the tail of just one run.
echo 'predicate size position base_p50 new_p50 base_p99 new_p99 (ns/batched lookup)'
for col in 5 6; do
  LC_ALL=C sort -k1,1 -k2,2 -k3,3n -k4,4n -k"$col","$col"n "$work/results" |
    awk -v col="$col" 'NR%7==4 {print $1,$2,$3,$4,$col}'
done | awk '{key=$2 FS $3 FS $4; n[$1,key]++; val[$1,key,n[$1,key]]=$5}
  END {for(k in n) {split(k,p,SUBSEP); if(p[1]=="base") {
    key=p[2];print key,val["base",key,1],val["new",key,1],val["base",key,2],val["new",key,2]
  }}}' | LC_ALL=C sort -k1,1 -k2,2n -k3,3n
