// Read-only business calls against the local development fixture.
import fs from 'node:fs';
import assert from 'node:assert/strict';
import {connect} from '../cli/relay.mjs';
const read=name=>fs.readFileSync(new URL('../.runtime/projects-dev/'+name,import.meta.url),'utf8').trim();
const d=JSON.parse(read('dev.json')).meetup;
const base='http://127.0.0.1:'+(process.argv.includes('--shadow')?21361:21341)+'/v1/'+d.env;
const relay=await connect('ws://127.0.0.1:21342/relay',d.pat);
try {
  const {environments}=await relay.rpc('workbench/remote/envs.list');
  assert(environments.some(e=>e.wx_app_id==='meetup'&&e.env_name==='dev'&&e.env_id===d.env));
  async function post(path,body,token){
    const reply=await fetch(base+path,{method:'POST',redirect:'error',headers:{
      'content-type':'application/json',...(token?{authorization:'Bearer '+token}:{})
    },body:JSON.stringify(body),signal:AbortSignal.timeout(15000)});
    const data=await reply.json();
    return {...data,status:reply.status};
  }
  const {token}=await post('/auth/login',{code:read('broker')+'.host'});
  assert(token);
  const start=Date.now()-1000;
  const calls=[];
  for(let i=0;i<5;i++){
    await Promise.all(['checkStatus','getSignedAgreements','getConfigs','getAppInit'].map(async $url=>{
      const fn=$url==='getAppInit'?'meeting':'user';
      const {status,requestId,result,error}=await post('/functions/'+fn,{$url,data:{}},token);
      if(status!==200 || result?.success!==true){
        console.log('FAIL',$url,status,error?.code,result?.code);
        process.exitCode=1;
      }
      calls.push({requestId,status,fn});
    }));
  }
  const {logs}=await relay.rpc('workbench/remote/logs.query',{env_id:d.env,since_ms:start,limit:200});
  const matched=calls.filter(c=>logs.some(l=>l.request_id===c.requestId&&l.status===c.status&&
    l.function_name===c.fn&&l.env_id===d.env&&l.open_id==='local_meetup_host'));
  console.log({calls:calls.length,unique:new Set(calls.map(c=>c.requestId)).size,matched:matched.length});
  if(new Set(calls.map(c=>c.requestId)).size!==calls.length||matched.length!==calls.length)process.exitCode=1;
}finally{relay.close()}
