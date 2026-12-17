import { randomUUID } from 'node:crypto'
import { isDeepStrictEqual } from 'node:util'
import QRCode from 'qrcode'

// Protocol 7 names the desktop side "mac" on every platform.
export const desktop = 'mac'
export const taskId = /^task_[0-9A-Za-z]{10,40}$/
const deviceId = /^dev_[0-9A-Za-z]{10,40}$/
const uuid = /^[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}$/i

export function check(value, message = 'Unexpected Nirux Cloud response.') {
  if (!value) throw new Error(message)
}

export function endpoint(input) {
  const clean = input.trim()
  const url = new URL(clean.includes('://') ? clean : 'https://' + clean)
  check(!url.username && !url.password && (url.protocol === 'https:' ||
    (url.protocol === 'http:' && ['localhost', '127.0.0.1'].includes(url.hostname))),
  'Use HTTPS without credentials. HTTP is for localhost only.')
  return url.origin + url.pathname.replace(/\/+$/, '')
}

export function token(id, secret) {
  id = id.trim()
  secret = secret.trim()
  check(/^[!-~]+$/.test(id) && /^[!-~]+$/.test(secret), 'Enter both service token fields.')
  return { id, secret }
}

export function fitted(text, limit = 200) {
  let cut = ''
  for (const { segment } of new Intl.Segmenter().segment(text.trim())) {
    if (cut.length + segment.length > limit) break
    cut += segment
  }
  return cut
}

