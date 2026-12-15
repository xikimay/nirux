import { randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import { basename, join, relative, resolve } from 'node:path'
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'

const run = promisify(execFile)

export function atomic(file, bytes) {
  const temp = file + '.tmp-' + randomUUID()
  writeFileSync(temp, bytes, { flag: 'wx', mode: 0o600 })
  renameSync(temp, file)
}

async function git(cwd, ...args) {
  try {
    const { stdout } = await run('git', args, {
      cwd, windowsHide: true, timeout: 60000, maxBuffer: 8 * 1024 * 1024,
      env: { ...process.env, GIT_TERMINAL_PROMPT: '0' }
    })
    return stdout.trimEnd()
  } catch (error) {
    throw new Error(error.code === 'ENOENT' ? 'Install Git or check the repository path.' :
      error.stderr?.trim().slice(0, 500) || 'Git could not finish this operation.')
  }
}

export function samePath(a, b) {
  return typeof b === 'string' && relative(resolve(a), resolve(b)) === ''
}

export class Workspace {
  constructor(dir) {
    mkdirSync(dir, { recursive: true })
    this.file = join(dir, 'workspace.json')
    this.data = existsSync(this.file)
      ? JSON.parse(readFileSync(this.file, 'utf8'))
      : { spaces: [], tasks: [], selected: null, aliases: {} }
  }

  save() {
    atomic(this.file, JSON.stringify(this.data))
  }

  space(id) {
    const space = this.data.spaces.find(s => s.id === id)
    if (!space) throw new Error('Choose a space first.')
    return space
  }

  task(id) {
    const task = this.data.tasks.find(t => t.id === id)
    if (!task) throw new Error('Task unavailable.')
    return task
  }

  async open(dir) {
    const repo = resolve(await git(dir, 'rev-parse', '--show-toplevel'))
    const known = this.data.spaces.find(space => samePath(space.repo, repo))
    if (known) return known
    const space = { id: randomUUID(), repo, name: basename(repo) }
    this.data.spaces.push(space)
    this.save()
    return space
  }

  async create(spaceId, title, prompt, agent, isPrivate = false) {
    if (!['codex', 'claude'].includes(agent) || !title.trim() || !prompt.trim() ||
        prompt.length > 12000 || prompt.includes('\0')) throw new Error('Enter a title and a prompt (up to 12,000 characters).')
    const { repo } = this.space(spaceId)
    const id = randomUUID()
    const base = await git(repo, 'rev-parse', '--verify', 'HEAD')
    const branch = 'nirux/' + id.slice(0, 10)
    const path = repo + '.' + branch.replace('/', '-')
    await git(repo, 'worktree', 'add', '-b', branch, path, base)
    const task = { id, spaceId, title: title.trim().slice(0, 200), prompt: prompt.trim(), agent,
      base, branch, path, thread: null, character: null, private: isPrivate === true }
    this.data.tasks.push(task)
    this.data.selected = id
    this.save()
    return task
  }

  async verify(task) {
    const { repo } = this.space(task.spaceId)
    const common = dir => git(dir, 'rev-parse', '--path-format=absolute', '--git-common-dir')
    const [branch, root, original, current] = await Promise.all([
      git(task.path, 'branch', '--show-current'), git(task.path, 'rev-parse', '--show-toplevel'),
      common(repo), common(task.path)
    ])
    if (branch !== task.branch || !samePath(task.path, root) || !samePath(original, current))
      throw new Error('The task checkout changed. Restore its original branch and worktree.')
  }

  async diff(id) {
    const task = this.task(id)
    await this.verify(task)
    const status = await git(task.path, 'status', '--short')
    const changes = await git(task.path, 'diff', '--no-ext-diff', '--no-textconv', task.base, '--')
    return [status, changes].filter(Boolean).join('\n\n') || 'No changes yet.'
  }
}

