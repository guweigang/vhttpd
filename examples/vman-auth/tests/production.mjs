// Run the production handler with fixture providers and a fake native store.
// No credential, network connection or real workspace is used.
import {http} from '../server.mjs'
const accounts = new Map()
let counter = 0
globalThis.vhttpdHost = {managedAccess(op,auth,raw) {
  const {proof}=JSON.parse(raw)
  if(op==='view') return JSON.stringify({owner:true,workspace_id:auth.slice(7)})
  if(op==='identity_create')return JSON.stringify({token:'dummy-'+(++counter)})
  if(op==='identity_verify'){
    if(accounts.get(proof)!==auth.slice(7))throw Error('identity_mismatch')
    return '{"ok":true}'
  }
  if(op==='identity_login'){
    if(!accounts.has(proof))throw Error('identity_unlinked')
    return JSON.stringify({token:accounts.get(proof)})
  }
  if(op==='identity_bind'){
    if(accounts.has(proof))throw Error('identity_conflict')
    accounts.set(proof,auth.slice(7))
    return '{"ok":true}'
  }
  throw Error('unexpected operation')
}}
const check=(ok,label)=>{if(!ok)throw Error(label)}
const requests=[]
globalThis.fetch=async (url,init)=>{
  const target=String(url.url||url)
  requests.push(target)
  const profiles={
    'https://api.github.com/user':{id:123},
    'https://openidconnect.googleapis.com/v1/userinfo':{sub:'123'},
  }
  let data=profiles[target]
  if(!data) {
    check(['https://github.com/login/oauth/access_token','https://oauth2.googleapis.com/token'].includes(target),'bad endpoint')
    check(String(init.method).toUpperCase()==='POST','method')
    check(String(init.body).includes('code_verifier='),'missing verifier')
    data={access_token:'dummy-token',token_type:'Bearer'}
  }
  return new Response(JSON.stringify(data),{headers:{'content-type':'application/json'}})
}
async function call(input,cookie=''){
  const headers={origin:'https://auth.vman.pub','content-type':'application/json','x-vman':'1',cookie}
  let next=''
  const result=await http({
    path:'/api',method:'POST',header:k=>headers[k],jsonBody:()=>input,
    setHeader(k,v){if(k==='set-cookie')next=v.split(';')[0]},
    json(body,status){return {body,status}}
  })
  return {...result,cookie:next}
}
async function run(){
 check((await call({op:'passkey_enroll'})).status===400&&counter===0,'passkey consent')
 for(const provider of ['github','google']){
  check((await call({op:'start',provider})).status===400,'consent before OAuth')
  for(let pass=0;pass<2;pass++){
   const start=await call({op:'start',provider,accepted:true})
   const u=new URL(start.body.url)
   check(u.searchParams.get('code_challenge_method')==='S256','PKCE')
   check(u.searchParams.get('redirect_uri')==='https://auth.vman.pub/api/auth/callback/'+provider,'wrong redirect')
   const input={op:'finish',provider,state:u.searchParams.get('state'),code:'fixture'}
   const done=await call(input,start.cookie)
   check(done.status===200&&done.cookie.startsWith('__Host-vman=dummy-'),'callback '+provider+' '+requests.length)
   check((await call(input,start.cookie)).status===400,'state reuse')
  }
  console.log('PASS '+provider+' handler, repeat login and state consumption')
 }
 for(const id of ['dummy-1','dummy-2']){
  const cookie='__Host-vman='+id
  const start=await call({op:'start',provider:'google',verify:true},cookie)
  const url=new URL(start.body.url)
  const input={op:'finish',provider:'google',state:url.searchParams.get('state'),code:'fixture'}
  const done=await call(input,cookie+'; '+start.cookie)
  check(!done.cookie&&(id==='dummy-1'?done.body.error==='identity_mismatch':done.body.ok),'same-account reauthentication')
 }
 check(counter===2&&accounts.size===2,'subject isolation')
 console.log('PASS production handler')
}
run().catch(e=>console.error('FAIL',e.message))
