import { test } from 'node:test'
import assert from 'node:assert/strict'
import { randomBytes, randomUUID } from 'node:crypto'
import jsQR from 'jsqr'
import { PNG } from 'pngjs'
import { loginRequest, loginTeam } from '../src/access-policy.mjs'
import { Connection } from '../src/connection.mjs'
import { matchingCode, pcOrigin } from '../src/pc.mjs'

const origin = 'https://pc.invalid'
const team = 'https://test.cloudflareaccess.com'
const login = team + '/cdn-cgi/access/login/pc.invalid'
const identity = { origin, version: 1, tenantId: 'ten_1234567890', account: 'owner@example.test',
  capabilities: ['read', 'reply'] }
const space = { id: 'atlas', name: 'Atlas', order: 0 }
const scope = { rights: ['read'], spaces: [space] }
const task = { id: 'task_1234567890', tenantId: identity.tenantId, space, title: 'Routes', status: 'needs-you',
  owner: 'cloud', wanted: 'cloud', agent: 'codex', createdAt: new Date().toISOString() }
function journalPage(...events) {
  return Response.json([{ type: 'task.created', data: { task } }, { type: 'task.space', data: { space } }, ...events]
    .map((event, i) => ({ ...event, taskId: task.id, seq: i + 1 })))
}

const fresh = seconds => new Date(Date.now() + seconds * 1000).toISOString()
const random = () => randomBytes(32).toString('base64url')
const approved = { state: 'approved', ...scope }

test('PC origin and first Access redirect pin the exact host and path', () => {
  assert.equal(pcOrigin(' pc.invalid/ '), origin)
  for (const address of ['http://localhost', 'https://x@pc.invalid', origin + '/api', origin + '/a/..',
    origin + '/?token=a', origin + '#pc=CODE', 'javascript:example()', 'https://pc.invalid\\x'])
    assert.throws(() => pcOrigin(address))
  assert.equal(loginTeam(origin, login + '?redirect_url=x'), team)
  const loopback = 'https://127.0.0.1:9443'
  assert.equal(loginTeam(loopback, loopback + '/cdn-cgi/access/login/pc'), undefined)
  for (const url of [login + '/x', login + '.test', login + '#fragment', team, login.replace('test.', 'a.b.'),
    login.replace('https:', 'http:'), login.replace('test.', 'a@test.'), login.replace('com/', 'com:8080/'),
    login.replace('/login/', '/path/../login/'), login.replace('com/', 'com.example/'), login.replace('pc.', '%70c.')])
    assert.equal(loginTeam(origin, url), undefined)
  for (const url of [origin, origin + '/pcs/approve', origin + '/pc/tasks', 'file:///etc/hosts',
    login.replace('test.', 'other.'), team + '/other', team + '/cdn-cgi/access/%2e%2e/admin'])
    assert.equal(loginRequest(origin, team, url, 'GET', 'mainFrame'), false)
  assert.equal(loginRequest(origin, undefined, login, 'GET', 'mainFrame'), false)
  assert.ok(loginRequest(origin, team, origin + '/pc/start', 'GET', 'mainFrame'))
  assert.ok(loginRequest(origin, team, login, 'GET', 'mainFrame'))
})

function fixture(overrides = {}) {
  const calls = []
  const saved = {}
  const store = { load: () => saved.value, save: value => { saved.value = structuredClone(value) },
    clear: () => { delete saved.value } }
  const access = {
    signIn: async () => team, close() {},
    async fetch(url, init) {
      assert.ok(url.startsWith(origin + '/pc/'))
      assert.equal(init.redirect, 'manual')
      assert.equal(init.cache, 'no-store')
      assert.equal(init.headers['CF-Access-Client-Id'], undefined)
      const path = url.slice(origin.length + 4)
      const body = init.body && JSON.parse(init.body)
      calls.push({ path, body })
      const route = overrides[path]
      if (route instanceof Function) return route(body, init)
      const defaults = {
        start: identity, status: approved, cancel: { state: 'cancelled' },
        challenge: { challenge: random(), expiresAt: fresh(60) },
        token: { token: random(), expiresAt: fresh(3600), ...scope }, tasks: [task]
      }
      if (path === 'pair') {
        defaults.pair = { ...identity, name: body.name, id: 'dev_1234567890', poll: random(),
          code: 'A0B1C2D3E4', matchingCode: matchingCode(Buffer.from(body.publicKey, 'base64url')),
          qr: origin + '/#pc=A0B1C2D3E4', expiresAt: fresh(120) }
      }
      return Response.json({ ...defaults[path], ...route }, {
        status: ['pair', 'challenge', 'token'].includes(path) ? 201 : 200
      })
    }
  }
  overrides.tasks ??= () => Response.json([task])
  const open = () => new Connection(store, '', null, null, () => {}, undefined, () => access)
  const connection = open()
  const run = () => connection.connectPC(origin, 'Studio')
  return { connection, open, run, calls, saved, access, overrides }
}

