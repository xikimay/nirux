import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { createRequire } from 'node:module'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { pathToFileURL } from 'node:url'
import jsQR from 'jsqr'
import { PNG } from 'pngjs'
import { _electron as electron } from 'playwright-core'
import { origin, pcGateway } from './pc-check.mjs'

const readOnly = process.argv.includes('--read-only')
const source = process.env.NIRUX_PC_FIXTURE
assert.ok(source, 'Set NIRUX_PC_FIXTURE to an installed Cloud checkout with a built web app.')
const edge = name => import(pathToFileURL(resolve(source, 'apps/api/src/edge', name + '.ts')))
const { pcServer, slot } = await edge('pc-fixture')
const { memoryDatabase } = await edge('memory')
const { db, close } = await memoryDatabase()
const cloud = pcServer(db, () => new Date().toISOString(), { origin })
const state = mkdtempSync(join(tmpdir(), 'nirux-pc-test-'))
let gateway
let app
const routes = []
const web = cloud.issue('web')
const pc = cloud.issue('pc')

async function handle(req, res, { url }) {
  const { pathname } = new URL(url)
  const owner = pathname.startsWith('/pcs/')
  if (owner || pathname.startsWith('/pc/')) {
    if (owner && req.headers.cookie !== 'web=owner') return res.writeHead(403).end()
    if (!owner) assert.ok(!req.headers.cookie?.includes('web=owner'))
    const headers = new Headers(req.headers)
    headers.set('cf-access-jwt-assertion', owner ? web : pc)
    const chunks = []
    for await (const chunk of req) chunks.push(chunk)
    const request = new Request(url, { method: req.method, headers, body: chunks.length ? Buffer.concat(chunks) : undefined })
    const response = await cloud.api.fetch(request)
    routes.push({ pathname, status: response.status })
    res.writeHead(response.status, Object.fromEntries(response.headers))
    return res.end(Buffer.from(await response.arrayBuffer()))
  }
  if (pathname !== '/' && !/^\/assets\/[a-zA-Z0-9._-]+$/.test(pathname)) return res.writeHead(404).end()
  if (pathname === '/') res.setHeader('Set-Cookie', 'web=owner; Path=/; Secure; HttpOnly')
  const file = pathname === '/' ? 'index.html' : pathname
  res.setHeader('content-type', file.endsWith('.html') ? 'text/html' :
    file.endsWith('.js') ? 'application/javascript' : 'text/css')
  res.end(readFileSync(join(source, 'apps/web/dist', file)))
}

async function approve(page) {
  const image = await page.locator('#pcOffer img').getAttribute('src')
  const png = PNG.sync.read(Buffer.from(image.split(',')[1], 'base64'))
  const url = jsQR(new Uint8ClampedArray(png.data), png.width, png.height).data
  const code = await page.locator('#pcPage').innerText()
  assert.match(code, /^[0-9A-F]{10}$/)
  assert.ok(url === origin + '/#pc=' + code)
  const created = app.waitForEvent('window')
  await app.evaluate(async ({ BrowserWindow }, origin) => {
    const win = new BrowserWindow({ width: 440, height: 820, webPreferences: {
      partition: 'isolated-test-owner', nodeIntegration: false, sandbox: true, contextIsolation: true
    } })
    win.webContents.session.webRequest.onBeforeRequest(({ url }, reply) =>
      reply({ cancel: !url.startsWith(origin + '/') }))
    await win.loadURL('about:blank')
  }, origin)
  const owner = await created
  owner.setDefaultTimeout(15000)
  await owner.goto(url)
  const digits = await page.locator('#pcCode').innerText()
  assert.match(digits, /^\d{6}$/)
  assert.ok(digits === (await owner.locator('.pin').innerText()).replaceAll(' ', ''))
  assert.ok(code === await owner.locator('.pc-card code').innerText())
  assert.equal(await owner.locator('h2 bdi').innerText(), 'Studio')
  assert.ok((await owner.locator('header').innerText()).includes(origin))
  assert.equal(routes.some(r => r.pathname === '/pc/token'), false)
  await owner.getByLabel('The name, server and codes match').check()
  await owner.getByLabel(/Studio/).check()
  if (!readOnly) await owner.getByLabel(/Also allow text replies/).check()
  await owner.getByText('Approve PC').click()
  return owner
}

