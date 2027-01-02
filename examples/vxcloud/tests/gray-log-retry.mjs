import assert from 'node:assert/strict';
import {recordFunctionLog} from '../lib/control-plane.mjs';

const entry={envId:'dev',requestId:'gray-test',functionName:'user',openId:'fixture',status:500};
const warnings=[];
const warn=console.warn;
console.warn=(...args)=>warnings.push(args);
try{
  async function check(errors,expected) {
    const writes=[];
    await recordFunctionLog({async execute(sql,args){
      assert.match(sql,/INSERT INTO wcp_function_logs/);
      writes.push(args);
      if(errors.length)throw errors.shift();
    }},entry,{databaseTimeoutMs:500});
    assert.equal(writes.length,expected);
    assert(writes.every(row=>row[0]===writes[0][0]&&row[3]===entry.requestId&&row[5]==='500'));
  }
  const aborted=new Error('pg exec_param_many_result error:\nERROR:  40001: database changed during the transaction\n');
  await check([aborted,{code:'40001'},{sqlState:'40001'}],4);
  assert.equal(warnings.length,0);
  await check(Array(5).fill(aborted),4);
  await check([new Error('timeout 40001')],1);
  assert.equal(warnings.length,2);
}finally{console.warn=warn}
console.log('PASS bounded log insert retries');
