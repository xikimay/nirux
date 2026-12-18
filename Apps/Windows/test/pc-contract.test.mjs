import { test } from 'node:test'
import assert from 'node:assert/strict'
import { createPublicKey, randomUUID, verify } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import { PC, matchingCode, signedText } from '../src/pc.mjs'
import { Connection } from '../src/connection.mjs'

const source = process.env.NIRUX_PC_FIXTURE
const contract = { skip: !source && 'Set NIRUX_PC_FIXTURE to an installed Cloud PC pairing checkout' }
const cloud = file => import(pathToFileURL(resolve(source, 'apps/api/src', file)))

test('Cloud v1 examples · matching digits, signed bytes, DER signature and command', contract, async () => {
  const wire = JSON.parse(readFileSync(resolve(source, 'docs/pc-pairing.json')))
  const { pointJwk } = await cloud('edge/keys.ts')
  const point = Buffer.from(wire.pair.request.publicKey, 'base64url')
  const key = createPublicKey({ format: 'jwk', key: pointJwk(point) })
  assert.equal(matchingCode(point), wire.pair.response.matchingCode)
  assert.equal(signedText(wire.pair.response, wire.challenge.response.challenge), wire.token.signedText)
  assert.ok(verify('sha256', Buffer.from(wire.token.signedText), key, Buffer.from(wire.token.request.signature, 'base64url')))
  const client = new PC(wire.start.origin, { fetch: async (url, init) => {
    if (url === wire.start.origin + wire.http.tasks.path) return Response.json(wire.tasks)
    if (url === wire.start.origin + wire.journal.path) return Response.json(wire.journal.response)
    assert.equal(url, wire.start.origin + wire.commands.path)
    assert.deepEqual(JSON.parse(init.body), wire.commands.request)
    return Response.json(wire.commands.response)
  } })
  client.record = wire.pair.response
  client.token = wire.token.response.token
  client.expires = Date.now() + 10000
  client.scope = { spaces: wire.token.response.spaces, reply: true }
  const { taskId, idempotencyKey, body } = wire.commands.request
  await client.refresh()
  const { destination } = await client.read(taskId)
  assert.equal(JSON.parse(destination).spaceSeq, wire.commands.request.spaceSeq)
  assert.equal(await client.reply(taskId, destination, idempotencyKey, body.text), wire.commands.response.seq)
})

async function fixture(t) {
  const { pcServer, pcClients, slot } = await cloud('edge/pc-fixture.ts')
  const { memoryDatabase } = await cloud('edge/memory.ts')
  const { db, close } = await memoryDatabase()
  t.after(close)
  const server = pcServer(db, () => new Date().toISOString())
  const { start: { origin }, api, issue, seed } = server
  const { owner, client } = pcClients(server)
  const jwt = issue('pc')
  const post = async (path, body) => {
    const response = await owner(path, body)
    assert.ok(response.ok, path + ' HTTP ' + response.status)
    return response.json()
  }
  const pc = () => {
    let saved
    const store = { save: value => { saved = structuredClone(value) }, load: () => saved, clear: () => { saved = null } }
    const access = {
      signIn: async () => 'https://team.cloudflareaccess.com',
      fetch(url, init) {
        assert.ok(url.startsWith(origin + '/pc/'))
        return api.fetch(new Request(url, { ...init, headers: { ...init.headers, 'cf-access-jwt-assertion': jwt } }))
      }, close() {}
    }
    const open = () => new Connection(store, '', null, null, () => {}, undefined, () => access)
    const connection = open()
    const { promise, resolve } = Promise.withResolvers()
    connection.changed = () => {
      const offer = connection.snapshot().pairing?.offer
      if (offer) resolve(offer)
    }
    const done = connection.connectPC(origin, 'Studio')
    return { open, connection, done, offer: Promise.race([promise, done.then(() => {
      throw new Error(connection.error || 'Missing offer')
    })]) }
  }
  return { pc, post, seed, slot, client, issue, db }
}

