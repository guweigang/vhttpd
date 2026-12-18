#!/usr/bin/env bash
set -euo pipefail

export HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1
export HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1

bottle_dir="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/vhttpd-intel-bottles.XXXXXX")"
trap 'rm -rf "$bottle_dir"' EXIT

fetch_bottle() {
  local package="$1" version="$2" checksum="$3" token archive
  archive="$bottle_dir/$package--$version.sonoma.bottle.tar.gz"
  token="$(curl -fsS --retry 3 --max-time 60 \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:homebrew/core/$package:pull" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
  curl -fsSL --retry 3 --max-time 120 -H "Authorization: Bearer $token" \
    "https://ghcr.io/v2/homebrew/core/$package/blobs/sha256:$checksum" -o "$archive"
  printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c >&2
  printf '%s\n' "$archive"
}

# Use the Intel bottles verified by the previous stable build. Homebrew's newer
# mysql-client and ripgrep no longer have Intel bottles.
zlib="$(fetch_bottle zlib-ng-compat 2.3.3_1 e449db4f2bd6dfa5bf1931f053ed2be4406a04408754e300323a8de68156a2a9)"
mysql="$(fetch_bottle mysql-client 26.7.0 8f98c6afa096b5f28cc5817fa102885646bb24c9a312670a117f5397ed495f88)"
ripgrep="$(fetch_bottle ripgrep 15.2.0 1218ff07ff11402fc41e7cd2f52d4dc1ba50fde0568713e473c14e1cde51ef39)"
# Use the runner's compatible SDKs. Re-resolving an older bottle's dependencies
# against today's formulas can rebuild CMake and replace the runner's OpenSSL.
for package in libpq openssl@3 pkgconf sqlite zstd pcre2; do
  if ! brew list --versions "$package"; then
    printf 'Required Intel runner dependency is missing: %s\n' "$package" >&2
    exit 1
  fi
done
if ! brew list --versions bdw-gc; then
  brew install bdw-gc
fi
brew install --formula --ignore-dependencies "$zlib"
brew install --formula --ignore-dependencies "$mysql" "$ripgrep"
"$(brew --prefix mysql-client)/bin/mysql" --version
"$(brew --prefix ripgrep)/bin/rg" --version
