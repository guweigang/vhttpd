import {stepUp} from '../../sdk/vjsx/step-up.mjs'
import {profile,saveProfile} from './profiles.mjs'
import {deviceAuth} from '../../sdk/vjsx/device-auth.mjs'
import {github, google} from '@better-auth/core/social-providers'
import crypto from 'node:crypto'
import fs from 'node:fs'

const pairing=deviceAuth(access)
const origin = 'https://auth.vman.pub'
const hex = value => typeof value === 'string' && /^[a-f0-9]{64}$/.test(value)
const random = () => Array.from(globalThis.crypto.getRandomValues(new Uint8Array(32)),b=>b.toString(16).padStart(2,'0')).join('')
const digest = value => crypto.createHash('sha256').update(value).digest('hex')
const env = process.env
const providers = {}
for (const [name, factory] of Object.entries({google,github})) {
  const clientId = env[name.toUpperCase()+'_CLIENT_ID']
  const clientSecret = env[name.toUpperCase()+'_CLIENT_SECRET']
  if (clientId && clientSecret) providers[name] = factory({clientId,clientSecret,
    disableDefaultScope:true, scope:name==='google'?['openid','profile']:['read:user'], includeGrantedScopes:false})
}
function guard(ok) { if (!ok) throw Error('invalid_request') }
function access(op, token, data={}) {
  return JSON.parse(globalThis.vhttpdHost.managedAccess(op,token?'Bearer '+token:'',JSON.stringify(data)))
}
function view(token) {
  if (!token) return ''
  try { const v=access('view',token); return v.owner?v.workspace_id:'' } catch { return '' }
}
function cookie(ctx,name) {
  const part=(ctx.header('cookie')||'').split(';').map(x=>x.trim()).find(x=>x.startsWith('__Host-'+name+'='))
  return part?part.split('=')[1]:''
}
function put(ctx,name,value,age) {
  ctx.setHeader('set-cookie','__Host-'+name+'='+value+'; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age='+age)
}
function proof(provider,id) {
  guard(hex(env.VMAN_ROOT) && id)
  return digest(env.VMAN_ROOT+'|'+provider+'|'+id)
}
function clientKey(client) {
  guard(client==='mail'||client==='cloud')
  const key = env['VMAN_'+client.toUpperCase()]
  guard(hex(key))
  return key
}
// A single lane serializes read/unlink. Records are short-lived, never store provider tokens.
function issue(payload,ttl) {
  const code=random()
  fs.writeFileSync(env.VMAN_PENDING+'/'+digest(code),JSON.stringify({...payload,expires:Date.now()+ttl}),{flag:'wx',mode:0o600})
  return code
}
function redeem(code,kind,consume=true) {
  guard(hex(code))
  const path=env.VMAN_PENDING+'/'+digest(code)
  const record=JSON.parse(fs.readFileSync(path,'utf8'))
  if(consume)fs.rmSync(path)
  guard(record.expires>Date.now() && record.kind===kind)
  return record
}
async function social(ctx,d,token,sub) {
  guard(d.provider==='google'||d.provider==='github')
  const provider=providers[d.provider]
  guard(provider)
  const redirectURI=origin+'/api/auth/callback/'+d.provider
  if (d.op==='start') {
    const verify=d.verify===true
    if(verify)guard(sub)
    else if(sub)stepUp(access,token).requireRecent()
    else guard(d.accepted===true||d.existingOnly===true)
    const codeVerifier=random(), browser=random()
    const state=issue({kind:d.provider,hash:digest(browser),codeVerifier,sub,verify,session:digest(token),existingOnly:d.existingOnly===true,accepted:d.accepted===true},600000)
    const url=await provider.createAuthorizationURL({redirectURI,state,codeVerifier})
    put(ctx,'vman_flow',browser,600)
    if(verify)url.searchParams.set('prompt','select_account')
    return {url:String(url)}
  }
  let rec
  try { rec=redeem(d.state,d.provider) } catch { throw Error("flow_expired") }
  guard(rec.hash===digest(cookie(ctx,'vman_flow')) && rec.sub===sub && rec.session===digest(token) && typeof d.code==='string' && d.code.length<4096)
  const gh=d.provider==='github'
  let profile
  try {
    const tokens=await provider.validateAuthorizationCode({redirectURI,code:d.code,codeVerifier:rec.codeVerifier})
    guard(tokens?.accessToken)
    const response=await fetch(gh?'https://api.github.com/user':'https://openidconnect.googleapis.com/v1/userinfo',{
      headers:{Authorization:'Bearer '+tokens.accessToken,'User-Agent':'VMan-Auth',Accept:'application/json'},redirect:'error'})
    guard(response.ok)
    profile=await response.json()
  }catch{throw Error('provider_unavailable')}
  const id=gh?profile.id:profile.sub
  guard(gh?Number.isSafeInteger(id)&&id>0:typeof id==='string'&&id.length>0)
  const args={proof:proof(d.provider,id)}
  if(rec.verify)return stepUp(access,token).verify('identity_verify',args)
  if(sub){
    stepUp(access,token).requireRecent()
    return access('identity_bind',token,args)
  }
  let session
  try { session=access('identity_login','',args) }
  catch(e) {
    if(!String(e.message).includes('identity_unlinked'))throw e
    if(rec.existingOnly)throw Error('identity_mismatch')
    guard(rec.accepted===true)
    session=access('identity_create','')
    access('identity_bind',session.token,args)
  }
  put(ctx,'vman',session.token,28800)
  return {ok:true}
}
async function handle(ctx,d) {
  if(ctx.path==='/internal/exchange') {
    guard(ctx.header('authorization')==='Bearer '+clientKey(d.client))
    // Activation can be retried after a mistyped invitation. It cannot
    // authorize login or binding, and is tied to the original PKCE verifier.
    const activating=d.mode==='activate'
    const item=activating?redeem(d.code,'activation',false):redeem(d.code,'grant')
    guard(hex(d.verifier)&&digest(d.verifier)===item.challenge&&item.client===d.client&&item.mode===d.mode)
    const activation=d.mode==='login'&&d.onboard===true
      ?issue({kind:'activation',mode:'activate',client:d.client,sub:item.sub,challenge:item.challenge},600000):undefined
    return {activation,credential:proof(d.client,item.sub),account:item.sub}
  }
  guard(ctx.path==='/api'&&ctx.header('origin')===origin&&ctx.header('x-vman')==='1')
  const token=cookie(ctx,'vman'),sub=view(token)
  if(d.op==='status')return {sub,providers:Object.keys(providers)}
  const p=d.payload||{}
  const {devices,requireRecent:recent,verify}=stepUp(access,token)
  if(d.expected && d.expected!==sub)throw Error('identity_mismatch')
  if(d.op==='pair_create'){
    guard(!sub&&['mail','cloud','vman'].includes(p.audience))
    return pairing.create(p.audience,key=>origin+'/#pair='+key)
  }
  if(d.op==='pair_status'){
    guard(hex(p.challenge))
    return pairing.status(p.challenge)
  }
  if(d.op==='pair_approve'||d.op==='pair_reject'){
    guard(sub&&p.expected===sub&&hex(p.challenge))
    if(d.op==='pair_approve')guard(devices().some(x=>x.current==='true'&&x.paired==='false'))
    return pairing.decide(token,sub,p.challenge,d.op==='pair_approve')
  }
  if(d.op==='pair_cancel'||d.op==='pair_claim'){
    guard(hex(p.verifier))
    if(d.op==='pair_cancel')return pairing.cancel(p.verifier)
    guard(!sub)
    const result=pairing.claim(p.verifier)
    if(result.token)put(ctx,'vman',result.token,28800)
    return {state:result.state}
  }
  if(d.op==='profile'&&sub)return profile(sub)
  if(d.op==='profile_save'){
    guard(sub)
    const current=profile(sub)
    const username=p.username??current.username
    if(String(username).trim().toLowerCase()!==current.username)recent()
    return saveProfile(sub,{username,nickname:p.nickname??current.nickname})
  }
  if(d.op==='devices'&&sub)return devices()
  if(d.op==='revoke'){
    recent();guard(typeof p.id==='string')
    return access('identity_revoke',token,{id:p.id})
  }
  if(d.op==='recovery'){
    recent()
    return access('identity_recovery',token)
  }
  if(sub&&['passkey_enroll','passkey_register','passkey_remove'].includes(d.op))recent()

  if(d.op==='start'||d.op==='finish')return social(ctx,d,token,sub)
  if(d.op==='logout') {
    if(sub)access('logout',token)
    put(ctx,'vman','',0)
    return {ok:true}
  }
  if(d.op==='stepup'||(d.op==='grant'&&d.mode==='stepup')){
    clientKey(d.client)
    guard(hex(d.challenge))
    const until=recent()*1000
    const ttl=Math.min(60000,until-Date.now())
    guard(ttl>0)
    return {code:issue({kind:'grant',sub,client:d.client,challenge:d.challenge,mode:'stepup'},ttl)}
  }
  if(d.op==='pause'||d.op==='silent'){
    clientKey(d.client)
    if(!sub)return {code:null}
    const name='pause_'+d.client, marker=digest('pause:'+d.client+':'+token)
    if(d.op==='pause'){
      put(ctx,name,marker,28800)
      return {code:null}
    }
    guard(hex(d.challenge))
    if(cookie(ctx,name)===marker)return {code:null}
    return {code:issue({kind:'grant',sub,client:d.client,challenge:d.challenge,mode:'login'},60000)}
  }
  if(d.op==='grant'){
    if(d.mode!=='login')recent()
    guard(sub&&hex(d.challenge)&&(['login','bind'].includes(d.mode)||(d.client==='cloud'&&['rotate_old','rotate_new'].includes(d.mode))))
    clientKey(d.client)
    if(d.mode==='login')put(ctx,'pause_'+d.client,'',0)
    return {code:issue({kind:'grant',sub,client:d.client,challenge:d.challenge,mode:d.mode},d.mode==="rotate_old"?300000:60000)}
  }
  const input={origin}
  for(const k of ['id','client','data','handle','signature']){
    const v=d.payload?.[k]
    if(v!==undefined){guard(typeof v==='string'&&v.length<=16384);input[k]=v}
  }
  if(d.op==='passkey_recover_begin'||d.op==='passkey_recover_finish'){
    guard(!sub&&typeof p.recovery==='string'&&/^[a-f0-9]{24}-[a-f0-9]{48}$/.test(p.recovery))
    const result=access(d.op,'',{...input,recovery:p.recovery})
    if(d.op==='passkey_recover_begin')return result
    put(ctx,'vman',result.token,28800)
    return {recovery:result.recovery}
  }
  if(d.op==='passkey_verify_begin'||d.op==='passkey_verify_finish')return verify(d.op,input)
  if(d.op==='passkey_begin')return access(d.op,'',input)
  if(d.op==='passkey_login'){
    const result=access(d.op,'',input)
    put(ctx,'vman',result.token,28800)
    return {ok:true}
  }
  if(d.op==='passkey_enroll'){
    if(sub)return access(d.op,token,input)
    guard(d.payload?.accepted===true)
    const session=access('identity_create','')
    const challenge=access(d.op,session.token,input)
    put(ctx,'vman_pending',session.token,120)
    return challenge
  }
  if(d.op==='passkey_register'){
    const target=sub?token:cookie(ctx,'vman_pending')
    guard(target)
    const result=access(d.op,target,input)
    if(!sub)put(ctx,'vman',target,28800)
    return result
  }
  if(sub&&d.op==='passkey_list')return access(d.op,token,input)
  if(sub&&d.op==='passkey_remove'&&access('passkey_list',token,input).length>1)return access(d.op,token,input)
  throw Error('invalid_request')
}
// Only this empty relay may be framed. The parent origin selects the product.
const relay = `<!doctype html><meta charset="utf-8"><script>
addEventListener('message',async event=>{
  const client=event.origin==='https://mail.vman.pub'?'mail':event.origin==='https://cloud.vman.pub'?'cloud':''
  if(!client||event.source!==parent||parent===window)return
  const {op,challenge}=event.data||{}
  if(op!=='silent'&&op!=='pause'&&op!=='stepup')return
  let code=null
  try{
    const r=await fetch('/api',{method:'POST',headers:{'Content-Type':'application/json','X-VMan':'1'},
      credentials:'same-origin',redirect:'error',body:JSON.stringify({op,challenge,client})})
    if(r.ok)code=(await r.json()).code
  }catch{}
  parent.postMessage({op,challenge,code},event.origin)
},{once:true})
</script>`

