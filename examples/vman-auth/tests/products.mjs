// Real product and broker handlers, with in-memory database and vault fixtures.
import {http as auth} from '../server.mjs'
import {vmanSession} from '../../vxcloud/lib/auth.mjs'
import {sha256Hex} from '../../vxcloud/lib/crypto.mjs'
import {http as mail} from 'agentmail-hosted'
const check=(condition,info)=>{if(!condition)throw Error(info)}
let owner='',claims=0,uses=0,link='',user,metadata
globalThis.fixtureAccess=(op,bearer,raw)=>{
 const {proof,invite}=JSON.parse(raw)
 if(op==='identity_info')return JSON.stringify({account:'f'.repeat(24)})
 if(op==='issue')return '{"ok":true}'
 if(op==='identity_devices')return JSON.stringify([{current:'true',fresh:'true',verified_until:String(Math.floor(Date.now()/1000)+300)}])
 if(op==='view')return JSON.stringify({workspace_id:(bearer==='Bearer other'?'e':'f').repeat(24),owner:true})
 if(op==='status')return '{"hosted":true}'
 if(op==='identity_login'){
  if(!owner||owner!==proof)throw Error('identity_unlinked')
  return '{"token":"returning"}'
 }
 if(op==='claim'){
  if(invite!=='valid')throw Error('invalid_invite')
  claims++
  return '{}'
 }
 if(op==='login')return '{"token":"session"}'
 if(op==='identity_bind'){
  check(bearer==='Bearer session','owner session')
  owner=proof
  return '{}'
 }
 throw Error(op)
}
globalThis.vhttpdHost.auth={session:{
 current:({token})=>({workspace_id:(token==="other"?"e":"f").repeat(24)}),
 requireRecent:()=>({verified_until:Math.floor(Date.now()/1000)+300})
}}
const ctx=(path,headers,input)=>({path,method:'POST',setHeader(){},header:k=>headers[k],
 jsonBody:()=>input,json:(body,status)=>({body,status})})
