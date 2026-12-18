import { test } from 'node:test'
import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { cloudTrace, cloudStatus } from '../scripts/cloud-trace.mjs'

test('smoke diagnostics separate launches, unfinished requests and interrupted file replacements', async t => {
  const dir = mkdtempSync(join(tmpdir(), 'nirux-trace-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const trace = cloudTrace(dir)
  const first = trace.launch()
  const response = Object.assign(new EventEmitter(), { statusCode: 200, writableFinished: true })
  trace.request('/protocol', response)
  response.emit('close')
  writeFileSync(join(dir, 'cloud.bin'), 'private')
  first.exit(0)
  trace.launch()
  writeFileSync(join(dir, 'workspace.json.tmp-private'), 'private')
  trace.request('/tasks/private', response)
  const pending = new EventEmitter()
  trace.request('/tasks', pending)
  const report = await trace.report()
  pending.emit('close')
  assert.equal(report.launches[0].vault, false)
  assert.equal(report.launches[0].exitCode, 0)
  assert.equal(report.launches[1].vault, true)
  assert.deepEqual(report.launches.map(run => run.requests.map(r => [r.path, r.status])),
    [[['/protocol', 200]], [['/tasks', 'pending']]])
  assert.equal(report.workspaceTemp, true)
  assert.equal(JSON.stringify(report).includes('private'), false)
  assert.equal((await trace.report()).launches[1].requests[0].status, 'aborted')
  for (let i = 0; i < 50; i++) trace.request('/tasks', new EventEmitter())
  const capped = (await trace.report()).launches[1]
  assert.equal(capped.truncated, true)
  assert.equal(capped.requests.length, 24)
})

test('smoke status distinguishes restore failures from refresh failures without printing error text', async () => {
  const cloud = { error: 'private' }
  const view = {
    nirux: { call: async () => ({ value: { cloud } }) },
    document: { querySelector: () => ({ textContent: 'EPERM: rename private' }) }
  }
  const restored = await cloudStatus(view)
  assert.equal(restored.connection, 'restore-error')
  assert.equal(restored.notice, 'EPERM')
  cloud.id = 'private'
  cloud.rows = [{ title: 'private' }]
  view.document.querySelector = () => ({ textContent: 'private' })
  const refreshed = await cloudStatus(view)
  assert.equal(refreshed.connection, 'refresh-error')
  assert.equal(refreshed.notice, 'other')
  assert.equal(JSON.stringify([restored, refreshed]).includes('private'), false)
})
