import assert from 'node:assert/strict';
import {once} from 'node:events';
import {createRequire} from 'node:module';
import {spawn} from 'node:child_process';
import {fileURLToPath} from 'node:url';
import {createInterface} from 'node:readline';

const bin=process.argv[2] || fileURLToPath(new URL('../cli/vxcloud.mjs',import.meta.url));
const {WebSocketServer}=createRequire(new URL('../cli/package.json',import.meta.url))('ws');
const server=new WebSocketServer({host:'127.0.0.1',port:0});
await once(server,'listening');
server.on('connection',socket=>socket.on('message',raw=>{
  const f=JSON.parse(String(raw));
  if(f.kind==='hello')return socket.send(JSON.stringify({kind:'hello_ack'}));
  assert.equal(f.route,'workbench/remote/logs.query');
  assert.deepEqual(JSON.parse(f.body),{env_id:'env_test',health:true});
  const health={now:123,alerts:[{code:'storage_bytes',level:'warning',internal:'private'}]};
  socket.send(JSON.stringify({id:f.id,body:JSON.stringify({health})}));
}));
const child=spawn(process.execPath,[bin,'logs','--env','env_test','--health','--watch'],{
  env:{VXCLOUD_RELAY_URL:'ws://127.0.0.1:'+server.address().port,VXCLOUD_TOKEN:'fixture'},
  stdio:['ignore','pipe','inherit']
});
try{
  const lines=createInterface({input:child.stdout});
  const [line]=await once(lines,'line',{signal:AbortSignal.timeout(8000)});
  assert.deepEqual(JSON.parse(line),{env_id:'env_test',at:123,code:'storage_bytes',level:'warning'});
  console.log('PASS CLI watch scoped request and redacted alert');
}finally{
  child.kill();
  for(const client of server.clients)client.terminate();
  server.close();
}
