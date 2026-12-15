import { createHash, randomUUID } from 'node:crypto'
import { mkdir, writeFile } from 'node:fs/promises'
import { join } from 'node:path'
import { check, desktop, fitted, safeText, taskId } from './cloud.mjs'

const eligible = task => task && task.private === false && !task.lead && !task.role
const published = (alias, name) => fitted(alias + ' · ' + name)
const sourceId = secret => createHash('sha256').update(secret).digest('hex')

function verified(line, task, run) {
  return run?.verified && run.status !== 'stopped' && !!line.thread && task.thread === line.thread
}

function write(line, type, data) {
  line.pending.push({ key: randomUUID(), event: { type, data } })
}

function closeWait(line, by) {
  if (!line.wait) return
  write(line, 'wait.closed', { wait: line.wait.id, ...(by && { by }) })
  delete line.wait
}

function describe(line, type, data) {
  const value = JSON.stringify(data)
  if (line.sent[type] === value) return
  line.sent[type] = value
  write(line, type, data)
}

export function newSharing() {
  return { secret: randomUUID(), revision: 0, spaces: {}, lines: [], managed: [] }
}

export class Sharing {
  constructor(client, state, alias, workspace, terminals, persist, images) {
    Object.assign(this, { client, state, alias, workspace, terminals, persist, images })
    this.confirmed = new Set()
    this.published = null
    for (const line of state.lines) {
      if (line.wait?.inFlight) closeWait(line)
    }
  }

  task(line) {
    return this.workspace.data.tasks.find(t => t.id === line.local && t.spaceId === line.spaceId)
  }

  space(task) {
    const order = this.workspace.data.spaces.findIndex(s => s.id === task.spaceId)
    return { id: task.spaceId, name: published(this.alias, this.workspace.space(task.spaceId).name), order }
  }

  current(line) {
    const task = this.task(line)
    return !this.client.controller.signal.aborted && !line.retired && eligible(task) &&
      task.agent === 'codex' && !!this.state.spaces[task.spaceId]
  }

  reconcile() {
    const { lines, spaces } = this.state
    for (const task of this.workspace.data.tasks) {
      if (!eligible(task) || task.agent !== 'codex' || !spaces[task.spaceId] ||
          lines.some(l => l.local === task.id && l.spaceId === task.spaceId && !l.retired)) continue
      lines.push({ local: task.id, spaceId: task.spaceId, key: randomUUID(),
        title: published(this.alias, task.title), thread: task.thread, pending: [], sent: {}, after: 0 })
    }
    for (const line of lines) {
      if (line.retired) continue
      const task = this.task(line)
      const run = this.terminals.runs.get(line.local)
      if (!this.current(line)) {
        line.retired = true
        line.pending = []
        closeWait(line)
        write(line, 'task.status', { status: 'stopped' })
        continue
      }
      if (run?.verified && task.thread && !line.thread) line.thread = task.thread
      const worker = verified(line, task, run) ? run.id : undefined
      if (line.wait && !line.wait.inFlight && (worker !== line.wait.worker || run?.status !== 'needs-you'))
        closeWait(line)
      // The journal survives a restart. Its send address belongs to one verified process only.
      if (line.target && (!worker || worker !== line.worker)) {
        if (line.addressed) describe(line, 'task.status', { status: 'stopped' })
        delete line.worker
        delete line.target
      }
      if (worker && !line.target) {
        line.worker = worker
        line.target = randomUUID()
      }
    }
    this.persist()
  }

  turn(task, message) {
    this.reconcile()
    const line = this.state.lines.find(l => l.local === task.id && this.current(l))
    const worker = this.terminals.runs.get(task.id)
    if (!line || !verified(line, task, worker)) return
    closeWait(line)
    if (typeof message === 'string' && message.trim()) {
      const text = fitted(message.replace(/^.*nirux-reply-.*$/gm, '[attached image]'), 3000)
      if (text) write(line, 'message', { from: 'agent', text })
    }
    line.wait = { id: randomUUID(), worker: worker.id }
    write(line, 'wait.opened', { wait: line.wait.id })
    this.persist()
  }

