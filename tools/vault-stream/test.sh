#!/bin/sh
set -eu
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
openssl rand -hex 32 >"$tmp/key"
openssl rand -hex 32 >"$tmp/other"
openssl rand -out "$tmp/in" 2100000
"$1" seal "$tmp/key" "$tmp/in" "$tmp/sealed"
"$1" open "$tmp/key" "$tmp/sealed" "$tmp/back"
cmp "$tmp/in" "$tmp/back"
if "$1" open "$tmp/other" "$tmp/sealed" "$tmp/wrong";then exit 1;fi
head -c 1048617 "$tmp/sealed" >"$tmp/truncated"
if "$1" open "$tmp/key" "$tmp/truncated" "$tmp/partial";then exit 1;fi
printf x >>"$tmp/sealed"
if "$1" open "$tmp/key" "$tmp/sealed" "$tmp/modified";then exit 1;fi
test ! -e "$tmp/wrong" && test ! -e "$tmp/partial" && test ! -e "$tmp/modified" || exit 1
echo 'PASS: authenticated multi-block round trip, wrong key, truncation and trailing bytes'
