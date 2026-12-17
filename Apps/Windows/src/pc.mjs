import { createHash, createPrivateKey, generateKeyPairSync, randomUUID, sign } from 'node:crypto'
import { setTimeout as delay } from 'node:timers/promises'
import QRCode from 'qrcode'
import { TaskClient, check, decode, destination, taskId } from './cloud.mjs'

const deviceId = /^dev_[0-9A-Za-z]{10,40}$/
const random32 = /^[\w-]{42}[AEIMQUYcgkosw048]$/
const pcName = value => typeof value === 'string' && value.trim() && !/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u.test(value)
const expired = 'Pairing expired. Request a new code.'
const signIn = 'Sign in to Cloudflare Access again to reconnect.'

export function pcOrigin(input) {
  const clean = input.trim()
  const url = URL.parse(clean.includes('://') ? clean : 'https://' + clean)
  check(url?.protocol === 'https:' && !url.username && !url.password && url.pathname === '/' &&
    !/[\\?#@\s]/.test(clean) && !clean.replace(/^https:\/\//i, '').replace(/\/$/, '').includes('/'),
  'Enter the HTTPS server address without a path, credentials or query.')
  return url.origin
}

function deadline(value, seconds) {
  const time = Date.parse(value)
  const now = Date.now()
  check(typeof value === 'string' && /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z$/.test(value) && time > now && time <= now + seconds * 1000 + 5000,
    'Invalid or expired response. Check the clock on this PC.')
  return time
}

function identity({ origin, tenantId, account, version, capabilities }, server) {
  check(origin === server && version === 1 && /^ten_[0-9A-Za-z]{10,40}$/.test(tenantId) &&
    typeof account === 'string' && /^[!-~]+@[!-~]+$/.test(account) &&
    Array.isArray(capabilities) && capabilities.includes('read'), 'This server does not support PC pairing.')
  return { origin, tenantId, account }
}

function sameIdentity(expected, actual) {
  check(expected.origin === actual.origin && expected.tenantId === actual.tenantId &&
    expected.account === actual.account, 'The Cloud account or server changed. Sign in with the original account.')
}

function grant({ spaces, rights }, capabilities) {
  check(Array.isArray(rights) && rights[0] === 'read' &&
    (rights.length === 1 || (rights.length === 2 && rights[1] === 'reply' && capabilities.includes('reply'))))
  check(Array.isArray(spaces) && spaces.length > 0 && spaces.length <= 100 &&
    new Set(spaces.map(s => s.id)).size === spaces.length)
  return { reply: rights.includes('reply'), spaces: spaces.map(({ id, name }) => {
    check(typeof id === 'string' && id.length > 0 && id.length <= 100 &&
      typeof name === 'string' && name.length > 0 && name.length <= 200)
    return { id, name }
  }) }
}

export function matchingCode(point) {
  const hash = createHash('sha256').update(point).digest()
  return String(hash.readUInt32BE() % 1000000).padStart(6, '0')
}

export function signedText({ origin, tenantId, account, id }, challenge) {
  return ['nirux pc token v1', origin, tenantId, account, id, challenge].join('\n')
}

export class PC extends TaskClient {
  constructor(server, access) {
    super(pcOrigin(server), 500)
    this.access = access
    this.rows = []
    this.spaceSeq = new Map()
  }

  async request(path, body, bearer, signal = this.controller.signal) {
    signal.throwIfAborted()
    const url = this.server + '/pc/' + path
    const response = await this.access.fetch(url, {
      method: body ? 'POST' : 'GET', redirect: 'manual', cache: 'no-store',
      signal: AbortSignal.any([signal, AbortSignal.timeout(15000)]),
      headers: { Accept: 'application/json', ...(body && { 'Content-Type': 'application/json' }),
        ...(bearer && { Authorization: 'Bearer ' + bearer }) },
      body: JSON.stringify(body)
    }).catch(() => { throw offline() })
    const json = response.headers.get('content-type')?.split(';')[0].trim() === 'application/json'
    if (response.redirected || (response.url && response.url !== url) || !json ||
        (response.status >= 300 && response.status < 400)) {
      await response.body?.cancel()
      throw pcFailure({ error: 'access_denied' }, 403)
    }
    if (response.status >= 500 || response.status === 429) {
      await response.body?.cancel()
      throw offline()
    }
    const result = await decode(response).catch(error => {
      if (error instanceof TypeError || signal.aborted || error.name === 'TimeoutError') throw offline()
      throw error
    })
    signal.throwIfAborted()
    if (!response.ok) throw pcFailure(result, response.status)
    check(response.status === (['pair', 'challenge', 'token'].includes(path) ? 201 : 200))
    return result
  }

  async start(expected) {
    const team = await this.access.signIn(this.controller.signal, expected)
    check(team && (!expected || expected === team), 'The Cloudflare Access team changed.')
    const result = await this.request('start')
    this.capabilities = result.capabilities
    return { ...identity(result, this.server), team }
  }

  async pair(name, show) {
    check(pcName(name) && name.length <= 100, 'Enter a PC name.')
    const pinned = await this.start()
    const keys = generateKeyPairSync('ec', { namedCurve: 'P-256' })
    const { x, y } = keys.publicKey.export({ format: 'jwk' })
    const point = Buffer.concat([Buffer.of(4), Buffer.from(x, 'base64url'), Buffer.from(y, 'base64url')])
    const offer = await this.request('pair', { name, publicKey: point.toString('base64url') })
    sameIdentity(pinned, identity(offer, this.server))
    const { id, poll, code, qr } = offer
    check(typeof id === 'string' && deviceId.test(id) && typeof poll === 'string' && random32.test(poll) && offer.name === name &&
      offer.matchingCode === matchingCode(point) && typeof code === 'string' && /^[A-F0-9]{10}$/.test(code) &&
      qr === this.server + '/#pc=' + code, 'Pairing details do not match this PC.')
    const expires = deadline(offer.expiresAt, 120)
    this.pending = { id, poll }
    const image = await QRCode.toDataURL(qr, { width: 432 })
    const { signal } = this.controller
    signal.throwIfAborted()
    show({ name, account: pinned.account, code, matchingCode: offer.matchingCode, expires, image })
    for (;;) {
      await delay(Math.min(2000, expires - Date.now()), undefined, { signal })
      check(Date.now() < expires, expired)
      const status = await this.request('status', this.pending)
      check(Date.now() < expires, expired)
      if (status.state === 'pending') continue
      this.pending = null
      if (status.state === 'expired') throw new Error(expired)
      if (status.state === 'denied') throw new Error('The owner declined this request.')
      if (status.state === 'cancelled') throw new Error('Pairing cancelled.')
      if (status.state === 'revoked') throw new Error('The owner revoked this PC.')
      check(status.state === 'approved')
      const approved = grant(status, this.capabilities)
      const record = { ...pinned, id, name, privateKey: keys.privateKey.export({ format: 'pem', type: 'pkcs8' }) }
      return { record, approved }
    }
  }

  async authorize(record, approved) {
    if (!approved) {
      if (this.token) {
        const current = await this.request('start')
        sameIdentity(record, identity(current, this.server))
        this.capabilities = current.capabilities
      } else sameIdentity(record, await this.start(record.team))
    }
    const { id } = record
    check(deviceId.test(id))
    const proof = await this.request('challenge', { id })
    const { challenge } = proof
    check(typeof challenge === 'string' && random32.test(challenge))
    const expires = deadline(proof.expiresAt, 60)
    const key = createPrivateKey(record.privateKey)
    const signature = sign('sha256', Buffer.from(signedText(record, challenge)), key).toString('base64url')
    const result = await this.request('token', { id, challenge, signature })
    check(Date.now() < expires && typeof result.token === 'string' && random32.test(result.token))
    const scope = grant(result, this.capabilities)
    if (approved) check(scope.reply === approved.reply && scope.spaces.length === approved.spaces.length &&
      scope.spaces.every(s => approved.spaces.some(a => a.id === s.id && a.name === s.name)), 'The approved access changed.')
    this.expires = deadline(result.expiresAt, 3600)
    this.token = result.token
    this.record = record
    this.scope = scope
  }

  async call(path, method = 'GET', body) {
    check(this.token && Date.now() < this.expires, 'PC session expired. Reconnect to continue.')
    if (method === 'POST') check(Number.isSafeInteger(body.spaceSeq) && body.spaceSeq > 0 &&
      this.scope.reply && body.body.type === 'message' &&
      typeof body.body.answers === 'string' && body.body.answers.length <= 1024)
    const token = this.token
    const result = await this.request(path, body, token)
    check(token === this.token && Date.now() < this.expires, 'PC session expired. Reconnect to continue.')
    return result
  }

  async refresh() {
    const previous = this.rows
    const rows = await this.list()
    // A concurrent journal 404 may have withdrawn a task while this list was in flight.
    if (previous !== this.rows) return
    this.rows = rows
    const bindings = new Set(rows.map(row => row.binding))
    for (const binding of this.spaceSeq.keys()) if (!bindings.has(binding)) this.spaceSeq.delete(binding)
  }

  async list() {
    const previous = new Map(this.rows.map(row => [row.id, row]))
    const rows = await this.call('tasks')
    check(Array.isArray(rows) && new Set(rows.map(t => t.id)).size === rows.length)
    return rows.map(({ id, tenantId, title, createdAt, agent, owner, wanted, role, space, status }) => {
      check(typeof id === 'string' && taskId.test(id) && tenantId === this.record.tenantId && typeof title === 'string' &&
        Number.isFinite(Date.parse(createdAt)) && ['idle', 'working', 'needs-you', 'stopped'].includes(status) &&
        ['mac', 'cloud'].includes(owner) && ['mac', 'cloud'].includes(wanted) &&
        (!role || role.kind === 'agent') && this.scope.spaces.some(s => s.id === space?.id),
      'The task list does not match the authorized spaces.')
      const prior = previous.get(id)
      const same = prior && prior.space.id === space.id && prior.space.name === space.name && prior.space.order === space.order &&
        prior.createdAt === createdAt && prior.agent === agent && prior.title === title &&
        prior.owner === owner && prior.wanted === wanted
      return { id, title, createdAt, agent, owner, wanted, role, space: { id: space.id, name: space.name, order: space.order },
        status, binding: same ? prior.binding : randomUUID() }
    })
  }

  async read(id) {
    const selected = this.rows.find(row => row.id === id)
    check(selected, 'This task is not available on this PC.')
    const { task, entries } = await this.thread(id)
    check(this.rows.some(row => row.binding === selected.binding), 'The selection changed.')
    const last = entries.findLast(entry => entry.type === 'task.space')
    const space = last?.data.space
    const pinned = this.spaceSeq.get(selected.binding)
    if (selected.binding !== task.binding || space?.id !== task.space.id ||
        space.name !== task.space.name || space.order !== task.space.order || (pinned && pinned !== last.seq))
      throw Object.assign(new Error('The task moved. Select it again.'), { code: 'not_found' })
    this.spaceSeq.set(selected.binding, last.seq)
    const caps = { pc: true, reply: this.scope.reply, spaceSeq: last.seq }
    const target = destination(this.id, task, entries, caps)
    const visible = entries.filter(e => ['message', 'wait.closed', 'steps'].includes(e.type))
    for (const entry of visible) {
      if (entry.type !== 'message') continue
      const { from, text, answers } = entry.data
      entry.data = { from, text, answers }
    }
    return { task, entries: visible, destination: target }
  }

  close() {
    super.close()
    this.token = null
    if (this.pending) {
      this.request('cancel', this.pending, null, AbortSignal.timeout(5000))
        .catch(() => {}).finally(() => this.access.close())
      this.pending = null
    } else this.access.close()
  }
}

function offline() {
  return Object.assign(new Error('Cannot reach Nirux Cloud. Check the connection and retry.'), { code: 'offline' })
}

function pcFailure(result, status) {
  const messages = {
    revoked: 'The owner revoked this PC. Pair again to request access.',
    session_expired: 'PC session expired. Reconnect to continue.',
    unavailable: 'This pairing code expired or was already used.',
    challenge_expired: 'The sign-in challenge expired. Retry to get a new one.',
    access_denied: signIn,
    not_found: 'This task is no longer available.',
    not_allowed: 'This PC cannot reply to this question.',
    conflict: 'The question or space changed. Select the session again.'
  }
  const code = result?.error
  const known = typeof code === 'string' && Object.hasOwn(messages, code) &&
    status === (code === 'session_expired' ? 401 : code === 'not_found' ? 404 :
      ['access_denied', 'not_allowed', 'revoked'].includes(code) ? 403 : 409)
  return Object.assign(new Error(known ? messages[code] : 'Cloud returned HTTP ' + status), { code: known ? code : null })
}
