import {betterAuth} from 'better-auth'
import {oauthProvider} from '@better-auth/oauth-provider'

export const origin = 'https://auth.vman.pub'

export function createVmanAuth({database, secret, google, github}) {
  if (!database || typeof secret !== 'string' || secret.length < 32) {
    throw Error('VMan requires an identity database and a server secret')
  }
  const socialProviders = {}
  for (const [name, config] of Object.entries({google, github})) {
    if (!config) continue
    if (!config.clientId || !config.clientSecret) throw Error('Incomplete ' + name + ' configuration')
    socialProviders[name] = {
      clientId: config.clientId,
      clientSecret: config.clientSecret,
      requireEmailVerification: true,
      ...(name === 'google' ? {includeGrantedScopes: false, disableIdTokenSignIn: true} : {}),
    }
  }
  if (!Object.keys(socialProviders).length) throw Error('No VMan login provider configured')
  return betterAuth({
    appName: 'VMan',
    baseURL: origin,
    trustedOrigins: [origin],
    database, secret, socialProviders,
    account: {encryptOAuthTokens: true, accountLinking: {enabled: false}},
    emailAndPassword: {enabled: false},
    rateLimit: {enabled: true, window: 60, max: 60},
    plugins: [
      oauthProvider({
        disableJwtPlugin: true,
        allowDynamicClientRegistration: false,
        loginPage: '/sign-in',
        consentPage: '/consent',
        scopes: ['openid', 'profile', 'email'],
      }),
    ],
  })
}
