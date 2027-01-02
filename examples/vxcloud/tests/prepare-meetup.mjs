// Reuse only reviewed host-side policy and WS Hub code, never developer secrets.
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {createHash} from 'node:crypto';
const dir=path.join(os.homedir(),'WeChatProjects/miniprogram-meetup/server/vhttpd/app');
function checked(file,hash) {
  const source=fs.readFileSync(path.join(dir,file),'utf8');
  if(createHash('sha256').update(source).digest('hex')!==hash) throw Error('Review Meetup host change: '+file);
  return source;
}
const app=checked('app.mjs','d965a9fd4753ce663a6d7b386143267f3b7547da69dd89ad2019e1e367e5df7f');
const hub=checked('lib/realtime.mjs','d649e618496c4d65f7ae41971306c07b56c74ca70b29d9fdb34b9647b6f950e5');
const adapter=[
  "import {randomUUID} from 'node:crypto';",
  "import crypto from '../../lib/cloud/crypto-compat.mjs';",
  "import {VxCloudError as ApplicationError} from '../../lib/config.mjs';",
  "const documentTable=()=> 'wcf_documents';",
  "const authenticate=async(ctx,config)=>config.identity;",
  'export '+app.slice(app.indexOf('const routes ='),app.indexOf('function scopedFactories')),
  hub.slice(hub.indexOf('const ticketNamespace')).replace("runtime.getVar?.('MEETUP_REALTIME_SIGNING_KEY')","process.env.MEETUP_REALTIME_SIGNING_KEY")
].join('\n');
fs.mkdirSync('.runtime/shared-dev',{recursive:true,mode:0o700});
const target='.runtime/shared-dev/meetup-hub.mjs';
if(!fs.existsSync(target)||fs.readFileSync(target,'utf8')!==adapter){
  const temp=target+'.'+process.pid;
  fs.writeFileSync(temp,adapter,{mode:0o600,flag:'wx'});
  fs.renameSync(temp,target);
}
