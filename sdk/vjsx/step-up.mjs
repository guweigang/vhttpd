// Server-only. Session timestamps come from managedAccess, never from the browser.
export function stepUp(access, token) {
  const devices = () => access('identity_devices', token)
  function requireRecent() {
    const device = token && devices().find(d => d.current === 'true')
    if (!device || device.fresh !== 'true') throw Error('reauth_required')
    return Number(device.verified_until)
  }
  function verify(op, input) {
    if (!token || !['identity_verify','passkey_verify_begin','passkey_verify_finish'].includes(op))
      throw Error('reauth_required')
    return access(op, token, input)
  }
  return {devices, requireRecent, verify}
}
