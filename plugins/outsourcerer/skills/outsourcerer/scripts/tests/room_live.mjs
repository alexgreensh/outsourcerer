import assert from 'node:assert/strict'
import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs'
import { setTimeout as sleep } from 'node:timers/promises'
import { client, invite, join, pageConfig, pageLink } from '../lib/room/client.mjs'
import { host } from '../lib/room/host.mjs'
import { listen } from '../lib/room/http.mjs'
import { createRelay } from '../lib/room/relay.mjs'
import { identity, random, proof, seal, unseal, decode, encode } from '../lib/room/wire.mjs'
import { post } from '../lib/room/transport.mjs'
import { listener } from '../lib/room/agent.mjs'
import { engine } from '../lib/room/notes.mjs'

const root = process.argv[2]
const pass = label => console.log('PASS: ' + label)
const until = async (condition, label, limit = 3000) => {
  const end = Date.now() + limit
  while (!condition()) {
    if (Date.now() >= end) assert.fail('Timed out waiting for ' + label)
    await sleep(10)
  }
}
const watchdog = setTimeout(() => { console.error('Room test timed out'); process.exit(1) }, 30000)
watchdog.unref()
const share = root + '/share'
mkdirSync(share)
writeFileSync(share + '/overview.md', 'The ferry leaves at noon.\nBikes are welcome.')
writeFileSync(root + '/outside.txt', 'Invisible oranges')
symlinkSync(root + '/outside.txt', share + '/link.txt')
const secret = 'sk-' + 'A'.repeat(28)
writeFileSync(share + '/unsafe.txt', 'Lemons ' + secret)
assert.throws(() => engine('shell', [share]), /cannot/)
assert.throws(() => engine('notes', []), /Choose/)
const search = engine('notes', [share])
const query = q => search('@sky-agent ' + q, AbortSignal.timeout(2000))
assert.match(await query('When is the ferry?'), /noon/)
assert.match(await query('oranges lemons'), /no match/)
pass('real notes worker only answers from selected text, skips symlinks and secrets')

