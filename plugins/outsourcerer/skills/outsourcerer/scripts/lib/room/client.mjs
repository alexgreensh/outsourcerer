import { encode, decode, random, proof, identity, sign, seal, unseal } from './wire.mjs'
import { post, stream, endpoint } from './transport.mjs'

export function pageLink(config) {
  const { me, room, origin, name } = config
  return endpoint(origin) + '/#' + encode(new TextEncoder().encode(JSON.stringify({ me, room, name })))
}
export function pageConfig(origin, fragment) {
  const { me, room, name } = JSON.parse(new TextDecoder().decode(decode(fragment)))
  return { me, room, name, origin: endpoint(origin) }
}
export async function invite(config, ttl) {
  const key = random()
  await post(config.origin, '/invite', config.admin, { hash: await proof(key), ttl })
  return config.origin + '/join#' + key
}
export function inviteParts(link) {
  const url = new URL(link)
  if (link !== url.origin + '/join' + url.hash || !/^#[\w-]{43}$/.test(url.hash)) throw Error('Invalid invite link.')
  return { origin: endpoint(url.origin), key: url.hash.slice(1) }
}
export async function join(link, name) {
  const { origin, key } = inviteParts(link)
  const token = await proof(key), me = await identity(name), auth = await proof(me.secret)
  const signature = await sign(me.sign, ['join', origin, token, name, auth])
  const info = await post(origin, '/join', token, { name, auth, verify: me.verify, signature })
  return { ...info, origin, me }
}

export function client(config, role = 'page') {
  const { me, origin, room } = config
  let keys, cursor, ended = false, refresh
  const stop = new AbortController()
  async function sync() {
    if (!refresh) refresh = (async () => {
      const next = await post(origin, '/keys', await proof(me.secret), { room })
      if (next.room !== room || next.members[me.name] !== me.verify) throw Error('Wrong room.')
      keys = next
      cursor ??= next.offset
      return keys
    })().finally(() => { refresh = null })
    return refresh
  }
  async function send(kind, value, id = random(16)) {
    if (!keys) await sync()
    for (let attempt = 0; ; attempt++) {
      if (ended) throw Error('Room ended.')
      const snapshot = keys
      const packet = await seal(me, snapshot, kind, value, id)
      try {
        return await post(snapshot.relay, '/post', snapshot[role], packet)
      } catch (err) {
        if (err.status !== 409 || attempt > 1) throw err
        await sync()
      }
    }
  }
  function close() {
    ended = true
    stop.abort()
  }
  async function run(event, status) {
    let delay = 200
    while (!ended) {
      try {
        await sync()
        await stream(keys.relay, keys[role], cursor, stop.signal, async item => {
          if (ended) return
          if (item.end) {
            close()
            status(item.end)
          } else if (item.people) {
            if (keys.epoch < item.epoch || item.people.some(m => !Object.hasOwn(keys.members, m.name))) await sync()
            delay = 200
            await event(item)
            status('online')
          } else {
            if (item.seq && item.seq <= cursor) return
            if (item.seq && item.seq !== cursor + 1) throw Error('Gap in room history.')
            const p = item.packet
            if (keys.epoch < p.epoch || !Object.hasOwn(keys.members, p.from)) await sync()
            // A concurrent refresh may have started before admission or rotation.
            if (keys.epoch < p.epoch || !Object.hasOwn(keys.members, p.from)) throw Error('Waiting for room keys.')
            let value
            try { value = await unseal(p, keys) } catch {
              // A signed but invalid payload must not trap every reader on this sequence.
              if (item.seq) cursor = item.seq
              await event({ rejected: true })
              return
            }
            await event({ ...value, from: p.from, kind: p.kind, id: p.id, seq: item.seq })
            if (item.seq) cursor = item.seq
          }
        })
      } catch (err) {
        if ([403,409,410].includes(err.status) || err.cause?.code === 'ECONNREFUSED') {
          close()
          status(err.status === 409 ? 'already listening' : 'ended')
        }
      }
      if (!ended) {
        status('offline')
        await new Promise(resolve => setTimeout(resolve, delay))
        delay = Math.min(3000, delay * 2)
      }
    }
  }
  return { sync, send, run, close, get cursor() { return cursor } }
}
