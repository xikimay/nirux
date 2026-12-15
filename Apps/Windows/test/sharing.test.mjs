import { test } from 'node:test'
import assert from 'node:assert/strict'
import { randomUUID } from 'node:crypto'
import { Cloud, desktop } from '../src/cloud.mjs'
import { Sharing, newSharing } from '../src/sharing.mjs'

const caps = { version: 7, direct: true, presence: true }

function fixture() {
  const client = new Cloud('https://example.invalid', { id: 'test', secret: 'test' },
    () => { throw new Error('Unexpected request') })
  const task = { id: randomUUID(), title: 'Routes', private: false, thread: randomUUID(),
    agent: 'codex', spaceId: randomUUID(), character: { shape: 'pill', light: 'sky' } }
  const space = { id: task.spaceId, name: 'Atlas' }
  const state = newSharing()
  const run = { id: randomUUID(), verified: true, status: 'needs-you' }
  const received = []
  const terminals = { runs: new Map([[task.id, run]]), queue(t, worker, text, valid) {
    assert.equal(valid(), true)
    received.push([t.thread, worker.id, text])
    return 'delivered'
  } }
  const workspace = { data: { tasks: [task], spaces: [space] }, space: () => space }
  const saved = []
  const sharing = new Sharing(client, state, 'PC · 1122', workspace, terminals,
    () => saved.push(structuredClone(state)))
  sharing.turn(task, 'Before consent')
  assert.deepEqual(state.lines, [])
  state.spaces[space.id] = { profiles: true }
  sharing.turn(task, 'Question')
  const [line] = state.lines
  line.id = 'task_abcdefghijk'
  sharing.confirmed.add(line.key)
  return { client, task, state, run, received, terminals, sharing, line, saved }
}

test('withdrawal before a lost creation retry cannot create a private task on reconnect', async () => {
  const { task, sharing, line, state } = fixture()
  delete line.id
  sharing.confirmed.clear()
  await assert.rejects(sharing.sync(caps), /Unexpected request/)
  task.private = true
  await sharing.sync(caps)
  assert.deepEqual(state.lines, [])
})

test('a send address survives a network outage but never a stop, replacement or legacy restore', async () => {
  for (const change of ['stop', 'replace', 'legacy']) {
    const { task, sharing, line, client, received, terminals, run, saved } = fixture()
    const { target, key } = line
    assert.ok(target && target !== run.id)
    client.journal = async () => []
    await assert.rejects(sharing.deliver(line, caps), /Unexpected request/)
    sharing.reconcile()
    assert.equal(line.target, target)
    const replacement = { ...run, id: randomUUID() }
    if (change === 'stop') {
      terminals.runs.delete(task.id)
      sharing.reconcile()
      assert.equal(saved.at(-1).lines[0].target, undefined)
      terminals.runs.set(task.id, { ...replacement, verified: false })
      sharing.reconcile()
      assert.equal(line.target, undefined)
    }
    if (change === 'legacy') delete line.worker
    terminals.runs.set(task.id, replacement)
    const state = structuredClone(sharing.state)
    const restored = new Sharing(client, state, sharing.alias, sharing.workspace, terminals, () => {})
    restored.confirmed.add(key)
    restored.reconcile()
    const [current] = state.lines
    assert.equal(current.key, key)
    assert.ok(current.target && current.target !== target && current.target !== replacement.id)
    client.call = async (_path, _method, action) => {
      assert.equal(action.type, 'poll')
      assert.equal(action.capability.target, current.target)
      return { head: { target, mode: 'send', text: 'Old send', id: randomUUID() } }
    }
    await restored.deliver(current, caps)
    assert.deepEqual(received, [])
  }
})

test('replacing a process between reconciliation and polling cannot publish its previous address', async () => {
  const { task, sharing, line, client, terminals, run } = fixture()
  terminals.runs.set(task.id, { ...run, id: randomUUID() })
  line.addressed = true
  const calls = []
  client.call = async (_path, _method, body) => calls.push(body)
  await sharing.deliver(line, caps)
  assert.deepEqual(calls, [{ type: 'poll', line: line.key, capability: null }])
})