// Run the production relay behind an instrumented boundary. Capture every IPC payload,
// HTTP request and stored record, including credentials, rather than sampling chat packets.
const received = []
let relay
function tappedRelay() {
  return async (action, args) => {
    if (action === 'start') {
      received.push({ action, args })
      relay = createRelay(args.origin, args.room, data => received.push(data))
      relay.server.prependListener('request', req => {
        received.push([req.method, req.url, req.rawHeaders])
        req.on('data', chunk => received.push(chunk.toString()))
      })
      return listen(relay.server)
    }
    return relay.command(action, args)
  }
}
const me = await identity('ash'), admin = random()
const owner = { name: me.name, verify: me.verify, auth: await proof(me.secret) }
const { origin, server, room } = await host({ name: 'demo', owner, admin }, tappedRelay)
const ash = { origin, admin, me, room, name: 'demo' }
const clients = [], tasks = []
function connect(config, role = 'page', receive) {
  const c = client(config, role)
  clients.push(c)
  const history = [], statuses = []
  const stream = { c, history, statuses, people: [], has: text => history.some(x => x.text === text) }
  tasks.push(c.run(item => {
    if (item.people) stream.people = item.people
    else history.push(item)
    receive?.(item)
  }, state => statuses.push(state)))
  return stream
}
try {
  assert.deepEqual(pageConfig(origin, new URL(pageLink(ash)).hash.slice(1)).me, me)
  const page = await fetch(origin)
  assert.match(page.headers.get('Content-Security-Policy'), /default-src 'none'/)
  assert.match(page.headers.get('Content-Security-Policy'), /frame-ancestors 'none'/)
  assert.equal((await fetch(origin + '/host.mjs')).status, 404)
  assert.equal((await fetch(origin, { headers: { Origin: 'https://other.invalid' } })).status, 403)
  const expired = await invite(ash, 1)
  const withdrawn = await invite(ash, 60)
  await post(origin, '/withdraw', admin, { hash: await proof(new URL(withdrawn).hash.slice(1)) })
  await assert.rejects(join(withdrawn, 'fox'), /withdrawn/)
  const link = await invite(ash, 60)
  const sky = await join(link, 'sky')
  await assert.rejects(join(link, 'fox'), /used/)
  const race = await invite(ash, 60)
  const parallel = await Promise.allSettled([join(race, 'owl'), join(race, 'fox')])
  assert.equal(parallel.filter(r => r.status === 'fulfilled').length, 1)
  await sleep(1050)
  await assert.rejects(join(expired, 'bat'), /expired/)
  pass('single redemption even in a race, expiry, withdrawal, origin and static route controls')

  const a = connect(ash), b = connect(sky)
  await until(() => [a,b].every(s => s.people.filter(m => m.state === 'online').length === 2), 'presence')
  const id = random(16), sample = '<script>alert("silver-birch-731")</script>'
  const before = Date.now()
  await a.c.send('typing', { on: true })
  const seq = await a.c.send('chat', { text: sample }, id)
  await until(() => a.has(sample) && b.has(sample) && b.history.some(i => i.kind === 'typing' && i.on), 'live messages')
  assert.ok(Date.now() - before < 1000)
  assert.deepEqual(await a.c.send('chat', { text: sample }, id), seq)
  assert.equal(relay.history.length, 1)
  assert.equal(b.history.filter(i => i.id === id).length, 1)
  assert.equal(b.history.find(x => x.id === id).text, sample)
  const pageCode = readFileSync(new URL('../lib/room/page.mjs', import.meta.url), 'utf8')
  assert.match(pageCode, /line\.body\.textContent = text/)
  assert.doesNotMatch(pageCode, /innerHTML|insertAdjacentHTML|document\.write|outerHTML/)
  pass('live pages, typing, text-only script tags and retry with same id')

  for (const res of relay.members.get('sky').streams.keys()) res.destroy()
  await until(() => b.statuses.includes('offline'), 'broken connection')
  const missed = 'silver-birch-after-sleep'
  await a.c.send('chat', { text: missed })
  await until(() => b.has(missed), 'automatic resume')
  assert.equal(b.history.filter(i => i.id === id).length, 1)
  assert.equal(b.history.filter(i => i.text === missed).length, 1)
  pass('resume from the last verified sequence after a dropped stream')

  const keys = await a.c.sync(), skyKeys = await b.c.sync()
  const forged = await seal({ ...sky.me, name: me.name }, keys, 'chat', { text: 'forged' })
  const altered = await seal(me, keys, 'chat', { text: 'altered' })
  const bytes = decode(altered.body)
  bytes[0] ^= 1
  altered.body = encode(bytes)
  for (const packet of [forged, altered]) {
    await assert.rejects(post(keys.relay, '/post', keys.page, packet))
    await assert.rejects(unseal(packet, keys))
  }
  await assert.rejects(a.c.send('chat', { text: secret }), /secret/)
  await assert.rejects(a.c.send('chat', { text: link }), /secret/)
  assert.equal(relay.history.length, 2)
  pass('bad signatures, altered ciphertext and secrets refused')

  const calls = []
  const fake = async text => {
    calls.push(text)
    if (text.includes('die')) throw Error('agent died')
    if (text.includes('timeout')) return new Promise(() => {})
    if (text.includes('leak')) return 'Z'.repeat(97) + secret
    if (text.includes('loop')) return '@ash-agent loop'
    return 'answer-silver-birch ' + 'abc '.repeat(40)
  }
  function attach(config, run) {
    let bot
    const side = connect(config, 'agent', item => bot.receive(item))
    bot = listener(config.me.name, side.c, run, 750)
    return bot
  }
  const skyAgent = attach(sky, fake)
  const ashAgent = attach(ash, async () => '@sky-agent loop')
  await until(() => a.people.filter(m => m.agent).length === 2, 'agent presence')
  await a.c.send('chat', { text: 'no mention' })
  async function ask(text, state) {
    const id = random(16)
    await a.c.send('chat', { text: '@sky-agent ' + text }, id)
    const match = i => i.question === 'ash:' + id && i.from === 'sky'
    await until(() => a.history.some(i => match(i) && i.questionState === state), text)
    return a.history.filter(match)
  }
  const streamed = await ask('where?', 'answered')
  assert.deepEqual(streamed.map(x => x.questionState), ['accepted','answering','answering','answered'])
  assert.equal(calls.length, 1)
  assert.match(streamed.at(-1).text, /answer-silver-birch/)
  await ask('delete a file and run a command', 'declined')
  assert.equal(calls.length, 1)
  await ask('die', 'no-answer')
  await ask('timeout', 'no-answer')
  const blocked = await ask('leak', 'declined')
  assert.equal(blocked.some(m => m.questionState === 'answering'), false)
  pass('mention only, owner labels, incremental answer, action refusal, death, timeout and whole-answer scan')

  const count = () => a.history.filter(i => i.questionState === 'answered').length
  const start = count()
  await ask('loop', 'answered')
  await until(() => [ashAgent,skyAgent].every(bot => bot.state.agentState === 'quiet'), 'loop brake')
  await sleep(180)
  assert.equal(count() - start, 3)
  await a.c.send('chat', { text: 'reset' })
  await until(() => skyAgent.state.agentState === 'active', 'human reset')
  await skyAgent.stop()
  await ashAgent.stop()
  b.c.close()
  await until(() => a.people.some(m => m.name === 'sky' && !m.agent && m.state === 'away'), 'offline owner')
  const previous = calls.length
  await a.c.send('chat', { text: '@sky-agent offline?' })
  const resumed = attach(sky, fake)
  await until(() => a.people.some(m => m.name === 'sky' && m.agent), 'listener resumed')
  await sleep(100)
  assert.equal(calls.length, previous)
  await resumed.stop()
  pass('three-turn loop brake, human reset, offline owner, no surprise backlog answers')

  const openLink = await invite(ash, 60)
  await assert.rejects(post(origin, '/remove', await proof(sky.me.secret), { name: 'ash' }))
  await post(origin, '/remove', admin, { name: 'sky' })
  await assert.rejects(join(openLink, 'badger'), /withdrawn/)
  await assert.rejects(b.c.sync(), /ended/)
  await assert.rejects(post(keys.relay, '/post', skyKeys.page, forged), /ended/)
  const after = 'fresh-silver-birch'
  await a.c.send('chat', { text: after })
  await until(() => a.has(after), 'new epoch')
  const final = relay.history.at(-1).packet
  assert.equal(final.epoch, keys.epoch + 1)
  await assert.rejects(unseal(final, { ...skyKeys, keys: { [final.epoch]: skyKeys.keys[keys.epoch] } }))
  const latest = await a.c.sync()
  assert.equal((await unseal(final, latest)).text, after)
  pass('rotation on removal, old credential, pending invite and old key all fail')

  const dump = JSON.stringify({ received, history: relay.history, tickets: [...relay.tickets],
    members: [...relay.members], receipts: [...relay.receipts] }, (k, v) => k === 'streams' ? [...v.values()].map(s => s.role) : v)
  for (const forbidden of [sample, 'silver-birch', 'no mention', 'where?', '@ash-agent loop', 'delete a file', secret,
    admin, owner.auth, me.sign, me.secret, sky.me.sign, sky.me.secret, new URL(link).hash.slice(1), ...Object.values(latest.keys)])
    assert.ok(!dump.includes(forbidden), 'readable content or private key at relay')
  pass('relay request and storage inspection')
  await post(origin, '/close', admin)
  await until(() => a.statuses.includes('closed') && !relay.server.listening && !server.listening, 'shutdown')
  pass('clean shutdown')
} finally {
  for (const c of clients) c.close()
  if (relay.server.listening) relay.command('close', {})
  server.close()
  await Promise.allSettled(tasks)
}
