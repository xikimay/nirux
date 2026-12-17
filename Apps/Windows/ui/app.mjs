import './style.css'
import { Terminal } from '@xterm/xterm'
import { FitAddon } from '@xterm/addon-fit'
import { $, node, button, call, form, notice, heading, avatar, status, machine } from './components.mjs'
import { settings } from './settings.mjs'
import { Thread } from './thread.mjs'

const api = window.nirux
const thread = new Thread()
const panels = settings(() => state)
const terminals = new Map()
let state
let local
let spaceId
let tab = 'Agent'
let activeKey

window.addEventListener('unhandledrejection', event => {
  event.preventDefault()
  notice(event.reason.message)
})
for (const cancel of document.querySelectorAll('.cancel')) cancel.onclick = () => cancel.closest('dialog').close()

function terminal(key, id) {
  const previous = terminals.get(key)
  if (previous?.id === id) return previous
  previous?.term.dispose()
  previous?.host.remove()
  const host = node('div', undefined, 'terminal-host')
  $('#terminals').append(host)
  const term = new Terminal({
    cols: 100, rows: 30, cursorBlink: true, fontFamily: 'Cascadia Mono, Consolas, Menlo, monospace',
    fontSize: 14, lineHeight: 1.2, scrollback: 10000, theme: {
      background: '#14161c', foreground: '#e1e6f0', cursor: '#a7c7ff', selectionBackground: '#416194',
      blue: '#78acff', cyan: '#73dacf', green: '#91ddb3', red: '#ff938d', yellow: '#f7c471'
    }
  })
  const fit = new FitAddon()
  term.loadAddon(fit)
  term.open(host)
  host.hidden = key !== activeKey
  term.onData(data => api.input(key, id, data))
  term.onResize(({ cols, rows }) => api.resize(key, id, cols, rows))
  term.attachCustomKeyEventHandler(event => !(event.ctrlKey && ['n', 'p', 'o', 'j'].includes(event.key.toLowerCase())))
  const entry = { host, term, fit, id }
  terminals.set(key, entry)
  return entry
}

api.onData((key, id, data) => {
  if (state.runs[key] && state.runs[key].id !== id) return
  terminal(key, id).term.write(data)
})
function fitActive() {
  const active = terminals.get(activeKey)
  if (active && !active.host.hidden && active.host.clientWidth) active.fit.fit()
}
new ResizeObserver(fitActive).observe($('#terminals'))

function select(task) {
  local = task.id
  spaceId = task.spaceId
  thread.clear()
  tab = 'Agent'
  call('select', local)
  render()
  terminals.get(activeKey)?.term.focus()
}
function remote(row) {
  local = null
  thread.select(state.cloud.id, row)
  render()
}

function localPanel(task) {
  const { id } = task
  const key = tab === 'Shell' ? id + ':shell' : id
  const run = state.runs[key]
  const detail = [task.agent, task.branch, status(state.runs[id]?.status || 'stopped'),
    state.runs[id]?.ambiguous ? 'Session changed · replies suspended' : 'This PC']
  const shared = state.cloud.sharing?.[task.spaceId] && task.agent === 'codex'
  heading('#localHead', task.character, task.title, detail.join('   /   '),
    button(task.private ? 'Private' : shared ? 'Shared' : 'Local only', () => {
      if (!task.private || confirm('Include this task when sharing the space?')) call('privacy', id)
    }), button(task.character ? 'Unpin agent' : 'Promote agent', () => call('promote', id)))
  const tabs = ['Agent', 'Shell', 'Changes'].map(name => button(name, async () => {
    tab = name
    render()
    if (name === 'Changes') {
      $('#diff').textContent = 'Reading changes…'
      const diff = await call('diff', id)
      if (id === local && tab === name) $('#diff').textContent = diff
    } else if (name === 'Shell' && !state.runs[id + ':shell']) await call('start', id, true)
    terminals.get(activeKey)?.term.focus()
  }, tab === name ? 'active' : ''))
  const changes = tab === 'Changes'
  if (!changes) tabs.push(button(run ? 'Stop' : tab === 'Shell' ? 'Start shell' : task.thread ? 'Resume Codex' : 'Start new session',
    async () => {
      if (run) {
        if (confirm('Stop this process? Files in the worktree will be kept.')) await call('stop', key)
      } else {
        await call('start', id, tab === 'Shell')
        terminals.get(activeKey)?.term.focus()
      }
    }))
  $('#tabs').replaceChildren(...tabs)
  $('#folder').textContent = task.path
  $('#diff').hidden = !changes
  $('#terminals').hidden = changes
  activeKey = changes ? null : key
  if (run && !changes) terminal(key, run.id)
  for (const [k, item] of terminals) item.host.hidden = k !== activeKey
  fitActive()
}

