import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {inspect,migrate} from '../cli/project.mjs';
import {invokeLocal} from '../cli/local.mjs';
import {encode} from '../lib/cloud/errors.mjs';

const temp=fs.mkdtempSync(path.join(os.tmpdir(),'vxcloud-migration-'));
const root=path.join(temp,'source'), out=path.join(temp,'copy');
const app='server/apps/demo';
function save(file,source) {
  const target=path.join(root,file);
  fs.mkdirSync(path.dirname(target),{recursive:true});
  fs.writeFileSync(target,source);
}
try {
  save('cloudfunctions/hello/package-lock.json','{}');
  save('project.config.json','{"miniprogramRoot":"miniprogram/"}');
  save('miniprogram/api.ts',"wx.connectSocket({url: base + '/realtime'})");
  save('private.key','do-not-copy');
  save(app+'/.runtime/db.js','throw Error()');
  save(app+'/shared/extra.json','{"name":"migrated"}');
  save(app+'/shared/unused.js','throw Error()');
  save(app+'/shared/service.js',`
    // db.aggregate(); require('fake')
    const data=require('./extra.json');
    module.exports=()=>data.name;`);
  save(app+'/cloudfunctions/hello/index.js',`
    const cloud=require('wx-server-sdk');
    cloud.init();
    const shared=require(
      '../../shared/service'
    );
    exports.main=e=>({route:e.$url,from:shared(),time:cloud.database().serverDate()});`);
  const plan=migrate(root);
  assert.equal(plan.mode,'preview');
  assert.equal(plan.appRoot,app);
  assert.deepEqual(plan.shared,['shared/service.js','shared/extra.json']);
  assert.equal(plan.blockers,1);
  assert.ok(!fs.existsSync(out));
  save('server/apps/other/cloudfunctions/test/index.js','exports.main=()=>0');
  assert.throws(()=>inspect(root),/多个应用/);
  assert.throws(()=>migrate(root,app,path.join(root,'copy')),/源项目之外/);
  migrate(root,app,out);
  assert.throws(()=>migrate(root,app,out),/EEXIST/);
  assert.equal(inspect(out).files.length,3);
  assert.deepEqual(fs.readdirSync(out).sort(),['cloudfunctions','migration-report.json','shared']);
  const {result}=await invokeLocal({root:out,name:'hello',event:{$url:'read'},identity:{OPENID:'test',APPID:'app',UNIONID:''}});
  assert.equal(result.from,'migrated');
  assert.equal(result.route,'read');
  assert.ok(Number.isFinite(Date.parse(result.time)));
  assert.throws(()=>encode({$url:'read'}),/invalid document key/);
  assert.throws(()=>encode({data:{$url:'x'}},1024,true),/invalid document key/);
  assert.throws(()=>encode({$url:1},1024,true),/invalid document key/);
  save(app+'/shared/service.js',"require('../../../../private'); db.command.push([]); db.custom();");
  assert.equal(inspect(root,app).report.blockers,4);
  save(app+'/app.mjs',"if (path==='/realtime/ticket') issueTicket()");
  save(app+'/lib/realtime.mjs','runtime.websocketDispatch(commands)');
  const hub=inspect(root,app).report;
  assert.ok(hub.client.wsHub);
  assert.equal(hub.blockers,3);
  assert.ok(hub.issues.some(i=>i.level==='review' && i.reason.includes('WS Hub')));
  assert.ok(hub.issues.some(i=>i.level==='blocker' && i.reason.includes('数组追加')));
  save(app+'/shared/service.js',`
    db.fast ? db.fast() : fallback();
    tx.store ? {store:tx.store} : {session:tx.collection('sessions')};
    db.fast();
    db.other ? db.other() : db.other();
    db.more ? db.more() : db.missing();
  `);
  const optional=inspect(root,app).report.issues;
  assert.equal(optional.filter(i=>i.reason.includes('可选扩展')).length,4);
  assert.deepEqual(optional.filter(i=>i.level==='blocker').map(i=>i.reason),
    ['需适配 db.fast','需适配 db.other','需适配 db.missing']);
  save(app+'/shared/service.js',`
    cloud.openapi.security.msgSecCheck({});
    cloud.openapi.wxacode.get({});
    cloud.openapi.subscribeMessage.send({});
    cloud.getProfileAvatarURL({});
    cloud.openapi.security.unsupported({});
    cloud.openapi[category][method]({});
  `);
  const wx=inspect(root,app).report;
  assert.equal(wx.blockers,2);
  assert.equal(wx.issues.filter(i=>i.reason.includes('核对微信授权')).length,3);
  fs.symlinkSync(path.join(root,'private.key'),path.join(root,app,'shared','bad.js'));
  save(app+'/shared/service.js',"require('./bad')");
  assert.throws(()=>inspect(root,app),/符号链接/);
} finally { fs.rmSync(temp,{recursive:true,force:true}); }
console.log('PASS migration discovery, static dependency graph, client hints, copy isolation, $url and dates');
