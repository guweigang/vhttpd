const fs=require('fs'),{spawn}=require('child_process'),os=require('os')
// Run with CHROME_BIN=/path/to/chromium node examples/vman-auth/tests/ui.cjs (requires sibling agent-mail-mcp). No live services required.
const path=require('node:path')
const bin=process.env.CHROME_BIN||'chromium'
const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'vman-layout-'))
process.on('exit',()=>fs.rmSync(tmp,{recursive:true,force:true}))
const browser=spawn(bin,['--headless','--remote-debugging-pipe','--disable-background-networking','--user-data-dir='+path.join(tmp,'profile')],{stdio:['ignore','ignore','inherit','pipe','pipe']})
browser.on('error',err=>{console.error(err.message);process.exitCode=1})
let buf='',id=0,sid,waits=new Map()
browser.stdio[4].setEncoding('utf8').on('data',s=>{
 buf+=s
 let i;while((i=buf.indexOf('\0'))!==-1){
 const msg=JSON.parse(buf.slice(0,i));buf=buf.slice(i+1);if(msg.id){waits.get(msg.id)(msg);waits.delete(msg.id)}
 }
})
function cmd(method,params={}){return new Promise((ok,no)=>{
 waits.set(++id,m=>m.error?no(Error(JSON.stringify(m.error))):ok(m.result))
 browser.stdio[3].write(JSON.stringify({id,method,params,sessionId:sid})+'\0')
})}
async function run(expression){
 const result=await cmd('Runtime.evaluate',{expression,awaitPromise:true,returnByValue:true})
 if(result.exceptionDetails)throw Error(result.exceptionDetails.exception?.description||'evaluation failed')
 return result.result.value
}
let checks=0,failed=0
async function main(){
 const {targetId}=await cmd('Target.createTarget',{url:'about:blank'})
 sid=(await cmd('Target.attachToTarget',{targetId,flatten:true})).sessionId
 await cmd('Page.enable')
 const root=path.resolve(__dirname,'../../..')
 const auth=path.join(root,'examples/vman-auth/component/index.html')
 const pages={auth,cloud:path.join(root,'examples/vxcloud/console/index.html'),mail:path.join(root,'../agent-mail-mcp/dashboard.html'),bind:auth}
 const shared=fs.readFileSync(path.join(__dirname,'../ui/identity.css'),'utf8').trim()
 for(const [page,file] of Object.entries(pages)){
 const source=fs.readFileSync(file,'utf8')
 const asset=name=>'data:image/png;base64,'+fs.readFileSync(path.join(root,'examples/vman-site',name),'base64')
 const isAuth=file===auth
 if(!isAuth&&!source.includes(fs.readFileSync(path.join(root,'sdk/vjsx/step-up-browser.js'),'utf8').trim()))throw Error('stale step-up client '+page)
 const mark=isAuth?'<img class="vm-vman" src="':'<template id="vmanMark"><img src="'
 if(!source.includes(mark+asset('vman-120.png')+'"'))throw Error(page+' has a stale VMan logo')
 if(isAuth&&!source.includes('href="'+asset('favicon.png')+'"'))throw Error('stale VMan favicon')
 if(!source.includes(shared))throw Error(file+' needs the current identity.css')
 const logo=require('url').pathToFileURL(path.join(root,'examples/vxcloud/console/logo.png'))
 const html=source.replace("location.hostname==='cloud.vman.pub'","true").replaceAll('src="/logo.png?v=service"','src="'+logo+'"')
 fs.writeFileSync(path.join(tmp,page+'.html'),html.replace('<script>',()=>`<script>window.fixture='${page}'==='bind'?'123456789':'';window.fetch=async(_,options)=>({ok:true,json:async()=>['devices','passkey_list'].includes(JSON.parse(options.body).op)?[]:({hosted:true,vman:true,initialized:true,providers:['google','github'],sub:fixture})});</script><script>`).replace("if(window.opener&&!window.opener.closed)","if(true)"))
 await cmd('Page.navigate',{url:require('url').pathToFileURL(path.join(tmp,page+'.html')).href+(page==='bind'?'#client=mail&mode=bind&challenge='+'a'.repeat(64):'')})
 for(let i=0;i<60;i++){
 if(await run("document.readyState==='complete'&&location.pathname.endsWith('/"+page+".html')"))break
 await new Promise(r=>setTimeout(r,40))
 }
 if(page==='mail'||page==='cloud'){
  await run(`if(!document.querySelector('.vm-brand img').naturalWidth||
   document.querySelector('.vm-brand img').src===$('vmanMark').content.firstElementChild.src)
    throw Error('product icon missing or replaced with VMan icon')`)
 }
 // interaction checks
 if(page==='mail'){
  await run(`showLogin();$('linkExisting').click()
   if(!linkExisting||!$('quickLogin').hidden||!$('toggleSignup').hidden||!$('signup').hidden)throw Error('existing workspace')
   $('linkExisting').click()
   if(linkExisting||$('quickLogin').hidden)throw Error('exit binding')
   document.querySelector('.vm-eye').click()
   if($('token').type!=='text')throw Error('reveal')
   if(!$('toggleSignup').hidden)throw Error('signup before VMan')
   activation={};showSignup()
   if(!first||$('token').type!=='password')throw Error('mask')
   $('invite').value='a'.repeat(64);$('invite').oninput()
   if($('saveKey').hidden||!$('enter').disabled)throw Error('signup')
   $('saved').click()
   if(!$('enter').disabled||$('agree').checked)throw Error('consent required')
   $('agree').click()
   if($('enter').disabled)throw Error('save check')
   $('toggleSignup').click()
   if(first||$('pair').textContent)throw Error('clear recovery')`)
  await run(`(async()=>{window.open=()=>null;await vmanMail('login')
   if($('vman').disabled||!$('authError').textContent.includes('弹出'))throw Error('popup')
   admin={workspace_id:'a'.repeat(24)};manage=async()=>({account:''});identityPanel();await Promise.resolve();if(!$('bindVman'))throw Error('bind button')
   await vmanMail('bind');if(!$('bindResult').textContent.includes('弹出'))throw Error('bind feedback')})()`)
 }
 if(page==='cloud'){
  await run(`(async()=>{switchAuthMode('login');if($('loginPassword')||$('loginEmail')||$('regEmail'))throw Error('legacy login')
   activation={};switchAuthMode('register')
   if($('registerForm').classList.contains('hidden'))throw Error('opening')
   if(!$('registerBtn').disabled||$('agree').checked)throw Error('consent required')
   $('agree').click()
   if($('registerBtn').disabled)throw Error('consent')
   $('registerForm').querySelector('.text').click();window.open=()=>null;await vmanCloud('login')
   if($('vmanLogin').disabled||!$('authFlash').textContent.includes('弹出'))throw Error('popup')})()`)
 }
 if(page==='auth'){
  await run(`(async()=>{const buttons=[...document.querySelectorAll('[data-consent]')]
   if(buttons.length<2||$('agree').checked)throw Error('consent required')
   await buttons[0].onclick()
   if(document.activeElement!==$('agree')||!$('error').textContent.includes('同意'))throw Error('consent focus')
   $('agree').click()
   if($('error').textContent||$('agreement').getBoundingClientRect().top<$('actions').getBoundingClientRect().bottom)throw Error('consent layout')})()`)
 }
 const states={auth:[
   ['login','fixture="";await render()'],
   ['consent',`fixture="";await render();await document.querySelector('[data-consent]').onclick()
     if(!document.getElementById('error').textContent.includes('同意'))throw Error('consent message')`],
   ['account','fixture="123456789";await render();if(!document.querySelector("#account button")||document.querySelector("#actions").innerText.includes("编辑资料"))throw Error("account edit")']
 ],cloud:[['login','setAuthState("guest");switchAuthMode("login",false)'],['signup','activation={};switchAuthMode("register",false)'],['error','authFlash(cloudMessage({code:"INVALID_EMAIL"}))'],['bound','state.user={displayName:"测试开发者",email:"test@example.com"};setAuthState("authed");renderConsole()']],mail:[['login','showLogin()'],['link','showLinkExisting()'],['signup','activation={};showSignup();$("invite").value="a".repeat(64);$("invite").oninput()']],bind:[['confirm','await render()']]}
 for(const width of [320,360,390,440,490,680,768,800,801,980,1100,1280,1440]){
 await cmd('Emulation.setDeviceMetricsOverride',{width,height:width<700?850:840,deviceScaleFactor:1,mobile:false})
 if(page==='auth'){
 await run(`(async()=>{
 if($('firstUse').textContent!=='首次登录时，将自动创建 VMan 账号。')throw Error('first use')
 fixture='123456789';await render();await document.querySelector('#account button').onclick()
 const check=modal=>{
 const r=modal.getBoundingClientRect()
 if(!modal.open||r.left<12||r.right>innerWidth-12||modal.scrollWidth>modal.clientWidth)throw Error('dialog width')
 for(const el of modal.querySelectorAll('button,input,textarea'))if(!el.closest('[hidden]')&&(el.offsetHeight<44||el.scrollWidth>el.clientWidth+1||el.scrollHeight>el.clientHeight+1))throw Error('dialog control '+el.id)
 if(modal.id!=='deviceDialog'&&getComputedStyle(modal.querySelector('.primary')).backgroundColor!=='rgb(81, 68, 217)')throw Error('primary')
 }
 check($('editProfile'));$('editProfile').close()
 const confirmed=confirmSecurity('确认','确认操作')
 check($('securityConfirm'));$('securityConfirm').querySelector('button').click()
 if(await confirmed)throw Error('cancel confirmation')
 const verify=verifyHere().then(()=>true,()=>false)
 check($('verifyDialog'));$('verifyActions').lastChild.click()
 if(await verify)throw Error('cancel verification')
 const realLogin=providerLogin,openBrowser=window.open
 try{
  let returned=0,created=0,closed=false
  window.open=()=>{created++;return {focus(){returned++},close(){closed=true}}}
  providerLogin=async()=>{}
  const oauth=verifyHere().then(()=>true,()=>false)
  const buttons=[...$('verifyActions').children]
  buttons.find(b=>b.textContent.includes('Google')).click()
  check($('verifyDialog'))
  const resume=buttons.find(b=>b.textContent==='返回验证窗口')
  if(resume.hidden||resume.disabled||buttons.at(-1).disabled)throw Error('unreachable verification controls')
  resume.click()
  buttons.at(-1).click()
  if(await oauth||!closed||returned!==2||created!==1)throw Error('provider focus and cancel')
 }finally{providerLogin=realLogin;window.open=openBrowser}
 const orig=manage,revoked=[]
 let deny=true
 manage=async(op,p)=>{
  if(op==='devices')return Array.from({length:10},(_,i)=>({id:String(i),expires:'1900000000',current:String(i===1),paired:String(i===0)}))
  if(op==='revoke'){if(deny)throw Error('模拟失败');revoked.push(p.id);return {ok:true}}
  return orig(op,p)
 }
 await $('manageDevices').onclick()
 const dialog=$('deviceDialog')
 check(dialog)
 if($('actions').innerText.includes('其他浏览器')||!$('deviceList').firstChild.innerText.includes('当前浏览器')||$('deviceList').firstChild.querySelector('button'))throw Error('session separation')
 $('deviceList').querySelector('button').click();check(dialog);$('keepDevice').click()
 if(revoked.length||$('deviceOverview').hidden)throw Error('cancel device')
 $('deviceList').querySelector('button').click();await $('endDevice').onclick()
 if($('deviceFeedback').innerText!=='模拟失败')throw Error('revoke feedback')
 deny=false;await $('endDevice').onclick()
 if(revoked[0]!=='0'||$('deviceList').children.length!==9)throw Error('single revoke')
 $('endOthers').click();await $('endDevice').onclick()
 if(revoked.join()!=='0,others'||$('deviceList').children.length!==1||!$('endOthers').hidden)throw Error('other devices')
 dialog.close();manage=orig
 const done=saveCode('a'.repeat(24)+'-'+'b'.repeat(48))
 check($('recoveryDialog'));$('recoveryDialog').querySelector('button').click();await done
 if($('offlineCode').value)throw Error('not cleared')
 })()`)
 }
 if(page==='cloud'||page==='mail'){
 const setup=page==='cloud'?
  'state.user={displayName:"测试"};setAuthState("authed");$("tabAccount").classList.remove("hidden");displayBinding({account:"12345678",bindingId:"demo"})':
  'manage=async()=>({account:"a".repeat(24)});identityPanel();await Promise.resolve()'
 await run(`(async()=>{${setup}
 const link=document.querySelector('.account-actions a,a.manageLogin')
 const box=link.closest('.card,.identityRow')
 const clone=box.cloneNode(true);document.body.append(clone)
 clone.style.cssText='width:min(820px,calc(100vw - 48px));position:fixed;top:0;left:16px'
 const wrap=document.createElement('div');wrap.id=link.classList.contains('manageLogin')?'identity':'tabAccount'
 document.body.append(wrap);wrap.append(clone)
 const a=clone.querySelector('a'),b=a.nextElementSibling,r=a.getBoundingClientRect()
 if(getComputedStyle(a).backgroundColor==='rgba(0, 0, 0, 0)'||getComputedStyle(a).borderTopColor==='rgba(0, 0, 0, 0)'||a.href!=='https://auth.vman.pub/'||a.target!=='_blank'||!a.relList.contains('noopener')||getComputedStyle(a).textDecorationLine!=='none'||r.height<42||r.height!==b.offsetHeight||clone.scrollWidth>clone.clientWidth+1)throw Error('login controls '+innerWidth+' '+r.height+' '+b.offsetHeight)
 wrap.remove()
 })()`)
 }
 for(const [name,script] of states[page]){
 const trouble=await run(`(async()=>{${script};window.scrollTo(0,0)
 const bad=[]
 if('${page}'==='cloud'&&'${name}'==='bound'){
   const foot=document.querySelector('.console-footer')
   if(!foot.offsetHeight||foot.querySelectorAll('a').length!==6||foot.scrollWidth>foot.clientWidth||foot.getBoundingClientRect().top<document.querySelector('main.workspace').getBoundingClientRect().bottom)bad.push('console footer')
 }
 if(['login','signup','consent'].includes('${name}')){
   for(const url of ['https://vman.pub/','https://vman.pub/privacy','https://vman.pub/terms']){
     const a=[...document.querySelectorAll('.vm-legal a, #agreement a')].find(a=>a.href===url&&a.offsetWidth)
     if(!a||!a.offsetWidth||a.target!=='_blank'||!a.relList.contains('noopener'))bad.push(url)
   }
   for(const [url,label] of [['https://www.bullsoft.org/','布尔软件'],['https://beian.miit.gov.cn/','京ICP备14008251号-7'],['https://beian.mps.gov.cn/#/query/webSearch?code=11010502065201','京公网安备11010502065201号']]){
     const links=[...document.querySelectorAll('.vm-imprint a')].filter(a=>a.href===url&&a.textContent===label)
     const a=links[0],r=a?.getBoundingClientRect()
     if(label.startsWith('京公网安备')){
       const icon=a?.querySelector('img')
       if(!icon?.naturalWidth||!icon.offsetWidth||icon.alt!==''||icon.getBoundingClientRect().left!==r.left)bad.push('security icon')
     }
     if(links.length!==1||!r.width||r.left<0||r.right>innerWidth+.5||a.target!=='_blank'||!a.relList.contains('noopener')||!a.relList.contains('noreferrer'))bad.push(label)
   }
   if(!!$('agree').offsetWidth!==('${name}'==='signup'||'${page}'==='auth'))bad.push('visibility')
 }
 const rect=x=>x.getBoundingClientRect()
 for(const mark of document.querySelectorAll('.cloud-logo')){
   if(!mark.offsetWidth)continue
   const r=rect(mark), img=mark.querySelector('img')
   if(!img.naturalWidth||r.left<0||r.right>innerWidth||Math.abs(r.width/r.height-552/140)>.02)bad.push('cloud logo')
   const bar=document.querySelector('#userBar')
   if(mark.closest('.brand-lockup')&&bar.offsetWidth&&rect(bar).top>r.bottom)bad.push('wrapped account buttons')
 }
 const elems=[...document.querySelectorAll('.vm-panel input:not([type=checkbox]),.vm-panel button:not(.vm-eye),.vm-panel h1,.vm-panel .vm-note,.vm-panel .vm-message,#userBar button,.topbar-left button,.vm-panel .vm-divider,.vm-panel label,.vm-panel .vm-account')].filter(e=>rect(e).width)
 for(const [i,a] of elems.entries()){
 const r=rect(a)
 if(r.left<0||r.right>innerWidth+.5||(a.tagName!=='INPUT'&&a.scrollWidth>a.clientWidth+2)||r.width<3)bad.push(a.id||a.className)
 for(const b of elems.slice(i+1)){
 if(a.id==="account"&&a.contains(b)&&b.tagName==="BUTTON")continue
 const s=rect(b)
 if(a.matches(".vm-panel button")&&b.matches(".vm-panel button")&&Math.abs(r.left-s.left)<1&&Math.max(s.top-r.bottom,r.top-s.bottom)<8)bad.push(["gap",a.id,b.id])
 if(Math.min(r.right,s.right)-Math.max(r.left,s.left)>2&&Math.min(r.bottom,s.bottom)-Math.max(r.top,s.top)>1)bad.push([a.id||a.className,b.id||b.className])
 }}
 if(!elems.length)bad.push('empty')
 return bad})()`)
 checks++;if(trouble.length){console.log(page,name,width,JSON.stringify(trouble));failed++}
 if(process.env.SCREENSHOTS&&[390,1280].includes(width))fs.writeFileSync(path.join(process.env.SCREENSHOTS,page+name+width+'.png'),Buffer.from((await cmd('Page.captureScreenshot',{format:'png',captureBeyondViewport:true})).data,'base64'))
 }
 }
 }
 console.log({checks,failed})
 if(failed||checks!==143)process.exitCode=1
}
main().catch(e=>{console.error(e);process.exitCode=1}).finally(()=>browser.kill())
