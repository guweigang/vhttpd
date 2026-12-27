export const clients = ['mail', 'cloud'].map(name => ({
  id: name, clientId: name, public: true, name,
  redirectUris: ['https://'+name+'.vman.pub/auth/callback'],
  tokenEndpointAuthMethod: 'none', requirePKCE: true, skipConsent: true,
  grantTypes: ['authorization_code'], responseTypes: ['code'], scopes: ['openid','profile','email'],
}))
export async function sso(auth, api, cookie, subject) {
  for (const client of clients) {
    const verifier = Array.from(crypto.getRandomValues(new Uint8Array(32)), b => b.toString(16).padStart(2, "0")).join("")
    const digest = await crypto.subtle.digest('SHA-256',new TextEncoder().encode(verifier))
    const challenge = btoa(String.fromCharCode(...new Uint8Array(digest))).replaceAll('+','-').replaceAll('/','_').replace(/=+$/,'')
    const params = {client_id:client.clientId, redirect_uri:client.redirectUris[0]}
    const query = new URLSearchParams({...params, response_type:'code', scope:'openid profile email',
      code_challenge:challenge, code_challenge_method:'S256', state:'sample-state'})
    const res = await auth.handler(new Request(api+'/oauth2/authorize?'+query,{headers:{cookie,accept:'text/html'}}))
    const loc = res.headers.get('location')
    if (!loc?.startsWith(params.redirect_uri+'?')) throw Error('authorize '+res.status+' '+(loc||await res.text()).slice(0,180))
    const url = new URL(loc)
    const code = url.searchParams.get('code')
    if (!code || url.searchParams.get('state') !== 'sample-state') throw Error('code missing '+url.searchParams.get('error'))
    const exchange = () => auth.handler(new Request(api+'/oauth2/token',{method:'POST',
      headers:{'content-type':'application/x-www-form-urlencoded'},
      body:new URLSearchParams({...params, code, grant_type:'authorization_code',code_verifier:verifier}).toString()}))
    const token = await exchange()
    if (!token.ok) throw Error('exchange '+token.status+' '+(await token.text()).slice(0,160))
    const data = await token.json()
    const user = await auth.handler(new Request(api+'/oauth2/userinfo',{headers:{authorization:'Bearer '+data.access_token}}))
    if (!user.ok || (await user.json()).sub !== subject) throw Error('userinfo '+user.status)
    if ((await exchange()).ok) throw Error('code reused')
    console.log('PASS SSO '+client.name)
  }
}
