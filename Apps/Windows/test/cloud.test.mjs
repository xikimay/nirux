import { test } from 'node:test'
import assert from 'node:assert/strict'
import { randomBytes, randomUUID } from 'node:crypto'
import { createServer } from 'node:http'
import { once } from 'node:events'
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import jsQR from 'jsqr'
import { PNG } from 'pngjs'
import { Cloud, desktop, endpoint, fitted, safeText } from '../src/cloud.mjs'
import { Connection, vault } from '../src/connection.mjs'
import { Workspace } from '../src/workspace.mjs'

const access = { id: 'desktop-id', secret: 'desktop-secret' }
const server = 'https://test.invalid/api'
const task = { id: 'task_abcdefghijk', title: 'Routes', owner: desktop, wanted: desktop, agent: 'codex' }
const opened = { taskId: task.id, seq: 1, type: 'wait.opened', data: { wait: 'first' } }
const json = value => Response.json(value)

test('Access stays on the configured host, without redirects or cookies', async t => {
  assert.equal(endpoint(' example.org/api///?token=x#secret '), 'https://example.org/api')
  for (const address of ['http://example.org', 'https://a:b@example.org', 'ftp://example.org'])
    assert.throws(() => endpoint(address))
  const requests = []
  const http = createServer((req, res) => {
    requests.push(req.headers)
    if (req.url === '/protocol') res.writeHead(302, { location: '/elsewhere', 'set-cookie': 'token=wrong' })
    else res.writeHead(403)
    res.end()
  })
  http.listen(0, '127.0.0.1')
  await once(http, 'listening')
  t.after(() => http.close())
  const client = new Cloud('http://127.0.0.1:' + http.address().port, access)
  await assert.rejects(client.protocol(), /Redirect refused/)
  await assert.rejects(client.list({}), /refused/)
  assert.equal(requests.length, 2)
  assert.equal(requests[0]['cf-access-client-id'], access.id)
  assert.equal(requests[0]['cf-access-client-secret'], access.secret)
  assert.equal(requests[1].cookie, undefined)
})

test('v7 does not imply presence or direct, older tasks stay readable and Lead is hidden', async () => {
  const client = new Cloud(server, access, async url => {
    if (url.endsWith('protocol')) return json({ version: 7 })
    assert.equal(url, server + '/tasks')
    return json([task, { ...task, id: 'task_0987654321', role: { kind: 'lead' } }])
  })
  const caps = await client.protocol()
  assert.deepEqual(caps, { version: 7, presence: false, direct: false, phones: false })
  assert.deepEqual(await client.list(caps), [task])
  const legacy = new Cloud(server, access, async () => new Response(null, { status: 404 }))
  assert.equal((await legacy.protocol()).version, 1)
  assert.equal(fitted('a'.repeat(199) + '🎨').length, 199)
})

test('old drafts cannot cross a lost connection, server, changed wait or reused title', async () => {
  let offline = false
  let wait = 'first'
  const sent = []
  const transport = async (url, init) => {
    if (offline) throw new Error('Offline')
    if (url.endsWith('/protocol')) return json({ version: 7 })
    if (url.endsWith('/tasks')) return json([task])
    if (url.endsWith('after=0')) return json([{ ...opened, data: { wait } }])
    if (url.endsWith('after=1')) return json([])
    assert.equal(url, server + '/tasks/' + task.id + '/commands')
    const body = JSON.parse(init.body)
    sent.push(body)
    return json({ taskId: task.id, seq: 2, type: 'message', data: { from: 'user', text: body.body.text, answers: wait } })
  }
  const client = new Cloud(server, access, transport)
  const { destination } = await client.read(task.id)
  const key = randomUUID()
  const send = c => c.reply(task.id, destination, key, 'Answer')
  offline = true
  await assert.rejects(send(client))
  offline = false
  await assert.rejects(send(new Cloud(server, access, transport)))
  wait = 'second'
  await assert.rejects(send(client))
  assert.deepEqual(sent, [])
  wait = 'first'
  await send(client)
  assert.deepEqual(sent, [{ idempotencyKey: key, taskId: task.id,
    body: { type: 'message', answers: wait, text: 'Answer' } }])
})

