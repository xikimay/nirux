import { existsSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
import { setTimeout as deadline } from 'node:timers/promises'

export async function cloudStatus(view = window) {
  // Hiding the popover leaves its last text in the DOM. Only return known categories.
  const text = view.document.querySelector('#notice').textContent
  const notice = /^(EPERM|EACCES|EBUSY|ENOENT|ENOSPC):/.exec(text)?.[1] ?? new Map([
    ['', 'none'],
    ['fetch failed', 'network'],
    ['The operation was aborted due to timeout', 'timeout'],
    ['The system credential store is unavailable.', 'storage']
  ]).get(text) ?? 'other'
  const status = { notice, submitting: !!view.document.querySelector('#login button').disabled }
  const { value } = await view.nirux.call('snapshot')
  if (!value) return { ...status, connection: 'ipc-error' }
  const { id, error, caps, rows } = value.cloud
  if (!id) return { ...status, connection: error ? 'restore-error' : 'disconnected' }
  const connection = error ? 'refresh-error' : 'connected'
  return { ...status, connection, phones: !!caps?.phones, tasks: !!rows?.length }
}

export function cloudTrace(dir) {
  const started = performance.now()
  const ms = () => Math.round(performance.now() - started)
  const launches = []
  const vault = () => existsSync(join(dir, 'cloud.bin'))
  return {
    launch() {
      const run = { start: ms(), vault: vault(), requests: [] }
      launches.push(run)
      return {
        ready() { run.ready = ms() },
        exit(code) {
          run.exit = ms()
          run.exitCode = code
        }
      }
    },
    request(path, response) {
      const run = launches.at(-1)
      if (!run || !['/protocol', '/tasks'].includes(path)) return
      if (run.requests.length >= 24) {
        run.truncated = true
        return
      }
      const request = { path, start: ms(), status: 'pending' }
      run.requests.push(request)
      response.once('close', () => {
        request.status = response.writableFinished ? response.statusCode : 'aborted'
        request.end = ms()
      })
    },
    async report(page) {
      const report = { elapsedMs: ms(), launches: structuredClone(launches), vault: vault() }
      try {
        const files = readdirSync(dir)
        report.workspaceTemp = files.some(name => name.startsWith('workspace.json.tmp-'))
        report.vaultTemp = files.some(name => name.startsWith('cloud.bin.tmp-'))
      } catch {
        report.unreadable = true
      }
      if (page) {
        report.state = await Promise.race([
          page.evaluate(cloudStatus).catch(() => 'unavailable'),
          deadline(1000, 'unresponsive', { ref: false })
        ])
      }
      return report
    }
  }
}
