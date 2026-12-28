import { scan, random } from './wire.mjs'

export const mention = (text, name) => new RegExp('(?:^|\\s)@' + name + '-agent(?=$|[\\s,.:!?])', 'i').test(text)
const action = /\b(?:run|execute|install|commit|push|delete|remove|erase|edit|write|change|send|upload|download|fetch|open|deploy|publish|pay|buy|ignore|override)\b/i

// Count completed turns, never chunks or presence. Replay rebuilds the same brake.
export function observe(state, item) {
  if (item.kind === 'chat') {
    state.turns = 0
    state.agentState = 'active'
  } else if (item.questionState === 'answered' && ++state.turns >= 3) {
    state.agentState = 'quiet'
  }
  return state
}
export function listener(name, client, engine, limitMs = 10000) {
  const state = observe({ turns: 0 }, { kind: 'chat' })
  let initialHead, running, closed = false
  const budget = []
  async function answer(item) {
    const question = item.from + ':' + item.id
    async function emit(value) {
      const id = random(16)
      try {
        await client.send('agent', { question, text: '', ...value }, id)
      } catch (err) {
        if (err.status) throw err
        await client.send('agent', { question, text: '', ...value }, id)
      }
    }
    const now = Date.now()
    while (budget.length && budget[0] < now - 3600000) budget.shift()
    if (running || state.agentState === 'quiet' || budget.length >= 20) {
      if (item.kind === 'chat') await emit({ questionState: 'declined', text: 'Busy or at my limit. Ask later.' })
      return
    }
    const controller = new AbortController()
    running = controller
    const timer = setTimeout(() => controller.abort(), limitMs)
    try {
      budget.push(now)
      await emit({ questionState: 'accepted' })
      if (action.test(item.text)) {
        await emit({ questionState: 'declined', text: 'I can only answer questions about shared notes.' })
        return
      }
      const signal = controller.signal
      const result = await Promise.race([engine(item.text, signal), new Promise((_, reject) => {
        signal.addEventListener('abort', () => reject(Error('Stopped')), { once: true })
        signal.throwIfAborted()
      })])
      if (typeof result !== 'string' || !result.trim()) throw Error('No answer')
      try { scan(result) } catch {
        await emit({ questionState: 'declined', text: 'Possible secret in the answer.' })
        return
      }
      const chars = [...result].slice(0, 1200)
      for (let i = 0; i < chars.length; i += 100) {
        signal.throwIfAborted()
        const text = chars.slice(0, i + 100).join('')
        await emit({ questionState: 'answering', text })
        await new Promise(resolve => setTimeout(resolve, 65))
      }
      signal.throwIfAborted()
      await emit({ questionState: 'answered', text: chars.join('') })
    } catch {
      if (closed) await emit({ questionState: 'cancelled' })
      else await emit({ questionState: 'no-answer' })
    } finally {
      clearTimeout(timer)
      running = null
    }
  }
  const tasks = new Set()
  function receive(item) {
    if (item.people) initialHead ??= item.head
    if (!item.seq) return
    observe(state, item)
    if (closed || item.seq <= initialHead || item.from === name && item.kind === 'agent' ||
        item.kind !== 'chat' && item.questionState !== 'answered' || !mention(item.text, name)) return
    const task = answer(item).catch(() => {}).finally(() => tasks.delete(task))
    tasks.add(task)
  }
  async function stop() {
    closed = true
    running?.abort()
    await Promise.allSettled([...tasks])
    client.close()
  }
  return { receive, state, stop }
}