function sidebar() {
  const nav = $('nav')
  nav.replaceChildren()
  const query = $('#search').value.toLowerCase()
  function rows(tasks, cloud) {
    const items = tasks.filter(t => [t.title, t.agent, t.space?.name].join(' ').toLowerCase().includes(query))
    const promoted = task => task.profile || task.character || task.role?.kind === 'agent'
    for (const kept of [true, false]) {
      const group = items.filter(t => !!promoted(t) === kept)
      if (!group.length) continue
      nav.append(node('div', kept ? 'Agents' : 'Tasks', 'group'))
      for (const task of group) {
        const current = task.id === (cloud ? thread.selected?.id : local)
        const row = button('', () => cloud ? remote(task) : select(task), 'row' + (current ? ' active' : ''))
        const phase = cloud ? task.status : state.runs[task.id]?.status || 'stopped'
        const text = node('span')
        const info = cloud ? [machine(task), task.space?.name] :
          [task.agent, status(phase), task.private && 'Private']
        text.append(node('b', task.title), node('small', info.filter(Boolean).join(' · ')))
        if (cloud) text.append(node('small', task.readOnly ? 'Read-only profile' : status(phase)))
        if (kept) row.append(avatar(task.character || task.role?.character || task.profile?.character))
        row.append(text, node('i', undefined, 'dot ' + phase))
        row.title = [task.title, text.lastChild.textContent].join(' · ')
        nav.append(row)
      }
    }
  }
  for (const space of state.spaces) {
    const section = node('div', undefined, 'section')
    const name = node('span', space.name)
    name.title = space.repo
    section.append(name)
    if (!state.cloud.pc) section.append(button(state.cloud.sharing?.[space.id] ? 'Shared' : 'Share', () => panels.share(space)))
    section.append(button('＋', () => compose(space.id)))
    nav.append(section)
    rows(state.tasks.filter(t => t.spaceId === space.id), false)
  }
  if (state.cloud.id) {
    nav.append(node('div', 'Nirux Cloud  ·  ' + state.cloud.alias, 'section'))
    if (state.cloud.error) nav.append(node('p', state.cloud.error))
    rows(state.cloud.rows, true)
  }
}

function waiting() {
  const localTasks = state.tasks.filter(t => state.runs[t.id]?.status === 'needs-you')
  const shared = (state.cloud.rows || []).filter(t => t.status === 'needs-you' && !t.here && !t.readOnly)
  return [...localTasks, ...shared]
}

function render() {
  panels.update()
  sidebar()
  $('#waiting').textContent = waiting().length + ' waiting  ·  Ctrl J'
  const task = state.tasks.find(t => t.id === local)
  $('#welcome').hidden = !!task || !!thread.selected
  $('#work').hidden = !task
  $('#remote').hidden = !thread.selected
  if (task) localPanel(task)
  else activeKey = null
}

async function open() {
  const id = await call('open')
  if (id) compose(id)
}

function compose(id) {
  if (!state.spaces.length) return open()
  const form = $('#compose form')
  form.reset()
  const spaces = form.elements.space
  spaces.replaceChildren(...state.spaces.map(s => new Option(s.name, s.id)))
  spaces.value = id || state.spaces[0].id
  spaces.onchange = form.elements.agent.onchange = form.elements.private.onchange = () => {
    $('#consent').textContent = !form.elements.private.checked && state.cloud.sharing?.[spaces.value] && form.elements.agent.value === 'codex'
      ? 'Shared space · Codex replies will be visible in Nirux Cloud.' : 'Local task · Starts from the current Git commit.'
  }
  spaces.onchange()
  $('#compose').showModal()
}

form('#compose form', async ({ space, title, prompt, agent, private: isPrivate }) => {
  $('#compose').close()
  try {
    const id = await call('create', space, title, prompt, agent, !!isPrivate)
    select(state.tasks.find(t => t.id === id))
  } catch (error) {
    const task = state.tasks.find(t => t.id === state.selected)
    if (task) select(task)
    notice(error.message)
  }
})
$('#new').onclick = () => compose(spaceId)
$('#open').onclick = $('#first').onclick = open
$('#waiting').onclick = () => {
  const tasks = waiting()
  if (!tasks.length) return
  const current = thread.selected?.id || local
  const next = tasks[(tasks.findIndex(t => t.id === current) + 1) % tasks.length]
  if (next.owner) remote(next)
  else select(next)
}
$('#search').oninput = sidebar
$('#search').onkeydown = event => {
  if (event.key === 'Enter') $('nav .row')?.click()
  if (event.key === 'Escape') terminals.get(activeKey)?.term.focus()
}
window.addEventListener('keydown', event => {
  if ($('dialog[open]') || !event.ctrlKey || event.altKey || event.shiftKey) return
  const action = { n: () => compose(spaceId), o: open, p: () => $('#search').focus(),
    j: () => $('#waiting').click() }[event.key.toLowerCase()]
  if (action) { event.preventDefault(); action() }
}, true)

function update(next) {
  if (state?.cloud.id !== next.cloud.id) {
    thread.clear()
    thread.drafts.clear()
  }
  if (next.cloud.pc) {
    for (const key of thread.drafts.keys()) {
      if (!next.cloud.pc.scope?.reply || !next.cloud.rows.some(row => row.id === JSON.parse(key).id))
        thread.drafts.delete(key)
    }
  }
  if (!state) local = next.selected
  state = next
  if (thread.selected && !state.cloud.rows.some(row => row.id === thread.selected.id)) thread.clear()
  render()
  thread.refresh()
}

call('snapshot').then(initial => {
  update(initial)
  api.onState(update)
})
