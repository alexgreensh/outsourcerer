import { fork } from 'node:child_process'
import { readFile } from 'node:fs/promises'
import { rmSync } from 'node:fs'
import { join } from 'node:path'
import { local, listen, fail } from './http.mjs'
import { checkName, random, valid } from './wire.mjs'

function startRelay(onExit) {
  const child = fork(new URL('./relay-process.mjs', import.meta.url), [], {
    env: {}, execArgv: [], stdio: ['ignore','ignore','ignore','ipc']
  })
  const pending = new Map()
  child.on('exit', () => {
    for (const job of pending.values()) job.reject(Error('Relay stopped.'))
    onExit()
  })
  child.on('message', ({ id, error, value }) => {
    const task = pending.get(id)
    pending.delete(id)
    if (error) task.reject(Error('Relay refused request.'))
    else task.resolve(value)
  })
  return (action, args) => new Promise((resolve, reject) => {
    const id = random()
    pending.set(id, { resolve, reject })
    child.send({ id, action, args })
  })
}

export async function host({ name, owner, admin, idleMs }, relayFactory = startRelay) {
  checkName(name)
  const invites = new Map(), members = new Map(), sessions = new Map()
  const keys = { 1: random() }
  let epoch = 1, closed = false, serial = Promise.resolve(), relay
  const server = local((path, token, data, res) => {
    if (!data) return render(path, res)
    // Serialize single-use redemption, rotation and key reads across IPC awaits.
    const work = serial.then(() => handle(path, token, data))
    serial = work.catch(() => {})
    return work
  })
  const { origin, room } = await listen(server)
  const command = relayFactory(() => {
    if (!closed) {
      closed = true
      server.close()
      server.closeAllConnections()
    }
  })
  relay = await command('start', { origin, room, idleMs })
  await register(owner)

  async function register({ name, verify, auth }) {
    checkName(name)
    if (members.has(name) || sessions.has(auth)) fail(409, 'Choose another member name.')
    if (members.size >= 32) fail(409, 'Room full.')
    const page = random(), agent = random()
    const offset = await command('admit', { name, verify, page, agent })
    members.set(name, verify)
    sessions.set(auth, { name, page, agent, offset, first: epoch })
  }
  function withdraw(invite) {
    if (invite.inviteState === 'open') invite.inviteState = 'withdrawn'
  }
  async function redeem(token, data) {
    const invite = invites.get(token)
    if (!invite) fail(403, 'Invalid invite.')
    if (invite.inviteState === 'open' && Date.now() >= invite.expires) invite.inviteState = 'expired'
    if (invite.inviteState !== 'open') fail(403, 'Invite ' + invite.inviteState + '.')
    if (typeof data.auth !== 'string' || !/^[\w-]{43}$/.test(data.auth) || !await valid(data.verify,
      ['join', origin, token, data.name, data.auth], data.signature)) fail(403, 'Invalid proof.')
    await register(data)
    invite.inviteState = 'used'
    return { name, room, hostPid: process.pid }
  }
  async function handle(path, token, data) {
    if (closed) fail(410, 'Room closed.')
    if (path === '/join') return redeem(token, data)
    if (path === '/page') {
      const s = sessions.get(token)
      if (!s) fail(403, 'Membership ended.')
      // Only the fragment holds the decryption key. Keep one pending envelope per member.
      const { hash, iv, body } = data
      if (![hash, iv, body].every(v => typeof v === 'string' && /^[\w-]+$/.test(v))) fail(400, 'Invalid page code.')
      s.pending = { hash, iv, body, expires: Date.now() + 60000 }
      return {}
    }
    if (path === '/redeem') {
      const s = [...sessions.values()].find(s => s.pending && s.pending.hash === token)
      const pending = s?.pending
      if (s) delete s.pending
      if (!pending || Date.now() >= pending.expires) fail(403, 'Page link expired or used. Open the room again.')
      return { iv: pending.iv, body: pending.body }
    }
    if (path === '/keys') {
      const s = sessions.get(token)
      if (!s || data.room !== room) fail(403, 'Membership ended.')
      return { room, name, epoch, relay, offset: s.offset, page: s.page, agent: s.agent,
        members: Object.fromEntries(members),
        keys: Object.fromEntries(Object.entries(keys).filter(([n]) => Number(n) >= s.first)) }
    }
    if (path === '/leave' || path === '/remove') {
      if (path === '/remove' && token !== admin) fail(403, 'Owner only.')
      const entry = path === '/leave' ? [token, sessions.get(token)] :
        [...sessions.entries()].find(([, s]) => s.name === data.name)
      if (!entry?.[1]) fail(403, 'Unknown member.')
      const target = entry[1].name
      if (target === owner.name) fail(409, 'Use room close to end your room.')
      epoch = await command('retire', { name: target, reason: path === '/leave' ? 'left' : 'removed' })
      sessions.delete(entry[0])
      keys[epoch] = random()
      invites.forEach(withdraw)
      return { epoch }
    }
    if (token !== admin) fail(403, 'Owner only.')
    if (path === '/invite') {
      if (!Number.isInteger(data.ttl) || data.ttl < 1 || data.ttl > 3600 ||
          !/^[\w-]{43}$/.test(data.hash) || invites.has(data.hash)) fail(400, 'Use a lifetime of 1 to 3600 seconds.')
      const invite = { expires: Date.now() + data.ttl * 1000 }
      invite.inviteState = 'open'
      invites.set(data.hash, invite)
      return { expires: invite.expires }
    }
    if (path === '/withdraw') {
      const invite = invites.get(data.hash)
      if (!invite || invite.inviteState !== 'open') fail(409, 'No open invite.')
      withdraw(invite)
      return {}
    }
    if (path === '/close') {
      closed = true
      await command('close', {})
      server.close()
      return {}
    }
    fail(404, 'Unknown command.')
  }
  async function render(path, res) {
    const file = ['/', '/join'].includes(path) ? 'page.html' : path.slice(1)
    if (!['page.html','page.mjs','wire.mjs','transport.mjs','client.mjs','room.css'].includes(file))
      fail(404, 'Unknown page.')
    const body = await readFile(new URL(file, import.meta.url))
    const mime = file.endsWith('.mjs') ? 'text/javascript' : file.endsWith('.css') ? 'text/css' : 'text/html'
    res.setHeader('Content-Security-Policy', "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self' " +
      relay.origin + "; frame-ancestors 'none'; base-uri 'none'; form-action 'none'; object-src 'none'")
    res.writeHead(200, { 'Content-Type': mime + '; charset=utf-8' }).end(body)
  }
  return { origin, server, room }
}

// The detached owner service receives only the public identity and a hashed credential.
if (process.send && process.argv[2] === '--host') {
  process.once('message', async config => {
    try {
      const { origin, room, server } = await host(config)
      if (config.root) server.once('close', () => rmSync(join(config.root, room + '.json'), { force: true }))
      process.send({ origin, room }, () => process.disconnect())
    } catch {
      process.exit(1)
    }
  })
}
