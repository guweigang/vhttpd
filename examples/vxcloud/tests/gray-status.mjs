// Cross-check the local gateway trace with tenant-scoped Workbench function logs.
// Device platform is self-reported. Never infer UI or business success from HTTP status.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {connect} from '../cli/relay.mjs';

const run=process.argv[2];
assert(/^gray-[a-f0-9]{16}$/.test(run),'Pass the gray-<run> directory name');
const read=file=>fs.readFileSync(new URL('../.runtime/'+file,import.meta.url),'utf8');
const events=read(run+'/events.log').trim().split('\n').map(line=>line.split(' '));
// Legacy gateways assigned 'probe' to every unrecognized platform, even
// after automatic clients were disconnected and all pairing codes rotated.
const boundary=new URL('../.runtime/'+run+'/manual-start',import.meta.url);
const manualStart=fs.existsSync(boundary)?Date.parse(read(run+'/manual-start').trim()):null;
if(manualStart!==null)assert(Number.isFinite(manualStart));
const since=process.argv[3]&&!process.argv[3].startsWith('--')?Date.parse(process.argv[3]):manualStart??Date.parse(events[0][0]);
assert(Number.isFinite(since),'Expected an ISO timestamp after the run name');
const db=JSON.parse(read('projects-dev/dev.json'));
const selected=process.argv.find(x=>x.startsWith('--project='))?.slice(10);
if(selected!==undefined)assert(['bodytest','meetup'].includes(selected));
for(const name of selected?[selected]:['bodytest','meetup']){
  const d=db[name];
  const config=read(run+'/'+name+'/miniprogram/gray-config.js');
  const build=JSON.parse(config.slice('module.exports = '.length));
  assert.equal(build.env,d.env);
  const relay=await connect('ws://127.0.0.1:21342/relay',d.pat);
  try{
    const {logs}=await relay.rpc('workbench/remote/logs.query',{
      env_id:d.env,since_ms:since-1000,limit:200
    });
    assert(logs.every(log=>log.env_id===d.env));
    const rows=events.filter(e=>e[1]===name);
    const deviceRows=rows.filter(e=>{
      if(manualStart!==null&&Date.parse(e[0])<manualStart)return false;
      if(['ios','android','ohos','harmonyos'].includes(e[2]))return true;
      return manualStart!==null&&build.dual&&['unknown','probe'].includes(e[2])&&
        ['device=A','device=B'].includes(e.at(-1));
    });
    const phone=deviceRows.filter(e=>Date.parse(e[0])>=since);
    const logins=deviceRows.filter(e=>e[3]==='/auth/login'&&e[4]==='200');
    const paired=build.dual?['A','B'].every(slot=>logins.some(e=>e.includes('device='+slot))):logins.length>0;
    const pending=logs.slice();
    const missing=[], durations=[];
    const functions=phone.filter(e=>e[3].startsWith('/functions/'));
    // Reserve exact IDs first. Legacy traces cannot prove identity by time alone.
    for(const [time,,,route,status,field,slot] of functions.sort((a,b)=>Number(!!b[5])-Number(!!a[5]))){
      const id=field?.startsWith('device=')?undefined:field;
      const role=name==='meetup'&&(slot||field)==='device=B'?'guest':'host';
      let best=-1, delta=1000;
      for(const [i,l] of pending.entries()){
        if(l.open_id!=='local_'+name+'_'+role||route!=='/functions/'+l.function_name||Number(status)!==l.status) continue;
        if(id){if(l.request_id===id){best=i;break}continue}
        const diff=Math.abs(Date.parse(time)-l.created_at);
        if(diff<delta){delta=diff;best=i}
      }
      if(best===-1)missing.push([time,route,status]);
      else durations.push(pending.splice(best,1)[0].duration_ms);
    }
    durations.sort((a,b)=>a-b);
    const errors=phone.filter(e=>e[4]!=='200');
    console.log(name,d.env,{paired,phoneRequests:phone.length,
      deviceA:phone.filter(e=>e.includes('device=A')).length,
      deviceB:phone.filter(e=>e.includes('device=B')).length,
      unknownPlatform:phone.filter(e=>['probe','unknown'].includes(e[2])).length,
      functions:functions.length,
      matchedCalls:durations.length,legacy:functions.filter(e=>!e[5]).length,
      p95ms:durations[Math.ceil(durations.length*.95)-1],errors:errors.length,missing,
      logWindowFull:logs.length===200});
    const both=!build.dual||['A','B'].every(slot=>functions.some(e=>e.includes('device='+slot)&&e[4]==='200'));
    if(!paired||!both||!durations.length||missing.length||errors.length)process.exitCode=2;
  }finally{relay.close()}
}
