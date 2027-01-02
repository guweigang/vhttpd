// Operate the actual loopback console. No mocked assets or grant responses.
// Requires explicit --generate to send an approved dev copy to WeChat.
const {chromium}=require('playwright-core');
const fs=require('node:fs');
const assert=require('node:assert/strict');
const path=require('node:path');
const base='http://127.0.0.1:21341';
const read=f=>fs.readFileSync(path.resolve(__dirname,'../.runtime/projects-dev',f),'utf8').trim();
const profiles=JSON.parse(read('dev.json'));
const names=['bodytest','meetup'];
const [, ,name,action,dir]=process.argv;
assert(names.includes(name)&&['--import','--ci','--check','--generate','--confirm','--renew','--status','--rotate-A','--rotate-B'].includes(action));
const index=names.indexOf(name),port=21460+2*index,d=profiles[name];
assert.notEqual(d.env,profiles[names[1-index]].env);
process.umask(0o077);
(async()=>{
  const browser=await chromium.launch({executablePath:process.env.CHROME});
  const context=await browser.newContext({viewport:{width:1300,height:940},serviceWorkers:'block'});
  let session;
  try{
    await context.route('**/*',route=>{
      const url=new URL(route.request().url());
      return [base,'http://127.0.0.1:'+port].includes(url.origin)?route.continue():route.abort();
    });
    const login=await context.request.post(base+'/api/console/vman',{timeout:90000,maxRedirects:0,headers:{origin:base,'X-VXCloud-Session':'new'},
      data:{mode:'login',code:'ab'[index]+read('broker').slice(1),verifier:'e'.repeat(64)}});
    assert.equal(login.status(),200,'Local fixture login HTTP '+login.status());
    session=(await login.json()).session;
    assert(session);
    const headers={origin:base,'X-VXCloud-Session':session};
    const cross=await context.request.post(base+'/api/console/preview/grant',{headers,maxRedirects:0,
      data:{env_id:profiles[names[1-index]].env,origin:base,challenge:'0'.repeat(64)}});
    assert.equal(cross.status(),404,'Cross-project preview must be denied');
    const page=await context.newPage();
    page.setDefaultTimeout(65000);
    page.on('pageerror',e=>console.error('UI',e.message.slice(0,120)));
    page.on('dialog',async dialog=>{
      if(dialog.type()==='confirm'&&((action==='--import'&&dialog.message().includes('加密保存本机上传密钥'))||
        (['--ci','--generate'].includes(action)&&dialog.message().includes('发送到微信预览服务'))||
        (action.startsWith('--rotate-')&&dialog.message().includes('撤销原会话'))))await dialog.accept();
      else await dialog.dismiss();
    });
    const list=page.waitForResponse(r=>r.url()===base+'/api/console/envs');
    await page.goto(base+'/console#login');
    const envs=(await (await list).json()).environments;
    assert.equal(envs.length,1);
    const e=envs[0];
    assert(e.env_id===d.env&&e.project_id===d.project&&e.wx_app_id===name&&e.env_name==='dev'&&
      e.active_release_id===d.release&&e.public_base_url===base+'/v1/'+d.env);
    await page.getByRole('button',{name:'真机预览',exact:true}).click();
    if(await page.isHidden('#pvPort'))await page.click('#pvSwitch');
    await page.fill('#pvPort',String(port));
    await page.click('#pvConnect');
    await page.waitForFunction(()=>!document.querySelector('#pvPanel').hidden||document.querySelector('#pvError').textContent);
    assert.equal(await page.textContent('#pvError'),'');
    console.log('PASS',name,'dev, original release, cross-tenant denied, Workbench connected');
    const text=id=>page.textContent('#pv'+id);
    if(action==='--check')return;
    if(action==='--import'){
      const root=path.join(require('node:os').homedir(),'WeChatProjects','miniprogram-'+name);
      const {appid}=JSON.parse(fs.readFileSync(path.join(root,'project.config.json')));
      assert.equal(await text('Import'),'配置上传密钥');
      assert((await text('LocalKey')).startsWith(appid+' ·'));
      await page.setInputFiles('#pvFile',path.join(root,'private.'+appid+'.key'));
      await page.locator('#pvLocalKey').filter({hasText:'已加密保存'}).waitFor({timeout:12000});
      console.log('PASS encrypted local import');return;
    }
    if(action==='--ci')await page.selectOption('#pvEngine','ci');
    if(['--generate','--confirm','--ci'].includes(action)){
      const label=await text('Build');
      assert.equal(label,action!=='--confirm'?'生成预览码':'已确认，查看结果','Check existing preview before retry');
      await page.click('#pvBuild');
      await page.waitForFunction(()=>['重新生成','已确认，查看结果'].includes(document.querySelector('#pvBuild').textContent)||
        document.querySelector('#pvError').textContent||/失败|未找到/.test(document.querySelector('#pvHint').textContent),null,{timeout:195000});
      if(await text('Build')==='已确认，查看结果'){console.log(name,'PENDING IDE confirmation');return}
    }
    if(action==='--renew'||action.startsWith('--rotate-')){
      const slot=action.at(-1), id=action==='--renew'?'Time':'Pin'+slot;
      const old=await text(id);
      await page.click(action==='--renew'?'#pvRenew':'#pvRotate'+slot);
      await page.waitForFunction(([id,old])=>document.querySelector('#pv'+id).textContent!==old,[id,old]);
    }
    assert.equal(await text('Error'),'');
    assert.equal(await text('Build'),'重新生成',await text('Hint'));
    const img=page.locator('#pvCode img');
    await img.waitFor();
    const src=await img.getAttribute('src');
    assert(/^data:image\/(jpeg|png);base64,/.test(src));
    const file=path.join(dir,name+(src.startsWith('data:image/png')?'.png':'.jpg'));
    fs.writeFileSync(file,Buffer.from(src.split(',')[1],'base64'),{mode:0o600});
    console.log(name,await text('Time'),file);
    for(const slot of ['A','B'])console.log(slot,await text('Pin'+slot),await text('Device'+slot));
    console.log((await text('Logs')).split('\n').slice(0,5).join('\n'));
  }finally{
    if(session)await context.request.post(base+'/api/console/logout',{headers:{origin:base,'X-VXCloud-Session':session},data:{},maxRedirects:0}).catch(()=>{});
    await browser.close();
  }
})().catch(e=>{console.error(e.message.slice(0,260));process.exitCode=1});
