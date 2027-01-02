// Optional read-only benchmark. Never import application entrypoints here.
// Run only the two reviewed, dependency-free identity probes in temporary copies.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {createHash} from 'node:crypto';
import {migrate} from '../cli/project.mjs';
import {invokeLocal} from '../cli/local.mjs';

const base=process.argv[2];
if (!base) throw Error('指定 WeChatProjects 根目录');
const temp=fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-projects-'));
fs.mkdirSync('.runtime',{recursive:true});
const output=fs.mkdtempSync(path.resolve('.runtime/compat-'));
try {
  for (const [name,app,probe,expected] of [
    ['bodytest',undefined,'getOpenId','9fe92213e959d772a0535871532194e608a9090782a412cf5a7797695ca4bdde'],
    ['meetup','server/vhttpd/app','hello','5e1c8f56a5dc2cc473ff49e882214d9c277413f2305cc0acd4e6b038f3679e07']
  ]) {
    const copy=path.join(temp,name);
    const report=migrate(path.resolve(base,'miniprogram-'+name),app,copy);
    const source=fs.readFileSync(path.join(copy,'cloudfunctions',probe,'index.js'));
    const hash=createHash('sha256').update(source).digest('hex');
    if (hash!==expected) throw Error('入口已改变，请重新审查离线试跑函数 '+probe);
    const {result}=await invokeLocal({root:copy,name:probe,env:'env_fixture',event:{},
      identity:{APPID:'fixture',OPENID:'fake-user',UNIONID:''}});
    if (name==='bodytest') assert.equal(result.openid,'fake-user');
    else assert.equal(result.environment,'env_fixture');
    fs.writeFileSync(path.join(output,name+'.json'),JSON.stringify({...report,probe,passed:true},null,2)+'\n',{mode:0o600});
    console.log('PASS',name,probe,report.functions.length,'functions',report.paths.length,'files',report.blockers,'blockers');
  }
  console.log(output);
} finally { fs.rmSync(temp,{recursive:true,force:true}); }
