import { $, node, button, heading, call, machine, notice } from './components.mjs'

function timeline(entries) {
  const messages = []
  const receipts = new Map()
  const delivered = new Set()
  for (const { type, data } of entries) {
    if (type === 'direct.receipt') receipts.set(data.id, data.state)
    if (type === 'wait.closed' && data.by) delivered.add(data.by)
  }
  for (const { type, data, seq } of entries) {
    if (type === 'steps' && Array.isArray(data.steps)) {
      const details = node('details')
      details.append(node('summary', data.steps.length + ' steps'),
        data.steps.map(s => s.text || [s.tool, s.target].join(' ')).join('\n'))
      messages.push(details)
      continue
    }
    const direct = type === 'direct.message'
    const permission = type === 'permission.requested'
    if (type !== 'message' && !permission && !direct && type !== 'permission.answered') continue
    const user = direct || data.from === 'user' || type === 'permission.answered'
    let label = user ? 'You' : 'Agent'
    if (data.answers || type === 'permission.answered') label += delivered.has(seq) ? ' · delivered' : ' · recorded'
    if (direct) label = 'iPhone · ' + (receipts.get(data.id) || 'recorded')
    if (permission) label = 'Permission · ' + data.tool
    const message = node('section', undefined, user ? 'user' : '')
    message.append(node('b', label), String(data.text ?? data.summary ?? (data.allow ? 'Allow' : 'Deny')))
    if (data.images?.length) message.append(node('small', ' · ' + data.images.length + ' attached images'))
    messages.push(message)
  }
  return messages
}

export class Thread {
  drafts = new Map()

  clear() {
    this.selected = null
    this.destination = null
    $('#remoteHead').replaceChildren()
    $('article').replaceChildren()
    $('#answer').replaceChildren()
  }

  select(connection, row) {
    this.clear()
    this.selected = { connection, id: row.id, binding: row.binding, readOnly: row.readOnly }
    heading('#remoteHead', row.profile?.character || row.role?.character, row.title,
      [machine(row), row.space?.name, row.agent].filter(Boolean).join('   /   '))
    if (row.readOnly) $('article').append(node('p', 'Read-only profile. No verified thread is available.'))
    else this.refresh()
  }

  reconcile(rows, reply) {
    const bindings = new Set(rows.map(row => row.binding))
    if (this.selected && !bindings.has(this.selected.binding)) this.clear()
    for (const [key, draft] of this.drafts) {
      if (!reply || !bindings.has(draft.binding)) this.drafts.delete(key)
    }
  }

  async refresh() {
    const selection = this.selected
    if (!selection || selection.readOnly || selection.loading) return
    selection.loading = true
    try {
      const result = await call('read', selection.connection, selection.id)
      if (selection !== this.selected) return
      if (selection.binding !== result.task.binding) {
        this.drafts.delete(this.destination)
        this.clear()
        return
      }
      const { entries, destination } = result
      const article = $('article')
      if (selection.seq !== entries.length) {
        const follow = article.scrollHeight - article.scrollTop - article.clientHeight < 60
        article.replaceChildren(...timeline(entries))
        if (follow) article.scrollTop = article.scrollHeight
        selection.seq = entries.length
      }
      if (this.destination !== destination || !$('#answer').childElementCount)
        this.compose(selection, destination)
    } catch (error) {
      if (selection !== this.selected) return
      this.destination = null
      selection.seq = undefined
      $('article').replaceChildren(node('p', error.message))
      $('#answer').replaceChildren()
    } finally {
      selection.loading = false
    }
  }

  compose(selection, destination) {
    this.destination = destination
    const box = $('#answer')
    if (!destination) {
      box.replaceChildren(node('p', 'Read only · No open request for this desktop.'))
      return
    }
    const { permission, wait } = JSON.parse(destination)
    const draft = this.drafts.get(destination) || { text: '', binding: selection.binding }
    this.drafts.set(destination, draft)
    const send = async allow => {
      if (draft.busy || selection !== this.selected || this.destination !== destination) return
      if (permission && !confirm((allow ? 'Allow' : 'Deny') + ' the selected permission request?')) return
      draft.busy = true
      draft.key ??= crypto.randomUUID()
      for (const child of box.children) child.disabled = true
      try {
        await call('reply', selection.connection, selection.id, destination, draft.key, draft.text, allow)
        this.drafts.delete(destination)
        if (selection === this.selected && destination === this.destination) {
          this.destination = null
          box.replaceChildren(node('p', 'Recorded. Waiting for the session…'))
        }
      } catch (error) {
        notice(error.message + ' Check the thread before retrying.')
      } finally {
        draft.busy = false
        if (selection === this.selected && destination === this.destination)
          for (const child of box.children) child.disabled = false
        await this.refresh()
      }
    }
    if (permission) {
      box.replaceChildren(node('span', 'Permission requested'), button('Deny', () => send(false)),
        button('Allow', () => send(true), 'primary'))
    } else {
      const text = node('textarea')
      text.rows = 2
      text.placeholder = wait ? 'Reply to this request…' : 'Message the Cloud agent…'
      text.value = draft.text
      text.oninput = () => { draft.text = text.value; delete draft.key }
      text.onkeydown = event => { if (event.ctrlKey && event.key === 'Enter') send() }
      box.replaceChildren(text, button('Send', () => send(), 'primary'))
    }
  }
}
