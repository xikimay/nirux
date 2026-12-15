import assert from 'node:assert/strict'
import { test } from 'node:test'
import { randomUUID } from 'node:crypto'
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { execFileSync } from 'node:child_process'
import { Workspace } from '../src/workspace.mjs'
import { codexActivity, matchesTurn, Terminals } from '../src/terminal.mjs'
import { character } from '../src/character.mjs'

test('a repository with spaces, two tasks and a restart keep separate worktrees and the original base', async t => {
  const root = mkdtempSync(join(tmpdir(), 'nirux-'))
  t.after(() => rmSync(root, { force: true, recursive: true }))
  const dir = join(root, 'state')
  const repo = join(root, 'Project & tests')
  mkdirSync(repo)
  const git = (cwd, ...args) => execFileSync('git', args, { cwd, encoding: 'utf8' }).trim()
  git(repo, 'init', '-q')
  const workspace = new Workspace(dir)
  const space = await workspace.open(repo)
  const create = () => workspace.create(space.id, 'Same / title', 'check "$USER" & git', 'codex')
  await assert.rejects(create())
  assert.equal(workspace.data.tasks.length, 0)
  git(repo, '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'Fixture', '--allow-empty')
  const first = await create()
  const second = await create()
  assert.notEqual(first.branch, second.branch)
  assert.equal(git(first.path, 'rev-parse', 'HEAD'), first.base)
  writeFileSync(join(first.path, 'new.md'), 'Hello')
  const restored = new Workspace(dir)
  assert.deepEqual(restored.data, workspace.data)
  assert.equal((await restored.open(repo)).id, space.id)
  assert.match(await restored.diff(first.id), /new.md/)
  assert.doesNotMatch(await restored.diff(second.id), /new.md/)
  git(first.path, 'checkout', '-qb', 'different')
  await assert.rejects(restored.verify(first), /checkout changed/)
})

test('characters match NiruxCore and avoid collisions', () => {
  assert.deepEqual(character('Moving', []), { shape: 'pentagon', light: 'cyan' })
  assert.deepEqual(character('Taxes', []), { shape: 'capsule', light: 'sand' })
  const taken = []
  for (let i = 0; i < 12; i++) taken.push(character('Twin', taken))
  assert.equal(new Set(taken.map(t => t.shape)).size, 12)
  assert.equal(new Set(taken.map(t => t.light)).size, 10)
})

test('bind only the first matching turn and queue against the live process and exact thread', async t => {
  const path = mkdtempSync(join(tmpdir(), 'nirux-queue-'))
  t.after(() => rmSync(path, { force: true, recursive: true }))
  const task = { id: randomUUID(), path, prompt: 'Hello' }
  const event = { type: 'agent-turn-complete', 'thread-id': randomUUID(), cwd: path, 'input-messages': ['Hello'] }
  assert.ok(matchesTurn(task, event))
  assert.ok(!matchesTurn(task, { ...event, 'input-messages': ['Something else'] }))
  assert.ok(!matchesTurn(task, { ...event, cwd: tmpdir() }))
  task.thread = event['thread-id']
  assert.ok(!matchesTurn(task, { ...event, 'thread-id': randomUUID() }))
  const manager = new Terminals({}, [], () => {}, () => {}, () => {})
  const message = 'one "two" & three'
  const expected = ['queue', '--thread=' + task.thread, '--message=' + message]
  const run = { verified: true, command: [process.execPath, '-e',
    'require("assert").deepStrictEqual(process.argv.slice(1),' + JSON.stringify(expected) + ')'] }
  manager.runs.set(task.id, run)
  assert.equal(await manager.queue(task, run, message, () => true), 'delivered')
  assert.equal(await manager.queue(task, run, message, () => false), 'refused')
  manager.runs.set(task.id, { ...run })
  assert.equal(await manager.queue(task, run, message, () => true), 'refused')
})

test('only a failed launch proves refusal, and a pending queue cannot follow a restart', async t => {
  const path = mkdtempSync(join(tmpdir(), 'nirux-exit-'))
  t.after(() => rmSync(path, { force: true, recursive: true }))
  const manager = new Terminals({}, [], () => {}, () => {}, () => {})
  const task = { id: randomUUID(), thread: randomUUID(), path }
  const run = { verified: true, status: 'needs-you', command: [join(path, 'missing.exe')] }
  manager.runs.set(task.id, run)
  const queue = () => manager.queue(task, run, 'Hello', () => true)
  assert.equal(await queue(), 'refused')
  run.command = [process.execPath, '-e', 'require("fs").appendFileSync("attempts", "1"); process.exit(1)']
  assert.equal(await queue(), 'uncertain')
  assert.equal(readFileSync(join(path, 'attempts'), 'utf8'), '1')
  assert.equal(run.status, 'needs-you')
  run.command = [process.execPath, '-e', 'process.exit(0)']
  const pending = queue()
  manager.finish(task.id, run)
  await assert.rejects(manager.start(task), /pending Codex command/)
  assert.equal(await pending, 'uncertain')
})

test('split Codex trust signals only change the attention indicator', () => {
  const run = { verified: false }
  codexActivity(run, 'line\x1b]750')
  codexActivity(run, '1;state=blocked:app=codex:kind=permission:id=startup/trust\x1b\\')
  assert.equal(run.attention, true)
  assert.equal(run.verified, false)
  codexActivity(run, '\x1b]7501;state=working:app=codex\x07')
  assert.equal(run.attention, false)
})
