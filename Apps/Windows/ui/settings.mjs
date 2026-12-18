import { $, node, button, call, form, notice } from './components.mjs'
import { pcSettings } from './pc-settings.mjs'

export function settings(state) {
  const panel = $('#settings')
  const pc = pcSettings(panel, state)
  let pending
  let timer
  function reset() {
    pending = null
    clearTimeout(timer)
    $('#offer').replaceChildren()
    $('#pair').hidden = false
  }
  async function devices() {
    const { cloud } = state()
    if (!cloud.caps?.phones) return
    const list = await call('devices', cloud.id)
    if (!panel.open || cloud.id !== state().cloud.id) return
    const paired = list.filter(d => d.state === 'approved')
    const rows = paired.map(d => {
      const row = node('div', undefined, 'device')
      const duplicate = paired.some(other => other.id !== d.id && other.name === d.name)
      const label = d.name && duplicate ? `${d.name} · ${d.id}` : d.name || d.id
      const revoke = button('Revoke', async () => {
        if (!confirm(`Revoke “${label}” on ${cloud.server}? Access ends across all spaces on this server.`)) return
        await call('device', cloud.id, d.id, 'remove')
        await devices()
      })
      revoke.setAttribute('aria-label', 'Revoke ' + label)
      row.append(node('span', label), revoke)
      return row
    })
    $('#devices').replaceChildren(...rows)
  }
  function update() {
    const { cloud } = state()
    $('#cloud').className = cloud.error ? 'offline' : cloud.id ? 'online' : ''
    $('#cloud').textContent = cloud.error ? 'Cloud · Offline' : cloud.id ? 'Cloud · ' + cloud.rows.length : 'Nirux Cloud'
    pc.update(cloud)
    const count = cloud.rows?.length
    const sessions = count === 1 ? '1 session' : count + ' sessions'
    $('#account').textContent = [cloud.alias, cloud.server, cloud.id ? sessions : 'Offline'].join(' · ')
    $('#phones').hidden = !cloud.caps?.phones
    $('#phoneTip').textContent = cloud.phonesSaved ? 'Leave blank to reuse the saved phone token.' :
      'Use a separate service token for phones.'
  }
  $('#cloud').onclick = $('#firstCloud').onclick = () => {
    panel.showModal()
    update()
    devices()
  }
  form('#login form', async ({ address, id, secret }) => {
    $('#login form').reset()
    await call('connect', address, id, secret)
    await devices()
  })
  $('#refresh').onclick = async () => { await call('refresh'); await devices() }
  $('#disconnect').onclick = async () => {
    if (state().cloud.pc) return pc.disconnect()
    if (!confirm(`Disconnect from ${state().cloud.server}? Deletes both tokens on this PC and stops sharing. Paired phones keep access until revoked.`)) return
    const id = state().cloud.id
    await cancel()
    await call('disconnect', id)
  }
  async function cancel() {
    const offer = pending
    reset()
    if (offer) await call('device', offer.connection, offer.id, 'remove')
  }
  panel.onclose = () => {
    pc.close()
    $('#login form').reset()
    $('#pair').reset()
    cancel()
  }

  async function poll(offer) {
    if (pending !== offer) return
    if (Date.parse(offer.expiresAt) <= Date.now()) {
      reset()
      notice('Pairing expired.')
      return
    }
    try {
      const device = await call('device', offer.connection, offer.id, 'read')
      if (pending !== offer) return
      if (device.state === 'claimed') {
        const decide = async action => {
          if (offer !== pending) return
          await call('device', offer.connection, offer.id, action, device.code)
          reset()
          await devices()
        }
        $('#offer').replaceChildren(node('p', `Check the code on ${device.name || 'your iPhone'}. Allow only if it matches.`),
          node('strong', device.code), button('Deny', () => decide('deny')),
          button('Allow', () => decide('approve'), 'primary'))
        return
      }
      if (device.state !== 'offered') {
        reset()
        await devices()
        return
      }
    } catch { if (pending === offer) notice('Pairing interrupted. Reconnecting…') }
    if (pending === offer) timer = setTimeout(() => poll(offer), 1500)
  }

  form('#pair', async ({ id, secret }) => {
    const connection = state().cloud.id
    $('#pair').reset()
    const result = await call('offer', connection, id, secret)
    if (!panel.open || state().cloud.id !== connection) {
      await call('device', connection, result.id, 'remove')
      return
    }
    const qr = node('img')
    qr.src = result.qr
    qr.alt = 'Pairing QR code'
    $('#pair').hidden = true
    $('#offer').replaceChildren(node('p', 'Scan this single-use code only in Nirux on your iPhone.'), qr, button('Cancel pairing', cancel))
    qr.scrollIntoView()
    pending = { id: result.id, expiresAt: result.expiresAt, connection }
    poll(pending)
  })

  const space = $('#space form')
  form('#space form', async ({ share, profiles }) => {
    await call('share', space.dataset.connection, space.dataset.space, !!share, !!profiles)
    $('#space').close()
    await call('refresh')
  })
  function share(s) {
    const cloud = state().cloud
    if (!cloud.id) return $('#cloud').click()
    space.dataset.connection = cloud.id
    space.dataset.space = s.id
    $('#shareName').textContent = s.name + ' · ' + cloud.server
    const current = cloud.sharing[s.id]
    space.elements.share.checked = !!current
    space.elements.profiles.checked = !!current?.profiles
    space.elements.profiles.disabled = !cloud.caps?.presence
    $('#space').showModal()
  }
  return { update, share }
}
