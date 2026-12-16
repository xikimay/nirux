import { execFile } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { existsSync } from 'node:fs'
import { createConnection, createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { delimiter, isAbsolute, join } from 'node:path'
import { promisify } from 'node:util'
import pty from 'node-pty'
import { samePath } from './workspace.mjs'

const windows = process.platform === 'win32'
const uuid = /^[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}$/i
const execute = promisify(execFile)

export function command(name, path = process.env.PATH) {
  const dirs = path.split(delimiter).map(dir => dir.replace(/^"|"$/g, '')).filter(isAbsolute)
  for (const dir of dirs) {
    const file = join(dir, name + (windows ? '.exe' : ''))
    if (existsSync(file)) return [file]
    if (windows && ['codex', 'claude'].includes(name)) {
      // Invoke npm installations without passing prompt text through cmd.exe.
      const script = name === 'codex' ? '@openai/codex/bin/codex.js' : '@anthropic-ai/claude-code/cli.js'
      const entry = join(dir, 'node_modules', script)
      if (existsSync(entry)) return [...command('node', path), entry]
    }
  }
  throw new Error('Install ' + name + ' on PATH, then restart Nirux.')
}

function pipe(id) {
  if (!uuid.test(id)) throw new Error('Invalid notification address.')
  return windows ? '\\\\.\\pipe\\nirux-' + id : join(tmpdir(), 'nirux-' + id)
}

export function relay(id, payload, done) {
  const socket = createConnection(pipe(id), () => socket.end(payload))
  socket.setTimeout(3000, () => socket.destroy())
  socket.on('error', () => socket.destroy())
  socket.once('close', done)
}

async function listen(id, accept) {
  const server = createServer(socket => {
    let payload = ''
    socket.setEncoding('utf8').setTimeout(3000, () => socket.destroy())
    socket.on('error', () => socket.destroy())
    socket.on('data', chunk => {
      payload += chunk
      if (payload.length > 512000) socket.destroy()
    })
    socket.once('end', () => {
      let event
      try { event = JSON.parse(payload) } catch { return }
      accept(event)
    })
  })
  await new Promise((ok, fail) => server.once('error', fail).listen(pipe(id), ok))
  return server
}

export function matchesTurn(task, event) {
  if (event?.type !== 'agent-turn-complete' || !uuid.test(event['thread-id']) ||
      !samePath(task.path, event.cwd)) return false
  if (task.thread) return task.thread === event['thread-id']
  const inputs = event['input-messages']
  return inputs?.length === 1 && inputs[0] === task.prompt
}

// Terminal activity only informs the sidebar. It cannot authorize a reply.
export function codexActivity(run, data) {
  const stream = (run.partial || '') + data
  const prefix = '\x1b]7501;'
  const start = stream.lastIndexOf(prefix)
  const tail = stream.slice(start < 0 ? -prefix.length : start)
  run.partial = tail.length <= 512 && !/\x07|\x1b\\/.test(tail) ? tail : ''
  for (const match of stream.matchAll(/\x1b\]7501;state=(\w+):app=codex(?:[:][^\x07\x1b]*)?(?:\x07|\x1b\\)/g)) {
    if (match[1] === 'blocked') run.attention = true
    if (match[1] === 'working' || match[1] === 'idle' || match[1] === 'done') run.attention = false
  }
}

export class Terminals {
  runs = new Map()
  starting = new Set()
  queueing = new Set()

  constructor(workspace, notify, output, changed, turn, resolve = command) {
    Object.assign(this, { workspace, notify, output, changed, turn, resolve })
  }