  async confirm(line) {
    if (this.confirmed.has(line.key)) return
    const { task, entry } = await this.client.call('tasks', 'POST', {
      key: line.key, title: line.title, workspace: { kind: 'folder' }, agent: 'codex', owner: desktop
    })
    check(taskId.test(task.id) && (!line.id || line.id === task.id) && task.agent === 'codex' &&
      task.title === line.title && entry.seq === 1 && entry.taskId === task.id &&
      entry.type === 'task.created' && entry.data.owner === desktop && entry.data.task.id === task.id &&
      !this.state.lines.some(l => l !== line && (l.id === task.id || l.key === line.key)),
    'This journal cannot be attributed to this PC.')
    line.id = task.id
    this.confirmed.add(line.key)
    this.persist()
  }

  async flush(line) {
    while (line.pending.length) {
      const item = line.pending[0]
      const seq = await this.client.append(line.id, item)
      if (line.pending[0] !== item) continue
      if (item.event.type === 'wait.opened') line.after = Math.max(line.after, seq)
      line.pending.shift()
      this.persist()
    }
  }

  async owns(line) {
    const rows = await this.client.call('tasks')
    const matches = rows.filter(task => task.id === line.id)
    const task = matches[0]
    return matches.length === 1 && task.owner === desktop && task.wanted === desktop &&
      task.agent === 'codex' && task.title === line.title && task.space?.id === line.spaceId &&
      (!task.role || task.role.kind === 'agent')
  }

  async prompt(line, data) {
    const { images = [], text } = data
    if (!Array.isArray(images) || images.length > 4 || !(safeText(text) || (text === '' && images.length))) return
    if (!images.length) return text
    const paths = []
    const dir = join(this.images, 'nirux-reply-' + randomUUID())
    await mkdir(dir, { recursive: true, mode: 0o700 })
    for (const id of images) {
      check(/^[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}$/i.test(id))
      const { type, bytes } = await this.client.call('tasks/' + line.id + '/images/' + id, 'GET', undefined, true)
      check(/^image\/(png|jpeg|gif|webp)$/.test(type) && bytes.length)
      const path = join(dir, id + '.' + type.slice(6))
      await writeFile(path, bytes, { mode: 0o600, flag: 'wx' })
      paths.push(path)
    }
    const prompt = 'Open these attached images:\n' + paths.join('\n') + '\n\n' + text
    return safeText(prompt) ? prompt : undefined
  }

  async deliver(line, caps) {
    const task = this.task(line)
    const run = this.terminals.runs.get(line.local)
    const target = line.target
    const valid = () => this.current(line) && this.confirmed.has(line.key) && verified(line, task, run) &&
      run === this.terminals.runs.get(task.id) && line.worker === run.id && !!target && line.target === target &&
      this.workspace.data.tasks.filter(t => t.thread === line.thread).length === 1
    const direct = body => this.client.call('tasks/' + line.id + '/direct/mac', 'POST', { line: line.key, ...body })
    if (!valid()) {
      if (caps.direct && line.addressed) {
        await direct({ type: 'poll', capability: null })
        delete line.addressed
        this.persist()
      }
      return
    }
    const wait = line.wait
    if (wait && wait.worker === run.id && run.status === 'needs-you') {
      const open = () => valid() && line.wait === wait && run.status === 'needs-you'
      const entries = await this.client.journal(line.id, line.after)
      if (!open()) return
      if (entries.some(e => e.type === 'wait.closed' && e.data.wait === wait.id)) {
        delete line.wait
        this.persist()
        return
      }
      for (const { type, data, seq } of entries) {
        if (type !== 'message' || data.from !== 'user' || data.answers !== wait.id) continue
        const text = await this.prompt(line, data)
        if (!text) continue
        if (!await this.owns(line) || !open()) return
        // Persist the attempt before handing it to Codex. An uncertain queue is never replayed.
        line.after = seq
        wait.inFlight = true
        this.persist()
        const result = await this.terminals.queue(task, run, text, open)
        delete wait.inFlight
        if (line.wait === wait && result !== 'refused') closeWait(line, result === 'delivered' && seq)
        this.persist()
        return
      }
      line.after = entries.at(-1)?.seq ?? line.after
    }
    if (!caps.direct || !valid()) return
    if (!line.addressed) {
      line.addressed = true
      this.persist()
    }
    const { head } = await direct({ type: 'poll', capability: { target, mode: 'send' } })
    if (!head || !valid() || head.mode !== 'send' || head.target !== target) return
    const text = await this.prompt(line, head)
    if (!valid() || !(await this.client.protocol()).direct || !valid()) return
    const { granted, receipt } = await direct({ type: 'take', id: head.id, target })
    if (granted !== true || receipt?.state !== 'claimed' || receipt.id !== head.id) return
    const state = text && valid() ? await this.terminals.queue(task, run, text, valid) : 'refused'
    await direct({ type: 'finish', id: head.id, state })
  }

