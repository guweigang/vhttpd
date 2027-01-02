#!/usr/bin/env bash
# Run an immutable test copy. The application and real project trees stay untouched.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
: "${VHTTPD_BIN:?set absolute path to the RC vhttpd binary}"
: "${POLLYD_BIN:?set absolute path to local pollyd}"
[[ "$VHTTPD_BIN" = /* && "$POLLYD_BIN" = /* && -x "$VHTTPD_BIN" && -x "$POLLYD_BIN" ]]
export SOAK_SECONDS="${SOAK_SECONDS:-600}"
export SOAK_DB="${SOAK_DB:-memory}"
[[ "$SOAK_DB" = memory || "$SOAK_DB" = file ]]
export SOAK_LANES="${SOAK_LANES:-4}"
[[ "$SOAK_LANES" = 2 || "$SOAK_LANES" = 4 ]]
SOAK_DIR=$(mktemp -d /tmp/vxrc.XXXXXX)
export SOAK_DIR
# Cover the one-hour run plus fixture setup and the final tenant checks.
export VXCLOUD_WECHAT_SESSION_SECONDS=7200
echo "$SOAK_DIR"
target="$SOAK_DIR/examples/vxcloud"
mkdir -p "$target/tests" "$target/cli"
cp -R app.json app.mts component.toml debug-entry.mts lib console *.sql "$target/"
cp -R cli/*.mjs cli/node_modules "$target/cli/"
cp tests/{loopback-config.sh,e2e-entry.mts,rc-soak.mjs,rc-observe.py} "$target/tests/"
# Use the same lifecycle, schema and fixture broker as real E2E. Select a
# private database and the long-run driver only in the test copy.
sed -e 's|tests/e2e-real.mjs|tests/rc-soak.mjs|' -e 's/^test_network=true/test_network=false/' \
    -e 's/^export VXCLOUD_CALLS_PER_MINUTE=.*/export VXCLOUD_CALLS_PER_MINUTE=1200/' \
    -e 's/^export VXCLOUD_EVENT_BYTES_PER_MINUTE=.*/export VXCLOUD_EVENT_BYTES_PER_MINUTE=1048576/' \
    -e 's/^export VXCLOUD_ADMIN_TOKEN=.*/export VXCLOUD_ADMIN_TOKEN="$(openssl rand -hex 32)"/' \
    -e 's/^export VXCLOUD_MASTER_KEY=.*/export VXCLOUD_MASTER_KEY="$(openssl rand -hex 32)"/' \
    -e '/^server_pid=\$!/a\
export SOAK_PID=$server_pid
' tests/e2e-real.sh >"$target/tests/run.sh"
if [[ "$SOAK_DB" = file ]]; then
  export SOAK_POLLY="${POLLYD_BIN%/*}/polly"
  [[ -x "$SOAK_POLLY" ]]
  sed -e '/^  "\$POLLYD_BIN" --db vxcloud=memory/i\
  "$SOAK_POLLY" init --engine file "$work_root/test.db" >"$work_root/init.log"
' -e 's/--db vxcloud=memory/--db "vxcloud=file:$work_root\/test.db"/' "$target/tests/run.sh" >"$target/tests/file.sh"
  grep -q 'vxcloud=file:' "$target/tests/file.sh"
  mv "$target/tests/file.sh" "$target/tests/run.sh"
fi
unset VXCLOUD_UPGRADE_DRILL VXCLOUD_LEGACY_PREVIEW
cd "$target"
# Change only the disposable listener fixture for the lane count control.
if [[ "$SOAK_LANES" = 2 ]]; then
  sed 's/^thread_count = 4$/thread_count = 2/' tests/loopback-config.sh >tests/alternate.sh
  mv tests/alternate.sh tests/loopback-config.sh
fi
shasum -a 256 "$VHTTPD_BIN" "$POLLYD_BIN" app.mts app.json component.toml lib/*.mjs lib/cloud/*.mjs cli/*.mjs console/*.js console/*.mjs console/index.html *.sql >"$SOAK_DIR/manifest"
export HOME_PROJECTS="$HOME/WeChatProjects" HOME="$SOAK_DIR"
bash tests/run.sh >"$SOAK_DIR/run.log" 2>&1 &
driver=$!
for _ in $(seq 1 180); do
  kill -0 "$driver" 2>/dev/null || break
  if grep -qs '"op":"start"' "$SOAK_DIR/samples.jsonl"; then
    python3 tests/rc-observe.py "$SOAK_DIR" >"$SOAK_DIR/observer.log" 2>&1 &
    observer=$!
    break
  fi
  sleep 1
done
wait "$driver"
if [[ -n "${observer:-}" ]]; then wait "$observer"; fi
shasum -a 256 -c "$SOAK_DIR/manifest" >"$SOAK_DIR/verified"