test('mismatched and expired offers, stale approval and incomplete grants never install a connection', async () => {
  const cases = [
    { start: { capabilities: undefined } }, { pair: { origin: 'https://other.invalid' } },
    { pair: { name: 'Other' } }, { pair: { account: 'other@example.test' } },
    { pair: { tenantId: 'ten_0987654321' } }, { pair: { matchingCode: 'wrong' } },
    { pair: { qr: origin + '/#pc=FFFFFFFFFF' } }, { pair: { expiresAt: fresh(-10) } },
    { pair: { expiresAt: fresh(900) } }, { status: { state: 'expired' } },
    { status: { state: 'denied' } }, { status: { state: 'revoked' } }, { status: { state: 'cancelled' } },
    { status: { rights: undefined } }, { status: { spaces: [] } }, { token: { rights: ['read', 'reply'] } },
    { token: { spaces: [{ ...space, id: 'other' }] } }, { token: { rights: undefined } },
    { token: { expiresAt: fresh(-10) } }, { challenge: { expiresAt: fresh(-10) } },
    { status: () => Response.json({ error: 'unavailable' }, { status: 409 }) },
    { start: () => Response.redirect('https://elsewhere.invalid/') },
    { start: () => new Response('<html>Sign in</html>') },
    { tasks: () => Response.json([{ ...task, tenantId: 'ten_wrong123456' }]) },
    { tasks: () => Response.json([{ ...task, role: { kind: 'lead' } }]) },
    { tasks: () => Response.json([{ ...task, space: { id: 'other' } }]) }
  ]
  await Promise.all(cases.map(async entry => {
    const { run, connection, saved } = fixture(entry)
    await run()
    assert.ok(connection.error)
    assert.equal(connection.current, null)
    assert.equal(saved.value, undefined)
  }))
})

test('QR is a short code only, cancellation retires the exact attempt even during approval', async () => {
  const approval = Promise.withResolvers()
  const polling = Promise.withResolvers()
  const { connection, calls, run, saved, overrides } = fixture({ status: () => {
    polling.resolve()
    return approval.promise
  } })
  const pending = run()
  await polling.promise
  const { id, offer } = connection.snapshot().pairing
  const png = PNG.sync.read(Buffer.from(offer.image.split(',')[1], 'base64'))
  const code = jsQR(new Uint8ClampedArray(png.data), png.width, png.height).data
  assert.equal(code, origin + '/#pc=' + offer.code)
  assert.ok(!JSON.stringify(offer).includes('poll'))
  await assert.rejects(connection.connect(origin, 'desktop-id', 'desktop-secret'))
  connection.cancelPC(id)
  assert.deepEqual(calls.find(c => c.path === 'cancel').body, calls.find(c => c.path === 'status').body)
  overrides.status = { state: 'denied' }
  const retry = run()
  connection.cancelPC(id)
  approval.resolve(Response.json(approved))
  await Promise.all([pending, retry])
  assert.match(connection.error, /declined/)
  assert.equal(saved.value, undefined)
  const pairs = calls.filter(c => c.path === 'pair')
  assert.notEqual(pairs[0].body.publicKey, pairs[1].body.publicKey)
  assert.ok(!calls.some(c => c.path === 'challenge'))
})

test('reconnect preserves only the approved key and binding, blocks a different account and changed team', async () => {
  const { connection, open, run, calls, saved, overrides, access } = fixture()
  await run()
  assert.equal(connection.error, '')
  const first = connection.snapshot()
  assert.deepEqual(Object.keys(saved.value.pc).sort(), ['account', 'id', 'name', 'origin', 'privateKey', 'team', 'tenantId'])
  assert.ok(!JSON.stringify(first).includes('PRIVATE KEY'))
  assert.ok(!JSON.stringify(first).includes(connection.current.client.token))
  assert.throws(() => connection.desktop(first.id))
  assert.throws(() => connection.share(first.id, 'atlas', true))
  await assert.rejects(connection.offer(first.id, 'phone-id', 'secret'))
  await assert.rejects(connection.task(first.id, 'read', 'task_wrong123456'))
  assert.equal(first.pc.scope.reply, false)
  const next = open()
  next.restore()
  const reconnect = () => next.connectPC(null, null, next.snapshot().savedId)
  assert.equal(next.snapshot().pc.scope, undefined)
  assert.deepEqual(next.snapshot().rows, [])
  overrides.start = { account: 'other@example.test' }
  await reconnect()
  assert.match(next.error, /original account/)
  overrides.start = {}
  access.signIn = async () => 'https://wrong.cloudflareaccess.com'
  await reconnect()
  assert.match(next.error, /team changed/)
  assert.equal(calls.filter(c => c.path === 'challenge').length, 1)
  access.signIn = async () => team
  await reconnect()
  assert.equal(next.error, '')
  assert.notEqual(first.id, next.snapshot().id)
  assert.equal(first.pc.id, next.snapshot().pc.id)
  overrides.tasks = () => Response.redirect(login)
  await next.refresh()
  assert.equal(next.snapshot().id, undefined)
  assert.equal(next.snapshot().pc.scope, undefined)
  assert.deepEqual(next.snapshot().rows, [])
  overrides.tasks = () => Response.json([task])
  await reconnect()
  assert.equal(next.snapshot().rows.length, 1)
  assert.equal(calls.filter(c => c.path === 'pair').length, 1)
  await next.disconnect(next.snapshot().id)
  assert.equal(saved.value, undefined)
})

