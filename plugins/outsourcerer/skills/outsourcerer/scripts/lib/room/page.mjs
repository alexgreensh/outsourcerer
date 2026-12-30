import { join, pageConfig, client } from './client.mjs'
import { random, content } from './wire.mjs'

const $ = id => document.getElementById(id)
function node(tag, text = '', cls = '') {
  const el = document.createElement(tag)
  el.textContent = text
  el.className = cls
  return el
}
function button(label, click) {
  const el = node('button', label)
  el.type = 'button'
  el.onclick = click
  return el
}
function warn(message) {
  $('alert').textContent = message
  $('alert').hidden = !message
}
function display(config) {
  const { me, room } = config
  const api = client(config), box = $('text'), log = $('log')
  const messages = new Map(), answers = new Map(), typing = new Map()
  const storage = 'outbox-' + room + '-' + me.name
  const outbox = new Map(JSON.parse(sessionStorage.getItem(storage) || '[]'))
  let online = false, people = [], agents = [], selected = 0, matches = [], lastTyped = 0
  $('chat').hidden = false
  $('title').textContent = document.title = config.name || 'Local room'
  $('self').textContent = 'You’re ' + me.name + ' · Encrypted on this Mac'
  box.focus()

  function scroll(force) {
    if (force || log.scrollHeight - log.scrollTop - log.clientHeight < 180) log.scrollTop = log.scrollHeight
  }
  function row(key, label, cls = '') {
    if (!messages.has(key)) {
      $('welcome').hidden = true
      const el = node('article', '', cls), body = node('p'), note = node('div', '', 'note')
      el.append(node('strong', label), body, note)
      log.append(el)
      messages.set(key, { el, body, note })
    }
    return messages.get(key)
  }
  function save() {
    try { sessionStorage.setItem(storage, JSON.stringify([...outbox])) }
    catch { warn('Storage full. Keep this tab open until your message arrives.') }
  }
  function receipt(id) {
    const line = messages.get(me.name + ':' + id)
    if (line) {
      line.messageState = 'delivered'
      line.note.className = 'note'
      line.note.textContent = 'Delivered'
    }
    if (outbox.delete(id)) save()
  }
  function editDraft(id) {
    if (box.value) return warn('Finish your current draft first.')
    box.value = outbox.get(id)
    outbox.delete(id)
    save()
    const key = me.name + ':' + id
    messages.get(key).el.remove()
    messages.delete(key)
    box.focus()
  }
  async function send(id, text) {
    const line = row(me.name + ':' + id, me.name, 'mine')
    if (line.messageState === 'sending' || line.messageState === 'delivered') return
    line.messageState = 'sending'
    line.body.textContent = text
    line.note.textContent = 'Sending…'
    outbox.set(id, text)
    save()
    scroll(true)
    try {
      if (!online) throw Error('Offline. Will retry.')
      await api.send('chat', { text }, id)
      receipt(id)
    } catch (err) {
      if (!outbox.has(id)) return
      line.messageState = 'failed'
      line.note.className = 'note failed'
      line.note.replaceChildren(node('span', err.status ? err.message : 'Couldn’t send. Saved in this tab. '),
        button('Retry', () => send(id, text)), button('Edit', () => editDraft(id)))
    }
  }
  function showTyping(name, on) {
    clearTimeout(typing.get(name))
    typing.delete(name)
    if (on) typing.set(name, setTimeout(() => showTyping(name, false), 2800))
    $('typing').textContent = typing.size ? [...typing.keys()].join(', ') + ' typing…' : ''
  }
  function mention(name) {
    const start = box.selectionStart
    box.setRangeText('@' + name + '-agent ', start - (box.value.slice(0, start).match(/@[\w-]*$/)?.[0].length || 0), start, 'end')
    box.focus()
    suggestions()
  }
  function suggestions(index = 0) {
    const prefix = box.value.slice(0, box.selectionStart).match(/(?:^|\s)@([\w-]*)$/)
    matches = prefix ? agents.filter(n => (n + '-agent').startsWith(prefix[1].toLowerCase())) : []
    selected = matches.length ? (index + matches.length) % matches.length : 0
    $('suggest').hidden = !matches.length
    $('suggest').replaceChildren(...matches.map((name, i) => {
      const el = button('@' + name + '-agent', () => mention(name))
      if (i === selected) el.className = 'selected'
      return el
    }))
    $('suggest').children[selected]?.scrollIntoView({ block: 'nearest' })
  }
  function roster(list) {
    people = list
    agents = list.filter(p => p.agent).map(p => p.name)
    $('people').replaceChildren(...people.map(p => {
      const live = p.state === 'online'
      const el = node('div', '', 'person')
      el.append(node('b', (live ? '● ' : '○ ') + p.name, live ? 'online' : ''), node('span', live ? ' Online' : ' Away'))
      if (p.agent) el.append(button('@' + p.name + '-agent', () => mention(p.name)))
      else el.append(node('span', ' · Agent offline'))
      return el
    }))
    suggestions()
  }
  function question(key, name, state, text) {
    const id = key + '/' + name
    const line = row(id, '@' + name + '-agent · ' + name + '’s agent', 'agent')
    clearTimeout(answers.get(id))
    line.note.textContent = ({ asked: 'Asked', accepted: 'Accepted', answering: 'Answering…',
      answered: 'Answered', declined: 'Declined', cancelled: 'Cancelled', 'no-answer': 'No answer' })[state]
    line.body.textContent = text || ''
    if (['asked','accepted','answering'].includes(state)) {
      // Leave time for the 30-second Claude deadline and delivery of the final state.
      answers.set(id, setTimeout(() => question(key, name, 'no-answer'), 35000))
    } else answers.delete(id)
  }
  function receive(item) {
    if (item.rejected) return warn('Skipped an invalid message.')
    if (item.people) return roster(item.people)
    const { kind, from, id, text } = item
    if (kind === 'typing') {
      if (from !== me.name) showTyping(from, item.on)
      return
    }
    const atEnd = log.scrollHeight - log.scrollTop - log.clientHeight < 100
    if (kind === 'chat') {
      showTyping(from, false)
      const key = from + ':' + id
      const line = row(key, from, from === me.name ? 'mine' : '')
      line.body.textContent = text
      if (from === me.name) receipt(id)
      for (const p of people) {
        if (new RegExp('(?:^|\\s)@' + p.name + '-agent(?=$|[\\s,.:!?])', 'i').test(text))
          question(key, p.name, p.agent ? 'asked' : 'no-answer', p.agent ? '' : 'Agent offline.')
      }
    } else question(item.question, from, item.questionState, text)
    scroll(atEnd)
  }
  function status(value) {
    const wasOnline = online
    online = value === 'online'
    $('status').textContent = online ? '● Live' : value === 'offline' ? 'Offline · Reconnecting…' : 'Room ' + value
    $('status').className = online ? 'live' : ''
    if (online && !wasOnline) for (const [id, text] of outbox) void send(id, text)
    if (!online) {
      roster([])
      box.disabled = $('submit').disabled = value !== 'offline'
    }
  }
  box.oninput = () => {
    suggestions()
    if (online && Date.now() - lastTyped > 900) {
      lastTyped = Date.now()
      api.send('typing', { on: !!box.value }).catch(() => {})
    }
  }
  box.onkeydown = e => {
    if (e.isComposing) return
    if (matches.length && ['ArrowUp','ArrowDown','Tab','Enter','Escape'].includes(e.key)) {
      e.preventDefault()
      if (e.key === 'Escape') {
        matches = []
        $('suggest').hidden = true
      } else if (e.key === 'Tab' || e.key === 'Enter') mention(matches[selected])
      else suggestions(selected + (e.key === 'ArrowUp' ? -1 : 1))
    } else if (e.key === 'Enter' && !e.shiftKey) {
      e.preventDefault()
      $('compose').requestSubmit()
    }
  }
  $('compose').onsubmit = e => {
    e.preventDefault()
    const text = box.value.trim()
    try { content({ text }, 'chat') } catch (err) { return warn(err.message) }
    warn('')
    box.value = ''
    suggestions()
    box.focus()
    void send(random(16), text)
  }
  window.addEventListener('pagehide', () => api.close())
  window.addEventListener('pageshow', e => { if (e.persisted) location.reload() })
  void api.run(receive, status)
}
async function boot() {
  const { origin, hash, pathname, href } = location
  history.replaceState(null, '', '/')
  function start(config) {
    sessionStorage.setItem('member', JSON.stringify(config))
    $('join').hidden = true
    display(config)
  }
  if (pathname === '/join') {
    $('status').textContent = 'Private invite'
    $('join').hidden = false
    $('name').focus()
    $('join').onsubmit = async e => {
      e.preventDefault()
      const submit = $('join').querySelector('button')
      submit.disabled = true
      try { warn(''); start(await join(href, $('name').value)) }
      catch (err) { warn(err.message); submit.disabled = false }
    }
  } else if (hash) start(await pageConfig(origin, hash.slice(1)))
  else {
    const saved = JSON.parse(sessionStorage.getItem('member'))
    if (!saved || saved.origin !== origin) throw Error('Open your private room link again.')
    start(saved)
  }
}
boot().catch(err => warn(err.message))
