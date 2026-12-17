import { createServer } from 'node:http'
import { once } from 'node:events'
import { readFileSync, existsSync } from 'node:fs'
import { join } from 'node:path'
import assert from 'node:assert/strict'

export async function cloudCheck(state) {
  const commands = []
  const tasks = ['1234567890', '0987654321'].map((suffix, index) => ({
    id: 'task_' + suffix, title: 'Routes', status: 'needs-you', agent: 'codex', owner: 'mac',
    wanted: 'mac', space: { name: index ? 'Atlas' : 'PC · 00D1 · Atlas', id: suffix },
    role: { kind: 'agent', character: { shape: index ? 'egg' : 'hexagon', light: index ? 'lime' : 'lilac' } }
  }))
  const messages = tasks.map((task, index) => [
    { type: 'message', data: { from: 'agent', text: index ? 'Ready to review?' : 'Should I include the canal?' } },
    { type: 'wait.opened', data: { wait: 'route-' + index } }
  ].map((event, i) => ({ ...event, taskId: task.id, seq: i + 1 })))
  const server = createServer(async (req, res) => {
    res.setHeader('content-type', 'application/json')
    const send = body => res.end(JSON.stringify(body))
    if (req.headers['cf-access-client-id'] !== 'fixture-owner' || req.headers['cf-access-client-secret'] !== 'fixture-secret')
      return res.writeHead(403).end()
    const { pathname, searchParams } = new URL(req.url, 'http://localhost')
    if (pathname === '/protocol') return send({ version: 7, phones: true })
    if (pathname === '/devices') return send([])
    if (pathname === '/tasks') return send(tasks)
    const index = tasks.findIndex(t => pathname.startsWith('/tasks/' + t.id + '/'))
    if (index < 0) return res.writeHead(404).end()
    if (pathname.endsWith('/journal')) return send(messages[index].slice(Number(searchParams.get('after'))))
    if (!pathname.endsWith('/commands')) return res.writeHead(404).end()
    let data = ''
    for await (const chunk of req) data += chunk
    const command = JSON.parse(data)
    commands.push(command)
    const entry = { taskId: tasks[index].id, seq: 3, type: 'message',
      data: { from: 'user', text: command.body.text, answers: command.body.answers } }
    messages[index].push(entry)
    send(entry)
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const vault = join(state, 'cloud.bin')
  return {
    close: () => server.close(),
    async connect(page) {
      await page.locator('#cloud').click()
      await page.locator('#login [name=address]').fill('http://127.0.0.1:' + server.address().port)
      await page.locator('#login [name=id]').fill('fixture-owner')
      await page.locator('#login [name=secret]').fill('fixture-secret')
      await page.locator('#login button').click()
      await page.getByRole('button', { name: 'Pair iPhone' }).waitFor()
      await page.locator('#settings .cancel').click()
      assert.equal(readFileSync(vault).includes('fixture-secret'), false)
      assert.equal(readFileSync(join(state, 'workspace.json')).includes('fixture-secret'), false)
      await page.locator('#waiting', { hasText: '2 waiting' }).waitFor()
      await page.keyboard.press('Control+j')
      await page.locator('#remoteHead', { hasText: '00D1' }).waitFor()
      await page.getByRole('textbox', { name: 'Reply to request' }).fill('Yes, include the canal.')
      await page.screenshot({ path: 'out/screens/thread.png' })
      await page.locator('#answer button').click()
      await page.locator('article .user').waitFor()
      assert.equal(commands.length, 1)
      assert.equal(commands[0].taskId, tasks[0].id)
      assert.equal(commands[0].body.answers, 'route-0')
    },
    async disconnect(page) {
      await page.locator('nav .row', { hasText: '00D1' }).waitFor()
      await page.locator('#cloud').click()
      const confirmation = page.waitForEvent('dialog')
      const disconnect = page.locator('#disconnect').click()
      const dialog = await confirmation
      const message = dialog.message()
      await dialog.accept()
      await disconnect
      assert.ok(message.includes('127.0.0.1:' + server.address().port))
      assert.ok(message.includes('Paired phones keep access until revoked.'))
      await page.locator('#login').waitFor()
      assert.equal(existsSync(vault), false)
    }
  }
}