test('wrong journal, command-like messages and control input fail closed', async () => {
  const client = new Cloud(server, access, async () => json([{ ...opened, taskId: 'task_another1111' }]))
  await assert.rejects(client.journal(task.id), /mismatched/)
  for (const input of ['!shell', ' ／run', '\u200B#comment', '&run', 'abc\0', 'a'.repeat(8001), ' '])
    assert.equal(safeText(input), false)
  assert.equal(safeText('🗺'.repeat(8000)), true)
})

test('QR contains only the separate phone service token, requires the code, supports denial and revocation', async () => {
  const phones = { id: 'phone+a', secret: 'phone/=&?' }
  const offer = { id: 'dev_0123456789', secret: randomBytes(32).toString('base64url'), expiresAt: '2027-01-01' }
  const calls = []
  const client = new Cloud(server, access, async (url, init) => {
    if (url.endsWith('/protocol')) return json({ version: 7, phones: true })
    assert.equal(init.headers['CF-Access-Client-Id'], access.id)
    calls.push([init.method, url.slice(server.length), init.body])
    return json(offer)
  })
  await assert.rejects(client.offer(access))
  const result = await client.offer(phones)
  const png = PNG.sync.read(Buffer.from(result.qr.split(',')[1], 'base64'))
  const code = jsQR(new Uint8ClampedArray(png.data), png.width, png.height).data
  const url = new URL(code)
  assert.ok(code.startsWith('nirux://pair?'))
  assert.ok(!code.includes(access.secret))
  assert.deepEqual(Object.fromEntries(url.searchParams), {
    server, id: phones.id, key: phones.secret, device: offer.id, secret: offer.secret
  })
  await assert.rejects(client.device(offer.id, 'approve', '123'))
  await client.device(offer.id, 'approve', '001122')
  await client.device(offer.id, 'deny')
  await client.device(offer.id, 'remove')
  assert.deepEqual(calls, [
    ['POST', '/devices', undefined], ['POST', '/devices/' + offer.id + '/approve', '{"code":"001122"}'],
    ['POST', '/devices/' + offer.id + '/deny', undefined], ['DELETE', '/devices/' + offer.id, undefined]
  ])
})

test('disconnect clears the vault, restarts preserve the alias, stale clients lose access', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'nirux-vault-'))
  t.after(() => rmSync(dir, { force: true, recursive: true }))
  const file = join(dir, 'cloud.bin')
  assert.throws(() => vault(file, { isEncryptionAvailable: () => false }).save(access))
  const saved = new Map()
  const store = vault(file, { isEncryptionAvailable: () => true,
    encryptString(value) {
      const key = randomUUID()
      saved.set(key, value)
      return Buffer.from(key)
    }, decryptString: bytes => saved.get(bytes.toString()) })
  const open = () => new Connection(store, dir, new Workspace(dir), { runs: new Map() }, () => {},
    async url => json(url.endsWith('/protocol') ? { version: 7 } : [task]))
  const client = open()
  await client.connect(server, access.id, access.secret)
  const first = client.snapshot()
  for (const data of [readFileSync(file, 'utf8'), readFileSync(join(dir, 'workspace.json'), 'utf8'), JSON.stringify(first)])
    assert.ok(!data.includes(access.secret))
  const next = open()
  next.restore()
  assert.equal(next.snapshot().alias, first.alias)
  assert.throws(() => next.require(first.id))
  await next.refresh()
  await next.disconnect(next.snapshot().id)
  assert.equal(existsSync(file), false)
  await next.connect(server, access.id, access.secret)
  assert.equal(next.snapshot().alias, first.alias)
  assert.deepEqual(next.snapshot().sharing, {})
})

