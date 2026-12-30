import { scan, random } from './wire.mjs'
import { Refusal } from './claude.mjs'

export const hourlyLimit = 20

export const mention = (text, name) => new RegExp('(?:^|\\s)@' + name + '-agent(?=$|[\\s,.:!?])', 'i').test(text)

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
export function listener(name, client, engine, limitMs = engine.limitMs ?? 10000) {
  const state = observe({ turns: 0 }, { kind: 'chat' })
  let initialHead, running, closed = false
  const budget = [], recent = []
  async function answer(item, history) {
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
    while (budget.length && budget[0] <= now - 3600000) budget.shift()
    if (running || state.agentState === 'quiet' || budget.length >= hourlyLimit) {
      if (item.kind === 'chat') await emit({ questionState: 'declined', text: 'Busy or at my limit. Ask later.' })
      return
    }
    const controller = new AbortController()
    running = controller
    const timer = setTimeout(() => controller.abort(), limitMs)
    try {
      budget.push(now)
      await emit({ questionState: 'accepted' })
      const signal = controller.signal
      signal.throwIfAborted()
      const result = await Promise.race([engine(item.text, signal, { from: item.from, history }), new Promise((_, reject) => {
        signal.addEventListener('abort', () => reject(Error('Stopped')), { once: true })
        signal.throwIfAborted()
      })])
      clearTimeout(timer)
      if (typeof result !== 'string' || !result.trim()) throw Error('No answer')
      let answerText
      try {
        scan(result)
        answerText = engine.format ? scan(engine.format(result)) : result
      } catch {
        await emit({ questionState: 'declined', text: 'Possible secret in the answer.' })
        return
      }
      if (!answerText.trim()) throw Error('No answer')
      const chars = [...answerText].slice(0, 1200)
      for (let i = 0; i < chars.length; i += 100) {
        signal.throwIfAborted()
        const text = chars.slice(0, i + 100).join('')
        await emit({ questionState: 'answering', text })
        await new Promise(resolve => setTimeout(resolve, 65))
      }
      signal.throwIfAborted()
      await emit({ questionState: 'answered', text: chars.join('') })
    } catch (err) {
      if (closed) await emit({ questionState: 'cancelled' })
      else if (err instanceof Refusal) await emit({ questionState: 'declined', text: err.message })
      else await emit({ questionState: 'no-answer' })
    } finally {
      clearTimeout(timer)
      running = null
    }
  }
  const tasks = new Set()
  function receive(item) {
    if (item.people) initialHead ??= item.head
    if (!item.seq || closed) return
    observe(state, item)
    engine.observe?.(item)
    if (item.kind !== 'chat' && item.questionState !== 'answered') return
    const history = recent.slice()
    recent.push({ from: item.from, kind: item.kind, text: item.text })
    if (recent.length > 6) recent.shift()
    if (item.seq <= initialHead || item.from === name && item.kind === 'agent' || !mention(item.text, name)) return
    const task = answer(item, history).catch(() => {}).finally(() => tasks.delete(task))
    tasks.add(task)
  }
  async function stop() {
    closed = true
    state.agentState = 'stopped'
    running?.abort()
    await Promise.allSettled([...tasks])
    client.close()
  }
  return { receive, state, stop }
}
