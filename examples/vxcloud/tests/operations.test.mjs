import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {readPlatformConfig} from '../lib/config.mjs';
import {backupAction} from '../lib/backups.mjs';
import {audited,expiredSnapshots,runBackupTick} from '../lib/operations.mjs';

const now = Date.now(), day = 86400000;
const auto = age => ({automatic:true,created:now-age*day});
const items = [auto(10),auto(3),auto(1),{automatic:false,created:1},{damaged:true,automatic:true,created:1}];
assert.deepEqual(expiredSnapshots(items,{keepCount:7,keepDays:5},now),[items[0]]);
assert.deepEqual(expiredSnapshots(items,{keepCount:1,keepDays:0},now),[items[1],items[0]]);
assert.deepEqual(expiredSnapshots([items[0]],{keepCount:1,keepDays:1},now),[]);

const root = fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-jobs-'));
const config = readPlatformConfig({VXCLOUD_DATA_ROOT:root,VXCLOUD_MASTER_KEY:'temporary-backup-test-key'});
const env = {env_id:'env_sample',project_id:'prj_sample'};
const keys = [env.project_id,env.env_id];
const rule = {env_id:env.env_id,interval_hours:24,keep_days:7,keep_count:1,next_ms:now};
const runtime = {storageForEnvironment:()=>({})};
let lease, next, failure, transactions = 0, failCapture = false;
const audit = [];
const db = {
  async query(sql, params) {
    if (sql.startsWith('SELECT env_id,next_ms')) return {rows:[{...rule}]};
    if (sql.startsWith('UPDATE wcp_backup_policies')) {
      if (lease) return {rows:[]};
      lease = params[0];
      return {rows:[rule]};
    }
    if (sql.includes('FROM wcp_envs')) return {rows:[env]};
    if (sql.includes('FROM wcp_backup_policies')) return {rows:lease===params[1] ? [env] : []};
    if (sql.startsWith('SET TRANSACTION') || sql.includes('FROM wcf_')) return {rows:[]};
    throw Error(sql);
  },
  async execute(sql,params) {
    if (sql.includes('wcp_operation_audit')) { audit.push(params); return; }
    assert.match(sql,/UPDATE wcp_backup_policies/);
    assert.equal(params.at(-1),lease);
    [next,failure] = params;
    lease = null;
  },
  async transaction(work) {
    transactions++;
    if (failCapture) throw Error('private fixture error');
    return work(db);
  },
};
const tick = () => runBackupTick(db,config,runtime);
const snapshots = async () => (await backupAction('backups',{},db,keys,{},config)).items;
try {
  await Promise.all([tick(),tick()]);
  assert.equal(transactions,1);
  assert.equal((await snapshots()).length,1);
  // Simulate a restart after the manifest was published but before the
  // scheduler persisted next_ms. The slot already exists and must be reused.
  await tick();
  assert.equal(transactions,1);
  const previous = await snapshots();
  rule.next_ms += day;
  failCapture = true;
  const log = console.error;
  try { console.error = () => {}; await tick(); } finally { console.error = log; }
  assert.equal(failure,'INTERNAL_ERROR');
  assert.ok(Number(next) >= now + 900000);
  assert.deepEqual(await snapshots(),previous);
  await audited(db,config,env,'user','console','request','variables',
    {set:[{value:'private fixture secret'}]},async()=>({}));
  assert.ok(!JSON.stringify(audit).includes('private fixture'));
  console.log('PASS retention boundaries, concurrent claim, restart, retry and audit redaction');
} finally {
  fs.rmSync(root,{recursive:true,force:true});
}
