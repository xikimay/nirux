import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createHash, createHmac, generateKeyPairSync, randomUUID, sign } from 'node:crypto'
import jsQR from 'jsqr'
import { PNG } from 'pngjs'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { Cloud, desktop } from '../src/cloud.mjs'
import { Connection } from '../src/connection.mjs'
import { Sharing, newSharing } from '../src/sharing.mjs'

const source = process.env.NIRUX_CLOUD_FIXTURE
const contract = { skip: !source && 'Set NIRUX_CLOUD_FIXTURE to the combined Cloud #39/#40 checkout' }

async function server(t) {
  const { fixture } = await import(pathToFileURL(resolve(source, 'apps/api/src/edge/direct-fixture.ts')))
  const f = await fixture()
  t.after(() => f.close())
  return f
}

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

test('Cloud #39/#40 with PGlite · one Mac, two PCs, phone, same names, restart and revocation',
  contract, async t => {
    const f = await server(t)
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
    assert.equal((await direct(first, 'Old address')).status, 409)
    assert.equal((await direct(again.state.lines[0], 'From phone')).status, 200)
    await again.sharing.sync(caps)
    assert.deepEqual(again.received, [[one.task.thread, 'From phone']])
    assert.equal((await direct(second, 'Revoked')).status, 200)
    await a.device(phone.id, 'remove')
    assert.equal((await phone.request('/tasks')).status, 401)
    await two.sharing.sync(caps)
    assert.deepEqual(two.received, [])
    assert.deepEqual((await b.journal(second.id)).filter(e => e.type === 'direct.receipt')
      .map(e => e.data.state), ['refused'])
    delete again.state.spaces[again.space.id]
    await again.sharing.sync(caps)
    assert.ok(!(await a.list(caps)).some(t => t.profile?.id === one.task.id))
    assert.equal((await a.call('tasks')).find(t => t.id === first.id).status, 'stopped')
  })

async function connectedPC(t) {
  const f = await server(t)
  const space = { id: randomUUID(), name: 'Atlas' }
  const task = { id: randomUUID(), spaceId: space.id, title: 'Routes', private: false,
    agent: 'codex', thread: randomUUID() }
  const workspace = { data: { aliases: {}, tasks: [task], spaces: [space] }, space: () => space, save() {} }
  let saved
  const store = {
    save(record) { saved = structuredClone(record) },
    load() { return structuredClone(saved) },
    clear() { saved = undefined }
  }
  const attempts = []
  const terminals = { runs: new Map(), outcome: 'delivered', queue(t, worker, text, valid) {
    assert.ok(valid())
    assert.equal(worker, terminals.runs.get(t.id))
    attempts.push([t.thread, text])
    return this.outcome
  } }
  const start = () => terminals.runs.set(task.id, { id: randomUUID(), verified: true, status: 'working' })
  const network = { offline: false, lose: null }
  const transport = async (url, init) => {
    if (network.offline) throw new Error('Offline')
    const response = await f.api.fetch(new Request(url, init))
    if (network.lose && url.endsWith('/direct/mac') && JSON.parse(init.body).type === network.lose) {
      assert.ok(response.ok)
      network.lose = null
      throw new Error('Response lost')
    }
    return response
  }
  const open = () => new Connection(store, '.', workspace, terminals, () => {}, transport)
  const pc = open()
  start()
  await pc.connect('https://fixture.invalid', 'owner', 'token')
  pc.share(pc.snapshot().id, space.id, true, false)
  const sync = async connection => {
    await connection.refresh()
    assert.equal(connection.snapshot().error, '')
  }
  await sync(pc)
  const id = pc.current.sharing.state.lines[0].id
  const target = async () => (await pc.current.client.call('tasks')).find(t => t.id === id).directMessagesV1?.target
  const receipts = async key => (await pc.current.client.journal(id))
    .filter(e => e.type === 'direct.receipt' && e.data.id === key).map(e => e.data.state)
  const send = (target, text, key = randomUUID()) => f.post('/tasks/' + id + '/direct', { type: 'send',
    message: { id: key, target, mode: 'send', text, images: [] } }, true)
  const enqueue = async (target, text) => {
    const key = randomUUID()
    assert.deepEqual(await (await send(target, text, key)).json(), { id: key, state: 'queued' })
    return key
  }
  return { pc, open, sync, network, attempts, terminals, task, start, id, target, send, enqueue, receipts }
}