  async start(task, shell = false) {
    const key = task.id + (shell ? ':shell' : '')
    if (this.runs.has(key) || this.starting.has(key)) return
    if (this.queueing.has(key)) throw new Error('Wait for the pending Codex command to finish before resuming.')
    this.starting.add(key)
    const run = { id: randomUUID(), status: 'working', verified: false }
    try {
      await this.workspace.verify(task)
      const [file, ...args] = this.resolve(shell ? (windows ? 'powershell' : 'sh') : task.agent)
      run.command = [file, ...args]
      if (!shell && task.agent === 'codex') {
        run.server = await listen(run.id, event => {
          if (this.runs.get(key) !== run) return
          // Codex can send separate title-generation turns through the same hook.
          if (!matchesTurn(task, event)) return
          if (this.workspace.data.tasks.some(t =>
            t !== task && t.thread === event['thread-id'])) {
            run.ambiguous = true
            run.verified = false
            this.changed()
            return
          }
          if (run.ambiguous) return
          task.thread = event['thread-id']
          this.workspace.save()
          run.verified = true
          run.lastTurn = randomUUID()
          run.status = 'needs-you'
          this.turn(task, event['last-assistant-message'])
          this.changed()
        })
        args.push('-c', 'notify=' + JSON.stringify([...this.notify, '--nirux-turn', run.id]))
        if (task.thread) args.push('resume', task.thread)
        else args.push('--', task.prompt)
      } else if (!shell) args.push('--', task.prompt)
      run.pty = pty.spawn(file, args, { cwd: task.path, cols: 100, rows: 30,
        name: 'xterm-256color', env: { ...process.env, TERM: 'xterm-256color' } })
      this.runs.set(key, run)
      run.pty.onData(data => {
        if (this.runs.get(key) !== run) return
        if (!shell && task.agent === 'codex') {
          const previous = run.attention
          codexActivity(run, data)
          if (previous !== run.attention) this.changed()
        }
        this.output(key, run.id, data)
      })
      run.pty.onExit(({ exitCode }) => {
        if (this.runs.get(key) !== run) return
        this.finish(key, run)
        this.output(key, run.id, '\r\n[Exited ' + exitCode + ']\r\n')
      })
      this.changed()
    } catch (error) {
      run.server?.close()
      throw error
    } finally {
      this.starting.delete(key)
    }
  }

  finish(key, run) {
    this.runs.delete(key)
    run.server?.close()
    this.changed()
  }

  stop(key) {
    const run = this.runs.get(key)
    if (!run) return
    this.finish(key, run)
    run.pty.kill()
  }

  input(key, id, data) {
    const run = this.runs.get(key)
    if (!run || run.id !== id || typeof data !== 'string') return
    run.pty.write(data)
    if (run.attention && data.includes('\r')) {
      run.attention = false
      this.changed()
    }
    if (data.includes('\r') && run.status === 'needs-you') {
      run.status = 'working'
      this.changed()
    }
  }

  resize(key, id, cols, rows) {
    const run = this.runs.get(key)
    if (run?.id === id && Number.isInteger(cols) && Number.isInteger(rows) &&
        cols > 1 && rows > 0 && cols <= 1000 && rows <= 500) run.pty.resize(cols, rows)
  }

  async queue(task, run, text, valid) {
    const { id, thread } = task
    const current = () => run.verified && this.runs.get(id) === run && task.thread === thread && valid()
    if (!uuid.test(thread) || !current() || this.queueing.has(id)) return 'refused'
    const [file, ...args] = run.command
    const lastTurn = run.lastTurn
    this.queueing.add(id)
    let attempt
    try {
      attempt = execute(file, [...args, 'queue', '--thread=' + thread, '--message=' + text],
        { cwd: task.path, windowsHide: true, timeout: 30000 })
      await attempt
    } catch {
      // Once the CLI started, even a nonzero exit can follow a successful enqueue.
      return attempt?.child.pid ? 'uncertain' : 'refused'
    } finally {
      this.queueing.delete(id)
    }
    if (!current()) return 'uncertain'
    if (run.status === 'needs-you' && run.lastTurn === lastTurn) {
      run.status = 'working'
      this.changed()
    }
    return 'delivered'
  }
}
