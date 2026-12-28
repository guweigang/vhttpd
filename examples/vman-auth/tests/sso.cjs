const fs=require('fs'),{spawn}=require('child_process'),os=require('os')
// Mock only the HTTP endpoints. Exercise product bootstrap, activation and logout.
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
 const msg=JSON.parse(buf.slice(0,i));buf=buf.slice(i+1);if(msg.method==="Fetch.requestPaused")route(msg.params).catch(e=>{console.error(e);process.exitCode=1});if(msg.method==="Page.windowOpen")opened++;if(msg.id){waits.get(msg.id)(msg);waits.delete(msg.id)}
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
const relay=fs.readFileSync(path.join(__dirname,'../server.mjs'),'utf8').split('const relay = `')[1].split('`')[0]
async function main(){
 const {targetId}=await cmd('Target.createTarget',{url:'about:blank'})
 sid=(await cmd('Target.attachToTarget',{targetId,flatten:true})).sessionId
 await cmd('Page.enable')
 const root=path.resolve(__dirname,'../../..')
 await cmd('Fetch.enable',{patterns:[{urlPattern:'*'}]})
 for(const client of ['cloud','mail']){
  const cloud=client==='cloud'
  const url='https://'+client+'.vman.pub'+(cloud?'/console#tokens':'/dashboard#contacts')
  html=fs.readFileSync(path.resolve(root,cloud?'examples/vxcloud/console/index.html':'../agent-mail-mcp/dashboard.html'),'utf8')
  for(scenario of ['linked','invite','guest','resume']){
   bound=scenario==="resume";ops=[]
   await cmd('Page.navigate',{url:'about:blank'})
   await cmd('Page.navigate',{url})
   const linked=scenario==='linked'||scenario==='resume'
   await until(linked?(cloud?"document.documentElement.dataset.auth==='authed'&&location.hash==='#tokens'":"!$('shell').hidden&&location.hash==='#contacts'"):
    (cloud?"document.documentElement.dataset.auth==='guest'":"!$('login').hidden")+"&&!!activation==="+(scenario==='invite'))
   if(opened||ops.filter(x=>x==='silent').length!==(scenario==='resume'?0:1))throw Error('unexpected navigation '+ops)
   if(scenario==='invite'){
    await until("$('chooseBind').offsetWidth && $('chooseInvite').offsetWidth")
    await run("$('chooseInvite').click()")
    await until(cloud?"$('regInvite').offsetWidth":"$('invite').offsetWidth")
    await run(cloud?"$('registerForm').querySelector('.text').click()":"$('toggleSignup').click()")
    await until("$('chooseBind').offsetWidth")
    await run("$('chooseBind').click()")
    await until(cloud?"$('loginPassword').offsetWidth":"$('token').offsetWidth")
    await run(cloud?"$('loginPassword').value='test';$('registerLink').click()":"$('token').value='test';$('linkExisting').click()")
    await until("$('chooseBind').offsetWidth")
    if(await run(cloud?"$('loginPassword').value":"$('token').value"))throw Error('credential retained')
    await run("$('chooseBind').click()")
    await run(cloud?"$('loginEmail').value='dev@example.org';$('loginPassword').value='fixture';$('loginBtn').click()":"$('token').value='ws_'+'a'.repeat(24)+'_'+'b'.repeat(64);$('enter').click()")
    await until(cloud?"$('cloudBind')?.offsetWidth":"$('bindVman')?.offsetWidth")
    if(opened||ops.includes('claim')||ops.filter(x=>x==='vman').length!==1)throw Error('implicit link or claim')
   }
   if(cloud&&scenario==='resume'){
    await run("$('accountSettings').click()")
    await until("location.hash==='#account'&&$('unlink').offsetWidth&&$('accountName').textContent.includes('12345678')&&$('cloudBind').hidden")
    for(const width of [360,1280]){
     await cmd('Emulation.setDeviceMetricsOverride',{width,height:800,deviceScaleFactor:1,mobile:false})
     if(await run("document.documentElement.scrollWidth>innerWidth||$('unlink').getBoundingClientRect().right>innerWidth"))throw Error('account overflow '+width)
    }
    await run("$('unlink').click();$('unlinkPassword').value='fixture';$('cancelUnlink').click()")
    if(await run("$('unlinkPassword').value||!$('unlinkForm').hidden"))throw Error('password retained')
    await run("$('unlink').click();$('unlinkPassword').value='fixture';$('confirmUnlink').click()")
    await until("$('cloudBind').offsetWidth&&$('unlink').hidden")
    await run("vmanWindow=async()=>({mode:'bind',code:'fixture'});$('cloudBind').click()")
    await until("$('unlink').offsetWidth&&$('cloudBind').hidden")
   }
   if(linked){
    await run('logout()')
    await until("location.hash==='#login'&&!document.getElementById('vman')?.disabled")
    if(!ops.includes('pause'))throw Error('missing pause '+ops)
   }
   console.log('PASS',client,scenario)
  }
 }
}
let bound=false,html,scenario,ops,opened=0
async function until(expr){
 for(let n=0;n<120;n++){
  if(await run(expr).catch(()=>false))return
  await new Promise(r=>setTimeout(r,50))
 }
 throw Error(expr+" "+await run("location.hash+document.getElementById('authError')?.textContent"))
}
async function route({requestId,request,resourceType}){
 const u=new URL(request.url),h={'Content-Type':'application/json'}
 const d=JSON.parse(request.postData||'{}')
 const op=d.op||u.pathname.split('/').pop()
 let data={}
 if(resourceType==='Document')h['Content-Type']='text/html; charset=utf-8'
 else if(u.hostname==='auth.vman.pub'){
  if(request.method==='POST'){
   ops.push(op)
   data={code:scenario==='guest'?null:'a'.repeat(64)}
  }
 }else{
  ops.push(d.mode==="info"?"info":op)
  if(['session','status'].includes(op))data={session:scenario==='resume'?'tag':null,hosted:true,vman:true}
  if(op==='vman')data=scenario==='invite'?{activation:'ticket'}:{session:'tag'}
  if(u.hostname==='cloud.vman.pub'&&['info','bind','unlink'].includes(d.mode)){
    if(d.mode!=='info')bound=d.mode==='bind'
    data={linked:bound,account:bound?'12345678':'',canUnlink:bound,bindingId:bound?'fixture':''}
  }
  if(op==='login')data={session:'existing'}
  if(op==='identity_info')data={account:''}
  if(op==='me')data={user:{userId:'test',email:'test@example.org'}}
  if(op==='view')data={workspace_id:'f'.repeat(24),owner:true,configured:true,clients:[],settings:{}}
  if(op==='dashboard_call')data=d.data.name==='dashboard_overview'?{agents:{cue:'test'},tasks:[],replies:[],unread:[],mailbox:'test'}:[]
 }
 await cmd('Fetch.fulfillRequest',{requestId,responseCode:200,responseHeaders:Object.entries(h).map(([name,value])=>({name,value})),body:Buffer.from(resourceType==='Document'?(u.hostname==='auth.vman.pub'?relay:html):JSON.stringify(data)).toString('base64')})
}
main().catch(e=>{console.error(e.message,scenario,ops);process.exitCode=1}).finally(()=>browser.kill())
