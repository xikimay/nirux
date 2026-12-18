import { pcCheck } from './pc-check.mjs'
import { cloudCheck } from './cloud-check.mjs'
import { _electron as electron } from 'playwright-core'
import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { delimiter, join, resolve } from 'node:path'
import { tmpdir } from 'node:os'
import { strict as assert } from 'node:assert'
import { createRequire } from 'node:module'

const root = mkdtempSync(join(tmpdir(), 'nirux-desktop-'))
const windows = process.platform === 'win32'
const packaged = process.argv.includes('--packaged')
const executablePath = packaged ? resolve('out/Nirux-win32-x64/Nirux.exe') : createRequire(import.meta.url)('electron')
const repo = join(root, 'Atlas Maps')
const state = join(root, 'state')
const bin = join(root, 'tools')
const fixture = windows ? join(bin, 'node_modules/@openai/codex/bin/codex.js') : join(bin, 'codex')
mkdirSync(repo)
mkdirSync(state)
mkdirSync(resolve(fixture, '..'), { recursive: true })
mkdirSync('out/screens', { recursive: true })
const git = (...args) => execFileSync('git', args, { cwd: repo, encoding: 'utf8' })
git('init', '-q')
git('-c', 'user.name=Fixture', '-c', 'user.email=demo@example.invalid', 'commit', '-qm', 'Start', '--allow-empty')
writeFileSync(fixture, `#!/usr/bin/env node
const { execFileSync } = require('node:child_process')
const fs = require('node:fs')
const args = process.argv.slice(2)
const notify = JSON.parse(args[1].slice('notify='.length))
const prompt = args.at(-1)
console.log('\\x1b[36m◆ Codex · isolated CLI fixture\\x1b[0m\\r\\n')
console.log('› ' + prompt + '\\r\\n')
fs.writeFileSync('routes.md', 'Test route')
if (args.includes('resume')) console.log('Resumed ' + prompt)
else {
  console.log('  Updated routes.md with the first cycling route.\\r\\n')
  console.log('  Ready for review. Where should the next route start?\\r\\n')
  execFileSync(notify[0], [...notify.slice(1), JSON.stringify({
    type: 'agent-turn-complete', 'thread-id': require('node:crypto').randomUUID(), cwd: process.cwd(),
    'input-messages': [prompt], 'last-assistant-message': 'Where should the next route start?'
  })])
}
process.stdin.on('data', chunk => console.log('Received ' + String(chunk).trim()))
`, { mode: 0o755 })

let app
const pc = await pcCheck(state)
const cloud = await cloudCheck(state)
const errors = []
let checkingCloud = false
async function launch() {
  const env = { ...process.env, NIRUX_STATE_DIR: state, CODEX_HOME: join(root, 'codex') }
  for (const key of Object.keys(env)) if (key.toLowerCase() === 'path') delete env[key]
  env.PATH = bin + delimiter + process.env.PATH
  const run = cloud.trace.launch()
  app = await electron.launch({ executablePath, args: [...(packaged ? [] : ['.']), ...pc.args], env, timeout: 30000 })
  app.process().once('exit', run.exit)
  const window = await app.firstWindow()
  window.setDefaultTimeout(15000)
  window.on('pageerror', error => errors.push(checkingCloud ? 'Desktop Cloud page error' : error.message))
  window.on('console', message => {
    if (!checkingCloud && message.type() === 'error') console.error(message.text())
  })
  await app.evaluate(({ dialog }, repo) => { dialog.showOpenDialog = async () => ({ filePaths: [repo] }) }, repo)
  await window.waitForFunction(() => document.querySelector('#waiting').textContent.includes('waiting'))
  run.ready()
  if (!windows) {
    await app.evaluate(({ safeStorage }) => {
      safeStorage.isEncryptionAvailable = () => true
      safeStorage.encryptString = () => Buffer.from('mock vault')
    })
  }
  return window
}

try {
  let page = await launch()
  await page.keyboard.press('Control+o')
  await page.locator('#compose [name=title]').fill('Cycling routes')
  await page.locator('#compose [name=prompt]').fill('Add a cycling route from the river to the garden')
  await page.screenshot({ path: 'out/screens/task.png' })
  await page.getByText('Create and start').click()
  await page.locator('.row', { hasText: 'Needs you' }).waitFor()
  await page.getByText('Promote agent').click()
  await page.locator('.row.active .avatar').waitFor()
  await page.locator('.xterm-helper-textarea').focus()
  await page.keyboard.type('Canal')
  await page.keyboard.press('Enter')
  await page.locator('.xterm-rows', { hasText: 'Received Canal' }).waitFor()
  assert.match(git('worktree', 'list', '--porcelain'), /refs\/heads\/nirux\//)
  await page.screenshot({ path: 'out/screens/terminal.png' })
  await page.getByText('Changes', { exact: true }).click()
  await page.locator('#diff', { hasText: 'routes.md' }).waitFor()
  const before = await page.evaluate(async () => (await window.nirux.call('snapshot')).value.tasks[0])
  assert.ok(before.thread)
  checkingCloud = true
  await cloud.connect(page)
  if (!windows) await cloud.disconnect(page)
  await app.close()
  app = undefined
  page = await launch()
  await page.locator('.row.active .avatar').waitFor()
  await page.getByText('Resume Codex', { exact: true }).click()
  await page.locator('.xterm-rows', { hasText: 'Resumed ' + before.thread }).waitFor()
  await page.screenshot({ path: 'out/screens/resumed.png' })
  if (windows) {
    await cloud.disconnect(page)
    await page.keyboard.press('Escape')
  }
  checkingCloud = false
  await pc.pair(app, page)
  if (windows) {
    await app.close()
    app = undefined
    page = await launch()
  }
  await pc.resume(app, page, windows)
  assert.deepEqual(errors, [])
  console.log('Git, PTY input, Codex notification fixture, diff, avatar and restart passed on', process.platform)
} catch (error) {
  const page = app?.windows()[0]
  if (checkingCloud) {
    console.error('Desktop Cloud smoke', JSON.stringify(await cloud.trace.report(page)))
  } else if (page) {
    if (await page.locator('#settings').isVisible()) console.error(await page.locator('#connectionError').textContent())
    else console.error(await page.locator('body').innerText({ timeout: 2000 }))
    if (!await page.locator('#settings').isVisible()) await page.screenshot({ path: 'out/screens/failure.png' })
  }
  throw error
} finally {
  cloud.close()
  pc.close()
  await app?.close()
  rmSync(root, { force: true, recursive: true, maxRetries: 5 })
}
