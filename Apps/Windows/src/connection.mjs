import { randomBytes } from 'node:crypto'
import { existsSync, readFileSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { atomic } from './workspace.mjs'
import { Cloud, check, endpoint, token } from './cloud.mjs'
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
  constructor(store, dir, workspace, terminals, changed, transport) {
    Object.assign(this, { store, dir, workspace, terminals, changed, transport })
    this.current = null
    this.error = ''
  }

  require(id) {
    const current = this.current
    check(current && current.client.id === id, 'Connection changed. Open the session again.')
    return current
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
      if (record) this.install(record)
    } catch {
      this.error = 'Could not open the saved connection. Check your Windows account or reconnect.'
    }
  }

  async connect(address, id, secret) {
    check(!this.current && !this.connecting, 'Disconnect before changing server.')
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
    const { record, sharing, caps } = this.require(id)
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
    const { record, client } = this.require(id)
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
    if (!active) return { error: this.error }
    const { client, caps, rows, record, alias, sharing } = active
    const own = record.sharing.lines.filter(line => sharing.current(line) && sharing.confirmed.has(line.key))
    return { id: client.id, server: client.server, alias, caps, error: this.error,
      phonesSaved: !!record.phones, sharing: record.sharing.spaces,
      rows: rows.map(row => ({ ...row, here: own.some(line => line.id === row.id) })) }
  }
}

