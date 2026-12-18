import { randomBytes, randomUUID } from 'node:crypto'
import { existsSync, readFileSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { atomic } from './workspace.mjs'
import { Cloud, check, endpoint, token } from './cloud.mjs'
import { PC, pcOrigin } from './pc.mjs'
import { Sharing, newSharing } from './sharing.mjs'

export function vault(file, storage) {
  function available() {
    check(storage.isEncryptionAvailable() && storage.getSelectedStorageBackend?.() !== 'basic_text',
      'The system credential store is unavailable.')
  }
  return {
    load() {
      if (!existsSync(file)) return
      available()
      return JSON.parse(storage.decryptString(readFileSync(file)))
    },
    save(record) {
      available()
      atomic(file, storage.encryptString(JSON.stringify(record)))
    },
    clear() { rmSync(file, { force: true }) }
  }
}

export class Connection {
  constructor(store, dir, workspace, terminals, changed, transport, accessFor) {
    Object.assign(this, { store, dir, workspace, terminals, changed, transport, accessFor })
    this.saved = null
    this.pending = null
    this.current = null
    this.error = ''
  }

  require(id) {
    const current = this.current
    check(current && current.client.id === id, 'Connection changed. Open the session again.')
    return current
  }

  desktop(id) {
    const active = this.require(id)
    check(active.sharing, 'PC pairing cannot share spaces or manage devices.')
    return active
  }

  async connectPC(address, name, savedId) {
    check(!this.current && !this.connecting && !this.pending && this.saved?.id === savedId,
      'Connection changed. Open Nirux Cloud again.')
    const server = pcOrigin(this.saved ? this.saved.record.origin : address)
    const client = new PC(server, this.accessFor(server))
    const pending = this.pending = { client, reconnect: !!this.saved }
    const show = offer => {
      if (this.pending !== pending) return
      pending.offer = offer
      this.changed()
    }
    this.error = ''
    this.changed()
    try {
      if (this.saved) await client.authorize(this.saved.record)
      else {
        const { record, approved } = await client.pair(name.trim(), show)
        if (this.pending !== pending) return
        this.store.save({ pc: record })
        this.saved = { id: randomUUID(), record }
        show(null)
        await client.authorize(record, approved)
      }
      await client.refresh()
      if (this.pending === pending) this.current = { client }
    } catch (error) {
      if (this.pending !== pending) return
      client.close()
      const retryable = ['offline', 'session_expired', 'challenge_expired', 'access_denied'].includes(error.code)
      if (!pending.reconnect && this.saved && !retryable) this.forgetPC()
      this.pcError(error)
    } finally {
      if (this.pending === pending) {
        this.pending = null
        this.changed()
      }
    }
  }

  cancelPC(id) {
    if (!this.pending || this.pending.client.id !== id) return
    this.pending.client.close()
    if (!this.pending.reconnect && this.saved) this.forgetPC()
    this.pending = null
    this.error = 'Connection cancelled.'
    this.changed()
  }

  forgetPC() {
    this.store.clear()
    this.saved = null
  }

  pcError(error) {
    this.error = error.message
    if (this.saved && error.code === 'revoked') this.forgetPC()
  }

  suspend(active, error) {
    if (active !== this.current) return
    active.client.close()
    this.current = null
    this.pcError(error)
    this.changed()
  }

  async task(id, action, task, ...args) {
    check(action === 'read' || action === 'reply')
    const active = this.require(id)
    if (!this.saved) return active.client[action](task, ...args)
    const { client } = active
    const selected = client.rows.find(row => row.id === task)
    check(selected, 'This task is not available on this PC.')
    try {
      const result = await client[action](task, ...args)
      this.require(id)
      check(client.rows.some(row => row.binding === selected.binding), 'This task is no longer shared.')
      return result
    } catch (error) {
      if (active !== this.current) throw error
      if (error.code === 'not_found' || error.code === 'conflict') {
        client.rows = client.rows.filter(row => row.binding !== selected.binding)
        this.changed()
      } else if (['revoked', 'access_denied', 'not_allowed'].includes(error.code)) this.suspend(active, error)
      else if (error.code === 'session_expired') {
        client.expires = 0
        client.rows = []
        this.changed()
      }
      throw error
    }
  }

  install(record, caps, rows = []) {
    const client = new Cloud(record.server, record.access, this.transport)
    const aliases = this.workspace.data.aliases
    aliases[client.server] ??= 'PC · ' + randomBytes(3).toString('hex').toUpperCase()
    this.workspace.save()
    const alias = aliases[client.server]
    const persist = () => {
      if (client === this.current?.client) this.store.save(record)
    }
    const sharing = new Sharing(client, record.sharing, alias, this.workspace, this.terminals,
      persist, join(this.dir, 'attachments'))
    this.current = { client, record, sharing, alias, caps, rows }
    this.error = ''
    this.changed()
  }

  restore() {
    try {
      const record = this.store.load()
      if (record?.pc) this.saved = { id: randomUUID(), record: record.pc }
      else if (record) this.install(record)
    } catch {
      this.error = 'Could not open the saved connection. Check your Windows account or reconnect.'
    }
  }

  async connect(address, id, secret) {
    check(!this.current && !this.saved && !this.pending && !this.connecting, 'Disconnect before changing server.')
    this.connecting = true
    try {
      const server = endpoint(address)
      const access = token(id, secret)
      const client = new Cloud(server, access, this.transport)
      const caps = await client.protocol()
      const rows = await client.list(caps)
      const record = { server, access, sharing: newSharing() }
      this.store.save(record)
      this.install(record, caps, rows)
    } finally {
      this.connecting = false
    }
  }

  async disconnect(id) {
    if (this.saved) {
      check(id === (this.current?.client.id ?? this.saved.id) && !this.pending, 'Connection changed.')
      this.forgetPC()
      this.current?.client.close()
      this.current = null
      this.error = ''
      this.changed()
      return
    }
    const active = this.require(id)
    active.record.sharing.spaces = {}
    active.sharing.reconcile()
    this.store.clear()
    this.current = null
    active.client.close()
    this.error = ''
    this.changed()
    // Best effort only. Forget credentials immediately, even when the network is down.
    if (!active.caps) return
    const client = new Cloud(active.record.server, active.record.access, this.transport)
    const cleanup = new Sharing(client, structuredClone(active.record.sharing), active.alias,
      this.workspace, this.terminals, () => {}, this.dir)
    try {
      await cleanup.sync(active.caps)
    } catch {
      throw new Error('Disconnected locally. The server may show the last published status.')
    } finally {
      client.close()
    }
  }

  share(id, spaceId, enabled, profiles) {
    const { record, sharing, caps } = this.desktop(id)
    this.workspace.space(spaceId)
    if (enabled === true) {
      check(caps?.version >= 3, 'Sharing needs a server that supports spaces.')
      record.sharing.spaces[spaceId] = { profiles: caps.presence && profiles === true }
    } else delete record.sharing.spaces[spaceId]
    sharing.reconcile()
    this.changed()
  }

  refresh() {
    const active = this.current
    if (!active) return
    if (active.running) return active.running
    active.running = this.sync(active).finally(() => {
      delete active.running
      if (active === this.current) this.changed()
    })
    return active.running
  }

  async sync(active) {
    if (this.saved) {
      const { client } = active
      try {
        if (client.expires <= Date.now()) await client.authorize(client.record)
        await client.refresh()
        if (active === this.current) this.error = ''
      } catch (error) {
        if (active !== this.current) return
        if (error.code !== 'session_expired') return this.suspend(active, error)
        client.rows = []
        client.expires = 0
        this.error = 'Refreshing PC access…'
      }
      return
    }
    try {
      active.caps = await active.client.protocol()
      await active.sharing.sync(active.caps)
      active.rows = await active.client.list(active.caps)
      if (this.current === active) this.error = ''
    } catch (error) {
      if (this.current !== active) return
      active.rows = []
      this.error = error.status ? error.message : 'Refresh failed. Check the connection and retry.'
    }
  }

  async offer(id, phoneId, secret) {
    const { record, client } = this.desktop(id)
    const phones = phoneId || secret ? token(phoneId, secret) : record.phones
    check(phones, 'Enter the separate phone service token.')
    const offer = await client.offer(phones)
    this.require(id)
    record.phones = phones
    this.store.save(record)
    return offer
  }

  snapshot() {
    const active = this.current
    if (this.pending) {
      const { client, offer, reconnect } = this.pending
      return { pairing: { id: client.id, server: client.server, offer, reconnect } }
    }
    if (this.saved) {
      const { name, account, origin, id } = this.saved.record
      return { id: active?.client.id, savedId: this.saved.id, server: origin, alias: name,
        pc: { id, account, scope: active?.client.scope }, error: this.error, rows: active?.client.rows || [] }
    }
    if (!active) return { error: this.error }
    const { client, caps, rows, record, alias, sharing } = active
    const own = record.sharing.lines.filter(line => sharing.current(line) && sharing.confirmed.has(line.key))
    return { id: client.id, server: client.server, alias, caps, error: this.error,
      phonesSaved: !!record.phones, sharing: record.sharing.spaces,
      rows: rows.map(row => ({ ...row, here: own.some(line => line.id === row.id) })) }
  }
}
