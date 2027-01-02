
// Appended only in the disposable legacy test. Use the real managedAccess store
// for account creation and registration. Login and session reads use native auth.
{
  const host = globalThis.vhttpdHost
  function old(op) {
    return ({token,...input}={}) => JSON.parse(host.managedAccess(
      op,token?'Bearer '+token:'',JSON.stringify(input)))
  }
  host.auth.identity.create = old('identity_create')
  host.auth.passkey.beginRegistration = old('passkey_enroll')
  host.auth.passkey.finishRegistration = old('passkey_register')
}
