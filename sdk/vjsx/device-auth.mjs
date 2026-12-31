import {QrCode} from './vendor/qrcodegen.mjs'
import crypto from 'node:crypto'

// Browser receives the public QR matrix and a separate one-use verifier.
// The caller must not log either the response or the claim body.
export function deviceAuth(access) {
  const call=(op,data,session='')=>access('identity_pair_'+op,session,data)
  return {
    create(audience,urlForChallenge) {
      const verifier=Array.from(globalThis.crypto.getRandomValues(new Uint8Array(32)),b=>b.toString(16).padStart(2,'0')).join('')
      const challenge=crypto.createHash('sha256').update(verifier).digest('hex')
      const url=urlForChallenge(challenge)
      const qr=QrCode.encodeText(url,QrCode.Ecc.MEDIUM)
      const matrix=qr.getModules().map(line=>line.map(bit=>bit?'1':'0').join(''))
      return {...call('create',{challenge,audience}),verifier,matrix,url}
    },
    status:challenge=>call('status',{challenge}),
    decide:(session,expected,challenge,approve)=>call(approve?'approve':'reject',{challenge,expected},session),
    cancel:verifier=>call('cancel',{verifier}),
    claim:verifier=>call('claim',{verifier})
  }
}
