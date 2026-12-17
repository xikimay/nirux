import { $, node, call, form } from './components.mjs'

export function pcSettings(panel, state) {
  const advanced = $('#login')
  const login = $('#pcLogin')
  const cancel = $('#cancelPC')
  let timer
  let previous

  function close() {
    clearInterval(timer)
    advanced.open = false
    const pairing = state().cloud.pairing
    if (pairing) call('cancelPC', pairing.id)
  }

  advanced.ontoggle = () => {
    if (!advanced.open) $('#login form').reset()
    if (advanced.open) $('#login form input').focus()
    else if (panel.open) login.elements.address.focus()
  }
  form('#pcLogin', ({ address, pcName }) => call('pairPC', address, pcName))
  $('#reconnect').onclick = () => call('reconnectPC', state().cloud.savedId)
  cancel.onclick = () => call('cancelPC', state().cloud.pairing.id)

  function pairingView({ server, reconnect, offer }) {
    $('#pcStatus').textContent = offer ? 'Waiting for owner approval' : offer === null ?
      'Verifying your access…' : 'Sign in with your Cloudflare email PIN…'
    $('#pcIdentity').textContent = offer ? server + ' · ' + offer.account : server
    cancel.textContent = reconnect ? 'Cancel' : 'Cancel pairing'
    $('#pcOffer').hidden = !offer
    if (!offer) return
    $('#pcOffer img').src = offer.image
    $('#pcName').textContent = offer.name
    $('#pcCode').textContent = offer.matchingCode
    $('#pcPage').textContent = offer.code
    function countdown() {
      const remaining = Math.ceil((offer.expires - Date.now()) / 1000)
      $('#pcTime').textContent = 'Expires in ' + Math.max(remaining, 0) + 's'
      if (remaining <= 0) {
        clearInterval(timer)
        $('#pcOffer').hidden = true
        $('#pcStatus').textContent = 'Pairing expired.'
      }
    }
    timer = setInterval(countdown, 1000)
    countdown()
  }

  function update({ id, pc, pairing, error }) {
    if (pairing && !panel.open) return close()
    const signedIn = !!id || !!pc
    const offline = pc && !id
    $('#signIn').hidden = signedIn || !!pairing
    $('#pcPairing').hidden = !pairing
    $('#finish').hidden = !!pairing
    $('#connected').hidden = !signedIn
    $('#connectionError').hidden = !error
    $('#connectionError').textContent = error || ''
    $('#firstCloud').textContent = offline ? 'Reconnect to Cloud' : id ? 'Cloud settings' : 'Connect by QR code'
    $('#finish button').textContent = signedIn ? 'Done' : 'Work offline'
    $('#pcLogin button').textContent = error ? 'Try QR code again' : 'Connect by QR code'
    if (offline) $('#cloud').textContent = 'Cloud · Reconnect'
    $('#reconnect').hidden = !offline
    $('#refresh').hidden = !id
    $('#disconnect').textContent = pc ? 'Disconnect locally' : 'Disconnect'
    const access = $('#pcAccess')
    access.hidden = !pc
    if (!pc) access.replaceChildren()
    else {
      const rights = pc.scope?.reply ? 'Read and answer open questions' : 'Read only'
      access.replaceChildren(node('strong', pc.account), node('small', pc.id),
        node('p', pc.scope ? rights : 'Sign in again to check access. Your pairing is saved.'),
        ...(pc.scope?.spaces || []).map(space => node('small', space.name + ' · ' + space.id)),
        node('p', 'Local sharing is off. The owner can revoke this PC under PCs in the browser.'))
    }
    const phase = pairing ? pairing.id + (pairing.offer?.code || '') : id || pc?.id || ''
    if (previous === phase) return
    previous = phase
    clearInterval(timer)
    $('#pcOffer img').removeAttribute('src')
    for (const id of ['pcPage', 'pcCode', 'pcIdentity', 'pcName']) $('#' + id).textContent = ''
    if (pairing) pairingView(pairing)
    if (panel.open) {
      const focus = pairing ? cancel : offline ? $('#reconnect') : id ? $('#finish button') : login.elements.address
      focus.focus()
    }
  }

  function disconnect() {
    const { pc, alias, server, id, savedId } = state().cloud
    if (confirm(`Forget “${alias}” (${pc.id}) on this PC? Reconnecting will require new approval. To revoke access, use PCs on ${server}.`))
      return call('disconnect', id || savedId)
  }
  return { update, close, disconnect }
}
