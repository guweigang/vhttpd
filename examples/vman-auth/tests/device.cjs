const fs=require('fs'),{spawn}=require('child_process'),os=require('os')
// For a disposable identity.example.test fixture on loopback only.
const path=require('node:path')
const bin=process.env.CHROME_BIN||'chromium'
const tmp=fs.mkdtempSync(path.join(os.tmpdir(),'vman-device-'))
process.on('exit',()=>fs.rmSync(tmp,{recursive:true,force:true}))
const browser=spawn(bin,['--headless','--host-resolver-rules=MAP * ~NOTFOUND','--remote-debugging-pipe','--disable-background-networking','--user-data-dir='+path.join(tmp,'profile')],{stdio:['ignore','ignore','inherit','pipe','pipe']})
browser.on('error',err=>{console.error(err.message);process.exitCode=1})
let buf='',id=0,sid,waits=new Map()
browser.stdio[4].setEncoding('utf8').on('data',s=>{
 buf+=s
 let i;while((i=buf.indexOf('\0'))!==-1){
 const msg=JSON.parse(buf.slice(0,i));buf=buf.slice(i+1);if(msg.method==='Fetch.requestPaused')intercept(msg.params);if(msg.id){waits.get(msg.id)(msg);waits.delete(msg.id)}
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
const base='https://identity.example.test'
const http=require('node:http')
const timeout=setTimeout(()=>{console.error('timeout');browser.kill();process.exit(1)},90000)
async function intercept({requestId,request}){
 const url=new URL(request.url)
 if(url.origin!==base)return cmd('Fetch.failRequest',{requestId,errorReason:'BlockedByClient'})
 const headers={...request.headers,host:url.host}
 const req=http.request({host:'127.0.0.1',port:18957,method:request.method,path:url.pathname,headers},res=>{
 const chunks=[]
 res.on('data',c=>chunks.push(c))
 res.on('end',()=>cmd('Fetch.fulfillRequest',{requestId,responseCode:res.statusCode,responseHeaders:Object.entries(res.headers).filter(([k])=>!['transfer-encoding','connection'].includes(k)).map(([name,value])=>({name,value:String(value)})),body:Buffer.concat(chunks).toString('base64')}))
 })
 req.end(request.postData)
}
async function until(expr){
 for(let n=0;n<120;n++){
  if(await run(expr))return
  await new Promise(r=>setTimeout(r,100))
 }
 throw Error(expr+' '+await run("[$('error').textContent,$('hint').textContent].join(' ')"))
}
async function main(){
 const {targetId}=await cmd('Target.createTarget',{url:'about:blank'})
 sid=(await cmd('Target.attachToTarget',{targetId,flatten:true})).sessionId
 await cmd('Page.enable')
 await cmd('Fetch.enable',{patterns:[{urlPattern:'*'}]})
 await cmd('WebAuthn.enable')
 await cmd('WebAuthn.addVirtualAuthenticator',{options:{protocol:'ctap2',transport:'internal',hasResidentKey:true,hasUserVerification:true,isUserVerified:true,automaticPresenceSimulation:true}})
 await cmd('Emulation.setDeviceMetricsOverride',{width:1024,height:800,deviceScaleFactor:1,mobile:false})
 await cmd('Page.navigate',{url:base+'/'})
 if(['standalone','legacy'].includes(process.argv[2])){
   const state="document.querySelector('[role=status]')?.textContent"
   await until(state+"==='未登录'")
   await run("document.querySelector('#register').click()")
   await until(state+"?.startsWith('当前账号 ')")
   const account=await run(state)
   await run("document.querySelector('#logout').click()")
   await until(state+"==='未登录'")
   await run("document.querySelector('#login').click()")
   await until(state+"?.startsWith('当前账号 ')")
   if(await run(state)!==account)throw Error('account changed')
   console.log('PASS',process.argv[2],'enrollment, logout and same-account login via auth')
   return
 }
 await until("typeof pendingPair!=='undefined' && document.querySelector('#pairBox canvas')!=null")
 await run("stopPair();$('agree').checked=true;ceremony(true)")
 const sub=await run("manage('status').then(x=>x.sub)")
 if(!sub)throw Error('missing session')
 await run("render()")
 if(await run("!!document.querySelector('a[href*=\"mail.vman.pub\"],a[href*=\"cloud.vman.pub\"]')"))throw Error('product shortcut')
 await run("ceremony(true)")
 if(await run("manage('passkey_list').then(x=>x.length)")!==2||await run("manage('status').then(x=>x.sub)")!==sub)throw Error('second credential')
 console.log('PASS add passkey to existing account')
 await run("manage('profile_save',{username:'demo_user',nickname:'演示'})")
 if(await run("manage('profile').then(x=>x.nickname)")!=='演示')throw Error('profile')
 if(await run("manage('profile_save',{username:'other'}).then(()=>true,()=>false)"))throw Error('rename')
 console.log('PASS WebAuthn registration and profile')
 const post=async (op,payload,cookie='')=>{
   const r=await fetch('http://127.0.0.1:18957/api',{method:'POST',redirect:'error',headers:{origin:base,'x-vman':'1','content-type':'application/json',cookie},body:JSON.stringify({op,payload})})
   return {ok:r.ok,data:await r.json(),cookie:r.headers.get('set-cookie')?.split(';')[0]}
 }
 async function approve(){
   const {data}=await post('pair_create',{audience:'mail'})
   const challenge=new URL(data.url).hash.slice(6)
   const status=await post('pair_status',{challenge})
   if(status.data.pin!==data.pin||data.pin.length!==8||status.data.verifier||data.url.includes(data.verifier))throw Error('challenge')
   if((await post('pair_approve',{expected:sub,challenge})).ok)throw Error('anonymous approval')
   await run("manage('pair_approve',"+JSON.stringify({expected:sub,challenge})+")")
   return {verifier:data.verifier}
 }
 const ticket=await approve()
 const results=await Promise.all([post('pair_claim',ticket),post('pair_claim',ticket)])
 const ok=results.filter(r=>r.ok&&r.cookie)
 if(ok.length!==1||ok[0].data.token||(await post('status',{},ok[0].cookie)).data.sub!==sub)throw Error('claim')
 if((await post('recovery',{},ok[0].cookie)).ok)throw Error('paired privilege')
 console.log('PASS QR, anonymous denial, racing claims and independent session')
 const paired=await approve()
 // Simulate a fresh scanner target in this disposable, loopback-only browser.
 await cmd('Network.clearBrowserCookies')
 await run("activeSub=''")
 await run("manage('pair_claim',"+JSON.stringify(paired)+").then(()=>render())")
 const sessionId=await run("request('devices').then(ds=>ds.find(d=>d.current==='true').id)")
 if(!sessionId||await run("request('recovery').then(()=>true,()=>false)"))throw Error('paired privilege guard')
 await run("manage('profile_save',{username:'demo_user',nickname:'免验证昵称'})")
 await run("window.pendingTest=manage('recovery').then(()=>true,()=>false);void 0")
 await until("$('verifyDialog').open")
 await run("$('verifyActions').lastChild.click()")
 if(await run("pendingTest"))throw Error('cancelled operation')
 await run("window.pendingTest=manage('recovery').then(x=>!!x.recovery);void 0")
 await until("$('verifyDialog').open")
 await run("$('verifyActions').firstChild.click()")
 if(!await run("pendingTest"))throw Error('resume')
 if(await run("request('devices').then(ds=>ds.find(d=>d.current==='true'&&d.fresh==='true')?.id)")!==sessionId)throw Error('session replaced')
 if((await post('recovery',{},ok[0].cookie)).ok)throw Error('sibling privilege')
 await run("request('recovery').then(x=>!!x.recovery)")
 console.log('PASS paired step-up, cancel, resume, nickname, session isolation')
 await run("manage('logout').then(()=>ceremony(false)).then(()=>render())")
 const stale=await approve()
 await run("manage('logout')")
 if((await post('pair_claim',stale)).ok)throw Error('stale approval')
 await run("ceremony(false)")
 await run("manage('recovery').then(x=>{window.oldCode=x.recovery})")
 await run("manage('logout')")
 await run("ceremony(true,oldCode).then(r=>{if(!r.recovery||r.recovery===oldCode)throw Error('no rotation')})")
 if(await run("manage('passkey_recover_begin',{recovery:oldCode}).then(()=>true,()=>false)"))throw Error('old code')
 if((await post('status',{},ok[0].cookie)).data.sub)throw Error('session not revoked')
 if(await run("manage('status').then(x=>x.sub)")!==sub)throw Error('changed owner')
 console.log('PASS recovery, rotation, account continuity and old session revocation')
}
main().catch(e=>{console.error(e);process.exitCode=1}).finally(()=>{clearTimeout(timeout);browser.kill()})