try {
  const allowed = await cloud.seed()
  await cloud.seed({ id: 'lab', name: 'Lab', order: 1 })
  gateway = await pcGateway(state, handle)
  app = await electron.launch({ executablePath: createRequire(import.meta.url)('electron'),
    args: ['.', ...gateway.args], env: { ...process.env, NIRUX_STATE_DIR: state } })
  const page = await app.firstWindow()
  page.setDefaultTimeout(15000)
  if (process.platform !== 'win32') await app.evaluate(({ safeStorage }) => {
    safeStorage.isEncryptionAvailable = () => true
    safeStorage.encryptString = () => Buffer.from('mock vault')
  })
  const snapshot = () => page.evaluate(async () => (await window.nirux.call('snapshot')).value.cloud)
  await page.waitForFunction(() => document.querySelector('#waiting').textContent.includes('waiting'))
  await page.locator('#firstCloud').click()
  await page.locator('#pcLogin [name=address]').fill(origin)
  await page.locator('#pcLogin [name=pcName]').fill('Studio')
  const session = await gateway.signIn(app, () => page.locator('#pcLogin button').click())
  await page.locator('#pcOffer img').waitFor()
  const owner = await approve(page)
  const grant = page.locator('#pcAccess', { hasText: readOnly ? 'Read only' : 'Read and answer' })
  await grant.waitFor()
  const first = await snapshot()
  assert.equal(first.pc.account, cloud.start.account)
  assert.deepEqual(first.pc.scope, { reply: !readOnly, spaces: [{ id: slot.id, name: slot.name }] })
  assert.deepEqual(first.rows.map(row => row.id), [allowed.id])
  await session.evaluate(s => s.cookies.remove('https://pc.invalid/pc/start', 'CF_Binding'))
  await page.locator('#refresh').click()
  await page.locator('#reconnect').waitFor()
  assert.ok(gateway.missingBinding() > 0)
  assert.deepEqual((await snapshot()).rows, [])
  await gateway.signIn(app, () => page.locator('#reconnect').click())
  await grant.waitFor()
  const next = await snapshot()
  assert.deepEqual(first.pc, next.pc)
  assert.deepEqual(next.rows.map(row => row.id), [allowed.id])
  assert.equal(routes.filter(r => r.pathname === '/pc/pair').length, 1)
  assert.equal(routes.filter(r => r.pathname === '/pc/challenge').length, 2)
  assert.equal(routes.filter(r => r.pathname === '/pc/token' && r.status === 201).length, 2)
  console.log('QR approval in the owner browser, restricted listing, missing binding and reconnect passed')
  await page.keyboard.press('Escape')
  await page.locator('nav .row').click()
  await page.locator('article section').first().waitFor()
  if (readOnly) assert.equal(await page.locator('#answer textarea').count(), 0)
  else {
    await page.locator('#answer textarea').fill('Main branch')
    await page.locator('#answer button').click()
    await page.locator('article .user', { hasText: 'Main branch' }).waitFor()
  }
  await owner.getByText('Remove PC').click()
  await owner.getByText('Revoke access').click()
  await owner.getByText('PC access revoked.').waitFor()
  await page.locator('nav .row').waitFor({ state: 'detached' })
  assert.equal(await page.locator('article').textContent(), '')
  assert.ok(routes.some(r => r.pathname.startsWith('/pc/tasks') && r.status === 403))
  console.log(readOnly ? 'Read-only thread and live revocation passed' : 'Authorized reply and live revocation passed')
} finally {
  await app?.close()
  gateway?.close()
  await close()
  rmSync(state, { recursive: true, force: true })
}
