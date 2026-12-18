import { app, BrowserWindow, dialog, ipcMain, safeStorage } from 'electron'
import { mkdirSync } from 'node:fs'
import { join } from 'node:path'
import { pathToFileURL } from 'node:url'
import { pcAccess } from './access.mjs'
import { Workspace } from './workspace.mjs'
import { character } from './character.mjs'
import { Terminals, relay } from './terminal.mjs'
import { Connection, vault } from './connection.mjs'

const hook = process.argv.indexOf('--nirux-turn')
if (hook >= 0) {
  relay(process.argv[hook + 1], process.argv[hook + 2], () => app.exit())
} else {
  const dir = process.env.NIRUX_STATE_DIR || join(app.getPath('appData'), 'Nirux Windows')
  mkdirSync(dir, { recursive: true })
  app.setPath('userData', dir)
  if (app.requestSingleInstanceLock()) app.whenReady().then(() => desktopWindow(dir))
  else app.quit()
}

function desktopWindow(dir) {
  const workspace = new Workspace(dir)
  const page = join(__dirname, 'index.html')
  const win = new BrowserWindow({
    title: 'Nirux', width: 1290, height: 840, minWidth: 890, minHeight: 610,
    backgroundColor: '#17191e', autoHideMenuBar: true, icon: join(__dirname, 'icon.png'),
    webPreferences: { preload: join(__dirname, 'preload.cjs'), nodeIntegration: false,
      sandbox: true, contextIsolation: true, backgroundThrottling: false }
  })
  const view = win.webContents
  view.setWindowOpenHandler(() => ({ action: 'deny' }))
  view.on('will-navigate', event => event.preventDefault())
  view.session.setPermissionRequestHandler((_contents, _permission, callback) => callback(false))
  win.removeMenu()
  app.on('second-instance', () => { win.restore(); win.focus() })
  const notify = [process.execPath, ...(!app.isPackaged ? [app.getAppPath()] : [])]
  const send = (...args) => { if (!view.isDestroyed()) view.send(...args) }
  const changed = () => send('state', snapshot())
  const terminals = new Terminals(workspace, notify, (...args) => send('data', ...args),
    () => {
      changed()
      cloud.current?.sharing?.reconcile()
    }, (task, message) => cloud.current?.sharing?.turn(task, message))
  const cloud = new Connection(vault(join(dir, 'cloud.bin'), safeStorage), dir, workspace, terminals,
    changed, fetch, server => pcAccess(win, server))

  function snapshot() {
    return {
      spaces: workspace.data.spaces, selected: workspace.data.selected,
      tasks: workspace.data.tasks.map(({ prompt, ...task }) => task),
      runs: Object.fromEntries([...terminals.runs].map(([key, run]) =>
        [key, { id: run.id, status: run.attention ? 'needs-you' : run.status, ambiguous: run.ambiguous }])),
      cloud: cloud.snapshot()
    }
  }

  const actions = {
    snapshot,
    async open() {
      const result = await dialog.showOpenDialog(win, { properties: ['openDirectory'], title: 'Open a trusted Git repository' })
      if (result.canceled) return
      const space = await workspace.open(result.filePaths[0])
      changed()
      return space.id
    },
    async create(space, title, prompt, agent, isPrivate) {
      const task = await workspace.create(space, title, prompt, agent, isPrivate)
      changed()
      await terminals.start(task)
      return task.id
    },
    select(id) {
      workspace.task(id)
      workspace.data.selected = id
      workspace.save()
    },
    promote(id) {
      const task = workspace.task(id)
      const taken = workspace.data.tasks.filter(t => t.spaceId === task.spaceId && t.character).map(t => t.character)
      task.character = task.character ? null : character(task.title, taken)
      workspace.save()
      changed()
    },
    privacy(id) {
      const task = workspace.task(id)
      task.private = !task.private
      workspace.save()
      cloud.current?.sharing?.reconcile()
      changed()
    },
    start: (id, shell) => terminals.start(workspace.task(id), shell === true),
    stop: key => terminals.stop(key),
    diff: id => workspace.diff(id),
    pairPC: (server, name) => cloud.connectPC(server, name),
    reconnectPC: id => cloud.connectPC(null, null, id),
    cancelPC: id => cloud.cancelPC(id),
    connect: (...args) => cloud.connect(...args),
    disconnect: id => cloud.disconnect(id),
    refresh: () => cloud.refresh(),
    share: (...args) => cloud.share(...args),
    read: (id, task) => cloud.task(id, 'read', task),
    reply: (id, ...args) => cloud.task(id, 'reply', ...args),
    offer: (...args) => cloud.offer(...args),
    devices: id => cloud.desktop(id).client.call('devices'),
    device: (id, ...args) => cloud.desktop(id).client.device(...args)
  }

  const authorized = event => event.senderFrame === view.mainFrame &&
    event.senderFrame.url === pathToFileURL(page).href
  ipcMain.handle('action', async (event, name, ...args) => {
    if (!authorized(event) || !Object.hasOwn(actions, name)) return { error: 'Access denied.' }
    try { return { value: await actions[name](...args) } }
    catch (error) { return { error: error.message } }
  })
  ipcMain.on('input', (event, ...args) => { if (authorized(event)) terminals.input(...args) })
  ipcMain.on('resize', (event, ...args) => { if (authorized(event)) terminals.resize(...args) })
  cloud.restore()
  cloud.refresh()
  const poll = setInterval(() => cloud.refresh(), 4000)
  win.on('closed', () => {
    clearInterval(poll)
    for (const key of terminals.runs.keys()) terminals.stop(key)
    cloud.pending?.client.close()
    cloud.current?.client.close()
    app.quit()
  })
  win.loadFile(page)
}