  async profiles() {
    const { state, workspace, terminals } = this
    const agents = []
    const journalOnly = []
    const ordinary = []
    for (const task of workspace.data.tasks) {
      if (!eligible(task) || !state.spaces[task.spaceId]) continue
      const line = state.lines.find(l => l.local === task.id && this.current(l))
      if (!state.spaces[task.spaceId].profiles) {
        if (line && state.managed.includes(line.key)) journalOnly.push(line.key)
        continue
      }
      if (!task.character) {
        if (line && state.managed.includes(line.key)) ordinary.push(line.key)
        continue
      }
      const run = terminals.runs.get(task.id)
      agents.push({ id: task.id, title: published(this.alias, task.title), space: this.space(task),
        character: task.character, cli: task.agent, status: run?.status || 'stopped',
        ...(line && { journal: line.key, thread: !!line.id && !!verified(line, task, run) }) })
    }
    const content = JSON.stringify({ agents, ordinary, journalOnly })
    if (!agents.length && !ordinary.length && !state.presencePending) return
    if (this.published?.content === content && (!agents.length || Date.now() < this.published.renew)) return
    const revision = ++state.revision
    state.managed = [...agents.flatMap(agent => agent.journal ?? []), ...ordinary, ...journalOnly]
    state.presencePending = true
    this.persist()
    const result = await this.client.call('agents/' + sourceId(state.secret), 'PUT',
      { secret: state.secret, revision, agents, ordinary, journalOnly })
    check(result.revision === revision)
    this.published = { content, renew: Date.now() + 45000 }
    if (!agents.length && !ordinary.length) {
      state.presencePending = false
      state.managed = []
      this.persist()
    }
  }

  async sync(caps) {
    if (caps.version < 3) return
    this.reconcile()
    for (const line of [...this.state.lines]) {
      if (!line.retired || line.id) {
        if (!line.retired) await this.confirm(line)
        if (!line.retired) {
          const task = this.task(line)
          const status = this.terminals.runs.get(line.local)?.status ?? 'stopped'
          describe(line, 'task.space', { space: this.space(task) })
          if (caps.version >= 7) {
            describe(line, 'task.role', { role: task.character ? { kind: 'agent', character: task.character } : null })
            describe(line, 'side.speaks', { side: desktop, protocol: 7 })
          }
          describe(line, 'task.status', { status })
        }
        await this.flush(line)
        if (line.retired || await this.owns(line)) await this.deliver(line, caps)
        await this.flush(line)
      }
      if (line.retired && (!line.id || !line.pending.length)) {
        this.state.lines.splice(this.state.lines.indexOf(line), 1)
        this.persist()
      }
    }
    if (caps.presence) await this.profiles()
  }
}
