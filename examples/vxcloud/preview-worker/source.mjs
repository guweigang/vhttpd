import fs from 'node:fs';
import path from 'node:path';
import {createHash,randomBytes} from 'node:crypto';
import {copyProject} from '../cli/preview-build.mjs';

export function validate(bytes,scope){
  if(bytes.length>24*1024*1024)throw Error('SOURCE_LIMIT');
  const src=JSON.parse(bytes.toString());
  if(src.appid!==scope.appid||!Array.isArray(src.files)||src.files.length>4096)throw Error('INVALID_SOURCE');
  const seen=new Set();
  let size=0;
  for(const {name,data} of src.files){
    if(typeof name!=='string'||name.length>240||name!==name.normalize('NFC')||
      name.split('/').some(s=>!s||s.startsWith('.')||/[\\\x00-\x1f:]/.test(s))||
      /(^|\/)(node_modules|cloudfunctions|server|\.git|project\..*config\.json|private\..*|.*\.(pem|key|p12|pfx|crt|env|sql|map))($|\/)/i.test(name)||
      seen.has(name.toLowerCase())||typeof data!=='string')throw Error('INVALID_PATH');
    const b=Buffer.from(data,'base64');
    if(b.toString('base64')!==data||/-----BEGIN [^\n-]*PRIVATE KEY-----/.test(b.toString('latin1')))throw Error('UNSAFE_SOURCE');
    size+=b.length;
    seen.add(name.toLowerCase());
  }
  if(size>16*1024*1024||!seen.has('app.json')||!seen.has('miniprogram_npm/@vman/vxcloud/index.js'))throw Error('INVALID_SDK');
  return {src,revision:createHash('sha256').update(bytes).digest('hex'),size};
}
export function prepare(root,scope,bytes,origin,run){
  const {src}=validate(bytes,scope);
  const input=path.join(root,'input'),app=path.join(input,'mini');
  fs.mkdirSync(app,{recursive:true,mode:0o700});
  const cfg={appid:scope.appid,miniprogramRoot:'mini/',setting:{es6:true,minified:true,
    useCompilerPlugins:src.typescript===true?['typescript']:[]}};
  fs.writeFileSync(path.join(input,'project.config.json'),JSON.stringify(cfg));
  for(const {name,data} of src.files){
    const target=path.join(app,name);
    fs.mkdirSync(path.dirname(target),{recursive:true});
    fs.writeFileSync(target,Buffer.from(data,'base64'),{flag:'wx'});
  }
  const dir=path.join(root,'project');
  copyProject(input,dir,{env_id:scope.env,wx_app_id:scope.appid},origin,run);
  const config=path.join(dir,'project.config.json');
  const generated=JSON.parse(fs.readFileSync(config));
  generated.setting.urlCheck=true;
  fs.writeFileSync(config,JSON.stringify(generated));
  return dir;
}
export function sourceStore(root){
  fs.mkdirSync(root,{recursive:true,mode:0o700});
  const pending=new Map(),meta=new Map();
  const file=id=>path.join(root,id+'.json');
  const read=id=>fs.readFileSync(file(id));
  function expire(){
    for(const [k,v] of pending)if(v.until<Date.now())pending.delete(k);
  }
  return {
    expire,read,
    info(id){
      if(!fs.existsSync(file(id)))return null;
      const stat=fs.statSync(file(id));
      const hit=meta.get(id);
      if(hit&&hit.updated===stat.mtimeMs&&hit.ino===stat.ino)return hit.info;
      const info={revision:createHash('sha256').update(read(id)).digest('hex'),updated:stat.mtimeMs};
      if(meta.size>=256)meta.delete(meta.keys().next().value);
      meta.set(id,{updated:stat.mtimeMs,ino:stat.ino,info});
      return info;
    },
    receive(id,scope,b){
      expire();
      if(b.action==='discard'){
        pending.delete(id);meta.delete(id);
        fs.rmSync(file(id),{force:true});return {removed:true};
      }
      if(b.action==='begin'){
        if(pending.size>=8&&!pending.has(id))throw Error('BUSY');
        const upload=randomBytes(16).toString('hex');
        pending.set(id,{upload,until:Date.now()+600000,parts:[],bytes:0});return {upload};
      }
      const state=pending.get(id);
      if(!state||state.upload!==b.upload||state.parts.length!==b.index)throw Error('STALE_UPLOAD');
      if(b.action==='part'){
        if(typeof b.data!=='string'||b.data.length>524288||state.parts.length>=96)throw Error('SOURCE_LIMIT');
        const part=Buffer.from(b.data,'base64');
        if(!part.length||part.toString('base64')!==b.data||state.bytes+part.length>24*1024*1024)throw Error('SOURCE_LIMIT');
        state.bytes+=part.length;state.parts.push(part);return {next:state.parts.length};
      }
      if(b.action!=='commit')throw Error('INVALID_ACTION');
      pending.delete(id);
      const bytes=Buffer.concat(state.parts);
      const {revision,size,src}=validate(bytes,scope);
      if(revision!==b.revision)throw Error('REVISION_MISMATCH');
      const tmp=file(id)+'.'+state.upload;
      fs.writeFileSync(tmp,bytes,{mode:0o600,flag:'wx'});
      fs.renameSync(tmp,file(id));meta.delete(id);
      return {revision,size,files:src.files.length};
    }
  };
}
