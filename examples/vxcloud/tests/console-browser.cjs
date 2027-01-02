// Set NODE_PATH for playwright-core and CHROME for a local Chromium executable.
const {chromium} = require('playwright-core');
const assert = require('node:assert/strict');
const path = require('node:path');
(async () => {
  const browser = await chromium.launch({executablePath:process.env.CHROME});
  const {control,session}=await import('../cli/preview-session.mjs');
  const fs=require('node:fs');
  const home=fs.mkdtempSync(path.join(require('node:os').tmpdir(),'vx-test-ci-'));
  const {localCI}=await import('../cli/preview-ci.mjs');
  const opts={authority:'https://vxcloud.test',user:'alice',env:'env_test',project:'p',appid:'wx0123456789abcdef',home};
  const ci=localCI(opts);
  const live=session({ci,generate:async()=>({image:'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='})});
  let remote;
  const bridge=await control({env:'env_test',origin:'https://vxcloud.test',port:0,session:live,
    verify:async b=>b.proof==='mock-proof'});
  try {
    const page = await browser.newPage();
    await page.context().grantPermissions(['local-network-access'],{origin:'https://vxcloud.test'});
    page.on('requestfailed',r=>console.error('failed',new URL(r.url()).pathname,r.failure()?.errorText));
    page.setDefaultTimeout(4500);
    const errors = [], prompts = ['lib/math.js','lib/math.cjs','data.json'];
    page.on('pageerror', error => {errors.push(error.message); console.error(error.message)});
    page.on('dialog', dialog => dialog.type() === 'prompt' ? dialog.accept(prompts.shift()) : dialog.accept());
    const env = {env_id:'env_test',public_base_url:'https://example.org/v1/env_test', project_id:'p', project_name:'Shop', env_name:'dev'};
    const files = new Map();
    let saved, searchFilter;
    let calls = 0, projectCreated = false, envCreated = false;
    await page.route('**/*', route => {
      const request = route.request(), url = new URL(request.url());
      if(url.hostname==='127.0.0.1'&&Number(url.port)===bridge.address().port)return route.continue();
      if (url.hostname !== 'vxcloud.test') return route.abort();
      if (['/console','/preview.js','/studio-document.js','/functions.js','/resources.js','/studio-grid.js'].includes(url.pathname)) {
        return route.fulfill({path:path.join(__dirname, '../console', url.pathname === '/console' ? 'index.html' : url.pathname)});
      }
      const op = url.pathname.split('/').pop(), body = request.postDataJSON() || {};
      if(op==='cloud'&&url.pathname==='/api/console/preview/cloud'){
        assert.equal(body.env_id,env.env_id);
        if(body.action==='generate'){
          assert.equal(body.revision,'revision-1');
          remote=session({generate:async()=>({image:'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='})});
        }
        if(remote)remote.command(body.action,body.slot);
        if(body.action==='stop')remote=null;
        return route.fulfill({json:{scope:{env:env.env_id,project:'p',owner:'alice',appid:'wxA'},configured:true,
          source:{revision:'revision-1'},run:remote?'run':'',...(remote?remote.view(body.cursor,body.version):
            {devices:[],events:[],cursor:0,phase:'idle',version:0})}});
      }
      if (op === 'projects' && request.method() === 'POST') {
        projectCreated = true;
        return route.fulfill({json:{project:{projectId:'p'}}});
      }
      if (op === 'envs' && request.method() === 'POST') {
        envCreated = true;
        return route.fulfill({json:{environment:{envId:env.env_id}}});
      }
      if (url.pathname.includes('/resources/')) {
        if (['create','update','remove','upload','delete','restore','import','fileImport','policy-set'].includes(op)) saved = body;
        if (op === 'documents' || op === 'export') searchFilter = body.filter;
        const mock = {
          policy:{intervalHours:0,keepCount:7,keepDays:30},
          'policy-set':{...body,next:123456},
          usage:{codeBytes:200,functions:1,releases:2,documents:15,documentBytes:2048,files:1,fileBytes:50,backupBytes:1234,backups:3,automatic:2,calls:8,errors:1,durationMs:101,now:123456},
          audit:{items:[{event_id:'evt_test',action:'backup.auto',target:'snap_a',actor_id:'system',channel:'scheduler',created_ms:123456,request_id:'job_test',outcome:'ok'}]},
          export:{items:[{doc_id:'item1',text:'{"_id":"item1","price":10}'}]},
          import:{imported:1},fileImport:{imported:2},
          backups:{items:[{id:'snap_a',created:123456,documents:2,files:1,bytes:42}]},
          preview:{token:'check',missing:1,conflicts:1,unchanged:1}, restore:{restored:1},
          collections:{items:[{collection_name:'catalog',total:'1'}]},
          documents:{items:[{doc_id:'item1'}]},
          read:{text:'{"_id":"item1","price":10}',revision:'v1'},
          files:{maxBytes:100000,items:[{fileID:'cloud://example',path:'demo.txt',owner:'test',revision:'f1',bytes:5,sha256:'abc'}]},
        };
        return route.fulfill({json:{next:'', ...mock[op]}});
      }
      if (op === 'publish') {
        for (const file of body.changes) {
          if (file.source === null) files.delete(file.path);
          else files.set(file.path, file.source);
        }
        env.active_release_id = 'rel_test';
      }
      if (op === 'invoke') {
        calls++;
        if (calls === 2) return route.fulfill({status:500,json:{error:{message:'failed'},requestId:'req_fail'}});
      }
      const release = {functions:files.size ? ['hello'] : [],release_id:env.active_release_id || ''};
      const routes = {
        grant:{proof:'mock-proof'},session:{session:'test'}, me:{user:{displayName:'Alice',userId:'alice'}},
        projects:{projects:projectCreated ? [{projectId:'p', name:'Shop'}] : []}, envs:{environments:envCreated ? [env] : []}, tokens:{tokens:[]},
        list:release, publish:release, read:{source:files.get(body.path || 'index.js'),files:[...files.keys()]},
        invoke:{result:body.event,requestId:'req_test'}, logs:{logs:[{open_id:'op_Test',function_name:'hello',request_id:'req_test',status:200}]},
      };
      return route.fulfill({json:routes[op] || {}});
    });
    const click = selector => page.click(selector);
    await page.goto('https://vxcloud.test/console');
    await page.getByRole('button',{name:/创建第一个项目/}).click();
    await page.fill('#mPrjName','Shop');
    await click('#mPrjSubmit');
    assert.equal(await page.inputValue('#mEnvName'), 'dev');
    await click('#mEnvSubmit');
    await page.locator('#fnEvent .cm-editor').waitFor();
    assert.ok(page.url().endsWith('#functions/env_test'));
    assert.ok(await page.isVisible('#fnGuide'));
    assert.ok(await page.isHidden('#modalBackdrop'));
    await page.locator('#fnSource .cm-line span').first().waitFor();
    await click('#fnAdd');
    await click('#fnSource .cm-content');
    await page.keyboard.insertText('module.exports = 7');
    await click('#fnRename');
    await click('#fnAdd');
    await click('#fnDelete');
    await click('#fnFormat');
    await click('#fnPublish');
    await click('#fnInvoke');
    assert.match(files.get('index.js'), /exports.main/);
    assert.equal(files.get('lib/math.cjs'), 'module.exports = 7');
    assert.equal(files.size,2);
    await page.locator('#fnResult').filter({hasText:'req_test'}).waitFor();
    await click('#fnTree');
    await page.locator('#fnResult details').first().waitFor();
    await click('#fnInvoke');
    await page.locator('#fnHistory button').filter({hasText:'失败'}).waitFor();
    await page.reload();
    await page.locator('#fnHistory button').filter({hasText:'成功'}).click();
    assert.equal(calls,2);
    assert.match(await page.textContent('#fnResult'),/微信云/);
    await click('#fnClear');
    assert.equal(await page.locator('#fnHistory button').count(),0);
    await page.getByRole('button',{name:'lib/math.cjs'}).click();
    await page.locator('#fnSource .cm-content').filter({hasText:'module.exports'}).waitFor();
    await click('#fnSource .cm-content');
    await page.keyboard.insertText('1');
    assert.ok(await page.isDisabled('#fnInvoke'));
    await click('#fnLogs');
    await page.locator('#mLogFilter').waitFor();
    assert.equal(await page.inputValue('#mLogFilter'), 'hello');
    await page.keyboard.press('Escape');
    await page.setViewportSize({width:390,height:844});
    assert.ok(await page.locator('#fnPanel').evaluate(el => el.getBoundingClientRect().right <= innerWidth));
    await click('#tabFunctions .fn-head button');
    assert.ok(await page.isVisible('#tabEnvs'));
    await page.getByRole('button',{name:'云函数',exact:true}).click();
    await page.locator('#fnSource .cm-editor').waitFor();
    assert.ok(await page.isHidden('#fnGuide'));
    await page.setViewportSize({width:1280,height:850});
    await page.click("#tabBtnEnvs");
    assert.equal(await page.getByRole('button',{name:'真机预览'}).count(),0);
    assert.equal(await page.evaluate(()=>typeof openPreview),'undefined');
    if(process.env.VXCLOUD_LEGACY_PREVIEW==='1'){
    await page.addStyleTag({content:'#pv [hidden]{display:none!important}'});
    await page.addScriptTag({url:'/preview.js'});
    await page.evaluate(()=>openPreview('env_test',true));
    await page.locator('#pvSource').filter({hasText:'revision-1'}).waitFor();
    await click('#pvBuild');
    await page.locator('#pvCode img').waitFor();
    assert.match(await page.textContent('#pvPinB'),/^\d{8}$/);
    await click('#pvRenew');
    await page.locator('#pvTime').filter({hasText:'90 分钟'}).waitFor();
    await click('#pvStop');
    await page.locator('#pvTime').filter({hasText:'尚未开始'}).waitFor();
    await page.click('#pvSwitch');
    await page.fill('#pvPort',String(bridge.address().port));
    assert.match(await page.textContent('#pvCmd'),/preview --env env_test/);
    await click('#pvConnect');
    await page.locator('#pvPanel').waitFor();
    const pem=require('node:crypto').generateKeyPairSync('rsa',{modulusLength:2048}).privateKey.export({type:'pkcs8',format:'pem'});
    let envelope;
    page.on('request',request=>{
      if(request.url().endsWith('/preview')&&request.method()==='POST'){
        const body=request.postDataJSON();
        if(body.action==='keyImport')envelope=body;
      }
    });
    await page.setInputFiles('#pvFile',{name:'private.'+opts.appid+'.key',mimeType:'application/octet-stream',buffer:Buffer.from(pem)});
    await page.locator('#pvRemove').waitFor();
    assert.equal(await page.inputValue('#pvEngine'),'ci');
    assert(envelope.box&&!JSON.stringify(envelope).includes('PRIVATE KEY'));
    assert.throws(()=>ci.update(envelope),/KEY_CHALLENGE_EXPIRED/);
    assert(localCI(opts).status().configured);
    for(const k of ['authority','user','project','env','appid']){
      assert(!localCI({...opts,[k]:k==='appid'?'wx0123456789abcdee':'other'}).status().configured);
    }
    await click('#pvRemove');
    await page.locator('#pvRemove').waitFor({state:'hidden'});
    assert(!ci.status().configured);
    const pin=await page.textContent('#pvPinA');
    assert.match(pin,/^\d{8}$/);
    await click('#pvRotateA');
    await page.waitForFunction(old=>document.querySelector('#pvPinA').textContent!==old,pin);
    await click('#pvRenew');
    await page.locator('#pvTime').filter({hasText:'90 分钟'}).waitFor();
    await click('#pvBuild');
    await page.locator('#pvCode img').waitFor();
    live.record('B','/functions/location',200,'req-test');
    await page.locator('#pvLogs').filter({hasText:'req-test'}).waitFor();
    await page.selectOption('#pvFilter','A');
    assert.doesNotMatch(await page.textContent('#pvLogs'),/req-test/);
    await click('#pvStop');
    await page.locator('#pvLink').filter({hasText:'已停止'}).waitFor();
    await page.keyboard.press('Escape');
    }
    await page.getByRole('button',{name:'SDK 与联调'}).first().click();
    assert.match(await page.textContent('#devNative'),/微信开发者工具/);
    assert.match(await page.textContent('#devSdk'),/https:\/\/example.org/);
    await click('#devLogs');
    await click('[data-debug-row]');
    assert.match(await page.textContent('#devDebug'),/--openid op_Test/);
    assert.doesNotMatch(await page.textContent('#devDebug'),/--resources|--port/);
    await click('#devResources');
    assert.match(await page.textContent('#devDebug'),/--resources/);
    await page.keyboard.press('Escape');
    await page.getByRole('button',{name:'云数据库',exact:true}).first().click();
    await page.locator('#sheet .blobCell button').filter({hasText:'catalog'}).click();
    await page.locator('#sheet .blobCell button').filter({hasText:'item1'}).click();
    await page.locator('#resEditor .cm-editor').waitFor();
    await click('#resView');
    await page.locator('#resTree details').first().waitFor();
    await click('#resFormat');
    await click('#resSave');
    await page.locator('#resSave').waitFor({state:'detached'});
    assert.equal(saved.document.price,10);
    assert.equal(saved.revision,'v1');
    await page.fill('#searchField','meta.price');
    await page.selectOption('#searchOp','gte');
    await page.fill('#searchValue','10');
    await click('#resSearch button');
    await page.locator('#resMessage').filter({hasText:'meta.price'}).waitFor();
    assert.deepEqual(searchFilter,{field:'meta.price',op:'gte',value:10});
    await click('#resExportAll');
    const csv = page.waitForEvent('download');
    await click('#exportCSV');
    const downloaded = await csv;
    assert.equal(downloaded.suggestedFilename(),'catalog.csv');
    assert.equal(searchFilter.field,'meta.price');
    await click('#resBatch');
    await page.setInputFiles('#batchInput',{name:'catalog.csv',mimeType:'text/csv',buffer:require('node:fs').readFileSync(await downloaded.path())});
    await click('#batchGo');
    await page.locator('#batchGo').waitFor({state:'detached'});
    assert.deepEqual(saved.rows,[{_id:'item1',price:10}]);
    await click('#resBackup');
    await page.locator('#ruleStatus').filter({hasText:'已关闭'}).waitFor();
    await page.selectOption('#ruleInterval','24');
    await page.fill('#ruleCount','3');
    await click('#saveRule');
    await page.locator('#ruleStatus').filter({hasText:'下次计划'}).waitFor();
    assert.equal(saved.keepCount,3);
    assert.equal(saved.intervalHours,24);
    await click('#createBackup');
    await page.getByText('预览恢复',{exact:true}).click();
    await page.getByText('仅补缺失',{exact:true}).click();
    await page.locator('#backupPlan').waitFor({state:'detached'});
    assert.equal(saved.token,'check');
    assert.equal(saved.mode,'missing');
    await click('#resBack');
    await click('#resNew');
    await page.fill('#resCollection','newcollection');
    await click('#resSave');
    await page.locator('#resHeading').filter({hasText:'newcollection'}).waitFor();
    assert.equal(saved.collection,'newcollection');
    await click('#resFiles');
    await click('#resBatch');
    await page.setInputFiles('#batchInput',['a','b'].map(name=>({name,mimeType:'text/plain',buffer:Buffer.from(name)})));
    await click('#batchGo');
    await page.locator('#batchGo').waitFor({state:'detached'});
    assert.equal(saved.rows.length,2);
    await click('#resNew');
    await page.setInputFiles('#resFile',{name:'demo.txt', mimeType:'text/plain',buffer:Buffer.from('cloud')});
    await click('#resUpload');
    await page.locator('#resUpload').waitFor({state:'detached'});
    assert.equal(saved.base64,'Y2xvdWQ=');
    await page.locator('#sheet .blobCell button').filter({hasText:'demo.txt'}).click();
    assert.match(await page.textContent('#resDetails'),/cloud:\/\//);
    await click('#resDelete');
    await page.locator('#resDelete').waitFor({state:'detached'});
    assert.equal(saved.revision,'f1');
    await page.reload();
    await page.locator('#sheet .blobCell button').waitFor();
    assert.ok(page.url().endsWith('#storage/env_test'));
    await click('#resDocs');
    await page.locator('#sheet .blobCell button').waitFor();
    await click('#resOps');
    await page.locator("#sheet .blobCell button").waitFor()
    await page.locator('#resUsage').filter({hasText:'15 条文档'}).waitFor();
    await page.selectOption('#auditChannel','scheduler');
    await page.locator('#sheet .blobCell button').filter({hasText:'自动备份'}).click();
    assert.match(await page.textContent('#auditDetail'),/job_test/);
    await page.keyboard.press('Escape');
    await page.reload();
    await page.locator('#resUsage').filter({hasText:'8 次'}).waitFor();
    assert.ok(page.url().endsWith('#operations/env_test'));
    assert.deepEqual(errors, []);
    console.log('vxcloud browser smoke passed');
  } finally { bridge.close(); await browser.close();fs.rmSync(home,{recursive:true,force:true}); }
})().catch(e => {console.error(e); process.exitCode = 1});
