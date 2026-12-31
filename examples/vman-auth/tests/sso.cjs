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
   if(!cloud)statusGate=new Promise(resolve=>{releaseStatus=resolve})
   await cmd('Page.navigate',{url})
   if(!cloud){
    await until("document.getElementById('startup')?.offsetHeight>0 && $('login').hidden && $('shell').hidden")
    releaseStatus()
   }
   const linked=scenario==='linked'||scenario==='resume'
   await until(linked?(cloud?"document.documentElement.dataset.auth==='authed'&&location.hash==='#tokens'":"!$('shell').hidden&&location.hash==='#contacts'"):
    (cloud?"document.documentElement.dataset.auth==='guest'":"!$('login').hidden")+"&&!!activation==="+(scenario==='invite'))
   if(!cloud && !await run("$('startup').hidden"))throw Error('startup still visible')
   if(opened||ops.filter(x=>x==='silent').length!==(scenario==='resume'?0:1))throw Error('unexpected navigation '+ops)
   if(scenario==='invite'){
    await until("$('chooseInvite').offsetWidth")
    await run("$('chooseInvite').click()")
    await until(cloud?"$('regInvite').offsetWidth":"$('invite').offsetWidth")
    await run(cloud?"$('registerForm').querySelector('.text').click()":"$('toggleSignup').click()")
    if(cloud){
      await until("$('chooseInvite').offsetWidth")
      if(await run("!!$('loginPassword')||!!$('chooseBind')"))throw Error('password login still present')
    }else{
    await until("$('chooseBind').offsetWidth")
    await run("$('chooseBind').click()")
    await until("$('token').offsetWidth")
    await run("$('token').value='test';$('linkExisting').click()")
    await until("$('chooseBind').offsetWidth")
    if(await run("$('token').value"))throw Error('credential retained')
    await run("$('chooseBind').click()")
    await run("$('token').value='ws_'+'a'.repeat(24)+'_'+'b'.repeat(64);$('enter').click()")
    await until("$('bindVman')?.offsetWidth")
    if(opened||ops.includes('claim')||ops.filter(x=>x==='vman').length!==1)throw Error('implicit link or claim')
   }
   }
   if(cloud&&scenario==='resume'){
    await run("$('accountSettings').click()")
    await until("location.hash==='#account'&&$('rotate').offsetWidth&&$('accountName').textContent.includes('12345678')")
    for(const width of [360,1280]){
     await cmd('Emulation.setDeviceMetricsOverride',{width,height:800,deviceScaleFactor:1,mobile:false})
     if(await run("document.documentElement.scrollWidth>innerWidth||$('rotate').getBoundingClientRect().right>innerWidth"))throw Error('account overflow '+width)
    }
    if(await run("!!$('unlink')||!!$('unlinkPassword')"))throw Error('legacy unlink')
   }
   if(scenario==='resume'){
    const send=cloud?"api('/api/console/tokens','POST',{name:'unchanged'})":"manage('issue',{name:'unchanged'})"
    await run(`(async()=>{
     const original=window.fetch,silent=vmanSSO,popup=vmanWindow,originalOpen=window.open
     let writes=0
     try{
      vmanSSO=async()=>null
      vmanWindow=async()=>({code:'fixture',verifier:'proof'})
      window.fetch=async(path,opt)=>{
       if(opt.headers['X-VMan-Code']==='fixture'&&opt.headers['X-VMan-Verifier']==='proof'){
        if(!opt.body.includes('unchanged'))throw Error('lost form')
        writes++;return Response.json({ok:true})
       }
       return Response.json({error:${cloud?"{code:'STEPUP_REQUIRED'}":"'stepup_required'"}},{status:403})
      }
      const next=async()=>{for(let i=0;i<40&&!document.querySelector('dialog.vm-verify[open]');i++)await new Promise(r=>setTimeout(r,10))}
      const cancelled=${send}.then(()=>false,()=>true)
      await next()
      document.querySelector('dialog.vm-verify button:last-child').click()
      if(!await cancelled||writes)throw Error('cancelled write')
      vmanWindow=popup
      let count=0,focusCount=0,win
      window.open=()=>null
      const waiting=${send}.then(()=>false,()=>true)
      await next()
      const start=document.querySelector('dialog.vm-verify .primary')
      const cancel=start.nextElementSibling
      start.click()
      await new Promise(r=>setTimeout(r,30))
      if(!start.textContent.includes('重新打开')||cancel.disabled)throw Error('popup blocked')
      window.open=()=>{count++;return win={closed:false,close(){this.closed=true},focus(){focusCount++}}}
      start.click()
      await new Promise(r=>setTimeout(r,50))
      start.click()
      if(start.disabled||cancel.disabled||start.textContent!=='返回验证窗口'||count!==1||focusCount!==2)throw Error('focus existing window')
      win.close()
      await new Promise(r=>setTimeout(r,650))
      if(!start.textContent.includes('重新打开'))throw Error('closed window')
      start.click();cancel.click()
      if(!await waiting||writes||count!==2||!win.closed)throw Error('cancel popup cleanup')
      let late
      vmanWindow=()=>new Promise(r=>{late=r})
      const aborted=${send}.then(()=>false,()=>true)
      await next()
      document.querySelector('dialog.vm-verify .primary').click()
      document.querySelector('dialog.vm-verify').dispatchEvent(new Event('cancel'))
      late({code:'fixture',verifier:'proof'})
      if(!await aborted||writes)throw Error('late verification')
      vmanWindow=async()=>({code:'fixture',verifier:'proof'})
      const pending=${send}
      await next()
      document.querySelector('dialog.vm-verify .primary').click()
      if(!(await pending).ok||writes!==1||document.querySelector('dialog.vm-verify'))throw Error('resume once')
      vmanSSO=async()=>({code:'fixture',verifier:'proof'})
      if(!(await ${send}).ok||writes!==2)throw Error('recent reuse')
     }finally{window.open=originalOpen;window.fetch=original;vmanSSO=silent;vmanWindow=popup}
    })()`)
    console.log('PASS',client,'cancel, resume once and reuse')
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
let bound=false,html,scenario,ops,opened=0,releaseStatus,statusGate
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
  if(op==='status'&&u.hostname==='mail.vman.pub')await statusGate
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