test('Cloud PC API · two homonyms, manual approval, scoped pages, reply, restart and selective revocation',
  contract, async t => {
    const { pc, post, seed, slot: space, client, issue, db } = await fixture(t)
    const other = { ...space, id: 'other' }
    const visible = await seed(space)
    const hidden = await seed(other)
    const lead = await seed(space)
    await lead.record({ type: 'task.role', data: { role: { kind: 'lead' } } })
    for (let i = 0; i < 499; i++)
      await visible.record({ type: 'message', data: { from: 'agent', text: 'Question ' + i } })
    const a = pc()
    const b = pc()
    async function approve(candidate, rights) {
      const { code, matchingCode } = await candidate.offer
      const lookup = await post('/pcs/lookup', { code })
      assert.equal(lookup.matchingCode, matchingCode)
      assert.equal(lookup.name, 'Studio')
      const decision = { id: lookup.id, code, matchingCode, rights, spaces: [space] }
      assert.equal((await post('/pcs/approve', decision)).state, 'approved')
      await assert.rejects(post('/pcs/approve', decision), /409/)
    }
    await Promise.all([approve(a, ['read', 'reply']), approve(b, ['read'])])
    await Promise.all([a.done, b.done])
    const one = a.connection.snapshot()
    const two = b.connection.snapshot()
    assert.equal(one.error, '')
    assert.equal(two.error, '')
    assert.notEqual(one.pc.id, two.pc.id)
    assert.deepEqual(one.rows.map(row => row.id), [visible.id])
    assert.deepEqual(two.rows.map(row => row.id), [visible.id])
    const read = (conn, id) => conn.task(conn.snapshot().id, 'read', id)
    const first = await read(a.connection, visible.id)
    assert.equal(first.entries.at(-1).seq, 503)
    assert.equal((await read(b.connection, visible.id)).destination, null)
    await assert.rejects(read(a.connection, hidden.id))
    const token = a.connection.current.client.token
    const signedIn = client(issue('pc'), token)
    const journal = id => signedIn('/pc/tasks/' + id + '/journal')
    for (const jwt of [issue('web'), issue('pc', { email: 'wrong@example.test' }), issue('pc', { exp: 1 })])
      assert.equal((await client(jwt, token)('/pc/tasks')).status, 403)
    assert.equal((await journal(hidden.id)).status, 404)
    assert.equal((await journal(lead.id)).status, 404)
    await assert.rejects(b.connection.task(two.id, 'reply', visible.id, first.destination, randomUUID(), 'No'))
    const key = randomUUID()
    const text = 'a'.repeat(7999) + '🪐'
    const send = (answer = text) => a.connection.task(one.id, 'reply', visible.id, first.destination, key, answer)
    await assert.rejects(send(text + '!'), /8,000/)
    assert.equal(await send(), 504)
    await assert.rejects(send())
    assert.equal((await read(b.connection, visible.id)).entries.at(-1).data.text, text)
    const restored = a.open()
    restored.restore()
    assert.equal(restored.snapshot().id, undefined)
    await restored.connectPC(null, null, restored.snapshot().savedId)
    assert.equal(restored.snapshot().pc.id, one.pc.id)
    assert.equal(restored.snapshot().rows.length, 1)
    const session = client(issue('pc'), restored.current.client.token)
    await post('/pcs/revoke', { id: one.pc.id })
    assert.equal((await session('/pc/tasks')).status, 403)
    await restored.refresh()
    assert.match(restored.error, /revoked/)
    assert.equal(restored.snapshot().id, undefined)
    assert.equal((await read(b.connection, visible.id)).entries.at(-1).seq, 504)
    await visible.record({ type: 'task.space', data: { space: other } })
    await b.connection.refresh()
    assert.deepEqual(b.connection.snapshot().rows, [])
    await assert.rejects(read(b.connection, visible.id))
    await b.connection.disconnect(two.id)
    const next = b.open()
    next.restore()
    assert.equal(next.snapshot().pc, undefined)
    assert.equal((await db.query("select count(*) from pc_pairing where state='approved'")).rows[0].count, 1)
  })

test('Cloud PC API · cancellation, denial and expiry invalidate manual codes', contract, async t => {
  const { pc, post, db } = await fixture(t)
  const cancelled = pc()
  const denied = pc()
  const expired = pc()
  const [a, b, c] = await Promise.all([cancelled.offer, denied.offer, expired.offer])
  const lookup = code => post('/pcs/lookup', { code })
  const { id } = await lookup(b.code)
  await post('/pcs/deny', { id, code: b.code, matchingCode: b.matchingCode })
  await db.query("update pc_pairing set expires_at=now() - interval '1 minute' where id=$1", [(await lookup(c.code)).id])
  const completed = Promise.withResolvers()
  const access = cancelled.connection.pending.client.access
  access.close = completed.resolve
  cancelled.connection.cancelPC(cancelled.connection.snapshot().pairing.id)
  await Promise.all([completed.promise, cancelled.done, denied.done, expired.done])
  assert.match(denied.connection.error, /declined/)
  assert.match(expired.connection.error, /expired/)
  for (const offer of [a, b, c]) await assert.rejects(lookup(offer.code), /409/)
  for (const device of [cancelled, denied, expired]) {
    const next = device.open()
    next.restore()
    assert.equal(next.snapshot().pc, undefined)
  }
})