export async function http(ctx){
  ctx.setHeader('cache-control','no-store')
  ctx.setHeader('referrer-policy','no-referrer')
  ctx.setHeader('content-security-policy',"default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'; img-src data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
  if(ctx.method==='GET'&&ctx.path==='/api'){
    ctx.setHeader('content-security-policy',"default-src 'none'; script-src 'unsafe-inline'; connect-src 'self'; frame-ancestors https://mail.vman.pub https://cloud.vman.pub; base-uri 'none'; form-action 'none'")
    return ctx.html(relay,200)
  }
  if(ctx.method==='GET'&&['/','/api/auth/callback/google','/api/auth/callback/github'].includes(ctx.path))
    return ctx.html(ctx.runtime.readTextFile(ctx.runtime.moduleRoot+'/index.html'),200)
  try{
    guard(ctx.method==='POST'&&(ctx.header('content-type')||'').startsWith('application/json'))
    const result=await handle(ctx,ctx.jsonBody({}))
    return ctx.json(result,200)
  }catch(e){
    if(String(e.message).includes('identity_mismatch'))return ctx.json({error:'identity_mismatch'},400)
    if(['flow_expired','provider_unavailable','reauth_required','invalid_profile','username_taken','username_fixed'].includes(e.message))return ctx.json({error:e.message},400)
    return ctx.json({error:String(e.message).includes('identity_conflict')?'identity_conflict':'request_failed'},400)
  }
}
