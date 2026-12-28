import { local, events, fail } from './http.mjs'
import { checkName, verify } from './wire.mjs'

// This process has public verification keys and stream tickets only. No page, invite or key service.
export function createRelay(origin, room, audit = () => {}, idleMs = 12 * 60 * 60 * 1000) {
  if (!Number.isInteger(idleMs) || idleMs < 1 || idleMs > 2147483647) throw Error('Invalid room idle time.')
  const members = new Map(), tickets = new Map(), history = [], receipts = new Map()
  let epoch = 1
  let roomState = 'idle', timer = setTimeout(expire, idleMs)
  function expire() {
    command('close')
    server.closeAllConnections()
  }
  function admit({ name, verify, page, agent }) {
    checkName(name)
    if (members.has(name)) fail(409, 'Name taken.')
    const member = { name, verify, offset: history.length, streams: new Map(), times: [] }
    member.memberState = 'joined'
    members.set(name, member)
    tickets.set(page, { member, role: 'page' })
    tickets.set(agent, { member, role: 'agent' })
    presence()
    return history.length
  }
  function broadcast(event) {
    for (const m of members.values()) for (const s of m.streams.values()) s.send(event)
  }
  function presence(changed) {
    if (roomState === 'closed') return
    if (changed && !changed.retired) {
      if (changed.streams.size) changed.memberState = 'online'
      else changed.memberState = 'away'
    }
    const connected = [...members.values()].some(m => m.streams.size)
    if (connected && roomState === 'idle') {
      clearTimeout(timer)
      roomState = 'connected'
    } else if (!connected && roomState === 'connected') {
      roomState = 'idle'
      timer = setTimeout(expire, idleMs)
    }
    const people = [...members.values()].filter(m => !m.retired).map(m => ({
      name: m.name, state: m.memberState, agent: [...m.streams.values()].some(s => s.role === 'agent')
    }))
    broadcast({ people, epoch, head: history.length })
  }
  function retire({ name, reason }) {
    const member = members.get(name)
    if (!member || member.retired) fail(404, 'Unknown member.')
    if (reason === 'left') member.memberState = 'left'
    else member.memberState = 'removed'
    member.retired = true
    epoch++
    for (const [ticket, entry] of tickets) if (entry.member === member) tickets.delete(ticket)
    for (const [res, s] of member.streams) {
      s.send({ end: member.memberState })
      res.end()
    }
    member.streams.clear()
    presence()
    return epoch
  }
  function subscribe(member, role, cursor, res) {
    if (!Number.isSafeInteger(cursor) || cursor < member.offset || cursor > history.length) fail(400, 'Invalid cursor.')
    if (member.streams.size >= 12) fail(429, 'Too many open pages.')
    if (role === 'agent' && [...member.streams.values()].some(s => s.role === role))
      fail(409, 'Already listening.')
    const send = events(res)
    let draining = false
    function flush() {
      if (draining) return
      while (cursor < history.length && !res.destroyed && !res.writableEnded) {
        if (res.writableNeedDrain) {
          draining = true
          res.once('drain', () => { draining = false; flush() })
          return
        }
        send(history[cursor++])
      }
    }
    member.streams.set(res, { role, send, flush })
    res.on('close', () => {
      if (member.streams.delete(res)) presence(member)
    })
    presence(member)
    flush()
  }
  async function publish(member, role, packet) {
    if (packet.from !== member.name || (packet.kind === 'agent') !== (role === 'agent'))
      fail(403, 'Wrong sender.')
    await verify(packet, member.verify, room)
    // A retire can land while WebCrypto is verifying the signature.
    if (member.retired) fail(403, 'Membership ended.')
    const key = member.name + ':' + packet.id
    if (receipts.has(key)) return { seq: receipts.get(key) }
    if (packet.epoch !== epoch) fail(409, 'Refresh room keys.')
    const now = Date.now()
    member.times = member.times.filter(t => now - t < 60000)
    if (member.times.length >= 180) fail(429, 'Slow down and retry in a minute.')
    member.times.push(now)
    if (packet.kind === 'typing') {
      broadcast({ packet })
      return {}
    }
    if (history.length >= 10000) fail(429, 'Room full. Open another room.')
    const seq = history.length + 1
    receipts.set(key, seq)
    history.push({ packet, seq })
    for (const m of members.values()) for (const s of m.streams.values()) s.flush()
    return { seq }
  }
  const server = local((url, ticket, data, res) => {
    audit({ url, ticket, data })
    const entry = tickets.get(ticket)
    if (!entry) fail(403, 'Membership ended.')
    const match = /^\/events\?after=(\d+)$/.exec(url)
    if (match && !data) return subscribe(entry.member, entry.role, Number(match[1]), res)
    if (url === '/post' && data) return publish(entry.member, entry.role, data)
    fail(404, 'Unknown room route.')
  }, origin)
  function command(action, args) {
    audit({ action, args })
    if (action === 'admit') return admit(args)
    if (action === 'retire') return retire(args)
    if (action === 'close') {
      roomState = 'closed'
      clearTimeout(timer)
      broadcast({ end: 'closed' })
      for (const m of members.values()) for (const res of m.streams.keys()) res.end()
      server.close()
      return true
    }
    fail(400, 'Unknown action.')
  }
  return { server, command, history, members, receipts, tickets }
}
