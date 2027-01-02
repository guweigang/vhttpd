import os from 'node:os';
// Explicit adapters for the local gray copies. No production CLI switch accepts
// broker credentials, alternate upstream URLs or role mappings from the browser.
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {connect} from '../cli/relay.mjs';
import {preview} from '../cli/preview.mjs';
import {build} from './gray-build.mjs';

const [, ,name,host]=process.argv;
assert(['bodytest','meetup'].includes(name));
const read=file=>fs.readFileSync(new URL('../.runtime/projects-dev/'+file,import.meta.url),'utf8').trim();
const d=JSON.parse(read('dev.json'))[name];
const meetup=name==='meetup';
const conn=await connect('ws://127.0.0.1:21342/relay',d.pat);
try{
  const remote=(op,args)=>conn.rpc('workbench/remote/'+op,{env_id:d.env,...args});
  const {environments}=await remote('envs.list');
  const e=environments[0];
  assert(environments.length===1&&e.project_id===d.project&&e.env_id===d.env&&e.wx_app_id===name&&
    e.active_release_id===d.release&&e.public_base_url==='http://127.0.0.1:21341/v1/'+d.env);
  const id=meetup?await (await import('./projects-dev.mjs')).resumeManualMeeting(d.env):null;
  const role=slot=>meetup&&slot==='B'?'guest':'host';
  const functions=meetup?['user','meeting','vote','notification','location','hello']:['getOpenId','virtualPay','familyRecords','familyDataSync'];
  await preview(remote,conn.closed,{env:d.env,host,port:meetup?21462:21460},{
    appid:JSON.parse(fs.readFileSync(path.join(os.homedir(),'WeChatProjects','miniprogram-'+name,'project.config.json'))).appid,
    prepare(dir,config){build(dir,{...config,name,dual:true});return path.join(dir,name)},
    login:slot=>read('broker')+'.'+role(slot),
    allow:(fn,body)=>(!fn||functions.includes(fn))&&(fn!=='virtualPay'||
      ['getProduct','getProducts','getOrders','getEntitlement','createTestOrder'].includes(body.action)),
    realtime:meetup?'ws://127.0.0.1:21341/realtime':null,
    invite:slot=>({id,role:role(slot)})
  });
}finally{conn.close()}