test('direct replies require a current grant and cannot cross a worker replacement or withdrawal', async () => {
  for (const change of ['worker', 'withdraw', 'thread', 'capability', 'grant', 'target', 'command']) {
    const { task, sharing, line, client, received, terminals, run } = fixture()
    const head = { id: randomUUID(), text: change === 'command' ? '！run' : 'Hello',
      target: change === 'target' ? randomUUID() : line.target, mode: 'send' }
    client.journal = async () => []
    client.protocol = async () => ({ ...caps, direct: change !== 'capability' })
    let claimed = false
    client.call = async (path, method, action) => {
      assert.equal(path, 'tasks/' + line.id + '/direct/mac')
      assert.equal(action.line, line.key)
      if (action.type === 'poll') return { head }
      if (action.type === 'take') {
        claimed = true
        if (change === 'worker') terminals.runs.set(task.id, { ...run, id: randomUUID() })
        if (change === 'withdraw') task.private = true
        if (change === 'thread') task.thread = randomUUID()
        return { granted: change !== 'grant', receipt: { id: head.id, state: 'claimed' } }
      }
      assert.equal(action.state, 'refused')
    }
    await sharing.deliver(line, caps)
    assert.deepEqual(received, [], change)
    if (['target', 'capability'].includes(change)) assert.equal(claimed, false)
  }
})

test('a draft typed during a journal read closes the old wait without injection', async () => {
  const { client, sharing, run, line, received } = fixture()
  client.journal = async () => {
    run.status = 'working'
    sharing.reconcile()
    return [{ type: 'message', data: { answers: 'old', text: 'Lost', from: 'user' } }]
  }
  await sharing.deliver(line, caps)
  assert.deepEqual(received, [])
  assert.equal(line.wait, undefined)
  assert.equal(line.pending.at(-1).event.type, 'wait.closed')
})

test('a lost queue result survives restart without a second attempt or a false receipt', async () => {
  const { client, sharing, task, terminals, line, saved } = fixture()
  const { id } = line.wait
  client.journal = async () => [{ type: 'message', seq: 4, data: { from: 'user', text: 'Hi', answers: id } }]
  client.call = async () => [{ id: line.id, agent: 'codex', title: line.title, space: { id: task.spaceId },
    owner: desktop, wanted: desktop }]
  terminals.queue = () => { throw new Error('Process terminated') }
  await assert.rejects(sharing.deliver(line, caps), /Process terminated/)
  const state = saved.at(-1)
  assert.equal(state.lines[0].after, 4)
  new Sharing(client, state, sharing.alias, sharing.workspace, terminals, () => {})
  const restored = state.lines[0]
  assert.equal(restored.wait, undefined)
  assert.deepEqual(restored.pending.at(-1).event, { type: 'wait.closed', data: { wait: id } })
})

test('an uncertain CLI exit closes the wait without a delivery receipt or another injection', async () => {
  const { client, sharing, task, terminals, line } = fixture()
  const { id } = line.wait
  client.journal = async () => [{ type: 'message', seq: 4, data: { from: 'user', text: 'Hi', answers: id } }]
  client.call = async () => [{ id: line.id, agent: 'codex', title: line.title, space: { id: task.spaceId },
    owner: desktop, wanted: desktop }]
  let attempts = 0
  terminals.queue = () => { attempts++; return 'uncertain' }
  await sharing.deliver(line, { ...caps, direct: false })
  await sharing.deliver(line, { ...caps, direct: false })
  assert.equal(attempts, 1)
  assert.deepEqual(line.pending.at(-1).event, { type: 'wait.closed', data: { wait: id } })
})

test('identical profile snapshots wait for renewal and withdrawal only releases opted-out journals', async () => {
  const { sharing, client, line, state, task } = fixture()
  const sent = []
  client.call = async (_path, _method, body) => { sent.push(body); return { revision: body.revision } }
  await sharing.profiles()
  await sharing.profiles()
  assert.equal(sent.length, 1)
  assert.equal(sent[0].agents[0].journal, line.key)
  state.spaces[task.spaceId].profiles = false
  await sharing.profiles()
  assert.deepEqual(sent[1].journalOnly, [line.key])
  assert.deepEqual(sent[1].agents, [])
  assert.equal(sent[1].revision, 2)
  await sharing.profiles()
  assert.equal(sent.length, 2)
})
