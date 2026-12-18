import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { createHash, generateKeyPairSync, randomBytes } from 'node:crypto'
import { once } from 'node:events'
import { readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:https'
import { join } from 'node:path'
import { matchingCode } from '../src/pc.mjs'

export const origin = 'https://pc.invalid'
const team = 'https://test.cloudflareaccess.com'
const login = team + '/cdn-cgi/access/login/pc.invalid'
const profile = { version: 1, origin, tenantId: 'ten_1234567890', account: 'owner@example.test',
  capabilities: ['read', 'reply'] }
const space = { id: 'atlas', name: 'Atlas', order: 0 }
const other = { id: 'parks', name: 'Parks', order: 1 }
const scope = { spaces: [space, other], rights: ['read', 'reply'] }
const task = { id: 'task_1234567890', title: 'Riverside path', tenantId: profile.tenantId, space,
  status: 'idle', owner: 'mac', wanted: 'mac', agent: 'codex', createdAt: new Date().toISOString() }
const fresh = seconds => new Date(Date.now() + seconds * 1000).toISOString()
const random = () => randomBytes(32).toString('base64url')

export async function pcGateway(state, handle) {
  const { privateKey, publicKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' })
  const passphrase = random()
  const key = privateKey.export({ format: 'pem', type: 'pkcs8', cipher: 'aes-256-cbc', passphrase })
  const file = join(state, 'test-tls.pem')
  writeFileSync(file, key, { flag: 'wx', mode: 0o600 })
  let cert
  try {
    cert = execFileSync('openssl', ['req', '-new', '-key', file, '-passin', 'stdin',
      '-x509', '-days', '1', '-subj', '/CN=pc.invalid'], { input: passphrase + '\n' })
  } finally {
    rmSync(file)
  }
  const pin = createHash('sha256').update(publicKey.export({ format: 'der', type: 'spki' })).digest('base64')
  let missingBinding = 0
  const server = createServer({ key, cert, passphrase }, async (req, res) => {
    const url = 'https://' + req.headers.host + req.url
    const redirect = location => res.writeHead(302, { location }).end()
    const json = (body, status = 200) =>
      res.writeHead(status, { 'content-type': 'application/json' }).end(JSON.stringify(body))
    if (url === login) {
      res.writeHead(200, { 'content-type': 'text/html' })
      return res.end('<a href="' + origin + '/cdn-cgi/access/authorized">Confirm PIN</a>')
    }
    if (url === origin + '/cdn-cgi/access/authorized') {
      res.setHeader('Set-Cookie', ['CF_Authorization=fixture-cookie; Path=/pc/; SameSite=Lax; Secure; HttpOnly',
        'CF_Binding=fixture-binding; Path=/pc/; SameSite=Lax; Secure; HttpOnly'])
      return redirect(origin + '/pc/start')
    }
    if (!url.startsWith(origin + '/')) return res.writeHead(403).end()
    if (req.url.startsWith('/pc/')) {
      const cookies = req.headers.cookie?.split(/;\s*/) || []
      if (!cookies.includes('CF_Authorization=fixture-cookie')) return redirect(login)
      if (!cookies.includes('CF_Binding=fixture-binding')) {
        missingBinding++
        return redirect(login)
      }
    }
    await handle(req, res, { json, redirect, url })
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')

  async function signIn(app, action) {
    const window = app.waitForEvent('window', { timeout: 10000 })
    await action()
    const access = await window
    await access.locator('a').waitFor({ timeout: 10000 })
    assert.equal(access.url(), login)
    assert.equal(await access.evaluate(() => !!(window.nirux || window.require)), false)
    const windowHandle = await app.browserWindow(access)
    const session = await windowHandle.evaluateHandle(win => win.webContents.session)
    await access.locator('a').click()
    return session
  }

  const target = '127.0.0.1:' + server.address().port
  return {
    args: ['--host-resolver-rules=MAP pc.invalid ' + target + ',MAP test.cloudflareaccess.com ' + target +
      ',EXCLUDE 127.0.0.1,MAP * ~NOTFOUND', '--no-proxy-server', '--ignore-certificate-errors-spki-list=' + pin],
    close: () => server.close(),
    missingBinding: () => missingBinding,
    signIn
  }
}

export async function pcCheck(state) {
  let decision = 'pending'
  let offers = 0
  const commands = []
  let expired = false
  let token
  const journal = [
    { type: 'task.created', data: { task } },
    { type: 'task.space', data: { space } },
    { type: 'message', data: { from: 'agent', text: 'Ready to review?' } },
    { type: 'wait.opened', data: { wait: 'review' } }
  ]
  const poll = random()
  const gateway = await pcGateway(state, async (req, res, { json, redirect, url }) => {
    if (url === origin + '/pc/start') {
      expired = false
      return json(profile)
    }
    if (expired) return redirect(login)
    if (req.headers.origin && req.headers.origin !== origin) return json({ error: 'access_denied' }, 403)
    let data = ''
    for await (const chunk of req) data += chunk
    if (url === origin + '/pc/pair') {
      offers++
      const { publicKey, name } = JSON.parse(data)
      const code = 'A0B1C2D3E4'
      return json({ ...profile, code, name, matchingCode: matchingCode(Buffer.from(publicKey, 'base64url')),
        id: 'dev_1234567890', poll, expiresAt: fresh(120), qr: origin + '/#pc=' + code }, 201)
    }
    if (url === origin + '/pc/status') return json({ state: decision, ...scope })
    if (url === origin + '/pc/challenge') return json({ challenge: random(), expiresAt: fresh(60) }, 201)
    if (url === origin + '/pc/token') {
      token = random()
      return json({ token, expiresAt: fresh(3600), ...scope }, 201)
    }
    if (req.headers.authorization !== 'Bearer ' + token) return json({ error: 'session_expired' }, 401)
    if (decision === 'revoked') return json({ error: 'revoked' }, 403)
    if (url === origin + '/pc/tasks')
      return json([{ ...task, space: journal.findLast(e => e.type === 'task.space').data.space }])
    if (req.url === '/pc/tasks/' + task.id + '/journal?after=0')
      return json(journal.map((event, i) => ({ ...event, taskId: task.id, seq: i + 1 })))
    if (req.url === '/pc/tasks/' + task.id + '/commands') {
      commands.push(JSON.parse(data))
      if (commands.length === 1) journal.push({ type: 'task.space', data: { space: other } })
      const { spaceSeq, body } = commands.at(-1)
      if (spaceSeq !== journal.findLastIndex(e => e.type === 'task.space') + 1)
        return json({ error: 'conflict' }, 409)
      const entry = { type: 'message', data: { from: 'user', text: body.text, answers: body.answers } }
      journal.push(entry)
      return json({ ...entry, taskId: task.id, seq: journal.length })
    }
    json({ error: 'not_found' }, 404)
  })
  return {
    ...gateway,
    async pair(app, page) {
      await page.locator('#cloud').click()
      await page.locator('#pcLogin [name=address]').fill(origin)
      await page.locator('#pcLogin [name=pcName]').fill('Studio')
      await page.screenshot({ path: 'out/screens/connect.png' })
      await gateway.signIn(app, () => page.keyboard.press('Enter'))
      await page.locator('#pcOffer img').waitFor()
      assert.equal(await page.locator('#pcPage').innerText(), 'A0B1C2D3E4')
      await page.screenshot({ path: 'out/screens/pc-pairing.png' })
      decision = 'approved'
      await page.locator('#pcAccess', { hasText: 'Read and answer' }).waitFor()
      await page.screenshot({ path: 'out/screens/pc-access.png' })
      assert.ok(await page.locator('#phones').isHidden())
      const snapshot = await page.evaluate(async () => JSON.stringify((await window.nirux.call('snapshot')).value))
      for (const secret of [poll, token, 'fixture-cookie', 'fixture-binding', 'PRIVATE KEY', 'A0B1C2D3E4']) {
        assert.ok(!snapshot.includes(secret))
        for (const name of ['cloud.bin', 'workspace.json']) assert.ok(!readFileSync(join(state, name)).includes(secret))
      }
      await page.keyboard.press('Escape')
      const row = page.locator('nav .row', { hasText: task.title })
      const answer = page.locator('#answer textarea')
      await row.click()
      await answer.fill('Draft for Atlas only')
      for (const target of [other, space]) {
        journal.push({ type: 'task.space', data: { space: target } })
        await page.evaluate(() => window.nirux.call('refresh'))
        await page.locator('#remote').waitFor({ state: 'hidden' })
        assert.equal(await answer.count(), 0)
        await row.click()
        await page.locator('#remoteHead', { hasText: target.name }).waitFor()
        assert.equal(await answer.inputValue(), '')
      }
      const lastSpace = journal.length
      journal.push({ type: 'message', data: { from: 'agent', text: 'Ready when you are.' } })
      await answer.fill('Only for Atlas')
      await page.locator('#answer button').click()
      await page.locator('#remote').waitFor({ state: 'hidden' })
      assert.deepEqual(commands.map(c => c.spaceSeq), [lastSpace])
      await page.evaluate(() => window.nirux.call('refresh'))
      await row.click()
      await page.locator('#remoteHead', { hasText: other.name }).waitFor()
      assert.equal(await answer.inputValue(), '')
      assert.equal(commands.length, 1)
      const moved = journal.length
      await answer.fill('Only for Parks')
      await page.locator('#answer button').click()
      await page.locator('article .user', { hasText: 'Only for Parks' }).waitFor()
      assert.deepEqual(commands.map(c => c.spaceSeq), [lastSpace, moved])
      assert.notEqual(commands[0].idempotencyKey, commands[1].idempotencyKey)
      assert.equal(await answer.count(), 0)
    },
    async resume(app, page, restarted) {
      expired = true
      await page.locator('#cloud').click()
      if (!restarted) await page.locator('#refresh').click()
      await page.locator('#reconnect').waitFor()
      assert.equal(await page.locator('nav', { hasText: task.title }).count(), 0)
      await gateway.signIn(app, () => page.locator('#reconnect').click())
      await page.locator('nav', { hasText: task.title }).waitFor()
      assert.equal(offers, 1)
      decision = 'revoked'
      await page.locator('#refresh').click()
      await page.locator('#connectionError', { hasText: 'revoked' }).waitFor()
      assert.equal(await page.locator('nav', { hasText: task.title }).count(), 0)
    }
  }
}