test('Cloud #39/#40 · only the same process can drain a queue after an outage', contract, async t => {
  const { pc, open, sync, network, attempts, terminals, task, start, id, target, send, enqueue, receipts } =
    await connectedPC(t)
  const original = await target()
  network.offline = true
  const live = await enqueue(original, 'Same worker')
  pc.current.sharing.reconcile()
  await pc.refresh()
  assert.match(pc.snapshot().error, /Refresh failed/)
  network.offline = false
  await sync(pc)
  assert.equal(await target(), original)
  assert.deepEqual(await (await send(original, 'Same worker', live)).json(), { id: live, state: 'delivered' })
  await sync(pc)
  assert.deepEqual(await receipts(live), ['claimed', 'delivered'])
  assert.deepEqual(attempts, [[task.thread, 'Same worker']])

  const old = await enqueue(original, 'Before stop')
  network.offline = true
  terminals.runs.delete(task.id)
  pc.current.sharing.reconcile()
  start()
  const restored = open()
  restored.restore()
  network.offline = false
  await sync(restored)
  assert.equal(restored.current.sharing.state.lines[0].id, id)
  const fresh = await target()
  assert.ok(fresh && fresh !== original)
  assert.deepEqual(await receipts(old), ['refused'])
  assert.equal((await send(original, 'Stale draft')).status, 409)
  assert.equal((await send(fresh, 'Before stop', old)).status, 409)
  assert.deepEqual(attempts, [[task.thread, 'Same worker']])
  const next = await enqueue(fresh, 'Fresh gesture')
  await sync(restored)
  await sync(restored)
  assert.deepEqual(await receipts(next), ['claimed', 'delivered'])
  assert.deepEqual(attempts, [[task.thread, 'Same worker'], [task.thread, 'Fresh gesture']])

  const replaced = await enqueue(fresh, 'No stop observed')
  start()
  await sync(restored)
  assert.notEqual(await target(), fresh)
  assert.deepEqual(await receipts(replaced), ['refused'])
  assert.equal(attempts.length, 2)
  await restored.disconnect(restored.snapshot().id)
  assert.equal(await target(), undefined)
  await restored.connect('https://fixture.invalid', 'owner', 'token')
  assert.deepEqual(restored.snapshot().sharing, {})
})

test('Cloud #39/#40 · lost grants, lost acknowledgements and CLI errors never replay', contract, async t => {
  const { pc, sync, network, attempts, terminals, task, target, enqueue, receipts } = await connectedPC(t)
  const address = await target()
  for (const action of ['take', 'finish']) {
    const id = await enqueue(address, action)
    network.lose = action
    await pc.refresh()
    assert.equal(network.lose, null)
    assert.match(pc.snapshot().error, /Refresh failed/)
    await sync(pc)
    await sync(pc)
    assert.deepEqual(await receipts(id), ['claimed', action === 'take' ? 'uncertain' : 'delivered'])
  }
  terminals.outcome = 'uncertain'
  const id = await enqueue(address, 'CLI error')
  await sync(pc)
  await sync(pc)
  assert.deepEqual(await receipts(id), ['claimed', 'uncertain'])
  assert.deepEqual(attempts, [[task.thread, 'finish'], [task.thread, 'CLI error']])
})

test('Cloud #39/#40 · restart after injection but before finish leaves only an uncertain receipt', contract, async t => {
  const { pc, open, sync, network, attempts, terminals, task, start, target, enqueue, receipts } =
    await connectedPC(t)
  const id = await enqueue(await target(), 'Interrupted')
  const queue = terminals.queue.bind(terminals)
  terminals.queue = (...args) => {
    const result = queue(...args)
    network.offline = true
    return result
  }
  await pc.refresh()
  assert.match(pc.snapshot().error, /Refresh failed/)
  network.offline = false
  assert.deepEqual(await receipts(id), ['claimed'])
  start()
  const restored = open()
  restored.restore()
  await sync(restored)
  await sync(restored)
  assert.deepEqual(await receipts(id), ['claimed', 'uncertain'])
  assert.deepEqual(attempts, [[task.thread, 'Interrupted']])
})