test('an expired bearer never retries a write and revoked journals lose all access', async () => {
  const rights = ['read', 'reply']
  const journal = 'tasks/' + task.id + '/journal?after=0'
  const commands = 'tasks/' + task.id + '/commands'
  const { run, connection, calls, overrides } = fixture({
    token: { rights }, status: { rights },
    [journal]: () => journalPage({ type: 'wait.opened', data: { wait: 'branch' } }),
    [commands]: () => Response.json({ error: 'session_expired' }, { status: 401 })
  })
  await run()
  const read = () => connection.task(connection.snapshot().id, 'read', task.id)
  const { destination } = await read()
  assert.equal(JSON.parse(destination).spaceSeq, 2)
  await assert.rejects(connection.task(connection.snapshot().id, 'reply', task.id, destination, randomUUID(), 'main'))
  await connection.refresh()
  assert.equal(calls.filter(c => c.path === 'challenge').length, 2)
  assert.equal(calls.filter(c => c.path === commands).length, 1)
  overrides[journal] = () => journalPage({ type: 'permission.requested', data: { requestId: 'x', tool: 'git' } })
  assert.equal((await read()).destination, null)
  overrides[journal] = () => journalPage()
  assert.equal((await read()).destination, null)
  overrides[journal] = () => Response.json({ error: 'revoked' }, { status: 403 })
  await assert.rejects(read(), /revoked/)
  assert.equal(connection.snapshot().pc, undefined)
  assert.equal(connection.snapshot().id, undefined)
})

test('a late poll cannot restore a withdrawn session, draft or reply target', async () => {
  const rights = ['read', 'reply']
  const journal = 'tasks/' + task.id + '/journal?after=0'
  const { run, connection, calls, overrides } = fixture({
    token: { rights }, status: { rights },
    [journal]: () => journalPage({ type: 'wait.opened', data: { wait: 'branch' } })
  })
  await run()
  const { id } = connection.snapshot()
  const read = () => connection.task(id, 'read', task.id)
  const original = await read()
  const entered = Promise.withResolvers()
  const page = Promise.withResolvers()
  overrides[journal] = () => { entered.resolve(); return page.promise }
  const opening = read()
  await entered.promise
  const listing = Promise.withResolvers()
  overrides.tasks = () => listing.promise
  const poll = connection.refresh()
  page.resolve(Response.json({ error: 'not_found' }, { status: 404 }))
  await assert.rejects(opening, error => error.code === 'not_found')
  listing.resolve(Response.json([task]))
  await poll
  assert.deepEqual(connection.snapshot().rows, [])
  overrides.tasks = () => Response.json([task])
  overrides[journal] = () => journalPage({ type: 'wait.opened', data: { wait: 'branch' } })
  await connection.refresh()
  const restored = await read()
  assert.notEqual(restored.destination, original.destination)
  await assert.rejects(connection.task(id, 'reply', task.id, original.destination, randomUUID(), 'old draft'))
  assert.ok(!calls.some(c => c.path.endsWith('/commands')))
})

test('the last task.space pins the PC command, unrelated entries keep it valid, conflicts clear it', async () => {
  const rights = ['read', 'reply']
  const journal = 'tasks/' + task.id + '/journal?after=0'
  const commands = 'tasks/' + task.id + '/commands'
  const events = [{ type: 'wait.opened', data: { wait: 'branch' } }]
  const { connection, run, calls } = fixture({
    token: { rights }, status: { rights },
    [journal]: () => journalPage(...events),
    [commands]: () => Response.json({ error: 'conflict' }, { status: 409 })
  })
  await run()
  const { id } = connection.snapshot()
  const read = () => connection.task(id, 'read', task.id)
  const send = target => connection.task(id, 'reply', task.id, target, randomUUID(), 'For Atlas')
  const first = await read()
  events.push({ type: 'task.space', data: { space: { ...space, id: 'other' } } })
  await assert.rejects(send(first.destination))
  assert.deepEqual(connection.snapshot().rows, [])
  events.push({ type: 'task.space', data: { space } })
  await connection.refresh()
  const second = await read()
  events.push({ type: 'task.space', data: { space } })
  await assert.rejects(send(second.destination))
  assert.ok(!calls.some(c => c.path === commands))
  await connection.refresh()
  const third = await read()
  events.push({ type: 'message', data: { from: 'agent', text: 'Note' } })
  await assert.rejects(send(third.destination), e => e.code === 'conflict')
  await assert.rejects(read())
  assert.deepEqual(calls.filter(c => c.path === commands).map(c => c.body.spaceSeq), [6])
})
