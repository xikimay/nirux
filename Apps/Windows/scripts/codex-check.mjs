import { strict as assert } from 'node:assert'
import { execFileSync } from 'node:child_process'
import { once } from 'node:events'
import { stripVTControlCharacters } from 'node:util'
import { createServer } from 'node:http'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { Workspace } from '../src/workspace.mjs'
import { relay, Terminals } from '../src/terminal.mjs'

if (process.argv[2] === '--nirux-turn') {
  relay(process.argv[3], process.argv[4], () => process.exit())
} else await checkCodex()

async function checkCodex() {
  const dir = mkdtempSync(join(tmpdir(), 'nirux-codex-'))
  const repo = join(dir, 'fixture')
  const workspace = new Workspace(join(dir, 'state'))
  const server = createServer((request, response) => {
    if (!request.url.endsWith('/responses')) {
      response.writeHead(404).end()
      return
    }
    response.writeHead(200, { 'Content-Type': 'text/event-stream' })
    const item = { type: 'message', role: 'assistant', id: 'msg_1', phase: 'final_answer',
      content: [{ type: 'output_text', text: 'Fixture answer.' }] }
    for (const event of [
      { type: 'response.created', response: { id: 'r_1' } },
      { type: 'response.output_item.done', item },
      { type: 'response.completed', response: { id: 'r_1', status: 'completed', output: [item] } }
    ]) response.write('data: ' + JSON.stringify(event) + '\n\n')
    response.end()
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const turns = []
  let output = ''
  const terminals = new Terminals(workspace, [process.execPath, process.argv[1]], (key, id, data) => {
    output = (output + data).slice(-6000)
    if (data.includes('\x1b[6n')) terminals.input(key, id, '\x1b[1;1R')
  }, () => {}, (task, message) => turns.push([task.thread, message]))
  try {
    mkdirSync(repo)
    execFileSync('git', ['init', '-q', repo])
    execFileSync('git', ['-c', 'user.name=Test', '-c', 'user.email=test@example.invalid',
      'commit', '-qm', 'Fixture', '--allow-empty'], { cwd: repo })
    const space = await workspace.open(repo)
    const task = await workspace.create(space.id, 'Fixture', 'Say hello', 'codex')
    for (const key of Object.keys(process.env)) {
      if (!/^(path|systemroot|windir|comspec|pathext|temp|tmp|tmpdir|localappdata)$/i.test(key)) delete process.env[key]
    }
    Object.assign(process.env, { HOME: dir, USERPROFILE: dir, CODEX_HOME: dir, LANG: 'en_US.UTF-8',
      NO_PROXY: '127.0.0.1', HTTPS_PROXY: 'http://127.0.0.1:1', HTTP_PROXY: 'http://127.0.0.1:1' })
    writeFileSync(join(dir, 'config.toml'), [
      'model_provider="fixture"', 'model="gpt-5.4"', 'check_for_update_on_startup=false',
      ...(process.platform === 'win32' ? ['[windows]', 'sandbox="unelevated"'] : []),
      '[model_providers.fixture]', 'name="Fixture"', 'wire_api="responses"',
      'base_url="http://127.0.0.1:' + server.address().port + '/v1"',
      '[projects.' + JSON.stringify(task.path) + ']', 'trust_level="trusted"'
    ].join('\n'))
    const waitUntil = async condition => {
      const deadline = Date.now() + 30000
      while (!condition()) {
        assert.ok(Date.now() < deadline, 'Codex did not complete the expected turn')
        await new Promise(resolve => setTimeout(resolve, 50))
      }
    }
    await terminals.start(task)
    await waitUntil(() => turns.length === 1)
    const thread = task.thread
    assert.ok(thread)
    const outcome = await terminals.queue(task, terminals.runs.get(task.id), 'Follow up', () => true)
    assert.equal(outcome, 'delivered')
    await waitUntil(() => turns.length === 2)
    assert.deepEqual(turns, [[thread, 'Fixture answer.'], [thread, 'Fixture answer.']])
    console.log('Codex completed a prompt and a queued reply on the same thread using a local model fixture.')
  } catch (error) {
    console.error(stripVTControlCharacters(output).slice(-1500))
    throw error
  } finally {
    for (const key of terminals.runs.keys()) terminals.stop(key)
    server.close()
    rmSync(dir, { recursive: true, force: true, maxRetries: 5 })
  }
}
