import { randomUUID } from 'node:crypto'
import { loginRequest, loginTeam } from './access-policy.mjs'
import { BrowserWindow, session } from 'electron'

export function pcAccess(parent, server) {
  const isolated = session.fromPartition('pc-' + randomUUID(), { cache: false })
  isolated.setPermissionCheckHandler(() => false)
  isolated.setPermissionRequestHandler((_view, _name, reply) => reply(false))
  isolated.on('will-download', event => event.preventDefault())
  const start = server + '/pc/start'
  let login
  let team
  let expected

  isolated.webRequest.onHeadersReceived(({ url, resourceType, statusCode, responseHeaders }, reply) => {
    if (!login || url !== start || resourceType !== 'mainFrame') return reply({})
    const header = name => Object.entries(responseHeaders).find(([key]) => key.toLowerCase() === name)?.[1][0]
    if (statusCode === 200) return reply({ cancel: !team || !/^application\/json\b/i.test(header('content-type')) })
    const candidate = loginTeam(server, header('location'))
    if (team || !candidate || ![301, 302, 303, 307, 308].includes(statusCode) ||
        (expected && candidate !== expected)) return reply({ cancel: true })
    team = candidate
    reply({})
  })
  isolated.webRequest.onBeforeRequest(({ url, method, resourceType }, reply) => {
    const allowed = login ? loginRequest(server, team, url, method, resourceType)
      : url.startsWith(server + '/pc/')
    reply({ cancel: !allowed })
  })

  function signIn(signal, pinned) {
    expected = pinned
    signal.throwIfAborted()
    return new Promise((resolve, reject) => {
      const win = login = new BrowserWindow({
        parent, modal: true, show: false, width: 570, height: 730, autoHideMenuBar: true,
        title: 'Cloudflare Access · ' + server,
        webPreferences: { session: isolated, nodeIntegration: false, sandbox: true,
          contextIsolation: true, devTools: false, disableDialogs: true }
      })
      const view = win.webContents
      const close = () => { if (!win.isDestroyed()) win.destroy() }
      signal.addEventListener('abort', close, { once: true })
      win.removeMenu()
      win.on('page-title-updated', event => event.preventDefault())
      view.setWindowOpenHandler(() => ({ action: 'deny' }))
      view.on('will-navigate', event => {
        if (!loginRequest(server, team, event.url, 'GET', 'mainFrame')) event.preventDefault()
      })
      view.on('did-navigate', (_event, url, status) => {
        if (url === start && status === 200 && team && (!expected || expected === team)) {
          resolve(team)
          close()
        } else if (url !== start && status === 200) win.show()
        else close()
      })
      view.on('did-fail-load', (_event, _code, _reason, _url, main) => {
        if (main) close()
      })
      win.on('closed', () => {
        login = null
        signal.removeEventListener('abort', close)
        reject(new Error('Cloudflare Access sign-in did not finish. Use the email PIN on a compatible server.'))
      })
      view.loadURL(start).catch(close)
    })
  }
  return {
    signIn,
    fetch: (url, init) => isolated.fetch(url, { ...init, credentials: 'include' }),
    close: () => isolated.clearData().catch(() => {})
  }
}
