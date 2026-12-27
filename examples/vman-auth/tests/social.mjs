import {clients,sso} from "./clients.mjs"
import {memoryAdapter} from '@better-auth/memory-adapter'
import {createVmanAuth, origin as base} from '../auth.mjs'
const api = base + '/api/auth'
const responses={
 'https://github.com/login/oauth/access_token':{access_token:'test',token_type:'bearer'},
 'https://api.github.com/user':{id:75,login:'test',email:'test@example.org'},
 'https://api.github.com/user/emails':[{email:'test@example.org',primary:true,verified:true}],
 'https://oauth2.googleapis.com/token':{access_token:'test',token_type:'Bearer',id_token:'e30.'+btoa(JSON.stringify({sub:'77',name:'test',email:'google@example.org',email_verified:true})).replace(/=/g,'')+'.test'}
}
globalThis.fetch=async input=>{
 const key=String(input.url||input).split('?')[0]
 if(!responses[key])throw Error('unexpected '+key)
 return new Response(JSON.stringify(responses[key]),{headers:{'content-type':'application/json'}})
}

function check(ok, what) {
  if (!ok) throw Error(what)
}
function cookies(response) {
  return response.headers.getSetCookie().map(c => c.split(';')[0]).join('; ')
}
async function main() {
  const db = {oauthClient:clients, oauthAccessToken:[], oauthRefreshToken:[], oauthConsent:[],user: [], account: [], session: [], verification: []}
  const options = {clientId: 'fixture', clientSecret: 'fixture'}
  const auth = createVmanAuth({
    database: memoryAdapter(db), google: options, github: options,
    secret: 'test-only-not-a-production-secret-482983565',
  })
  const get = (url, cookie) => auth.handler(new Request(url, {headers: {cookie}}))
  for (const provider of ['github','google']) {
    const r = await auth.handler(new Request(api+'/sign-in/social', {
      method: 'POST', headers: {'Content-Type':'application/json', Origin:base},
      body: JSON.stringify({provider, callbackURL:base+'/done'}),
    }))
    const url = new URL((await r.json()).url)
    const state = url.searchParams.get('state')
    check(r.status === 200 && state && url.searchParams.get('code_challenge_method') === 'S256', 'PKCE')
    check(url.searchParams.get('redirect_uri') === api+'/callback/'+provider, 'redirect_uri')
    const callback = api+'/callback/'+provider+'?code=test&state='+state
    const ret = await get(callback, cookies(r))
    check(ret.status === 302 && ret.headers.get('location') === base+'/done', 'callback')
    const session = await (await get(api+'/get-session', cookies(ret))).json()
    check(session?.user?.emailVerified && session.user.id, 'session')
    await sso(auth,api,cookies(ret),session.user.id)
    const replay = await get(callback, cookies(r))
    check(replay.headers.get('location') !== base+'/done' && !cookies(replay).includes('session_token='), 'replay')
    console.log('PASS '+provider+' PKCE, callback, session and replay rejection')
  }
  check(db.user.length === 2 && db.account.length === 2, 'account count')
  console.log('PASS VMan Auth')
}
main().catch(e => console.error('FAIL', String(e)))
