import assert from 'node:assert/strict';
import {once} from 'node:events';
import {createRequire} from 'node:module';
const {WebSocketServer}=createRequire(new URL('../cli/package.json',import.meta.url))('ws');
import {connect} from '../cli/relay.mjs';

const server=new WebSocketServer({host:'127.0.0.1',port:0});
await once(server,'listening');
let attempts=0,mode;
server.on('connection',ws=>ws.on('message',bytes=>{
  const frame=JSON.parse(bytes.toString());
  if(frame.kind==='hello')return ws.send(JSON.stringify({kind:'hello_ack'}));
  attempts++;
  const failed=attempts===1 || mode==='busy';
  const metadata={response_to:frame.id,status:failed?'502':'200',
    action:failed?'failed':'response',error_class:mode==='app'?'':'relay_http_handler_failed'};
  const body=failed?(mode==='unknown'?'transport_timeout':'inproc_vjsx_executor_no_available_lane'):'{"ok":true}';
  ws.send(JSON.stringify({metadata,exchange_kind:failed?'error':'response',body}));
}));
const client=await connect('ws://127.0.0.1:'+server.address().port+'/relay','fixture');
const send=(action,type='transfer')=>client.rpc('workbench/remote/debug.resource',{operation:{type,action}});
try {
  for(const action of ['part','finish','read']){
    attempts=0;
    assert.equal((await send(action)).ok,true);
    assert.equal(attempts,2);
  }
  for(mode of ['app','unknown']){
    attempts=0;
    await assert.rejects(send('finish'),/502/);
    assert.equal(attempts,1);
  }
  mode='busy';
  attempts=0;
  await assert.rejects(send('commit','transaction'),/502/);
  assert.equal(attempts,1);
  attempts=0;
  await assert.rejects(send('finish'),/502/);
  assert.equal(attempts,3);
} finally {
  client.close();
  await client.closed;
  server.close();
}
