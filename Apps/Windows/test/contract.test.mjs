import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash, createHmac, generateKeyPairSync, randomUUID, sign } from 'node:crypto'
import jsQR from 'jsqr'
import { PNG } from 'pngjs'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { Cloud, desktop } from '../src/cloud.mjs'
import { Sharing, newSharing } from '../src/sharing.mjs'

const source = process.env.NIRUX_CLOUD_FIXTURE

async function pair(api, owner) {
  const { id, qr } = await owner.offer({ id: 'phones', secret: 'phone-secret' })
  const image = PNG.sync.read(Buffer.from(qr.split(',')[1], 'base64'))
  const url = new URL(jsQR(new Uint8ClampedArray(image.data), image.width, image.height).data)
  assert.equal(url.searchParams.get('device'), id)
  const secret = Buffer.from(url.searchParams.get('secret'), 'base64url')
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' })
  const { x, y } = publicKey.export({ format: 'jwk' })
  const point = Buffer.concat([Buffer.of(4), Buffer.from(x, 'base64url'), Buffer.from(y, 'base64url')])
  const proof = createHmac('sha256', secret).update(point).digest('base64url')
  const code = String(createHash('sha256').update(point).digest().readUInt32BE() % 1000000).padStart(6, '0')
  const post = async (action, body) => {
    const result = await api.request('/devices/' + id + '/' + action, {
      method: 'POST', headers: { authorization: 'Bearer unpaired' }, body: JSON.stringify(body)
    })
    assert.ok(result.ok, action + ' returned ' + result.status)
    return result.json()
  }
  const claim = await post('claim', { name: 'Test phone', publicKey: point.toString('base64url'), proof })
  assert.equal(claim.code, code)
  assert.equal((await owner.device(id, 'read')).code, code)
  await assert.rejects(owner.device(id, 'approve', code === '000000' ? '111111' : '000000'))
  assert.equal((await owner.device(id, 'approve', code)).state, 'approved')
  const { challenge } = await post('challenge')
  const signed = Buffer.from('nirux device token\n' + id + '\n' + challenge)
  const signature = sign('sha256', signed, privateKey).toString('base64url')
  const { token } = await post('token', { challenge, signature })
  const request = (path, body) => api.request(path, { headers: { authorization: 'Bearer ' + token },
    method: body ? 'POST' : 'GET', body: JSON.stringify(body) })
  return { id, request }
}

function pc(server, alias, previous) {
  const space = previous?.space || { name: 'Atlas', id: randomUUID() }
  const task = previous?.task || { id: randomUUID(), title: 'Routes', private: false,
    agent: 'codex', character: { shape: 'pill', light: 'sky' }, spaceId: space.id, thread: randomUUID() }
  const data = { spaces: [space], tasks: [task, { ...task, id: randomUUID(), thread: randomUUID(),
    title: 'Private', private: true }, { ...task, id: randomUUID(), thread: randomUUID(), title: 'Lead', lead: true }] }
  const state = previous?.state || newSharing()
  state.spaces[space.id] = { profiles: true }
  const worker = { id: randomUUID(), verified: true, status: 'needs-you' }
  const received = []
  const terminals = { runs: new Map([[task.id, worker]]), async queue(t, run, text, valid) {
    assert.equal(valid(), true)
    assert.equal(run, worker)
    received.push([t.thread, text])
    return 'delivered'
  } }
  const sharing = new Sharing(server, state, alias, { data, space: () => space }, terminals, () => {})
  return { state, task, space, received, sharing }
}

test('Cloud #40 with PGlite · one Mac, two PCs, phone, same names, restart and revocation',
  { skip: !source && 'Set NIRUX_CLOUD_FIXTURE to the Cloud #40 checkout' }, async t => {
    const { fixture } = await import(pathToFileURL(resolve(source, 'apps/api/src/edge/direct-fixture.ts')))
    const f = await fixture()
    t.after(() => f.close())
    const transport = (url, init) => f.api.fetch(new Request(url, init))
    const connect = () => new Cloud('https://fixture.invalid', { id: 'owner', secret: 'token' }, transport)
    const a = connect()
    const b = connect()
    const caps = await a.protocol()
    const one = pc(a, 'PC · 1122')
    const two = pc(b, 'PC · 3344')
    const mac = await (await f.post('/tasks', { title: 'Routes', workspace: { kind: 'folder' },
      owner: desktop, agent: 'codex', key: randomUUID() })).json()
    await a.append(mac.task.id, { key: randomUUID(), event: { type: 'task.space',
      data: { space: { name: 'Atlas', order: 0, id: randomUUID() } } } })
    for (const computer of [one, two]) {
      computer.sharing.turn(computer.task, 'Which route?')
      await computer.sharing.sync(caps)
    }
    const rows = await a.list(caps)
    assert.equal(rows.filter(row => row.profile).length, 2)
    assert.ok(rows.every(row => !/Private|Lead/.test(row.title)))
    const first = one.state.lines[0]
    const second = two.state.lines[0]
    assert.notEqual(first.id, second.id)
    assert.notEqual(first.target, second.target)
    assert.equal(rows.find(t => t.id === second.id).title, 'PC · 3344 · Routes')
    const thread = await b.read(first.id)
    assert.ok(thread.entries.some(e => e.data.text === 'Which route?'))
    await assert.rejects(b.reply(second.id, thread.destination, randomUUID(), 'Wrong'))
    const seq = await b.reply(first.id, thread.destination, randomUUID(), 'Garden')
    await one.sharing.sync(caps)
    await two.sharing.sync(caps)
    assert.deepEqual(one.received, [[one.task.thread, 'Garden']])
    assert.deepEqual(two.received, [])
    assert.ok((await a.journal(first.id)).some(e => e.type === 'wait.closed' && e.data.by === seq))
    assert.equal((await a.journal(mac.task.id)).length, 2)

    const again = pc(connect(), 'PC · 1122', structuredClone({ state: one.state, task: one.task, space: one.space }))
    await again.sharing.sync(caps)
    assert.equal(again.state.lines[0].id, first.id)
    assert.deepEqual(again.received, [])
    const phone = await pair(f.api, a)
    assert.equal((await phone.request('/tasks')).status, 200)
    const direct = (line, text) => phone.request('/tasks/' + line.id + '/direct', { type: 'send',
      message: { id: randomUUID(), target: line.target, mode: 'send', text, images: [] } })
    assert.equal((await direct(first, 'From phone')).status, 200)
    await again.sharing.sync(caps)
    assert.deepEqual(again.received, [[one.task.thread, 'From phone']])
    assert.equal((await direct(second, 'Revoked')).status, 200)
    await a.device(phone.id, 'remove')
    assert.equal((await phone.request('/tasks')).status, 401)
    await two.sharing.sync(caps)
    assert.deepEqual(two.received, [])
    assert.ok((await b.journal(second.id)).some(e => e.type === 'direct.receipt' && e.data.state === 'refused'))
    delete again.state.spaces[again.space.id]
    await again.sharing.sync(caps)
    assert.ok(!(await a.list(caps)).some(t => t.profile?.id === one.task.id))
    assert.equal((await a.call('tasks')).find(t => t.id === first.id).status, 'stopped')
  })