const verifier='a'.repeat(64)
async function grant(client,mode='login',actor='fixture'){
 const res=await auth(ctx('/api',{'x-vman':'1','content-type':'application/json',origin:'https://auth.vman.pub',cookie:'__Host-vman='+actor},
 {op:'grant',mode,client,challenge:sha256Hex(verifier)}))
 check(res.status===200,'issue grant')
 return {mode,code:res.body.code,verifier}
}
globalThis.fetch=async(url,opts)=>{
 check(url==='http://127.0.0.1:19887/internal/exchange','exchange route')
 const res=await auth(ctx('/internal/exchange',{'content-type':'application/json',authorization:opts.headers.Authorization},JSON.parse(opts.body)))
 return {ok:res.status===200,json:()=>res.body}
}
const call=(op,data)=>mail(ctx('/manage',{origin:'https://mail.vman.pub',host:'mail.vman.pub','content-type':'application/json','x-agentmail-dashboard':'1'}, {op,data}))
const db={
 transaction:async fn=>fn(db),
 async query(sql,p){
  let rows=[]
  if(sql.includes('FROM wcp_vman_links')&&link===p[0])rows=[{user_id:user.user_id}]
  if(sql.includes('FROM wcp_vman_accounts')&&metadata)rows=[metadata]
  if(sql.startsWith('SELECT subject_hash FROM wcp_vman_links')&&link&&p[0]===user.user_id)rows=[{subject_hash:link}]
  if(sql.includes('FROM wcp_console_sessions s'))rows=[user]
  if(sql.includes('FROM wcp_invite_codes')&&p[0]==='valid')rows=[{used_count:uses,max_uses:1}]
  if(sql.includes('FROM wcp_users WHERE user_id'))rows=[user]
  return {rows}
 },
 async execute(sql,p){
  if(sql.startsWith('UPDATE wcp_invite_codes'))uses++
  if(sql.startsWith('INSERT INTO wcp_users'))user={user_id:p[0],email:null,display_name:p[1],role:p[2],status:p[4]}
  if(sql.startsWith('INSERT INTO wcp_vman_accounts'))metadata={account_label:p[1],binding_id:p[2]}
  if(sql.startsWith('DELETE FROM wcp_vman_accounts'))metadata=null
  if(sql.startsWith('DELETE FROM wcp_vman_links'))link=''
  if(sql.startsWith('UPDATE wcp_vman_links'))link=p[0]
  if(sql.startsWith('INSERT INTO wcp_vman_links'))link=p[0]
 }
}
const cloud=data=>vmanSession({header:()=> 'https://cloud.vman.pub'},db,{consoleSessionSeconds:300,passwordIterations:2},data)
async function rejects(p,code){try{await p}catch(e){check(e.code===code,'wrong error '+e.code);return}throw Error('expected '+code)}
async function probe(client,op='silent',cookie='__Host-vman=fixture'){
 const headers={}
 const req=ctx('/api',{origin:'https://auth.vman.pub','x-vman':'1',cookie,'content-type':'application/json'},
   {op,client,challenge:sha256Hex(verifier)})
 req.setHeader=(k,v)=>headers[k]=v
 const res=await auth(req)
 return {...res,headers}
}
async function silent(client){
 const {body}=await probe(client)
 check(body.code&&!body.sub,'opaque grant')
 return {mode:'login',code:body.code,verifier}
}
async function testSSO(){
 const issue=t=>mail(ctx('/manage',{origin:'https://mail.vman.pub',host:'mail.vman.pub','content-type':'application/json','x-agentmail-dashboard':'1','x-vman-code':t?.code,'x-vman-verifier':t?.verifier},{op:'issue',data:{name:'fixture'}}))
 check((await issue()).body.error==='stepup_required','mail sensitive API rejects missing ticket')
 check((await issue(await grant('mail','stepup','other'))).body.error==='identity_mismatch','different account')
 check((await issue(await grant('cloud','stepup'))).status!==200,'wrong audience')
 check((await issue(await grant('mail','login'))).status!==200,'wrong purpose')
 const ticket=await grant('mail','stepup')
 check((await issue(ticket)).body.ok,'verified product write')
 check((await issue(ticket)).status!==200,'stepup replay')
 console.log('PASS step-up purpose, account, audience and replay')

 check((await probe('other')).status===400,'unknown product')
 const foreign=ctx('/api',{origin:'https://cloud.vman.pub','content-type':'application/json','x-vman':'1'},{op:'silent',client:'cloud',challenge:sha256Hex(verifier)})
 check((await auth(foreign)).status===400,'direct cross-origin post blocked')
 check(!(await probe('mail','silent','')).body.code,'no central session')
 check((await probe('cloud','grant')).status===400,'no interactive ops')
 const pause=(await probe('cloud','pause')).headers['set-cookie']
 check(pause.includes('HttpOnly')&&pause.includes('Secure'),'secure pause')
 const extra='; '+pause.split(';')[0]
 check(!(await probe('cloud','silent','__Host-vman=fixture'+extra)).body.code,'explicit logout')
 check((await probe('mail','silent','__Host-vman=fixture'+extra)).body.code,'other product available')
 check((await probe('cloud','silent','__Host-vman=next'+extra)).body.code,'new central session')
 await rejects(cloud(await silent('mail')),'INVALID_LOGIN')
 await rejects(cloud({...await silent('cloud'),verifier:'c'.repeat(64)}),'INVALID_LOGIN')
}
async function run(){
 await testSSO()
 const login=await grant('mail')
 const {activation}= (await call('vman',login)).body
 check(activation&&!claims,'mail invite required')
 check((await call('vman',login)).status!==200,'grant replay')
 const input={activation,verifier,invite:'valid',accepted:true}
 await rejects(cloud({mode:'activate',code:activation,verifier,accepted:true,inviteCode:'valid'}),'INVALID_LOGIN')
 check((await call('claim',{...input,verifier:'b'.repeat(64)})).status!==200,'PKCE mismatch')
 check((await call('claim',{...input,invite:'wrong'})).status!==200&&!claims,'wrong invitation')
 check((await call('claim',input)).body.token==='session'&&claims===1,'mail activate')
 check((await call('claim',input)).status!==200&&claims===1,'no second workspace')
 check((await call('vman',await silent('mail'))).body.token==='returning','mail login')
 const start=await cloud(await silent('cloud'))
 check(start.activation&&!uses,'cloud invite required')
 const open={mode:'activate',code:start.activation,verifier,inviteCode:'valid',accepted:true}
 await rejects(cloud({...open,accepted:false}),'CONSENT_REQUIRED')
 await rejects(cloud({...open,inviteCode:'bad'}),'INVALID_INVITE_CODE')
 check((await cloud(open)).token&&uses===1,'cloud activate')
 await rejects(cloud(open),'IDENTITY_CONFLICT')
 check((await cloud(await silent('cloud'))).token&&uses===1,'cloud login')
 const authed=data=>vmanSession({header:()=> 'https://cloud.vman.pub'},db,{consoleSessionSeconds:300},data,{token:'vxvm_'+'a'.repeat(56)})
 const info=()=>authed({mode:'info'})
 const current=await info()
 check(current.linked&&current.account==='ffffffff'&&!current.canUnlink,'sole login protected')
 await rejects(authed({mode:'unlink',bindingId:current.bindingId}),'INVALID_LOGIN')
 user.email='developer@example.org'
 metadata=null
 check((await info()).linked&&!(await info()).account,'preexisting binding')
 const known=await authed({...await silent('cloud'),mode:'identify'})
 check(known.account==='ffffffff'&&!known.canUnlink,'verified backfill')
 const rotate=async id=>authed({mode:'rotate',bindingId:id,previous:await grant('cloud','rotate_old'),next:await grant('cloud','rotate_new','other')})
 await rejects(rotate('stale'),'BINDING_CHANGED')
 check((await info()).account==='ffffffff','preserves original binding')
 const result=await rotate(known.bindingId)
 check(result.token&&result.user.userId===user.user_id&&(await info()).account==='eeeeeeee','rotate ownership')
 check((await cloud(await silent('cloud'))).activation&&uses===1,'previous account loses access')
 console.log('PASS product activation, retries, isolation and direct login')
}
run().catch(e=>console.error('FAIL',e.message))
