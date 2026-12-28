import { fork, spawn } from 'node:child_process'
import { mkdirSync, readFileSync, readdirSync, writeFileSync, rmSync } from 'node:fs'
import { join as path } from 'node:path'
import { identity, proof, random, checkName } from './wire.mjs'
import { pageLink, invite, inviteParts, join, client } from './client.mjs'
import { post } from './transport.mjs'
import { listener, hourlyLimit } from './agent.mjs'
import { engine } from './notes.mjs'
import { defaultModel } from './claude.mjs'

const root = path(process.env.OSRC_HOME, 'rooms')
const usage = [
  'room open NAME --as MEMBER [--no-open]',
  'room invite [NAME] [--ttl SECONDS]',
  'room join LINK --as MEMBER [--no-open]',
  'room listen [NAME] --agent notes --share FOLDER [--share FOLDER ...]',
  'room listen [NAME] --agent claude --share FOLDER [--model ID]',
  'room withdraw LINK | remove MEMBER [NAME] | leave [NAME] | close [NAME] | ls'
].join('\n')

function records() {
  let files
  try { files = readdirSync(root) } catch (err) {
    if (err.code === 'ENOENT') return []
    throw err
  }
  const configs = []
  for (const file of files.filter(f => /^[\w-]{43}\.json$/.test(f))) {
    try {
      const c = JSON.parse(readFileSync(path(root, file), 'utf8'))
      if (file !== c.room + '.json') throw Error()
      checkName(c.name)
      checkName(c.me.name)
      configs.push(c)
    } catch (err) {
      if (err.code !== 'ENOENT') console.error('room: Skipped unreadable record ' + file)
    }
  }
  return configs
}
function save(config) {
  mkdirSync(root, { recursive: true, mode: 0o700 })
  writeFileSync(path(root, config.room + '.json'), JSON.stringify(config), { flag: 'wx', mode: 0o600 })
}
function forget(config) {
  rmSync(path(root, config.room + '.json'), { force: true })
}
async function active() {
  const list = await Promise.all(records().map(async config => {
    try {
      await client(config).sync()
      return config
    } catch (err) {
      if ([403,410].includes(err.status) || err.cause?.code === 'ECONNREFUSED') {
        try { forget(config); return } catch { console.error('room: Could not remove record for ' + config.name) }
      }
      return { ...config, unreachable: true }
    }
  }))
  return list.filter(Boolean)
}
async function show(config, noOpen) {
  const link = await pageLink(config)
  if (noOpen || process.platform !== 'darwin') return console.log(link)
  const child = spawn('/usr/bin/open', [link], { stdio: 'ignore' })
  child.once('error', () => console.log(link))
  child.once('exit', code => {
    if (code) console.log(link)
    else console.log('Opened ' + config.name + ' as ' + config.me.name + '.')
  })
}
async function create(name, member) {
  checkName(name)
  const idleMs = Number(process.env.OSRC_ROOM_IDLE_MS ?? 12 * 60 * 60 * 1000)
  if (!Number.isInteger(idleMs) || idleMs < 1 || idleMs > 2147483647)
    throw Error('OSRC_ROOM_IDLE_MS must be 1 to 2147483647 milliseconds.')
  const me = await identity(member)
  const admin = random()
  const owner = { name: member, verify: me.verify, auth: await proof(me.secret) }
  const child = fork(new URL('./host.mjs', import.meta.url), ['--host'], {
    env: {}, execArgv: [], detached: true, stdio: ['ignore','ignore','ignore','ipc']
  })
  const { origin, room } = await new Promise((resolve, reject) => {
    const fail = () => reject(Error('Could not start local room.'))
    child.once('error', fail)
    child.once('exit', fail)
    child.once('message', resolve)
    child.send({ name, owner, admin, idleMs, root })
  })
  child.unref()
  try {
    const config = { me, admin, name, origin, room }
    save(config)
    return config
  } catch (err) {
    await post({ origin, room }, '/close', admin).catch(() => {})
    throw err
  }
}
async function attach(config, type, folders, model) {
  const agent = client(config, 'agent')
  const bot = listener(config.me.name, agent, engine(type, folders, model))
  if (type === 'claude') console.log('Using your Claude plan (' + (model ?? defaultModel) + ', ' +
    hourlyLimit + ' questions/hour). Shared notes, questions and recent chat go to Anthropic.')
  const stop = () => { void bot.stop() }
  process.once('SIGINT', stop)
  process.once('SIGTERM', stop)
  process.once('SIGHUP', stop)
  let online = false
  await agent.run(bot.receive, status => {
    if (status === 'online' && !online) console.log('Listening as @' + config.me.name + '-agent. Ctrl-C stops sharing.')
    else if (status !== 'online') console.log('Agent ' + status + '.')
    online = status === 'online'
    if (status === 'already listening') process.exitCode = 1
    if (!online && status !== 'offline') stop()
  })
}
async function main([verb, ...args]) {
  if (!verb || ['help','-h','--help'].includes(verb)) return console.log(usage)
  const options = { share: [] }, pos = []
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]
    if (!arg.startsWith('-')) pos.push(arg)
    else if (arg === '--no-open' && ['open','join'].includes(verb)) options.noOpen = true
    else {
      const key = arg.slice(2), value = args[++i]
      if (!value || !arg.startsWith('--') || !({ open:['as'], join:['as'], invite:['ttl'], listen:['agent','share','model'] })[verb]?.includes(key))
        throw Error(usage)
      if (key === 'share') options.share.push(value)
      else options[key] = value
    }
  }
  if (verb === 'join') {
    if (pos.length !== 1 || !options.as) throw Error(usage)
    mkdirSync(root, { recursive: true, mode: 0o700 })
    const config = await join(pos[0], options.as)
    try { save(config) } catch (err) {
      await post(config, '/leave', await proof(config.me.secret)).catch(() => {})
      throw err
    }
    return show(config, options.noOpen)
  }
  const all = await active()
  if (verb === 'ls') {
    for (const c of all) console.log(c.name + ' as ' + c.me.name + (c.admin ? ' (owner)' : '') +
      (c.unreachable ? ' (unreachable)' : ''))
    if (!all.length) console.log('No live rooms.')
    return
  }
  const target = ['remove', 'withdraw'].includes(verb) ? pos.shift() : null
  if (pos.length > 1) throw Error(usage)
  const link = verb === 'withdraw' ? inviteParts(target) : null
  const matching = all.filter(c => (!pos[0] || c.name === pos[0]) &&
    (!link || c.origin === link.origin && c.room === link.room))
  const choices = matching.filter(c => !c.unreachable)
  if (!choices.length && matching.length && (pos[0] || link)) throw Error('Room unreachable. Try again later.')
  if (verb === 'open') {
    if (!pos[0] || !options.as) throw Error(usage)
    if (!choices.length) return show(await create(pos[0], options.as), options.noOpen)
    if (choices.length !== 1 || choices[0].me.name !== options.as) throw Error('Room already open under another identity.')
    return show(choices[0], options.noOpen)
  }
  if (choices.length !== 1) throw Error(choices.length ? 'Choose a room by name.' : 'No matching live room.')
  const [c] = choices
  if (verb === 'listen') return attach(c, options.agent, options.share, options.model)
  if (verb === 'leave') {
    await post(c, '/leave', await proof(c.me.secret))
    forget(c)
    return console.log('Left ' + c.name + '.')
  }
  if (!c.admin) throw Error('Only the owner can do that.')
  if (verb === 'invite') return console.log(await invite(c, Number(options.ttl ?? 600)))
  if (verb === 'withdraw') await post(c, '/withdraw', c.admin, { hash: await proof(link.key) })
  else if (verb === 'remove') await post(c, '/remove', c.admin, { name: checkName(target) })
  else if (verb === 'close') {
    await post(c, '/close', c.admin)
    forget(c)
  } else throw Error(usage)
  console.log('Done.')
}
main(process.argv.slice(2)).catch(err => {
  console.error('room: ' + (err instanceof TypeError ? 'Check the link and room connection.' : err.message))
  process.exitCode = 1
})
