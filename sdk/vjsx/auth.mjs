// Server entry point. Bind a new facade for every request, never cache it.
import {deviceAuth} from './device-auth.mjs'

export function readCookie(ctx, name) {
  const prefix = '__Host-' + name + '='
  return (ctx.header('cookie') || '').split(';').map(v => v.trim())
    .find(v => v.startsWith(prefix))?.slice(prefix.length) || ''
}

export function writeCookie(ctx, name, value, seconds) {
  if (!/^[\w-]+$/.test(name) || !/^[\w-]*$/.test(value) || !Number.isSafeInteger(seconds))
    throw Error('invalid_cookie')
  ctx.setHeader('set-cookie', '__Host-' + name + '=' + value +
    '; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=' + seconds)
}

function credential(input, registration = false) {
  const result = {}
  for (const key of ['id', 'client', 'data', 'handle', ...(registration ? [] : ['signature'])]) {
    const value = input?.[key]
    if (typeof value !== 'string' || !value || value.length > 16384) throw Error('invalid_passkey')
    result[key] = value
  }
  return result
}

export function createAuth({origin, cookie = 'auth', host = () => globalThis.vhttpdHost?.auth}) {
  if (!/^https:\/\/[a-z0-9.-]+$/.test(origin) || !/^[\w-]+$/.test(cookie)) throw Error('invalid_auth_config')
  return function forRequest(ctx) {
    const api = host()
    if (!api) throw Error('auth_host_unavailable')
    const token = readCookie(ctx, cookie)
    const pending = cookie + '_pending'
    const user = {token}
    const scope = {origin, token}
    const save = value => {
      if (!value) throw Error('invalid_session')
      writeCookie(ctx, cookie, value, 28800)
      return {ok: true}
    }
    const session = {
      current() {
        if (!token) return ''
        try { return api.session.current(user).workspace_id }
        catch (e) {
          if (['unauthorized','invalid_workspace','invalid_token','forbidden'].includes(e.message)) return ''
          throw e
        }
      },
      list: () => api.session.list(user),
      requireRecent: () => Number(api.session.requireRecent(user).verified_until),
      revoke(id) {
        session.requireRecent()
        return api.session.revoke({token,id})
      },
      logout() {
        if (session.current()) api.session.logout(user)
        writeCookie(ctx, cookie, '', 0)
        return {ok:true}
      }
    }
    const passkey = {
      beginRegistration() {
        if (session.current()) {
          session.requireRecent()
          return api.passkey.beginRegistration(scope)
        }
        const created = api.identity.create()
        const options = api.passkey.beginRegistration({origin, token:created.token})
        writeCookie(ctx, pending, created.token, 120)
        return options
      },
      finishRegistration(input) {
        const existing = session.current()
        if (existing) session.requireRecent()
        const target = existing ? token : readCookie(ctx, pending)
        if (!target) throw Error('registration_expired')
        api.passkey.finishRegistration({origin,token:target,...credential(input,true)})
        return existing ? {ok:true} : save(target)
      },
      beginAuthentication: () => api.passkey.beginAuthentication({origin}),
      finishAuthentication: input => save(api.passkey.finishAuthentication({origin,...credential(input)}).token),
      beginVerification: () => api.passkey.beginVerification(scope),
      finishVerification: input => api.passkey.finishVerification({...scope,...credential(input)}),
      beginRecovery: recovery => api.passkey.beginRecovery({origin,recovery}),
      finishRecovery(input) {
        const result = api.passkey.finishRecovery({origin,recovery:input.recovery,...credential(input,true)})
        save(result.token)
        return {recovery:result.recovery}
      },
      list: () => api.passkey.list(scope),
      remove(id) {
        session.requireRecent()
        return api.passkey.remove({...scope,id})
      }
    }
    // Only trusted server code may produce an external identity proof.
    const identity = {
      login: proof => save(api.identity.login({proof}).token),
      register(proof) {
        const created = api.identity.create()
        api.identity.bind({token:created.token,proof})
        return save(created.token)
      },
      bind(proof) {
        session.requireRecent()
        return api.identity.bind({token,proof})
      },
      verify: proof => api.identity.verify({token,proof}),
      recovery() {
        session.requireRecent()
        return api.identity.recovery(user)
      }
    }
    const pairing = deviceAuth(api.device)
    const device = {
      create: (audience, urlForChallenge) => pairing.create(audience,urlForChallenge),
      status: pairing.status,
      cancel: pairing.cancel,
      decide(expected,challenge,approve) {
        if (approve && !session.list().some(d => d.current === 'true' && d.paired === 'false'))
          throw Error('direct_session_required')
        return pairing.decide(token,expected,challenge,approve)
      },
      claim(verifier) {
        if (session.current()) throw Error('already_authenticated')
        const result = pairing.claim(verifier)
        if (result.token) save(result.token)
        return {state:result.state}
      }
    }
    return {passkey, session, identity, device}
  }
}
