// Run against the native development fixture only. No wx.login, PIN or account substitution.
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import {connect} from '../cli/relay.mjs';

const read=file=>JSON.parse(fs.readFileSync(new URL('../.runtime/native-dev/'+file,import.meta.url)));
const profiles=read('dev.json'),bindings=read('bindings.json');
const names=['bodytest','meetup'];
for(const name of names){
  const d=profiles[name],other=profiles[names.find(n=>n!==name)];
  assert.deepEqual(bindings[d.env],{name,appid:d.appid,project:d.project});
  assert(d.appid!==other.appid&&d.env!==other.env&&d.project!==other.project);
  const dir=path.resolve('.runtime/native-apps',name);
  const cfg=JSON.parse(fs.readFileSync(path.join(dir,'project.config.json')));
  assert.equal(cfg.appid,d.appid);
  const app=path.join(dir,'miniprogram');
  const config=fs.readFileSync(path.join(app,'config/development.ts'),'utf8');
  const origin=config.match(/'http:\/\/(192\.168\.\d+\.\d+|10\.\d+\.\d+\.\d+|172\.(?:1[6-9]|2\d|3[01])\.\d+\.\d+):21471\/v1\/(env_\w+)'/);
  assert(origin&&origin[2]===d.env&&config.includes('DEVELOP_ONLY'));
  for(const f of fs.readdirSync(app,{recursive:true})){
    assert(!fs.lstatSync(path.join(app,f)).isSymbolicLink());
    assert(!/gray-|\.(key|pem|sql|p12)$/i.test(f),f);
    if(!/\.(ts|js|json|wxml)$/.test(f))continue;
    const source=fs.readFileSync(path.join(app,f),'utf8');
    assert(!/bullsoft\.org|gray-wx|gray-pair|\/gray\/|VXCLOUD_TOKEN|PRIVATE KEY|WECHAT_APP_SECRET|wx\.clearStorage\(/.test(source),f);
    assert(!source.includes(other.env),f);
  }
  const relay=await connect('ws://127.0.0.1:21342/relay',d.pat);
  try{
    const rpc=(op,args)=>relay.rpc('workbench/remote/'+op,args);
    const {environments}=await rpc('envs.list',{env_id:d.env});
    assert.equal(environments.length,1);
    const [e]=environments;
    assert(e.env_id===d.env&&e.env_name==='dev'&&e.wx_app_id===d.appid&&e.project_id===d.project&&e.active_release_id===d.release);
    const {capabilities}=await rpc('capabilities',{env_id:d.env});
    assert(!capabilities.some(c=>c.startsWith('preview.')));
    await assert.rejects(()=>rpc('logs.query',{env_id:other.env,limit:1}),/404 ENV_NOT_FOUND/);
    const {logs:all}=await rpc('logs.query',{env_id:d.env,limit:200});
    const logs=all.filter(l=>!l.open_id.startsWith('console:'));
    assert(all.every(l=>l.env_id===d.env));
    console.log(name,'verified, accounts',new Set(logs.map(l=>l.open_id)).size,'calls',logs.length,'5xx',logs.filter(l=>l.status>=500).length);
    for(const l of logs.slice(0,5))console.log(new Date(l.created_at).toISOString(),l.function_name,l.status,l.error_code);
  }finally{relay.close()}
}
