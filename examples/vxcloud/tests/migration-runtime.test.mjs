import assert from 'node:assert/strict';
import {createCloudInvoker} from '../lib/cloud/runtime.mjs';
import {encodeResult, fullDocument, encode} from '../lib/cloud/errors.mjs';
import {proxyAdapters} from '../lib/cloud/proxy.mjs';

class Domain {
  constructor(){ this.id='abc'; this.missing=undefined; }
}
assert.deepEqual(JSON.parse(encodeResult({item:new Domain()})),{item:{id:'abc'}});
assert.throws(()=>encodeResult({bad:{$url:'injected'}}),/invalid document key/);
assert.throws(()=>encodeResult({title:'Test'},3),/exceeds/);
const data={options:[{id:1,sub_title:undefined}]};
assert.deepEqual(fullDocument(data),{options:[{id:1}]});
assert.throws(()=>encode(data),/JSON/);
let sent;
const db=proxyAdapters(async op=>{sent=op}).database({check(){},track:f=>Promise.resolve().then(f)},{});
await db.collection('polls').add({data});
assert.deepEqual(sent.steps[1][1].data,{options:[{id:1}]});
await assert.rejects(db.collection('polls').where({id:undefined}).remove(),/JSON/);
await assert.rejects(db.collection('polls').doc('test').update({data}),/JSON/);

async function testRetry(name,error,failures,expected,success,action=null) {
  let attempts=0, executions=0;
  const invoke=createCloudInvoker({[name]:cloud=>async ()=>{
    cloud.init();
    executions++;
    return cloud.database().runTransaction(async tx=>({attempt:attempts}));
  }},'dev');
  const config={functionTimeoutMs:1000,databaseTimeoutMs:250,retryableTransaction:(key,op)=>key==='location'||(key==='familyRecords'&&op==='syncChanges')};
  const runtime={db:{async transaction(fn){
    attempts++;
    const result=await fn({query:async()=>({rows:[]})});
    if(attempts<=failures)throw error;
    return result;
  }}};
  const result=invoke(name,{action}, {APPID:'test',OPENID:'user',UNIONID:''},runtime,config);
  if(success)assert.equal((await result).attempt,expected);
  else await assert.rejects(result,/FUNCTION_FAILED/);
  assert.equal(attempts,expected);
  assert.equal(executions,1);
}
const serialization=Error('pg exec_param_many_result error:\nERROR:  could not serialize access due to concurrent update');
await testRetry('location',serialization,1,2,true);
await testRetry('location',Object.assign(Error(),{code:'40001'}),3,3,false);
await testRetry('location',Error('unknown commit'),1,1,false);
await testRetry('virtualPay',serialization,1,1,false);
console.log('PASS migration serialization, strict filters, bounded conflict recovery and unknown commit');

const pollyAbort=Error('pg exec_param_many_result error:\nERROR:  40001: database changed during the transaction\n');
await testRetry('location',pollyAbort,1,2,true);
await testRetry('user',pollyAbort,1,1,false);
async function parallelAdds(error,expected) {
  const writes=[];
  let invocations=0;
  const invoke=createCloudInvoker({user:cloud=>async()=>{
    invocations++;
    cloud.init();
    const items=cloud.database().collection('agreement_logs');
    return Promise.all(['first','second'].map(name=>items.add({data:{name}})));
  }},'dev');
  const db={async query(sql,params){
    writes.push(params);
    if(writes.length===2)throw error;
    return {rows:[]};
  }};
  const task=invoke('user',{}, {APPID:'test',OPENID:'fixture',UNIONID:''},{db},
    {functionTimeoutMs:1000,databaseTimeoutMs:250,driver:'pgsql'});
  if(expected===3){
    assert.equal((await task).length,2);
    assert.deepEqual(writes[2],writes[1]);
  }else await assert.rejects(task,/FUNCTION_FAILED/);
  assert.equal(writes.length,expected);
  assert.equal(invocations,1);
}
await parallelAdds(pollyAbort,3);
await parallelAdds(Error('timeout 40001'),2);
console.log('PASS parallel add retry preserves document identity');
await testRetry('location',Error('pg exec error: "ERROR:  40001: database changed during the transaction\n"'),1,2,true);
await testRetry('location',Error('pg exec error: "ERROR:  23505: duplicate key"'),1,1,false);

await testRetry('familyRecords',pollyAbort,2,3,true,'syncChanges');
await testRetry('familyRecords',pollyAbort,1,1,false,'deleteAll');
await testRetry('familyRecords',Error('unknown commit'),1,1,false,'syncChanges');
console.log('PASS transaction retry limited by action and confirmed abort');
