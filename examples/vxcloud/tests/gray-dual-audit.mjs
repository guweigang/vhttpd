// Offline gateway trace + read-only Workbench audit of a completed --dual --check.
// Never use probe rows to certify physical phones.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {connect} from '../cli/relay.mjs';

const run=process.argv[2];
assert(/^gray-[a-f0-9]{16}$/.test(run));
const read=file=>fs.readFileSync(new URL('../.runtime/'+file,import.meta.url),'utf8').trim();
const lines=file=>read(run+'/'+file).split('\n').map(s=>s.split(' ')).filter(row=>row[2]==='probe');
const events=lines('events.log'), ws=lines('ws.log');
const db=JSON.parse(read('projects-dev/dev.json'));
const denials=events.filter(row=>row[4]!=='200');
assert.deepEqual(denials.map(row=>[row[1],row[3],row[4],row.at(-1)]),[
  ['meetup','/realtime/ticket','404','device=B'],
  ['meetup','/realtime/ticket','404','device=B'],
  ['meetup','/functions/meeting','404','device=B']
]);
for(const slot of ['A','B']){
  const own=ws.filter(row=>row[3]===slot);
  assert(own.filter(row=>row[4]==='subscribed').length>=2);
  assert(own.some(row=>row[4]==='changed'&&row[5]==='notifications'));
  assert(own.filter(row=>row[4]==='changed'&&row[5]==='tracking_sessions').length>=2);
}
for(const name of ['bodytest','meetup']){
  const d=db[name];
  const calls=events.filter(e=>e[1]===name&&e[3].startsWith('/functions/')&&e[4]==='200');
  assert(calls.length>0&&new Set(calls.map(r=>r[5])).size===calls.length);
  const relay=await connect('ws://127.0.0.1:21342/relay',d.pat);
  try{
    const {logs}=await relay.rpc('workbench/remote/logs.query',{
      env_id:d.env,since_ms:Date.parse(events[0][0])-1000,limit:200
    });
    assert(logs.every(l=>l.env_id===d.env));
    for(const [,,,path,,id,slot] of calls){
      const role=name==='meetup'&&slot==='device=B'?'guest':'host';
      const matches=logs.filter(l=>l.request_id===id&&l.status===200&&l.open_id==='local_'+name+'_'+role&&'/functions/'+l.function_name===path);
      assert(matches.length===1,'expected one Workbench row for '+path+' '+slot);
    }
    console.log('PASS',name,calls.length,'unique function calls matched by tenant, account and request ID');
  }finally{relay.close()}
}