export function safeText(text) {
  return typeof text === 'string' && text.trim().length > 0 && [...text].length <= 8000 &&
    !/^[\s\p{Cf}\p{Default_Ignorable_Code_Point}]*[/!&#]/u.test(text.normalize('NFKC')) &&
    !/\p{Cc}/u.test(text.replace(/[\n\r\t]/g, ''))
}

export async function decode(response, image = false) {
  const chunks = []
  let size = 0
  for await (const chunk of response.body) {
    size += chunk.length
    check(size <= (image ? 1_000_000 : 16_000_000), 'Cloud response too large.')
    chunks.push(chunk)
  }
  const bytes = Buffer.concat(chunks)
  if (image) return { type: response.headers.get('content-type'), bytes }
  try { return JSON.parse(bytes.toString()) } catch { throw new Error('No Nirux Cloud API at this address.') }
}

export class TaskClient {
  constructor(server, pageSize = 0) {
    this.server = server
    this.pageSize = pageSize
    this.controller = new AbortController()
    this.id = randomUUID()
  }

  close() {
    this.controller.abort()
  }

  async journal(id, after = 0) {
    check(taskId.test(id))
    const entries = []
    for (;;) {
      const page = await this.call('tasks/' + id + '/journal?after=' + after)
      check(Array.isArray(page) && (!this.pageSize || page.length <= this.pageSize))
      if (!page.length) return entries
      for (const entry of page) {
        check(entry.taskId === id && entry.seq === ++after && entry.data && entries.length < 50000,
          'Incomplete or mismatched journal.')
        entries.push(entry)
      }
      if (page.length < this.pageSize) return entries
    }
  }

  async thread(id, caps) {
    const task = (await this.list(caps)).find(row => row.id === id && !row.readOnly)
    if (!task) throw Object.assign(new Error('This session is no longer shared.'), { code: 'not_found' })
    return { task, entries: await this.journal(id) }
  }

  async reply(id, target, key, text, allow) {
    check(typeof key === 'string' && uuid.test(key) && target, 'Select an open request.')
    const current = await this.read(id)
    check(target === current.destination, 'The destination changed. Review the thread again.')
    const { wait, permission, spaceSeq } = JSON.parse(target)
    let body
    if (permission) {
      check(typeof allow === 'boolean')
      body = { type: 'permission.answer', requestId: wait, allow }
    } else {
      check(allow === undefined && safeText(text), 'Use a plain message of up to 8,000 characters.')
      body = { type: 'message', text, ...(wait && { answers: wait }) }
    }
    const entry = await this.call('tasks/' + id + '/commands', 'POST',
      { idempotencyKey: key, taskId: id, ...(spaceSeq && { spaceSeq }), body })
    check(entry.taskId === id && (permission
      ? entry.type === 'permission.answered' && entry.data.requestId === wait && entry.data.allow === allow
      : entry.type === 'message' && entry.data.from === 'user' &&
        entry.data.text === text && entry.data.answers === (wait || undefined)))
    return entry.seq
  }
}

export class Cloud extends TaskClient {
  constructor(server, access, transport = fetch) {
    super(endpoint(server))
    this.access = access
    this.transport = transport
  }

  async call(path, method = 'GET', body, image = false) {
    const response = await this.transport(this.server + '/' + path, {
      method, redirect: 'manual', credentials: 'omit', cache: 'no-store',
      signal: AbortSignal.any([this.controller.signal, AbortSignal.timeout(15000)]),
      headers: {
        'CF-Access-Client-Id': this.access.id, 'CF-Access-Client-Secret': this.access.secret,
        Accept: image ? 'image/*' : 'application/json',
        ...(body && { 'Content-Type': 'application/json' })
      },
      body: JSON.stringify(body)
    })
    if (!response.ok) {
      const code = response.status
      await response.body?.cancel()
      const reason = code >= 300 && code < 400 ? 'Access requested a sign-in. Redirect refused.'
        : [401, 403].includes(code) ? 'Access refused the service token.'
        : code === 409 ? 'This request is no longer available.' : 'Cloud returned HTTP ' + code
      throw Object.assign(new Error(reason), { status: code })
    }
    return decode(response, image)
  }

  async protocol() {
    const spoken = await this.call('protocol').catch(error => {
      if (error.status === 404) return { version: 1 }
      throw error
    })
    check(Number.isSafeInteger(spoken.version) && spoken.version >= 1)
    return {
      version: spoken.version,
      presence: spoken.version >= 7 && spoken.agentPresence === 1,
      direct: spoken.version >= 7 && spoken.directMessagesV1 === true,
      phones: spoken.phones === true
    }
  }

  async list(caps) {
    const response = await this.call(caps.presence ? 'tasks?presence=1' : 'tasks')
    const tasks = Array.isArray(response) ? response : response.tasks
    check(Array.isArray(tasks))
    const profiles = caps.presence && Array.isArray(response.agents) ? response.agents : []
    const visible = tasks.filter(t => t && taskId.test(t.id) && typeof t.title === 'string' &&
      [desktop, 'cloud'].includes(t.owner) && (!t.role || t.role.kind === 'agent'))
    const counts = new Map()
    for (const t of tasks) counts.set(t?.id, (counts.get(t?.id) || 0) + 1)
    const rows = visible.filter(t => counts.get(t.id) === 1)
    const agents = []
    for (const profile of profiles) {
      if (!/^[a-f0-9]{64}$/.test(profile?.source) || !profile.id || !profile.space?.id ||
          typeof profile.title !== 'string') continue
      const binding = JSON.stringify([profile.source, profile.id, profile.space.id])
      const task = rows.find(t => t.id === profile.taskId)
      if (task && task.owner === task.wanted && task.agent === profile.cli &&
          task.space?.id === profile.space.id &&
          profiles.filter(p => p?.taskId === task.id).length === 1 &&
          profiles.filter(p => p?.source === profile.source && p?.id === profile.id).length === 1) {
        task.binding = binding
        task.profile = profile
      } else {
        if (task) task.ambiguous = true
        agents.push({ id: binding, title: profile.title, agent: profile.cli, space: profile.space,
          profile, status: profile.status, readOnly: true })
      }
    }
    return [...agents, ...rows]
  }

  async read(id) {
    const caps = await this.protocol()
    const { task, entries } = await this.thread(id, caps)
    return { task, entries, destination: destination(this.id, task, entries, caps) }
  }

  async append(id, item) {
    check(taskId.test(id))
    const entry = await this.call('tasks/' + id + '/journal', 'POST',
      { from: desktop, key: item.key, data: item.event })
    check(entry.taskId === id && entry.type === item.event.type &&
      isDeepStrictEqual(entry.data, item.event.data), 'Journal key mismatch.')
    return entry.seq
  }

  async offer(phones) {
    check(phones.id !== this.access.id && phones.secret !== this.access.secret,
      'Use a separate phone service token.')
    const phone = new Cloud(this.server, phones, this.transport)
    check((await this.protocol()).phones && (await phone.protocol()).phones, 'Pairing unavailable.')
    const { id, secret, expiresAt } = await this.call('devices', 'POST')
    check(deviceId.test(id) && Buffer.from(secret, 'base64url').length === 32)
    const params = new URLSearchParams({ server: this.server, device: id, secret,
      id: phones.id, key: phones.secret })
    return { id, expiresAt, qr: await QRCode.toDataURL('nirux://pair?' + params, { width: 360 }) }
  }

  async device(id, action, code) {
    check(deviceId.test(id) && (await this.protocol()).phones)
    const path = 'devices/' + id
    if (action === 'read') return this.call(path)
    if (action === 'remove') return this.call(path, 'DELETE')
    if (action === 'deny') return this.call(path + '/deny', 'POST')
    check(action === 'approve' && /^\d{6}$/.test(code))
    return this.call(path + '/approve', 'POST', { code })
  }
}

export function destination(connection, task, entries, caps) {
  if (task.readOnly || task.ambiguous || task.owner !== task.wanted || task.role?.kind === 'lead' ||
      task.status === 'stopped' || (!caps.pc && caps.version < 2)) return null
  const open = new Map()
  const closed = new Set()
  for (const { type, data } of entries) {
    if (type === 'wait.opened') open.set(data.wait, false)
    if (type === 'permission.requested') open.set(data.requestId, true)
    if (type === 'wait.closed') closed.add(data.wait)
    if (type === 'permission.answered') closed.add(data.requestId)
    if (type === 'message' && data.answers) closed.add(data.answers)
    if (type === 'stop.requested') return null
  }
  for (const wait of closed) open.delete(wait)
  const [wait, permission] = open.entries().next().value || [null, false]
  if (caps.pc && (!caps.reply || !wait || permission)) return null
  if (!wait && task.owner !== 'cloud') return null
  return JSON.stringify({ connection, id: task.id, created: task.createdAt, owner: task.owner,
    profile: task.binding, space: task.space?.id, spaceSeq: caps.spaceSeq, agent: task.agent, wait, permission })
}
