# Sourced only inside tests/e2e-real.sh, which creates a disposable database.
# Never use an inherited DATABASE_URL or a real installation's files.
drill_sql() {
  PGPASSWORD="$db_password" "$psql_bin" -X -w -h 127.0.0.1 -p "$pg_port" -U vxcloud_e2e -d "$db_name" -v ON_ERROR_STOP=1 "$@"
}

upgrade_fixture() {
  local old="$work_root/old" current="$repo_root/examples/vxcloud"
  mkdir -p "$old"
  git -C "$repo_root" archive 948aadcd:examples/vxcloud app.mts lib schema-vxcloud-pgsql.sql app.json | tar -x -C "$old"
  drill_sql -f "$old/schema-vxcloud-pgsql.sql" >"$work_root/schema.log"
  drill_sql >>"$work_root/schema.log" <<'SQL'
INSERT INTO wcf_documents VALUES ('legacy','one','notes','item','{"_id":"item","n":1}'::jsonb);
INSERT INTO wcf_documents VALUES ('legacy','two','notes','item','{"_id":"item","n":2}'::jsonb);
INSERT INTO wcp_function_logs (log_id,env_id,function_name,request_id,status,duration_ms,created_ms)
  VALUES ('old','one','legacy','old-request',200,7,1);
SQL
  drill_sql -f "$current/migrate-operations.sql" -f "$current/migrate-0.8.sql" \
    -f "$current/migrate-tasks.sql" -f "$current/migrate-monitoring.sql" -f "$current/migrate-capacity.sql" >>"$work_root/schema.log"
  [[ "$(drill_sql -Atc "SELECT count(*) FROM wcp_function_logs WHERE log_id='old' AND trace_json IS NULL")" == 1 ]]
  verify_legacy
  echo 'PASS 0.4.1 schema upgrade, legacy log and separate environment documents'
}

verify_legacy() {
  [[ "$(drill_sql -Atc "SELECT body->>'n' FROM wcf_documents WHERE app_id='legacy' ORDER BY env_id")" == $'1\n2' ]]
}

rollback_fixture() {
  local old="$work_root/old"
  kill -TERM "$server_pid"
  wait "$server_pid" || true
  server_pid=''
  # Simulate a failed migration. No committed business row may change.
  if drill_sql >"$work_root/fault.log" 2>&1 <<'SQL'
BEGIN;
UPDATE wcf_documents SET body='{"_id":"item","n":9}'::jsonb WHERE app_id='legacy' AND env_id='one';
SELECT * FROM deliberately_missing_relation;
COMMIT;
SQL
  then echo 'fault injection did not fail' >&2; return 1; fi
  grep -iq 'deliberately_missing_relation' "$work_root/fault.log"
  verify_legacy
  # No live traffic. Old code does not enforce new policies. Keep Relay debug
  # disabled, preserve the same isolated DB, session, key and release directory.
  printf '%s\n' 'export default function disabled(ctx){return ctx.json({},404)}' >"$old/debug-entry.mts"
  sed -e "s|$repo_root/examples/vxcloud/tests/$test_entry|$old/app.mts|g" \
      -e "s|$repo_root/examples/vxcloud|$old|g" -e 's/enable_network = true/enable_network = false/g' \
      "$work_root/vhttpd.toml" >"$work_root/old.toml"
  "$vhttpd_bin" --config "$work_root/old.toml" >"$work_root/old.log" 2>&1 &
  server_pid=$!
  for _ in $(seq 1 480); do
    kill -0 "$server_pid" || { tail -12 "$work_root/old.log"; return 1; }
    if curl -fsS "$VXCLOUD_BASE_URL/healthz" >/dev/null 2>&1; then break; fi
    sleep .25
  done
  node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import fs from 'node:fs';
const {env,token,foreign}=JSON.parse(fs.readFileSync(process.env.VXCLOUD_DRILL_FILE,'utf8'));
const call=id=>fetch(process.env.VXCLOUD_BASE_URL+'/v1/'+id+'/functions/todo',{
  method:'POST',headers:{authorization:'Bearer '+token,'content-type':'application/json'},body:'{}'});
const response=await call(env);
assert.equal(response.status,200);
const {result}=await response.json();
assert.equal(result.ver,'v1');
assert.equal(result.count,1);
assert.equal((await call(foreign)).status,401);
console.log('PASS injected SQL abort and 0.4.1 application rollback, session, release, data and foreign denial');
JS
}
