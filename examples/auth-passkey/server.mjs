import {createAuth} from '../../sdk/vjsx/auth.mjs'

const origin = 'https://identity.example.test'
const auth = createAuth({origin})

export function http(ctx) {
  ctx.setHeader('cache-control','no-store')
  ctx.setHeader('content-security-policy',"default-src 'none'; script-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'")
  const asset = name => ctx.runtime.readTextFile(ctx.runtime.moduleRoot + '/' + name)
  if (ctx.method === 'GET' && ctx.path === '/') {
    return ctx.html(asset('index.html').replace('/* SDK */', () => asset('auth-browser.mjs')),200)
  }
  if (ctx.method !== 'POST' || ctx.path !== '/api' || ctx.header('origin') !== origin ||
      ctx.header('content-type') !== 'application/json') return ctx.json({error:'forbidden'},403)
  try {
    const {passkey,session} = auth(ctx)
    const {op,input} = ctx.jsonBody({})
    switch (op) {
      case 'status': return ctx.json({account:session.current()},200)
      case 'register':
        if (session.current()) break
        return ctx.json(passkey.beginRegistration(),200)
      case 'registered': return ctx.json(passkey.finishRegistration(input),200)
      case 'login': return ctx.json(passkey.beginAuthentication(),200)
      case 'authenticated': return ctx.json(passkey.finishAuthentication(input),200)
      case 'logout': return ctx.json(session.logout(),200)
    }
  } catch {}
  return ctx.json({error:'request_failed'},400)
}