test('Cloud PC API · confirmed keys survive lost responses without a second approval', contract, async t => {
  const { pc, post, seed, slot } = await fixture(t)
  const space = { ...slot, name: 'Dev 👩‍💻' }
  const task = await seed(space)
  await Promise.all(['challenge', 'token', 'tasks'].map(async path => {
    const candidate = pc()
    const { code, matchingCode } = await candidate.offer
    const { id } = await post('/pcs/lookup', { code })
    const access = candidate.connection.pending.client.access
    const request = access.fetch.bind(access)
    access.fetch = async (url, init) => {
      const result = await request(url, init)
      if (new URL(url).pathname === '/pc/' + path && result.ok) {
        access.fetch = request
        throw new Error('Dropped response')
      }
      return result
    }
    await post('/pcs/approve', { id, code, matchingCode, rights: ['read'], spaces: [space] })
    await candidate.done
    assert.match(candidate.connection.error, /Cannot reach/)
    const next = candidate.open()
    next.restore()
    const saved = next.snapshot()
    assert.equal(saved.pc.id, id)
    assert.equal(saved.pc.scope, undefined)
    assert.deepEqual(saved.rows, [])
    await next.connectPC(null, null, saved.savedId)
    assert.equal(next.snapshot().pc.scope.spaces[0].name, space.name)
    assert.equal(next.snapshot().rows[0].id, task.id)
  }))
})

test('Cloud PC API · moves invalidate drafts and exact replays keep the original receipt', contract, async t => {
  const { pc, post, seed, slot, client: asPC, issue } = await fixture(t)
  const other = { id: 'creation', name: 'Création', order: 1 }
  const task = await seed()
  await seed(other)
  const candidate = pc()
  const { code, matchingCode } = await candidate.offer
  const { id } = await post('/pcs/lookup', { code })
  await post('/pcs/approve', { id, code, matchingCode, rights: ['read', 'reply'], spaces: [slot, other] })
  await candidate.done
  const connection = candidate.connection
  const session = connection.snapshot().id
  const client = connection.require(session).client
  const read = () => connection.task(session, 'read', task.id)
  const reply = (target, text = 'For Studio') => connection.task(session, 'reply', task.id, target, randomUUID(), text)
  const move = space => task.record({ type: 'task.space', data: { space } })
  const fetch = client.access.fetch.bind(client.access)
  const sent = []
  let moveAfterList = false
  let moveBeforeWrite = false
  client.access.fetch = async (url, init) => {
    if (url.endsWith('/commands')) {
      sent.push(JSON.parse(init.body))
      if (moveBeforeWrite) await move(other)
    }
    const result = await fetch(url, init)
    if (moveAfterList && url.endsWith('/pc/tasks')) await move(other)
    return result
  }

  const original = await read()
  moveAfterList = true
  await assert.rejects(reply(original.destination))
  assert.deepEqual(sent, [])
  moveAfterList = false
  await move(slot)
  await connection.refresh()
  const restored = await read()
  await move(other)
  await move(slot)
  await assert.rejects(reply(restored.destination))
  assert.deepEqual(sent, [])
  await connection.refresh()
  const current = await read()
  const last = JSON.parse(current.destination).spaceSeq
  assert.ok(last > JSON.parse(restored.destination).spaceSeq)
  await task.record({ type: 'message', data: { from: 'agent', text: 'Still waiting.' } })
  assert.equal((await read()).destination, current.destination)
  moveBeforeWrite = true
  await assert.rejects(reply(current.destination), error => error.code === 'conflict')
  moveBeforeWrite = false
  assert.equal(sent.length, 1)
  assert.equal(sent[0].spaceSeq, last)
  await assert.rejects(read())
  assert.ok(!(await client.journal(task.id)).some(entry => entry.data.text === 'For Studio'))
  await connection.refresh()
  const moved = await read()
  assert.equal(moved.task.space.id, other.id)
  await assert.rejects(reply(current.destination))
  assert.equal(sent.length, 1)
  const seq = await reply(moved.destination, 'For Création')
  assert.equal(sent.length, 2)
  const command = sent[1]
  assert.notEqual(command.idempotencyKey, sent[0].idempotencyKey)
  assert.equal(command.spaceSeq, JSON.parse(moved.destination).spaceSeq)
  const receipt = (await client.journal(task.id)).at(-1)
  assert.equal(receipt.seq, seq)
  assert.equal(receipt.data.text, 'For Création')
  assert.equal((await read()).destination, null)

  const latest = await move(slot)
  const api = asPC(issue('pc'), client.token)
  const replay = body => api('/pc/tasks/' + task.id + '/commands', body)
  const exact = await replay(command)
  assert.equal(exact.status, 200)
  assert.deepEqual(await exact.json(), receipt)
  assert.equal((await replay({ ...command, spaceSeq: latest.seq })).status, 409)
  assert.deepEqual(await client.journal(task.id, seq), [latest])
  assert.equal(sent.length, 2)
  await post('/pcs/revoke', { id })
  assert.equal((await replay(command)).status, 403)
})
