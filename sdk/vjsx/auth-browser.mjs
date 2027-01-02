// Browser entry. Transport, UI, consent and cancellation belong to the caller.
export function encodeCredential(bytes) {
  return btoa(String.fromCharCode(...new Uint8Array(bytes))).replaceAll('+','-').replaceAll('/','_').replace(/=+$/,'')
}

export async function passkeyCredential(options, {register=false, name, signal}={}) {
  const challenge = Uint8Array.from(atob(options.challenge.replaceAll('-','+').replaceAll('_','/')), c=>c.charCodeAt(0))
  const base = {challenge, timeout:90000, userVerification:'required'}
  const label = name || options.rp
  const account = label + ' · ' + options.handle.slice(0,8)
  const cred = register ? await navigator.credentials.create({signal, publicKey:{
    challenge, timeout:base.timeout, rp:{id:options.rp,name:label},
    user:{id:new TextEncoder().encode(options.handle),name:account,displayName:account},
    pubKeyCredParams:[{alg:-7,type:'public-key'}],attestation:'none',
    authenticatorSelection:{residentKey:'required',requireResidentKey:true,userVerification:'required'}
  }}) : await navigator.credentials.get({signal,publicKey:{...base,rpId:options.rp}})
  if (!cred || cred.type !== 'public-key') throw Error('invalid_credential')
  const r = cred.response
  const result = {
    id:encodeCredential(cred.rawId),client:encodeCredential(r.clientDataJSON),
    data:encodeCredential(register?r.getAuthenticatorData():r.authenticatorData),
    handle:register?options.handle:new TextDecoder().decode(r.userHandle)
  }
  if (!register) result.signature=encodeCredential(r.signature)
  return result
}
