const fs=require('fs'),{spawn}=require('child_process'),os=require('os')
// Mock only the HTTP endpoints. Exercise real navigation, callback state and retry.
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
let checks=0,failed=0
async function main(){
 const {targetId}=await cmd('Target.createTarget',{url:'about:blank'})
 sid=(await cmd('Target.attachToTarget',{targetId,flatten:true})).sessionId
 await cmd('Page.enable')
 const root=path.resolve(__dirname,'../../..')
 const auth=path.join(root,'examples/vman-auth/component/index.html')
 html=fs.readFileSync(auth,'utf8')
 await cmd('Fetch.enable',{patterns:[{urlPattern:'*'}]})
 await cmd('Page.navigate',{url:'https://auth.vman.pub/#client=mail&challenge='+'a'.repeat(64)+'&mode=bind'})
 await until("document.querySelector('#actions button') && document.body.innerText.includes('Google')")
 await run("$('agree').click();[...$('actions').children].find(b=>b.textContent.includes('Google')).click()")
 await until("document.querySelector('#error')?.textContent.includes('超时')")
 await until("document.querySelector('#title').textContent==='绑定 AgentMail' && !location.search")
 await run("$('agree').click();[...$('actions').children].find(b=>b.textContent.includes('GitHub')).click()")
 await until("document.querySelector('#account')?.textContent.includes('12345678')")
 if(opened||completed!==2||!await run("linking && requested && client==='mail' && !location.search"))throw Error('lost product context')
 console.log('PASS Google timeout, GitHub retry, original binding context, no new windows')
}
let html,opened=0,completed=0
async function until(expr){
 for(let n=0;n<120;n++){
  if(await run(expr).catch(()=>false))return
  await new Promise(r=>setTimeout(r,50))
 }
 throw Error(expr)
}
async function route({requestId,request}){
 const u=new URL(request.url)
 let body='',responseCode=200,type='text/html'
 if(u.host==='provider.invalid'){
  const provider=u.pathname.slice(1)
  body='<script>location.replace("https://auth.vman.pub/api/auth/callback/'+provider+'?state='+u.searchParams.get('state')+'&code=fixture")</script>'
 }else if(u.pathname==='/api'){
  type='application/json'
  const d=JSON.parse(request.postData)
  if(d.op==='start'&&d.accepted!==true)throw Error('missing consent')
  if(d.op==='start')body=JSON.stringify({url:'https://provider.invalid/'+d.provider+'?state='+'b'.repeat(64)})
  if(d.op==='finish'){
   completed++
   if(d.provider==='google')responseCode=504
   body='{}'
  }
  if(d.op==='status')body=JSON.stringify({providers:['google','github'],sub:completed===2?'12345678':''})
 }else body=html
 await cmd('Fetch.fulfillRequest',{requestId,responseCode,responseHeaders:[{name:'Content-Type',value:type+'; charset=utf-8'}],body:Buffer.from(body).toString('base64')})
}
main().catch(e=>{console.error(e);process.exitCode=1}).finally(()=>browser.kill())
